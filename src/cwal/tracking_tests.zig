//! Tracking hooks (#404): a caller's commit and rollback callbacks chained
//! onto a CWAL handle's SQLite hooks (`Conn.setTrackingHooks`). A veto
//! refuses a two-member commit before any of its frames are published and
//! leaves the set as it was; a rollback runs the rollback callback; no
//! hooks changes nothing.
const std = @import("std");
const cwal = @import("cwal.zig");
const c = @import("sqlite_c");

var registered = false;

fn registerOnce() void {
    if (registered) return;
    cwal.register();
    registered = true;
}

const base_rows = 50;
const added = 200;

const Set = struct {
    tmp: std.testing.TmpDir,
    buf: [2][256]u8 = undefined,
    paths: [2][:0]const u8 = undefined,
    list: [2][]const u8 = undefined,

    /// In place: `paths` point into `buf`. Each member has `t` with
    /// `base_rows` rows.
    fn init(set: *Set) !void {
        set.* = .{ .tmp = std.testing.tmpDir(.{}) };
        for (0..2) |i| {
            set.paths[i] = try std.fmt.bufPrintSentinel(&set.buf[i], ".zig-cache/tmp/{s}/{s}", .{ &set.tmp.sub_path, if (i == 0) "main.db" else "s1.db" }, 0);
            set.list[i] = set.paths[i];
            var db: ?*c.sqlite3 = null;
            defer _ = c.sqlite3_close(db);
            if (c.sqlite3_open_v2(set.paths[i].ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null) != c.SQLITE_OK) return error.Sqlite;
            if (c.sqlite3_exec(db, "pragma journal_mode=wal; create table t(k integer primary key, v blob)", null, null, null) != c.SQLITE_OK) return error.Sqlite;
            for (0..base_rows) |_| {
                if (c.sqlite3_exec(db, "insert into t(v) values (randomblob(300))", null, null, null) != c.SQLITE_OK) return error.Sqlite;
            }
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

/// Counts its calls; `veto` is what `commit` returns.
const Tracker = struct {
    commits: usize = 0,
    rollbacks: usize = 0,
    veto: c_int = 0,

    fn commit(ctx: *anyopaque) c_int {
        const t: *Tracker = @ptrCast(@alignCast(ctx));
        t.commits += 1;
        return t.veto;
    }

    fn rollback(ctx: *anyopaque) void {
        const t: *Tracker = @ptrCast(@alignCast(ctx));
        t.rollbacks += 1;
    }

    fn hooks(t: *Tracker) cwal.TrackingHooks {
        return .{ .ctx = t, .commit = &commit, .rollback = &rollback };
    }
};

/// Rows of `t` in each member, read at one cut.
fn rows(conn: *cwal.Conn) ![2]i64 {
    try conn.beginRead(0);
    defer conn.rollbackOpen();
    var out: [2]i64 = undefined;
    inline for (.{ "main", "m1" }, 0..) |schema, i| {
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(conn.db, "select count(*) from " ++ schema ++ ".t", -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
        out[i] = c.sqlite3_column_int64(stmt, 0);
    }
    return out;
}

fn integrityOk(conn: *cwal.Conn) !bool {
    try conn.beginRead(0);
    defer conn.rollbackOpen();
    inline for (.{ "main", "m1" }) |schema| {
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(conn.db, "pragma " ++ schema ++ ".integrity_check", -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
        if (!std.mem.eql(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)), "ok")) return false;
    }
    return true;
}

/// One declared transaction that adds `added` rows to each member. A small
/// page cache spills frames into both WALs before the commit.
fn writeBoth(conn: *cwal.Conn) !void {
    try conn.exec("pragma main.cache_size = 5; pragma m1.cache_size = 5");
    try conn.beginDeclared(0b11, 0b11);
    errdefer conn.rollbackOpen();
    for (0..added) |_| {
        try conn.exec("insert into main.t(v) values (randomblob(300))");
        try conn.exec("insert into m1.t(v) values (randomblob(300))");
    }
}

test "a tracking veto refuses a two-member commit and leaves the set as it was" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    {
        const w = try cwal.Conn.open(set.slice(), writer);
        defer w.close();
        const other = try cwal.Conn.open(set.slice(), writer);
        defer other.close();

        var tracker: Tracker = .{ .veto = 1 };
        const hooks = tracker.hooks();
        w.setTrackingHooks(&hooks);
        try writeBoth(w);
        try std.testing.expectError(error.Sqlite, w.commit());
        try std.testing.expectEqual(c.SQLITE_CONSTRAINT_COMMITHOOK, c.sqlite3_extended_errcode(w.db));
        try std.testing.expectEqual(@as(usize, 1), tracker.commits);
        try std.testing.expectEqual(@as(usize, 1), tracker.rollbacks);
        try std.testing.expect(c.sqlite3_get_autocommit(w.db) != 0);
        w.setTrackingHooks(null);

        // Nothing published, nothing fenced: both handles see the base
        // rows, and the other handle commits on both members.
        try std.testing.expectEqual([2]i64{ base_rows, base_rows }, try rows(other));
        try std.testing.expectEqual([2]i64{ base_rows, base_rows }, try rows(w));
        try writeBoth(other);
        try other.commit();
        try std.testing.expectEqual([2]i64{ base_rows + added, base_rows + added }, try rows(w));
    }
    // A fresh opener, which recovers alone, finds the same.
    const fresh = try cwal.Conn.open(set.slice(), writer);
    defer fresh.close();
    try std.testing.expectEqual([2]i64{ base_rows + added, base_rows + added }, try rows(fresh));
    try std.testing.expect(try integrityOk(fresh));
}

test "tracking hooks run once per commit and once per rollback, and not once removed" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();

    var tracker: Tracker = .{};
    const hooks = tracker.hooks();
    w.setTrackingHooks(&hooks);

    // An approved commit runs `commit` only. (SQLite also runs the
    // rollback hook when a read transaction ends, as `rows` does.)
    try writeBoth(w);
    try w.commit();
    try std.testing.expectEqual(Tracker{ .commits = 1, .rollbacks = 0 }, tracker);
    try std.testing.expectEqual([2]i64{ base_rows + added, base_rows + added }, try rows(w));

    // A rollback runs `rollback` only.
    var before = tracker;
    try writeBoth(w);
    w.rollbackOpen();
    try std.testing.expectEqual(Tracker{ .commits = before.commits, .rollbacks = before.rollbacks + 1 }, tracker);
    try std.testing.expectEqual([2]i64{ base_rows + added, base_rows + added }, try rows(w));

    // Removed: neither runs, and commits and rollbacks behave as before.
    w.setTrackingHooks(null);
    before = tracker;
    try writeBoth(w);
    w.rollbackOpen();
    try writeBoth(w);
    try w.commit();
    try std.testing.expectEqual([2]i64{ base_rows + 2 * added, base_rows + 2 * added }, try rows(w));
    try std.testing.expectEqual(before, tracker);
    try std.testing.expect(try integrityOk(w));
}
