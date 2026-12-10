# Zova 2.0 feasibility, round 2: change tracking

Branch `exp/2.0-feasibility` (baseline b318906), nothing committed.

Labels:
- [D] demonstrated by an experiment here;
- [S] established from source;
- [R] reasoning;
- [H] untested hypothesis.

Harnesses:
- `experiments/2.0-feasibility/round2/nc.c`: capture mechanisms, targeted
  cases, randomized oracle, probes and benchmark.
- `experiments/2.0-feasibility/round2/cons.c`: consumer positions, paging,
  incarnations, retention, and a concurrent convergence oracle.

Build and conditions:
- Bundled SQLite 3.53.4 (`vendor/`), built with the same flags as
  round 1. A second object `build/sqlite3-pre.o` adds
  `-DSQLITE_ENABLE_PREUPDATE_HOOK`. Vendored source is unchanged.
- Everything runs on the ncopt base from round 1:
  - a per-table state row;
  - per-transaction revisions;
  - a key → latest-revision log with a revision index.
- Benchmarks:
  - tmpfs, WAL, `synchronous=full`, 20,000 rows;
  - single-row transactions and 1000-row transactions;
  - 3 repetitions, median reported;
  - no eatmydata.
- Tests ran under `nice -n 19 eatmydata`.

## 1. Capture mechanisms for changes triggers do not see

### Mechanisms compared

| Name | What it adds to the ncopt triggers |
|---|---|
| `base` | nothing (`recursive_triggers` off; known incomplete) |
| `rec` | `PRAGMA recursive_triggers=on` on every connection |
| `before` | generated BEFORE INSERT/UPDATE triggers. For each non-PK unique index, they log the keys of rows that conflict with the new row: partial predicate on both rows, the same expression, same collation |
| `pre` | preupdate hook. It buffers the keys of DELETE events on tracked tables per connection. Every AFTER trigger of the table drains the buffer into the log via `json_each(_ct_drain('T'))`. The rollback hook clears the buffer. The commit hook vetoes the commit if a buffered event came from an incremental blob write |
| `pre2` | as `pre`, but insert/update drain only in separate triggers guarded by `WHEN _ct_pending('T')` |

Why `pre` keeps transactional semantics [S/R]:
- The hook only buffers in memory.
- The log write happens in the AFTER trigger of the same statement, so it is
  inside that statement's journal and savepoint.
- SQLite runs REPLACE conflict deletions before the row write. The row
  write fires the table's AFTER INSERT/UPDATE trigger in the same
  statement, which drains the buffer.
- Leftovers can come only from a statement that failed after the delete
  and before its trigger. Its changes were rolled back, so draining them
  later over-reports, and the commit hook discards them.
- The oracle saw 0 leftovers.

### Correctness

| Test | base | rec | before | pre / pre2 |
|---|---|---|---|---|
| 14 targeted cases (PK moves, REPLACE via PK/unique/partial/expression/WITHOUT ROWID/rowid-table, UPDATE OR REPLACE, FK cascade, failed statement, savepoint rollback) | 6 miss | 0 | 0 | 0 / 0 [D] |
| oracle, 3 seeds × 400 rounds (~20k statements, ~1,550 failing; ~8k changed keys), savepoints, statement failures, rollbacks | 253-277 missing per seed | 0 | 0 | 0 / 0 [D] |
| over-reporting (reported / changed keys) | — | +3.5% | +20% | +3.5% [D] |
| incremental blob write on a tracked table | silent: committed, 0 revisions | silent | silent | **commit refused** (`SQLITE_CONSTRAINT`), row unchanged, both autocommit and explicit txn [D] |
| `sqlite3_blob_open(..., write=1)` consults the authorizer | no (0 calls) [D] | | | |
| user AFTER UPDATE trigger that updates its own table | v=2 | **v=5 (recurses)** [D] | v=2 | v=2 |

Notes:
- `before` over-reports because it logs every row that *could* conflict.
  Under IGNORE/ABORT or DO UPDATE, nothing is deleted.
- Over-reporting is harmless for consumers: they re-read the row.

### Performance (tmpfs)

Single-row transactions show p50 µs per transaction. Batches of 1000 show
mean µs per row. Ratios are against `none`.

Table with an IPK and one secondary unique index (`uniq=1`):

| | none | base | before | pre | pre2 |
|---|---|---|---|---|---|
| insert, 1-row txn | 21.2 | 35.9 | 37.6 | 37.5 | 36.7 |
| update, 1-row txn | 16.1 | 35.9 | 38.2 | 37.7 | 37.2 |
| delete, 1-row txn | 20.9 | 39.9 | 40.0 | 43.1 | 45.2 |
| insert, batch | 2.21 | 5.36 | 7.01 | 6.61 | 6.01 |
| update, batch | 0.88 | 4.91 | 7.39 | 6.50 | 5.81 |
| delete, batch | 1.54 | 5.42 | 5.64 | 7.61 | 9.78 |

