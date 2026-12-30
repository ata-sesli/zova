//! A bind whose last commit fails, or whose process dies, leaves a store that
//! main does not list (#911). The bind settles that commit before it returns,
//! and no handle writes into such a store: a commit that did would stop every
//! later open of the set. Built with CWAL's test hooks (build.zig:
//! test-cwal-membership).

const std = @import("std");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const low = @import("database_failed_read_tests.zig");
const test_child = @import("test_child.zig");
const sqlite = @import("sqlite.zig");
const Database = zova.Database;
const testing = std.testing;

const store_write = "create table if not exists vector_store.x(a); insert into vector_store.x values (7); ";
const both = "begin; " ++ store_write ++ "insert into main.t values (7); commit";

/// Main and a store, both closed and not bound. For a split, main holds the
/// vectors and `store` does not exist.
const Set = struct {
    d: membership.Dir,
    main: [:0]const u8,
    store: [:0]const u8,

    fn init(split: bool, replicated: bool) !Set {
        var d = membership.Dir.init();
        errdefer d.deinit();
        const main = try d.path("main.zova");
        const store = try d.path("store.zova");
        if (!split) try zova.createVectorStore(store);
        var db = try Database.create(main);
        defer db.deinit();
        try db.exec("create table t(x)");
        if (split) {
            try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
            try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
        }
        if (replicated) try db.enableReplication(.{});
        return .{ .d = d, .main = main, .store = store };
    }

    fn deinit(s: *Set) void {
        s.d.deinit();
    }
};

fn open(main: [:0]const u8) !Database {
    return Database.openWithOptions(main, .{ .busy_timeout_ms = 300 });
}

