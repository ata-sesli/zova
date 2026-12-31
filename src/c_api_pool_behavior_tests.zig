//! Public-only C ABI pool behavior tests. No private implementation helpers.

const std = @import("std");
const internal = @import("c_api_internal.zig");
const zova = @import("zova.zig");

const zova_database = internal.zova_database;
const zova_pool = internal.zova_pool;
const zova_status = internal.zova_status;

/// Create a WAL database with one `records` row.
fn createWalDatabase(buffer: []u8, sub_path: []const u8) ![:0]u8 {
    const path = try std.fmt.bufPrintSentinel(buffer, ".zig-cache/tmp/{s}/c-abi-pool.zova", .{sub_path}, 0);
    // A new database is in WAL mode already.
    var db = try zova.Database.create(path);
    defer db.deinit();
    try db.exec("create table records(id integer primary key, body text not null)");
    try db.exec("insert into records(body) values('seed')");
    return path;
}

fn openPool(path: [:0]const u8, reader_count: u32) !*zova_pool {
    return openPoolWriters(path, reader_count, 0, 0);
}

fn openPoolWriters(path: [:0]const u8, reader_count: u32, writer_count: u32, busy_timeout_ms: u32) !*zova_pool {
    var pool: ?*zova_pool = null;
    try std.testing.expectEqual(zova_status.OK, internal.zova_pool_open(&.{
        .path = path,
        .flags = 0,
        .reader_count = reader_count,
        .busy_timeout_ms = busy_timeout_ms,
        .extension_bundle_paths = null,
        .extension_bundle_count = 0,
        .trust_store_path = null,
        .plugins = null,
        .plugin_count = 0,
        .out_pool = &pool,
        .out_error_message = null,
        .writer_count = writer_count,
    }));
    return pool.?;
}

fn acquire(pool: *zova_pool, writer: bool, timeout_ms: u32) !*zova_database {
    var db: ?*zova_database = null;
    const request: internal.zova_pool_acquire_request = .{ .pool = pool, .timeout_ms = timeout_ms, .out_db = &db };
    const status = if (writer) internal.zova_pool_acquire_writer(&request) else internal.zova_pool_acquire_reader(&request);
    try std.testing.expectEqual(zova_status.OK, status);
    return db.?;
}

fn release(pool: *zova_pool, db: *zova_database) zova_status {
    return internal.zova_pool_release(&.{ .pool = pool, .db = db });
}

fn count(db: *zova_database) !i64 {
    var stmt: ?*internal.zova_statement = null;
    try std.testing.expectEqual(zova_status.OK, internal.zova_database_prepare(&.{
        .db = db,
        .sql = "select count(*) from records",
        .out_statement = &stmt,
    }));
    defer _ = internal.zova_statement_finalize(stmt);
    var step: internal.zova_step_result = undefined;
    try std.testing.expectEqual(zova_status.OK, internal.zova_statement_step(&.{ .statement = stmt, .out_result = &step }));
    var value: i64 = 0;
    try std.testing.expectEqual(zova_status.OK, internal.zova_statement_column_int64(&.{ .statement = stmt, .index = 0, .out_value = &value }));
    return value;
}

fn exec(db: *zova_database, sql: [*:0]const u8) zova_status {
    return internal.zova_database_exec(&.{ .db = db, .sql = sql });
}

