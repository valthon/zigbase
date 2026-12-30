> 📖 This documentation is also published, web-native, at <https://valthon.github.io/zigbase/docs/postgres> — the site is the canonical reading experience.

# PostgreSQL backend

Opt-in `zigbase.Idempotency` custom operations support PostgreSQL with atomic
database effects and binary receipt replay. Namespace-scoped transaction advisory
locks fail fast with `IdempotencyBusy`; capacities, byte budgets and retention stay
comptime-configured. See the framework's idempotent custom mutations section.
Database copies refuse non-empty source or target receipt ledgers before target
writes; drain operations and explicitly clean verified-expired receipts first.

ZigBase defaults to embedded SQLite — the single-binary story. When you need several app
instances sharing one database, or you'd rather operate a managed Postgres than a file on disk,
an opt-in pure-Zig **PostgreSQL backend** is available behind a build flag. This guide covers
building it in, pointing a server at a Postgres URL, moving existing SQLite data over, and the
cross-instance realtime and vector-search behavior that come with it.

```sh
zig build -Dpostgres=true
export ZIGBASE_DB_URL="postgres://user:pass@host:5432/db?sslmode=require"
./zig-out/bin/zigbase serve
```

## When to reach for Postgres

SQLite remains the default and the only backend in a stock build — it's the right choice for a
single-process deployment and needs no external service. Reach for Postgres when you're running
**multiple app instances against one shared database**: a managed Postgres gives you the
operational story (backups, replicas, connection pooling) a fleet of processes needs, and
ZigBase's realtime layer automatically fans record-change events across instances over Postgres
`LISTEN`/`NOTIFY` when it's the active backend — no extra configuration. If you're running a
single process, SQLite stays simpler and just as capable.

## Build with -Dpostgres

The PostgreSQL backend is off by default and compiled in with:

```sh
zig build -Dpostgres=true
```

The driver is **pure Zig** — TLS via `std.crypto.tls.Client`, SCRAM-SHA-256 via `std.crypto` —
so there is no libpq, no C, and no OpenSSL to link. When the flag is off, the entire
`src/backend/postgres/` subtree is comptime-unreachable, so the default build links zero new
symbols and stays byte-identical.

**Release tarballs are stock SQLite-only builds.** The published GitHub release artifacts are
built without `-Dpostgres` — to run ZigBase on Postgres you build from source with the flag
above.

## Point at a database

With a `-Dpostgres` binary, set `ZIGBASE_DB_URL` to a `postgres://` URL to select Postgres at
startup; any other value (or an unset var) keeps SQLite:

```sh
export ZIGBASE_DB_URL="postgres://user:pass@host:5432/db"
```

The backend is chosen once, by connection string alone: switch via configuration, no code changes.

Provision the first operator with the same database URL and PostgreSQL-enabled
binary used by the server:

```sh
./zig-out/bin/zigbase superuser create --email you@example.com --password '<a strong password>'
```

The CLI uses backend-native bound parameters and timestamps. An insertion failure
(including an existing email) exits unsuccessfully; it never replaces that
operator's password. Only a successful insertion prints `superuser created:`.

**TLS is verified by default** (since 0.10.0): an unqualified `postgres://` URL gets
`sslmode=verify-full` — the server certificate chain is verified against the system root
store and the certificate must match the URL's host name. The full matrix:

| sslmode | TLS | Server refuses TLS | Chain verified | Hostname verified |
|---|---|---|---|---|
| `disable` | no | — | — | — |
| `allow` / `prefer` | opportunistic | plaintext fallback | no | no |
| `require` | required | startup error | no | no |
| `verify-ca` | required | startup error | **yes** | no |
| `verify-full` (default) | required | startup error | **yes** | **yes** |

For a private CA, pass the bundle in the URL: `?sslmode=verify-full&sslrootcert=/etc/ssl/my-ca.pem`
(`sslrootcert=system` explicitly selects the system store). A missing/empty bundle, an untrusted
chain, a hostname mismatch, or a server that refuses TLS all fail **at startup** with an error
that names the fix; connection URLs are never logged. For a trusted-network/dev setup (e.g. a
docker-compose Postgres without TLS), opt down explicitly — `?sslmode=disable` (plaintext) or
`?sslmode=require` (encrypted, unverified) — and expect one startup warning for any explicit
mode below `verify-full`.

> **Known limitation:** hostname verification matches DNS names — a URL that dials an IP
> literal under `verify-full` will generally fail even if the certificate carries an iPAddress
> SAN. Use the DNS name, or `verify-ca` when you must dial an IP on an otherwise-trusted path.
> Client certificates (mTLS), `sslcrl`/OCSP, and SCRAM channel binding are not supported.

