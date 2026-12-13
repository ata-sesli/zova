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

The G3 limits in force are the per-workload limits APPROVED on
2026-12-12 (section "Qualification (2026-12-12)" below). The earlier G3
limits in this section and the next ones are kept as history.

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

## Qualification (2026-12-12)

The user decided to start qualification without another general
optimization round. After this report, the user **APPROVED (2026-12-12)**
the per-workload G3 limits below. They replace the earlier G3 limits in
this note. G2 is unchanged.

Overhead against the matching untracked baseline, in us:

| workload | one-row (us) | batched I/U/D (us/row) | batched REPLACE (us/row) |
|---|---|---|---|
| rowid logged | 50 | 4 | 8 |
| rowid retained | 60 | 5 | 8 |
| rowid enforced | 80 | 4 | 8 |
| composite logged | 50 | 8 | 20 |
| composite retained | 75 | 10 | 25 |

Multi-table transactions: the variant's limits apply per tracked table
written in the transaction. The 1/2/4/8-table table below is the scaling
baseline.

Every measurement in this section is kept as a regression baseline. Two
costs are tracked in the 2.0 performance investigation #450, which is not
a C3 merge blocker unless it finds a correctness defect:

- the prepared-transaction p99 overhead (prepared4: 623 -> 1146 us);
- the split-member multi-writer CWAL retry amplification (0.26 -> 0.57
  retries per operation).

`Tracker.reclaim` stays unchanged, and so does the 64 KiB
statement-journal threshold. No further C3 optimization rounds.

Method for every table here:

- 7 interleaved passes, medians;
- ReleaseFast, `/dev/shm`, no eatmydata, not pinned;
- `bench-change-capture <dir> <variants> 7 [plain|cwal]`;
- overhead is measured against the matching untracked baseline for the
  same protocol (rowid minus `none`, keyed minus `keyed_none`,
  multiN_logged minus multiN_none);
- spread is max - min over the 7 passes.

### Single writer, plain WAL and CWAL

| variant | protocol | absolute one-row I/U/D/R | overhead one-row I/U/D/R | overhead batched I/U/D/R | max spread one-row; batched | G3 (approved) |
|---|---|---|---|---|---|---|
| none | plain | 22.5 / 16.7 / 21.9 / 26.9 (batched 1.11 / 0.65 / 1.02 / 1.98) | | | | |
| none | cwal | 23.5 / 17.5 / 22.6 / 28.1 (batched 1.17 / 0.70 / 1.09 / 2.07) | | | | |
| untracked_log (G2) | plain / cwal | | about 0 / 0.2..0.5 | about 0 / 0.03..0.08 | | |
| logged | plain | | 30.9 / 30.3 / 30.7 / 37.6 | 2.91 / 2.40 / 2.70 / 5.74 | 3.2; 1.05 | pass |
| logged | cwal | 54.6 / 48.6 / 53.7 / 66.2 | 31.1 / 31.1 / 31.1 / 38.1 | 2.65 / 2.31 / 2.47 / 5.49 | 2.4; 0.55 | pass |
| retained | plain | | 30.7 / 39.1 / 39.0 / 52.9 | 3.49 / 3.81 / 4.16 / 6.46 | 5.1; 1.90 | pass |
| retained | cwal | 55.0 / 58.8 / 63.2 / 82.6 | 31.5 / 41.3 / 40.6 / 54.5 | 3.34 / 3.54 / 3.70 / 6.32 | 3.3; 0.58 | pass |
| enforced | plain | | 47.2 / 47.5 / 47.6 / 66.4 | 2.90 / 2.40 / 2.70 / 5.59 | 7.7; 0.62 | pass |
| enforced | cwal | 71.5 / 65.2 / 71.1 / 94.8 | 48.0 / 47.7 / 48.5 / 66.8 | 2.59 / 2.33 / 2.47 / 5.39 | 5.4; 0.33 | pass |
| keyed_none | plain | 24.1 / 17.5 / 22.5 / 24.5 (batched 2.07 / 1.75 / 1.62 / 3.43) | | | | |
| keyed_none | cwal | 25.2 / 18.5 / 23.3 / 25.4 (batched 2.17 / 1.75 / 1.67 / 3.47) | | | | |
| keyed | plain | | 35.0 / 34.7 / 35.6 / 42.3 | 5.47 / 5.47 / 5.92 / 16.01 | 18.9; 1.50 | pass |
| keyed | cwal | 60.8 / 54.7 / 60.5 / 67.8 | 35.5 / 36.2 / 37.1 / 42.4 | 5.53 / 5.71 / 6.21 / 16.10 | 3.5; 0.85 | pass |
| keyed_retained | plain | | 34.8 / 43.5 / 44.3 / 58.5 | 6.44 / 7.94 / 8.60 / 20.79 | 7.5; 3.27 | pass |
| keyed_retained | cwal | 62.1 / 64.6 / 70.2 / 88.4 | 36.8 / 46.1 / 46.9 / 63.0 | 6.51 / 8.26 / 8.80 / 21.22 | 4.2; 0.71 | pass |

