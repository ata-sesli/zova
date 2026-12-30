//! Online index build (#412, I1): an ordinary SQLite index built in index
//! key order while writers keep writing, driven by the table's change
//! tracking log (#408), with deferred uniqueness (#415, I2), resumable from
//! its durable state, built on CWAL sets and cancelled in bounded batches
//! (#417, I3a and I3b). Internal: the public API is I4 (#419); the kill
//! matrix and replication are the rest of I3 (#417).
//!
//! The index exists from the start as a partial index whose predicate is the
//! coverage `[W AND] entry < bound`: SQLite itself maintains every entry
//! below the bound for every writer, and the build fills the rest in key
//! order, one short write transaction (a batch) at a time.
//!
//!   start : one write transaction creates the index empty (on a stub table,
//!           so no scan) and moves its catalog row onto the table with the
//!           coverage `0`. The builder's tracking consumer is registered
//!           first, so every change after the snapshot below is in the log.
//!   run   : a read transaction (no writer waits) snapshots every entry at or
//!           above the bound into a temp table, sorted in index order.
//!   batch : one write transaction reads the log into the changed-row table
//!           (each changed row's current entry, and whether it is pending:
//!           present at or above the bound), picks the next bound `hi` so
//!           that about `batch` entries lie below it, appends to the index b-
//!           tree (an imposter table on its root page) the run's entries in
//!           [bound, hi) of rows not changed since the snapshot plus the
//!           pending entries below `hi`, popped in entry order from the
//!           backlog index, and widens the coverage to `hi`. The last batch
//!           installs the target statement (for UNIQUE, without UNIQUE).
//!
//! Deferred uniqueness (CREATE UNIQUE INDEX): writers may add duplicate keys
//! until the index is declared UNIQUE, so the build checks for them, as an
//! offline CREATE UNIQUE INDEX does, and refuses with `Constraint`. A key
//! with a NULL column is distinct from every other; keys compare with the
//! index's collations; rows outside a partial index's WHERE do not count.
//!
//!   early : `start` checks the first snapshot's run for adjacent equal
//!           keys: duplicates already there fail the start.
//!   scan  : after the last batch (index complete, still not UNIQUE, phase
//!           `building`, consumer kept), one read transaction reads the log
//!           head V and groups the index, through itself in its order, for
//!           a key with two entries. A duplicate is then either there at V
//!           between rows unchanged since, which the scan finds, or has a
//!           row changed after V.
//!   late  : rounds in read transactions probe the rows changed since V or
//!           the last round: each present row's key, counted in the index.
//!           When the window left fits a batch, stops shrinking (writers
//!           outpace the probes), or `max_late_rounds` rounds have run, the
//!           final write transaction probes the rest and declares UNIQUE
//!           (from then on SQLite enforces it). It is a batch for the
//!           costs, pauses and state, and starts the `finishing` phase.
//!   refuse: the build becomes its cancellation (below), whose last step
//!           fails with `Constraint`.
//!
//! A consumer expiry during the checks scans again. The durable state does
//! not change: until the declaration, the row is in phase `building` with
//! the UNIQUE target statement, and the index is a valid non-unique one.
//!
//! Cancellation (`Build.cancel`, `Build.cancelBuild`): the index's entries
//! go from the top in index order, a batch per write transaction, so the
//! write lock is held as for a build's batch and every committed state is a
//! valid partial index.
//!
//!   first : one write transaction sets the phase `finishing` (passing owned
//!           tracking to another build of the table, as at the end of a
//!           build), releases the consumer, and deletes the first batch:
//!           from then on the statement is never the target.
//!   batch : reads the top `batch` + 1 entries through the imposter in
//!           reverse index order, deletes the top `batch` by their whole
//!           entry (the imposter's key), and lowers the coverage to the
//!           lowest entry deleted: `[W AND] entry < B'`. With no more than
//!           `batch` left, it deletes them all and stores the coverage `0`.
//!   drop  : the next transaction drops the empty index, O(1) pages; then
//!           the cleanup removes owned tracking and the row.
//!
//! A cancellation in progress is phase `finishing` with a coverage, which
//! no build writes (a build's `finishing` statement is its target). It is
//! recognized positively: the bound read from the statement must render it
//! again byte for byte (or the coverage is `0`), the row's table must be
//! the target's, and the consumer must be released; anything else is
//! refused with `IndexChanged`, writing nothing. Resume refuses it. A row
//! whose index is gone (the drop committed, the cleanup did not) is
//! cleanup only.
//!
//! A changed row's run entry is stale, so the changed-row table keeps every
//! row changed since the snapshot (popped or not) for the whole build. Its
//! backlog index holds only pending rows, ordered like the index, so a batch
//! pops in O(log n + popped). It is an index on a table keyed by the row's
//! key, not a WITHOUT ROWID table keyed by the entry: entry columns can be
//! NULL, and a WITHOUT ROWID key cannot.
//!
//! Durable state (format 16): `_zova_index_builds` holds one row per build,
//! written in the start transaction and in every batch's: the index and
//! table, the tracking id, whether the build owns the table's tracking, the
//! phase (`building`, then `finishing` from the last batch until the
//! consumer and owned tracking are gone), the target statement, the log
//! revision consumed and the batch count. A failed or interrupted build
//! leaves its row and its valid partial index; `Build.resumeBuild`
//! continues it from the row and the index's statement alone, in any
//! process, and `Build.cancelBuild` cancels it from them.
//!
//! Tracking (#408): the build tracks an untracked table itself and owns
//! that tracking; on a tracked table it only adds its consumer, named
//! `_zova_index_build:<index>` (the public API refuses `_zova_` consumer
//! names). Every writer of the table during a build needs a tracker (a Zova
//! 2.0 handle). Untracking or resetting the table fails the build at its
//! next batch; a consumer expiry (budgets, lag) only snapshots again, up
//! to `Options.max_snapshots` snapshots per execution, then fails the build
//! with `Expired`. At
//! the end, owned tracking passes to another build of the table, stays if
//! someone else registered a consumer, and is removed otherwise.
//!
//! Lock waits (`ShortPoll`): a batch tries for the write lock every 100 µs
//! up to the connection's busy timeout. Writers that hold the write lock
//! without pause can still starve a build; its batch then fails with `Busy`
//! and may be retried. The public build call (I4) must say so.
//!
//! CWAL: the build's write transactions are declared on main only, and
//! wait in CWAL's own way (its polls up to the set's busy timeout; no
//! `ShortPoll`). A prepared transaction holding main makes a batch `Busy`
//! at once, whatever the timeout, and leaves the build as between batches;
//! one holding another member does not stop it.
//!
//! Main only (#476): a build's table must be in main. An index named in
//! another schema, or a table found only outside main (a bound store, an
//! attached or temp database), is refused with `InvalidArgument` before
//! anything is written, by `start`, `resumeBuild` and `cancelBuild`. Tracking and the
//! build state are main's (C3); other members' tables are post-2.0.
//!
//! Pauses (`max_duty_percent`): after a batch that read writers' changes
//! from the log, the next batch waits so that the build holds the write
//! lock at most that share of the time; writers waiting in SQLite's
//! backoff (sleeps of up to 100 ms) take the lock meanwhile. The pause is
//! taken before the next batch's transaction, with no lock held. It counts
//! the ack's whole time, its wait for the lock included. Without writers
//! there is no pause.
//!
//! Every batch checks that the index's catalog row is the one the build
//! last wrote (name, table and statement) before it writes the b-tree: an
//! index dropped, replaced or moved by a rename fails the build
//! (`IndexChanged`) instead of writing to a page the build no longer owns.
//!
//! The coverage comparison is NULL-safe and lexicographic, with each
//! column's collation and direction (NULLs first ascending, last
//! descending), and never NULL. Bound values are SQL literals (`quote`, or
//! a cast blob for text with a NUL), so the stored schema uses only built-in
//! SQL and the index's own collations: any connection can parse it.

const std = @import("std");
const builtin = @import("builtin");
const sqlite = @import("sqlite.zig");
const tracking = @import("change_tracking.zig");
const tracking_time = @import("database/tracking.zig");
const cwal_set = @import("database/cwal_set.zig");

const bound_stores = @import("database/bound_stores.zig");
const c = sqlite.c;
const Footprint = sqlite.Footprint;
const Tracker = tracking.Tracker;

pub const Error = tracking.Error || error{
    InvalidArgument,
    /// The caller has a transaction open; the build runs its own.
    ObjectTransactionActive,
    /// An index or table of the requested name exists.
    AlreadyExists,
    /// The index's catalog row is not the one the build wrote: dropped,
    /// replaced, or moved by a table rename. The build stops.
    IndexChanged,
};

/// The build state (format 16).
pub const builds_table = "_zova_index_builds";
pub const builds_schema_sql =
    \\create table _zova_index_builds(
    \\  name text not null collate nocase primary key,
    \\  table_name text not null,
    \\  tracking_id integer not null,
    \\  owns_tracking integer not null check (owns_tracking in (0, 1)),
    \\  phase text not null check (phase in ('building', 'finishing')),
    \\  target_sql text not null,
    \\  consumed integer not null check (consumed >= 0),
    \\  batches integer not null check (batches >= 0)
    \\) without rowid, strict
;
/// A build's tracking consumer is this prefix and the index name.
pub const consumer_prefix = "_zova_index_build:";

const schemaSqlEqual = @import("database/metadata.zig").schemaSqlEqual;

