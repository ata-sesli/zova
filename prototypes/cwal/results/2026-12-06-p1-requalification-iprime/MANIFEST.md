# P1 requalification of single-writer CWAL on I′ (2026-12-06)

I′ = I (8825083) plus only the P1 fix from b6b781b: `rollbackHook` calls
`discardFailedCommit` when `!cross and any_commit_frame`. The Apple
F_FULLFSYNC changes (2a70d8c, 28afbcb) are not in I′. No P′ was built.
Multi-writer CWAL and replication were not touched. No version, ABI or format
change.

All results here come from the **integrated** binary (`-Dimpl=integrated`,
`src/cwal/cwal.zig`). Historical numbers from the prototype binary are in
separate tables, marked "prototype".

Power-loss results are **simulated** by the harness overlay (`CWAL_POWERLOSS`):
unsynced writes are kept in memory and a crash persists a random subset of
them. Local test runs used `eatmydata`, which turns fsync into a no-op. That
does not change the harness: crashes are SIGKILL plus the overlay, and neither
depends on real fsync.

## Trees and commits

| Name | Branch | Commit | Content |
|---|---|---|---|
| I | — | 8825083 | baseline |
| I′ (fix) | `work/cwal-p1-requal-iprime` | 07597a0 | 8825083 + P1 fix + `repro_solo_sync_failure.py`, `solosync` section, `nexec` CLI (from b6b781b) |
| I′ (harness) | `work/cwal-p1-requal-iprime` | fb2f072 | + test-only probes in the discard path (`fault.probe`), `window-open` fault tag, `readdep`/`readdepcrash` sections, `readdep_check.py`, model `ser` model and `--rule` |
| I+h | `work/cwal-p1-requal-ih` | 2f07a1f, 736ffa8 | 8825083 + the same reproducer, `nexec` commands and `window-open` tag, **no fix** |

`git diff 736ffa8 fb2f072 -- src/cwal` = the P1 fix + probes only.
`source.patch` holds `8825083..07597a0`, `07597a0..fb2f072` and `8825083..736ffa8`.

## Builds

Zig 0.17.0 (`/home/atawirtz/tools/zig-x86_64-linux-0.17.0/zig`), from
`prototypes/cwal` of each tree:

```
IMPLS=integrated bash results/2026-12-06-p1-requalification-iprime/build.sh
# = zig build -Dimpl=integrated -Dtest-hooks={true,false} -Doptimize={Debug,ReleaseSafe,ReleaseFast} -p zig-out-integrated-{hooks,nohooks}-<Mode>
```

| Binary | I′ (fb2f072) SHA-256 | I+h (736ffa8) SHA-256 |
|---|---|---|
| hooks Debug | d5654486b59d653b68083655176fa886830a19b9631145354c451a97454eec65 | 411ffbe3eb211be84e829c65f6c266420088c547b5712ad11d61d5b3df257d59 |
| hooks ReleaseSafe | c4f2b96fdaded69f9d32bd97843470c021b7285263f4a5a48c96466f78fc6f67 | 067389612164cbfc327151a7856562f5420b2f497cce2fc201f1819bca612c7f |
| hooks ReleaseFast | b44a9eb1591476228707f3e3bfdd416ca3ce895974313832fe85544bbcdcd2c6 | 5d534ce902eea64c29e81972cc6256e6da054c19182b46dece559ae1fd96787e |
| nohooks Debug | 6dbd2cb1cacdbd6943384d87e204c47d8928c4967363a583e699a0913b504c48 | 516bd1f7cdd928ce6a02933872a5e58f40e9d509e1d3ff9f221051a5f7043161 |
| nohooks ReleaseSafe | eafcc58c3ec85033871b18197f3a9795db50b34f38b1e464cfabca042a3d8951 | f083be0ec5c9b615b0f4cc2f7398a752b96a32bd96ec18029df67ac0e9677d94 |
| nohooks ReleaseFast | 05b8e2aa05af8ee898f9e3d15e61cc8f375ea9769e823683b9bca12ff3713c26 | 8f6d1af13e4faf94f5fe60199c23e478caf4a734ee3dec593bc0a1be8d647b7f |

