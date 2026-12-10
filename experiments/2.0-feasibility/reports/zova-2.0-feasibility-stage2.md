# Zova 2.0 feasibility, stage 2: local durable prepared transactions (R2)

Date: 2026-12-09. Branch `exp/2.0-feasibility`, baseline b318906. Not
committed or pushed. Scope: one CWAL set on one machine; not replicated, no
promotion, no R1.

Changes (experimental only): `src/cwal/cwal.zig` (+617/−16),
`src/exp_prepare_driver.zig` (driver), a `zig build exp-prepare` step in
`build.zig`. The Data page layout changed (`snap_layout` 8, holds array at
offset 4792); no public binding, C ABI, package or format version touched.
Vendored SQLite untouched; resolution uses the existing wrapper-TU page
module (`zova_page_apply`, src/zova_sqlite.c).

## Architecture investigated

A prepare is a declared CWAL transaction's commit that never becomes visible:

1. **Commit path, marked.** `Conn.prepare(xid)` sets `prep_xid`, forces
   markers on every write member (also for one member), and runs SQLite's
   commit. The commit entry in the shared page carries `prep_flag`; the solo
   path is skipped, so the commit opens windows (readers keep their old
   snapshot) like a multi-member commit.
2. **Commit frame invalid on disk.** In the VFS write path, the commit frame
   header of a prepare is written with salt-1 flipped. The live wal-index
   still records the frames (they stay behind windows), but no WAL recovery
   accepts them.
3. **Phase two (`preparePhaseTwo`), still holding R[m] EX for every write
   member:**
   - reserve a hold slot `i` (state 1, `num`, `xid`, write/read masks) in one
     page update;
   - capture: per write member, read the frames between the window's saved
     header and the live header; keep the last image per page; take the
     database size from the commit frame;
   - write the sidecar `<main>-cwal-prep-<i>` (header, per-member
     `slot/page_size/ntrunc/npages`, pages, Wyhash), with tmp + fsync +
     rename + directory fsync;
   - `rollBackMember` every write member back to its saved header (WAL
     truncated, header rewritten with change counter + 1);
   - one page update: close the windows without a version bump, clear the
     entry, and set the hold to state 2. Only after that does `endStatement`
     release R, so the reservations transfer to the hold with no gap.
4. **Holds.** A `hold_mask` in the page (write ∪ read masks of state-2
   holds) is checked lock-free in `deathCheckNeeded`. `heldR` refuses an EX
   acquisition of a held member with `error.Busy`. Read holds block EX on
   their read members (serializability of the prepared reads). Exempt:
   checkpoints, wal-index rebuilds (they write no member data), and a
   resolver on its own write members.
5. **Death.** A flagged entry is always rolled back: the death-check solo
   finish and fence recovery's "complete" path skip it. Fence recovery then
   settles a reserved hold: it becomes a hold if its sidecar is valid, and is
   dropped otherwise. When the set is reopened with no live process
   (`recoverAlone`), holds are rebuilt from the sidecars, and the marker
   counter is floored at the highest sidecar number.
6. **Resolution (`resolvePrepared(xid, commit)`)** from any handle or
   process:
   - **commit** — `beginDeclared(0, W)` (exempt on W), still held? If the
     marker on W's lowest member equals `num`, the transaction is already
     applied. Otherwise write the sidecar's images and truncation through
     `temp.zova_page_apply`, with `marker_num = num`, and commit. Then
     unlink the sidecar, fsync the directory, and release the hold.
   - **abort** — unlink the sidecar, then release the hold.

   A hold without a sidecar counts as resolved. No separate decision record
   is needed: while W is held, `marker == num` means applied.

## Experiments and exact results (demonstrated; tmpfs unless noted)

### Semantics (`scenario`, one process, 3 handles): 0 failures

- prepare on members {0,1} reading {2}: hold installed (w 011, r 100).
- A reader and the preparing handle both see neither member's prepared rows.
- Declared write on held member 0: `Busy` in 7 µs. Declared write on
  read-held member 2: `Busy`. Statement write on member 1: refused. An OCC
  transaction begun before the prepare: write to member 0 refused
  (`Conflict`).
- Read transactions and an OCC read on held members work.
- TRUNCATE checkpoint of held member 0 and PASSIVE of member 1 ran.
- Commit from another handle; second commit and a later abort: no-ops.
  Rows are visible everywhere after the commit, members writable, integrity
  ok.
- Abort: rows never appear; member writable afterwards.
- Deferred-FK violation: the prepare fails like a commit
  (`FOREIGN KEY constraint failed`); no hold is left.
