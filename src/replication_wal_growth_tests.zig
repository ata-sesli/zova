//! #590: a member's WAL must stay bounded under a steady writer.
//!
//! CWAL checkpoints a member before a write transaction once its WAL holds
//! `autocheckpoint` (1000) frames no checkpoint copied, and at most once per
//! 1000 frames (`Conn.autoCheckpoint`, #348). SQLite restarts the WAL only at
//! the next write transaction's begin, and only if the WAL is then fully
//! checkpointed and it can take read slots 1..4 exclusive. A refusal at that
//! moment is not retried for another 1000 frames, so a refusal at nearly
//! every attempt makes the WAL grow without bound:
//! - on a replication source, the gate (#360 G1) refuses while the history
//!   has not copied every frame, or while the producer holds the state lock;
//! - on any CWAL set, a standby included, a reader whose snapshot is open at
//!   that moment holds a read slot.
//! So the writer escalates to a TRUNCATE checkpoint once a WAL holds four
//! autocheckpoint sizes since its last restart (`Conn.autoCheckpoint`), and
//! waits longer for readers after each try that they refused.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const replication = @import("replication.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const Database = zova.Database;

/// Commits each test makes: about 12 checkpoint intervals of 1000 frames.
const commits = 12_000;
/// The bound: six checkpoint intervals of 4 KiB frames. A set without the
/// defect stays near one interval (4 MiB); with it, the WAL holds every
/// frame of the run (about 50 MiB).
pub const wal_bound = 6 * 1000 * (4096 + 24);

fn open(path: [:0]const u8) !Database {
    return Database.openWithOptions(path, .{ .busy_timeout_ms = 5000 });
}

fn fileSize(path: []const u8) u64 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return 0;
    const fd = std.c.open(z, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return 0;
    defer _ = std.c.close(fd);
    const end = std.c.lseek(fd, 0, std.c.SEEK.END);
    return if (end < 0) 0 else @intCast(end);
}

/// A set with table `t` at `<tmp>/main.zova`; with replication, its streams
/// started and envelope 1 cut.
fn createSet(buf: []u8, tmp: *std.testing.TmpDir, replicated: bool) ![:0]const u8 {
    const path = try testingDbPath(buf, tmp.sub_path[0..], "main.zova");
    {
        var db = try Database.create(path);
        defer db.deinit();
        try db.exec("create table t(x)");
        if (replicated) try db.enableReplication(.{});
    }
    if (replicated) {
        var db = try open(path);
        defer db.deinit();
        _ = try cwal_set.replicationCut(db.cwal_conn.?);
    }
    return path;
}

/// Main's WAL: `-zwal` while replication protects the set.
fn walPath(buf: []u8, path: []const u8, replicated: bool) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}-{s}", .{ path, if (replicated) "zwal" else "wal" });
}

/// `commits` one-row commits of a 1000-byte blob; `after(i)` runs after
/// commit i. Returns main's largest WAL size.
fn write(db: *Database, wal: []const u8, ctx: anytype, comptime after: fn (@TypeOf(ctx), usize) anyerror!void) !u64 {
    var peak: u64 = 0;
    for (0..commits) |i| {
        try db.exec("insert into t values (randomblob(1000))");
        try after(ctx, i);
        peak = @max(peak, fileSize(wal));
    }
    return peak;
}

fn expectBounded(what: []const u8, peak: u64) !void {
    if (peak > wal_bound) {
        std.debug.print("#590 {s}: WAL peak {d} KiB, bound {d} KiB\n", .{ what, peak / 1024, wal_bound / 1024 });
        return error.TestUnexpectedResult;
    }
}

fn cutEvery10(db: *Database, i: usize) !void {
    if (i % 10 == 9) _ = try cwal_set.replicationCut(db.cwal_conn.?);
}

/// Main's largest WAL on a source that cuts every 10 commits, so its copy
/// lag never exceeds 9 commits; nothing reads. Also the no-auto-truncate
/// mutation's check (src/replication_crash_tests.zig).
pub fn sourceCutEvery10Peak() !u64 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createSet(&buf, &tmp, true);
    var wal_buf: [std.fs.max_path_bytes]u8 = undefined;
    const wal = try walPath(&wal_buf, path, true);

    var db = try open(path);
    defer db.deinit();
    return write(&db, wal, &db, cutEvery10);
}

test "#590: a source's WAL stays bounded when the history copies all but the last few commits" {
    if (!cwal_set.available) return error.SkipZigTest;
    try expectBounded("cut every 10 commits", try sourceCutEvery10Peak());
}

fn noop(_: void, _: usize) !void {}

