//! Bounded change-capture and change-tracking benchmark (#404, #408; gates
//! G2 and G3). Pass a directory for the database files, ideally on tmpfs,
//! and run without eatmydata.
//!
//! Variants, on fresh Zova databases (plain WAL, or CWAL with the
//! optional `cwal` argument; compare each with its own protocol's `none`):
//! - none: no capture (the tracker the handle attaches at open, #413, is
//!   detached);
//! - attached: the tracker the handle attaches at open, no table tracked:
//!   every handle's cost on untracked writes (#413, G2);
//! - adopted: as attached, then another handle tracks `t`, so this
//!   handle's first write to it adopts it (#413): compare with logged.
//! - untracked: a capture attached and another table tracked; the measured
//!   table is not tracked (C2, G2);
//! - tracked: the measured table tracked, writing keys to a one-column sink
//!   (C2, G3 preliminary);
//! - untracked_log: a tracker attached and another table tracked (C3, G2);
//! - logged: the measured table tracked into its change log, budgets never
//!   reached (C3, G3);
//! - enforced: as logged, with a 1,000-key budget, so commits past the
//!   first spend their summary steps (C3, G3 under enforcement).
//! - retained: as logged, with a consumer that never acknowledges, so the
//!   log keeps every revision and flushes move keys from older ones.
//! - keyed_none, keyed, keyed_retained: no capture, logged and retained, on
//!   a WITHOUT ROWID table with a composite (text, integer) key: compare
//!   with keyed_none.
//! - keyed_tracked: the keyed table tracked by C2 into a two-column sink.
//! - multiN_none, multiN_logged (N = 1, 2, 4, 8): every timed transaction
//!   writes `t` and a row (one of 1,000) of each of N - 1 more tables
//!   `o1`.., untracked, and with all N tables tracked into their logs:
//!   compare multiN_logged with multiN_none. One-row transactions are
//!   explicit (BEGIN, the row, the other tables' rows, COMMIT).
//! Tracker variants run maintenance, untimed, before each timed phase.
//! `attached` and `adopted` print an `ADOPT` line: how many times a lookup
//! miss reloaded the tracked tables; untracked writes never do.
//! Passes run the variants interleaved, in rotating order. Each metric
//! reports the median over passes, then its spread (max - min). Optional
//! arguments select variants (comma-separated; `none` always runs) and the
//! number of passes.
//!
//! `<directory> mw [passes]` measures CWAL writer scenarios instead, each
//! untracked and with `t` tracked (every handle attaches a tracker):
//! - solo: one writer of `t`, one-row transactions (BEGIN, UPDATE, COMMIT);
//! - same: two threads, each its own handle, writing disjoint rows of `t`
//!   (one member: they serialize; a Conflict or Busy is retried);
//! - split: one thread writes `t` in main with the UPDATE as a statement
//!   outside a transaction (it reads only main), the other puts vectors
//!   into a bound vector store (another member). A `begin` transaction
//!   would count the vector member as read and starve behind the vector
//!   writer's commits (#545), so its retries would measure starvation,
//!   not the two members committing at once;
//! - prepared: one writer; each transaction declares main, updates `t`,
//!   prepares and commits by resolution (two-phase);
//! - prepared4: as prepared, also updating a row of each of four untracked
//!   tables (attribution: the cost of a prepare per page written).
//! It reports, per writer kind, the median over passes of p50 and p99
//! latency, wall time per commit and retries per commit, and the spread.
//! For the first writer it also reports (#450) the operations that ran
//! an auto checkpoint (CWAL runs it at a write's begin), p99 without them
//! and their p50, and for prepared writers the statement, prepare and
//! resolution phases and the median sidecar size.
//! With `ZOVA_MW_DUMP=1` in the environment, every sample also prints one
//! `mwop` line per operation to stderr after its timed part (#450 tail and
//! retry attribution): latency, statement, prepare and resolution time,
//! sidecar bytes, checkpoint, retries, the commit window (the last,
//! successful attempt's duration from begin to the end of commit), the
//! start, and for prepared writers the faults and context switches during
//! `prepare`; `mwcause` (retries per stage and error) and `mwretry` (each
//! retry's time, operation, stage and error) lines per writer.
//!
//! `<directory> reclaim <rows> [plain|cwal]` measures `Tracker.reclaim`
//! (#408): for the rowid and the keyed table, with temporary files on
//! disk (SQLite's default, `/var/tmp`) and in memory, it builds a retained
//! log of `rows` keys in 1,000-row transactions (a consumer that never
//! acknowledges), moves 100,000 of them in 1,000-row transactions, then
//! acknowledges the head and runs maintenance until nothing is left.
//!
//! Each timed phase also prints a `PC` line: user-mode cycles and
//! instructions per operation (`perf_event_open`; 0 where not permitted),
//! and pages written per 1,000 operations. Instruction counts do not
//! depend on machine load.
const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const capture_mod = @import("change_capture.zig");
const tracking = @import("change_tracking.zig");

const passes = 7;
const single = 2000;
const batch = 20000;

const Protocol = enum { plain, cwal };

const Variant = enum {
    none,
    untracked,
    tracked,
    untracked_log,
    logged,
    retained,
    enforced,
    keyed_none,
    keyed_tracked,
    keyed,
    keyed_retained,
    multi1_none,
    multi1_logged,
    multi2_none,
    multi2_logged,
    multi4_none,
    multi4_logged,
    multi8_none,
    multi8_logged,
    attached,
    adopted,
};

/// Counts `Capture.adopt` runs on the handle's own tracker (`attached`,
/// `adopted`), then runs the tracker's reload.
var adopt_inner: ?capture_mod.Capture.Adopt = null;
var adopt_runs: usize = 0;

fn countAdopt(ctx: *anyopaque) void {
    adopt_runs += 1;
    adopt_inner.?.run(ctx);
}

fn tracksLog(variant: Variant) bool {
    return switch (variant) {
        .untracked_log, .logged, .retained, .enforced, .keyed, .keyed_retained => true,
        .multi1_logged, .multi2_logged, .multi4_logged, .multi8_logged => true,
        else => false,
    };
}

