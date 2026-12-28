//! The change-tracking key buffer (#408 C3, `change_tracking_acc.zig`):
//! flush points, savepoint semantics, key equality under the log's
//! collation and affinity, memory bounds, and the fail-closed rules. Each
//! `Mutation` of the buffer has a test here that fails under it.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const tracking = @import("change_tracking.zig");
const acc_mod = @import("change_tracking_acc.zig");
const test_support = @import("zova_test_support.zig");

const c = sqlite.c;
const testing = std.testing;
const Tracker = tracking.Tracker;
const Id = tracking.Id;

const big: tracking.Budgets = .{ .keys = 1_000_000, .bytes = 1_000_000_000 };

/// An in-memory database with a tracker and tracked table `t`.
const Conn = struct {
    db: *sqlite.Database,
    tracker: *Tracker,
    id: Id,

    fn init(schema: [:0]const u8, mutation: acc_mod.Mutation) !Conn {
        const db = try testing.allocator.create(sqlite.Database);
        errdefer testing.allocator.destroy(db);
        db.* = try sqlite.Database.open(":memory:");
        errdefer db.deinit();
        try db.exec(schema);
        const tracker = try Tracker.attach(testing.allocator, db, .own);
        errdefer tracker.deinit();
        tracker.acc.mutation = mutation;
        const id = try tracker.track("t", big);
        return .{ .db = db, .tracker = tracker, .id = id };
    }

    fn deinit(m: *Conn) void {
        m.tracker.deinit();
        m.db.deinit();
        testing.allocator.destroy(m.db);
    }

    fn int(m: *Conn, comptime fmt: []const u8, args: anytype) !i64 {
        var buf: [1024]u8 = undefined;
        var stmt = try m.db.prepare(try std.fmt.bufPrintSentinel(&buf, fmt, args, 0));
        defer stmt.deinit();
        if (try stmt.step() != .row) return error.NoRow;
        return stmt.columnInt64(0);
    }

    fn execf(m: *Conn, comptime fmt: []const u8, args: anytype) !void {
        var buf: [1024]u8 = undefined;
        try m.db.exec(try std.fmt.bufPrintSentinel(&buf, fmt, args, 0));
    }

    /// The log's integer keys, as a sorted comma list.
    fn keys(m: *Conn, buf: []u8) ![]const u8 {
        var b: [128]u8 = undefined;
        var stmt = try m.db.prepare(try std.fmt.bufPrintSentinel(&b, "select coalesce(group_concat(k0, ',' order by k0), '') from _zova_ct_log_{d}", .{m.id}, 0));
        defer stmt.deinit();
        _ = try stmt.step();
        const text = stmt.columnText(0);
        @memcpy(buf[0..text.len], text);
        return buf[0..text.len];
    }

    fn expectKeys(m: *Conn, expected: []const u8) !bool {
        var buf: [256]u8 = undefined;
        const got = try m.keys(&buf);
        if (!std.mem.eql(u8, got, expected)) return false;
        try testing.expect(try m.tracker.verify(m.id));
        return true;
    }

    fn autocommit(m: *Conn) bool {
        return c.sqlite3_get_autocommit(m.db.handle) != 0;
    }
};

const rowid_schema = "create table t(id integer primary key, v);";

// ------------------------------------------------------------ flush points

/// Keys written straight into the buffer, with no tracked write to
/// allocate a revision: the commit is refused. True if the defect shows.
fn unreserved(mutation: acc_mod.Mutation) !bool {
    var m = try Conn.init(rowid_schema, mutation);
    defer m.deinit();
    try m.db.exec("insert into t values (1, 0)");
    try m.db.exec("begin; insert into _zova_ct_acc_1(k0) values (5)");
    m.db.exec("commit") catch {
        if (!m.autocommit()) try m.db.exec("rollback");
        return !try m.expectKeys("1");
    };
    return true;
}

test "keys buffered without a tracked write refuse the commit" {
    try testing.expect(!try unreserved(.none));
}

test "flush-unreserved mutation: the commit logs a key at a committed revision" {
    try testing.expect(try unreserved(.flush_unreserved));
}

/// COMMIT writes the keys.
fn commitFlush(mutation: acc_mod.Mutation) !bool {
    var m = try Conn.init(rowid_schema, mutation);
    defer m.deinit();
    try m.db.exec("insert into t values (1, 0); begin; insert into t values (2, 0); update t set v = 1; commit");
    return !try m.expectKeys("1,2");
}

test "COMMIT logs every buffered key" {
    try testing.expect(!try commitFlush(.none));
}

test "acc-sync mutation: COMMIT loses the buffered keys" {
    try testing.expect(try commitFlush(.sync));
}

/// A transaction's first key joins the key buffer to the transaction, also
/// when the savepoint or statement that joined it rolls back.
fn joinFirst(mutation: acc_mod.Mutation) !bool {
    var m = try Conn.init("create table t(id integer primary key, v, u unique);", mutation);
    defer m.deinit();
    try m.db.exec("begin; savepoint a; insert into t values (1, 0, null); rollback to a; insert into t values (2, 0, null); commit");
    try m.db.exec("insert into t values (3, 0, 1)");
    try m.db.exec("begin");
    try testing.expectError(error.Constraint, m.db.exec("insert into t values (4, 0, null), (5, 0, 1)"));
    try m.db.exec("insert into t values (6, 0, null); commit");
    return !try m.expectKeys("2,3,6");
}

