# Summary: rollback-journal baseline at 8825083

Mixed scenario, five files, btrfs, `synchronous=FULL`, writer at 7.86 ops/s
(half the journal mode's 15.7 ops/s maximum), 8 readers × 50 reads/s, 30 s,
3 repetitions. All 9 runs passed `wcheck`. Values are the median of the three
repetitions, with the range in parentheses. Source: `raw/driver-rep*.log`.

## Maximum writer rate (calibration, 8 readers, one 3 s run each)

| plain WAL | rollback journal | CWAL |
|---:|---:|---:|
| 52.7 ops/s | 15.7 ops/s | 55.2 ops/s |

## Cost per writer operation (stable across repetitions)

| Metric | plain WAL | rollback journal | CWAL |
|---|---:|---:|---:|
| fsyncs per writer op | 3.25 (3.25–3.25) | 10.06 (10.06–10.07) | 3.22 (3.22–3.22) |
| disk write amplification | 13.19 (13.09–13.39) | 39.76 (39.57–39.84) | 13.58 (13.44–13.75) |
| `write()` amplification | 4.98 | 6.55 (6.55–6.58) | 5.45 |
| CPU s per run | 15.41 (14.45–15.63) | 21.47 (21.30–21.61) | 15.45 (14.95–15.84) |
| peak WAL | 8.7 MB | — | 9.9 MB |

## Latency

| Metric | plain WAL | rollback journal | CWAL |
|---|---:|---:|---:|
| write p50 | 46.7 ms (39.3–53.0) | 84.9 ms (80.7–95.4) | 42.5 ms (34.1–64.5) |
| read p50 | 0.41 ms (0.41–0.42) | 37.2 ms (37.2–48.8) | 0.41 ms (0.39–0.42) |
| read retries per run | 0 | 20,994 (20,991–23,301) | 0 |
| write p99, last third | 91 ms (86–95) | 278 ms (143–790) | 80 ms (72–99) |
| read p99, last third | 13.4 ms (13.2–14.4) | 324 ms (170–1,524) | 14.5 ms (13.4–15.8) |
| write p99, whole run | 1,661 ms (195–1,661) | 1,929 ms (1,762–2,517) | 1,661 ms (129–1,762) |
| read p99, whole run | 1,191 ms (17–1,325) | 2,517 ms (2,064–2,919) | 1,191 ms (36–1,795) |

Whole-run p99 values of 1–2 s in the WAL modes come from a stall in the
first third of a run (each run starts from a fresh 105 MB copy); they occur
in 2 of 3 runs of each WAL mode, in any position of the mode order. The last
third shows the steady state.

## Observations

- The rollback journal costs about 3.1× the fsyncs and 3.0× the disk writes
  of either WAL mode per writer operation, and its maximum writer rate is
  0.30× plain WAL's (CWAL: 1.05×).
- Journal readers wait for the writer: read p50 37 ms against 0.41 ms, and
  about 21,000 busy retries per 30 s run. In repetition 2 the journal mode
  fell behind its offered load (232 of 236 writer ops; readers completed
  1,359–1,403 of 1,500 offered reads).
- CWAL matches plain WAL within run-to-run variation on fsyncs, CPU, read
  latency and steady-state tails, and keeps cross-file atomicity, which plain
  WAL lacks.
