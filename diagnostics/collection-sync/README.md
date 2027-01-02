# Collection sync recovery and resource checks

These measurements cover the opt-in HTTP fixture for [#546](https://github.com/valthon/zigbase/issues/546).
They are a local comparison on Linux with Zig 0.17.1, SQLite and PostgreSQL 17
over loopback. The optimized fixture had durable realtime enabled. Use your own
record widths, policies, concurrency and database network when sizing a service.

## Snapshot cost

Times are milliseconds from opening the HTTP request through reading the body.
Each size had one warmup and 20 serial samples. The p95 is the 19th sorted sample.
The fixture starts with one task and adds records with 128-byte titles. Both
backends returned the same encoded lengths.

| Rows | Response bytes | SQLite median | SQLite p95 | PostgreSQL median | PostgreSQL p95 |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 457 | 1.02 | 1.21 | 7.55 | 8.37 |
| 100 | 32,236 | 1.34 | 1.63 | 11.05 | 13.77 |
| 500 | 160,636 | 3.28 | 4.09 | 33.65 | 37.19 |

The initial 500-row medians were 9.28 ms on SQLite and 759.31 ms on PostgreSQL.
The original path checked both policies, looked up the revision and loaded
each row separately. Combining the two composed predicates and reading 16
records per query with OFFSET reduced those times to 3.67 and 288.17 ms.
Resuming by immutable primary key produced the results above. All batches
share one read snapshot. A missing revision fails the entire pull.

| Resource | SQLite | PostgreSQL |
| --- | ---: | ---: |
| Existing database restart to observed readiness | 204 ms | 304 ms |
| Initial server RSS | 32,452 KiB | 31,160 KiB |
| Server RSS after 500-row samples | 34,908 KiB | 33,432 KiB |
| Server RSS after eight concurrent requests | 34,964 KiB | 35,016 KiB |
| Peak server RSS through limit tests | 39,632 KiB | 39,372 KiB |
| Database growth while filling the 128-receipt principal quota | 128 KiB | 184 KiB |
| Database growth adding 499 rows and revisions | 116 KiB | 200 KiB |

Readiness includes the test harness's 100 ms sampling interval. Linux process
RSS covers the ZigBase server, excluding the browser and PostgreSQL processes.
Database growth uses SQLite page count times page size or PostgreSQL
`pg_database_size`. It includes index and allocation effects and any associated
journal tables. These deltas cannot predict the cost of an individual receipt.

All eight burst requests completed with 500 distinct records. The burst
exercises queueing and recovery and does not establish a maximum throughput.
A 996,760-byte snapshot succeeded. Exceeding the 1 MiB response, 64 KiB row,
500 visible rows or 2,000 candidates failed without a partial snapshot.
At quota, new mutations received 503 and an existing receipt still replayed.

## Crash boundaries

The test executable alone recognizes `SYNC_FIXTURE_CRASH`. It exits with
status 86 immediately before or after the database commit, without unwinding
or replying. Each boundary is tested for both committed and stale outcomes.
A new process checks the row, opaque revision, receipt count and optional
durable event count before retrying the identical request twice.

Chromium tests interrupt a renderer between the durable sending checkpoint
and network delivery, then between receipt of a committed HTTP response and
local acknowledgement. A surviving tab must resend the same envelope and
refresh without overwriting a later edit. The suite also aborts an IndexedDB
transaction and closes and reopens a persistent browser profile.

These tests exercise application and renderer death. They do not simulate
power loss, storage corruption or failure of the PostgreSQL service itself.

## Reproduction

Use two **fresh disposable databases** owned by the test role. Set
`ZIGBASE_SYNC_PG_TEST_URL` for the HTTP suite and
`ZIGBASE_SYNC_RECOVERY_PG_TEST_URL` for recovery. The latter intentionally
breaks revision coverage. Never point either at a shared database.
Install pytest, psycopg, Playwright and Chromium as in the PostgreSQL CI job.
From the repository root run

```sh
(cd clients/typescript && npm ci && npm run build)
zig build sync-fixture -Dsync=true -Dpostgres=true -Ddurable-realtime=true -Doptimize=fast
export ZIGBASE_TEST_SYNC_BINARY="$PWD/zig-out/bin/sync-fixture"
export ZIGBASE_TEST_SYNC_SDK="$PWD/clients/typescript/dist"
export ZIGBASE_SYNC_MEASURE="$(mktemp -d)"
python3 -m pytest tests/admin/test_sync_http.py tests/admin/test_sync_recovery.py -q -rs
cat "$ZIGBASE_SYNC_MEASURE/sqlite.json" "$ZIGBASE_SYNC_MEASURE/postgres.json"
```

Expect four passes. Omitted database URLs skip the corresponding PostgreSQL
tests. Omitting the SDK path skips browser checks. Omitting the measurement
directory skips the Linux resource probe. For a second pass without durable
realtime use fresh databases and omit `-Ddurable-realtime=true`.
