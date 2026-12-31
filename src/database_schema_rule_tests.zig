//! The schema rule of #546: SQLite answers some questions from the schemas
//! it has in memory ("no such table", a PRAGMA with no row), and nothing
//! shows which member was asked. So a transaction that commits without
//! counting every member fails with `Conflict` once another handle has
//! changed any schema, the two commits never overlap, and what a dead process
//! left of either is settled first. Also #828: what joins an open write.
//! Built with CWAL's test hooks (build.zig: test-cwal-membership).

const std = @import("std");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_child = @import("cwal/child.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const sqlite = @import("sqlite.zig");
const test_child = @import("test_child.zig");

const Database = zova.Database;
const testing = std.testing;
const setMutation = membership.setMutation;

/// Main with the table `r` (one row), a vector store with `v` and a graph
/// store with `g`. Handle `a` runs the transaction that asks, handle `b`
/// changes a schema.
pub const Set = struct {
    dir: membership.Dir,
    main: [:0]const u8 = "",
    a: Database = undefined,
    b: Database = undefined,

    const wait_ms = 150;

    pub fn init(self: *Set) !void {
        self.* = .{ .dir = membership.Dir.init() };
        errdefer self.dir.deinit();
        self.main = try self.dir.path("main.zova");
        try membership.createSet(self.main, try self.dir.path("v.zova"));
        const graph = try self.dir.path("g.zova");
        try zova.createGraphStore(graph);
        self.b = try open(self.main);
        errdefer self.b.deinit();
        try self.b.bindGraphStore(graph);
        try self.b.exec("create table r(x); insert into r values (0); create table vector_store.v(x); create table graph_store.g(x)");
        self.a = try open(self.main);
        try self.a.exec("select count(*) from r, v, g");
        try self.b.exec("select count(*) from r, v, g");
    }

    fn open(main: [:0]const u8) !Database {
        return Database.openWithOptions(main, .{ .busy_timeout_ms = wait_ms });
    }

    pub fn deinit(self: *Set) void {
        self.a.deinit();
        self.b.deinit();
        self.dir.deinit();
    }
};

/// The rows of a query, or null if it cannot be prepared.
fn count(db: *Database, text: [:0]const u8) !?usize {
    var st = db.sqlite_db.prepare(text) catch |err| return if (err == error.SqliteError) null else err;
    defer st.deinit();
    var n: usize = 0;
    while (try st.step() == .row) n += 1;
    return n;
}

fn number(db: *Database, text: [:0]const u8) !i64 {
    var st = try db.sqlite_db.prepare(text);
    defer st.deinit();
    if (try st.step() != .row) return error.TestUnexpectedResult;
    const value = st.columnInt64(0);
    while (try st.step() == .row) {}
    return value;
}

// ---------------------------------------------------------------------------
// Answers that come from a schema alone
// ---------------------------------------------------------------------------

/// Each question has the answer "nothing" until `b` has created the table
/// `t2(x unique)` in the store.
const questions = [_][:0]const u8{
    "pragma vector_store.index_list('t2')",
    "pragma vector_store.index_info('sqlite_autoindex_t2_1')",
    "pragma vector_store.index_xinfo('sqlite_autoindex_t2_1')",
    "pragma vector_store.foreign_key_list('t2')",
    "pragma vector_store.foreign_key_check('t2')",
    "select * from pragma_index_list('t2', 'vector_store')",
    "select * from pragma_index_info('sqlite_autoindex_t2_1', 'vector_store')",
    "select * from pragma_index_xinfo('sqlite_autoindex_t2_1', 'vector_store')",
    "select * from pragma_foreign_key_list('t2', 'vector_store')",
    "select * from pragma_table_info('t2', 'vector_store')",
    "select * from vector_store.t2",
    "select * from t2",
};

/// `a` asks and writes main; `b` does `change` between; whether `a`'s commit
/// fails with `Conflict`.
fn askedBeside(set: *Set, question: [:0]const u8, change: [:0]const u8) !bool {
    try set.a.begin();
    errdefer set.a.rollback() catch {};
    _ = try count(&set.a, question);
    try set.b.exec(change);
    try set.a.exec("insert into r values (1)");
    set.a.commit() catch |err| {
        set.a.rollback() catch {};
        if (err != error.Conflict) return err;
        return true;
    };
    return false;
}

fn wrongAnswers(set: *Set, quiet: bool) !usize {
    var wrong: usize = 0;
    for (questions) |question| {
        const conflicted = try askedBeside(set, question, "create table vector_store.t2(x unique)");
        try set.b.exec("drop table vector_store.t2");
        if (conflicted) continue;
        wrong += 1;
        if (!quiet) std.debug.print("no Conflict: {s}\n", .{question});
    }
    return wrong;
}

test "#546 an answer that a schema alone gave conflicts with a change of that schema" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try testing.expectEqual(@as(usize, 0), try wrongAnswers(&set, false));

    // The other handle's change can also be one of several statements, of a
    // declared transaction, or take a name away.
    const asks = "pragma vector_store.index_list('t2')";
    for ([_][:0]const u8{
        "begin; create table vector_store.t2(x unique); commit",
        "drop table vector_store.t2",
        "alter table g add column y",
        "create index graph_store.gi on g(x)",
    }) |change| {
        errdefer std.debug.print("after {s}\n", .{change});
        try testing.expect(try askedBeside(&set, asks, change));
    }
}

test "#546 a change that no answer depends on is no Conflict" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const asks = "pragma vector_store.index_list('t2')";
    for ([_][:0]const u8{
        "insert into v values (1)",
        "create temp table t2(x unique)",
        "begin; create temp table t3(x); insert into v values (1); commit",
        // Rolled back, alone and before a commit that changes rows.
        "begin; create table vector_store.t4(x); rollback",
        "begin; insert into v values (2); savepoint s; create table vector_store.t4(x); rollback to s; release s; commit",
    }) |change| {
        errdefer std.debug.print("after {s}\n", .{change});
        try testing.expect(!try askedBeside(&set, asks, change));
    }
    // SQLite keeps a cookie that is one too high after a rollback; the next
    // change reaches the same number and must still count.
    try testing.expect(try askedBeside(&set, asks, "begin; create table vector_store.t5(x); rollback; create table vector_store.t2(x unique)"));
}

test "#546 a handle's own schema change does not fail its next transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    for (0..3) |_| {
        try set.a.exec("create table vector_store.own(x)");
        try set.a.begin();
        try set.a.exec("insert into r values (1)");
        try set.a.commit();
        // A transaction that changes a schema counts every member.
        try set.a.begin();
        try set.a.exec("drop table vector_store.own");
        try set.a.commit();
    }
    try set.a.begin();
    try set.a.exec("create table vector_store.own(x)");
    try set.b.exec("insert into g values (1)");
    try testing.expectError(error.Conflict, set.a.commit());
    set.a.rollback() catch {};
}

test "#546 a one-member set's schema change counts too" {
    if (!cwal_set.available) return error.SkipZigTest;
    var dir = membership.Dir.init();
    defer dir.deinit();
    const main = try dir.path("main.zova");
    {
        var n = try Database.create(main);
        n.deinit();
    }
    var a = try Set.open(main);
    defer a.deinit();
    var b = try Set.open(main);
    defer b.deinit();
    try a.exec("create table r(x)");
    try b.exec("select * from r");
    try a.begin();
    try testing.expectEqual(@as(?usize, 0), try count(&a, "pragma index_list('t2')"));
    try b.exec("create table t2(x unique)");
    if (a.exec("insert into r values (1)")) try testing.expectError(error.Conflict, a.commit()) else |err| try testing.expectEqual(error.Conflict, err);
    a.rollback() catch {};
}

// ---------------------------------------------------------------------------
// The two commits never overlap
// ---------------------------------------------------------------------------

