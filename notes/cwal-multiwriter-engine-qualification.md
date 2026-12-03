# Multi-writer CWAL engine qualification (#314)

The engine described in `notes/cwal-multiwriter-engine.md`, measured against
the engine before #314 (origin/main `87dcbaf`). Results, scripts and the
environment are in `prototypes/cwal/results/2026-12-03-314-mw-engine/`
(start with `MANIFEST.md`).

## Result

| Item (#314 "Tests") | Status |
| --- | --- |
| `zig build test-cwal` on the multi-writer engine | Passes (hooks and production variants) |
| C1-C10, N2, N3 as Zig tests with real processes, each mutation caught | Done: `src/cwal/mw_process_tests.zig` |
| Fence recovery with up to 64 writable handles, and a crashed recoverer | Done: F1-F4 in `src/cwal/mw_process_tests.zig`, 0 violations |
| Lock properties (a)-(e) on Linux | Pass (`src/cwal/lock_tests.zig`) |
| Lock properties on macOS CI | Not established until CI runs `test-cwal` on macOS |
| Torture suite on the integrated build | Partial locally (below); the full suite is left to the CWAL ARM64 workflow |
| Single-writer performance gate | Not met on tmpfs for small commits; mostly met on disk. Numbers below, for acceptance in writing on #314 |

## Single-writer performance gate

`gate.sh` runs the `gbench` harness (`prototypes/cwal/src/main.zig`, one
writer) built against each engine with `-Doptimize=ReleaseFast`, alternating
the engine order. `kind=all` commits to every member; `kind=main` commits to
main only, in a set of n members. Medians of 5 runs; tmpfs runs 3000
commits (750 for 31/all), disk (btrfs) 300 (75).

Gate: commit p50 at most 105%, throughput at least 95%, open at most 110%,
fsyncs equal.

### tmpfs

| n | kind | p50 base / MW (µs) | p50 | throughput | open alone | fsyncs/commit base / MW |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | all | 23.6 / 34.7 | 147.0% | 68.3% | 84.7% | 1.000 / 1.000 |
| 1 | main | 23.6 / 34.8 | 147.5% | 67.9% | 84.9% | 1.000 / 1.000 |
| 2 | all | 65.7 / 77.0 | 117.2% | 85.5% | 90.4% | 2.000 / 2.001 |
| 2 | main | 23.8 / 34.6 | 145.4% | 68.1% | 90.5% | 1.000 / 1.000 |
| 8 | all | 247.9 / 261.3 | 105.4% | 94.2% | 94.2% | 8.002 / 8.003 |
| 8 | main | 24.6 / 35.5 | 144.3% | 69.9% | 94.3% | 1.000 / 1.000 |
| 31 | all | 942.6 / 959.8 | 101.8% | 98.8% | 95.5% | 31.040 / 31.041 |
| 31 | main | 27.4 / 36.6 | 133.6% | 75.3% | 95.2% | 1.000 / 1.000 |

The multi-writer engine adds about 11 µs to every commit. An `LD_PRELOAD`
counter over `fcntl` shows where: the engine before #314 makes 6 `F_SETLK`
calls per commit; the multi-writer engine makes the same 6 plus 4
`F_OFD_SETLK` and 2 `F_OFD_SETLKW` (the reservation lock and unlock, and two
page-lock cycles: the commit hook and phase two). Each OFD request costs
about 1.6 µs on this host. On tmpfs a commit to one member takes 24 µs, so
the fixed cost is 33-47% of it; with eight or more members written it is
within 5%.

Before the range request (`gate-tmpfs-prerange.log`) the engine took and
released `R[s]` one byte at a time, which cost 482% p50 at 31/main. Taking
a run of consecutive slots with one OFD request brought that to 133.6%.

The remaining calls belong to the protocol: the reservation is what lets a
second writer exist, and the page lock must be released when its holder
dies, which an OFD lock does and a lock word in shared memory does not.
Whether one of the two page-lock cycles can be dropped for a writer that is
alone was not investigated.

### Disk (btrfs, fsync per commit)

| n | kind | p50 base / MW (ms) | p50 | throughput | open alone | fsyncs/commit base / MW |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | all | 4.99 / 5.02 | 100.7% | 91.7% | 5.5% | 1.000 / 1.003 |
| 1 | main | 4.46 / 5.08 | 113.9% | 88.7% | 5.2% | 1.000 / 1.003 |
| 2 | all | 10.47 / 10.46 | 99.9% | 93.7% | 8.4% | 2.003 / 2.007 |
| 2 | main | 4.77 / 5.23 | 109.6% | 88.3% | 8.6% | 1.000 / 1.003 |
| 8 | all | 41.6 / 41.8 | 100.4% | 100.4% | 27.3% | 8.023 / 8.027 |
| 8 | main | 4.53 / 5.54 | 122.2% | 83.5% | 26.5% | 1.000 / 1.003 |
| 31 | all | 156.9 / 152.8 | 97.4% | 112.7% | 59.8% | 31.400 / 31.413 |
| 31 | main | 4.97 / 4.99 | 100.3% | 94.1% | 60.2% | 1.000 / 1.003 |

Five runs on disk are noisy (the same configuration before the range
request measured 94-111% p50). `gate-disk-paired.log` repeats 1/main and
8/main ten times, the engines alternating:

| n | kind | p50 base / MW (ms) | p50 | throughput base / MW (commits/s, median; mean) | throughput (median; mean) |
| --- | --- | --- | --- | --- | --- |
| 1 | main | 4.89 / 4.94 | 101.0% | 195.5 / 191.6; 188.3 / 188.7 | 98.0%; 100.2% |
| 8 | main | 4.83 / 5.10 | 105.6% | 206.6 / 184.4; 200.4 / 172.0 | 89.2%; 85.8% |

At 8/main the counts of `pwrite` and `fsync` per file are identical in both
engines; the WAL `fsync` averages 4.83 ms against 4.54-4.68 ms. The cause of
that difference is not established.

- **Open** is 5-60% of the old engine's: `-cwal-writer`, `-cwal-live` and
  the writer epoch are gone.
- **fsyncs:** per commit equal; the multi-writer engine adds one `fsync`
  per open (1 in 300 commits here), at the first commit after open.

## Deviations from the design note and the prototype

- **OCC read set.** Described in the design note (Strategies): an OCC commit
  validates every member it did not write, not only the members it touched.
  Conservative, never unsafe; C4 runs with declared writers.
- **`CommitSetBroken` (status 33) no longer means "close every handle".**
  The next transaction that needs a fenced member recovers it while other
  handles stay open (#314 section 4). The status now reports that recovery
  could not clear the fence for this call; header, `API_STABILITY.md`,
  `docs/concurrency.md` and the bindings say so.
- **A second read-write open succeeds.** The binding tests that expected
  `Busy` now open a second writer and close it.
- **Statement transactions and fences.** A statement's transaction (SQL
  text, no strategy) has no read set, so the commit hook refuses it while
  any member of the set is fenced, not only a written one. The torture
  `solosync` section found the narrower check: a statement that read a
  fenced member's absence committed, and the fenced commit came back after
  a crash. The mutation `statement-ignores-fence` brings the failure back
  (`mut-statement-ignores-fence.out`).
- **A last close after a fenced commit.** The torture `ioerr` section
  (8 files, `sync-wal` EIO at the 108th WAL sync, clean exit) found that a
  handle that had opened alone checkpointed on close although a member was
  fenced: `ioLock` granted SQLite's EXCLUSIVE lock to `gate_held and
  opened_alone`, an exception meant for the open, and the close retakes the
  gate. The torn commit reached main's and three stores' database files,
  and the next open refused recovery ("no commit in WAL"). The engine
  before #314 gated that lock with `checkpointAllowed()`, which refused it
  while the set was broken, so the defect came with the port. `close` now
  clears `opened_alone`, leaving the checkpoint to `alone_held`, which
  refuses it while a window is open or a member is fenced. The directed test "mw C3 fenced commit, then the last close"
  reproduces it and catches the mutation `close-ignores-fence`
  (`failures-before-close-fix.out` is the run that found it).
- **OCC crowd writers retry.** In the F scenarios each crowd process made
  one attempt per transaction; with OCC, an attempt refused with `Busy` or
  `Conflict` while the fence was recovered counted as lost, and F3 with
  OCC failed about one run in three ("no crowd writer committed"). A crowd
  writer now retries such a refusal up to 20 times, as a pool would; three
  consecutive runs of the fence scenarios passed.

## Torture suite

Local runs stopped at about 30 minutes per run by request: long torture
evidence comes from `.github/workflows/cwal-arm64.yml` (manual,
`impl=integrated`). Work directories were on btrfs (the session tmpfs quota
broke an earlier run). Raw output: the results directory.

| Section | Multi-writer engine | Engine before #314 |
| --- | --- | --- |
| crash, recovery | PASS | not run |
| powerloss | stopped after 996 of 4254 runs, 0 failures | not run |
| ioerr, solosync, ioerrreaders | 1 CWAL failure before the close fix (above); after the fixes PASS (`failures.out`) | PASS |
| core, nsections, concurrency, checkpoints, guards, enforcement | not run after the fixes | core, concurrency, checkpoints PASS; nsections timed out at 7200 s in `nsemcrash`; guards FAIL (`guardcrash` finds no T8 guard events); enforcement FAIL (R3 delay points, "live plain write") |

The first multi-writer run (before the range request, the statement fence
and the close fix, with `EDQUOT` from the tmpfs quota) failed core,
nsections, concurrency, checkpoints, failures, guards and enforcement.
Its outputs were affected by the quota and are not kept, except
`firstrun-failures.out`; the other sections' failures were not classified.
At least the `enforce` and `permissions` sections will need harness changes:
they name the marker table `cwal_marker` and the removed `-cwal-writer` and
`-cwal-live` sidecars.