test "c abi pool readers read in parallel with an open writer transaction" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createWalDatabase(&buffer, tmp.sub_path[0..]);
    const pool = try openPool(path, 4);
    defer std.testing.expectEqual(zova_status.OK, internal.zova_pool_close(pool)) catch unreachable;

    var readers: u32 = 0;
    try std.testing.expectEqual(zova_status.OK, internal.zova_pool_reader_count(pool, &readers));
    try std.testing.expectEqual(@as(u32, 4), readers);

    const writer = try acquire(pool, true, 0);
    try std.testing.expectEqual(zova_status.OK, internal.zova_database_begin(&.{ .db = writer }));
    try std.testing.expectEqual(zova_status.OK, exec(writer, "insert into records(body) values('uncommitted')"));

    const Worker = struct {
        pool: *zova_pool,
        ready: *std.atomic.Value(u32),
        seen: i64 = -1,
        status: zova_status = .OK,

        fn run(self: *@This()) void {
            var db: ?*zova_database = null;
            self.status = internal.zova_pool_acquire_reader(&.{ .pool = self.pool, .timeout_ms = 1000, .out_db = &db });
            if (self.status != .OK) return;
            _ = self.ready.fetchAdd(1, .acq_rel);
            while (self.ready.load(.acquire) < 4) std.atomic.spinLoopHint();
            self.seen = count(db.?) catch -2;
            self.status = release(self.pool, db.?);
        }
    };
    var ready = std.atomic.Value(u32).init(0);
    var workers: [4]Worker = undefined;
    var threads: [4]std.Thread = undefined;
    for (&workers) |*worker| worker.* = .{ .pool = pool, .ready = &ready };
    for (&threads, &workers) |*thread, *worker| thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
    for (threads) |thread| thread.join();
    for (workers) |worker| {
        try std.testing.expectEqual(zova_status.OK, worker.status);
        try std.testing.expectEqual(@as(i64, 1), worker.seen);
    }

    try std.testing.expectEqual(zova_status.OK, internal.zova_database_commit(&.{ .db = writer }));
    try std.testing.expectEqual(zova_status.OK, release(pool, writer));
    const reader = try acquire(pool, false, 0);
    try std.testing.expectEqual(@as(i64, 2), try count(reader));
    try std.testing.expectEqual(zova_status.READ_ONLY, exec(reader, "insert into records(body) values('no')"));
    try std.testing.expectEqual(zova_status.OK, release(pool, reader));
}

test "c abi pool checkout times out, release checks child handles, and close needs every handle back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createWalDatabase(&buffer, tmp.sub_path[0..]);
    const pool = try openPool(path, 1);

    const reader = try acquire(pool, false, 0);
    var none: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.BUSY, internal.zova_pool_acquire_reader(&.{ .pool = pool, .timeout_ms = 0, .out_db = &none }));
    try std.testing.expectEqual(zova_status.BUSY, internal.zova_pool_acquire_reader(&.{ .pool = pool, .timeout_ms = 20, .out_db = &none }));
    try std.testing.expect(none == null);
    const writer = try acquire(pool, true, 0);
    try std.testing.expectEqual(zova_status.BUSY, internal.zova_pool_acquire_writer(&.{ .pool = pool, .timeout_ms = 0, .out_db = &none }));

    // Pool handles are closed by the pool only.
    try std.testing.expectEqual(zova_status.MISUSE, internal.zova_database_close(reader));
    try std.testing.expectEqual(zova_status.MISUSE, internal.zova_pool_close(pool));
    try std.testing.expectEqual(zova_status.MISUSE, internal.zova_pool_set_object_compression(&.{ .pool = pool, .compression = 1 }));

    // A live statement keeps the handle checked out.
    var stmt: ?*internal.zova_statement = null;
    try std.testing.expectEqual(zova_status.OK, internal.zova_database_prepare(&.{ .db = reader, .sql = "select 1", .out_statement = &stmt }));
    try std.testing.expectEqual(zova_status.MISUSE, release(pool, reader));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(internal.zova_database_last_error_message(reader)), "1 statements") != null);
    try std.testing.expectEqual(zova_status.OK, internal.zova_statement_finalize(stmt));
    try std.testing.expectEqual(zova_status.OK, release(pool, reader));
    try std.testing.expectEqual(zova_status.MISUSE, release(pool, reader));
    // A released handle refuses ordinary calls.
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, exec(reader, "select 1"));

    // Release rolls back a transaction left open.
    try std.testing.expectEqual(zova_status.OK, internal.zova_database_begin(&.{ .db = writer }));
    try std.testing.expectEqual(zova_status.OK, exec(writer, "insert into records(body) values('abandoned')"));
    try std.testing.expectEqual(zova_status.OK, release(pool, writer));
    const again = try acquire(pool, true, internal.ZOVA_POOL_WAIT_FOREVER);
    try std.testing.expectEqual(@as(i64, 1), try count(again));
    try std.testing.expectEqual(zova_status.OK, release(pool, again));

    try std.testing.expectEqual(zova_status.OK, internal.zova_pool_set_object_compression(&.{ .pool = pool, .compression = 1 }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, internal.zova_pool_set_object_compression(&.{ .pool = pool, .compression = 99 }));
    try std.testing.expectEqual(zova_status.OK, internal.zova_pool_close(pool));
}

