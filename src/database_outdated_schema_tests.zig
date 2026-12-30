//! A handle uses the tables as they are when its statement or transaction
//! starts, whatever another handle has changed since it last looked (#824).
//! SQLite compares a schema only with the databases that a statement uses, so
//! it misses a new table of main that takes a name from a store, and answers
//! a question about a new table with "no row".
//! Built with CWAL's test hooks (build.zig: test-cwal-membership).

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const sqlite = @import("sqlite.zig");
const cwal_child = @import("cwal/child.zig");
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
        // After a `Conflict` too, which waits for it.
        self.a.rollback() catch {};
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

fn openQuery(self: *Fixture) !void {
    self.open = try self.a.sqlite_db.prepare("select 1 from vector_store.other, log union all select 2 union all select 3");
    try testing.expect(try self.open.?.step() == .row);
}

fn openTempWrite(self: *Fixture) !void {
    try self.run(&self.a, "create temp table if not exists scratch(x)");
    self.open = try self.a.sqlite_db.prepare("insert into temp.scratch values (0), (0) returning x");
    try testing.expect(try self.open.?.step() == .row);
}

fn beginPreparable(self: *Fixture) !void {
    try self.a.beginPreparable(.{ .writes = &.{.{ .store = .{ .kind = .vector, .name = "default" } }} });
}

/// A question reads main too.
fn beginPreparableBoth(self: *Fixture) !void {
    try self.a.beginPreparable(.{ .reads = &.{.main}, .writes = &.{.{ .store = .{ .kind = .vector, .name = "default" } }} });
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
    .{ .name = "a write beside an open query", .start = openQuery, .act = write, .waits = true },
    .{ .name = "a write beside an open TEMP write", .start = openTempWrite, .act = write, .waits = true },
    .{ .name = "a question beside an open query", .start = openQuery, .act = ask(question), .reads = true },
    .{ .name = "preparable, writes the store, question", .start = beginPreparableBoth, .act = ask(question), .waits = true },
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

fn runAll() !usize {
    var wrong: usize = 0;
    for ([_]bool{ false, true }) |read_only| {
        for ([_]bool{ false, true }) |beside| wrong += try runCases(read_only, beside);
    }
    return wrong;
}

test "a handle uses the tables as they are, whatever another handle changed" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 0), try runAll());
}

test "mutations schema-unchecked and statements-unexpired: a handle uses outdated tables" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer cwal.fault.mutate = "";
    for ([_][]const u8{ "schema-unchecked", "statements-unexpired" }) |mutation| {
        cwal.fault.mutate = mutation;
        try testing.expect(try runAll() > 0);
    }
}

test "a preparable transaction does not write a store when main, which it did not declare, has the table" {
    if (!cwal_set.available) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(false);
    defer f.deinit();
    try f.run(&f.b, "create table vector_store.v#(a)");
    try testing.expectEqual(@as(i64, 0), try f.number(&f.a, count));
    try f.run(&f.b, "create table main.v#(a)");
    try beginPreparable(&f);
    if (f.run(&f.a, insert)) |_| return error.TestUnexpectedResult else |_| {}
    try f.a.rollback();
    try testing.expectEqual(@as(i64, 0), try f.number(&f.b, "select count(*) from vector_store.v#"));
}

/// `a` asks for the index of a new table of `b` in main, each way.
fn askOneFile(a: *Database, b: *Database, round: usize) !void {
    var buf: [128]u8 = undefined;
    for ([_]enum { query, write, immediate, begin }{ .query, .write, .immediate, .begin }, 0..) |way, i| {
        const n = round * 10 + i;
        // A commit of its own must not hide the next one of `b`.
        try a.exec("insert into log values (0)");
        try b.exec(try std.fmt.bufPrintSentinel(&buf, "create table w{d}(x unique)", .{n}, 0));
        const ask_index = try std.fmt.bufPrintSentinel(&buf, "insert into log select count(*) from pragma_index_list('w{d}', 'main')", .{n}, 0);
        switch (way) {
            .query => {
                var st = try a.sqlite_db.prepare(ask_index["insert into log ".len..]);
                defer st.deinit();
                try testing.expect(try st.step() == .row);
                try testing.expectEqual(@as(i64, 1), st.columnInt64(0));
                continue;
            },
            .write => try a.exec(ask_index),
            .immediate, .begin => {
                try if (way == .begin) a.begin() else a.beginImmediate();
                errdefer a.rollback() catch {};
                try a.exec(ask_index);
                try a.commit();
            },
        }
        var st = try a.sqlite_db.prepare("select x from log order by rowid desc limit 1");
        defer st.deinit();
        try testing.expect(try st.step() == .row);
        try testing.expectEqual(@as(i64, 1), st.columnInt64(0));
    }
}

