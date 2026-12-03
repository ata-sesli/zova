# CWAL integration design (#260)

Status: experimental integration approved (2026-11-26). The design and the
frozen baseline are approved, and so are the §12 decisions. Production
release is a separate gate. This note records the frozen prototype baseline and the
design for putting CWAL into Zova. It is an engineering plan, not user
documentation.

CWAL (`prototypes/cwal/`) gives a WAL-mode set of SQLite files cross-file
crash atomicity and consistent cross-file snapshots. In Zova, that set is a main
`.zova` file and its bound object, vector and graph stores. Its protocol,
invariants and review are in `prototypes/cwal/README.md` and `REVIEW.md`.
This note does not change the protocol. Integration changes only where it
hooks into Zova.

## 1. Frozen baseline

The baseline is commit `77c5b5a` on `work/cwal-prototype`: the prototype as
reviewed in section 8 plus the R1–R3 fixes. Integration starts by porting
`prototypes/cwal/src/cwal.zig` from this commit, unchanged in behavior,
together with the T2/T3 additions (member ownership and the same-set
heads check, §2). Later
protocol changes need a concrete integration requirement, and must rerun the
suites and mutation sweep below against the changed code.

Tagged `cwal-prototype-baseline` (local tag, not pushed).

| Item | Value |
|---|---|
| Commit | `77c5b5aba1f341c388b288b63316caa863275873` |
| SQLite | 3.53.4 (vendored), built with `SQLITE_ENABLE_SNAPSHOT`, `SQLITE_MAX_ATTACHED=31` |
| Zig | 0.17 |
| Binary SHA-256 prefix, Debug | `fae20388412b758a` |
| Binary SHA-256 prefix, ReleaseSafe | `24bfbf761ed838b3` |
| Binary SHA-256 prefix, ReleaseFast | `0dbb0ed97df94063` |

The hashes are for this host's builds (Linux x86_64) and identify the
binaries the post-fix runs below used. They are not reproducible-build
claims.

### Post-fix regression and mutation results

Run on 2026-11-26 on tmpfs with 8 jobs, using the three binaries above.
The scripts, binary hashes and host details are in
`prototypes/cwal/results/2026-11-26-postfix-77c5b5a/`; the raw logs are on
branch `archive/cwal-evidence` at `ded32bb`, same path.

**Regression.** All 29 torture sections ran with reduced samples (the
options in `prototypes/cwal/REVIEW.md`, "Build modes"):

| Build | Time | Result |
|---|---|---|
| Debug | 19.6 min | PASS |
| ReleaseSafe | 19.0 min | PASS |
| ReleaseFast | 18.9 min | PASS |

In every build:
- No CWAL result line has a mixed read, a checkpoint violation or a
  failed check.
- All 70 enforcement cases pass.
- Crashed sets: no tear and no partial refusal for any of the 15
  outsiders. The two R1 outsiders are refused in all 13 torn sets they
  reach.

**Model check.** `model.py` passes (114 s). The correct protocol has no
violation. With foreign checkpoints it has no violation and 706
refusals. All 11 protocol mutations and the 3 counter orderings are
caught.

**Mutation sweep.** Run on ReleaseSafe with the sections and options of
REVIEW.md, "Mutation results". The unmutated control passes.
- Detected: 17 of the 18 defect mutations.
- `no-ckpt-skip` (control) passes.
- `no-late-alone` was detected in ReleaseSafe this time, and in Debug.
- `no-cross-flag` was **not detected** with 10 survivor trials.

Rerunning `no-cross-flag` with 40 trials detects it in both the post-fix
binary (4 of 40 trials fail the check, 90,347 mixed reads) and the pre-fix
binary (3 of 40). So the miss is the sample size, not a regression: each
trial catches the mutation only when the writer kill lands inside a
cross-file window, roughly one trial in ten. Section 8's run also caught
it in only 1 of 10. Integrated qualification should run this mutation
with at least 40 trials.

Like `no-late-alone`, `no-cross-flag` depends on a race. Both need
deterministic delay-point tests (T2).

## 2. Tracked open items

These stay open until closed with evidence. Each phase that touches the
area must report on it.

