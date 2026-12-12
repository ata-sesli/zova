//! Bounded change-capture and change-tracking benchmark (#404, #408; gates
//! G2 and G3). Pass a directory for the database files, ideally on tmpfs,
//! and run without eatmydata.
//!
//! Variants, on fresh plain-WAL Zova databases:
//! - none: no capture;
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
//! - multi_none, multi_logged: every timed transaction also writes a row
//!   of `other` (one of 1,000), with no tracking, and with both tables
//!   tracked into their logs: compare multi_logged with multi_none. One-row
//!   transactions are explicit (BEGIN, the row, the `other` row, COMMIT).
//! Tracker variants run maintenance, untimed, before each timed phase.
//! Passes run the variants interleaved, in rotating order. Each metric
//! reports the median over passes. Optional arguments select variants
//! (comma-separated; `none` always runs) and the number of passes.
const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const capture_mod = @import("change_capture.zig");
const tracking = @import("change_tracking.zig");

const passes = 7;
const single = 2000;
const batch = 20000;

const Variant = enum { none, untracked, tracked, untracked_log, logged, retained, enforced, keyed_none, keyed, keyed_retained, multi_none, multi_logged };

fn tracksLog(variant: Variant) bool {
    return switch (variant) {
        .untracked_log, .logged, .retained, .enforced, .keyed, .keyed_retained, .multi_logged => true,
        else => false,
    };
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

/// One variant's sample: every metric once, on a fresh database.
fn sample(dir: []const u8, variant: Variant, pass: usize, out: *[metrics.len]f64) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/capture-{s}-{d}.zova", .{ dir, @tagName(variant), pass }, 0);
    var db = try zova.Database.createWithOptions(path, .{ .commit_protocol = .plain_wal });
    defer {
        db.deinit();
        for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const name = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ path, suffix }, 0) catch continue;
            _ = std.c.unlink(name.ptr);
        }
    }
    const raw = &db.sqlite_db;
    errdefer std.debug.print("{s}: {s}\n", .{ @tagName(variant), raw.errorMessage() });
    const keyed = variant == .keyed_none or variant == .keyed or variant == .keyed_retained;
    try raw.exec(if (keyed)
        \\create table t(a text not null, id integer not null, u integer unique, v integer, primary key(a, id)) without rowid;
        \\create table other(id integer primary key, v integer);
        \\create table sink(k0);
    else
        \\create table t(id integer primary key, u integer unique, v integer);
        \\create table other(id integer primary key, v integer);
        \\create table sink(k0);
    );
    var capture: ?*capture_mod.Capture = null;
    defer if (capture) |cap| cap.deinit();
    var tracker: ?*tracking.Tracker = null;
    var tracked: [2]tracking.Id = .{ 0, 0 };
    var tracked_count: usize = 0;
    defer if (tracker) |tr| tr.deinit();
    if (tracksLog(variant)) {
        tracker = try tracking.Tracker.attachDatabase(std.heap.c_allocator, &db);
        const keys: u64 = if (variant == .enforced) 1000 else 1 << 40;
        tracked[0] = try tracker.?.track(if (variant == .untracked_log) "other" else "t", .{ .keys = keys, .bytes = 1 << 50 });
        tracked_count = 1;
        if (variant == .retained or variant == .keyed_retained) _ = try tracker.?.register(tracked[0], "lagging", .{}, 0);
        if (variant == .multi_logged) {
            tracked[1] = try tracker.?.track("other", .{ .keys = keys, .bytes = 1 << 50 });
            tracked_count = 2;
        }
    } else if (variant != .none and !keyed) {
        const name = if (variant == .tracked) "t" else "other";
        try capture_mod.installTriggers(std.heap.c_allocator, raw, "main", name, .{ .insert = "insert into sink(k0)" });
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
    const multi = variant == .multi_none or variant == .multi_logged;
    var touch = try raw.prepare("insert or replace into other(id, v) values (?1 % 1000, ?2)");
    defer touch.deinit();

    // One-row transactions (autocommit), then batches in one transaction.
    // Each phase after the inserts starts from `single` (or `batch`) rows.
    for (ops, 0..) |stmt, i| {
        if (stmt != &insert) {
            try clear(raw, variant, tracker, ids);
            for (0..single) |k| try run(&insert, @intCast(k), 0);
        }
        try maintain(raw, variant, tracker, ids);
        const start = now();
        for (0..single) |k| {
            if (multi) try raw.exec("begin");
            try run(stmt, @intCast(k), 1);
            if (multi) {
                try run(&touch, @intCast(k), 1);
                try raw.exec("commit");
            }
        }
        out[i] = perOp(start, single);
        try clear(raw, variant, tracker, ids);
    }
    for (ops, 0..) |stmt, i| {
        if (stmt != &insert) {
            try clear(raw, variant, tracker, ids);
            try raw.exec("begin");
            for (0..batch) |k| try run(&insert, @intCast(k), 0);
            try raw.exec("commit");
        }
        try maintain(raw, variant, tracker, ids);
        try raw.exec("begin");
        const start = now();
        for (0..batch) |k| {
            try run(stmt, @intCast(k), 1);
            if (multi) try run(&touch, @intCast(k), 1);
        }
        try raw.exec("commit");
        out[ops.len + i] = perOp(start, batch);
        if (stmt == &insert) try clear(raw, variant, tracker, ids);
    }
    if (variant == .tracked and capture.?.stats.discarded != 0) return error.UnexpectedDiscard;
}

fn median(values: []f64) f64 {
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    return values[values.len / 2];
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2 or args.len > 4) {
        std.debug.print("usage: {s} <directory> [variant,variant,...] [passes]\n", .{args[0]});
        return error.InvalidArgument;
    }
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
    const runs = if (args.len == 4) try std.fmt.parseInt(usize, args[3], 10) else passes;
    if (runs == 0 or runs > passes) return error.InvalidArgument;
    var results: [selected.len][metrics.len][passes]f64 = undefined;
    for (0..runs) |pass| {
        for (0..variants.len) |offset| {
            const v = (pass + offset) % variants.len;
            var out: [metrics.len]f64 = undefined;
            try sample(args[1], variants[v], pass, &out);
            for (out, 0..) |value, m| results[v][m][pass] = value;
        }
        std.debug.print("pass {d}/{d} done\n", .{ pass + 1, runs });
    }
    std.debug.print("{s:<22}", .{"metric (median)"});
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
}
