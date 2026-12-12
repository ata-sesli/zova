//! Change tracking (#408): the net-change log, consumers and retention.
//!
//! The snapshot oracle runs the change-capture workload
//! (`change_capture_tests.zig`) and has consumers keep mirrors of every
//! tracked table from the log alone: each time a consumer catches up, in one
//! read transaction, its mirror must equal the table. Counters and summaries
//! are recounted after every round.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const test_support = @import("zova_test_support.zig");
const capture_mod = @import("change_capture.zig");
const tracking = @import("change_tracking.zig");
const acc_mod = @import("change_tracking_acc.zig");
const workload = @import("change_capture_tests.zig");

const c = sqlite.c;
const testing = std.testing;
const Tracker = tracking.Tracker;
const Id = tracking.Id;

const big: tracking.Budgets = .{ .keys = 1_000_000, .bytes = 1_000_000_000 };

/// One connection with a tracker: an in-memory database, or a handle on a
/// file database (plain WAL or CWAL).
const Conn = struct {
    db: *sqlite.Database,
    tracker: *Tracker,
    owned: ?*sqlite.Database = null,

    fn memory(schema: [:0]const u8) !Conn {
        const db = try testing.allocator.create(sqlite.Database);
        errdefer testing.allocator.destroy(db);
        db.* = try sqlite.Database.open(":memory:");
        errdefer db.deinit();
        try db.exec(schema);
        const tracker = try Tracker.attach(testing.allocator, db, .own);
        return .{ .db = db, .tracker = tracker, .owned = db };
    }

    fn onZova(zdb: *zova.Database) !Conn {
        const tracker = try Tracker.attachDatabase(testing.allocator, zdb);
        return .{ .db = &zdb.sqlite_db, .tracker = tracker };
    }

    fn deinit(m: *Conn) void {
        m.tracker.deinit();
        if (m.owned) |db| {
            db.deinit();
            testing.allocator.destroy(db);
        }
    }

    fn int(m: *Conn, comptime fmt: []const u8, args: anytype) !i64 {
        var buf: [2048]u8 = undefined;
        var stmt = try m.db.prepare(try std.fmt.bufPrintSentinel(&buf, fmt, args, 0));
        defer stmt.deinit();
        if (try stmt.step() != .row) return error.NoRow;
        return stmt.columnInt64(0);
    }

    fn execf(m: *Conn, comptime fmt: []const u8, args: anytype) !void {
        var buf: [2048]u8 = undefined;
        try m.db.exec(try std.fmt.bufPrintSentinel(&buf, fmt, args, 0));
    }

    fn verify(m: *Conn, id: Id) !void {
        try testing.expect(try m.tracker.verify(id));
    }

    /// Keys (first key column, as integers) after the consumer's position,
    /// in page order; returns the snapshot's head.
    fn drain(m: *Conn, id: Id, name: []const u8, keys: ?*std.ArrayList(i64)) !i64 {
        try m.db.begin();
        defer m.db.commit() catch {};
        var cursor: ?tracking.Cursor = null;
        defer if (cursor) |*cur| cur.deinit();
        while (true) {
            var p = try m.tracker.page(id, name, if (cursor) |*cur| cur else null, 3);
            defer p.deinit();
            var n: usize = 0;
            while (try p.next()) {
                n += 1;
                if (keys) |list| try list.append(testing.allocator, p.stmt.columnInt64(1));
                if (cursor) |*cur| cur.deinit();
                cursor = try p.cursor();
            }
            if (n < 3) return p.head;
        }
    }

    /// `result` failed, and the tracker classifies it as `expected`.
    fn expectRefused(m: *Conn, expected: anyerror, result: anyerror!void) !void {
        if (result) |_| return error.TestUnexpectedResult else |err| try testing.expectEqual(expected, m.tracker.classify(err));
    }

    fn status(m: *Conn, id: Id) !tracking.Status {
        return m.tracker.status(testing.allocator, id);
    }
};

test "a tracked table logs each changed key once per revision and consumers page and ack" {
    var m = try Conn.memory("create table t(id integer primary key, v text);");
    defer m.deinit();
    const id = try m.tracker.track("t", .{ .keys = 100, .bytes = 100_000 });
    try testing.expectEqual(@as(i64, 0), try m.tracker.register(id, "c1", .{}, 0));

    try m.db.exec("insert into t values (1, 'a'), (2, 'b'), (3, 'c')");
    try m.db.exec("begin; update t set v = 'x' where id = 1; delete from t where id = 2; insert into t values (4, 'd'); commit");
    try m.db.exec("update t set id = 10 where id = 3");
    try testing.expectEqual(@as(i64, 3), try m.int("select rev from _zova_ct_state", .{}));
    try testing.expectEqual(@as(i64, 5), try m.int("select count(*) from _zova_ct_log_{d}", .{id}));
    try m.verify(id);

    var keys: std.ArrayList(i64) = .empty;
    defer keys.deinit(testing.allocator);
    const head = try m.drain(id, "c1", &keys);
    try testing.expectEqual(@as(i64, 3), head);
    // (revision, key) order: 4 at 2 after 1 and 2; 3 and 10 at 3.
    try testing.expectEqualSlices(i64, &.{ 1, 2, 4, 3, 10 }, keys.items);

    try m.tracker.ack(id, "c1", head, 1);
    try m.verify(id);
    try testing.expectEqual(@as(i64, 3), try m.int("select floor from _zova_ct_state", .{}));
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from _zova_ct_log_{d}", .{id}));

    // Statements that change no row of a tracked table allocate nothing.
    try m.db.exec("update t set v = 'y' where id = 99");
    try testing.expectEqual(@as(i64, 3), try m.int("select rev from _zova_ct_state", .{}));
}

fn ackBeyondHead(mutation: tracking.Mutation) !bool {
    var m = try Conn.memory("create table t(id integer primary key, v text);");
    defer m.deinit();
    m.tracker.mutation = mutation;
    const id = try m.tracker.track("t", big);
    _ = try m.tracker.register(id, "c1", .{}, 0);
    try m.db.exec("insert into t values (1, 'a')");
    m.tracker.ack(id, "c1", 2, 1) catch |err| {
        try testing.expectEqual(error.InvalidArgument, err);
        return false;
    };
    return true;
}

test "an ack beyond the head revision is refused" {
    try testing.expect(!try ackBeyondHead(.none));
}

test "ack-beyond-head mutation: the ack is accepted" {
    try testing.expect(try ackBeyondHead(.ack_beyond_head));
}

test "the log copies the key's affinities and collations" {
    var m = try Conn.memory(
        \\create table w(a text collate nocase not null, b integer not null, v, primary key(a, b)) without rowid;
        \\create table r(name varchar(20) collate rtrim primary key not null, v);
        \\create table n(name text primary key, v);
    );
    defer m.deinit();
    const w = try m.tracker.track("w", big);
    const r = try m.tracker.track("r", big);
    try testing.expectError(error.Unsupported, m.tracker.track("n", big));
    try testing.expectEqual(@as(i64, 2), try m.int("select count(*) from _zova_ct_state", .{}));
    try testing.expectEqual(@as(i64, 1), try m.int(
        "select count(*) from pragma_index_xinfo('sqlite_autoindex__zova_ct_log_{d}_1') where name = 'k0' and coll = 'NOCASE' collate nocase",
        .{w},
    ));
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from pragma_table_xinfo('_zova_ct_log_{d}') where name = 'k0' and type = 'text' collate nocase", .{r}));

    // 'A' and 'a' are one key under NOCASE: one log row.
    try m.db.exec("insert into w values ('A', 1, 0); update w set v = 1 where a = 'a'");
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_ct_log_{d}", .{w}));
    try m.db.exec("insert into r values ('x', 0); update r set v = 1 where name = 'x  '");
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_ct_log_{d}", .{r}));
    // Logical bytes: the per-row constant plus the key's stored length.
    try testing.expectEqual(@as(i64, tracking.row_overhead + 1 + 8), try m.int("select bytes_retained from _zova_ct_state where id = {d}", .{w}));
    try m.verify(w);
    try m.verify(r);
}

