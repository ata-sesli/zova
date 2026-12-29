//! A process that dies after it recorded the outcome of a prepared
//! transaction leaves that transaction's hold behind. A write of a handle
//! that is already open releases it and goes on (#833). Built with CWAL's
//! test hooks (build.zig: test-cwal-membership-2).

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal_child = @import("cwal/child.zig");
const membership = @import("database_cwal_membership_tests.zig");
const test_child = @import("test_child.zig");

const testing = std.testing;
const gpa = testing.allocator;
const c = sqlite.c;
const Database = zova.Database;
const Dir = membership.Dir;
const openWaiting = membership.openWaiting;

/// Where a resolver dies, from its durable commit to the release.
const points = [_][]const u8{ "phase2", "resolve-before-unlink", "resolve-unlinked", "resolve-before-release" };
const decisions = [_]zova.PreparedDecision{ .commit, .abort };
const vectors: zova.PreparedMember = .{ .store = .{ .kind = .vector, .name = zova.default_store_name } };
const one: zova.PreparedXid = @splat(0x81);
const two: zova.PreparedXid = @splat(0x82);
const late: zova.PreparedXid = @splat(0x83);

const Set = struct {
    d: Dir,
    main: [:0]const u8,

    fn init(set: *Set) !void {
        set.d = Dir.init();
        errdefer set.d.deinit();
        set.main = try set.d.path("main.zova");
        try membership.createSet(set.main, try set.d.path("store.zova"));
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.exec("create table t(x); create table vector_store.x(a)");
    }

    /// Prepare `xid` over `scope`: a row in each member it writes.
    fn prepare(set: *Set, xid: zova.PreparedXid, scope: zova.PreparableScope) !void {
        var db = try openWaiting(set.main);
        defer db.deinit();
        try prepareOn(&db, xid, scope);
    }

    /// A process resolves `xid` and dies at `point`.
    fn dieResolving(set: *Set, xid: zova.PreparedXid, decision: zova.PreparedDecision, point: []const u8) !void {
        var child = try test_child.spawn(resolve, .{ set.main, xid, decision == .commit }, .{ .env = &.{.{ "CWAL_KILL", point }} });
        try testing.expectEqual(test_child.Result.killed, try child.wait());
    }
};

fn prepareOn(db: *Database, xid: zova.PreparedXid, scope: zova.PreparableScope) !void {
    try db.beginPreparable(scope);
    for (scope.writes) |member| try db.exec(if (member == .main) "insert into t values (100)" else "insert into vector_store.x values (100)");
    _ = try db.prepareTransaction(xid);
}

/// Child.
fn resolve(main: [:0]const u8, xid: zova.PreparedXid, commit: bool) !void {
    var db = try Database.open(main);
    _ = try db.resolvePrepared(xid, if (commit) .commit else .abort);
}

/// Child: opens the set, and does `op` once the parent says so.
fn whenTold(main: [:0]const u8, op: enum { write, forget, forget_power_loss }) !void {
    var db = try openWaiting(main);
    try test_child.parent.send(".");
    var byte: [1]u8 = undefined;
    try test_child.parent.receive(&byte);
    if (op == .write) return db.exec("insert into t values (1)");
    try testing.expect(try db.forgetPrepared(one));
    if (op == .forget_power_loss) cwal.fault.crash();
}

fn holds(db: *Database) usize {
    var n: usize = 0;
    for (db.cwal_conn.?.holdsNow()) |h| n += @intFromBool(h.state != 0);
    return n;
}

fn count(db: *Database, comptime table: []const u8) !i64 {
    var stmt = try db.sqlite_db.prepare("select count(*) from " ++ table);
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

fn preparedCount(db: *Database) !usize {
    const listed = try db.preparedTransactions(gpa);
    defer gpa.free(listed);
    return listed.len;
}

fn inTransaction(db: *Database) bool {
    return c.sqlite3_get_autocommit(db.sqlite_db.handle) == 0;
}

/// The ways to write a member that `one`, decided, still holds.
const Way = enum {
    sql,
    begin,
    sql_begin,
    savepoint,
    begin_immediate,
    sql_begin_immediate,
    returning,
    schema,
    object,
    object_in_transaction,
    key_value,
    vector,
    collection,
    preparable,
    preparable_reads,
    in_open_query,
    from_function,
    vacuum,
    split,
    bind,
    unbind,
    forget,
    replication_off,

    /// Whether it reads one state of the set from before its first write.
    fn beginsFirst(way: Way) bool {
        return switch (way) {
            .begin, .sql_begin, .savepoint, .object_in_transaction, .in_open_query, .from_function => true,
            else => false,
        };
    }

    fn run(way: Way, set: *Set, db: *Database) !void {
        switch (way) {
            .sql => try db.exec("insert into t values (1)"),
            .begin => {
                try db.begin();
                errdefer db.rollback() catch {};
                try db.exec("insert into t values (1)");
                try db.exec("insert into vector_store.x values (1)");
                try db.commit();
            },
            .sql_begin => {
                try db.exec("begin");
                errdefer db.exec("rollback") catch {};
                try db.exec("insert into vector_store.x select x from t; insert into t values (1)");
                try db.exec("commit");
            },
            .savepoint => {
                try db.savepoint("s");
                errdefer db.rollback() catch {};
                try db.exec("insert into t values (1)");
                try db.releaseSavepoint("s");
            },
            .begin_immediate, .sql_begin_immediate => {
                if (way == .begin_immediate) try db.beginImmediate() else try db.exec("begin immediate");
                errdefer db.rollback() catch {};
                try db.exec("insert into t values (1)");
                try db.commit();
            },
            .returning => {
                var stmt = try db.sqlite_db.prepare("insert into t values (1) returning x");
                defer stmt.deinit();
                try testing.expect(try stmt.step() == .row);
                try testing.expectEqual(@as(i64, 1), stmt.columnInt64(0));
                try testing.expect(try stmt.step() == .done);
            },
            .schema => try db.exec("create table n(x); drop table n"),
            .object => _ = try db.putObject("written"),
            .object_in_transaction => {
                try db.begin();
                errdefer db.rollback() catch {};
                _ = try db.putObject("written");
                try db.commit();
            },
            .key_value => try db.kvPut("n", "k", "v"),
            .vector => try db.putVector("v", "b", .{ .f32 = &.{ 3, 4 } }),
            .collection => try db.createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 }),
            .preparable => {
                try prepareOn(db, two, .{ .writes = &.{ .main, vectors } });
                try testing.expect((try db.resolvePrepared(two, .commit)).recorded);
            },
            // The hold of a member that it only reads refuses its prepare.
            .preparable_reads => {
                try prepareOn(db, two, .{ .reads = &.{vectors}, .writes = &.{.main} });
                try testing.expect((try db.resolvePrepared(two, .commit)).recorded);
            },
            .in_open_query => {
                var query = try db.sqlite_db.prepare("select 1 union all select 2");
                defer query.deinit();
                try testing.expect(try query.step() == .row);
                try db.exec("insert into t values (1)");
                try testing.expect(try query.step() == .row);
            },
            .from_function => {
                try addWriter(db);
                try db.exec("select write_t(1)");
            },
            .vacuum => try db.vacuum(),
            .split => {
                _ = try db.splitObjectStore(try set.d.path("objects.zova"));
            },
            .bind => {
                const path = try set.d.path("graph.zova");
                // Left by a bind that was refused.
                zova.createGraphStore(path) catch |err| if (err != error.DestinationExists) return err;
                try db.bindGraphStore(path);
            },
            .unbind => try db.unbindVectorStore(),
            .forget => try testing.expect(try db.forgetPrepared(one)),
            // Reached with the set held alone.
            .replication_off => try db.disableReplication(),
        }
    }
};

/// `write_t(n)`: a function that writes a row to main's t.
fn addWriter(db: *Database) !void {
    const add = struct {
        fn call(ctx: ?*c.sqlite3_context, _: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
            const own: *Database = @ptrCast(@alignCast(c.sqlite3_user_data(ctx).?));
            var buffer: [64]u8 = undefined;
            const sql = std.fmt.bufPrintSentinel(&buffer, "insert into t values ({d})", .{c.sqlite3_value_int64(argv[0])}, 0) catch unreachable;
            own.exec(sql) catch |err| return c.sqlite3_result_error(ctx, @errorName(err), -1);
            c.sqlite3_result_int(ctx, 1);
        }
    };
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_create_function_v2(db.sqlite_db.handle, "write_t", 1, c.SQLITE_UTF8, db, add.call, null, null, null));
}

fn wayCase(way: Way, decision: zova.PreparedDecision, point: []const u8) !void {
    var set: Set = undefined;
    try set.init();
    defer set.d.deinit();
    var db = try openWaiting(set.main);
    defer db.deinit();
    if (way == .replication_off) try db.enableReplication(.{});
    // Open all along, except where the call needs the set alone.
    var beside: ?Database = if (way == .replication_off) null else try openWaiting(set.main);
    defer if (beside) |*handle| handle.deinit();
    try set.prepare(one, .{ .writes = &.{ .main, vectors } });
    try testing.expectError(error.Busy, db.exec("insert into t values (1)"));
    try set.dieResolving(one, decision, point);

    try testing.expectEqual(@as(usize, 1), holds(&db));
    if (way.beginsFirst() and decision == .commit and std.mem.eql(u8, point, "phase2")) {
        // The resolver died in its commit, which is settled only by a write
        // that reads no older state: the next one with no query open.
        const refused: anyerror = if (way == .from_function) error.SqliteError else error.Busy;
        try testing.expectError(refused, way.run(&set, &db));
        try testing.expect(!inTransaction(&db));
        if (way == .in_open_query or way == .from_function) try db.exec("insert into t values (0)");
    }
    try way.run(&set, &db);
    try testing.expectEqual(@as(usize, 0), holds(&db));
    try testing.expectEqual(@as(usize, 0), try preparedCount(&db));
    // Other handles find nothing left to do.
    if (beside) |*handle| {
        try handle.exec("insert into t values (3)");
        try testing.expectEqual(@as(u64, 0), handle.cwal_conn.?.stats.swept);
    }
    var other = try openWaiting(set.main);
    defer other.deinit();
    try other.exec("insert into t values (2)");
    try testing.expectEqual(@as(u64, 0), other.cwal_conn.?.stats.swept);
    const outcome: zova.PreparedOutcome = if (way == .forget) .unknown else if (decision == .commit) .committed else .aborted;
    try testing.expectEqual(outcome, try other.preparedOutcome(one));
    var stmt = try other.sqlite_db.prepare("select count(*) from t where x = 100");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    const again = way == .preparable or way == .preparable_reads;
    try testing.expectEqual(@as(i64, @intFromBool(decision == .commit)) + @intFromBool(again), stmt.columnInt64(0));
    try testing.expect(try stmt.step() == .done);
    try membership.expectHealthy(&other);
}