| Id | Item | State | Closing evidence |
|---|---|---|---|
| T1 (R5) | Native ARM64 validation. The checkpoint counter relies on two `xShmBarrier` calls; qemu runs used x86 ordering. | Closed on the integrated build (2026-11-29). Native ARM64 Linux (three build modes, two runs) and Apple Silicon macOS both show 0 checkpoint violations, and the `no-ckpt-validate` mutation is detected in every build mode. **Native ARM64 Linux**, "CWAL ARM64" workflow, `ubuntu-24.04-arm`, Neoverse-N2, Debug, ReleaseSafe and ReleaseFast, full `prototypes/cwal/t1-native.sh`: run 46264235422 at `d82af95` — `zig build test-cwal -Dexperimental-cwal` passes and `ownership`, `delaypoints`, `readers`, `ckptreset`, `closeckpt`, `nreaders`, crash with recovery and `powerloss` pass with 0 CWAL failures; `ckptrace` run 4 times per mode shows 0 violations in 136, 221 and 242 checkpoint races; `no-ckpt-validate` is detected (42, 61 and 57 violations). Results (raw logs on branch `archive/cwal-evidence` at `ded32bb`): `prototypes/cwal/results/2026-11-29-linux-arm64-ci-d82af95/`. Run 46294936560 at `8825083` (after T7, T8 and the bindings work) — the same sections pass with 0 CWAL failures; 0 violations in 118, 196 and 231 checkpoint races; `no-ckpt-validate` detected (30 in 30, 49 in 53 and 50 in 51 races); the bind-mount ownership cases were skipped, because the runner refuses unprivileged user namespaces. Results (raw logs on branch `archive/cwal-evidence` at `ded32bb`): `prototypes/cwal/results/2026-11-29-linux-arm64-ci-8825083/`. **Apple Silicon macOS**, integrated build at `8825083` with the harness fixes `6d38150` and `d3ba012` (Apple M1, macOS 15.7.8): Debug ran the full `t1-native.sh` on APFS on an external disk; every section passes (`ownership` after a rerun with the `unshare` guard), 0 violations in 115 checkpoint races. ReleaseSafe and ReleaseFast ran the ordering sections (`ownership`, `readers`, `ckptreset`, `closeckpt`, `nreaders`) and `ckptrace` on a 2 GiB APFS RAM disk: 0 violations in 248 and 262 races. `no-ckpt-validate` detected in each mode (6 in 14, 48 in 54, 58 in 69 races). Results (raw logs on branch `archive/cwal-evidence` at `ded32bb`): `prototypes/cwal/results/2026-11-29-macos-arm64-8825083/`. Earlier prototype evidence on Apple Silicon (2026-11-27, `0f418a0`): the ten torture sections pass in all three modes; 0 violations in 4,273 checkpoint races; `no-ckpt-validate` detected in every mode (`prototypes/cwal/results/2026-11-27-macos-arm64-0f418a0/`, `prototypes/cwal/results/2026-11-27-macos-arm64-release-0f418a0/`). **Limits kept:** on macOS the release modes ran the ordering sections only (no `delaypoints`, crash, recovery or `powerloss`); the Debug race counts on macOS were low (115, and 14 in the mutation run); Python and JavaScript were not run on macOS against a CWAL library (Rust and Go were); bind-mount ownership ran on x86-64 Linux only; the macOS directory-sync question (§11, phase 7 status) stays open for the production gate. Zero violations shows none was observed, not that none is possible. | Torture `readers`, `ckptrace`, `ckptreset`, `closeckpt`, `nreaders` and the crash sections pass natively on ARM64 Linux (`ubuntu-24.04-arm` is already a CI runner) and on Apple Silicon macOS, plus a mutation run of `no-ckpt-validate` detected there. |
| T2 (R3) | R3 timing case: a foreign checkpoint of a torn commit, combined with the last other handle closing during this handle's open. On the shared path the heads were read only when no other handle of the process was registered, so a handle of another set in the same process left this undetected. | Closed in the prototype (2026-11-26) | Torture section `delaypoints`: a pause point (`CWAL_PAUSE_AT=open-shared`) and two crash probes (`commit-sync-first`, `commit-sync-next`) make R3, `no-late-alone` and `no-cross-flag` deterministic. The shared path now skips the heads only when another handle of the same set is open in the process; member ownership (T3) makes that safe. `no-cross-flag`, `no-late-alone`, `no-early-heads` and `heads-process-wide` are each detected. R3 needs a lost seqlock page to be reachable (REVIEW.md R3). Results (raw logs on branch `archive/cwal-evidence` at `ded32bb`): `prototypes/cwal/results/2026-11-26-t2t3-3498a53/`. |
| T3 (R4) | Member ownership was decided per main file. | Closed in the prototype (2026-11-26) | Per-member `flock` ownership with a recorded set identity (§3). Torture section `ownership`: cross-process and same-process refusals (`MemberOwned`), same-set sharing, release on kill, and a two-set open/close race with no overlapping intervals; `no-ownership` is detected. Same results directory; raw logs on branch `archive/cwal-evidence` at `ded32bb`. |
| T4 | Endurance, accelerated (redefined 2026-11-28; it was 12–24 h sustained workloads, deferred from section 7, which cannot be run). A long run would catch counter wraparound, slow growth (WAL size, memory, open files), rare races and long-lived readers; each is reached faster on purpose. Not covered: effects of real elapsed time on the disk (ageing, fragmentation, SSD slowdowns), listed as a known gap at the production gate. | Deferred until a further decision by the maintainer (2026-11-29); not planned or run now. | On the integrated implementation, not the prototype, in under an hour on one machine or one CI job: (1) transaction number, writer epoch and checkpoint counters started just below their limits by a test hook, then commits, recovery and checkpoints across the wrap; (2) a reader held open for several minutes under writes, then released, after which checkpoints reach the WAL end and the WAL restarts; (3) a soak of about 60 minutes at high writer and reader rates, on a CWAL set and an equal plain WAL set, sampling WAL size, RSS, open file descriptors and checkpoint completion, where each levels off within the agreed T8 bound and none keeps rising over the final third; `check --deep` passes at the end. Raw samples kept on an archive branch, with the manifest under `prototypes/cwal/results/`. |
| T5 | Windows: no Windows VFS or lock layer exists. | Deferred; out of scope for the experiment (§9). | — |
| T6 (R6) | Suspected from code reading: an outside connection that opens a member after recovery read its wal-index heads, checkpoints the torn commit and exits without closing can leave recovery with stale heads, so the torn commit stays in the database file. | Confirmed and fixed in the prototype (2026-11-26). Confirmation on the integrated build is deferred until a further decision by the maintainer (2026-11-29); not planned or run now. | Reproduced deterministically with pause points `recover-begin` and `recover-truncate` (0 / 3 before the fix, outsider dying and staying open). Fix, recovery only and only for a torn set: each member to truncate is opened in exclusive locking mode, which keeps every other connection from reading or checkpointing it until the truncation; under that lock recovery rereads the marker and the `-shm` and compares the database file's root page with the torn commit's copy. An outsider holding the member open makes the open fail with `ProtocolViolation`. Clean opens and steady state are unchanged. Mutations `no-root-check` and `no-repair-lock` are each detected; the model's foreign-checkpoint-with-power-loss run now passes. Remaining case, a checkpointer that died after a partial copy, before the root page and before advancing `nBackfill` (2026-11-27): reproduced deterministically in `src/cwal/cwal_tests.zig` from a crash image (recovery reported `rollback` but main kept the torn row: main 2 rows, store 1, `integrity_check` ok). Candidate fix, recovery only: `tornPageCheckpointed` refuses the open when a page of the torn commit that has no earlier frame in the WAL, within the kept database size, equals the torn frame in the database file; a copied page that does have an earlier frame is harmless and is rolled back (second test). Mutation `no-torn-page-check` is detected. A prototype torture run with the check added refused no valid crash state (every deterministic line identical to the R6 run). Results (raw logs on branch `archive/cwal-evidence` at `ded32bb`): `prototypes/cwal/results/2026-11-26-r6-2d00c0d/`, `prototypes/cwal/results/2026-11-27-r6-partial-a0f73da/`. The candidate fix closes the reproduced case; the case stays open until the phase 7 torture runs confirm it on the integrated build. |
| T7 | Alias-safe ownership. Ownership is keyed by resolved path, so a hard link or a bind mount of a member gives a second path to the same file and is not detected. | Closed on the integrated build (2026-11-29, on `d82af95`'s CWAL source) | `acquireMembers` identifies each member by device and inode (`statx` on Linux, `stat` elsewhere) before taking any lock: two members of one set that are the same file are a `ProtocolViolation`, and a member with more than one hard link is refused with `MemberOwned` while the extra link exists. A link has its own `-wal`, `-shm` and `-cwal-*` names, so no per-path lock sees it; refusing it is portable, where an `flock` on the member would conflict with SQLite's locks on macOS. A bind-mounted member directory reaches the same `-cwal-own` file, so the existing identity record refuses it. Three new unit tests in `src/cwal/cwal_tests.zig` (one file twice in a set through a hard link; a hard-linked member refused until the link is removed; one file in two sets through a hard link, refused while the first set is open, with no WAL created under the link's name). Torture `ownership` gains 8 hard-link cases and 10 bind-mount cases, run in a user and mount namespace (`unshare -rm`); all 35 cases pass, and `delaypoints`, `readers`, `nreaders`, crash and `powerloss` pass with 0 CWAL failures; `zig build test -Dexperimental-cwal` passes (962/974, 12 skipped). Mutation `path-keyed-ownership` is detected: the three unit tests fail in both builds and torture fails 7 cases (6 hard-link, 1 bind-mount). Not covered: a member renamed or replaced while a set has it open; macOS and ARM64 Linux have not run the T7 code. Results (raw logs on branch `archive/cwal-evidence` at `ded32bb`): `prototypes/cwal/results/2026-11-29-t7-alias-d82af95/`. |
| T8 | WAL growth. In the prototype's soak runs CWAL completed fewer checkpoints than plain WAL (50–77% against 87–97%), and its WAL reached 2–2.5 times plain's size. An accelerated run (30 writer ops/s, 16 readers, 10 minutes) levelled at 47 MB against plain's 21 MB, with 37% of CWAL's checkpoint runs completing against 82% of plain's (`prototypes/cwal/README.md`). Latency, CPU, disk bytes and `wcheck` matched. Probable cause, not verified: a read that starts during a publication window opens a snapshot at the pre-commit headers and holds a read mark on older frames, so checkpoints stop short of the WAL end and the WAL cannot restart. | Closed on the integrated build (2026-11-29, `ab05be4`) | Cause confirmed and refined with checkpoint-progress instrumentation (`notes/cwal-t8-candidates.md`): a WAL restarts at the writer's first frame of its next transaction, and for every member written after the one whose sync opens the publication window that frame falls inside the window, where readers that opened pre-window snapshots hold read marks 1..4 and refuse the restart. Fix, now the CWAL writer's production behavior: non-blocking pre-publication WAL resets of fully checkpointed non-main members (`notes/cwal-t8-reset.md`), plus the writer-owned guard, whose snapshot read marks refuse the restart so the window still admits readers; the guard runs only with the resets, and its size cap is off by default (`notes/cwal-t8-guard.md`). The publication-window protocol is unchanged. Agreed bound met: peak WAL 0.91–0.94× plain against a limit of 1.25×, mean WAL 0.63–0.65×, steady read p99 95–102% of plain, waiting reads 0 at a fixed rate and 2 in about 144,000 closed-loop reads; ext4 and XFS show more WAL extend writes but no throughput or latency cost. Qualification (`notes/cwal-t8-guard-qualification.md`): guard lifetime on every exit path including empty transactions, 15 of 15 mutations detected, torture with 0 CWAL failures, `zig build test -Dexperimental-cwal` passing. Known cost: CWAL writes about 13% more WAL per op than plain; WAL growth under continuously overlapping long readers is SQLite's checkpoint starvation, the same in every mode. The 60-minute soak stays with T4. |

## 3. Exclusive member ownership

**Problem.** CWAL's lock files, seqlock page and checkpoint counter live
next to the main file. A member file used by two sets, or a main file
opened with two different member lists, lets one set's recovery truncate a
WAL that another set's handles are reading (R4).

**What Zova already gives.** A store is tied to one main file through
`store_id`, `bound_set_id` and the epoch in both the store's `_zova_meta` and
main's `_zova_bound_stores` row (`src/database/bound_stores.zig:92-117`).
Binding a store again writes a fresh `bound_set_id`, so the main file it was
bound to before fails to open (`src/zova.zig:2839-2848`). The member list is
therefore fixed by the main file, and Zova never opens one store with two main
files on purpose.

**Design.**

1. The CWAL set is exactly main plus the stores recorded in main's
   `_zova_bound_stores` at open, in a fixed order: main, object, vector,
   graph. Members that are not bound are absent. Today a set has at most
   four members. Native builds use `SQLITE_MAX_ATTACHED=30` (decision 8),
   so a set can grow to 31 members if more bound stores are added later;
   `max_members` in `src/cwal/cwal.zig` is 31 to match.
2. Recovery checks ownership **before** it truncates anything. Each store's
   `bound_set_id` and `store_id`, read through the recovery connection,
   must match main's row. A mismatch refuses the open (`ProtocolViolation`),
   so recovery never repairs a file that belongs to another set.
3. Every open owns each member before it takes the set's gate or runs
   recovery (implemented and tested in the prototype, T3). Per member,
   `<member>-cwal-own` is held shared by every handle of the owning set
   and records the set's identity (the members' resolved paths, in order).
   An opener decides under `<member>-cwal-mgate` (exclusive, held
   briefly): an exclusive non-blocking lock on `-cwal-own` means no owner,
   so it records its identity and keeps the lock shared; otherwise it joins
   only a matching identity and fails with `MemberOwned`. Locks are `flock`,
   per open file description, so handles in one process exclude each other
   too. This replaces the `fcntl(F_GETLK)` test first proposed for R4:
   `F_GETLK` sees only other processes' POSIX locks, at one instant, so it
   cannot serialise two openers. Ownership does not cover connections
   outside the protocol; recovery's repair lock (§8, T6) does. The
   protocol is unchanged. Aliases (T7): before taking any lock, the opener
   identifies each member by device and inode; two members of one set that
   are the same file are a `ProtocolViolation`, and a member with more than
   one hard link is refused with `MemberOwned` while the extra link exists,
   because a link has its own `-cwal-own` name. A bind mount reaches the
   same `-cwal-own` file, so the identity record already refuses it.
4. Lock-file names come from main's resolved path (as in the prototype).
   Store paths are stored verbatim and resolved against the process working
   directory (`src/database/paths.zig:111-125`), so two processes in
   different directories can resolve a relative store path to different
   files. Check 2 refuses that case. The docs will recommend absolute
   store paths for CWAL sets.
5. Bind, unbind and split change membership. On a CWAL set they need the
   set open alone (`-alive` exclusive), with nothing torn and every member
   fully checkpointed. A new member gets its marker table in the same
   operation (§6).

Tests:
- a store bound to a second main file (the first then fails open, as today);
- a hand-copied store with the same ids opened beside its original;
- a relative store path opened from two working directories;
- a store opened as a member of a second CWAL set while the first is open,
  in another process and in the same process: refused with `MemberOwned`,
  and no WAL changes (the prototype's `ownership` section, ported).

## 4. Transaction interception

**Today.** A transaction is one SQLite transaction on the handle's single
connection, across the attached schemas (`src/zova.zig:1119-1134`). Zova
installs no commit, rollback or update hooks and no persistent authorizer.

**Commit points.** On a CWAL set, every point where Zova ends a write
transaction goes through CWAL's commit, which writes markers when two or
more members are write-locked:

- `Database.commit` (`src/zova.zig:1247`);
- internal `beginImmediate` + commit scopes: batch mutations
  (`zova.zig:2699-2723`), object mutations (`src/object.zig:2228-2243`),
  bound graph mutations (`zova.zig:2674-2679`), `split`, `reclaimSpace`
  steps and fresh-build sessions (`src/c_api/fresh_build.zig`);
- `RELEASE` of an outermost savepoint that was opened in autocommit mode,
  which commits. Some of Zova's internal savepoints (extension lifecycle,
  plugin calls, vector history reads, KV and object mutations) can be
  outermost, so every `releaseSavepoint` goes through the commit path
  (phase 4). CWAL's commit hook still refuses a cross-file commit without
  markers, which catches any path missed here.

Object mutations call `sqlite.Database.commit` directly, not through the
`Database` facade. So the change sits one layer down, in `sqlite.Database`:
on a connection that has a CWAL coordinator attached, `commit` and
`releaseSavepoint` route through it. Notifications stay as they are:
`notifications.commit()` runs only after the CWAL commit succeeds.

**Read points.** CWAL readers must start through `beginRead` (seqlock and
pin, or snapshot open):

- Zova's internal read scope for multi-statement calls
  (`Database.beginRead`, `zova.zig:2686-2697`, a deferred `begin`) starts
  a CWAL read;
- `Database.begin` (deferred) on a CWAL handle also becomes `beginRead`, so
  a caller's read transaction sees all members at one commit;
- `beginImmediate` is a write transaction and needs no snapshot. On the
  writer it starts deferred, like `begin` (phase 4): `BEGIN IMMEDIATE`
  write-locks every attached member, which would make every commit
  cross-file.
- Zova's `savepoint` in autocommit mode on a reader starts the same read,
  with the `SAVEPOINT` statement as the transaction's first statement.
- A query (`SELECT`, `WITH`, `VALUES`) stepped in autocommit mode on a
  reader, through `sqlite.Statement` or `exec`, runs in a read of its own:
  SQLite starts each member's read only when the statement first touches
  that member, and a nested statement (an SQL function, a virtual table)
  can touch a member mid-statement, so a commit could land in between.

**Raw SQL.** Callers can run SQL through `exec` and `prepare` in every
binding.

- A cross-file write committed by SQL text (`COMMIT`, `END`, an outermost
  `RELEASE`, or an autocommit statement that writes two schemas) is refused
  by the commit hook. The error tells the caller to use Zova's
  transaction API.
- Single-file autocommit writes work unchanged (no markers needed).
- A single autocommit `SELECT` that reads several schemas gets one
  cross-file view (read points above). A transaction started by SQL text
  (`BEGIN`, an outermost `SAVEPOINT`) does not; see the phase 4 known
  limits.

No binding writes transaction control as SQL text; all of them call the C
ABI's begin, commit and rollback.

## 5. Private marker-table protection

- **Name.** `cwal_marker` becomes `_zova_cwal_marker`, inside Zova's private
  `_zova_` namespace. Conversion from plain SQLite already rejects `_zova_`
  names (`bound_stores.zig:263-277`), and so does the savepoint rule.
  Columns and rows are unchanged: row 0 holds `(txn, mask)` in every member,
  and row 1 holds the writer epoch in main.
- **Authorizer.** Zova installs `sqlite3_set_authorizer` only temporarily
  today, and always clears it to NULL afterwards (plugin storage and
  lifecycle in `src/extension_plugin.zig:464-465`, `527-528`, `557-558`, and
  `src/extension_operations.zig:30`, `40`). That would silently remove
  CWAL's authorizer. The fix is one persistent Zova authorizer per CWAL
  handle:
  - CWAL's denials come first: writes, DDL and triggers on
    `_zova_cwal_marker`; `journal_mode`, `locking_mode`, `synchronous` and
    `writable_schema` with a value; `ATTACH`, `DETACH` and `VACUUM`;
  - then an optional inner authorizer that the plugin code pushes and pops
    instead of calling `setAuthorizer` itself.

  `sqlite.zig`'s `setAuthorizer` routes through this layer, so no caller
  can clear CWAL's checks by accident.
- **Internal bypass.** CWAL's own marker updates, and the Zova operations
  that must attach, detach or vacuum (§6), suspend the CWAL checks for
  their own statements only, as `Conn.commit` does in the prototype.
- **Second layer.** The VFS commit-frame guard still refuses a WAL commit
  frame that no approved commit wrote. The Zig escape hatch
  (`sqlite_db.handle`) can replace the authorizer, and the frame guard
  catches the commits that follow. The C ABI and the bindings expose no
  raw `sqlite3*`.
- **Visibility.**
  - `zova info`, `doctor` and the schema listings treat
    `_zova_cwal_marker` like any other private table.
  - Exact-schema validation adds it to each member's expected schema when
    the set is in CWAL mode (§7).
  - Backup, compact and migrate outputs that leave CWAL drop it (§6).

## 6. Maintenance operations

**Secondary connections.** Several operations open extra SQLite
connections. On a CWAL set each of these must either go through the CWAL
VFS as a reader, whose checkpoints are refused by the gate, or be opened
read-only. A read-write plain connection to a member is an outsider: it
can checkpoint a torn commit when it closes. These connections are:

- migration: the lock connection, sources and staging (`zova.zig:718-775`);
- backup and compact destinations (`zova.zig:1721`, `2760`);
- CLI diagnostics (`src/cli/diagnostics.zig:191`);
- salvage.

| Operation | Today | On a CWAL set |
|---|---|---|
| `backupTo` / `zova backup` | Backup API main→main under a held read snapshot, then stores copied in by SQL and their rows deleted (`zova.zig:1716-1728`, `2757-2804`) | Hold one CWAL `beginRead` across the main copy and the store copies, so the backup is cross-file consistent (an improvement on WAL today). The output is a single file: drop `_zova_cwal_marker` and the CWAL meta key in the destination. |
| `compactTo` | `VACUUM INTO`, then stores copied in (`zova.zig:1757-1781`) | `VACUUM INTO` cannot run inside a transaction, so it runs on the writer handle, the set's one writer: no other commit can land between the main copy and the store copies. Internal bypass for `VACUUM INTO` (it writes only the destination). Drop the marker table in the output. A reader returns `ReadOnly`. |
| `vacuum` (in place, main only) | Plain `VACUUM` (`zova.zig:1312`) | Run as the writer, with the authorizer suspended and the commit marked approved as a single-file commit, so the frame guard accepts it and the solo publication window still opens. Needs a dedicated test: VACUUM skips the commit hook. |
| `reclaimSpace` | `incremental_vacuum` per member, one immediate transaction per step | Unchanged: each step is a single-file commit through the normal path. |
| `checkpoint` | `sqlite3_wal_checkpoint_v2` per schema | Allowed on the writer handle outside a commit. On a reader handle it returns busy (checkpoint gate), so the docs say to checkpoint from the writer. |
| `setJournalMode` | Switches every member together | `wal` changes nothing and returns the modes; another mode returns `Misuse`. Leaving WAL requires disabling CWAL first (§7). A reader returns `ReadOnly`. |
| `migrate` | Copy-forward, stores first and main last (`zova.zig:667-808`) | The lock connection is a CWAL writer handle, so no commit happens during the copy. Sources are read through CWAL readers or read-only connections. The output set is a new set: it keeps CWAL mode, with fresh markers and epoch 1. Leftover `-wal`/`-shm` handling in `migration_publication.zig:125-140` also covers the `-cwal-*` sidecars. Applies from the next format change; while format 15 is current, a CWAL source returns `NoMigrationPath` (phase 5). |
| `bind` / `unbind` / `split` | `bind` writes store meta and main's row as separate autocommit statements (`zova.zig:2841-2848`) | `Misuse` on a CWAL handle (decision 10): disable CWAL, change the members, enable again. |
| `validate`, `check --deep`, `doctor` | Read-only checks per schema | Also report CWAL state per member (marker, seqlock parity, broken flag, writer present), and run inside one `beginRead`. `doctor` reports a torn or broken set; it does not repair it. |
| `salvage` | Read-only source, new destination | On a set that refuses to open, salvage opens every member read-only outside the protocol (no recovery, no checkpoint) and reports which members hold the newest marker. The destination is not CWAL. |
| Fresh-build sessions | `beginImmediate` + commit | Commit through the CWAL path (§4). Usually main only, so single-file. |
| `restore`, `convertSqliteToZova` | Write a new file | Output is not CWAL. |

## 7. Storage compatibility

**Enabling is explicit and stored in the file.** CWAL mode is a property
of a set, turned on by an explicit call on a set opened alone. It is
recorded durably in three places:

- the marker table in every member;
- `_zova_meta` key `commit_protocol = 'cwal-1'` in main;
- a raw-readable flag (below).

Disabling checkpoints every member fully, drops the marker tables, clears
the key and the flag, and leaves the set in WAL mode.

**Detection before SQLite opens.** CWAL must run recovery, and capture
every member's `-shm` head, before SQLite maps any member (README,
"Foreign checkpoints"; R3). So the open path must know a set is CWAL
before opening it through SQLite, and `_zova_meta` cannot tell it: its
current value may be in the WAL. Decided (§12): the flag is SQLite's
`application_id` header field. Zova does not set it today (no references in
`src/`).
- The open path reads main's first 100 bytes raw. If `application_id`
  holds the CWAL value, it takes the CWAL path: lock files, `-shm` heads,
  recovery, then SQLite.
