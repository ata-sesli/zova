# Zova 2.0 feasibility, stage 1: I-B online index construction

Date: 2026-12-09. Branch `exp/2.0-feasibility` (worktree
`314-mw-engine-f0c28d`), baseline `origin/main` b318906 (2026-12-09).
Nothing committed or pushed. Prototype: `experiments/2.0-feasibility/stage1/ib.c`
(C, linked against the vendored SQLite 3.53.4 amalgamation built unmodified
by `build-sqlite.sh`; no Zova code changed for this stage).

## Architecture investigated

The proposal (I-B): build an index by growing a partial index whose
predicate widens batch by batch, so that SQLite itself maintains the part
already built while the builder fills the rest.

1. **Start (one short write transaction).** Create the index as a partial
   index whose predicate covers nothing (`WHERE 0`) — a stub — and transfer
   its catalog row into place with `writable_schema`, so every connection's
   next statement sees an index that SQLite maintains for rows inside the
   predicate. No table scan.
2. **Population.** An *imposter* table (`SQLITE_TESTCTRL_IMPOSTER`) over the
   index b-tree lets the builder insert index entries directly as rows of a
   WITHOUT ROWID table.
3. **Widening.** Per batch, one write transaction: insert the batch's entries
   through the imposter, then rewrite the predicate in `sqlite_schema` to
   cover the batch and bump the schema cookie. Rows covered by the predicate
   are maintained by SQLite from then on.
4. **Finish.** Rewrite the SQL without a predicate.

Two predicate orders were built:

- **I-B (rowid order)**: predicate `rowid < R`. Batches walk the table in
  rowid order; each batch's entries land at random positions in the index.
- **I-B2 (index-key order), new during this stage**: the start transaction
  also installs change-capture triggers (`_ib_chg` rowids, `_ib_chgk(k, rid)`
  current keys). A read transaction on the start snapshot sorts `(key, rowid)`
  into a temp run table (no exclusion). Each batch appends the unchanged run
  rows in `[pos, pos+n)` plus changed rows whose current key falls in the
  batch's key range, then widens `a IS NULL OR (a, rowid) < (k, r)` (NULLs
  first). Entries arrive in index order, so they append. Resume after an
  interruption rebuilds the run from a fresh snapshot after clearing the
  change logs.

## Correctness experiments and results (demonstrated)

Oracles: index contents equal to a fresh `CREATE INDEX` over the same rows
(logical entries and order), query results through the index equal to a full
scan, `pragma integrity_check`. Byte-identical b-trees not required.

- **No full scan at start**: start = stub + catalog transfer; measured start
  exclusion well under one batch (I-B2's start also creates 3 triggers and
  2 tables).
- **Every intermediate state valid**: integrity and query checks after every
  batch, with concurrent writers: `bad_checks=0` throughout.
- **Cookie invalidation**: other connections (separate handles, prepared
  statements cached) pick up each widened predicate on their next statement;
  their writes inside the predicate are maintained, verified by the final
  equality check.
- **Concurrent insert/update/delete and boundary moves**: writers inserting,
  deleting, updating the key, and moving rows across the batch boundary
  (`UPDATE ... SET id` rowid moves). Pass for I-B on every kind below; I-B2
  pass at 20k rows / 2 writers and 50k rows / 3 writers.
- **Resume after interruption**: 8 SIGKILLs at random points of an I-B build
  (plus I-B2's simulated restart after batch 7): every restart resumed and
  finished with a correct index.
- **Index kinds (I-B)**: single column (`a`); composite with collation and
  DESC (`b COLLATE NOCASE DESC, a`); expression
  (`lower(b), a % 7, substr(b,1,2) COLLATE NOCASE`); partial (`a WHERE c > 0.5`,
  the user's predicate AND'ed with the widening predicate); index on a
  WITHOUT ROWID table with a two-column primary key (`v` on `w(k1, k2)`):
  all pass.
- **Negative controls**: sabotaged builds (a skipped batch row, a missing
  maintenance window) were detected by the oracles.

### Failures during the stage and their diagnosis

1. *I-B2 lost rows under concurrent writers.* The update trigger was
   `AFTER UPDATE OF a`; rowid moves (`UPDATE OR IGNORE ... SET id`) were not
   captured. Fix: `AFTER UPDATE OF a, id`. Re-run passed.
2. *I-B2 took >4.5 min at 1M rows.* Each batch join-scanned all of
   `_ib_chg`. Fix: the key-ordered `_ib_chgk(k, rid)` range scan per batch.
3. *I-B2 integrity "wrong # of entries" at ≥500k rows.* `_ib_chgk` was
   `WITHOUT ROWID` with `PRIMARY KEY(k, rid)`; PK columns of a WITHOUT ROWID
   table are NOT NULL, so `INSERT OR IGNORE` silently dropped changes whose
   key was NULL. Found by diffing index vs table: only NULL-key rows were
   missing. Fix: rowid table + index, `SELECT DISTINCT`.

Lesson: the capture tables must be able to represent every key value the
index can hold (NULLs, all collations, expression results).

## Unique indexes (investigated separately)

- **Progressive semantics rejected.** With a partial unique index widening
  over time, uniqueness applies only inside the predicate: a duplicate is
  accepted or rejected depending on the batch boundary, and `REPLACE` deletes
  a conflicting row only if it is already covered. Demonstrated: early
  rejections and REPLACE deletions that `CREATE UNIQUE INDEX` (which fails
  atomically or succeeds) would not produce.
- **Deferred uniqueness (U3) works.** Build the index non-unique (I-B), with
  triggers recording touched keys; validate uniqueness with a read
  transaction on a snapshot (no exclusion); in the final exclusive step,
  recheck only the keys touched since the snapshot and flip the SQL to
  `UNIQUE`. 100k rows, 2 writers: validation 30-36 ms (read only), final
  exclusion 0.8-2.2 ms. An injected duplicate was caught (build refused, no
  premature unique behavior). During the build writers see non-unique
  semantics, which is the existing behavior without the index.

## Performance (conditions: tmpfs, ReleaseFast-equivalent `-O2`, 1 builder +
writer thread(s) at a paced rate; batch budget 50 ms, pace 500 µs; baseline
writer ~1430 tx/s)

