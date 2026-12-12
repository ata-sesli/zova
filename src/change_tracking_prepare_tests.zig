//! Change capture and tracking with CWAL prepared transactions (#404,
//! #408): a prepare allocates its revision like any writer, and the hold on
//! main keeps every other writer of the tracking state out until it is
//! resolved, so it can never put entries behind an acknowledged cursor.
//!
//! Each test runs on a CWAL set of main and a vector store: table `t` in
//! main is tracked; the vector store gives an unrelated member to commit
//! to while main is held. Prepares go through the CWAL connection, which
//! stays internal until P6 (#401).

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const test_support = @import("zova_test_support.zig");
const tracking = @import("change_tracking.zig");

const testing = std.testing;
const Database = zova.Database;
const Tracker = tracking.Tracker;
const Id = tracking.Id;
const Xid = [16]u8;

const budgets: tracking.Budgets = .{ .keys = 1_000_000, .bytes = 1_000_000_000 };

const Set = struct {
    tmp: testing.TmpDir,
    buffers: [2][std.fs.max_path_bytes]u8 = undefined,
    main: [:0]const u8 = undefined,

    /// In place. Main with `t` tracked (consumer `c` registered) and
    /// `plain`, bound to a vector store with collection `v`; CWAL; closed.
    fn init(set: *Set) !Id {
        return set.initWith(false);
    }

    /// `init`; with `composite`, also `w` (a NOCASE composite key, tracked
    /// under a 3-key budget, consumer `c`).
    fn initWith(set: *Set, composite: bool) !Id {
        set.* = .{ .tmp = testing.tmpDir(.{}) };
        errdefer set.tmp.cleanup();
        set.main = try test_support.testingDbPath(&set.buffers[0], set.tmp.sub_path[0..], "main.zova");
        const vectors = try test_support.testingDbPath(&set.buffers[1], set.tmp.sub_path[0..], "vectors.zova");
        try zova.createVectorStore(vectors);
        {
            var db = try test_support.testingCreatePlain(set.main);
            defer db.deinit();
            try db.bindVectorStore(vectors);
            _ = try test_support.testingUseWal(&db);
            try db.exec("create table t(id integer primary key, v); create table plain(id integer primary key)");
            if (composite) try db.exec("create table w(a text collate nocase, b integer, v, primary key(a, b)) without rowid");
            try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        }
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.setCommitProtocol(.cwal);
        const tracker = try Tracker.attachDatabase(testing.allocator, &db);
        defer tracker.deinit();
        const id = try tracker.track("t", budgets);
        _ = try tracker.register(id, "c", .{}, 0);
        if (composite) {
            const w = try tracker.track("w", .{ .keys = 3, .bytes = 1_000_000 });
            _ = try tracker.register(w, "c", .{}, 0);
            return w;
        }
        return id;
    }

    fn deinit(set: *Set) void {
        set.tmp.cleanup();
    }
};

/// A handle on the set with its tracker.
const Handle = struct {
    db: Database,
    tracker: *Tracker,

    fn open(set: *const Set) !*Handle {
        const h = try testing.allocator.create(Handle);
        errdefer testing.allocator.destroy(h);
        h.db = try Database.open(set.main);
        errdefer h.db.deinit();
        h.tracker = try Tracker.attachDatabase(testing.allocator, &h.db);
        return h;
    }

    fn close(h: *Handle) void {
        h.tracker.deinit();
        h.db.deinit();
        testing.allocator.destroy(h);
    }

    fn int(h: *Handle, sql: [:0]const u8) !i64 {
        return test_support.testingCount(&h.db, sql);
    }

    /// Prepare `xid`: one tracked row `key` and one row of `plain`.
    fn prepare(h: *Handle, xid: Xid, key: i64) !void {
        const conn = h.db.cwal_conn.?;
        try conn.beginDeclared(1, 1);
        var buf: [96]u8 = undefined;
        try conn.exec(try std.fmt.bufPrintSentinel(&buf, "insert into main.t values ({d}, 'p')", .{key}, 0));
        try conn.exec(try std.fmt.bufPrintSentinel(&buf, "insert into main.plain values ({d})", .{key}, 0));
        try conn.prepare(xid);
    }

    fn resolve(h: *Handle, xid: Xid, commit_it: bool) !cwal_set.Conn.Resolution {
        return h.db.cwal_conn.?.resolveOutcome(xid, commit_it);
    }

    /// The keys after consumer `c`'s position, in page order, and the
    /// snapshot's head.
    fn drain(h: *Handle, id: Id, keys: *std.ArrayList(i64)) !i64 {
        keys.clearRetainingCapacity();
        try h.db.begin();
        defer h.db.commit() catch {};
        var cursor: ?tracking.Cursor = null;
        defer if (cursor) |*cur| cur.deinit();
        while (true) {
            var p = try h.tracker.page(id, "c", if (cursor) |*cur| cur else null, 4);
            defer p.deinit();
            var n: usize = 0;
            while (try p.next()) {
                n += 1;
                try keys.append(testing.allocator, @import("sqlite.zig").c.sqlite3_value_int64(p.key(0)));
                if (cursor) |*cur| cur.deinit();
                cursor = try p.cursor();
            }
            if (n < 4) return p.head;
        }
    }

    fn verify(h: *Handle, id: Id) !void {
        try testing.expect(try h.tracker.verify(id));
    }

    fn pos(h: *Handle, id: Id) !i64 {
        var buf: [128]u8 = undefined;
        return h.int(try std.fmt.bufPrintSentinel(&buf, "select pos from _zova_ct_consumers where id = {d} and name = 'c'", .{id}, 0));
    }
};