/// One handle's commit stops at a point, and the other handle commits there.
const Overlap = struct {
    var point: []const u8 = "";
    var act: ?*const fn () anyerror!void = null;
    var set: *Set = undefined;
    var result: ?anyerror = null;
    var reached = false;

    fn pause(name: []const u8) void {
        if (!std.mem.eql(u8, name, point)) return;
        // The other commit passes the same points.
        cwal.test_delay.point_hook = null;
        reached = true;
        if (act.?()) result = null else |err| result = err;
    }

    /// Run `other` once the next commit reaches `at`; `done` says what it got.
    fn arm(on: *Set, at: []const u8, other: *const fn () anyerror!void) void {
        set = on;
        point = at;
        act = other;
        result = null;
        reached = false;
        cwal.test_delay.point_hook = pause;
    }

    fn done() !?anyerror {
        cwal.test_delay.point_hook = null;
        if (!reached) return error.PointNotReached;
        return result;
    }

    fn createInStore() !void {
        try set.b.exec("create table vector_store.t2(x unique)");
    }

    fn createDeclared() !void {
        try set.b.beginPreparable(.{ .writes = &.{.{ .store = .{ .kind = .vector, .name = "default" } }} });
        errdefer set.b.rollback() catch {};
        try set.b.exec("create table vector_store.t2(x unique)");
        try set.b.commit();
    }

    fn bindAnother() !void {
        const path = try set.dir.path("extra.zova");
        zova.createVectorStore(path) catch {};
        try set.b.bindNamedStore(.vector, "extra", path);
    }

    fn commitA() !void {
        try set.a.commit();
    }

    /// While a third handle's schema change waits for this commit, a member
    /// that neither of them wrote can be written, by a transaction too.
    fn writeThird() !void {
        // The waiting commit passes other points than the one it stands at.
        point = "schema-waits";
        act = writeGraph;
        cwal.test_delay.point_hook = pause;
        reached = false;
        const created = createInStore();
        if (!reached) return error.PointNotReached;
        try testing.expectError(error.Busy, created);
        if (result) |err| return err;
    }

    fn writeGraph() !void {
        var other = try Set.open(set.main);
        defer other.deinit();
        try other.exec("insert into g values (7)");
        try other.begin();
        try other.exec("insert into g values (8)");
        try other.commit();
    }
};

/// `a` asks for `t2`, writes main and commits; `b` creates `t2` while that
/// commit is at `at`.
fn schemaDuringPartial(set: *Set, at: []const u8, other: *const fn () anyerror!void) !struct { a: ?anyerror, b: ?anyerror } {
    try set.a.begin();
    _ = try count(&set.a, questions[0]);
    try set.a.exec("insert into r values (1)");
    Overlap.arm(set, at, other);
    defer cwal.test_delay.point_hook = null;
    const a: ?anyerror = if (set.a.commit()) null else |err| err;
    const b = try Overlap.done();
    set.a.rollback() catch {};
    return .{ .a = a, .b = b };
}

test "#546 a schema change waits for a transaction's commit in progress" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    for ([_]*const fn () anyerror!void{ Overlap.createInStore, Overlap.createDeclared, Overlap.bindAnother }, 0..) |other, i| {
        errdefer std.debug.print("other {d}\n", .{i});
        // Its entry is on the page: the change waits, and here in vain.
        for ([_][]const u8{ "hook", "phase2" }) |at| {
            const got = try schemaDuringPartial(&set, at, other);
            try testing.expectEqual(@as(?anyerror, null), got.a);
            try testing.expectEqual(@as(?anyerror, error.Busy), got.b);
        }
        // Before that the change is first, and the transaction fails. A bind
        // reserves every member, also the one the transaction wrote.
        const got = try schemaDuringPartial(&set, "hook-begin", other);
        if (i == 2) {
            try testing.expectEqual(@as(?anyerror, null), got.a);
            try testing.expectEqual(@as(?anyerror, error.Busy), got.b);
            continue;
        }
        try testing.expectEqual(@as(?anyerror, error.Conflict), got.a);
        try testing.expectEqual(@as(?anyerror, null), got.b);
        try set.b.exec("drop table vector_store.t2");
    }
    // A caller's wait is the busy timeout, no more: the next one succeeds.
    try set.b.exec("create table vector_store.t2(x unique)");
}

test "#546 a schema change that waits delays no writer of another member" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const got = try schemaDuringPartial(&set, "hook", Overlap.writeThird);
    try testing.expectEqual(@as(?anyerror, null), got.a);
    try testing.expectEqual(@as(?anyerror, null), got.b);
    try testing.expectEqual(@as(i64, 2), try number(&set.b, "select count(*) from g where x in (7, 8)"));
}

test "#546 a transaction that commits while a schema changes gets Conflict" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    for ([_][]const u8{ "hook", "phase2", "closed" }) |at| {
        errdefer std.debug.print("at {s}\n", .{at});
        try set.a.begin();
        _ = try count(&set.a, questions[0]);
        try set.a.exec("insert into r values (1)");
        Overlap.arm(&set, at, Overlap.commitA);
        defer cwal.test_delay.point_hook = null;
        try set.b.exec("create table vector_store.t2(x unique)");
        try testing.expectEqual(@as(?anyerror, error.Conflict), try Overlap.done());
        set.a.rollback() catch {};
        try set.b.exec("drop table vector_store.t2");
    }
    // A transaction that changes a schema counts every member, so it waits for
    // one that has written any, as for one that wrote what it read.
    try set.a.begin();
    try set.a.exec("insert into r values (1)");
    try testing.expectError(error.Busy, set.b.exec("begin; create table vector_store.t2(x unique); commit"));
    set.b.rollback() catch {};
    try set.a.commit();
}

test "#546 a schema change beside an open transaction that wrote elsewhere succeeds" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try set.a.begin();
    try set.a.exec("insert into r values (1)");
    try set.b.exec("create table vector_store.t2(x)");
    try testing.expectError(error.Conflict, set.a.commit());
    set.a.rollback() catch {};
    // The transaction runs again and commits.
    try set.a.begin();
    try set.a.exec("insert into r values (1)");
    try set.a.commit();
}

// ---------------------------------------------------------------------------
// What a dead process, or a failed commit, left
// ---------------------------------------------------------------------------

/// A handle's commit that dies, or fails, at one of its events, beside
/// another handle that asked, or was asked about, before it.
const Dead = struct {
    who: Who,
    /// `CWAL_CRASH_AT`, or `CWAL_FAIL_AT` with this tag.
    at: u64,
    tag: ?[:0]const u8,

    /// `schema`: `create table` on its own, with main's rows counted in it.
    /// `schema_finished`, `schema_fenced`: the same, and before `a` goes on,
    /// `b` takes the vector store, or main and all others. `schema_txn`: the
    /// table is created in a transaction. `partial`: a transaction that asked
    /// for the table and wrote main and the graph store.
    const Who = enum { schema, schema_finished, schema_fenced, schema_txn, partial };

    const create = "create table vector_store.t2 as select count(*) n from main.r";

    fn child(who: Who, main: [:0]const u8, tag: ?[:0]const u8, at: [:0]const u8) !void {
        var db = try Database.openWithOptions(main, .{ .busy_timeout_ms = 5000 });
        defer db.deinit();
        const arm = struct {
            fn arm(t: ?[:0]const u8, n: [:0]const u8) void {
                if (t) |name|
                    cwal_child.setHooks(&.{ .{ "CWAL_FAIL_TAG", name }, .{ "CWAL_FAIL_AT", n }, .{ "CWAL_FAIL_STICKY", "1" } })
                else
                    cwal_child.setHooks(&.{.{ "CWAL_CRASH_AT", n }});
            }
        }.arm;
        switch (who) {
            .schema, .schema_finished, .schema_fenced => {
                arm(tag, at);
                try db.exec(create);
            },
            .schema_txn => {
                try db.begin();
                try db.exec(create);
                arm(tag, at);
                try db.commit();
            },
            .partial => {
                try db.begin();
                if (try count(&db, questions[0]) != 0) return error.TestUnexpectedResult;
                try db.exec("insert into r values (7); insert into g values (7)");
                arm(tag, at);
                try db.commit();
            },
        }
    }

    /// Null: the commit finished.
    fn run(case: Dead) !?void {
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        // `a` writes main later: `create` reads it.
        if (case.who != .partial) {
            try set.a.begin();
            _ = try count(&set.a, questions[0]);
        }
        var buf: [24]u8 = undefined;
        var dead = try cwal_child.spawn(child, .{ case.who, set.main, case.tag, try std.fmt.bufPrintSentinel(&buf, "{d}", .{case.at}, 0) }, .{ .stderr = .ignore });
        switch (try cwal_child.outcome(&dead)) {
            .finished => return null,
            .failed => if (case.tag == null) return error.ChildFailed,
            .killed => {},
        }
        switch (case.who) {
            .schema_finished => try set.b.exec("insert into v values (0)"),
            .schema_fenced => {
                try set.b.beginImmediate();
                try set.b.rollback();
            },
            else => {},
        }
        if (case.who == .partial) try afterPartial(&set) else try afterSchema(&set);
        try membership.expectHealthy(&set.a);
        // Nothing is blocked for good, on either side.
        try set.a.begin();
        _ = try count(&set.a, questions[0]);
        try set.a.exec("insert into r values (2)");
        try set.a.commit();
        try set.b.exec("create table vector_store.t3(x); create table graph_store.t3(x)");
    }

    /// `a` saw no `t2` and wrote main; `t2` holds how many rows main had.
    /// If both are there, `t2` must have counted `a`'s row, which it cannot.
    fn afterSchema(set: *Set) !void {
        const committed = if (writeAndCommit(&set.a)) true else |err| failed: {
            set.a.rollback() catch {};
            // `Busy`: `create` read main, and as long as the dead commit is
            // not recovered nobody writes what it read.
            if (err != error.Conflict and err != error.Busy) return err;
            break :failed false;
        };
        const seen = try visible(&set.b);
        // Whoever recovers: what a handle saw stays. A dead commit that none
        // has seen yet may still be finished.
        try set.a.exec("insert into v values (1); insert into g values (1); insert into r values (3)");
        const kept = try visible(&set.b);
        if (seen and !kept) return error.Vanished;
        if (committed and kept) return error.Anomaly;
    }

    fn writeAndCommit(db: *Database) !void {
        try db.exec("insert into r values (1)");
        try db.commit();
    }

    fn visible(db: *Database) !bool {
        return try number(db, "select count(*) from vector_store.sqlite_schema where name = 't2'") != 0;
    }

    /// The dead transaction saw no `t2`. Once `b` has created it, a handle
    /// that sees `t2` sees the dead transaction's rows or never will. A query
    /// that cannot recover a commit, as one of a read-only handle, reads beside
    /// it as if it had not begun; others recover it first (#906).
    fn afterPartial(set: *Set) !void {
        try set.b.exec("create table vector_store.t2(x)");
        var reader = try Database.openWithOptions(set.main, .{ .read_only = true });
        defer reader.deinit();
        const rows = try number(&reader, "select count(*) from main.r where x = 7 and exists (select 1 from vector_store.sqlite_schema where name = 't2')");
        try set.a.exec("insert into g values (1); insert into r values (3)");
        try testing.expectEqual(rows, try number(&set.a, "select count(*) from main.r where x = 7"));
        try testing.expectEqual(rows, try number(&set.a, "select count(*) from graph_store.g where x = 7"));
    }

    fn sweep(who: Who, tag: ?[:0]const u8, quiet: bool) !usize {
        var violations: usize = 0;
        var at: u64 = 1;
        while (at < 2000) : (at += 1) {
            const case: Dead = .{ .who = who, .at = at, .tag = tag };
            const more = case.run() catch |err| {
                if (err == error.ChildFailed) return err;
                violations += 1;
                if (quiet) return violations;
                std.debug.print("#546 {t} {s} at {d}: {t}\n", .{ who, tag orelse "killed", at, err });
                continue;
            };
            if (more == null) break;
        }
        if (at < 2) return error.PointNotReached;
        if (!quiet) std.debug.print("#546 {t} {s}: {d} points\n", .{ who, tag orelse "killed", at - 1 });
        return violations;
    }
};

