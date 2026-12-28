//! Change tracking's public surface on `zova.Database` (#413): pages and
//! their acknowledgement boundaries, cursor binding, errors, budgets, the
//! lease clock, and the vector history it leaves alone.

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const test_support = @import("zova_test_support.zig");
const tracking = @import("change_tracking.zig");
const maintenance = @import("vector_maintenance.zig");
const api = @import("extension_plugin_api.zig");
const filesystem = @import("database/filesystem.zig");
const c = @import("sqlite.zig").c;

const testing = std.testing;
const big: zova.Database.TrackingBudgets = .{ .keys = 1_000_000, .bytes = 1_000_000_000 };

fn read(db: *zova.Database, consumer: []const u8, cursor: ?[]const u8, limit: u32) !zova.Database.TrackingPage {
    return db.readTrackingPage(testing.allocator, "t", consumer, cursor, .{ .limit = limit });
}

fn expectKey(entry: zova.Database.TrackingEntry, rev: i64, key: i64) !void {
    try testing.expectEqual(rev, entry.rev);
    try testing.expectEqual(@as(usize, 1), entry.key.len);
    try testing.expectEqual(key, entry.key[0].integer);
}

fn tracked(schema: [:0]const u8) !zova.Database {
    var db = try zova.Database.createMemory();
    errdefer db.deinit();
    try db.exec(schema);
    try db.trackTable("t", big);
    return db;
}

test "a page carries each changed key once at its latest revision, with its row or its deletion" {
    var db = try tracked("create table t(id integer primary key, v text)");
    defer db.deinit();
    try testing.expectEqual(@as(i64, 0), try db.registerTrackingConsumer("t", "c", .{}));
    try db.exec("insert into t values (1, 'a'), (2, 'b'), (3, 'c')");
    try db.exec("update t set v = 'x' where id = 1");
    try db.exec("delete from t where id = 2");

    var page = try read(&db, "c", null, 100);
    defer page.deinit();
    try testing.expectEqual(@as(usize, 3), page.entries.len);
    try testing.expectEqual(@as(usize, 2), page.columns.len);
    try testing.expectEqualStrings("id", page.columns[0]);
    try testing.expectEqualStrings("v", page.columns[1]);
    try expectKey(page.entries[0], 1, 3);
    try testing.expectEqualStrings("c", page.entries[0].row.present[1].text);
    try expectKey(page.entries[1], 2, 1);
    try testing.expectEqualStrings("x", page.entries[1].row.present[1].text);
    try expectKey(page.entries[2], 3, 2);
    try testing.expect(page.entries[2].row == .deleted);
    try testing.expect(page.reached_head);
    try testing.expectEqual(@as(i64, 3), page.ack_revision);
    try testing.expectEqual(@as(i64, 3), page.head);

    var keys_only = try db.readTrackingPage(testing.allocator, "t", "c", null, .{ .rows = false });
    defer keys_only.deinit();
    try testing.expect(keys_only.entries[0].row == .not_read);
    try testing.expectEqual(@as(usize, 0), keys_only.columns.len);

    try db.acknowledgeTracking("t", "c", page.ack_revision);
    try testing.expectError(error.InvalidArgument, db.acknowledgeTracking("t", "c", 4));
    var st = try db.trackingStatus(testing.allocator, "t", .{});
    defer st.deinit(testing.allocator);
    try testing.expectEqual(@as(i64, 3), st.consumers[0].pos);
    try testing.expectEqual(@as(?i64, null), st.physical_pages);
    try testing.expectEqualStrings("t", st.name.?);
}