E0(d) also built nohooks ReleaseFast/ReleaseSafe from detached worktrees at
8825083 (I) and 07597a0 (I′ fix); their hashes are in
`logs/E0d-nohooks-compare.out`. The binaries are not committed; `SHA256SUMS`
lists their hashes with every committed file.

## Results per experiment

| Exp | Expectation | Result | Ran |
|---|---|---|---|
| E0(d) | without test hooks, I′ differs from I only in the fix | **as expected.** nohooks ReleaseFast and ReleaseSafe, function-level `objdump` compare (`e0d_compare.py`): I vs I′ fix differ only in `rollbackHook`, `discardUnpublished`, `truncateDurably`/`realMethods` (inlining), and `main.cmdNExec` plus `fault.crash`/`kill`/`pause`, which the harness CLI's `!powerloss` command pulls in. I′ fix vs I′ harness: only `main.cmdNExec`, `main.die`, `main.out` differ, so the probes and the `window-open` tag compile out. No success-path difference, so the E7 smoke check was not needed | yes |
| E1 | I+h reproduces P1, I′ does not | **as expected.** `E1.csv`, 10 runs each. I+h: default 10/10 reproduced, power loss 3/10 (runs 1, 3, 9), sticky 10/10 (both failed txns revived, `1,1`), control `--fail-at 3` 0/10. I′: 0/10 in every variant; I′ with `CWAL_MUTATE=no-rollback-discard` 10/10 reproduced. `solosync` (Debug, 54 groups, 1321 runs): I′ 0 failures, I+h 49 failures in 22 groups | yes |
| E2 | no failed solo commit is visible after recovery to a reader of its absence (read dependency) | **I′ passes, I+h fails.** `readdep`, 2/3/8 files, Debug, 23,711 runs each: I′ 0 failures; I′ with `CWAL_FAIL_KIND=full` (ENOSPC instead of EIO) 0 failures; I+h 35 failures, all 8-file layouts, rejects in `rejects/E2-Ih-Debug/` | yes |
| E3 | every API path after a failed solo commit discards before the next commit; crashes inside the discard are safe | **as expected for COMMIT paths; one counterexample outside P1 (VACUUM).** `E3-audit.md`, `E3-api-paths.csv`, `readdepcrash` 3 files 12,255 runs and 8 files 16,245 runs, 0 failures | yes |
| E4 | model: prefix rule = baseline; fixed rule holds everything the prefix rule held, plus serializability (SER) | **as expected within the bound.** See E4 below | yes, ser bounded to txns=2 |
| E5 | every mutation detected as historically | **as expected, with the historical exceptions.** See E5 below | yes |
| E6 | historical reduced matrix passes on all three modes | **as expected.** All 9 parts (Debug, ReleaseSafe, ReleaseFast × a, b, g) RESULT PASS; 0 cwal failures in 39,258 runs per mode; every cwal row identical to the r6 prototype history. See E6 below | yes |
| E6b | optional | — | **no** (task: skip unless the user asks) |
| E7 | code argument; smoke check only if E0(d) found a success-path difference | E0(d) found none | **no smoke check** (not needed) |

### E3: API paths (`E3-api-paths.csv`, `e3_api_paths.py`)

Each path: a solo commit on m1 fails at its commit-frame WAL sync (position 4),
then the application acts (ROLLBACK, retry COMMIT, another statement,
autocommit ROLLBACK/another statement, close), then a commit on m0 that reads
m1's absence, then crash and recovery. `after` = (m0, m1) cells seen after
recovery.

- I′: `hook_entered` and `discard_truncated` are true inside the failing
  COMMIT on every path; every outcome is serializable.
- I′ with `no-rollback-discard` and I+h: P1 (`1,1`) on the ROLLBACK, retry
  COMMIT, another-statement and autocommit paths. The close paths give `1,0`
  because the next writer open's `discardUnpublished` truncates. I+h has no
  probes, so its hook columns are N/A.
- VACUUM rows: see the counterexample below.

