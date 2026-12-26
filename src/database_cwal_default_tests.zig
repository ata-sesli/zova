//! A new database is a one-member CWAL set (#293). A 1.x database and one
//! without CWAL (#687) are refused until they are migrated, with their files
//! left unchanged.

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const testingIsWal = @import("zova_test_support.zig").testingIsWal;
const testingMakePlain = @import("zova_test_support.zig").testingMakePlain;

const Database = zova.Database;
const cwal_available = @import("database/cwal_set.zig").available;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn readFileAlloc(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io(), path, std.testing.allocator, .unlimited);
}

fn copyFixture(name: []const u8, destination: []const u8) !void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source = try std.fmt.bufPrint(&buffer, "tests/fixtures/{s}", .{name});
    try std.Io.Dir.cwd().copyFile(source, std.Io.Dir.cwd(), destination, io(), .{});
}

fn execRaw(path: [:0]const u8, sql: [:0]const u8) !void {
    var raw = try sqlite.Database.open(path);
    defer raw.deinit();
    try raw.exec(sql);
}

test "create makes a one-member CWAL set, and an in-memory database without CWAL" {
    if (!cwal_available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "default.zova");
    {
        var db = try Database.create(path);
        defer db.deinit();
        try std.testing.expect(db.cwal_conn != null);
        try std.testing.expect(try testingIsWal(&db, "main"));
        try db.kvPut("n", "k", "v");
    }
    var reopened = try Database.open(path);
    defer reopened.deinit();
    try std.testing.expect(reopened.cwal_conn != null);
    try std.testing.expect(try testingIsWal(&reopened, "main"));

    var memory = try Database.createMemory();
    defer memory.deinit();
    try std.testing.expect(memory.cwal_conn == null);
}

test "an in-memory database refuses store files, with the reason, and stays usable (#687)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const store = try testingDbPath(&buffers[0], tmp.sub_path[0..], "vectors.zova");
    const split = try testingDbPath(&buffers[1], tmp.sub_path[0..], "split.zova");
    try zova.createVectorStore(store);
    const before = try readFileAlloc(store);
    defer std.testing.allocator.free(before);

    var db = try Database.createMemory();
    defer db.deinit();
    for (0..4) |call| {
        errdefer std.debug.print("call {d}\n", .{call});
        try std.testing.expectError(error.Misuse, switch (call) {
            0 => db.bindVectorStore(store),
            1 => db.bindNamedStore(.vector, "images", store),
            2 => if (db.splitNamedStore(.vector, "default", split)) |_| {} else |err| err,
            else => db.unbindVectorStore(),
        });
        try std.testing.expectEqualStrings("zova: an in-memory database cannot bind, split or unbind store files; use a database file", zova.takeErrorDetail(error.Misuse).?);
    }
    const after = try readFileAlloc(store);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io(), split, .{}));
    try db.kvPut("n", "k", "v");
}

