//! A write that fails after one of its SQL functions left another write open
//! (#844): what both wrote is undone together, and the function's write says so
//! when it goes on or ends. On files, in a bound store and in memory. Built
//! with CWAL's test hooks (build.zig: test-cwal-membership-2).

const std = @import("std");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const membership = @import("database_cwal_membership_tests.zig");
const beside_write = @import("database_cwal_begin_beside_write_tests.zig");

const c = sqlite.c;
const Case = beside_write.Case;
const Place = beside_write.Place;
const setMutation = membership.setMutation;

/// Why the outer write fails.
const Failure = enum {
    constraint,
    /// In a trigger: `RAISE(ABORT)`.
    raise,
    function,
    /// After the write has changed its rows.
    returning,
    no_memory,
    interrupt,
    /// These keep what was written before the failure, by SQL's own rule.
    or_fail,
    raise_fail,

    fn keeps(self: Failure) bool {
        return self == .or_fail or self == .raise_fail;
    }

    fn sql(self: Failure) []const u8 {
        return switch (self) {
            .constraint, .interrupt => "insert into @ values (20, 1), (21, f()), (1, 1)",
            .raise => "insert into @ values (20, 1), (21, f()), (99, 1)",
            .function => "insert into @ values (20, 1), (21, f()), (22, 1)",
            .returning => "insert into @ values (20, 1), (21, 1) returning f()",
            .no_memory => "insert into @ values (20, 1), (21, f()), (22, randomblob(1000000))",
            .or_fail => "insert or fail into @ values (20, 1), (21, f()), (1, 1)",
            .raise_fail => "insert into @ values (20, 1), (21, f()), (98, 1)",
        };
    }
};

/// What is open when the outer write starts.
const Beside = enum { nothing, query, write, transaction };

/// What the function leaves behind.
const Inner = enum {
    open,
    /// Its statement is older than the outer one.
    prepared_before,
    /// It opens the write from a function of another write, which ends.
    nested,
    /// A PRAGMA with a row left, which changes nothing.
    pragma,
    finished,
};

const End = enum { step, reset, finalize };

var case: *Case = undefined;
var failure: Failure = undefined;
var leaves: Inner = undefined;
var calls: usize = 0;
var left: ?sqlite.Statement = null;
var failed_inside: ?anyerror = null;

const inner_sql = "insert into other values (50), (51) returning id";

fn leaveOpen() !void {
    const text = switch (leaves) {
        .pragma => "pragma journal_mode",
        else => inner_sql,
    };
    if (left == null) left = try case.db.prepare(text);
    try std.testing.expectEqual(.row, try left.?.step());
}

fn innerFn(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
    calls += 1;
    if (calls == 1) (switch (leaves) {
        .finished => case.db.exec("insert into other values (50), (51)"),
        .nested => case.db.exec("insert into other values (60 + g()), (61)"),
        else => leaveOpen(),
    }) catch |err| {
        failed_inside = err;
    };
    switch (failure) {
        .function, .returning => return c.sqlite3_result_error(context, "the function fails", -1),
        .interrupt => c.sqlite3_interrupt(case.db.sqlite_db.handle),
        .no_memory => _ = c.sqlite3_hard_heap_limit64(c.sqlite3_memory_used() + 60_000),
        else => {},
    }
    c.sqlite3_result_int(context, 1);
}

fn nestedFn(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
    leaveOpen() catch |err| {
        failed_inside = err;
    };
    c.sqlite3_result_int(context, 0);
}

fn otherHolds(want: []const u8) !bool {
    var statement = try case.db.prepare("select group_concat(id, ' ') from (select id from other order by id)");
    defer statement.finalize() catch {};
    try std.testing.expectEqual(.row, try statement.step());
    return std.mem.eql(u8, statement.columnText(0), want);
}

