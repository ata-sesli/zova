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

/// A file, or the TEMP database.
const Where = enum {
    main,
    temp,
    store,

    fn prefix(self: Where) []const u8 {
        return switch (self) {
            .main => "main.",
            .temp => "temp.",
            .store => "vector_store.",
        };
    }
};

/// How the outer write fails.
const Fails = enum {
    /// One row: SQLite itself gives such a write no savepoint.
    one_row,
    rows,
    function,
    or_fail,

    fn sql(self: Fails) []const u8 {
        return switch (self) {
            .one_row => "insert into $o values (w())",
            .rows => "insert into $o values (20), (20 + w()), (1)",
            .function => "update $o set id = 5 + w() where id = 1",
            .or_fail => "insert or fail into $o values (20), (20 + w()), (1)",
        };
    }
};

/// What the function does.
const Writes = enum {
    ordinary,
    full_text,
    /// It leaves the statement open.
    open,
    /// With a statement that SQLite has to prepare again first.
    stale,
    /// Two writes, each to another file.
    both,
    /// Its write calls a function that writes.
    deep,
};

/// `text` with `$o` for the outer write's file and `$f` for the function's.
fn placed(text: []const u8, outer: Where, inner: Where, buffer: *[400]u8) ![:0]const u8 {
    var out = std.Io.Writer.fixed(buffer);
    var at: usize = 0;
    while (at < text.len) : (at += 1) {
        if (text[at] != '$') {
            try out.writeByte(text[at]);
            continue;
        }
        at += 1;
        try out.print("{s}{c}", .{ (if (text[at] == 'o') outer else inner).prefix(), text[at] });
    }
    try out.writeByte(0);
    return buffer[0 .. out.end - 1 :0];
}

const Files = struct {
    db: *zova.Database,
    outer: Where,
    inner: Where,
    writes: Writes,
    fails: Fails,
    open: ?sqlite.Statement = null,
    stale: ?sqlite.Statement = null,
    calls: usize = 0,
    failed: ?anyerror = null,

    fn run(self: *Files, text: []const u8) !void {
        var buffer: [400]u8 = undefined;
        try self.db.exec(try placed(text, self.outer, self.inner, &buffer));
    }

    fn prepare(self: *Files, text: []const u8) !sqlite.Statement {
        var buffer: [400]u8 = undefined;
        return self.db.prepare(try placed(text, self.outer, self.inner, &buffer));
    }

    fn number(self: *Files, text: []const u8) !i64 {
        var statement = try self.prepare(text);
        defer statement.finalize() catch {};
        try std.testing.expectEqual(.row, try statement.step());
        return statement.columnInt64(0);
    }

    fn call(self: *Files) !void {
        self.calls += 1;
        if (self.calls > 1) return;
        switch (self.writes) {
            .ordinary => try self.run("insert into $f values (50)"),
            .full_text => try self.run("insert into $ft values ('function wrote')"),
            .open => {
                self.open = try self.prepare("insert into $f values (50), (51) returning id");
                try std.testing.expectEqual(.row, try self.open.?.step());
            },
            .stale => try std.testing.expectEqual(.done, try self.stale.?.step()),
            .both => {
                try self.run("insert into $f values (50)");
                try self.run("insert into $o2 values (50)");
                try self.run("insert into $ft values ('function wrote')");
            },
            .deep => try self.run("insert into $f values (50 + deeper())"),
        }
    }

    fn w(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
        const self: *Files = @ptrCast(@alignCast(c.sqlite3_user_data(context)));
        self.call() catch |err| {
            self.failed = err;
        };
        if (self.fails == .function) return c.sqlite3_result_error(context, "the function fails", -1);
        c.sqlite3_result_int(context, 1);
    }

    fn deeper(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
        const self: *Files = @ptrCast(@alignCast(c.sqlite3_user_data(context)));
        self.run("insert into $ft values ('function wrote')") catch |err| {
            self.failed = err;
        };
        c.sqlite3_result_int(context, 0);
    }
};

