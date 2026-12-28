//! What a call that failed has to undo is undone, although an interrupt
//! stops SQLite's own `ROLLBACK` (#837); and if a transaction stayed open
//! all the same, it could not harm what other handles commit. The failed
//! allocations are in sqlite_memory_tests.zig. Built with CWAL's test hooks
//! (build.zig: test-cwal-membership-2).

const std = @import("std");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const statements = @import("database_cwal_open_statement_tests.zig");
const Pair = statements.Pair;
const Step = Pair.Step;
const ok = "ok";
const all_rows = statements.all_rows;

/// Every rollback is SQLite's statement alone, and nothing remembers one
/// that failed: the handle is stuck in a transaction.
const stuck = "rollback-by-statement-only,rollback-not-owed";

fn plays(mutate: []const u8, steps: []const Step, want: []const u8, quiet: bool) !bool {
    cwal.fault.mutate = mutate;
    defer cwal.fault.mutate = "";
    return statements.play(false, steps, all_rows, want, quiet);
}

/// A write beside an open query that an interrupt ends, on `a`.
const interrupted = [_]Step{
    .{ 'a', "open", "select n from r", "row" },
    .{ 'a', "open1", "insert into r values (10, 'a') returning n", "row" },
    .{ 'a', "interrupt", "", ok },
    .{ 'a', "drop1", "", ok },
};

test "#837: an interrupted write beside a query leaves no transaction open" {
    if (!cwal_set.available) return error.SkipZigTest;
    const steps = interrupted ++ [_]Step{
        .{ 'b', "exec", "insert into r values (9, 'b')", ok },
        .{ 'a', "drop", "", ok },
        .{ 'a', "auto", "", "closed" },
        .{ 'b', "exec", "insert into r values (8, 'b')", ok },
        .{ 'a', "exec", "insert into r values (7, 'a')", ok },
        .{ 'b', "one", "select count(*) from r", "6" },
    };
    try std.testing.expect(try plays("", &steps, "1- 2- 3- 7a 8b 9b", false));
    try std.testing.expect(!try plays(stuck, &steps, "1- 2- 3- 7a 8b 9b", true));
}

test "#837: a write that SQLite could not undo keeps its files" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Without the rollbacks, the query's end commits the write.
    const steps = interrupted ++ [_]Step{
        .{ 'a', "auto", "", "open" },
        .{ 'b', "exec", "insert into r values (9, 'b')", "Busy" },
        .{ 'a', "drop", "", ok },
        .{ 'a', "auto", "", "closed" },
        .{ 'b', "exec", "insert into r values (9, 'b')", ok },
    };
    try std.testing.expect(try plays(stuck, &steps, "1- 2- 3- 9b 10a", false));
    try std.testing.expect(!try plays(stuck ++ ",open-write-unreserved", &steps, "1- 2- 3- 9b 10a", true));
}

/// `a` is stuck in a transaction with a write, without the file, when `b`
/// commits. At `at`, a point of that commit, `a` runs `sql`.
const Meanwhile = struct {
    var pair: Pair = undefined;
    var point: []const u8 = "";
    var got: []const u8 = "";
    var name_buf: [64]u8 = undefined;

    fn hook(name: []const u8) void {
        if (!std.mem.eql(u8, name, point)) return;
        cwal.test_delay.point_hook = null;
        const what: []const u8 = if (pair.run(&pair.a, "exec", "commit")) |x| x else |err| @errorName(err);
        got = std.fmt.bufPrint(&name_buf, "{s}", .{what}) catch unreachable;
    }

    /// Whether `b`'s commit is kept and `a`'s is refused as `want`.
    fn keeps(mutate: []const u8, checkpoint: bool, want: ?[]const u8) !bool {
        try pair.init(false);
        defer pair.d.deinit();
        defer pair.seen.deinit(std.testing.allocator);
        var closed = false;
        defer if (!closed) pair.closeHandles();
        if (checkpoint) _ = try pair.a.checkpoint(.full);
        cwal.fault.mutate = mutate;
        defer cwal.fault.mutate = "";
        for (interrupted ++ [_]Step{ .{ 'a', "drop", "", ok }, .{ 'a', "auto", "", "open" } }) |step| {
            try std.testing.expectEqualStrings(step[3], try pair.run(&pair.a, step[1], step[2]));
        }
        point = "sync-m0";
        got = "";
        cwal.test_delay.point_hook = hook;
        defer cwal.test_delay.point_hook = null;
        const saved: anyerror!void = pair.b.exec("insert into r values (9, zeroblob(9000))");
        try std.testing.expect(cwal.test_delay.point_hook == null);
        const next: anyerror!void = pair.b.exec("insert into r values (8, 'b')");
        cwal.fault.mutate = "";
        const end = pair.finish("select group_concat(n || ':' || length(w), ' ') from (select n, w from r order by n)", "1:1 2:1 3:1 8:1 9:9000");
        closed = true;
        end catch return false;
        saved catch return false;
        next catch return false;
        return want == null or std.mem.eql(u8, got, want.?);
    }
};