/// Whether the rows and the errors are those that the rule asks for.
fn right(place: Place, beside: Beside, end: End) !bool {
    var one: Case = undefined;
    case = &one;
    try case.init(place);
    defer case.deinit();
    const db = &case.db;
    switch (failure) {
        .raise => try case.run(if (place == .store) "create trigger vector_store.r before insert on t when new.id = 99 begin select raise(abort, 'r'); end" else "create trigger r before insert on t when new.id = 99 begin select raise(abort, 'r'); end"),
        .raise_fail => try case.run(if (place == .store) "create trigger vector_store.r before insert on t when new.id = 98 begin select raise(fail, 'r'); end" else "create trigger r before insert on t when new.id = 98 begin select raise(fail, 'r'); end"),
        else => {},
    }
    calls = 0;
    failed_inside = null;
    left = null;
    for ([_][*:0]const u8{ "f", "g" }, [_]*const fn (?*c.sqlite3_context, c_int, [*c]?*c.sqlite3_value) callconv(.c) void{ innerFn, nestedFn }) |name, function| {
        if (c.sqlite3_create_function_v2(db.sqlite_db.handle, name, 0, c.SQLITE_UTF8, null, function, null, null, null) != c.SQLITE_OK) return error.SqliteError;
    }
    defer if (left) |*statement| statement.finalize() catch {};
    if (leaves == .prepared_before) left = try db.prepare(inner_sql);

    var earlier: ?sqlite.Statement = null;
    defer if (earlier) |*statement| statement.finalize() catch {};
    switch (beside) {
        .nothing => {},
        .query => earlier = try case.open("select id from @"),
        .write => earlier = try case.open("insert into @ values (30, 1), (31, 1) returning id"),
        .transaction => {
            try db.begin();
            try case.run("insert into @ values (10, 1)");
        },
    }

    const outer: anyerror!void = case.run(failure.sql());
    _ = c.sqlite3_hard_heap_limit64(0);
    try std.testing.expectError(@as(anyerror, switch (failure) {
        .constraint, .raise, .or_fail, .raise_fail => error.Constraint,
        .function, .returning => error.SqliteError,
        .no_memory => error.NoMemory,
        .interrupt => error.Interrupt,
    }), outer);
    try std.testing.expectEqual(null, failed_inside);

    // An interrupt takes everything, also what was written before.
    const all = failure == .interrupt;
    const lost_error: anyerror = if (place == .memory) error.SqliteError else error.Conflict;
    var ended: anyerror!void = {};
    if (left) |*statement| {
        switch (end) {
            .step => while (statement.step()) |step| {
                if (step == .done) break;
            } else |err| {
                ended = err;
            },
            .reset => ended = statement.reset(),
            .finalize => {},
        }
        if (statement.finalize()) {} else |err| {
            if (end != .finalize) return error.TestReportedTwice;
            ended = err;
        }
        left = null;
    }
    const lost = leaves != .pragma and leaves != .finished and !failure.keeps();
    const told = if (ended) !lost else |err| (lost and err == lost_error) or (all and end == .step and err == error.Interrupt) or
        // The caller's transaction is lost, in which a PRAGMA fails too.
        (all and beside == .transaction and place != .memory and leaves == .pragma and err == error.Conflict);

    if (earlier) |*statement| {
        const goes_on: anyerror!void = if (statement.step()) |_| {} else |err| err;
        // A query may go on after an interrupt or fail with it.
        if (beside == .write and all) {
            if (goes_on) return false else |_| {}
        } else if (!all) try goes_on;
        statement.finalize() catch |err| if (!all) return err;
        earlier = null;
    }

    if (all and beside == .transaction) {
        db.rollback() catch {};
        try case.run("insert into @ values (40, 1)");
    } else {
        // The connection works on, in the transaction if there is one.
        try case.run("insert into @ values (40, 1)");
        if (beside == .transaction) try db.commit();
    }
    try std.testing.expect(beside_write.autocommit(db));
    var want: [64]u8 = undefined;
    const rows = try std.fmt.bufPrint(&want, "1{s}{s}{s} 40", .{
        if (beside == .transaction and !all) " 10" else "",
        if (failure.keeps()) " 20 21" else "",
        if (beside == .write and !all) " 30 31" else "",
    });
    const others = if (!failure.keeps() or leaves == .pragma) "1 2 3" else if (leaves == .nested) "1 2 3 50 51 60 61" else "1 2 3 50 51";
    if (!try case.holds(rows) or !try otherHolds(others)) return false;
    // Another handle sees the same: all of it is saved.
    if (place != .memory) {
        var second = try zova.Database.open(try case.dir.path("main.zova"));
        defer second.deinit();
        var statement = try second.prepare("select count(*) from other where id > 3");
        defer statement.finalize() catch {};
        try std.testing.expectEqual(.row, try statement.step());
        if ((statement.columnInt64(0) != 0) != (others.len > 5)) return false;
    }
    return told;
}