/// Whether each file holds what the rule asks for. If so, `one` is as before.
fn everywhere(one: *Case, beside: Beside, outer: Where, inner: Where, writes: Writes, fails: Fails) !bool {
    const db = &one.db;
    var files: Files = .{ .db = db, .outer = outer, .inner = inner, .writes = writes, .fails = fails };
    defer if (files.open) |*statement| statement.finalize() catch {};
    defer if (files.stale) |*statement| statement.finalize() catch {};
    try files.run("create table $o(id integer primary key); insert into $o values (1)");
    try files.run("create table $o2(id integer primary key)");
    try files.run("create table $f(id integer primary key)");
    try files.run("create virtual table $ft using fts5(x); insert into $ft values ('first')");
    if (writes == .stale) files.stale = try files.prepare("insert into $f values (50)");
    if (c.sqlite3_create_function_v2(db.sqlite_db.handle, "w", 0, c.SQLITE_UTF8, &files, Files.w, null, null, null) != c.SQLITE_OK) return error.SqliteError;
    if (c.sqlite3_create_function_v2(db.sqlite_db.handle, "deeper", 0, c.SQLITE_UTF8, &files, Files.deeper, null, null, null) != c.SQLITE_OK) return error.SqliteError;

    var earlier: ?sqlite.Statement = null;
    defer if (earlier) |*statement| statement.finalize() catch {};
    switch (beside) {
        .nothing => {},
        .query => earlier = try one.open("select id from other"),
        .write => earlier = try one.open("insert into other values (30), (31) returning id"),
        .transaction => {
            try db.begin();
            try db.savepoint("s");
            try db.exec("insert into other values (10)");
        },
    }
    const failed: anyerror!void = files.run(fails.sql());
    try std.testing.expectError(@as(anyerror, if (fails == .function) error.SqliteError else error.Constraint), failed);
    try std.testing.expectEqual(null, files.failed);
    var told = true;
    if (files.open) |*statement| {
        const ended: anyerror!void = statement.finalize();
        files.open = null;
        told = if (ended) fails == .or_fail else |_| fails != .or_fail;
    }
    // The index works on, before the commit and after it.
    try files.run("insert into $ft values ('later')");
    if (earlier) |*statement| {
        _ = try statement.step();
        try statement.finalize();
        earlier = null;
    }
    if (beside == .transaction) {
        try db.releaseSavepoint("s");
        try db.commit();
    }
    try std.testing.expect(beside_write.autocommit(db));
    const kept: i64 = @intFromBool(fails == .or_fail);
    const full_text: i64 = if (writes == .full_text or writes == .both or writes == .deep) kept else 0;
    const ordinary: i64 = if (writes == .full_text) 0 else if (writes == .open) 2 * kept else kept;
    var damaged = false;
    var buffer: [400]u8 = undefined;
    const check = try placed("insert into $ft(ft) values ('integrity-check')", outer, inner, &buffer);
    db.exec(check) catch {
        damaged = true;
    };
    const right_everywhere = told and !damaged and
        try files.number("select count(*) from $o") == 1 + 2 * kept and
        try files.number("select count(*) from $f") == ordinary and
        try files.number("select count(*) from $o2") == (if (writes == .both) kept else 0) and
        try files.number("select count(*) from $ft") == 2 + full_text and
        try files.number("select count(*) from $ft where ft match 'function'") == full_text and
        try files.number("select count(*) from $ft where ft match 'later'") == 1 and
        try files.number("select count(*) from other") == @as(i64, switch (beside) {
            .nothing, .query => 3,
            .write => 5,
            .transaction => 4,
        }) and
        try files.number("select count(*) from (pragma_quick_check) where quick_check <> 'ok'") == 0;
    if (files.stale) |*statement| try statement.finalize();
    files.stale = null;
    if (right_everywhere) try files.run("drop table $o; drop table $o2; drop table $f; drop table $ft; delete from other where id > 3");
    return right_everywhere;
}

