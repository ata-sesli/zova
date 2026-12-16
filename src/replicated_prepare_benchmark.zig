//! Bounded G10 component measurements for prepared transactions on a
//! replication source (#411). Pass a directory for the database files and
//! run without eatmydata: every component includes its syncs. The numbers
//! are reported as measured; G10 sets no threshold in R2.
//!
//! Each pass builds a fresh CWAL set (main, table `t` with 1,000 rows) with
//! replication off and on, and measures, `ops` times each (one row updated
//! per transaction):
//! - prepare: the declared transaction's statement and the prepare, with
//!   replication off and on (local prepare);
//! - resolve: its resolution by commit;
//! - schedule: with a producer running (minimum cut interval 1 ms), the
//!   time from a prepare's return to the cut its token names being
//!   durable (cut scheduling and production as a waiter sees them);
//! - cut_empty, cut_prepared, cut_resolved: one cut (`replicationCut`)
//!   with no change, with a new `prepared` record (one row's pages), and
//!   with a `resolved` record after the commit (cut production).
//! It prints, per metric, the median over passes of p50 and p99 in
//! microseconds, and their spread (max - min over passes).
const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const replication = @import("replication.zig");
const Footprint = @import("sqlite.zig").Footprint;

const max_passes = 9;
const max_ops = 2000;

const Metric = enum { prepare_off, resolve_off, prepare_on, resolve_on, schedule, cut_empty, cut_prepared, cut_resolved };
const metric_count = std.enums.values(Metric).len;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn xidOf(n: u64) [16]u8 {
    var x: [16]u8 = @splat(0x42);
    std.mem.writeInt(u64, x[8..16], n, .big);
    return x;
}

/// Samples of one metric in one pass, in microseconds.
const Samples = struct {
    us: [max_ops]f64 = undefined,
    n: usize = 0,

    fn add(s: *Samples, start: u64) void {
        s.us[s.n] = @as(f64, @floatFromInt(nowNs() - start)) / 1000;
        s.n += 1;
    }

    fn quantile(s: *Samples, q: f64) f64 {
        std.mem.sort(f64, s.us[0..s.n], {}, std.sort.asc(f64));
        const i: usize = @intFromFloat(@floor(q * @as(f64, @floatFromInt(s.n - 1))));
        return s.us[i];
    }
};

fn statement(db: *zova.Database, i: u64) !void {
    var sql: [96]u8 = undefined;
    try db.sqlite_db.beginDeclared(Footprint.member(0));
    errdefer db.sqlite_db.rollback() catch {};
    try db.exec(try std.fmt.bufPrintSentinel(&sql, "update t set v = v + 1 where id = {d}", .{i % 1000 + 1}, 0));
}

fn prepare(db: *zova.Database, i: u64) !void {
    try statement(db, i);
    _ = try cwal_set.prepare(db.cwal_conn.?, xidOf(i));
}

fn resolve(db: *zova.Database, i: u64) !void {
    _ = try cwal_set.resolvePrepared(db.cwal_conn.?, xidOf(i), true);
}

fn cut(db: *zova.Database) !void {
    _ = try cwal_set.replicationCut(db.cwal_conn.?);
}

fn openSet(dir: []const u8, name: []const u8, replicated: bool, path_buf: []u8) ![:0]const u8 {
    const sub = try std.fmt.bufPrint(path_buf, "{s}/{s}", .{ dir, name });
    std.Io.Dir.cwd().deleteTree(io(), sub) catch {};
    try std.Io.Dir.cwd().createDirPath(io(), sub);
    _ = try std.fmt.bufPrintSentinel(path_buf[sub.len..], "/main.zova", .{}, 0);
    const full = path_buf[0 .. sub.len + "/main.zova".len :0];
    var db = try zova.Database.createWithOptions(full, .{ .commit_protocol = .cwal });
    defer db.deinit();
    try db.exec("create table t(id integer primary key, v integer)");
    try db.exec("with recursive s(x) as (select 1 union all select x + 1 from s where x < 1000) insert into t select x, 0 from s");
    if (replicated) try db.enableReplication(.{});
    return full;
}

const Runner = struct {
    producer: *replication.Producer,
    thread: std.Thread = undefined,
    result: ?anyerror = null,

    fn main(self: *Runner) void {
        self.producer.run() catch |err| {
            self.result = err;
        };
    }
};

