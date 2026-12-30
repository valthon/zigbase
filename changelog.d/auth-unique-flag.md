### Fixes
- On PostgreSQL, changing `unique` on an existing field of an auth collection adds or drops the constraint. The new flag was stored and had no effect: duplicates were accepted after switching it on and still refused after switching it off. A flag that was switched on with an older release stays unenforced until you switch it off and on again. One that was switched off keeps refusing duplicates until you switch it on and off again. SQLite was not affected.
- On PostgreSQL, the `409` for marking a field `unique` while stored records repeat a value names the collection and field.