const unreserved = stuck ++ ",open-write-unreserved";

test "#837: a transaction without its files commits nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |checkpoint| {
        errdefer std.debug.print("^ checkpoint {}\n", .{checkpoint});
        try std.testing.expect(try Meanwhile.keeps(unreserved, checkpoint, "Conflict"));
        try std.testing.expect(!try Meanwhile.keeps(unreserved ++ ",unreserved-commits", checkpoint, "Conflict"));
    }
}

test "#837: a failed commit without its files cuts nothing off another handle's" {
    if (!cwal_set.available) return error.SkipZigTest;
    try std.testing.expect(try Meanwhile.keeps(unreserved ++ ",unreserved-commits", false, null));
    try std.testing.expect(!try Meanwhile.keeps(unreserved ++ ",unreserved-commits,unreserved-truncated", false, null));
}

/// Everything is checkpointed, and `a`, stuck without the file, reads
/// without a place in the WAL. A read of a third handle keeps the WAL from
/// starting again when `b` commits. After that read, `a` writes more than its
/// page cache holds.
fn restart(mutate: []const u8) !bool {
    var pair: Pair = undefined;
    try pair.init(false);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    var closed = false;
    defer if (!closed) pair.closeHandles();
    var reader = try zova.Database.open(pair.main);
    defer if (!closed) reader.deinit();
    try pair.a.exec("pragma cache_size = 10");
    try pair.b.exec("insert into r values (4, '-')");
    var read = try reader.prepare("select n from r");
    _ = try read.step();
    _ = try pair.a.checkpoint(.full);
    cwal.fault.mutate = mutate;
    defer cwal.fault.mutate = "";
    for (interrupted ++ [_]Step{ .{ 'a', "drop", "", ok }, .{ 'a', "auto", "", "open" } }) |step| {
        try std.testing.expectEqualStrings(step[3], try pair.run(&pair.a, step[1], step[2]));
    }
    try pair.b.exec("insert into r values (9, 'b')");
    read.deinit();
    pair.a.exec("with recursive n(i) as (values (1000) union all select i + 1 from n where i < 1200) insert into r select i, zeroblob(3000) from n") catch {};
    const there = std.mem.eql(u8, "5", try Pair.value(&reader, "select count(*) from r"));
    pair.a.rollback() catch {};
    const next: anyerror!void = pair.b.exec("insert into r values (8, 'b')");
    cwal.fault.mutate = "";
    reader.deinit();
    const end = pair.finish(all_rows, "1- 2- 3- 4- 8b 9b");
    closed = true;
    end catch return false;
    next catch return false;
    return there;
}

test "#837: a write without its file never starts the WAL again" {
    if (!cwal_set.available) return error.SkipZigTest;
    try std.testing.expect(try restart(unreserved));
    try std.testing.expect(!try restart(unreserved ++ ",unreserved-restart"));
}

