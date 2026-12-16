//! Public-only Database behavior tests. No private implementation helpers.

const Database = @import("zova.zig").Database;
const Notification = @import("zova.zig").Notification;
const std = @import("std");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

test "notifications deliver after commit and rollback suppresses pending events" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "notifications.zova");

    var db = try Database.create(db_path);
    defer db.deinit();

    var sub = try db.listen("messages");
    defer sub.deinit();

    try db.notify("messages", "outside");
    {
        var note = (try sub.tryReceive(std.testing.allocator)).?;
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("messages", note.channel);
        try std.testing.expectEqualStrings("outside", note.payload);
        try std.testing.expectEqual(@as(u64, 1), note.sequence);
        try std.testing.expectEqual(@as(u64, 0), note.dropped_before);
    }
    try std.testing.expectEqual(@as(?Notification, null), try sub.tryReceive(std.testing.allocator));

    try db.beginImmediate();
    try db.notify("messages", "committed");
    try std.testing.expectEqual(@as(?Notification, null), try sub.tryReceive(std.testing.allocator));
    try db.commit();
    {
        var note = (try sub.tryReceive(std.testing.allocator)).?;
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("committed", note.payload);
    }

    try db.beginImmediate();
    try db.exec("select zova_notify('messages', 'sql-committed')");
    try std.testing.expectEqual(@as(?Notification, null), try sub.tryReceive(std.testing.allocator));
    try db.commit();
    {
        var note = (try sub.tryReceive(std.testing.allocator)).?;
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("sql-committed", note.payload);
    }

    try db.exec("begin immediate");
    try std.testing.expectError(error.SqliteError, db.exec("select zova_notify('messages', 'raw-sql-transaction')"));
    try db.exec("rollback");
    try std.testing.expectEqual(@as(?Notification, null), try sub.tryReceive(std.testing.allocator));

    try db.beginImmediate();
    try db.notify("messages", "rolled-back");
    try db.rollback();
    try std.testing.expectEqual(@as(?Notification, null), try sub.tryReceive(std.testing.allocator));
}

test "notification savepoint release and rollback follow sqlite savepoint semantics" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "notification-savepoints.zova");

    var db = try Database.create(db_path);
    defer db.deinit();

    var sub = try db.listen("objects:changed");
    defer sub.deinit();

    try db.beginImmediate();
    try db.notify("objects:changed", "outer");
    try db.savepoint("inner");
    try db.notify("objects:changed", "discarded");
    try db.rollbackToSavepoint("inner");
    try db.notify("objects:changed", "after-rollback-to");
    try db.releaseSavepoint("inner");
    try db.commit();

    {
        var note = (try sub.tryReceive(std.testing.allocator)).?;
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("outer", note.payload);
    }
    {
        var note = (try sub.tryReceive(std.testing.allocator)).?;
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("after-rollback-to", note.payload);
    }
    try std.testing.expectEqual(@as(?Notification, null), try sub.tryReceive(std.testing.allocator));

    try db.beginImmediate();
    try db.savepoint("inner");
    try db.notify("objects:changed", "released");
    try db.releaseSavepoint("inner");
    try std.testing.expectEqual(@as(?Notification, null), try sub.tryReceive(std.testing.allocator));
    try db.commit();

    {
        var note = (try sub.tryReceive(std.testing.allocator)).?;
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("released", note.payload);
    }
}

test "notifications support multiple listeners read-only handles and per-handle hubs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "notification-listeners.zova");

    {
        var db = try Database.create(db_path);
        defer db.deinit();

        var first = try db.listen("events");
        defer first.deinit();
        var second = try db.listen("events");
        defer second.deinit();
        var other = try db.listen("other");
        defer other.deinit();
        var closed = try db.listen("events");
        closed.deinit();

        try db.notify("events", "one");

        var first_note = (try first.tryReceive(std.testing.allocator)).?;
        defer first_note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("one", first_note.payload);

        var second_note = (try second.tryReceive(std.testing.allocator)).?;
        defer second_note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("one", second_note.payload);

        try std.testing.expectEqual(@as(?Notification, null), try other.tryReceive(std.testing.allocator));
    }

    {
        var writer = try Database.open(db_path);
        defer writer.deinit();
        var reader = try Database.open(db_path);
        defer reader.deinit();

        var writer_sub = try writer.listen("local");
        defer writer_sub.deinit();
        var reader_sub = try reader.listen("local");
        defer reader_sub.deinit();

        try writer.notify("local", "writer-only");
        var note = (try writer_sub.tryReceive(std.testing.allocator)).?;
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("writer-only", note.payload);
        try std.testing.expectEqual(@as(?Notification, null), try reader_sub.tryReceive(std.testing.allocator));
    }

    {
        var readonly = try Database.openWithOptions(db_path, .{ .read_only = true });
        defer readonly.deinit();
        var sub = try readonly.listen("readonly");
        defer sub.deinit();
        try readonly.notify("readonly", "local");
        var note = (try sub.tryReceive(std.testing.allocator)).?;
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("local", note.payload);
    }
}

