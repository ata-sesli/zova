//! Bounded online index build benchmark (#412, gate G4). Pass a directory
//! for the database files, ideally on tmpfs, and run without eatmydata.
//!
//! `<directory> [rows] [passes] [budget_ms] [shape] [loads] [duty] [trace] [protocol]`
//!
//! Defaults: 1000000 rows, 3 passes, budget 40 ms (`Options`' default),
//! every shape, all loads, duty 50, protocol `wal`.
//!
//! `shape` is `composite`, `partial`, `unique` or `all`; `loads` is `none` (offline
//! and online0), `gate` (also saturation and the paced loads) or `all`
//! (default; also the saturated stress row); `duty` is the build's
//! `max_duty_percent` (default 50; 100 = no pause between batches).
//! `budget_ms` may list budgets (`40,50`): every pass then runs each
//! budget, in turn order alternating by pass, and each gets its table.
//! `trace` prints one `T,` line per batch: shape, variant, pass, budget,
//! batch, target, entries, changes, then wait, reconcile, construct,
//! state, commit, hold, ack and pause in ns, then popped, merged (0/1),
//! bound, append and pop in ns, cache misses and hits, then the ack's
//! wait and work, the ack's checkpoint and the batch's checkpoint in ns
//! (`online_index.BatchCosts`). `trace` may be `-` to give a protocol
//! without the trace.
//!
//! `protocol` is `wal` (a plain-WAL database) or `cwal` (#417 D9: a CWAL
//! set of main and one bound vector store; the table and the index are in
//! main, the build's batches and the writers' transactions declare main
//! only, as an application writing one member does).
//!
//! Each sample builds a fresh Zova database of that protocol, in a
//! directory of its own, with `rows` rows in
//! `t(id integer primary key, a integer, b text, c real)`, checkpoints
//! it, turns automatic checkpoints off, then builds one index:
//! - saturation: no index; one writer thread on its own handle runs
//!   one-row transactions (60% updates of `a` and `b`, 20% inserts, 20%
//!   deletes) back to back for 3 s. Its best rate over the three 1 s
//!   windows, so that one fsync stall does not lower it, is the pass's
//!   single-writer saturation, measured first in every pass;
//! - offline: `CREATE INDEX`, with no writer;
//! - online0: `online_index.Build` with no writer;
//! - paced25, paced50, paced75: the build with one writer paced at 25, 50
//!   and 75% of the pass's saturation (G4's qualification loads, user
//!   decision 2026-12-13);
//! - saturated: the build with one writer back to back, a stress row that
//!   does not gate: such writers can starve a build. Stopped after 60 s;
//! - cancel0, cancel50: the cancellation (#417) of a build stopped once
//!   90% of its snapshot run is in the index (earlier if its next batch
//!   would end the run), with no writer and with one
//!   writer paced at 50% of saturation. The build before the cancellation
//!   runs with no writer and is not measured; the metrics are the
//!   cancellation's: its delete batches and the final drop.
//! Every sample also runs one reader thread on its own handle: point reads
//! of `t` by id. The passes rotate the order of the variants after
//! saturation.
//!
//! Index shapes: `composite` = `t(b, a)`; `partial` = an expression and a
//! DESC column under a WHERE, `t(lower(b) desc, c) where a % 3 <> 0`;
//! `unique` = `UNIQUE t(b, id)` (#415: the scan, probe rounds and final
//! transaction after the batches; the writers' keys never collide, since
//! `id` is in the key).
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
//!   during the build (all writers; saturation: its best 1 s window),
//!   and per-transaction latency including
//!   lock waits (SQLite's busy handler sleeps in steps of 1 ms and more);
//! - r_p50_us, r_p99_us: reader latency;
//! - wal_amp: WAL bytes written during the build over the index's bytes
//!   (dbstat), writers' frames included.
//! - start_ms, snap_ms, batch_max_ms, batches_ms (online only): the start
//!   transaction (index creation), the snapshot reads, the longest
//!   batch and all batches;
//! - pause_ms, ack_ms: the pauses between batches for writers, and the
//!   acks (one write transaction after each batch);
//! - lock_ms: write-lock work, start + batches + acks; the rest of
//!   build_ms is the snapshot, pauses and lock waits;
//! - log_rows, log_kb: the most the table's tracking log retained after
//!   any batch (read outside build_ms);
//! - wait_ms, recon_ms, constr_ms, state_ms, commit_ms: all batches' lock
//!   waits and, holding the lock, reconcile (log apply), construction,
//!   identity/catalog/state writes and commit (fsync included);
//! - commit_p50, commit_p99 (ms) and rows_p50 (entries) per batch;
//! - hmax_commit: the commit part of the longest hold (hold_max_ms);
//! - lock_amp: lock_ms over the same pass's online0 lock_ms;
//! - sched: build_ms / (snap_ms + lock_ms × 100 / duty + wait_ms);
//! - w_target: the paced writer's target rate;
//! - commit_max: the slowest batch commit (fsync included), ms;
//! - holds_100: batches whose hold exceeded 100 ms;
//! - w_dropped: schedule slots the paced writer skipped because it ran
//!   more than one interval late;
//! - w_ratio: w_tps over w_target;
//! - ack_wait_ms, ack_ckpt_ms, ack_work_ms: the acks' parts (#417), which
//!   add up to ack_ms: acquiring the write lock; CWAL's automatic
//!   checkpoint, which a writing begin runs under the member's write
//!   reservation before acquiring (0 in plain WAL, where SQLite
//!   checkpoints inside the commit, in the work); holding the lock, the
//!   commit (fsync) included (`Tracker.AckTimes`);
//! - batch_ckpt_ms: the part of the batches' lock waits (wait_ms, kept as
//!   measured) spent in CWAL's automatic checkpoint, as ack_ckpt_ms;
//! - lock_ms2, lock_amp2, sched2: the corrected accounting (#417):
//!   lock_ms2 = start_ms + batches_ms + ack_work_ms + ack_ckpt_ms +
//!   batch_ckpt_ms, lock work without the acks' lock acquisition and with
//!   every checkpoint under a member lock, on both protocols and in
//!   online0, counted once (a plain-WAL checkpoint is in the commits
//!   already); lock_amp2 is lock_ms2 over online0's lock_ms2; sched2 =
//!   build_ms / (snap_ms + (lock_ms2 - batch_ckpt_ms + ack_wait_ms) × 100
//!   / duty + wait_ms): the engine's pause after a batch scales with the
//!   batch's hold and the whole ack, so the model keeps the ack's
//!   acquisition in the paced term and the batches' checkpoints in their
//!   waits, and sched2 equals sched;
//! - starved: 1 when the build did not finish: a batch's lock wait reached
//!   the 60 s busy timeout, or the build ran past its cap (saturated: 60
//!   s; paced: 300 s).
//! The online samples end with `pragma integrity_check`, untimed.
//!
//! After the tables, each shape and budget gets G4's gates (user decision
//! 2026-12-13), on medians over passes, each marked PASS or FAIL:
//! a. online0 ratio ≤ 4;
//! b. hold_max_ms ≤ 100 at online0 and the paced loads, the commit's fsync
//!    included. A qualification threshold, not a runtime guarantee: every
//!    pass's longest hold, its commit part, the slowest commit and the
//!    holds over 100 ms are listed after the gates;
//! c. sched ≤ 1.15 at the paced loads;
//! d. lock_amp ≤ 4.5 at the paced loads. Also printed as d* on lock_amp2,
//!    the corrected accounting, under the same limit; the verdict is given
//!    for both accountings;
//! e. w_p99_us ≤ 100 ms at the paced loads.
//! The cancellation rows gate b at cancel0 and cancel50, and c and e at
//! cancel50; a and d compare a build with the offline one and do not
//! apply. A gated build that starved fails. The paced loads are valid when every
//! pass's saturation is at least half the passes' median; the list also
//! gives each pass's achieved rate over its target and dropped slots. The
//! saturated stress row is listed, not gated.
const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const online = @import("online_index.zig");