Crash points inside the discard (`readdepcrash`): `rollback-begin`,
`rollback-locked`, `rollback-truncate`, `rollback-fsync`, `rollback-synced`,
`rollback-member-done`, `rollback-end`, for k ∈ {1, 2, n} members (per-member
points) or {1, 2}; crash end and power loss seeds 1–4; then recovery itself
crashed at events 0, 1, 2, 3, 5, 8 (crash) or 0, 2 (power loss), plus a
readers variant. 0 failures on 3 and 8 files.

### E4: model (`model.py` SHA-256 3e89faa1baf9b3ee8b2183c08c2667eebf242c61e30dad3726d004bdc5350494)

| Run | Command | Result |
|---|---|---|
| baseline | `git show 8825083:prototypes/cwal/model.py > model.py; python3 model.py --model all` (`logs/E4-model-all-baseline-8825083.out`) | protocol 1,388,569 ok; foreign 3,756,700 ok (refused 706); foreign+power 3,809,327 ok (refused 2159); own 85,876 ok; ckpt 137 ok |
| prefix rule | `python3 model.py --model all --rule prefix` (`E4-model-all-prefix.out`) | protocol, foreign, foreign+power, own, ckpt and every mutation count **identical to the baseline**. Exit 1 only because this run also contains the new `ser` checks: prefix rule violates SER (expected), and the fixed-rule `ser` at the default txns=3 hits the 5M-state limit |
| fixed rule, protocol | `python3 model.py --model protocol --rule fixed` (`E4-model-protocol-fixed.out`) | protocol 1,452,622 ok; foreign 3,903,182 ok (refused 674); foreign+power 3,929,784 ok (refused 2022); every protocol mutation still violates |
| fixed rule, all | `python3 model.py --model all --rule fixed` (`E4-model-all-fixed.out`) | **killed** (exit 143) after the protocol model, because running it alongside another model run risked the 11 GiB RAM limit. Replaced by the protocol run above and the ser runs below |
| ser, 2 members | `python3 model.py --model ser --txns 2 --ser-members 2` | fixed rule ok 281,869; fixed rule with a failing discard ok 308,629; prefix rule violates SER at 6,406 states (36,858 with a later commit acknowledged); `no-rollback-discard` and `no-rollback-broken` violate |
| ser, 3 members | `python3 model.py --model ser --txns 2 --ser-members 3` | fixed ok 1,753,114; failing discard ok 1,899,082; prefix and both mutations violate |

The SER counterexample of the prefix rule is P1 itself: `m0=[1] m1=[2]` with
t1 reading m1's absence and t2 reading m0's absence.

### E5: mutations (`E5.csv`, `e5_mutations.sh`, I′ hooks ReleaseSafe)

All mutations detected and both controls (`none`, `no-ckpt-skip`) pass,
except:

| Mutation | Section | Result | Explanation |
|---|---|---|---|
| `no-root-check` | delaypoints | not detected (I′ and I+h) | the torn-page check catches the case first (refusal = checkpointed). With `no-root-check,no-torn-page-check` both builds detect a torn transaction (`logs/E5c-*`). Masked, not missing |
| `no-early-heads`, `heads-process-wide` | delaypoints | not detected | same as the r6 record: masked by the root check |
| `no-open-gate` | ndangle | missed in the sweep | probabilistic, about 1–2 failures per 480 runs at 8 files. Reruns: I′ 2/3 detected, I+h 3/3 (`logs/E5c-*-no-open-gate-*`) |

The P1 mutations: `no-rollback-discard` is detected by `solosync`, `readdep`
and `readdepcrash`; `no-rollback-broken` by `solosync` and `readdep`.

### E6: reduced historical matrix (`E6.csv`, `e6_matrix.sh`, `e6_csv.py`)

Options as `results/2026-11-26-postfix-77c5b5a`: `--jobs 8 --powerloss-seeds 1
--ncap 300 --allcap 400 --survivor-trials 5 --restart-seeds 1 --io-positions 4
--files 2 3 8`. Every section that exists at 8825083 except
`solosync`/`readdep`/`readdepcrash` (E1–E3), split into parts so each local
run stays under 30 minutes: a, b, and g (`guardcrash` with the T8 guard env).