test "notifications and SQL transactions share one deferred delivery scope" {
    var db = try Database.createMemory();
    defer db.deinit();

    var sql_sub = try db.listen("sql:changed");
    defer sql_sub.deinit();
    var kv_sub = try db.listen("cache:search-results");
    defer kv_sub.deinit();

    try db.beginImmediate();
    try db.exec("select zova_notify('sql:changed', 'row-updated')");
    try db.kvPutMany("search-results", &.{ .{ .key = "result-1", .value = "one" }, .{ .key = "result-2", .value = "two" } });
    try db.notify("cache:search-results", "generation:42");
    try std.testing.expectEqual(@as(?Notification, null), try sql_sub.tryReceive(std.testing.allocator));
    try std.testing.expectEqual(@as(?Notification, null), try kv_sub.tryReceive(std.testing.allocator));
    try db.commit();

    var sql_note = (try sql_sub.tryReceive(std.testing.allocator)).?;
    defer sql_note.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("row-updated", sql_note.payload);

    var kv_note = (try kv_sub.tryReceive(std.testing.allocator)).?;
    defer kv_note.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("generation:42", kv_note.payload);

    var value = try db.kvGet(std.testing.allocator, "search-results", "result-1");
    defer value.deinit(std.testing.allocator);
    try std.testing.expect(value.found);
    try std.testing.expectEqualSlices(u8, "one", value.value);
    try std.testing.expectEqual(@as(?Notification, null), try sql_sub.tryReceive(std.testing.allocator));
    try std.testing.expectEqual(@as(?Notification, null), try kv_sub.tryReceive(std.testing.allocator));
}

test "closing a subscription releases its delivery hub and never re-delivers" {
    var db = try Database.createMemory();
    defer db.deinit();

    var sub = try db.listen("events");
    try db.notify("events", "before-close");
    {
        var note = (try sub.tryReceive(std.testing.allocator)).?;
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("before-close", note.payload);
    }

    sub.deinit();
    try std.testing.expectError(error.InvalidArgument, sub.tryReceive(std.testing.allocator));

    var reopened = try db.listen("events");
    defer reopened.deinit();
    try std.testing.expectEqual(@as(?Notification, null), try reopened.tryReceive(std.testing.allocator));

    try db.notify("events", "after-reopen");
    var note = (try reopened.tryReceive(std.testing.allocator)).?;
    defer note.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("after-reopen", note.payload);
}

const sqlite = @import("sqlite.zig");
const cwal_set = @import("database/cwal_set.zig");