fn xidOf(n: u8) Xid {
    var x: Xid = @splat(0x5c);
    x[15] = n;
    return x;
}

/// Writes that other handles try while `xid` holds main: every write of
/// main (tracked, untracked, an acknowledgement, maintenance) is refused
/// with Busy and changes nothing; a commit to the vector store succeeds.
fn expectHeld(b: *Handle, id: Id, head: i64) !void {
    try testing.expectError(error.Busy, b.db.exec("insert into t values (1000, 'b')"));
    try testing.expectError(error.Busy, b.db.exec("insert into plain values (1000)"));
    try testing.expectError(error.Busy, b.tracker.ack(id, "c", head, 0));
    try testing.expectError(error.Busy, b.tracker.maintain(id, 0));
    try b.db.putVector("v", "intervening", .{ .f32 = &.{ 1, 2 } });
    // The prepare is invisible: the head and the log are unchanged.
    var keys: std.ArrayList(i64) = .empty;
    defer keys.deinit(testing.allocator);
    try testing.expectEqual(head, try b.drain(id, &keys));
    try testing.expectEqual(@as(i64, 0), try b.int("select count(*) from t where v = 'p'"));
    try b.verify(id);
}

test "a prepared commit publishes its revision after every acknowledged position" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    const id = try set.init();
    defer set.deinit();
    const a = try Handle.open(&set);
    defer a.close();
    const b = try Handle.open(&set);
    defer b.close();

    try b.db.exec("insert into t values (1, 'x'), (2, 'x')");
    var keys: std.ArrayList(i64) = .empty;
    defer keys.deinit(testing.allocator);
    const acked = try b.drain(id, &keys);
    try testing.expectEqualSlices(i64, &.{ 1, 2 }, keys.items);
    try b.tracker.ack(id, "c", acked, 0);

    const xid = xidOf(1);
    try a.prepare(xid, 3);
    try expectHeld(b, id, acked);
    try testing.expectEqual(acked, try b.pos(id));

    // A retried resolution returns the recorded outcome; the opposite
    // decision changes nothing.
    try testing.expectEqual(cwal_set.Conn.Outcome.committed, (try b.resolve(xid, true)).outcome);
    try testing.expectEqual(cwal_set.Conn.Outcome.committed, (try b.resolve(xid, true)).outcome);
    try testing.expectEqual(cwal_set.Conn.Outcome.committed, (try a.resolve(xid, false)).outcome);

    // The prepare's revision is the next after the acknowledged head.
    try testing.expectEqual(acked + 1, try b.drain(id, &keys));
    try testing.expectEqualSlices(i64, &.{3}, keys.items);
    try testing.expectError(error.InvalidArgument, b.tracker.ack(id, "c", acked + 2, 0));
    try b.tracker.ack(id, "c", acked + 1, 0);
    try b.verify(id);
    try a.verify(id);

    // Both handles write on; revisions continue.
    try a.db.exec("insert into t values (4, 'a')");
    try b.db.exec("update t set v = 'b' where id = 1");
    try testing.expectEqual(acked + 3, try a.drain(id, &keys));
    try testing.expectEqualSlices(i64, &.{ 4, 1 }, keys.items);
    try a.verify(id);
}

