//! A prepare beside a query that is open on the same handle would let that
//! query, and every other one beside it, read pages of the prepared
//! transaction that a later commit replaces, with no error (#887). So it is
//! refused, whatever the query reads, and changes nothing.
//! Built with CWAL's test hooks (build.zig: test-cwal-membership-2).

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal_set = @import("database/cwal_set.zig");
const filesystem = @import("database/filesystem.zig");
const membership = @import("database_cwal_membership_tests.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};

const testing = std.testing;
const c = sqlite.c;
const Database = zova.Database;
const Dir = membership.Dir;

const xid: zova.PreparedXid = @splat(0x87);
const vectors: zova.PreparedMember = .{ .store = .{ .kind = .vector, .name = zova.default_store_name } };
const decisions = [_]zova.PreparedDecision{ .commit, .abort };

/// What is open on the handle at the prepare.
const Open = union(enum) {
    statement: [:0]const u8,
    /// A BLOB handle of the caller, for reading or writing.
    blob: bool,
    /// An object reader that has not read everything.
    object,
};

// A database with a file refuses `ATTACH`, so there is no other file to read.
const opens = [_]Open{
    .{ .statement = "select x from t" },
    .{ .statement = "select x from vector_store.t" },
    .{ .statement = "select name from sqlite_schema" },
    .{ .statement = "select a.x from t a, vector_store.t b" },
    .{ .statement = "select b from f where f match 'word'" },
    .{ .statement = "select id from r where x0 > 0" },
    .{ .statement = "select x from temp.own" },
    // Reads no file at all: SQLite keeps the view of every file for it too.
    .{ .statement = "values (1), (2)" },
    .{ .statement = "insert into t values (100), (100) returning x" },
    .{ .statement = "update vector_store.t set x = 100 returning x" },
    .{ .statement = "insert into temp.own values (100), (100) returning x" },
    .{ .blob = false },
    .{ .blob = true },
    .object,
};

const Holder = struct {
    statement: ?sqlite.Statement = null,
    blob: ?*c.sqlite3_blob = null,
    object: ?zova.ObjectReader = null,

    fn init(self: *Holder, db: *Database, open: Open, id: zova.ObjectId) !void {
        self.* = .{};
        switch (open) {
            .statement => |sql| {
                self.statement = try db.sqlite_db.prepare(sql);
                try testing.expect(try self.statement.?.step() == .row);
            },
            .blob => |write| try testing.expectEqual(c.SQLITE_OK, c.sqlite3_blob_open(db.sqlite_db.handle, "main", "b", "v", 1, @intFromBool(write), &self.blob)),
            .object => {
                self.object = try db.objectReader(id);
                var some: [10]u8 = undefined;
                try testing.expectEqual(some.len, try self.object.?.read(&some));
            },
        }
    }

    fn deinit(self: *Holder) void {
        if (self.statement) |*s| s.deinit();
        if (self.blob) |b| _ = c.sqlite3_blob_close(b);
        if (self.object) |*r| r.deinit();
        self.* = .{};
    }
};

const Set = struct {
    d: Dir,
    main: [:0]const u8,
    /// Prepares.
    a: Database,
    other: Database,
    object: zova.ObjectId,
    /// Rows that earlier transactions of the test committed.
    committed: i64,

    fn init(set: *Set) !void {
        set.d = Dir.init();
        set.committed = 0;
        errdefer set.d.deinit();
        set.main = try set.d.path("main.zova");
        try membership.createSet(set.main, try set.d.path("vectors.zova"));
        set.a = try membership.openWaiting(set.main);
        errdefer set.a.deinit();
        try set.a.exec(
            \\create table t(x); insert into t values (1), (2), (3);
            \\create table vector_store.t(x); insert into vector_store.t values (1), (2), (3);
            \\create table b(v); insert into b values (zeroblob(100));
            \\create virtual table f using fts5(b); insert into f values ('a word'), ('word');
            \\create virtual table r using rtree(id, x0, x1); insert into r values (1, 1, 2), (2, 1, 2);
            \\create virtual table g using geopoly();
            \\create table temp.own(x); insert into temp.own values (1), (2);
            \\create virtual table temp.tr using rtree(id, x0, x1);
        );
        set.object = try set.a.putObject(&(@as([200]u8, @splat(7))));
        set.other = try Database.openWithOptions(set.main, .{ .busy_timeout_ms = 50 });
    }

    fn deinit(set: *Set) void {
        set.other.deinit();
        set.a.deinit();
        set.d.deinit();
    }

    /// Begins, and writes one row to main and one to the store.
    fn begin(set: *Set) !void {
        try set.a.beginPreparable(.{ .writes = &.{ .main, vectors } });
        errdefer set.a.rollback() catch {};
        try set.a.exec("insert into t values (100); insert into vector_store.t values (100)");
    }

    /// The transaction is open as before, with its rows and reservations.
    fn expectOpen(set: *Set) !void {
        try testing.expect(set.a.preparableOpen());
        try testing.expect(try count(&set.a, "t") != 0);
        try testing.expect(try count(&set.a, "vector_store.t") != 0);
        try testing.expectEqual(0, (try set.other.preparedTransactions(testing.allocator)).len);
        try testing.expectEqual(zova.PreparedOutcome.unknown, try set.other.preparedOutcome(xid));
        try testing.expectError(error.Busy, set.other.beginImmediate());
        try testing.expectError(error.Busy, set.other.exec("insert into t values (5)"));
        try testing.expectError(error.Busy, set.other.exec("insert into vector_store.t values (5)"));
        try testing.expectEqual(set.committed, try count(&set.other, "t") + try count(&set.other, "vector_store.t"));
    }
};

/// The rows of the transaction in `table`.
fn count(db: *Database, comptime table: []const u8) !i64 {
    var statement = try db.sqlite_db.prepare("select count(*) from " ++ table ++ " where x = 100");
    defer statement.deinit();
    try testing.expect(try statement.step() == .row);
    return statement.columnInt64(0);
}

fn expectRefused(db: *Database) !void {
    try testing.expectError(error.ObjectTransactionActive, db.prepareTransaction(xid));
    const detail = filesystem.takeDetail(error.ObjectTransactionActive) orelse return error.NoDetail;
    try testing.expect(std.mem.indexOf(u8, detail, "query") != null);
}

const After = enum { prepare_commit, prepare_abort, rollback, rollback_beside, commit };

fn openCase(open: Open, after: After) !void {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const a = &set.a;
    {
        try set.begin();
        var holder: Holder = undefined;
        try holder.init(a, open, set.object);
        defer holder.deinit();
        for (0..2) |_| {
            try expectRefused(a);
            try set.expectOpen();
        }
        // The query goes on.
        if (holder.statement) |*s| try testing.expect(try s.step() == .row);
        if (after == .rollback_beside) try a.rollback();
    }
    if (after != .rollback_beside) try set.expectOpen();
    const written = try count(a, "t") + try count(a, "vector_store.t");
    switch (after) {
        .prepare_commit, .prepare_abort => {
            _ = try a.prepareTransaction(xid);
            try testing.expect(!a.preparableOpen());
            try testing.expectEqual(0, try count(a, "t") + try count(a, "vector_store.t"));
            try testing.expectEqual(zova.PreparedOutcome.prepared, try a.preparedOutcome(xid));
            try testing.expect((try set.other.resolvePrepared(xid, if (after == .prepare_commit) .commit else .abort)).recorded);
        },
        .rollback => try a.rollback(),
        .rollback_beside => {},
        .commit => try a.commit(),
    }
    const kept = if (after == .prepare_commit or after == .commit) written else 0;
    for ([_]*Database{ a, &set.other }) |db| {
        try testing.expectEqual(kept, try count(db, "t") + try count(db, "vector_store.t"));
        try db.exec("insert into t values (5); insert into vector_store.t values (5)");
    }
    try membership.expectHealthy(&set.other);
}

test "#887 a prepare beside an open query is refused, and the transaction goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (opens, 0..) |open, i| for (std.enums.values(After), 0..) |after, j| {
        // Every query with a prepare that follows, and with one other end.
        if (j > 1 and (i + j) % 3 != 0) continue;
        openCase(open, after) catch |err| {
            std.debug.print("#887: {any}, then {t}: {t}\n", .{ open, after, err });
            return err;
        };
    };
}

