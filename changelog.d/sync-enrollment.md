### Features
- Added opt-in collection sync enrollment, transactional record revisions and bounded retry receipts on SQLite and PostgreSQL. Build with `-Dsync=true` and configure `App(.{ .sync = ... })`. The experimental HTTP API supports bounded snapshots and conditional scalar PATCH with epoch-based bearer sessions. Client reconciliation is still in development.
