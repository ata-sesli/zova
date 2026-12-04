# CWAL live membership: bind, unbind and split on a multi-writer set (#295)

Status: **design for the maintainer's review. Nothing here is implemented.**
#295 makes this review a gate before production code.

The model in `prototypes/cwal/model.py` (`--model membership`) found a
counterexample to the issue's unbind rule. Two fixes are described below.
Choosing between them is the maintainer's decision:
- **B** (recommended) changes the removal commit;
- **A** changes recovery.

The protocol in this note is written for B. Where A differs, the text says so.

Related:
- #291 (persistent slots, `present` and `generation` on the page);
- #308 and #309 (slots and named stores);
- #314 (the multi-writer engine);
- #315 (the generation check, PR #343);
- the multi-writer amendment D17-D20 in #307.

## 1. Decisions for the maintainer

1. **Unbind marker rule: A or B** (section 3). The issue's rule as written breaks I3 on any set with two or more stores.
2. **Prepare resets the store's marker row** to `(0, 0)` under B, or gives it a fresh number under A. The issue says "create the marker table as `enable` does". `enable` keeps an existing row (`insert or ignore`), which breaks I3 for a store file used before (section 3.2).
3. **A failed bind keeps the store's ownership until main's database file no longer lists it.** The issue says to release it at once, which breaks I3 and I4 (section 3.3).
4. **Membership changes go through the page's `member_op`, applied when the commit's window closes** (section 4.1). This needs a page-layout bump (`snap_layout`). It is not a storage-format change.
5. **Stale-listed stores after a crash** (section 9.3). Ownership is lock-only, so once every handle of a set is gone, another set can claim a store that main's database file still lists. This predates #295; this note proposes a later opener tolerance but does not depend on it.

## 2. Terms and state

- **Set:** main (slot 0) plus up to 30 stores, each with a persistent `slot` from its `_zova_bound_stores` row (format 16).
- **Handle:** a read-write or read-only `cwal.Conn`. Under multi-writer CWAL, any read-write handle may write, and there is no single writer W.
- **Gate:** main's `-cwal-gate`. Opens and closes take it. A membership change takes it exclusively, which serialises membership changes against each other and against opens and closes. Readers and writers that are already open keep working.
- **Reservations:** `R[m]`, per member, as in #314. A declared transaction takes `R[m]` exclusively on its write footprint. Optimistic (OCC) transactions take it at first write and validate at commit.
- **Page state:** `page.present` (a bit per attached slot) and `page.generation` (bumped on every membership change). Each handle keeps a private `conn.present` and `conn.generation`.
- **`member_op`:** a new page entry field, stored in `Entry._pad`. It records the membership effect of an in-flight commit: `activate(slot)` or `remove(slot)`.
- **Pending key:** `_zova_meta.cwal_pending_bind = "<slot> <role> <name> <absolute path>"`. The gate allows one bind at a time, so one key is enough.
- **Marker:** row `k = 0` of `_zova_cwal_marker` in each member, `(txn, mask)`. Every cross-file commit writes it in every member it writes (`writeMarkers`). `Conn.recover` walks marker numbers newest first:
  - it refuses `markers disagree` when holders of one number have different masks;
  - it refuses `marker outside its member set` when `mask & ~present != 0`;
  - otherwise it rolls back the holders' last commit if a mask member lacks it.
- **Ownership:** `-cwal-own` under `-cwal-mgate` (`acquireMember`). The file records the set's identity, and holders keep a shared `flock`. It is lock-only: when no handle holds the lock, any set may claim the file and overwrite the identity.
- **Retained list:** a store whose ownership a handle keeps after detaching it, stored as `(slot, file, removing commit)`. See section 4.7.

## 3. The counterexample and the two related defects

### 3.1 Unbind step 3 (issue comment, 2026-12-04)

**Rule as written.** The removal commit is main-only. It deletes the row and sets main's marker mask to `mask & ~bit(S)`.

**Failure.** Take a set {main, S, T}. A transaction writes S and T, so T's marker is `(n, {S, T})`. Unbind S. If a writer then dies before a clean close, the next opener runs `recover` with `present = {main, T}`, and one of two refusals follows:
- T's marker names S, which is no longer present: `marker outside its member set`;
- if main also holds `n`, main's mask was edited and T's was not: `markers disagree`.

The opener finds neither the old set nor the new one, which breaks I3. A set of main plus one store is not affected.