/// The number of cases that go wrong, and of all.
fn wrong(places: []const Place, quiet: bool) !struct { usize, usize } {
    var count: [2]usize = .{ 0, 0 };
    for (places) |place| for (std.enums.values(Beside)) |beside| for (std.enums.values(Failure)) |why| for (std.enums.values(Inner)) |inner| for (std.enums.values(End)) |end| {
        // One end is enough where there is nothing to end, and in a store,
        // which differs from a file only in where the rows are.
        if (end != .finalize and (inner == .finished or place == .store)) continue;
        failure = why;
        leaves = inner;
        errdefer std.debug.print("{t}, beside {t}, {t}, {t}, {t}\n", .{ place, beside, why, inner, end });
        count[1] += 1;
        if (try right(place, beside, end)) continue;
        count[0] += 1;
        if (!quiet) std.debug.print("{t}, beside {t}, {t}, {t}, {t}: wrong\n", .{ place, beside, why, inner, end });
    };
    return .{ count[0], count[1] };
}

test "#844: a write that fails takes the writes with it that its functions left open" {
    const cases = 4 * 8 * (2 * (4 * 3 + 1) + 5);
    try std.testing.expectEqual(.{ 0, cases }, try wrong(std.enums.values(Place), false));
}

test "#844: the test sees rows that stay and writes that hide their loss" {
    setMutation("function-write-kept");
    defer setMutation("");
    const result = try wrong(&.{.memory}, true);
    try std.testing.expect(result[0] > 100);
}

/// The notifications that both writes sent, delivered after the failure.
fn delivered(place: Place, beside: Beside, inner: Inner) !usize {
    var one: Case = undefined;
    case = &one;
    try case.init(place);
    defer case.deinit();
    const db = &case.db;
    calls = 0;
    left = null;
    failed_inside = null;
    failure = .constraint;
    leaves = inner;
    if (c.sqlite3_create_function_v2(db.sqlite_db.handle, "f", 0, c.SQLITE_UTF8, null, innerFn, null, null, null) != c.SQLITE_OK) return error.SqliteError;
    var inbox = try db.listen("m");
    defer inbox.deinit();
    try db.exec("create trigger told after insert on other begin select zova_notify('m', new.id); end");
    var earlier: ?sqlite.Statement = switch (beside) {
        .query => try case.open("select id from @"),
        else => null,
    };
    if (beside == .transaction) try db.begin();
    try std.testing.expectError(error.Constraint, case.run(failure.sql()));
    try std.testing.expectEqual(null, failed_inside);
    if (left) |*statement| statement.finalize() catch {};
    if (earlier) |*statement| try statement.finalize();
    try case.run("insert into other values (70)");
    if (beside == .transaction) try db.commit();
    var count: usize = 0;
    while (try inbox.tryReceive(std.testing.allocator)) |message| : (count += 1) {
        var received = message;
        received.deinit(std.testing.allocator);
    }
    return count;
}

test "#844: outside a transaction, nothing is told of rows that were undone" {
    for ([_]Place{ .memory, .file }) |place| for ([_]Beside{ .nothing, .query, .transaction }) |beside| for ([_]Inner{ .open, .finished }) |inner| {
        errdefer std.debug.print("{t}, beside {t}, {t}\n", .{ place, beside, inner });
        // The last insert tells one. A statement that fails in a transaction
        // does not take back what it told.
        try std.testing.expectEqual(@as(usize, if (beside == .transaction) 3 else 1), try delivered(place, beside, inner));
    };
}