fn count(db: *Database, sql: [:0]const u8) !i64 {
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

/// Whether main lists a store. The first bind creates the list.
fn listsStore(db: *Database) !bool {
    if (try count(db, "select count(*) from main.sqlite_schema where name = '_zova_bound_stores'") == 0) return false;
    return try count(db, "select count(*) from main._zova_bound_stores") != 0;
}

/// Null if `sql` succeeded. A transaction it left open is rolled back.
fn failure(db: *Database, sql: [:0]const u8) ?anyerror {
    db.exec(sql) catch |err| {
        db.exec("rollback") catch {};
        return err;
    };
    return null;
}

/// The error for a write into a store that is attached and not bound. Must be
/// the one of `cwal_set.unfinished_bind_error`.
const not_bound: anyerror = error.BoundStoreNotFound;

fn bind(db: *Database, store: [:0]const u8, split: bool) !void {
    if (split) _ = try db.splitVectorStore(store) else try db.bindVectorStore(store);
}

const Who = enum {
    /// The handle whose bind failed writes into the store.
    same,
    /// Another one does, that has seen the bind.
    other,
    /// The first handle binds again.
    again,
};

const How = enum {
    /// The disk is full from the `at`th write on.
    full,
    /// Every operation fails from the `at`th on, those of a cleanup too.
    io,
    /// One allocation of the last commit fails.
    memory,
    /// The last commit is refused, as `Busy`.
    busy,
    /// The last commit is whole, and reported as failed.
    unreported,
    /// So is this one, and main cannot be read after it.
    unread,
};

const disk = "write-wal,write-db,sync-wal,sync-db,truncate,discard-truncate,discard-fsync,rollback-truncate,rollback-fsync,fence-truncate,fence-fsync";

const Run = struct { split: bool = false, replicated: bool = false, who: Who = .same, how: How, at: usize = 1 };

/// What the child reports before it dies.
const Report = extern struct {
    /// The bind reached the operation that was to fail.
    reached: bool = false,
    bound: bool = false,
    /// Commits that reported success, by what they wrote.
    main_rows: u8 = 0,
    store_rows: u8 = 0,
};

var hook_conn: *cwal.Conn = undefined;
var hook_run: Run = undefined;
var refusing: cwal.TrackingHooks = undefined;

fn refuseCommit(ctx: *anyopaque) c_int {
    const conn: *cwal.Conn = @ptrCast(@alignCast(ctx));
    conn.refused = .busy;
    return 1;
}
fn nothing(_: *anyopaque) void {}

fn onPoint(name: []const u8) void {
    if (std.mem.eql(u8, name, "bind-committing")) switch (hook_run.how) {
        .memory => low.failAt(.memory, hook_run.at),
        .busy => {
            refusing = .{ .ctx = hook_conn, .commit = refuseCommit, .rollback = nothing };
            hook_conn.tracking = &refusing;
        },
        else => {},
    };
    if (std.mem.eql(u8, name, "bind-commit-failed")) switch (hook_run.how) {
        .busy => hook_conn.tracking = null,
        .unread => {
            // Main is read again from its files.
            _ = sqlite.c.sqlite3_db_release_memory(hook_conn.db);
            cwal.fault.fail_seen = 0;
            cwal.fault.fail_sticky = true;
            cwal.fault.fail_tag = "read-db,read-wal";
        },
        else => {},
    };
}

fn failedBindChild(main: [:0]const u8, store: [:0]const u8, run: Run) !void {
    if (run.how == .memory) try low.install();
    var db = try open(main);
    var other = try open(main);
    const conn = db.cwal_conn.?;
    hook_conn = conn;
    hook_run = run;
    cwal.test_delay.point_hook = onPoint;
    cwal.fault.fail_seen = 0;
    cwal.fault.fail_at = run.at;
    cwal.fault.fail_sticky = run.how == .full or run.how == .io;
    cwal.fault.fail_full = run.how == .full;
    switch (run.how) {
        .full => cwal.fault.fail_tag = "write-wal,write-db",
        .io => cwal.fault.fail_tag = disk,
        .unreported, .unread => cwal.fault.fail_tag = "bind-commit-unreported",
        .memory, .busy => {},
    }
    const told: ?anyerror = if (bind(&db, store, run.split)) |_| null else |err| err;
    var report: Report = .{ .bound = told == null, .reached = switch (run.how) {
        .memory => low.ended(.memory),
        .full, .io => cwal.fault.fail_seen >= run.at,
        else => true,
    } };
    cwal.fault.fail_tag = null;
    cwal.fault.fail_sticky = false;
    cwal.test_delay.point_hook = null;
    errdefer std.debug.print("#911 the bind returned {?}\n", .{told});
    switch (run.how) {
        .busy => try testing.expectEqual(@as(?anyerror, error.Busy), told),
        .unreported => try testing.expectEqual(@as(?anyerror, null), told),
        .unread => try testing.expect(told != null),
        .full => if (told != null) try testing.expect(!conn.has(1)),
        else => {},
    }
    const writer = switch (run.who) {
        .same => &db,
        .other => blk: {
            try other.exec("insert into main.t values (8)");
            report.main_rows += 1;
            break :blk &other;
        },
        .again => blk: {
            if (told != null) bind(&db, store, run.split) catch |err| if (run.how != .unread or err != error.BoundStoreExists) return err;
            report.bound = true;
            break :blk &db;
        },
    };
    const wrote = failure(writer, both);
    if (wrote == null) {
        report.main_rows += 1;
        report.store_rows += 1;
    }
    // Main's list decides, also after an error of the bind.
    const listed = try listsStore(writer);
    try testing.expectEqual(listed, wrote == null);
    if (report.bound) try testing.expect(listed);
    report.bound = listed;
    try test_child.parent.send(std.mem.asBytes(&report));
    cwal.fault.crash();
}

/// Another process commits to main, and dies with the set open.
fn mainAndDie(main: [:0]const u8) !void {
    var db = try open(main);
    try db.exec("insert into main.t values (9)");
    try test_child.parent.send("m");
    cwal.fault.crash();
}

/// Everything that reported success is there, now and after another death.
fn expectRows(s: *const Set, report: Report) !void {
    var c = try test_child.spawn(mainAndDie, .{s.main}, .{});
    var byte: [1]u8 = undefined;
    try c.receive(&byte);
    try testing.expectEqual(test_child.Result.killed, try c.wait());
    var db = try open(s.main);
    defer db.deinit();
    try testing.expectEqual(@as(i64, report.main_rows) + 1, try count(&db, "select count(*) from main.t"));
    try testing.expectEqual(report.bound, try listsStore(&db));
    if (report.store_rows > 0) try testing.expectEqual(@as(i64, report.store_rows), try count(&db, "select count(*) from vector_store.x"));
    try membership.expectHealthy(&db);
    if (!report.bound) try db.bindVectorStore(s.store);
}

fn failedBind(run: Run) !Report {
    errdefer std.debug.print("#911 {any}\n", .{run});
    var s = try Set.init(run.split, run.replicated);
    defer s.deinit();
    var c = try test_child.spawn(failedBindChild, .{ s.main, s.store, run }, .{ .env = &.{.{ "CWAL_MUTATE", cwal.fault.mutate }} });
    var report: Report = undefined;
    try c.receive(std.mem.asBytes(&report));
    try testing.expectEqual(test_child.Result.killed, try c.wait());
    if (run.split and !report.bound) {
        // The new store has nothing in it: main still has the vectors.
        var db = try open(s.main);
        defer db.deinit();
        try testing.expect(try db.hasVector("v", "a"));
        return report;
    }
    try expectRows(&s, report);
    return report;
}

fn sweep(run: Run) !void {
    if (!cwal_set.available) return error.SkipZigTest;
    for (1..400) |at| {
        var r = run;
        r.at = at;
        if (!(try failedBind(r)).reached) return testing.expect(at > 5);
    }
    return error.SweepTooLong;
}

test "#911 full disk at every write of a bind: the same handle writes into the store" {
    try sweep(.{ .how = .full });
}
test "#911 full disk at every write of a bind: another handle writes into the store" {
    try sweep(.{ .how = .full, .who = .other });
}
test "#911 full disk at every write of a bind: the same handle binds again" {
    try sweep(.{ .how = .full, .who = .again });
}
test "#911 disk error at every step of a bind and its cleanup: the same handle" {
    try sweep(.{ .how = .io });
}
test "#911 disk error at every step of a bind and its cleanup: another handle" {
    try sweep(.{ .how = .io, .who = .other });
}
test "#911 disk error at every step of a bind and its cleanup: the same handle binds again" {
    try sweep(.{ .how = .io, .who = .again });
}
test "#911 full disk at every write of a split" {
    try sweep(.{ .how = .full, .split = true });
}
test "#911 full disk at every write of a bind into a replicated set" {
    try sweep(.{ .how = .full, .replicated = true });
}
test "#911 no memory at every allocation of a bind's last commit" {
    try sweep(.{ .how = .memory });
}

test "#911 one-off a bind whose last commit is refused, is whole, or cannot be read" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]How{ .busy, .unreported, .unread }) |how| for ([_]Who{ .same, .other, .again }) |who| {
        const report = try failedBind(.{ .how = how, .who = who });
        try testing.expectEqual(how != .busy or who == .again, report.bound);
    };
}

