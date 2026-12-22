//! Cases of #304 that a Windows file system makes different: links, another
//! program's handles, and a process that is terminated. Those that Linux and
//! macOS can run have the same result there.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const zova = @import("zova.zig");
const filesystem = @import("database/filesystem.zig");
const test_child = @import("test_child.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const testingLinkDirectory = @import("zova_test_support.zig").testingLinkDirectory;

const Database = zova.Database;
const cwal_available = @import("database/cwal_set.zig").available;
const windows = builtin.os.tag == .windows;
const PathBuffer = [std.fs.max_path_bytes]u8;

/// A CWAL set in `tmp`: `main.zova` with a table `t` and the object store
/// `store.zova`.
const Set = struct {
    main_buffer: PathBuffer = undefined,
    store_buffer: PathBuffer = undefined,
    main: [:0]const u8 = undefined,
    store: [:0]const u8 = undefined,

    fn create(set: *Set, tmp: *std.testing.TmpDir) !void {
        set.main = try testingDbPath(&set.main_buffer, tmp.sub_path[0..], "main.zova");
        set.store = try testingDbPath(&set.store_buffer, tmp.sub_path[0..], "store.zova");
        try zova.createObjectStore(set.store);
        var db = try Database.createWithOptions(set.main, .{ .commit_protocol = .cwal });
        defer db.deinit();
        try db.bindNamedStore(.object, "default", set.store);
        try db.exec("create table t(x)");
    }
};

fn count(db: *Database, comptime sql: [:0]const u8) !i64 {
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    _ = try stmt.step();
    return stmt.columnInt64(0);
}

test "a set opened through a linked directory is the same set" {
    if (!cwal_available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "real", .default_dir);
    var full_buffer: PathBuffer = undefined;
    const root = full_buffer[0..try tmp.dir.realPath(testing.io, &full_buffer)];
    var buffers: [4]PathBuffer = undefined;
    const sep = std.fs.path.sep_str;
    try testingLinkDirectory(
        try std.fmt.bufPrint(&buffers[0], "{s}" ++ sep ++ "real", .{root}),
        try std.fmt.bufPrint(&buffers[1], "{s}" ++ sep ++ "link", .{root}),
    );
    const real = try std.fmt.bufPrintSentinel(&buffers[2], "{s}" ++ sep ++ "real" ++ sep ++ "main.zova", .{root}, 0);
    const linked = try std.fmt.bufPrintSentinel(&buffers[3], "{s}" ++ sep ++ "link" ++ sep ++ "main.zova", .{root}, 0);

    var a = try Database.createWithOptions(real, .{ .commit_protocol = .cwal });
    defer a.deinit();
    try a.exec("create table t(x); insert into t values (1)");
    var b = try Database.open(linked);
    defer b.deinit();
    try b.exec("insert into t values (2)");
    try a.exec("insert into t values (3)");
    try testing.expectEqual(@as(i64, 3), try count(&a, "select count(*) from t"));
    try testing.expectEqual(@as(i64, 3), try count(&b, "select count(*) from t"));
}

/// `path` in upper case, but for the extension, which Zova compares as is.
fn otherCase(buffer: *PathBuffer, path: []const u8) ![:0]const u8 {
    const extension = std.fs.path.extension(path);
    const upper = std.ascii.upperString(buffer, path[0 .. path.len - extension.len]);
    @memcpy(buffer[upper.len..path.len], extension);
    buffer[path.len] = 0;
    return buffer[0..path.len :0];
}

test "a set opened with other letter case is the same set (Windows)" {
    if (!cwal_available or !windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    var a = try Database.open(set.main);
    defer a.deinit();
    var buffer: PathBuffer = undefined;
    var b = try Database.open(try otherCase(&buffer, set.main));
    defer b.deinit();
    // A store bound by such a name is the row's file when the set opens.
    var second_buffer: PathBuffer = undefined;
    const second = try testingDbPath(&second_buffer, tmp.sub_path[0..], "second.zova");
    try zova.createObjectStore(second);
    try a.bindNamedStore(.object, "second", try otherCase(&buffer, second));
    var reopened = try Database.open(set.main);
    reopened.deinit();
    try a.exec("insert into t values (1)");
    try b.exec("insert into t values (2)");
    try testing.expectEqual(@as(i64, 2), try count(&a, "select count(*) from t"));
}

test "a main file with a second hard link is refused while the link exists" {
    if (!cwal_available) return error.SkipZigTest;
    const os = @import("cwal/cwal.zig").os;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    var buffer: PathBuffer = undefined;
    const alias = try testingDbPath(&buffer, tmp.sub_path[0..], "alias.zova");
    try os.link(set.main, alias);
    try testing.expectError(error.MemberOwned, Database.open(set.main));
    try testing.expectError(error.MemberOwned, Database.open(alias));
    try os.unlink(alias);
    var db = try Database.open(set.main);
    db.deinit();
}

const kernel32 = struct {
    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?*anyopaque) callconv(.winapi) std.os.windows.HANDLE;
};

/// Hold `path` open without FILE_SHARE_DELETE, as SQLite and most programs
/// do, until the parent ends this process.
fn holdOpen(path: []const u8) !void {
    if (comptime !windows) return;
    var wide: [std.os.windows.PATH_MAX_WIDE:0]u16 = undefined;
    wide[try std.unicode.wtf8ToWtf16Le(&wide, path)] = 0;
    const h = kernel32.CreateFileW(&wide, 0x80000000, 0x3, null, 3, 0x80, null);
    if (h == std.os.windows.INVALID_HANDLE_VALUE) return error.CantOpen;
    try test_child.parent.send("r");
    var byte: [1]u8 = undefined;
    test_child.parent.receive(&byte) catch {};
}

/// A process that has a file open (`holdOpen`).
pub const Holder = struct {
    child: test_child.Child,

    pub fn start(path: []const u8) !Holder {
        var child = try test_child.spawn(holdOpen, .{path}, .{});
        var byte: [1]u8 = undefined;
        try child.receive(&byte);
        return .{ .child = child };
    }

    pub fn end(holder: *Holder) !void {
        try holder.child.send("e");
        _ = try holder.child.wait();
    }
};

test "a file another process does not share makes an enable and a disable of replication Busy until it closes (Windows)" {
    if (comptime !windows) return error.SkipZigTest;
    if (!cwal_available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    var buffer: PathBuffer = undefined;
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.exec("insert into t values (1)");
        // Main's WAL is the last file the enable renames: the store is
        // protected by then.
        var holder = try Holder.start(try std.fmt.bufPrint(&buffer, "{s}-wal", .{set.main}));
        try testing.expectError(error.Busy, db.enableReplication(.{}));
        // Undone: a writable set without replication, for others too.
        try testing.expect(!db.replicationEnabled());
        try db.exec("insert into t values (2)");
        {
            var other = try Database.open(set.main);
            defer other.deinit();
            try other.exec("insert into t values (3)");
        }
        try holder.end();
        try db.enableReplication(.{});
        try testing.expect(db.replicationEnabled());
        try db.exec("insert into t values (4)");

        holder = try Holder.start(try std.fmt.bufPrint(&buffer, "{s}" ++ zova.replication_wal_suffix, .{set.main}));
        try testing.expectError(error.Busy, db.disableReplication());
        try testing.expectError(error.ReadOnly, db.exec("insert into t values (5)"));
        try holder.end();
    }
    // The next read-write open finishes the disable.
    var db = try Database.open(set.main);
    defer db.deinit();
    try testing.expect(!db.replicationEnabled());
    try testing.expectEqual(@as(i64, 4), try count(&db, "select count(*) from t"));
    try db.exec("insert into t values (5)");
}

test "a prepare file another process does not share fails a resolution after its record, never with Busy (Windows)" {
    if (comptime !windows) return error.SkipZigTest;
    if (!cwal_available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    var db = try Database.open(set.main);
    defer db.deinit();
    // Without replication the file is deleted, with it retired.
    for ([_]bool{ false, true }, 1..) |replicated, n| {
        if (replicated) try db.enableReplication(.{});
        const xid: zova.PreparedXid = @splat(@intCast(n));
        try db.beginPreparable(.{ .writes = &.{.main} });
        try db.exec("insert into t values (1)");
        _ = try db.prepareTransaction(xid);
        var buffer: PathBuffer = undefined;
        var holder = try Holder.start(try std.fmt.bufPrint(&buffer, "{s}-prep/{x}.zprep", .{ set.main, &xid }));
        // `Busy` would say that nothing was recorded.
        try testing.expectError(error.CantOpen, db.resolvePrepared(xid, .commit));
        try testing.expectEqual(@as(i64, @intCast(n)), try count(&db, "select count(*) from t"));
        try holder.end();
        const again = try db.resolvePrepared(xid, .commit);
        try testing.expectEqual(zova.PreparedOutcome.committed, again.outcome);
        try testing.expect(!again.recorded);
    }
}

/// Commit to main and the store together, over and over, until killed.
fn commitForever(main: [:0]const u8, round: u32) !void {
    var db = try Database.openWithOptions(main, .{ .busy_timeout_ms = 10_000 });
    defer db.deinit();
    var n: u32 = 0;
    while (true) : (n += 1) {
        try db.beginImmediate();
        try db.exec("insert into t values (1)");
        _ = try db.putObject(std.mem.asBytes(&[_]u32{ round, n }));
        try db.commit();
        if (n == 0) try test_child.parent.send("r");
    }
}

test "a process terminated during commits over two files leaves each commit whole and holds no lock" {
    if (!cwal_available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    // This handle outlives every writer, so the next commit resolves what a
    // dead one left; an open finds the same.
    var db = try Database.openWithOptions(set.main, .{ .busy_timeout_ms = 10_000 });
    defer db.deinit();
    var random: std.Random.DefaultPrng = .init(304);
    for (0..10) |round| {
        var child = try test_child.spawn(commitForever, .{ set.main, @as(u32, @intCast(round)) }, .{});
        var byte: [1]u8 = undefined;
        try child.receive(&byte);
        try std.Io.sleep(testing.io, .fromMicroseconds(random.random().intRangeAtMost(i64, 0, 20_000)), .awake);
        child.kill();
        try db.exec("create table if not exists after_kill(x); insert into after_kill values (1)");
        var fresh = try Database.open(set.main);
        defer fresh.deinit();
        const rows = try count(&fresh, "select count(*) from t");
        try testing.expect(rows > 0);
        try testing.expectEqual(rows, try count(&fresh, "select count(*) from object_store._zova_objects"));
    }
}

test "an unbind while another handle has the set open is seen by that handle" {
    if (!cwal_available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    var a = try Database.open(set.main);
    defer a.deinit();
    var b = try Database.open(set.main);
    defer b.deinit();
    try a.unbindNamedStore(.object, "default");
    try b.exec("insert into t values (1)");
    const stores = try b.listStores(testing.allocator);
    defer @constCast(&stores).deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), stores.items.len);
}
