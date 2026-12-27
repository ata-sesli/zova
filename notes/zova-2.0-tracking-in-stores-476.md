# Change tracking and online index builds on tables in bound stores (#476)

Status: design only, 2026-12-27, on main ebcd5d8c. No code was changed. The
last section lists what needs the user's approval.

## In short

- **What it adds.** Change tracking and online index builds work today on
  tables of the main file only. A table that an application created inside a
  bound store's file (`create table vector_store_images.photo(...)`) is
  refused with `InvalidArgument`. With this change both work there too.
- **Design.** Everything about a store's table lives in that store's file:
  the change log, its consumers, the triggers and the state of an index
  build. Main holds nothing about it.
- **Stored format.** No table gets a new shape and the format number stays 16.
  But store files would contain private tables that today only main contains.
  That widens what format 16 allows, so it needs a yes.
- **C ABI.** No new function, struct or status. The existing calls start to
  work on a store view, where they return `ZOVA_MISUSE` today.
- **Who needs it.** Only applications that put their own tables into store
  files with SQL. [Named stores](../docs/named-stores.md) says today that SQL
  tables always stay in the main file. Zova's own tables (objects, vectors,
  graphs) can't be tracked, in main or in a store, and this does not change
  that.

## Why the log can't stay in main

SQLite accepts a permanent trigger only in the file of its table, and the
trigger can write only to that file. The probe below shows the refusal.
Zova's own code could still write the log to main when the transaction
commits, but then:

- every write to the store's table would also write main. Under CWAL, writers
  of different stores would conflict on main, which is what separate files
  avoid;
- an unbound store would leave its history behind in main, and a store that is
  bound again would come back with changes missing from its log.

So each file keeps its own log.

## What is stored, and where

For a tracked table in a store, the store's file gets the same objects that
main has today, with the same definitions:

| Object | Purpose |
| --- | --- |
| `_zova_ct_state`, `_zova_ct_consumers` | the file's tracked tables and their consumers |
| `_zova_ct_log_<id>`, `_zova_ct_rev_<id>`, `_zova_ct_acc_<id>` | one table's log |
| triggers `_zova_ct_<id>_*` | capture and accounting |
| `_zova_index_builds` | the file's unfinished index builds |

They are created by the first call that needs them. A store without tracking
stays byte for byte as it is today.

### Tracking ids must be unique across files

The triggers call SQL functions with the table's tracking id. The functions
belong to the connection, which sees all files at once, and they are not told
which file the trigger is in. Main numbers its tables 1, 2, 3, so a store that
did the same would clash with main.

- **Main keeps its ids.** Nothing changes in existing databases.
- **A store's table gets a random 63-bit id** above 2^32, written explicitly.
  The column is the same integer key.
- The name of the schema in the trigger's text stays the word `main`, as
  today, and is ignored for stores. It can't be the store's schema name,
  because that changes when the store is bound under another name.

Two files can then have the same id only if one is a copy of the other. A bind
already refuses a store whose store id is bound. A check of the tracking ids is
added beside it, with the same error, for copies that got a new store id.

### Finding the file of an unknown id

A handle learns about newly tracked tables at its first write to one: the
function misses its id and reads the list of tracked tables. That list may be
in any file, but a CWAL transaction may read only the files that it declared.
The handle therefore looks only in files on which the running transaction can
write (`sqlite3_txn_state`). The file being written is always one of them.

This was tried with SQLite 3.53.4 and a function called from a trigger's
`WHEN` clause in an attached file:

| Case | main | `a` (written) | `b` |
| --- | --- | --- | --- |
| Insert into `a` alone | none | write | none |
| Same transaction read main and wrote `b` | read | write | write |

The same trigger still fired after the file was attached under another name.
A trigger in `a` that writes `main.log` was refused by SQLite.

### Checks at open

The two checks that main gets (`change_tracking.validateSchema`,
`online_index.validateSchema`) run for each store as well, at open and at bind.
A store that fails them is refused as an invalid bound store. That is a few
small queries on the schema of each store.

### Older versions

- **alpha.1 to alpha.3** do not look for these tables in stores. They open such
  a set and read it. A write to a tracked table in a store fails, because the
  id is not in main's list: the write is refused, not missed. This follows from
  the code and needs a test with the released alpha.3 binary.
- **1.6 and older** refuse format 16 anyway.
- **Migration** needs no new step: formats 9 to 15 have no tracking.
- The retained format-16 fixtures stay as they are. One new fixture is added: a
  set with a tracked table and an unfinished build in a store.

## What a caller will notice

**Calls go through a store view**, the way that vectors in a named store are
reached today:

```zig
const images = try db.storeView(.vector, "images");
try images.trackTable("photo", .{ .keys = 100_000, .bytes = 64 << 20 });
```

```c
zova_database_store_view(db, ZOVA_PROGRESS_MEMBER_VECTOR_STORE, "images", &images);
zova_database_tracking_budgets_request request = { .db = images, .table = "photo", ... };
zova_database_track_table(&request);
```

- All tracking and index-build calls work on a view. Python, JavaScript, Go
  and Rust get them on their store objects. `zova tracking` and `zova index`
  get `--store vector:images`, the form that salvage prints.
- A name without a schema means the view's file. `create index` may also name
  the view's schema; any other schema is `InvalidArgument`.
- A call on the database itself still means main only. A table that is found
  only in a store is still refused there, and the message then names the view
  to use.