test "a second read-write handle opens on a default database and both commit" {
    if (!cwal_available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    var first = try Database.create(path);
    defer first.deinit();
    var second = try Database.open(path);
    defer second.deinit();
    var reader = try Database.openWithOptions(path, .{ .read_only = true });
    defer reader.deinit();
    try first.kvPut("n", "a", "1");
    try second.kvPut("n", "b", "2");
    try std.testing.expect(reader.cwal_conn != null);
}

/// Open `path` read-write and read-only; both must fail with `expected` and
/// leave `path` and its `-wal` byte-identical.
fn expectRefusedUnchanged(path: [:0]const u8, expected: anyerror) !void {
    var wal_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const wal_path = try std.fmt.bufPrint(&wal_buffer, "{s}-wal", .{path});
    const main_before = try readFileAlloc(path);
    defer std.testing.allocator.free(main_before);
    const wal_before: ?[]u8 = readFileAlloc(wal_path) catch null;
    defer if (wal_before) |bytes| std.testing.allocator.free(bytes);

    try std.testing.expectError(expected, Database.open(path));
    try std.testing.expectError(expected, Database.openWithOptions(path, .{ .read_only = true }));

    const main_after = try readFileAlloc(path);
    defer std.testing.allocator.free(main_after);
    try std.testing.expectEqualSlices(u8, main_before, main_after);
    if (wal_before) |before| {
        const after = try readFileAlloc(wal_path);
        defer std.testing.allocator.free(after);
        try std.testing.expectEqualSlices(u8, before, after);
    }
}

test "a 1.x database is refused with MigrationRequired in each journal mode, and its files stay unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;

    const rollback = try testingDbPath(&buffer, tmp.sub_path[0..], "rollback.zova");
    try copyFixture("format-15.zova", rollback);
    try expectRefusedUnchanged(rollback, error.MigrationRequired);

    const wal = try testingDbPath(&buffer, tmp.sub_path[0..], "wal.zova");
    try copyFixture("format-15-wal.zova", wal);
    try expectRefusedUnchanged(wal, error.MigrationRequired);

    // A commit still only in the WAL: a refusing open must not checkpoint it.
    const pending = try testingDbPath(&buffer, tmp.sub_path[0..], "pending.zova");
    try copyFixture("format-15-wal.zova", pending);
    {
        var raw = try sqlite.Database.open(pending);
        defer raw.deinit();
        _ = sqlite.c.sqlite3_db_config(raw.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
        try raw.exec("create table user_rows(x); insert into user_rows values (1)");
    }
    try expectRefusedUnchanged(pending, error.MigrationRequired);

    // The 1.6.0 experimental CWAL set: refused on CWAL builds through the
    // protocol, on others before SQLite opens it.
    const cwal1 = try testingDbPath(&buffer, tmp.sub_path[0..], "cwal1.zova");
    try copyFixture("cwal1-one.zova", cwal1);
    try expectRefusedUnchanged(cwal1, if (cwal_available) error.MigrationRequired else error.UnsupportedZovaVersion);
}

test "a database without CWAL is refused with the command that converts it, and its files stay unchanged (#687)" {
    if (!cwal_available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |bound| for ([_]bool{ false, true }) |pending| {
        errdefer std.debug.print("store file: {}, commit only in the WAL: {}\n", .{ bound, pending });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
        const path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "plain.zova");
        const store = try testingDbPath(&buffers[1], tmp.sub_path[0..], "vectors.zova");
        const migrated = try testingDbPath(&buffers[2], tmp.sub_path[0..], "migrated.zova");
        {
            var db = try Database.create(path);
            defer db.deinit();
            try db.exec("create table t(x)");
            if (bound) _ = try db.splitNamedStore(.vector, "default", store);
        }
        try testingMakePlain(path, .done);
        if (pending) {
            var raw = try sqlite.Database.open(path);
            defer raw.deinit();
            _ = sqlite.c.sqlite3_db_config(raw.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
            try raw.exec("insert into t values (1)");
        }
        // Its name in the message of every layer: the C ABI, the bindings
        // and the CLI show this text.
        try expectRefusedUnchanged(path, error.MigrationRequired);
        _ = zova.takeErrorDetail(error.MigrationRequired);
        try std.testing.expectError(error.MigrationRequired, @import("pool.zig").Pool.open(std.testing.allocator, path, .{ .writer_count = 1 }));
        try std.testing.expectEqualStrings("zova: this database does not use the cross-file commit protocol; run `zova migrate <source> <destination>`", zova.takeErrorDetail(error.MigrationRequired).?);
        try std.testing.expectError(error.MigrationRequired, Database.relocateStores(path, &.{}, .{}));
        try std.testing.expectEqual(zova.FormatCompatibility.migratable, (try zova.probeDatabaseFormat(path)).compatibility);
        // A store file has no protocol of its own.
        if (bound) try std.testing.expectEqual(zova.FormatCompatibility.current, (try zova.probeDatabaseFormat(store)).compatibility);

        try zova.migrateDatabase(path, migrated, .{});
        var db = try Database.open(migrated);
        defer db.deinit();
        try std.testing.expect(db.cwal_conn != null);
        try std.testing.expectEqual(@as(i64, @intFromBool(pending)), try @import("zova_test_support.zig").testingCount(&db, "select count(*) from t"));
    };
}

test "a format-16 database with an unknown commit protocol is unsupported, read-only too" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    var db = try Database.create(path);
    db.deinit();
    if (cwal_available) try testingMakePlain(path, .done);
    try execRaw(path, "insert into _zova_meta (key, value) values ('commit_protocol', 'cwal-9')");
    try expectRefusedUnchanged(path, error.UnsupportedZovaVersion);
}

test "the raw protocol probe classifies each kind of database, refused ones too" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [4][std.fs.max_path_bytes]u8 = undefined;
    const Probe = zova.CommitProtocolProbe;

    const default_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "default.zova");
    {
        var db = try Database.create(default_path);
        db.deinit();
    }
    try std.testing.expectEqual(if (cwal_available) Probe.cwal2 else Probe.plain_wal, try zova.classifyCommitProtocol(default_path));

    const plain = try testingDbPath(&buffers[1], tmp.sub_path[0..], "plain.zova");
    {
        var db = try Database.create(plain);
        db.deinit();
    }
    if (cwal_available) try testingMakePlain(plain, .done);
    try std.testing.expectEqual(Probe.plain_wal, try zova.classifyCommitProtocol(plain));

    const legacy = try testingDbPath(&buffers[2], tmp.sub_path[0..], "legacy.zova");
    try copyFixture("format-15.zova", legacy);
    try std.testing.expectEqual(Probe.legacy, try zova.classifyCommitProtocol(legacy));

    const cwal1 = try testingDbPath(&buffers[3], tmp.sub_path[0..], "cwal1.zova");
    try copyFixture("cwal1-one.zova", cwal1);
    try std.testing.expectEqual(if (cwal_available) Probe.cwal1 else Probe.unsupported, try zova.classifyCommitProtocol(cwal1));

    try execRaw(plain, "insert into _zova_meta (key, value) values ('commit_protocol', 'cwal-9')");
    try std.testing.expectEqual(Probe.unsupported, try zova.classifyCommitProtocol(plain));

    try std.testing.expectEqualStrings("1.x (migrate required)", Probe.legacy.label());
    try std.testing.expectEqualStrings("cwal-1 (migrate required)", Probe.cwal1.label());
    try std.testing.expectEqualStrings("plain WAL (migrate required)", Probe.plain_wal.label());
    try std.testing.expectEqualStrings("cwal-2", Probe.cwal2.label());
}

