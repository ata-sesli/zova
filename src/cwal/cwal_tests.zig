//! Behavior tests for the experimental CWAL module (integration phase 2).
//! Process crashes, power loss and races stay in the prototype's torture
//! suite until it is ported (phase 7).
const std = @import("std");
const cwal = @import("cwal.zig");
const os = cwal.os;
const cwal_child = @import("child.zig");
const test_child = @import("../test_child.zig");
const c = @import("sqlite_c");

var registered = false;

fn registerOnce() void {
    if (registered) return;
    cwal.register();
    registered = true;
}

const Paths = struct {
    buf: [cwal.max_members + 1][256]u8 = undefined,
    list: [cwal.max_members + 1][]const u8 = undefined,
    len: usize = 0,

    fn add(paths: *Paths, sub_path: []const u8, name: []const u8) ![:0]const u8 {
        const z = try std.fmt.bufPrintSentinel(&paths.buf[paths.len], ".zig-cache/tmp/{s}/{s}", .{ sub_path, name }, 0);
        paths.list[paths.len] = z;
        paths.len += 1;
        return z;
    }

    fn slice(paths: *const Paths) []const []const u8 {
        return paths.list[0..paths.len];
    }
};

/// Creates a WAL-mode database with table `t(k integer primary key, v)`.
/// Not flushed: no test loses power while its members are created, and the
/// flushes were most of a crash sweep's time on Windows (#304).
fn createMember(path: [:0]const u8) !void {
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null) != c.SQLITE_OK) return error.Sqlite;
    if (c.sqlite3_exec(db, "pragma synchronous=off; pragma journal_mode=wal; create table t(k integer primary key, v text)", null, null, null) != c.SQLITE_OK) return error.Sqlite;
}

fn count(conn: *cwal.Conn, comptime sql: [:0]const u8) !i64 {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(conn.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
    return c.sqlite3_column_int64(stmt, 0);
}

/// `pragma integrity_check` over every attached member reports "ok".
fn integrityOk(conn: *cwal.Conn) !bool {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(conn.db, "pragma integrity_check", -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
    return std.mem.eql(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)), "ok");
}

fn crossCommit(conn: *cwal.Conn, k: i64) !void {
    var buf: [160]u8 = undefined;
    try conn.exec("begin");
    errdefer conn.rollbackOpen();
    try conn.exec(try std.fmt.bufPrintSentinel(&buf, "insert into main.t values ({d}, 'x')", .{k}, 0));
    try conn.exec(try std.fmt.bufPrintSentinel(&buf, "insert into m1.t values ({d}, 'x')", .{k}, 0));
    try conn.commit();
}

fn copyFile(source: []const u8, dest: []const u8) !void {
    const io = std.testing.io;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, source, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = bytes });
}

const writer: cwal.Options = .{ .mode = .cwal, .role = .writer };
const reader: cwal.Options = .{ .mode = .cwal, .role = .reader };

/// Not expectError: its failure message would format the whole Conn,
/// and an unexpected Conn must be closed.
fn expectOpenError(expected: anyerror, paths: []const []const u8, options: cwal.Options) !void {
    if (cwal.Conn.open(paths, options)) |unexpected| {
        unexpected.close();
        return error.TestUnexpectedOpen;
    } else |err| try std.testing.expectEqual(expected, err);
}

test "max_members matches the SQLite attach limit" {
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &db));
    try std.testing.expectEqual(@as(c_int, cwal.max_members - 1), c.sqlite3_limit(db, c.SQLITE_LIMIT_ATTACHED, -1));
}

test "a connection attaches exactly max_members - 1 databases" {
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &db));
    var buf: [64]u8 = undefined;
    for (1..cwal.max_members) |i| {
        const sql = try std.fmt.bufPrintSentinel(&buf, "attach ':memory:' as a{d}", .{i}, 0);
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, sql.ptr, null, null, null));
    }
    try std.testing.expectEqual(c.SQLITE_ERROR, c.sqlite3_exec(db, "attach ':memory:' as one_too_many", null, null, null));
    try std.testing.expectEqualStrings("too many attached databases - max 30", std.mem.span(c.sqlite3_errmsg(db)));
}

test "a set with no members or more than max_members is refused" {
    registerOnce();
    const none: []const []const u8 = &.{};
    try expectOpenError(error.ProtocolViolation, none, writer);
    const many: [cwal.max_members + 1][]const u8 = @splat("unused.db");
    try expectOpenError(error.ProtocolViolation, &many, writer);
    const far_too_many: [4 * cwal.max_members][]const u8 = @splat("unused.db");
    try expectOpenError(error.ProtocolViolation, &far_too_many, reader);
}

test "a set of max_members commits across every member; one more is refused" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    var name: [16]u8 = undefined;
    for (0..cwal.max_members + 1) |i| {
        try createMember(try paths.add(&tmp.sub_path, try std.fmt.bufPrint(&name, "m{d}.db", .{i})));
    }
    const all = paths.slice();
    const set = all[0..cwal.max_members];

    // One member too many is refused before anything is opened or locked.
    try expectOpenError(error.ProtocolViolation, all, writer);

    const conn = try cwal.Conn.open(set, writer);
    var sql: [96]u8 = undefined;
    try conn.exec("begin");
    for (0..cwal.max_members) |i| {
        const schema = if (i == 0) "main" else try std.fmt.bufPrint(&name, "m{d}", .{i});
        try conn.exec(try std.fmt.bufPrintSentinel(&sql, "insert into {s}.t values (1, 'x')", .{schema}, 0));
    }
    try conn.commit();
    const full_mask: i64 = (1 << cwal.max_members) - 1;
    try std.testing.expectEqual(full_mask, try count(conn, "select mask from main._zova_cwal_marker where k = 0"));
    try std.testing.expectEqual(full_mask, try count(conn, "select mask from m30._zova_cwal_marker where k = 0"));
    conn.close();

    cwal.last_recovery = "none";
    const again = try cwal.Conn.open(set, reader);
    defer again.close();
    try std.testing.expectEqualStrings("none", cwal.last_recovery);
    try std.testing.expectEqual(@as(i64, 1), try count(again, "select count(*) from m30.t"));
}

test "register adds the cwal VFS without changing the default" {
    const before = c.sqlite3_vfs_find(null);
    registerOnce();
    try std.testing.expect(c.sqlite3_vfs_find("cwal") != null);
    try std.testing.expectEqual(before, c.sqlite3_vfs_find(null));
    try std.testing.expectEqualStrings(os.vfs_name, std.mem.span(c.sqlite3_vfs_find(null).*.zName));
}

test "a cross-file commit writes both members and their markers" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));

    const conn = try cwal.Conn.open(paths.slice(), writer);
    try crossCommit(conn, 1);
    try crossCommit(conn, 2);
    try conn.autocommit("insert into main.t values (3, 'solo')");
    try std.testing.expectEqual(@as(i64, 3), try count(conn, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 2), try count(conn, "select count(*) from m1.t"));
    // Both members carry the newest cross-file transaction's marker. The
    // low 32 bits count transactions; the high bits hold the writer epoch.
    try std.testing.expectEqual(@as(i64, 2), try count(conn, "select txn & 4294967295 from main._zova_cwal_marker where k = 0"));
    try std.testing.expectEqual(@as(i64, 2), try count(conn, "select txn & 4294967295 from m1._zova_cwal_marker where k = 0"));
    try std.testing.expectEqual(@as(i64, 3), try count(conn, "select mask from m1._zova_cwal_marker where k = 0"));
    conn.close();

    // A later open sees everything and runs no recovery.
    cwal.last_recovery = "none";
    const again = try cwal.Conn.open(paths.slice(), reader);
    defer again.close();
    try std.testing.expectEqual(@as(i64, 3), try count(again, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 2), try count(again, "select count(*) from m1.t"));
    try std.testing.expectEqualStrings("none", cwal.last_recovery);
}

var ckpt_writer: *cwal.Conn = undefined;
var ckpt_reader: *cwal.Conn = undefined;
var ckpt_waits: u32 = 0;
var ckpt_result: anyerror!void = {};

/// At the first wait of a checkpoint for `ckpt_writer`'s read: the writer
/// reserves the member and commits, and another handle's read opens
/// snapshots at a cut.
fn whileCheckpointWaits(name: []const u8) void {
    if (!std.mem.eql(u8, name, "ckpt-wait")) return;
    ckpt_waits += 1;
    if (ckpt_waits == 1) ckpt_result = commitDuringCheckpoint();
}

fn commitDuringCheckpoint() !void {
    ckpt_reader.full_cut = true;
    try ckpt_reader.beginRead(0);
    const seen = try count(ckpt_reader, "select count(*) from main.t");
    try ckpt_reader.exec("rollback");
    try std.testing.expectEqual(@as(i64, 1), seen);
    try ckpt_writer.exec("insert into main.t values (2, 'b')");
    try ckpt_writer.commit();
}

/// A checkpoint that waits for readers lets go of the member meanwhile: the
/// reader may be an optimistic writer whose first write waits for it, and
/// both would wait out their busy timeouts. Every snapshot open of any
/// handle is refused that long, too.
fn scenarioCheckpointWait(mode: c_int) anyerror!void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "m1.db"));
    var options = writer;
    options.busy_timeout_ms = 2000;
    const w = try cwal.Conn.open(paths.slice(), options);
    defer w.close();
    const ckpt = try cwal.Conn.open(paths.slice(), options);
    defer ckpt.close();
    options.role = .reader;
    const r = try cwal.Conn.open(paths.slice(), options);
    defer r.close();
    try w.autocommit("insert into main.t values (1, 'a')");
    try w.beginOcc();
    defer if (w.txn != .none) w.rollbackOpen();
    try std.testing.expectEqual(@as(i64, 1), try count(w, "select count(*) from main.t"));
    ckpt_writer = w;
    ckpt_reader = r;
    ckpt_waits = 0;
    ckpt_result = error.CheckpointHeldItsMember;
    cwal.test_delay.point_hook = whileCheckpointWaits;
    const done = ckpt.checkpointMemberMode(0, mode);
    cwal.test_delay.point_hook = null;
    try ckpt_result;
    try std.testing.expect((try done).ran);
    try std.testing.expectEqual(@as(i64, 2), try count(r, "select count(*) from main.t"));
}

test "a checkpoint that waits for a reader lets an optimistic writer reserve the member and commit" {
    registerOnce();
    try scenarioCheckpointWait(c.SQLITE_CHECKPOINT_RESTART);
    try scenarioCheckpointWait(c.SQLITE_CHECKPOINT_TRUNCATE);
    if (!cwal.hooks) return;
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    cwal.fault.mutate = "ckpt-wait-held";
    try std.testing.expectError(error.CheckpointHeldItsMember, scenarioCheckpointWait(c.SQLITE_CHECKPOINT_TRUNCATE));
}

var ckpt_other: *cwal.Conn = undefined;

/// At the first wait of a checkpoint for `ckpt_reader`'s read: the read ends,
/// another handle empties the WAL, and a transaction begins.
fn emptiedWhileCheckpointWaits(name: []const u8) void {
    if (!std.mem.eql(u8, name, "ckpt-wait")) return;
    ckpt_waits += 1;
    if (ckpt_waits == 1) ckpt_result = emptyAndBegin();
}

fn emptyAndBegin() !void {
    try ckpt_reader.exec("rollback");
    const done = try ckpt_other.checkpointMemberMode(0, c.SQLITE_CHECKPOINT_TRUNCATE);
    try std.testing.expect(done.ran and done.log_frames == 0);
    try ckpt_writer.beginOcc();
}

const EmptyAgain = enum { mode, polled, late, late_auto };