/// Key columns whose declared type text is not a plain type: a quoted type
/// that reads as a constraint, and a STRICT table's ANY (no affinity). Each
/// distinct key gets its own log row and every change is logged. True if a
/// change is lost.
fn declaredTypes(mutation: tracking.Mutation) !bool {
    var m = try Conn.memory(
        \\create table q(a "check(0)" primary key, v) without rowid;
        \\create table s(a any primary key, v any) strict, without rowid;
    );
    defer m.deinit();
    m.tracker.mutation = mutation;
    const q = try m.tracker.track("q", big);
    const s = try m.tracker.track("s", big);
    try m.db.exec(
        \\insert into q values ('x', 0), (2, 0);
        \\insert into s values ('1', 0), (1, 0), (x'31', 0), (1.5, 0);
    );
    try m.verify(q);
    try m.verify(s);
    if (try m.int("select count(*) from _zova_ct_log_{d}", .{q}) != 2) return true;
    // Each key round-trips with its own type.
    return try m.int("select count(*) from _zova_ct_log_{d} l join s on s.a = l.k0 and typeof(s.a) = typeof(l.k0)", .{s}) != 4;
}

test "a quoted declared type adds no log constraint, and STRICT ANY keys stay distinct" {
    try testing.expect(!try declaredTypes(.none));
}

test "declared-type mutation: the log drops or merges keys" {
    try testing.expect(try declaredTypes(.declared_type));
}

// ------------------------------------------------------------ accounting

/// Random transactions with savepoints, ROLLBACK TO, failing statements and
/// rollbacks, small budgets (so enforcement runs), acks and maintenance:
/// after every transaction the counters and summaries equal a recount.
fn accountingRun(seed: u64, mutation: tracking.Mutation, flush_bytes: usize) !bool {
    var m = try Conn.memory("create table t(id integer primary key, v integer, u integer unique);");
    defer m.deinit();
    m.tracker.mutation = mutation;
    m.tracker.acc.flush_bytes = flush_bytes;
    const id = try m.tracker.track("t", .{ .keys = 12, .bytes = 600 });
    _ = try m.tracker.register(id, "c", .{}, 0);
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var steps: usize = 0;
    var enforced: usize = 0;
    var floor_before: i64 = 0;
    for (0..400) |_| {
        const explicit = r.boolean();
        if (explicit) try m.db.exec("begin");
        for (0..1 + r.uintLessThan(usize, 6)) |_| {
            const k = r.uintLessThan(u32, 30);
            const op = r.uintLessThan(u32, 8);
            switch (op) {
                0, 1 => m.execf("insert or replace into t values ({d}, {d}, {d})", .{ k, r.int(u8), r.uintLessThan(u32, 30) }) catch {},
                2 => m.execf("update t set v = v + 1 where id % 5 = {d}", .{k % 5}) catch {},
                3 => m.execf("delete from t where id = {d}", .{k}) catch {},
                // Fails on the unique column after changing some rows.
                4 => m.execf("update t set u = {d} where id >= {d}", .{ r.uintLessThan(u32, 30), k }) catch {},
                5 => if (explicit) {
                    try m.db.exec("savepoint s");
                    m.execf("insert into t values ({d}, 0, null)", .{k + 100}) catch {};
                    try m.db.exec(if (r.boolean()) "rollback to s" else "release s");
                    m.db.exec("release s") catch {};
                },
                else => m.execf("update t set id = {d} where id = {d}", .{ k, r.uintLessThan(u32, 30) }) catch {},
            }
        }
        if (explicit) try m.db.exec(if (r.uintLessThan(u32, 4) == 0) "rollback" else "commit");
        if (!try m.tracker.verify(id)) return true;
        const floor = try m.int("select floor from _zova_ct_state", .{});
        if (floor != floor_before) enforced += 1;
        floor_before = floor;
        switch (r.uintLessThan(u32, 10)) {
            0 => {
                const head = m.drain(id, "c", null) catch |err| switch (err) {
                    error.Expired => blk: {
                        _ = try m.tracker.register(id, "c", .{}, 0);
                        break :blk @as(i64, -1);
                    },
                    else => return err,
                };
                if (head >= 0) try m.tracker.ack(id, "c", head, 0);
            },
            1 => _ = try m.tracker.maintain(id, 0),
            else => {},
        }
        if (!try m.tracker.verify(id)) return true;
        steps += 1;
    }
    // The run moved the floor many times, by budget and by acks.
    try testing.expect(enforced > 20);
    return false;
}

test "counters and summaries equal a recount through savepoints, failures and rollbacks" {
    for ([_]u64{ 1, 2, 3 }) |seed| try testing.expect(!try accountingRun(seed, .none, acc_mod.default_flush_bytes));
    // Every key flushed as it is buffered: flushes inside statements and
    // savepoints that are then undone.
    for ([_]u64{ 4, 5 }) |seed| try testing.expect(!try accountingRun(seed, .none, 1));
    try testing.expect(!try accountingRun(6, .none, 100));
}

test "delete-counter mutation: reclaimed rows stay counted" {
    try testing.expect(try accountingRun(1, .delete_counter, acc_mod.default_flush_bytes));
}

// ------------------------------------------------------------ enforcement

/// 40 one-key revisions under a budget of 45 keys, then one transaction of
/// 30 new keys: retained 70 needs 25 revisions crossed.
fn bigTransaction(mutation: capture_mod.Mutation) !struct { crossed: i64, behind: bool, log_rows: i64, expired: ?tracking.ExpiryReason } {
    var m = try Conn.memory("create table t(id integer primary key, v integer);");
    defer m.deinit();
    m.tracker.capture.mutation = mutation;
    const id = try m.tracker.track("t", .{ .keys = 45, .bytes = 1_000_000 });
    _ = try m.tracker.register(id, "slow", .{}, 0);
    for (0..40) |i| try m.execf("insert into t values ({d}, 0)", .{i});
    try testing.expectEqual(@as(i64, 0), try m.int("select floor from _zova_ct_state", .{}));
    try m.db.exec("begin");
    for (100..130) |i| try m.execf("insert into t values ({d}, 0)", .{i});
    try m.db.exec("commit");
    try m.verify(id);
    var st = try m.status(id);
    defer st.deinit(testing.allocator);
    return .{
        .crossed = st.floor,
        .behind = st.enforcement_behind,
        .log_rows = try m.int("select count(*) from _zova_ct_log_{d}", .{id}),
        .expired = try m.tracker.expiry(id, "slow"),
    };
}

test "enforcement crosses at most S summaries per transaction and deletes no log row" {
    const r = try bigTransaction(.none);
    // 30 tracked rows, each over budget, crossed S summaries in total.
    try testing.expectEqual(@as(i64, tracking.summary_steps), r.crossed);
    try testing.expect(r.behind);
    try testing.expectEqual(@as(i64, 70), r.log_rows);
    try testing.expectEqual(tracking.ExpiryReason.key_budget, r.expired.?);
}

test "unbounded mutation: one transaction crosses more than S summaries" {
    const r = try bigTransaction(.unbounded);
    try testing.expect(r.crossed > tracking.summary_steps);
}