test "a transaction's first key joins the buffer, also when its savepoint rolls back" {
    try testing.expect(!try joinFirst(.none));
}

test "acc-no-join mutation: COMMIT never sees the keys" {
    try testing.expect(try joinFirst(.no_join));
}

/// Every transaction joins again.
fn joinEach(mutation: acc_mod.Mutation) !bool {
    var m = try Conn.init(rowid_schema, mutation);
    defer m.deinit();
    try m.db.exec("insert into t values (1, 0)");
    try m.db.exec("begin; insert into t values (2, 0); rollback");
    try m.db.exec("insert into t values (3, 0)");
    return !try m.expectKeys("1,3");
}

test "every transaction joins the buffer again" {
    try testing.expect(!try joinEach(.none));
}

test "acc-keep-joined mutation: a later transaction's keys are lost" {
    try testing.expect(try joinEach(.keep_joined));
}

/// A rolled-back transaction's keys never reach the log.
fn endClear(mutation: acc_mod.Mutation) !bool {
    var m = try Conn.init(rowid_schema, mutation);
    defer m.deinit();
    try m.db.exec("begin; insert into t values (5, 0); rollback");
    try m.db.exec("insert into t values (6, 0)");
    return !try m.expectKeys("6");
}

test "a rolled-back transaction's keys are never logged" {
    try testing.expect(!try endClear(.none));
}

test "acc-end-clear mutation: the next transaction logs them" {
    try testing.expect(try endClear(.end_clear));
}

/// ROLLBACK TO and a failed statement drop their keys; RELEASE keeps them.
fn rollbackTo(mutation: acc_mod.Mutation) !bool {
    var m = try Conn.init("create table t(id integer primary key, v, u unique);", mutation);
    defer m.deinit();
    try m.db.exec(
        \\begin;
        \\insert into t values (1, 0, null);
        \\savepoint a; insert into t values (2, 0, null);
        \\savepoint b; insert into t values (3, 0, null); rollback to b;
        \\insert into t values (4, 0, null); release b;
        \\savepoint c; insert into t values (5, 0, null); rollback to a; release a;
        \\insert into t values (6, 0, 1);
    );
    try testing.expectError(error.Constraint, m.db.exec("insert into t values (7, 0, null), (8, 0, 1)"));
    try m.db.exec("commit");
    return !try m.expectKeys("1,6");
}

test "ROLLBACK TO and failed statements drop their keys" {
    try testing.expect(!try rollbackTo(.none));
}

test "acc-rollback-to mutation: undone keys are logged" {
    try testing.expect(try rollbackTo(.rollback_to));
}

const value_key_schema = "create table t(id int primary key not null, v) without rowid;";

/// ROLLBACK TO the savepoint that began the transaction, whose level is -1,
/// drops every key; the transaction and the savepoint stay open.
fn rollbackToFirst(mutation: acc_mod.Mutation) !bool {
    for ([_][:0]const u8{ rowid_schema, value_key_schema }) |schema| for ([_]usize{ 1 << 20, 48, 1 }) |flush_bytes| {
        var m = try Conn.init(schema, mutation);
        defer m.deinit();
        m.tracker.acc.flush_bytes = flush_bytes;
        // Straight from the savepoint, twice, and from nested ones; a schema
        // change makes SQLite read its schema again.
        try m.db.exec(
            \\savepoint s;
            \\insert into t values (1, 0); rollback to s;
            \\insert into t values (2, 0), (3, 0); rollback to s;
            \\savepoint n; insert into t values (4, 0); rollback to n; insert into t values (5, 0); release n;
            \\savepoint m; insert into t values (6, 0); savepoint o; insert into t values (7, 0); rollback to s;
            \\create table other(x); insert into t values (8, 0); rollback to s;
            \\insert into t values (9, 0);
            \\savepoint n; insert into t values (10, 0); rollback to n; insert into t values (11, 0); release n;
        );
        if (m.autocommit()) return error.TransactionEnded;
        try m.tracker.acc.flushPending();
        if (!try m.expectKeys("9,11")) return true;
        try m.db.exec("release s");
        if (!try m.expectKeys("9,11")) return true;
        try testing.expectEqual(@as(i64, 2), try m.int("select count(*) from t", .{}));
        try testing.expectEqual(@as(i64, 2), try m.int("select count(*) from _zova_ct_log_{d} where rev = 1", .{m.id}));
        // Nothing is left to commit, or the whole transaction goes.
        try m.db.exec("savepoint s; insert into t values (12, 0); rollback to s; release s");
        try m.db.exec("savepoint s; insert into t values (13, 0); rollback to s; insert into t values (14, 0); rollback");
        if (!try m.expectKeys("9,11")) return true;
        // The next transaction takes the next revision.
        try m.db.exec("insert into t values (15, 0)");
        if (!try m.expectKeys("9,11,15")) return true;
        try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_ct_log_{d} where rev = 2", .{m.id}));
    };
    return false;
}

test "ROLLBACK TO the savepoint that began the transaction drops every key (#851)" {
    try testing.expect(!try rollbackToFirst(.none));
}

