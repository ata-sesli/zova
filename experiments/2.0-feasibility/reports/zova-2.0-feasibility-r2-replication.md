# Zova 2.0 feasibility, round 2: replicated prepared transactions

Date: 2026-12-10. Branch `exp/2.0-feasibility` (baseline b318906), all
uncommitted. Builds on stage 3 (`zova-2.0-feasibility-stage3.md`) and
the round-2 R2 notes (`zova-2.0-feasibility-r2-prepare.md`).

Labels:
- **[D]** demonstrated by an experiment in this round;
- **[S]** established from source, with the location;
- **[R]** reasoning;
- **[H]** an untested hypothesis.

Experiment code: `src/exp_prepare_driver.zig` scenarios `replprep`,
`replopen`, `replcut` and `promosim`, plus the scripts in
`experiments/2.0-feasibility/round2/scripts/rwin*.sh`. All results are in
`experiments/2.0-feasibility/round2/logs/replication.log`. The sets live on
tmpfs, use 3 members, process death only, and no power loss.

## 1. X1: can a replication copy path capture unpublished prepare frames?

### Paths inventoried [S]

| Path | Header it uses | During another handle's prepare window |
|---|---|---|
| Producer cut: `replCutOpen` → `repl_history.cut` → `Source.copy` (cwal.zig ~3291) | `takeCut(full)`: for a window member, the saved `d.hdr[m]` (cwal.zig ~5495) | excludes the prepare's frames |
| Restart/truncate checkpoint: `checkpointMemberMode` → `replBeforeRestart` | live, after `acquireR(m, EX)` (cwal.zig ~4988) | cannot run: the preparer holds R[m] EX until its window closes |
| VFS gate (`Source.gate`, `sealIfCopied`) | live | same: only under a checkpoint holding R[m] EX |
| Last close: `replCloseRule` → `closeAllows` | live | runs only when the handle is alone (`alone_held`), so no other window exists |
| Own WAL hook: `replWalHook` → `postCommit` | live | runs after `sqlite3_step` returns. Phase two has already rolled the frames back |
| **Another handle's open: `replCheckOpen` → `checkOpen` → `reconcile`** | **live** | **raises `Shared.seen` from the prepare's unpublished frames** |
| `replStatus`, `tokenPosition` | live | reporting only |

`reconcile` copies nothing: it raises `seen`, adopts generations, or
records a discontinuity. It does not archive frames.

### Results [D]

`replprep` enables replication on a set before its first open, so each
stream starts at frame 0 and the origin is the database file. It then:
1. commits and cuts;
2. prepares a `big` workload on {main, m1} and cuts;
3. runs a TRUNCATE checkpoint while the transaction is prepared;
4. resolves;
5. commits again, cuts, checkpoints and cuts.

Every envelope 1..durable_k is then replayed onto copies of the origin
files and compared with the live set.

| Run | Archive replay = live set | Integrity | Outcome row on the replica |
|---|---|---|---|
| commit, one handle | equal | ok | 1 (committed) |
| abort, one handle | equal | ok | 2 (aborted) |
| commit, second process opens *and* cuts while the first is paused at `prep-before-rollback` | equal | ok | 1 |
| abort, same | equal | ok | 2 |

- No path archived a prepare frame.
- The concurrent cut taken inside the window copied nothing
  (`copied=3` before and after).
- With one handle, the prepare left `seen` unchanged (3 before and after).

### Defect found [D]

- **Component:** Zova CWAL replication source (`replCheckOpen` /
  `repl_source.reconcile`). It affects prepared transactions only, and
  probably also commits that fence recovery rolls back [R, not tested].
- **Bug:** a writer handle that opens while another handle has a prepare
  window open raises `Shared.seen` to the prepare's unpublished frame
  count. The prepare then rolls those frames back.
- **Cause:** `replLive` returns the live wal-index header, which includes
  a window's frames. Cuts already avoid this by using the window's saved
  header (`takeCut`).