test "#833: every write of an open handle releases the hold of a decided transaction and goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Way), 0..) |way, i| {
        for (points, 0..) |point, p| for (decisions, 0..) |decision, k| {
            // Every point and decision for a statement, and for what begins
            // before it writes; the others take turns.
            if (way != .sql and way != .object and !way.beginsFirst() and (p + k * 2 + i) % 4 != 0) continue;
            wayCase(way, decision, point) catch |err| {
                std.debug.print("#833: {t}, {t}, killed at {s}: {t}\n", .{ way, decision, point, err });
                return err;
            };
        };
    }
}

test "#833: the hold of an undecided transaction keeps refusing beside a decided one" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.d.deinit();
    var db = try openWaiting(set.main);
    defer db.deinit();
    try set.prepare(one, .{ .writes = &.{.main} });
    try set.prepare(two, .{ .writes = &.{vectors} });
    try set.dieResolving(one, .commit, "resolve-before-release");
    try testing.expectEqual(@as(usize, 2), holds(&db));

    const started = cwal.monotonicNs();
    try testing.expectError(error.Busy, db.exec("insert into vector_store.x values (1)"));
    try testing.expectError(error.Busy, db.putVector("v", "b", .{ .f32 = &.{ 3, 4 } }));
    try testing.expectError(error.Busy, db.forgetPrepared(two));
    try db.begin();
    try testing.expectError(error.Busy, db.exec("insert into vector_store.x values (1)"));
    try testing.expect(inTransaction(&db));
    try testing.expectEqual(@as(usize, 2), holds(&db));
    // Main's hold is the decided one: the transaction goes on.
    try db.exec("insert into t values (1)");
    try db.commit();
    // Declared on both members: still refused.
    try testing.expectError(error.Busy, db.beginImmediate());
    try testing.expectError(error.Busy, db.vacuum());
    try testing.expectError(error.Busy, prepareOn(&db, late, .{ .reads = &.{vectors}, .writes = &.{.main} }));
    try testing.expect(cwal.monotonicNs() - started < 4 * std.time.ns_per_s);

    try testing.expectEqual(@as(usize, 1), holds(&db));
    try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(two));
    try testing.expectEqual(@as(usize, 1), try preparedCount(&db));
    try testing.expect((try db.resolvePrepared(two, .commit)).recorded);
    try testing.expectEqual(@as(i64, 2), try count(&db, "t"));
    try testing.expectEqual(@as(i64, 1), try count(&db, "vector_store.x"));
    try membership.expectHealthy(&db);
}

test "#833: two holds of one member, one of them undecided" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.d.deinit();
    const path = try set.d.path("graph.zova");
    try zova.createGraphStore(path);
    var db = try openWaiting(set.main);
    defer db.deinit();
    try db.bindGraphStore(path);
    try db.exec("create table graph_store.x(a)");
    try set.prepare(one, .{ .reads = &.{.main}, .writes = &.{vectors} });
    try db.beginPreparable(.{ .reads = &.{.main}, .writes = &.{.{ .store = .{ .kind = .graph, .name = zova.default_store_name } }} });
    try db.exec("insert into graph_store.x values (100)");
    _ = try db.prepareTransaction(two);
    try set.dieResolving(one, .abort, "resolve-before-unlink");

    try testing.expectError(error.Busy, db.exec("insert into t values (1)"));
    try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(two));
    try testing.expect((try db.resolvePrepared(two, .abort)).recorded);
    try db.exec("insert into t values (1)");
    try testing.expectEqual(@as(usize, 0), holds(&db));
    try membership.expectHealthy(&db);
}

test "#833: a member the decided transaction only read is released too, wherever its resolver died" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Way{ .sql, .begin, .sql_begin_immediate, .preparable, .vacuum, .in_open_query }) |way| for (points) |point| for (decisions) |decision| {
        errdefer std.debug.print("#833 read member: {t}, {t}, killed at {s}\n", .{ way, decision, point });
        var set: Set = undefined;
        try set.init();
        defer set.d.deinit();
        var db = try openWaiting(set.main);
        defer db.deinit();
        try set.prepare(one, .{ .reads = &.{.main}, .writes = &.{vectors} });
        try set.dieResolving(one, decision, point);
        // Inside a transaction a commit its writer died in is not settled:
        // the next transaction does it.
        if (way == .begin) way.run(&set, &db) catch |err| try testing.expectEqual(error.Busy, err);
        try way.run(&set, &db);
        try testing.expectEqual(@as(usize, 0), holds(&db));
        const written = @intFromBool(way == .preparable or way == .begin);
        try testing.expect(try count(&db, "vector_store.x") >= @as(i64, @intFromBool(decision == .commit)) + written);
        try testing.expectEqual(@as(zova.PreparedOutcome, if (decision == .commit) .committed else .aborted), try db.preparedOutcome(one));
        try membership.expectHealthy(&db);
    };
}

/// A resolver died in its commit on main and the vector store, and `db` writes
/// the graph store, which the transaction only read: that file shows no trace
/// of the dead commit, and until it is settled no reader sees the outcome.
fn writeReadMember(decision: zova.PreparedDecision) !void {
    var set: Set = undefined;
    try initGraph(&set);
    defer set.d.deinit();
    var db = try openWaiting(set.main);
    defer db.deinit();
    try set.prepare(one, .{ .reads = &.{graph}, .writes = &.{ .main, vectors } });
    try set.dieResolving(one, decision, "phase2");
    try db.exec("insert into graph_store.x values (1)");
    try testing.expectEqual(@as(usize, 0), holds(&db));
    try testing.expectEqual(@as(i64, 1), try count(&db, "graph_store.x"));
    const applied: i64 = @intFromBool(decision == .commit);
    try testing.expectEqual(applied, try count(&db, "t"));
    try testing.expectEqual(applied, try count(&db, "vector_store.x"));
    try testing.expectEqual(@as(zova.PreparedOutcome, if (decision == .commit) .committed else .aborted), try db.preparedOutcome(one));
    try membership.expectHealthy(&db);
}

test "#833: a write of a member that the transaction only read settles its resolver's dead commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    try writeReadMember(.commit);
    try writeReadMember(.abort);
    membership.setMutation("prep-dead-decision-kept");
    defer membership.setMutation("");
    try testing.expectError(error.Busy, writeReadMember(.commit));
}

test "#833: a transaction that began before the decision stays Busy; the next one goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.d.deinit();
    var db = try openWaiting(set.main);
    defer db.deinit();
    try set.prepare(one, .{ .writes = &.{.main} });
    try db.begin();
    try testing.expectEqual(@as(i64, 0), try count(&db, "t"));
    try set.dieResolving(one, .commit, "resolve-before-release");
    for (0..2) |_| {
        try testing.expectError(error.Busy, db.exec("insert into t values (1)"));
        try testing.expect(inTransaction(&db));
    }
    try testing.expectEqual(@as(i64, 0), try count(&db, "t"));
    try testing.expectEqual(@as(usize, 1), holds(&db));
    try db.rollback();
    try db.begin();
    try db.exec("insert into t values (1)");
    try db.commit();
    try testing.expectEqual(@as(i64, 2), try count(&db, "t"));
    try testing.expectEqual(@as(usize, 0), holds(&db));
}

/// Child: a bind that dies before it is done.
fn bindAndDie(main: [:0]const u8, store: [:0]const u8) !void {
    var db = try Database.open(main);
    try db.bindGraphStore(store);
}

test "#833: a bind undoes a dead one over the hold of a decided transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.d.deinit();
    const path = try set.d.path("graph.zova");
    try zova.createGraphStore(path);
    var db = try openWaiting(set.main);
    defer db.deinit();
    var child = try test_child.spawn(bindAndDie, .{ set.main, path }, .{ .env = &.{.{ "CWAL_KILL", "bind-attached" }} });
    try testing.expectEqual(test_child.Result.killed, try child.wait());
    try prepareOn(&db, one, .{ .writes = &.{.main} });
    try testing.expectError(error.Busy, db.bindGraphStore(path));
    try testing.expectEqual(@as(usize, 1), holds(&db));
    try set.dieResolving(one, .commit, "resolve-before-release");
    try db.bindGraphStore(path);
    try testing.expectEqual(@as(usize, 0), holds(&db));
    try db.exec("insert into t values (1)");
    try testing.expectEqual(@as(i64, 2), try count(&db, "t"));
    try membership.expectHealthy(&db);
}

const graph: zova.PreparedMember = .{ .store = .{ .kind = .graph, .name = zova.default_store_name } };

/// A set with a graph store too, which has a table x(a).
fn initGraph(set: *Set) !void {
    try set.init();
    errdefer set.d.deinit();
    const path = try set.d.path("graph.zova");
    try zova.createGraphStore(path);
    var db = try openWaiting(set.main);
    defer db.deinit();
    try db.bindGraphStore(path);
    try db.exec("create table graph_store.x(a)");
}