- After SQLite opens, the open path compares the raw value with
  `pragma application_id`. They differ only when a transition committed
  the flag to the WAL but crashed before checkpointing it. That case is
  handled under the transition rules below.

**Crash-safe transitions.** The flag is the single commit point of
enabling and of disabling. Both run on a set opened alone, by its one
writer.

Enable:
1. Set `commit_protocol` in main, then create `_zova_cwal_marker` in every
   member. These may be separate commits, but the key commits before any
   marker table (decision 9), so a marker table never exists without it.
2. Run a full `TRUNCATE` checkpoint of every member.
3. Set `application_id` in main: one single-file commit.
4. Run a `TRUNCATE` checkpoint of main, so the raw header shows the flag.

Disable:
1. Run recovery, then a full `TRUNCATE` checkpoint of every member.
2. Clear `application_id` (one commit), then run a `TRUNCATE` checkpoint
   of main.
3. Drop every marker table, then clear `commit_protocol` (decision 9).

Reconciling at open:
- **Raw flag clear, SQLite flag clear.** A plain set. Marker tables or the
  meta key left without the flag are an interrupted enable, or the tail of
  a disable. The next writable open removes them. No CWAL commit ever ran
  without the raw flag, so nothing depends on them.
- **Raw flag clear, SQLite flag set.** Enable crashed between steps 3 and
  4. Every member was already checkpointed and holds its marker table, and
  no handle has opened the set as CWAL. The opener finishes step 4 and
  reopens on the CWAL path.
