//! Something fails while several statements are open: a disk operation, a
//! commit, a prepare or a query of a function. Whoever reports success has its
//! rows saved, and nobody else has. Built with CWAL's test hooks (build.zig:
//! test-cwal-membership-2).

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const membership = @import("database_cwal_membership_tests.zig");
const cwal = @import("cwal/cwal.zig");

const c = sqlite.c;
const Database = zova.Database;
const testing = std.testing;
const allocator = testing.allocator;

/// Step to the end and finalize: whether the statement says that it is saved.
fn end(statement: *sqlite.Statement) !void {
    errdefer statement.finalize() catch {};
    while (try statement.step() == .row) {}
    try statement.finalize();
}

fn good(result: anyerror!void) bool {
    return !std.meta.isError(result);
}

/// A database with a vector store. `a` is in main and `vector_store.b` in the
/// store.
const Set = struct {
    dir: membership.Dir,
    main: [:0]const u8,
    db: Database,

    fn init(set: *Set) !void {
        set.dir = membership.Dir.init();
        errdefer set.dir.deinit();
        set.main = try set.dir.path("main.zova");
        const store = try set.dir.path("v.zova");
        try zova.createVectorStore(store);
        {
            var db = try Database.create(set.main);
            defer db.deinit();
            try db.bindVectorStore(store);
            try db.sqlite_db.exec("create table a(id integer primary key, x); create table vector_store.b(id integer primary key, x); create table big(id integer primary key, x)");
            try db.exec("with recursive n(i) as (values (1) union all select i + 1 from n where i < 8) insert into big select i, zeroblob(3000) from n");
        }
        set.db = try Database.open(set.main);
        // Pages go to the WAL and come back while a statement runs.
        try set.db.sqlite_db.exec("pragma main.cache_size = 1; pragma vector_store.cache_size = 1");
    }

    fn deinit(set: *Set) void {
        set.db.deinit();
        set.dir.deinit();
    }

    /// Whether another handle sees that row.
    fn has(set: *Set, comptime table: []const u8, id: i64) !bool {
        var other = try Database.open(set.main);
        defer other.deinit();
        var statement = try other.prepare("select count(*) from " ++ table ++ " where id = ?1");
        defer statement.finalize() catch {};
        try statement.bindInt64(1, id);
        try testing.expectEqual(.row, try statement.step());
        return statement.columnInt64(0) == 1;
    }

    fn healthy(set: *Set) !void {
        var other = try Database.openWithOptions(set.main, .{ .busy_timeout_ms = 100 });
        defer other.deinit();
        try membership.expectHealthy(&other);
        try other.sqlite_db.exec("insert into a values (90, null); insert into vector_store.b values (90, null)");
    }
};

const Event = enum {
    insert_main,
    insert_store,
    query,
    temp,

    fn sql(event: Event) [:0]const u8 {
        return switch (event) {
            .insert_main => "insert into a select id + 100, x from big",
            .insert_store => "insert into vector_store.b select id + 100, x from big",
            .query => "select sum(length(x)) from big",
            .temp => "create temp table copied as select * from big",
        };
    }
};

/// Every read and write of `event` and of the ends of two open writes fails
/// once.
fn diskFails(transaction: bool, event: Event, tag: []const u8, full: bool, second_first: bool) !usize {
    defer cwal.fault.fail_full = false;
    defer cwal.fault.fail_tag = null;
    defer cwal.fault.fail_at = 0;
    var at: usize = 1;
    while (true) : (at += 1) {
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        const db = &set.db;
        if (transaction) try db.begin();
        var writes = [2]sqlite.Statement{
            try db.prepare("insert into a values (10, null), (11, null) returning id"),
            try db.prepare("insert into vector_store.b values (20, null), (21, null) returning id"),
        };
        for (&writes) |*write| try testing.expectEqual(.row, try write.step());

        cwal.fault.fail_full = full;
        cwal.fault.fail_tag = tag;
        cwal.fault.fail_seen = 0;
        cwal.fault.fail_at = at;
        const result: anyerror!void = db.exec(event.sql());
        var ends: [2]anyerror!void = undefined;
        for ([_]usize{ @intFromBool(second_first), @intFromBool(!second_first) }) |i| ends[i] = end(&writes[i]);
        const committed: anyerror!void = if (transaction) db.commit() else ends[@intFromBool(!second_first)];
        const reached = cwal.fault.fail_seen >= at;
        cwal.fault.fail_tag = null;
        cwal.fault.fail_at = 0;
        errdefer std.debug.print("in a transaction {}, {t}, {s}, full {}, the second ends first {}, operation {d}: {any}, the writes {any} and {any}, commit {any}\n", .{ transaction, event, tag, full, second_first, at, result, ends[0], ends[1], committed });
        if (transaction and !good(committed)) try db.rollback();

        // They are saved together, when the last one ends.
        try testing.expectEqual(good(committed) and good(ends[0]), try set.has("a", 10));
        try testing.expectEqual(good(committed) and good(ends[1]), try set.has("vector_store.b", 20));
        try testing.expectEqual(good(committed) and good(result) and event == .insert_main, try set.has("a", 101));
        try testing.expectEqual(good(committed) and good(result) and event == .insert_store, try set.has("vector_store.b", 108));
        try db.exec("insert into a values (41, null)");
        try testing.expect(try set.has("a", 41));
        try set.healthy();
        if (!reached) {
            try result;
            try committed;
            return at - 1;
        }
    }
}