test "#887 a query that has ended, was reset or never started refuses nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const Use = enum { unstarted, reset, finished, failed };
    for (std.enums.values(Use), 1..) |use, i| {
        try set.begin();
        var query = try set.a.sqlite_db.prepare(if (use == .failed) "select abs(x) from (select 1 x union all select -9223372036854775807 - 1)" else "select x from t");
        defer query.deinit();
        switch (use) {
            .unstarted => {},
            .reset => {
                try testing.expect(try query.step() == .row);
                try query.reset();
            },
            .finished => while (try query.step() == .row) {},
            .failed => while (query.step() catch null) |step| try testing.expect(step == .row),
        }
        const id: zova.PreparedXid = @splat(@intCast(i));
        _ = try set.a.prepareTransaction(id);
        try testing.expect((try set.other.resolvePrepared(id, .abort)).recorded);
    }
}

test "#887 an object reader counts from the start to the end of its object" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const a = &set.a;
    var bytes: [200]u8 = undefined;
    try set.begin();
    var seekable = try a.objectSeekableReader(testing.allocator, set.object);
    defer seekable.deinit();
    try testing.expectEqual(10, try seekable.read(bytes[0..10]));
    // This one keeps no query open between its reads.
    _ = try a.prepareTransaction(@splat(1));
    try testing.expect((try set.other.resolvePrepared(@splat(1), .abort)).recorded);
    try set.begin();
    // Its first chunk is found when it is made.
    var reader = try a.objectReader(set.object);
    defer reader.deinit();
    try expectRefused(a);
    try testing.expectEqual(10, try reader.read(bytes[0..10]));
    try expectRefused(a);
    try set.expectOpen();
    while (try reader.read(&bytes) != 0) {}
    _ = try a.prepareTransaction(@splat(2));
    try testing.expect((try set.other.resolvePrepared(@splat(2), .abort)).recorded);
}