/// Format-16 validation of the build objects: `_zova_index_builds` absent
/// or with its exact definition, and no other `_zova_ib_` object in main
/// (the start transaction's stub never outlives it). Rows need not name an
/// existing index: a dropped partial index leaves its build's row until a
/// build of that name replaces it, or I3 cleans it.
pub fn validateSchema(db: *sqlite.Database) sqlite.Error!bool {
    var stmt = try db.prepare(
        \\select
        \\  (select count(*) from main.sqlite_schema where name = '_zova_index_builds'),
        \\  (select sql from main.sqlite_schema where type = 'table' and name = '_zova_index_builds'),
        \\  (select count(*) from main.sqlite_schema where name like '\_zova\_ib\_%' escape '\')
    );
    defer stmt.deinit();
    if (try stmt.step() != .row) return false;
    if (!mutated(.ib_objects_allowed) and stmt.columnInt64(2) != 0) return false;
    if (stmt.columnInt64(0) == 0) return true;
    if (!mutated(.builds_kind_unchecked) and (stmt.columnInt64(0) != 1 or stmt.columnType(1) == .null)) return false;
    return mutated(.builds_schema_unchecked) or schemaSqlEqual(stmt.columnText(1), builds_schema_sql);
}

/// Test-only defects. Each must make an online-index test fail.
pub const Mutation = enum {
    none,
    /// `no-identity-check`: batches skip the catalog row check and find
    /// the root page by name.
    no_identity_check,
    /// `no-state-row`: batches do not update the build state.
    no_state_row,
    /// `reset-resnapshots`: a reset table history snapshots again instead
    /// of failing the build.
    reset_resnapshots,
    /// `untrack-always`: the end removes owned tracking even when another
    /// build of the table or another consumer still uses it.
    untrack_always,
    /// `bound-ignores-backlog`: the run's entry at the batch size is the
    /// next bound even with pending entries below it.
    bound_ignores_backlog,
    /// `merge-one-step`: a batch that merges stops after the first pending
    /// entry below the run's candidate, whatever lies below the next one.
    merge_one_step,
    /// `merge-tie-below`: a pending entry equal to the run's candidate
    /// counts as below it.
    merge_tie_below,
    /// `desc-predicate`: the coverage compares descending columns as
    /// ascending.
    desc_predicate,
    /// `skip-consume`: batches never read the log, so changed rows keep
    /// their stale run entries and their new entries are never added.
    skip_consume,
    /// `run-unfiltered`: the run entries of changed rows are appended too.
    run_unfiltered,
    /// `pending-all`: changed rows below the bound, which SQLite already
    /// maintains, are queued as pending too.
    pending_all,
    /// `backlog-key-order`: the backlog is popped in row-key order, not
    /// entry order.
    backlog_key_order,
    /// `busy-default`: lock waits keep the connection's busy handler.
    busy_default,
    /// `busy-no-deadline`: the short poll ignores the busy timeout.
    busy_no_deadline,
    /// `busy-timeout-lost`: a build call leaves the connection without its
    /// busy timeout.
    busy_timeout_lost,
    /// `pause-always`: the build pauses after every batch, with or without
    /// writers.
    pause_always,
    /// `pause-in-transaction`: the pause happens after the next batch has
    /// taken the write lock.
    pause_in_transaction,
    /// `no-autocommit-check`: a build starts inside an open transaction.
    no_autocommit_check,
    /// `no-option-check`: a build starts with invalid options.
    no_option_check,
    /// `no-reserved-table-check`: a build starts on a `_zova_` or `sqlite_`
    /// table.
    no_reserved_table_check,
    /// `no-stale-adoption`: a build does not take over the tracking a
    /// stale build of its name owned.
    no_stale_adoption,
    /// `no-table-check`: the start transaction does not check the table is
    /// the one whose layout the build read.
    no_table_check,
    /// `no-state-check`: a batch's build-state update may change no row.
    no_state_check,
    /// `no-index-row-check`: an index statement update may change no
    /// catalog row.
    no_index_row_check,
    /// `any-schema`: a build starts for an index named in a schema other
    /// than main, and builds it in main.
    any_schema,
    /// `non-main-allowed`: a build starts or resumes on a table found only
    /// outside main (a bound store, an attached or temp database).
    non_main_allowed,
    /// `no-exists-check`: a build starts with the index name already taken.
    no_exists_check,
    /// `virtual-table-allowed`: a build starts on a table whose statement
    /// is not a plain CREATE TABLE.
    virtual_table_allowed,
    /// `no-statement-validation`: the statement is not created on the
    /// table's temp copy, so SQLite never checks it.
    no_statement_validation,
    /// `shadowed-rowid`: a rowid table whose columns shadow every rowid
    /// name uses `rowid`, a column, as its key.
    shadowed_rowid,
    /// `builds-table-unchecked`: a build uses an existing
    /// `_zova_index_builds` whatever its definition.
    builds_table_unchecked,
    /// `expired-skips-snapshot`: an expired build consumer registers again
    /// without snapshotting again, so the changes it missed stay missing.
    expired_skips_snapshot,
    /// `resume-skips-byte-check`: resume takes the bound it read from the
    /// stored coverage without rendering it again and comparing.
    resume_skips_byte_check,
    /// `resume-bound-from-start`: a resumed build with a bound snapshots
    /// from the first entry, as a build that has none.
    resume_bound_from_start,
    /// `resume-empty-refused`: resume refuses a build whose coverage is
    /// still `0` (no batch yet).
    resume_empty_refused,
    /// `resume-complete-skips-checks`: a unique build resumed with its
    /// coverage complete probes only the rows changed after the resume,
    /// without the scan.
    resume_complete_skips_checks,
    /// `resume-finishing-skips-cleanup`: a build resumed in `finishing`
    /// reports done without its cleanup.
    resume_finishing_skips_cleanup,
    /// `resume-stale-row-accepted`: resume of a row whose index is gone
    /// cleans the row up and reports the build done.
    resume_stale_row_accepted,
    /// `resume-finishing-any-sql`: resume takes a row in `finishing` as
    /// cleanup only whatever the index's statement.
    resume_finishing_any_sql,
    /// `consumer-takeover-unchecked`: a batch or the final transaction
    /// reads the log from its consumer's position even when another
    /// execution of the build registered the consumer again past this
    /// one's.
    consumer_takeover_unchecked,
    /// `row-identity-unchecked`: resume and cancellation take a row whose
    /// table is not its target statement's table.
    row_identity_unchecked,
    /// `cancel-bound-not-lowered`: a cancellation batch deletes the top
    /// entries but leaves the coverage as it was.
    cancel_bound_not_lowered,
    /// `cancel-deletes-below-bound`: a cancellation batch also deletes the
    /// entry just below its new bound.
    cancel_deletes_below_bound,
    /// `cancel-first-batch-skipped`: the cancellation's first transaction
    /// sets `finishing` and releases the consumer but deletes nothing, so
    /// its statement stays what it was.
    cancel_first_batch_skipped,
    /// `cancel-drop-nonempty`: a cancellation drops the index in its first
    /// transaction, whatever it holds.
    cancel_drop_nonempty,
    /// `cancel-inherits-batch`: a running build's cancellation starts at
    /// the batch size the build adapted to, not at `initial_batch`.
    cancel_inherits_batch,
    /// `cancel-skips-byte-check`: a cancellation resumed in `finishing`
    /// takes the bound it read without rendering it again and comparing.
    cancel_skips_byte_check,
    /// `cancel-finishing-full-accepted`: a unique build's complete,
    /// undeclared statement in `finishing` (no state a build or a
    /// cancellation commits) is taken as complete.
    cancel_finishing_full_accepted,
    /// `cancel-consumer-unchecked`: a cancellation resumed in `finishing`
    /// with a coverage is accepted while the build's consumer is
    /// registered (its first transaction releases it).
    cancel_consumer_unchecked,
    /// `cancel-stale-by-table`: a cancellation takes a row as stale when
    /// its table has no index of its name, even if another table has one.
    cancel_stale_by_table,
    /// `commit-failure-ignored`: a batch or a cancellation batch whose
    /// commit fails (ENOSPC, EIO) goes on as if it had committed.
    commit_failure_ignored,

    // Mutations of code outside a build, selected through `test_mutation`.

    /// `parse-allows-nul`: the parser reads up to an embedded NUL.
    parse_allows_nul,
    /// `parse-allows-any-token`: parameters and illegal tokens parse as
    /// other tokens.
    parse_allows_any_token,
    /// `parse-no-create`: the first word may be other than CREATE.
    parse_no_create,
    /// `parse-no-index-keyword`: the word after CREATE [UNIQUE] may be
    /// other than INDEX.
    parse_no_index_keyword,
    /// `parse-no-if-not-exists`: IF may be followed by other words than
    /// NOT EXISTS.
    parse_no_if_not_exists,
    /// `parse-no-name-check`: the index name may be any token.
    parse_no_name_check,
    /// `parse-no-dotted-name-check`: the name after a schema may be any
    /// token.
    parse_no_dotted_name_check,
    /// `parse-no-on`: the word after the name may be other than ON.
    parse_no_on,
    /// `parse-no-table-name-check`: the table name may be any token.
    parse_no_table_name_check,
    /// `parse-no-list-open`: the token after the table name may be other
    /// than `(`.
    parse_no_list_open,
    /// `parse-allows-empty-item`: an empty item in the list is accepted.
    parse_allows_empty_item,
    /// `parse-allows-semicolon-in-list`: a `;` inside the list is accepted.
    parse_allows_semicolon_in_list,
    /// `parse-allows-unclosed-list`: an unclosed list ends at the input's
    /// last token.
    parse_allows_unclosed_list,
    /// `parse-allows-empty-where`: an empty WHERE is dropped.
    parse_allows_empty_where,
    /// `parse-allows-trailing`: tokens after the statement are accepted.
    parse_allows_trailing,
    /// `ib-objects-allowed`: format-16 validation accepts other
    /// `_zova_ib_` objects in main.
    ib_objects_allowed,
    /// `builds-kind-unchecked`: format-16 validation accepts a
    /// `_zova_index_builds` that is not exactly one table.
    builds_kind_unchecked,
    /// `builds-schema-unchecked`: format-16 validation accepts any
    /// definition of `_zova_index_builds`.
    builds_schema_unchecked,
    /// `open-skips-build-state`: opening a Zova database does not validate
    /// its build state.
    open_skips_build_state,
    /// `consumer-prefix-open`: an application may register a tracking
    /// consumer whose name starts with `_zova_`.
    consumer_prefix_open,
    /// `unique-early-skipped`: `start` does not check the first snapshot
    /// for duplicate keys; the scan after the last batch refuses them.
    unique_early_skipped,
    /// `unique-scan-skipped`: the scan after the last batch finds no
    /// duplicate.
    unique_scan_skipped,
    /// `unique-late-skipped`: rows changed after the scan are not probed.
    unique_late_skipped,
    /// `unique-late-from-head`: the probes start at the log head read after
    /// the scan, not at the scan's own revision.
    unique_late_from_head,
    /// `unique-nulls-counted`: keys with a NULL column count as equal.
    unique_nulls_counted,
    /// `unique-ignores-where`: the checks ignore a partial index's WHERE.
    unique_ignores_where,
    /// `unique-binary-compare`: the checks compare keys without the index's
    /// collations.
    unique_binary_compare,
    /// `unique-declared-on-violation`: a refused build declares the index
    /// UNIQUE anyway.
    unique_declared_on_violation,
    /// `unique-no-rescan-on-expiry`: a consumer expiry during the checks
    /// re-registers and continues the probes instead of scanning again.
    unique_no_rescan_on_expiry,
    /// `unique-round-from-head`: a probe round's watermark is the log head
    /// read after the round, not the round's own revision.
    unique_round_from_head,
    /// `unique-rounds-unbounded`: probe rounds go on while the window left
    /// exceeds a batch, however many there are and whether it shrinks.
    unique_rounds_unbounded,
    /// `snapshots-unbounded`: consumer expiries take snapshots beyond
    /// `max_snapshots`.
    snapshots_unbounded,
    /// `early-violation-dropped`: a start refused at its first snapshot
    /// reports no duplicate key.
    early_violation_dropped,
    /// `read-only-unchecked`: the public API starts, resumes or cancels a
    /// build on a read-only handle.
    read_only_unchecked,
    /// `status-ignores-coverage`: durable status reports any `building`
    /// row as incomplete, whatever its index's statement says.
    status_ignores_coverage,
};

/// Test-only: the mutation of code that runs without a build's options
/// (the parser, format validation, consumer names). Tests set it.
pub threadlocal var test_mutation: if (builtin.is_test) Mutation else void = if (builtin.is_test) .none else {};

pub fn mutated(which: Mutation) bool {
    return builtin.is_test and test_mutation == which;
}

/// A named point of the process-kill tests (`CWAL_KILL`,
/// src/online_index_crash_tests.zig): `oi-` and the name. Nothing without
/// CWAL's test hooks.
fn crashPoint(comptime name: []const u8) void {
    cwal_set.hit("oi-" ++ name);
}

pub const Options = struct {
    /// Target writer exclusion of one batch. Batches adapt their size to it.
    /// The default, 40 ms, is the one qualified by gate G4 (#412).
    batch_budget_us: u32 = 40_000,
    /// Entries in the first batch.
    initial_batch: u32 = 4096,
    min_batch: u32 = 16,
    max_batch: u32 = 1 << 20,
    /// Budgets for the table's tracking when the build starts it.
    budgets: tracking.Budgets = .{ .keys = 1 << 40, .bytes = 1 << 50 },
    /// While writers write the table, the share of time (percent, 1 to
    /// 100) the build may hold the write lock: after a batch that read
    /// writers' changes, the next batch waits `lock × (100 - d) / d`, with
    /// no lock held, where `lock` is the batch's and its ack's write-lock
    /// time. 100: no pause.
    max_duty_percent: u8 = 50,
    /// Snapshots one execution of the build may take (at least 1): the
    /// first, plus one per consumer expiry (an I1 snapshot from the bound,
    /// or a unique build's scan again). Probe rounds take none. When an
    /// expiry finds them spent, the build fails with `Expired` and leaves
    /// what any failed build leaves: its state row, its valid partial (or
    /// complete, not yet UNIQUE) index, its consumer and owned tracking,
    /// for `Build.resumeBuild` or I3's cancellation (#417). Not stored:
    /// every execution (a `start`, a `resumeBuild`, in any process) has
    /// the whole budget, so Zova does not bound the snapshots of an
    /// application that resumes again after `Expired`.
    max_snapshots: u32 = 8,
    mutation: Mutation = .none,
};

pub const Stats = struct {
    batches: u64 = 0,
    /// Entries appended from the snapshot run and from the backlog.
    run_entries: u64 = 0,
    backlog_entries: u64 = 0,
    /// Cancellation batches (also counted in `batches`) and the entries
    /// they deleted.
    cancel_batches: u64 = 0,
    cancel_entries: u64 = 0,
    /// Snapshots taken: one, plus one per consumer expiry.
    snapshots: u64 = 0,
    /// Writer exclusion of the longest batch and of all batches (from
    /// holding the write lock to the end of `commit`), and the start's
    /// whole duration.
    max_batch_ns: u64 = 0,
    total_batch_ns: u64 = 0,
    start_ns: u64 = 0,
    /// The longest wait for the write lock before a batch.
    max_wait_ns: u64 = 0,
    /// Duration of the snapshot reads (no writer exclusion).
    snapshot_ns: u64 = 0,
    /// The acks' total duration (a write transaction each, after a batch),
    /// and its parts (#417): acquiring the write lock; CWAL's automatic
    /// checkpoint, which the begin runs under the member's write
    /// reservation before acquiring (`cwal_set.autoCheckpointNs`);
    /// holding the lock with the commit (`Tracker.AckTimes`). The three
    /// add up to `ack_ns`, within the timer calls.
    ack_ns: u64 = 0,
    ack_wait_ns: u64 = 0,
    ack_work_ns: u64 = 0,
    ack_ckpt_ns: u64 = 0,
    /// The part of the batches' lock waits (`wait_total_ns`) spent in
    /// CWAL's automatic checkpoint, as `ack_ckpt_ns`.
    batch_ckpt_ns: u64 = 0,
    /// Pauses between batches for writers, and their total.
    pauses: u64 = 0,
    pause_ns: u64 = 0,
    /// All batches' time by part (see `BatchCosts`).
    wait_total_ns: u64 = 0,
    reconcile_ns: u64 = 0,
    construct_ns: u64 = 0,
    state_ns: u64 = 0,
    commit_ns: u64 = 0,
    /// Deferred uniqueness: the scans of the complete index (one, plus one
    /// per consumer expiry during the checks) and their read time; the
    /// probe rounds in read transactions, the rounds cut short (the final
    /// transaction probed a window that had not shrunk to a batch), and
    /// the rows probed in rounds and in the final transaction.
    unique_scans: u64 = 0,
    unique_scan_ns: u64 = 0,
    late_rounds: u64 = 0,
    late_forced: u64 = 0,
    late_probes: u64 = 0,
    late_probe_ns: u64 = 0,
};

/// Where a unique build found duplicate keys.
pub const Violation = struct {
    pub const At = enum {
        /// The first snapshot, in `start`.
        early,
        /// The scan of the complete index.
        scan,
        /// A row changed after the scan.
        late,
    };
    at: At,
    /// The duplicate key, as SQL literals (owned).
    key: [][]u8,

    /// Free an owned violation (`Build.startReporting`'s).
    pub fn deinit(self: *Violation, allocator: std.mem.Allocator) void {
        freeLiterals(allocator, self.key);
        self.key = &.{};
    }
};

/// The latest batch's costs, for measurements (`Build.last`).
pub const BatchCosts = struct {
    /// The batch size it aimed at (`adapt`), and the entries it wrote.
    target: u32 = 0,
    entries: u64 = 0,
    /// Tracking-log changes it applied to the backlog.
    changes: i64 = 0,
    /// When it took the write lock and when its pause began (0: none),
    /// on the monotonic clock.
    held_at_ns: u64 = 0,
    pause_at_ns: u64 = 0,
    /// Waiting for the write lock (`begin immediate`), and the part of it
    /// spent in CWAL's automatic checkpoint (`Stats.batch_ckpt_ns`).
    wait_ns: u64 = 0,
    ckpt_ns: u64 = 0,
    /// Holding the lock: reading the tracking log and applying it to the
    /// backlog (reconcile); choosing the bound and writing the entries
    /// (construct); the identity check, catalog row and build state
    /// (state); the commit, its fsync included (commit).
    reconcile_ns: u64 = 0,
    construct_ns: u64 = 0,
    state_ns: u64 = 0,
    commit_ns: u64 = 0,
    /// From holding the lock to the end of the commit: the four above.
    hold_ns: u64 = 0,
    /// Its ack (a write transaction of its own), the ack's parts (as in
    /// `Stats`) and the pause before it.
    ack_ns: u64 = 0,
    ack_wait_ns: u64 = 0,
    ack_work_ns: u64 = 0,
    ack_ckpt_ns: u64 = 0,
    pause_ns: u64 = 0,
    /// Backlog entries merged in; `merged` false: the run-only append.
    popped: i64 = 0,
    merged: bool = false,
    /// Construction by part: choosing the bound, the append (merged with
    /// the backlog on the merge path), the backlog pop.
    bound_ns: u64 = 0,
    append_ns: u64 = 0,
    pop_ns: u64 = 0,
    /// Page-cache misses and hits during construction (the connection's
    /// main and temp schemas).
    cache_miss: i64 = 0,
    cache_hit: i64 = 0,
};

fn dbStatus(db: *sqlite.Database, op: c_int, reset: bool) i64 {
    var current: c_int = 0;
    var high: c_int = 0;
    _ = c.sqlite3_db_status(db.handle, op, &current, &high, @intFromBool(reset));
    return current;
}

/// One entry column: its SQL over the table (a quoted column, a
/// parenthesized expression, or the rowid), collation and direction.
const Column = struct {
    expr: []u8,
    coll: []u8,
    desc: bool,
    /// The index record's affinity for the column (`sqlite3IndexAffinityStr`):
    /// none, TEXT or NUMERIC. An integral REAL is stored as an integer.
    affinity: Affinity = .none,
};

const Affinity = enum {
    none,
    text,
    numeric,

    fn decl(a: Affinity) []const u8 {
        return switch (a) {
            .none => "",
            .text => " TEXT",
            .numeric => " NUMERIC",
        };
    }
};

pub const Build = struct {
    /// A unique build, after its last batch, scans the complete index for
    /// duplicate keys (`scan`, a read transaction), probes the rows changed
    /// since the scan (`late`, rounds in read transactions, then the final
    /// write transaction that declares UNIQUE).
    /// `cleanup`: a resumed build in `finishing` (`resumeBuild`), whose
    /// consumer, owned tracking and state row are left to remove.
    /// `cancel`: the index's entries go, a batch at a time from the top,
    /// then the index (`cancel`, `cancelBuild`); then `cleanup`'s work.
    pub const Phase = enum { batches, scan, late, cleanup, cancel };

    /// What a cancellation's index holds: no entry (its coverage is `0`),
    /// the entries below `bound`, or every entry (its statement is the
    /// target, or the target without UNIQUE).
    pub const Extent = enum { empty, partial, complete };

    /// Probe rounds before the final transaction probes what is left.
    pub const max_late_rounds = 16;

    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    tracker: *Tracker,
    options: Options,
    id: tracking.Id,
    /// The build started the table's tracking and stops it at the end.
    owns_tracking: bool,
    consumer: []const u8 = "",
    /// The index and table names as stored.
    name: []const u8 = "",
    table: []const u8 = "",
    /// `CREATE INDEX <name> ON <table>(<list>)`, as SQLite stores it.
    head_sql: []const u8 = "",
    /// The finished index's stored statement.
    target_sql: []const u8 = "",
    /// What the last batch stores: the target without UNIQUE.
    full_sql: []const u8 = "",
    /// CREATE UNIQUE INDEX: declared only after the checks (`phase`).
    unique: bool = false,
    /// The index's key columns: the first `keys` of `columns`.
    keys: usize = 0,
    phase: Phase = .batches,
    /// The scan's log revision, then the end of the last probe round.
    late_from: i64 = 0,
    /// The previous probe round's window (rows); 0 before the first.
    late_window: i64 = 0,
    /// The duplicate key that refuses a unique build.
    violation: ?Violation = null,
    /// The refused build's index and state are gone (`refuse`); until then
    /// each step tries again.
    refused: bool = false,
    /// Snapshots taken against `Options.max_snapshots`.
    snapshots_taken: u32 = 0,
    /// The snapshots were spent: every step fails with `Expired`.
    exhausted: bool = false,
    /// The index's statement as the build last stored it.
    stored_sql: []const u8 = "",
    /// The target's WHERE text.
    where: ?[]const u8 = null,
    /// The entry: the index's columns, then the row key it stores.
    columns: []Column = &.{},
    /// The table key, shaped like its log: the rowid, or the PRIMARY KEY.
    key: []Column = &.{},
    /// `e0, e1, ...` and `p0, p1, ...`: temp-table column lists.
    entry_list: [:0]const u8 = "e0",
    key_list: [:0]const u8 = "p0",
    lists_owned: bool = false,
    /// Suffix of this build's temp and imposter tables.
    tag: usize,
    /// SQL literals of the lowest uncovered entry; null before the first
    /// batch.
    bound: ?[][]u8 = null,
    /// Log revision read into the changed-row table.
    consumed: i64 = 0,
    /// Next run position (rowid) and the run's last.
    run_pos: i64 = 1,
    run_last: i64 = 0,
    batch: u32,
    /// The last batch's write-lock hold.
    hold_ns: u64 = 0,
    /// The time of the merge batch's checks that only a test build makes. It
    /// is in no cost, so `adapt` sizes the batches as in production.
    check_ns: if (builtin.is_test) u64 else u0 = 0,
    /// The last batch read writers' changes from the log.
    saw_writes: bool = false,
    /// The next batch starts no earlier (monotonic ns): the pause owed to
    /// writers. 0: none.
    resume_ns: u64 = 0,
    /// Test-only (`pause-in-transaction`): the pause to take inside the
    /// next batch's transaction.
    pause_inside_ns: u64 = 0,
    /// Cancellation: the first transaction (phase `finishing`, the
    /// consumer released) is still to commit.
    cancel_first: bool = false,
    /// Cancellation: what the index holds.
    extent: Extent = .empty,
    /// The cancellation refuses a unique build: its last step fails with
    /// `Constraint`.
    refusing: bool = false,
    done: bool = false,
    stats: Stats = .{},
    last: BatchCosts = .{},

    /// Start building the index of `sql`, a CREATE INDEX statement on a
    /// main table. Null for IF NOT EXISTS when the index exists. Runs its
    /// own transactions; the caller has none open.
    pub fn start(allocator: std.mem.Allocator, db: *sqlite.Database, tracker: *Tracker, sql: []const u8, options: Options) Error!?*Build {
        var early: ?Violation = null;
        defer if (early) |*v| v.deinit(allocator);
        return startReporting(allocator, db, tracker, sql, options, &early);
    }

    /// `start`, and when a unique build is refused at its first snapshot
    /// (`Constraint`, nothing left behind), the duplicate key in
    /// `early`, owned by the caller (`allocator`; `freeLiterals`) (#419).
    pub fn startReporting(allocator: std.mem.Allocator, db: *sqlite.Database, tracker: *Tracker, sql: []const u8, options: Options, early: *?Violation) Error!?*Build {
        early.* = null;
        try checkCall(db, options);
        var poll: ShortPoll = undefined;
        try poll.install(db, options.mutation);
        defer poll.restore();
        var parsed = try parseCreateIndex(allocator, sql);
        defer parsed.deinit(allocator);
        const p = &parsed;

        const self = try create(allocator, db, tracker, options);
        errdefer allocator.destroy(self);
        errdefer self.freeFields();
        const table_sql = blk: {
            const row = try mainTable(allocator, db, p, options.mutation) orelse return error.InvalidArgument;
            self.table = row.name;
            break :blk row.sql;
        };
        defer allocator.free(table_sql);
        if (options.mutation != .no_reserved_table_check and
            (std.ascii.startsWithIgnoreCase(self.table, "_zova_") or std.ascii.startsWithIgnoreCase(self.table, "sqlite_"))) return error.InvalidArgument;
        if (options.mutation != .no_exists_check) {
            if (try nameType(db, p.name)) |kind| {
                if (!(p.if_not_exists and kind == .index)) return error.AlreadyExists;
                self.freeFields();
                allocator.destroy(self);
                return null;
            }
        }
        try self.setStatement(p);

        // Validate the statement and read the entry layout before anything
        // is created; the start transaction checks the table is unchanged.
        try self.readLayout(p, table_sql);

        // Tracking: the table's own, or the build's for its duration. A
        // stale row of a failed build of this name (its index is gone)
        // passes on its ownership of the table's current tracking.
        self.id = tracker.idOf(self.table) catch |err| switch (err) {
            error.NotTracked => blk: {
                const id = try tracker.track(self.table, options.budgets);
                self.owns_tracking = true;
                break :blk id;
            },
            else => return err,
        };
        if (!self.owns_tracking and options.mutation != .no_stale_adoption) self.owns_tracking = try staleOwner(db, self.name, self.id);
        errdefer if (self.owns_tracking) tracker.untrack(self.id) catch {};
        errdefer tracker.unregister(self.id, self.consumer) catch {};

        const t0 = monotonicNs();
        try self.createIndex(p, table_sql);
        self.stats.start_ns = monotonicNs() - t0;
        crashPoint("started");
        errdefer self.dropIndex() catch {};
        try self.renderLists();

        self.snapshots_taken = 1;
        try self.snapshot();
        // Duplicate keys already there fail the start, as they fail an
        // offline CREATE UNIQUE INDEX; the errdefers above drop the empty
        // index, the consumer and owned tracking.
        if (self.unique and options.mutation != .unique_early_skipped) {
            if (try self.firstDuplicate(.early)) |key| {
                self.dropTemp() catch {};
                if (options.mutation == .early_violation_dropped) {
                    freeLiterals(allocator, key);
                } else {
                    early.* = .{ .at = .early, .key = key };
                }
                return error.Constraint;
            }
        }
        return self;
    }

    fn checkCall(db: *sqlite.Database, options: Options) Error!void {
        if (options.mutation != .no_autocommit_check and c.sqlite3_get_autocommit(db.handle) == 0) return bound_stores.transactionActive(db);
        if (options.mutation != .no_option_check) {
            if (options.min_batch == 0 or options.min_batch > options.max_batch or options.batch_budget_us == 0) return error.InvalidArgument;
            if (options.max_duty_percent == 0 or options.max_duty_percent > 100) return error.InvalidArgument;
            if (options.max_snapshots == 0) return error.InvalidArgument;
        }
    }

    fn create(allocator: std.mem.Allocator, db: *sqlite.Database, tracker: *Tracker, options: Options) Error!*Build {
        const self = try allocator.create(Build);
        self.* = .{
            .allocator = allocator,
            .db = db,
            .tracker = tracker,
            .options = options,
            .id = 0,
            .owns_tracking = false,
            .tag = @intFromPtr(self),
            .batch = std.math.clamp(options.initial_batch, options.min_batch, options.max_batch),
        };
        return self;
    }

    /// The names and statements of `p`, the build's CREATE INDEX.
    fn setStatement(self: *Build, p: *const Parsed) Error!void {
        const a = self.allocator;
        self.name = try a.dupe(u8, p.name);
        self.head_sql = try std.mem.concat(a, u8, &.{ "CREATE INDEX ", p.head });
        self.full_sql = try std.mem.concat(a, u8, &.{ "CREATE INDEX ", p.full });
        self.target_sql = try std.mem.concat(a, u8, &.{ if (p.unique) "CREATE UNIQUE INDEX " else "CREATE INDEX ", p.full });
        self.unique = p.unique;
        self.keys = p.items.len;
        if (p.where) |w| self.where = try a.dupe(u8, w);
        self.consumer = try std.mem.concat(a, u8, &.{ consumer_prefix, p.name });
    }

    fn renderLists(self: *Build) Error!void {
        const entry_list = try self.render(writeTempList, .{ 'e', self.columns.len });
        errdefer self.allocator.free(entry_list);
        const key_list = try self.render(writeTempList, .{ 'p', self.key.len });
        self.entry_list = entry_list;
        self.key_list = key_list;
        self.lists_owned = true;
    }

    /// Resume the build of index `name` that an earlier execution left (a
    /// failed step, a caller that stopped, a process that exited), from
    /// its durable state alone (I3, #417): its `_zova_index_builds` row and
    /// the index's stored statement, whose coverage holds the bound. Runs
    /// its own transactions; the caller has none open. Nothing resumes a
    /// build by itself; while a build's row is there, `start` of its name
    /// is refused with `AlreadyExists`.
    ///
    ///   bound    : phase `building` and a coverage the build writes: the
    ///              consumer registers at the head again and the build
    ///              snapshots from the bound (from the first entry for the
    ///              coverage `0`), as after a consumer expiry. SQLite kept
    ///              every entry below the bound meanwhile.
    ///   checks   : a unique build in `building` with the target without
    ///              UNIQUE: complete, uniqueness undecided. It registers
    ///              at the head and scans and probes again.
    ///   cleanup  : `finishing` with the target statement: only the
    ///              consumer, owned tracking and the row are left.
    ///
    /// Anything else, a row whose index is gone or whose statement is not
    /// one this build writes, is refused with `IndexChanged` before any
    /// write; no row of that name, with `InvalidArgument`. A bound is read
    /// from the statement and accepted only if rendering it again gives
    /// the statement byte for byte.
    ///
    /// Tracking: the row's while the table's tracking has its id; tracking
    /// gone is tracked again and owned, as `start` does; tracking that
    /// replaced it is used, not owned. The row records the change.
    /// `max_snapshots` counts from this call: every execution has the whole
    /// budget, and a process restart starts one.
    ///
    /// A second execution of the same build (another resume while one
    /// runs) registers the consumer again: the first one's next batch or
    /// final transaction finds its consumer past what it consumed and
    /// stops with `IndexChanged`; the identity check stops whichever
    /// commits second.
    pub fn resumeBuild(allocator: std.mem.Allocator, db: *sqlite.Database, tracker: *Tracker, name: []const u8, options: Options) Error!*Build {
        try checkCall(db, options);
        var poll: ShortPoll = undefined;
        try poll.install(db, options.mutation);
        defer poll.restore();
        var row = (try BuildRow.read(allocator, db, name)) orelse return error.InvalidArgument;
        defer row.deinit(allocator);
        var parsed = try parseCreateIndex(allocator, row.target_sql);
        defer parsed.deinit(allocator);
        const p = &parsed;

        const self = try create(allocator, db, tracker, options);
        errdefer allocator.destroy(self);
        errdefer self.freeFields();
        try self.setStatement(p);
        const table_sql = try self.loadTable(p, &row);
        defer allocator.free(table_sql);
        try self.readLayout(p, table_sql);

        const Resumed = enum { bound, checks, cleanup };
        var kind: Resumed = .bound;
        if (try indexStatement(allocator, db, self.name, self.table)) |stored| {
            self.stored_sql = stored;
            if (row.finishing) {
                // A cancellation is `finishing` with a coverage: refused.
                if (!std.mem.eql(u8, stored, self.target_sql) and options.mutation != .resume_finishing_any_sql) return error.IndexChanged;
                kind = .cleanup;
            } else if (self.unique and std.mem.eql(u8, stored, self.full_sql)) {
                kind = .checks;
            } else {
                self.bound = try self.readBound(stored, options.mutation != .resume_skips_byte_check);
            }
        } else {
            // The index is gone: a stale row, for the cancellation.
            if (options.mutation != .resume_stale_row_accepted) return error.IndexChanged;
            kind = .cleanup;
        }

        if (kind == .cleanup) {
            self.id = row.tracking_id;
            const current: ?tracking.Id = tracker.idOf(self.table) catch |err| switch (err) {
                error.NotTracked => null,
                else => return err,
            };
            self.owns_tracking = row.owns_tracking and current == row.tracking_id;
            self.phase = .cleanup;
            if (options.mutation == .resume_finishing_skips_cleanup) self.done = true;
            return self;
        }

        try self.renderLists();
        var tracked = false;
        self.id = tracker.idOf(self.table) catch |err| switch (err) {
            error.NotTracked => blk: {
                const id = try tracker.track(self.table, options.budgets);
                tracked = true;
                break :blk id;
            },
            else => return err,
        };
        errdefer if (tracked) tracker.untrack(self.id) catch {};
        self.owns_tracking = tracked or (self.id == row.tracking_id and row.owns_tracking);
        if (self.id != row.tracking_id or self.owns_tracking != row.owns_tracking) try self.writeTracking(row.tracking_id);

        self.snapshots_taken = 1;
        switch (kind) {
            .bound => {
                if (options.mutation == .resume_bound_from_start) self.freeBound();
                try self.snapshot();
            },
            .checks => {
                self.consumed = try tracker.register(self.id, self.consumer, .{}, tracking_time.nowMs());
                self.phase = .scan;
                if (options.mutation == .resume_complete_skips_checks) {
                    self.phase = .late;
                    self.late_from = self.consumed;
                }
            },
            .cleanup => unreachable,
        }
        return self;
    }

    /// The table of the target statement, as stored, and its statement
    /// (owned). `IndexChanged` if it is gone or is not the row's table.
    fn loadTable(self: *Build, p: *const Parsed, row: *const BuildRow) Error![]u8 {
        const t = try mainTable(self.allocator, self.db, p, self.options.mutation) orelse return error.IndexChanged;
        self.table = t.name;
        if (!std.ascii.eqlIgnoreCase(row.table_name, t.name) and self.options.mutation != .row_identity_unchecked) {
            self.allocator.free(t.sql);
            return error.IndexChanged;
        }
        return t.sql;
    }

    /// The bound in `stored`, the index's statement with a coverage: null
    /// for the coverage `0`. Each column's literal follows the first of its
    /// comparisons (`<column> COLLATE <c> <op> `), a column without one is
    /// NULL; the bound must render the statement again byte for byte
    /// (`check`; false only under a mutation).
    fn readBound(self: *Build, stored: []const u8, check: bool) Error!?[][]u8 {
        const a = self.allocator;
        const zero = try self.render(writeCoverageSql, .{@as(?[]const []const u8, null)});
        defer a.free(zero);
        if (std.mem.eql(u8, stored, zero)) {
            if (self.options.mutation == .resume_empty_refused) return error.IndexChanged;
            return null;
        }
        // The statement up to the coverage's `0`: the head, WHERE and W.
        const prefix = zero[0 .. zero.len - 1];
        if (!std.mem.startsWith(u8, stored, prefix)) return error.IndexChanged;
        const less = stored[prefix.len..];
        const m = self.columns.len;
        const bound = try a.alloc([]u8, m);
        var filled: usize = 0;
        errdefer {
            for (bound[0..filled]) |b| a.free(b);
            a.free(bound);
        }
        var from: usize = 0;
        while (filled < m) : (filled += 1) {
            const i = filled;
            const needle = try self.render(writeComparand, .{i});
            defer a.free(needle);
            var at = std.mem.indexOfPos(u8, less, from, needle);
            while (at) |pos| {
                const op = less[pos + needle.len ..];
                if (op.len > 2 and (op[0] == '<' or op[0] == '>' or op[0] == '=') and op[1] == ' ') break;
                at = std.mem.indexOfPos(u8, less, pos + 1, needle);
            }
            if (at) |pos| {
                const lit = pos + needle.len + 2;
                const end = try literalEnd(a, less, lit);
                bound[i] = try a.dupe(u8, less[lit..end]);
                from = end;
            } else bound[i] = try a.dupe(u8, "NULL");
        }
        if (check) {
            const again = try self.render(writeCoverageSql, .{@as(?[]const []const u8, bound)});
            defer a.free(again);
            if (!std.mem.eql(u8, again, stored)) return error.IndexChanged;
        }
        return bound;
    }

    /// Record the table's current tracking in the build's row.
    fn writeTracking(self: *Build, old: tracking.Id) Error!void {
        const db = self.db;
        try db.beginDeclared(Footprint.main);
        errdefer db.rollback() catch {};
        {
            var stmt = try db.prepare("update main._zova_index_builds set tracking_id = ?2, owns_tracking = ?3 where name = ?1 and tracking_id = ?4");
            defer stmt.deinit();
            try stmt.bindText(1, self.name);
            try stmt.bindInt64(2, self.id);
            try stmt.bindInt64(3, @intFromBool(self.owns_tracking));
            try stmt.bindInt64(4, old);
            try stmt.expectDone();
        }
        if (db.changes() != 1) return error.IndexChanged;
        try db.commit();
    }

    /// Cancel the build of index `name` that an earlier execution left, or
    /// continue its cancellation after a failure or a kill (I3, #417).
    /// `step` deletes the index's entries a batch at a time from the top,
    /// each batch lowering the coverage to the entries left in the same
    /// write transaction, so every committed state is a valid partial
    /// index; then it drops the empty index, and the consumer, owned
    /// tracking and the row go. Runs its own transactions; the caller has
    /// none open.
    ///
    /// The row and the index's statement say where it is:
    ///   building, a coverage, or the target without UNIQUE; finishing
    ///   with the target: not cancelled yet. The first transaction sets
    ///   `finishing`, releases the consumer (passing owned tracking to
    ///   another build of the table first) and deletes the first batch.
    ///   finishing with a coverage: a cancellation, recognized only if its
    ///   bound renders the statement again byte for byte (`0` when the
    ///   entries are all gone) and the consumer is released.
    ///   no index of its name: the drop committed; cleanup only.
    /// Anything else, a row whose table is not its target's, an index on
    /// another table, is refused with `IndexChanged` before any write; no
    /// row of that name, or a table outside main, with `InvalidArgument`.
    pub fn cancelBuild(allocator: std.mem.Allocator, db: *sqlite.Database, tracker: *Tracker, name: []const u8, options: Options) Error!*Build {
        try checkCall(db, options);
        var poll: ShortPoll = undefined;
        try poll.install(db, options.mutation);
        defer poll.restore();
        var row = (try BuildRow.read(allocator, db, name)) orelse return error.InvalidArgument;
        defer row.deinit(allocator);
        var parsed = try parseCreateIndex(allocator, row.target_sql);
        defer parsed.deinit(allocator);
        const p = &parsed;

        const self = try create(allocator, db, tracker, options);
        errdefer allocator.destroy(self);
        errdefer self.freeFields();
        try self.setStatement(p);
        self.id = row.tracking_id;
        // Owned tracking is the row's id while it exists, whatever the
        // table is called now.
        self.owns_tracking = row.owns_tracking and try self.trackingExists();
        // Main only (#476), before the stale check: a row naming a table
        // outside main is refused, never cleaned up.
        if (try mainTable(allocator, db, p, options.mutation)) |t| {
            allocator.free(t.name);
            allocator.free(t.sql);
        }

        const stale = if (options.mutation == .cancel_stale_by_table) blk: {
            const st = try indexStatement(allocator, db, self.name, row.table_name);
            defer if (st) |t| allocator.free(t);
            break :blk st == null;
        } else try nameType(db, self.name) == null;
        if (stale) {
            self.table = try allocator.dupe(u8, row.table_name);
            self.phase = .cleanup;
            return self;
        }

        const table_sql = try self.loadTable(p, &row);
        defer allocator.free(table_sql);
        try self.readLayout(p, table_sql);
        self.stored_sql = (try indexStatement(allocator, db, self.name, self.table)) orelse return error.IndexChanged;
        try self.renderLists();
        const stored = self.stored_sql;
        const zero = try self.render(writeCoverageSql, .{@as(?[]const []const u8, null)});
        defer allocator.free(zero);
        self.cancel_first = true;
        if (!row.finishing) {
            if (std.mem.eql(u8, stored, zero)) {
                self.extent = .empty;
            } else if (self.unique and std.mem.eql(u8, stored, self.full_sql)) {
                self.extent = .complete;
            } else {
                self.bound = try self.readBound(stored, options.mutation != .resume_skips_byte_check);
                self.extent = .partial;
            }
        } else if (std.mem.eql(u8, stored, self.target_sql)) {
            self.extent = .complete;
        } else if (std.mem.eql(u8, stored, self.full_sql)) {
            // A unique build stores this only in `building`.
            if (options.mutation != .cancel_finishing_full_accepted) return error.IndexChanged;
            self.extent = .complete;
        } else {
            // A cancellation, past its first transaction.
            self.cancel_first = false;
            if (std.mem.eql(u8, stored, zero)) {
                self.extent = .empty;
            } else {
                self.bound = try self.readBound(stored, options.mutation != .cancel_skips_byte_check);
                self.extent = .partial;
            }
            if (options.mutation != .cancel_consumer_unchecked and try self.consumerRegistered()) return error.IndexChanged;
        }
        self.phase = .cancel;
        return self;
    }

    /// Cancel this build: its next steps delete the index as `cancelBuild`
    /// does. Nothing is written until the next step. A build already done
    /// or cleaning up has nothing to cancel.
    pub fn cancel(self: *Build) Error!void {
        if (self.done or self.phase == .cancel or self.phase == .cleanup) return;
        const zero = try self.render(writeCoverageSql, .{@as(?[]const []const u8, null)});
        defer self.allocator.free(zero);
        self.extent = if (std.mem.eql(u8, self.stored_sql, zero))
            .empty
        else if (std.mem.eql(u8, self.stored_sql, self.full_sql) or std.mem.eql(u8, self.stored_sql, self.target_sql))
            .complete
        else
            .partial;
        self.phase = .cancel;
        self.cancel_first = true;
        // A cancellation adapts from its own batches, as one by
        // `cancelBuild` does: a delete through the imposter costs more per
        // entry than the build's append (#417, G4 on CWAL).
        if (self.options.mutation != .cancel_inherits_batch)
            self.batch = std.math.clamp(self.options.initial_batch, self.options.min_batch, self.options.max_batch);
    }

    /// Whether the build's tracking id still exists.
    fn trackingExists(self: *Build) Error!bool {
        var st = self.tracker.status(self.allocator, self.id) catch |err| switch (err) {
            error.NotTracked => return false,
            else => return err,
        };
        st.deinit(self.allocator);
        return true;
    }

    /// Whether the build's consumer is registered on its tracking.
    fn consumerRegistered(self: *Build) Error!bool {
        var st = self.tracker.status(self.allocator, self.id) catch |err| switch (err) {
            error.NotTracked => return false,
            else => return err,
        };
        defer st.deinit(self.allocator);
        for (st.consumers) |con| if (std.mem.eql(u8, con.name, self.consumer)) return true;
        return false;
    }

    pub fn deinit(self: *Build) void {
        self.dropTemp() catch {};
        self.freeFields();
        self.allocator.destroy(self);
    }

    fn freeFields(self: *Build) void {
        const a = self.allocator;
        a.free(self.consumer);
        a.free(self.name);
        a.free(self.table);
        a.free(self.head_sql);
        a.free(self.target_sql);
        a.free(self.full_sql);
        a.free(self.stored_sql);
        if (self.violation) |v| freeLiterals(a, v.key);
        if (self.where) |w| a.free(w);
        freeColumns(a, self.columns);
        freeColumns(a, self.key);
        if (self.lists_owned) {
            a.free(self.entry_list);
            a.free(self.key_list);
        }
        self.freeBound();
    }

    fn freeBound(self: *Build) void {
        if (self.bound) |b| freeLiterals(self.allocator, b);
        self.bound = null;
    }

    /// Run batches until the index is complete.
    pub fn run(self: *Build) Error!void {
        while (!try self.step()) {}
    }

    /// One batch. True when the index is complete; the build's consumer
    /// (and tracking, if the build started it) is gone then. It first waits
    /// out the pause the last batch owes writers, holding no lock and
    /// outside any transaction, so a failure or a caller stopping between
    /// steps finds the build as between any two batches.
    pub fn step(self: *Build) Error!bool {
        if (self.refused) return error.Constraint;
        if (self.done) return true;
        if (self.exhausted and self.phase != .cancel) return error.Expired;
        if (self.options.mutation != .no_autocommit_check and bound_stores.inCallerTransaction(self.db)) return bound_stores.transactionActive(self.db);
        const now = monotonicNs();
        var paused: u64 = 0;
        var pause_at: u64 = 0;
        if (self.resume_ns > now) {
            const owed = self.resume_ns - now;
            paused = owed;
            if (self.options.mutation != .pause_in_transaction) pause_at = now;
            self.stats.pauses += 1;
            self.stats.pause_ns += owed;
            if (self.options.mutation == .pause_in_transaction) self.pause_inside_ns = owed else sleepNs(owed);
        }
        self.resume_ns = 0;
        var poll: ShortPoll = undefined;
        try poll.install(self.db, self.options.mutation);
        defer poll.restore();
        if (self.phase == .cleanup) return self.finish();
        if (self.phase == .cancel) return self.cancelStep();
        if (self.violation != null) return self.refuse();
        if (self.unique) {
            // The checks without the write lock. A consumer expiry during
            // them scans again: the log no longer holds every change since
            // the scan.
            const checked = self.checkUnlocked() catch |err| switch (err) {
                error.Expired => {
                    try self.checksExpired();
                    return false;
                },
                else => return err,
            };
            switch (checked) {
                .round => return false,
                .duplicate => |found| {
                    self.violation = .{ .at = found.at, .key = found.key };
                    return self.refuse();
                },
                .locked => {},
            }
        }
        const t0 = monotonicNs();
        const last = (if (self.phase == .late) self.declareOnce() else self.batchOnce()) catch |err| switch (err) {
            // The consumer expired (budgets, lag): the log no longer holds
            // every change since the snapshot, so snapshot again from the
            // bound.
            error.Expired => {
                if (self.phase != .batches) {
                    try self.checksExpired();
                    return false;
                }
                if (self.options.mutation == .expired_skips_snapshot) {
                    self.consumed = try self.tracker.register(self.id, self.consumer, .{}, tracking_time.nowMs());
                    return false;
                }
                try self.takeSnapshot();
                try self.snapshot();
                return false;
            },
            // A reset history fails the build (an untracked table fails it
            // with NotTracked); the partial index stays valid.
            error.IncarnationChanged => {
                if (self.options.mutation != .reset_resnapshots) return err;
                try self.snapshot();
                return false;
            },
            else => return err,
        };
        const elapsed = self.hold_ns;
        self.last.pause_ns = paused;
        if (pause_at != 0) self.last.pause_at_ns = pause_at;
        self.stats.max_wait_ns = @max(self.stats.max_wait_ns, monotonicNs() - t0 - elapsed);
        self.stats.batches += 1;
        self.stats.total_batch_ns += elapsed;
        self.stats.max_batch_ns = @max(self.stats.max_batch_ns, elapsed);
        self.adapt(elapsed);
        // The final transaction found a duplicate and rolled back.
        if (self.violation != null) return self.refuse();
        // The batch's changes are in the index: release them for reclaim.
        // After a unique build's last batch the checks follow.
        const checks_next = last and self.unique and self.phase == .batches;
        if (!last or checks_next) {
            const ack_t0 = monotonicNs();
            var times: tracking.Tracker.AckTimes = .{};
            const ack_ckpt0 = cwal_set.autoCheckpointNs(self.db);
            self.tracker.ackTimed(self.id, self.consumer, self.consumed, tracking_time.nowMs(), &times) catch |err| switch (err) {
                error.Expired, error.IncarnationChanged => {},
                else => return err,
            };
            const end = monotonicNs();
            const ack = end - ack_t0;
            self.stats.ack_ns += ack;
            self.stats.ack_work_ns += times.work_ns;
            const ack_ckpt = @min(cwal_set.autoCheckpointNs(self.db) - ack_ckpt0, times.wait_ns);
            self.stats.ack_ckpt_ns += ack_ckpt;
            self.stats.ack_wait_ns += times.wait_ns - ack_ckpt;
            self.last.ack_ns = ack;
            self.last.ack_wait_ns = times.wait_ns - ack_ckpt;
            self.last.ack_work_ns = times.work_ns;
            self.last.ack_ckpt_ns = ack_ckpt;
            if (checks_next) {
                // The scan holds no lock: no pause before it.
                self.phase = .scan;
                return false;
            }
            // Writers are active: leave them the lock for a while.
            if (self.saw_writes or self.options.mutation == .pause_always) {
                const d: u64 = self.options.max_duty_percent;
                self.resume_ns = end + (elapsed + ack) * (100 - d) / d;
            }
            return false;
        }
        return self.finish();
    }

    /// The end of a build: its temp tables, consumer, owned tracking and
    /// state row go. A failed cleanup is not tried again by `step`; a
    /// resume of the row does it (`Phase.cleanup`).
    fn finish(self: *Build) Error!bool {
        crashPoint("finishing");
        self.done = true;
        try self.dropTemp();
        self.tracker.unregister(self.id, self.consumer) catch |err| switch (err) {
            error.NoConsumer, error.NotTracked => {},
            else => return err,
        };
        crashPoint("unregistered");
        // The last batch passed ownership to another build of the table if
        // there is one. Tracking someone else registered a consumer on stays.
        if (self.owns_tracking and (self.options.mutation == .untrack_always or !try self.othersConsume())) {
            self.tracker.untrack(self.id) catch |err| switch (err) {
                error.NotTracked => {},
                else => return err,
            };
        }
        crashPoint("untracked");
        {
            const sql = try self.render(writeFinish, .{});
            defer self.allocator.free(sql);
            try self.db.exec(sql);
        }
        return true;
    }

    /// Whether a consumer other than this build's is registered on the
    /// table's tracking.
    fn othersConsume(self: *Build) Error!bool {
        var st = try self.tracker.status(self.allocator, self.id);
        defer st.deinit(self.allocator);
        for (st.consumers) |con| if (!std.mem.eql(u8, con.name, self.consumer)) return true;
        return false;
    }

    fn writeFinish(self: *Build, w: *std.Io.Writer) !void {
        try w.writeAll("delete from main._zova_index_builds where name = ");
        try writeLiteral(w, self.name);
    }

    /// EXPLAIN QUERY PLAN of the backlog pop and of the read of one pending
    /// entry (tests: both must read the backlog index in order, with no
    /// sort).
    pub fn backlogPlan(self: *Build, allocator: std.mem.Allocator) Error![]u8 {
        const pop = try self.render(writePending, .{ self.entry_list, "10" });
        defer self.allocator.free(pop);
        const at = try self.render(writePendingAt, .{});
        defer self.allocator.free(at);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try self.appendPlan(allocator, &out, pop);
        try self.appendPlan(allocator, &out, at);
        return out.toOwnedSlice(allocator);
    }

    fn appendPlan(self: *Build, allocator: std.mem.Allocator, out: *std.ArrayList(u8), query: []const u8) Error!void {
        const sql = try std.mem.concatWithSentinel(self.allocator, u8, &.{ "explain query plan ", query }, 0);
        defer self.allocator.free(sql);
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        while (try stmt.step() == .row) {
            try out.appendSlice(allocator, stmt.columnText(3));
            try out.append(allocator, '\n');
        }
    }

    fn adapt(self: *Build, elapsed_ns: u64) void {
        const budget_ns = @as(u64, self.options.batch_budget_us) * std.time.ns_per_us;
        // Aim at half the budget and grow by at most a quarter: a batch's
        // time varies with its entries' pages and the commit, so a batch
        // sized for the whole budget overshoots it.
        const n: u64 = self.batch;
        const grown = n + @max(n / 4, 1);
        var next = if (elapsed_ns == 0) grown else n * (budget_ns / 2) / elapsed_ns;
        next = std.math.clamp(next, n / 2, grown);
        self.batch = @intCast(std.math.clamp(next, self.options.min_batch, self.options.max_batch));
    }

    // ------------------------------------------------------------ start

    /// Create the index on the table with the coverage `0`, in one write
    /// transaction, and read its entry layout.
    fn createIndex(self: *Build, p: *const Parsed, table_sql: []const u8) Error!void {
        const db = self.db;
        try db.beginDeclared(Footprint.main);
        errdefer db.rollback() catch {};
        {
            const row = try tableRow(self.allocator, db, self.table) orelse return error.InvalidArgument;
            defer self.allocator.free(row.name);
            defer self.allocator.free(row.sql);
            if (self.options.mutation != .no_table_check and !std.mem.eql(u8, row.sql, table_sql)) return error.Busy;
        }

        // An empty index on a stub, so no table scan; then its catalog row
        // moves onto the table. The schema version bump makes every
        // connection, this one included, reparse it.
        try db.exec("create table main._zova_ib_stub(x)");
        {
            const sql = try std.mem.concatWithSentinel(self.allocator, u8, &.{ "create index main.", p.name_token, " on _zova_ib_stub(x)" }, 0);
            defer self.allocator.free(sql);
            try db.exec(sql);
        }
        const coverage = try self.render(writeCoverage, .{@as(?[]const []const u8, null)});
        defer self.allocator.free(coverage);
        const stored = try self.setIndexSql(coverage, self.table);
        errdefer self.allocator.free(stored);
        try db.exec("drop table main._zova_ib_stub");
        try ensureBuildsTable(db, self.options.mutation);
        {
            var stmt = try db.prepare(
                \\insert or replace into main._zova_index_builds(name, table_name, tracking_id, owns_tracking, phase, target_sql, consumed, batches)
                \\values (?1, ?2, ?3, ?4, 'building', ?5, 0, 0)
            );
            defer stmt.deinit();
            try stmt.bindText(1, self.name);
            try stmt.bindText(2, self.table);
            try stmt.bindInt64(3, self.id);
            try stmt.bindInt64(4, @intFromBool(self.owns_tracking));
            try stmt.bindText(5, self.target_sql);
            try stmt.expectDone();
        }
        try db.commit();
        self.stored_sql = stored;
    }

    /// The entry layout, from the same index created on a temp copy of the
    /// table (same connection: same functions and collations), which also
    /// validates the statement.
    fn readLayout(self: *Build, p: *const Parsed, table_sql: []const u8) Error!void {
        const db = self.db;
        const a = self.allocator;
        const prefix = "CREATE TABLE ";
        if (self.options.mutation != .virtual_table_allowed and !std.mem.startsWith(u8, table_sql, prefix)) return error.Unsupported;
        const owner = try db.startSavepoint("zova_ib_layout");
        defer db.undoSavepoint("zova_ib_layout", owner);
        {
            const sql = try std.mem.concatWithSentinel(a, u8, &.{ "CREATE TEMP TABLE ", table_sql[prefix.len..] }, 0);
            defer a.free(sql);
            db.exec(sql) catch return error.InvalidArgument;
        }
        if (self.options.mutation != .no_statement_validation) {
            var w: std.Io.Writer.Allocating = .init(a);
            defer w.deinit();
            writeLayoutIndexSql(&w.writer, p, self.table) catch return error.OutOfMemory;
            const sql = w.toOwnedSliceSentinel(0) catch return error.OutOfMemory;
            defer a.free(sql);
            db.exec(sql) catch return error.InvalidArgument;
        }

        var rowid_alias: ?[]const u8 = null;
        var without_rowid = false;
        {
            var stmt = try db.prepare("select wr from pragma_table_list where schema = 'temp' and name = ?1");
            defer stmt.deinit();
            try stmt.bindText(1, self.table);
            if (try stmt.step() != .row) return error.InvalidArgument;
            without_rowid = stmt.columnInt64(0) != 0;
        }
        if (!without_rowid) rowid_alias = try rowidAlias(db, self.table);
        if (self.options.mutation == .shadowed_rowid and !without_rowid and rowid_alias == null) rowid_alias = "rowid";

        var columns: std.ArrayList(Column) = .empty;
        errdefer {
            freeColumnList(a, &columns);
        }
        {
            var stmt = try db.prepare("select cid, name, \"desc\", coll, key from pragma_index_xinfo(?1, 'temp') order by seqno");
            defer stmt.deinit();
            try stmt.bindText(1, self.name);
            var keys: usize = 0;
            while (try stmt.step() == .row) {
                const cid = stmt.columnInt64(0);
                const is_key = stmt.columnInt64(4) != 0;
                var expr: []u8 = undefined;
                if (cid == -2) {
                    if (!is_key or keys >= p.items.len) return error.Unsupported;
                    expr = try std.mem.concat(a, u8, &.{ "(", p.items[keys], ")" });
                } else if (cid == -1) {
                    expr = try a.dupe(u8, rowid_alias orelse return error.Unsupported);
                } else {
                    expr = try quoteIdent(a, stmt.columnText(1));
                }
                errdefer a.free(expr);
                const coll = try a.dupe(u8, stmt.columnText(3));
                errdefer a.free(coll);
                try columns.append(a, .{ .expr = expr, .coll = coll, .desc = stmt.columnInt64(2) != 0 });
                if (is_key) keys += 1;
            }
            if (keys != p.items.len or columns.items.len == 0) return error.Unsupported;
        }
        {
            // A zero-row CREATE TABLE AS declares each column by its
            // expression's affinity, as the index computes it.
            var w: std.Io.Writer.Allocating = .init(a);
            defer w.deinit();
            w.writer.writeAll("create temp table _zova_ib_aff as select ") catch return error.OutOfMemory;
            for (columns.items, 0..) |col, i| w.writer.print("{s}{s} as e{d}", .{ if (i == 0) "" else ", ", col.expr, i }) catch return error.OutOfMemory;
            w.writer.writeAll(" from ") catch return error.OutOfMemory;
            writeIdent(&w.writer, self.table) catch return error.OutOfMemory;
            w.writer.writeAll(" limit 0") catch return error.OutOfMemory;
            const sql = w.toOwnedSliceSentinel(0) catch return error.OutOfMemory;
            defer a.free(sql);
            try db.exec(sql);
            var stmt = try db.prepare("select type from pragma_table_info('_zova_ib_aff', 'temp') order by cid");
            defer stmt.deinit();
            var i: usize = 0;
            while (try stmt.step() == .row) : (i += 1) {
                if (i >= columns.items.len) return error.Corrupt;
                const t = stmt.columnText(0);
                columns.items[i].affinity = if (t.len == 0) .none else if (std.ascii.eqlIgnoreCase(t, "TEXT")) .text else .numeric;
            }
            if (i != columns.items.len) return error.Corrupt;
        }

        var key: std.ArrayList(Column) = .empty;
        errdefer freeColumnList(a, &key);
        if (without_rowid) {
            var stmt = try db.prepare(
                \\select xi.name, xi.coll from pragma_index_list(?1, 'temp') il, pragma_index_xinfo(il.name, 'temp') xi
                \\where il.origin = 'pk' and xi.key = 1 order by xi.seqno
            );
            defer stmt.deinit();
            try stmt.bindText(1, self.table);
            while (try stmt.step() == .row) {
                const expr = try quoteIdent(a, stmt.columnText(0));
                errdefer a.free(expr);
                const coll = try a.dupe(u8, stmt.columnText(1));
                errdefer a.free(coll);
                try key.append(a, .{ .expr = expr, .coll = coll, .desc = false });
            }
            if (key.items.len == 0) return error.Unsupported;
        } else {
            const expr = try a.dupe(u8, rowid_alias.?);
            errdefer a.free(expr);
            try key.append(a, .{ .expr = expr, .coll = try a.dupe(u8, "BINARY"), .desc = false });
        }
        self.columns = try columns.toOwnedSlice(a);
        self.key = try key.toOwnedSlice(a);
    }

    // ---------------------------------------------------------- snapshot

    /// (Re)register at the head and snapshot every entry at or above the
    /// bound, in index order, in a read transaction.
    fn snapshot(self: *Build) Error!void {
        const db = self.db;
        self.consumed = try self.tracker.register(self.id, self.consumer, .{}, tracking_time.nowMs());
        try self.dropTemp();
        {
            const sql = try self.render(writeTempTables, .{});
            defer self.allocator.free(sql);
            try db.exec(sql);
        }
        const t0 = monotonicNs();
        const sql = try self.render(writeSnapshot, .{});
        defer self.allocator.free(sql);
        try db.begin();
        errdefer db.rollback() catch {};
        try db.exec(sql);
        self.run_last = db.changes();
        try db.commit();
        crashPoint("snapshot");
        self.run_pos = 1;
        self.stats.snapshots += 1;
        self.stats.snapshot_ns += monotonicNs() - t0;
        if (builtin.is_test and self.options.mutation == .none) try self.checkRun();
    }

    fn dropTemp(self: *Build) Error!void {
        const sql = try self.render(writeDropTemp, .{});
        defer self.allocator.free(sql);
        try self.db.exec(sql);
    }

    /// Drop the index and its row (a failed start), in a transaction on
    /// main only: under CWAL, a held prepare on another member does not
    /// stop it.
    fn dropIndex(self: *Build) Error!void {
        const sql = try self.render(writeDropIndex, .{});
        defer self.allocator.free(sql);
        try self.db.beginDeclared(Footprint.main);
        errdefer self.db.rollback() catch {};
        try self.db.exec(sql);
        try self.db.commit();
    }

    fn writeDropIndex(self: *Build, w: *std.Io.Writer) !void {
        try w.writeAll("drop index if exists main.");
        try writeIdent(w, self.name);
        try w.writeAll("; delete from main._zova_index_builds where name = ");
        try writeLiteral(w, self.name);
    }

    // ------------------------------------------------------------- batch

    /// One batch, in one write transaction. True for the last.
    fn batchOnce(self: *Build) Error!bool {
        const db = self.db;
        const a = self.allocator;
        self.last = .{ .target = self.batch };
        const ckpt0 = cwal_set.autoCheckpointNs(db);
        const asked = monotonicNs();
        try db.beginDeclared(Footprint.main);
        const held = monotonicNs();
        self.last.wait_ns = held - asked;
        self.last.ckpt_ns = cwal_set.autoCheckpointNs(db) - ckpt0;
        self.last.held_at_ns = held;
        if (self.pause_inside_ns != 0) {
            self.last.pause_at_ns = held;
            sleepNs(self.pause_inside_ns);
            self.pause_inside_ns = 0;
        }
        var imposter = false;
        errdefer {
            db.rollback() catch {};
            if (imposter) resetImposter(db);
        }

        // The index must be the one this build last wrote: its root page is
        // the build's to write only then.
        const root = try self.indexRoot();
        const t1 = monotonicNs();
        const window = try self.ownWindow();
        const from = @max(self.consumed, window.pos);
        if (self.options.mutation != .skip_consume and window.head > from) {
            const sql = try self.render(writeConsume, .{});
            defer a.free(sql);
            var stmt = try db.prepare(sql);
            defer stmt.deinit();
            try stmt.bindInt64(1, from);
            try stmt.bindInt64(2, window.head);
            try stmt.expectDone();
        }
        const t2 = monotonicNs();
        _ = dbStatus(db, c.SQLITE_DBSTATUS_CACHE_MISS, true);
        _ = dbStatus(db, c.SQLITE_DBSTATUS_CACHE_HIT, true);
        const consumed = @max(self.consumed, window.head);
        const saw_writes = window.head > from;

        const n: i64 = self.batch;
        var hi: ?[][]u8 = null;
        errdefer if (hi) |h| freeLiterals(a, h);
        var run_count: i64 = 0;
        var pop_count: i64 = 0;
        // The run's (n+1)th entry from its position is the next bound when
        // no pending entry lies below it: no merge with the backlog needed.
        const candidate = try self.runEntryAt(self.run_pos + n);
        if (candidate) |cand| {
            if (self.options.mutation == .bound_ignores_backlog or try self.countBelow(.backlog, 0, cand) == 0) {
                hi = cand;
                run_count = n;
            } else freeLiterals(a, cand);
        }
        if (hi == null) {
            const selection = try self.stepBack(n);
            hi = selection.hi;
            run_count = selection.run_count;
            pop_count = selection.pop_count;
        }
        if (builtin.is_test) {
            const check_t0 = monotonicNs();
            if (self.options.mutation == .none) {
                try self.checkSelection(n, .{ .hi = hi, .run_count = run_count, .pop_count = pop_count });
                if (hi == null) try self.checkRun();
            }
            self.check_ns = monotonicNs() - check_t0;
        }

        const tb = monotonicNs();
        try setImposter(db, self, root, &imposter);
        var appended: i64 = 0;
        {
            // Without backlog entries the run slice is already in entry
            // order: no merge and no sort, so the imposter appends.
            const run_only = pop_count == 0;
            const sql = try self.render(writeAppend, .{run_only});
            defer a.free(sql);
            var stmt = try db.prepare(sql);
            defer stmt.deinit();
            try stmt.bindInt64(1, self.run_pos);
            try stmt.bindInt64(2, self.run_pos + run_count);
            if (!run_only) try stmt.bindInt64(3, pop_count);
            try stmt.expectDone();
            appended = db.changes();
        }
        const ta = monotonicNs();
        var popped: i64 = 0;
        if (pop_count != 0) {
            const sql = try self.render(writePop, .{});
            defer a.free(sql);
            var stmt = try db.prepare(sql);
            defer stmt.deinit();
            try stmt.bindInt64(1, pop_count);
            try stmt.expectDone();
            popped = db.changes();
        }
        const t3 = monotonicNs();
        self.last.cache_miss = dbStatus(db, c.SQLITE_DBSTATUS_CACHE_MISS, false);
        self.last.cache_hit = dbStatus(db, c.SQLITE_DBSTATUS_CACHE_HIT, false);
        self.last.bound_ns = tb - t2 - self.check_ns;
        self.last.append_ns = ta - tb;
        self.last.pop_ns = t3 - ta;
        self.last.merged = pop_count != 0;
        self.last.popped = popped;
        const stored = if (hi) |h| blk: {
            const coverage = try self.render(writeCoverage, .{@as(?[]const []const u8, h)});
            defer a.free(coverage);
            break :blk try self.setIndexSql(coverage, null);
        } else try self.setIndexSql(null, null);
        errdefer a.free(stored);
        // A unique build's last batch leaves the phase `building`: the
        // checks still need its consumer.
        const owns = try self.writeState(consumed, hi == null and !self.unique);
        crashPoint("batch-commit");
        const t4 = monotonicNs();
        db.commit() catch |err| if (self.options.mutation != .commit_failure_ignored) return err;
        const t5 = monotonicNs();
        crashPoint("batch");
        if (hi == null) crashPoint("last-batch");
        self.hold_ns = t5 - held - self.check_ns;
        self.last.reconcile_ns = t2 - t1;
        self.last.construct_ns = t3 - t2 - self.check_ns;
        self.last.state_ns = (t1 - held) + (t4 - t3);
        self.last.commit_ns = t5 - t4;
        self.last.hold_ns = self.hold_ns;
        self.last.entries = @intCast(appended);
        self.last.changes = if (saw_writes) window.head - from else 0;
        self.stats.wait_total_ns += self.last.wait_ns;
        self.stats.batch_ckpt_ns += self.last.ckpt_ns;
        self.stats.reconcile_ns += self.last.reconcile_ns;
        self.stats.construct_ns += self.last.construct_ns;
        self.stats.state_ns += self.last.state_ns;
        self.stats.commit_ns += self.last.commit_ns;
        resetImposter(db);
        imposter = false;
        a.free(self.stored_sql);
        self.stored_sql = stored;
        self.consumed = consumed;
        self.saw_writes = saw_writes;
        self.owns_tracking = owns;

        self.run_pos += run_count;
        self.stats.run_entries += @intCast(appended - popped);
        self.stats.backlog_entries += @intCast(popped);
        self.freeBound();
        self.bound = hi;
        return hi == null;
    }

    // ------------------------------------------------------------ cancel

    /// One cancellation step: a batch, then (after the drop) the cleanup.
    /// A refused unique build's last step fails with `Constraint`.
    fn cancelStep(self: *Build) Error!bool {
        const t0 = monotonicNs();
        const dropped = try self.cancelOnce();
        const elapsed = self.hold_ns;
        self.stats.max_wait_ns = @max(self.stats.max_wait_ns, monotonicNs() - t0 - elapsed);
        self.stats.batches += 1;
        self.stats.cancel_batches += 1;
        self.stats.total_batch_ns += elapsed;
        self.stats.max_batch_ns = @max(self.stats.max_batch_ns, elapsed);
        self.adapt(elapsed);
        if (!dropped) {
            // No log to tell whether writers wait: leave them the lock
            // after every batch.
            const d: u64 = self.options.max_duty_percent;
            self.resume_ns = monotonicNs() + elapsed * (100 - d) / d;
            return false;
        }
        _ = try self.finish();
        if (self.refusing) {
            self.refused = true;
            return error.Constraint;
        }
        return true;
    }

    /// One cancellation batch, in one write transaction on main: the first
    /// also sets `finishing` and releases the consumer. It deletes the top
    /// `batch` entries and stores the coverage of the entries left (`0`
    /// when none is), or drops the index once it is empty. True when the
    /// index is dropped.
    fn cancelOnce(self: *Build) Error!bool {
        const db = self.db;
        const a = self.allocator;
        const mutation = self.options.mutation;
        self.last = .{ .target = self.batch };
        const ckpt0 = cwal_set.autoCheckpointNs(db);
        const asked = monotonicNs();
        try db.beginDeclared(Footprint.main);
        const held = monotonicNs();
        self.last.wait_ns = held - asked;
        self.last.ckpt_ns = cwal_set.autoCheckpointNs(db) - ckpt0;
        self.last.held_at_ns = held;
        var imposter = false;
        errdefer {
            db.rollback() catch {};
            if (imposter) resetImposter(db);
        }
        // The index must be the one this execution last wrote: another
        // execution's batch or cancellation stops this one.
        const root = try self.indexRoot();
        var owns = self.owns_tracking;
        if (self.cancel_first) {
            self.tracker.removeConsumer(self.id, self.consumer) catch |err| switch (err) {
                error.NoConsumer, error.NotTracked => {},
                else => return err,
            };
            owns = try self.writeState(self.consumed, true);
        }
        var extent = self.extent;
        var dropped = false;
        var stored: ?[]u8 = null;
        errdefer if (stored) |t| a.free(t);
        var deleted: usize = 0;
        if (self.cancel_first and mutation == .cancel_first_batch_skipped) {
            // Nothing deleted.
        } else if (extent == .empty or mutation == .cancel_drop_nonempty) {
            const sql = try self.render(writeDropIndexOnly, .{});
            defer a.free(sql);
            try db.exec(sql);
            dropped = true;
        } else {
            try setImposter(db, self, root, &imposter);
            const top = try self.deleteTop(self.batch);
            deleted = top.deleted;
            defer if (top.bound) |b| freeLiterals(a, b);
            if (mutation == .cancel_bound_not_lowered) {
                stored = try a.dupe(u8, self.stored_sql);
            } else {
                const coverage = try self.render(writeCoverage, .{@as(?[]const []const u8, top.bound)});
                defer a.free(coverage);
                stored = try self.setIndexSql(coverage, null);
            }
            extent = if (top.bound != null) .partial else .empty;
        }
        if (dropped) crashPoint("cancel-drop") else crashPoint("cancel-commit");
        const t4 = monotonicNs();
        db.commit() catch |err| if (mutation != .commit_failure_ignored) return err;
        const t5 = monotonicNs();
        crashPoint("cancel-batch");
        imposter = false;
        self.hold_ns = t5 - held;
        self.last.commit_ns = t5 - t4;
        self.last.hold_ns = self.hold_ns;
        self.last.entries = deleted;
        self.stats.wait_total_ns += self.last.wait_ns;
        self.stats.batch_ckpt_ns += self.last.ckpt_ns;
        self.stats.commit_ns += self.last.commit_ns;
        self.stats.cancel_entries += deleted;
        if (stored) |t| {
            a.free(self.stored_sql);
            self.stored_sql = t;
            stored = null;
        }
        self.owns_tracking = owns;
        self.cancel_first = false;
        self.extent = extent;
        return dropped;
    }

    const Top = struct {
        deleted: usize,
        /// The lowest entry deleted, as SQL literals: the new bound. Null
        /// when no entry is left.
        bound: ?[][]u8,
    };

    /// Delete the top `n` entries through the imposter: read the top n + 1
    /// in reverse index order, then delete the first n one at a time by
    /// their whole entry (NULL-safe, through the imposter's key). If there
    /// were no more than n, all go.
    fn deleteTop(self: *Build, n: u32) Error!Top {
        const a = self.allocator;
        const m = self.columns.len;
        const want: usize = @as(usize, n) + 1;
        var values: std.ArrayList(?*c.sqlite3_value) = .empty;
        defer {
            for (values.items) |v| c.sqlite3_value_free(v);
            values.deinit(a);
        }
        var bound: ?[][]u8 = null;
        errdefer if (bound) |b| freeLiterals(a, b);
        var got: usize = 0;
        {
            const sql = try self.render(writeCancelTop, .{});
            defer a.free(sql);
            var stmt = try self.db.prepare(sql);
            defer stmt.deinit();
            try stmt.bindInt64(1, @intCast(want));
            while (try stmt.step() == .row) : (got += 1) {
                for (0..m) |i| {
                    const v = c.sqlite3_value_dup(c.sqlite3_column_value(stmt.handle, @intCast(i))) orelse return error.OutOfMemory;
                    values.append(a, v) catch |err| {
                        c.sqlite3_value_free(v);
                        return err;
                    };
                }
                if (got + 1 == n) {
                    const lits = try a.alloc([]u8, m);
                    var filled: usize = 0;
                    errdefer {
                        for (lits[0..filled]) |l| a.free(l);
                        a.free(lits);
                    }
                    while (filled < m) : (filled += 1) lits[filled] = try a.dupe(u8, stmt.columnText(@intCast(m + filled)));
                    bound = lits;
                }
            }
        }
        // No more than n: every entry goes, and no bound is left.
        if (got < want) {
            if (bound) |b| freeLiterals(a, b);
            bound = null;
        }
        const count = if (got < want or self.options.mutation == .cancel_deletes_below_bound) got else n;
        const sql = try self.render(writeCancelDelete, .{});
        defer a.free(sql);
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        for (0..count) |r| {
            for (0..m) |i| {
                if (c.sqlite3_bind_value(stmt.handle, @intCast(i + 1), values.items[r * m + i]) != c.SQLITE_OK) return error.SqliteError;
            }
            try stmt.expectDone();
            if (self.db.changes() != 1) return error.Corrupt;
            try stmt.reset();
        }
        return .{ .deleted = count, .bound = bound };
    }

    /// Test-only: EXPLAIN QUERY PLAN of the cancellation's read and delete
    /// (both go through the imposter's key, without a sort), in a read
    /// transaction of its own.
    pub fn cancelPlan(self: *Build, allocator: std.mem.Allocator) Error![]u8 {
        try self.db.begin();
        var imposter = false;
        defer {
            self.db.rollback() catch {};
            if (imposter) resetImposter(self.db);
        }
        const root = try self.indexRoot();
        try setImposter(self.db, self, root, &imposter);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        inline for (.{ writeCancelTop, writeCancelDelete }) |f| {
            const inner = try self.render(f, .{});
            defer self.allocator.free(inner);
            const sql = try std.mem.concatWithSentinel(allocator, u8, &.{ "explain query plan ", inner }, 0);
            defer allocator.free(sql);
            var stmt = try self.db.prepare(sql);
            defer stmt.deinit();
            while (try stmt.step() == .row) {
                try out.appendSlice(allocator, stmt.columnText(3));
                try out.append(allocator, '\n');
            }
        }
        return out.toOwnedSlice(allocator);
    }

    /// The consumer's window, in a write transaction that writes what it
    /// read. Only this execution moves its consumer, to no more than it
    /// consumed: a position past that is another execution's registration
    /// (a second resume), after which the log no longer holds every change
    /// this one has not read.
    fn ownWindow(self: *Build) Error!Tracker.Window {
        const window = try self.tracker.window(self.id, self.consumer);
        if (window.pos > self.consumed and self.options.mutation != .consumer_takeover_unchecked) return error.IndexChanged;
        return window;
    }

    /// The index's root page, if its catalog row is the one the build last
    /// wrote: same name, table and statement.
    fn indexRoot(self: *Build) Error!c_int {
        const by_name = self.options.mutation == .no_identity_check;
        var stmt = try self.db.prepare(if (by_name)
            "select rootpage from main.sqlite_schema where type = 'index' and name = ?1 and ?2 is not null and ?3 is not null"
        else
            "select rootpage from main.sqlite_schema where type = 'index' and name = ?1 and tbl_name = ?2 and sql = ?3");
        defer stmt.deinit();
        try stmt.bindText(1, self.name);
        try stmt.bindText(2, self.table);
        try stmt.bindText(3, self.stored_sql);
        if (try stmt.step() != .row) return error.IndexChanged;
        return @intCast(stmt.columnInt64(0));
    }

    /// Record the batch in the build state, which holds the ownership of
    /// the table's tracking: another build may have passed it on. The last
    /// batch starts the `finishing` phase and passes owned tracking to
    /// another build of the table, if there is one. Returns the build's
    /// ownership after the batch.
    fn writeState(self: *Build, consumed: i64, last: bool) Error!bool {
        if (self.options.mutation == .no_state_row) return self.owns_tracking;
        var owns = blk: {
            var stmt = try self.db.prepare("select owns_tracking from main._zova_index_builds where name = ?1 and tracking_id = ?2");
            defer stmt.deinit();
            try stmt.bindText(1, self.name);
            try stmt.bindInt64(2, self.id);
            if (try stmt.step() != .row) return error.IndexChanged;
            break :blk stmt.columnInt64(0) == 1;
        };
        if (last and owns and self.options.mutation != .untrack_always) {
            var stmt = try self.db.prepare(
                \\update main._zova_index_builds set owns_tracking = 1
                \\where name = (select name from main._zova_index_builds
                \\  where tracking_id = +?1 and name <> ?2 and phase = 'building' order by name limit 1)
            );
            defer stmt.deinit();
            try stmt.bindInt64(1, self.id);
            try stmt.bindText(2, self.name);
            try stmt.expectDone();
            if (self.db.changes() == 1) owns = false;
        }
        var stmt = try self.db.prepare(
            \\update main._zova_index_builds set consumed = ?2, batches = batches + 1,
            \\  phase = iif(?3, 'finishing', phase), owns_tracking = ?4
            \\where name = ?1 and tracking_id = ?5
        );
        defer stmt.deinit();
        try stmt.bindText(1, self.name);
        try stmt.bindInt64(2, consumed);
        try stmt.bindInt64(3, @intFromBool(last));
        try stmt.bindInt64(4, @intFromBool(owns));
        try stmt.bindInt64(5, self.id);
        try stmt.expectDone();
        if (self.db.changes() != 1 and self.options.mutation != .no_state_check) return error.IndexChanged;
        return owns;
    }

    /// What a batch appends: the entries of both sources below `hi`, the
    /// next bound. Without one (the last batch) all of them:
    /// `pop_count` is -1, and `run_count` what is left of the run.
    const Selection = struct {
        hi: ?[][]u8,
        run_count: i64,
        pop_count: i64,
    };

    /// The batch's selection when pending entries may lie below the run's
    /// (n+1)th entry: `hi` is the (n+1)th entry of both sources merged
    /// (#459). Both are sorted already, so it is found by stepping back
    /// from the run's candidate, one entry for each pending entry below it.
    ///
    /// The run's i-th entry is its row `run_pos + i`: a snapshot fills a new
    /// table with one ordered insert, and nothing deletes from it. Both
    /// sources are this connection's temp tables, which nothing writes
    /// between the batch's consume and its pop.
    fn stepBack(self: *Build, n: i64) Error!Selection {
        const m = self.columns.len;
        var compare: ?sqlite.Statement = null;
        defer if (compare) |*stmt| stmt.deinit();
        const at_sql = try self.render(writePendingAt, .{});
        defer self.allocator.free(at_sql);
        var at = try self.db.prepare(at_sql);
        defer at.deinit();
        // More than n / 2 steps cost more than sorting both sources. They
        // are needed exactly if this pending entry is below its run entry.
        const most = @divTrunc(n, 2);
        try at.bindInt64(1, most);
        if (try at.step() == .row and try self.pendingBelowRun(&compare, &at, m, n - most, .run_first)) return self.mergedSelection(n);

        // After j steps the batch holds j pending entries and n - j of the run.
        var j: i64 = 0;
        {
            const sql = try self.render(writePending, .{ self.entry_list, "+?1" });
            defer self.allocator.free(sql);
            var pending = try self.db.prepare(sql);
            defer pending.deinit();
            try pending.bindInt64(1, most);
            while (try pending.step() == .row and try self.pendingBelowRun(&compare, &pending, 0, n - j, .run_first)) {
                j += 1;
                if (self.options.mutation == .merge_one_step) break;
            }
        }
        if (j > 0) {
            // The entry after the batch is the last one taken, unless the
            // run has one below it.
            try at.reset();
            try at.bindInt64(1, j - 1);
            if (try at.step() != .row) return error.SqliteError;
            const tie: Tie = if (self.options.mutation == .merge_tie_below) .pending_first else .run_first;
            if (!try self.pendingBelowRun(&compare, &at, m, n - j, tie)) {
                // A row whose entry is again what it was at the snapshot
                // has the same entry in both sources: neither is below it.
                const equal = try self.pendingBelowRun(&compare, &at, m, n - j, .pending_first);
                return .{ .hi = try self.literalRow(&at), .run_count = if (equal) n - j else n - j + 1, .pop_count = j - 1 };
            }
        }
        const hi = try self.runEntryAt(self.run_pos + n - j) orelse
            return .{ .hi = null, .run_count = self.run_last - self.run_pos + 1, .pop_count = -1 };
        return .{ .hi = hi, .run_count = n - j, .pop_count = j };
    }

    /// The same selection by sorting both sources and counting what is
    /// below `hi`.
    fn mergedSelection(self: *Build, n: i64) Error!Selection {
        const hi = try self.mergedBound(n) orelse
            return .{ .hi = null, .run_count = self.run_last - self.run_pos + 1, .pop_count = -1 };
        errdefer freeLiterals(self.allocator, hi);
        return .{ .hi = hi, .run_count = try self.countBelow(.run, n, hi), .pop_count = try self.countBelow(.backlog, n, hi) };
    }

    /// Which of two equal entries `pendingBelowRun` puts first.
    const Tie = enum(i64) { run_first = 1, pending_first = -1 };

    /// Whether the pending entry in `pending`'s row, from column `first` on,
    /// is before the run's `i`-th entry left. One past the run's end is
    /// after every other. `compare` keeps the statement for the next call.
    fn pendingBelowRun(self: *Build, compare: *?sqlite.Statement, pending: *sqlite.Statement, first: usize, i: i64, tie: Tie) Error!bool {
        const pos = self.run_pos + i;
        if (pos > self.run_last) return true;
        if (compare.* == null) {
            const sql = try self.render(writeComparePending, .{});
            defer self.allocator.free(sql);
            compare.* = try self.db.prepare(sql);
        }
        const stmt = &compare.*.?;
        try stmt.reset();
        try stmt.bindInt64(1, pos);
        try stmt.bindInt64(2, @backingInt(tie));
        for (0..self.columns.len) |col| {
            if (c.sqlite3_bind_value(stmt.handle, @intCast(col + 3), c.sqlite3_column_value(pending.handle, @intCast(first + col))) != c.SQLITE_OK) return error.SqliteError;
        }
        if (try stmt.step() != .row) return error.SqliteError;
        return stmt.columnInt64(0) == 1;
    }

    /// Test builds only, at each snapshot, which a resume takes too, and at
    /// the last batch: the run's rows are 1 to `run_last` without a gap. It
    /// reads the whole run, so not on every batch.
    fn checkRun(self: *Build) Error!void {
        const sql = try self.render(writeRunRows, .{});
        defer self.allocator.free(sql);
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        if (try stmt.step() != .row) return error.SqliteError;
        if (stmt.columnInt64(0) != self.run_last or stmt.columnInt64(1) != @min(1, self.run_last) or stmt.columnInt64(2) != self.run_last) return error.Corrupt;
    }

    /// Test builds only, on every batch: `selection` is the one a sort of
    /// both sources gives.
    fn checkSelection(self: *Build, n: i64, selection: Selection) Error!void {
        const expected = try self.mergedSelection(n);
        defer if (expected.hi) |h| freeLiterals(self.allocator, h);
        const same_hi = if (expected.hi) |h| selection.hi != null and for (h, selection.hi.?) |x, y| {
            if (!std.mem.eql(u8, x, y)) break false;
        } else true else selection.hi == null;
        if (same_hi and expected.run_count == selection.run_count and expected.pop_count == selection.pop_count) return;
        std.debug.print("selection of {d} at {d} of {d}: run {d}, backlog {d}, same bound {}; expected run {d}, backlog {d}\n", .{ n, self.run_pos, self.run_last, selection.run_count, selection.pop_count, same_hi, expected.run_count, expected.pop_count });
        return error.Corrupt;
    }

    /// The (n+1)th entry at or above the bound, of the run and the backlog
    /// sorted together. Null if there are at most n.
    fn mergedBound(self: *Build, n: i64) Error!?[][]u8 {
        const sql = try self.render(writeMergedBound, .{});
        defer self.allocator.free(sql);
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        try stmt.bindInt64(1, self.run_pos);
        try stmt.bindInt64(2, n + 1);
        try stmt.bindInt64(3, n);
        if (try stmt.step() != .row) return null;
        return try self.literalRow(&stmt);
    }

    /// The run entry at `pos`, as SQL literals; null past the run's end.
    fn runEntryAt(self: *Build, pos: i64) Error!?[][]u8 {
        const sql = try self.render(writeRunEntryAt, .{});
        defer self.allocator.free(sql);
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        try stmt.bindInt64(1, pos);
        if (try stmt.step() != .row) return null;
        return try self.literalRow(&stmt);
    }

    fn literalRow(self: *Build, stmt: *sqlite.Statement) Error![][]u8 {
        return self.literalColumns(stmt, self.columns.len);
    }

    /// The first `m` columns of `stmt`'s row (SQL literals), owned.
    fn literalColumns(self: *Build, stmt: *sqlite.Statement, m: usize) Error![][]u8 {
        const out = try self.allocator.alloc([]u8, m);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |s| self.allocator.free(s);
            self.allocator.free(out);
        }
        while (filled < m) : (filled += 1) out[filled] = try self.allocator.dupe(u8, stmt.columnText(@intCast(filled)));
        return out;
    }

    const Source = enum { run, backlog };

    /// Entries of the first n + 1 of `source` (in entry order) below `hi`.
    fn countBelow(self: *Build, source: Source, n: i64, hi: []const []const u8) Error!i64 {
        const sql = try self.render(writeCountBelow, .{ source, hi });
        defer self.allocator.free(sql);
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        try stmt.bindInt64(1, self.run_pos);
        try stmt.bindInt64(2, n + 1);
        if (try stmt.step() != .row) return error.SqliteError;
        return stmt.columnInt64(0);
    }

    /// Store the index's statement: with coverage `coverage`, or the target
    /// without UNIQUE (null). Also moves its row to `table` when given.
    fn setIndexSql(self: *Build, coverage: ?[]const u8, table: ?[]const u8) Error![]u8 {
        const a = self.allocator;
        const text = if (coverage) |cov| try std.mem.concat(a, u8, &.{ self.head_sql, " WHERE ", cov }) else try a.dupe(u8, self.full_sql);
        errdefer a.free(text);
        try self.storeIndexSql(text, table);
        return text;
    }

    /// Store `text` as the index's statement. The schema version bump makes
    /// every connection reparse.
    fn storeIndexSql(self: *Build, text: []const u8, table: ?[]const u8) Error!void {
        const db = self.db;
        var version: i64 = 0;
        {
            var stmt = try db.prepare("pragma main.schema_version");
            defer stmt.deinit();
            if (try stmt.step() != .row) return error.SqliteError;
            version = stmt.columnInt64(0);
        }
        _ = c.sqlite3_db_config(db.handle, c.SQLITE_DBCONFIG_WRITABLE_SCHEMA, @as(c_int, 1), @as(?*c_int, null));
        defer _ = c.sqlite3_db_config(db.handle, c.SQLITE_DBCONFIG_WRITABLE_SCHEMA, @as(c_int, 0), @as(?*c_int, null));
        {
            var stmt = try db.prepare("update main.sqlite_schema set sql = ?1, tbl_name = coalesce(?3, tbl_name) where type = 'index' and name = ?2");
            defer stmt.deinit();
            try stmt.bindText(1, text);
            try stmt.bindText(2, self.name);
            if (table) |t| try stmt.bindText(3, t) else try stmt.bindNull(3);
            try stmt.expectDone();
            if (db.changes() != 1 and self.options.mutation != .no_index_row_check) return error.Corrupt;
        }
        var buf: [64]u8 = undefined;
        const bump = std.fmt.bufPrintSentinel(&buf, "pragma main.schema_version = {d}", .{version + 1}, 0) catch unreachable;
        try db.exec(bump);
    }

    // -------------------------------------------------------- uniqueness

    const Checked = union(enum) {
        /// The step's work is done, without the write lock.
        round,
        /// The step goes on to its write transaction.
        locked,
        duplicate: struct { at: Violation.At, key: [][]u8 },
    };

    /// A unique build's work without the write lock. After its last batch,
    /// one step scans
    /// the complete index; then each step probes, in a read transaction,
    /// the rows changed since the scan or the last round, until the window
    /// left fits a batch, stops shrinking, or `max_late_rounds` rounds have
    /// run; the final transaction (`declareOnce`) probes the rest.
    fn checkUnlocked(self: *Build) Error!Checked {
        switch (self.phase) {
            .batches, .cleanup, .cancel => return .locked,
            .scan => {
                if (try self.scanOnce()) |key| return .{ .duplicate = .{ .at = .scan, .key = key } };
                return .round;
            },
            .late => return self.lateRound(),
        }
    }

    /// The scan: in one read transaction, the log head V and the first
    /// duplicate key of the complete index. Every duplicate is then either
    /// there at V between rows unchanged since, which the scan finds, or
    /// has a row changed after V, which a probe finds.
    fn scanOnce(self: *Build) Error!?[][]u8 {
        const db = self.db;
        const t0 = monotonicNs();
        try db.begin();
        errdefer db.rollback() catch {};
        _ = try self.indexRoot();
        const window = try self.tracker.window(self.id, self.consumer);
        const key = if (self.options.mutation == .unique_scan_skipped) null else try self.firstDuplicate(.scan);
        errdefer if (key) |k| freeLiterals(self.allocator, k);
        try db.commit();
        if (key == null) crashPoint("scanned");
        self.stats.unique_scans += 1;
        self.stats.unique_scan_ns += monotonicNs() - t0;
        if (key != null) return key;
        self.late_from = window.head;
        if (self.options.mutation == .unique_late_from_head) self.late_from = (try self.tracker.window(self.id, self.consumer)).head;
        self.late_window = 0;
        self.phase = .late;
        return null;
    }

    /// One probe round in a read transaction, or `locked` when the final
    /// transaction should probe what is left. A row whose last change a
    /// round probed keeps its key, so a duplicate it is part of was there
    /// at that round's snapshot.
    fn lateRound(self: *Build) Error!Checked {
        const db = self.db;
        try db.begin();
        errdefer db.rollback() catch {};
        const window = try self.tracker.window(self.id, self.consumer);
        const n = try self.lateCount(self.late_from, window.head);
        const stalled = self.late_window != 0 and n >= self.late_window;
        const capped = self.options.mutation != .unique_rounds_unbounded and (stalled or self.stats.late_rounds >= max_late_rounds);
        if (n <= self.batch or capped) {
            try db.commit();
            if (n > self.batch) self.stats.late_forced += 1;
            return .locked;
        }
        const t0 = monotonicNs();
        const key = try self.firstLate(self.late_from, window.head);
        errdefer if (key) |k| freeLiterals(self.allocator, k);
        try db.commit();
        if (key == null) crashPoint("round");
        self.stats.late_rounds += 1;
        self.stats.late_probes += @intCast(n);
        self.stats.late_probe_ns += monotonicNs() - t0;
        if (key) |k| return .{ .duplicate = .{ .at = .late, .key = k } };
        // Only through the changes the round's snapshot covered.
        self.late_from = window.head;
        if (self.options.mutation == .unique_round_from_head) self.late_from = (try self.tracker.window(self.id, self.consumer)).head;
        self.late_window = n;
        return .round;
    }

    /// The final transaction: probe the rows changed since the last round
    /// and, without a duplicate, declare the index UNIQUE and start the
    /// `finishing` phase, as an I1 build's last batch does. Its time is a
    /// batch's (`hold_ns`, `BatchCosts`, the probes as reconcile). A
    /// duplicate rolls it back and sets `violation`.
    fn declareOnce(self: *Build) Error!bool {
        const db = self.db;
        const a = self.allocator;
        self.last = .{ .target = self.batch };
        const ckpt0 = cwal_set.autoCheckpointNs(db);
        const asked = monotonicNs();
        try db.beginDeclared(Footprint.main);
        const held = monotonicNs();
        self.last.wait_ns = held - asked;
        self.last.ckpt_ns = cwal_set.autoCheckpointNs(db) - ckpt0;
        self.last.held_at_ns = held;
        var open = true;
        errdefer if (open) db.rollback() catch {};
        _ = try self.indexRoot();
        const t1 = monotonicNs();
        const window = try self.ownWindow();
        const n = try self.lateCount(self.late_from, window.head);
        const key = try self.firstLate(self.late_from, window.head);
        const t2 = monotonicNs();
        var owns = self.owns_tracking;
        if (key) |k| {
            open = false;
            db.rollback() catch |err| {
                freeLiterals(a, k);
                return err;
            };
            self.violation = .{ .at = .late, .key = k };
        } else {
            try self.storeIndexSql(self.target_sql, null);
            owns = try self.writeState(window.head, true);
        }
        if (key == null) crashPoint("declare-commit");
        const t4 = monotonicNs();
        if (key == null) {
            try db.commit();
            open = false;
        }
        const t5 = monotonicNs();
        if (key == null) crashPoint("declared");
        self.hold_ns = t5 - held;
        self.last.reconcile_ns = t2 - t1;
        self.last.state_ns = (t1 - held) + (t4 - t2);
        self.last.commit_ns = t5 - t4;
        self.last.hold_ns = self.hold_ns;
        self.last.changes = n;
        self.stats.wait_total_ns += self.last.wait_ns;
        self.stats.batch_ckpt_ns += self.last.ckpt_ns;
        self.stats.reconcile_ns += self.last.reconcile_ns;
        self.stats.state_ns += self.last.state_ns;
        self.stats.commit_ns += self.last.commit_ns;
        self.stats.late_probes += @intCast(n);
        self.stats.late_probe_ns += t2 - t1;
        self.saw_writes = n > 0;
        if (key == null) {
            const stored = try a.dupe(u8, self.target_sql);
            a.free(self.stored_sql);
            self.stored_sql = stored;
            self.consumed = window.head;
            self.owns_tracking = owns;
        }
        return true;
    }

    /// Count a snapshot replacing an expired one against `max_snapshots`;
    /// `Expired` when they are spent.
    fn takeSnapshot(self: *Build) Error!void {
        if (self.snapshots_taken >= self.options.max_snapshots and self.options.mutation != .snapshots_unbounded) {
            self.exhausted = true;
            return error.Expired;
        }
        self.snapshots_taken += 1;
    }

    /// A consumer expiry during the checks: register again at the head and
    /// scan again.
    fn checksExpired(self: *Build) Error!void {
        try self.takeSnapshot();
        self.consumed = try self.tracker.register(self.id, self.consumer, .{}, tracking_time.nowMs());
        if (self.options.mutation == .unique_no_rescan_on_expiry and self.phase == .late) {
            self.late_from = self.consumed;
            return;
        }
        self.phase = .scan;
        self.late_window = 0;
    }

    /// Refuse a unique build with `Constraint`: the build becomes its
    /// cancellation, which deletes the index a batch at a time (`cancel`);
    /// its last step fails with `Constraint`, and so does every step after.
    /// A kill meanwhile leaves a cancellation for `cancelBuild`.
    fn refuse(self: *Build) Error!bool {
        if (self.options.mutation == .unique_declared_on_violation) {
            const db = self.db;
            try db.beginDeclared(Footprint.main);
            errdefer db.rollback() catch {};
            _ = try self.indexRoot();
            self.owns_tracking = try self.writeState(self.consumed, true);
            try self.storeIndexSql(self.target_sql, null);
            try db.commit();
            self.refused = true;
            _ = try self.finish();
            return error.Constraint;
        }
        self.refusing = true;
        try self.cancel();
        return self.cancelStep();
    }

    /// The first duplicate key, as SQL literals: of the first snapshot's
    /// run (adjacent entries, in entry order) or of the complete index
    /// (grouped through it, in index order). A key with a NULL column is
    /// distinct from every other, as in SQLite.
    fn firstDuplicate(self: *Build, at: Violation.At) Error!?[][]u8 {
        const sql = if (at == .early) try self.render(writeEarlyCheck, .{}) else try self.render(writeScan, .{});
        defer self.allocator.free(sql);
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        if (try stmt.step() != .row) return null;
        return try self.literalColumns(&stmt, self.keys);
    }

    /// The first row changed in log revisions (from, to] whose key has
    /// another entry in the index, as SQL literals.
    fn firstLate(self: *Build, from: i64, to: i64) Error!?[][]u8 {
        if (self.options.mutation == .unique_late_skipped) return null;
        const sql = try self.render(writeLate, .{});
        defer self.allocator.free(sql);
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        try stmt.bindInt64(1, from);
        try stmt.bindInt64(2, to);
        if (try stmt.step() != .row) return null;
        return try self.literalColumns(&stmt, self.keys);
    }

    /// Log rows in revisions (from, to].
    fn lateCount(self: *Build, from: i64, to: i64) Error!i64 {
        var buf: [128]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&buf, "select count(*) from main." ++ tracking.log_table_prefix ++ "{d} where rev > ?1 and rev <= ?2", .{self.id}, 0) catch unreachable;
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        try stmt.bindInt64(1, from);
        try stmt.bindInt64(2, to);
        if (try stmt.step() != .row) return error.SqliteError;
        return stmt.columnInt64(0);
    }

    /// EXPLAIN QUERY PLAN of the scan (tests: it reads the index in order,
    /// with no sort).
    pub fn scanPlan(self: *Build, allocator: std.mem.Allocator) Error![]u8 {
        const inner = try self.render(writeScan, .{});
        defer self.allocator.free(inner);
        const sql = try std.mem.concatWithSentinel(allocator, u8, &.{ "explain query plan ", inner }, 0);
        defer allocator.free(sql);
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        while (try stmt.step() == .row) {
            try out.appendSlice(allocator, stmt.columnText(3));
            try out.append(allocator, '\n');
        }
        return out.toOwnedSlice(allocator);
    }

    /// `expr` as an SQL literal, as `writeLiterals` writes one.
    fn writeLiteralOf(w: *std.Io.Writer, expr: []const u8) !void {
        try w.print("case when typeof({s}) = 'text' and instr(cast({s} as blob), x'00') then 'cast(x''' || hex({s}) || ''' as text)' else quote({s}) end", .{ expr, expr, expr, expr });
    }

    /// Key column `i` of `left` equals that of `right` as the index's
    /// uniqueness compares them: under its collation, and never for NULL.
    fn writeKeyEqual(self: *const Build, w: *std.Io.Writer, i: usize, left: []const u8, right: []const u8) !void {
        const op = if (self.options.mutation == .unique_nulls_counted) " IS " else " = ";
        try w.print("{s}{s}{s}", .{ left, op, right });
        if (self.options.mutation != .unique_binary_compare) try self.writeColl(w, i);
    }

    /// Adjacent entries of the first snapshot's run with equal keys. One
    /// INSERT in entry order fills the run, so its rowids are consecutive
    /// in that order.
    fn writeEarlyCheck(self: *Build, w: *std.Io.Writer) !void {
        var lb: [16]u8 = undefined;
        var rb: [16]u8 = undefined;
        try w.writeAll("select ");
        for (0..self.keys) |i| {
            if (i != 0) try w.writeAll(", ");
            try writeLiteralOf(w, std.fmt.bufPrint(&lb, "x.e{d}", .{i}) catch unreachable);
        }
        try w.print(" from temp._zova_ib_run_{x} x join temp._zova_ib_run_{x} y on y.rowid = x.rowid + 1 where ", .{ self.tag, self.tag });
        for (0..self.keys) |i| {
            if (i != 0) try w.writeAll(" and ");
            try self.writeKeyEqual(w, i, std.fmt.bufPrint(&lb, "x.e{d}", .{i}) catch unreachable, std.fmt.bufPrint(&rb, "y.e{d}", .{i}) catch unreachable);
        }
        try w.writeAll(" limit 1");
    }

    /// `from main.<table> indexed by <index>`; without the index (and so
    /// without the WHERE that lets SQLite use a partial index) under
    /// `unique-ignores-where`.
    fn writeFromIndex(self: *Build, w: *std.Io.Writer) !void {
        try w.writeAll(" from main.");
        try writeIdent(w, self.table);
        if (self.options.mutation == .unique_ignores_where) return;
        try w.writeAll(" indexed by ");
        try writeIdent(w, self.name);
    }

    /// `(W) and ` for a partial index.
    fn writeWhereAnd(self: *Build, w: *std.Io.Writer) !void {
        if (self.options.mutation == .unique_ignores_where) return;
        if (self.where) |wh| try w.print("({s}) and ", .{wh});
    }

    fn writeScan(self: *Build, w: *std.Io.Writer) !void {
        try w.writeAll("select ");
        for (self.columns[0..self.keys], 0..) |col, i| {
            if (i != 0) try w.writeAll(", ");
            try writeLiteralOf(w, col.expr);
        }
        try self.writeFromIndex(w);
        try w.writeAll(" where ");
        try self.writeWhereAnd(w);
        if (self.options.mutation == .unique_nulls_counted) {
            try w.writeByte('1');
        } else for (self.columns[0..self.keys], 0..) |col, i| {
            try w.print("{s}{s} is not null", .{ if (i == 0) "" else " and ", col.expr });
        }
        try w.writeAll(" group by ");
        for (0..self.keys) |i| {
            if (i != 0) try w.writeAll(", ");
            try w.writeAll(self.columns[i].expr);
            if (self.options.mutation != .unique_binary_compare) try self.writeColl(w, i);
        }
        try w.writeAll(" having count(*) > 1 limit 1");
    }

    /// Rows changed in log revisions (?1, ?2], present in the index, whose
    /// key another index entry has too.
    fn writeLate(self: *Build, w: *std.Io.Writer) !void {
        var buf: [16]u8 = undefined;
        const k = self.key.len;
        try w.writeAll("select ");
        for (0..self.keys) |i| {
            if (i != 0) try w.writeAll(", ");
            try writeLiteralOf(w, std.fmt.bufPrint(&buf, "x.e{d}", .{i}) catch unreachable);
        }
        try w.print(" from main." ++ tracking.log_table_prefix ++ "{d} l join (select ", .{self.id});
        for (self.key, 0..) |col, i| try w.print("{s} as p{d}, ", .{ col.expr, i });
        for (self.columns[0..self.keys], 0..) |col, i| try w.print("{s}{s} as e{d}", .{ if (i == 0) "" else ", ", col.expr, i });
        try w.writeAll(" from main.");
        try writeIdent(w, self.table);
        if (self.options.mutation != .unique_ignores_where) {
            if (self.where) |wh| try w.print(" where ({s})", .{wh});
        }
        try w.writeAll(") x on ");
        for (0..k) |i| try w.print("{s}x.p{d} = l.k{d}", .{ if (i == 0) "" else " and ", i, i });
        try w.writeAll(" where l.rev > ?1 and l.rev <= ?2");
        if (self.options.mutation != .unique_nulls_counted) {
            for (0..self.keys) |i| try w.print(" and x.e{d} is not null", .{i});
        }
        try w.writeAll(" and (select count(*)");
        try self.writeFromIndex(w);
        try w.writeAll(" where ");
        try self.writeWhereAnd(w);
        for (self.columns[0..self.keys], 0..) |col, i| {
            if (i != 0) try w.writeAll(" and ");
            try self.writeKeyEqual(w, i, col.expr, std.fmt.bufPrint(&buf, "x.e{d}", .{i}) catch unreachable);
        }
        try w.writeAll(") > 1 limit 1");
    }

    /// The top ?1 entries in reverse index order, each with its columns as
    /// SQL literals.
    fn writeCancelTop(self: *Build, w: *std.Io.Writer) !void {
        try w.writeAll("select ");
        try writeList(w, "", 'e', self.columns.len);
        for (0..self.columns.len) |i| {
            var buf: [16]u8 = undefined;
            try w.writeAll(", ");
            try writeLiteralOf(w, std.fmt.bufPrint(&buf, "e{d}", .{i}) catch unreachable);
        }
        try w.print(" from main._zova_ib_imp_{x} order by ", .{self.tag});
        for (0..self.columns.len) |i| {
            if (i != 0) try w.writeAll(", ");
            try self.writeX(w, "", i);
            try self.writeColl(w, i);
            if (!self.columns[i].desc) try w.writeAll(" DESC");
        }
        try w.writeAll(" limit +?1");
    }

    /// Delete the entry ?1, ?2, ...: equal in every column, NULL-safe.
    fn writeCancelDelete(self: *Build, w: *std.Io.Writer) !void {
        try w.print("delete from main._zova_ib_imp_{x} where ", .{self.tag});
        for (0..self.columns.len) |i| try w.print("{s}e{d} IS ?{d}", .{ if (i == 0) "" else " AND ", i, i + 1 });
    }

    fn writeDropIndexOnly(self: *Build, w: *std.Io.Writer) !void {
        try w.writeAll("drop index main.");
        try writeIdent(w, self.name);
    }

    // --------------------------------------------------------------- SQL

    fn render(self: *Build, comptime f: anytype, args: anytype) Error![:0]u8 {
        var w: std.Io.Writer.Allocating = .init(self.allocator);
        defer w.deinit();
        @call(.auto, f, .{ self, &w.writer } ++ args) catch return error.OutOfMemory;
        return w.toOwnedSliceSentinel(0) catch return error.OutOfMemory;
    }

    /// Column `i` of the entry: over the table, or `prefix`e<i> over a temp
    /// table.
    fn writeX(self: *const Build, w: *std.Io.Writer, prefix: ?[]const u8, i: usize) !void {
        if (prefix) |p| try w.print("{s}e{d}", .{ p, i }) else try w.writeAll(self.columns[i].expr);
    }

    fn writeColl(self: *const Build, w: *std.Io.Writer, i: usize) !void {
        try w.writeAll(" COLLATE ");
        try writeIdent(w, self.columns[i].coll);
    }

    /// entry < bound, NULL-safe and never NULL.
    fn writeLess(self: *const Build, w: *std.Io.Writer, prefix: ?[]const u8, bound: []const []const u8, i: usize) !void {
        const m = self.columns.len;
        const desc = self.columns[i].desc and !(self.options.mutation == .desc_predicate and prefix == null);
        const b = bound[i];
        const b_null = std.ascii.eqlIgnoreCase(b, "NULL");
        const last = i + 1 == m;
        // less: column i alone orders the entry first.
        const has_less = desc or !b_null;
        if (!last) try w.writeByte('(');
        if (has_less) {
            if (desc) {
                if (b_null) {
                    try self.writeX(w, prefix, i);
                    try w.writeAll(" IS NOT NULL");
                } else {
                    try w.writeByte('(');
                    try self.writeX(w, prefix, i);
                    try w.writeAll(" IS NOT NULL AND ");
                    try self.writeX(w, prefix, i);
                    try self.writeColl(w, i);
                    try w.print(" > {s})", .{b});
                }
            } else {
                try w.writeByte('(');
                try self.writeX(w, prefix, i);
                try w.writeAll(" IS NULL OR ");
                try self.writeX(w, prefix, i);
                try self.writeColl(w, i);
                try w.print(" < {s})", .{b});
            }
        } else if (last) {
            try w.writeByte('0');
        }
        if (last) return;
        if (has_less) try w.writeAll(" OR (");
        // eq: column i ties, and the rest orders the entry first.
        if (b_null) {
            try self.writeX(w, prefix, i);
            try w.writeAll(" IS NULL");
        } else {
            try w.writeByte('(');
            try self.writeX(w, prefix, i);
            try w.writeAll(" IS NOT NULL AND ");
            try self.writeX(w, prefix, i);
            try self.writeColl(w, i);
            try w.print(" = {s})", .{b});
        }
        try w.writeAll(" AND ");
        try self.writeLess(w, prefix, bound, i + 1);
        if (has_less) try w.writeByte(')');
        try w.writeByte(')');
    }

    /// The index predicate covering every entry below `bound` (none if
    /// null).
    fn writeCoverage(self: *Build, w: *std.Io.Writer, bound: ?[]const []const u8) !void {
        if (self.where) |wh| try w.print("({s}) AND ", .{wh});
        if (bound) |b| try self.writeLess(w, null, b, 0) else try w.writeByte('0');
    }

    /// The index's statement with the coverage of `bound`.
    fn writeCoverageSql(self: *Build, w: *std.Io.Writer, bound: ?[]const []const u8) !void {
        try w.writeAll(self.head_sql);
        try w.writeAll(" WHERE ");
        try self.writeCoverage(w, bound);
    }

    /// `<column i> COLLATE <c> `: what precedes each comparison with the
    /// bound's column i in the coverage.
    fn writeComparand(self: *Build, w: *std.Io.Writer, i: usize) !void {
        try self.writeX(w, null, i);
        try self.writeColl(w, i);
        try w.writeByte(' ');
    }

    fn writeOrder(self: *const Build, w: *std.Io.Writer, prefix: ?[]const u8) !void {
        for (0..self.columns.len) |i| {
            if (i != 0) try w.writeAll(", ");
            try self.writeX(w, prefix, i);
            try self.writeColl(w, i);
            if (self.columns[i].desc) try w.writeAll(" DESC");
        }
    }

    fn writeBacklogOrder(self: *const Build, w: *std.Io.Writer) !void {
        if (self.options.mutation == .backlog_key_order) {
            for (0..self.key.len) |i| try w.print("{s}p{d}", .{ if (i == 0) "" else ", ", i });
            return;
        }
        try self.writeOrder(w, "");
    }

    fn writeList(w: *std.Io.Writer, prefix: []const u8, letter: u8, n: usize) !void {
        for (0..n) |i| try w.print("{s}{s}{c}{d}", .{ if (i == 0) "" else ", ", prefix, letter, i });
    }

    fn writeTempTables(self: *Build, w: *std.Io.Writer) !void {
        const m = self.columns.len;
        const k = self.key.len;
        try w.print("create temp table _zova_ib_run_{x}(", .{self.tag});
        try writeList(w, "", 'e', m);
        try w.writeAll(", ");
        try writeList(w, "", 'p', k);
        try w.writeAll(");\n");
        try w.print("create temp table _zova_ib_chg_{x}(", .{self.tag});
        for (self.key, 0..) |col, i| {
            try w.print("p{d} COLLATE ", .{i});
            try writeIdent(w, col.coll);
            try w.writeAll(", ");
        }
        try w.writeAll("present int not null, pending int not null, ");
        try writeList(w, "", 'e', m);
        try w.writeAll(", primary key(");
        try writeList(w, "", 'p', k);
        try w.writeAll(")) without rowid;\n");
        try w.print("create index temp._zova_ib_chg_{x}_e on _zova_ib_chg_{x}(", .{ self.tag, self.tag });
        try self.writeOrder(w, "");
        try w.writeAll(") where pending;\n");
    }

    fn writeDropTemp(self: *Build, w: *std.Io.Writer) !void {
        try w.print("drop table if exists temp._zova_ib_run_{x}; drop table if exists temp._zova_ib_chg_{x};", .{ self.tag, self.tag });
    }

    fn writeSnapshot(self: *Build, w: *std.Io.Writer) !void {
        try w.print("insert into temp._zova_ib_run_{x} select ", .{self.tag});
        for (self.columns, 0..) |col, i| try w.print("{s}{s} as e{d}", .{ if (i == 0) "" else ", ", col.expr, i });
        for (self.key, 0..) |col, i| try w.print(", {s} as p{d}", .{ col.expr, i });
        try w.writeAll(" from main.");
        try writeIdent(w, self.table);
        try w.writeAll(" where ");
        if (self.where) |wh| try w.print("({s}) and ", .{wh});
        try w.writeAll("not ");
        if (self.bound) |b| try self.writeLess(w, null, b, 0) else try w.writeByte('0');
        try w.writeAll(" order by ");
        try self.writeOrder(w, null);
    }

    /// Log rows (?1, ?2] into the changed-row table: each row's current
    /// entry, and whether it is pending (present, at or above the bound).
    fn writeConsume(self: *Build, w: *std.Io.Writer) !void {
        const m = self.columns.len;
        const k = self.key.len;
        try w.print("insert or replace into temp._zova_ib_chg_{x}(", .{self.tag});
        try writeList(w, "", 'p', k);
        try w.writeAll(", present, pending, ");
        try writeList(w, "", 'e', m);
        try w.writeAll(") select ");
        try writeList(w, "l.", 'k', k);
        try w.writeAll(", coalesce(x.present, 0), coalesce(x.present, 0)");
        if (self.bound) |b| {
            if (self.options.mutation != .pending_all) {
                try w.writeAll(" and not ");
                try self.writeLess(w, "x.", b, 0);
            }
        }
        try w.writeAll(", ");
        try writeList(w, "x.", 'e', m);
        try w.print(" from main." ++ tracking.log_table_prefix ++ "{d} l left join (select ", .{self.id});
        for (self.key, 0..) |col, i| try w.print("{s} as p{d}, ", .{ col.expr, i });
        if (self.where) |wh| try w.print("case when ({s}) then 1 else 0 end", .{wh}) else try w.writeByte('1');
        try w.writeAll(" as present");
        for (self.columns, 0..) |col, i| try w.print(", {s} as e{d}", .{ col.expr, i });
        try w.writeAll(" from main.");
        try writeIdent(w, self.table);
        try w.writeAll(") x on ");
        for (0..k) |i| try w.print("{s}x.p{d} = l.k{d}", .{ if (i == 0) "" else " and ", i, i });
        try w.writeAll(" where l.rev > ?1 and l.rev <= ?2");
    }

    fn writePending(self: *Build, w: *std.Io.Writer, columns: []const u8, limit: []const u8) !void {
        try w.print("select {s} from temp._zova_ib_chg_{x} where pending order by ", .{ columns, self.tag });
        try self.writeBacklogOrder(w);
        try w.print(" limit {s}", .{limit});
    }

    fn writeEntryList(self: *Build, w: *std.Io.Writer, prefix: []const u8) !void {
        try writeList(w, prefix, 'e', self.columns.len);
    }

    fn writeTempList(self: *Build, w: *std.Io.Writer, letter: u8, n: usize) !void {
        _ = self;
        try writeList(w, "", letter, n);
    }

    /// The entry columns e0.. as SQL literals.
    fn writeLiterals(self: *Build, w: *std.Io.Writer) !void {
        try w.writeAll("select ");
        for (0..self.columns.len) |i| {
            if (i != 0) try w.writeAll(", ");
            try w.print("case when typeof(e{d}) = 'text' and instr(cast(e{d} as blob), x'00') then 'cast(x''' || hex(e{d}) || ''' as text)' else quote(e{d}) end", .{ i, i, i, i });
        }
    }

    fn writeRunEntryAt(self: *Build, w: *std.Io.Writer) !void {
        try self.writeLiterals(w);
        try w.print(" from temp._zova_ib_run_{x} where rowid = ?1", .{self.tag});
    }

    /// The pending entry at offset ?1: its literals, then its values.
    fn writePendingAt(self: *Build, w: *std.Io.Writer) !void {
        try self.writeLiterals(w);
        try w.print(", {s} from (", .{self.entry_list});
        try self.writePending(w, self.entry_list, "1 offset +?1");
        try w.writeByte(')');
    }

    /// 1 if the entry ?3, ?4, ... is before the run's row ?1 or there is no
    /// such row, else 0. ?2 decides a tie (`Tie`).
    fn writeComparePending(self: *Build, w: *std.Io.Writer) !void {
        try w.print("select pending from (select {s}, 0 as pending from temp._zova_ib_run_{x} where rowid = ?1 union all select ", .{ self.entry_list, self.tag });
        for (0..self.columns.len) |i| try w.print("?{d}, ", .{i + 3});
        try w.writeAll("1) order by ");
        try self.writeOrder(w, "");
        try w.writeAll(", pending * ?2 limit 1");
    }

    /// The run's row count, and its first and last row.
    fn writeRunRows(self: *Build, w: *std.Io.Writer) !void {
        try w.print("select count(*), coalesce(min(rowid), 0), coalesce(max(rowid), 0) from temp._zova_ib_run_{x}", .{self.tag});
    }

    fn writeMergedBound(self: *Build, w: *std.Io.Writer) !void {
        const list = self.entry_list;
        try self.writeLiterals(w);
        try w.print(" from (select * from (select {s} from temp._zova_ib_run_{x} where rowid >= ?1 order by rowid limit +?2) union all select * from (", .{ list, self.tag });
        try self.writePending(w, list, "+?2");
        try w.writeAll(")) order by ");
        try self.writeOrder(w, "");
        try w.writeAll(" limit 1 offset +?3");
    }

    fn writeCountBelow(self: *Build, w: *std.Io.Writer, source: Source, hi: []const []const u8) !void {
        const list = self.entry_list;
        try w.writeAll("select count(*) from (");
        switch (source) {
            .run => try w.print("select {s} from temp._zova_ib_run_{x} where rowid >= ?1 order by rowid limit +?2", .{ list, self.tag }),
            .backlog => try self.writePending(w, list, "+?2"),
        }
        try w.writeAll(") where ");
        try self.writeLess(w, "", hi, 0);
    }

    /// Append run rows [?1, ?2) of unchanged rows, and the first ?3 pending
    /// entries, in entry order. `run_only`: no pending entries (no ?3), and
    /// the run rows go in their own order, which is the entry order.
    fn writeAppend(self: *Build, w: *std.Io.Writer, run_only: bool) !void {
        const list = self.entry_list;
        try w.print("insert into main._zova_ib_imp_{x}({s}) select {s} from (select ", .{ self.tag, list, list });
        try self.writeEntryList(w, "r.");
        try w.print(" from temp._zova_ib_run_{x} r where r.rowid >= ?1 and r.rowid < ?2", .{self.tag});
        if (self.options.mutation != .run_unfiltered) {
            try w.print(" and not exists (select 1 from temp._zova_ib_chg_{x} c where ", .{self.tag});
            for (0..self.key.len) |i| try w.print("{s}c.p{d} = r.p{d}", .{ if (i == 0) "" else " and ", i, i });
            try w.writeAll(")");
        }
        if (run_only) return w.writeAll(" order by r.rowid)");
        try w.writeAll(" union all select * from (");
        try self.writePending(w, list, "+?3");
        try w.writeAll(")) order by ");
        try self.writeOrder(w, "");
    }

    /// Mark the first ?1 pending entries appended.
    fn writePop(self: *Build, w: *std.Io.Writer) !void {
        const keys = self.key_list;
        try w.print("update temp._zova_ib_chg_{x} set pending = 0 where ({s}) in (", .{ self.tag, keys });
        try self.writePending(w, keys, "+?1");
        try w.writeAll(")");
    }

    fn writeImposter(self: *Build, w: *std.Io.Writer) !void {
        // Unqualified: while SQLite builds an imposter, a schema name is
        // refused as corruption. It goes to the schema named at
        // SQLITE_TESTCTRL_IMPOSTER.
        try w.print("create table _zova_ib_imp_{x}(", .{self.tag});
        for (self.columns, 0..) |col, i| {
            try w.print("e{d}{s}", .{ i, col.affinity.decl() });
            try self.writeColl(w, i);
            try w.writeAll(", ");
        }
        try w.writeAll("primary key(");
        for (self.columns, 0..) |col, i| try w.print("{s}e{d}{s}", .{ if (i == 0) "" else ", ", i, if (col.desc) " DESC" else "" });
        try w.writeAll(")) without rowid");
    }
};