- Two prepares sharing read member 2 both prepare and both commit.

### Capture completeness (`oracle`): 6/6 byte-identical

Set X: the workload committed normally. Set Y: the same workload prepared,
then committed from a second handle. After a TRUNCATE checkpoint, every
member file of X and Y is byte-identical, the logical digests are equal and
integrity is ok. Workloads:

- basic: 200 inserts per member, 2 members;
- big: 20-page cache, so spills; overflow pages; deletes and frees; updates
  (3250 pages);
- savepoint: rollback-to plus a nested release;
- fk: child row before parent, valid at commit;
- shrink: `auto_vacuum=full` with a large delete, so the file is truncated;
- schema: `CREATE TABLE` / `CREATE INDEX`, which change page 1.

In every workload the preparing connection still saw the pre-prepare page
counts after its prepare, so its pager cache was not stale.

### Process death during prepare (`kill.sh`): 14/14 correct

SIGKILL points: `write-m1`, `sync-m1`, `phase2`, `prep-before-rename`,
`prep-sidecar-durable`, `prep-before-rollback`, `prep-before-install`.
Each ran online (another process keeps the set open, so fence recovery
handles it) and offline (no process left, so `recoverAlone` does).

- **Before the sidecar is durable:** nothing is visible, no hold remains, all
  members are writable, resolve is "nothing to do". The `.tmp` file is
  removed by recovery.
- **After it is durable:** nothing is visible, the hold is kept (members 0
  and 1 `Busy`, member 2 writable), and `resolve commit` from a new process
  gives 2200/2200/2000 rows with integrity ok.

### Process death during resolution (`rkill.sh`): 12/12 correct

Kill points: `resolve-before-commit`, `sync-m1`, `phase2`,
`resolve-before-unlink`, `resolve-before-release` (commit), and
`resolve-before-release` (abort). Each ran online and offline, then the
resolution was retried.

- Every retry ended with the right state (commit 2200/2200/2000, abort
  2000/2000/2000) and nothing was applied twice.
- Offline kills at `sync-m1`/`phase2` left the resolution commit durable
  (ordinary WAL recovery). The retry saw `marker == num` and did not
  re-apply.
- Online, the same kills were rolled back by the fence, and the retry
  applied the images.
- Hold without a sidecar: online, the retry released it. Offline, it was
  never rebuilt.

**Out-of-order numbers:** a prepare took number 1 on {0}; 3 commits on {1,2}
then took numbers 2-4; the resolution (number 1 < newest 4) was killed at
`sync-m0` / `phase2`, online and offline. Recovery accepted it (markers
1/4/4, no "markers disagree") or rolled it back, and the retry finished:
2200/2003/2003, integrity ok.

### Negative controls (each mechanism removed): violations detected

| Removed | Kill | Observed |
|---|---|---|
| commit-frame salt invalidation | offline, prep-before-rollback | prepared rows **visible after restart** (2200) while the hold exists |
| (same) | online | no effect: fence rollback covers it — the salt matters only when no process survives |
| `prep_flag` | online, prep-before-rollback | fence recovery **completed** the dead prepare (completed=1): published without a decision, the hold left reserved and ignored |
| `prep_flag` | online, phase2 (no sidecar) | same: published, 2200 rows |
| marker counter floor | offline, after deleting `-cwal-snap` | counter 0 < prepared number 1: the next marker-writing commit would reuse the prepare's number |

These confirm the warning: forcing CWAL markers alone makes the existing
recovery keep a dead prepare. The flag, the on-disk invalidation and the
counter floor are each needed.

### Performance

Unused overhead (same driver, built against baseline HEAD CWAL vs the
experiment, alternated 3×):

- tmpfs, n=3000: 1 member 34 µs p50 in both builds, 27.0-27.7k/s vs
  27.5k/s; 3 members 97-98 µs p50 in both, 9.5-9.6k/s vs 9.6-9.7k/s.
- btrfs, n=300: within run-to-run noise (1 member 4.5-5.6 ms p50, 3 members
  15.8-16.0 ms p50 in both).

**No measurable overhead.**

Prepare and resolve latency, excluding SQL execution, p50 in µs. The
"commit" column is `commit()` of the same work:

