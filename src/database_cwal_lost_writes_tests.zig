//! Whatever loses the rows of an open or running write tells it (#841, #855,
//! #859, #860): a rollback under a write whose function hides a failed read, a
//! rollback by `OR ROLLBACK`, and the commit markers that a refused call
//! cleared. And what must not happen on the way: a handle that keeps a read
//! nobody has open (#854), and `withSavepoint` that ends a savepoint of its
//! caller. Failed allocations are in sqlite_memory_open_writes_tests.zig.
//! Built with CWAL's test hooks (build.zig: test-cwal-membership).

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal = @import("cwal/cwal.zig");
const membership = @import("database_cwal_membership_tests.zig");
const beside_write = @import("database_cwal_begin_beside_write_tests.zig");

const c = sqlite.c;
const Case = beside_write.Case;
const Place = beside_write.Place;
const autocommit = beside_write.autocommit;
const Database = zova.Database;
const testing = std.testing;

/// `error.TestUnexpectedResult` with both sides printed.
fn expectResult(want: ?anyerror, got: anyerror!void) !void {
    const has: ?anyerror = if (got) |_| null else |err| err;
    // Not `want == has`: Zig 0.17.0 compares two optional errors wrongly in a
    // Debug build for x86-64, and finds equal ones different.
    if (want) |one| {
        if (has) |other| if (one == other) return;
    } else if (has == null) return;
    std.debug.print("got {any}, not {any}\n", .{ has, want });
    return error.TestUnexpectedResult;
}

fn textOf(db: *Database, sql: [:0]const u8, buffer: []u8) ![]const u8 {
    var statement = try db.prepare(sql);
    defer statement.finalize() catch {};
    try testing.expectEqual(.row, try statement.step());
    return std.fmt.bufPrint(buffer, "{s}", .{statement.columnText(0)});
}

/// Step to the end and finalize: whether the write says that it is saved.
fn end(statement: *sqlite.Statement) !void {
    errdefer statement.finalize() catch {};
    while (try statement.step() == .row) {}
    try statement.finalize();
}

// A function that only reads.

const Outer = enum { insert, insert_strict, update, delete, trigger, update_trigger, aggregate, fts, fts_trigger, create, create_empty, index, reindex };