- **Impact** (a liveness bug, not corruption: the history stays correct):

  | Condition | Effect |
  |---|---|
  | resolved COMMIT (the same number of frames is republished) | `copy_lag_bytes` reports about 13.4 MB of phantom lag; TRUNCATE checkpoints of the held members are refused (`ran=false`) until the resolution |
  | resolved ABORT | the phantom `seen` (1628) stays above the live WAL (117 after a later commit). TRUNCATE/RESTART checkpoints of main and m1 are still refused at the end, and `copy_lag_bytes` reports 12.4 MB. This lasts until later commits pass frame 1628 |
  | `copy_lag_limit_bytes` = 1 MiB (invalidate policy) | the history is **invalidated** (`ReplicationHistoryInvalidated`), so every standby needs a new bootstrap |
- **Fix (simple, prototyped):** `replLive` reads the window bits and saved
  headers under the page sequence lock, as `takeCut` does. For a window
  member it reports the saved header's frame count, or 0 when the window's
  commit restarted the WAL.
- **Evidence:**
  - with the fix, all four window runs show `seen=3`, no phantom lag,
    checkpoints allowed and no invalidation;
  - the mutation `repl-live-raw` (old behavior in process B) reproduces
    every symptom, including the invalidation;
  - the existing suites with the fix: see "Suites" below.

### Suites [D]

The existing suites pass with the `replLive` change applied:
- `test-cwal` (66 passed, 34 skipped);
- `test-cwal-hooks` (100 passed);
- `test-cwal-membership` (26 passed);
- `test-replication` (129 passed);
- `test-replication-crash` (23 passed).

Debug build, local, under eatmydata; 12 min 40 s. Log:
`experiments/2.0-feasibility/round2/logs/suites-replLive.log`. CI was not
run.

### Negative controls [D]

| Control | Expected | Result |
|---|---|---|
| `no-window-cut` in process B (the cut uses the live header for window members) | the cut must not silently archive prepare frames | B's cut fails with `ReplicationHistoryDiscontinuity`, and the history is invalidated: it **fails closed** |
| `repl-live-raw` in process B | the defect reappears | reproduced |
| `REPLAY_DROP` (the replay skips one page) | the comparison must notice | integrity `BAD`, digest mismatch |

## 2. X2: promotion before hold reconstruction, with main ∈ W

### Experiment (`promosim`)

The simulation:
1. Source S prepares xid 60 (`big` workload on W) and checkpoints.
2. Its files and sidecar are copied to T. T is the standby's files at the
   cut carrying the prepare record, plus the record.
3. On T, a "promotion commit" writes member P while T has no hold, as
   `commitPromotion` does today before the first open rebuilds holds. It:
   - lengthens 60 existing rows, as a path rewrite does;
   - inserts 2 rows;
   - with `PROMO_ALLOC`, also grows an untouched table so that it
     allocates pages.
4. T reopens, rebuilds the hold from the sidecar and resolves COMMIT. S
   resolves COMMIT too.

| W | P | Allocates | T integrity | W members T = S | Promotion write on T |
|---|---|---|---|---|---|
| {main, m1} | main | no | ok | m1 equal | **60/60 updated rows lost**; the 2 inserts survived |
| {main, m1} | main | yes | **BAD** | m1 equal | — |
| {main, m1} | m2 | no / yes | ok | equal | intact, byte-exact |
| {m1, m2} | main | no / yes | ok | equal | intact, byte-exact |

### Facts established

- **[D]** A promotion write to a W member before resolution is either
  silently lost, wherever the prepare's images cover the same pages, or
  corrupts the member when both sides allocate pages. A promotion write to
  a member outside W leaves the images valid.
- **[D]** Resolution does not detect the changed base. The corruption was
  silent until `integrity_check`.

  **Requirement:** whichever A1 variant is chosen, the sidecar must record
  a base identity per W member and resolution must refuse a mismatch (C6
  in stage 3). Candidates:
  - page count plus the cumulative/WAL position;
  - a hash of page 1 and the pages being replaced.

  It fails closed and is cheap [R].

## 3. A1′, A1-minimal, A1-full

### What promotion writes in main, and why each item must change [S]