test "c abi pool leaves no WAL file when it closes or cannot open every handle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createWalDatabase(&buffer, tmp.sub_path[0..]);
    const wal = "c-abi-pool.zova-wal";
    const io = std.testing.io;

    const pool = try openPoolWriters(path, 2, 2, 0);
    const writer = try acquire(pool, true, 0);
    try std.testing.expectEqual(zova_status.OK, exec(writer, "insert into records(body) values('a')"));
    try std.testing.expectEqual(zova_status.OK, release(pool, writer));
    try tmp.dir.access(io, wal, .{});
    try std.testing.expectEqual(zova_status.OK, internal.zova_pool_close(pool));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, wal, .{}));

    // A database has at most 64 writers: the last one of this pool cannot open.
    {
        var db = try zova.Database.open(path);
        defer db.deinit();
        try db.exec("insert into records(body) values('b')");
        var refused: ?*zova_pool = null;
        try std.testing.expectEqual(zova_status.BUSY, internal.zova_pool_open(&.{
            .path = path,
            .flags = 0,
            .reader_count = 1,
            .busy_timeout_ms = 1,
            .extension_bundle_paths = null,
            .extension_bundle_count = 0,
            .trust_store_path = null,
            .plugins = null,
            .plugin_count = 0,
            .out_pool = &refused,
            .out_error_message = null,
            .writer_count = 64,
        }));
        try std.testing.expect(refused == null);
        try db.exec("insert into records(body) values('c')");
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, wal, .{}));
}

test "c abi pool refuses in-memory databases and too many readers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createWalDatabase(&buffer, tmp.sub_path[0..]);

    var message: internal.zova_message = .{ .data = null, .len = 0 };
    defer internal.zova_message_free(&message);
    var pool: ?*zova_pool = null;
    var request: internal.zova_pool_open_request = .{
        .path = ":memory:",
        .flags = 0,
        .reader_count = 0,
        .busy_timeout_ms = 0,
        .extension_bundle_paths = null,
        .extension_bundle_count = 0,
        .trust_store_path = null,
        .plugins = null,
        .plugin_count = 0,
        .out_pool = &pool,
        .out_error_message = &message,
        .writer_count = 0,
    };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, internal.zova_pool_open(&request));
    try std.testing.expect(pool == null);
    request.path = path;
    request.reader_count = 65;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, internal.zova_pool_open(&request));
    request.reader_count = 0;
    request.writer_count = 65;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, internal.zova_pool_open(&request));
    request.writer_count = 0;
    request.flags = 1 << 7;
    request.reader_count = 0;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, internal.zova_pool_open(&request));
}

fn putVector(db: *zova_database, id: [*:0]const u8) zova_status {
    const values = [_]f32{ 1, 2 };
    return internal.zova_vector_put(&.{
        .db = db,
        .collection_name = "v",
        .vector_id = id,
        .values = .{ .element_type = 0, .f32_values = &values, .f16_values = null, .i8_values = null, .values_len = values.len },
    });
}

fn kvPut(db: *zova_database, key: []const u8) zova_status {
    return internal.zova_kv_put(&.{
        .db = db,
        .ns = .{ .data = "ns".ptr, .len = 2 },
        .key = .{ .data = key.ptr, .len = key.len },
        .value = .{ .data = "v".ptr, .len = 1 },
    });
}

const DisjointWriter = struct {
    db: *zova_database,
    vectors: bool,
    failures: u32 = 0,

    fn run(self: *DisjointWriter) void {
        var buffer: [16]u8 = undefined;
        for (0..50) |i| {
            const id = std.fmt.bufPrintSentinel(&buffer, "{d}", .{i}, 0) catch unreachable;
            const status = if (self.vectors) putVector(self.db, id) else kvPut(self.db, id);
            if (status != .OK) self.failures += 1;
        }
    }
};

