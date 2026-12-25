//! Transaction strategies on a multi-writer CWAL set (#315, D17–D20): a
//! Zova call with a complete footprint is declared on it, a caller's `begin`
//! is optimistic and ends in `Conflict` when another writer got there
//! first, `beginImmediate` is declared exclusive on every member, and up to
//! 64 read-write handles, pooled or not, write the set at once.

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const pool_impl = @import("pool.zig");
const sqlite = @import("sqlite.zig");
const testingCount = @import("zova_test_support.zig").testingCount;
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const testingCreatePlain = @import("zova_test_support.zig").testingCreatePlain;
const testingUseWal = @import("zova_test_support.zig").testingUseWal;

const Database = zova.Database;
const Pool = pool_impl.Pool;

const Paths = struct {
    buffers: [2][std.fs.max_path_bytes]u8 = undefined,
    main: [:0]const u8 = undefined,
    vectors: [:0]const u8 = undefined,

    /// A main file with table `t`, bound to a vector store with collection
    /// `v`, in CWAL mode, closed.
    fn create(self: *Paths, tmp: *std.testing.TmpDir) !void {
        self.main = try testingDbPath(&self.buffers[0], tmp.sub_path[0..], "main.zova");
        self.vectors = try testingDbPath(&self.buffers[1], tmp.sub_path[0..], "vectors.zova");
        try zova.createVectorStore(self.vectors);
        {
            var db = try testingCreatePlain(self.main);
            defer db.deinit();
            try db.bindVectorStore(self.vectors);
            _ = try testingUseWal(&db);
            try db.exec("create table t(x)");
            try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        }
        var db = try Database.open(self.main);
        defer db.deinit();
        try db.setCommitProtocol(.cwal);
    }
};

/// The strategy of `db`'s open transaction ("none" outside one).
fn strategy(db: *Database) []const u8 {
    if (comptime cwal_set.available) {
        return @tagName(db.cwal_conn.?.txn);
    } else unreachable;
}

fn vectorSlot(db: *Database) !u8 {
    return (try db.storeView(.vector, "default")).slot;
}

fn rows(db: *Database) !i64 {
    return testingCount(db, "select count(*) from t");
}

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn elapsedMs(start: std.Io.Timestamp) i64 {
    return @intCast(@divTrunc(start.durationTo(std.Io.Clock.awake.now(io())).toNanoseconds(), std.time.ns_per_ms));
}

test "two writers declared on disjoint members commit while both are open" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.create(&tmp);

    var a = try Database.open(paths.main);
    defer a.deinit();
    var b = try Database.open(paths.main);
    defer b.deinit();
    const vectors = try vectorSlot(&b);
    // A reservation the other handle needed would make it wait, then fail.
    try a.setBusyTimeout(1);
    try b.setBusyTimeout(1);

    try a.sqlite_db.beginDeclared(.member(0));
    try std.testing.expectEqualStrings("declared", strategy(&a));
    try a.exec("insert into main.t values (1)");
    try b.sqlite_db.beginDeclared(.member(vectors));
    try b.putVector("v", "b", .{ .f32 = &.{ 1, 2 } });
    try b.sqlite_db.commit();
    try a.sqlite_db.commit();

    try std.testing.expectEqual(@as(i64, 1), try rows(&b));
    try std.testing.expect(try a.hasVector("v", "b"));
}

test "a Zova call is declared on its footprint, so it does not wait for a writer of another member" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.create(&tmp);

    var a = try Database.open(paths.main);
    defer a.deinit();
    var b = try Database.open(paths.main);
    defer b.deinit();
    try b.setBusyTimeout(1);

    // `a` holds main's reservation in its open optimistic transaction.
    try a.begin();
    try a.exec("insert into t values (1)");
    try b.putVector("v", "b", .{ .f32 = &.{ 1, 2 } });
    try std.testing.expectEqualStrings("none", strategy(&b));
    // `a`'s snapshot read every member, so the vector commit it did not
    // see is a conflict at its commit.
    try std.testing.expectError(error.Conflict, a.commit());
    try a.rollback();
    try std.testing.expectEqual(@as(i64, 0), try rows(&a));
}

