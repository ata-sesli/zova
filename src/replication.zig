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
const filesystem = @import("database/filesystem.zig");
const format = @import("replication_format.zig");
const Error = @import("zova_error.zig").Error;
const zova = @import("zova.zig");

const standby = if (cwal_set.available) @import("replication_standby.zig") else struct {};
const sidecar = if (cwal_set.available) @import("replication_sidecar.zig") else struct {};

pub const HistoryId = format.HistoryId;

/// A position in a history: cut `k` of `history_id`. `k` 0 is the start of
/// the history.
pub const Position = struct {
    history_id: HistoryId,
    k: u64,
};

/// A commit token (#364, `Database.commitToken`): cut `k` of `history_id`,
/// which contains the commits the token was taken after. Portable: its
/// 64-byte encoding names no process, handle or host, so a token taken on
/// any source handle of a history can be stored, sent anywhere, and waited
/// on by any standby of that history.
pub const Token = struct {
    history_id: HistoryId,
    k: u64,

    pub const encoded_len = 64;
    pub const version: u8 = 1;

    /// Byte 0 the version, 1-7 zero, 8-15 `k` (little-endian), 16-31
    /// `history_id`, 32-63 zero.
    pub fn encode(token: Token) [encoded_len]u8 {
        var out: [encoded_len]u8 = @splat(0);
        out[0] = version;
        std.mem.writeInt(u64, out[8..16], token.k, .little);
        @memcpy(out[16..32], &token.history_id);
        return out;
    }

    /// `InvalidArgument` for another version or nonzero reserved bytes.
    pub fn decode(bytes: *const [encoded_len]u8) Error!Token {
        if (bytes[0] != version) return error.InvalidArgument;
        for (bytes[1..8]) |b| if (b != 0) return error.InvalidArgument;
        for (bytes[32..]) |b| if (b != 0) return error.InvalidArgument;
        return .{ .history_id = bytes[16..32].*, .k = std.mem.readInt(u64, bytes[8..16], .little) };
    }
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
            // Main adopts a history the node state minted (#402), unless busy.
            try cwal_set.adoptHistory(conn, &self.db.sqlite_db);
            // And the paths of a promotion's overrides (#406).
            try cwal_set.adoptPaths(conn, &self.db.sqlite_db);
            const st = (try cwal_set.replicationStatus(conn)) orelse return error.Misuse;
            if (st.invalidation) |inval| return if (inval.reason == .discontinuity) error.ReplicationHistoryDiscontinuity else error.ReplicationHistoryInvalidated;
            const interval_ms = if (self.min_cut_interval_ms != 0) self.min_cut_interval_ms else if (st.min_cut_interval_ms != 0) st.min_cut_interval_ms else zova.Database.default_min_cut_interval_ms;
            const interval_ns = @as(u64, interval_ms) * std.time.ns_per_ms;
            if (st.copy_lag_bytes == 0 and st.retained_bytes == 0 and !try cwal_set.replicationCutOwed(conn)) {
                // Tests: the producer is idle with `seen` (#411 wake tests).
                cwal_set.hit("producer-idle");
                cwal_set.waitCommit(conn, seen, idle_check_ns, interval_ns);
                continue;
            }
            if (last_cut) |at| {
                const since = cwal_set.monotonicNs() -| at;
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
            last_cut = cwal_set.monotonicNs();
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
};

pub const Standby = struct {
    applier: if (cwal_set.available) standby.Applier else void,
    /// The positions `wait` reads from other threads, and its wake-up.
    waits: Waits,

    /// Which position `wait` waits for.
    pub const Which = enum { received, applied };

    /// The handle's positions as other threads see them, published after
    /// each `receive` and `apply`, and the wake-up of blocked `wait` calls.
    /// `shut` ends every wait with `Misuse`: close, and promotion's fence
    /// (#365).
    pub const Waits = struct {
        mutex: std.Io.Mutex = .init,
        condition: std.Io.Condition = .init,
        positions: Positions,
        shut_down: bool = false,
        /// `wait` calls inside.
        waiters: u32 = 0,

        fn io() std.Io {
            return std.Io.Threaded.global_single_threaded.io();
        }

        fn publish(self: *Waits, next: Positions) void {
            self.mutex.lockUncancelable(io());
            defer self.mutex.unlock(io());
            self.positions = next;
            self.condition.broadcast(io());
        }

        /// End every wait, blocked or later, with `Misuse`, and return once
        /// no `wait` call is inside.
        pub fn shut(self: *Waits) void {
            self.mutex.lockUncancelable(io());
            defer self.mutex.unlock(io());
            self.shut_down = true;
            self.condition.broadcast(io());
            while (self.waiters != 0) self.condition.waitUncancelable(io(), &self.mutex);
        }
    };

    /// Create a standby at `path` from a bootstrap directory: `position`
    /// (the history, `k` and the cut) and `<slot>.zova` for each member at
    /// that cut, main's being `0.zova`. `path`, its `-wal` and `-shm`, and
    /// `<path>-standby` must not exist (`DestinationExists`). A crash during
    /// the creation, or an error after it began (`Busy` too, on Windows),
    /// leaves a standby that `open` refuses with
    /// `ReplicationNeedsBootstrap`; delete `path` and `<path>-standby`, then
    /// create it again.
    pub fn create(path: []const u8, bootstrap_dir: []const u8) Error!void {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        try filesystem.requireNewCwal(path, .main);
        standby.create(path, bootstrap_dir) catch |err| return mapError(err);
    }

    /// Open the standby at `path` and recover it: replica recovery, then
    /// the redo of every received envelope after the applied position. One
    /// handle per standby (`Busy`). A missing or invalid sidecar is
    /// `ReplicationNeedsBootstrap`.
    pub fn open(allocator: std.mem.Allocator, path: []const u8) Error!Standby {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        try filesystem.requireCwal(path, .main);
        const applier = standby.Applier.open(allocator, path, .{}) catch |err| return mapError(err);
        return .{ .applier = applier, .waits = .{ .positions = positionsOf(&applier) } };
    }

    /// Close the handle. A `wait` blocked in another thread returns
    /// `Misuse` at once, and `close` returns after it has.
    pub fn close(self: *Standby) void {
        self.waits.shut();
        if (cwal_set.available) self.applier.close();
        self.* = undefined;
    }

    /// Wait until the `which` position reaches `token`: true once it is in
    /// the token's history at the token's `k` or later; false when
    /// `timeout_ms` passes first (null waits without limit, 0 checks
    /// once). `ReplicationHistoryMismatch` when the standby follows another
    /// history; `Misuse` at once on a closed or fenced handle, also for a
    /// wait blocked in another thread when the handle closes or is fenced.
    /// Any thread may wait while the handle's own thread receives and
    /// applies; a process that has no handle on the standby checks a token
    /// against the positions it reads instead.
    pub fn wait(self: *Standby, token: Token, which: Which, timeout_ms: ?u32) Error!bool {
        const w = &self.waits;
        const io = Waits.io();
        w.mutex.lockUncancelable(io);
        defer w.mutex.unlock(io);
        if (w.shut_down) return error.Misuse;
        w.waiters += 1;
        defer {
            w.waiters -= 1;
            if (w.shut_down) w.condition.broadcast(io);
        }
        const deadline: ?std.Io.Clock.Timestamp = if (timeout_ms) |ms| std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromMilliseconds(ms), .clock = .awake }) else null;
        while (true) {
            if (w.shut_down) return error.Misuse;
            const at = switch (which) {
                .received => w.positions.received,
                .applied => w.positions.applied,
            };
            if (!std.mem.eql(u8, &at.history_id, &token.history_id)) return error.ReplicationHistoryMismatch;
            if (at.k >= token.k) return true;
            if (timeout_ms == 0) return false;
            const timeout: std.Io.Timeout = if (deadline) |d| .{ .deadline = d } else .none;
            w.condition.waitTimeout(io, &w.mutex, timeout) catch return false;
        }
    }

    /// Make envelope `bytes` durable and advance `received`. Envelopes must
    /// arrive in order: a gap is `ReplicationEnvelopeOutOfOrder`, another
    /// history `ReplicationHistoryMismatch`, invalid bytes or an envelope
    /// that does not continue the received cut `ReplicationFormatCorrupt`.
    /// A repeat of a received envelope changes nothing. After an error
    /// other than these, close the handle and open the standby again.
    pub fn receive(self: *Standby, bytes: []const u8) Error!void {
        if (!cwal_set.available) unreachable;
        defer self.waits.publish(positionsOf(&self.applier));
        _ = self.applier.receive(bytes) catch |err| return mapError(err);
    }

    /// Apply up to `max_envelopes` received envelopes in order, each
    /// atomically; 0 applies every received envelope. Returns how many it
    /// applied. Reads and checks the envelopes it applies only;
    /// `ReplicationNeedsBootstrap` if one was damaged since it was received.
    /// After an error, close the handle and open the standby
    /// again, which redoes what the failed apply left.
    pub fn apply(self: *Standby, max_envelopes: usize) Error!usize {
        if (!cwal_set.available) unreachable;
        defer self.waits.publish(positionsOf(&self.applier));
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
    /// `Busy` while a reader has the standby open; nothing changes then. On
    /// Windows also when another program keeps one of its files open, maybe
    /// after the fence: go on as after a crash.
    /// `DestinationExists` if `<path>-stores` exists. A transaction prepared
    /// on the source and unresolved at the promoted cut is prepared on the
    /// promoted set too (#416), under the same id: resolve it there as its
    /// coordinator decided. `ReplicationNeedsBootstrap` if one is not of the
    /// standby's stores, or if the standby is a copy; the standby then
    /// stays one, with at most its received envelopes applied. Promotion
    /// fences the standby before it changes the set: from then on `receive`
    /// and `apply` fail with `Misuse` and readers with `Busy`. After a crash
    /// or an error, `open` the standby and `promote` again; if `open` finds
    /// no standby (`ReplicationNeedsBootstrap`), the set at `path` is
    /// already promoted.
    pub fn promote(self: *Standby) Error!Position {
        if (!cwal_set.available) unreachable;
        // Release waits blocked in other threads before the fence.
        self.waits.shut();
        defer self.close();
        const promoted = self.applier.promote() catch |err| return mapError(err);
        return .{ .history_id = promoted.history_id, .k = promoted.k };
    }

    pub fn positions(self: *const Standby) Positions {
        if (!cwal_set.available) unreachable;
        return positionsOf(&self.applier);
    }

    /// How many prepared transactions are open at the applied position
    /// (#418): a promotion there leaves them prepared.
    pub fn openPreparedRecords(self: *const Standby) u32 {
        if (!cwal_set.available) unreachable;
        return @intCast(self.applier.applied.open.len);
    }

    /// The ids of the prepared transactions `openPreparedRecords` counts
    /// (#605), ascending as bytes. Envelopes received but not applied do not
    /// count, and `promote` applies them first; the list does not show that
    /// every vote reached the standby. Valid until the next `apply`,
    /// `promote` or `close`.
    pub fn openPreparedXids(self: *const Standby) []const zova.PreparedXid {
        if (!cwal_set.available) unreachable;
        return self.applier.applied.open.slice();
    }

    /// The positions of the standby at `path`, read without taking its
    /// handle's lock and without recovery, so they can be read while a
    /// `Standby` handle has it open; null when `path` has no standby
    /// sidecar (not a standby, or one already promoted). For diagnostics
    /// (`zova info`, `zova doctor`): a snapshot that counts every envelope
    /// stored in order after the applied position, including one whose
    /// `receive` has not returned yet. An unreadable sidecar is
    /// `ReplicationNeedsBootstrap`.
    pub fn readPositions(allocator: std.mem.Allocator, path: []const u8) Error!?Positions {
        if (!cwal_set.available) return null;
        if (!sidecar.exists(path)) return null;
        const read = sidecar.readPositions(allocator, path) catch |err| return mapError(err);
        return .{
            .received = .{ .history_id = read.received.history_id, .k = read.received.k },
            .applied = .{ .history_id = read.applied.history_id, .k = read.applied.k },
        };
    }

    fn positionsOf(applier: anytype) Positions {
        const received = applier.receivedPosition();
        const applied = applier.appliedPosition();
        return .{
            .received = .{ .history_id = received.history_id, .k = received.k },
            .applied = .{ .history_id = applied.history_id, .k = applied.k },
        };
    }
};

fn mapError(err: anyerror) Error {
    if (err == error.Sqlite) if (cwal_set.takeMissingStore()) |refused| return refused;
    return switch (err) {
        error.ReplicationNeedsBootstrap => error.ReplicationNeedsBootstrap,
        error.ReplicationHistoryMismatch => error.ReplicationHistoryMismatch,
        error.ReplicationEnvelopeOutOfOrder => error.ReplicationEnvelopeOutOfOrder,
        error.ReplicationFormatCorrupt => error.ReplicationFormatCorrupt,
        error.UnsupportedZovaVersion => error.UnsupportedZovaVersion,
        error.DestinationExists => error.DestinationExists,
        error.NotZovaDatabase => error.NotZovaDatabase,
        error.CommitSetNeedsRepair => error.CommitSetNeedsRepair,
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
