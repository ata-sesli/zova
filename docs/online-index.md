# Online index builds

An online index build creates an ordinary SQLite index on a table while other
connections keep reading and writing it. A plain `CREATE INDEX` holds the
write lock for the whole scan and sort of the table. An online build holds it
only for short **batches**, by default about 40 ms each, and fills the index
in key order between them. When the build completes, the index is exactly
the one `CREATE INDEX` would have made: same name, same statement, same
entries.

Online index builds are part of the 2.0 pre-releases as an **alpha surface**:
names and shapes may still change until 2.0.0-beta.1 freezes them (see
[API stability](../API_STABILITY.md)). Every native build offers them. The browser package does not include them.

## Starting a build

`startIndexBuild(sql, options)` takes one `CREATE [UNIQUE] INDEX` statement
on a table of `main`, and returns a **build handle**. Nothing is built yet:
each `step()` runs one batch, and `run()` steps until the build is done.

```c
zova_index_build *build = NULL;
zova_database_start_index_build_request request = {
    .db = db,
    .sql = "CREATE INDEX orders_by_customer ON orders(customer_id, created_at)",
    .out_build = &build,
};
zova_status status = zova_database_start_index_build(&request);
uint8_t done = 0;
while (status == ZOVA_OK && !done) status = zova_index_build_step(build, &done);
zova_index_build_destroy(build);
```

In C, set `struct_size` in `zova_index_build_options` and
`zova_index_build_progress` before each call. `zova_index_build_list.builds`
is an array of pointers, NULL when there are no builds, and everything the
list points to goes with `zova_index_build_list_free`.

- The statement may have a `WHERE` clause, expressions and collations, as
  `CREATE INDEX` allows.
- `IF NOT EXISTS` with an index of that name present returns no handle (NULL,
  `None` or `null`). Without it, a name in use fails with `ZOVA_INDEX_EXISTS`.
- Only tables of `main`. A table in an attached or bound member, or a Zova
  table (`_zova_*`), fails with `ZOVA_INVALID_ARGUMENT` and changes nothing.
- A read-only handle fails with `ZOVA_READ_ONLY` before anything is
  written. This covers a replication standby: an ordinary handle opens one
  only read-only (a writable open fails with `ZOVA_REPLICATION_STANDBY`).
- Start, resume, cancel and every step run their own transactions. Calling
  one while the database handle has a transaction open fails with
  `ZOVA_OBJECT_TRANSACTION_ACTIVE` and writes nothing. Between steps the database
  handle is free for the application's own work.

### Options

Options of 0 select the defaults.

