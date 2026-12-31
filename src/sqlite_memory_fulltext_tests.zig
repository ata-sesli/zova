//! A failure while FTS5 writes the terms that it keeps in memory (#869). It
//! does so when a write, a savepoint or a release begins, so the failure hits
//! the rows of earlier, finished inserts. After it, the transaction either
//! commits those rows with a whole index, or is gone; and nothing stays of the
//! call that failed. Failed allocations, interrupts and disk errors, in memory
//! and on a file, whose handle has or has not used the table before. The
//! allocator is sqlite_memory_tests.zig's (build.zig: test-sqlite-memory).
//!
//! On a file the suite tries every 13th point of each case.
//! `ZOVA_MEMORY_STRIDE=1` tries them all.

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const helper = @import("sqlite_memory_tests.zig");
const test_support = @import("zova_test_support.zig");

const c = sqlite.c;
const Database = zova.Database;
const testing = std.testing;

const Place = enum { memory, used, opened };

const Fault = union(enum) {
    memory: helper.Failures,
    disk: [:0]const u8,

    fn arm(self: Fault, db: *Database, at: usize) void {
        switch (self) {
            .memory => |failures| helper.startFailing(db, at, failures),
            .disk => |tag| {
                cwal.fault.fail_seen = 0;
                cwal.fault.fail_at = at;
                cwal.fault.fail_tag = tag;
            },
        }
    }

    fn disarm(self: Fault) usize {
        switch (self) {
            .memory => |failures| return helper.stopFailing(failures),
            .disk => {
                cwal.fault.fail_tag = null;
                return @intCast(cwal.fault.fail_seen);
            },
        }
    }
};

/// What is written and done in the transaction before the call that fails.
const Case = struct {
    before: [:0]const u8,
    call: [:0]const u8,
    /// Counts what the call wrote.
    wrote: [:0]const u8 = "select 0",
};

const two_rows = "insert into ft(rowid, x) values (49, 'all forty'), (50, 'all fifty')";
const cases = [_]Case{
    .{ .before = two_rows, .call = "insert into u values (1), (2)", .wrote = "select count(*) from u" },
    .{ .before = "insert into ft(rowid, x) values (50, 'all fifty')", .call = "insert into u values (1), (2)", .wrote = "select count(*) from u" },
    .{ .before = two_rows ++ "; update ft set x = 'all new' where rowid < 3; delete from ft where rowid = 3", .call = "insert into u values (1), (2)", .wrote = "select count(*) from u" },
    .{ .before = two_rows, .call = "savepoint s" },
    .{ .before = "savepoint a; insert into ft(rowid, x) values (49, 'all forty'); savepoint b; insert into ft(rowid, x) values (50, 'all fifty'), (51, 'all more')", .call = "release a" },
    .{ .before = "savepoint a; insert into ft(rowid, x) values (49, 'all forty'); savepoint b; savepoint d; insert into ft(rowid, x) values (50, 'all fifty'), (51, 'all more')", .call = "release b" },
    .{ .before = two_rows, .call = "insert into ft(rowid, x) values (60, 'all sixty'), (61, 'all one')", .wrote = "select count(*) from ft_content where id in (60, 61)" },
    .{ .before = "savepoint a; " ++ two_rows ++ "; insert into u values (8), (9); insert into ft(rowid, x) values (51, 'all more')", .call = "insert into u values (1), (2)", .wrote = "select count(*) from u where i < 3" },
};

/// What the program does next, before its commit.
const laters = [_][:0]const u8{
    "",
    "insert into log values (1)",
    "update ft set x = 'all changed' where rowid = 50",
    "insert into ft(rowid, x) values (2000, 'all last')",
    "savepoint z; update ft set x = 'all changed' where rowid = 50; rollback to z; release z",
};

fn number(db: *Database, sql: [:0]const u8) !i64 {
    var query = try db.prepare(sql);
    defer query.deinit();
    try testing.expectEqual(.row, try query.step());
    return query.columnInt64(0);
}

const old_rows = 40;

/// Whether there was a point `at`, and what came of it.
const Outcome = enum { none, saved, lost };

