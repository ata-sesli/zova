# A `begin` transaction validates only the members it read (#546)

Design note, 2026-12-27, fourth version, confirmed by the verification session
(model of rule 4: every state searched). No code yet. Everything else here comes
from reading main at `ebcd5d8c` and the bundled SQLite 3.53.4. Line numbers are
from that commit.

The second version added the schema rule (rule 4), for reads that the first
version did not count. The third version changes how that rule works: a counter
alone let two commits through that overlap in time. The fourth version covers a
commit whose process died half-way. The verification session found all three
gaps.

## The problem

A set is main plus its bound stores; each file is a member. A transaction
started with `begin` is optimistic: it reserves nothing, and its commit checks
that what it read has not changed. Today the check covers **every** member of
the set, also those the transaction never used (commit hook,
`src/cwal/cwal.zig:11334`).

So a transaction on main fails with `Conflict` or `Busy` whenever another
handle writes any store. Beside a continuous writer it may never commit: in
#545, a `begin` transaction on main committed 8 to 16 of 2,000 times while
another handle put vectors into a store.

A single SQL statement outside a transaction has no such problem. It counts
only the members it read (`read_touched`), because SQLite takes a read lock on
a member when the statement first needs it. In a transaction this signal is
useless: `begin` itself opens a view of every member, to give them all the same
moment, so every member has a read lock from the start.

## What a caller will notice

```
handle 1                               handle 2
begin
update accounts set …   (main)
                                       putVector(…)   (store "vectors")
commit
```

- **Today:** handle 1's commit fails with `Conflict`, although the two have
  nothing in common.
- **With this change:** both commit.

If handle 1 had also read "vectors" before the `putVector`, its commit would
still fail with `Conflict`, as today.

- The view does not change: a transaction still sees every member at one
  commit, also a member it reads for the first time late in the transaction.
- There is no new error, and no case that commits today will fail: the new
  read set is always a part of the old one.
- `beginImmediate`, Zova calls outside a transaction, single SQL statements,
  read-only transactions and prepared transactions (which must be declared)
  do not change.
- **One thing gets weaker.** An application that uses `begin` to notice a
  change in a store that it does *not* read in that transaction gets no
  `Conflict` any more. For example, it reads the store on another handle, or
  before `begin`, and writes main in the transaction. The remedy is to read
  the store inside the transaction, or to use `beginImmediate`.
- A transaction can still wait indefinitely when another handle continuously
  writes a member that it does use. The documentation keeps that warning, for
  this case only.

## What counts as read

The unit is the member, not the table or the row. A member counts as read in a
transaction if one of these holds:

1. **A statement that names it has started** in the transaction. This includes
   a statement that returned no row, one that failed after it started, and one
   that a savepoint rolled back, since the application may have acted on it.
   Schema reads (`sqlite_schema`, content `PRAGMA`s) are statements too.
2. **A blob handle was opened on it, or a backup copied it,** in the
   transaction. SQLite does both without a statement of ours.
   Moving an open blob handle to another row counts too.
3. **Any older statement of the handle was still open when the transaction
   began**: a query, `PRAGMA` or blob handle. It can go on reading in the
   transaction without starting anything. Then every member counts, as today.
   This includes a statement that SQLite only interrupted with `SQLITE_BUSY`
   and that holds no member yet, so the check is whether SQLite has any
   unfinished statement, not which members it holds. A transaction that adopts
   an open query (strategy `.read`) also keeps counting every member.
4. **Its schema changed.** If another handle has committed a schema change to
   *any* member since `begin`, the commit fails with `Conflict`, whatever was
   read. See below.

A member that the transaction wrote is reserved, and was checked at its first
write. That does not change.

**Zova calls** inside a transaction run SQL on the members they use, so rule 1
covers them. Most use one member. Plugin operations also open main and the two
default stores, and count those.