- CWAL adds about 1 us to the untracked baseline itself.
- Tracking overhead under CWAL equals plain WAL's within noise. There is
  no new CWAL-specific single-writer cost.
- The keyed one-row spread of 18.9 (plain) was not reproduced by the
  CWAL run (3.5).

Fixed glibc trim threshold
(`GLIBC_TUNABLES=glibc.malloc.trim_threshold=67108864`, plain, 7
passes): within noise of the default.

| variant | one-row I/U/D/R | batched I/U/D/R |
|---|---|---|
| logged | 31.0 / 30.6 / 30.8 / 38.2 | 2.88 / 2.46 / 2.78 / 5.54 |
| retained | 30.9 / 39.8 / 39.8 / 52.3 | 3.59 / 3.88 / 4.10 / 6.58 |
| enforced | 47.1 / 47.3 / 47.1 / 66.8 | 2.98 / 2.43 / 2.68 / 5.48 |
| keyed | 34.3 / 35.3 / 36.6 / 41.8 | 5.49 / 5.33 / 6.05 / 16.03 |
| keyed_retained | 34.9 / 43.8 / 44.6 / 59.6 | 6.47 / 8.04 / 8.70 / 20.67 |

### Multi-table transactions (scaling baseline)

multiN_logged minus multiN_none; each timed transaction writes `t` and
N - 1 more tracked tables. A benchmark defect inflated the earlier
multiN_none baselines by about 1 us: they attached the legacy capture's
preupdate hook. The rows below come from the corrected benchmark.

| tables | plain one-row I/U/D/R | per table (I) | plain batched I/U/D/R | per table (I) | cwal one-row I | per table | cwal batched I | per table |
|---|---|---|---|---|---|---|---|---|
| 1 | 32.5 / 32.3 / 32.6 / 41.0 | 32.5 | 2.72 / 2.40 / 2.75 / 5.68 | 2.72 | 33.2 | 33.2 | 2.61 | 2.61 |
| 2 | 66.4 / 64.7 / 64.7 / 74.3 | 33.2 | 5.19 / 4.79 / 5.26 / 7.99 | 2.60 | 66.0 | 33.0 | 4.86 | 2.43 |
| 4 | 133.1 / 131.4 / 129.6 / 140.3 | 33.3 | 10.03 / 9.72 / 10.14 / 13.24 | 2.51 | 130.7 | 32.7 | 10.37 | 2.59 |
| 8 | 287.8 / 284.1 / 282.2 / 293.8 | 36.0 | 22.36 / 21.67 / 21.84 / 25.61 | 2.80 | 282.5 | 35.3 | 22.25 | 2.78 |

The overhead is approximately linear. At 8 tables the per-table cost is
about 9 % above the 1-to-4-table cost. Spreads: one-row at most 27
(plain multi4_logged) and at most 10.9 (cwal); batched at most 1.6.

### Multi-writer CWAL (`bench-change-capture <dir> mw 7`)

Each writer does 2000 transactions. Latency is per transaction; retries
are counted per operation.

