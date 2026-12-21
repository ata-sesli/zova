//! Bounded G10 measurements for prepared transactions on a replication
//! source (#411, #418). Pass a directory for the database files and run
//! without eatmydata: every metric includes its syncs. The numbers are
//! reported as measured.
//!
//! Mode `components` (default). Each pass builds a fresh CWAL set (main,
//! table `t` with 1,000 rows) with replication off and on, and measures,
//! `ops` times each (one row updated per transaction):
//! - prepare: the declared transaction's statement and the prepare, with
//!   replication off and on (local prepare);
//! - resolve: its resolution by commit;
//! - schedule: with a producer running (minimum cut interval 1 ms), the
//!   time from a prepare's return to the cut its token names being
//!   durable (cut scheduling and production as a waiter sees them);
//! - cut_empty, cut_prepared, cut_resolved: one cut (`replicationCut`)
//!   with no change, with a new `prepared` record (one row's pages), and
//!   with a `resolved` record after the commit (cut production).
//!
//! Mode `end-to-end`. Each pass builds a replication-enabled set with a
//! producer and one standby, and repeats `ops` times, one after the other: an
//! ordinary one-row commit, a one-row prepare, and its resolution by commit.
//! A follower thread reads each envelope, makes it durable on the standby
//! (`receive`), acknowledges it on the source (`acknowledge`) and applies it.
//! Each operation is timed from its start to
//! - call: its return (durable on the source only);
//! - cut: the envelope its token names being readable by the follower;
//! - received: that envelope being durable on the standby;
//! - acked: the source having recorded the standby's acknowledgement.
//! It runs with a minimum cut interval of 1 ms (the mechanism's own cost)
//! and with the default one (what a user gets). Transport is a copy in
//! memory, the follower polls for an envelope every 0.5 ms (included from
//! `cut` on), and both sets are on the same disk: a network adds its round
//! trip, and two disks take the shared syncs apart.
//!
//! Both modes print, per metric, the median over passes of p50 and p99 in
//! microseconds, and their spread (max - min over passes).
//!
//! Mode `source-costs` (#601, input for Gate S row S5). Each pass measures,
//! on a replication-enabled set without a standby:
//! - cut_commit, cut_empty: one cut after a one-row commit, and one with no
//!   change, with the syncs of each;
//! - token_same, token_commit: `commitToken` with no change since the last
//!   call, and right after a one-row commit;
//! - commits: `ops` one-row commits with replication off, on without a
//!   producer, and on with a producer at the default interval: commits per
//!   second, process CPU per commit (all threads) and syncs per commit;
//! - synchronous writes: for 3 s per cut interval and writer count, each
//!   writer (own handle, own table) commits one row and waits, polling
//!   every 0.5 ms, for the cut its token names to be durable on the source.
//! Syncs (`fsync` and `fdatasync` of the whole process) are counted when the
//! benchmark runs with `LD_PRELOAD=bench/commit_modes_syncs.so` (built as
//! that file says); otherwise they print as 0.
const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const replication = @import("replication.zig");

const max_passes = 9;
const max_ops = 2000;

const Metric = enum { prepare_off, resolve_off, prepare_on, resolve_on, schedule, cut_empty, cut_prepared, cut_resolved };
const metric_count = std.enums.values(Metric).len;

/// The end-to-end operations and the points each is timed to.
const Op = enum { commit, prepare, resolve };
const Point = enum { call, cut, received, acked };
const op_count = std.enums.values(Op).len;
const point_count = std.enums.values(Point).len;
/// The follower's poll for the next envelope. Each poll takes the history's
/// state lock, which the producer's cut needs: a tight poll delays the cut.
const poll_ns = 500 * std.time.ns_per_us;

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
        s.addUntil(start, nowNs());
    }

    fn addUntil(s: *Samples, start: u64, end: u64) void {
        s.us[s.n] = @as(f64, @floatFromInt(end - start)) / 1000;
        s.n += 1;
    }

    fn quantile(s: *Samples, q: f64) f64 {
        std.mem.sort(f64, s.us[0..s.n], {}, std.sort.asc(f64));
        const i: usize = @intFromFloat(@floor(q * @as(f64, @floatFromInt(s.n - 1))));
        return s.us[i];
    }
};

fn update(db: *zova.Database, i: u64) !void {
    var sql: [96]u8 = undefined;
    try db.exec(try std.fmt.bufPrintSentinel(&sql, "update t set v = v + 1 where id = {d}", .{i % 1000 + 1}, 0));
}

