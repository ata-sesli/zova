//! Public-only Database behavior tests. No private implementation helpers.

const Database = @import("zova.zig").Database;
const Notification = @import("zova.zig").Notification;
const NotificationSubscription = @import("zova.zig").NotificationSubscription;
const Pool = @import("pool.zig").Pool;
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

const cwal = @import("cwal/cwal.zig");
const zova = @import("zova.zig");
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
    for (SqlEnd.cases) |case| {
        runSqlEnd(case) catch |err| {
            failures += 1;
            std.debug.print("{t}:", .{err});
            for (case.steps) |text| std.debug.print(" [{s}]", .{text});
            std.debug.print("\n", .{});
        };
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

fn runSqlEnd(case: SqlEnd) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "sql-end.zova");
    var db = try Database.create(db_path);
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
    var db = try Database.create(db_path);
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

/// Run `sql` on `db`, whose transaction has read `t`, after another handle
/// committed to `t`: the transaction is lost.
fn loseTransaction(db: *Database, other: *Database, sql: [:0]const u8) !void {
    try db.exec("select * from t");
    try db.notify("messages", "lost");
    try other.exec("insert into t select coalesce(max(id), 0) + 1 from t");
    try std.testing.expectError(error.Conflict, db.exec(sql));
}

test "under CWAL notify fails after a lost transaction until its rollback (#845)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "after-conflict.zova");
    var db = try Database.create(db_path);
    defer db.deinit();
    try db.exec("create table t(id integer primary key)");
    var other = try Database.open(db_path);
    defer other.deinit();
    var sub = try db.listen("messages");
    defer sub.deinit();
    var others = try other.listen("messages");
    defer others.deinit();

    for ([_][2][:0]const u8{ .{ "begin", "insert into t values (100)" }, .{ "savepoint", "insert into t values (100)" }, .{ "begin", "drop table t" } }) |sql| {
        errdefer std.debug.print("{s}; {s}\n", .{ sql[0], sql[1] });
        for ([_][:0]const u8{ ".rollback", "rollback" }) |undo| {
            if (sql[0][0] == 'b') try db.begin() else try db.savepoint("s");
            try loseTransaction(&db, &other, sql[1]);
            try std.testing.expectError(error.Conflict, db.notify("messages", "after"));
            try std.testing.expectError(error.Conflict, db.exec("select zova_notify('messages', 'after')"));
            // Another handle is not affected, and a commit changes nothing.
            try other.notify("messages", "other");
            try expectDelivered(&others, &.{"other"});
            try std.testing.expectError(error.Conflict, db.commit());
            try std.testing.expectError(error.Conflict, db.notify("messages", "after"));
            try expectDelivered(&sub, &.{});
            if (undo[0] == '.') try db.rollback() else try db.exec(undo);
            try expectDelivered(&sub, &.{});
            try db.notify("messages", "now");
            try expectDelivered(&sub, &.{"now"});
        }
    }

    // Without the check, the listener hears of a change that was not saved.
    if (!cwal.hooks) return;
    try db.begin();
    try loseTransaction(&db, &other, "insert into t values (100)");
    cwal.fault.mutate = "notify-after-loss";
    defer cwal.fault.mutate = "";
    try db.notify("messages", "after");
    try expectDelivered(&sub, &.{"after"});
    try db.rollback();
}

