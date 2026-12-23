//! The producer (#362): its lease, the commit wake-up, coalescing within
//! the minimum cut interval, stop, and the end of a run on an invalidated
//! history.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const os = @import("cwal/cwal.zig").os;
const replication = @import("replication.zig");
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
const test_child = @import("test_child.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const Database = zova.Database;
const Producer = replication.Producer;

fn open(path: [:0]const u8) !Database {
    return Database.openWithOptions(path, .{ .busy_timeout_ms = 5000 });
}

/// A replication-enabled set with table `t`, its streams started and
/// envelope 1 cut: the history adoption, the history's first commit (#402).
fn createSet(buf: []u8, tmp: *std.testing.TmpDir) ![:0]const u8 {
    const path = try testingDbPath(buf, tmp.sub_path[0..], "main.zova");
    {
        var db = try Database.create(path);
        defer db.deinit();
        try db.exec("create table t(x)");
        try db.enableReplication(.{});
    }
    var db = try open(path);
    defer db.deinit();
    try testing.expectEqual(@as(u64, 1), try cwal_set.replicationCut(db.cwal_conn.?));
    return path;
}

fn monotonicNs() u64 {
    return os.monotonicNs();
}

fn sleepMs(ms: u64) void {
    os.sleepUs(ms * 1000);
}

/// Wait until the history's last cut reaches `k`, 5 s at most.
fn waitForK(db: *Database, k: u64) !void {
    const start = monotonicNs();
    while ((try db.historyPosition()).k < k) {
        if (monotonicNs() - start > 5 * std.time.ns_per_s) return error.Timeout;
        sleepMs(5);
    }
}

/// Wait until every commit is cut, 5 s at most.
fn waitForAllCut(db: *Database) !Database.ReplicationStatus {
    const start = monotonicNs();
    while (true) {
        const status = try db.replicationStatus(testing.allocator);
        if (status.copy_lag_bytes == 0 and status.retained_bytes == 0) return status;
        if (monotonicNs() - start > 5 * std.time.ns_per_s) return error.Timeout;
        sleepMs(5);
    }
}

const Runner = struct {
    producer: *Producer,
    result: ?anyerror = null,
    thread: std.Thread = undefined,

    fn start(self: *Runner) !void {
        self.thread = try std.Thread.spawn(.{}, main, .{self});
    }

    fn main(self: *Runner) void {
        self.producer.run() catch |err| {
            self.result = err;
        };
    }
};

test "producer lease: one producer per set; status reports it; close frees it; a set without replication is misuse" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createSet(&buf, &tmp);

    var db = try open(path);
    defer db.deinit();
    try testing.expect(!(try db.replicationStatus(testing.allocator)).producer_running);
    // Enabling stored the default interval; set options replace it.
    try testing.expectEqual(Database.default_min_cut_interval_ms, (try cwal_set.replicationStatus(db.cwal_conn.?)).?.min_cut_interval_ms);
    try db.setReplicationOptions(.{ .min_cut_interval_ms = 7 });
    try testing.expectEqual(@as(u32, 7), (try cwal_set.replicationStatus(db.cwal_conn.?)).?.min_cut_interval_ms);

    var p = try Producer.open(path, .{});
    try testing.expectError(error.Busy, Producer.open(path, .{}));
    try testing.expect((try db.replicationStatus(testing.allocator)).producer_running);
    p.close();
    try testing.expect(!(try db.replicationStatus(testing.allocator)).producer_running);
    var again = try Producer.open(path, .{});
    again.close();

    var plain_buf: [std.fs.max_path_bytes]u8 = undefined;
    const plain = try testingDbPath(&plain_buf, tmp.sub_path[0..], "plain.zova");
    var plain_db = try Database.create(plain);
    plain_db.deinit();
    try testing.expectError(error.Misuse, Producer.open(plain, .{}));
}