/// A transaction that began on an empty WAL writes after another handle's
/// checkpoint emptied that WAL again. Nobody else has written the member.
fn scenarioEmptyAgain(how: EmptyAgain) anyerror!void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    try createMember(main_path);
    try createMember(try paths.add(&tmp.sub_path, "m1.db"));
    var options = writer;
    options.busy_timeout_ms = 2000;
    const w = try cwal.Conn.open(paths.slice(), options);
    defer w.close();
    const other = try cwal.Conn.open(paths.slice(), options);
    defer other.close();
    options.autocheckpoint = 1;
    const ckpt = try cwal.Conn.open(paths.slice(), options);
    defer ckpt.close();
    options.role = .reader;
    const r = try cwal.Conn.open(paths.slice(), options);
    defer r.close();
    for (1..9) |k| {
        var sql: [64]u8 = undefined;
        try w.autocommit(try std.fmt.bufPrintSentinel(&sql, "insert into main.t values ({d}, 'a')", .{k}, 0));
    }
    defer if (w.txn != .none) w.rollbackOpen();
    switch (how) {
        .mode, .polled => {
            try std.testing.expect((try other.checkpointMemberMode(0, c.SQLITE_CHECKPOINT_TRUNCATE)).ran);
            try w.beginOcc();
            if (how == .polled) {
                try std.testing.expect(try ckpt.checkpointPolled(0, c.SQLITE_CHECKPOINT_TRUNCATE));
            } else {
                const done = try ckpt.checkpointMemberMode(0, c.SQLITE_CHECKPOINT_TRUNCATE);
                try std.testing.expectEqual(cwal.Conn.Checkpointed{ .ran = true, .log_frames = 0, .checkpointed_frames = 0 }, done);
            }
        },
        .late, .late_auto => {
            try r.beginRead(0);
            try std.testing.expectEqual(@as(i64, 8), try count(r, "select count(*) from main.t"));
            ckpt_writer = w;
            ckpt_reader = r;
            ckpt_other = other;
            ckpt_waits = 0;
            ckpt_result = error.CheckpointDidNotWait;
            cwal.test_delay.point_hook = emptiedWhileCheckpointWaits;
            defer cwal.test_delay.point_hook = null;
            if (how == .late) {
                try std.testing.expect((try ckpt.checkpointMemberMode(0, c.SQLITE_CHECKPOINT_TRUNCATE)).ran);
            } else {
                ckpt.autoCheckpoint();
                try std.testing.expect(ckpt.stats.auto_truncates != 0);
            }
            try ckpt_result;
        },
    }
    try std.testing.expectEqual(@as(u64, 0), try walFramesBySize(main_path));
    try w.exec("insert into main.t values (9, 'b')");
    try w.commit();
    try std.testing.expectEqual(@as(i64, 9), try count(r, "select count(*) from main.t"));
}

test "a checkpoint that finds the WAL empty does not refuse the write of a transaction that has begun (#955)" {
    registerOnce();
    for (std.enums.values(EmptyAgain)) |how| {
        errdefer std.debug.print("^ {t}\n", .{how});
        try scenarioEmptyAgain(how);
    }
    if (!cwal.hooks) return;
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    // The transaction takes the emptied WAL over otherwise.
    cwal.fault.mutate = "empty-wal-restarted,emptied-wal-refused";
    for (std.enums.values(EmptyAgain)) |how| {
        errdefer std.debug.print("^ {t}, mutated\n", .{how});
        try std.testing.expectError(error.Conflict, scenarioEmptyAgain(how));
    }
}

/// What another handle does to a fully copied WAL between the begin of a
/// transaction and its first write.
const Between = enum {
    /// It empties the WAL.
    emptied,
    /// The same, after the transaction has read.
    emptied_read,
    /// The same, inside a savepoint that the transaction goes back to.
    emptied_savepoint,
    /// It empties the WAL, starts it again and rolls back.
    rolled_back,
    /// Its process does that and dies before it rolls back.
    exits,
    /// Its process dies in a commit after the WAL was emptied: with the
    /// frames written, and between the two copies of the wal-index header.
    dies_unpublished,
    dies_published,
    /// It commits. The transaction reads the database file alone, which keeps
    /// the new frames from being copied, so this WAL cannot be emptied.
    committed,
};

const tag_other = "update main.t set v = v || 'o' where k = 1; insert into main.t values (2, 'o')";
const spill_rows = "with recursive r(n) as (select 100 union all select n + 1 from r where n < 400) insert into main.t select n, hex(randomblob(1000)) from r";

fn emptiedExits(paths: []const []const u8) void {
    const conn = cwal.Conn.open(paths, writer) catch return;
    conn.exec("pragma main.cache_size=10") catch return;
    conn.exec("begin") catch return;
    conn.exec(spill_rows) catch return;
    cwal.flushPending();
    test_child.exit(7);
}

fn emptiedDies(paths: []const []const u8) void {
    const conn = cwal.Conn.open(paths, writer) catch return;
    conn.exec("begin") catch return;
    conn.exec(tag_other) catch return;
    conn.commit() catch return;
}

/// Whether the transaction's write is refused.
fn scenarioBetween(how: Between, members: usize) !bool {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    try createMember(main_path);
    if (members == 2) try createMember(try paths.add(&tmp.sub_path, "m1.db"));
    var options = writer;
    options.busy_timeout_ms = 2000;
    const w = try cwal.Conn.open(paths.slice(), options);
    defer w.close();
    const other = try cwal.Conn.open(paths.slice(), options);
    defer other.close();
    try w.autocommit("insert into main.t values (1, 'a')");
    const copied = try other.checkpointMemberMode(0, c.SQLITE_CHECKPOINT_PASSIVE);
    try std.testing.expect(copied.ran and copied.log_frames > 0 and copied.checkpointed_frames == copied.log_frames);

    try w.beginOcc();
    defer if (w.txn != .none) w.rollbackOpen();
    if (how == .emptied_read) try std.testing.expectEqual(@as(i64, 1), try count(w, "select count(*) from main.t"));
    if (how == .emptied_savepoint) try w.exec("savepoint s");

    if (how == .committed) {
        try other.autocommit("update main.t set v = v || 'o' where k = 1");
    } else {
        try std.testing.expect((try other.checkpointMemberMode(0, c.SQLITE_CHECKPOINT_TRUNCATE)).ran);
        try std.testing.expectEqual(@as(u64, 0), try walFramesBySize(main_path));
    }
    switch (how) {
        .rolled_back => {
            try other.exec("pragma main.cache_size=10");
            try other.exec("begin");
            try other.exec(spill_rows);
            other.rollbackOpen();
        },
        .exits => {
            var child = try cwal_child.spawn(emptiedExits, .{paths.slice()}, .{});
            defer child.kill();
            try std.testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
        },
        .dies_unpublished => try killedAt("sync-m0", paths.slice()),
        .dies_published => try killedAt("hdr-m0", paths.slice()),
        else => {},
    }
    // Other pages of the next WAL are there, and nobody commits them.
    if (how == .rolled_back or how == .exits) try std.testing.expect(try walFramesBySize(main_path) > 0);

    const refused = if (writeTag(w, how)) |_| false else |err| if (err == error.Conflict) true else return err;
    if (w.txn != .none) w.rollbackOpen();
    // A commit is there as a whole or not at all, and the write that was
    // accepted has not replaced it.
    const o = try count(other, "select instr(v, 'o') > 0 from main.t where k = 1") == 1;
    const row = try count(other, "select count(*) from main.t where k = 2") == 1;
    if (o != (row or how == .committed)) return error.LostCommit;
    try std.testing.expectEqual(!refused, try count(other, "select instr(v, 'w') > 0 from main.t where k = 1") == 1);
    try std.testing.expectEqual(@as(i64, 0), try count(other, "select count(*) from main.t where k > 2"));
    // The WAL goes on as before, for both.
    try w.autocommit("insert into main.t values (10, 'x')");
    try other.autocommit("insert into main.t values (11, 'x')");
    try std.testing.expectEqual(@as(i64, 2), try count(w, "select count(*) from main.t where k in (10, 11)"));
    try std.testing.expect(try integrityOk(w));
    return refused;
}

/// The transaction's write, and its commit.
fn writeTag(w: *cwal.Conn, how: Between) !void {
    try w.exec("update main.t set v = v || 'w' where k = 1");
    if (how == .emptied_savepoint) {
        try w.exec("rollback to s");
        try w.exec("update main.t set v = v || 'w' where k = 1");
    }
    try w.commit();
}

fn killedAt(point: []const u8, paths: []const []const u8) !void {
    var child = try cwal_child.spawn(emptiedDies, .{paths}, .{ .env = &.{.{ "CWAL_KILL", point }} });
    defer child.kill();
    try std.testing.expectEqual(test_child.Result.killed, try child.wait());
}

test "a transaction that began on a fully copied WAL can write after that WAL was emptied, unless somebody committed (#955)" {
    registerOnce();
    for (1..3) |members| for (std.enums.values(Between)) |how| {
        // Only a build with the test hooks stops a process at a point.
        if (!cwal.hooks and (how == .dies_unpublished or how == .dies_published)) continue;
        errdefer std.debug.print("^ {t}, {d} members\n", .{ how, members });
        try std.testing.expectEqual(switch (how) {
            .emptied, .emptied_read, .emptied_savepoint, .rolled_back, .exits, .dies_unpublished => false,
            .dies_published, .committed => true,
        }, try scenarioBetween(how, members));
    };
}

test "#955 mutation: an emptied WAL refuses the write" {
    if (!cwal.hooks) return;
    registerOnce();
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    cwal.fault.mutate = "emptied-wal-refused";
    for ([_]Between{ .emptied, .emptied_read, .emptied_savepoint, .rolled_back, .exits }) |how| {
        errdefer std.debug.print("^ {t}, refused\n", .{how});
        try std.testing.expect(try scenarioBetween(how, 2));
    }
}

test "a one-member set commits beside a reader, checkpoints, and reopens clean (#294)" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));

    const conn = try cwal.Conn.open(paths.slice(), writer);
    try std.testing.expectEqual(@as(u32, 1), conn.memberCount());
    const r = try cwal.Conn.open(paths.slice(), reader);
    // Opening commits the set's own setup; count only the two below. Both
    // skip the page: `seq` does not move.
    const before = conn.stats.commits;
    const solo_before = conn.stats.solo_commits;
    const seq = @atomicLoad(u64, &conn.snap.?.seq, .seq_cst);
    try conn.autocommit("insert into main.t values (1, 'a')");
    try conn.exec("begin");
    try conn.exec("insert into main.t values (2, 'b')");
    try conn.exec("insert into main.t values (3, 'c')");
    try conn.commit();
    try std.testing.expectEqual(@as(u64, 2), conn.stats.commits - before);
    try std.testing.expectEqual(@as(u64, 2), conn.stats.solo_commits - solo_before);
    try std.testing.expectEqual(seq, @atomicLoad(u64, &conn.snap.?.seq, .seq_cst));
    try std.testing.expectEqual(@as(u64, 0), conn.stats.cross_commits);
    try std.testing.expect(!conn.windowOpen());

    // A reader's transaction keeps its snapshot while the writer commits,
    // and the next one sees the commit. No window is open, so neither
    // needs a cut with saved headers.
    try r.beginRead(0);
    try std.testing.expectEqual(@as(i64, 3), try count(r, "select count(*) from main.t"));
    try conn.autocommit("insert into main.t values (4, 'd')");
    try std.testing.expectEqual(@as(i64, 3), try count(r, "select count(*) from main.t"));
    try r.exec("commit");
    try r.beginRead(0);
    try std.testing.expectEqual(@as(i64, 4), try count(r, "select count(*) from main.t"));
    try r.exec("commit");
    try std.testing.expectEqual(@as(u64, 0), r.stats.snapshot_reads);

    // A checkpoint copies every frame; commits continue after it.
    const done = try conn.checkpointMemberMode(0, c.SQLITE_CHECKPOINT_TRUNCATE);
    try std.testing.expect(done.ran and done.log_frames == done.checkpointed_frames);
    try conn.autocommit("insert into main.t values (5, 'e')");
    try std.testing.expectEqual(@as(i64, 5), try count(r, "select count(*) from main.t"));
    try std.testing.expect(try integrityOk(conn));
    r.close();
    conn.close();

    // The last close found no window or fence open: the next open reads no
    // marker and runs no recovery.
    cwal.last_recovery = "none";
    const again = try cwal.Conn.open(paths.slice(), writer);
    defer again.close();
    try std.testing.expect(!cwal.last_recovery_read_markers);
    try std.testing.expectEqualStrings("none", cwal.last_recovery);
    try std.testing.expectEqual(@as(i64, 5), try count(again, "select count(*) from main.t"));
}

test "an optimistic write in a one-member set refuses a commit or membership change since its begin (#294)" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    const a = try cwal.Conn.open(paths.slice(), writer);
    defer a.close();
    const b = try cwal.Conn.open(paths.slice(), writer);
    defer b.close();

    // A commit between b's begin and its first write: no `ver` moved, and
    // SQLite refuses the write on b's snapshot.
    const solo_before = a.stats.solo_commits;
    try b.beginOcc();
    try std.testing.expectEqual(@as(i64, 0), try count(b, "select count(*) from main.t"));
    try a.autocommit("insert into main.t values (1, 'a')");
    try std.testing.expectEqual(@as(u64, 1), a.stats.solo_commits - solo_before);
    const write = b.exec("insert into main.t values (2, 'b')");
    b.rollbackOpen();
    try std.testing.expectError(error.Conflict, write);

    // A membership change between b's first write and its commit: the
    // commit takes the page path, which refuses it.
    try b.beginOcc();
    try b.exec("insert into main.t values (3, 'c')");
    a.testingBumpGeneration();
    const commit = b.commit();
    b.rollbackOpen();
    try std.testing.expectError(error.Conflict, commit);
    try std.testing.expectEqual(@as(i64, 1), try count(a, "select count(*) from main.t"));
}