/// Tables a multi-table variant writes in each timed transaction (`t`
/// and `o1`..), or 0.
fn multiTables(variant: Variant) usize {
    return switch (variant) {
        .multi1_none, .multi1_logged => 1,
        .multi2_none, .multi2_logged => 2,
        .multi4_none, .multi4_logged => 4,
        .multi8_none, .multi8_logged => 8,
        else => 0,
    };
}

const max_others = 7;

var pc_fds: [2]i32 = .{ -1, -1 };
fn pcOpen() void {
    const linux = std.os.linux;
    for (0..2) |i| {
        var attr: linux.perf_event_attr = .{ .type = .HARDWARE, .config = if (i == 0) @backingInt(linux.PERF.COUNT.HW.CPU_CYCLES) else @backingInt(linux.PERF.COUNT.HW.INSTRUCTIONS), .flags = .{ .exclude_kernel = true, .exclude_hv = true } };
        const rc = linux.perf_event_open(&attr, 0, -1, -1, 0);
        pc_fds[i] = if (linux.errno(rc) == .SUCCESS) @intCast(rc) else -1;
    }
}
var pc_db: ?*sqlite.c.sqlite3 = null;
fn pcRead() [3]u64 {
    var out: [3]u64 = .{ 0, 0, 0 };
    if (pc_db) |h| {
        var cur: c_int = 0;
        var hi: c_int = 0;
        _ = sqlite.c.sqlite3_db_status(h, sqlite.c.SQLITE_DBSTATUS_CACHE_WRITE, &cur, &hi, 0);
        out[2] = @intCast(cur);
    }
    for (0..2) |i| {
        if (pc_fds[i] < 0) continue;
        _ = std.os.linux.read(pc_fds[i], @ptrCast(&out[i]), 8);
    }
    return out;
}

const metrics = [_][]const u8{
    "txn_insert_us",       "txn_update_us",       "txn_delete_us",       "txn_replace_us",
    "batch_insert_us_row", "batch_update_us_row", "batch_delete_us_row", "batch_replace_us_row",
};

fn now() std.Io.Timestamp {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io());
}

fn perOp(start: std.Io.Timestamp, count: usize) f64 {
    const ns = start.durationTo(now()).toNanoseconds();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(count)) / 1000;
}

/// Under CWAL, transactions go through the wrapper (the CWAL coordinator);
/// plain WAL keeps the deferred `begin` the earlier measurements used.
var cwal_mode = false;

fn txBegin(raw: *sqlite.Database) !void {
    if (cwal_mode) return raw.begin();
    try raw.exec("begin");
}

fn txCommit(raw: *sqlite.Database) !void {
    if (cwal_mode) return raw.commit();
    try raw.exec("commit");
}

fn run(stmt: *sqlite.Statement, a: i64, b: i64) !void {
    try stmt.bindInt64(1, a);
    try stmt.bindInt64(2, b);
    _ = try stmt.step();
    try stmt.reset();
}

/// Maintenance between phases, untimed, as an application would run it:
/// without a consumer it reclaims the whole log. A transaction that
/// finds retained history above H_ret after its summary steps is refused
/// until acknowledgements or maintenance make progress.
fn maintain(raw: *sqlite.Database, variant: Variant, tracker: ?*tracking.Tracker, ids: []const tracking.Id) !void {
    _ = .{ raw, variant };
    const tr = tracker orelse return;
    for (ids) |id| while ((try tr.maintain(id, 0)).more) {};
}

/// Empty `t` between phases, with maintenance before and after.
fn clear(raw: *sqlite.Database, variant: Variant, tracker: ?*tracking.Tracker, ids: []const tracking.Id) !void {
    try maintain(raw, variant, tracker, ids);
    try raw.exec("delete from t");
    try maintain(raw, variant, tracker, ids);
}

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// A fresh directory `dir/name` for one sample's files; `removeDir`
/// deletes it with everything in it (CWAL's sidecars included).
fn sampleDir(buf: []u8, dir: []const u8, comptime fmt: []const u8, args: anytype) ![]const u8 {
    var name_buf: [256]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, fmt, args);
    const path = try std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name });
    std.Io.Dir.cwd().deleteTree(io(), path) catch {};
    try std.Io.Dir.cwd().createDirPath(io(), path);
    return path;
}

fn removeDir(path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(io(), path) catch |err| std.debug.print("cannot remove {s}: {s}\n", .{ path, @errorName(err) });
}