A **stock (`-Dpostgres=false`) binary** handed a `postgres://` `ZIGBASE_DB_URL` does not silently
write to local SQLite instead — it logs a prominent warning and falls back to SQLite, so a
misconfigured deployment is visible rather than quietly misdirecting data.

See the full environment-variable reference at
<https://valthon.github.io/zigbase/docs/configuration#database-backend-experimental>.

## Commit durability

ZigBase acknowledges a write only after its transaction commits, and its contracts assume that
acknowledgement survives a crash: a session revoke that answered `204` stays revoked, a "log out
everywhere" stays logged out, a mail enqueue that answered `200` is sent. On PostgreSQL that
requires the commit record to be **flushed to the local WAL** before `COMMIT` returns.

PostgreSQL's `synchronous_commit = off` breaks that: `COMMIT` returns before the WAL flush, and a
crash of the PostgreSQL server (or a power cut) within the next few hundred milliseconds
(up to 3 × `wal_writer_delay`) undoes writes the client was already told succeeded — a revoked
token verifies again after recovery.

So on **every connection it opens**, after authentication, ZigBase reads the effective
`synchronous_commit` (whatever the cluster, database or role sets) and:

| Effective setting | What ZigBase does |
|---|---|
| `off` | sets `synchronous_commit = local` for its own session, and logs one startup warning naming the override, the pooler caveat below and the durable fix (a server, database or role default of `local` or stronger) |
| `local`, `on`, `remote_write`, `remote_apply` | nothing — a stronger level, including your synchronous-replication choice, is never lowered |

`local` is the weakest level that waits for the local WAL flush. If you run synchronous standbys
and want acknowledged writes to survive losing the primary, set `synchronous_commit` to `on` or
stronger yourself; ZigBase leaves it alone.

ZigBase does **not** override, and cannot compensate for, server settings that remove the flush
itself: with `fsync = off` or `full_page_writes = off` an operating-system crash or power cut can
lose or corrupt committed data whatever `synchronous_commit` says. Run those only on disposable
databases.

> **Connection poolers.** The override is a session setting on ZigBase's own connection. Behind a
> pooler in **transaction** (or statement) pooling mode, such as PgBouncer's
> `pool_mode = transaction`, the server session that runs a later transaction is not necessarily
> the one that received the setting, so the override does not reliably apply. If you put such a
> pooler in front of ZigBase, set `synchronous_commit` to `local` or stronger on the server, the
> database or ZigBase's role instead (`ALTER ROLE <role> SET synchronous_commit = local`).
> Session pooling mode is unaffected.

## Move a ZigBase instance from SQLite to PostgreSQL

Once you have a `-Dpostgres` binary, the `migrate-db` subcommand copies an existing SQLite-backed
instance — schema **and** data — into a fresh PostgreSQL database:

First stop the source application and apply this version's system migrations to
its SQLite database. The copy requires the immutable storage namespace ledger;
it carries both live reservations and deletion tombstones without moving blobs.
An older source missing that ledger is rejected before the target is modified.
An existing ledger must also contain a reservation for every live collection;
this validation precedes target migrations, including forced transfers. Namespace
upgrade refuses legacy collection names that differ only by case. Resolve their
ambiguous storage ownership manually before retrying; unambiguous prefixes retain
their original spelling and no blobs are moved automatically.
Both SQLite and PostgreSQL index the folded reservation key as well as exact
prefixes and collection IDs, so retained tombstones do not require a full-ledger
scan when checking a new collection's namespace.

```sh
zigbase migrate-db \
  --from ./data.db \
  --to "postgres://user:pass@db.example.com:5432/zigbase?sslmode=require"
```

It provisions the equivalent schema on the target (including collections created at runtime, not
just comptime ones), then **bulk-loads every row atomically** — the whole load runs in one
transaction. Auth collections keep their records and password hashes, and newly
provisioned auth tables enforce the source identity indexes and unique field constraints.
A mid-migration failure rolls the target back to a clean, empty-of-data state
rather than leaving it half-populated. `.encrypted` field envelopes are copied byte-for-byte with
no key needed — encrypted cells are backend-neutral `vN:<base64>` TEXT envelopes, and `migrate-db`
never decrypts or re-encrypts them, so the same `ZIGBASE_FIELD_KEY` that read the SQLite data
reads it on Postgres afterward. `.searchable` metadata is preserved too, so Postgres full-text
search works against the migrated data the first time you `zigbase serve` against it.

> **Note — superuser fast path vs. deferred constraints.** With a superuser target role the
> loader suspends FK enforcement wholesale (`SET session_replication_role = replica`) — the
> fastest path. A non-superuser target role (AWS RDS, Cloud SQL, Neon, …) is **fully
> supported**: relation cycles and self-references are provisioned as `DEFERRABLE INITIALLY
> IMMEDIATE` foreign keys and the load transaction defers them to `COMMIT`, so rows load in
> any order; a dangling reference rolls the whole load back with an error naming the cycle.