/// Two queries of `a` go on after the write beside them was undone, while `b`
/// changes every row, checkpoints and starts the WAL again.
fn readsOn(queries: usize, checkpoint: []const u8) !void {
    var pair: Pair = undefined;
    try pair.init(false);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    var closed = false;
    defer if (!closed) pair.closeHandles();
    try pair.b.exec("create table big(n integer primary key, v, w)");
    try pair.b.exec("with recursive i(n) as (values (1) union all select n + 1 from i where n < 300) insert into big select n, 'old', zeroblob(1000) from i");
    try pair.b.exec("update big set w = zeroblob(1001)");
    try pair.a.exec("pragma cache_size = 5");
    var reads: [2]sqlite.Statement = undefined;
    for (reads[0..queries]) |*read| {
        read.* = try pair.a.sqlite_db.prepare("select v, length(w) from big");
        try std.testing.expectEqual(.row, try read.step());
    }
    var write = try pair.a.sqlite_db.prepare("insert into r values (10, 'a') returning n");
    try std.testing.expectEqual(.row, try write.step());
    sqlite.c.sqlite3_interrupt(pair.a.sqlite_db.handle);
    try std.testing.expectError(error.Interrupt, write.finalize());
    for ([_][:0]const u8{ "new", "newer" }) |v| {
        var sql: [80]u8 = undefined;
        try pair.b.exec(try std.fmt.bufPrintSentinel(&sql, "update big set v = '{s}', w = zeroblob(1002)", .{v}, 0));
        _ = pair.run(&pair.b, checkpoint, "") catch |err| if (err != error.Busy) return err;
    }
    for (reads[0..queries]) |*read| {
        // The interrupt may end the query, but it never shows another's rows.
        while (read.step() catch null) |step| {
            if (step != .row) break;
            try std.testing.expectEqualStrings("old", read.columnText(0));
            try std.testing.expectEqual(1001, read.columnInt64(1));
        }
        read.deinit();
    }
    try std.testing.expectEqualStrings("0", try Pair.value(&pair.a, "select count(*) from big where v <> 'newer'"));
    try pair.a.exec("insert into r values (7, 'a')");
    const end = pair.finish(all_rows, "1- 2- 3- 7a");
    closed = true;
    try end;
}

test "#837: one open query and another handle's checkpoint after an undone write" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "checkpoint", "full", "truncate" }) |checkpoint| try readsOn(1, checkpoint);
}

test "#837: two open queries and another handle's checkpoint after an undone write" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "checkpoint", "full", "truncate" }) |checkpoint| try readsOn(2, checkpoint);
}

/// The caller's transaction, which a failed call had to give up beside an
/// open query.
const lost = [_]Step{
    .{ 'a', "open", "select n from r", "row" },
    .{ 'a', "begin", "", ok },
    .{ 'a', "exec", "insert into r values (7, 'a')", ok },
    .{ 'a', "lose", "", ok },
    .{ 'a', "auto", "", "closed" },
    .{ 'a', "stuck", "", "yes" },
    .{ 'b', "exec", "insert into r values (9, 'b')", ok },
};

test "#837: when a failed call gives up the caller's transaction, every statement fails until the rollback" {
    if (!cwal_set.available) return error.SkipZigTest;
    const refused = [_]Step{
        .{ 'a', "exec", "insert into r values (6, 'a')", "Conflict" },
        .{ 'a', "one", "select count(*) from r", "Conflict" },
        .{ 'a', "exec", "commit", "Conflict" },
        .{ 'a', "commit", "", "Conflict" },
        .{ 'a', "exec", "savepoint x", "Conflict" },
        .{ 'a', "savepoint", "", "Conflict" },
        .{ 'a', "release", "", "Conflict" },
        .{ 'a', "exec", "rollback to x", "Conflict" },
        .{ 'a', "begin", "", "Conflict" },
        .{ 'a', "exec", "begin", "Conflict" },
        .{ 'a', "kv", "", "Conflict" },
        .{ 'a', "keys", "", "Conflict" },
        .{ 'a', "object", "", "Conflict" },
        .{ 'a', "vector", "", "Conflict" },
        .{ 'a', "trgm", "", "Conflict" },
        .{ 'a', "stuck", "", "yes" },
    };
    const after = [_]Step{
        .{ 'a', "stuck", "", "no" },
        .{ 'a', "exec", "insert into r values (8, 'a')", ok },
        .{ 'b', "one", "select count(*) from r", "5" },
    };
    // SQLite's interrupt lasts until no statement is open.
    const ended = lost ++ [_]Step{.{ 'a', "drop", "", ok }} ++ refused;
    for ([_]Step{ .{ 'a', "rollback", "", ok }, .{ 'a', "exec", "rollback", ok } }) |rollback|
        try std.testing.expect(try plays("", &(ended ++ [_]Step{rollback} ++ after), "1- 2- 3- 8a 9b", false));
    // The rollback also works while the query is open.
    const beside = lost ++ [_]Step{ .{ 'a', "commit", "", "Conflict" }, .{ 'a', "rollback", "", ok }, .{ 'a', "drop", "", ok } } ++ after;
    try std.testing.expect(try plays("", &beside, "1- 2- 3- 8a 9b", false));
    // Without the rule, the next write is saved without the first one.
    const next = lost ++ [_]Step{.{ 'a', "drop", "", ok }} ++ refused[0..1].*;
    try std.testing.expect(!try plays("lost-transaction-goes-on", &next, "1- 2- 3- 9b", true));
    // Without the rollback, half of the failed call is still there.
    try std.testing.expect(!try plays("failed-undo-kept", &lost, "1- 2- 3- 9b", true));
}

