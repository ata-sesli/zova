//! While a write runs on a handle, an SQL function that it calls can neither
//! write nor begin or end a transaction on that handle (#844, #857, #859): the
//! call fails with `Misuse` and changes nothing. What only reads goes on, and
//! so do the functions of a query, except that they cannot start a savepoint on
//! files outside a transaction (#878). On files, in a bound store and in memory.
//! Built with CWAL's test hooks (build.zig: test-cwal-membership-2).

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const filesystem = @import("database/filesystem.zig");
const beside_write = @import("database_cwal_begin_beside_write_tests.zig");
const membership = @import("database_cwal_membership_tests.zig");
const cwal = @import("cwal/cwal.zig");

const c = sqlite.c;
const Case = beside_write.Case;
const Place = beside_write.Place;
const autocommit = beside_write.autocommit;
const testing = std.testing;

/// What is open when the outer write starts.
const State = enum { nothing, query, write, transaction, savepoint };

/// The outer write, which calls `f()` once, as its second row or in a trigger.
const Outer = enum {
    insert,
    /// One row: SQLite gives the statement no savepoint of its own.
    one_row,
    update,
    delete,
    returning,
    trigger,
    fts,
    create,
    /// From the last call of an aggregate.
    aggregate,

    fn sql(self: Outer) []const u8 {
        return switch (self) {
            .insert => "insert into @ values (20, 1), (21, f()), (22, 1)",
            .one_row => "insert into @ values (20, f())",
            .update => "update @ set r = 1 + f()",
            .delete => "delete from @ where id = 1 and f() = 1",
            .returning => "insert into @ values (20, 1) returning f()",
            .trigger => "insert into @ values (77, 1)",
            .fts => "insert into words(rowid, x) values (20, 'a'), (21, f())",
            .create => "create table made as select f() as id",
            .aggregate => "insert into @ select 20, ag(id) from other",
        };
    }

    /// The table's rows when it succeeds.
    fn rows(self: Outer) []const u8 {
        return switch (self) {
            .insert => "1 20 21 22",
            .one_row, .returning, .aggregate => "1 20",
            .update, .fts, .create => "1",
            .delete => "",
            .trigger => "1 77",
        };
    }
};

/// What the function does. The names after `sql_` run as SQL text.
const Act = struct {
    name: []const u8,
    run: *const fn (*zova.Database) anyerror!void,
    /// It is refused, else it succeeds.
    refused: bool = true,
};

fn text(comptime sql: [:0]const u8) *const fn (*zova.Database) anyerror!void {
    return struct {
        fn run(db: *zova.Database) !void {
            try db.exec(sql);
        }
    }.run;
}

fn stepped(comptime sql: [:0]const u8) *const fn (*zova.Database) anyerror!void {
    return struct {
        fn run(db: *zova.Database) !void {
            var statement = try db.prepare(sql);
            defer statement.finalize() catch {};
            _ = try statement.step();
        }
    }.run;
}