// ------------------------------------------------------------- imposter

/// Make the index b-tree writable as `main._zova_ib_imp_<tag>`: a WITHOUT
/// ROWID table whose key is the whole entry, with the index's collations
/// and directions (SQLITE_TESTCTRL_IMPOSTER; in memory only).
fn setImposter(db: *sqlite.Database, build: *Build, root: c_int, active: *bool) Error!void {
    const sql = try build.render(Build.writeImposter, .{});
    defer build.allocator.free(sql);
    active.* = true;
    _ = c.sqlite3_test_control(c.SQLITE_TESTCTRL_IMPOSTER, db.handle, "main", @as(c_int, 1), root);
    const rc = c.sqlite3_exec(db.handle, sql.ptr, null, null, null);
    _ = c.sqlite3_test_control(c.SQLITE_TESTCTRL_IMPOSTER, db.handle, "main", @as(c_int, 0), @as(c_int, 0));
    if (rc != c.SQLITE_OK) return error.SqliteError;
}

/// Drop the imposter: reset the connection's parsed schema.
fn resetImposter(db: *sqlite.Database) void {
    _ = c.sqlite3_test_control(c.SQLITE_TESTCTRL_IMPOSTER, db.handle, "main", @as(c_int, 0), @as(c_int, 1));
}