test "an optimistic write after another writer's commit returns Conflict until the rollback" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.create(&tmp);

    var a = try Database.open(paths.main);
    defer a.deinit();
    var b = try Database.open(paths.main);
    defer b.deinit();

    try a.begin();
    try b.begin();
    try std.testing.expectEqualStrings("occ", strategy(&a));
    try std.testing.expectEqualStrings("occ", strategy(&b));
    try a.exec("insert into t values (1)");
    try a.commit();

    // `b`'s snapshot predates `a`'s commit to main.
    try std.testing.expectError(error.Conflict, b.exec("insert into t values (2)"));
    // The transaction is gone, savepoints and all, and every statement
    // fails until the caller's rollback.
    try std.testing.expect(sqlite.c.sqlite3_get_autocommit(b.sqlite_db.handle) != 0);
    try std.testing.expectEqualStrings("none", strategy(&b));
    try std.testing.expectError(error.Conflict, b.exec("insert into t values (3)"));
    try std.testing.expectError(error.Conflict, rows(&b));
    try std.testing.expectError(error.Conflict, b.kvPut("ns", "key", "value"));
    try std.testing.expectError(error.Conflict, b.begin());
    try std.testing.expectError(error.Conflict, b.savepoint("s"));
    try std.testing.expectError(error.Conflict, b.commit());
    try b.rollback();

    // Run again, the transaction commits.
    try b.begin();
    try b.exec("insert into t values (2)");
    try b.commit();
    try std.testing.expectEqual(@as(i64, 2), try rows(&a));
}

test "SQL text ROLLBACK ends a Conflict as the API rollback does" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.create(&tmp);

    var a = try Database.open(paths.main);
    defer a.deinit();
    var b = try Database.open(paths.main);
    defer b.deinit();

    try b.exec("begin");
    try std.testing.expectEqualStrings("occ", strategy(&b));
    try b.exec("savepoint s");
    try a.exec("insert into t values (1)");
    try std.testing.expectError(error.Conflict, b.exec("insert into t values (2)"));
    try std.testing.expectError(error.Conflict, b.exec("rollback to s"));
    try b.exec("rollback");
    try b.exec("insert into t values (2)");
    try std.testing.expectEqual(@as(i64, 2), try rows(&b));
}

test "a ROLLBACK ends a Conflict whatever stands before its first word (#656)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.create(&tmp);

    var a = try Database.open(paths.main);
    defer a.deinit();
    var b = try Database.open(paths.main);
    defer b.deinit();

    const bom = "\xef\xbb\xbf";
    for ([_]struct { [:0]const u8, bool }{
        .{ "rollback", true },
        .{ bom ++ "rollback", true },
        .{ ";rollback", true },
        .{ bom ++ " ; -- c\n ; /* c */ Rollback Transaction;", true },
        .{ "rollback /* to */", true },
        .{ "rollback to s", false },
        .{ bom ++ "rollback transaction to savepoint s", false },
        .{ bom ++ "rollback/* c */to s", false },
        .{ "explain rollback", false },
        .{ bom ++ "commit", false },
    }) |case| {
        for ([_]bool{ false, true }) |prepared| {
            try b.begin();
            try std.testing.expect(try rows(&b) >= 0);
            try a.exec("insert into t values (1)");
            try std.testing.expectError(error.Conflict, b.exec("insert into t values (2)"));
            const result = if (prepared) blk: {
                var stmt = try b.sqlite_db.prepare(case[0]);
                defer stmt.deinit();
                break :blk if (stmt.step()) |_| {} else |err| err;
            } else b.exec(case[0]);
            errdefer std.debug.print("{s}\n", .{case[0]});
            if (case[1]) {
                try result;
            } else {
                try std.testing.expectError(error.Conflict, result);
                try b.rollback();
            }
            _ = try rows(&b);
        }
    }
}

