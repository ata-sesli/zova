//! WAL mode and WAL checkpoints for every member of a database set (#258).
//! Zova selects WAL itself; the journal mode is not part of the public API.
//! Every persistent native member uses WAL (#292, #293); the browser package
//! keeps its own journal mode.

const std = @import("std");
const builtin = @import("builtin");
const sqlite = @import("../sqlite.zig");
const cwal_set = @import("cwal_set.zig");
const filesystem = @import("filesystem.zig");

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

/// Named mutations of the journal-mode guards. Each removes one guard, and
/// a test in database_journal_mode_tests.zig fails under it.
pub const Mutation = enum {
    none,
    /// `create-skips-wal`: a new store file keeps the rollback journal.
    create_skips_wal,
    /// `cwal-bind-prepares-before-identity`: a CWAL bind puts the store in
    /// WAL mode and writes its marker tables before the identity check.
    cwal_bind_prepares_before_identity,
    /// `open-allows-rollback`: open accepts a native member, main
    /// included, that is not in WAL mode.
    open_allows_rollback,
    /// `convert-skips-wal`: converting a SQLite file leaves the new Zova
    /// file in the source's journal mode.
    convert_skips_wal,
    /// `copy-skips-wal`: a backup or compaction leaves each copied member
    /// in the journal mode the copy wrote.
    copy_skips_wal,
};

pub threadlocal var mutation: if (builtin.is_test) Mutation else void = if (builtin.is_test) .none else {};

pub fn mutated(which: Mutation) bool {
    return builtin.is_test and mutation == which;
}

/// Put one attached schema in WAL mode. SQLite fails, or returns the old
/// mode, when it cannot switch; either fails the call with `Busy` and the
/// file keeps its mode. The caller has checked that no transaction is open.
pub fn enable(db: *sqlite.Database, schema: [:0]const u8) Error!void {
    var sql_buffer: [128]u8 = undefined;
    const sql = std.fmt.bufPrintSentinel(&sql_buffer, "pragma {s}.journal_mode=wal", .{schema}, 0) catch return error.InvalidArgument;
    const wal = pragmaReportsWal(db, sql) catch |err| return switch (err) {
        error.Busy, error.Locked => error.Busy,
        else => err,
    };
    if (!wal) return error.Busy;
}

/// Whether the file header at `path` records WAL mode (bytes 18 and 19 are
/// 2), read without SQLite, so nothing is opened, locked or converted. A
/// switch between WAL and the rollback journal rewrites the header in the
/// database file itself. A file without a full header is not reported. The
/// read keeps this process's locks on the file (`cwal_set.readDatabaseBytes`,
/// #528).
pub fn fileIsWal(path: []const u8) Error!bool {
    var header: [20]u8 = undefined;
    return switch (try cwal_set.readDatabaseBytes(path, &header, 0)) {
        .missing => error.CantOpen,
        .short => true,
        .full => header[18] == 2 and header[19] == 2,
    };
}

/// Refuse a native set with `member` in journal mode `mode`, not WAL
/// (#292, #293): the detail names both. Nothing is converted.
pub fn refuseMemberOutOfWal(member: []const u8, mode: []const u8) Error {
    filesystem.setDetail(error.BoundStoreInvalid, "{s} uses the {s} journal mode, not WAL, so no supported native build wrote this set; recreate it, for example by migrating its 1.x original or restoring a backup made by a supported build", .{ member, mode });
    return error.BoundStoreInvalid;
}

/// `refuseMemberOutOfWal` for the file at `member`, whose header `fileIsWal`
/// read. One that is no database at all has no journal mode, and gets no
/// detail here: `damaged_store.zig` names it.
pub fn refuseFileOutOfWal(member: []const u8) Error {
    var magic: [16]u8 = undefined;
    if ((cwal_set.readDatabaseBytes(member, &magic, 0) catch .short) == .full and !std.mem.eql(u8, &magic, "SQLite format 3\x00") and !cwal_set.mutated("zeroed-out-of-wal")) return error.BoundStoreInvalid;
    return refuseMemberOutOfWal(member, "rollback");
}

/// Refuse the set when the attached `schema`, the file `member`, is not
/// in WAL mode, naming the mode SQLite reports.
pub fn refuseSchemaOutOfWal(db: *sqlite.Database, schema: [:0]const u8, member: []const u8) Error!void {
    var sql_buffer: [128]u8 = undefined;
    const sql = std.fmt.bufPrintSentinel(&sql_buffer, "pragma {s}.journal_mode", .{schema}, 0) catch return error.InvalidArgument;
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    if ((try stmt.step()) != .row) return error.SqliteError;
    const mode = stmt.columnText(0);
    if (std.ascii.eqlIgnoreCase(mode, "wal")) return;
    var mode_buffer: [16]u8 = undefined;
    const kept = mode[0..@min(mode.len, mode_buffer.len)];
    @memcpy(mode_buffer[0..kept.len], kept);
    return refuseMemberOutOfWal(member, mode_buffer[0..kept.len]);
}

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
/// `cwal_writer` is the CWAL engine connection of a writer handle: the
/// checkpoint then runs through the engine (`cwal_set.checkpoint`).
pub fn checkpoint(db: *sqlite.Database, member: Member, mode: CheckpointMode, cwal_writer: ?*cwal_set.Conn) Error!CheckpointedMember {
    const wal = try isWal(db, member.schema);
    const sqlite_mode: sqlite.Database.WalCheckpointMode = switch (mode) {
        .passive => .passive,
        .full => .full,
        .restart => .restart,
        .truncate => .truncate,
    };
    const result = if (cwal_writer) |conn| try cwal_set.checkpoint(conn, member.slot, sqlite_mode) else try db.walCheckpoint(member.schema, sqlite_mode);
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