// A savepoint is the transaction: a rollback to it undoes everything and
// leaves it open. The consumer gets the rows that were committed.
test "savepoints that begin the transaction: a page has the committed rows' keys (#851)" {
    for ([_]enum { memory, file, stores }{ .memory, .file, .stores }) |place| for ([_]bool{ false, true }) |as_sql| for ([_]usize{ 1, 1 << 20 }) |flush_bytes| {
        errdefer std.debug.print("{t}, SQL text {}, flush at {d}\n", .{ place, as_sql, flush_bytes });
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
        var db = if (place == .memory) try zova.Database.createMemory() else try zova.Database.create(try test_support.testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova"));
        defer db.deinit();
        if (place == .stores) {
            const vectors = try test_support.testingDbPath(&buffers[1], tmp.sub_path[0..], "vectors.zova");
            const graphs = try test_support.testingDbPath(&buffers[2], tmp.sub_path[0..], "graphs.zova");
            try zova.createVectorStore(vectors);
            try zova.createGraphStore(graphs);
            try db.bindVectorStore(vectors);
            try db.bindGraphStore(graphs);
            try db.exec("create table vector_store.x(a); create table graph_store.y(a)");
        }
        try db.exec("create table t(id integer primary key, v)");
        try db.trackTable("t", big);
        _ = try db.registerTrackingConsumer("t", "c", .{});
        db.tracker.?.acc.flush_bytes = flush_bytes;
        const Step = union(enum) { begin: []const u8, undo: []const u8, release: []const u8, row: u8 };
        for ([_]Step{
            .{ .begin = "s" }, .{ .row = 1 },       .{ .undo = "s" },
            .{ .row = 2 },     .{ .begin = "n" },   .{ .row = 3 },
            .{ .undo = "n" },  .{ .row = 4 },       .{ .begin = "o" },
            .{ .row = 5 },     .{ .undo = "s" },    .{ .row = 6 },
            .{ .begin = "n" }, .{ .row = 7 },       .{ .undo = "n" },
            .{ .row = 8 },     .{ .release = "n" }, .{ .release = "s" },
        }) |step| {
            var sql: [128]u8 = undefined;
            switch (step) {
                .row => |id| {
                    try db.exec(try std.fmt.bufPrintSentinel(&sql, "insert into t values ({d}, 0)", .{id}, 0));
                    if (place == .stores) {
                        try db.exec(try std.fmt.bufPrintSentinel(&sql, "insert into vector_store.x values ({d})", .{id}, 0));
                        try db.exec(try std.fmt.bufPrintSentinel(&sql, "insert into graph_store.y values ({d})", .{id}, 0));
                    }
                },
                .begin => |name| if (as_sql) try db.exec(try std.fmt.bufPrintSentinel(&sql, "savepoint {s}", .{name}, 0)) else try db.savepoint(name),
                .undo => |name| if (as_sql) try db.exec(try std.fmt.bufPrintSentinel(&sql, "rollback to {s}", .{name}, 0)) else try db.rollbackToSavepoint(name),
                .release => |name| if (as_sql) try db.exec(try std.fmt.bufPrintSentinel(&sql, "release {s}", .{name}, 0)) else try db.releaseSavepoint(name),
            }
        }
        try testing.expectEqual(@as(i64, 2), try test_support.testingCount(&db, "select count(*) from t where id in (6, 8)"));
        try testing.expectEqual(@as(i64, 2), try test_support.testingCount(&db, "select count(*) from t"));
        if (place == .stores) try testing.expectEqual(@as(i64, 4), try test_support.testingCount(&db, "select (select count(*) from vector_store.x where a in (6, 8)) + (select count(*) from graph_store.y where a in (6, 8))"));
        var page = try read(&db, "c", null, 100);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 2), page.entries.len);
        try expectKey(page.entries[0], 1, 6);
        try expectKey(page.entries[1], 1, 8);
        try testing.expect(page.entries[0].row == .present and page.entries[1].row == .present);
    };
}