test "#833: a transaction over several files meets a decided hold and an undecided one" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (points) |point| for (decisions) |decision| {
        errdefer std.debug.print("#833 several files: {t}, killed at {s}\n", .{ decision, point });
        var set: Set = undefined;
        try initGraph(&set);
        defer set.d.deinit();
        var db = try openWaiting(set.main);
        defer db.deinit();
        // Its outcome is recorded on main, which `db` does not write.
        try set.prepare(one, .{ .writes = &.{ .main, vectors } });
        try db.beginPreparable(.{ .writes = &.{graph} });
        try db.exec("insert into graph_store.x values (100)");
        _ = try db.prepareTransaction(two);
        try set.dieResolving(one, decision, point);

        try db.begin();
        try testing.expectError(error.Busy, db.exec("insert into graph_store.x values (1)"));
        if (decision == .commit and std.mem.eql(u8, point, "phase2")) {
            // The resolver died in its commit: settled before the next one.
            try testing.expectError(error.Busy, db.exec("insert into vector_store.x values (1)"));
            try testing.expectEqual(@as(usize, 2), holds(&db));
            try db.rollback();
            try db.begin();
        }
        try db.exec("insert into vector_store.x values (1)");
        try testing.expectError(error.Busy, db.exec("insert into graph_store.x values (1)"));
        try testing.expect(inTransaction(&db));
        try testing.expectEqual(@as(usize, 1), holds(&db));
        try db.commit();
        const applied: i64 = @intFromBool(decision == .commit);
        try testing.expectEqual(applied + 1, try count(&db, "vector_store.x"));
        try testing.expectEqual(applied, try count(&db, "t"));
        try testing.expectEqual(@as(i64, 0), try count(&db, "graph_store.x"));
        try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(two));
        try testing.expect((try db.resolvePrepared(two, .commit)).recorded);
        try testing.expectEqual(@as(i64, 1), try count(&db, "graph_store.x"));
        try membership.expectHealthy(&db);
    };
}

test "#833: releasing a hold makes a transaction depend on no other file" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try initGraph(&set);
    defer set.d.deinit();
    var db = try openWaiting(set.main);
    defer db.deinit();
    var other = try openWaiting(set.main);
    defer other.deinit();
    // Each file has recorded an outcome, so a lookup reads all of them.
    for ([_]zova.PreparedMember{ .main, vectors, graph }, [_][:0]const u8{ "insert into t values (1)", "insert into vector_store.x values (1)", "insert into graph_store.x values (1)" }) |member, insert| {
        try db.beginPreparable(.{ .writes = &.{member} });
        try db.exec(insert);
        _ = try db.prepareTransaction(late);
        _ = try db.resolvePrepared(late, .commit);
        if (!std.meta.eql(member, graph)) try testing.expect(try db.forgetPrepared(late));
    }
    try other.beginPreparable(.{ .writes = &.{graph} });
    try other.exec("insert into graph_store.x values (100)");
    _ = try other.prepareTransaction(one);
    try set.dieResolving(one, .commit, "resolve-before-release");

    try db.begin();
    try db.exec("insert into graph_store.x values (2)");
    try testing.expectEqual(@as(usize, 0), holds(&db));
    try other.exec("insert into t values (2)");
    try other.exec("insert into vector_store.x values (2)");
    try db.commit();
    try testing.expectEqual(@as(i64, 3), try count(&db, "graph_store.x"));
    try membership.expectHealthy(&db);
}

test "#833: one statement that writes several files runs once, whichever it is refused on" {
    if (!cwal_set.available) return error.SkipZigTest;
    // The members that `one` and `two` hold: both decided, or only one.
    const cases = [_][2]?zova.PreparedMember{ .{ null, null }, .{ .main, null }, .{ vectors, null }, .{ graph, null }, .{ vectors, graph }, .{ .main, graph } };
    for (cases) |members| {
        errdefer std.debug.print("#833 one statement: {any}\n", .{members});
        var set: Set = undefined;
        try initGraph(&set);
        defer set.d.deinit();
        var db = try openWaiting(set.main);
        defer db.deinit();
        var calls: usize = 0;
        const counting = struct {
            fn call(ctx: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
                const n: *usize = @ptrCast(@alignCast(c.sqlite3_user_data(ctx).?));
                n.* += 1;
                c.sqlite3_result_int64(ctx, @intCast(n.*));
            }
        };
        try testing.expectEqual(c.SQLITE_OK, c.sqlite3_create_function_v2(db.sqlite_db.handle, "counted", 0, c.SQLITE_UTF8 | c.SQLITE_INNOCUOUS, &calls, counting.call, null, null, null));
        try db.exec("create temp trigger spread after insert on main.t begin insert into vector_store.x values (counted()); insert into graph_store.x values (counted()); end");
        for (members, [_]zova.PreparedXid{ one, two }) |held, xid| if (held) |member| {
            var other = try openWaiting(set.main);
            defer other.deinit();
            try other.beginPreparable(.{ .writes = &.{member} });
            try other.exec(if (member == .main) "delete from t" else if (std.meta.eql(member, graph)) "delete from graph_store.x" else "delete from vector_store.x");
            _ = try other.prepareTransaction(xid);
        };
        for (members, [_]zova.PreparedXid{ one, two }) |held, xid| if (held != null) try set.dieResolving(xid, .commit, "resolve-before-release");

        try db.begin();
        try db.exec("insert into t values (counted())");
        try testing.expectEqual(@as(usize, 3), calls);
        try db.commit();
        try testing.expectEqual(@as(usize, 0), holds(&db));
        try testing.expectEqual(@as(i64, 1), try count(&db, "t"));
        try testing.expectEqual(@as(i64, 1), try count(&db, "vector_store.x"));
        try testing.expectEqual(@as(i64, 1), try count(&db, "graph_store.x"));
        try membership.expectHealthy(&db);
    }
}

test "#833: a statement that a decided hold refused notifies once" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |in_transaction| {
        errdefer std.debug.print("#833 notifies: in a transaction: {}\n", .{in_transaction});
        var set: Set = undefined;
        try initGraph(&set);
        defer set.d.deinit();
        var db = try openWaiting(set.main);
        defer db.deinit();
        var other = try openWaiting(set.main);
        defer other.deinit();
        var sub = try db.listen("messages");
        defer sub.deinit();
        try db.exec("create temp trigger spread after insert on main.t begin insert into graph_store.x values (zova_notify('messages', 'p')); end");
        try other.beginPreparable(.{ .writes = &.{graph} });
        try other.exec("delete from graph_store.x");
        _ = try other.prepareTransaction(one);
        try set.dieResolving(one, .commit, "resolve-before-release");

        if (in_transaction) try db.begin();
        // Outside one, a statement writes one file.
        try db.exec(if (in_transaction) "insert into t values (1)" else "insert into graph_store.x values (zova_notify('messages', 'p'))");
        if (in_transaction) try db.commit();
        try testing.expectEqual(@as(usize, 0), holds(&db));
        try testing.expectEqual(@as(i64, 1), try count(&db, "graph_store.x"));
        var note = (try sub.tryReceive(gpa)) orelse return error.NoNotification;
        note.deinit(gpa);
        try testing.expect(try sub.tryReceive(gpa) == null);
    }
}

test "#833: a refused statement leaves no reservation behind" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try initGraph(&set);
    defer set.d.deinit();
    var db = try openWaiting(set.main);
    defer db.deinit();
    var other = try openWaiting(set.main);
    defer other.deinit();
    try db.exec("create temp trigger spread after insert on main.t begin insert into graph_store.x values (new.x); end");
    try other.beginPreparable(.{ .writes = &.{graph} });
    try other.exec("insert into graph_store.x values (100)");
    _ = try other.prepareTransaction(two);
    try testing.expectError(error.Busy, db.exec("insert into t values (1)"));
    try testing.expect(!inTransaction(&db));
    try other.exec("insert into t values (2)");
    try testing.expectEqual(@as(i64, 1), try count(&db, "t"));
    try testing.expectEqual(@as(usize, 1), holds(&db));
}

test "#833: a source of replication releases the hold as its resolver would have" {
    if (!cwal_set.available) return error.SkipZigTest;
    const ways = [_]Way{ .sql, .begin, .returning, .object, .preparable, .preparable_reads, .forget };
    for (ways, 0..) |way, i| for (points, 0..) |point, p| {
        const decision = decisions[(i + p) % 2];
        errdefer std.debug.print("#833 replicated: {t}, {t}, killed at {s}\n", .{ way, decision, point });
        var set: Set = undefined;
        try set.init();
        defer set.d.deinit();
        {
            var db = try openWaiting(set.main);
            defer db.deinit();
            try db.enableReplication(.{});
        }
        var db = try openWaiting(set.main);
        defer db.deinit();
        try set.prepare(one, .{ .writes = &.{ .main, vectors } });
        try set.dieResolving(one, decision, point);
        try way.run(&set, &db);
        try testing.expectEqual(@as(usize, 0), holds(&db));
        try testing.expectEqual(@as(usize, 0), try preparedCount(&db));
        const outcome: zova.PreparedOutcome = if (way == .forget) .unknown else if (decision == .commit) .committed else .aborted;
        try testing.expectEqual(outcome, try db.preparedOutcome(one));
        // The file is renamed, not deleted, until a cut without the hold is
        // durable.
        var buffer: [1100]u8 = undefined;
        const retired = try cwal.Conn.retiredSidecarPath(&buffer, db.cwal_conn.?.paths[0], &one);
        try testing.expect(cwal.os.exists(retired));
        try testing.expect(db.cwal_conn.?.resolve_token == null or way == .preparable or way == .preparable_reads);
        try membership.expectHealthy(&db);
    };
}