test "#837: a query goes on after the caller's transaction is given up, a write does not" {
    if (!cwal_set.available) return error.SkipZigTest;
    try std.testing.expect(try plays("", &(lost ++ [_]Step{
        .{ 'a', "column", "", "1" },
        .{ 'a', "reset", "", ok },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "next", "", "row" },
        .{ 'a', "done", "", ok },
    }), "1- 2- 3- 9b", false));
    const inside = [_]Step{
        .{ 'a', "open1", "select n from r", "row" },
        .{ 'a', "begin", "", ok },
        .{ 'a', "savepoint", "", ok },
        .{ 'a', "lose", "", ok },
        .{ 'a', "drop1", "", ok },
        .{ 'a', "release", "", "Conflict" },
        .{ 'a', "exec", "rollback to zz", "Conflict" },
        .{ 'a', "commit", "", "Conflict" },
        .{ 'a', "rollback", "", ok },
    };
    try std.testing.expect(try plays("", &inside, "1- 2- 3-", false));
}

test "#837: when SQLite itself drops the caller's transaction, the next write is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    // SQLite rolls back everything when a write is interrupted.
    const steps = [_]Step{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "begin", "", ok },
        .{ 'a', "exec", "insert into r values (7, 'a')", ok },
        .{ 'a', "open1", "insert into r values (6, 'a') returning n", "row" },
        .{ 'a', "interrupt", "", ok },
        .{ 'a', "next1", "", "Interrupt" },
        .{ 'a', "drop1", "", ok },
        .{ 'a', "drop", "", ok },
        .{ 'a', "auto", "", "closed" },
        .{ 'a', "exec", "insert into r values (8, 'a')", "Conflict" },
        .{ 'a', "commit", "", "Conflict" },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
    };
    try std.testing.expect(try plays("", &steps, "1- 2- 3- 9a", false));
    try std.testing.expect(!try plays("lost-transaction-goes-on", &steps, "1- 2- 3- 9a", true));
}

test "#837: a write with rows left ends with Conflict when its transaction is given up" {
    if (!cwal_set.available) return error.SkipZigTest;
    const steps = [_]Step{
        .{ 'a', "open1", "select n from r", "row" },
        .{ 'a', "begin", "", ok },
        .{ 'a', "open", "insert into r select n + 10, 'a' from r returning n", "row" },
        .{ 'a', "abandon", "", ok },
        .{ 'a', "next", "", "Conflict" },
        .{ 'a', "drop", "", ok },
        .{ 'a', "commit", "", "Conflict" },
        .{ 'a', "drop1", "", ok },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "exec", "insert into r values (8, 'a')", ok },
    };
    try std.testing.expect(try plays("", &steps, "1- 2- 3- 8a", false));
    try std.testing.expect(!try plays("open-write-loss-unnoticed", &steps, "1- 2- 3- 8a", true));
}

test "#837: OR ROLLBACK stays SQLite's: the next statement runs by itself" {
    if (!cwal_set.available) return error.SkipZigTest;
    try std.testing.expect(try plays("", &.{
        .{ 'a', "exec", "create unique index i on r(n)", ok },
        .{ 'a', "begin", "", ok },
        .{ 'a', "exec", "insert into r values (7, 'a')", ok },
        .{ 'a', "exec", "insert or rollback into r values (1, 'a')", "Constraint" },
        .{ 'a', "auto", "", "closed" },
        .{ 'a', "stuck", "", "no" },
        .{ 'a', "exec", "insert into r values (8, 'a')", ok },
    }, "1- 2- 3- 8a", false));
}

