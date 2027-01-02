//! Read-only media, read-only directories and network filesystems (#296).

const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const filesystem = @import("database/filesystem.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const chmod = @import("zova_test_support.zig").testingChmod;
const setReadOnly = @import("zova_test_support.zig").testingSetReadOnly;
const test_child = @import("test_child.zig");

const Database = zova.Database;
const cwal_available = @import("database/cwal_set.zig").available;

fn rowCount(db: *Database) !i64 {
    var stmt = try db.sqlite_db.prepare("select count(*) from t");
    defer stmt.deinit();
    _ = try stmt.step();
    return stmt.columnInt64(0);
}

fn exists(path: []const u8, suffix: []const u8) bool {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const file = std.fmt.bufPrintSentinel(&buffer, "{s}{s}", .{ path, suffix }, 0) catch return false;
    return filesystem.canAccess(file, .{});
}

/// Chmod is no barrier to root. What `denyWrites` does is one to every
/// Windows account.
fn skipIfRoot() !void {
    if (comptime builtin.os.tag == .windows) return;
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    if (std.c.getuid() == 0) return error.SkipZigTest;
}

fn createWithRow(path: [:0]const u8) !void {
    var db = try Database.create(path);
    defer db.deinit();
    try db.exec("create table t(x); insert into t values (1)");
}

test "a read-write open in a read-only directory opens read-only when the reader's files exist" {
    try skipIfRoot();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "ro-dir.zova");
    const dir = std.fs.path.dirname(path).?;
    try createWithRow(path);
    // An open handle keeps the -wal, -shm and CWAL sidecar files.
    var writer = try Database.open(path);
    defer writer.deinit();
    try std.testing.expect(!writer.isReadOnly());

    try chmod(dir, 0o555);
    defer chmod(dir, 0o755) catch {};
    var db = try Database.open(path);
    defer db.deinit();
    try std.testing.expect(db.isReadOnly());
    try std.testing.expectEqual(cwal_available, db.cwal_conn != null);
    try std.testing.expectEqual(@as(i64, 1), try rowCount(&db));
    try std.testing.expectError(error.ReadOnly, db.exec("insert into t values (2)"));

    // The writer's commits stay visible to the read-only handle.
    try writer.exec("insert into t values (3)");
    try std.testing.expectEqual(@as(i64, 2), try rowCount(&db));
}

test "a read-only directory without the reader's files refuses the open with ReadOnly naming the file" {
    try skipIfRoot();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "ro-dir-closed.zova");
    const dir = std.fs.path.dirname(path).?;
    try createWithRow(path);
    // A clean close removes the -wal and -shm files.
    try std.testing.expect(!exists(path, "-wal"));

    try chmod(dir, 0o555);
    defer chmod(dir, 0o755) catch {};
    try std.testing.expectError(error.ReadOnly, Database.open(path));
    const detail = filesystem.takeDetail(error.ReadOnly).?;
    try std.testing.expect(std.mem.indexOf(u8, detail, "-wal is missing") != null);
    try std.testing.expectError(error.ReadOnly, Database.openWithOptions(path, .{ .read_only = true }));
}

test "a main file this process cannot write opens read-only" {
    try skipIfRoot();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "ro-main.zova");
    try createWithRow(path);
    try chmod(path, 0o444);
    defer chmod(path, 0o644) catch {};
    var db = try Database.open(path);
    defer db.deinit();
    try std.testing.expect(db.isReadOnly());
    try std.testing.expectEqual(@as(i64, 1), try rowCount(&db));
    try std.testing.expectError(error.ReadOnly, db.exec("insert into t values (2)"));
}

/// A CWAL set in `tmp`, `main.zova` with a table `t` and the object store
/// `store.zova`, and the names of the store's side files.
const StoreSet = struct {
    buffers: [4][std.fs.max_path_bytes]u8 = undefined,
    main: [:0]const u8 = undefined,
    store: [:0]const u8 = undefined,
    wal: [:0]const u8 = undefined,
    shm: [:0]const u8 = undefined,

    fn create(set: *StoreSet, tmp: *std.testing.TmpDir) !void {
        set.main = try testingDbPath(&set.buffers[0], tmp.sub_path[0..], "main.zova");
        set.store = try testingDbPath(&set.buffers[1], tmp.sub_path[0..], "store.zova");
        set.wal = try testingDbPath(&set.buffers[2], tmp.sub_path[0..], "store.zova-wal");
        set.shm = try testingDbPath(&set.buffers[3], tmp.sub_path[0..], "store.zova-shm");
        try zova.createObjectStore(set.store);
        var db = try Database.create(set.main);
        defer db.deinit();
        try db.bindNamedStore(.object, "default", set.store);
        try db.exec("create table t(x)");
        try put(&db, "first");
    }

    /// One commit that writes main and the store.
    fn put(db: *Database, object: []const u8) !void {
        try db.begin();
        errdefer db.rollback() catch {};
        try db.exec("insert into t values (1)");
        _ = try db.putObject(object);
        try db.commit();
    }

    /// Both opens fail with `err`, whose detail names each of `files`.
    fn expectRefused(set: *const StoreSet, err: zova.Error, files: []const []const u8) !void {
        for ([_]bool{ false, true }) |read_only| {
            try std.testing.expectError(err, Database.openWithOptions(set.main, .{ .read_only = read_only }));
            const detail = filesystem.takeDetail(err) orelse return error.TestExpectedDetail;
            for (files) |file| try std.testing.expect(std.mem.indexOf(u8, detail, file) != null);
            try std.testing.expect(std.mem.indexOf(u8, detail, "must be writable") != null);
        }
    }

    /// The set opens, has `rows` rows and `objects` objects, and takes a
    /// commit that writes both files.
    fn expectWhole(set: *const StoreSet, rows: i64, objects: i64) !void {
        var db = try Database.open(set.main);
        defer db.deinit();
        try std.testing.expectEqual(rows, try rowCount(&db));
        var stmt = try db.sqlite_db.prepare("select count(*) from object_store._zova_objects");
        _ = try stmt.step();
        const found = stmt.columnInt64(0);
        stmt.deinit();
        try std.testing.expectEqual(objects, found);
        try put(&db, "last");
    }
};