fn pass(dir: []const u8, ops: usize, out: *[metric_count][2]f64) !void {
    var samples: [metric_count]Samples = @splat(.{});
    var next: u64 = 1;
    // Local prepare and resolution, replication off and on.
    for ([_]bool{ false, true }) |replicated| {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try openSet(dir, if (replicated) "g10-on" else "g10-off", replicated, &path_buf);
        defer std.Io.Dir.cwd().deleteTree(io(), std.fs.path.dirname(path).?) catch {};
        var db = try zova.Database.open(path);
        defer db.deinit();
        const p: Metric = if (replicated) .prepare_on else .prepare_off;
        const r: Metric = if (replicated) .resolve_on else .resolve_off;
        for (0..ops) |_| {
            var start = nowNs();
            try prepare(&db, next);
            samples[@backingInt(p)].add(start);
            start = nowNs();
            try resolve(&db, next);
            samples[@backingInt(r)].add(start);
            next += 1;
            // Keep the history short: cut the commit (untimed).
            if (replicated) try cut(&db);
        }
        if (!replicated) continue;

        // Cut production.
        for (0..ops) |_| {
            var start = nowNs();
            try cut(&db);
            samples[@backingInt(Metric.cut_empty)].add(start);
            try prepare(&db, next);
            start = nowNs();
            try cut(&db);
            samples[@backingInt(Metric.cut_prepared)].add(start);
            try resolve(&db, next);
            start = nowNs();
            try cut(&db);
            samples[@backingInt(Metric.cut_resolved)].add(start);
            next += 1;
        }

        // Cut scheduling: a producer cuts each prepare's token.
        var producer = try replication.Producer.open(path, .{ .min_cut_interval_ms = 1 });
        defer producer.close();
        var runner: Runner = .{ .producer = &producer };
        runner.thread = try std.Thread.spawn(.{}, Runner.main, .{&runner});
        defer {
            producer.stop();
            runner.thread.join();
        }
        for (0..ops) |_| {
            try prepare(&db, next);
            const start = nowNs();
            const token = cwal_set.preparedToken(db.cwal_conn.?);
            while ((try db.historyPosition()).k < token.k) {
                if (nowNs() - start > 5 * std.time.ns_per_s) return error.TokenNotReached;
                std.atomic.spinLoopHint();
            }
            samples[@backingInt(Metric.schedule)].add(start);
            try resolve(&db, next);
            next += 1;
        }
        if (runner.result) |err| return err;
    }
    for (&samples, 0..) |*s, i| out[i] = .{ s.quantile(0.5), s.quantile(0.99) };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2 or args.len > 4) {
        std.debug.print("usage: {s} <directory> [ops (default 300)] [passes (default 5)]\n", .{args[0]});
        return error.InvalidArgument;
    }
    const ops = if (args.len >= 3) try std.fmt.parseInt(usize, args[2], 10) else 300;
    const passes = if (args.len >= 4) try std.fmt.parseInt(usize, args[3], 10) else 5;
    if (ops == 0 or ops > max_ops or passes == 0 or passes > max_passes) return error.InvalidArgument;
    var results: [max_passes][metric_count][2]f64 = undefined;
    for (0..passes) |i| {
        std.debug.print("pass {d}/{d}\n", .{ i + 1, passes });
        try pass(args[1], ops, &results[i]);
    }
    std.debug.print("G10 components (#411), {d} ops x {d} passes, us: metric p50 (spread) p99 (spread)\n", .{ ops, passes });
    for (std.enums.values(Metric), 0..) |m, mi| {
        var line: [2]f64 = undefined;
        var spread: [2]f64 = undefined;
        for (0..2) |q| {
            var v: [max_passes]f64 = undefined;
            for (0..passes) |i| v[i] = results[i][mi][q];
            std.mem.sort(f64, v[0..passes], {}, std.sort.asc(f64));
            line[q] = v[passes / 2];
            spread[q] = v[passes - 1] - v[0];
        }
        std.debug.print("{s:<14} {d:>10.1} ({d:.1}) {d:>10.1} ({d:.1})\n", .{ @tagName(m), line[0], spread[0], line[1], spread[1] });
    }
}