/// One variant's sample: every metric once, on a fresh database.
fn sample(dir: []const u8, protocol: Protocol, variant: Variant, pass: usize, out: *[metrics.len]f64) !void {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const sub = try sampleDir(&dir_buf, dir, "capture-{s}-{s}-{d}", .{ @tagName(protocol), @tagName(variant), pass });
    defer removeDir(sub);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/main.zova", .{sub}, 0);
    cwal_mode = protocol == .cwal;
    var db = try zova.Database.createWithOptions(path, .{ .commit_protocol = if (protocol == .cwal) .cwal else .plain_wal });
    defer db.deinit();
    // Every handle attaches a tracker at open (#413). Only `attached` and
    // `adopted` keep it; the others run without one or attach their own.
    const own_tracker = variant == .attached or variant == .adopted;
    if (!own_tracker) db.detachTracker();
    const raw = &db.sqlite_db;
    pc_db = raw.handle;
    errdefer std.debug.print("{s}: {s} (extended code {d})\n", .{ @tagName(variant), raw.errorMessage(), sqlite.c.sqlite3_extended_errcode(raw.handle) });
    const keyed = variant == .keyed_none or variant == .keyed_tracked or variant == .keyed or variant == .keyed_retained;
    for (1..max_others + 1) |o| {
        var sql_buf: [128]u8 = undefined;
        try raw.exec(try std.fmt.bufPrintSentinel(&sql_buf, "create table o{d}(id integer primary key, v integer)", .{o}, 0));
    }
    try raw.exec(if (keyed)
        \\create table t(a text not null, id integer not null, u integer unique, v integer, primary key(a, id)) without rowid;
        \\create table other(id integer primary key, v integer);
        \\create table sink(k0, k1);
    else
        \\create table t(id integer primary key, u integer unique, v integer);
        \\create table other(id integer primary key, v integer);
        \\create table sink(k0);
    );
    var capture: ?*capture_mod.Capture = null;
    defer if (capture) |cap| cap.deinit();
    var tracker: ?*tracking.Tracker = null;
    var tracked: [1 + max_others]tracking.Id = @splat(0);
    var tracked_count: usize = 0;
    defer if (tracker) |tr| tr.deinit();
    if (tracksLog(variant)) {
        tracker = try tracking.Tracker.attachDatabase(std.heap.c_allocator, &db);
        const keys: u64 = if (variant == .enforced) 1000 else 1 << 40;
        tracked[0] = try tracker.?.track(if (variant == .untracked_log) "other" else "t", .{ .keys = keys, .bytes = 1 << 50 });
        tracked_count = 1;
        if (variant == .retained or variant == .keyed_retained) _ = try tracker.?.register(tracked[0], "lagging", .{}, 0);
        for (1..@max(multiTables(variant), 1)) |o| {
            var name_buf: [8]u8 = undefined;
            tracked[o] = try tracker.?.track(try std.fmt.bufPrint(&name_buf, "o{d}", .{o}), .{ .keys = keys, .bytes = 1 << 50 });
            tracked_count = o + 1;
        }
    } else if (variant == .adopted) {
        // Another handle tracks `t` after this one attached its tracker.
        var other = try zova.Database.open(path);
        defer other.deinit();
        try other.trackTable("t", .{ .keys = 1 << 40, .bytes = 1 << 50 });
        var st = try other.trackingStatus(std.heap.c_allocator, "t", .{});
        defer st.deinit(std.heap.c_allocator);
        tracked[0] = st.id;
        tracked_count = 1;
    } else if (variant == .untracked or variant == .tracked or variant == .keyed_tracked) {
        const name = if (variant == .tracked or variant == .keyed_tracked) "t" else "other";
        try capture_mod.installTriggers(std.heap.c_allocator, raw, "main", name, .{ .insert = if (keyed) "insert into sink(k0, k1)" else "insert into sink(k0)" });
        capture = try capture_mod.Capture.attach(std.heap.c_allocator, raw, .own);
        try capture.?.track("main", name);
    }

    // Keyed: a = 'key-' || (id % 97), so the key is (a, id).
    var insert = try raw.prepare(if (keyed) "insert into t(a, id, u, v) values('key-' || (?1 % 97), ?1, ?1, ?2)" else "insert into t(id, u, v) values(?1, ?1, ?2)");
    defer insert.deinit();
    var update = try raw.prepare(if (keyed) "update t set v = ?2 where a = 'key-' || (?1 % 97) and id = ?1" else "update t set v = ?2 where id = ?1");
    defer update.deinit();
    var delete = try raw.prepare(if (keyed) "delete from t where a = 'key-' || (?1 % 97) and id = ?1 and ?2 = ?2" else "delete from t where id = ?1 and ?2 = ?2");
    defer delete.deinit();
    // Replaces row ?1 by a row with a new key and the same `u`: one
    // REPLACE deletion and one insert.
    var replace = try raw.prepare(if (keyed) "replace into t(a, id, u, v) values('key-' || (?1 % 97), ?1 + 1000000000, ?1, ?2)" else "replace into t(id, u, v) values(?1 + 1000000000, ?1, ?2)");
    defer replace.deinit();
    const ops = [_]*sqlite.Statement{ &insert, &update, &delete, &replace };
    const ids = tracked[0..tracked_count];
    if (own_tracker) {
        const cap = db.tracker.?.capture;
        adopt_inner = cap.adopt.?;
        adopt_runs = 0;
        cap.adopt = .{ .ctx = adopt_inner.?.ctx, .run = countAdopt };
    }
    // `adopted` maintains through the handle's own tracker.
    const maint: ?*tracking.Tracker = tracker orelse if (variant == .adopted) db.tracker else null;
    const others = if (multiTables(variant) == 0) 0 else multiTables(variant) - 1;
    const multi = multiTables(variant) != 0;
    var touch_storage: [max_others]sqlite.Statement = undefined;
    for (0..others) |o| {
        var sql_buf: [128]u8 = undefined;
        touch_storage[o] = try raw.prepare(try std.fmt.bufPrintSentinel(&sql_buf, "insert or replace into o{d}(id, v) values (?1 % 1000, ?2)", .{o + 1}, 0));
    }
    const touches = touch_storage[0..others];
    defer for (touches) |*st| st.deinit();

    // One-row transactions (autocommit), then batches in one transaction.
    // Each phase after the inserts starts from `single` (or `batch`) rows.
    for (ops, 0..) |stmt, i| {
        if (stmt != &insert) {
            try clear(raw, variant, maint, ids);
            for (0..single) |k| try run(&insert, @intCast(k), 0);
        }
        try maintain(raw, variant, maint, ids);
        const spc0 = pcRead();
        const start = now();
        for (0..single) |k| {
            if (multi) try txBegin(raw);
            try run(stmt, @intCast(k), 1);
            if (multi) {
                for (touches) |*st| try run(st, @intCast(k), 1);
                try txCommit(raw);
            }
        }
        out[i] = perOp(start, single);
        {
            const spc1 = pcRead();
            std.debug.print("PC {s} single op{d} cyc {d} ins {d} pages/1k {d}\n", .{ @tagName(variant), i, (spc1[0] - spc0[0]) / single, (spc1[1] - spc0[1]) / single, (spc1[2] - spc0[2]) * 1000 / single });
        }
        try clear(raw, variant, maint, ids);
    }
    for (ops, 0..) |stmt, i| {
        if (stmt != &insert) {
            try clear(raw, variant, maint, ids);
            try txBegin(raw);
            for (0..batch) |k| try run(&insert, @intCast(k), 0);
            try txCommit(raw);
        }
        try maintain(raw, variant, maint, ids);
        const pc0 = pcRead();
        try txBegin(raw);
        const start = now();
        for (0..batch) |k| {
            try run(stmt, @intCast(k), 1);
            for (touches) |*st| try run(st, @intCast(k), 1);
        }
        try txCommit(raw);
        const pc1 = pcRead();
        std.debug.print("PC {s} batch op{d} cyc {d} ins {d} pages/1k {d}\n", .{ @tagName(variant), i, (pc1[0] - pc0[0]) / batch, (pc1[1] - pc0[1]) / batch, (pc1[2] - pc0[2]) * 1000 / batch });
        out[ops.len + i] = perOp(start, batch);
        if (stmt == &insert) try clear(raw, variant, maint, ids);
    }
    if ((variant == .tracked or variant == .keyed_tracked) and capture.?.stats.discarded != 0) return error.UnexpectedDiscard;
    if (own_tracker) std.debug.print("ADOPT {s} runs {d}\n", .{ @tagName(variant), adopt_runs });
}