test "a single-member commit in a set of two updates the page (#294)" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    const conn = try cwal.Conn.open(paths.slice(), writer);
    defer conn.close();
    const solo_before = conn.stats.solo_commits;
    const seq = @atomicLoad(u64, &conn.snap.?.seq, .seq_cst);
    try conn.autocommit("insert into main.t values (1, 'a')");
    try conn.autocommit("insert into m1.t values (1, 'a')");
    try std.testing.expectEqual(solo_before, conn.stats.solo_commits);
    try std.testing.expectEqual(seq + 8, @atomicLoad(u64, &conn.snap.?.seq, .seq_cst));
}

/// Clear the shared page's clean-close flag, as a handle that died would
/// have left it.
fn clearCleanFlag(main_path: []const u8) !void {
    var buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}-cwal-snap", .{main_path}, 0);
    const fd = os.open(path.ptr, .{ .access = .read_write }) catch -1;
    if (fd < 0) return error.Open;
    defer os.close(fd);
    const zero = [_]u8{ 0, 0, 0, 0 };
    if (os.pwrite(fd, &zero, zero.len, 48) != zero.len) return error.Write;
}

test "a lone open reads the markers unless the last handle closed cleanly and no member changed since (#303)" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    try createMember(main_path);
    const store_path = try paths.add(&tmp.sub_path, "s1.db");
    try createMember(store_path);

    const conn = try cwal.Conn.open(paths.slice(), writer);
    try crossCommit(conn, 1);
    conn.close();

    // After a clean close with every WAL checkpointed away: no marker read.
    {
        const again = try cwal.Conn.open(paths.slice(), writer);
        defer again.close();
        try std.testing.expect(!cwal.last_recovery_read_markers);
        try std.testing.expectEqual(@as(i64, 1), try count(again, "select count(*) from m1.t"));
        try crossCommit(again, 2);
    }
    // After a death (flag left clear), recovery reads them.
    try clearCleanFlag(main_path);
    {
        const again = try cwal.Conn.open(paths.slice(), writer);
        defer again.close();
        try std.testing.expect(cwal.last_recovery_read_markers);
    }
    // A member's WAL with frames (here a foreign connection's commit, left
    // uncheckpointed) also makes recovery read them.
    {
        var db: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(db);
        if (c.sqlite3_open_v2(main_path.ptr, &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK) return error.Sqlite;
        _ = c.sqlite3_db_config(db, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
        if (c.sqlite3_exec(db, "insert into t values (9, 'foreign')", null, null, null) != c.SQLITE_OK) return error.Sqlite;
    }
    {
        const again = try cwal.Conn.open(paths.slice(), reader);
        defer again.close();
        try std.testing.expect(cwal.last_recovery_read_markers);
        try std.testing.expectEqual(@as(i64, 3), try count(again, "select count(*) from main.t"));
    }
    // Clean again.
    {
        const again = try cwal.Conn.open(paths.slice(), writer);
        again.close();
    }
    {
        const again = try cwal.Conn.open(paths.slice(), reader);
        defer again.close();
        try std.testing.expect(!cwal.last_recovery_read_markers);
    }
    // A foreign commit checkpointed into a member leaves no WAL frame, but
    // changes the member file: recovery reads the markers. A stamp cannot
    // see a same-size write in the clock tick it was taken in, 15.6 ms on
    // Windows (`FileStamp`), so the commit comes later than that.
    os.sleepUs(50 * std.time.us_per_ms);
    {
        var db: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(db);
        if (c.sqlite3_open_v2(store_path.ptr, &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK) return error.Sqlite;
        if (c.sqlite3_exec(db, "insert into t values (9, 'foreign')", null, null, null) != c.SQLITE_OK) return error.Sqlite;
    }
    // Such a commit in a store alone is refused (#631). With one in main too,
    // the whole set may have been restored.
    try std.testing.expectError(error.ProtocolViolation, cwal.Conn.open(paths.slice(), reader));
    {
        var db: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(db);
        if (c.sqlite3_open_v2(main_path.ptr, &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK) return error.Sqlite;
        if (c.sqlite3_exec(db, "insert into t values (10, 'foreign')", null, null, null) != c.SQLITE_OK) return error.Sqlite;
    }
    {
        const again = try cwal.Conn.open(paths.slice(), reader);
        defer again.close();
        try std.testing.expect(cwal.last_recovery_read_markers);
        try std.testing.expectEqual(@as(i64, 3), try count(again, "select count(*) from m1.t"));
    }
}

/// #561: reads or writes the shared page's first OS page (4096 bytes):
/// `ctr`, `layout` and `clean`, but not the member `stamps` (offset 10288,
/// the third OS page). `-cwal-snap` is written through a shared mapping,
/// so after a power loss each of its OS pages may be any version written
/// back since its last sync.
fn snapPage0(main_path: []const u8, page: *[4096]u8, comptime write: bool) !void {
    var buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}-cwal-snap", .{main_path}, 0);
    const fd = os.open(path.ptr, .{ .access = .read_write }) catch -1;
    if (fd < 0) return error.Open;
    defer os.close(fd);
    const n = if (write) os.pwrite(fd, page, page.len, 0) else os.pread(fd, page, page.len, 0);
    if (n != page.len) return error.Io;
}

/// The oldest first page of `-cwal-snap` that a power loss can leave:
/// the last one synced (`snap-synced`), or one written back later.
const DurablePage0 = struct {
    var main_path: []const u8 = "";
    var page: [4096]u8 = undefined;
    var synced: u32 = 0;

    fn atPoint(name: []const u8) void {
        if (!std.mem.eql(u8, name, "snap-synced")) return;
        snapPage0(main_path, &page, false) catch @panic("#561: read -cwal-snap");
        synced += 1;
    }

    fn start(path: []const u8) void {
        main_path = path;
        synced = 0;
        cwal.test_delay.point_hook = atPoint;
    }

    fn stop() void {
        cwal.test_delay.point_hook = null;
    }
};

/// A member file and, if it has one, its WAL, as a crash image.
fn copyMemberImage(source: []const u8, dest: []const u8) !void {
    try copyFile(source, dest);
    var a: [300]u8 = undefined;
    var b: [300]u8 = undefined;
    copyFile(try std.fmt.bufPrint(&a, "{s}-wal", .{source}), try std.fmt.bufPrint(&b, "{s}-wal", .{dest})) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// A commit across members 1 and 2 (`m1`, `m2`).
fn otherCommit(conn: *cwal.Conn, k: i64) !void {
    var buf: [160]u8 = undefined;
    try conn.exec("begin");
    errdefer conn.rollbackOpen();
    try conn.exec(try std.fmt.bufPrintSentinel(&buf, "insert into m1.t values ({d}, 'x')", .{k}, 0));
    try conn.exec(try std.fmt.bufPrintSentinel(&buf, "insert into m2.t values ({d}, 'x')", .{k}, 0));
    try conn.commit();
}

// #561: a power loss that keeps the third OS page of `-cwal-snap` (the
// stamps of the last clean close) and loses the first written back after
// its last sync. Without that sync, the oldest first page is the one an
// earlier clean close wrote back: a set flag and an old counter.

const StaleOpen = struct { read_markers: bool, newest: u64, next: u64, synced: u32 };

/// Session 1 commits marker 1 and closes cleanly; session 2 commits
/// markers 2 and 3 and closes cleanly. Then the first page of
/// `-cwal-snap` is the oldest one a power loss can leave, and the set
/// opens again.
fn openAfterLostPage0() !StaleOpen {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    try createMember(main_path);
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    DurablePage0.start(main_path);
    defer DurablePage0.stop();
    {
        const conn = try cwal.Conn.open(paths.slice(), writer);
        defer conn.close();
        try crossCommit(conn, 1);
    }
    // Session 1's close (clean = 1, ctr = 1) written back.
    try snapPage0(main_path, &DurablePage0.page, false);
    {
        const conn = try cwal.Conn.open(paths.slice(), writer);
        defer conn.close();
        try crossCommit(conn, 2);
        try crossCommit(conn, 3);
    }
    // The power loss: the durable first page, session 2's stamps.
    try snapPage0(main_path, &DurablePage0.page, true);
    const synced = DurablePage0.synced;
    DurablePage0.stop();

    const conn = try cwal.Conn.open(paths.slice(), writer);
    defer conn.close();
    const newest: u64 = @intCast(try count(conn, "select txn from m1._zova_cwal_marker where k = 0"));
    const result: StaleOpen = .{ .read_markers = cwal.last_recovery_read_markers, .newest = newest, .next = conn.nextTxn(), .synced = synced };
    try crossCommit(conn, 4);
    return result;
}

test "#561: after a lost write-back of -cwal-snap's first page, an alone open reads the markers and numbers past them" {
    registerOnce();
    const open = try openAfterLostPage0();
    // Each session's alone open synced the cleared flag.
    try std.testing.expectEqual(@as(u32, 2), open.synced);
    try std.testing.expectEqual(@as(u64, 3), open.newest);
    // Session 2's synced page has the flag clear: no clean-close
    // shortcut, so the counter comes from the members' markers.
    try std.testing.expect(open.read_markers);
    try std.testing.expect(open.next > open.newest);
}

const TornResult = struct { a: i64, b: i64, rolled_back: bool };

/// Members A (main), B (s1) and C (s2). Session 1 commits on {A, B},
/// session 2 twice on {B, C}, and session 3 once on {A, B} and dies
/// between its members: the crash image has A after that commit and B
/// before it. With `lost_page`, the first page of `-cwal-snap` is the
/// oldest a power loss can leave when session 3 opens.
fn tornCommitAfterLostPage0(lost_page: bool) !TornResult {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    var image: Paths = .{};
    for ([_][]const u8{ "main.db", "s1.db", "s2.db" }, [_][]const u8{ "image-main.db", "image-s1.db", "image-s2.db" }) |name, image_name| {
        try createMember(try paths.add(&tmp.sub_path, name));
        _ = try image.add(&tmp.sub_path, image_name);
    }
    DurablePage0.start(paths.list[0]);
    defer DurablePage0.stop();
    {
        const conn = try cwal.Conn.open(paths.slice(), writer);
        defer conn.close();
        try crossCommit(conn, 1);
    }
    try snapPage0(paths.list[0], &DurablePage0.page, false);
    {
        const conn = try cwal.Conn.open(paths.slice(), writer);
        defer conn.close();
        try otherCommit(conn, 2);
        try otherCommit(conn, 3);
    }
    DurablePage0.stop();
    if (lost_page) try snapPage0(paths.list[0], &DurablePage0.page, true);
    {
        const conn = try cwal.Conn.open(paths.slice(), writer);
        defer conn.close();
        try copyMemberImage(paths.list[1], image.list[1]);
        try crossCommit(conn, 4);
        try copyMemberImage(paths.list[0], image.list[0]);
        try copyMemberImage(paths.list[2], image.list[2]);
    }
    cwal.last_recovery = "none";
    const conn = try cwal.Conn.open(image.slice(), writer);
    defer conn.close();
    return .{
        .a = try count(conn, "select count(*) from main.t where k = 4"),
        .b = try count(conn, "select count(*) from m1.t where k = 4"),
        .rolled_back = std.mem.eql(u8, cwal.last_recovery, "rollback"),
    };
}

test "#561: after a lost write-back of -cwal-snap's first page, a torn commit is rolled back" {
    registerOnce();
    // The torn commit took a number past B's marker 3, so B lacks it and
    // recovery rolls A back: without the power loss, and with it.
    for ([_]bool{ false, true }) |lost_page| {
        const torn = try tornCommitAfterLostPage0(lost_page);
        try std.testing.expect(torn.rolled_back);
        try std.testing.expectEqual(@as(i64, 0), torn.a);
        try std.testing.expectEqual(@as(i64, 0), torn.b);
    }
}

test "#561 mutation snap-clean-unsynced: a lost first page reuses marker numbers and keeps half of a torn commit" {
    if (!cwal.hooks) return;
    registerOnce();
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    cwal.fault.mutate = "snap-clean-unsynced";
    // Nothing synced the page, so session 1's clean close is the oldest
    // first page: the open takes the clean-close shortcut with counter 1.
    const open = try openAfterLostPage0();
    try std.testing.expectEqual(@as(u32, 0), open.synced);
    try std.testing.expect(!open.read_markers);
    try std.testing.expectEqual(@as(u64, 3), open.newest);
    try std.testing.expectEqual(@as(u64, 2), open.next);
    // The torn commit reused number 2. B's marker 3 (of {B, C}) is not
    // below it, so B does not count as lacking it: A keeps the commit's
    // row and B never gets it.
    const torn = try tornCommitAfterLostPage0(true);
    try std.testing.expect(!torn.rolled_back);
    try std.testing.expectEqual(@as(i64, 1), torn.a);
    try std.testing.expectEqual(@as(i64, 0), torn.b);
}

// #567: #561 as a power-loss sweep. Sessions 1 and 2 of
// `openAfterLostPage0` close cleanly in this process; session 3, in a
// child process, opens, commits across both members and closes, with a
// power loss at each CWAL event in turn. The power-loss model of
// `-cwal-snap` (`snap_model`) chooses each of its OS pages from the
// versions writeback may have stored, the oldest of them being session 1's
// clean close when nothing synced the page since.

/// Seeds per crash point. A version is chosen per OS page, so the stale
/// first page beside newer stamps is one choice among many, and each stamp
/// of a checkpoint (`live`) adds a version: with the mutation, about one run
/// in 150.
const snap_sweep_seeds = 8;

const SnapSweep = struct { runs: usize = 0, finished: bool = false, reused: usize = 0, marker_reads: usize = 0 };

fn snapSession(paths: []const []const u8) !void {
    const conn = try cwal.Conn.open(paths, writer);
    try crossCommit(conn, 4);
    conn.close();
    cwal.flushPending();
}

/// Session 3 with a power loss at event `at` of the child, seed `seed`.
/// Returns false once the child finishes before event `at`.
fn snapPowerLossRun(at: u64, seed: u64, sweep: *SnapSweep) !bool {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    {
        const conn = try cwal.Conn.open(paths.slice(), writer);
        defer conn.close();
        try crossCommit(conn, 1);
    }
    {
        const conn = try cwal.Conn.open(paths.slice(), writer);
        defer conn.close();
        try crossCommit(conn, 2);
        try crossCommit(conn, 3);
    }
    var at_buf: [24]u8 = undefined;
    var seed_buf: [24]u8 = undefined;
    var child = try cwal_child.spawn(snapSession, .{paths.slice()}, .{ .env = &.{
        .{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&at_buf, "{d}", .{at}) },
        .{ "CWAL_POWERLOSS", "1" },
        .{ "CWAL_SEED", try std.fmt.bufPrint(&seed_buf, "{d}", .{seed}) },
    } });
    const result = try child.wait();
    const killed = result == .killed;
    if (!killed and result.exited != 0) {
        std.debug.print("#567 sweep: child at {d} seed {d}: {any}\n", .{ at, seed, result });
        return error.TestUnexpectedResult;
    }
    sweep.runs += 1;

    const conn = try cwal.Conn.open(paths.slice(), writer);
    defer conn.close();
    if (cwal.last_recovery_read_markers) sweep.marker_reads += 1;
    const newest: u64 = @intCast(@max(
        try count(conn, "select coalesce(max(txn), 0) from main._zova_cwal_marker"),
        try count(conn, "select coalesce(max(txn), 0) from m1._zova_cwal_marker"),
    ));
    // Each commit is on both members or on neither.
    try std.testing.expectEqual(@as(i64, 0), try count(conn, "select count(*) from main.t a where not exists (select 1 from m1.t b where b.k = a.k)"));
    try std.testing.expectEqual(@as(i64, 0), try count(conn, "select count(*) from m1.t a where not exists (select 1 from main.t b where b.k = a.k)"));
    if (conn.nextTxn() <= newest) {
        // The open trusted a counter older than the markers: the next
        // commit would reuse a number (#561).
        sweep.reused += 1;
        return killed;
    }
    try crossCommit(conn, 5);
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m1.t where k = 5"));
    return killed;
}

/// Every event of session 3, `snap_sweep_seeds` seeds each, once per
/// power-loss round (`cwal.PowerLossRounds`) when unmutated.
fn snapPowerLossSweep() !SnapSweep {
    registerOnce();
    var sweep: SnapSweep = .{};
    var rounds: cwal.PowerLossRounds = .init(true, cwal.fault.mutate);
    while (rounds.next()) |_| {
        var at: u64 = 1;
        while (at < 1000) : (at += 1) {
            var crashed = false;
            for (0..snap_sweep_seeds) |s| {
                // Every outcome of the event (`cwal.PowerLossOutcomes`),
                // with its first seed.
                var outcomes: cwal.PowerLossOutcomes = .init(at);
                if (s > 0) outcomes.active = false;
                while (outcomes.next()) {
                    if (try snapPowerLossRun(at, at * snap_sweep_seeds + s, &sweep)) crashed = true;
                }
            }
            if (!crashed) break;
        } else return error.SweepTooLong;
        sweep.finished = true;
    }
    return sweep;
}

test "#567: power lost at each event of an open, a commit and a close after two clean closes never reuses a marker number" {
    if (!cwal.hooks) return;
    const sweep = try snapPowerLossSweep();
    std.debug.print("#567 sweep: {d} runs, {d} read the markers, {d} reused a number\n", .{ sweep.runs, sweep.marker_reads, sweep.reused });
    try std.testing.expect(sweep.finished);
    try std.testing.expectEqual(@as(usize, 0), sweep.reused);
}

test "#567 mutation snap-clean-unsynced: the power-loss sweep reuses a marker number" {
    if (!cwal.hooks) return;
    // Added to the mutations of the run, so that a run with
    // CWAL_MUTATE=snap-model-off, where the model leaves the page as the
    // mapping has it, finds nothing here and fails. The sync before a
    // checkpoint writes a file (`liveUnknown`) also ends the old flag on the
    // disk, so it is off too, and with it both checks of #631: the one after a
    // death would take the stale stamps for a change outside Zova, and so
    // would the one after a clean close, whose path the old flag chooses.
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    var buf: [256]u8 = undefined;
    cwal.fault.mutate = try std.fmt.bufPrint(&buf, "{s}{s}snap-clean-unsynced,changed-unseen,live-unsynced,live-unseen", .{ saved, if (saved.len == 0) "" else "," });
    const sweep = try snapPowerLossSweep();
    std.debug.print("#567 sweep, mutation {s}: {d} runs, {d} read the markers, {d} reused a number\n", .{ cwal.fault.mutate, sweep.runs, sweep.marker_reads, sweep.reused });
    try std.testing.expect(sweep.reused > 0);
}

test "#567 mutation snap-model-off: without the model of -cwal-snap the sweep misses #561" {
    if (!cwal.hooks) return;
    // The negative control of the test above: the same sweep with the
    // page left as the mapping has it finds no reuse.
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    cwal.fault.mutate = "snap-clean-unsynced,changed-unseen,live-unsynced,live-unseen,snap-model-off";
    const sweep = try snapPowerLossSweep();
    try std.testing.expectEqual(@as(usize, 0), sweep.reused);
}

/// Sends what the generator draws next. `partway`: the child sets its seed
/// itself, over the one it started with.
fn sendDraw(partway: ?[:0]const u8) !void {
    // As a child that opens a `Database` does: the VFS is registered again.
    cwal.register();
    if (partway) |seed| {
        _ = cwal.fault.random();
        cwal_child.setHooks(&.{.{ "CWAL_SEED", seed }});
        // Another setting changes later: the seed is read a second time.
        cwal_child.setHooks(&.{.{ "CWAL_CRASH_AT", "0" }});
    }
    try test_child.parent.send(std.mem.asBytes(&cwal.fault.random()));
}

fn childDraw(seed: []const u8, partway: ?[:0]const u8) !u64 {
    var child = try cwal_child.spawn(sendDraw, .{partway}, .{ .env = &.{.{ "CWAL_SEED", seed }} });
    defer child.kill();
    var draw: u64 = undefined;
    try child.receive(std.mem.asBytes(&draw));
    try child.finish();
    return draw;
}

test "#305: CWAL_SEED picks the random choices of a child that reads the hook settings more than once" {
    if (!cwal.hooks) return;
    const draw = try childDraw("1", null);
    try std.testing.expectEqual(draw, try childDraw("1", null));
    try std.testing.expect(draw != try childDraw("2", null));
    // The seed set last counts, whatever the child had or drew before.
    try std.testing.expectEqual(draw, try childDraw("2", "1"));
    try std.testing.expect(draw != try childDraw("1", "2"));
}

// S1 step 7 (#370): every outcome of a small power loss.

fn outcomePowerLoss(path: [:0]const u8) !void {
    const b: [1024]u8 = @splat('b');
    const c_bytes: [1024]u8 = @splat('c');
    if (!cwal.raw_file.held(path, 0, &b) or !cwal.raw_file.held(path, 1024, &c_bytes)) return error.NotHeld;
    cwal.fault.crash();
}

/// The two sectors of each of two 1 KiB writes after outcome `j` of a
/// power loss that holds both: in a child, write 'b' over the first half
/// of a file of 'a's and 'c' over the second, unsynced, and lose power.
fn outcomeRun(path: [:0]const u8, mutation: []const u8) ![4]u8 {
    const old: [2048]u8 = @splat('a');
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = &old });
    var child = try cwal_child.spawn(outcomePowerLoss, .{path}, .{ .env = &.{
        .{ "CWAL_POWERLOSS", "1" },
        .{ "CWAL_SEED", "5" },
        .{ "CWAL_MUTATE", mutation },
    } });
    if (try child.wait() != .killed) return error.NotKilled;
    var now: [2048]u8 = undefined;
    _ = try std.Io.Dir.cwd().readFile(std.testing.io, path, &now);
    var sectors: [4]u8 = undefined;
    for (&sectors, 0..) |*sector, i| {
        const bytes = now[i * 512 ..][0..512];
        sector.* = bytes[0];
        for (bytes) |byte| if (byte != bytes[0]) return error.SectorTorn;
    }
    return sectors;
}

