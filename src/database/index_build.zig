//! Online index builds' public surface on `zova.Database` (#419,
//! docs/online-index.md): the build handle, its options and progress, and
//! error mapping. The engine is `online_index.zig`.

const builtin = @import("builtin");
const std = @import("std");
const change_tracking = @import("../change_tracking.zig");
const filesystem = @import("filesystem.zig");
const online_index = @import("../online_index.zig");
const tracking_api = @import("tracking.zig");
const zova_error = @import("../zova_error.zig");

const Error = zova_error.Error;

/// The options a caller may set. The defaults are the ones gate G4
/// qualified (#412); the batch sizes adapt internally.
pub const Options = struct {
    /// Target writer exclusion of one batch, in microseconds (above 0).
    batch_budget_us: u32 = (online_index.Options{}).batch_budget_us,
    /// While writers write the table, the share of time (1 to 100 percent)
    /// the build may hold the write lock; 100: no pause between batches.
    max_duty_percent: u8 = (online_index.Options{}).max_duty_percent,
    /// Snapshots one execution may take (at least 1); spent, a step fails
    /// with `IndexBuildExpired` and the build stays resumable.
    max_snapshots: u32 = (online_index.Options{}).max_snapshots,
    /// Budgets of the table's tracking when the build starts it.
    budgets: change_tracking.Budgets = (online_index.Options{}).budgets,

    pub fn engine(self: Options) online_index.Options {
        return .{
            .batch_budget_us = self.batch_budget_us,
            .max_duty_percent = self.max_duty_percent,
            .max_snapshots = self.max_snapshots,
            .budgets = self.budgets,
            // Tests reach the engine's named mutations through the public
            // API; never set outside tests.
            .mutation = if (builtin.is_test) online_index.test_mutation else .none,
        };
    }
};

pub const Violation = online_index.Violation;
pub const State = online_index.BuildState;
pub const Status = online_index.BuildStatus;

/// In-process progress of a build handle. Nothing here is stored: another
/// handle or process sees the durable `Status` only.
pub const Progress = struct {
    pub const Phase = enum {
        /// Batches from the snapshot run and the writers' backlog.
        building,
        /// A unique build validates the complete index.
        validating,
        /// The index is declared; its consumer, owned tracking and row go.
        finishing,
        /// The index's entries go, then the index and the build's state.
        cancelling,
        /// Nothing left: built, or cancelled.
        done,
    };
    phase: Phase,
    unique: bool,
    /// Entries of the current snapshot run appended, and the run's length.
    run_done: u64,
    run_total: u64,
    batches: u64,
    snapshots: u64,
    backlog_entries: u64,
    cancel_entries: u64,
};

/// The engine's errors as public ones.
pub fn mapError(err: online_index.Error) Error {
    return switch (err) {
        error.IndexChanged => error.IndexChanged,
        error.AlreadyExists => error.IndexExists,
        // The snapshot budget; the consumer's own expiry restarts from a
        // snapshot inside the build.
        error.Expired => error.IndexBuildExpired,
        error.ObjectTransactionActive => error.ObjectTransactionActive,
        else => |e| tracking_api.mapError(e),
    };
}

/// A running build: `step` until it returns true. Not safe for concurrent
/// use; between steps the database handle is free for other work. The
/// database outlives it. `deinit` releases it and never cancels: the
/// durable build stays for `resumeIndexBuild` or `cancelIndexBuild`.
pub const IndexBuild = struct {
    allocator: std.mem.Allocator,
    build: *online_index.Build,

    /// One batch, after the pause owed to writers. True when the build is
    /// complete (or cancelled): its index is declared (or gone) and its
    /// state removed. Runs its own transactions: inside the caller's, it
    /// fails with `ObjectTransactionActive` and changes nothing.
    pub fn step(self: *IndexBuild) Error!bool {
        return self.build.step() catch |err| {
            if (err == error.Constraint and self.build.violation != null) refusedDetail();
            return mapError(err);
        };
    }

    /// Step until done.
    pub fn run(self: *IndexBuild) Error!void {
        while (!try self.step()) {}
    }

    /// Switch the build to cancellation; the next steps remove the index
    /// a batch at a time. Writes nothing itself.
    pub fn cancel(self: *IndexBuild) Error!void {
        return self.build.cancel() catch |err| mapError(err);
    }

    pub fn progress(self: *const IndexBuild) Progress {
        const b = self.build;
        const st = b.stats;
        const phase: Progress.Phase = if (b.done) .done else switch (b.phase) {
            .batches => .building,
            .scan, .late => .validating,
            .cleanup => .finishing,
            .cancel => .cancelling,
        };
        const total: u64 = @intCast(@max(b.run_last, 0));
        const done_run: u64 = @min(@as(u64, @intCast(@max(b.run_pos - 1, 0))), total);
        return .{
            .phase = phase,
            .unique = b.unique,
            .run_done = done_run,
            .run_total = total,
            .batches = st.batches,
            .snapshots = st.snapshots,
            .backlog_entries = st.backlog_entries,
            .cancel_entries = st.cancel_entries,
        };
    }

    /// The duplicate key that refused this unique build (`Constraint`
    /// from `step`), or null. Owned by the handle: valid until `deinit`,
    /// and readable after the refusal removed the index and its state.
    pub fn violation(self: *const IndexBuild) ?Violation {
        return self.build.violation;
    }

    /// Release the handle's memory and temp tables. The durable build is
    /// untouched.
    pub fn deinit(self: *IndexBuild) void {
        const a = self.allocator;
        self.build.deinit();
        a.destroy(self);
    }
};

/// Wrap an engine build; on failure the build is released (not cancelled).
pub fn wrap(allocator: std.mem.Allocator, build: *online_index.Build) Error!*IndexBuild {
    const self = allocator.create(IndexBuild) catch |err| {
        build.deinit();
        return err;
    };
    self.* = .{ .allocator = allocator, .build = build };
    return self;
}

/// The message of a unique build's refusal, which no SQLite statement
/// reports.
pub fn refusedDetail() void {
    filesystem.setDetail(error.Constraint, "the unique index build was refused: a key is duplicated; the index and the build's state are removed; the build's violation names the key", .{});
}