test "a disk error beside two open writes: whoever says that it is saved is saved" {
    var points: usize = 0;
    for ([_]bool{ false, true }) |transaction| for (std.enums.values(Event), 0..) |event, i| {
        points += try diskFails(transaction, event, "read-db,read-wal", false, i % 2 == 0);
        points += try diskFails(transaction, event, "write-wal", i % 2 == 0, i % 2 != 0);
    };
    try testing.expect(points > 100);
}

test "OR FAIL beside an open write whose commit is refused saves neither, and the write says so" {
    for ([_]bool{ false, true }) |conflicts| for ([_]bool{ false, true }) |fails| {
        errdefer std.debug.print("conflicts {}, fails {}\n", .{ conflicts, fails });
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        const db = &set.db;
        try db.exec("insert into a values (1, null)");
        var other = try Database.open(set.main);
        defer other.deinit();
        var query = try db.prepare("select id from big");
        defer query.finalize() catch {};
        try testing.expectEqual(.row, try query.step());
        if (conflicts) try other.sqlite_db.exec("insert into vector_store.b values (5, null)");
        var write = try db.prepare("insert into a values (10, null), (11, null) returning id");
        const first: anyerror!void = if (write.step()) |_| {} else |err| err;
        const beside: anyerror!void = db.exec(if (fails) "insert or fail into a values (50, null), (1, null)" else "insert into a values (50, null)");
        const ended: anyerror!void = end(&write);
        try testing.expectEqual(good(first) and good(ended), try set.has("a", 10));
        const says_saved = good(beside) or std.meta.eql(@as(?anyerror, if (beside) |_| null else |err| err), @as(?anyerror, error.Constraint));
        if (try set.has("a", 50) != (good(ended) and good(first) and says_saved)) {
            std.debug.print("the write {any} and {any}, the one beside it {any}\n", .{ first, ended, beside });
            return error.TestUnexpectedResult;
        }
        if (!conflicts) {
            try ended;
            try testing.expect(try set.has("a", 50));
        }
        try query.finalize();
        query = try db.prepare("select 1");
        try db.exec("insert into a values (41, null)");
        try testing.expect(try set.has("a", 41));
    };
}

test "a prepare beside open statements leaves everything prepared or nothing" {
    const xid: zova.PreparedXid = @splat(7);
    for ([_]usize{ 0, 1, 2 }) |writes| for ([_]bool{ false, true }) |query| {
        errdefer std.debug.print("{d} open writes, a query {}\n", .{ writes, query });
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        const db = &set.db;
        try db.beginPreparable(.{ .writes = &.{.main} });
        try db.exec("insert into a values (5, null)");
        var open: [3]?sqlite.Statement = @splat(null);
        for ([_][:0]const u8{ "insert into a values (10, null), (11, null) returning id", "insert into a values (20, null), (21, null) returning id", "select id from big" }, 0..) |sql, i| {
            if (if (i == 2) !query else i >= writes) continue;
            open[i] = try db.prepare(sql);
            try testing.expectEqual(.row, try open[i].?.step());
        }
        const prepared = if (db.prepareTransaction(xid)) |_| true else |_| false;
        // As after a rollback, an open write may still end well.
        for (&open) |*statement| if (statement.*) |*s| end(s) catch {};
        // The transaction has ended, whatever the result.
        try testing.expect(c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0);
        var other = try Database.open(set.main);
        defer other.deinit();
        const listed = try other.preparedTransactions(allocator);
        defer allocator.free(listed);
        try testing.expectEqual(@intFromBool(prepared), listed.len);
        if (prepared) _ = try other.resolvePrepared(xid, .commit);
        try testing.expectEqual(prepared, try set.has("a", 5));
        try testing.expectEqual(prepared and writes > 0, try set.has("a", 10));
        try testing.expectEqual(prepared and writes > 1, try set.has("a", 20));
        try db.exec("insert into a values (41, null)");
        try testing.expect(try set.has("a", 41));
    };
}