test "under CWAL an open query that notifies fails after a lost transaction (#845)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "query-after-conflict.zova");
    var db = try Database.create(db_path);
    defer db.deinit();
    try db.exec("create table t(id integer primary key); create table u(id); insert into u values (1), (2), (3), (4)");
    var other = try Database.open(db_path);
    defer other.deinit();
    var sub = try db.listen("messages");
    defer sub.deinit();

    // The query starts before the `begin`, or in the transaction.
    for ([_]bool{ false, true }) |inside| {
        errdefer std.debug.print("^ query started inside: {}\n", .{inside});
        if (inside) try db.begin();
        var plain = try db.prepare("select id from u");
        defer plain.deinit();
        try std.testing.expectEqual(.row, try plain.step());
        var query = try db.prepare("select id, case when id > 2 then zova_notify('messages', 'q' || id) end from u");
        defer query.deinit();
        try std.testing.expectEqual(.row, try query.step());
        if (!inside) try db.begin();
        try loseTransaction(&db, &other, "insert into t values (100)");
        // It can be read up to the row that notifies.
        try std.testing.expectEqual(.row, try query.step());
        try std.testing.expectEqual(@as(i64, 2), query.columnInt64(0));
        for (0..2) |_| try std.testing.expectError(error.Conflict, query.step());
        // A query that does not notify can be read to its end.
        for (0..3) |_| try std.testing.expectEqual(.row, try plain.step());
        try std.testing.expectEqual(.done, try plain.step());
        try std.testing.expect(db.sqlite_db.conflicted());
        try db.rollback();
        try expectDelivered(&sub, &.{});
        // It runs again, and delivers.
        for (0..4) |_| try std.testing.expectEqual(.row, try query.step());
        try std.testing.expectEqual(.done, try query.step());
        try expectDelivered(&sub, &.{ "q3", "q4" });
    }
}

/// Open `path` again, or a new database in memory, with a table `t`.
fn openWithTable(path: ?[:0]const u8) !Database {
    var db = if (path) |p| try Database.create(p) else try Database.createMemory();
    errdefer db.deinit();
    try db.exec("create table t(id integer primary key); insert into t values (1), (2)");
    return db;
}

test "notify is refused in a transaction that SQL text began (#852)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "text-begin.zova");
    for ([_]?[:0]const u8{ db_path, null }) |path| {
        errdefer std.debug.print("^ in memory: {}\n", .{path == null});
        var db = try openWithTable(path);
        defer db.deinit();
        var sub = try db.listen("messages");
        defer sub.deinit();
        for ([_][:0]const u8{ "begin", "/* x */ BEGIN immediate", "=begin", "savepoint s", "select 1; begin" }) |begin|
            for ([_][:0]const u8{ "commit", "rollback", ".commit", ".rollback" }) |end| {
                errdefer std.debug.print("^ {s}; {s}\n", .{ begin, end });
                try SqlEnd.step(&db, begin);
                try std.testing.expectError(error.InvalidArgument, db.notify("messages", "x"));
                try std.testing.expectError(error.SqliteError, db.exec("select zova_notify('messages', 'x')"));
                try db.exec("insert into t select max(id) + 1 from t");
                try std.testing.expectError(error.InvalidArgument, db.notify("messages", "x"));
                // A savepoint of Zova's has a scope.
                try db.savepoint("inner");
                try db.notify("messages", "kept");
                try db.releaseSavepoint("inner");
                try SqlEnd.step(&db, end);
                try expectDelivered(&sub, if (std.mem.endsWith(u8, end, "commit")) &.{"kept"} else &.{});
                try db.notify("messages", "now");
                try expectDelivered(&sub, &.{"now"});
            };
        // Not the caller's transaction: a query's own read, and a write that
        // has rows left, which holds nothing for a call beside it.
        for ([_][:0]const u8{ "select id from t", "update t set id = id returning id" }) |sql| {
            var open = try db.prepare(sql);
            defer open.deinit();
            try std.testing.expectEqual(.row, try open.step());
            try db.notify("messages", "beside");
            try expectDelivered(&sub, &.{"beside"});
        }
        // A `begin` beside an open query.
        var query = try db.prepare("select id from t");
        defer query.deinit();
        try std.testing.expectEqual(.row, try query.step());
        try db.exec("begin");
        try std.testing.expectError(error.InvalidArgument, db.notify("messages", "x"));
        try db.exec("rollback");
        // And one of Zova's after it.
        try db.begin();
        try db.notify("messages", "call");
        try db.commit();
        try expectDelivered(&sub, &.{"call"});
    }
}