test "#833: a handle that dies while it releases the hold leaves the next one the rest" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "resolve-unlinked", "sweep-before-release" }) |point| {
        errdefer std.debug.print("#833 the releaser dies at {s}\n", .{point});
        var set: Set = undefined;
        try set.init();
        defer set.d.deinit();
        var db = try openWaiting(set.main);
        defer db.deinit();
        try set.prepare(one, .{ .writes = &.{.main} });
        var child = try test_child.spawn(whenTold, .{ set.main, .write }, .{ .env = &.{.{ "CWAL_KILL", point }} });
        var byte: [1]u8 = undefined;
        try child.receive(&byte);
        try set.dieResolving(one, .commit, "resolve-before-unlink");
        try child.send(".");
        try testing.expectEqual(test_child.Result.killed, try child.wait());
        try testing.expectEqual(@as(usize, 1), holds(&db));
        try db.exec("insert into t values (1)");
        try testing.expectEqual(@as(usize, 0), holds(&db));
        try testing.expectEqual(@as(i64, 2), try count(&db, "t"));
        try testing.expectEqual(zova.PreparedOutcome.committed, try db.preparedOutcome(one));
        try membership.expectHealthy(&db);
    }
}

/// A process forgets `one`, whose resolver died, and ends between the release
/// and the forget, or right after it: its hold does not come back.
fn forgetEnds(mutation: []const u8, forgotten: bool, power_loss: bool, seed: usize) !void {
    var set: Set = undefined;
    try set.init();
    defer set.d.deinit();
    var number: [8]u8 = undefined;
    const env = [_][2][]const u8{
        .{ "CWAL_MUTATE", mutation },
        .{ "CWAL_KILL", if (forgotten) "never" else "forget-released" },
        .{ "CWAL_SEED", try std.fmt.bufPrint(&number, "{d}", .{seed}) },
        .{ "CWAL_POWERLOSS", "1" },
    };
    try set.prepare(one, .{ .writes = &.{ .main, vectors } });
    // The only handle while the resolver dies: a power loss ends all of them.
    var child = try test_child.spawn(whenTold, .{ set.main, .forget_power_loss }, .{ .env = env[0..if (power_loss) 4 else 3] });
    var byte: [1]u8 = undefined;
    try child.receive(&byte);
    try set.dieResolving(one, .commit, "resolve-before-unlink");
    try child.send(".");
    try testing.expectEqual(test_child.Result.killed, try child.wait());

    var db = try openWaiting(set.main);
    defer db.deinit();
    try testing.expectEqual(@as(usize, 0), try preparedCount(&db));
    try testing.expectEqual(@as(zova.PreparedOutcome, if (forgotten) .unknown else .committed), try db.preparedOutcome(one));
    try testing.expectEqual(@as(i64, 1), try count(&db, "t"));
    try testing.expectEqual(@as(i64, 1), try count(&db, "vector_store.x"));
    try testing.expectEqual(!forgotten, try db.forgetPrepared(one));
    try db.exec("insert into t values (1)");
    try membership.expectHealthy(&db);
}

test "#833: a crash or a power loss at a forget brings no hold back" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |forgotten| for ([_]bool{ false, true }) |power_loss| for (0..if (power_loss) 6 else 1) |seed| {
        errdefer std.debug.print("#833 forget: forgotten {}, power loss {}, seed {d}\n", .{ forgotten, power_loss, seed });
        try forgetEnds("", forgotten, power_loss, seed);
    };
    // An unsynced removal does come back, with no outcome recorded.
    for (0..6) |seed| forgetEnds("prep-unlink-unsynced", true, true, seed) catch return;
    return error.MutationNotCaught;
}

test "#833: a read-only handle leaves the hold of a decided transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.d.deinit();
    try set.prepare(one, .{ .writes = &.{.main} });
    var reader = try Database.openWithOptions(set.main, .{ .read_only = true });
    defer reader.deinit();
    try set.dieResolving(one, .commit, "resolve-before-unlink");
    try testing.expectEqual(@as(i64, 1), try count(&reader, "t"));
    try testing.expectError(error.ReadOnly, reader.exec("insert into t values (1)"));
    try testing.expectError(error.ReadOnly, reader.forgetPrepared(one));
    try testing.expectEqual(@as(usize, 1), holds(&reader));
    try testing.expectEqual(@as(usize, 1), try preparedCount(&reader));
    try testing.expectEqual(@as(u64, 0), reader.cwal_conn.?.stats.swept);
}

test "#833: a write inside another write releases the hold for the next one" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |function| {
        var set: Set = undefined;
        try set.init();
        defer set.d.deinit();
        var db = try openWaiting(set.main);
        defer db.deinit();
        try addWriter(&db);
        try set.prepare(one, .{ .writes = &.{.main} });
        try set.dieResolving(one, .commit, "resolve-before-release");
        if (function) {
            // The function runs once per statement, never twice.
            try testing.expectError(error.SqliteError, db.exec("insert into vector_store.x values (write_t(1))"));
            try db.exec("insert into vector_store.x values (write_t(1))");
        } else {
            var open = try db.sqlite_db.prepare("insert into vector_store.x values (1), (2) returning a");
            defer open.deinit();
            try testing.expect(try open.step() == .row);
            try testing.expectError(error.Busy, db.exec("insert into t values (1)"));
            try open.reset();
            try db.exec("insert into t values (1)");
        }
        try testing.expectEqual(@as(i64, 2), try count(&db, "t"));
        try testing.expectEqual(@as(usize, 0), holds(&db));
        try membership.expectHealthy(&db);
    }
}

/// Child: resolve `one`, and wait at `point` until the parent has written.
fn resolveSlowly(main: [:0]const u8, point: []const u8) !void {
    var db = try openWaiting(main);
    defer db.deinit();
    slow_point = point;
    cwal.test_delay.point_hook = waitAt;
    const resolved = try db.resolvePrepared(one, .commit);
    cwal.test_delay.point_hook = null;
    try testing.expectEqual(zova.PreparedOutcome.committed, resolved.outcome);
    try testing.expect(resolved.recorded);
}

var slow_point: []const u8 = "";

fn waitAt(name: []const u8) void {
    if (!std.mem.eql(u8, name, slow_point)) return;
    slow_point = "";
    test_child.parent.send(".") catch test_child.exit(3);
    var byte: [1]u8 = undefined;
    test_child.parent.receive(&byte) catch test_child.exit(4);
}

test "#833: a resolver that is only slow finishes, and leaves the next hold alone" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "resolve-before-unlink", "resolve-unlinked", "resolve-before-release" }) |point| {
        var set: Set = undefined;
        try set.init();
        defer set.d.deinit();
        var db = try openWaiting(set.main);
        defer db.deinit();
        try set.prepare(one, .{ .writes = &.{.main} });
        var child = try test_child.spawn(resolveSlowly, .{ set.main, point }, .{});
        var byte: [1]u8 = undefined;
        try child.receive(&byte);
        try db.exec("insert into t values (1)");
        // It takes the place of the released hold.
        try prepareOn(&db, two, .{ .writes = &.{.main} });
        try child.send(".");
        try testing.expectEqual(test_child.Result{ .exited = 0 }, try child.wait());
        try testing.expectEqual(@as(usize, 1), holds(&db));
        try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(two));
        try testing.expectError(error.Busy, db.exec("insert into t values (1)"));
        try testing.expect((try db.resolvePrepared(two, .commit)).recorded);
        try testing.expectEqual(@as(i64, 3), try count(&db, "t"));
        try testing.expectEqual(@as(usize, 0), try preparedCount(&db));
        try membership.expectHealthy(&db);
    }
}

/// How the prepared transaction of `ownPrepareCase` ends.
const Resolver = enum { itself, other, new };

/// `db` prepares with a query of `from` open, and calls `way` while it still
/// is. The prepared transaction stays as it was (#858).
fn ownPrepareCase(way: Way, scope: zova.PreparableScope, from: [:0]const u8, decision: zova.PreparedDecision, resolver: Resolver) !void {
    var set: Set = undefined;
    try set.init();
    defer set.d.deinit();
    var db = try Database.openWithOptions(set.main, .{ .busy_timeout_ms = 100 });
    defer db.deinit();
    if (way == .replication_off) try db.enableReplication(.{});
    try db.exec("create table p(x); insert into p values (1), (2), (3); insert into t values (7), (8)");
    try db.exec("create table vector_store.p(x); insert into vector_store.p values (1), (2), (3); insert into vector_store.x values (7)");
    var other = try openWaiting(set.main);
    defer other.deinit();
    {
        try db.beginPreparable(scope);
        var query = try db.sqlite_db.prepare(from);
        defer query.deinit();
        try testing.expect(try query.step() == .row);
        for (scope.writes) |member| try db.exec(if (member == .main) "insert into t values (100)" else "insert into vector_store.x values (100)");
        _ = try db.prepareTransaction(one);
        if (way.run(&set, &db)) |_| return error.RanBesidePrepare else |err| switch (way) {
            // As before #833's fix: the hold refuses it.
            .begin_immediate, .sql_begin_immediate => try testing.expectEqual(error.Busy, err),
            // `Conflict` where the query already reads what the hold is on.
            .vacuum => try testing.expect(err == error.Busy or err == error.Conflict),
            else => {},
        }
        db.rollback() catch {};
        try testing.expectEqual(zova.PreparedOutcome.unknown, try db.recordedPreparedOutcome(one));
        try testing.expectEqual(@as(usize, 1), holds(&db));
        try testing.expectEqual(zova.PreparedOutcome.prepared, try other.preparedOutcome(one));
    }
    try testing.expectEqual(@as(usize, 1), try preparedCount(&db));
    try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(one));
    const outcome: zova.PreparedOutcome = if (decision == .commit) .committed else .aborted;
    var new = try openWaiting(set.main);
    defer new.deinit();
    const resolution = try switch (resolver) {
        .itself => &db,
        .other => &other,
        .new => &new,
    }.resolvePrepared(one, decision);
    try testing.expectEqual(outcome, resolution.outcome);
    try testing.expect(resolution.recorded);
    for ([_]*Database{ &db, &other, &new }) |handle| {
        try testing.expectEqual(outcome, try handle.preparedOutcome(one));
        try testing.expectEqual(@as(usize, 0), holds(handle));
        const kept = try count(handle, "t where x = 100") + try count(handle, "vector_store.x where a = 100");
        try testing.expectEqual(if (decision == .commit) @as(i64, @intCast(scope.writes.len)) else 0, kept);
    }
    try db.exec("insert into t values (3); insert into vector_store.x values (3)");
    try membership.expectHealthy(&new);
}