fn prepare(db: *zova.Database, i: u64) !zova.PreparedToken {
    try db.beginPreparable(.{ .writes = &.{.main} });
    errdefer db.rollback() catch {};
    try update(db, i);
    return db.prepareTransaction(xidOf(i));
}

fn resolve(db: *zova.Database, i: u64) !zova.PreparedToken {
    return (try db.resolvePrepared(xidOf(i), .commit)).token;
}

fn tokenOf(token: zova.PreparedToken) !replication.Token {
    return switch (token) {
        .available => |t| t,
        else => error.TokenNotAvailable,
    };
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
            _ = try prepare(&db, next);
            samples[@backingInt(p)].add(start);
            start = nowNs();
            _ = try resolve(&db, next);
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
            _ = try prepare(&db, next);
            start = nowNs();
            try cut(&db);
            samples[@backingInt(Metric.cut_prepared)].add(start);
            _ = try resolve(&db, next);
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
            const token = try tokenOf(try prepare(&db, next));
            const start = nowNs();
            while ((try db.historyPosition()).k < token.k) {
                if (nowNs() - start > 5 * std.time.ns_per_s) return error.TokenNotReached;
                std.atomic.spinLoopHint();
            }
            samples[@backingInt(Metric.schedule)].add(start);
            _ = try resolve(&db, next);
            next += 1;
        }
        if (runner.result) |err| return err;
    }
    for (&samples, 0..) |*s, i| out[i] = .{ s.quantile(0.5), s.quantile(0.99) };
}

/// The standby's side: receives, acknowledges and applies every envelope,
/// and notes when each was readable, received and acknowledged.
const Follower = struct {
    db: *zova.Database,
    standby: *replication.Standby,
    /// The times of envelope `k` at `k % at.len`, valid once `acked` is
    /// `k` or later.
    at: [64][3]u64 = undefined,
    acked: std.atomic.Value(u64),
    stopping: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    result: ?anyerror = null,

    fn run(self: *Follower) void {
        self.follow() catch |err| {
            self.result = err;
            self.failed.store(true, .release);
        };
    }

    fn follow(self: *Follower) !void {
        const gpa = std.heap.c_allocator;
        while (!self.stopping.load(.acquire)) {
            const positions = self.standby.positions();
            const k = positions.received.k + 1;
            const bytes = self.db.readEnvelope(gpa, positions.received.history_id, k) catch |err| switch (err) {
                error.ReplicationEnvelopeNotReady, error.Busy => {
                    _ = std.c.nanosleep(&.{ .sec = 0, .nsec = poll_ns }, null);
                    continue;
                },
                else => return err,
            };
            defer gpa.free(bytes);
            const times = &self.at[k % self.at.len];
            times[0] = nowNs();
            try self.standby.receive(bytes);
            times[1] = nowNs();
            try self.db.acknowledge("g10", self.standby.positions().received, positions.applied);
            times[2] = nowNs();
            self.acked.store(k, .release);
            _ = try self.standby.apply(0);
        }
    }

    /// The times of the envelope `token` names, once it is acknowledged.
    fn wait(self: *Follower, token: replication.Token) ![3]u64 {
        const start = nowNs();
        while (self.acked.load(.acquire) < token.k) {
            if (self.failed.load(.acquire)) return self.result.?;
            if (nowNs() - start > 30 * std.time.ns_per_s) return error.TokenNotReached;
            std.atomic.spinLoopHint();
        }
        return self.at[token.k % self.at.len];
    }
};

