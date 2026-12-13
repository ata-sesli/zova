//! Bounded online index build benchmark (#412, gate G4). Pass a directory
//! for the database files, ideally on tmpfs, and run without eatmydata.
//!
//! `<directory> [rows] [passes] [budget_ms] [shape] [max_writers]`
//!
//! `shape` is `composite`, `partial` or `all`; `max_writers` (default 2)
//! skips the online variants with more writer threads.
//!
//! Each sample builds a fresh plain-WAL Zova database with `rows` rows in
//! `t(id integer primary key, a integer, b text, c real)`, checkpoints
//! it, turns automatic checkpoints off, then builds one index:
//! - offline: `CREATE INDEX`, with no writer;
//! - onlineN (N = 0, 1, 2): `online_index.Build` with N writer threads,
//!   each on its own handle, running one-row transactions (60% updates of
//!   `a` and `b`, 20% inserts, 20% deletes) back to back until the build
//!   ends.
//! Every sample also runs one reader thread on its own handle: point reads
//! of `t` by id.
//!
//! Index shapes: `composite` = `t(b, a)`; `partial` = an expression and a
//! DESC column under a WHERE, `t(lower(b) desc, c) where a % 3 <> 0`.
//!
//! Reported per variant, median over passes and spread (max - min):
//! - build_ms: the whole build (offline: the statement; online: start,
//!   snapshot and every batch);
//! - ratio: build_ms over the same pass's offline build;
//! - hold_max_ms: the longest write-lock hold (offline: the build), the
//!   writer exclusion G4 bounds by twice the batch budget;
//! - wait_max_ms: the builder's longest wait for the write lock;
//! - batches;
//! - w_tps, w_p50_us, w_p99_us, w_max_ms: writer transactions per second
//!   during the build (all writers), and per-transaction latency including
//!   lock waits (SQLite's busy handler sleeps in steps of 1 ms and more);
//! - r_p50_us, r_p99_us: reader latency;
//! - wal_amp: WAL bytes written during the build over the index's bytes
//!   (dbstat), writers' frames included.
//! - start_ms, snap_ms, batch_max_ms, batches_ms (online only): the start
//!   transaction (index creation), the snapshot reads, the longest
//!   batch and all batches.
//! The online samples end with `pragma integrity_check`, untimed.
const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const online = @import("online_index.zig");

const max_passes = 16;

const Shape = struct { name: []const u8, sql: [:0]const u8 };
const shapes = [_]Shape{
    .{ .name = "composite", .sql = "create index ix on t(b, a)" },
    .{ .name = "partial", .sql = "create index ix on t(lower(b) desc, c) where a % 3 <> 0" },
};

const Variant = enum { offline, online0, online1, online2 };

fn writerCount(v: Variant) usize {
    return switch (v) {
        .offline, .online0 => 0,
        .online1 => 1,
        .online2 => 2,
    };
}

const metric_names = [_][]const u8{
    "build_ms", "ratio",    "hold_max_ms",  "wait_max_ms", "batches",  "w_tps",
    "w_p50_us", "w_p99_us", "w_max_ms",     "r_p50_us",    "r_p99_us", "wal_amp",
    "start_ms", "snap_ms",  "batch_max_ms", "batches_ms",
};
const Metrics = [metric_names.len]f64;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn nowNs() u64 {
    return @intCast(std.Io.Clock.awake.now(io()).toNanoseconds());
}

const Shared = struct {
    path: [:0]const u8,
    rows: i64,
    ready: std.atomic.Value(usize) = .init(0),
    go: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
};

const Worker = struct {
    index: usize,
    reader: bool,
    lat: std.ArrayList(u64) = .empty,
    err: ?anyerror = null,
};

fn workerThread(shared: *Shared, w: *Worker) void {
    workerRun(shared, w) catch |err| {
        w.err = err;
    };
}