test "under CWAL a conflict comes before the refusal of a transaction that SQL text began (#852)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "text-conflict.zova");
    var db = try openWithTable(db_path);
    defer db.deinit();
    var other = try Database.open(db_path);
    defer other.deinit();
    var sub = try db.listen("messages");
    defer sub.deinit();
    try db.exec("begin; select * from t");
    try other.exec("insert into t values (3)");
    try std.testing.expectError(error.Conflict, db.exec("insert into t values (4)"));
    try std.testing.expectError(error.Conflict, db.notify("messages", "x"));
    try db.exec("rollback");
    try db.notify("messages", "now");
    try expectDelivered(&sub, &.{"now"});
}

test "a callback may notify while Zova's own transaction is open (#852)" {
    const Report = struct {
        db: *Database,
        inside: usize = 0,

        fn run(context: ?*anyopaque, _: zova.Progress) zova.Error!void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (sqlite.c.sqlite3_get_autocommit(self.db.sqlite_db.handle) == 0) self.inside += 1;
            try self.db.notify("messages", "progress");
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    var db = try openWithTable(try testingDbPath(&buffers[0], tmp.sub_path[0..], "progress.zova"));
    defer db.deinit();
    var sub = try db.listen("messages");
    defer sub.deinit();
    // A transaction of SQL text before it changes nothing.
    try db.exec("begin; commit");
    var report: Report = .{ .db = &db };
    const progress: zova.ProgressCallback = .{ .context = &report, .report = Report.run };
    try db.backupTo(try testingDbPath(&buffers[1], tmp.sub_path[0..], "progress-backup.zova"), .{ .progress = progress });
    try db.compactTo(try testingDbPath(&buffers[2], tmp.sub_path[0..], "progress-compact.zova"), .{ .progress = progress });
    try std.testing.expect(report.inside > 0);
    var note = (try sub.tryReceive(std.testing.allocator)).?;
    note.deinit(std.testing.allocator);
}

test "in memory notify delivers at once after SQLite ended the transaction" {
    var db = try Database.create(":memory:");
    defer db.deinit();
    try db.exec("create table t(id integer primary key); insert into t values (1)");
    var sub = try db.listen("messages");
    defer sub.deinit();
    try db.begin();
    try db.notify("messages", "lost");
    try std.testing.expectError(error.Constraint, db.exec("insert or rollback into t values (1)"));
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

/// A handle that has `t` with row 1, and a subscription to its messages.
/// Without a file it is in memory: no commit protocol.
const Single = struct {
    tmp: std.testing.TmpDir,
    db: Database,
    sub: NotificationSubscription,

    fn init(self: *Single, in_memory: bool) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        self.db = if (in_memory) try Database.createMemory() else try Database.create(try testingDbPath(&path_buffer, self.tmp.sub_path[0..], "single.zova"));
        errdefer self.db.deinit();
        try self.db.exec("create table t(id integer primary key); insert into t values (1); create table u(x); insert into u values (1), (2)");
        try self.db.exec("create trigger told after insert on t when new.id >= 100 begin select zova_notify('messages', 'trigger ' || new.id); end");
        self.sub = try self.db.listen("messages");
    }

    fn deinit(self: *Single) void {
        self.sub.deinit();
        self.db.deinit();
        self.tmp.cleanup();
    }

    /// Run each text and expect what it alone delivered.
    fn run(steps: []const Step) !void {
        for ([_]bool{ false, true }) |in_memory| {
            var s: Single = undefined;
            try s.init(in_memory);
            defer s.deinit();
            for (steps) |step| {
                errdefer std.debug.print("in memory {}: [{s}]\n", .{ in_memory, step.sql });
                const failed = if (s.db.exec(step.sql)) false else |_| true;
                try std.testing.expectEqual(step.fails, failed);
                try expectDelivered(&s.sub, step.delivers);
            }
        }
    }

    const Step = struct { sql: [:0]const u8, delivers: []const []const u8 = &.{}, fails: bool = false };
};

test "a single write delivers its notifications when it is saved, and none if it fails" {
    try Single.run(&.{
        .{ .sql = "insert into t select 2 where zova_notify('messages', 'saved')", .delivers = &.{"saved"} },
        // The second row violates the key after both have notified.
        .{ .sql = "insert into t select x from (select 5 x union all select 1) where zova_notify('messages', 'lost ' || x)", .fails = true },
        .{ .sql = "insert or rollback into t select 1 where zova_notify('messages', 'lost')", .fails = true },
        .{ .sql = "insert or ignore into t select 1 where zova_notify('messages', 'nothing to do')", .delivers = &.{"nothing to do"} },
        .{ .sql = "create table made as select zova_notify('messages', 'made') n", .delivers = &.{"made"} },
        .{ .sql = "create temp table own as select zova_notify('messages', 'temp') n", .delivers = &.{"temp"} },
        // A trigger, one row and many.
        .{ .sql = "insert into t values (100)", .delivers = &.{"trigger 100"} },
        .{ .sql = "insert into t values (101), (102)", .delivers = &.{ "trigger 101", "trigger 102" } },
        .{ .sql = "insert into t values (103), (1)", .fails = true },
        // Each statement of one text on its own.
        .{ .sql = "insert into t values (104); insert into t values (105), (1)", .delivers = &.{"trigger 104"}, .fails = true },
        // Nothing stays behind.
        .{ .sql = "select 1" },
        .{ .sql = "select zova_notify('messages', 'query')", .delivers = &.{"query"} },
    });
}

test "a query outside a transaction still delivers at once" {
    var s: Single = undefined;
    try s.init(false);
    defer s.deinit();
    var query = try s.db.prepare("select zova_notify('messages', 'row ' || x) from u");
    defer query.deinit();
    try std.testing.expectEqual(.row, try query.step());
    try expectDelivered(&s.sub, &.{"row 1"});
    // A write inside the query's loop has its own.
    try s.db.exec("insert into t values (100)");
    try expectDelivered(&s.sub, &.{"trigger 100"});
    try std.testing.expectError(error.Constraint, s.db.exec("insert into t values (101), (1)"));
    try expectDelivered(&s.sub, &.{});
    try std.testing.expectEqual(.row, try query.step());
    try expectDelivered(&s.sub, &.{"row 2"});
    try std.testing.expectEqual(.done, try query.step());
    try expectDelivered(&s.sub, &.{});
}

test "a write with rows left delivers when it ends" {
    const End = enum { done, reset, finalize };
    for ([_]bool{ false, true }) |in_memory| for (std.enums.values(End)) |end| {
        errdefer std.debug.print("{t}, in memory {}\n", .{ end, in_memory });
        var s: Single = undefined;
        try s.init(in_memory);
        defer s.deinit();
        var write = try s.db.prepare("insert into t values (100), (101) returning id, zova_notify('messages', 'returned')");
        {
            defer if (end != .finalize) write.deinit();
            try std.testing.expectEqual(.row, try write.step());
            try expectDelivered(&s.sub, &.{});
            // A query beside it changes nothing.
            try s.db.exec("select zova_notify('messages', 'query')");
            try expectDelivered(&s.sub, &.{"query"});
            switch (end) {
                .done => {
                    try std.testing.expectEqual(.row, try write.step());
                    try expectDelivered(&s.sub, &.{});
                    try std.testing.expectEqual(.done, try write.step());
                },
                .reset => try write.reset(),
                .finalize => try write.finalize(),
            }
        }
        var n: usize = 0;
        while (try s.sub.tryReceive(std.testing.allocator)) |note| : (n += 1) @constCast(&note).deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 4), n);
        // Once: running it again is a new write.
        try s.db.exec("select 1");
        try expectDelivered(&s.sub, &.{});
    };
}

