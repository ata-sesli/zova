//! A write whose transaction is rolled back under it, by a failure inside it
//! that it is not told, goes on: it saves nothing more and never says ok
//! (#883). Built with CWAL's test hooks (build.zig: test-cwal-membership-6),
//! because the tests replace SQLite's allocator.

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const failed_read = @import("database_failed_read_tests.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};

const testing = std.testing;
const c = sqlite.c;
const Database = zova.Database;

const Fault = enum {
    read_wal,
    read_file,
    memory,

    fn arm(fault: Fault, at: usize) void {
        if (fault == .memory) return failed_read.failAllocation(at);
        cwal.fault.fail_seen = 0;
        cwal.fault.fail_at = at;
        cwal.fault.fail_tag = if (fault == .read_wal) "read-wal" else "read-db";
    }

    /// Whether the point was reached.
    fn disarm(fault: Fault, at: usize) bool {
        if (fault == .memory) return failed_read.endFailure() >= at;
        cwal.fault.fail_tag = null;
        cwal.fault.fail_at = 0;
        return cwal.fault.fail_seen >= at;
    }
};

/// Where the write runs.
const Place = enum { alone, begin, savepoint };

/// Each writes 81 rows of `r`, `f` or `temp.own`, or none.
const Write = struct {
    sql: [:0]const u8,
    count: [:0]const u8 = "select count(*) from r where id < 200",
    all: i64 = 81,
    /// It ends with a constraint error of its own.
    breaks: bool = false,
    /// It writes an FTS5 table after the rollback under it, which FTS5's own
    /// checks in a `-Dsqlite-invariants` build end the process for.
    unchecked: bool = false,
};

const numbers = "with recursive n(i) as (values(100) union all select i + 1 from n where i < 180) ";
const writes = [_]Write{
    .{ .sql = numbers ++ "insert into r select i, i, i + 1 from n" },
    .{ .sql = numbers ++ "insert into r select i, i, case when i = 170 then 0 else i + 1 end from n", .breaks = true },
    .{ .sql = numbers ++ "insert into g select i, i from n", .unchecked = true },
    .{ .sql = numbers ++ "insert into g select i, i + 1000 * (i = 170) from n", .breaks = true, .unchecked = true },
    // From row 120 on, it writes nothing but the TEMP table.
    .{ .sql = numbers ++ "insert into temp.own select i from n", .count = "select count(*) from temp.own" },
};

const fill = "with recursive n(i) as (values(200) union all select i + 1 from n where i < 900) ";
const schema =
    \\create table log(x); create table w(id integer primary key);
    \\create virtual table r using rtree(id, x0, x1);
    \\create virtual table f using fts5(x);
    \\create table g(id integer primary key, k check (k < 1000));
    \\create trigger gg after insert on g begin
    \\  insert into r values (new.id, new.id, new.id + 1);
    \\  insert into f(rowid, x) values (new.id, 'w' || new.id || ' common');
    \\end;
;

fn number(db: *Database, sql: [:0]const u8) !i64 {
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

fn finish(statement: *sqlite.Statement) !void {
    errdefer statement.reset() catch {};
    while (try statement.step() == .row) {}
}

fn indexesWhole(db: *Database) !void {
    try db.exec("insert into f(f) values ('integrity-check')");
    try testing.expectEqual(0, try number(db, "select rtreecheck('r') <> 'ok'"));
}

/// Runs `write` with the failure at each point in turn. Returns how often it
/// lost what was there before it.
fn sweep(write: Write, place: Place, beside: bool, fault: Fault) !usize {
    var dir = membership.Dir.init();
    defer dir.deinit();
    const main = try dir.path("main.zova");
    try membership.createSet(main, try dir.path("store.zova"));
    {
        var db = try Database.open(main);
        defer db.deinit();
        try db.exec(schema);
        try db.exec(fill ++ "insert into r select i, i, i + 1 from n");
        try db.exec(fill ++ "insert into f(rowid, x) select i, 'w' || i || ' common' from n");
    }
    var lost: usize = 0;
    var at: usize = 1;
    while (true) : (at += if (fault == .memory) 31 else 7) {
        errdefer std.debug.print("^ {s}, {t}, beside an open write {}, {t} {d}\n", .{ write.sql, place, beside, fault, at });
        var db = try Database.open(main);
        defer db.deinit();
        try db.exec("create table temp.own(x); create temp trigger ot after insert on temp.own when new.x < 120 begin insert into r values (new.x, new.x, new.x + 1); end");
        try db.exec("delete from log; delete from w; delete from g; delete from r where id < 200; delete from f where rowid < 200; pragma main.cache_size = 5");
        if (fault == .read_file) _ = try db.checkpoint(.truncate) else try db.exec("update r set x1 = x1 where id % 10 = 0; insert into f(f) values ('optimize')");
        _ = c.sqlite3_db_release_memory(db.sqlite_db.handle);
        switch (place) {
            .alone => {},
            .begin => try db.begin(),
            .savepoint => try db.savepoint("s"),
        }
        try db.exec("insert into log values ('before')");
        var open: ?sqlite.Statement = null;
        defer if (open) |*statement| statement.deinit();
        if (beside) {
            open = try db.sqlite_db.prepare("insert into w values (1), (2), (3) returning id");
            try testing.expect(try open.?.step() == .row);
        }

        fault.arm(at);
        const written: anyerror!void = db.exec(write.sql);
        const reached = fault.disarm(at);

        const later: anyerror!void = db.exec("insert into log values ('after')");
        const opened: anyerror!void = if (open) |*statement| finish(statement) else {};
        const ended: anyerror!void = switch (place) {
            .alone => {},
            .begin => db.commit(),
            .savepoint => db.releaseSavepoint("s"),
        };
        errdefer std.debug.print("  the write {any}, a later one {any}, the open one {any}, the end {any}\n", .{ written, later, opened, ended });
        if (ended) {} else |_| try db.rollback();
        if (!reached) {
            if (write.breaks) try testing.expect(std.meta.isError(written)) else try written;
            try later;
            try opened;
            try ended;
        }

        // What each call said is what is there.
        const rest = !std.meta.isError(ended);
        const rows = try number(&db, write.count);
        try testing.expectEqual(if (rest and !std.meta.isError(written)) write.all else 0, rows);
        try testing.expectEqual(@intFromBool(rest), try number(&db, "select count(*) from log where x = 'before'"));
        // It is a part of the open write, unless that had lost its rows before:
        // if the end of both fails, neither is saved.
        const together = if (opened) |_| true else |err| err == error.Conflict;
        try testing.expectEqual(@intFromBool(rest and together and !std.meta.isError(later)), try number(&db, "select count(*) from log where x = 'after'"));
        if (beside) try testing.expectEqual(@as(i64, if (rest and !std.meta.isError(opened)) 3 else 0), try number(&db, "select count(*) from w"));
        if (!rest or std.meta.isError(opened)) lost += 1;
        try indexesWhole(&db);
        // Nothing of it is left for the next write to save.
        try db.exec("insert into f(rowid, x) values (190, 'new')");
        try indexesWhole(&db);
        if (std.meta.isError(written) or !rest) try testing.expectEqual(0, try number(&db, "select count(*) from f where f match 'w150'"));
        try db.exec("delete from f where rowid = 190");
        if (!reached) return lost;
    }
}

fn checkedBuild() bool {
    return c.sqlite3_compileoption_used("DEBUG") != 0;
}

fn all(which: []const Write, faults: []const Fault) !usize {
    if (!cwal_set.available) return error.SkipZigTest;
    try failed_read.install();
    var lost: usize = 0;
    for (which) |write| {
        if (write.unchecked and checkedBuild()) continue;
        for (std.enums.values(Place)) |place| for ([_]bool{ false, true }) |beside| for (faults) |fault| {
            lost += try sweep(write, place, beside, fault);
        };
    }
    return lost;
}

test "#883: a write that lost its transaction to a failed read saves nothing more" {
    try testing.expect(try all(&writes, &.{ .read_wal, .read_file }) != 0);
}

test "#883: a write that lost its transaction for want of memory saves nothing more" {
    _ = try all(&writes, &.{.memory});
}

/// A rollback that the SQL asks for ends the transaction, and the handle goes
/// on.
fn askedFor() !void {
    var dir = membership.Dir.init();
    defer dir.deinit();
    const main = try dir.path("main.zova");
    try membership.createSet(main, try dir.path("store.zova"));
    var db = try Database.open(main);
    defer db.deinit();
    try db.exec("create table t(x unique); insert into t values (1); create table q(x); create trigger qq after insert on q begin select raise(rollback, 'no'); end");
    for ([_][:0]const u8{ "insert or rollback into t values (2), (1)", "insert into q values (1)" }) |sql| {
        try db.begin();
        try db.exec("insert into t values (5)");
        try testing.expectError(error.Constraint, db.exec(sql));
        try testing.expect(!db.sqlite_db.conflicted());
        try db.exec("insert into t values (6)");
        try testing.expectEqual(2, try number(&db, "select count(*) from t"));
        try db.exec("delete from t where x = 6");
    }
    // One that breaks a rule and undoes only itself loses nothing.
    try db.begin();
    try db.exec("insert into t values (7)");
    try testing.expectError(error.Constraint, db.exec("insert into t values (8), (1)"));
    try db.commit();
    try testing.expectEqual(2, try number(&db, "select count(*) from t"));
}

test "#883: a rollback that the SQL asked for is no lost write" {
    if (!cwal_set.available) return error.SkipZigTest;
    try askedFor();
}

fn failedReads() !void {
    _ = try all(&writes, &.{ .read_wal, .read_file });
}

test "#883: each rule is needed" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer cwal.fault.mutate = "";
    var missed: usize = 0;
    for ([_]struct { []const u8, *const fn () anyerror!void }{
        .{ "lost-write-is-done", failedReads },
        .{ "lost-write-commits", failedReads },
        .{ "lost-part-by-success-only", failedReads },
        .{ "index-terms-kept", failedReads },
        .{ "own-rollback-noted", askedFor },
    }) |one| {
        if (checkedBuild() and std.mem.eql(u8, one[0], "index-terms-kept")) continue;
        cwal.fault.mutate = one[0];
        if (one[1]()) |_| {
            missed += 1;
            std.debug.print("mutation {s} is not noticed\n", .{one[0]});
        } else |_| {}
    }
    try testing.expectEqual(0, missed);
}