// ------------------------------------------------------------- catalog

/// Create the build state table if it is absent; refuse one that is not
/// exactly it.
fn ensureBuildsTable(db: *sqlite.Database, mutation: Mutation) Error!void {
    var stmt = try db.prepare("select sql from main.sqlite_schema where type = 'table' and name = '_zova_index_builds'");
    defer stmt.deinit();
    if (try stmt.step() == .row) {
        if (mutation != .builds_table_unchecked and !schemaSqlEqual(stmt.columnText(0), builds_schema_sql)) return error.Corrupt;
        return;
    }
    try db.exec("create table main." ++ builds_schema_sql["create table ".len..]);
}

/// Whether a stale build row of `name` (a failed build whose index is
/// gone) owns the tracking `id`, which is still the table's.
fn staleOwner(db: *sqlite.Database, name: []const u8, id: tracking.Id) Error!bool {
    var stmt = db.prepare("select owns_tracking from main._zova_index_builds where name = ?1 and tracking_id = ?2") catch |err| switch (err) {
        // No build state yet.
        error.SqliteError => return false,
        else => return err,
    };
    defer stmt.deinit();
    try stmt.bindText(1, name);
    try stmt.bindInt64(2, id);
    return try stmt.step() == .row and stmt.columnInt64(0) == 1;
}

