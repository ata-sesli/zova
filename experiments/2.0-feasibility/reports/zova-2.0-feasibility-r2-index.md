# Zova 2.0 feasibility, round 2: online index construction (I-B2, generalized)

Labels:
- [D] demonstrated;
- [S] source-established;
- [R] reasoning;
- [H] untested hypothesis.

Harness: `experiments/2.0-feasibility/round2/ixg.c`. It includes `nc.c`
for change tracking. Logs are in `experiments/2.0-feasibility/round2/logs/ixg*.log`.

Conditions:
- bundled SQLite 3.53.4 with the preupdate hook enabled;
- WAL, `synchronous=full`;
- 20,000 rows;
- two writer threads issuing random autocommit writes every 150 µs;
- batches of 200 entries with a 3 ms pause between them;
- a builder restart (re-register plus a new snapshot run) after batch 5;
- tests under `nice -n 19 eatmydata`.

## 1. What changed from round 1

Round 1 validated I-B2 only for one BINARY ASC column. It used
hand-written range predicates and its own rowid change tables.

The generalized builder:

1. **Derives the entry layout** from `PRAGMA index_xinfo` of the same
   index created on an empty in-memory copy of the schema:
   - key expressions or columns;
   - collation and direction of every column;
   - the trailing rowid, or the PRIMARY KEY columns of a WITHOUT ROWID
     table. SQLite omits PK columns that are already keys, and their
     direction is the PK's.

   Expression text came from the spec here. Production can take it from
   the `CREATE INDEX` text with SQLite's tokenizer: `src/zova_sqlite.c`
   already includes the amalgamation [S]. The text could also be
   regenerated from the parsed index.

2. **Coverage predicate.** It is `[W AND] entry <_index bound`: a
   lexicographic comparison expanded per column with explicit `COLLATE`,
   direction and SQLite's NULL placement (first for ASC, last for DESC).
   Every atom is guarded so that the predicate is never NULL: under `NOT`
   a NULL would silently exclude rows. Bound literals come from `quote()`
   of the entry values, so REAL bounds round-trip.

3. **Takes changes from the generic net-change log** (round-2 tracking,
   `pre2`) instead of build-private triggers:
   - the builder registers at the head;
   - every batch consumes the log into a builder-private
     `temp._chg(pk → present, current entry)`, in its own write
     transaction.

   Each batch inserts, through an imposter on the index b-tree:
   - the snapshot-run slice minus changed rows;
   - plus changed rows whose current entry is in `[lo, hi)`.

   Writers pay only the generic tracking cost.

4. **Deferred uniqueness:**
   1. Build non-unique.
   2. In a read transaction at revision V, count duplicate key groups:
      `GROUP BY` key expressions with their collations, NULL keys
      excluded, partial predicate applied.
   3. In the final write transaction, consume the changes since V. For each
      changed, present row with non-NULL keys, count equal keys through the
      index.
   4. Declare `UNIQUE` (writable schema plus a `schema_version` bump) only
      if both checks are 0.

   No writer is excluded during the scan.

## 2. Results [D]

### Index shapes

| Spec | Entry layout (from xinfo) | Runs | Result |
|---|---|---|---|
| comp | `b NOCASE DESC, a, c DESC, +rowid` | 3 seeds | all checks pass |
| expr | `lower(b), (a % 7) DESC, substr(b,1,2) NOCASE, +rowid` | 3 | pass |
| partial | `a, b, +rowid WHERE c > 0.5` | 3 | pass |
| real | `c DESC, a, +rowid` on a rowid table without IPK (REAL keys incl. integral reals, NULLs) | 3 | pass |
| wr | `a DESC, b NOCASE, +k1 NOCASE, +k2 DESC` (WITHOUT ROWID, `PRIMARY KEY(k1 NOCASE, k2 DESC)`) | 3 | pass |
| wrkey | `k2, a, +k1 NOCASE` (PK column inside the key) | 3 | pass |

Each run checks:
- `PRAGMA integrity_check` after every batch and at the end. It verifies
  that every qualifying row has its entry and that entry counts match.
- At the end, the b-tree in its own order (imposter scan) equals the
  qualifying rows sorted by the index's `ORDER BY` semantics: content,
  order, collation and NULL placement.