const ProducerThread = struct {
    producer: replication.Producer,
    result: ?anyerror = null,
    thread: std.Thread = undefined,

    fn main(self: *ProducerThread) void {
        self.producer.run() catch |err| {
            self.result = err;
        };
    }
};

test "#590: a source's WAL stays bounded while the producer runs" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createSet(&buf, &tmp, true);
    var wal_buf: [std.fs.max_path_bytes]u8 = undefined;
    const wal = try walPath(&wal_buf, path, true);

    var p: ProducerThread = .{ .producer = try replication.Producer.open(path, .{}) };
    p.thread = try std.Thread.spawn(.{}, ProducerThread.main, .{&p});
    var db = try open(path);
    defer db.deinit();
    const peak = write(&db, wal, {}, noop);
    p.producer.stop();
    p.thread.join();
    p.producer.close();
    if (p.result) |err| return err;
    const st = try db.replicationStatus(testing.allocator);
    // The producer kept up: the copy lag is far below the 1 GiB limit.
    try testing.expect(st.invalidated == false);
    try expectBounded("producer running", try peak);
}

const ReaderThread = struct {
    path: [:0]const u8,
    /// How long each transaction stays open after its read.
    hold_ms: u64,
    stop: std.atomic.Value(bool) = .init(false),
    reads: usize = 0,
    /// The longest transaction, in ms.
    longest: u64 = 0,
    result: ?anyerror = null,
    thread: std.Thread = undefined,

    fn main(self: *ReaderThread) void {
        self.loop() catch |err| {
            self.result = err;
        };
    }

    /// Back-to-back read transactions, as a standby's readers run them.
    fn loop(self: *ReaderThread) !void {
        var db = try Database.openWithOptions(self.path, .{ .read_only = true, .busy_timeout_ms = 5000 });
        defer db.deinit();
        while (!self.stop.load(.seq_cst)) {
            const start = monotonicMs();
            try db.begin();
            var stmt = try db.sqlite_db.prepare("select count(*) from t");
            _ = stmt.step() catch |err| {
                stmt.deinit();
                db.rollback() catch {};
                return err;
            };
            stmt.deinit();
            if (self.hold_ms != 0) _ = std.c.nanosleep(&.{ .sec = 0, .nsec = @intCast(self.hold_ms * std.time.ns_per_ms) }, null);
            try db.commit();
            self.reads += 1;
            self.longest = @max(self.longest, monotonicMs() - start);
        }
    }
};

fn expectBoundedUnderReader(what: []const u8, hold_ms: u64) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createSet(&buf, &tmp, false);
    var wal_buf: [std.fs.max_path_bytes]u8 = undefined;
    const wal = try walPath(&wal_buf, path, false);

    var r: ReaderThread = .{ .path = path, .hold_ms = hold_ms };
    r.thread = try std.Thread.spawn(.{}, ReaderThread.main, .{&r});
    var db = try open(path);
    defer db.deinit();
    const peak = write(&db, wal, {}, noop);
    r.stop.store(true, .seq_cst);
    r.thread.join();
    if (r.result) |err| return err;
    try testing.expect(r.reads > 0);
    expectBounded(what, try peak) catch |err| {
        const st = db.cwal_conn.?.stats;
        std.debug.print("#590 {s}: {d} reads, longest {d} ms; {d} TRUNCATEs, {d} refused, {d} ms in checkpoints\n", .{ what, r.reads, r.longest, st.auto_truncates, st.auto_truncate_busy, st.auto_checkpoint_ns / std.time.ns_per_ms });
        return err;
    };
}

test "#590: a CWAL set's WAL stays bounded under a continuous reader" {
    if (!cwal_set.available) return error.SkipZigTest;
    try expectBoundedUnderReader("continuous reader", 0);
}

// Each read outlasts the first wait of an escalation
// (`auto_truncate_wait_ms`).
test "#590: a CWAL set's WAL stays bounded under a continuous reader with 30 ms transactions" {
    if (!cwal_set.available) return error.SkipZigTest;
    try expectBoundedUnderReader("continuous 30 ms reader", 30);
}

// Each checkpoint's own sync outlasts the longest wait for readers
// (`auto_truncate_max_wait_ms`), as on a slow drive.
test "#590: a CWAL set's WAL stays bounded under a continuous reader when a sync takes 300 ms" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal.test_delay.db_sync_delay_us = 300_000;
    defer cwal.test_delay.db_sync_delay_us = 0;
    try expectBoundedUnderReader("continuous 30 ms reader, 300 ms syncs", 30);
}