/// A build's `_zova_index_builds` row, for `resumeBuild`.
const BuildRow = struct {
    table_name: []u8,
    tracking_id: tracking.Id,
    owns_tracking: bool,
    finishing: bool,
    target_sql: []u8,

    fn read(allocator: std.mem.Allocator, db: *sqlite.Database, name: []const u8) Error!?BuildRow {
        var stmt = db.prepare("select table_name, tracking_id, owns_tracking, phase = 'finishing', target_sql from main._zova_index_builds where name = ?1") catch |err| switch (err) {
            // No build state yet.
            error.SqliteError => return null,
            else => return err,
        };
        defer stmt.deinit();
        try stmt.bindText(1, name);
        if (try stmt.step() != .row) return null;
        const table_name = try allocator.dupe(u8, stmt.columnText(0));
        errdefer allocator.free(table_name);
        return .{
            .table_name = table_name,
            .tracking_id = stmt.columnInt64(1),
            .owns_tracking = stmt.columnInt64(2) == 1,
            .finishing = stmt.columnInt64(3) == 1,
            .target_sql = try allocator.dupe(u8, stmt.columnText(4)),
        };
    }

    fn deinit(r: *BuildRow, allocator: std.mem.Allocator) void {
        allocator.free(r.table_name);
        allocator.free(r.target_sql);
    }
};

