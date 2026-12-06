# E3 code audit: paths that can leave a failed single-member commit frame past mxFrame

Line numbers are in `src/cwal/cwal.zig` of the I′ harness commit (I′ = 07597a0 plus
test-hook probes, which compile out without test hooks). SQLite line numbers are in
`vendor/sqlite3.53.4/sqlite3.c`.

The fix discards in `rollbackHook` (2784): `!cross and any_commit_frame` calls
`discardFailedCommit` (2794 → 2603). `any_commit_frame` is set in
`observeWalWrite` (2673) when a commit-frame header is written, before the
write itself can fail (`ioWrite` 1132 runs before the injected failure), so a
failed commit-frame write also counts.

The rollback hook runs from `sqlite3RollbackAll` (188906) only when some b-tree
is still in a write transaction or autocommit is off. A failed COMMIT or a
failed autocommit statement reaches it from `sqlite3VdbeHalt` (91303 after
`vdbeCommit` fails; 91256 for IOERR/FULL/NOMEM/INTERRUPT of the statement).
Measured in `E3-api-paths-*.out`: the discard runs inside the failing COMMIT on
every API path, before the application acts.

| Path | Where | Reaches the discard? | Tested by |
|---|---|---|---|
| Commit-frame WAL sync fails | `ioSync` 1173-1182 returns IOERR_FSYNC; `failSync` (power loss) persists a random subset | yes: COMMIT fails → `sqlite3RollbackAll` → `rollbackHook` | E1, E2 `sync-wal`, E3 API paths, E3 crash points |
| Commit-frame write fails (EIO or FULL) | `ioWrite` 1121-1143 (prefix of sectors may land) | yes (`any_commit_frame` set before the failure) | E2 `write-wal`; FULL in E3 readdep `CWAL_FAIL_KIND=full` |
| Window cannot open after a successful sync | `ioSync` 1200 → `startPublication` 2723 returns false (no wal-index header). Frame is durable here | yes, same hook path; injected via test-only tag `window-open` (2731) | E2/E3 `window-open` case |
| Failure after the sync, before publication | SQLite `walFrames`: padding write after the sync point (71713-71718), `walLimitSize` (71733, error ignored by SQLite), `walIndexAppend` → `xShmMap` growth (71745) | an error there fails the commit and reaches the hook the same way | **untested**: no fault hook on `xShmMap` (1258) or on padding writes after the sync point |
| BUSY at commit | `vdbeHalt` 91297: BUSY returns before rollback only for read-only statements; a writer's commit takes the WAL write lock at its first write, so commit-time BUSY does not write a commit frame | n/a (no frame written) | argument only |
| Cache-spill frames (no commit flag) | `ioWrite`: non-commit frames do not set `any_commit_frame` | not needed: WAL recovery accepts frames only up to a valid commit frame; the next writer open truncates them (`discardUnpublished` 2590, called 1919) | existing `crash`/`recovery` sections (not spill-specific) |
| Connection close after a failed commit | `close` 2114 → `sqlite3_close_v2`; the commit already rolled back | discard already ran in the COMMIT; if it had not, the next writer open's `discardUnpublished` truncates | E3 API paths "close" rows (1,0 also under `no-rollback-discard`) |
| **VACUUM of a member** | `beginVacuum` 2808 approves the commit (`in_commit`, solo); `endVacuum` 2820 closes the window and clears `in_commit` **without a discard**. SQLite `sqlite3RunVacuum` commits at the b-tree level; after a failed copy no b-tree is in a write transaction and `autoCommit` is 1 (161872), so `sqlite3RollbackAll` does not call the rollback hook | **no** | E3 API paths VACUUM rows: VACUUM fails at its commit-frame sync (position 3), a later m1 commit, crash: recovery restores the failed VACUUM (`freelist_count` 51 → 0) |
| VACUUM INTO | `beginVacuum(false)`: writes only the output file | n/a | argument only |
| Failed discard | `discardFailedCommit` 2607-2611: truncation error marks the set broken | yes | E2 sticky `rollback-truncate` / `rollback-fsync`, E3 crash points |

## VACUUM finding (Zova)

- Bug: a VACUUM whose commit fails after writing its commit frame is restored
  by recovery after a crash, behind later commits on other members.
- Cause: `endVacuum` (2820) never calls `discardFailedCommit`, and SQLite does
  not call the rollback hook for a failed VACUUM commit.
- Impact: suspected benign for data. VACUUM does not change logical content, so
  every row read before and after is the same. The page layout, free-page count
  and file size come back from a statement that reported an error. Zova's
  public `vacuum` path uses it (`src/zova.zig` 1533 → `src/database/cwal_set.zig` 322).
- Fix (simple, not applied: out of scope for requalification): in `endVacuum`,
  when `in_commit and any_commit_frame` and phase two did not run, call
  `discardFailedCommit` before closing the window.
- Evidence: reproduced at one failure position (3) on 2 members, crash end
  only; not swept under power loss or with a later commit on main.