/// A transaction of `db` in which `sql` fails with SQLite's code `want`. Whether SQLite
/// rolled back the whole transaction, and then: on files, every statement
/// and `commit` are refused until `rollback`, and in memory the next
/// statement is saved by itself. The first `fault` in `sql` fails, if any.
fn failsInside(db: *zova.Database, sql: [:0]const u8, fault: ?[]const u8, want: c_int) !bool {
    const files = db.sqlite_db.coordinator() != null;
    try db.begin();
    try db.exec("insert into r values (7, 'a')");
    {
        cwal.fault.fail_seen = 0;
        cwal.fault.fail_at = 1;
        cwal.fault.fail_tag = fault;
        defer cwal.fault.fail_tag = null;
        defer cwal.fault.fail_at = 0;
        try std.testing.expectError(error.SqliteError, db.exec(sql));
        try std.testing.expectEqual(want, sqlite.c.sqlite3_errcode(db.sqlite_db.handle) & 0xff);
    }
    const dropped = sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0;
    if (dropped and files) {
        try std.testing.expectError(error.Conflict, db.exec("insert into r values (8, 'a')"));
        try std.testing.expectError(error.Conflict, db.commit());
        try db.rollback();
        try db.exec("insert into r values (9, 'a')");
    } else if (dropped) {
        try db.exec("insert into r values (9, 'a')");
        if (db.commit()) |_| return error.TestUnexpectedResult else |_| {}
        if (db.rollback()) |_| return error.TestUnexpectedResult else |_| {}
    } else {
        try db.exec("insert into r values (9, 'a')");
        try db.commit();
    }
    var rows = try db.prepare("select group_concat(n, ' ') from (select n from r where n > 3 order by n)");
    defer rows.deinit();
    _ = try rows.step();
    try std.testing.expectEqualStrings(if (dropped) "9" else "7 9", rows.columnText(0));
    return dropped;
}

test "#837: a full disk in a plain statement, on files and in memory" {
    if (!cwal_set.available) return error.SkipZigTest;
    const limit = "pragma max_page_count = 1";
    // One row has no savepoint of its own, several have one.
    const one = "insert into r values (4, zeroblob(300000))";
    const several = "insert into r values (4, 'a'), (5, zeroblob(300000))";
    for ([_]bool{ true, false }) |files| for ([_][:0]const u8{ one, several }) |sql| {
        var pair: Pair = undefined;
        try pair.init(false);
        defer pair.d.deinit();
        defer pair.seen.deinit(std.testing.allocator);
        defer pair.closeHandles();
        var memory = try zova.Database.createMemory();
        defer memory.deinit();
        try memory.exec("create table r(n, w)");
        const db = if (files) &pair.a else &memory;
        // SQLite takes the current size when the limit is below it.
        try db.exec(limit);
        try std.testing.expectEqual(sql.ptr == one.ptr, try failsInside(db, sql, null, sqlite.c.SQLITE_FULL));
    };
}

test "#837: an I/O error in a plain statement ends the caller's transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer cwal.fault.fail_full = false;
    // The first writes the WAL because the page cache is full, the second
    // reads pages that are not in memory.
    for ([_][2][:0]const u8{
        .{ "write-wal", "insert into r select 5, zeroblob(3000) from (select 1 union all select 2 union all select 3), r a, r b" },
        .{ "read-db,read-wal", "select sum(length(w)) from big" },
    }) |case| for ([_]bool{ false, true }) |full| {
        var pair: Pair = undefined;
        try pair.init(false);
        defer pair.d.deinit();
        defer pair.seen.deinit(std.testing.allocator);
        defer pair.closeHandles();
        try pair.b.exec("create table big(w); insert into big select zeroblob(3000) from r a, r b, r c");
        try pair.a.exec("pragma cache_size = 5");
        cwal.fault.fail_full = full and std.mem.eql(u8, case[0], "write-wal");
        try std.testing.expect(try failsInside(&pair.a, case[1], case[0], if (cwal.fault.fail_full) sqlite.c.SQLITE_FULL else sqlite.c.SQLITE_IOERR));
    };
}