/// Where a build stands, from its durable state alone (#419, D5): its
/// `_zova_index_builds` row and the index's stored statement, which any
/// handle or process can read. The run's length is not stored, so there
/// is no fraction; `Build.stats` has the in-process progress.
pub const BuildState = enum {
    /// A partial index: the coverage is the bound reached. `resumeBuild`
    /// continues it.
    incomplete,
    /// A unique build whose coverage is complete and whose uniqueness is
    /// still to validate: `resumeBuild` runs the checks.
    awaiting_validation,
    /// The index is complete and declared with its target statement; the
    /// build's consumer, owned tracking and row are left to remove
    /// (`resumeBuild` does).
    declared,
    /// A cancellation past its first transaction: the index holds the
    /// entries below its coverage. `cancelBuild` continues it.
    cancel_interrupted,
    /// No index of the build's name: a failed start, a dropped index or a
    /// committed cancellation drop. `cancelBuild` removes what is left.
    index_missing,
    /// The index's statement or the table is not the build's: `resumeBuild`
    /// and `cancelBuild` refuse it with `IndexChanged`.
    index_changed,
};

pub const BuildStatus = struct {
    name: []u8,
    table: []u8,
    /// The CREATE INDEX statement the build declares at the end.
    target_sql: []u8,
    /// The index's stored statement (its coverage while incomplete), or
    /// null when there is no index of the name.
    index_sql: ?[]u8,
    unique: bool,
    state: BuildState,
    /// Batches committed, over every execution.
    batches: i64,

    pub fn deinit(self: *BuildStatus, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.table);
        allocator.free(self.target_sql);
        if (self.index_sql) |t| allocator.free(t);
    }
};

