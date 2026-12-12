# Change tracking C3: net-change log, consumers and retention (#408)

Status: implemented internally on `work/issue-408-c3`; no public API or C
ABI. The roadmap contract is section 7 of the 2.0 roadmap; the user's C3
decisions (prepared transactions, Q1–Q4) are recorded on #408. This note
records how the implementation meets them, what the tests cover, and the
measured cost.

## Design as implemented

The module documentation in `src/change_tracking.zig` is the reference.
In short:

- Objects live in `main`, named by a stable tracking id
  (`_zova_ct_state.id`, AUTOINCREMENT, never reused): the log
  `_zova_ct_log_<id>` with the table's native key types and collations,
  the revision summary `_zova_ct_rev_<id>`, the accumulator virtual table
  `_zova_ct_acc_<id>` (design V, adopted 2026-12-12; section "Production
  V" below), the log trigger `_ld` for the reclaimable counters, and the
  enforcement trigger `_e`.
- Change capture (C2) calls the log through a sink. Its BEFORE guards
  allocate one revision per writing transaction at the first tracked
  write (`txid` compared in SQL, so ROLLBACK TO allocates it again) and
  revalidate the trigger configuration before every tracked statement
  (schema cookies; Q3).
- Enforcement spends at most S = 8 summary steps per transaction
  (transaction-wide across ROLLBACK TO and failed statements; Q1) and
  deletes no log row. Reclamation deletes at most R = 1,024 rows per
  transaction, on acks, maintenance and backpressure.
- H_ret = `retained_multiplier` x budget (default 2), H_rec =
  `reclaimable_multiplier` x budget (default 1). Both budgets are explicit
  (Q4).
- Format-16 validation (`validateSchema`, called from
  `validateZovaSchema`) refuses missing or inconsistent tracking objects
  with `NotZovaDatabase`; the lifecycle is in
  `docs/storage-compatibility.md`.

## Decisions taken during implementation

### Backpressure refuses with RAISE(ABORT)

The contract says a refused write changes nothing. RAISE(FAIL) keeps the
statement's earlier changes: the bounded cleanup and, for a write that
reaches the tracked table through a user trigger, the triggering row.
RAISE(ABORT) undoes the whole statement, so the cleanup that preceded the
refusal is undone too. Progress then comes only from acknowledgements and
maintenance. When the bounded cleanup is enough, the write proceeds and
keeps it.

Consequence, seen in the benchmark: after many one-row transactions and
then one large transaction, retained history can stand above H_ret with
more single-row summaries ahead of the floor than S steps can cross. The
next tracked write is then refused until maintenance or an acknowledgement
runs. The documented overshoot bound (retained <= H_ret + one
transaction's additions) holds. The integration stage must run maintenance
(or tell the application to) on `TrackingBackpressure`.

### Main-only footprint

Tracking work declares a main-only CWAL footprint. The table-valued
`pragma_table_list` reads every attached schema, which a CWAL set with a
bound store refuses (`Misuse`). `track` and capture's `Key.read` use the
statement form `pragma "main".table_list(...)`, which reads main alone.
The prepared-transaction tests run on a set with a bound vector store and
caught this.

### Prepared transactions

Invariant (module documentation, "Revisions"): a prepared transaction
allocates its revision like any writer; while it holds main, every other
writer of main is refused with Busy, so no later revision commits before
it and no acknowledgement or maintenance runs. Resolution applies page
images and fires no trigger. Therefore a prepare can never add entries
behind an acknowledged cursor. No extra mechanism was added.

`src/change_tracking_prepare_tests.zig` covers, on a CWAL set of main and
a bound vector store:

- prepare then commit: writes to main (tracked, untracked), an ack and
  maintenance are refused with Busy while held; an unrelated commit to the
  vector store succeeds; the log and head are unchanged until resolution;
  then the prepare's revision is head + 1 after the acknowledged position;
  ack bounds hold;
- prepare then abort: no revision; the next writer takes the number;
- resolution retries, with the same and the opposite decision;
- a refused prepare (duplicate id): log, counters and revision unchanged;
- restart recovery: no handle open, the next opener rebuilds the hold, and
  resolution publishes the revision.

### CWAL writers in the oracle

Two Zova handles of one process writing the same member in overlapping
transactions wait on each other (10 s, then Busy), so the CWAL oracle
serializes its writer transactions; the reader interleaves non-acking
catch-ups inside open writer transactions.

## Follow-ups

- Wasm: the browser build compiles stock `sqlite3.c` without
  `src/zova_sqlite.c`. C3 stays internal and the generated C does not call
  the helpers, so wasm is unaffected now; public exposure needs the
  helpers in the wasm build.
- Automatic attachment at open (deferred to the integration stage, Q4)
  must refuse tracked writes when attachment fails; today writes without a
  tracker are refused by the triggers (tested: detached, reopened, bare
  capture, failed attach, commit-protocol switch).

## Performance (G2/G3)

Benchmark: `zig build bench-change-capture -Doptimize=ReleaseFast -- <tmpfs
dir>`, 7 interleaved passes, medians; plain-WAL Zova database on
`/dev/shm`. Tracker variants run maintenance, untimed, before each timed
phase.

Deltas against no capture, in microseconds; two full runs (the second on
a noisier machine: its baseline rose too):

| Metric | C2 sink (`tracked`) | C3 `untracked_log` (G2) | C3 `logged` | C3 `enforced` |
| --- | --- | --- | --- | --- |
| One-row txn, insert | +5.1 / +7.5 | +0.1 / -2.0 | +33.3 / +56.0 | +60.6* / +83.9 |
| One-row txn, update | +5.4 / +6.3 | -0.1 / -2.3 | +35.1 / +58.1 | +62.5* / +85.9 |
| One-row txn, delete | +5.6 / +7.6 | +0.0 / -1.3 | +34.2 / +55.3 | +61.7* / +83.7 |
| One-row txn, replace | +6.6 / +8.0 | -0.1 / -0.7 | +46.9 / +66.8 | +93.8* / +149.4 |
| Batched, insert, per row | +1.7 / +3.3 | +0.0 / +0.2 | +10.8 / +16.6 | +43.8* / +17.0 |
| Batched, update, per row | +1.4 / +2.5 | -0.1 / +0.2 | +12.5 / +23.5 | +138.0* / +18.0 |
| Batched, delete, per row | +0.7 / +1.0 | +0.1 / +0.3 | +19.2 / +29.6 | +142.7* / +28.0 |
| Batched, replace, per row | +3.0 / +4.8 | +0.1 / +0.6 | +88.8 / +121.4 | +302.0* / +122.8 |

\* Before the fix that stops the enforcement body from running on every
row once no revision is left to cross (first run only).

- G2 (untracked tables unaffected): met.
- G3 (one-row transaction <= +20 us; batched <= +4 us/row): not met by the
  trigger-maintained log. Per changed key the log upsert runs nested
  trigger programs (summary upsert, state-row counter update, enforcement
  check); callgrind attributes the cost to VDBE sub-program execution,
  statement-journal page copies and sub-program setup. Per-row cost does
  not grow with batch size (5,000 and 20,000 rows). Replace costs about
  eight times insert; not isolated.
- Options (sent to the planning session for a decision): accept and revise
  G3; cut constant factors (inline the log triggers; estimated at most
  about 2x); fold counters per transaction instead of per row (changes the
  after-commit budget guarantee and the bounded first-write work); write
  the log natively from a SQL function (nested writes; not recommended
  without a prototype).

## Option B measurements (2026-12-12)

Decision: measure B; G3 unchanged; C rejected. Same benchmark, build
(ReleaseFast), fixtures (`/dev/shm` databases) and interleaved passes;
never under eatmydata. Attribution variants (benchmark only, by dropping
or replacing the generated triggers after `track`; the isolated
prototypes below live on branch `exp/c3-accounting-v`):

- `log_only`: the log row and the BEFORE body; no summary, counters or
  enforcement.
- `log_summary`: plus the revision summary.
- `log_counters`: plus the state-row counters; no enforcement trigger.
- `logged`: the production path (enforcement check, not firing).
- `enforced`: production with a 1,000-key budget (enforcement fires).

B0, 7 passes, deltas against no capture in microseconds (baseline:
one-row txn 22.7/16.9/21.9/27.6, batched 1.10/0.71/1.05/1.98 per row):

| Metric | C2 sink | log_only | log_summary | log_counters | logged | enforced | logged, temp_store=memory |
| --- | --- | --- | --- | --- | --- | --- | --- |
| One-row txn, insert | +5.2 | +23.5 | +30.7 | +32.0 | +33.8 | +61.9 | +33.6 |
| One-row txn, update | +5.5 | +23.5 | +32.5 | +34.3 | +35.5 | +65.6 | +36.1 |
| One-row txn, delete | +5.5 | +23.7 | +31.3 | +32.5 | +35.6 | +62.6 | +34.1 |
| One-row txn, replace | +6.1 | +30.9 | +42.5 | +45.0 | +47.7 | +94.5 | +48.7 |
| Batched insert, per row | +1.7 | +4.5 | +7.8 | +9.5 | +10.8 | +11.1 | +13.1 |
| Batched update, per row | +1.4 | +4.5 | +9.3 | +10.7 | +12.3 | +12.5 | +13.7 |
| Batched delete, per row | +0.7 | +4.3 | +7.7 | +17.9 | +19.5 | +19.4 | +13.0 |
| Batched replace, per row | +2.9 | +53.7 | +75.4 | +86.7 | +90.4 | +91.2 | +25.1 |

G2 (`untracked`, `untracked_log`): all deltas within -0.1..+0.3 us.

Incremental costs (B0): the log row with the BEFORE body is +23.5 us per
one-row transaction and +4.3..4.5 us per batched row, already at or above
G3 (+20 us, +4 us/row) with no accounting at all. Summary +7..12 us per
transaction, +3.2..4.9 us/row; counters +1.2..2.5 us per transaction,
+1.4..10 us/row (delete: +10, the `_ld`/`_lu` reclaimable path);
enforcement check +1.8..2.7 us, +1.3..1.6 us/row; enforcement firing
+28..47 us per transaction.

REPLACE amplification: not tracking work. 30,820 of 37,335 pwrite calls
(63 MB) of a 3,000-row replace run go to a `/var/tmp/etilqs_*` file: the
statement journal. SQLite keeps a statement journal in memory up to
`SQLITE_STMTJRNL_SPILL` (64 KiB), then moves it to a temporary file; a
spilled journal is no longer truncated at statement end (only an
in-memory one is) and is closed only at transaction end. One statement
over 64 KiB (16 pages) makes every later statement of the transaction
write its journal pages to TMPDIR (btrfs here). A tracked REPLACE dirties
more pages per statement (row, unique index, two log rows, log rev
index, summary, state; B-tree splits/frees coincide), so the transaction
spills and pays file writes per page from then on. With `pragma
temp_store = memory` (memory statement journals) batched replace drops
from +90.4 to +25.1 us/row and batched delete from +19.5 to +13.0; other
metrics do not change. `none` never spills. The `_pi` drain INSERT ...
SELECT from a virtual table also materializes an ephemeral table per row
(SQLite treats any virtual-table read as reading the target), but a
plain-table drain costs +7 us/row, so this is secondary.

B optimizations measured as isolated prototypes (5 passes):

- BEFORE body cut to the revision allocation only (upper bound for
  moving reclamation/refusal to a hard-limit-only trigger): one-row txn
  -3..6 us (logged +33.3/36.1/33.2/50.4 -> +29.1/31.1/28.6/44.5);
  batched rows unchanged.
- `_li` inlined into the capture trigger (no nested program): batched
  insert -0.9 us/row; one-row txn unchanged within noise.
- Current-revision accumulator (no per-row summary write; one summary
  write per transaction): no measurable change.

Conclusion: B, all parts together, at best about -6 us per one-row
transaction and -1 us per batched row (plus the REPLACE/delete journal
spill if statement journals stay in memory). G3 is not reachable with
trigger-maintained accounting: the log row alone is at the limit.

## Alternative V: transaction-participating accumulator (experiment)

B misses G3, so a focused alternative was built and kept out of the
production code (branch `exp/c3-accounting-v`, never merged):
`src/change_tracking_acc_experiment.zig` and its tests.

Design (the FTS5 pattern, supported SQLite behavior): capture triggers
insert changed keys into a writable virtual table, an in-memory set per
connection. SQLite includes the table in the transaction and reports
savepoints and statement journals to it (`xSavepoint`, `xRelease`,
`xRollbackTo`; `xRollback`, `xCommit`). `xSync`, inside COMMIT before the
pager commits, writes the log rows (one bulk upsert through `carray`),
the per-revision decrements, the current revision's summary and one
counter update; the enforcement trigger fires on that update, once. No
nested trigger per row, accounting aggregated per transaction. SQLite
calls `xSavepoint` before it opens the statement's journal savepoint
(`OP_Transaction`), so a later flush point at a statement boundary is
also safe. Vendored SQLite unchanged; no reentrancy beyond what FTS5
does (statements run from `xSync`).

Final run, 7 interleaved passes, same build and fixtures; deltas against
no capture, microseconds:

| Metric | C2 sink | production `logged` | `enforced` | B: BEFORE minimal | V | V, BEFORE minimal | control: 4 plain trigger writes |
| --- | --- | --- | --- | --- | --- | --- | --- |
| One-row txn, insert | +5.0 | +34.3 | +62.4 | +29.0 | +42.7 | +35.7 | +19.6 |
| One-row txn, update | +5.9 | +35.4 | +64.1 | +31.4 | +42.8 | +35.3 | +19.7 |
| One-row txn, delete | +5.9 | +33.9 | +62.7 | +28.9 | +42.8 | +35.9 | +20.2 |
| One-row txn, replace | +6.1 | +48.4 | +95.2 | +43.0 | +51.9 | +44.3 | +19.9 |
| Batched insert, per row | +1.7 | +10.9 | +11.3 | +10.8 | +3.5 | +3.0 | +48.5 (spill) |
| Batched update, per row | +1.5 | +12.6 | +13.2 | +12.2 | +3.1 | +2.7 | +2.3 |
| Batched delete, per row | +0.8 | +19.8 | +20.2 | +19.5 | +3.6 | +3.2 | +2.5 |
| Batched replace, per row | +3.0 | +91.3 | +91.1 | +91.2 | +7.2 | +6.6 | +2.8 |

G2 recheck: `untracked` and `untracked_log` within -0.01..+0.32 us.

- V meets the batched G3 limit (+4 us/row) for insert, update and delete
  (3.1..3.6), 3.5..5.5 times faster than production; replace +7.2 (its
  statements no longer spill the statement journal).
- Neither meets the one-row limit (+20 us). The control (no tracking:
  plain triggers writing one row into each of four tables) costs
  +19.6..20.2 us: the approved layout touches four more B-trees per
  transaction (state row, log, log rev index, summary), so the limit is
  already spent before any accounting logic. V's flush costs about 8 us
  more per one-row transaction than the per-row triggers (six statements
  at COMMIT); its BEFORE body could shrink as in B (-7 us).

Correctness evidence for V (experiment tests, all passing):

- Differential oracle: 20 x 60 random steps on two connections,
  production and V: autocommit statements, explicit transactions with
  nested savepoints (`rollback to`, `release`), multi-row statements
  failing midway, key-changing updates, deletes, REPLACE, `or fail`,
  `or rollback`, `or ignore`, partial maintenance (reclaimable rows moved
  back). After every transaction end the log, state row, summaries and
  table are identical and both verify.
- Enforcement: 10 x 80 random transactions with a 12-key budget; after
  each, retained <= budget or a documented exception flag, retained <=
  H_ret + one transaction's additions, accounting exact, for production
  and V.
- CWAL prepared transactions: prepared commit (flush inside prepare's
  COMMIT, images carry it), prepared abort, refused prepare (duplicate
  id, buffer discarded), outstanding at restart then resolved; log and
  accounting exact.
- Mutations caught: `xRollbackTo` no-op, `xRollback` keeping the buffer,
  `xSync` not flushing.

Correctness implications if V were adopted:

- The module must be registered on every connection before it writes a
  tracked table; without it the write fails ("no such module"), so it
  fails closed. Format-16 objects change (the virtual table; `_li`/`_lu`
  go), with schema validation updated.
- Within a writing transaction, the log, summaries and counters lag the
  buffer until COMMIT: any in-transaction reader (status, verify, a
  consumer reading its own transaction) must flush first. After commit
  nothing differs.
- Enforcement runs once per transaction at COMMIT instead of whenever a
  counter grows: same allowance S, same post-commit guarantee and bounds
  (tested). Backpressure refusal stays at the first tracked write
  (BEFORE trigger), with the same ABORT scope.
- A flush error fails COMMIT (the transaction stays open or rolls back
  per SQLite's commit rules); nothing partial commits.
- Memory: the buffer holds the transaction's distinct keys; a bounded
  buffer needs a flush at a statement boundary (`xSavepoint`, safe as
  above).
- Production needs value keys (composite, text): deduplication must
  follow the key columns' collations (or move into the flush SQL), which
  the integer-only prototype does not cover.

## Production V (adopted 2026-12-12)

The user adopted V for C3 (decision 1) with revised G3 qualification
limits: one-row transaction +50 us; batched insert, update and delete
+4 us/row; batched replace +8 us/row; G2 unchanged. `exp/c3-accounting-v`
stays as evidence and is not merged. Production code:
`src/change_tracking_acc.zig` (accumulator, module, functions, flush) and
its tests `src/change_tracking_acc_tests.zig`.

### Enrollment through a function (RENAME decision, option B)

V's first production cut had the capture triggers insert into
`_zova_ct_acc_<id>`. SQLite reparses every trigger on ALTER TABLE RENAME
and RENAME COLUMN, so a connection without the module could no longer
rename any table or column in a database with tracking. The user chose
option B (2026-12-12): no trigger names a virtual table.

- Capture triggers call `_zova_ct_acc_add(id, k0, ...)`
  (SQLITE_UTF8 | SQLITE_INNOCUOUS). A table's first key in a transaction
  runs one cached nested `insert into main._zova_ct_acc_<id>` that joins
  the virtual table to the transaction (`xBegin`, then `xSavepoint` at the
  current level); later keys go to the buffer directly. `joined` is set by
  `xBegin` and the join insert and cleared at every transaction end, so a
  first statement that fails or is rolled back to joins again.
- Finding: C2's delete and pending triggers drained REPLACE keys through
  the table-valued `_zova_ct_drain(...)`, which also broke a foreign
  RENAME ("no such table: main._zova_ct_drain"). The tracker's sink now
  drains through the scalar `_zova_ct_acc_drain(id, 'main', tag)`, which
  takes the buffered keys with `Capture.take`. C2's generic sink keeps the
  virtual-table drain; on main C2 is reachable only from its tests and
  benchmark.
- Fail closed: a connection without the functions gets "no such function"
  from every tracked write and changes nothing; with them but no tracker
  for the table, the function or table refuses.
- Tests: a plain connection renames an untracked table and column, both
  tracked tables (rowid; composite text NOCASE + integer WITHOUT ROWID)
  and their key and non-key columns; its tracked writes fail with "no
  such function"; afterwards the tracker writes both tables in one
  transaction, status reports the new names, log and verification are
  exact, and schema validation passes. Mutations: `vtab_triggers` (the
  rename fails), `no_join`, `keep_joined`.

### Memory

Each open savepoint level buffers less than `flush_bytes` (1 MiB) of
distinct keys before a threshold flush; a released level merged into its
parent holds up to twice that until its next check. Repeated changes to
one key are buffered once. Test: 50,000-row and 20,000-row statements,
2,000 statements and 20 repeated 100-row updates in one transaction,
nested savepoints, with a 16 KiB threshold; peak below 128 KiB, the
`unbounded_buffer` mutation exceeds it.

### G2/G3 qualification (production V with option B)

`zig build bench-change-capture -Doptimize=ReleaseFast -- /dev/shm`, 7
interleaved passes in a fixed variant order, medians, plain WAL, default
glibc malloc settings (the qualifying result). Deltas in microseconds;
`keyed*` against `keyed_none` (composite text + integer key WITHOUT
ROWID), `multi_logged` against `multi_none` (each transaction also
writes a second tracked table), others against `none`.

| Metric | `untracked_log` (G2) | `logged` | `retained` | `enforced` | `keyed` | `keyed_retained` | `multi_logged` | Limit |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| One-row txn, insert | +0.0 | +37.8 | +38.2 | +66.9 | +48.8 | +48.4 | +71.8 | +50 |
| One-row txn, update | -0.0 | +37.6 | +48.8 | +68.7 | +49.3 | +62.6 | +72.5 | +50 |
| One-row txn, delete | +0.1 | +37.6 | +48.6 | +67.1 | +50.2 | +61.3 | +72.1 | +50 |
| One-row txn, replace | +0.5 | +46.3 | +59.8 | +97.0 | +56.5 | +74.8 | +80.5 | +50 |
| Batched insert, per row | +0.0 | +3.07 | +3.84 | +3.15 | +6.14 | +11.16 | +3.64 | +4 |
| Batched update, per row | +0.0 | +2.86 | +3.81 | +2.69 | +6.30 | +11.17 | +3.52 | +4 |
| Batched delete, per row | +0.1 | +3.04 | +3.99 | +3.07 | +10.49 | +13.65 | +3.76 | +4 |
| Batched replace, per row | +0.1 | +5.86 | +6.68 | +5.92 | +17.11 | +30.47 | +6.46 | +8 |

`multi_logged` batched rows change two tracked keys each.

- G2: met.
- Rowid tables, no lagging consumer (`logged`): every limit met.
- Lagging consumer (`retained`): batched met; one-row update and delete at
  the limit, one-row replace +59.8 (over).
- `enforced` (budget exceeded every transaction, reported separately):
  batched met; one-row +67..97.
- Composite text keys (`keyed`, `keyed_retained`): over the batched limits
  (+6..17 us/row, +11..30 with a lagging consumer) and at or over the
  one-row limit. Instrumented: the flush writes 3.1 us per key (log with
  two text-keyed B-trees, RETURNING upsert, collation lookups), C2's
  triggers and key copy most of the rest; the extra delete and replace
  cost appears outside the accumulator (statement journals; lane C).
- Two tracked tables per transaction (`multi_logged`): about +72..81 per
  one-row transaction (two enrollments, two state rows, two logs and
  summaries); per row within the batched limits.
- Statement journals: each statement journal SQLite opens mallocs its
  first 64 KiB chunk (`SQLITE_STMTJRNL_SPILL`). Under glibc's dynamic trim
  threshold this trims and regrows the heap every transaction (19.6 k vs
  108 `brk` calls in one run): +30 us per explicit transaction, depending
  on what ran earlier in the process; seen when `multi_logged` ran first
  in a one-pass process (+75 vs +40 us against `none`). A second full run
  with `GLIBC_TUNABLES=glibc.malloc.trim_threshold=67108864` matched the
  table within -0.3..+3.3 us (one-row) and -0.1..+1.0 us/row (batched;
  `retained` batched delete +4.12), so the interleaved fixed-order result
  above is not order-dependent. Spill settings belong to lane C.

## Optimization round (2026-12-12, G3 decision (a))

Scope: (1) composite-key flush, (2) lagging-consumer cost, (3) shared
costs across tracked tables. Option B, foreign-tool DDL compatibility,
fail-closed behavior, bounded buffer memory, retention guarantees and
enrollment semantics unchanged; G2 and G3 limits unchanged. No SQLite
setting changed (statement-journal spill stays with lane C).

Method: in-benchmark `perf_event_open` user-mode instruction counts per
operation (`PC` lines; deterministic under the machine's background
load), flat `perf record -e instructions:u` profiles, and per-statement
instruction probes inside the flush (scratch builds only). Wall-clock
qualification as before: 7 interleaved passes, medians, `/dev/shm`,
ReleaseFast, default glibc malloc settings, no eatmydata.

### Changes

1. Enforcement gate (BEFORE trigger). The first tracked write of every
   transaction ran four statements even under budget: the enforcement
   kick (5.2 k instructions), the reclamation DELETE (14.4 k rowid,
   24.4 k composite: SQLite opens an ephemeral table for a DELETE on a log
   with a trigger even when the WHERE is false), `_zova_ct_spend` and the
   refusal SELECT. Now one SELECT evaluates `over_budget or
   over_hard_limit` from the state row and calls
   `_zova_ct_acc_enforce(id)` only when true; the function runs the kick,
   and while over a hard limit the reclamation and a recheck, as nested
   statements (the same mechanism as enrollment), and the trigger refuses
   if still over a hard limit. Same work and order as before when over a
   limit. Mutation `enforce-budget-only` (gate tests the budget only):
   "a table over the reclaimable hard limit alone refuses writes" fails.
   A connection without the function fails to prepare the trigger
   (`no such function`), as with `_zova_ct_acc_add`.
2. Composite-key flush, first flush of a transaction (no log row at the
   current revision yet): plain upsert without RETURNING (RETURNING forces
   SQLite to materialize the virtual-table source and to accumulate the
   returned rows in ephemeral tables), then the revision's rows and bytes
   recounted through the covering revision index; the recount must equal
   `changes()` (else `Corrupt`). Later flushes in the same transaction
   keep the RETURNING upsert (a recount would rescan the revision).
   Mutation `recount-at-cur`: "a transaction's flushes count each log row
   once" fails.
3. Old-revision lookup (key moves): the per-row Zig serialization, hash
   and copy of every returned stored key is gone. A returned row whose
   stored key equals the flushed key exactly (the normal case) counts
   directly; only rows named by a different key equal under the log's
   collation or affinity go through the dedup set. Mutation
   `alias-count`: "keys equal to a log row under its collation move it
   once" fails (the flush reports `Corrupt`). An `IN (select ...)` form
   also dedups natively (checked: NOCASE, numeric affinity, 1 vs 1.0) but
   measured 0.6..6 k instructions per row more than this one.
4. The log's VIRTUAL `bytes` column is removed. SQLite computed it
   (`typeof`/`octet_length` and text comparisons per key column) on
   every log INSERT and again on every DO UPDATE, though nothing read it
   there. Readers (`_ld` trigger, verification, the old-revision lookup,
   RETURNING, the recount) compute the same expression from the key
   (`writeRowBytes`); logical byte accounting is unchanged (tests compare
   counters and summaries with a recount). Format 16 is unreleased and
   schema validation does not inspect log columns.
5. Joined-table savepoint callbacks. SQLite calls `xSavepoint`/`xRelease`
   on every joined table at every statement, so a transaction writing N
   tracked tables makes O(N^2) calls, each doing a connection lookup
   (`sqlite3_get_clientdata`: mutex and string compares). The table now
   caches its registry and accumulator from `xBegin` to the
   transaction's end; the registry clears the cache when the accumulator
   goes (untrack, detach). A joined table stays locked by SQLite until
   the transaction ends, so the cache cannot outlive it. Safe builds
   check the cache against the connection's registry before use.
   Mutation `stale-vtab-cache`: "savepoints after a tracker detaches
   inside a transaction run" fails.
6. Fix: `xUpdate` (enrollment insert) passed all eight virtual-table
   columns to the buffer, so a table's first key in a transaction was
   serialized with trailing NULLs and did not dedup with the same key
   added later by `_zova_ct_acc_add`. The old lookup's dedup by stored
   key hid it; the exact-key path of change 3 would count the row twice.
   It now passes the key's own columns.
7. Flush without a statement journal. The flush's upsert (`INSERT ...
   ON CONFLICT DO UPDATE`) made SQLite open a statement journal, which
   copies every existing page the statement changes; past the 64 KiB
   spill threshold it goes to a temporary file in `/var/tmp` (on disk
   here, btrfs). Found by the gap between wall time and user cycles
   (keyed batched delete: 19.6 k cycles per row = 4.4 us at the measured
   clock, 11.1 us wall), then `strace` (one 7-pass-equivalent pass of
   keyed_retained wrote about 400 MB of temporary files) and `gdb`
   (`subjournalPage` under `Registry.write` from `xSync`). The flush now
   moves each row the old-revision lookup counted with `UPDATE OR IGNORE
   ... WHERE <stored key> = ?` (a primary-key seek; each must change
   exactly one row, else `Corrupt`), then, unless every key moved its own
   row, inserts the rest with `INSERT OR IGNORE`. (A first version moved
   with one `UPDATE ... WHERE (key) IN (SELECT ... FROM buffer)`: it
   removed the spill but cost one-row transactions that move a key
   +21..35 k instructions, 5..10 us, for the subquery's ephemeral index
   and second buffer scan; the per-row form costs fewer instructions than
   the upsert did.) OR
   IGNORE removes the may-abort constraint checks that require the
   statement journal (checked on SQLite 3.53.4: upsert opens one with or
   without NOT NULL on `rev`, a plain UPDATE only because of it, both OR
   IGNORE forms none). OR IGNORE skips only keys already in the log: key
   columns are never NULL (`track` refuses nullable key columns). A flush
   that fails part-way poisons the transaction as before (the flush was
   already several statements), so its COMMIT fails and the rollback
   undoes it (mutation `no-poison`). keyed_retained temporary-file bytes
   per pass: batched insert 44.7 MB -> 0.6, update 66.9 -> 0, delete
   87.3 -> 0, replace 206 -> 62 MB (the rest, and keyed's, is mostly
   `Tracker.reclaim` in the untimed maintenance; see Remaining).
   Scratch mutations (not kept): skipping the insert whenever any key
   moved fails 20 tests; skipping the moves fails 36.

### Instruction counts per operation (ReleaseFast, same fixtures)

Before = 1e84702; after = this round. Batched values are per row;
"one-row" per transaction.

| per op (k instructions) | base 1e84702 | after |
|---|---|---|
| keyed one-row insert / update / delete / replace | 148.7 / 144.7 / 149.3 / 176.6 | 102.5 / 99.3 / 103.7 / 129.1 |
| keyed_retained one-row insert / update / delete / replace | 147.8 / 176.9 / 181.4 / 225.1 | 102.5 / 124.1 / 128.4 / 184.4 |
| logged one-row insert / replace | 106.0 / 127.3 | 86.0 / 106.8 |
| retained one-row update / replace | 126.3 / 166.8 | 103.5 / 149.9 |
| enforced one-row insert / replace | 264.2 / 376.2 | 149.1 / 213.5 |
| multi2_logged one-row insert | 218.9 | 177.7 |
| keyed batched insert / update / delete / replace | 46.1 / 46.2 / 46.8 / 81.1 | 42.2 / 42.2 / 43.1 / 76.9 |
| keyed_retained batched insert / update / delete / replace | 51.6 / 62.6 / 63.6 / 102.3 | 48.6 / 57.6 / 59.0 / 103.7 |
| baselines: none one-row / batched insert | 18.0 / 7.4 | same |
| baselines: keyed_none one-row / batched insert | 22.0 / 12.9 | same |

### Multi-table scaling (item 3)

Before the savepoint cache, the instruction overhead per one-row
transaction was +76 k, +155 k, +331 k, +771 k at 1, 2, 4, 8 tracked tables
(superlinear: `xSavepoint`/`xRelease` on every joined table at every
statement, each with a connection lookup; at 8 tables they cost 30.8 k
per batched row, measured by building with `iVersion = 1`, which drops
the callbacks). After (wall clock, us, logged minus none at the same N;
7 passes, medians):

| tables | one-row insert / update / delete / replace | per table (insert) | batched insert / update / delete / replace per row | per table-row (insert) |
|---|---|---|---|---|
| 1 | 33.2 / 32.5 / 33.1 / 42.1 | 33.2 | 2.78 / 2.40 / 2.66 / 5.38 | 2.78 |
| 2 | 65.9 / 63.7 / 63.8 / 71.4 | 32.9 | 5.20 / 4.81 / 4.91 / 7.79 | 2.60 |
| 4 | 129.5 / 130.0 / 130.3 / 139.7 | 32.4 | 10.16 / 9.89 / 10.04 / 12.87 | 2.54 |
| 8 | 285.0 / 284.3 / 283.5 / 292.1 | 35.6 | 21.94 / 21.65 / 21.29 / 24.18 | 2.74 |

The cost is linear in tracked tables: no measurable fixed per-transaction
part (the fit's intercept is within the spread), about 33..36 us per
tracked table per one-row transaction and 2.5..2.8 us per table-row in
batches. Per table and transaction the work is the enrollment (nested
insert into the buffer table), the state row's revision update and the
enforcement gate (BEFORE trigger), the flush (state read, log write,
revision summary upsert, counters update) and about 4 written pages per
table (pages per 1,000 one-row transactions grow by about 4,050 per
table). Remaining SQLite dispatch for savepoint callbacks at 8 tables:
about 4.7 k instructions per batched row. These are per-table costs, not
a shared transaction cost: sharing them would mean one state row, one
summary and one log for all tables of a transaction, which is the
storage redesign the decision excludes.

### Lagging consumers (item 2)

With a lagging consumer the log keeps one row per key at its old
revision. Every write of such a key then (a) finds the row and its old
revision (the old-revision lookup: one primary-key seek per key), (b)
moves it: rewrites the row and deletes and reinserts its revision-index
entry, instead of inserting a new row, and (c) moves its bytes between
revision summaries (`dec`/`empty` per old revision, the `revs` map). With
a caught-up consumer, maintenance reclaims old rows, so a write inserts.
Measured contribution before this round, per batched keyed row: lookup
+4.3 k instructions when it finds nothing (insert), +8.3 k when it finds
the row (update/delete), +13.2 k (replace); write +1 k (insert) and
+8.1 k (the upsert's DO UPDATE path). The statement-journal spill (change
7) was the largest wall-clock part: keyed_retained batched update/delete/
replace spent 4..13 us per row in kernel writes to `/var/tmp`.
Enforcement is not involved: the gate (change 1) costs one state-row
SELECT when under budget.

### G2/G3 qualification after the round

7 interleaved passes, medians, `/dev/shm`, ReleaseFast, default glibc
malloc settings, no eatmydata, load average about 0.7 on 8 CPUs, not
pinned. Overhead in us: rowid variants minus `none`, keyed variants
minus `keyed_none`, multiN_logged minus multiN_none. Limits: one-row
+50; batched insert/update/delete +4 per row, replace +8.

| variant | baseline (us) | one-row I / U / D / R | batched I / U / D / R | spread (max - min) | G3 |
|---|---|---|---|---|---|
| none | 22.15 / 16.34 / 21.29 / 26.63; 1.13 / 0.65 / 1.04 / 1.94 | | | | |
| keyed_none | 23.78 / 17.37 / 21.86 / 24.07; 2.05 / 1.72 / 1.61 / 3.39 | | | | |
| logged | | 30.2 / 29.8 / 30.6 / 37.4 | 2.73 / 2.42 / 2.73 / 5.66 | <= 2.6; <= 0.62 | pass |
| retained | | 30.0 / 40.2 / 40.4 / 51.8 | 3.38 / 3.78 / 4.03 / 6.69 | <= 3.2; <= 0.48 | miss: one-row R (+1.8), batched D (+0.03) |
| enforced | | 46.4 / 46.2 / 46.1 / 65.3 | 2.69 / 2.35 / 2.64 / 5.47 | <= 7.2; <= 0.73 | miss: one-row R |
| keyed | | 35.3 / 34.7 / 36.0 / 41.7 | 5.27 / 5.34 / 6.09 / 15.83 | <= 3.7; <= 0.82 | miss: all batched |
| keyed_retained | | 34.2 / 44.3 / 45.4 / 59.3 | 6.49 / 7.92 / 8.68 / 20.63 | <= 13.7 (R); <= 0.84 | miss: one-row R, all batched |
| multi2_logged | | 63.7..71.4 | 4.81..7.79 | <= 8.8; <= 1.65 | miss: one-row, batched I/U/D |
| multi4 / multi8 | | see scaling table | | | miss (linear per table) |

Before the round (same method): keyed one-row +48.8..56.5, batched
6.14 / 6.30 / 10.49 / 17.11; keyed_retained batched 11.16 / 11.17 / 13.65 /
30.47; enforced one-row +67..97; multi2 one-row +71.8..80.5.

Remaining bottlenecks (instruction attribution, per batched row):

- Composite text keys (keyed tracking overhead 29.3 k instructions per
  batched insert row against logged's 14.9 k, so about 14 k more):
  two text-keyed B-trees per log row (primary key and revision index:
  record compares and memcmp dominate the profile difference), key values
  passed through the trigger and serialized into the buffer, and the
  buffer table scanned by the insert. Native key equality and collation
  require the log to hold the keys themselves; a hash or rowid surrogate
  would change those semantics.
- REPLACE: the replaced row's key drains through `_zova_ct_acc_drain`
  (the REPLACE conflict deletes without delete triggers), about +28 k
  instructions per keyed row over insert.
- Lagging consumers: the move (lookup, row rewrite, revision-index
  delete and insert, summary moves), as described above.
- Multiple tables: linear per-table cost, as above.

Not changed and still open: `Tracker.reclaim` (maintenance) deletes log
rows in one statement with a statement journal; on large logs it spills
to a temporary file too (most remaining temporary-file bytes in these
runs; untimed here).
