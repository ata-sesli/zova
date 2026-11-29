# CWAL T8 option 1: non-blocking pre-publication WAL resets

Base `4fd84ed`, experiment uncommitted and hooks-only. Results are in
`prototypes/cwal/results/2026-11-28-t8-reset-4fd84ed/`, starting with
`MANIFEST.md`. Raw logs are on branch `archive/cwal-evidence` at `ded32bb`, same path.

## Result

Option 1 does not meet the waiting-read target. It cuts waiting reads by
2.3–4.6× against current CWAL, to 0.28–0.33% at a fixed rate and 0.76–1.00%
closed-loop. The target is under 0.1%. Write throughput (96% of plain) and
WAL footprint (≤ 1.0× plain) meet their targets. Read tails are close to
plain in steady state, but the whole-run p99.9 and max in the 120 s
fixed-rate runs are 3–4× plain, because of a warm-up transient.

The limit is structural. A reset succeeds in only 37–53% of attempts.
Nearly every refusal is a reader that holds a read mark on the member at
the writer's begin time. In that case the TRUNCATE checkpoint returns BUSY
without waiting, the restart stays pending, and the next publication still
needs a restart window with selective admission.

All numbers come from one round per candidate (≈ 20 min in total). Run-to-run
noise was not measured.

## What was built

Every switch exists only in `-Dtest-hooks=true` builds. Production behavior
is unchanged.

- `CWAL_ADMISSION=off`: begin-time autocheckpoint without selective
  admission.
- `CWAL_RESET=pending`: PASSIVE at the threshold as before, then a reset of
  every member other than main whose WAL is fully copied.
- `CWAL_RESET=replace`: a single reset call at the threshold, instead of
  PASSIVE.
- `Conn.resetWal(m)` (`src/cwal/cwal.zig`):
  1. Saves `PRAGMA busy_timeout`.
  2. Calls `sqlite3_busy_timeout(db, 0)`, so SQLite's CKPT, WRITE and
     read-mark lock attempts fail at once instead of retrying.
  3. Runs `sqlite3_wal_checkpoint_v2(TRUNCATE)`.
  4. Restores the saved timeout with `sqlite3_busy_timeout(db, saved)`.
     The restore is exact because Zova only installs busy handling through
     `sqlite3_busy_timeout` and does not expose the raw handle.

  SQLite and the WAL files are not touched directly.
- Main is skipped by default (`CWAL_RESET_MAIN=1` includes it). Main
  already restarts natively when the writer begins. Including main was not
  measured.

Tests (`src/cwal/cwal_tests.zig`, hooks only):

- A fully copied later member is truncated to 0 bytes before the write.
  The next commit needs no restart window and passes the integrity check.
- A reader's read mark refuses the reset. Against a 5 s busy timeout, the
  attempt returns in under 1 s with busy_marks=1. The busy timeout is still
  5000 afterwards, and the reset succeeds once the reader ends.
- Mutation check: removing the `sqlite3_busy_timeout(db, 0)` call makes the
  non-blocking test fail.

## Benchmark

Settings: mixed scenario, 16 readers × 50 reads/s, autocheckpoint 1000,
ReleaseFast integrated hooks build, btrfs, 8 CPUs. Every run passed
`wcheck ok`.

### Fixed rate (writer 30 ops/s, 120 s)

| Run | Waiting reads | Read p50/p99/p99.9/max ms | Write p50/p99/p99.9/max ms | Restart windows | Resets done/attempted | Reset mean/max µs | Fsyncs | Disk MB | WAL extend writes | WAL truncations | Peak / mean WAL MB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| plain | 0 | 0.3/19.1/165.7/271.9 | 10.6/144.7/306.2/333.3 | 0 | – | – | 11,483 | 1,343 | 10,193 | 5 | 20.0 / 18.3 |
| no admission | 955 (0.99%) | 0.3/72.4/507.5/685.3 | 11.4/331.4/515.9/569.9 | 112 | – | – | 11,559 | 1,393 | 10,443 | 5 | 20.5 / 19.1 |
| current | 1,231 (1.28%) | 0.3/19.7/64.5/157.9 | 11.7/679.5/1090.5/1130.6 | 90 | – | – | 11,519 | 1,394 | 10,289 | 5 | 20.2 / 18.9 |
| reset (pending) | 316 (0.33%) | 0.3/80.7/515.9/687.3 | 12.2/1660.9/2315.3/2352.1 | 25 | 67/127 (53%) | 972 / 5,144 | 11,524 | 1,384 | 142,230 | 72 | 19.6 / 13.0 |
| reset (replace) | 266 (0.28%) | 0.3/140.5/645.9/749.7 | 12.2/1560.3/2130.7/2194.0 | 22 | 69/138 (50%) | 16,813 / 144,820 | 11,513 | 1,384 | 146,342 | 74 | 18.9 / 12.7 |

