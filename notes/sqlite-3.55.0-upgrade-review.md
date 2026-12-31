# SQLite 3.55.0: review of the internals that Zova relies on

Refs #924. This is the Q3 review of `src/zova_sqlite_inventory.md` for the move
from SQLite 3.53.4 to 3.55.0, written before the engine code was changed.
The review comes from reading both amalgamations and Zova's code. "Shown by
tests" has what was run since, on the changed code.

| | |
| --- | --- |
| Version number | 3055000 |
| Source ID | `2026-12-07 14:18:39 c63252be05c68d554991a6c822b67595ea358916c16f2c27d1c611000e56a985` |
| SHA3-256 of `sqlite3.c` | `0ec0baba5c3f7d2a1b50193495f90d4336bf218d7d10ee29af0c7dedf16d3156` |

There is no 3.55.1.

## Result

- The WAL's new write order breaks nothing that Zova relies on, after a kill or
  a power loss at any point.
- Three of Zova's own rules did not hold any more and were changed: S4 item 28
  (a write that fails after its first returned row), S4 item 29 (a write that
  Zova has stopped) and #688 (a statement that was refused as busy, now S4 item
  33). They are described below.
- `quick_check` has become stricter in a way that made Zova call healthy files
  damaged. Zova's reading of its findings was changed.
- The other changed items keep what S1 to S4 say about them.

## The WAL: page first, then frame header (`walWriteOneFrame`)

Before, a frame's 24-byte header was written first and its page second. Now the
page comes first. Only a padding frame that reaches the sync point is still
written in the old order. `walFrames`, `walWriteToLog`, `walCheckpoint`,
`walRestartLog`, `walRewriteChecksums`, `sqlite3WalBeginWriteTransaction` and
`struct WalIndexHdr` are unchanged. `walWriteOneFrame` joins the checked items.

A frame counts only if its header has the WAL's salts and a checksum over the
header, the page and all frames before it. So in both orders a frame becomes
valid with its last write.

| Zova code | After a kill between the two writes | Holds |
| --- | --- | --- |
| `walScan`, past the end of the file | The header area reads as zeros, the salts differ, the scan ends. `unread` stays false. Before, it became true ("can have been a commit"). The frame was never complete, so it was no commit | yes |
| `walScan`, over the frames of an older generation | The old header has other salts, the scan ends | yes |
| `walScan`, over rolled-back frames of this generation | Old header, new page: the checksum fails, `unread` becomes true, as with the old order | yes |
| the same, and the new page equals the old one | The old frame is there unchanged. Its checksum is chained to the frames before it, so it counts only if they are the ones it was written after | yes |
| `walTail` | As `walScan`; its chain starts at the WAL header's checksum | yes |
| `observeWalWrite`: which write is a header | It goes by the length 24. No page is that small | yes |
| `observeWalWrite`: a write without a reservation | Refused at the first write of the frame, now the page | yes |
| `observeWalWrite`: a commit frame outside a commit | Refused at the header, now after its page was written behind the last valid frame. No valid header is there, so nobody reads it, as with a spilled frame | yes |
| `observeWalWrite`: `commit_frame`, `any_commit_frame` | Set at the header. If the page write of a commit frame fails, they now stay false. No commit frame has reached the file then | yes |
| `writeThrough`, prepared transactions | The prepare's other salt goes into the 24-byte header whatever its turn. Phase two reads the frames after all are written | yes |
| `tornPageCheckpointed` | Relies on a checkpoint in ascending page order. The WAL iterator was rewritten and still returns pages in that order, the newest frame of each | yes |

Power loss: without a sync, the writes of a frame may reach the disk in any
order, so nothing may rely on one. Zova relies on none, and its simulated power
loss drops, tears and scatters each unsynced write on its own, which covers both
orders. Crash and failure points that are counted in writes now stop at the
other half of a frame, so the same number is a different case.

`walIndexRecover` starts the checksum of an empty WAL from the header's instead
of 0. Zova does not read that field for an empty WAL.

## The 18 changed items and the missing one