// ---- the binder dies

fn killedBinder(main: [:0]const u8, store: [:0]const u8) !void {
    var db = try open(main);
    try db.bindVectorStore(store);
}

/// A process that had the set open before the bind.
fn survivor(main: [:0]const u8) !void {
    var db = try open(main);
    try test_child.parent.send("o");
    var byte: [1]u8 = undefined;
    try test_child.parent.receive(&byte);
    var report: Report = .{};
    try db.exec("insert into main.t values (8)");
    report.main_rows = 1;
    if (failure(&db, both) == null) {
        report.main_rows += 1;
        report.store_rows = 1;
    }
    report.bound = try listsStore(&db);
    try testing.expectEqual(report.bound, report.store_rows == 1);
    try test_child.parent.send(std.mem.asBytes(&report));
    cwal.fault.crash();
}

fn killBinder(s: *const Set, point: []const u8) !void {
    var c = try test_child.spawn(killedBinder, .{ s.main, s.store }, .{ .env = &.{.{ "CWAL_KILL", point }} });
    try testing.expectEqual(test_child.Result.killed, try c.wait());
}

const bind_points = [_][]const u8{ "bind-gate", "bind-prepared", "bind-pending", "bind-attached", "bind-window", "bind-committed", "bind-checkpointed" };

test "#911 the binding process dies and another process writes into the store" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| for (bind_points ++ .{"bind-protected"}) |point| {
        if (!replicated and std.mem.eql(u8, point, "bind-protected")) continue;
        errdefer std.debug.print("#911 the binder dies at {s}, replicated={}\n", .{ point, replicated });
        var s = try Set.init(false, replicated);
        defer s.deinit();
        var c = try test_child.spawn(survivor, .{s.main}, .{});
        errdefer c.kill();
        var byte: [1]u8 = undefined;
        try c.receive(&byte);
        try killBinder(&s, point);
        try c.send("g");
        var report: Report = undefined;
        try c.receive(std.mem.asBytes(&report));
        try testing.expectEqual(test_child.Result.killed, try c.wait());
        try expectRows(&s, report);
    };
}