test "a replication-enabled set declares cwal-2 and opens read-only too; the probe reports it and migrate refuses it" {
    // Only a CWAL build can make the set: a build without CWAL refuses its
    // `application_id` before SQLite opens the file.
    if (!cwal_available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "repl.zova");
    {
        var db = try Database.create(path);
        defer db.deinit();
        try db.kvPut("n", "k", "v");
    }
    // Replication is node-local (#402): main keeps declaring `cwal-2`.
    {
        var db = try Database.open(path);
        defer db.deinit();
        try db.enableReplication(.{});
    }
    try std.testing.expectEqual(zova.CommitProtocolProbe.cwal2, try zova.classifyCommitProtocol(path));
    {
        var db = try Database.open(path);
        defer db.deinit();
        try std.testing.expect(db.cwal_conn != null);
        try db.kvPut("n", "k2", "v2");
    }
    {
        var db = try Database.openWithOptions(path, .{ .read_only = true });
        defer db.deinit();
        try std.testing.expect(db.cwal_conn != null);
        const got = try db.kvGet(std.testing.allocator, "n", "k2");
        defer got.deinit(std.testing.allocator);
        try std.testing.expect(got.found);
        try std.testing.expectEqualStrings("v2", got.value);
    }
    // Opening and writing keep it.
    try std.testing.expectEqual(zova.CommitProtocolProbe.cwal2, try zova.classifyCommitProtocol(path));

    const destination = try testingDbPath(&buffers[1], tmp.sub_path[0..], "migrated.zova");
    try std.testing.expectError(error.NoMigrationPath, zova.migrateDatabase(path, destination, .{}));
    try std.testing.expectEqual(zova.MigrationRefusal.zova2, zova.migrationRefusal(path).?);
}

fn busyTimeout(db: *Database) !i64 {
    var stmt = try db.prepare("pragma busy_timeout");
    defer stmt.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    return stmt.columnInt64(0);
}

test "a handle opened with busy timeout 0 waits 10 s" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    {
        var db = try Database.create(path);
        db.deinit();
    }
    {
        var db = try Database.open(path);
        defer db.deinit();
        try std.testing.expectEqual(@as(i64, if (cwal_available) 10_000 else 0), try busyTimeout(&db));
    }
    {
        var db = try Database.openWithOptions(path, .{ .busy_timeout_ms = 250 });
        defer db.deinit();
        try std.testing.expectEqual(@as(i64, 250), try busyTimeout(&db));
    }
}

