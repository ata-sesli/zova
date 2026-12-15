# Zova 2.0: settling the focused questions before the roadmap

Date: 2026-12-10. Branch `exp/2.0-feasibility` (baseline b318906). Nothing
is committed, pushed or integrated. No version, ABI, binding or vendored
SQLite change.

**Status:** D-1 to D-5 were approved on 2026-12-10, with corrections.
Section 7 records the corrections and the specifications they require.
Where section 7 differs from sections 1-6, section 7 wins.

Labels:
- **[D]** demonstrated by an experiment;
- **[S]** established from source, with the location;
- **[R]** reasoning;
- **[H]** an untested hypothesis.

Experiment code: `src/exp_prepare_driver.zig` command `cycle`, and the
prepare-time check in `src/cwal/cwal.zig` `prepare` (uncommitted).
Logs: `experiments/2.0-feasibility/round3/logs/` (`cycle.log`,
`attach-limit-bench.log`).

Approved inputs (maintainer, 2026-12-10): T1 (with
`SQLITE_ENABLE_PREUPDATE_HOOK`), T2, T3, I1-I3, P1, P2, P4, P5, P3 as
modified (128-bit coordinator ids, no reuse), X1, X2 (with a durable base
identity), A1-minimal, R1, R2.

## 1. Prepared-transaction isolation: the B→A→C→B schedule

### Result [D]

The round-2 implementation **permits the cycle**. With the round-2 rule
restored by the mutation `prep-read-held-ok`:

```
B read X=0; B prepare: void
A resolve commit: committed recorded=true
C read X=1 Y=0
B resolve commit: committed recorded=true
cycle B->A->C->B: ALLOWED
```

X is `m1.t[1].n` and Y is `m2.t[1].n`, on separate members, both 0 at
the start.

### Cause [S]

- A declared transaction's read members take `R[m]` shared
  (`reserve`). A prepared hold is checked only when someone requests
  `R[m]` exclusive (`heldR` → `heldByPrepare`). So B can read X while A
  write-holds it, and B sees X's pre-image.
- B's prepare installs a read hold on X. A's resolver then commits X
  through the resolver exemption in `heldByPrepare`, which lets a resolver
  write its own write members over other prepares' read holds.
- B's read places B before A. A's commit becomes visible first, and a
  plain reader C observes A without B. That is the read-only anomaly:
  each transaction is individually consistent, but there is no serial
  order.

### Corrected reservation semantics [D]

**Rule:** a prepare is refused with `Busy`, and its transaction rolled
back, when any member in its declared read set is write-held by another
prepared transaction (hold state 1 or 2).

It is implemented as one check at the start of `prepare`, before the
hidden commit.

**Why it is race-free [R]:**
- The preparing transaction holds `R[m]` shared on each read member, so
  no new write hold can appear on those members while it runs.
- A hold that disappears meanwhile only makes the check conservative.

**Consequences [R]:**
- A read hold and another prepare's write hold never overlap on a member:
  - a later prepare cannot read a write-held member (the new rule);
  - an earlier read hold already blocks a later write hold (the existing
    `R` exclusive refusal).

  So the resolver exemption over *other* prepares' read holds can no
  longer be reached. Production should keep only the exemption for the
  resolver's own hold, and treat an overlap as an invariant violation.
- Every prepared transaction's reads stay current until it resolves, so
  the serialization order equals the resolution order.
- Readers see a cut, which is consistent with commit order.
- A plain declared writer that reads a held member keeps `R[m]` shared
  until it commits, so the resolver's `R[m]` exclusive waits for it and
  it serializes first.
- Optimistic (OCC) statements validate member versions at commit, and a
  resolution bumps them.

  The plain-writer and OCC cases are [R/S] and were not run.
- B's coordinator receives a failed prepare, which is a NO vote, at once.
  There is no new waiting and no coupling between coordinators.

**Concurrency kept [D]:**
- prepares that share only read members;
- plain reads of held members (pre-image);
- unrelated members.

### Runs [D]