test "acc-rollback-to-first mutation: keys undone with the whole transaction are logged" {
    try testing.expect(try rollbackToFirst(.rollback_to_first));
}

// Random transactions, begun by BEGIN and by SAVEPOINT, against a model of
// the keys that each savepoint undoes.
test "random savepoints: the log holds the keys that were committed (#851)" {
    for (0..400) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var m = try Conn.init(if (seed % 2 == 0) rowid_schema else value_key_schema, .none);
        defer m.deinit();
        m.tracker.acc.flush_bytes = ([_]usize{ 1, 48, 100, 1 << 20 })[seed / 2 % 4];
        var committed: u32 = 0;
        var now: u32 = 0;
        // The keys when each open savepoint began.
        var saved: [4]u32 = undefined;
        var depth: usize = 0;
        var open = false;
        var by_savepoint = false;
        for (0..60) |_| {
            const key = random.uintLessThan(u5, 30);
            const level = if (depth == 0) 0 else random.uintLessThan(usize, depth);
            switch (random.uintLessThan(u8, 10)) {
                0, 1, 2 => {
                    try m.execf("insert into t values ({d}, 0) on conflict(id) do update set v = v + 1", .{key});
                    now |= @as(u32, 1) << key;
                },
                // The first row's key goes with the statement.
                3 => try testing.expectError(error.Constraint, m.execf("insert into t values ({d}, 0), (50, 0), (50, 0)", .{@as(u8, key) + 60})),
                4, 5 => if (depth < saved.len) {
                    try m.execf("savepoint s{d}", .{depth});
                    if (!open) by_savepoint = true;
                    open = true;
                    saved[depth] = now;
                    depth += 1;
                },
                6, 7 => if (depth != 0) {
                    try m.execf("rollback to s{d}", .{level});
                    now = saved[level];
                    depth = level + 1;
                },
                8 => if (depth != 0) {
                    try m.execf("release s{d}", .{level});
                    depth = level;
                    if (depth == 0 and by_savepoint) open = false;
                } else if (!open) {
                    try m.db.exec("begin");
                    open = true;
                },
                9 => if (open) switch (random.uintLessThan(u8, 4)) {
                    0 => {
                        try m.db.exec("commit");
                        open = false;
                    },
                    1 => {
                        try m.db.exec("rollback");
                        now = committed;
                        open = false;
                    },
                    else => try m.tracker.acc.flushPending(),
                },
                else => unreachable,
            }
            try testing.expectEqual(!open, m.autocommit());
            if (open) continue;
            committed = now;
            depth = 0;
            by_savepoint = false;
            var expected: [128]u8 = undefined;
            var w = std.Io.Writer.fixed(&expected);
            for (0..30) |k| {
                if (committed >> @intCast(k) & 1 == 0) continue;
                try w.print("{s}{d}", .{ if (w.end == 0) "" else ",", k });
            }
            try testing.expect(try m.expectKeys(w.buffered()));
        }
    }
}

/// A flush at the threshold writes the innermost level's keys and keeps
/// the outer levels' buffered. 48 bytes: two rowid keys.
fn outerKept(mutation: acc_mod.Mutation) !bool {
    var m = try Conn.init(rowid_schema, mutation);
    defer m.deinit();
    m.tracker.acc.flush_bytes = 48;
    try m.db.exec(
        \\begin; insert into t values (1, 0);
        \\savepoint s; insert into t values (2, 0), (3, 0);
    );
    // Keys 2 and 3 are logged; key 1 is still buffered.
    try testing.expectEqual(@as(i64, 2), try m.int("select count(*) from _zova_ct_log_{d}", .{m.id}));
    try m.db.exec("release s; commit");
    return !try m.expectKeys("1,2,3");
}

test "a threshold flush keeps the outer savepoint levels' keys" {
    try testing.expect(!try outerKept(.none));
}

test "forget-outer mutation: an outer level's key is lost" {
    try testing.expect(try outerKept(.forget_outer));
}

// A flushed level rolled back: its log writes and its keys go together.
test "ROLLBACK TO a level with flushed keys undoes their log rows" {
    var m = try Conn.init(rowid_schema, .none);
    defer m.deinit();
    m.tracker.acc.flush_bytes = 48;
    try m.db.exec(
        \\insert into t values (9, 0);
        \\begin; insert into t values (1, 0);
        \\savepoint s; insert into t values (2, 0), (3, 0), (4, 0); update t set v = 1 where id = 9;
    );
    try testing.expect(try m.int("select count(*) from _zova_ct_log_{d} where rev = 2", .{m.id}) >= 2);
    try m.db.exec("rollback to s; release s; commit");
    try testing.expect(try m.expectKeys("1,9"));
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_ct_log_{d} where rev = 2", .{m.id}));
}

// ------------------------------------------------------------ reads

/// A page inside the writing transaction sees the transaction's keys.
fn readFlush(mutation: acc_mod.Mutation) !bool {
    var m = try Conn.init(rowid_schema, mutation);
    defer m.deinit();
    _ = try m.tracker.register(m.id, "c", .{}, 0);
    try m.db.exec("begin; insert into t values (1, 0), (2, 0)");
    var n: usize = 0;
    {
        var p = try m.tracker.page(m.id, "c", null, 10);
        defer p.deinit();
        while (try p.next()) n += 1;
    }
    // Same revision, nothing logged twice: the commit adds no row.
    try m.db.exec("insert into t values (3, 0); commit");
    try testing.expectEqual(@as(i64, 1), try m.int("select count(distinct rev) from _zova_ct_log_{d}", .{m.id}));
    return n != 2 or !try m.expectKeys("1,2,3");
}