/// Runs a case's steps on a handle: "begin", "commit", "rollback" and
/// "savepoint NAME" / "release NAME" with a leading '.' through Zova's
/// calls, "+TEXT" a notification, "!SQL" SQL that must fail, "=SQL" one
/// prepared statement, and anything else SQL text.
const SqlEnd = struct {
    steps: []const [:0]const u8,
    /// What the steps deliver, in order, by the last of them.
    delivered: []const []const u8 = &.{},

    const cases = [_]SqlEnd{
        // SQL text commits the transaction a Zova call began.
        .{ .steps = &.{ ".begin", "+a", "commit" }, .delivered = &.{"a"} },
        .{ .steps = &.{ ".begin", "insert into t values (2)", "+a", "/* done */ END transaction; -- all" }, .delivered = &.{"a"} },
        .{ .steps = &.{ ".begin", "+a", "=commit" }, .delivered = &.{"a"} },
        .{ .steps = &.{ ".begin", "+a", "commit; begin; insert into t values (2)", "rollback" }, .delivered = &.{"a"} },
        .{ .steps = &.{ ".savepoint s", "+a", "savepoint t", "+b", "release s" }, .delivered = &.{ "a", "b" } },
        // SQL text, or SQLite itself, rolls it back.
        .{ .steps = &.{ ".begin", "+a", "rollback" } },
        .{ .steps = &.{ ".begin", "+a", "=rollback transaction" } },
        .{ .steps = &.{ ".begin", "+a", "rollback; begin", "commit" } },
        .{ .steps = &.{ ".begin", "+a", "rollback; begin", ".commit" } },
        .{ .steps = &.{ ".begin", "select zova_notify('messages', 'a'); rollback; begin; commit" } },
        .{ .steps = &.{ ".begin", "+a", "!insert or rollback into t values (1)" } },
        .{ .steps = &.{ ".begin", "+a", "!insert or rollback into t values (1)", "!rollback" } },
        .{ .steps = &.{ ".savepoint s", "+a", "rollback" } },
        // A COMMIT that fails leaves the transaction open, its
        // notifications pending.
        .{ .steps = &.{ ".begin", "insert into child values (9)", "+a", "!commit", "rollback" } },
        .{ .steps = &.{ ".begin", "insert into child values (9)", "+a", "!commit", "delete from child", "commit" }, .delivered = &.{"a"} },
        // Savepoints of SQL text.
        .{ .steps = &.{ ".begin", "+a", "savepoint s", "+b", "rollback to s", "+c", ".commit" }, .delivered = &.{ "a", "c" } },
        .{ .steps = &.{ ".begin", "savepoint s", "+b", "release s", ".rollback" } },
        .{ .steps = &.{ ".begin", "savepoint s", "+b", "release s", ".commit" }, .delivered = &.{"b"} },
        .{ .steps = &.{ ".begin", "savepoint \"My \"\"S\"\"\"", "+b", "rollback /* x */ transaction to savepoint [my \"s\"]", "commit" } },
        .{ .steps = &.{ ".begin", "savepoint 'a b'", "+b", "savepoint c", "+c", "rollback to `A B`", "commit" } },
        .{ .steps = &.{ ".begin", ".savepoint Outer", "+b", "rollback to outer", ".commit" } },
        .{ .steps = &.{ ".begin", "!savepoint", "!release nothing", "!rollback to nothing", "+a", "commit" }, .delivered = &.{"a"} },
        .{ .steps = &.{ ".begin", "savepoint \"to\"", "+b", ";; rollback transaction x to savepoint 'TO';", "+c", "rollback;" } },
        .{ .steps = &.{ ".begin", "savepoint s", "+b", "rollback transaction x to s", "+c", "end" }, .delivered = &.{"c"} },
        .{ .steps = &.{ ".begin", "+a", ";\xef\xbb\xbfrollback" } },
        .{ .steps = &.{ ".begin", "+a", "explain savepoint s", "explain commit", "+b", ".commit" }, .delivered = &.{ "a", "b" } },
        // RELEASE also ends the savepoints inside the one it names.
        .{ .steps = &.{ ".begin", "savepoint b", "+a", "savepoint a", "savepoint b", "+x", "release a", "rollback to b", "+c", "commit" }, .delivered = &.{"c"} },
        // A savepoint inside a transaction that SQL text began is not the
        // owning transaction.
        .{ .steps = &.{ "begin", ".savepoint s", "+a", ".release s", "rollback" } },
        .{ .steps = &.{ "begin", ".savepoint s", "+a", ".release s", "commit" }, .delivered = &.{"a"} },
        .{ .steps = &.{ "begin; savepoint r", ".savepoint s", "+a", ".release s", "rollback to r", "commit" } },
        .{ .steps = &.{ "begin; savepoint r", ".savepoint s", "+a", "release r", "commit" }, .delivered = &.{"a"} },
    };

    fn step(db: *Database, text: [:0]const u8) !void {
        switch (text[0]) {
            '+' => try db.notify("messages", text[1..]),
            '!' => if (db.exec(text[1..])) |_| return error.TestUnexpectedSuccess else |_| {},
            '=' => {
                var stmt = try db.prepare(text[1..]);
                defer stmt.deinit();
                try stmt.expectDone();
            },
            '.' => {
                var words = std.mem.tokenizeScalar(u8, text[1..], ' ');
                const call = words.next().?;
                const name = words.next() orelse "";
                if (std.mem.eql(u8, call, "begin")) return db.begin();
                if (std.mem.eql(u8, call, "commit")) return db.commit();
                if (std.mem.eql(u8, call, "rollback")) return db.rollback();
                if (std.mem.eql(u8, call, "savepoint")) return db.savepoint(name);
                if (std.mem.eql(u8, call, "release")) return db.releaseSavepoint(name);
                unreachable;
            },
            else => try db.exec(text),
        }
    }
};