| Item | Where | Why it is node-specific |
|---|---|---|
| `_zova_bound_stores.path` | `commitPromotion` (replication_standby.zig ~:372) | A standby's paths are `<main>-standby/members/<slot>-<inc>.zova`, not the source's. A copy rewrites them too (zova.zig:3384) |
| pending-bind key | ~:382 | It holds the source node's candidate path. `readMembers` attaches that path if it exists (cwal_set.zig ~188) |
| `commit_protocol` `cwal-2-repl` → `cwal-2` | `promotedHistory` (~:717) | `replicationLayout` (cwal_set.zig:1681) treats `cwal-2-repl` with unprotected members as an **interrupted enable**. A standby's files are never protected, so a promoted node that kept the value would be "repaired" by an open, which writes main |
| `history_id` | ~:721 | Maintainer decision: a promoted set ends the history it followed |

No other private table in main holds node-local data. In particular,
`_zova_extensions` stores no path (extension.zig:14) [S]. The rest of
promotion writes no member page: the marker counter lives in the shm page,
and the rename and file removals are directory operations.

### The three variants

| | A1′ (main ∉ W) | A1-minimal | A1-full |
|---|---|---|---|
| Idea | refuse `prepare` with main ∈ W on replication-enabled sets | move exactly the four node-specific items out of main into a node-local metadata store that no user transaction writes and that is never replicated | classify every Zova metadata item as replicated or node-local, and move all node-local ones |
| Promotion writes replicated pages | no | no | no |
| User restriction | tables that join replicated prepares must live in bound stores | none | none |
| Promotion with main ∈ W | refused by construction | correct: the node store ∉ W [D via `promosim` P ∉ W] | same as A1-minimal |
| Changes | one check in `prepare` | new node-local store; routing reads paths from it; layout reads the role from it; enable, disable, re-mint, bind, unbind, copy and promotion write it | A1-minimal plus a general classification. The inventory above found nothing more to move today |
| Format 16 | none | schema addition (unreleased format: allowed with validation, fixtures, docs) | same plus whatever the classification moves |
| Ordinary transactions | unchanged | unchanged: the node store is never in a user W or R [R] | unchanged |

### The minimum architectural change (A1-minimal)

> Promotion must commit only to storage that no replicated prepared
> transaction can hold. With main allowed in W, the smallest change that
> achieves this is a **node-local metadata member**. It holds the four
> promotion-modified items and is committed atomically with main by CWAL's
> existing cross-member protocol. [R, page mechanics D]

**Shape [R]:**
- **The node member:** a CWAL member at a path derived from main (for
  example `<main>-node`), so routing needs no lookup to find it.
  - It is attached by every open and excluded from cuts and export; a
    standby creates its own.
  - It holds: member paths per (slot, incarnation), the pending-bind
    candidate, the replication role (disabled, enabling, enabled,
    standby, promoted/ended) and the local history state.
- **Main keeps the replicated facts:**
  - a protocol value written only at creation or migration, never by
    enable, disable or promotion. It refuses older Zova builds; P3
    header bytes still refuse stock SQLite on a protected source;
  - the logical bound-store rows (role, name, slot, store_id,
    bound_set_id, epoch);
  - `history_id`, written only at enable, re-mint and disable, so F10's
    check "main changed outside this history" still compares main with
    `-repl`.
- **Commit-protocol reuse:**
  - bind and unbind become {main, node, slot} commits;
  - enable and disable become {main, node} commits;
  - promotion becomes a {node} commit, plus the existing marker counter
    raise and rename.

  Crash atomicity comes from the existing markers. No new
  local-file-versus-main protocol is needed, which was stage 3's main
  objection to A1.
- **Touch points [S]:**
  - `readMembers` (cwal_set.zig:148) and the WAL-listed read
    (cwal_set.zig ~279);
  - `bound_stores.zig` row reads and writes (:175, :195, :386, :400);
  - `replicationLayout` and the enable, rollback and disable commits
    (cwal_set.zig:1681, ~1776, ~2054);
  - `commitPromotion`;
  - the copy path rewrite (zova.zig:3384);
  - format-16 creation and migration (migration.zig:149, :574);
  - schema validation.

  The standby applier already routes through a node-local map
  (`members/map`, F12), so its side changes little.
- **What it preserves:**
  - foreign-opener protection (fixed protocol row plus P3);
  - crash safety (markers);
  - routing correctness (one source of paths per node);
  - ordinary transaction performance: the node member is not in user
    footprints. The extra open of one more file is not measured [H].