A non-empty target is refused unless you pass `--force`, and the command reports per-table row
counts measured on the target, failing loudly (and rolling back) if any count doesn't match the
source.

## Realtime across instances

Realtime delivery is normally in-process: a write publishes to a pub/sub bus inside the writing
instance. When several instances share one Postgres database, ZigBase additionally fans
record-change events across instances over Postgres `LISTEN`/`NOTIFY` — a write on instance A
reaches subscribers connected to instances B and C. This is **automatic** when Postgres is the
active backend, with no configuration: each instance runs a dedicated listener connection that
**auto-reconnects with backoff** (logging loudly) if it drops during a restart or failover, and
runs its own per-subscriber `viewRule`/ability/tenant authorization before delivering.

The notification payload carries **no row data** — only `{origin, collection, action, id}`.
Create/update events re-fetch the live row on the receiving instance; a delete carries an opaque
random token that keys the deleted row's snapshot in a small server-side table
(`_rt_delete_snapshots`), which the receiver reads back over its own connection. This is
deliberate: putting the deleted row in the `NOTIFY` payload would broadcast its column data —
including the decrypted plaintext of `.encrypted` fields — to any DB role that can `LISTEN`, so
the snapshot stays at-rest (ciphertext) in the side table and never transits the wire. On SQLite
(single-process) nothing changes — there is no cross-process step and no side table.

Custom-topic realtime — `ctx.realtime().signal(topic)` / `broadcast(topic, payload)` and the
`__features` flag/experiment signal — fans out across instances the same way (best-effort,
at-most-once, unordered). A `signal` puts only the topic name on the wire; a `broadcast` stores its
enveloped frame in a second side table (`_rt_broadcasts`, keyed by a random token, TTL-GC'd) and
NOTIFYs only the token, so no payload bytes ever transit the wire. The receiver reads the frame back
over its own connection and re-delivers it through the same per-subscriber authorization path; a
forged or expired token finds no row and is dropped.

## Vector search with pgvector

Vector/nearest-neighbor search is the same opt-in feature on both backends, gated by a single
build flag:

```sh
zig build -Dvector=true
```

```text
GET /api/collections/docs/records?vector=embedding:cosine:[0.12,0.04,...]
```

On SQLite this vendors and links `sqlite-vec`; on Postgres it emits the equivalent
[pgvector](https://github.com/pgvector/pgvector) lowering and runs `CREATE EXTENSION IF NOT
EXISTS vector` at startup, so the target PostgreSQL needs pgvector available (e.g. the
`pgvector/pgvector:pgNN` image). If the connecting role lacks privilege to create the extension,
install it once as a superuser (`CREATE EXTENSION vector;`) — startup then logs a warning and
continues rather than aborting. In a build without `-Dvector`, a `?vector=` query fails closed
with a clean **400** on either backend.

## Writing cross-backend migrations

`*zigbase.Migrator` is pass-the-dialect, not an SQL transpiler. The common case is
`m.execLowered(sql)`: write the statement in the SQLite flavor and the dialect lowers the
portable SQLite-isms (`INTEGER`→`BIGINT`, `INSERT OR IGNORE`→`ON CONFLICT DO NOTHING`, and so on)
on Postgres, while SQLite runs it byte-identical:

```zig
pub fn up(m: *zigbase.Migrator) !void {
    try m.execLowered("ALTER TABLE \"posts\" ADD COLUMN \"views\" INTEGER NOT NULL DEFAULT 0;");
}
```

For the rare statement that genuinely differs per backend, `m.exec(sql)` runs raw backend-specific
SQL verbatim (you own dialect correctness — SQLite-only SQL fails loud at startup on Postgres),
and `m.dialect.kind` (`.sqlite` / `.postgres`) or `m.rawFor(.postgres, sql)` let a migration branch
explicitly. A SQLite-only consumer that never builds with `-Dpostgres` keeps working unchanged.

## Reference

- [Cross-backend migrations](./framework.md#cross-backend-migrations-sqlite-and-postgres)
- [migrate-db](./framework.md#migrating-an-existing-sqlite-instance-to-postgres-migrate-db)
- [Multi-instance realtime](./framework.md#multi-instance-realtime-postgres)
- [Schema in code (§8)](./framework.md#8-define-your-schema-in-code-collections--migrations)
- [Search & vector queries](./api.md#search)
- [Configuration — database backend](https://valthon.github.io/zigbase/docs/configuration#database-backend-experimental)
