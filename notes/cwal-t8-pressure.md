# CWAL T8 option 2: pressure-aware selective admission

Base `cfeb4b7` (option 1 committed), with the option 2 experiment
uncommitted when the runs were made. Every switch is hooks-only. Results
are in `prototypes/cwal/results/2026-11-29-t8-pressure-cfeb4b7/`, starting
with `MANIFEST.md`. All tables are in `summary.md` there. Raw logs are on
branch `archive/cwal-evidence` at `ded32bb`, same path.

## Result

Option 2 does not improve on option 1. It does not reach the targets either:

- waiting reads stay above 0.1%;
- read p99 is not consistently within 10% of plain.

Keep option 1 as the fallback candidate.

The cause is that admitting readers moves the waits from selective
admission to the snapshot-open fallback; it does not remove them:

- When the pre-publication reset is refused and a window admits readers,
  the restart still usually happens inside the window. It happens at the
  member's first frame, which is written early in the window, before most
  readers have taken read marks.
- Every reader that arrives after the restart cannot open the saved
  snapshot. It falls back to waiting for the window (`snapshot_waits`).
- About 7 fallback waits per admitted window replace about 14 admission
  waits per selective window. That is a gain per window, but option 1 has
  fewer windows of either kind.
- Because the in-window restart usually succeeds, the WAL never grew
  beyond 150% of the autocheckpoint size. No run reached a threshold:
  0 selective decisions and 0 switches in all 20 option 2 runs. The
  threshold therefore had no effect at 150%, 200% or 300%, and the
  differences between them are noise.

## Design

All switches are hooks-only (`CWAL_PRESSURE_PCT`), combined with the
option 1 reset (`CWAL_RESET=pending`). Production behavior is unchanged.

1. Before a write, the non-blocking TRUNCATE reset runs first, as in
   option 1.
2. If the reset is refused, the member's restart is still pending when its
   publication window opens. `startPublication` then asks
   `experiment.restartSelective`.
3. If the member's WAL holds fewer than N% of the autocheckpoint size in
   frames, the window admits readers to snapshots. Their read marks refuse
   the restart, so the WAL grows.
4. At or above N%, the window uses selective admission, as before.

Waits are counted on both paths, across connections, and split into
warm-up and steady state. The two paths are selective admission
(`admission_waits`) and failed snapshot opens (`snapshot_waits`).

**Hysteresis.** No separate low watermark was added, because none is
needed:

- A member's frame count only falls when its WAL restarts.
- Below the threshold the count grows monotonically. Above it, the next
  selective window restarts the WAL, and the count falls to the size of
  one transaction.
- So the decision can change at most twice per WAL generation, and it
  cannot flap from window to window.
- The `switches` counter records every change. It stayed at 0 in every
  run, because no run reached a threshold.

**Unit test.** "experiment: below the pressure threshold a window with a
pending restart admits readers":

- below the threshold, the window does not ask readers to wait;
- at or above it, the window does ask, and one switch is recorded;
- the integrity check passes.

Mutation check: when the decision is ignored, the test fails with
"expected 0, found 1".

## Benchmark

Settings:

- Mixed scenario, 16 readers × 50 reads/s, autocheckpoint 1000 frames.
- ReleaseFast integrated hooks build, on btrfs.
- Two interleaved rounds, the second in reverse order. Each round runs at
  a fixed rate (30 writer ops/s, 75 s, the first 30 s counted as warm-up)
  and closed-loop (45 s, the first 15 s counted as warm-up).
- Every run passed `wcheck ok`.

### Fixed rate (mean of 2 rounds)

