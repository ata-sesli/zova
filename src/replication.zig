//! Replication's public Zig surface (`zova.replication`, #362 and #363; the
//! approved O3 API in notes/zova-2.0-replication-api-proposal.md sections
//! 2.2 and 2.4).
//!
//! The producer (#362) is a blocking loop an application runs in a process
//! of its own: it takes the source history's cuts and writes their
//! envelopes. Commits wake it; commits within the minimum cut interval share
//! one envelope.
//!
//! A standby is a replica set plus its sidecar (docs/replication-format.md,
//! "Standby sidecar"). `Standby` is its only writer: it receives envelopes,
//! makes them durable, and applies them in order. Readers open the standby's
//! main path with the ordinary open calls, read-only; a read-write open is
//! refused with `ReplicationStandby` until `Standby.promote` (#365) turns
//! the standby into an ordinary set.

const std = @import("std");
const cwal_set = @import("database/cwal_set.zig");
const format = @import("replication_format.zig");
const Error = @import("zova_error.zig").Error;
const zova = @import("zova.zig");

const standby = if (cwal_set.available) @import("replication_standby.zig") else struct {};

pub const HistoryId = format.HistoryId;

/// A position in a history: cut `k` of `history_id`. `k` 0 is the start of
/// the history.
pub const Position = struct {
    history_id: HistoryId,
    k: u64,
};

pub const Positions = struct {
    /// Every envelope through here is durable in the standby's store.
    received: Position,
    /// Every envelope through here is applied.
    applied: Position,
};

pub const Producer = struct {
    db: zova.Database,
    /// The descriptor that holds the set's producer lease.
    lease: c_int,
    /// This run's minimum cut interval; 0: the set's.
    min_cut_interval_ms: u32,
    /// 1 once `stop` was called.
    stopping: u32 = 0,

    pub const Options = struct {
        /// The minimum time between cuts for this producer, overriding the
        /// set's `min_cut_interval_ms`. 0: the set's value.
        min_cut_interval_ms: u32 = 0,
    };

    /// How long an idle producer sleeps before it checks the history again
    /// without a wake-up.
    const idle_check_ns: u64 = std.time.ns_per_s;

    /// Open the replication-enabled set at `path` as its producer: a
    /// read-write handle of its own, plus the set's producer lease. `Busy`
    /// while another producer holds the lease; the lease of a producer
    /// that died is free again. `Misuse` on a set without replication.
    /// The handle keeps the set open, so enabling or disabling replication
    /// waits for `close`. Do not move the value while `run` runs.
    pub fn open(path: [:0]const u8, options: Options) Error!Producer {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        var db = try zova.Database.open(path);
        errdefer db.deinit();
        const conn = db.cwal_conn orelse return error.Misuse;
        const lease = try cwal_set.takeProducerLease(conn);
        return .{ .db = db, .lease = lease, .min_cut_interval_ms = options.min_cut_interval_ms };
    }

    /// Take cuts until `stop`: after each commit, once the minimum cut
    /// interval since the last cut has passed, cut every commit not cut
    /// yet into one envelope. Returns after `stop`, or with the error that
    /// ended it: `ReplicationHistoryInvalidated` or
    /// `ReplicationHistoryDiscontinuity` once the history is invalidated
    /// (until `remintHistory`), or the error of a failed cut. A `Busy` cut
    /// is retried.
    pub fn run(self: *Producer) Error!void {
        if (!cwal_set.available) unreachable;
        const conn = self.db.cwal_conn.?;
        var last_cut: ?u64 = null;
        while (@atomicLoad(u32, &self.stopping, .seq_cst) == 0) {
            // Before the status: a commit after this read wakes the wait.
            const seen = cwal_set.commitSeq(conn);
            const st = (try cwal_set.replicationStatus(conn)) orelse return error.Misuse;
            if (st.invalidation) |inval| return if (inval.reason == .discontinuity) error.ReplicationHistoryDiscontinuity else error.ReplicationHistoryInvalidated;
            const interval_ms = if (self.min_cut_interval_ms != 0) self.min_cut_interval_ms else if (st.min_cut_interval_ms != 0) st.min_cut_interval_ms else zova.Database.default_min_cut_interval_ms;
            const interval_ns = @as(u64, interval_ms) * std.time.ns_per_ms;
            if (st.copy_lag_bytes == 0 and st.retained_bytes == 0) {
                cwal_set.waitCommit(conn, seen, idle_check_ns, interval_ns);
                continue;
            }
            if (last_cut) |at| {
                const since = monotonicNs() -| at;
                if (since < interval_ns) {
                    self.sleep(interval_ns - since);
                    continue;
                }
            }
            _ = cwal_set.replicationCut(conn) catch |err| switch (err) {
                error.Busy => {
                    self.sleep(interval_ns);
                    continue;
                },
                else => return err,
            };
            last_cut = monotonicNs();
        }
    }

    /// Make `run` return. Safe from another thread, and before `run`.
    pub fn stop(self: *Producer) void {
        if (!cwal_set.available) return;
        @atomicStore(u32, &self.stopping, 1, .seq_cst);
        cwal_set.wakeWord(&self.stopping);
        if (self.db.cwal_conn) |conn| cwal_set.wakeCommitWaiters(conn);
    }

    /// Give the lease back and close the handle. Not while `run` runs.
    pub fn close(self: *Producer) void {
        if (cwal_set.available) cwal_set.releaseProducerLease(self.lease);
        self.db.deinit();
        self.* = undefined;
    }

    /// Sleep `ns`, or until `stop`.
    fn sleep(self: *Producer, ns: u64) void {
        cwal_set.waitWord(&self.stopping, 0, ns);
    }

    fn monotonicNs() u64 {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    }
};