| Mode | a | b | g | cwal rows / runs / failures | plain rows / runs / failures |
|---|---|---|---|---|---|
| Debug | PASS (715 s) | PASS (604 s) | PASS (8 s) | 291 / 39,258 / 0 | 61 / 5,671 / 1,277 |
| ReleaseSafe | PASS | PASS | PASS | 291 / 39,258 / 0 | 61 / 5,671 / 1,273 |
| ReleaseFast | PASS | PASS (583 s) | PASS (7 s) | 291 / 39,258 / 0 | 61 / 5,671 / 1,282 |

"cwal rows" includes the `pass`/`FAIL` case counts of the enforcement, delay
point and ownership sections. `plain` rows run stock SQLite WAL across the
same files as the comparison baseline; their failures are expected (stock WAL
is not atomic across files) and vary from run to run.

Comparison with the historical suite logs
`results/2026-11-26-r6-2d00c0d/logs/suite-<Mode>.log` (**prototype** binary,
R6 fix, same options), row by row on (section, files, kind) and the fields
events, torn states, runs, failures, rollbacks:

| Mode | identical rows | differing rows | rows only in I′ |
|---|---|---|---|
| Debug | 338 | 7, all `plain` | 7 |
| ReleaseSafe | 340 | 5, all `plain` | 7 |
| ReleaseFast | 339 | 6, all `plain` | 7 |

No `cwal` row differs from the prototype history: the same event counts, torn
states, runs and zero failures. The rows only in I′ are the `guardcrash`
section (6 rows, not in the r6 suite) and the ownership section, renamed from
"T3" to "T3/T7" since r6.

## Counterexamples

1. **P1 on I+h** (expected, the bug being fixed): E1 (all variants except the
   control), E2 35 runs (`rejects/E2-Ih-Debug/`), E3 API paths. Example
   `rd-8-2-sync-wal-0--17-crash-0-0--0.json`: t6 (solo on member 6) failed with
   an error, yet after recovery it is in member 6's log behind t8, which read
   cell 6.1 = 0.
2. **P1 on I′ with `no-rollback-discard`/`no-rollback-broken`** (expected,
   mutation checks): E1, E3, E5.
3. **Failed VACUUM revived** (Zova, both I′ and I+h, outside the P1 fix):
   - Bug: a VACUUM whose commit fails after writing its commit frame comes
     back after a crash (`freelist_count` 51 → 0), behind a later commit on
     another member.
   - Cause: `endVacuum` (cwal.zig 2820) has no discard, and SQLite does not
     call the rollback hook for a failed VACUUM (`sqlite3RunVacuum` commits at
     the b-tree level and leaves `autoCommit` = 1).
   - Impact: suspected benign for data (VACUUM does not change logical
     content); page layout and file size come back from a statement that
     reported an error. Zova's public `vacuum` reaches it (`src/zova.zig` 1533).
   - Fix (simple, not applied, out of scope): in `endVacuum`, when
     `in_commit and any_commit_frame` and phase two did not run, call
     `discardFailedCommit`.
   - Evidence: reproduced at one failure position (3), 2 members, crash end;
     not swept under power loss.

No counterexample on I′ without mutations in E1–E6 besides item 3.

## Guarantees that could not be checked

- SER in the model beyond txns=2 (txns=3 exceeds the 5M-state limit with the
  fixed rule).
- Enforcement cases that use the marker table: the `enforce` section names it
  `cwal_marker`, the integrated build `_zova_cwal_marker`, so those cases pass
  vacuously ("no such table") on the integrated binary.
- Real power loss and real fsync ordering: all power-loss results are the
  harness overlay; local runs used eatmydata.
- Read dependencies in the existing sections: none of the E6 sections checks
  what a transaction read, only that recovered states are commit prefixes, so
  only `solosync`, `readdep` and `readdepcrash` can detect P1 (see E2 table).

### E2 methodology: which sections check reads

