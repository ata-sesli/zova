# Open statements, transactions and SQL functions: what happens today

First half of the design for #839, #841, #844, #854, #855, #857, #859, #860 and
the verification session's findings 9 and 10. It describes the state at commit
4f705717 (the head of ata-sesli/zova#853). Nothing in the product was changed
for it. The second half, the design itself, waits for the decision in "The
alternative".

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
| `OR ROLLBACK`, `RAISE(ROLLBACK)` | right | right | everything open is rolled back. In memory the open writes end with ok. On files the first one ends with `Conflict`, the second with ok (`cwal.zig` `startWriter`/`checkKept`: one writer is remembered) | the transaction ends, SQLite's rule | same, all open writes end with ok | the same for every open write; see question 1 | new, same cause as finding 9 |
| write to FTS5 | right | right | right | right | right | rule 1 | – |
| write to R-Tree | right | right | beside a query that ends first: the handle keeps the hidden read, `commit()` by mistake fails, others get `Busy` (`cwal_set.zig` 1948) | right | right | rule 6 | #854 |
| `create table` | right | right | right | right | right | rule 1 | – |
| `begin()`, `begin`, `beginImmediate()` | right | right; `begin immediate` fails with `Misuse` on files, documented | the transaction starts and takes the open write in, but the count of statement savepoints starts again: a later failing statement also undoes the open write, `commit()` returns ok. Wrong with two open writes, or with an older open query beside one; also with a new query in memory (`sqlite.zig` 1005, `cwal_set.zig` 1549) | refused | refused | rule 1 | #839 |
| `savepoint` | right | right in memory and as SQL; the call fails with `Misuse` on files, see question 2 | refused with `Busy` | right | refused with `Busy` | rule 5 | – |
| `release` of an open savepoint | – | – | – | right | refused with `Busy` | rule 5 | – |
| `release` of an unknown savepoint | refused | refused | refused | refused | refused. If it runs out of memory, the transaction is gone and the next write is saved by itself **[code]**, seen once by the verification session (`sqlite.zig` `endsTransaction` 717) | rule 4 | finding 10 |
| `rollback to` | – | – | – | right | right | rule 1 | – |
| `commit()` or `commit` | refused | refused; as SQL on files it returns ok and ends the hidden read, see question 2 | refused, but on two files the markers of the open write are cleared: it ends with `Misuse`, and a write that had returned ok is gone too (`cwal_set.zig` `prepareCommit` 2016, `endCommit` 2091) | right | refused with `Busy` | rule 5 | #855 |
| `rollback()` or `rollback` | refused | on files it returns ok, see question 2 | refused, the open writes go on | right | the transaction ends, the open writes end with ok (SQLite's rule) | – | – |
| checkpoint | right | `Locked` | `Locked` | `Locked` | `Locked` | rule 5 | – |
| interrupt | right | the query ends with `Interrupt` | the writes are rolled back and say `Interrupt` | right | the transaction is gone; on files the next statement gets `Conflict`, one open write says `Interrupt`, the other `Conflict` | rules 3 and 4 | – |
| another handle commits | right | the next write here gets `Conflict` | the other handle gets `Busy` | `Conflict` or `Busy` | `Busy` for the other handle | – | – |
| `Conflict` in a statement | right | right | all open writes must say so: only one is remembered **[code]** | rolled back at once, `Conflict` until `rollback()` (#837) | same | rules 3 and 4 | finding 9 |
| no memory while the markers are written | – | – | everything is rolled back, one open write ends with `Conflict`, the other with ok though its change is gone **[issue]** (`cwal.zig` `markOpenWrite` 11870) | – | – | rule 3 | finding 9 |
| no memory while a row is read | right | unknown | unknown | the failing write alone is undone, or the whole transaction with `Conflict` (#837) | #841 decides it; on branch 21e0ad86 | rules 2 to 4 | #841 |
| I/O error, full disk | tests of #837 | #860 for `OR FAIL`; else unknown | unknown | tests of #837 | tests of #837 for one open write, two unknown | rules 2 to 4 | – |
| `withSavepoint("s")` whose callback releases its own `s`, then fails | – | – | refused | with an outer `s` of the caller: rolls back to and releases the caller's `s`; only the callback's error is returned **[code]** (`sqlite.zig` `hasSavepoint` 1151 looks for the name only) | same | rule 5: count the savepoints of that name | new |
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
| `rollback to s` | right | outer write fails, right | fails, right | outer write returns ok and its rows are saved. Not a loss, but different from a table without a trigger | see question 3 | new |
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

### Questions that the table leaves for the second half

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
| A name is taken for the savepoint itself | finding 10, `withSavepoint` |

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
| `sqlite.zig` `checkDropped` 558 | does not end anything: finds out that SQLite dropped the transaction and turns it into `Conflict` | reset, finalize, blob close | finding 10 |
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
| #859 | 176 | 0 | the function can't roll back |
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
| #859 | not solved; needs a way to stop a statement that is running, and to drop the handle's cached pages | gone, for calls through Zova |
| #839 #841 #854 #855 #860, findings 9 and 10 | to be fixed | the same work |
| New code | a second savepoint for writes with functions, bookkeeping of what each function wrote, and #859's part | one check when a statement starts, one exemption |
| Programs that break | none | Zig programs whose function writes inside a write |
| Documentation | rules for what happens to a function's writes | one sentence; for every other language it is already the rule |

**Recommendation: refuse**, with an error that names the reason (`Misuse`), and
with the trigram functions exempt. It removes three of the eight issues, among
them the only one without a known fix, and makes Zig follow the rule that every
other language already has. The price is a behaviour that `docs/concurrency.md`
describes today; it would need a line in the release notes. If a Zig program is
known that writes in a function of a write, fixing is the better choice.