fn median(values: []f64) f64 {
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    return values[values.len / 2];
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    pcOpen();
    if (args.len < 2 or args.len > 5) {
        std.debug.print("usage: {s} <directory> [variant,variant,...] [passes] [plain|cwal]\n" ++
            "       {s} <directory> mw [passes]\n", .{ args[0], args[0] });
        return error.InvalidArgument;
    }
    if (args.len >= 4 and std.mem.eql(u8, args[2], "reclaim")) {
        const rows = try std.fmt.parseInt(usize, args[3], 10);
        const protocol: Protocol = if (args.len == 5) std.meta.stringToEnum(Protocol, args[4]) orelse return error.InvalidArgument else .plain;
        for ([_]bool{ false, true }) |keyed| {
            // The untracked baseline of the build and the moves.
            try reclaimSample(args[1], protocol, keyed, false, false, rows);
            for ([_]bool{ false, true }) |memory| try reclaimSample(args[1], protocol, keyed, true, memory, rows);
        }
        return;
    }
    if (args.len >= 3 and std.mem.eql(u8, args[2], "mw")) {
        const runs = if (args.len >= 4) try std.fmt.parseInt(usize, args[3], 10) else passes;
        if (runs == 0 or runs > passes) return error.InvalidArgument;
        return mwMain(args[1], runs);
    }
    const protocol: Protocol = if (args.len == 5) std.meta.stringToEnum(Protocol, args[4]) orelse return error.InvalidArgument else .plain;
    // `none` always runs first in the list: deltas are against it.
    var selected: [std.enums.values(Variant).len]Variant = undefined;
    var count: usize = 0;
    selected[count] = .none;
    count += 1;
    if (args.len >= 3) {
        var it = std.mem.splitScalar(u8, args[2], ',');
        while (it.next()) |name| {
            const v = std.meta.stringToEnum(Variant, name) orelse return error.InvalidArgument;
            if (v == .none) continue;
            selected[count] = v;
            count += 1;
        }
    } else for (std.enums.values(Variant)[1..]) |v| {
        selected[count] = v;
        count += 1;
    }
    const variants = selected[0..count];
    const runs = if (args.len >= 4) try std.fmt.parseInt(usize, args[3], 10) else passes;
    if (runs == 0 or runs > passes) return error.InvalidArgument;
    var results: [selected.len][metrics.len][passes]f64 = undefined;
    for (0..runs) |pass| {
        for (0..variants.len) |offset| {
            const v = (pass + offset) % variants.len;
            var out: [metrics.len]f64 = undefined;
            try sample(args[1], protocol, variants[v], pass, &out);
            for (out, 0..) |value, m| results[v][m][pass] = value;
        }
        std.debug.print("pass {d}/{d} done\n", .{ pass + 1, runs });
    }
    std.debug.print("protocol {s}\n{s:<22}", .{ @tagName(protocol), "metric (median)" });
    for (variants) |v| std.debug.print(" {s:>13}", .{@tagName(v)});
    std.debug.print(" | deltas vs none:", .{});
    for (variants[1..]) |v| std.debug.print(" {s:>13}", .{@tagName(v)});
    std.debug.print("\n", .{});
    for (metrics, 0..) |name, m| {
        const none = median(results[0][m][0..runs]);
        std.debug.print("{s:<22}", .{name});
        for (0..variants.len) |v| std.debug.print(" {d:>13.3}", .{median(results[v][m][0..runs])});
        std.debug.print(" |                ", .{});
        for (1..variants.len) |v| std.debug.print(" {d:>13.3}", .{median(results[v][m][0..runs]) - none});
        std.debug.print("\n", .{});
    }
    // Variability: each variant's spread over passes (max - min).
    std.debug.print("{s:<22}", .{"spread (max - min)"});
    for (variants) |v| std.debug.print(" {s:>13}", .{@tagName(v)});
    std.debug.print("\n", .{});
    for (metrics, 0..) |name, m| {
        std.debug.print("{s:<22}", .{name});
        for (0..variants.len) |v| {
            const values = results[v][m][0..runs];
            std.debug.print(" {d:>13.3}", .{std.mem.max(f64, values) - std.mem.min(f64, values)});
        }
        std.debug.print("\n", .{});
    }
}

// ------------------------------------------------------------ CWAL writers

const Scenario = enum { solo, same, split, prepared, prepared4 };
const mw_ops = 2000;
const mw_rows = 1000;