/// One end-to-end pass; `interval_ms` 0 is the set's default.
fn endToEnd(dir: []const u8, ops: usize, interval_ms: u32, out: *[op_count * point_count][2]f64) !void {
    var samples: [op_count * point_count]Samples = @splat(.{});
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try openSet(dir, "g10-e2e", true, &path_buf);
    const base = std.fs.path.dirname(path).?;
    defer std.Io.Dir.cwd().deleteTree(io(), base) catch {};
    var bootstrap_buf: [std.fs.max_path_bytes]u8 = undefined;
    const bootstrap = try std.fmt.bufPrint(&bootstrap_buf, "{s}/bootstrap", .{base});
    var standby_buf: [std.fs.max_path_bytes]u8 = undefined;
    const standby_path = try std.fmt.bufPrint(&standby_buf, "{s}/standby.zova", .{base});
    var db = try zova.Database.openWithOptions(path, .{ .busy_timeout_ms = 5000 });
    defer db.deinit();
    const start_position = try db.exportBootstrap(bootstrap, "g10");
    try replication.Standby.create(standby_path, bootstrap);
    var standby = try replication.Standby.open(std.heap.c_allocator, standby_path);
    defer standby.close();
    var follower_db = try zova.Database.openWithOptions(path, .{ .busy_timeout_ms = 5000 });
    defer follower_db.deinit();

    var producer = try replication.Producer.open(path, .{ .min_cut_interval_ms = interval_ms });
    defer producer.close();
    var runner: Runner = .{ .producer = &producer };
    runner.thread = try std.Thread.spawn(.{}, Runner.main, .{&runner});
    defer {
        producer.stop();
        runner.thread.join();
    }
    var follower: Follower = .{ .db = &follower_db, .standby = &standby, .acked = .init(start_position.k) };
    const thread = try std.Thread.spawn(.{}, Follower.run, .{&follower});
    defer {
        follower.stopping.store(true, .release);
        thread.join();
    }
    for (1..ops + 1) |i| {
        for (std.enums.values(Op)) |op| {
            const start = nowNs();
            const prepared: ?zova.PreparedToken = switch (op) {
                .commit => blk: {
                    try db.begin();
                    errdefer db.rollback() catch {};
                    try update(&db, i);
                    try db.commit();
                    break :blk null;
                },
                .prepare => try prepare(&db, i),
                .resolve => try resolve(&db, i),
            };
            const returned = nowNs();
            const token = if (prepared) |t| try tokenOf(t) else try db.commitToken();
            const times = try follower.wait(token);
            const s = samples[@backingInt(op) * point_count ..][0..point_count];
            s[@backingInt(Point.call)].addUntil(start, returned);
            s[@backingInt(Point.cut)].addUntil(start, times[0]);
            s[@backingInt(Point.received)].addUntil(start, times[1]);
            s[@backingInt(Point.acked)].addUntil(start, times[2]);
        }
    }
    if (runner.result) |err| return err;
    for (&samples, 0..) |*s, i| out[i] = .{ s.quantile(0.5), s.quantile(0.99) };
}

/// One metric's median over the passes of its p50 and p99, with the spread.
fn report(name: []const u8, passes: []const [2]f64) void {
    var line: [2]f64 = undefined;
    var spread: [2]f64 = undefined;
    for (0..2) |q| {
        var v: [max_passes]f64 = undefined;
        for (passes, 0..) |p, i| v[i] = p[q];
        std.mem.sort(f64, v[0..passes.len], {}, std.sort.asc(f64));
        line[q] = v[passes.len / 2];
        spread[q] = v[passes.len - 1] - v[0];
    }
    std.debug.print("{s:<18} {d:>10.1} ({d:.1}) {d:>10.1} ({d:.1})\n", .{ name, line[0], spread[0], line[1], spread[1] });
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2 or args.len > 5) {
        std.debug.print("usage: {s} <directory> [ops (default 300)] [passes (default 5)] [components (default) | end-to-end | source-costs]\n", .{args[0]});
        return error.InvalidArgument;
    }
    const ops = if (args.len >= 3) try std.fmt.parseInt(usize, args[2], 10) else 300;
    const passes = if (args.len >= 4) try std.fmt.parseInt(usize, args[3], 10) else 5;
    const end_to_end = args.len >= 5 and std.mem.eql(u8, args[4], "end-to-end");
    const source_costs = args.len >= 5 and std.mem.eql(u8, args[4], "source-costs");
    if (args.len >= 5 and !end_to_end and !source_costs and !std.mem.eql(u8, args[4], "components")) return error.InvalidArgument;
    if (ops == 0 or ops > max_ops or passes == 0 or passes > max_passes) return error.InvalidArgument;
    if (source_costs) return sourceCosts(args[1], ops, passes);
    if (!end_to_end) {
        var results: [metric_count][max_passes][2]f64 = undefined;
        for (0..passes) |i| {
            std.debug.print("pass {d}/{d}\n", .{ i + 1, passes });
            var out: [metric_count][2]f64 = undefined;
            try pass(args[1], ops, &out);
            for (out, 0..) |m, mi| results[mi][i] = m;
        }
        std.debug.print("G10 components (#411), {d} ops x {d} passes, us: metric p50 (spread) p99 (spread)\n", .{ ops, passes });
        for (std.enums.values(Metric), 0..) |m, mi| report(@tagName(m), results[mi][0..passes]);
        return;
    }
    const intervals = [_]u32{ 1, 0 };
    var results: [intervals.len][op_count * point_count][max_passes][2]f64 = undefined;
    for (0..passes) |i| {
        for (intervals, 0..) |interval, ii| {
            std.debug.print("pass {d}/{d}, cut interval {d} ms\n", .{ i + 1, passes, if (interval == 0) zova.Database.default_min_cut_interval_ms else interval });
            var out: [op_count * point_count][2]f64 = undefined;
            try endToEnd(args[1], ops, interval, &out);
            for (out, 0..) |m, mi| results[ii][mi][i] = m;
        }
    }
    for (intervals, 0..) |interval, ii| {
        std.debug.print("G10 end to end (#418), cut interval {d} ms, {d} ops x {d} passes, us from the start of the operation: metric p50 (spread) p99 (spread)\n", .{ if (interval == 0) zova.Database.default_min_cut_interval_ms else interval, ops, passes });
        for (std.enums.values(Op), 0..) |op, oi| for (std.enums.values(Point), 0..) |point, pi| {
            var name: [32]u8 = undefined;
            report(try std.fmt.bufPrint(&name, "{s}_{s}", .{ @tagName(op), @tagName(point) }), results[ii][oi * point_count + pi][0..passes]);
        };
    }
}