test "reads inside the writing transaction see its changes" {
    try testing.expect(!try readFlush(.none));
}

test "no-read-flush mutation: the page misses them" {
    try testing.expect(try readFlush(.no_read_flush));
}

test "a failed read flush changes nothing and the transaction commits" {
    var m = try Conn.init(rowid_schema, .none);
    defer m.deinit();
    _ = try m.tracker.register(m.id, "c", .{}, 0);
    try m.db.exec("begin; insert into t values (1, 0), (2, 0)");
    m.tracker.acc.fail_next_flush = true;
    try testing.expectError(error.SqliteError, m.tracker.page(m.id, "c", null, 10));
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from _zova_ct_log_{d}", .{m.id}));
    try m.db.exec("commit");
    try testing.expect(try m.expectKeys("1,2"));
}

// ------------------------------------------------------------ failures

/// A flush that fails at a named RELEASE keeps its partial writes (RELEASE
/// has no statement journal): the transaction cannot commit.
fn poisoned(mutation: acc_mod.Mutation) !bool {
    var m = try Conn.init(rowid_schema, mutation);
    defer m.deinit();
    m.tracker.acc.flush_bytes = 48;
    try m.db.exec("insert into t values (9, 0)");
    try m.db.exec("begin; insert into t values (1, 0); savepoint s; insert into t values (2, 0)");
    m.tracker.acc.fail_next_flush = true;
    try testing.expectError(error.SqliteError, m.db.exec("release s"));
    const committed = if (m.db.exec("commit")) |_| true else |_| false;
    if (!m.autocommit()) try m.db.exec("rollback");
    if (committed) return true;
    // Rolled back: the next transaction is clean.
    try m.db.exec("insert into t values (3, 0)");
    return !try m.expectKeys("3,9");
}

test "a failed flush leaves the transaction unable to commit" {
    try testing.expect(!try poisoned(.none));
}

test "no-poison mutation: partial flush writes commit" {
    try testing.expect(try poisoned(.no_poison));
}

test "a flush that fails in COMMIT rolls the transaction back" {
    var m = try Conn.init(rowid_schema, .none);
    defer m.deinit();
    try m.db.exec("insert into t values (9, 0); begin; insert into t values (1, 0)");
    m.tracker.acc.fail_next_flush = true;
    try testing.expectError(error.SqliteError, m.db.exec("commit"));
    if (!m.autocommit()) try m.db.exec("rollback");
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from t where id = 1", .{}));
    try m.db.exec("insert into t values (2, 0)");
    try testing.expect(try m.expectKeys("2,9"));
}

test "a flush that fails inside a statement undoes the statement" {
    var m = try Conn.init(rowid_schema, .none);
    defer m.deinit();
    m.tracker.acc.flush_bytes = 48;
    try m.db.exec("begin; insert into t values (1, 0)");
    m.tracker.acc.fail_next_flush = true;
    try testing.expectError(error.SqliteError, m.db.exec("insert into t values (2, 0), (3, 0)"));
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from t", .{}));
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from _zova_ct_log_{d}", .{m.id}));
    // Poisoned: the partial writes are undone, but the transaction cannot
    // tell which, so it cannot commit.
    try testing.expectError(error.SqliteError, m.db.exec("commit"));
    if (!m.autocommit()) try m.db.exec("rollback");
    try m.db.exec("insert into t values (4, 0)");
    try testing.expect(try m.expectKeys("4"));
}

/// The log, its revision summaries and the table's state row, as text.
fn snapshot(m: *Conn, composite: bool, buf: []u8) ![]const u8 {
    var b: [1024]u8 = undefined;
    var stmt = try m.db.prepare(try std.fmt.bufPrintSentinel(&b,
        \\select coalesce((select group_concat(x, ',') from (select quote(k0){s} || ':' || rev as x from _zova_ct_log_{d} order by 1)), '')
        \\  || '|' || coalesce((select group_concat(rev || ':' || rows || ':' || bytes, ',') from (select * from _zova_ct_rev_{d} order by rev)), '')
        \\  || '|' || (select rev || ',' || floor || ',' || rows_retained || ',' || bytes_retained || ',' || rows_reclaimable || ',' || bytes_reclaimable
        \\    from _zova_ct_state where id = {d})
    , .{ if (composite) " || '/' || quote(k1)" else "", m.id, m.id, m.id }, 0));
    defer stmt.deinit();
    _ = try stmt.step();
    const text = stmt.columnText(0);
    @memcpy(buf[0..text.len], text);
    return buf[0..text.len];
}

const FaultSite = enum { commit, statement, read };