test "the tables of a set with one file, before, while and after it has a store" {
    if (!cwal_set.available) return error.SkipZigTest;
    var dir = membership.Dir.init();
    defer dir.deinit();
    const main = try dir.path("main.zova");
    const store = try dir.path("s.zova");
    try zova.createVectorStore(store);
    {
        var db = try Database.create(main);
        defer db.deinit();
        try db.exec("create table log(x)");
    }
    var a = try Database.open(main);
    defer a.deinit();
    var b = try Database.open(main);
    defer b.deinit();
    try askOneFile(&a, &b, 1);
    try b.bindVectorStore(store);
    try askOneFile(&a, &b, 2);
    // A new table of main takes the name of one in the store that `a` knows.
    try b.exec("create table vector_store.v(x)");
    try a.exec("insert into v values (1)");
    try b.exec("create table main.v(x)");
    try a.exec("insert into v values (2)");
    var st = try b.sqlite_db.prepare("select (select count(*) from main.v where x = 2), (select count(*) from vector_store.v)");
    {
        defer st.deinit();
        try testing.expect(try st.step() == .row);
        try testing.expectEqual(@as(i64, 1), st.columnInt64(0));
        try testing.expectEqual(@as(i64, 1), st.columnInt64(1));
    }
    try b.exec("drop table vector_store.v");
    try b.unbindVectorStore();
    try askOneFile(&a, &b, 3);
}

/// `a` resolves a prepared transaction, of `b` or its own, that created a
/// table in main. Whether its next write uses that table.
fn resolves(own: bool, stores: bool) !bool {
    const made = "select count(*) from pragma_index_list('v#', 'main')";
    var f: Fixture = undefined;
    try f.init(false);
    defer f.deinit();
    if (stores) try f.run(&f.b, "create table vector_store.v#(a)");
    try testing.expectEqual(@as(i64, 0), try f.number(&f.a, "select count(*) from log"));
    const by = if (own) &f.a else &f.b;
    try by.beginPreparable(.{ .writes = &.{.main} });
    try f.run(by, "create table main.v#(a unique); insert into main.v#(a) values (1)");
    const xid: zova.PreparedXid = @splat(7);
    _ = try by.prepareTransaction(xid);
    if (stores) try testing.expectEqual(@as(i64, 0), try f.number(&f.a, count));
    _ = try f.a.resolvePrepared(xid, .commit);
    // A write first: a query reads every file, and notices more.
    if (stores) try f.run(&f.a, insert) else try f.run(&f.a, "insert into log " ++ made);
    if (stores) try f.wroteMain() else f.answer = try f.number(&f.a, "select x from log order by rowid desc limit 1");
    return f.answer == 1;
}

test "a handle that resolves a prepared transaction uses the tables it created" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |own| {
        errdefer std.debug.print("its own transaction={}\n", .{own});
        try testing.expect(try resolves(own, true));
        try testing.expect(try resolves(own, false));
    }
}

test "mutation images-keep-schema: a handle that resolves uses outdated tables" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal.fault.mutate = "images-keep-schema";
    defer cwal.fault.mutate = "";
    // Its own transaction ended with a rollback, after which SQLite loads the
    // schemas again.
    try testing.expect(!try resolves(false, true));
}