- **Raw flag set, SQLite flag clear.** Disable crashed between its commit
  and its checkpoint. The open runs the CWAL path, including recovery,
  then finishes the checkpoint and the rest of the disable.
- **Raw flag set, a member without its marker table.** Cannot happen by
  construction. The open refuses with `ProtocolViolation`
  (`CommitSetNeedsRepair` in Zova).

A crash test must kill each transition at every step and check that the
next open lands in one of these rows.

**Member list before SQLite opens.** Main's `_zova_bound_stores` holds the
member list. Proposed order:
1. take `-gate` and `-alive` (keyed by main's path only);
2. read main's `-shm` head;
3. open main through the non-checkpointing recovery connection and read
   the bound-store rows and main's marker;
4. read each store's `-shm` head;
5. open the stores' recovery connections.

Opening main in step 3 maps main's `-shm`, which is safe because the opener
holds `-alive` exclusively and step 2 already captured the head. This order
needs its own test, with a foreign checkpoint of main and of a store.

**Format.** Adding `_zova_cwal_marker` changes the exact schema
validation, so a CWAL set is a storage-format change (AGENTS.md):
- exact-schema validation accepts the marker table only when
  `commit_protocol` is set;
- retained fixtures cover a format-14 set, and a CWAL set both clean and
  torn;
- `docs/storage-compatibility.md` records the rule.

Older Zova versions must not open a CWAL set as plain WAL: they would act
as outsiders and could checkpoint a torn commit. A format value they
classify as `unsupported_future` gives that for free
(`src/database/format.zig:12-46`).

**Decided (§12):** format 15, with 14→15 a no-op migration and CWAL
optional within 15. The bump lands with the open-path phase, not before.

**Other on-disk effects.**
- Five sidecars sit beside main: `-cwal-snap`, `-cwal-alive`,
  `-cwal-writer`, `-cwal-live` and `-cwal-gate`.
- CWAL needs every member in WAL mode with `synchronous=FULL` or `EXTRA`.
  Zova leaves `synchronous` at SQLite's default today
  (`docs/concurrency.md`). On a CWAL set it sets FULL and refuses lower.
- Read-only handles need a writable directory or existing sidecars, as
  WAL needs already.

## 8. Recovery

- **When.** At open, when the handle gets `-alive` exclusively (the
  prototype's rule). It runs before Zova's own open validation
  (bound-store ids and epochs, schema). The epochs are mirrored in the same
  transaction as the data, so a torn commit shows up as an epoch mismatch
  (`BoundStoreInvalid`) if validation runs first. With CWAL, recovery rolls
  the torn commit back, then validation passes.
- **Decision table.** Unchanged from REVIEW.md: the newest marker wins,
  and torn members are truncated to the start of their last commit. The
  open refuses with `ProtocolViolation` when the torn commit was already
  checkpointed by an outsider, or when markers are inconsistent. §3 adds
  the ownership and mapped-member checks, run before any truncation.
- **Repair lock (T6).** For a torn set, each member to truncate is
  opened in exclusive locking mode before the decision, and the lock is
  held until the truncation. Under it recovery rereads the marker and the
  `-shm` and compares the database file's root page with the torn commit's
  copy; a match means an outsider checkpointed it, and the open refuses
  with `ProtocolViolation`. It also compares every page of the torn commit
  that has no earlier WAL frame with the database file
  (`tornPageCheckpointed`), which catches a checkpointer that died partway
  through the copy. A torn page rewritten with unchanged content compares
  equal and refuses the open, a safe false positive. (Superseded by #327:
  Zova's object-store workload rewrites pages unchanged often enough that
  1 writer crash in 4 to 16 left the set needing salvage. A match now
  counts only if no lower page's database copy differs from its newest
  WAL frame, since a checkpoint copies pages in ascending order; the cost
  is that an outside checkpoint cut short by power loss can go
  undetected.) An outsider holding
  the member open also makes the open fail with `ProtocolViolation` after
  a 1 s busy wait. Reads under the lock go through the lock connection's
  file handle, because closing any other descriptor of the file drops the
  process's POSIX locks. Clean opens skip this step.
- **Errors.** CWAL's `Broken` (a crash mid-commit while other handles have
  the set open) and `ProtocolViolation` (cannot repair safely) need Zova
  errors and C ABI result codes. Proposal: `error.CommitSetBroken` (close
  every handle and reopen) and `error.CommitSetNeedsRepair`, as additive
  C ABI codes. This is an ABI extension and needs approval with the format
  decision.
- **Late alone path.** Ported as-is, with the same-set heads check (T2).
- **`MemberOwned`.** New in T3. It gets its own Zova error and a
  dedicated additive C ABI result code, exposed the same way in every
  native binding (approved 2026-11-26, §12).
- **Debug log.** `CWAL_DEBUG` becomes a test-only option. Production
  builds keep no per-open log file.

## 9. Platform qualification

| Platform | Experiment | Evidence needed |
|---|---|---|
| Linux x86_64 (ext4, XFS, btrfs, tmpfs) | Supported | Prototype results at the baseline. Rerun through the integrated code (§11). |
| Linux ARM64 | Supported once T1 closes | Native CI run on `ubuntu-24.04-arm` |
| macOS (Apple Silicon) | Supported once T1 closes | Native CI run on `macos-latest`. Check `flock` and `mmap` behavior on APFS, and SQLite's `fullfsync` setting. |
| Windows | Enabling CWAL fails with `Unsupported` | Needs a Windows VFS shim, `LockFileEx` instead of `flock`, and Windows shared memory. Separate project (T5). |
| Browser WASM (OPFS) | Not applicable | Forces `journal_mode=DELETE`, has no shared memory, and does not support bound stores. |
| 32-bit targets | Enabling CWAL fails with `Unsupported` | The seqlock page needs 64-bit atomics. |
| Network filesystems | Unsupported, documented | WAL itself requires one host. |

**Build.** Snapshot reads need `SQLITE_ENABLE_SNAPSHOT`, which Zova's
SQLite builds do not set. That copy of SQLite is built in several places,
and the flag must match across all of them:
- `build.zig:3-18`;
- `bindings/rust/zova-sys/build.rs`;
- the generated-C metadata and checks (`scripts/generated-c-metadata.py`,
  `scripts/check-generated-c.sh`, the sanitizer variant);
- `scripts/build-go-windows-archive.sh`;
- the Python and JavaScript snapshots, through their sync tools.

The flag adds API without changing behavior. Proposal: set it on every
native build, rather than only in experimental builds, so the generated C
does not fork. CWAL itself sits behind a build option,
`-Dexperimental-cwal`, off by default. With the option off, enabling CWAL
returns `Unsupported`, and opening a CWAL set refuses rather than opening
it plainly. The refusal uses the existing `UnsupportedZovaVersion`
(C ABI code 32), decision 9.

## 10. Binding behavior

- **No new open option.** All native bindings open through the C ABI and
  none opens its own connection. A CWAL set is detected at open (§7), so
  opening needs no new option.
- **Enabling.** One new C ABI call, wrapped in each binding:
  `zova_database_set_commit_protocol(handle, ZOVA_COMMIT_PROTOCOL_CWAL |
  NONE)`. It is an additive ABI change.
- **Errors.** The two new result codes map to each binding's error type.
  A cross-file commit refused because it came from SQL text surfaces as the
  existing misuse/constraint error, with a message naming the transaction
  API.
- **Transactions.** Unchanged API. `begin` gives a cross-file snapshot on a
  CWAL set. `commit` writes markers. Raw `exec("COMMIT")` across files is
  refused (§4).
- **Threads.** Each C handle serializes its calls with its own mutex
  (`src/c_api/handles.zig:44-52`). CWAL's in-process registry is global and
  already handles several handles per process (concurrent-readers test).
- **Several SQLite copies in one process.** Rust, Python, JS and Go each
  link their own copy of SQLite. If the application opens a member file
  through another SQLite (Python's `sqlite3`, for example) and closes it,
  POSIX releases this process's fcntl locks on that file, including CWAL's
  connections' locks. This is SQLite's documented hazard. It also caused
  the bug in the first version of the R3 fix. The docs will say: do not
  open CWAL member files with another SQLite in the same process.
- **WASM.** Unchanged. `set_commit_protocol` is not exported.

## 11. Phases

Each phase lands with its tests. Nothing ships outside
`-Dexperimental-cwal` until the production gate.

1. **Build plumbing.**
   - `SQLITE_ENABLE_SNAPSHOT` everywhere (§9), with generated C regenerated
     and checked through the existing scripts.
   - The `experimental-cwal` build option.
2. **Port.**
   - `prototypes/cwal/src/cwal.zig` into `src/cwal/`: VFS registered under
     its own name, never as the default; fault and delay hooks only in
     test builds.
   - The prototype's unit-level behavior tests come with it.

**Status (2026-11-27).**

- Phase 1 landed in `29c11bc`. Verified: `zig build test` passes,
  `scripts/check-generated-c.sh` passes, the Rust and Python native
  source sync and checks pass, `cargo nextest -p zova-sys` passes 18/18,
  and the Go capability test passes. The JavaScript and Python suites were
  not run. Follow-up fix in `25fdca9`: `tests/sqlite_capabilities.c` checks
  `ENABLE_SNAPSHOT`. The check lives in the native test, not the shared
  header, because the browser build has no snapshot interface.
- Phase 2 landed in `8320b3e`:
  - `src/cwal/cwal.zig` takes SQLite from the shared `sqlite_c` module and
    POSIX calls from `src/cwal/sys.h`. Nothing in the Zova module imports
    it yet.
  - Fault, mutation, delay and debug hooks compile in only when the build
    sets `cwal_options.test_hooks`. Production code ignores `CWAL_*`
    environment variables.
  - `Conn.open` now frees the member paths and the handle on failure, and
    `Conn.close` frees them too. The prototype leaked both.
  - `zig build test-cwal -Dexperimental-cwal` runs 8 behavior tests twice,
    once without hooks and once with them:
    - registration leaves the default VFS unchanged;
    - a cross-file commit and its markers;
    - member ownership (`MemberOwned`) and same-set sharing;
    - a duplicate member is refused;
    - recovery rolls back a commit that reached only one member;
    - plain mode commits across members without the protocol;
    - hooks are absent from the production variant.
  - With hooks compiled in, `no-markers` and `no-ownership` are each
    detected. `no-root-check` and `no-repair-lock` are not; those need the
    concurrent outsider cases from the torture suite (phase 7).
  - Without the flag, the build graph has no CWAL step.
- Attach limit (decision 8): every native build defines
  `SQLITE_MAX_ATTACHED=30`, and the native capability tests require
  `MAX_ATTACHED=30`. WASM keeps SQLite's default of 10. `max_members` is
  now 31, and `Conn.open` refuses an empty set or one larger than
  `max_members` with `ProtocolViolation`; before, more than 32 paths
  wrote past the member arrays (with the check removed, the new tests
  panic with `index out of bounds: index 31, len 31`).
- Boundary tests (12 per variant, both variants pass in Debug,
  ReleaseSafe and ReleaseFast):
  - SQLite's attach limit equals `max_members - 1`; a plain connection
    attaches 30 databases and the 31st fails with `SQLITE_ERROR`
    ("too many attached databases - max 30");
  - 0, 32 and 124 paths are refused with `ProtocolViolation`;
  - a 31-member set commits across every member (marker mask
    `0x7fffffff`) and reopens without recovery;
  - opening 32 real members is refused before anything is locked, and
    the first 31 of them then open normally.
3. **Open path.**
   - Header-flag detection, member list from main, ownership checks and
     recovery ordering (§3, §7, §8).
   - Enable and disable calls.

**Phase 3 status (2026-11-27).** The format-15 storage contract, the CWAL
open path and the transitions are in place in `-Dexperimental-cwal`
builds, landed in `a4432a5`. Cross-file transactions (phase 4) and
maintenance (phase 5) were not part of it.

- Retained format-14 fixtures, produced before format 15 was activated with
  the CLI built from the unmodified `v1.5.0` tag (`5d760d4`, `zova 1.5.0`,
  ReleaseSafe), in a temporary worktree since removed. In one directory
  holding copies of the format-13 fixtures:

  ```sh
  zova migrate --json empty-main-format-13.zova empty-main-format-14.zova
  zova migrate --json format-13.zova format-14.zova
  zova migrate --json bound-main-format-13.zova bound-main-format-14.zova
  zova vector-store create --json empty-vector-store-format-14.zova
  ```

  - Every migration reported `verified: true`; the format-13 copies stayed
    byte-identical. A first run of the `format-13.zova` migration returned
    `NotZovaDatabase` once and did not reproduce in three later runs with
    the same binary and source; the cause is unknown.
  - Every output has `format_version = 14` and `integrity_check = ok`.
    `auto_vacuum` is `0` for migrated files and `2` (incremental) for the
    new vector store, as in the format-13 set. Row counts match the
    format-13 sources table by table. `bound-main-format-14.zova` binds
    `bound-main-format-14.{objects,vectors,graphs}.zova`.

  | File | SHA-256 |
  | --- | --- |
  | `bound-main-format-14.graphs.zova` | `14e58ea056725386fab7dcab99a8f4f815305e7b4eeb5757ae1bed30f602e018` |
  | `bound-main-format-14.objects.zova` | `919f56b8081817500d122f412c19f4991e34be93ad619846a5ed0fd916193f42` |
  | `bound-main-format-14.vectors.zova` | `aebd9733cfcc86d2f3a9906fa5d6c19c6e3aa334771b1f07ceccebb46493f93b` |
  | `bound-main-format-14.zova` | `a19c5dd7533fade6c527026e72e9cb80aad06b976944a9c416ca8bed2e7793a8` |
  | `empty-main-format-14.zova` | `0c81f7c7cb55ef2a0286af624244b5b828e40adc211556c73e3a619905cf9878` |
  | `empty-vector-store-format-14.zova` | `12fd5146c6a33ec9a0b72636fc696883991e81f452b4920431e6ee3f98744851` |
  | `format-14.zova` | `f4eee8baa238b1f01ec3db907dc67349e4652a0e6280429226c2cb7097e2f524` |

- Format 15 (`src/version.zig`) with a 14 → 15 step that changes only
  `format_version`. The format-14 sets join `check-storage-compat` and the
  pinned manifest.
- `src/database/commit_protocol.zig` defines the three markers (§7):
  `commit_protocol = 'cwal-1'`, `_zova_cwal_marker` with the prototype's
  columns, and `application_id = 0x5A435731` ("ZCW1"). Enable must set the
  key before creating any marker table and disable must drop every marker
  table before clearing the key, so validation can require the key for any
  marker table at every crash point; the key alone is valid. This tightens
  the §7 enable order (step 1 sets the key first) and disable order
  (step 3 drops the tables first).
- Validation: the key is absent or `cwal-1`; a marker table in main or an
  attached store needs the key and the exact definition; a store opened
  alone accepts only the exact definition.
- Refusal: `Database.open`, logical inspection and `migrateDatabase` read
  main's raw header before SQLite opens it, and `pragma application_id`
  after opening (a flag still only in the WAL). A CWAL set is refused with
  `UnsupportedZovaVersion` in every build, including
  `-Dexperimental-cwal`, until the open path lands, and the refused
  connection is set not to checkpoint on close. `UnsupportedZovaVersion`
  is the decided refusal code (decision 9). Builds without CWAL keep this
  refusal; `-Dexperimental-cwal` builds now open the set (below), while
  logical inspection and migration still refuse it.
- Open path (`src/database/cwal_set.zig`, `Database.openInternal`):
  - The member list is read from main's `_zova_bound_stores` through an
    `immutable=1` connection before CWAL takes any lock. That connection
    neither takes a lock nor reads or maps `-wal` and `-shm`, so it
    cannot disturb the heads CWAL captures. It sees only checkpointed
    content, which is enough because membership changes only while the
    set is disabled and fully checkpointed (bind, unbind and split return
    `Misuse` on a CWAL handle). After SQLite opens, each attached store
    must match its binding row (path, store id, set id, epoch), so a stale
    list fails with `BoundStoreInvalid`. This replaces the §7 proposal of
    reading the list through the recovery connection under `-gate`.
  - `Conn.open` takes the members (`-cwal-own`), the gate and `-alive`,
    runs recovery when alone, then attaches the stores under their usual
    schema names (`Options.schemas`). With `require_markers` a member
    without its marker table is refused (`ProtocolViolation`, mapped to
    `CommitSetNeedsRepair`) instead of the table being created.
  - A read-write open is the set's writer; a second one gets `Busy`. A
    read-only open is a reader and also sets `query_only`.
  - Errors map as `Broken` → `CommitSetBroken`, `ProtocolViolation` →
    `CommitSetNeedsRepair`, `MemberOwned` → `MemberOwned`, `WriterBusy` →
    `Busy`, `Io` → `CantOpen`, `Sqlite` → `SqliteError`. The C ABI keeps
    the generic codes for the new errors until phase 6.
  - A writer that joins a set left torn by a dead writer is refused with
    `Broken` (`markersReadable`), so a writer handle always has a
    consistent set: disable's checkpoints need no extra recovery step.
- Transitions: `Database.setCommitProtocol(.cwal | .none)`, experimental
  only (`UnsupportedZovaVersion` otherwise), on a read-write handle from
  `create` or `open`, outside a transaction, with no caller statements
  open (`ObjectTransactionActive` inside a transaction, as
  `setJournalMode`; `Misuse` with caller statements open). Enable needs
  every member in WAL mode (`Misuse`) and no
  other connection on the set (`Busy`); disable needs no other handle on
  the set (`Busy`). On success the handle reopens the set in the new mode.
  - Enable switches the connection to exclusive locking mode before its
    first write transaction, so it fails while any other connection has a
    member open and keeps every plain opener out until it ends. Then: the
    key, each member's marker table, a TRUNCATE checkpoint of every
    member, `application_id`, and a TRUNCATE checkpoint of main.
  - Disable holds `-alive` exclusively, checkpoints every member, clears
    `application_id`, checkpoints main, drops every marker table, then
    clears the key.
  - Reconciling at open follows §7: a read-write open finishes an enable
    whose flag is only in the WAL and a disable whose cleared flag is only
    in the WAL (the latter only while no other handle is open; otherwise
    it opens as CWAL). A read-write plain open removes leftover marker
    tables, then the key. A read-only open of a set whose flag is only in
    the WAL is refused with `CommitSetNeedsRepair` and writes nothing; a
    read-write open repairs it (decision 10).
- Tests (`src/database_cwal_set_tests.zig`, skipped without the flag): a
  bound set enables, takes one writer and readers, refuses a second writer,
  a membership change and a shared disable, and disables with its data; enable is
  refused while another handle is open and without WAL mode; a flagged set
  without marker tables needs repair; a test-only stop after every enable
  and disable step leaves a state the next open completes or undoes. The
  stop sets the connection not to checkpoint on close; real kills and
  power loss are phase 7.
- Known gaps: an extension's temporary authorizer replaces CWAL's while it
  runs (phase 4); a transaction that writes two members is refused by the
  commit hook (phase 4); maintenance operations are unchecked (phase 5);
  the foreign-checkpoint test for the member-list read is phase 7.
4. **Transactions.** Commit and read interception (§4) and the authorizer
   layer (§5).

**Phase 4 status (2026-11-27).** Commit and read interception and the
authorizer layer are in place in `-Dexperimental-cwal` builds.

- `sqlite.Coordinator` (`src/sqlite.zig`): `cwal_set.open` installs it on the
  connection with `sqlite3_set_clientdata`, so every `sqlite.Database`
  wrapper over that connection finds it, including the wrappers that
  extension and SQL-function code builds from the raw handle. SQLite frees
  it when the connection closes.
  - `commit` and `releaseSavepoint` call CWAL's `writeMarkers` before their
    statement and `endCommit` after it; `Conn.commit` is now those two
    halves around `COMMIT`. A release that does not commit (a nested
    savepoint, or one inside a `BEGIN`) writes markers too. That only uses
    up a transaction number; the later commit writes markers of its own.
  - `begin` and `beginImmediate` on the writer start a deferred `BEGIN`
    (§4). On a reader, `begin` is CWAL's `beginRead`, a read of every member
    at one point between commits, and `beginImmediate` returns `ReadOnly`.
    A failed `beginRead` returns the SQLite error it stopped on, or
    `CommitSetBroken`.
  - `savepoint` on a reader in autocommit mode is `beginReadAs` with the
    `SAVEPOINT` statement in place of `BEGIN` (`sqlite3_snapshot_open` only
    needs a transaction open, which an autocommit `SAVEPOINT` starts).
    Inside a transaction it is a plain nested savepoint.
  - Queries in autocommit mode on a reader: `Statement.step` asks the
    coordinator before a query's first step (`begin_statement_read`); CWAL
    opens `beginRead` and records the statement as its owner. The read ends
    (`COMMIT`, which on a read-only transaction calls no commit hook) when
    that statement returns done or an error, is reset or is finalized.
    Statements the query runs meanwhile (SQL functions, virtual tables)
    join that read. `exec` on a connection with a coordinator runs its SQL
    one `Statement` at a time, so it takes the same path. A caller's
    `begin` while a query holds its read adopts that read as the caller's
    transaction; a `savepoint` then returns `Misuse` (releasing it would not
    end the transaction), and `commit` returns `SqliteError`, as SQLite
    does with no transaction open.
  - A commit the commit hook refuses (`SQLITE_CONSTRAINT_COMMITHOOK`, after
    which SQLite has rolled the transaction back) is mapped the same way
    through `exec` and `Statement.step`: no markers → `Misuse` (use Zova's
    transaction API), reader → `ReadOnly`, broken set → `CommitSetBroken`,
    otherwise `Constraint`.
  - `CommitSetBroken` is now also in `sqlite.Error`, so the coordinator can
    return it. The Zova error set, their union, is unchanged.
- Authorizer (§5): CWAL's authorizer stays installed for the life of the
  handle. `sqlite.Database.setAuthorizer` sets an inner authorizer that runs
  after CWAL's checks, with the schema and trigger names passed through;
  clearing it leaves CWAL's checks. Setting it reinstalls CWAL's authorizer,
  so SQLite expires the prepared statements and authorizes each again under
  the new inner authorizer, as a plain `sqlite3_set_authorizer` would.
  CWAL's own statements bypass both.
- `VACUUM` was already refused, and needs no rule of its own:
  `sqlite3RunVacuum` attaches its output (`ATTACH … AS vacuum_db`) through
  the ordinary prepare path, which runs the authorizer's `SQLITE_ATTACH`
  check, and CWAL denies every `ATTACH`. `VACUUM`, `VACUUM <store>` and
  `VACUUM INTO` fail with `SqliteError` on the writer and on readers, write
  no output file, and leave the set valid.
- Backup: `backupTo` and `restoreBackupToMemory` on a CWAL set hold one Zova
  read (`beginRead`) from the main page copy through the copies of the
  stores, and `backupMainDatabaseReporting` starts its own source read with
  `sqlite.Database.begin`, so it goes through the coordinator. The copy
  inlines every store, so it is a plain standalone file: the backup clears
  the CWAL `application_id` and removes main's marker table and protocol
  key, which the page copy brought along. Without that, the copy failed to
  open (CWAL recovery found markers for members it does not have).
- CWAL prints SQLite errors to stderr only in test-hook builds.
- Tests (`src/database_cwal_set_tests.zig`): an internal transaction, a
  caller transaction and an outermost savepoint across main and the vector
  store each write the same new marker, with both members in its mask, and
  a single-file write writes none; a cross-file write committed by SQL text
  returns `Misuse` and is rolled back, while single-file SQL transactions
  commit; a reader's `begin` keeps both members at the state before a
  writer's cross-file commit; an authorizer set through a fresh wrapper
  re-authorizes a prepared statement, and setting or clearing it leaves the
  marker-table and `journal_mode` denials. Follow-up tests: a reader
  savepoint that reads main, then the store after a writer's cross-file
  commit, sees neither half of it; an autocommit query on a reader whose
  SQL function commits on the writer and then reads the store sees the
  store before that commit; a backup taken while cross-file commits run
  restores with each commit wholly present or absent; `VACUUM` as above; a
  refused cross-file commit returns `Misuse` through `exec` and through a
  prepared `COMMIT`.
- Extension operations on a CWAL reader
  (`src/extension_plugin_tests.zig`): a read-only open of a CWAL set with an
  installed plugin that has a `register_sql` hook fails with `ReadOnly`.
  Registration lifts `query_only` to create its TEMP generation table
  (`extension_operations.zig`, `begin`), and that autocommit `CREATE TEMP
  TABLE` is a write commit, which the reader's commit hook refuses. The
  writer opens and registers normally. Not fixed (phase 5). Fixed in
  phase 5: see its status.
- Known limits, each with its cause and what to do instead:
  - Raw SQL `BEGIN IMMEDIATE` … `COMMIT` on the writer is refused, even for
    a write to one table. `BEGIN IMMEDIATE` write-locks every member, so the
    commit hook counts the commit as cross-file, and a raw `COMMIT` carries
    no markers. Use Zova's `beginImmediate`, which starts deferred on the
    writer and commits through the coordinator.
  - Raw SQL `BEGIN` (or an outermost raw `SAVEPOINT`) on a reader has no
    consistent view across members: SQLite starts each member's read when a
    statement first touches it, and SQL text bypasses the coordinator. Use
    Zova's read transaction (`begin`, or `savepoint`), which reads every
    member at one commit.
  - A reader refuses every write commit, including one that wrote only
    TEMP tables: the commit hook refuses any commit on a reader before it
    checks which files were written. Write TEMP tables on a writer handle.
    Fixed in phase 5.
5. **Maintenance.** The §6 table, one operation at a time.

**Phase 5 status (2026-11-27).** The maintenance operations of the Zig API
are handled on a CWAL set in `-Dexperimental-cwal` builds. The CLI
diagnostics and salvage rows were finished later (below).

- Operations, each with its test in `src/database_cwal_set_tests.zig`
  unless noted:
  - `checkpoint`: no change was needed. The writer copies every frame of
    both members; on a reader the checkpoint gate refuses, so each member
    reports `busy` with no frames copied, for `passive` and `truncate`.
  - `reclaimSpace`: no change was needed. Each step is a single-file commit
    through the coordinator; the writer releases main's free pages, and a
    reader returns `ReadOnly` (its `query_only`).
  - `setJournalMode`: `wal` changes nothing and returns the modes;
    `delete`, `truncate` and `persist` return `Misuse`; a reader returns
    `ReadOnly` for every mode, as a plain read-only handle does. Before,
    every mode failed with `SqliteError` (the authorizer's `journal_mode`
    denial).
  - `vacuum` (main only): `Database.vacuum` on the writer calls CWAL's
    `beginVacuum`, which lets `VACUUM`'s `ATTACH` past the authorizer and
    marks its commit approved as single-file (`in_commit`, not cross), so
    the frame guard accepts the commit frame and the solo publication
    window opens and closes at phase two; `endVacuum` clears the bypass and
    ends a commit the statement stopped before or during. The test frees
    pages, vacuums with a reader open, and checks: one commit counted, no
    window left open, no free pages, every earlier cross-file commit whole
    for the reader, a later cross-file commit (`VACUUM` may move the marker
    table; markers are read from `sqlite_schema` each time), and a clean
    reopen with both members passing `integrity_check`. A reader returns
    `ReadOnly`; inside a transaction SQLite's own refusal (`SqliteError`)
    leaves the next commit working. With the approval removed, the test
    fails with `SqliteError` (frame guard). Raw SQL `VACUUM` stays refused.
  - `compactTo`: on the writer, `beginVacuum` without the commit approval
    lets `VACUUM INTO` attach its output; it writes only that file. The
    stores are copied in from the same handle, and no other handle can
    commit, so the copy is one state of the set. The output then gets the
    backup's treatment: `application_id` cleared, main's marker table and
    protocol key removed. A reader returns `ReadOnly`, as a plain read-only
    handle does (`pragma auto_vacuum`); `VACUUM INTO` cannot run inside the
    read that would hold the members at one commit.
  - `migrateDatabase`: a CWAL source returns `NoMigrationPath` in CWAL
    builds, as a plain current-format source does (format 15 is current),
    and `UnsupportedZovaVersion` in other builds. Nothing is written. The
    copy-forward design in §6 applies from the next format change.
  - Fresh-build sessions (`src/c_api_internal_tests.zig`, `test-c-api`):
    no change was needed. A session opened through the C ABI that loads
    table rows into main and vectors into the bound store commits once,
    with a new marker in both members (mask `0b11`).
  - `bind`, `unbind`, `split`: `Misuse` since phase 3 (decision 10); the
    §6 row now says so.
- Reader commits of TEMP tables: the commit hook counts the members a
  commit write-locked before it checks the role, and lets a reader commit
  when that count is zero. A reader's write to a member still takes the
  member's WAL write lock and is refused. The extension test now opens a
  reader with a plugin that registers SQL, runs its function, and gets
  `ReadOnly` for `createGraph`; without the fix it fails as before.
  Phase 4's third known limit is gone.
- CLI, with a `-Dexperimental-cwal` build on a closed CWAL set: `info`,
  `check`, `check --deep`, `doctor`, `salvage --dry-run` and `salvage`
  report the same as on the equal plain WAL set (except the marker table
  and WAL size); `backup`, `compact` (failed with `SqliteError` before this
  phase) and `reclaim` succeed. The `salvage`, `backup` and `compact`
  outputs pass `zova check` and carry no `application_id`, marker table
  or protocol key.
- CLI inspection (`validate`, `check --deep`, `doctor` row; `tests/cli.zig`).
  Before, `info`, `check` and `doctor` opened read-write, so while another
  process had the writer they failed with `Busy` (shown by holding
  `-cwal-writer`), and on a closed set they took the writer role from the
  application for as long as they ran.
  - `zova.probeCommitProtocol` reads main's raw flag. The CLI's read-only
    commands (`info` and the other inspection listings, `check`, `doctor`,
    `backup`) open a CWAL set read-only, as a reader; other sets open as
    before. `compact` and `reclaim` keep the writer.
  - `check` and `doctor` run inside one `db.begin()` on a CWAL set, so
    `quick_check`, the summary and every diagnostic read the members at one
    commit; the read is rolled back.
  - `Database.cwalState` (experimental) returns the handle's role, whether
    a writer is present (`-live`), the seqlock parity (`window_open`), the
    broken flag, and each member's marker; `torn` is set when a member's
    marker lists a member whose marker is older. The seqlock, broken flag
    and writer are set-wide, so they are reported once; the markers per
    member.
  - A torn set does not reach the checks: CWAL's open recovery rolls back
    a torn commit still in the WAL (as any first open of the set does,
    `doctor` included), and refuses one already checkpointed with
    `CommitSetNeedsRepair`, which `doctor` reports with exit 3, leaving
    the files as they are. `torn` in an open set's state can only come
    from a protocol bug; `markersTorn` has its own unit test.
  - `check --deep` and `doctor` report it as `commit_protocol` (JSON) and
    `commit_protocol: cwal` / `cwal_*` lines (text), only on a CWAL set; a
    plain set's report is unchanged. A broken set or torn markers add a
    `sqlite`-area issue (`cwal_set_broken`, `cwal_torn_commit`), so the
    command exits 4. `doctor` repairs nothing.
  - Tests: with an in-process writer open, `info`, `check`,
    `check --deep --json`, `doctor` (JSON and text) and `backup` exit 0 and
    the writer still commits afterwards; after it closes, `doctor` reports
    `writer_present: false` and still opens as a reader. A store whose
    marker was lowered with plain SQLite (a checkpointed torn commit)
    makes `doctor` exit 3 with `CommitSetNeedsRepair`, both files
    unchanged. A plain set's reports have no `commit_protocol`.
    `src/database_cwal_set_tests.zig` checks `cwalState` on a reader and
    the writer, null on a plain handle, `probeCommitProtocol`, and
    `markersTorn`. With the reader open disabled, the CLI test fails with
    `Busy`.
- CLI extension inspection and refused-set salvage (after phase 6):
  - `extension list` and `extension info` open a CWAL set as a reader
    (`openInspectionDatabase`), so they run beside a live writer. The
    extension-inspection fallback of `check` and `doctor` already opened
    read-only. `extension check` still opens read-write, as it did.
  - `salvage` of a set whose open returns `CommitSetNeedsRepair` reopens
    it with `Database.openRefusedCwalSetForSalvageWithExtensions`
    (experimental): every member read-only, outside the protocol, with no
    recovery, no checkpoint on close (`SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE`)
    and extensions in inspect mode. Each member is read as its file holds
    it, so the copy can mix commits across members. The report gains a
    `bound_store`-area issue `cwal_set_needs_repair` naming the members at
    the newest marker and those behind or without one; `--dry-run` exits
    4 and the copy runs, leaving the source files unchanged. The
    destination is a plain set.
  - Salvage read objects, loose chunks, vector ids and graphs through
    unqualified private-table names, so with a bound store it read main's
    empty tables and copied none of the store's data, on plain sets too.
    The queries now use the store schema prefix, as the diagnostics do.
  - Tests (`tests/cli.zig`): extension `list`, `info`, `doctor` and
    `check --deep` beside an in-process writer, which commits afterwards;
    salvage of a refused set (dry run, copy, unchanged source, rows and
    vectors in the destination, `zova check` passes); salvage of a plain
    set with bound object, vector and graph stores.
- Not done: the `-cwal-*` sidecars in migration publication. While format
  15 is current a CWAL source returns `NoMigrationPath` and no staged file
  is a CWAL set, so the code would be untestable; it belongs to the next
  format change.
6. **C ABI and bindings.** §10, with ABI and format decisions approved
   first.

**Phase 6 status (2026-11-27).** The C ABI call and the native bindings are
done (decisions 3, 6 and 9). Package and ABI versions are unchanged
(additive symbol and statuses).

- C ABI (`include/zova.h`, `src/c_api/`):
  - Statuses `ZOVA_COMMIT_SET_BROKEN = 39`, `ZOVA_COMMIT_SET_NEEDS_REPAIR =
    40` and `ZOVA_MEMBER_OWNED = 41`, in the database-level range after
    `ZOVA_NO_MIGRATION_PATH`. The three Zig errors map to them; before,
    they fell through to `ZOVA_SQLITE_ERROR`. An unopenable CWAL set keeps
    `ZOVA_UNSUPPORTED_ZOVA_VERSION` (decision 9).
  - `zova_database_set_commit_protocol(request)` with
    `ZOVA_COMMIT_PROTOCOL_NONE = 0` / `CWAL = 1`; another value is
    `ZOVA_INVALID_ARGUMENT`. It calls `Database.setCommitProtocol`, which
    in a build without `-Dexperimental-cwal` returns
    `UnsupportedZovaVersion` for either value (kept: the build has no
    protocol to switch; the header documents it).
  - The C layer adds one guard: when the protocol changes, live child
    handles (statements, object writers and readers, subscriptions, a
    fresh build) or registered SQL functions on the handle refuse with
    `ZOVA_MISUSE`. The reopen would free the function contexts while the
    handle still lists them, so they could not be registered again.
  - Tests: `src/c_api_internal_tests.zig` (status values, names and
    mapping; request validation; in CWAL builds every refusal, the switch,
    a second writer `BUSY`, a reader `READ_ONLY`, and the switch back with
    rows kept). Disabling the guards makes the CWAL test fail. The header,
    symbol and C smoke tests cover the new names, layout (16 bytes,
    `protocol` at offset 8) and the call. WASM does not export it
    (allow-listed in `scripts/abi-coverage-allowlist.json`).
- Bindings, each with a test that takes the CWAL branch on a CWAL library
  and the unsupported branch otherwise:
  - Rust: `Status::{CommitSetBroken, CommitSetNeedsRepair, MemberOwned}`,
    `CommitProtocol` (`#[non_exhaustive]`), `Database::set_commit_protocol`
    and `SharedDatabase::set_commit_protocol`.
  - Python: `Database.set_commit_protocol("none" | "cwal")`.
  - JavaScript: `setCommitProtocol` on `Database` and `AsyncDatabase`,
    type `CommitProtocolName`.
  - Go: `StatusCommitSetBroken`, `StatusCommitSetNeedsRepair`,
    `StatusMemberOwned`, `CommitProtocol` and `DB.SetCommitProtocol`.
  - Python and JavaScript take status names from the Rust crate, so the
    new statuses need no table of their own there.
- Docs: binding READMEs, the WASM parity table, `API_STABILITY.md`
  (experimental, outside the stable contract) and `docs/concurrency.md`
  (switching rules, one writer, and the warning not to open member files
  with another SQLite library in the same process).
- Verification: `zig build test` with and without `-Dexperimental-cwal`,
  `test-c-api`, `c-abi-test`, and `check-abi-coverage.py`. Rust and Go ran
  against both the default library and a `-Dexperimental-cwal` C library;
  Python and JavaScript ran only against the default library, so their
  CWAL branch is not exercised.
7. **Qualification.**
   - Port `torture.py` to drive Zova's CLI or a Zig test driver, keeping
     the plain-WAL baseline oracle.
   - Rerun the crash, power-loss, readers, checkpoint, enforcement and
     N-file sections, plus the mutation sweep.
   - Close T1. Rerun the T2/T3 sections on the integrated build. Run the
     accelerated endurance checks (T4).
   - A foreign checkpoint of main, and of a store, while a CWAL open reads
     the member list with `immutable=1` (decision 10). That test is what
     shows the read is harmless.

**Phase 7 status: macOS verification of the integrated build (run
2026-11-27, recorded 2026-11-29).** A native Apple Silicon run (Apple M1,
macOS 15.7.8, APFS on an external disk) checked the integrated build at
`96405a6`. Everything passed:
- `zig build test` with and without `-Dexperimental-cwal`;
- `test-cwal` and `test-cwal-hooks` in Debug, ReleaseSafe and ReleaseFast;
- `test-c-api`;
- Rust (`cargo nextest`) and Go;
- CLI inspection and maintenance on a closed CWAL set, and, beside a live
  writer in another process, as a reader. With the writer live, `reclaim`
  and `compact` refuse with `Busy`.

One cross-file commit makes 2 `F_FULLFSYNC` calls (one per member WAL) and
no plain `fsync`. Results (raw logs on branch `archive/cwal-evidence` at `ded32bb`):
`prototypes/cwal/results/2026-11-27-macos-arm64-verify-96405a6/` (start with
`MANIFEST.md`).

- **Open question for the production gate: directory syncs.** SQLite's
  directory sync after it creates a file (`unixSync` →
  `full_fsync(dirfd, 0, 0)`) uses plain `fsync` and ignores
  `PRAGMA fullfsync`. It happens 3 times per enable and twice at an open
  that creates WAL files. Suspected harmless, not tested: no commit is
  acknowledged before a later `F_FULLFSYNC` flushes the drive cache.
  Whether a power cut can lose a new `-wal` directory entry was not tested.
  No fix now.
- **Not CWAL issues:** ata-sesli/zova#272 (on macOS the CLI writes
  redirected output at offset 0 instead of appending) and ata-sesli/zova#273
  (`salvage` of a main bound to a vector store reports one copied
  collection with no vectors, on CWAL and plain sets alike). No work here.
- **Not yet run on macOS:** `ab05be4` (the WAL resets and the writer's
  guard as the production path) and everything after it, and a torture run
  of the integrated build (T1). Neither the JavaScript, Python and WASM
  bindings nor Rust and Go against a `-Dexperimental-cwal` library ran there.

**Phase 7 status: Python and JavaScript against a CWAL library
(2026-11-29).** Both bindings build against a `-Dexperimental-cwal` C
library through `zova-sys`'s existing `ZOVA_LIB_DIR` and `ZOVA_INCLUDE_DIR`
(binding READMEs, "Local Development" / "Local installation"). Their new
CWAL tests check enable, a transaction across main and a bound object store
(committed and rolled back), a reader handle, `Busy` for a second writer,
`ZOVA_MEMBER_OWNED` and `ZOVA_COMMIT_SET_NEEDS_REPAIR` by name and code, and
switching back to `none`. The cross-file test needs `ZOVA_TEST_CLI`, because
no binding can bind a store. Python 83 passed, 1 skipped; JavaScript 95
passed, 1 skipped; `zig build test -Dexperimental-cwal` passes. Results (raw logs on branch `archive/cwal-evidence` at `ded32bb`):
`prototypes/cwal/results/2026-11-29-bindings-cwal-988ea01/`.

- **Bug found and fixed: enable right after the switch to WAL.** On a handle
  that switched the set to WAL and then enabled CWAL with nothing read or
  written in between, `setCommitProtocol(.cwal)` failed with `SqliteError`
  although the enable had finished (the set was CWAL; the handle turned
  read-only). `enable` runs in exclusive locking mode, and a WAL first opened
  in that mode keeps its wal-index in heap memory and cannot return to normal
  locking, so the reopen found main locked. `enable` now reads every member
  before exclusive mode. Regression test in
  `src/database_cwal_set_tests.zig`; every earlier test wrote a table between
  the two calls.

**Phase 7 follow-up: store management in the bindings (2026-11-29).** The
C ABI now has `zova_database_create_store`, `_bind_store`, `_split_store`,
`_unbind_store` and `_bound_store_info` (one call per operation, the role
given as a `zova_progress_member` value), and Rust, Python, JavaScript
(`Database`) and Go wrap them. The cross-file CWAL tests in Python and
JavaScript now create and bind the object store through these calls and no
longer need `ZOVA_TEST_CLI`; Rust and Go gained the same test. Each also
checks that `bound_store` works under CWAL and that `unbind_store` fails
with `ZOVA_MISUSE` while the protocol is `cwal`. Against a
`-Dexperimental-cwal` library: Rust 134 passed, Go ok, Python 85 passed,
JavaScript 97 pass, with no CWAL test skipped; `zig build test` passes with
and without CWAL. Results (raw logs on branch `archive/cwal-evidence` at `ded32bb`):
`prototypes/cwal/results/2026-11-29-bindings-store-management-d73da40/`.

**Phase 7 status: macOS and ARM64 rerun at `8825083` (2026-11-29).** T1 is
closed (§2). On Apple Silicon, `zig build test` passes with and without
`-Dexperimental-cwal`, `test-cwal` and `test-cwal-hooks` pass in all three
modes, and Rust (134 passed) and Go pass against a CWAL library. After
the enable, every plain `fsync` is SQLite's directory sync, as at `96405a6`.
One cross-file commit makes 2 `F_FULLFSYNC` calls. The run found two harness
bugs, now fixed: `prototypes/cwal/src/workload.zig` did not compile on macOS
(`6d38150`), and `torture.py` crashed where `unshare` is missing
(`d3ba012`). Results (raw logs on branch `archive/cwal-evidence` at `ded32bb`):
`prototypes/cwal/results/2026-11-29-macos-arm64-8825083/` and
`prototypes/cwal/results/2026-11-29-linux-arm64-ci-8825083/`.

## 12. Decisions (approved 2026-11-26)

1. **Format.** Storage format 15, with CWAL optional within it (§7).
2. **Detection.** SQLite's `application_id` header field is the raw CWAL
   flag (§7). Enabling and disabling CWAL must be crash-safe: a crash at
   any point of either transition must leave a set that opens correctly,
   either in the old mode or in the new one.
3. **C ABI.** The proposed additive error codes and
   `zova_database_set_commit_protocol` are approved (§8, §10).
4. **SQLite build.** `SQLITE_ENABLE_SNAPSHOT` is enabled in all native
   builds (§9).
5. **Baseline tag.** `cwal-prototype-baseline` at `77c5b5a` (§1).
6. **`MemberOwned` ABI code** (2026-11-26, after T2/T3). A dedicated
   additive C ABI result code, exposed consistently across the native
   bindings (§8).
7. **Tracking** (2026-11-26, after T2/T3). Alias-safe ownership (T7) must
   close before production release. R6 (T6) is investigated with a
   deterministic reproducer before any fix. The explicit-state model
   covers member ownership and its interaction with recovery. Raw
   artifacts of every run are kept. Integration continues while T1, T4,
   T6 and T7 stay tracked. Windows (T5) stays deferred. Production release
   is not authorized.
8. **Attach limit** (2026-11-27). Native builds define
   `SQLITE_MAX_ATTACHED=30`, so a set can hold up to 31 files. 30 is the
   largest value that keeps SQLite's attached-database mask a single
   32-bit word, it fits the 32-bit member mask in the markers, and the
   prototype tested sets up to 32 files. WASM builds keep the default.
   Going past 31 files would need a wider marker mask (a storage change)
   and new qualification.
   The integrated implementation supports at most 31 members. The
   prototype's results at 32 files (README and the results under
   `prototypes/cwal/results/`, raw logs on branch `archive/cwal-evidence` at `ded32bb`) remain valid evidence for its own build
   (`SQLITE_MAX_ATTACHED=31`, `max_members = 32`, §1) and are not rerun
   or rewritten; phase 7 qualifies the integrated build at its own
   limit of 31.