test "#848: only a read-only handle goes on after an error that ends its transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    var pair: Pair = undefined;
    try pair.init(false);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    defer pair.closeHandles();
    try pair.b.exec("create table big(w); insert into big select zeroblob(3000) from r a, r b, r c");
    var reader = try zova.Database.openWithOptions(pair.main, .{ .read_only = true });
    defer reader.deinit();
    for ([_]*zova.Database{ &reader, &pair.a }, [_]bool{ true, false }) |db, goes_on| {
        errdefer std.debug.print("^ read-only: {}\n", .{goes_on});
        try db.exec("pragma cache_size = 5");
        db.sqlite_db.readOnWhenDropped();
        try db.begin();
        if (!goes_on) try db.exec("insert into r values (7, 'a')");
        {
            cwal.fault.fail_seen = 0;
            cwal.fault.fail_at = 1;
            cwal.fault.fail_tag = "read-db,read-wal";
            defer cwal.fault.fail_tag = null;
            defer cwal.fault.fail_at = 0;
            try std.testing.expectError(error.SqliteError, db.exec("select sum(length(w)) from big"));
        }
        try std.testing.expect(sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0);
        if (goes_on) {
            try db.exec("select sum(length(w)) from big");
        } else {
            try std.testing.expectError(error.Conflict, db.exec("select sum(length(w)) from big"));
            try std.testing.expectError(error.Conflict, db.exec("insert into r values (8, 'a')"));
            try db.rollback();
        }
    }
}

test "#837: an in-memory database keeps SQLite's rule, and half of a failed call is never saved" {
    var db = try zova.Database.create(":memory:");
    defer db.deinit();
    try db.exec("create table r(n)");
    var query = try db.prepare("select 1 union all select 2");
    _ = try query.step();
    try db.begin();
    try db.exec("insert into r values (7)");
    const owner = try db.sqlite_db.startSavepoint("zova_call");
    try db.exec("insert into r values (5)");
    sqlite.c.sqlite3_interrupt(db.sqlite_db.handle);
    db.sqlite_db.undoSavepoint("zova_call", owner);
    try std.testing.expect(sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0);
    query.deinit();
    try std.testing.expectError(error.SqliteError, db.commit());
    try db.exec("insert into r values (8)");
    var sum = try db.prepare("select group_concat(n) from r");
    defer sum.deinit();
    _ = try sum.step();
    try std.testing.expectEqualStrings("8", sum.columnText(0));
}

test "#837: a notification of a transaction that was given up is never delivered" {
    if (!cwal_set.available) return error.SkipZigTest;
    var pair: Pair = undefined;
    try pair.init(false);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    defer pair.closeHandles();
    var inbox = try pair.a.listen("m");
    defer inbox.deinit();
    _ = try pair.run(&pair.a, "open", "select n from r");
    try pair.a.begin();
    try pair.a.notify("m", "lost");
    _ = try pair.run(&pair.a, "lose", "");
    _ = try pair.run(&pair.a, "drop", "");
    try pair.a.rollback();
    try pair.a.begin();
    try pair.a.notify("m", "saved");
    try pair.a.commit();
    var first = (try inbox.tryReceive(std.testing.allocator)) orelse return error.TestUnexpectedResult;
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("saved", first.payload);
    try std.testing.expect(try inbox.tryReceive(std.testing.allocator) == null);
}

