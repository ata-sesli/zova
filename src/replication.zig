//! Replication's public Zig surface (`zova.replication`, #363; the approved
//! O3 API in notes/zova-2.0-replication-api-proposal.md section 2.4).
//!
//! A standby is a replica set plus its sidecar (docs/replication-format.md,
//! "Standby sidecar"). `Standby` is its only writer: it receives envelopes,
//! makes them durable, and applies them in order. Readers open the standby's
//! main path with the ordinary open calls, read-only; a read-write open is
//! refused with `ReplicationStandby` until promotion (#365).

const std = @import("std");
const cwal_set = @import("database/cwal_set.zig");
const format = @import("replication_format.zig");
const Error = @import("zova_error.zig").Error;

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
        else => error.SqliteError,
    };
}