// SQLite's R-Tree and Geopoly keep a BLOB handle of their own open until the
// transaction ends. No caller could close it.
test "#887 a transaction that wrote an R-Tree, a Geopoly or an FTS5 table is prepared" {
    if (!cwal_set.available) return error.SkipZigTest;
    const writes = [_][:0]const u8{
        "insert into r values (9, 5, 6)",
        "update r set x1 = 9 where id = 1",
        "delete from r where id = 2",
        "insert into g(_shape) values ('[[0,0],[2,0],[0,2],[0,0]]')",
        "insert into temp.tr values (null, 5, 6)",
        "insert into f values ('word word')",
        "insert into r values (8, 5, 6); insert into f values ('word'); insert into temp.tr values (null, 5, 6)",
    };
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    for (writes, 1..) |sql, i| {
        errdefer std.debug.print("^ {s}\n", .{sql});
        try set.begin();
        try set.a.exec(sql);
        // A BLOB handle of the caller beside it still refuses.
        for ([_]bool{ false, true }) |write| {
            var holder: Holder = undefined;
            try holder.init(&set.a, .{ .blob = write }, set.object);
            defer holder.deinit();
            try expectRefused(&set.a);
            try set.expectOpen();
        }
        const id: zova.PreparedXid = @splat(@intCast(i));
        _ = try set.a.prepareTransaction(id);
        try testing.expect((try set.other.resolvePrepared(id, .commit)).recorded);
        set.committed += 2;
        try testing.expectEqual(set.committed, 2 * try count(&set.other, "t"));
    }
    // FTS5's check of a handle that has checked before reports a mismatch
    // after another handle's commit, until a query of that handle.
    var fresh = try membership.openWaiting(set.main);
    defer fresh.deinit();
    try membership.expectHealthy(&fresh);
    var check = try fresh.sqlite_db.prepare("select (select group_concat(id) from (select id from r order by id)), (select count(*) from g), (select count(*) from f where f match 'word'), rtreecheck('r')");
    defer check.deinit();
    try testing.expect(try check.step() == .row);
    try testing.expectEqualStrings("1,8,9", check.columnText(0));
    try testing.expectEqual(1, check.columnInt64(1));
    try testing.expectEqual(4, check.columnInt64(2));
    try testing.expectEqualStrings("ok", check.columnText(3));
}