test "producer: a commit wakes it; commits within the interval share one envelope; idle, it cuts nothing; stop wakes it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createSet(&buf, &tmp);

    var p = try Producer.open(path, .{ .min_cut_interval_ms = 1000 });
    defer p.close();
    var runner: Runner = .{ .producer = &p };
    try runner.start();
    var joined = false;
    defer if (!joined) {
        p.stop();
        runner.thread.join();
    };

    var db = try open(path);
    defer db.deinit();
    // Nothing committed since the adoption's cut: no cut.
    sleepMs(100);
    try testing.expectEqual(@as(u64, 1), (try db.historyPosition()).k);

    // The first commit is cut at once (no earlier cut of this producer to
    // wait for).
    const before_cut = monotonicNs();
    try db.exec("insert into t values (1)");
    try waitForK(&db, 2);
    // Five commits within the interval after that cut share envelope 3. Where
    // slow flushes make them take longer, each interval that passed meanwhile
    // allows one more envelope.
    var sql: [64]u8 = undefined;
    for (0..5) |i| try db.exec(try std.fmt.bufPrintSentinel(&sql, "insert into t values ({d})", .{i + 2}, 0));
    const intervals = (monotonicNs() - before_cut) / std.time.ns_per_s;
    const status = try waitForAllCut(&db);
    const last = (try db.historyPosition()).k;
    try testing.expect(last >= 3);
    try testing.expect(last <= 3 + intervals);
    // Idle past the interval: no further envelope.
    sleepMs(1200);
    try testing.expectEqual(last, (try db.historyPosition()).k);
    const envelope = try db.readEnvelope(testing.allocator, status.history_id, last);
    testing.allocator.free(envelope);

    // Stop wakes the idle wait well before its one-second check.
    const start = monotonicNs();
    p.stop();
    runner.thread.join();
    joined = true;
    try testing.expect(monotonicNs() - start < 900 * std.time.ns_per_ms);
    try testing.expectEqual(@as(?anyerror, null), runner.result);
}

test "producer: stop before run returns at once; an invalidated history ends the run" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createSet(&buf, &tmp);
    {
        var p = try Producer.open(path, .{});
        defer p.close();
        p.stop();
        try p.run();
    }

    var db = try open(path);
    defer db.deinit();
    try db.setReplicationOptions(.{ .copy_lag_limit_bytes = 1 });
    try db.exec("with recursive s(value) as (select 1 union all select value + 1 from s where value < 20) insert into t select randomblob(500) from s");
    db.cwal_conn.?.repl.?.fail_copy = true;
    _ = try db.checkpoint(.truncate);
    try testing.expect((try db.replicationStatus(testing.allocator)).invalidated);

    var p = try Producer.open(path, .{});
    defer p.close();
    try testing.expectError(error.ReplicationHistoryInvalidated, p.run());
}

test "commit wake-up: a commit on another handle wakes a waiter of the commit sequence" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createSet(&buf, &tmp);
    var waiter = try open(path);
    defer waiter.deinit();
    var writer = try open(path);
    defer writer.deinit();

    const Wait = struct {
        fn main(conn: *cwal_set.Conn, seen: u64, elapsed: *u64) void {
            const start = monotonicNs();
            // Without a wake-up this sleeps 10 s; Windows has none across
            // processes and polls.
            const poll_ns: u64 = if (os.has_wait_primitive) 10 * std.time.ns_per_s else 10 * std.time.ns_per_ms;
            cwal_set.waitCommit(conn, seen, 10 * std.time.ns_per_s, poll_ns);
            elapsed.* = monotonicNs() - start;
        }
    };
    var elapsed: u64 = 0;
    const seen = cwal_set.commitSeq(waiter.cwal_conn.?);
    const thread = try std.Thread.spawn(.{}, Wait.main, .{ waiter.cwal_conn.?, seen, &elapsed });
    sleepMs(100);
    try writer.exec("insert into t values (1)");
    thread.join();
    try testing.expect(elapsed < 5 * std.time.ns_per_s);
    try testing.expect(cwal_set.commitSeq(waiter.cwal_conn.?) != seen);
}

/// A child's body: it says when it has the lease, and cuts until killed.
fn produce(path: [:0]const u8) !void {
    var p = try Producer.open(path, .{ .min_cut_interval_ms = 10 });
    try test_child.parent.send("r");
    try p.run();
}

test "producer in another process: commits wake it; its lease is taken over after it is killed" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createSet(&buf, &tmp);

    var child = try cwal_child.spawn(produce, .{path}, .{});
    defer child.kill();
    var byte: [1]u8 = undefined;
    try child.receive(&byte);

    var db = try open(path);
    defer db.deinit();
    try testing.expect((try db.replicationStatus(testing.allocator)).producer_running);
    try testing.expectError(error.Busy, Producer.open(path, .{}));
    var sql: [64]u8 = undefined;
    for (0..3) |i| {
        try db.exec(try std.fmt.bufPrintSentinel(&sql, "insert into t values ({d})", .{i}, 0));
        try waitForK(&db, i + 1);
    }

    child.kill();
    try testing.expect(!(try db.replicationStatus(testing.allocator)).producer_running);
    var p = try Producer.open(path, .{});
    p.close();
}