| scenario | untracked p50 / p99 | tracked p50 / p99 | delta p50 / p99 | wall per commit untracked -> tracked | retries/op untracked -> tracked |
|---|---|---|---|---|---|
| solo (one writer, `t`) | 34.7 / 49.8 | 71.4 / 107.8 | +36.7 / +58.0 | 35.8 -> 72.4 | 0 -> 0 |
| same (two writers, both `t`) | 32.7 / 48.1 | 74.0 / 133.8 | +41.3 / +85.7 | 34.7 -> 79.3 | 0.012 -> 0.006 |
| (second writer) | 32.2 / 47.3 | 77.5 / 131.9 | +45.3 / +84.6 | | 0.010 -> 0.006 |
| split (`t` writer) | 33.0 / 44.4 | 68.8 / 107.2 | +35.9 / +62.8 | 58.7 -> 78.6 | 0.26 -> 0.57 |
| (vector-store writer, untracked) | 77.3 / 142.5 | 76.6 / 152.4 | -0.7 / +9.9 | | 0 -> 0 |
| prepared (2PC: prepare, then resolve) | 305 / 448 | 460 / 706 | +155 / +258 | 316 -> 463 | 0 -> 0 |
| prepared4 (also 4 untracked tables) | 405 / 623 | 562 / 1146 | +157 / +523 | 420 -> 569 | 0 -> 0 |

- Correctness:
  - every run finished with no errors;
  - CWAL correctness is checked by the suite, not here: the CWAL
    snapshot oracles with two writers in `change_tracking_tests.zig` and
    `change_tracking_prepare_tests.zig`;
  - the benchmark only measures.
- Two-writer contention on the same member adds about 5 to 9 us p50
  above solo tracking, and p99 roughly +25.
- Split (different members): the vector writer is unaffected.
- The `t` writer already retries untracked (0.26/op, spread 1.5). CWAL
  causes that, and tracking does not: it raises the rate to about 0.57,
  plausibly through the longer commit. Attribution is in #450.
- New CWAL-specific cost: prepared transactions.
  - Tracking adds about 155 us p50 to a prepared transaction, against
    about 36 us to a direct commit.
  - `prepared4` shows that each extra untracked table written in a
    prepare costs about 25 us p50 (405 - 305 = 100 for four).
  - Tracking's added pages (log, revision index, summary and state) at
    about 25 us each account for the p50 delta. This is consistent with
    the measurements but not proven per page.
  - The prepared4 tracked p99 (+523) is stable across passes (spread
    29). It is not attributed here; attribution and any optimization are
    in #450.

#### #450 attribution (2026-12-13)