/// Everything SQLite accepts before the first word of a statement.
const sql_starts = [_][]const u8{ "", ";", "-- c\n", "/* c */", "\xef\xbb\xbf", ";/* c */", "\xef\xbb\xbf ; -- c\n ;" };

test "SQL that starts a transaction does so whatever stands before its first word (#684)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.create(&tmp);
    var a = try Database.open(paths.main);
    defer a.deinit();
    var b = try Database.open(paths.main);
    defer b.deinit();

    const Case = struct { words: []const u8, immediate: bool = false };
    for (sql_starts) |start| for ([_]Case{
        .{ .words = "begin" },
        .{ .words = "Begin/**/deferred" },
        .{ .words = "savepoint s" },
        .{ .words = "begin immediate", .immediate = true },
        .{ .words = "BEGIN/* c */EXCLUSIVE", .immediate = true },
    }) |case| {
        var buffer: [64]u8 = undefined;
        const sql = try std.fmt.bufPrintSentinel(&buffer, "{s}{s}", .{ start, case.words }, 0);
        errdefer std.debug.print("\"{f}\"\n", .{std.zig.fmtString(sql)});
        try b.exec(sql);
        try std.testing.expectEqualStrings(if (case.immediate) "declared" else "occ", strategy(&b));
        if (!case.immediate) {
            _ = try rows(&b);
            try a.exec("insert into t values (1)");
            try std.testing.expectError(error.Conflict, b.exec("insert into t values (2)"));
        }
        try b.exec("rollback");
    };
}

test "a reader's SQL transaction reads every member at the commit it started at (#683)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.create(&tmp);
    var writer = try Database.open(paths.main);
    defer writer.deinit();
    var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
    defer reader.deinit();

    var commits: usize = 0;
    // `first_read`: the transaction reads main before the commit, or nothing.
    for (sql_starts) |start| for ([_][]const u8{ "begin", "savepoint s", "begin immediate", "begin exclusive" }) |words| for ([_]bool{ true, false }) |first_read| {
        var buffer: [64]u8 = undefined;
        const sql = try std.fmt.bufPrintSentinel(&buffer, "{s}{s}", .{ start, words }, 0);
        errdefer std.debug.print("\"{f}\", first read {}\n", .{ std.zig.fmtString(sql), first_read });
        const before = try rows(&writer);
        try reader.exec(sql);
        if (first_read) try std.testing.expectEqual(before, try rows(&reader));
        commits += 1;
        var id_buffer: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buffer, "read-{d}", .{commits});
        try writer.begin();
        try writer.exec("insert into t values (1)");
        try writer.putVector("v", id, .{ .f32 = &.{ 1, 2 } });
        try writer.commit();
        try std.testing.expect(!try reader.hasVector("v", id));
        try std.testing.expectEqual(before, try rows(&reader));
        try std.testing.expectError(error.ReadOnly, reader.exec("insert into t values (3)"));
        try reader.exec(if (first_read) "rollback" else if (words[0] == 's') "release s" else "commit");
        try std.testing.expect(try reader.hasVector("v", id));
        try std.testing.expectEqual(before + 1, try rows(&reader));
    };
}

test "a commit whose snapshot another writer changed returns Conflict" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.create(&tmp);

    var a = try Database.open(paths.main);
    defer a.deinit();
    var b = try Database.open(paths.main);
    defer b.deinit();

    try b.begin();
    try b.exec("insert into t values (1)");
    try a.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    try std.testing.expectError(error.Conflict, b.commit());
    try std.testing.expectError(error.Conflict, b.exec("select 1"));
    try b.rollback();
    try std.testing.expectEqual(@as(i64, 0), try rows(&b));
    try std.testing.expect(try b.hasVector("v", "a"));
}

