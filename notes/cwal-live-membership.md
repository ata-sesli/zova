# CWAL live membership: bind, unbind and split on a multi-writer set (#295)

Status: **implemented with fix B** on `work/issue-295-live-membership`.
Sections 1 to 10 are the reviewed design. Section 11 records where the
implementation differs from it, what the implementation found, and the
evidence.

The model in `prototypes/cwal/model.py` (`--model membership`) found a
counterexample to the issue's unbind rule. Two fixes were considered:
- **B** changes the removal commit;
- **A** changes recovery.

**The maintainer chose B (2026-12-05).** The protocol in this note is written
for B. A is kept for the record, and the model still checks both.

Related:
- #291 (persistent slots, `present` and `generation` on the page);
- #308 and #309 (slots and named stores);
- #314 (the multi-writer engine);
- #315 (the generation check, PR #343);
- the multi-writer amendment D17-D20 in #307.

## 1. Decisions for the maintainer

1. **Unbind marker rule: B, chosen** (section 3). The issue's rule as written breaks I3 on any set with two or more stores.
2. **Prepare resets the store's marker row** to `(0, 0)` under B, or gives it a fresh number under A. The issue says "create the marker table as `enable` does". `enable` keeps an existing row (`insert or ignore`), which breaks I3 for a store file used before (section 3.2).
3. **A failed bind keeps the store's ownership until main's database file no longer lists it.** The issue says to release it at once, which breaks I3 and I4 (section 3.3).
4. **Membership changes go through the page's `member_op`, applied when the commit's window closes** (section 4.1). This needs a page-layout bump (`snap_layout`). It is not a storage-format change.
5. **Stale-listed stores after a crash** (section 9.3). Ownership is lock-only, so once every handle of a set is gone, another set can claim a store that main's database file still lists. This predates #295. The opener tolerance proposed in 9.3 is implemented (section 11.4).
6. **Openers list stores through main's WAL, and bind step 6 has no checkpoint: chosen (2026-12-05)** (sections 11.2 and 11.6). The pending key stays.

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
- **Ownership:** `-cwal-own` under `-cwal-mgate` (`acquireMember`). The file records the set's identity, and holders keep a shared `flock`. When no handle holds the lock, the file names the set that claimed the store last. A bind claims such a store unless the set it names still lists it (section 9.5, #716). An opener or a refresh reads the record first and claims a store that names another set only by the rules of section 9.4 (#710).
- **Retained list:** a store whose ownership a handle keeps after detaching it, stored as `(slot, file, removing commit)`. See section 4.7.

## 3. The counterexample and the two related defects

### 3.1 Unbind step 3 (issue comment, 2026-12-04)

**Rule as written.** The removal commit is main-only. It deletes the row and sets main's marker mask to `mask & ~bit(S)`.

**Failure.** Take a set {main, S, T}. A transaction writes S and T, so T's marker is `(n, {S, T})`. Unbind S. If a writer then dies before a clean close, the next opener runs `recover` with `present = {main, T}`, and one of two refusals follows:
- T's marker names S, which is no longer present: `marker outside its member set`;
- if main also holds `n`, main's mask was edited and T's was not: `markers disagree`.

The opener finds neither the old set nor the new one, which breaks I3. A set of main plus one store is not affected.

`prototypes/cwal/model.py --model membership` reproduces it as variant `issue` in the `unbind` and `rebind` scenarios. So does the marker-only script from the issue comment.

**Fix B (chosen).** The removal commit becomes a marker-writing commit over main plus every present member whose current marker names S. It deletes S's row in main, and `writeMarkers` gives each file it writes the commit's own marker `(n, mask)`. The mask is the written set, which excludes S (section 4.5). No marker of a present member then names S, and `recover` keeps all its checks.
- Main is always written, so main's marker is replaced even when no store names S.
- Cost: the removal commit also writes one row in each store whose last cross-file commit included S.
- Under multi-writer, "whose marker names S" must be read under reservations that stop a writer from adding a marker naming S. The removal already holds `R[S]` exclusive (the multi-writer amendment), and any commit that names S writes S, so it needs `R[S]`. Reading the markers after taking `R[S]` is therefore enough. The other members are reserved only for the rows the commit writes.