| Section | Checks recovered state | Checks read dependencies | Can detect P1 |
|---|---|---|---|
| crash, recovery, powerloss, survivors, nfiles, nrestart, ndangle, recchain, allevents | per-member commit prefixes, cross-file atomicity | no | no |
| readers, nreaders, longsnap, ioerrreaders | snapshot consistency of concurrent readers | no (live reads, not after recovery) | no |
| ioerr, ckpt*, closeckpt, writers, scale, guardcrash, enforce, delaypoints, ownership, permissions, readerkill | recovered prefixes, checkpoint and enforcement behavior | no | no |
| solosync (E1) | the scripted reproducer's two cells | yes, fixed script | yes |
| readdep (E2), readdepcrash (E3) | every transaction's reads replayed against a serial order (`readdep_check.py`) | yes | yes |

## Untested paths (E3)

- A failure after the WAL sync but before publication inside SQLite's
  `walFrames`: padding writes after the sync point, `walLimitSize`, and
  `walIndexAppend` → `xShmMap` growth. No fault hook exists on `xShmMap`
  (cwal.zig 1258) or on post-sync padding writes. The hook path would be the
  same as for the tested `window-open` case.
- BUSY at commit: argument only (no commit frame is written).
- VACUUM INTO: argument only (writes only the output file).
- VACUUM failure at positions other than 3, and under power loss.

## Deviations

1. **Integrated binary only.** The prototype implementation does not compile at
   8825083 with Zig 0.17 in this tree, so every run uses `-Dimpl=integrated`.
   Historical comparisons are against prototype logs and are kept in separate
   tables.
2. **E3 wording.** CWAL recovery runs on the next open when the opener is
   alone, not at close. "Crash and recovery" in this report means: crash, then
   an alone open (which may itself be crashed in `readdepcrash`).
3. **Harness additions on I′ and I+h.** The `window-open` fault tag (in
   `startPublication`) and the discard-path probes are test-only; E0(d) shows
   they compile out. I+h received the `window-open` tag and the `nexec`
   commands but no probes, so its hook columns in E3 are N/A.
4. **`guardcrash` moved to E6 part g** with `CWAL_GUARD=on
   CWAL_TORTURE_AUTOCKPT=8 CWAL_RESET=pending CWAL_RESET_REFUSE=1`, as in
   `results/2026-11-29-t8-guard-followup-aeb99f0`. Without that env no guard
   event occurs and the section fails on `not total`; the first Debug part b
   run with it is kept as `logs/E6-Debug-b-with-guardcrash-no-env.out`.
4a. **E6 ReleaseFast b rerun.** The first ReleaseFast b run died with
   `OSError: [Errno 122] Disk quota exceeded`, because the work directories
   of the earlier parts (1.1 GB each for part a) had filled the tmpfs quota.
   They were deleted and ReleaseFast b and g rerun. The broken log is kept as
   `logs/E6-ReleaseFast-b-edquot.out`; its partial results are not counted.
5. **E4 ser bound** txns=2 (see above); the combined fixed-rule `--model all`
   run was killed for memory and replaced by separate runs.
6. **Enforce marker-name vacuity** (see above).
7. **E6b and E7 smoke** not run (optional / not needed).
8. **eatmydata** for every local test run (not for benchmarks; no benchmarks
   were run).
9. **Historical comparator** for E6 is `results/2026-11-26-r6-2d00c0d`
   (prototype binary), so counts are compared, not hashes.

## Files

- `MANIFEST.md`, `environment.txt`, `source.patch`, `SHA256SUMS`
- scripts: `build.sh`, `e0d_compare.py`, `e1_runs.sh`, `e3_api_paths.py`,
  `e5_mutations.sh`, `e6_matrix.sh`, `e6_csv.py` (harness changes are in the
  committed tree: `torture.py`, `readdep_check.py`, `model.py`, `src/main.zig`)
- CSVs: `E1.csv`, `E3-api-paths.csv`, `E5.csv`, `E6.csv`
- `E3-audit.md`, `logs/`, `rejects/E2-Ih-Debug/`