9. **Format-15 details** (2026-11-27).
   - A CWAL set that a build cannot open is refused with the existing
     `UnsupportedZovaVersion` (C ABI code 32); no new code is added.
   - Transition order: enable sets `commit_protocol` before it creates any
     marker table, and disable drops every marker table before it clears
     the key (§7).
   - Format 15 ships with package version 1.6.0. Until the release bump,
     current-version prose pairs the unreleased tree's format 15 with
     version 1.5.0; `scripts/bump-version.sh` rewrites the version.
10. **Open path** (2026-11-27).
    - A second read-write open of a CWAL set returns `Busy`; read-only
      opens (readers) are unlimited.
    - `setCommitProtocol` inside a caller's transaction returns
      `ObjectTransactionActive`, as `setJournalMode` does. Caller
      statements left open, and bind, unbind or split on a CWAL handle,
      return `Misuse`.
    - The member list is read from main with `immutable=1` before CWAL
      takes any lock (§11, phase 3). The phase 7 foreign-checkpoint test
      must show it is harmless.
    - A read-only open of a set whose flag is only in main's WAL (an
      enable stopped past its commit point) is refused with
      `CommitSetNeedsRepair`.
    - A CWAL handle keeps CWAL's 10 s busy timeout when `busy_timeout_ms`
      is 0.

Scope now: T2 and T3 only, closed with implementation and test evidence in
the prototype before the broader integration starts. T1, T4 and T5 stay
tracked and deferred: no endurance runs, no platform qualification and no
Windows work at this stage. Raw test results are kept under
`prototypes/cwal/results/` from now on. (Since 2026-11-29 the manifests,
summaries and scripts stay there and the raw logs are on
branch `archive/cwal-evidence` at `ded32bb`; see that directory's `README.md`.)
