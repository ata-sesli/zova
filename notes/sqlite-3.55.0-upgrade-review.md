# SQLite 3.55.0: review of the internals that Zova relies on

Refs #924. This is the Q3 review of `src/zova_sqlite_inventory.md` for the move
from SQLite 3.53.4 to 3.55.0, written before the engine code was changed.
Everything here comes from reading both amalgamations and Zova's code. What only
a run can show is in "To be shown by tests", with its result once it has one.

| | |
| --- | --- |
| Version number | 3055000 |
| Source ID | `2026-12-07 14:18:39 c63252be05c68d554991a6c822b67595ea358916c16f2c27d1c611000e56a985` |
| SHA3-256 of `sqlite3.c` | `0ec0baba5c3f7d2a1b50193495f90d4336bf218d7d10ee29af0c7dedf16d3156` |

There is no 3.55.1.

## Result

- The WAL's new write order breaks nothing that Zova relies on, after a kill or
  a power loss at any point.
- Two of Zova's own rules no longer hold as they stand and need a change:
  S4 item 28 (a write that fails after its first returned row) and S4 item 29
  (a write that Zova has stopped). Both are described below.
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
| `vdbeCloseStatement` | S4.26, 27 | Now `sqlite3VdbeCloseStatement` itself. The check for an open savepoint moved to `sqlite3VdbeCloseStatementIfNeeded` | Holds: `zovaGiveUpSavepoint` makes the same check before the call. The inventory and the checker take the new names |
| `sqlite3VdbeCloseStatement` | S1 | As above; the caller must know that the savepoint is open and the newest | Holds |
| `sqlite3VdbeHalt` | S1, S4.25, 28, 31 | A value that is too big undoes the statement, or everything if it has no savepoint. A postponed schema reset runs when no statement is active | S4.25 and 31 hold. S4.28: see below |
| `OP_ResultRow` | S4.27 | Releases the statement's savepoint at its first row | S4.27 holds: the savepoint may go then. S4.28: see below |
| `struct Vdbe` | S2 | `expired` is a byte; a new field for bindings | Holds, names and values as before |
| `sqlite3VdbeMakeReady` | S4.28 | A test switch can also ask for a savepoint | Holds |
| `struct sqlite3` | S2 | `bPendingSchemaReset`, `nSchemaLock` new; `dbOptFlags` wider | Holds, the fields read keep their names and meaning |
| `struct VdbeOp`, `P4_FUNCCTX` | S2, S4.17 | Two kinds of P4 are gone, others have new numbers | Holds, only names are used |
| `OP_Transaction` | S4.16, 18, 21, 30 | A busy file ends the statement through the common error path, still as busy. The schema reset leaves the statement itself out | Holds |
| `OP_SetCookie` | S4.11, 22, 29 | Refused while a statement is being prepared | Holds: a refused change writes no cookie |
| `OP_ParseSchema` | S4.29 | Can load a whole schema for `ALTER TABLE`; expires the other statements that use it | Holds for S4.29: it becomes a no-op in a stopped write |
| `sqlite3FinishCoding` | S4.16, 27 | A flag replaces a pointer | Holds |
| `sqlite3CreateFunc` | S4.17 | An assertion | Holds |
| `struct Trigger` | S2 | One field new | Holds |
| `sqlite3FinishTrigger` | S4.12 | Limits on the number of steps; shadow tables. It still puts a new trigger first | Holds |
| `sqlite3TriggerList` | S4.13 | The `RETURNING` trigger of the statement always comes first, then the TEMP triggers, then the table's | Holds: `zova_triggers_first` refuses a table with a TEMP trigger and does not count `RETURNING` |
| `sqlite3PagerCommitPhaseOne` | S4.4 | One more sync of a rollback journal | Holds: not on the WAL path |
| `dbpageUpdate` | write path | Page numbers are checked in 64 bits | Holds: Zova's module has its own checks |

## Two rules that need a change

### S4 item 28: a write that fails after its first returned row

The savepoint of a write with `RETURNING` now ends at its first row, but
`usesStmtJournal` stays set. If a later step of that write runs out of memory or
disk space, or meets a value that is too big, `sqlite3VdbeHalt` chooses to undo
the statement alone and finds no savepoint. In a transaction the write would
report an error and keep its rows. `zova_step` prevents that today only for a
write that waits while another one starts, because until now only Zova ended the
savepoint early.

Needed: `zova_step` clears `usesStmtJournal` of a write as soon as it has
returned a row. Such a failure then rolls the whole transaction back, as it
already does for a write that waits. The savepoint can also fail to close at the
first row; the transaction has to go then too.

What a caller would notice: today, a failure at a later row of such a write in a
transaction undoes that write alone, and the transaction goes on. This is a
question for the maintainer.

### S4 item 29: a write that Zova has stopped

`zova_stop_writes` sets `expired` to 1 so that the write fails with an abort
where it next opens a table or uses a cursor. `OP_TypeCheck`, and `OP_Insert`
and `OP_Delete` while an update or pre-update hook is set, now look at `expired`
first and end with `SQLITE_SCHEMA`. `sqlite3_step` answers that by preparing the
statement again and running it from the start. So a stopped write into a
`STRICT` table, or on a connection with change capture, would run once more
instead of failing.

Needed: `zova_stop_writes` takes that check out of the stopped program:
`OP_TypeCheck` does nothing, and `OP_Insert` and `OP_Delete` lose the table that
they hand to the hook. The next use of the cursor then fails as before. A caller
notices nothing.

## Other changes that touch Zova

- A schema that is used by a running statement is reset only after that
  statement. `zova_schema_loads` grows when the reset happens. Until then the
  parsed schema is the old one and its cookie too, so change capture still sees
  a schema change when the parsed schema changes (S4 item 11).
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

## To be shown by tests

- A write with `RETURNING` that fails at a later row, in a transaction and
  outside one, and one whose savepoint does not close.
- A stopped write into a `STRICT` table and one with change capture.
- Q4: `zig build test-sqlite-page-apply` with and without
  `-Dsqlite-invariants=true`, and `scripts/check-generated-c-sanitizers.sh`.
- Crash and failure tests whose points are counted in WAL writes.
- A busy file at the start of a statement, and a schema that another process
  changes while a query is open (#824).
