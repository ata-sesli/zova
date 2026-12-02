//! Issue #265: read throughput over 1, 2, 4 and 8 pool readers while one
//! writer commits at a fixed pace, in rollback-journal and WAL mode.
//!
//! Usage: <binary> <empty dir> [seconds per point] [trials] [writer commits/s]
//!
//! Each reader runs a loop of reads on its own handle: one getObject of a
//! random 4 KiB object (several statements in one read transaction) and one
//! kvGet of a random key. The writer replaces one KV entry and stores one new
//! 4 KiB object per commit. One discarded warm-up point runs after seeding.
//! Every point prints one line per trial and a median line.

const std = @import("std");
const zova = @import("zova");

const allocator = std.heap.c_allocator;
const object_count = 2000;
const key_count = 20_000;
const object_size = 4096;
const reader_counts = [_]u32{ 1, 2, 4, 8 };

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn now() std.Io.Timestamp {
    return std.Io.Clock.awake.now(io());
}

fn elapsedNs(start: std.Io.Timestamp) i96 {
    return start.durationTo(now()).toNanoseconds();
}

fn objectBytes(buffer: *[object_size]u8, index: u64) void {
    var prng = std.Random.DefaultPrng.init(index);
    prng.random().bytes(buffer);
}

fn keyText(buffer: []u8, index: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "key-{d}", .{index}) catch unreachable;
}

const Shared = struct {
    pool: *zova.Pool,
    ids: []const zova.ObjectId,
    stop: std.atomic.Value(bool) = .init(false),
    reads: std.atomic.Value(u64) = .init(0),
    commits: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
};

fn readerMain(shared: *Shared, index: u32) void {
    readerLoop(shared, index) catch |err| {
        std.debug.print("reader {d}: {s}\n", .{ index, @errorName(err) });
        shared.failed.store(true, .release);
        shared.stop.store(true, .release);
    };
}

fn readerLoop(shared: *Shared, index: u32) !void {
    const db = try shared.pool.acquireReader(null);
    defer shared.pool.release(db);
    var prng = std.Random.DefaultPrng.init(index);
    const random = prng.random();
    var key_buffer: [32]u8 = undefined;
    var reads: u64 = 0;
    while (!shared.stop.load(.acquire)) {
        var object = db.getObject(allocator, shared.ids[random.uintLessThan(usize, shared.ids.len)]) catch |err| {
            if (err == error.Busy) continue;
            return err;
        };
        object.deinit(allocator);
        const value = db.kvGet(allocator, "ns", keyText(&key_buffer, random.uintLessThan(u64, key_count))) catch |err| {
            if (err == error.Busy) continue;
            return err;
        };
        value.deinit(allocator);
        reads += 1;
    }
    _ = shared.reads.fetchAdd(reads, .monotonic);
}

fn writerMain(shared: *Shared, commits_per_s: u64) void {
    writerLoop(shared, commits_per_s) catch |err| {
        std.debug.print("writer: {s}\n", .{@errorName(err)});
        shared.failed.store(true, .release);
        shared.stop.store(true, .release);
    };
}

fn writerLoop(shared: *Shared, commits_per_s: u64) !void {
    const db = try shared.pool.acquireWriter(null);
    defer shared.pool.release(db);
    var bytes: [object_size]u8 = undefined;
    var key_buffer: [32]u8 = undefined;
    var value_buffer: [32]u8 = undefined;
    const interval_ns: i96 = @divTrunc(std.time.ns_per_s, commits_per_s);
    const start = now();
    var n: u64 = 0;
    while (!shared.stop.load(.acquire)) {
        // Pace against the start time, so a slow commit does not lower the
        // offered rate.
        const due: i96 = interval_ns * n;
        const wait = due - elapsedNs(start);
        if (wait > 0) io().sleep(.fromNanoseconds(wait), .awake) catch {};
        objectBytes(&bytes, 1_000_000 + n);
        db.begin() catch |err| if (err == error.Busy) continue else return err;
        writeOne(db, &bytes, keyText(&key_buffer, n % key_count), std.fmt.bufPrint(&value_buffer, "w{d}", .{n}) catch unreachable) catch |err| {
            db.rollback() catch {};
            if (err == error.Busy) continue;
            return err;
        };
        n += 1;
    }
    shared.commits.store(n, .release);
}

