//! Threaded multi-handle stress test (issue #265).
//!
//! For each configuration (a single file and a bound set)
//! a pool runs one writer thread, N reader threads and one notification
//! thread for a fixed time. The writer commits generations (see
//! stress_common.zig); readers check each read transaction against the model;
//! the notification thread checks that every committed generation is
//! announced once, in order. After the run the set is reopened and verified.
//!
//! Usage: zova-stress-threads <empty dir> [seconds per config] [readers] [seed]
//! Exit status 0 when every invariant held, 1 on a violation.

const std = @import("std");
const zova = @import("zova");
const common = @import("stress_common.zig");

const allocator = std.heap.c_allocator;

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
    io().sleep(.fromMilliseconds(ms), .awake) catch {};
}

const Run = struct {
    pool: *zova.Pool,
    seed: u64,
    stop: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    committed: std.atomic.Value(u64) = .init(0),
    /// Highest generation the writer has started; set before its commit, so
    /// a reader can never see a head above it.
    started: std.atomic.Value(u64) = .init(0),
    writer_retries: std.atomic.Value(u64) = .init(0),
    reads: std.atomic.Value(u64) = .init(0),
    reader_busy: std.atomic.Value(u64) = .init(0),
    notifications: std.atomic.Value(u64) = .init(0),
    /// Last generation announced to the pool subscription.
    notified: std.atomic.Value(u64) = .init(0),
    /// Set after the writer thread is joined: the notification thread then
    /// drains the queue and stops.
    writer_done: std.atomic.Value(bool) = .init(false),
    message: [320]u8 = undefined,
    message_len: usize = 0,

    /// Record the first failure and stop every thread. The message is read
    /// only after the threads are joined.
    fn fail(self: *Run, comptime fmt: []const u8, args: anytype) void {
        if (self.failed.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
            self.message_len = if (std.fmt.bufPrint(&self.message, fmt, args)) |written| written.len else |_| self.message.len;
        }
        self.stop.store(true, .release);
    }

    fn running(self: *Run) bool {
        return !self.stop.load(.acquire);
    }
};

fn isLockError(err: anyerror) bool {
    return err == error.Busy or err == error.BusySnapshot or err == error.Locked;
}

fn writerMain(run: *Run) void {
    writerLoop(run) catch |err| run.fail("writer: {s}", .{@errorName(err)});
}

fn writerLoop(run: *Run) !void {
    const db = try run.pool.acquireWriter(null);
    defer run.pool.release(db);
    const payload_buffer = try allocator.alloc(u8, common.payload_buffer_len);
    defer allocator.free(payload_buffer);
    var gen: u64 = 1;
    while (run.running()) {
        run.started.store(gen, .release);
        writeOne(db, run.seed, gen, payload_buffer) catch |err| {
            db.rollback() catch {};
            if (!isLockError(err)) return err;
            _ = run.writer_retries.fetchAdd(1, .monotonic);
            continue;
        };
        run.committed.store(gen, .release);
        // The model needs this write before generation gen + 1.
        while (true) {
            common.writeStoreOnly(db, gen) catch |err| {
                if (!isLockError(err)) return err;
                _ = run.writer_retries.fetchAdd(1, .monotonic);
                continue;
            };
            break;
        }
        gen += 1;
        if (gen % 256 == 0) {
            _ = db.checkpoint(.passive) catch |err| if (!isLockError(err)) return err;
        }
    }
}

fn writeOne(db: *zova.Database, seed: u64, gen: u64, payload_buffer: []u8) !void {
    try db.begin();
    try common.writeGeneration(db, seed, gen, payload_buffer);
    try db.commit();
}

fn readerMain(run: *Run, index: u32) void {
    readerLoop(run, index) catch |err| run.fail("reader {d}: {s}", .{ index, @errorName(err) });
}

fn readerLoop(run: *Run, index: u32) !void {
    const db = try run.pool.acquireReader(null);
    defer run.pool.release(db);
    const payload_buffer = try allocator.alloc(u8, common.payload_buffer_len);
    defer allocator.free(payload_buffer);
    var prng = std.Random.DefaultPrng.init(run.seed +% index);
    var violation: common.Violation = .{};
    var last_head: u64 = 0;
    while (run.running()) {
        const head = readOne(db, run, prng.random(), payload_buffer, &violation) catch |err| {
            db.rollback() catch {};
            if (err == error.StressViolation) return run.fail("reader {d}: {s}", .{ index, violation.text() });
            if (!isLockError(err)) return err;
            _ = run.reader_busy.fetchAdd(1, .monotonic);
            continue;
        };
        // Commits only add generations, so the head a handle sees never
        // moves back.
        if (head < last_head) return run.fail("reader {d}: head moved back from {d} to {d}", .{ index, last_head, head });
        // A head above the generation the writer has started was never
        // written.
        const started = run.started.load(.acquire);
        if (head > started) return run.fail("reader {d}: head {d} ahead of started {d}", .{ index, head, started });
        last_head = head;
        _ = run.reads.fetchAdd(1, .monotonic);
    }
}

fn readOne(db: *zova.Database, run: *Run, random: std.Random, payload_buffer: []u8, violation: *common.Violation) !u64 {
    try db.begin();
    const head = try common.checkView(db, allocator, run.seed, random, payload_buffer, violation);
    try db.rollback();
    return head;
}

fn notificationMain(run: *Run, subscription: *zova.NotificationSubscription) void {
    notificationLoop(run, subscription) catch |err| run.fail("notifications: {s}", .{@errorName(err)});
}

