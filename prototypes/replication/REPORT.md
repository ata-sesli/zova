# Replication prototype: results

Prototype of `notes/zova-2.0-replication-design.md` (the "design note"),
section 7, run on 2026-12-06 against `89b6aa9`. How to rebuild and rerun:
`README.md`. Raw outputs: `results/`.

Production `src/` and vendored SQLite are unchanged. No issues were created and
the roadmap was not touched.

## 1. Outcome

The architecture is feasible, with design changes. The cut-based history
(F1), the restart gate (F4), the wrapper-TU apply module (F3, approach (b)) and
the sidecar with redo (F2) all worked on the real CWAL engine. Every replayed
cut was byte-identical to the source (excluding the page-1 bytes the design
excludes), and no crash point left the standby in a non-cut state.

The experiments also contradicted two hypotheses (H9, H2) and one property as
written (P-S4), and found three prototype defects that silently produced wrong
replica state (3.3, 3.5, 3.8). All three were fixed in the prototype and
re-verified; the design note must absorb them before production work
(section 4). One failure was open and not attributed at first (3.10).

Follow-up investigations (section 7, same day, after the maintainer's
decisions) attributed 3.10 to a pre-existing CWAL bug in `89b6aa9`, unrelated
to replication. They traced the enabled-mode p99 spikes to btrfs `fsync`
stalls that occur equally with replication disabled. They also measured
wake-up variants 5 and 6, and found a member-file protection (P3) that stops
every tested incompatible opener before it changes member data.

