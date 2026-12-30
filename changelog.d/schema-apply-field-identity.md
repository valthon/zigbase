### Fixes
- Fixed data loss in `schema apply` on SQLite and PostgreSQL. Updating a collection with empty or foreign field IDs could silently replace existing field values with NULL. Updates preserve values and valid stored IDs when fields match by name. Stored fields with empty, shared or auth-reserved IDs get separate IDs when an update sends empty or distinct ones.

### Breaking
- A definition whose fields repeat an ID is refused. `schema apply` also refuses a document that lists a collection twice or uses another collection's ID as a name.
- To discard a field's values, remove the field in one update and add it again in the next.
