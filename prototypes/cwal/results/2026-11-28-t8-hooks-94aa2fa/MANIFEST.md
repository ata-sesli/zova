# T8 step 3: what stops short checkpoints (test-hook build)

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- Base commit `94aa2fa` plus the `read_trace` instrumentation committed with
  these results (`src/cwal/cwal.zig`, hooks builds only; blocker output in
  `src/workload.zig`). Binary
  `zig build -Doptimize=ReleaseFast -Dimpl=integrated -Dtest-hooks=true -p zig-out-int-hooks`.
  Host and filesystem: `environment.txt` (btrfs on `/home`; scratch sets in `~/cwal-t8`).
- Command: as in `../2026-11-28-t8-e57480d/`, with `--bin zig-out-int-hooks/bin/cwal`.
  Mixed scenario, 30 writer ops/s, 16 readers x 50 reads/s, 600 s, PASSIVE
  checkpoint run of all five members every 100 writer ops (180 runs).
- Files: `workload.out`, `mixed-<mode>-r16.log` (raw `wrun` output), `.check`
  (`wcheck`), `summary.txt` (`../../t8_summary.py`).

## What the instrumentation records

The shm-lock hook observes every `xShmLock` call on the real lock result.

- It counts shared holders of each WAL read lock (marks 0..4) by kind:
  - `writer`: the writer connection;
  - `window_start`: a reader opening snapshots at the pre-window headers
    during a publication window;
  - `normal`: any other reader.
- While a connection holds the checkpoint lock, a BUSY exclusive attempt on
  read mark i>0 is recorded as that checkpoint's blocker, with the mark value
  and the holders at that moment. A checkpoint that returns `SQLITE_OK` short
  of the WAL end prints them on its `ckpt` line (`blk_*`).
- Outside a checkpoint, the exclusive attempt on marks 1..4 is SQLite's WAL
  restart. Refusals are classified the same way (`restarts` lines).
- `windows` gives the count and the duration of the publication windows.

## Results

| | plain WAL | CWAL |
| --- | --- | --- |
| Checkpoint runs reaching the WAL end on every member | 143 / 180 (79%) | 69 / 180 (38%) |
| WAL size, final third (MB) | 13.2–19.5 | 46.9–50.7 |
| Short member checkpoints (all stopped by a read mark) | 38 | 172 |
| ...blocking lock held by a window-start reader | 0 | 150 (87%) |
| ...held only by window-start readers | 0 | 136 (79%) |
| ...held by a normal reader | 38 | 36 |
| WAL restarts refused (window-start / normal) | 0 / 29 | 92 / 24 |
| Publication windows | – | 18,013; mean 10.3 ms, max 812 ms |
| Snapshot reads | 0 | 144,732 of 480,020 (30%) |
| `wcheck` | ok | ok |

Short CWAL checkpoints by member and by how far the blocking mark was from
the WAL end:

| Member, gap | Holder includes a window-start reader | Normal readers only |
| --- | --- | --- |
| 0 (main), 2 frames | 68 | 21 |
| 0 (main), 4 frames | 19 | – |
| 1, more than 5 frames | 46 | – |
| other | ~17 | ~1 |

This run's CWAL completion (38%) is below step 2's (44%); the plain run
matches step 2 (79%). The cause of the difference is not established: run
variance, or the hook build's extra lock-path work.