test "an open names the -shm that a store file's time as read-only left unwritable" {
    if (!cwal_available) return error.SkipZigTest;
    try skipIfRoot();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: StoreSet = .{};
    try set.create(&tmp);

    try setReadOnly(set.store, true);
    {
        defer setReadOnly(set.store, false) catch {};
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.exec("insert into t values (2)");
        try std.testing.expectError(error.ReadOnly, db.putObject("refused"));
    }
    if (builtin.os.tag == .windows) {
        // SQLite gives a side file the database file's permissions on POSIX
        // only: here the store file alone is enough.
        try set.expectWhole(2, 1);
        return;
    }
    try std.testing.expect(!filesystem.isWritable(set.shm));
    // SQLite replaces an empty -wal file, so only the -shm is in the way.
    try set.expectRefused(error.CantOpen, &.{set.shm});
    // The open changes no file's permissions.
    try std.testing.expect(!filesystem.isWritable(set.shm));
    try setReadOnly(set.shm, false);
    try set.expectWhole(2, 1);
}

/// Commit to main and the store, then wait to be killed.
fn commitAndWait(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try StoreSet.put(&db, "second");
    try test_child.parent.send("r");
    var byte: [1]u8 = undefined;
    try test_child.parent.receive(&byte);
}

test "an open names the side files that someone made read-only" {
    if (!cwal_available) return error.SkipZigTest;
    try skipIfRoot();
    // The last commit is whole, or main lost its part of it.
    for ([_]bool{ false, true }) |torn| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var set: StoreSet = .{};
        try set.create(&tmp);
        var child = try test_child.spawn(commitAndWait, .{set.main}, .{});
        var byte: [1]u8 = undefined;
        try child.receive(&byte);
        child.kill();
        if (torn) {
            const wal = try tmp.dir.openFile(std.testing.io, "main.zova-wal", .{ .mode = .read_write });
            defer wal.close(std.testing.io);
            try wal.setLength(std.testing.io, (try wal.stat(std.testing.io)).size - 1);
            // Recovery drops the store's part from its WAL.
            try setReadOnly(set.wal, true);
            try set.expectRefused(error.CommitSetNeedsRepair, &.{set.wal});
            try setReadOnly(set.wal, false);
        } else {
            try setReadOnly(set.shm, true);
            try setReadOnly(set.wal, true);
            try set.expectRefused(error.CantOpen, &.{ set.shm, set.wal });
            try setReadOnly(set.shm, false);
            try setReadOnly(set.wal, false);
        }
        const commits: i64 = if (torn) 1 else 2;
        try set.expectWhole(commits, commits);
    }
}

test "creating a database or a store in a read-only directory returns ReadOnly" {
    try skipIfRoot();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "objects.zova");
    var new_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const new_path = try testingDbPath(&new_buffer, tmp.sub_path[0..], "new.zova");
    const dir = std.fs.path.dirname(main_path).?;

    var db = try Database.create(main_path);
    defer db.deinit();
    try zova.createObjectStore(store_path);

    try chmod(dir, 0o555);
    defer chmod(dir, 0o755) catch {};
    try std.testing.expectError(error.ReadOnly, Database.create(new_path));
    try std.testing.expect(std.mem.indexOf(u8, filesystem.takeDetail(error.ReadOnly).?, "is not writable") != null);
    try std.testing.expectError(error.ReadOnly, zova.createObjectStore(new_path));
    try std.testing.expectError(error.ReadOnly, zova.createVectorStore(new_path));
    try std.testing.expectError(error.ReadOnly, zova.createGraphStore(new_path));
    try std.testing.expectError(error.ReadOnly, db.bindNamedStore(.object, "default", store_path));
    try std.testing.expectError(error.ReadOnly, db.splitNamedStore(.graph, "default", new_path));
    try std.testing.expect(!exists(new_path, ""));
}