test "a write with rows left that a transaction takes over delivers with it" {
    for ([_]bool{ false, true }) |in_memory| for ([_]bool{ false, true }) |sql_text| for ([_]bool{ false, true }) |commit| {
        errdefer std.debug.print("in memory {}, sql text {}, commit {}\n", .{ in_memory, sql_text, commit });
        var s: Single = undefined;
        try s.init(in_memory);
        defer s.deinit();
        var write = try s.db.prepare("insert into t values (100) returning id");
        defer write.deinit();
        try std.testing.expectEqual(.row, try write.step());
        if (sql_text) try s.db.exec("begin") else try s.db.begin();
        try std.testing.expectEqual(.done, try write.step());
        try expectDelivered(&s.sub, &.{});
        if (!sql_text) try s.db.notify("messages", "own");
        try s.db.exec("savepoint a; release a");
        try expectDelivered(&s.sub, &.{});
        if (sql_text) try s.db.exec(if (commit) "commit" else "rollback") else if (commit) try s.db.commit() else try s.db.rollback();
        try expectDelivered(&s.sub, if (!commit) &.{} else if (sql_text) &.{"trigger 100"} else &.{ "trigger 100", "own" });
        try s.db.notify("messages", "now");
        try expectDelivered(&s.sub, &.{"now"});
    };
}

