//! What a commit that failed, or whose process died, leaves behind for the
//! handles that go on: the restart of a WAL that stopped half-way (#874), a
//! query whose function writes (#906), and a close without a rollback (#892).
//! Built with CWAL's test hooks (build.zig: test-cwal-membership-8).

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const test_child = @import("test_child.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};

const testing = std.testing;
const c = sqlite.c;
const Database = zova.Database;

const both = "update main.t set v = v + 1; update vector_store.t set v = v + 1";

const Set = struct {
    d: membership.Dir,
    main: [:0]const u8,
    a: Database,
    b: Database,
    /// What both files hold.
    right: i64 = 1,

    fn init(set: *Set) !void {
        set.* = .{ .d = .init(), .main = undefined, .a = undefined, .b = undefined };
        errdefer set.d.deinit();
        set.main = try set.d.path("main.zova");
        try membership.createSet(set.main, try set.d.path("store.zova"));
        set.a = try membership.openWaiting(set.main);
        errdefer set.a.deinit();
        try set.a.exec("create table main.t(v); create table vector_store.t(v); create table main.log(x); create table main.b(x); insert into main.b values (zeroblob(9))");
        try set.a.exec("insert into main.t values (1); insert into vector_store.t values (1)");
        set.b = try membership.openWaiting(set.main);
    }

    fn deinit(set: *Set) void {
        set.b.deinit();
        set.a.deinit();
        set.d.deinit();
    }

    /// Both files hold the same number everywhere, `right`.
    fn expect(set: *Set) !void {
        for ([_]*Database{ &set.a, &set.b }) |db| {
            try testing.expectEqual(set.right, try number(db, "select v from main.t"));
            try testing.expectEqual(set.right, try number(db, "select v from vector_store.t"));
        }
    }

    fn write(set: *Set, db: *Database) !void {
        try db.begin();
        errdefer db.rollback() catch {};
        try db.exec(both);
        try db.commit();
        set.right += 1;
    }

    /// The first write after another process has died. If it is the one that
    /// finds the dead commit, it is refused, and the next one recovers.
    fn writeAfterDeath(set: *Set) !void {
        set.write(&set.a) catch |err| {
            if (err != error.Busy) return err;
            try set.write(&set.a);
        };
    }
};

fn number(db: *Database, sql: [:0]const u8) !i64 {
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

fn arm(tag: []const u8, at: usize, sticky: bool) void {
    cwal.fault.fail_seen = 0;
    cwal.fault.fail_at = at;
    cwal.fault.fail_sticky = sticky;
    cwal.fault.fail_tag = tag;
}

/// A write that fails can have written a part, and for a WAL header that is
/// all of it or nothing: the next one writes nothing.
fn nothingWritten() void {
    while (true) {
        const state = cwal.fault.rng;
        if (cwal.fault.random() % 2 != 0) continue;
        cwal.fault.rng = state;
        return;
    }
}

fn disarm() void {
    cwal.fault.fail_tag = null;
    cwal.fault.fail_at = 0;
    cwal.fault.fail_sticky = false;
}

// ---- #874

/// The WALs are copied, a query is open, and the write that restarts them
/// fails at each of its first writes to a WAL.
fn restartFails(one: bool) !void {
    for ([_]bool{ false, true }) |inside| for (1..5) |at| {
        errdefer std.debug.print("^ one file {}, in a transaction {}, write {d}\n", .{ one, inside, at });
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        const a = &set.a;
        _ = try a.checkpoint(.full);
        var query = try a.sqlite_db.prepare("select v from main.t union all select v from main.t");
        defer query.deinit();
        try testing.expect(try query.step() == .row);
        if (inside or !one) try a.begin();
        arm("write-wal", at, false);
        nothingWritten();
        const written: anyerror!void = failing: {
            a.exec(if (one) "insert into main.log values (1)" else both) catch |err| break :failing err;
            if (inside or !one) a.commit() catch |err| break :failing err;
        };
        disarm();
        if (written) |_| {
            if (!one) set.right += 1;
        } else |_| {
            if (inside or !one) try a.rollback();
            // Nothing was published, so nothing is blocked.
            if (a.cwal_conn.?.undoneReads() == 0) {
                try testing.expectEqual(null, a.cwal_conn.?.own_fence);
                try set.write(a);
                try testing.expect(try query.step() == .row);
                try testing.expect(try query.step() == .done);
            }
        }
        try query.reset();
        try set.expect();
        try set.write(&set.b);
        try set.write(a);
        try set.expect();
        try membership.expectHealthy(a);
    };
}

fn restarts() !void {
    try restartFails(true);
    try restartFails(false);
}

test "#874: a write works again right after the restart of a WAL has failed" {
    if (!cwal_set.available) return error.SkipZigTest;
    try restarts();
}

/// The disk goes on failing, or the WAL can't be opened: the files are blocked
/// until the rollback, and nothing is lost.
fn blocked(tag: []const u8) !void {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    _ = try set.a.checkpoint(.full);
    try set.a.begin();
    try set.a.exec(both);
    arm(tag, 1, true);
    nothingWritten();
    const committed: anyerror!void = set.a.commit();
    disarm();
    try testing.expect(std.meta.isError(committed));
    try testing.expect(set.a.cwal_conn.?.own_fence != null);
    try set.a.rollback();
    try set.expect();
    try set.write(&set.a);
    try set.write(&set.b);
    try set.expect();
    try membership.expectHealthy(&set.b);
}

test "#874: a restart that can't be finished blocks the files until the rollback" {
    if (!cwal_set.available) return error.SkipZigTest;
    try blocked("write-wal,rollback-restart");
    try blocked("write-wal,rollback-open-wal");
}

/// With `first`, the WALs are there and copied before.
fn failToRestart(main: [:0]const u8, first: bool) !void {
    var db = try Database.open(main);
    if (first) {
        try db.begin();
        try db.exec(both);
        try db.commit();
        _ = try db.checkpoint(.full);
    }
    try db.begin();
    try db.exec(both);
    arm("write-wal", 1, false);
    nothingWritten();
    db.commit() catch {};
    test_child.exit(1);
}

test "#874: a death right after the new WAL header was written loses nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |alone| {
        var set: Set = undefined;
        try set.init();
        var closed = false;
        defer if (closed) set.d.deinit() else set.deinit();
        _ = try set.a.checkpoint(.full);
        if (alone) {
            set.b.deinit();
            set.a.deinit();
            closed = true;
        }
        var child = try test_child.spawn(failToRestart, .{ set.main, alone }, .{ .env = &.{.{ "CWAL_KILL", "rollback-restarted-m0" }} });
        try testing.expect((try child.wait()) != .exited);
        if (alone) {
            set.right += 1;
            set.a = try membership.openWaiting(set.main);
            set.b = try membership.openWaiting(set.main);
            closed = false;
        }
        try set.expect();
        try set.writeAfterDeath();
        try set.write(&set.b);
        try set.expect();
        try membership.expectHealthy(&set.a);
    }
}