/// Every outcome this build's shard runs of the power loss in
/// `outcomeRun`: dropped and written writes are exact, a torn write is a
/// prefix of sectors, and the shard runs its share of all 16.
fn outcomeSweep(mutation: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/f", .{tmp.sub_path}, 0);
    const saved = cwal.PowerLossOutcomes.max_writes;
    defer cwal.PowerLossOutcomes.max_writes = saved;
    cwal.PowerLossOutcomes.max_writes = 2;
    var rounds: cwal.PowerLossRounds = .init(true, "");
    _ = rounds.next().?;
    defer while (rounds.next()) |_| {};
    var outcomes: cwal.PowerLossOutcomes = .init(1);
    var runs: u64 = 0;
    var seen: [2][4]bool = @splat(@splat(false));
    while (outcomes.next()) {
        const sectors = try outcomeRun(path, mutation);
        if (runs == 0) {
            runs += 1;
            continue;
        }
        const j = cwal.PowerLossOutcomes.outcome.?;
        runs += 1;
        for (0..2) |w| {
            const mode: u2 = @intCast((j >> @intCast(2 * w)) & 3);
            const new: u8 = if (w == 0) 'b' else 'c';
            const first = sectors[2 * w] == new;
            const second = sectors[2 * w + 1] == new;
            switch (mode) {
                0 => if (first or second) return error.DroppedWriteKept,
                1 => if (!first or !second) return error.WrittenWriteLost,
                2 => if (second and !first) return error.TornNotPrefix,
                3 => {},
            }
            seen[w][mode] = true;
        }
    }
    var expected: u64 = 1;
    var k: u64 = cwal.PowerLossOutcomes.shard;
    while (k < 16) : (k += cwal.PowerLossOutcomes.shards) expected += 1;
    try std.testing.expectEqual(expected, runs);
    if (cwal.PowerLossOutcomes.shards == 1) for (seen) |modes| for (modes) |m| try std.testing.expect(m);
}

test "S1 step 7: a power loss of two unsynced writes runs every one of its 16 outcomes" {
    if (!cwal.hooks) return;
    try outcomeSweep("");
}

test "S1 step 7 mutation pl-outcome-ignored: outcome runs that sample their modes are caught" {
    if (!cwal.hooks) return;
    if (outcomeSweep("pl-outcome-ignored")) |_| return error.MutationNotCaught else |_| {}
}