Without a secondary unique index (`uniq=0`), batch µs/row:

| | none | base | before | pre | pre2 |
|---|---|---|---|---|---|
| insert | 1.27 | 3.98 | 3.98 | 5.19 | 4.75 |
| update | 1.01 | 4.96 | 4.79 | 6.14 | 5.67 |
| delete | 0.74 | 4.75 | 4.52 | 6.42 | 8.25 |

`rec` matched `base` within 0-5% in every cell of the first run (table in
`experiments/2.0-feasibility/round2/logs/perf.log`).

Cost of the mechanism where it is not used [D, first run]:

| Configuration | Ratio vs `none`, all 12 cells |
|---|---|
| compile flag only (`nonepre`) | 0.98-1.03 |
| hook registered, writes to an untracked table (`other`) | 0.98-1.05 |

Within run-to-run noise.

Interpretation:
- `pre` adds 0.6-1.7 µs/row over `base` on batched insert and update.
  That is the drain statement on an empty buffer.
- `pre2` removes part of that.
- Deletes cost more: every delete formats JSON in the hook and parses it
  in the drain.
- The best combination [R, not measured] is:
  - deletes drain only, as in `pre`;
  - insert/update drain under the `WHEN` guard, as in `pre2`;
  - a binary key buffer exposed through a table-valued function instead
    of JSON.

  Expected cost: about 0.3-1 µs/row above `base` [H].

### Facts about Zova [S]

- Bundled SQLite build flags do not include `SQLITE_ENABLE_PREUPDATE_HOOK`
  or the session extension (build.zig). Nothing else in Zova uses the
  preupdate hook.
- Zova opens blobs read-only only (`sqlite3_blob_open(..., 0, ...)`,
  src/sqlite.zig:742).
- `include/zova.h` and `include/zova_plugin.h` expose no raw `sqlite3*`.
  Incremental blob writes are therefore not reachable through Zova's public
  surface. I did not audit every extension path exhaustively.
- CWAL already owns `sqlite3_commit_hook`/`rollback_hook`
  (src/cwal/cwal.zig:2753-2754). A blob veto must be folded into CWAL's
  commit hook, not installed beside it.
- Zova does not set `recursive_triggers`. Turning it on changes the
  behavior of users' own triggers [D above]: a public SQL behavior change.

### Selection

**Selected: the preupdate hook, `pre` for deletes plus `pre2` for
inserts/updates, with the blob veto.**

Reasons:
- It is complete in every test [D].
- It does not change user trigger semantics [D].
- It costs nothing measurable on untracked tables or from the compile
  flag [D].
- It turns the otherwise silent blob bypass into a refused commit [D].
- It needs no per-index code generation.

Costs:
- `SQLITE_ENABLE_PREUPDATE_HOOK` becomes a build flag of the bundled
  SQLite. That is a build-configuration change, not a vendored-source
  change. It touches every distribution that compiles SQLite: the Zig
  build, generated C, the `zova-sys-<platform>` crates and WASM.
  **It needs approval.**
- The preupdate hook is one slot per connection. Zova owns its
  connections, so that is acceptable.
- Production needs a per-table hash lookup and a binary buffer.

Fallbacks:
- `before` is the fallback if the flag is not approved:
  - complete [D];
  - zero extra cost without secondary unique indexes;
  - +1.6-2.5 µs/row with one;
  - over-reports 20%;
  - needs a generator for expression, partial and collated unique
    indexes;
  - must be regenerated on index DDL, so a schema-hash change must count
    as an incarnation change;
  - does not cover blob writes. Those stay unreachable only because Zova
    exposes no writable blob path.
- `rec` is rejected: it changes user-visible trigger semantics.

## 2. Consumers, paging, incarnations, retention (`cons.c`)

### State

Per tracked table, `_ct_st_T` holds:
- `incarnation` (16 random bytes);
- `rev`;
- `txid`;
- `floor`.

Consumers live in `_ct_cons(tbl, name, incarnation, pos, expired,
lag_limit, lease_ms, last_ack_ms)`.

### Operations

All of these are built.

**Register:**
- One `BEGIN IMMEDIATE` transaction reads the head R and writes the
  consumer row with the current incarnation and `pos = R`.
- Because the consumer is registered before the scan, the floor cannot
  pass R while the consumer reinitializes.

**Reinitialize:**
- Register at R.
- Copy the table in key-range chunks across several read transactions.
  Rows copied in a newer state are fine: every change after R has
  `rev > R`.

**Page:**
- One read transaction.
- Check the consumer: missing, expired, incarnation differs, or
  `pos < floor` ⇒ Expired.
