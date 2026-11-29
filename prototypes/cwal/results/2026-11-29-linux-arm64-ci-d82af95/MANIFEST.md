# T1: native ARM64 Linux run of the integrated build, 2026-11-29

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- Purpose: native weak-memory evidence for tracked item T1 on Linux. The
  checkpoint counter's seqlock relies on store-then-load ordering across two
  `xShmBarrier` calls. x86-64 gives that for free and ARM64 does not. This is
  the first native ARM64 run of the integrated implementation (`src/cwal`);
  the Apple Silicon runs of 2026-11-27 used the prototype.
- Source: `work/cwal-prototype` at `d82af95` (the commit in `host.txt`). Run
  as is, with no patch.
- How it was run: GitHub Actions workflow "CWAL ARM64"
  (`.github/workflows/cwal-arm64.yml`), run 46264235422, started manually
  (`workflow_dispatch`), inputs: build modes `all`, implementation
  `integrated`, `ckptrace_runs` 4. One job per build mode; all three
  succeeded. Each job:
  1. ran `zig build test-cwal -Dexperimental-cwal -Doptimize=<mode>`
     (`test-cwal.log`);
  2. built the torture binary in `prototypes/cwal` with
     `-Dimpl=integrated -Dtest-hooks=true -Doptimize=<mode>`
     (`binary.sha256`);
  3. ran `prototypes/cwal/t1-native.sh`, one `torture.py --only` call per
     log. Options: `--jobs 4 --powerloss-seeds 1 --ncap 300 --allcap 400
     --survivor-trials 5 --restart-seeds 1 --io-positions 4 --files 2 3 8`,
     the options of the Apple Silicon run.
- Host: GitHub-hosted `ubuntu-24.04-arm`, 4 cores, aarch64 Neoverse-N2,
  Linux 7.0.0-1020-azure (`host.txt` in each folder).
- Layout: one folder per build mode, `cwal-arm64-<mode>-integrated/`,
  downloaded with `gh run download 46264235422`, unchanged.

## Claims and the logs that back them

Mode order in each cell: Debug / ReleaseSafe / ReleaseFast.

| Log (each folder) | Claim it backs |
|---|---|
| `test-cwal.log` | 24/24 steps; `test-cwal` 19 pass, 9 skip; `test-cwal-hooks` 28 pass, in every mode. Its one `failed command` line is the stderr header of a test that triggers a UNIQUE constraint error on purpose; the step succeeded |
| `ownership.log` | 17 of 17 cases pass; both races `overlaps=0` |
| `delaypoints.log` | 7 of 7 cases pass |
| `readers.log` | cwal `mixed` 0 in both checkpoint modes; plain SQLite `mixed` 81 and 92 / 18 and 65 / 14 and 106 |
| `ckptreset.log` | 5 of 5 cases: counter active after the crash, 0 after the next writer, `check=ok` |
| `closeckpt.log` | cwal 40 runs, 0 check failures; plain 40 runs, 14 / 7 / 13 failures |
| `nreaders.log` | All 6 cwal lines (2, 3 and 8 files, both checkpoint modes): `mixed` 0, `ckpt_violations` 0, `check=ok` |
| `crash-recovery.log` | cwal 1678 events, 0 failures, recoveries none 1527 / rollback 151; plain 1340 events, 135 failures; crash during recovery: 40 torn states, 8640 runs, 0 failures |
| `powerloss.log` | cwal 1678 runs, 0 failures; power loss during recovery: 20 torn states, 4320 runs, 0 failures |
| `ckptrace.log`, `ckptrace-run2.log` to `-run4.log` | 4 of 4 unmutated runs per mode, `ckpt_violations` 0: 38+31+33+34 = 136 / 65+55+53+48 = 221 / 76+51+45+70 = 242 checkpoint races |
| `ckptrace-mutated-no-ckpt-validate.log` | With `CWAL_MUTATE=no-ckpt-validate`: `RESULT FAIL` with 42 violations in 44 races / 61 in 62 / 57 in 59 |

Every section log above ends `RESULT PASS`, except the mutated run, which
ends `RESULT FAIL` as required. The plain SQLite failures are the expected
baseline: plain WAL has no cross-file atomicity. The crash and power-loss
counts equal those of the x86-64 and Apple Silicon runs.

## What this run does not cover

- One host type (Neoverse-N2, 4 cores) and one CI run. Zero violations in
  599 checkpoint races shows no failure was observed, not that none is
  possible; the mutation shows the detector works on this host.
- The integrated build at `d82af95`: before T7 (alias-safe ownership) and
  before any later change.
- Apple Silicon has not run the integrated build's torture sections.
- The reduced options above, not the full defaults of `torture.py`.
- `powerloss` simulates lost and torn unsynced writes in the harness; it
  does not test a real power cut.
- No Zova-level suites beyond `test-cwal` (no full `zig build test`, no
  bindings) on ARM64 Linux.
