//! A transaction that starts while a write statement is still open in
//! autocommit mode (#839): what the transaction writes later must not be
//! undone with a statement or a savepoint of its own that fails. On files, in
//! a bound store and in memory. Built with CWAL's test hooks (build.zig:
//! test-cwal-membership-2).

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const membership = @import("database_cwal_membership_tests.zig");

const c = sqlite.c;
const Database = zova.Database;
const Dir = membership.Dir;
const setMutation = membership.setMutation;

const forgotten = "open-write-savepoint-forgotten";

pub const Place = enum { memory, file, store };

/// Every way a transaction starts.
const Start = enum { begin, begin_immediate, exec, exec_immediate, statement, statement_immediate, exec_more, function };

/// The other open statement, which gives the write a savepoint of its own.
/// Beside a query in autocommit mode, a handle on files has a transaction of
/// Zova's open already, which `begin` takes over.
pub const Beside = enum { query, query_of_ended_transaction, write };

/// What fails or is undone inside the transaction.
pub const Undo = enum { nothing, insert, update, savepoint_sql, savepoint_call };

var calling: ?*Database = null;

fn beginFn(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
    if (calling.?.exec("begin")) |_| c.sqlite3_result_int(context, 1) else |_| c.sqlite3_result_error_code(context, c.SQLITE_BUSY);
}

pub const Case = struct {
    dir: Dir,
    db: Database,
    /// The table's name in SQL.
    table: []const u8,

    pub fn init(case: *Case, place: Place) !void {
        case.dir = Dir.init();
        errdefer case.dir.deinit();
        case.db = if (place == .memory) try Database.createMemory() else try Database.create(try case.dir.path("main.zova"));
        errdefer case.db.deinit();
        case.table = "t";
        try case.db.exec("create table other(id integer primary key); insert into other values (1),(2),(3)");
        if (place == .store) {
            try zova.createVectorStore(try case.dir.path("vectors.zova"));
            try case.db.bindVectorStore(try case.dir.path("vectors.zova"));
            case.table = "vector_store.t";
        }
        var buffer: [160]u8 = undefined;
        try case.db.sqlite_db.exec(try case.sql("create table @(id integer primary key, r)", &buffer));
        try case.run("insert into @ values (1, 1)");
        if (c.sqlite3_create_function_v2(case.db.sqlite_db.handle, "start", 0, c.SQLITE_UTF8, null, beginFn, null, null, null) != c.SQLITE_OK) return error.SqliteError;
    }

    pub fn deinit(case: *Case) void {
        case.db.deinit();
        case.dir.deinit();
    }

    /// `text` with the table's name for each `@`.
    pub fn sql(case: *Case, text: []const u8, buffer: *[160]u8) ![:0]const u8 {
        var out = std.Io.Writer.fixed(buffer);
        for (text) |byte| if (byte == '@') try out.writeAll(case.table) else try out.writeByte(byte);
        try out.writeByte(0);
        return buffer[0 .. out.end - 1 :0];
    }

    pub fn run(case: *Case, text: []const u8) !void {
        var buffer: [160]u8 = undefined;
        try case.db.exec(try case.sql(text, &buffer));
    }

    pub fn open(case: *Case, text: []const u8) !sqlite.Statement {
        var buffer: [160]u8 = undefined;
        var statement = try case.db.prepare(try case.sql(text, &buffer));
        errdefer statement.finalize() catch {};
        try std.testing.expectEqual(.row, try statement.step());
        return statement;
    }

    pub fn openBeside(case: *Case, beside: Beside) !sqlite.Statement {
        if (beside == .query_of_ended_transaction) try case.db.begin();
        const statement = try case.open(if (beside == .write) "insert into other values (10), (11) returning id" else "select id from other");
        if (beside == .query_of_ended_transaction) try case.db.commit();
        return statement;
    }

    fn start(case: *Case, how: Start) !void {
        const db = &case.db;
        switch (how) {
            .begin => try db.begin(),
            .begin_immediate => try db.beginImmediate(),
            .exec => try db.exec("begin"),
            .exec_immediate => try db.exec("begin immediate"),
            .statement, .statement_immediate => {
                var statement = try db.prepare(if (how == .statement) "BEGIN" else "BEGIN IMMEDIATE");
                defer statement.finalize() catch {};
                try std.testing.expectEqual(.done, try statement.step());
            },
            .exec_more => try db.exec("select 1; begin; select 2"),
            .function => {
                calling = db;
                defer calling = null;
                try db.exec("select start()");
            },
        }
    }

    /// Five rows, each a statement of its own, then what is undone.
    pub fn work(case: *Case, undo: Undo) !void {
        const db = &case.db;
        inline for (.{ 100, 101, 102, 103, 104 }) |id| try case.run(std.fmt.comptimePrint("insert into @ values ({d}, 1)", .{id}));
        switch (undo) {
            .nothing => {},
            .insert => try std.testing.expectError(error.Constraint, case.run("insert into @ values (40, 1), (1, 1)")),
            .update => try std.testing.expectError(error.Constraint, case.run("update @ set id = 1 where id >= 100")),
            .savepoint_sql => {
                try db.exec("savepoint s");
                try case.run("insert into @ values (50, 1)");
                try db.exec("rollback to s; release s");
            },
            .savepoint_call => {
                try db.savepoint("s");
                try case.run("insert into @ values (50, 1)");
                try db.rollbackToSavepoint("s");
                try db.releaseSavepoint("s");
            },
        }
    }

    pub fn holds(case: *Case, want: []const u8) !bool {
        var buffer: [160]u8 = undefined;
        var statement = try case.db.prepare(try case.sql("select coalesce(group_concat(id, ' '), '') from (select id from @ order by id)", &buffer));
        defer statement.finalize() catch {};
        try std.testing.expectEqual(.row, try statement.step());
        return std.mem.eql(u8, statement.columnText(0), want);
    }
};