test "a page that stops inside a revision acknowledges only the revisions before it" {
    var db = try tracked("create table t(id integer primary key, v)");
    defer db.deinit();
    _ = try db.registerTrackingConsumer("t", "c", .{});
    _ = try db.registerTrackingConsumer("t", "w", .{});
    try db.exec("insert into t values (1, 0), (2, 0), (3, 0), (4, 0), (5, 0)");
    try db.exec("insert into t values (6, 0), (7, 0)");

    var p1 = try read(&db, "c", null, 3);
    defer p1.deinit();
    try testing.expectEqual(@as(usize, 3), p1.entries.len);
    try testing.expect(!p1.reached_head);
    try testing.expectEqual(@as(i64, 0), p1.ack_revision);

    var p2 = try read(&db, "c", p1.cursor, 3);
    defer p2.deinit();
    try expectKey(p2.entries[0], 1, 4);
    try expectKey(p2.entries[2], 2, 6);
    try testing.expectEqual(@as(i64, 1), p2.ack_revision);
    // Acknowledging a boundary mid-sequence keeps the cursor usable.
    try db.acknowledgeTracking("t", "c", p2.ack_revision);

    var p3 = try read(&db, "c", p2.cursor, 3);
    defer p3.deinit();
    try testing.expectEqual(@as(usize, 1), p3.entries.len);
    try expectKey(p3.entries[0], 2, 7);
    try testing.expect(p3.reached_head);
    try testing.expectEqual(@as(i64, 2), p3.ack_revision);

    // A page that ends exactly at a revision's last key acknowledges it.
    var whole = try read(&db, "w", null, 5);
    defer whole.deinit();
    try testing.expectEqual(@as(usize, 5), whole.entries.len);
    try testing.expectEqual(@as(i64, 1), whole.ack_revision);
}

test "net change: a key changed again after it was read moves to its new revision and is read again" {
    var db = try tracked("create table t(id integer primary key, v)");
    defer db.deinit();
    _ = try db.registerTrackingConsumer("t", "c", .{});
    try db.exec("insert into t values (1, 'a'), (2, 'a')");
    var p1 = try read(&db, "c", null, 1);
    defer p1.deinit();
    try expectKey(p1.entries[0], 1, 1);
    try db.exec("begin; update t set v = 'b' where id = 1; update t set v = 'c' where id = 1; commit");
    var p2 = try read(&db, "c", p1.cursor, 10);
    defer p2.deinit();
    try testing.expectEqual(@as(usize, 2), p2.entries.len);
    try expectKey(p2.entries[0], 1, 2);
    try expectKey(p2.entries[1], 2, 1);
    try testing.expectEqualStrings("c", p2.entries[1].row.present[1].text);
}

test "a page reads the log and the rows in one snapshot: the caller's transaction or its own" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&path_buffer, tmp.sub_path[0..], "snapshot.zova");
    var a = try zova.Database.create(path);
    defer a.deinit();
    try a.exec("create table t(id integer primary key, v)");
    try a.trackTable("t", big);
    _ = try a.registerTrackingConsumer("t", "c", .{});
    try a.exec("insert into t values (1, 'old')");
    var b = try zova.Database.open(path);
    defer b.deinit();

    // Two pages in a's transaction see one snapshot: b's commit between
    // them shows in neither the log nor the rows.
    try a.begin();
    var p1 = try read(&a, "c", null, 10);
    defer p1.deinit();
    try b.exec("update t set v = 'new' where id = 1; insert into t values (2, 'new')");
    var p2 = try read(&a, "c", null, 10);
    defer p2.deinit();
    try a.commit();
    for ([_]*zova.Database.TrackingPage{ &p1, &p2 }) |p| {
        try testing.expectEqual(@as(i64, 1), p.head);
        try testing.expectEqual(@as(usize, 1), p.entries.len);
        try testing.expectEqualStrings("old", p.entries[0].row.present[1].text);
    }
    // Its own read transaction: the new snapshot, rows and log together
    // (b's two statements committed two revisions).
    var p3 = try read(&a, "c", null, 10);
    defer p3.deinit();
    try testing.expectEqual(@as(i64, 3), p3.head);
    try testing.expectEqual(@as(usize, 2), p3.entries.len);
    try testing.expectEqualStrings("new", p3.entries[0].row.present[1].text);
}

