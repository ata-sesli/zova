# Concurrency With Multiple Handles

One Zova database handle is one SQLite connection, and calls on it run one at a
time (see [Thread safety](../API_STABILITY.md#thread-safety)). Real concurrency
comes from opening several handles on the same `.zova` file. This guide gives a
recommended setup for writers and several readers, and states what Zova
guarantees under it.

A database on files uses the cross-file commit protocol, CWAL (see
[Cross-file commit protocol](#cross-file-commit-protocol)). It extends
SQLite's WAL mode with reservations for each file, so that several writers can
commit at once; see
[Several writers on a CWAL set](#several-writers-on-a-cwal-set). Zova changes
no SQLite default and starts no threads. The behavior described below is
covered by `src/database_concurrency_tests.zig` and
`src/database_cwal_strategy_tests.zig`.

## Recommended setup

Use one handle per concurrent writer and one per concurrent reader.

1. **Writer handles.** Up to 64 read-write handles may write at once; see
   [Several writers on a CWAL set](#several-writers-on-a-cwal-set). Start a
   transaction that must not fail with `Conflict` with `beginImmediate`
   (`BEGIN IMMEDIATE`), so that it waits when it starts and not in the middle.
2. **Reader handles.** Open each reader with the read-only open option.
   Read-only handles cannot write by accident, and each one reads
   independently of the others.
3. **Busy timeout.** Set the busy timeout that suits the application. A
   handle that meets a lock waits up to that long and then fails with a busy
   error (`error.Busy`, `ZOVA_BUSY`). A handle opened with busy timeout 0
   waits up to 10 seconds.
4. **Journal mode.** Nothing to do: since 2.0, a native database is created
   as a CWAL set of one file, in WAL mode. The browser package creates its
   databases in its own journal mode.

   WAL mode is stored in the file. Later opens, from any handle or process,
   use it without setting it again. Every member of a set with bound stores
   uses WAL as well; see [Bound stores](#bound-stores).

Zova writes every commit of a native database to the disk before the commit
returns (`synchronous=FULL`), in every file that it changed, and refuses to
change `synchronous`. Recovery relies on it; see
[a file that lost commits](#a-file-that-lost-commits).

The busy timeout is available at open and on an open handle:

| Surface | Open option | On an open handle |
| --- | --- | --- |
| Zig | `OpenOptions.busy_timeout_ms` | `Database.setBusyTimeout` |
| C ABI | `busy_timeout_ms` in the open-with-options request | `zova_database_set_busy_timeout` |
| Rust | `OpenOptions::busy_timeout_ms` | `set_busy_timeout` |
| Go | `OpenOptions.BusyTimeoutMS` | |
| Python | `busy_timeout_ms` | |
| JavaScript | `busyTimeoutMs` | `setBusyTimeout` |

## Pool: writers and readers

A pool opens the recommended setup for you: up to 64 read-write writer
handles and N read-only reader handles on the same file, all from one set of
options.
Callers check a handle out from their own thread, use it as an ordinary
database handle, and hand it back. The pool starts no threads.

| Surface | Open | Check out | Hand back |
| --- | --- | --- | --- |
| Zig | `Pool.open(allocator, path, options)` | `acquireReader(timeout)`, `acquireWriter(timeout)` | `release(db)` |
| C ABI | `zova_pool_open` | `zova_pool_acquire_reader`, `zova_pool_acquire_writer` | `zova_pool_release` |
| Rust | `Pool::open(path, options)` | `reader(timeout)`, `writer(timeout)` | drop the guard |
| Go | `OpenPool(path, options)` | `Reader(ctx)`, `Writer(ctx)` | `DB.Close()` |
| Python | `Pool.open(path, ...)` | `reader(timeout=None)`, `writer(timeout=None)` | `Database.close()` or leave the `with` block |
| JavaScript | `AsyncPool.open(path, options)` | each `query`/`getObject` uses a reader and each `exec`/`putObject` a writer, for that call only | automatic |

- **Options shared by every handle.** The reader count (0 selects 4, at most
  64, fixed for the life of the pool), the writer count (0 selects 1, at most
  64, fixed for the life of the pool), the busy timeout (0 selects 5000 ms),
  the read-only flag (which opens the writer read-only too), and the
  extension bundles and plugins. Extension code loads once and serves every
  handle, so plugin code can run on several threads at once. SQL functions
  and object compression are set on the pool and apply to every handle
  (`zova_pool_register_function`, `zova_pool_set_object_compression`,
  `Pool.setObjectCompression`); they need every handle back.
- **Readers** open read-only and run in parallel with each other and with
  the writers.
- **Writers** are each checked out by one caller at a time. A writer's `begin`
  is optimistic, like any handle's: it waits for nothing, and a
  transaction that conflicts with another writer's commit fails with
  `Conflict` until it is rolled back. `beginImmediate` reserves every member
  instead. The writer count is set at open: `writer_count` in Zig and C,
  `writer_count` in Rust and Python, `WriterCount` in Go, `writerCount` in
  JavaScript, and each surface reports it back (`writerCount`,
  `zova_pool_writer_count`, `writer_count`, `WriterCount`).
- **Waiting.** A checkout waits up to its timeout for a free handle and then
  fails with a busy error (`error.Busy`, `ZOVA_BUSY`). A timeout of 0 does not
  wait; `null` in Zig and `ZOVA_POOL_WAIT_FOREVER` in C wait until a handle is
  free.
- **Handing back.** A transaction still open on a released handle is rolled
  back. In C, statements, object readers and writers, subscriptions, index
  builds and fresh builds created from the handle must be finished first; otherwise release
  returns `ZOVA_MISUSE` and the handle stays checked out. A released C handle
  refuses calls with `ZOVA_INVALID_ARGUMENT` until it is checked out again,
  and `zova_database_close` refuses pool handles: close the pool instead,
  after every handle is back.
- **In-memory databases** are refused: an in-memory database belongs to one
  connection, so its handles would not share data.
- **Bindings.** Each binding's README has a Pools section. Rust's `Pool` is
  `Send + Sync`, Go's `Reader`/`Writer` honor `context.Context`, Python
  releases the GIL while waiting and in `exec` and `Statement.step` on pool
  handles, and JavaScript's `AsyncPool` runs reads in parallel and keeps
  writes in call order when it has one writer; with several writers, writes
  run on free writers in parallel, in no fixed order. The browser package has
  no pool.

## What readers see

These rules hold for SQL rows, objects, vectors, graphs and key-value entries
alike, because all of them are rows in the same SQLite files.

- **Readers do not block the writer, and the writer does not block readers.** A
  reader can read while a write transaction is open and while it commits.
- **Readers see only committed data.** Writes inside an open write transaction
  are visible to the writer handle only.
- **A read outside a transaction sees the latest commit** at the moment that
  call starts, and keeps that view for the whole call (see
  [One call, one view](#one-call-one-view)).
- **A read transaction keeps one view.** After a reader begins a transaction
  and reads, later commits by the writer stay invisible to it until the reader
  ends the transaction. The view covers the main database and every bound
  store at one commit.

### One call, one view

Every read call returns data from one committed state,
even when it runs several SQL statements: an object read loads the object's
metadata, then its chunk list, then the chunks; a vector read or search loads
the collection, then its rows; a graph walk runs one query per step; a
multi-key KV read runs one lookup per key. Outside a transaction such a call
runs in its own short read transaction; inside a caller's transaction it uses
that transaction's view. Without this, a commit from another handle between
two of those statements could return a mix of two states or a false
corruption error.

Holding the view also makes these calls cheaper: in a benchmark of
single-row reads they took 4 to 42% less time, because SQLite opens and checks
the files once per call instead of once per statement (see
`bench/read_scope_259.md`).

Handles that live across several calls follow these rules:

| Handle | View |
| --- | --- |
| Sequential object reader | One view from open until it reaches the end or is closed. It keeps a statement open, so a checkpoint cannot pass it until it is closed. Other reads on the same handle share that view meanwhile. |
| Seekable object reader | No view between calls. Each chunk it loads is read in one view. If another handle deletes the object, the next read that loads a chunk fails with an object-not-found error; the reader stays usable. Objects are content-addressed, so the same id always means the same bytes. |
| Object writer | No view between calls. Each batch of chunks, and the final assembly, is its own atomic write. |
| Prepared SQL statement | SQLite's rule: one view from the first step until the statement finishes or is reset. |
| KV scan and graph scan pages | One view per page. Nothing is held between pages; the cursor is a key, so later pages show commits made in between. |

## Lock errors and what to do

These errors report a conflict with another handle:

| Error | Where it occurs | Waits for the busy timeout | Transaction afterwards | What to do |
| --- | --- | --- | --- | --- |
| Busy | Starting an immediate transaction, or a write outside a transaction, while another handle holds a member it needs | Yes | None was started; the write did nothing | Retry the call, or raise the busy timeout |
| Busy | An open, a bind, `relocateStores` or the first use of a store that was just bound, while another database's bind takes one of the store files it needs, or another database recovers one that has no owner recorded | Yes | None was started; nothing was changed | Retry the call, or raise the busy timeout |
| Busy | An open, `relocateStores`, `dropLostStores`, a bind, or a call that switches replication, while another process keeps the database or one of its store files to itself: it recovers the database, moves a store or switches replication, or it was stopped meanwhile | Yes, and at least 10 seconds | None was started | Retry the call, or raise the busy timeout |
| Conflict | After a failed call that took your transaction with it ([below](#several-writers-on-a-cwal-set)) | No | Already rolled back; every later statement and commit fails until the rollback | Roll back and run the transaction again |
| Conflict | A transaction started with `begin`: at a write, or at its commit | Only for the first member it writes | Still open; every later statement and commit fails until the rollback | Roll back and run the transaction again |
| CommitSetBroken, CommitSetNeedsRepair, MemberOwned | At open, at `begin` or at a commit, also that of a single write | No | See the second table below | See the second table below |

A prepared statement that is refused with one of these errors before its first
row is already reset. Step it again to run it from its start with the same
bindings. Resetting it first is allowed and returns ok; the step has already
reported the error. The same holds for a prepared `COMMIT` that fails with a
constraint error because of a deferred foreign key: only the step returns the
error, not a later reset or finalize. The transaction stays open. Repair the
rows and step the `COMMIT` again, or roll back.

The errors are `error.Busy` and `error.Conflict` in Zig, `ZOVA_BUSY` (10) and
`ZOVA_CONFLICT` (43) in C, and the same status in each binding
(`Status::Busy` and `Status::Conflict` in Rust, `StatusBusy` and
`StatusConflict` in Go, the status name in Python and JavaScript).
`BusySnapshot` (`ZOVA_BUSY_SNAPSHOT`, 19) reported a write from an old view in
1.6.x. A native database on files now reports that case as `Conflict`.

- **"Run the transaction again"** means repeating its reads as well as its
  writes, so the decision belongs to the caller; Zova never retries a
  transaction itself.
- **A stale view cannot heal by waiting.** Its snapshot predates a commit, and
  writing from it would overwrite data it has not seen.
- **An immediate transaction does not fail with `Conflict`.** It reserves every
  member before it reads, and Zova's own write calls reserve what they write
  when no transaction is open.
- **A backup or compaction can return `Busy` for a write on its own handle.**
  It does, and writes no file, while a write outside a transaction still runs
  there, such as an `insert` whose `returning` rows are not all read. Waiting
  does not help: read the rows or reset the statement, then copy again. See
  [copying a bound set](storage-compatibility.md#copying-a-bound-set) for a copy inside a transaction,
  and [holds and `Busy`](#holds-and-busy) for a copy beside a prepared transaction.
  A reclaim of free space, every change-tracking call but a consumer's expiry,
  and an online index build return `Busy` there too, in an in-memory database
  as well, and change nothing.

What each of the errors of the commit protocol means:

| Error | What to do |
| --- | --- |
| `Conflict` | Another writer committed a change this transaction read or wrote first, or held a member this transaction needed to write: for the first member it writes, past the busy timeout; for any later one, at that moment. The transaction stays open, but every later statement, Zova call and commit on the handle fails with `Conflict` until it is rolled back. Roll back and run the transaction again. A statement outside a transaction that fails with `Conflict` did nothing and can be run again. If a query of an ended transaction is still open, finish or close it first ([overlapping statements](#statements-that-overlap-on-one-handle)). |
| `Busy` from a statement that changes a table, or from the commit of a declared or prepared transaction that does | Another handle's `begin` transaction was still being committed when the busy timeout ended. The change was rolled back; run it again. See "Tables another handle changes meanwhile" under [Several writers](#several-writers-on-a-cwal-set). |
| `CommitSetBroken` | A cross-file commit failed or crashed after part of it had published, and recovery could not clear the member for this call. Roll back and retry the transaction on the same handle: the next transaction recovers the member while other handles stay open. A single statement outside a transaction is rolled back already, also one with `RETURNING` that has returned rows: ignore those rows and run it again. If it persists, close every handle on the set, then open it again. |
| `CommitSetNeedsRepair` | The set is in a state Zova cannot resolve alone. Do not retry the same call. If a read-only open failed, open the set read-write once, with no other handle open: that finishes an interrupted promotion (if the message says so, promote the standby again instead), and finishes or rolls back an interrupted enable or disable of CWAL or replication. If the message names prepared transactions of another installation, resolve them on the original installation ([copies](#copies-of-a-set-with-prepared-transactions-fail-closed)). If it names a prepare file in `<main>-prep/` that is damaged or missing, restore the file. If it says a torn commit was already checkpointed, see [a crash that leaves a set unusable](#a-crash-that-leaves-a-set-unusable). If it says that a store was changed or replaced outside Zova, see [a store file that was replaced](#a-store-file-that-was-replaced). If it says that another database's bind reset a store's commit marker, copy out what the files hold with `zova salvage`. If it names a plain header beside a `-zwal` file that still holds frames, a replication disable was interrupted by a power loss in an earlier 2.0 pre-release: copy out what the files hold with `zova salvage`. A deleted database can also have left that file at the same name; if you know that it did, move the file away and open the set again. Otherwise do what the message says, or copy out what the files hold with `zova salvage` from a CWAL build, or the Zig salvage open. Salvage drops prepared transactions, so do not use it for those two cases. |
| `MemberOwned` | A member file belongs to another set: one that has it open, or, if the message says that the store was bound to another database, one that bound it since, whose path the message gives. Close that set first; in the second case, put this database's own copy of the store back (if the copy has another modification time, [accept it](#a-store-file-that-was-replaced) with `zova relocate-stores`), or copy out what this database holds with `zova salvage`, which leaves that store out and names it. If the message says that one database is a file copy of the other, see [a file copy of the main database](#cross-file-commit-protocol). A bind returns it for a store that another database still lists: unbind it there first. |
| `BoundStoreNotFound` from SQL that writes into a store | The store is attached but not bound: its bind has not finished, failed, or was interrupted by a crash. The error detail names the store. The statement changed nothing; what its transaction changed before stays, and the transaction can go on and commit. If the bind still runs, write again after it has finished. If it failed, bind the store again: that first undoes the failed bind. |
| `CantOpen`, `NotZovaDatabase`, `Corrupt`, `BoundStoreInvalid`, `SqliteError` or `CommitSetNeedsRepair` from an open, if the message says that a store cannot be used | The store's file is damaged, is another file, or cannot be read. The message names the store, the file and what is wrong with it. If the file cannot be read, let the process read it. Otherwise put the store's own file back or restore a backup. Without either, move the file away as the message says: `zova salvage` then copies what the other files hold, and `zova drop-lost-stores` gives up the store and all its data. |

## Bound stores

A bound object, vector or graph store is a separate file attached to the main
database. Every member of a native set uses WAL and the cross-file commit
protocol described below: Zova creates each store in WAL mode, a bind or split puts the store in WAL mode before it records
the binding, and a backup or compaction leaves every member of its copy in
WAL mode. A bind that cannot switch the store, because another connection
holds it, fails with `Busy` and records nothing.

Each file still keeps its journal mode in its own header, so a `PRAGMA
journal_mode` on main or on one store (`object_store`, `vector_store`,
`graph_store`) can take a member out of WAL mode. Do not do that: the
rollback journal is not a supported native configuration. An open, read-only
or not, refuses a native database or set with any member out of WAL mode,
a single file included, with `BoundStoreInvalid` and a message naming the
member and its journal mode, and it changes no file. Such a set was not
written by a supported native build; recreate it, for example by migrating
its 1.x original or restoring a backup made by a supported build. The
browser package keeps its own journal mode and is not checked.

A CWAL handle refuses to change `journal_mode`, with SQLite's `not
authorized` error. It refuses to change `application_id` in the same way, and
the error message says why: Zova marks the main file of a CWAL set with it.
Without the mark the set would not open. Reading `application_id` works. `zova info` reports the
set's commit protocol.

A multi-file commit is atomic across a crash, and a read transaction sees every
member at one commit. That holds for `BEGIN`, `COMMIT`, `END`, `SAVEPOINT` and
`RELEASE` in SQL text too.

Every handle that opens the main database attaches the bound stores recorded
in it, so readers need no extra setup. Open checks each store against main's
binding record in one read transaction: the path and the store's identity. A
store of another set at that path makes open fail with `BoundStoreInvalid`, or
with `MemberOwned` if the file `<store>-cwal-own` beside it names that set, and
a store file that was never bound to this set with `CommitSetNeedsRepair`. It fails
with `CommitSetNeedsRepair` for any of them if Zova can still see that the file is
[not the one it left](#a-store-file-that-was-replaced). If the
file is this set's store, but was bound again since or is a copy from before its
last bind, the message says so. A
store's public `epoch` (`listStores`,
`zova_database_bound_store_info`) is always the store's own counter.

An object writer on a bound object store advances the store's epoch once,
when `finish` stores the object, even when that object already existed. The
chunks it commits while it streams, and the chunks that `cancel` (or
`deinit` of an unfinished writer) removes again, leave the epoch unchanged:
they belong to an object that is not stored yet.

An object writer saves into the store that held the set's objects when the
writer was opened. When a bind, a split or an unbind moves the set's objects
elsewhere before `finish` commits, on any handle of a CWAL set, `finish`
fails with `BoundStoreNotFound` and saves nothing; `write` can fail the same
way while it stores chunks. Cancel the writer and write the object again with
a new one.
`cancel` also removes the chunks that a split moved to the new store.

A write to a store advances the epoch in the store only and neither reads nor
writes main, so it commits that store alone. Replacing or restoring one file of
a set outside Zova's APIs is unsupported; an open detects [some
cases](#a-store-file-that-was-replaced).

A CWAL set whose store files were moved or renamed does not open until `zova
relocate-stores` (`Database.relocateStores`, `zova_database_relocate_stores`)
has saved their new paths; see
[Optional Bound Stores](../README.md#optional-bound-object-vector-and-graph-stores).
The open fails with `NotZovaDatabase`, also while another handle has the set
open, and creates no file. If a process died after its last commit, the open
fails with `CommitSetNeedsRepair` until the file is back. The message names the
store and its recorded path in both cases.
If every access to the recorded path fails, as on a disk that failed but is still
mounted, Zova cannot see whether a newer copy of the store is there. `zova
relocate-stores` then accepts the new file only if the last handle closed the
database cleanly and left the file as it is, with every commit in it. Copy the
file with its modification time, as `cp -p` does. Otherwise the relocation fails
with `CantOpen` and changes nothing: unmount the disk, then relocate the store
again.
If a relocation was interrupted after it saved the new paths, and you then put a
store back at its old path, the open fails with `CommitSetNeedsRepair` as well.
The message names both paths; call `zova relocate-stores` with the present path
of every store that the relocation moved.
Move a store file together with every `-wal`, `-zwal` and `-cwal-own` file beside
it. The last one names the database that has the store: without it, another
database can bind the store, and this one can then no longer use it. An open or a
relocation says so, and names the other database if the `-cwal-own` file does.
While a prepared transaction holds main, it fails with `Busy`; that section says
how to resolve the transaction first, through symbolic links at the recorded
paths.

A set whose store file is lost for good cannot be opened, not even read-only. A
backup of the whole set from before the loss is the best way back. Without one,
`zova salvage` copies what the other files hold into a new database, and names
each store that has no file, or none that can be accessed, with its path, under
`missing_stores`. A store that a process was unbinding when it died can be left out
too; the issue `store_unbind_unfinished` names it and says how to keep it. The files may disagree about the last commit that wrote more than one of them. A
replication source is refused; remove the lost store first.

### Removing a lost store

`zova drop-lost-stores <main.zova> <kind>-store:<name>... --confirm-data-loss
[--relocate <kind>-store:<name>=<path>]... [--commit-prepared <id> |
--abort-prepared <id>]...`
(`Database.dropLostStores`, `zova_database_drop_lost_stores`) removes stores
whose files are lost from a CWAL set, so that the set opens again. Without the
confirmation the call fails with `InvalidArgument` and changes nothing. What you
lose:

- all data of the stores, also commits that were only in their WAL files;
- the other half of past commits that wrote a lost store and another file: that
  part stays, so these commits are no longer whole;
- the target of every reference to an object, a vector or a graph node in a lost
  store. The references stay in the other files, and Zova cannot find them.

Name every store that has no file in one call: one that is left out makes it fail
like an open. No other handle may have the set open (`Busy`). The call reads,
changes and deletes nothing at the recorded path of a lost store. All stores go
in one commit, together with the new paths and the decisions below. If the
process ends before that commit, the set is as it was, and the call can be made
again; after it the stores are gone, and a second call fails with
`BoundStoreNotFound`, and the set opens; the exception is described below the
table. What such a call left over, the files of prepared
transactions that it resolved, the next open for writing cleans up.

| State of the set | Result |
| --- | --- |
| A file is at the recorded path of the store | `BoundStoreExists`: the store is not lost |
| Every access to the recorded path of the store fails, as on a disk that failed but is still mounted | `CantOpen`: the store may not be lost. Unmount the disk, then call again |
| A prepared transaction wrote the lost store, or holds main | `Busy`, which names it, unless the call has [the decision for it](#prepared-transactions-of-a-lost-store) |
| A prepared transaction holds another store, and the newest commit over several files that wrote it wrote the lost store too | The same |
| Another prepared transaction, also one that only read the lost store | Allowed. It stays prepared, unless the call has the decision for it, and does not keep a store out that is bound later |
| A replication source | Allowed. The history is interrupted: [mint a new one](replication.md#unsupported-cases) and create the standbys again |
| A standby | `ReplicationStandby`: create it again from a new export |
| Another store was changed or replaced outside Zova | `CommitSetNeedsRepair`: put that store's own file back, or accept its file with `--relocate` and its present path |
| Another store was moved | Name its new path with `--relocate` |

`--relocate` follows the rules of `zova relocate-stores`, also about older copies
([below](#a-store-file-that-was-replaced)). One case differs: a crash interrupted
a commit that wrote several files, and the named file lacks that commit. If the
file is as the last clean close left it, the commit is rolled back, as an open
does it. Otherwise it could be an older copy of a store that had the commit, and
the call fails with `CommitSetNeedsRepair`. If you know that it is the store's
own file, put it at its recorded path, remove the lost store without
`--relocate`, and then use `zova relocate-stores`.

Two things are saved right before the commit that removes the stores: that a
source's history is interrupted, and that a changed file which `--relocate`
accepts is the store's file now. When the call fails or the process ends between
the two, the set still has its stores, but the history is interrupted already,
and an open may not refuse that file any more. A call that is refused, for one
of the reasons in the table for example, changes neither. Make the same call
again to finish: it does not interrupt the history a second time.

A call that is refused can have rolled back a commit that a crash had
interrupted, as an open does before it looks at the stores. Its message says so
then, instead of "nothing was changed"; the stores are still in the set.

If a promoted set still has the paths that the promotion gave its stores, and the
process ends right after the commit, the next open can fail because a store that
the call moved is looked for at its former path. Then name its new path with
`zova relocate-stores`. The message of the second call, which fails with
`BoundStoreNotFound`, says this too.

Check first that the file is lost, and not on a disk that is not mounted: Zova
cannot tell the difference. If the file comes back later, the set ignores it.
Files that were left beside the lost one, such as a `-wal` or `-zwal` file, stay there;
remove them yourself, or move them away before you create a store at that path.

#### Prepared transactions of a lost store

A transaction that was prepared before the loss waits for its coordinator's
decision, and it can be resolved no more while its set does not open. Give the
decision to the call that removes the store: `--commit-prepared <id>` or
`--abort-prepared <id>`, with the id as `zova info` prints it, 32 hexadecimal
digits (`prepared` in the APIs). Without it, the call fails with `Busy`, changes
nothing, and its message names every transaction that is in the way.

- Ask the coordinator first. An abort of what it has committed elsewhere, or a
  commit of what it has aborted, cannot be taken back.
- A commit keeps only what the transaction wrote outside the lost stores. The
  call saves that part, and the outcome, in the same commit that removes the
  stores: after a crash either all of it is there or nothing.
- The outcome is recorded in the main file. `resolvePrepared`, `preparedOutcome`
  and `forgetPrepared` find it there. As always, a backup starts without the
  outcomes of prepared transactions.
- When the transaction was committed before the loss, but the record of that
  was in the lost store, the other files that it wrote show it: an abort is
  refused, and a commit does not save the data a second time. If the
  transaction wrote only the lost store, nothing is left that shows it, and
  the call records the decision that you give.

A decision against the recorded outcome, or for an id that the set does not have,
fails with `InvalidArgument`.

### A store file that was replaced

An older copy of a store file, from a file backup for example, has the right
identity, and nothing in the main file says which commits the store had. Zova
therefore records the size and the modification time of each file in
`<main>-cwal-snap`, at each checkpoint of the file, at the end of a bind and of a
relocation, and when the last handle of the set closes. The first open after that, also after a process that had the
set open was killed, fails with `CommitSetNeedsRepair`, names the store and
changes nothing if the main file is as Zova left it, and the store's file has
another size or modification time. That also happens when another program
wrote to the store, and when the same contents were copied there again without
their modification time. A renamed file and a file whose rights changed are
accepted. So is a whole set that was restored together, unless the copies kept
their modification times, the main file did not change since the backup, and
the files that Zova keeps beside the set (`-wal`, `-cwal-snap`) were left in
place: delete those first, or restore the whole directory.

After a kill, a store can be refused although it lost nothing: another SQLite
program that opens it, even only to read, copies the commits of the store's WAL
into the file when it closes.

2.0.0-alpha.2 can record a wrong time: a handle was open while another one
unbound a store and then bound or split another, ran nothing afterwards and
closed last. The next open then refuses the new store, in this release too,
although nothing replaced its file. Accept it as below.

Put the store's own file back. If the file at the path is the one to use,
accept it with `zova relocate-stores` and its present path. Name every store
that was changed: a relocation that leaves one out fails too, names it and
changes nothing. If the relocation is killed, repeat it.

The check stays until the store is back: an open or a command that fails
because the file is missing or cannot be used, such as `zova doctor`, does not
end it. One case has no check: a process was killed or the power failed while a
checkpoint wrote to the store's file, and the file was replaced before the next
open. Nothing shows then how Zova left the file.

An open after a crash drops a cross-file commit that one of the files lacks. It
does so only once it knows that the set opens without that commit. If it is
refused because the file at a store's path is not the store, or lacks what the
set needs, every commit stays in its WAL: put the store's own file back, together
with its WAL, and all of them are there again.

If the changed file has a WAL with commits beside it (`<store>-wal`, or
`<store>-zwal` with replication), at its recorded path or at a new one, the
relocation fails with `CommitSetNeedsRepair`, names the WAL and changes nothing.
The commits may belong to another copy of the store, and would then damage this
one. Zova cannot tell:

- Best, put the store's own file back **together with its own WAL and its
  modification time** (`mv`, or `cp -p`). Such a file is not a changed one, and
  is accepted at its recorded path and by a relocation to a new one.
- To use this file **without those commits**, an older copy for example, move
  the WAL away and relocate again. The commits are gone from the set then.
- If this is the store's own file with its own WAL, and only its modification
  time is lost, close every program that uses the set, delete
  `<main>-cwal-snap`, and open the set, or relocate the store if it was also
  moved. Zova creates the file again. Be sure of it: without the file no check
  stops an older copy, which the WAL then damages.

A relocation also fails, with `CommitSetNeedsRepair`, if the last commit
that the file lacks wrote other files too: then only the store's own file, or a
backup of the whole set, helps. The commits that an accepted file lacks are
gone; the command cannot tell and prints `proven=false`. On a replication
source, a store accepted that way, at its present or at a new path, interrupts
the history:
[mint a new one](replication.md#unsupported-cases) and create the standbys
again. A standby cannot accept a file; create it again.

An open does **not** detect:

- some store files replaced after a power loss. If the store's last commit also
  wrote another file, recovery can take it for an interrupted one and discard it
  in the other files too;
- a store file replaced after a process was killed during a checkpoint of that
  file, and any store file replaced after one was killed during a checkpoint of
  the main file, or while it enabled or disabled replication, **if the set was
  not opened in between**. A close, a bind and an unbind checkpoint the main file
  too. The first open that finds no other process using the
  set brings the check back when it has recovered the files, also a read-only
  one. It does not if it is killed before that, or cannot write and sync the
  files. While another process still has the set open, the check stays off until
  the next complete checkpoint of the file;
- a store file replaced after a kill or a power loss, if the store was bound or
  relocated and neither a checkpoint of the store, a clean close nor such an
  open followed;
- a store file deleted or replaced while a program has the set open;
- an older copy that was given the recorded size and modification time;
- a replacement or a change that keeps the file's size and comes within one step
  of the file system's clock, up to 15.6 ms on some Windows versions, after
  Zova's last write to it: the file then has the recorded size and modification
  time;
- a replacement made while the main file had another name, or before the first
  open after a change of its path, except on a replication source: Zova may have
  written the store under the other name. A relative path, a symbolic link and
  another letter case, where the file system ignores it, are the same path;
- the main file replaced as well, by a copy of another age;
- any replacement if `<main>-cwal-snap` was deleted, if the set was last closed by
  2.0.0-alpha.1, or last used by a process of 2.0.0-alpha.2 or earlier that was
  killed;
- an older copy of a missing store, if 2.0.0-alpha.2 tried to open the set, or
  ran a command on it, while the store was missing.

Copy and restore a set only as a whole, with `zova backup`.

### An empty file in place of a database or store

A copy that fails on a full disk, or a wrong command, can leave an empty file at
the path of the main file or a store. The WAL of the file that was there
(`-wal`, or `-zwal` on a replication-enabled set) can still hold its last
commits, but SQLite takes an empty file for a new database and deletes the WAL
beside it.

Zova therefore refuses a file of 0 or 1 byte that has a WAL or a rollback
journal with bytes in it beside it. Every open and every command that reads the
file does so, and changes no file. The error is `NotZovaDatabase` for the main
file, for a file opened by itself and in salvage; `CommitSetNeedsRepair` for a
store of the set that is opened; and `BoundStoreInvalid` for a store named to
`zova relocate-stores`. The message names the empty file and the WAL.

Put the database's or the store's own file back at that path, and leave the WAL
where it is: the next open finds every commit. Other programs do not make this
check, so do not open the empty file with them, the `sqlite3` shell included.
Neither does an `ATTACH` in your own SQL on an in-memory database, which SQLite
runs by itself; a database with a file refuses every `ATTACH`.

### Cross-file commit protocol

Every database on files uses the cross-file commit protocol (CWAL). A
transaction that writes several members commits atomically across them, even
across a crash, and one read transaction sees every member at one commit.
There is no option for it: a new database is a CWAL set of one file, and a
bind or a split adds members to it. Windows has
[limits of its own](#cwal-on-windows). In-memory databases and the browser
package have no CWAL. An in-memory database cannot bind or split off store
files (`Misuse`).

**Databases without CWAL.** 2.0.0-alpha.1 could also create or migrate a
database without the protocol ("plain WAL"). Zova no longer opens such a
database, read-only opens included. The open fails with `MigrationRequired`
(`ZOVA_MIGRATION_REQUIRED`), and the message names the command. The files stay
unchanged. `zova migrate <source> <destination>` writes a CWAL copy of the
whole set; see
[storage compatibility](storage-compatibility.md#databases-without-cwal).
`zova info`, `zova format`, `zova doctor` and `zova salvage` still read the
original.

Commits cost the same as without the protocol, and opening a database costs more; see
[What CWAL costs](#what-cwal-costs).

- **Opening** needs no option: open detects a CWAL set. A handle opened
  with busy timeout 0 waits up to 10 seconds for a lock. While another handle
  has the set to itself, for `zova relocate-stores` or `zova drop-lost-stores`,
  to switch replication on or off, or to promote a standby, an open waits until
  that call is done, and so it does while another process recovers the set. If
  that takes longer than the busy timeout, and at least 10 seconds, the open
  fails with `Busy`: the other process may be stopped. Only the time that the
  open waits counts, not a recovery of its own. An open of the standby itself,
  read-only or to apply or promote it, returns `Busy` at once while the standby
  is promoted.
- **Writers.** A CWAL set admits 64 read-write handles at once, in any
  number of processes; the next read-write open fails with a busy error that
  names the limit. Read-only handles are unlimited and run beside the
  writers. See [Several writers on a CWAL set](#several-writers-on-a-cwal-set).
- **Queries outside a transaction.** A query stepped outside a transaction
  reads every member at one commit and keeps that read until it finishes,
  fails, or is reset or finalized. On the same handle, a Zova write call or a
  savepoint call made meanwhile fails with a misuse error; finish or reset the
  query first. New in 2.0: Zova 1.x allowed the write. A SQL
  statement may write meanwhile; see
  [Statements that overlap on one handle](#statements-that-overlap-on-one-handle).
- **Other connections at the first open.** The first handle to open a CWAL
  set, when no other handle has it open, recovers the set and resets each
  member's `-shm` file. While any other SQLite connection, in this process
  or another (an `sqlite3` shell, another program), has a member file open,
  that open waits up to its busy timeout and then fails with a busy error.
  Close such connections, then open again. In Python, close a `sqlite3`
  connection with `close()`: its `with` block only ends the transaction.
- **Do not open a member file with another SQLite library in the same
  process,** such as Python's `sqlite3` or a second copy of SQLite linked into
  the application. POSIX file locks belong to the process, so closing that
  connection releases every lock this process holds on the file, including
  CWAL's.
- **Other SQLite connections** to a member, such as the `sqlite3` shell or
  another program, can read it and run `passive` checkpoints while CWAL
  handles have it open. Their writes, and their `full`, `restart` and
  `truncate` checkpoints, return `SQLITE_BUSY` until the set's last handle in
  every process has closed. One exception: a store that was bound while other
  handles were open is protected only by the handles that have used the set
  since then. If those have closed or died, other connections can write it.
  Close other connections before a set's first handle opens: that open
  replaces each member's `-shm` file, and a connection that still has the old
  one open is not held off.
- **Another SQLite connection that starts to read while a transaction is being
  prepared** can see that transaction's rows, which are not decided yet. Rarely,
  when all read marks of the WAL are in use or the connection cannot write the
  `-shm` file, it can then also read a mix of old and new rows without an error.
  So does `zova salvage` with a set that Zova refuses to open, while another
  process has it open. Open Zova databases read neither. Read a set that prepares transactions through Zova.
- **Errors.** A cross-file commit that crashed or failed after part of it had
  published fences its members until the next transaction that needs them
  recovers them, while other handles stay open; a call fails with
  `CommitSetBroken` only when that recovery cannot finish; a set that cannot be repaired safely fails with
  `CommitSetNeedsRepair`; a member file that another open set owns fails with
  `MemberOwned`.
- **A store belongs to one database.** A bind of a store file that another
  database still lists fails with `MemberOwned`, names both files and changes
  neither, whether that database is open, closed or crashed, and an open of
  that database does not notice the attempt. Unbind the store there first. If that database crashed during an unbind, it may not be
  certain whether it still lists the store: open it once, close it, and bind
  the store again. The bind goes ahead only if nothing exists at that
  database's path any more. A file there that cannot be read, or that is not
  a Zova database, refuses the bind too: move such a file away if the
  database is really gone. A database that was moved, or whose disk is not
  mounted, looks gone, and so does the owner of a store file copied without
  its `-cwal-own` file. The bind then takes the store: the moved database
  fails to open with `MemberOwned`, names the store and loses nothing. To use
  it again, unbind the store from the other database and put a backup of the
  store at its path, or copy the rest with `zova salvage`, which names the
  store as left out. Two limits apply to such a bind: a prepared transaction
  of the moved database that holds the store can no longer be committed, and
  the new owner may see the store's part of a commit that a crash of the moved
  database interrupted.
- **A store that is being bound.** From the moment a bind has found the store
  free until it has recorded the new owner, nothing shows whose the store is.
  An open, `zova relocate-stores`, another bind, or a handle that attaches the
  store waits then, up to the busy timeout, and fails with `Busy` after that.
  The same holds while another database recovers its stores after a crash and
  the store has no owner recorded yet.
  If the store's record names another existing database by then, it fails with
  `MemberOwned` instead, as below.
- **A store that another database bound since.** The first database leaves
  the store's files alone. It opens without the store if only an interrupted
  bind or a finished unbind still names it, and fails with `MemberOwned`
  otherwise. If the database that claimed the store last is no longer at its
  path and the store does not show whose it is, the open fails with
  `CommitSetNeedsRepair`, names the store and changes nothing. If the
  `-cwal-own` file is missing or was damaged by a power loss, the store's own
  content decides: a database whose list shows an older bind of it than the
  store does leaves it alone in the same way. 2.0.0-alpha.1
  let a second database bind a listed store. If that bind did not finish, the
  first database opens with all its commits if it was closed and its files
  were not moved or written since. Otherwise it fails with
  `CommitSetNeedsRepair`: the bind removed the marker that shows whether the
  store's last commit is whole.
- **A file copy of the main database.** The main file records the paths of its
  store files, so a copy of it made with `cp` leads to the original's stores.
  Such a copy fails to open with `MemberOwned`, read-only too and whether the
  original is open or closed; the message names the store and the original, and
  neither database is changed. Use `zova backup` for a copy. To keep a file
  copy, copy each store file as well, with every handle of the original closed,
  and give the copy its own files with `zova relocate-stores`, which accepts
  them although the original's are in place. It refuses to leave the copy a
  store that the original still lists. If the original is no longer needed,
  remove its main file, and the copy opens. The check reads the `-cwal-own`
  file beside each store, which names the database that opened the store last.
  So a copy still opens with the original's stores, and a commit through it can
  make the original unusable, if that file was deleted or lost in a power loss,
  or if the original is not visible at its path, such as in another container.
  A copy that 2.0.0-alpha.1 opened last has the stores: then the original is
  refused until the copy's main file is removed. An open that finds the other
  database being opened or closed waits for it, and fails with `Busy` after the
  busy timeout.
- The browser package does not offer CWAL.

### CWAL on Windows

CWAL works on Windows x86_64 from Windows 10 version 1607 and Windows Server
2016 on, with these limits.

- **Not qualified against crashes and power loss yet.** Windows passes the
  same functional tests as Linux and macOS. Since 2.0.0-alpha.1, the suites
  that kill a process in the middle of a commit, a bind, an unbind, a
  replication step or an index build run there too, and so do the suites that
  simulate a power loss. The simulated power loss has not been run to the end
  for every case, and power was never really cut.
- **NTFS only.** On any other file system (exFAT, FAT32, ReFS) create,
  migrate, bind and an open fail with `ZOVA_UNSUPPORTED_FILESYSTEM`. A backup,
  compact copy or restored file can be written there, but opens only once it
  is on NTFS.
- **Path length.** The full path of a CWAL set's main file can have at most
  203 characters, and that of a store file 248, because Zova adds longer
  names beside them and Windows allows 260. A longer path fails with
  `ZOVA_CANT_OPEN` before anything is written, and the message names the
  limit. A backup, compact copy or restore does not check it; the copy opens
  once its path is short enough.
- **Recreated files.** Prepared transactions and standbys recognise the
  installation they belong to by the main file's volume, file index and
  creation time. On NTFS a file index can come back once its file record
  was reused 65,535 times, and a tool can set a creation time. A file that has both values of
  an earlier file on the same volume is taken for that file. Do not put a
  copy in place of a main file that has prepared transactions or is part of
  replication.
- **Files another program holds open.** Windows refuses to rename or delete
  a file while a program has it open without allowing that, as a backup or
  virus scanner can. Zova repeats such a step for one second and then fails
  with a busy error. Once the other program has closed the file, repeat the
  call. Some calls need more than that:
  - Enabling or disabling replication can leave the handle read-only. The
    next read-write open undoes the enable or finishes the disable.
  - Creating a standby can leave files behind. Delete `<path>` and
    `<path>-standby`, then create it again.
  - Promoting a standby closes its handle. Open the standby and promote it
    again. If opening it returns `ZOVA_REPLICATION_NEEDS_BOOTSTRAP`, it is
    already promoted, and the next read-write open of the set finishes the
    promotion.
  - Resolving a prepared transaction returns `ZOVA_CANT_OPEN` instead,
    because its outcome can be recorded by then. Repeat it with the same
    decision.
- **Network shares** are refused, for main and for every bound store, also
  through a mapped drive or a junction.

### A crash that leaves a set unusable

A process that dies inside a cross-file commit leaves a partial commit.
Recovery removes it, which is safe only if none of it reached a database
file. Zova's own handles never copy it there, but a checkpoint by another
SQLite connection can. Recovery looks for such copies, and if it cannot rule
them out it refuses: a write fails with `CommitSetBroken`, and an open with
`CommitSetNeedsRepair` ("torn commit already checkpointed").

**The refusal is permanent.** Every later write and open fails the same way;
reads on handles that are still open may return `Busy`. No tool repairs the
set. Recovery changes none of its files, so the data is retained but not
accessible through Zova. `zova salvage` is not a repair: it copies the rows
that each file holds into a new database, can include part of the commit that
died, and cannot read a replication-enabled set. To get a consistent database,
restore a backup.

If the message says that a file lacks a commit, see
[a file that lost commits](#a-file-that-lost-commits).

Recovery can also refuse a set that was safe, because an unchanged page looks
the same as a copied one. This can happen after these crashes, all inside a
cross-file commit:

- **Every process on the set died,** and the lowest page that the commit wrote
  to a member, among those with no earlier version in its WAL, had not
  changed. SQLite sometimes writes such pages.
- **The writer was killed while it updated a member's `-shm` header,** other
  handles stayed open, the same kind of page had not changed, and before the
  next write either a process with a build from before this check read the set, or a
  reader was killed at one point while it rebuilt the `-shm` index. Run the
  same Zova build in every process to avoid the first.
- **Every process that had used a store died,** other handles stayed open but
  had not used that store since it was bound, and the same kind of page had
  not changed.
- **Page sizes above 4096:** in the three cases above it is enough that the
  first 4096 bytes of that page had not changed. If every process died, this
  applies only when the `-shm` file is missing, was rebuilt, or is not valid.
- **Another SQLite connection checkpointed the partial commit,** but only
  pages that the WAL still had an earlier version of.

To lower the risk, do not checkpoint a member from another program while the
set is in use, or after a crash before Zova has opened the set again. In the
`sqlite3` shell, closing the last connection to a file checkpoints it too.

**Work by another connection on a store with a partial commit.** Between the
crash and the next write or open through Zova, another SQLite connection can
write or checkpoint such a store if no open handle protects it: every process
on the set died, or every process that had used that store did (see the
exception above). Recovery does not delete that work. It refuses instead, with
the errors above ("a commit from outside the protocol follows the torn one",
"torn commit already checkpointed" or "no commit in WAL" for an open), and
reads that need that store return `Busy`. The other connection can still read
its own rows with plain SQLite. The refusal is permanent, except when the
other connection overwrote a part of the commit that had not been published
yet, or emptied the WAL beside such a part: then closing every handle and
opening the set again recovers it and keeps the other connection's rows. Opening the store in the `sqlite3` shell and
closing it is enough to cause this, because it checkpoints.

One case is not detected: a checkpoint by another connection that a power
loss or system crash interrupts, because its writes can then reach the disk
in any order.

### A file that lost commits

If the `-wal` file of one member is deleted, cut short or replaced by an older
copy after a crash, that member lacks commits that the others have. (In a
replication-enabled set the file is called `-zwal`.) Zova finishes each commit
in all of its files before the next one can start in any of them. So a crash
interrupts at most one commit of a file, its newest one. When another file has a
later commit, or has two commits that the member lacks, the missing one was not
interrupted, it was lost. The open then fails with `CommitSetNeedsRepair`, names
the file, and changes no commit in any file.

- Put the lost `-wal` file back as it was, if you still have it. Every commit is
  there again.
- Otherwise restore a backup, or copy out what each file holds with `zova
  salvage`. The copy can have a part of a commit.
- Or give up that store and all its data: move its file away, as the message
  says, and run `zova drop-lost-stores`. The other files keep all their commits.

The damaged file itself can be damaged beyond the missing commits, also if the
set opens: check it with `zova check`.

A disk that loses data after it has reported it as saved can cause the same after
a power loss.

Zova cannot notice every such loss. It opens the set without a message in these
cases:

- **Only the newest commit is missing.** It is the newest one in every file that
  has it, and that file has no other commit that the damaged one lacks. It looks
  as if the crash had interrupted it, and Zova removes it from the other files
  too.
- **Every other file of the missing commits has a later one without the damaged
  file, and the missing commits are no longer in a `-wal` file,** because they
  were copied into the database files. The other files then keep their part of
  the missing commits. The same can happen while the commits are still in a
  `-wal` file, if its database was unbound since, if its schema changed since (a
  table, index, view or trigger created, altered or dropped, or `VACUUM`), or if
  one handle made it larger both before and after the last checkpoint.
- **The missing commits had changed only the damaged file.** No other file knows
  about them.
- **After a power loss, or if two files are damaged: a later, interrupted commit
  without the damaged file had reached another file, but not the main one.** Zova
  then removes the missing
  commit from the other files too.

So keep the `-wal` files together with their databases, and do not delete or
replace one by hand.

### Several writers on a CWAL set

New in 2.0. Every read-write handle on a CWAL set, pooled or not, in this
process or another, may write. Each member file has its own reservation, so
writers on different members commit at the same time, and a writer waits only
for the members it writes. Zova picks a strategy for each transaction when it
begins and keeps it until the transaction ends:

| Transaction | Strategy | Waits | Can fail with `Conflict` |
| --- | --- | --- | --- |
| A Zova call (`putVector`, `kvPut`, `putObject`, a graph write, …) outside a transaction | Declared: it reserves exactly the members it writes, before it reads | Up to the busy timeout for those members, then `Busy` | No |
| `beginImmediate`, `BEGIN IMMEDIATE` | Declared on every member | Up to the busy timeout for every member, then `Busy` | No |
| `begin`, `BEGIN`, `SAVEPOINT` outside a transaction | Optimistic: it reserves nothing at `begin`, reads every member at one commit, and is checked against the members it used | At its first write, for that member, with randomized backoff, up to the busy timeout. It does not wait for a later member | Yes |
| A SQL statement outside a transaction that writes | Optimistic for that statement, checked against the members it read | Like `begin`; `Busy` when its first member stays reserved | Yes |
| A read-only Zova call or query | A read of every member at one commit | No | No |

- **Turns.** Writers that have waited more than a few milliseconds for the same
  member get it in the order in which they came, whichever handle or process
  they belong to. A write that starts later waits behind them. A process that
  dies leaves the row at once. One that is stopped costs each of the others
  about a tenth of a second, and again every few seconds. An optimistic
  transaction that waited while another one committed to the member gets
  `Conflict`. When the same handle runs it again, it waits beside the row, not
  behind it, until it has committed.
- **Commits that share a sync.** While others wait for the same member, a SQL
  statement outside a transaction can share one sync of the disk with the
  commits beside it. Each of them still returns only when its commit is on the
  disk, and nobody sees a commit before that. If the sync fails, every commit
  that shared it fails and is undone. If a process is killed during the sync, the
  next one does it again. If a process is stopped there, for example in a
  debugger, the commits that wait for its sync wait until it goes on or ends,
  also beyond their busy timeout, because they are in the file already. New
  writes of that member fail with `Busy` after the busy timeout and have written
  nothing. Queries go on.
- **`Conflict`.** An optimistic transaction fails with `Conflict` when another
  writer committed, to a member it read, after it began, or when another
  handle holds a member it needs to write. For the first member it writes, it
  waits up to the busy timeout before it fails; once it holds a reservation it
  never waits for another, so a later member that is held, even briefly, fails
  it at once. The check runs at its
  first write to each member and again at commit. After a `Conflict` the
  transaction stays open until the caller rolls it back, and every statement,
  Zova call, savepoint and commit on that handle fails with `Conflict`
  meanwhile, and so does the next step of a write that still has rows to
  return; its notifications are discarded, and no new ones are accepted
  ([below](#notifications-and-change-detection)). The rollback (`rollback`, SQL
  `ROLLBACK`, or handing a pool handle back) always succeeds.
  A savepoint helper with a callback (`withSavepoint` and its like in the
  bindings) rolls back a transaction it started itself.
- **When a failed call takes the transaction with it.** A Zova call that fails
  undoes its own changes, and your transaction goes on. An interrupt or a lack
  of memory can make that impossible. Then the call returns its own error, and
  Zova rolls back your whole transaction, so that no half of the call is saved.
  SQLite does the same by itself after an I/O error in a statement, a `SELECT`
  too, and when a write is interrupted. For lack of memory or disk space, it
  does so unless it can undo that statement alone; then your transaction goes
  on.
  - Every later statement, Zova call, savepoint, release, `ROLLBACK TO` and
    commit on the handle fails with `Conflict` until you roll back. Nothing
    you wrote in the transaction is saved.
  - A write that still has rows to return fails with `Conflict` at its next
    step. A query that is open goes on with the rows it began with, or it
    fails: after an I/O error or on a full disk, usually with the same error.
    One that calls `zova_notify(...)` fails with `Conflict`
    ([below](#notifications-and-change-detection)).
  - A write with `RETURNING` makes all its changes before it returns its first
    row. If it fails from then on, for example because memory or disk space
    runs out, it can't be undone alone: the whole transaction goes, also one
    that a `BEGIN` started while the write was open.
  - A read that fails inside a write, as in an `INSERT` into an R*Tree table,
    can take the transaction with it while the write itself goes on. None of the
    write's rows are saved then. It fails with `Conflict`, or with an error of
    its own if it has one, such as `Constraint`; either way everything after it
    fails with `Conflict` until you roll back. Outside a transaction only that
    write is lost, and each write that is open beside it.
  - `rollback()` works even while an interrupt is pending, and when it reports
    success no transaction is open. Called by an SQL function while the
    statement that calls it is running, it fails with `Misuse`.
  - If the call that failed was made by an SQL function, Zova rolls back when
    the statement that called the function returns. Until then, do not run a
    `COMMIT` on the raw SQLite handle, past Zova: it can save half of the call.
    If that statement is a write, it changes nothing more, saves nothing and
    fails with `Conflict`, also when the function hides the error.
  - A commit can fail and take the transaction with it, for example with `Busy`
    while another handle holds a file that the transaction has read, after an
    I/O error, or without memory. `commit()`, `COMMIT` in SQL text and the
    release of the savepoint that started the transaction then return that
    error, and everything after them fails with `Conflict` until you roll back.
    So `begin()` right after `Busy` from `commit()` needs `rollback()` first.
    After a commit over several files that failed on a disk error, `rollback()`
    can wait up to the busy timeout while another handle writes to one of the
    files.
    Closing the handle without a rollback undoes such a commit too, and can wait
    as long. If the disk still fails then, or the process ends before it, look
    after the next open whether the commit is there.
    A query that was open on the handle when such a commit failed can end with
    `Conflict` ([below](#statements-that-overlap-on-one-handle)).
    A commit that changed nothing can be tried again: with a deferred foreign
    key that is not satisfied, or while a write still has rows to return.
  - Only a transaction that you started waits for your rollback. After a Zova
    call or a single statement outside a transaction has failed, the handle is
    ready for the next one. So it is after `prepareTransaction`, which ends its
    transaction whatever the result
    ([below](#when-a-prepare-fails)).
  - This does not apply to `ON CONFLICT ROLLBACK`, `INSERT OR ROLLBACK`,
    `RAISE(ROLLBACK)` and a commit that a commit hook of your own refuses,
    which ask for the rollback, or to a statement that ends the transaction
    itself. After those, SQLite's rule holds: no transaction is open, and the
    next statement runs by itself.
  - An in-memory database keeps SQLite's rule in every case: after the failed
    call no transaction is open, the next statement is saved by itself, and
    `commit()` fails because there is nothing to commit. Check the error of
    each call there. Only a write that still has rows to return differs: it
    fails with an SQL error at its next step, or when you close it, because
    what it wrote is gone. After `ON CONFLICT ROLLBACK`, `INSERT OR ROLLBACK`
    or `RAISE(ROLLBACK)`, which ask for the rollback, it reports success there,
    and what it wrote is gone too.
- **A refused release.** Releasing the savepoint that started the transaction
  commits it, and that commit can be refused, for example with `Busy`,
  `Constraint` or `ReplicationBackpressure`. As in SQLite, a deferred foreign
  key or a statement that is still writing leaves everything in place, and the
  release can be tried again. After any other refusal the writes are gone, and
  every statement, call, savepoint and commit fails with `Conflict` until you
  roll back the transaction, as after a commit that failed.
- **Tables another handle changed.** A transaction, and a statement outside one,
  uses the tables as they are when it starts, in every member. So a name without
  a schema means the table in main as soon as another handle has created one
  there, even if the same name was a store's table before. (Plain SQLite with
  attached files can go on using the store's table.) A statement that was
  prepared before the change is prepared again when it next starts, and fails if
  its SQL no longer fits the tables.
  A single write that has to wait for another handle's commit uses the tables as
  that commit left them, and so does a transaction from `beginPreparable`. What
  the handle changes itself is different: after its own `create table main.v`, a
  statement that it prepared before still writes to the store's `v`, as in plain
  SQLite.
- **`PRAGMA` outside a transaction.** These read every member at one commit,
  like a query, so they never return what a writer that died left behind:
  `user_version`, `application_id`, `schema_version`, `page_count`,
  `freelist_count`, `table_info`, `table_xinfo`, `table_list`, `index_list`,
  `index_info`, `index_xinfo`, `foreign_key_list`, `foreign_key_check`,
  `integrity_check` and `quick_check`, with or without a schema name. Inside a
  transaction they read what the transaction reads. The `pragma_*`
  table-valued functions are part of a query and follow its rule. Every other
  `PRAGMA` runs as SQLite runs it: one that sets a value is a write; one that
  reads a connection setting (`cache_size`, `foreign_keys`) or a property that
  a commit does not change (`encoding`) has nothing to protect;
  `wal_checkpoint` cannot run in a transaction; and `data_version` only says
  that something changed, and may also change for a commit that is then rolled
  back.
- **An open `PRAGMA` keeps its view.** A listed `PRAGMA` whose rows are not all
  read holds every member as it was when the `PRAGMA` started, like a query
  left open after its transaction ended (see
  [Statements that overlap on one handle](#statements-that-overlap-on-one-handle)).
  The handle can still begin a transaction and write. But once another handle
  has committed to any member since, reads on this handle do not see that
  commit, and `begin`, `beginImmediate`, a savepoint, every write and
  `backupTo` fail with `Conflict`; nothing has started then, so there is
  nothing to roll back. Meanwhile no handle can empty a member's WAL, which
  grows with every commit. Read the rows to the end, or reset or close the
  `PRAGMA`, before you go on.
- **A `PRAGMA` whose `CHECK` constraint writes.** `integrity_check` and
  `quick_check` evaluate `CHECK` constraints. When one calls an application
  function that writes on the same handle, that write follows the rules for a
  write inside a query: if a statement left open keeps an older view and
  another handle has committed since, the `PRAGMA` fails with `Conflict`, and
  the function has written nothing. Earlier releases returned a generic SQLite
  error.
- **What an optimistic transaction reads.** A transaction started with
  `begin` sees every member of the set at one commit, but its commit checks only
  the members it used: another handle may have committed to the others
  meanwhile. (Before 2.0.0-alpha.4 every member counted.)
  A member counts as used, as a whole, once
  - a statement that names it starts in the transaction, whether it returns a
    row, fails, or is undone by a rollback to a savepoint. This includes a
    `PRAGMA`, `sqlite_schema`, a view, a trigger, a virtual table and a
    statement that a SQL function runs;
  - a Zova call reads or writes it, a blob handle is opened on it, or a backup
    copies it.

  If a statement or blob handle was still open at the `begin`, every member
  counts. The same holds if the transaction creates or changes a table, also a
  `TEMP` one. `create table if not exists` counts main even if the table exists.
  What was read before `begin`, or on another handle, does not count.
  If a write depends on it, read it again inside the transaction, or use
  `beginImmediate`.
- **Tables another handle changes meanwhile.** A name can be missing, or lead to another
  member, because of a table in a member that the transaction never used. So a
  `begin` transaction also fails with `Conflict` if another handle has created,
  changed or dropped a table, index, view or trigger in any member since the
  `begin`. (`TEMP` tables, `VACUUM` and a change that was rolled back do not
  count.) In return, a statement such as `create table`, outside a transaction,
  waits while a `begin` transaction on another handle is being *committed*, and
  fails with `Busy` if that takes longer than the busy timeout. The commit of a
  transaction that declared its members, or that was prepared, does the same if
  it changes a table. A transaction that is merely open delays neither. If such
  commits follow each other without a gap, the change goes first: a `begin`
  transaction that commits while it still waits fails with `Conflict`, as it
  would after the change. After a change that made such transactions fail, the
  next one leaves them 50 ms, at most half of its busy timeout, so a series of single
  changes beside constant writers takes longer; put the series in one
  `beginImmediate` transaction. A `begin` transaction that changes a table
  itself counts every member, and beside constant writers it rarely commits.
- **A `begin` transaction can wait indefinitely.** While other writers commit
  continuously to a member that it uses, for example a stream of Zova calls
  writing a store that it reads, each attempt fails with `Conflict` (the member
  changed after it began) or `Busy` (another writer holds the member), and
  running it again can fail the same way until that stream pauses. Writes
  that must make progress beside such a stream should use `beginImmediate`,
  which reserves every member and waits for them instead of failing (the
  wait can be long while the stream lasts), or run as Zova calls or SQL
  statements outside a transaction.
- **Choosing.** Use Zova calls outside a transaction for independent writes;
  they never conflict, except beside an open `PRAGMA` (above). Use
  `beginImmediate` for a transaction that must not fail with `Conflict` and
  may wait for every member instead. Use `begin` for short transactions, and
  run them again on `Conflict`, when no other writer commits continuously to
  the members they use.
- **The strategy never changes within a transaction.** A Zova call or a
  savepoint inside an optimistic transaction stays optimistic, and one inside
  an immediate transaction stays declared on every member.
- **Under contention,** an optimistic writer that finds the first member it
  writes reserved waits with randomized exponential backoff within its busy timeout: the
  pause starts at 20 µs, or longer after earlier conflicts on that member, and
  doubles up to 4 ms. The backoff does not help at commit when the members
  it read keep changing (see "A `begin` transaction can wait indefinitely"
  above).
- **Pools.** A pool on a CWAL set may have up to 64 writers; see
  [Pool: writers and readers](#pool-writers-and-readers). Its writers follow
  these same rules.

#### Running a transaction again

After a `Conflict`, roll back and run the whole transaction again, its reads
included: what it read may have changed. For example in Python:

```python
def move_points(db, source, target, points, attempts=10):
    for attempt in range(attempts):
        try:
            db.begin()
            db.exec(f"update accounts set points = points - {int(points)} where id = {int(source)}")
            db.exec(f"update accounts set points = points + {int(points)} where id = {int(target)}")
            db.commit()
            return
        except zova.ZovaError as error:
            try:
                db.rollback()
            except zova.ZovaError:
                pass  # begin failed, so no transaction was open
            if error.status_name not in ("ZOVA_CONFLICT", "ZOVA_BUSY") or attempt + 1 == attempts:
                raise
```

Limit the attempts, and use `beginImmediate` for a transaction that keeps losing.
C (`zova_database_in_transaction`) and Rust (`in_transaction`) can ask whether a
transaction that the caller started is open. After a `Conflict` ended one, the
answer stays yes until the rollback.
A `Conflict` from `begin` itself means that an older query is still open on the
handle; trying again does not help until that query is finished or closed.

#### What CWAL costs

Measured in December 2026 on one Linux computer (btrfs on an SSD), against the same
database without the protocol. The pre-releases still had that option; it worked
like 1.x's WAL mode. Take the numbers as proportions, not as promises:

| | CWAL | Without CWAL |
| --- | --- | --- |
| Small commit, one file | 4.8 ms | 4.9 ms |
| Commit of 1,000 writes, one file | 9.4 ms | 9.8 ms |
| Open, one file, no other handle open | 8 to 9 ms | about 3 to 5 ms |
| Open after a crash, one file | about twice as long | |
| Open after a crash, 30 stores | 224 ms | 48 ms |

- **Commits.** Each file that a transaction writes is synced to disk once, with and
  without the protocol. A write to a bound store syncs that store only; without
  the protocol it also synced the main file.
- **Opening** syncs a small shared file once when no other handle has the database
  open. Keep a handle open, or use a pool, instead of opening the database for
  each operation.
- **macOS.** Each of these syncs is an `F_FULLFSYNC`, which also empties the
  drive's own cache and is slower than an ordinary `fsync`.
- **Windows** has not been measured.

### Statements that overlap on one handle

One handle can step a statement while another has rows left: a write inside a
query's loop, a query between two rows of `INSERT … RETURNING`, or a statement
that a SQL function runs. Inside a transaction, all of them belong to that
transaction. Outside one, on any database:

- **`RETURNING`.** The rows of `INSERT`, `UPDATE` or `DELETE … RETURNING`, on a
  table of a member or a `TEMP` table, count only once the statement has ended
  without an error: its last step reported that there are no more rows, or its
  reset succeeded. Closing it early also saves it, or returns the error:
  `zova_statement_finalize` in C, `Close` in Go, `close` in Python and
  JavaScript, `finalize` in the browser package. The statement is freed either
  way. Zig's `deinit`, dropping a statement in Rust, closing the database, and
  leaving a browser `iterate()` loop early do not return that error, so step it
  to its end or reset it first there.
- **Writes that are open together are saved together,** when the last of them
  ends. If one of them, or another statement beside them, runs out of memory or
  disk space, has an I/O error or is interrupted, that can undo all of them, also
  those that have ended. Each that still has rows to return then fails at its
  next step, or when you close it: with `Conflict` on database files and with an
  SQL error in memory, or with `Interrupt` while the interrupt still holds. What
  you write after the failure is saved. On database files, the same holds for
  the open writes when an `INSERT OR ROLLBACK` or `RAISE(ROLLBACK)` beside them
  rolls everything back.
  A constraint can undo a write that has ended too. If an SQL function that a
  write calls finishes another open write, and the calling write then fails with
  a constraint error, both are undone, also the one that has reported success.
  This happens outside a transaction, and on database files only while no query
  is open.
- **Some schema changes fail beside an open statement,** inside and outside a
  transaction. `DROP TABLE`, `DROP INDEX` and `ALTER TABLE … DROP COLUMN` return
  `Locked` while any other statement on the handle has rows left. `CREATE INDEX`
  and `ALTER TABLE … ADD COLUMN` return it while a write with rows left
  (`RETURNING`) changes the same table. Nothing is changed or lost, and waiting
  does not help: step the other statement to its end or close it, then run the
  change again.
- **An SQL function that a write calls cannot write.** While an `INSERT`,
  `UPDATE`, `DELETE` or another write runs, a function of yours that it calls,
  also through a trigger, may read and calculate. On the same handle, every
  write, `BEGIN`, `COMMIT`, `ROLLBACK`, `SAVEPOINT` and `RELEASE` in it, and
  every Zova call that does one of these, fails with `Misuse` and changes
  nothing. This holds inside and outside a transaction, on database files and in
  memory. If the function hides the error, the write goes on. Write from a
  trigger instead, or after the statement has ended.
  - Triggers, foreign key actions, full-text and R*Tree tables, change tracking
    and Zova's own trigram functions still write.
  - A function that a query calls can still write. On database files, with no
    transaction open, it cannot start a savepoint: `SAVEPOINT` and the
    savepoint call fail with `Misuse`, also if the function releases the
    savepoint itself. The savepoint would be gone when the query ends. Use
    `withSavepoint` there, or begin the transaction before the query.
  - SQL that a function runs on the raw SQLite handle, past Zova, is not
    checked. Do not write there.

On a CWAL set, also:

- **After a commit over several files that failed on a disk error,** when it had
  already written one of the files completely, every query that was open on the
  handle ends with `Conflict` at its next step. Until those queries have ended or
  are closed, also after your `rollback()`, the handle would read rows of the
  failed commit in that file. So a new query of the file, a write and `begin`
  fail with `Conflict`, and `backupTo`, `compactTo` and `remintHistory` with
  `Busy`. Other handles are not affected. If no file was written completely, as
  on a full disk, the queries go on.
- **While a write has rows left,** it keeps its reservations, whatever else runs
  on the handle, so another handle that writes the same member gets `Busy`.
  Another SQL write on the handle becomes a part of it: SQLite saves both when
  the last of them ends, all of it or nothing, also when they write different
  members. The write fails with `Conflict` at its end if another handle changed
  something it read. One statement that writes several members itself, through a
  `TEMP` trigger, works here with `RETURNING`; without it, run it inside a
  transaction, or it fails with `Misuse`.
- **If another process dies while a write has rows left,** in the middle of its
  own commit, the write can fail at its end with `CommitSetBroken` or
  `Conflict`, even after it returned rows. Nothing of it is saved, and its
  notifications are dropped. Ignore the rows and run the statement again; the
  handle stays usable. If the process died before the first row, Zova runs the
  statement again itself.
- **A query while a write has rows left** reads each member when it reaches it,
  not all of them at one commit. It fails with `Conflict` if another handle has
  changed a member that was read before, or a table in any member since the
  write started. So does a write or `BEGIN IMMEDIATE` there, and the write's own
  end if another statement ran beside it.
- **`BEGIN` while a write has rows left** makes the write a part of the new
  transaction, as in SQLite. `BEGIN IMMEDIATE` waits up to the busy timeout for
  the other members; if it fails, the write goes on. Zova write calls and
  savepoints fail with `Busy` there.
- **A write to `TEMP` tables only** that reads the set, such as
  `create temp table … as select …`, reads every member at one commit, as a query
  does, and other handles can go on writing. With `RETURNING`, it keeps that view
  until it ends: a SQL write on the handle, or `BEGIN IMMEDIATE`, fails with
  `Conflict` if another handle has committed to a member it needs since the
  statement started. A SQL write that succeeds becomes a part of the statement,
  which then fails with `Conflict` at its end if another handle changed any
  member. Zova calls that write, and savepoints, fail with `Busy` there. To
  avoid all of this, read the rows to the end before you write.
- **A rollback while a write has rows left** undoes that write, but the statement
  stays open: also after a `Conflict` ended the transaction, and whether the
  write started before or after `BEGIN`. The handle keeps its reservations, a
  later write becomes a part of the open one, and it is saved when the last of
  them ends. That end fails with `Conflict` if another handle has committed to a
  member that the rolled-back transaction had read, or changed a table in any
  member. End or close the statement before you roll back, or right after, to
  avoid both.
- **A SQL write while a query has rows left** is saved when the write ends,
  with one commit for each write. The query goes on and still does
  not see other handles' commits. The query reads every member at one commit, so
  the write depends on all of them, also on those that the SQL does not name. It
  fails with `Conflict` if another handle has committed to any member since the
  query started. Reading on does not help then: end the query and start it again,
  or run the loop inside a transaction. The handle keeps the reservation
  of each member it wrote until its last open query ends, so a loop that has
  written a member can write it again. Until then, other handles that write that
  member get `Busy`, and so does `BEGIN IMMEDIATE`, each after the busy timeout.
  A write beside a query on another handle also fails, with `Busy` or `Conflict`,
  while this handle keeps any member. Do not leave a query open after a write.
- **When the reservation of such a write ends earlier.** A write that is refused
  when it is saved, with `Conflict` or by a deferred foreign key, ends the
  reservation of every member. One that a constraint or a trigger refuses while
  it runs does not. And a write reserves nothing beyond its own end if the query
  is left over from a transaction that has ended, or if it was opened beside
  another query that ended before the first write. In all these cases another
  handle can write in between, and the next write on this handle then fails with
  `Conflict` until its open queries have ended.
- **`COMMIT`, `ROLLBACK`, `BEGIN` and `SAVEPOINT` while a query has rows left.**
  After a SQL write, `COMMIT` and `ROLLBACK` without a `BEGIN` fail, as in SQLite:
  the write is already saved. `BEGIN` and `SAVEPOINT` start a transaction at the
  query's view; rolling it back undoes only what came after it. `BEGIN IMMEDIATE`
  fails there and reserves nothing.
- **A query left open after its transaction ended** keeps its older view of every
  member, for the whole handle: SQLite gives no newer one before the query ends.
  A later transaction would read that view too. So once another handle has
  committed to any member since, `begin`, `BEGIN`, `beginImmediate`, a savepoint,
  a write outside a transaction and `backupTo` fail with `Conflict`. Nothing has
  started then, so there is nothing to roll back: `COMMIT` and `ROLLBACK` say
  that no transaction is active. The handle's own commits do not count. Finish
  or close the open query first, then begin again: trying again while it is open
  fails the same way. A second query outside a transaction still runs, on the
  older view, and so does any other statement that writes nothing, but a
  transaction that starts beside it fails with `Conflict` as well. If the second
  query started before the other handle's commit, `begin` still works, and if
  the transaction writes, the write or its commit fails with `Conflict`. A query
  fails with `Conflict` if the open query has read only some of the members, as
  the others would be newer.
- **A SQL function that writes** inside a query's step, such as
  `select zova_trgm_put(…)`, saves what it wrote before the step returns its row,
  and an error of that commit is the step's. A query that calls it for each row
  commits once for each row; use a transaction around it to commit once.
- **Your own SQL functions can run twice.** Outside a transaction, Zova can
  start a statement again from its beginning before you see a row or a result,
  for example after another process died in its commit. What the first attempt
  wrote is undone, and its notifications are dropped, but not what a function of
  yours did outside the database, such as sending a message or counting calls.
  Do that after the statement has ended, or run the statement inside a
  transaction: there Zova repeats a statement only if it was refused before it
  called any function.

## Prepared transactions

Alpha in the 2.0 pre-releases (#410). A read-write handle on a CWAL set can
take part in a two-phase commit run by an external coordinator. The
coordinator names each transaction with a 128-bit id (`xid`). Zova is a
participant only: it prepares, then commits or aborts when told to, and it
reports what it recorded. It does not log decisions for the coordinator.

The names below are the Zig and JavaScript ones; the C ABI
(`zova_database_begin_preparable`, `_prepare_transaction`,
`_resolve_prepared`, `_prepared_outcome`, `_forget_prepared`,
`_prepared_list`), Rust, Python and Go wrap the same calls. In C, set
`zova_prepared_resolution.struct_size` before resolving: a call with a refused
size leaves the transaction in doubt.

1. `beginPreparable(scope)` starts a transaction that declares the members
   it reads and the members it writes (at least one): main, or a bound store
   by kind and name. A member it writes is read too. It waits up to the busy
   timeout for its members and never fails with `Conflict`. A call that
   reaches an undeclared member fails. So does SQL whose table name, without a
   schema, now means a table that another handle created in an undeclared
   member. `commit` and `rollback` end it as usual. A fresh build cannot start inside it (`InvalidArgument` in the C ABI
   and the bindings); the transaction stays open.
2. `prepareTransaction(xid)` ends that transaction, with one exception: while
   a query is open on the same handle it fails with `ObjectTransactionActive`
   and changes nothing. End the query and call it again: see
   [A query that is still open](#a-query-that-is-still-open). On
   success its changes are durable but invisible, and every member it
   declared, for reading or writing, is held until the transaction is
   resolved: see [Holds and Busy](#holds-and-busy). Without an open preparable
   transaction it fails with `Misuse`, and any other open transaction stays
   open.
   What it wrote to `TEMP` tables, which only this handle sees, is committed by
   a prepare that succeeds, whatever the decision is later. A prepare that fails
   undoes that too.
3. `resolvePrepared(xid, commit | abort)` records the decision and releases
   the holds. Any writer handle of the set can call it, in this process or
   another, including after a crash and reopen.
4. `preparedOutcome(xid)` reports `prepared` (in doubt), `committed`,
   `aborted` or `unknown`; a read-only handle may ask. `Busy` means that a
   prepare under this id is running or died unfinished, so there is no answer
   yet: ask again, from a writer handle.
   `preparedTransactions()` lists the outstanding ids, and `zova info` and
   `zova doctor` show each with its state. `forgetPrepared(xid)` deletes a
   recorded outcome once the coordinator no longer needs it.

Beginning a preparable transaction, resolving, forgetting and asking for an
outcome fail with `ObjectTransactionActive` inside an open transaction.

Prepared transactions are refused on in-memory databases (`Misuse`), on
read-only handles (`ReadOnly`) and on standbys (`ZOVA_REPLICATION_STANDBY`).
While one is outstanding, replication cannot be disabled (`Busy`). Enabling replication and re-minting its history keep every
prepare and its hold (`docs/replication-format.md`). The browser
package does not offer prepared transactions.

### A query that is still open

SQLite keeps a query's view of the database until the query ends, also across
the prepare. The handle would then read rows that are not decided yet and,
after a later commit, wrong ones. So `prepareTransaction` fails with
`ObjectTransactionActive` while a query is open on its handle, whatever the
query reads: main, a store, a `TEMP` table or no table at all. The transaction
stays open with its changes, its reservations and its notifications. End the
query, then prepare again with the same id, or roll back.

These count as an open query:

- a statement that has returned a row and has neither returned its last one nor
  been reset or closed, such as a `select` left in the middle of an iteration
  or an `insert ... returning` whose rows are not all read;
- an object reader (`objectReader`) that has not reached the end of its object,
  and a BLOB handle opened with SQLite's C API;
- the query that is running when an SQL function calls `prepareTransaction`. In
  a function that a write calls, the prepare fails with `Misuse`, as every
  transaction call does there. The transaction stays open in both cases.

A statement that is prepared but has not started, has finished or was reset
does not count, and neither does a query on another handle.

### When a prepare fails

Every other failed prepare rolls its transaction back, but ending the local
transaction does not mean that no durable prepare exists. The status says
which case applies:

- **Nothing was prepared, and the transaction is still open:**
  `ObjectTransactionActive`, for an open query. End the query and prepare
  again, or roll back and vote no. `isDefinitelyNotPrepared` returns true for
  it as well.
- **Nothing was prepared:** `InvalidArgument` (an all-zero id), `Misuse`,
  `ReadOnly`, `Busy`, `Conflict`, `ZOVA_PREPARED_ID_IN_USE` and
  `ZOVA_REPLICATION_STANDBY`. Vote no. Every binding offers this test
  (`isDefinitelyNotPrepared` and its equivalents).
- **Maybe prepared:** any other status, such as an I/O error or
  `ZOVA_COMMIT_SET_BROKEN`. The prepare may have become durable before the
  failure. Ask `preparedOutcome(xid)`, from a new handle if this one is
  broken. `prepared` means it is in doubt and held: resolve it as the
  coordinator decides. `unknown` means it never became durable. `Busy` is
  neither: a prepare under this id is still running, or its process died and
  this handle could not finish the recovery that decides whether it became
  durable. A writer handle does that recovery, waiting up to its busy timeout;
  a read-only handle never does. Ask again, and count `Busy` as neither vote.

Two more refusals leave the transaction open. One is the `Misuse` for a prepare
in an SQL function that a write calls. The other is in Python and JavaScript,
which refuse an id that is not 16 bytes before the native call. Nothing was prepared; roll the
transaction back. In Python it is a `ValueError`, for which
`is_definitely_not_prepared` returns False.

A status speaks only about the call that returned it. Repeating an uncertain
prepare returns `Misuse`, since no transaction is open any more, although the
first call may have prepared the id: ask for its outcome instead.

### Coordinator contract

- One coordinator decides each id. It must make its decision durable in its
  own log before it resolves any participant, and it must send every
  participant the same decision.
- Resolution can be retried: a repeat returns the recorded outcome with
  `recorded` false. If the other decision was recorded first, the call
  changes nothing and returns that recorded outcome. A coordinator that sees
  an outcome other than the one it sent has violated this contract.
- `prepared` means in doubt: the participant holds the transaction and has
  recorded no outcome yet. Only the coordinator's log settles it. A
  participant never decides an in-doubt transaction on its own, on a
  timeout or on reopen. A recovering coordinator resolves every id that
  `preparedTransactions()` lists; one it has no record of is presumed
  aborted. A listed id can belong to a prepare that is still running;
  `preparedOutcome` then reports `Busy`. It can also be one that is already
  decided, if the process that resolved it died before it removed the prepare
  file: resolving it again returns the recorded outcome.
- `unknown` means the id is neither held nor recorded. It was never
  prepared, its prepare failed before it was durable, or its outcome was
  forgotten. Resolving an `unknown` id records nothing and returns
  `unknown`.
- A duplicate id at prepare (one that is held or recorded) is refused with
  `ZOVA_PREPARED_ID_IN_USE` and rolls the transaction back.
- Recorded outcomes belong to the database, not to its stores. Unbinding a
  store keeps the outcomes of the transactions that wrote it, in the same
  commit as the unbind: they can still be asked for, repeated and forgotten,
  and their ids stay used. Binding a store removes the outcomes that another
  database left in it: they say nothing about a transaction of this one that
  has the same id. This has three limits:
  - A store that 2.0.0-alpha.3 or an earlier release unbound took its outcomes
    along: their ids read `unknown`. A store that such a release bound can still
    hold another database's outcomes. They never decide a transaction that is
    prepared here, but an id that was never prepared here can read as decided.
  - The outcomes in the file of a lost store are lost with it.
  - While a process of such a release has the database open too, its binds and
    unbinds follow the old rules.
- A commit resolution first checks that every member it writes is still the
  store, at the same base, that was prepared. If one is not, the call fails
  with `ZOVA_PREPARED_MEMBER_CHANGED`, nothing is applied, and the
  transaction stays prepared and held. That is an invariant violation to
  investigate, not an ordinary retryable conflict and not an abort. Once
  the original store is back, a retry resolves the transaction. An abort
  still resolves it, with one exception: an abort is recorded in the first
  member the transaction writes (main, else the store in the lowest slot), and
  fails with this status too if another store, or another incarnation of it,
  is there now.
- A resolution that finds the transaction's prepare file damaged or removed,
  with no recorded outcome, fails with `ZOVA_COMMIT_SET_NEEDS_REPAIR`; the
  message names the file, as does that of an open that finds it damaged. The
  transaction stays prepared and held until the file is restored, and the call
  never answers `unknown` for it.
- A resolution that meets a prepare of its id still running, or one that ended
  during the call, fails with `ZOVA_BUSY`. So does one that waits for a member
  another transaction holds past the busy timeout. The call recorded nothing,
  and never reports success with the outcome `prepared`. Repeat it.
- After any other failure, such as `ZOVA_CANT_OPEN`, `ZOVA_SQLITE_ERROR` or
  `ZOVA_COMMIT_SET_BROKEN`, the decision may already be recorded: the prepare
  file is removed after that, which can fail too. `ZOVA_CANT_OPEN` does not
  prove that the transaction is still prepared. Repeat the same decision, or
  ask `preparedOutcome(xid)`, from a new handle if this one is broken.
- After any failure of a resolution, and also when the process that ran it
  died, repeat it. Asking for the outcome tells what was recorded, but only a
  repeat also releases what the first call may have left held.

### With replication

A replication-enabled set prepares and resolves like any other. Replication can
also be enabled while prepared transactions are outstanding: they stay prepared
and held, and resolve in the new history. The enable fails with
`ZOVA_PREPARED_MEMBER_CHANGED`, and changes nothing, if a member of one is no
longer what it prepared.

A successful prepare is durable on this node only. To survive a failover, the
vote and later its resolution must also be on every standby that may be
promoted. Both calls therefore return a **token state**, with a commit token
when there is one (docs/replication.md, "Commit tokens and waiting"):

| State | Value | Meaning |
|---|---|---|
| `not_replicated` | 0 | The set has no source history, so there is nothing to wait for and no standby to promote |
| `available` | 1 | Every standby whose received position reaches the token has the operation |
| `unavailable` | 2 | The set replicates, but no token can be shown to cover the operation |

- **The call's own result never depends on the token.** A durable prepare or
  resolution succeeds in all three states, also on an invalidated history.
- **`available` is not an acknowledgement.** The token's envelope may not exist
  yet. The token alone does not mean durable in the history, received by a
  standby, or safe for failover. Wait for standbys to receive it.
- **`unavailable` proves nothing.** It is not a failure, not an abort, and not
  evidence of replication. `commitToken()` returns the reason, or a token that
  covers every prepare and resolution finished before that call.
- **A repeated resolution** returns the recorded outcome and a token that
  covers that outcome, whichever decision the repeat asked for. It can name an
  earlier envelope than the first call's token, or one of a newer history; it
  covers the resolution just as well. An `unknown` outcome has no token, since
  nothing was resolved. Between a bind and the cut that starts the new store's
  stream, a repeated resolution returns `unavailable`; `commitToken()` covers
  it.
- **A wait that times out is no answer.** After a crash or an invalidation the
  token's envelope may never come. Ask for a new token and wait for that.

Conditions on the coordinator:

1. **C1.** Treat a successful prepare as durable on this node only.
2. **C2.** Count the vote for failover only once every standby that may be
   promoted has *received* the prepare's token. If the prepare's reply was
   lost and `preparedOutcome(xid)` says `prepared`, use `commitToken()`.
3. **C3.** Promote only a standby whose received position covers the token of
   every outstanding yes vote. Zova cannot detect a violation.
4. **C4.** Fence the old primary outside Zova, and accept acknowledgements only
   from the current lineage.
5. **C5.** Make the decision durable before sending it. Forget it, and call
   `forgetPrepared`, only once the primary has acknowledged the resolution
   *and* every standby that may be promoted has received its token. On an
   invalidated history there is no such token: keep the decision until the
   history is re-minted, the standbys are bootstrapped from the new history,
   and each has received a commit token of it.
6. **C6.** `ZOVA_PREPARED_MEMBER_CHANGED` is corruption to investigate, never
   an abort.

An abort can race the prepare of the same id. While that prepare runs, the
abort fails with `ZOVA_BUSY` and changes nothing: repeat it. An abort that
arrives before the prepare has started returns `unknown` and does not stop it.
In both cases answer a late yes vote with another abort.

An id is never reused on any node of the lineage. A decided commit stays
authoritative even when no standby can be promoted: the participant is
unavailable, not aborted. Re-minting a history keeps every outstanding
prepared transaction and its vote; one whose members no longer match fails the
re-mint with `PreparedMemberChanged` before anything changes.

### No reuse after forget

An id must never be reused, including after `forgetPrepared`. Once an
outcome is forgotten, the id reads as `unknown`, so a late or repeated
resolution for its old transaction can no longer be told apart from one for
a new transaction under the same id. Forget an id only after every
participant has acknowledged its outcome and the coordinator will never ask
about it again. `forgetPrepared` fails with `Busy` while the id is held: an
unresolved prepared transaction is never discarded.

### Holds and Busy

While a transaction is prepared, every member it declared is held, also one
that it declared as a write and did not write. Declare a member only when the
transaction needs it: declaring main as a read, for example, stops every write
to main until the transaction is resolved.

| Beside a prepared transaction | A member it wrote | A member it declared but did not write |
|---|---|---|
| Reads | go on, and see the last committed state | go on |
| Writes | `Busy` | `Busy` |
| Beginning another transaction that declares the member as a write | `Busy` | `Busy` |
| Preparing another transaction that declared the member as a read | `Busy` | goes on |

- A prepared-member write refusal returns ZOVA_BUSY immediately, regardless of the configured busy timeout.
- The transaction remains open and may continue operating on other members, subject to normal isolation checks.
- Retrying the refused write inside the same OCC transaction is not a valid retry strategy: it returns Busy while the hold exists and Conflict after resolution.
- To perform that write, the caller must restart the transaction after resolution.
- A prepare-time read-hold refusal is different: it rolls back the transaction and constitutes an immediate no vote.

A process can die after it recorded a transaction's outcome and before it
released the holds. A read-write open releases them, and so does a write that
one of them refuses on a handle that was already open: the handle reads the
recorded outcome, releases the hold and goes on with the write. That covers
statements, `begin`, `beginImmediate`, Zova's own calls such as `putObject`,
`beginPreparable`, also for a member it only reads, bind, unbind, split,
`vacuum`, disabling replication, and `forgetPrepared`. The holds of a
transaction with no recorded outcome stay, and refuse the write at once as
before. Only if a process also died inside a commit on the same files, the
write settles that commit first, and may wait for another writer of those
files up to the busy timeout. Two cases still return `Busy`:

- In a transaction that began before the outcome was recorded, the write
  stays `Busy`. So it can in one that began later, if the process died in the
  middle of recording the outcome. Roll the transaction back: the next one can
  write. A write made while a query of the same handle is open belongs to the
  transaction of that query: close the query first.
- A write made while another statement of the same handle is still writing
  (one with `RETURNING` that has rows left, or a function that writes inside
  such a statement) stays `Busy`. Repeat it once that statement has ended.

Reads of a held member see its last committed state, on every handle, also on
the one that prepared.

Any handle can back up or compact the set at any time, without the undecided
transaction: `backupTo` and `compactTo` reserve nothing, so neither a prepared
transaction nor another handle's write stops them.

A membership change
cannot remove a member a prepared transaction reads or writes, nor detach a
store it writes (`Busy`), until the transaction is resolved.

A bind that a crash interrupted is undone by the next read-write open, which
writes main for it. While a prepared transaction holds main, the open succeeds
and leaves the store of that bind out, so that the transaction can be resolved.
The first open after that undoes the bind. Until then every bind, unbind and
split fails with `Busy`, and so do an enable and a disable of replication; the
error detail names the store and the transaction.

### What a prepare leaves in the `-wal` file

A prepare leaves the pages that it wrote in each member's `-wal` file, up to
the size at which Zova empties that file by itself (32 MiB with 4096-byte
pages). It cuts off a larger number of pages, which takes longer.
They are no commit: no query, checkpoint or recovery reads them, and later
commits write over them. Two things follow:

- The file can be larger than its commits need. A `truncate` checkpoint, or
  closing the last handle, makes it small again.
- After an abort, the pages of the aborted transaction stay readable in the raw
  file until later commits write over them, as do those of a large transaction
  that rolled back.

### Notifications and change tracking

A prepared transaction delivers no process-local notifications: they are
discarded at the prepare, and its later commit, from whichever handle
resolves it, delivers none either. Its durable effects apply with its
commit, change tracking included: tracked tables record its changes as part
of that commit, as for any other.

### Copies of a set with prepared transactions (fail closed)

A prepared transaction belongs to the installation of main it was prepared
on. A file-level copy, a restore or a move to another file system gives main
a new identity, but a rename on the same file system does not. A read-write
open of a set whose outstanding prepared transactions belong to another
installation is refused with `ZOVA_COMMIT_SET_NEEDS_REPAIR`. The detail names
the ids, and nothing is read, changed or discarded. Two copies therefore
never act as the same participant. A read-only open succeeds, and
`zova info` and `zova doctor` list the outstanding ids as belonging to
another installation. Salvage reports them and carries none into its output.
Only the original installation can resolve them. A copy taken while no
transaction is prepared opens as an ordinary set of its own. A copy of a
closed set must include the `<main>-prep/` directory.

### Lost participants

An unavailable participant never permits reversing a durable decision. A
decided commit stays authoritative, and the participant is reported as
unavailable or unresolved until it can be resolved. Recovery from unmanaged
copies with outstanding prepares is outside 2.0.

## Notifications and change detection

Notifications are in memory and never leave the process.

- **Handles of one pool share notifications.** A notification published on
  any handle of a pool reaches every subscription on every handle of that
  pool, and every subscription made on the pool itself, after the publishing
  transaction commits. A rolled-back transaction delivers nothing. Sequence
  numbers are unique across the pool. A pool subscription keeps no handle
  checked out and can be used from any thread.
- **A single write holds its notifications until it is saved.** Outside a
  transaction, what `zova_notify(...)` publishes inside a statement that writes,
  also in its triggers, is delivered once when the statement succeeds and
  dropped when it fails, also with `INSERT OR FAIL`, which keeps the rows before
  the failing one. A write with rows left (`RETURNING`) delivers when it ends or
  is closed; if a `BEGIN` or another open write takes it over, with that one. A
  query such as `select zova_notify(...)` delivers at once. Dropped
  notifications leave gaps in the sequence numbers. (Before 2.0.0-alpha.4 a
  single write delivered at once, even if it then failed.) Inside a
  transaction, a statement that fails while the transaction goes on does not
  take back what it published: only a rollback does, also one to a savepoint.
- **After a lost transaction, notifications are refused.** Once a transaction
  has failed with `Conflict`, or a failed call or statement took it along,
  `notify` fails with `Conflict` until the rollback. Its message is not
  delivered, then or later. The next step of an open query that calls
  `zova_notify(...)` fails with `Conflict` too, also if the query began before
  the transaction, so such a query cannot be read to its end. Other open
  queries can. An in-memory database has no such state: once SQLite has rolled
  the transaction back, a notification is delivered at once.
- **Begin the transaction with a Zova call.** In a transaction that SQL text
  began (`exec("begin")`, or a `SAVEPOINT` outside a transaction), `notify` and
  `zova_notify(...)` fail with `InvalidArgument`, as no scope holds the message
  until the commit. Inside a savepoint made by a Zova call they work there too.
  (Before 2.0.0-alpha.4, `notify` delivered at once, even if the transaction was
  then rolled back.)
- **Standalone handles do not.** A notification published on a handle opened
  on its own reaches only that handle's subscriptions, even when another
  handle in the same process has the same file open.
- **Queue limits stay per subscription.** Each subscription queues at most
  1024 notifications; when it is full the oldest one is dropped and the next
  received notification counts it in its dropped-before field. A payload is
  at most 64 KiB.
- **Change detection works across handles and processes.** `has_changed`
  reports whether any member of the set (the main database and each bound
  store) committed since the previous call on the same handle, whether the
  commit came through this handle, another handle or another process. The
  first call on a handle reports a change. Inside an open transaction,
  commits by others show up after it ends. Call it to decide whether to
  re-read, instead of re-reading on a timer. The state belongs to the handle,
  so callers that share a pool reader also share its answer. On a CWAL set it
  follows the stores that other handles bind, split or unbind.

| Surface | Subscribe on a pool | Detect a change |
| --- | --- | --- |
| Zig | `Pool.listen(channel)` | `Database.hasChanged()` |
| C ABI | `zova_pool_listen` | `zova_database_has_changed` |
| Rust | `Pool::listen(channel)` | `Database::has_changed()`, `SharedDatabase::has_changed()` |
| Go | `Pool.Listen(channel)` | `DB.HasChanged()` |
| Python | `Pool.listen(channel)` | `Database.has_changed()` |
| JavaScript | `AsyncPool.listen(channel)` | `Database.hasChanged()` |

Close every pool subscription before closing the pool. In C and Zig the pool
refuses to close while one is open (`zova_pool_close` returns `ZOVA_MISUSE`);
in Rust, Python and JavaScript an open subscription keeps the native pool
open until it is closed. The browser package offers neither call: its
database is written only through its own worker connection.

## Other per-handle state

- **Prepared statements.** Each handle prepares and caches its own statements.
  Nothing is shared between handles, so the first call of each kind on a new
  handle pays the preparation cost.
- **Transactions and savepoints** belong to one handle.
- **Registered SQL functions and extensions** are registered per handle. Open
  every handle with the same extensions.

## Operating notes for WAL

- **Extra files.** A WAL-mode file `app.zova` has `app.zova-wal` and
  `app.zova-shm` beside it while handles are open. Copy a live database with
  `zova backup` or the backup API, not by copying files. The last
  handle to close copies the `-wal` file into the database file and deletes it,
  if it is a read-write one. Close read-only handles first; a pool does so.
  A read-only handle does not: if it closes last while `app.zova-wal` still has
  commits, for example after a crash, the file stays until a read-write handle
  has opened and closed the database. This also holds for `zova check`, `info`,
  `stats` and `doctor`. `zova salvage` changes no file of a database that no
  other program has open, unless it is a replication standby: it works on
  copies of the files beside the database files. Never delete a `-wal` file
  that stayed, and never copy `app.zova` without it: its commits would be
  missing.
- **Read-only handles need the directory to be writable,** or the `-wal` and
  `-shm` files to exist already, because every handle uses the shared `-shm`
  file. On a CWAL set a reader also writes its coordination files, so in a
  read-only directory every `-cwal-*` file and the `-wal` file must already
  exist and be writable.
- **Read-only directories and media open read-only.** Zova checks where each
  file lives at create, open, bind, store creation and the migration
  destination:

  | Location | Create, bind, store creation, migrate | Open |
  | --- | --- | --- |
  | Network filesystem (NFS, SMB/CIFS, AFS, Ceph, Lustre; macOS nfs, smbfs, afpfs, webdav) | `ZOVA_UNSUPPORTED_FILESYSTEM`, naming the directory and filesystem | `ZOVA_UNSUPPORTED_FILESYSTEM`, read-only opens too |
  | Read-only filesystem (a read-only mount, a CD, a snapshot) | `ZOVA_READ_ONLY` | A read-only handle that opens every file immutable and creates no `-wal` or `-shm` file. A non-empty `-wal` cannot be recovered there: `ZOVA_READ_ONLY`; open it once on writable media. |
  | Directory, or main file, the process cannot write | `ZOVA_READ_ONLY` | A read-only handle through the normal reader path when the files it needs exist; otherwise `ZOVA_READ_ONLY` naming the missing file. |

  A read-write open in these places succeeds as a read-only handle;
  `isReadOnly` (`zova_database_is_read_only`) reports it, and writes return
  `ZOVA_READ_ONLY`. FUSE and 9P mounts are not detected. On Windows any
  network share counts as a network filesystem. A set with one bound store on
  a network filesystem does not open either: move the store's file to a local
  one, then call `relocateStores` (`zova_database_relocate_stores`).
- **A store file that was read-only for a while can leave a read-only `-shm`
  behind.** A set whose main file is writable opens read-write even if a bound
  store's file is not; writes to that store return `ZOVA_READ_ONLY`. On Linux
  and macOS SQLite gives the `-wal` and `-shm` files it creates the database
  file's permissions, and they keep them when the store file is made writable
  again. The next open of a CWAL set then fails with `ZOVA_CANT_OPEN`, and the
  message names the file that must be writable. No data is lost: make the named
  file writable (`chmod u+w vectors.zova-shm`) and open the set again. Zova
  never changes the permissions of a file that exists, and don't delete the
  `-wal` file, which
  can hold commits. If only a `-wal` file is read-only, the set opens, but
  writes to that file's database return `ZOVA_READ_ONLY`, and an open that has
  to undo an unfinished commit in it fails with `ZOVA_COMMIT_SET_NEEDS_REPAIR`,
  naming the file. On Windows a read-only store file has no such effect on the
  files SQLite creates, but the same errors follow if the `-shm` or `-wal` file
  itself is marked read-only.
<<<<<<< HEAD
- **Name length.** Zova makes files beside a database whose names are up to 11
  bytes longer, and Linux and macOS take names of at most 255 bytes, on some
  file systems fewer. So a database or store file's name can have at most 244
  bytes there. Create, migrate, a split and a new standby fail with
  `ZOVA_CANT_OPEN` for a longer one, before anything is written, and the message
  says so. A backup or compact copy does not check it; the copy opens once its
  name is short enough. A migration from Zova 1.x needs a longer path while it
  runs, so it can fail with the same error for a shorter name; it leaves nothing
  behind then either. Windows limits the whole path instead (see "CWAL on
  Windows").
=======
- **Root can open another user's database.** On Linux and macOS, the files and
  folders that Zova then makes beside it (`-cwal-*`, `-node`, `-prep/`,
  `-repl/`, and those in `-standby/` and `-stores/`) get the owner, the group
  and the permissions of the database file, so that user can still open it. The
  owner may always read and write them. Files that exist keep their owner, also
  those that root made with Zova 1.6 or a 2.0 alpha: if the database's user gets
  `ZOVA_CANT_OPEN` after root opened it, give that user every file and folder
  beside the database, with what is in them, by `chown`. Nothing is lost. A new
  database that root makes, such as a backup, belongs to root.
>>>>>>> origin/work/side-file-owner-947
- **Same host only.** SQLite's WAL mode requires all handles to be on the same
  machine. It does not work across a network filesystem, so Zova refuses one.
- **Zova empties a WAL at 32 MiB.** When a write begins and finds 8,192 pages
  in a member's `-wal` file, it first copies them into the database file and
  empties the `-wal` file. With pages larger than 4 KiB it does so after fewer
  pages, also at 32 MiB. Every page is written once to the WAL and once more by
  this copy, so pages that change often are copied less often the larger the WAL
  may get. The write that makes the copy takes longer, and other writes of the
  same file wait for it. Each file of a set has its own `-wal` file, so allow
  32 MiB of disk space for every file that is written. Up to 2.0.0-alpha.5 the
  copy was made at 1,000 pages and the file emptied at 4,000. To copy at a
  moment of your choice, call a `truncate` checkpoint.
- **A large WAL costs readers a little, and more when it is not in memory.** A
  reader takes the newest version of a page from the `-wal` file. Measured on
  one computer (btrfs, 336,000 rows, a database of 58 MB), a WAL of almost
  32 MiB against one of 4 MiB: with the files in the system's file cache, reads
  took 1 to 2% longer. With neither file in the cache, in a database that had
  been changed for a while, reading single rows took 34% longer and a scan of
  the table 9%; in a newly written database 82% and 132%. That is just before
  the WAL is emptied; a smaller WAL costs less. The first open after a crash
  reads the whole WAL and took 0.23 s instead of 0.08 s.
- **Long read transactions make the WAL file grow.** SQLite moves WAL content
  back into the database file in checkpoints, and a checkpoint cannot pass a
  point that an open read transaction still needs. Keep reader transactions
  short. The checkpoint call reports, per member, the frames in the WAL and
  the frames copied back, so a WAL that keeps growing is visible; a
  `truncate` checkpoint with no readers active resets the `-wal` file to zero
  bytes. The writer that empties a WAL of 32 MiB waits for the reads that are
  open: 10 ms at first, and up to 250 ms twice for each file after tries that
  failed. Beside such reads a WAL can grow a few MiB beyond the 32. If reads
  follow each other without a gap and each lasts longer than 250 ms, the WAL can
  still keep growing. `zova salvage` of a database that another program has open
  is one such read from its start to its end:
  while it copied a database of 200 MiB, another program committed 92 MiB, and
  the WAL grew to 92 MiB.

## Checkpoint calls

| Surface | Checkpoint every member |
| --- | --- |
| Zig | `Database.checkpoint` |
| C | `zova_database_checkpoint` |
| Rust | `checkpoint` |
| Python | `checkpoint` |
| Go | `Checkpoint` |
| JavaScript | `checkpoint` |

- Members are reported in a fixed order: the main database, then each attached
  object, vector and graph store.
- Checkpoint modes are `passive` (the default), `full`, `restart` and
  `truncate`. Members not in WAL mode report zero frames. A member whose
  checkpoint another handle kept from finishing reports `busy` instead of
  failing the call. A checkpoint fails inside a transaction, and while a query
  on the same handle is running (`ObjectTransactionActive`).
- The browser package keeps every writable database in `delete` mode and does
  not offer these calls.

## Not provided

- A growable pool, or a pool that runs work on its own threads.
- Notifications between standalone handles or between processes. Use
  `has_changed` to see commits from them.
- Background threads inside Zova.