`prototypes/cwal/model.py --model membership` reproduces it as variant `issue` in the `unbind` and `rebind` scenarios. So does the marker-only script from the issue comment.

**Fix B (recommended).** The removal commit becomes a marker-writing commit over main plus every present member whose current marker names S. It deletes S's row in main, and `writeMarkers` gives each file it writes the commit's own marker `(n, mask)`. The mask is the written set, which excludes S (section 4.5). No marker of a present member then names S, and `recover` keeps all its checks.
- Main is always written, so main's marker is replaced even when no store names S.
- Cost: the removal commit also writes one row in each store whose last cross-file commit included S.
- Under multi-writer, "whose marker names S" must be read under reservations that stop a writer from adding a marker naming S. The removal already holds `R[S]` exclusive (the multi-writer amendment), and any commit that names S writes S, so it needs `R[S]`. Reading the markers after taking `R[S]` is therefore enough. The other members are reserved only for the rows the commit writes.

**Fix A.** Recovery ignores marker bits of non-members: it uses `mask & present` in all three checks. Unbind leaves the markers alone. The removal commit stays main-only.
- A later bind that reuses the slot must give the new store a **fresh marker number**, greater than any number used before, when it prepares the store.
- The model's `A-reset` variant shows why. If prepare resets the marker to `(0, 0)` instead, a torn activation leaves the new store at `(0, 0)` while an older marker on main or T still names the slot. Recovery reads that as the new store lacking the older commit, and rolls the commit back on the other members. That loses an acknowledged commit (`acknowledged t1 rolled back on f2`), which breaks I1.
- The fresh number must exceed every marker number held by a present member. The page counter `snap.ctr` gives that: writeMarkers takes numbers from it, and an alone opener seeds it with the largest marker it read (`cwal.zig`, around line 2791). Prepare would take one number from it and write `(n, bit(s))`.
- A also weakens a check that #314 relies on to detect a member missing from the member list. A torn commit whose missing member was dropped from `present` by mistake would then be accepted silently.

**Recommendation: B.** It keeps `recover` unchanged, so the #314 model, torture sections and tests keep their meaning. Its cost is confined to unbind.

### 3.2 Stale marker on a reused store file (prepare)

`enable` creates the marker table with `insert or ignore (0, 0, 0)`. A store file that was a member of any set before keeps its old row 0.
- After a bind, the old marker number can exceed every number in the new set. Recovery then refuses (`marker outside its member set`, at the stale number), or rolls back a complete commit.
- **Fix:** prepare writes row 0 as `(0, 0)`, or a fresh number under A, in the same plain connection that truncates the store's WAL.
- Model: variant `issue` fails `grow`, `bind` and `split` with a stale marker numbered 50. The mutation `no-prepare-truncate` (prepare neither truncates nor resets) is caught in the same scenarios.

### 3.3 Releasing ownership when a bind fails

Issue step 4 undoes a failed pending-key checkpoint as follows:
1. delete the key in a main-only commit;
2. release the store's ownership;
3. return `Busy`.

The failed FULL checkpoint can still have copied the key commit into main's database file. A checkpoint copies frames up to the oldest reader's mark, so a checkpoint run later than the one that failed can also copy them. Main's database file then lists the store as a pending candidate. If ownership is released before the undo commit reaches the database file, another set can claim the store. The next opener of this set lists it as a candidate and fails with `MemberOwned`, which breaks I3 and I4.

**Fix:** treat a failed bind like an unbind. Retain the store's ownership until main's database file contains the undo commit (section 4.7).

Model: `undo-release-early` is caught in `grow`, `bind`, `split` and `rebind`. `own-release-early` is the same defect after an unbind, and is caught in `unbind` and `rebind`.

## 4. Protocol

### 4.1 Membership state on the page

`page.present` and `page.generation` change only inside a page update made by one of these:
- a gate holder, for a grow before activation or an undo of a grow;
- whoever closes a membership commit's window.

Steps:
- A membership commit sets `member_op` in its page entry when it opens its window in `commitHook`.
- When the commit is **kept**, the update that closes the window applies the op. The window can be closed by the owner's `closeWindows`, by a death check finishing a dead owner's commit, or by fence recovery's "complete" branch. Applying the op means:
  - `activate(s)`: `generation += 1` (`present` already has `s`, from the grow in step 7);
  - `remove(s)`: `present &= ~bit(s)` and `generation += 1`.
