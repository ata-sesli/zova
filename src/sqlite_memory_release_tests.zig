//! A release that has to commit and cannot (#880), in memory: each allocation
//! of it fails, and it is interrupted at each point. Either everything written
//! since the savepoint is there and can be released again, or nothing is and
//! no transaction is open: a later `commit` never reports rows as saved that
//! are gone. The allocator is sqlite_memory_tests.zig's (build.zig:
//! test-sqlite-memory).

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal = @import("cwal/cwal.zig");
const helper = @import("sqlite_memory_tests.zig");

const c = sqlite.c;
const Database = zova.Database;
const testing = std.testing;

const Written = enum { fulltext, tracked, both };

fn number(db: *Database, sql: [:0]const u8) !i64 {
    var query = try db.prepare(sql);
    defer query.deinit();
    try testing.expectEqual(.row, try query.step());
    return query.columnInt64(0);
}

/// How the release failed, over all points of one case.
const Seen = struct { failed: usize = 0, gone: usize = 0, kept: usize = 0 };

fn sweep(written: Written, by_call: bool, failures: helper.Failures) !Seen {
    var seen: Seen = .{};
    var at: usize = 1;
    // An interrupt has many more points than there are allocations, and SQL
    // text takes nearly the same way as the call.
    while (true) : (at += if (failures == .interrupt) 31 else if (by_call) 1 else 5) {
        errdefer std.debug.print("^ {t}, by a call {}, {t} at {d}\n", .{ written, by_call, failures, at });
        var db = try Database.createMemory();
        defer db.deinit();
        try db.exec("create table t(id integer primary key, x); create table u(x); create virtual table ft using fts5(x)");
        if (written != .fulltext) {
            try db.trackTable("t", .{ .keys = 1_000, .bytes = 1_000_000 });
            _ = try db.registerTrackingConsumer("t", "a", .{});
        }
        try db.savepoint("s");
        if (written != .tracked) try db.exec("insert into ft values ('one'), ('two')");
        if (written != .fulltext) try db.exec("insert into t values (1, 1), (2, 2)");

        helper.startFailing(&db, at, failures);
        const result: anyerror!void = if (by_call) db.releaseSavepoint("s") else db.exec("release s");
        const points = helper.stopFailing(failures);

        const rows = try number(&db, "select (select count(*) from ft) + (select count(*) from t)");
        const all: i64 = if (written == .both) 4 else 2;
        const open = c.sqlite3_get_autocommit(db.sqlite_db.handle) == 0;
        if (result) |_| {
            try testing.expectEqual(all, rows);
            try testing.expect(!open);
        } else |err| {
            seen.failed += 1;
            // Change tracking refuses the commit without memory, and SQLite does
            // not say why.
            try testing.expect(err == error.NoMemory or err == error.Interrupt or (written != .fulltext and err == error.SqliteError));
            if (open) {
                // Nothing is lost, and the release can be tried again.
                seen.kept += 1;
                try testing.expectEqual(all, rows);
                try db.releaseSavepoint("s");
                try testing.expectEqual(all, try number(&db, "select (select count(*) from ft) + (select count(*) from t)"));
            } else {
                seen.gone += 1;
                try testing.expectEqual(0, rows);
                try testing.expect(std.meta.isError(db.commit()));
                try testing.expect(std.meta.isError(db.releaseSavepoint("s")));
            }
        }
        // What follows is saved, by itself and in a transaction.
        try db.exec("insert into u values (1)");
        try testing.expect(c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0);
        try db.begin();
        try db.exec("insert into u values (2)");
        try db.commit();
        try testing.expectEqual(2, try number(&db, "select count(*) from u"));
        try db.exec("insert into ft(ft) values ('integrity-check')");
        if (at > points) return seen;
    }
}

test "in memory, no transaction stays open after a release that lost its rows (#880)" {
    try helper.memory.install();
    for (std.enums.values(Written)) |written| {
        var all: Seen = .{};
        for ([_]bool{ true, false }) |by_call| for (std.enums.values(helper.Failures)) |failures| {
            const seen = try sweep(written, by_call, failures);
            all.gone += seen.gone;
            all.failed += seen.failed;
        };
        // The case that this is about came up.
        try testing.expect(all.gone != 0);
    }
}

test "the test of #880 notices a transaction that stays open" {
    if (!cwal.hooks) return error.SkipZigTest;
    try helper.memory.install();
    cwal.fault.mutate = "memory-release-stays-open";
    defer cwal.fault.mutate = "";
    const err = if (sweep(.fulltext, true, .one)) |_| return error.NotNoticed else |e| e;
    try testing.expect(err == error.TestUnexpectedResult or err == error.TestExpectedEqual);
}
