# T8 option 3: WAL allocation overhead on ext4 and XFS

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- **Build:** commit `aeb99f0`, unchanged: `zig build -Doptimize=ReleaseFast
  -Dimpl=integrated -Dtest-hooks=true -p zig-out-int-hooks`, built before
  the runs. Every switch is hooks-only, so production builds are unchanged.
- **Filesystems:** ext4 and XFS loop images on the btrfs disk, mounted by
  `~/cwal-t8/fsimg/mount.sh` at `/run/media/root/cwal{ext4,xfs}`.
  `/run/media/root` was given `o+x` for the runs; restore it with
  `sudo chmod o-x /run/media/root`.
- **Workload:** `run.sh` and `summarize.py` copied from
  `../2026-11-29-t8-guard-qual-1db198f/`, the mixed workload, closed loop
  40 s, warm-up 15 s, 16 readers × 50/s, autocheckpoint 1000.
  - `fs-bench.sh` (`fs-bench.out`, `{ext4,xfs}-{plain,opt1,ginf}`): round
    1, in the order plain, option 1, guard.
  - `fs-bench-r2.sh` (`fs-bench-r2.out`, `{ext4,xfs}-r2-*`): round 2, in
    the reverse order.
- **Tables:** `summary.md`, produced by `python3 summarize.py > summary.md`
  (only the Filesystems section applies here).
- **Report:** `notes/cwal-t8-guard-qualification.md`, section "Follow-up
  after aeb99f0".

| Label | Mode | Environment |
| --- | --- | --- |
| plain | plain | – |
| opt1 | cwal | `CWAL_RESET=pending` (option 1) |
| ginf | cwal | `CWAL_RESET=pending CWAL_GUARD=on CWAL_GUARD_MAX_PCT=1000000` (guard, no cap: the new default) |