const acts = [_]Act{
    .{ .name = "insert", .run = text("insert into other values (50)") },
    .{ .name = "insert into another table", .run = text("insert into copy values (50)") },
    .{ .name = "insert, stepped", .run = stepped("insert into other values (50)") },
    .{ .name = "insert returning, left open", .run = stepped("insert into other values (50), (51) returning id") },
    .{ .name = "a savepoint around it", .run = text("savepoint x; insert into other values (50); release x") },
    .{ .name = "a query first", .run = text("select 1; insert into other values (50)") },
    .{ .name = "a comment first", .run = text("/* x */ insert into other values (50)") },
    .{ .name = "temp table", .run = text("insert into temp.scratch values (50)") },
    .{ .name = "create table", .run = text("create table more(x)") },
    .{ .name = "drop table", .run = text("drop table copy") },
    .{ .name = "user_version", .run = text("pragma user_version = 7") },
    .{ .name = "sql begin", .run = text("begin") },
    .{ .name = "sql begin immediate", .run = text("begin immediate") },
    .{ .name = "sql begin, stepped", .run = stepped("begin") },
    .{ .name = "sql commit", .run = text("commit") },
    .{ .name = "sql end", .run = text("end") },
    .{ .name = "sql rollback", .run = text("rollback") },
    .{ .name = "sql savepoint", .run = text("savepoint inner_one") },
    .{ .name = "sql release", .run = text("release outer_one") },
    .{ .name = "sql rollback to", .run = text("rollback to outer_one") },
    .{ .name = "begin", .run = struct {
        fn run(db: *zova.Database) !void {
            try db.begin();
        }
    }.run },
    .{ .name = "beginImmediate", .run = struct {
        fn run(db: *zova.Database) !void {
            try db.beginImmediate();
        }
    }.run },
    .{ .name = "commit", .run = struct {
        fn run(db: *zova.Database) !void {
            try db.commit();
        }
    }.run },
    .{ .name = "rollback", .run = struct {
        fn run(db: *zova.Database) !void {
            try db.rollback();
        }
    }.run },
    .{ .name = "savepoint", .run = struct {
        fn run(db: *zova.Database) !void {
            try db.savepoint("inner_one");
        }
    }.run },
    .{ .name = "releaseSavepoint", .run = struct {
        fn run(db: *zova.Database) !void {
            try db.releaseSavepoint("outer_one");
        }
    }.run },
    .{ .name = "rollbackToSavepoint", .run = struct {
        fn run(db: *zova.Database) !void {
            try db.rollbackToSavepoint("outer_one");
        }
    }.run },
    .{ .name = "kvPut", .run = struct {
        fn run(db: *zova.Database) !void {
            try db.kvPut("n", "k", "v");
        }
    }.run },
    .{ .name = "putObject", .run = struct {
        fn run(db: *zova.Database) !void {
            _ = try db.putObject("an object");
        }
    }.run },
    .{ .name = "a query whose function writes", .run = struct {
        fn run(db: *zova.Database) !void {
            nested_result = {};
            try db.exec("select nested()");
            return nested_result;
        }
    }.run },
    .{ .name = "select", .run = text("select sum(id) from other"), .refused = false },
    .{ .name = "table_info", .run = text("pragma table_info(other)"), .refused = false },
    .{ .name = "kvGet", .run = struct {
        fn run(db: *zova.Database) !void {
            var value = try db.kvGet(testing.allocator, "n", "k");
            value.deinit(testing.allocator);
        }
    }.run, .refused = false },
    .{ .name = "a write that was open before", .run = struct {
        fn run(_: *zova.Database) !void {
            if (opened) |*statement| _ = try statement.step();
        }
    }.run, .refused = false },
};

var case: *Case = undefined;
var act: *const Act = undefined;
var hides = true;
var calls: usize = 0;
var opened: ?sqlite.Statement = null;
var nested_result: anyerror!void = {};
var acted: anyerror!void = {};
/// The error's text names the reason.
var explained = false;

const reason = "while a write that calls it is running";

fn callF(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
    calls += 1;
    if (calls == 1) {
        filesystem.clearDetail();
        acted = act.run(&case.db);
        if (acted) |_| {} else |err| {
            if (filesystem.takeDetail(err)) |detail| explained = std.mem.indexOf(u8, detail, reason) != null;
            if (!hides) return c.sqlite3_result_error(context, "passed on", -1);
        }
    }
    c.sqlite3_result_int(context, 1);
}

fn callNested(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
    nested_result = case.db.exec("insert into other values (50)");
    c.sqlite3_result_int(context, 1);
}