/// A flush that fails after `step`'s writes, at `site`, in a transaction
/// that moves a retained key and inserts a new one. A failed COMMIT rolls
/// back; a failed statement poisons the transaction, which must roll back;
/// a failed read flush undoes itself and the transaction commits. Either
/// way no partial write survives: the state equals the state of the same
/// work without the fault. True if a defect shows.
fn stepFault(mutation: acc_mod.Mutation, composite: bool, site: FaultSite, step: acc_mod.FlushStep) !bool {
    const schema = if (composite)
        "create table t(a text collate nocase, b integer, v, primary key(a, b)) without rowid;"
    else
        rowid_schema;
    const seed = if (composite) "insert into t values ('k', 1, 0), ('k', 2, 0), ('k', 3, 0)" else "insert into t values (1, 0), (2, 0), (3, 0)";
    const upsert = if (composite)
        "insert into t values ('K', 1, 5), ('k', 10, 5) on conflict(a, b) do update set v = excluded.v"
    else
        "insert into t values (1, 5), (10, 5) on conflict(id) do update set v = excluded.v";
    var expected_buf: [1024]u8 = undefined;
    const expected = blk: {
        var r = try Conn.init(schema, .none);
        defer r.deinit();
        _ = try r.tracker.register(r.id, "c", .{}, 0);
        try r.db.exec(seed);
        try r.db.exec(upsert);
        break :blk try snapshot(&r, composite, &expected_buf);
    };

    var m = try Conn.init(schema, mutation);
    defer m.deinit();
    _ = try m.tracker.register(m.id, "c", .{}, 0);
    try m.db.exec(seed);
    var before_buf: [1024]u8 = undefined;
    const before = try snapshot(&m, composite, &before_buf);
    if (site == .statement) m.tracker.acc.flush_bytes = 1;
    try m.db.exec("begin");
    if (site != .statement) try m.db.exec(upsert);
    m.tracker.acc.fail_flush_after = step;
    switch (site) {
        .commit => try testing.expectError(error.SqliteError, m.db.exec("commit")),
        .statement => {
            try testing.expectError(error.SqliteError, m.db.exec(upsert));
            // Poisoned: COMMIT fails.
            if (m.db.exec("commit")) |_| return true else |_| {}
        },
        .read => {
            try testing.expectError(error.SqliteError, m.tracker.page(m.id, "c", null, 10));
            try m.db.exec("commit");
        },
    }
    try testing.expect(m.tracker.acc.fail_flush_after == null);
    if (!m.autocommit()) try m.db.exec("rollback");
    var buf: [1024]u8 = undefined;
    if (site != .read) {
        if (!std.mem.eql(u8, try snapshot(&m, composite, &buf), before)) return true;
        if (!try m.tracker.verify(m.id)) return true;
        m.tracker.acc.flush_bytes = acc_mod.default_flush_bytes;
        try m.db.exec(upsert);
    }
    if (!std.mem.eql(u8, try snapshot(&m, composite, &buf), expected)) return true;
    return !try m.tracker.verify(m.id);
}