test "a network filesystem is refused at create, open, bind, store creation, split and migrate" {
    defer filesystem.test_override = null;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "objects.zova");
    var new_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const new_path = try testingDbPath(&new_buffer, tmp.sub_path[0..], "new.zova");
    {
        var db = try Database.create(main_path);
        defer db.deinit();
    }
    try zova.createObjectStore(store_path);

    filesystem.test_override = .{ .network = "nfs" };
    try std.testing.expectError(error.UnsupportedFilesystem, Database.create(new_path));
    const detail = filesystem.takeDetail(error.UnsupportedFilesystem).?;
    try std.testing.expect(std.mem.indexOf(u8, detail, "is on nfs; Zova databases need a local filesystem") != null);
    try std.testing.expectError(error.UnsupportedFilesystem, Database.open(main_path));
    try std.testing.expectError(error.UnsupportedFilesystem, Database.openWithOptions(main_path, .{ .read_only = true }));
    try std.testing.expectError(error.UnsupportedFilesystem, zova.createObjectStore(new_path));
    try std.testing.expectError(error.UnsupportedFilesystem, zova.createVectorStore(new_path));
    try std.testing.expectError(error.UnsupportedFilesystem, zova.createGraphStore(new_path));

    filesystem.test_override = null;
    var db = try Database.open(main_path);
    defer db.deinit();
    filesystem.test_override = .{ .network = "cifs" };
    const store_before = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, store_path, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(store_before);
    try std.testing.expectError(error.UnsupportedFilesystem, db.bindNamedStore(.object, "default", store_path));
    try std.testing.expectError(error.UnsupportedFilesystem, db.splitNamedStore(.graph, "default", new_path));
    try std.testing.expect(!exists(new_path, ""));
    // The refused calls wrote nothing: the store file is as it was, and it
    // still binds once it is on a local filesystem.
    const store_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, store_path, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(store_after);
    try std.testing.expectEqualSlices(u8, store_before, store_after);
    filesystem.test_override = null;
    try db.bindNamedStore(.object, "default", store_path);

    // A 1.x source migrates only to a local writable destination.
    filesystem.test_override = null;
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source = try testingDbPath(&source_buffer, tmp.sub_path[0..], "old.zova");
    const fixture = try std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), "tests/fixtures/format-15.zova", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(fixture);
    try std.Io.Dir.cwd().writeFile(std.Io.Threaded.global_single_threaded.io(), .{ .sub_path = source, .data = fixture });
    filesystem.test_override = .{ .network = "nfs" };
    try std.testing.expectError(error.UnsupportedFilesystem, zova.migrateDatabase(source, new_path, .{}));
    filesystem.test_override = .read_only_filesystem;
    try std.testing.expectError(error.ReadOnly, zova.migrateDatabase(source, new_path, .{}));
    try std.testing.expect(!exists(new_path, ""));
}

test "a set with a store on a network filesystem is refused, and opens once the store is moved" {
    defer filesystem.test_network_file = null;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "objects.zova");
    var moved_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const moved_path = try testingDbPath(&moved_buffer, tmp.sub_path[0..], "moved.zova");
    {
        var db = try Database.create(main_path);
        defer db.deinit();
        try zova.createObjectStore(store_path);
        try db.bindNamedStore(.object, "default", store_path);
    }
    const main_before = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, main_path, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(main_before);
    const store_before = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, store_path, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(store_before);

    filesystem.test_network_file = "objects.zova";
    for ([_]bool{ false, true }) |read_only| {
        try std.testing.expectError(error.UnsupportedFilesystem, Database.openWithOptions(main_path, .{ .read_only = read_only }));
        const detail = filesystem.takeDetail(error.UnsupportedFilesystem).?;
        try std.testing.expect(std.mem.indexOf(u8, detail, "is on nfs; Zova databases need a local filesystem") != null);
    }
    const main_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, main_path, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(main_after);
    const store_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, store_path, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(store_after);
    try std.testing.expectEqualSlices(u8, main_before, main_after);
    try std.testing.expectEqualSlices(u8, store_before, store_after);

    try tmp.dir.rename("objects.zova", tmp.dir, "moved.zova", std.testing.io);
    _ = try Database.relocateStores(main_path, &.{.{ .kind = .object, .name = "default", .path = moved_path }}, .{});
    var db = try Database.open(main_path);
    defer db.deinit();
    _ = try db.putObject("on a local filesystem");
}

test "bind refuses a store file whose name does not end in .zova, before anything is written" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "objects.zova");
    var other_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const other_path = try testingDbPath(&other_buffer, tmp.sub_path[0..], "objects.db");
    try zova.createObjectStore(store_path);
    try tmp.dir.rename("objects.zova", tmp.dir, "objects.db", std.testing.io);
    var db = try Database.create(main_path);
    defer db.deinit();

    const before = try tmp.dir.readFileAlloc(std.testing.io, "objects.db", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(before);
    try std.testing.expectError(error.NotZovaPath, db.bindNamedStore(.object, "default", other_path));
    try std.testing.expectError(error.NotZovaPath, db.bindNamedStore(.object, "default", "missing.db"));
    const after = try tmp.dir.readFileAlloc(std.testing.io, "objects.db", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
    // Nothing was made beside the file either.
    var entries = tmp.dir.iterate();
    while (try entries.next(std.testing.io)) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, "objects.db-"));
    }

    try tmp.dir.rename("objects.db", tmp.dir, "objects.zova", std.testing.io);
    try db.bindNamedStore(.object, "default", store_path);
}

test "on read-only media a set opens with immutable=1, refused while a member has WAL content" {
    defer filesystem.test_override = null;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "media.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "media.objects.zova");
    {
        var db = try Database.create(path);
        defer db.deinit();
        try db.exec("create table t(x); insert into t values (1)");
        try zova.createObjectStore(store_path);
        try db.bindNamedStore(.object, "default", store_path);
    }

    // Stands in for a read-only mount: nothing writes the files while
    // the test reads them.
    filesystem.test_override = .read_only_filesystem;
    {
        var db = try Database.open(path);
        defer db.deinit();
        try std.testing.expect(db.isReadOnly());
        try std.testing.expectEqual(@as(i64, 1), try rowCount(&db));
        const stores = try db.listStores(std.testing.allocator);
        defer @constCast(&stores).deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), stores.items.len);
        try std.testing.expectError(error.ReadOnly, db.exec("insert into t values (2)"));
    }
    // Nothing was created beside the files.
    try std.testing.expect(!exists(path, "-wal"));
    try std.testing.expect(!exists(path, "-shm"));

    // A member with WAL content: immutable=1 would not see it.
    filesystem.test_override = null;
    var writer = try Database.open(path);
    defer writer.deinit();
    try writer.exec("insert into t values (2)");
    try std.testing.expect(exists(path, "-wal"));
    filesystem.test_override = .read_only_filesystem;
    try std.testing.expectError(error.ReadOnly, Database.open(path));
    try std.testing.expectEqualStrings(
        "zova: the database has uncommitted recovery work and the medium is read-only; open it once on writable media",
        filesystem.takeDetail(error.ReadOnly).?,
    );
    filesystem.test_override = null;
}

