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

### 1. Opening a bound set while another handle commits fails (fixed)

- **Bug:** `Database.open` of a set with bound stores failed with
  `BoundStoreInvalid` while another process committed bound-store writes.
  Measured with 100 opens against a writer process committing continuously:
  bound WAL 67 of 100 failed; bound rollback journal 73 of 100.
- **Cause:** every bound-store write increments an epoch in main's
  `_zova_bound_stores` row and in the store's metadata, in the same
  transaction. Open read main's row (`loadBoundStoreRow`), attached the store
  and read the store's epoch (`validateAttachedRow`,
  `src/database/bound_stores.zig`) in separate statements with no read
  transaction around them, so a commit between the two reads made the epochs
  differ.
- **Fix:** after attaching (ATTACH cannot run inside a transaction), open
  re-reads the binding row, checks the store's identity and compares the
  epochs in one read transaction (`validateAttachedBinding`). That is
  consistent in rollback-journal mode. In WAL mode each file is still read at
  its own commit, so an epoch mismatch is retried until the handle's busy
  timeout of sleep has passed; with no busy timeout open tries once. CWAL
  open is unchanged.
- **Test:** `a bound set opens while another handle commits bound-store
  writes` (`src/database_concurrency_tests.zig`): 100 WAL opens and 10
  rollback-journal opens while a writer thread commits. It failed 4 of 4 runs
  with the old validation and passed 6 of 6 with the fix.
- **After the fix:** the same repro (100 opens against a writer process,
  ReleaseSafe) had no `BoundStoreInvalid` in bound WAL or bound rollback
  journal. Bound rollback journal still had 2 `Busy` and 75 opens over 1 s
  (see below). The multi-process stress rerun with the fix: single rollback
  63 kills, single WAL 70, bound rollback 55, all ok; bound WAL 20 kills, 13
  refused opens after a kill (finding 2, unchanged).

#### `Busy` at open (traced; not part of the epoch race)

The repro's other failure, `Busy` despite a 5000 ms busy timeout, comes from
the first statement of open: `readApplicationId`
(`src/database/commit_protocol.zig`) called by `refuseSqliteFlag` from
`openPlain`, failing after 5.09 s. It is reader starvation in rollback-journal
mode: a writer that commits back to back holds the PENDING or EXCLUSIVE lock
almost all the time, and SQLite's busy handler only retries at growing
intervals, up to 100 ms apart, so it rarely lands in the short gap between
commits. The new test reproduced it in one process (`Busy` from
`validateZovaSchema` with a 2 ms gap between commits), so the test paces its
rollback-journal writer at 20 ms. The retry intervals are SQLite's documented
default busy handler; the gap-landing explanation is inferred, not measured.
It is the documented rollback-journal tradeoff (finding 3), not a Zova bug.

### 2. A bound WAL set killed mid-commit can refuse to open (confirmed)

- **Bug:** after the writer is killed, `Database.open` fails with
  `BoundStoreInvalid`: 13 of 19 kills in the run above.
- **Cause:** WAL commits each file on its own (limit 1 in
  `docs/concurrency.md`), so main and a store can keep different epochs, and
  open refuses a set whose epochs differ.
- **Measured gap:** over 25 killed writers, each store's epoch was behind
  main's (never ahead) by: graph 3 (12 kills), 2 (4), 0 (9); vector 2 (7),
  1 (2), 0 (16); object 2 (1), 1 (2), 0 (22). 16 of 25 kills left at least one
  store behind. The gap is larger than one because `incrementBoundEpoch` runs
  once per bound write call, not once per transaction: a stress generation
  makes 2 object, 2 vector and 3 graph write calls.
- **Impact:** limit 1 is worse than the docs say: the set does not merely hold
  files at different commits, it cannot be opened. Rebinding sets the epoch
  but needs an open handle.
- **Fix:** needs a design decision. Accepting a gap of exactly one would
  still refuse most of the measured cases.

### 3. Rollback-journal readers starve under a continuous writer (observation)

In the threaded run, rollback-journal readers finished 3,113 read
transactions in 60 s against 766,034 in WAL. That matches the documented
behaviour (readers wait while a commit is written); it is recorded here as
the magnitude, not as a bug.