const reading = struct {
    var db: *Database = undefined;
    var hides = true;
    var calls: usize = 0;
    var failed: ?anyerror = null;
    /// After the failed read, the end of the write that calls this still
    /// decides, and not the end of a transaction of the caller.
    var write_decides = false;

    /// Reads a table that isn't in the page cache; the read fails.
    fn call(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
        calls += 1;
        if (calls == 1) {
            cwal.fault.fail_tag = "read-db,read-wal";
            cwal.fault.fail_seen = 0;
            cwal.fault.fail_at = 1;
            db.exec("select sum(length(x)) from big") catch |err| {
                failed = err;
            };
            write_decides = sqlite.runningWrite(db.sqlite_db.handle) != null;
            cwal.fault.fail_tag = null;
            cwal.fault.fail_at = 0;
            if (!hides) return c.sqlite3_result_error(context, "passed on", -1);
        }
        c.sqlite3_result_int(context, 1);
    }

    fn step(_: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {}

    fn final(context: ?*c.sqlite3_context) callconv(.c) void {
        call(context, 0, null);
    }
};

/// `@` is the schema of the table.
fn inSchema(store: bool, sql: []const u8, buffer: []u8) [:0]const u8 {
    var out = std.Io.Writer.fixed(buffer);
    for (sql) |byte| if (byte == '@') out.writeAll(if (store) "vector_store." else "") catch unreachable else out.writeByte(byte) catch unreachable;
    out.writeByte(0) catch unreachable;
    return buffer[0 .. out.end - 1 :0];
}

fn ignoreRow(_: ?*anyopaque, _: c_int, _: [*c]const u8, _: [*c]const u8, _: c.sqlite3_int64) callconv(.c) void {}

fn readFails(store: bool, transaction: bool, outer: Outer, hides: bool, hook: bool) !void {
    var dir = membership.Dir.init();
    defer dir.deinit();
    var buffer: [900]u8 = undefined;
    {
        var db = try Database.create(try dir.path("main.zova"));
        defer db.deinit();
        try zova.createVectorStore(try dir.path("v.zova"));
        try db.bindVectorStore(try dir.path("v.zova"));
        try db.exec("create table big(x); with recursive n(i) as (values(1) union all select i + 1 from n where i < 50) insert into big select zeroblob(3000) from n; create virtual table words using fts5(x); create table k(id integer primary key, r); create trigger tk after insert on k begin insert into words(rowid, x) values (new.id, 'a'); end");
        try db.sqlite_db.exec(inSchema(store, "create table @g(id integer primary key, r); create table @h(id integer primary key, r); create table @log(x); create table @s(id integer primary key, r integer) strict, without rowid; create table @u(id integer primary key, r); insert into @u values (1, 1), (2, 1); insert into @h values (1, 1), (2, 1), (3, 1); create trigger @ti after insert on h begin insert into log values (new.id); end; create trigger @tu after update on h begin insert into log values (new.id); end", &buffer));
    }
    var db = try Database.open(try dir.path("main.zova"));
    defer db.deinit();
    if (c.sqlite3_create_function_v2(db.sqlite_db.handle, "f", 0, c.SQLITE_UTF8, null, reading.call, null, null, null) != c.SQLITE_OK) return error.SqliteError;
    if (c.sqlite3_create_function_v2(db.sqlite_db.handle, "ag", 1, c.SQLITE_UTF8, null, null, reading.step, reading.final, null) != c.SQLITE_OK) return error.SqliteError;
    if (c.sqlite3_create_function_v2(db.sqlite_db.handle, "d", 0, c.SQLITE_UTF8 | c.SQLITE_DETERMINISTIC, null, reading.call, null, null, null) != c.SQLITE_OK) return error.SqliteError;
    // With one, as change tracking has, SQLite looks at more of a statement.
    if (hook) _ = c.sqlite3_update_hook(db.sqlite_db.handle, ignoreRow, null);
    reading.calls = 1;
    if (outer == .reindex) try db.exec(inSchema(store, "create index @made on h(r + d())", &buffer));
    reading.db = &db;
    reading.hides = hides;
    reading.calls = 0;
    reading.failed = null;
    const next = "insert into @g values (40, 1)";
    if (transaction) {
        try db.begin();
        try db.exec(inSchema(store, "insert into @g values (5, 1)", &buffer));
    }
    const result = db.exec(inSchema(store, switch (outer) {
        .insert => "insert into @g values (20, 1), (21, f()), (22, 1)",
        .insert_strict => "insert into @s values (21, f()), (22, 1)",
        .update => "update @u set r = 1 + f()",
        .delete => "delete from @h where f() = 1",
        .trigger => "insert into @h values (20, 1), (21, f()), (22, 1)",
        .update_trigger => "update @h set r = r + f()",
        .aggregate => "insert into @h select 19 + value, ag(value) from (select 1 as value union all select 2) group by value",
        .fts => "insert into words(rowid, x) values (20, 'a'), (21, f()), (22, 'b')",
        .fts_trigger => "insert into k values (20, 1), (21, f()), (22, 1)",
        .create => "create table @made as select 20 as id union all select f()",
        // These three go on without a row that a cursor would write.
        .create_empty => "create table @made as select f() as id where f() = 0",
        .index => "create index @made on h(r) where d() = 0",
        .reindex => "reindex @made",
    }, &buffer));
    try testing.expect(reading.failed != null);
    try testing.expectEqual(!transaction, reading.write_decides);
    try expectResult(if (hides) error.Conflict else error.SqliteError, result);
    // It stops, and does not start over.
    switch (outer) {
        .insert, .insert_strict, .update, .delete => try testing.expectEqual(1, reading.calls),
        else => {},
    }
    try testing.expect(autocommit(&db));
    if (transaction) {
        try expectResult(error.Conflict, db.exec(inSchema(store, next, &buffer)));
        try expectResult(error.Conflict, db.commit());
        try db.rollback();
    }
    try db.exec(inSchema(store, next, &buffer));
    if (outer == .reindex) try db.exec(inSchema(store, "drop index @made", &buffer));

    var other = try Database.openWithOptions(try dir.path("main.zova"), .{ .busy_timeout_ms = 100 });
    defer other.deinit();
    var seen: [200]u8 = undefined;
    try testing.expectEqualStrings("g 40 h 1:1 2:1 3:1 s 0 u 2 log 0 k 0 words 0", try textOf(&other, inSchema(store, "select 'g ' || (select group_concat(id, ' ') from @g) || ' h ' || (select group_concat(id || ':' || r, ' ') from @h) || ' s ' || (select count(*) from @s) || ' u ' || (select sum(r) from @u) || ' log ' || (select count(*) from @log) || ' k ' || (select count(*) from k) || ' words ' || (select count(*) from words)", &buffer), &seen));
    try testing.expectError(error.SqliteError, other.exec(inSchema(store, "select * from @made", &buffer)));
    try other.exec("insert into words(words) values ('integrity-check')");
    try membership.expectHealthy(&other);
}

test "#859: a write whose function hides a failed read that rolled everything back ends with Conflict" {
    var wrong: usize = 0;
    var all: usize = 0;
    for ([_]bool{ false, true }) |store| for ([_]bool{ false, true }) |transaction| for (std.enums.values(Outer)) |outer| for ([_]bool{ true, false }) |hides| for ([_]bool{ false, true }) |hook| {
        all += 1;
        readFails(store, transaction, outer, hides, hook) catch |err| {
            wrong += 1;
            std.debug.print("{t}, in a store {}, in a transaction {}, hidden {}, with a hook {}: {t}\n", .{ outer, store, transaction, hides, hook, err });
        };
    };
    if (wrong != 0) {
        std.debug.print("{d} of {d} are wrong\n", .{ wrong, all });
        return error.TestUnexpectedResult;
    }
}

fn queryReadFails() !void {
    var wrong: usize = 0;
    for ([_]bool{ false, true }) |transaction| for ([_]bool{ false, true }) |rows_left| {
        errdefer std.debug.print("in a transaction {}, the query has rows left {}\n", .{ transaction, rows_left });
        var dir = membership.Dir.init();
        defer dir.deinit();
        {
            var db = try Database.create(try dir.path("main.zova"));
            defer db.deinit();
            try db.exec("create table big(x); with recursive n(i) as (values(1) union all select i + 1 from n where i < 50) insert into big select zeroblob(3000) from n; create table t(id integer primary key); create table p(id integer primary key); insert into p values (1), (2), (3)");
        }
        var db = try Database.open(try dir.path("main.zova"));
        defer db.deinit();
        if (c.sqlite3_create_function_v2(db.sqlite_db.handle, "f", 0, c.SQLITE_UTF8, null, reading.call, null, null, null) != c.SQLITE_OK) return error.SqliteError;
        reading.db = &db;
        reading.hides = true;
        reading.calls = 0;
        reading.failed = null;
        if (transaction) try db.begin();
        var writes: [2]sqlite.Statement = undefined;
        for (&writes, [_][:0]const u8{ "insert into t values (1), (2) returning id", "insert into t values (3), (4) returning id" }) |*write, sql| {
            write.* = try db.prepare(sql);
            try testing.expectEqual(.row, try write.step());
        }
        var query = try db.prepare("select f() from p");
        // Whatever the query itself says: its rows are what they were.
        _ = query.step() catch {};
        try testing.expect(reading.failed != null);
        if (!rows_left) query.finalize() catch {};
        for (&writes, 1..) |*write, i| expectResult(error.Conflict, end(write)) catch {
            wrong += 1;
            std.debug.print("in a transaction {}, the query has rows left {}: write {d}\n", .{ transaction, rows_left, i });
        };
        if (transaction) {
            expectResult(error.Conflict, db.exec("insert into t values (40)")) catch {
                wrong += 1;
                std.debug.print("the next write, the query has rows left {}\n", .{rows_left});
            };
            try db.rollback();
        }
        if (rows_left) query.finalize() catch {};
        // Nobody is left who holds a lock or a read.
        var other = try Database.openWithOptions(try dir.path("main.zova"), .{ .busy_timeout_ms = 100 });
        defer other.deinit();
        try other.exec("insert into t values (50)");
        try db.exec("insert into t values (51)");
        var seen: [60]u8 = undefined;
        try testing.expectEqualStrings("50 51", try textOf(&other, "select group_concat(id, ' ') from t", &seen));
    };
    try testing.expectEqual(0, wrong);
}

test "a failed read in a function of a query takes the open writes and the transaction with it" {
    try queryReadFails();
}

/// Two writes are open, and opening a blob rolls everything back: no statement
/// of the caller fails there, so nothing else says that both are lost.
fn blobFailsBesideWrites() !void {
    var at: usize = 1;
    while (true) : (at += 1) {
        errdefer std.debug.print("read {d}\n", .{at});
        var dir = membership.Dir.init();
        defer dir.deinit();
        {
            var db = try Database.create(try dir.path("main.zova"));
            defer db.deinit();
            try db.exec("create table t(id integer primary key); create table b(id integer primary key, x blob)");
            try db.exec("with recursive n(i) as (values (1) union all select i + 1 from n where i < 50) insert into b select i, zeroblob(3000) from n");
        }
        var db = try Database.open(try dir.path("main.zova"));
        defer db.deinit();
        try db.sqlite_db.exec("pragma cache_size = 1");
        var writes: [2]sqlite.Statement = undefined;
        for (&writes, [_][:0]const u8{ "insert into t values (1), (2) returning id", "insert into t values (3), (4) returning id" }) |*write, sql| {
            write.* = try db.prepare(sql);
            try testing.expectEqual(.row, try write.step());
        }
        cwal.fault.fail_tag = "read-db,read-wal";
        cwal.fault.fail_seen = 0;
        cwal.fault.fail_at = at;
        const opened: anyerror!sqlite.Blob = sqlite.Blob.open(&db.sqlite_db, "main", "b", "x", 40);
        const reached = cwal.fault.fail_seen >= at;
        cwal.fault.fail_tag = null;
        cwal.fault.fail_at = 0;
        if (opened) |blob| {
            var open = blob;
            open.deinit();
        } else |_| {}
        var ends: [2]anyerror!void = undefined;
        for (&writes, &ends) |*write, *one| one.* = end(write);
        for (ends) |one| try expectResult(if (reached) error.Conflict else null, one);
        var other = try Database.open(try dir.path("main.zova"));
        defer other.deinit();
        var seen: [60]u8 = undefined;
        try testing.expectEqualStrings(if (reached) "0" else "4", try textOf(&other, "select count(*) from t", &seen));
        if (!reached) return testing.expect(at > 1);
        try testing.expect(std.meta.isError(opened));
        // Nobody had a transaction open: the handle goes on.
        try db.exec("insert into t values (5)");
    }
}

/// A read that fails on the disk takes the open write with it. Reading a column
/// of the write's row afterwards shortens the code that the write was marked
/// with, as a handle has no extended codes.
fn lostWriteReadsColumn(transaction: bool, column: bool, reset: bool) !void {
    var dir = membership.Dir.init();
    defer dir.deinit();
    {
        var db = try Database.create(try dir.path("main.zova"));
        defer db.deinit();
        try db.exec("create table g(id integer primary key, r); create table big(x); with recursive n(i) as (values(1) union all select i + 1 from n where i < 50) insert into big select zeroblob(3000) from n");
    }
    var db = try Database.open(try dir.path("main.zova"));
    defer db.deinit();
    if (transaction) {
        try db.begin();
        try db.exec("insert into g values (1, 'a')");
    }
    var write = try db.prepare("insert into g values (2, 'b'), (3, 'c'), (4, 'd') returning id, r");
    {
        errdefer write.finalize() catch {};
        try testing.expectEqual(.row, try write.step());
        cwal.fault.fail_tag = "read-db,read-wal";
        cwal.fault.fail_seen = 0;
        cwal.fault.fail_at = 1;
        const read = db.exec("select sum(length(x)) from big");
        cwal.fault.fail_tag = null;
        cwal.fault.fail_at = 0;
        try expectResult(error.SqliteError, read);
        try testing.expect(autocommit(&db));
        if (column) try testing.expectEqualStrings("b", write.columnText(1));
    }
    const result = if (reset) write.finalize() else end(&write);
    if (transaction) {
        try expectResult(error.Conflict, db.commit());
        try db.rollback();
    }
    var other = try Database.open(try dir.path("main.zova"));
    defer other.deinit();
    var seen: [20]u8 = undefined;
    try testing.expectEqualStrings("0", try textOf(&other, "select count(*) from g", &seen));
    try expectResult(error.Conflict, result);
    try membership.expectHealthy(&other);
}

test "#935: a write that lost its rows to a failed read says so after a column of its row was read" {
    var failed = false;
    for ([_]bool{ false, true }) |transaction| for ([_]bool{ false, true }) |column| for ([_]bool{ false, true }) |reset| {
        lostWriteReadsColumn(transaction, column, reset) catch |err| {
            std.debug.print("transaction {}, column {}, reset {}: {any}\n", .{ transaction, column, reset, err });
            failed = true;
        };
    };
    try testing.expect(!failed);
}

test "a blob that cannot be opened for a failed read takes both open writes with it, and they say so" {
    try blobFailsBesideWrites();
}

fn prepareFails() !void {
    var wrong: usize = 0;
    for ([_]bool{ false, true }) |blob| {
        var at: usize = 1;
        while (true) : (at += 1) {
            errdefer std.debug.print("a blob {}, read {d}\n", .{ blob, at });
            var dir = membership.Dir.init();
            defer dir.deinit();
            {
                var db = try Database.create(try dir.path("main.zova"));
                defer db.deinit();
                try db.exec("create table t(id integer primary key, x blob); insert into t values (1, x'01')");
            }
            var db = try Database.open(try dir.path("main.zova"));
            defer db.deinit();
            try db.sqlite_db.exec("pragma cache_size = 1");
            try db.begin();
            try db.exec("insert into t values (5, null)");
            // SQLite reads the definitions of the tables again after this.
            try db.exec("savepoint s; create table extra(x); rollback to s; release s");
            cwal.fault.fail_tag = "read-db,read-wal";
            cwal.fault.fail_seen = 0;
            cwal.fault.fail_at = at;
            const result: anyerror!void = if (blob) one: {
                var open = sqlite.Blob.open(&db.sqlite_db, "main", "t", "x", 1) catch |err| break :one err;
                open.deinit();
            } else one: {
                var statement = db.prepare("select x from t") catch |err| break :one err;
                statement.finalize() catch {};
            };
            const reached = cwal.fault.fail_seen >= at;
            cwal.fault.fail_tag = null;
            cwal.fault.fail_at = 0;
            if (!reached) {
                try testing.expect(at > 1);
                try db.rollback();
                break;
            }
            try testing.expect(std.meta.isError(result));
            const next: anyerror!void = db.exec("insert into t values (6, null)");
            const committed: anyerror!void = db.commit();
            expectResult(error.Conflict, next) catch {
                wrong += 1;
                std.debug.print("a blob {}, read {d}: {any}, the next write {any}, commit {any}\n", .{ blob, at, result, next, committed });
            };
            expectResult(error.Conflict, committed) catch {
                wrong += 1;
            };
            db.rollback() catch {};
            var other = try Database.open(try dir.path("main.zova"));
            defer other.deinit();
            var seen: [40]u8 = undefined;
            const rows = try textOf(&other, "select group_concat(id, ' ') from t", &seen);
            if (!std.mem.eql(u8, rows, "1")) wrong += 1;
        }
    }
    try testing.expectEqual(0, wrong);
}

test "a statement that cannot be prepared for a failed read takes the transaction with it, and says so" {
    try prepareFails();
}

// Two open writes.

fn rolledBackByAnother() !void {
    var wrong: usize = 0;
    for (std.enums.values(Place)) |place| for ([_]bool{ false, true }) |transaction| for ([_]bool{ false, true }) |raise| for ([_]bool{ false, true }) |second_first| {
        var case: Case = undefined;
        try case.init(place);
        defer case.deinit();
        const db = &case.db;
        try db.exec("create table z(id integer primary key); insert into z values (1); create trigger tz before insert on z when new.id = 99 begin select raise(rollback, 'r'); end");
        if (transaction) try db.begin();
        var writes = [2]sqlite.Statement{
            try case.open("insert into other values (20), (21) returning id"),
            try case.open("insert into @ values (30, 1), (31, 1) returning id"),
        };
        try testing.expectError(error.Constraint, db.exec(if (raise) "insert into z values (99)" else "insert or rollback into z values (1)"));
        try testing.expect(autocommit(db));
        // In memory and in a transaction it is SQLite's rule: they end well.
        const want: ?anyerror = if (place == .memory or transaction) null else error.Conflict;
        for ([_]usize{ @intFromBool(second_first), @intFromBool(!second_first) }) |i| {
            expectResult(want, end(&writes[i])) catch {
                wrong += 1;
                std.debug.print("{t}, in a transaction {}, raise {}: write {d}\n", .{ place, transaction, raise, i + 1 });
            };
        }
        try case.run("insert into @ values (40, 1)");
        try testing.expect(try case.holds("1 40"));
    };
    try testing.expectEqual(0, wrong);
}

test "OR ROLLBACK and RAISE(ROLLBACK) beside two open writes: on files both say Conflict" {
    try rolledBackByAnother();
}

fn endsNothing() !void {
    const Call = enum { nothing, commit, sql_commit, release, sql_release, rollback, sql_rollback };
    var wrong: usize = 0;
    for (std.enums.values(Call)) |call| for ([_]bool{ false, true }) |beside_query| {
        var case: Case = undefined;
        try case.init(.store);
        defer case.deinit();
        const db = &case.db;
        // Its hidden read switches autocommit off.
        var query: ?sqlite.Statement = if (beside_query) try case.open("select id from other") else null;
        defer if (query) |*statement| statement.finalize() catch {};
        var write = try case.open("insert into other values (20), (21) returning id");
        try case.run("insert into @ values (30, 1)");
        const result: anyerror!void = switch (call) {
            .nothing => {},
            .commit => db.commit(),
            .sql_commit => db.exec("commit"),
            .release => db.releaseSavepoint("nosuch"),
            .sql_release => db.exec("release nosuch"),
            .rollback => db.rollback(),
            .sql_rollback => db.exec("rollback"),
        };
        if (call != .nothing) try testing.expect(std.meta.isError(result));
        const ended = end(&write);
        if (query) |*statement| try statement.finalize();
        query = null;
        const kept = try case.holds("1 30");
        case.table = "other";
        const rows = try case.holds("1 2 3 20 21");
        if (!std.meta.isError(ended) and kept and rows) continue;
        wrong += 1;
        std.debug.print("{t}, beside a query {}: the write ends with {any}, its rows are there: {}, those of the write beside it: {}\n", .{ call, beside_query, ended, rows, kept });
    };
    try testing.expectEqual(0, wrong);
}

test "#855: a call that ends no transaction leaves an open write on two files as it is" {
    try endsNothing();
}

fn refusedCommit() !void {
    const End = enum { commit, sql_commit, release, sql_release };
    var wrong: usize = 0;
    for (std.enums.values(End)) |how| for ([_]bool{ false, true }) |query_open| for ([_]bool{ false, true }) |committed| {
        errdefer std.debug.print("{t}, the query is open {}, the other has committed {}\n", .{ how, query_open, committed });
        var case: Case = undefined;
        try case.init(.store);
        defer case.deinit();
        const db = &case.db;
        try db.sqlite_db.setBusyTimeout(10);
        var other = try Database.open(try case.dir.path("main.zova"));
        defer other.deinit();
        if (how == .release or how == .sql_release) try db.savepoint("s") else try db.begin();
        // It reads main and writes the store.
        var query: ?sqlite.Statement = try case.open("select id from other");
        defer if (query) |*statement| statement.finalize() catch {};
        if (!query_open) {
            try query.?.finalize();
            query = null;
        }
        try case.run("insert into @ values (20, 1)");
        try other.begin();
        try other.exec("insert into other values (90)");
        if (committed) try other.commit();
        try expectResult(if (committed) error.Conflict else error.Busy, switch (how) {
            .commit => db.commit(),
            .sql_commit => db.exec("commit"),
            .release => db.releaseSavepoint("s"),
            .sql_release => db.exec("release s"),
        });
        for ([_][]const u8{ "insert into @ values (21, 1)", "select count(*) from @", "begin", "savepoint t", "commit" }) |sql| expectResult(error.Conflict, case.run(sql)) catch {
            wrong += 1;
            std.debug.print("{t}, the query is open {}, the other has committed {}: {s}\n", .{ how, query_open, committed, sql });
        };
        expectResult(null, db.rollback()) catch {
            wrong += 1;
        };
        if (!committed) try other.rollback();
        if (query) |*statement| statement.finalize() catch {};
        query = null;
        // Neither the transaction nor what followed it is there, and it can run again.
        if (!try case.holds("1")) wrong += 1;
        try db.begin();
        try case.run("insert into @ values (30, 1)");
        try db.commit();
    };
    try testing.expectEqual(0, wrong);
}

test "#866: after a commit that another handle's transaction refuses, nothing is saved until the rollback" {
    try refusedCommit();
}

/// Calls of Zova's that start and end a transaction of their own.
const OwnCall = enum {
    kv_put,
    kv_put_many,
    put_object,
    create_collection,
    put_vector,
    put_node,
    with_savepoint,
    install_extension,

    fn run(self: OwnCall, db: *Database) anyerror!void {
        switch (self) {
            .kv_put => try db.kvPut("n", "k", "v"),
            .kv_put_many => try db.kvPutMany("n", &.{ .{ .key = "a", .value = "1" }, .{ .key = "b", .value = "2" } }),
            .put_object => _ = try db.putObject("an object"),
            .create_collection => try db.createVectorCollection("more", .{ .dimensions = 2, .metric = .l2 }),
            .put_vector => try db.putVector("have", "v", .{ .f32 = &.{ 1, 2 } }),
            .put_node => try db.putGraphNode(.{ .graph_name = "g", .node_id = "n", .kind = "k" }),
            .with_savepoint => {
                var context: Callback = .{ .db = db, .does = .nothing, .fails = false };
                try db.withSavepoint("s", &context, Callback.run);
            },
            .install_extension => try db.installExtension("trgm"),
        }
    }
};

/// Whatever fails in such a call, a program that began no transaction needs
/// no `rollback` after it.
fn ownCallFails() !void {
    var wrong: usize = 0;
    var failures: usize = 0;
    for ([_][]const u8{ "write-wal,write-marker", "read-db,read-wal" }) |tag| for (std.enums.values(OwnCall)) |call| {
        var at: usize = 1;
        while (true) : (at += 1) {
            errdefer std.debug.print("{t}, {s} {d}\n", .{ call, tag, at });
            var dir = membership.Dir.init();
            defer dir.deinit();
            {
                var db = try Database.create(try dir.path("main.zova"));
                defer db.deinit();
                try zova.createVectorStore(try dir.path("v.zova"));
                try db.bindVectorStore(try dir.path("v.zova"));
                try db.createVectorCollection("have", .{ .dimensions = 2, .metric = .l2 });
                try db.createGraph("g");
                try db.exec("create table other(id integer primary key)");
            }
            var db = try Database.open(try dir.path("main.zova"));
            defer db.deinit();
            cwal.fault.fail_tag = tag;
            cwal.fault.fail_seen = 0;
            cwal.fault.fail_at = at;
            const result = call.run(&db);
            const reached = cwal.fault.fail_seen >= at;
            cwal.fault.fail_tag = null;
            cwal.fault.fail_at = 0;
            if (!reached) {
                try result;
                break;
            }
            if (!std.meta.isError(result)) continue;
            failures += 1;
            const next: anyerror!void = db.exec("insert into other values (60)");
            const again: anyerror!void = call.run(&db);
            if (autocommit(&db) and !std.meta.isError(next) and !std.meta.isError(again)) continue;
            wrong += 1;
            std.debug.print("{t}, {s} {d}: {any}, the next write {any}, the call again {any}\n", .{ call, tag, at, result, next, again });
        }
    };
    try testing.expect(failures != 0);
    try testing.expectEqual(0, wrong);
}

test "a call of Zova's that fails outside a transaction leaves the handle usable" {
    try ownCallFails();
}

// The read of a query.

fn lastQueryEnds() !void {
    var wrong: usize = 0;
    for ([_][:0]const u8{ "create table u(id, lo, hi)", "create virtual table u using rtree(id, lo, hi)", "create virtual table u using fts5(id, lo, hi)" }, [_][]const u8{ "table", "R-Tree", "full-text" }) |create, name| {
        for ([_]bool{ true, false }) |first_ends_first| for ([_]bool{ false, true }) |deletes| {
            var case: Case = undefined;
            try case.init(.file);
            defer case.deinit();
            const db = &case.db;
            try db.exec(create);
            try db.exec("insert into u values (7, 1, 2)");
            var queries = [2]sqlite.Statement{ try case.open("select id from other"), try case.open("select id from other") };
            try db.exec(if (deletes) "delete from u where id = 7" else "insert into u values (8, 1, 2)");
            for ([_]usize{ @intFromBool(!first_ends_first), @intFromBool(first_ends_first) }) |i| try queries[i].finalize();
            var other = try Database.openWithOptions(try case.dir.path("main.zova"), .{ .busy_timeout_ms = 50 });
            defer other.deinit();
            expectResult(null, other.exec("insert into other values (50)")) catch {
                wrong += 1;
                std.debug.print("{s}, the first query ends first {}, a delete {}\n", .{ name, first_ends_first, deletes });
                continue;
            };
            // And this handle sees it.
            case.table = "other";
            try testing.expect(try case.holds("1 2 3 50"));
        };
    }
    try testing.expectEqual(0, wrong);
}

test "#854: when the last query of the caller ends, another handle can write" {
    try lastQueryEnds();
}

fn blobStaysOpen() !void {
    var wrong: usize = 0;
    for ([_]bool{ false, true }) |blob_first| for ([_]bool{ false, true }) |writes| for ([_]bool{ false, true }) |closes| {
        var case: Case = undefined;
        try case.init(.file);
        defer case.deinit();
        const db = &case.db;
        try db.exec("create table b(id integer primary key, x blob); insert into b values (1, x'0102')");
        var blob = if (blob_first) try sqlite.Blob.open(&db.sqlite_db, "main", "b", "x", 1) else null;
        var query = try case.open("select id from other");
        if (!blob_first) blob = try sqlite.Blob.open(&db.sqlite_db, "main", "b", "x", 1);
        defer if (blob) |*open| open.deinit();
        if (writes) try db.exec("insert into other values (20)");
        try query.finalize();
        if (closes) try blob.?.close();
        var other = try Database.openWithOptions(try case.dir.path("main.zova"), .{ .busy_timeout_ms = 50 });
        defer other.deinit();
        expectResult(null, other.exec("insert into other values (50)")) catch {
            wrong += 1;
            std.debug.print("the blob opens first {}, a write {}, the blob is closed {}\n", .{ blob_first, writes, closes });
            continue;
        };
        if (!closes) {
            var bytes: [2]u8 = undefined;
            try blob.?.read(&bytes, 0);
            try testing.expectEqualSlices(u8, &.{ 1, 2 }, &bytes);
            try blob.?.close();
        }
        // The handle reads and writes the newest rows again.
        case.table = "other";
        try testing.expect(try case.holds(if (writes) "1 2 3 20 50" else "1 2 3 50"));
        try db.exec("insert into other values (60)");
    };
    try testing.expectEqual(0, wrong);
}

test "#854: an open blob does not keep the read of a query that ended" {
    try blobStaysOpen();
}

// Which error.

fn keepsRows() !void {
    var wrong: usize = 0;
    for ([_][:0]const u8{
        "insert or fail into t values (50), (51), (1)",
        "insert into t values (50), (51), (99)",
        "insert into t values (50), (51), (1)",
    }, 0..) |sql, i| for ([_]bool{ false, true }) |conflicts| {
        var dir = membership.Dir.init();
        defer dir.deinit();
        var db = try Database.create(try dir.path("main.zova"));
        defer db.deinit();
        inline for (.{ zova.createVectorStore, zova.createGraphStore }, .{ Database.bindVectorStore, Database.bindGraphStore }, .{ "v.zova", "g.zova" }) |create, bind, name| {
            try create(try dir.path(name));
            try bind(&db, try dir.path(name));
        }
        try db.sqlite_db.exec("create table t(id integer primary key); insert into t values (1); create table p(x); insert into p values (1), (2); create table graph_store.w(x); create trigger r before insert on t when new.id = 99 begin select raise(fail, 'r'); end");
        var other = try Database.open(try dir.path("main.zova"));
        defer other.deinit();
        var query = try db.prepare("select x from p");
        defer query.finalize() catch {};
        try testing.expectEqual(.row, try query.step());
        if (conflicts) try other.sqlite_db.exec("insert into graph_store.w values (1)");
        // The third undoes its rows itself: nothing is left to refuse.
        const refused = conflicts and i < 2;
        const result = db.exec(sql);
        var buffer: [60]u8 = undefined;
        const rows = try textOf(&other, "select group_concat(id, ' ') from (select id from t order by id)", &buffer);
        try testing.expectEqualStrings(if (refused or i == 2) "1" else "1 50 51", rows);
        expectResult(if (refused) error.Conflict else error.Constraint, result) catch {
            wrong += 1;
            std.debug.print("{s}\n", .{sql});
        };
    };
    try testing.expectEqual(0, wrong);
}

test "#860: OR FAIL whose rows cannot be saved says Conflict, not Constraint" {
    try keepsRows();
}

// `withSavepoint`.

const Callback = struct {
    db: *Database,
    does: Does,
    fails: bool,

    const Does = enum { nothing, releases_its_own, replaces_its_own, leaves_another };

    fn run(self: *Callback) zova.Error!void {
        try self.db.exec("insert into other values (20)");
        switch (self.does) {
            .nothing => {},
            .releases_its_own => try self.db.releaseSavepoint("s"),
            .replaces_its_own, .leaves_another => {
                if (self.does == .replaces_its_own) try self.db.exec("release s");
                try self.db.savepoint("s");
                try self.db.exec("insert into other values (21)");
            },
        }
        if (self.fails) return error.Constraint;
    }
};

fn sameSavepointName() !void {
    var wrong: usize = 0;
    for ([_]Place{ .memory, .file }) |place| for ([_]bool{ false, true }) |begins| for (std.enums.values(Callback.Does)) |does| for ([_]bool{ false, true }) |fails| {
        var case: Case = undefined;
        try case.init(place);
        defer case.deinit();
        case.table = "other";
        const db = &case.db;
        if (begins) try db.begin();
        try db.savepoint("s");
        try case.run("insert into @ values (10)");
        var context: Callback = .{ .db = db, .does = does, .fails = fails };
        const result = db.withSavepoint("s", &context, Callback.run);
        const failed = std.meta.isError(result);
        // What a released savepoint held stays in the caller's transaction.
        const rows = switch (does) {
            .nothing => if (fails) "1 2 3 10" else "1 2 3 10 20",
            .releases_its_own => "1 2 3 10 20",
            // Its own `s` is left open, as any savepoint that it leaves.
            .replaces_its_own => "1 2 3 10 20 21",
            .leaves_another => if (fails) "1 2 3 10" else "1 2 3 10 20 21",
        };
        const right = failed == (fails or does == .releases_its_own or does == .replaces_its_own) and try case.holds(rows);
        if (does == .replaces_its_own and db.sqlite_db.savepointDepth("s") > 1) db.releaseSavepoint("s") catch {};
        // The caller's own savepoint still undoes the caller's row.
        const undone: anyerror!void = db.rollbackToSavepoint("s");
        const kept = !std.meta.isError(undone) and try case.holds("1 2 3");
        if (right and kept) {
            try db.releaseSavepoint("s");
            if (begins) try db.commit();
            try testing.expect(autocommit(db));
            continue;
        }
        wrong += 1;
        std.debug.print("{t}, begin first {}, the callback {t}, fails {}: {any}, its rows are right {}, the caller's savepoint is there {}\n", .{ place, begins, does, fails, result, right, kept });
    };
    try testing.expectEqual(0, wrong);
}

test "withSavepoint leaves the caller's savepoint of the same name alone" {
    try sameSavepointName();
}

const Part = enum { insert, returning, trigger, beside_open_write };

/// A read of an R-Tree's inside the write fails and rolls everything back, and
/// SQLite does not stop the write: the rows from before it are gone. None of
/// the write is saved then, and it fails with `Conflict` (#883).
fn partIsLost(part: Part) !void {
    var lost: usize = 0;
    for ([_][:0]const u8{ "read-db", "read-wal" }) |tag| {
        var at: usize = 4;
        while (true) : (at += 5) {
            errdefer std.debug.print("{t}, {s} {d}\n", .{ part, tag, at });
            var dir = membership.Dir.init();
            defer dir.deinit();
            const main = try dir.path("main.zova");
            try membership.createSet(main, try dir.path("store.zova"));
            var db = try Database.open(main);
            defer db.deinit();
            try db.exec("create virtual table r using rtree(id, x0, x1); create table log(x); create table k(i); create trigger tk after insert on k begin insert into r values (new.i, new.i, new.i + 1); end");
            try db.sqlite_db.exec("pragma main.cache_size = 5");
            try db.exec("with recursive n(i) as (values(200) union all select i + 1 from n where i < 900) insert into r select i, i, i + 1 from n");
            if (std.mem.eql(u8, tag, "read-db")) _ = try db.checkpoint(.truncate);
            _ = c.sqlite3_db_release_memory(db.sqlite_db.handle);

            var open: ?sqlite.Statement = null;
            if (part == .beside_open_write) {
                open = try db.prepare("insert into log values ('open'), ('open') returning x");
                try testing.expectEqual(.row, try open.?.step());
            }
            cwal.fault.fail_seen = 0;
            cwal.fault.fail_at = at;
            cwal.fault.fail_tag = tag;
            const rows = "with recursive n(i) as (values(100) union all select i + 1 from n where i < 180) insert into ";
            const result: anyerror!void = one: {
                var write = db.prepare(switch (part) {
                    .insert, .beside_open_write => rows ++ "r select i, i, i + 1 from n",
                    .returning => rows ++ "r select i, i, i + 1 from n returning id",
                    .trigger => rows ++ "k select i from n",
                }) catch |err| break :one err;
                break :one end(&write);
            };
            const reached = cwal.fault.fail_seen >= at;
            cwal.fault.fail_tag = null;
            cwal.fault.fail_at = 0;
            const opened: anyerror!void = if (open) |*statement| end(statement) else {};
            if (!reached) {
                try result;
                try opened;
                break;
            }

            var other = try Database.open(main);
            defer other.deinit();
            var seen: [40]u8 = undefined;
            const saved = try std.fmt.parseInt(usize, try textOf(&other, "select count(*) from r where id < 200", &seen), 10);
            try testing.expect(saved == 0 or saved == 81);
            if (saved == 0) try testing.expect(std.meta.isError(result));
            if (result) |_| {} else |err| if (err == error.Conflict) {
                try testing.expectEqual(0, saved);
                lost += 1;
            }
            if (open != null) {
                const kept = std.mem.eql(u8, try textOf(&other, "select count(*) from log", &seen), "2");
                try testing.expectEqual(kept, !std.meta.isError(opened));
            }
            // The handle goes on.
            try testing.expect(autocommit(&db));
            try db.exec("insert into log values ('next')");
            try testing.expectEqualStrings("1", try textOf(&other, "select count(*) from log where x = 'next'", &seen));
        }
    }
    try testing.expect(lost > 0);
}

test "an insert that lost its first rows to a failed read of R-Tree's saves nothing and says so" {
    try partIsLost(.insert);
}

test "an insert with RETURNING that lost its first rows to a failed read of R-Tree's saves nothing and says so" {
    try partIsLost(.returning);
}

test "an insert whose trigger lost its first rows to a failed read of R-Tree's saves nothing and says so" {
    try partIsLost(.trigger);
}

test "a failed read of R-Tree's that takes the open write with it: both say so" {
    try partIsLost(.beside_open_write);
}

fn insertLosesPart() !void {
    try partIsLost(.insert);
}

fn singleWriteReadFails() !void {
    try readFails(false, false, .insert, true, false);
}

test "each of these checks is needed: without it, a loss is not reported" {
    defer cwal.fault.mutate = "";
    var missed: usize = 0;
    for ([_]struct { []const u8, *const fn () anyerror!void }{
        .{ "running-write-not-stopped", singleWriteReadFails },
        .{ "single-write-counts-as-callers-transaction", singleWriteReadFails },
        .{ "hidden-read-counts-as-transaction", endsNothing },
        .{ "prepare-unchecked", prepareFails },
        .{ "blob-open-unchecked", prepareFails },
        .{ "one-lost-write-marked", blobFailsBesideWrites },
        .{ "rollback-by-sql-unnoticed", rolledBackByAnother },
        .{ "markers-cleared-without-transaction", endsNothing },
        .{ "refused-commit-asked", refusedCommit },
        .{ "call-transaction-is-callers", ownCallFails },
        .{ "read-kept-by-any-statement", blobStaysOpen },
        .{ "first-error-wins", keepsRows },
        .{ "lost-write-is-done", insertLosesPart },
        .{ "savepoint-by-name-only", sameSavepointName },
        .{ "savepoint-depth-only-after-callback", sameSavepointName },
    }) |one| {
        cwal.fault.mutate = one[0];
        if (one[1]()) |_| {
            missed += 1;
            std.debug.print("mutation {s} is not noticed\n", .{one[0]});
        } else |_| {}
    }
    try testing.expectEqual(0, missed);
}