test "a prepared abort leaves no revision, and the next writer takes it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    const id = try set.init();
    defer set.deinit();
    const a = try Handle.open(&set);
    defer a.close();
    const b = try Handle.open(&set);
    defer b.close();

    try b.db.exec("insert into t values (1, 'x')");
    var keys: std.ArrayList(i64) = .empty;
    defer keys.deinit(testing.allocator);
    const acked = try b.drain(id, &keys);
    try b.tracker.ack(id, "c", acked, 0);

    const xid = xidOf(2);
    try a.prepare(xid, 3);
    try expectHeld(b, id, acked);
    try testing.expectEqual(cwal_set.Conn.Outcome.aborted, (try b.resolve(xid, false)).outcome);
    try testing.expectEqual(cwal_set.Conn.Outcome.aborted, (try a.resolve(xid, true)).outcome);
    try testing.expectEqual(acked, try b.drain(id, &keys));
    try testing.expectEqual(@as(usize, 0), keys.items.len);
    try b.verify(id);

    try b.db.exec("insert into t values (5, 'b')");
    try testing.expectEqual(acked + 1, try a.drain(id, &keys));
    try testing.expectEqualSlices(i64, &.{5}, keys.items);
    try testing.expectEqual(@as(i64, 0), try a.int("select count(*) from t where id = 3"));
    try a.verify(id);
}

test "a refused prepare changes neither the log nor the revision" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    const id = try set.init();
    defer set.deinit();
    const a = try Handle.open(&set);
    defer a.close();

    const xid = xidOf(3);
    try a.prepare(xid, 3);
    _ = try a.resolve(xid, true);
    const head = try a.int("select rev from _zova_ct_state");
    const rows = try a.int("select rows_retained from _zova_ct_state");
    // The id has an outcome on main: refused, and rolled back.
    try testing.expectError(error.Duplicate, a.prepare(xid, 4));
    try testing.expectEqual(head, try a.int("select rev from _zova_ct_state"));
    try testing.expectEqual(rows, try a.int("select rows_retained from _zova_ct_state"));
    try testing.expectEqual(@as(i64, 0), try a.int("select count(*) from t where id = 4"));
    try a.verify(id);
    try a.db.exec("insert into t values (4, 'a')");
    try testing.expectEqual(head + 1, try a.int("select rev from _zova_ct_state"));
    try a.verify(id);
}

test "a prepare outstanding at restart is held by the next opener and resolves into the log" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    const id = try set.init();
    defer set.deinit();
    var keys: std.ArrayList(i64) = .empty;
    defer keys.deinit(testing.allocator);

    const xid = xidOf(4);
    var acked: i64 = undefined;
    {
        const a = try Handle.open(&set);
        defer a.close();
        try a.db.exec("insert into t values (1, 'x')");
        acked = try a.drain(id, &keys);
        try a.tracker.ack(id, "c", acked, 0);
        try a.prepare(xid, 3);
    }
    // No handle open: the next opener rebuilds the hold from the sidecar.
    const b = try Handle.open(&set);
    defer b.close();
    try testing.expectEqual(cwal_set.Conn.Outcome.prepared, try b.db.cwal_conn.?.lookupOutcome(xid));
    try expectHeld(b, id, acked);
    try testing.expectEqual(cwal_set.Conn.Outcome.committed, (try b.resolve(xid, true)).outcome);
    try testing.expectEqual(acked + 1, try b.drain(id, &keys));
    try testing.expectEqualSlices(i64, &.{3}, keys.items);
    try b.tracker.ack(id, "c", acked + 1, 0);
    try b.verify(id);
    try b.db.exec("insert into t values (4, 'b')");
    try b.verify(id);
}

test "a prepare whose key flush fails leaves no vote, no hold and no log row" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    const id = try set.init();
    defer set.deinit();
    const a = try Handle.open(&set);
    defer a.close();
    const b = try Handle.open(&set);
    defer b.close();
    var keys: std.ArrayList(i64) = .empty;
    defer keys.deinit(testing.allocator);

    try b.db.exec("insert into t values (1, 'x')");
    const head = try b.drain(id, &keys);
    try b.tracker.ack(id, "c", head, 0);
    // The flush runs in COMMIT's xSync, before the commit hook takes the
    // write set and before the prepare records anything.
    const xid = xidOf(5);
    a.tracker.acc.fail_next_flush = true;
    try testing.expectError(error.Sqlite, a.prepare(xid, 3));
    if (@import("sqlite.zig").c.sqlite3_get_autocommit(a.db.cwal_conn.?.db.?) == 0) try a.db.cwal_conn.?.exec("rollback");
    try testing.expectEqual(cwal_set.Conn.Outcome.unknown, try b.db.cwal_conn.?.lookupOutcome(xid));
    // Not held: the other handle writes main.
    try b.db.exec("insert into t values (2, 'b')");
    try testing.expectEqual(head + 1, try b.drain(id, &keys));
    try testing.expectEqualSlices(i64, &.{2}, keys.items);
    try testing.expectEqual(@as(i64, 0), try b.int("select count(*) from t where id = 3"));
    try b.verify(id);
    // The id is still free, and the next prepare logs its key.
    try a.prepare(xid, 3);
    try testing.expectEqual(cwal_set.Conn.Outcome.committed, (try b.resolve(xid, true)).outcome);
    try b.tracker.ack(id, "c", head + 1, 0);
    try testing.expectEqual(head + 2, try b.drain(id, &keys));
    try testing.expectEqualSlices(i64, &.{3}, keys.items);
    try b.verify(id);
}