| Item | Inventory | What changed | Verdict |
| --- | --- | --- | --- |
| `vdbeCloseStatement` | S4.26, 27 | Now `sqlite3VdbeCloseStatement` itself. The check for an open savepoint moved to `sqlite3VdbeCloseStatementIfNeeded` | Zova called it only to close the savepoints of open writes early. That code is removed (S4.28 below). The inventory and the checker take the new names |
| `sqlite3VdbeCloseStatement` | S1 | As above; the caller must know that the savepoint is open and the newest | Holds |
| `sqlite3VdbeHalt` | S1, S4.25, 28, 31 | A value that is too big undoes the statement, or everything if it has no savepoint. A postponed schema reset runs when no statement is active | S4.25 and 31 hold. S4.28: see below |
| `OP_ResultRow` | S4.27 | Releases the statement's savepoint at its first row | S4.27 holds: the savepoint may go then. S4.28: see below |
| `struct Vdbe` | S2 | `expired` is a byte; a new field for bindings | Holds, names and values as before |
| `sqlite3VdbeMakeReady` | S4.28 | A test switch can also ask for a savepoint | Holds |
| `struct sqlite3` | S2 | `bPendingSchemaReset`, `nSchemaLock` new; `dbOptFlags` wider | Holds, the fields read keep their names and meaning |
| `struct VdbeOp`, `P4_FUNCCTX` | S2, S4.17 | Two kinds of P4 are gone, others have new numbers | Holds, only names are used |
| `OP_Transaction` | S4.16, 18, 21, 30 | A busy file ends the statement through the common error path, still as busy, and its reset reports that again. The schema reset leaves the statement itself out | Does not hold for #688, see S4 item 33 below |
| `OP_SetCookie` | S4.11, 22, 29 | Refused while a statement is being prepared | Holds: a refused change writes no cookie |
| `OP_ParseSchema` | S4.29 | Can load a whole schema for `ALTER TABLE`; expires the other statements that use it | Holds for S4.29: it becomes a no-op in a stopped write |
| `sqlite3FinishCoding` | S4.16, 27 | A flag replaces a pointer | Holds |
| `sqlite3CreateFunc` | S4.17 | An assertion | Holds |
| `struct Trigger` | S2 | One field new | Holds |
| `sqlite3FinishTrigger` | S4.12 | Limits on the number of steps; shadow tables. It still puts a new trigger first | Holds |
| `sqlite3TriggerList` | S4.13 | The `RETURNING` trigger of the statement always comes first, then the TEMP triggers, then the table's | Holds: `zova_triggers_first` refuses a table with a TEMP trigger and does not count `RETURNING` |
| `sqlite3PagerCommitPhaseOne` | S4.4 | One more sync of a rollback journal | Holds: not on the WAL path |
| `dbpageUpdate` | write path | Page numbers are checked in 64 bits | Holds: Zova's module has its own checks |

## Three rules that were changed

### S4 item 28: a write that fails after its first returned row

The savepoint of a write with `RETURNING` now ends at its first row, but
`usesStmtJournal` stays set. If a later step of that write runs out of memory or
disk space, or meets a value that is too big, `sqlite3VdbeHalt` chooses to undo
the statement alone and finds no savepoint. The same if the savepoint does not
close at the first row, because a virtual table fails. In a transaction the
write would report an error and keep its rows.

Now `zova_step` and `zova_reset` roll everything back when a write fails at its
first row or later. The maintainer has decided so, because a caller can notice:
with 3.53.4 such a failure undid the write alone if nothing else had been
written since its first row, and the transaction went on. Now the transaction is
lost, as it was already in all other cases, and `Conflict` follows until
`rollback()`. Outside a transaction the write reports its own error, saves
nothing and leaves nothing behind.

What Zova did for #839 and #841 is no longer needed and was removed: closing the
savepoints of open writes before another write starts, and keeping their number
at a `BEGIN`. No open write has a savepoint now.

### S4 item 29: a write that Zova has stopped

`zova_stop_writes` sets `expired` to 1 so that the write fails with an abort
where it next opens a table or uses a cursor. `OP_TypeCheck`, and `OP_Insert`
and `OP_Delete` while an update or pre-update hook is set, now look at `expired`
first and end with `SQLITE_SCHEMA`. `sqlite3_step` answers that by preparing the
statement again and running it from the start. So a stopped `UPDATE` of a
`STRICT` table, or with a hook, and a stopped write into a `STRICT` table
`WITHOUT ROWID` called the caller's function again. An insert into a table with
rowids and a delete use their cursor first and stopped as before.

