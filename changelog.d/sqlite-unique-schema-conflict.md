### Fixes
- SQLite collection updates report the collection and field when stored duplicates prevent enabling a unique field. The collections API returns HTTP 409, and `schema apply` reports the same conflict without changing the schema or records.
