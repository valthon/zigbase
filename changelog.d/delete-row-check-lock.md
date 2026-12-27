### Fixes

- On PostgreSQL, deleting a record now checks the delete rule and the ability under a row lock held until the delete, and `beforeDelete` hooks see the record that was checked. Before, the check ran before the transaction: if another connection changed the record at that moment, for example to give it to another owner, the former owner's `DELETE` still removed it.
