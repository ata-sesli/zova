# Zova 2.0 feasibility, stage 4: transactional key-level change tracking

Date: 2026-12-09. Baseline b318906, worktree branch `exp/2.0-feasibility`.

Labels used below:
- **[D]** demonstrated here;
- **[S]** a fact established from source or documentation;
- **[R]** reasoning;
- **[H]** a hypothesis.

## 1. What was built

`experiments/2.0-feasibility/stage4/ct.c` is a standalone C harness linked
against the vendored, unmodified SQLite 3.53.4. It uses the stage 1
`sqlite3.o`, built with Zova's production flags. Nothing is integrated into
Zova.

Every scheme is a trigger program over a durable per-table state row. No
scheme allocates revisions as `max(rev)+1`.

| Scheme | Revision allocation | Log |
|---|---|---|
| `vec` | per changed row; 16-byte token per revision | append-only `(rev) -> key`, `WITHOUT ROWID`; inline retirement of revisions older than 4096, every 256 revisions |
| `ncrow` | per changed row | net change: `key -> latest rev` (`WITHOUT ROWID`) plus an index on `rev` |
| `nctxn` | one per transaction | as `ncrow` |
| `ncopt` | one per transaction | as `nctxn`, plus an integer-keyed per-table state row; the upsert skips keys already at this transaction's revision |
| `nctxn-tok` | one per transaction | as `nctxn`, plus one `(rev, token)` ancestry row per transaction (for external consumers, see §5) |

- `vec` is the production vector change program
  (`src/vector_maintenance.zig`, `changeBody` and `_zova_vector_retire`),
  moved onto a generic table with the same SQL shape: two guard selects, a
  state update with a nonce, a log insert, and the same retirement trigger.
- The per-transaction revision (`nctxn`, `ncopt`) comes from a connection
  function `_ct_txid()`. It returns a random id per transaction and is reset
  by the commit and rollback hooks. The state row is bumped only when its
  stored `txid` differs. After `ROLLBACK TO`, the state row's `txid` is
  rolled back too, so the next change takes a new, higher revision.
- Every update trigger logs the new key, and also the old key when it
  changed (PK, composite PK, or rowid change).
- Exhaustion: a `CHECK (typeof(rev)='integer' and rev < 2^63-1)` refuses
  the write instead of letting `rev+1` overflow to REAL. The vector program
  uses explicit guard selects for the same purpose.

Breakdown variants, used for timing only:
- `trig`: three triggers whose body is `select 1`;
- `rev`: a per-row state-row bump;
- `revtxn`: a per-transaction bump;
- `nctxn-noidx`: `nctxn` without the revision index;
- `other`: tracking installed on another table.

## 2. Correctness

**Oracle.** For every tracked table, before a round, it records the
consumer position (the state revision) and copies the table into an
attached snapshot database. After the round, it computes the keys whose
rows differ, using `EXCEPT` in both directions, including inserted and
deleted rows. Each such key must have a log row with `rev > position`.
Over-reporting is allowed.

**Schema** (`oracle_schema`):
- `a`: an INTEGER PRIMARY KEY, two `UNIQUE` columns, a partial unique
  index (`x WHERE v > 50`) and an expression unique index (`lower(s)`);
- `w`: a `WITHOUT ROWID` table with a composite PK and a `UNIQUE` column;
- `p`: an FK parent, with children `c` (`ON DELETE/UPDATE CASCADE`) and
  `n` (`SET NULL`);
- `r`: a rowid table without an IPK, tracked by `rowid`.

`foreign_keys=on`, WAL, `synchronous=FULL`.

**Workload.** Random statements over all tables:
- INSERT under every conflict clause, REPLACE, UPSERT (`DO UPDATE` and
  `DO NOTHING`);
- UPDATE of non-key columns, of the PK, the composite PK and the rowid,
  `UPDATE OR <clause>`;
- multi-row UPDATE/DELETE, parent deletes and key updates that cascade.

The statements run in autocommit or in explicit transactions, with nested
savepoints, random `ROLLBACK TO` and `RELEASE`, and 1 in 5 transactions
rolled back. About 23% of statements fail on constraints, deliberately.

### Results [D]

`cases.log`, `oracle.log`, `oracle-noreplace.log` (stage 4 scratch logs, not retained; the results are summarized here):