fn once(place: Place, case: Case, later: [:0]const u8, fault: Fault, at: usize) !Outcome {
    errdefer std.debug.print("^ {t}, {s}, then {s}, then \"{s}\", {any} at {d}\n", .{ place, case.before, case.call, later, fault, at });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&buffer, &tmp.sub_path, "fulltext.zova");
    var db = if (place == .memory) try Database.createMemory() else try Database.create(path);
    defer db.deinit();
    try db.exec("create table u(i integer primary key); create table log(x); create virtual table ft using fts5(x)");
    try db.exec("with recursive n(i) as (values (1) union all select i + 1 from n where i < 40) insert into ft(rowid, x) select i, 'all old ' || i from n");
    if (place == .opened) {
        const again = try Database.open(path);
        db.deinit();
        db = again;
    }
    if (place != .memory) try db.exec("pragma cache_size = 3");
    try db.begin();
    try db.exec(case.before);
    const rows = try number(&db, "select count(*) from ft_content");

    fault.arm(&db, at);
    const result = db.exec(case.call);
    if (fault.disarm() < at) return .none;

    const failed = std.meta.isError(result);
    // A lost transaction can end as an error of this too.
    if (failed) if (number(&db, case.wrote)) |left| try testing.expectEqual(0, left) else |_| {};
    const went_on = !std.meta.isError(db.exec(later));
    const lost = std.meta.isError(db.commit());
    if (lost) db.rollback() catch {};

    const last: i64 = @intFromBool(went_on and std.mem.startsWith(u8, later, "insert into ft"));
    const content = try number(&db, "select count(*) from ft_content");
    // In memory, what comes after a lost transaction is saved by itself.
    const expected = if (lost)
        old_rows + if (place == .memory) last else 0
    else
        rows + last + @as(i64, if (!failed and std.mem.startsWith(u8, case.call, "insert into ft")) 2 else 0);
    try testing.expectEqual(expected, content);
    try testing.expectEqual(content, try number(&db, "select count(*) from ft where ft match 'all'"));
    try db.exec("insert into ft(ft) values ('integrity-check')");
    return if (lost) .lost else .saved;
}

fn sweep(place: Place, fault: Fault, step: usize) !usize {
    var saved: usize = 0;
    for (cases, 0..) |case, i| {
        var at: usize = 1 + i % step;
        while (true) : (at += step) switch (try once(place, case, laters[(at + i) % laters.len], fault, at)) {
            .none => break,
            .saved => saved += 1,
            .lost => {},
        };
    }
    return saved;
}

fn stride() usize {
    const text = std.c.getenv("ZOVA_MEMORY_STRIDE") orelse return 13;
    return std.fmt.parseInt(usize, std.mem.span(text), 10) catch 13;
}

test "a failed call leaves an earlier full-text insert whole, in memory (#869)" {
    try helper.memory.install();
    for (std.enums.values(helper.Failures)) |failures| try testing.expect(try sweep(.memory, .{ .memory = failures }, 1) != 0);
}

test "a failed call leaves an earlier full-text insert whole, on a file (#869)" {
    if (!cwal_set.available) return error.SkipZigTest;
    try helper.memory.install();
    for ([_]Place{ .used, .opened }) |place| for (std.enums.values(helper.Failures)) |failures| {
        try testing.expect(try sweep(place, .{ .memory = failures }, stride()) != 0);
    };
}

test "a disk error leaves an earlier full-text insert whole or nothing of it (#869)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Place{ .used, .opened }) |place| for ([_][:0]const u8{ "read-wal", "read-db", "write-wal" }) |tag| {
        _ = try sweep(place, .{ .disk = tag }, 1);
    };
}

test "the test of #869 notices terms that are lost" {
    if (!cwal.hooks) return error.SkipZigTest;
    try helper.memory.install();
    cwal.fault.mutate = "index-terms-unprotected";
    defer cwal.fault.mutate = "";
    if (sweep(.memory, .{ .memory = .one }, 1)) |_| return error.NotNoticed else |_| {}
    if (cwal_set.available) if (sweep(.opened, .{ .memory = .one }, 1)) |_| return error.NotNoticed else |_| {};
}