test "#546 a schema change killed at every CWAL event" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 0), try Dead.sweep(.schema, null, false));
}

test "#546 a schema change killed at every CWAL event, finished by a third handle" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 0), try Dead.sweep(.schema_finished, null, false));
}

test "#546 a schema change killed at every CWAL event, recovered by a third handle" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 0), try Dead.sweep(.schema_fenced, null, false));
}

test "#546 a transaction with a schema change killed at every CWAL event" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 0), try Dead.sweep(.schema_txn, null, false));
}

test "#546 a transaction killed at every CWAL event, then a schema change" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 0), try Dead.sweep(.partial, null, false));
}

test "#546 a commit that fails, beside a schema change" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Dead.Who{ .schema, .schema_txn, .partial }) |who| {
        for ([_][:0]const u8{ "write-wal", "sync-wal" }) |tag| try testing.expectEqual(@as(usize, 0), try Dead.sweep(who, tag, false));
    }
}

// ---------------------------------------------------------------------------
// What a write that runs again notifies
// ---------------------------------------------------------------------------

var calls: usize = 0;

/// `called()`: counts how often a statement ran it.
fn called(context: ?*sqlite.c.sqlite3_context, _: c_int, _: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
    calls += 1;
    sqlite.c.sqlite3_result_int(context, 1);
}

fn received(sub: *zova.NotificationSubscription) !usize {
    var n: usize = 0;
    while (try sub.tryReceive(testing.allocator)) |note| : (n += 1) @constCast(&note).deinit(testing.allocator);
    return n;
}

/// `text` beside a commit that dies at each of its events. It succeeds and
/// notifies once, or not at all. `again`: how often it ran more than once;
/// `broken`: how often it failed with `CommitSetBroken`.
fn besideDead(text: [:0]const u8) !struct { again: usize, broken: usize } {
    var again: usize = 0;
    var broken: usize = 0;
    var at: u64 = 1;
    while (at < 2000) : (at += 1) {
        errdefer std.debug.print("killed at {d}: {s}\n", .{ at, text });
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        var buf: [24]u8 = undefined;
        var dead = try cwal_child.spawn(Dead.child, .{ .partial, set.main, null, try std.fmt.bufPrintSentinel(&buf, "{d}", .{at}, 0) }, .{ .stderr = .ignore });
        if (try cwal_child.outcome(&dead) == .finished) break;
        try testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_function_v2(set.a.sqlite_db.handle, "called", 0, sqlite.c.SQLITE_UTF8, null, called, null, null, null));
        var sub = try set.a.listen("messages");
        defer sub.deinit();
        calls = 0;
        const saved = if (set.a.exec(text)) true else |err| failed: {
            if (err != error.Busy and err != error.CommitSetBroken) return err;
            if (err == error.CommitSetBroken) broken += 1;
            break :failed false;
        };
        if (calls > 1) again += 1;
        try testing.expectEqual(@as(usize, @intFromBool(saved)), try received(&sub));
        try testing.expectEqual(@as(i64, @intFromBool(saved)), if (std.mem.startsWith(u8, text, "create")) @intFromBool(saved) else try number(&set.a, "select count(*) from vector_store.v"));
    }
    std.debug.print("{d} points, ran again at {d}, broken at {d}: {s}\n", .{ at - 1, again, broken, text });
    return .{ .again = again, .broken = broken };
}

const returning = "insert into vector_store.v select zova_notify('messages', 'p') + called() from (select count(*) from r) returning x";

test "#546 a write that a dead commit makes run again notifies once" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][:0]const u8{
        "create table vector_store.t2 as select zova_notify('messages', 'p') + called() n",
        "insert into vector_store.v select zova_notify('messages', 'p') + called() from (select count(*) from r)",
        returning,
    }) |text| {
        const got = try besideDead(text);
        try testing.expect(got.again != 0);
        try testing.expectEqual(@as(usize, 0), got.broken);
    }
}

test "#546 a write whose rows the caller has notifies only if it is saved, whenever another handle dies" {
    if (!cwal_set.available) return error.SkipZigTest;
    var saved: usize = 0;
    var broken: usize = 0;
    var at: u64 = 1;
    while (at < 2000) : (at += 1) {
        errdefer std.debug.print("killed at {d}\n", .{at});
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        var sub = try set.a.listen("messages");
        defer sub.deinit();
        var write = try set.a.sqlite_db.prepare("insert into vector_store.v select zova_notify('messages', 'p') from (select count(*) from r) returning x");
        defer write.deinit();
        try testing.expectEqual(.row, try write.step());
        var buf: [24]u8 = undefined;
        var dead = try cwal_child.spawn(Dead.child, .{ .partial, set.main, null, try std.fmt.bufPrintSentinel(&buf, "{d}", .{at}, 0) }, .{ .stderr = .ignore });
        const finished = try cwal_child.outcome(&dead) == .finished;
        const kept = if (write.step()) |step| step == .done else |err| failed: {
            if (err != error.CommitSetBroken and err != error.Conflict and err != error.Busy) return err;
            if (err == error.CommitSetBroken) broken += 1;
            break :failed false;
        };
        try testing.expectEqual(@as(usize, @intFromBool(kept)), try received(&sub));
        if (kept) saved += 1;
        // Another attempt goes through.
        if (!kept) try set.a.exec("insert into vector_store.v values (1)");
        try testing.expectEqual(@as(i64, 1), try number(&set.b, "select count(*) from vector_store.v"));
        if (finished) break;
    }
    std.debug.print("{d} points, saved at {d}, broken at {d}\n", .{ at - 1, saved, broken });
    try testing.expect(at > 10 and saved != 0 and broken != 0);
}

test "#546 mutation returning-unsettled: insert ... returning fails beside a dead commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    setMutation("returning-unsettled");
    defer setMutation("");
    try testing.expect((try besideDead(returning)).broken != 0);
}

// ---------------------------------------------------------------------------
// What joins an open write (#828)
// ---------------------------------------------------------------------------

/// `insert … returning` of `a`, stopped at its first row.
fn openWrite(set: *Set) !sqlite.Statement {
    var st = try set.a.sqlite_db.prepare("insert into r values (8), (9) returning x");
    errdefer st.deinit();
    try testing.expect(try st.step() == .row);
    return st;
}