fn workerRun(shared: *Shared, w: *Worker) !void {
    const a = std.heap.c_allocator;
    var db = try zova.Database.open(shared.path);
    defer db.deinit();
    const raw = &db.sqlite_db;
    try raw.setBusyTimeout(60_000);
    try raw.exec("pragma wal_autocheckpoint = 0");
    var read = try raw.prepare("select b from t where id = ?1");
    defer read.deinit();
    var update = try raw.prepare("update t set a = ?2, b = printf('%X%x', ?2 * 2654435761 % 4294967291, ?2 % 97) where id = ?1");
    defer update.deinit();
    var insert = try raw.prepare("insert into t values(?1, ?2, printf('%X%x', ?2 * 2654435761 % 4294967291, ?2 % 97), ?2 / 1e3)");
    defer insert.deinit();
    var delete = try raw.prepare("delete from t where id = ?1");
    defer delete.deinit();
    var rng = std.Random.DefaultPrng.init(0x5eed + w.index);
    const r = rng.random();
    var next_id: i64 = shared.rows + 1 + @as(i64, @intCast(w.index));
    _ = shared.ready.fetchAdd(1, .acq_rel);
    while (!shared.go.load(.acquire)) std.atomic.spinLoopHint();
    while (!shared.stop.load(.acquire)) {
        const id = r.intRangeAtMost(i64, 1, shared.rows);
        const t0 = nowNs();
        if (w.reader) {
            try read.bindInt64(1, id);
            _ = try read.step();
            try read.reset();
        } else {
            try raw.exec("begin immediate");
            const op = r.uintLessThan(u8, 10);
            const stmt = if (op < 6) &update else if (op < 8) &insert else &delete;
            if (op >= 6 and op < 8) {
                try stmt.bindInt64(1, next_id);
                next_id += 2;
            } else try stmt.bindInt64(1, id);
            if (op < 8) try stmt.bindInt64(2, r.intRangeAtMost(i64, 0, 1_000_002));
            _ = try stmt.step();
            try stmt.reset();
            try raw.exec("commit");
        }
        try w.lat.append(a, nowNs() - t0);
    }
}

fn walBytes(path: []const u8) !u64 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const wal = try std.fmt.bufPrint(&buf, "{s}-wal", .{path});
    const st = std.Io.Dir.cwd().statFile(io(), wal, .{}) catch return 0;
    return st.size;
}

fn int(raw: *sqlite.Database, sql: [:0]const u8) !i64 {
    var stmt = try raw.prepare(sql);
    defer stmt.deinit();
    if (try stmt.step() != .row) return error.NoRow;
    return stmt.columnInt64(0);
}

fn quantile(sorted: []const u64, q: usize) f64 {
    if (sorted.len == 0) return 0;
    return @floatFromInt(sorted[@min(sorted.len - 1, sorted.len * q / 100)]);
}

