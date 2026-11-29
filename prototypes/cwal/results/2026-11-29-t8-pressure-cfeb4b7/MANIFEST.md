# T8 option 2: pressure-aware selective admission

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- **Base commit** `cfeb4b7` (option 1), plus the uncommitted option 2
  experiment (`source.patch`, `git diff` at the time of the runs;
  `environment.txt`). Every switch is hooks-only (`-Dtest-hooks=true`).
  Production builds are unchanged.
  - `CWAL_PRESSURE_PCT=N`, combined with `CWAL_RESET=pending`.
    - Before a write, the non-blocking reset (option 1) runs first.
    - If the reset is refused, the member's restart is still pending when
      the publication window opens. If the member's WAL holds fewer than
      N% of the autocheckpoint size (1000 frames), the window does not ask
      readers to wait: they open snapshots, as without selective
      admission.
    - At or above N%, the window uses selective admission.
  - Counters:
    - pressure decisions per pending restart (admitted, selective) and
      changes between them (switches);
    - reader waits by path, counted across connections: selective
      admission and failed snapshot opens (fallback).
  - Harness `phase` line: latency and waits before and after the warm-up
    (`CWAL_WARMUP_S`).
- **torture-pressure.out**: suites readers, nreaders, nrestart and
  ckptpoints, with `--files 2 3 8`. Command:

      CWAL_BIN=zig-out-int-dbg/bin/cwal CWAL_RESET=pending CWAL_PRESSURE_PCT=200 CWAL_TORTURE_AUTOCKPT=8 \
        torture.py --jobs 8 --work ~/cwal-t8/torture --files 2 3 8 --only readers nreaders nrestart ckptpoints

  It took 4 min and ended `RESULT PASS`.
- **Benchmark**: `bench.sh` runs `run.sh` with the spec files on
  `zig build -Doptimize=ReleaseFast -Dimpl=integrated -Dtest-hooks=true -p
  zig-out-int-hooks`.
  - Settings: mixed scenario, 16 readers × 50 reads/s, autocheckpoint 1000,
    no harness checkpoints, 15 s interval reports, `--check`.
  - The rounds are interleaved:
    1. round 1 fixed rate (`specs-r1f.txt`);
    2. round 1 closed loop (`specs-r1c.txt`);
    3. round 2 fixed rate, reverse order (`specs-r2f.txt`);
    4. round 2 closed loop, reverse order (`specs-r2c.txt`).
  - Fixed-rate runs: writer at 30 ops/s for 75 s, warm-up 30 s.
  - Closed-loop runs: 45 s, warm-up 15 s.
  - Driver output is in `bench.out`.
- **Filesystems**: `fs-bench.sh` runs `run-fs.sh` with the working directory
  on ext4 and on XFS.
  - Both filesystems are 3 GB loop images stored on the btrfs disk, so
    fsync also passes through btrfs.
  - Candidates: plain, option 1 and 150%, each closed-loop for 40 s with a
    15 s warm-up, one round.
  - Driver output is in `fs-bench.out`.
- **Tables:** `summary.md`, produced by `python3 summarize.py > summary.md`.
- **Report:** `notes/cwal-t8-pressure.md`.

| Run directories | Mode | Environment |
| --- | --- | --- |
| r1f-plain, r2f-plain, r1c-plain, r2c-plain, ext4-plain, xfs-plain | plain | – |
| r*-opt1, ext4-opt1, xfs-opt1 | cwal | `CWAL_RESET=pending` (option 1) |
| r*-p150, ext4-p150, xfs-p150 | cwal | `CWAL_RESET=pending CWAL_PRESSURE_PCT=150` |
| r*-p200 | cwal | `CWAL_RESET=pending CWAL_PRESSURE_PCT=200` |
| r*-p300 | cwal | `CWAL_RESET=pending CWAL_PRESSURE_PCT=300` |