test "#858: a prepared transaction outlives every call of its handle beside a query left open" {
    if (!cwal_set.available) return error.SkipZigTest;
    const scopes = [_]zova.PreparableScope{
        .{ .writes = &.{.main} },
        .{ .writes = &.{vectors} },
        .{ .writes = &.{ .main, vectors } },
        .{ .writes = &.{vectors}, .reads = &.{.main} },
    };
    for (scopes, 0..) |scope, s| {
        for (std.enums.values(Way), 0..) |way, i| {
            // A query may read only what the transaction declared.
            const from: [:0]const u8 = switch (s) {
                0 => if (i % 2 == 0) "select x from p" else "select x from t",
                1 => if (i % 2 == 0) "select x from vector_store.p" else "select a from vector_store.x",
                else => if (i % 2 == 0) "select x from p" else "select x from vector_store.p",
            };
            const decision = decisions[(i / 2 + s) % 2];
            const resolver = std.enums.values(Resolver)[(i + s) % 3];
            ownPrepareCase(way, scope, from, decision, resolver) catch |err| {
                std.debug.print("#858: {t}, scope {d}, {s}, {t} by {t}: {t}\n", .{ way, s, from, decision, resolver, err });
                return err;
            };
        }
    }
}

test "#858: the same with no store bound" {
    if (!cwal_set.available) return error.SkipZigTest;
    const calls = [_]struct { [:0]const u8, anyerror }{
        .{ "begin immediate", error.Busy },
        .{ "vacuum", error.Conflict },
        .{ "insert into t values (1)", error.Conflict },
    };
    for (calls) |call| for (decisions) |decision| {
        var d = Dir.init();
        defer d.deinit();
        const main = try d.path("main.zova");
        var db = try Database.create(main);
        defer db.deinit();
        try db.exec("create table t(x); create table p(x); insert into p values (1), (2), (3)");
        {
            try db.beginPreparable(.{ .writes = &.{.main} });
            var query = try db.sqlite_db.prepare("select x from p");
            defer query.deinit();
            try testing.expect(try query.step() == .row);
            try db.exec("insert into t values (100)");
            _ = try db.prepareTransaction(one);
            try testing.expectError(call[1], db.exec(call[0]));
            try testing.expectError(error.Busy, db.beginImmediate());
            try testing.expectEqual(zova.PreparedOutcome.unknown, try db.recordedPreparedOutcome(one));
            try testing.expectEqual(@as(usize, 1), holds(&db));
        }
        const resolution = try db.resolvePrepared(one, decision);
        try testing.expectEqual(@as(zova.PreparedOutcome, if (decision == .commit) .committed else .aborted), resolution.outcome);
        try testing.expect(resolution.recorded);
        var other = try openWaiting(main);
        defer other.deinit();
        for ([_]*Database{ &db, &other }) |handle| try testing.expectEqual(@as(i64, @intFromBool(decision == .commit)), try count(handle, "t"));
        try membership.expectHealthy(&other);
    };
}

// `remintHistory` and `enableReplication` look at every outstanding prepare,
// and only with the set alone, which the matrix above never is.
test "#858: a new history keeps the handle's own prepared transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Shape = struct { zova.PreparableScope, [:0]const u8 };
    const shapes = [_]Shape{
        .{ .{ .writes = &.{ .main, vectors } }, "select x from p" },
        .{ .{ .writes = &.{ .main, vectors } }, "select x from vector_store.p" },
        .{ .{ .writes = &.{vectors}, .reads = &.{.main} }, "select x from p" },
        .{ .{ .writes = &.{.main}, .reads = &.{vectors} }, "select x from vector_store.p" },
        .{ .{ .writes = &.{.main} }, "select x from p" },
    };
    for ([_]bool{ true, false }) |remint| for (shapes, 0..) |shape, i| for (decisions) |decision| {
        errdefer std.debug.print("^ re-mint {}, shape {d}, {t}\n", .{ remint, i, decision });
        const scope, const from = shape;
        var set: Set = undefined;
        try set.init();
        defer set.d.deinit();
        var db = try Database.openWithOptions(set.main, .{ .busy_timeout_ms = 100 });
        defer db.deinit();
        try db.exec("create table p(x); insert into p values (1), (2), (3)");
        try db.exec("create table vector_store.p(x); insert into vector_store.p values (1), (2), (3)");
        if (remint) try db.enableReplication(.{});
        {
            try db.beginPreparable(scope);
            var query = try db.sqlite_db.prepare(from);
            defer query.deinit();
            try testing.expect(try query.step() == .row);
            for (scope.writes) |member| try db.exec(if (member == .main) "insert into t values (100)" else "insert into vector_store.x values (100)");
            _ = try db.prepareTransaction(one);
            const again: anyerror = if (remint) error.Busy else error.Misuse;
            try testing.expectError(again, if (remint) db.remintHistory() else db.enableReplication(.{}));
            try testing.expectEqual(@as(usize, 1), holds(&db));
        }
        try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(one));
        if (remint) {
            // A transaction that does not match is still told apart.
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const file = try cwal.Conn.sidecarPath(&buffer, set.main, &one, false);
            const away = try set.d.path("away");
            const cwd = std.Io.Dir.cwd();
            try cwd.rename(file, cwd, away, testing.io);
            try testing.expectError(error.PreparedMemberChanged, db.remintHistory());
            try cwd.rename(away, cwd, file, testing.io);
        }
        // The same call works once the query has ended.
        try if (remint) db.remintHistory() else db.enableReplication(.{});
        try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(one));
        const resolution = try db.resolvePrepared(one, decision);
        try testing.expectEqual(@as(zova.PreparedOutcome, if (decision == .commit) .committed else .aborted), resolution.outcome);
        try testing.expect(resolution.recorded);
        const kept = try count(&db, "t where x = 100") + try count(&db, "vector_store.x where a = 100");
        try testing.expectEqual(if (decision == .commit) @as(i64, @intCast(scope.writes.len)) else 0, kept);
        try membership.expectHealthy(&db);
    };
}

/// Child: prepares with a query open, is refused, and dies.
fn dieBesideOwnPrepare(main: [:0]const u8) !void {
    var db = try openWaiting(main);
    try db.beginPreparable(.{ .writes = &.{ .main, vectors } });
    var query = try db.sqlite_db.prepare("select x from t");
    try testing.expect(try query.step() == .row);
    try db.exec("insert into t values (100); insert into vector_store.x values (100)");
    _ = try db.prepareTransaction(one);
    try testing.expectError(error.Busy, db.beginImmediate());
    cwal.fault.crash();
}

test "#858: a process that dies beside its own prepared transaction leaves it to be resolved" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (decisions) |decision| {
        var set: Set = undefined;
        try set.init();
        defer set.d.deinit();
        var db = try openWaiting(set.main);
        defer db.deinit();
        try db.exec("insert into t values (7), (8)");
        var child = try test_child.spawn(dieBesideOwnPrepare, .{set.main}, .{});
        try testing.expectEqual(test_child.Result.killed, try child.wait());
        try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(one));
        try testing.expect((try db.resolvePrepared(one, decision)).recorded);
        try testing.expectEqual(@as(i64, @intFromBool(decision == .commit)), try count(&db, "vector_store.x where a = 100"));
        try testing.expectEqual(@as(i64, @intFromBool(decision == .commit)), try count(&db, "t where x = 100"));
        try membership.expectHealthy(&db);
    }
}

/// The names in the directory of `d` that belong to a copy.
fn copyFiles(d: *Dir) !usize {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, std.fs.path.dirname(try d.path("copy.zova")).?, .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(testing.io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "copy")) n += 1;
    }
    return n;
}

/// The rows of the prepared transaction that a copy holds.
fn copied(path: [:0]const u8, stores: Stores) !i64 {
    var db = try Database.open(path);
    defer db.deinit();
    try membership.expectHealthy(&db);
    return rows(&db, stores);
}

fn rows(db: *Database, stores: Stores) !i64 {
    const vector = if (stores == .named) try (try membership.vectorsOf(db, "extra")).hasVector("v", "new") else try db.hasVector("v", "new");
    return try count(db, "t where x = 100") + @intFromBool(vector);
}

const Stores = enum { none, default, named };

const Copy = enum {
    backup,
    compact,

    fn run(copy: Copy, db: *Database, path: [:0]const u8, store_files: bool) !void {
        switch (copy) {
            .backup => try db.backupTo(path, .{ .store_files = store_files }),
            .compact => try db.compactTo(path, .{ .store_files = store_files }),
        }
    }
};

/// Which queries are open at the copy: the one from before the prepare, a
/// second one that began beside it, or that one alone.
const Beside = enum { older, both, younger };