test "a conflicted transaction's notifications are discarded" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.create(&tmp);

    var a = try Database.open(paths.main);
    defer a.deinit();
    var b = try Database.open(paths.main);
    defer b.deinit();
    var subscription = try b.listen("changes");
    defer subscription.deinit();

    try b.begin();
    try b.notify("changes", "conflicted");
    try a.exec("insert into t values (1)");
    try std.testing.expectError(error.Conflict, b.exec("insert into t values (2)"));
    try b.rollback();
    try b.begin();
    try b.notify("changes", "committed");
    try b.exec("insert into t values (2)");
    try b.commit();

    var notification = (try subscription.tryReceive(std.testing.allocator)) orelse return error.TestExpectedNotification;
    defer notification.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("committed", notification.payload);
    try std.testing.expect(try subscription.tryReceive(std.testing.allocator) == null);
}

test "beginImmediate reserves every member: a second writer waits, then gets Busy" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.create(&tmp);

    var a = try Database.open(paths.main);
    defer a.deinit();
    var b = try Database.open(paths.main);
    defer b.deinit();
    try b.setBusyTimeout(50);

    try a.beginImmediate();
    try std.testing.expectEqualStrings("declared", strategy(&a));
    // A declared Zova call waits up to the busy timeout, then gets Busy.
    const start = std.Io.Clock.awake.now(io());
    try std.testing.expectError(error.Busy, b.putVector("v", "b", .{ .f32 = &.{ 1, 2 } }));
    try std.testing.expect(elapsedMs(start) >= 40);
    // So does a second beginImmediate.
    try std.testing.expectError(error.Busy, b.beginImmediate());
    try std.testing.expect(sqlite.c.sqlite3_get_autocommit(b.sqlite_db.handle) != 0);
    // An optimistic write waits for its first reservation as long, then
    // conflicts.
    try b.begin();
    try std.testing.expectError(error.Conflict, b.exec("insert into t values (2)"));
    try b.rollback();

    // Meanwhile the immediate transaction never conflicts.
    try a.exec("insert into t values (1)");
    try a.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    try a.commit();
    try b.putVector("v", "b", .{ .f32 = &.{ 1, 2 } });
    try std.testing.expectEqual(@as(i64, 1), try rows(&b));
}

test "an optimistic write to a member a prepared transaction holds returns Busy at once and keeps the transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.create(&tmp);

    var a = try Database.open(paths.main);
    defer a.deinit();
    var b = try Database.open(paths.main);
    defer b.deinit();
    try b.setBusyTimeout(5000);

    // Prepare through the CWAL connection: internal until P6 (#401).
    var xid: [16]u8 = @splat(0x6d);
    xid[0] = 1;
    const conn = a.cwal_conn.?;
    try conn.beginDeclared(1, 1);
    try conn.exec("insert into main.t values (1)");
    try conn.prepare(xid);

    try b.begin();
    try std.testing.expectEqualStrings("occ", strategy(&b));
    try b.putVector("v", "b", .{ .f32 = &.{ 1, 2 } });
    // Busy (#403), with no wait on the hold, not Conflict.
    const start = std.Io.Clock.awake.now(io());
    try std.testing.expectError(error.Busy, b.exec("insert into t values (2)"));
    try std.testing.expect(elapsedMs(start) < 1000);
    // The transaction stays open: a later statement runs, a write to the
    // held member gets Busy again, and the commit commits the rest.
    try std.testing.expect(sqlite.c.sqlite3_get_autocommit(b.sqlite_db.handle) == 0);
    try std.testing.expectEqualStrings("occ", strategy(&b));
    try std.testing.expectEqual(@as(i64, 0), try rows(&b));
    try std.testing.expectError(error.Busy, b.exec("insert into t values (3)"));
    try b.commit();

    try std.testing.expect((try conn.resolveOutcome(xid, true)).recorded);
    try std.testing.expectEqual(@as(i64, 1), try rows(&b));
    try std.testing.expect(try b.hasVector("v", "b"));
}

