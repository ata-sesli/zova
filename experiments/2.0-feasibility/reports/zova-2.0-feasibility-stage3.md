# Zova 2.0 feasibility, stage 3: replicated prepared transactions and promotion

Date: 2026-12-09. Read-only research; no code or experiments. Baseline
b318906. It builds on stage 2
(`zova-2.0-feasibility-stage2.md`).

Labels used below:
- **[S]** a fact established from source or notes, with the location;
- **[E2]** demonstrated in stage 2;
- **[R]** reasoning;
- **[H]** a hypothesis not yet tested.

## 1. Facts the design rests on

### Promotion writes main's pages [S]

`Applier.commitPromotion` (src/replication_standby.zig ~:340) runs one
declared commit on main (`beginDeclared(0, 1)`), which:
- rewrites `_zova_bound_stores.path` for every slot to
  `<main>-stores/members/<slot>-<incarnation>.zova`;
- deletes the pending-bind key;
- in `promotedHistory`, sets `commit_protocol` from `cwal-2-repl` to
  `cwal-2` and deletes the `history_id` meta key. Per the 2026-12-09
  decision, a promoted set ends the history it followed and mints none.

The rest of promotion writes no member page:
- `raiseMarkerCounter` moves the page counter past every member marker;
- the `-standby` directory is renamed to `-stores`, with a directory sync;
- the sidecar files are removed.

Promotion runs under `holdAlone`.

### The steady-state source does not write main's pages for replication [S]

History, segments, the state file and leases live in `<main>-repl/`
(notes/replication-cuts-360.md; docs/replication-format.md).
`history_id` in main changes only at enable, re-mint and disable (F10). So
during normal operation, only user writes, binds and replication
transitions touch main.

### Prepared frames never reach a published header [E2/R]

A prepare's frames sit behind open windows and are rolled back
(`rollBackMember`) before the windows close. A cut reads published
headers under `takeCut(full)`, so it cannot include them.

Checkpoint copies need R[m] EX. The preparer holds that until the hold is
installed, and afterwards the frames are gone. Whether **every** `Source.copy`
caller (the checkpoint gate, the last-close copy, `finishUnbind`) reads a
published header rather than the live wal-index header was **not verified**
[H]. If one used the live header during a prepare, it would archive frames
that are later truncated and then overwritten: a corrupt history.

### Envelope format [S]

docs/replication-format.md:
- version 1 only, with "no optional fields and no flags a reader may
  ignore";
- an envelope holds 1-31 per-slot entries of kind 1 (delta) or 2
  (bootstrap).

A prepared record is not a per-slot page delta, so carrying it needs a
format change. The format is unreleased, so this is like format 16: the
version-1 definition can still change, but by its own rule any change
needs the version bump or an explicit decision to redefine version 1.

### Holds and a promoted node [E2/R]

On the source, holds keep W unchanged from the prepare until its
resolution. A standby applies only what the source committed. So the W
members of a standby at any applied cut after the prepare record equal the
prepare's base, until the resolution commit arrives. The page images
captured on the source therefore apply unchanged on a promoted standby —
**unless promotion itself writes a page of W**. That happens exactly when
main ∈ W.

## 2. The three alternatives

### A1. Separate node-local metadata from replicated application state

Move everything promotion (and any node-local operation) writes out of
main's replicated pages into node-local storage: member paths, the
replication role, the history identity, promotion and coordination state.
The replicated state keeps only stable member identities (slot,
incarnation). Opens resolve (slot, incarnation) → path through a local
map, which the standby already has (`members/map`, F12).

- **Correctness**: the strongest. Promotion writes no replicated page, so
  prepared images of main stay valid and no rule restricts main. It also
  removes a class of node-specific bytes from replicated pages (paths
  differ per node today). [R]