/// A writer thread of an `mw` sample: its latencies (ns) and retries.
const MwWriter = struct {
    kind: enum { table, vectors, prepared },
    /// Table writers: run the UPDATE as a statement outside a transaction
    /// instead of BEGIN, UPDATE, COMMIT.
    statement: bool = false,
    /// Untracked tables `o1`.. a prepared transaction also updates.
    extra: usize = 0,
    index: usize,
    lat: [mw_ops]u64 = undefined,
    /// #450 attribution: whether the operation ran an auto checkpoint
    /// (CWAL runs it before a write transaction begins), and, for prepared
    /// writers, the time in the statements, in prepare and in resolution.
    ckpt: [mw_ops]bool = undefined,
    exec: [mw_ops]u64 = undefined,
    prep: [mw_ops]u64 = undefined,
    resolve: [mw_ops]u64 = undefined,
    /// Prepared writers: the sidecar's size after prepare (page images).
    sidecar: [mw_ops]u64 = undefined,
    /// #450 attribution (`ZOVA_MW_DUMP`), per operation: retries, the
    /// last attempt's duration (begin to the end of commit) and the start
    /// (ns since the sample's start); retries per stage and error over the
    /// sample, and the first `retry_log.len` of them.
    op_retries: [mw_ops]u32 = undefined,
    window: [mw_ops]u64 = undefined,
    t0: [mw_ops]u64 = undefined,
    causes: [retry_stages.len * retry_errors.len]u64 = @splat(0),
    retry_log: [8192]RetryEvent = undefined,
    retry_logged: usize = 0,
    epoch: std.Io.Timestamp = undefined,
    /// Prepared writers, with `ZOVA_MW_DUMP` only: minor page faults and
    /// context switches (voluntary plus involuntary) of this thread during
    /// `prepare`.
    prep_flt: [mw_ops]u64 = undefined,
    prep_csw: [mw_ops]u64 = undefined,
    retries: u64 = 0,
    err: ?anyerror = null,
};

const RetryEvent = struct { at: u64, op: u32, stage: u8, err: u8 };

const MwShared = struct {
    epoch: std.Io.Timestamp = undefined,
    /// `ZOVA_MW_DUMP` is set: also count faults and context switches.
    dump: bool = false,
    path: [:0]const u8,
    tracked: bool,
    ready: std.atomic.Value(u32) = .init(0),
    go: std.atomic.Value(bool) = .init(false),
};

fn mwThread(shared: *MwShared, w: *MwWriter) void {
    mwRun(shared, w) catch |err| {
        w.err = err;
        _ = shared.ready.fetchAdd(1, .acq_rel);
    };
}

fn retryable(err: anyerror) bool {
    return err == error.Conflict or err == error.Busy or err == error.BusySnapshot;
}

const retry_stages = [_][]const u8{ "begin", "step", "commit", "put" };
const retry_errors = [_][]const u8{ "Conflict", "Busy", "BusySnapshot" };

/// Counts one retry of `w` at `stage` (an index into `retry_stages`).
fn noteRetry(w: *MwWriter, k: usize, stage: usize, err: anyerror) void {
    const e: usize = if (err == error.Conflict) 0 else if (err == error.Busy) 1 else 2;
    if (w.retry_logged < w.retry_log.len) {
        w.retry_log[w.retry_logged] = .{ .at = @intCast(w.epoch.durationTo(now()).toNanoseconds()), .op = @intCast(k), .stage = @intCast(stage), .err = @intCast(e) };
        w.retry_logged += 1;
    }
    w.causes[stage * retry_errors.len + e] += 1;
    w.op_retries[k] += 1;
    w.retries += 1;
}

fn mwRun(shared: *MwShared, w: *MwWriter) !void {
    var db = try zova.Database.open(shared.path);
    defer db.deinit();
    var tracker: ?*tracking.Tracker = null;
    defer if (tracker) |tr| tr.deinit();
    if (shared.tracked) tracker = try tracking.Tracker.attachDatabase(std.heap.c_allocator, &db);
    var update = try db.sqlite_db.prepare("update t set v = v + 1 where id = ?1");
    defer update.deinit();
    var extra_storage: [4]sqlite.Statement = undefined;
    for (0..w.extra) |o| {
        var sql_buf: [64]u8 = undefined;
        extra_storage[o] = try db.sqlite_db.prepare(try std.fmt.bufPrintSentinel(&sql_buf, "update o{d} set v = v + 1 where id = ?1", .{o + 1}, 0));
    }
    const extras = extra_storage[0..w.extra];
    defer for (extras) |*st| st.deinit();
    const base: i64 = @intCast(w.index * 100_000);
    _ = shared.ready.fetchAdd(1, .acq_rel);
    while (!shared.go.load(.acquire)) std.atomic.spinLoopHint();
    w.epoch = shared.epoch;
    for (0..mw_ops) |k| {
        const ckpts_before = if (db.cwal_conn) |cn| cn.stats.auto_checkpoints else 0;
        w.exec[k] = 0;
        w.prep[k] = 0;
        w.resolve[k] = 0;
        w.op_retries[k] = 0;
        w.sidecar[k] = 0;
        w.prep_flt[k] = 0;
        w.prep_csw[k] = 0;
        const start = now();
        w.t0[k] = @intCast(w.epoch.durationTo(start).toNanoseconds());
        var attempt = start;
        const id = base + @as(i64, @intCast(k % mw_rows));
        switch (w.kind) {
            .table => while (true) {
                attempt = now();
                if (!w.statement) db.begin() catch |err| {
                    if (!retryable(err)) return err;
                    noteRetry(w, k, 0, err);
                    continue;
                };
                var stage: usize = 1;
                const ok: ?anyerror = blk: {
                    try update.bindInt64(1, id);
                    _ = update.step() catch |err| {
                        update.reset() catch {};
                        break :blk err;
                    };
                    try update.reset();
                    if (w.statement) break :blk null;
                    stage = 2;
                    db.commit() catch |err| break :blk err;
                    break :blk null;
                };
                if (ok) |err| {
                    if (!w.statement) db.rollback() catch {};
                    if (!retryable(err)) return err;
                    noteRetry(w, k, stage, err);
                    continue;
                }
                break;
            },
            .vectors => {
                var key_buf: [24]u8 = undefined;
                const key = try std.fmt.bufPrint(&key_buf, "k{d}", .{k % mw_rows});
                const x: f32 = @floatFromInt(k);
                while (true) {
                    attempt = now();
                    db.putVector("v", key, .{ .f32 = &.{ x, 1 } }) catch |err| {
                        if (!retryable(err)) return err;
                        noteRetry(w, k, 3, err);
                        continue;
                    };
                    break;
                }
            },
            .prepared => {
                const conn = db.cwal_conn.?;
                var xid: [16]u8 = @splat(0x7a);
                std.mem.writeInt(u64, xid[8..16], k + 1, .big);
                try conn.beginDeclared(1, 1);
                const t_exec = now();
                try update.bindInt64(1, id);
                _ = try update.step();
                try update.reset();
                for (extras) |*st| {
                    try st.bindInt64(1, @intCast(k % mw_rows));
                    _ = try st.step();
                    try st.reset();
                }
                var ru0: std.c.rusage = std.mem.zeroes(std.c.rusage);
                if (shared.dump) _ = std.c.getrusage(std.c.rusage.THREAD, &ru0);
                const t_prep = now();
                w.exec[k] = @intCast(t_exec.durationTo(t_prep).toNanoseconds());
                try conn.prepare(xid);
                w.prep[k] = @intCast(t_prep.durationTo(now()).toNanoseconds());
                var ru1: std.c.rusage = std.mem.zeroes(std.c.rusage);
                if (shared.dump) _ = std.c.getrusage(std.c.rusage.THREAD, &ru1);
                w.prep_flt[k] = @intCast(ru1.minflt - ru0.minflt);
                w.prep_csw[k] = @intCast((ru1.nvcsw - ru0.nvcsw) + (ru1.nivcsw - ru0.nivcsw));
                {
                    var sc_buf: [1100]u8 = undefined;
                    const sc_path = try @TypeOf(conn.*).sidecarPath(&sc_buf, shared.path, &xid, false);
                    const fd = std.c.open(sc_path.ptr, .{}, @as(std.c.mode_t, 0));
                    w.sidecar[k] = if (fd >= 0) blk: {
                        defer _ = std.c.close(fd);
                        break :blk @intCast(@max(std.c.lseek(fd, 0, std.c.SEEK.END), 0));
                    } else 0;
                }
                const t_res = now();
                if ((try conn.resolveOutcome(xid, true)).outcome != .committed) return error.NotCommitted;
                w.resolve[k] = @intCast(t_res.durationTo(now()).toNanoseconds());
            },
        }
        const end = now();
        w.lat[k] = @intCast(start.durationTo(end).toNanoseconds());
        w.window[k] = @intCast(attempt.durationTo(end).toNanoseconds());
        w.ckpt[k] = (if (db.cwal_conn) |cn| cn.stats.auto_checkpoints else 0) != ckpts_before;
    }
}