test "a copy of a CWAL set on read-only media is a CWAL set of its own (#687, #704)" {
    if (!cwal_available) return error.SkipZigTest;
    defer filesystem.test_override = null;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [5][std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "media.zova");
    const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "media.objects.zova");
    {
        var db = try Database.create(path);
        defer db.deinit();
        try zova.createObjectStore(store_path);
        try db.bindNamedStore(.object, "default", store_path);
        // Commits of its own, whose markers a copy must not keep.
        try db.exec("create table t(x)");
        try db.begin();
        try db.exec("insert into t values (1)");
        _ = try db.putObject("in the store");
        try db.commit();
    }
    filesystem.test_override = .read_only_filesystem;
    var db = try Database.open(path);
    defer db.deinit();
    var memory = try zova.restoreBackupToMemory(path, .{});
    defer memory.deinit();
    filesystem.test_override = null;
    {
        var stmt = try memory.prepare("pragma application_id");
        defer stmt.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(0));
    }

    const one = try testingDbPath(&buffers[2], tmp.sub_path[0..], "one.zova");
    const files = try testingDbPath(&buffers[3], tmp.sub_path[0..], "files.zova");
    try db.backupTo(one, .{});
    try db.backupTo(files, .{ .store_files = true });
    // One compact file is refused, as on every read-only handle (#876).
    var compact_buffer: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectError(error.ReadOnly, db.compactTo(try testingDbPath(&compact_buffer, tmp.sub_path[0..], "compact.zova"), .{}));
    for ([_][:0]const u8{ one, files }) |out| {
        errdefer std.debug.print("copy: {s}\n", .{out});
        try std.testing.expect(!exists(out, "-cwal-lock"));
        {
            var raw = try sqlite.Database.open(out);
            defer raw.deinit();
            var stmt = try raw.prepare("select count(*) from _zova_cwal_marker where txn <> 0 or mask <> 0");
            defer stmt.deinit();
            try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
            try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(0));
        }
        var copy = try Database.open(out);
        defer copy.deinit();
        try std.testing.expect(copy.cwal_conn != null);
        try copy.exec("insert into t values (2)");
        try std.testing.expect(try copy.hasObject(zova.objectId("in the store")));
    }
}

test "creating a database on read-only media returns ReadOnly" {
    defer filesystem.test_override = null;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "new.zova");
    filesystem.test_override = .read_only_filesystem;
    try std.testing.expectError(error.ReadOnly, Database.create(path));
    try std.testing.expect(std.mem.indexOf(u8, filesystem.takeDetail(error.ReadOnly).?, "read-only filesystem") != null);
    try std.testing.expect(!exists(path, ""));
}

test "a database needs NTFS and room for its names on Windows" {
    if (!cwal_available) return error.SkipZigTest;
    defer filesystem.test_cwal_place = null;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [4][std.fs.max_path_bytes]u8 = undefined;
    const cwal_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "cwal.zova");
    const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "objects.zova");
    const new_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "new.zova");
    const source = try testingDbPath(&buffers[3], tmp.sub_path[0..], "old.zova");
    const io = std.testing.io;
    const fixture = try std.Io.Dir.cwd().readFileAlloc(io, "tests/fixtures/format-15.zova", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(fixture);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = source, .data = fixture });
    try createWithRow(cwal_path);
    try zova.createObjectStore(store_path);

    const Refusal = struct { place: filesystem.CwalPlace, err: anyerror, detail: []const u8 };
    for ([_]Refusal{
        .{ .place = .{ .file_system = "exFAT", .path_len = 20 }, .err = error.UnsupportedFilesystem, .detail = "is on exFAT; a CWAL set on Windows needs NTFS" },
        .{ .place = .{ .file_system = "NTFS", .path_len = 249 }, .err = error.CantOpen, .detail = "has 249 characters; on Windows a CWAL set's" },
    }) |refusal| {
        filesystem.test_cwal_place = null;
        var live = try Database.open(cwal_path);
        defer live.deinit();
        filesystem.test_cwal_place = refusal.place;

        try std.testing.expectError(refusal.err, Database.create(new_path));
        const detail = filesystem.takeDetail(refusal.err).?;
        try std.testing.expect(std.mem.indexOf(u8, detail, refusal.detail) != null);
        try std.testing.expectError(refusal.err, Database.open(cwal_path));
        try std.testing.expectError(refusal.err, live.bindNamedStore(.object, "default", store_path));
        try std.testing.expectError(refusal.err, live.splitNamedStore(.graph, "default", new_path));
        try std.testing.expectError(refusal.err, zova.migrateDatabase(source, new_path, .{}));
        try std.testing.expectError(refusal.err, @import("replication.zig").Standby.create(new_path, "none"));
        try std.testing.expectError(refusal.err, @import("replication.zig").Standby.open(std.testing.allocator, new_path));
        try std.testing.expect(!exists(new_path, ""));

        // A copy may go there (#687): only opening it needs the place. It
        // opens once it is somewhere else.
        try live.backupTo(new_path, .{});
        try std.testing.expectError(refusal.err, Database.open(new_path));
        filesystem.test_cwal_place = null;
        {
            var moved = try Database.open(new_path);
            defer moved.deinit();
            try std.testing.expectEqual(@as(i64, 1), try rowCount(&moved));
        }
        try std.Io.Dir.cwd().deleteFile(io, new_path);
    }

    // The longest main path is shorter than the longest store path.
    filesystem.test_cwal_place = .{ .file_system = "NTFS", .path_len = filesystem.cwalPathMax(.main) };
    try filesystem.requireCwal("a.zova", .main);
    filesystem.test_cwal_place = .{ .file_system = "ntfs", .path_len = filesystem.cwalPathMax(.main) + 1 };
    try std.testing.expectError(error.CantOpen, filesystem.requireCwal("a.zova", .main));
    try filesystem.requireCwal("a.zova", .store);
}