/// A cursor of consumer `c`, after one entry.
fn cursorOf(db: *zova.Database, consumer: []const u8) ![]u8 {
    var p = try read(db, consumer, null, 1);
    defer p.deinit();
    try testing.expect(!p.reached_head);
    return testing.allocator.dupe(u8, p.cursor);
}

fn expectStale(db: *zova.Database, consumer: []const u8, cursor: []const u8) !void {
    try testing.expectError(error.TrackingIncarnationChanged, read(db, consumer, cursor, 10));
}

/// Whether a cursor issued before an unregister and register still reads.
fn reregisteredCursor(mutation: tracking.Mutation) !bool {
    var db = try tracked("create table t(id integer primary key, v)");
    defer db.deinit();
    db.tracker.?.mutation = mutation;
    _ = try db.registerTrackingConsumer("t", "c", .{});
    try db.exec("insert into t values (1, 0), (2, 0)");
    const cursor = try cursorOf(&db, "c");
    defer testing.allocator.free(cursor);
    try db.unregisterTrackingConsumer("t", "c");
    try testing.expectError(error.TrackingConsumerNotFound, read(&db, "c", cursor, 10));
    _ = try db.registerTrackingConsumer("t", "c", .{});
    var p = read(&db, "c", cursor, 10) catch |err| switch (err) {
        error.TrackingIncarnationChanged => return false,
        else => return err,
    };
    p.deinit();
    return true;
}

test "a cursor issued before an unregister and register is refused" {
    try testing.expect(!try reregisteredCursor(.none));
}

test "cursor-unbound mutation: a cursor from an earlier registration resumes" {
    try testing.expect(try reregisteredCursor(.cursor_unbound));
}

test "a cursor issued before a reset, an untrack and track, an expiry or for another consumer is refused" {
    var db = try tracked("create table t(id integer primary key, v)");
    defer db.deinit();
    _ = try db.registerTrackingConsumer("t", "c", .{});
    _ = try db.registerTrackingConsumer("t", "other", .{});
    try db.exec("insert into t values (1, 0), (2, 0)");

    // Another consumer's cursor.
    {
        const cursor = try cursorOf(&db, "other");
        defer testing.allocator.free(cursor);
        try expectStale(&db, "c", cursor);
    }
    // A reset: refused before and after the consumer registers again.
    {
        const cursor = try cursorOf(&db, "c");
        defer testing.allocator.free(cursor);
        try db.resetTracking("t");
        try expectStale(&db, "c", cursor);
        _ = try db.registerTrackingConsumer("t", "c", .{});
        try expectStale(&db, "c", cursor);
        var fresh = try read(&db, "c", null, 10);
        fresh.deinit();
    }
    // An untrack and track: a new tracking id.
    {
        try db.exec("insert into t values (3, 0), (4, 0)");
        const cursor = try cursorOf(&db, "c");
        defer testing.allocator.free(cursor);
        try db.untrackTable("t");
        try db.trackTable("t", big);
        try expectStale(&db, "c", cursor);
        _ = try db.registerTrackingConsumer("t", "c", .{});
        try expectStale(&db, "c", cursor);
    }
    // An expiry, then a registration.
    {
        _ = try db.registerTrackingConsumer("t", "c", .{ .lag_limit = 1 });
        try db.exec("insert into t values (5, 0), (6, 0)");
        const cursor = try cursorOf(&db, "c");
        defer testing.allocator.free(cursor);
        try db.exec("insert into t values (7, 0)");
        try db.exec("insert into t values (8, 0)");
        while (try db.maintainTracking("t")) {}
        try testing.expectError(error.TrackingExpired, read(&db, "c", cursor, 10));
        try testing.expectEqual(zova.Database.TrackingExpiryReason.lag_limit, (try db.trackingConsumerExpiry("t", "c")).?);
        _ = try db.registerTrackingConsumer("t", "c", .{});
        try testing.expectEqual(@as(?zova.Database.TrackingExpiryReason, null), try db.trackingConsumerExpiry("t", "c"));
        try expectStale(&db, "c", cursor);
    }
    // Malformed bytes.
    try testing.expectError(error.InvalidArgument, read(&db, "c", "ZCT", 10));
    try testing.expectError(error.InvalidArgument, read(&db, "c", "not a cursor at all, not at all", 10));
}