/// One `mw` sample on a fresh CWAL set (main and a vector store):
/// p50 and p99 latency (µs) and retries per operation for each writer
/// kind, and wall µs per commit over all writers.
const mw_metrics = [_][]const u8{ "t_p50_us", "t_p99_us", "t_retry_op", "v_p50_us", "v_p99_us", "v_retry_op", "wall_us_commit", "t_ckpt_ops", "t_p99_nockpt", "t_ckpt_p50_us", "exec_p99_us", "prep_p50_us", "prep_p99_us", "res_p50_us", "res_p99_us", "sidecar_kib" };

fn mwSample(dir: []const u8, scenario: Scenario, tracked: bool, pass: usize, out: *[mw_metrics.len]f64) !void {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const sub = try sampleDir(&dir_buf, dir, "capture-mw-{s}-{}-{d}", .{ @tagName(scenario), tracked, pass });
    defer removeDir(sub);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/main.zova", .{sub}, 0);
    var store_buf: [std.fs.max_path_bytes]u8 = undefined;
    const store = try std.fmt.bufPrintSentinel(&store_buf, "{s}/vectors.zova", .{sub}, 0);
    {
        // A store is bound to a plain-WAL database, then the set switches.
        var db = try zova.Database.createWithOptions(path, .{ .commit_protocol = .plain_wal });
        defer db.deinit();
        try zova.createVectorStore(store);
        try db.bindVectorStore(store);
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        try db.exec("create table t(id integer primary key, v integer)");
        try db.exec("with recursive n(i) as (select 0 union all select i + 1 from n where i < 999) insert into t select i, 0 from n union all select i + 100000, 0 from n");
        for (1..5) |o| {
            var sql_buf: [160]u8 = undefined;
            try db.exec(try std.fmt.bufPrintSentinel(&sql_buf, "create table o{d}(id integer primary key, v integer); insert into o{d} select id, 0 from t where id < 1000", .{ o, o }, 0));
        }
        try db.setCommitProtocol(.cwal);
        if (tracked) {
            const tracker = try tracking.Tracker.attachDatabase(std.heap.c_allocator, &db);
            defer tracker.deinit();
            _ = try tracker.track("t", .{ .keys = 1 << 40, .bytes = 1 << 50 });
        }
    }
    const dump = std.c.getenv("ZOVA_MW_DUMP") != null;
    var shared: MwShared = .{ .path = path, .tracked = tracked, .dump = dump };
    var writers: [2]MwWriter = .{
        .{ .kind = if (scenario == .prepared or scenario == .prepared4) .prepared else .table, .index = 0, .extra = if (scenario == .prepared4) 4 else 0, .statement = scenario == .split },
        .{ .kind = if (scenario == .split) .vectors else .table, .index = 1 },
    };
    const count: usize = if (scenario == .same or scenario == .split) 2 else 1;
    var threads: [2]std.Thread = undefined;
    for (0..count) |i| threads[i] = try std.Thread.spawn(.{}, mwThread, .{ &shared, &writers[i] });
    while (shared.ready.load(.acquire) < count) std.atomic.spinLoopHint();
    const start = now();
    shared.epoch = start;
    shared.go.store(true, .release);
    for (threads[0..count]) |t| t.join();
    const wall = perOp(start, count * mw_ops);
    for (writers[0..count]) |*w| {
        if (w.err) |err| {
            std.debug.print("mw {s} tracked={} writer {d}: {s}\n", .{ @tagName(scenario), tracked, w.index, @errorName(err) });
            return err;
        }
    }
    if (dump) {
        for (writers[0..count], 0..) |*w, i| {
            std.debug.print("mwcause,{s},{},{d},{d}", .{ @tagName(scenario), tracked, pass, i });
            for (w.causes) |c| std.debug.print(",{d}", .{c});
            std.debug.print("\n", .{});
            for (0..mw_ops) |k| std.debug.print("mwop,{s},{},{d},{d},{d},{d},{d},{d},{d},{d},{},{d},{d},{d},{d},{d}\n", .{
                @tagName(scenario), tracked,      pass,      i,               k,           w.lat[k], w.exec[k],     w.prep[k],
                w.resolve[k],       w.sidecar[k], w.ckpt[k], w.op_retries[k], w.window[k], w.t0[k],  w.prep_flt[k], w.prep_csw[k],
            });
            for (w.retry_log[0..w.retry_logged]) |ev| std.debug.print("mwretry,{s},{},{d},{d},{d},{d},{s},{s}\n", .{
                @tagName(scenario), tracked, pass, i, ev.at, ev.op, retry_stages[ev.stage], retry_errors[ev.err],
            });
        }
    }
    // #450: split writer 0's latencies by whether the operation checkpointed.
    var nockpt: [mw_ops]u64 = undefined;
    var withckpt: [mw_ops]u64 = undefined;
    var n_no: usize = 0;
    var n_ck: usize = 0;
    for (writers[0].lat, writers[0].ckpt) |l, ck| {
        if (ck) {
            withckpt[n_ck] = l;
            n_ck += 1;
        } else {
            nockpt[n_no] = l;
            n_no += 1;
        }
    }
    std.mem.sort(u64, nockpt[0..n_no], {}, std.sort.asc(u64));
    std.mem.sort(u64, withckpt[0..n_ck], {}, std.sort.asc(u64));
    for (writers[0..count]) |*w| {
        std.mem.sort(u64, &w.lat, {}, std.sort.asc(u64));
        std.mem.sort(u64, &w.exec, {}, std.sort.asc(u64));
        std.mem.sort(u64, &w.prep, {}, std.sort.asc(u64));
        std.mem.sort(u64, &w.resolve, {}, std.sort.asc(u64));
        std.mem.sort(u64, &w.sidecar, {}, std.sort.asc(u64));
    }
    const us = struct {
        fn at(lat: []const u64, q: usize) f64 {
            return @as(f64, @floatFromInt(lat[lat.len * q / 100])) / 1000;
        }
    }.at;
    // Writer kinds: `t` (table or prepared) and `v` (vectors; for `same`
    // the second table writer).
    const per_op = @as(f64, @floatFromInt(mw_ops));
    const w0 = &writers[0];
    out.* = .{
        us(&w0.lat, 50),     us(&w0.lat, 99),                                                                         @as(f64, @floatFromInt(w0.retries)) / per_op,   0,                0,                0,                wall,
        @floatFromInt(n_ck), if (n_no > 0) us(nockpt[0..n_no], 99) else 0,                                            if (n_ck > 0) us(withckpt[0..n_ck], 50) else 0, us(&w0.exec, 99), us(&w0.prep, 50), us(&w0.prep, 99), us(&w0.resolve, 50),
        us(&w0.resolve, 99), if (w0.kind == .prepared) @as(f64, @floatFromInt(w0.sidecar[mw_ops / 2])) / 1024 else 0,
    };
    if (count == 2) {
        out[3] = us(&writers[1].lat, 50);
        out[4] = us(&writers[1].lat, 99);
        out[5] = @as(f64, @floatFromInt(writers[1].retries)) / per_op;
    }
}