pub fn autocommit(db: *Database) bool {
    return c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0;
}

const all_rows = "1 20 21 100 101 102 103 104";

/// Whether every row is saved.
fn saved(place: Place, how: Start, beside: Beside, undo: Undo) !bool {
    var case: Case = undefined;
    try case.init(place);
    defer case.deinit();
    const db = &case.db;
    var other = try case.openBeside(beside);
    var write = try case.open("insert into @ values (20, 1), (21, 1) returning id");
    if (how == .function and place != .memory and beside == .query) {
        // Here a function cannot start one. The caller does it then.
        try std.testing.expectError(error.Busy, case.start(how));
        try case.start(.begin);
    } else try case.start(how);
    try std.testing.expect(!autocommit(db));
    try write.finalize();
    try other.finalize();
    try case.work(undo);
    try db.commit();
    return case.holds(all_rows);
}

test "#839: a transaction that starts beside an open write keeps its rows when a later statement is undone" {
    for (std.enums.values(Place)) |place| for (std.enums.values(Start)) |how| for (std.enums.values(Beside)) |beside| {
        // Two undos per combination, all of them for `begin`.
        for (std.enums.values(Undo), 0..) |undo, i| {
            if (how != .begin and i != 1 and i != 3) continue;
            errdefer std.debug.print("{t}, {t}, beside a {t}, {t}\n", .{ place, how, beside, undo });
            try std.testing.expect(try saved(place, how, beside, undo));
        }
    };
}

test "#839: the test sees the loss when the open write's savepoint is forgotten" {
    setMutation(forgotten);
    defer setMutation("");
    for (std.enums.values(Place)) |place| for (std.enums.values(Start)) |how| for ([_]Undo{ .insert, .savepoint_call }) |undo| {
        errdefer std.debug.print("{t}, {t}, {t}\n", .{ place, how, undo });
        try std.testing.expect(!try saved(place, how, .query_of_ended_transaction, undo));
    };
}

test "#839: with rows of the write read before and after the transaction starts, in either order of ending" {
    for (std.enums.values(Place)) |place| for ([_]bool{ false, true }) |query_first| for ([_]bool{ false, true }) |inside| for ([_]Beside{ .query, .query_of_ended_transaction }) |beside| {
        var case: Case = undefined;
        try case.init(place);
        defer case.deinit();
        errdefer std.debug.print("{t}, query ends first {}, rows inside {}, {t}\n", .{ place, query_first, inside, beside });
        var query = try case.openBeside(beside);
        var write = try case.open("insert into @ values (20, 1), (21, 1) returning id");
        try case.db.begin();
        // The transaction's own statements run while both are still open.
        if (inside) try case.work(.insert);
        try std.testing.expectEqual(.row, try write.step());
        if (query_first) try query.finalize();
        try std.testing.expectEqual(.done, try write.step());
        try write.finalize();
        if (!query_first) try query.finalize();
        if (!inside) try case.work(.insert);
        try std.testing.expectError(error.Constraint, case.run("insert into @ values (60, 1), (1, 1)"));
        try case.db.commit();
        try std.testing.expect(try case.holds(all_rows));
    };
}

test "#839: a savepoint cannot start a transaction beside an open write" {
    for (std.enums.values(Place)) |place| for ([_]bool{ false, true }) |call| {
        var case: Case = undefined;
        try case.init(place);
        defer case.deinit();
        errdefer std.debug.print("{t}, call {}\n", .{ place, call });
        var query = try case.openBeside(.query_of_ended_transaction);
        var write = try case.open("insert into @ values (20, 1), (21, 1) returning id");
        try std.testing.expectError(error.Busy, if (call) case.db.savepoint("s") else case.db.exec("savepoint s"));
        // The refused one changed nothing.
        try case.db.begin();
        try write.finalize();
        try query.finalize();
        try case.work(.insert);
        try case.db.commit();
        try std.testing.expect(try case.holds(all_rows));
    };
}