test "a write beside one with rows left delivers when both are saved" {
    for ([_]bool{ false, true }) |in_memory| {
        errdefer std.debug.print("in memory {}\n", .{in_memory});
        var s: Single = undefined;
        try s.init(in_memory);
        defer s.deinit();
        var write = try s.db.prepare("insert into t values (100) returning id");
        defer write.deinit();
        try std.testing.expectEqual(.row, try write.step());
        try s.db.exec("insert into t values (101)");
        // It fails alone: the other two go on.
        try std.testing.expectError(error.Constraint, s.db.exec("insert into t values (102), (1)"));
        try expectDelivered(&s.sub, &.{});
        try write.reset();
        try expectDelivered(&s.sub, &.{ "trigger 100", "trigger 101" });
        // SQLite rolls back both.
        try s.db.exec("delete from t where id >= 100");
        try std.testing.expectEqual(.row, try write.step());
        try std.testing.expectError(error.Constraint, s.db.exec("insert or rollback into t select 1 where zova_notify('messages', 'lost')"));
        write.reset() catch {};
        try expectDelivered(&s.sub, &.{});
        try std.testing.expectEqual(@as(i64, 0), try count(&s.db, "select count(*) from t where id >= 100"));
    }
}

test "a write on a pool's handle delivers to every subscriber once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "pool.zova");
    {
        var db = try Database.create(db_path);
        defer db.deinit();
        try db.exec("create table t(id integer primary key); insert into t values (1)");
    }
    const pool = try Pool.open(std.testing.allocator, db_path, .{ .writer_count = 2 });
    defer pool.deinit() catch {};
    const a = try pool.acquireWriter(null);
    defer pool.release(a);
    const b = try pool.acquireWriter(null);
    defer pool.release(b);
    var first = try a.listen("messages");
    defer first.deinit();
    var second = try b.listen("messages");
    defer second.deinit();
    try std.testing.expectError(error.Constraint, a.exec("insert into t select 1 where zova_notify('messages', 'lost')"));
    try a.exec("insert into t select 2 where zova_notify('messages', 'saved')");
    try b.exec("insert into t select 3 where zova_notify('messages', 'too')");
    try expectDelivered(&first, &.{ "saved", "too" });
    try expectDelivered(&second, &.{ "saved", "too" });
}

fn count(db: *Database, sql: [:0]const u8) !i64 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    _ = try stmt.step();
    return stmt.columnInt64(0);
}

/// `run(sql)`: 1, or 0 if it failed. `fail()`: an error.
fn runSql(context: ?*sqlite.c.sqlite3_context, _: c_int, argv: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
    const db: *Database = @ptrCast(@alignCast(sqlite.c.sqlite3_user_data(context)));
    const text: [*:0]const u8 = @ptrCast(sqlite.c.sqlite3_value_text(argv[0]));
    db.exec(std.mem.span(text)) catch return sqlite.c.sqlite3_result_int(context, 0);
    sqlite.c.sqlite3_result_int(context, 1);
}

