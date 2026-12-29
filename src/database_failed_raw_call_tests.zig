//! A prepare that fails releases its files before it returns, wherever it
//! fails, so another handle can write at once (#849). So do the other calls
//! that read or write through SQLite inside a caller's transaction and make
//! SQLite end it. Built with CWAL's test hooks (build.zig:
//! test-cwal-membership-2).

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");

const c_api = @import("c_api_internal.zig");
const c_database = @import("c_api/database.zig");

const testing = std.testing;
const gpa = testing.allocator;
const c = sqlite.c;
const Database = zova.Database;
const xid: zova.PreparedXid = @splat(0x49);

/// What fails: one operation, each from it on, a full disk, or an interrupt.
const Kind = enum { once, sticky, full, interrupt };

const Fault = struct {
    var steps: usize = 0;
    var at_step: usize = 0;

    fn onProgress(handle: ?*anyopaque) callconv(.c) c_int {
        steps += 1;
        if (steps == at_step) c.sqlite3_interrupt(@ptrCast(handle));
        return 0;
    }

    fn arm(db: *Database, kind: Kind, tag: []const u8, at: usize) void {
        if (kind == .interrupt) {
            steps = 0;
            at_step = at;
            return c.sqlite3_progress_handler(db.sqlite_db.handle, 1, onProgress, db.sqlite_db.handle);
        }
        cwal.fault.fail_seen = 0;
        cwal.fault.fail_at = at;
        cwal.fault.fail_sticky = kind == .sticky;
        cwal.fault.fail_full = kind == .full;
        cwal.fault.fail_tag = tag;
    }

    /// How many points there were.
    fn disarm(db: *Database, kind: Kind) usize {
        if (kind == .interrupt) {
            c.sqlite3_progress_handler(db.sqlite_db.handle, 0, null, null);
            return steps;
        }
        cwal.fault.fail_tag = null;
        cwal.fault.fail_at = 0;
        cwal.fault.fail_sticky = false;
        cwal.fault.fail_full = false;
        return cwal.fault.fail_seen;
    }
};

const vectors: zova.PreparedMember = .{ .store = .{ .kind = .vector, .name = zova.default_store_name } };
const Members = enum { main, store, both, reads_store };

fn scopeOf(members: Members) zova.PreparableScope {
    return switch (members) {
        .main => .{ .writes = &.{.main} },
        .store => .{ .writes = &.{vectors} },
        .both => .{ .writes = &.{ .main, vectors } },
        .reads_store => .{ .writes = &.{.main}, .reads = &.{vectors} },
    };
}

const Pair = struct {
    d: membership.Dir,
    a: Database,
    b: Database,

    fn init(p: *Pair) !void {
        p.d = membership.Dir.init();
        errdefer p.d.deinit();
        const main = try p.d.path("main.zova");
        try membership.createSet(main, try p.d.path("store.zova"));
        p.a = try Database.open(main);
        errdefer p.a.deinit();
        try p.a.exec("create table t(x, y); create table vector_store.t2(x, y); pragma main.cache_size = 5; pragma vector_store.cache_size = 5");
        p.b = try Database.open(main);
    }

    fn deinit(p: *Pair) void {
        p.a.deinit();
        p.b.deinit();
        p.d.deinit();
    }

    fn write(p: *Pair, members: Members, rows: usize) !void {
        var buf: [300]u8 = undefined;
        const sql = "with recursive n(i) as (values(1) union all select i + 1 from n where i < {d}) insert into {s} select i, zeroblob(900) from n";
        if (members != .store) try p.a.exec(try std.fmt.bufPrintSentinel(&buf, sql, .{ rows, "t" }, 0));
        if (members == .store or members == .both) try p.a.exec(try std.fmt.bufPrintSentinel(&buf, sql, .{ rows, "vector_store.t2" }, 0));
        if (members == .reads_store) try testing.expect(try count(&p.a, "vector_store.t2") >= 0);
    }
};