- A list of builds or tracked tables covers one file. The same index name can
  be building in main and in a store.
- Budgets, consumers, cursors, pages, errors and limits are the same as in main.
- A cursor from one file is refused in another: the ids differ.
- `VACUUM` has a rule for tracked tables without a key or an index. The rule
  must look at the file being vacuumed, not only at main.

## Behavior with the other features

**Transactions.** A tracked write to a store's table writes only that store. A
batch of an index build is a transaction on that store alone, so it blocks
writers of that store and no others. A transaction over several files logs in
each file at the same commit, and CWAL makes them visible together. There is no
common revision number: revisions of tables in different files can't be
compared, as those of two tables in main can't today.

**Prepared transactions.** A prepared transaction that holds the store makes a
batch, an acknowledgement or a maintenance call `Busy` at once. One that holds
only other files does not.

**Replication.** Pages are replicated for every file, so a standby gets the
log, consumers and build state of its stores without new code. Tracking calls
on a standby stay refused, and the status of index builds is readable. After a
promotion, tracking and builds go on in the stores as they do in main.

**Bind.** A store brings its history and its unfinished builds with it. The
handle that binds, and every other handle, loads them when it takes up the new
store. A build is continued with `resumeIndexBuild` on the new view.

**Split.** Moves only Zova's own objects, vectors or graphs. Application tables
stay in main, and so does their tracking.

**Unbind.** The history and the builds leave with the file. Calls on the old
view fail with `BoundStoreNotFound`, and so does the next step of a running
build. Its partial index stays valid, and the build can be resumed after a new
bind. The handle must finalize the tracker's statements on that store first:
SQLite can't detach a file that still has open statements.

**Relocating** changes only the path. **Dropping a lost store** loses its
history with the file, and nothing in main points to it.

**Copies.** A copy into store files takes the objects along. A copy into one
file is already refused when a store holds application tables.

**Salvage** leaves tracking out, as for main. Its report must also look at the
stores, and it must not present a store's unfinished index as finished
(`finishedIndexes` in `src/cli/salvage.zig` returns early for stores today).
That file is being changed for #466, so this part must be agreed with that
work.

**Browser.** No change: it has neither bound stores nor tracking.

## Crash cases

| Killed or without power | Expected state after the next open |
| --- | --- |
| while tracking starts in a store | not tracked at all, or tracked completely |
| in a write to a tracked store table | row and log entry both there, or neither |
| in a transaction over main and two stores | all files at the commit, or none |
| between two batches of a build | valid partial index; the build resumes |
| in the last batch, or during a cancel | the build finishes or cancels on resume |
| during bind of a store that has a history | bound with its history, or not bound and unchanged |
| during unbind while a build is unfinished | bound or unbound; the build resumes where the file is |
| during replication to a standby, then promotion | history and build at the promoted position |

All of these are commits on one file, or bind and unbind steps that exist
today. No new kind of commit is added.

## Tests

- The present tracking, prepared-transaction and index-build tests run a second
  time with the table in a named store.
- Ids: main and two stores with tracked tables of the same name; a bind of a
  copy with the same tracking ids; a store bound again under another name.
- Two handles and two processes: a table tracked by the other one, with
  transactions declared on the store only.
- Two writers on two stores with tracked tables run side by side without a
  conflict. This proves that main is not written.
- Unbind and rebind with a paused build, in the same and in another process.
- The crash table above, by kill and by simulated power loss.
- Replication: a standby's build status, promotion, and a bind and an unbind
  in the stream.
- The released alpha.3 binary reads such a set and refuses the tracked write.
- Every rule of the open check, with damaged stores.
- Every binding and the CLI. A test in each that main's behavior is unchanged.
- Cost: the lock-hold benchmark of the online index build once on a store's
  table against main, on a quiet PC. The limits stay as they are.

## Size of the change

About 130 places name `main` in SQL: 77 in `change_tracking.zig`, 33 in
`online_index.zig`, 18 in `change_tracking_acc.zig` and 3 in the CLI. Each
tracked table's in-memory entry gets the file it belongs to. The parts with
real risk are the loading and unloading of a store's tables at bind and unbind,
and the search for an unknown id inside a declared transaction. The change can
be split into two PRs, tracking first and index builds second. Both would have
to ship in the same release, with the documentation.

## Alternatives

- **One log in main, written at commit.** Rejected above.
- **Leave it refused.** No risk and no work. An application then has to keep
  tables that it wants to track in main, which is what the documentation
  already tells it to do.

## Decisions for the user

1. **Build it at all?** It helps only applications with their own tables in
   store files. The documentation says today that SQL tables stay in main,
   although copies and salvage keep such tables. If yes, the documentation has
   to say that they are supported. Recommendation:
   build it only if you know of an application that needs it; otherwise keep
   the refusal and close #476 as decided.
2. **Store files may contain the tracking and build tables**, with the format
   number unchanged at 16, one new fixture, and alpha.1 to alpha.3 refusing
   writes to such tables. Recommendation: yes, if 1 is yes.
3. **Random ids for tables in stores**, main's ids unchanged. Recommendation:
   yes.
4. **Calls go through the store view**, and calls on the database still mean
   main only. Recommendation: yes. The alternative is a qualified name such as
   `vector_store_images.photo` in every call.
5. **Unbind is allowed while a build is unfinished**; the build stops and can be
   resumed after a bind. Recommendation: yes. The alternative is to refuse the
   unbind until the build is finished or cancelled.
