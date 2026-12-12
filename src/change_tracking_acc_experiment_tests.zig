//! EXPERIMENT tests (#408 C3 alternative V, `change_tracking_acc_experiment.zig`).
//!
//! Differential oracle: one random workload on two connections, production
//! (trigger-maintained accounting) and V (accumulator flushed at COMMIT).
//! With budgets that never enforce, the log, state row and summaries must
//! be identical after every transaction end, and both must verify.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const tracking = @import("change_tracking.zig");
const acc_experiment = @import("change_tracking_acc_experiment.zig");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const test_support = @import("zova_test_support.zig");

const c = sqlite.c;
const testing = std.testing;

const Side = struct {
    db: *sqlite.Database,
    tracker: *tracking.Tracker,
    id: tracking.Id,
    acc: ?*acc_experiment.Acc = null,

    fn init(v: bool, budgets: tracking.Budgets) !Side {
        const db = try testing.allocator.create(sqlite.Database);
        errdefer testing.allocator.destroy(db);
        db.* = try sqlite.Database.open(":memory:");
        errdefer db.deinit();
        try db.exec("create table t(id integer primary key, u integer unique, v)");
        const tracker = try tracking.Tracker.attach(testing.allocator, db, .own);
        errdefer tracker.deinit();
        const id = try tracker.track("t", budgets);
        const acc = if (v) try acc_experiment.install(db.handle, id, "t") else null;
        // Maintenance reclaims at most 3 rows a call: reclaimable rows
        // stay, and later writes move them back to retained.
        tracker.capture.allowance[1] = 3;
        return .{ .db = db, .tracker = tracker, .id = id, .acc = acc };
    }

    fn deinit(s: *Side) void {
        if (s.acc) |acc| acc.deinit();
        s.tracker.deinit();
        s.db.deinit();
        testing.allocator.destroy(s.db);
    }

    /// Run `sql`; true if it succeeded.
    fn run(s: *Side, sql: [:0]const u8) bool {
        s.db.exec(sql) catch return false;
        return true;
    }

    fn snapshot(s: *Side, buf: []u8) ![]const u8 {
        var w: std.Io.Writer = .fixed(buf);
        const queries = [_][:0]const u8{
            "select coalesce(group_concat(k0 || ':' || rev, ','), '') from (select k0, rev from _zova_ct_log_1 order by k0)",
            "select rev || ' ' || floor || ' ' || rows_retained || ' ' || bytes_retained || ' ' || rows_reclaimable || ' ' || bytes_reclaimable from _zova_ct_state where id = 1",
            "select coalesce(group_concat(rev || ':' || rows || ':' || bytes, ','), '') from (select * from _zova_ct_rev_1 order by rev)",
            "select coalesce(group_concat(id || ':' || u, ','), '') from (select id, u from t order by id)",
        };
        for (queries) |q| {
            var stmt = try s.db.prepare(q);
            defer stmt.deinit();
            if (try stmt.step() != .row) return error.NoRow;
            try w.print("{s} | ", .{stmt.columnText(0)});
        }
        return w.buffered();
    }
};