// #370 step 4 (group A) and step 6 (group B): a WAL truncation that undoes
// a commit T (k 2), with a power loss or a kill at each event of the
// process that truncates, and ENOSPC or EIO at the truncation and at its
// sync. The paths to the truncation (`truncateDurably`):
// - recover: a crash image whose cross-file T reached main alone; the
//   lone open rolls T back (`recover`).
// - fence: a holder keeps the set open, and T dies at its first frame on
//   m1, published on main; the next writer's death check fences T and
//   rolls main back (`recoverFence`, `rollBackMember`).
// - discard: as fence, but T writes main alone and dies once its commit
//   frame is synced, unpublished; the death check discards its frames.
// - rollback: T's second WAL sync fails, and its writer discards T's
//   frames on both members (`failedCommit`).
// The set has a third member, s2, that T does not write. The process that
// truncates then commits k 3 on m1 and m2, having read main (a declared
// transaction, whose reservation of main runs the death check), then k 4
// on m1 and m2, and closes. That commit's marker on m1 is newer than T's, and it does not
// sync main's WAL: if main's truncation was not durable, T's frames come
// back, and recovery would keep T on main (m1 has a newer marker) beside
// k 3. (A commit to one member takes no marker number, and one that writes
// main syncs its WAL, which makes the truncation durable.) After the
// crash, and the holder's death, a lone open must find T on every member
// it wrote or on none, k 3 on both of its members or on neither, and never
// T beside k 3.

const Undo = enum { recover, fence, discard, rollback };

const UndoSweep = struct {
    runs: usize = 0,
    killed: usize = 0,
    /// Runs whose injected failure was hit.
    failed: usize = 0,
    /// Runs after which T was on some of its members only, or beside k 3.
    broken: usize = 0,
    finished: bool = false,
};

/// The truncating process's exit codes; +1 when an injected
/// `CWAL_FAIL_ALSO` failure was hit.
const undo_open_failed = 20;
const undo_t_committed = 30;
const undo_write_failed = 40;

/// Seeds per crash point of the power-loss sweep.
const undo_seeds = 2;

/// Runs `body` in a child process, which exits with its result.
fn undoSpawn(env: []const [2][]const u8, comptime body: fn ([]const []const u8, Undo) u8, paths: []const []const u8, path: Undo) !test_child.Child {
    const run = struct {
        fn run(body_paths: []const []const u8, body_path: Undo) void {
            const code = body(body_paths, body_path);
            cwal.flushPending();
            test_child.exit(code);
        }
    }.run;
    return cwal_child.spawn(run, .{ paths, path }, .{ .env = env });
}

/// Keeps the set open, as a reader, until killed.
fn undoHolder(paths: []const []const u8, _: Undo) u8 {
    _ = cwal.Conn.open(paths, reader) catch return 2;
    test_child.parent.send("r") catch return 3;
    // The parent sends nothing.
    var byte: [1]u8 = undefined;
    test_child.parent.receive(&byte) catch {};
    return 0;
}

/// T, killed at its `CWAL_KILL` point: across both members for `fence`,
/// on main alone for `discard`.
fn undoDying(paths: []const []const u8, path: Undo) u8 {
    const conn = cwal.Conn.open(paths, writer) catch return 2;
    if (path == .fence) {
        crossCommit(conn, 2) catch return 3;
    } else {
        conn.exec("insert into main.t values (2, 'x')") catch return 3;
    }
    return 4;
}

/// The process that truncates (see above).
fn undoWriter(paths: []const []const u8, path: Undo) u8 {
    const code = undoWrite(paths, path);
    const base: u64 = @intFromBool(path == .rollback);
    return code + @intFromBool(cwal.fault.failureCount() > base);
}

fn undoWrite(paths: []const []const u8, path: Undo) u8 {
    const conn = cwal.Conn.open(paths, writer) catch return undo_open_failed;
    defer conn.close();
    if (path == .rollback) {
        if (crossCommit(conn, 2)) |_| return undo_t_committed else |_| {}
    }
    conn.beginDeclared(0b001, 0b110) catch return undo_write_failed;
    conn.exec("insert into m1.t select 3, count(*) from main.t") catch {
        conn.rollbackOpen();
        return undo_write_failed;
    };
    conn.exec("insert into m2.t values (3, 'x')") catch {
        conn.rollbackOpen();
        return undo_write_failed;
    };
    conn.commit() catch return undo_write_failed;
    // k 4, on m1 and m2 again: a second window, before close's checkpoint
    // syncs main's WAL, in which a later commit is durable and main's
    // truncation may not be.
    conn.exec("begin") catch return undo_write_failed;
    conn.exec("insert into m1.t values (4, 'x')") catch {
        conn.rollbackOpen();
        return undo_write_failed;
    };
    conn.exec("insert into m2.t values (4, 'x')") catch {
        conn.rollbackOpen();
        return undo_write_failed;
    };
    conn.commit() catch return undo_write_failed;
    return 0;
}

/// A member's database file and WAL, copied as they are now.
fn copyMember(source: []const u8, dest: []const u8) !void {
    var buf: [2][300]u8 = undefined;
    try copyFile(source, dest);
    try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{source}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{dest}));
}

const undo_names = [_][]const u8{ "main.db", "s1.db", "s2.db" };

/// The members that a sweep's recoveries start from, made once per sweep.
/// As "recovery rolls back a cross-file commit that reached only one
/// member": main after T, s1 and s2 before it.
const UndoSource = struct {
    tmp: std.testing.TmpDir,
    paths: Paths = .{},

    fn init(source: *UndoSource) !void {
        source.* = .{ .tmp = std.testing.tmpDir(.{}) };
        errdefer source.tmp.cleanup();
        for (undo_names) |name| _ = try source.paths.add(&source.tmp.sub_path, name);
        var src: Paths = .{};
        for (undo_names) |name| {
            var buf: [32]u8 = undefined;
            try createMember(try src.add(&source.tmp.sub_path, try std.fmt.bufPrint(&buf, "src-{s}", .{name})));
        }
        const conn = try cwal.Conn.open(src.slice(), writer);
        defer conn.close();
        try crossCommit(conn, 1);
        try copyMember(src.list[1], source.paths.list[1]);
        try copyMember(src.list[2], source.paths.list[2]);
        try crossCommit(conn, 2);
        try copyMember(src.list[0], source.paths.list[0]);
    }
};

/// The set (main, s1, s2) before T is undone, with k 1 on main and m1.
/// Returns the holder for `fence` and `discard`.
fn undoSetup(path: Undo, source: *const UndoSource, tmp: *std.testing.TmpDir, paths: *Paths) !?test_child.Child {
    var members: [undo_names.len][:0]const u8 = undefined;
    for (&members, undo_names) |*m, name| m.* = try paths.add(&tmp.sub_path, name);
    if (path == .recover) {
        for (source.paths.slice(), members) |from, to| try copyMember(from, to);
        return null;
    }
    for (members) |m| try createMember(m);
    {
        const conn = try cwal.Conn.open(paths.slice(), writer);
        defer conn.close();
        try crossCommit(conn, 1);
    }
    if (path == .rollback) return null;
    var holder = try undoSpawn(&.{}, undoHolder, paths.slice(), path);
    errdefer holder.kill();
    var byte: [1]u8 = undefined;
    holder.receive(&byte) catch return error.HolderFailed;
    const point: []const u8 = if (path == .fence) "write-m1" else "sync-m0";
    var dying = try undoSpawn(&.{.{ "CWAL_KILL", point }}, undoDying, paths.slice(), path);
    const result = try dying.wait();
    if (result != .killed) {
        std.debug.print("#370 undo {s}: T {any} instead of dying at {s}\n", .{ @tagName(path), result, point });
        return error.TestUnexpectedResult;
    }
    return holder;
}

const UndoFault = union(enum) {
    crash: struct { at: u64, seed: u64, power_loss: bool },
    fail: struct { tag: [:0]const u8, full: bool },
};

/// One run of `path` with fault `f`. Returns whether the truncating
/// process was killed.
fn undoRun(path: Undo, source: *const UndoSource, f: UndoFault, sweep: *UndoSweep) !bool {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    var holder = try undoSetup(path, source, &tmp, &paths);
    defer if (holder) |*child| child.kill();

    var env: [8][2][]const u8 = undefined;
    var n: usize = 0;
    var at_buf: [24]u8 = undefined;
    var seed_buf: [24]u8 = undefined;
    if (path == .rollback) {
        env[n] = .{ "CWAL_FAIL_TAG", "sync-wal" };
        env[n + 1] = .{ "CWAL_FAIL_AT", "2" };
        n += 2;
    }
    switch (f) {
        .crash => |crash| {
            env[n] = .{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&at_buf, "{d}", .{crash.at}) };
            env[n + 1] = .{ "CWAL_SEED", try std.fmt.bufPrint(&seed_buf, "{d}", .{crash.seed}) };
            env[n + 2] = .{ "CWAL_POWERLOSS", if (crash.power_loss) "1" else "0" };
            n += 3;
        },
        .fail => |fail| {
            env[n] = .{ "CWAL_FAIL_ALSO", fail.tag };
            env[n + 1] = .{ "CWAL_FAIL_KIND", if (fail.full) "full" else "io" };
            n += 2;
        },
    }
    var truncating = try undoSpawn(env[0..n], undoWriter, paths.slice(), path);
    const result = try truncating.wait();
    if (holder) |*child| child.kill();
    holder = null;
    const killed = result == .killed;
    const code: u8 = if (killed) 0 else result.exited;
    const failed = code & 1 != 0;
    const step = code & ~@as(u8, 1);
    const allowed = step == 0 or (f == .fail and failed and (step == undo_open_failed or step == undo_write_failed));
    if (!killed and !allowed) {
        std.debug.print("#370 undo {s}: the truncating process: {any} ({any})\n", .{ @tagName(path), result, f });
        return error.TestUnexpectedResult;
    }
    sweep.runs += 1;
    if (killed) sweep.killed += 1;
    if (failed) sweep.failed += 1;
    try undoCheck(path, paths.slice(), sweep);
    return killed;
}

fn undoCheck(path: Undo, paths: []const []const u8, sweep: *UndoSweep) !void {
    const conn = try cwal.Conn.open(paths, writer);
    defer conn.close();
    try std.testing.expect(try integrityOk(conn));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from main.t where k = 1"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m1.t where k = 1"));
    const t_main = try count(conn, "select count(*) from main.t where k = 2");
    const t_m1 = try count(conn, "select count(*) from m1.t where k = 2");
    const after = try count(conn, "select count(*) from m1.t where k = 3");
    try std.testing.expectEqual(after, try count(conn, "select count(*) from m2.t where k = 3"));
    const k4 = try count(conn, "select count(*) from m1.t where k = 4");
    try std.testing.expectEqual(k4, try count(conn, "select count(*) from m2.t where k = 4"));
    try std.testing.expect(k4 == 0 or after == 1);
    // k 3 and k 4 were committed after T was undone, and k 3 read main
    // without it.
    if ((path != .discard and t_main != t_m1) or (after != 0 and t_main + t_m1 != 0)) {
        sweep.broken += 1;
        return;
    }
    if (after != 0) try std.testing.expectEqual(@as(i64, 1), try count(conn, "select v from m1.t where k = 3"));
    try crossCommit(conn, 5);
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m1.t where k = 5"));
}

/// A crash at each event of the truncating process (`undo_seeds` seeds
/// each with `power_loss`), once per power-loss round when unmutated.
fn undoSweep(path: Undo, power_loss: bool) !UndoSweep {
    registerOnce();
    var source: UndoSource = undefined;
    try source.init();
    defer source.tmp.cleanup();
    var sweep: UndoSweep = .{};
    var rounds: cwal.PowerLossRounds = .init(power_loss, cwal.fault.mutate);
    const seeds: u64 = if (power_loss) undo_seeds else 1;
    while (rounds.next()) |_| {
        var at: u64 = 1;
        while (at < 2000) : (at += 1) {
            var crashed = false;
            for (0..seeds) |s| {
                // Every outcome of the event (`cwal.PowerLossOutcomes`),
                // with its first seed.
                var outcomes: cwal.PowerLossOutcomes = .init(at);
                if (s > 0) outcomes.active = false;
                while (outcomes.next()) {
                    if (try undoRun(path, &source, .{ .crash = .{ .at = at, .seed = at * seeds + s, .power_loss = power_loss } }, &sweep)) crashed = true;
                }
            }
            if (!crashed) break;
        } else return error.SweepTooLong;
        sweep.finished = true;
    }
    return sweep;
}

/// ENOSPC and EIO at the truncation and at its sync, each once.
fn undoFailures(comptime path: Undo) !UndoSweep {
    registerOnce();
    var source: UndoSource = undefined;
    try source.init();
    defer source.tmp.cleanup();
    var sweep: UndoSweep = .{};
    inline for (.{ "-truncate", "-fsync" }) |step| {
        for ([_]bool{ false, true }) |full| {
            _ = try undoRun(path, &source, .{ .fail = .{ .tag = @tagName(path) ++ step, .full = full } }, &sweep);
        }
    }
    return sweep;
}