test "a name too long for the files beside it makes nothing, and the longest one works (#929)" {
    if (!cwal_available or builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const Call = enum { create, split, migrate, standby };
    for (std.enums.values(Call)) |call| for ([_]usize{ 244, 245, 247, 248, 251 }) |len| {
        errdefer std.debug.print("{t} with a name of {d} bytes\n", .{ call, len });
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var name: [251]u8 = @splat('n');
        @memcpy(name[len - ".zova".len .. len], ".zova");
        var path_buffer: [512]u8 = undefined;
        const path = try testingDbPath(&path_buffer, &tmp.sub_path, name[0..len]);
        var source_buffer: [256]u8 = undefined;
        const source = try testingDbPath(&source_buffer, &tmp.sub_path, "source.zova");
        if (call == .split) try createWithRow(source);
        if (call == .migrate) {
            const fixture = try std.Io.Dir.cwd().readFileAlloc(io, "tests/fixtures/format-15.zova", std.testing.allocator, .unlimited);
            defer std.testing.allocator.free(fixture);
            try tmp.dir.writeFile(io, .{ .sub_path = "source.zova", .data = fixture });
        }

        const result: anyerror!void = switch (call) {
            .create => if (Database.create(path)) |made| {
                var db = made;
                defer db.deinit();
                // Every kind of file that a set makes beside main.
                try db.enableReplication(.{});
                try db.exec("create table t(x)");
                const xid: zova.PreparedXid = @splat(0x29);
                try db.beginPreparable(.{ .writes = &.{.main} });
                try db.exec("insert into t values (1)");
                _ = try db.prepareTransaction(xid);
                _ = try db.resolvePrepared(xid, .commit);
            } else |err| err,
            .split => split: {
                var db = try Database.open(source);
                defer db.deinit();
                _ = db.splitObjectStore(path) catch |err| break :split err;
                try db.exec("insert into t values (2)");
            },
            .migrate => zova.migrateDatabase(source, path, .{}),
            .standby => @import("replication.zig").Standby.create(path, "none"),
        };
        if (len <= 244) {
            switch (call) {
                .create, .split => try result,
                // It can fail for the whole path: a migration needs a longer
                // one for a while.
                .migrate => {},
                // There is no bootstrap, which is looked at after the name.
                .standby => try std.testing.expectError(error.ReplicationNeedsBootstrap, result),
            }
            continue;
        }
        try std.testing.expectError(error.CantOpen, result);
        if (call == .migrate) {
            var plan = try zova.planMigration(std.testing.allocator, source, path, .{}, zova.bundledExtensionRegistry());
            defer plan.deinit(std.testing.allocator);
            try std.testing.expectEqual(@as(?anyerror, error.CantOpen), plan.failure);
        }
        var expected: [32]u8 = undefined;
        const detail = filesystem.takeDetail(error.CantOpen) orelse return error.NoDetail;
        try std.testing.expect(std.mem.indexOf(u8, detail, try std.fmt.bufPrint(&expected, "has {d} bytes, which is too", .{len})) != null);
        var files = tmp.dir.iterate();
        while (try files.next(io)) |file| try std.testing.expect(file.name[0] != 'n');
    };

    // What is there already keeps its own error.
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const name = @as([240]u8, @splat('n')) ++ ".zova".*;
    try tmp.dir.writeFile(io, .{ .sub_path = &name, .data = "x" });
    var path_buffer: [512]u8 = undefined;
    try std.testing.expectError(error.DestinationExists, Database.create(try testingDbPath(&path_buffer, &tmp.sub_path, &name)));

    // A copy can have a name that is too long to open, but only one that the
    // system takes with a WAL's.
    var source_buffer: [256]u8 = undefined;
    const source = try testingDbPath(&source_buffer, &tmp.sub_path, "source.zova");
    try createWithRow(source);
    var db = try Database.open(source);
    defer db.deinit();
    const longer = @as([243]u8, @splat('m')) ++ ".zova".*;
    const copy = try testingDbPath(&path_buffer, &tmp.sub_path, longer[1..]);
    try db.backupTo(copy, .{});
    try std.testing.expectError(error.CantOpen, Database.open(copy));
    const renamed = try testingDbPath(&path_buffer, &tmp.sub_path, "renamed.zova");
    try tmp.dir.rename(longer[1..], tmp.dir, "renamed.zova", io);
    var opened = try Database.open(renamed);
    defer opened.deinit();
    try std.testing.expectEqual(@as(i64, 1), try rowCount(&opened));
    try std.testing.expectError(error.CantOpen, db.backupTo(try testingDbPath(&path_buffer, &tmp.sub_path, &longer), .{}));
    var files = tmp.dir.iterate();
    while (try files.next(io)) |file| try std.testing.expect(file.name[0] != 'm');
}

test "every name CWAL and replication add to main's fits a Windows path" {
    const slot_and_incarnation = "31-18446744073709551615.zova";
    const id = "0123456789abcdef0123456789abcdef";
    const number = "18446744073709551615";
    const main_max = filesystem.cwalPathMax(.main);
    for ([_][]const u8{
        "-cwal-alive",
        "-node.new",
        "-prep/" ++ id ++ ".zprep-retired",
        "-prep/" ++ id ++ ".zprep.tmp",
        "-repl/segment-" ++ number,
        "-repl/archive-" ++ number ++ ".new",
        "-standby/envelopes/" ++ number ++ ".seg",
        "-standby/prepared/" ++ id,
        "-standby/members/map.new",
        "-standby/members/" ++ slot_and_incarnation ++ "-cwal-mgate",
        "-stores/members/" ++ slot_and_incarnation ++ "-cwal-mgate",
    }) |suffix| try std.testing.expect(main_max + suffix.len <= 259);
    // A standby's stores, and a promoted one's, are members themselves.
    try std.testing.expect(main_max + ("-standby/members/" ++ slot_and_incarnation).len <= filesystem.cwalPathMax(.store));
}

test "Windows refuses a CWAL path that is too long before it makes a file" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    if (!cwal_available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var full_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = full_buffer[0..try tmp.dir.realPath(std.testing.io, &full_buffer)];
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    // One character over the limit, then exactly at it.
    for ([_]usize{ 1, 0 }) |over| {
        const name_len = filesystem.cwalPathMax(.main) + over - dir.len - 1 - ".zova".len;
        @memset(buffer[0..name_len], 'n');
        const name = try std.testing.allocator.dupe(u8, buffer[0..name_len]);
        defer std.testing.allocator.free(name);
        const path = try std.fmt.bufPrintSentinel(&buffer, "{s}\\{s}.zova", .{ dir, name }, 0);
        if (over == 0) {
            try createWithRow(path);
            continue;
        }
        try std.testing.expectError(error.CantOpen, Database.create(path));
        try std.testing.expect(std.mem.indexOf(u8, filesystem.takeDetail(error.CantOpen).?, "characters; on Windows") != null);
        try std.testing.expect(!exists(path, ""));
    }
}

test "Windows refuses a database on a network share" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var full_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = full_buffer[0..try tmp.dir.realPath(std.testing.io, &full_buffer)];
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    // The administrators' share of the drive the test runs on.
    const share = try std.fmt.bufPrint(&buffer, "\\\\localhost\\{c}$\\{s}", .{ dir[0], dir[3..] });
    if (!filesystem.canAccess(share, .{})) return error.SkipZigTest;
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}\\new.zova", .{share}, 0);
    try std.testing.expectError(error.UnsupportedFilesystem, Database.create(path));
    try std.testing.expect(std.mem.indexOf(u8, filesystem.takeDetail(error.UnsupportedFilesystem).?, "is on a network share") != null);
    try std.testing.expect(!exists(path, ""));
}

