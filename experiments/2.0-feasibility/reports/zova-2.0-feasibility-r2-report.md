# Zova 2.0 feasibility, round 2: consolidated report

Date: 2026-12-10. Branch `exp/2.0-feasibility` (baseline b318906). Nothing
is committed, pushed or integrated, and no version, ABI, binding or
vendored SQLite change was made.

Labels:
- **[D]** demonstrated by an experiment;
- **[S]** established from source;
- **[R]** reasoning;
- **[H]** an untested hypothesis.

Detail notes:

| Area | Note |
|---|---|
| change tracking | `zova-2.0-feasibility-r2-tracking.md` |
| online index construction | `zova-2.0-feasibility-r2-index.md` |
| local prepared transactions | `zova-2.0-feasibility-r2-prepare.md` |
| replicated prepared transactions | `zova-2.0-feasibility-r2-replication.md` |

The experiment code and logs are in `experiments/2.0-feasibility/round2/`,
`src/exp_prepare_driver.zig` and the uncommitted changes to
`src/cwal/cwal.zig`.

## 1. Decisions this round supports

| # | Decision | Evidence | Needs approval |
|---|---|---|---|
| T1 | Capture otherwise invisible changes (REPLACE deletes, incremental blob writes) with the **SQLite preupdate hook**, only on tracked tables: `pre` for deletes, `pre2` guarded for inserts/updates, blob writes vetoed. Fallback: generated BEFORE triggers. Recursive triggers rejected (they change user trigger semantics). | [D] complete in every test; rollback/savepoint semantics unchanged; no measurable cost on untracked tables | **yes:** the `SQLITE_ENABLE_PREUPDATE_HOOK` build flag for every distribution that compiles SQLite |
| T2 | Net-change tracking with durable registered consumers, snapshot-consistent paging and incarnations. Retention by revision distance, lease, and a **distinct-key budget**; an expired consumer gets `Expired` and reinitializes. A byte budget uses the same floor search but was not built. | [D] 0 mismatches in about 68,000 snapshot checks under a concurrent writer; the incomplete-capture control is detected. Byte budget [H] | design approval |
| T3 | **Keep the vector history.** Generic tracking is not a drop-in replacement (compatibility and cost differ). | [R/S] | — |
| I1 | I-B2 online index build generalizes to composite, DESC, collated, expression, partial, rowid and WITHOUT ROWID indexes, driven by the generic change log. | [D] 0 integrity failures; content and order equal; negative controls detected | — |
| I2 | Deferred uniqueness validation: a scan at the build snapshot plus a late check of changed keys. | [D] 24/24 runs agree with the oracle | — |
| I3 | CWAL integration: build in the member's own transaction, publish via `writable_schema` plus a schema-version bump; replication carries it as pages. | [S/R], not run on CWAL | — |
| P1 | Durable resolution outcomes in `_zova_cwal_outcome`. The commit row travels inside the prepared images; abort is a one-member commit. | [D] scenario 29/29; kill matrix 36/36; controls detected | format-16 schema addition |
| P2 | Idempotent retries, conflicting decisions reported without change (`recorded=false`), abort guard, `forgetOutcome` for reclamation, in-doubt lookups answered as `prepared`. | [D] | API shape |
| P3 | xid reuse: a coordinator contract (no reuse before forget) with local detection while the xid is held or on the same lowest member. | [D] the gap is demonstrated | yes (a contract) |
| P4 | Sidecars record member identity, and CWAL refuses removing a held slot. | [S/R] | — |
| P5 | A sweep after open for holds whose outcome is already recorded. | [R] | — |
| X1 | No replication copy path archives unpublished prepare frames. Fix the open-time `seen` raise (`replLive` uses the window's saved header). | [D] archive replay equals the live set; the defect and its fix are both demonstrated | the fix is a production change |
| X2 | A resolution-time **base check** per W member is mandatory (it fails closed). | [D] silent loss / corruption without it | — |
| A1 | **A1-minimal:** a node-local metadata member holding member paths, the pending-bind candidate, the replication role and the local history state. Promotion commits only there. A1′ (main ∉ W) is the experimental simplification and fallback. A1-full is not needed. | [D] page mechanics; [R] the design | **yes:** a new member, a slot policy, format-16 schema, and reopening F12/F10 (protocol part) |
| R1 | The replication format gains prepared and resolved records, outside the per-slot entries (redefining the unreleased v1). Prepares wake the producer. | [S/R] | **yes** |
| R2 | Release holds at local durability with no cut wait. The coordinator keeps decisions until the resolution's token is received (C5). | [R] | — |

## 2. Findings (component / bug / cause / impact / fix / evidence)

### F-1: phantom replication position from an open inside a prepare window (confirmed)

- **Component:** Zova CWAL replication source (`replCheckOpen` →
  `repl_source.reconcile`).
- **Bug:** a writer opening during another handle's prepare raises
  `Shared.seen` past frames that are later rolled back.
- **Cause:** `replLive` returns the live wal-index header.
- **Impact:**
  - phantom copy lag of 13 MB in the test;
  - RESTART/TRUNCATE checkpoints refused, after an abort until later
    commits pass the phantom frame;
  - under the invalidate policy with a copy-lag limit, the **history is
    invalidated**.

  The history is not corrupted.
- **Fix:** simple. Use the window's saved header under the page sequence
  lock, as `takeCut` does. Prototyped.
- **Evidence:** [D] `rwin.sh`. The `repl-live-raw` control reproduces
  the defect, and the fix removes it.

### F-2: promotion before hold reconstruction corrupts a prepared write member (confirmed, design)

- **Component:** Zova standby promotion (`commitPromotion`) combined with
  replicated prepares.
- **Bug:** promotion's commit to main, when main ∈ W of an unresolved
  record, is silently overwritten by the images, or the member is
  corrupted when both sides allocate pages.
- **Cause:**
  - images are whole pages against the prepare's base;
  - promotion changes that base;
  - resolution has no base check.
- **Impact:** data loss or corruption after failover. It applies only
  once replicated prepares exist; it is not a bug in shipped code.
- **Fix:** structural. A1-minimal (or A1′), plus a base check.
- **Evidence:** [D] `promosim`: 60/60 updates lost, and integrity `BAD`
  with allocation.

### F-3: resolution does not verify its base (confirmed)

- **Component:** CWAL prepared-transaction experiment
  (`resolveOutcome`).
- **Bug:** images are applied without checking that W is still at the
  prepare's base.
- **Impact:** any invariant break (foreign write, wrong copy, promotion)
  turns into silent corruption.
- **Fix:** simple. Record a base identity per W member in the sidecar and
  refuse a mismatch.
- **Evidence:** [D] `promosim`.

Earlier round-2 findings (duplicate xid gap, missing sidecar member
identity, recorded-but-uncleaned holds) are in the R2 note, section 3.

## 3. Proposed 2.0 implementation order [R]

1. **Change tracking core:** preupdate capture, the net-change log,
   consumers, retention budgets. It depends on T1's build-flag approval;
   the fallback is BEFORE triggers.
2. **I-B2 online index build** on the tracking core, including deferred
   uniqueness. Then a CWAL run and process-kill coverage.
3. **Local prepared transactions:**
   - outcomes, retries, abort guard, forget;
   - base check, sidecar member identity, open sweep;
   - topology refusals.
4. **Replication groundwork:**
   - the F-1 fix (independent; it can land early);
   - the node-local metadata member (A1-minimal), including the layout,
     routing and promotion changes.
5. **Replicated prepares:**
   - format records;
   - the producer wake / urgent cut;
   - standby record store;
   - hold reconstruction at promotion;
   - export and re-mint re-emission;
   - coordinator conditions C1-C6 documented.

Steps 1-3 do not depend on 4-5. Step 4's F-1 fix does not depend on
anything.

## 4. Not covered by this round

- Power loss (all kills were process deaths).
- Windows.
- Performance at scale for the generalized index shapes.
- I-B2 on CWAL.
- An end-to-end standby apply plus promotion with the real applier (X2
  used a file-copy simulation).
- Urgent-cut latency (X6).
- Kills during replication-enabled prepares.
- The cost of opening one more member file.