test "the summary-step allowance is transaction-wide across ROLLBACK TO and failed statements" {
    var m = try Conn.memory("create table t(id integer primary key, v integer, u integer unique);");
    defer m.deinit();
    const id = try m.tracker.track("t", .{ .keys = 45, .bytes = 1_000_000 });
    for (0..40) |i| try m.execf("insert into t values ({d}, 0, null)", .{i});
    // Flush every key as it is buffered: steps are spent inside the
    // statements and savepoints that ROLLBACK TO and failures undo.
    m.tracker.acc.flush_bytes = 1;
    try m.db.exec("begin");
    // Spend 5 steps, then undo them.
    try m.db.exec("savepoint s");
    for (100..110) |i| try m.execf("insert into t values ({d}, 0, null)", .{i});
    try testing.expectEqual(@as(u32, tracking.summary_steps - 5), m.tracker.capture.remaining(.summary_steps));
    try m.db.exec("rollback to s; release s");
    try testing.expectEqual(@as(i64, 0), try m.int("select floor from _zova_ct_state", .{}));
    // A statement that crosses 2 more summaries (rows 46 and 47) and then
    // fails.
    try testing.expectError(error.Constraint, m.db.exec(
        "insert into t values (200, 0, null), (201, 0, null), (202, 0, null), (203, 0, null), (204, 0, null), (205, 0, null), (206, 0, 7), (207, 0, 7)",
    ));
    try testing.expectEqual(@as(i64, 0), try m.int("select floor from _zova_ct_state", .{}));
    try testing.expectEqual(@as(u32, tracking.summary_steps - 7), m.tracker.capture.remaining(.summary_steps));
    // 20 more keys: only the last step is left for them.
    for (300..320) |i| try m.execf("insert into t values ({d}, 0, null)", .{i});
    try testing.expectEqual(@as(u32, 0), m.tracker.capture.remaining(.summary_steps));
    try m.db.exec("commit");
    try testing.expectEqual(@as(i64, 1), try m.int("select floor from _zova_ct_state", .{}));
    // The next transaction has its own allowance.
    try m.db.exec("update t set v = 1 where id = 300");
    try testing.expectEqual(@as(i64, 1 + tracking.summary_steps), try m.int("select floor from _zova_ct_state", .{}));
    try m.verify(id);
}

test "physical pages cover the log, its index and the summaries" {
    var m = try Conn.memory("create table t(id integer primary key, v);");
    defer m.deinit();
    const id = try m.tracker.track("t", big);
    const empty = try m.tracker.physicalPages(id);
    try testing.expectEqual(@as(i64, 3), empty);
    try m.db.exec("begin");
    for (0..5000) |i| try m.execf("insert into t values ({d}, 0)", .{i});
    try m.db.exec("commit");
    try testing.expect(try m.tracker.physicalPages(id) > 20);
}

test "later transactions catch up, and a revision over budget alone is kept alone" {
    var m = try Conn.memory("create table t(id integer primary key, v integer);");
    defer m.deinit();
    const id = try m.tracker.track("t", .{ .keys = 45, .bytes = 1_000_000 });
    for (0..40) |i| try m.execf("insert into t values ({d}, 0)", .{i});
    try m.db.exec("begin");
    for (100..130) |i| try m.execf("insert into t values ({d}, 0)", .{i});
    try m.db.exec("commit");
    // Each one-row transaction crosses up to S more summaries.
    var behind = true;
    var commits: usize = 0;
    while (behind) : (commits += 1) {
        try m.execf("update t set v = v + 1 where id = {d}", .{100 + commits % 30});
        var st = try m.status(id);
        defer st.deinit(testing.allocator);
        behind = st.enforcement_behind;
        try testing.expect(commits < 10);
    }
    var st = try m.status(id);
    defer st.deinit(testing.allocator);
    try testing.expect(st.rows_retained <= 45);
    try testing.expect(!st.oversized_revision);

    // A consumer at the head; maintenance moves the floor to it.
    _ = try m.tracker.register(id, "c", .{}, 0);
    _ = try m.tracker.maintain(id, 0);
    // One transaction of 60 keys: over budget alone. Enforcement never
    // crosses the newest revision, so the consumer stays live.
    try m.db.exec("begin");
    for (200..260) |i| try m.execf("insert into t values ({d}, 0)", .{i});
    try m.db.exec("commit");
    var big_st = try m.status(id);
    defer big_st.deinit(testing.allocator);
    try testing.expect(big_st.oversized_revision);
    try testing.expect(!big_st.enforcement_behind);
    try testing.expectEqual(big_st.head - 1, big_st.floor);
    try testing.expectEqual(@as(i64, 60), big_st.rows_retained);
    try testing.expectEqual(@as(?tracking.ExpiryReason, null), try m.tracker.expiry(id, "c"));
    try m.verify(id);
}

test "a byte budget expires its consumers with byte_budget" {
    var m = try Conn.memory("create table t(k text primary key not null, v);");
    defer m.deinit();
    const id = try m.tracker.track("t", .{ .keys = 1000, .bytes = 300 });
    _ = try m.tracker.register(id, "c", .{}, 0);
    for (0..20) |i| try m.execf("insert into t values ('{d:0>20}', 0)", .{i});
    try testing.expectEqual(tracking.ExpiryReason.byte_budget, (try m.tracker.expiry(id, "c")).?);
    try testing.expectError(error.Expired, m.drain(id, "c", null));
    var st = try m.status(id);
    defer st.deinit(testing.allocator);
    try testing.expect(st.bytes_retained <= 300);
    try m.verify(id);
}

test "maintenance expires consumers past their lag limit or lease" {
    var m = try Conn.memory("create table t(id integer primary key, v);");
    defer m.deinit();
    const id = try m.tracker.track("t", big);
    _ = try m.tracker.register(id, "lagging", .{ .lag_limit = 3 }, 0);
    _ = try m.tracker.register(id, "leased", .{ .lease_ms = 1000 }, 0);
    _ = try m.tracker.register(id, "fine", .{}, 0);
    for (0..5) |i| try m.execf("insert into t values ({d}, 0)", .{i});
    // Commits never expire by lag or lease.
    try testing.expectEqual(@as(?tracking.ExpiryReason, null), try m.tracker.expiry(id, "lagging"));
    try m.tracker.ack(id, "leased", 5, 500);
    _ = try m.tracker.maintain(id, 1400);
    try testing.expectEqual(tracking.ExpiryReason.lag_limit, (try m.tracker.expiry(id, "lagging")).?);
    try testing.expectEqual(@as(?tracking.ExpiryReason, null), try m.tracker.expiry(id, "leased"));
    _ = try m.tracker.maintain(id, 1600);
    try testing.expectEqual(tracking.ExpiryReason.lease, (try m.tracker.expiry(id, "leased")).?);
    try testing.expectEqual(@as(?tracking.ExpiryReason, null), try m.tracker.expiry(id, "fine"));
    // The floor follows the live consumer; re-registering clears an expiry.
    try testing.expectEqual(@as(i64, 0), try m.int("select floor from _zova_ct_state", .{}));
    try testing.expectEqual(@as(i64, 5), try m.tracker.register(id, "lagging", .{ .lag_limit = 3 }, 2000));
    try m.verify(id);
}

fn floorPastConsumer(mutation: tracking.Mutation) !bool {
    var m = try Conn.memory("create table t(id integer primary key, v);");
    defer m.deinit();
    m.tracker.mutation = mutation;
    const id = try m.tracker.track("t", .{ .keys = 3, .bytes = 1_000_000 });
    _ = try m.tracker.register(id, "c", .{}, 0);
    for (0..6) |i| try m.execf("insert into t values ({d}, 0)", .{i});
    return !try m.tracker.verify(id);
}

