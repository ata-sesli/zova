# Prepared transactions on a replication source (#418, G10)

How long an ordinary commit, a prepare and a resolution take until a standby
has them durably and the source has recorded the acknowledgement. Measured on
2026-12-16 with `src/replicated_prepare_benchmark.zig` at commit 438e841. The
unchanged output of both modes is in
[replicated_prepare_418_raw.txt](replicated_prepare_418_raw.txt).

## Limits

Approved by the project owner on 2026-12-16. All are ratios of p50 values.

| Guard | Limit | Measured |
|---|---|---|
| Local prepare, replication on / off | at most 1.15x | 0.97x |
| Local resolution, replication on / off | at most 1.15x | 1.02x |
| Confirmed prepare / ordinary commit, cut interval 1 ms | at most 1.50x | 1.13x |
| Confirmed resolution / ordinary commit, cut interval 1 ms | at most 2.50x | 2.13x |
| Confirmed prepare / ordinary commit, cut interval 50 ms | at most 1.25x | 0.82x |
| Confirmed resolution / ordinary commit, cut interval 50 ms | at most 1.25x | 1.05x |

"Confirmed" is the acknowledged point below, for both sides of the ratio.

These limits are empirically calibrated regression guards. They were chosen
after seeing the results. They are not latency guarantees for applications,
and they are not independently established performance targets.

Rules for a later comparison:

- Use an equivalent workload and equivalent durability settings.
- Take controlled, interleaved measurements of the baseline and the candidate.
- The limits are not relaxed without the project owner's approval.

p99 is reported without a limit: it varied too much between passes.

## What was not measured

- **No network.** Transport is a copy in memory.
- **No separate standby disk.** Source and standby share one disk, so their
  syncs compete.
- The operations run one after the other from one writer, each right after the
  previous acknowledgement. Where an operation falls within the cut interval
  is therefore not random, and concurrent writers are not covered.
- The follower polls for the next envelope every 0.5 ms. That delay is
  included from the cut on.

## Configuration

| | |
|---|---|
| Commit, build | 438e841, ReleaseFast, Zig 0.17.0 |
| Set | CWAL, one member (main), table of 1,000 rows, one row updated per transaction |
| Operations and passes | 300 of each operation per pass, 5 passes, a fresh set for each pass and cut interval |
| Cut intervals | 1 ms and 50 ms (the default), alternating within each pass |
| Durability | The defaults (`synchronous=FULL`), every sync issued to the disk |
| Processor, memory | Intel Core i7-6700HQ (4 cores, 8 threads), `powersave` governor, 11 GiB |
| Disk | KIOXIA EXCERIA SATA SSD, btrfs (`compress=zstd:1`, `discard=async`) |
| System | Linux 7.2.15, x86-64 |
| Load average (1 min) | 0.90 at the start, 1.42 to 2.55 during the run, 1.49 at the end |
| Other work | No Zig, Cargo or rustc process in any one-minute sample; background services used about 10% of one core |

The end-to-end mode ran from 09:59 to 10:09 and the component mode until 10:17.

```sh
zig build bench-replicated-prepare -Doptimize=ReleaseFast -- <dir> 300 5 end-to-end
zig build bench-replicated-prepare -Doptimize=ReleaseFast -- <dir> 300 5 components
```

## Results

Milliseconds. Each value is the median over the five passes of that pass's p50
or p99. The variation in parentheses is the largest pass minus the smallest.
The benchmark prints only these two figures; the values of the single passes
were not kept.

### End to end

Time from the start of the operation until:

- **returned**: the call returned; durable on the source only;
- **cut**: the envelope that its token names was readable;
- **received**: that envelope was durable on the standby;
- **acknowledged**: the source had recorded the standby's acknowledgement.

Cut interval 1 ms:

| Operation | Point | p50 | p99 |
|---|---|---|---|
| Ordinary commit | returned | 4.0 (0.0) | 27.9 (16.5) |
| Ordinary commit | cut | 28.8 (0.5) | 86.4 (38.4) |
| Ordinary commit | received | 32.6 (0.7) | 106.0 (31.5) |
| Ordinary commit | acknowledged | 36.4 (0.8) | 123.5 (39.3) |
| Prepare | returned | 24.3 (2.3) | 97.6 (38.1) |
| Prepare | cut | 33.1 (2.2) | 133.2 (95.0) |
| Prepare | received | 36.9 (1.8) | 157.5 (103.6) |
| Prepare | acknowledged | 41.1 (2.5) | 174.4 (91.7) |
| Resolution | returned | 11.7 (0.5) | 52.8 (17.0) |
| Resolution | cut | 69.7 (8.8) | 229.3 (75.4) |
| Resolution | received | 73.4 (8.7) | 247.4 (58.1) |
| Resolution | acknowledged | 77.4 (8.7) | 260.5 (56.8) |

Cut interval 50 ms:

| Operation | Point | p50 | p99 |
|---|---|---|---|
| Ordinary commit | returned | 4.1 (0.2) | 25.6 (6.5) |
| Ordinary commit | cut | 63.4 (0.8) | 107.3 (25.7) |
| Ordinary commit | received | 67.3 (0.8) | 130.6 (14.8) |
| Ordinary commit | acknowledged | 70.8 (0.8) | 137.5 (20.6) |
| Prepare | returned | 24.9 (2.4) | 95.1 (61.5) |
| Prepare | cut | 50.6 (0.5) | 124.1 (90.8) |
| Prepare | received | 54.7 (0.7) | 131.2 (176.9) |
| Prepare | acknowledged | 58.3 (0.8) | 141.5 (166.2) |
| Resolution | returned | 11.2 (0.2) | 48.4 (18.1) |
| Resolution | cut | 66.7 (0.5) | 233.2 (90.9) |
| Resolution | received | 70.5 (0.7) | 244.5 (90.2) |
| Resolution | acknowledged | 74.0 (1.0) | 253.6 (107.9) |

### Components

`prepare` and `resolve` are the local calls without a running producer, with
replication off and on. `schedule` is the time from a prepare's return to its
durable cut, with a producer at a cut interval of 1 ms. `cut_*` is one cut
with no change, with one new prepare, and with one resolution.

| Metric | p50 | p99 |
|---|---|---|
| `prepare_off` | 23.3 (0.8) | 49.1 (163.0) |
| `resolve_off` | 9.4 (0.5) | 27.6 (17.9) |
| `prepare_on` | 22.6 (4.0) | 53.0 (133.8) |
| `resolve_on` | 9.5 (0.3) | 26.2 (15.9) |
| `schedule` | 30.1 (3.4) | 125.1 (59.5) |
| `cut_empty` | 20.5 (3.9) | 45.5 (9.4) |
| `cut_prepared` | 10.1 (0.2) | 27.5 (1.2) |
| `cut_resolved` | 29.9 (0.9) | 89.8 (7.8) |

## Reading

- Replication adds no measurable cost to the local calls while no producer
  runs: the differences are smaller than the variation between passes.
- With a producer and a standby on the same disk, a prepare and a resolution
  return about 2 ms later (p50).
- Receiving and acknowledging take about 4 ms each, for every operation.
- The 50 ms interval adds 34 ms to a confirmed commit and 17 ms to a confirmed
  prepare. For a resolution the difference is within the variation.
- A resolution takes longest to confirm. At 1 ms its cut is readable 58 ms
  after the call returns, while one cut with a resolution takes 30 ms.
  **Unconfirmed explanation:** the resolution often waits for a cut that is
  already running and then needs the next one. This was not investigated.