/// `a` waits for a commit of `b` that creates `v` in main and sets `g` to 1.
/// Whatever `a` then does uses both, or neither.
const Waiting = struct {
    dir: membership.Dir,
    a: Database,
    b: Database,
    kept: sqlite.Statement = undefined,
    way: Way = undefined,
    failed: ?anyerror = null,
    rows: usize = 0,

    const Way = enum { write, values, prepared, returning, preparable, immediate, immediate_sql };
    const select = "insert into v select 9, (select g from vector_store.gen)";

    fn init(self: *Waiting, timeout_ms: u32) !void {
        self.* = .{ .dir = membership.Dir.init(), .a = undefined, .b = undefined };
        errdefer self.dir.deinit();
        const main = try self.dir.path("main.zova");
        try membership.createSet(main, try self.dir.path("s.zova"));
        self.b = try Database.openWithOptions(main, .{ .busy_timeout_ms = 4000 });
        errdefer self.b.deinit();
        try self.b.exec("create table log(x); create table vector_store.v(a, g); create table vector_store.gen(g); insert into vector_store.gen values (0)");
        self.a = try Database.openWithOptions(main, .{ .busy_timeout_ms = timeout_ms });
        errdefer self.a.deinit();
        try testing.expectEqual(@as(i64, 0), try one(&self.a, "select (select count(*) from v) + (select sum(g) from vector_store.gen) + (select count(*) from log)"));
        self.kept = try self.a.sqlite_db.prepare(select);
    }

    fn deinit(self: *Waiting) void {
        self.kept.deinit();
        self.a.deinit();
        self.b.deinit();
        self.dir.deinit();
    }

    fn one(db: *Database, text: [:0]const u8) !i64 {
        var st = try db.sqlite_db.prepare(text);
        defer st.deinit();
        return Fixture.first(&st);
    }

    fn act(self: *Waiting) !void {
        const a = &self.a;
        switch (self.way) {
            .write => try a.exec(select),
            .values => try a.exec("insert into v values (9, 1)"),
            .prepared => {
                while (try self.kept.step() == .row) {}
                try self.kept.reset();
            },
            .returning => {
                var st = try a.sqlite_db.prepare(select ++ " returning a");
                defer st.deinit();
                while (try st.step() == .row) self.rows += 1;
            },
            .preparable, .immediate, .immediate_sql => {
                switch (self.way) {
                    .immediate => try a.beginImmediate(),
                    .immediate_sql => try a.exec("begin immediate"),
                    else => try a.beginPreparable(.{ .writes = &.{.{ .store = .{ .kind = .vector, .name = "default" } }} }),
                }
                errdefer a.rollback() catch {};
                try a.exec(select);
                try a.commit();
            },
        }
    }

    fn run(self: *Waiting) void {
        self.act() catch |err| {
            self.failed = err;
        };
    }

    /// `b` commits once `a` waits for it.
    fn wait(self: *Waiting, way: Way, change: [:0]const u8) !void {
        self.way = way;
        try self.b.begin();
        try self.b.exec(change);
        const refusals = &self.a.cwal_conn.?.stats.gate_refusals;
        const before = @atomicLoad(u64, refusals, .monotonic);
        const thread = try std.Thread.spawn(.{}, run, .{self});
        defer thread.join();
        for (0..100) |_| {
            cwal.os.sleepUs(2000);
            // A begin that waits counts nothing: 200 ms.
            if (@atomicLoad(u64, refusals, .monotonic) != before) break;
        }
        try self.b.commit();
    }
};

const change_both = "create table main.v(a, g); update vector_store.gen set g = 1; insert into vector_store.v values (5, 1)";

test "a write that waited for another handle's commit uses the tables of that commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    var wrong: usize = 0;
    for (std.enums.values(Waiting.Way)) |way| {
        var w: Waiting = undefined;
        try w.init(4000);
        defer w.deinit();
        try w.wait(way, change_both);
        const in_store = try Waiting.one(&w.b, "select count(*) from vector_store.v where a = 9");
        const in_main = try Waiting.one(&w.b, "select count(*) from main.v where a = 9 and g = 1");
        // The preparable transaction did not declare main.
        const refused = way == .preparable;
        if (in_store == 0 and in_main == @intFromBool(!refused) and (w.failed != null) == refused and w.rows == @intFromBool(way == .returning)) continue;
        wrong += 1;
        std.debug.print("{t}: {?t}, {d} rows in the store, {d} in main\n", .{ way, w.failed, in_store, in_main });
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "a write that waited for another handle's commit asks about the tables of that commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    var w: Waiting = undefined;
    try w.init(4000);
    defer w.deinit();
    w.kept.deinit();
    w.kept = try w.a.sqlite_db.prepare("insert into log select count(*) from pragma_index_list('q', 'vector_store')");
    try w.wait(.prepared, "create table vector_store.q(x unique); insert into log values (5)");
    if (w.failed) |err| return err;
    try testing.expectEqual(@as(i64, 1), try Waiting.one(&w.b, "select x from log order by rowid desc limit 1"));
}