test "a strategy never changes within a transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.create(&tmp);

    var db = try Database.open(paths.main);
    defer db.deinit();

    // A Zova call inside a caller's transaction runs in that transaction.
    try db.begin();
    try db.kvPut("ns", "a", "1");
    try std.testing.expectEqualStrings("occ", strategy(&db));
    try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    try std.testing.expectEqualStrings("occ", strategy(&db));
    try db.savepoint("s");
    try db.exec("insert into t values (1)");
    try db.releaseSavepoint("s");
    try std.testing.expectEqualStrings("occ", strategy(&db));
    try db.commit();
    try std.testing.expectEqualStrings("none", strategy(&db));

    try db.beginImmediate();
    try db.kvPut("ns", "b", "2");
    try std.testing.expectEqualStrings("declared", strategy(&db));
    try db.commit();

    // SQL text starts transactions as the API does.
    try db.exec("begin");
    try std.testing.expectEqualStrings("occ", strategy(&db));
    try db.kvPut("ns", "c", "3");
    try std.testing.expectEqualStrings("occ", strategy(&db));
    try db.exec("commit");
    try db.exec("begin immediate");
    try std.testing.expectEqualStrings("declared", strategy(&db));
    try db.exec("rollback");
    try db.exec("savepoint s");
    try std.testing.expectEqualStrings("occ", strategy(&db));
    try db.exec("release s");
    try std.testing.expectEqualStrings("none", strategy(&db));
}

test "the 65th read-write handle of a set returns Busy" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.create(&tmp);

    var writers: [64]Database = undefined;
    var opened: usize = 0;
    defer for (writers[0..opened]) |*db| db.deinit();
    while (opened < writers.len) : (opened += 1) writers[opened] = try Database.open(paths.main);
    try std.testing.expectError(error.Busy, Database.open(paths.main));
    // Readers take no writer slot.
    var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
    defer reader.deinit();
    // A closed writer frees its slot.
    opened -= 1;
    writers[opened].deinit();
    var last = try Database.open(paths.main);
    defer last.deinit();
    try last.exec("insert into t values (1)");
}

test "a CWAL pool's writers begin optimistically and get Conflict, not a whole-set lock" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.create(&tmp);

    const pool = try Pool.open(std.testing.allocator, paths.main, .{ .reader_count = 1, .writer_count = 2 });
    defer pool.deinit() catch unreachable;
    try std.testing.expectEqual(@as(u32, 2), pool.writerCount());

    const first = try pool.acquireWriter(0);
    const second = try pool.acquireWriter(0);
    try std.testing.expectError(error.Busy, pool.acquireWriter(0));
    // Neither begin waits for the other's transaction.
    try first.begin();
    try second.begin();
    try std.testing.expectEqualStrings("occ", strategy(second));
    try first.exec("insert into t values (1)");
    try first.commit();
    try std.testing.expectError(error.Conflict, second.exec("insert into t values (2)"));
    try second.rollback();
    try second.exec("insert into t values (2)");

    // A writer released in Conflict is reset for its next checkout.
    try first.begin();
    try second.exec("insert into t values (3)");
    try std.testing.expectError(error.Conflict, first.exec("insert into t values (4)"));
    pool.release(first);
    pool.release(second);
    const again = try pool.acquireWriter(0);
    try again.exec("insert into t values (4)");
    try std.testing.expectEqual(@as(i64, 4), try rows(again));
    pool.release(again);
}

const VectorWriter = struct {
    fn run(db: *Database, base: usize, failure: *?anyerror) void {
        var id_buffer: [16]u8 = undefined;
        for (0..50) |i| {
            const id = std.fmt.bufPrint(&id_buffer, "{d}", .{base + i}) catch unreachable;
            db.putVector("v", id, .{ .f32 = &.{ 1, 2 } }) catch |err| {
                failure.* = err;
                return;
            };
        }
    }
};