fn writeAndDie(main: [:0]const u8) !void {
    var db = try membership.openWaiting(main);
    try db.begin();
    try db.exec(both);
    db.commit() catch {};
    test_child.exit(1);
}

/// A checkpoint restarts a WAL in the wal-index and can't empty the file. Then
/// another process dies in a commit before its first frame.
fn oldWalBesideDeath() !void {
    for (1..7) |at| {
        errdefer std.debug.print("^ truncation {d}\n", .{at});
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        for (0..3) |_| try set.write(&set.a);
        arm("truncate", at, false);
        _ = set.a.checkpoint(.truncate) catch {};
        disarm();
        var child = try test_child.spawn(writeAndDie, .{set.main}, .{ .env = &.{.{ "CWAL_KILL", "hook" }} });
        try testing.expect((try child.wait()) != .exited);
        try set.expect();
        try set.writeAfterDeath();
        try set.write(&set.b);
        var third = try membership.openWaiting(set.main);
        third.deinit();
        try set.expect();
        try membership.expectHealthy(&set.a);
    }
}

test "#874: a WAL that a checkpoint could not empty is not taken for someone else's work" {
    if (!cwal_set.available) return error.SkipZigTest;
    try oldWalBesideDeath();
}

fn writeAlone(main: [:0]const u8) !void {
    var db = try membership.openWaiting(main);
    db.exec("insert into main.log values (1)") catch {};
    test_child.exit(1);
}