/// What other handles do each time `a` has begun a statement and has not
/// yet written.
const Beside = struct {
    var w: *Waiting = undefined;
    var starts: usize = 0;
    var act: *const fn (start: usize) anyerror!void = undefined;
    var failed: ?anyerror = null;
    /// Where it happens.
    var point: []const u8 = "statement-begun";

    fn hook(name: []const u8) void {
        if (!std.mem.eql(u8, name, point)) return;
        // Not for what it does itself.
        cwal.test_delay.point_hook = null;
        defer cwal.test_delay.point_hook = hook;
        starts += 1;
        act(starts) catch |err| {
            std.debug.print("beside start {d}: {t}\n", .{ starts, err });
            failed = err;
        };
    }

    /// Run `way` with `other` beside it; the error of what `a` did.
    fn run(waiting: *Waiting, way: Waiting.Way, other: *const fn (start: usize) anyerror!void) !?anyerror {
        w = waiting;
        starts = 0;
        act = other;
        failed = null;
        w.way = way;
        w.failed = null;
        cwal.test_delay.point_hook = hook;
        w.run();
        cwal.test_delay.point_hook = null;
        if (failed) |err| return err;
        return if (w.failed) |err| @as(?anyerror, err) else null;
    }

    fn commit(text: [:0]const u8) !void {
        try w.b.beginImmediate();
        errdefer w.b.rollback() catch {};
        try w.b.exec(text);
        try w.b.commit();
    }

    /// Commits that write main, which `a` neither reads nor writes.
    fn unrelated(_: usize) !void {
        // A transaction would read the store too, which `a` holds.
        try w.b.exec("insert into log values (1)");
    }

    /// The first of them creates a table whose name `a` does not use.
    fn unrelatedTable(start: usize) !void {
        try w.b.exec(if (start == 1) "create table main.other(x)" else "insert into log values (1)");
    }

    /// Main has the table at every other start.
    fn toggle(start: usize) !void {
        try w.b.exec(if (start % 2 == 1) "create table main.v(a, g)" else "drop table main.v");
    }

    fn both(start: usize) !void {
        if (start == 1) try commit(change_both);
    }

    /// Then a writer dies while it publishes a commit of main and the store.
    fn bothAndDeath(start: usize) !void {
        if (start != 1) return;
        try commit(change_both);
        var child = try cwal_child.spawn(die, .{try w.dir.path("main.zova")}, .{});
        try testing.expectEqual(.killed, try cwal_child.outcome(&child));
    }

    fn die(main: [:0]const u8) !void {
        cwal.test_delay.point_hook = dieHalfway;
        var db = try Database.openWithOptions(main, .{ .busy_timeout_ms = 4000 });
        defer db.deinit();
        try db.beginImmediate();
        try db.exec("insert into log values (77); insert into vector_store.v values (77, 77)");
        try db.commit();
    }

    fn dieHalfway(name: []const u8) void {
        if (std.mem.eql(u8, name, "phase2")) cwal.test_delay.crashAt(name);
    }
};

test "commits that change nothing for a waiting write do not make it fail or write twice" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Waiting.Way{ .write, .prepared, .returning }) |way| {
        var w: Waiting = undefined;
        try w.init(4000);
        defer w.deinit();
        for (1..6) |n| {
            const result = try Beside.run(&w, way, Beside.unrelated);
            try testing.expectEqual(@as(?anyerror, null), result);
            // Rows alone are no reason to compare the tables.
            try testing.expectEqual(@as(usize, 1), Beside.starts);
            try testing.expectEqual(@as(i64, @intCast(n)), try Waiting.one(&w.b, "select count(*) from vector_store.v where a = 9"));
        }
        try testing.expectEqual(@as(?anyerror, null), try Beside.run(&w, way, Beside.unrelatedTable));
        // It compares the tables under its reservation, once.
        try testing.expectEqual(@as(usize, 2), Beside.starts);
        try testing.expectEqual(@as(i64, 6), try Waiting.one(&w.b, "select count(*) from vector_store.v where a = 9"));
        try testing.expectEqual(@as(usize, if (way == .returning) 6 else 0), w.rows);
        try membership.expectHealthy(&w.a);
    }
}

