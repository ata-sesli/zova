# Draft: notes for Zova 2.0.0-alpha.5

Only the part for the new SQLite (#924) so far. Other alpha.5 work adds its own
lines. The final text goes to `.github/release-notes/`.

## Highlights

- Zova now bundles SQLite 3.55.0. The storage format is still 16, and a database of
  alpha.4 opens as it is.

## Upgrading from 2.0.0-alpha.4

- **If you use `insert`, `update` or `delete … returning` in a transaction,** check the
  error of every step. A failure after the first returned row now costs you the whole
  transaction: call `rollback()` and start again (#924).
- **Finish or reset your open statements before you change a table's structure** (#924).

## What's changed

### Changed behavior

**Read-only handles**

- A read-only handle no longer changes a database file when it closes. If it closes last
  while a `-wal` file still has commits, for example after a crash, that file now stays
  until a read-write handle has opened and closed the database. Before, the read-only handle
  copied it into the database file and deleted it. This also holds for `zova check`,
  `info`, `stats` and `doctor`. Do not delete such a `-wal` file, and do not copy
  the `.zova` file without it: the newest commits would be missing (#938).

**Salvage**

- `zova salvage` no longer changes a file of the database that it reads, also not with
  `--dry-run`, unless it is a replication standby. Before, it removed an interrupted commit
  from the `-wal` files, as every open does. The salvaged copy has the same rows as before (#938).
- While salvage reads a database that no other program has open, another program that opens
  it waits for the end of salvage, and gets `Busy` after its busy timeout, at least 10
  seconds. Run salvage while no program needs the database, or make a backup instead.
  Programs that have it open already are not affected, and salvage then works as before.
- Salvage needs some free space for the time that it runs: beside the destination, or in the
  directory for temporary files with `--dry-run`, for copies of the `-wal` files. It deletes
  them at the end. If you stop salvage, delete the directory `zova-salvage-…` yourself.

**Transactions**

- If a write with `returning` fails after it has returned its first row, for example
  because the disk is full, the whole transaction is rolled back. The write reports its
  own error, and every call after it fails with `ZOVA_CONFLICT` until you call
  `rollback()`. Before, sometimes only that write was undone and the transaction went on.
  Outside a transaction nothing of the write is saved, as before (#924).
- If an `insert` of one row in a transaction makes a
  value or a row that is over the length limit, which is 1,000,000,000 bytes unless you set
  a lower one, the whole transaction is rolled back. The insert fails with
  `ZOVA_SQLITE_ERROR` ("string or blob too big"), and every call after it with
  `ZOVA_CONFLICT` until you call `rollback()`. On an in-memory database no transaction is
  open after it, and the next statement is saved by itself. Before, only the insert failed.
  A bound value that is too big is still refused before the insert starts, and your
  transaction goes on (#924).

**Changing tables**

- While a write with `returning` on the same handle still has rows to return, `create
  index` and `alter table … add column` on its table fail with `ZOVA_LOCKED`. `alter
  table … drop column` fails with it while any other statement of the handle has rows left.
  Finish or reset the statement, then repeat the change. Your transaction goes on (#924).
- `alter table` refuses to add a column named `rowid`, `oid` or `_rowid_`, and to rename
  a column from or to such a name, unless the table is `without rowid` (#924).

**SQL that is now refused**

- `on conflict (…)` must name exactly the columns of a unique index. Before, extra
  columns were accepted if the index named one column twice (#924).
- A trigger can have at most 65,000 statements, a database file 10,000,000 tables,
  indexes, views and triggers, and a statement 50,000 uses of `with` tables (#924).
- In Zig, `Blob.open` for writing fails on a column that the `where` of a partial index
  uses. Change such a column with `update` (#924).

**Checks**

- `zova check` without `--deep`, `zova doctor`, `zova migrate` and the verification of
  copies now also find a `without rowid` table whose rows are in the wrong order. They do
  not if its key uses a collation other than `binary`, because only your application knows
  that order (#924).

### Fixed

- If the `-wal` file of one of a database's files was deleted, cut short or replaced by an
  older copy after a crash, the next open could remove finished commits from the other files
  too, or leave a part of a commit, without a message. If a later commit shows that the
  missing one was finished, or if two commits are missing, the open now fails with `ZOVA_COMMIT_SET_NEEDS_REPAIR`, changes
  nothing, and names the file and what to do. Zova cannot notice every such loss: see "A
  file that lost commits" in `docs/concurrency.md` (#937).
- If `dropLostStores` was interrupted and you then put the lost store's file back, the
  database could refuse to open with `ZOVA_COMMIT_SET_NEEDS_REPAIR`. It needed two earlier
  crashes, one while a store was being bound and one during a commit. The database now opens
  with the store (#940).
- If a store's file is damaged, empty, unreadable or another file, the error now names the
  store and its file, and says what is wrong and what to do. Before, you often got only an
  error code, or the advice to migrate the 1.x original again. The error codes are the
  same. `zova salvage` tells you to move the damaged file away, and then copies what the
  other files hold (#938).
- After an insert into a full-text table that failed with a read error, the next insert
  could save wrong counters for the table, and every backup then failed with
  `ZOVA_CORRUPT`. To repair such a table, run `insert into ft(ft) values ('rebuild')`,
  where `ft` is the table (#863).
- When a statement failed so badly that everything was rolled back, for example with a read
  error or without memory, an open write with `returning` could still end without an error if
  your program had read a column of its row in between. Nothing of that write was saved.
  Its next step now fails with `ZOVA_CONFLICT` (#935).
- `compactTo` on a database without store files could copy the rows of a prepared
  transaction that nobody had committed yet, if another process was preparing it or had
  died while doing so. The original was not affected. Compact again if you made such a
  copy (#939).
