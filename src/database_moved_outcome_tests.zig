//! The recorded outcome of a prepared transaction is a row in the lowest file
//! that it wrote. A store that moves to another database takes no answer with
//! it: the old database keeps it in main (#928), and the new one forgets it
//! and never takes it for a transaction of its own (#927). Built with CWAL's
//! test hooks (build.zig: test-cwal-membership).

const std = @import("std");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const test_child = @import("test_child.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Database = zova.Database;
const Dir = membership.Dir;
const openWaiting = membership.openWaiting;
const setMutation = membership.setMutation;
const default = zova.default_store_name;

const xid: zova.PreparedXid = @splat(0x27);
const other_xid: zova.PreparedXid = @splat(0x28);
const vectors: zova.PreparedMember = .{ .store = .{ .kind = .vector, .name = default } };
const decisions = [_]zova.PreparedDecision{ .commit, .abort };

fn outcomeOf(decision: zova.PreparedDecision) zova.PreparedOutcome {
    return if (decision == .commit) .committed else .aborted;
}

fn otherDecision(decision: zova.PreparedDecision) zova.PreparedDecision {
    return if (decision == .commit) .abort else .commit;
}

/// Database `a`, whose store at `moved` changes its database, and `b`, with a
/// store of its own.
const Pair = struct {
    d: Dir,
    a: [:0]const u8,
    b: [:0]const u8,
    moved: [:0]const u8,

    fn init(p: *Pair) !void {
        p.d = Dir.init();
        errdefer p.d.deinit();
        p.a = try p.d.path("a.zova");
        p.b = try p.d.path("b.zova");
        p.moved = try p.d.path("moved.zova");
        try membership.createSet(p.a, p.moved);
        try membership.createSet(p.b, try p.d.path("own.zova"));
        for ([_][:0]const u8{ p.a, p.b }) |path| {
            var db = try Database.open(path);
            defer db.deinit();
            try db.exec("create table t(x); create table vector_store.x(a)");
        }
    }
};

/// Prepare `id`, writing only the store.
fn prepare(db: *Database, id: zova.PreparedXid) !void {
    try db.beginPreparable(.{ .writes = &.{vectors} });
    try db.exec("insert into vector_store.x values (100)");
    _ = try db.prepareTransaction(id);
}

/// `id`, prepared on `path`'s store and decided there.
fn decide(path: [:0]const u8, id: zova.PreparedXid, decision: zova.PreparedDecision) !void {
    var db = try openWaiting(path);
    defer db.deinit();
    try decideHere(&db, id, decision);
}

fn decideHere(db: *Database, id: zova.PreparedXid, decision: zova.PreparedDecision) !void {
    try prepare(db, id);
    try testing.expect((try db.resolvePrepared(id, decision)).recorded);
}

fn count(db: *Database, comptime from: []const u8) !i64 {
    var stmt = try db.sqlite_db.prepare("select count(*) from " ++ from);
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

fn unbind(path: [:0]const u8) !void {
    var db = try openWaiting(path);
    defer db.deinit();
    try db.unbindVectorStore();
}

fn bindMoved(path: [:0]const u8, moved: [:0]const u8) !void {
    var db = try openWaiting(path);
    defer db.deinit();
    try db.bindNamedStore(.vector, "moved", moved);
}

/// What `b` does between the bind and its own decision.
const Between = enum { nothing, write_held, reopen, forget };

/// Both databases prepare one id; `a` is decided and gives its store to `b`,
/// which is not. `foreign`: the store comes with its records, as one does that
/// an earlier alpha bound.
fn movedBefore(decision: zova.PreparedDecision, between: Between, foreign: bool, mutation: [:0]const u8) !void {
    errdefer std.debug.print("^ {t}, {t}, foreign {}, without {s}\n", .{ decision, between, foreign, mutation });
    var with_foreign: [64]u8 = undefined;
    setMutation(mutation);
    defer setMutation("");
    var p: Pair = undefined;
    try p.init();
    defer p.d.deinit();
    try decide(p.a, xid, otherDecision(decision));
    try decide(p.a, other_xid, .commit);
    var b = try openWaiting(p.b);
    defer b.deinit();
    try prepare(&b, xid);
    try unbind(p.a);
    if (foreign) setMutation(try std.fmt.bufPrintSentinel(&with_foreign, "bind-keeps-outcomes,{s}", .{mutation}, 0));
    try b.bindNamedStore(.vector, "moved", p.moved);
    setMutation(mutation);
    // Of a transaction that `b` never had.
    try testing.expectEqual(if (foreign) zova.PreparedOutcome.committed else .unknown, try b.preparedOutcome(other_xid));

    try testing.expectEqual(.prepared, try b.preparedOutcome(xid));
    try testing.expectEqual(.unknown, try b.recordedPreparedOutcome(xid));
    switch (between) {
        .nothing => {},
        .write_held => try testing.expectError(error.Busy, b.exec("insert into vector_store.x values (1)")),
        .reopen => {
            b.deinit();
            b = try openWaiting(p.b);
        },
        .forget => try testing.expectError(error.Busy, b.forgetPrepared(xid)),
    }
    try testing.expectEqual(.prepared, try b.preparedOutcome(xid));
    const resolved = try b.resolvePrepared(xid, decision);
    try testing.expectEqual(outcomeOf(decision), resolved.outcome);
    try testing.expect(resolved.recorded);
    try testing.expectEqual(@intFromBool(decision == .commit), try count(&b, "vector_store.x where a = 100"));
    try testing.expectEqual(outcomeOf(decision), try b.preparedOutcome(xid));
    // Every record of the id goes at once.
    try testing.expect(try b.forgetPrepared(xid));
    try testing.expectEqual(.unknown, try b.preparedOutcome(xid));
    try testing.expect(!try b.forgetPrepared(xid));
    try b.exec("insert into vector_store.x values (1)");
    try membership.expectHealthy(&b);

    // `a` still has its own answers.
    var a = try openWaiting(p.a);
    defer a.deinit();
    try testing.expectEqual(outcomeOf(otherDecision(decision)), try a.preparedOutcome(xid));
    try testing.expectEqual(.committed, try a.preparedOutcome(other_xid));
}

test "#927: a store with another database's outcome of the same id decides nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (decisions) |decision| for (std.enums.values(Between)) |between| for ([_]bool{ false, true }) |foreign| {
        try movedBefore(decision, between, foreign, "");
    };
}

