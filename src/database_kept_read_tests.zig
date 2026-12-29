//! No read stays open after a statement that failed rolled back everything
//! (#871). Built with CWAL's test hooks (build.zig: test-cwal-membership-4).

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const test_support = @import("zova_test_support.zig");

const testing = std.testing;
const c = sqlite.c;
const Database = zova.Database;

/// One way to roll back a write to an R-Tree table through a failure.
const Way = struct {
    name: []const u8,
    setup: [:0]const u8 = rtree,
    /// Run one after the other. The last fails.
    sql: []const [:0]const u8,
    /// A write that stays open (`RETURNING`) while `sql` runs. Its end fails.
    open: ?[:0]const u8 = null,
    /// Whether SQLite keeps the read. It does not where the module closed its
    /// blob handle earlier, as at the start of a statement's savepoint.
    keeps: bool = true,
    store: bool = false,
};

const rtree = "create virtual table r using rtree(id, lo, hi);";
const keys = "create table p(id integer primary key); create table k(p references p deferrable initially deferred); pragma foreign_keys = on;";
const raises = "create table g(x); create trigger gt after insert on g begin select raise(rollback, 'no'); end;";
const put = "insert into r values (1, 1, 2)";
const breaks = "insert or rollback into t values (2), (1)";
const ways = [_]Way{
    .{ .name = "or rollback", .sql = &.{ "begin", put, breaks } },
    .{ .name = "or rollback in a savepoint", .sql = &.{ "savepoint s", put, breaks } },
    .{ .name = "or rollback into the R-Tree", .sql = &.{ "begin", put, "insert or rollback into r values (1, 1, 2)" } },
    .{ .name = "raise(rollback)", .setup = rtree ++ raises, .sql = &.{ "begin", put, "insert into g values (7)" } },
    .{ .name = "on conflict rollback", .setup = rtree ++ "create table u(x unique on conflict rollback); insert into u values (1)", .sql = &.{ "begin", put, "insert into u values (1)" } },
    .{ .name = "one insert, same key twice", .sql = &.{"insert into r values (1, 1, 2), (1, 1, 2)"} },
    .{ .name = "one insert, bad bounds", .sql = &.{"insert into r values (1, 1, 2), (2, 5, 2)"} },
    .{ .name = "one insert or rollback", .sql = &.{"insert or rollback into r values (1, 1, 2), (1, 1, 2)"} },
    .{ .name = "a trigger writes the R-Tree", .setup = rtree ++ "create trigger rt after insert on t when new.x < 50 begin insert into r values (new.x, 1, 2); end", .sql = &.{"insert into t values (2), (1)"} },
    .{ .name = "one insert, deferred key", .setup = rtree ++ keys ++ "create trigger rt after insert on t when new.x < 50 begin insert into r values (new.x, 1, 2); insert into k values (9); end", .sql = &.{"insert into t values (2)"} },
    .{ .name = "an open write ends, deferred key", .setup = rtree ++ keys, .open = "insert into t values (5), (6) returning x", .sql = &.{ put, "insert into k values (9)" } },
    .{ .name = "geopoly", .setup = "create virtual table r using geopoly(a)", .sql = &.{ "begin", "insert into r(_shape) values ('[[0,0],[1,0],[1,1],[0,0]]')", breaks } },
    .{ .name = "a TEMP R-Tree", .setup = "create virtual table temp.r using rtree(id, lo, hi)", .sql = &.{ "begin", put, breaks } },
    .{ .name = "an R-Tree in a store", .setup = "create virtual table vector_store.r using rtree(id, lo, hi)", .sql = &.{ "begin", put, breaks }, .store = true },
    .{ .name = "full text", .setup = "create virtual table r using fts5(b); insert into r values ('a b'); insert into r values ('a c')", .sql = &.{ "begin", "insert into r(r) values ('optimize')", "select * from r('a')", "delete from r where rowid = 1", breaks }, .keeps = false },
    .{ .name = "the R-Tree was only read", .setup = rtree ++ put, .sql = &.{ "begin", "select * from r", breaks }, .keeps = false },
};

const Pair = struct {
    d: membership.Dir,
    a: Database,
    b: Database,

    fn init(p: *Pair, store: bool) !void {
        p.d = membership.Dir.init();
        errdefer p.d.deinit();
        const main = try p.d.path("main.zova");
        if (store) try membership.createSet(main, try p.d.path("store.zova")) else {
            var db = try Database.create(main);
            db.deinit();
        }
        p.a = try Database.open(main);
        errdefer p.a.deinit();
        try p.a.exec("create table t(x primary key); insert into t values (1)");
        p.b = try Database.open(main);
    }

    fn deinit(p: *Pair) void {
        p.a.deinit();
        p.b.deinit();
        p.d.deinit();
    }
};