// ---- what a refused write leaves

/// A handle that has the store of a dead bind attached.
fn beside(s: *const Set) !Database {
    var db = try open(s.main);
    errdefer db.deinit();
    try killBinder(s, "bind-attached");
    try db.exec("insert into main.t values (0)");
    try testing.expect(db.cwal_conn.?.has(1));
    return db;
}

fn expectRefused(db: *Database, sql: [:0]const u8) !void {
    try testing.expectError(not_bound, db.exec(sql));
    const text = zova.takeErrorDetail(not_bound) orelse return error.NoDetail;
    errdefer std.debug.print("message: {s}\n", .{text});
    for ([_][]const u8{ "vector_store", "store.zova", "not bound", "this statement changed nothing", "changed before stays" }) |part|
        try testing.expect(std.mem.indexOf(u8, text, part) != null);
}

test "#911 refused write: its transaction goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    var s = try Set.init(false, false);
    defer s.deinit();
    var db = try beside(&s);
    defer db.deinit();
    const rows = "select count(*) from main.t";
    const write = "create table vector_store.x(a)";

    // Outside a transaction.
    try expectRefused(&db, write);
    try testing.expectEqual(@as(i64, 1), try count(&db, rows));
    // Inside one, begun in each way: main's rows from before and after it.
    for (0..2) |i| {
        if (i == 0) try db.begin() else try db.beginImmediate();
        try db.exec("insert into main.t values (1)");
        try expectRefused(&db, write);
        try testing.expect(sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) == 0);
        try db.exec("insert into main.t values (2)");
        try db.commit();
    }
    try testing.expectEqual(@as(i64, 5), try count(&db, rows));
    // Inside a savepoint of one: only the savepoint is rolled back.
    try db.exec("begin; insert into main.t values (3); savepoint a; insert into main.t values (4)");
    try expectRefused(&db, write);
    try db.exec("rollback to a; release a; commit");
    try testing.expectEqual(@as(i64, 6), try count(&db, rows));
    // Inside a savepoint that is the transaction.
    try db.exec("savepoint a; insert into main.t values (5)");
    try expectRefused(&db, write);
    try db.exec("release a");
    try testing.expectEqual(@as(i64, 7), try count(&db, rows));
    // The store can be read, and a bind works.
    try testing.expect(try count(&db, "select count(*) from vector_store._zova_meta") > 0);
    try db.bindVectorStore(s.store);
    try db.exec(both);
    try testing.expectEqual(@as(i64, 8), try count(&db, rows));
}

