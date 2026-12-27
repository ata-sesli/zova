## Summary

A `begin` transaction now fails with `Conflict` only over the members it used, not over every member of the set (#546). Two transactions that use different files commit in parallel, and one on main makes progress beside a continuous writer of a store.

It also closes #828: after a rollback beside an open write statement, a transaction that only reads could mix two moments. It now gets `Conflict`.

## The change

- **Used members.** SQLite reports each database that a statement names, each time one starts (`SQLITE_USE_FCNTL_TRACE`, a documented build option; the bundled SQLite source is unchanged). Blob handles and backups are counted where Zova opens them. If a statement was still open at the `begin`, every member counts, as before.
- **Table changes.** Some answers come from the tables that SQLite has in memory and name no file, such as "no such table" or an empty `PRAGMA`. So a `begin` transaction also gets `Conflict` if another handle has changed a table in any member since the `begin`. A counter on the shared page shows this. A schema change and the commit of a transaction that did not count every member never overlap: one waits for the other.
- **After a death.** Whoever meets a dead handle's schema change, or the dead commit that a schema change waits for, finishes it or undoes it.
- **Open writes (#828).** What joins an open write compares the same counter.
- **The check of #824** now reads page 1 of a file only when the counter shows that a schema has changed. Rows that other handles write no longer cause a read.

## What a caller can notice

For the release notes:

> - A `begin` transaction gets `Conflict` only if another handle has changed a member that it used, or a table in any member (#546). Code that relied on a `Conflict` over a store it did not read must read it in the transaction, or use `beginImmediate`.
> - A single statement that changes a table, such as `create table`, can wait while another handle's `begin` transaction is being committed. It fails with `Busy` after the busy timeout. The commit of a declared or prepared transaction that changes a table does the same.
> - 2.0.0-alpha.3 and 2.0.0-alpha.4 cannot have one database open at the same time (shared page layout 11 → 12). Close it everywhere before you update. The database files are the same.

No change to the storage format, the ABI or the error codes. `PRAGMA compile_options` lists the new build option.

## Cost

COST

## Tests

TESTS

Existing tests that changed, because they expected a `Conflict` over a member that the transaction did not use:

- `database_cwal_strategy_tests`, "a Zova call is declared on its footprint": the transaction wrote only main while another handle put a vector. Its commit now succeeds.
- `database_cwal_strategy_tests`, "a commit whose snapshot another writer changed returns Conflict": the transaction now asks for the vector first, so the vector store counts.

For layout 12, `database_store_file_safety_tests` and "mutation changed-by-repair" in `replication_crash_tests` now also start from a page that 2.0.0-alpha.3 (layout 11) wrote. Its record of the store files stays valid. This found two places that ignored that record, fixed here.

Refs #546, refs #828, refs #824
