# T8 option 3 qualification: guard lifetime, torture, cap, long readers, member count

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- **Base commit** `1db198f` (option 3 committed), plus the uncommitted
  changes in `source.patch` (`git diff` at the time of the runs;
  `environment.txt`). Every switch is hooks-only (`-Dtest-hooks=true`), so
  production builds are unchanged.
  - Guard lifetime fix. The writer's guard is released:
    - when the writer releases its shared read lock on a member's WAL
      outside commit phase one and the write lock;
    - at the writer's own checkpoint;
    - after a commit that wrote nothing;
    - after VACUUM.
  - New unit tests: lifecycle, restart prevention, and writer death.
  - Harness changes:
    - `wrun`/`workload.py` take `--long-readers N --hold-ms M --gap-ms G`:
      extra readers that hold each snapshot M ms and pause G ms, kept out of
      the read statistics;
    - new `nbench` command: an N-member set, 2..31 files.
- **Mutation check** (`mutate.sh`, `mutate.py`, output `mutate.out` and
  `mutate-*.log`): each of 8 mutations of the guard lifetime and guard logic
  must make `zig build test-cwal -Dexperimental-cwal` fail. The first line of
  `mutate.out` is the unmutated baseline.
- **Torture** (`torture.sh`, debug hooks build `zig-out-int-dbg`, settings
  `CWAL_GUARD=on CWAL_TORTURE_AUTOCKPT=8 CWAL_RESET=off`, so every
  autocheckpoint that finds a member fully copied takes the guard):
  - `torture-allevents.out`: `allevents` with `recchain` for 3 and 8 files
    (`--allcap 1000`), then the metadata power-loss matrix.
  - `torture-powerloss-ioerr.out`: `powerloss` and `ioerr`. The 1200 s
    timeout stopped it during power loss in recovery (`B exit=124`), after
    both power-loss matrices (plain control and cwal) had completed.
  - `torture-ioerr.out`: `ioerr` alone (C).
  - `torture-powerloss-cwal.out`: `powerloss-cwal.py` (D), the cwal half of
    the `powerloss` suite, unchanged, including power loss in recovery.
- **Benchmarks**, on `zig build -Doptimize=ReleaseFast -Dimpl=integrated
  -Dtest-hooks=true -p zig-out-int-hooks`, on btrfs:
  - `cap.sh` (`cap.out`, `long-*`): mixed workload, closed loop 60 s
    (warm-up 15 s), 16 readers × 50/s, plus 2 long readers each holding
    every snapshot 5 s, back to back. Run with `run.sh`.
  - `cap-gap.sh` (`cap-gap.out`, `gap-*`): as above with 1 long reader
    holding 3 s, then pausing 2 s.
  - `nbench.sh` (`nbench.out`, `nbench/r{1,2}-n{16,31}-{plain,opt1,guard}`):
    - 16 and 31 members, closed-loop writer, 16 readers × 50/s;
    - autocheckpoint 200, 30 s;
    - two interleaved rounds.
  - `nbench-stress.sh` (`nbench-stress.out`, `nbench/r1-n*-{roff,rguard}`):
    `CWAL_RESET=off`, guard off against on (uncapped). Every fully copied
    member is guarded.
  - `nbench-busy.sh` (`nbench-busy.out`, `nbench/r1-n*-{bopt1,bg200,bginf}`):
    the candidate configuration with readers back to back, so resets are
    refused often.
  - `fs-bench.sh`: prepared for ext4 and XFS, **not run**, because the loop
    images were not mounted.
- **Tables:** `summary.md`, produced by `python3 summarize.py > summary.md`.
- **Report:** `notes/cwal-t8-guard-qualification.md`.

| Label | Mode | Environment |
| --- | --- | --- |
| plain | plain | – |
| opt1, bopt1 | cwal | `CWAL_RESET=pending` (option 1) |
| g200, guard, bg200 | cwal | `CWAL_RESET=pending CWAL_GUARD=on` (cap 200%, the default) |
| ginf, bginf | cwal | `CWAL_RESET=pending CWAL_GUARD=on CWAL_GUARD_MAX_PCT=1000000` (no cap) |
| roff | cwal | `CWAL_RESET=off` |
| rguard | cwal | `CWAL_RESET=off CWAL_GUARD=on CWAL_GUARD_MAX_PCT=1000000` |