test "#927: each rule for the record of a moved store is needed" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    const Case = struct { name: [:0]const u8, foreign: bool, between: Between };
    for ([_]Case{
        .{ .name = "outcome-any-member", .foreign = true, .between = .write_held },
        .{ .name = "outcome-any-member", .foreign = true, .between = .reopen },
        .{ .name = "forget-first-only", .foreign = true, .between = .nothing },
        .{ .name = "bind-keeps-outcomes", .foreign = false, .between = .nothing },
        .{ .name = "unbind-takes-outcomes", .foreign = false, .between = .nothing },
    }) |case| {
        if (movedBefore(.commit, case.between, case.foreign, case.name)) |_| {
            std.debug.print("{s}: not caught\n", .{case.name});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "#928: after an unbind the database still knows how its prepared transactions ended" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (decisions) |decision| {
        errdefer std.debug.print("^ {t}\n", .{decision});
        var p: Pair = undefined;
        try p.init();
        defer p.d.deinit();
        try decide(p.a, xid, decision);
        var a = try openWaiting(p.a);
        defer a.deinit();
        try a.unbindVectorStore();
        try testing.expectEqual(outcomeOf(decision), try a.preparedOutcome(xid));
        for (decisions) |again| {
            const repeated = try a.resolvePrepared(xid, again);
            try testing.expectEqual(outcomeOf(decision), repeated.outcome);
            try testing.expect(!repeated.recorded);
        }
        // Bound again, the store has no record, and main's stays.
        try a.bindVectorStore(p.moved);
        try testing.expectEqual(0, try count(&a, "vector_store._zova_cwal_outcome"));
        try testing.expectEqual(outcomeOf(decision), try a.preparedOutcome(xid));
        // The id was used, whatever file a new transaction writes.
        try testing.expectError(error.PreparedIdInUse, prepare(&a, xid));
        try testing.expect(try a.forgetPrepared(xid));
        try testing.expectEqual(.unknown, try a.preparedOutcome(xid));
        if (cwal.hooks) {
            // Without that read the id is free, and its first decision lost.
            try decideHere(&a, xid, decision);
            try a.unbindVectorStore();
            try a.bindVectorStore(p.moved);
            setMutation("prep-main-record-unread");
            defer setMutation("");
            try prepare(&a, xid);
            _ = try a.resolvePrepared(xid, .abort);
            try testing.expect(try a.forgetPrepared(xid));
        }
        // Reading main for that does not make it part of the transaction.
        try prepare(&a, other_xid);
        try a.exec("insert into t values (1)");
        try testing.expectError(error.Busy, a.exec("insert into vector_store.x values (1)"));
        _ = try a.resolvePrepared(other_xid, .commit);
        try membership.expectHealthy(&a);
    }
}

/// Unbinds the store when a forget has found its records.
var unbinder: ?*Database = null;
var unbound: bool = false;

fn unbindAtForget(name: []const u8) void {
    if (!std.mem.eql(u8, name, "forget-found")) return;
    const db = unbinder orelse return;
    unbinder = null;
    db.unbindVectorStore() catch |err| std.debug.print("unbind: {t}\n", .{err});
    unbound = true;
}

test "#928: an unbind in the middle of a forget does not bring the outcome back" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init();
    defer p.d.deinit();
    try decide(p.a, xid, .commit);
    var a = try openWaiting(p.a);
    defer a.deinit();
    var other = try openWaiting(p.a);
    defer other.deinit();
    unbinder = &other;
    unbound = false;
    cwal.test_delay.point_hook = unbindAtForget;
    defer cwal.test_delay.point_hook = null;
    try testing.expect(try a.forgetPrepared(xid));
    try testing.expect(unbound);
    for ([_]*Database{ &a, &other }) |db| {
        try testing.expectError(error.BoundStoreNotFound, db.storeView(.vector, default));
        try testing.expectEqual(.unknown, try db.preparedOutcome(xid));
    }
}