fn statement(rng: std.Random, buf: []u8) ![:0]const u8 {
    const k = rng.intRangeAtMost(i64, 1, 40);
    const j = rng.intRangeAtMost(i64, 1, 40);
    return switch (rng.uintLessThan(u8, 10)) {
        0 => std.fmt.bufPrintSentinel(buf, "insert into t(id, u, v) values ({d}, {d}, 0)", .{ k, k + 100 }, 0),
        // Multi-row; may fail midway (statement rollback).
        1 => std.fmt.bufPrintSentinel(buf, "insert into t(id, u, v) values ({d}, {d}, 1), ({d}, {d}, 1), ({d}, {d}, 1)", .{ k, k + 100, k + 1, k + 101, j, j + 100 }, 0),
        2 => std.fmt.bufPrintSentinel(buf, "update t set v = v + 1 where id between {d} and {d}", .{ k, k + 5 }, 0),
        // Key change; may fail on a duplicate id.
        3 => std.fmt.bufPrintSentinel(buf, "update t set id = id + {d} where id between {d} and {d}", .{ j, k, k + 3 }, 0),
        4 => std.fmt.bufPrintSentinel(buf, "delete from t where id between {d} and {d}", .{ k, k + 4 }, 0),
        // REPLACE deletions through the unique column.
        5 => std.fmt.bufPrintSentinel(buf, "replace into t(id, u, v) values ({d}, {d}, 2), ({d}, {d}, 2)", .{ k + 50, j + 100, k + 51, k + 100 }, 0),
        6 => std.fmt.bufPrintSentinel(buf, "insert or fail into t(id, u, v) values ({d}, {d}, 3), ({d}, {d}, 3)", .{ k, k + 100, j, j + 100 }, 0),
        7 => std.fmt.bufPrintSentinel(buf, "insert or rollback into t(id, u, v) values ({d}, {d}, 4)", .{ k, k + 100 }, 0),
        8 => std.fmt.bufPrintSentinel(buf, "update t set u = {d} where id = {d}", .{ j + 100, k }, 0),
        else => std.fmt.bufPrintSentinel(buf, "insert or ignore into t(id, u, v) values ({d}, {d}, 5)", .{ k, j + 100 }, 0),
    };
}

fn expectSame(a: *Side, b: *Side) !void {
    var buf_a: [16384]u8 = undefined;
    var buf_b: [16384]u8 = undefined;
    try testing.expectEqualStrings(try a.snapshot(&buf_a), try b.snapshot(&buf_b));
    try testing.expect(try a.tracker.verify(a.id));
    try testing.expect(try b.tracker.verify(b.id));
}

test "experiment V: same log, state and summaries as the trigger-maintained log under statement rollback, savepoints and failures" {
    const big: tracking.Budgets = .{ .keys = 1_000_000, .bytes = 1_000_000_000 };
    var prng = std.Random.DefaultPrng.init(0x408c3);
    const rng = prng.random();
    for (0..20) |_| {
        var a = try Side.init(false, big);
        defer a.deinit();
        var b = try Side.init(true, big);
        defer b.deinit();
        for (0..60) |_| {
            var buf: [512]u8 = undefined;
            switch (rng.uintLessThan(u8, 4)) {
                // One statement in autocommit.
                0 => {
                    const sql = try statement(rng, &buf);
                    try testing.expectEqual(a.run(sql), b.run(sql));
                },
                // An explicit transaction with savepoints.
                1, 2 => {
                    try testing.expect(a.run("begin") and b.run("begin"));
                    var depth: usize = 0;
                    for (0..rng.intRangeAtMost(usize, 1, 12)) |_| {
                        const roll = rng.uintLessThan(u8, 10);
                        const sql: [:0]const u8 = if (roll == 0) "savepoint s" else if (roll == 1 and depth > 0) "rollback to s" else if (roll == 2 and depth > 0) "release s" else try statement(rng, &buf);
                        if (roll == 0) depth += 1;
                        if (roll == 2 and depth > 0) depth -= 1;
                        try testing.expectEqual(a.run(sql), b.run(sql));
                        // `insert or rollback` may have ended the transaction.
                        try testing.expectEqual(c.sqlite3_get_autocommit(a.db.handle), c.sqlite3_get_autocommit(b.db.handle));
                        if (c.sqlite3_get_autocommit(a.db.handle) != 0) break;
                    }
                    if (c.sqlite3_get_autocommit(a.db.handle) == 0) {
                        const end: [:0]const u8 = if (rng.boolean()) "commit" else "rollback";
                        try testing.expect(a.run(end) and b.run(end));
                    }
                },
                // Partial maintenance: some rows become reclaimable, some
                // are reclaimed.
                else => {
                    _ = try a.tracker.maintain(a.id, 0);
                    _ = try b.tracker.maintain(b.id, 0);
                },
            }
            try expectSame(&a, &b);
        }
    }
}