fn finish(st: *sqlite.Statement) !void {
    while (try st.step() == .row) {}
}

/// What each way of going on beside an open write gets, once the handle has
/// had an answer that another handle then made wrong.
const Joined = enum {
    /// A query of the new table's rows: two moments in one transaction.
    reads,
    /// `begin` and a query, a write elsewhere, or nothing but the commit.
    begin_reads,
    begin_commits,
    /// Every reservation at once.
    immediate,
    /// Nothing else: the write ends and commits.
    ends,
    /// A transaction was rolled back around the write. A later write becomes
    /// a part of it, and SQLite goes on reading every file as it was before.
    rolled_back,
    /// A transaction was rolled back beside the write, and the next one asks.
    again,
};

fn joined(set: *Set, how: Joined) !?anyerror {
    const asks = questions[0];
    if (how == .rolled_back) try set.a.begin();
    var st = try openWrite(set);
    defer {
        st.deinit();
        set.a.rollback() catch {};
    }
    if (how == .again) {
        try set.a.begin();
        try set.a.rollback();
        try set.a.begin();
    }
    // Under an open write, the answer is a part of its transaction.
    if (try count(&set.a, asks) != 0) return error.TestUnexpectedResult;
    if (how == .rolled_back) try set.a.rollback();
    try set.b.exec("create table vector_store.t2(x unique); insert into vector_store.t2 values (5)");
    defer set.b.exec("drop table vector_store.t2") catch {};
    const got: anyerror!void = switch (how) {
        .reads => one(&set.a, "select x from vector_store.v"),
        .again => if (one(&set.a, "select x from vector_store.v")) end: {
            finish(&st) catch |err| break :end err;
            break :end set.a.commit();
        } else |err| err,
        .rolled_back => end: {
            try testing.expectEqual(@as(?usize, 0), try count(&set.a, asks));
            try set.a.exec("insert into r values (6)");
            break :end finish(&st);
        },
        .begin_reads => if (set.a.begin()) one(&set.a, "select x from vector_store.v") else |err| err,
        .begin_commits => if (set.a.begin()) end: {
            finish(&st) catch |err| break :end err;
            break :end set.a.commit();
        } else |err| err,
        .immediate => set.a.beginImmediate(),
        .ends => finish(&st),
    };
    return if (got) null else |err| @as(?anyerror, err);
}

fn one(db: *Database, text: [:0]const u8) !void {
    var st = try db.sqlite_db.prepare(text);
    defer st.deinit();
    while (try st.step() == .row) {}
}

test "#828 what joins an open write fails after another handle's schema change" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    for (std.enums.values(Joined)) |how| {
        errdefer std.debug.print("joined: {t}\n", .{how});
        const got = joined(&set, how) catch |err| {
            std.debug.print("{t}\n", .{err});
            return err;
        };
        // A write that nothing joined is one statement: a question before it
        // or beside it is another.
        if (how == .ends and got == null) continue;
        try testing.expectEqual(@as(?anyerror, error.Conflict), got);
    }
    try set.a.exec("insert into r values (1); insert into v values (1)");
}

fn immediateBesideOpenWrite() !void {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    var st = try openWrite(&set);
    defer st.deinit();
    try set.b.exec("insert into g values (1)");
    try set.a.beginImmediate();
    try set.a.exec("create table main.x9(x)");
    try finish(&st);
    try set.a.commit();
    try testing.expectEqual(@as(i64, 1), try number(&set.b, "select count(*) from main.sqlite_schema where name = 'x9'"));
}

/// An open write of a TEMP table holds no file of the set. Another handle then
/// creates a table that hides the store's, and what joins the write names it.
fn joinedTempWrite(set: *Set, how: enum { writes, returns, reads }) !?anyerror {
    try set.a.exec("create temp table if not exists scratch(x)");
    const stored = try number(&set.b, "select count(*) from vector_store.v");
    defer set.b.exec("drop table if exists main.v") catch {};
    const got: anyerror!void = got: {
        var st = try set.a.sqlite_db.prepare("insert into temp.scratch values (8), (9) returning x");
        defer st.deinit();
        try testing.expect(try st.step() == .row);
        try set.b.begin();
        try set.b.exec("create table main.v(x); insert into g values (1)");
        try set.b.commit();
        (switch (how) {
            .writes => set.a.exec("insert into v select count(*) from g"),
            .returns => one(&set.a, "insert into v select count(*) from g returning x"),
            .reads => one(&set.a, "select x from v"),
        }) catch |err| break :got err;
        break :got finish(&st);
    };
    const in_store = try number(&set.b, "select count(*) from vector_store.v") - stored;
    const in_main = try number(&set.b, "select count(*) from main.v");
    try testing.expectEqual(@as(i64, 0), in_store);
    try testing.expectEqual(@as(i64, 0), in_main);
    return if (got) null else |err| @as(?anyerror, err);
}

test "#828 what joins an open write of a TEMP table never goes to the wrong file" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    for (0..2) |_| {
        try testing.expectEqual(@as(?anyerror, error.Conflict), try joinedTempWrite(&set, .writes));
        try testing.expectEqual(@as(?anyerror, error.Conflict), try joinedTempWrite(&set, .returns));
        try testing.expectEqual(@as(?anyerror, error.Conflict), try joinedTempWrite(&set, .reads));
        // The next statement uses the tables as they are now.
        try set.a.exec("insert into v values (1)");
    }
}

test "#828 without the comparisons, what joins an open TEMP write goes to the wrong file" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    setMutation("joined-schema-unchecked,schema-gen-unchecked");
    defer setMutation("");
    try testing.expectError(error.TestExpectedEqual, joinedTempWrite(&set, .writes));
}

test "#828 beginImmediate beside an open write commits after another handle's change elsewhere" {
    if (!cwal_set.available) return error.SkipZigTest;
    try immediateBesideOpenWrite();
}

// ---------------------------------------------------------------------------
// When a file is read to compare its schema (#824)
// ---------------------------------------------------------------------------

/// How many files `a` read for its next write and `beginImmediate`.
fn filesRead(set: *Set) !u64 {
    const stats = &set.a.cwal_conn.?.stats;
    const before = stats.pins;
    try set.a.exec("insert into v values (1)");
    try set.a.beginImmediate();
    try set.a.commit();
    return stats.pins - before;
}

test "#824 another handle's rows make no handle read a file for its schema" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    _ = try filesRead(&set);
    for (0..3) |_| {
        try set.b.exec("insert into r values (1); insert into v values (1); insert into g values (1)");
        try testing.expectEqual(@as(u64, 0), try filesRead(&set));
    }
    try set.b.exec("create table vector_store.t2(x)");
    try testing.expect(try filesRead(&set) != 0);
    try testing.expectEqual(@as(u64, 0), try filesRead(&set));
    // Its own change is no news.
    try set.a.exec("create table vector_store.t3(x)");
    try testing.expectEqual(@as(u64, 0), try filesRead(&set));
}

const Look = enum {
    /// A transaction that declared only the store.
    declared,
    /// A query, while one that a transaction left open still reads every
    /// member as it was before the change.
    beside_query,
};

/// `b` gives main a table with the name of one in the store, and `a` then
/// looks at the store only, or as it was. Whether `a`'s next write still
/// finds main's table.
fn findsAfter(look: Look) !bool {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try set.b.exec("create table vector_store.t2(x)");
    _ = try filesRead(&set);
    _ = try number(&set.a, "select count(*) from t2");
    switch (look) {
        .declared => {
            try set.b.exec("create table main.t2(x)");
            try set.a.sqlite_db.beginDeclared(.{ .read = 0, .write = 2 });
            try set.a.exec("insert into vector_store.v values (1)");
            try set.a.commit();
        },
        .beside_query => {
            try set.a.begin();
            var st = try set.a.sqlite_db.prepare("select 1 from r, vector_store.v, graph_store.g union all select 2 union all select 3");
            defer st.deinit();
            try testing.expect(try st.step() == .row);
            try set.a.commit();
            try set.b.exec("create table main.t2(x)");
            _ = try number(&set.a, "select count(*) from t2");
        },
    }
    try set.a.exec("insert into t2 values (1)");
    return try number(&set.b, "select count(*) from main.t2") == 1;
}

test "#824 a handle that looked at some files, or at older ones, looks again" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Look)) |look| {
        errdefer std.debug.print("{t}\n", .{look});
        try testing.expect(try findsAfter(look));
    }
}

test "#824 each part of when a handle looks again is needed" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer cwal.fault.mutate = "";
    for ([_]struct { []const u8, Look }{
        .{ "some-schemas-noted", .declared },
        .{ "old-schemas-noted", .beside_query },
    }) |part| {
        errdefer std.debug.print("{s}\n", .{part[0]});
        cwal.fault.mutate = part[0];
        try testing.expect(!try findsAfter(part[1]));
    }
}