test "a budget floor advance expires the consumers it passes" {
    try testing.expect(!try floorPastConsumer(.none));
}

test "consumer-expiry mutation: the floor passes a live consumer" {
    try testing.expect(try floorPastConsumer(.consumer_expiry));
}

// ----------------------------------------------------------- backpressure

test "backpressure refuses tracked writes only above a hard limit, with no change made" {
    var m = try Conn.memory(
        \\create table t(id integer primary key, v);
        \\create table plain(id integer primary key, v);
        \\create table src(id integer primary key);
        \\create trigger src_to_t after insert on src begin insert into t values (new.id + 100000, 0); end;
    );
    defer m.deinit();
    const id = try m.tracker.track("t", .{ .keys = 10, .bytes = 1_000_000 });
    // No consumer: acks never run, maintenance does. Each commit's floor
    // moves (budget 10) make rows reclaimable without deleting them.
    for (0..20) |i| try m.execf("insert into t values ({d}, 0)", .{i});
    var st = try m.status(id);
    try testing.expect(st.rows_reclaimable <= 10); // H_rec = 1 x 10
    st.deinit(testing.allocator);
    try m.verify(id);

    // Make reclamation slower than the floor: 2 rows per transaction
    // against 3 new keys.
    m.tracker.capture.allowance[1] = 2;
    var refused: usize = 0;
    var accepted: usize = 0;
    var i: usize = 20;
    while (i < 60) {
        const before = try m.int("select rows_reclaimable * 1000000 + rev from _zova_ct_state", .{});
        m.execf("insert into t values ({d}, 0), ({d}, 0), ({d}, 0)", .{ 3 * i, 3 * i + 1, 3 * i + 2 }) catch |err| {
            try testing.expectEqual(error.TrackingBackpressure, m.tracker.classify(err));
            // Refused only above H_rec, and nothing changed: not the rows,
            // not the cleanup.
            try testing.expect(@divTrunc(before, 1000000) > 10);
            try testing.expectEqual(before, try m.int("select rows_reclaimable * 1000000 + rev from _zova_ct_state", .{}));
            try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from t where id = {d}", .{3 * i}));
            // A write that reaches the table through a trigger: the
            // trigger's own table is unchanged too.
            try m.expectRefused(error.TrackingBackpressure, m.execf("insert into src values ({d})", .{i}));
            try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from src", .{}));
            try testing.expectEqual(before, try m.int("select rows_reclaimable * 1000000 + rev from _zova_ct_state", .{}));
            try m.verify(id);
            refused += 1;
            // Maintenance, in its own transaction, makes the progress.
            _ = try m.tracker.maintain(id, 0);
            continue;
        };
        accepted += 1;
        i += 1;
        try m.verify(id);
        // Retained ≤ H_ret + one transaction; reclaimable ≤ H_rec + one
        // advance.
        try testing.expect(try m.int("select rows_retained from _zova_ct_state", .{}) <= 2 * 10 + 3);
        try testing.expect(try m.int("select rows_reclaimable from _zova_ct_state", .{}) <= 10 + 3);
    }
    try testing.expect(refused > 0);
    var after = try m.status(id);
    defer after.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 2 * refused), after.refused);
    // Untracked tables are never refused.
    try m.db.exec("insert into plain values (1, 0)");
    m.tracker.capture.allowance[1] = tracking.reclaim_rows;
    while ((try m.tracker.maintain(id, 0)).more) {}
    try m.db.exec("insert into src values (1000)");
    try m.verify(id);
}

/// The tracking state of table `id` in one comparable string.
fn stateOf(m: *Conn, buf: []u8) ![]const u8 {
    var stmt = try m.db.prepare("select rev, floor, rows_retained, bytes_retained, rows_reclaimable, bytes_reclaimable, (select count(*) from _zova_ct_log_1) from _zova_ct_state");
    defer stmt.deinit();
    if (try stmt.step() != .row) return error.NoRow;
    var w: std.Io.Writer = .fixed(buf);
    for (0..7) |i| try w.print("{d} ", .{stmt.columnInt64(@intCast(i))});
    return w.buffered();
}

/// A table over H_rec: reclamation is off in the commit path, so floor
/// moves (budget 10, no consumer) only add reclaimable history.
fn overHardLimit(m: *Conn) !Id {
    const id = try m.tracker.track("t", .{ .keys = 10, .bytes = 1_000_000 });
    m.tracker.capture.allowance[1] = 0;
    for (0..100) |i| {
        m.execf("insert into t values ({d}, 0)", .{i}) catch |err| {
            try m.expectRefused(error.TrackingBackpressure, err);
            return id;
        };
    }
    return error.TestUnexpectedResult;
}

/// Whether writes stop over H_rec while retained history is within its
/// budget (the BEFORE trigger's gate covers the hard limits on their own).
fn refusedOverReclaimableLimit(mutation: acc_mod.Mutation) !bool {
    var m = try Conn.memory("create table t(id integer primary key, v);");
    defer m.deinit();
    m.tracker.acc.mutation = mutation;
    _ = overHardLimit(&m) catch |err| switch (err) {
        error.TestUnexpectedResult => return false,
        else => return err,
    };
    try testing.expect(try m.int("select rows_retained <= key_budget and rows_reclaimable > key_budget from _zova_ct_state", .{}) == 1);
    return true;
}

test "a table over the reclaimable hard limit alone refuses writes" {
    try testing.expect(try refusedOverReclaimableLimit(.none));
}

test "enforce-budget-only mutation: writes over the reclaimable hard limit alone are accepted" {
    try testing.expect(!try refusedOverReclaimableLimit(.enforce_budget_only));
}

test "a backpressure refusal undoes the refused statement only: explicit transactions, multi-row statements, savepoints" {
    var m = try Conn.memory(
        \\create table t(id integer primary key, v);
        \\create table plain(id integer primary key);
    );
    defer m.deinit();
    const id = try overHardLimit(&m);
    var before_buf: [256]u8 = undefined;
    const before = try stateOf(&m, &before_buf);
    var buf: [256]u8 = undefined;

    // An explicit transaction: the earlier statement stays, the refused
    // one changes nothing, the transaction stays open, and a retry in it
    // is refused too.
    try m.db.exec("begin; insert into plain values (1)");
    try m.expectRefused(error.TrackingBackpressure, m.db.exec("insert into t values (1000, 0), (1001, 0), (1002, 0)"));
    try testing.expect(c.sqlite3_get_autocommit(m.db.handle) == 0);
    try testing.expectEqualStrings(before, try stateOf(&m, &buf));
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from plain", .{}));
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from t where id >= 1000", .{}));
    try m.expectRefused(error.TrackingBackpressure, m.db.exec("update t set v = 1"));
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from t where v = 1", .{}));
    try m.db.exec("commit");
    try testing.expectEqualStrings(before, try stateOf(&m, &buf));
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from plain", .{}));

    // A savepoint stays open; releasing it keeps its other work.
    try m.db.exec("begin; savepoint s; insert into plain values (2)");
    try m.expectRefused(error.TrackingBackpressure, m.db.exec("delete from t"));
    try m.db.exec("release s; commit");
    try testing.expectEqualStrings(before, try stateOf(&m, &buf));
    try testing.expectEqual(@as(i64, 2), try m.int("select count(*) from plain", .{}));
    try m.verify(id);

    // Maintenance alone restores admission: no tracked write needed.
    m.tracker.capture.allowance[1] = tracking.reclaim_rows;
    var rounds: usize = 0;
    while ((try m.tracker.maintain(id, 0)).more) rounds += 1;
    try testing.expect(rounds < 10);
    try testing.expectEqual(@as(i64, 0), try m.int(
        \\select rows_retained > key_budget * retained_multiplier or bytes_retained > byte_budget * retained_multiplier
        \\  or rows_reclaimable > key_budget * reclaimable_multiplier or bytes_reclaimable > byte_budget * reclaimable_multiplier
        \\from _zova_ct_state
    , .{}));
    try m.db.exec("insert into t values (1000, 0), (1001, 0), (1002, 0)");
    try m.verify(id);
}