- Select log rows after the `(rev, key)` cursor with `rev > pos`, joined
  to the current row (or its absence) in the same snapshot.

**Ack:**
- Ack whole revisions only:
  - `cursor_rev − 1` while more pages remain;
  - the snapshot's head after a short page.
- In the same write transaction, raise the floor to the minimum position of
  unexpired consumers of the current incarnation, and prune the log
  through the floor.

**Maintenance (retention):**
- **Distinct-key budget B:** if the log holds more than B keys, the new
  floor is the revision of the log row at offset `n − B − 1` in revision
  order. That is the smallest floor that leaves at most B keys.
- Consumers below the new floor, past `lag_limit` revisions, or past their
  lease expire.
- The log is pruned through the floor.

**Reset (new incarnation):**
- New nonce, `floor = rev`, log emptied.
- Revisions keep counting up.
- Consumers see `IncarnationChanged` and reinitialize.

### Results [D]

| Test | Result |
|---|---|
| durable position: register, 2 txns, ack, close, reopen | `pos` 2 survives; the next change gets rev 3; ack pruned the log to 0 rows |
| stalled consumer, 30 more keys, budget 10 | consumer expired; log 10 rows; floor 23 |
| concurrent writer (random oracle workload on all 6 tables, `a` tracked) + consumer with 5-row pages, frequent disturbances (1/200 pages: budget maintenance, reopen + reinit, incarnation reset), budgets 6 and 1000; and rare disturbances; 3 seeds × {pre2, rec, before}, 8-15 s each | **0 snapshot mismatches in about 68,000 caught-up snapshot checks** (27 runs); final mirror diff 0 in all runs. Budget expiry fired 1-7 times per run with B=6; incarnation changes 1-5 per run |
| negative control, same oracle with `base` | **655-671 mismatches in about 1,000 checks per run** (≈65%) |

How the snapshot check works:
- After every page that reaches the head, the consumer compares its mirror
  with the table *inside the same read transaction*.
- A first version only compared at the end. It did not detect `base`: the
  hot 40-key workload rewrote every key and healed the divergence. That
  version was replaced; the earlier results are kept in
  `experiments/2.0-feasibility/round2/logs/consumer.log`.

### Limits

- The test ran one consumer. The multi-consumer floor (min over
  consumers) was exercised only in the single-threaded durable test.
- `maintain` counts log rows with `count(*)`. That is O(log size).
  Production should run it off the write path, or keep an approximate
  counter [R].
- A byte budget (keys of variable size) was not built. Distinct keys are
  the budget here. A byte budget can use the same floor search over a
  running `sum(length(key))` [H].
- Writers used `BEGIN IMMEDIATE` and plain WAL on a single file, not
  CWAL members.

## 3. Existing vector history: compatibility and performance

The production program is `src/vector_maintenance.zig` [S]:
- per-row dense revisions;
- a 16-byte token per revision;
- a fixed window of 4096 revisions, retired inline every 256;
- a public reader that verifies ancestry
  (`since = {incarnation, revision, token}`), requires dense revisions
  (`revision != next+1 ⇒ Corrupt`), and returns `SourceChanged` or
  `HistoryUnavailable`.

Its consumers keep positions *outside* the database without registering.

**Compatibility.** Net change cannot replace it without changing its
public contract [R]:
- net change delivers each key once at its latest revision, not every
  change;
- revisions are per transaction, not dense per row;
- retention follows registered consumers, not a fixed window that needs no
  registration.

**Completeness.** It is not exposed to the REPLACE gap through its public
write path. Vector writes use `ON CONFLICT ... DO UPDATE`
(src/vector.zig:1299) [S], so it does not need the preupdate mechanism.

**Performance**, from round 1, transplanted SQL, tmpfs [D]:

| Workload | vec | ncopt | Difference |
|---|---|---|---|
| 1-row txn overhead | +12.4-12.9 µs | +14.5-20 µs | vec cheaper |
| batched overhead | +4.9-5.2 µs/row | +2.6-3.8 µs/row | net change 25-47% lower |
| repeated keys | — | — | net change 63% lower |

The real vector API was not benchmarked in either round.

**Recommendation:** keep the vector history as is. Use the generic
net-change mechanism for tables, index builds and migrations.

## 4. What survived

1. **REPLACE and blob writes can be captured without recursive triggers.**
   The preupdate hook demonstrates it with unchanged rollback/savepoint
   semantics and no cost on untracked tables [D]. It depends on approval
   of the compile flag.
2. **Net change with durable registered consumers, snapshot-consistent
   paging, incarnations and a distinct-key budget is feasible.** It
   converges under a concurrent writer, and an incomplete capture
   mechanism is detected [D].
3. **The vector history should not be replaced** [R/S].