Now `zova_stop_writes` takes that check out of the stopped program:
`OP_TypeCheck` does nothing, and `OP_Insert` and `OP_Delete` lose the table that
they hand to the hook. The next use of the cursor then fails as before. A caller
notices nothing.

### S4 item 33: a statement that was refused as busy

Until now SQLite left such a statement running, and Zova reset it, so that only
the refused step reported `Busy` (#688). Now SQLite ends the statement itself.
Zova saw nothing left to reset, and the next `reset()` reported `Busy` again. A
cached statement was dropped for the same reason. The #688 tests found this; the
first version of this review had missed it.

Now Zova resets such a statement also when it has ended (`zova_refused`). A write
whose commit was refused, and a `RELEASE` or `COMMIT` beside open writes, still
report their error again at the reset, as before. A caller notices nothing.

### S4 item 35: a schema change that failed beside an open statement

When a schema change fails or is rolled back, the parsed schema is no longer the
one on disk. 3.53.4 dropped it at once. 3.55.0 waits until no running statement
uses that database. Until then every other statement of the handle failed with
"database schema has changed", or with `Corrupt` after one failed read of the
schema. A refused `ALTER TABLE ... ADD COLUMN` beside an open query was enough;
no failure of the disk or of memory was needed. No data was wrong. The random
tests found it, and this review had missed it: it had called the reset "only
later".

Now `zova_reset_schemas` drops that schema before the next statement is prepared
or stepped, in every place where Zova prepares one. Two kinds of open statement
still point into the old schema, so it stays while they are open: an `EXPLAIN` of
a write, and a raw blob handle for writing, which Zova itself does not offer. A
caller notices only the first: beside such an open `EXPLAIN`, a failed schema
change still makes other statements fail until it ends.

## `quick_check` also compares the key order of `WITHOUT ROWID` tables

With 3.53.4 only `integrity_check` compared the primary keys of neighbouring
rows of a `WITHOUT ROWID` table. Now `quick_check` does it too: "row not in
PRIMARY KEY order for t", once for each row that is out of order. The new counts
of partial indexes are in `integrity_check` only.

Such a table is stored in the order of its key's collation. Zova checks files
without the application: with a stand-in that compares bytes for a collation that
is not registered, and with SQLite's own `NOCASE` when the application has
replaced it. So a healthy table looked unordered, and these failed with `Corrupt`
or a damage report: `migrateDatabase`, the verification of `backupTo`,
`compactTo`, `restoreBackup` and `convertSqliteToZova`, `zova check`, `zova
doctor` and `zova salvage`. The first version of this review had missed it; the
#799 test found it.

Now Zova passes over that finding if the key uses a collation other than
`BINARY`, which cannot be replaced. For a `BINARY` key it is damage. `quick_check`
is asked for every finding, because it stops at 100 by default and would not
reach damage in a later table. `zova check --deep` still says that it cannot
decide about such an order, as before.

A caller notices one thing: a `BINARY` key in the wrong order is now also found
by `zova check` without `--deep`, and by the calls above.

## Other changes that touch Zova

- `zova_schema_loads` grows when a schema is dropped and read again. Until then
  the parsed schema is the old one and its cookie too, so change capture still
  sees a schema change when the parsed schema changes (S4 item 11).
- `sqlite3RollbackAll`, `sqlite3CloseSavepoints`, `OP_AutoCommit`,
  `OP_Savepoint`, `vdbeCommit`, `btreeEndTransaction`, `sqlite3VtabSync`,
  `sqlite3VtabSavepoint` and the r-tree and FTS5 functions of S4 item 31 keep
  what the inventory says.
- FTS5 ends the open queries of a table when everything is rolled back, and does
  not save its pending terms at a savepoint that opens inside its own update.
- On Linux a temporary file has no name at all. Zova's file layer passes such an
  open on and keeps no name for it.
- `immutable=1` opens the file read-only from the start. Zova uses it only for
  reading.
- The Windows file layer keeps `CreateFileW` under that name, which Zova
  replaces.
- A `CREATE INDEX` or `ALTER TABLE` is refused while another statement of the
  same connection writes to the table. #924 names this for the documentation.
- A statement that compares a column with a parameter, and does not use that
  comparison with every index that it considers, is prepared a second time when
  the parameter changes to or from 0 or 1. The first graph of a database has the
  key 1, and so has the first tracked table.

## Statements that were prepared twice

SQLite prepares a statement again when a bound value could change its estimate
of the rows. For `limit ?` and `offset ?` it always did, at every new value. For
`column = ?` 3.55.0 does it when the value changes to or from 0 or 1. With `+?`
it does not look at the value.

A build that logs each such second preparation ran 19 test files. All
parameters that caused one have `+?` now, and the same `limit ?` elsewhere:

| Where | Parameters |
| --- | --- |
| Writes of nodes and edges, the next order | `graph_key` |
| Neighbours, degrees, walks, scans and batches of a graph, also for extensions | graph, node and edge type key, the scan's first position, `limit` |
| Change tracking: state, consumers, pages, clean-up after an `ack` | tracking id, `limit` |
| Online index builds | `limit`, `offset`, tracking id |
| Vector changes, and vectors read by an extension | collection key, `limit` |
| Key-value scans, `zova inspect` lists | `limit` |

In 31,731 runs of these statements on the tables of the tests, the program was
the same with `?` and `+?`, apart from the steps that read the limit itself: the
same tables and indexes, in the same order. After the change the
same tests log no second preparation of a statement of Zova.

A program's own SQL can meet both cases. The cost is one preparation, and the
result is the same.

## What a caller notices

The words for the release notes and `docs/concurrency.md`:

- A write with `RETURNING` that fails after it returned its first row now rolls
  back the whole transaction. The write reports its own error, and later calls
  fail with `Conflict` until the program calls `rollback()`. Before, the write
  was sometimes undone alone and the transaction went on. Without a
  transaction, nothing of the write is saved, as before.
- While a write with `RETURNING` still has rows to return, `CREATE INDEX` and
  `ALTER TABLE ... ADD COLUMN` on the same table fail with `Locked`. `ALTER
  TABLE ... DROP COLUMN` fails with `Locked` while any other statement of the
  connection has rows left. Finish or reset the statement first, then repeat the
  schema change. The open write and the transaction go on.
- Accepted by the maintainer on 2026-12-30: a single-row `INSERT` in a
  transaction, in which SQL computes a value, or whose row as a whole is, over
  SQLite's length limit (1,000,000,000 bytes unless set lower), rolls back the
  whole transaction. See the table below. The error is the same as before,
  `SqliteError` with "string or blob too big".

| Too big, in a transaction | 3.53.4 | 3.55.0 |
| --- | --- | --- |
| `INSERT` of one row, on disk | Only the insert fails, the rest is committed | All rows of the transaction are gone; the next write and `commit()` fail with `Conflict` until `rollback()` |
| `INSERT` of one row, in memory | Only the insert fails, the rest is committed | All rows of the transaction are gone, and no transaction is open: later writes are saved one by one |
| `INSERT` of several rows or with `RETURNING`, `UPDATE`, `DELETE` | Only the statement fails | The same |
| A value over the limit that is bound to a parameter | The bind fails | The same |

  Outside a transaction nothing changes: the statement fails, saves nothing, and
  the next write is saved.

  The cause is `sqlite3VdbeHalt`, which now undoes a write for such a value, and
  undoes everything if the write has no savepoint. An `INSERT` of one row has
  none. To keep the old result, Zova would have to open one for each of them;
  its cost has not been measured.

Stricter rules, each measured with both versions:

| Statement | 3.53.4 | 3.55.0 |
| --- | --- | --- |
| `Blob.open` for writing, on a column that the `WHERE` of a partial index names | Opens | "cannot open indexed column for writing" |
| `ALTER TABLE ... RENAME COLUMN` from or to `rowid`, `oid` or `_rowid_`, and `ADD COLUMN` with such a name, on a table with rowids | Works | "cannot rename to rowid alias", "cannot rename from rowid alias", "cannot add rowid alias". `CREATE TABLE` still takes such a column |
| `ON CONFLICT (b, c)` when the only unique index is on `(b, b)` | Does nothing or updates | "ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint" |
| A trigger with more than 65,000 statements | Works | "trigger ... contains too many steps" |

Two more limits come from reading only: 10,000,000 objects in a schema and
50,000 uses of common table expressions in a statement. 50,001 that are only
declared still work.

## Shown by tests

All on Linux. No Windows or macOS machine has run this yet.

- **Q4:** `test-sqlite-page-apply` passes, also with `-Dsqlite-invariants=true`,
  and so does `scripts/check-generated-c-sanitizers.sh`.
- **S4 item 28:** 81 cases of a write with `RETURNING` that fails while others
  are open or were written: none wrong, and 63 wrong with the rule taken out
  (`open-write-fails-alone`). A virtual table that refuses to give up the
  savepoint at the first row is a case of its own.
- **Crash points:** a test that counts WAL writes finds the torn commit of #555
  one write later than before, because a frame's page now comes first. What it
  proves is the same: the commit is there whole or not at all.
- **A schema change beside an open statement:** `tests/sqlite_rollback.c` runs
  seven undone changes beside 16 kinds of open statement, and with each of the
  first 40 memory allocations failing. It fails without the comparison of the
  cookies, and reads freed memory (address sanitizer) without either exception.
- **Query plans:** the index of an online build's backlog is now used as a
  covering index.
- **#863** is gone: its test fails with 3.53.4 and passes now. **#869** and
  **#883** are still there.
- **Key order in `quick_check`:** four tests in
  `src/migration_damaged_source_tests.zig` and one of the CLI fail without the
  change. Tests also fail if Zova asks for only 100 findings, or passes over the
  order of every table.
- **One database, both versions:** a set with a main and three store files was
  read, written and closed or abandoned in turn by alpha.4's engine with 3.53.4
  and by this one, ten rounds. It holds a partial index, a `WITHOUT ROWID` table
  with `NOCASE`, a `STRICT` table, full-text and r-tree tables, objects, vectors
  and a graph. Each round read all rows of the ones before, also from a WAL that
  the other version had left. Both versions' `zova check --deep` pass at the end,
  and the format is still 16.
- **Browser package:** its build called a start function of SQLite's by a name
  that is no longer global, and preprocesses the JavaScript files with the
  settings that 3.55.0 needs. The package's tests pass in Chromium and Firefox,
  the migrations from formats 9 to 15 included.
- **Instructions:** 47 operations on tables, indexes, full-text and r-tree
  tables, objects, vectors, graphs, key-values, transactions over four files,
  checks and backups, with 3.53.4 and 3.55.0, one run each. The ratio of the two
  is between 0.93 and 1.03; `ALTER TABLE` needs 0.70. Before the change to the
  graph statements, graph writes stood at 1.14 and commits over four files at
  1.20.
- **Time:** compared on 2026-12-31 on a quiet computer, 15 pairs of runs, both
  versions in turn, 46 operations with the same results. No change that a user
  would notice. Most operations are within 5%.

  | Operation | 3.53.4, ms | 3.55.0, ms | Time | Instructions | Reason |
  | --- | --- | --- | --- | --- | --- |
  | Full scan with `LIKE`, 20 x 100,000 rows | 228.9 | 248.7 | +7.6% | +1.2% | About half is the position of the code in the program: +3.8% cycles in another build of the same code |
  | Prepare a statement, 20,000 x | 160.9 | 172.5 | +7.2% | +2.0% | The parser and planner do a little more, with 20% more wrong branch predictions: 0.6 us for each statement |
  | Vector search, 50 x | 812.2 | 852.7 | +4.9% | -0.2% | The position of the code: the loop over the values is the same machine code in both, at another address |
  | Checkpoint | 168.8 | 224.9 | +44.7% | +0.3% | The disk: single runs take 47 to 296 ms and 59 to 712 ms. In memory both take 3.7 ms |
  | Full-text search, 2,000 x | 29.5 | 33.9 | +13.4% | -1.0% | Scatter: the fastest runs take 28.7 and 29.0 ms |
  | Neighbours of a graph node, 20,000 x | 1238.3 | 588.8 | -52.6% | -60.8% | No second preparation, see above |
  | Key-value writes, 20,000 x | 256.2 | 222.4 | -14.4% | +1.8% | |
  | `INSERT ... SELECT`, 100,000 rows | 152.2 | 135.8 | -14.1% | -7.3% | |

  Joins, `GROUP BY`, range selects, selects by index and `quick_check` are 4 to
  5% slower with -2.6% to +3.7% instructions. These were not looked at one by
  one.