test "c abi pool writers on a CWAL set write disjoint members in parallel" {
    if (!@import("database/cwal_set.zig").available) return error.SkipZigTest;
    const support = @import("zova_test_support.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const path = try support.testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
    const vectors = try support.testingDbPath(&buffers[1], tmp.sub_path[0..], "vectors.zova");
    try zova.createVectorStore(vectors);
    {
        var db = try zova.Database.create(path);
        defer db.deinit();
        try db.bindVectorStore(vectors);
        try db.exec("create table records(id integer primary key, body text not null)");
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    }

    // A short busy timeout: a writer that waited for a whole-set lock would
    // fail well before the test ends.
    const pool = try openPoolWriters(path, 1, 2, 50);
    var writers: u32 = 0;
    try std.testing.expectEqual(zova_status.OK, internal.zova_pool_writer_count(pool, &writers));
    try std.testing.expectEqual(@as(u32, 2), writers);
    const w1 = try acquire(pool, true, 0);
    const w2 = try acquire(pool, true, 0);

    // w1 holds the main member in an open transaction; w2 writes the vector
    // store meanwhile.
    try std.testing.expectEqual(zova_status.OK, internal.zova_database_begin(&.{ .db = w1 }));
    try std.testing.expectEqual(zova_status.OK, exec(w1, "insert into records(body) values('held')"));
    for (0..10) |i| {
        var buffer: [16]u8 = undefined;
        try std.testing.expectEqual(zova_status.OK, putVector(w2, try std.fmt.bufPrintSentinel(&buffer, "held-{d}", .{i}, 0)));
    }
    try std.testing.expectEqual(zova_status.OK, internal.zova_database_rollback(&.{ .db = w1 }));

    // Two threads write disjoint members through the two pooled writers.
    var main_writer: DisjointWriter = .{ .db = w1, .vectors = false };
    var vector_writer: DisjointWriter = .{ .db = w2, .vectors = true };
    const t1 = try std.Thread.spawn(.{}, DisjointWriter.run, .{&main_writer});
    const t2 = try std.Thread.spawn(.{}, DisjointWriter.run, .{&vector_writer});
    t1.join();
    t2.join();
    try std.testing.expectEqual(@as(u32, 0), main_writer.failures);
    try std.testing.expectEqual(@as(u32, 0), vector_writer.failures);

    try std.testing.expectEqual(zova_status.OK, release(pool, w1));
    try std.testing.expectEqual(zova_status.OK, release(pool, w2));
    try std.testing.expectEqual(zova_status.OK, internal.zova_pool_close(pool));
    var db = try zova.Database.open(path);
    defer db.deinit();
    try std.testing.expectEqual(@as(i64, 60), try support.testingCount(&db, "select count(*) from vector_store._zova_vectors"));
    try std.testing.expectEqual(@as(i64, 0), try support.testingCount(&db, "select count(*) from records"));
}

const Counter = struct {
    calls: std.atomic.Value(u32) = .init(0),
    destroyed: std.atomic.Value(u32) = .init(0),

    fn call(user_data: ?*anyopaque, _: ?*const internal.zova_sql_function_call, result: ?*internal.zova_sql_result) callconv(.c) void {
        const self: *Counter = @ptrCast(@alignCast(user_data.?));
        _ = self.calls.fetchAdd(1, .acq_rel);
        result.?.* = .{ .result_type = @backingInt(internal.zova_sql_result_type.INTEGER), .int64_value = 42 };
    }

    fn destroy(user_data: ?*anyopaque) callconv(.c) void {
        const self: *Counter = @ptrCast(@alignCast(user_data.?));
        _ = self.destroyed.fetchAdd(1, .acq_rel);
    }
};

test "c abi pool registers one SQL function on every handle and destroys it once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createWalDatabase(&buffer, tmp.sub_path[0..]);
    const pool = try openPool(path, 2);

    var counter: Counter = .{};
    var request: internal.zova_pool_register_function_request = .{
        .pool = pool,
        .name = "answer",
        .arity = 0,
        .flags = 0,
        .user_data = &counter,
        .callback = Counter.call,
        .destroy = Counter.destroy,
    };
    try std.testing.expectEqual(zova_status.OK, internal.zova_pool_register_function(&request));
    // A second registration of the same name and arity is refused everywhere.
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, internal.zova_pool_register_function(&request));

    const writer = try acquire(pool, true, 0);
    const reader_a = try acquire(pool, false, 0);
    const reader_b = try acquire(pool, false, 0);
    try std.testing.expectEqual(zova_status.MISUSE, internal.zova_pool_register_function(&request));
    for ([_]*zova_database{ writer, reader_a, reader_b }) |db| {
        try std.testing.expectEqual(zova_status.OK, exec(db, "select answer()"));
    }
    try std.testing.expectEqual(@as(u32, 3), counter.calls.load(.acquire));
    for ([_]*zova_database{ writer, reader_a, reader_b }) |db| try std.testing.expectEqual(zova_status.OK, release(pool, db));

    try std.testing.expectEqual(@as(u32, 0), counter.destroyed.load(.acquire));
    try std.testing.expectEqual(zova_status.OK, internal.zova_pool_close(pool));
    try std.testing.expectEqual(@as(u32, 1), counter.destroyed.load(.acquire));
}