| Option | Default | Meaning |
|---|---|---|
| `batch_budget_us` | 40000 | Target time one batch holds the write lock. Batch sizes adapt to it. |
| `max_duty_percent` | 50 | While writers write the table, the largest share of time (1–100) the build may hold the write lock. Before each batch, `step` sleeps out the pause it owes them, with no lock held. The pause counts the time the last batch held the lock and the whole time of its ack, the ack's wait for the lock included. 100 means no pause. |
| `max_snapshots` | 8 | Snapshots one execution may take (see [Tracking](#tracking)). When they are spent, a step fails with `ZOVA_INDEX_BUILD_EXPIRED`, and the build stays resumable. |
| `budgets` | change-tracking defaults | Budgets of the table's tracking, when the build starts it. |

## What others see during a build

The index exists from the start, as a **partial index**: its statement in
`sqlite_schema` limits it to the entries below the build's current bound.
SQLite maintains every entry below the bound for every writer. The build
appends the rest in key order and widens the bound with each batch.

- **Readers.** The query planner can use the partial index only for queries
  whose terms imply its bound, as for any partial index. A query should not
  rely on the index until the build completes.
- **Writers.** Writes to the table continue during the build. Each batch
  holds the write lock for about `batch_budget_us`, and `max_duty_percent`
  bounds the build's share of time while writers are active.
- **The database handle.** A step holds its database handle for its whole
  duration, the pause included. Calls on the same handle from other threads
  wait for the step in progress and run before the next one.
- **Lock waits.** A batch waits for the write lock up to the connection's
  busy timeout. A writer that holds the write lock without pause can starve
  the build; the step then fails with `ZOVA_BUSY`, and the build can be
  stepped again.
- **CWAL.** Batches are write transactions on `main` only. A prepared
  transaction holding `main` makes a step fail with `ZOVA_BUSY` at once;
  one holding another member does not stop it.

## Unique indexes

Writers may insert duplicate keys while the index is not yet `UNIQUE`. The
build checks for duplicates as `CREATE UNIQUE INDEX` does: a key with a NULL
column is distinct from every other key, keys compare with the index's
collations, and rows outside the index's `WHERE` do not count. A duplicate
refuses the build with `ZOVA_CONSTRAINT`, and the **violation** names the key
as SQL literals, one per key column, along with where it was found:

| `at` | Found |
|---|---|
| `early` | in the first snapshot, during the start. The start fails and leaves nothing. |
| `scan` | by the scan of the complete index. |
| `late` | in a row changed after the scan. |

For `scan` and `late`, the failing step has already removed the index and the
build's state; the handle's `violation()` stays readable until the handle is
destroyed. For `early`, the start returns the violation itself (an out
parameter in C and Zig, the exception or error in the bindings). Only after
the last check is the index declared `UNIQUE`; from then on SQLite enforces
it.

## Stopping, resuming and cancelling

Destroying (closing, dropping) a build handle releases it and **never
cancels the build**. Neither does stopping between steps, an error, or a
process exit: each step commits or rolls back on its own, so the build is
always left as a valid partial index with its durable state.

- `resumeIndexBuild(name, options)` continues a left build from its durable
  state, in any process.
- `cancelIndexBuild(name, options)` cancels a left build, or continues an
  interrupted cancellation. The returned handle's steps do the work.
- `cancel()` on a handle switches a running build to cancellation.

A cancellation removes the index's entries a batch at a time, from the top,
holding the write lock as a build's batch does, then drops the empty index
and the build's state. When it is done, `step` returns true.

A build handle belongs to its database handle and is not safe for concurrent
use; the bindings serialize its calls. Closing a database handle while one of
its build handles is live fails with `ZOVA_MISUSE` at the C ABI. The bindings
follow their usual rules: in Rust and Python the build handle keeps the
database alive, in Go `DB.Close` releases it, and in JavaScript `close`
fails until the build is closed.

### Errors while running

| Status | Meaning |
|---|---|
| `ZOVA_INDEX_CHANGED` (120) | The index was dropped, replaced or renamed under the build, or another execution of the same build won. `indexBuildStatus` tells which. While its state is `index_changed`, resume and cancel return this status too: drop the other index, then cancel the build. |
| `ZOVA_INDEX_BUILD_EXPIRED` (121) | The execution spent `max_snapshots`. Resume it. |
| `ZOVA_INDEX_EXISTS` (122) | An index or table of the name exists. |
| `ZOVA_CONSTRAINT` | A unique build found a duplicate key; see [Unique indexes](#unique-indexes). |
| `ZOVA_BUSY` | A batch did not get the write lock. Step again. |

## Status

`indexBuildStatus(name)` returns a build's durable status, or nothing when
there is no build of that name; `indexBuilds()` lists every build by name.
Both read only the stored state, so another handle or process can use them
during a build.

| Field | Meaning |
|---|---|
| `name`, `table` | The index and its table. |
| `target_sql` | The statement the build declares when it completes. |
| `index_sql` | The index's stored statement: its coverage while incomplete. None when there is no index of the name. |
| `unique` | Whether the target is a unique index. |
| `batches` | Batches committed, over every execution. |
| `state` | One of the states below. |

| State | Meaning | Next |
|---|---|---|
| `incomplete` | Partial coverage. | Resume or cancel. |
| `awaiting_validation` | Complete coverage; uniqueness still to check. | Resume or cancel. |
| `declared` | The target statement is installed; cleanup remains. | Resume (finishes the cleanup) or cancel. |
| `cancel_interrupted` | A cancellation stopped part way. | Cancel. |
| `index_missing` | The build's index is gone. | Cancel. |
| `index_changed` | The index is not this build's. | Drop that index, then cancel. |

A handle's `progress()` reports what only the running execution knows: the
phase (`building`, `validating`, `finishing`, `cancelling` or `done`), the
entries of the current snapshot run appended so far and in total, batches,
snapshots, and backlog and cancellation entries. None of it is stored.

## Tracking

A build follows the table's writes through [change tracking](change-tracking.md).
On an untracked table the build tracks the table itself and removes that
tracking at the end, unless another consumer registered meanwhile. On a
tracked table it adds a consumer of its own, named
`_zova_index_build:<index>`. Every writer of the table during a build must be
a Zova 2.0 handle: a plain SQLite connection cannot write a tracked table.

Untracking or resetting the table fails the build at its next batch. A
consumer expiry (its budgets) makes the build take a new snapshot, up to
`max_snapshots` per execution.

## Bindings

| Binding | Surface |
|---|---|
| Zig | `Database.startIndexBuild`, `resumeIndexBuild`, `cancelIndexBuild`, `indexBuildStatus`, `listIndexBuilds`; `Database.IndexBuild` |
| C | `zova_database_start_index_build`, `_resume_index_build`, `_cancel_index_build`, `_list_index_builds`; `zova_index_build_step`, `_cancel`, `_get_progress`, `_get_violation`, `_destroy` |
| Rust | `Database::start_index_build` (`start_index_build_reporting` returns an early violation), `resume_index_build`, `cancel_index_build`, `index_build_status`, `index_builds`; `IndexBuild`; the same on `SharedDatabase` with `SharedIndexBuild` |
| Python | `Database.start_index_build` (an early violation is the exception's `violation`), `resume_index_build`, `cancel_index_build`, `index_build_status`, `index_builds`; `IndexBuild`, a context manager. `step` and `run` release the GIL; `run` checks for signals between steps, so Ctrl-C stops it at a step boundary. |
| Go | `DB.StartIndexBuild` (an early violation is an `*IndexBuildRefusedError`), `ResumeIndexBuild`, `CancelIndexBuild`, `IndexBuildStatus`, `IndexBuilds`; `IndexBuild` |
| JavaScript | `Database` and `AsyncDatabase` `startIndexBuild` (an early violation is an `IndexBuildRefusedError`), `resumeIndexBuild`, `cancelIndexBuild`, `indexBuildStatus`, `indexBuilds`; `IndexBuild`. `AsyncDatabase.runIndexBuild(build, { signal })` steps on the worker thread pool; aborting stops at a step boundary with `ZOVA_INTERRUPTED`. It is queued with the database's other operations, so later ones start when the build is done; `IndexBuild.runAsync` is the same outside the queue. |

## Command line

```sh
zova index build [--json] <file.zova> <create-index-sql>
zova index resume [--json] <file.zova> <name>
zova index cancel [--json] <file.zova> <name>
zova index status [--json] <file.zova> [name]
```

`build`, `resume` and `cancel` run to completion with the default options.
SIGINT (Ctrl-C) or SIGTERM, and on Windows Ctrl-C or Ctrl-Break, stops them at
the next step boundary: they report `Interrupted`, and the build stays
resumable. Ending the process any other way leaves it resumable too. A unique build's refusal
reports the duplicate key. `status` prints every build, or the named one.