test "a read-only tmpfs mount opens a set read-only (Linux, where the test can mount)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const mount_point = try std.fmt.bufPrintSentinel(&buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]}, 0);

    const pid = std.c.fork();
    if (pid < 0) return error.Unexpected;
    if (pid == 0) {
        // 0: passed, 77: cannot mount here, else the failing step.
        const code: u8 = mediaChild(mount_point) catch |err| switch (err) {
            error.CannotMount => 77,
            else => 1,
        };
        linux.exit_group(code);
    }
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    const code = (@as(u32, @bitCast(status)) >> 8) & 0xff;
    if (code == 77) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, 0), code);
}

/// In a new user and mount namespace: mount a tmpfs, create a set on it,
/// remount it read-only, then open the set read-write.
fn mediaChild(mount_point: [:0]const u8) !u8 {
    const uid = linux.getuid();
    const gid = linux.getgid();
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) return error.CannotMount;
    try writeProc("/proc/self/setgroups", "deny");
    var map: [64]u8 = undefined;
    try writeProc("/proc/self/uid_map", try std.fmt.bufPrint(&map, "0 {d} 1", .{uid}));
    try writeProc("/proc/self/gid_map", try std.fmt.bufPrint(&map, "0 {d} 1", .{gid}));
    if (linux.errno(linux.mount("none", "/", null, linux.MS.REC | linux.MS.PRIVATE, 0)) != .SUCCESS) return error.CannotMount;
    if (linux.errno(linux.mount("tmpfs", mount_point.ptr, "tmpfs", 0, 0)) != .SUCCESS) return error.CannotMount;

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buffer, "{s}/media.zova", .{mount_point}, 0);
    try createWithRow(path);
    if (linux.errno(linux.mount(null, mount_point.ptr, null, linux.MS.REMOUNT | linux.MS.RDONLY, 0)) != .SUCCESS) return error.CannotMount;

    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buffer, "{s}", .{mount_point});
    if (try filesystem.classify(dir) != .read_only_filesystem) return error.NotReadOnly;
    var db = try Database.open(path);
    defer db.deinit();
    if (!db.isReadOnly()) return error.NotReadOnly;
    if (try rowCount(&db) != 1) return error.WrongCount;
    if (Database.create(try std.fmt.bufPrintSentinel(&dir_buffer, "{s}/new.zova", .{mount_point}, 0))) |_| return error.Created else |err| if (err != error.ReadOnly) return err;
    return 0;
}