fn writeOne(db: *zova.Database, bytes: []const u8, key: []const u8, value: []const u8) !void {
    _ = try db.putObject(bytes);
    try db.kvPut("ns", key, value);
    try db.commit();
}

const Point = struct { reads_per_s: f64, commits_per_s: f64 };

fn runPoint(path: [:0]const u8, ids: []const zova.ObjectId, readers: u32, seconds: u64, commits_per_s: u64) !Point {
    const pool = try zova.Pool.open(allocator, path, .{ .reader_count = 8, .busy_timeout_ms = 5000 });
    defer pool.deinit() catch {};
    var shared: Shared = .{ .pool = pool, .ids = ids };
    const writer = try std.Thread.spawn(.{}, writerMain, .{ &shared, commits_per_s });
    var threads: [8]std.Thread = undefined;
    for (threads[0..readers], 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, readerMain, .{ &shared, @as(u32, @intCast(i)) });
    const start = now();
    io().sleep(.fromSeconds(@intCast(seconds)), .awake) catch {};
    shared.stop.store(true, .release);
    for (threads[0..readers]) |thread| thread.join();
    writer.join();
    const ns: f64 = @floatFromInt(elapsedNs(start));
    if (shared.failed.load(.acquire)) return error.BenchmarkFailed;
    return .{
        .reads_per_s = @as(f64, @floatFromInt(shared.reads.load(.monotonic))) * std.time.ns_per_s / ns,
        .commits_per_s = @as(f64, @floatFromInt(shared.commits.load(.acquire))) * std.time.ns_per_s / ns,
    };
}

fn lessThan(_: void, a: f64, b: f64) bool {
    return a < b;
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2 or args.len > 5) {
        std.debug.print("usage: {s} <empty dir> [seconds per point] [trials] [writer commits/s]\n", .{args[0]});
        return 2;
    }
    const seconds: u64 = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 5;
    const trials: usize = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 3;
    const commits_per_s: u64 = if (args.len > 4) try std.fmt.parseInt(u64, args[4], 10) else 100;
    if (seconds == 0 or trials == 0 or trials > 16 or commits_per_s == 0) return error.InvalidArgument;
    std.debug.print("seconds_per_point={d} trials={d} writer_commits_per_s={d} objects={d} keys={d}\n", .{ seconds, trials, commits_per_s, object_count, key_count });

    for ([_]enum { delete, wal }{ .delete, .wal }) |mode| {
        const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}.zova", .{ args[1], @tagName(mode) }, 0);
        var ids: [object_count]zova.ObjectId = undefined;
        {
            var db = try zova.Database.create(path);
            defer db.deinit();
            try db.exec(if (mode == .wal) "pragma journal_mode=wal" else "pragma journal_mode=delete");
            try db.begin();
            var bytes: [object_size]u8 = undefined;
            for (&ids, 0..) |*id, i| {
                objectBytes(&bytes, i);
                id.* = try db.putObject(&bytes);
            }
            var key_buffer: [32]u8 = undefined;
            for (0..key_count) |i| try db.kvPut("ns", keyText(&key_buffer, i), "initial-value");
            try db.commit();
        }
        // One discarded point after seeding, so the first measured point does
        // not pay for a cold page cache and the seed commit's writeback.
        _ = try runPoint(path, &ids, 1, seconds, commits_per_s);
        for (reader_counts) |readers| {
            var reads: [16]f64 = undefined;
            var commits: [16]f64 = undefined;
            for (0..trials) |trial| {
                const point = try runPoint(path, &ids, readers, seconds, commits_per_s);
                reads[trial] = point.reads_per_s;
                commits[trial] = point.commits_per_s;
                std.debug.print("mode={s} readers={d} trial={d} reads_per_s={d:.0} per_reader={d:.0} writer_commits_per_s={d:.1}\n", .{
                    @tagName(mode), readers, trial + 1, point.reads_per_s, point.reads_per_s / @as(f64, @floatFromInt(readers)), point.commits_per_s,
                });
            }
            std.mem.sort(f64, reads[0..trials], {}, lessThan);
            std.mem.sort(f64, commits[0..trials], {}, lessThan);
            std.debug.print("median mode={s} readers={d} reads_per_s={d:.0} writer_commits_per_s={d:.1}\n", .{ @tagName(mode), readers, reads[trials / 2], commits[trials / 2] });
        }
    }
    return 0;
}