fn copyCase(copy: Copy, stores: Stores, from_store: bool, beside: Beside, store_files: bool, decided_first: bool, decision: zova.PreparedDecision) !void {
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    if (stores == .default) try membership.createSet(main, try d.path("store.zova")) else {
        var db = try Database.create(main);
        defer db.deinit();
        if (stores == .named) {
            const extra = try d.path("extra.zova");
            try zova.createVectorStore(extra);
            try db.bindNamedStore(.vector, "extra", extra);
            const view = try membership.vectorsOf(&db, "extra");
            try view.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
            try view.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
        } else try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    }
    var db = try Database.openWithOptions(main, .{ .busy_timeout_ms = 100 });
    defer db.deinit();
    try db.exec("create table t(x); create table p(x); insert into p values (1), (2), (3)");
    var other = try openWaiting(main);
    defer other.deinit();
    const store: zova.PreparedMember = .{ .store = .{ .kind = .vector, .name = if (stores == .named) "extra" else zova.default_store_name } };
    const written: i64 = 2;
    // `compactTo` into one file takes main's write lock for a pragma, which
    // the hold of the transaction refuses until it is resolved.
    const needs_main = copy == .compact and (stores == .none or (stores == .default and !store_files));
    {
        try db.beginPreparable(.{ .writes = if (stores != .none) &.{ .main, store } else &.{.main} });
        var sql_buffer: [128]u8 = undefined;
        const from = if (from_store) try std.fmt.bufPrintSentinel(&sql_buffer, "select rowid from {s}._zova_vectors", .{try storeSchema(&db)}, 0) else "select x from p";
        var older: ?sqlite.Statement = try db.sqlite_db.prepare(from);
        defer if (older) |*q| q.deinit();
        try testing.expect(try older.?.step() == .row);
        try db.exec("insert into t values (100)");
        if (stores == .named) try (try membership.vectorsOf(&db, "extra")).putVector("v", "new", .{ .f32 = &.{ 9, 9 } }) else try db.putVector("v", "new", .{ .f32 = &.{ 9, 9 } });
        _ = try db.prepareTransaction(one);
        var younger: ?sqlite.Statement = if (beside == .older) null else try db.sqlite_db.prepare("select x from p");
        defer if (younger) |*q| q.deinit();
        if (younger) |*q| try testing.expect(try q.step() == .row);
        if (beside == .younger) {
            older.?.deinit();
            older = null;
        }
        // The queries still read the set as prepared, whatever is decided.
        if (decided_first) _ = try other.resolvePrepared(one, decision);
        for (0..2) |_| {
            try testing.expectError(error.Busy, copy.run(&db, try d.path("copy.zova"), store_files));
            try testing.expectEqual(0, try copyFiles(&d));
        }
        // Another handle copies what is committed.
        const committed: i64 = if (decided_first and decision == .commit) written else 0;
        const others = try d.path("others.zova");
        if (needs_main and !decided_first) {
            try testing.expectError(error.Busy, copy.run(&other, others, store_files));
        } else {
            try copy.run(&other, others, store_files);
            try testing.expectEqual(committed, try copied(others, stores));
        }
    }
    if (!decided_first) {
        const undecided = try d.path("copy.zova");
        if (needs_main) {
            try testing.expectError(error.Busy, copy.run(&db, undecided, store_files));
            try testing.expectEqual(0, try copyFiles(&d));
        } else {
            try copy.run(&db, undecided, store_files);
            try testing.expectEqual(0, try copied(undecided, stores));
        }
        try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(one));
        _ = try db.resolvePrepared(one, decision);
    }
    const last = try d.path("last.zova");
    try copy.run(&db, last, store_files);
    try testing.expectEqual(if (decision == .commit) written else 0, try copied(last, stores));
}

/// The schema name of the set's only store.
fn storeSchema(db: *Database) ![]const u8 {
    for (db.stores) |maybe| if (maybe) |store| return store.schema.sqliteName();
    return error.TestUnexpectedResult;
}

fn everyCopy(copy: Copy) !void {
    for (std.enums.values(Stores)) |stores| for ([_]bool{ false, true }) |from_store| {
        if (stores == .none and from_store) continue;
        for (std.enums.values(Beside)) |beside| for ([_]bool{ false, true }) |store_files| for ([_]bool{ false, true }) |decided_first| for (decisions) |decision| {
            errdefer std.debug.print("^ {t}, stores {t}, query of a store {}, {t}, store files {}, decided first {}, {t}\n", .{ copy, stores, from_store, beside, store_files, decided_first, decision });
            try copyCase(copy, stores, from_store, beside, store_files, decided_first, decision);
        };
    };
}

test "#868: a backup never takes rows of a prepared transaction that is not decided" {
    if (!cwal_set.available) return error.SkipZigTest;
    try everyCopy(.backup);
}

test "#868: a compacted copy never takes rows of a prepared transaction that is not decided" {
    if (!cwal_set.available) return error.SkipZigTest;
    try everyCopy(.compact);
}

test "#868: a restore reads only what is committed, and a migration refuses the set" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    try membership.createSet(main, try d.path("store.zova"));
    var db = try openWaiting(main);
    defer db.deinit();
    try db.exec("create table t(x); insert into t values (1), (2), (3)");
    try db.beginPreparable(.{ .writes = &.{ .main, vectors } });
    var query = try db.sqlite_db.prepare("select x from t");
    defer query.deinit();
    try testing.expect(try query.step() == .row);
    try db.exec("insert into t values (100)");
    try db.putVector("v", "new", .{ .f32 = &.{ 9, 9 } });
    _ = try db.prepareTransaction(one);
    var younger = try db.sqlite_db.prepare("select x from t");
    defer younger.deinit();
    try testing.expect(try younger.step() == .row);
    // The handle that prepared sees its rows, as long as the query is open.
    try testing.expectEqual(2, try rows(&db, .default));

    for ([_]bool{ false, true }) |store_files| {
        const path = try d.path(if (store_files) "files.zova" else "inline.zova");
        try zova.restoreBackup(main, path, .{ .store_files = store_files });
        try testing.expectEqual(0, try copied(path, .default));
    }
    var memory = try zova.restoreBackupToMemory(main, .{});
    defer memory.deinit();
    try testing.expectEqual(0, try rows(&memory, .default));
    try testing.expectError(error.NoMigrationPath, zova.migrateDatabase(main, try d.path("copy.zova"), .{}));
    try testing.expectEqual(0, try copyFiles(&d));
}

test "#868: mutation copy-own-prepare" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal.fault.mutate = "copy-own-prepare";
    defer cwal.fault.mutate = "";
    try testing.expect(std.meta.isError(copyCase(.backup, .none, false, .both, false, false, .abort)));
    try testing.expect(std.meta.isError(copyCase(.compact, .default, false, .younger, true, false, .abort)));
}

test "#868: a copy beside a query fails with Conflict for another handle's commit, as before" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.d.deinit();
    var db = try openWaiting(set.main);
    defer db.deinit();
    var other = try openWaiting(set.main);
    defer other.deinit();
    const copy = try set.d.path("copy.zova");
    for (std.enums.values(Copy)) |way| try conflictCase(way, &set, &db, &other, copy);
}

fn conflictCase(way: Copy, set: *Set, db: *Database, other: *Database, copy: [:0]const u8) !void {
    try db.exec("delete from t; insert into t values (1), (2), (3)");
    // A query left open by a transaction that has ended, without a prepare.
    {
        try db.begin();
        var query = try db.sqlite_db.prepare("select x from t");
        defer query.deinit();
        try testing.expect(try query.step() == .row);
        try db.commit();
        try other.exec("insert into t values (4)");
        try testing.expectError(error.Conflict, way.run(db, copy, true));
        try testing.expectEqual(0, try copyFiles(&set.d));
    }
    // A transaction that is already lost, also after an earlier prepare.
    const xid = if (way == .backup) one else two;
    try prepareOn(db, xid, .{ .writes = &.{.main} });
    _ = try other.resolvePrepared(xid, .commit);
    try db.begin();
    _ = try count(db, "t");
    try other.exec("insert into t values (5)");
    try testing.expectError(error.Conflict, db.exec("insert into t values (6)"));
    try testing.expectError(error.Conflict, way.run(db, copy, true));
    try testing.expectEqual(0, try copyFiles(&set.d));
    try db.rollback();
    // The query of this prepare has ended: nothing stops the copy.
    const last = try set.d.path(if (way == .backup) "last-backup.zova" else "last-compact.zova");
    try way.run(db, last, true);
    var made = try Database.open(last);
    defer made.deinit();
    try testing.expectEqual(6, try count(&made, "t"));
}

test "#849: an outcome lookup that ends the transaction fails what follows until the rollback" {
    if (!cwal_set.available) return error.SkipZigTest;
    var ended: usize = 0;
    for ([_][]const u8{ "read-db", "read-wal" }) |tag| for ([_]bool{ false, true }) |sticky| {
        var at: usize = 1;
        while (true) : (at += 1) {
            errdefer std.debug.print("^ {s} sticky {} point {d}\n", .{ tag, sticky, at });
            var set: Set = undefined;
            try set.init();
            defer set.d.deinit();
            var db = try openWaiting(set.main);
            defer db.deinit();
            var other = try openWaiting(set.main);
            defer other.deinit();
            try set.prepare(one, .{ .writes = &.{vectors} });
            try set.dieResolving(one, .commit, "resolve-before-release");
            try db.begin();
            try db.exec("insert into t values (1)");
            cwal.fault.fail_seen = 0;
            cwal.fault.fail_at = at;
            cwal.fault.fail_sticky = sticky;
            cwal.fault.fail_tag = tag;
            const result: anyerror!void = db.exec("insert into vector_store.x values (1)");
            cwal.fault.fail_tag = null;
            cwal.fault.fail_at = 0;
            cwal.fault.fail_sticky = false;
            const points_seen = cwal.fault.fail_seen;
            if (!inTransaction(&db)) {
                ended += 1;
                try testing.expect(std.meta.isError(result));
                const conn = db.cwal_conn.?;
                try testing.expectEqual(0, conn.r_ex | conn.r_sh);
                try testing.expectError(error.Conflict, db.exec("insert into t values (2)"));
                try testing.expectError(error.Conflict, db.commit());
                try other.exec("insert into t values (3)");
                try other.exec("insert into vector_store.x values (3)");
                try testing.expectEqual(1, try count(&other, "t"));
            }
            try db.rollback();
            try db.exec("insert into vector_store.x values (4)");
            if (at > points_seen) break;
        }
    };
    try testing.expect(ended != 0);
}