- A **dropped** commit (fence "drop", or a torn commit rolled back) applies nothing.

The op is therefore visible exactly when the commit is, in the same seqlock update. This is what makes I2 and I5 hold for every handle that compares generations (section 6).

This needs `snap_layout` to go from 4 to 5. That is a page-layout change, not a storage format, because the page is rebuilt by every alone opener.

### 4.2 Refresh: `refreshMembers`

`refreshMembers` lives in cwal and runs outside any transaction of the handle. Each pass does this:
1. Read `(generation, present)` under `seq`.
2. **Detach removed slots:** finalize the pinned statements and marker statements on that schema, `DETACH` with `conn.internal` set, and close `own_fd`, unless the slot is retained (section 4.7).
3. **Attach added slots** through a resolver callback in `cwal_set`:
   - the callback reads main's rows and the pending key with raw sqlite3 in autocommit, so it sees committed WAL frames as well;
   - set `conn.present` first;
   - then `acquireMember`, `ATTACH` with `cwal=` and `cwm=`, pragmas, the WAL-mode check, and one read to map the wal-index.
4. **Re-resolve** slots present on both sides whose path or schema name changed. This happens when a slot is unbound and rebound between two refreshes.
5. Store `generation`, and loop until it is stable.

Callers:
- `cwal_set.begin`, before taking reservations;
- `takeCut`, on a generation mismatch. It raises `error.Stale`, and `beginLoop` refreshes and retries. This is the #315 restart, now in PR #343;
- after a declared `reserve`, on a mismatch: a transparent retry;
- `recoverFence`, when the dead commit's footprint has slots this handle has not attached.

A handle in an open transaction never refreshes. Its open snapshot keeps its member set until the transaction ends.

### 4.3 Bind (`bindStore`, `bindNamedStore`)

| Step | Action | Pause point |
|---|---|---|
| 1 | **Preconditions:** today's `bindStore` checks, no transaction open on this handle, `(role, name)` free (else `BoundStoreExists`). | |
| 2 | **Gate:** take it exclusively with a `LOCK_NB` poll up to the busy timeout, else `Busy`. | `bind-gate` |
| 3 | **Refresh and reconcile:** `refreshMembers`, then the reconcile of section 4.8 (an abandoned pending key, stale slots). | |
| 4 | **Slot:** the lowest slot not in `page.present`, not in the rows, not listed in an immutable read of main's database file, and not retained by any handle. If none, `BoundStoreLimit`. | |
| 5 | **Prepare S** outside the set: `acquireMember` (else `MemberOwned`). Open it with plain SQLite, set WAL mode, create the marker table, **write row 0 as `(0, 0)`** (A: a fresh number), TRUNCATE-checkpoint it, close. | `bind-prepared` |
| 6 | **Pending key:** a main-only declared commit writes the key, then a FULL checkpoint of main runs. If the checkpoint does not finish within the busy timeout: undo (section 4.6) and return `Busy`. | `bind-pending` |
| 7 | **Grow:** a page update sets `present |= bit(s)` and `generation += 1`. Then S is attached locally. Other handles attach S at their next begin, through the pending key. Fence recovery of a dead activation needs them to have it. | `bind-attached` |
| 8 | **Activation:** a declared transaction over {main, S}, exclusive. Inside it: recheck the preconditions, validate the store, write S's metadata (`bound_set_id`, epoch), insert the row, delete the key, set `member_op = activate(s)`. Commit with markers. | `bind-window`, `bind-committed` |
| 9 | Best-effort FULL checkpoint of main. Release the gate. | `bind-checkpointed` |

The window of step 8 closes with `generation += 1` (section 4.1). Every other handle then refreshes its Zova routing at its next begin (section 7).

### 4.4 Split and createStore

- **`createStore`** (and its named form): as bind, except that step 5 creates the store file (WAL mode, marker table at `(0, 0)`, store metadata) instead of claiming an existing file.
- **`splitStore`:** as `createStore`, but the activation in step 8 also copies the kind's tables from main into S and deletes them from main, in the same cross-file commit, under `R[main]` and `R[S]` exclusive.
  - Split applies only while main still holds that kind's data, and the activation rechecks that inside the transaction. So only the first store of a kind can be split out (#309).
  - A large split is one large commit, and the WAL grows by the size of the kind's data in both files. The user documentation should say so.