| Run | recursive_triggers | Missing keys |
|---|---|---|
| targeted cases (22) × `nctxn`, `ncrow`, `vec`, `ncopt` | on | 0 |
| targeted cases × `nctxn`, `ncrow`, `vec` | **off** | **6 cases miss** (all REPLACE/`UPDATE OR REPLACE` that delete *another* row) |
| oracle, 3 seeds × 400 rounds (~20k statements, ~8k changed keys) × `nctxn`, `ncrow`, `vec`, `ncopt` | on | **0** |
| the same × `nctxn`, `ncrow`, `vec` | **off** | 253-277 per seed (~10% of changed keys) |
| the same without REPLACE (`NOREPLACE=1`) × `nctxn`, `vec` | off | 0 |

Over-reporting was about 3.5% of reported keys: keys that changed and
changed back within a round.

The six cases that miss with `recursive_triggers` off are REPLACE
deleting rows through:
- the PK and two UNIQUE columns at once (2 missed);
- a partial unique index;
- an expression unique index;
- `UPDATE OR REPLACE`;
- a UNIQUE column of a `WITHOUT ROWID` table;
- a UNIQUE column of a rowid table.

Covered without misses in every scheme:
- PK, composite-PK and rowid changes;
- UPSERT;
- FK `CASCADE` and `SET NULL`, including a REPLACE of a parent that
  cascades;
- savepoint `ROLLBACK TO`, transaction rollback, `OR FAIL`;
- `DELETE` without `WHERE` (the truncate optimization is off when triggers
  exist).

### Are triggers sufficient?

**Not by themselves.**

- **Finding T1 — REPLACE deletions are invisible to triggers without
  `recursive_triggers`.**
  - Component: Zova (any trigger-based change tracking, including the
    existing vector history).
  - Bug: a row deleted by REPLACE conflict resolution fires no `DELETE`
    trigger, so its key is never logged.
  - Cause: SQLite fires delete triggers for REPLACE deletions only when
    `recursive_triggers` is on [S, SQLite documentation; D above]. Zova
    does not set it [S, `git grep recursive_triggers` finds nothing in
    `src/`].
  - Impact: a key-level change consumer misses deletes of other rows
    caused by REPLACE through any UNIQUE constraint or unique index.
  - Production vector history: its public write path uses
    `ON CONFLICT(collection_key, vector_id) DO UPDATE`
    (src/vector.zig:1299), so it is not affected. Raw SQL `REPLACE` on the
    private `_zova_vectors` table with a `vector_key` that collides with
    another vector's row would hit it [R]. That is not a public path.
  - Fix:
    - (a) set `recursive_triggers=on` on every connection that writes a
      tracked table. Simple, but it is connection state, and any connection
      that omits it (foreign tools, an unconfigured path) silently loses
      changes. All existing Zova triggers would need an audit for
      recursion [R].
    - (b) add generated BEFORE INSERT/UPDATE triggers that log every row
      that could conflict on each unique index (over-reporting). This
      works without connection state, but adds a lookup per unique index
      per write and needs predicates generated from partial and expression
      index definitions [R, not prototyped].
    - (c) refuse REPLACE on tracked tables. Not possible with triggers
      alone, because `ON CONFLICT REPLACE` can also come from the table's
      constraint definition [R].
  - Evidence: demonstrated; the oracle count is 0 with the setting on and
    without REPLACE, and non-zero only with REPLACE and the setting off.
- **T2 — incremental blob I/O bypasses triggers** [D, `mono`:
  `blob: changed the row=1, revisions logged=0`].
  `sqlite3_blob_write` on a tracked table changes a row without logging
  it. Zova would have to refuse or wrap blob handles on tracked tables.
- **T3 — VACUUM and rowid tables without an IPK.** SQLite documents that
  VACUUM may change the rowids of such tables [S]. No trigger fires. The
  experiment did not reproduce a renumbering in 3.53.4 (`vacuum: ...
  changed=0`) [D]. Tracking should require a declared PRIMARY KEY or an
  IPK, never an implicit rowid [R].
- **T4 — schema changes** (`ALTER TABLE ADD COLUMN` with a default,
  `DROP TABLE`, a rebuild via a new table) change visible rows or remove
  the triggers without logging per key. Treat a schema change of a tracked
  table as a new incarnation (§5) [R, not tested].
- Physical page writes do not fire triggers: CWAL page apply, replication
  apply and the stage 1/2 imposter or page-module writes. Those carry the
  log pages with them physically, so a replica's log matches its tables
  [R].

### Revision monotonicity [D, `mono.log`]

- After four transactions the state revision was 4. The consumer moved to
  4, retention deleted every log row (`floor = 4`), and the database was
  closed and reopened. The next change got revision **5**.
- Control: `max(rev)+1` gives **1** after the prune, so a consumer at 4
  would miss that change. This is the reason not to use `max+1`.