**Virtual tables** (FTS5, R*Tree, `dbstat`, Zova's own) are covered twice: the
statement names the member the virtual table lives in, and what the table reads
elsewhere it reads with statements of its own. FTS5 and R*Tree also read their
own tables through blob handles, in the member that the outer statement names.

### Why a schema change always counts (rule 4)

SQLite answers some questions from the schema it has in memory, and then no
started statement names the member:

- `pragma v.index_list('t2')` with an empty answer. SQLite names the database
  only after it has found the table. `index_info`, `index_xinfo`,
  `foreign_key_list`, `foreign_key_check` and their `pragma_…` functions behave
  the same (`sqlite3.c:146194, 146220, 146314, 146369`).
- A statement that cannot be prepared, "no such table". Zova itself takes this
  as an answer (`src/online_index.zig:3085, 3105, 3230`). So do a statement
  that is prepared and never run, and `sqlite3_table_column_metadata`.
- `select * from t`, which takes the first member that has a `t`.
- A `left join` that SQLite drops because a unique index makes it irrelevant
  (`whereOmitNoopJoin`, `sqlite3.c:175384`).

Without rule 4 this would commit, although no order of the two transactions
explains both answers (`v` is a store):

```
handle 1                               handle 2
begin
pragma v.index_list('t2')  -> no row
                                       begin
                                       select count(*) from a  -> 0
                                       create table v.t2 (x unique)
                                       commit
insert into a values (1)
commit                                 -- must be Conflict, as today
```

All these answers depend on a member's schema only, not on its rows. So one
rule covers them, without a list of cases that could be incomplete.

**Open point, confirmed by tests on main.** Rule 4 covers changes committed
*after* `begin`. It assumes that the handle answers from the schema of its own
view, and that is not always so on main today:

- A `begin` that meets another commit in progress opens its view with
  `sqlite3_snapshot_open`. That checks no schema cookie, while the statements
  that pin the members otherwise do. A schema change committed *before* `begin`
  can then be missing from an empty `PRAGMA` answer, or lead a name lookup to
  the wrong member.
- A *declared* transaction that writes does the same for the members of its
  footprint, also with no other commit in progress. So do `beginImmediate`, a
  `begin` beside an open write, and a single write statement.
- A name can then lead to the wrong table. Handle 1 knows only `v` in the store.
  Handle 2 creates `main.v`. Handle 1 runs `insert into v …`: the row goes into
  the store's `v`, although `main.v` now comes first. After an ordinary `begin`
  it goes into `main.v`.
- A `PRAGMA` prepared before `begin` and run inside keeps its empty answer in
  all these cases, because SQLite does not expire it (by reading).

The commit then succeeds on an outdated answer, today and with rule 4. #546 does
not make this worse, but rule 4 is complete only once it is fixed. The fix has to
cover the snapshot open, declared begins and single writes. A joined
transaction's counter starts at the write statement, so the schema must be right
at that moment too.

A schema change is rare, and today it causes the same `Conflict`. A `Conflict`
too many is possible: a transaction on main fails when another handle creates a
table in an unrelated store.

**Membership is separate.** Any bind, unbind or relocation since `begin` still
fails the commit with `Conflict`, whatever was read
(`occ-no-generation-check`).

## How the engine learns it

SQLite's compiled statement holds a list of the databases it uses. With the
documented build option `SQLITE_USE_FCNTL_TRACE`, SQLite sends the file control
`SQLITE_FCNTL_TRACE` to each of those database files whenever a statement
starts (`OP_Init`, `sqlite3.c:105692`). Zova's file layer sits below SQLite and
knows which member a file is, so `ioFileControl` (`cwal.zig:2734`) sets the
member's bit in a new field `txn_read`, and returns.

- The option is defined in `src/zova_sqlite.c`, before it includes the bundled
  `sqlite3.c`. Every native build compiles that file, so no build script of a
  binding needs a new flag. Vendored SQLite is not edited. The browser build
  uses the stock file and has no CWAL.
- It also sees statements that SQLite's extensions, plugins or Zova's own code
  start without Zova's statement wrapper.
- `sqlite3_blob_open` runs a program without SQL text, for which SQLite sends
  nothing. `Blob.open` (`src/sqlite.zig:1046`) is the only place in the engine
  that calls it. SQLite's backup reads pages directly, and only
  `backupSchemaReporting` (`src/database/backup.zig:491`) uses it. Both tell the
  coordinator the member (rule 2). A backup can run inside a caller's
  transaction that has only read (`backupTo`).
- `begin` runs one small statement per member to open the view. `txn_read` is
  therefore set after that: to none, or to all if an older statement is open
  (rule 3).
- **It fails safe.** At open, the handle asks SQLite whether the option is
  built in (`sqlite3_compileoption_used`). If not, every member counts, as
  today. A missing option costs speed and never correctness.

### The schema rule

Today every transaction from `begin` keeps a shared reservation on every member
it did not write, until its commit is visible. So no schema change and no bind
can overlap its commit. Without these reservations a counter that is compared
at the commit is not enough:

- **Two transactions.** T1 sees no `v.t2` and creates `a.t9`; T2 sees no `a.t9`
  and creates `v.t2`. Both compare the counter before either has raised it, and
  both commit. Each would have to come before the other.
- **With a reader.** T1 sees no `v.t2` and writes to `a`. After T1's check, but
  before its commit is visible, T2 creates `v.t2` and finishes. A reader that
  begins now sees `v.t2` but not T1's row, so T2 came before T1. But T1 did not
  see `v.t2`.

Binding and unbinding a store do not have this gap: both reserve every member
until their commit is visible, and membership has its own counter.

In the following, a **partial transaction** is one from `begin` (or a
`savepoint` that begins one) that commits without counting every member. A
**single schema change** is a commit that changes a schema without reserving
every member: a statement such as `create table` on its own, a declared
transaction with a limited footprint, or the commit of a prepared transaction.
A prepare itself is none, since it never becomes visible.

1. **A counter,** `schema_generation`, on the shared page. The page update that
   closes a schema change's windows raises it; the owner, a death check and
   fence recovery all go through such an update. `begin` takes the counter in
   the same cut as its view. The commit hook of a partial transaction compares
   it under the page lock: `Conflict` if it moved.
2. **Both kinds of commit are marked** in their entry on the shared page. If the
   process dies or the commit fails half-way, the entry becomes a fence, and the
   mark stays with it (`recordFence` copies the whole entry).
3. **They never overlap.**
   - A partial transaction gets `Conflict` while a schema change's entry or
     fence is there.
   - A single schema change waits while a partial transaction's entry or fence
     is there, up to the busy timeout, and then fails with `Busy`. It waits in
     its commit hook before it takes the page lock, and checks again under it.
     It waits for commits in progress only, never for a transaction that is
     merely open. A commit in progress needs only the page lock and its own
     members, so the wait cannot deadlock.
   - A transaction from `begin` that changed a schema counts every member, as
     today. Every other writer holds an exclusive reservation on some member, so
     the reservations keep them apart, and it need not wait.
   - Many writers could keep a schema change waiting. If the test shows that, it
     leaves a mark with an end time, and partial transactions that want to
     commit meanwhile get their `Conflict` at once. They would get it after the
     change anyway. A dead waiter's mark runs out.
4. **What a dead process left is settled.** Nobody else may ever touch the
   members of its entry, and it would then block these commits for good.
   - Both sides look at whether the owner still holds its reservation
     (`ofd.heldElsewhere`), without taking anything. Only if nobody holds it do
     they take a shared one for a moment, which runs the death check. Polling
     with the reservation itself would give other writers of that member a
     needless `Conflict`.
   - A dead commit on several members always becomes a fence, and recovery can
     still complete it. So a single schema change that meets the fence of a
     partial transaction must not commit beside it. It gives up its own
     transaction, recovers the fence and runs again, as the first step of a
     statement does today when it meets a fence (`recover_statement`). That is
     not connected to a fence met in the commit hook today; such a refusal is
     reported as `CommitSetBroken`. A declared or prepared commit cannot run
     again by itself: it returns `Busy`, and the handle recovers the fence
     before its next attempt.
   - A partial transaction that meets the fence of a schema change gets
     `Conflict`, never `CommitSetBroken`, also if its own death check made the
     fence. The next `begin` recovers it.

**What joins an open write statement** (`insert … returning` outside a
transaction) goes on as that statement's transaction, and counts only the
members it touched, today as well. SQLite cannot read a member without the lock
that marks it as touched, and the verification session confirmed this with runs.
For rule 4:

- Every such commit is partial: also when a query or another write joins, and
  not only after a `begin` (`joinWrite`). Its counter is the one from the start
  of the first statement.
- `beginImmediate` beside an open write must not end in `Conflict` at its
  commit. So it compares the counter once it has every reservation
  (`reserveAll`; before the last one is not enough), and returns `Conflict`
  there.
- After a rollback with the write still open (`keepOpenWrite`), the counter of
  the rolled-back transaction stays. A new one would hide a change. That
  transaction can also have been a declared one, `beginImmediate` or a single
  write, so each of them takes the counter at its start too, not only `begin`.
- If it changed a schema itself, it counts every member, like a transaction from
  `begin`.
- With that, `beginImmediate` beside an open write would still fail at its commit
  after a `create table`: it would compare members it never used with their
  versions from the start of the first statement. So once it has every
  reservation and its checks have passed, each member that is not in
  `read_touched` gets its present version (`cut_ver`), and its `cut_win` bit is
  cleared. Nobody can change it from then on. Members it has read keep theirs.
- A transaction that only reads has no commit hook, so nothing would compare its
  counter. After a rollback under an open write it can see two moments: an empty
  answer about `t2`, then, once another handle has created and filled `t2`, its
  rows. So the first use of a member by a joined statement (`joinRead`) also
  compares the counter, and returns `Conflict` if it moved. A caller can see this
  `Conflict` where the 2.0.0-alpha.3 engine returns the rows.

The verification session searched every state of its model with these additions
and found no error; without any one of the first three it finds one. The model
does not cover a schema that is outdated at the first statement (#824), prepared
transactions with joins, savepoints inside a joined transaction, bind and unbind,
and waiting.

**Which commits changed a schema:** the hook compares each written member's
schema cookie (`sqlite3BtreeGetMeta`, through a small function in
`src/zova_sqlite.c`) with the one at `begin`. If that one is
outdated, this marks too much and never too little. SQLite's own flag
`DBFLAG_SchemaChange` is not usable: a reload of the schemas clears it, and
`create temp table` sets it. The comparison ignores `TEMP` and a change that was
rolled back. A prepared commit is compared with the base it was prepared on.
A caller who sets `pragma schema_version` back to its old value is not noticed.

The reads that rule 4 stands for are right only if the schema in memory matches
the view, which is the open point above. So that fix comes first.

A set with one member needs none of this: a writer there has written that
member, and SQLite itself refuses an outdated view.

Single statements and declared transactions keep today's rules for their own
reads. A single statement does not count an empty `pragma_…` answer on main
either.

The counter is a new field on the shared page, the file through which the open
handles of a set coordinate. Its layout number goes from 11 to 12, as it went
up in alpha.3 for #631. So processes with alpha.3 and with the new version
cannot have the same set open at the same time. That is also needed for
correctness: alpha.3 would not mark its schema changes. A set that alpha.3
closed, or left after a crash, must keep what its page says about its files, as
layout 11 does for a set closed with layout 10 (`Ended.of`). Alpha.3 on a set
last used by the new version treats the page as unknown, as after an unclean
end.

The commit hook then uses `txn_read & present & ~w` where it now uses
`present & ~w`. All that follows works on that set without further changes: the
version check, the shared reservation until the commit is visible, the entry
on the shared page, the fence after a crash.

### Alternatives

- **Count page reads in the file layer.** Wrong: SQLite's page cache serves
  many reads without one, also pages cached before the transaction.
- **Ask each statement in Zova's wrapper.** Misses statements that other code
  starts directly.
- **`sqlite3_trace_v2`.** Has one slot per connection, which our tests and
  perhaps an application use, and still needs the list of databases.
- **Compare schema cookies at the commit** instead of the counter. This keeps
  the shared page as it is, and works beside older versions. But the commit
  must then find page 1 in the WAL of a member that another handle is writing.
  That is more code in a delicate place. It is the fallback if the layout must
  not change.
- **Count a member in every case of the schema list.** SQLite reports none of
  them, and the list may be incomplete.
- **Open each member's view only when needed.** Then the members would be seen
  at different moments. That breaks the main promise of `begin`.

## Why it stays correct

A transaction commits only if, at its commit, every member it read is as it was
in its view, and it holds a shared reservation on each until the commit is
visible. So it could have run entirely at the moment of its commit, with the
same result. A member it did not read influenced it at most through its schema or
through the list of stores. No change of either was committed between `begin`
and its commit check, and none overlaps the time from that check until the
commit is visible. So every such change comes wholly before its view or
wholly after its commit, for every reader too. This is the
argument that already holds for single statements, which do not have rule 4
today. I do not propose to change them here.

Two transactions that each read what the other writes ("write skew") are still
caught: both read sets contain the other's written member.

The dangerous mistake is a read that is not counted: the commit would then
succeed on stale data, **silently**. The rules above count too much rather than
too little, and tests 3 and 4 look for exactly this mistake.

## Crash cases

The database, store and WAL files do not change: no storage format, C ABI,
package or SQLite version change. Only the shared page's layout does
(above). The commit's entry on that page
already has a mask of read members. It gets fewer bits.

| Process dies | Result |
| --- | --- |
| Before the commit's entry is on the page | Nothing was written, as today |
| With the entry on the page, before the commit is decided | The next handle that needs one of the entry's members decides the commit. Until then those members are fenced. A member that the transaction did not read is no longer among them, so its writers are not held up |
| After a schema change is decided, before its counter is raised | The windows and the marked entry are still there. Whoever finishes the commit raises the counter in the update that closes them. Until then a partial transaction's commit settles it first or fails |
| In a partial transaction's commit on several members | It becomes a marked fence. A schema change elsewhere recovers it before it commits |
| While a schema change waits | It has changed nothing on the shared page, except perhaps the mark with the end time |
| During recovery | As today. Recovery uses the same mask |
| Machine loses power | As today. Recovery reads WAL files and markers, not the read set |

A dead commit of *another* handle on a member that this transaction did not
read no longer matters to its commit. On a member that it did read, the commit
runs the death check first, as today.

## Tests

1. The example above, with main and a store in both roles, with SQL and with
   each kind of Zova call: both commit. Red today.
2. The same with a read of the store in the transaction, one case per rule and
   way of reading: a query with no row, a failed statement, a backup, a read in a
   savepoint that is rolled back, `PRAGMA`, `sqlite_schema`, a view, a `TEMP`
   trigger, FTS5, R*Tree, `dbstat`, a SQL function that runs a statement, an
   object reader, a Zova call, a plugin query, and a query, `PRAGMA` and blob
   handle left open from before `begin`. Each must end in `Conflict`. A second
   run of each reads the pages once before, so that they come from the cache.
   Also: a raw statement that got `SQLITE_BUSY` before `begin` and is stepped
   again inside, and a blob handle that is moved to another row.
   For the schema rule: the example above for each listed `PRAGMA` with an
   *empty* answer and its `pragma_…` function, a failed prepare, a prepare that
   is never run, a name found in a later member, and a dropped `left join`.
   Both overlaps described under "The schema rule", the second one also with a
   bind as T2, which must wait or fail with `Busy` at its begin. T1 killed after
   all its members published, then T2, a reader, and the recovery of T1: once
   completed, once rolled back; the same with a commit that fails instead of a
   kill. Beside an open `insert … returning`: an empty `PRAGMA` with nothing else,
   after `begin`, after `beginImmediate`, and with a rollback in between. The
   wrong-table steps above for a single write, `beginImmediate` and `begin`.
   `beginImmediate` beside an open write after another handle's commit to a store,
   then `create table main.x9(x)`: the commit is ok. The two moments after a
   rollback, above: `Conflict`.
   What must still work: `create temp table` in a transaction gives no other
   transaction a `Conflict`; a single `create table` succeeds beside continuous
   writers of another store, and beside an open transaction that wrote there; a
   writer of a third member gets no extra `Conflict` while a `create table`
   waits.
3. A safety net in test builds: the file layer records every member from which
   a page or frame is read while a transaction is open. The commit fails the
   test if one is not in the read set. Reads that load a schema are exempt,
   because rule 4 covers them. With a tiny page cache this checks every
   existing suite that uses `begin`.
4. The random history checks of the multi-writer suites, with transactions that
   read and write random subsets of the members, against a serial order.
5. A first read late in the transaction, after another handle has committed to
   that member: it returns the old rows, and the commit fails with `Conflict`.
6. The multi-writer process tests (`src/cwal/mw_process_tests.zig`): write
   skew, the read-only anomaly, progress under contention (X6), and the kill
   sweeps with transactions that read a subset. Also a kill at each step of a
   schema change, and a prepared schema change, each followed by the recovery
   and by the commit of a transaction that began before. A dead schema
   change whose members nobody touches again must not block commits elsewhere.
7. A transaction on main makes progress beside a continuous vector writer.

Existing tests that expect a `Conflict` over an unread member must change.
I will list each with its reason in the PR.

Mutations, each of which a test must catch: no member counted; a blob open not
counted; members held before `begin` not counted; the read set cleared at a
savepoint rollback; a schema change that is not marked; a counter that is not
raised by the owner, by a death check, or by fence recovery (one mutation
each); a counter that is not compared; a marked entry that is ignored; a schema
change that does not wait; a dead marked entry that is not settled; a fence that
loses its mark; a schema change that ignores a marked fence; `TEMP`
counted as a schema change; the safe fallback ignored when the option is missing; and
the existing `occ-no-read-validation`.

The change needs the multi-writer checks of #316 again: the suites above, the
SQLite invariants build and the full CI run. It needs the verification session
as well, with the question: "is there a read that is not counted?"

## Measuring the gain

`bench-change-capture <dir> mw 5`, before and after with the same build
options, on tmpfs and on disk, on a quiet PC:

- a new row `split-begin`, which is `split` with the update inside a `begin`
  transaction. We compare retries per commit and wall time per commit. Today
  this row starves. The target is the retry rate of `split`, whose update is a
  single statement;
- `solo` (begin, update, commit) shows the added cost: one call per member per
  started statement. I expect well under a microsecond, but that is a guess.
  The median must stay within the spread of the runs before the change;
- a query in a loop on a set with 30 stores, for the same cost where statements
  are short.

If `solo` or the query loop gets measurably slower, I stop and report it.

## Documentation

`docs/concurrency.md`: the strategy table, "What an optimistic transaction
reads", "A `begin` transaction can wait indefinitely" and "Choosing"; the
changelog; that a single schema change can wait and return `Busy`; `notes/cwal-multiwriter-engine.md` ("OCC read set");
`src/zova_sqlite_inventory.md` (the build option).

## Decisions for the user

1. **May a `begin` transaction ignore changes in stores that it did not use?**
   It then commits beside writers of other stores. An application that relied
   on the `Conflict` without reading the store must read it in the transaction
   or use `beginImmediate`. I recommend yes; this is the purpose of #546.
2. **Is "used" = "a statement on that store was started" right?** It counts the
   whole store, also when no row came back or the statement was rolled back.
   In addition, a schema change in *any* store since `begin` is a `Conflict`.
   Together that gives a few conflicts too many, and by this design none too
   few. I recommend yes.
3. **May we switch on SQLite's documented build option
   `SQLITE_USE_FCNTL_TRACE`?** The bundled SQLite source stays as it is, and so
   do its version and the file format. It appears in the list that
   `PRAGMA compile_options` returns. I recommend yes; I found no other way that
   sees every statement.
4. **May the layout of the shared page change (11 to 12)?** Then alpha.3 and
   the new version cannot have the same set open at the same time, as it was
   from alpha.2 to alpha.3. The database files keep their format, so either
   version can open a set that the other has closed. I recommend yes.
5. **May a single `create table` (or another single schema change) wait
   briefly?** It then waits for `begin` transactions that are being committed in
   other stores, and returns `Busy` if they do not end within the busy timeout.
   Today it does not wait for them. An open transaction that is not committing
   does not hold it up. But a process that is suspended in the middle of its
   commit, or a very slow disk, can now make a `create table` in another store
   fail with `Busy`. With a busy timeout of 0 it fails at once whenever it meets
   such a commit. I recommend yes, with a sentence in the documentation.
6. **May a write beside an open query stay as it is?** Such a write (outside a
   transaction) also counts every member today, because the query reads all of
   them at one commit. That rule was approved separately (#658). I recommend
   leaving it out of #546.