test "a write whose table is dropped at each start ends with a conflict or in the right file" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Waiting.Way{ .write, .prepared, .returning }) |way| {
        var w: Waiting = undefined;
        try w.init(4000);
        defer w.deinit();
        const result = try Beside.run(&w, way, Beside.toggle);
        const main_has = try Waiting.one(&w.b, "select count(*) from main.sqlite_schema where name = 'v'") == 1;
        const in_store = try Waiting.one(&w.b, "select count(*) from vector_store.v where a = 9");
        const in_main = if (main_has) try Waiting.one(&w.b, "select count(*) from main.v where a = 9") else 0;
        errdefer std.debug.print("{t}: {?t}, {d} starts, {d} rows in the store, {d} in main\n", .{ way, result, Beside.starts, in_store, in_main });
        try testing.expect(Beside.starts <= 9);
        if (result) |err| {
            try testing.expectEqual(@as(anyerror, error.Conflict), err);
            try testing.expectEqual(@as(i64, 0), in_store + in_main);
        } else {
            try testing.expectEqual(@as(i64, @intFromBool(main_has)), in_main);
            try testing.expectEqual(@as(i64, @intFromBool(!main_has)), in_store);
        }
        // Nothing stays reserved.
        try Beside.commit("insert into log values (1); insert into vector_store.v values (1, 1)");
        try membership.expectHealthy(&w.a);
    }
}

test "a write that starts again recovers what a writer left that died meanwhile" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Waiting.Way{ .write, .prepared, .returning }) |way| {
        var w: Waiting = undefined;
        try w.init(4000);
        defer w.deinit();
        const result = try Beside.run(&w, way, Beside.bothAndDeath);
        try testing.expectEqual(@as(?anyerror, null), result);
        try testing.expectEqual(@as(i64, 0), try Waiting.one(&w.b, "select count(*) from vector_store.v where a = 9"));
        try testing.expectEqual(@as(i64, 1), try Waiting.one(&w.b, "select count(*) from main.v where a = 9 and g = 1"));
        // The dead writer's commit is in both files or in neither.
        try testing.expectEqual(try Waiting.one(&w.b, "select count(*) from log where x = 77"), try Waiting.one(&w.b, "select count(*) from vector_store.v where a = 77"));
        try membership.expectHealthy(&w.a);
    }
}

/// `a` holds the store while it compares the tables. A commit then creates
/// `v` in main and changes a third file, which `a` reads.
const Third = struct {
    fn commit(_: usize) !void {
        const db = &Beside.w.b.sqlite_db;
        // Main and the object store: `a` holds the vector store.
        try db.beginDeclared(.{ .read = 5, .write = 5 });
        errdefer db.rollback() catch {};
        try db.exec("create table main.v(a, g); update object_store.gen set g = 1");
        try db.commit();
    }

    fn start(n: usize) !void {
        if (n != 1) return;
        try Beside.w.b.exec("create table main.other(x)");
        Beside.point = "schemas-settled";
        Beside.act = settled;
    }

    fn settled(_: usize) !void {
        Beside.point = "statement-begun";
        Beside.act = nothing;
        try commit(0);
    }

    fn nothing(_: usize) !void {}

    /// Whether `a` saw all of that commit or none of it.
    fn consistent() !bool {
        var w: Waiting = undefined;
        try w.init(4000);
        defer w.deinit();
        const objects = try w.dir.path("o.zova");
        try zova.createObjectStore(objects);
        try w.b.bindObjectStore(objects);
        try w.b.exec("create table object_store.gen(g); insert into object_store.gen values (0)");
        const text = "insert into v select 9, (select g from object_store.gen)";
        // So that it knows the third file, which its next begin attaches.
        try w.a.begin();
        try w.a.rollback();
        try testing.expectEqual(@as(i64, 0), try Waiting.one(&w.a, "select g from object_store.gen"));
        w.kept.deinit();
        w.kept = try w.a.sqlite_db.prepare(text);
        Beside.point = "statement-begun";
        const result = try Beside.run(&w, .prepared, start);
        try testing.expectEqualStrings("statement-begun", Beside.point);
        try testing.expectEqual(@as(i64, 1), try Waiting.one(&w.b, "select g from object_store.gen"));
        if (result) |err| if (err != error.Conflict) return err;
        return try Waiting.one(&w.b, "select count(*) from vector_store.v where g = 1") == 0;
    }
};

test "a write that compared the tables again does not read a later commit without its tables" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expect(try Third.consistent());
    cwal.fault.mutate = "schema-later-reads";
    defer cwal.fault.mutate = "";
    try testing.expect(!try Third.consistent());
}