test "#911 refused write: a trigger writes into the store" {
    if (!cwal_set.available) return error.SkipZigTest;
    var s = try Set.init(false, false);
    defer s.deinit();
    {
        // The store has a table of the application's.
        var db = try open(s.main);
        defer db.deinit();
        try db.bindVectorStore(s.store);
        try db.exec("create table vector_store.x(a)");
        try db.unbindVectorStore();
    }
    var db = try beside(&s);
    defer db.deinit();
    const rows = "select count(*) from main.t";
    // The trigger's own table belongs to main: the statement writes main, and
    // the trigger the store.
    try db.exec("create temp trigger tr after insert on main.t begin insert into x values (new.x); end");
    try expectRefused(&db, "insert into main.t values (1)");
    try testing.expectEqual(@as(i64, 1), try count(&db, rows));
    try db.begin();
    try db.exec("delete from main.t");
    try expectRefused(&db, "insert into main.t values (1), (2)");
    try db.commit();
    try testing.expectEqual(@as(i64, 0), try count(&db, rows));
    try testing.expectEqual(@as(i64, 0), try count(&db, "select count(*) from vector_store.x"));
    try db.exec("drop trigger temp.tr");
    // A trigger in main sees no table of the store.
    try db.exec("create trigger main.tr after insert on t begin insert into x values (new.x); end");
    try testing.expectError(error.SqliteError, db.exec("insert into main.t values (1)"));
    try testing.expectEqual(@as(i64, 0), try count(&db, "select count(*) from vector_store.x"));
    try db.exec("drop trigger main.tr");
}

test "#911 a store unbound since the transaction began is not written" {
    if (!cwal_set.available) return error.SkipZigTest;
    var s = try Set.init(false, false);
    defer s.deinit();
    var db = try open(s.main);
    defer db.deinit();
    try db.bindVectorStore(s.store);
    try db.exec("create table vector_store.x(a)");
    var other = try open(s.main);
    defer other.deinit();
    try other.begin();
    _ = try count(&other, "select count(*) from main.t");
    try db.unbindVectorStore();
    try testing.expect(failure(&other, "insert into vector_store.x values (1); insert into main.t values (1); commit") != null);
    try testing.expectEqual(@as(i64, 0), try count(&other, "select count(*) from main.t"));
    try testing.expectError(error.SqliteError, other.exec("insert into vector_store.x values (1)"));
}

// ---- Zova's own calls while the key of a dead bind is there

const Own = enum { enable, remint, bind_again, prepare, checkpoint, vacuum, disable };

/// What `call` returns on a handle that has the dead bind's store attached.
fn ownCall(call: Own, mutation: []const u8) !?anyerror {
    var s = try Set.init(false, call == .remint or call == .disable);
    defer s.deinit();
    var db = try beside(&s);
    defer db.deinit();
    const xid: zova.PreparedXid = @splat(7);
    const was = cwal.fault.mutate;
    cwal.fault.mutate = mutation;
    defer cwal.fault.mutate = was;
    const result: anyerror!void = switch (call) {
        .enable => db.enableReplication(.{}),
        .remint => db.remintHistory(),
        .disable => db.disableReplication(),
        .bind_again => db.bindVectorStore(s.store),
        .checkpoint => if (db.checkpoint(.truncate)) |_| {} else |err| err,
        .vacuum => db.vacuum(),
        .prepare => blk: {
            try db.beginPreparable(.{ .writes = &.{.main} });
            try db.exec("insert into main.t values (1)");
            _ = try db.prepareTransaction(xid);
            // The hold keeps the bind from being undone.
            try testing.expect(db.cwal_conn.?.has(1));
            break :blk if (db.resolvePrepared(xid, .commit)) |_| {} else |err| err;
        },
    };
    const told: ?anyerror = if (result) |_| null else |err| err;
    try db.exec("insert into main.t values (2)");
    return told;
}

test "#911 Zova's own calls work beside the key of a dead bind" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Own)) |call| {
        errdefer std.debug.print("#911 own call {t}\n", .{call});
        const told = try ownCall(call, "");
        const without = try ownCall(call, "pending-store-written");
        errdefer std.debug.print("{?}, without the rule {?}\n", .{ told, without });
        try testing.expect(told == null);
    }
}

// ---- mutations

fn caught(result: anyerror!void) !void {
    if (result) |_| return error.MutationNotCaught else |_| {}
}

fn mutant(comptime name: []const u8, run: Run) !void {
    if (!cwal_set.available) return error.SkipZigTest;
    const was = cwal.fault.mutate;
    cwal.fault.mutate = name;
    defer cwal.fault.mutate = was;
    try caught(if (run.how == .full or run.how == .io) sweep(run) else if (failedBind(run)) |_| {} else |err| err);
}