Totals: 0 integrity failures and 0 content/order differences. About 80
batches per run, 4,500-14,600 concurrent writer statements, and 0 writer
errors.

### Uniqueness

Unique specs:
- `uab`: `UNIQUE(a, b NOCASE)`;
- `upart`: `UNIQUE(a) WHERE c > 0.5`;
- `uexpr`: `UNIQUE(lower(b))` on WITHOUT ROWID.

Each was run with 4 injections × 2 seeds. The injected row is equal under
the index comparison but has different bytes: `upper(b)`.

| Injection | Expected | Observed (6 runs each) |
|---|---|---|
| none | declared | declared; `integrity_check` (which checks uniqueness) passes afterwards |
| duplicate before the scan | refused by the scan | refused, `scan_dups=1` |
| duplicate after the scan | refused by the late check | refused, `late_dups=1` |
| duplicate inserted and deleted after the scan | declared | declared |

Every decision matched a brute-force `NOT INDEXED` duplicate count run in
the same final transaction.

A first unique run used a weak random generator that created real
duplicates. All 24 runs were then correctly refused, with oracle
agreement, but that exercised only the scan path. The values were made
collision-free and the table above is the rerun.

### Negative controls on `comp`

| Fault | Detected as |
|---|---|
| coverage predicate ignores DESC | `row N missing from index` after the first batch, then a duplicate-entry insert |
| builder skips the change log | dozens of `row N missing from index` |

## 3. CWAL integration [S/R, not run on CWAL]

### Writable schema

- The CWAL authorizer denies the `writable_schema` PRAGMA for application
  statements but lets internal operations through (`conn.internal`,
  src/cwal/cwal.zig `authorize`).
- `sqlite3_db_config(SQLITE_DBCONFIG_WRITABLE_SCHEMA)` is an API call, not
  a statement.
- Zova's migrations already use the documented writable-schema procedure
  with a `schema_version` bump (src/database/migration.zig:185-215).

### Imposter

- `SQLITE_TESTCTRL_IMPOSTER` is compiled in: no `SQLITE_UNTESTABLE` in
  build.zig.
- It is a test interface. Production can implement the entry append in
  `src/zova_sqlite.c` with internal b-tree calls instead [R].

### Transactions

- The table, its index, the tracking state and the log are in one member.
  Every batch is therefore a single-member write transaction [R].
- A batch on a member with a pending prepare (R2) is refused by the hold
  (Busy) until resolution. A prepared write therefore never straddles a
  predicate change [R from stage 2].

### Replication

- Batches are ordinary page writes: index pages and `sqlite_schema`
  changes ship in envelopes [S].
- Standbys see the same partial predicate as the source at each cut [R].

### Costs and risks

- Every batch bumps `schema_version`. Every connection then reparses the
  schema and Zova's statement caches re-prepare [S]. Round 1 measured the
  reload cost per bump per connection; batch size trades exclusion time
  against reparses.
- The builder's private `temp._chg` is scanned with the range predicate
  each batch: O(changed rows) per batch [R]. Production should keep it
  ordered by entry, for example as a WITHOUT ROWID temp table with the
  index's collations, and pop the entries below `hi`.

## 4. What survived and what is open

- **Survived [D]:** key-order online build for composite, DESC, collated,
  expression, partial, rowid-only and WITHOUT ROWID indexes (including a
  PK column inside the key), with restarts and concurrent writers.
- **Survived [D]:** deferred uniqueness for composite, collated, partial
  and expression unique indexes, with late duplicates.
- **Survived [D]:** driving the build from the generic net-change log.
- **Not measured:**
  - performance at scale for the generalized shapes. Round 1 measured
    only the single-column case;
  - writer cost of evaluating long coverage predicates;
  - fsync behavior;
  - process kills (round 1 covered kills for single-column I-B2);
  - a CWAL run.
- **Open for production:**
  - expression-text extraction;
  - replacing the imposter with an internal append;
  - dropping the index on a refused unique build;
  - `ANALYZE` and query-planner behavior of the half-built partial index.
    The planner uses it only when a query's WHERE implies the coverage
    predicate.
