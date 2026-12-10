# Zova 2.0 experimental feasibility phase: consolidated report

Date: 2026-12-09. Baseline `origin/main` b318906.

Worktree branch `exp/2.0-feasibility` (`314-mw-engine-f0c28d`). Nothing is
committed or pushed, and no issue or PR was created. Nothing is integrated
into production Zova. Untouched:
- vendored SQLite;
- the public bindings and the C ABI;
- package, ABI, storage-format and replication-format versions.

Stage records:
- `zova-2.0-feasibility-stage1.md`;
- `zova-2.0-feasibility-stage2.md`;
- `zova-2.0-feasibility-stage3.md`;
- `zova-2.0-feasibility-stage4.md`.

Experimental artifacts, all uncommitted:
- `experiments/2.0-feasibility/` (stage 1 `ib.c`, stage 4 `ct.c`, the
  SQLite build script);
- `src/cwal/cwal.zig` (+617/−16) and `src/exp_prepare_driver.zig`, plus a
  `zig build exp-prepare` step (stage 2).

Labels:
- **[D]** experimentally demonstrated;
- **[S]** a fact established from source or documentation;
- **[R]** architectural reasoning;
- **[H]** an unverified hypothesis.

## 1. Results by stage

### Stage 1 — I-B online index construction: partly survived

- **[D] Correctness.** Widening a partial index online gives correct
  intermediate states, with concurrent writers and process kills, in both
  rowid order (I-B) and key order (I-B2).
- **[D] Rowid-order I-B is not viable at scale.**
  - It writes about 70× the index size through the WAL (868-911 MB for a
    12.7 MB index).
  - Writer cost is 12-22 µs per row.
  - It takes 31 s for 1M rows, against 0.9 s for `CREATE INDEX`.
- **[D] Key-order I-B2 is viable.**
  - Change-capture triggers plus a snapshot sort.
  - 3.46 s for 1M rows (3.7× `CREATE INDEX`).
  - Exclusions ≤ 79 ms, instead of one 0.9-3.1 s stall.
  - Writer cost about 1 µs per row.
- **[D] Unique indexes.** Progressive uniqueness is rejected; deferred
  validation (U3) works.
- **Open:**
  - only a single-column BINARY ASC key was validated for I-B2;
  - imposter tables are a test-control interface [S];
  - schema reload cost per batch × connections;
  - no CWAL or fsync testing.

### Stage 2 — local durable prepared transactions on CWAL: survived with corrections

- **[D] Behavior:**
  - prepared state stays invisible;
  - capture is byte-complete (6/6 workloads);
  - survives process death at every tested point (14/14 for prepare, 12/12
    for resolution, plus out-of-order numbers);
  - resolution is idempotent and works from another process;
  - holds are rebuilt on reopen;
  - unrelated members keep full throughput;
  - no measurable overhead when unused.
- **[D] Three mechanisms beyond the proposal are required.** Each negative
  control shows the corresponding violation without it:
  - a prepare flag that recovery honors;
  - an on-disk invalidated commit frame;
  - a marker-counter floor from the sidecars.
- **[D] Cost:**
  - prepare plus resolve costs about 9 fsyncs against 2.4 for a commit;
  - pages are written 3×;
  - on btrfs, prepare is 18-34 ms against 4.5-13 ms for a commit.
- **Open:**
  - the abort-after-applied guard is missing;
  - no power-loss tests;
  - hook builds only;
  - 8 hold slots;
  - not tested with replication, membership changes or Windows.

### Stage 3 — failover-durable prepares: conditionally feasible (read-only)

- **[S] Promotion writes main's pages** (paths, protocol row, history
  key). Steady-state replication does not.
- **[R] The preferred design is A1′:**
  - prepares may not write main on replication-enabled sets;
  - prepared and resolved records travel as new envelope record kinds (no
    member slot, no new serialization point);
  - promotion rebuilds holds from them and raises the marker counter;
  - export and re-mint re-emit unresolved records;
  - the coordinator meets C1-C5 (prepare token received by every
    promotable standby; fenced old primary; durable decision log; retry
    until the resolution is replicated).
- **[R] Alternatives:**
  - full metadata separation (A1) is the only route if main must take
    part;
  - deferred metadata (A2) is fragile in every open path and is a liveness
    hazard;
  - physical rebasing (A3) is rejected: unsafe at page level, and in its
    logical form it reduces to A2.
- **[H] Gating unknown (X1):** whether every `Source.copy` path reads a
  published header, so that the history never archives frames behind
  open windows.

### Stage 4 — transactional key-level change tracking

**Verdict: partly survived.**