// ------------------------------------------------- CWAL prepared transactions

const Xid = [16]u8;

fn xidOf(n: u8) Xid {
    var x: Xid = @splat(0x7a);
    x[15] = n;
    return x;
}

const CwalHandle = struct {
    db: zova.Database,
    tracker: *tracking.Tracker,
    acc: *acc_experiment.Acc,

    fn open(path: [:0]const u8, id: tracking.Id) !*CwalHandle {
        const h = try testing.allocator.create(CwalHandle);
        errdefer testing.allocator.destroy(h);
        h.db = try zova.Database.open(path);
        errdefer h.db.deinit();
        h.acc = try acc_experiment.register(h.db.sqlite_db.handle, id);
        h.tracker = try tracking.Tracker.attachDatabase(testing.allocator, &h.db);
        return h;
    }

    fn close(h: *CwalHandle) void {
        h.acc.deinit();
        h.tracker.deinit();
        h.db.deinit();
        testing.allocator.destroy(h);
    }

    fn int(h: *CwalHandle, sql: [:0]const u8) !i64 {
        return test_support.testingCount(&h.db, sql);
    }

    fn prepare(h: *CwalHandle, xid: Xid, key: i64) !void {
        const conn = h.db.cwal_conn.?;
        try conn.beginDeclared(1, 1);
        var buf: [96]u8 = undefined;
        try conn.exec(try std.fmt.bufPrintSentinel(&buf, "insert into main.t values ({d}, 'p'), ({d}, 'q')", .{ key, key + 1 }, 0));
        try conn.exec(try std.fmt.bufPrintSentinel(&buf, "update main.t set v = 'r' where id = {d}", .{key}, 0));
        try conn.prepare(xid);
    }

    /// Log rows at `rev` with `key` and `key + 1`, and the accounting
    /// verified.
    fn expectLogged(h: *CwalHandle, id: tracking.Id, key: i64, present: bool) !void {
        var buf: [160]u8 = undefined;
        const n = try h.int(try std.fmt.bufPrintSentinel(&buf, "select count(*) from _zova_ct_log_1 where k0 in ({d}, {d}) and rev = (select rev from _zova_ct_state where id = 1)", .{ key, key + 1 }, 0));
        try testing.expectEqual(@as(i64, if (present) 2 else 0), n);
        try testing.expect(try h.tracker.verify(id));
    }
};

