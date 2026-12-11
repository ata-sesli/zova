//! Bounded change-capture benchmark (#404, gates G2 and G3, preliminary:
//! the sink is a one-column table, not the C3 change log). Pass a directory
//! for the database files, ideally on tmpfs, and run without eatmydata.
//!
//! Variants, on fresh plain-WAL Zova databases:
//! - none: no capture;
//! - untracked: a capture attached and another table tracked; the measured
//!   table is not tracked (G2);
//! - tracked: the measured table tracked, writing keys to the sink (G3).
//! Passes run the variants interleaved, in rotating order. Each metric
//! reports the median over passes.
const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const capture_mod = @import("change_capture.zig");

const passes = 7;
const single = 2000;
const batch = 20000;

const Variant = enum { none, untracked, tracked };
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
    try raw.exec(
        \\create table t(id integer primary key, u integer unique, v integer);
        \\create table other(id integer primary key, v integer);
        \\create table sink(k0);
    );
    var capture: ?*capture_mod.Capture = null;
    defer if (capture) |cap| cap.deinit();
    if (variant != .none) {
        const name = if (variant == .tracked) "t" else "other";
        try capture_mod.installTriggers(std.heap.c_allocator, raw, "main", name, .{ .insert = "insert into sink(k0)" });
        capture = try capture_mod.Capture.attach(std.heap.c_allocator, raw, .own);
        try capture.?.track("main", name);
    }

    var insert = try raw.prepare("insert into t(id, u, v) values(?1, ?1, ?2)");
    defer insert.deinit();
    var update = try raw.prepare("update t set v = ?2 where id = ?1");
    defer update.deinit();
    var delete = try raw.prepare("delete from t where id = ?1 and ?2 = ?2");
    defer delete.deinit();
    // Replaces row ?1 by a row with a new key and the same `u`: one
    // REPLACE deletion and one insert.
    var replace = try raw.prepare("replace into t(id, u, v) values(?1 + 1000000000, ?1, ?2)");
    defer replace.deinit();
    const ops = [_]*sqlite.Statement{ &insert, &update, &delete, &replace };

    // One-row transactions (autocommit), then batches in one transaction.
    // Each phase after the inserts starts from `single` (or `batch`) rows.
    for (ops, 0..) |stmt, i| {
        if (stmt != &insert) {
            try raw.exec("delete from t");
            for (0..single) |k| try run(&insert, @intCast(k), 0);
        }
        const start = now();
        for (0..single) |k| try run(stmt, @intCast(k), 1);
        out[i] = perOp(start, single);
        try raw.exec("delete from t");
    }
    for (ops, 0..) |stmt, i| {
        if (stmt != &insert) {
            try raw.exec("delete from t");
            try raw.exec("begin");
            for (0..batch) |k| try run(&insert, @intCast(k), 0);
            try raw.exec("commit");
        }
        try raw.exec("begin");
        const start = now();
        for (0..batch) |k| try run(stmt, @intCast(k), 1);
        try raw.exec("commit");
        out[ops.len + i] = perOp(start, batch);
        if (stmt == &insert) try raw.exec("delete from t");
    }
    if (variant == .tracked and capture.?.stats.discarded != 0) return error.UnexpectedDiscard;
}

fn median(values: []f64) f64 {
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    return values[values.len / 2];
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: {s} <directory>\n", .{args[0]});
        return error.InvalidArgument;
    }
    var results: [3][metrics.len][passes]f64 = undefined;
    const variants = [_]Variant{ .none, .untracked, .tracked };
    for (0..passes) |pass| {
        for (0..variants.len) |offset| {
            const v = (pass + offset) % variants.len;
            var out: [metrics.len]f64 = undefined;
            try sample(args[1], variants[v], pass, &out);
            for (out, 0..) |value, m| results[v][m][pass] = value;
        }
        std.debug.print("pass {d}/{d} done\n", .{ pass + 1, passes });
    }
    std.debug.print("{s:<22} {s:>9} {s:>9} {s:>9} {s:>10} {s:>10}\n", .{ "metric (median)", "none", "untracked", "tracked", "G2 delta", "G3 delta" });
    for (metrics, 0..) |name, m| {
        const none = median(&results[0][m]);
        const untracked = median(&results[1][m]);
        const tracked = median(&results[2][m]);
        std.debug.print("{s:<22} {d:>9.3} {d:>9.3} {d:>9.3} {d:>10.3} {d:>10.3}\n", .{ name, none, untracked, tracked, untracked - none, tracked - none });
    }
}