// ---------------------------------------------------------------------------
// Prepared transactions, progress
// ---------------------------------------------------------------------------

test "#546 a prepared schema change counts when it commits, not when it is prepared" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const xid: zova.PreparedXid = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    try set.a.begin();
    _ = try count(&set.a, questions[0]);
    try set.a.exec("insert into r values (1)");
    try set.b.beginPreparable(.{ .writes = &.{.{ .store = .{ .kind = .vector, .name = "default" } }} });
    try set.b.exec("create table vector_store.t2(x unique)");
    _ = try set.b.prepareTransaction(xid);
    // Not visible yet: `a` comes first.
    try set.a.commit();
    try set.a.begin();
    _ = try count(&set.a, questions[0]);
    try set.a.exec("insert into r values (1)");
    _ = try set.b.resolvePrepared(xid, .commit);
    try testing.expectError(error.Conflict, set.a.commit());
    set.a.rollback() catch {};
}

/// Child processes that commit without a pause until they are told to stop,
/// and send a byte for each commit. A test beside them counts commits and
/// changes, not seconds: a slow disk makes it longer, not wrong.
const Writers = struct {
    const enough = 10;
    const limit_s = 300;

    stop_path: [:0]const u8,
    child: [3]test_child.Child = undefined,
    commits: [3]usize = @splat(0),
    len: usize = 0,
    /// The busy timeout of the handle that changes a schema.
    wait_ms: u31 = 1000,

    fn init(set: *Set) !Writers {
        const self: Writers = .{ .stop_path = try set.dir.path("stop") };
        try set.b.setBusyTimeout(self.wait_ms);
        return self;
    }

    fn start(self: *Writers, comptime body: anytype, args: std.meta.ArgsTuple(@TypeOf(body))) !void {
        self.child[self.len] = try cwal_child.spawn(body, args, .{});
        self.len += 1;
    }

    /// Returns when each writer has the set open.
    fn ready(self: *Writers) !void {
        var byte: [1]u8 = undefined;
        for (self.child[0..self.len]) |*child| try child.receive(&byte);
    }

    /// Whether a writer has not made `enough` commits yet.
    fn waiting(self: *Writers) !bool {
        _ = try self.total();
        for (self.commits[0..self.len]) |commits| if (commits < enough) return true;
        return false;
    }

    /// The commits of all writers so far.
    fn total(self: *Writers) !usize {
        var bytes: [4096]u8 = undefined;
        var sum: usize = 0;
        for (self.child[0..self.len], self.commits[0..self.len]) |*child, *commits| {
            if (!child.running()) return error.WriterEnded;
            if (try child.poll(&bytes, 1)) |got| commits.* += got.len;
            sum += commits.*;
        }
        return sum;
    }

    /// Changes a schema beside the writers. False if it failed with `Busy`
    /// although they made `enough` commits while it waited. Null if they made
    /// fewer: then a commit takes long here, and the next change waits longer.
    fn change(self: *Writers, db: *Database, sql: [:0]const u8) !?bool {
        const before = try self.total();
        if (db.exec(sql)) return true else |err| if (err != error.Busy) return err;
        if (try self.total() - before >= enough) return false;
        self.wait_ms *= 2;
        try db.setBusyTimeout(self.wait_ms);
        return null;
    }

    fn stop(self: *Writers) !void {
        (try std.Io.Dir.cwd().createFile(testing.io, self.stop_path, .{})).close(testing.io);
        var bytes: [4096]u8 = undefined;
        for (self.child[0..self.len]) |*child| {
            // Its last commits, up to its end: it waits while the pipe is full.
            while (child.poll(&bytes, 1000)) |_| {} else |_| {}
            try testing.expectEqual(cwal_child.Outcome.finished, try cwal_child.outcome(child));
        }
    }

    fn deinit(self: *Writers) void {
        for (self.child[0..self.len]) |*child| child.kill();
    }

    /// The writer's own side.
    const Turns = struct {
        stop_path: [:0]const u8,
        deadline: std.Io.Clock.Timestamp,
        commits: u32 = 0,

        fn begin(stop_path: [:0]const u8) !Turns {
            try test_child.parent.send("r");
            return .{ .stop_path = stop_path, .deadline = .fromNow(testing.io, .{ .raw = .fromSeconds(limit_s), .clock = .awake }) };
        }

        fn next(self: *Turns) !bool {
            if (std.Io.Dir.cwd().access(testing.io, self.stop_path, .{})) return false else |_| {}
            if (self.deadline.durationFromNow(testing.io).raw.nanoseconds <= 0) return error.NotStopped;
            return true;
        }

        fn committed(self: *Turns) !void {
            self.commits += 1;
            try test_child.parent.send("c");
        }
    };
};

/// Commits to main without a pause.
fn busyWriter(main: [:0]const u8, stop: [:0]const u8) !void {
    var db = try Database.openWithOptions(main, .{ .busy_timeout_ms = 5000 });
    defer db.deinit();
    var turns = try Writers.Turns.begin(stop);
    while (try turns.next()) {
        try db.begin();
        db.exec("insert into r values (4)") catch |err| {
            if (err != error.Conflict and err != error.Busy) return err;
            try db.rollback();
            continue;
        };
        db.commit() catch |err| {
            if (err != error.Conflict) return err;
            db.rollback() catch {};
            continue;
        };
        try turns.committed();
    }
}

/// Child: dies in the commit of a transaction on main and the graph store.
fn dieInPartial(main: [:0]const u8) !void {
    var db = try Database.openWithOptions(main, .{ .busy_timeout_ms = 5000 });
    defer db.deinit();
    try db.begin();
    try db.exec("insert into r values (7); insert into g values (7)");
    cwal_child.setHooks(&.{.{ "CWAL_KILL", "phase2" }});
    try db.commit();
}

test "#546 a COMMIT that a dead commit elsewhere refuses is not repeated in the caller's transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ true, false }) |text| {
        errdefer std.debug.print("#546 commit as text: {}\n", .{text});
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        var dead = try cwal_child.spawn(dieInPartial, .{set.main}, .{ .stderr = .ignore });
        try testing.expectEqual(cwal_child.Outcome.killed, try cwal_child.outcome(&dead));
        try set.a.begin();
        try set.a.exec("create table vector_store.t2(x)");
        // The transaction is gone: a repeated COMMIT would find none.
        try testing.expectError(error.CommitSetBroken, if (text) set.a.exec("commit") else set.a.commit());
        set.a.rollback() catch {};
        try testing.expectEqual(@as(i64, 0), try number(&set.b, "select count(*) from vector_store.sqlite_schema where name = 't2'"));
        // The next transaction settles the dead commit and goes on.
        try set.a.begin();
        try set.a.exec("create table vector_store.t2(x)");
        try set.a.commit();
        try membership.expectHealthy(&set.a);
    }
}

test "#546 schema changes and continuous transactions elsewhere both make progress" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    var writers = try Writers.init(&set);
    defer writers.deinit();
    for (0..2) |_| try writers.start(busyWriter, .{ set.main, writers.stop_path });
    try writers.ready();
    var done: u32 = 0;
    var busy: u32 = 0;
    while ((try writers.waiting() or done < 10) and busy == 0) {
        const through = try writers.change(&set.b, "create table if not exists vector_store.t2(x); drop table vector_store.t2");
        if (through) |yes| if (yes) {
            done += 1;
        } else {
            busy += 1;
        };
        // Not without a pause: the writers must get a turn as well.
        std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    try writers.stop();
    std.debug.print("#546 progress: {d} schema changes, {d} Busy, waits of {d} ms\n", .{ done, busy, writers.wait_ms });
    try testing.expect(done >= 10 and busy == 0);
}

/// Commits to main, the vector or the graph store without a pause.
/// Each commit takes long, and those of two writers a different time, so there
/// is hardly a moment without one.
fn busyElsewhere(main: [:0]const u8, which: [:0]const u8, stop: [:0]const u8) !void {
    const at = std.mem.indexOfScalar(u8, "rvg", which[0]).?;
    const Slow = struct {
        var ms: i64 = 0;
        fn hook(name: []const u8) void {
            if (std.mem.eql(u8, name, "hook")) std.Io.sleep(testing.io, .fromMilliseconds(ms), .awake) catch {};
        }
    };
    Slow.ms = ([_]i64{ 13, 17, 23 })[at];
    cwal.test_delay.point_hook = Slow.hook;
    var db = try Database.openWithOptions(main, .{ .busy_timeout_ms = 5000 });
    defer db.deinit();
    var turns = try Writers.Turns.begin(stop);
    while (try turns.next()) {
        try db.begin();
        const insert = ([_][:0]const u8{ "insert into r values (4)", "insert into v values (4)", "insert into g values (4)" })[at];
        const done = if (db.exec(insert)) db.commit() else |err| err;
        if (done) try turns.committed() else |err| {
            if (err != error.Conflict and err != error.Busy) return err;
            db.rollback() catch {};
        }
    }
    std.debug.print("#546 {s}: {d} commits\n", .{ which, turns.commits });
}