const max_passes = 16;
const max_budgets = 4;

const Shape = struct { name: []const u8, sql: [:0]const u8 };
const shapes = [_]Shape{
    .{ .name = "composite", .sql = "create index ix on t(b, a)" },
    .{ .name = "partial", .sql = "create index ix on t(lower(b) desc, c) where a % 3 <> 0" },
    .{ .name = "unique", .sql = "create unique index ix on t(b, id)" },
};

const Variant = enum { saturation, offline, online0, paced25, paced50, paced75, saturated, cancel0, cancel50 };
const Protocol = enum { wal, cwal };

fn cancels(v: Variant) bool {
    return v == .cancel0 or v == .cancel50;
}
const Loads = enum { none, gate, all };

fn writerCount(v: Variant) usize {
    return switch (v) {
        .offline, .online0, .cancel0 => 0,
        .saturation, .paced25, .paced50, .paced75, .saturated, .cancel50 => 1,
    };
}

/// The paced writer's share of saturation, in percent; 0 = back to back.
fn pacePercent(v: Variant) u64 {
    return switch (v) {
        .paced25 => 25,
        .paced50, .cancel50 => 50,
        .paced75 => 75,
        else => 0,
    };
}

fn included(v: Variant, loads: Loads) bool {
    return switch (v) {
        .offline, .online0, .cancel0 => true,
        .saturation, .paced25, .paced50, .paced75, .cancel50 => loads != .none,
        .saturated => loads == .all,
    };
}