test "a CWAL pool's writers run disjoint writes in parallel" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.create(&tmp);

    const pool = try Pool.open(std.testing.allocator, paths.main, .{ .reader_count = 1, .writer_count = 3 });
    defer pool.deinit() catch unreachable;

    // One writer holds main's reservation in a declared transaction; the
    // others write the vector store meanwhile, without waiting for it.
    const holder = try pool.acquireWriter(0);
    defer pool.release(holder);
    try holder.sqlite_db.beginDeclared(.member(0));
    try holder.exec("insert into main.t values (1)");

    var writers: [2]*Database = undefined;
    var failures: [2]?anyerror = .{ null, null };
    var threads: [2]std.Thread = undefined;
    for (&writers) |*w| w.* = try pool.acquireWriter(0);
    defer for (writers) |w| pool.release(w);
    for (&threads, writers, &failures, 0..) |*thread, w, *failure, i| thread.* = try std.Thread.spawn(.{}, VectorWriter.run, .{ w, i * 1000, failure });
    for (threads) |thread| thread.join();
    for (failures) |failure| if (failure) |err| return err;

    try holder.sqlite_db.commit();
    try std.testing.expectEqual(@as(i64, 1), try rows(holder));
    try std.testing.expectEqual(@as(i64, 100), try testingCount(holder, "select count(*) from vector_store._zova_vectors"));
}

test "a pool on plain WAL keeps one writer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "plain.zova");
    {
        var db = try testingCreatePlain(path);
        defer db.deinit();
        _ = try testingUseWal(&db);
    }
    try std.testing.expectError(error.InvalidArgument, Pool.open(std.testing.allocator, path, .{ .writer_count = 2 }));
    try std.testing.expectError(error.InvalidArgument, Pool.open(std.testing.allocator, path, .{ .writer_count = 65 }));
    const pool = try Pool.open(std.testing.allocator, path, .{ .writer_count = 1 });
    defer pool.deinit() catch unreachable;
    try std.testing.expectEqual(@as(u32, 1), pool.writerCount());
}

/// Copy the files of directory `from`, and of its subdirectories, to `to`,
/// as a file-level copy does: new files, so new inodes.
fn copyTree(from: []const u8, to: []const u8) !void {
    try std.Io.Dir.cwd().createDir(io(), to, .default_dir);
    var dir = try std.Io.Dir.cwd().openDir(io(), from, .{ .iterate = true });
    defer dir.close(io());
    var iterator = dir.iterate();
    while (try iterator.next(io())) |entry| {
        var from_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var to_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const source = try std.fmt.bufPrint(&from_buffer, "{s}/{s}", .{ from, entry.name });
        const destination = try std.fmt.bufPrint(&to_buffer, "{s}/{s}", .{ to, entry.name });
        switch (entry.kind) {
            .directory => try copyTree(source, destination),
            .file => try std.Io.Dir.cwd().copyFile(source, std.Io.Dir.cwd(), destination, io(), .{}),
            else => {},
        }
    }
}

test "a file-level copy with a live prepared sidecar refuses read-write opens, naming it, and the original resolves it (#407)" {
    if (!cwal_set.available) return error.SkipZigTest;
    const filesystem = @import("database/filesystem.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [4][std.fs.max_path_bytes]u8 = undefined;
    const orig = try testingDbPath(&buffers[0], tmp.sub_path[0..], "orig");
    const copy = try testingDbPath(&buffers[1], tmp.sub_path[0..], "copy");
    const main = try testingDbPath(&buffers[2], tmp.sub_path[0..], "orig/main.zova");
    const copied = try testingDbPath(&buffers[3], tmp.sub_path[0..], "copy/main.zova");
    try std.Io.Dir.cwd().createDir(io(), orig, .default_dir);
    {
        var db = try testingCreatePlain(main);
        defer db.deinit();
        _ = try testingUseWal(&db);
        try db.exec("create table t(x)");
        try db.setCommitProtocol(.cwal);
    }

    // Without a live sidecar, a copy is a set of its own and opens (X2).
    {
        var plain_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const plain_copy = try testingDbPath(&plain_buffer, tmp.sub_path[0..], "plain");
        try copyTree(orig, plain_copy);
        var plain_main_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const plain_main = try testingDbPath(&plain_main_buffer, tmp.sub_path[0..], "plain/main.zova");
        var db = try Database.open(plain_main);
        defer db.deinit();
        try db.exec("insert into t values (9)");
    }

    var xid: [16]u8 = @splat(0x6e);
    xid[0] = 2;
    const xid_hex = std.fmt.bytesToHex(xid, .lower);
    {
        var db = try Database.open(main);
        defer db.deinit();
        // Prepare through the CWAL connection: internal until P6 (#410).
        const conn = db.cwal_conn.?;
        try conn.beginDeclared(1, 1);
        try conn.exec("insert into main.t values (1)");
        try conn.prepare(xid);
    }
    try copyTree(orig, copy);

    try std.testing.expectError(error.CommitSetNeedsRepair, Database.open(copied));
    const detail = filesystem.takeDetail(error.CommitSetNeedsRepair) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, detail, &xid_hex) != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "another installation") != null);
    // A reader opens the copy, and sees the rows without the prepare.
    {
        var reader = try Database.openWithOptions(copied, .{ .read_only = true });
        defer reader.deinit();
        try std.testing.expectEqual(@as(i64, 0), try rows(&reader));
    }
    try std.testing.expectError(error.CommitSetNeedsRepair, Database.open(copied));

    var db = try Database.open(main);
    defer db.deinit();
    try std.testing.expect((try db.cwal_conn.?.resolveOutcome(xid, true)).recorded);
    try std.testing.expectEqual(@as(i64, 1), try rows(&db));
}