### 4.5 Unbind (`unbindStore`, `unbindNamedStore`)

| Step | Action | Pause point |
|---|---|---|
| 1 | **Preconditions:** today's checks, no transaction open on this handle, and no open object reader or writer, statement or subscription of this handle on S. | |
| 2 | **Gate**, as bind. Then `refreshMembers`. | `unbind-gate` |
| 3 | **Removal commit (B):** a declared transaction that takes `R[main]` and `R[S]` exclusive, reads which present stores T have a marker naming S, and reserves those exclusive too. It deletes S's row in main, sets `member_op = remove(s)`, and commits with markers on main and on each such T. S itself is reserved but not written. | `unbind-window`, `unbind-committed` |
| 4 | FULL-checkpoint main. TRUNCATE-checkpoint S, best effort. | `unbind-checkpointed` |
| 5 | Detach S. If main's database file now contains the removal commit, release S's ownership. Otherwise put S on the retained list (section 4.7). | |
| 6 | Release the gate. Unbind returns success once step 3 committed. | |

**The marker rewrite in step 3 (B).** The removal commit writes its own marker `(n, mask)` into main and each such T, where `mask` is exactly those files and excludes S. That marker *is* the rewrite: it is newer than every marker that named S, and S does not hold it. A commit over main alone must write the marker too, which `writeMarkers` does not do for single-file commits today; that is a small, explicit change. S keeps its own last marker. Its mask names members whose markers are now newer, so recovery does not treat it as torn (section 6.1).

With A, step 3 is a main-only commit that deletes the row. `R[S]` is still exclusive, so in-flight writers of S finish first.

After step 3, a handle that still has S attached sees `generation` change at its next begin. It refreshes and detaches S, and its Zova routing returns `BoundStoreNotFound` for S's views. An OCC transaction that started before the removal and writes S fails at commit (#315, section 6.5).

The store file keeps its marker table. `validateStandaloneStore` already accepts it. A later bind resets row 0 (section 3.2).

### 4.6 Undo of a failed bind

Any failure from step 5 to step 8 reverses the earlier steps:
1. If step 7 ran: a page update sets `present &= ~bit(s)` and `generation += 1`, and the handle detaches S.
2. If step 6 wrote the key: a main-only commit deletes it.
3. Retain S's ownership until main's database file contains that undo commit (section 4.7). Release it immediately only if step 6 never committed the key.
4. Release the gate.

A failure in step 8 after the commit is published is not an undo. It is resolved as a dead or failed commit of #314 (`failedCommit` fences it), and the fence's outcome decides the bind.

### 4.7 Retention rule

> A handle keeps S's ownership until main's **database file** contains the
> commit that removed S from the lists an opener reads.

That commit is the removal commit of an unbind, or the key-deleting undo commit of a failed bind.

- The retained list holds `(slot, file, commit)`. After every FULL checkpoint of main (autocheckpoint, close, an explicit checkpoint), the handle releases the entries whose commit is now in the database file.
- Bind step 4 never reuses a retained slot.
- A close that cannot finish the checkpoint releases the locks anyway, because the process is leaving. That case is the same as a crash (section 9.3).

The rule is tied to the commit, not to "a FULL checkpoint finished". A checkpoint that finished before the removal commit does not count. The model first used the looser condition and found a violation.

### 4.8 Opener rule and reconcile

Every open holds the gate.