/// Two reads, one right after the other.
const TwoReads = struct {
    path: [:0]const u8,
    hold_ms: u64,
    open: std.atomic.Value(bool) = .init(false),
    result: ?anyerror = null,

    fn main(self: *TwoReads) void {
        self.loop() catch |err| {
            self.result = err;
        };
        self.open.store(true, .seq_cst);
    }

    fn loop(self: *TwoReads) !void {
        var db = try Database.openWithOptions(self.path, .{ .read_only = true, .busy_timeout_ms = 5000 });
        defer db.deinit();
        for (0..2) |_| {
            try db.begin();
            var stmt = try db.sqlite_db.prepare("select count(*) from t");
            defer stmt.deinit();
            _ = try stmt.step();
            stmt.reset() catch {};
            self.open.store(true, .seq_cst);
            _ = std.c.nanosleep(&.{ .sec = @intCast(self.hold_ms / 1000), .nsec = @intCast(self.hold_ms % 1000 * std.time.ns_per_ms) }, null);
            try db.commit();
        }
    }
};

// The first read keeps the newest frames from being copied, so the second
// holds a read mark too. Each is shorter than the try's wait, both together
// are longer. Long times, so that a slow machine keeps that order.
test "#590: a try outlasts the read open at its start and the one after it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createSet(&buf, &tmp, false);
    var wal_buf: [std.fs.max_path_bytes]u8 = undefined;
    const wal = try walPath(&wal_buf, path, false);

    var db = try open(path);
    defer db.deinit();
    const conn = db.cwal_conn.?;
    {
        // An open read keeps the WAL from restarting meanwhile.
        var pin = try Database.openWithOptions(path, .{ .read_only = true, .busy_timeout_ms = 5000 });
        defer pin.deinit();
        try pin.begin();
        var stmt = try pin.sqlite_db.prepare("select count(*) from t");
        _ = try stmt.step();
        stmt.deinit();
        for (0..1500) |_| try db.exec("insert into t values (randomblob(1000))");
        try pin.commit();
    }
    // No checkpoint until the reads run.
    conn.autocheckpoint = 0;

    var reads: TwoReads = .{ .path = path, .hold_ms = 1400 };
    const thread = try std.Thread.spawn(.{}, TwoReads.main, .{&reads});
    while (!reads.open.load(.seq_cst)) _ = std.c.nanosleep(&.{ .sec = 0, .nsec = std.time.ns_per_ms }, null);
    // Past the first read's snapshot.
    const committed = db.exec("insert into t values (1)");
    // The next write escalates, as after tries that readers refused.
    conn.auto_truncate_wal[0] = .{ .salt = conn.auto_checkpoint_wal[0].salt };
    conn.auto_truncate_wait[0] = 2000;
    conn.autocheckpoint = 100;
    const st = conn.stats;
    const written = db.exec("insert into t values (2)");
    const size = fileSize(wal);
    thread.join();
    if (reads.result) |err| return err;
    try committed;
    try written;
    try testing.expectEqual(st.auto_truncates + 1, conn.stats.auto_truncates);
    try testing.expectEqual(st.auto_truncate_busy, conn.stats.auto_truncate_busy);
    try testing.expect(size < 100 * (4096 + 24));
}

// Nothing can restart the WAL while this read is open. The writer may wait
// for it once per wait length up to the longest, then once per pause.
test "#590: a read that stays open makes the writer wait only a few times" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createSet(&buf, &tmp, false);
    var wal_buf: [std.fs.max_path_bytes]u8 = undefined;
    const wal = try walPath(&wal_buf, path, false);

    var db = try open(path);
    defer db.deinit();
    try db.exec("insert into t values (1)");
    var reader = try Database.openWithOptions(path, .{ .read_only = true, .busy_timeout_ms = 5000 });
    defer reader.deinit();
    try reader.begin();
    var stmt = try reader.sqlite_db.prepare("select count(*) from t");
    _ = try stmt.step();
    stmt.deinit();

    const Conn = @TypeOf(db.cwal_conn.?.*);
    const start = monotonicMs();
    _ = try write(&db, wal, {}, noop);
    const pauses = (monotonicMs() - start) / Conn.auto_truncate_pause_ms;
    try reader.commit();
    const st = db.cwal_conn.?.stats;
    try testing.expectEqual(st.auto_truncates, st.auto_truncate_busy);
    // 10, 20, 40, 80, 160 and 250 ms.
    try testing.expect(st.auto_truncates >= 6);
    try testing.expect(st.auto_truncates <= 6 + pauses);
}

fn monotonicMs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @intCast(ts.sec * std.time.ms_per_s + @divTrunc(ts.nsec, std.time.ns_per_ms));
}