| members × rows | commit | prepare | resolve(commit) | sidecar |
|---|---|---|---|---|
| tmpfs 1 × 1 | 30 | 142 | 128 | 13.5 KB |
| tmpfs 2 × 1 | 63 | 213 | 172 | 27 KB |
| tmpfs 1 × 100 | 86 | 258 | 207 | 46 KB |
| tmpfs 2 × 100 | 175 | 409 | 317 | 92 KB |
| tmpfs 1 × 1000 | 247 | 666 | 458 | 163 KB |
| tmpfs 2 × 1000 | 496 | 1174 | 805 | 326 KB |
| btrfs 1 × 1 | 4551 | 18465 | 9245 | |
| btrfs 2 × 1 | 9360 | 28834 | 13919 | |
| btrfs 2 × 100 | 12263 | 34408 | 15847 | |
| btrfs 2 × 1000 | 12913 | 32148 | 17251 | |

- The big workload (2 members, 3250 pages) took a 43 ms prepare: capture
  18.7 ms, sidecar 6.9 ms (13.3 MB), rollback 3.3 ms, install 7 µs.
- **fsyncs** (btrfs, 2 members, 100 rows, strace): a commit costs about 2.4;
  a prepare plus its resolve costs about 9 (prepare ≈ 5.6: WAL syncs,
  sidecar, directory, rollback; resolve ≈ 3.4: a commit plus a directory
  fsync). Each prepare also does 1 rename and 2 ftruncates.
- **Bytes**: each page is written 3× (WAL during prepare, sidecar, WAL during
  resolve) vs 1× for a commit. Staging = pages × (page_size + 4) + header.
- **Contention** (3 s each): unrelated member 2's commits/s with and without
  a hold on {0,1} were 26.7k vs 26.6k (tmpfs) and 183 vs 204 (btrfs, noisy).
  Writes to the held member are refused at once (15-35 µs); there is no
  waiting.
- **Checkpoints with unresolved prepares**: they run. The prepare's frames
  are gone from the WAL after the rollback, so checkpoints never see them.

## Failures during the stage and their diagnosis

1. *Reopen after the preparing handle closed failed with SQLITE_PROTOCOL.*
   The first open rebuilds each member's wal-index under R[m] EX, and the
   hold refused it. A rebuild writes no member data, so it is now exempt.
2. *Resolution from a second handle in one process failed.* The page-module
   registration flag was per thread, but registration is per connection. It
   is now a Conn field.
3. *Oracle mismatches on every member, including untouched ones.* The set
   creation used `randomblob`, so X and Y differed from the start (a harness
   bug). Seeding is now deterministic.
4. *A pathZ ring-buffer alias panic and a misleading first latency table*
   (the commit timing included SQL execution). Both were harness bugs and
   are fixed.

## Differences from the proposal

- Prepare = a hidden commit plus capture plus rollback, not a pre-staged
  frame set. Pre-staged markers alone are unsafe (demonstrated by the
  negative control).
- No local decision record: `marker == num` under the hold is the
  idempotence test.
- Holds refuse rather than queue (`Busy`). A waiting variant was not
  explored.
- The hold table has 8 fixed slots in the shared page; the sidecar is
  indexed by slot, so recovery needs no readdir.

## Uncertainties / not tested

- **The abort guard is missing.** An abort after a commit was applied but
  before its sidecar was unlinked would drop the hold of a committed
  transaction. Data stays committed, but the coordinator gets "done" for the
  wrong outcome. A `marker == num` check before abort closes it (not
  implemented).
- **No power-loss tests**, only process death. The ordering relies on fsync
  of the sidecar and directory, which was not verified on real power loss.
- **The counter-floor consequence was reasoned, not observed.** The test
  showed the counter regress; the effect of a duplicate number on
  `recover()` was not produced.
- **Read holds are enforced only against EX acquisitions.** The
  serializability argument for the prepared reads (no writer may change a
  read member until resolution) is reasoning, not tested under concurrency.
- **Hook builds only.** Both builds used `test_hooks=true` (ReleaseSafe), so
  the overhead comparison is like-for-like but not the production build.
- **Hold slots are limited to 8.** Exhaustion returns `Busy` at prepare.
- **Not tested:** `-cwal-snap` loss in combination with a live process, bound
  stores, replication sources (a prepare on a replication-enabled set),
  membership changes while a hold exists, and Windows.

## Did the assumption survive?

**Yes, with corrections.** Local durable prepare on CWAL is feasible:

- captured frames are complete (byte-identical across 6 workloads);
- prepared changes stay invisible;
- the prepare survives process death at every tested point;
- another process can resolve it, idempotently and crash-safely;
- holds are rebuilt after reopen;
- conflicting writes are refused while unrelated members keep full
  throughput;
- there is no measurable cost when the feature is unused.

It needs three mechanisms beyond the proposal:

- a prepare flag that recovery honors;
- an on-disk invalid commit frame;
- a marker-counter floor from the sidecars.

Without any one of them a dead prepare is published or a number is reused.