test "zova_notify from a query outside a transaction delivers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    var db = try Database.create(path);
    defer db.deinit();
    var sub = try db.listen("messages");
    defer sub.deinit();

    // A CWAL query in autocommit mode runs in its own read transaction;
    // that transaction is not the caller's.
    {
        var stmt = try db.prepare("select zova_notify('messages', 'from-query')");
        defer stmt.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    }
    try db.exec("select zova_notify('messages', 'from-exec')");
    for ([_][]const u8{ "from-query", "from-exec" }) |payload| {
        var note = (try sub.tryReceive(std.testing.allocator)).?;
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(payload, note.payload);
    }

    // A transaction the caller started with SQL still refuses it.
    try db.exec("begin");
    try std.testing.expectError(error.SqliteError, db.exec("select zova_notify('messages', 'raw')"));
    try db.exec("rollback");
    try std.testing.expectEqual(@as(?zova.Notification, null), try sub.tryReceive(std.testing.allocator));
}

test "a replication change works on a handle that has used FTS5 and R-Tree tables, and names an open statement (#719)" {
    if (!cwal_available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |tracked| {
        errdefer std.debug.print("#719: a tracked table {}\n", .{tracked});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        var db = try Database.create(try testingDbPath(&buffer, tmp.sub_path[0..], "virtual.zova"));
        defer db.deinit();
        try db.exec("create virtual table found using fts5(body); create virtual table boxes using rtree(id, x0, x1); create table t(id integer primary key, v)");
        if (tracked) try db.trackTable("t", .{ .keys = 10, .bytes = 10_000 });

        const Change = enum { enable, disable };
        for ([_]Change{ .enable, .disable, .enable }, 1..) |change, id| {
            errdefer std.debug.print("#719: {t}\n", .{change});
            const apply = struct {
                fn apply(handle: *Database, which: Change) !void {
                    switch (which) {
                        .enable => try handle.enableReplication(.{}),
                        .disable => try handle.disableReplication(),
                    }
                }
            }.apply;
            var sql_buffer: [256]u8 = undefined;
            try db.exec(try std.fmt.bufPrintSentinel(&sql_buffer, "insert into found values ('alpha {d}'), ('beta'); insert into boxes values ({d}, 1, 2); insert into t(v) values (1); update boxes set x1 = 3; delete from found where body = 'beta'", .{ id, id }, 0));
            {
                // Running, on a virtual table and past its first row.
                var running = try db.prepare("select f.rowid, (select count(*) from boxes where x0 < 5) from found f where found match 'alpha' union all select 0, 0");
                defer running.deinit();
                try std.testing.expectEqual(.row, try running.step());
                // A query's read is held open as a transaction.
                try std.testing.expectError(error.ObjectTransactionActive, apply(&db, change));
                try std.testing.expectEqualStrings("zova: this call cannot run while a query is running on this handle; reset or finish it first", zova.takeErrorDetail(error.ObjectTransactionActive) orelse "");
                try std.testing.expectEqual(@as(i64, @intCast(id)), running.columnInt64(1));
                for (1..id + 1) |_| try std.testing.expectEqual(.row, try running.step());
                try std.testing.expectEqual(.done, try running.step());
            }
            {
                var prepared = try db.prepare("select count(*) from found where found match 'alpha'");
                defer prepared.deinit();
                try std.testing.expectError(error.Misuse, apply(&db, change));
                try std.testing.expectEqualStrings("zova: a statement of this handle is still open; finalize it first", zova.takeErrorDetail(error.Misuse) orelse "");
                try std.testing.expectEqual(.row, try prepared.step());
                try std.testing.expectEqual(@as(i64, @intCast(id)), prepared.columnInt64(0));
            }
            // A refusal leaves the handle as it was.
            try db.exec("insert into found values ('gamma'); update boxes set x1 = 4; insert into t(v) values (2)");
            try apply(&db, change);
            try std.testing.expectEqual(change == .enable, db.replicationEnabled());
            var counts = try db.prepare("select (select count(*) from found where found match 'gamma'), (select count(*) from boxes where x1 = 4), (select count(*) from t)");
            defer counts.deinit();
            try std.testing.expectEqual(.row, try counts.step());
            for ([_]usize{ id, id, 2 * id }, 0..) |expected, column| try std.testing.expectEqual(@as(i64, @intCast(expected)), counts.columnInt64(@intCast(column)));
        }
    }
}

fn applicationId(db: *Database) !i64 {
    var stmt = try db.prepare("pragma application_id");
    defer stmt.deinit();
    try std.testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

test "#713: a CWAL handle refuses to change application_id, and says why" {
    if (!cwal_available) return error.SkipZigTest;
    const mark = @import("database/commit_protocol.zig").application_id;
    const reason = "application_id cannot be changed: Zova marks a CWAL database with it";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
    const store = try testingDbPath(&buffers[1], tmp.sub_path[0..], "vectors.zova");
    {
        var db = try Database.create(path);
        defer db.deinit();
        try db.exec("create table t(x)");
        _ = try db.splitNamedStore(.vector, "default", store);
    }

    for ([_]bool{ false, true }) |replicated| for ([_]bool{ false, true }) |read_only| {
        {
            var db = try Database.openWithOptions(path, .{ .read_only = read_only });
            defer db.deinit();
            if (replicated and !read_only) try db.enableReplication(.{});
            for ([_][:0]const u8{
                "pragma application_id = 1234",
                "pragma main.application_id = 0",
                "PRAGMA \"Application_ID\"(1234)",
                "pragma vector_store.application_id = 1234",
                // Zova's own value too: nothing needs an exception.
                "pragma application_id = 1514362673",
                "/* c */ ; pragma application_id = 1234",
                "explain pragma application_id = 1234",
            }) |sql| {
                errdefer std.debug.print("{s}, replicated {}, read-only {}\n", .{ sql, replicated, read_only });
                try std.testing.expectError(error.SqliteError, db.exec(sql));
                try std.testing.expectEqualStrings(reason, db.sqlite_db.errorMessage());
                if (std.mem.indexOfScalar(u8, sql, ';') != null) continue;
                try std.testing.expectError(error.SqliteError, db.prepare(sql));
                try std.testing.expectEqualStrings(reason, db.sqlite_db.errorMessage());
            }
            // The reason belongs to this refusal only.
            try std.testing.expectError(error.SqliteError, db.exec("pragma journal_mode = delete"));
            try std.testing.expectEqualStrings("not authorized", db.sqlite_db.errorMessage());

            // The transaction that is open stays open.
            try db.begin();
            if (!read_only) try db.exec("insert into t values (1)");
            try std.testing.expectError(error.SqliteError, db.exec("pragma application_id = 1234"));
            try db.commit();

            try std.testing.expectEqual(@as(i64, mark), try applicationId(&db));
            var table = try db.prepare("select application_id from pragma_application_id");
            defer table.deinit();
            try std.testing.expect(try table.step() == .row);
            try std.testing.expectEqual(@as(i64, mark), table.columnInt64(0));
        }
        var db = try Database.open(path);
        defer db.deinit();
        try std.testing.expect(db.cwal_conn != null);
    };
}

test "#713: Zova still changes application_id itself" {
    if (!cwal_available) return error.SkipZigTest;
    const mark = @import("database/commit_protocol.zig").application_id;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [5][std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
    const backup = try testingDbPath(&buffers[1], tmp.sub_path[0..], "backup.zova");
    const compact = try testingDbPath(&buffers[2], tmp.sub_path[0..], "compact.zova");
    const legacy = try testingDbPath(&buffers[3], tmp.sub_path[0..], "legacy.zova");
    const migrated = try testingDbPath(&buffers[4], tmp.sub_path[0..], "migrated.zova");
    {
        var db = try Database.create(path);
        defer db.deinit();
        try std.testing.expectEqual(@as(i64, mark), try applicationId(&db));
        try db.enableReplication(.{});
        try db.disableReplication();
        try db.backupTo(backup, .{});
        try db.compactTo(compact, .{});
        try std.testing.expectError(error.SqliteError, db.exec("pragma application_id = 1234"));
    }
    try copyFixture("format-15.zova", legacy);
    try zova.migrateDatabase(legacy, migrated, .{});
    for ([_][:0]const u8{ path, backup, compact, migrated }) |file| {
        var db = try Database.open(file);
        defer db.deinit();
        try std.testing.expectEqual(@as(i64, mark), try applicationId(&db));
    }
}