/// How many schema changes of one store got through before one failed with
/// `Busy`, or ten did, beside constant transactions in three other members;
/// and whether one failed.
fn besideOthers() ![2]u32 {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const extra = try set.dir.path("extra.zova");
    try zova.createVectorStore(extra);
    try set.b.bindNamedStore(.vector, "extra", extra);
    var writers = try Writers.init(&set);
    defer writers.deinit();
    for ([_][:0]const u8{ "r", "v", "g" }) |which| try writers.start(busyElsewhere, .{ set.main, which, writers.stop_path });
    try writers.ready();
    var done: u32 = 0;
    var busy: u32 = 0;
    while ((try writers.waiting() or done < 10) and busy == 0) {
        const through = try writers.change(&set.b, if (done % 2 == 0) "create table vector_store_extra.t2(x)" else "drop table vector_store_extra.t2");
        if (through) |yes| if (yes) {
            done += 1;
        } else {
            busy += 1;
        };
        // Whether it got through or gave up, nobody waits any more.
        if (set.b.cwal_conn.?.snap.?.schema_wait != 0) return error.MarkLeft;
        std.Io.sleep(testing.io, .fromMilliseconds(20), .awake) catch {};
    }
    try writers.stop();
    std.debug.print("#546 beside writers elsewhere: {d} schema changes, {d} Busy, waits of {d} ms\n", .{ done, busy, writers.wait_ms });
    return .{ done, busy };
}

test "#546 a schema change gets through beside constant transactions in several other members" {
    if (!cwal_set.available) return error.SkipZigTest;
    const done, const busy = try besideOthers();
    try testing.expect(done >= 10 and busy == 0);
}

/// Two handles commit to main and to the graph store in turn while `b` changes
/// a schema of the vector store: each time that change looks again whether it
/// may go on, the next commit has started and only then the last one ended. So
/// it never finds a moment without one, however fast the machine is, unless
/// the other commits stop for it.
const Relay = struct {
    /// Where a writer stands: with a transaction that has not started its
    /// commit yet, or in the middle of the commit; or it is done.
    const At = enum(u8) { nowhere, ready, committing, refused, failed };
    const limit_ms = 30_000;

    threadlocal var me: ?usize = null;
    var at: [2]std.atomic.Value(At) = undefined;
    var go: [2]std.atomic.Value(bool) = undefined;
    var over: std.atomic.Value(bool) = undefined;
    /// The writer that is in the middle of its commit.
    var current: usize = 0;
    var turns: u32 = 0;
    var broken = false;

    /// What the schema change got, how often a commit took the place of
    /// another one meanwhile, and whether it left its mark.
    const Result = struct { change: ?anyerror, turns: u32, mark_left: bool };

    fn hook(name: []const u8) void {
        if (me) |i| {
            if (std.mem.eql(u8, name, "hook-begin")) stand(i, .ready) else if (std.mem.eql(u8, name, "hook")) stand(i, .committing);
        } else if (std.mem.eql(u8, name, "schema-waits")) next() catch {
            broken = true;
        };
    }

    /// A writer waits here until it is let go.
    fn stand(i: usize, where: At) void {
        at[i].store(where, .release);
        while (!go[i].swap(false, .acq_rel) and !over.load(.acquire)) pause();
    }

    fn pause() void {
        std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    }

    /// Let writer `i` go on from where it stands; where it stops next.
    fn let(i: usize) !At {
        at[i].store(.nowhere, .release);
        go[i].store(true, .release);
        return reached(i);
    }

    fn reached(i: usize) !At {
        const deadline = std.Io.Clock.awake.now(testing.io).addDuration(.fromMilliseconds(limit_ms));
        while (std.Io.Clock.awake.now(testing.io).nanoseconds < deadline.nanoseconds) : (pause()) {
            const where = at[i].load(.acquire);
            if (where == .failed) return error.WriterFailed;
            if (where != .nowhere) return where;
        }
        return error.WriterStuck;
    }

    /// The other writer starts its commit; then this one ends its own.
    fn next() !void {
        const other = 1 - current;
        const started = switch (at[other].load(.acquire)) {
            .ready => try let(other) == .committing,
            else => false,
        };
        if (at[current].load(.acquire) == .committing and try let(current) != .ready) return error.CommitFailed;
        if (!started) return;
        current = other;
        turns += 1;
    }

    /// Commits until one is refused. Once `over`, that is as good as any end.
    fn write(i: usize, db: *Database) void {
        me = i;
        while (!over.load(.acquire)) {
            const insert = ([_][:0]const u8{ "insert into r values (4)", "insert into g values (4)" })[i];
            const done = if (db.begin()) if (db.exec(insert)) db.commit() else |err| err else |err| err;
            done catch |err| {
                db.rollback() catch {};
                at[i].store(if (err == error.Conflict) .refused else .failed, .release);
                return;
            };
        }
    }

    fn run() !Result {
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        var third = try Set.open(set.main);
        defer third.deinit();
        try set.b.setBusyTimeout(2000);
        at = @splat(.init(.nowhere));
        go = @splat(.init(false));
        over = .init(false);
        current = 0;
        turns = 0;
        broken = false;
        cwal.test_delay.point_hook = hook;
        defer cwal.test_delay.point_hook = null;
        var threads: [2]std.Thread = undefined;
        var started: usize = 0;
        defer {
            over.store(true, .release);
            for (threads[0..started]) |thread| thread.join();
        }
        for ([_]*Database{ &set.a, &third }, 0..) |db, i| {
            threads[i] = try std.Thread.spawn(.{}, write, .{ i, db });
            started += 1;
            if (try reached(i) != .ready) return error.CommitFailed;
        }
        if (try let(0) != .committing) return error.CommitFailed;
        const change: ?anyerror = if (set.b.exec("create table vector_store.t2(x)")) null else |err| err;
        if (broken) return error.RelayBroken;
        return .{ .change = change, .turns = turns, .mark_left = set.b.cwal_conn.?.snap.?.schema_wait != 0 };
    }
};

test "#546 a schema change gets through although a new commit starts at each of its tries" {
    if (!cwal_set.available) return error.SkipZigTest;
    const got = try Relay.run();
    try testing.expectEqual(@as(?anyerror, null), got.change);
    // The second commit made it mark that it waits; no third one started.
    try testing.expectEqual(@as(u32, 1), got.turns);
    try testing.expect(!got.mark_left);
}

/// How long a schema change rests in its commit, after another one made a
/// transaction fail: the time between two points of that commit, which does
/// next to nothing else there.
const Rest = struct {
    var began: i96 = 0;
    var rested: i96 = -1;

    fn hook(name: []const u8) void {
        const now = std.Io.Clock.awake.now(testing.io).nanoseconds;
        if (std.mem.eql(u8, name, "hook-begin")) began = now;
        if (std.mem.eql(u8, name, "hook")) rested = now - began;
    }

    /// In milliseconds. At least 50 with the rest, on every machine.
    fn measure() !i96 {
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        try set.a.begin();
        try set.a.exec("insert into r values (1)");
        try set.b.exec("create table vector_store.t2(x)");
        try testing.expectError(error.Conflict, set.a.commit());
        set.a.rollback() catch {};
        try set.b.exec("drop table vector_store.t2");
        const rest = &set.b.cwal_conn.?.snap.?.schema_rest;
        if (rest.* == 0) return error.NoRest;
        // As if no time had passed since, however slow the machine is.
        rest.* = std.math.maxInt(u64);
        rested = -1;
        cwal.test_delay.point_hook = hook;
        defer cwal.test_delay.point_hook = null;
        try set.b.setBusyTimeout(5000);
        try set.b.exec("create table vector_store.t2(x)");
        if (rested < 0) return error.PointNotReached;
        return @divTrunc(rested, std.time.ns_per_ms);
    }
};

test "#546 a schema change rests after another one made a transaction fail" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expect(try Rest.measure() >= 45);
}