| Run | Result |
|---|---|
| `cycle` with the check | B's prepare `Busy`; B's retry reads X=1 and commits; shared-read prepares 73/74 both commit; a write to a read-held member is refused; the reader sees the committed state, not the held one; integrity ok. **0 failures** |
| `cycle` with `prep-read-held-ok` (control) | cycle **ALLOWED**, 1 failure |
| `outcomes` (updated: 31 over a read of write-held member 0 is now refused, and its retry after 30's commit succeeds) | 0 failures |
| `scenario` (stage 2) | 0 failures |
| `oracle basic / big / savepoint` | 3/3 byte-identical |

Not run:
- process kills during the check (it sits before any durable step, so
  there is nothing new to recover);
- many concurrent prepares;
- OCC writers in the schedule.

These belong in the implementation's acceptance tests.

## 2. A1-minimal, question 1: a 32nd CWAL member

### Findings

The source audit covered `cwal.zig`, the replication modules, the
database layer and the C ABI.

| Area | Finding | Label |
|---|---|---|
| Masks, `slotBit`, `slotRun`, full masks, lock bytes (`R[31]` = byte 32, below the writer bytes at 64) | fit 32 members unchanged | [S] |
| `prep_flag = 1<<31` | packed into `Entry.op`, not into a mask; no conflict | [S] |
| Marker `mask` column | bound as int64; bit 31 is stored positive; no format change | [S] |
| Snap page `Data` | grows by 88 bytes (still fits); the offset asserts change; `snap_layout` must be bumped, and a different-layout opener is refused or reset (cwal.zig ~3720, ~3985) | [S] |
| `cwal_set.zig:63` `max_set_members = 31` | buffers would go out of bounds at 32 | [S] |
| **Attach limit** | `SQLITE_MAX_ATTACHED=30` (build.zig:23, decision 8 in `cwal-integration-260.md`). Slot 31 would be a 31st ATTACH. Above 30, SQLite's `yDbMask` becomes a byte array (sqlite3.c:20825) | [S] |
| Replication code | loops `0..max_members` while indexing arrays of 31 (`replCloseRule`, `replWalHook`, `replStart`, `replCheckOpen`, `replCutOpen`, `replExport`, `replStatus`, `replToken`); the standby would remove or detach its own slot 31 (`replication_standby.zig` ~553, ~630) | [S] |
| Markers across replication | a commit spanning the node member and a replicated member writes bit 31 into replicated markers. After promotion, recovery (cwal.zig ~4108-4117) would see the local node marker as older and take the commit as **torn** (rollback or refusal) | [S] mechanism, [R] effect |
| C ABI (`ZOVA_CHECKPOINT_MAX_MEMBERS`, `ZOVA_RECLAIM_MAX_MEMBERS` = 31) | filled from bound-store rows, so an internal member stays hidden and the ABI is unchanged | [S] |

### Cost of raising the attach limit [D]

Microbenchmark: in-memory database, 100,000 rows, 2,000,000 point
operations, 6 alternating rounds, gcc -O2, the vendored 3.53.4, same flags
except `SQLITE_MAX_ATTACHED`.

| Attached | Statement | 30 | 31 | Change |
|---|---|---|---|---|
| 0 | `select … where k=?` | 683-703 ns | 702-712 ns | +2-3% |
| 0 | `update … where k=?` (in one txn) | 689-697 ns | 734-751 ns | **+6.5%** |
| 30 | select | 797-815 ns | 796-806 ns | ≈ 0 |
| 30 | update | 686-706 ns | 734-751 ns | **+6.5%** |

The update cost is steady at about +45 ns/statement in every round. It
would apply to every Zova user, not only to sets that need the member.
One machine and one binary each, so code layout may contribute.

### Ways to get the slot

| Option | Cost |
|---|---|
| (i) `SQLITE_MAX_ATTACHED=31` | about +6% per write statement for every user (above), all builds regenerated, decision 8 reopened, requalification |
| (ii) attach the node member only on replication-enabled sets and standbys | those sets bind at most **29** stores (one fewer than D14) |
| (iii) a set member that user connections do not attach | a new CWAL concept: recovery, death checks, fence recovery and checkpoints for a member absent from the connection; the largest CWAL change |

In every option, CWAL also needs:
- the snap-layout bump;
- a replicated-slot mask in every replication path;
- standby exclusions;
- a promotion rule for markers (section 3.3).

**Answer to question 1:** 32 members are feasible, but not free, and the
slot is not available without one of these three costs. Section 3 shows
that A1-minimal does not need a CWAL member at all.

## 3. A1-minimal, questions 2-4

### 3.1 Key observation [R]

A CWAL member buys atomic commits with main. None of the node-local items
needs that, if each is keyed or tagged so that its order relative to main
does not matter:

| Item (written in main today) | Node-local form | Why no atomic commit with main is needed |
|---|---|---|
| member paths (promotion rewrites `_zova_bound_stores.path`, replication_standby.zig ~:370) | a promoted node routes each slot through the **promoted cut's incarnation**, recorded in node state, to `<stores>/members/<slot>-<inc>.zova` (the paths promotion writes today). It does so only when main's row names the same store identity. A source routes by main's path, as today | an entry applies only to the store identity it names. A later bind or unbind in main changes the identity, so stale entries are ignored |
| pending-bind candidate (promotion deletes it, ~:382) | the value carries the **node id** of the node that wrote it. A node honors only its own (an untagged value only where no node state exists) | a replicated candidate from the source is never attached on another node |
| replication role (`commit_protocol` `cwal-2-repl` ↔ `cwal-2`, `promotedHistory` ~:717) | node state: `disabled`, `enabling`, `enabled`, `disabling`, `standby`, `promoting`, `promoted` | the role is node-local by definition. Transitions are ordered durable steps with an in-progress value, the pattern #359 already uses for enable and disable |
| `history_id` (enable, re-mint, disable, promotion) | main keeps it; node state holds `current` and `base`; main **adopts lazily** (3.4) | the identity rule accepts the pre-adoption value |

**Proposal (A1-minimal, node-state form):**
- node-local metadata lives in a small node state file beside main
  (`<main>-node`), written as a new file, fsynced, then renamed, as
  sidecars and `-repl` state are today;
- no CWAL member, no slot, no attach change;
- no transaction ever spans node state and a member.

This still implements the approved decision: promotion and replication
transitions modify no replicated application page. It changes the
mechanism from "member" to "file", which needs your confirmation (D-1 in
section 6).

### 3.2 What promotion and re-enable then write [R]

| Operation | Writes | Main or any member written? |
|---|---|---|
| promotion | it materializes held records as sidecars, then writes node state `promoted` with: the ended history, the last applied position, the promoted cut's incarnations, and the marker floor. The shm marker-counter raise stays as today | **no** |
| enable, re-enable, re-mint | node state `enabling` + `current` / `base`; protection (TRUNCATE checkpoint, header bytes, which is VFS-transparent and runs on held members [D round 2]); `-repl` state; node state `enabled` | **no** (main adopts later) |
| disable | node state `disabling`; unprotect; remove `-repl`; node state `disabled` | **no** |
| bind and unbind | main as today (the pending-bind value gains the node id) | main, as today. These are refused while a prepare holds main, which is today's behavior and not a failover path |

So promotion, re-enable and re-mint never wait for a hold on main.
Unavailable coordinators no longer block replication after a failover.

### 3.3 Question 2: markers, cuts and standby recovery

- **With the node-state form:** no commit includes the node state, so
  markers never name it. Cuts, envelopes, standby apply and standby
  recovery are unchanged [R].
  - The only remaining marker rule is today's: promotion raises the shm
    marker counter past every replicated marker number
    (`raiseMarkerCounter`, replication_standby.zig ~736) [S].
  - Ordering rules replace atomicity: sidecars are durable before
    `promoted`, and `-repl` state is durable before `enabled`.
- **If a CWAL member were chosen instead (option ii or iii):**
  - commits {main, node, slot} put bit 31 into replicated markers;
  - standby recovery ignores markers (`conn.replica`, cwal.zig ~4076)
    [S];
  - a promoted node reads them, so promotion must write the node member's
    marker row with the raised counter value C. Since C is larger than
    every replicated marker number, `markers[node].txn < n` never holds
    for a source marker, and local commits after promotion get numbers
    above C, so genuine torn commits are still detected [R];
  - every replication loop needs the replicated-slot mask, and the
    standby must not remove, detach or skip its own slot 31 (section 2).

### 3.4 Question 3: `history_id` in main versus local history state

| | Where | Meaning | Written by |
|---|---|---|---|
| `history_id` | main `_zova_meta` (replicated content) | the history main's content was last **adopted** into. F10 detection: main from another set or history | adoption only |
| `current` | node state, and `-repl` | the history this node produces now, or the one it follows as a standby | enable, re-mint, promotion (ends it) |
| `base` | node state | main's `history_id` at the moment `current` was minted while main could not be written | mint; cleared by adoption |
| durable_k, segments, standbys, open records | `-repl` (node-local) | the producing history's state | producer |

**Identity rule at a writer's open (F10):**
- accept `main.history_id = current`;
- or accept `main.history_id = base` while adoption is pending;
- otherwise record a discontinuity, as today.

**Adoption:**
1. One main commit sets `history_id = current`.
2. Node state then clears `base`.
3. A crash between the two leaves `main = current` with `base` set, which
   is accepted and then cleared.
4. It is attempted whenever main is writable: at a writer's open, after a
   resolution releases a hold on main, and at producer ticks.
5. It never blocks a replication transition.

**What it costs [R]:**
- While adoption is pending, a main replaced by a copy that carries `base`
  is not detected by id. F10 already calls such detection best effort,
  and position checks (`reconcile`) still apply.
- Standbys bootstrapped meanwhile receive main with `base`. The standby
  does not compare main's id with envelopes: only promotion touches the
  key (replication_standby.zig ~721) [S].

**Alternatives considered:**
- drop `history_id` from main (detection then relies on positions only);
- keep the current design and wait for main (rejected: the indefinite
  wait the request rules out).

### 3.5 Question 4: protections, crash safety, routing, performance

| Property | Status |
|---|---|
| **Foreign openers** | P3 is unchanged: every member file of an enabled set is protected, now including after a promoted node's re-enable. `commit_protocol` stops being the replication flag. That is safe because every build that compiles CWAL compiles replication (`cwal_set.available`, cwal_set.zig:38) [S], and format 16 is unreleased, so no released format-16 build lacks replication [R]. Builds without CWAL refuse CWAL sets as today [H: confirm in the implementation] |
| **Crash-safe transitions** | each transition is a sequence of durable steps with an in-progress role value. Open completes or undoes it, like #359. `replicationLayout` reads the role from node state, plus protection and `-repl` |
| **Routing** | it fails closed: protection, `-repl` or `-standby` without node state means damage, so the open is refused. Node state without a matching store identity uses main's path |
| **Ordinary transactions** | no commit path changes. The open of a set with node state reads one small file |

**Approved decisions and definitions that change:**

| Item | Today | Change |
|---|---|---|
| F9 | enable commits `commit_protocol = 'cwal-2-repl'` in main | role in node state; P3 and bind refusal unchanged; `cwal-2-repl` retired (format 16 unreleased) |
| F10 | `history_id` minted "as part of the operation" in main | minted into node state and `-repl`; main adopts lazily; identity rule with `base` |
| F12 | "Promotion rewrites stored paths in one commit" | promotion records the promoted cut's incarnations in node state; main's paths are not rewritten |
| #365 maintainer decision (2026-12-09), `promotedHistory` | "main declares `cwal-2` and has no `history_id`" | node state `promoted` with the ended history; main untouched. Unchanged: promotion mints nothing, it returns the last applied position, and the caller re-enables |
| `replicationLayout` (cwal_set.zig:1681) | protocol + protection + state file | node role + protection + state file |
| pending-bind value (`cwal_set.pending_bind_key`) | candidate path | candidate path + node id |
| round-2 A1 row | "a node-local metadata **member**" | a node-local metadata **file** (D-1) |
| D14 (30 stores) | — | unchanged with the node-state form; options (ii) and (iii) would affect it |

## 4. X2: the durable base identity

**Definition [R]:** per write member, recorded at prepare from the saved
header snapshot. All of it is node-independent and carried in replication
records:
- the page count (wal-index `nPage` at base);
- from page 1: the freelist trunk and count, and the schema cookie;
- a 128-bit hash of the **base versions of the pages the images
  replace**.

**Resolution check:** recompute the same fields from the current versions
of the same pages before applying, and refuse a mismatch. The work is
proportional to the image size; there is no full database hash.

**What it detects [R]:**
- every intervening change to a page the images overwrite (X2's lost
  updates);
- every allocation or free (page count, freelist), which covers X2's
  corruption case, splits and merges, and pages freed and reused;
- every schema change.

**What it does not detect [R]:**
- an in-place change to a page outside the image set that allocates
  nothing. Applying the images leaves that page intact and the b-tree
  physically consistent. Such a write can come only from a hold
  violation, which `R` exclusive refusal prevents.

**Mismatch:** an invariant violation (C6). The participant reports it as
corruption, applies nothing, and keeps the hold for investigation. It is
never an abort. P3 protection bytes 18/19 are VFS-transparent, so the
identity uses the SQLite-visible page 1 [S protect.zig].

**Cost:** read and hash the base pages once at prepare (about the image
size) and again at resolution.

**Acceptance:**
- promosim with main in W must report the mismatch, both without and with
  allocation;
- a mutation that skips the check must reproduce the round-2 loss.

## 5. Replication records

### 5.1 Records [R]

Envelope format v1 is unreleased and redefined (R1). An envelope holds
per-slot page entries plus a record list. **An envelope may have no page
entries.**

**`prepared`:**
- the 128-bit xid and the original marker number n (section 7.5);
- `wmask` and `rmask`;
- per write member: slot, store identity (store_id + incarnation) and
  base identity;
- the images (the sidecar body).

**`resolved`:** the 128-bit xid, plus the outcome when the cut can read it
(informational: the outcome row in the pages is authoritative).

### 5.2 Source emission rule at cut k

The rule uses the cut's page snapshot S_k and the history's **open set**
O, persisted in `-repl` state together with `durable_k`.

- for each hold in state 2 in S_k whose xid is not in O: emit
  `prepared(x)` and add x to O;
- for each x in O with no hold in S_k: emit `resolved(x)` and remove x
  from O.

**Prepare-only envelopes:**
- the prepare wakes the producer: it bumps the commit sequence the
  producer waits on, because a prepare publishes no frame
  (`notifyCommit` runs only from the WAL hook) [S];
- a cut whose only change is O produces an envelope.

### 5.3 A committed resolution never takes effect before its pages [R]

1. Resolution order: (a) the resolution commit publishes, closing its
   window; (b) the sidecar is retired; (c) the hold is released.
2. A snapshot without the hold therefore contains the resolution's
   frames.
3. So `resolved(x)` is emitted in the same envelope as those frames or a
   later one.
4. The standby applies an envelope's pages and record changes as one
   apply step (required of #363's applier: one durable apply record per
   envelope).
5. The open window between (a) and (c) is safe: a snapshot can show
   frames plus the hold. The standby then keeps `prepared(x)` over pages
   that already contain the outcome row. After a failover the rebuilt hold
   finds the outcome row, and the retry returns the recorded outcome
   without applying (round 2, `outcomes` and the kill matrix [D]). The
   base check runs only when images are about to be applied.

### 5.4 Pending resolutions stay durable after local hold release [R]

- The hold is released once the outcome is durable (R2), without waiting
  for a cut.
- x stays in O in `-repl` state until a durable envelope carries
  `resolved(x)`. After a source crash, holds are rebuilt from sidecars,
  x has none, and the next cut emits `resolved(x)`.
- The sidecar is **retired** (xid-based name, section 7.5) rather than
  unlinked on replication-enabled sets. It is deleted once
  `resolved(x)` is durable and no export pins an earlier k (5.5).

### 5.5 Bootstrap consistency [R]

- Export at cut k carries the member files at k plus `prepared` records
  for O at k, with images read from live or retired sidecars, which the
  export pins until it finishes.
- The hold-install page update and the window close happen together
  (`preparePhaseTwo`, one `pageCommit` [S]). So "open at k" is exact, and
  a resolution racing the export cannot remove the images it needs.

### 5.6 Standby and promotion [R]

- The standby keeps records in a node-local record store. It validates
  each record's member identities against its slot map (unknown slot:
  `ReplicationNeedsBootstrap`, as stage 3 found).