test "a write that starts again waits no longer than the busy timeout in all" {
    if (!cwal_set.available) return error.SkipZigTest;
    var w: Waiting = undefined;
    try w.init(1500);
    defer w.deinit();
    var third = try Database.open(try w.dir.path("main.zova"));
    defer third.deinit();
    const Other = struct {
        var first: *Database = undefined;
        var third_handle: *Database = undefined;
        var thread: ?std.Thread = null;
        var begun: u64 = 0;
        var failed: ?anyerror = null;

        /// The first start is right before the first wait, for the store,
        /// which ends after a second. At the second start `a` holds the
        /// store. It next wants main, and would wait on.
        fn holdMain(start: usize) !void {
            if (start == 1) {
                begun = cwal.monotonicNs();
                thread = try std.Thread.spawn(.{}, release, .{});
            } else if (start == 2) {
                try third_handle.begin();
                try third_handle.exec("insert into log values (3)");
            }
        }

        fn release() void {
            cwal.os.sleepUs(1_000_000);
            first.commit() catch |err| {
                failed = err;
            };
        }
    };
    Other.first = &w.b;
    Other.third_handle = &third;
    Other.thread = null;
    Other.failed = null;
    try w.b.begin();
    try w.b.exec(change_both);
    var ended: u64 = undefined;
    const result = result: {
        defer if (Other.thread) |thread| thread.join();
        const result = try Beside.run(&w, .write, Other.holdMain);
        ended = cwal.monotonicNs();
        break :result result;
    };
    if (Other.failed) |err| return err;
    try testing.expectEqual(@as(?anyerror, error.Busy), result);
    const ms = (ended - Other.begun) / std.time.ns_per_ms;
    errdefer std.debug.print("{d} ms\n", .{ms});
    // Two waits, each with a timeout of its own, take 2500 ms.
    try testing.expect(ms >= 1400 and ms < 2200);
    try testing.expectEqualStrings("database is locked", w.a.sqlite_db.errorMessage());
    // The next statement waits for the whole timeout again.
    const second = cwal.monotonicNs();
    try testing.expectError(error.Busy, w.a.exec("insert into v values (9, 1)"));
    try testing.expect((cwal.monotonicNs() - second) / std.time.ns_per_ms >= 1400);
    try third.rollback();
    try w.a.exec("insert into v values (9, 1)");
    try testing.expectEqual(@as(i64, 1), try Waiting.one(&w.b, "select count(*) from main.v where a = 9"));
}

/// One statement writes the vector store, and through a trigger `p`, which is
/// in the object store. Between its two reservations another commit ends: it
/// writes the object store and creates `p` in main.
const Two = struct {
    w: Waiting = undefined,

    fn init(self: *Two, text: [:0]const u8) !void {
        const w = &self.w;
        try w.init(4000);
        errdefer w.deinit();
        const objects = try w.dir.path("o.zova");
        try zova.createObjectStore(objects);
        try w.b.bindObjectStore(objects);
        try w.b.exec("create table object_store.p(a, g); create table vector_store.w(a)");
        // Its next begin attaches the third file.
        try w.a.begin();
        try w.a.rollback();
        try w.a.exec("create temp trigger t after insert on vector_store.w begin insert into p values (new.a, 1); end");
        try testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_function_v2(w.a.sqlite_db.handle, "put", 1, sqlite.c.SQLITE_UTF8, null, put, null, null, null));
        w.kept.deinit();
        w.kept = try w.a.sqlite_db.prepare(text);
        Beside.point = "statement-reserved";
    }

    fn deinit(self: *Two) void {
        Beside.point = "statement-begun";
        self.w.deinit();
    }

    /// Writes `p` while the calling statement writes.
    fn put(ctx: ?*sqlite.c.sqlite3_context, _: c_int, argv: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
        const rc = sqlite.c.sqlite3_exec(sqlite.c.sqlite3_context_db_handle(ctx), "insert into p values (9, 1)", null, null, null);
        if (rc != sqlite.c.SQLITE_OK) return sqlite.c.sqlite3_result_error_code(ctx, rc);
        sqlite.c.sqlite3_result_value(ctx, argv[0]);
    }

    fn commit(change: [:0]const u8) !void {
        const db = &Beside.w.b.sqlite_db;
        // Main and the object store: `a` holds the vector store.
        try db.beginDeclared(.{ .read = 5, .write = 5 });
        errdefer db.rollback() catch {};
        try db.exec(change);
        try db.commit();
    }

    fn table(n: usize) !void {
        if (n == 1) try commit("create table main.p(a, g); insert into object_store.p values (5, 1)");
    }

    fn rows(n: usize) !void {
        if (n == 1) try commit("insert into main.log values (1); insert into object_store.p values (5, 1)");
    }

    /// Main loses `q` before the write reserves main, and then the vector
    /// store gets one: SQLite itself notices only the first.
    fn twice(n: usize) !void {
        switch (n) {
            1 => {
                try Beside.w.b.exec("drop table main.q");
                Beside.point = "statement-reserved";
            },
            2 => try Beside.w.b.exec("create table vector_store.q(a, g)"),
            else => {},
        }
    }

    fn count(self: *Two, from: [:0]const u8) !i64 {
        var buffer: [80]u8 = undefined;
        return Waiting.one(&self.w.b, try std.fmt.bufPrintSentinel(&buffer, "select count(*) from {s} where a = 9", .{from}, 0));
    }
};