- A rolled-back transaction's revision number is reused by the next
  committed transaction. That is safe: the number was never visible.
- Exhaustion: the write that would reach 2^63-1 fails with a CHECK error,
  and the state row stays an INTEGER.

## 3. Performance

Conditions:
- Linux 7.2, x86_64;
- WAL, `synchronous=FULL`, `foreign_keys=on`;
- table `t(id integer primary key, a integer, b text(40), c blob(64))`;
- prepared statements;
- no eatmydata;
- tmpfs (`/tmp`) for CPU cost, btrfs (`/home`, zstd) for durable cost.

Each phase runs 20,000 rows:
- insert: new keys;
- update: one column, each key once (repeat=1) or ten times in a row
  (repeat=10);
- delete: all keys.

Numbers are medians over 3 runs. Batch 1 reports p50 per single-row
transaction; batch 1000 reports the mean per row. Logs: `perf-*.log` (not retained),
summarized by a scratch script (not retained).

### tmpfs: single-row transactions, p50 µs per transaction [D]

| scheme | insert | update | delete | db pages after insert (log) |
|---|---|---|---|---|
| none | 16.8 | 16.4 | 16.4–16.6 | 594 |
| other (tracking on another table) | 16.6 | 16.2 | 16.3 | 598 |
| trig (`select 1` bodies) | 16.9 | 16.5 | 16.6 | 594 |
| rev (per-row bump only) | 22.4 | 21.9 | 21.8 | 596 |
| revtxn (per-txn bump only) | 22.5 | 22.0 | 22.0 | 596 |
| nctxn-noidx | 27.8 | 27.8 | 27.4 | 653 (57) |
| nctxn | 31.9–32.3 | 36.7–37.1 | 36.1–36.5 | 710 (114) |
| ncrow | 31.7 | 36.6 | 36.1 | 710 (114) |
| **ncopt** | **31.3** | **36.4** | **35.5** | 711 (114) |
| nctxn-tok | 37.4 | 42.8 | 41.9 | 857 (114 + ancestry rows) |
| **vec** | **29.1–29.2** | **29.3–29.4** | **28.8** | 629 (32) |

### tmpfs: 1000-row transactions, mean µs per row [D]

| scheme | insert | update | delete |
|---|---|---|---|
| none | 1.28–1.29 | 0.88–0.89 | 0.88–0.90 |
| other | 1.28 | 0.88 | 0.89 |
| trig | 1.71 | 1.01 | 0.99 |
| rev (per-row bump) | 2.86 | 2.35 | 2.42 |
| revtxn (per-txn bump) | 2.16 | 1.77 | 1.80 |
| nctxn-noidx | 3.76 | 3.58 | 3.40 |
| nctxn | 4.49 | 5.44–5.64 | 5.03–5.17 |
| ncrow | 5.00 | 5.71 | 5.62 |
| **ncopt** | **3.87** | **4.72** | **4.56** |
| nctxn-tok | 4.69 | 5.53 | 5.25 |
| **vec** | **6.13–6.30** | **6.08–6.36** | **5.77–5.85** |

### tmpfs: 1000-row transactions, each key updated 10× in a row, mean µs per row [D]

| scheme | update |
|---|---|
| none | 0.92 |
| nctxn | 5.04 |
| **ncopt** | **2.92** |
| **vec** | **6.28** |

### Cost breakdown

Batched insert, per row, from the variants above [D]:

| component | µs/row |
|---|---|
| trigger dispatch, 3 triggers | +0.43 |
| revision allocation, per row | +1.15 |
| revision allocation, per transaction | +0.45 |
| net-change log upsert, no index | +1.60 |
| revision index maintenance | +0.73 (insert); about +1.9 on update/delete, where the old index entry is deleted and a new one inserted |
| repeated keys: `ncopt` skips the log write for a key already at this transaction's revision | update falls from 4.72 to 2.92 µs per row |
| vector program total (two guard selects, nonce, state update, log append, retirement) | +4.8 to +5.2 |

- **Disabled or opt-in overhead.** A table that is not tracked pays
  nothing: `other` equals `none` within noise. Tracking is per table,
  because the triggers exist only on tracked tables.
- **Storage.**
  - The net-change log holds one row per distinct key changed since the
    floor, plus the revision index: 102-114 pages for 20,000 keys (about
    17-19% of this table).
  - The vector log holds a fixed window of about 4096-4352 revisions
    (32 pages) and drops older history whatever the consumers' positions.
  - The per-transaction ancestry rows (`nctxn-tok`) add about 7 pages per
    1000 transactions until they are pruned.