/// `w`'s log, revision summaries and state row, as text.
fn wState(h: *Handle, id: Id, buf: []u8) ![]const u8 {
    var b: [1024]u8 = undefined;
    var stmt = try h.db.prepare(try std.fmt.bufPrintSentinel(&b,
        \\select coalesce((select group_concat(x, ',') from (select quote(k0) || '/' || k1 || ':' || rev as x from _zova_ct_log_{d} order by 1)), '')
        \\  || '|' || coalesce((select group_concat(rev || ':' || rows || ':' || bytes, ',') from (select * from _zova_ct_rev_{d} order by rev)), '')
        \\  || '|' || (select rev || ',' || floor || ',' || rows_retained || ',' || bytes_retained || ',' || rows_reclaimable || ',' || bytes_reclaimable
        \\    from _zova_ct_state where id = {d})
    , .{ id, id, id }, 0));
    defer stmt.deinit();
    if (try stmt.step() != .row) return error.NoRow;
    const text = stmt.columnText(0);
    @memcpy(buf[0..text.len], text);
    return buf[0..text.len];
}

/// Four single-key revisions of `w` (over its 3-key budget), then one
/// transaction that changes a retained key spelled in another case (a
/// move) and adds a key: committed directly, or prepared and then
/// committed, aborted, or committed by the next opener after a restart.
/// The flush runs the moves, the insert, the summaries and the budget
/// enforcement inside the prepare. Returns the state after it.
fn wRun(outcome: enum { direct, commit, abort, restart }, buf: []u8) ![]const u8 {
    var set: Set = undefined;
    const id = try set.initWith(true);
    defer set.deinit();
    var before_buf: [1024]u8 = undefined;
    var before: []const u8 = undefined;
    const xid = xidOf(6);
    {
        const a = try Handle.open(&set);
        defer a.close();
        for (1..5) |k| {
            var q: [96]u8 = undefined;
            try a.db.exec(try std.fmt.bufPrintSentinel(&q, "insert into w values ('k', {d}, 0)", .{k}, 0));
        }
        try a.verify(id);
        before = try wState(a, id, &before_buf);
        const work = "insert into main.w values ('K', 3, 1), ('k', 9, 1) on conflict(a, b) do update set v = excluded.v";
        if (outcome == .direct) {
            try a.db.exec("begin");
            try a.db.exec(work);
            try a.db.exec("commit");
        } else {
            const conn = a.db.cwal_conn.?;
            try conn.beginDeclared(1, 1);
            try conn.exec(work);
            try conn.prepare(xid);
            if (outcome != .restart) {
                const b = try Handle.open(&set);
                defer b.close();
                try testing.expectError(error.Busy, b.db.exec("insert into w values ('z', 1, 0)"));
                try testing.expectEqualStrings(before, try wState(b, id, buf));
                try testing.expectEqual(if (outcome == .commit) cwal_set.Conn.Outcome.committed else cwal_set.Conn.Outcome.aborted, (try b.resolve(xid, outcome == .commit)).outcome);
            }
        }
    }
    const b = try Handle.open(&set);
    defer b.close();
    if (outcome == .restart) {
        try testing.expectEqual(cwal_set.Conn.Outcome.prepared, try b.db.cwal_conn.?.lookupOutcome(xid));
        try testing.expectEqualStrings(before, try wState(b, id, buf));
        try testing.expectEqual(cwal_set.Conn.Outcome.committed, (try b.resolve(xid, true)).outcome);
    }
    try b.verify(id);
    const after = try wState(b, id, buf);
    if (outcome == .abort) try testing.expectEqualStrings(before, after);
    return after;
}

test "a prepare that moves retained keys and enforces the budget resolves like a direct commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    var direct_buf: [1024]u8 = undefined;
    const direct = try wRun(.direct, &direct_buf);
    // The move and the insert are in the log, at one new revision.
    try testing.expect(std.mem.indexOf(u8, direct, "'k'/3:5") != null);
    try testing.expect(std.mem.indexOf(u8, direct, "'k'/9:5") != null);
    // Enforcement advanced the floor: (rev, floor, ...) is not (5, 0, ...).
    const state = direct[std.mem.lastIndexOfScalar(u8, direct, '|').? + 1 ..];
    try testing.expect(!std.mem.startsWith(u8, state, "5,0,"));
    var buf: [1024]u8 = undefined;
    try testing.expectEqualStrings(direct, try wRun(.commit, &buf));
    try testing.expectEqualStrings(direct, try wRun(.restart, &buf));
    _ = try wRun(.abort, &buf);
}