- **[D] Correctness.** Trigger-based net-change tracking (one log row per
  key with its latest revision) is complete under a state-difference
  oracle: 0 missing keys in about 80k randomized statements and 22
  targeted cases. Coverage:
  - PK, composite-key and rowid changes;
  - REPLACE through multiple, partial and expression unique indexes;
  - UPSERT;
  - FK cascades;
  - savepoints and rollback.

  This holds **only with `recursive_triggers=on`**. Without it, REPLACE
  deletions of other rows are missed (about 10% of changed keys in the
  randomized workload). The transplanted vector program has the identical
  dependency.
- **[D] Other trigger bypasses:**
  - incremental blob I/O bypasses triggers;
  - VACUUM rowid renumbering of tables without an IPK is documented [S]
    but was not reproduced.
- **[D] Revisions.** A durable allocated revision stays monotonic across
  pruning and reopen. The `max(rev)+1` control reuses revision 1.
- **[D] Overhead against the vector program's SQL** (tmpfs):
  - single-row transactions: net change costs slightly more (+14.5-20 µs
    against +12.4-12.9 µs), because updates and deletes move the key's
    revision-index entry;
  - 1000-row transactions: 25-47% less tracking overhead;
  - repeated keys: 63% less.
- **[D] On btrfs**, single-row transactions are fsync-bound: all schemes
  cost +2-16% and do not differ from each other.
- **[D] Untracked tables** cost nothing.
- **[D] Pruning** costs 0.6-0.8 µs/row (tmpfs) and 1.8-3.6 µs/row (btrfs),
  batched.
- **[R] Consumer-position mechanism** (designed, not built):
  - in-database consumer rows; floor = minimum position;
  - expiry by lag or lease;
  - incarnation on enable, recreate or schema change;
  - reinitialization: register at R, then scan, then replay `rev > R`;
  - a per-transaction token row only for external consumers.

## 2. Cross-cutting findings

- **[D] Trigger-based capture depends on `recursive_triggers`.**
  - Stage 4, T1: REPLACE deletes other rows silently without the setting.
  - Stage 1's I-B2 capture triggers have the same exposure. Stage 1 did not
    test REPLACE [R].
  - Any trigger-based feature (I-B2 builds, change tracking) needs one
    answer: either a connection-wide `recursive_triggers=on` with an audit
    of Zova's own triggers, or generated BEFORE triggers for unique
    conflicts.
- **[D/R] Physical page paths bypass triggers but carry their effects.**
  CWAL page apply, replication apply and imposter or page-module writes
  write the log pages with the data. Stages 1, 2 and 4 rely on this.
- **[R] Revision sources must be durable and allocated.** Stage 4
  demonstrated `max+1` reuse after pruning. Stage 2 needed a counter floor
  for the same reason (marker numbers).
- **[R] Every feature adds refusal rules during membership and
  replication transitions.** Stage 2/3: holds against bind, unbind,
  promotion and disable. Stage 4: incarnation changes on schema change.
  These need one inventory, not one per feature.

## 3. Recommendation and dependency order

No feature is ready for production integration in 2.0. Each needs at least
one more prototype round. Order, by what unblocks what:

1. **Decide how trigger-based capture handles REPLACE (T1).** This is small
   and blocks items 2 and 3. It means either `recursive_triggers=on` on
   every Zova connection, plus an audit of Zova's own triggers for
   recursion, or generated BEFORE triggers per unique index. Both need a
   short experiment: an audit under the oracle, and a cost measurement of
   (b).
2. **Net-change tracking: a larger prototype.** It is the most mature
   result (complete under the oracle, cheaper for batched writes, the
   better retention semantics). Next steps:
   - build the consumer table, paging cursors, expiry and reinitialization;
   - test under CWAL multi-writer and replication;
   - refuse blob handles on tracked tables.

   Item 3 consumes this mechanism.
3. **I-B2 online index construction: a larger prototype after item 2.** It
   should reuse item 2's capture instead of its own triggers. It needs:
   - the general key predicate (composite, DESC, collation, expression);
   - testing under CWAL and fsync;
   - a decision on relying on `SQLITE_TESTCTRL_IMPOSTER`.
4. **Local durable prepared transactions (R2): further research.** This is
   independent of items 1-3. It needs:
   - the abort-after-applied guard;
   - power-loss tests;
   - a production-build overhead check;
   - membership-change refusals;
   - a decision on refuse vs wait.
5. **Failover-durable prepares: research only, after item 4.**
   1. Run X1 first. It is cheap, and it also tells whether the existing
      replication history can ever archive frames behind open windows
      [H].
   2. Then X2-X5 on the A1′ design.
   3. Then decide whether "main is never a prepare write member" is an
      acceptable product constraint. If it is not, A1 (moving node-local
      metadata out of main) becomes a prerequisite and a storage-format-16
      schema change.

## 4. What was not done

- No production integration, public API, qualification or roadmap
  execution (not authorized).
- No power-loss testing.
- No CWAL multi-writer runs for stage 1 or stage 4.
- No replicated prepare runs (stage 3 was read-only by instruction).