fn aggregateStep(_: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {}

fn aggregateFinal(context: ?*c.sqlite3_context) callconv(.c) void {
    callF(context, 0, null);
}

/// Everything that a refused call could have changed.
fn contents(db: *zova.Database, buffer: []u8) ![]const u8 {
    var statement = try db.prepare("select coalesce((select group_concat(id, ' ') from (select id from other order by id)), '') || ' copy ' || (select count(*) from copy) || ' tables ' || (select group_concat(name, ' ') from (select name from sqlite_schema where name in ('more', 'copy', 'made') order by name)) || ' version ' || (select user_version from pragma_user_version) || ' kv ' || (select count(*) from _zova_kv) || ' objects ' || (select count(*) from _zova_objects)");
    defer statement.finalize() catch {};
    try testing.expectEqual(.row, try statement.step());
    return std.fmt.bufPrint(buffer, "{s}", .{statement.columnText(0)});
}

fn expectContents(db: *zova.Database, comptime added: []const u8, outer_made: bool) !void {
    var buffer: [300]u8 = undefined;
    try testing.expectEqualStrings(
        if (outer_made) "1 2 3" ++ added ++ " copy 0 tables copy made version 0 kv 0 objects 0" else "1 2 3" ++ added ++ " copy 0 tables copy version 0 kv 0 objects 0",
        try contents(db, &buffer),
    );
}

fn check(place: Place, state: State, outer: Outer, one: *const Act, hidden: bool) !void {
    var here: Case = undefined;
    case = &here;
    try case.init(place);
    defer case.deinit();
    const db = &case.db;
    try db.exec("create table copy(id integer primary key); create temp table scratch(x); create virtual table words using fts5(x); create table held(id integer primary key)");
    if (outer == .trigger) try case.run(if (place == .store) "create trigger vector_store.g after insert on t when new.id = 77 begin select f(); end" else "create trigger g after insert on t when new.id = 77 begin select f(); end");
    for ([_][*:0]const u8{ "f", "nested" }, [_]*const fn (?*c.sqlite3_context, c_int, [*c]?*c.sqlite3_value) callconv(.c) void{ callF, callNested }) |name, function| {
        if (c.sqlite3_create_function_v2(db.sqlite_db.handle, name, 0, c.SQLITE_UTF8, null, function, null, null, null) != c.SQLITE_OK) return error.SqliteError;
    }
    if (c.sqlite3_create_function_v2(db.sqlite_db.handle, "ag", 1, c.SQLITE_UTF8, null, null, aggregateStep, aggregateFinal, null) != c.SQLITE_OK) return error.SqliteError;
    act = one;
    hides = hidden;
    calls = 0;
    explained = false;
    acted = {};
    opened = null;
    defer if (opened) |*statement| statement.finalize() catch {};
    var query: ?sqlite.Statement = null;
    defer if (query) |*statement| statement.finalize() catch {};
    switch (state) {
        .nothing => {},
        .query => query = try case.open("select id from other"),
        .write => opened = try case.open("insert into held values (1), (2) returning id"),
        .transaction => try db.begin(),
        .savepoint => {
            try db.begin();
            try db.savepoint("outer_one");
        },
    }
    const begun = state == .transaction or state == .savepoint;
    if (begun) try db.exec("insert into held values (3)");
    // On files, the read of an open query switches it off too.
    const before = autocommit(db);

    const result: anyerror!void = case.run(outer.sql());
    try testing.expectEqual(1, @min(calls, 1));
    if (one.refused) {
        try testing.expectError(error.Misuse, acted);
        try testing.expect(explained);
    } else try acted;
    const fails = one.refused and !hidden;
    if (fails) try testing.expectError(error.SqliteError, result) else try result;
    // The same transaction, or none, is open.
    try testing.expectEqual(before, autocommit(db));
    const made = outer == .create and !fails;
    try expectContents(db, "", made);
    try testing.expect(try case.holds(if (fails) "1" else outer.rows()));

    // Everything goes on as if the function had only calculated.
    if (query) |*statement| {
        try testing.expectEqual(.row, try statement.step());
        try statement.finalize();
        query = null;
    }
    if (opened) |*statement| {
        while (try statement.step() == .row) {}
        try statement.finalize();
        opened = null;
    }
    try db.exec("insert into other values (90)");
    if (state == .savepoint) try db.releaseSavepoint("outer_one");
    if (begun) try db.commit();
    try testing.expect(autocommit(db));
    try expectContents(db, " 90", made);
    try testing.expect(try case.holds(if (fails) "1" else outer.rows()));
    var held = try db.prepare("select count(*) from held");
    defer held.finalize() catch {};
    try testing.expectEqual(.row, try held.step());
    try testing.expectEqual(@as(i64, switch (state) {
        .nothing, .query => 0,
        .write => 2,
        .transaction, .savepoint => 1,
    }), held.columnInt64(0));
    try held.finalize();
    held = try db.prepare("select 1");
    if (place == .memory) return;
    // Another handle sees the same and can write.
    var other = try zova.Database.openWithOptions(try case.dir.path("main.zova"), .{ .busy_timeout_ms = 100 });
    defer other.deinit();
    try expectContents(&other, " 90", made);
    try other.exec("insert into other values (91)");
    try membership.expectHealthy(&other);
}

fn checkAll(state: State) !void {
    var wrong: usize = 0;
    var all: usize = 0;
    const outers = std.enums.values(Outer);
    for (std.enums.values(Place)) |place| for (outers, 0..) |outer, o| for (&acts, 0..) |*one, a| for ([_]bool{ true, false }) |hidden| {
        if (!one.refused and !hidden) continue;
        // Each case makes its own files, with real syncs: there, two outer
        // writes for each act, others in each state, so that all five states
        // together have every pair. In memory, every case.
        if (place != .memory and (o + a + 2 * @as(usize, @backingInt(state))) % outers.len > 1) continue;
        all += 1;
        check(place, state, outer, one, hidden) catch |err| {
            wrong += 1;
            if (wrong <= 5) std.debug.print("{t}, {t}, {t}, {s}, hidden {}: {t}\n", .{ place, state, outer, one.name, hidden, err });
        };
    };
    if (wrong != 0) {
        std.debug.print("{t}: {d} of {d} are wrong\n", .{ state, wrong, all });
        return error.TestUnexpectedResult;
    }
}

test "a function of a running write is refused every write, begin and end: alone" {
    try checkAll(.nothing);
}

test "a function of a running write is refused every write, begin and end: beside a query" {
    try checkAll(.query);
}

test "a function of a running write is refused every write, begin and end: beside an open write" {
    try checkAll(.write);
}

test "a function of a running write is refused every write, begin and end: in a transaction" {
    try checkAll(.transaction);
}

test "a function of a running write is refused every write, begin and end: in a savepoint" {
    try checkAll(.savepoint);
}

fn queryWrites() !void {
    for (std.enums.values(Place)) |place| for ([_]bool{ false, true }) |transaction| for (acts[0..5]) |*one| {
        errdefer std.debug.print("{t}, in a transaction {}, {s}\n", .{ place, transaction, one.name });
        var here: Case = undefined;
        case = &here;
        try case.init(place);
        defer case.deinit();
        try case.db.exec("create table copy(id integer primary key)");
        if (c.sqlite3_create_function_v2(case.db.sqlite_db.handle, "f", 0, c.SQLITE_UTF8, null, callF, null, null, null) != c.SQLITE_OK) return error.SqliteError;
        act = one;
        hides = true;
        calls = 0;
        if (transaction) try case.db.begin();
        // It reads a table: on files, the function's savepoint is inside that read.
        try case.db.exec("select f() from other where id = 1");
        try testing.expectEqual(1, calls);
        const refused = place != .memory and !transaction and std.mem.startsWith(u8, one.name, "a savepoint");
        if (refused) try testing.expectError(error.Misuse, acted) else try acted;
        if (transaction) try case.db.commit();
        var statement = try case.db.prepare("select (select count(*) from other) + (select count(*) from copy)");
        defer statement.finalize() catch {};
        _ = try statement.step();
        try testing.expectEqual(@as(i64, if (refused) 3 else if (std.mem.endsWith(u8, one.name, "left open")) 5 else 4), statement.columnInt64(0));
    };
}

test "a function of a query may write, also through a write that it leaves open" {
    try queryWrites();
}

fn in(comptime statements: fn (*zova.Database) anyerror!void) *const fn (*zova.Database) anyerror!void {
    return struct {
        fn callback(db: *zova.Database) zova.Error!void {
            statements(db) catch return error.SqliteError;
        }
        fn run(db: *zova.Database) !void {
            try db.withSavepoint("outside", db, callback);
        }
    }.run;
}

/// What a query's function does with savepoints. Each writes row 50, but for
/// the first three.
const savepoint_acts = [_]Act{
    .{ .name = "sql savepoint", .run = text("savepoint s") },
    .{ .name = "sql savepoint, stepped", .run = stepped("/* x */ savepoint s") },
    .{ .name = "savepoint", .run = struct {
        fn run(db: *zova.Database) !void {
            try db.savepoint("s");
        }
    }.run },
    .{ .name = "sql savepoint and release", .run = text("savepoint s; insert into other values (50); release s") },
    .{ .name = "savepoint and releaseSavepoint", .run = struct {
        fn run(db: *zova.Database) !void {
            try db.savepoint("s");
            try db.exec("insert into other values (50)");
            try db.releaseSavepoint("s");
        }
    }.run },
    .{ .name = "withSavepoint", .run = in(struct {
        fn run(db: *zova.Database) !void {
            try db.exec("insert into other values (50)");
        }
    }.run), .refused = false },
    .{ .name = "withSavepoint, with savepoints inside", .run = in(struct {
        fn run(db: *zova.Database) !void {
            try db.exec("savepoint a; insert into other values (50)");
            try db.savepoint("b");
            try db.exec("insert into other values (51)");
            try db.rollbackToSavepoint("b");
        }
    }.run), .refused = false },
    .{ .name = "Zova's calls", .run = struct {
        fn run(db: *zova.Database) !void {
            try db.kvPut("n", "new", "v");
            _ = try db.putObject("an object");
            try db.createGraph("g");
            try db.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
            try db.exec("insert into other values (50)");
        }
    }.run, .refused = false },
};

const savepoints = struct {
    var one: *const Act = undefined;
    var called = false;
    var result: anyerror!void = {};
    var says_why = false;

    fn call(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
        if (!called) {
            called = true;
            filesystem.clearDetail();
            result = one.run(&case.db);
            if (result) |_| {} else |err| {
                if (filesystem.takeDetail(err)) |detail| says_why = std.mem.indexOf(u8, detail, filesystem.query_calls_this) != null;
            }
            // The function's other writes are saved each on its own.
            case.db.exec("insert into other values (60)") catch {
                result = error.TestUnexpectedResult;
            };
        }
        c.sqlite3_result_int(context, 1);
    }
};

/// Whoever reads the rows afterwards, on another handle on files.
fn querySavepoints() !void {
    var wrong: usize = 0;
    for (std.enums.values(Place)) |place| for ([_]bool{ false, true }) |transaction| for (&savepoint_acts) |*one| {
        querySavepoint(place, transaction, one) catch |err| {
            wrong += 1;
            std.debug.print("{t}, in a transaction {}, {s}: {t}\n", .{ place, transaction, one.name, err });
        };
    };
    try testing.expectEqual(0, wrong);
}

fn querySavepoint(place: Place, transaction: bool, one: *const Act) !void {
    var here: Case = undefined;
    case = &here;
    try case.init(place);
    defer case.deinit();
    const db = &case.db;
    if (c.sqlite3_create_function_v2(db.sqlite_db.handle, "f", 0, c.SQLITE_UTF8, null, savepoints.call, null, null, null) != c.SQLITE_OK) return error.SqliteError;
    savepoints.one = one;
    savepoints.called = false;
    savepoints.result = {};
    savepoints.says_why = false;
    if (transaction) try db.begin();
    try db.exec("select f() from other");
    try testing.expect(savepoints.called);
    const refused = place != .memory and !transaction and one.refused;
    if (refused) {
        try testing.expectError(error.Misuse, savepoints.result);
        try testing.expect(savepoints.says_why);
    } else try savepoints.result;
    // In memory the function's savepoint can still be open.
    try testing.expectEqual(!transaction and !(place == .memory and one.refused and !std.mem.containsAtLeast(u8, one.name, 1, "elease")), autocommit(db));
    if (!autocommit(db)) try db.commit();
    try db.exec("insert into other values (70)");
    var buffer: [40]u8 = undefined;
    const writes = !refused and !std.mem.eql(u8, one.name, "savepoint") and !std.mem.startsWith(u8, one.name, "sql savepoint,") and !std.mem.eql(u8, one.name, "sql savepoint");
    case.table = "other";
    try testing.expect(try case.holds(try std.fmt.bufPrint(&buffer, "1 2 3 {s}60 70", .{if (writes) "50 " else ""})));
}

test "#878: a query's function cannot start a savepoint on files outside a transaction, only withSavepoint" {
    try querySavepoints();
}

fn trigramInWrite() !void {
    const put = "zova_trgm_put('docs', 'd1', 'record', 'messages', '1', 'some text')";
    const delete = "zova_trgm_delete('docs', 'd0')";
    const create = "zova_trgm_create_index('more')";
    var wrong: usize = 0;
    inline for (.{ put, delete, create }) |function| inline for (.{ "", "vector_store." }) |schema| inline for (.{
        // The first two fail: one row, and the second of two.
        "insert into " ++ schema ++ "nn values (" ++ function ++ ", null)",
        "insert into " ++ schema ++ "nn values (" ++ function ++ ", 1), (1, null)",
        "update " ++ schema ++ "nn set x = " ++ function ++ ", y = null",
        "insert into " ++ schema ++ "nn values (" ++ function ++ ", 1)",
    }, 0..) |sql, i| for ([_]bool{ false, true }) |transaction| {
        var dir = membership.Dir.init();
        defer dir.deinit();
        var db = try zova.Database.create(try dir.path("main.zova"));
        defer db.deinit();
        try zova.createVectorStore(try dir.path("v.zova"));
        try db.bindVectorStore(try dir.path("v.zova"));
        try db.installExtension("trgm");
        try db.exec("select zova_trgm_create_index('docs')");
        try db.exec("select zova_trgm_put('docs', 'd0', 'record', 'messages', '0', 'older text')");
        try db.sqlite_db.exec("create table " ++ schema ++ "nn(x, y not null); insert into " ++ schema ++ "nn values (0, 0)");
        const before = try trigrams(&db);
        if (transaction) try db.begin();
        const result: anyerror!void = db.exec(sql);
        if (transaction) try db.commit();
        const after = try trigrams(&db);
        if (i == 3) {
            try result;
            try testing.expect(!std.meta.eql(before, after));
        } else {
            try testing.expectError(error.Constraint, result);
            if (!std.meta.eql(before, after)) {
                wrong += 1;
                std.debug.print("its rows stayed, in a transaction {}: {s}\n", .{ transaction, sql });
            }
        }
    };
    try testing.expectEqual(0, wrong);
}

test "Zova's trigram functions write inside a write, and go with it when it fails" {
    try trigramInWrite();
}

var trigram_result: anyerror!void = {};

fn callTrigram(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
    trigram_result = case.db.exec("select zova_trgm_put('docs', 'd1', 'record', 'messages', '1', 'some text')");
    c.sqlite3_result_int(context, 1);
}

fn trigramInFunction() !void {
    for ([_]Place{ .memory, .file, .store }) |place| for ([_]bool{ false, true }) |transaction| for ([_]bool{ false, true }) |by_write| {
        errdefer std.debug.print("{t}, in a transaction {}, called by a write {}\n", .{ place, transaction, by_write });
        var here: Case = undefined;
        case = &here;
        try case.init(place);
        defer case.deinit();
        const db = &case.db;
        try db.installExtension("trgm");
        try db.exec("select zova_trgm_create_index('docs')");
        if (c.sqlite3_create_function_v2(db.sqlite_db.handle, "f", 0, c.SQLITE_UTF8, null, callTrigram, null, null, null) != c.SQLITE_OK) return error.SqliteError;
        const before = try trigrams(db);
        if (transaction) try db.begin();
        try case.run(if (by_write) "insert into @ values (20, f())" else "select f()");
        if (transaction) try db.commit();
        try testing.expect(try case.holds(if (by_write) "1 20" else "1"));
        // The function hides the refusal; nothing of the entry is left.
        if (by_write) try testing.expectError(error.SqliteError, trigram_result) else try trigram_result;
        try testing.expectEqual(by_write, std.meta.eql(before, try trigrams(db)));
    };
}

test "a trigram function is refused in a query of a function that a write calls" {
    try trigramInFunction();
}

/// A trigger on a trigram table calls a function of the program's, which
/// writes: it is refused, whoever calls the trigram function.
fn trigramTrigger() !void {
    for ([_]bool{ false, true }) |by_write| {
        errdefer std.debug.print("called by a write {}\n", .{by_write});
        var here: Case = undefined;
        case = &here;
        try case.init(.file);
        defer case.deinit();
        const db = &case.db;
        try db.installExtension("trgm");
        try db.exec("select zova_trgm_create_index('docs')");
        if (c.sqlite3_create_function_v2(db.sqlite_db.handle, "f", 0, c.SQLITE_UTF8, null, callF, null, null, null) != c.SQLITE_OK) return error.SqliteError;
        try db.sqlite_db.exec("create temp trigger calls after insert on main._zova_ext_trgm_documents begin select f(); end");
        act = &acts[0];
        hides = true;
        calls = 0;
        const put = "zova_trgm_put('docs', 'd1', 'record', 'messages', '1', 'some text')";
        try case.run(if (by_write) "insert into @ values (20, " ++ put ++ ")" else "select " ++ put);
        try testing.expect(calls != 0);
        try testing.expectError(error.Misuse, acted);
        try testing.expectEqual(@as(i64, 1), (try trigrams(db))[1]);
        case.table = "other";
        try testing.expect(try case.holds("1 2 3"));
    }
}

test "a trigram function does not let the program's functions write" {
    try trigramTrigger();
}

fn nestedWrites() !void {
    for (&acts) |*one| if (std.mem.eql(u8, one.name, "a query whose function writes")) try check(.file, .nothing, .insert, one, true);
}

fn insertsAlone() !void {
    try check(.file, .nothing, .insert, &acts[0], true);
}

fn insertsInTransaction() !void {
    try check(.file, .transaction, .insert, &acts[0], true);
}

fn begins() !void {
    for (&acts) |*one| if (std.mem.eql(u8, one.name, "begin")) try check(.file, .nothing, .insert, one, true);
}

test "each part of the refusal is needed" {
    defer cwal.fault.mutate = "";
    var missed: usize = 0;
    for ([_]struct { []const u8, *const fn () anyerror!void }{
        .{ "function-write-allowed", insertsAlone },
        .{ "function-write-innermost", nestedWrites },
        .{ "function-write-in-transaction", insertsInTransaction },
        .{ "function-call-unchecked", begins },
        .{ "savepoint-in-query-allowed", querySavepoints },
        .{ "trigram-no-savepoint", trigramInWrite },
        .{ "trigram-under-a-query-exempt", trigramInFunction },
        .{ "trigram-covers-functions", trigramTrigger },
    }) |one| {
        cwal.fault.mutate = one[0];
        if (one[1]()) |_| {
            missed += 1;
            std.debug.print("mutation {s} is not noticed\n", .{one[0]});
        } else |_| {}
    }
    try testing.expectEqual(0, missed);
}

fn trigrams(db: *zova.Database) ![4]i64 {
    var counts: [4]i64 = undefined;
    inline for (.{ "indexes", "documents", "terms", "postings" }, &counts) |table, *count| {
        var statement = try db.prepare("select count(*) from _zova_ext_trgm_" ++ table);
        defer statement.finalize() catch {};
        _ = try statement.step();
        count.* = statement.columnInt64(0);
    }
    return counts;
}