| Item | Acceptance (design note 7) | Result |
|---|---|---|
| E1 refusal matrix | Every path refuses, nothing changes; member-standalone gap documented | **Not met as written.** H9 contradicted (a `89b6aa9` build mutates a set whose protocol switch is still in main's WAL); H10 confirmed for v1.6.0; a member of a closed set can be bound into another set by any build. The first is closed by checkpointing main when enabling. Follow-up A (7.1) found a mechanism for the member files; adopting it is a decision. |
| E2 apply module | P-R7, exact write set, H4-H7 resolved, no assertion | **Met** under `SQLITE_DEBUG`, with one qualification: the write set is exact only when the module is registered in `temp`. |
| E3 source history | P-S2-P-S4 on every cut, monotone c-vectors, replay matches | **Met** after two fixes (sections 3.4, 3.5); P-S4 as written (salt chain) had to be replaced. The rerun on the fixed engine passes in all three configurations (2.3); one bind failed with `Corrupt` (3.10: a pre-existing CWAL bug, not replication). |
| E4 standby crash matrix (F2 gate) | P-R1-P-R6, P-R8 on every cell; readers see only cuts; recovery converges | **Met** in the engine: 1,507 cells, 0 failures. M2 contradicts H2, so recovery must ignore source markers (3.7). P-R5 only approximated. |
| E5 gate and invalidation | P-S1, P-S5, durable record first, policies as specified, H8 and H12 resolved | **Met for P-S1 and H8** after a fail-closed fix (3.3). **P-S5 not met**: a refused checkpoint waits the full busy timeout (3.6). Backpressure has no stable error (3.9). H12 shown for process crashes only. |
| E6 cost | Variant 2 within noise of variant 1; enabled costs reported | **Met for P-S6.** Enabled without a producer is within noise at the median; its tail spikes are `fsync` stalls that disabled runs show equally (7.4). A polling producer costs 10-44 % throughput depending on the cut rate. Variants 5 and 6 were built and measured in follow-up C (7.3). |
| M1 source model | P-S1-P-S3 hold, every mutation caught | **Met** within the model's bounds; zero-salt generation reuse is not modelled (3.5). |
| M2 standby model | P-R1-P-R4, P-R8 hold, every mutation caught | **Not met for the design as written** (H2 counterexample); met with replica recovery. All four mutations caught. |

## 2. Experiments

### 2.1 E1: refusal matrix

Builds: v1.6.0 (`b160`), `89b6aa9` (`b89`), prototype (`bproto`). States of the
replication-enabled set: `clean` (protocol `cwal-2-repl` in main's database
file), `frames` (clean plus a killed writer's frames in main's and the store's
WAL), `walmeta` (the switch to `cwal-2-repl` only in main's WAL), `held` (clean
and held open by a live prototype process). 26 open paths per build and state:
C ABI open, read-only, extended, pool, pool read-only, backup and compact
sources, bind of the member into another set, member opened standalone
(read-write and read-only); CLI info, check, doctor, tables, salvage (dry run
and real), backup, compact, reclaim, format, migrate (dry run and real), and
member info, check and doctor. 312 cells. Raw: `results/e1_matrix.txt`.

| Build | Refusals | Data files changed |
|---|---|---|
| b160 | `UnsupportedZovaVersion` (19 paths), `UnsupportedFutureFormat` (6 member paths); `format` only reports | **10 cells**: in `frames` and `walmeta`, every member path (bind, standalone, member info, check, doctor) checkpoints the member's WAL into `vec.zova` and deletes the WAL, then refuses. |
| b89 | `UnsupportedZovaVersion` (16), `BoundStoreInvalid` (5 member paths), `NoMigrationPath` (migrate), doctor reports `needs_attention`; `held` bind: `MEMBER_OWNED` | **19 cells**: in `walmeta`, all 16 main paths refuse but first run WAL recovery and checkpoint and delete main's and the member's WALs. Bind of the member into another set **succeeds** (`ZOVA_OK`) in `clean`, `frames` and `walmeta`. |
| bproto | Opens everything (expected) | Expected writes. |

- Live mixing (P-C2): with the set held open by a prototype process, `b89`
  and `b160` refuse every main path with `UnsupportedZovaVersion`.
- Member standalone on `b89` refuses with `BoundStoreInvalid` and changes only
  `-shm`. So H10 holds for v1.6.0, not for current development builds.
- `b89 migrate` says "already a Zova 2 database; use setCommitProtocol", a
  misleading message but no change.
- After E1, `zova-repl enable` checkpoints main (TRUNCATE) right after the
  switch, so the `walmeta` state no longer arises from `enable`. E1 was not
  rerun after that change; the `clean` rows show the refusal it relies on.

### 2.2 E2: apply module

C harness against the wrapper TU (`c/zova_apply.c`) with Zova's SQLite flags
plus `SQLITE_DEBUG`; `sqlite_dbpage` enabled only to read pages for the
comparisons. Raw: `results/e2.txt`. 0 failures.

| Check | Result |
|---|---|
| Byte replay (P-R7) | 6 configurations: page size 4096 and 65536 × auto-vacuum none, incremental and full; 10-11 envelopes each, 1-6 shrinks, 4-5 growths. 0 mismatching pages; the only differences are page-1 bytes 24-27 and 92-99; `integrity_check` ok after every envelope. |
| H4 write set | Module registered in `temp`: write transaction and WAL write lock on the target member only. **Eponymous** registration: main is also in the write set (`main=write`, main's WAL write lock held). The exact write set needs the `temp` registration. |
| H5 cache | Without a reset, a reader on the applier connection sees 2 rows instead of 400 (stale b-tree state). `sqlite3_db_release_memory` and `pageReinit` both give correct reads, writes and `integrity_check`. |
| H6 | FULL auto-vacuum: freelist count 0 after every commit. Source check: no `autovacuum_pages` callback in `src/` or `bindings/`. |
| H7 | Only page-1 bytes 24-27 and 92-99 differ (20-22 per configuration). E4 confirms it on the real CWAL engine (digest excluding those bytes). |
| Errors | Wrong size, pending-byte page, `temp` target, unknown schema, page 0 and truncation to 0 are refused; update and delete match no row; use from a trigger is refused (`DIRECTONLY`). The database is unchanged. |

The Zig build option `-Dsqlite-invariants` was not used; E2's assertions come
from `SQLITE_DEBUG` in the C harness.

### 2.3 E3: source history

Workload per configuration (1, 2 and 4 members at start): solo and
multi-member commits, bind, unbind, delete ranges, RESTART and TRUNCATE
checkpoints, VACUUM, large updates, close and reopen, passive checkpoints.
Phase A with a producer that is then killed, phase B with no producer (the last
close must keep uncopied WALs), phase C with a new producer, a final cut, then
an offline replay of the whole history compared with the producer's page hashes
at every cut (`e3/verify_e3.py`).

On the fixed engine every configuration passes: every cut replays to the
producer's page hashes, c-vectors are monotone, and nothing was invalidated.

| Run | Cuts | Slot cuts | Hash ok | Invalidation | Notes |
|---|---|---|---|---|---|
| m0, before fixes | 227 | 1,622 | 1,622 | none | `results/e3_before_fixes.txt` |
| m1, before fixes | 223 | 1,007 | 1,007 | none | 9,825 gate refusals |
| m3, before fixes | - | - | - | - | stalled (3.6, 3.5) |
| m3 repro, after fixes | 57 | 240 | 240 | none | 91 s, `results/e3_m3_after_fix.txt` |
| m0, rerun after fixes | 250 | 1,813 | 1,813 | none | one bind failed with `Corrupt` (3.10) |
| m1, rerun after fixes | 205 | 890 | 890 | none | |
| m3, rerun after fixes | 204 | 1,462 | 1,462 | none | all three configurations in 262 s, `results/e3_after_fixes.txt` |

### 2.4 E4: standby crash matrix

Envelopes generated from two E3 histories (m0 and m1). For one envelope k of
each class, the standby is rebuilt to k-1 and killed with SIGKILL at:
after-receive, mid-apply, before-commit, every CWAL event inside COMMIT until
the commit completes (cap 120), after-commit, mid-record (torn record) and
after-record. After each crash a recovery-only run must reach exactly k with
byte identity and `integrity_check`, then a continuation run must reach k+3.
Raw: `results/run_e4_m1.txt`, `results/run_e4_m0.txt`.

| History | Classes (k) | Cells | Crashes | Recovered | Continued | Failures |
|---|---|---|---|---|---|---|
| m1 | growth 3, membership 4, ordinary 18, shrink 15, slot reuse 7 | 773 | 765 | 763 | 762 | 0 |
| m0 | growth 4, membership 3, ordinary 9, shrink 22, slot reuse 6 | 734 | 727 | 725 | 724 | 0 |

- COMMIT sweeps completed at events 70-119 (m1); m0's shrink envelope hit the
  cap of 120, so its later COMMIT events are untested.
- Recovery hazards, all passed: a crash in the redo COMMIT of each of three
  stored envelopes in turn; a crash at each of events 1-120 of recovery's open
  after torn commits at events 3 and 6; a lagging record (redone=3); a missing
  sidecar (`REFUSED ... needs bootstrap`, exit 4); a corrupt stored envelope
  (`REFUSED`, exit 4).
- `REPL_H2=1` (keep CWAL's marker rollback on the replica): 112/112 and 110/110
  commit crashes recovered. The engine did not reach M2's counterexample, which
  needs recover, then a checkpoint of the torn commit, then another crash.
- Live readers (3 threads, 30 ms delay per envelope): m0 1,130, 1,093 and
  1,105 reads; m1 111, 111 and 112 reads; all at a cut, none backward. An
  earlier run found one non-cut read across a membership change (3.8), fixed
  by pausing readers until publication.
- P-R5 is approximated: the standby publishes k after the apply record, not on
  the coordination page with the window close as 4.2 describes.

### 2.5 E5: retention gate and invalidation

Two stores, replication enabled, the producer bootstraps and copies two hashed
cuts and stops; every later frame is uncopied. After each case the producer
copies what is left (if the history is valid) and `verify_e3.py` replays it.
Raw: `results/e5.txt`; before the fixes: `results/e5_before_fixes.txt`,
`results/e5_adopt_io_before_fix.txt`.

| Case | Result |
|---|---|
| invalidate (limit 200 frames) | A public TRUNCATE copies inline (3 members, 87 ms) and is not refused. Writer-side WAL restarts at the limit record the invalidation (reason copy lag, slot 1) and proceed. The producer then stops with exit 3, "history invalidated". |
| retain | Writer restarts refused (3); the store's WAL grows to 10,069,312 bytes. A TRUNCATE copies inline and truncates (114 ms). History verifies. |
| backpressure (limit 100) | After 17 commits, writes fail with a generic `SqliteError` (`SQLITE_FULL`). A producer copy unblocks them. History verifies. |
| bypass (H8) | Raw `sqlite3_wal_checkpoint_v2(TRUNCATE)` on main and `vector_store_s1`: `SQLITE_BUSY`; `pragma "<schema>".wal_checkpoint(truncate)`: busy; WAL kept. `unbindNamedStore` copies inline. The last close keeps the WAL. History verifies. |
| crash before the record | Nothing recorded, nothing released; the producer copies everything; verifies. |
| crash after the in-memory write, before `msync` | Record present after the kill (page cache); producer exits 3. |
| crash after `msync` | Record present; producer exits 3. |
| adoption fails with `Io` inside the gate | Before the fix: the TRUNCATE released, main's WAL emptied, no record, replay mismatch at k=3 and k=4 (silent loss). After: refused, WAL kept, history verifies (3.3). |

- H8: holds for in-process callers. CWAL's VFS guard refuses raw checkpoint
  calls on a CWAL handle before the gate is reached.
- H12: the writer that hits the limit records the invalidation itself, in
  `<main>-repl/state` (an `mmap`ed file, `msync(MS_SYNC)`), before it releases
  the gate. Shown for process kills only; power loss and `ENOSPC` were not
  tested.

### 2.6 E6: cost

`bench/commit_modes.zig`, ReleaseFast, from `89b6aa9` and from the prototype
tree, same btrfs filesystem, no eatmydata, `protocol=cwal stores=2`, one writer,
3 s per point, 5 repetitions interleaved. Medians, relative to the baseline.
Raw and summaries: `results/e6_*`.

| Shape | Variant | Commits/s | p50 µs | p99 µs | Producer CPU (s per 3 s) | Cuts |
|---|---|---|---|---|---|---|
| single-main | 1 baseline | 205.4 (193.8-256.2) | 4,901 | 6,211 | | |
| | 2 disabled | 223.3 (109 %) | 4,311 (88 %) | 6,107 (98 %) | | |
| | 3 enabled, no producer | 193.1 (94 %) | 4,965 (101 %) | 7,351 (118 %) | | |
| | 4 polling every 1 ms | 114.2 (56 %) | 7,651 (156 %) | 28,796 (464 %) | 0.70 | 123 |
| cross-2 | 1 baseline | 93.6 (89.5-95.2) | 10,677 | 13,376 | | |
| | 2 disabled | 94.7 (101 %) | 10,427 (98 %) | 13,570 (101 %) | | |
| | 3 enabled, no producer | 93.3 (100 %) | 10,623 (100 %) | 14,722 (110 %) | | |
| | 4 polling every 1 ms | 60.6 (65 %) | 15,040 (141 %) | 36,538 (273 %) | 0.69 | 83 |

Diagnostic, 3 repetitions, relative to that run's baseline:

| Poll interval | single-main commits/s | cross-2 commits/s | Cuts (single / cross) |
|---|---|---|---|
| 100 ms | 180.2 (88 %) | 82.3 (90 %) | 25 / 23 |
| 10 ms | 138.1 (67 %) | 65.5 (71 %) | 89 / 63 |
| 1 ms | 114.2 (56 %) | 60.6 (65 %) | 123 / 83 |

- P-S6: disabled is within noise of the baseline (single-main repetitions vary
  by ±15 % because commits are fsync-bound; cross-2 is within 2 %).
- Confounder: the prototype build replaces SQLite's TU with the wrapper and
  enables `SQLITE_ENABLE_DBPAGE_VTAB`; it did not show as a cost.
- Enabled without a producer: within noise at the median, but 3 of 16 enabled
  runs had p99 of 62 ms, 235 ms and 351 ms; no disabled run exceeded 19 ms.
  This variant still copies inline at RESTART and TRUNCATE checkpoints (its
  WAL ended empty), so it is not a "nobody copies" case. **Explained in
  follow-up D (7.4):** the spikes are `fsync` stalls of the filesystem and
  occur equally with replication disabled; the original suspects (inline
  copy, gate busy wait) did not occur inside any slow commit.
- The polling cost tracks the cut rate, not the poll rate: per cut the
  prototype producer takes a read snapshot, copies frames, and fsyncs every
  slot's log and the cut log. Which of these dominates was not isolated.
- Envelope latency was not measured separately; it is bounded by the poll
  interval plus the cut time.

### 2.7 Models

M1 (`model/m1_source.py`): breadth-first search over a writer, a producer that
dies and restarts, checkpoints, last close, crash and reopen with `-shm`
rebuild, on two members, 4 commits, copy-lag limit 3. Raw:
`results/m1_final.txt`, `results/m1_h10_mitigation.txt`,
`results/m1_mutations_initial.txt`.

| Case | States | Result |
|---|---|---|
| none | 13,429,136 | ok |
| none, post-commit observation | 11,436,369 | ok |
| none, H10 process, post-commit observation | 23,699,192 | ok |
| none, H10 process, no post-commit observation | 52 | S3 silent gap (expected: H10 bypass) |
| no-gate | 9 | S1 caught |
| no-close-rule | 13 | S1 caught |
| inval-after (record after the restart) | 116 | S1 caught |
| salt-chain (old continuity rule) | 1,204 | FI false invalidation caught |
| no-seen (H10) | 71 | S3 caught |
| stale-seal (H10) | 5,451 | S3 caught |
| no-revert-resume (H10) | 19,559 | S3 caught |
| no-window | 22 | S2 caught |
| no-ckpt-copy | 9,990,073 | ok (expected: only refusals) |

M2 (`model/m2_standby.py`, K=3, 200 envelope histories over ordinary,
multi-member, membership and reuse envelopes). Raw: `results/m2_k3.txt`.

| Case | States | Result |
|---|---|---|
| none (design as written: CWAL recover keeps source markers) | 4,715,756 | **R3 violated in 40/200**: after recover, a checkpoint of a torn commit, then a crash, recovery refuses (H2 contradicted) |
| replica-recover | 10,779,306 | ok |
| no-redo | 4,080 | R1 caught, 200/200 |
| readers-before-redo | 2,680 | R1 caught, 200/200 |
| delete-past-record | 29,428 | R3 caught, 200/200 |
| reuse-no-gen-check | 7,048,972 | R8 caught, 26/200 |

## 3. Findings

Component for all: the Zova replication design and prototype. "Fixed" means
fixed in the prototype and re-verified, not in production code.

### 3.1 A `89b6aa9` build mutates a set whose protocol switch is only in main's WAL (H9 contradicted)

- **Bug:** in E1's `walmeta` state, all 16 main open paths of `b89` refuse with
  `UnsupportedZovaVersion`, but `main.zova` and `vec.zova` change and both WALs
  are deleted.
- **Cause:** the protocol value is read through SQLite, after WAL recovery;
  the refusing handle's close then checkpoints and deletes the WALs, and `b89`
  has no gate.
- **Impact:** frames committed after the switch and not yet copied are lost
  without an invalidation record (P-S1, P-C1). Only unreleased development
  builds are affected; released 1.x builds refuse on `application_id` and
  format first, without changing main.
- **Fix (simple):** enabling replication commits the switch and then
  checkpoints main (TRUNCATE) before the history starts; if that checkpoint
  cannot complete, enabling fails. The prototype's `enable` does the
  checkpoint but ignores a busy result; production must not.
- **Evidence:** `results/e1_matrix.txt`, `walmeta b89` rows; `clean` and
  `frames` rows show no data change once the value is in the database file.

### 3.2 Incompatible access to a member file bypasses the gate (H10 confirmed; bind gap)

- **Bug:** (a) v1.6.0 opening a member file (standalone, bind, CLI member
  commands) with frames in its WAL checkpoints and deletes the WAL before
  refusing with `UnsupportedFutureFormat`. (b) Any build, including the
  prototype, binds a member of a closed replication-enabled set into another
  set (`ZOVA_OK`) and checkpoints its WAL.
- **Cause:** (a) member files carry no `application_id`, and v1.6.0 checks the
  format after SQLite has opened the file. (b) Member ownership
  (`-cwal-own`) is enforced only while the owning set is live; `held` gives
  `MEMBER_OWNED`, the closed states do not.
- **Impact:** uncopied frames leave the WAL without the gate. With the
  prototype's mitigation this is detected as a discontinuity on the next copy
  and invalidates the history (explicit, not silent), except in the residual
  window below. (b) also lets two sets claim one file; the effect on the old
  set's next open was not tested.
- **Mitigation in the prototype:** after each commit the writer adopts the
  generation it created and records a per-generation "seen" watermark; a seal
  counts only if nothing past it was seen; a WAL that reverts to a sealed
  generation resumes it. M1 with an H10 process: 23.7 M states, ok; removing
  any of the three rules is caught.
- **Residual window:** the model treats the post-commit observation as atomic
  with the commit. A writer crash between its commit and the observation,
  followed by an ungated delete, is undetectable. Not tested in the engine.
- **Fix (needs a decision):** document "member files of a replication-enabled
  set must not be opened by other builds" as unsupported, as 4.6 does for
  non-Zova tools; and for (b), make binding refuse a member whose owner file
  names a replication-enabled set (structural, small).
- **Evidence:** `results/e1_matrix.txt` (`frames` and `walmeta` rows for
  `b160` member paths and `bind member` for all builds);
  `results/m1_h10_mitigation.txt`, `results/m1_mutations_initial.txt`.

### 3.3 Generation adoption failure opened the gate (fixed)

- **Bug:** when adopting a new WAL generation failed inside the gate or the
  close rule (an I/O error), the gate allowed the restart.
- **Cause:** `copyTo(...) catch return true` in `gateInner` and
  `closeAllowsInner`.
- **Impact:** a TRUNCATE emptied main's WAL with no record: replay mismatches
  at k=3 and k=4 (P-S1 violated).
- **Fix (simple, done):** fail closed: `catch return src.isInvalid()`. A
  failed adoption now refuses (3 members × 10 s busy wait, WAL kept).
- **Evidence:** `results/e5_adopt_io_before_fix.txt`, `results/e5.txt`
  (`adopt-io`).

### 3.4 The salt-chain continuity rule invalidates valid histories (P-S4 as written)

- **Bug:** requiring each new WAL generation's salts to chain from the sealed
  previous one invalidated E3 histories at legitimate transitions.
- **Cause:** a WAL can legitimately pass through empty generations (TRUNCATE,
  last close, `-shm` rebuild) that leave no frames to chain from.
- **Impact:** false invalidation: standbys re-bootstrap for no reason.
- **Fix (design change, done in the prototype):** continuity is "the previous
  generation was sealed at its last copied frame, or the new generation
  follows an empty one", with the seen watermark and resume rules of 3.2.
  P-S4 should say "a break is a generation change without a seal", not "the
  salt chain is unbroken".
- **Evidence:** first E3 runs (three discontinuities, all legitimate); M1
  `salt-chain` mutation: false invalidation in 1,204 states.

### 3.5 Salts do not identify a WAL generation (fixed in the prototype, needs a design rule)

- **Bug:** two different empty generations both read as salts 0, mx 0. The
  copier treated a new empty generation as the abandoned one. Effects: (a)
  spurious gate refusals (m3 throughput collapse); (b) a cut resolved to the
  bootstrap position c=0 instead of 1,998 (E5 `retain`: replay mismatch on two
  slots).
- **Cause:** an empty WAL file reads as an all-zero header, and a TRUNCATE
  followed by a `-shm` rebuild produces that header again.
- **Impact:** wrong cut positions (wrong standby state) and stalls.
- **Fix (done):** a `has_empty` flag instead of zero salts as a sentinel, and
  the "sealed now" rule: a zero-salt empty header matches the abandoned empty
  generation only if the slot is not sealed at its current position. This
  relies on a cut that sees an empty WAL holding `WAL_READ_LOCK(0)` until its
  positions are resolved, so the next generation cannot be sealed meanwhile.
- **Fix (design, recommended):** give generations an identity that does not
  depend on salts, for example a counter in the replication state bumped under
  the gate, and extend M1 to model empty-generation reuse. The current fix is
  argued, not model-checked.
- **Evidence:** `results/e5_before_fixes.txt` (`policy-retain`), m3 repro
  before and after (`results/e3_m3_stall_stack.txt`,
  `results/e3_m3_after_fix.txt`), `results/e5.txt`.

### 3.6 A refused checkpoint waits the whole busy timeout (P-S5 not met)

- **Bug:** each refused RESTART or TRUNCATE costs CWAL's busy timeout (10 s)
  per member.
- **Cause:** the gate refuses the `WAL_READ_LOCK(1..4)` EXCLUSIVE lock with
  `SQLITE_BUSY`, and SQLite's busy handler retries until the timeout.
- **Impact:** under `retain`, or when a copy fails, a checkpoint stalls for
  10 s × members; the m3 configuration slowed to a near stop (stack:
  `walCheckpoint` → `sqliteDefaultBusyCallback` under
  `checkpointMemberMode`). E3 counts thousands of refusals (m1: 9,825
  against 1,340 allows); most are writer-side WAL restarts, which SQLite
  skips without waiting, but each refused checkpoint waits.
- **Fix (simple):** decide in `checkpointMemberMode` before calling SQLite:
  copy, and if frames are still uncopied, downgrade to PASSIVE or return
  "busy" immediately. Keep the `ioShmLock` gate as the backstop for paths that
  bypass `checkpointMemberMode`.
- **Evidence:** `results/e5.txt` (`adopt-io`: busy=3, 30,176 ms),
  `results/e3_m3_stall_stack.txt`, E3 status lines.

### 3.7 CWAL recovery with source markers can refuse a recoverable replica (H2 contradicted)

- **Bug:** in M2 (design as written), recover, then a checkpoint of a torn
  multi-member commit, then a crash leaves the replica unrecoverable: "YA's
  torn commit (marker (2, 3)) is checkpointed".
- **Cause:** the source's markers inside replica pages describe source
  commits, not the replica's apply; CWAL's marker rollback can act on them.
- **Impact:** a standby that must re-bootstrap after a crash sequence (R3).
  The engine sweeps did not reach this sequence.
- **Fix (design change, done in the prototype):** replica recovery ignores
  source markers; redo of stored envelopes after the apply record restores
  atomicity. M2 `replica-recover`: 10.8 M states, ok; E4 runs this way.
- **Evidence:** `results/m2_k3.txt`; E4 `REPL_H2=1` sweeps.

### 3.8 A membership change must be published atomically with the apply (fixed)

- **Bug:** a live reader saw cut 96's pages under cut 97's membership.
- **Cause:** readers resumed before the membership envelope's pages committed.
- **Impact:** a non-cut read (P-R1).
- **Fix (done):** the slot-to-file mapping changes and readers resume only at
  publication. The design note's 4.2 should state that readers are paused
  across a membership envelope.
- **Evidence:** E4 live runs before (`non_cut=1`) and after (0 in 3,328 and 334
  reads).

### 3.9 Backpressure has no stable error

- **Bug:** a blocked write fails with a generic `SqliteError` (`SQLITE_FULL`).
- **Cause:** the prototype returns `SQLITE_FULL` from the write-lock hook.
- **Impact:** callers cannot tell backpressure from a full disk (4.4 requires
  a stable error).
- **Fix (simple):** map it to a dedicated Zova error; the name is open (O3).
- **Evidence:** `results/e5.txt` (`policy-backpressure`).

### 3.10 One store bind failed with `Corrupt` in the E3 rerun (attributed: pre-existing CWAL bug)

- **Component:** Zova CWAL (`89b6aa9`), not replication.
- **Bug:** while a producer process has the set open, a workload bind of a new
  store sometimes fails with `Corrupt`: 1 of 3 E3 configurations in the rerun,
  and 4 of 15 reproduction runs (fresh set, producer polling with page hashes,
  1,200 operations). The bind is rolled back: the set passes `quick_check`
  afterwards and every replayed cut matches.
- **Cause (follow-up B, 7.2):** `cwal_set.readMembers` opens main's
  **database file** with `immutable=1` (`openImmutable`), which ignores the WAL
  and all locks, and prepares a schema query (`metadata.tableExists`). After a
  partial checkpoint (`nBackfill < mxFrame`) the database file holds some
  pages of a later commit and older versions of others: SQLite's checkpoint
  skips any page whose latest frame is above the safe frame
  (`walCheckpoint`, `iFrame>mxSafeFrame`). That file is not any commit's
  snapshot, so the schema b-tree can be torn. Partial checkpoints happen
  whenever another process holds a read snapshot; the producer's cuts are one
  such reader.
- **Impact:** a bind fails spuriously while any other process reads the set.
  Suspected, not shown: any other `readMembers` caller (open paths) can fail
  or read a wrong membership in the same window.
- **Fix (CWAL, structural, small):** never read main's database file
  immutably while main's WAL is not fully backfilled. Read membership through
  a normal WAL snapshot, or take the immutable read only after checking that
  `nBackfill == mxFrame` under a lock that prevents a new checkpoint
  meanwhile, and retry otherwise. Separate from replication; it needs its own
  issue.
- **Evidence:** `results/followup_b_bind_corrupt.txt`: 89b6aa9 with a plain
  `quick_check` reader every 300 µs fails in 5 of 6 trials (prototype with
  replication disabled: 5 of 6); with a schema-only reader or none, 0 of 6;
  every failure in the rerun had `nBackfill < mxFrame` in main's wal-index
  (7/5, 21/4, 27/4). `results/e3_bind_corrupt.txt` (first trace).

## 4. Recommended design adjustments

1. **Enabling** commits the protocol switch and checkpoints main before the
   history starts; failure to checkpoint fails the enable (3.1).
2. **P-S4** becomes generation continuity with seals, the seen watermark and
   the resume rule (3.4); **generation identity** comes from Zova, not salts
   (3.5).
3. **The gate never makes SQLite busy-wait:** the decision moves before the
   checkpoint call; `ioShmLock` stays as a backstop (3.6). P-S5 is then
   testable as written.
4. **Gate errors fail closed** everywhere (3.3).
5. **Replica recovery ignores source markers** and relies on redo (3.7); H2 is
   replaced by this rule in 4.2 and section 5.
6. **Membership envelopes** pause readers until publication, and the mapping
   change is part of the apply (3.8).
7. **The apply module is registered in `temp`**, not eponymously, and the
   applier resets its cache after each commit (E2: H4, H5).
8. **Backpressure** gets a stable error (3.9).
9. **Cut cost:** the producer batches, with a minimum cut interval, because
   cost follows the cut rate (E6, confirmed by follow-up C, 7.3). The
   wake-up mechanism is a remaining decision.
10. **Member files:** make binding refuse a member of a replication-enabled
    set (3.2); and either document access by other builds as unsupported or
    adopt protection P3 (7.1).

## 5. Remaining risks and untested areas

- **Power loss:** every crash was a process kill. The invalidation record, the
  history segments, the apply record and the envelope store were not tested
  for power loss or `ENOSPC`.
- **Multi-writer CWAL** (D17-D20): E3 used one writer process plus the
  producer. The inline copy in `checkpointMemberMode` (`replCopyLive`), the
  gate and the post-commit observation were not exercised with concurrent
  writer processes.
- **The H10 residual window** (3.2) and the zero-salt rule (3.5) are argued,
  not model-checked.
- **Coverage bounds:** M1 has 2 members and 4 commits; M2 K=3; E4 covers two
  histories with COMMIT sweeps capped at 120 events; E3 is three seeds.
- **Enabled tail latency** (E6): explained as filesystem `fsync` stalls
  (7.4); tail latency on other filesystems and devices was not measured.
- **E3 bind `Corrupt`** (3.10): attributed to a pre-existing CWAL bug; not
  fixed here, and the other `readMembers` callers were not tested.
- **Member-file protection P3** (7.1) was tested by file manipulation only;
  no VFS implementation exists, and held (live) sets were not tested.
- **Not prototyped:** the history-retention limit for unacknowledged standbys,
  commit tokens, received and applied acknowledgements as an API, promotion
  and path rewriting, discontinuity detection at open with re-mint (F10), the
  segment format (F11) beyond what E3 and E4 needed, WASM.

## 6. Decisions for the maintainer

Status on 2026-12-06, after the maintainer's response:
- **Decided:** 1 (`cwal-2-repl`), 4 (`invalidate`, `retain`,
  `backpressure`; limits in bytes; `ReplicationBackpressure`), 5
  (Zova-managed generation identity), 6 (replica recovery ignores source
  markers), 7 (immediate Busy).
- **Investigated, decision still open:** 2 (follow-up A, 7.1), 3 (follow-up C,
  7.3).
- **Still open:** 8 (CI qualification).

The decisions that remain before a production roadmap are in section 7.5.
The original list follows.

1. **F9 protocol value:** E1 supports a distinct `commit_protocol` value
   (`cwal-2-repl` in the prototype) for main, provided enabling checkpoints
   main. Approve the mechanism and choose the name.
2. **Member-file gap (3.2):** document as unsupported, or require a stronger
   member-level refusal (no mechanism found that stops v1.6.0 before it
   checkpoints).
3. **F6 wake-up:** variants 5 and 6 were not built. Choose between building
   them in the prototype first, or deciding from the polling data with a
   minimum cut interval.
4. **F5:** policy names (`invalidate`, `retain`, `backpressure` used here),
   limit unit (the prototype uses frames per member), and the backpressure
   error name.
5. **Generation identity (3.5):** approve a Zova-maintained generation
   identity in format 16 storage.
6. **Replica recovery (3.7):** approve ignoring source markers on replicas;
   this changes F2's recovery text.
7. **Gate refusal semantics (3.6):** a public RESTART or TRUNCATE checkpoint
   that cannot copy returns busy at once (or runs PASSIVE) instead of waiting.
8. **CI qualification:** whether to run longer torture or qualification runs
   (power-loss style crash injection, multi-writer) in CI before production
   issues.

## 7. Follow-up investigations (2026-12-06)

These ran after the maintainer approved `cwal-2-repl`, Zova-managed generation
identities, the revised replica recovery, immediate Busy for gate-refused
checkpoints, and the F5 policies with byte limits and
`ReplicationBackpressure`. They were limited to the four requested questions.
The full prototype suite was not rerun. Engine changes for these runs:
`engine/engine-followup.patch`, on top of `engine/engine.patch`. Scripts:
`followup/`.

### 7.1 A: member-file protection against incompatible openers

**Question:** is there a durable protection that stops an incompatible opener
before it checkpoints or deletes a member's WAL (3.2)?

**Method:** `followup/member_guard.py`. The prototype makes a
replication-enabled set (`main.zova` + `vec.zova`) in E1's `clean` and
`frames` states. A candidate protection is applied to the member by file
manipulation, standing in for what a CWAL VFS would keep on disk. Then each of
12 openers runs against the member path:
- the E1 member paths of v1.6.0 and `89b6aa9`: C ABI open, read-only open,
  bind into another set, CLI;
- the `sqlite3` 3.53.4 CLI;
- Python's `sqlite3` (read, read-only URI, write).

Every file is hashed before and after. Afterwards the protection is undone
and the prototype runs `zova check main.zova`.

| Protection | What is on disk |
|---|---|
| P0 | nothing (E1's state) |
| P1 | page-1 bytes 18/19 (write and read format version) of `vec.zova` = 3 |
| P2 | `vec.zova-wal` renamed to `vec.zova-zwal` |
| P3 | P1 + P2 |

Results, as cells where nothing but `-shm` changed, out of 12:

| State | P0 | P1 | P2 | P3 |
|---|---|---|---|---|
| clean | 5 | 11 | 5 | 11 |
| frames (WAL holds frames) | 5 | 5 | 5 | 11 |

- **P0:** with frames in the WAL, six openers checkpoint and delete the member
  WAL: v1.6.0 open, bind and CLI; the `sqlite3` CLI; Python read and write.
  The `89b6aa9` bind takes the member (`ZOVA_OK`). (In the clean state most
  "changed" cells only create an empty `-wal` and `-shm`.)
- **P1 alone does not help when the WAL holds frames.** The same six openers
  report "not a database" (`NotZovaDatabase`, `SQLITE_NOTADB`), yet still
  checkpoint and delete the WAL. This matches the source analysis: SQLite
  opens an existing WAL before it checks the read version, and closing the
  refusing connection checkpoints it.
- **P2 alone is unsafe.**
  - No WAL is deleted, but SQLite tools read the stale database file without
    any error.
  - Several openers leave a new foreign `-wal` next to the hidden one.
  - A foreign write corrupts the member. After the undo, the set fails to
    open, and `integrity_check` on the member reports "database disk image is
    malformed".
- **P3 stops every opener in both states.** Every opener refuses
  (`NotZovaDatabase` or "file is not a database"), and the member's database
  file, WAL and `-shm` are unchanged. The one exception is the `89b6aa9`
  bind, which rewrites `vec.zova-cwal-own` before it fails with
  `SqliteError`; the original set still checks ok. `89b6aa9` is an unreleased
  development build, and v1.6.0 changes nothing under P3.

**What P3 needs in the engine (not implemented; estimate from reading the
source):**
- **WAL name.** The CWAL VFS maps the member WAL name to the hidden name in
  `xOpen` (`SQLITE_OPEN_WAL`), `xAccess` and `xDelete`. Today `register` only
  overrides `xOpen` and `xDelete`.
- **Version bytes.** On the member database file, `xWrite` at offset 0 stores
  bytes 18/19 = 3 and `xRead` at offset 0 returns 2. SQLite therefore always
  sees a WAL-mode header, and every checkpoint that rewrites page 1 keeps the
  protection on disk.
- **WAL frames keep the true value.** Page-1 frames are covered by the WAL's
  cumulative checksums. A foreign opener that found a modified frame would
  treat the WAL as ending there, and could checkpoint and delete it.
- **Enable and disable.** Both must move a member between the plain and the
  protected layout in a crash-safe order; that order is not designed yet.
- **Other readers.** Every Zova path that reads a member file or names
  `-wal` outside the CWAL VFS needs review. CBM finds 10 non-test files under
  `src/` that mention `-wal`: `cli.zig`, `cli/inspect.zig`,
  `cli/inspect_render.zig`, `cli/render.zig`, `cli/parse.zig`,
  `cli/extensions.zig`, `cwal/cwal.zig`, `database/cwal_set.zig`,
  `database/migration_publication.zig` and `graph.zig`. They were not
  inspected one by one.
- **Copies by hand.** A file-level copy of a protected set must include the
  hidden WAL. This has to be documented.

Not tested: a held (live) set, power loss during the layout transitions, main
under P3, WASM.

**Evidence:** `results/followup_a_member_guard.txt`.

### 7.2 B: the bind `Corrupt` error without replication

**Question:** does 3.10 reproduce with an ordinary concurrent reader, and does
it predate replication?

**Method:** `followup/bindrace.zig` with `followup/run_bindrace.sh`, using
only the public API. It runs E3's operation mix (seed 10, 1,200 operations)
without replication, alongside a separate reader process that polls every
300 µs.

| Build | Reader | Trials with a failed bind |
|---|---|---|
| `89b6aa9` | `quick_check` on every schema | 5 of 6 |
| `89b6aa9` | `sqlite_schema` count only | 0 of 6 |
| `89b6aa9` | none | 0 of 6 |
| prototype, replication disabled (`cwal-2`) | `quick_check` | 5 of 6 |
| `89b6aa9` rerun, printing main's wal-index | `quick_check` | 4 of 4 |

**Result:** the error predates replication and needs no producer. Every
failure in the rerun had `nBackfill < mxFrame` in main's wal-index (7/5, 21/4,
27/4), i.e. a partial checkpoint. The cause and the fix are in 3.10.

**Evidence:** `results/followup_b_bind_corrupt.txt`.

### 7.3 C: wake-up variants 5 and 6, coalescing, minimum cut interval

**Question:** what do the wake-up variants cost, and what do coalescing and a
minimum cut interval change?

**Variants:**

| Variant | Wake-up |
|---|---|
| 5 | Producer thread inside the writer process. |
| 6 | Producer in its own process. |

Both wake on a futex in the `MAP_SHARED` replication state file. A SQLite
WAL hook, which runs after each commit, bumps a commit sequence; it calls
`FUTEX_WAKE` only when a producer has registered as waiting. CWAL disables
SQLite's autocheckpoint, so the WAL hook is free to use.

**Coalescing:** the producer starts the next cut no earlier than the minimum
interval m after the previous cut started. Commits that arrive meanwhile go
into one envelope.

**Method:** `followup/run_wake.sh 3 3`:
- `bench/commit_modes.zig`, ReleaseFast, no eatmydata, `protocol=cwal
  stores=2`;
- 3 s points, 3 repetitions, variants interleaved;
- a full-rate pass, plus a paced pass with 20 ms between commits (about 120
  commits per 3 s);
- a 5 s idle run without commits.

Medians.

**Metrics:**
- **Envelope latency:** from the first commit not yet in a cut (stamped by
  the WAL hook) to the cut being durable in `cuts.log`.
- **Writer CPU in variant 5** includes the producer thread.

Full rate, throughput relative to `89b6aa9` in the same run:

| Variant | single-main | cross-2 | Cuts per 3 s (single/cross) | Envelope latency p50/p99 ms (single) | Producer CPU s (single) |
|---|---|---|---|---|---|
| disabled | 92 % | 106 % | | | |
| enabled, WAL hook | 94 % | 101 % | | | |
| enabled, no hook | 94 % | 104 % | | | |
| 4, poll 1 ms | 56 % | 69 % | 131 / 87 | 43 / 131 | 0.70 |
| 4, poll 10 ms | 69 % | 74 % | 95 / 65 | 52 / 168 | 0.48 |
| 5, m = 0 | 51 % | 66 % | 114 / 78 | 45 / 128 | 0.58 |
| 5, m = 10 ms | 54 % | 69 % | 119 / 80 | 42 / 83 | 0.75 |
| 5, m = 50 ms | 68 % | 75 % | 61 / 64 | 71 / 253 | 0.34 |
| 6, m = 0 | 53 % | 65 % | 119 / 78 | 44 / 99 | 0.75 |
| 6, m = 10 ms | 51 % | 58 % | 117 / 66 | 45 / 85 | 0.76 |
| 6, m = 50 ms | 62 % | 75 % | 60 / 65 | 71 / 150 | 0.36 |

Paced, single-main (commit latency is unaffected except where noted):

| Variant | Cuts | Envelope latency p50/p99 ms | Producer CPU s | Writer commit p99 ms | Writer wake-ups |
|---|---|---|---|---|---|
| enabled, no producer | | | | 6.9 | |
| 4, poll 1 ms | 260 | 21.1 / 65.8 | 0.83 | 13.9 | |
| 4, poll 10 ms | 119 | 33.9 / 58.1 | 0.62 | 9.9 | |
| 5, m = 0 | 119 | 16.1 / 20.7 | 0.73 | 19.6 | 116 |
| 6, m = 0 | 122 | 15.4 / 35.9 | 0.69 | 7.1 | 118 |
| 6, m = 10 ms | 124 | 14.2 / 29.8 | 0.70 | 8.9 | 121 |
| 6, m = 50 ms | 62 | 43.8 / 125.7 | 0.34 | 8.6 | 38 |

Idle for 5 s:

| Variant | Cuts | Producer CPU |
|---|---|---|
| poll 1 ms | 875 | 1.09 s |
| poll 10 ms | 335 | 0.51 s |
| wake, m = 0 | 1 | 0.04 s |
| wake, m = 50 ms | 1 | 0.05 s |

**Findings:**
- **The wake-up cost is not measurable.** "Enabled" with the WAL hook and
  "enabled, no hook" are within noise.
- **At full rate the producer never sleeps** (0 writer wake-ups), so the
  mechanism does not matter there.
  - Each cut takes about 20-40 ms, mostly `fsync`s, and new commits are always
    pending.
  - Throughput follows the cut rate.
  - The minimum interval is the lever: m = 50 ms halves the cuts and raises
    throughput from 51-56 % to 62-68 % (single-main) and from 65-69 % to 75 %
    (cross-2), at an envelope latency p50 of about 70-80 ms.
- **At a low commit rate the wake-up decides latency and idle cost.**
  - Variant 6 delivers the lowest envelope latency (p50 14-15 ms, about one
    cut) with no visible writer cost.
  - Polling every 1 ms is slower (p50 21 ms) and makes empty cuts.
  - At idle the wake-up costs about nothing; the prototype poller cuts
    unconditionally. A poller that skips empty cuts was not measured.
- **Variant 5 has no advantage over variant 6.** It adds the producer's CPU
  to the writer process, and in the paced pass the writer's commit p99 rose
  to 19.6 ms (variant 6: 7.1 ms).
- **Limits of the data.**
  - Three repetitions on one btrfs machine.
  - Single runs show `fsync` outliers (7.4), for example cross-2 with variant
    6, m = 10 ms: p99 54 ms.
  - The data cannot rank m = 0 against m = 10 ms.
  - The per-cut `fsync` cost (each slot log plus `cuts.log`) was not
    optimized or isolated.

**Recommendation (for the decision in 7.5):** variant 6, a cross-process
futex that the writer touches only when a waiter is registered, with a
configurable minimum cut interval. The default would lie between 10 and
50 ms: 10 ms favours latency at low rates, 50 ms favours throughput under
load.

**Evidence:** `results/followup_c_wake.txt`.

### 7.4 D: enabled-mode p99 spikes

**Question:** what caused E6's enabled-mode tail spikes (62-351 ms)?

**Method:**
- `followup/run_spikes.sh 8 3`: disabled against enabled without a producer,
  8 repetitions, both shapes, logging every commit over 20 ms. The engine
  traced every checkpoint (mode, result, time), every inline copy and every
  gate refusal with monotonic timestamps.
- `followup/run_fsync_check.sh 4 3`: the same under `strace -f -T`, limited
  to `fsync` and `fdatasync`.

| Variant | Slow commits (> 20 ms) | > 50 ms | > 200 ms | Max |
|---|---|---|---|---|
| disabled | 34 | 9 | 1 | 676 ms |
| enabled, no producer | 38 | 11 | 4 | 716 ms |

- **No engine event explains the spikes.** The enabled runs had no inline
  copy and no gate refusal, only passive checkpoints and handle closes. No
  engine event fell inside 33 of the 38 slow enabled commits; the other 5
  overlapped a passive checkpoint or the final close.
- **Every slow commit matches one `fsync` of nearly the same duration, in
  both variants**, for example:

  | Commit | `fsync` |
  |---|---|
  | 120.0 ms | 119.8 ms |
  | 135.9 ms | 135.4 ms |
  | 43.3 ms | 43.0 ms |
  | 27.6 ms | 27.4 ms |

**Result:** the spikes are filesystem `fsync` stalls on this btrfs machine,
not replication. In E6, 3 of 16 enabled runs happened to catch the large
ones and no disabled run did. Tail latency on other filesystems was not measured.

**Evidence:** `results/followup_d_spikes.txt`,
`results/followup_d_trace_example.txt`.

### 7.5 Decisions that remain before the production roadmap

1. **Member-file protection.** Choose one:
   - (a) adopt P3 for the members of replication-enabled sets: VFS name
     mapping and the version-byte transform, plus the reader review in 7.1;
   - (b) document access by other builds and tools as unsupported.

   In either case, decide whether binding refuses a member whose owner file
   names a replication-enabled set (3.2). Also decide whether P3 should cover
   main, or all CWAL sets.
2. **F6 wake-up.** Choose the mechanism (variant 6 recommended) and the
   default minimum cut interval, and whether the interval is configurable.
3. **The `readMembers` CWAL bug (3.10).** It predates replication and affects
   2.0 CWAL sets without replication. Decide whether to fix it as its own
   CWAL issue ahead of the replication work.
4. **Production qualification scope.** Decide which of the CI runs listed in
   the design note gate which milestone: power-loss and `ENOSPC` injection,
   multi-writer CWAL with replication, model extensions and larger bounds,
   wider E3 and E4 runs, the SQLite qualification Q1-Q5, and the
   incompatible-opener matrix as a regression test.