fn expectDelivered(sub: anytype, expected: []const []const u8) !void {
    for (expected) |payload| {
        var note = (try sub.tryReceive(std.testing.allocator)) orelse return error.TestMissingNotification;
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(payload, note.payload);
    }
    var extra = (try sub.tryReceive(std.testing.allocator)) orelse return;
    defer extra.deinit(std.testing.allocator);
    std.debug.print("unexpected notification: {s}\n", .{extra.payload});
    return error.TestUnexpectedNotification;
}

test "notifications follow a transaction that SQL text or SQLite ends" {
    var failures: usize = 0;
    for ([_]Database.CommitProtocol{ .plain_wal, .cwal }) |protocol| {
        if (protocol == .cwal and !cwal_set.available) continue;
        for (SqlEnd.cases) |case| {
            runSqlEnd(protocol, case) catch |err| {
                failures += 1;
                std.debug.print("{t} {t}:", .{ protocol, err });
                for (case.steps) |text| std.debug.print(" [{s}]", .{text});
                std.debug.print("\n", .{});
            };
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

fn runSqlEnd(protocol: Database.CommitProtocol, case: SqlEnd) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "sql-end.zova");
    var db = try Database.createWithOptions(db_path, .{ .commit_protocol = protocol });
    defer db.deinit();
    try db.exec("create table t(id integer primary key); insert into t values (1)");
    try db.exec("create table child(id integer references t(id) deferrable initially deferred)");
    var sub = try db.listen("messages");
    defer sub.deinit();

    for (case.steps, 0..) |text, index| {
        if (index + 1 == case.steps.len and case.delivered.len == 0) try expectDelivered(&sub, &.{});
        try SqlEnd.step(&db, text);
    }
    try expectDelivered(&sub, case.delivered);
    // The transaction is over: nothing of it is left for a later one, and a
    // notification outside a transaction is delivered at once.
    try db.notify("messages", "now");
    try expectDelivered(&sub, &.{"now"});
    try db.begin();
    try db.notify("messages", "next");
    try db.commit();
    try expectDelivered(&sub, &.{"next"});
}

test "a savepoint its notifications cannot follow does not start" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "savepoint-memory.zova");
    var db = try Database.create(db_path);
    defer db.deinit();
    var sub = try db.listen("messages");
    defer sub.deinit();

    try db.begin();
    try db.notify("messages", "a");
    const allocator = db.notifications.allocator;
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    db.notifications.allocator = failing.allocator();
    try std.testing.expectError(error.NoMemory, db.exec("savepoint s"));
    db.notifications.allocator = allocator;
    try std.testing.expectError(error.SqliteError, db.exec("release s"));
    try db.exec("commit");
    try expectDelivered(&sub, &.{"a"});
}

test "under CWAL a conflict discards the notifications of its transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "conflict.zova");
    var db = try Database.createWithOptions(db_path, .{ .commit_protocol = .cwal });
    defer db.deinit();
    try db.exec("create table t(id integer primary key)");
    var other = try Database.open(db_path);
    defer other.deinit();
    var sub = try db.listen("messages");
    defer sub.deinit();

    try db.begin();
    try db.exec("select * from t");
    try db.notify("messages", "lost");
    try other.exec("insert into t values (1)");
    try std.testing.expectError(error.Conflict, db.exec("insert into t values (2); commit"));
    try db.exec("rollback; begin; insert into t values (3); commit");
    try expectDelivered(&sub, &.{});
    try db.notify("messages", "now");
    try expectDelivered(&sub, &.{"now"});
}

test "a begin drops what a rollback outside Zova's statements left pending" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "unseen.zova");
    var db = try Database.create(db_path);
    defer db.deinit();
    var sub = try db.listen("messages");
    defer sub.deinit();

    try db.begin();
    try db.notify("messages", "lost");
    try std.testing.expectEqual(@as(c_int, sqlite.c.SQLITE_OK), sqlite.c.sqlite3_exec(db.sqlite_db.handle, "rollback", null, null, null));
    try db.begin();
    try db.notify("messages", "kept");
    try db.commit();
    try expectDelivered(&sub, &.{"kept"});
}