fn sample(dir: []const u8, rows: i64, budget_ms: u32, shape: Shape, variant: Variant, pass: usize, out: *Metrics) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/oi-{s}-{s}-{d}.zova", .{ dir, shape.name, @tagName(variant), pass }, 0);
    removeDb(path);
    defer removeDb(path);
    var db = try zova.Database.createWithOptions(path, .{ .commit_protocol = .plain_wal });
    defer db.deinit();
    const raw = &db.sqlite_db;
    errdefer std.debug.print("{s} {s}: {s}\n", .{ shape.name, @tagName(variant), raw.errorMessage() });
    try raw.setBusyTimeout(60_000);
    {
        var buf: [512]u8 = undefined;
        try raw.exec("create table t(id integer primary key, a integer, b text, c real)");
        try raw.exec(try std.fmt.bufPrintSentinel(&buf,
            \\with recursive n(i) as (select 1 union all select i + 1 from n where i < {d})
            \\insert into t select i, i * 48271 % 1000003, printf('%X%x', i * 2654435761 % 4294967291, i % 97), i * 69621 % 2147483647 / 1e3 from n
        , .{rows}, 0));
    }
    try raw.exec("pragma wal_checkpoint(truncate)");
    try raw.exec("pragma wal_autocheckpoint = 0");

    var shared: Shared = .{ .path = path, .rows = rows };
    const writers = writerCount(variant);
    var workers: [3]Worker = undefined;
    const count = writers + 1;
    for (0..count) |i| workers[i] = .{ .index = i, .reader = i == writers };
    defer for (workers[0..count]) |*w| w.lat.deinit(std.heap.c_allocator);
    var threads: [3]std.Thread = undefined;
    for (0..count) |i| threads[i] = try std.Thread.spawn(.{}, workerThread, .{ &shared, &workers[i] });
    var joined = false;
    defer if (!joined) {
        shared.stop.store(true, .release);
        shared.go.store(true, .release);
        for (threads[0..count]) |t| t.join();
    };
    while (shared.ready.load(.acquire) < count) {
        for (workers[0..count]) |w| if (w.err) |err| return err;
        std.atomic.spinLoopHint();
    }
    const wal_before = try walBytes(path);
    shared.go.store(true, .release);
    const t0 = nowNs();
    var hold_ns: u64 = 0;
    var wait_ns: u64 = 0;
    var batches: u64 = 0;
    var parts = [4]u64{ 0, 0, 0, 0 };
    if (variant == .offline) {
        try raw.exec(shape.sql);
        hold_ns = nowNs() - t0;
    } else {
        const tracker = db.tracker orelse return error.NoTracker;
        const build = (try online.Build.start(std.heap.c_allocator, raw, tracker, shape.sql, .{ .batch_budget_us = budget_ms * 1000 })).?;
        defer build.deinit();
        try build.run();
        hold_ns = @max(build.stats.max_batch_ns, build.stats.start_ns);
        wait_ns = build.stats.max_wait_ns;
        batches = build.stats.batches;
        parts = .{ build.stats.start_ns, build.stats.snapshot_ns, build.stats.max_batch_ns, build.stats.total_batch_ns };
    }
    const build_ns = nowNs() - t0;
    shared.stop.store(true, .release);
    for (threads[0..count]) |t| t.join();
    joined = true;
    for (workers[0..count]) |w| if (w.err) |err| {
        std.debug.print("{s} {s} worker {d}: {s}\n", .{ shape.name, @tagName(variant), w.index, @errorName(err) });
        return err;
    };
    const wal = try walBytes(path) - wal_before;
    const index_bytes = try int(raw, "select sum(pgsize) from dbstat('main') where name = 'ix'");
    if (variant != .offline) {
        var stmt = try raw.prepare("pragma integrity_check");
        defer stmt.deinit();
        _ = try stmt.step();
        if (!std.mem.eql(u8, stmt.columnText(0), "ok")) {
            std.debug.print("{s} {s}: integrity_check: {s}\n", .{ shape.name, @tagName(variant), stmt.columnText(0) });
            return error.Corrupt;
        }
    }

    var w_all: std.ArrayList(u64) = .empty;
    defer w_all.deinit(std.heap.c_allocator);
    for (workers[0..writers]) |w| try w_all.appendSlice(std.heap.c_allocator, w.lat.items);
    std.mem.sort(u64, w_all.items, {}, std.sort.asc(u64));
    const reads = workers[writers].lat.items;
    std.mem.sort(u64, reads, {}, std.sort.asc(u64));
    const secs = @as(f64, @floatFromInt(build_ns)) / 1e9;
    out.* = .{
        @as(f64, @floatFromInt(build_ns)) / 1e6,
        0,
        @as(f64, @floatFromInt(hold_ns)) / 1e6,
        @as(f64, @floatFromInt(wait_ns)) / 1e6,
        @floatFromInt(batches),
        @as(f64, @floatFromInt(w_all.items.len)) / secs,
        quantile(w_all.items, 50) / 1e3,
        quantile(w_all.items, 99) / 1e3,
        if (w_all.items.len == 0) 0 else @as(f64, @floatFromInt(w_all.items[w_all.items.len - 1])) / 1e6,
        quantile(reads, 50) / 1e3,
        quantile(reads, 99) / 1e3,
        @as(f64, @floatFromInt(wal)) / @as(f64, @floatFromInt(@max(index_bytes, 1))),
        @as(f64, @floatFromInt(parts[0])) / 1e6,
        @as(f64, @floatFromInt(parts[1])) / 1e6,
        @as(f64, @floatFromInt(parts[2])) / 1e6,
        @as(f64, @floatFromInt(parts[3])) / 1e6,
    };
}

