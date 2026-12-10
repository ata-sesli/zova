# Zova 2.0 implementation roadmap: tracking, online indexes, prepared transactions

Date: 2026-12-10. Status: **final, for approval**. It incorporates two
reviews of 2026-12-10:
- the roadmap was accepted in principle;
- the policies were accepted with final clarifications.

No issue, PR, commit, version, ABI or binding change has been made.

Inputs:
- the round-2 decisions;
- `zova-2.0-feasibility-r3-decisions.md`: D-1 to D-5 approved, with
  section 7 holding the corrections (7.1-7.5) and the final clarifications
  (7.6).

The issue texts were published as GitHub issues under the 2.0 tracking
issue #307.

Broad feasibility research is closed. Remaining uncertainty is listed as
acceptance work on the issue that owns it.

## 1. Contracts and versioning

| Contract | 2.0 decision |
|---|---|
| Storage format | stays **16** (unreleased). Every storage addition lands in format 16, with schema validation, migration from 15 where applicable, and compatibility docs |
| C ABI | stays **2** (`abi_version` 2.0.0-alpha.1, src/version.zig). Additions land in ABI 2. Public ABI definitions are **frozen** at milestone M-ABI (section 3), after the approved functionality is complete |
| Replication envelope | stays **v1** (unreleased) and is redefined with records (R1) |
| Node state file `<main>-node` | versioned on its own (`ZNODE` v1) |
| Prepared sidecar | versioned on its own (`ZPREP` v1: 128-bit xid, marker number, masks, images, store identity, base identity, installation identity). P1 defines the whole layout; P4 and P5 fill and check their fields |
| CWAL snap page | runtime layout; `snap_layout` bumped as needed (first in P1, for 16-byte `Hold.xid`) |
| `SQLITE_MAX_ATTACHED` | stays 30. 30 user-bound stores (D14) unchanged |
| Vector history (T3) | unchanged |

No version number is changed without explicit authorization.

## 2. Issues

### Policy

- New, focused issues.
- Where an issue changes completed or already-merged replication work, it
  references the earlier issue and states which decision or behavior it
  supersedes. The earlier issue is not expanded retroactively.
- Qualification is added to the existing gates:
  - #369 (Gate A);
  - #370 (Gate S);
  - #316 (MW qualification) for prepared transactions on multi-writer
    CWAL.
- The new issues are added to the 2.0 tracking issue #307.

### Count

- **21 mandatory issues.**
- **1 optional issue** (R6, urgent cuts).
- **No new qualification issues:** Gate A, Gate S and MW qualification
  are extended (section 6).
- **PRs:** one per issue. P1 is one issue and one PR that covers the
  former P1 and P2 (128-bit ids from the start).

