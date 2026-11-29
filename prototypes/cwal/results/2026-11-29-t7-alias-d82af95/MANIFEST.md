# T7: alias-safe member ownership, 2026-11-29

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- Purpose: evidence for tracked item T7. Before this change, member ownership
  was keyed by resolved path only. A hard link or a bind mount gives a second
  path to the same file, which was not detected.
- Source: `work/cwal-prototype` at `fd0f5ee` (CWAL source and harness
  unchanged since `d82af95`; the commits between record results and docs)
  plus the T7 change committed with this folder (`src/cwal/cwal.zig`,
  `src/cwal/cwal_tests.zig`, `prototypes/cwal/torture.py`).
- What the change does, in `acquireMembers`:
  - Each member is identified by device and inode (`statx` on Linux, `stat`
    elsewhere). Two members of one set that are the same file are a
    `ProtocolViolation`, as two identical paths already were.
  - A member with more than one hard link is refused with `MemberOwned` while
    the extra link exists. A link has its own `-wal`, `-shm` and `-cwal-*`
    names, so no per-path lock can see it. Refusing is portable; an flock on
    the member itself would conflict with SQLite's own locks on macOS.
  - A bind mount needs no new code: both paths reach the same directory, so
    the same `-cwal-own` file, and the existing identity record refuses the
    second set. The new torture cases confirm it.
  - Mutation hook `path-keyed-ownership` restores the old behaviour.
- Host: Fedora, Linux 7.2.15-300.fc45.x86_64, 8 cores, Zig 0.17.0.

## Claims and the logs that back them

| Log | Claim it backs |
|---|---|
| `zig-build-test.log` | Full gate `zig build test -Dexperimental-cwal`: 75/75 steps, 962/974 tests passed, 12 skipped, 12m12s. Six more than the previous 956/968: three new tests, each in the plain and the hooks build |
| `torture.out` (from `torture.sh`) | Integrated debug hooks build (`zig build -Dimpl=integrated -Dtest-hooks=true -p zig-out-int-dbg`, SHA-256 at the top of the log; the current source rebuilds to the same hash). Sections `ownership`, `delaypoints`, `readers`, `nreaders`, crash and `powerloss`, options of `t1-native.sh`. `RESULT PASS`, 19m47s |
| `torture.out`, ownership | 35 of 35 cases pass: the 17 T3 cases, 8 hard-link cases and 10 bind-mount cases. Both races `overlaps=0` |
| `torture.out`, bind mount | Run for real: `unshare -rm` works unprivileged on this host, and the first case confirms the same inode under both paths |
| `torture.out`, delaypoints | 7 of 7 cases pass |
| `torture.out`, readers and nreaders | Every cwal line `mixed` 0, `ckpt_violations` 0, `check=ok`; plain SQLite `mixed` 666 to 1224 and three `torn transactions=1` lines (expected: plain WAL has no cross-file atomicity) |
| `torture.out`, crash and powerloss | cwal 1678 events, 0 failures, recoveries none 1527 / rollback 151; plain 1340 events, 135 failures; power loss during recovery 20 torn states, 4320 runs, 0 failures |
| `mutate.out`, `mutate-source.log` (from `mutate.sh`) | Source mutation `path_keyed = true`: `test-cwal` and `test-cwal-hooks` each fail the three new tests; the file is restored after |
| `mutate.out`, `mutate-torture.log` | `CWAL_MUTATE=path-keyed-ownership`, section `ownership`: `RESULT FAIL`, 7 failed cases. Six hard-link cases: a second set opens a hard-linked member while the first holds it, and a WAL appears under the link's name. One bind-mount case: one file listed twice in a set. The other bind-mount cases still pass, because the shared `-cwal-own` file refuses them without the T7 code |

## What this run does not cover

- A member renamed or replaced by another file while a set has it open is
  not detected.
- A hard-linked member is refused for as long as the extra link exists, not
  only while another set uses it. Migration publication keeps hard-link
  witnesses until cleanup; the docs already say not to open the published
  main before cleanup.
- Bind mounts are covered by torture only (they need a mount namespace); the
  unit tests cover hard links.
- One host and filesystem (Linux, x86-64). macOS and ARM64 Linux have not run
  the T7 code.
- The reduced options above, not the full defaults of `torture.py`.
- `powerloss` simulates lost and torn unsynced writes in the harness; it does
  not test a real power cut.