| Candidate | Waiting reads (admission + fallback) | Warm-up read p99/p99.9/max ms | Steady read p99/p99.9/max ms | Whole-run read p99/p99.9/max ms | Peak / mean WAL × plain |
| --- | --- | --- | --- | --- | --- |
| plain | 0 | 142/208/300 | 15.9/25.2/34.2 | 76.7/189/300 | 1.00 / 1.00 |
| option 1 | 0.19% (116 + 0) | 377/585/736 | 16.1/24.4/37.7 | 244/518/736 | 0.98 / 0.72 |
| option 2, 150% | 0.12% (0 + 72) | 162/258/325 | 16.0/25.2/33.4 | 78.2/230/325 | 0.94 / 0.69 |
| option 2, 200% | 0.21% (0 + 124) | 314/361/401 | 16.8/124/165 | 215/352/401 | 0.96 / 0.74 |
| option 2, 300% | 0.16% (0 + 94) | 480/602/684 | 98.4/273/305 | 318/573/684 | 0.95 / 0.73 |

Per run, waiting reads were:

| Candidate | Round 1 | Round 2 |
| --- | --- | --- |
| option 1 | 0.19% | 0.20% |
| 150% | 0.14% | 0.10% |
| 200% | 0.18% | 0.23% |
| 300% | 0.17% | 0.14% |

No run went below 0.10%.

### Closed loop (mean of 2 rounds)

| Candidate | Write ops/s (% of plain) | Waiting reads (admission + fallback) | Warm-up read p99 ms | Steady read p99/p99.9/max ms | Steady read p99 % of plain | Whole-run read p99/p99.9/max ms | Peak / mean WAL × plain |
| --- | --- | --- | --- | --- | --- | --- | --- |
| plain | 60.7 (100%) | 0 | 49.8 | 12.2/20.4/27.0 | 100% | 17.8/88.1/135 | 1.00 / 1.00 |
| option 1 | 57.5 (94.7%) | 0.37% (134 + 0) | 156 | 14.9/34.2/52.2 | 123% | 85.9/217/297 | 0.96 / 0.70 |
| option 2, 150% | 58.3 (96.1%) | 0.49% (0 + 178) | 75.5 | 17.6/57.5/76.3 | 144% | 29.8/128/217 | 0.98 / 0.76 |
| option 2, 200% | 57.5 (94.7%) | 0.38% (0 + 138) | 122 | 16.8/26.7/51.1 | 138% | 39.2/187/267 | 0.94 / 0.69 |
| option 2, 300% | 57.7 (95.2%) | 0.30% (0 + 106) | 47.3 | 17.4/27.3/38.9 | 142% | 22.3/81.0/151 | 0.98 / 0.70 |

Per-run throughput as a percentage of the same round's plain:

| Candidate | Round 1 | Round 2 |
| --- | --- | --- |
| option 1 | 103% | 87% |
| 150% | 100% | 92% |
| 200% | 97% | 92% |
| 300% | 97% | 93% |

The round means sit at the 95% line. Two rounds cannot separate the
candidates' throughput.

### Against the targets

| Target | Option 1 | Option 2 (best threshold per metric) | Met? |
| --- | --- | --- | --- |
| Waiting reads < 0.1% | 0.19% fixed / 0.37% closed | 0.12% fixed (150%) / 0.30% closed (300%) | No |
| Steady read p99 within 10% of plain | fixed 101%, closed 123% | fixed 100% (150%), closed 138–144% | Fixed rate only |
| Write throughput ≥ 95% of plain | 94.7% (closed) | 94.7–96.1% | Borderline for both |
| Peak WAL ≤ 1.25× plain | 0.96–0.98× | 0.94–0.98× | Yes |
| No added commit fsyncs | fsyncs within ±5% of plain | same | Yes |

### Noise, warm-up and steady state

- **Stalls.** Machine-level stalls of 1.5–2 s appear at random times. In
  round 2, plain's own steady-state write p99 was 1.66 s. Some runs
  therefore have a bad steady-state window: the 300% runs in round 1, at
  182 ms, and the 200% runs in round 2, at 224 ms p99.9. Those runs
  inflate the means.
- **Steady-state read p99 per run** at the fixed rate is 14.3–18.6 ms for
  every candidate, excluding those two runs; plain measures 14.8–17.0 ms.
  The fixed-rate steady-state read tail is native for all candidates.