// -- A member declared as a write and never written (#884) --------------------

/// How `one` declared the member that it did not write.
const Declared = enum { write, read };

/// `one`, undecided: it wrote the vector store, or main if `held` is the
/// vector store, and read `held`.
fn prepareUnwritten(db: *Database, held: zova.PreparedMember, declared: Declared) !void {
    const written: zova.PreparedMember = if (held == .main) vectors else .main;
    try db.beginPreparable(switch (declared) {
        .write => .{ .writes = &.{ held, written } },
        .read => .{ .reads = &.{held}, .writes = &.{written} },
    });
    try testing.expectEqual(@as(i64, 0), if (held == .main) try count(db, "t") else try count(db, "vector_store.x"));
    try db.exec(if (held == .main) "insert into vector_store.x values (100)" else "insert into t values (100)");
    _ = try db.prepareTransaction(one);
}

/// The ways to write `held` that the issue names. Each reads the member that
/// `one` wrote, which goes on.
const Skew = enum { begin, sql_begin, statement, returning, begin_immediate, preparable };

fn skew(db: *Database, held: zova.PreparedMember, way: Skew) !void {
    const read = if (held == .main) "select count(*) from vector_store.x" else "select count(*) from t";
    const write = if (held == .main) "insert into t select count(*) from vector_store.x" else "insert into vector_store.x select count(*) from t";
    switch (way) {
        .statement => return db.exec(write),
        .returning => {
            var stmt = try db.sqlite_db.prepare(if (held == .main) "insert into t values (1) returning x" else "insert into vector_store.x values (1) returning a");
            defer stmt.deinit();
            while (try stmt.step() == .row) {}
            return;
        },
        .begin => try db.begin(),
        .sql_begin => try db.exec("begin"),
        .begin_immediate => try db.beginImmediate(),
        .preparable => try db.beginPreparable(.{ .writes = &.{held} }),
    }
    errdefer db.rollback() catch {};
    if (way != .preparable) try db.exec(read);
    try db.exec(if (held == .main) "insert into t values (1)" else "insert into vector_store.x values (1)");
    try db.commit();
}

const Where = enum { other_handle, own_handle, reopened, without_page };

fn skewCase(held: zova.PreparedMember, declared: Declared, where: Where, way: Skew, decision: zova.PreparedDecision) !void {
    var set: Set = undefined;
    try set.init();
    defer set.d.deinit();
    var a: ?Database = try openWaiting(set.main);
    defer if (a) |*db| db.deinit();
    var b: ?Database = if (where == .other_handle) try openWaiting(set.main) else null;
    defer if (b) |*db| db.deinit();
    try prepareUnwritten(&a.?, held, declared);
    if (where == .reopened or where == .without_page) {
        a.?.deinit();
        a = null;
        if (where == .without_page) {
            // Only the prepare's file is left to say what it holds.
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            try cwal.os.unlink(try std.fmt.bufPrintSentinel(&buffer, "{s}-cwal-snap", .{set.main}, 0));
        }
        b = try openWaiting(set.main);
    }
    const db = if (b) |*handle| handle else &a.?;
    try testing.expectError(error.Busy, skew(db, held, way));
    try testing.expect(!inTransaction(db));
    try testing.expectEqual(@as(i64, 0), try count(db, "t"));
    try testing.expectEqual(@as(i64, 0), try count(db, "vector_store.x"));
    try testing.expectEqual(@as(usize, 1), holds(db));
    try testing.expect((try db.resolvePrepared(one, decision)).recorded);
    try testing.expectEqual(@as(usize, 0), holds(db));
    // The hold went with the decision.
    try skew(db, held, way);
    const applied: i64 = @intFromBool(decision == .commit);
    try testing.expectEqual(if (held == .main) 1 else applied, try count(db, "t"));
    try testing.expectEqual(if (held == .main) applied else 1, try count(db, "vector_store.x"));
    try membership.expectHealthy(db);
}

/// How many of the cases of a member declared as `declared` end otherwise.
fn skewCases(declared: Declared, loud: bool) !usize {
    var wrong: usize = 0;
    for ([_]zova.PreparedMember{ .main, vectors }) |held| for (std.enums.values(Skew)) |way| for (std.enums.values(Where)) |where| for (decisions) |decision| {
        // A handle opened later resolves as the others do.
        if (where != .other_handle and decision == .abort and way != .begin) continue;
        skewCase(held, declared, where, way, decision) catch |err| {
            if (loud) std.debug.print("#884: {s} unwritten, declared as a {t}, {t}, {t}, {t}: {t}\n", .{ @tagName(held), declared, way, where, decision, err });
            wrong += 1;
        };
    };
    return wrong;
}

test "#884: a member that a prepared transaction declared as a write and did not write is held" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 0), try skewCases(.write, true));
    try testing.expectEqual(@as(usize, 0), try skewCases(.read, true));
    // `begin_immediate` reserves the written member too, so it was refused.
    membership.setMutation("prep-unwritten-free");
    defer membership.setMutation("");
    try testing.expectEqual(@as(usize, 56), try skewCases(.write, false));
}

/// Child: writes main, which a transaction prepared in another process holds.
fn writeHeld(main: [:0]const u8) !void {
    var db = try openWaiting(main);
    defer db.deinit();
    for (std.enums.values(Skew)) |way| try testing.expectError(error.Busy, skew(&db, .main, way));
}

test "#884: another process gets Busy for the unwritten member" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.d.deinit();
    var db = try openWaiting(set.main);
    defer db.deinit();
    try prepareUnwritten(&db, .main, .write);
    var child = try test_child.spawn(writeHeld, .{set.main}, .{});
    try testing.expectEqual(test_child.Result{ .exited = 0 }, try child.wait());
}

/// Child: dies at a point of its prepare.
fn dieUnwritten(main: [:0]const u8, declared: Declared) !void {
    var db = try openWaiting(main);
    try prepareUnwritten(&db, .main, declared);
}

/// A process died at `point` of its prepare, after its vote or not.
fn deadPrepare(declared: Declared, alone: bool, point: []const u8, voted: bool) !void {
    var set: Set = undefined;
    try set.init();
    defer set.d.deinit();
    var db: ?Database = if (alone) null else try openWaiting(set.main);
    defer if (db) |*handle| handle.deinit();
    var child = try test_child.spawn(dieUnwritten, .{ set.main, declared }, .{ .env = &.{.{ "CWAL_KILL", point }} });
    try testing.expectEqual(test_child.Result.killed, try child.wait());
    if (alone) db = try openWaiting(set.main);
    // Before anything else looks at the dead prepare.
    if (db.?.exec("insert into t values (1)")) |_| try testing.expect(!voted) else |err| {
        try testing.expect(voted);
        try testing.expectEqual(error.Busy, err);
        try testing.expectEqual(@as(i64, 0), try count(&db.?, "t"));
        try testing.expectError(error.Busy, skew(&db.?, .main, .begin));
        try testing.expectEqual(zova.PreparedOutcome.prepared, try db.?.preparedOutcome(one));
        try testing.expect((try db.?.resolvePrepared(one, .commit)).recorded);
    }
    try skew(&db.?, .main, .begin);
    try testing.expectEqual(@as(i64, if (voted) 1 else 2), try count(&db.?, "t"));
    try testing.expectEqual(@as(i64, @intFromBool(voted)), try count(&db.?, "vector_store.x"));
    try testing.expectEqual(@as(zova.PreparedOutcome, if (voted) .committed else .unknown), try db.?.preparedOutcome(one));
    try testing.expectEqual(@as(usize, 0), holds(&db.?));
    try membership.expectHealthy(&db.?);
}

test "#884: a prepare that died holds its unwritten member exactly if its vote stands" {
    if (!cwal_set.available) return error.SkipZigTest;
    var wrong: usize = 0;
    for ([_]Declared{ .write, .read }) |declared| for ([_]bool{ false, true }) |alone| for ([_][]const u8{ "hook", "phase2", "prep-before-rename", "prep-sidecar-durable", "prep-before-rollback", "prep-before-install" }, 0..) |point, i| {
        deadPrepare(declared, alone, point, i >= 3) catch |err| {
            std.debug.print("#884: declared as a {t}, killed at {s}, no other handle: {}: {t}\n", .{ declared, point, alone, err });
            wrong += 1;
        };
    };
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "#884: two prepared transactions that share an unwritten member" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Declared{ .write, .read }) |declared| {
        var set: Set = undefined;
        try initGraph(&set);
        defer set.d.deinit();
        var a = try openWaiting(set.main);
        defer a.deinit();
        var b = try openWaiting(set.main);
        defer b.deinit();
        try prepareUnwritten(&a, .main, declared);
        // As a write: the second one is refused as it begins.
        try testing.expectError(error.Busy, b.beginPreparable(.{ .writes = &.{ .main, graph } }));
        try testing.expect(!inTransaction(&b));
        // As a read: both hold it, and either is decided first.
        try b.beginPreparable(.{ .reads = &.{.main}, .writes = &.{graph} });
        try b.exec("insert into graph_store.x select count(*) from t");
        _ = try b.prepareTransaction(two);
        try testing.expectEqual(@as(usize, 2), holds(&a));
        try testing.expectError(error.Busy, b.beginPreparable(.{ .writes = &.{vectors} }));
        try testing.expect((try b.resolvePrepared(if (declared == .write) one else two, .commit)).recorded);
        try testing.expectError(error.Busy, skew(&b, .main, .begin));
        try testing.expect((try a.resolvePrepared(if (declared == .write) two else one, .commit)).recorded);
        try skew(&b, .main, .begin);
        try testing.expectEqual(@as(usize, 0), holds(&a));
        try membership.expectHealthy(&a);
    }
}