Supersessions:
- X2 supersedes F9 and F10 (from #358 and #359).
- X3 supersedes F12 and the 2026-12-09 #365 decision.
- R1 redefines envelope v1 (#358).

| Id | Title | Mandatory | Supersedes or references |
|---|---|---|---|
| C1 | Enable the SQLite preupdate hook in every distribution | yes | — |
| C2 | Change tracking: selective capture layer | yes | — |
| C3 | Change tracking: net-change log, consumers, key and byte retention budgets | yes | — |
| C4 | Change tracking: public API, C ABI, bindings, CLI | yes | — |
| I1 | Online index build engine | yes | — |
| I2 | Online index build: deferred uniqueness | yes | — |
| I3 | Online index build: CWAL, replication, crash resume and cancellation | yes | — |
| I4 | Online index build: public API, C ABI, bindings, CLI | yes | — |
| P1 | Prepared transactions: core with 128-bit non-reusable ids; enable refused while prepares are outstanding | yes | — |
| P3 | Prepared transactions: read-hold isolation rule | yes | — |
| P4 | Prepared transactions: base identity check | yes | — |
| P5 | Prepared transactions: store and installation identity, held-slot removal, recorded-outcome sweep | yes | — |
| P6 | Prepared transactions: public API, C ABI, bindings, CLI | yes | — |
| X1 | Fix: an open during a prepare or commit window raises `seen` | yes | references #360 (F-1) |
| X2 | Replication node state, store-path resolver, history and path adoption | yes | supersedes F9, F10; references #358, #359 |
| X3 | Promotion without writes to main | yes | supersedes F12 and the #365 decision of 2026-12-09; references #365 |
| R1 | Replication envelope v1: prepared and resolved records | yes | redefines v1 from #358 |
| R2 | Replication source: record emission, open set, tokens, sidecar retirement | yes | references #360, #362, #364 |
| R3 | Replication export with open prepared records | yes | references #363 |
| R4 | Standby record store and promotion of prepared transactions | yes | references #363, #365 |
| R5 | Replicated prepared transactions: coordinator contract, status, lifting the exposure restrictions | yes | references #364, #366, #368 |
| R6 | Optional: urgent cuts for prepares | **optional** (performance only) | — |

The ids P1, P3-P6 match the review's references. There is no P2 issue.

## 3. Dependencies and milestones

```
C1 → C2 → C3 → C4
           C3 → I1 → I2 → I3 → I4
P1 → P3 ┐
P1 → P4 ├→ P6
P1 → P5 ┘
X1 (independent)
X2 → X3
P1 → R1 → R2 → R3 → R4 → R5      (R1 encodes the ZPREP v1 fields that P1 defines)
X1, X2 → R2          X3, P4, P5 → R4          R2 → R6 (optional)
```

### Exposure rules (decisions 7.6)

1. **No usable public PREPARE before P3, P4 and P5.** Until P6, P1's API
   stays internal: not exported from `src/root.zig`, the C ABI or
   bindings.
2. **Restrictions from P1 (enable refusal) and P6 (prepare refusal) until
   R5 lifts them:**
   - `prepare` is refused on replication-enabled sets and standbys;
   - `enableReplication` is refused while a hold or live sidecar exists.
   - **Where the refusals sit:** in the public layer (the exported Zig
     API, and through it the C ABI, bindings and CLI). White-box Zig tests
     in R2-R4 use the internal API.
3. **Lifting the restrictions:** R5 lifts both, and only after R4 has
   merged and the #369 Gate A prepare rows pass. Those rows run before
   the lift through an internal, test-only bypass added in R4.
   - It is a comptime option set only by test build steps and compiled
     out of every production build (library, generated C, crates,
     packages, CLI).
   - No runtime configuration, environment variable, API, ABI, binding
     or CLI can enable it.
   - R4 carries a mandatory negative test of the production restriction
     and a source check that the bypass is absent from the generated C.
4. **Unmanaged copies with outstanding prepares fail closed** for
   writable opens (P5). This is permanent, not an exposure restriction.
5. **Lost participant:**
   - An unavailable participant never permits reversing a durable global
     decision. A decided COMMIT stays authoritative.
   - The participant is reported as unavailable or unresolved.
   - Recovery from unmanaged copies with outstanding prepares is outside
     2.0.
   - Documented in P6 (single node) and R5 (replicated). Decisions 7.6
     holds the contract.

### Milestones

- **M-F16:** after the last storage addition (position 14, I1, in
  section 4). Freeze the format-16 fixtures. After M-F16, a storage change
  needs explicit authorization.
- **M-ABI:** after the last ABI PR (position 21, I4) and the remaining
  #366 work. Review and freeze every public ABI definition in ABI 2:
  `include/zova.h`, `src/c_api/*` and the binding surfaces.

## 4. Coordination of shared surfaces

### Merge order

The global order below is the planned **merge** order. PRs may be
developed in parallel. Within each shared surface the order is binding:
- a PR touching a surface merges only after every earlier PR touching it;
- only one PR per surface is in review at a time.

Two adjacent PRs that share no surface may merge in either order.

| # | Issue | Shared surfaces touched |
|---|---|---|
| 1 | X1 | CWAL |
| 2 | C1 | GEN |
| 3 | P1 | CWAL, FMT, DB |
| 4 | X2 | FMT, DB, RDOC |
| 5 | P3 | CWAL |
| 6 | C2 | GEN |
| 7 | P4 | CWAL |
| 8 | X3 | DB |
| 9 | P5 | CWAL, DB |
| 10 | C3 | FMT, GEN |
| 11 | R1 | RDOC |
| 12 | P6 | ABI |
| 13 | R2 | CWAL, DB |
| 14 | I1 | FMT (if build state is stored), GEN |
| 15 | C4 | ABI |
| 16 | R3 | DB |
| 17 | I2 | GEN |
| 18 | R4 | CWAL, DB |
| 19 | I3 | — |
| 20 | R5 | ABI, DB |
| 21 | I4 | ABI |
| 22 | R6 (optional) | DB |

### Surfaces

| Key | Surface | Order within the surface | Rule |
|---|---|---|---|
| CWAL | `src/cwal/cwal.zig`, snap page | X1 → P1 → P3 → P4 → P5 → R2 → R4 | a snap-layout change bumps `snap_layout` in that PR; mutation names unique |
| FMT | format-16 storage and fixtures | P1 → X2 → C3 → I1 | rebase, then regenerate fixtures, migration and `docs/storage-compatibility.md`; frozen at M-F16 |
| GEN | build flags, the SQLite wrapper translation unit and generation scripts | C1 → C2 → C3 → I1 → I2 | serialized only for PRs that change these inputs. **Every** PR regenerates with `scripts/update-generated-c.sh` and checks with `scripts/check-generated-c.sh` after each rebase, without serializing on that. Generated conflicts are never resolved by hand. Rust and Python snapshots go through their `tools/` scripts |
| ABI | C ABI, headers, bindings, CLI | P6 → C4 → R5 → I4 | each PR carries its bindings and CLI (the #366 pattern); frozen at M-ABI |
| DB | replication and open paths (`cwal_set.zig`, `replication_standby.zig`, the resolver and open path in `zova.zig`) | P1 → X2 → X3 → P5 → R2 → R3 → R4 → R5 → R6 | — |
| RDOC | `docs/replication-format.md` | X2 → R1 | other PRs reference it, not edit it |

## 5. Format and file changes

All of these stay within format 16, ABI 2 and envelope v1.

| Change | Kind | Issue |
|---|---|---|
| `_zova_cwal_outcome(xid BLOB PRIMARY KEY, outcome INTEGER) WITHOUT ROWID` per CWAL member, protected like the marker table | storage | P1 |
| Change-tracking state (retained and reclaimable row and byte counters), per-revision summary, log and consumer tables | storage | C3 |
| Online index build state (whether one is needed is decided in I1) | storage | I1 |
| Main `_zova_meta`: `commit_protocol` is no longer toggled by replication (`cwal-2-repl` retired); the pending-bind value carries a node id; `history_id` is adopted lazily | storage | X2 |
| `<main>-node` (`ZNODE` v1: node id, installation identity, role, histories, identity-keyed overrides, both adoption flags) | node-local file | X2 |
| `<main>-prep/<xid>.zprep` and `.zprep-retired` (`ZPREP` v1, with main's installation identity) | node-local file | P1 (layout), P4 (base identity), P5 (store and installation identity checks), R2 (retirement) |
| `-repl` state: (durable_k, O_durable_k) in one atomic write; export pins | node-local file | R2, R3 |
| Envelope v1: `prepared` records (xid, marker number, masks, store and base identities, images); `resolved` records; envelopes without page entries | wire and archive | R1 |
| Standby record store | node-local file | R4 |
| CWAL snap page: `Hold.xid` 16 bytes | runtime, `snap_layout` bump | P1 |
| `SQLITE_ENABLE_PREUPDATE_HOOK` | build flag in every distribution | C1 |

## 6. Correctness acceptance criteria

Every new guard has a named mutation, and its run must fail. All
mutation controls below are mandatory.

| Issue | Acceptance |
|---|---|
| C1 | the build and capability tests show the flag in Zig, generated C, Rust, Python, JS, Go and WASM; no behavior change (full suites) |
| C2 | completeness against the trigger oracle for REPLACE, UPSERT, triggers, FK cascades, savepoint rollback and incremental blob writes; untracked tables produce no log rows |
| C3 | 0 snapshot mismatches under concurrent writers, 3+ seeds, several consumers; key-budget and byte-budget expiry; lease and lag expiry; incarnation reset; retained and reclaimable counters and revision summaries equal a recount after kills and rollbacks; every overshoot guarantee of section 7 holds under a writer that outpaces reclamation; `TrackingBackpressure` only above a hard limit, with no change made; no log-row deletion on the commit path (instrumented); physical pages equal a page walk |
| I1-I3 | final content and order equal an offline `CREATE INDEX` for every shape (composite, DESC, collations, expressions, partial, WITHOUT ROWID); `integrity_check` after every batch; uniqueness verdict equals the oracle; **a process kill at any phase leaves no index, a complete index, or a valid partial index that resumes to completion**; cancellation (including after a kill) removes the partial index in bounded batches; the backlog is processed in entry order; on CWAL, standby replay equals the source |
| P1 | the round-2 scenario and outcome suites with 128-bit ids; the 36-case kill matrix; duplicate refusal while held or recorded; forget, then `unknown`; no reuse documented; `enableReplication` refused while a hold or live sidecar exists |
| P3 | **mandatory:** `cycle` prevented; mutation `prep-read-held-ok` reproduces ALLOWED. An OCC-writer variant and a many-prepare stress, both checked by a serialization-graph checker. Read-read prepare sharing and unrelated-member concurrency kept |
| P4 | promosim with main in W reports the mismatch with and without allocation; truncation and newly allocated pages handled; checkpoints (all modes) and enable, disable or promotion between prepare and resolution give no mismatch; the skip-check mutation reproduces the loss |
| P5 | a store-identity mismatch is refused at resolution; removal of a held slot is refused; the sweep clears recorded-but-held cases after a kill; **a file-level copy (and a cross-filesystem move) with a live sidecar refuses writable opens, rebuilds no hold and discards nothing; read-only open, inspect and salvage report the prepares; the original installation resumes them** |
| P6 | API, ABI and binding tests in all languages; `prepare` refused on replication-enabled sets and standbys; docs include the single-node coordinator contract, no reuse after forget, the fail-closed copy rule and the lost-participant contract |
| X1 | the `rwin` scripts show no phantom `seen`; the `repl-live-raw` control reproduces it; full replication suites |
| X2 | enable, disable and re-mint write no main page (byte comparison); history adoption and path adoption each tested for their invariants (H and P, decisions 7.6), with kills in each crash window; adoption never on a transition path (fault injection: adoption always Busy, and transitions still complete); `history_adoption_pending` and `path_adoption_pending` reported; repeated re-mint before adoption; every path in the resolver list routes through it (a test per path: open, inspect, doctor, check, maintenance, backup, compaction, salvage, CLI); an override with a mismatched store identity is an error, never a fallback; kill matrix over every node-state transition; copy, relocation, restore, repair and salvage as in 7.2 and 7.6; a copied standby refuses to open as a standby; fails closed when node state is missing while `-repl`, `-standby`, protection or `members/` files exist; a set that never enabled replication needs no node state and opens unchanged |
| X3 | promotion modifies no member file (byte comparison of every member); repeated promotion A→B→C; routing through overrides after relocation; path adoption after promotion keeps invariant P; kill points during promotion |
| R1 | decoder fuzzing; envelopes without pages; records round-trip |
| R2-R4 | a standby holding open records refuses promotion after its identity changed; archive replay equals the live set with prepares; `resolved` never precedes its pages (envelope checker); every between-cuts case of decisions 7.5; a kill between hold release and the next cut still emits `resolved`; export during a racing resolution; the prepare token always names a cut containing x (delay injection); promotion after each point of the prepare and resolve sequence; repeated promotion with an open record carried through; marker numbers ordered after promotion; **R4: a mandatory negative test that a production-configured build keeps both exposure restrictions through the Zig API, the C ABI and one binding, plus a source check that the bypass is absent from the generated C and the snapshots** |
| R5 | C1-C6 and the lost-participant contract documented; status shows open records and both adoption flags; the restrictions are lifted only after the #369 prepare rows pass, and tests cover `prepare` on enabled sets and enable with outstanding prepares |

**Qualification added to the existing gates:**
- **#369 Gate A:**
  - process-kill matrices for P1, X2 and R2-R4;
  - prepare rows, run through R4's test-only bypass before R5 lifts the
    restrictions:
    - a real-applier end-to-end run across separate processes, with
      prepares;
    - promotion with open records;
    - enable with outstanding prepares;
  - Linux x86_64 and ARM64.
- **#370 Gate S:**
  - power-loss matrices covering CWAL, sidecars, node state and `-repl`
    state;
  - scale: 30 stores, large images, many concurrent holds, and a large
    tracking backlog under backpressure;
  - macOS x86_64 and ARM64.
- **#316 MW qualification:** prepared transactions under multi-writer
  load with the serialization-graph checker.

## 7. Change-tracking retention (C3)

Both budgets are required for 2.0.

### Three quantities, reported separately

| Quantity | Definition | Accounting |
|---|---|---|
| **Retained history** | log rows above the floor; consumers can still read them | exact and transactional: `rows_retained`, `bytes_retained` |
| **Reclaimable history** | log rows at or below the floor and not yet deleted; no consumer can read them | exact and transactional: `rows_reclaimable`, `bytes_reclaimable` |
| **Physical storage** | pages of the log b-trees plus the freelist pages they released | not transactional; computed on demand by a page walk (DBSTAT is not assumed); returned by the existing `reclaimSpace` |

**Logical bytes of a row:** stored key length + a documented fixed
per-row constant. Physical pages, b-tree overhead and fragmentation are
not in it.

**Budgets:** both apply to **retained** history only.
- **Key budget:** `rows_retained` (one row per distinct changed key).
- **Byte budget:** `bytes_retained`.

**Revision summary.** A per-revision summary `(rev, rows, bytes)` is kept
transactionally with the log. It moves a re-changed key from its old
revision to the new one. Floor advance therefore costs O(1) per
revision crossed, independent of row counts.

### Enforcement at commit (transactional, bounded)

At the end of a writing transaction on a tracked table:
- If a budget is exceeded, the transaction advances the floor across at
  most **S** revision summaries (S fixed and documented) and expires the
  consumers it passes.
- The floor advance, the expiry flags and the counter moves from retained
  to reclaimable all happen in the same transaction.
- **No log row is deleted on the commit path.**

Cost per commit: O(S + consumers on the table), never proportional to the
log size.

### Bounded reclamation

Reclaimable rows are deleted in batches of at most **R** rows:
- on acks;
- by explicit maintenance, which runs in its own transactions;
- under backpressure (below).

### Backpressure when cleanup falls behind

There are two hard limits:
- `H_ret` on retained history, defaulting to 2× each budget;
- `H_rec` on reclaimable history, defaulting to 1× each budget.

Both are configurable. At the **first tracked write of a transaction**,
if retained > `H_ret` or reclaimable > `H_rec`:
1. The transaction first runs bounded synchronous cleanup: up to S floor
   steps and R row deletions.
2. If a hard limit is still exceeded, the statement fails with the
   stable, retryable error `TrackingBackpressure`. Nothing is changed.

Writes to untracked tables are never affected.

### Overshoot guarantees

| Quantity | Guarantee |
|---|---|
| Retained, after a commit | ≤ budget, except while status reports `enforcement_behind` (the commit used all S steps) or `oversized_revision` (the newest revision alone exceeds a budget and is kept alone) |
| Retained, always | ≤ `H_ret` + the additions of one transaction |
| Reclaimable, always | ≤ `H_rec` + one floor advance (≤ `H_ret` + one transaction) |
| Physical | not bounded by the budgets; reported, and reclaimed by `reclaimSpace` |

### Expiry

- The floor is monotonic and durable.
- A consumer whose position falls below the new floor expires in the same
  transaction, with a recorded reason: `key_budget`, `byte_budget`,
  `lag_limit` or `lease`.
- Its next page or ack returns `Expired` with that reason, and it must
  reinitialize.
- An unexpired consumer never loses a change.

### Status per tracked table

- retained and reclaimable rows and bytes;
- the physical pages (on demand);
- the floor and head revisions;
- per-consumer lag;
- `enforcement_behind` and `oversized_revision`;
- backpressure counts.

## 8. Online index build requirements (I1-I3)

- **Entry-ordered backlog:**
  - Changes consumed from the tracking log go into a builder-private
    WITHOUT ROWID table ordered by the index entry, with the index's
    collations and directions.
  - Each batch pops the entries below its upper bound. Cost per batch is
    O(log n + popped), not O(changed rows).
- **Resumable partial index:**
  - During the build the index exists as a partial index with the
    coverage predicate, which SQLite maintains on every write. A process
    kill therefore leaves a valid partial index.
  - Resume re-registers the tracking consumer and continues the snapshot
    run from the recorded bound.
- **Bounded cancellation:**
  - Cancellation releases the tracking consumer first, which stops
    retention cost.
  - It then deletes the partial index's entries in batches, each within
    the batch budget, and finally drops the emptied index.
  - A cancellation interrupted by a kill resumes as a cancellation.
- **Prepared holds:** a batch on a member with a prepared hold is refused
  (`Busy`) until resolution.

## 9. Performance gates

### Method

The methodology follows AGENTS.md:
- baseline and candidate on the same build, cache, filesystem and
  fixture;
- interleaved repeated runs, with distributions reported;
- all preparation included;
- no eatmydata;
- runs over about 30 minutes go to CI.

"No measurable regression" means no difference that reproduces across
repeated interleaved runs. There is no fixed noise band. A reproducible
regression is investigated and either removed or explicitly accepted by
the maintainer.

| Gate | Requirement | Issues |
|---|---|---|
| G1 | preupdate flag compiled in, no tracked table: **no measurable regression** in each distribution's existing benchmarks (Zig `bench-commit-modes.sh`, KV, object and reader suites; binding and WASM benchmarks where they exist). Existing performance requirements preserved | C1 |
| G2 | untracked tables in a database with tracked tables: no measurable regression | C2, C3 |
| G3 | tracked tables (initial target): 1-row transaction ≤ +20 µs, batched ≤ +4 µs/row (tmpfs, round-1 method), including the exact counters and revision summaries | C2, C3 |
| G4 | online index build. **Qualification:** build time ≤ 4× offline `CREATE INDEX`. **Optimization target:** ≤ 2×. Maximum writer exclusion ≤ 2× the configured batch budget on qualification workloads. Measured and reported: reader latency (p50/p99), writer throughput and latency, WAL amplification (WAL bytes ÷ index bytes), and scaling across table sizes, index shapes and writer counts. Writer p99 alone does not pass the gate | I1-I3 |
| G5 | prepared-transaction support compiled in, no holds: no measurable regression on ordinary CWAL and MW-CWAL commits | P1, P3-P5 |
| G6 | prepare and resolve: measure the **complete** implementation (128-bit ids, base hashing, identity checks) before absolute thresholds are fixed. Preserved: unrelated-member throughput during held prepares (no measurable regression) and prompt refusal of conflicting writes (immediate `Busy`, no wait on the hold; latency reported) | P1, P3-P5 |
| G7 | base check: at most one extra read of the image pages at prepare and at resolution; no full-database read | P4 |
| G8 | X1: open time no measurable regression; commit path unchanged | X1 |
| G9 | node state: sets without replication unchanged; replicated-set open ≤ +1 small file read | X2 |
| G10 | replicated prepare, end to end: report each component (local prepare, cut scheduling, cut production, transport, standby durability, acknowledgement). The threshold is set after measurement. Urgent cuts (R6) stay optional | R2-R5, R6 |

## 10. For final approval

1. This roadmap, with the merge order of section 4.
2. The 22 issue texts (published as GitHub issues under #307).

Nothing is created, committed or pushed before approval.