fn rowsOf(db: *Database) !i64 {
    var stmt = try db.sqlite_db.prepare("select count(*) from t");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

/// No statement runs, no transaction is open, and SQLite still reads.
fn readKept(db: *Database) bool {
    const handle = db.sqlite_db.handle;
    return c.sqlite3_get_autocommit(handle) != 0 and c.sqlite3_txn_state(handle, null) != c.SQLITE_TXN_NONE;
}

/// Fail in `way`.
fn fail(way: Way, a: *Database) !void {
    var open: ?sqlite.Statement = if (way.open) |sql| try a.sqlite_db.prepare(sql) else null;
    defer if (open) |*stmt| stmt.deinit();
    if (open) |*stmt| try testing.expect(try stmt.step() == .row);
    const last = way.sql.len - @intFromBool(open == null);
    for (way.sql[0..last]) |sql| try a.exec(sql);
    if (open) |*stmt| {
        try testing.expectError(error.Constraint, stmt.reset());
    } else try testing.expectError(error.Constraint, a.exec(way.sql[last]));
}

/// What handle `a` does first after the failure.
const Next = enum { select, begin };
const Seen = enum { saved, old, conflict };

/// What handle `a` sees after it failed in `way` and handle `b` committed.
fn seenAfter(way: Way, store: bool, next: Next) !Seen {
    var pair: Pair = undefined;
    try pair.init(store);
    defer pair.deinit();
    errdefer std.debug.print("^ {s}, store {any}, then {t}\n", .{ way.name, store, next });
    try pair.a.exec(way.setup);
    try fail(way, &pair.a);
    // SQLite's error is still readable.
    try testing.expect(c.sqlite3_extended_errcode(pair.a.sqlite_db.handle) & 0xff == c.SQLITE_CONSTRAINT);
    const kept = readKept(&pair.a);
    try pair.b.exec("insert into t values (90)");
    const right = try rowsOf(&pair.b);
    if (next == .begin) pair.a.begin() catch |err| {
        try testing.expectEqual(error.Conflict, err);
        return .conflict;
    };
    const read = rowsOf(&pair.a) catch |err| {
        try testing.expectEqual(error.Conflict, err);
        return .conflict;
    };
    if (read != right) return .old;
    try testing.expect(!kept);
    try pair.a.exec("insert into t values (91)");
    if (next == .begin) try pair.a.commit();
    // Nothing of the failed write is saved.
    try testing.expectEqual(right + 1, try rowsOf(&pair.b));
    return .saved;
}

test "#871: after a failure rolled back a write to an R-Tree table, queries read what is saved" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |store| for (ways) |way| {
        if (way.store and !store) continue;
        for (std.enums.values(Next)) |next| try testing.expectEqual(.saved, try seenAfter(way, store, next));
    };
}

test "#871: mutation read-kept" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal.fault.mutate = "read-kept";
    defer cwal.fault.mutate = "";
    var old: usize = 0;
    var conflicts: usize = 0;
    for ([_]bool{ false, true }) |store| for (ways) |way| {
        if (way.store and !store) continue;
        for (std.enums.values(Next)) |next| {
            const seen = try seenAfter(way, store, next);
            errdefer std.debug.print("^ {s}, store {any}, then {t}: {t}\n", .{ way.name, store, next, seen });
            try testing.expectEqual(way.keeps, seen != .saved);
            old += @intFromBool(seen == .old);
            conflicts += @intFromBool(seen == .conflict);
        }
    };
    try testing.expect(old != 0 and conflicts != 0);
}

/// Fail an R-Tree write of handle `a` at operation or step `at`.
const Fault = enum {
    read,
    write,
    full,
    interrupt,

    var steps: usize = 0;
    var at_step: usize = 0;

    fn onProgress(handle: ?*anyopaque) callconv(.c) c_int {
        steps += 1;
        if (steps == at_step) c.sqlite3_interrupt(@ptrCast(handle));
        return 0;
    }

    fn arm(fault: Fault, db: *Database, at: usize) void {
        const handle = db.sqlite_db.handle;
        if (fault == .interrupt) {
            steps = 0;
            at_step = at;
            return c.sqlite3_progress_handler(handle, 1, onProgress, handle);
        }
        cwal.fault.fail_seen = 0;
        cwal.fault.fail_at = at;
        cwal.fault.fail_full = fault == .full;
        cwal.fault.fail_tag = if (fault == .read) "read-wal" else "write-wal";
    }

    /// How many points there were.
    fn disarm(fault: Fault, db: *Database) usize {
        if (fault == .interrupt) {
            c.sqlite3_progress_handler(db.sqlite_db.handle, 0, null, null);
            return steps;
        }
        cwal.fault.fail_tag = null;
        cwal.fault.fail_at = 0;
        cwal.fault.fail_full = false;
        return cwal.fault.fail_seen;
    }
};