- **Complexity**: high. It changes bound-store routing in every open path:
  `readMembers`, bind/unbind, copy/backup, salvage, CLI inspect/doctor,
  C ABI read-only opens. It reopens approved decisions F9 (refusal identity
  in main), F10 (history_id in main, changed only in a commit) and F12
  (promotion rewrites stored paths in one commit). Crash atomicity between
  a local file and a main commit needs a new protocol for enable, disable
  and re-mint.
- **Storage**: a small local file per node. Format 16 schema change:
  allowed (unreleased), but it needs schema validation, fixtures, migration
  coverage and documentation.
- **Performance**: negligible (one local read at open).
- **Architecture impact**: the largest of the three; touches the core.

**Narrow variant A1′ — "main is not a write member of a replicated
prepare".** Keep the metadata where it is and refuse `prepare` when main ∈ W
on a replication-enabled set (also on a standby-to-be, which is every
replication-enabled set).

- Promotion then writes no page any held W touches. Prepared images of
  bound stores stay valid on any promoted node. [R]
- Read holds on main would still block promotion's write. Promotion should
  be exempt from read holds on main: it changes only Zova metadata rows
  (`_zova_bound_stores`, `_zova_meta`), which a user transaction's reads
  can depend on only by reading those tables. [R; a narrower rule is to
  refuse prepares that read those tables, H]
- Cost to users: tables that join prepared transactions must live in bound
  stores, not in main.
- Complexity: low. No format change for paths or roles.

### A2. Deferred promotion metadata

Promotion leaves main's pages as they are while any unresolved prepare has
main in W ∪ R. It records the pending changes durably in local state
(`<main>-stores/promotion-pending`: new paths, protocol change, history
deletion). When the last such prepare resolves, a "finish promotion"
commit applies them (idempotent SQL), then the local file is removed.

- **Correctness**: holds only if every open path, routing decision and
  recovery honors the overrides [R].
  - The F9/E1 inventory of open paths that bypass `requireCurrent` is the
    same risk list: CLI, read-only, copy, salvage, extension paths.
  - Foreign and old builds ignore the file. They are already refused while
    main still says `cwal-2-repl`, but then a promoted node looks
    "replication-enabled" to every check that reads the protocol row, while
    it is actually a primary with replication off. Each of those checks
    needs a third state.
- **Liveness**: enable replication, bind/unbind, re-mint and disable all
  write main, so all are refused until the deferral ends. A coordinator
  outage therefore leaves the promoted node unreplicated for an unbounded
  time, and a second failure in that window loses everything not yet
  copied elsewhere.
- **Complexity**: medium-high (a hybrid state in every open path and in
  recovery). Storage: small. Performance: an override read at open.
- **Architecture impact**: large in the open and routing layer, plus a new
  promotion state machine.

### A3. Physical rebasing

Transform the staged images to include promotion's changes.

**Page-level merge** of the prepare images P and promotion's write set Q,
both against base B:
- disjoint pages can be unioned;
- shared pages — always page 1 when either side allocates or frees, the
  freelist trunk pages, ptrmap pages under auto-vacuum, and the meta
  tables' b-tree pages when the transaction also wrote them — cannot be
  merged byte-wise;
- both sides can allocate the same new page number. [R from SQLite's page
  allocator; not tested]

**Logical rebase** — apply P, then replay promotion's SQL — needs b-tree
reads (`UPDATE ... WHERE slot = ?`) after the page module has written pages
in the same transaction. The apply module forbids that (src/zova_sqlite.c
header, S4 item 7) [S]. So it takes two commits. The state between them
(B+P with stale paths) is routable only through deferred metadata (A2), and
undoing Q first needs Q's pre-images. A3 is therefore **A2 plus pre-image
retention plus page-format reasoning**: strictly more complex, with no
correctness gain.

- **Verdict: rejected.**

### Comparison