| | rows | total | exclusions | excl max | excl sum | writer tx/s | writer p99 | index | WAL max | builder WAL written |
|---|---|---|---|---|---|---|---|---|---|---|
| CREATE INDEX | 1M | 0.9 s | 1 | 930 ms | 930 ms | stalls 930 ms | — | 11.41 MB | 15.1 MB | 14.9 MB |
| I-B rowid | 1M | 31.4 s | 308 | 73 ms | 15.6 s | 684 | 53.7 ms | 12.68 MB | 7.7 MB | 868-911 MB |
| I-B2 key | 1M | 3.46 s | 26 | 78.6 ms | 1.14 s | 921 | 0.24 ms (p999 78.9) | 13.01 MB | 19.75 MB | 45.3 MB |
| CREATE INDEX | 3M | 3.14 s | 1 | 3132 ms | 3.13 s | stalls 3.1 s | — | 35.35 MB | 39.1 MB | — |
| I-B rowid | 3M | 174 s | 1698 | 77 ms | 86.4 s | 706 | — | 39.5 MB | 9.9 MB | — |
| I-B2 key | 3M | 10.24 s | 66 | 72 ms | 3.20 s | 976 | — | 40.3 MB | 56.5 MB | 134 MB |

- I-B2's snapshot sort (1.16 s at 1M, 3.8 s at 3M) holds no exclusion.
- **Writer insert cost while a build runs** (per row, triggers + partial
  index maintenance): I-B 12.4-22.4 µs; I-B2 1.0-1.1 µs.
- **Why I-B is slow**: random-position inserts dirty most leaf pages on every
  batch, so the builder rewrites the index ~70× through the WAL (868-911 MB
  written for a 12.7 MB index). Cache size (2 MB vs 256 MB) made no
  difference. A 200 ms budget cut I-B total to 4.7 s but made the exclusion
  max 220 ms.
- **Readers**: read latency unaffected in every mode (p99 ≈ 0.16-0.2 ms).
- **Schema reload** per cookie bump per connection (32 cached statements):
  152 schema objects 0.78 ms, 1502 objects 4.21 ms. Every batch pays this on
  every connection, so batch count × connections × schema size is the cost;
  I-B2's few batches (26 at 1M) keep it small, I-B's many (308) do not.
- **Index size**: I-B/I-B2 indexes are 3-14% larger than `CREATE INDEX`'s
  (no bulk-load packing).
- Batch budgets are cooperative: exclusion max overshot the 50 ms target by
  up to 57% (78.6 ms) because a batch cannot be preempted.

## Differences from the proposal

- Rowid-order I-B is correct but not viable at scale (WAL write
  amplification ~70×, writer cost ×10-20). The key-order variant I-B2 is the
  viable form; it adds change-capture triggers and a snapshot sort to the
  proposal.
- Unique indexes need deferred validation (U3), not progressive widening.

## Uncertainties / not tested

- I-B2 validated only for a single-column BINARY ASC key with NULLs. Other
  kinds need a lexicographic OR-chain predicate (DESC, collation, expression
  terms, composite keys); untested. I-B (rowid order) covered all kinds.
- Triggers on user tables are visible to users (`sqlite_schema`) and fire
  for every connection; interaction with user triggers, `recursive_triggers`
  and Zova's own schema checks was not examined.
- Imposter tables are a test-control interface (`SQLITE_TESTCTRL_IMPOSTER`);
  production use depends on the bundled SQLite keeping it.
- Run on tmpfs; no fsync cost included.
- CWAL interaction (cookie bumps across members, schema reload under CWAL
  windows) not tested: the prototype is plain SQLite WAL.

## Did the assumption survive?

Partly. "A partial index can be widened online with short exclusions and
correct intermediate states" — **yes, demonstrated** (both orders, with
concurrent writers and kills). "It is cheap enough" — **only in key order
(I-B2)**: 3.7× CREATE INDEX's total time with exclusions ≤ 79 ms instead of
one 0.9-3.1 s stall. Progressive unique semantics — **rejected**; deferred
validation (U3) works.