/// One test per path: all four in one take over five minutes on a slow
/// Windows runner (#304).
fn checkUndo(comptime path: Undo) !void {
    if (!cwal.hooks) return;
    for ([_]bool{ false, true }) |power_loss| {
        const sweep = try undoSweep(path, power_loss);
        std.debug.print("#370 undo {s}, {s}: {d} runs, {d} killed, {d} broken\n", .{ @tagName(path), if (power_loss) "power loss" else "kill", sweep.runs, sweep.killed, sweep.broken });
        try std.testing.expect(sweep.finished and sweep.killed > 0);
        try std.testing.expectEqual(@as(usize, 0), sweep.broken);
    }
    const failures = try undoFailures(path);
    std.debug.print("#370 undo {s}: {d} failed operations (ENOSPC and EIO), {d} broken\n", .{ @tagName(path), failures.failed, failures.broken });
    try std.testing.expectEqual(@as(usize, 4), failures.failed);
    try std.testing.expectEqual(@as(usize, 0), failures.broken);
}

/// The power-loss sweep finds the undone commit again.
fn checkUndoMutation(comptime path: Undo) !void {
    if (!cwal.hooks) return;
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    // Recovery syncs the WAL once more, for what it keeps (#953).
    cwal.fault.mutate = @tagName(path) ++ "-truncate-unsynced" ++ (if (path == .recover) ",recover-not-kept" else "");
    const sweep = try undoSweep(path, true);
    std.debug.print("#370 undo {s}, mutation {s}: {d} runs, {d} broken\n", .{ @tagName(path), cwal.fault.mutate, sweep.runs, sweep.broken });
    try std.testing.expect(sweep.broken > 0);
}

test "#370: power loss, a kill, ENOSPC or EIO at recovery's WAL truncation leaves the undone commit on every member or none, never beside a later commit" {
    try checkUndo(.recover);
}

test "#370: power loss, a kill, ENOSPC or EIO at a fence's WAL truncation leaves the undone commit on every member or none, never beside a later commit" {
    try checkUndo(.fence);
}

test "#370: power loss, a kill, ENOSPC or EIO at a discard's WAL truncation leaves the undone commit on every member or none, never beside a later commit" {
    try checkUndo(.discard);
}

test "#370: power loss, a kill, ENOSPC or EIO at a rollback's WAL truncation leaves the undone commit on every member or none, never beside a later commit" {
    try checkUndo(.rollback);
}

test "#370 mutation recover-truncate-unsynced: the power-loss sweep finds the undone commit again" {
    try checkUndoMutation(.recover);
}

test "#370 mutation fence-truncate-unsynced: the power-loss sweep finds the undone commit again" {
    try checkUndoMutation(.fence);
}

test "#370 mutation discard-truncate-unsynced: the power-loss sweep finds the undone commit again" {
    try checkUndoMutation(.discard);
}

test "#370 mutation rollback-truncate-unsynced: the power-loss sweep finds the undone commit again" {
    try checkUndoMutation(.rollback);
}

test "a member open in one set is refused to another set" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var a: Paths = .{};
    try createMember(try a.add(&tmp.sub_path, "a.db"));
    try createMember(try a.add(&tmp.sub_path, "shared.db"));
    var b: Paths = .{};
    try createMember(try b.add(&tmp.sub_path, "b.db"));
    _ = try b.add(&tmp.sub_path, "shared.db");

    const first = try cwal.Conn.open(a.slice(), writer);
    try expectOpenError(error.MemberOwned, b.slice(), reader);
    // Another handle of the same set may join.
    const same = try cwal.Conn.open(a.slice(), reader);
    same.close();
    first.close();
    // Once the first set is closed, the other set may take the member.
    const second = try cwal.Conn.open(b.slice(), writer);
    second.close();
}

test "a member listed twice in one set is a protocol violation" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    _ = try paths.add(&tmp.sub_path, "main.db");
    try expectOpenError(error.ProtocolViolation, paths.slice(), writer);
}

fn hardLink(existing: [:0]const u8, alias: [:0]const u8) !void {
    try os.link(existing, alias);
}

fn unlinkPath(path: [:0]const u8) !void {
    try os.unlink(path);
}

test "two names for one member in one set are a protocol violation" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    try createMember(main_path);
    try hardLink(main_path, try paths.add(&tmp.sub_path, "main-alias.db"));
    try expectOpenError(error.ProtocolViolation, paths.slice(), writer);
    try expectOpenError(error.ProtocolViolation, paths.slice(), reader);
}

test "a member with a second hard link is refused while the link exists" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    const s1 = try paths.add(&tmp.sub_path, "s1.db");
    try createMember(s1);
    var other: Paths = .{};
    const alias = try other.add(&tmp.sub_path, "alias.db");
    try hardLink(s1, alias);
    try expectOpenError(error.MemberOwned, paths.slice(), writer);
    try expectOpenError(error.MemberOwned, paths.slice(), reader);
    try unlinkPath(alias);
    const conn = try cwal.Conn.open(paths.slice(), writer);
    conn.close();
}

test "a file in two sets through a hard link is refused while the first set has it open" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var a: Paths = .{};
    try createMember(try a.add(&tmp.sub_path, "a.db"));
    const shared = try a.add(&tmp.sub_path, "shared.db");
    try createMember(shared);
    var b: Paths = .{};
    try createMember(try b.add(&tmp.sub_path, "b.db"));
    const alias = try b.add(&tmp.sub_path, "alias.db");
    // The same set, with its member named through the link.
    var a_alias: Paths = .{};
    _ = try a_alias.add(&tmp.sub_path, "a.db");
    _ = try a_alias.add(&tmp.sub_path, "alias.db");

    const first = try cwal.Conn.open(a.slice(), writer);
    defer first.close();
    try crossCommit(first, 1);
    try hardLink(shared, alias);
    try expectOpenError(error.MemberOwned, b.slice(), reader);
    try expectOpenError(error.MemberOwned, b.slice(), writer);
    try expectOpenError(error.MemberOwned, a_alias.slice(), reader);
    try expectOpenError(error.MemberOwned, a.slice(), reader);
    // Nothing reached the WAL of the alias name.
    var buf: [300]u8 = undefined;
    const alias_wal = try std.fmt.bufPrintSentinel(&buf, "{s}-wal", .{alias}, 0);
    try std.testing.expect(!os.exists(alias_wal));
    try unlinkPath(alias);
    const same = try cwal.Conn.open(a.slice(), reader);
    defer same.close();
    try std.testing.expectEqual(@as(i64, 1), try count(same, "select count(*) from m1.t"));
    try std.testing.expect(try integrityOk(same));
}

test "recovery rolls back a cross-file commit that reached only one member" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    const s1_path = try paths.add(&tmp.sub_path, "s1.db");
    try createMember(main_path);
    try createMember(s1_path);

    // The crash image: main after transactions 1 and 2, s1 after 1 only, as
    // if the process died after main's WAL sync of transaction 2.
    var image: Paths = .{};
    const image_main = try image.add(&tmp.sub_path, "image-main.db");
    const image_s1 = try image.add(&tmp.sub_path, "image-s1.db");
    var buf: [2][300]u8 = undefined;
    {
        const conn = try cwal.Conn.open(paths.slice(), writer);
        defer conn.close();
        try crossCommit(conn, 1);
        try copyFile(s1_path, image_s1);
        try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{s1_path}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_s1}));
        try crossCommit(conn, 2);
        try copyFile(main_path, image_main);
        try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{main_path}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_main}));
    }

    cwal.last_recovery = "none";
    const conn = try cwal.Conn.open(image.slice(), writer);
    defer conn.close();
    try std.testing.expectEqualStrings("rollback", cwal.last_recovery);
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m1.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select txn & 4294967295 from main._zova_cwal_marker where k = 0"));
    // The set accepts new cross-file commits after the repair.
    try crossCommit(conn, 3);
    try std.testing.expectEqual(@as(i64, 2), try count(conn, "select count(*) from m1.t"));
}

/// Members in slots 0, 3, 17 and 30 (cwal-2): the schema names follow the
/// slots (`m3`, `m17`, `m30`).
const gap_slots = [_]u8{ 0, 3, 17, 30 };
const gap_schemas = [_][:0]const u8{ "main", "m3", "m17", "m30" };
const gap_writer: cwal.Options = .{ .mode = .cwal, .role = .writer, .slots = &gap_slots };
const gap_reader: cwal.Options = .{ .mode = .cwal, .role = .reader, .slots = &gap_slots };

fn gapCommit(conn: *cwal.Conn, k: i64) !void {
    var buf: [160]u8 = undefined;
    try conn.exec("begin");
    errdefer conn.rollbackOpen();
    for (gap_schemas) |schema| try conn.exec(try std.fmt.bufPrintSentinel(&buf, "insert into {s}.t values ({d}, 'x')", .{ schema, k }, 0));
    try conn.commit();
}

fn snapWord(main_path: []const u8, comptime T: type, offset: u64) !T {
    var buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}-cwal-snap", .{main_path}, 0);
    const fd = os.open(path.ptr, .{}) catch -1;
    if (fd < 0) return error.Open;
    defer os.close(fd);
    var bytes: [@sizeOf(T)]u8 = undefined;
    if (os.pread(fd, &bytes, bytes.len, offset) != bytes.len) return error.Read;
    return std.mem.readInt(T, &bytes, @import("builtin").cpu.arch.endian());
}

fn writeSnapLayout(main_path: []const u8, layout: u32) !void {
    var buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}-cwal-snap", .{main_path}, 0);
    const fd = os.open(path.ptr, .{ .access = .read_write }) catch -1;
    if (fd < 0) return error.Open;
    defer os.close(fd);
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, layout, @import("builtin").cpu.arch.endian());
    if (os.pwrite(fd, &bytes, bytes.len, 44) != bytes.len) return error.Write;
}

test "slots with gaps index the markers, and the shared page records them" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s3.db"));
    try createMember(try paths.add(&tmp.sub_path, "s17.db"));
    try createMember(try paths.add(&tmp.sub_path, "s30.db"));

    const conn = try cwal.Conn.open(paths.slice(), gap_writer);
    try std.testing.expectEqual(@as(u32, 4), conn.memberCount());
    try gapCommit(conn, 1);
    const mask: i64 = 1 | 1 << 3 | 1 << 17 | 1 << 30;
    try std.testing.expectEqual(mask, try count(conn, "select mask from main._zova_cwal_marker where k = 0"));
    try std.testing.expectEqual(mask, try count(conn, "select mask from m17._zova_cwal_marker where k = 0"));
    try std.testing.expectEqual(mask, try count(conn, "select mask from m30._zova_cwal_marker where k = 0"));
    // A commit of two members carries only their slots.
    try conn.exec("begin");
    try conn.exec("insert into m3.t values (2, 'x')");
    try conn.exec("insert into m30.t values (2, 'x')");
    try conn.commit();
    try std.testing.expectEqual(@as(i64, 1 << 3 | 1 << 30), try count(conn, "select mask from m30._zova_cwal_marker where k = 0"));
    try std.testing.expectEqual(mask, try count(conn, "select mask from main._zova_cwal_marker where k = 0"));

    // The opener that found the set closed recorded generation 0, the slots
    // and the layout (offsets 32, 40 and 44).
    try std.testing.expectEqual(@as(u64, 0), try snapWord(paths.list[0], u64, 32));
    try std.testing.expectEqual(@as(u32, @intCast(mask)), try snapWord(paths.list[0], u32, 40));
    try std.testing.expectEqual(cwal.snap_layout, try snapWord(paths.list[0], u32, 44));

    // A reader in the same slots sees one commit across them.
    const r = try cwal.Conn.open(paths.slice(), gap_reader);
    try r.beginRead(0);
    try std.testing.expectEqual(@as(i64, 2), try count(r, "select count(*) from m30.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(r, "select count(*) from m17.t"));
    try r.exec("commit");
    r.close();
    conn.close();
}

test "recovery rolls back a torn commit in every present slot of a set with gaps" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    var image: Paths = .{};
    const names = [_][]const u8{ "main.db", "s3.db", "s17.db", "s30.db" };
    const image_names = [_][]const u8{ "image-main.db", "image-s3.db", "image-s17.db", "image-s30.db" };
    for (names, image_names) |name, image_name| {
        try createMember(try paths.add(&tmp.sub_path, name));
        _ = try image.add(&tmp.sub_path, image_name);
    }
    // The crash image: slots 0 and 17 after transactions 1 and 2, slots 3
    // and 30 after 1 only.
    var buf: [2][300]u8 = undefined;
    {
        const conn = try cwal.Conn.open(paths.slice(), gap_writer);
        defer conn.close();
        try gapCommit(conn, 1);
        for ([_]usize{ 1, 3 }) |i| {
            try copyFile(paths.list[i], image.list[i]);
            try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{paths.list[i]}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image.list[i]}));
        }
        try gapCommit(conn, 2);
        for ([_]usize{ 0, 2 }) |i| {
            try copyFile(paths.list[i], image.list[i]);
            try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{paths.list[i]}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image.list[i]}));
        }
    }

    cwal.last_recovery = "none";
    const conn = try cwal.Conn.open(image.slice(), gap_writer);
    defer conn.close();
    try std.testing.expectEqualStrings("rollback", cwal.last_recovery);
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m3.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m17.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m30.t"));
    try std.testing.expect(try integrityOk(conn));
    try gapCommit(conn, 3);
    try std.testing.expectEqual(@as(i64, 2), try count(conn, "select count(*) from m17.t"));
}