test "a flush failing after any step leaves no partial write, at every flush point" {
    for ([_]bool{ false, true }) |composite| {
        for (std.enums.values(FaultSite)) |site| {
            for (std.enums.values(acc_mod.FlushStep)) |step| {
                if (try stepFault(.none, composite, site, step)) {
                    std.debug.print("defect: composite {} site {s} step {s}\n", .{ composite, @tagName(site), @tagName(step) });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

test "no-poison mutation: a statement's failed flush commits partial writes" {
    var any = false;
    for (std.enums.values(acc_mod.FlushStep)) |step| any = any or try stepFault(.no_poison, true, .statement, step);
    try testing.expect(any);
}

test "a tracker detached with keys buffered leaves the transaction unable to commit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&path_buffer, tmp.sub_path[0..], "t.db");
    var db = try sqlite.Database.open(path);
    defer db.deinit();
    try db.exec(rowid_schema);
    const first = try Tracker.attach(testing.allocator, &db, .own);
    const id = try first.track("t", big);
    try db.exec("begin; insert into t values (1, 0)");
    first.deinit();
    try testing.expectError(error.SqliteError, db.exec("commit"));
    if (c.sqlite3_get_autocommit(db.handle) == 0) try db.exec("rollback");
    // The next transaction, on a new tracker, is clean.
    const second = try Tracker.attach(testing.allocator, &db, .own);
    defer second.deinit();
    try db.exec("insert into t values (2, 0)");
    try testing.expect(try second.verify(id));
    try testing.expectEqual(@as(i64, 0), try test_support.testingCount(&db, "select count(*) from t where id = 1"));
}

/// A tracker detached inside a transaction its table joined, then
/// savepoints: SQLite still calls the joined table. True if they run.
fn savepointsAfterDetach(mutation: acc_mod.Mutation) !bool {
    var db = try sqlite.Database.open(":memory:");
    defer db.deinit();
    try db.exec(rowid_schema);
    const tracker = try Tracker.attach(testing.allocator, &db, .own);
    _ = try tracker.track("t", big);
    tracker.acc.mutation = mutation;
    try db.exec("begin; insert into t values (1, 0)");
    tracker.deinit();
    defer if (c.sqlite3_get_autocommit(db.handle) == 0) db.exec("rollback") catch {};
    db.exec("savepoint a; release a") catch return false;
    try testing.expectError(error.SqliteError, db.exec("commit"));
    return true;
}

test "savepoints after a tracker detaches inside a transaction run" {
    try testing.expect(try savepointsAfterDetach(.none));
}

test "stale-vtab-cache mutation: the joined table's savepoint callbacks fail" {
    try testing.expect(!try savepointsAfterDetach(.stale_vtab_cache));
}

// ------------------------------------------------------------ key equality

test "value keys are one log row per key under the log's collation and affinity" {
    var m = try Conn.init(
        \\create table t(a text collate nocase not null, b numeric not null, r real not null, x not null, v, primary key(a, b, r, x)) without rowid;
    , .none);
    defer m.deinit();
    m.tracker.acc.flush_bytes = 1;
    // Insert, then change only case, numeric spelling and zero sign: the
    // stored key is equal under the table's collation and affinity, so the
    // log keeps one row; x has no affinity, so 1, '1' and x'31' differ.
    try m.db.exec(
        \\insert into t values ('A', 1, 0.0, 1, 0), ('B', 2, 1.5, '1', 0), ('C', 3, 2.0, x'31', 0);
        \\update t set a = 'a', b = '1.0', r = -0.0 where a = 'A';
    );
    try testing.expectEqual(@as(i64, 3), try m.int("select count(*) from _zova_ct_log_{d}", .{m.id}));
    // Across transactions and flush sizes: still one row per key.
    m.tracker.acc.flush_bytes = acc_mod.default_flush_bytes;
    try m.db.exec(
        \\begin;
        \\update t set a = 'A' where a = 'a';
        \\delete from t where a = 'b'; insert into t values ('b', 2.0, 1.5, '1', 1);
        \\update t set v = 2 where x = x'31';
        \\commit;
    );
    try testing.expectEqual(@as(i64, 3), try m.int("select count(*) from _zova_ct_log_{d}", .{m.id}));
    try testing.expectEqual(@as(i64, 3), try m.int("select count(*) from _zova_ct_log_{d} where rev = 3", .{m.id}));
    try testing.expect(try m.tracker.verify(m.id));
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_ct_log_{d} where typeof(k3) = 'blob'", .{m.id}));
}

// The flush writes the log with UPDATE OR IGNORE and INSERT OR IGNORE
// (no statement journal). OR IGNORE must skip nothing but keys already in
// the log: the log has no constraint but its primary key and NOT NULL
// columns, and no tracked key is NULL.
test "a log's only constraints are its primary key and NOT NULL, so OR IGNORE skips only logged keys" {
    for ([_][:0]const u8{
        rowid_schema,
        "create table t(a text collate nocase not null, b numeric not null, v, primary key(a, b));",
        "create table t(a text collate nocase, b blob, v, primary key(a, b)) without rowid;",
    }) |schema| {
        var m = try Conn.init(schema, .none);
        defer m.deinit();
        // No CHECK, UNIQUE, foreign key or generated column; one unique
        // index (the primary key) and the non-unique revision index.
        try testing.expectEqual(@as(i64, 0), try m.int(
            "select count(*) from sqlite_schema where tbl_name = '_zova_ct_log_{d}' and type = 'table'" ++
                " and (sql like '%check%' or sql like '%unique%' or sql like '%references%' or sql like '% as (%' or sql like '%default%')",
            .{m.id},
        ));
        try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from pragma_foreign_key_list('_zova_ct_log_{d}')", .{m.id}));
        try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from pragma_table_xinfo('_zova_ct_log_{d}') where hidden <> 0", .{m.id}));
        // Indexes: the primary key's (none for an integer primary key) and
        // the non-unique revision index.
        const rowid = std.mem.eql(u8, schema, rowid_schema);
        try testing.expectEqual(@as(i64, if (rowid) 0 else 1), try m.int("select count(*) from pragma_index_list('_zova_ct_log_{d}') where \"unique\"", .{m.id}));
        try testing.expectEqual(@as(i64, if (rowid) 0 else 1), try m.int("select count(*) from pragma_index_list('_zova_ct_log_{d}') where origin = 'pk'", .{m.id}));
        try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from pragma_index_list('_zova_ct_log_{d}') where origin = 'c' and not \"unique\" and partial = 0", .{m.id}));
        try testing.expectEqual(@as(i64, if (rowid) 1 else 2), try m.int("select count(*) from pragma_index_list('_zova_ct_log_{d}')", .{m.id}));
        // Not STRICT: a key value never fails a type check.
        try testing.expectEqual(@as(i64, 0), try m.int("select strict from pragma_table_list('_zova_ct_log_{d}')", .{m.id}));
        // Its only trigger keeps the reclaimable counters on DELETE.
        try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from sqlite_schema where type = 'trigger' and tbl_name = '_zova_ct_log_{d}'", .{m.id}));
        try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from sqlite_schema where type = 'trigger' and tbl_name = '_zova_ct_log_{d}' and sql like '%after delete%'", .{m.id}));
    }
    // A nullable key column cannot be tracked.
    var n = try Conn.init(rowid_schema, .none);
    defer n.deinit();
    try n.db.exec("create table n(a text, b integer, primary key(a, b))");
    try testing.expectError(error.Unsupported, n.tracker.track("n", big));
}

test "a NULL key added directly names no row and logs nothing; the commit logs the rest" {
    var m = try Conn.init("create table t(a text, b integer, v, primary key(a, b)) without rowid;", .none);
    defer m.deinit();
    try m.execf("begin; insert into t values ('x', 1, 0); select _zova_ct_acc_add({d}, null, 2); select _zova_ct_acc_add({d}, 'y', null); commit", .{ m.id, m.id });
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_ct_log_{d}", .{m.id}));
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_ct_log_{d} where k0 = 'x' and k1 = 1", .{m.id}));
    try testing.expect(try m.tracker.verify(m.id));
}

test "a table's first key in a transaction and its repeats are one key" {
    var m = try Conn.init("create table t(k text primary key, v) without rowid;", .none);
    defer m.deinit();
    try m.db.exec("insert into t values ('a', 0)");
    // The first key joins through the virtual table, the second is added
    // by the function: one key, moving the older revision's row once.
    try m.db.exec("begin; update t set v = 1 where k = 'a'; update t set v = 2 where k = 'a'; commit");
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_ct_log_{d}", .{m.id}));
    try testing.expectEqual(@as(i64, 2), try m.int("select rev from _zova_ct_log_{d}", .{m.id}));
    try testing.expect(try m.tracker.verify(m.id));
}

/// Two keys equal to a log row under its collation, neither its stored key,
/// in one flush: the row moves once. True if the flush succeeds and the
/// counters and summaries equal a recount.
fn aliasesMoveOnce(mutation: acc_mod.Mutation) !bool {
    var m = try Conn.init("create table t(k text collate nocase primary key, v) without rowid;", mutation);
    defer m.deinit();
    // The log row keeps the key it was first written with, 'Ab'.
    try m.db.exec("insert into t values ('Ab', 0); update t set k = 'aB'");
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_ct_log_{d} where k0 = 'Ab' collate binary", .{m.id}));
    try testing.expect(try m.tracker.verify(m.id));
    // A key change equal under the collation logs only the new key.
    m.db.exec("begin; update t set k = 'ab'; update t set k = 'AB'; commit") catch {
        if (!m.autocommit()) try m.db.exec("rollback");
        return false;
    };
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_ct_log_{d}", .{m.id}));
    return m.tracker.verify(m.id);
}

test "keys equal to a log row under its collation move it once" {
    try testing.expect(try aliasesMoveOnce(.none));
}

test "alias-count mutation: the row moves once per key" {
    try testing.expect(!try aliasesMoveOnce(.alias_count));
}

/// A transaction flushing every key of a value-keyed table: its first flush
/// counts the revision's rows by recounting them, later ones by their own
/// rows. True if the counters and summaries equal a recount.
fn flushesCountOnce(mutation: acc_mod.Mutation) !bool {
    var m = try Conn.init("create table t(k text collate nocase primary key, v) without rowid;", mutation);
    defer m.deinit();
    m.tracker.acc.flush_bytes = 1;
    try m.db.exec("begin; insert into t values ('a', 0); update t set v = 1 where k = 'A'; insert into t values ('bb', 0); commit");
    try testing.expectEqual(@as(i64, 2), try m.int("select count(*) from _zova_ct_log_{d}", .{m.id}));
    return m.tracker.verify(m.id);
}

test "a transaction's flushes count each log row once" {
    try testing.expect(try flushesCountOnce(.none));
}

test "recount-at-cur mutation: later flushes count the revision's earlier rows again" {
    try testing.expect(!try flushesCountOnce(.recount_at_cur));
}

// ------------------------------------------------------------ memory

/// One large statement, many statements in one transaction, repeated
/// changes to the same keys, and nested savepoints: the buffer stays
/// below a few times the flush threshold.
fn memoryPeak(mutation: acc_mod.Mutation) !usize {
    var m = try Conn.init("create table t(id integer primary key, v); create table w(a text primary key not null, v) without rowid;", mutation);
    defer m.deinit();
    const w = try m.tracker.track("w", big);
    m.tracker.acc.flush_bytes = 16 << 10;
    try m.db.exec(
        \\with recursive n(i) as (select 1 union all select i + 1 from n where i < 50000)
        \\insert into t select i, 0 from n;
        \\with recursive n(i) as (select 1 union all select i + 1 from n where i < 20000)
        \\insert into w select printf('key-%08d', i), 0 from n;
    );
    try m.db.exec("begin");
    for (0..2000) |i| try m.execf("update t set v = v + 1 where id = {d}", .{i});
    for (0..20) |_| try m.db.exec("update t set v = v + 1 where id < 100");
    try m.db.exec("savepoint a; update t set v = 0 where id < 20000; savepoint b; update w set v = 1; release b; release a; commit");
    try testing.expect(try m.tracker.verify(m.id));
    try testing.expect(try m.tracker.verify(w));
    try testing.expectEqual(@as(i64, 50000), try m.int("select count(*) from _zova_ct_log_{d}", .{m.id}));
    try testing.expectEqual(@as(i64, 20000), try m.int("select count(*) from _zova_ct_log_{d}", .{w}));
    return m.tracker.acc.stats.peak_bytes;
}

test "the key buffer stays bounded in large transactions and repeated changes" {
    const peak = try memoryPeak(.none);
    try testing.expect(peak < 8 * (16 << 10));
}

test "unbounded-buffer mutation: the buffer grows with the transaction" {
    const peak = try memoryPeak(.unbounded_buffer);
    try testing.expect(peak >= 8 * (16 << 10));
}

// ------------------------------------------------------------ schema

test "the key buffer's stored SQL is exact and connections without the module cannot write" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&path_buffer, tmp.sub_path[0..], "t.db");
    var db = try sqlite.Database.open(path);
    defer db.deinit();
    try db.exec("pragma journal_mode = wal;" ++ rowid_schema);
    const tracker = try Tracker.attach(testing.allocator, &db, .own);
    defer tracker.deinit();
    const id = try tracker.track("t", big);
    try testing.expect(try tracking.validateSchema(&db));
    var buf: [256]u8 = undefined;
    try testing.expectEqual(@as(i64, 1), try test_support.testingCount(&db, try std.fmt.bufPrintSentinel(
        &buf,
        "select count(*) from sqlite_schema where name = '_zova_ct_acc_{d}' and sql = 'CREATE VIRTUAL TABLE _zova_ct_acc_{d} using _zova_ct_acc'",
        .{ id, id },
        0,
    )));

    var other = try sqlite.Database.open(path);
    defer other.deinit();
    try testing.expectError(error.SqliteError, other.exec("insert into _zova_ct_acc_1(k0) values (1)"));
    try testing.expectError(error.SqliteError, other.exec("insert into t values (1, 0)"));
}

