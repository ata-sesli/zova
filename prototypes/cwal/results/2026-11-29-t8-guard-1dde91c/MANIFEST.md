# T8 option 3: writer-owned protective snapshot read marks

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- **Base commit** `1dde91c` (options 1 and 2 committed), plus the
  uncommitted option 3 experiment (`source.patch`, `git diff` at the time of
  the runs; `environment.txt`). Every switch is hooks-only
  (`-Dtest-hooks=true`). Production builds are unchanged.
  - `CWAL_GUARD=on`, combined with `CWAL_RESET=pending` (option 1).
    1. Before a write, the non-blocking reset runs first.
    2. If a member other than main still has its restart pending, the writer
       opens a read transaction on its own reader connection (the guard,
       opened once) and calls `sqlite3_snapshot_open` on that member at the
       writer's current WAL header. The snapshot takes read mark 1..4, so
       SQLite cannot restart that WAL.
    3. `startPublication` does not ask readers to wait for a guarded member.
    4. The guard's transaction ends after phase two of the commit, on
       rollback, at the next autocheckpoint, or when the connection closes.
  - `CWAL_GUARD_MAX_PCT=N` (default 200): a member whose WAL holds at least
    N% of the autocheckpoint size is not guarded and falls back to selective
    admission.
  - Counters (`guard` line): acquires, members guarded, failures, capped,
    windows that skipped a guarded member, releases, guard connection opens,
    acquisition and release time.
- **Torture** (`torture.sh`, debug hooks build `zig-out-int-dbg`,
  `CWAL_GUARD=on CWAL_TORTURE_AUTOCKPT=8`):
  - `torture-guard-nfiles.out`: suite `nfiles`, `CWAL_RESET=off`. It ran
    first; the run was then paused by request, so `torture.sh` resumes
    without it.
  - `torture-guard-noreset.out`: suites `guardcrash` (new: crash and power
    loss at every `guard-begin`, `guard-acquired`, `guard-release`,
    `guard-released` event, uncapped), `allevents` (`--allcap 1000`) and
    `ckptpoints`, `CWAL_RESET=off`, so every autocheckpoint with a fully
    copied member takes the guard. The 900 s timeout stopped it during the
    final metadata power-loss matrix (`A exit=124`); every suite before it
    completed with 0 failures.
  - `torture-guard-pending.out`: suites `readers`, `nreaders`, `nrestart`,
    `ckptpoints` with `CWAL_RESET=pending`. `RESULT PASS`.
- **Benchmark**: `bench.sh` runs `run.sh` with the spec files on
  `zig build -Doptimize=ReleaseFast -Dimpl=integrated -Dtest-hooks=true -p
  zig-out-int-hooks`.
  - Settings: mixed scenario, 16 readers × 50 reads/s, autocheckpoint 1000,
    no harness checkpoints, 15 s interval reports, `--check`.
  - Interleaved rounds: round 1 fixed rate, round 1 closed loop, round 2
    fixed rate (reverse order), round 2 closed loop (reverse order).
  - Fixed rate: writer at 30 ops/s for 75 s, warm-up 30 s. Closed loop:
    45 s, warm-up 15 s. Driver output is in `bench.out`.
- **Warm-up probe** (`probe-warmup.txt`, logs in `probe-warmup/`): fixed
  rate, 20 s, 1 s intervals, opt1 and guard alternating, to locate the slow
  reads of the first 15 s interval.
- **Tables:** `summary.md`, produced by `python3 summarize.py > summary.md`.
- **Report:** `notes/cwal-t8-guard.md`.

| Run directories | Mode | Environment |
| --- | --- | --- |
| r*-plain | plain | – |
| r*-opt1 | cwal | `CWAL_RESET=pending` (option 1) |
| r*-g200 | cwal | `CWAL_RESET=pending CWAL_GUARD=on CWAL_GUARD_MAX_PCT=200` |
| r*-ginf | cwal | `CWAL_RESET=pending CWAL_GUARD=on CWAL_GUARD_MAX_PCT=1000000` (no cap) |