/// Transactions of 5 ms on one member, for two seconds; reports how many
/// committed, 255 for more.
fn writeElsewhere(main: [:0]const u8, insert: [:0]const u8) !void {
    var db = try Database.openWithOptions(main, .{ .busy_timeout_ms = 5000 });
    defer db.deinit();
    try test_child.parent.send("r");
    var commits: u8 = 0;
    const deadline = std.Io.Clock.awake.now(testing.io).addDuration(.fromMilliseconds(2000));
    while (std.Io.Clock.awake.now(testing.io).nanoseconds < deadline.nanoseconds) {
        try db.begin();
        const done = if (db.exec(insert)) blk: {
            std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
            break :blk db.commit();
        } else |err| err;
        if (done) commits +|= 1 else |err| {
            if (err != error.Conflict and err != error.Busy) return err;
            db.rollback() catch {};
        }
    }
    try test_child.parent.send(&.{commits});
}

/// Changes the schema of a store of its own without a pause for two seconds;
/// reports how often, 255 for more.
fn changeElsewhere(main: [:0]const u8) !void {
    var db = try Database.openWithOptions(main, .{ .busy_timeout_ms = 5000 });
    defer db.deinit();
    try test_child.parent.send("r");
    var changes: u8 = 0;
    const deadline = std.Io.Clock.awake.now(testing.io).addDuration(.fromMilliseconds(2000));
    while (std.Io.Clock.awake.now(testing.io).nanoseconds < deadline.nanoseconds) : (changes +|= 1) {
        try db.exec(if (changes % 2 == 0) "create table if not exists vector_store_second.t2(x)" else "drop table if exists vector_store_second.t2");
    }
    try test_child.parent.send(&.{changes});
}

/// How many of these the slowest of three writers got through beside one or
/// two other handles that change a schema without a pause, and how many
/// changes the slower one did.
fn besideChanges(two: bool) ![2]u32 {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const extra = try set.dir.path("extra.zova");
    try zova.createVectorStore(extra);
    try set.b.bindNamedStore(.vector, "extra", extra);
    const second = try set.dir.path("second.zova");
    try zova.createVectorStore(second);
    try set.b.bindNamedStore(.vector, "second", second);
    // Changes that wait in turn must not keep a transaction out for good.
    try set.b.setBusyTimeout(5000);
    var writers: [3]test_child.Child = undefined;
    for (&writers, [_][:0]const u8{ "insert into r values (4)", "insert into v values (4)", "insert into g values (4)" }) |*w, insert| {
        w.* = try cwal_child.spawn(writeElsewhere, .{ set.main, insert }, .{});
    }
    var byte: [1]u8 = undefined;
    for (&writers) |*w| try w.receive(&byte);
    var other: test_child.Child = undefined;
    if (two) {
        other = try cwal_child.spawn(changeElsewhere, .{set.main}, .{});
        try other.receive(&byte);
    }
    var changes: u32 = 0;
    while (writers[0].running()) : (changes += 1) {
        try set.b.exec(if (changes % 2 == 0) "create table vector_store_extra.t2(x)" else "drop table vector_store_extra.t2");
    }
    var least: u32 = 255;
    for (&writers) |*w| {
        try w.receive(&byte);
        least = @min(least, byte[0]);
        try testing.expectEqual(cwal_child.Outcome.finished, try cwal_child.outcome(w));
    }
    if (two) {
        try other.receive(&byte);
        changes = @min(changes, byte[0]);
        try testing.expectEqual(cwal_child.Outcome.finished, try cwal_child.outcome(&other));
    }
    std.debug.print("#546 beside schema changes elsewhere: at least {d} commits, {d} changes\n", .{ least, changes });
    return .{ least, changes };
}

test "#546 schema changes without a pause leave transactions on other members their turn" {
    if (!cwal_set.available) return error.SkipZigTest;
    const commits, const changes = try besideChanges(false);
    try testing.expect(commits >= 20 and changes >= 5);
}

test "#546 two handles that change schemas without a pause leave transactions on other members their turn" {
    if (!cwal_set.available) return error.SkipZigTest;
    const commits, const changes = try besideChanges(true);
    try testing.expect(commits >= 20 and changes >= 5);
}

test "#546 a schema change rests for at most half of the time it has left" {
    const ms = std.time.ns_per_ms;
    const until = cwal.Conn.restUntil;
    // The last change refused nobody, or long ago.
    try testing.expectEqual(@as(u64, 0), until(0, 100 * ms, 5000 * ms));
    try testing.expectEqual(@as(u64, 90 * ms), until(90 * ms, 100 * ms, 5000 * ms));
    // Enough time: as long as the others were given.
    try testing.expectEqual(@as(u64, 140 * ms), until(140 * ms, 100 * ms, 5000 * ms));
    // A time from before a restart of the machine.
    try testing.expectEqual(@as(u64, 150 * ms), until(std.math.maxInt(u64), 100 * ms, 5000 * ms));
    // A short busy timeout, and one that is over.
    try testing.expectEqual(@as(u64, 115 * ms), until(140 * ms, 100 * ms, 130 * ms));
    try testing.expectEqual(@as(u64, 100 * ms), until(140 * ms, 100 * ms, 100 * ms));
    try testing.expectEqual(@as(u64, 100 * ms), until(140 * ms, 100 * ms, 90 * ms));
}

/// A schema change that is killed once it has marked that it waits. The first
/// commits it meets may be over before.
fn dieWaiting(main: [:0]const u8) !void {
    var db = try Database.openWithOptions(main, .{ .busy_timeout_ms = 5000 });
    defer db.deinit();
    cwal_child.setHooks(&.{.{ "CWAL_KILL", "schema-wait-marked" }});
    for (0..200) |_| try db.exec("create table vector_store.t2(x); drop table vector_store.t2");
}

/// Whether transactions still fail after the time of the mark that a killed
/// schema change left.
fn deadWaiterStops() !bool {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    var writers = try Writers.init(&set);
    defer writers.deinit();
    for ([_][:0]const u8{ "r", "g" }) |which| try writers.start(busyElsewhere, .{ set.main, which, writers.stop_path });
    try writers.ready();
    var waiter = try cwal_child.spawn(dieWaiting, .{set.main}, .{});
    try testing.expectEqual(cwal_child.Outcome.killed, try cwal_child.outcome(&waiter));
    // Without this a transaction that commits shows nothing.
    if (set.a.cwal_conn.?.snap.?.schema_wait == 0) return error.NoMark;
    try writers.stop();
    std.Io.sleep(testing.io, .fromMilliseconds(150), .awake) catch {};
    try set.a.begin();
    try set.a.exec("insert into r values (1)");
    set.a.commit() catch |err| {
        if (err != error.Conflict) return err;
        set.a.rollback() catch {};
        return true;
    };
    return false;
}

test "#546 the mark of a schema change that died while it waited runs out" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expect(!try deadWaiterStops());
}

test "#546 the mark of a schema change that waits does not outlive the set's last handle" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    // A mark from before a restart of the machine, whose clock starts again.
    set.a.cwal_conn.?.snap.?.schema_wait = std.math.maxInt(u64);
    try set.a.begin();
    try set.a.exec("insert into r values (1)");
    try testing.expectError(error.Conflict, set.a.commit());
    set.a.rollback() catch {};
    set.a.deinit();
    set.b.deinit();
    set.a = try Set.open(set.main);
    set.b = try Set.open(set.main);
    try set.a.begin();
    try set.a.exec("insert into r values (1)");
    try set.a.commit();
}

// ---------------------------------------------------------------------------
// Each part of the rule is needed
// ---------------------------------------------------------------------------

/// Whether the set shows a wrong result, each in the way named.
const Wrong = struct {
    fn answer() !bool {
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        return try wrongAnswers(&set, true) != 0;
    }

    /// A commit beside a schema change that is under way.
    fn besideChange() !bool {
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        try set.a.begin();
        _ = try count(&set.a, questions[0]);
        try set.a.exec("insert into r values (1)");
        Overlap.arm(&set, "hook", Overlap.commitA);
        defer cwal.test_delay.point_hook = null;
        try set.b.exec("create table vector_store.t2(x unique)");
        return try Overlap.done() == null;
    }

    /// A schema change beside a commit that is under way.
    fn duringCommit() !bool {
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        return (try schemaDuringPartial(&set, "hook", Overlap.createInStore)).b == null;
    }

    /// A transaction with a schema change beside one that wrote.
    fn besideWriter() !bool {
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        try set.a.begin();
        try set.a.exec("insert into r values (1)");
        return if (set.b.exec("begin; drop table vector_store.v; commit")) true else |_| false;
    }

    /// `Conflict` because of another handle's TEMP table.
    fn temp() !bool {
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        return askedBeside(&set, questions[0], "begin; create temp table t3(x); insert into v values (1); commit");
    }

    fn join(comptime how: Joined) fn () anyerror!bool {
        return struct {
            fn wrong() !bool {
                var set: Set = undefined;
                try set.init();
                defer set.deinit();
                return try joined(&set, how) == null;
            }
        }.wrong;
    }

    fn starved() !bool {
        const change = (try Relay.run()).change orelse return false;
        return if (change == error.Busy) true else change;
    }

    /// A busy machine can stop the process between the two points for as long
    /// as the rest takes. With the rest no measurement is that short.
    fn unrested() !bool {
        for (0..5) |_| if (try Rest.measure() < 25) return true;
        return false;
    }

    fn wholeRest() !bool {
        return cwal.Conn.restUntil(140, 100, 130) != 115;
    }

    fn markKept() !bool {
        return (try Relay.run()).mark_left;
    }

    fn immediate() !bool {
        return if (immediateBesideOpenWrite()) false else |_| true;
    }

    fn dead(comptime who: Dead.Who, comptime tag: ?[:0]const u8) fn () anyerror!bool {
        return struct {
            fn wrong() !bool {
                return try Dead.sweep(who, tag, true) != 0;
            }
        }.wrong;
    }
};