### Closed loop (writer unthrottled, 60 s)

| Run | Write ops/s | % of plain | Waiting reads | Read p50/p99/p99.9/max ms | Write p50/p99/p99.9/max ms | Restart windows | Resets done/attempted | Reset mean/max µs | Fsyncs | Disk MB | WAL extend writes | WAL truncations | Peak / mean WAL MB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| plain | 63.71 | 100% | 0 | 0.3/14.5/76.5/138.0 | 9.3/61.3/241.2/1028 | 0 | – | – | 12,188 | 1,456 | 10,193 | 5 | 20.0 / 18.3 |
| no admission | 59.06 | 92.7% | 926 (1.93%) | 0.3/21.8/101.7/180.0 | 10.1/76.5/339.7/461.9 | 103 | – | – | 11,460 | 1,389 | 10,413 | 5 | 20.4 / 19.0 |
| current | 55.83 | 87.6% | 1,117 (2.33%) | 0.3/880.8/1359.0/1486.6 | 11.1/56.1/490.7/2298 | 81 | – | – | 10,775 | 1,310 | 10,387 | 5 | 20.4 / 18.5 |
| reset (pending) | 61.21 | 96.1% | 478 (1.00%) | 0.3/19.1/58.2/185.4 | 10.1/64.5/228.6/871.1 | 35 | 60/124 (48%) | 876 / 5,534 | 11,809 | 1,435 | 129,795 | 65 | 19.2 / 13.1 |
| reset (replace) | 61.31 | 96.2% | 367 (0.76%) | 0.3/18.6/58.2/112.9 | 9.8/66.6/281.0/542.1 | 26 | 66/177 (37%) | 13,103 / 158,235 | 11,809 | 1,436 | 141,501 | 71 | 20.1 / 13.4 |

Why resets were refused:

| Run | Read mark held (busy_marks) | Copy blocked (busy_copy) | Other failures |
| --- | --- | --- | --- |
| fixed, pending | 60 | 0 | 0 |
| fixed, replace | 59 | 10 | 0 |
| closed, pending | 64 | 0 | 0 |
| closed, replace | 49 | 62 | 0 |

### Against the targets

| Target | Reset (pending) | Reset (replace) | Current | Met? |
| --- | --- | --- | --- | --- |
| Waiting reads < 0.1% | 0.33% fixed / 1.00% closed | 0.28% / 0.76% | 1.28% / 2.33% | No |
| Near-native read tail | Steady state yes; whole run no (see below) | same | closed p99 880 ms | Partly |
| Write throughput ≥ 95% of plain | 96.1% | 96.2% | 87.6% | Yes, one round |
| WAL footprint ≤ 1.25× plain | peak 0.96–0.98×, mean 0.71× | peak 0.95–1.0×, mean 0.69–0.73× | ≈ 1.0× | Yes |

How to read the tail figures:

- **Warm-up transient.** In the first 30 s of the fixed-rate runs, read p99
  was 72 ms for plain, 24 ms for current, 407 ms without admission, 432 ms
  for pending and 579 ms for replace. In the 30–90 s intervals every
  candidate measured 16–18 ms, the same as plain. Whole-run p99.9 and max
  in 120 s runs therefore mostly measure the warm-up. The closed-loop runs
  show the same effect for current: 1,090 ms in the first 30 s, then
  19.7 ms.
- **Closed-loop read tails.** With resets, read p99 is 18.6–19.1 ms and
  p99.9 is 58.2 ms. Plain measures 14.5 ms and 76.5 ms.
- **Per-kind doc_read p99, fixed rate.** Plain 4.3 ms, current 13.8 ms,
  pending 108 ms, replace 182 ms, no admission 104 ms. The variants that
  admit more readers into a pending restart pay for it in doc reads.
- **Write tails.** Write p99 at a fixed rate is noisy. The earlier 300 s
  production runs measured 1.8–2.7 s write p99 for both plain and CWAL, so
  the write-tail differences here are not significant.

### Costs

- **Allocation.** The WAL is truncated 65–74 times per run instead of 5
  (runs last 120 s at a fixed rate, 60 s closed-loop). Every truncation means the WAL grows again from 0, so writes past the
  end of the file rise 13–14× (≈ 130–146 k instead of ≈ 10 k). The total
  time spent in truncate is 113–139 ms per run. Fsyncs and physical writes
  stay within ±3% of current. Btrfs absorbed the regrowth without a
  measurable throughput cost, but other filesystems may not.