### btrfs (zstd, fsync with `synchronous=FULL`), 3 runs [D]

| scheme | single-row p50 µs, insert / update / delete | 1000-row batch µs/row, insert / update / delete |
|---|---|---|
| none | 4932 / 4658 / 4482 | 8.54 / 10.35 / 9.60 |
| nctxn | 5041 / 5214 / 5185 (1.02-1.16×) | 12.95 / 14.21 / 13.32 |
| ncopt | 5119 / 5327 / 5140 (1.04-1.15×) | 12.45 / 12.54 / 11.46 |
| vec | 5115 / 5213 / 5191 (1.04-1.16×) | 13.62 / 12.10 / 12.71 |

- With a single row per transaction, fsync dominates. All three schemes
  cost 2-16% over untracked and are indistinguishable from each other.
- Batched btrfs numbers are noisy: `none` update is slower than `none`
  insert. They show `ncopt` at or below `vec`, but within about 10%.

### Retention cleanup [D]

`delete from log where rev <= floor` through the revision index, removing a
quarter of the log rows (tombstones and live keys) in one transaction:

| log rows | rows pruned | tmpfs | btrfs |
|---|---|---|---|
| 20,000 | 5,000 | 4.1 ms (0.81 µs/row) | 17.7 ms (3.55 µs/row) |
| 100,000 | 25,000 | 15.1 ms (0.60 µs/row) | 44.8 ms (1.79 µs/row) |

Pruning is batched, off the write path. The vector program instead
retires 256 rows inline in the write that crosses each 256-revision
boundary.

## 4. Comparison

| | vector program (`vec`) | net change (`ncopt`) |
|---|---|---|
| Completeness | same trigger events; both need `recursive_triggers` for REPLACE (T1) [D] | same [D] |
| What a consumer reads | every change, repeated keys included, in revision order | each changed key once, with its latest revision |
| History bound | fixed window of 4096 revisions; a consumer behind it reinitializes, even when it is the only one and is active | follows consumer positions; a stalled consumer holds the log until it expires |
| Storage | about 4.3k log rows, independent of table size | distinct keys changed since the floor (≤ table size + tombstones) |
| Tracking overhead, single-row txn, tmpfs | +12.4 to +12.9 µs | +14.5 to +20 µs (**worse**) |
| Tracking overhead, batched, tmpfs | +4.9 to +5.2 µs/row | +2.6 to +3.8 µs/row (**25-47% lower**) |
| Repeated keys (10×), batched | +5.4 µs/row | +2.0 µs/row (**63% lower**) |
| Single-row txn on btrfs | +4 to +16% | +4 to +15% (same) |
| Ancestry for external consumers | token per revision, built in | optional per-transaction token row; +5 µs per single-row txn, about +0.1-0.2 µs/row batched |

Why net change is not cheaper for single-row transactions [D, from the
breakdown]:
- the state-row bump costs the same either way (one per transaction);
- each update or delete of an existing key moves its entry in the revision
  index (a delete plus an insert);
- the vector log appends at the right edge of one b-tree.

Net change wins when a transaction touches many rows. The per-transaction
revision then removes most allocation cost, and repeated keys skip the
write.

## 5. Minimum durable consumer-position mechanism (design, not built)

The consumers in scope are long-running index builds (stage 1, I-B2) and
migrations. Both live inside the same database as the table they consume.

**State, per tracked table, in the table's own member:**
- `incarnation` (16 random bytes);
- `rev` (allocated, never derived from the log);
- `floor` (every log row with `rev ≤ floor` may be gone).

**Consumer row** `_zova_change_consumers(table, name, incarnation,
position, expires_after, last_ack)`:
- `position` is the revision through which the consumer has processed
  changes. With per-transaction revisions, paging inside a revision needs
  `(rev, key)` as the cursor; the stored position is always a whole
  revision.
- **Internal consumers** update their row in the same transaction as their
  output (index entries, migrated rows). A file-level restore or copy then
  rewinds both together, so no token is needed [R].
- **External consumers** keep their position outside the database. They
  need ancestry verification: the per-transaction `(rev, token)` row
  (`nctxn-tok`, cost in §3). On resume they present
  `(incarnation, rev, token)`. If `token(rev)` differs, history was
  replaced, for example by a restore that reused revision numbers [R; the
  vector API does the same per revision, `SourceChanged`,
  src/vector_maintenance.zig:170-190].

**History exhaustion:**
- At 2^63-1 the CHECK refuses writes [D].
- Recovery: mint a new incarnation with `rev = 0`. Every consumer
  reinitializes.
