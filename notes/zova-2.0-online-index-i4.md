# Online index build I4: public API, C ABI, bindings and CLI (#419)

Status: implemented on branch `work/issue-419-i4` (one PR, Refs #419). The
user approved D1–D9 on 2026-12-14 with these clarifications: destroying a
handle releases it and never cancels; closing a database with a live handle
is `ZOVA_MISUSE`; codes 120–122; the D5 states below. G4 on CWAL is still not
qualified (#417); I4 changes no engine behavior or default.

What landed, and where it differs from the draft below:
- **States (D5).** `incomplete`, `awaiting_validation`, `declared`,
  `cancel_interrupted`, `index_missing` and `index_changed`, classified from
  the row and the index's stored statement. No progress fraction is stored.
- **Early refusal (D3).** `startIndexBuild` returns the start's violation
  through an out parameter (C: the request's `out_violation`; Rust:
  `start_index_build_reporting`; Python: the exception's `violation`; Go:
  `*IndexBuildRefusedError`; JavaScript: `IndexBuildRefusedError`). The
  status detail says the key is in the violation.
- **Handle lifetime (D6).** The C ABI refuses closing a database (and
  `begin_fresh_build`) while a build handle is live. Bindings follow their
  existing rules: Rust and Python handles keep the database alive, Go's
  `DB.Close` releases live handles (as it does statements and fresh builds),
  and JavaScript's `close` fails while a handle is open.
- **Bindings (D7).** Python's `step` and `run` release the GIL, and `run`
  calls `check_signals` between steps. JavaScript's
  `AsyncDatabase.runIndexBuild(build, { signal })` and `IndexBuild.runAsync`
  step on the worker thread pool, one step per lock, and an abort stops at a
  step boundary with `ZOVA_INTERRUPTED`.
- **CLI (D8).** `zova index build|resume|cancel|status [--json]`, default
  options only, no periodic progress output. The SIGINT/SIGTERM handler is
  installed before the database opens, so a signal during the start stops
  the build before its first step; the command reports `Interrupted` (exit
  code 3) and the build stays resumable.
  On Windows the C runtime's SIGINT and SIGBREAK (Ctrl-C and Ctrl-Break) do
  the same; the test raises SIGINT through the runtime, not a console event.
- **Docs.** `docs/online-index.md`, `API_STABILITY.md` and the browser
  README; the WASM ABI allow-list names the 11 functions.

The rest of this file is the preparation draft, kept as written.

Engine: `src/online_index.zig` (I1 #411, I2 #415, I3 #417). The public
surface follows C4 (#413, `notes/zova-2.0-change-tracking-c4.md`):
- the same request-struct C style;
- every binding in the same PR;
- a CLI command, user documentation in `docs/`, and the WASM allow-list.

## Fixed by earlier decisions

- **Main only** (user, 2026-12-14, on #419). Builds are exposed for tables
  in the main member only. A target in another member returns
  `InvalidArgument`, with the existing invalid-argument code, and modifies no
  database state. Every surface documents the limit. Tables outside main are
  #476 (post-2.0).
- **No storage change.** `_zova_index_builds` and the change-tracking
  tables are format 16 and frozen since M-F16. I4 adds no column, table or
  fixture.
- **G4 qualified defaults.** `batch_budget_us` 40 ms, `max_duty_percent`
  50, `max_snapshots` 8. The public options expose these only, and never
  `mutation`.

## Engine facts the surface must respect

- **Transactions.** `start`, `resumeBuild`, `cancelBuild` and `step` run
  their own transactions and refuse to run inside a caller's transaction
  (`checkCall`). Between steps the connection is in autocommit, and the
  application may use the same handle. A caller transaction that is open
  when the next step runs makes that step fail without writing.
- **Blocking.** `step` first sleeps out the pause owed to writers, with no
  lock held, then runs one batch, about 40 ms by default. `run` loops until
  done. A blocking `run` holds the binding's thread for the whole build.
- **Stopping and leftovers.** Stopping between steps leaves a valid partial
  index, its state row, its consumer and any owned tracking. A process exit
  leaves the same.
  - `resumeBuild(name)` continues such a build.
  - `cancelBuild(name)` removes it.
  - `Build.cancel()` switches a running build to cancellation, which then
    proceeds by `step`.
- **Errors** (`online_index.Error` = `tracking.Error` plus the three
  below):
  - `InvalidArgument`: parse errors, options, a reserved table, another
    member, or no row for resume or cancel.
  - `AlreadyExists`: an index or table of the name exists, unless the
    statement says IF NOT EXISTS; then `start` returns null.
  - `IndexChanged`: the index was dropped, replaced or renamed under the
    build, or a second execution of the same build won.
  - `Constraint`: a unique build is refused. `Build.violation` holds the
    duplicate key as SQL literals and where it was found.
  - `Expired`: the snapshot budget was spent. The build stays resumable.
  - Tracking errors, and `Busy`.
- **Progress, in process only.** `run_pos` / `run_last` (snapshot run),
  `stats` (batches, run, backlog and cancel entries, snapshots, timing),
  `phase`, and `extent` during cancellation.
- **Progress, durable.** Another process sees only the row (`phase`,
  `batches`, `consumed`, `owns_tracking`, `target_sql`) and the index's
  stored statement, whose WHERE coverage bound shows how far the build got.

## Proposed surface

### Zig (`zova.Database`)

- `startIndexBuild(allocator, sql, options) Error!?*IndexBuild`. It returns
  null for IF NOT EXISTS when the index exists.
- `resumeIndexBuild(allocator, name, options) Error!*IndexBuild`.
- `cancelIndexBuild(allocator, name, options) Error!*IndexBuild`, for a
  leftover build.
- `IndexBuild`:
  - `step() Error!bool`
  - `run() Error!void`
  - `cancel() Error!void`
  - `progress() IndexBuildProgress`
  - `violation() ?IndexBuildViolation`
  - `deinit()`
- `indexBuildStatus(allocator, name) Error!IndexBuildStatus` and
  `listIndexBuilds(allocator) Error![]IndexBuildStatus`. Both read the row
  and the stored statement only, so another process can use them.
- The tracker comes from `trackerFor()`, as in C4.

### C ABI (`include/zova.h`)

- An opaque `zova_index_build`, like `zova_fresh_build`.
- Constructors, each with a request struct carrying `out_build`:
  - `zova_database_start_index_build`
  - `zova_database_resume_index_build`
  - `zova_database_cancel_index_build`
- Operations on the handle:
  - `zova_index_build_step(build, *done)`
  - `zova_index_build_cancel`
  - `zova_index_build_progress(build, *progress)`, a fixed struct with no
    allocation;
  - `zova_index_build_violation` (owned; freed by
    `zova_index_build_violation_free`);
  - `zova_index_build_destroy`.
- Status: `zova_database_index_build_status` / `_list_index_builds`, with
  `_free`.
- New result codes from 120 (see D4).

### Bindings

- Rust (`zova`, `zova-sys`) first.
- Python and JavaScript wrap the Rust binding: sync, plus `AsyncDatabase`
  for JavaScript; Python releases the GIL in `step` and `run`.
- Go calls the C ABI.
- Every binding exposes `step`, `cancel`, `progress` and `run`.
- Tests in each language, as in C4.

### CLI

- `zova index build <file.zova> <sql>`: run to completion, printing
  progress each second; Ctrl-C stops between steps.
- `zova index resume <file.zova> <name>`
- `zova index cancel <file.zova> <name>`
- `zova index status [--json] <file.zova> [name]`

### Docs and WASM

- `docs/online-index.md`:
  - What readers see during a build: the planner uses the partial index
    only for queries the coverage implies; the index is complete only at
    the end.
  - Writers' cost and the duty cycle.
  - Unique builds and their refusal.
  - Resume and cancel after a stop or a crash.
  - The main-only limit.
  - CWAL and replication behavior.
- WASM: not available. The browser build has no preupdate hook, as in C4.
  It goes in the allow-list and in `bindings/wasm/README.md`.

## Decisions for the user (proposals)

- **D1, handle shape.** A steppable handle (step, progress, cancel), with
  `run` as a convenience, rather than one blocking call with a progress
  callback. A callback through every binding is harder to make cancel-safe,
  and the engine is already step-based.
- **D2, options exposed.** `batch_budget_us`, `max_duty_percent` and
  `max_snapshots`, plus tracking budgets when the build starts tracking. Not
  `initial_batch`, `min_batch` or `max_batch`, which are G4 tuning, unless
  the user wants them.
- **D3, unique refusal.** `ZOVA_CONSTRAINT` (existing code 12), with the
  duplicate key from `zova_index_build_violation` as SQL literals. The
  refused build has already removed its index and row.
- **D4, new codes from 120.**
  - `ZOVA_INDEX_CHANGED` (120).
  - `ZOVA_INDEX_BUILD_EXPIRED` (121), for snapshots spent. It is distinct
    from `ZOVA_TRACKING_EXPIRED` (114) because the remedy differs: resume,
    rather than register again. The alternative is to reuse 114.
  - `AlreadyExists`: a generic `ZOVA_ALREADY_EXISTS` does not exist yet, so
    either add `ZOVA_INDEX_EXISTS` (122) or map it to `ZOVA_CONSTRAINT`.
    Proposal: 122.
- **D5, durable status.** Status and list read the row and the stored
  statement. They report the phase, the batches, whether the build is
  unique, cancelling or complete, and the coverage bound as text. A
  fraction of progress is reported only by the in-process `progress()`,
  because the run's length is not stored. No storage change.
- **D6, handle lifetime.** A build handle must be destroyed before its
  database closes. Closing with a live build returns `ZOVA_MISUSE`, the
  statement-handle rule. The alternative is to close it implicitly.
- **D7, `run` in bindings.** Blocking `run` in sync APIs. JavaScript's
  `AsyncDatabase.runIndexBuild` steps on the worker and returns a promise.
  Python's `run` releases the GIL and checks for signals between steps.
- **D8, CLI interruption.** Ctrl-C stops after the current step and prints
  how to resume or cancel. It does not cancel automatically.
- **D9, read-only and standby handles.** Refused with the existing
  `ZOVA_READ_ONLY` / `ZOVA_REPLICATION_STANDBY` before any write.

## Tests (plan)

- Zig API: start, step and run to completion; IF NOT EXISTS; a target in
  another member returns `InvalidArgument` and modifies no state; resume
  after `deinit` mid-build; cancel of a running build and of a leftover;
  unique refusal with the violation; `IndexChanged` after a concurrent
  DROP; status and list from a second handle; options validation.
- C ABI: the same set in `tests/c_abi_smoke.c` and the header smoke; ABI
  coverage.
- Each binding: start/step/progress/run, cancel, resume, unique refusal,
  the main-only refusal.
- CLI: `tests/cli.zig` covering build, status (text and JSON), resume and
  cancel.
- No new engine guard is planned. If one is added, it gets a named mutation
  whose run must fail.