- Promotion converts open records into sidecars at local slots, with the
  base identity included, before node state `promoted` becomes durable.
  The first writer open rebuilds holds. Promotion writes no member.
- **Repeated promotion:**
  - every promotion only writes node state and sidecars;
  - the next enable's first cut bootstraps every member and re-emits O
    from the sidecars (the export rule);
  - store identity in each record keeps a replaced store from receiving
    old images (P4).

### 5.7 Coordinator acknowledgement and reclamation

C1-C6 from stage 3 stand. With the decisions above:

| Condition | Requirement |
|---|---|
| **C2/C3 prepared vote** | the prepare token is (history_id, k of the envelope with `prepared(x)`). Every promotable standby must report received ≥ k before the coordinator counts the vote |
| **C5 forgetting the decision** | only after the current primary acknowledges the resolution **and** every promotable standby has received the token of the envelope with `resolved(x)`. Zova reports that k from `resolveOutcome`, as a commit token (#364 token rules) |
| **Reclamation** | `forgetOutcome(x)` only after C5. The delete replicates as an ordinary change. Ids are never reused (modified P3), so a later `unknown` is final and harmless. Zova's duplicate detection stays local and best effort: held xids, and the outcome row on the lowest write member |
| **Urgent cuts** | optional performance: a prepare may bypass the minimum cut interval once per hold, under a rate bound. Correctness never depends on it |

## 6. Decisions requested (approved 2026-12-10; corrections in section 7)

- **D-1.** A1-minimal is realized as a **node state file** with
  order-independent rules (section 3), not a 32nd CWAL member. If you
  prefer the member anyway: option (ii), with 29 stores on
  replication-enabled sets, is the smaller cost; option (i) costs about
  6% per write statement for every user.
- **D-2.** `history_id` stays in main with lazy adoption and the identity
  rule (3.4).
- **D-3.** The base identity definition and its scope (section 4).
- **D-4.** The prepare-time read-hold rule (section 1) replaces the
  cross-prepare resolver exemption.
- **D-5.** The record semantics of section 5: open set in `-repl` state,
  sidecar retirement, export pinning, and the C5 wording.

## 7. Approved decisions: corrections and specifications (2026-12-10)

### 7.1 D-1: the node state file

- **Approved:** node-local metadata lives in a node state file
  `<main>-node`, not in another CWAL member.
- **Unchanged:** 30 user-bound stores, `SQLITE_MAX_ATTACHED=30`, and the
  31-member CWAL limit.
- **Reopened, superseded by X2/X3 (roadmap):** F9, F10, F12, and the
  #365 promotion decision of 2026-12-09.

**File contents (independently versioned, `ZNODE` v1):**
- magic and version;
- node id (128 random bits);
- main's file identity (device and inode) at creation;
- role: `disabled`, `enabling`, `enabled`, `disabling`, `standby`,
  `promoting`, `promoted`;
- current history and base (section 7.2);
- adoption-pending flags;
- the ended history and last applied position of a promotion;
- the marker floor;
- the routing overrides. Each override holds a slot, store id,
  incarnation and a member path **relative to main's directory**.

**Writes:** a temporary file, fsync, rename, then a directory fsync, as
`-repl` state is written today.

### 7.2 D-2: lazy adoption into main

**Status:** (superseded by 7.6, which splits this into
`history_adoption_pending` and the per-slot `path_adoption_pending`)
- Replication status reports `adoption_pending` plus the main id and the
  current id. This is a field in the (unreleased) replication status
  struct.
- `zova inspect` shows the same.

**Never blocking:**
- Adoption is one `{main}` transaction. It sets `history_id` and rewrites
  the main paths of overridden slots. 7.6 specifies the history and path
  parts separately; they may share the commit.
- It is attempted only by a writer handle, outside any caller
  transaction. It acquires main's write reservation without waiting and
  skips on `Busy` or on a hold on main.
- It runs at a writer's open, after a resolution releases a hold on main,
  and at producer ticks.
- No replication transition (enable, re-mint, disable, promotion) waits
  for it or calls it.
- Transactions on other members never see it. Transactions on main see a
  short ordinary commit.

**Rules:**
- **Mint (enable or re-mint):** current := new id. base := main's
  `history_id` as read at that moment (a snapshot read, which a hold does
  not block), or "absent".
  - Another mint before adoption reads the same unadopted main value, so
    base is unchanged and only current moves.
  - Any number of re-mints before adoption is safe.
- **Open check (F10, enabled role):** accept `main = current`, or
  `main = base` while adoption is pending. Anything else is a
  discontinuity (existing state-file reason 3).
- **Adoption crash window:** main = current while base is still set. This
  is accepted, and the pending flag is cleared.
- **Promotion:** role `promoted`, with the ended history and position. Main
  keeps whatever id the source had adopted.
  - Re-enable on the promoted node mints, with base := that value.
  - Repeated promotion (A→B→C) applies the same rule on each node, and no
    node ever writes main as part of the transition.
  - The overrides of the previous promotion stay in effect until adoption
    rewrites main's paths.
- **Disable:** role `disabled`, and current is cleared. Main's id is
  meaningful only under the `enabled` role, so a stale value is inert.

**One resolver:**
- Every path that maps a bound store to a file applies the overrides:
  open, `inspect`, `doctor`, `check`, `salvage`, `backupTo`/`compactTo`
  store copies, and the CLI store listing.
- An override applies only when main's row names the same store id and
  incarnation.

**Node state across copy and repair paths:**

| Path | Handling |
|---|---|
| `backupTo`, `compactTo` | the destination gets no node state. The copy already drops `history_id` (`clearCommitProtocol`, zova.zig ~3305) and must also drop the pending-bind value. Store copies resolve paths through the resolver |
| `exportBootstrap` | the standby creates its own node state (role `standby`, a new node id). The source's file is never exported |
| Restore from a Zova copy | an ordinary new set with no node state |
| File-level copy or restore of a whole set (node file included) | a changed main file identity means an unmanaged copy. Without outstanding prepares: a new node id and an invalidated history. **With outstanding prepares: fail closed** (section 7.6) |
| Relocation (rename of the set's directory) | the file identity is unchanged and override paths are relative, so routing is unchanged. An unmanaged move across filesystems is treated as a copy. A managed relocation that preserves identity is future work, not 2.0 (section 7.6) |
| Repair (interrupted transition) | a writer that has the set alone completes or rolls back `enabling`, `disabling` and `promoting`. A reader refuses with `CommitSetNeedsRepair`, as today |
| Salvage | protected files are still refused (`refuseProtectedSalvage`). Salvage resolves stores through the resolver. With overrides present but the node state unreadable, salvage refuses instead of reading main's stale paths. The output has no node state |
| Missing node state while `-repl`, `-standby`, protection or `members/` files exist | refused (fail closed), with a repair detail |

### 7.3 D-3: base identity as a physical compatibility check

**Scope:**
- The identity is a check that the images still fit their base. It does
  not detect every possible intervening write.
- Reservations (holds and the D-4 rule) remain the correctness guarantee.
- A mismatch is an invariant violation (C6), never an abort.

**Definition per write member:**
- the base page count N_b;
- the freelist trunk and count, and the schema cookie;
- H, a 128-bit hash over the base content of every page the images
  **replace or remove**.

**Page cases:**
- **Newly allocated pages** (page numbers > N_b): these have no base
  version and are not hashed. Resolution requires the current page count
  to equal N_b, so these pages do not exist when the images are applied.
- **Truncated pages** (the images' final size < N_b): the pages dropped
  by truncation are hashed with the replaced ones. An intervening change
  to them is caught instead of being discarded silently.
- **Reused freelist pages:** these are replaced pages, so their freelist
  content is hashed.

**Checkpoint invariance:**
- Every field is computed from logical page content: the latest committed
  version, read through the pager or VFS. Nothing comes from WAL frame
  positions, salts, `mxFrame` or file sizes.
- A PASSIVE, RESTART or TRUNCATE checkpoint moves versions without
  changing content, so it leaves the identity unchanged.
- Acceptance: checkpoint held members between prepare and resolution, with
  no mismatch.

**Protection bytes:**
- P3 changes page-1 bytes 18/19 on disk only. The VFS presents SQLite's
  values (protect.zig), and the identity hashes the presented content.
- Enable, disable and promotion therefore do not change the identity.
- Acceptance:
  - enable or disable replication between prepare and resolution, with
    no mismatch;
  - a promoted standby computes the same identity as the source at the
    same cut.

### 7.4 D-4: the read-hold rule

- The cross-prepare resolver exemption is removed. Only the resolver's own
  hold is exempt.
- A read hold that overlaps another prepare's write hold is asserted
  impossible and reported as an invariant violation.
- **Mandatory acceptance:**
  - the directed `cycle` test must report "prevented";
  - its mutation `prep-read-held-ok` must reproduce "ALLOWED".

  Both stay in the permanent suite.

### 7.5 D-5: corrections to the record semantics

**1. Original marker number.**
- The prepare takes marker number n from the source's counter at
  prepare. The images carry marker rows with `txn = n`, and resolution
  commits them under n, not under a new number (cwal.zig ~7001: "its
  number, not a new one").
- The `prepared` record therefore carries n.
- A standby materializes n into the sidecar at promotion. Its marker floor
  becomes max(the raised counter, every open record's n), which
  generalizes `rebuildHolds`' `prep_max` (cwal.zig ~3998).
- Without n, a promoted resolution would commit under a number that
  recovery cannot order against the replicated markers.

**2. Immutable, xid-based sidecar identity.**
- Live: `<main>-prep/<xid as 32 hex>.zprep`. Retired:
  `<main>-prep/<xid>.zprep-retired`, renamed and never rewritten.
- The content is immutable after the prepare's fsync.
- Ids are never reused, so a name identifies one prepare forever. No name
  depends on a hold index or slot.
- Retired sidecars are deleted only under rule 3.

**3. The export cut and the open set.**
- O_k is the set of xids whose holds are in state 2 in cut k's snapshot.
  The envelope for cut k carries O_k − O_(k-1) as `prepared` records and
  O_(k-1) − O_k as `resolved` records.
- The `-repl` state file stores (durable_k, O_durable_k) in one atomic
  state write. A crash recovers exactly the open set of the last durable
  cut.
- An export takes its own cut k under the history lock. It ships the
  members at k and O_k as records, with images read from live or retired
  sidecars.
- Before taking the cut, the export pins a floor of k. A sidecar of x is
  deleted only when every one of these holds:
  - x ∉ O_durable_k;
  - the envelope that removed x from O is durable;
  - no pinned export has a floor at or before that envelope.
- Archived envelopes carry their own images, so archives need no
  sidecars.

**4. Prepares and resolutions between cuts (cut k-1 < events ≤ cut k).**

| Case | Envelope content | Standby state |
|---|---|---|
| prepared and resolved before cut k | no record; the pages carry the outcome row | outcome only |
| prepared before k, resolved after k | `prepared(x)` in k, `resolved(x)` in a later cut | record, then pages plus removal in one apply |
| resolution commit published before k, hold released after k | pages with the outcome row; x stays in O (or enters it) | record over pages that already hold the outcome; a promoted retry returns the recorded outcome without applying (outcome check before the base check); the P5 sweep clears it |
| several prepares and resolutions of different xids | set differences, in any order | records keyed by xid; no reuse |

**5. Pending, waitable tokens.**
- **Prepare token:** returned by `prepare` at once, as (history, k_p).
  - k_p is the first cut whose snapshot is taken after the hold install.
    The install and the assignment of cut numbers are serialized under
    the snap page lock, which `preparePhaseTwo` already holds.
  - Every cut ≥ k_p contains either `prepared(x)` or x's outcome row.
- **Resolution token:** (history, k_r), with k_r the first cut whose
  snapshot follows the hold release. Every cut ≥ k_r contains the
  resolution.
- Both tokens may name a cut that is not yet durable.
  - They are **pending** until `durable_k ≥ k`.
  - They use #364's wait and acknowledgement semantics: the wait blocks
    until durable or the timeout; standby acknowledgements compare
    positions; a token of an ended or invalidated history fails with
    `HistoryMismatch`.
- With replication disabled, the token is (none, 0): no envelope is
  needed, as with #364 Option C.
- The prepare wakes the producer, so k_p is cut without waiting for
  another commit.
- Acceptance: inject a delay between a cut's snapshot and its number
  assignment, and confirm that k_p always names a cut that contains x.

### 7.6 Final clarifications (second review, 2026-12-10)

#### Unmanaged copies and relocation

**Installation identity.** Main's file identity (device, inode),
recorded:
- in node state (7.1);
- in every prepared sidecar header (`ZPREP` v1).

A writer open compares both with the actual file.

**Case 1: identity changed, no live sidecar.** This is the approved
conservative default:
- the node gets a new node id;
- an `enabled` history is invalidated (reason 3);
- pending-bind values of the old node id become inert.

**Case 2: identity changed and a live (unretired) sidecar exists.**
The copy fails closed.
- Writable opens are refused with `CommitSetNeedsRepair` and a detail
  naming the outstanding xids.
- Nothing is discarded, and no hold is rebuilt on the copy. So two
  writable copies can never act as the same prepared participant.
- Still allowed on the copy:
  - read-only opens. Holds are only reported: a reader takes no
    reservations and resolves nothing;
  - `inspect`;
  - `salvage`. It reports the outstanding prepares, its output carries no
    hold or sidecar, and it is a new database.
- The only way to resume the participant in 2.0 is to open the
  installation with the matching identity.
- Consequence: a file-level restore after losing the original
  installation cannot become writable with its prepares in 2.0.

**Lost-participant contract (frozen 2026-12-10).**
- An unavailable prepared participant never lets the coordinator reverse
  a global decision that is already durable.
- If COMMIT was decided, COMMIT stays authoritative even if the
  participant can never be recovered.
- The coordinator reports that participant as **unavailable** or
  **unresolved**, never as aborted.
- Zova provides no operation that turns an unrecoverable participant's
  hold into an abort.
- Recovery from an unmanaged file-level copy that contains outstanding
  prepares is outside the 2.0 scope.

**Standbys.** A standby whose node-state identity changed refuses to open
as a standby and must be bootstrapped again. A standby holding open
records also refuses promotion. A copied standby therefore never acks or
promotes as the original.

**Managed copies** (`backupTo`, `compactTo`, salvage output) never carry
holds, sidecars, node state or pending-bind values. They are new
databases at the committed state.

**Future work, not 2.0.** A managed relocation operation may preserve
identity if it guarantees the original installation is retired.

#### Routing: one resolver; history adoption and path adoption kept apart

**The resolver.** One authoritative store-path resolver serves:
- open and attach;
- `inspect`, `doctor`, `check`;
- maintenance (checkpoint, reclaim, vacuum, compaction);
- `backupTo` and `compactTo` store copies;
- salvage;
- the CLI store listing.

No other code reads `_zova_bound_stores.path` to locate a file.

**Override key.** (slot, role, name, `store_id`, `bound_set_id`),
plus the replication incarnation it came from.
- An override applies only when main's row matches every field.
- The file it names must carry the same `store_id` at attach. This is the
  existing check in bound_stores.zig ~298.
- Anything else is an error, never a fallback to main's path. An
  override whose row has changed (rebind or unbind) is inert and is
  removed at the next node-state write.

**History adoption** (`history_adoption_pending`).
- Invariant H: under the `enabled` role, main's `history_id` ∈
  {current, base while pending}.
- The step: one `{main}` commit sets the id, then node state clears
  base.
- It affects only the F10 open check.

**Path adoption** (`path_adoption_pending`, per slot).
- Invariant P: the resolver returns the same file before, during and
  after path adoption.
- The step: one `{main}` commit sets the row's path to the override's
  path for matching rows only. Then node state drops the override.
  - Crash window: main and the override agree, which is harmless.
  - A rebind between the two steps changes the identity, so the override
    becomes inert.
- It affects only routing.

**Combined commit.** The two may share one commit when both are pending.
Each is specified, tested and reported separately, and neither blocks a
transition (7.2).

#### Exposure on replication-enabled sets

Until R5 lifts the restrictions, which happens only after R4 and the
#369 Gate A prepare rows pass:
- `prepare` is refused on replication-enabled sets and on standbys;
- `enableReplication` is refused while the set has any hold or live
  sidecar, with a stable error naming the outstanding count.

The enable refusal lands in P1, because holds can exist from then on.

## 8. Amendments approved 2026-12-15 (R4, #416)

The user approved these exceptions to the frozen text above, which stays as
it was approved. Each changes only what it names. No package, ABI, format,
envelope or SQLite version changes.

### 8.1 Base hash: page 1's counter bytes (amends 4 and 7.3)

- H reads page 1's bytes 24-27 (file change counter) and 92-99
  (version-valid-for and SQLite version number) as zeros, at prepare and at
  resolution. Exactly these 12 bytes; every other byte of page 1 and every
  byte of every other page is hashed as it is.
- Reason: a standby's apply sets its own values there, so the raw hash
  broke 7.3's acceptance "a promoted standby computes the same identity as
  the source at the same cut". Reproduced at 696b8bf with one commit
  between the bootstrap and the prepare.
- The page count, freelist trunk and count, schema cookie, the pages
  covered and their numbers are unchanged.
- Development builds: resolve outstanding prepares with the build that
  prepared them before upgrading. A coordinator's durable decision is never
  reversed because of the change.

### 8.2 Standby record store (specifies 5.6)

- One record file per xid. The apply record names the committed open set
  and is its only authority: a record file alone never establishes a
  prepared vote.
- Creating a record, applying an envelope, importing a bootstrap's records
  and removing a record are crash-consistent.

### 8.3 Sidecar immutability: verified identity translation (amends 7.5, item 2)

- A live sidecar's content stays immutable after the prepare's fsync, with
  one exception: when replication is enabled over outstanding prepares, the
  store identities are translated to the new incarnations, after the old
  ones are verified. The xid, marker number, masks, images and base
  identity never change.
- The whole transition is recoverable after a crash at any point, including
  a partially translated set of sidecars, node state and history
  publication. Replacing each file atomically is not enough by itself.
- Outstanding holds are kept throughout. The transition does not wait for
  them, bypass them or discard a prepare, and neither a resolution nor the
  producer sees inconsistent identities.

### 8.4 Re-mint over outstanding prepares (amends 3.2 and 3.3) [user, 2026-12-15]

- Re-mint **refuses at once** while a prepared transaction is outstanding.
  It does not wait for the holds and changes no persistent state. This
  replaces 3.2's "promotion, re-enable and re-mint never wait for a hold on
  main" and 3.3's list "enable, re-mint, disable, promotion" for re-mint:
  it does not wait, because it refuses. Promotion and re-enable still run
  over holds.
- Availability limitation: a history that is invalidated while a prepare is
  outstanding cuts and serves nothing until every prepare is resolved and
  the history is re-minted. Local writes to members that are not held go on.
- Invalidation never prevents an otherwise valid prepare from being
  resolved, also when it interrupts 8.3's translation. Resolution does not
  depend on a re-mint.
- Re-mint over outstanding prepares is a post-2.0 enhancement. It is not
  scheduled.

### 8.5 Enable over outstanding prepares: the steps (specifies 8.3)

Each step is durable before the next.

1. Hold the set alone. Only the hold check is exempt: the death checks,
   fence recovery and the window and fence refusals stay. Disable, re-mint,
   unbind and the protocol change have no exemption. The rollback of an
   interrupted enable has it, since no prepare file has changed by then.
2. Preflight: for each outstanding prepare, its recorded outcome first (a
   resolved one is skipped), then its stores' identities, then its base. A
   failure is `PreparedMemberChanged` and changes nothing.
3. Node state: role `enabling`, the new current history, the base.
4. TRUNCATE checkpoint of every member, held ones included; protection.
5. Create `-repl/state`.
6. Node state: role `enabled`. **The commit point.** Any earlier state is
   rolled back by the next writer open.
7. The writer open that follows: every member's stream starts in one state
   store; then an interrupted enable, disable or promotion is finished or
   rolled back; then the installation check.
8. **Translation**, in the same open, before the handle is returned: each
   file whose stores are all the current ones or at incarnation 0 gets the
   current identities (temporary file, fsync, rename, directory fsync),
   under the gate and the prepare's reservations. It comes after the
   rollback in step 7 because the new incarnations are gone if the enable is
   rolled back.

Rules:
- Step 8 runs at every writer open and decides from the files alone. There
  is no new stored byte. A crash, ENOSPC or EIO in it leaves every hold and
  vote, and the next open does the rest.
- Invalidated before the streams started: the stores are at incarnation 0,
  so the files match and resolve untranslated. Invalidated later: step 8
  runs as usual.
- An identity that is neither: the file is checked in full first and left
  whole, with its hold. The open succeeds and records a discontinuity unless
  the history is invalidated already. That prepare's resolution is
  `PreparedMemberChanged`; every other one resolves, and members it does not
  hold stay writable.
- A leftover `.zprep.tmp` is no vote and no hold.
- A cut or an export that meets a file not translated yet is `Busy`; one
  that meets another store's records a discontinuity. A read-only handle can
  be open between steps 6 and 8, and neither resolves, cuts nor exports.
- Role `enabled` without `-repl/state` is damage, not an interrupted enable.
  Over outstanding prepares it is not rolled back.