// The check closes the R-Tree's own BLOB handle with a savepoint.
test "#887 the refusal leaves nothing behind but the open transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const a = &set.a;
    try a.exec("create table k(id integer primary key, x)");
    try a.trackTable("k", .{ .keys = 1000, .bytes = 1_000_000 });
    _ = try a.registerTrackingConsumer("k", "c", .{});
    var heard = try a.listen("ch");
    defer heard.deinit();
    try set.begin();
    var holder: Holder = undefined;
    try holder.init(a, .{ .blob = false }, set.object);
    defer holder.deinit();
    const steps = [_][:0]const u8{
        "insert into r values (9, 5, 6); insert into k values (1, 1); select zova_notify('ch', 'one')",
        // The name that the check uses, held by the caller.
        "savepoint zova_prepare; insert into r values (10, 5, 6); insert into k values (2, 1); select zova_notify('ch', 'two')",
        "rollback to zova_prepare; insert into r values (11, 5, 6); insert into k values (3, 1); select zova_notify('ch', 'three')",
        "release zova_prepare; insert into r values (12, 5, 6); insert into k values (4, 1)",
    };
    for (steps) |sql| {
        errdefer std.debug.print("^ {s}\n", .{sql});
        try a.exec(sql);
        const changes = c.sqlite3_total_changes64(a.sqlite_db.handle);
        const last = c.sqlite3_last_insert_rowid(a.sqlite_db.handle);
        try expectRefused(a);
        try testing.expectEqual(changes, c.sqlite3_total_changes64(a.sqlite_db.handle));
        try testing.expectEqual(last, c.sqlite3_last_insert_rowid(a.sqlite_db.handle));
        try set.expectOpen();
        try testing.expectEqual(null, try heard.tryReceive(testing.allocator));
    }
    // No savepoint is left of the check's or the caller's.
    try testing.expectError(error.SqliteError, a.exec("release zova_prepare"));
    try set.expectOpen();
    holder.deinit();
    try a.commit();
    for ([_][]const u8{ "one", "three" }) |payload| {
        var got = (try heard.tryReceive(testing.allocator)).?;
        defer got.deinit(testing.allocator);
        try testing.expectEqualStrings(payload, got.payload);
    }
    try testing.expectEqual(null, try heard.tryReceive(testing.allocator));
    var page = try set.other.readTrackingPage(testing.allocator, "k", "c", null, .{});
    defer page.deinit();
    try testing.expectEqual(3, page.entries.len);
    var check = try set.other.sqlite_db.prepare("select (select group_concat(id) from (select id from r order by id)), (select group_concat(id) from (select id from k order by id))");
    defer check.deinit();
    try testing.expect(try check.step() == .row);
    try testing.expectEqualStrings("1,2,9,11,12", check.columnText(0));
    try testing.expectEqualStrings("1,3,4", check.columnText(1));
}

var inner: ?*Database = null;
var inner_result: ?anyerror = null;

