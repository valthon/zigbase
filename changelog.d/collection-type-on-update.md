### Breaking
- An update can no longer name another `type` than the collection has. `PATCH /api/collections/:idOrName` answers `400` and `zigbase schema apply` refuses the document; both used to rebuild the table for the type in the request while still reporting the old one. Omit `type` or send the current one.

### Fixes
- Updating an auth collection without a `type` in the request or schema document keeps it an auth collection. It was treated as a base collection, which removed the `email`, `username`, `passwordHash`, `tokenKey`, `verified` and `token_epoch` columns with their contents. Restore a table that lost them from a backup.
- REST and `schema apply` reject renaming an auth field to a reserved name when the request includes the user field's ID. Previously this could silently drop the field and its values.