/// Receive one notification and copy its payload into `out`, or return
/// null when the queue is empty.
fn receivePayload(subscription: ?*internal.zova_subscription, out: []u8) !?[]const u8 {
    var note = std.mem.zeroes(internal.zova_notification);
    defer internal.zova_notification_free(&note);
    var has: u8 = 0;
    try std.testing.expectEqual(zova_status.OK, internal.zova_subscription_try_receive(&.{
        .subscription = subscription,
        .out_notification = &note,
        .out_has_notification = &has,
    }));
    if (has == 0) return null;
    const payload = note.payload.?[0..note.payload_len];
    @memcpy(out[0..payload.len], payload);
    return out[0..payload.len];
}

test "c abi pool handles share notifications and pool subscriptions block close" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createWalDatabase(&buffer, tmp.sub_path[0..]);
    const pool = try openPool(path, 1);

    var refused: ?*internal.zova_subscription = null;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, internal.zova_pool_listen(&.{ .pool = pool, .channel = "_zova_reserved", .out_subscription = &refused }));
    try std.testing.expectEqual(@as(?*internal.zova_subscription, null), refused);
    var pool_sub: ?*internal.zova_subscription = null;
    try std.testing.expectEqual(zova_status.OK, internal.zova_pool_listen(&.{ .pool = pool, .channel = "records", .out_subscription = &pool_sub }));

    const reader = try acquire(pool, false, 0);
    var reader_sub: ?*internal.zova_subscription = null;
    try std.testing.expectEqual(zova_status.OK, internal.zova_database_listen(&.{ .db = reader, .channel = "records", .out_subscription = &reader_sub }));

    const writer = try acquire(pool, true, 0);
    try std.testing.expectEqual(zova_status.OK, internal.zova_database_begin(&.{ .db = writer }));
    try std.testing.expectEqual(zova_status.OK, exec(writer, "insert into records(body) values('announced')"));
    try std.testing.expectEqual(zova_status.OK, internal.zova_database_notify(&.{ .db = writer, .channel = "records", .payload = "inserted", .payload_len = 8 }));
    var out: [16]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), try receivePayload(pool_sub, &out));
    try std.testing.expectEqual(zova_status.OK, internal.zova_database_commit(&.{ .db = writer }));
    try std.testing.expectEqual(zova_status.OK, release(pool, writer));

    try std.testing.expectEqualStrings("inserted", (try receivePayload(pool_sub, &out)).?);
    try std.testing.expectEqualStrings("inserted", (try receivePayload(reader_sub, &out)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try receivePayload(pool_sub, &out));

    // A reader subscription keeps its handle checked out; a pool
    // subscription keeps the pool open.
    try std.testing.expectEqual(zova_status.MISUSE, release(pool, reader));
    try std.testing.expectEqual(zova_status.OK, internal.zova_subscription_close(reader_sub));
    try std.testing.expectEqual(zova_status.OK, release(pool, reader));
    try std.testing.expectEqual(zova_status.MISUSE, internal.zova_pool_close(pool));
    try std.testing.expectEqual(zova_status.OK, internal.zova_subscription_close(pool_sub));
    try std.testing.expectEqual(zova_status.OK, internal.zova_pool_close(pool));
}

