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
//! Tracker variants run maintenance, untimed, before each timed phase.
//! - log_only, log_summary, log_counters: logged with parts of the log's
//!   trigger work removed, for attribution (log row only; plus the
//!   revision summary; plus the counters, without enforcement).
//! Passes run the variants interleaved, in rotating order. Each metric
//! reports the median over passes. Optional arguments select variants
//! (comma-separated; `none` always runs) and the number of passes.
const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const capture_mod = @import("change_capture.zig");
const tracking = @import("change_tracking.zig");
const acc_experiment = @import("change_tracking_acc_experiment.zig");

const passes = 7;
const single = 2000;
const batch = 20000;

const Variant = enum { none, untracked, tracked, untracked_log, log_only, log_summary, log_counters, logged, enforced, x_noguard, x_noafter_pi, x_plainsink, x_plain_log, x_upsert_const, x_sub_noupsert, x_plain_log_mem, x_logged_mem, x_enforced_mem, xb_min, xb_nodel, xi_inline, xs_acc, v_acc, v_acc_min, x_pages1, x_pages4 };

fn tracksLog(variant: Variant) bool {
    return switch (variant) {
        .untracked_log, .log_only, .log_summary, .log_counters, .logged, .enforced, .x_noguard, .x_noafter_pi, .x_plainsink, .x_plain_log, .x_upsert_const, .x_sub_noupsert, .x_plain_log_mem, .x_logged_mem, .x_enforced_mem, .xb_min, .xb_nodel, .xi_inline, .xs_acc, .v_acc, .v_acc_min => true,
        else => false,
    };
}