- Practically unreachable at 10^6 transactions per second (~292,000 years).

**Retention and tombstone reclamation:**
- `floor = min(position)` over unexpired consumers. With no consumers,
  `floor = rev`.
- Prune with `delete from log where rev <= floor` through the revision
  index. Both tombstones (keys no longer in the table) and live keys go:
  a consumer at or past the floor never needs them.
- Pruning runs in batches when a consumer advances, not per write.
- Cost: §3 (prune row).
- Unlike the vector window, retention follows consumers. A stalled
  consumer therefore holds the log, which is why expiry exists.

**Expired consumers:**
- A consumer expires when `rev - position` exceeds a per-consumer limit,
  or when `last_ack` is older than its lease. Expiry marks the row expired
  and excludes it from `floor`.
- The consumer's next read returns `ConsumerExpired` (the
  `HistoryUnavailable` analogue) and it must reinitialize.
- Expiry is a durable write, so it is crash-safe.

**Incarnation changes.** A new incarnation is minted when:
- tracking is enabled after being disabled;
- the table is dropped and recreated;
- the table's schema changes (T4);
- tracking history is replaced by a copy that does not carry it.

A consumer whose stored incarnation differs reinitializes.

**Safe reinitialization:**
1. In one write transaction, register or reset the consumer with
   `position = R`, the current `rev`. This pins `floor ≤ R` before
   anything is read.
2. Scan the table in key ranges, in any number of later read
   transactions.
3. Process changes with `rev > R`.

Every change committed after step 1 has `rev > R`, because revisions are
allocated in commit order under the member's write lock. A row the scan
saw in a newer state is processed again: over-reporting, allowed. A row
the scan saw in an older state has a change with `rev > R`. So the
consumer converges without holding a read transaction across the whole
scan [R; this is the stage 1 I-B2 pattern].

**CWAL multi-writer and replication:**
- Triggers can only write their own schema, so the state and log live in
  the tracked table's member.
- Revisions are per member and serialized by that member's write lock [R].
- Physical replication carries the state, log and consumer rows, so a
  promoted standby continues the same incarnation and revisions [R].

## 6. Failures during the stage, and differences from the proposal

Failures:
- A harness bug: `count(distinct k1, k2)` is invalid SQL. It was replaced
  by a subquery.
- No correctness failure other than T1 appeared. T1 was diagnosed by the
  targeted cases (only REPLACE deleting another row misses) and confirmed
  by the `NOREPLACE` oracle run (0 misses).

Differences from the proposal:
- The comparison with the vector history used its SQL program
  transplanted onto a generic table, not the vector API.
- `ncopt` (per-table integer-keyed state row, skip-unchanged upsert) was
  added after the first measurements, to give net change its best case.
- The consumer-position mechanism is designed, not built. The brief allows
  this unless it is needed for the central question, and it is not.

## 7. Remaining uncertainties

- Fix (a) vs (b) for T1 is undecided. Option (b) is not prototyped and its
  cost is unknown.
- Not tested under CWAL multi-writer: per-member revision ordering under
  concurrent commits to different members.
- Paging cursors (`(rev, key)`) and the consumer table are designed, not
  built.
- T3 was not reproduced; it relies on documentation.
- The vector comparison is a transplant of its SQL onto a generic table,
  not a measurement of the vector API (whose rows also carry vector
  payloads).

## 8. Did the central assumption survive?

**Partly.**

- **Correctness: yes, with one condition** [D]. Trigger-based net change
  is complete under the state-difference oracle (0 missing in about 80k
  randomized statements across four schemes and 22 targeted cases). This
  covers PK, rowid and composite-key changes, REPLACE across multiple,
  partial and expression unique indexes, UPSERT, FK cascades, savepoints
  and rollback. The condition: `recursive_triggers` must be on, or REPLACE
  deletions must be captured another way (T1). The existing vector program
  has the same dependency.
- **Revision safety: yes** [D]. A durable allocated counter stays monotonic
  across pruning and reopen; `max+1` does not.
- **"Materially lower overhead than the existing implementation": only for
  multi-row transactions.**
  - Batched: 25-47% less tracking overhead, 63% less with repeated keys
    [D, tmpfs].
  - Single-row transactions: slightly more on tmpfs, equal on durable
    storage, where fsync dominates [D].
- **The larger gains are semantic** [R]:
  - retention follows consumers instead of a fixed 4096 window;
  - a consumer reads each key once.

  Both matter more to long-running index builds and migrations than the
  per-row cost.

Not built: the consumer table, paging cursors, and the T1 fix (a) or (b).