test "#546 #828 each part of the schema rule is needed" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer setMutation("");
    var missed: usize = 0;
    for ([_]struct { [:0]const u8, *const fn () anyerror!bool }{
        .{ "schema-wait-unmarked", Wrong.starved },
        .{ "schema-unrested", Wrong.unrested },
        .{ "schema-rest-whole", Wrong.wholeRest },
        .{ "schema-wait-kept", Wrong.markKept },
        .{ "schema-wait-forever", deadWaiterStops },
        .{ "schema-gen-unchecked", Wrong.answer },
        .{ "schema-change-unmarked", Wrong.answer },
        .{ "schema-uncounted-owner", Wrong.answer },
        .{ "schema-mark-ignored", Wrong.besideChange },
        .{ "schema-change-unwaited", Wrong.duringCommit },
        .{ "schema-change-partial", Wrong.besideWriter },
        .{ "temp-schema-counted", Wrong.temp },
        .{ "joined-schema-unchecked", Wrong.join(.reads) },
        .{ "join-schema-unchecked", Wrong.join(.immediate) },
        .{ "join-versions-kept", Wrong.immediate },
        .{ "schema-uncounted-death", Wrong.dead(.schema_finished, null) },
        .{ "schema-uncounted-fence", Wrong.dead(.schema_fenced, null) },
        .{ "fence-loses-mark", Wrong.dead(.schema_fenced, null) },
        .{ "partial-fence-ignored", Wrong.dead(.partial, null) },
        .{ "dead-mark-unsettled", Wrong.dead(.partial, null) },
    }) |case| {
        setMutation(case[0]);
        const wrong = case[1]() catch |err| {
            std.debug.print("{s}: {t}\n", .{ case[0], err });
            missed += 1;
            continue;
        };
        if (wrong) continue;
        std.debug.print("{s}: nothing wrong\n", .{case[0]});
        missed += 1;
    }
    try testing.expectEqual(@as(usize, 0), missed);
}

// ---------------------------------------------------------------------------
// Random transactions against a serial order
// ---------------------------------------------------------------------------

/// Three handles run random transactions, step by step in one thread. Each
/// reads and writes the row of some members' `reg`, and asks for or creates
/// and drops their table `opt`. The begin's state must be what every read
/// shows, and what a committed writer read must still be true when it
/// commits: the commits are then a serial order.
const Random = struct {
    const members = 3;
    const names = [members][:0]const u8{ "main", "vector_store", "graph_store" };
    const State = struct { value: [members]i64 = @splat(0), exists: [members]bool = @splat(false) };
    const Mask = struct { value: [members]bool = @splat(false), exists: [members]bool = @splat(false) };

    const Handle = struct {
        db: Database,
        open: bool = false,
        savepoint: bool = false,
        /// At the begin, and with the transaction's own changes.
        base: State = .{},
        own: State = .{},
        read: Mask = .{},
        wrote: Mask = .{},
    };

    const Result = struct { commits: usize = 0, refused: usize = 0, anomalies: usize = 0 };

    fn sql(db: *Database, comptime text: []const u8, args: anytype) !void {
        var buf: [160]u8 = undefined;
        try db.exec(try std.fmt.bufPrintSentinel(&buf, text, args, 0));
    }

    fn step(h: *Handle, model: *State, random: std.Random, next: *i64, result: *Result) !void {
        if (!h.open) {
            const kind = random.uintLessThan(u8, 10);
            h.savepoint = kind < 2;
            if (h.savepoint) try h.db.exec("savepoint outside") else if (kind == 2) try h.db.beginImmediate() else try h.db.begin();
            h.* = .{ .db = h.db, .open = true, .savepoint = h.savepoint, .base = model.*, .own = model.* };
            return;
        }
        const m = random.uintLessThan(usize, members);
        var buf: [96]u8 = undefined;
        switch (random.uintLessThan(u8, 12)) {
            0...3 => {
                const got = try number(&h.db, try std.fmt.bufPrintSentinel(&buf, "select x from {s}.reg", .{names[m]}, 0));
                if (got != h.own.value[m]) return error.WrongRow;
                if (!h.wrote.value[m]) h.read.value[m] = true;
            },
            4...5 => {
                // It names no database, so only the schema rule protects it.
                const got = try number(&h.db, try std.fmt.bufPrintSentinel(&buf, "select count(*) from pragma_index_list('opt', '{s}')", .{names[m]}, 0));
                if ((got != 0) != h.own.exists[m]) return error.WrongSchema;
                if (!h.wrote.exists[m]) h.read.exists[m] = true;
            },
            6...7 => {
                next.* += 1;
                try sql(&h.db, "update {s}.reg set x = {d}", .{ names[m], next.* });
                h.own.value[m] = next.*;
                h.wrote.value[m] = true;
            },
            8 => {
                if (h.own.exists[m]) try sql(&h.db, "drop table {s}.opt", .{names[m]}) else try sql(&h.db, "create table {s}.opt(x unique)", .{names[m]});
                if (!h.wrote.exists[m]) h.read.exists[m] = true;
                h.own.exists[m] = !h.own.exists[m];
                h.wrote.exists[m] = true;
            },
            else => {
                if (h.savepoint) try h.db.exec("release outside") else try h.db.commit();
                h.open = false;
                var writes = false;
                var stale = false;
                for (0..members) |i| {
                    if (h.wrote.value[i] or h.wrote.exists[i]) writes = true;
                    if (h.read.value[i] and model.value[i] != h.base.value[i]) stale = true;
                    if (h.read.exists[i] and model.exists[i] != h.base.exists[i]) stale = true;
                }
                if (!writes) return;
                result.commits += 1;
                if (stale) result.anomalies += 1;
                for (0..members) |i| {
                    if (h.wrote.value[i]) model.value[i] = h.own.value[i];
                    if (h.wrote.exists[i]) model.exists[i] = h.own.exists[i];
                }
            },
        }
    }

    fn run(seed: u64, steps: usize) !Result {
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        for (names) |name| try sql(&set.b, "create table {s}.reg(x); insert into {s}.reg values (0)", .{ name, name });
        var handles: [3]Handle = undefined;
        var opened: usize = 0;
        defer for (handles[0..opened]) |*h| h.db.deinit();
        for (&handles) |*h| {
            h.* = .{ .db = try Database.openWithOptions(set.main, .{ .busy_timeout_ms = 1 }) };
            opened += 1;
        }
        var prng: std.Random.DefaultPrng = .init(seed);
        var model: State = .{};
        var next: i64 = 0;
        var result: Result = .{};
        for (0..steps) |_| {
            const h = &handles[prng.random().uintLessThan(usize, handles.len)];
            step(h, &model, prng.random(), &next, &result) catch |err| {
                if (err != error.Conflict and err != error.Busy) return err;
                result.refused += 1;
                h.db.rollback() catch {};
                h.open = false;
            };
        }
        return result;
    }
};

test "#546 random transactions over some members have a serial order" {
    if (!cwal_set.available) return error.SkipZigTest;
    var total: Random.Result = .{};
    for (1..9) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        const got = try Random.run(seed, 2000);
        try testing.expectEqual(@as(usize, 0), got.anomalies);
        total.commits += got.commits;
        total.refused += got.refused;
    }
    std.debug.print("#546 random: {d} commits, {d} refused\n", .{ total.commits, total.refused });
    try testing.expect(total.commits > 200);
    defer setMutation("");
    for ([_][:0]const u8{ "occ-no-read-validation", "schema-gen-unchecked" }) |mutation| {
        errdefer std.debug.print("{s}\n", .{mutation});
        setMutation(mutation);
        for (1..40) |seed| {
            if ((try Random.run(seed, 2000)).anomalies == 0) continue;
            std.debug.print("#546 {s}: seed {d}\n", .{ mutation, seed });
            break;
        } else return error.TestUnexpectedResult;
    }
}