// A process dies when it has restarted a WAL in the wal-index and before it
// writes the file's header. The handle that finds it has noted for a commit
// of its own that the WAL was copied: that says nothing about this one.
test "#874: a death between the two parts of a restart loses nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |two| {
        errdefer std.debug.print("^ both files {}\n", .{two});
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        _ = try set.a.checkpoint(.full);
        try set.write(&set.a);
        try testing.expect(set.a.cwal_conn.?.wal_copied != 0);
        try set.write(&set.b);
        _ = try set.b.checkpoint(.full);
        const env = &.{ .{ "CWAL_CRASH_TAG", "write-wal" }, .{ "CWAL_CRASH_AT", "1" } };
        var child = try if (two) test_child.spawn(writeAndDie, .{set.main}, .{ .env = env }) else test_child.spawn(writeAlone, .{set.main}, .{ .env = env });
        try testing.expect((try child.wait()) != .exited);
        try set.expect();
        try set.writeAfterDeath();
        try testing.expectEqual(0, try number(&set.b, "select count(*) from main.log"));
        try set.write(&set.b);
        try set.expect();
        try membership.expectHealthy(&set.a);
    }
}

// ---- #906

/// SQL function: writes one row through the handle that runs the query.
fn put(ctx: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
    const db: *Database = @ptrCast(@alignCast(c.sqlite3_user_data(ctx)));
    db.exec("insert into main.log values (1)") catch |err| {
        c.sqlite3_result_error(ctx, @errorName(err).ptr, -1);
        return;
    };
    c.sqlite3_result_int(ctx, 1);
}

/// A process dies when its commit has published one of two files.
fn leaveFence(set: *Set) !void {
    if (c.sqlite3_create_function_v2(set.a.sqlite_db.handle, "put", 0, c.SQLITE_UTF8, &set.a, put, null, null, null) != c.SQLITE_OK) return error.SqliteError;
    var child = try test_child.spawn(writeAndDie, .{set.main}, .{ .env = &.{.{ "CWAL_KILL", "hdr-m0" }} });
    try testing.expect((try child.wait()) != .exited);
}

fn functionWrites() !void {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try leaveFence(&set);
    // The first query finds the dead commit, or the function does.
    _ = number(&set.a, "select put()") catch 0;
    _ = try number(&set.a, "select put()");
    try testing.expect(try number(&set.a, "select count(*) from main.log") != 0);
    try set.expect();
    try membership.expectHealthy(&set.a);
}

/// Beside another query, the fence stays, and that query goes on.
fn besideQuery() !void {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try leaveFence(&set);
    var query = try set.a.sqlite_db.prepare("select v from main.t union all select v from vector_store.t");
    defer query.deinit();
    try testing.expect(try query.step() == .row);
    _ = number(&set.a, "select put()") catch 0;
    _ = number(&set.a, "select put()") catch 0;
    try testing.expect(try query.step() == .row);
    try testing.expectEqual(1, query.columnInt64(0));
    try testing.expect(try query.step() == .done);
    try query.reset();
    _ = number(&set.a, "select put()") catch 0;
    _ = try number(&set.a, "select put()");
    try set.expect();
}

/// Beside an open blob handle, too.
fn besideBlob() !void {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try leaveFence(&set);
    {
        var blob: sqlite.Blob = try .open(&set.a.sqlite_db, "main", "b", "x", 1);
        defer blob.deinit();
        _ = number(&set.a, "select put()") catch 0;
        try testing.expect(set.a.cwal_conn.?.isBroken());
        const before = set.a.cwal_conn.?.stats.fence_recoveries;
        _ = number(&set.a, "select put()") catch 0;
        try testing.expectEqual(before, set.a.cwal_conn.?.stats.fence_recoveries);
        var bytes: [9]u8 = undefined;
        try blob.read(&bytes, 0);
    }
    _ = try number(&set.a, "select put()");
    try set.expect();
}

const Held = struct {
    var other: ?*Database = null;
    var slowest: u64 = 0;
    var tries: u64 = 0;
    var failed: ?anyerror = null;

    /// While one handle recovers the fence and has the reservations, the
    /// other one queries.
    fn hook(name: []const u8) void {
        const db = other orelse return;
        if (!std.mem.eql(u8, name, "fence-reserved")) return;
        other = null;
        const before = db.cwal_conn.?.stats.fence_recoveries;
        for (0..6) |_| {
            const start = cwal.monotonicNs();
            _ = number(db, "select v from main.t") catch |err| {
                failed = err;
            };
            slowest = @max(slowest, cwal.monotonicNs() - start);
        }
        tries = db.cwal_conn.?.stats.fence_recoveries - before;
    }
};