const saturation_windows = 3;
const saturation_window_ms = 1000;

const metric_names = [_][]const u8{
    "build_ms",  "ratio",       "hold_max_ms",   "wait_max_ms", "batches",    "w_tps",
    "w_p50_us",  "w_p99_us",    "w_max_ms",      "r_p50_us",    "r_p99_us",   "wal_amp",
    "start_ms",  "snap_ms",     "batch_max_ms",  "batches_ms",  "w_target",   "starved",
    "pause_ms",  "ack_ms",      "lock_ms",       "log_rows",    "log_kb",     "wait_ms",
    "recon_ms",  "constr_ms",   "state_ms",      "commit_ms",   "commit_p50", "commit_p99",
    "rows_p50",  "hmax_commit", "lock_amp",      "sched",       "commit_max", "holds_100",
    "w_dropped", "w_ratio",     "ack_wait_ms",   "ack_work_ms", "lock_ms2",   "lock_amp2",
    "sched2",    "ack_ckpt_ms", "batch_ckpt_ms",
};

/// The index of metric `name`.
fn mi(comptime name: []const u8) usize {
    inline for (metric_names, 0..) |n, i| if (comptime std.mem.eql(u8, n, name)) return i;
    @compileError("no metric " ++ name);
}

const variant_count = std.enums.values(Variant).len;

// G4's limits (user decision 2026-12-13).
const ratio_limit = 4.0;
const hold_limit_ms = 100.0;
const sched_limit = 1.15;
const lock_amp_limit = 4.5;
const writer_p99_limit_ms = 100.0;
/// A pass's saturation is valid at this share of the passes' median.
const saturation_valid_share = 0.5;
const Metrics = [metric_names.len]f64;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn nowNs() u64 {
    return @intCast(std.Io.Clock.awake.now(io()).toNanoseconds());
}

const Shared = struct {
    path: [:0]const u8,
    protocol: Protocol,
    rows: i64,
    /// Writers start a transaction every `interval_ns`; 0 = back to back.
    interval_ns: u64 = 0,
    ready: std.atomic.Value(usize) = .init(0),
    go: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
};