fn writeProc(path: [:0]const u8, text: []const u8) !void {
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .WRONLY }, @as(c_uint, 0));
    if (fd < 0) return error.CannotMount;
    defer _ = std.c.close(fd);
    if (std.c.write(fd, text.ptr, text.len) != @as(isize, @intCast(text.len))) return error.CannotMount;
}

const linux = std.os.linux;

test "what root makes beside a database of another user belongs to that user (Linux, where the test can be two users) (#947)" {
    if (comptime builtin.os.tag != .linux or !cwal_available) return error.SkipZigTest;
    // Two users: root and a second one, here or in a user namespace.
    const real_root = std.c.geteuid() == 0;
    const second_user = if (real_root) 1 else firstSubordinateId() orelse return error.SkipZigTest;
    var ready: [2]c_int = undefined;
    try std.testing.expectEqual(0, std.c.pipe(&ready));
    defer _ = std.c.close(ready[0]);

    const pid = std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        // 0: passed, 77: no second user here, else a failure.
        const code: u8 = twoUsersChild(ready, real_root) catch |err| switch (err) {
            error.NoSecondUser => 77,
            else => code: {
                std.debug.print("as root beside a database of another user: {t}\n", .{err});
                break :code 1;
            },
        };
        linux.exit_group(code);
    }
    _ = std.c.close(ready[1]);
    // The child has its namespace; only this process may give it two users.
    var byte: [1]u8 = undefined;
    if (!real_root and std.c.read(ready[0], &byte, 1) == 1) {
        for ([_][]const u8{ "newgidmap", "newuidmap" }, [_]u32{ linux.getgid(), linux.getuid() }) |program, id| {
            var text: [3][16]u8 = undefined;
            const result = std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{
                program,
                try std.fmt.bufPrint(&text[0], "{d}", .{pid}),
                "0",
                try std.fmt.bufPrint(&text[1], "{d}", .{id}),
                "1",
                "1",
                try std.fmt.bufPrint(&text[2], "{d}", .{second_user}),
                "1",
            } }) catch break;
            std.testing.allocator.free(result.stdout);
            std.testing.allocator.free(result.stderr);
        }
    }
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    const code = (@as(u32, @bitCast(status)) >> 8) & 0xff;
    if (code == 77) return error.SkipZigTest;
    try std.testing.expectEqual(0, status);
}

/// The first user and group id in /etc/subuid that this user may give to the
/// users of a namespace; the groups are expected to be the same.
fn firstSubordinateId() ?u32 {
    var buffer: [4096]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(std.testing.io, "/etc/subuid", &buffer) catch return null;
    var id_buffer: [16]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buffer, "{d}", .{linux.getuid()}) catch return null;
    const name = std.mem.span(std.c.getenv("USER") orelse "");
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        const user = fields.next() orelse continue;
        if (!std.mem.eql(u8, user, id) and !std.mem.eql(u8, user, name)) continue;
        return std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch continue;
    }
    return null;
}

const OwnerSet = struct {
    buffers: [3][128:0]u8 = undefined,
    dir: [:0]const u8 = undefined,
    main: [:0]const u8 = undefined,
    store: [:0]const u8 = undefined,

    const xid: zova.PreparedXid = @splat(0x47);
    /// Of the main file: read for the group, nothing for others.
    const file_mode = 0o640;

    /// Not below the build directory: the second user may not reach that.
    fn init(set: *OwnerSet) !void {
        set.dir = try std.fmt.bufPrintSentinel(&set.buffers[0], "/tmp/zova-owner-{d}", .{linux.getpid()}, 0);
        set.main = try std.fmt.bufPrintSentinel(&set.buffers[1], "{s}/m.zova", .{set.dir}, 0);
        set.store = try std.fmt.bufPrintSentinel(&set.buffers[2], "{s}/s.zova", .{set.dir}, 0);
    }

    fn asOwner(set: *OwnerSet) !void {
        try zova.createObjectStore(set.store);
        var db = try Database.create(set.main);
        defer db.deinit();
        try db.exec("create table t(x)");
        try db.bindNamedStore(.object, "default", set.store);
        for ([_][:0]const u8{ set.main, set.store }) |path| if (std.c.chmod(path, file_mode) != 0) return error.Chmod;
    }

    /// Every kind of file that Zova makes beside a database.
    fn asRoot(set: *OwnerSet) !void {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.enableReplication(.{});
        try db.begin();
        try db.exec("insert into t values (1)");
        _ = try db.putObject("one");
        try db.commit();
        try db.exec("create table p(x)");
        try db.beginPreparable(.{ .writes = &.{.main} });
        try db.exec("insert into p values (1)");
        _ = try db.prepareTransaction(xid);
        try set.expectOwner(true);
    }

    fn asOwnerAgain(set: *OwnerSet) !void {
        var db = try Database.open(set.main);
        defer db.deinit();
        if (db.isReadOnly()) return error.OpenedReadOnly;
        _ = try db.resolvePrepared(xid, .commit);
        try db.exec("insert into t values (2)");
        _ = try db.putObject("two");
        if (try rowCount(&db) != 2) return error.WrongCount;
    }

    fn deleteSideFiles(set: *OwnerSet) !void {
        var dir = try std.Io.Dir.cwd().openDir(std.testing.io, set.dir, .{ .iterate = true });
        defer dir.close(std.testing.io);
        var entries = dir.iterate();
        while (try entries.next(std.testing.io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".zova")) try dir.deleteTree(std.testing.io, entry.name);
        }
    }

    /// Whatever is in the directory belongs to user and group 1.
    fn expectOwner(set: *OwnerSet, all_kinds: bool) !void {
        var dir = try std.Io.Dir.cwd().openDir(std.testing.io, set.dir, .{ .iterate = true });
        defer dir.close(std.testing.io);
        var walker = try dir.walk(std.testing.allocator);
        defer walker.deinit();
        var wrong = false;
        var missing = [_][]const u8{
            "m.zova-zwal",
            "s.zova-zwal",
            "m.zova-shm",
            "m.zova-cwal-lock",
            "m.zova-cwal-alive",
            "m.zova-cwal-gate",
            "m.zova-cwal-snap",
            "m.zova-cwal-mgate",
            "m.zova-cwal-own",
            "s.zova-cwal-own",
            "s.zova-cwal-mgate",
            "m.zova-node",
            "m.zova-prep",
            "m.zova-prep/47474747474747474747474747474747.zprep",
            "m.zova-repl",
            "m.zova-repl/state",
            "m.zova-repl/archive-0",
        };
        while (try walker.next(std.testing.io)) |entry| {
            for (&missing) |*name| if (std.mem.eql(u8, name.*, entry.path)) {
                name.* = "";
            };
            const found = try attributes(dir.handle, entry.path);
            const mode: u16 = if (entry.kind == .directory) 0o750 else file_mode;
            if (found.uid == 1 and found.gid == 1 and found.mode & 0o7777 == mode) continue;
            std.debug.print("{s}: owner {d}:{d}, mode {o}\n", .{ entry.path, found.uid, found.gid, found.mode & 0o7777 });
            wrong = true;
        }
        if (wrong) return error.WrongOwner;
        if (all_kinds) for (missing) |name| if (name.len != 0) {
            std.debug.print("root did not make {s}\n", .{name});
            return error.NotMade;
        };
    }
};

