# T8: production selective admission and begin-time autocheckpoint

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- **Base commit** `6e27cd5`, plus the uncommitted implementation
  (`source.patch`, `git diff` at the time of the runs; `environment.txt`):
  - selective reader admission, always on (`SnapPage.restart_due`);
  - `cwal.Options.autocheckpoint` and `Conn.autoCheckpoint`, run on the
    writer before a statement that may start a transaction or write in
    autocommit mode (`Coordinator.begin_statement_write`); Zova CWAL sets
    use 1000;
  - fix C and the hooks-only `cwal.experiment` switches removed.
- **torture.out**: `CWAL_BIN=zig-out-int-dbg/bin/cwal torture.py --only
  readers survivors ckptrace nreaders longsnap readerkill ioerrreaders
  --files 2 3 4 8 16` (Debug, integrated, test hooks).
- **Benchmark**: `run.sh <out> label:mode:ckpt_every:autocheckpoint ...` on
  `zig build -Doptimize=ReleaseFast -Dimpl=integrated -Dtest-hooks=true -p
  zig-out-int-hooks`. Mixed scenario, 30 writer ops/s, 16 readers × 50
  reads/s, 300 s, no harness checkpoints (`--ckpt-every 0`), automatic
  checkpoint at 1000 frames (`--autocheckpoint 1000`: SQLite's own in plain
  mode, `Conn.autoCheckpoint` in CWAL mode). Two rounds, the second in
  reverse order.
- **Tables:** `../../t8_summary.py --table label=<log> ...`.
- **Report:** `notes/cwal-t8-candidates.md`, section "Implementation".

| Run directory | Mode | Harness ckpt every | Autocheckpoint |
| --- | --- | --- | --- |
| r1-plain-auto | plain | 0 | 1000 |
| r1-cwal-auto | cwal | 0 | 1000 |
| r2-cwal-auto | cwal | 0 | 1000 |
| r2-plain-auto | plain | 0 | 1000 |