**Fix A.** Recovery ignores marker bits of non-members: it uses `mask & present` in all three checks. Unbind leaves the markers alone. The removal commit stays main-only.
- A later bind that reuses the slot must give the new store a **fresh marker number**, greater than any number used before, when it prepares the store.
- The model's `A-reset` variant shows why. If prepare resets the marker to `(0, 0)` instead, a torn activation leaves the new store at `(0, 0)` while an older marker on main or T still names the slot. Recovery reads that as the new store lacking the older commit, and rolls the commit back on the other members. That loses an acknowledged commit (`acknowledged t1 rolled back on f2`), which breaks I1.
- The fresh number must exceed every marker number held by a present member. The page counter `snap.ctr` gives that: writeMarkers takes numbers from it, and an alone opener seeds it with the largest marker it read (`cwal.zig`, around line 2791). Prepare would take one number from it and write `(n, bit(s))`.
- A also weakens a check that #314 relies on to detect a member missing from the member list. A torn commit whose missing member was dropped from `present` by mistake would then be accepted silently.

**B was chosen.** It keeps `recover` unchanged, so the #314 model, torture sections and tests keep their meaning. Its cost is confined to unbind.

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

The implementation has no key checkpoint (section 11.6). The undo now follows a failure between the key and the activation's commit, for example the activation's checks refusing the store. An autocheckpoint can copy the key commit into main's database file before the undo commit, so the same rule applies.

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
| 6 | **Pending key:** a main-only declared commit writes the key. No checkpoint follows: an opener reads the key through main's WAL (4.8), and other handles read it through SQL. The reviewed design ran a FULL checkpoint of main here and undid the bind with `Busy` if it timed out. That checkpoint was dropped (section 11.6). | `bind-pending` |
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