test "#911 mutation: a failed bind that leaves the store attached is caught" {
    try mutant("failed-bind-unsettled", .{ .how = .full });
}
test "#911 mutation: a failed bind that detaches a store main lists is caught" {
    try mutant("failed-bind-detaches", .{ .how = .unread, .who = .other });
}
test "#911 mutation: a write into a store of an unfinished bind is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    var s = try Set.init(false, false);
    defer s.deinit();
    var c = try test_child.spawn(survivor, .{s.main}, .{ .env = &.{.{ "CWAL_MUTATE", "pending-store-written" }}, .stderr = .ignore });
    errdefer c.kill();
    var byte: [1]u8 = undefined;
    try c.receive(&byte);
    try killBinder(&s, "bind-attached");
    try c.send("g");
    try testing.expectEqual(test_child.Result{ .exited = 1 }, try c.wait());
}

// ---- the binder dies, and another file replaces the store (#934)

/// What the process that had the set open does after the bind died.
const After = enum {
    closes,
    /// It dies after a checkpoint of everything.
    dies,
    /// It closes with a transaction prepared on main, which keeps an open from
    /// undoing the bind.
    prepares,
    /// There was none.
    absent,
};
const prepared_xid: zova.PreparedXid = @splat(0x34);

fn besideDeadBind(main: [:0]const u8, after: After) !void {
    var db = try open(main);
    try test_child.parent.send("o");
    var byte: [1]u8 = undefined;
    try test_child.parent.receive(&byte);
    switch (after) {
        .prepares => {
            try db.beginPreparable(.{ .writes = &.{.main} });
            try db.exec("insert into main.t values (8)");
            _ = try db.prepareTransaction(prepared_xid);
        },
        else => try db.exec("insert into main.t values (8)"),
    }
    for (0..cwal.max_members) |i| if (db.cwal_conn.?.has(i)) {
        _ = db.cwal_conn.?.checkpointMember(i) catch {};
    };
    if (after == .dies) cwal.fault.crash();
    db.deinit();
}

/// Whether main opens with its row once a new file replaced the store of a
/// dead bind. `between`: an open comes before that.
fn opensAfterReplaced(point: []const u8, after: After, between: bool, replicated: bool) !bool {
    errdefer std.debug.print("^ {s}, {t}, an open in between {}, replicated {}\n", .{ point, after, between, replicated });
    var s = try Set.init(false, replicated);
    defer s.deinit();
    if (after == .absent) try killBinder(&s, point) else {
        var c = try test_child.spawn(besideDeadBind, .{ s.main, after }, .{ .env = &.{.{ "CWAL_MUTATE", cwal.fault.mutate }} });
        errdefer c.kill();
        var byte: [1]u8 = undefined;
        try c.receive(&byte);
        try killBinder(&s, point);
        try c.send("g");
        const result = try c.wait();
        if (after == .dies) try testing.expectEqual(test_child.Result.killed, result) else try testing.expectEqual(test_child.Result{ .exited = 0 }, result);
    }
    if (between) {
        var db = try open(s.main);
        db.deinit();
    }
    for ([_][]const u8{ "store.zova", "store.zova-wal", "store.zova-shm" }) |name| s.d.tmp.dir.deleteFile(testing.io, name) catch |err| if (err != error.FileNotFound) return err;
    try zova.createVectorStore(s.store);
    for (0..2) |_| {
        var db = open(s.main) catch |err| {
            try testing.expectEqual(error.CommitSetNeedsRepair, err);
            return false;
        };
        defer db.deinit();
        try testing.expect(!try listsStore(&db));
        if (after == .prepares) try testing.expectEqual(.committed, (try db.resolvePrepared(prepared_xid, .commit)).outcome);
        try testing.expectEqual(@intFromBool(after != .absent), try count(&db, "select count(*) from main.t"));
        try membership.expectHealthy(&db);
    }
    // The new file is a store like any other.
    var db = try open(s.main);
    defer db.deinit();
    try db.bindVectorStore(s.store);
    try db.exec(both);
    return true;
}