// ---------------------------------------------------------------------
// Mode `source-costs` (#601)
// ---------------------------------------------------------------------

/// The sync counter of `bench/commit_modes_syncs.so` when it is preloaded.
fn syncCounter() ?*const std.atomic.Value(u64) {
    const default_handle: ?*anyopaque = switch (builtin.os.tag) {
        .macos, .ios => @ptrFromInt(@as(usize, @bitCast(@as(isize, -2)))),
        else => null,
    };
    const symbol = std.c.dlsym(default_handle, "zova_bench_syncs") orelse return null;
    return @ptrCast(@alignCast(symbol));
}

var sync_counter: ?*const std.atomic.Value(u64) = null;

fn syncs() u64 {
    return if (sync_counter) |counter| counter.load(.monotonic) else 0;
}

/// Process CPU time (all threads, user and system) in microseconds.
fn cpuUs() u64 {
    const ru = std.posix.getrusage(std.posix.rusage.SELF);
    const us = struct {
        fn of(t: anytype) u64 {
            return @as(u64, @intCast(t.sec)) * 1_000_000 + @as(u64, @intCast(t.usec));
        }
    }.of;
    return us(ru.utime) + us(ru.stime);
}

const CostMetric = enum { cut_commit, cut_empty, token_same, token_commit };
const cost_metric_count = std.enums.values(CostMetric).len;
const CommitConfig = enum { off, on, on_producer };
const commit_config_count = std.enums.values(CommitConfig).len;
const sync_intervals = [_]u32{ 2, 10, 50 };
const sync_writers = [_]usize{ 1, 4 };
const sync_seconds = 3;

/// One pass of the cut and token metrics: per metric p50 and p99 in us, and
/// syncs per operation.
fn cutsAndTokens(dir: []const u8, ops: usize, out: *[cost_metric_count][3]f64) !void {
    var samples: [cost_metric_count]Samples = @splat(.{});
    var synced: [cost_metric_count]u64 = @splat(0);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try openSet(dir, "s5-cuts", true, &path_buf);
    defer std.Io.Dir.cwd().deleteTree(io(), std.fs.path.dirname(path).?) catch {};
    var db = try zova.Database.open(path);
    defer db.deinit();
    for (0..ops) |i| {
        try update(&db, i);
        inline for (.{ CostMetric.cut_commit, CostMetric.cut_empty }) |m| {
            const s0 = syncs();
            const start = nowNs();
            try cut(&db);
            samples[@backingInt(m)].add(start);
            synced[@backingInt(m)] += syncs() - s0;
        }
    }
    for (0..ops) |_| {
        const s0 = syncs();
        const start = nowNs();
        _ = try db.commitToken();
        samples[@backingInt(CostMetric.token_same)].add(start);
        synced[@backingInt(CostMetric.token_same)] += syncs() - s0;
    }
    for (0..ops) |i| {
        try update(&db, i);
        const s0 = syncs();
        const start = nowNs();
        _ = try db.commitToken();
        samples[@backingInt(CostMetric.token_commit)].add(start);
        synced[@backingInt(CostMetric.token_commit)] += syncs() - s0;
    }
    for (&samples, synced, 0..) |*s, n, i| out[i] = .{ s.quantile(0.5), s.quantile(0.99), @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(ops)) };
}

