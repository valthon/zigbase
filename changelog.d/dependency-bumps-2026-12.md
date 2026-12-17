### Changed

- The official Docker image now builds on `gcr.io/distroless/static-debian13:nonroot` (was `static-debian12`), picking up Debian 13's refreshed CA bundle. The image still ships only the static binary, CA certificates and the numeric `nonroot` user.

### Internal

- Bumped GitHub Actions to their latest majors (`actions/cache` v6, `actions/setup-node` v7, `jdx/mise-action` v5, and the Docker login/metadata/buildx/qemu/build-push actions to their node24 releases).
- TypeScript client dev tooling: TypeScript 6.0, tsup 9, Vitest 5 and `@types/node` 26; the examples' Vitest and `@types/node` move to their latest patch releases.
- Pinned ruff moves to 0.17.8; a root `ruff.toml` keeps the repo-level lint on the pre-0.16 default rule set. psycopg 3.3.10 for the Rails Postgres exporter tests.
- Dart client dev dependencies (`lints` 6, `test` 1.34) and Kotlin client catalog (Kotlin 2.5.0, kotlinx-serialization 1.13.0, Ktor 3.6.3, Spotless 8.12.0, JUnit 6.1.3).
