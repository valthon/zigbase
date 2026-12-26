# Working on ZigBase

ZigBase is a PocketBase-inspired (not API-compatible) backend in **Zig 0.17.1**, with embedded SQLite
and the zap/facil.io HTTP server. It runs on Linux and macOS only. It is two things at once:

- a standalone server, `zigbase serve`, built from `src/main.zig`;
- an embeddable framework, `zigbase.App(.{...})`, whose public API is `src/root.zig`.

The stock server turns on options that a plain `App(.{})` leaves off (typegen, mail, two-factor), so
check which of the two a change affects.

## Rules for every change

- **Read [`NO_SLOP.md`](NO_SLOP.md) before writing or reviewing Zig here.** It is the quality bar:
  explicit allocators, guaranteed `defer`/`errdefer`, errors as values, correctness over passing
  tests. It also lists what *not* to flag. Judge code properties, never authorship.
- **Add a new `src/*.zig` file to the `test { … }` block in `src/root.zig`**, or its tests silently
  never run. `src/root.zig` must also re-export every type a framework consumer has to name.
- **Never edit `CHANGELOG.md`.** Add `changelog.d/<slug>.md`, with the sections and the "would a user
  notice?" test in [`changelog.d/README.md`](changelog.d/README.md). Outside a release PR, run
  `scripts/assemble-changelog.sh` only with `--dry-run`: without it, it deletes every fragment.
- **Keep published docs and examples in sync with every change.** Work through the checklist in
  [`.github/pull_request_template.md`](.github/pull_request_template.md). Edit the canonical
  `docs/*.md`, never its generated copies in `site/content/docs/` and `skills/*/references/`; after a
  docs edit run `python3 tools/sync_skill_references.py`. `docs/superpowers/` is a historical
  archive: do not rewrite it.
- **Do not edit `vendor/` or `zig-pkg/`**: they hold third-party code.

## Safety rules the code depends on

- **Access rules are locked by default.** A blank rule, `null` or `""`, means superusers only.
  `"@public"` is the only allow-all. Any other string is an expression evaluated per record, and a
  rule that fails to parse fails closed (500, and the write is never committed).
- **SQL values are always bound as parameters. Identifiers have three mechanisms, not one:** names a
  user supplies pass `schema.isValidIdentifier` when they are created; a `?filter=`/`?sort=` path
  segment is membership-checked against the collection schema (`schema.fieldByName`); engine-owned
  names, including the `_`-prefixed system collections that the charset check rejects, are escaped
  with `ddl.quoteIdent`. Read "Identifier handling: three mechanisms" in `docs/security-audit.md`
  before changing code that puts a name into SQL.
- **Hook record mutations must allocate with `ev.arena.a`**, never `ev.app.allocator`. A `before` hook
  runs inside the write transaction, so put side effects that need a committed write in an `after`
  hook.
- **Provisioning never applies a non-additive change.** It only logs a warning: a retyped or dropped
  field stays as it was, and a renamed one stays beside a new, empty column with the new name. Write
  an explicit `.migrations` entry.

## Build and test

`mise.toml` pins the tools, and the exact Zig version matters. Prefix commands with
`mise exec <tool> --`, or run `eval "$(mise activate bash)"` once.

```sh
mise exec zig@0.17.1 -- zig build                      # -> zig-out/bin/zigbase
mise exec zig@0.17.1 -- zig build test --summary all   # all Zig unit tests; there is no filter
mise exec zig@0.17.1 -- zig fmt --check src build.zig  # CI formatting gate
mise exec python@3.13 -- python -m pytest tests/admin/test_schema.py -q   # one browser-suite file
mise exec python@3.13 -- python -m pytest tests/admin -q -n auto          # the whole browser suite
```

- `zig build test` can print a stale `failed command: …` label after every test passed (#261). Check
  the exit status and the final `Build Summary`; never ignore a nonzero exit, a signal or a failed
  test.
- **A green `zig build test` does not mean the browser suite passes.** It has repeatedly hidden real
  regressions. After a change to the admin UI, secure defaults, realtime or access rules, run the
  matching `tests/admin/` tests: they start a real server and drive it with Chromium.
- To run a server by hand over plain HTTP, pass `--insecure-cookies`, or the admin login does not
  stick. When `serve` detects a coding agent it runs in the background: use `zigbase serve status`,
  `logs` and `stop`.

## Read when

| You are about to… | Read first |
| --- | --- |
| find your way around `src/`, or change something that spans several files | "Where things live" and "Architecture notes" in [`CONTRIBUTING.md`](CONTRIBUTING.md) |
| add or change an endpoint, config key, env var, CLI flag or optional subsystem | "The quality bar" in [`CONTRIBUTING.md`](CONTRIBUTING.md), and "Choosing a config plane" in `docs/framework.md`. New ones must follow those conventions (`{items}` lists, `204`, cursor pagination, dash-case URLs, comptime gating) or change them deliberately |
| set up the browser suite, or run the other CI gates locally | "Tests" in [`CONTRIBUTING.md`](CONTRIBUTING.md) |
| change `examples/` | "Keeping docs and examples in sync" in [`CONTRIBUTING.md`](CONTRIBUTING.md): blog stays the simplest, plugins the most advanced |
| change `site/` | [`site/README.md`](site/README.md) |
| change or explain scheduled jobs or cron | §7 "Scheduled jobs" in `docs/framework.md`, to its end. Cron is UTC with minute granularity, and day-of-month and day-of-week are ANDed on purpose |
| change a CI workflow | [`.github/CI.md`](.github/CI.md) |
| bump the version, prepare a release PR, push a `v*` tag or release a client SDK | [`.claude/skills/releasing/SKILL.md`](.claude/skills/releasing/SKILL.md), the `releasing` skill; do not release from memory |

`docs/framework.md` is about 400 KB: search its headings and read one section.

Edit a PR with `gh api -X PATCH repos/valthon/zigbase/pulls/<N>` if `gh pr edit` fails, as it does
here with older `gh` versions.