/// One pass of `ops` one-row commits: commits per second, CPU us per
/// commit, syncs per commit.
fn commitRun(dir: []const u8, ops: usize, config: CommitConfig) ![3]f64 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try openSet(dir, "s5-commits", config != .off, &path_buf);
    defer std.Io.Dir.cwd().deleteTree(io(), std.fs.path.dirname(path).?) catch {};
    var db = try zova.Database.open(path);
    defer db.deinit();
    var producer: ?replication.Producer = if (config == .on_producer) try replication.Producer.open(path, .{}) else null;
    defer if (producer) |*p| p.close();
    var runner: Runner = undefined;
    if (producer) |*p| {
        runner = .{ .producer = p };
        runner.thread = try std.Thread.spawn(.{}, Runner.main, .{&runner});
    }
    defer if (producer) |*p| {
        p.stop();
        runner.thread.join();
    };
    const s0 = syncs();
    const c0 = cpuUs();
    const start = nowNs();
    for (0..ops) |i| try update(&db, i);
    const ns = nowNs() - start;
    const n: f64 = @floatFromInt(ops);
    return .{ n * std.time.ns_per_s / @as(f64, @floatFromInt(ns)), @as(f64, @floatFromInt(cpuUs() - c0)) / n, @as(f64, @floatFromInt(syncs() - s0)) / n };
}

const SyncWriter = struct {
    path: [:0]const u8,
    table: usize,
    deadline: u64,
    writes: u64 = 0,
    result: ?anyerror = null,

    fn run(self: *SyncWriter) void {
        self.loop() catch |err| {
            self.result = err;
        };
    }

    fn loop(self: *SyncWriter) !void {
        var db = try zova.Database.openWithOptions(self.path, .{ .busy_timeout_ms = 5000 });
        defer db.deinit();
        var sql: [96]u8 = undefined;
        const statement = try std.fmt.bufPrintSentinel(&sql, "update w{d} set v = v + 1 where id = 1", .{self.table}, 0);
        while (nowNs() < self.deadline) {
            try db.exec(statement);
            const token = try db.commitToken();
            while ((try db.historyPosition()).k < token.k) {
                if (nowNs() > self.deadline + 5 * std.time.ns_per_s) return error.TokenNotReached;
                _ = std.c.nanosleep(&.{ .sec = 0, .nsec = poll_ns }, null);
            }
            self.writes += 1;
        }
    }
};

/// One synchronous-write run: writes per second, syncs per write, cuts per
/// second.
fn syncWriteRun(dir: []const u8, interval_ms: u32, writers: usize) ![3]f64 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try openSet(dir, "s5-sync", true, &path_buf);
    defer std.Io.Dir.cwd().deleteTree(io(), std.fs.path.dirname(path).?) catch {};
    {
        var db = try zova.Database.open(path);
        defer db.deinit();
        var sql: [96]u8 = undefined;
        for (0..writers) |w| {
            try db.exec(try std.fmt.bufPrintSentinel(&sql, "create table w{d}(id integer primary key, v integer)", .{w}, 0));
            try db.exec(try std.fmt.bufPrintSentinel(&sql, "insert into w{d} values (1, 0)", .{w}, 0));
        }
    }
    var db = try zova.Database.open(path);
    defer db.deinit();
    var producer = try replication.Producer.open(path, .{ .min_cut_interval_ms = interval_ms });
    defer producer.close();
    var runner: Runner = .{ .producer = &producer };
    runner.thread = try std.Thread.spawn(.{}, Runner.main, .{&runner});
    defer {
        producer.stop();
        runner.thread.join();
    }
    // Settle: the commits above are cut before the clock starts.
    const settle_token = try db.commitToken();
    while ((try db.historyPosition()).k < settle_token.k) _ = std.c.nanosleep(&.{ .sec = 0, .nsec = poll_ns }, null);
    const k0 = (try db.historyPosition()).k;
    const s0 = syncs();
    const start = nowNs();
    var states: [sync_writers[sync_writers.len - 1]]SyncWriter = undefined;
    var threads: [sync_writers[sync_writers.len - 1]]std.Thread = undefined;
    for (0..writers) |w| {
        states[w] = .{ .path = path, .table = w, .deadline = start + sync_seconds * std.time.ns_per_s };
        threads[w] = try std.Thread.spawn(.{}, SyncWriter.run, .{&states[w]});
    }
    var writes: u64 = 0;
    for (0..writers) |w| {
        threads[w].join();
        if (states[w].result) |err| return err;
        writes += states[w].writes;
    }
    const seconds = @as(f64, @floatFromInt(nowNs() - start)) / std.time.ns_per_s;
    const cuts = (try db.historyPosition()).k - k0;
    if (runner.result) |err| return err;
    const w: f64 = @floatFromInt(writes);
    return .{ w / seconds, @as(f64, @floatFromInt(syncs() - s0)) / w, @as(f64, @floatFromInt(cuts)) / seconds };
}