fn count(db: *Database, comptime from: []const u8) !i64 {
    var stmt = try db.sqlite_db.prepare("select count(*) from " ++ from);
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

/// Fail `kind` at each point of a prepare. Whether handle `b` could write
/// every file at once after each failure; `points` counts the failures.
fn prepareReleases(kind: Kind, tag: []const u8, members: Members, rows: usize, points: *usize) !bool {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();
    var at: usize = 1;
    while (true) : (at += 1) {
        errdefer std.debug.print("^ {t} {s} {t} rows {d} point {d}\n", .{ kind, tag, members, rows, at });
        const before = .{ try count(&pair.b, "t"), try count(&pair.b, "vector_store.t2") };
        try pair.a.beginPreparable(scopeOf(members));
        try pair.write(members, rows);
        Fault.arm(&pair.a, kind, tag, at);
        const result: anyerror!void = if (pair.a.prepareTransaction(xid)) |_| {} else |err| err;
        const seen = Fault.disarm(&pair.a, kind);
        const conn = pair.a.cwal_conn.?;
        try testing.expect(c.sqlite3_get_autocommit(pair.a.sqlite_db.handle) != 0);
        if (conn.r_ex | conn.r_sh != 0) return false;
        // One that failed can be prepared all the same (`prepareTransaction`).
        const listed = try pair.b.preparedTransactions(gpa);
        defer gpa.free(listed);
        if (result) |_| try testing.expectEqual(1, listed.len) else |_| {}
        if (listed.len != 0) _ = try pair.b.resolvePrepared(xid, .abort);
        try pair.b.exec("insert into t values (0, 0)");
        try pair.b.exec("insert into vector_store.t2 values (0, 0)");
        try testing.expectEqual(before[0] + 1, try count(&pair.a, "t"));
        try testing.expectEqual(before[1] + 1, try count(&pair.a, "vector_store.t2"));
        _ = try pair.b.forgetPrepared(xid);
        if (at > seen) return true;
        points.* += 1;
    }
}

/// Operations that can fail in a prepare: the WAL, the database files, the
/// prepare file and what undoes them.
const tags = [_][]const u8{
    "write-wal",          "read-wal",     "read-db",     "sync-wal",      "write-marker",      "write-other",    "sync-other",
    "prep-sidecar-fsync", "raw-dir-sync", "prep-dir-op", "prep-rollback", "rollback-truncate", "rollback-fsync", "sync-snap",
};

test "#849: a prepare that fails at any point releases its files before it returns" {
    if (!cwal_set.available) return error.SkipZigTest;
    var points: usize = 0;
    for ([_]Members{ .main, .store, .both, .reads_store }) |members| for ([_]usize{ 1, 60 }) |rows| {
        for (tags) |tag| for ([_]Kind{ .once, .sticky }) |kind| {
            try testing.expect(try prepareReleases(kind, tag, members, rows, &points));
        };
        try testing.expect(try prepareReleases(.full, "write-wal", members, rows, &points));
        try testing.expect(try prepareReleases(.interrupt, "", members, rows, &points));
    };
    try testing.expect(points > 1000);
}

test "#849: mutation prepare-keeps-reservation" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal.fault.mutate = "prepare-keeps-reservation";
    defer cwal.fault.mutate = "";
    var points: usize = 0;
    for ([_]Members{ .main, .store, .both, .reads_store }) |members| {
        try testing.expect(!try prepareReleases(.once, "read-db", members, 1, &points));
        // The rows do not fit the page cache.
        try testing.expect(!try prepareReleases(.once, "write-wal", members, 60, &points));
        try testing.expect(!try prepareReleases(.full, "write-wal", members, 60, &points));
    }
}

/// The calls that read or write through SQLite itself inside the caller's
/// transaction, without a `Statement`; and a write that makes the change
/// tracker do so.
const Call = enum {
    page,
    outcome,
    write,

    fn run(call: Call, db: *Database) !void {
        switch (call) {
            .page => {
                var page = try db.readTrackingPage(gpa, "t", "c", null, .{ .limit = 5 });
                page.deinit();
            },
            .outcome => _ = try db.recordedPreparedOutcome(xid),
            .write => {
                const tracker = db.tracker.?.acc;
                const bytes = tracker.flush_bytes;
                defer tracker.flush_bytes = bytes;
                tracker.flush_bytes = 64;
                try db.exec("with recursive n(i) as (values(500) union all select i + 1 from n where i < 540) insert into t select i, zeroblob(900) from n");
            },
        }
    }
};

const Files = enum { one, set };