test "#871: a write to an R-Tree table that fails at any point keeps no read" {
    if (!cwal_set.available) return error.SkipZigTest;
    const write = "with recursive n(i) as (values(100) union all select i + 1 from n where i < 180) insert into r select i, i, i + 1 from n";
    for (std.enums.values(Fault)) |fault| for ([_]bool{ false, true }) |transaction| for ([_]bool{ false, true }) |open| {
        var pair: Pair = undefined;
        try pair.init(true);
        defer pair.deinit();
        const fill = rtree ++ "with recursive n(i) as (values(200) union all select i + 1 from n where i < 900) insert into r select i, i, i + 1 from n";
        try pair.a.exec("create table u(x); pragma main.cache_size = 5");
        try pair.a.exec(fill);
        var failures: usize = 0;
        var at: usize = 1;
        while (true) : (at += if (fault == .interrupt) 37 else 1) {
            errdefer std.debug.print("^ {t} in a transaction {any} beside an open write {any} point {d}\n", .{ fault, transaction, open, at });
            // Read the pages from the file again.
            if (fault == .read) _ = c.sqlite3_db_release_memory(pair.a.sqlite_db.handle);
            if (transaction) try pair.a.begin();
            var other: ?sqlite.Statement = if (open) try pair.a.sqlite_db.prepare("insert into u values (1), (2) returning x") else null;
            defer if (other) |*stmt| stmt.deinit();
            if (other) |*stmt| try testing.expect(try stmt.step() == .row);
            fault.arm(&pair.a, at);
            const result = pair.a.exec(write);
            const seen = fault.disarm(&pair.a);
            if (result) |_| {} else |_| failures += 1;
            if (other) |*stmt| stmt.reset() catch {};
            if (c.sqlite3_get_autocommit(pair.a.sqlite_db.handle) == 0 or pair.a.sqlite_db.conflicted()) try pair.a.rollback();
            try testing.expect(!readKept(&pair.a));
            try pair.b.exec("insert into t select 100 + count(*) from t");
            try testing.expectEqual(try rowsOf(&pair.b), try rowsOf(&pair.a));
            // After a read error, a part of the write can be saved (#883).
            const saved = try test_support.testingCount(&pair.b, "select count(*) from r where id < 200");
            try pair.a.exec(if (saved == 0 or saved == 81) "delete from r where id < 200" else "drop table r; " ++ fill);
            if (at > seen) break;
        }
        errdefer std.debug.print("^ {t} in a transaction {any} beside an open write {any}: no failure\n", .{ fault, transaction, open });
        try testing.expect(failures != 0);
    };
}

/// What still reads when the write fails.
const Reader = enum { query, blob };

test "#871: an open query or blob handle keeps its snapshot, and the read ends with it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Reader)) |reader| for (ways) |way| {
        errdefer std.debug.print("^ {s}, {t}\n", .{ way.name, reader });
        var pair: Pair = undefined;
        try pair.init(true);
        defer pair.deinit();
        try pair.b.setBusyTimeout(0);
        try pair.a.exec("create table bytes(id integer primary key, x blob); insert into bytes values (1, x'01'), (2, x'01'), (3, x'01')");
        try pair.a.exec(way.setup);
        var query = try pair.a.sqlite_db.prepare("select x from bytes order by id");
        defer query.deinit();
        var blob: ?sqlite.Blob = null;
        defer if (blob) |*b| b.deinit();
        switch (reader) {
            .query => try testing.expect(try query.step() == .row),
            .blob => blob = try sqlite.Blob.open(&pair.a.sqlite_db, "main", "bytes", "x", 3),
        }
        try fail(way, &pair.a);
        // Beside a query, a write outside a transaction keeps main reserved.
        const free = if (pair.b.exec("update bytes set x = x'02'; insert into t values (90)")) |_| true else |err| blk: {
            try testing.expectEqual(error.Busy, err);
            break :blk false;
        };
        switch (reader) {
            .query => {
                var rows: usize = 1;
                while (try query.step() == .row) : (rows += 1) try testing.expectEqualSlices(u8, "\x01", query.columnBlob(0));
                try testing.expectEqual(3, rows);
            },
            .blob => {
                var byte: [1]u8 = undefined;
                try blob.?.read(&byte, 0);
                try testing.expectEqual(1, byte[0]);
                try blob.?.close();
            },
        }
        try testing.expect(c.sqlite3_get_autocommit(pair.a.sqlite_db.handle) != 0 and !readKept(&pair.a));
        if (!free) try pair.b.exec("insert into t values (90)");
        try testing.expectEqual(try rowsOf(&pair.b), try rowsOf(&pair.a));
    };
}

test "#871: in memory too, no read is left" {
    for (ways) |way| {
        if (way.store or !way.keeps) continue;
        errdefer std.debug.print("^ {s}\n", .{way.name});
        var own = try Database.create(":memory:");
        defer own.deinit();
        try own.exec("create table t(x primary key); insert into t values (1)");
        try own.exec(way.setup);
        try fail(way, &own);
        try testing.expect(!readKept(&own));
    }
}
