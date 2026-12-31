//! Behavior tests of the one-writer, N-reader pool (pool.zig).

const std = @import("std");
const zova = @import("zova.zig");
const pool_impl = @import("pool.zig");
const sqlite = @import("sqlite.zig");

const Database = zova.Database;
const Pool = pool_impl.Pool;
const testingCount = @import("zova_test_support.zig").testingCount;
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn now() std.Io.Timestamp {
    return std.Io.Clock.awake.now(io());
}

fn elapsedMs(start: std.Io.Timestamp) i64 {
    return @intCast(@divTrunc(start.durationTo(now()).toNanoseconds(), std.time.ns_per_ms));
}

fn sleepMs(ms: i64) void {
    std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(ms), .clock = .awake }, io()) catch {};
}

/// Create a database with one `records` row and return its path.
fn createDatabase(buffer: []u8, sub_path: []const u8) ![:0]u8 {
    const path = try testingDbPath(buffer, sub_path, "pool.zova");
    var db = try Database.create(path);
    defer db.deinit();
    try db.exec("create table records(id integer primary key, body text not null)");
    try db.exec("insert into records(body) values('seed')");
    return path;
}

fn busyTimeout(db: *Database) !i64 {
    return testingCount(db, "pragma busy_timeout");
}

test "pool readers read in parallel while the writer holds an open transaction" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createDatabase(&buffer, tmp.sub_path[0..]);

    const pool = try Pool.open(std.testing.allocator, path, .{ .reader_count = 3 });
    defer pool.deinit() catch unreachable;
    try std.testing.expectEqual(@as(u32, 3), pool.readerCount());

    const writer = try pool.acquireWriter(0);
    try writer.begin();
    try writer.exec("insert into records(body) values('uncommitted')");

    // Every reader is checked out at once by its own thread, and each sees
    // the last committed state while the writer transaction stays open.
    const Worker = struct {
        fn run(p: *Pool, ready: *std.atomic.Value(u32), seen: *i64, failed: *bool) void {
            const reader = p.acquireReader(1000) catch {
                failed.* = true;
                return;
            };
            defer p.release(reader);
            _ = ready.fetchAdd(1, .acq_rel);
            // Hold the reader until all three are out, so the reads overlap.
            while (ready.load(.acquire) < 3) std.atomic.spinLoopHint();
            seen.* = testingCount(reader, "select count(*) from records") catch -1;
        }
    };
    var ready = std.atomic.Value(u32).init(0);
    var seen = [_]i64{ 0, 0, 0 };
    var failed = [_]bool{ false, false, false };
    var threads: [3]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, Worker.run, .{ pool, &ready, &seen[i], &failed[i] });
    for (threads) |thread| thread.join();
    for (seen, failed) |count, fail| {
        try std.testing.expect(!fail);
        try std.testing.expectEqual(@as(i64, 1), count);
    }

    try writer.commit();
    pool.release(writer);
    const reader = try pool.acquireReader(0);
    defer pool.release(reader);
    try std.testing.expectEqual(@as(i64, 2), try testingCount(reader, "select count(*) from records"));
}

test "pool checkout waits for a released reader and times out when none frees" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createDatabase(&buffer, tmp.sub_path[0..]);

    const pool = try Pool.open(std.testing.allocator, path, .{ .reader_count = 1 });
    defer pool.deinit() catch unreachable;

    const held = try pool.acquireReader(0);
    try std.testing.expectError(error.Busy, pool.acquireReader(0));
    const start = now();
    try std.testing.expectError(error.Busy, pool.acquireReader(50));
    try std.testing.expect(elapsedMs(start) >= 40);

    // A checkout without a timeout waits until the reader comes back.
    const Waiter = struct {
        fn run(p: *Pool, got: *std.atomic.Value(bool)) void {
            const reader = p.acquireReader(null) catch return;
            got.store(true, .release);
            p.release(reader);
        }
    };
    var got = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{ pool, &got });
    sleepMs(30);
    try std.testing.expect(!got.load(.acquire));
    pool.release(held);
    thread.join();
    try std.testing.expect(got.load(.acquire));
}

test "pool writer is exclusive and its immediate begin takes the write lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createDatabase(&buffer, tmp.sub_path[0..]);

    const pool = try Pool.open(std.testing.allocator, path, .{ .reader_count = 1 });
    defer pool.deinit() catch unreachable;

    const writer = try pool.acquireWriter(0);
    try std.testing.expectError(error.Busy, pool.acquireWriter(0));
    try std.testing.expectError(error.Busy, pool.acquireWriter(20));

    // Another connection cannot take the write lock even though the
    // transaction has not written yet.
    try writer.beginImmediate();
    var other = try Database.open(path);
    defer other.deinit();
    try std.testing.expectError(error.Busy, other.beginImmediate());
    try writer.rollback();
    try other.beginImmediate();
    try other.rollback();
    pool.release(writer);

    const again = try pool.acquireWriter(0);
    pool.release(again);
}

