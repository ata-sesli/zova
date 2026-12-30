//! Public-only Database behavior tests. No private implementation helpers.

const Database = @import("zova.zig").Database;
const Error = @import("zova.zig").Error;
const createGraphStore = @import("zova.zig").createGraphStore;
const cwal_set = @import("database/cwal_set.zig");
const sqlite = @import("sqlite.zig");
const std = @import("std");
const testingCount = @import("zova_test_support.zig").testingCount;
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const testingQuickCheckOk = @import("zova_test_support.zig").testingQuickCheckOk;

test "memory rollback and savepoints match file backed behavior" {
    var db = try Database.createMemory();
    defer db.deinit();

    try db.exec("create table notes (body text not null)");
    try db.exec("insert into notes (body) values ('committed')");

    try db.begin();
    try db.exec("insert into notes (body) values ('rolled back')");
    try db.rollback();
    try std.testing.expectEqual(@as(i64, 1), try testingCount(&db, "select count(*) from notes"));

    try db.savepoint("sp");
    try db.exec("insert into notes (body) values ('savepoint rolled back')");
    try db.rollbackToSavepoint("sp");
    try db.releaseSavepoint("sp");
    try std.testing.expectEqual(@as(i64, 1), try testingCount(&db, "select count(*) from notes"));

    try db.savepoint("sp_keep");
    try db.exec("insert into notes (body) values ('savepoint kept')");
    try db.releaseSavepoint("sp_keep");
    try std.testing.expectEqual(@as(i64, 2), try testingCount(&db, "select count(*) from notes"));
}

test "a second graph bind keeps the bound store and savepoints reject management" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "graph-replace-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "graph-replace-store.zova");
    var invalid_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const invalid_path = try testingDbPath(&invalid_buffer, tmp.sub_path[0..], "graph-replace-invalid.zova");
    try createGraphStore(store_path);
    {
        var invalid = try Database.create(invalid_path);
        invalid.deinit();
    }
    var db = try Database.create(main_path);
    defer db.deinit();
    try db.bindGraphStore(store_path);
    try db.createGraph("deps");
    try std.testing.expectError(error.BoundStoreExists, db.bindGraphStore(invalid_path));
    try std.testing.expectError(error.NotZovaDatabase, db.bindNamedStore(.graph, "other", invalid_path));
    try std.testing.expect(try db.hasGraph("deps"));

    try db.savepoint("management_guard");
    try std.testing.expectError(error.ObjectTransactionActive, db.bindGraphStore(store_path));
    try std.testing.expectError(error.ObjectTransactionActive, db.unbindGraphStore());
    try db.rollbackToSavepoint("management_guard");
    try db.releaseSavepoint("management_guard");
}

test "savepoints roll back zova records objects and vectors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "savepoints.zova");

    var db = try Database.create(db_path);
    defer db.deinit();

    try db.exec("create table notes (body text not null)");
    const readable_object = try db.putObject("readable inside savepoint");
    var pending_writer = try db.objectWriter(std.testing.allocator);
    defer pending_writer.deinit();
    try pending_writer.write("writer finish blocked inside savepoint");

    try db.exec("begin immediate");
    try db.exec("insert into notes (body) values ('outer')");

    try db.savepoint("sp_vectors");
    try db.exec("insert into notes (body) values ('rolled back')");
    var readable = try db.getObject(std.testing.allocator, readable_object);
    defer readable.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, "readable inside savepoint", readable.bytes);
    var range_buffer: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 8), try db.readObjectRange(readable_object, 0, &range_buffer));
    try std.testing.expectEqualSlices(u8, "readable", &range_buffer);
    // Synchronous object mutations join the savepoint; only the streaming
    // writer, which holds no transaction across writes, still rejects it.
    const savepoint_object = try db.putObject("savepoint object");
    try std.testing.expect(try db.hasObject(savepoint_object));
    try db.deleteObject(readable_object);
    try std.testing.expect(!try db.hasObject(readable_object));
    try std.testing.expectError(error.ObjectTransactionActive, pending_writer.finish());
    try db.createVectorCollection("save_vectors", .{ .dimensions = 2, .metric = .l2 });
    try db.putVector("save_vectors", "v1", .{ .f32 = &.{ 1.0, 2.0 } });
    try db.rollbackToSavepoint("sp_vectors");
    try db.releaseSavepoint("sp_vectors");

    try std.testing.expect(!try db.hasVectorCollection("save_vectors"));
    try std.testing.expect(!try db.hasObject(savepoint_object));
    try std.testing.expect(try db.hasObject(readable_object));

    try db.savepoint("sp_release");
    try db.exec("insert into notes (body) values ('kept')");
    try db.createVectorCollection("kept_vectors", .{ .dimensions = 2, .metric = .l2 });
    try db.releaseSavepoint("sp_release");
    try db.exec("commit");

    try pending_writer.cancel();
    const kept_object = try db.putObject("kept savepoint object");
    try std.testing.expect(try db.hasObject(kept_object));
    try std.testing.expect(try db.hasVectorCollection("kept_vectors"));
    try std.testing.expectEqual(@as(i64, 2), try testingCount(&db, "select count(*) from notes"));
    try std.testing.expectEqual(@as(i64, 0), try testingCount(&db, "select count(*) from notes where body = 'rolled back'"));
    try testingQuickCheckOk(&db);
}