/// What the function of the next tests does.
const function = struct {
    var set: *Set = undefined;
    var run: *const fn (*Set) anyerror!void = undefined;
    var result: anyerror!void = {};
    var hides = true;
    var calls: usize = 0;

    fn call(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
        calls += 1;
        if (calls == 1) {
            result = run(set);
            if (!good(result) and !hides) return c.sqlite3_result_error(context, "passed on", -1);
        }
        c.sqlite3_result_int(context, 1);
    }

    fn install(to: *Set, comptime what: fn (*Set) anyerror!void, hidden: bool) !void {
        set = to;
        run = what;
        hides = hidden;
        calls = 0;
        result = {};
        if (c.sqlite3_create_function_v2(to.db.sqlite_db.handle, "f", 0, c.SQLITE_UTF8, null, call, null, null, null) != c.SQLITE_OK) return error.SqliteError;
    }
};

test "a function of a write to a TEMP table cannot write either" {
    for ([_]bool{ false, true }) |transaction| for ([_]bool{ false, true }) |query| {
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        const db = &set.db;
        try db.exec("create temp table s(id)");
        try function.install(&set, struct {
            fn run(s: *Set) !void {
                try s.db.exec("insert into a values (50, null)");
            }
        }.run, true);
        if (transaction) try db.begin();
        var open = try db.prepare("select id from big");
        defer open.finalize() catch {};
        if (query) try testing.expectEqual(.row, try open.step());
        try db.exec("insert into temp.s values (f()), (f())");
        try testing.expectError(error.Misuse, function.result);
        try open.reset();
        if (transaction) try db.commit();
        try testing.expect(!try set.has("a", 50));
        var count = try db.prepare("select count(*) from temp.s");
        defer count.finalize() catch {};
        try testing.expectEqual(.row, try count.step());
        try testing.expectEqual(2, count.columnInt64(0));
    };
}

test "a function's query that is refused leaves its write saved or failed" {
    for ([_]bool{ false, true }) |transaction| for ([_]bool{ false, true }) |hidden| for ([_]bool{ false, true }) |query| {
        errdefer std.debug.print("in a transaction {}, the error hidden {}, beside a query {}\n", .{ transaction, hidden, query });
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        const db = &set.db;
        // Another handle commits to the store, and empties its WAL, between
        // the write and the function's first look at the store.
        try function.install(&set, struct {
            fn run(s: *Set) !void {
                var other = try Database.openWithOptions(s.main, .{ .busy_timeout_ms = 100 });
                defer other.deinit();
                try other.exec("insert into vector_store.b values (70, null)");
                _ = other.checkpoint(.passive) catch {};
                try other.exec("insert into vector_store.b values (71, null)");
                try s.db.exec("select sum(id) from vector_store.b");
            }
        }.run, hidden);
        if (transaction) try db.begin();
        var open = try db.prepare("select id from big");
        defer open.finalize() catch {};
        if (query) try testing.expectEqual(.row, try open.step());
        const result: anyerror!void = db.exec("insert into a values (30, 1), (31, f()), (32, 1)");
        const next: anyerror!void = db.exec("insert into a values (40, null)");
        open.reset() catch {};
        const committed: anyerror!void = if (transaction) db.commit() else {};
        if (!good(committed)) try db.rollback();
        try testing.expectEqual(1, function.calls);
        try testing.expect(try set.has("vector_store.b", 71));
        if (!hidden and !good(function.result)) try testing.expect(!good(result));
        for ([_]i64{ 30, 31, 32 }) |id| try testing.expectEqual(good(result) and good(committed), try set.has("a", id));
        try testing.expectEqual(good(next) and good(committed), try set.has("a", 40));
        try db.exec("insert into a values (41, null)");
        try testing.expect(try set.has("a", 41));
        try set.healthy();
    };
}