/// Component attribution: remove parts of the log's trigger work.
/// log_only: no summary, counters or enforcement; log_summary: the
/// summary only; log_counters: summary and counters, no enforcement.
fn strip(raw: *sqlite.Database, variant: Variant, id: tracking.Id) !void {
    var buf: [2048]u8 = undefined;
    switch (variant) {
        .log_only => try raw.exec(try std.fmt.bufPrintSentinel(&buf, "drop trigger _zova_ct_{d}_li; drop trigger _zova_ct_{d}_lu; drop trigger _zova_ct_{d}_ld; drop trigger _zova_ct_{d}_e;", .{ id, id, id, id }, 0)),
        .log_summary => {
            try raw.exec(try std.fmt.bufPrintSentinel(&buf, "drop trigger _zova_ct_{d}_li; drop trigger _zova_ct_{d}_lu; drop trigger _zova_ct_{d}_ld; drop trigger _zova_ct_{d}_e;", .{ id, id, id, id }, 0));
            const bump = "insert into _zova_ct_rev_{d}(rev, rows, bytes) values (new.rev, 1, new.bytes) on conflict(rev) do update set rows = rows + 1, bytes = bytes + excluded.bytes;";
            try raw.exec(try std.fmt.bufPrintSentinel(&buf, "create trigger _zova_ct_{d}_li after insert on _zova_ct_log_{d} begin " ++ bump ++ " end;" ++
                "create trigger _zova_ct_{d}_lu after update of rev on _zova_ct_log_{d} begin update _zova_ct_rev_{d} set rows = rows - 1, bytes = bytes - old.bytes where rev = old.rev;" ++
                " delete from _zova_ct_rev_{d} where rev = old.rev and rows = 0; " ++ bump ++ " end;", .{ id, id, id, id, id, id, id, id }, 0));
        },
        .x_noguard => try raw.exec(try std.fmt.bufPrintSentinel(&buf, "drop trigger _zova_ct_{d}_li; drop trigger _zova_ct_{d}_lu; drop trigger _zova_ct_{d}_ld; drop trigger _zova_ct_{d}_e; drop trigger _zova_ct_{d}_bi; drop trigger _zova_ct_{d}_bu; drop trigger _zova_ct_{d}_bd;", .{ id, id, id, id, id, id, id }, 0)),
        .x_noafter_pi => try raw.exec(try std.fmt.bufPrintSentinel(&buf, "drop trigger _zova_ct_{d}_li; drop trigger _zova_ct_{d}_lu; drop trigger _zova_ct_{d}_ld; drop trigger _zova_ct_{d}_e; drop trigger _zova_ct_{d}_pi;", .{ id, id, id, id, id }, 0)),
        .x_plainsink => {
            try raw.exec(try std.fmt.bufPrintSentinel(&buf, "drop trigger _zova_ct_{d}_li; drop trigger _zova_ct_{d}_lu; drop trigger _zova_ct_{d}_ld; drop trigger _zova_ct_{d}_e; drop trigger _zova_ct_{d}_bi; drop trigger _zova_ct_{d}_bu; drop trigger _zova_ct_{d}_bd;", .{ id, id, id, id, id, id, id }, 0));
            try raw.exec("drop trigger _zova_ct_1_pi; create trigger _zova_ct_1_pi after insert on t when _zova_ct_pending('main', '1') begin insert into other(id) select k0 from _zova_ct_drain('main', '1') where true; end;");
        },
        .x_plain_log, .x_upsert_const, .x_sub_noupsert, .x_plain_log_mem => {
            try raw.exec(try std.fmt.bufPrintSentinel(&buf, "drop trigger _zova_ct_{d}_li; drop trigger _zova_ct_{d}_lu; drop trigger _zova_ct_{d}_ld; drop trigger _zova_ct_{d}_e; drop trigger _zova_ct_{d}_bi; drop trigger _zova_ct_{d}_bu; drop trigger _zova_ct_{d}_bd; drop trigger _zova_ct_{d}_pi;", .{ id, id, id, id, id, id, id, id }, 0));
            try raw.exec(switch (variant) {
                .x_plain_log, .x_plain_log_mem => "create trigger _zova_ct_1_pi after insert on t when _zova_ct_pending('main', '1') begin insert into _zova_ct_log_1(k0, rev) select k0, 0 from _zova_ct_drain('main', '1') where true; end;",
                .x_upsert_const => "create trigger _zova_ct_1_pi after insert on t when _zova_ct_pending('main', '1') begin insert into _zova_ct_log_1(k0, rev) select k0, 0 from _zova_ct_drain('main', '1') where true on conflict(k0) do update set rev = excluded.rev where rev <> excluded.rev; end;",
                else => "create trigger _zova_ct_1_pi after insert on t when _zova_ct_pending('main', '1') begin insert into _zova_ct_log_1(k0, rev) select k0, (select rev from _zova_ct_state where id = 1) from _zova_ct_drain('main', '1') where true; end;",
            });
        },
        .xb_min, .xb_nodel, .v_acc_min => {
            const hard = "(rows_retained > key_budget * retained_multiplier or bytes_retained > byte_budget * retained_multiplier or rows_reclaimable > key_budget * reclaimable_multiplier or bytes_reclaimable > byte_budget * reclaimable_multiplier)";
            const body = if (variant == .xb_min or variant == .v_acc_min) "update _zova_ct_state set rev = rev + 1, txid = _zova_ct_txn() where id = 1;" else "update _zova_ct_state set rev = rev + 1, txid = _zova_ct_txn() where id = 1; update _zova_ct_state set rows_retained = rows_retained where id = 1 and (rows_retained > key_budget or bytes_retained > byte_budget);" ++
                " select _zova_ct_refuse('main', '1'), raise(abort, 'TrackingBackpressure') from _zova_ct_state where id = 1 and " ++ hard ++ ";";
            for ([_][]const u8{ "i", "u", "d" }, [_][]const u8{ "insert", "update", "delete" }) |sfx, ev| {
                try raw.exec(try std.fmt.bufPrintSentinel(&buf, "drop trigger _zova_ct_1_b{s}; create trigger _zova_ct_1_b{s} before {s} on t when _zova_ct_guard('main', '1') and ((select txid from _zova_ct_state where id = 1) is not _zova_ct_txn()) begin {s} end;", .{ sfx, sfx, ev, body }, 0));
            }
        },
        // Insert path only (all inserted keys are new): valid for the
        // insert metrics, not for the others.
        .xi_inline => try raw.exec("drop trigger _zova_ct_1_li; drop trigger _zova_ct_1_i; create trigger _zova_ct_1_i after insert on t begin" ++
            " insert into _zova_ct_log_1(k0, rev) select new.rowid, (select rev from _zova_ct_state where id = 1) where true on conflict(k0) do update set rev = excluded.rev where rev <> excluded.rev;" ++
            " insert into _zova_ct_rev_1(rev, rows, bytes) values ((select rev from _zova_ct_state where id = 1), 1, 16) on conflict(rev) do update set rows = rows + 1, bytes = bytes + excluded.bytes;" ++
            " update _zova_ct_state set rows_retained = rows_retained + 1, bytes_retained = bytes_retained + 16 where id = 1; end;"),
        .xs_acc => {
            try raw.exec("drop trigger _zova_ct_1_li; create trigger _zova_ct_1_li after insert on _zova_ct_log_1 begin update _zova_ct_state set rows_retained = rows_retained + 1, bytes_retained = bytes_retained + new.bytes where id = 1; end;");
            const body = "insert or replace into _zova_ct_rev_1(rev, rows, bytes) select rev, 1, 16 from _zova_ct_state where id = 1; update _zova_ct_state set rev = rev + 1, txid = _zova_ct_txn() where id = 1; update _zova_ct_state set rows_retained = rows_retained where id = 1 and (rows_retained > key_budget or bytes_retained > byte_budget);";
            for ([_][]const u8{ "i", "u", "d" }, [_][]const u8{ "insert", "update", "delete" }) |sfx, ev| {
                try raw.exec(try std.fmt.bufPrintSentinel(&buf, "drop trigger _zova_ct_1_b{s}; create trigger _zova_ct_1_b{s} before {s} on t when _zova_ct_guard('main', '1') and ((select txid from _zova_ct_state where id = 1) is not _zova_ct_txn()) begin {s} end;", .{ sfx, sfx, ev, body }, 0));
            }
        },
        .log_counters => try raw.exec(try std.fmt.bufPrintSentinel(&buf, "drop trigger _zova_ct_{d}_e;", .{id}, 0)),
        else => {},
    }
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
fn maintain(raw: *sqlite.Database, variant: Variant, tracker: ?*tracking.Tracker, id: tracking.Id) !void {
    const tr = tracker orelse return;
    switch (variant) {
        // No counters to drive maintenance: empty the log directly.
        .log_only, .log_summary, .x_noguard, .x_noafter_pi, .x_plainsink, .x_plain_log, .x_upsert_const, .x_sub_noupsert, .x_plain_log_mem => {
            var buf: [512]u8 = undefined;
            try raw.exec(try std.fmt.bufPrintSentinel(&buf, "delete from _zova_ct_log_{d}; delete from _zova_ct_rev_{d};" ++
                " update _zova_ct_state set floor = rev, rows_retained = 0, bytes_retained = 0, rows_reclaimable = 0, bytes_reclaimable = 0 where id = {d}", .{ id, id, id }, 0));
        },
        else => while ((try tr.maintain(id, 0)).more) {},
    }
}

/// Empty `t` between phases, with maintenance before and after.
fn clear(raw: *sqlite.Database, variant: Variant, tracker: ?*tracking.Tracker, id: tracking.Id) !void {
    try maintain(raw, variant, tracker, id);
    try raw.exec("delete from t");
    try maintain(raw, variant, tracker, id);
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
    try raw.exec(
        \\create table t(id integer primary key, u integer unique, v integer);
        \\create table other(id integer primary key, v integer);
        \\create table sink(k0);
    );
    var capture: ?*capture_mod.Capture = null;
    defer if (capture) |cap| cap.deinit();
    var tracker: ?*tracking.Tracker = null;
    var tracked_id: tracking.Id = 0;
    defer if (tracker) |tr| tr.deinit();
    if (tracksLog(variant)) {
        tracker = try tracking.Tracker.attachDatabase(std.heap.c_allocator, &db);
        const keys: u64 = if (variant == .enforced or variant == .x_enforced_mem) 1000 else 1 << 40;
        tracked_id = try tracker.?.track(if (variant == .untracked_log) "other" else "t", .{ .keys = keys, .bytes = 1 << 50 });
        try strip(raw, variant, tracked_id);
        if (variant == .v_acc or variant == .v_acc_min) _ = try acc_experiment.install(raw.handle, tracked_id, "t");
        if (std.c.getenv("ZOVA_BENCH_DUMP") != null) {
            var dump = try raw.prepare("select sql from sqlite_schema where sql is not null and name like '_zova_ct%' order by type, name");
            defer dump.deinit();
            while (try dump.step() == .row) std.debug.print("{s};\n", .{dump.columnText(0)});
            return error.Dumped;
        }
        if (variant == .x_plain_log_mem or variant == .x_logged_mem or variant == .x_enforced_mem) try raw.exec("pragma temp_store = memory");
    } else if (variant == .x_pages1 or variant == .x_pages4) {
        // Control: no tracking, plain triggers writing one row into each of
        // one or four other tables per changed row.
        const n: usize = if (variant == .x_pages1) 1 else 4;
        var buf: [1024]u8 = undefined;
        for (1..n + 1) |i| {
            try raw.exec(try std.fmt.bufPrintSentinel(&buf, "create table p{d}(k integer primary key, r);" ++
                " create trigger p{d}_i after insert on t begin insert or replace into p{d} values (new.id, {d}); end;" ++
                " create trigger p{d}_u after update on t begin insert or replace into p{d} values (new.id, {d}); end;" ++
                " create trigger p{d}_d after delete on t begin insert or replace into p{d} values (old.id, {d}); end;", .{ i, i, i, i, i, i, i, i, i, i }, 0));
        }
    } else if (variant != .none) {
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
            try clear(raw, variant, tracker, tracked_id);
            for (0..single) |k| try run(&insert, @intCast(k), 0);
        }
        try maintain(raw, variant, tracker, tracked_id);
        const start = now();
        for (0..single) |k| try run(stmt, @intCast(k), 1);
        out[i] = perOp(start, single);
        try clear(raw, variant, tracker, tracked_id);
    }
    for (ops, 0..) |stmt, i| {
        if (stmt != &insert) {
            try clear(raw, variant, tracker, tracked_id);
            try raw.exec("begin");
            for (0..batch) |k| try run(&insert, @intCast(k), 0);
            try raw.exec("commit");
        }
        try maintain(raw, variant, tracker, tracked_id);
        try raw.exec("begin");
        const start = now();
        for (0..batch) |k| try run(stmt, @intCast(k), 1);
        try raw.exec("commit");
        out[ops.len + i] = perOp(start, batch);
        if (stmt == &insert) try clear(raw, variant, tracker, tracked_id);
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
