### Features
- Added opt-in collection sync enrollment, transactional record revisions and bounded retry receipts on SQLite and PostgreSQL. Build with `-Dsync=true` and configure `App(.{ .sync = ... })`. Sync endpoints and client reconciliation are still in development.
