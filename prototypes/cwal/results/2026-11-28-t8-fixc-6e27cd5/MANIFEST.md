# T8 step 5: the step 2 comparison with fix C (deferred checkpoint retry)

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- Base commit `6e27cd5` plus fix C, uncommitted at run time: `Conn.retryCheckpoints`
  (`src/cwal/cwal.zig`) runs one more PASSIVE checkpoint of each member whose
  last checkpoint stopped short, before the writer's next transaction. The
  workload writer calls it before each transaction. Binary
  `zig build -Doptimize=ReleaseFast -Dimpl=integrated -p zig-out-int` (no test hooks).
- Command and conditions as in `../2026-11-28-t8-e57480d/`.
- Files: `workload.out`, `mixed-<mode>-r16.log`, `.check`, `summary.txt`.

| | plain WAL | CWAL + fix C | CWAL before (step 2 / step 3) |
| --- | --- | --- | --- |
| Harness checkpoint runs reaching the WAL end on every member | 133 / 180 (74%) | 68 / 180 (38%) | 44% / 38% |
| WAL size, final third (MB) | 13.0–20.5 | 32.7–51.9 | 41.9–45.1 / 46.9–50.7 |
| Runs preceded by a WAL restart, main | 132 | 138 | 79 / 67 |
| ...member 1 / 3 (large members) | 177 / 178 | 147 / 144 | 113 / 144; 115 / 150 |
| Max frames, member 1 / 3 | 2,115 / 2,023 | 5,865 / 5,018 | 5,216 / 3,228; 4,564 / 4,949 |
| Checkpoint retries | 0 | 170 (every short checkpoint) | – |
| Write p50 / p99 (ms) | 12.5 / 2,030 | 17.6 / 2,315 | 11.1 / 2,181 / 2,030 |
| Read p95 / p99 (ms) | 12.7 / 21.8 | 13.5 / 24.9 | 12.7 / 22.3 / 24.4 |
| Snapshot opens that waited for the window | 0 | 3,100 | not counted |
| Reader wait for windows, total (s) | 0 | 54.4 | 43.9 / 47.4 |
| `wcheck` | ok | ok | ok |

The harness checkpoint still runs right after the window closes, so its
completion share is not expected to change. The retry's own outcome is not
sampled; the restart counts show its effect.

Fix C does not meet the acceptance bound: CWAL's WAL stays at 1.6–2.5 times
plain's, against at most 1.25. Main now restarts as often as plain does.
The large members restart less often than plain and still reach about
2.5 times plain's frame count.