fn attributes(dir: c_int, path: [:0]const u8) !linux.Statx {
    var found: linux.Statx = undefined;
    if (std.c.statx(dir, path, linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true, .UID = true, .GID = true }, &found) != 0) return error.Stat;
    return found;
}

/// Run `step` in a process of the second user.
fn asSecondUser(set: *OwnerSet, step: *const fn (*OwnerSet) anyerror!void) !void {
    const pid = std.c.fork();
    if (pid < 0) return error.Fork;
    if (pid == 0) {
        if (std.c.setgid(1) != 0 or std.c.setuid(1) != 0) linux.exit_group(2);
        step(set) catch |err| {
            std.debug.print("as the database's user: {t}\n", .{err});
            linux.exit_group(1);
        };
        linux.exit_group(0);
    }
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    if (status != 0) return error.SecondUserFailed;
}

fn twoUsersChild(ready: [2]c_int, real_root: bool) !u8 {
    if (!real_root) {
        if (linux.errno(linux.unshare(linux.CLONE.NEWUSER)) != .SUCCESS) return error.NoSecondUser;
        if (std.c.write(ready[1], "x", 1) != 1) return error.NoSecondUser;
        // Root once the parent has written both maps.
        for (0..200) |_| {
            if (std.c.geteuid() == 0 and linux.getegid() == 0) break;
            try std.testing.io.sleep(.fromMilliseconds(10), .awake);
        } else return error.NoSecondUser;
    }
    var set: OwnerSet = .{};
    try set.init();
    if (std.c.mkdir(set.dir, 0o755) != 0) return error.Mkdir;
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, set.dir) catch {};
    // Some systems give a namespace no rights.
    if (std.c.fchownat(std.c.AT.FDCWD, set.dir, 1, 1, 0) != 0) return error.NoSecondUser;

    try asSecondUser(&set, OwnerSet.asOwner);
    // Names that the user made lead to files of root, which stay root's.
    try set.deleteSideFiles();
    var secrets: [2][:0]const u8 = undefined;
    var buffers: [2][128:0]u8 = undefined;
    for (&secrets, &buffers, [_][]const u8{ "-cwal-lock", "-cwal-gate" }, 0..) |*secret, *buffer, suffix, i| {
        secret.* = try std.fmt.bufPrintSentinel(buffer, "{s}/secret-{d}", .{ set.dir, i }, 0);
        (try std.Io.Dir.cwd().createFile(std.testing.io, secret.*, .{})).close(std.testing.io);
        if (std.c.chmod(secret.*, 0o600) != 0) return error.Chmod;
        var name_buffer: [128]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&name_buffer, "{s}{s}", .{ set.main, suffix }, 0);
        if ((if (i == 0) std.c.symlink(secret.*, name) else std.c.link(secret.*, name)) != 0) return error.Link;
    }
    {
        var db = try Database.open(set.main);
        defer db.deinit();
    }
    for (secrets) |secret| {
        const found = try attributes(std.c.AT.FDCWD, secret);
        if (found.uid != 0 or found.mode & 0o777 != 0o600) return error.GaveAwayRootsFile;
    }

    // As a restored set: the database files alone.
    try set.deleteSideFiles();
    try set.asRoot();
    try set.expectOwner(false);
    try asSecondUser(&set, OwnerSet.asOwnerAgain);
    return 0;
}