fn mwMain(dir: []const u8, runs: usize) !void {
    const scenarios = std.enums.values(Scenario);
    var results: [scenarios.len][2][mw_metrics.len][passes]f64 = undefined;
    for (0..runs) |pass| {
        for (0..scenarios.len * 2) |offset| {
            const slot = (pass + offset) % (scenarios.len * 2);
            const sc = slot / 2;
            const tr = (slot + pass) % 2;
            var out: [mw_metrics.len]f64 = undefined;
            try mwSample(dir, scenarios[sc], tr == 1, pass, &out);
            for (out, 0..) |value, m| results[sc][tr][m][pass] = value;
        }
        std.debug.print("pass {d}/{d} done\n", .{ pass + 1, runs });
    }
    std.debug.print("{s:<18} {s:>8}", .{ "scenario", "tracked" });
    for (mw_metrics) |name| std.debug.print(" {s:>15}", .{name});
    std.debug.print("   spread:", .{});
    for (mw_metrics) |name| std.debug.print(" {s:>15}", .{name});
    std.debug.print("\n", .{});
    for (scenarios, 0..) |scenario, sc| {
        for (0..2) |tr| {
            std.debug.print("{s:<18} {s:>8}", .{ @tagName(scenario), if (tr == 1) "yes" else "no" });
            for (0..mw_metrics.len) |m| std.debug.print(" {d:>15.3}", .{median(results[sc][tr][m][0..runs])});
            std.debug.print("         ", .{});
            for (0..mw_metrics.len) |m| {
                const values = results[sc][tr][m][0..runs];
                std.debug.print(" {d:>15.3}", .{std.mem.max(f64, values) - std.mem.min(f64, values)});
            }
            std.debug.print("\n", .{});
        }
        std.debug.print("{s:<18} {s:>8}", .{ @tagName(scenario), "delta" });
        for (0..mw_metrics.len) |m| std.debug.print(" {d:>15.3}", .{median(results[sc][1][m][0..runs]) - median(results[sc][0][m][0..runs])});
        std.debug.print("\n", .{});
    }
}

// ------------------------------------------------------------ reclamation

fn ms(start: std.Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(start.durationTo(now()).toNanoseconds())) / 1e6;
}