test "pool release rolls back a transaction left open" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createDatabase(&buffer, tmp.sub_path[0..]);

    const pool = try Pool.open(std.testing.allocator, path, .{ .reader_count = 1 });
    defer pool.deinit() catch unreachable;

    const writer = try pool.acquireWriter(0);
    try writer.begin();
    try writer.exec("insert into records(body) values('abandoned')");
    pool.release(writer);

    const reader = try pool.acquireReader(0);
    try reader.begin();
    try std.testing.expectEqual(@as(i64, 1), try testingCount(reader, "select count(*) from records"));
    pool.release(reader);

    const back = try pool.acquireWriter(0);
    defer pool.release(back);
    try std.testing.expect(sqlite.c.sqlite3_get_autocommit(back.sqlite_db.handle) != 0);
    try std.testing.expectEqual(@as(i64, 1), try testingCount(back, "select count(*) from records"));
    const again = try pool.acquireReader(0);
    defer pool.release(again);
    try std.testing.expect(sqlite.c.sqlite3_get_autocommit(again.sqlite_db.handle) != 0);
}

test "pool readers are read-only and every handle gets the busy timeout" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createDatabase(&buffer, tmp.sub_path[0..]);

    {
        const pool = try Pool.open(std.testing.allocator, path, .{ .reader_count = 2 });
        defer pool.deinit() catch unreachable;
        const reader = try pool.acquireReader(0);
        defer pool.release(reader);
        try std.testing.expectError(error.ReadOnly, reader.exec("insert into records(body) values('no')"));
        try std.testing.expectEqual(@as(i64, pool_impl.default_busy_timeout_ms), try busyTimeout(reader));
        const writer = try pool.acquireWriter(0);
        defer pool.release(writer);
        try std.testing.expectEqual(@as(i64, pool_impl.default_busy_timeout_ms), try busyTimeout(writer));
        try writer.exec("insert into records(body) values('yes')");
    }
    {
        const pool = try Pool.open(std.testing.allocator, path, .{ .reader_count = 1, .read_only = true, .busy_timeout_ms = 250 });
        defer pool.deinit() catch unreachable;
        const writer = try pool.acquireWriter(0);
        defer pool.release(writer);
        try std.testing.expectEqual(@as(i64, 250), try busyTimeout(writer));
        try std.testing.expectError(error.ReadOnly, writer.exec("insert into records(body) values('no')"));
    }
}

test "pool refuses in-memory databases, bad reader counts, and closing while checked out" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createDatabase(&buffer, tmp.sub_path[0..]);

    try std.testing.expectError(error.InvalidArgument, Pool.open(std.testing.allocator, ":memory:", .{}));
    try std.testing.expectError(error.InvalidArgument, Pool.open(std.testing.allocator, path, .{ .reader_count = pool_impl.max_reader_count + 1 }));

    const pool = try Pool.open(std.testing.allocator, path, .{});
    try std.testing.expectEqual(pool_impl.default_reader_count, pool.readerCount());
    const reader = try pool.acquireReader(0);
    try std.testing.expectError(error.Misuse, pool.setObjectCompression(.lz4));
    try std.testing.expectError(error.Misuse, pool.deinit());
    pool.release(reader);
    try pool.setObjectCompression(.lz4);
    const writer = try pool.acquireWriter(0);
    try std.testing.expectEqual(zova.ObjectCompression.lz4, writer.objectCompression());
    pool.release(writer);
    try pool.deinit();
}

test "a pool that closes leaves no WAL file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createDatabase(&buffer, tmp.sub_path[0..]);
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store = try testingDbPath(&store_buffer, tmp.sub_path[0..], "store.zova");
    try zova.createVectorStore(store);
    {
        var db = try Database.open(path);
        defer db.deinit();
        try db.bindVectorStore(store);
        try db.exec("create table vector_store.x(a)");
    }
    {
        const pool = try Pool.open(std.testing.allocator, path, .{ .reader_count = 2, .writer_count = 2 });
        defer pool.deinit() catch unreachable;
        const writer = try pool.acquireWriter(0);
        try writer.exec("begin; insert into records(body) values('a'); insert into vector_store.x values(1); commit");
        pool.release(writer);
        const reader = try pool.acquireReader(0);
        try std.testing.expectEqual(@as(i64, 2), try testingCount(reader, "select count(*) from records"));
        pool.release(reader);
        try tmp.dir.access(io(), "pool.zova-wal", .{});
    }
    for ([_][]const u8{ "pool.zova-wal", "store.zova-wal" }) |name| try std.testing.expectError(error.FileNotFound, tmp.dir.access(io(), name, .{}));
}