**The store file is not there when the unbind has to be finished (#730).** On a replicating set, `cwal_pending_unbind` lists the store until its file has the plain layout again. The key holds one store. A store that is missing, damaged or read-only keeps the key, the open goes on without it, and an unbind, or a bind or split at that path, is refused with the store's name. The key is given up only for a deleted store: its folder can be read, and has neither the file nor a WAL of either layout (`-zwal`, `-wal`). Every other result, such as no permission or an I/O error, counts as "still there". `-prep/` and `-repl/` belong to main and say nothing about a store.

**Limit: a store at the root of a mount that is away.** The mount point is then an empty folder, so the store counts as deleted, and the next unbind replaces its key. The path is all that the key has, so telling the two apart would need a format change. When the store comes back, its header is still protected:

| Its `-zwal` | Bind to the same database | Bind to another database | Open by itself, `zova salvage` |
|---|---|---|---|
| no frames | works, and an unbind then finishes it with every commit | `BoundStoreInvalid`, names the store | `NotZovaDatabase` |
| commits | `BoundStoreInvalid`, says that it was this database's store and names the `-zwal`; nothing is changed | `BoundStoreInvalid`, names the store | `NotZovaDatabase` |

The commits are all in the two files, but no command reads them today.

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

1. `readMembers` reads the rows **and the pending key** from main's database file through `immutable=1`. A pending slot is a **candidate**: the opener claims and attaches it like a member. An alone opener also adds the stores whose rows or key main's WAL holds (`addWalListed`, section 11.2), so a key not yet checkpointed makes its store a candidate too.
2. An alone opener rebuilds the page with `present` = rows plus candidates and `generation = 0`. It runs `recover` over the attached members, then marks the set open. A non-alone opener takes `conn.generation` from the page.
3. **Reconcile** runs after the open. SQL now sees main's WAL as well. A writer opener reconciles under the gate. A reader opener only adjusts its own attachments.
   - For a candidate:
     - if its row exists, it is a member; a writer opener makes its slot active (4.9);
     - if the key is still present, the bind never activated. A writer opener deletes the key in a main-only commit, removes the slot from `present` with `generation += 1`, detaches it, and retains its ownership until that commit is in main's database file;
     - if neither exists (the undo committed but was not checkpointed), it is treated as a stale slot.
   - A listed member whose row is gone (the removal committed but main's database file is stale) is a stale slot. The writer opener clears it from `present` with `generation += 1`, then detaches and retains it. A reader opener detaches it and releases its shared lock.
4. Bind step 3 runs the same reconcile, so an abandoned key from a crashed bind cannot block the next bind.

Candidates are attached before `recover` because a crash inside the activation window leaves the activation's frames in S's WAL. Recovery needs S's marker to decide them. Prepare left S's WAL empty and its marker at `(0, 0)`, so any frame recovery finds in S belongs to the activation or a later commit.

### 4.9 Reads outside a cut (#644)

While a handle opens, or attaches a store bound since, SQLite reads the files one by one and outside any cut. Such a read can see a commit whose writer died or failed half-way through its publication, and that is rolled back afterwards. The rules above assumed that what an opener reads in main is final. Two defects followed, both in 2.0.0-alpha.1:

- **A lost write.** An opener that read the rows of a dead bind, split or unbind changed the page's slots to match. After the rollback, the slots and the rows disagreed, and an open handle's writes went to main's tables instead of the store's, or the other way round.
- **A wrong table.** SQLite cached the dead commit's schema. The next schema change takes the same cookie value again, so SQLite did not notice, and used a table's old root page, which may be another table's.

The rules:

1. **Resolve first.** A writer's open, under the gate, finishes or rolls back an unresolved commit on main before it reads the list (`settleMain`). A dead commit on a store alone does not matter here, since the list is main's; rule 6 and the next begin cover the store. It waits for a live one, up to the busy timeout. If that commit is still in progress then, the open does not fail: it reconciles nothing and only refreshes its own attachments, as it does when another handle holds the gate. That is safe. A bind, split or unbind holds the gate until it ends, and this open has the gate, so a live commit cannot be changing the list. The list and the slots are read together at a cut (rule 2), and no slot is changed, so nothing has to be undone if the writer dies later: the next begin settles its commit and lists again if the members changed. Slots an earlier version left wrong wait for a later writer's open. An open does not wait for a transaction that has no commit in progress. A snapshot alone is not enough: a dead bind that recovery then keeps is still only a pending key in the old list, and the reconcile would remove the store.
2. **The list is read at a cut.** `listMembers` reads main at a cut, like any read (a handle that cannot write the -shm has no wal-index header to open a snapshot from, #296), and takes the page's slots under the cut's `seq`, so the two belong together. It serves the reconcile and every refresh. A standby's reader does the same (#651): before, a reader beside an applier that died while it committed a bind or an unbind followed the dead commit's list, and its open failed. It then takes each store's file from the standby's map at the applied envelope. That envelope can be newer than the cut, but then a member change has moved the generation too, and the refresh lists again. The applier takes its list from the map alone and reads no row of main's.
3. **A reader never changes the slots.** Its open only refreshes its own attachments.
4. **A row routes, the slot does not.** A store is active for a handle when the list has its row, even while the page still has the slot pending: a reader may not activate it, and must still read it. With only the pending key it is attached and not routed to, whatever the page says.
5. **A row without a slot is an error.** Once a handle is open, a refresh that finds one fails with `CommitSetNeedsRepair`, and so does every begin after it, instead of using main's own tables for the store's data.
6. **Schemas are loaded at a cut.** A read outside a cut sets `schemas_raw`, unless its member has neither an open window nor a fence once SQLite holds the read mark (`readsFinal`). Such a read sees only commits that stay: a commit opens its window before it publishes, a rollback puts the header back before it closes the window, and SQLite starts the read again if the header changed before it had the mark. So an open or a refresh reloads only beside an unfinished commit. The next read or optimistic transaction has every member at one cut: before its first statement it drops every schema and loads them again there (`reloadSchemas`). The caller's `writable_schema` is kept. In the steady state nothing sets the flag.

   A declared transaction has only the members it declared, and a write statement in autocommit mode has no cut. For these two, `settleSchemas` runs a short read that reloads the schemas, and then they begin again. It runs only after their own begin found no fence and no needed rebuild: a recovery, and its refusal, come first as they did before. It also runs before they open a transaction, so a caller's rollback hook does not run. The write statement was prepared before the reload, so it is prepared again on the reloaded schemas before it runs: SQLite preparing it once more after that means that it loaded a schema itself, and sets the flag. `VACUUM` and `VACUUM INTO` copy each table from its cached root page, so they reload first as well.

   That short read ends before the begin it serves, and another writer can change a schema in between. That is safe: the schemas loaded at the cut come from commits that were kept, every later commit follows those, and a schema change raises the cookie. So the cookie in the begin's snapshot differs from the cached one, and SQLite loads the schema again inside that snapshot. A commit that dies in between can still be read by a begin whose attempt then fails; an attempt that failed after it loaded a schema sets the flag again.
7. **A failed read is tried again**, at most six times in about 60 ms: one that meets the rollback itself can find a header whose frames are already cut. `SQLITE_BUSY`, `SQLITE_LOCKED` and no memory are not retried, and an error that stays is reported.

Repair, by a writer's open, of slots an earlier version left wrong while other handles keep the set open (the page is rebuilt when the last one closes):

| State | Repair |
|---|---|
| slot, neither row nor key | the slot is removed; the file is left alone (4.8) |
| row, no slot | the slot is added again from the row, if the file is there |

Neither deletes a row.

**A 2.0.0-alpha.1 handle in the same set.** Rules 4 and 5 protect the handles of this version from slots an alpha.1 handle changed after it read a dead commit: they follow the rows, or fail. They do not protect the alpha.1 handle: its own writes can still go to the wrong file, and it can still use a wrong table. The slots it changed stay wrong until a writer of this version opens, or every handle closes.

## 5. Crash points and what an opener finds

A crash here means every handle of the set dies: the page is lost, the locks are released, and the files are as written. A partial crash, where one handle dies and others live, is handled by #314's death check and fence recovery. The membership effect follows the kept or dropped decision (section 4.1).

### 5.1 Bind (and split, createStore)

| Crash after | Main's database file | Main's WAL | S | Opener finds |
|---|---|---|---|---|
| gate (2), reconcile (3) | old | old | untouched | old set |
| prepare (5) | old | old | WAL empty, marker reset, not listed | old set; S is free |
| key committed (6), not checkpointed | no key | key | as prepared | S is a candidate (from main's WAL) and is attached; no marker to decide; the key is still in SQL, so the reconcile drops S: old set |
| key checkpointed (6, by an autocheckpoint) | key | key | as prepared | as the line above |
| grow (7) | key or no key | key | as prepared | as the line above: the page is rebuilt, so the grow is lost |
| inside the activation window (8) | key or no key | activation partial or complete | activation frames possibly partial | candidate attached (from main's file or WAL); `recover` decides the activation from markers on {main, S}: torn → rolled back → old set (the reconcile drops S); complete → row present → new set |
| activation committed (8) | key or no key | activation | activation | new set (row present; the key is gone in SQL) |
| checkpoint (9) | row | — | — | new set |
| undo: key deleted, not checkpointed (4.6) | key or no key | no key | as prepared | if main's file lists the key, candidate attached; neither row nor key in SQL → stale slot → dropped: old set |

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
    - candidates are attached from the pending key. An opener reads it from main's database file or, through `addWalListed`, from main's WAL. Another live handle reads it at its next begin or in fence recovery (step 7);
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
- Bind steps 5 and 6 run without `R[S]` (S is not attached yet) and with only a main-only commit.
- A writer that dies inside a membership commit's window is handled by #314's death check and fence recovery. The `member_op` is applied only when the commit is kept (4.1). Fence recovery of a dead activation needs S attached on the recovering handle, which is why step 7 grows `present` before activation.

## 9. Model

### 9.1 What it covers

`Membership` in `prototypes/cwal/model.py` has these actors:
- **W1** runs a script of bind, split or unbind steps. A bind's activation can fail after the key, which undoes the bind (3.3);
- **W2** runs optimistic transactions over the members it has attached, refreshing at begin;
- a reader **R** takes cuts;
- a **foreign set** claims store x whenever no handle of this set holds it;
- **autocheckpoints** copy main's WAL into its database file, never past R's snapshot.

A crash can happen at any step. The opener then:
- lists the stores main's database file names and those main's WAL names (`addWalListed`), skipping one another set owns;
- runs a port of `Conn.recover` over the files it attached (masking non-member bits in variant A);
- applies the opener rule;
- checks I1 to I5 and the durability of acknowledged commits.

Scenarios:
- `grow`: main alone, then a bind;
- `bind`: main and T, then a bind;
- `split`;
- `unbind`: main, S and T, then unbind S;
- `rebind`: unbind S, then bind into the same slot;
- `shrink`: main and S, then unbind S, which leaves main alone. Later commits over main alone open no window (#294's skip), and R may still hold a cut over both files from before the unbind.

In `grow`, `bind` and `split`, the store file was in another set before, with a stale marker.

Variants:
- `issue`: the issue text;
- `issue+reset`: the issue text, plus the marker reset (3.2) and undo retention (3.3);
- `B`, `A`, `A-reset`: section 3.1.

### 9.2 Results

From `python3 prototypes/cwal/model.py --model membership`, at 2 OCC transactions and 2 reads, rerun on 2026-12-05 for the protocol without the key checkpoint (11.6); the variant verdicts did not change. B and A were also run at 3 and 3. The largest of those runs was `A rebind`: 762,062 states in 38 s.

| Variant | grow | bind | split | unbind | rebind | shrink |
|---|---|---|---|---|---|---|
| **B** | ok | ok | ok | ok | ok | ok |
| **A** | ok | ok | ok | ok | ok | ok |
| issue | stale marker refused | stale marker refused | stale marker refused | `markers disagree` | `markers disagree` | `markers disagree` |
| issue+reset | ok | ok | ok | `markers disagree` | `markers disagree` | `markers disagree` |
| A-reset | ok | ok | ok | ok | acknowledged commit rolled back | ok |

`shrink` (added 2026-12-05 for #294): in the B run, W2 commits over main
alone without a window in 259 transitions, 34 of them while R is inside a
read whose cut has S attached, 12 of those with S's frames in the cut. No
invariant breaks. `scripts/probe_shrink.py` in the #295 results folder
counts these transitions.

Mutations under B. Each is caught in at least one scenario, and the run exits non-zero otherwise.

| Mutation | Caught in | Violation |
|---|---|---|
| `no-wal-listing` | grow, bind, split, rebind | recovery refused: the activation's marker names S, which the opener did not list |
| `generation-outside-window` | grow, bind, split, rebind | I2: the reader sees the row without S attached |
| `own-release-early` | unbind, rebind, shrink | opener lists S, which another set owns |
| `undo-release-early` | grow, bind, split, rebind | main's file, or main after recovery, lists S, which another set owns |
| `no-prepare-truncate` | grow, bind, split | stale marker refused |
| `occ-no-generation-check` | unbind, rebind, shrink | I5: W2 commits on a removed member |

The issue lists four mutations. The model has three of them. The fourth, skipping the pending key, needs a handle that stays alive while another dies, which this model does not have: the Zig suite checks it (11.6). The model adds `no-wal-listing`, the undo retention (3.3) and #315's check.

### 9.3 Limits

These are the model's limits and the open item they hide:
- **One commit window at a time.** Disjoint concurrent windows and their fences are covered by the `protocol` model and by #314's torture sections, not here.
- **A crash kills every handle and ends the run.** Partial death and fence recovery of a dead membership commit are covered by #314's model and torture, not by this model. The `member_op` rule needs its own torture section (`bind` and `unbind` with a writer killed inside the window).
- **No power loss.** Durability ordering is the `protocol` model's job.
- **The foreign set does not act between the crash and the reopen.** In real use, after every handle of the set is gone, ownership is free (lock-only, `acquireMember`). Another set can claim a store that this set's database file still lists:
  - a removal committed but not checkpointed;
  - an undo not yet checkpointed;
  - or a current member while the set is closed, which predates #295.

  The opener then fails with `MemberOwned`. Fix, implemented (section 11.4): when the claim fails for a listed store, open without it and check SQL after the open. If the row is gone (stale) or the key is gone (an abandoned candidate), continue. Otherwise fail with `MemberOwned`. Under B this is safe, because no present marker names a removed slot.
- **W2's own snapshot does not block checkpoints.** Only R's snapshot does.
- **Split** is modelled as a bind whose activation also moves the data.
- **`no-prepare-truncate`** merges the WAL truncate and the marker reset into one step at this level of abstraction.

### 9.4 The owner record decides who may claim (#710)

Ownership was lock-only until #710: whoever found the lock free claimed the store and overwrote the record. A bind that died left its key, another database bound the store and closed, and the first database's next open claimed the store, "recovered" it and undid "its" bind: the second database lost its commits, or its store. The list from main's database file has the same effect after an unbind that was not checkpointed.

**The bind writes the record durably.** `claimMember` takes the lock exclusively and changes nothing. Once the store passed the identity check, `recordClaim` writes the record, syncs it, syncs the directory, and only then shares the lock; all of that comes before the bind changes the store and before the pending key (test point `bind-recorded`). So a refused bind leaves the record as it was, and a key that survived a power loss never belongs to a bind whose record did not. An open rewrites the record without a sync, as before: it names the set the file already belonged to.

**Every other claim reads the record first**, under `-cwal-mgate`, before it writes (`mayTake`). It counts as this set's when it names main's path, a path that is the same file, or main's inode after a rename. Otherwise:

| Listed by | Record names a database that exists | Record's database is gone |
|---|---|---|
| Pending key | Left alone. A writer deletes the key and nothing else. | Decided by the store, read without changing it. Marker number not 0 and no WAL frames: another set committed since; left alone. No frames, marker 0, and plain or never bound: claimed, and the bind is undone. Otherwise the open fails with `CommitSetNeedsRepair`, names the store and changes nothing. |
| Row in main's database file | Decided by main's current list, with its WAL | the same |
| Row in main's current list | Claimed if the store's `bound_set_id` is the row's (a copy of the database, or a bind elsewhere that was refused after its record). Otherwise `MemberOwned`. | the same |

A store with no record is claimed, except that a pending key still leaves a store alone whose marker shows another set's commit.

**An activation that only main's WAL has, of a store another set took**, is dropped by recovery like a torn commit: the store lost its part to the later bind's checkpoint, or never had it. That needs a set without replication; on a replicating set the store is protected by then, so no other set can bind it, and the commit may be archived. Fence recovery of a surviving handle does the same.

**A torn unbind.** The unbind writes main and every store whose marker names the store it removes, so it can be torn when such a store exists. Main's WAL then ends in a list without the removed store, while an older commit that recovery keeps still names it. Another set can have bound the store since: nobody held it, and a set without replication does not protect it. So `recover` does not judge by that list. When a commit names a store the open lacks and main's newest commit has just been found torn, with every check of the rollback passed, it drops the torn commits found so far and lists and checks the members again (`recoverOnce`). The second list comes from commits that recovery keeps. It has the store, which is then claimed by the rules above, or the open is refused with `MemberOwned` and the store's name. A refusal after that has already dropped the set's own torn commit, and nothing else. On a replicating set the store stays protected until the unbind is final, so another database's bind is refused with `BoundStoreInvalid`.

**A protected store that nothing lists** (the database was moved together with the store, or an earlier version disabled replication after a dead bind, #707) is given the plain layout by the next bind of it, if its record names this database, or if the record's database is gone and the store has marker 0, no frames and no `bound_set_id`. A store that was bound before keeps its `bound_set_id` after an unbind; if its database is gone too, the bind is refused with `BoundStoreInvalid`.

A relocation (`relocateStores`) claims the stores the caller names without this check: it compares the bindings itself and reports a store that is not this set's.

### 9.5 A bind of a store that another set lists (#716)

Until #716 the later bind won. `prepareStore` puts the store's marker back to 0 before the pending key. If the bind then died or failed, the store kept the first set's binding with marker 0, and the first set's recovery took its newest commit for a torn one: it dropped main's part of an acknowledged commit, or refused the set.

**The bind asks first** (`refuseListedStore`), after `claimMember` and before it changes anything, the ownership record included. The record names the set that claimed the store last. If that database exists at its path, the bind reads its current list, WAL included, through a connection that changes no file, under that set's open/close gate (`cwal.Visit`). A row with the store's `bound_set_id` whose file is this one, or is missing, refuses the bind with `MemberOwned`. If no row lists it, no handle has the set open and the newest commit of main did not reach every other store it names, a rollback could bring the store back (section 9.4, torn unbind): refused too, and the message says to open that database once. No record, or a record whose database is gone: the bind goes ahead, so a moved database, or one on a disk that is not mounted, is not protected.

**Recovery of a store that an earlier release reset** (`markerReset`). A marker was reset by such a bind if its number is 0, the store's `bound_set_id` is the one of main's row, and the store's record names another set. Then:
- **The set was closed cleanly:** the sidecar's clean-close flag is set and every other member has its recorded stamp and no WAL frames. No commit is torn, so `restoreReset` gives the store the newest marker that names it back and writes the record. It does so before `recoverAlone` clears the flag, so a death in between leaves the next open the same evidence (test points `recover-restore-marker` and `recover-marker-restored`).
- **Otherwise** the open fails with `CommitSetNeedsRepair`, names the store and changes nothing. The store can have held a torn commit that no other member has. The bind checkpointed it into the store's file and removed the only marker that showed it, so a whole older commit in main proves nothing.

Without the foreign record nothing changes: marker 0 with this set's own record is what a torn first commit or a lost WAL leaves. So that a second open still sees the foreign record, a claim during an open keeps it until recovery succeeded (`Conn.unrecorded`, `recordRecovered`).

**Salvage** opens a set refused with `MemberOwned` too, if a listed store is bound to another set. It leaves that store out and names it. It reads main and the stores through the CWAL VFS, because a dead bind of a replicating set can leave the store protected. A protected main is refused as before.

## 10. Tests and torture (unchanged from the issue, plus)

- The issue's pause points, with crash-at-each-point tests checking I3 on reopen and `check --deep`.
- A test per defect in section 3:
  - unbind S from {main, S, T} after a commit over S and T, kill a writer, reopen;
  - bind a store file that was in another set before;
  - a bind undone after its key (the activation refuses the store) with a reader pinning main at the key, then another set's claim.
- Multi-writer: a second handle's OCC write to S across an unbind fails with `Conflict` (#315's test already covers the commit check). A declared write waits for the removal. `ObjectWriter.finish` on another handle (section 7).
- Torture sections `bind`, `unbind` and `split` with two or more writers, a writer killed inside a membership window, and power loss.

## 11. Implementation (2026-12-05)

The implementation follows sections 4 to 8 with fix B. Code:
- `src/cwal/cwal.zig`: page `member_op` (layout 5), `refreshMembers`, attach and detach, retention, the opener, `checkpointPolled`;
- `src/database/cwal_set.zig`: the resolver, the reconcile, prepare, the pending key, grow, undo and `finishUnbind`;
- `src/zova.zig`: `bindStoreCwal` (bind and split) and `unbindStoreCwal`, with the pause points of 4.3 and 4.5;
- `src/database_cwal_membership_tests.zig`: the test suite (`zig build test-cwal-membership`);
- `src/test_cwal_membership_driver.zig`: the process driver behind the torture sections `bind`, `unbind`, `split` and `churn` in `prototypes/cwal/torture.py`.

No storage-format, package, ABI or SQLite version changed. The page layout went from 4 to 5 (decision 4).

### 11.1 Differences from the design

- **There is no `createStore`.** Section 4.4's `createStore` does not exist in Zova. `splitStore` creates its store file in step 5, and bind claims an existing file.
- **The removal commit reserves every present member exclusively**, not only main, S and the stores whose markers name S. Which stores those are is only known after reading their markers, and the reservations are declared at begin. The commit still writes its marker only into main and those stores (`setMarkerExtra`).
- **The activation declares every present member as read.** Its checks compare the new store's identity with the stores already bound.
- **The candidate set is a `pending` mask on the handle.** A candidate is attached like a member and counted in `present` until the reconcile decides it.
- **Retention is per file.** Each retained ownership records main's WAL header after the commit that stopped listing the store. It is released once main's WAL has been backfilled past that header (`nBackfill`) or restarted.
- **`attachMember` runs with `conn.internal` set.** The authorizer refuses `ATTACH`, `DETACH` and pragmas from user SQL.
- **Step 6 has no checkpoint** (section 11.6).

### 11.2 Finding: an opener after a torn checkpoint of main

The crash sweep found that a crash inside main's FULL checkpoint after an activation leaves main's database file torn: part old pages, part new. The immutable read of 4.8 can then miss the row of an activation that main's WAL holds in full. The opener does not attach S, and S's marker goes unread.

Fix (`addWalListed`): an alone opener also reads main's store listing through SQLite, which sees main's WAL, and adds every listed store its member list lacks. The checkpoint held `R[main]` exclusively, so no commit window was open on main and main's WAL holds complete commits only. An extra member takes no part in a decision unless a marker names it. A store that does not exist is skipped, and so is one another set owns (11.4). If the file listing itself is `Corrupt`, the opener falls back to main alone and lets `addWalListed` supply the stores.

Consequence: main's WAL now lists the pending key and the row to the opener, so an opener no longer needs step 6's FULL checkpoint to find S. The maintainer chose to keep `addWalListed` and drop that checkpoint (11.6).

### 11.3 Finding: a membership checkpoint stalled an optimistic writer

The `churn` torture section stalled for the whole busy timeout. The FULL checkpoint of main in `finishUnbind` held `R[main]` exclusively and waited in SQLite's busy handler for a reader. That reader was an optimistic writer whose snapshot predated the unbind. It waited for `R[main]` in `acquireFirst` to validate, so neither could proceed.

Fix (`checkpointPolled`): membership checkpoints (main's FULL checkpoint and S's TRUNCATE) set SQLite's busy timeout to 0 for each attempt. Between attempts they release `R[m]` and sleep 0.5 to 1.5 ms, up to the handle's busy timeout. The test "an unbind's checkpoint does not stall an optimistic writer whose read predates the unbind" fails without the fix: both sides wait the full 3 s timeout. With the fix the writer gets `Conflict` in milliseconds.

### 11.4 Section 9.3: stale-listed stores, implemented

- `acquireMembers` skips a listed store (never main) whose claim fails with `MemberOwned`, and records its slot in `owned_elsewhere`. `addWalListed` does the same.
- `recover` refuses with `MemberOwned` when a marker's mask names such a slot.
- After the open, `reconcileOpen` resolves the listing through SQL (with main's WAL). If a skipped slot is still listed by row or key, the open fails with `MemberOwned`.

Test: "section 9.3: a store main's file still lists but another set claimed after a crash blocks the open only while main lists it". It kills an unbind after its removal commit, and the open succeeds. It kills an unbind at its gate and a bind after its pending key, and the open fails with `MemberOwned`.

### 11.5 Behaviour of optimistic writers across an unbind

An open optimistic write holds `R` on the member it wrote, so an unbind waits for it. An optimistic transaction begun before the unbind gets `Conflict` at commit (#315's generation check). A declared write waits for the removal commit, then routes by the new membership. An `ObjectWriter` on another handle fails at `finish` with `BoundStoreNotFound` once its store is unbound (section 7's known limitation, now tested).

### 11.6 Decision on 11.2: the pending key without its checkpoint

The maintainer kept `addWalListed` and dropped step 6's FULL checkpoint of main (2026-12-05). No storage-format, package, ABI or SQLite version changed.

The key and its checkpoint carried different guarantees:

| Guarantee | Depends on |
|---|---|
| The binder's own grow (step 7) attaches S: the resolver lists S from the key. | the key |
| Another live handle attaches S before the activation, at its next begin or in fence recovery. If the binder dies inside the activation window before main's frames are published, only the key lists S, and recovery of the fence needs S. | the key |
| An opener after a crash lists S as a candidate while the activation is not yet in main's database file, so `recover` reads S's marker. | the key, read through main's WAL by `addWalListed`. It used to be the checkpoint, which put the key in main's database file. |
| An abandoned bind is cleaned up: the reconcile finds the key and drops S. | the key |
| The store stays owned while main's database file lists it, after an undo or an unbind. | retention (4.7). The checkpoint guarantees nothing here: an autocheckpoint can copy the key at any time. |

So the key is needed and stays. The checkpoint guaranteed only the opener's listing, which `addWalListed` now provides, and step 6 no longer waits for readers.

Mutations and tests:
- `skip-pending-key`: handles that do not hold the gate ignore the key. The binder and openers hold the gate, so the mutation leaves them alone, and it hits only the live use. Skipping the key's write breaks the binder's own grow (`BoundStoreInvalid`) on every bind.
  - Test: "a live handle recovers a bind killed inside its activation window; mutation skip-pending-key is caught". Handle `b` keeps the set open. A forked process binds and is killed at main's WAL sync inside the activation (probe `commit-sync-first`), so main's frames are written but unpublished. `b` then writes main, which the dead commit fenced. Without the mutation, `b` attaches S from the key and recovers. With it, recovery fails (`SqliteError`).
- `no-wal-listing`: an alone opener lists stores from main's database file only, as before 11.2.
  - Test: "mutation no-wal-listing: a crashed bind is caught". The crash sweep over a bind reports 41 crash points where the open fails with `CommitSetNeedsRepair`.
  - Model: caught in `grow`, `bind`, `split` and `rebind` (9.2).
- The section 3.3 test now undoes the bind after the key, with no checkpoint failure: it binds a graph store as a vector store, so the activation's validation refuses it. Reader `r2` pins main at the key.

### 11.7 Finding: an undo after the grow released the store too early

The reworked 3.3 test failed without any mutation: another set took the store while main's database file listed it.

Cause: `undoBind` shrank the page (`changeMembers(.remove)`) before its key-deleting commit. That commit's begin refreshed the members, saw S gone from the page, and detached S. The detach recorded main's WAL header from before the undo commit as S's retention point. A checkpoint up to reader `r2`'s snapshot (the key) then passed that point and released S, while main's database file still held the key. Before 11.6 this path was not tested: the old 3.3 test failed the bind at the key checkpoint, before the grow.

Fix: `undoBind` shrinks the page only after the undo commit, so S's retention point is that commit (4.6, step 3). The test passes. The mutation `undo-release-early` now applies in `undoBind`, for an attached store and for one only claimed. The 3.3 test catches it on the attached path.

### 11.8 Evidence

`prototypes/cwal/results/2026-12-05-295-live-membership/MANIFEST.md` lists each log and the claim it backs. The logs cover:
- the Zig CWAL, core and C ABI suites;
- the membership model and the `shrink` probe;
- the torture sections `bind`, `unbind`, `split` and `churn` at 4 and 30 files, where each reopen runs `zova check --deep`;
- the Rust binding suite;
- the C ABI case and the commit-protocol tests in Go, Python and JavaScript, which bind, unbind and split on a CWAL set while a read-only handle is open.

### 11.9 Open items

- **Pre-existing, not #295:** a raw SQL `BEGIN` on a read-only CWAL handle goes straight to SQLite (`beginStatementWrite` returns early for non-writers). It takes no coordinated snapshot across members, and readers can see torn cross-file state. `Database.begin` is not affected. The membership driver uses `Database.begin` for its reads.
