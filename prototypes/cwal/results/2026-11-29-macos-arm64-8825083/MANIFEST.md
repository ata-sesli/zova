# macOS verification of the CWAL branch at 8825083, 2026-11-29

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- Purpose: native Apple Silicon check of `work/cwal-prototype` at `8825083`
  (PR ata-sesli/zova#275): the Zig suites, the T1 torture sections on the
  integrated CWAL build (`-Dimpl=integrated -Dtest-hooks=true`), the Rust and
  Go bindings against a CWAL library, and sync-call counts. Nothing on macOS
  had run since `96405a6`.
- Source: `8825083`, checked out as a detached worktree on the external disk,
  plus `source.patch` (SHA-256
  `1ade9da07df337d357027b6cd49c41ea0de37f6ed5b3b4c13b627c5e2ec11d56`, apply
  from the repository root). The patch touches the prototype harness only:
  two compile fixes in `prototypes/cwal/src/workload.zig` (macOS has no
  `clock_nanosleep`; `struct rusage` has a plain `ru_maxrss` there), and a
  guard in `torture.py` `ownership_bind()` that reports the bind-mount cases
  as skipped when `unshare` is not installed. No file under `src/` changed.
  This branch (`work/cwal-macos-t1`) does not contain that commit's source.
- Host: Apple M1, macOS 15.7.8, see `HOST.txt`. Builds, caches, Zig test
  temporary directories, `TMPDIR`, Cargo target and Go cache on APFS on an
  external USB solid-state disk. Heavy jobs ran one at a time.

## What ran, and what did not

- The Debug torture run is the full `t1-native.sh` (`JOBS=6 CKPTRACE_RUNS=4`)
  with the work directory on the external disk. It was started before the
  `torture.py` guard existed: its `ownership` section crashed with
  `FileNotFoundError: 'unshare'`, so the script ended `RESULT FAIL`
  (`logs/t1-Debug/t1-native.log`). Every other section gave the expected
  result. `ownership` was then rerun alone with the patch, same options
  (`logs/t1-Debug/ownership-rerun-patched.log`).
- ReleaseSafe and ReleaseFast did not run `t1-native.sh`. They ran the
  ordering sections only (`ownership readers ckptreset closeckpt nreaders`),
  four `ckptrace` runs and the `CWAL_MUTATE=no-ckpt-validate` run, with the
  work directory on a 2 GiB APFS RAM disk (`scripts/release-ram.sh`,
  `logs/release-ram.log`). `delaypoints`, `crash`, `recovery` and `powerloss`
  were not run in release modes.
- Python and JavaScript were not run on macOS against the CWAL library. Only
  Rust and Go were.

## Zig suites

| Log | Claim it backs |
|---|---|
| `logs/test.log` | `zig build test`: 66/66 steps, 880/914 passed, 34 skipped, 0 failed |
| `logs/test-cwalflag.log` | `zig build test -Dexperimental-cwal`: 75/75 steps, 964/976 passed, 12 skipped, 0 failed. Skips: 9 in `test-cwal` (the `experiment:` tests, which need test hooks and pass in `test-cwal-hooks`), 3 in `test-extensions`. `test-core` 255/255. Debug `test-cwal` 22 pass + 9 skip, `test-cwal-hooks` 31/31, `test-c-api` 67/67 |
| `logs/test-cwal-Debug.log` | `zig build test-cwal -Dexperimental-cwal`: both variants cached from the run above, so no counts in this file |
| `logs/test-cwal-ReleaseSafe.log`, `-ReleaseFast.log` | `test-cwal` 22 pass + 9 skip of 31, `test-cwal-hooks` 31/31, in each mode |
| `logs/test-c-api.log` | `zig build test-c-api -Dexperimental-cwal`: cached from `test-cwalflag.log` (67/67, 0 skipped) |
| `logs/pertest-test-cwal-ReleaseFast.log`, `pertest-test-cwal-hooks-ReleaseFast.log` | Per-test output of both binaries run directly. `a CWAL set syncs with F_FULLFSYNC on Apple platforms`, `a member with a second hard link is refused while the link exists` and `a file in two sets through a hard link is refused while the first set has it open` are `OK` in both. The 9 skips are all `experiment:` tests |

`enabling syncs with F_FULLFSYNC on Apple platforms`
(`src/database_cwal_set_tests.zig`) is in `test-core`, which reports 0 skipped
with the flag.

## T1 torture, integrated build

| Mode | ckptrace races (4 runs) | Violations | Mutation: violations / races | Log directory |
|---|---|---|---|---|
| Debug | 115 (44, 9, 39, 23) | 0 | 6 / 14, `RESULT FAIL` | `logs/t1-Debug/` |
| ReleaseSafe | 248 (52, 63, 58, 75) | 0 | 48 / 54, `RESULT FAIL` | `logs/t1-ReleaseSafe/` |
| ReleaseFast | 262 (70, 69, 67, 56) | 0 | 58 / 69, `RESULT FAIL` | `logs/t1-ReleaseFast/` |

| Log | Claim it backs |
|---|---|
| `logs/t1-Debug/t1-native.log` | Script output: `ownership` rc=1 (crash), all other sections as expected, final `RESULT FAIL` |
| `logs/t1-Debug/ownership.log` | The crash: `FileNotFoundError: [Errno 2] No such file or directory: 'unshare'` at `ownership_bind`, after the hard-link cases had run |
| `logs/t1-Debug/ownership-rerun-patched.log` | With the patch: 25 pass, 0 fail, 1 skip, `RESULT PASS`. The 8 `hard link:` cases pass. `bind mount: all cases` is `skip`, `SKIPPED: unshare not found (Linux only)` |
| `logs/t1-Debug/crash-recovery.log` | Debug crash: cwal 1678 events, 0 failures. Recovery: 40 torn states, 8640 runs, 0 failures |
| `logs/t1-Debug/powerloss.log` | Debug powerloss: cwal 1678 runs, 0 failures; power loss during recovery: 20 torn states, 4320 runs, 0 failures |
| `logs/t1-Debug/readers.log`, `ckptreset.log`, `closeckpt.log`, `nreaders.log`, `delaypoints.log` | `RESULT PASS`; cwal `mixed` 0, `ckpt_violations` 0, closeckpt cwal 40 runs with 0 check failures |
| `logs/t1-ReleaseSafe/ordering.log`, `logs/t1-ReleaseFast/ordering.log` | `RESULT PASS`: ownership (8 hard-link cases pass, bind mount skipped as above), readers, ckptreset, closeckpt (cwal 0 of 40 check failures), nreaders (cwal `mixed` 0, `ckpt_violations` 0 for 2, 3 and 8 files) |
| `logs/t1-*/ckptrace*.log` | The race and violation counts in the table above |

The Debug `crash`, `recovery` and `powerloss` counts equal those of the
prototype runs at `0f418a0`.

## Bindings against a CWAL library

Library: `zig build c-abi -Dexperimental-cwal -Doptimize=ReleaseFast
-Denable-dynamic-extensions=false -p <prefix>` (`logs/build-c-abi-cwal.log`),
used through `ZOVA_LIB_DIR` and `ZOVA_INCLUDE_DIR`.

| Log | Claim it backs |
|---|---|
| `logs/rust-nextest-cwal.log` | `cargo nextest run` in `bindings/rust`: 134 run, 134 passed, 0 failed. The 4 skipped are `#[ignore]` tests (NetworKit, USearch and two plugin-loading tests), none about CWAL or bound stores. `zova::journal cwal_commits_a_transaction_across_main_and_a_bound_store` and the `zova::bound_stores` tests pass |
| `logs/rust-cwal-test-nocapture.log` | The Rust CWAL test alone, `--no-capture` |
| `logs/go-test-cwal.log` | `sh test.sh` in `bindings/go`: `ok` |
| `logs/go-test-cwal-verbose.log` | `go test -v -count=1 .`: 75 pass, 3 skip, 0 fail. Skips: `TestNetworKitPageRankSQL`, `TestPortablePluginPackage`, `TestUSearchSQL`. `TestCWALCommitsATransactionAcrossMainAndABoundStore` and `TestBoundStoreCreateBindUnbindAndInfo` pass |

The Go CWAL test calls `t.Skip` on a library without CWAL, and it passed, so
this library has CWAL. The Rust CWAL test returns early without a message on
such a library, so its `PASS` alone cannot show that the CWAL path ran; that
it did is inferred from the same library being linked.

## Sync calls

Counted in an unmodified test binary with `scripts/interpose.c` (dyld
interposition of `fsync` and `fcntl`), driven by `scripts/driver.zig` (placed
in the worktree as `src/kv_tests_verify_tmp.zig` behind a replaced
`src/test_kv_root.zig`, built with `zig build test-kv -Dexperimental-cwal
-Doptimize=ReleaseSafe`; neither file is in the repository). Counts are
between the `==MARK` lines of each log. A directory shows under its own name
(`commit`, `enable`, `reset`).

| Log | Operation | `F_FULLFSYNC` | Plain `fsync` |
|---|---|---|---|
| `logs/sync-commit.log` | One cross-file commit, two members | 2: `main.zova-wal` 1, `store.zova-wal` 1 | 0 |
| `logs/sync-enable.log` | One enable | 15: `main.zova-wal` 9, `main.zova` 2, `store.zova-wal` 3, `store.zova` 1 | 3, all on the directory |
| `logs/sync-reset.log` | One commit after the store's WAL reached 1000 frames (the automatic checkpoint copies it, the writer resets it, then the commit) | 5: `store.zova-wal` 3, `store.zova` 1, `main.zova-wal` 1 | 0 |

In the reset run the store's WAL file went from 4,157,112 to 41,232 bytes
across the marked commit. In all three logs, every plain `fsync` issued after
CWAL was enabled is on the directory (SQLite's directory sync after it
creates a file). The plain `fsync` calls on `*.zova` and `*-journal` files
are from set creation and the journal-mode phase before the enable.

## Findings

Confirmed, harness (not CWAL):

- `prototypes/cwal/src/workload.zig` does not compile on macOS at `8825083`:
  `no member named 'clock_nanosleep'` (line 863) and `no field named
  'unnamed_0' in struct 'csys.struct_rusage'` (line 1318). The first build
  logs were overwritten by the patched builds; the patch is in
  `source.patch`.
- `torture.py` `ownership_bind()` raises `FileNotFoundError` where `unshare`
  is not installed, instead of reporting the cases as skipped
  (`logs/t1-Debug/ownership.log`).

Confirmed, known: the remaining plain `fsync` in CWAL mode is SQLite's
directory sync, as in the `96405a6` run.

No CWAL failure was observed.

## What this run does not cover

- Bind-mount ownership cases (Linux only).
- `delaypoints`, `crash`, `recovery` and `powerloss` in ReleaseSafe and
  ReleaseFast; the release ordering sections ran on a RAM disk, not on a
  physical disk.
- Python and JavaScript bindings against the CWAL library on macOS.
- The sections are probabilistic for memory ordering: 0 violations in 625
  checkpoint races shows none was observed. The Debug run saw few races (115,
  and 14 in the mutation run).
- One host; the internal APFS disk; what any disk keeps after a real power
  cut.