fn wrongEverywhere(places: []const Place, quiet: bool) !struct { usize, usize } {
    var count: [2]usize = .{ 0, 0 };
    for (places) |place| for (std.enums.values(Where)) |outer| for (std.enums.values(Where)) |inner| {
        if (place != .store and (outer == .store or inner == .store)) continue;
        var one: Case = undefined;
        try one.init(place);
        defer one.deinit();
        for (std.enums.values(Beside)) |beside| for (std.enums.values(Writes)) |writes| for (std.enums.values(Fails)) |fails| {
            errdefer std.debug.print("{t}, {t} calls {t}, beside {t}, {t}, {t}\n", .{ place, outer, inner, beside, writes, fails });
            count[1] += 1;
            if (try everywhere(&one, beside, outer, inner, writes, fails)) continue;
            count[0] += 1;
            one.deinit();
            try one.init(place);
            if (!quiet) std.debug.print("{t}, {t} calls {t}, beside {t}, {t}, {t}: wrong\n", .{ place, outer, inner, beside, writes, fails });
        };
    };
    return .{ count[0], count[1] };
}

test "#857: a write that fails undoes what its functions wrote, in every file" {
    try std.testing.expectEqual(.{ 0, (4 + 9) * 4 * 6 * 4 }, try wrongEverywhere(&.{ .memory, .store }, false));
}

test "#857: the test sees rows that stay in another file" {
    setMutation("function-write-saved-alone");
    defer setMutation("");
    const result = try wrongEverywhere(&.{.memory}, true);
    try std.testing.expect(result[0] > 50);
}

/// How a function begins a transaction.
const Begins = enum { sql, immediate, call, again, then_rollback };

const Beginner = struct {
    db: *zova.Database,
    how: Begins,
    writes: bool,
    interrupt: bool,
    calls: usize = 0,
    failed: ?anyerror = null,

    fn begin(self: *Beginner) !void {
        self.calls += 1;
        if (self.calls > 1) return;
        switch (self.how) {
            .sql, .then_rollback => try self.db.exec("begin"),
            .immediate => try self.db.exec("begin immediate"),
            .call => try self.db.begin(),
            .again => {
                try self.db.exec("begin");
                try self.db.rollback();
                try self.db.exec("begin");
            },
        }
        if (self.writes) try self.db.exec("insert into other values (50)");
        if (self.how == .then_rollback) try self.db.rollback();
        if (self.interrupt) c.sqlite3_interrupt(self.db.sqlite_db.handle);
    }

    fn b(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
        const self: *Beginner = @ptrCast(@alignCast(c.sqlite3_user_data(context)));
        self.begin() catch |err| {
            self.failed = err;
        };
        c.sqlite3_result_int(context, 1);
    }
};

const Outer = enum {
    one_row,
    rows,
    interrupt,
    or_fail,
    succeeds,

    fn sql(self: Outer) []const u8 {
        return switch (self) {
            .one_row => "insert into @ values (b(), 1)",
            .rows, .interrupt => "insert into @ values (20, 1), (21, b()), (1, 1)",
            .or_fail => "insert or fail into @ values (20, 1), (21, b()), (1, 1)",
            .succeeds => "insert into @ values (20, b())",
        };
    }
};

