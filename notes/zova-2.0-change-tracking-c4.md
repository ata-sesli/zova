# Change tracking C4: public API, C ABI, bindings and CLI (#413)

Status: implemented on `work/issue-413-c4`. The user approved D1–D10 and the
result codes (C4: 113–119) on 2026-12-12; the decisions are recorded on
#413. C3 (#408, `notes/zova-2.0-change-tracking-c3.md`) is the engine this
exposes. The user documentation is `docs/change-tracking.md`; the surface is
alpha until 2.0.0-beta.1 (`API_STABILITY.md`).

## Surface

- Zig: `zova.Database.trackTable`, `untrackTable`, `setTrackingBudgets`,
  `registerTrackingConsumer`, `unregisterTrackingConsumer`,
  `trackingConsumerExpiry`, `readTrackingPage`, `acknowledgeTracking`,
  `maintainTracking`, `resetTracking`, `trackingStatus` (optional physical
  page count). `verify` stays internal (D8).
- C ABI (`include/zova.h`, request-struct style): `zova_database_track_table`,
  `_untrack_table`, `_set_tracking_budgets`, `_register_tracking_consumer`,
  `_unregister_tracking_consumer`, `_tracking_consumer_expiry`,
  `_read_tracking_page` (+ `zova_tracking_page_free`),
  `_acknowledge_tracking`, `_maintain_tracking`, `_reset_tracking`,
  `_tracking_status` (+ `zova_tracking_status_free`).
- Statuses 113–119: `ZOVA_TRACKING_BACKPRESSURE`, `_EXPIRED`,
  `_INCARNATION_CHANGED`, `_NOT_TRACKED`, `_ALREADY_TRACKED`,
  `_CONSUMER_NOT_FOUND`, `_ORPHANED`. `RAISE(ABORT, 'TrackingBackpressure')`
  maps to 113 from `exec` and from a stepped statement (D6).
- Rust (`zova`, `zova-sys`), Python, JavaScript (sync and `AsyncDatabase`),
  Go: the same eleven calls, with tests in each.
- CLI: `zova tracking status [--json] <file.zova> [table]`.
- WASM: not available (no `zova_sqlite.c` in the browser build); allow-listed
  in `scripts/abi-coverage-allowlist.json` and stated in
  `bindings/wasm/README.md`.

## Decisions taken during implementation

### Every handle attaches at open; reload only on a lookup miss (D1)

`zova.Database` attaches a `Tracker` at open and again after a
commit-protocol switch; a replication standby does not. A failed attach
leaves the open succeeding and records the error; tracked writes on that
handle then fail. `Capture.adopt` runs only when a capture SQL function
names a table id the handle has not loaded, which only a tracked table's
triggers do. Untracked writes reach no capture function and the preupdate
hook returns at once when the handle tracks nothing, so they run no
metadata query. The benchmark below counts the reloads: zero on untracked
writes, one per handle for a table tracked after it opened.

The mutation `no_adopt` (a miss does not reload) makes the adoption test
fail with the write refused.

### Cursors bound to tracking identity and registration

A cursor is `"ZCT\x01"`, table id, incarnation, consumer registration,
revision and the key it stopped at. A cursor from before an untrack and
track (new id), a reset (new incarnation), an unregister and register
(new registration) or for another consumer is refused with
`ZOVA_TRACKING_INCARNATION_CHANGED`; each case has a test. Mutation
`cursor_unbound` (registration not checked) makes the re-registration case
fail.

### Error precedence kept from C3

`live()` checks the consumer before the table: a consumer that expired, or
that a reset left stale, reports `EXPIRED` or `INCARNATION_CHANGED` even
when the table was dropped. Only a live consumer sees `ORPHANED`. This is
C3's order, kept and documented; the binding tests register a fresh
consumer before the drop to observe `ORPHANED`.

### Backpressure looks at the history a write finds

