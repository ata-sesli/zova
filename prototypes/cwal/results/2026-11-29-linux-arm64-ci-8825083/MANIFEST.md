# T1: second native ARM64 Linux run of the integrated build, 2026-11-29

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- Purpose: rerun the T1 weak-memory sections on native ARM64 Linux after
  everything that landed since the first run (`d82af95`): the T8 WAL resets
  and writer-owned guard, T7 alias-safe ownership, the enable fix, the
  bound-store calls and version 1.6.0.
- Source: `work/cwal-prototype` at `8825083` (the commit in `host.txt`). Run
  as is, with no patch. `.github/workflows/cwal-arm64.yml` and
  `prototypes/cwal/t1-native.sh` are unchanged since `d82af95`.
- How it was run: GitHub Actions workflow "CWAL ARM64", run 46294936560,
  started manually (`workflow_dispatch`), attempt 1. Build modes `all`,
  implementation `integrated` (job names), 4 `ckptrace` runs per mode (four
  `ckptrace*.log` files). One job per build mode; all three succeeded. Each
  job ran `zig build test-cwal -Dexperimental-cwal -Doptimize=<mode>`, built
  the torture binary with `-Dimpl=integrated -Dtest-hooks=true`
  (`binary.sha256`), and ran `t1-native.sh` with its default options
  (`--jobs 4` from the CPU count, `--powerloss-seeds 1 --ncap 300 --allcap
  400 --survivor-trials 5 --restart-seeds 1 --io-positions 4 --files 2 3 8`).
- Host: GitHub-hosted `ubuntu-24.04-arm`, 4 cores, aarch64 Neoverse-N2,
  Linux 7.0.0-1020-azure, Python 3.12.3, Zig 0.17.0 (`host.txt`).
- Layout: one folder per build mode, `cwal-arm64-<mode>-integrated/`,
  downloaded with `gh run download 46294936560`, unchanged.

## Claims and the logs that back them

Mode order in each cell: Debug / ReleaseSafe / ReleaseFast. Counts were read
from the logs in this folder.

| Log (each folder) | Claim it backs |
|---|---|
| `test-cwal.log` | 24/24 steps, 53/62 tests passed, 9 skipped: `test-cwal` 22 pass, 9 skip; `test-cwal-hooks` 31 pass, in every mode. Its `failed command` line is the stderr header of a test that triggers a UNIQUE constraint error on purpose; the step succeeded |
| `ownership.log` | 25 pass, 0 fail, 1 skip. The 8 `hard link:` cases (T7) pass; both races `overlaps=0`. `bind mount: all cases` is skipped: `unshare -rm` is not permitted on the runner (`write failed /proc/self/uid_map: Operation not permitted`) |
| `delaypoints.log` | 7 of 7 cases pass |
| `readers.log` | cwal `mixed` 0 in both checkpoint modes; plain SQLite `mixed` 48 and 87 / 69 and 114 / 33 and 107 |
| `ckptreset.log` | 5 of 5 cases: counter active after the crash, 0 after the next writer, `check=ok` |
| `closeckpt.log` | cwal 40 runs, 0 check failures; plain 40 runs, 10 / 9 / 10 failures |
| `nreaders.log` | All 6 cwal lines (2, 3 and 8 files, both checkpoint modes): `mixed` 0, `ckpt_violations` 0, `check=ok` |
| `crash-recovery.log` | cwal 1678 events, 0 failures, recoveries none 1527 / rollback 151; plain 1340 events, 135 failures; crash during recovery: 40 torn states, 8640 runs, 0 failures |
| `powerloss.log` | cwal 1678 runs, 0 failures; power loss during recovery: 20 torn states, 4320 runs, 0 failures |
| `ckptrace.log`, `ckptrace-run2.log` to `-run4.log` | 4 of 4 unmutated runs per mode, `ckpt_violations` 0: 22+25+39+32 = 118 / 49+50+60+37 = 196 / 58+62+53+58 = 231 checkpoint races |
| `ckptrace-mutated-no-ckpt-validate.log` | With `CWAL_MUTATE=no-ckpt-validate`: `RESULT FAIL` with 30 violations in 30 races / 49 in 53 / 50 in 51 |

Every section log above ends `RESULT PASS`, except the mutated run, which
ends `RESULT FAIL` as required. The plain SQLite failures are the expected
baseline: plain WAL has no cross-file atomicity. The crash and power-loss
counts equal those of the `d82af95` run and the Apple Silicon runs.

## Both ARM64 Linux runs together

| Run | Commit | Checkpoint races, unmutated (D / RS / RF) | Violations | Mutation detected |
|---|---|---|---|---|
| 46264235422 | `d82af95` | 136 / 221 / 242 | 0 | every mode |
| 46294936560 | `8825083` | 118 / 196 / 231 | 0 | every mode |

## What this run does not cover

- One host type (Neoverse-N2, 4 cores). Zero violations in 545 checkpoint
  races (1144 over both runs) shows no failure was observed, not that none
  is possible; the mutation shows the detector works on this host.
- Bind-mount ownership cases: the runner refuses unprivileged user
  namespaces, so they were skipped. They ran on x86-64 Linux only.
- The reduced options above, not the full defaults of `torture.py`.
- `powerloss` simulates lost and torn unsynced writes in the harness; it
  does not test a real power cut.
- No Zova-level suites beyond `test-cwal` (no full `zig build test`, no
  bindings) on ARM64 Linux.