/// The durable status of the build of index `name`, or null if there is
/// none. Read in one transaction: the caller's, or a read of its own.
pub fn describe(allocator: std.mem.Allocator, db: *sqlite.Database, name: []const u8) Error!?BuildStatus {
    var scope = try StatusRead.begin(db);
    defer scope.end();
    return describeIn(allocator, db, name);
}

/// A status read: one transaction (the caller's, or a read of its own),
/// with temp writes allowed. Recognizing a coverage needs the table's
/// layout, which `readLayout` reads from a temp copy of the table; a
/// read-only handle is `query_only`, and its main stays read-only by its
/// open flags.
const StatusRead = struct {
    db: *sqlite.Database,
    own: bool,
    query_only: bool,

    fn begin(db: *sqlite.Database) Error!StatusRead {
        const query_only = blk: {
            var stmt = try db.prepare("pragma query_only");
            defer stmt.deinit();
            break :blk try stmt.step() == .row and stmt.columnInt64(0) != 0;
        };
        if (query_only) try db.setQueryOnly(false);
        errdefer if (query_only) db.setQueryOnly(true) catch {};
        const own = c.sqlite3_get_autocommit(db.handle) != 0;
        if (own) try db.beginDeclared(Footprint.readOf(0));
        return .{ .db = db, .own = own, .query_only = query_only };
    }

    // badbox-ignore zig/swallowed-commit-error: a read transaction, nothing was written
    fn end(self: *StatusRead) void {
        if (self.own) self.db.commit() catch self.db.rollback() catch {};
        if (self.query_only) self.db.setQueryOnly(true) catch {};
    }
};

/// The durable status of every build, by name. The caller frees each
/// entry and the slice.
pub fn describeAll(allocator: std.mem.Allocator, db: *sqlite.Database) Error![]BuildStatus {
    var scope = try StatusRead.begin(db);
    defer scope.end();
    var list: std.ArrayList(BuildStatus) = .empty;
    errdefer {
        for (list.items) |*st| st.deinit(allocator);
        list.deinit(allocator);
    }
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    {
        var stmt = db.prepare("select name from main._zova_index_builds order by name") catch |err| switch (err) {
            // No build state yet.
            error.SqliteError => return list.toOwnedSlice(allocator),
            else => return err,
        };
        defer stmt.deinit();
        while (try stmt.step() == .row) {
            const n = try allocator.dupe(u8, stmt.columnText(0));
            names.append(allocator, n) catch |err| {
                allocator.free(n);
                return err;
            };
        }
    }
    try list.ensureTotalCapacity(allocator, names.items.len);
    for (names.items) |n| {
        if (try describeIn(allocator, db, n)) |st| list.appendAssumeCapacity(st);
    }
    return list.toOwnedSlice(allocator);
}

fn describeIn(allocator: std.mem.Allocator, db: *sqlite.Database, name: []const u8) Error!?BuildStatus {
    var row = (try BuildRow.read(allocator, db, name)) orelse return null;
    defer row.deinit(allocator);
    const batches = blk: {
        var stmt = try db.prepare("select batches from main._zova_index_builds where name = ?1");
        defer stmt.deinit();
        try stmt.bindText(1, name);
        break :blk if (try stmt.step() == .row) stmt.columnInt64(0) else 0;
    };
    var parsed = try parseCreateIndex(allocator, row.target_sql);
    defer parsed.deinit(allocator);
    const index_sql: ?[]u8 = if (try nameType(db, parsed.name) == .index) try indexSql(allocator, db, parsed.name) else null;
    errdefer if (index_sql) |t| allocator.free(t);
    const state: BuildState = if (index_sql) |stored| try classify(allocator, db, &parsed, &row, stored) else .index_missing;
    const own_name = try allocator.dupe(u8, name);
    errdefer allocator.free(own_name);
    const table = try allocator.dupe(u8, row.table_name);
    errdefer allocator.free(table);
    return .{
        .name = own_name,
        .table = table,
        .target_sql = try allocator.dupe(u8, row.target_sql),
        .index_sql = index_sql,
        .unique = parsed.unique,
        .state = state,
        .batches = batches,
    };
}