/// A plain connection, with no module or function, renames tables and
/// columns, tracked or not; tracking follows. True if a rename fails.
fn renamePlain(mutation: acc_mod.Mutation) !bool {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&path_buffer, tmp.sub_path[0..], "t.db");
    var db = try sqlite.Database.open(path);
    defer db.deinit();
    try db.exec("pragma journal_mode = wal");
    try db.exec(
        \\create table t(id integer primary key, v);
        \\create table u(a text collate nocase, b integer, v, primary key (a, b)) without rowid;
        \\create table other(x);
    );
    const tracker = try Tracker.attach(testing.allocator, &db, .own);
    defer tracker.deinit();
    tracker.acc.mutation = mutation;
    const t = try tracker.track("t", big);
    const u = try tracker.track("u", big);
    try db.exec("insert into t values (1, 0), (2, 0); insert into u values ('a', 1, 0), ('b', 2, 0)");

    // A plain connection: no module, no functions.
    var other = try sqlite.Database.open(path);
    defer other.deinit();
    other.exec(
        \\alter table other rename to other2;
        \\alter table other2 rename column x to y;
        \\alter table t rename to t2;
        \\alter table t2 rename column v to w;
        \\alter table u rename column a to a2;
        \\alter table u rename to u2;
    ) catch return true;
    try other.exec("alter table other2 add column z");
    try other.exec("insert into other2 values (1, 2)");
    // Fail closed: no tracked write without the capture functions.
    try testing.expectError(error.SqliteError, other.exec("insert into t2 values (3, 0)"));
    try testing.expect(std.mem.indexOf(u8, other.errorMessage(), "no such function") != null);
    try testing.expectError(error.SqliteError, other.exec("update u2 set v = 1"));
    try testing.expect(std.mem.indexOf(u8, other.errorMessage(), "no such function") != null);
    try testing.expectError(error.SqliteError, other.exec("delete from t2"));
    try testing.expect(std.mem.indexOf(u8, other.errorMessage(), "no such function") != null);
    try testing.expectEqual(@as(i64, 0), try test_support.testingCount(&db, "select count(*) from u2 where v = 1"));
    try testing.expectEqual(@as(i64, 2), try test_support.testingCount(&db, "select count(*) from t2"));

    try testing.expect(try tracking.validateSchema(&db));
    try db.exec("begin; update t2 set w = 1 where id = 2; insert into t2 values (3, 0); commit");
    try db.exec("update u2 set v = 1 where a2 = 'A' and b = 1; insert into u2 values ('c', 3, 0)");
    var st = try tracker.status(testing.allocator, t);
    defer st.deinit(testing.allocator);
    try testing.expectEqualStrings("t2", st.name.?);
    var su = try tracker.status(testing.allocator, u);
    defer su.deinit(testing.allocator);
    try testing.expectEqualStrings("u2", su.name.?);
    var buf: [256]u8 = undefined;
    try testing.expectEqual(@as(i64, 2), try test_support.testingCount(&db, try std.fmt.bufPrintSentinel(&buf, "select count(*) from _zova_ct_log_{d} where rev = (select rev from _zova_ct_state where id = {d})", .{ t, t }, 0)));
    try testing.expectEqual(@as(i64, 3), try test_support.testingCount(&db, try std.fmt.bufPrintSentinel(&buf, "select count(*) from _zova_ct_log_{d}", .{u}, 0)));
    try testing.expectEqual(@as(i64, 1), try test_support.testingCount(&db, try std.fmt.bufPrintSentinel(&buf, "select count(*) from _zova_ct_log_{d} where k0 = 'c'", .{u}, 0)));
    try testing.expect(try tracker.verify(t));
    try testing.expect(try tracker.verify(u));
    try testing.expect(try tracking.validateSchema(&db));
    return false;
}

test "connections without the module rename tables and columns; tracking follows" {
    try testing.expect(!try renamePlain(.none));
}

test "vtab-triggers mutation: a plain connection cannot rename" {
    try testing.expect(try renamePlain(.vtab_triggers));
}
