### Fixes
- `migrate-db` copies runtime-created auth collections from SQLite to PostgreSQL, preserving records and passwords and recreating identity indexes and unique field constraints on newly provisioned tables.