test "a write that succeeds beside one that was rolled back delivers" {
    const End = enum { step, reset, finalize };
    for ([_]bool{ false, true }) |in_memory| for (std.enums.values(End)) |end| for ([_]bool{ false, true }) |by_query| {
        errdefer std.debug.print("{t}, in memory {}, by a query {}\n", .{ end, in_memory, by_query });
        var s: Single = undefined;
        try s.init(in_memory);
        defer s.deinit();
        try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_function_v2(s.db.sqlite_db.handle, "no_memory", 0, sqlite.c.SQLITE_UTF8, null, noMemory, null, null, null));
        var write = try s.db.prepare("insert into t values (100) returning id");
        {
            defer if (end != .finalize) write.deinit();
            try std.testing.expectEqual(.row, try write.step());
            // Either rolls back everything.
            if (by_query)
                try std.testing.expectError(error.NoMemory, s.db.exec("select no_memory() from u"))
            else
                try std.testing.expectError(error.Constraint, s.db.exec("insert or rollback into t values (1)"));
            try expectDelivered(&s.sub, &.{});
            try s.db.exec("insert into t values (101)");
            // It reports its own loss.
            switch (end) {
                .step => if (write.step()) |_| {} else |_| {},
                .reset => write.reset() catch {},
                .finalize => write.finalize() catch {},
            }
        }
        // What is delivered is what is saved.
        try std.testing.expectEqual(@as(i64, 0), try count(&s.db, "select count(*) from t where id = 100"));
        const kept = try count(&s.db, "select count(*) from t where id = 101") == 1;
        try std.testing.expect(kept or end == .step);
        try expectDelivered(&s.sub, if (kept) &.{"trigger 101"} else &.{});
        try s.db.exec("insert into t values (102)");
        try expectDelivered(&s.sub, &.{"trigger 102"});
    };
}

/// `ends()` ends the write in `ending` as `how` says.
const Ender = struct {
    const How = enum { rows, reset, finalize };
    var write: ?*sqlite.Statement = null;
    var how: How = .rows;
    var failed: ?anyerror = null;

    fn call(context: ?*sqlite.c.sqlite3_context, _: c_int, _: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
        if (write) |statement| {
            write = null;
            run(statement) catch |err| {
                failed = err;
            };
        }
        sqlite.c.sqlite3_result_int(context, 1);
    }

    fn run(statement: *sqlite.Statement) !void {
        switch (how) {
            .rows => while (try statement.step() == .row) {},
            .reset => try statement.reset(),
            .finalize => try statement.finalize(),
        }
    }
};

/// Of a write that ends well in a function of another, and of that one, which
/// may fail: what is delivered is what is saved (#879).
fn endsInsideAnother() !void {
    var wrong: usize = 0;
    for ([_]bool{ false, true }) |in_memory| for ([_]bool{ false, true }) |query_open| for (std.enums.values(Ender.How)) |how| for ([_][:0]const u8{
        "insert into t select x + ends() - 1 from (select 200 x union all select 201)",
        "insert into t select x + ends() - 1 from (select 200 x union all select 1)",
        "insert or fail into t select x + ends() - 1 from (select 200 x union all select 1)",
        "insert or rollback into t select x + ends() - 1 from (select 200 x union all select 1)",
    }) |second| {
        var s: Single = undefined;
        try s.init(in_memory);
        defer s.deinit();
        if (sqlite.c.sqlite3_create_function_v2(s.db.sqlite_db.handle, "ends", 0, sqlite.c.SQLITE_UTF8, null, Ender.call, null, null, null) != sqlite.c.SQLITE_OK) return error.SqliteError;
        var query = try s.db.prepare("select x from u");
        defer query.deinit();
        if (query_open) try std.testing.expectEqual(.row, try query.step());
        var first = try s.db.prepare("insert into t values (100), (101) returning id");
        defer if (how != .finalize) first.deinit();
        try std.testing.expectEqual(.row, try first.step());
        Ender.write = &first;
        Ender.how = how;
        Ender.failed = null;
        s.db.exec(second) catch {};
        try std.testing.expectEqual(null, Ender.failed);
        try std.testing.expectEqual(null, Ender.write);
        if (query_open) try query.reset();
        var right = true;
        var delivered: i64 = 0;
        while (try s.sub.tryReceive(std.testing.allocator)) |note| : (delivered += 1) {
            defer @constCast(&note).deinit(std.testing.allocator);
            var buffer: [100]u8 = undefined;
            const id = note.payload["trigger ".len..];
            if (try count(&s.db, try std.fmt.bufPrintSentinel(&buffer, "select count(*) from t where id = {s}", .{id}, 0)) != 1) right = false;
        }
        const saved = try count(&s.db, "select count(*) from t where id >= 100");
        // `or fail` keeps its row 200, without its message.
        const without = @intFromBool(std.mem.startsWith(u8, second, "insert or fail"));
        if (right and delivered == saved - without) continue;
        wrong += 1;
        std.debug.print("in memory {}, a query is open {}, {t}, [{s}]: {d} delivered, {d} saved\n", .{ in_memory, query_open, how, second, delivered, saved });
    };
    try std.testing.expectEqual(0, wrong);
}