1. `readMembers` reads the rows **and the pending key** from main's database file through `immutable=1`. A pending slot is a **candidate**: the opener claims and attaches it like a member.
2. An alone opener rebuilds the page with `present` = rows plus candidates and `generation = 0`. It runs `recover` over the attached members, then marks the set open. A non-alone opener takes `conn.generation` from the page.
3. **Reconcile** runs after the open. SQL now sees main's WAL as well. A writer opener reconciles under the gate. A reader opener only adjusts its own attachments.
   - For a candidate:
     - if its row exists, it is a member;
     - if the key is still present, the bind never activated. A writer opener deletes the key in a main-only commit, removes the slot from `present` with `generation += 1`, detaches it, and retains its ownership until that commit is in main's database file;
     - if neither exists (the undo committed but was not checkpointed), it is treated as a stale slot.
   - A listed member whose row is gone (the removal committed but main's database file is stale) is a stale slot. The writer opener clears it from `present` with `generation += 1`, then detaches and retains it. A reader opener detaches it and releases its shared lock.
4. Bind step 3 runs the same reconcile, so an abandoned key from a crashed bind cannot block the next bind.

Candidates are attached before `recover` because a crash inside the activation window leaves the activation's frames in S's WAL. Recovery needs S's marker to decide them. Prepare left S's WAL empty and its marker at `(0, 0)`, so any frame recovery finds in S belongs to the activation or a later commit.

## 5. Crash points and what an opener finds

A crash here means every handle of the set dies: the page is lost, the locks are released, and the files are as written. A partial crash, where one handle dies and others live, is handled by #314's death check and fence recovery. The membership effect follows the kept or dropped decision (section 4.1).

### 5.1 Bind (and split, createStore)

| Crash after | Main's database file | Main's WAL | S | Opener finds |
|---|---|---|---|---|
| gate (2), reconcile (3) | old | old | untouched | old set |
| prepare (5) | old | old | WAL empty, marker reset, not listed | old set; S is free |
| key commit, before checkpoint (6) | no key | key | as prepared | old set: S not a candidate; a writer opener deletes the key |
| key checkpointed (6) | key | key | as prepared | S is a candidate and is attached; no marker to decide; the key is still in SQL, so the reconcile drops S: old set |
| grow (7) | key | key | as prepared | as the line above: the page is rebuilt, so the grow is lost |
| inside the activation window (8) | key | activation partial or complete | activation frames possibly partial | candidate attached; `recover` decides the activation from markers on {main, S}: torn → rolled back → old set (the reconcile drops S); complete → row present → new set |
| activation committed (8) | key | activation | activation | new set (row present; the key is gone in SQL) |
| checkpoint (9) | row | — | — | new set |
| undo: key deleted, not checkpointed (4.6) | key | no key | as prepared | candidate attached; neither row nor key in SQL → stale slot → dropped: old set |

For a split, a torn activation is rolled back on both files. Main keeps the kind's tables, and S's copy is discarded.

Torn-commit rollback requires the torn commit to be absent from every database file. Under #314, a checkpoint of a member takes `R[m]` exclusive (`checkpointMemberMode`), and a commit holds `R[m]` on each member it writes until its window closes. So the activation cannot be checkpointed while torn, and `torn commit already checkpointed` stays unreachable. The membership model checkpoints main at every step outside a window.

### 5.2 Unbind

| Crash after | Main's database file | Main's and T's WAL | Opener finds |
|---|---|---|---|
| gate (2) | row | old | old set |
| inside the removal window (3) | row | removal partial | S listed and attached; `recover` decides the removal from markers on main and the rewritten members: torn → rolled back → row present → old set; complete → no row → stale slot → detached: new set |
| removal committed (3) | row | removal | new set (stale slot detached) |
| checkpoint (4) | no row | — | new set; S is free |
| retained, before a later checkpoint | row | removal | new set if S can still be claimed (section 9.3) |

Under B, no marker in main or in the rewritten members names S after the removal. S's own last marker may still name them, but their markers are newer. Recovery therefore never needs S once the removal is complete. If the removal is torn, the rolled-back markers name S again, S is still listed, and the opener attached it.

## 6. Why the invariants hold

### 6.1 I1: a commit is visible in full or not at all

- The protocol adds no new commit kind. Every membership commit is a declared cross-file commit, or main-only, with markers. #314's windows, fences and recovery apply to it unchanged.
- The two membership-specific hazards are both closed:
  - **Recovery runs over the right file set.** Every file that can hold frames of the commit being decided is attached:
    - candidates are attached from the pending key, which the key checkpoint (step 6) puts in main's database file before activation can start;
    - stale-listed members are attached until their removal reaches the database file;
    - under B, no marker of a present member names a removed slot (section 3.1).
  - **No marker is stale.** Prepare resets row 0 and empties the WAL (section 3.2). Under A, the fresh number keeps a reused slot from looking torn for an old commit.
- Acknowledged commits: the model checks, after every crash, that no commit the caller saw succeed is rolled back. That is how `A-reset` fails.

### 6.2 I2: a snapshot never mixes membership states

- The binding row and the store's data change in **one** commit: activation, removal, or split's copy-and-delete. Within a snapshot, a cut over {main, S} sees both or neither.
- A reader whose cut includes the activation must have S attached. The activation's window closes with `generation += 1` in the same page update that publishes it (section 4.1). Any cut taken after the window closed therefore also sees the new generation. `takeCut` raises `Stale`, and the handle refreshes and attaches S before it retries.
- A cut taken before the window closed does not see the row.
- The mutation `generation-outside-window` bumps the generation in a separate update. The model catches it: a reader sees the row without having S attached.

### 6.3 I3: an opener finds the old set or the new one

- The opener's member list is main's database file's rows plus the candidate. Sections 5.1 and 5.2 enumerate every crash point. The reconcile maps each to the old or new set.
- Recovery is never refused, because of the marker rules in 6.1.
- Every listed file can be claimed, because of the retention rule (4.7) while any handle of the set lives. A crash with a stale-listed file is the open item in 9.3.

### 6.4 I4: a store file belongs to at most one set

- Ownership is claimed in prepare (step 5), before the key makes the store visible to openers.
- It is kept while any handle has S attached.
- It is retained after removal or undo until no opener can list S (4.7).
- Another set's claim fails with `MemberOwned` throughout.

### 6.5 I5: no transaction commits with a footprint from an older generation

| Transaction | How it is covered |
|---|---|
| Declared | Refreshes before reserving, and rechecks the generation after `reserve`. A membership commit holds `R[m]` exclusive on the members it changes, so a declared transaction on those members is serialised before or after it. |
| OCC (API and statement) | The cut records `cut_generation`. `commitHook` compares it with `page.generation` under the page lock and refuses with `Conflict` (`SQLITE_LOCKED` for statements, `BUSY_SNAPSHOT` otherwise). This is #315, in PR #343 with the `occ-no-generation-check` mutation. |
| Reads | Rebegin on `Stale`. An open read keeps its snapshot, which is consistent by I2. |

Model: the mutation `occ-no-generation-check` is caught in `unbind` and `rebind` (W2 commits on S after S was removed).

## 7. Zova layer

- **`syncStores` in `resolveStore`.** Zova keeps `stores_generation` beside its `BoundStore` list. When it differs from `conn.generation`, `resolveStore` reloads the rows:
  - inside the current transaction, when one is open, since the cwal refresh already happened at begin;
  - otherwise in a short read of its own after a cwal refresh.
- A `BoundStore` whose row is unchanged (same slot, path, role and name) is kept, so views that hold it stay valid. Views of a removed store get `BoundStoreNotFound`. A main view gets it too once a store of its kind is bound.
- **Statement caches** are flushed whenever the generation changes. A prepared statement can name a schema that was detached, or that now points at a different file.
- **View validity** is checked inside the transaction, under its reservations. A declared call on a view therefore needs no extra `Busy` path: the store cannot be removed while the transaction holds `R[S]`.
- `bound_store_info`, `listStores`, the store views and the object, vector and graph APIs all read through `resolveStore`.
- **Known limitation: `ObjectWriter.finish`.** It uses a slot captured when the writer was created, and does not resolve it again after another handle unbinds the store. Unbind's precondition only covers this handle's own writers. A writer on another handle sees the unbind as follows:
  - its declared `finish` reserves `R[S]` after the removal;
  - the refresh after `reserve` detaches S;
  - the commit then fails with `BoundStoreNotFound` (or `Busy`).
  This needs a test, not a protocol change. The same applies to the other declared begins that capture a slot: `object.zig:2227`, the fresh-build path, and the KV multi-get.

## 8. Several writers

- Membership changes are serialised by the gate. Ordinary writers are not blocked by it. They are serialised against a membership commit only through `R[m]` on the members it touches.
- Two writers on unrelated members keep committing during a bind. A writer on main waits for the activation's `R[main]`, which is held for the length of one commit.
- Bind steps 5 and 6 run without `R[S]` (S is not attached yet) and with only a main-only commit. The long FULL checkpoint of main in step 6 holds no reservation, so it delays only the binding handle.
- A writer that dies inside a membership commit's window is handled by #314's death check and fence recovery. The `member_op` is applied only when the commit is kept (4.1). Fence recovery of a dead activation needs S attached on the recovering handle, which is why step 7 grows `present` before activation.

## 9. Model

### 9.1 What it covers

`Membership` in `prototypes/cwal/model.py` has these actors:
- **W1** runs a script of bind, split or unbind steps;
- **W2** runs optimistic transactions over the members it has attached, refreshing at begin;
- a reader **R** takes cuts;
- a **foreign set** claims store x whenever no handle of this set holds it;
- **autocheckpoints** copy main's WAL into its database file, never past R's snapshot.

A crash can happen at any step. The opener then:
- reads main's database file;
- runs a port of `Conn.recover` over the files it attached (masking non-member bits in variant A);
- applies the opener rule;
- checks I1 to I5 and the durability of acknowledged commits.

Scenarios:
- `grow`: main alone, then a bind;
- `bind`: main and T, then a bind;
- `split`;
- `unbind`: main, S and T, then unbind S;
- `rebind`: unbind S, then bind into the same slot.

In `grow`, `bind` and `split`, the store file was in another set before, with a stale marker.

Variants:
- `issue`: the issue text;
- `issue+reset`: the issue text, plus the marker reset (3.2) and undo retention (3.3);
- `B`, `A`, `A-reset`: section 3.1.

### 9.2 Results

From `python3 prototypes/cwal/model.py --model membership`, at 2 OCC transactions and 2 reads. B and A were also run at 3 and 3. The largest of those runs was `A rebind`: 762,062 states in 38 s.

| Variant | grow | bind | split | unbind | rebind |
|---|---|---|---|---|---|
| **B** | ok | ok | ok | ok | ok |
| **A** | ok | ok | ok | ok | ok |
| issue | stale marker refused | stale marker refused | stale marker refused | `markers disagree` | `markers disagree` |
| issue+reset | ok | ok | ok | `markers disagree` | `markers disagree` |
| A-reset | ok | ok | ok | ok | acknowledged commit rolled back |

Mutations under B. Each is caught in at least one scenario, and the run exits non-zero otherwise.

| Mutation | Caught in | Violation |
|---|---|---|
| `skip-pending-key` | grow, bind, split, rebind | recovery refused (S's activation frames unseen) |
| `generation-outside-window` | grow, bind, split, rebind | I2: the reader sees the row without S attached |
| `own-release-early` | unbind, rebind | opener lists S, which another set owns |
| `undo-release-early` | grow, bind, split, rebind | opener lists S, which another set owns |
| `no-prepare-truncate` | grow, bind, split | stale marker refused |
| `occ-no-generation-check` | unbind, rebind | I5: W2 commits on a removed member |

The issue lists four mutations. The model has all four, plus the undo retention (3.3) and #315's check.

### 9.3 Limits

These are the model's limits and the open item they hide:
- **One commit window at a time.** Disjoint concurrent windows and their fences are covered by the `protocol` model and by #314's torture sections, not here.
- **A crash kills every handle and ends the run.** Partial death and fence recovery of a dead membership commit are covered by #314's model and torture, not by this model. The `member_op` rule needs its own torture section (`bind` and `unbind` with a writer killed inside the window).
- **No power loss.** Durability ordering is the `protocol` model's job.
- **The foreign set does not act between the crash and the reopen.** In real use, after every handle of the set is gone, ownership is free (lock-only, `acquireMember`). Another set can claim a store that this set's database file still lists:
  - a removal committed but not checkpointed;
  - an undo not yet checkpointed;
  - or a current member while the set is closed, which predates #295.

  The opener then fails with `MemberOwned`. Possible later fix: when the claim fails for a listed store, open without it and check SQL after the open. If the row is gone (stale) or the key is gone (an abandoned candidate), continue. Otherwise fail with `MemberOwned`. Under B this is safe, because no present marker names a removed slot. This is not part of #295 unless the maintainer wants it.
- **W2's own snapshot does not block checkpoints.** Only R's snapshot does.
- **Split** is modelled as a bind whose activation also moves the data.
- **`no-prepare-truncate`** merges the WAL truncate and the marker reset into one step at this level of abstraction.

## 10. Tests and torture (unchanged from the issue, plus)

- The issue's pause points, with crash-at-each-point tests checking I3 on reopen and `check --deep`.
- A test per defect in section 3:
  - unbind S from {main, S, T} after a commit over S and T, kill a writer, reopen;
  - bind a store file that was in another set before;
  - a failed key checkpoint with a reader pinning main, then another set's claim.
- Multi-writer: a second handle's OCC write to S across an unbind fails with `Conflict` (#315's test already covers the commit check). A declared write waits for the removal. `ObjectWriter.finish` on another handle (section 7).
- Torture sections `bind`, `unbind` and `split` with two or more writers, a writer killed inside a membership window, and power loss.