test "#884: a prepare whose unwritten member another prepared transaction holds" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try initGraph(&set);
    defer set.d.deinit();
    var a = try openWaiting(set.main);
    defer a.deinit();
    var b = try openWaiting(set.main);
    defer b.deinit();
    // `a` wrote main: as a read `b`'s prepare is a no vote, as a write its
    // begin is refused, before it reads what may change.
    try prepareOn(&a, one, .{ .writes = &.{.main} });
    try b.beginPreparable(.{ .reads = &.{.main}, .writes = &.{graph} });
    try b.exec("insert into graph_store.x values (1)");
    try testing.expectError(error.Busy, b.prepareTransaction(two));
    try testing.expect(!inTransaction(&b));
    try testing.expectError(error.Busy, b.beginPreparable(.{ .writes = &.{ .main, graph } }));
    try testing.expectEqual(@as(usize, 1), holds(&b));
}

/// What a call that writes main says beside `one`, which did not write it.
fn undecidedWay(way: Way, declared: Declared, answer: *anyerror) !void {
    var set: Set = undefined;
    try set.init();
    defer set.d.deinit();
    var db = try openWaiting(set.main);
    defer db.deinit();
    if (way == .replication_off) try db.enableReplication(.{});
    try prepareUnwritten(&db, .main, declared);
    answer.* = if (way.run(&set, &db)) error.WentOn else |err| err;
    try testing.expect(!inTransaction(&db));
    if (answer.* != error.WentOn) try testing.expectEqual(@as(usize, 1), holds(&db));
    // Nothing of it stays: the transaction commits, and the call goes on.
    try testing.expect((try db.resolvePrepared(one, .commit)).recorded);
    if (way != .forget and answer.* != error.WentOn) try way.run(&set, &db);
    try testing.expectEqual(@as(usize, 0), holds(&db));
    try membership.expectHealthy(&db);
}

test "#884: every call that writes main answers as beside a declared read" {
    if (!cwal_set.available) return error.SkipZigTest;
    var wrong: usize = 0;
    for (std.enums.values(Way)) |way| {
        var answers: [2]anyerror = undefined;
        for (&answers, [_]Declared{ .write, .read }) |*answer, declared| undecidedWay(way, declared, answer) catch |err| {
            std.debug.print("#884: {t}, declared as a {t}: {t}\n", .{ way, declared, err });
            return err;
        };
        const want: anyerror = if (way == .from_function) error.SqliteError else error.Busy;
        if (answers[0] == want and answers[1] == want) continue;
        std.debug.print("#884: {t}: {t}, and beside a declared read {t}\n", .{ way, answers[0], answers[1] });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

/// Calls on the whole set, beside `one`.
const SetCall = enum { backup, compact, checkpoint, unbind_held, history_on, history_remint, history_off, relocate_held, drop_held };

/// What `call` says beside `one`, which wrote the vector store. It declared
/// `held` as `declared` and did not write it.
fn setCall(call: SetCall, held: zova.PreparedMember, declared: Declared, answer: *anyerror) !void {
    var set: Set = undefined;
    try initGraph(&set);
    defer set.d.deinit();
    var db: ?Database = try openWaiting(set.main);
    defer if (db) |*handle| handle.deinit();
    if (call == .history_remint or call == .history_off) try db.?.enableReplication(.{});
    try db.?.beginPreparable(switch (declared) {
        .write => .{ .writes = &.{ held, vectors } },
        .read => .{ .reads = &.{held}, .writes = &.{vectors} },
    });
    try db.?.exec("insert into vector_store.x values (100)");
    _ = try db.?.prepareTransaction(one);
    const result: anyerror!void = switch (call) {
        .backup => db.?.backupTo(try set.d.path("copy.zova"), .{ .store_files = true }),
        .compact => db.?.compactTo(try set.d.path("copy.zova"), .{ .store_files = true }),
        .checkpoint => if (db.?.checkpoint(.truncate)) |_| {} else |err| err,
        .unbind_held => db.?.unbindGraphStore(),
        .history_on => db.?.enableReplication(.{}),
        .history_remint => db.?.remintHistory(),
        .history_off => db.?.disableReplication(),
        .relocate_held, .drop_held => gone: {
            db.?.deinit();
            db = null;
            const io = testing.io;
            const from = try set.d.path("graph.zova");
            const to = try set.d.path("moved.zova");
            for ([_][]const u8{ "", "-wal", "-zwal" }) |ending| {
                var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
                std.Io.Dir.cwd().rename(try std.fmt.bufPrint(&buffers[0], "{s}{s}", .{ from, ending }), std.Io.Dir.cwd(), try std.fmt.bufPrint(&buffers[1], "{s}{s}", .{ to, ending }), io) catch |err| if (err != error.FileNotFound) return err;
            }
            if (call == .relocate_held) {
                break :gone if (Database.relocateStores(set.main, &.{.{ .kind = .graph, .path = to }}, .{})) |_| {} else |err| err;
            }
            var dropped = Database.dropLostStores(gpa, set.main, &.{.{ .kind = .graph }}, .{ .confirm_data_loss = true }) catch |err| break :gone err;
            dropped.deinit(gpa);
        },
    };
    answer.* = if (result) |_| error.WentOn else |err| err;
}

test "#884: every call on the set answers as beside a declared read" {
    if (!cwal_set.available) return error.SkipZigTest;
    var wrong: usize = 0;
    for ([_]zova.PreparedMember{ .main, graph }) |held| for (std.enums.values(SetCall)) |call| {
        var answers: [3]anyerror = undefined;
        for (&answers, [_]Declared{ .write, .read, .write }, 0..) |*answer, declared, i| {
            if (i == 2) membership.setMutation("prep-unwritten-free");
            defer membership.setMutation("");
            setCall(call, held, declared, answer) catch |err| {
                std.debug.print("#884: {t}, {t} unwritten, declared as a {t}: {t}\n", .{ call, held, declared, err });
                return err;
            };
        }
        // Only a write to main changed, by a call that needs the set alone.
        const changed = held == .main and (call == .relocate_held or call == .drop_held);
        const want: anyerror = if (changed) error.Busy else answers[2];
        if (answers[0] == want and answers[1] == want and (answers[2] == error.WentOn or !changed)) continue;
        std.debug.print("#884: {t}, {t} unwritten: {t}; as a declared read {t}; before {t}\n", .{ call, held, answers[0], answers[1], answers[2] });
        wrong += 1;
    };
    try testing.expectEqual(@as(usize, 0), wrong);
}

/// Child: a declared transaction that commits as any other, and dies there.
fn commitUnwritten(main: [:0]const u8) !void {
    var db = try openWaiting(main);
    try db.beginPreparable(.{ .writes = &.{ .main, vectors } });
    try testing.expectEqual(@as(i64, 0), try count(&db, "t"));
    try db.exec("insert into vector_store.x values (100)");
    try db.commit();
}

test "#884: a declared transaction that died in an ordinary commit holds nothing, and shows whole" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "hook", "phase2", "closed" }, [_]i64{ 0, 1, 1 }) |point, committed| {
        errdefer std.debug.print("#884: killed at {s}\n", .{point});
        var set: Set = undefined;
        try set.init();
        defer set.d.deinit();
        var db = try openWaiting(set.main);
        defer db.deinit();
        var reader = try openWaiting(set.main);
        defer reader.deinit();
        var child = try test_child.spawn(commitUnwritten, .{set.main}, .{ .env = &.{.{ "CWAL_KILL", point }} });
        try testing.expectEqual(test_child.Result.killed, try child.wait());
        try db.exec("insert into t values (1)");
        // Whoever sees this row sees the dead transaction, which did not.
        try reader.begin();
        try testing.expectEqual(@as(i64, 1), try count(&reader, "t"));
        try testing.expectEqual(committed, try count(&reader, "vector_store.x"));
        try reader.commit();
        try db.exec("insert into vector_store.x values (2)");
        try testing.expectEqual(committed + 1, try count(&reader, "vector_store.x"));
        try membership.expectHealthy(&db);
    }
}

test "#884: a prepare from before the fix opens and resolves as it did, and its unwritten member stays free" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]zova.PreparedMember{ .main, vectors }) |held| for (decisions) |decision| {
        errdefer std.debug.print("#884: old record, {t} unwritten, {t}\n", .{ held, decision });
        var set: Set = undefined;
        try set.init();
        defer set.d.deinit();
        {
            // The record that such a version leaves.
            membership.setMutation("prep-unwritten-free");
            defer membership.setMutation("");
            var old = try openWaiting(set.main);
            defer old.deinit();
            try prepareUnwritten(&old, held, .write);
        }
        var db = try openWaiting(set.main);
        defer db.deinit();
        var sc = (try cwal.Conn.readSidecar(set.main, &one)).?;
        defer sc.deinit();
        try testing.expectEqual(@as(u32, 0), sc.rmask);
        try testing.expectEqual(@as(usize, 1), holds(&db));
        try testing.expectError(error.Busy, db.exec(if (held == .main) "insert into vector_store.x values (1)" else "insert into t values (1)"));
        try skew(&db, held, .begin);
        try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(one));
        try testing.expect((try db.resolvePrepared(one, decision)).recorded);
        const applied: i64 = @intFromBool(decision == .commit);
        try testing.expectEqual(if (held == .main) 1 else applied, try count(&db, "t"));
        try testing.expectEqual(if (held == .main) applied else 1, try count(&db, "vector_store.x"));
        try testing.expectEqual(@as(usize, 0), holds(&db));
        try membership.expectHealthy(&db);
    };
}
