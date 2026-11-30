# Issue #265: multi-handle stress tests

## What runs

`scripts/stress-multi-handle.sh <empty dir> [seconds per config]` builds and
runs both stress tests and the reader-scaling benchmark
(`bench/reader_scaling_265.md`). Every configuration is one of: single file or
bound set (main plus object, vector and graph stores), in rollback-journal or
WAL mode.

- **Threaded** (`tests/stress_threads.zig`): one pool, one writer thread, 4
  reader threads and one notification thread, 60 s per configuration.
- **Multi-process** (`tests/stress_process_driver.zig`,
  `scripts/stress-multi-process.py`): one writer process and 3 reader
  processes. Each cycle kills the writer 0.2-1.5 s after it starts, usually
  inside a transaction or its commit, stops the readers, verifies the closed
  set and starts the next writer on the same files. 60 s per configuration.

The model (`tests/stress_common.zig`): the writer commits numbered
generations. Generation g writes, in one transaction, a SQL row naming an
object, the object (64 B to 40 KB of seeded bytes), a vector, a graph node
with an edge from g-1, a KV entry and a notification, sets the head to g, and
deletes generation g-32 from every subsystem. A reader checks each read
transaction: row count, row range and KV count match the head; one random
live generation reads back byte for byte; and, where one read transaction
sees every file at one commit (single file, or bound set in rollback-journal
mode), the vector and node of the window's ends exist and those just outside
it do not. In a bound WAL set the stores are checked only for what they hold,
because a WAL read transaction pins each file when it first reads it. The
notification thread checks that every committed generation is announced once,
in order. After each run the closed set passes `integrity_check` on every
member and every live generation is read in full.

Fixed seed 265; both programs take a seed argument.

## Results

Linux x86-64, Intel i7-6700HQ (4 cores, 8 threads), btrfs on SSD, Zig 0.17.0,
ReleaseSafe, base `84cb2aa`. One full pass: 11 min 11 s including the build.

Threaded, 60 s per configuration:

| Configuration | Generations | Read transactions checked | Notifications | Result |
| --- | ---: | ---: | ---: | --- |
| single file, rollback journal | 2,077 | 3,113 | 2,077 | ok |
| single file, WAL | 5,861 | 766,034 | 5,861 | ok |
| bound set, rollback journal | 639 | 2,720 | 639 | ok |
| bound set, WAL | 2,864 | 959,651 | 2,864 | ok |

Multi-process, 60 s per configuration:

| Configuration | Writer kills | Result |
| --- | ---: | --- |
| single file, rollback journal | 64 | ok |
| single file, WAL | 71 | ok |
| bound set, rollback journal | 53 | ok, no cross-file mismatch |
| bound set, WAL | 19 | 13 kills left the set unopenable (finding 2) |

## Findings

### 1. Opening a bound set while another handle commits fails (confirmed)

- **Bug:** `Database.open` of a set with bound stores fails with
  `BoundStoreInvalid`, or with `Busy` despite a 5000 ms busy timeout, while
  another process commits bound-store writes. Measured with 100 opens against
  a writer process committing continuously: bound WAL 67 of 100 failed
  (`BoundStoreInvalid`); bound rollback journal 100 of 100 failed (73
  `BoundStoreInvalid`, 27 `Busy`), 92 of them after more than 1 s.
- **Cause:** every bound-store write increments an epoch in main's
  `_zova_bound_stores` row and in the store's metadata, in the same
  transaction. Open reads main's row (`loadBoundStoreRow`), attaches the store
  and reads the store's epoch (`validateAttachedRow`,
  `src/database/bound_stores.zig`) in separate statements with no read
  transaction around them, so a commit between the two reads makes the epochs
  differ. The `Busy` cause is not traced.
- **Impact:** a reader process, a new handle or `Pool.open` on a bound set
  fails while a writer is active. Single-file databases are not affected.
- **Fix:** validate the binding row and the store metadata in one read
  transaction after attaching (ATTACH cannot run inside a transaction), and
  retry on an epoch mismatch until the busy timeout. Rollback-journal mode is
  then consistent; plain WAL still pins each file separately, so it needs the
  retry. Small change in `bound_stores.zig` plus the open path in
  `src/zova.zig`.
- **Test coverage:** the multi-process test starts the readers before the
  writer so it can test kills and reopens. Concurrent open is not covered
  until the fix lands.

### 2. A bound WAL set killed mid-commit can refuse to open (confirmed)

- **Bug:** after the writer is killed, `Database.open` fails with
  `BoundStoreInvalid`: 13 of 19 kills in the run above.
- **Cause:** WAL commits each file on its own (limit 1 in
  `docs/concurrency.md`), so main and a store can keep different epochs, and
  open refuses a set whose epochs differ.
- **Impact:** limit 1 is worse than the docs say: the set does not merely hold
  files at different commits, it cannot be opened. No repair path was found
  in this investigation. Rebinding sets the epoch but needs an open handle.
- **Fix:** needs a design decision: a repair call that resynchronises epochs,
  or open accepting an epoch mismatch for WAL sets without the protocol, and
  a sentence in `docs/concurrency.md` and the `wal_bound_set` warning. CWAL
  avoids it.

### 3. Rollback-journal readers starve under a continuous writer (observation)

In the threaded run, rollback-journal readers finished 3,113 read
transactions in 60 s against 766,034 in WAL. That matches the documented
behaviour (readers wait while a commit is written); it is recorded here as
the magnitude, not as a bug.