const Worker = struct {
    index: usize,
    reader: bool,
    lat: std.ArrayList(u64) = .empty,
    /// Paced schedule slots skipped (read after the join).
    dropped: u64 = 0,
    /// Transactions done, read by the main thread while the worker runs.
    done: std.atomic.Value(u64) = .init(0),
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
    var next = nowNs();
    while (!shared.stop.load(.acquire)) {
        if (!w.reader and shared.interval_ns != 0) {
            // A fixed schedule; a writer late by more than one interval
            // does not catch up in a burst.
            next += shared.interval_ns;
            const now = nowNs();
            if (next > now) {
                std.Io.Clock.Duration.sleep(.{ .raw = .fromNanoseconds(@intCast(next - now)), .clock = .awake }, io()) catch {};
            } else if (now - next > shared.interval_ns) {
                w.dropped += (now - next) / shared.interval_ns;
                next = now;
            }
        }
        const id = r.intRangeAtMost(i64, 1, shared.rows);
        const t0 = nowNs();
        if (w.reader) {
            try read.bindInt64(1, id);
            _ = try read.step();
            try read.reset();
        } else {
            // On CWAL a writer of `t` declares main: SQL BEGIN IMMEDIATE
            // would reserve every member.
            if (shared.protocol == .cwal) try raw.beginDeclared(sqlite.Footprint.main) else try raw.exec("begin immediate");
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
        _ = w.done.fetchAdd(1, .release);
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

fn sample(dir: []const u8, rows: i64, budget_ms: u32, duty: u8, trace: bool, protocol: Protocol, shape: Shape, variant: Variant, pass: usize, target_tps: f64, out: *Metrics) !void {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const sample_dir = try std.fmt.bufPrint(&dir_buf, "{s}/oi-{s}-{s}-{s}-{d}", .{ dir, @tagName(protocol), shape.name, @tagName(variant), pass });
    std.Io.Dir.cwd().deleteTree(io(), sample_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io(), sample_dir);
    defer std.Io.Dir.cwd().deleteTree(io(), sample_dir) catch {};
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/main.zova", .{sample_dir}, 0);
    var db = try zova.Database.createWithOptions(path, .{ .commit_protocol = if (protocol == .cwal) .cwal else .plain_wal });
    defer db.deinit();
    if (protocol == .cwal) {
        var store_buf: [std.fs.max_path_bytes]u8 = undefined;
        const store = try std.fmt.bufPrintSentinel(&store_buf, "{s}/store.zova", .{sample_dir}, 0);
        try zova.createVectorStore(store);
        try db.bindVectorStore(store);
    }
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
    if (protocol == .cwal) _ = try db.checkpoint(.truncate) else try raw.exec("pragma wal_checkpoint(truncate)");
    try raw.exec("pragma wal_autocheckpoint = 0");

    var shared: Shared = .{ .path = path, .protocol = protocol, .rows = rows, .interval_ns = if (target_tps > 0) @intFromFloat(1e9 / target_tps) else 0 };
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
    // A cancellation's build, unmeasured and with no writer running: until
    // 90% of its snapshot run is in the index, or before the batch that
    // would end the run.
    const tracker = db.tracker orelse return error.NoTracker;
    var cancelled: ?*online.Build = null;
    defer if (cancelled) |b| b.deinit();
    if (cancels(variant)) {
        const b = (try online.Build.start(std.heap.c_allocator, raw, tracker, shape.sql, .{ .batch_budget_us = budget_ms * 1000, .max_duty_percent = duty })).?;
        cancelled = b;
        const run: u64 = @intCast(b.run_last);
        while (b.stats.run_entries * 10 < run * 9 and b.stats.run_entries + b.batch < run) {
            if (try b.step()) return error.BuildFinished;
        }
    }
    const base: online.Stats = if (cancelled) |b| b.stats else .{};
    const wal_before = try walBytes(path);
    shared.go.store(true, .release);
    const t0 = nowNs();
    var hold_ns: u64 = 0;
    var wait_ns: u64 = 0;
    var batches: u64 = 0;
    var parts = [4]u64{ 0, 0, 0, 0 };
    var starved = false;
    var extra = [3]u64{ 0, 0, 0 };
    // The acks' wait and work, lock work without the acks' acquisition
    // (checkpoints counted as work), and the acks' and batches'
    // checkpoints.
    var ack_parts = [5]u64{ 0, 0, 0, 0, 0 };
    var log_rows: i64 = 0;
    var log_bytes: i64 = 0;
    // Time spent reading the log's size, left out of build_ns.
    var probe_ns: u64 = 0;
    var costs = [5]u64{ 0, 0, 0, 0, 0 };
    var commits: std.ArrayList(u64) = .empty;
    defer commits.deinit(std.heap.c_allocator);
    var sizes: std.ArrayList(u64) = .empty;
    defer sizes.deinit(std.heap.c_allocator);
    var hmax: u64 = 0;
    var hmax_commit: u64 = 0;
    var commit_max: u64 = 0;
    var holds_100: u64 = 0;
    // saturation: the best one-window rate.
    var best_tps: f64 = 0;
    if (variant == .saturation) {
        for (0..saturation_windows) |_| {
            const w0 = nowNs();
            const d0 = workers[0].done.load(.acquire);
            std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(saturation_window_ms), .clock = .awake }, io()) catch {};
            const done = workers[0].done.load(.acquire) - d0;
            best_tps = @max(best_tps, @as(f64, @floatFromInt(done)) * 1e9 / @as(f64, @floatFromInt(nowNs() - w0)));
        }
    } else if (variant == .offline) {
        try raw.exec(shape.sql);
        hold_ns = nowNs() - t0;
    } else {
        const build = cancelled orelse (try online.Build.start(std.heap.c_allocator, raw, tracker, shape.sql, .{ .batch_budget_us = budget_ms * 1000, .max_duty_percent = duty })).?;
        defer if (cancelled == null) build.deinit();
        if (cancelled != null) try build.cancel();
        var wait_max: u64 = 0;
        const cap_ns = @as(u64, if (variant == .saturated) 60 else 300) * std.time.ns_per_s;
        while (true) {
            const before = build.stats.batches;
            const finished = build.step() catch |err| switch (err) {
                error.Busy => {
                    starved = true;
                    break;
                },
                else => return err,
            };
            if (build.stats.batches != before) {
                const c = build.last;
                try commits.append(std.heap.c_allocator, c.commit_ns);
                try sizes.append(std.heap.c_allocator, c.entries);
                commit_max = @max(commit_max, c.commit_ns);
                wait_max = @max(wait_max, c.wait_ns);
                if (c.hold_ns > 100 * std.time.ns_per_ms) holds_100 += 1;
                if (c.hold_ns >= hmax) {
                    hmax = c.hold_ns;
                    hmax_commit = c.commit_ns;
                }
                if (trace) std.debug.print("T,{s},{s},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d}\n", .{ shape.name, @tagName(variant), pass, budget_ms, build.stats.batches, c.target, c.entries, c.changes, c.wait_ns, c.reconcile_ns, c.construct_ns, c.state_ns, c.commit_ns, c.hold_ns, c.ack_ns, c.pause_ns, c.popped, @intFromBool(c.merged), c.bound_ns, c.append_ns, c.pop_ns, c.cache_miss, c.cache_hit, c.ack_wait_ns, c.ack_work_ns, c.ack_ckpt_ns, c.ckpt_ns });
            }
            if (finished) break;
            // A cancellation releases its consumer at once: no log.
            if (cancelled == null) {
                const p0 = nowNs();
                var st = try tracker.status(std.heap.c_allocator, build.id);
                log_rows = @max(log_rows, st.rows_retained);
                log_bytes = @max(log_bytes, st.bytes_retained);
                st.deinit(std.heap.c_allocator);
                probe_ns += nowNs() - p0;
            }
            if (nowNs() - t0 - probe_ns > cap_ns) {
                starved = true;
                break;
            }
        }
        // A cancellation's: its own batches, after `base`.
        const st = build.stats;
        hold_ns = if (cancelled != null) hmax else @max(st.max_batch_ns, st.start_ns);
        wait_ns = if (cancelled != null) wait_max else st.max_wait_ns;
        batches = st.batches - base.batches;
        const start_ns = st.start_ns - base.start_ns;
        const total_ns = st.total_batch_ns - base.total_batch_ns;
        const ack_ns = st.ack_ns - base.ack_ns;
        parts = .{ start_ns, st.snapshot_ns - base.snapshot_ns, hold_ns, total_ns };
        if (cancelled == null) parts[2] = st.max_batch_ns;
        extra = .{ st.pause_ns - base.pause_ns, ack_ns, start_ns + total_ns + ack_ns };
        const ack_work = st.ack_work_ns - base.ack_work_ns;
        const ack_ckpt = st.ack_ckpt_ns - base.ack_ckpt_ns;
        const ckpt = st.batch_ckpt_ns - base.batch_ckpt_ns;
        ack_parts = .{ st.ack_wait_ns - base.ack_wait_ns, ack_work, start_ns + total_ns + ack_work + ack_ckpt + ckpt, ack_ckpt, ckpt };
        costs = .{ st.wait_total_ns - base.wait_total_ns, st.reconcile_ns - base.reconcile_ns, st.construct_ns - base.construct_ns, st.state_ns - base.state_ns, st.commit_ns - base.commit_ns };
    }
    const build_ns = nowNs() - t0 - probe_ns;
    shared.stop.store(true, .release);
    for (threads[0..count]) |t| t.join();
    joined = true;
    for (workers[0..count]) |w| if (w.err) |err| {
        std.debug.print("{s} {s} worker {d}: {s}\n", .{ shape.name, @tagName(variant), w.index, @errorName(err) });
        return err;
    };
    const wal = try walBytes(path) - wal_before;
    const index_bytes = if (variant == .saturation or cancels(variant)) 0 else try int(raw, "select sum(pgsize) from dbstat('main') where name = 'ix'");
    if (cancels(variant) and try int(raw, "select count(*) from sqlite_schema where name = 'ix'") != 0) return error.IndexLeft;
    if (variant != .offline and variant != .saturation) {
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
    std.mem.sort(u64, commits.items, {}, std.sort.asc(u64));
    std.mem.sort(u64, sizes.items, {}, std.sort.asc(u64));
    const w_tps = if (variant == .saturation) best_tps else @as(f64, @floatFromInt(w_all.items.len)) / secs;
    var dropped: u64 = 0;
    for (workers[0..writers]) |w| dropped += w.dropped;
    out.* = .{
        @as(f64, @floatFromInt(build_ns)) / 1e6,
        0,
        @as(f64, @floatFromInt(hold_ns)) / 1e6,
        @as(f64, @floatFromInt(wait_ns)) / 1e6,
        @floatFromInt(batches),
        w_tps,
        quantile(w_all.items, 50) / 1e3,
        quantile(w_all.items, 99) / 1e3,
        if (w_all.items.len == 0) 0 else @as(f64, @floatFromInt(w_all.items[w_all.items.len - 1])) / 1e6,
        quantile(reads, 50) / 1e3,
        quantile(reads, 99) / 1e3,
        if (index_bytes == 0) 0 else @as(f64, @floatFromInt(wal)) / @as(f64, @floatFromInt(index_bytes)),
        @as(f64, @floatFromInt(parts[0])) / 1e6,
        @as(f64, @floatFromInt(parts[1])) / 1e6,
        @as(f64, @floatFromInt(parts[2])) / 1e6,
        @as(f64, @floatFromInt(parts[3])) / 1e6,
        target_tps,
        if (starved) 1 else 0,
        @as(f64, @floatFromInt(extra[0])) / 1e6,
        @as(f64, @floatFromInt(extra[1])) / 1e6,
        @as(f64, @floatFromInt(extra[2])) / 1e6,
        @floatFromInt(log_rows),
        @as(f64, @floatFromInt(log_bytes)) / 1024,
        @as(f64, @floatFromInt(costs[0])) / 1e6,
        @as(f64, @floatFromInt(costs[1])) / 1e6,
        @as(f64, @floatFromInt(costs[2])) / 1e6,
        @as(f64, @floatFromInt(costs[3])) / 1e6,
        @as(f64, @floatFromInt(costs[4])) / 1e6,
        quantile(commits.items, 50) / 1e6,
        quantile(commits.items, 99) / 1e6,
        quantile(sizes.items, 50),
        @as(f64, @floatFromInt(hmax_commit)) / 1e6,
        0,
        0,
        @as(f64, @floatFromInt(commit_max)) / 1e6,
        @floatFromInt(holds_100),
        @floatFromInt(if (target_tps > 0) dropped else 0),
        if (target_tps > 0) w_tps / target_tps else 0,
        @as(f64, @floatFromInt(ack_parts[0])) / 1e6,
        @as(f64, @floatFromInt(ack_parts[1])) / 1e6,
        @as(f64, @floatFromInt(ack_parts[2])) / 1e6,
        0,
        0,
        @as(f64, @floatFromInt(ack_parts[3])) / 1e6,
        @as(f64, @floatFromInt(ack_parts[4])) / 1e6,
    };
}

/// The median, leaving `values` in pass order.
fn median(values: []const f64) f64 {
    var buf: [max_passes]f64 = undefined;
    const sorted = buf[0..values.len];
    @memcpy(sorted, values);
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    return sorted[sorted.len / 2];
}

fn check(gate: []const u8, variant: Variant, metric: []const u8, value: f64, limit: f64) bool {
    const ok = value <= limit;
    std.debug.print("  {s} {s:<10} {s:<12} {d:>8.2} <= {d:<6.2} {s}\n", .{ gate, @tagName(variant), metric, value, limit, if (ok) "PASS" else "FAIL" });
    return ok;
}

/// G4's gates for one shape and budget, then every pass's outliers and
/// load. For the original and the corrected accounting (gate d on
/// lock_amp, then on lock_amp2): whether every gate passes and the load is
/// valid.
fn gates(name: []const u8, budget_ms: u32, r: *const [variant_count][metric_names.len][max_passes]f64, passes: usize, loads: Loads) [2]bool {
    std.debug.print("\nG4 gates, {s}, budget {d} ms (median over {d} passes):\n", .{ name, budget_ms, passes });
    var ok = true;
    // Gate d under the corrected accounting, d*: the verdict is given for
    // both.
    var d_ok = true;
    var d2_ok = true;
    const paced = [_]Variant{ .paced25, .paced50, .paced75 };
    ok = check("a", .online0, "ratio", median(r[@backingInt(Variant.online0)][comptime mi("ratio")][0..passes]), ratio_limit) and ok;
    for ([_]Variant{.online0} ++ paced) |v| if (included(v, loads)) {
        ok = check("b", v, "hold_max_ms", median(r[@backingInt(v)][comptime mi("hold_max_ms")][0..passes]), hold_limit_ms) and ok;
    };
    if (loads != .none) {
        for (paced) |v| ok = check("c", v, "sched", median(r[@backingInt(v)][comptime mi("sched")][0..passes]), sched_limit) and ok;
        for (paced) |v| d_ok = check("d", v, "lock_amp", median(r[@backingInt(v)][comptime mi("lock_amp")][0..passes]), lock_amp_limit) and d_ok;
        for (paced) |v| d2_ok = check("d*", v, "lock_amp2", median(r[@backingInt(v)][comptime mi("lock_amp2")][0..passes]), lock_amp_limit) and d2_ok;
        for (paced) |v| ok = check("e", v, "w_p99_ms", median(r[@backingInt(v)][comptime mi("w_p99_us")][0..passes]) / 1e3, writer_p99_limit_ms) and ok;
        const sat = r[@backingInt(Variant.saturation)][comptime mi("w_tps")][0..passes];
        const m = median(sat);
        std.debug.print("  load: saturation per pass", .{});
        for (sat) |t| {
            const valid = t >= saturation_valid_share * m;
            ok = ok and valid;
            std.debug.print(" {d:.0}{s}", .{ t, if (valid) "" else " INVALID" });
        }
        std.debug.print(" tps (median {d:.0}; valid at {d:.0}% of it or more)\n", .{ m, saturation_valid_share * 100 });
    }
    for ([_]Variant{ .cancel0, .cancel50 }) |v| if (included(v, loads)) {
        ok = check("b", v, "hold_max_ms", median(r[@backingInt(v)][comptime mi("hold_max_ms")][0..passes]), hold_limit_ms) and ok;
    };
    if (included(.cancel50, loads)) {
        ok = check("c", .cancel50, "sched", median(r[@backingInt(Variant.cancel50)][comptime mi("sched")][0..passes]), sched_limit) and ok;
        ok = check("e", .cancel50, "w_p99_ms", median(r[@backingInt(Variant.cancel50)][comptime mi("w_p99_us")][0..passes]) / 1e3, writer_p99_limit_ms) and ok;
    }
    for ([_]Variant{.online0} ++ paced ++ [_]Variant{ .cancel0, .cancel50 }) |v| if (included(v, loads)) {
        for (r[@backingInt(v)][comptime mi("starved")][0..passes]) |starved| if (starved != 0) {
            std.debug.print("  {s} starved\n", .{@tagName(v)});
            ok = false;
        };
    };
    std.debug.print("  G4 {s}: {s} (original accounting); {s} (corrected accounting, d*)\n", .{ name, if (ok and d_ok) "PASS" else "FAIL", if (ok and d2_ok) "PASS" else "FAIL" });
    std.debug.print("every pass: {s:<10} {s:>4} {s:>11} {s:>11} {s:>11} {s:>9} {s:>8} {s:>8} {s:>8} {s:>9} {s:>7}\n", .{ "variant", "pass", "hold_max_ms", "hold_commit", "commit_max", "holds_100", "w_tps", "w_target", "w_ratio", "w_dropped", "starved" });
    for ([_]Variant{.online0} ++ paced ++ [_]Variant{ .saturated, .cancel0, .cancel50 }) |v| if (included(v, loads)) {
        const x = &r[@backingInt(v)];
        for (0..passes) |p| std.debug.print("            {s:<10} {d:>4} {d:>11.1} {d:>11.1} {d:>11.1} {d:>9.0} {d:>8.1} {d:>8.1} {d:>8.2} {d:>9.0} {d:>7.0}\n", .{ @tagName(v), p + 1, x[comptime mi("hold_max_ms")][p], x[comptime mi("hmax_commit")][p], x[comptime mi("commit_max")][p], x[comptime mi("holds_100")][p], x[comptime mi("w_tps")][p], x[comptime mi("w_target")][p], x[comptime mi("w_ratio")][p], x[comptime mi("w_dropped")][p], x[comptime mi("starved")][p] });
    };
    return .{ ok and d_ok, ok and d2_ok };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        std.debug.print("usage: {s} <directory> [rows] [passes] [budget_ms[,budget_ms...]] [composite|partial|unique|all] [none|gate|all] [duty] [trace|-] [wal|cwal]\n", .{args[0]});
        return error.InvalidArgument;
    }
    const dir = args[1];
    const rows = if (args.len > 2) try std.fmt.parseInt(i64, args[2], 10) else 1_000_000;
    const passes = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 3;
    var budget_list: [max_budgets]u32 = undefined;
    var budget_count: usize = 0;
    {
        var it = std.mem.splitScalar(u8, if (args.len > 4) args[4] else "40", ',');
        while (it.next()) |part| {
            if (budget_count == max_budgets) return error.InvalidArgument;
            budget_list[budget_count] = try std.fmt.parseInt(u32, part, 10);
            budget_count += 1;
        }
    }
    const budgets = budget_list[0..budget_count];
    const trace = args.len > 8 and std.mem.eql(u8, args[8], "trace");
    const loads = if (args.len > 6) std.meta.stringToEnum(Loads, args[6]) orelse return error.InvalidArgument else .all;
    const duty = if (args.len > 7) try std.fmt.parseInt(u8, args[7], 10) else 50;
    const protocol = if (args.len > 9) std.meta.stringToEnum(Protocol, args[9]) orelse return error.InvalidArgument else .wal;
    if (passes == 0 or passes > max_passes) return error.InvalidArgument;
    try std.Io.Dir.cwd().createDirPath(io(), dir);
    const variants = std.enums.values(Variant);
    const offline = @backingInt(Variant.offline);
    const rotated = variants.len - 1;
    const online0 = @backingInt(Variant.online0);
    var results: [max_budgets][shapes.len][variant_count][metric_names.len][max_passes]f64 = undefined;
    var all_pass = true;
    var all_pass2 = true;
    std.debug.print("protocol {s}, rows {d}, passes {d}, batch budgets {any} ms, loads {s}, duty {d}%\n", .{ @tagName(protocol), rows, passes, budgets, @tagName(loads), duty });
    for (shapes, 0..) |shape, s| {
        if (args.len > 5 and !std.mem.eql(u8, args[5], "all") and !std.mem.eql(u8, args[5], shape.name)) continue;
        for (0..passes) |pass| for (0..budgets.len) |turn| {
            // Budgets in turn, the order alternating by pass.
            const b = if (pass % 2 == 0) turn else budgets.len - 1 - turn;
            const budget_ms = budgets[b];
            var saturation_tps: f64 = 0;
            for (0..variants.len) |offset| {
                // Saturation first, then the others rotated by pass.
                const v = if (offset == 0) 0 else 1 + (pass + offset - 1) % rotated;
                const variant = variants[v];
                if (!included(variant, loads)) continue;
                const target = @as(f64, @floatFromInt(pacePercent(variant))) / 100 * saturation_tps;
                var out: Metrics = undefined;
                try sample(dir, rows, budget_ms, duty, trace, protocol, shape, variant, pass, target, &out);
                if (variant == .saturation) saturation_tps = out[5];
                for (out, 0..) |value, m| results[b][s][v][m][pass] = value;
                std.debug.print("  {s} pass {d}/{d} budget {d} {s}: build {d:.1} ms, hold max {d:.1} ms, writer {d:.0}/{d:.0} tps{s} | load {s}\n", .{ shape.name, pass + 1, passes, budget_ms, @tagName(variant), out[0], out[2], out[5], out[16], if (out[17] != 0) " STARVED" else "", loadavg() });
            }
            for (0..variants.len) |v| if (included(variants[v], loads)) {
                const r = &results[b][s][v];
                const builds = variants[v] != .saturation and variants[v] != .offline;
                // A cancellation's lock work is not a build's: no lock_amp.
                const amp = builds and !cancels(variants[v]);
                r[1][pass] = if (variants[v] == .saturation) 0 else r[0][pass] / results[b][s][offline][0][pass];
                const lock = comptime mi("lock_ms");
                r[comptime mi("lock_amp")][pass] = if (amp) r[lock][pass] / results[b][s][online0][lock][pass] else 0;
                const lock2 = comptime mi("lock_ms2");
                r[comptime mi("lock_amp2")][pass] = if (amp) r[lock2][pass] / results[b][s][online0][lock2][pass] else 0;
                r[comptime mi("sched2")][pass] = if (builds) r[comptime mi("build_ms")][pass] / (r[comptime mi("snap_ms")][pass] + (r[lock2][pass] - r[comptime mi("batch_ckpt_ms")][pass] + r[comptime mi("ack_wait_ms")][pass]) * 100 / @as(f64, @floatFromInt(duty)) + r[comptime mi("wait_ms")][pass]) else 0;
                r[comptime mi("sched")][pass] = if (builds) r[comptime mi("build_ms")][pass] / (r[comptime mi("snap_ms")][pass] + r[lock][pass] * 100 / @as(f64, @floatFromInt(duty)) + r[comptime mi("wait_ms")][pass]) else 0;
            };
        };
        for (budgets, 0..) |budget_ms, b| {
            std.debug.print("\n{s}, budget {d} ms: {s}\n{s:<10}", .{ shape.name, budget_ms, shape.sql, "variant" });
            for (metric_names) |name| std.debug.print(" {s:>11}", .{name});
            std.debug.print("\n", .{});
            for (variants, 0..) |variant, v| {
                if (!included(variant, loads)) continue;
                std.debug.print("{s:<10}", .{@tagName(variant)});
                for (0..metric_names.len) |m| std.debug.print(" {d:>11.2}", .{median(results[b][s][v][m][0..passes])});
                std.debug.print("\n{s:<10}", .{"  spread"});
                for (0..metric_names.len) |m| {
                    const values = results[b][s][v][m][0..passes];
                    std.debug.print(" {d:>11.2}", .{std.mem.max(f64, values) - std.mem.min(f64, values)});
                }
                std.debug.print("\n", .{});
            }
            const verdict = gates(shape.name, budget_ms, &results[b][s], passes, loads);
            all_pass = verdict[0] and all_pass;
            all_pass2 = verdict[1] and all_pass2;
        }
    }
    std.debug.print("\nG4 overall: {s} (original accounting); {s} (corrected accounting, d*)\n", .{ if (all_pass) "PASS" else "FAIL", if (all_pass2) "PASS" else "FAIL" });
}

/// The first three fields of /proc/loadavg, or "?".
fn loadavg() []const u8 {
    const S = struct {
        var buf: [64]u8 = undefined;
    };
    const text = std.Io.Dir.cwd().readFile(io(), "/proc/loadavg", &S.buf) catch return "?";
    var end: usize = 0;
    var fields: usize = 0;
    while (end < text.len and fields < 3) : (end += 1) {
        if (text[end] == ' ') fields += 1;
    }
    return std.mem.trimEnd(u8, text[0..end], " ");
}
