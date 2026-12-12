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
  the revision summary `_zova_ct_rev_<id>`, log triggers `_li/_lu/_ld`
  that keep four exact counters, and the enforcement trigger `_e`.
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