fn reclaimSample(dir: []const u8, protocol: Protocol, keyed: bool, tracked: bool, memory: bool, rows: usize) !void {
    const txn_rows = 1000;
    const moved_rows = @min(100_000, rows);
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const sub = try sampleDir(&dir_buf, dir, "capture-reclaim-{s}-{}-{}-{}", .{ @tagName(protocol), keyed, tracked, memory });
    defer removeDir(sub);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/main.zova", .{sub}, 0);
    cwal_mode = protocol == .cwal;
    var db = try zova.Database.createWithOptions(path, .{ .commit_protocol = if (protocol == .cwal) .cwal else .plain_wal });
    defer db.deinit();
    const raw = &db.sqlite_db;
    pc_db = raw.handle;
    errdefer std.debug.print("reclaim: {s}\n", .{raw.errorMessage()});
    if (memory) try raw.exec("pragma temp_store = memory");
    try raw.exec(if (keyed)
        "create table t(a text not null, id integer not null, u integer unique, v integer, primary key(a, id)) without rowid"
    else
        "create table t(id integer primary key, u integer unique, v integer)");
    var tracker_opt: ?*tracking.Tracker = null;
    defer if (tracker_opt) |tr| tr.deinit();
    var id: tracking.Id = 0;
    if (!tracked) db.detachTracker();
    if (tracked) {
        tracker_opt = try tracking.Tracker.attachDatabase(std.heap.c_allocator, &db);
        id = try tracker_opt.?.track("t", .{ .keys = 1 << 40, .bytes = 1 << 50 });
        _ = try tracker_opt.?.register(id, "c", .{}, 0);
    }
    var insert = try raw.prepare(if (keyed) "insert into t(a, id, u, v) values('key-' || (?1 % 97), ?1, ?1, ?2)" else "insert into t(id, u, v) values(?1, ?1, ?2)");
    defer insert.deinit();
    var update = try raw.prepare(if (keyed) "update t set v = ?2 where a = 'key-' || (?1 % 97) and id = ?1" else "update t set v = ?2 where id = ?1");
    defer update.deinit();

    // The retained log: rows / 1,000 revisions; the first and the last ten
    // transactions' µs per row show the cost of a growing log.
    var first: f64 = 0;
    var last: f64 = 0;
    const txns = rows / txn_rows;
    const build = now();
    for (0..txns) |t| {
        const start = now();
        try txBegin(raw);
        for (0..txn_rows) |k| try run(&insert, @intCast(t * txn_rows + k), 0);
        try txCommit(raw);
        const us = perOp(start, txn_rows);
        if (t < 10) first += us / 10;
        if (t + 10 >= txns) last += us / 10;
    }
    const build_ms = ms(build);
    // Moves: every key's row moves from a retained revision to the new one.
    // Spread over the log (stride), so each transaction touches old and new
    // revisions alike.
    const stride = rows / moved_rows;
    const move = now();
    var k: usize = 0;
    while (k < moved_rows) {
        try txBegin(raw);
        for (0..txn_rows) |_| {
            try run(&update, @intCast(k * stride), 1);
            k += 1;
        }
        try txCommit(raw);
    }
    const move_us = perOp(move, moved_rows);
    const tracker = tracker_opt orelse {
        std.debug.print("reclaim protocol={s} key={s} untracked rows={d} build_ms={d:.0} build_first_us_row={d:.2} build_last_us_row={d:.2} move_us_row={d:.2}\n", .{ @tagName(protocol), if (keyed) "keyed" else "rowid", rows, build_ms, first, last, move_us });
        return;
    };

    // Acknowledge the head: every row becomes reclaimable; the ack itself
    // reclaims up to R. Then maintenance until nothing is left.
    var head: i64 = 0;
    {
        var stmt = try raw.prepare("select rev from _zova_ct_state where id = ?1");
        defer stmt.deinit();
        try stmt.bindInt64(1, id);
        _ = try stmt.step();
        head = stmt.columnInt64(0);
    }
    const ack = now();
    try tracker.ack(id, "c", head, 0);
    const ack_ms = ms(ack);
    var calls: std.ArrayList(u64) = .empty;
    defer calls.deinit(std.heap.c_allocator);
    const pc0 = pcRead();
    const maint = now();
    while (true) {
        const start = now();
        const more = (try tracker.maintain(id, 0)).more;
        try calls.append(std.heap.c_allocator, @intCast(start.durationTo(now()).toNanoseconds()));
        if (!more) break;
    }
    const maint_ms = ms(maint);
    const pc1 = pcRead();
    {
        var sql_buf: [64]u8 = undefined;
        var stmt = try raw.prepare(try std.fmt.bufPrintSentinel(&sql_buf, "select count(*) from _zova_ct_log_{d}", .{id}, 0));
        defer stmt.deinit();
        _ = try stmt.step();
        if (stmt.columnInt64(0) != 0) return error.NotReclaimed;
    }
    std.mem.sort(u64, calls.items, {}, std.sort.asc(u64));
    const n = calls.items.len;
    std.debug.print(
        "reclaim protocol={s} key={s} temp={s} rows={d} build_ms={d:.0} build_first_us_row={d:.2} build_last_us_row={d:.2} move_us_row={d:.2} ack_ms={d:.2} calls={d} call_p50_ms={d:.3} call_p99_ms={d:.3} call_max_ms={d:.3} maintain_ms={d:.0} us_per_reclaimed_row={d:.3} ins_per_row={d} pages_per_row={d:.2}\n",
        .{
            @tagName(protocol),                                                       if (keyed) "keyed" else "rowid",
            if (memory) "memory" else "file",                                         rows,
            build_ms,                                                                 first,
            last,                                                                     move_us,
            ack_ms,                                                                   n,
            @as(f64, @floatFromInt(calls.items[n / 2])) / 1e6,                        @as(f64, @floatFromInt(calls.items[n * 99 / 100])) / 1e6,
            @as(f64, @floatFromInt(calls.items[n - 1])) / 1e6,                        maint_ms,
            maint_ms * 1000 / @as(f64, @floatFromInt(rows)),                          (pc1[1] - pc0[1]) / rows,
            @as(f64, @floatFromInt(pc1[2] - pc0[2])) / @as(f64, @floatFromInt(rows)),
        },
    );
}