test "tracking errors name their cause" {
    var db = try tracked("create table t(id integer primary key, v); create table u(id integer primary key); create table wide(a, b, c, d, e, f, g, h, i, primary key(a, b, c, d, e, f, g, h, i)) without rowid");
    defer db.deinit();
    try testing.expectError(error.TrackingAlreadyTracked, db.trackTable("t", big));
    try testing.expectError(error.TrackingNotTracked, db.untrackTable("u"));
    try testing.expectError(error.TrackingNotTracked, db.registerTrackingConsumer("u", "c", .{}));
    try testing.expectError(error.TrackingConsumerNotFound, read(&db, "nobody", null, 10));
    try testing.expectError(error.TrackingConsumerNotFound, db.acknowledgeTracking("t", "nobody", 0));
    try testing.expectError(error.InvalidArgument, db.registerTrackingConsumer("t", "", .{}));
    try testing.expectError(error.InvalidArgument, db.trackTable("_zova_meta", big));
    try testing.expectError(error.InvalidArgument, db.trackTable("missing", big));
    try testing.expectError(error.InvalidArgument, db.trackTable("wide", big));
    try testing.expectError(error.InvalidArgument, db.trackTable("u", .{ .keys = 0, .bytes = 1 }));
    _ = try db.registerTrackingConsumer("t", "c", .{});
    try testing.expectError(error.InvalidArgument, db.readTrackingPage(testing.allocator, "t", "c", null, .{ .limit = 0 }));

    // A dropped table: orphaned until untracked by its old name.
    try db.exec("drop table t");
    try testing.expectError(error.TrackingOrphaned, read(&db, "c", null, 10));
    var st = try db.trackingStatus(testing.allocator, "t", .{});
    st.deinit(testing.allocator);
    try testing.expectEqual(@as(?[]u8, null), st.name);
    try db.untrackTable("t");
    try testing.expectError(error.TrackingNotTracked, db.trackingStatus(testing.allocator, "t", .{}));
}

test "new budgets are enforced at once, expiring the consumers they pass" {
    var db = try tracked("create table t(id integer primary key, v)");
    defer db.deinit();
    _ = try db.registerTrackingConsumer("t", "slow", .{});
    for (0..20) |i| {
        var buf: [64]u8 = undefined;
        try db.exec(try std.fmt.bufPrintSentinel(&buf, "insert into t values ({d}, 0)", .{i}, 0));
    }
    try db.setTrackingBudgets("t", .{ .keys = 5, .bytes = 1_000_000 });
    while (try db.maintainTracking("t")) {}
    var st = try db.trackingStatus(testing.allocator, "t", .{ .physical_pages = true });
    defer st.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 5), st.budgets.keys);
    try testing.expect(st.rows_retained <= 5);
    try testing.expect(st.physical_pages.? > 0);
    try testing.expectEqual(zova.Database.TrackingExpiryReason.key_budget, (try db.trackingConsumerExpiry("t", "slow")).?);
    try testing.expectError(error.InvalidArgument, db.setTrackingBudgets("t", .{ .keys = 5, .bytes = 0 }));
}

test "backpressure reaches the caller as TrackingBackpressure from exec and from a stepped statement" {
    var db = try tracked("create table t(id integer primary key, v)");
    defer db.deinit();
    try db.setTrackingBudgets("t", .{ .keys = 10, .bytes = 1_000_000 });
    // No enforcement steps: retained history only grows.
    db.tracker.?.capture.allowance[1] = 0;
    var refused = false;
    for (0..100) |i| {
        var buf: [64]u8 = undefined;
        db.exec(try std.fmt.bufPrintSentinel(&buf, "insert into t values ({d}, 0)", .{i}, 0)) catch |err| {
            try testing.expectEqual(error.TrackingBackpressure, err);
            refused = true;
            break;
        };
    }
    try testing.expect(refused);
    var stmt = try db.sqlite_db.prepare("insert into t values (1000, 0)");
    defer stmt.deinit();
    try testing.expectError(error.TrackingBackpressure, stmt.step());
}