/// A CWAL set at `main` with one live prepared transaction, `xid`.
fn preparedSet(main: [:0]const u8, xid: [16]u8) !void {
    {
        var db = try testingCreatePlain(main);
        defer db.deinit();
        _ = try testingUseWal(&db);
        try db.exec("create table t(x)");
        try db.setCommitProtocol(.cwal);
    }
    var db = try Database.open(main);
    defer db.deinit();
    const conn = db.cwal_conn.?;
    try conn.beginDeclared(1, 1);
    try conn.exec("insert into main.t values (1)");
    try conn.prepare(xid);
}

/// A read-write open of `main` is refused: a live sidecar names another
/// installation.
fn expectAnotherInstallation(main: [:0]const u8) !void {
    const filesystem = @import("database/filesystem.zig");
    if (Database.open(main)) |opened| {
        var db = opened;
        db.deinit();
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(error.CommitSetNeedsRepair, err);
    const detail = filesystem.takeDetail(error.CommitSetNeedsRepair) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, detail, "another installation") != null);
}

test "a main file created again in place, with a live prepared sidecar, is another installation (#407)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    try preparedSet(main, @splat(0x71));
    const before = cwal.fileId(main.ptr).?;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io(), main, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(bytes);
    try std.Io.Dir.cwd().deleteFile(io(), main);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = main, .data = bytes });
    // A file system that reuses the inode number and reports no birth time
    // (fuse2fs, some network file systems) cannot tell the new file apart.
    const now = cwal.fileId(main.ptr).?;
    if (now.dev == before.dev and now.ino == before.ino and now.btime == 0) return error.SkipZigTest;
    try expectAnotherInstallation(main);
}

/// ext4 gives a file created in place of main main's inode number at once;
/// only the birth time differs. Recorded here as a sidecar whose birth time
/// is not main's: a read-write open refuses it as another installation's.
/// (The mutation is in `cwal/prepare_tests.zig`, built with test hooks.)
fn checkSidecarBirthTime() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
    const xid: [16]u8 = @splat(0x72);
    try preparedSet(main, xid);
    const sidecar = try std.fmt.bufPrint(&buffers[1], "{s}-prep/{s}.zprep", .{ main, &std.fmt.bytesToHex(xid, .lower) });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io(), sidecar, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(bytes);
    const btime = std.mem.readInt(u64, bytes[72..80], .little);
    if (btime == 0) return error.SkipZigTest;
    try std.testing.expectEqual(cwal.fileId(main.ptr).?.btime, btime);
    std.mem.writeInt(u64, bytes[72..80], btime +% 1, .little);
    const crc = std.hash.crc.@"CRC-32/ISCSI".hash(bytes[0 .. bytes.len - 4]);
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], crc, .little);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = sidecar, .data = bytes });
    try expectAnotherInstallation(main);
}

test "a prepared sidecar records main's birth time: one with another birth time is another installation's (#407)" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkSidecarBirthTime();
}