pub const Standby = struct {
    applier: if (cwal_set.available) standby.Applier else void,

    /// Create a standby at `path` from a bootstrap directory: `position`
    /// (the history, `k` and the cut) and `<slot>.zova` for each member at
    /// that cut, main's being `0.zova`. `path`, its `-wal` and `-shm`, and
    /// `<path>-standby` must not exist (`DestinationExists`). A crash during
    /// the creation leaves a standby that `open` refuses with
    /// `ReplicationNeedsBootstrap`; delete `path` and `<path>-standby`, then
    /// create it again.
    pub fn create(path: []const u8, bootstrap_dir: []const u8) Error!void {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        standby.create(path, bootstrap_dir) catch |err| return mapError(err);
    }

    /// Open the standby at `path` and recover it: replica recovery, then
    /// the redo of every received envelope after the applied position. One
    /// handle per standby (`Busy`). A missing or invalid sidecar is
    /// `ReplicationNeedsBootstrap`.
    pub fn open(allocator: std.mem.Allocator, path: []const u8) Error!Standby {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        return .{ .applier = standby.Applier.open(allocator, path, .{}) catch |err| return mapError(err) };
    }

    pub fn close(self: *Standby) void {
        if (cwal_set.available) self.applier.close();
        self.* = undefined;
    }

    /// Make envelope `bytes` durable and advance `received`. Envelopes must
    /// arrive in order: a gap is `ReplicationEnvelopeOutOfOrder`, another
    /// history `ReplicationHistoryMismatch`, invalid bytes or an envelope
    /// that does not continue the received cut `ReplicationFormatCorrupt`.
    /// A repeat of a received envelope changes nothing. After an error
    /// other than these, close the handle and open the standby again.
    pub fn receive(self: *Standby, bytes: []const u8) Error!void {
        if (!cwal_set.available) unreachable;
        _ = self.applier.receive(bytes) catch |err| return mapError(err);
    }

    /// Apply up to `max_envelopes` received envelopes in order, each
    /// atomically; 0 applies every received envelope. Returns how many it
    /// applied. After an error, close the handle and open the standby
    /// again, which redoes what the failed apply left.
    pub fn apply(self: *Standby, max_envelopes: usize) Error!usize {
        if (!cwal_set.available) unreachable;
        return self.applier.apply(max_envelopes) catch |err| return mapError(err);
    }

    /// Promote the standby (#365): apply every received envelope, then
    /// turn it into an ordinary set that opens read-write at `path`. Its
    /// bound stores become the standby's own files, in `<path>-stores/`
    /// (`<path>-standby` is renamed). Closes the handle, also on an error.
    /// Returns the promoted cut: the position, in the history the standby
    /// followed, whose contents the set has (`positions().applied` after
    /// the final apply).
    ///
    /// The promoted set does not replicate: it does not continue the
    /// standby's history, and promotion mints none. To replicate again,
    /// call `Database.enableReplication` on it, which mints a new history.
    ///
    /// `Busy` while a reader has the standby open; nothing changes then.
    /// `DestinationExists` if `<path>-stores` exists. Promotion fences the
    /// standby before it changes the set: from then on `receive` and
    /// `apply` fail with `Misuse` and readers with `Busy`. After a crash or
    /// an error, `open` the standby and `promote` again; if `open` finds
    /// no standby (`ReplicationNeedsBootstrap`), the set at `path` is
    /// already promoted.
    pub fn promote(self: *Standby) Error!Position {
        if (!cwal_set.available) unreachable;
        defer self.close();
        const promoted = self.applier.promote() catch |err| return mapError(err);
        return .{ .history_id = promoted.history_id, .k = promoted.k };
    }

    pub fn positions(self: *const Standby) Positions {
        if (!cwal_set.available) unreachable;
        const received = self.applier.receivedPosition();
        const applied = self.applier.appliedPosition();
        return .{
            .received = .{ .history_id = received.history_id, .k = received.k },
            .applied = .{ .history_id = applied.history_id, .k = applied.k },
        };
    }
};

fn mapError(err: anyerror) Error {
    return switch (err) {
        error.ReplicationNeedsBootstrap => error.ReplicationNeedsBootstrap,
        error.ReplicationHistoryMismatch => error.ReplicationHistoryMismatch,
        error.ReplicationEnvelopeOutOfOrder => error.ReplicationEnvelopeOutOfOrder,
        error.ReplicationFormatCorrupt => error.ReplicationFormatCorrupt,
        error.UnsupportedZovaVersion => error.UnsupportedZovaVersion,
        error.DestinationExists => error.DestinationExists,
        error.NoMemory => error.NoMemory,
        error.Broken, error.Fenced => error.CommitSetBroken,
        error.ProtocolViolation => error.CommitSetNeedsRepair,
        error.MemberOwned => error.MemberOwned,
        error.WriterBusy, error.Busy, error.Retry, error.Rebuild, error.Stale => error.Busy,
        error.Conflict => error.Conflict,
        error.Promoting => error.Misuse,
        else => error.SqliteError,
    };
}