test "#879: a write that ends in a function of another delivers if it is saved" {
    try endsInsideAnother();
}

test "#879: the test sees each of the three causes" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    defer cwal.fault.mutate = "";
    for ([_][]const u8{ "ended-write-handed-over", "failed-write-takes-all-messages", "or-fail-takes-all-messages" }) |name| {
        cwal.fault.mutate = name;
        try std.testing.expectError(error.TestExpectedEqual, endsInsideAnother());
    }
}

test "a statement that fails in a transaction does not take back its notifications" {
    for ([_]bool{ false, true }) |in_memory| {
        var s: Single = undefined;
        try s.init(in_memory);
        defer s.deinit();
        try s.db.begin();
        try std.testing.expectError(error.Constraint, s.db.exec("insert into t values (100), (1)"));
        try s.db.exec("savepoint s");
        try std.testing.expectError(error.Constraint, s.db.exec("insert into t values (101), (1)"));
        try s.db.exec("rollback to s");
        try expectDelivered(&s.sub, &.{});
        try s.db.commit();
        try expectDelivered(&s.sub, &.{"trigger 100"});
    }
}

fn noMemory(context: ?*sqlite.c.sqlite3_context, _: c_int, _: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
    sqlite.c.sqlite3_result_error_nomem(context);
}

fn fail(context: ?*sqlite.c.sqlite3_context, _: c_int, _: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
    sqlite.c.sqlite3_result_error(context, "failed", -1);
}

test "a write that a query's function runs delivers if it is saved" {
    for ([_]bool{ false, true }) |in_memory| {
        var s: Single = undefined;
        try s.init(in_memory);
        defer s.deinit();
        const handle = s.db.sqlite_db.handle;
        try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_function_v2(handle, "run", 1, sqlite.c.SQLITE_UTF8, &s.db, runSql, null, null, null));
        try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_function_v2(handle, "fail", 0, sqlite.c.SQLITE_UTF8, null, fail, null, null, null));
        try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_function_v2(handle, "no_memory", 0, sqlite.c.SQLITE_UTF8, null, noMemory, null, null, null));
        const steps = [_]Single.Step{
            // In a query, each write is on its own.
            .{ .sql = "select run('insert into t values (100)'), run('insert into t values (101), (1)')", .delivers = &.{"trigger 100"} },
            .{ .sql = "select run('insert into t values (102)'), fail()", .delivers = &.{"trigger 102"}, .fails = true },
            // SQLite rolls back nothing: the query reads no table.
            .{ .sql = "select run('insert into t values (106)'), no_memory()", .delivers = &.{"trigger 106"}, .fails = true },
            // In a write, it is refused.
            .{ .sql = "insert into u select run('insert into t values (103)')" },
            .{ .sql = "insert into u select run('insert into t values (104), (1)') + 0 * zova_notify('messages', 'outer')", .delivers = &.{"outer"} },
            .{ .sql = "insert into u select run('insert into t values (105)') + fail()", .fails = true },
        };
        for (steps) |step| {
            errdefer std.debug.print("in memory {}: [{s}]\n", .{ in_memory, step.sql });
            const failed = if (s.db.exec(step.sql)) false else |_| true;
            try std.testing.expectEqual(step.fails, failed);
            try expectDelivered(&s.sub, step.delivers);
        }
        // Delivered is what was saved.
        try std.testing.expectEqual(@as(i64, 3), try count(&s.db, "select count(*) from t where id >= 100"));
    }
}