- **Costs and open decisions:**
  - **Slot:** the node member needs a slot. Either it takes one of the 30
    (D14) or CWAL reserves a non-replicated internal slot.
  - **Enable on a promoted node writes main's `history_id`,** so it waits
    for holds on main like any main writer. That is a liveness cost
    exactly after a failover. The alternative is to move `history_id` to
    the node member too, with main keeping a creation-time set identity
    for F10; that is a step toward A1-full.
  - **Approved decisions reopened:**
    - F12: promotion no longer rewrites stored paths in main;
    - F10: only the protocol part changes, while `history_id` stays in
      main;
    - F9: the refusal identity, which stays in main.

**Recommendation [R]:**
- A1-minimal is the production target.
- A1′ stays the experimental simplification and the fallback if the
  node member is not approved.
- A1-full is not needed for prepared transactions. Its extra scope (a
  general classification) has nothing to move today and can be decided
  separately.

## 4. Remaining design items

- **Prepare-only envelopes [S/R].**
  - A prepare publishes no frames, so it does not bump `commit_seq`
    (`notifyCommit` runs only from the WAL hook, cwal.zig ~3174), and the
    producer does not wake.
  - The prepare must wake the producer explicitly, and a cut must emit the
    prepared record even when no member changed.
  - The envelope format (v1, "no optional fields", unreleased) needs a
    record kind outside the per-slot entries. That means redefining v1,
    which was decided like format 16.
- **Resolution ordering [S/R].**
  - Hold installation and window close are one page update
    (`preparePhaseTwo`: `d.win &= ~w` and `holds[i].state = 2` under one
    `pageCommit`). A cut therefore sees either the open window (saved
    headers, hold state 1: nothing to emit) or the installed hold (state
    2: emit the record), never a mix.
  - Holds refuse other writes to W until resolution, so the resolution
    commit's delta for W in envelope k_r > k_p is exactly the images plus
    the outcome row.
- **Durable outcome replication [D].**
  - Outcome rows are member pages and replicate as ordinary deltas, for
    commit and abort (`replprep`).
  - A promoted node's `lookupOutcome` therefore answers from replicated
    data.
  - An explicit *resolved record* is still needed [R]. `forgetOutcome`
    deletes the row, and a later standby must not take a forgotten,
    resolved xid for an unresolved record. The applier sees pages, not
    rows.
- **Hold release without waiting for cuts [R].**
  - Releasing locally once the outcome is durable is safe. After a
    failover, either the resolution reached the standby (outcome row plus
    resolved record: a retry is idempotent, which round 2 demonstrated
    locally) or the promoted node rebuilds the hold and the coordinator
    retries (stage 3, C5).
  - No cut wait is needed. Only the coordinator keeps the decision until
    the resolution's commit token is received.
- **Bootstrap consistency [S/R].**
  - Export at cut k must re-emit every record unresolved at k from the
    source's sidecars.
  - The atomic hold/window update above makes "unresolved at k"
    well-defined from the cut's page snapshot.
- **Repeated promotion [R].**
  - With A1-minimal, each promotion commits only to its node member.
  - The new history's first cut re-emits unresolved records from local
    sidecars.
  - The sidecar must record member identity (slot plus incarnation or
    store id). This R2 topology finding is required here too, so a
    replaced member never receives old images.
- **Urgent cuts [H, not measured].**
  - The prepare token needs a cut, then transport, then the standby's
    fsync. With the provisional 50 ms minimum cut interval, prepare
    latency is at least about 50 ms.
  - Proposal: the prepare wake bypasses the minimum interval once per
    hold, bounded by a rate.
  - Not measured (X6).

## 5. What survived

1. **X1 resolved [D]:**
   - no replication copy path archives unpublished prepare frames;
   - a cut that would (mutation) fails closed;
   - one liveness defect, an open-time `seen` raise, was found, fixed in
     the experiment and verified.
2. **Main ∈ W is unsafe with today's promotion [D]:** silent loss or
   corruption. It is safe when promotion writes only outside W [D]. A
   resolution-time base check is required in any variant.
3. **A1-minimal (node-local metadata member) is the minimum change** that
   allows main in replicated prepares [R]. A1′ remains the fallback.
4. **Not run:**
   - a standby apply plus promotion end-to-end with the real applier (the
     simulation copies files);
   - the format change;
   - urgent-cut latency;
   - kills during replication-enabled prepares;
   - power loss.