/// A query waits for nothing that recovering a fence needs, and does not try
/// again and again.
fn besideRecovery() !void {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try leaveFence(&set);
    // The query that finds the dead commit fences it.
    _ = number(&set.a, "select put()") catch 0;
    try testing.expect(set.a.cwal_conn.?.isBroken());
    set.a.cwal_conn.?.idle_tried = .{};
    Held.other = &set.a;
    Held.slowest = 0;
    Held.tries = 0;
    Held.failed = null;
    cwal.test_delay.point_hook = Held.hook;
    defer cwal.test_delay.point_hook = null;
    try set.write(&set.b);
    if (Held.failed) |err| return err;
    try testing.expect(Held.other == null);
    try testing.expectEqual(1, Held.tries);
    try testing.expect(Held.slowest < 500 * std.time.ns_per_ms);
    try set.expect();
}

test "#906: a function that a query calls can write after a commit has died" {
    if (!cwal_set.available) return error.SkipZigTest;
    try functionWrites();
}

test "#906: the fence stays beside another open query" {
    if (!cwal_set.available) return error.SkipZigTest;
    try besideQuery();
    try besideBlob();
}

test "#906: a query waits for no lock to recover a fence, and tries once" {
    if (!cwal_set.available) return error.SkipZigTest;
    try besideRecovery();
}

// ---- #892

/// A commit fails at each of its writes and syncs, and its handle closes
/// without a rollback.
fn closes() !void {
    for ([_]bool{ false, true }) |beside| for ([_][]const u8{ "write-wal", "sync-wal" }) |tag| {
        var at: usize = 1;
        while (true) : (at += 1) {
            errdefer std.debug.print("^ another handle open {}, {s} {d}\n", .{ beside, tag, at });
            var set: Set = undefined;
            try set.init();
            var open_a = true;
            var open_b = true;
            defer {
                if (open_b) set.b.deinit();
                if (open_a) set.a.deinit();
                set.d.deinit();
            }
            if (!beside) {
                set.b.deinit();
                open_b = false;
            }
            try set.a.begin();
            try set.a.exec(both);
            arm(tag, at, false);
            const committed: anyerror!void = set.a.commit();
            const reached = cwal.fault.fail_seen >= at;
            disarm();
            set.a.deinit();
            open_a = false;
            if (committed) |_| set.right += 1 else |_| {}
            set.a = try membership.openWaiting(set.main);
            open_a = true;
            if (!open_b) {
                set.b = try membership.openWaiting(set.main);
                open_b = true;
            }
            try set.expect();
            try set.write(&set.a);
            try set.write(&set.b);
            try set.expect();
            try membership.expectHealthy(&set.a);
            if (!reached) break;
        }
    };
}

test "#892: a commit that failed is not there after a close without a rollback" {
    if (!cwal_set.available) return error.SkipZigTest;
    try closes();
}

test "#874, #906, #892: each rule is needed" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer cwal.fault.mutate = "";
    var missed: usize = 0;
    for ([_]struct { []const u8, *const fn () anyerror!void }{
        .{ "restart-unfinished", restarts },
        .{ "old-wal-outside", oldWalBesideDeath },
        .{ "query-fence-kept", functionWrites },
        .{ "query-fence-beside", besideBlob },
        .{ "query-fence-waits", besideRecovery },
        .{ "query-fence-again", besideRecovery },
        .{ "failed-commit-closed", closes },
    }) |one| {
        // It takes a lock that this handle's open query still holds shared.
        // SQLite built with its own checks ends the process for that.
        if (std.mem.eql(u8, one[0], "query-fence-beside") and sqlite.c.sqlite3_compileoption_used("DEBUG") != 0) continue;
        cwal.fault.mutate = one[0];
        if (one[1]()) |_| {
            missed += 1;
            std.debug.print("mutation {s} is not noticed\n", .{one[0]});
        } else |_| {}
    }
    try testing.expectEqual(0, missed);
}
