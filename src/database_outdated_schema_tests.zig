//! A handle uses the tables as they are when its statement or transaction
//! starts, whatever another handle has changed since it last looked (#824).
//! SQLite compares a schema only with the databases that a statement uses, so
//! it misses a new table of main that takes a name from a store, and answers
//! a question about a new table with "no row".
//! Built with CWAL's test hooks (build.zig: test-cwal-membership-2).

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const sqlite = @import("sqlite.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};

const Database = zova.Database;
const testing = std.testing;

/// Handle `a` acts, `b` has changed the tables before. Each case has a number
/// of its own, `#` in its SQL. Table `v#` is in the store, and `b` creates
/// another in main; `b` creates `q#`, with an index, in the store.
const Fixture = struct {
    dir: membership.Dir,
    a: Database = undefined,
    b: Database = undefined,
    n: usize = 0,
    buf: [512]u8 = undefined,
    /// Prepared before the change, and a write that is still open.
    kept: ?sqlite.Statement = null,
    open: ?sqlite.Statement = null,
    answer: ?i64 = null,

    fn init(self: *Fixture, read_only: bool) !void {
        self.* = .{ .dir = membership.Dir.init() };
        errdefer self.dir.deinit();
        const main = try self.dir.path("main.zova");
        try membership.createSet(main, try self.dir.path("s.zova"));
        self.b = try Database.openWithOptions(main, .{ .busy_timeout_ms = 1000 });
        errdefer self.b.deinit();
        try self.b.exec("create table log(x); create table vector_store.other(x)");
        self.a = try Database.openWithOptions(main, .{ .busy_timeout_ms = 1000, .read_only = read_only });
    }

    fn deinit(self: *Fixture) void {
        self.a.deinit();
        self.b.deinit();
        self.dir.deinit();
    }

    fn text(self: *Fixture, template: []const u8) ![:0]const u8 {
        var out: std.Io.Writer = .fixed(&self.buf);
        for (template) |char| if (char == '#') try out.print("{d}", .{self.n}) else try out.writeByte(char);
        try out.writeByte(0);
        return self.buf[0 .. out.end - 1 :0];
    }

    fn run(self: *Fixture, db: *Database, template: []const u8) !void {
        try db.exec(try self.text(template));
    }

    /// The first column of the first row, or 0. The statement may be one that
    /// was prepared earlier.
    fn first(st: *sqlite.Statement) !i64 {
        var value: ?i64 = null;
        while (try st.step() == .row) value = value orelse if (st.columnCount() == 1) st.columnInt64(0) else 1;
        try st.reset();
        return value orelse 0;
    }

    fn number(self: *Fixture, db: *Database, template: []const u8) !i64 {
        var st = try db.sqlite_db.prepare(try self.text(template));
        defer st.deinit();
        return first(&st);
    }

    /// The row that `a` wrote is in main's table, as `a` itself sees it.
    fn wroteMain(self: *Fixture) !void {
        self.answer = try self.number(&self.a, "select count(*) from main.v# where a = 9");
    }

    fn end(self: *Fixture) void {
        if (self.kept) |*st| st.deinit();
        self.kept = null;
        if (self.open) |*st| st.deinit();
        self.open = null;
        if (sqlite.c.sqlite3_get_autocommit(self.a.sqlite_db.handle) == 0) self.a.rollback() catch {};
    }
};

const Act = *const fn (f: *Fixture) anyerror!void;

const Case = struct {
    name: []const u8,
    /// Before `b` changes the tables.
    before: ?Act = null,
    /// Starts the transaction, for a case that has one.
    start: ?Act = null,
    /// Sets `answer`: 1 if it used the tables as they are.
    act: Act,
    /// A read-only handle can do it too.
    reads: bool = false,
    /// It writes or reserves at once, so it waits for a commit in progress.
    waits: bool = false,
};

fn sql(comptime template: []const u8) Act {
    return struct {
        fn f(self: *Fixture) !void {
            try self.run(&self.a, template);
        }
    }.f;
}

/// Prepared before the change, run after it.
fn keep(comptime template: []const u8) Act {
    return struct {
        fn f(self: *Fixture) !void {
            self.kept = try self.a.sqlite_db.prepare(try self.text(template));
        }
    }.f;
}

fn ask(comptime template: []const u8) Act {
    return struct {
        fn f(self: *Fixture) !void {
            self.answer = try self.number(&self.a, template);
        }
    }.f;
}

fn askKept(self: *Fixture) !void {
    self.answer = try Fixture.first(&self.kept.?);
}

fn write(self: *Fixture) !void {
    try self.run(&self.a, insert);
    try self.wroteMain();
}

fn writeKept(self: *Fixture) !void {
    _ = try Fixture.first(&self.kept.?);
    try self.wroteMain();
}

fn writeReturning(self: *Fixture) !void {
    _ = try self.number(&self.a, insert ++ " returning a");
    try self.wroteMain();
}

/// The question as a part of a single write.
fn askInWrite(self: *Fixture) !void {
    try self.run(&self.a, "insert into log " ++ question);
    self.answer = try self.number(&self.a, "select x from log order by rowid desc limit 1");
}

fn openWrite(self: *Fixture) !void {
    self.open = try self.a.sqlite_db.prepare("insert into log values (0), (0) returning x");
    try testing.expect(try self.open.?.step() == .row);
}

fn begin(self: *Fixture) !void {
    try self.a.begin();
}

fn beginBesideWrite(self: *Fixture) !void {
    try openWrite(self);
    try self.a.begin();
}

fn beginImmediate(self: *Fixture) !void {
    try self.a.beginImmediate();
}

fn beginDeclared(self: *Fixture) !void {
    try self.a.sqlite_db.beginDeclared(.{ .read = 1, .write = 2 });
}

fn beginDeclaredRead(self: *Fixture) !void {
    try self.a.sqlite_db.beginDeclared(.{ .read = 3, .write = 0 });
}

const insert = "insert into v# values (9)";
/// `b` put one row into main's table; the store's is empty.
const count = "select count(*) from v#";
/// The index of a table that `b` created.
const question = "select count(*) from pragma_index_list('q#', 'vector_store')";
const pragma = "pragma vector_store.index_list(q#)";

const cases = [_]Case{
    .{ .name = "a single write", .act = write, .waits = true },
    .{ .name = "a single write, prepared before", .before = keep(insert), .act = writeKept, .waits = true },
    .{ .name = "a single write that asks", .act = askInWrite, .waits = true },
    .{ .name = "insert ... returning", .act = writeReturning, .waits = true },
    .{ .name = "beginImmediate, write", .start = beginImmediate, .act = write, .waits = true },
    .{ .name = "beginImmediate, write prepared before", .before = keep(insert), .start = beginImmediate, .act = writeKept, .waits = true },
    .{ .name = "beginImmediate, question", .start = beginImmediate, .act = ask(question), .waits = true },
    .{ .name = "BEGIN IMMEDIATE as SQL, write", .start = sql("begin immediate"), .act = write, .waits = true },
    .{ .name = "declared, writes the store, question", .start = beginDeclared, .act = ask(question), .waits = true },
    .{ .name = "declared, reads only, question", .start = beginDeclaredRead, .act = ask(question), .reads = true },
    .{ .name = "begin beside an open write, write", .start = beginBesideWrite, .act = write, .waits = true },
    .{ .name = "begin beside an open write, question", .start = beginBesideWrite, .act = ask(question), .waits = true },
    .{ .name = "a write beside an open write", .start = openWrite, .act = write, .waits = true },
    .{ .name = "a question beside an open write", .start = openWrite, .act = ask(question), .waits = true },
    .{ .name = "begin, write", .start = begin, .act = write },
    .{ .name = "begin, write prepared before", .before = keep(insert), .start = begin, .act = writeKept },
    .{ .name = "begin, query", .start = begin, .act = ask(count), .reads = true },
    .{ .name = "begin, query prepared before", .before = keep(count), .start = begin, .act = askKept, .reads = true },
    .{ .name = "begin, question", .start = begin, .act = ask(question), .reads = true },
    .{ .name = "begin, question prepared before", .before = keep(question), .start = begin, .act = askKept, .reads = true },
    .{ .name = "begin, PRAGMA", .start = begin, .act = ask(pragma), .reads = true },
    .{ .name = "begin, PRAGMA prepared before", .before = keep(pragma), .start = begin, .act = askKept, .reads = true },
    .{ .name = "savepoint, write", .start = sql("savepoint s"), .act = write },
    .{ .name = "savepoint, question", .start = sql("savepoint s"), .act = ask(question), .reads = true },
    .{ .name = "a query", .act = ask(count), .reads = true },
    .{ .name = "a query, prepared before", .before = keep(count), .act = askKept, .reads = true },
    .{ .name = "a question", .act = ask(question), .reads = true },
    .{ .name = "a question, prepared before", .before = keep(question), .act = askKept, .reads = true },
    .{ .name = "a PRAGMA", .act = ask(pragma), .reads = true },
    .{ .name = "a PRAGMA, prepared before", .before = keep(pragma), .act = askKept, .reads = true },
};

var in_window: ?struct { f: *Fixture, act: Act } = null;

/// Another handle's commit has its window open.
fn runInWindow(name: []const u8) void {
    if (!std.mem.eql(u8, name, "phase2")) return;
    cwal.test_delay.point_hook = null;
    const w = in_window.?;
    in_window = null;
    w.act(w.f) catch |err| {
        membership.hook_failed = err;
    };
}

/// Every case, each on tables of its own. With `beside`, what the case does
/// first happens while an unrelated commit of `b` is published. Returns the
/// number of cases that did not use the tables as they are.
fn runCases(read_only: bool, beside: bool) !usize {
    var f: Fixture = undefined;
    try f.init(read_only);
    defer f.deinit();
    var wrong: usize = 0;
    for (cases, 0..) |case, n| {
        if (read_only and !case.reads or beside and case.waits) continue;
        f.n = n;
        f.answer = null;
        const result = runCase(&f, case, beside);
        if (result) |_| {} else |err| std.debug.print("{s}: {t}\n", .{ case.name, err });
        if (f.answer != 1) {
            wrong += 1;
            std.debug.print("outdated tables, read_only={}, beside a commit={}: {s}\n", .{ read_only, beside, case.name });
        } else try result;
        f.end();
    }
    return wrong;
}

fn runCase(f: *Fixture, case: Case, beside: bool) !void {
    try f.run(&f.b, "create table vector_store.v#(a)");
    _ = try f.number(&f.a, count);
    if (case.before) |act| try act(f);
    try f.run(&f.b, "create table main.v#(a); insert into main.v# values (1); create table vector_store.q#(x unique)");
    if (!beside) {
        if (case.start) |act| try act(f);
        return case.act(f);
    }
    in_window = .{ .f = f, .act = case.start orelse case.act };
    membership.hook_failed = null;
    cwal.test_delay.point_hook = runInWindow;
    defer cwal.test_delay.point_hook = null;
    try f.b.exec("insert into vector_store.other values (1)");
    if (membership.hook_failed) |err| return err;
    try testing.expect(in_window == null);
    if (case.start != null) try case.act(f);
}

test "a handle uses the tables as they are, whatever another handle changed" {
    if (!cwal_set.available) return error.SkipZigTest;
    var wrong: usize = 0;
    for ([_]bool{ false, true }) |read_only| {
        for ([_]bool{ false, true }) |beside| wrong += try runCases(read_only, beside);
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}
