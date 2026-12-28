//! A statement in autocommit mode that writes only TEMP tables and reads the
//! set (#654). SQLite reads each file as the statement reaches it, and no
//! commit checks what was read, so the TEMP table kept rows of two moments,
//! or of a commit whose writer died and that recovery rolled back. Such a
//! statement reads as a query does. Built with CWAL's test hooks (build.zig:
//! test-cwal-membership-2).

const std = @import("std");
const zova = @import("zova.zig");
const membership = @import("database_cwal_membership_tests.zig");
const open_statement = @import("database_cwal_open_statement_tests.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_child = @import("cwal/child.zig");
const sqlite = @import("sqlite.zig");

const Database = zova.Database;
const Dir = membership.Dir;
const Pair = open_statement.Pair;
const setMutation = membership.setMutation;

extern fn zova_temp_write_reads(statement: *sqlite.c.sqlite3_stmt) c_int;
extern fn zova_prepare_again(statement: *sqlite.c.sqlite3_stmt) c_int;

/// The rows of `main.r` and of the store's `v`, one more in main.
const counts = "select (select count(*) from main.r) as a, (select count(*) from vector_store.v) as b";

const Form = struct { before: [:0]const u8 = "select 1", sql: [:0]const u8 };

const forms = [_]Form{
    .{ .before = "drop table temp.t", .sql = "create temp table t as " ++ counts },
    .{ .sql = "insert into temp.t " ++ counts },
    .{ .sql = "insert into temp.t " ++ counts ++ " returning a, b" },
    .{ .before = "insert into temp.t values (0, 0)", .sql = "update temp.t set (a, b) = (" ++ counts ++ ")" },
    .{ .sql = "replace into t " ++ counts },
    .{ .before = "create temp trigger g after insert on o begin insert into t " ++ counts ++ "; end", .sql = "insert into temp.o values (1)" },
};

/// The other handle, which commits a row to each file at the `reads`-th
/// time a file starts to be read.
var other: ?*Database = null;
var reads: usize = 0;

fn commitBetween(name: []const u8) void {
    if (!std.mem.startsWith(u8, name, "read-m")) return;
    const b = other orelse return;
    if (reads != 0) {
        reads -= 1;
        return;
    }
    other = null;
    b.begin() catch unreachable;
    b.exec("insert into r values (4, 'b')") catch unreachable;
    b.sqlite_db.exec("insert into vector_store.v values (3)") catch unreachable;
    b.commit() catch unreachable;
}

/// Whether what `form` kept, and returned, is one moment of the set.
fn oneMoment(form: Form, skip: usize) !bool {
    var pair: Pair = undefined;
    try pair.init(true);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    defer pair.closeHandles();
    // The commit of `commitBetween` syncs its files, which can take longer
    // than the handles' 100 ms; the read then has no time left to start again.
    try pair.a.setBusyTimeout(10_000);
    try pair.a.exec("create temp table t(a, b); create temp table o(x)");
    try pair.a.exec(form.before);
    try std.testing.expectEqualStrings("3", try Pair.value(&pair.a, "select count(*) from r"));
    var st = try pair.a.sqlite_db.prepare(form.sql);
    defer st.deinit();
    other = &pair.b;
    reads = skip;
    cwal.test_delay.point_hook = commitBetween;
    defer cwal.test_delay.point_hook = null;
    var one = true;
    while (try st.step() == .row) {
        if (st.columnInt64(0) != st.columnInt64(1) + 1) one = false;
    }
    cwal.test_delay.point_hook = null;
    try std.testing.expectEqualStrings("1", try Pair.value(&pair.a, "select count(*) from temp.t"));
    return one and std.mem.eql(u8, "1", try Pair.value(&pair.a, "select a - b from temp.t"));
}

test "#654: a TEMP table is filled from one moment of the set" {
    defer setMutation("");
    for (forms) |form| {
        errdefer std.debug.print("^ {s}\n", .{form.sql});
        setMutation("");
        for (0..4) |skip| try std.testing.expect(try oneMoment(form, skip));
        setMutation("temp-write-uncut");
        var mixed = false;
        for (0..4) |skip| {
            if (!try oneMoment(form, skip)) mixed = true;
        }
        try std.testing.expect(mixed);
    }
}

fn die(main: [:0]const u8, at: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    cwal_child.setHooks(&.{.{ "CWAL_CRASH_AT", at }});
    try db.begin();
    try db.exec("insert into main.r values (4, 'dead')");
    try db.sqlite_db.exec("insert into vector_store.v values (3)");
    try db.commit();
}

const Dead = enum { right, wrong, finished };

/// A writer dies at its `at`-th CWAL event; then `form` fills a TEMP table
/// from both files. Later commits make sure of the recovery. The TEMP table
/// must hold what was there before the dead commit, or what stayed.
fn afterDeath(form: Form, at: usize) !Dead {
    var pair: Pair = undefined;
    try pair.init(true);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    defer pair.closeHandles();
    try pair.a.exec("create temp table t(a, b)");
    try pair.a.exec(form.before);
    try std.testing.expectEqualStrings("3", try Pair.value(&pair.a, "select count(*) from r"));
    var at_buf: [24]u8 = undefined;
    var dead = try cwal_child.spawn(die, .{ pair.main, try std.fmt.bufPrintSentinel(&at_buf, "{d}", .{at}, 0) }, .{});
    switch (try cwal_child.outcome(&dead)) {
        .finished => return .finished,
        .failed => return error.DieFailed,
        .killed => {},
    }
    try pair.a.exec(form.sql);
    try pair.b.exec("insert into r values (5, 'later')");
    try pair.b.sqlite_db.exec("insert into vector_store.v values (4)");
    var buf: [40]u8 = undefined;
    const stayed = try std.fmt.bufPrint(&buf, "{s}", .{try Pair.value(&pair.b, "select (count(*) - 1) || '/' || (select count(*) - 1 from vector_store.v) from r")});
    const got = try Pair.value(&pair.a, "select a || '/' || b from temp.t");
    return if (std.mem.eql(u8, got, stayed) or std.mem.eql(u8, got, "3/2")) .right else .wrong;
}

test "#654: a TEMP table never keeps a row of a dead writer's commit that is rolled back" {
    defer setMutation("");
    // A write with `returning` also settles the dead commit at its first row.
    const both = "temp-write-uncut,returning-unsettled";
    for (forms[0..3], [_][:0]const u8{ "temp-write-uncut", "temp-write-uncut", both }) |form, uncut| for ([_][:0]const u8{ "", uncut }) |mutation| {
        setMutation(mutation);
        var wrong: usize = 0;
        var at: usize = 1;
        while (true) : (at += 1) {
            errdefer std.debug.print("^ {s} at {d}\n", .{ form.sql, at });
            switch (try afterDeath(form, at)) {
                .finished => break,
                .wrong => wrong += 1,
                .right => {},
            }
        }
        std.debug.print("#654 {s}: {d} points, {d} wrong {s}\n", .{ form.sql[0..11], at - 1, wrong, mutation });
        try std.testing.expect(at > 20);
        try std.testing.expectEqual(mutation.len == 0, wrong == 0);
    };
}

fn twice(ctx: ?*sqlite.c.sqlite3_context, _: c_int, argv: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
    sqlite.c.sqlite3_result_int64(ctx, 2 * sqlite.c.sqlite3_value_int64(argv[0]));
}

test "#654: which statements write only TEMP tables and may read the set" {
    var pair: Pair = undefined;
    try pair.init(true);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    defer pair.closeHandles();
    const db = &pair.a.sqlite_db;
    _ = sqlite.c.sqlite3_create_function_v2(db.handle, "twice", 1, sqlite.c.SQLITE_UTF8, null, twice, null, null, null);
    try db.exec(
        \\create temp table t(a); create temp table o(a); create temp table w(a); create temp table z(a check (twice(a) < 100));
        \\create temp view tv as select a from t; create temp view rv as select n from main.r;
        \\create temp trigger g1 after insert on o begin insert into t select n from r; end;
        \\create temp trigger g2 after insert on w begin insert into main.r values (new.a, 'g'); end;
        \\create table main.logged(a); create temp trigger g3 after insert on main.logged begin insert into t values (1); end;
    );
    for ([_]struct { [:0]const u8, c_int }{
        // They read nothing but TEMP: they take no read of the set.
        .{ "insert into temp.t values (1)", 0 },
        .{ "insert into t values (abs(-1)), (length('x'))", 0 },
        .{ "insert into t select a from tv", 0 },
        .{ "update t set a = (select max(a) from o)", 0 },
        .{ "delete from t", 0 },
        .{ "create temp table n1(a)", 0 },
        .{ "create index temp.i1 on t(a)", 0 },
        .{ "create temp view v1 as select * from main.r", 0 },
        // They read a member.
        .{ "create temp table n1 as select * from r", 1 },
        .{ "insert into t select n from main.r", 1 },
        .{ "insert into t select a from vector_store.v", 1 },
        .{ "insert into t select n from rv", 1 },
        .{ "insert into t values (1) returning (select count(*) from r)", 1 },
        .{ "update t set a = (select count(*) from r)", 1 },
        .{ "delete from t where a in (select n from r)", 1 },
        .{ "insert into o values (1)", 1 },
        // They may: SQLite cannot say what a function or a virtual table
        // reads.
        .{ "insert into t values (twice(1))", 1 },
        .{ "insert into z values (1)", 1 },
        .{ "insert into t select value from json_each('[1]')", 1 },
        // They write a member, so its commit checks what they read.
        .{ "insert into r select a, 'x' from t", 0 },
        .{ "insert into w values (1)", 0 },
        .{ "insert into logged values (1)", 0 },
        .{ "create table main.n2 as select * from r", 0 },
        // They write nothing.
        .{ "select * from r", 0 },
        .{ "begin", 0 },
    }) |case| {
        errdefer std.debug.print("^ {s}\n", .{case[0]});
        var st = try db.prepare(case[0]);
        defer st.deinit();
        try std.testing.expectEqual(case[1], zova_temp_write_reads(st.handle));
        // Prepared again, any number of times, it is the same statement.
        for (0..3) |_| {
            try std.testing.expectEqual(sqlite.c.SQLITE_OK, zova_prepare_again(st.handle));
            try std.testing.expectEqual(case[1], zova_temp_write_reads(st.handle));
        }
    }
}

test "#654: a prepared statement whose table is now a TEMP table" {
    var pair: Pair = undefined;
    try pair.init(true);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    defer pair.closeHandles();
    try pair.a.exec("create table t(a, b)");
    var st = try pair.a.sqlite_db.prepare("insert into t " ++ counts);
    defer st.deinit();
    for (0..3) |i| {
        try pair.a.exec("create temp table t(a, b)");
        try std.testing.expectEqual(-1, zova_temp_write_reads(st.handle));
        other = &pair.b;
        reads = 1;
        cwal.test_delay.point_hook = commitBetween;
        defer cwal.test_delay.point_hook = null;
        try st.expectDone();
        try st.reset();
        cwal.test_delay.point_hook = null;
        // Asked at once: the next begin discards the schemas, because one was
        // read while the other handle's commit was in progress (#644), and has
        // every statement prepared again (#824).
        try std.testing.expectEqual(1, zova_temp_write_reads(st.handle));
        try std.testing.expectEqualStrings("1", try Pair.value(&pair.a, "select a - b from temp.t"));
        // The name means main's table again.
        try pair.a.exec("drop table temp.t");
        try st.expectDone();
        try st.reset();
        try std.testing.expectEqual(0, zova_temp_write_reads(st.handle));
        var buf: [4]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{d}", .{i + 1}), try Pair.value(&pair.b, "select count(*) from t"));
    }
}

test "#654: what runs beside a TEMP write that still has rows to return" {
    const temp = "insert into temp.t select n from main.r returning a";
    const Case = struct { []const u8, []const Pair.Step, []const u8 };
    const ok = "ok";
    const three = .{ 'a', "one", "select count(*) from temp.t", "3" };
    const none = .{ 'a', "one", "select count(*) from temp.t", "0" };
    for ([_]Case{
        .{ "nothing", &.{ .{ 'a', "done", "", ok }, three }, "1- 2- 3-" },
        .{ "a reset ends it", &.{ .{ 'a', "reset", "", ok }, three }, "1- 2- 3-" },
        .{ "it holds no file", &.{ .{ 'b', "exec", "insert into r values (4, 'b')", ok }, .{ 'a', "done", "", ok }, three }, "1- 2- 3- 4b" },
        .{ "a write is saved with it", &.{ .{ 'a', "exec", "insert into r values (4, 'a')", ok }, .{ 'a', "done", "", ok }, three, .{ 'b', "one", "select count(*) from r", "4" } }, "1- 2- 3- 4a" },
        .{ "a function's write is saved with it", &.{ .{ 'a', "exec", "insert into temp.t select call('a insert into r values (4, ''a'')') is null", ok }, .{ 'a', "done", "", ok }, .{ 'a', "one", "select count(*) from temp.t", "4" }, .{ 'b', "one", "select count(*) from r", "4" } }, "1- 2- 3- 4a" },
        .{ "begin", &.{ .{ 'a', "exec", "begin", ok }, .{ 'a', "exec", "insert into r values (4, 'a')", ok }, .{ 'a', "done", "", ok }, .{ 'a', "exec", "rollback", ok }, none }, "1- 2- 3-" },
        .{ "begin, by a call", &.{ .{ 'a', "begin", "", ok }, .{ 'a', "exec", "insert into r values (4, 'a')", ok }, .{ 'a', "done", "", ok }, .{ 'a', "commit", "", ok }, three }, "1- 2- 3- 4a" },
        .{ "begin immediate", &.{ .{ 'a', "exec", "begin immediate", ok }, .{ 'b', "exec", "insert into r values (4, 'b')", "Busy" }, .{ 'a', "exec", "insert into r values (4, 'a')", ok }, .{ 'a', "done", "", ok }, .{ 'a', "commit", "", ok }, three }, "1- 2- 3- 4a" },
        .{ "begin immediate, by a call", &.{ .{ 'a', "immediate", "", ok }, .{ 'b', "exec", "insert into r values (4, 'b')", "Busy" }, .{ 'a', "done", "", ok }, .{ 'a', "rollback", "", ok }, none }, "1- 2- 3-" },
        .{ "commit", &.{ .{ 'a', "exec", "commit", "SqliteError" }, .{ 'a', "done", "", ok }, three }, "1- 2- 3-" },
        .{ "a savepoint", &.{ .{ 'a', "exec", "savepoint x", "Busy" }, .{ 'a', "savepoint", "", "Busy" }, .{ 'a', "done", "", ok }, three }, "1- 2- 3-" },
        .{ "a call that writes", &.{ .{ 'a', "vector", "", "Busy" }, .{ 'a', "object", "", "Busy" }, .{ 'a', "done", "", ok }, three }, "1- 2- 3-" },
        .{ "vacuum", &.{ .{ 'a', "vacuum", "", "SqliteError" }, .{ 'a', "done", "", ok }, three }, "1- 2- 3-" },
        .{ "backup", &.{ .{ 'a', "backup", "", "Busy" }, .{ 'a', "done", "", ok }, three }, "1- 2- 3-" },
        .{ "compact", &.{ .{ 'a', "compact", "", "Busy" }, .{ 'a', "done", "", ok }, three }, "1- 2- 3-" },
        .{ "reclaim", &.{ .{ 'a', "reclaim", "", "ObjectTransactionActive" }, .{ 'a', "done", "", ok }, three }, "1- 2- 3-" },
        .{ "checkpoint", &.{ .{ 'a', "checkpoint", "", "ObjectTransactionActive" }, .{ 'a', "done", "", ok }, three }, "1- 2- 3-" },
        .{ "changed", &.{ .{ 'a', "changed", "", "yes" }, .{ 'a', "done", "", ok }, three }, "1- 2- 3-" },
        .{ "a call that reads", &.{ .{ 'a', "has", "", "yes" }, .{ 'a', "done", "", ok }, three }, "1- 2- 3-" },
    }) |case| {
        errdefer std.debug.print("^ {s}\n", .{case[0]});
        var steps: [10]Pair.Step = undefined;
        steps[0] = .{ 'a', "exec", "create temp table t(a)", ok };
        steps[1] = .{ 'a', "open", temp, "row" };
        @memcpy(steps[2..][0..case[1].len], case[1]);
        try std.testing.expect(try open_statement.play(true, steps[0 .. 2 + case[1].len], open_statement.all_rows, case[2], false));
    }
}

test "#654: a TEMP write with rows left holds one moment of the set, as a SELECT does" {
    const temp = "insert into temp.t select n from main.r returning a";
    const Step = Pair.Step;
    const same = [2][:0]const u8{ "insert into r values (4, 'b')", "insert into vector_store.v values (4)" };
    const mine = [2][:0]const u8{ "insert into r values (5, 'a')", "insert into vector_store.v values (5)" };
    // Another handle commits to main or to the store; then this handle writes
    // to that file, or asks for every file.
    for (same, mine) |theirs, ours| for ([_][]const Step{
        &.{.{ 'a', "exec", ours, "Conflict" }},
        &.{.{ 'a', "exec", "begin immediate", "Conflict" }},
        &.{.{ 'a', "immediate", "", "Conflict" }},
        &.{ .{ 'a', "exec", "begin", "ok" }, .{ 'a', "exec", ours, "Conflict" } },
    }) |after| {
        errdefer std.debug.print("^ {s}; {s}\n", .{ theirs, after[after.len - 1][2] });
        var pair: Pair = undefined;
        try pair.init(true);
        defer pair.d.deinit();
        defer pair.seen.deinit(std.testing.allocator);
        defer pair.closeHandles();
        try pair.a.exec("create temp table t(a)");
        try std.testing.expectEqualStrings("row", try pair.run(&pair.a, "open", temp));
        try std.testing.expectEqualStrings("ok", try pair.run(&pair.b, "exec", theirs));
        for (after) |step| try std.testing.expectEqualStrings(step[3], pair.run(&pair.a, step[1], step[2]) catch |err| @errorName(err));
        // The TEMP write itself goes on, unless its rows went with the
        // transaction. Once it has ended the same write works.
        const ends: []const u8 = if (after.len == 2) "Conflict" else "ok";
        try std.testing.expectEqualStrings(ends, pair.run(&pair.a, "done", "") catch |err| @errorName(err));
        const rows = if (after.len == 2) "0" else "3";
        if (after.len == 2) try pair.a.exec("rollback");
        try std.testing.expectEqualStrings(rows, try Pair.value(&pair.a, "select count(*) from temp.t"));
        try pair.a.sqlite_db.exec(ours);
    };
}