/// Without RETURNING, such a statement is refused outside a transaction.
const two_write = "insert into vector_store.w values (9) returning a";

test "a write of two files uses the tables of a commit that ends between its reservations" {
    if (!cwal_set.available) return error.SkipZigTest;
    var two: Two = .{};
    try two.init(two_write);
    defer two.deinit();
    try testing.expectEqual(@as(?anyerror, null), try Beside.run(&two.w, .prepared, Two.table));
    try testing.expectEqual(@as(i64, 0), try two.count("object_store.p"));
    try testing.expectEqual(@as(i64, 1), try two.count("main.p"));
    try testing.expectEqual(@as(i64, 1), try two.count("vector_store.w"));
    // Nothing stays reserved.
    try two.w.b.exec("begin immediate; commit");
    try membership.expectHealthy(&two.w.a);
}

test "a write that starts again between its reservations notifies once" {
    if (!cwal_set.available) return error.SkipZigTest;
    var two: Two = .{};
    try two.init("insert into vector_store.w select 9 where zova_notify('messages', 'p') returning a");
    defer two.deinit();
    var sub = try two.w.a.listen("messages");
    defer sub.deinit();
    try testing.expectEqual(@as(?anyerror, null), try Beside.run(&two.w, .prepared, Two.table));
    try testing.expectEqual(@as(i64, 1), try two.count("main.p"));
    var note = (try sub.tryReceive(testing.allocator)) orelse return error.TestUnexpectedResult;
    note.deinit(testing.allocator);
    try testing.expect(try sub.tryReceive(testing.allocator) == null);
}

test "mutation schema-first-only: a write of two files uses outdated tables for the second" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal.fault.mutate = "schema-first-only";
    defer cwal.fault.mutate = "";
    var two: Two = .{};
    try two.init(two_write);
    defer two.deinit();
    try testing.expectEqual(@as(?anyerror, null), try Beside.run(&two.w, .prepared, Two.table));
    try testing.expectEqual(@as(i64, 1), try two.count("object_store.p"));
    try testing.expectEqual(@as(i64, 0), try two.count("main.p"));
}

test "commits of other rows between a write's reservations do not make it fail or write twice" {
    if (!cwal_set.available) return error.SkipZigTest;
    var two: Two = .{};
    try two.init(two_write);
    defer two.deinit();
    for (1..6) |n| {
        try testing.expectEqual(@as(?anyerror, null), try Beside.run(&two.w, .prepared, Two.rows));
        // No schema changed, so it goes on to its second reservation.
        try testing.expectEqual(@as(usize, 2), Beside.starts);
        try testing.expectEqual(@as(i64, @intCast(n)), try two.count("object_store.p"));
        try testing.expectEqual(@as(i64, @intCast(n)), try two.count("vector_store.w"));
    }
    try membership.expectHealthy(&two.w.a);
}

/// A plain write of two files is allowed beside an open write, here one of a
/// TEMP table, which reserves nothing.
fn besideTemp(two: *Two) !?anyerror {
    const w = &two.w;
    try w.a.exec("create temp table scratch(a)");
    var open = try w.a.sqlite_db.prepare("insert into scratch values (1), (2) returning a");
    defer open.deinit();
    try testing.expectEqual(.row, try open.step());
    const result = try Beside.run(w, .prepared, Two.table);
    try testing.expect(Beside.starts >= 1);
    while (open.step() catch .done == .row) {}
    open.reset() catch {};
    return result;
}