test "#839: a transaction that starts after a rollback ended the open write" {
    for (std.enums.values(Place)) |place| {
        var case: Case = undefined;
        try case.init(place);
        defer case.deinit();
        errdefer std.debug.print("{t}\n", .{place});
        var query = try case.openBeside(.query_of_ended_transaction);
        var write = try case.open("insert into @ values (20, 1), (21, 1) returning id");
        // The second one starts with no savepoint open.
        try case.db.exec("begin; rollback; begin");
        try case.work(.insert);
        write.finalize() catch {};
        query.finalize() catch {};
        try std.testing.expectError(error.Constraint, case.run("insert into @ values (60, 1), (1, 1)"));
        try case.db.commit();
        try std.testing.expect(try case.holds("1 100 101 102 103 104"));
    }
}

test "#839: a begin that fails leaves the open write as it was" {
    var case: Case = undefined;
    try case.init(.store);
    defer case.deinit();
    var second = try Database.openWithOptions(try case.dir.path("main.zova"), .{ .busy_timeout_ms = 100 });
    defer second.deinit();
    var query = try case.openBeside(.query_of_ended_transaction);
    var write = try case.db.prepare("insert into other values (20), (21) returning id");
    try std.testing.expectEqual(.row, try write.step());
    // The second handle holds the store.
    try second.begin();
    try second.exec("insert into vector_store.t values (200, 1)");
    try std.testing.expectError(error.Busy, case.db.beginImmediate());
    try std.testing.expect(autocommit(&case.db));
    try second.rollback();
    try case.db.begin();
    // Neither may a second one inside the transaction change anything.
    try std.testing.expectError(error.SqliteError, case.db.exec("begin"));
    try write.finalize();
    try query.finalize();
    try case.work(.insert);
    try case.db.commit();
    try std.testing.expect(try case.holds("1 100 101 102 103 104"));
    case.table = "other";
    try std.testing.expect(try case.holds("1 2 3 20 21"));
}

test "#839: change tracking keeps the keys of the rows that are saved" {
    for ([_]Place{ .memory, .file }) |place| for ([_]Undo{ .insert, .savepoint_sql }) |undo| {
        var case: Case = undefined;
        try case.init(place);
        defer case.deinit();
        errdefer std.debug.print("{t}, {t}\n", .{ place, undo });
        try case.db.trackTable("t", .{ .keys = 1_000_000, .bytes = 1_000_000_000 });
        _ = try case.db.registerTrackingConsumer("t", "reader", .{});
        var query = try case.openBeside(.query_of_ended_transaction);
        var write = try case.open("insert into @ values (20, 1), (21, 1) returning id");
        try case.db.begin();
        try write.finalize();
        try query.finalize();
        try case.work(undo);
        try case.db.commit();
        try std.testing.expect(try case.holds(all_rows));
        var page = try case.db.readTrackingPage(std.testing.allocator, "t", "reader", null, .{ .limit = 100 });
        defer page.deinit();
        try std.testing.expectEqual(@as(usize, 7), page.entries.len);
    };
}

/// Whether a transaction that cannot start, since the open write's savepoint
/// does not close, reports that. Everything is rolled back then.
fn failureTold(place: Place, how: Start) !bool {
    var case: Case = undefined;
    try case.init(place);
    defer case.deinit();
    const db = &case.db;
    try db.trackTable("t", .{ .keys = 1_000_000, .bytes = 1_000_000_000 });
    _ = try db.registerTrackingConsumer("t", "reader", .{});
    var other = try case.openBeside(.write);
    var write = try case.open("insert into t values (20, 1), (21, 1) returning id");
    // Closing the savepoint writes the keys to the log.
    db.tracker.?.acc.flush_bytes = 1;
    db.tracker.?.acc.fail_next_flush = true;
    const told = if (case.start(how)) false else |_| true;
    try std.testing.expect(!db.tracker.?.acc.fail_next_flush);
    try std.testing.expect(autocommit(db));
    // The caller has no transaction, so nothing waits for a rollback.
    try case.run("insert into t values (30, 1)");
    for ([_]*sqlite.Statement{ &other, &write }) |lost| {
        if (lost.step()) |_| return error.TestUnexpectedResult else |err| try std.testing.expectEqual(@as(anyerror, if (place == .memory) error.SqliteError else error.Conflict), err);
        lost.finalize() catch {};
    }
    try std.testing.expect(try case.holds("1 30"));
    try case.start(how);
    try case.run("insert into t values (31, 1)");
    try db.commit();
    try std.testing.expect(try case.holds("1 30 31"));
    return told;
}

const ways = [_]Start{ .begin, .begin_immediate, .exec, .exec_immediate, .statement, .statement_immediate };

test "#841: a transaction that cannot start beside an open write says so" {
    for ([_]Place{ .memory, .file }) |place| for (ways) |how| {
        errdefer std.debug.print("{t}, {t}\n", .{ place, how });
        try std.testing.expect(try failureTold(place, how));
    };
    setMutation("begin-failure-dropped");
    defer setMutation("");
    // On files, Zova runs every one of them itself.
    for (ways) |how| {
        errdefer std.debug.print("dropped, {t}\n", .{how});
        try std.testing.expect(!try failureTold(.file, how));
    }
}
