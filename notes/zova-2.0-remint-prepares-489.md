# Re-minting the replication history over outstanding prepares (#489)

Status: design for the maintainer's approval. No engine code yet.
Base: main at 0150450.

Scope (2026-12-18 scope freeze on #307): #489 is in 2.0 and lands before
the final Gate S run (#370), with its own kill and power-loss sweeps.

## Summary

Re-mint today refuses at once (`Misuse`) while any prepared transaction is
outstanding. This note proposes to let it run, by moving each outstanding
prepare file through **incarnation 0** and then into the new history:

1. Verify every outstanding prepare file against the old incarnations, which
   are still in `<main>-repl/state`.
2. Restamp each file to its stores' identities at incarnation 0.
3. Only then replace the state with the new history (new incarnations).
4. Translate the files from incarnation 0 to the new identities. This is
   the #416 D6 translation that enable already uses, unchanged.

The old incarnations are never needed after step 2. So the design adds **no
new stored bytes and no new file**. The only storage effect is that re-mint
rewrites two existing fields of a ZPREP v1 sidecar (the member store
identities and the CRC), as D6 already does for enable. That extends an
approved exception, so it is put to the maintainer as decision M2.

A crash at any step is recovered by the existing writer-open translation
(`translatePrepares`). It always moves every file to the identities of the
state file as it is on disk:
- before the new state is durable, back to the old incarnations;
- after it, forward to the new ones.

Every hold stays, no prepare is discarded, and no resolver, cut or export
ever acts on a file whose identities are not the set's current ones.

## 1. The problem precisely

### 1.1 Identities and where they are stored

| Identity | Where it is authoritative | What re-mint does to it today |
|---|---|---|
| History id (16 B) | node state `ZNODE` v1 `current` (and `base`); `<main>-repl/state` slot bytes 24–39; main's `_zova_meta history_id` after adoption | Step 2 mints a new `current`; step 3 stores it in the state file |
| Member incarnation (u64, per slot) | `<main>-repl/state`, member record `s`, bytes `header_len + s·member_len + 8 .. +16` (`repl_state.Member.incarnation`) | Step 3: `Source.restart` stores a state with every member absent (incarnation 0). `replStart` → `startMembers` then stores a fresh random nonzero incarnation per member |
| Store id (32 B) | each store's `_zova_meta store_id` | unchanged |
| Store identity (16 B) | **derived**: `storeIdentity(store_id, incarnation)` = BLAKE3 `derive_key("zova ZPREP v1 store identity", store_id ‖ u64le incarnation)[0..16]` (`src/cwal/cwal.zig` `storeIdentity`) | changes for every member whose incarnation changes |
| Base identity (per write member) | ZPREP member record (page count, freelist trunk and count, schema cookie, base hash) | unchanged; base hashing (D1) normalizes the 12 history-dependent header bytes |
| Installation identity | ZPREP header 56–79; node state | unchanged |
| Slot map incarnation | envelopes (`replication_map.Record.incarnation`), standby apply record | new history: new values; old standbys must bootstrap again |

### 1.2 Where a prepare stores the old identities

- **Source, live sidecar** `<main>-prep/<xid>.zprep` (ZPREP v1): one 64-byte
  record per write member after the 96-byte header. The store identity is at
  record bytes 16–31, and the CRC-32C over the body is in the last 4 bytes
  (`restampSidecar`). Main (slot 0) records the zero sentinel and is not
  affected.
- **Source, retired sidecar** `<main>-prep/<xid>.zprep-retired` (#411): a
  resolved prepare's file, used only for the open set of the old history.
  Re-mint removes them today (`removeRetired`). They are never translated.
- **Source, `-repl` open set** `O` at `durable_k`: xids only, no identities.
  `restart` clears it, and the first cut of the new history rebuilds it from
  the holds.
- **Standby record store** `<main>-standby/prepared/<xid>` (#416 D2): images
  and identities of the old history, verified against the old slot map. A
  re-mint does not touch a standby. Standbys of the old history must
  bootstrap again, as today.
- **Exports and envelopes** carry the file's identities (`checkCutStores`).
  Old-history exports and envelopes are discarded with the old history.

### 1.3 Why re-mint is refused today

After step 3 the state file holds new incarnations. A sidecar written in the
old history then records `storeIdentity(store_id, I_old)`. That is neither
the identity now (`I_new`) nor the one at incarnation 0, so
`sidecarStores` classifies it `.other`, and:
- every resolution fails with `PreparedMemberChanged`;
- the open records a discontinuity;
- `I_old` is gone, so nothing can prove the file is still the prepare's.

The verified translation that #416 D6 added works only because its "old"
identity is at incarnation 0, a constant.

## 2. Where the old incarnations are kept

**In the state file, where they already are.** The rule:

> **R-keep.** `Source.restart` (which replaces every member record) runs only
> after every outstanding unresolved prepare file names its stores at
> incarnation 0. Until then the old incarnations stay in
> `<main>-repl/state`, written by the same synced two-slot store as today.

Once each file names incarnation 0, its verification against the old
incarnations is complete and recorded in the file itself. Incarnation 0 is a
constant, so nothing more needs to be kept.

- **Validation:** the existing two-slot CRC-32C and `decodeSlot` rules.
- **Cleanup:** the existing `restart` replaces the records. Nothing new is
  added or cleaned up.

**New stored bytes:** none. No new file, field, record or version.

**Changed stored bytes:** the ZPREP v1 store-identity fields and CRC of an
outstanding sidecar are rewritten twice per re-mint: to incarnation 0, then
to the new history. Same file, same layout, same atomic replacement
(`writePrepareFile`: temporary file, full sync, rename, directory sync,
parent sync). Decision M2.

### 2.1 Alternative considered: store the old incarnations (not recommended)

Translate directly from `I_old` to `I_new`, which needs a durable copy of the
old incarnations until the last file is translated. The smallest form is a
new file `<main>-repl/remint` with two CRC-32C slots like the state file.
Each slot would hold:
- magic and version;
- the old history id;
- the new history id;
- a 31 × u64 array of old incarnations;
- a 32-bit mask of files still to translate.

It would be created before step 3, removed after the last translation, and
checked at every writer open.

Cons:
- a new stored format (authorization, docs, fixtures, a power-loss matrix of
  its own);
- a new recovery path;
- a third state the open must reconcile.

Pro: one identity check fewer in the window. During the transit, the file
binds the store id but not the incarnation. That is exactly what D6 already
accepts at every writer open of a replicated set, so the transit adds no new
acceptance (3.5).

## 3. The transition

`remintHistory(conn, db)` keeps its checks: writer, replication enabled,
autocommit, and no producer (the producer holds a handle, so `Busy`).

The changes:
- It takes the set with `holdAloneOverPrepares` instead of `holdAlone`, as
  enable does. Every hold stays, and a write of a held member is still
  refused.
- The two `refuseOutstandingPrepares` calls go away.

Each numbered step is durable before the next one starts.

### 3.1 Steps

| # | Step | Durable write | Crash point (new in **bold**) |
|---|---|---|---|
| 0 | **Preflight**, with the set alone, before any write (decision M3). For each hold: state ≠ 2 → `Busy`. Then, in order: a recorded outcome → skip (the sweep releases it); file unreadable (`Io`) → fail; damaged or missing → `PreparedMemberChanged`; `sidecarStores` must be `.current` or `.original` (a file left by an earlier failure, 3.4), then `checkBase` must pass, else `PreparedMemberChanged` naming the xid. Nothing is written. | none | none |
| 1 | Invalidate the history, reason `manual`, unless already invalidated (today's step 1) | state slot | `repl_remint_invalidate` (exists) |
| 2 | **Translate out.** For each outstanding unresolved prepare, under `resolve_xid` and its reservations: re-check the outcome and `sidecarStores` ∈ {current, original}, restamp every member to `storeIdentity(store_id, 0)`, then `writePrepareFile`. A file already at 0 is skipped. | one prepare file at a time | the cell `prep` events of each file; **`repl_remint_out`** after each file |
| 3 | Mint: node state gets a new `current` (today's step 2, unchanged mint rule) | node state | `repl_remint_mint` (exists) |
| 4 | `Source.restart`: a new state with no members, no envelope, no invalidation; then the old segments are removed | state slot | **`repl_remint_restart`** |
| 5 | `startMembers`: new random incarnations, all members in one state store | state slot (synced before step 6, R-sync) | **`repl_remint_start`** |
| 6 | **Translate in**: `translatePrepares`, the D6 translation 0 → identity now, under the gate and each prepare's reservations | one prepare file at a time | cell `prep` events; **`repl_remint_in`** after each file |
| 7 | `removeRetired` (today), then release the set | unlinks | none |

**Safety rules.** Each one gets a mutation (5.4).
- **R-pre:** nothing is written unless every outstanding unresolved prepare
  passes the step 0 checks.
- **R-out-verified:** a member is restamped to 0 only after its recorded
  identity is shown equal to `storeIdentity(store_id_now, I_old)` or already
  to `storeIdentity(store_id_now, 0)`. Never from the store currently in the
  slot alone.
- **R-keep** (section 2): `restart` only after every unresolved file is at 0.
- **R-sync:** a file is translated to an incarnation only once the state slot
  that holds it is durable. `store` already syncs; the existing
  `repl-synced-early` mutation shows why.
- **R-now:** every writer open translates every `.original` file to the
  identities now (existing D6 code) before the handle can resolve, cut or
  export.
- **R-atomic:** each file is replaced whole (temporary file, sync, rename,
  directory syncs). A file never mixes identities of two incarnation sets.
- **R-holds:** no step writes a held member, removes a hold, or deletes a
  live sidecar. Translation never deletes; a resolved file is left to the
  sweep.
- **R-cut:** a cut or export that meets an `.original` file is `Busy`, and
  one that meets an `.other` file records a discontinuity (existing
  `checkCutStores`).

### 3.2 Recovery from a crash at each point

"Open" means the next read-write open: it runs `translatePrepares` before
returning the handle (`src/zova.zig`, after `checkInstallation`). A reader
open translates nothing and cannot resolve, cut or export.

| Crash after / during | Files | State | Node | Next writer open | User-visible |
|---|---|---|---|---|---|
| step 0 | old (`I_old`) | H0 valid | H0 | nothing | nothing changed |
| step 1 (torn slot) | old | H0, valid or invalidated (older slot) | H0 | nothing | as today |
| step 1 | old | H0 invalidated | H0 | nothing | as today: invalidated until re-minted |
| during step 2 | mix of old and 0, possibly a `.tmp` | H0 invalidated | H0 | 0-files are `.original`: translated back to `I_old`; `.tmp` is no vote (existing) | all resolve; re-mint again |
| step 2 | all 0 | H0 invalidated | H0 | all translated back | same |
| step 3 | all 0 | H0 invalidated | H1 | `checkHistoryIdentity` does nothing (already invalidated); adoption as today; files back to `I_old` | same; the next re-mint mints a fresh id (today's rule) |
| step 4 | all 0 | H1, unstarted, no members | H1 | starts the streams (new incarnations), then translates 0 → `I_new` (= enable's step 5–6) | history H1 valid |
| step 5 | all 0 | H1 started | H1 | translates 0 → `I_new` | valid |
| during step 6 | mix of 0 and new | H1 started | H1 | finishes 0 → `I_new` | valid |
| step 6 | all new | H1 | H1 | nothing | old retired files may remain, as today after a crash past step 3 |

**Crash during recovery.** Each file is replaced atomically, and the
direction depends only on the durable state file. A crash inside an open's
`translatePrepares` therefore leaves a mix that the next open finishes, in
the same direction. This converges.

**Power loss.**
- A renamed file whose directory sync was lost comes back as its previous
  version, which is valid in the same way. A torn temporary file is ignored.
- A torn state slot falls back to the older slot. By R-keep and R-sync,
  every file is then valid against that slot's incarnations or at 0:
  - files at 0 are valid in any state;
  - files at `I_new` exist only after the slot that holds `I_new` was
    synced.
- Node state is written as today (temporary file, sync, rename) before
  step 4.

### 3.3 Holds, prepares, mixed identities

- **Holds:**
  - `holdAloneOverPrepares` keeps every hold;
  - the translations write only prepare files;
  - recovery runs under each prepare's own reservations, as D6 does.
- **No prepare is discarded:**
  - a damaged or mismatched file stops the re-mint at step 0;
  - translation only replaces files.
- **No resolver sees mixed identities.** A resolver needs a writer handle.
  - During the call no other handle exists (3.4).
  - After a crash, every writer open makes every file current before it
    returns.
  - A file at 0 or old can then appear again only through a new re-mint,
    which needs the set alone.
  - A resolution therefore always checks a file whose identities match the
    state file it reads.
- **No producer or export sees mixed identities.** From step 1 to step 4 the
  history is invalidated, so cuts and exports fail. From step 4 on, a cut or
  export that meets a file at 0 is `Busy` (R-cut). The first cut of H1
  therefore carries only `I_new` identities, and its open set includes every
  outstanding hold.

### 3.4 Concurrent operations

**During the call.**
- `holdAloneOverPrepares` holds `-alive` exclusively:
  - it returns `Busy` at the start if any other handle or a producer has the
    set open;
  - while it is held, other openers wait at their `-alive` check.
- So no other handle can resolve, forget, prepare or promote during the
  call. Calls on the same handle are serialized (Zig API contract; the C ABI
  handle mutex).
- A hold that is reserved but not installed after the death checks gives
  `Busy` at step 0, before anything changes. This is the same as enable's
  preflight.

**Failure inside the call** (an `Io` or `NoSpace` from a prepare-file or
state write after step 1):
1. `remintHistory` runs `translatePrepares` once, best effort, to make every
   file current again (back while the state is H0, forward once it is H1).
2. If that also fails, the handle owes a translation. Its next
   `resolvePrepared` and `remintHistory` run `translatePrepares` first, and
   return that error (`Io`, `Busy`) with nothing applied until it succeeds
   (decision M6).
3. A resolution on that handle never returns `PreparedMemberChanged` for a
   file that is only untranslated. C6 says that code means corruption.

Other handles opened after the call ended run R-now at their open.

**After a crash.**
- The recovery open translates under the gate and each prepare's
  reservations, as D6 does today.
- A resolver of the same xid on another handle waits for the reservations
  up to the busy timeout, else gets `Busy`. The open then fails with `Busy`
  and can be repeated.
- `forgetPrepared` is `Busy` while held, as today. It never touches a file.

**Promotion.**
- Promotion runs on a standby, which has no `-repl` source state, so
  `remintHistory` there is `Misuse`, as today.
- An old-history standby may still be promoted by an operator. Its records
  verify against the old slot map (D5), so they are unaffected. Running the
  promoted standby while the re-minted source still holds the same prepare
  is the existing dual-primary case: the coordinator must fence the old
  primary (C4).
- #489 adds no new case. Today an operator can already promote while the
  source keeps the prepare.

### 3.5 What the transit through 0 accepts

While a file names incarnation 0, its store identity binds the store id but
not the incarnation. The only code that accepts such a file is the D6
translation (`sidecarStores` `.original`). It already runs at every writer
open of every replication-enabled set, so the set accepts nothing it does
not accept today.

The incarnation is not stored in the store file; it lives in the state file.
So the bound it adds is "same history state", and the re-mint is exactly
what moves that. The base check (store contents) and the installation check
(copies) are unchanged and still run.

## 4. Interactions

| Area | Effect |
|---|---|
| Promotion (#406, #416 D4/D5) | None on the source. Standbys of H0: see 3.4. |
| Standby export and bootstrap (#414, R3) | An export in H1 carries the translated files' `I_new` identities and the H1 slot map. An export that meets a file at 0 is `Busy` (existing). Old exports are dead with H0, as today. |
| Standby import (#416 D3) | Unchanged: `Standby.create` imports the open records of an H1 bootstrap, verified against H1's slot map. |
| Tokens (#364, #418) | A prepare token or resolution token of H0 can no longer be reached. `commitToken()` in H1 covers every prepare outstanding at the re-mint, because the holds are in the first cut's snapshot. This is already the contract: C2 ("use `commitToken()`"), C5 ("on an invalidated history … keep the decision until the history is re-minted, the standbys are bootstrapped from the new history, and each has received a commit token of it") and "a wait that times out is no answer". Only the sentence saying re-mint is refused changes. |
| Retention (#361, #364) | Unchanged: `restart` drops the standby records, segments and retention state of H0. |
| Retired sidecars (#411) | Removed after step 5, as today. Never translated. |
| Main adoption (#402) | Unchanged: the mint rule, invariant H, and adoption at the next open. |
| D6 enable | Shares step 6 code and R-now. Re-mint right after an enable over prepares works: an open finished the 0 → `I_1` translation before the handle existed, and step 0 accepts `.original` in any case. |
| Interrupted D6 + invalidation (#416 acceptance) | Unchanged. Those prepares resolve without a re-mint, and a later re-mint now also works. |
| "Re-mint stopped after either commit" (existing test) | Same semantics at `repl_remint_invalidate` and `repl_remint_mint`, with or without prepares. |
| Members absent in H0 (bound mid-history, incarnation 0) | Their identities are already at 0. Step 2 changes nothing for them, and step 6 translates them. |
| Disable / CWAL disable | Unchanged: refused while prepares are outstanding (`Busy` / `Misuse`). |
| Performance | Only re-mint and the open's existing scan change. No commit, prepare or resolve path changes (G6 and G10 are unaffected). |

## 5. Tests

All engine tests use the D6 fixture (`src/replicated_prepare_reenable_tests.zig`
`Set`, `EnableScenario`) in a new file `src/replicated_prepare_remint_tests.zig`,
added to the replication crash suite.

### 5.1 Regression: the refusal becomes success

- `checkRemintPrepares` (`src/replication_crash_tests.zig`): re-mint with a
  prepare outstanding succeeds.
  - The hold stays throughout.
  - The prepare commits after the re-mint, and then a cut, bootstrap,
    promotion and resolution follow.
- `checkOthersRefuse` (reenable tests): the re-mint line now succeeds; the
  disable and unbind refusals stay.
- `"outstanding prepares: an enabled set without its state file…"`: the
  `Misuse` expectation becomes success, with the detail text removed.
- The bindings' and C ABI remint tests: one case each with an outstanding
  prepare (C ABI, Rust via `cargo nextest`).

### 5.2 Behavior

- 1, 2 and 8 (`max_holds`) outstanding xids; a mix of later commits and
  aborts.
- The motivating case: a history invalidated by copy lag with a prepare
  outstanding, then re-mint, standby bootstrap, promotion, and resolution on
  the promoted node.
- Repeated re-mint H0 → H1 → H2 with the prepares outstanding throughout.
- Enable over prepares, then re-mint before they resolve (0 → `I_1` → `I_2`).
- Promotion chain A → B → C (#416 test), then re-mint on C.
- A member bound mid-history (incarnation 0 in H0).
- Preflight failures change nothing (byte comparison of `-repl`, node state,
  every prepare file; history still valid):
  - member store replaced;
  - base changed;
  - damaged file;
  - missing file;
  - unreadable file (`Io`);
  - reserved-only hold (`Busy`).
- Outcome before base: a prepare resolved but not yet released whose member
  changed does not stop the re-mint.
- A reader open between steps reads, and cannot resolve, cut or export.
- A cut and an export between step 4 and step 6 are `Busy`; afterwards the
  first envelope's records carry `I_new`.
- Failure inside the call (EIO injected at each prepare-file operation):
  - resolution on the same handle succeeds or returns `Io`, never
    `PreparedMemberChanged`;
  - a new handle resolves.
- Another handle open: `Busy`, nothing changed. A producer: `Busy`.

### 5.3 Kill and power-loss sweeps

- **Kill sweep (A1 / S6 item 3):** a re-mint over 2 prepares in a child
  process, killed at every event:
  - every `CWAL_CRASH_TAG` and cell event from step 1 to step 7 (`prep`
    cell events of each file, state-slot events, node-state events, the
    named points of 3.1);
  - then an open, every prepare resolved, and a re-mint that completes.
  - Assertions after each kill: every hold and vote present, no file
    `.other`, no discontinuity other than the re-mint's own invalidation.
- **Recovery kill sweep:** the open that recovers each crash state of 3.2,
  killed throughout, converges. This follows the existing "kills: the open
  that rolls back or completes an interrupted enable over prepares…".
- **Power loss (S1):** `crash.sweepCellPowerLoss` over
  `cellTags("prep") ++ repl_remint_* ++ node-state-written,
  node-state-renamed, repl-state_written`.
  - 16 seeds per event and all four tear modes (Gate S D1), with exhaustive
    enumeration for events with at most 6 unsynced writes.
  - Power loss during the recovery open at every event (8 seed sets, as for
    the record store).
- **ENOSPC / EIO** at each prepare-file operation and each state write
  (`sweepCellFailures`): the call fails, the handle or the next open
  recovers, and a retry completes.
- These tests join Gate S row S1 (power loss) and row S6 ("Discontinuity
  detection, re-mint (F10)": the A1 column gets the kill sweep, the A2/S1
  column the power-loss sweep). The coverage table (S1 step 1) lists the new
  tags.

### 5.4 Mutations (one per safety rule; each must make a named test fail)

| Mutation | Rule | Caught by |
|---|---|---|
| `remint-no-preflight` | R-pre | preflight failures change nothing |
| `remint-outcome-late` | R-pre (outcome before base) | outcome-before-base test |
| `remint-no-sweep` (skip the re-mint's `sweepResolved`, added in implementation) | a resolved prepare's hold is released before step 2, so its old-history file never reaches a cut | outcome-before-base test: the hold of the resolver that died after its outcome commit survives, and step 2 fails with `CantOpen` (Io) |
| `remint-out-unverified` (restamp an `.other` member to 0) | R-out-verified | a test hook (`incarnation_hook`) changes a member's identity after step 0. Correct code stops at step 2 with that file untouched and the history invalidated. The mutant restamps it. |
| `remint-restart-before-out` (steps 2 and 3/4 swapped) | R-keep | kill sweep (a file at `I_old` under H1 is `.other`) |
| `remint-in-before-sync` (translate in before the step 5 slot sync) | R-sync | power-loss sweep |
| `remint-open-skips` (`translatePrepares` ignores files at 0 while the state is invalidated) | R-now | kill sweep during step 2 |
| `remint-owed-ignored` | M6 | EIO inside the call, then resolve on the same handle |
| `remint-hold-alone-plain` (`holdAlone` instead of `holdAloneOverPrepares`) | R-holds | regression test (`Busy`) |
| `remint-tmp-in-place` (write the file in place, unsynced) | R-atomic | power-loss sweep (existing `promote-prep-unsynced` pattern) |
| existing `reenable-cut-untranslated` | R-cut | rerun in the remint scenario |

The `remint-prepares-ok` mutation and its test in `#402 mutations` are
retired with the refusal they mutate (decision M10).

### 5.5 Model change

M1 and M2 (`tests/models/replication/`) model no prepares. Proposed
(decision M8): a small model `m4_remint.py`.

- **State:**
  - 2–3 prepare files, each with an identity in {old, zero, new}, plus
    volatile and durable copies;
  - state ∈ {H0 valid, H0 invalidated, H1 unstarted, H1 started}, with
    durable and volatile slots;
  - node ∈ {H0, H1}.
- **Actions:** the steps of 3.1, a crash with power loss (drop unsynced
  writes and lost renames), a writer open (R-now), a resolve, a cut.
- **Invariants:**
  - after every completed writer open, every unresolved file is current;
  - a cut never carries a non-current identity;
  - no vote or hold is lost;
  - a resolution never returns member-changed for an unchanged store.
- **Mutations:** the same mutations as 5.4.
- **Runtime:** exhaustive, seconds. It runs in the existing models CI job
  and in S2.

## 6. API, ABI and documentation effects

- **No new function, type, field, status code or ABI symbol.** No code is
  renumbered.
- **`remintHistory` / `zova_database_remint_history`:**
  - no longer `Misuse` for outstanding prepares;
  - can now return `PreparedMemberChanged` (111, existing) when an
    outstanding prepare no longer matches its members, with nothing changed
    (as enable);
  - can return `Busy` for a prepare whose hold is only reserved;
  - `Busy` for another handle or a producer is unchanged.
- **Docs and doc comments to update:**
  - `docs/replication.md` (remint paragraph, source restrictions);
  - `docs/replication-format.md` ("Discontinuity at open and re-mint", plus
    a new "Re-minting over outstanding prepares" next to "Enabling over
    outstanding prepares");
  - `docs/storage-compatibility.md` (the ZPREP immutability exception, the
    re-mint bullet, "A history re-mint is refused…");
  - `docs/concurrency.md` (the two "cannot be re-minted" sentences);
  - `include/zova.h`;
  - the Rust, Python, JS and Go doc comments, with the Rust and Python
    snapshots synchronized through their `tools/` scripts;
  - the CLI `replication remint` help;
  - the 2.0 release notes.
- **Generated C** is regenerated by the engine change (`scripts/update-generated-c.sh`),
  and the bindings' native snapshots are synchronized through their tools.

## 7. Decisions for the maintainer

- **M1. Mechanism.** Translate each prepare file through incarnation 0
  (verified against the old incarnations still in the state file, which is
  restarted only afterwards) instead of storing the old incarnations in a new
  file? **Recommend yes.** No new stored bytes. It reuses the D6 translation
  and its open-time recovery, and accepts nothing the set does not accept
  today (3.5).
- **M2. Sidecar rewrite.** Extend the ZPREP v1 immutability exception (today:
  enable, D6) so that re-mint may rewrite an outstanding sidecar's member
  store identities and CRC: to incarnation 0, then to the new history. Same
  fields, same layout, same atomic replacement. **Recommend approve.** This
  is the only stored-byte change.
- **M3. Preflight.** Should re-mint refuse with `PreparedMemberChanged`,
  changing nothing, when any outstanding unresolved prepare fails its store
  or base check (outcome checked first), exactly as enable does?
  **Recommend yes.**
- **M4. Order.** Invalidate first, then translate out, then mint, restart,
  start and translate in? **Recommend yes.** The history stops producing
  before any file changes, and the node state is untouched until every file
  is safe.
- **M5. Recovery direction.** Should a crash before the new state is durable
  roll the files back to the old identities at the next writer open, leaving
  the history invalidated until re-mint runs again (as today after a crash
  past step 1)? A crash after it rolls forward. **Recommend yes.** It is the
  existing D6 open code, and an open never performs a re-mint.
- **M6. Failure inside the call.** If the call fails after step 1 and its own
  retranslation also fails, should that handle owe a translation, so that its
  next resolve or re-mint translates first and otherwise returns `Io` or
  `Busy`, never `PreparedMemberChanged`? **Recommend yes.**
- **M7. Error surface.** Drop `Misuse` for outstanding prepares from
  `remintHistory`, and add the existing `PreparedMemberChanged` (111) and
  `Busy` (reserved hold) results, with no new code? **Recommend yes.**
- **M8. Model.** Add the small model `m4_remint.py` (5.5) to the models CI
  job and S2? **Recommend yes.**
- **M9. Gate S.** Should the kill, recovery-kill, power-loss (16 seeds per
  event, D1) and ENOSPC/EIO sweeps of 5.3 join rows S1 and S6 and run in the
  final Gate S run? **Recommend yes.**
- **M10. Retired guard.** Retire the `remint-prepares-ok` mutation and the
  three refusal expectations, turning them into the success regressions of
  5.1? **Recommend yes.** The guard they test no longer exists.
- **M11. Old-history standbys.** Document only: after a re-mint over
  prepares, promoting an old-history standby while the source keeps running
  is the existing fencing case (C4), with no engine change? **Recommend
  yes.**

## 8. Facts to confirm in implementation

These are read from the code but not yet exercised in this exact
combination:

1. `translatePrepare`'s `beginDeclared(0, wmask)` with `resolve_xid` set
   works while the same handle holds `-alive` exclusively. Enable's
   translation runs at open, not under `alone_held`. If it does not, step 2
   and step 6 use the same writes without reservations, which `alone_held`
   already excludes.
2. `replRestart` → `replStart` (`startMembers`) stores one synced slot, and
   `restart`'s own store is synced too (`repl_state.zig` header: every store
   uses `fdatasync`, `F_FULLFSYNC` on Darwin).
3. The writer open starts an unstarted history's streams before
   `translatePrepares` (`docs/replication-format.md`, enable steps 5–6).

## Implementation plan (after approval)

One engine PR, "Refs #489", in this order:
1. Tests first: the regression and behavior tests (failing).
2. The engine change in `src/database/cwal_set.zig` and `src/cwal/cwal.zig`,
   about 150 lines: `restampSidecarAt(…, incarnation 0)`, steps 0–6, the owed
   flag, the mutations.
3. The kill and power-loss sweeps, and model M4.
4. Docs, header and binding doc comments, generated C and snapshots.

Local runs use `eatmydata` and stay under 30 minutes. The S1-scale sweeps
run in CI through lane C.
