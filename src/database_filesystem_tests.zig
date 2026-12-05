//! Read-only media, read-only directories and network filesystems (#296).

const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova.zig");
const filesystem = @import("database/filesystem.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const Database = zova.Database;
const cwal_available = @import("database/cwal_set.zig").available;

fn chmod(path: []const u8, mode: std.c.mode_t) !void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = try std.fmt.bufPrintSentinel(&buffer, "{s}", .{path}, 0);
    if (std.c.chmod(path_z.ptr, mode) != 0) return error.Unexpected;
}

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

/// The protocols a database can be created with on this build.
const protocols: []const Database.CommitProtocol = if (cwal_available) &.{ .cwal, .plain_wal } else &.{.plain_wal};

/// Chmod is no barrier to root.
fn skipIfRoot() !void {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    if (std.c.getuid() == 0) return error.SkipZigTest;
}

fn createWithRow(path: [:0]const u8, protocol: Database.CommitProtocol) !void {
    var db = try Database.createWithOptions(path, .{ .commit_protocol = protocol });
    defer db.deinit();
    try db.exec("create table t(x); insert into t values (1)");
}

test "a read-write open in a read-only directory opens read-only when the reader's files exist" {
    try skipIfRoot();
    for (protocols) |protocol| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try testingDbPath(&buffer, tmp.sub_path[0..], "ro-dir.zova");
        const dir = std.fs.path.dirname(path).?;
        try createWithRow(path, protocol);
        // An open handle keeps the -wal, -shm and CWAL sidecar files.
        var writer = try Database.open(path);
        defer writer.deinit();
        try std.testing.expect(!writer.isReadOnly());

        try chmod(dir, 0o555);
        defer chmod(dir, 0o755) catch {};
        var db = try Database.open(path);
        defer db.deinit();
        try std.testing.expect(db.isReadOnly());
        try std.testing.expectEqual(protocol, db.commitProtocol());
        try std.testing.expectEqual(@as(i64, 1), try rowCount(&db));
        try std.testing.expectError(error.ReadOnly, db.exec("insert into t values (2)"));

        // The writer's commits stay visible to the read-only handle.
        try writer.exec("insert into t values (3)");
        try std.testing.expectEqual(@as(i64, 2), try rowCount(&db));
    }
}

test "a read-only directory without the reader's files refuses the open with ReadOnly naming the file" {
    try skipIfRoot();
    for (protocols) |protocol| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try testingDbPath(&buffer, tmp.sub_path[0..], "ro-dir-closed.zova");
        const dir = std.fs.path.dirname(path).?;
        try createWithRow(path, protocol);
        // A clean close removes the -wal and -shm files.
        try std.testing.expect(!exists(path, "-wal"));

        try chmod(dir, 0o555);
        defer chmod(dir, 0o755) catch {};
        try std.testing.expectError(error.ReadOnly, Database.open(path));
        const detail = filesystem.takeDetail(error.ReadOnly).?;
        try std.testing.expect(std.mem.indexOf(u8, detail, "-wal is missing") != null);
        try std.testing.expectError(error.ReadOnly, Database.openWithOptions(path, .{ .read_only = true }));
    }
}

test "a main file this process cannot write opens read-only" {
    try skipIfRoot();
    for (protocols) |protocol| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try testingDbPath(&buffer, tmp.sub_path[0..], "ro-main.zova");
        try createWithRow(path, protocol);
        try chmod(path, 0o444);
        defer chmod(path, 0o644) catch {};
        var db = try Database.open(path);
        defer db.deinit();
        try std.testing.expect(db.isReadOnly());
        try std.testing.expectEqual(@as(i64, 1), try rowCount(&db));
        try std.testing.expectError(error.ReadOnly, db.exec("insert into t values (2)"));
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

    // Bind and split on a live CWAL set come with #295.
    var db = try Database.createWithOptions(main_path, .{ .commit_protocol = .plain_wal });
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
        // Bind and split on a live CWAL set come with #295.
        var db = try Database.createWithOptions(main_path, .{ .commit_protocol = .plain_wal });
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
    try std.testing.expectError(error.UnsupportedFilesystem, db.bindNamedStore(.object, "default", store_path));
    try std.testing.expectError(error.UnsupportedFilesystem, db.splitNamedStore(.graph, "default", new_path));
    try std.testing.expect(!exists(new_path, ""));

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

test "on read-only media a set opens with immutable=1, refused while a member has WAL content" {
    // Windows classifies no location yet (#304), so it never opens immutable.
    if (!filesystem.opens_immutable) return error.SkipZigTest;
    defer filesystem.test_override = null;
    for (protocols) |protocol| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try testingDbPath(&buffer, tmp.sub_path[0..], "media.zova");
        var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "media.objects.zova");
        {
            var db = try Database.createWithOptions(path, .{ .commit_protocol = .plain_wal });
            defer db.deinit();
            try db.exec("create table t(x); insert into t values (1)");
            try zova.createObjectStore(store_path);
            try db.bindNamedStore(.object, "default", store_path);
            if (protocol == .cwal) try db.setCommitProtocol(.cwal);
        }

        // Stands in for a read-only mount: nothing writes the files while
        // the test reads them.
        filesystem.test_override = .read_only_filesystem;
        {
            var db = try Database.open(path);
            defer db.deinit();
            try std.testing.expect(db.isReadOnly());
            try std.testing.expectEqual(protocol, db.commitProtocol());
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

test "a read-only tmpfs mount opens a set read-only (Linux, where the test can mount)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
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
    const linux = std.os.linux;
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
    try createWithRow(path, if (cwal_available) .cwal else .plain_wal);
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
