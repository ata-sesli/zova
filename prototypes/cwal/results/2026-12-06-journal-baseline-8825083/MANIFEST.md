# Rollback-journal baseline: plain WAL, rollback journal and CWAL, 2026-12-06

Raw logs: `raw/` in this folder (not yet moved to an archive branch).

- Purpose: a retained comparison against SQLite's rollback journal, the
  other way to get atomic multi-file commits. The README's "Realistic
  workloads" and "Ten-minute runs" tables report such a comparison, but
  their logs were not kept.
- Source: `8825083` (integrated build I of the CWAL paper, Zova 1.6.0),
  checked out unmodified as a detached worktree. No patch.
- Build: in `prototypes/cwal` of that worktree,
  `zig build -j4 -Doptimize=ReleaseFast -Dimpl=integrated -p zig-out-int`
  with Zig 0.17.0. This is the build kind of the T8 run `../2026-11-28-t8-e57480d/`.
  Binary hash: `binaries/SHA256SUMS`.
- Host and filesystem: `environment.txt` (i7-6700HQ, 8 CPUs, 11 GiB, btrfs on
  a SATA SSD, Linux 7.2.15). Sets in `~/.cache/zova-journal-baseline/sets` on
  btrfs. The machine was otherwise idle (load average 0.98 at the start).
- Driver: `run.sh`, which runs `workload.py` from the same worktree three times:
  - scenario `mixed` only; 8 readers at 50 reads/s each; 30 s per run;
    `--report 5`; `--check` (`wcheck` after every run);
  - repetition 1 calibrates each mode's maximum writer rate (3 s each, closed
    loop, 8 readers) and runs the writer at half the slowest mode's maximum;
    repetitions 2 and 3 reuse that rate (`--rate 7.86`);
  - the mode order rotates: plain, journal, cwal / journal, cwal, plain /
    cwal, plain, journal;
  - `synchronous=FULL` in every mode. Journal mode is `journal_mode=DELETE` on
    all five files, so SQLite writes a super-journal and the commit is atomic
    across files. Its readers use a 5 ms busy timeout and retry. The WAL modes
    run a PASSIVE checkpoint every 100 writer operations.
- Summary: `summary.md`.

## Claims and the logs that back them

| Log | Claim |
|---|---|
| `raw/driver-rep1.log` | Calibration maxima: plain 52.7, journal 15.7, CWAL 55.2 writer ops/s with 8 readers. Writer rate 7.86 ops/s |
| `raw/driver-rep{1,2,3}.log` | The per-mode result tables, per-operation latencies and first-third/last-third trends quoted in `summary.md` |
| `raw/rep{1,2,3}/mixed-<mode>-r8.log` | Raw `wrun` output of each run (summary, resources, health, interval and checkpoint lines) |
| `raw/rep{1,2,3}/mixed-<mode>-r8.check` | `wcheck ok` for all 9 runs: integrity and foreign-key checks on the five files plus the cross-file invariants |
| `raw/run.out` | Complete output of `run.sh`, ending `ALL DONE` |

## Not covered

- One scenario, one filesystem, one host, 30 s runs. No ext4/XFS, no tmpfs,
  no 10-minute runs.
- Calibration is one 3 s run per mode.
- Tail latencies are not stable at 30 s: every WAL-mode run that has a p99
  around 1–2 s has it in its first third (startup stall after copying the
  105 MB set), and its last third is 13–16 ms read p99. `summary.md` reports
  both whole-run and last-third figures.
