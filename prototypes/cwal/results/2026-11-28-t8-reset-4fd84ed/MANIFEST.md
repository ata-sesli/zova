# T8 option 1: non-blocking pre-publication WAL resets

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- **Base commit** `4fd84ed`, plus the uncommitted experiment
  (`source.patch`, `git diff` at the time of the runs; `environment.txt`).
  Every switch is hooks-only (`-Dtest-hooks=true`). Production builds are
  unchanged.
  - `CWAL_ADMISSION=off` disables selective reader admission. This gives
    begin-time autocheckpoint without admission.
  - `CWAL_RESET=pending`: PASSIVE at the autocheckpoint threshold as before,
    then, for each member other than main whose WAL is fully copied
    (restart pending), call `Conn.resetWal`.
  - `CWAL_RESET=replace`: call `Conn.resetWal` instead of PASSIVE, at the
    threshold or when a restart is pending.
  - `CWAL_RESET_MAIN=1` also resets main. Not used in these runs.
  - `Conn.resetWal` saves `PRAGMA busy_timeout` and clears the busy handler
    with `sqlite3_busy_timeout(db, 0)`. It runs
    `sqlite3_wal_checkpoint_v2(..., SQLITE_CHECKPOINT_TRUNCATE, ...)` and
    restores the saved timeout. It counts each outcome:
    - done: OK, log 0;
    - busy_marks: BUSY after a full copy, so a reader holds a read mark;
    - busy_copy: BUSY before the copy finished;
    - failed: any other result.
  - VFS counters record WAL writes past the end of the file (allocation)
    and WAL truncations.
- **torture-reset-pending.out**: crash and power-loss torture with resets
  on. Command:

      CWAL_BIN=zig-out-int-dbg/bin/cwal CWAL_RESET=pending CWAL_TORTURE_AUTOCKPT=8 \
        torture.py --jobs 8 --work ~/cwal-t8/torture --files 2 3 8 \
        --only crash recovery powerloss ckptkill ckptpoints ckptreset allevents nfiles nrestart readers nreaders ioerr recchain

  It ends `RESULT PASS`. `CWAL_TORTURE_AUTOCKPT=8` runs
  `Conn.autoCheckpoint` with threshold 8 before every writer round, so
  resets and the `reset-begin`/`reset-end` fault events happen during the
  crash runs.
- **Benchmark**: `run.sh <out> label:mode:rate:ENV=V ...` on
  `zig build -Doptimize=ReleaseFast -Dimpl=integrated -Dtest-hooks=true -p
  zig-out-int-hooks`.
  - Settings: mixed scenario, 16 readers × 50 reads/s, autocheckpoint 1000
    frames, no harness checkpoints, `--check`.
  - Fixed-rate runs: `DURATION=120 run.sh . $(cat specs-fixed.txt)`, writer
    at 30 ops/s.
  - Closed-loop runs: `DURATION=60 run.sh . $(cat specs-closed.txt)`,
    writer unthrottled.
  - One round, sequential. Driver output is in `bench.out`.
- **Tables:** `summary-fixed.md` and `summary-closed.md`, produced by
  `../../t8_summary.py --reset label=<log> ...`.
- **Report:** `notes/cwal-t8-reset.md`.

| Run directory | Mode | Writer rate | Environment |
| --- | --- | --- | --- |
| f-plain, c-plain | plain | 30 / closed | – |
| f-noadm, c-noadm | cwal | 30 / closed | `CWAL_ADMISSION=off` |
| f-current, c-current | cwal | 30 / closed | – (reference) |
| f-reset, c-reset | cwal | 30 / closed | `CWAL_RESET=pending` |
| f-replace, c-replace | cwal | 30 / closed | `CWAL_RESET=replace` |
