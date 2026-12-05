//! The read-mark update a declared transaction skips (`keepsReadMark` in
//! cwal.zig): holding R[m] from before its read, it answers SQLite's
//! exclusive requests to raise a read mark of m with SQLITE_BUSY when a
//! usable mark exists, and SQLite reads at the best one, as when other
//! readers hold every slot. These tests check that such a read and its
//! commit see and keep every change, that a read with no usable mark
//! (the first after a recovery at an empty WAL) still raises one, that
//! optimistic transactions keep SQLite's update, and that a checkpoint
//! afterwards copies every frame.
const std = @import("std");
const cwal = @import("cwal.zig");
const c = @import("sqlite_c");

var registered = false;

fn registerOnce() void {
    if (registered) return;
    cwal.register();
    registered = true;
}

const Set = struct {
    tmp: std.testing.TmpDir,
    buf: [2][256]u8 = undefined,
    paths: [2][:0]const u8 = undefined,
    list: [2][]const u8 = undefined,

    /// In place: `paths` point into `buf`.
    fn init(set: *Set) !void {
        set.* = .{ .tmp = std.testing.tmpDir(.{}) };
        for (0..2) |i| {
            set.paths[i] = try std.fmt.bufPrintSentinel(&set.buf[i], ".zig-cache/tmp/{s}/{s}", .{ &set.tmp.sub_path, if (i == 0) "main.db" else "s1.db" }, 0);
            set.list[i] = set.paths[i];
            var db: ?*c.sqlite3 = null;
            defer _ = c.sqlite3_close(db);
            if (c.sqlite3_open_v2(set.paths[i].ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null) != c.SQLITE_OK) return error.Sqlite;
            if (c.sqlite3_exec(db, "pragma journal_mode=wal; create table t(k integer primary key, v text)", null, null, null) != c.SQLITE_OK) return error.Sqlite;
        }
    }

    fn slice(set: *const Set) []const []const u8 {
        return &set.list;
    }

    fn deinit(set: *Set) void {
        set.tmp.cleanup();
    }
};

const writer: cwal.Options = .{ .mode = .cwal, .role = .writer, .busy_timeout_ms = 0 };

fn rowCount(conn: *cwal.Conn, comptime sql: [:0]const u8) !i64 {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(conn.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
    return c.sqlite3_column_int64(stmt, 0);
}

/// One declared transaction on main: read, insert, commit.
fn declaredInsert(conn: *cwal.Conn) !void {
    try conn.beginDeclared(1, 1);
    _ = try rowCount(conn, "select count(*) from main.t");
    try conn.exec("insert into main.t(v) values ('declared')");
    try conn.commit();
}

test "marks: a declared transaction reads at an existing mark, and every change stays visible" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    const r = try cwal.Conn.open(set.slice(), .{ .mode = .cwal, .role = .reader, .busy_timeout_ms = 0 });
    defer r.close();

    try w.autocommit("insert into main.t(v) values ('a')");
    const before = w.stats.mark_skips;
    for (0..5) |_| try declaredInsert(w);
    // Each declared read found a mark below the head (the previous commit
    // moved it) and read at it.
    try std.testing.expect(w.stats.mark_skips - before >= 5);
    try std.testing.expectEqual(@as(i64, 6), try rowCount(w, "select count(*) from main.t"));
    // Another handle reads every commit, raising a mark as SQLite does.
    try std.testing.expectEqual(@as(i64, 6), try rowCount(r, "select count(*) from main.t"));
    // The checkpoint copies every frame: nothing holds the lower marks.
    try std.testing.expect(try w.checkpointMember(0));
    try declaredInsert(w);
    try std.testing.expectEqual(@as(i64, 7), try rowCount(r, "select count(*) from main.t"));
}

test "marks: an optimistic transaction raises the mark as SQLite does" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();

    try w.autocommit("insert into main.t(v) values ('a')");
    const before = w.stats.mark_skips;
    for (0..3) |_| {
        try w.beginOcc();
        _ = try rowCount(w, "select count(*) from main.t");
        try w.exec("insert into main.t(v) values ('occ')");
        try w.commit();
    }
    try std.testing.expectEqual(before, w.stats.mark_skips);
    try std.testing.expectEqual(@as(i64, 4), try rowCount(w, "select count(*) from main.t"));
}

/// The first open writes the marker tables; the second removes each
/// wal-index, which SQLite rebuilds from an empty WAL with every read mark
/// but slot 0 unused. Its first declared write then finds no usable mark
/// (sqlite3.c walTryBeginRead's mxI == 0) and must raise one.
fn declaredAfterEmptyRecovery(set: *Set) !void {
    (try cwal.Conn.open(set.slice(), writer)).close();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try declaredInsert(w);
    try declaredInsert(w);
    try std.testing.expectEqual(@as(i64, 2), try rowCount(w, "select count(*) from main.t"));
}

test "marks: the first declared write after a recovery at an empty WAL raises a mark" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try declaredAfterEmptyRecovery(&set);
}

test "marks: answering without a usable mark fails that write (mutation)" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const saved = cwal.fault.mutate;
    cwal.fault.mutate = "mark-skip-unchecked";
    defer cwal.fault.mutate = saved;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try std.testing.expectError(error.Sqlite, declaredAfterEmptyRecovery(&set));
}