- **Closed loop.** Steady-state read p99 is 14.9–17.6 ms for the CWAL
  candidates, against 12.2 ms for plain, so the 10% target is missed.
  Option 2's fallback path is not faster than option 1's admission path.
- **Warm-up spikes** differ between runs of the same candidate by up to
  20× (option 2 at 150%: 17 ms and 306 ms), so they are not attributable
  to a candidate.
- **Whole-run results** are kept in `summary.md`.

### Filesystems (ext4, XFS)

Setup:

- Closed loop, 40 s (15 s warm-up), one round.
- The ext4 and XFS filesystems are 3 GB loop images stored on the btrfs
  disk, so every fsync also passes through btrfs. Absolute throughput is
  about half of native btrfs (about 30 against 58 ops/s). Only the
  differences within one filesystem are meaningful.

| Run | Write ops/s (% of plain) | Write p99 ms (whole/steady) | Steady read p99 ms | Waiting reads | WAL extension writes | WAL truncations | Truncate time total | fsyncs | Disk MB | Peak / mean WAL MB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| ext4 plain | 29.2 (100%) | 170/116 | 13.0 | 0 | 10,113 | 5 | 12.5 ms | 3,678 | 194 | 19.9 / 14.8 |
| ext4 option 1 | 30.0 (103%) | 153/281 | 16.1 | 0.40% | 42,138 | 22 | 27.4 ms | 3,795 | 203 | 19.5 / 13.2 |
| ext4 option 2, 150% | 27.4 (94%) | 203/254 | 16.4 | 0.13% | 48,209 | 25 | 33.8 ms | 3,508 | 205 | 18.7 / 12.6 |
| XFS plain | 30.4 (100%) | 195/91 | 14.8 | 0 | 10,109 | 5 | 11.0 ms | 3,923 | 173 | 19.9 / 15.3 |
| XFS option 1 | 29.9 (98%) | 166/110 | 18.6 | 0.39% | 42,942 | 22 | 22.6 ms | 3,779 | 182 | 19.5 / 12.2 |
| XFS option 2, 150% | 28.7 (94%) | 199/250 | 15.6 | 0.15% | 48,436 | 26 | 28.5 ms | 3,643 | 176 | 18.3 / 11.5 |

On btrfs, the closed-loop rounds measured:

| Candidate | WAL extension writes | WAL truncations | Truncate time total |
| --- | --- | --- | --- |
| plain | 10,144 | 5 | 11–24 ms |
| option 1 | 111,032 | 56.5 | 91–104 ms |
| option 2, 150% | 100,756 | 50.5 | 87–96 ms |

The btrfs runs make about twice as many writes per run, which explains
part of the difference in counts.

Allocation overhead:

- **Plain** extends the WAL only while it first grows to its steady size,
  about 10,100 writes in every run, and then reuses the file.
- **Resets** make the WAL regrow after each truncation:
  - on ext4 and XFS, 4.2–4.8× the extension writes and 4.4–5.2× the
    truncations of plain;
  - on btrfs, about 11×.
- **Truncate cost.** A truncate costs about 1 ms on all three
  filesystems. The total is 23–34 ms per 40 s run on ext4/XFS, against
  11–12 ms for plain.
- **fsyncs** track write throughput, at −7% to +3% of plain.
- **Disk writes** rise by 2–6%.
- **Throughput** is 94–103% of plain in a single round. Steady-state write
  p99 is 2–3× plain on ext4 for both reset variants, and on XFS for
  option 2. One round cannot tell whether that comes from regrowth or from
  the machine-level stalls seen on btrfs.
- **Caveat.** Allocation on these loop images is cheap because the backing
  btrfs file is already allocated. A bare-device run is needed before
  drawing conclusions about native ext4 and XFS.

## R6 false-refusal risk