/// One set or file with a tracked table `t` and an untracked `p`.
const Tracked = struct {
    d: membership.Dir,
    a: Database,
    b: Database,

    fn init(s: *Tracked, files: Files) !void {
        s.d = membership.Dir.init();
        errdefer s.d.deinit();
        const main = try s.d.path("main.zova");
        switch (files) {
            .one => {
                var db = try Database.create(main);
                db.deinit();
            },
            .set => try membership.createSet(main, try s.d.path("store.zova")),
        }
        s.a = try Database.open(main);
        errdefer s.a.deinit();
        try s.a.exec("create table t(id integer primary key, x); create table p(id integer primary key, x)");
        if (files == .set) try s.a.exec("create table vector_store.s(id integer primary key, x)");
        try s.a.trackTable("t", .{ .keys = 1_000_000, .bytes = 1_000_000_000 });
        _ = try s.a.registerTrackingConsumer("t", "c", .{});
        try s.a.exec("pragma main.cache_size = 5");
        s.b = try Database.open(main);
    }

    fn deinit(s: *Tracked) void {
        s.b.deinit();
        s.a.deinit();
        s.d.deinit();
    }

    /// Rows of the caller's transaction that another handle sees.
    fn saved(s: *Tracked) !i64 {
        return try count(&s.b, "t where id < 1000") + try count(&s.b, "p where id < 1000");
    }
};

var tracker_mutation: @import("change_tracking_acc.zig").Mutation = .none;

const Seen = struct {
    /// Failures after which SQLite had ended the transaction.
    dropped: usize = 0,
    /// Failures that left it open.
    open: usize = 0,
};

/// Fail `kind` at each point of `call` inside a transaction that wrote
/// `rows` rows, and go on as a caller does who missed the error: with a
/// write to `next`, then the commit.
fn callFails(call: Call, files: Files, kind: Kind, tag: []const u8, rows: usize, next: []const u8, seen: *Seen) !void {
    var set: Tracked = undefined;
    try set.init(files);
    defer set.deinit();
    const a = &set.a;
    if (tracker_mutation != .none) a.tracker.?.acc.mutation = tracker_mutation;
    var buf: [300]u8 = undefined;
    var at: usize = 1;
    while (true) : (at += 1) {
        errdefer std.debug.print("^ {t} {t} {t} {s} rows {d} then {s}, point {d}\n", .{ call, files, kind, tag, rows, next, at });
        try a.begin();
        try a.exec(try std.fmt.bufPrintSentinel(&buf, "with recursive n(i) as (values(1) union all select i + 1 from n where i < {d}) insert into t select i, zeroblob(900) from n", .{rows}, 0));
        if (files == .set) try a.exec("insert into vector_store.s values (1, 1)");
        Fault.arm(a, kind, tag, at);
        const result: anyerror!void = call.run(a);
        const points = Fault.disarm(a, kind);
        const dropped = c.sqlite3_get_autocommit(a.sqlite_db.handle) != 0;
        const write = try std.fmt.bufPrintSentinel(&buf, "insert into {s} values (999, 1)", .{next}, 0);
        if (dropped) {
            try testing.expect(std.meta.isError(result));
            seen.dropped += 1;
            // Another handle writes every file at once.
            const conn = a.cwal_conn.?;
            try testing.expectEqual(0, conn.r_ex | conn.r_sh);
            try set.b.exec("insert or replace into p values (5000, 1)");
            if (files == .set) try set.b.exec("insert or replace into vector_store.s values (5000, 1)");
            try testing.expectError(error.Conflict, a.exec(write));
            try testing.expectError(error.Conflict, call.run(a));
            try testing.expectError(error.Conflict, a.commit());
            try testing.expectEqual(0, try set.saved());
            try a.rollback();
        } else {
            if (std.meta.isError(result)) seen.open += 1;
            // The transaction goes on whole, or ends whole.
            const ended: anyerror!void = if (a.exec(write)) |_| a.commit() else |err| err;
            const whole = !std.meta.isError(ended);
            if (!std.meta.isError(result)) try ended;
            const more: usize = if (call == .write and !std.meta.isError(result)) 41 else 0;
            try testing.expectEqual(if (whole) @as(i64, @intCast(rows + more)) + 1 else 0, try set.saved());
            // A commit that failed may have ended it already.
            if (c.sqlite3_get_autocommit(a.sqlite_db.handle) == 0 or a.sqlite_db.conflicted()) try a.rollback();
        }
        // Nothing of the failure is left in the next transaction.
        errdefer std.debug.print("^ in the next transaction, dropped {}\n", .{dropped});
        try a.begin();
        try a.exec("delete from t; delete from p where id < 1000; insert into t values (2000, 1)");
        try call.run(a);
        try a.exec("delete from t");
        if (files == .set) try a.exec("delete from vector_store.s");
        try a.commit();
        if (at > points) return;
    }
}