fn prepareInside(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
    inner_result = if (inner.?.prepareTransaction(xid)) |_| null else |err| err;
    c.sqlite3_result_int(context, 1);
}

test "#887 a prepare called by a function inside a statement is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][:0]const u8{ "select prepare_now()", "insert into t select prepare_now()", "insert into temp.own values (prepare_now())" }, 0..) |sql, i| {
        errdefer std.debug.print("^ {s}\n", .{sql});
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        try testing.expectEqual(c.SQLITE_OK, c.sqlite3_create_function_v2(set.a.sqlite_db.handle, "prepare_now", 0, c.SQLITE_UTF8, null, prepareInside, null, null, null));
        inner = &set.a;
        defer inner = null;
        try set.begin();
        inner_result = null;
        try set.a.exec(sql);
        // In a write, no call may touch the transaction (`refuseInFunction`).
        try testing.expectEqual(if (i == 0) error.ObjectTransactionActive else error.Misuse, inner_result.?);
        try set.expectOpen();
        _ = try set.a.prepareTransaction(xid);
        try testing.expect((try set.other.resolvePrepared(xid, .commit)).recorded);
        try testing.expectEqual(1, try count(&set.other, "t"));
        try membership.expectHealthy(&set.other);
    }
}

test "#887 the other refusals of a prepare stay as they were" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const a = &set.a;
    // No preparable transaction: an open query changes nothing.
    var holder: Holder = undefined;
    try holder.init(a, opens[0], set.object);
    try testing.expectError(error.Misuse, a.prepareTransaction(xid));
    holder.deinit();
    try a.begin();
    try testing.expectError(error.Misuse, a.prepareTransaction(xid));
    try a.rollback();
    // An id of zeros ends the transaction, once no query is open.
    try set.begin();
    try holder.init(a, opens[0], set.object);
    try testing.expectError(error.ObjectTransactionActive, a.prepareTransaction(@splat(0)));
    try set.expectOpen();
    holder.deinit();
    try testing.expectError(error.InvalidArgument, a.prepareTransaction(@splat(0)));
    try testing.expect(!a.preparableOpen());
    try set.other.exec("insert into t values (5)");
}

/// Change every row, prepare beside a query, abort from another handle, and
/// compare what the handle reads then with what is committed. A caller that
/// is refused closes the query and prepares again.
fn staleCase() !bool {
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    {
        var db = try Database.create(main);
        db.deinit();
    }
    var b = try membership.openWaiting(main);
    defer b.deinit();
    try b.exec("create table t(x integer, pad blob); with recursive s(v) as (select 1 union all select v + 1 from s where v < 3000) insert into t select 1, zeroblob(1000) from s");
    var a = try membership.openWaiting(main);
    defer a.deinit();
    try a.exec("pragma main.cache_size = 10");
    try a.beginPreparable(.{ .writes = &.{.main} });
    try a.exec("update t set x = 2");
    var query: ?sqlite.Statement = try a.sqlite_db.prepare("select x from t order by rowid");
    defer if (query) |*q| q.deinit();
    try testing.expect(try query.?.step() == .row);
    _ = a.prepareTransaction(xid) catch |err| {
        try testing.expectEqual(error.ObjectTransactionActive, err);
        query.?.deinit();
        query = null;
        _ = try a.prepareTransaction(xid);
    };
    _ = try b.resolvePrepared(xid, .abort);
    for (0..3) |_| try b.exec("update t set x = 1");
    var sum = try a.sqlite_db.prepare("select sum(x) from t");
    defer sum.deinit();
    return try sum.step() == .row and sum.columnInt64(0) == 3000;
}

test "#887 after the prepare the handle reads what is committed" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expect(try staleCase());
}

test "#887 mutation prepare-beside-query" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal.fault.mutate = "prepare-beside-query";
    defer cwal.fault.mutate = "";
    try testing.expect(!(staleCase() catch false));
}