- **Reset call cost.** A pending reset is cheap: 0.9–1.0 ms mean and
  5.5 ms max, because the copy is already done. A replace call does the
  copy and the sync itself: 13–17 ms mean and 145–158 ms max, on the
  writer's begin path.

## Can TRUNCATE replace PASSIVE?

Mechanically yes, and the outcomes are similar: replace reduced waiting
reads slightly more than pending (0.28% against 0.33%, and 0.76% against
1.00%). It is a worse fit for the begin path, for three reasons:

- Every threshold crossing pays a full copy and sync inside the reset call.
  The mean cost is 13–17× that of pending, and the maximum is 145–158 ms.
- Its success rate is lower: 37–50%. Readers block the copy itself
  (busy_copy, 62 of 111 refusals closed-loop), not just the final restart.
- A refused TRUNCATE still leaves whatever it copied backfilled. The work
  is not wasted, but nothing is gained over PASSIVE.

Recommendation: if option 1 continues, use pending (PASSIVE, then a reset
only when the copy is complete). It adds a call only when a reset is
actually possible, and that call costs about 1 ms.

## Safety review

This review covers recovery invariants, WAL salt transitions and R6. It
was done by reading the code and confirmed by the torture runs below.

- **The reset happens outside publication windows.** Snapshots are opened
  only inside windows, from headers saved at window start. A reset runs
  before the write, so the saved header records mxFrame=0 with new salts.
  That is the same state a native WAL restart produces, and CWAL already
  handles it for main before every window.
- **Salts.** `walRestartHdr` changes salt-1 and salt-2 exactly as a native
  restart does. Frames written later carry the new salts, and stale frames
  past the header cannot validate.
- **Crash between the header reset and the truncate.** The on-disk state is
  a restarted header followed by stale frames, the same as a native
  restart that never truncates.
- **Truncate lost to power loss.** The old frames reappear with the old
  header, and every one of them is already checkpointed: the database was
  synced before nBackfill advanced. Replaying them is idempotent.
- **Locks.** The reset holds the CKPT lock, so CWAL's checkpoint counter
  and race checks still apply. `write_locked` is set and cleared around the
  checkpoint's WRITE lock, and the commit hook does not fire.
- **R6 (`tornPageCheckpointed`).** After a reset, more pages have no
  earlier frame in the WAL. That raises the chance of a false refusal when
  a page is rewritten with identical content. Native restarts already
  reach this state, so it is not new, but it becomes more frequent.
- **Header sync.** The WAL header sync at frame 0 (`syncHeader`) runs after
  a reset exactly as after a native restart.

## Fault injection

The torture run used the Debug integrated hooks build with resets on
(`CWAL_RESET=pending`) and `Conn.autoCheckpoint` at threshold 8 before every
writer round. Crashes therefore land during the reset's checkpoint, its
truncate, the WAL restart and the next publication. The new `reset-begin`
and `reset-end` fault events are part of the crash sweep. Command:
`--files 2 3 8`, suites crash, recovery, powerloss, ckptkill, ckptpoints,
ckptreset, allevents, nfiles, nrestart, readers, nreaders, ioerr, recchain.
Duration 1 h 42 min.

Result: `RESULT PASS`. Every CWAL row had 0 failures, 0 mixed reads and
0 violations.

| Suite (CWAL) | Runs | Failures |
| --- | --- | --- |
| 2-file crash at every event | 1,835 | 0 |
| Crash during recovery | 8,640 | 0 |
| Power loss | 5,505 | 0 |
| Power loss during recovery | 12,960 | 0 |
| N-file crash (2 / 3 / 8 files) | 378 / 427 / 748 | 0 |
| N-file power loss (3 / 8 files) | 1,281 / 2,244 | 0 |
| All events (3 / 8 files) | 1,078 / 2,055 | 0 |
| All events, power loss (3 / 8 files) | 3,234 / 4,000 | 0 |
| Metadata power loss (3 / 8 files) | 345 / 636 | 0 |

- The 2-file crash sweep had 1,835 events, against 1,678 without resets.
  The extra events are the reset paths.
- The power-loss model undid truncates up to 2,282 times per suite, and
  every recovery was correct.
- Restart chains, I/O errors (including EIO on truncate) and the checkpoint
  pause and kill points were all clean.
- The plain-mode torn rows match the baseline from earlier runs.

## Conclusion

- Option 1 is safe in the tested model and cheap in throughput and footprint.
  It does not reach the waiting-read target, because about half of the reset
  attempts find a reader still holding a read mark.
- No setting of option 1 avoids that refusal without waiting for the
  reader, and waiting is what the experiment set out to avoid.
- Reaching under 0.1% would likely need option 2. That is an inference;
  it was not measured. Option 2 was not pursued, per the request.
- The current implementation stays as the reference. The experiment code is
  hooks-only and changes no production behavior.