fn everywhere(call: Call, files: Files) !void {
    if (!cwal_set.available) return error.SkipZigTest;
    var seen: Seen = .{};
    for ([_][]const u8{ "t", "p" }) |next| {
        for ([_][]const u8{ "write-wal", "read-wal", "read-db" }) |tag| for ([_]Kind{ .once, .sticky }) |kind| {
            try callFails(call, files, kind, tag, 60, next, &seen);
        };
        try callFails(call, files, .full, "write-wal", 60, next, &seen);
        try callFails(call, files, .interrupt, "", 3, next, &seen);
    }
    try testing.expect(seen.dropped != 0);
}

test "#849: a page read that ends the transaction fails what follows until the rollback, one file" {
    try everywhere(.page, .one);
}

test "#849: a page read that ends the transaction fails what follows until the rollback, with a store" {
    try everywhere(.page, .set);
}

test "#849: an outcome read that ends the transaction fails what follows until the rollback" {
    for (std.enums.values(Files)) |files| try everywhere(.outcome, files);
}

test "#849: a tracked write that ends the transaction leaves nothing to the next, one file" {
    try everywhere(.write, .one);
}

test "#849: a tracked write that ends the transaction leaves nothing to the next, with a store" {
    try everywhere(.write, .set);
}

/// Fail `kind` at each point of a commit that writes the tracker's log.
fn commitFails(kind: Kind, tag: []const u8, failed: *usize) !void {
    var set: Tracked = undefined;
    try set.init(.set);
    defer set.deinit();
    const a = &set.a;
    if (tracker_mutation != .none) a.tracker.?.acc.mutation = tracker_mutation;
    var at: usize = 1;
    while (true) : (at += 1) {
        errdefer std.debug.print("^ commit {t} {s} point {d}\n", .{ kind, tag, at });
        try a.begin();
        try a.exec("with recursive n(i) as (values(1) union all select i + 1 from n where i < 60) insert into t select i, zeroblob(900) from n");
        Fault.arm(a, kind, tag, at);
        const result: anyerror!void = a.commit();
        const points = Fault.disarm(a, kind);
        if (std.meta.isError(result)) {
            failed.* += 1;
            if (c.sqlite3_get_autocommit(a.sqlite_db.handle) == 0 or a.sqlite_db.conflicted()) try a.rollback();
        }
        try a.exec("insert into t values (2000, 1)");
        try testing.expectEqual(@as(i64, if (std.meta.isError(result)) 0 else 60), try set.saved());
        try a.exec("delete from t");
        if (at > points) return;
    }
}

test "#849: a commit that fails leaves nothing to the next transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    var failed: usize = 0;
    for ([_][]const u8{ "write-wal", "read-wal", "read-db" }) |tag| for ([_]Kind{ .once, .sticky }) |kind| {
        try commitFails(kind, tag, &failed);
    };
    try commitFails(.full, "write-wal", &failed);
    try commitFails(.interrupt, "", &failed);
    try testing.expect(failed != 0);
}

/// Calls whose raw statements run in transactions of their own.
const Own = enum {
    acknowledge,
    maintain,
    index_build,
    outcome,
    resolve,
    forget,
    status,

    fn run(own: Own, db: *Database) !void {
        switch (own) {
            .acknowledge => try db.acknowledgeTracking("t", "c", 1),
            .maintain => _ = try db.maintainTracking("t"),
            .index_build => {
                const build = (try db.startIndexBuild(gpa, "create index i on t(x)", .{}, null)).?;
                defer build.deinit();
                try build.run();
            },
            .outcome => _ = try db.preparedOutcome(xid),
            .resolve => _ = try db.resolvePrepared(xid, .commit),
            .forget => _ = try db.forgetPrepared(xid),
            .status => {
                var status = try db.trackingStatus(gpa, "t", .{ .physical_pages = true });
                status.deinit(gpa);
            },
        }
    }
};

