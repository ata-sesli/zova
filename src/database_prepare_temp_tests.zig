//! A prepare that fails leaves nothing in the handle's TEMP tables, and one
//! that succeeds keeps everything there (#881). Each disk call of the prepare
//! fails, once and from there on, after every kind of work in TEMP: then the
//! rows of TEMP and those of the prepared transaction are there together or
//! not at all, and the TEMP tables work on.

const std = @import("std");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");

const Database = zova.Database;
const testing = std.testing;

/// What the transaction does in TEMP.
const Work = enum {
    row,
    /// More rows than the page cache holds.
    many,
    fulltext,
    table,
    savepoints,
    fulltext_savepoint,
    /// A TEMP trigger on a table of main.
    trigger,

    fn sql(self: Work) [:0]const u8 {
        return switch (self) {
            .row => "insert into t values (5, 5)",
            .many => "with recursive k(i) as (values (1) union all select i + 1 from k where i < 300) insert into t select 5, zeroblob(3000) || i from k",
            .fulltext => "insert into ft values ('new five')",
            .table => "create temp table t2(n); insert into t2 values (5)",
            .savepoints => "savepoint s; insert into t values (5, 5); release s; savepoint q; insert into t values (5, 6)",
            .fulltext_savepoint => "savepoint s; insert into ft values ('new five')",
            .trigger => "select 1",
        };
    }

    /// 1 if what it did is there, else 0.
    fn done(self: Work) [:0]const u8 {
        return switch (self) {
            .row, .many, .savepoints, .trigger => "select count(*) > 0 from t where n = 5",
            .fulltext, .fulltext_savepoint => "select count(*) > 0 from ft where ft match 'five'",
            .table => "select count(*) from sqlite_temp_schema where name = 't2'",
        };
    }
};

const Where = enum { main, store, both };
const store_member: zova.PreparedMember = .{ .store = .{ .kind = .vector, .name = "default" } };
const xid: zova.PreparedXid = @splat(7);

fn number(db: *Database, sql: [:0]const u8) !i64 {
    var query = try db.prepare(sql);
    defer query.deinit();
    try testing.expectEqual(.row, try query.step());
    return query.columnInt64(0);
}

const Set = struct {
    dir: membership.Dir,
    db: Database,
    where: Where,
    work: Work,

    /// A set of main and a store, with a transaction that is ready to prepare.
    fn init(self: *Set, where: Where, work: Work) !void {
        self.* = .{ .dir = .init(), .db = undefined, .where = where, .work = work };
        errdefer self.dir.deinit();
        const main = try self.dir.path("main.zova");
        try membership.createSet(main, try self.dir.path("v.zova"));
        self.db = try Database.openWithOptions(main, .{ .busy_timeout_ms = 40 });
        errdefer self.db.deinit();
        const db = &self.db;
        try db.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
        try db.exec("create table m(n); create temp table t(n, pad); insert into t values (1, 1); create index temp.ti on t(n, pad); pragma temp.cache_size = 5; create virtual table temp.ft using fts5(x); insert into ft values ('old one')");
        if (work == .trigger) try db.exec("create temp trigger tr after insert on main.m begin insert into t values (new.n, 9); end");
        try db.beginPreparable(switch (where) {
            .main => .{ .writes = &.{.main} },
            .store => .{ .writes = &.{store_member} },
            .both => .{ .writes = &.{ .main, store_member } },
        });
        if (where != .store) try db.exec("insert into m values (5)");
        if (where != .main) try db.putVector("c", "k", .{ .f32 = &.{ 1, 2 } });
        try db.exec(work.sql());
    }

    fn deinit(self: *Set) void {
        self.db.deinit();
        self.dir.deinit();
    }

    /// After the prepare: the state that `prepared` calls for.
    fn check(self: *Set, prepared: bool) !void {
        const db = &self.db;
        const expected: i64 = @intFromBool(prepared);
        if (!prepared) db.rollback() catch {};
        try testing.expectEqual(expected, try number(db, self.work.done()));
        // What was there before is, and the tables take more.
        try testing.expectEqual(1, try number(db, "select count(*) from t where n = 1"));
        try db.exec("insert into ft values ('later six'); insert into t values (6, 6); insert into t values (7, 7)");
        try testing.expectEqual(1, try number(db, "select count(*) from ft where ft match 'six'"));
        try testing.expectEqual(1, try number(db, "select count(*) from ft where ft match 'old'"));
        try db.exec("insert into ft(ft) values ('integrity-check')");
        try testing.expectEqual(1, try number(db, "select count(*) from pragma_integrity_check('t') where integrity_check = 'ok'"));
        if (prepared) try testing.expect((try db.resolvePrepared(xid, .commit)).recorded);
        if (self.where != .store) try testing.expectEqual(expected, try number(db, "select count(*) from m"));
        if (self.where != .main) try testing.expectEqual(prepared, try db.hasVector("c", "k"));
        try testing.expectEqual(expected, try number(db, self.work.done()));
    }
};

const tags = [_][:0]const u8{ "read-wal", "read-db", "write-wal", "sync-wal", "write-db", "sync-db", "prep-rollback", "prep-sidecar-alloc", "prep-sidecar-open", "prep-sidecar-fsync", "prep-sidecar-read", "write-other", "sync-other" };

/// How many prepares failed.
fn sweep(where: Where, work: Work, sticky: bool) !usize {
    var failed: usize = 0;
    for (tags) |tag| {
        var at: usize = 1;
        while (true) : (at += 1) {
            errdefer std.debug.print("^ {t}, {t}, {s} at {d}, all after it {}\n", .{ where, work, tag, at, sticky });
            var set: Set = undefined;
            try set.init(where, work);
            defer set.deinit();
            cwal.fault.fail_seen = 0;
            cwal.fault.fail_at = at;
            cwal.fault.fail_sticky = sticky;
            cwal.fault.fail_tag = tag;
            const result = set.db.prepareTransaction(xid);
            cwal.fault.fail_tag = null;
            cwal.fault.fail_sticky = false;
            const prepared = !std.meta.isError(result);
            failed += @intFromBool(!prepared);
            try set.check(prepared);
            if (cwal.fault.fail_seen < at) break;
        }
    }
    return failed;
}

test "TEMP keeps nothing of a prepare that failed (#881)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Work)) |work| try testing.expect(try sweep(if (work == .trigger) .main else .both, work, false) != 0);
}

test "TEMP keeps nothing of a prepare that failed, on main or a store alone (#881)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Where{ .main, .store }) |where| for ([_]Work{ .fulltext, .table }) |work| {
        try testing.expect(try sweep(where, work, false) != 0);
    };
}

test "TEMP keeps nothing of a prepare on a disk that fails from then on (#881)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Work{ .many, .fulltext_savepoint }) |work| try testing.expect(try sweep(.both, work, true) != 0);
}

test "a prepare that cannot save TEMP fails and leaves nothing (#881)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Work)) |work| {
        errdefer std.debug.print("^ {t}\n", .{work});
        var set: Set = undefined;
        try set.init(if (work == .trigger) .main else .both, work);
        defer set.deinit();
        cwal.fault.mutate = "prepare-temp-full";
        const result = set.db.prepareTransaction(xid);
        cwal.fault.mutate = "";
        try testing.expectError(error.SqliteError, result);
        try set.check(false);
    }
}

test "the test of #881 notices TEMP rows of a failed prepare" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal.fault.mutate = "prepare-commits-temp";
    defer cwal.fault.mutate = "";
    if (sweep(.both, .row, false)) |_| return error.NotNoticed else |_| {}
}