test "scoped savepoint helper releases rolls back nests and reports cleanup failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "scoped-savepoints.zova");

    var db = try Database.create(db_path);
    defer db.deinit();

    try db.exec("create table notes (body text not null)");
    try db.exec("begin immediate");

    const Ctx = struct {
        db: *Database,
        invoked: *bool,

        fn insertKept(self: *@This()) Error!void {
            self.invoked.* = true;
            try self.db.exec("insert into notes (body) values ('kept scoped')");
        }

        fn insertThenFail(self: *@This()) Error!void {
            self.invoked.* = true;
            try self.db.exec("insert into notes (body) values ('rolled back scoped')");
            return error.InvalidArgument;
        }

        fn insertInner(self: *@This()) Error!void {
            try self.db.exec("insert into notes (body) values ('inner rolled back')");
        }

        fn nestedThenFail(self: *@This()) Error!void {
            self.invoked.* = true;
            try self.db.exec("insert into notes (body) values ('outer rolled back')");
            try self.db.withSavepoint("sp_inner", self, @This().insertInner);
            return error.InvalidArgument;
        }

        fn releaseManually(self: *@This()) Error!void {
            self.invoked.* = true;
            try self.db.exec("insert into notes (body) values ('manual release kept')");
            try self.db.releaseSavepoint("sp_manual");
        }
    };

    var invoked = false;
    var ctx = Ctx{ .db = &db, .invoked = &invoked };

    try db.withSavepoint("sp_keep", &ctx, Ctx.insertKept);
    try std.testing.expect(invoked);

    invoked = false;
    try std.testing.expectError(error.InvalidArgument, db.withSavepoint("sp_fail", &ctx, Ctx.insertThenFail));
    try std.testing.expect(invoked);

    invoked = false;
    try std.testing.expectError(error.InvalidArgument, db.withSavepoint("sp_outer", &ctx, Ctx.nestedThenFail));
    try std.testing.expect(invoked);

    invoked = false;
    try std.testing.expectError(error.InvalidArgument, db.withSavepoint("bad name", &ctx, Ctx.insertKept));
    try std.testing.expect(!invoked);

    invoked = false;
    try std.testing.expectError(error.SqliteError, db.withSavepoint("sp_manual", &ctx, Ctx.releaseManually));
    try std.testing.expect(invoked);

    try db.exec("commit");
    try std.testing.expectEqual(@as(i64, 2), try testingCount(&db, "select count(*) from notes"));
    try std.testing.expectEqual(@as(i64, 1), try testingCount(&db, "select count(*) from notes where body = 'kept scoped'"));
    try std.testing.expectEqual(@as(i64, 1), try testingCount(&db, "select count(*) from notes where body = 'manual release kept'"));
    try std.testing.expectEqual(@as(i64, 0), try testingCount(&db, "select count(*) from notes where body like '%rolled back%'"));
}