fn median(values: []f64) f64 {
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    return values[values.len / 2];
}

fn sourceCosts(dir: []const u8, ops: usize, passes: usize) !void {
    sync_counter = syncCounter();
    if (sync_counter == null) std.debug.print("note: bench/commit_modes_syncs.so not preloaded, syncs print as 0\n", .{});
    var costs: [cost_metric_count][3][max_passes]f64 = undefined;
    var commits: [commit_config_count][3][max_passes]f64 = undefined;
    var sync_rates: [sync_intervals.len][sync_writers.len][3][max_passes]f64 = undefined;
    for (0..passes) |p| {
        std.debug.print("pass {d}/{d}: cuts and tokens\n", .{ p + 1, passes });
        var out: [cost_metric_count][3]f64 = undefined;
        try cutsAndTokens(dir, ops, &out);
        for (out, 0..) |m, mi| for (m, 0..) |v, q| {
            costs[mi][q][p] = v;
        };
        for (std.enums.values(CommitConfig), 0..) |config, ci| {
            std.debug.print("pass {d}/{d}: commits, replication {s}\n", .{ p + 1, passes, @tagName(config) });
            const r = try commitRun(dir, ops, config);
            for (r, 0..) |v, q| commits[ci][q][p] = v;
        }
        for (sync_intervals, 0..) |interval, ii| for (sync_writers, 0..) |writers, wi| {
            std.debug.print("pass {d}/{d}: synchronous writes, interval {d} ms, {d} writers\n", .{ p + 1, passes, interval, writers });
            const r = try syncWriteRun(dir, interval, writers);
            for (r, 0..) |v, q| sync_rates[ii][wi][q][p] = v;
        };
    }
    std.debug.print("#601 source costs, {d} ops x {d} passes, medians over passes\n", .{ ops, passes });
    std.debug.print("{s:<14} {s:>10} {s:>10} {s:>10}\n", .{ "metric", "p50 us", "p99 us", "syncs/op" });
    for (std.enums.values(CostMetric), 0..) |m, mi| {
        std.debug.print("{s:<14} {d:>10.1} {d:>10.1} {d:>10.2}\n", .{ @tagName(m), median(costs[mi][0][0..passes]), median(costs[mi][1][0..passes]), median(costs[mi][2][0..passes]) });
    }
    std.debug.print("{s:<14} {s:>10} {s:>10} {s:>10}\n", .{ "commits", "per s", "cpu us", "syncs/op" });
    for (std.enums.values(CommitConfig), 0..) |config, ci| {
        std.debug.print("{s:<14} {d:>10.1} {d:>10.1} {d:>10.2}\n", .{ @tagName(config), median(commits[ci][0][0..passes]), median(commits[ci][1][0..passes]), median(commits[ci][2][0..passes]) });
    }
    std.debug.print("{s:<14} {s:>10} {s:>10} {s:>10}\n", .{ "sync writes", "per s", "syncs/op", "cuts/s" });
    for (sync_intervals, 0..) |interval, ii| for (sync_writers, 0..) |writers, wi| {
        var name: [32]u8 = undefined;
        std.debug.print("{s:<14} {d:>10.1} {d:>10.2} {d:>10.1}\n", .{ try std.fmt.bufPrint(&name, "{d} ms x{d}", .{ interval, writers }), median(sync_rates[ii][wi][0][0..passes]), median(sync_rates[ii][wi][1][0..passes]), median(sync_rates[ii][wi][2][0..passes]) });
    };
}