// ------------------------------------------------------ trigger guard (Q3)

fn lateTrigger(mutation: capture_mod.Mutation) !bool {
    var m = try Conn.memory("create table t(id integer primary key, v);");
    defer m.deinit();
    m.tracker.capture.mutation = mutation;
    const id = try m.tracker.track("t", big);
    _ = id;
    try m.db.exec("begin; insert into t values (1, 0)");
    // A newer user trigger fires before the capture triggers and can stop
    // them without undoing the row.
    try m.db.exec("create trigger hide after update on t begin select raise(ignore); end");
    const refused = blk: {
        m.db.exec("update t set v = 1 where id = 1") catch |err| {
            try testing.expectEqual(error.CaptureTriggers, m.tracker.classify(err));
            break :blk true;
        };
        break :blk false;
    };
    try m.db.exec("rollback");
    return refused;
}

test "a trigger created after the first tracked write of a transaction is refused at the next statement" {
    try testing.expect(try lateTrigger(.none));
}

test "revalidate mutation: the next statement runs under the new trigger" {
    try testing.expect(!try lateTrigger(.revalidate));
}

test "the guard re-checks prepared statements, TEMP triggers and writes through user triggers" {
    var m = try Conn.memory(
        \\create table t(id integer primary key, v);
        \\create table src(id integer primary key);
        \\create trigger src_to_t after insert on src begin insert into t values (new.id, 0); end;
    );
    defer m.deinit();
    const id = try m.tracker.track("t", big);
    var stmt = try m.db.prepare("insert into t values (?1, 0)");
    defer stmt.deinit();
    try stmt.bindInt64(1, 1);
    try stmt.expectDone();
    try stmt.reset();

    try m.db.exec("create temp trigger t_temp after insert on main.t begin select 1; end");
    try stmt.bindInt64(1, 2);
    try m.expectRefused(error.CaptureTriggers, stmt.expectDone());
    stmt.reset() catch {};
    try m.expectRefused(error.CaptureTriggers, m.db.exec("insert into src values (3)"));
    try m.db.exec("drop trigger temp.t_temp");
    try stmt.bindInt64(1, 2);
    try stmt.expectDone();
    try m.db.exec("insert into src values (3)");
    try testing.expectEqual(@as(i64, 3), try m.int("select count(*) from _zova_ct_log_{d}", .{id}));

    // A user trigger older than the capture triggers is fine.
    try m.db.exec("create trigger t_ok_now before delete on t begin select 1; end");
    try m.expectRefused(error.CaptureTriggers, m.db.exec("delete from t where id = 1"));
    try m.db.exec("drop trigger t_ok_now");
    try m.db.exec("delete from t where id = 1");
    try m.verify(id);
}

// --------------------------------------------------------------- lifecycle

test "rename keeps the history; a dropped column re-reads the key" {
    var m = try Conn.memory("create table t(a, k text primary key not null, v);");
    defer m.deinit();
    const id = try m.tracker.track("t", big);
    _ = try m.tracker.register(id, "c", .{}, 0);
    try m.db.exec("insert into t values (1, 'x', 0), (2, 'y', 0)");
    try m.db.exec("alter table t rename to t2");
    try m.db.exec("update t2 set v = 1 where k = 'x'");
    try m.db.exec("alter table t2 drop column a");
    // A REPLACE deletes 'y' through the preupdate hook: its key is read at
    // the key column's new index.
    try m.db.exec("create unique index t2_v on t2(v)");
    try m.db.exec("replace into t2 values ('z', 1)");
    var st = try m.status(id);
    defer st.deinit(testing.allocator);
    try testing.expectEqualStrings("t2", st.name.?);
    var keys: std.ArrayList([]u8) = .empty;
    defer {
        for (keys.items) |k| testing.allocator.free(k);
        keys.deinit(testing.allocator);
    }
    var stmt = try m.db.prepare("select k0 from _zova_ct_log_1 where rev = (select rev from _zova_ct_state) order by k0");
    defer stmt.deinit();
    while (try stmt.step() == .row) try keys.append(testing.allocator, try testing.allocator.dupe(u8, stmt.columnText(0)));
    try testing.expectEqual(@as(usize, 2), keys.items.len);
    try testing.expectEqualStrings("x", keys.items[0]);
    try testing.expectEqualStrings("z", keys.items[1]);
    try m.verify(id);
}

test "a dropped table orphans its history until untrack, and a new table of its name is not tracked" {
    var m = try Conn.memory("create table t(id integer primary key, v);");
    defer m.deinit();
    const id = try m.tracker.track("t", big);
    _ = try m.tracker.register(id, "c", .{}, 0);
    try m.db.exec("insert into t values (1, 0)");
    try m.db.exec("drop table t");
    try m.db.exec("create table t(id integer primary key, v); insert into t values (5, 0)");
    var st = try m.status(id);
    try testing.expectEqual(@as(?[]u8, null), st.name);
    st.deinit(testing.allocator);
    try testing.expectError(error.Orphaned, m.drain(id, "c", null));
    try testing.expectError(error.Orphaned, m.tracker.register(id, "d", .{}, 0));
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_ct_log_{d}", .{id}));
    try testing.expect(try tracking.validateSchema(m.db));
    try m.tracker.untrack(id);
    try testing.expect(try tracking.validateSchema(m.db));
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from sqlite_schema where name like '\\_zova\\_ct\\_%' escape '\\' and name not in ('_zova_ct_state', '_zova_ct_consumers')", .{}));
    // Tracking it again gives a new id.
    const again = try m.tracker.track("t", big);
    try testing.expect(again != id);
    try m.db.exec("update t set v = 1");
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_ct_log_{d}", .{again}));
}

test "connections without an attached tracker refuse tracked writes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&path_buffer, tmp.sub_path[0..], "t.db");
    var first = try sqlite.Database.open(path);
    defer first.deinit();
    try first.exec("pragma journal_mode = wal; create table t(id integer primary key, v); create table u(id integer primary key)");
    const tracker = try Tracker.attach(testing.allocator, &first, .own);
    const id = try tracker.track("t", big);
    try first.exec("insert into t values (1, 0)");
    tracker.deinit();
    // Detached: the functions stay registered and refuse.
    try testing.expectError(error.SqliteError, first.exec("insert into t values (2, 0)"));

    // Reopened without a tracker: the capture triggers do not compile.
    var second = try sqlite.Database.open(path);
    defer second.deinit();
    try testing.expectError(error.SqliteError, second.exec("insert into t values (2, 0)"));
    try second.exec("insert into u values (1)");
    // A bare capture that has not loaded the table refuses too.
    const bare = try Capture.attach(testing.allocator, &second, .own);
    try testing.expectError(error.SqliteError, second.exec("insert into t values (2, 0)"));
    bare.deinit();

    // An attach that fails part way leaves writes refused.
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 3 });
    try testing.expectError(error.OutOfMemory, Tracker.attach(failing.allocator(), &second, .own));
    try testing.expectError(error.SqliteError, second.exec("insert into t values (2, 0)"));

    // Attached again, the table is loaded and its history continues.
    const reopened = try Tracker.attach(testing.allocator, &second, .own);
    defer reopened.deinit();
    try second.exec("insert into t values (2, 0)");
    try testing.expect(try reopened.verify(id));
    var stmt = try second.prepare("select rev from _zova_ct_state");
    defer stmt.deinit();
    _ = try stmt.step();
    try testing.expectEqual(@as(i64, 2), stmt.columnInt64(0));
}