fn ownReleases(own: Own, kind: Kind, tag: []const u8, failed: *usize) !void {
    var set: Tracked = undefined;
    try set.init(.set);
    defer set.deinit();
    const a = &set.a;
    try a.exec("insert into t values (1, 1), (2, 2), (3, 3)");
    var at: usize = 1;
    // Each index build leaves some history, and the next has more points.
    while (true) : (at += if (kind == .interrupt) 37 + at / 20 else 1) {
        errdefer std.debug.print("^ {t} {t} {s} point {d}\n", .{ own, kind, tag, at });
        if (own == .resolve or own == .forget or own == .outcome) {
            try a.beginPreparable(.{ .writes = &.{ .main, vectors } });
            try a.exec("insert or replace into p values (1, 1); insert or replace into vector_store.s values (1, 1)");
            _ = try a.prepareTransaction(xid);
            if (own == .forget) _ = try a.resolvePrepared(xid, .commit);
        }
        Fault.arm(a, kind, tag, at);
        const result: anyerror!void = own.run(a);
        const points = Fault.disarm(a, kind);
        if (std.meta.isError(result)) failed.* += 1;
        const conn = a.cwal_conn.?;
        try testing.expectEqual(0, conn.r_ex | conn.r_sh);
        try testing.expect(!a.sqlite_db.conflicted() and c.sqlite3_get_autocommit(a.sqlite_db.handle) != 0);
        _ = try set.b.resolvePrepared(xid, .commit);
        _ = try set.b.forgetPrepared(xid);
        try set.b.exec("insert or replace into p values (5000, 1); insert or replace into vector_store.s values (5000, 1)");
        if (own == .index_build) {
            if (try a.indexBuildStatus(gpa, "i")) |found| {
                var status = found;
                status.deinit(gpa);
                const cancel = try a.cancelIndexBuild(gpa, "i", .{});
                defer cancel.deinit();
                try cancel.run();
            }
            try a.exec("drop index if exists i");
        }
        if (at > points) return;
    }
}

test "#849: a failed call with transactions of its own leaves no file reserved" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Own)) |own| {
        var failed: usize = 0;
        for ([_][]const u8{ "write-wal", "read-wal", "read-db" }) |tag| for ([_]Kind{ .once, .sticky }) |kind| {
            try ownReleases(own, kind, tag, &failed);
        };
        try ownReleases(own, .full, "write-wal", &failed);
        try ownReleases(own, .interrupt, "", &failed);
        try testing.expect(failed != 0);
    }
}

test "#849: a page read through the C ABI" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Tracked = undefined;
    try set.init(.set);
    defer set.deinit();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{std.mem.span(c.sqlite3_db_filename(set.a.sqlite_db.handle, "main"))}, 0);
    const exec = c_database.zova_database_exec;
    var ended: usize = 0;
    for ([_][*:0]const u8{ "insert into t values (999, 1)", "insert into p values (999, 1)" }) |next| for ([_]Kind{ .once, .full }) |kind| {
        var db: ?*c_api.zova_database = null;
        try testing.expectEqual(.OK, c_database.zova_database_open(&.{ .path = main, .out_db = &db, .out_error_message = null }));
        defer _ = c_database.zova_database_close(db);
        try testing.expectEqual(.OK, exec(&.{ .db = db, .sql = "pragma main.cache_size = 5" }));
        var at: usize = 1;
        while (true) : (at += 1) {
            errdefer std.debug.print("^ C ABI {t} point {d}, then {s}\n", .{ kind, at, next });
            try testing.expectEqual(.OK, exec(&.{ .db = db, .sql = "begin; with recursive n(i) as (values(1) union all select i + 1 from n where i < 60) insert into t select i, zeroblob(900) from n" }));
            Fault.arm(&set.a, kind, "write-wal", at);
            var page: c_api.zova_tracking_page = .{};
            const status = c_api.zova_database_read_tracking_page(&.{ .db = db, .table = "t", .consumer = "c", .out_page = &page });
            const points = Fault.disarm(&set.a, kind);
            c_api.zova_tracking_page_free(&page);
            const after = exec(&.{ .db = db, .sql = next });
            if (after == .CONFLICT) {
                ended += 1;
                try testing.expect(status != .OK and status != .CONFLICT);
                // Another handle can write at once.
                try set.b.exec("insert or replace into p values (5000, 1); insert or replace into vector_store.s values (5000, 1)");
                try testing.expectEqual(.CONFLICT, c_api.zova_database_read_tracking_page(&.{ .db = db, .table = "t", .consumer = "c", .out_page = &page }));
                try testing.expectEqual(.CONFLICT, exec(&.{ .db = db, .sql = "commit" }));
            }
            try testing.expectEqual(.OK, exec(&.{ .db = db, .sql = "rollback" }));
            try testing.expectEqual(0, try set.saved());
            if (at > points) break;
        }
    };
    try testing.expect(ended != 0);
}