test "experiment V: prepared commit, abort, refusal and restart recovery keep the log and accounting exact" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&path_buf, tmp.sub_path[0..], "main.zova");
    var id: tracking.Id = undefined;
    {
        var db = try test_support.testingCreatePlain(path);
        defer db.deinit();
        _ = try test_support.testingUseWal(&db);
        try db.exec("create table t(id integer primary key, v)");
        const tracker = try tracking.Tracker.attachDatabase(testing.allocator, &db);
        defer tracker.deinit();
        id = try tracker.track("t", .{ .keys = 1_000_000, .bytes = 1_000_000_000 });
        const acc = try acc_experiment.register(db.sqlite_db.handle, id);
        defer acc.deinit();
        try acc_experiment.installSchema(db.sqlite_db.handle, id, "t");
    }
    {
        var db = try zova.Database.open(path);
        defer db.deinit();
        try db.setCommitProtocol(.cwal);
    }

    const xid_restart = xidOf(9);
    {
        const a = try CwalHandle.open(path, id);
        defer a.close();
        // Prepared commit: the flush runs inside prepare's COMMIT, so the
        // images carry the log rows and the counters.
        const rev0 = try a.int("select rev from _zova_ct_state");
        try a.prepare(xidOf(1), 10);
        try testing.expectEqual(cwal_set.Conn.Outcome.committed, (try a.db.cwal_conn.?.resolveOutcome(xidOf(1), true)).outcome);
        try testing.expectEqual(rev0 + 1, try a.int("select rev from _zova_ct_state"));
        try a.expectLogged(id, 10, true);

        // Prepared abort: nothing of it.
        const rows = try a.int("select rows_retained from _zova_ct_state");
        try a.prepare(xidOf(2), 20);
        try testing.expectEqual(cwal_set.Conn.Outcome.aborted, (try a.db.cwal_conn.?.resolveOutcome(xidOf(2), false)).outcome);
        try testing.expectEqual(rows, try a.int("select rows_retained from _zova_ct_state"));
        try testing.expectEqual(rev0 + 1, try a.int("select rev from _zova_ct_state"));
        try a.expectLogged(id, 20, false);

        // Refused prepare (duplicate id): rolled back, the buffer with it.
        try testing.expectError(error.Duplicate, a.prepare(xidOf(1), 30));
        try a.expectLogged(id, 30, false);
        try testing.expectEqual(rows, try a.int("select rows_retained from _zova_ct_state"));
        try a.db.exec("insert into t values (40, 'a'), (41, 'b')");
        try a.expectLogged(id, 40, true);
        try a.expectLogged(id, 30, false);

        // Outstanding at restart.
        try a.prepare(xid_restart, 50);
    }
    const b = try CwalHandle.open(path, id);
    defer b.close();
    try testing.expectEqual(cwal_set.Conn.Outcome.prepared, try b.db.cwal_conn.?.lookupOutcome(xid_restart));
    try testing.expectEqual(cwal_set.Conn.Outcome.committed, (try b.db.cwal_conn.?.resolveOutcome(xid_restart, true)).outcome);
    try b.expectLogged(id, 50, true);
    try b.db.exec("update t set v = 'z' where id in (10, 50)");
    try testing.expect(try b.tracker.verify(id));
}

/// After a transaction: within budget unless an exception flag says why,
/// retained <= H_ret + one transaction's additions, accounting exact.
fn expectBounded(s: *Side, budget: i64, max_additions: i64) !void {
    var st = try s.tracker.status(testing.allocator, s.id);
    defer st.deinit(testing.allocator);
    try testing.expect(st.rows_retained <= budget or st.enforcement_behind or st.oversized_revision);
    try testing.expect(st.rows_retained <= budget * 2 + max_additions);
    try testing.expect(try s.tracker.verify(s.id));
}

test "experiment V: enforcement at the flush keeps the post-commit budget guarantee and the overshoot bounds" {
    const small: tracking.Budgets = .{ .keys = 12, .bytes = 1_000_000_000 };
    var prng = std.Random.DefaultPrng.init(0x408e);
    const rng = prng.random();
    for (0..10) |_| {
        var a = try Side.init(false, small);
        defer a.deinit();
        var b = try Side.init(true, small);
        defer b.deinit();
        for (0..80) |_| {
            var buf: [512]u8 = undefined;
            // At most 3 statements of at most 6 keys each per transaction.
            const explicit = rng.boolean();
            if (explicit) try testing.expect(a.run("begin") and b.run("begin"));
            for (0..if (explicit) rng.intRangeAtMost(usize, 1, 3) else 1) |_| {
                const sql = try statement(rng, &buf);
                // Production and V may differ in floors, so not in which
                // statements fail on refusal; run each on its own.
                _ = a.run(sql);
                _ = b.run(sql);
                if (c.sqlite3_get_autocommit(a.db.handle) != 0 or c.sqlite3_get_autocommit(b.db.handle) != 0) break;
            }
            if (c.sqlite3_get_autocommit(a.db.handle) == 0) _ = a.run("commit");
            if (c.sqlite3_get_autocommit(b.db.handle) == 0) _ = b.run("commit");
            if (rng.uintLessThan(u8, 8) == 0) {
                _ = try a.tracker.maintain(a.id, 0);
                _ = try b.tracker.maintain(b.id, 0);
            }
            try expectBounded(&a, 12, 18);
            try expectBounded(&b, 12, 18);
        }
    }
}