fn notificationLoop(run: *Run, subscription: *zova.NotificationSubscription) !void {
    var last: u64 = 0;
    while (true) {
        // Read the flag before the queue: once the writer is done, an empty
        // queue means every commit was received.
        const writer_done = run.writer_done.load(.acquire);
        var note = (try subscription.tryReceive(allocator)) orelse {
            if (writer_done) return;
            sleepMs(1);
            continue;
        };
        defer note.deinit(allocator);
        if (!std.mem.startsWith(u8, note.payload, "gen-")) return run.fail("notification payload {s}", .{note.payload});
        const gen = std.fmt.parseInt(u64, note.payload[4..], 10) catch return run.fail("notification payload {s}", .{note.payload});
        const expected = last + 1;
        // A full queue drops the oldest notifications and says how many.
        if (gen != expected + note.dropped_before) return run.fail("notification gen {d} after {d} with {d} dropped", .{ gen, last, note.dropped_before });
        last = gen;
        run.notified.store(gen, .release);
        _ = run.notifications.fetchAdd(1, .monotonic);
    }
}

fn runConfig(root: []const u8, config: common.Config, seconds: i64, readers: u32, seed: u64) !bool {
    const dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ root, config.name() });
    defer allocator.free(dir);
    try std.Io.Dir.cwd().createDirPath(io(), dir);
    const paths = try common.SetPaths.init(allocator, dir);
    try common.createSet(paths, config);

    const pool = try zova.Pool.open(allocator, paths.main, .{ .reader_count = readers, .busy_timeout_ms = 5000 });
    var run: Run = .{ .pool = pool, .seed = seed };
    var subscription = try pool.listen(common.notification_channel);

    const start = now();
    std.debug.print("[{s}] {d} readers, {d} s\n", .{ config.name(), readers, seconds });
    const notifier = try std.Thread.spawn(.{}, notificationMain, .{ &run, &subscription });
    const writer = try std.Thread.spawn(.{}, writerMain, .{&run});
    const reader_threads = try allocator.alloc(std.Thread, readers);
    defer allocator.free(reader_threads);
    for (reader_threads, 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, readerMain, .{ &run, @as(u32, @intCast(i)) });

    var next_report: i64 = 5000;
    while (run.running()) {
        sleepMs(100);
        const elapsed = elapsedMs(start);
        if (elapsed >= seconds * 1000) break;
        if (elapsed >= next_report) {
            next_report += 5000;
            std.debug.print("[{s}] {d} s: {d} generations, {d} reads, {d} writer retries, {d} reader busy\n", .{
                config.name(),                       @divTrunc(elapsed, 1000),
                run.committed.load(.acquire),        run.reads.load(.monotonic),
                run.writer_retries.load(.monotonic), run.reader_busy.load(.monotonic),
            });
        }
    }
    run.stop.store(true, .release);
    writer.join();
    run.writer_done.store(true, .release);
    for (reader_threads) |thread| thread.join();
    notifier.join();
    subscription.deinit();
    try pool.deinit();

    const committed = run.committed.load(.acquire);
    if (!run.failed.load(.acquire)) {
        if (run.notified.load(.acquire) != committed) run.fail("last notification is gen {d}, committed {d}", .{ run.notified.load(.acquire), committed });
        if (committed == 0) run.fail("the writer committed nothing", .{});
        if (run.reads.load(.monotonic) == 0) run.fail("no reader finished a read transaction", .{});
    }
    if (!run.failed.load(.acquire)) {
        // Reopen and check the closed set: integrity, then every live
        // generation in full.
        var db = try zova.Database.open(paths.main);
        defer db.deinit();
        const payload_buffer = try allocator.alloc(u8, common.payload_buffer_len);
        defer allocator.free(payload_buffer);
        var violation: common.Violation = .{};
        const head = common.verifyClosedSet(&db, allocator, config, seed, payload_buffer, &violation) catch |err| switch (err) {
            error.StressViolation => {
                run.fail("verify: {s}", .{violation.text()});
                return report(&run, config, start);
            },
            else => return err,
        };
        // Without a crash every member reached the last commit.
        if (head != committed) run.fail("verify: head {d}, committed {d}", .{ head, committed });
    }
    return report(&run, config, start);
}

fn report(run: *Run, config: common.Config, start: std.Io.Timestamp) bool {
    const failed = run.failed.load(.acquire);
    std.debug.print("[{s}] {s} after {d} ms: {d} generations, {d} reads, {d} notifications, {d} writer retries, {d} reader busy\n", .{
        config.name(),                       if (failed) "FAILED" else "ok",
        elapsedMs(start),                    run.committed.load(.acquire),
        run.reads.load(.monotonic),          run.notifications.load(.monotonic),
        run.writer_retries.load(.monotonic), run.reader_busy.load(.monotonic),
    });
    if (failed) std.debug.print("[{s}] {s}\n", .{ config.name(), run.message[0..run.message_len] });
    return !failed;
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2 or args.len > 5) {
        std.debug.print("usage: {s} <empty dir> [seconds per config] [readers] [seed]\n", .{args[0]});
        return 2;
    }
    const seconds: i64 = if (args.len > 2) try std.fmt.parseInt(i64, args[2], 10) else 30;
    const readers: u32 = if (args.len > 3) try std.fmt.parseInt(u32, args[3], 10) else 4;
    const seed: u64 = if (args.len > 4) try std.fmt.parseInt(u64, args[4], 10) else 265;
    std.debug.print("seed {d}\n", .{seed});
    var ok = true;
    for (common.Config.all) |config| {
        if (!try runConfig(args[1], config, seconds, readers, seed)) ok = false;
    }
    std.debug.print("{s}\n", .{if (ok) "stress-threads: ok" else "stress-threads: FAILED"});
    return if (ok) 0 else 1;
}