test "#849: mutation poison-outlives" {
    if (!cwal_set.available) return error.SkipZigTest;
    tracker_mutation = .poison_outlives;
    defer tracker_mutation = .none;
    var seen: Seen = .{};
    for ([_]Call{ .page, .write }) |call| {
        if (callFails(call, .one, .once, "write-wal", 60, "p", &seen)) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "#849: mutation raw-drop-unseen" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal.fault.mutate = "raw-drop-unseen";
    defer cwal.fault.mutate = "";
    var seen: Seen = .{};
    for ([_]Call{ .page, .outcome }) |call| {
        if (callFails(call, .one, .once, "write-wal", 60, "p", &seen)) |_| return error.TestUnexpectedResult else |_| {}
    }
}

/// How a commit over two files starts, fails and is given up.
const GivenUp = enum { calls, sql, savepoint, own_call };

/// Fail each operation of such a commit, close the handle and open the
/// database again. Whether what failed is then in no file, and what
/// succeeded in both.
fn failedCommitGone(way: GivenUp, kind: Kind, tag: []const u8, failures: *usize) !bool {
    var at: usize = 1;
    while (true) : (at += 1) {
        errdefer std.debug.print("^ {t} {t} {s} point {d}\n", .{ way, kind, tag, at });
        var d = membership.Dir.init();
        defer d.deinit();
        const main = try d.path("main.zova");
        try membership.createSet(main, try d.path("store.zova"));
        var seen: usize = undefined;
        const failed = one: {
            var db = try Database.open(main);
            defer db.deinit();
            try db.exec("create table t(x, y); create table vector_store.t2(x, y)");
            switch (way) {
                .calls, .sql => try db.begin(),
                .savepoint => try db.savepoint("s"),
                .own_call => try testing.expectEqual(.call, try db.sqlite_db.startSavepoint("s")),
            }
            try db.exec("insert into t values (1, 0); insert into vector_store.t2 values (1, 0)");
            Fault.arm(&db, kind, tag, at);
            const result: anyerror!void = switch (way) {
                .calls => db.commit(),
                .sql => db.exec("commit"),
                .savepoint, .own_call => db.releaseSavepoint("s"),
            };
            seen = Fault.disarm(&db, kind);
            result catch {
                switch (way) {
                    .calls, .savepoint => try db.rollback(),
                    .sql => try db.exec("rollback"),
                    .own_call => db.sqlite_db.undoSavepoint("s", .call),
                }
                break :one true;
            };
            break :one false;
        };
        var again = try Database.open(main);
        defer again.deinit();
        const want: i64 = if (failed) 0 else 1;
        if (try count(&again, "t") != want or try count(&again, "vector_store.t2") != want) return false;
        if (at > seen) return true;
        if (failed) failures.* += 1;
    }
}

test "a commit over two files that failed and was rolled back does not come back at the next open" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]GivenUp{ .calls, .sql, .savepoint, .own_call }) |way| {
        var failures: usize = 0;
        for ([_]Kind{ .once, .full }) |kind| for ([_][]const u8{ "write-wal", "sync-wal" }) |tag| {
            errdefer std.debug.print("^ {t} {t} {s}\n", .{ way, kind, tag });
            try testing.expect(try failedCommitGone(way, kind, tag, &failures));
        };
        try testing.expect(failures > 4);
        cwal.fault.mutate = "failed-commit-left";
        defer cwal.fault.mutate = "";
        try testing.expect(!try failedCommitGone(way, .once, "sync-wal", &failures));
    }
}