test "handles of one main with different member lists join one set" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var two: Paths = .{};
    try createMember(try two.add(&tmp.sub_path, "main.db"));
    try createMember(try two.add(&tmp.sub_path, "s1.db"));
    var one: Paths = .{};
    _ = try one.add(&tmp.sub_path, "main.db");
    var three: Paths = .{};
    _ = try three.add(&tmp.sub_path, "main.db");
    _ = try three.add(&tmp.sub_path, "s1.db");
    try createMember(try three.add(&tmp.sub_path, "s2.db"));

    const w = try cwal.Conn.open(two.slice(), writer);
    defer w.close();
    try crossCommit(w, 1);
    // The set's identity is main's: a member list without s1, or with
    // another store, is the same set.
    const a = try cwal.Conn.open(one.slice(), reader);
    defer a.close();
    try std.testing.expectEqual(@as(i64, 1), try count(a, "select count(*) from main.t"));
    const b = try cwal.Conn.open(three.slice(), reader);
    defer b.close();
    try std.testing.expectEqual(@as(i64, 1), try count(b, "select count(*) from m1.t"));
    // s2 now belongs to this set: another main cannot take it.
    var other: Paths = .{};
    try createMember(try other.add(&tmp.sub_path, "other.db"));
    _ = try other.add(&tmp.sub_path, "s2.db");
    try expectOpenError(error.MemberOwned, other.slice(), reader);
}

test "an opener that finds another shared-page layout refuses the set" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));

    const w = try cwal.Conn.open(paths.slice(), writer);
    try writeSnapLayout(paths.list[0], 1);
    try expectOpenError(error.ProtocolViolation, paths.slice(), reader);
    try writeSnapLayout(paths.list[0], cwal.snap_layout);
    const r = try cwal.Conn.open(paths.slice(), reader);
    r.close();
    // An opener that finds the set closed initialises the page again.
    try writeSnapLayout(paths.list[0], 1);
    w.close();
    const again = try cwal.Conn.open(paths.slice(), reader);
    again.close();
    try std.testing.expectEqual(cwal.snap_layout, try snapWord(paths.list[0], u32, 44));
}

test "slots must start with main at 0, be distinct and below max_members" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    const cases = [_][]const u8{ &.{ 1, 0 }, &.{ 0, 0 }, &.{ 0, cwal.max_members }, &.{0} };
    for (cases) |slots| {
        var options = writer;
        options.slots = slots;
        try expectOpenError(error.ProtocolViolation, paths.slice(), options);
    }
}

/// Copies the newest WAL frame for `page` in `wal_path` into the database
/// file, as a checkpointer does page by page. Nothing else changes: the
/// marker page stays, and the -shm and nBackfill are untouched.
fn copyFrameToDatabase(db_path: []const u8, wal_path: []const u8, page: u32) !void {
    const io = std.testing.io;
    const wal = try std.Io.Dir.cwd().readFileAlloc(io, wal_path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(wal);
    const page_size = std.mem.readInt(u32, wal[8..12], .big);
    const frame_size = 24 + page_size;
    var newest: ?usize = null;
    var offset: usize = 32;
    while (offset + frame_size <= wal.len) : (offset += frame_size) {
        if (std.mem.readInt(u32, wal[offset..][0..4], .big) == page) newest = offset;
    }
    const at = newest orelse return error.TestPageNotInWal;
    const db = try std.Io.Dir.cwd().readFileAlloc(io, db_path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(db);
    const start = (page - 1) * page_size;
    try std.testing.expect(db.len >= start + page_size);
    @memcpy(db[start..][0..page_size], wal[at + 24 ..][0..page_size]);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = db_path, .data = db });
}

fn rootPage(conn: *cwal.Conn, comptime table: []const u8) !u32 {
    return @intCast(try count(conn, "select rootpage from main.sqlite_schema where name = '" ++ table ++ "'"));
}

/// The crash image of R6's partial-checkpoint case: main holds a torn
/// cross-file commit (transaction 2) in its WAL; s1 stops after transaction
/// 1. With `checkpoint_first`, main's WAL was emptied after transaction 1,
/// so no page of transaction 2 has an earlier copy in the WAL. Then an
/// outside checkpointer copied transaction 2's page of `t` into main's
/// database file and died before the marker page and before nBackfill.
fn partialCheckpointImage(tmp: *std.testing.TmpDir, image: *Paths, checkpoint_first: bool) !void {
    try checkpointedPageImage(tmp, image, checkpoint_first, "t");
}

/// `partialCheckpointImage` with transaction 2's root page of `table`
/// copied instead.
fn checkpointedPageImage(tmp: *std.testing.TmpDir, image: *Paths, checkpoint_first: bool, comptime table: []const u8) !void {
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    const s1_path = try paths.add(&tmp.sub_path, "s1.db");
    try createMember(main_path);
    try createMember(s1_path);
    const image_main = try image.add(&tmp.sub_path, "image-main.db");
    const image_s1 = try image.add(&tmp.sub_path, "image-s1.db");
    var buf: [2][300]u8 = undefined;
    var copied_root: u32 = 0;
    {
        const conn = try cwal.Conn.open(paths.slice(), writer);
        defer conn.close();
        try crossCommit(conn, 1);
        copied_root = try rootPage(conn, table);
        try std.testing.expect(try rootPage(conn, "t") != try rootPage(conn, "_zova_cwal_marker"));
        if (checkpoint_first) {
            // Only a handle alone in the set checkpoints outside R[m].
            try std.testing.expect(try conn.holdAlone());
            try conn.exec("pragma main.wal_checkpoint(TRUNCATE)");
            try conn.releaseAlone();
            try std.testing.expectEqual(@as(u64, 0), try walFramesBySize(main_path));
        }
        try copyFile(s1_path, image_s1);
        try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{s1_path}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_s1}));
        try crossCommit(conn, 2);
        try copyFile(main_path, image_main);
        try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{main_path}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_main}));
    }
    try copyFrameToDatabase(image_main, try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_main}), copied_root);
}

test "R6: a torn page checkpointed without an earlier WAL copy refuses recovery" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var image: Paths = .{};
    try partialCheckpointImage(&tmp, &image, true);
    // Transaction 1's version of the page is gone from both the database
    // file and the WAL, so recovery cannot roll back main.
    try expectOpenError(error.ProtocolViolation, image.slice(), writer);
}

test "R6 mutation no-torn-page-check: the partial-copy image is rolled back torn (#300)" {
    if (!cwal.hooks) return;
    registerOnce();
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    cwal.fault.mutate = "no-torn-page-check";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var image: Paths = .{};
    try partialCheckpointImage(&tmp, &image, true);
    // Without the torn-page check, recovery rolls back main's WAL and
    // keeps transaction 2's page of `t` in main's database file, which s1
    // never received.
    cwal.last_recovery = "none";
    const conn = try cwal.Conn.open(image.slice(), writer);
    defer conn.close();
    try std.testing.expectEqualStrings("rollback", cwal.last_recovery);
    try std.testing.expectEqual(@as(i64, 2), try count(conn, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m1.t"));
}

test "R6: a torn page checkpointed over an earlier WAL copy is rolled back" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var image: Paths = .{};
    try partialCheckpointImage(&tmp, &image, false);
    // Transaction 1's copy of the page stays in the WAL and overrides the
    // database file, so the rollback is complete.
    cwal.last_recovery = "none";
    const conn = try cwal.Conn.open(image.slice(), writer);
    defer conn.close();
    try std.testing.expectEqualStrings("rollback", cwal.last_recovery);
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m1.t"));
    try std.testing.expect(try integrityOk(conn));
}

// Only the marker root page of the torn commit reached main's database
// file, as a power loss can leave an outside checkpoint's copies: the page
// of `t`, below it, kept transaction 1's version, so the torn-page check
// takes the match for an unchanged rewrite (`tornPageCheckpointed`), and
// the image has no -shm, so nBackfill is lost. Only the root check sees it.
test "R6: a torn commit's marker root page checkpointed alone refuses recovery (#300)" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var image: Paths = .{};
    try checkpointedPageImage(&tmp, &image, true, cwal.marker_table);
    try expectOpenError(error.ProtocolViolation, image.slice(), writer);
}

test "R6 mutation no-root-check: the marker-only image is rolled back with a stale marker (#300)" {
    if (!cwal.hooks) return;
    registerOnce();
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    // Recovery looks again after it dropped a commit (#630), and would refuse
    // the stale marker at once.
    cwal.fault.mutate = "no-root-check,recovered-once";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var image: Paths = .{};
    try checkpointedPageImage(&tmp, &image, true, cwal.marker_table);
    // The rollback truncates main's WAL, but transaction 2's marker stays
    // in main's database file: main names transaction 2, which s1 never
    // received, and the next recovery after a crash refuses the set.
    cwal.last_recovery = "none";
    const conn = try cwal.Conn.open(image.slice(), writer);
    defer conn.close();
    try std.testing.expectEqualStrings("rollback", cwal.last_recovery);
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 2), try count(conn, "select txn from main." ++ cwal.marker_table ++ " where k = 0"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select txn from m1." ++ cwal.marker_table ++ " where k = 0"));
}

/// Whether the newest WAL frame of `page` holds the same bytes as the
/// database file's copy of the page.
fn walPageEqualsDatabase(db_path: []const u8, wal_path: []const u8, page: u32) !bool {
    const io = std.testing.io;
    const wal = try std.Io.Dir.cwd().readFileAlloc(io, wal_path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(wal);
    const page_size = std.mem.readInt(u32, wal[8..12], .big);
    const frame_size = 24 + page_size;
    var newest: ?usize = null;
    var offset: usize = 32;
    while (offset + frame_size <= wal.len) : (offset += frame_size) {
        if (std.mem.readInt(u32, wal[offset..][0..4], .big) == page) newest = offset;
    }
    const at = newest orelse return error.TestPageNotInWal;
    const db = try std.Io.Dir.cwd().readFileAlloc(io, db_path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(db);
    const start = (page - 1) * page_size;
    return std.mem.eql(u8, db[start..][0..page_size], wal[at + 24 ..][0..page_size]);
}

/// One cross-file commit that also inserts and deletes row 1 of main.u.
/// With secure_delete on, the second such commit leaves u's page with the
/// bytes the first left, but SQLite still writes it to the WAL.
fn crossCommitWithChurn(conn: *cwal.Conn, k: i64) !void {
    var buf: [160]u8 = undefined;
    try conn.exec("begin");
    errdefer conn.rollbackOpen();
    try conn.exec(try std.fmt.bufPrintSentinel(&buf, "insert into main.t values ({d}, 'x')", .{k}, 0));
    try conn.exec("insert into main.u values (1, 'churn')");
    try conn.exec("delete from main.u where k = 1");
    try conn.exec(try std.fmt.bufPrintSentinel(&buf, "insert into m1.t values ({d}, 'x')", .{k}, 0));
    try conn.commit();
}

/// The crash image of #327: main holds a torn cross-file commit
/// (transaction 2) that also rewrote u's page with unchanged content; s1
/// stops after transaction 1. Main's WAL was emptied after transaction 1,
/// so no page of transaction 2 has an earlier copy. Returns t's and u's
/// root pages; t's is lower.
fn unchangedRewriteImage(tmp: *std.testing.TmpDir, image: *Paths) !struct { t: u32, u: u32 } {
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    const s1_path = try paths.add(&tmp.sub_path, "s1.db");
    try createMember(main_path);
    try createMember(s1_path);
    const image_main = try image.add(&tmp.sub_path, "image-main.db");
    const image_s1 = try image.add(&tmp.sub_path, "image-s1.db");
    var buf: [2][300]u8 = undefined;
    var t_root: u32 = 0;
    var u_root: u32 = 0;
    {
        const conn = try cwal.Conn.open(paths.slice(), writer);
        defer conn.close();
        try conn.exec("pragma main.secure_delete=on");
        try conn.exec("create table main.u(k integer primary key, v text)");
        try crossCommitWithChurn(conn, 1);
        t_root = try rootPage(conn, "t");
        u_root = try rootPage(conn, "u");
        try std.testing.expect(t_root < u_root);
        // Only a handle alone in the set checkpoints outside R[m].
        try std.testing.expect(try conn.holdAlone());
        try conn.exec("pragma main.wal_checkpoint(TRUNCATE)");
        try conn.releaseAlone();
        try std.testing.expectEqual(@as(u64, 0), try walFramesBySize(main_path));
        try copyFile(s1_path, image_s1);
        try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{s1_path}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_s1}));
        try crossCommitWithChurn(conn, 2);
        try copyFile(main_path, image_main);
        try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{main_path}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_main}));
    }
    // Nothing was checkpointed after transaction 2, yet u's page in the WAL
    // equals the database file, and t's lower page does not.
    const image_wal = try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_main});
    try std.testing.expect(try walPageEqualsDatabase(image_main, image_wal, u_root));
    try std.testing.expect(!try walPageEqualsDatabase(image_main, image_wal, t_root));
    return .{ .t = t_root, .u = u_root };
}

