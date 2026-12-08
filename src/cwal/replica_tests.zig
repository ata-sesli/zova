//! Replica mode (`Options.replica`, #363): a standby's applier commits
//! several members without markers and writes none, while an ordinary
//! handle of the same set still refuses such a commit.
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

    fn deinit(set: *Set) void {
        set.tmp.cleanup();
    }
};

fn queryInt(conn: *cwal.Conn, sql: [:0]const u8) !i64 {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(conn.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
    return c.sqlite3_column_int64(stmt, 0);
}

/// Write both members in one declared transaction and commit it with a
/// bare COMMIT, which skips `writeMarkers`.
fn commitBothWithoutMarkers(conn: *cwal.Conn) cwal.Error!void {
    try conn.beginDeclared(0, 0b11);
    try conn.exec("insert into main.t(v) values ('a')");
    try conn.exec("insert into m1.t(v) values ('b')");
    try conn.exec("commit");
}

test "replica: an ordinary handle still refuses a two-member commit without markers" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const conn = try cwal.Conn.open(&set.list, .{ .mode = .cwal, .role = .writer, .busy_timeout_ms = 0 });
    defer conn.close();
    try std.testing.expect(!conn.replica);
    try std.testing.expectError(error.ProtocolViolation, commitBothWithoutMarkers(conn));
    if (c.sqlite3_get_autocommit(conn.db) == 0) try conn.exec("rollback");
    conn.endCommit();
    try std.testing.expectEqual(@as(i64, 0), try queryInt(conn, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 0), try queryInt(conn, "select count(*) from m1.t"));
    // `commit` writes the markers, and the commit goes through.
    try conn.beginDeclared(0, 0b11);
    try conn.exec("insert into main.t(v) values ('a')");
    try conn.exec("insert into m1.t(v) values ('b')");
    try conn.commit();
    try std.testing.expect(try queryInt(conn, "select txn from main." ++ cwal.marker_table ++ " where k = 0") != 0);
}

test "replica: the applier commits two members without writing markers" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const conn = try cwal.Conn.open(&set.list, .{ .mode = .cwal, .role = .writer, .busy_timeout_ms = 0, .replica = true });
    defer conn.close();
    try std.testing.expect(conn.replica);
    try commitBothWithoutMarkers(conn);
    try conn.beginDeclared(0, 0b11);
    try conn.exec("insert into main.t(v) values ('c')");
    try conn.exec("insert into m1.t(v) values ('d')");
    try conn.commit();
    try std.testing.expectEqual(@as(i64, 2), try queryInt(conn, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 2), try queryInt(conn, "select count(*) from m1.t"));
    for ([_][:0]const u8{ "select txn from main." ++ cwal.marker_table ++ " where k = 0", "select txn from m1." ++ cwal.marker_table ++ " where k = 0" }) |sql| {
        try std.testing.expectEqual(@as(i64, 0), try queryInt(conn, sql));
    }
}

/// A commit of main on a set of main alone: CWAL's solo path.
fn soloCommit(set: *Set, replica: bool, k: u64) !u64 {
    const conn = try cwal.Conn.open(set.list[0..1], .{ .mode = .cwal, .role = .writer, .busy_timeout_ms = 0, .replica = replica });
    defer conn.close();
    conn.replica_k = k;
    const before = conn.stats.solo_commits;
    try conn.exec("insert into main.t(v) values ('s')");
    try std.testing.expectEqual(before + 1, conn.stats.solo_commits);
    return conn.standbyAppliedK();
}

/// A commit of both members: closes its windows.
fn crossCommit(set: *Set, replica: bool, k: u64) !u64 {
    const conn = try cwal.Conn.open(&set.list, .{ .mode = .cwal, .role = .writer, .busy_timeout_ms = 0, .replica = replica });
    defer conn.close();
    conn.replica_k = k;
    const before = conn.stats.cross_commits;
    try conn.beginDeclared(0, 0b11);
    try conn.exec("insert into main.t(v) values ('a')");
    try conn.exec("insert into m1.t(v) values ('b')");
    try conn.commit();
    try std.testing.expectEqual(before + 1, conn.stats.cross_commits);
    return conn.standbyAppliedK();
}

test "replica: an ordinary handle never publishes standby_applied_k" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    // Even with the field set, a non-replica commit leaves the page value.
    try std.testing.expectEqual(@as(u64, 0), try soloCommit(&set, false, 7));
    try std.testing.expectEqual(@as(u64, 0), try crossCommit(&set, false, 7));
}

test "replica: the applier publishes standby_applied_k at solo and cross commits" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try std.testing.expectEqual(@as(u64, 5), try soloCommit(&set, true, 5));
    try std.testing.expectEqual(@as(u64, 6), try crossCommit(&set, true, 6));
}