The hard-limit check runs as a write starts, against the existing history,
not the history the write adds (C3 design: "Retained <= H_ret + one
transaction"). One large transaction can therefore take a table past a
limit by its own size, and the writes after it fail until cleanup catches
up. One-row writes with a tiny key budget instead expire the consumers and
reclaim as they go, and are not refused. `docs/change-tracking.md` says
so; the Go and JavaScript tests reach backpressure through one 5,000-row
commit followed by a one-row write.

### Generated C declares the preupdate API

`scripts/update-generated-c.sh` now passes `-DSQLITE_ENABLE_PREUPDATE_HOOK`
to translate-c, as `build.zig` does for the Zig build. On main the C ABI
did not reach change capture, so the generated-C path never needed it;
with D1 every handle does. `zova_sqlite.c` was already compiled with the
flag in every package.

### JavaScript optional fields

Absent values on result objects (`TrackingEntry.row`,
`TrackingConsumerStatus.expiry`, `TrackingStatus.table`,
`TrackingStatus.physicalPages`) are optional fields, as in the other JS
result types; napi returns `undefined` for them. `trackingConsumerExpiry`
returns `null` when the consumer has not expired.

## Lazy reload qualification

| axis | test |
|---|---|
| handles, cached statements | `a handle open before a table was tracked adopts it at its next write` (plain WAL and CWAL): a statement prepared before tracking records its write |
| schema changes | same test: rename keeps the id; an added column is seen at the next write |
| untrack / retrack | same test: a new id the handle had not loaded is adopted |
| second table | same test: a table tracked after the handle loaded the first |
| commit-protocol switch | `a commit-protocol switch attaches the reopened handle's tracker with the new hooks` |
| processes | Python `test_a_process_open_before_tracking_records_its_writes` (a subprocess holds its handle across `track_table`) |
| bindings | Rust, Go, JS: a handle opened before tracking records its writes |
| mutation | `no-adopt mutation: a handle open before tracking refuses the write` |

## Performance (G2/G3 after public integration)

Method as in the C3 qualification: `zig build bench-change-capture
-Doptimize=ReleaseFast`, `<dir> <variants> 7 [plain|cwal]` on `/dev/shm`,
7 interleaved passes, medians, no eatmydata, not pinned. Overhead against
the matching untracked baseline (rowid minus `none`, keyed minus
`keyed_none`), in us.

Benchmark changes for C4:

- `none` and the other variants detach the tracker the handle now attaches
  at open, so `none` stays the no-capture baseline of C3.
- `attached`: the handle's own tracker kept, no table tracked (G2 for D1).
- `adopted`: another handle tracks `t` after this one opened; this handle's
  tracker adopts it at its first write (compare with `logged`).
- Both print `ADOPT <variant> runs N`: the number of reloads in the sample.

The C2 `untracked` variant attaches the legacy capture with its own
`sqlite3_commit_hook`, which replaces CWAL's; under CWAL it fails at the
first commit with SQLITE_IOERR_WRITE. That is a benchmark limitation that
predates C4 (the C3 CWAL table omits it too) and no API reaches it; the
CWAL run uses `untracked_log` and `attached` for G2.

### G2: untracked writes

| variant | protocol | one-row I/U/D/R | batched I/U/D/R | reloads per sample |
|---|---|---|---|---|
| attached | plain | -0.06 / +0.04 / +0.18 / +0.29 | +0.05 / +0.04 / +0.03 / +0.05 | 0 (7 of 7) |
| attached | cwal | +0.07 / +0.22 / +0.11 / +0.26 | +0.04 / +0.04 / +0.03 / -0.03 | 0 (7 of 7) |
| untracked_log | plain | -0.05 / +0.20 / +0.34 / +0.55 | +0.05 / +0.04 / +0.09 / +0.21 | |
| untracked_log | cwal | -0.11 / +0.21 / +0.23 / +0.36 | +0.04 / +0.04 / +0.09 / +0.01 | |

`none` spread (max - min) is 0.4..1.3 us one-row and 0.04..0.21 us/row
batched: the G2 deltas are within noise. G2: met.

### G3: approved matrix

| workload | protocol | one-row I/U/D/R | batched I/U/D | batched R | limits (one-row; I/U/D; R) | G3 |
|---|---|---|---|---|---|---|
| rowid logged | plain | 30.0 / 30.4 / 29.6 / 36.8 | 2.74 / 2.41 / 2.66 | 5.48 | 50; 4; 8 | pass |
| rowid logged | cwal | 30.7 / 31.0 / 30.0 / 37.4 | 2.68 / 2.23 / 2.49 | 5.26 | 50; 4; 8 | pass |
| rowid retained | plain | 29.8 / 39.7 / 39.1 / 51.8 | 3.37 / 3.76 / 3.97 | 6.46 | 60; 5; 8 | pass |
| rowid retained | cwal | 30.8 / 39.9 / 40.1 / 53.4 | 3.36 / 3.47 / 3.94 | 6.19 | 60; 5; 8 | pass |
| rowid enforced | plain | 46.1 / 47.1 / 45.9 / 65.0 | 2.70 / 2.41 / 2.57 | 5.38 | 80; 4; 8 | pass |
| rowid enforced | cwal | 47.8 / 47.0 / 47.2 / 66.4 | 2.63 / 2.29 / 2.57 | 5.15 | 80; 4; 8 | pass |
| composite logged | plain | 33.8 / 34.2 / 35.6 / 41.2 | 5.21 / 5.28 / 5.86 | 15.74 | 50; 8; 20 | pass |
| composite logged | cwal | 34.4 / 35.4 / 37.4 / 41.6 | 5.35 / 5.58 / 5.97 | 15.72 | 50; 8; 20 | pass |
| composite retained | plain | 34.1 / 42.8 / 44.1 / 57.9 | 6.31 / 7.82 / 8.44 | 20.52 | 75; 10; 25 | pass |
| composite retained | cwal | 34.7 / 45.8 / 45.5 / 60.2 | 6.37 / 8.03 / 8.64 | 20.46 | 75; 10; 25 | pass |

`adopted` (the handle's own tracker, after one reload) matches `logged`:
plain one-row 29.5 / 29.3 / 30.0 / 37.0 against 30.0 / 30.4 / 29.6 / 36.8,
batched 2.63 / 2.27 / 2.57 / 5.37 against 2.74 / 2.41 / 2.66 / 5.48; CWAL
the same within noise.

Against the C3 qualification, no figure is more than 0.6 us (one-row,
plain retained update) or 0.24 us/row (batched, CWAL retained delete)
higher; most are lower. Largest spreads: one-row 6.3 (plain enforced delete) and
11.3 (cwal keyed_retained update); batched at most 1.03.

### Rerun after merging main (P6, 6e66a63)

Same method, on the merge of main into this branch (P6 merged first on
the ABI surface). `ADOPT attached runs 0` and `ADOPT adopted runs 1` in
all 7 passes of both protocols.

| variant | protocol | one-row I/U/D/R | batched I/U/D/R |
|---|---|---|---|
| attached | plain | +0.20 / +0.00 / +0.07 / +0.17 | +0.03 / +0.03 / +0.03 / +0.07 |
| untracked_log | plain | +0.09 / +0.01 / -0.02 / +0.79 | +0.04 / +0.06 / +0.08 / +0.16 |
| attached | cwal | +0.33 / +0.10 / -0.17 / -0.01 | +0.01 / +0.04 / +0.02 / +0.03 |
| untracked_log | cwal | +0.09 / +0.24 / +0.14 / +0.14 | +0.03 / +0.04 / +0.08 / +0.09 |

| workload | protocol | one-row I/U/D/R | batched I/U/D | batched R | limits (one-row; I/U/D; R) | G3 |
|---|---|---|---|---|---|---|
| rowid logged | plain | 30.3 / 29.4 / 29.6 / 37.1 | 2.71 / 2.40 / 2.77 | 5.54 | 50; 4; 8 | pass |
| rowid retained | plain | 30.1 / 40.3 / 40.7 / 52.6 | 3.46 / 3.78 / 4.11 | 6.57 | 60; 5; 8 | pass |
| rowid enforced | plain | 46.4 / 46.8 / 47.0 / 65.8 | 2.77 / 2.42 / 2.56 | 5.48 | 80; 4; 8 | pass |
| composite logged | plain | 33.4 / 34.2 / 35.0 / 39.9 | 5.25 / 5.34 / 6.09 | 16.15 | 50; 8; 20 | pass |
| composite retained | plain | 34.4 / 44.0 / 44.1 / 58.5 | 6.50 / 7.79 / 8.56 | 20.59 | 75; 10; 25 | pass |
| rowid logged | cwal | 30.4 / 30.6 / 30.1 / 37.6 | 2.55 / 2.24 / 2.38 | 5.41 | 50; 4; 8 | pass |
| rowid retained | cwal | 30.2 / 40.4 / 40.4 / 53.9 | 3.30 / 3.45 / 3.65 | 6.19 | 60; 5; 8 | pass |
| rowid enforced | cwal | 47.9 / 47.3 / 47.9 / 67.4 | 2.57 / 2.37 / 2.45 | 5.37 | 80; 4; 8 | pass |
| composite logged | cwal | 36.1 / 35.7 / 37.2 / 42.0 | 5.52 / 5.46 / 6.05 | 16.29 | 50; 8; 20 | pass |
| composite retained | cwal | 36.2 / 46.2 / 47.0 / 62.6 | 6.60 / 8.13 / 8.78 | 21.14 | 75; 10; 25 | pass |

G2 and every G3 row: met.