test "pool handles share notifications, delivered after commit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createDatabase(&buffer, tmp.sub_path[0..]);

    const pool = try Pool.open(std.testing.allocator, path, .{ .reader_count = 2 });
    defer pool.deinit() catch unreachable;
    // A pool subscription keeps no handle checked out; a reader subscription
    // lives on a checked-out reader.
    var pool_sub = try pool.listen("records");
    defer pool_sub.deinit();
    const reader = try pool.acquireReader(0);
    defer pool.release(reader);
    var reader_sub = try reader.listen("records");
    defer reader_sub.deinit();

    const writer = try pool.acquireWriter(0);
    try writer.begin();
    try writer.exec("insert into records(body) values('announced')");
    try writer.notify("records", "inserted");
    try std.testing.expectEqual(@as(?zova.Notification, null), try pool_sub.tryReceive(std.testing.allocator));
    try std.testing.expectEqual(@as(?zova.Notification, null), try reader_sub.tryReceive(std.testing.allocator));
    try writer.commit();

    var sequence: u64 = 0;
    for ([_]*zova.NotificationSubscription{ &pool_sub, &reader_sub }) |sub| {
        var note = (try sub.tryReceive(std.testing.allocator)).?;
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("inserted", note.payload);
        if (sequence == 0) sequence = note.sequence;
        try std.testing.expectEqual(sequence, note.sequence);
    }
    try std.testing.expectEqual(@as(i64, 2), try testingCount(reader, "select count(*) from records"));

    // A rolled-back notification reaches nobody, and a notification from SQL
    // on the writer crosses handles like one from the API.
    try writer.begin();
    try writer.notify("records", "rolled back");
    try writer.rollback();
    try writer.begin();
    try writer.exec("select zova_notify('records', 'from sql')");
    try writer.commit();
    pool.release(writer);
    {
        var note = (try pool_sub.tryReceive(std.testing.allocator)).?;
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("from sql", note.payload);
    }
    try std.testing.expectEqual(@as(?zova.Notification, null), try pool_sub.tryReceive(std.testing.allocator));
}

test "a pool handle passes no pending notification to its next user" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createDatabase(&buffer, tmp.sub_path[0..]);
    const pool = try Pool.open(std.testing.allocator, path, .{ .reader_count = 1 });
    defer pool.deinit() catch unreachable;
    var sub = try pool.listen("records");
    defer sub.deinit();

    // Ended by SQL text, left open, and ended where Zova sees nothing.
    for (0..3) |end| {
        const writer = try pool.acquireWriter(0);
        try writer.begin();
        try writer.notify("records", "lost");
        switch (end) {
            0 => try writer.exec("rollback"),
            1 => {},
            else => try std.testing.expectEqual(@as(c_int, sqlite.c.SQLITE_OK), sqlite.c.sqlite3_exec(writer.sqlite_db.handle, "rollback", null, null, null)),
        }
        pool.release(writer);

        const next = try pool.acquireWriter(0);
        defer pool.release(next);
        try next.notify("records", "now");
        var note = (try sub.tryReceive(std.testing.allocator)) orelse return error.TestMissingNotification;
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("now", note.payload);
        try next.begin();
        try next.commit();
        try std.testing.expectEqual(@as(?zova.Notification, null), try sub.tryReceive(std.testing.allocator));
    }
}

test "pool notifications publish and receive from several threads at once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createDatabase(&buffer, tmp.sub_path[0..]);

    const pool = try Pool.open(std.testing.allocator, path, .{ .reader_count = 3 });
    defer pool.deinit() catch unreachable;
    var sub = try pool.listen("ticks");
    defer sub.deinit();

    // Three reader threads publish outside transactions (delivered at once)
    // while this thread receives. 600 notifications fit in one queue, so
    // none is dropped.
    const per_thread = 200;
    const Worker = struct {
        fn run(p: *Pool, failures: *std.atomic.Value(u32)) void {
            const reader = p.acquireReader(1000) catch {
                _ = failures.fetchAdd(1, .acq_rel);
                return;
            };
            defer p.release(reader);
            for (0..per_thread) |_| reader.notify("ticks", "tick") catch {
                _ = failures.fetchAdd(1, .acq_rel);
                return;
            };
        }
    };
    var failures = std.atomic.Value(u32).init(0);
    var threads: [3]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Worker.run, .{ pool, &failures });

    var seen = std.AutoHashMap(u64, void).init(std.testing.allocator);
    defer seen.deinit();
    while (seen.count() < 3 * per_thread and failures.load(.acquire) == 0) {
        var note = (try sub.tryReceive(std.testing.allocator)) orelse {
            std.atomic.spinLoopHint();
            continue;
        };
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(u64, 0), note.dropped_before);
        try std.testing.expect(!(try seen.getOrPut(note.sequence)).found_existing);
    }
    for (threads) |thread| thread.join();
    try std.testing.expectEqual(@as(u32, 0), failures.load(.acquire));
    try std.testing.expectEqual(@as(u32, 3 * per_thread), seen.count());
    try std.testing.expectEqual(@as(?zova.Notification, null), try sub.tryReceive(std.testing.allocator));
}