test "#934 the store of a dead bind is replaced: the database opens" {
    if (!cwal_set.available) return error.SkipZigTest;
    var refused: usize = 0;
    for ([_]bool{ false, true }) |replicated| for (std.enums.values(After)) |after| for ([_]bool{ false, true }) |between| {
        for ([_][]const u8{ "bind-pending", "bind-attached", "bind-committing" }) |point| if (!(opensAfterReplaced(point, after, between, replicated) catch |err| {
            if (@errorReturnTrace()) |t| std.debug.dumpErrorReturnTrace(t);
            return err;
        })) {
            refused += 1;
            std.debug.print("#934 {s}, {t}, an open in between {}, replicated {}: refused: {s}\n", .{ point, after, between, replicated, zova.takeErrorDetail(error.CommitSetNeedsRepair) orelse "" });
        };
    };
    try testing.expectEqual(@as(usize, 0), refused);
}

test "#934 mutation live-pending-stamped: it does not" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    membership.setMutation("live-pending-stamped");
    defer membership.setMutation("");
    // A process that dies leaves no note: only one that closes does.
    for ([_]After{ .closes, .prepares }) |after| try testing.expect(!try opensAfterReplaced("bind-attached", after, false, false));
}

test "#934 mutation pending-needs-marker: it does not" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    membership.setMutation("pending-needs-marker");
    defer membership.setMutation("");
    for (std.enums.values(After)) |after| try testing.expect(!try opensAfterReplaced("bind-attached", after, false, false));
}

test "#934 mutation pending-marker-read: the set's state cannot be read" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    membership.setMutation("pending-marker-read");
    defer membership.setMutation("");
    try testing.expectError(error.SqliteError, opensAfterReplaced("bind-attached", .prepares, false, false));
}

var first: Database = undefined;

fn checkpointThenDie(name: []const u8) void {
    if (std.mem.eql(u8, name, "bind-attached")) _ = first.cwal_conn.?.checkpointMember(0) catch {};
    if (std.mem.eql(u8, name, "bind-committed")) test_child.exit(7);
}

/// A bind that main's file has unfinished, and main's WAL whole.
fn bindInWal(main: [:0]const u8, store: [:0]const u8) !void {
    first = try open(main);
    var db = try open(main);
    cwal.test_delay.point_hook = checkpointThenDie;
    try db.bindVectorStore(store);
}

/// A handle that opens the set and dies after a commit in both files.
fn commitThenDie(main: [:0]const u8) !void {
    var db = try open(main);
    try db.exec(both);
    test_child.exit(7);
}

/// Whether a file that replaces the store is refused as one, after a bind whose
/// last commit was in the WALs only.
fn wholeBindChecked() !bool {
    var s = try Set.init(false, false);
    defer s.deinit();
    const env = [_][2][]const u8{.{ "CWAL_MUTATE", cwal.fault.mutate }};
    var c = try test_child.spawn(bindInWal, .{ s.main, s.store }, .{ .env = &env });
    try testing.expectEqual(test_child.Result{ .exited = 7 }, try c.wait());
    c = try test_child.spawn(commitThenDie, .{s.main}, .{ .env = &env });
    try testing.expectEqual(test_child.Result{ .exited = 7 }, try c.wait());
    for ([_][]const u8{ "store.zova", "store.zova-wal", "store.zova-shm" }) |name| s.d.tmp.dir.deleteFile(testing.io, name) catch |err| if (err != error.FileNotFound) return err;
    try zova.createVectorStore(s.store);
    var db = open(s.main) catch |err| {
        const detail = zova.takeErrorDetail(err) orelse return false;
        return std.mem.indexOf(u8, detail, "was changed or replaced outside Zova") != null;
    };
    db.deinit();
    return false;
}

test "#934 a bind whose last commit is whole: a file that replaces the store is refused" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    try testing.expect(try wholeBindChecked());
}

test "#934 mutation wal-bind-unfinished: nothing shows that the file was replaced" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    membership.setMutation("wal-bind-unfinished");
    defer membership.setMutation("");
    try testing.expect(!try wholeBindChecked());
}