/// The stored statement of the index `name` on any table.
fn indexSql(allocator: std.mem.Allocator, db: *sqlite.Database, name: []const u8) Error!?[]u8 {
    var stmt = try db.prepare("select sql from main.sqlite_schema where type = 'index' and name = ?1 collate nocase");
    defer stmt.deinit();
    try stmt.bindText(1, name);
    if (try stmt.step() != .row or stmt.columnType(0) == .null) return null;
    return try allocator.dupe(u8, stmt.columnText(0));
}

/// The state of a build whose index exists, as `resumeBuild` and
/// `cancelBuild` recognize it: the statement must be the target, the
/// complete coverage (unique builds) or a coverage whose bound renders it
/// again byte for byte.
fn classify(allocator: std.mem.Allocator, db: *sqlite.Database, p: *const Parsed, row: *const BuildRow, stored: []const u8) Error!BuildState {
    const mutation: Mutation = if (builtin.is_test) test_mutation else .none;
    if (!row.finishing and mutation == .status_ignores_coverage) return .incomplete;
    // A reader of the layout only: no tracker, no build is run.
    const self = try Build.create(allocator, db, undefined, .{ .mutation = mutation });
    defer {
        self.freeFields();
        allocator.destroy(self);
    }
    try self.setStatement(p);
    const table_sql = self.loadTable(p, row) catch |err| switch (err) {
        error.IndexChanged => return .index_changed,
        else => return err,
    };
    defer allocator.free(table_sql);
    self.readLayout(p, table_sql) catch |err| switch (err) {
        error.IndexChanged, error.InvalidArgument => return .index_changed,
        else => return err,
    };
    if (row.finishing and std.mem.eql(u8, stored, self.target_sql)) return .declared;
    if (!row.finishing and self.unique and std.mem.eql(u8, stored, self.full_sql)) return .awaiting_validation;
    if (std.mem.eql(u8, stored, self.full_sql) or std.mem.eql(u8, stored, self.target_sql)) return .index_changed;
    self.bound = self.readBound(stored, true) catch |err| switch (err) {
        error.IndexChanged => return .index_changed,
        else => return err,
    };
    return if (row.finishing) .cancel_interrupted else .incomplete;
}

/// The stored statement of index `name` on `table`, if there is one.
fn indexStatement(allocator: std.mem.Allocator, db: *sqlite.Database, name: []const u8, table: []const u8) Error!?[]u8 {
    var stmt = try db.prepare("select sql from main.sqlite_schema where type = 'index' and name = ?1 and tbl_name = ?2");
    defer stmt.deinit();
    try stmt.bindText(1, name);
    try stmt.bindText(2, table);
    if (try stmt.step() != .row or stmt.columnType(0) == .null) return null;
    return try allocator.dupe(u8, stmt.columnText(0));
}

/// The end of the SQL literal at `start` in `text`, as the build writes
/// them (`writeLiterals`): one token, a signed number, or
/// `cast(x'..' as text)`. `IndexChanged` if there is none.
fn literalEnd(allocator: std.mem.Allocator, text: []const u8, start: usize) Error!usize {
    const toks = lex(allocator, text[start..]) catch |err| return if (err == error.OutOfMemory) err else error.IndexChanged;
    defer allocator.free(toks);
    if (toks.len == 0) return error.IndexChanged;
    const rest = text[start..];
    const first = rest[toks[0].start..toks[0].end];
    if (toks[0].kind == .word and std.ascii.eqlIgnoreCase(first, "cast")) {
        var depth: usize = 0;
        for (toks[1..]) |t| switch (t.kind) {
            .lp => depth += 1,
            .rp => {
                if (depth <= 1) return start + t.end;
                depth -= 1;
            },
            else => {},
        };
        return error.IndexChanged;
    }
    if (toks[0].kind == .other and (std.mem.eql(u8, first, "-") or std.mem.eql(u8, first, "+"))) {
        if (toks.len < 2) return error.IndexChanged;
        return start + toks[1].end;
    }
    return start + toks[0].end;
}

const TableRow = struct { name: []u8, sql: []u8 };

fn tableRow(allocator: std.mem.Allocator, db: *sqlite.Database, name: []const u8) Error!?TableRow {
    var stmt = try db.prepare("select name, sql from main.sqlite_schema where type = 'table' and name = ?1 collate nocase");
    defer stmt.deinit();
    try stmt.bindText(1, name);
    if (try stmt.step() != .row or stmt.columnType(1) == .null) return null;
    const n = try allocator.dupe(u8, stmt.columnText(0));
    errdefer allocator.free(n);
    return .{ .name = n, .sql = try allocator.dupe(u8, stmt.columnText(1)) };
}

/// The table of `p`, which must be in main: Zova 2.0 builds indexes on
/// main's tables only (#476). `InvalidArgument` for an index named in
/// another schema or a table found only outside main (a bound store, an
/// attached or temp database), before anything is written; null if there
/// is no such table.
fn mainTable(allocator: std.mem.Allocator, db: *sqlite.Database, p: *const Parsed, mutation: Mutation) Error!?TableRow {
    if (p.schema) |s| if (mutation != .any_schema and !std.ascii.eqlIgnoreCase(s, "main")) return error.InvalidArgument;
    if (try tableRow(allocator, db, p.table)) |t| return t;
    var stmt = try db.prepare("select schema from pragma_table_list where name = ?1 collate nocase and schema <> 'main' order by schema = 'temp' desc limit 1");
    defer stmt.deinit();
    try stmt.bindText(1, p.table);
    if (try stmt.step() != .row) return null;
    if (mutation != .non_main_allowed) return error.InvalidArgument;
    // The mutant takes that schema's table.
    var buf: [512]u8 = undefined;
    var other = try db.prepare(std.fmt.bufPrintSentinel(&buf, "select name, sql from \"{s}\".sqlite_schema where type = 'table' and name = ?1 collate nocase", .{stmt.columnText(0)}, 0) catch return error.InvalidArgument);
    defer other.deinit();
    try other.bindText(1, p.table);
    if (try other.step() != .row or other.columnType(1) == .null) return null;
    const n = try allocator.dupe(u8, other.columnText(0));
    errdefer allocator.free(n);
    return .{ .name = n, .sql = try allocator.dupe(u8, other.columnText(1)) };
}

const ObjectKind = enum { index, other };

fn nameType(db: *sqlite.Database, name: []const u8) Error!?ObjectKind {
    var stmt = try db.prepare("select type from main.sqlite_schema where name = ?1 collate nocase");
    defer stmt.deinit();
    try stmt.bindText(1, name);
    if (try stmt.step() != .row) return null;
    return if (std.mem.eql(u8, stmt.columnText(0), "index")) .index else .other;
}

/// A name for the rowid that no column of `temp.table` shadows.
fn rowidAlias(db: *sqlite.Database, table: []const u8) Error!?[]const u8 {
    for ([_][]const u8{ "rowid", "_rowid_", "oid" }) |alias| {
        var stmt = try db.prepare("select count(*) from pragma_table_xinfo(?1, 'temp') where name = ?2 collate nocase");
        defer stmt.deinit();
        try stmt.bindText(1, table);
        try stmt.bindText(2, alias);
        if (try stmt.step() != .row) return error.SqliteError;
        if (stmt.columnInt64(0) == 0) return alias;
    }
    return null;
}

fn freeColumns(allocator: std.mem.Allocator, columns: []Column) void {
    for (columns) |col| {
        allocator.free(col.expr);
        allocator.free(col.coll);
    }
    allocator.free(columns);
}

fn freeColumnList(allocator: std.mem.Allocator, list: *std.ArrayList(Column)) void {
    for (list.items) |col| {
        allocator.free(col.expr);
        allocator.free(col.coll);
    }
    list.deinit(allocator);
}

fn freeLiterals(allocator: std.mem.Allocator, literals: [][]u8) void {
    for (literals) |s| allocator.free(s);
    allocator.free(literals);
}

fn writeIdent(w: *std.Io.Writer, name: []const u8) !void {
    try w.writeByte('"');
    for (name) |ch| {
        if (ch == '"') try w.writeByte('"');
        try w.writeByte(ch);
    }
    try w.writeByte('"');
}

/// A text literal (names hold no NUL: they come from the catalog).
fn writeLiteral(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('\'');
    for (text) |ch| {
        if (ch == '\'') try w.writeByte('\'');
        try w.writeByte(ch);
    }
    try w.writeByte('\'');
}

fn quoteIdent(allocator: std.mem.Allocator, name: []const u8) Error![]u8 {
    var w: std.Io.Writer.Allocating = .init(allocator);
    defer w.deinit();
    writeIdent(&w.writer, name) catch return error.OutOfMemory;
    return w.toOwnedSlice() catch return error.OutOfMemory;
}

fn writeLayoutIndexSql(w: *std.Io.Writer, p: *const Parsed, table: []const u8) !void {
    try w.print("CREATE INDEX temp.{s} ON ", .{p.name_token});
    try writeIdent(w, table);
    try w.writeAll(p.list_and_rest);
}

/// The build's lock waits: a try every 100 µs until the connection's busy
/// timeout. SQLite's default handler sleeps 1 ms, rising to 100 ms, between
/// tries, so a build waiting behind writers that commit back to back almost
/// never finds the write lock free. Writers that keep the lock busy all the
/// time starve a build either way. Each build call installs it and restores
/// the busy timeout (`pragma busy_timeout`) before returning, so a custom
/// busy handler (`sqlite3_busy_handler`) does not survive a build call. Not
/// on a CWAL set, which waits in its own way (its polls up to the set's
/// busy timeout).
const ShortPoll = struct {
    const poll_ns = 100 * std.time.ns_per_us;

    db: *sqlite.Database,
    timeout_ns: u64,
    first_ns: u64 = 0,
    mutation: Mutation,
    installed: bool = false,

    fn install(p: *ShortPoll, db: *sqlite.Database, mutation: Mutation) Error!void {
        p.* = .{ .db = db, .timeout_ns = 0, .mutation = mutation };
        if (mutation == .busy_default or db.coordinator() != null) return;
        var stmt = try db.prepare("pragma busy_timeout");
        defer stmt.deinit();
        if (try stmt.step() != .row) return error.Misuse;
        p.timeout_ns = @as(u64, @intCast(@max(stmt.columnInt64(0), 0))) * std.time.ns_per_ms;
        _ = c.sqlite3_busy_handler(db.handle, wait, p);
        p.installed = true;
    }

    fn restore(p: *ShortPoll) void {
        if (!p.installed) return;
        const ms = if (p.mutation == .busy_timeout_lost) 0 else p.timeout_ns / std.time.ns_per_ms;
        _ = c.sqlite3_busy_timeout(p.db.handle, @intCast(ms));
    }

    fn wait(context: ?*anyopaque, count: c_int) callconv(.c) c_int {
        const p: *ShortPoll = @ptrCast(@alignCast(context.?));
        const now = monotonicNs();
        if (count == 0) p.first_ns = now;
        if (p.mutation != .busy_no_deadline and now - p.first_ns >= p.timeout_ns) return 0;
        sleepNs(poll_ns);
        return 1;
    }
};

fn sleepNs(ns: u64) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Clock.Duration.sleep(.{ .raw = .fromNanoseconds(@intCast(ns)), .clock = .awake }, io) catch {};
}

fn monotonicNs() u64 {
    const ts = std.Io.Clock.now(.awake, std.Io.Threaded.global_single_threaded.io());
    return @intCast(ts.nanoseconds);
}

// --------------------------------------------------------------- parsing

/// A CREATE INDEX statement, split along SQLite's grammar:
/// CREATE [UNIQUE] INDEX [IF NOT EXISTS] [schema.]name ON table
/// ( item [, item]... ) [WHERE expr] [;]
pub const Parsed = struct {
    unique: bool,
    if_not_exists: bool,
    /// Dequoted names (owned).
    schema: ?[]u8,
    name: []u8,
    table: []u8,
    /// Slices of the statement: the index name token as written; from it
    /// through the list's closing parenthesis (`head`) and through the last
    /// token (`full`), which SQLite stores after `CREATE INDEX `; from the
    /// list's opening parenthesis through the last token.
    name_token: []const u8,
    head: []const u8,
    full: []const u8,
    list_and_rest: []const u8,
    /// The list items without a trailing ASC or DESC (owned slice of
    /// slices).
    items: [][]const u8,
    where: ?[]const u8,

    pub fn deinit(p: *Parsed, allocator: std.mem.Allocator) void {
        if (p.schema) |s| allocator.free(s);
        allocator.free(p.name);
        allocator.free(p.table);
        allocator.free(p.items);
    }
};

const Kind = enum { word, quoted, string, number, lp, rp, comma, dot, semi, other };
const Token = struct { kind: Kind, start: usize, end: usize };

extern fn zova_sql_token(z: [*:0]const u8, token_class: *c_int) c_int;

/// SQLite's tokens, without spaces and comments, from SQLite's own
/// tokenizer (`zova_sql_token` in the wrapper TU).
fn lex(allocator: std.mem.Allocator, sql: []const u8) Error![]Token {
    if (!mutated(.parse_allows_nul) and std.mem.indexOfScalar(u8, sql, 0) != null) return error.InvalidArgument;
    const z = try allocator.dupeSentinel(u8, sql, 0);
    defer allocator.free(z);
    var list: std.ArrayList(Token) = .empty;
    errdefer list.deinit(allocator);
    var i: usize = 0;
    while (i < sql.len) {
        var class: c_int = 0;
        const n: usize = @intCast(zova_sql_token(z[i..].ptr, &class));
        if (n == 0) break;
        const kind: Kind = switch (class) {
            1 => {
                i += n;
                continue;
            },
            2 => switch (sql[i]) {
                '"', '[', '`' => .quoted,
                else => .word,
            },
            3 => .string,
            4 => .number,
            5 => .lp,
            6 => .rp,
            7 => .comma,
            8 => .dot,
            9 => .semi,
            12 => .other,
            // Parameters have no place in a schema statement; an illegal
            // token is a syntax error.
            else => if (mutated(.parse_allows_any_token)) .other else return error.InvalidArgument,
        };
        try list.append(allocator, .{ .kind = kind, .start = i, .end = i + n });
        i += n;
    }
    return list.toOwnedSlice(allocator);
}

fn dequote(allocator: std.mem.Allocator, text: []const u8, kind: Kind) Error![]u8 {
    if (kind == .word) return allocator.dupe(u8, text);
    const open = text[0];
    const close: u8 = if (open == '[') ']' else open;
    const inner = text[1 .. text.len - 1];
    if (open == '[') return allocator.dupe(u8, inner);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        try out.append(allocator, inner[i]);
        if (inner[i] == close) i += 1;
    }
    return out.toOwnedSlice(allocator);
}

pub fn parseCreateIndex(allocator: std.mem.Allocator, sql: []const u8) Error!Parsed {
    const toks = try lex(allocator, sql);
    defer allocator.free(toks);
    var i: usize = 0;
    const T = struct {
        fn word(s: []const u8, t: []const Token, at: usize, kw: []const u8) bool {
            return at < t.len and t[at].kind == .word and std.ascii.eqlIgnoreCase(s[t[at].start..t[at].end], kw);
        }
        fn isName(t: []const Token, at: usize) bool {
            return at < t.len and (t[at].kind == .word or t[at].kind == .quoted or t[at].kind == .string);
        }
    };
    if (!mutated(.parse_no_create) and !T.word(sql, toks, i, "create")) return error.InvalidArgument;
    i += 1;
    const unique = T.word(sql, toks, i, "unique");
    if (unique) i += 1;
    if (!mutated(.parse_no_index_keyword) and !T.word(sql, toks, i, "index")) return error.InvalidArgument;
    i += 1;
    var if_not_exists = false;
    if (T.word(sql, toks, i, "if")) {
        if (!mutated(.parse_no_if_not_exists) and (!T.word(sql, toks, i + 1, "not") or !T.word(sql, toks, i + 2, "exists"))) return error.InvalidArgument;
        if_not_exists = true;
        i += 3;
    }
    if (!mutated(.parse_no_name_check) and !T.isName(toks, i)) return error.InvalidArgument;
    var schema_tok: ?Token = null;
    var name_tok = toks[i];
    i += 1;
    if (i < toks.len and toks[i].kind == .dot) {
        if (!mutated(.parse_no_dotted_name_check) and !T.isName(toks, i + 1)) return error.InvalidArgument;
        schema_tok = name_tok;
        name_tok = toks[i + 1];
        i += 2;
    }
    if (!mutated(.parse_no_on) and !T.word(sql, toks, i, "on")) return error.InvalidArgument;
    i += 1;
    if (!mutated(.parse_no_table_name_check) and !T.isName(toks, i)) return error.InvalidArgument;
    const table_tok = toks[i];
    i += 1;
    if (!mutated(.parse_no_list_open) and (i >= toks.len or toks[i].kind != .lp)) return error.InvalidArgument;
    const lp = i;
    i += 1;

    var items: std.ArrayList([]const u8) = .empty;
    errdefer items.deinit(allocator);
    var depth: usize = 1;
    var item_start = i;
    var rp: usize = 0;
    while (i < toks.len) : (i += 1) {
        switch (toks[i].kind) {
            .lp => depth += 1,
            .rp, .comma => {
                if (toks[i].kind == .rp) depth -= 1;
                if (depth == 0 or (depth == 1 and toks[i].kind == .comma)) {
                    var end = i;
                    if (end > item_start and (T.word(sql, toks, end - 1, "asc") or T.word(sql, toks, end - 1, "desc"))) end -= 1;
                    if (!mutated(.parse_allows_empty_item) and end <= item_start) return error.InvalidArgument;
                    try items.append(allocator, sql[toks[item_start].start..toks[end - 1].end]);
                    item_start = i + 1;
                    if (depth == 0) {
                        rp = i;
                        break;
                    }
                }
            },
            .semi => if (!mutated(.parse_allows_semicolon_in_list)) return error.InvalidArgument,
            else => {},
        }
    }
    if (rp == 0) {
        if (!mutated(.parse_allows_unclosed_list)) return error.InvalidArgument;
        rp = toks.len - 1;
    }
    i = rp + 1;
    var where: ?[]const u8 = null;
    var last = rp;
    if (T.word(sql, toks, i, "where")) {
        const w_start = i + 1;
        i += 1;
        while (i < toks.len and toks[i].kind != .semi) i += 1;
        if (i == w_start) {
            if (!mutated(.parse_allows_empty_where)) return error.InvalidArgument;
        } else {
            last = i - 1;
            where = sql[toks[w_start].start..toks[last].end];
        }
    }
    // SQLite stores the text through the statement's end: up to its
    // semicolon, or the end of the input, spaces and comments included.
    var end = sql.len;
    if (i < toks.len) {
        if (!mutated(.parse_allows_trailing) and (toks[i].kind != .semi or i + 1 != toks.len)) return error.InvalidArgument;
        end = toks[i].start;
    }

    const name = try dequote(allocator, sql[name_tok.start..name_tok.end], name_tok.kind);
    errdefer allocator.free(name);
    const table = try dequote(allocator, sql[table_tok.start..table_tok.end], table_tok.kind);
    errdefer allocator.free(table);
    const schema = if (schema_tok) |t| try dequote(allocator, sql[t.start..t.end], t.kind) else null;
    errdefer if (schema) |s| allocator.free(s);
    return .{
        .unique = unique,
        .if_not_exists = if_not_exists,
        .schema = schema,
        .name = name,
        .table = table,
        .name_token = sql[name_tok.start..name_tok.end],
        .head = sql[name_tok.start..toks[rp].end],
        .full = sql[name_tok.start..end],
        .list_and_rest = sql[toks[lp].start..toks[last].end],
        .items = try items.toOwnedSlice(allocator),
        .where = where,
    };
}