test "leases: a clock moving backward delays expiry, one jumping forward expires; hard limits do not wait for leases" {
    var db = try tracked("create table t(id integer primary key, v)");
    defer db.deinit();
    const tracker = db.tracker.?;
    const id = try tracker.idOf("t");
    _ = try tracker.register(id, "c", .{ .lease_ms = 1_000 }, 10_000);
    _ = try tracker.maintain(id, 5_000);
    try testing.expectEqual(@as(?tracking.ExpiryReason, null), try tracker.expiry(id, "c"));
    _ = try tracker.maintain(id, 10_900);
    try testing.expectEqual(@as(?tracking.ExpiryReason, null), try tracker.expiry(id, "c"));
    _ = try tracker.maintain(id, 1_000_000);
    try testing.expectEqual(tracking.ExpiryReason.lease, (try tracker.expiry(id, "c")).?);

    // A consumer whose lease never runs out still expires at the budget.
    _ = try tracker.register(id, "d", .{}, 0);
    for (0..10) |i| {
        var buf: [64]u8 = undefined;
        try db.exec(try std.fmt.bufPrintSentinel(&buf, "insert into t values ({d}, 0)", .{i}, 0));
    }
    try tracker.setBudgets(id, .{ .keys = 2, .bytes = 1_000_000 }, 0);
    while ((try tracker.maintain(id, 0)).more) {}
    try testing.expectEqual(tracking.ExpiryReason.key_budget, (try tracker.expiry(id, "d")).?);
}

const VectorRows = struct {
    rows: usize = 0,
    found: usize = 0,
    fn row(raw: ?*anyopaque, values: ?[*]const api.Value, n: u64) callconv(.c) i32 {
        const self: *VectorRows = @ptrCast(@alignCast(raw.?));
        if (n != 4 or values == null) return 3;
        self.rows += 1;
        self.found += @intCast(values.?[2].integer);
        return 0;
    }
};

fn rowNumbers(db: *zova.Database, table: []const u8, expected: []const i64) !void {
    var buffer: [128]u8 = undefined;
    var stmt = try db.sqlite_db.prepare(try std.fmt.bufPrintSentinel(&buffer, "select rowid from {s} order by rowid", .{table}, 0));
    defer stmt.deinit();
    for (expected) |number| {
        try testing.expectEqual(.row, try stmt.step());
        try testing.expectEqual(number, stmt.columnInt64(0));
    }
    try testing.expectEqual(.done, try stmt.step());
}

fn expectVacuumRefused(result: anyerror!void, table: []const u8) !void {
    try testing.expectError(error.Misuse, result);
    const detail = filesystem.takeDetail(error.Misuse) orelse return error.TestExpectedDetail;
    try testing.expect(std.mem.indexOf(u8, detail, table) != null);
}