const Capture = capture_mod.Capture;

/// Handle `b` attached its tracker before handle `a` tracked the tables
/// `b` then writes: `b` adopts each new tracked table (and a table tracked
/// again under a new id) at its next write, and logs it.
/// Handle b, open before each tracking change handle a makes, writes through
/// its own tracker (attached at open, #413): a statement it prepared before
/// the table was tracked, a second table, a rename, and an untrack and track
/// (a new id).
fn adoption(protocol: zova.Database.CommitProtocol, name: []const u8, mutation: capture_mod.Mutation) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&path_buffer, tmp.sub_path[0..], name);
    var a = try zova.Database.createWithOptions(path, .{ .commit_protocol = protocol });
    defer a.deinit();
    try a.exec("create table t(id integer primary key, v); create table u(id integer primary key, v)");
    var b = try zova.Database.open(path);
    defer b.deinit();
    b.tracker.?.capture.mutation = mutation;
    var insert = try b.sqlite_db.prepare("insert into t values (?1, 0)");
    defer insert.deinit();

    // A table tracked after b opened, written by a statement b prepared
    // before.
    try a.trackTable("t", big);
    const t1 = try a.tracker.?.idOf("t");
    try insert.bindInt64(1, 1);
    try insert.expectDone();
    try insert.reset();
    try testing.expect(try a.tracker.?.verify(t1));
    try expectLogRows(&a, t1, 1);

    // A second table, after b loaded the first.
    try a.trackTable("u", big);
    const u = try a.tracker.?.idOf("u");
    try b.exec("insert into u values (1, 0); insert into t values (2, 0)");
    try testing.expect(try a.tracker.?.verify(u));
    try expectLogRows(&a, u, 1);
    try expectLogRows(&a, t1, 2);

    // Renamed: the same id, still logged.
    try a.exec("alter table t rename to t_renamed");
    try insert.bindInt64(1, 3);
    try testing.expectError(error.SqliteError, insert.expectDone());
    _ = insert.reset() catch {};
    try b.exec("insert into t_renamed values (3, 0)");
    try testing.expectEqual(t1, try a.tracker.?.idOf("t_renamed"));
    try expectLogRows(&a, t1, 3);

    // A column added: b's next write sees the new schema.
    try a.exec("alter table t_renamed add column w");
    // Named columns: an unknown column makes SQLite check the schema
    // cookie, where a value count mismatch is reported from the cached
    // schema (a stale-schema rule of SQLite's, tracking or not).
    try b.exec("insert into t_renamed(id, v, w) values (5, 0, 0)");
    try expectLogRows(&a, t1, 4);

    // Untracked and tracked again: a new id that b has not loaded.
    try a.untrackTable("t_renamed");
    try a.trackTable("t_renamed", big);
    const t2 = try a.tracker.?.idOf("t_renamed");
    try testing.expect(t2 != t1);
    try b.exec("insert into t_renamed(id, v) values (4, 0)");
    try testing.expect(try a.tracker.?.verify(t2));
    try expectLogRows(&a, t2, 1);
}

fn expectLogRows(db: *zova.Database, id: Id, expected: i64) !void {
    var buf: [64]u8 = undefined;
    var stmt = try db.sqlite_db.prepare(try std.fmt.bufPrintSentinel(&buf, "select count(*) from _zova_ct_log_{d}", .{id}, 0));
    defer stmt.deinit();
    _ = try stmt.step();
    try testing.expectEqual(expected, stmt.columnInt64(0));
}

test "a handle open before a table was tracked adopts it at its next write" {
    try adoption(.plain_wal, "adopt-plain.zova", .none);
    if (cwal_set.available) try adoption(.cwal, "adopt-cwal.zova", .none);
}

test "no-adopt mutation: a handle open before tracking refuses the write" {
    try testing.expectError(error.SqliteError, adoption(.plain_wal, "adopt-mutated.zova", .no_adopt));
}

test "a commit-protocol switch attaches the reopened handle's tracker with the new hooks" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&path_buffer, tmp.sub_path[0..], "switch.zova");
    var db = try zova.Database.createWithOptions(path, .{ .commit_protocol = .plain_wal });
    defer db.deinit();
    try db.exec("create table t(id integer primary key, v)");
    try db.trackTable("t", big);
    try db.exec("insert into t values (1, 0)");
    try testing.expect(std.meta.activeTag(db.tracker.?.capture.hooks) == .own);
    try db.setCommitProtocol(.cwal);
    try testing.expect(std.meta.activeTag(db.tracker.?.capture.hooks) == .cwal);
    try db.exec("insert into t values (2, 0)");
    try db.setCommitProtocol(.plain_wal);
    try testing.expect(std.meta.activeTag(db.tracker.?.capture.hooks) == .own);
    try db.exec("insert into t values (3, 0)");
    var st = try db.trackingStatus(testing.allocator, "t", .{});
    defer st.deinit(testing.allocator);
    try testing.expectEqual(@as(i64, 3), st.head);
    try testing.expect(try db.tracker.?.verify(st.id));
}

test "backup copies the history and the copy keeps tracking" {
    var m = try Conn.memory("create table t(id integer primary key, v);");
    defer m.deinit();
    const id = try m.tracker.track("t", big);
    _ = try m.tracker.register(id, "c", .{}, 0);
    try m.db.exec("insert into t values (1, 0), (2, 0)");
    var copy = try sqlite.Database.open(":memory:");
    defer copy.deinit();
    const backup = c.sqlite3_backup_init(copy.handle, "main", m.db.handle, "main") orelse return error.Backup;
    try testing.expectEqual(c.SQLITE_DONE, c.sqlite3_backup_step(backup, -1));
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_backup_finish(backup));
    const tracker = try Tracker.attach(testing.allocator, &copy, .own);
    defer tracker.deinit();
    try testing.expect(try tracking.validateSchema(&copy));
    try copy.exec("insert into t values (3, 0)");
    try testing.expect(try tracker.verify(id));
    var stmt = try copy.prepare("select count(*) from _zova_ct_log_1");
    defer stmt.deinit();
    _ = try stmt.step();
    try testing.expectEqual(@as(i64, 3), stmt.columnInt64(0));
}

test "reset discards the history and consumers must register again" {
    var m = try Conn.memory("create table t(id integer primary key, v);");
    defer m.deinit();
    const id = try m.tracker.track("t", big);
    _ = try m.tracker.register(id, "c", .{}, 0);
    try m.db.exec("insert into t values (1, 0), (2, 0)");
    try m.tracker.reset(id);
    try testing.expectError(error.IncarnationChanged, m.drain(id, "c", null));
    try m.verify(id);
    while ((try m.tracker.maintain(id, 0)).more) {}
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from _zova_ct_log_{d}", .{id}));
    try testing.expectEqual(@as(i64, 1), try m.tracker.register(id, "c", .{}, 0));
    try m.verify(id);
}

// -------------------------------------------------------------- validation