| | Correctness | Complexity | Storage | Performance | Architecture impact |
|---|---|---|---|---|---|
| A1 full | strongest | high | small + schema change | ≈0 | large (routing, F9/F10/F12) |
| A1′ main ∉ W | sufficient for bound-store data [R] | low | none | ≈0 | small; user-visible restriction |
| A2 deferred | depends on every open path honoring overrides | medium-high | small | ≈0 | large (open layer, promotion state machine) |
| A3 rebasing | unsafe page-level; logical form reduces to A2 | highest | pre-images | apply cost | large |

## 3. Preferred design (if replicated prepares are pursued)

**A1′ now, with A1 as the later route if main must take part.** Components:

1. **Transport: an envelope extension, not a member.**
   - A cut that finds a new state-2 hold emits a *prepared record*: xid,
     marker number, W, R, and per W member its slot, incarnation, base
     cumulative count `c`, `ntrunc` and page images — the stage 2 sidecar
     body.
   - Emit it in the first cut after the hold is installed. W is unchanged
     since the prepare, so the images apply to W at that cut.
   - Resolution emits a *resolved record* (xid, outcome). A commit's pages
     travel as an ordinary delta in the same or a later envelope.
   - This needs a replication-format change (new record kinds outside the
     per-slot entries) and a "replicated at k" field per hold, so a record
     is emitted exactly once per history. The resolver sets the hold to
     "resolved, pending replication". The producer emits the resolved
     record and then clears the hold.
2. **No member slot and no global bottleneck.**
   - The records ride on cuts that the producer already serializes. Each
     prepare still locks only its own W.
   - Storing records as rows in a dedicated replicated member would use one
     of the 30 slots (D14) and serialize every prepare on that member's R
     lock: rejected.
   - Cost: a prepare record repeats the images, so the history holds a
     prepared transaction's pages twice (record + resolution delta).
3. **The standby** stores records in its envelope store (received). At
   apply k, it keeps the set of records unresolved at applied k in its
   sidecar. The replica is read-only, so it needs no CWAL holds.
4. **Hold reconstruction at promotion.**
   - Before step 5 (the `-standby` → `-stores` rename), write a stage 2
     sidecar per unresolved record, durably and idempotently, keyed by
     slot + incarnation.
   - Raise the marker counter past every record's number. Stage 2's N3
     control shows why: without it the counter falls below the prepared
     number.
   - The first open after promotion is alone (`holdAlone`, then close), so
     `recoverAlone` rebuilds the holds from the sidecars.
   - Resolution then works exactly as in stage 2: if the W marker equals
     the number, the transaction is applied; otherwise apply the images.
5. **Decision retry.**
   - The coordinator resends COMMIT or ABORT to the current primary of the
     lineage. `resolvePrepared` is idempotent [E2].
   - On a promoted node there are two cases:
     - the old primary's resolution commit was replicated: the marker
       equals the number, so the node only releases the hold;
     - it was not: the node applies the images.
   - Both are correct because W equals the prepare's base on the promoted
     node [R, depends on A1′].
   - An ABORT after an applied COMMIT must be refused (the missing abort
     guard from stage 2).
6. **Bootstrap export** must include every prepared record unresolved at
   the export cut, even if the history already reclaimed the envelope that
   first carried it. The source keeps its sidecars, so the export re-emits
   from them. Without that, a standby bootstrapped while a vote is
   outstanding cannot honor COMMIT after failover.
7. **History reminting, member replacement and repeated promotion.**
   - Promotion ends the history. `enableReplication` on the promoted node
     mints a new one, whose first cut must re-emit every unresolved record
     from the local sidecars (same rule as export).
   - Records are keyed by xid, number and (slot, incarnation). Resolution
     checks the incarnation, so a replaced member (new incarnation) never
     receives an old member's images.
   - Repeated promotion repeats steps 4-7 on each lineage.