test "c abi notifications follow a transaction that SQL text ends" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createWalDatabase(&buffer, tmp.sub_path[0..]);
    const pool = try openPool(path, 1);
    var sub: ?*internal.zova_subscription = null;
    try std.testing.expectEqual(zova_status.OK, internal.zova_pool_listen(&.{ .pool = pool, .channel = "records", .out_subscription = &sub }));

    const Case = struct { sql: [:0]const u8, prepared: bool = false, committed: bool = false };
    var out: [16]u8 = undefined;
    for ([_]Case{
        .{ .sql = "rollback" },
        .{ .sql = "rollback", .prepared = true },
        .{ .sql = "rollback; begin; commit" },
        .{ .sql = "commit", .committed = true },
        .{ .sql = "end", .prepared = true, .committed = true },
    }) |case| {
        const writer = try acquire(pool, true, 0);
        try std.testing.expectEqual(zova_status.OK, internal.zova_database_begin(&.{ .db = writer }));
        try std.testing.expectEqual(zova_status.OK, internal.zova_database_notify(&.{ .db = writer, .channel = "records", .payload = "pending", .payload_len = 7 }));
        if (case.prepared) {
            var statement: ?*internal.zova_statement = null;
            try std.testing.expectEqual(zova_status.OK, internal.zova_database_prepare(&.{ .db = writer, .sql = case.sql.ptr, .out_statement = &statement }));
            var step: internal.zova_step_result = undefined;
            try std.testing.expectEqual(zova_status.OK, internal.zova_statement_step(&.{ .statement = statement, .out_result = &step }));
            try std.testing.expectEqual(zova_status.OK, internal.zova_statement_finalize(statement));
        } else try std.testing.expectEqual(zova_status.OK, exec(writer, case.sql));
        if (case.committed) try std.testing.expectEqualStrings("pending", (try receivePayload(sub, &out)).?);
        try std.testing.expectEqual(zova_status.OK, release(pool, writer));

        // The handle's next user gets nothing of it.
        const next = try acquire(pool, true, 0);
        try std.testing.expectEqual(zova_status.OK, internal.zova_database_notify(&.{ .db = next, .channel = "records", .payload = "now", .payload_len = 3 }));
        try std.testing.expectEqual(zova_status.OK, internal.zova_database_begin(&.{ .db = next }));
        try std.testing.expectEqual(zova_status.OK, internal.zova_database_commit(&.{ .db = next }));
        try std.testing.expectEqualStrings("now", (try receivePayload(sub, &out)).?);
        try std.testing.expectEqual(@as(?[]const u8, null), try receivePayload(sub, &out));
        try std.testing.expectEqual(zova_status.OK, release(pool, next));
    }
    try std.testing.expectEqual(zova_status.OK, internal.zova_subscription_close(sub));
    try std.testing.expectEqual(zova_status.OK, internal.zova_pool_close(pool));
}

test "c abi has_changed reports commits from another handle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try createWalDatabase(&buffer, tmp.sub_path[0..]);
    const pool = try openPool(path, 1);
    defer std.testing.expectEqual(zova_status.OK, internal.zova_pool_close(pool)) catch unreachable;
    const reader = try acquire(pool, false, 0);
    defer std.testing.expectEqual(zova_status.OK, release(pool, reader)) catch unreachable;

    var changed: u8 = 7;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, internal.zova_database_has_changed(&.{ .db = reader, .out_changed = null }));
    try std.testing.expectEqual(zova_status.OK, internal.zova_database_has_changed(&.{ .db = reader, .out_changed = &changed }));
    try std.testing.expectEqual(@as(u8, 1), changed);
    try std.testing.expectEqual(zova_status.OK, internal.zova_database_has_changed(&.{ .db = reader, .out_changed = &changed }));
    try std.testing.expectEqual(@as(u8, 0), changed);

    const writer = try acquire(pool, true, 0);
    try std.testing.expectEqual(zova_status.OK, exec(writer, "insert into records(body) values('changed')"));
    try std.testing.expectEqual(zova_status.OK, release(pool, writer));
    try std.testing.expectEqual(zova_status.OK, internal.zova_database_has_changed(&.{ .db = reader, .out_changed = &changed }));
    try std.testing.expectEqual(@as(u8, 1), changed);
}