test "vacuum refuses while a tracked table has neither a primary key nor an index (#667)" {
    var db = try zova.Database.createMemory();
    defer db.deinit();
    try db.exec("create table \"my rows\"(v)");
    try db.exec("insert into \"my rows\" values ('a'), ('b'), ('c')");
    try db.exec("delete from \"my rows\" where v = 'a'");
    try db.trackTable("my rows", big);

    try expectVacuumRefused(db.vacuum(), "\"my rows\"");
    // Every way to write it: nothing SQLite accepts before the keyword or
    // as the schema's name hides it.
    for ([_][:0]const u8{
        "vacuum",
        "VACUUM main",
        "/* why */ Vacuum \"main\";",
        "\xef\xbb\xbf; ; -- x\nvacuum",
        "select 1; vacuum [main]",
    }) |sql| {
        try expectVacuumRefused(db.exec(sql), "\"my rows\"");
        try rowNumbers(&db, "\"my rows\"", &.{ 2, 3 });
    }
    {
        var stmt = try db.prepare("vacuum");
        defer stmt.deinit();
        try expectVacuumRefused(stmt.expectDone(), "\"my rows\"");
        // The same statement runs once the table has an index, and the rows
        // keep their numbers.
        try db.exec("create index by_v on \"my rows\"(v)");
        try stmt.reset();
        try stmt.expectDone();
    }
    try rowNumbers(&db, "\"my rows\"", &.{ 2, 3 });
    try db.exec("drop index by_v");
    try expectVacuumRefused(db.vacuum(), "\"my rows\"");
    // Neither statement rebuilds main in place.
    try db.exec("explain vacuum");
    try db.exec("vacuum temp");

    // An untracked table is the application's own concern.
    try db.untrackTable("my rows");
    try db.vacuum();
}

test "vacuum keeps the logged keys of tracked tables with a key or an index (#667)" {
    for ([_][:0]const u8{
        "create table t(id integer primary key, v)",
        "create table t(id text not null primary key, v)",
        "create table t(id text not null primary key, v) without rowid",
        "create table t(id, v unique)",
    }) |schema| {
        var db = try tracked(schema);
        defer db.deinit();
        _ = try db.registerTrackingConsumer("t", "c", .{});
        try db.exec("insert into t(id, v) values (1, 'a'), (2, 'b'), (3, 'c')");
        try db.exec("delete from t where v = 'a'");
        try db.vacuum();
        try db.exec("vacuum");
        var page = try read(&db, "c", null, 10);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 3), page.entries.len);
        var deleted: usize = 0;
        for (page.entries) |entry| if (entry.row == .deleted) {
            deleted += 1;
        };
        try testing.expectEqual(@as(usize, 1), deleted);
    }
}

test "vector history keeps its contract beside a tracked table" {
    var db = try tracked("create table t(id integer primary key, v)");
    defer db.deinit();
    _ = try db.registerTrackingConsumer("t", "c", .{});
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    const base = try maintenance.view(&db.sqlite_db, "main.", "v");

    // One transaction writes vectors and the tracked table.
    try db.begin();
    try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    try db.exec("insert into t values (1, 0)");
    try db.putVector("v", "a", .{ .f32 = &.{ 3, 4 } });
    try db.putVector("v", "b", .{ .f32 = &.{ 5, 6 } });
    try db.deleteVector("v", "b");
    try db.commit();

    // Vector history: one revision per write, deletions as absent rows,
    // and the same view identity rules.
    const after = try maintenance.view(&db.sqlite_db, "main.", "v");
    try testing.expectEqual(base.revision + 4, after.revision);
    try testing.expectEqualSlices(u8, &base.incarnation, &after.incarnation);
    var seen: VectorRows = .{};
    var request: api.VectorChangesRequest = .{ .name = .from("v"), .since = base, .row_limit = 16, .byte_limit = 4096, .row = VectorRows.row, .user_data = &seen };
    const page = try maintenance.read(&db.sqlite_db, "main.", &request);
    try testing.expectEqual(@as(u64, 4), page.rows);
    try testing.expectEqual(@as(u32, 0), page.has_more);
    try testing.expectEqual(@as(usize, 2), seen.found);

    // Change tracking: the tracked table's key alone, at one revision.
    var p = try read(&db, "c", null, 10);
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), p.entries.len);
    try expectKey(p.entries[0], 1, 1);
    // Zova's own tables, vector history included, are not trackable.
    try testing.expectError(error.InvalidArgument, db.trackTable("_zova_vector_changes", big));
    try testing.expectError(error.InvalidArgument, db.trackTable("_zova_vectors", big));
}

