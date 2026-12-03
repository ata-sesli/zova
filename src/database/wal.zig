//! WAL mode and WAL checkpoints for every member of a database set (#258).
//! Zova selects WAL itself; the journal mode is not part of the public API.

const std = @import("std");
const sqlite = @import("../sqlite.zig");

const CheckpointMode = @import("types.zig").CheckpointMode;
const CheckpointedMember = @import("types.zig").CheckpointedMember;
const Error = @import("types.zig").Error;
const ProgressMember = @import("types.zig").ProgressMember;

/// One member file of a set: its progress identity and attached schema name.
pub const Member = struct {
    member: ProgressMember,
    /// Bound-store slot, or 0 for main.
    slot: u8 = 0,
    schema: [:0]const u8,
};

/// Whether SQLite reports WAL mode for one attached schema.
pub fn isWal(db: *sqlite.Database, schema: [:0]const u8) Error!bool {
    var sql_buffer: [128]u8 = undefined;
    const sql = std.fmt.bufPrintSentinel(&sql_buffer, "pragma {s}.journal_mode", .{schema}, 0) catch return error.InvalidArgument;
    return pragmaReportsWal(db, sql);
}

/// Switch every member to WAL mode. SQLite returns the old mode, not an
/// error, when it cannot switch, so a member that stays out of WAL fails the
/// call with `Busy`. Members already switched stay in WAL mode. The caller
/// has checked that no transaction is open.
pub fn enableAll(db: *sqlite.Database, members: []const Member) Error!void {
    for (members) |member| {
        var sql_buffer: [128]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&sql_buffer, "pragma {s}.journal_mode=wal", .{member.schema}, 0) catch return error.InvalidArgument;
        if (!try pragmaReportsWal(db, sql)) return error.Busy;
    }
}

/// Checkpoint one member. A member not in WAL mode reports zero frames.
pub fn checkpoint(db: *sqlite.Database, member: Member, mode: CheckpointMode) Error!CheckpointedMember {
    const wal = try isWal(db, member.schema);
    const result = try db.walCheckpoint(member.schema, switch (mode) {
        .passive => .passive,
        .full => .full,
        .restart => .restart,
        .truncate => .truncate,
    });
    return .{
        .member = member.member,
        .slot = member.slot,
        .busy = wal and result.busy,
        .wal_frames = if (wal) frameCount(result.log_frames) else 0,
        .checkpointed_frames = if (wal) frameCount(result.checkpointed_frames) else 0,
    };
}

fn frameCount(value: c_int) u64 {
    return if (value < 0) 0 else @intCast(value);
}

fn pragmaReportsWal(db: *sqlite.Database, sql: [:0]const u8) Error!bool {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    if ((try stmt.step()) != .row) return error.SqliteError;
    return std.ascii.eqlIgnoreCase(stmt.columnText(0), "wal");
}