/// The SQL function `half()`: a Zova call that fails while the statement
/// which called it runs, and is interrupted before it can undo its write.
const Half = struct {
    var db: *zova.Database = undefined;
    var rollback: anyerror!void = {};

    fn call(context: ?*sqlite.c.sqlite3_context, _: c_int, _: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
        const raw = &db.sqlite_db;
        const owner = raw.startSavepoint("zova_call") catch return;
        raw.exec("insert into r values (5, 'half')") catch {};
        sqlite.c.sqlite3_interrupt(raw.handle);
        raw.undoSavepoint("zova_call", owner);
        rollback = raw.rollback();
        // The function hides the failure from its statement.
        sqlite.c.sqlite3_result_int(context, 1);
    }

    /// In the caller's transaction or in none. What went wrong, or "": nothing
    /// of the call is left, and the caller learns that the transaction is lost.
    fn run(mutate: []const u8, inside: bool) ![]const u8 {
        cwal.fault.mutate = mutate;
        defer cwal.fault.mutate = "";
        var pair: Pair = undefined;
        try pair.init(false);
        defer pair.d.deinit();
        defer pair.seen.deinit(std.testing.allocator);
        defer pair.closeHandles();
        db = &pair.a;
        const handle = pair.a.sqlite_db.handle;
        try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_function_v2(handle, "half", 0, sqlite.c.SQLITE_UTF8 | sqlite.c.SQLITE_DIRECTONLY, null, call, null, null, null));
        if (inside) {
            try pair.a.begin();
            try pair.a.exec("insert into r values (7, 'a')");
        }
        rollback = {};
        const result = pair.a.exec("select half()");
        // A rollback inside the statement cannot happen, and says so.
        if (rollback) |_| return "rolled back inside" else |err| if (err != error.Misuse) return @errorName(err);
        if (result) |_| return "reported as done" else |_| {}
        if (sqlite.c.sqlite3_get_autocommit(handle) == 0) return "still open";
        if (pair.a.sqlite_db.conflicted() != inside) return "conflict";
        if (inside) {
            if (pair.a.commit()) |_| return "committed" else |err| if (err != error.Conflict) return @errorName(err);
            try pair.a.rollback();
        }
        try pair.a.exec("insert into r values (8, 'a')");
        var rows = try pair.b.prepare("select count(*), max(n) from r");
        defer rows.deinit();
        _ = try rows.step();
        return if (rows.columnInt64(0) == 4 and rows.columnInt64(1) == 8) "" else "wrong rows";
    }
};

test "#837: what a call inside an SQL function could not undo is rolled back when the statement returns" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ true, false }) |inside| {
        try std.testing.expectEqualStrings("", try Half.run("", inside));
        try std.testing.expect((try Half.run("rollback-not-owed", inside)).len != 0);
    }
}

/// The SQL function `ending(how)`: ends the caller's transaction, 1 with
/// `commit` and 0 with `rollback`, and fails.
fn ending(context: ?*sqlite.c.sqlite3_context, _: c_int, args: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
    const how = sqlite.c.sqlite3_value_int(args[0]);
    (if (how == 1) Half.db.commit() else Half.db.rollback()) catch return sqlite.c.sqlite3_result_error(context, "not ended", -1);
    sqlite.c.sqlite3_result_error(context, "ended", -1);
}

test "#837: an SQL function that ends the transaction itself leaves no Conflict behind" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer cwal.fault.mutate = "";
    for ([_][]const u8{ "", "inner-end-not-asked" }) |mutate| for ([_][:0]const u8{ "select ending(0) from r", "select ending(1) from r" }, 0..) |sql, commits| {
        cwal.fault.mutate = mutate;
        var pair: Pair = undefined;
        try pair.init(false);
        defer pair.d.deinit();
        defer pair.seen.deinit(std.testing.allocator);
        defer pair.closeHandles();
        Half.db = &pair.a;
        const handle = pair.a.sqlite_db.handle;
        try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_function_v2(handle, "ending", 1, sqlite.c.SQLITE_UTF8 | sqlite.c.SQLITE_DIRECTONLY, null, ending, null, null, null));
        try pair.a.begin();
        try pair.a.exec("insert into r values (7, 'a')");
        if (pair.a.exec(sql)) |_| return error.TestUnexpectedResult else |_| {}
        try std.testing.expect(sqlite.c.sqlite3_get_autocommit(handle) != 0);
        try std.testing.expectEqual(mutate.len != 0, pair.a.sqlite_db.conflicted());
        if (mutate.len != 0) continue;
        try pair.a.exec("insert into r values (8, 'a')");
        try std.testing.expectEqualStrings(if (commits == 1) "7 8" else "8", try Pair.value(&pair.b, "select group_concat(n, ' ') from (select n from r where n > 3 order by n)"));
    };
}