/// A write in autocommit mode whose function begins a transaction.
fn begun(place: Place, beside_open: bool, how: Begins, outer: Outer, writes: bool) !bool {
    var one: Case = undefined;
    try one.init(place);
    defer one.deinit();
    const db = &one.db;
    var beginner: Beginner = .{ .db = db, .how = how, .writes = writes, .interrupt = outer == .interrupt };
    if (c.sqlite3_create_function_v2(db.sqlite_db.handle, "b", 0, c.SQLITE_UTF8, &beginner, Beginner.b, null, null, null) != c.SQLITE_OK) return error.SqliteError;
    var earlier: ?sqlite.Statement = if (beside_open) try one.open("insert into other values (30), (31) returning id") else null;
    defer if (earlier) |*statement| statement.finalize() catch {};

    const result: anyerror!void = one.run(outer.sql());
    try std.testing.expectEqual(null, beginner.failed);
    const rolled_back = how == .then_rollback or how == .again;
    var kept = outer == .succeeds;
    if (result) |_| {
        if (!kept) return false;
    } else |err| switch (err) {
        error.Constraint => {
            if (outer == .succeeds or outer == .interrupt) return false;
            // OR FAIL keeps what is written, and the transaction with it.
            kept = outer == .or_fail;
        },
        error.Interrupt => if (outer != .interrupt) return false,
        // SQLite ends a write whose function rolls back.
        else => if (rolled_back) {
            kept = false;
        } else return err,
    }
    const goes_on = how != .then_rollback and kept;
    if (beside_write.autocommit(db) == goes_on) return false;
    const undone = how != .then_rollback and !goes_on;
    if (undone and place != .memory) {
        // Until the rollback, nothing may run as if by itself.
        for ([_][]const u8{ "insert into other values (60)", "select 1 from other", "begin", "commit" }) |text| {
            if (one.run(text)) return false else |err| switch (err) {
                error.Conflict => {},
                // An interrupt holds while a statement is open.
                error.Interrupt => if (outer != .interrupt or !beside_open) return false,
                else => return false,
            }
        }
        if (earlier == null or outer != .interrupt) try db.rollback() else db.rollback() catch {};
    }
    if (earlier) |*statement| {
        const ended: anyerror!void = statement.finalize();
        earlier = null;
        // What it wrote was a part of the transaction, or the function rolled
        // it back.
        const is_lost = undone or rolled_back or outer == .interrupt;
        if (ended) {
            if (is_lost) return false;
        } else |_| if (!is_lost) return false;
    }
    try one.run("insert into @ values (40, 1)");
    if (goes_on) try db.commit();
    if (!beside_write.autocommit(db)) return false;
    if (!try one.holds(if (!kept) "1 40" else if (outer == .succeeds) "1 20 40" else "1 20 21 40")) return false;
    one.table = "other";
    const other = goes_on and writes;
    const kept_open = goes_on and beside_open and !rolled_back;
    return one.holds(if (other and kept_open) "1 2 3 30 31 50" else if (other) "1 2 3 50" else if (kept_open) "1 2 3 30 31" else "1 2 3");
}

fn wrongBegun(quiet: bool) !struct { usize, usize } {
    var count: [2]usize = .{ 0, 0 };
    for (std.enums.values(Place)) |place| for ([_]bool{ false, true }) |beside_open| for (std.enums.values(Begins)) |how| for (std.enums.values(Outer)) |outer| for ([_]bool{ false, true }) |writes| {
        errdefer std.debug.print("{t}, beside a write {}, {t}, {t}, writes {}\n", .{ place, beside_open, how, outer, writes });
        count[1] += 1;
        if (try begun(place, beside_open, how, outer, writes)) continue;
        count[0] += 1;
        if (!quiet) std.debug.print("{t}, beside a write {}, {t}, {t}, writes {}: wrong\n", .{ place, beside_open, how, outer, writes });
    };
    return .{ count[0], count[1] };
}

test "#844: a transaction that a function began goes with the write that fails" {
    try std.testing.expectEqual(.{ 0, 3 * 2 * 5 * 5 * 2 }, try wrongBegun(false));
}

test "#844: the test sees a transaction that stays or is forgotten" {
    defer setMutation("");
    for ([_][:0]const u8{ "function-transaction-kept", "function-transaction-forgotten" }) |name| {
        setMutation(name);
        const result = try wrongBegun(true);
        try std.testing.expect(result[0] > 20);
    }
}
