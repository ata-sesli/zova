# Open statements, transactions and SQL functions

The design for #839, #841, #844, #854, #855, #857, #859, #860, #866 and the
verification session's findings 9 and 10.

- **First half:** what happens today, at commit 4f705717 (the head of
  ata-sesli/zova#853), and the alternative that was put to the user.
- **Second half, from "The decision" on:** what will be built. Nothing in the
  product has been changed yet.

## How the table was made

A throwaway test program ran 10,642 combinations on that commit: each handle
state against each event, then the open statements were ended, later writes were
made, and the database was opened again and its rows compared with what each
statement had reported. 401 combinations gave a wrong result. All of them belong
to an issue below or are listed under "Seen for the first time".

- **Places:** in memory; one file; main with a bound vector store (two files).
- **Marks:** no mark means observed in that program. **[issue]** means taken
  from the issue's own steps, not repeated here. **[code]** means read from the
  code, not run. **Unknown** means exactly that.
- **Not covered by the program:** I/O errors, a full disk, low memory, `Busy`
  that ends by waiting, a killed process, prepared transactions, TEMP tables, a
  plugin's own calls, the C ABI and the bindings.
- The function in these runs hides its own error from the outer statement. A
  second run of all combinations had a function that passes it on.

## Rules that every cell has to meet

1. A statement that reported success has its rows in the transaction, or saved
   if there is none, unless the caller rolls back.
2. A statement that failed leaves nothing, and neither do the writes of its SQL
   functions, in any file. `OR FAIL` and `RAISE(FAIL)` keep SQL's rule. (User,
   #844.)
3. An open write whose rows were rolled back because of a failure says so at its
   next step or its end: `Conflict` on files, a general SQL error in memory.
   (User, #841.) `ON CONFLICT ROLLBACK`, `RAISE(ROLLBACK)` and the caller's own
   `rollback` are not failures in this sense.
4. A caller's transaction that ends without the caller asking for it is reported
   with `Conflict` on files until `rollback()`. (#837.)
5. A refused call changes nothing.
6. When nothing is open, the handle holds no lock and no old view.
7. If several errors apply, the caller gets the one that says that rows are not
   saved.

## The table

### 1. The caller's own statement or call, not inside a function

States: **N** nothing open; **Q** a query with rows left; **W** one or two open
writes (`RETURNING` with rows left), also beside a query; **T** in a transaction
(`begin` or a savepoint) with nothing or only queries open; **TW** in a
transaction with open writes.

| Event | N | Q | W | T | TW | Must happen | Issue |
| --- | --- | --- | --- | --- | --- | --- | --- |
| write that succeeds | right | right | right; two files: see `commit()` below | right | right alone. Two open writes that end in the order they started: later rows can disappear, `commit()` returns ok **[issue]** (`sqlite.zig` 1652 ff., the numbered savepoints) | rule 1 | #841 |
| write that fails (`ABORT`) | right | right | right | right | right alone; after #839 or #841 it takes earlier rows with it | rule 2 | #839 #841 |
| `OR FAIL`, `RAISE(FAIL)` | right | right, but if the commit of the kept rows is refused, the caller gets `Constraint` **[issue]** (`stepUnheld`, the call of `endStatementRead` keeps SQLite's error) | same as Q: unknown | right | right | rule 7: the refusal, `Conflict` for example | #860 |
| `OR ROLLBACK`, `RAISE(ROLLBACK)` | right | right | everything open is rolled back. In memory the open writes end with ok. On files the first one ends with `Conflict`, the second with ok (`cwal.zig` `startWriter`/`checkKept`: one writer is remembered) | the transaction ends, SQLite's rule | same, all open writes end with ok | the same for every open write; decision 1 | new, same cause as finding 9 |
| write to FTS5 or R-Tree | right | right; if the first of two open queries ends first, the handle keeps the hidden read (`cwal_set.zig` 1948): others get `Busy` | beside a query that ends first: the same | right | right | rule 6 | #854 |
| `create table` | right | right | right | right | right | rule 1 | – |
| `begin()`, `begin`, `beginImmediate()` | right | right; `begin immediate` fails with `Misuse` on files, documented | the transaction starts and takes the open write in, but the count of statement savepoints starts again: a later failing statement also undoes the open write, `commit()` returns ok. Wrong with two open writes, or with an older open query beside one; also with a new query in memory (`sqlite.zig` 1005, `cwal_set.zig` 1549) | refused | refused | rule 1 | #839 |
| `savepoint` | right | right in memory and as SQL; the call fails with `Misuse` on files, decision 3 | refused with `Busy` | right | refused with `Busy` | rule 5 | – |
| `release` of an open savepoint | – | – | – | right | refused with `Busy` | rule 5 | – |
| `release` of an unknown savepoint | refused | refused | refused | refused | refused. If it runs out of memory, the transaction is gone, the open writes end with ok and the next write is saved by itself: 4 of 54 failing allocations. `release` of an open savepoint, inner or outer, does the same (`sqlite.zig` `endsTransaction` 717, see "Finding 10") | rule 4 | finding 10 |
| `rollback to` | – | – | – | right | right | rule 1 | – |
| `commit()` or `commit` | refused | refused; as SQL on files it returns ok and ends the hidden read, decision 3 | refused, but on two files the markers of the open write are cleared: it ends with `Misuse`, and a write that had returned ok is gone too (`cwal_set.zig` `prepareCommit` 2016, `endCommit` 2091). The call `releaseSavepoint` with a name that is not open does the same; `commit` and `release` as SQL text and `rollback()` are right | right | refused with `Busy` | rule 5 | #855 |
| `rollback()` or `rollback` | refused | on files it returns ok, decision 3 | refused, the open writes go on | right | the transaction ends, the open writes end with ok (SQLite's rule) | – | – |
| checkpoint | right | `Locked` | `Locked` | `Locked` | `Locked` | rule 5 | – |
| interrupt | right | the query ends with `Interrupt` | the writes are rolled back and say `Interrupt` | right | the transaction is gone; on files the next statement gets `Conflict`, one open write says `Interrupt`, the other `Conflict` | rules 3 and 4 | – |
| another handle commits | right | the next write here gets `Conflict` | the other handle gets `Busy` | `Conflict` or `Busy` | `Busy` for the other handle | – | – |
| `Conflict` in a statement | right | right | all open writes must say so: only one is remembered **[code]** | rolled back at once, `Conflict` until `rollback()` (#837) | same | rules 3 and 4 | finding 9 |
| no memory while the markers are written | – | – | everything is rolled back, one open write ends with `Conflict`, the other with ok though its change is gone **[issue]** (`cwal.zig` `markOpenWrite` 11870) | – | – | rule 3 | finding 9 |
| no memory while a row is read | right | unknown | unknown | the failing write alone is undone, or the whole transaction with `Conflict` (#837) | #841 decides it; on branch 21e0ad86 | rules 2 to 4 | #841 |
| I/O error, full disk | tests of #837 | #860 for `OR FAIL`; else unknown | unknown | tests of #837 | tests of #837 for one open write, two unknown | rules 2 to 4 | – |
| `withSavepoint("s")` whose callback releases its own `s`, then fails | – | – | refused | with an outer `s` of the caller: rolls back to and releases the caller's `s`; only the callback's error is returned (`sqlite.zig` `hasSavepoint` 1151 looks for the name only). If the callback succeeds, the caller's `s` is released and the call returns ok. If the callback leaves a second `s` open and fails, only that one is undone | same | rule 5: count the savepoints of that name | new |
| `prepareTransaction` and the other calls for prepared transactions | #410 tests | unknown | unknown | #410 tests | unknown | rule 5 | – |

### 2. The same event inside an SQL function

"Outer" is the statement that calls the function. Whether a query or an open
write of the caller is open beside it made no difference unless noted.

| Event in the function | Outer is a query | Outer is a write that succeeds | Outer is a write that then fails | Outer is a write into a table with a trigger | Must happen | Issue |
| --- | --- | --- | --- | --- | --- | --- |
| write that succeeds, same or other file | right | right | undone with it, right | right | rules 1, 2 | – |
| write left open (`RETURNING`) | right | right | nothing open outside a transaction: the rows that the outer write had inserted before the failure stay. In every other state all is undone, but the function's statement ends with ok | right | rules 2 and 3 | #844 case 1 |
| write that fails | right | right | right | right | rule 2 | – |
| `OR FAIL` with a duplicate | its earlier rows stay | same | two files, outer write in the other file: the function's earlier row stays (17 of 18). One file: undone | same as a write that succeeds | rule 2 | #857, not only FTS5 |
| write to FTS5 | right | right | outer write in another file: the row stays, its index entry is missing, `integrity_check` fails (17 of 18) | right | rule 2 | #857 |
| write to R-Tree | beside a query and an open write: hidden read stays (#854); without them **[issue]** when the outer query fails | same | same | same | rule 6 | #854 |
| `create table` | right | right | undone, right | right | rule 2 | – |
| `begin`, `begin()` | right; SQL `begin` fails on files outside a transaction, the call works | the transaction stays open after the outer write, right | outside a transaction: the outer write's earlier rows stay. In memory always, on files unless a query with rows left is open beside it | the transaction stays open, right | the transaction and everything in it is undone; `Conflict` until `rollback()` on files | #844 case 2 |
| `savepoint`, `release` | as in table 1 | refused with `Busy` | same | same | rule 5 | – |
| `commit` | as in table 1 | refused | refused | refused | rule 5 | – |
| `rollback`, `rollback()` in a transaction | ends it, right | outer write fails (`SqliteError`) and leaves nothing, right | fails, right | **outer write returns ok after the rollback.** One file: its rows are gone. Memory and two files: its rows are saved. (Which one depends on the pages used, see the issue.) `cwal_set.zig` `onConflict` 2127, `sqlite.zig` 1052 | the outer write fails and leaves nothing; the handle's later writes are saved | #859 |
| `OR ROLLBACK` or `RAISE(ROLLBACK)` on a duplicate | right | fails, right | fails, right | as the row above, also outside a transaction. Outside one with nothing or a query open, on files: outer write returns `Conflict`; on two files its rows are saved all the same | same | #859; right in all 108 combinations if the function passes its error on |
| `rollback to s` | right | outer write fails, right | fails, right | outer write returns ok and its rows are saved. Not a loss, but different from a table without a trigger | refused (D1) | new |
| I/O error in the function's own query, or no memory there | unknown | outer write fails, right | fails, right | as `rollback`, if the function hides the error; see "A function that only reads" | same as `rollback` | #859 |
| I/O error or `Conflict` in the function's write | unknown | unknown | unknown | as `rollback` **[issue]** | same as `rollback` | #859 |
| interrupt | outer ends with `Interrupt` | same, and the transaction is gone; right | same | same | rules 3, 4 | – |
| no memory | unknown | tests on branch 21e0ad86 | tests on branch 21e0ad86 | unknown | rules 2 to 4 | – |
| another handle commits to another file | right | right; beside a query the outer write gets `Conflict` | right | as write | – | – |

### 3. Inside a trigger's own SQL

A trigger's program runs as part of the statement that fired it. `RAISE(ABORT)`,
`RAISE(FAIL)` and `RAISE(ROLLBACK)` in a trigger stop that statement, so #859
needs a function (or a virtual table) that runs a statement of its own.
`RAISE(ROLLBACK)` without a function was right in all 18 states with nothing or
a query open. SQL text cannot contain `begin`, `commit` or a savepoint inside a
trigger.

### Seen for the first time

- **Two open writes outside a transaction, then `insert or rollback` fails:** on
  files the first open write says `Conflict`, the second says ok, though both
  lost their rows (40 combinations). In memory both say ok.
- **`OR FAIL` inside a function, outer write fails in another file:** the row
  that `OR FAIL` kept stays. The cause is that of #857, without FTS5.
- **#859 in memory:** the outer write goes on after the rollback and its rows
  are saved. So it is not limited to files.
- **#859 outside a transaction on two files:** the outer write returns
  `Conflict`, but its rows are saved.

### Questions that the table left for the second half

They are answered in "What callers will notice".

1. `OR ROLLBACK` beside open writes: the decision for #841 leaves it as it is.
   It is not one behaviour today: one open write is told, a second is not.
   Proposal: on files all of them say `Conflict`. In memory nothing changes.
2. On files, beside an open query outside a transaction, `savepoint` works as
   SQL and fails as a call, and `commit` (SQL only) and `rollback` return ok
   though there is no transaction. No rows are lost. Proposal: leave it; it isn't part
   of these bugs.
3. `rollback to` in a function of a write with a trigger. Proposal: the outer
   write fails, as without a trigger. It comes with the fix of #859.

### What the wrong cells have in common

| Cause | Cells |
| --- | --- |
| Zova numbers the savepoints of open writes by how many are open, and `begin` starts the count of statement savepoints again | #839 #841 |
| Zova remembers one open write and one set of commit markers for the whole connection | #855, finding 9, `OR ROLLBACK` beside two writes |
| The hidden read is handed to whatever statement is open, also to one that belongs to a virtual table | #854 |
| A statement of a function is undone with the outer one only in the outer one's file, and only if it has ended | #844 #857 |
| A rollback runs while a statement of the same connection is in the middle of its work, and that statement is not stopped in every case | #859 |
| The first error wins, even if the second one says that rows are lost | #860 |
| A name is taken for the savepoint itself | `withSavepoint`; finding 10 (which `release` ends the transaction) |

## Every place that begins or ends a transaction or read by itself

Line numbers are those of commit 4f705717. `cwal.zig` is in `src/cwal/`,
`cwal_set.zig` in `src/database/`. "By itself" means: the program did
not ask for a transaction to begin or end at that moment. The places that only
pass on the caller's own `begin`, `commit`, `rollback`, `savepoint` and
`release` are at the end.

### 1. For the statement that is running

These are the ones that the bugs above go through. All of them act on the whole
connection, not on the statement that caused them.

| Place | What it does | When | Bugs |
| --- | --- | --- | --- |
| `sqlite.zig` `stepUnheld` 1652 | gives an open write a savepoint, or rolls everything back when the write failed and cannot be undone alone | every step | #841 #844 #857 |
| `sqlite.zig` 1784 (`stepUnheld`) | `rollBackAll` for a rollback that was owed | a cleanup failed inside the statement | – |
| `sqlite.zig` `rollBackAll` 527 | ends the transaction and every open write; while a statement is being stepped it is only noted (`setOwed` 508) and done by `settleOwed` 567 | cleanup, `Conflict` | #859 |
| `sqlite.zig` `checkDropped` 558 | does not end anything: finds out that SQLite dropped the transaction and turns it into `Conflict` | reset, finalize, blob close | – |
| `cwal_set.zig` `beginStatementRead` 1657 | starts the hidden read of a query | first step of a query | #854 |
| `cwal_set.zig` `endQueryRead` 1931 | commits or rolls back the hidden read, or hands it to the next open statement (1948, 1951) | the query ends | #854 |
| `cwal_set.zig` `beginStatementWrite` 1674 | starts the write transaction of a single write, or joins the open one | first step of a write | #839 |
| `cwal_set.zig` `joinWrite` 1793 | makes a write part of the open one; clears its commit markers and the remembered writer | second write | #855, finding 9 |
| `cwal_set.zig` `commitStatements` 1867, `commitInRead` 1889, `prepareOpenWrite` 1879 | commit finished writes while a query or a write is still open; write the markers of an open write | a write beside a query, a row of `RETURNING` | #858 #860 |
| `cwal_set.zig` `onConflict` 2127, `endsNow` 2141 | rolls back at once and marks the connection as conflicted | a statement gets `Conflict` | #859 |
| `cwal_set.zig` `endCommit` 2091 | clears the markers, also those of an open write | after every `commit()`, also one without a transaction | #855 |
| `cwal.zig` `markOpenWrite` 11870 | on failure: `begin` and `rollback`, so everything open is gone; only one writer is told | markers of a write to two files cannot be written | finding 9 |
| `cwal.zig` `undoUnfinishedRead` 11890 | `begin` and `rollback` of a `RETURNING` write at its first row | it read an unfinished commit of a dead handle | not checked beside a second open write: it runs only if the write is alone |
| `cwal.zig` `beginInRead` 11710, `commitInRead` 11698, `endReadEarly` 11722, `settleInRead` 11733 | turn the hidden read into a write and back | a write beside a query | #858 #860 |
| `cwal.zig` `joinImmediate` 11638 | `begin` for a write that joins | `begin immediate` beside a read | – |
| `cwal.zig` `autocommit` 11778 | `rollbackOpen` when a one-statement transaction of the protocol fails | the protocol's own statements | – |
| `cwal.zig` `rollbackOpen` 11793 | rolls back; does nothing if an open write runs in autocommit mode | everything in group 2 | – |
| `cwal.zig` `forceRollback` 11808 | rollback without SQL, for an interrupt or no memory | `rollBack` failed | – |

SQLite itself also ends a transaction, and Zova sees it only afterwards: `or
rollback`, `RAISE(ROLLBACK)`, a refused commit (commit hook), an I/O error, a
full disk, no memory, an interrupt inside a write.

### 2. Retries and refusals of the protocol before the caller's work starts

They roll back a transaction that has not done anything for the caller yet:
`cwal.zig` `abandonBegin` 9843 (used by `beginLoop` 10997, `readOnce` 11030,
`listOnce` 11059, `occOnce` 11237, `declaredOnce` 11282), `beginReadAs` 11015,
`cwal_set.zig` `begin` 1544 (the list of stores changed).

They open and end a transaction of their own around one internal job:
`cwal.zig` `listMembers` 9899–9906, `settleSchemas` 11144–11145, `replCut` 5914
and 5935, `replExport` 6151; `cwal_set.zig` `prepareStore` 2575–2581, `enable`
3554–3569, `checkOutstandingPrepares` 3950.

Prepared transactions: `cwal.zig` `prepare` 13763 and 13824, `lookupOutcomeAt`
13855, `forgetOutcome` 13931–13933, `settleDecision` 14048, `settleHold` 14062,
`resolveOutcome` 14156–14200; `cwal_set.zig` `translatePrepare` 4005 and 4022,
`translateOutOne` 4577. **Unknown:** whether each of them is refused beside an
open write or inside a function. `beginPreparable` goes through the same start
check as `begin`; the others were not tested.

### 3. Calls of Zova that need a transaction and start one if there is none

Each uses `startSavepoint` (`sqlite.zig` 1108) or its own `begin`, and on
failure `undoSavepoint` 1123 or `abandonTransaction` 1138. The last two end the
**whole** transaction if the savepoint cannot be undone.

| File | Functions |
| --- | --- |
| `zova.zig` | `withSavepoint` 3210–3231, batch changes 4545–4561, bind and unbind 4965–5073, `beginRead`/`endRead` 4530–4538 (used by `cwalState`, `copySetPages`, `restoreIntoMemory`, `compactTo`, `listStores`, `namedStoreInfo`, `kvGetMany`, `check`, all object, vector and graph reads) |
| `object.zig` | `loadChunk` 690–694, object changes 2242–2260 |
| `kv.zig` | 495–511 |
| `change_tracking.zig` | `load` 442, `track` 522, `untrack` 809, `register` 853, `unregister` 877, `setBudgets` 1016, `read` 1053, `ackTimed` 1215, `maintain` 1244, `reset` 1314 |
| `online_index.zig` | `writeTracking` 1081, `createIndex` 1481, `readLayout` 1530, `snapshot` 1653, `dropIndex` 1677, `batchOnce` 1699, `cancelOnce` 1887, `cancelPlan` 2033, `scanOnce` 2377, `lateRound` 2401, `declareOnce` 2439, `refuse` 2526 |
| `extension.zig` | `install` 318, `rebuild` 366, `upgrade` 410, `drop` 465 |
| `extension_plugin.zig` | `invokeLifecycle` 192, `callOperation` 254, `storage` 455 |
| `vector_maintenance.zig` | 163–218 |
| `replication_standby.zig` | `applyEnvelope` 783, `writeMainAsBefore` 1133 |
| `c_api/fresh_build.zig`, `zova.zig` | fresh build: 229–473, 2924 |
| `database/backup.zig` 504–511, `database/reclaim.zig` 57–61 | a copy of an open database, and `incremental_vacuum`; `src/database_call_beside_write_tests.zig` runs such calls beside an open write |
| `trgm.zig` | none: it uses `insert … select` that inserts nothing, so SQLite undoes it as one statement |

### 4. Work on closed or private copies

From the code, they run on a connection that has no statement of the caller:
during an open, or on a file that Zova opened for itself. `database/migration.zig`,
`relocate.zig`, `drop_lost.zig`, `bound_stores.zig` 327, `commit_protocol.zig`
165, `copy_files.zig`, `cli/salvage.zig`, `cli/common.zig`, `pool.zig` 110 (a
pooled handle that comes back with a transaction open).

### 5. The caller's own calls

`zova.zig` `begin` 2885, `beginImmediate` 2895, `commit` 2935, `rollback` 2942,
`savepoint` 3168, `rollbackToSavepoint` 3181, `releaseSavepoint` 3190;
`sqlite.zig` 1005–1168; the same as SQL text through `stepUnheld`. In
`sqlite.zig`, `endsTransaction` 717 decides whether an SQL statement was such a
call. It takes any `release` as one and does not compare the name (finding 10).

### Finding 10: the cause

An earlier version of this note, and the comment on #841, named
`markOpenWrite`. It does not run there. What happens, traced in all 12 losing
runs:

1. `release i` is taken for a release that ends the transaction, so the commit
   markers are written before it (`stepUnheld`, `prepareCommit`).
2. Writing them runs out of memory, and SQLite rolls the whole transaction back.
3. `stepUnheld` returns the error at once. It never reaches its end, where a
   lost transaction is noticed.

So the transaction is gone and nobody has noted it.

## The alternative: refuse writes and transaction control in a function of a running write

The rule that was checked: while a statement that writes is being stepped on a
handle, an SQL function that it calls gets an error for every writing statement,
`begin`, `commit`, `rollback`, savepoint, `release` and the matching Zova calls
on the same handle. A function of a query may still write.

It was tried with a throwaway switch in `Statement.step`, never committed, and
the same 10,642 combinations.

### Can it be told apart from internal writes?

| Who writes inside a write | Told apart? | How |
| --- | --- | --- |
| FTS5, R-Tree, trigger programs, foreign keys | yes | they run inside SQLite and never go through Zova's `Statement.step`, where the check is. All FTS5, R-Tree and trigger combinations ran unchanged |
| Change tracking (its triggers, functions and virtual tables) | yes | it uses SQLite's own calls inside a write. All tests of change tracking that ran passed with the switch on |
| Vector and graph functions and tables, `zova_notify` | nothing to tell apart | they don't write |
| Trigram functions (`zova_trgm_put`, `_delete`, `_create_index`, `_drop_index`) | only by an exemption | they write through Zova, and Zova's own tests call them in triggers and in `insert … values (…)`. The exemption is a marker that Zova sets around its own function. With an exemption only for their inner statements, three tests of #673 fail, so it has to cover the whole function |
| An older prepared statement, stepped in the function | yes | the check is when a statement starts, not when it is prepared. A write that is already open and only gives its next row isn't refused; it was started outside the function |
| In-memory `exec` | only after a change | it calls `sqlite3_exec` directly when nothing observes the handle. The switch sent it through `Statement.step` |
| Raw SQLite calls of a Zig program on `sqlite_db.handle` | no | they pass Zova by, so the check can't see them |

### Who can do it today, and who would get an error

- **C, Rust, Python, Go, JavaScript, browser: nobody.** The contract already
  forbids any call on the same database from a function (`include/zova.h`, the
  bindings' docs). **[code]** The handle's lock is held during the step and
  isn't recursive, so such a call waits forever; the JavaScript docs say so. In
  the browser a function is a module in the worker and can't reach the database.
- **Plugins: nobody.** An operation that writes is documented to fail inside a
  running write (`include/zova_plugin.h`: "invoked with SELECT (not inside an active DML
  statement)"),
  because it opens a savepoint, which SQLite refuses there. **[code]**
- **Zig programs that register a function on the raw handle and write in it
  through Zova: these would get an error.** For example a function in a trigger
  or in `insert … select f()` that writes a log row. `docs/concurrency.md`
  describes that a function may write another member inside a single write, and
  Zova's own tests do it.
- **A Zig program that calls `rollback()` or `begin()` in such a function:** also
  an error; that is #859 and case 2 of #844.
- **SQL that calls the trigram functions inside a write:** no error if they are
  exempt.

### Which bugs disappear

| Issue | Wrong combinations today | With the rule | Why |
| --- | --- | --- | --- |
| #844 (both cases) | 96 | 0 | the function can't write or begin |
| #857, with the new `OR FAIL` case | 34 | 0 | same |
| #859 | 176 | 0 | the function can't roll back. **Correction:** a function that only reads can still cause it; the program had no such function. See "A function that only reads" |
| #839 | 42 | 42 | needs no function |
| #854 | 16 | 10 | needs no function; only the way through a function in a write goes |
| #855 | 1 | 1 | needs no function |
| `OR ROLLBACK` beside two open writes (finding 9's cause) | 40 | 28 | same as #854 |
| #841, #860, findings 9 and 10, `withSavepoint` | not in the program | stay | need no function |

No combination became wrong. 2,904 combinations that ran before were refused.

Of 441 existing tests that use functions, extensions or open statements, 433
passed with the switch on and 8 failed; the 8 pass without it. All 8 have a
function that writes inside a write: three of #673 (trigram), one each of #654
and #657, two of #659, and one of notifications. They would have to be changed
or, for trigram, be covered by the exemption. The plugin tests, the C ABI tests
and the bindings' tests were not run with the switch.

### What stays open with the rule

- Raw SQLite calls of a Zig program are not checked, as above.
- The exempt trigram functions still write inside a write. They write ordinary
  tables of main and pass every error on. #859 did not happen with a function
  that passes on the error of its statement (108 combinations with `OR ROLLBACK` or `RAISE(ROLLBACK)`). #857's
  damage needs FTS5 or `OR FAIL` in the function, which they don't use
  **[code]**.

### Between the two

Refuse only `begin`, `commit`, `rollback` and savepoints there, and still allow
writes. That removes case 2 of #844 and 72 of the 176 wrong combinations of
#859. The other 104 need a function that hides the error of an `OR ROLLBACK`
statement; an I/O error or `Conflict` that it hides is the same **[issue]**.
Case 1 of #844 and #857 would still need the code on branch 21e0ad86.

### The choice

| | Fix the bugs (decided for #844) | Refuse |
| --- | --- | --- |
| #844 and #857 | built on branch 21e0ad86, tested; costs 0.9 to 1.3 µs per one-row write that calls a writing function, 0.02 to 0.03 µs for other statements in a transaction | gone with the check |
| #859 | not solved; needs a way to stop a statement that is running | gone for writes and rollbacks; the same way to stop is still needed for a function that only reads |
| #839 #841 #854 #855 #860, findings 9 and 10 | to be fixed | the same work |
| New code | a second savepoint for writes with functions, bookkeeping of what each function wrote, and #859's part | one check when a statement starts, one exemption |
| Programs that break | none | Zig programs whose function writes inside a write |
| Documentation | rules for what happens to a function's writes | one sentence; for every other language it is already the rule |

**Recommendation: refuse**, with an error that names the reason (`Misuse`), and
with the trigram functions exempt. It removes two of the eight issues and the
common ways into a third, #859, and makes Zig follow the rule that every
other language already has. The price is a behaviour that `docs/concurrency.md`
describes today; it would need a line in the release notes. If a Zig program is
known that writes in a function of a write, fixing is the better choice.

# Second half: the design

## The decision

The user was asked: "May an SQL function write or begin/end a transaction while
another write runs?" The answer, on 2026-12-28: **"Refuse it".** It replaces
"Yes, undo both" for #844.

## Overview

Each cause from "What the wrong cells have in common" gets one mechanism.

| | Mechanism | Issues | Where |
| --- | --- | --- | --- |
| D1 | A function of a running write may not write or control transactions | #844 #857 #859 | `sqlite.zig` |
| D2 | A running write is stopped when everything under it was rolled back | rest of #859 | `sqlite.zig`, `zova_sqlite.c` |
| D3 | One function for "everything is lost" | findings 9 and 10, `Conflict` with several open writes | `sqlite.zig`, `cwal_set.zig`, `cwal.zig` |
| D4 | An open write gives up its own savepoint before anything else starts | #839 #841 | `zova_sqlite.c` |
| D5 | Commit markers belong to the transaction that they were written for | #855, finding 10 | `sqlite.zig`, `cwal_set.zig` |
| D6 | Only the caller's statements can own the hidden read | #854 | `cwal_set.zig`, `cwal.zig` |
| D7 | The error that says that rows are not saved wins | #860 | `sqlite.zig` |
| D8 | A savepoint is known by its place, not only by its name | `withSavepoint` | `sqlite.zig`, `zova.zig` |

No stored byte, no version, no C ABI function and no vendored source changes.

## D1. The refusal

**Rule.** While a statement that writes is being stepped on a handle, everything
that its SQL functions call through Zova on the same handle and that would write
or control a transaction fails with `Misuse`. The text is: "an SQL function
cannot write, begin or end a transaction while a write that calls it is
running". It is the same on files and in memory.

**When a statement counts.** Zova keeps a list of the steps that run on this
thread (`running`). The check walks it from the inside out and looks for a
statement of the same handle that writes. Tables in `TEMP` count too. It looks at
the whole list, not only at the innermost one, and also inside a transaction,
where `runningWrite` returns nothing today.

**What is refused**

- A statement that starts and is not read-only, or is `begin`, `commit`, `end`,
  `rollback`, `savepoint` or `release`. The check is in `Statement.step`, before
  anything else in it.
- The calls that act before their first step: `begin`, `beginImmediate`,
  `beginDeclared`, `beginPreparable`, `commit`, `rollback`, `savepoint`,
  `releaseSavepoint`, `rollbackToSavepoint`. Their check comes first, before
  they clear `preparable` (`zova.zig` 2886 ff.) or write markers.
- Opening a blob for writing, and writing to one that was opened before.
- Every other Zova call that writes. Most start with a savepoint or a writing
  statement and are covered by that. For the rest (prepared transactions, bind
  and unbind, replication, checkpoint) the test below decides whether they need
  a check of their own.

**What is not refused**

- Reading: queries, and Zova calls that only read. They start no transaction of
  their own there, since `hasActiveTransaction` is true while a write runs.
  A few that read through a savepoint (change tracking reads, the layout of an
  online index) fail there today with `Busy`. They will fail with `Misuse`.
- Taking the next row of a write that was open before, and closing it.
- A write of a function that a query calls.
- Triggers, foreign keys, FTS5, R-Tree and change tracking. They don't go
  through `Statement.step`.
- The trigram functions, if the running write itself calls them, also through a
  trigger. They push an entry on the list that ends the search. What they run
  counts as if they had been called alone, so a function that one of *their*
  writes calls is refused again. If a function of the program runs a query, and
  that query calls a trigram function that writes, it is refused: the innermost
  statement on the list is then the query, with a write further out. Otherwise
  the program's function could hide the trigram function's error.

**Answers to the open cases**

| Case | Result |
| --- | --- |
| What a refused call changes | Nothing: no row, no savepoint, no lock, no marker, no notification. The transaction and the open statements go on |
| The function hides the error | The outer write goes on and succeeds without the function's write |
| The function passes it on | The outer write fails with the function's error. Its rows are undone, the transaction stays open |
| `exec` in memory | It calls `sqlite3_exec` today, which the check can't see. It uses `execStatements` always, as on files |
| `exec` with several statements | Those before the refused one have run. That matters only for queries |
| A query's function starts a write, and that write calls a function | The inner function is refused, because the write runs. The function of the query may go on writing |
| A query's function leaves a write open with rows left | That write isn't running any more. The function may write again. The write follows the rules for open writes |
| A write calls a function, that runs a query, and the query calls a function that writes | Refused: the outer write is still on the list. The same for a trigram function that writes |
| A function in a `CHECK`, a generated column, an index expression, a trigger or `RETURNING` | It is called by the write, so it is refused |
| A collation, virtual table or hook of the program that writes through Zova | The same: whatever runs during the step |
| Plugins | No change. An operation that writes already fails there, and every such error reaches the plugin as the same status |
| C ABI, Rust, Python, Go, JavaScript, browser | No change. A function can't use the same handle at all |
| Raw SQLite calls on `sqlite_db.handle` | Not checked. The docs say so |

**Existing tests that change.** Five have a function that writes inside a write:
#654, #657, two of #659, and one of notifications. They get the new expected
result, or a query as the outer statement where the test is about something
else. The three of #673 use trigram functions and stay as they are.

**Not run yet with the check:** the plugin, C ABI and bindings' tests. They run
before the pull request is ready.

## D2. Stopping a running write

### A function that only reads

The refusal doesn't cover this. A function of a running write runs a query, the
query fails with an I/O error or without memory, and the function hides the
error and returns a value. The engine has rolled everything back at that moment,
but the outer write goes on without a transaction. Seen with a throwaway test on
main 5930601f:

| Outer write | What went wrong |
| --- | --- |
| into a table with a trigger, outside a transaction | It returns `Conflict`. The next write to the same table returns ok, but its row is missing. If the next write goes to another table, the rows of the failed write are saved with it |
| the same in a transaction | It returns ok. Later statements and `commit()` say `Conflict`. After the caller's `rollback()`, the next write saves the rows that were rolled back |
| into an FTS5 table | In a transaction it returns ok, outside one `Conflict`. A part of its rows is saved, and `integrity_check` fails in the file |
| into an ordinary table without a trigger | Right: the write fails |
| any, if the function passes the error on | Right |

### What stops it

The check runs after every call *inside* a running write that can end a
transaction: a step, a reset, a finalize, and the opening, reopening and closing
of a blob, which run a statement of their own. Preparing a statement belongs to
them too, since it may have to read the tables' definitions first (see D3). If
the write transaction that was open before the call is gone:

1. Every write that waits for its function is marked as expired. The engine then
   refuses to open another table for it. The tables it had open were already
   closed to it by the rollback.
2. Autocommit is switched off, as by `begin`. So nothing that the outer write
   still does, for example inside FTS5, can be saved by its end.
3. The rollback is noted as owed. That exists since #837: no new statement
   starts on the handle, so a second query in the same function fails too. When
   the outermost step returns, everything is rolled back.

Before step 2, Zova notes whose transaction it was: the caller's, that of a Zova
call (D3), or that of the write alone. The answer comes from the state *before*
the call that failed: when SQLite has rolled back by itself, autocommit is
already on again when the check runs, and asking then would always say "not the
caller's". After step 2, autocommit no longer tells that. A single write would
look like a transaction of the caller, and a program that never called `begin`
would get `Conflict` until a `rollback()`. While a rollback is owed, everything
that asks for the caller's transaction gets the noted answer. The first note
counts; a second loss in the same function doesn't change it.

**Where it sits.** Not in `Statement.step`: change tracking and other parts of
Zova step statements of their own without it. It sits in the one function
through which all of them go (`zova_step` and `zova_exec` on branch 21e0ad86),
and compares the state before and after. So nobody has to pass the error on.

In memory the note needs a place that is reserved in advance. Today that happens
only when Zova opens a savepoint. It has to happen when a write starts.

The outer write then returns `Conflict` on files and a general SQL error in
memory, also if it was the stop that made it fail. If the function passed its
error on, or the write was interrupted, the caller gets that error. Then D3
applies: a caller's transaction stays `Conflict` until `rollback()`. Outside a
transaction, the handle is usable at once.

The stop looks at every write that runs, also past the entry of an exempt
trigram function.

Steps 1 and 2 are one small function in `zova_sqlite.c`. It needs no memory and
can't fail. The browser build gets it with the rest of that file.

`Conflict` in a function's query goes the same way: Zova's own rollback there is
owed too, instead of being run under the outer write.

**What the stop leaves out.** Without a cursor, a stopped write could still do
four things after the function returned: update a virtual table (FTS5 keeps the
terms of the row in memory, and the next commit writes them; an assertion of
FTS5 found it), set a header value, clear a table and read the definitions
again (`create table … as select`, `create index` and `reindex` change a page
that way). The stop turns these steps of the statement into empty ones. The
statement is prepared again before its next run, so they are back then.

### How it was tested

A throwaway version of these three steps, in optimized builds, one file and two:

- **Outer writes:** inserts of three rows, plain, with a trigger, with a trigger
  inside a savepoint, and with a trigger that writes FTS5; `update` with a
  trigger; `insert` into FTS5; `create table as select`; two `insert … select`
  whose function is an aggregate that reads in its last call.
- **Failures in the function's query:** I/O error, each allocation in turn,
  interrupt, a commit of another handle, and none.
- **States:** in and outside a transaction; the function hides the error or
  passes it on. After it: a write, a commit, a rollback, another write, and
  `integrity_check` through a second handle.

| | Combinations | Wrong today | Wrong with the stop |
| --- | --- | --- | --- |
| files | 4,976 | 553 | 0 |
| in memory | 1,054 | 0 | 0 |

In memory the engine itself makes the outer write fail when its function ran out
of memory, and there are no I/O errors. The stop is the same code there and
stays, so that the rule doesn't depend on that.

The throwaway version still returned a general SQL error in some cases on files
where this design says `Conflict`.

## D3. One function for "everything is lost"

Zova rolls everything back by itself in several places, and each place notes
something else. There will be one function, `loseAll`, and every such place
calls it:

1. It notes whose transaction it was, from the state before the failing call
   (D2), and if a write is running and waits
   for its function, it stops that write (D2).
2. It marks every open write as lost. The mark is in the statement itself
   (`zova_writes_lost`, from branch 21e0ad86), needs no memory, and can't miss
   one. The next step or the end of each says `Conflict` on files and a general
   SQL error in memory.
3. It rolls back everything (`zova_rollback`, which needs no memory).
4. If it was the caller's transaction and the caller didn't end it: `Conflict`
   until `rollback()` on files (`conflicted`).
5. It clears the commit markers and the hidden read, and drops the held
   notifications.

**When each step runs.** Steps 1 and 2 run at once, always. Step 3 is refused
while any statement of the handle is being stepped, a query too. Then the
rollback is owed: it runs when the outermost step returns, or before the next
statement. Until then every new statement fails with `Conflict` on files. Steps
4 and 5 belong to step 3: they run once, right after the rollback has really
run, in the function that runs it. If they ran earlier, a hidden read would be
forgotten while its transaction is still open.

SQLite also rolls back by itself, after an I/O error for example. Then
everything is gone already, and steps 1, 2, 4 and 5 run without 3, unless a write
is running (D2). This is checked in one place, after every call that can end a
transaction: step, reset, finalize, the opening, reopening and closing of a
blob, and preparing a statement. It runs on **every** way out of `stepUnheld`,
also the early ones.

**Three owners.** The transaction can be the caller's (`begin` or `savepoint`),
that of a single statement, or that of a Zova call that began it for itself:
`kvPut`, `putObject`, `withSavepoint` and others outside a transaction
(`TransactionOwner.call`). Only for the first one step 4 applies. A call that
loses its own transaction returns its error, and the handle is usable at once.
Measured on main ddc7d461, with failed allocations and I/O errors in `kvPut`,
`putObject` and `withSavepoint`: the next write is right every time. That stays.

**What the caller asked for** isn't a loss, and the check has to tell these
apart. The result code alone doesn't do that: a refused commit and `or rollback`
are both a constraint for the engine.

| What ended the transaction | How it is recognised | After it, on files |
| --- | --- | --- |
| `rollback` by the caller, a `commit` that succeeds | the statement ends the transaction and succeeds | nothing is lost |
| `rollback` by the caller that fails although the transaction is gone (not seen yet) | the statement is a `rollback`, and none is open after it | the caller's own end: no `Conflict` after it |
| `or rollback`, `RAISE(ROLLBACK)` | a constraint, and the statement isn't one that ends a transaction | in a transaction SQLite's rule; outside one, every open write says `Conflict` (decision 1) |
| a commit hook of the program refuses | `SQLITE_CONSTRAINT_COMMITHOOK`, and neither the commit protocol nor change tracking has refused | SQLite's rule |
| `commit` or `release` fails for any other reason, and the transaction is gone: Zova refuses it (`Busy`, `CommitSetBroken`, `ReplicationBackpressure`), an I/O error, no memory | the statement ends the transaction, fails, and none is open after it | the call returns its own error, then `Conflict` until `rollback()` (#866, decisions 5 and 6) |
| `commit` or `release` fails and changes nothing: a deferred foreign key, a write with rows left | a transaction is open after it | nothing is lost; it can be tried again |
| `release` of the savepoint that began the transaction, and the commit in it fails for any other reason | before the release something was written, and after it no write is open; the engine leaves an empty transaction | as for `commit`: its own error, then `Conflict` until `rollback()` (#866). Today later writes return ok and only the next commit fails; `rollback to` that savepoint recovers, which now fails with `Conflict` too |

**Preparing a statement** can lose the transaction too. If the engine has to
read the tables' definitions again, for example after a `create table` was
undone with `rollback to`, and that read fails, everything is rolled back. Zova
checks opening a blob for this today, but not `prepare`. Seen on main 5930601f,
one file: `begin`, insert row 5, `savepoint`, `create table`, `rollback to`,
then the read fails in `prepare`. `prepare` returns the error. The next insert
returns ok and is saved by itself, `commit()` fails, and row 5 is gone. It was
so for each of the three reads that `prepare` made. With this design everything
after the failed `prepare` says `Conflict` until `rollback()`.

**Statements that Zova runs without `Statement`.** `prepareTransaction`,
`readTrackingPage` and `recordedPreparedOutcome` run statements directly on the
engine, on the caller's handle and in the caller's transaction. An I/O error or a
full disk there ends the transaction, and nobody notices (#849). That is fixed
in a pull request of its own, with the check that main has today. This change
builds on the merged version, puts the new check in its place and keeps its
tests.

Branch 21e0ad86 has a list of all direct calls (`RAW_CALLS` in
`scripts/check-sqlite-internals.py`) and accepts many of them because they only
read. That is a good reason for savepoints (D4), but not here: a read that fails
can lose the transaction as well. So each entry gets a second answer: can it run
on the caller's handle while a transaction or a write is open? If so, it goes
through the checked step, and its prepare through the checked prepare, or the
public call that contains it checks before it returns. Under a running write only
the first way is enough, since D2 has to act at once. The list is compared with
the one in #849's pull request, and the script fails for a new direct call that
has no entry.

**Who calls it:** `rollBackAll` when it isn't the caller's own `rollback`;
`onConflict` and `endsNow`; `markOpenWrite`, `settleInRead`,
`undoUnfinishedRead` and `rollbackOpen` in `cwal.zig` (through the coordinator,
since `cwal.zig` doesn't know `sqlite.zig`); `abandonTransaction` and
`undoSavepoint` when a savepoint can't be undone; and a `prepareCommit` that
failed.

**What it replaces:** `conn.writer`, `writer_rolled_back`, `startWriter` and
`checkKept`, which remember one writer.

| Case | Today | Then |
| --- | --- | --- |
| Finding 9: two open writes, markers can't be written | first `Conflict`, second ok though its change is gone (44 of the runs that rolled back) | both `Conflict` |
| Finding 10: `release` beside open writes, no memory | both end with ok, the next write is saved by itself | both `Conflict`, everything is `Conflict` until `rollback()`; and D5 makes the case rare |
| `Conflict` in a statement of a transaction with two open writes | only one is told | both |
| An I/O error in `readTrackingPage` or `recordedPreparedOutcome` in a transaction (#849) | the call fails, the next write is saved by itself | `Conflict` until `rollback()`; and open writes say it too |
| The same in `prepareTransaction` (#849) | the call fails, its transaction may stay open or be gone | it ends its transaction whatever the result, as documented: no `Conflict` after it |
| `commit()` returns `Busy` because another handle holds a file that the transaction has read (#866) | the transaction is gone, the next write is saved by itself, `rollback()` fails | `commit()` still returns `Busy`, then `Conflict` until `rollback()` |
| The caller's own `rollback` beside open writes | the writes end with ok, SQLite's rule | the same |
| `or rollback`, `RAISE(ROLLBACK)` beside open writes, outside a transaction | on files the first says `Conflict`, the second ok | both `Conflict` (decision 1) |

Two points about notifications came out of the check of the finished code (#879):

- What marks the open writes as lost also tells the notifications. A `begin()`
  or a blob that runs out of memory beside open writes ends no statement, so
  nothing else drops the messages of the lost rows.
- A write that has ended well in the function of another write is no part of
  that one, since the function cannot have started it there. Beside an open
  query on files, a failure of the calling write takes back only its own rows,
  and so only its own messages. In every other case it takes back both.

## D4. Savepoints of open writes

Built on branch 21e0ad86 and kept from it. The database engine numbers the
savepoints of single statements by how many are open, so they are only right if
the statements end in the reverse order of their start. Zova takes away the two
ways to break that:

- `begin` beside an open write keeps the count (#839).
- Before another write or a transaction starts, a write that is already open
  gives up its own savepoint (#841). Its rows stay. It can't be undone alone any
  more. This is only for writes that wait with rows left. A write that is being
  stepped keeps its savepoint, also the one that it has just got for a trigram
  function: what that function runs ends before the write goes on, so the order
  is right.

If such a write fails later, the whole transaction is rolled back through D3.
That is the user's decision for #841. For the caller: a constraint or no memory
in the *last* step of an open write that had another write beside it.

With D1, a nested write exists only in the trigram functions, and it always ends
before the outer one goes on. So the part of the branch that handles a nested
write with rows left goes.

## D5. Commit markers

- `commit()` and `releaseSavepoint()` write or clear markers only if the caller
  has a transaction open. If not, only the statement runs, and the caller gets
  the same error as today. The markers of the open write stay (#855). Autocommit
  doesn't answer that on files: an open query switches it off through its hidden
  read. The question is asked with `callerTransaction()`, which leaves the hidden
  read out.
- `release` as SQL text passes its name to `prepareCommit`, as the call does. An
  unknown or an inner savepoint doesn't end the transaction, so no markers are
  written for it (finding 10).
- If writing the markers fails, the way out goes through D3.
- In builds with checks, an assertion: whenever a call returns to the caller, an
  open write outside a transaction that has reserved two files has its markers.

## D6. The hidden read

When a query ends, its hidden read goes on only for another open query *of the
caller*. Today `openStatement` returns any statement that is open, also one that
FTS5 or R-Tree keeps for itself and never ends.

- Each handle keeps a list of the statements that `Statement.step` has started
  and that still have rows. The place in it is made before the step, so a
  failure there changes nothing.
- `endQueryRead` picks from this list. Before it uses an entry, it looks it up in
  the engine's own list, so a statement that was closed by a raw call is only
  dropped from the list.
- The hand-over itself stays: it is what #658 needs, and the mutation
  `first-query-ends-read` stays with its test.

A throwaway version was run with FTS5, R-Tree and an ordinary table, and with
both orders of ending the queries: another handle could write in all six cases.
Without it, it got `Busy` in the two cases where the first query over FTS5 or
R-Tree ended first.

**An open `Blob`** takes over the hidden read today as well, since it is a
statement for the engine. The verification session ran it: a query and a blob
are open, the handle writes, the query ends. Another handle then gets `Busy` for
that file, also after the blob is closed, until this handle writes again. A blob
isn't on the new list, so the read ends with the query. The blob keeps the view
of its own file, as the engine gives it. This is #854 without FTS5 or R-Tree, and
gets its own test.

A statement that the program steps with raw calls doesn't keep the view. The docs
already say not to mix them.

## D7. Which error

In `stepUnheld` and `resetUnheld`: if the end of the statement (its commit, or
its reservation) is refused, that error replaces a `Constraint` from SQLite.
Without a refusal the caller still gets `Constraint`, also for `or fail` that
keeps rows. If nothing was kept (`ABORT`), nothing can be refused, and nothing
changes.

The same for one file and an I/O error in that commit (#860).

## D8. Savepoint names

The number of open savepoints with that name doesn't say enough: a callback that
releases its own `s` and opens another one leaves the same number, and so does
one that ends the transaction and begins a new one with an `s`. What counts is
whether the savepoint of the call was open all the time.

`withSavepoint` therefore notes how deep its savepoint is, that is how many are
open with it, whatever their names. While the callback runs, every statement that
releases a savepoint, rolls back to one or ends the transaction records the
lowest depth that was reached. `rollback to` an outer savepoint ends the ones
above it too. If that is ever lower than the savepoint's own depth, the savepoint has
ended, whatever is open now. The note is on the stack of the call, as the list
of running steps is, so it needs no memory. Calls inside each other each have
their own.

| The callback | Then |
| --- | --- |
| left the savepoint open all the time | as today |
| released its own `s`, or ended the transaction, also if it opened another `s` since | nothing is undone or released, and the caller's `s` isn't touched. The call returns the error that it returns today when no outer `s` exists ("no such savepoint"), also if the callback succeeded |
| left another `s` open on top | the upper ones of that name are released first, one `release` for each, until its own is the uppermost; then one `rollback to` and one `release` on failure, one `release` on success. (`rollback to` keeps the savepoint that it goes back to, so repeating it never gets deeper) |
| lost the transaction (D3) | the loss wins: `Conflict` on files, although the savepoint is gone too, so that the caller knows that it can try again |

If the callback fails *and* has released its own `s`, the call returns that same
error and not the callback's: the callback's own error would say that everything
is undone.

What the callback had written before it released its own `s` stays in the
caller's transaction. That is what a release means.

The bindings have the same helper with the same mistake: `WithSavepoint` in Go
releases the caller's savepoint too, measured on main 5930601f. `with_savepoint`
in Rust and `savepoint` in Python, JavaScript and the browser are written the same
way **[code]**. They can't count savepoints without a new C
function, so they keep it for now (decision 4).

## Which cells are covered

| Cells | By |
| --- | --- |
| Table 1: `begin`, `create table`, writes beside open writes | D4 |
| Table 1: `OR FAIL` beside a query or an open write | D7 |
| Table 1: `OR ROLLBACK` beside open writes | D3 and decision 1 |
| Table 1: FTS5 and R-Tree | D6 |
| Table 1: `release`, `commit()` | D5, D3 |
| Table 1: `Conflict`, no memory, I/O error, full disk, with open writes | D3 |
| Table 1: `withSavepoint` | D8 |
| Table 2, column "Outer is a query" | as today; D6 for R-Tree and FTS5 |
| Table 2, all columns with a writing outer statement, for a write or transaction control | D1: refused |
| Table 2, the same columns, for reading, I/O error, no memory, `Conflict`, interrupt | D2 |

**Still unknown, to be measured before the change is ready:**

- which of the other direct calls (`RAW_CALLS`) can lose a caller's transaction;
- D2 when the function's own query ends with `Conflict`. The test for D2 had
  another handle commit before the outer write, but the function's query never
  got `Conflict` from it;
- prepared transactions beside open statements; an I/O error, a full disk or no
  memory with more than one open statement; `OR FAIL` beside an open write when
  the commit is refused. The verification session's first random runs with
  several open statements (about 2,900, 2,600 and 1,800 sequences) found only
  #866 and #860. One hit isn't explained yet, and longer runs follow;
- `TEMP` tables in all rows;
- plugins, the C ABI and the bindings' tests with D1;
- a killed process in each new path.

## What stays of branch 21e0ad86

| Stays | Goes |
| --- | --- |
| `zova_step` and `zova_exec`, without the `began` result | the stack of steps in C (`ZovaStep`) and everything that asks it |
| `begin` keeps the count (#839) | `zovaStartsLast`, `zovaNeedsSavepoint`, `zovaSavepoints`, `zovaStepInside`, `zovaWriteFailed`, `zovaWriteCalls` |
| `zovaGiveUpSavepoint` before another write or a transaction starts (#841) | the handling of a transaction that a function began |
| `zova_writes_lost`, the mark in each statement | the docs paragraph "A write that fails takes with it what its SQL functions wrote" |
| `isLostWrite`, `writeLost`, the longer `checkDropped` (they become part of D3) | `database_cwal_function_writes_tests`; new tests for the refusal replace it |
| `Conn.exec` and `stepCached` through the same step | the mutations `function-write-kept`, `function-write-saved-alone`, `function-transaction-kept`, `function-transaction-forgotten` |
| the small C file for the browser | |
| the list of raw step users in `scripts/check-sqlite-internals.py`, the rule `zig/raw-begin` | |
| the tests for #839 and #841, their random sequences and their four mutations | |

### The trigram functions

They still write inside a write, so rule 2 has to hold for them. A throwaway test
found that it doesn't: in a transaction,
`insert into t values (zova_trgm_put(…), null)` fails because of the second
column, and the document stays in the index. The same with `zova_trgm_delete`
and `zova_trgm_create_index`, and with the outer write in a store. An outer write
that can change several rows is right, except beside `zova_trgm_create_index`
with the outer write in a store. This is #844's cause: the engine gives a write
of one row no savepoint.

A small part of the branch therefore stays, for these functions only:

- When one of them starts inside a running write that has no savepoint, that
  write gets one, in every file that is being written (`zovaSavepoints` without
  the stack of steps). It has changed nothing at that point.
- `createIndex` runs through `completely`, as put, delete and drop do. That makes
  the savepoint cover main when the outer write is in a store.

A throwaway version of both was run with put, delete and create, ten outer writes
each, in and outside a transaction (90 combinations). Of the 72 where the outer
write fails, 16 left trigram rows changed before and none did with it. The other
18 succeed and keep their rows, as they should.

## Tests

1. **The table as a test.** The throwaway program of the first half becomes a
   test: every state against every event, with the rules at the top as the only
   judge. It gets the events that it didn't have: a function that only reads,
   `withSavepoint`, `releaseSavepoint` with an unknown name, `TEMP`, and
   prepared transactions.
2. **Every call inside a function.**
   `database_call_beside_write_tests.zig` has a list of nearly every public call.
   It runs a second time inside a function of a running write, in memory, on one
   file, with stores and with replication. Each call either only reads, or fails
   and leaves the files, the open transaction and the locks as they were.
3. **Failures.** Every failing allocation for findings 9 and 10 and for D2, and
   I/O errors through the existing fault points, with one and with two open
   writes.
4. **Existing suites** on the final commit: statements, transactions, sets,
   extensions, change tracking, FTS5, plugins, C ABI, the bindings, the browser,
   the crash suites that a commit path goes through, and the build with
   SQLite's own checks.

| | Mutation | Must fail |
| --- | --- | --- |
| D1 | the check is skipped; it looks only at the innermost step; it is skipped inside a transaction; the trigram entry covers the caller's functions too; a trigram function under a function's query is exempt | 2, and one test for each |
| D2 | the write isn't stopped; it is stopped but may commit; a single write counts as the caller's transaction, or a call's own transaction does; opening a blob, preparing or a direct call isn't checked | 3 |
| D3 | only one open write is marked; the early way out doesn't look; a refused commit counts as asked for; the hidden read is cleared before the owed rollback has run | findings 9 and 10, #866, a loss in a function of a query |
| D4 | the four of branch 21e0ad86 | its tests |
| D5 | markers are cleared without a transaction; a hidden read counts as one; `release` passes no name | #855, also beside a query; finding 10 |
| D6 | any open statement gets the read; none gets it (`first-query-ends-read`) | #854, a blob, #658 |
| D7 | the first error wins | #860 |
| D8 | only the name is compared; only the depth after the callback is compared | `withSavepoint` |

**Badbox rules,** each with a bad and a good sample: a rollback in `src/` that
isn't in the one function; a call of `prepareCommit` whose failure returns
directly; `openStatement` as the owner of a read. If one of these shapes can't be
matched without false alarms, the pull request says so.

**Speed.** D1 costs one look at a thread-local pointer for each statement that
starts. D4 cost 0.02 to 0.03 µs per statement in a transaction on the branch.
D6 adds an entry to a list for each query. In memory, `exec` prepares and steps
its statements in Zova instead of in SQLite. All four are measured with the
existing benchmark against main, on one-row writes and short queries.

## Documentation and release note

- `docs/concurrency.md`: the new rule with one example; "Your own SQL functions"
  loses the part about a function that writes another member in a single write;
  "Statements that overlap", the text about prepared transactions ("a function
  that writes inside such a statement") and the paragraph on failed calls in a
  function are changed to match; "Writes that are open together are saved
  together" comes from the branch; one sentence says that raw SQLite calls
  aren't checked. "When a failed call takes the transaction with it" no longer
  leaves out a commit that fails, and the table of errors says what follows a
  `Busy` from `commit()`. "When a prepare fails" says that `rollback()` comes
  first, before the prepare is repeated, and before `preparedOutcome` if that is
  refused in this state too.
- `include/zova_plugin.h` and `include/zova.h` stay as they are.
- Release note, one line: "An SQL function can no longer write or begin or end a
  transaction on the handle whose write is calling it; the call fails with
  `Misuse`. Functions that a query calls can still write."

## What callers will notice

These follow from decisions that were made: the refusal (D1); `Conflict` for
every open write whose rows are gone (D3, #841); a whole transaction rolled back
if an open write can't be undone alone (D4, #841); the refusal instead of
`Constraint` (D7, #860).

The user decided these on 2026-12-28 ("Approve all four", for 1, 2, 4 and 5):

1. **`or rollback` and `RAISE(ROLLBACK)` beside two open writes, outside a
   transaction, on files.** Today the first open write says `Conflict` and the
   second says ok, though both lost their rows. **Both say `Conflict`.** In
   memory, and inside a transaction, SQLite's rule stays: they end with ok.
2. **A failed read that rolled everything back, hidden by the function (D2).**
   Today the outer write returns ok in a transaction, or leaves rows that were
   rolled back. **It fails with `Conflict`,** even though the function returned a
   value. This is about files; in memory it already fails.
3. **`savepoint`, `commit` and `rollback` on files beside an open query, outside a
   transaction.** `savepoint` works as SQL and fails with `Misuse` as a call.
   `commit` as SQL and `rollback` return ok though no transaction is open. No row
   is lost. **It stays as it is.**
4. **`withSavepoint`** whose callback releases the savepoint of the call while an
   outer one has the same name (D8). Today the caller's savepoint is released and
   the call returns ok. **The call returns an error, also when the callback
   succeeded, and the caller's savepoint stays.** This is for Zig only. The
   bindings need a new C function for it. That is an ABI addition and not part of
   this change. The way out there is to use different names.
5. **`release` or `commit` that runs out of memory and loses the transaction**
   (finding 10). **The call returns `NoMemory`, and everything after it says
   `Conflict` until `rollback()`,** as for any other failed statement in a
   transaction.
6. **`commit()` that fails and loses the transaction, for example with `Busy`, on
   files** (#866). The user decided this one too ("Yes, block it"). It holds for
   the call, for `COMMIT` as SQL text and for the `release` of the savepoint
   that began the transaction. Zova's own transactions, as in `kvPut` or
   `withSavepoint` outside a transaction, leave the handle usable, and so does
   `prepareTransaction`. Today the transaction is gone and the next write is saved by itself. **The call returns
   the same error as today, and everything after it says `Conflict` until
   `rollback()`,** as after `Conflict` from `commit()`. `docs/concurrency.md` says
   the opposite today for "a statement that ends the transaction itself", so that
   sentence changes. A program that calls `begin()` again after `Busy`, without
   `rollback()`, gets `Conflict` from it.

7. **A savepoint in a function that a query calls, on files, with no transaction
   open** (#878). It lies in the query's own read and is gone when the query
   ends. **`savepoint` as a call and as SQL text fails with `Misuse`,** also if the
   function would release it itself ("Yes, accept it"). `withSavepoint` always
   ends its savepoint and stays allowed, and so do savepoints inside it and
   those of Zova's own calls.

The former question 3 of the first half (`rollback to` in a function of a write)
is answered by the refusal.

## Order of the work

One change, in this order, so that each step can be tested: D3 and D2 with the
parts of D4 that mark statements; D4; D1; D5; D7; D6; D8. The verification
session checked this design at 5b3428f8 and at c180b7a7. Its points are in it,
and it has no objection.