**Mechanism.** R6 (`tornPageCheckpointed`) refuses recovery of a torn
cross-file commit when both of these hold for a page of the torn commit:

- the page has no earlier frame in its member's current WAL generation;
- the database file already holds exactly the torn frame's content.

That combination means the torn commit may already have been
checkpointed, so it cannot be rolled back. A false refusal happens when
the content matches because the commit rewrote the page with identical
bytes, not because of a checkpoint. A refusal fails safe: recovery stops
and needs salvage. No data is lost or mixed.

**What resets change.** The reset in option 1 and option 2 runs only on a
WAL that is already fully copied, which SQLite would restart at that
member's next frame anyway. The generation boundary therefore falls at
the same commit as a native restart, and the earlier-frame set that R6
reads is identical. Resets do not make a page more likely to lack an
earlier frame within a generation.

What changes is how many generations there are. Restarts that readers
used to refuse now succeed, through a reset or an admitted window.
Generations per run, counting successful native restarts (from the
restart trace) plus resets done:

| Run | plain | option 1 | option 2 (150–300%) |
| --- | --- | --- | --- |
| Fixed rate, 75 s | 48 | 55 (+15%) | 54.5–55 (+14–15%) |
| Closed loop, 45 s | 60 | 65 (+8%) | 64.5–65 (+8%) |
| Option 1 runs of 2026-11-28, closed loop, 60 s | 85 | 93 (+9%) | – |
| Current CWAL in the same 2026-11-28 runs | – | 83 (−2%) | – |

For a fixed rate of identical-content rewrites, the exposure scales with
the number of first-in-generation page writes, which is at most
proportional to the number of generations. So for a given crash, the R6
false-refusal risk is 8–15% higher than with plain SQLite. Against current
CWAL it is about 12% higher (93 against 83 generations in the
2026-11-28 runs; current CWAL was not rerun today).

**Not measured.** Absolute probabilities. These depend on the
application's rate of identical-content page rewrites, and no crash
injection with identical rewrites was run. Option 2 does not reduce the
exposure, because admitted windows still restart the WAL.

## Correctness

- **Torture subset** with resets and pressure admission (`CWAL_RESET=pending
  CWAL_PRESSURE_PCT=200`, autocheckpoint 8):
  - suites: concurrent snapshots, N-file readers, writer chain restarts,
    checkpoint-counter pause points;
  - `--files 2 3 8`, 4 minutes;
  - result: `RESULT PASS`, with 0 mixed reads, 0 broken reads and
    0 checkpoint violations.
  - Admitted windows showed up there too, as more `snapshot_waits` than
    `admission_waits` in the N-file reader rows.
- **Why the subset suffices.** Admitting readers to a window with a
  pending restart is the pre-selective-admission behavior. The full crash
  and power-loss suites already covered it before `4fd84ed`, and covered
  option 1's resets in the run of 2026-11-28. The writer's crash paths are
  unchanged by option 2. The full crash and power-loss suites were not
  rerun for option 2, because of the 1-hour cap.
- **Zig suites.** `zig build test-cwal -Dexperimental-cwal`: test-cwal
  18 pass, 3 skip; test-cwal-hooks 21 pass. The full gate,
  `zig build test -Dexperimental-cwal`, passed: 105 pass. The gate
  without CWAL was not rerun.

## Conclusion and next step

- Option 2 as specified does not deliver: it trades admission waits for
  fallback waits. Keep option 1 as the fallback candidate, and keep current
  CWAL as the reference.
- The restart traces point to what would make admitted windows
  wait-free: stop the restart from happening inside an admitted window.
  For example, the writer could hold a snapshot read mark (a mark above 0)
  on that member from before the window until it ends. The restart would
  then be refused deterministically, the WAL would grow until the
  pressure threshold, and no reader would fail its snapshot open.
- That uses only public SQLite APIs. It needs an extra read connection, or
  a snapshot-opened read transaction on the writer, and its own crash and
  checkpoint-counter review. It was not attempted within this hour.