fn removeDb(path: []const u8) void {
    for ([_][]const u8{ "", "-wal", "-shm", "-journal" }) |suffix| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}{s}", .{ path, suffix }) catch continue;
        std.Io.Dir.cwd().deleteFile(io(), p) catch {};
    }
}

fn median(values: []f64) f64 {
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    return values[values.len / 2];
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        std.debug.print("usage: {s} <directory> [rows] [passes] [budget_ms] [composite|partial|all] [max_writers]\n", .{args[0]});
        return error.InvalidArgument;
    }
    const dir = args[1];
    const rows = if (args.len > 2) try std.fmt.parseInt(i64, args[2], 10) else 1_000_000;
    const passes = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 3;
    const budget_ms = if (args.len > 4) try std.fmt.parseInt(u32, args[4], 10) else 50;
    const max_writers = if (args.len > 6) try std.fmt.parseInt(usize, args[6], 10) else 2;
    if (passes == 0 or passes > max_passes) return error.InvalidArgument;
    try std.Io.Dir.cwd().createDirPath(io(), dir);
    const variants = std.enums.values(Variant);
    var results: [shapes.len][variants.len][metric_names.len][max_passes]f64 = undefined;
    std.debug.print("rows {d}, passes {d}, batch budget {d} ms\n", .{ rows, passes, budget_ms });
    for (shapes, 0..) |shape, s| {
        if (args.len > 5 and !std.mem.eql(u8, args[5], "all") and !std.mem.eql(u8, args[5], shape.name)) continue;
        for (0..passes) |pass| {
            for (0..variants.len) |offset| {
                const v = (pass + offset) % variants.len;
                if (writerCount(variants[v]) > max_writers) continue;
                var out: Metrics = undefined;
                try sample(dir, rows, budget_ms, shape, variants[v], pass, &out);
                for (out, 0..) |value, m| results[s][v][m][pass] = value;
                std.debug.print("  {s} pass {d}/{d} {s}: build {d:.1} ms, hold max {d:.1} ms\n", .{ shape.name, pass + 1, passes, @tagName(variants[v]), out[0], out[2] });
            }
            for (0..variants.len) |v| if (writerCount(variants[v]) <= max_writers) {
                results[s][v][1][pass] = results[s][v][0][pass] / results[s][0][0][pass];
            };
        }
        std.debug.print("\n{s}: {s}\n{s:<9}", .{ shape.name, shape.sql, "variant" });
        for (metric_names) |name| std.debug.print(" {s:>11}", .{name});
        std.debug.print("\n", .{});
        for (variants, 0..) |variant, v| {
            if (writerCount(variant) > max_writers) continue;
            std.debug.print("{s:<9}", .{@tagName(variant)});
            for (0..metric_names.len) |m| std.debug.print(" {d:>11.2}", .{median(results[s][v][m][0..passes])});
            std.debug.print("\n{s:<9}", .{"  spread"});
            for (0..metric_names.len) |m| {
                const values = results[s][v][m][0..passes];
                std.debug.print(" {d:>11.2}", .{std.mem.max(f64, values) - std.mem.min(f64, values)});
            }
            std.debug.print("\n", .{});
        }
    }
}