test "a torn commit that rewrote a page unchanged is rolled back (#327)" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var image: Paths = .{};
    _ = try unchangedRewriteImage(&tmp, &image);
    // t's page differs from its newest frame, so no checkpoint reached u's
    // page: its match is an unchanged rewrite.
    cwal.last_recovery = "none";
    const conn = try cwal.Conn.open(image.slice(), writer);
    defer conn.close();
    try std.testing.expectEqualStrings("rollback", cwal.last_recovery);
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m1.t"));
    try std.testing.expectEqual(@as(i64, 0), try count(conn, "select count(*) from main.u"));
    try std.testing.expect(try integrityOk(conn));
}

test "a checkpoint that copied the pages below an unchanged rewrite still refuses recovery (#327)" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var image: Paths = .{};
    const roots = try unchangedRewriteImage(&tmp, &image);
    // An outside checkpointer copied t's page of transaction 2 and died.
    // Every page below u's now equals its newest frame, so the matches
    // cannot be told from a copy, and t's old version is gone.
    var buf: [300]u8 = undefined;
    try copyFrameToDatabase(image.list[0], try std.fmt.bufPrint(&buf, "{s}-wal", .{image.list[0]}), roots.t);
    try expectOpenError(error.ProtocolViolation, image.slice(), writer);
}

test "a CWAL set syncs with F_FULLFSYNC on Apple platforms" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));

    // Plain fsync on Darwin neither flushes the drive cache nor orders
    // writes, and the protocol depends on the order syncs reach the disk.
    const darwin = @import("builtin").os.tag.isDarwin();
    const conn = try cwal.Conn.open(paths.slice(), writer);
    try std.testing.expectEqual(@as(i64, @intFromBool(darwin)), try count(conn, "pragma fullfsync"));
    try std.testing.expectEqual(@as(i64, @intFromBool(darwin)), try count(conn, "pragma checkpoint_fullfsync"));
    if (darwin) {
        try std.testing.expectError(error.Sqlite, conn.exec("pragma fullfsync=0"));
        try std.testing.expectError(error.Sqlite, conn.exec("pragma checkpoint_fullfsync=0"));
        try std.testing.expectEqual(@as(i64, 1), try count(conn, "pragma fullfsync"));
    }
    try crossCommit(conn, 1);
    conn.close();

    // Plain mode makes no cross-file promise and keeps SQLite's defaults.
    const plain = try cwal.Conn.open(paths.slice(), .{ .mode = .plain, .role = .writer });
    defer plain.close();
    try std.testing.expectEqual(@as(i64, 0), try count(plain, "pragma fullfsync"));
}

// #302: whether this file system accepts F_FULLFSYNC on a directory.
// Zova's own directory syncs (prepares, replication state, the WAL
// protection renames) use it and fall back to fsync when it fails, so this
// reports the result and asserts nothing: notes/cwal-macos-dirsync.md
// covers both outcomes.
test "macOS: F_FULLFSYNC on a directory (informative, #302)" {
    if (!@import("builtin").os.tag.isDarwin()) return error.SkipZigTest;
    const sys = @import("cwal_sys");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [300]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}", .{tmp.sub_path}, 0);
    const fd = std.c.open(dir.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    try std.testing.expect(fd >= 0);
    defer _ = sys.close(fd);
    const rc = sys.fcntl(fd, sys.F_FULLFSYNC, @as(c_int, 0));
    const errno: c_int = if (rc == 0) 0 else std.c._errno().*;
    std.debug.print("#302 F_FULLFSYNC on a directory: rc={d} errno={d}\n", .{ rc, errno });
}

test "plain mode commits across members without the protocol" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    const conn = try cwal.Conn.open(paths.slice(), .{ .mode = .plain, .role = .writer });
    defer conn.close();
    try crossCommit(conn, 1);
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m1.t"));
}

/// The checkpoint sequence number in a WAL header: SQLite increments it
/// each time the writer restarts the WAL from its first frame.
fn walCheckpointSeq(db_path: []const u8) !u32 {
    var buf: [300]u8 = undefined;
    const io = std.testing.io;
    var header: [16]u8 = undefined;
    const bytes = try std.Io.Dir.cwd().readFile(io, try std.fmt.bufPrint(&buf, "{s}-wal", .{db_path}), &header);
    if (bytes.len != header.len) return error.ShortWalHeader;
    return std.mem.readInt(u32, header[12..16], .big);
}

fn passiveCheckpoint(conn: *cwal.Conn, schema: [:0]const u8) !struct { log: c_int, done: c_int } {
    var log: c_int = 0;
    var done: c_int = 0;
    if (c.sqlite3_wal_checkpoint_v2(conn.db, schema.ptr, c.SQLITE_CHECKPOINT_PASSIVE, &log, &done) != c.SQLITE_OK) return error.Sqlite;
    return .{ .log = log, .done = done };
}

/// Frames in a member's WAL, from its size: valid until the WAL first
/// restarts (a restart rewrites the file from the start without truncating).
fn walFramesBySize(db_path: []const u8) !u64 {
    var buf: [300]u8 = undefined;
    const st = try std.Io.Dir.cwd().statFile(std.testing.io, try std.fmt.bufPrint(&buf, "{s}-wal", .{db_path}), .{});
    return if (st.size < 32) 0 else (st.size - 32) / (24 + 4096);
}

test "before a write, the writer checkpoints each member whose WAL reached the autocheckpoint size" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    const s1_path = try paths.add(&tmp.sub_path, "s1.db");
    try createMember(main_path);
    try createMember(s1_path);
    var options = writer;
    options.autocheckpoint = 20;
    const w = try cwal.Conn.open(paths.slice(), options);
    defer w.close();

    // Below the threshold, nothing is checkpointed.
    try crossCommit(w, 1);
    try std.testing.expect(try walFramesBySize(main_path) < 20);
    w.autoCheckpoint();
    try std.testing.expectEqual(@as(u64, 0), w.stats.auto_checkpoints);

    var k: i64 = 2;
    while (try walFramesBySize(main_path) < 20 or try walFramesBySize(s1_path) < 20) : (k += 1) {
        if (k > 100) return error.TestUnexpectedResult;
        try crossCommit(w, k);
    }
    // Not inside a transaction: SQLite refuses a checkpoint there.
    try w.exec("begin");
    w.autoCheckpoint();
    try std.testing.expectEqual(@as(u64, 0), w.stats.auto_checkpoints);
    try w.exec("rollback");

    const seq_main = try walCheckpointSeq(main_path);
    const seq_s1 = try walCheckpointSeq(s1_path);
    w.autoCheckpoint();
    try std.testing.expectEqual(@as(u64, 2), w.stats.auto_checkpoints);
    // Both WALs are fully copied: the next one is not checkpointed again,
    // and the next commit restarts each WAL from its first frame.
    w.autoCheckpoint();
    try std.testing.expectEqual(@as(u64, 2), w.stats.auto_checkpoints);
    try crossCommit(w, k);
    try std.testing.expectEqual(seq_main + 1, try walCheckpointSeq(main_path));
    try std.testing.expectEqual(seq_s1 + 1, try walCheckpointSeq(s1_path));
    // The restarted WALs hold one commit's frames, below the threshold.
    w.autoCheckpoint();
    try std.testing.expectEqual(@as(u64, 2), w.stats.auto_checkpoints);
}

test "without an autocheckpoint size the writer never checkpoints on its own" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    try createMember(main_path);
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    const w = try cwal.Conn.open(paths.slice(), writer);
    defer w.close();

    var k: i64 = 1;
    while (try walFramesBySize(main_path) < 20) : (k += 1) try crossCommit(w, k);
    w.autoCheckpoint();
    try std.testing.expectEqual(@as(u64, 0), w.stats.auto_checkpoints);
}

test "test hooks are compiled in only when the build asks for them" {
    try std.testing.expectEqual(@import("cwal_options").test_hooks, cwal.hooks);
    if (!cwal.hooks) {
        try std.testing.expect(!cwal.fault.mutated("no-gate"));
        try std.testing.expect(!cwal.fault.shouldFail("write-wal"));
        try std.testing.expect(!cwal.fault.powerLoss());
    }
}

/// How an optimistic write ends when another handle changes the set's
/// membership generation between its begin and its commit (#315): true if
/// the commit was refused with `Conflict` and wrote nothing. `statement`:
/// a raw SQL statement in autocommit mode (statement-level OCC) instead of
/// a caller transaction.
fn occAcrossMembershipChange(statement: bool) !bool {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    const a = try cwal.Conn.open(paths.slice(), writer);
    defer a.close();
    const b = try cwal.Conn.open(paths.slice(), writer);
    defer b.close();

    if (statement) try b.beginWriteStatement(true) else try b.beginOcc();
    if (!statement) try b.exec("insert into m1.t values (1, 'x')");
    a.testingBumpGeneration();
    const result = if (statement) b.exec("insert into m1.t values (1, 'x')") else b.commit();
    b.rollbackOpen();
    const refused = if (result) |_| false else |err| switch (err) {
        error.Conflict => true,
        else => return err,
    };
    try std.testing.expectEqual(@as(i64, if (refused) 0 else 1), try count(b, "select count(*) from m1.t"));
    return refused;
}

test "an optimistic commit after a membership change returns Conflict (#315)" {
    try std.testing.expect(try occAcrossMembershipChange(false));
    try std.testing.expect(try occAcrossMembershipChange(true));
    if (!cwal.hooks) return;
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    cwal.fault.mutate = "occ-no-generation-check";
    try std.testing.expect(!try occAcrossMembershipChange(false));
    try std.testing.expect(!try occAcrossMembershipChange(true));
}

/// After another handle changes the set's membership generation, run one
/// begin of `kind` on a second writer and commit a write: whether the begin
/// refreshed the handle to the new generation and the commit succeeded.
fn beginAfterMembershipChange(kind: enum { occ, declared, read, statement }) !bool {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    const a = try cwal.Conn.open(paths.slice(), writer);
    defer a.close();
    const b = try cwal.Conn.open(paths.slice(), writer);
    defer b.close();

    a.testingBumpGeneration();
    const page_generation = a.snap.?.generation;
    switch (kind) {
        .occ => try b.beginOcc(),
        .declared => try b.beginDeclared(0b10, 0b10),
        .read => try b.beginRead(0),
        .statement => try b.beginWriteStatement(true),
    }
    const refreshed = b.generation == page_generation and b.stats.generation_restarts == 1;
    const result = if (kind == .statement) b.exec("insert into m1.t values (1, 'x')") else blk: {
        b.exec("insert into m1.t values (1, 'x')") catch |err| break :blk err;
        break :blk b.commit();
    };
    b.rollbackOpen();
    if (result) |_| {} else |err| switch (err) {
        error.Conflict => return false,
        else => return err,
    }
    return refreshed;
}

test "a begin after a membership change refreshes the handle's generation and restarts (#315)" {
    try std.testing.expect(try beginAfterMembershipChange(.occ));
    try std.testing.expect(try beginAfterMembershipChange(.declared));
    try std.testing.expect(try beginAfterMembershipChange(.read));
    try std.testing.expect(try beginAfterMembershipChange(.statement));
    if (!cwal.hooks) return;
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    cwal.fault.mutate = "no-generation-restart";
    try std.testing.expect(!try beginAfterMembershipChange(.occ));
    try std.testing.expect(!try beginAfterMembershipChange(.declared));
    try std.testing.expect(!try beginAfterMembershipChange(.read));
    try std.testing.expect(!try beginAfterMembershipChange(.statement));
}