test "format-16 validation of the tracking objects" {
    var m = try Conn.memory("create table t(id integer primary key, v); create table u(id integer primary key, v);");
    defer m.deinit();
    try testing.expect(try tracking.validateSchema(m.db));
    const id = try m.tracker.track("t", big);
    _ = try m.tracker.track("u", big);
    _ = try m.tracker.register(id, "c", .{}, 0);
    try testing.expect(try tracking.validateSchema(m.db));

    const breaks = [_][:0]const u8{
        "drop table _zova_ct_rev_1",
        "drop trigger _zova_ct_1_e",
        "drop index _zova_ct_log_1_rev",
        "drop table _zova_ct_acc_1",
        "drop table _zova_ct_acc_1; create table _zova_ct_acc_1(k0)",
        "create table _zova_ct_log_9(k0 integer primary key)",
        "insert into _zova_ct_consumers values (9, 'x', 0, 0, null, 0, 0, 0, 0)",
        "update _zova_ct_state set floor = rev + 1 where id = 1",
        "delete from _zova_ct_state where id = 2",
        "alter table _zova_ct_consumers add column extra integer",
    };
    for (breaks) |sql| {
        try m.db.exec("savepoint v");
        try m.db.exec("pragma writable_schema = off");
        m.db.exec(sql) catch |err| {
            std.debug.print("{s}: {s}\n", .{ sql, m.db.errorMessage() });
            return err;
        };
        if (try tracking.validateSchema(m.db)) {
            std.debug.print("not detected: {s}\n", .{sql});
            return error.TestUnexpectedResult;
        }
        try m.db.exec("rollback to v; release v");
    }
    try testing.expect(try tracking.validateSchema(m.db));
}

test "a Zova database with tracking reopens valid, and broken tracking is not a Zova database" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&path_buffer, tmp.sub_path[0..], "v.zova");
    {
        var db = try zova.Database.create(path);
        defer db.deinit();
        try db.exec("create table t(id integer primary key, v)");
        var conn = try Conn.onZova(&db);
        defer conn.tracker.deinit();
        _ = try conn.tracker.track("t", big);
    }
    {
        var db = try zova.Database.open(path);
        defer db.deinit();
        try db.exec("drop table _zova_ct_rev_1");
    }
    try testing.expectError(error.NotZovaDatabase, zova.Database.open(path));
}

// ------------------------------------------------------------------ oracle

const Table = struct { t: workload.Tracked, main_keys: []const []const u8 };

/// The capture workload's schema with tk's text key NOT NULL: a nullable
/// non-integer key of a rowid table is not trackable.
const oracle_schema: [:0]const u8 = blk: {
    @setEvalBranchQuota(100_000);
    const old = "create table tk(t text primary key,";
    const i = std.mem.indexOf(u8, workload.schema_sql, old).?;
    break :blk workload.schema_sql[0..i] ++ "create table tk(t text primary key not null," ++ workload.schema_sql[i + old.len ..];
};

const oracle_tables = blk: {
    var list: [workload.tracked.len]Table = undefined;
    for (workload.tracked, 0..) |t, i| {
        list[i] = .{ .t = t, .main_keys = if (std.mem.eql(u8, t.name, "r")) &.{"rowid"} else t.keys };
    }
    break :blk list;
};

/// A consumer keeping a mirror of every tracked table on its connection.
const Mirror = struct {
    conn: *Conn,
    name: []const u8,
    ids: []const Id,
    reinits: u64 = 0,
    checks: u64 = 0,
    mismatches: i64 = 0,

    /// Register (again) and copy every table, in one snapshot: register's
    /// head, as no write runs between them on this thread.
    fn register(mi: *Mirror) !void {
        for (oracle_tables, mi.ids) |t, id| {
            _ = try mi.conn.tracker.register(id, mi.name, .{}, 0);
            try mi.conn.execf("drop table if exists temp.m_{s}_{s}", .{ mi.name, t.t.name });
            try mi.conn.execf("create table temp.m_{s}_{s} as select {s} from main.{s}", .{ mi.name, t.t.name, t.t.rows, t.t.name });
        }
    }

    /// Catch up on every table in one read transaction, check the mirrors,
    /// then ack (when `ack`; ack and register write).
    fn step(mi: *Mirror, page_limit: u32, ack: bool) !void {
        var heads: [oracle_tables.len]i64 = undefined;
        mi.catchUp(page_limit, &heads) catch |err| switch (err) {
            error.Expired, error.IncarnationChanged => {
                mi.conn.db.rollback() catch {};
                if (!ack) return;
                mi.reinits += 1;
                return mi.register();
            },
            else => return err,
        };
        if (!ack) return;
        for (mi.ids, heads) |id, head| mi.conn.tracker.ack(id, mi.name, head, 0) catch |err| switch (err) {
            error.Expired => {},
            else => return err,
        };
    }

    fn catchUp(mi: *Mirror, page_limit: u32, heads: []i64) !void {
        const conn = mi.conn;
        try conn.db.begin();
        errdefer conn.db.rollback() catch {};
        for (oracle_tables, mi.ids, 0..) |t, id, ti| {
            var buf: [512]u8 = undefined;
            var del = try conn.db.prepare(try mirrorSql(&buf, "delete from temp.m_{s}_{s} where {s}", mi.name, t, t.t.keys));
            defer del.deinit();
            var ins = try conn.db.prepare(try insertSql(&buf, mi.name, t));
            defer ins.deinit();
            var cursor: ?tracking.Cursor = null;
            defer if (cursor) |*cur| cur.deinit();
            while (true) {
                var p = try conn.tracker.page(id, mi.name, if (cursor) |*cur| cur else null, page_limit);
                defer p.deinit();
                heads[ti] = p.head;
                var n: usize = 0;
                while (try p.next()) {
                    n += 1;
                    {
                        const held = p.hold();
                        defer held.leave();
                        for (0..p.key_len) |i| {
                            _ = c.sqlite3_bind_value(del.handle, @intCast(i + 1), p.key(i));
                            _ = c.sqlite3_bind_value(ins.handle, @intCast(i + 1), p.key(i));
                        }
                    }
                    try del.expectDone();
                    try del.reset();
                    try ins.expectDone();
                    try ins.reset();
                    if (cursor) |*cur| cur.deinit();
                    cursor = try p.cursor();
                }
                if (n < page_limit) break;
            }
            const n = t.t.name;
            mi.mismatches += try conn.int(
                "select (select count(*) from (select {s} from main.{s} except select * from temp.m_{s}_{s}))" ++
                    " + (select count(*) from (select * from temp.m_{s}_{s} except select {s} from main.{s}))",
                .{ t.t.rows, n, mi.name, n, mi.name, n, t.t.rows, n },
            );
            mi.checks += 1;
        }
        try conn.db.commit();
    }

    fn mirrorSql(buf: []u8, comptime fmt: []const u8, name: []const u8, t: Table, keys: []const []const u8) ![:0]const u8 {
        var where_buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&where_buf);
        for (keys, 1..) |k, i| try w.print("{s}{s} is ?{d}", .{ if (i == 1) "" else " and ", k, i });
        return std.fmt.bufPrintSentinel(buf, fmt, .{ name, t.t.name, w.buffered() }, 0);
    }

    fn insertSql(buf: []u8, name: []const u8, t: Table) ![:0]const u8 {
        var where_buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&where_buf);
        for (t.main_keys, 1..) |k, i| try w.print("{s}{s} is ?{d}", .{ if (i == 1) "" else " and ", k, i });
        return std.fmt.bufPrintSentinel(buf, "insert into temp.m_{s}_{s} select {s} from main.{s} where {s}", .{ name, t.t.name, t.t.rows, t.t.name, w.buffered() }, 0);
    }
};

