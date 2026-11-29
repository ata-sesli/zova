# T8 step 2: accelerated WAL-growth comparison on the integrated build

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- Commit `e57480d`; binary `zig build -Doptimize=ReleaseFast -Dimpl=integrated -p zig-out-int`
  (Zova's `src/cwal/cwal.zig`, no test hooks). Host and filesystem: `environment.txt`
  (8 CPUs, btrfs on `/home`; scratch sets in `~/cwal-t8`).
- Command:
  `./workload.py --bin zig-out-int/bin/cwal --dir ~/cwal-t8 --modes plain,cwal --scenarios mixed --rate 30 --readers 16 --read-rate 50 --duration 600 --report 30 --ckpt-samples --raw <this dir> --check`
  Same seeded set and writer stream in both modes; a PASSIVE checkpoint run of
  all five members every 100 writer ops (180 runs).
- Files: `workload.out` (driver output), `mixed-<mode>-r16.log` (raw `wrun`
  output with `interval` and per-member `ckpt` samples), `.check` (`wcheck`),
  `summary.txt` (`../../t8_summary.py` on the two logs).

| | plain WAL | CWAL |
| --- | --- | --- |
| Checkpoint runs reaching the WAL end on every member | 141 / 179 (79%) | 80 / 180 (44%) |
| WAL size, final third (MB) | 19.1–23.8 | 41.9–45.1 |
| Peak WAL (MB) | 23.8 | 49.2 (resources line) / 45.1 (interval) |
| RSS, final third (MB) | 110–123 | 111–119 |
| Open fds | 178, flat | 348, flat (CWAL sidecars per handle) |
| Write p50 / p99 (ms) | 10.6 / 1,896 | 11.1 / 2,181 |
| Read p50 / p99 (ms) | 0.27 / 21.8 | 0.27 / 22.3 |
| CPU (s) | 741 | 755 |
| Disk write amp | 14.1 | 14.7 |
| Snapshot reads | 0 | 142,803 of 480,020 (30%) |
| `wcheck` | ok | ok |

The gap the prototype showed is present on the integrated build: CWAL's WAL
levels at about twice plain's, and about half as many checkpoint runs reach
the WAL end. Per member, CWAL's main WAL gains ~207 frames per checkpoint run
against ~117 (commit marker pages); the two large members gain 3–6% more.
