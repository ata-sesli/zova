# A `begin` transaction validates only the members it read (#546)

Design note, 2026-12-27. No code yet. Everything here comes from reading main
at `ebcd5d8c` and the bundled SQLite 3.53.4; nothing was run for it. Line
numbers are from that commit.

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
3. **SQLite already held it when the transaction began**, because an older
   query, `PRAGMA` or blob handle of the same handle is still open. That one
   can go on reading in the transaction without starting anything. An open
   query holds every member, so then every member counts, as today.

A member that the transaction wrote is reserved, and was checked at its first
write. That does not change.

**Zova calls** inside a transaction run SQL on the members they use, so rule 1
covers them. Most use one member. Plugin operations also open main and the two
default stores, and count those.

**Virtual tables** (FTS5, R*Tree, `dbstat`, Zova's own) are covered twice: the
statement names the member the virtual table lives in, and what the table reads
elsewhere it reads with statements of its own. FTS5 and R*Tree also read their
own tables through blob handles, in the member that the outer statement names.

**Name lookup does not count.** `select * from t` finds `t` in the first member
that has one, from the schema in memory. That another handle adds a `t` to an
earlier member at the same time is not noticed as a conflict. Single
statements already behave this way.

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
  coordinator the member (rule 2). I have not checked whether a caller's
  transaction can reach the backup at all; if not, its rule costs nothing.
- `begin` runs one small statement per member to open the view. `txn_read` is
  therefore set after that, to the members held before it (rule 3).
- **It fails safe.** At open, the handle asks SQLite whether the option is
  built in (`sqlite3_compileoption_used`). If not, every member counts, as
  today. A missing option costs speed and never correctness.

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
- **Open each member's view only when needed.** Then the members would be seen
  at different moments. That breaks the main promise of `begin`.

## Why it stays correct

A transaction commits only if, at its commit, every member it read is as it was
in its view, and it holds a shared reservation on each until the commit is
visible. So it could have run entirely at the moment of its commit, with the
same result. A member it did not read had no influence on it. This is the
argument that already holds for single statements.

Two transactions that each read what the other writes ("write skew") are still
caught: both read sets contain the other's written member.

The dangerous mistake is a read that is not counted: the commit would then
succeed on stale data, **silently**. The rules above count too much rather than
too little, and tests 3 and 4 look for exactly this mistake.

## Crash cases

What is stored on disk does not change: no format, C ABI, package or SQLite
version change. The commit's entry on the shared page (in memory, not on disk)
already has a mask of read members. It gets fewer bits.

| Process dies | Result |
| --- | --- |
| Before the commit's entry is on the page | Nothing was written, as today |
| With the entry on the page, before the commit is decided | The next handle that needs one of the entry's members decides the commit. Until then those members are fenced. A member that the transaction did not read is no longer among them, so its writers are not held up |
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
3. A safety net in test builds: the file layer records every member from which
   a page or frame is read while a transaction is open. The commit fails the
   test if one is not in the read set. With a tiny page cache this checks every
   existing suite that uses `begin`.
4. The random history checks of the multi-writer suites, with transactions that
   read and write random subsets of the members, against a serial order.
5. A first read late in the transaction, after another handle has committed to
   that member: it returns the old rows, and the commit fails with `Conflict`.
6. The multi-writer process tests (`src/cwal/mw_process_tests.zig`): write
   skew, the read-only anomaly, progress under contention (X6), and the kill
   sweeps with transactions that read a subset.
7. A transaction on main makes progress beside a continuous vector writer.

Existing tests that expect a `Conflict` over an unread member must change.
I will list each with its reason in the PR.

Mutations, each of which a test must catch: no member counted; a blob open not
counted; members held before `begin` not counted; the read set cleared at a
savepoint rollback; the safe fallback ignored when the option is missing; and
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
changelog; `notes/cwal-multiwriter-engine.md` ("OCC read set");
`src/zova_sqlite_inventory.md` (the build option).

## Decisions for the user

1. **May a `begin` transaction ignore changes in stores that it did not use?**
   It then commits beside writers of other stores. An application that relied
   on the `Conflict` without reading the store must read it in the transaction
   or use `beginImmediate`. I recommend yes; this is the purpose of #546.
2. **Is "used" = "a statement on that store was started" right?** It counts the
   whole store, also when no row came back or the statement was rolled back.
   That gives a few conflicts too many, never one too few. I recommend yes.
3. **May we switch on SQLite's documented build option
   `SQLITE_USE_FCNTL_TRACE`?** The bundled SQLite source stays as it is, and so
   do its version and the file format. It appears in the list that
   `PRAGMA compile_options` returns. I recommend yes; I found no other way that
   sees every statement.
4. **May a write beside an open query stay as it is?** Such a write (outside a
   transaction) also counts every member today, because the query reads all of
   them at one commit. That rule was approved separately (#658). I recommend
   leaving it out of #546.