test "#828 a write of two files beside an open write does not use outdated tables" {
    if (!cwal_set.available) return error.SkipZigTest;
    var two: Two = .{};
    try two.init("insert into vector_store.w values (9)");
    defer two.deinit();
    try testing.expectEqual(@as(?anyerror, error.Conflict), try besideTemp(&two));
    try testing.expectEqual(@as(i64, 0), try two.count("object_store.p") + try two.count("main.p") + try two.count("vector_store.w"));
    try two.w.b.exec("begin immediate; commit");
    try membership.expectHealthy(&two.w.a);
}

test "#828 without the comparisons, a write of two files beside an open write uses outdated tables" {
    if (!cwal_set.available) return error.SkipZigTest;
    var two: Two = .{};
    try two.init("insert into vector_store.w values (9)");
    defer two.deinit();
    cwal.fault.mutate = "joined-schema-unchecked,schema-gen-unchecked";
    defer cwal.fault.mutate = "";
    try testing.expectEqual(@as(?anyerror, null), try besideTemp(&two));
    try testing.expectEqual(@as(i64, 1), try two.count("object_store.p"));
}

/// A write of the vector store is open. Another handle's commit then creates
/// `p` in main and writes the object store, and a second write names `p`.
fn besideStore(two: *Two) !?anyerror {
    const w = &two.w;
    var open = try w.a.sqlite_db.prepare("insert into vector_store.v values (1, 1), (2, 1) returning a");
    defer open.deinit();
    try testing.expectEqual(.row, try open.step());
    Beside.w = w;
    try Two.table(1);
    const result: anyerror!void = w.a.exec("insert into p select 9, (select max(g) from object_store.p)");
    while (open.step() catch .done == .row) {}
    open.reset() catch {};
    return if (result) null else |err| @as(?anyerror, err);
}

test "#828 a write beside an open write of a store does not use outdated tables" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "joined-schema-unchecked,schema-gen-unchecked" }) |mutation| {
        var two: Two = .{};
        try two.init("select 1");
        defer two.deinit();
        cwal.fault.mutate = mutation;
        defer cwal.fault.mutate = "";
        const checked = mutation.len == 0;
        try testing.expectEqual(if (checked) @as(?anyerror, error.Conflict) else null, try besideStore(&two));
        try testing.expectEqual(@as(i64, @intFromBool(!checked)), try two.count("object_store.p"));
        try testing.expectEqual(@as(i64, 0), try two.count("main.p"));
    }
}

test "a write that SQLite prepares again after its first reservation uses the tables of a later commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][:0]const u8{ "insert into q values (9, 1)", "insert into q values (9, 1) returning a" }) |text| {
        var two: Two = .{};
        try two.init("select 1");
        defer two.deinit();
        const w = &two.w;
        try w.b.exec("create table main.q(a, g)");
        try w.b.exec("create table object_store.q(a, g)");
        w.kept.deinit();
        w.kept = try w.a.sqlite_db.prepare(text);
        Beside.point = "statement-begun";
        try testing.expectEqual(@as(?anyerror, null), try Beside.run(w, .prepared, Two.twice));
        try testing.expectEqual(@as(i64, 0), try two.count("object_store.q"));
        try testing.expectEqual(@as(i64, 1), try two.count("vector_store.q"));
        try w.b.exec("begin immediate; commit");
        try membership.expectHealthy(&w.a);
    }
}

test "a function that writes another file for a write does not use outdated tables" {
    if (!cwal_set.available) return error.SkipZigTest;
    var two: Two = .{};
    try two.init("insert into vector_store.v select put(9), 1 returning a");
    defer two.deinit();
    const result = try Beside.run(&two.w, .prepared, Two.table);
    try testing.expectEqual(@as(?anyerror, error.Conflict), result);
    try testing.expectEqual(@as(i64, 0), try two.count("object_store.p") + try two.count("main.p") + try two.count("vector_store.v"));
    try two.w.b.exec("begin immediate; commit");
    try membership.expectHealthy(&two.w.a);
}

test "mutation schema-wait-unchecked: a write that waited uses outdated tables" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal.fault.mutate = "schema-wait-unchecked";
    defer cwal.fault.mutate = "";
    for ([_]Waiting.Way{ .write, .prepared, .returning }) |way| {
        var w: Waiting = undefined;
        try w.init(4000);
        defer w.deinit();
        try testing.expectEqual(@as(?anyerror, null), try Beside.run(&w, way, Beside.both));
        try testing.expectEqual(@as(i64, 1), try Waiting.one(&w.b, "select count(*) from vector_store.v where a = 9 and g = 1"));
    }
}