const OracleResult = struct { statements: u64 = 0, failed: u64 = 0, conflicts: u64 = 0, checks: u64 = 0, mismatches: i64 = 0, reinits: u64 = 0 };

/// Writers run the capture workload in random transactions with random
/// savepoints (interleaved on two handles under CWAL); two consumers on
/// another connection keep mirrors. `flush_bytes` sets the writers' key
/// buffer flush threshold (1: every key flushes as it is buffered).
fn oracle(backing: enum { memory, cwal }, seed: u64, rounds: usize, budgets: tracking.Budgets, flush_bytes: usize) !OracleResult {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var zdbs: [3]zova.Database = undefined;
    var conns: [3]Conn = undefined;
    var opened: usize = 0;
    defer for (0..opened) |i| {
        conns[i].deinit();
        if (backing == .cwal) zdbs[i].deinit();
    };
    switch (backing) {
        .memory => {
            conns[0] = try Conn.memory(oracle_schema);
            opened = 1;
        },
        .cwal => {
            const path = try test_support.testingDbPath(&path_buffer, tmp.sub_path[0..], "oracle.zova");
            zdbs[0] = try zova.Database.createWithOptions(path, .{ .commit_protocol = .cwal });
            zdbs[0].exec(oracle_schema) catch |err| {
                zdbs[0].deinit();
                return err;
            };
            conns[0] = Conn.onZova(&zdbs[0]) catch |err| {
                zdbs[0].deinit();
                return err;
            };
            opened = 1;
        },
    }
    var ids: [oracle_tables.len]Id = undefined;
    for (oracle_tables, &ids) |t, *id| id.* = try conns[0].tracker.track(t.t.name, budgets);
    if (backing == .cwal) {
        // Two more handles; attach loads the tracked tables.
        const path = try test_support.testingDbPath(&path_buffer, tmp.sub_path[0..], "oracle.zova");
        for (1..3) |i| {
            zdbs[i] = try zova.Database.open(path);
            conns[i] = Conn.onZova(&zdbs[i]) catch |err| {
                zdbs[i].deinit();
                return err;
            };
            opened += 1;
        }
    }
    for (conns[0..opened]) |*conn| conn.tracker.acc.flush_bytes = flush_bytes;
    try conns[0].db.exec(workload.base_rows);

    const reader = &conns[if (backing == .cwal) 2 else 0];
    var mirrors = [_]Mirror{ .{ .conn = reader, .name = "c1", .ids = &ids }, .{ .conn = reader, .name = "c2", .ids = &ids } };
    for (&mirrors) |*mi| try mi.register();

    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var result: OracleResult = .{};
    var buf: [512]u8 = undefined;
    const writers: usize = if (backing == .cwal) 2 else 1;
    for (0..rounds) |_| {
        // One writer's transaction (writers of one member serialize); under
        // CWAL the reader catches up, without acking, while it is open.
        const w = r.uintLessThan(usize, writers);
        var open: [2]bool = .{ false, false };
        var depth: u32 = 0;
        if (r.uintLessThan(u32, 4) != 0) {
            try conns[w].db.begin();
            open[w] = true;
        }
        for (0..1 + r.uintLessThan(usize, 10)) |_| {
            if (backing == .cwal and r.uintLessThan(u32, 6) == 0) try mirrors[r.uintLessThan(usize, mirrors.len)].step(1 + r.uintLessThan(u32, 8), false);
            if (open[w] and r.uintLessThan(u32, 4) == 0) {
                const sp = r.uintLessThan(u32, 3);
                if (sp == 0 or depth == 0) {
                    try conns[w].execf("savepoint s{d}", .{depth});
                    depth += 1;
                } else {
                    const level = r.uintLessThan(u32, depth);
                    try conns[w].execf("{s} s{d}", .{ if (sp == 1) "release" else "rollback to", level });
                    depth = if (sp == 1) level else level + 1;
                }
            }
            const op = try workload.randomOp(r, &buf);
            result.statements += 1;
            conns[w].db.exec(op) catch |err| {
                result.failed += 1;
                if (err == error.Conflict) {
                    // The transaction is over; the caller rolls back.
                    result.conflicts += 1;
                    conns[w].db.rollback() catch {};
                    open[w] = false;
                }
            };
            if (open[w] and c.sqlite3_get_autocommit(conns[w].db.handle) != 0) {
                open[w] = false;
                depth = 0;
            }
        }
        if (open[w]) {
            const end = if (r.uintLessThan(u32, 5) == 0) "rollback" else "commit";
            conns[w].db.exec(end) catch |err| {
                if (err == error.Conflict) result.conflicts += 1;
                conns[w].db.rollback() catch {};
            };
        }
        for (ids) |id| try testing.expect(try conns[0].tracker.verify(id));
        const mi = &mirrors[r.uintLessThan(usize, mirrors.len)];
        try mi.step(1 + r.uintLessThan(u32, 8), true);
        if (r.uintLessThan(u32, 8) == 0) for (ids) |id| {
            _ = try conns[0].tracker.maintain(id, 0);
        };
    }
    for (&mirrors) |*mi| {
        try mi.step(5, true);
        result.checks += mi.checks;
        result.mismatches += mi.mismatches;
        result.reinits += mi.reinits;
    }
    return result;
}

test "snapshot oracle: consumers' mirrors equal the tables at every catch-up" {
    for ([_]u64{ 1, 2 }) |seed| {
        const result = try oracle(.memory, seed, 400, big, acc_mod.default_flush_bytes);
        if (result.mismatches != 0) std.debug.print("seed {d}: {any}\n", .{ seed, result });
        try testing.expectEqual(@as(i64, 0), result.mismatches);
        try testing.expect(result.checks > 1000);
        try testing.expect(result.failed > 50);
        try testing.expectEqual(@as(u64, 0), result.reinits);
    }
}

test "snapshot oracle under small budgets: expired consumers reinitialize, live ones miss nothing" {
    const result = try oracle(.memory, 3, 400, .{ .keys = 3, .bytes = 100_000 }, acc_mod.default_flush_bytes);
    if (result.mismatches != 0) std.debug.print("{any}\n", .{result});
    try testing.expectEqual(@as(i64, 0), result.mismatches);
    try testing.expect(result.reinits > 0);
}

test "under CWAL, snapshot oracle with two interleaved writers" {
    if (!cwal_set.available) return error.SkipZigTest;
    const result = try oracle(.cwal, 4, 300, big, acc_mod.default_flush_bytes);
    if (result.mismatches != 0) std.debug.print("{any}\n", .{result});
    try testing.expectEqual(@as(i64, 0), result.mismatches);
    try testing.expect(result.checks > 500);
}

test "snapshot oracle with every key flushed as it is buffered, through savepoints and failed statements" {
    for ([_]u64{ 5, 6 }) |seed| {
        const result = try oracle(.memory, seed, 400, big, 1);
        if (result.mismatches != 0) std.debug.print("seed {d}: {any}\n", .{ seed, result });
        try testing.expectEqual(@as(i64, 0), result.mismatches);
        try testing.expect(result.failed > 50);
    }
    const small = try oracle(.memory, 7, 400, .{ .keys = 3, .bytes = 100_000 }, 1);
    try testing.expectEqual(@as(i64, 0), small.mismatches);
}

test "under CWAL, snapshot oracle with two writers flushing every key" {
    if (!cwal_set.available) return error.SkipZigTest;
    const result = try oracle(.cwal, 8, 300, big, 1);
    if (result.mismatches != 0) std.debug.print("{any}\n", .{result});
    try testing.expectEqual(@as(i64, 0), result.mismatches);
}