test "#928: an unbind that cannot read the outcomes fails and changes nothing" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init();
    defer p.d.deinit();
    try decide(p.a, xid, .commit);
    var failed: usize = 0;
    var at: usize = 1;
    while (true) : (at += 1) {
        errdefer std.debug.print("^ point {d}\n", .{at});
        var a = try openWaiting(p.a);
        defer a.deinit();
        cwal.fault.fail_seen = 0;
        cwal.fault.fail_at = at;
        cwal.fault.fail_tag = "read-db";
        const result = a.unbindVectorStore();
        cwal.fault.fail_tag = null;
        cwal.fault.fail_at = 0;
        const seen = cwal.fault.fail_seen;
        try testing.expectEqual(.committed, try a.preparedOutcome(xid));
        if (result) |_| {
            try testing.expectError(error.BoundStoreNotFound, a.storeView(.vector, default));
            if (at > seen) break;
            try a.bindVectorStore(p.moved);
        } else |_| {
            failed += 1;
            // Still bound, and usable.
            try a.exec("insert into vector_store.x values (1)");
        }
    }
    try testing.expect(failed != 0);
}

test "#927, #928: a process that dies in an unbind or a bind loses no outcome and brings none" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    for ([_][]const u8{ "unbind-gate", "phase2", "unbind-committed", "unbind-checkpointed" }) |point| {
        errdefer std.debug.print("^ unbind, {s}\n", .{point});
        var p: Pair = undefined;
        try p.init();
        defer p.d.deinit();
        try decide(p.a, xid, .commit);
        var child = try test_child.spawn(unbind, .{p.a}, .{ .env = &.{.{ "CWAL_KILL", point }} });
        try testing.expectEqual(test_child.Result.killed, try child.wait());
        var a = try openWaiting(p.a);
        defer a.deinit();
        try testing.expectEqual(.committed, try a.preparedOutcome(xid));
        try membership.expectHealthy(&a);
    }
    for ([_][]const u8{ "bind-claimed", "bind-prepared", "bind-pending", "bind-attached", "phase2", "bind-committed" }) |point| {
        errdefer std.debug.print("^ bind, {s}\n", .{point});
        var p: Pair = undefined;
        try p.init();
        defer p.d.deinit();
        try decide(p.a, xid, .commit);
        try unbind(p.a);
        var child = try test_child.spawn(bindMoved, .{ p.b, p.moved }, .{ .env = &.{.{ "CWAL_KILL", point }} });
        try testing.expectEqual(test_child.Result.killed, try child.wait());
        {
            var b = try openWaiting(p.b);
            defer b.deinit();
            try testing.expectEqual(.unknown, try b.preparedOutcome(xid));
            b.bindNamedStore(.vector, "moved", p.moved) catch |err| if (err != error.BoundStoreExists) return err;
            try testing.expectEqual(.unknown, try b.preparedOutcome(xid));
            try membership.expectHealthy(&b);
        }
        var a = try openWaiting(p.a);
        defer a.deinit();
        try testing.expectEqual(.committed, try a.preparedOutcome(xid));
    }
}