8. **Operations refused while a hold exists:**
   - writes to W ∪ R, except a resolver on W, checkpoints and wal-index
     rebuilds;
   - bind/unbind/replace of a held member; VACUUM of a held member;
   - `prepare` with main ∈ W (A1′);
   - disable replication while any record is unresolved (the standbys
     would lose the votes);
   - copy/backup/salvage/repair unless they carry the sidecars;
   - migration;
   - promotion when a record names a slot the standby does not have (fail
     closed, `ReplicationNeedsBootstrap`).

   Allowed: reads, commits to other members, cuts, export (with records),
   and checkpoints.
9. **Coordinator durability conditions** before treating a participant as
   prepared:
   - **C1** `prepare` returned success: the sidecar and its directory are
     fsynced and the hold is installed [E2, process death only].
   - **C2** For failover durability, the participant reports a *prepare
     token* (history_id, k) with the prepared record in envelope k and
     `durable_k ≥ k`. Every standby that failover may promote must report
     **received ≥ k** (F14 received acknowledgement).
   - **C3** The failover controller promotes only a standby whose received
     position covers the prepare tokens of every outstanding yes-vote.
     Otherwise a vote can be lost after a COMMIT decision, which breaks
     atomicity. Zova cannot detect that case (the promoted node simply has
     no hold), so it is the coordinator's invariant.
   - **C4** The demoted primary is fenced outside Zova. The coordinator
     accepts resolution acknowledgements only from the current lineage.
   - **C5** The coordinator logs its decision durably before sending it. It
     retries until the current primary acknowledges, and forgets the
     decision only after the resolution's commit token is received by
     every promotable standby. Otherwise a failover between the local
     resolution and its replication brings back a hold that needs the
     decision again.
   - **C6** `BaseChanged` (or any detected base mismatch) at resolution
     means an invariant was broken: a foreign write, an unverified copy
     path, or main in W. Treat it as corruption to investigate, not as a
     transaction outcome.
10. **Latency.** C2 makes a replicated prepare wait for a cut plus
    transport plus the standby's fsync. With the default 50 ms minimum
    cut interval (F6, provisional), prepare latency is at least about
    50 ms unless prepares can request an immediate cut. Stage 2's local
    prepare is 18-34 ms on btrfs.

## 4. Unresolved blockers and the smallest experiments (not run)

| # | Blocker | Smallest experiment |
|---|---|---|
| X1 | Does any `Source.copy` path archive frames behind open windows (checkpoint gate, last close, `finishUnbind`) [H]? | Stage 2 kill matrix on a replication-enabled source, followed by E3-style offline replay that must match every cut; plus a checkpoint from a second handle paused inside `preparePhaseTwo`. |
| X2 | Images valid on a promoted node with main ∉ W [R]. | Source: prepare on {m1, m2}, emit the record (hand-built); standby: apply up to k, promote, rebuild the hold, resolve COMMIT; byte-compare with the source's own resolution (stage 2 oracle). |
| X3 | Promotion exempt from read holds on main. | Static check that promotion's statements touch only `_zova_bound_stores` and `_zova_meta`; a prepare that read main, then promotion: the serialization check passes. |
| X4 | Record ordering: the first cut after a hold sees W at base. | Replay test: commits on other members interleaved with prepare and resolution; the standby's W at every k equals the source's. |
| X5 | Export and re-mint re-emit unresolved records. | Export with one outstanding prepare; bootstrap a standby; promote; resolve. |
| X6 | Prepare-to-received latency against the cut interval. | Measure with the existing producer at 50 ms and at an "urgent cut" setting. |

## 5. Did the assumption survive?

**Conditionally.** Failover-durable prepares are feasible with the existing
architecture if:
- main is not a write member (A1′);
- the replication format gains prepared and resolved records;
- promotion rebuilds holds from them and raises the marker counter;
- export and re-mint re-emit unresolved records;
- the coordinator meets C1-C5.

If main must take part, only A1 (moving node-local metadata out of main's
replicated pages) gives a correct design. A2 is workable but fragile
(overrides in every open path, plus a liveness hazard), and A3 is rejected.
No experiment has been run for this stage; X1 is the gating unknown.
