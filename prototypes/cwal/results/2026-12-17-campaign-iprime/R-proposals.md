# R2, R5 and R6: proposals (written before the runs)

Each of these needs a harness change, so per the request none was started
before approval. The maintainer approved all three on 2026-12-17; they were
then implemented on their own branches and run. `MANIFEST.md` describes what
was implemented and run, and how it differs from these proposals. The text
below is kept as it was written.

## R2. Failure after the WAL sync and before publication; BUSY at commit

What I′'s hooks build already covers: the `window-open` fail tag
(`fb2f072:src/cwal/cwal.zig` 2731, in `startPublication`) fails a commit
after a member's WAL sync succeeded and before that member publishes. The
2026-12-06 campaign ran it (`readdep`, logs `E2-readdep-*`), so it is
existing evidence and was not rerun.

Not covered, because no hook exists:

1. A failure inside SQLite's `sqlite3WalFrames` after `walSyncFile`. With
   SQLite 3.53.4 the post-sync steps are `walLimitSize` (only when the WAL
   restarted with `journal_size_limit` set; it goes through `xTruncate`,
   which already has the `truncate` tag) and `walIndexAppend`, whose
   wal-index growth calls `xShmMap`. `ioShmMap` (cwal.zig 1258) has no fail
   tag. Padding frames are written before the sync, not after.
2. `SQLITE_BUSY` at commit. In WAL mode the write lock is taken at the first
   write, so a commit-time BUSY can only come from a lock taken during the
   commit (`walRestartLog` at the first frame of a commit takes the WAL read
   locks exclusively). Whether SQLite then fails the commit or retries
   internally must be verified first; the earlier campaign recorded "argument
   only".

Proposed diff (test hooks only, in `src/cwal/cwal.zig`; `fault.shouldFail`
returns false at compile time without hooks):

```zig
 fn ioShmMap(file: [*c]c.sqlite3_file, page: c_int, size: c_int, extend: c_int, out: [*c]?*volatile anyopaque) callconv(.c) c_int {
     const f = asFile(file);
+    if (extend != 0 and fault.shouldFail("shm-map")) return c.SQLITE_IOERR_SHMMAP;
     const rc = realMethods(f).xShmMap.?(f.real, page, size, extend, out);
```

and in `ioShmLock`, for an exclusive lock request while the writer is in a
commit, `if (fault.shouldFail("shm-lock-commit")) return c.SQLITE_BUSY;`.
Then `torture.py` gains these two tags in the scripted `solosync`/`readdep`
cases and in `readdepcrash` (process kill and simulated power loss after
each). `shm-map` needs a commit that grows the wal-index (more than 4062
frames since the last restart: the first wal-index page holds 4062 frame
entries), so the scripted case must write enough frames first.

Conflict to decide: the request says "nothing under `src/` may change" for
R2–R6, and also allows "a diff confined to test hooks" proven by an E0d
comparison. The fault hooks of the integrated build live in
`src/cwal/cwal.zig`, so R2 cannot be done without a test-hook-only change
under `src/`. Proof plan: the same function-level `e0d_compare.py` of
nohooks ReleaseFast and ReleaseSafe against I′, expecting 0 differing
functions.

## R5. #303 cost benchmark through `zova.Database` on I′

`bench/commit_modes.zig` (60c5917, on `origin/work/303-commit-modes-bench`)
does not build against I′: it creates N stores with `db.bindNamedStore` and
`db.storeView(kind, name)` and uses `StoreView.vectors()`/`.graphs()`. None
of these exist at fb2f072 (I′ has one bound store per kind:
`bindGraphStore`, `bindObjectStore`, `bindVectorStore`). So:

- a port must rewrite the bench's store setup and writer/reader views to the
  1.6 API (bench file only, no `src/` change), and
- the #303 store-count matrix collapses to at most 4 members (main plus the
  three bound stores), so its larger store counts cannot run on I′.

`setCommitProtocol(.cwal)` exists at fb2f072 (zova.zig 1339). The build step
(`build.zig` +14 lines on that branch) would also have to be added to I′'s
`build.zig`, which is outside `bench/` and `scripts/`.

## R6. False recovery refusal with unchanged-page rewrites (#327)

The existing `torture.py` workloads never rewrite a page with unchanged
content. Proposal (`torture.py` only; the binary is unchanged, so no E0d
comparison is needed): a new section `samepage` that, on 2 and 3 members,
runs cross-member transactions through `nexec` that include
`update m<i>.x set a = a where k = ?` (a page rewrite with identical bytes)
next to real changes, then:

- kills the writer at every commit-boundary event (`CWAL_CRASH_TAG` with the
  `nfiles` tag list, sampled to 300 per group), and repeats with
  `CWAL_POWERLOSS=1`;
- opens the set alone (recovery) and records `CommitSetNeedsRepair`
  refusals;
- for each refusal, reads every member with CWAL disabled (`ncheck --mode
  plain` on a copy) to confirm the on-disk state is a valid commit prefix,
  and checks that no torn state was served before the refusal.

`R6.csv`: members, fault kind, kills, refusals, valid-state confirmations,
torn. `4346e21` is not ported.