The table above was measured at e3690d0, before P4 (#440, base identity)
was merged under C3. On main (b5c0725) the prepared numbers are higher:

| build (`mw 5`, /dev/shm, ReleaseFast) | prepared untracked p50 | tracked p50 | delta p50 | prepared4 untracked p50 | tracked p50 | delta p50 |
|---|---|---|---|---|---|---|
| e3690d0 (C3 branch, no P4) | 310 | 471 | +162 | 419 | 583 | +164 |
| bd00643 (C3 merge, has P4) | 396 | 714 | +318 | 601 | 924 | +322 |
| 5584ffa (P5 merge) | 402 | 727 | +325 | 624 | 948 | +324 |
| b5c0725 (main) | 398 | 716 | +317 | 611 | 930 | +319 |
| main + base-hash order (#450 fix) | 370 | 602 | +231 | 523 | 761 | +238 |

The machine was shared with other lanes' test runs (load 4 to 7), so the
absolute numbers move by about 5 to 10 percent between runs. Each row's
tracked/untracked pair is interleaved in one run. 6e66a63 (P6) measured
higher untracked prepared4 (890) in a single 3-pass run; P6 does not touch
the prepare path, and later runs on main do not reproduce it, so it is
treated as noise.

Hypothesis tested first: more checkpoints. Tracking writes about six more
pages per transaction, so a member reaches the 1000-frame autocheckpoint
sooner. CWAL runs that checkpoint at the next write's begin, inside a
timed operation. The benchmark now counts the operations that ran one.
Tracked runs have 10 more of them per 2000 operations (prepared 6 -> 16,
solo and split 2 -> 12), and p99 without them stays within 10 percent of
p99 with them. So checkpoints explain neither the prepared delta nor the
p99 tail.

Phase timers in `Conn.prepare` and `Conn.resolveOutcome` (a temporary
experiment, not kept), mean µs per prepared transaction on main:

| phase | untracked | tracked | delta |
|---|---|---|---|
| prepare: checks before COMMIT | 43 | 49 | +6 |
| prepare: COMMIT without phase two (SQLite commit, tracking flush) | 35 | 100 | +65 |
| phase two: `captureMember` (frames, base identity) | 81 | 192 | +111 |
| phase two: `writeSidecar` (write, fsync, rename) | 47 | 60 | +13 |
| phase two: roll back to the saved headers | 35 | 44 | +9 |
| resolve: settle, read sidecar | 19 | 23 | +5 |
| resolve: `checkStores` + `checkBase` | 55 | 145 | +90 |
| resolve: `applyImages` | 12 | 19 | +7 |
| resolve: COMMIT | 44 | 77 | +33 |
| resolve: unlink, release | 27 | 33 | +6 |

The sidecar grows from 12 KiB (3 pages) to 36 KiB (9 pages) with tracking.
`captureMember` and `checkBase` both compute the base identity, a BLAKE3
hash over every replaced page. `hashPage` feeds each page's 4-byte number
before its bytes, so no page starts on a BLAKE3 chunk boundary, and Zig's
`std.crypto.hash.Blake3` loses its fast path: 13.3 µs per 4 KiB page,
against 4.8 µs aligned (microbenchmark, ReleaseFast, native CPU). Over
nine pages, interleaved hashing costs 127 µs and pages-then-numbers costs
37 µs. Each prepared transaction hashes twice (prepare and resolve), so
tracking's six extra pages cost about 160 µs there. That is the whole gap
between the e3690d0 and main deltas.

Fix (applied in the #450 PR): hash the pages in ascending order, then
their numbers in the same order. The identity still covers the same pages,
numbers, order and content; `BaseHasher` in `src/cwal/cwal.zig` is the one
implementation that prepare (`baseIdentityAt`) and resolution
(`baseIdentityNow`) share, and recovery, sweeps and promotion resolve
through the same path. The layout is documented with two permanent test
vectors in `docs/storage-compatibility.md` (base identity). ZPREP is part
of unreleased format 16, so there is no version change; a sidecar written
by an earlier development build fails its base check
(`PreparedMemberChanged`, nothing applied) and must be aborted. Phase
timers with the fix: captureMember 192 -> 104 µs and checkBase
145 -> 60 µs tracked (untracked 81 -> 51 and 55 -> 25).

Before/after under identical conditions (2026-12-13, quiet machine, load
1.0 to 1.2, no other lane running; ReleaseFast; /dev/shm; three rounds
alternating the main b5c0725 binary and the fixed binary, `mw 3` each, so
nine passes per cell; medians of the per-round values, µs):

| scenario | tracking | p50 main | p50 fixed | p99 main | p99 fixed |
|---|---|---|---|---|---|
| solo | off | 34.6 | 35.0 | 47.7 | 44.9 |
| solo | on | 71.2 | 71.9 | 113.8 | 113.7 |
| split | off | 33.2 | 32.9 | 48.1 | 43.1 |
| split | on | 68.7 | 69.3 | 107.9 | 106.4 |
| prepared | off | 399.1 | 350.1 | 631.9 | 531.1 |
| prepared | on | 710.4 | 565.0 | 1052.2 | 892.2 |
| prepared4 | off | 606.2 | 490.9 | 1024.4 | 795.5 |
| prepared4 | on | 923.1 | 705.0 | 1473.3 | 1276.7 |

Per-round p50 values were within 1 percent of each other in every cell.
Solo and split do not prepare and are unchanged. The tracked-minus-untracked
prepared p50 delta falls from +311 to +215 µs (prepared4 +317 to +214),
against +162 at e3690d0 before P4.

What remains after the fix is proportional to tracking's extra pages and
inherent to two-phase CWAL commits: each page is written to the WAL, read
back, hashed twice, written to the sidecar, rolled back, applied and
written to the WAL again. Tracking's flush in COMMIT (+65) is C3's own
direct-commit cost.

p99: on the quiet machine the tracked-minus-untracked prepared p99 delta
is +420 µs on main and +361 µs with the fix (prepared4 +449 and +481). The
fix lowers p99 in absolute terms, but the tracked p99 excess is not
explained by the hash, checkpoints or the page count alone. It is not
attributed yet; #450 stays open for it.

Split retries: untracked retries per operation range from 0.47 to 1.25
across today's runs. Tracked minus untracked was +0.05, +0.38, -0.55 and
-0.67 in four runs, and the per-run spread is above 1. The earlier
0.26 -> 0.57 is within that noise, so no tracking-specific retry
amplification is measurable. The `t` writer's tracked p50 delta in split
(+37) equals solo's (+37).

### Tracker.reclaim (`bench-change-capture <dir> reclaim <rows> [plain|cwal]`)

Setup:

- build a log of `rows` keys in 1000-row transactions;
- move 100k keys (UPDATE in 1000-row transactions with a lagging
  consumer);
- acknowledge at head, then call `maintain` until the log is empty;
- the log ends empty in every run;
- "temp" is the default file temp store or `temp_store = memory`.

| run | key | build untracked -> tracked (us/row, first -> last 10 txns) | move untracked -> tracked (us/row) | ack (ms) | calls | call p50 / p99 / max (ms) | us per reclaimed row |
|---|---|---|---|---|---|---|---|
| 100k plain, file | rowid | 1.18..1.29 -> 4.15..10.62 | 0.70 -> 11.19 | 3.0 | 97 | 2.8 / 4.3 / 4.3 | 2.72 |
| 100k plain, memory | rowid | | 11.38 | 2.9 | 97 | 2.8 / 4.4 / 4.4 | 2.74 |
| 100k plain, file | keyed | 2.28..3.78 -> 7.81..15.15 | 2.46 -> 15.37 | 8.3 | 97 | 7.2 / 9.8 / 9.8 | 6.95 |
| 100k plain, memory | keyed | | 15.77 | 6.9 | 97 | 5.8 / 7.8 / 7.8 | 5.58 |
| 1M plain, file | rowid | 1.17..1.42 -> 5.08..10.97 | 1.26 -> 12.37 | 3.9 | 976 | 2.9 / 4.2 / 5.3 | 2.90 |
| 1M plain, memory | rowid | | 12.67 | 3.8 | 976 | 2.9 / 4.2 / 6.5 | 2.91 |
| 1M plain, file | keyed | 2.17..3.92 -> 7.34..17.65 | 3.39 -> 17.74 | 8.2 | 976 | 7.7 / 10.3 / 14.4 | 7.65 |
| 1M plain, memory | keyed | | 18.34 | 6.8 | 976 | 6.2 / 8.0 / 11.1 | 6.18 |
| 1M cwal, file | rowid | 1.22..1.45 -> 4.27..11.18 | 1.15 -> 12.61 | 9.5 | 976 | 3.0 / 4.4 / 6.3 | 2.96 |
| 1M cwal, memory | rowid | | 12.87 | 7.5 | 976 | 2.9 / 4.9 / 6.1 | 2.92 |
| 1M cwal, file | keyed | 2.24..4.00 -> 7.56..17.82 | 3.40 -> 18.00 | 8.2 | 976 | 7.7 / 10.0 / 12.2 | 7.66 |
| 1M cwal, memory | keyed | | 18.93 | 6.9 | 976 | 6.3 / 8.3 / 11.3 | 6.25 |
| 1M plain, btrfs disk, file | rowid | 9.05..5.53 -> 12.49..17.06 | 13.65 -> 25.70 | 11.5 | 976 | 8.3 / 26.6 / 73.2 | 9.02 |
| 1M plain, btrfs disk, memory | rowid | | 49.95 | 11.5 | 976 | 8.2 / 29.7 / 39.0 | 8.84 |
| 1M plain, btrfs disk, file | keyed | 12.83..27.34 -> 15.27..44.03 | 21.45 -> 42.58 | 17.0 | 976 | 16.3 / 158 / 594 | 22.79 |
| 1M plain, btrfs disk, memory | keyed | | 52.53 | 19.3 | 976 | 14.6 / 73.7 / 1526 | 22.04 |

Findings:

- Reclaim cost per row is flat from 100k to 1M rows and equal under
  plain WAL and CWAL:
  - about 2.9 us per row for rowid keys;
  - 5.6 to 7.7 us per row for composite text keys.
- Each call reclaims about 1024 rows (R = 1024). Calls take about 3 ms
  (rowid) or 6 to 8 ms (keyed) at p50, and at most 14 ms on `/dev/shm`.
- Temp file against `temp_store = memory`: no difference for rowid keys;
  memory is about 20 % faster for keyed keys.
- Disk-backed (database and `SQLITE_TMPDIR` on btrfs, real fsync):
  - reclaim costs 9 (rowid) and 22 (keyed) us per row, with outlier
    calls up to 0.6 s (file temp) and 1.5 s (memory temp, keyed);
  - the untracked builds on the same disk slow down too (keyed
    untracked 12.8 -> 27.3 us per row);
  - the outliers point to filesystem flush stalls rather than reclaim
    itself, and `temp_store = memory` does not remove them. This is
    not proven.
- Temporary-file bytes: strace of the 100k run, all six samples with
  `SQLITE_TMPDIR` on disk:
  - 48 MB of `etilqs_*` temp writes against 726 MB of WAL and 235 MB of
    database writes;
  - temp writes are about 7 % of WAL bytes and are not split by phase.
- The tracked build cost per row rises from about 4 to 11 us over the
  first 100k rows, then stays flat to 1M. This is B-tree depth and cache
  behaviour, not growth with log size.
- No substantive maintenance problem, so no redesign.

### Correctness qualification

OR IGNORE and constraint failures:

- The flush uses `UPDATE OR IGNORE` (moves) and `INSERT OR IGNORE`
  (inserts) on the log. OR IGNORE skips a row on any constraint
  failure, not only the intended primary-key conflict.
- A new test checks the log schema for rowid, composite and quoted-type
  tables: only the primary key and `rev NOT NULL` constrain it. There is
  no CHECK, UNIQUE (beyond the primary key), foreign key, generated
  column or DEFAULT expression, exactly one non-unique revision index,
  no STRICT, and only the after-delete trigger.
- Key columns can't be NULL:
  - a nullable rowid-table PRIMARY KEY is refused (Unsupported, tested);
  - WITHOUT ROWID keys are NOT NULL;
  - a NULL key passed directly to `_zova_ct_acc_add` names no row and
    logs nothing (tested).
- This found two defects in #408's own log DDL (the code is not on
  main), both now fixed:
  1. The log copied each key's declared type text. A quoted type such
     as `"check(0)"` became a CHECK constraint on the log, and OR IGNORE
     then dropped every key silently (0 log rows, and `verify()` still
     held).
  2. A STRICT table's `ANY` key got NUMERIC affinity in the log, which
     merged `'1'` and `1` into one key (2 log rows for 3 keys).
  - Fix: the log declares each key column's affinity (SQLite's
    determination rules; STRICT `ANY` -> blob), with the key's
    collation.
  - Mutation `declared-type` restores the copied type, and the test
    "declared-type mutation: the log drops or merges keys" fails.

Poisoning:

- Test "a flush failing after any step leaves no partial write, at every
  flush point":
  - fault injected after each flush step (moves, insert, summaries,
    counters);
  - at each flush point (COMMIT xSync, mid-statement `flush_bytes`,
    read flush);
  - for rowid and composite keys, with a move and a new key in the same
    flush.
- COMMIT and statement faults end with the transaction rolled back and
  the log, summaries and state equal to before. A read-flush fault rolls
  back its own savepoint and the transaction then commits. Redoing the
  work gives the reference state.
- Mutation `no-poison` makes "no-poison mutation: a statement's failed
  flush commits partial writes" fail.

Prepared transactions:

- Test "a prepare that moves retained keys and enforces the budget
  resolves like a direct commit":
  - a composite NOCASE table with a lagging consumer and a 3-key budget;
  - a prepared upsert moves a retained key (`'K'` matches `'k'`) and
    adds one, exceeding the budget, so it expires the consumer and
    advances the floor;
  - commit resolution and resolution by the next opener after a restart
    give the direct-commit state;
  - abort restores the prior state;
  - while prepared, another handle sees Busy and the unchanged state.
- The existing prepare tests cover a refused prepare (duplicate id),
  resolution retries with the same and the opposite decision, restart
  recovery and a prepare whose key flush fails.

Suites (local, eatmydata):

- the complete `zig build test`: 94/94 steps, 1334 of 1342 tests passed,
  8 skipped, 15 minutes;
- this includes `test-change-capture` with the named mutation tests
  (`no-poison`, `declared-type` and the earlier ones), and the CWAL,
  replication and crash steps.