test "a callback that ends the savepoint itself keeps the caller's transaction as it left it" {
    const End = enum { release, rollback, commit };
    const Ctx = struct {
        db: *Database,
        end: End,
        fail: bool,

        fn run(self: *@This()) Error!void {
            try self.db.exec("insert into t values (2)");
            switch (self.end) {
                .release => try self.db.releaseSavepoint("sp"),
                .rollback => try self.db.rollback(),
                .commit => try self.db.commit(),
            }
            if (self.fail) return error.InvalidArgument;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "savepoint-ended.zova");
    var db = try Database.create(path);
    defer db.deinit();
    try db.exec("create table t(v integer)");
    var other = try Database.open(path);
    defer other.deinit();
    for (std.enums.values(End)) |end| for ([_]bool{ false, true }) |fail| for ([_]bool{ false, true }) |inside| {
        errdefer std.debug.print("^ {t}, fail {}, inside {}\n", .{ end, fail, inside });
        try db.exec("delete from t");
        if (inside) {
            try db.begin();
            try db.exec("insert into t values (1)");
        }
        var ctx: Ctx = .{ .db = &db, .end = end, .fail = fail };
        try std.testing.expectError(error.SqliteError, db.withSavepoint("sp", &ctx, Ctx.run));
        try db.exec("insert into t values (4)");
        if (inside and end == .release) try db.commit();
        const kept: i64 = if (end == .rollback) 0 else if (inside) 3 else 2;
        try std.testing.expectEqual(4 + kept, try testingCount(&other, "select sum(v) from t"));
    };
}

test "a savepoint helper whose release fails leaves no transaction of its own open (#664)" {
    const Ctx = struct {
        db: *Database,
        fail: bool = false,
        running: ?sqlite.Statement = null,

        fn breakForeignKey(self: *@This()) Error!void {
            try self.db.exec("insert into child(parent) values (99)");
        }

        fn leaveWriteRunning(self: *@This()) Error!void {
            self.running = try self.db.prepare("insert into parent(id) values (7), (8) returning id");
            _ = try self.running.?.step();
            if (self.fail) return error.InvalidArgument;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "savepoint-release.zova");
    var db = try Database.create(path);
    defer db.deinit();
    try db.exec("pragma foreign_keys = on");
    try db.exec("create table parent(id integer primary key)");
    try db.exec("create table child(parent integer references parent(id) deferrable initially deferred)");

    // The release is the commit, and the foreign key fails it.
    var ctx: Ctx = .{ .db = &db };
    try std.testing.expectError(error.Constraint, db.withSavepoint("sp", &ctx, Ctx.breakForeignKey));
    try db.exec("insert into parent(id) values (1)");

    // SQLite releases no savepoint while a write still runs.
    for ([_]bool{ false, true }) |fail| {
        ctx = .{ .db = &db, .fail = fail };
        try std.testing.expectError(error.Busy, db.withSavepoint("sp", &ctx, Ctx.leaveWriteRunning));
        ctx.running.?.deinit();
        try db.begin();
        try db.rollback();
    }

    // Another handle sees the later write and nothing of the failed calls.
    try db.exec("insert into parent(id) values (2)");
    var other = try Database.open(path);
    defer other.deinit();
    try std.testing.expectEqual(@as(i64, 2), try testingCount(&other, "select count(*) from parent"));
    try std.testing.expectEqual(@as(i64, 0), try testingCount(&other, "select count(*) from child"));

    // A transaction the caller opened stays open, with its earlier write.
    try db.begin();
    try db.exec("insert into parent(id) values (3)");
    ctx = .{ .db = &db };
    try std.testing.expectError(error.Busy, db.withSavepoint("sp", &ctx, Ctx.leaveWriteRunning));
    ctx.running.?.deinit();
    try db.commit();
    try std.testing.expectEqual(@as(i64, 3), try testingCount(&other, "select count(*) from parent"));
}

test "a savepoint helper that ends in a conflict blocks only the caller's own transaction (#664)" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Ctx = struct {
        db: *Database,
        other: *Database,
        ignore: bool = false,

        fn conflict(self: *@This()) Error!void {
            _ = testingCount(self.db, "select count(*) from t") catch return error.Misuse;
            self.other.exec("insert into t values (1)") catch return error.Misuse;
            self.db.exec("insert into t values (100)") catch |err| {
                if (!self.ignore) return err;
            };
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "savepoint-conflict.zova");
    var db = try Database.create(path);
    defer db.deinit();
    try db.exec("create table t(v integer)");
    var other = try Database.open(path);
    defer other.deinit();

    // `ignore`: the callback hides the error, so the release meets it.
    for ([_]bool{ false, true }, 1..) |ignore, round| {
        var ctx: Ctx = .{ .db = &db, .other = &other, .ignore = ignore };
        try std.testing.expectError(error.Conflict, db.withSavepoint("sp", &ctx, Ctx.conflict));
        try db.exec("insert into t values (10)");
        try std.testing.expectEqual(@as(i64, @intCast(round)), try testingCount(&other, "select count(*) from t where v = 10"));

        // The caller's transaction waits for the caller's rollback, also when
        // the helper runs again.
        try db.begin();
        try std.testing.expectError(error.Conflict, db.withSavepoint("sp", &ctx, Ctx.conflict));
        try std.testing.expectError(error.Conflict, db.withSavepoint("sp", &ctx, Ctx.conflict));
        try std.testing.expectError(error.Conflict, db.exec("insert into t values (100)"));
        try std.testing.expectError(error.Conflict, db.commit());
        try db.rollback();
        try db.exec("insert into t values (20)");
    }
    try std.testing.expectEqual(@as(i64, 0), try testingCount(&other, "select count(*) from t where v = 100"));
}

test "a value or row over SQLite's length limit takes the transaction with it, unless its write has a savepoint (#924)" {
    const Write = struct {
        sql: [:0]const u8,
        /// Whether the transaction goes on. SQLite opens a savepoint for a
        /// write that can fail after it has changed a row.
        goes_on: bool,
        /// Whether `?1` is a value over the limit, which SQLite refuses
        /// before the write starts.
        bound: bool = false,
    };
    const writes = [_]Write{
        .{ .sql = "insert into plain values (2, zeroblob(3000), null)", .goes_on = false },
        // Each value fits, but not the row.
        .{ .sql = "insert into plain values (2, zeroblob(900), zeroblob(900))", .goes_on = false },
        .{ .sql = "insert into keyed values (2, zeroblob(900), zeroblob(900))", .goes_on = false },
        .{ .sql = "insert into plain values (2, ?1, null)", .goes_on = true, .bound = true },
        .{ .sql = "insert into plain select value + 1, zeroblob(value * 800), null from (select 1 as value union all select 2)", .goes_on = true },
        .{ .sql = "update plain set a = zeroblob(900), b = zeroblob(900)", .goes_on = true },
        .{ .sql = "select zeroblob(3000)", .goes_on = true },
    };
    for ([_]bool{ true, false }) |on_disk| for ([_]bool{ true, false }) |begun| for (writes) |write| {
        errdefer std.debug.print("on disk {}, in a transaction {}: {s}\n", .{ on_disk, begun, write.sql });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try testingDbPath(&buffer, tmp.sub_path[0..], "big.zova");
        var db = if (on_disk) try Database.create(path) else try Database.createMemory();
        defer db.deinit();
        try db.exec("create table plain (x, a, b); create table keyed (x integer primary key, a, b unique)");
        _ = sqlite.c.sqlite3_limit(db.sqlite_db.handle, sqlite.c.SQLITE_LIMIT_LENGTH, 1500);

        if (begun) try db.begin();
        try db.exec("insert into plain values (1, null, null)");
        if (write.bound) {
            var stmt = try db.prepare(write.sql);
            defer stmt.deinit();
            try std.testing.expectError(error.SqliteError, stmt.bindBlob(1, &@as([3000]u8, @splat(1))));
        } else try std.testing.expectError(error.SqliteError, db.exec(write.sql));
        const lost = begun and !write.goes_on;
        if (lost and on_disk) {
            try std.testing.expectError(error.Conflict, db.exec("insert into plain values (3, null, null)"));
            try std.testing.expectError(error.Conflict, db.commit());
            try db.rollback();
            try std.testing.expectEqual(@as(i64, 0), try testingCount(&db, "select count(*) from plain"));
        }
        // Without a file, no transaction is open any more, and each write is
        // saved by itself.
        try db.exec("insert into plain values (3, null, null)");
        if (begun and !lost) try db.commit();
        try std.testing.expectEqual(!begun or !lost, try testingCount(&db, "select count(*) from plain where x = 1") == 1);
        try std.testing.expectEqual(@as(i64, 1), try testingCount(&db, "select count(*) from plain where x = 3"));
        try std.testing.expectEqual(@as(i64, 0), try testingCount(&db, "select count(*) from (select x from plain where x = 2 or a is not null union all select x from keyed)"));
        try testingQuickCheckOk(&db);
    };
}