/// An allocator that fails its allocation `fail_at` and notices memory that
/// is freed twice or not at all.
const Watch = struct {
    arena: std.heap.ArenaAllocator,
    freed: std.ArrayList(usize) = .empty,
    fail_at: usize = 0,
    count: usize = 0,
    live: usize = 0,
    twice: usize = 0,

    fn allocator(w: *Watch) std.mem.Allocator {
        return .{ .ptr = w, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        w.count += 1;
        if (w.count == w.fail_at) return null;
        w.live += 1;
        return w.arena.allocator().rawAlloc(len, alignment, ret);
    }

    /// The memory stays, so that its address is not given out again.
    fn free(ctx: *anyopaque, bytes: []u8, _: std.mem.Alignment, _: usize) void {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        const address = @intFromPtr(bytes.ptr);
        if (std.mem.indexOfScalar(usize, w.freed.items, address) != null) {
            w.twice += 1;
            return;
        }
        w.freed.append(testing.allocator, address) catch @panic("out of memory");
        w.live -= 1;
    }
};

/// Interrupts a connection at its instruction `at`.
const Interrupt = struct {
    handle: ?*c.sqlite3,
    at: usize,
    count: usize = 0,

    fn look(ctx: ?*anyopaque) callconv(.c) c_int {
        const self: *Interrupt = @ptrCast(@alignCast(ctx));
        self.count += 1;
        if (self.count == self.at) c.sqlite3_interrupt(self.handle);
        return 0;
    }
};

/// A tracking status that fails at each allocation of its own and is
/// interrupted at each instruction. Returns how often it freed memory twice.
fn failedStatus(mutation: tracking.Mutation) !usize {
    var db = try tracked("create table t(id integer primary key, v)");
    defer db.deinit();
    _ = try db.registerTrackingConsumer("t", "a", .{});
    _ = try db.registerTrackingConsumer("t", "b", .{});
    try db.exec("insert into t values (1, 1), (2, 2)");
    const tracker = db.tracker.?;
    const own = tracker.allocator;
    var twice: usize = 0;
    for ([_]bool{ false, true }) |interrupts| {
        var failed: usize = 0;
        var at: usize = 1;
        while (true) : (at += 1) {
            errdefer std.debug.print("^ interrupts {} at {d}\n", .{ interrupts, at });
            var watch: Watch = .{ .arena = .init(testing.allocator), .fail_at = if (interrupts) 0 else at };
            defer watch.arena.deinit();
            defer watch.freed.deinit(testing.allocator);
            var interrupt: Interrupt = .{ .handle = db.sqlite_db.handle, .at = at };
            if (interrupts) c.sqlite3_progress_handler(interrupt.handle, 1, Interrupt.look, &interrupt);
            tracker.allocator = watch.allocator();
            tracker.mutation = mutation;
            const result = db.trackingStatus(watch.allocator(), "t", .{ .physical_pages = true });
            tracker.mutation = .none;
            tracker.allocator = own;
            c.sqlite3_progress_handler(interrupt.handle, 0, null, null);
            if (result) |st| {
                var status = st;
                status.deinit(watch.allocator());
            } else |err| {
                if (!interrupts) try testing.expectEqual(error.OutOfMemory, err);
                failed += 1;
            }
            twice += watch.twice;
            try testing.expectEqual(0, watch.live);

            var status = try db.trackingStatus(testing.allocator, "t", .{ .physical_pages = true });
            defer status.deinit(testing.allocator);
            try testing.expectEqualStrings("t", status.name.?);
            try testing.expectEqual(2, status.consumers.len);
            if (at > if (interrupts) interrupt.count else watch.count) break;
        }
        try testing.expect(failed != 0);
    }
    return twice;
}

test "a tracking status that fails at any point frees everything once (#867)" {
    try testing.expectEqual(0, try failedStatus(.none));
}

test "mutation name-freed-twice: the sweep of failed statuses sees memory freed twice (#867)" {
    try testing.expect(try failedStatus(.name_freed_twice) != 0);
}
