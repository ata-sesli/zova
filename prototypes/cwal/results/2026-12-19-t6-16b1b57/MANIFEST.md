# T6 (R6, stale heads after a foreign checkpoint) on the integrated build, 2026-12-19

- **Purpose:** close T6 (#300) on the integrated build. It runs:
  - the R6 reproducers with and without their mutations;
  - the R6 torture sections with 1, 2 and 4 files;
  - the protocol model with foreign checkpoints and power loss;
  - the R6 crash-image tests in `test-cwal`.
- **Source:** `main` at `16b1b57dca2275724f08ece23100696af41eef33` (each folder's `host.txt`), run as is, with no patch. That commit includes:
  - `prototypes/cwal/t6-run.sh` (#552, merged as `519a5be`);
  - the R6 crash-image tests (#544 `520f8465`, #551 `21634181`);
  - the #550 harness fix (#556 `170820fb`) and the #554 engine fix (#557 `46ff6ddf`).
- **How it was run:**
  - GitHub Actions workflow "Replication Gate S", group `t6` (#560, `c6b05ef2`), run [50491257020](https://github.com/ata-sesli/zova/actions/runs/50491257020), attempt 1, started manually (`workflow_dispatch`) on 2026-12-19.
  - Each job built the torture binary with test hooks (`t6-build.log`) and ran `zig build test-cwal` (`test-cwal.log`).
  - It then ran `t6-run.sh` with 4 jobs, `DP_RUNS=20` and a 3600 s section timeout (`t6-run.log`, first line).
  - `SKIP=model` on every leg except Linux ReleaseSafe, because the model does not depend on the build.
- **Legs and hosts:** one leg per build mode.

| Leg (folder) | Host | Job time |
|---|---|---|
| `gate-s-t6-ubuntu-latest-Debug` | Linux x86-64, 4 CPUs, image ubuntu26 20261214.36.1, ext4 | 29 min 52 s |
| `gate-s-t6-ubuntu-latest-ReleaseSafe` | Linux x86-64, 4 CPUs, same image, ext4 | 27 min 49 s |
| `gate-s-t6-ubuntu-latest-ReleaseFast` | Linux x86-64, 4 CPUs, same image, ext4 | 30 min 54 s |
| `gate-s-t6-macos-latest-ReleaseSafe` | macOS 26.7.3 ARM64 (VM), 3 CPUs, image macos26 20261215.0569.1, APFS | 65 min 36 s |

- **Layout:**
  - One folder per leg, downloaded with `gh run download 50491257020` and unchanged.
  - Each folder has the workflow's own `MANIFEST.md`, with the SHA-256 of every log and "#517 stall reports: 0".
  - Every leg's `t6-run.log` ends `RESULT PASS`.

## Claims and the logs that back them

Leg order in each cell: Debug / ReleaseSafe / ReleaseFast / macOS ReleaseSafe. Every count was read from the logs in this folder.

| Log (each folder) | Claim it backs |
|---|---|
| `delaypoints-run1.log` to `-run20.log` | 20 of 20 unmutated `delaypoints` runs `RESULT PASS` in every leg. These are the deterministic reproducers: pause points `recover-begin` and `recover-truncate`, with an outsider that dies and one that stays open |
| `delaypoints-mutated-no-repair-lock.log` | Exactly the expected cases fail in every leg, and no other: "R6: foreign ckpt attempt before truncation" and "R6: same, outsider stays open" (see Mutations) |
| `delaypoints-mutated-no-repair-lock+no-backfill-check.log` | Exactly the expected five cases fail in every leg: "R6: foreign ckpt during recovery, outsider dies", "R6: same, outsider stays open", "R6: foreign ckpt attempt before truncation", "R3: foreign checkpoint + late alone", "R3: same, opener holds another set" |
| `ckptrace.log` | Pair (multi-file) run: 182 / 297 / 285 / 67 checkpoint races, `ckpt_violations` 0, `mixed` 0, `check_failures` 0. 1-file run: 0 races (see the 1-file rule below); 836 / 1146 / 1025 / 269 reads, `mixed` 0, `ckpt_violations` 0, `check_failures` 0 |
| `ckptreset.log` | `RESULT PASS` in every leg |
| `ckptkill.log` | 76 of 76 cases `check=ok`, `violations=0`, `mixed=0` in every leg. These include `2 files shm-barrier#36 running`, the case that failed 30 of 30 runs in #550 |
| `ckptpoints.log` | `RESULT PASS` in every leg |
| `powerloss.log` | Identical in every leg. CWAL: 1598 events, 4794 runs, 0 failures; recoveries none 4365, rollback 429. Power loss during recovery: 20 torn states, 12012 runs, 0 failures. Plain SQLite: 3582 runs, 333 failures (the expected baseline: plain WAL has no cross-file atomicity) |
| `crash-recovery.log` | Identical in every leg. CWAL: 1598 events, 0 failures; recoveries none 1455, rollback 143. Crash during recovery: 40 torn states, 7536 runs, 0 failures. Plain SQLite: 1194 events, 111 failures |
| `model-protocol.log` (Linux ReleaseSafe only) | Three runs without a mutation, all `ok`. Plain protocol: 1,388,569 states. Foreign checkpoints, no power loss: 3,756,700 states, 706 refusals. Foreign checkpoints with power loss: 3,809,327 states, 2159 refusals. Every one of the 12 protocol mutations reports a `VIOLATION`, `no-root-check (foreign)` included |
| `test-cwal.log` | 28/28 steps. Linux, every mode: 334/419 tests pass, 85 skipped (`test-cwal` 110 pass, 84 skip; `test-cwal-hooks` 193 pass, 1 skip; `test-cwal-membership` 31 pass). macOS: 336/419 pass, 83 skipped (`test-cwal` 111/83; `test-cwal-hooks` 194 pass; membership 31). The one hooked skip on Linux is the macOS-only F_FULLFSYNC test. The three R6 crash-image tests ("R6: a torn page checkpointed without an earlier WAL copy refuses recovery", "… over an earlier WAL copy is rolled back", "R6: a torn commit's marker root page checkpointed alone refuses recovery") run in both variants and pass. The two R6 mutation tests run in `test-cwal-hooks` |
| `MANIFEST.md` (workflow's) | "#517 stall reports: 0" in every leg |

## Mutations

| Mutation | Where it is caught | Result |
|---|---|---|
| `no-repair-lock` | `delaypoints` | Caught in every leg. "Outsider stays open" and "attempt before truncation" fail on the refusal: with the repair lock gone, the backfill check behind it refuses with ProtocolViolation instead of Busy. No WAL changes, so this is a **refusal mismatch, not a tear** |
| `no-repair-lock,no-backfill-check` | `delaypoints` | Caught in every leg. Only this pair truncates the WALs after the outsider's checkpoint: "outsider dies" fails as a **tear**. Supporting evidence for the R6 mechanism. `no-backfill-check` also fails both R3 cases |
| `no-root-check` | Zig test "R6 mutation no-root-check: the marker-only image is rolled back with a stale marker" in `test-cwal-hooks` (#551), and the model | Caught (the test passes by detecting it, in every leg; the model run reports a `VIOLATION`). **Finding:** `delaypoints` does not catch it. The pause-point reproducers cannot produce an outside checkpoint that copied only the marker root page. The crash image that needs the root check is a power-loss image with a lost `-shm`, built directly in #551 |
| `no-torn-page-check` | Zig test "R6 mutation no-torn-page-check: the partial-copy image is rolled back torn" in `test-cwal-hooks` (#544) | Caught in every leg (the test passes by detecting it). This is the case of a checkpointer that died after a partial copy, which T6 required on the integrated build |

## The 1-file `ckptrace` rule (maintainer-approved)

- **Rule:** `ckptrace` requires a produced checkpoint race only on multi-file runs.
  - Mixed reads, violations and check failures still fail a 1-file run.
  - The rule was approved by the maintainer (relayed by lane C) on 2026-12-18. It landed in #552 as commit `cc0a4d9` (merged as `519a5be`), with a code comment giving the reason.
- **Reason:** a one-member set commits without a cross-file window, and its reads on the integrated engine open no snapshot. A 1-file run therefore has no race to produce. Before the rule, every 1-file run failed on "no race was produced" with no mixed read, violation or check failure.
- **In this run:** every leg's 1-file `ckptrace` line has 0 races, 0 mixed reads, 0 violations and 0 check failures. The pair line has 67 to 297 races and 0 violations.

## Extra ARM64 Linux evidence (run 50304997425)

- **What it is:** the manual "CWAL ARM64" workflow (`cwal-arm64.yml`, ubuntu-24.04-arm) on 2026-12-18, at `6f929df`, which is before `16b1b57`. It is supporting evidence, not part of the T6 run, and its logs are not in this folder.
- **Results:**
  - `test-cwal` and the `t1-native.sh` sections `ckptrace`, `ckptreset` and `powerloss` passed.
  - Neither R6 partial-copy test was skipped. Both have no skip guard and ran in both variants.
  - The hooked variant had 189 pass, 1 skip (the macOS F_FULLFSYNC test). The 83 skips are all in the variant without hooks.
- **What it adds:** the R6 Zig tests also passed on native ARM64 Linux (weak memory ordering).

## What this run does not cover

- **One host type per OS:** GitHub-hosted 4-core x86-64 VMs, and a 3-core macOS ARM64 VM. Zero violations shows no failure was observed, not that none is possible. The mutations show the detectors work on these hosts.
- **Power loss is the harness's model**, not cut power.
  - The Linux runners mount ext4 with `nobarrier,data=writeback` (`host.txt`).
  - The model holds and drops writes made with `pwrite`/`write`. It does not model stores through the shared mapping of `-cwal-snap`; that gap is #561 (fix in PR #564, separate from T6).
- **No binary hash:** the workflow uploaded no SHA-256 of the torture binary. The build is identified by the commit and `t6-build.log`.
- **The model ran once,** on Linux ReleaseSafe, as planned: it does not depend on the build.
- **Defects found after this run are not R6 defects,** for example the gateWrite race of #565 (lane T, found by `mw X6`).
