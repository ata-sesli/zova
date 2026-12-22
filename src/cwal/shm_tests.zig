//! Recovery owns every member before it reads or resets a member's -shm
//! (#351, `ownMember` and `resetShm` in cwal.zig). An alone open must
//! return Busy while another connection, in this process or another one,
//! has a member open, and leave that connection's -shm and its locks as they
//! were; it must reset a -shm in place, never unlink it; and it must not
//! reset a -shm whose dead-man-switch byte another process still holds.
const std = @import("std");
const builtin = @import("builtin");
const cwal = @import("cwal.zig");
const os = cwal.os;
const test_child = @import("../test_child.zig");
const c = @import("sqlite_c");

var registered = false;

fn registerOnce() void {
    if (registered) return;
    cwal.register();
    registered = true;
}

const Set = struct {
    tmp: std.testing.TmpDir,
    buf: [2][256]u8 = undefined,
    paths: [2][:0]const u8 = undefined,
    list: [2][]const u8 = undefined,
    shm_buf: [260]u8 = undefined,
    /// The second member's -shm.
    shm: [:0]const u8 = undefined,

    /// In place: `paths` point into `buf`.
    fn init(set: *Set) !void {
        set.* = .{ .tmp = std.testing.tmpDir(.{}) };
        for (0..2) |i| {
            set.paths[i] = try std.fmt.bufPrintSentinel(&set.buf[i], ".zig-cache/tmp/{s}/{s}", .{ &set.tmp.sub_path, if (i == 0) "main.db" else "s1.db" }, 0);
            set.list[i] = set.paths[i];
            var db: ?*c.sqlite3 = null;
            defer _ = c.sqlite3_close(db);
            if (c.sqlite3_open_v2(set.paths[i].ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, os.vfs_name) != c.SQLITE_OK) return error.Sqlite;
            if (c.sqlite3_exec(db, "pragma journal_mode=wal; create table t(k integer primary key, v text)", null, null, null) != c.SQLITE_OK) return error.Sqlite;
        }
        set.shm = try std.fmt.bufPrintSentinel(&set.shm_buf, "{s}-shm", .{set.paths[1]}, 0);
    }

    fn slice(set: *const Set) []const []const u8 {
        return &set.list;
    }

    fn deinit(set: *Set) void {
        set.tmp.cleanup();
    }
};

/// The second member's schema (cwal.zig `schema_names`).
const member = "m1";

const writer: cwal.Options = .{ .mode = .cwal, .role = .writer, .busy_timeout_ms = 0 };

/// A connection outside the set (SQLite's unix VFS, this library) that has
/// read the member, so it holds a SHARED lock on it and maps its -shm.
fn openPlain(path: [:0]const u8) !*c.sqlite3 {
    var db: ?*c.sqlite3 = null;
    errdefer _ = c.sqlite3_close(db);
    if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, os.vfs_name) != c.SQLITE_OK) return error.Sqlite;
    if (c.sqlite3_exec(db, "select count(*) from t", null, null, null) != c.SQLITE_OK) return error.Sqlite;
    return db.?;
}

fn rowCount(db: ?*c.sqlite3, comptime sql: [:0]const u8) !i64 {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
    return c.sqlite3_column_int64(stmt, 0);
}

/// The -shm's inode, or null if it does not exist.
fn inode(path: [:0]const u8) ?u64 {
    return (cwal.fileId(path) orelse return null).ino;
}

extern "kernel32" fn SetFileAttributesW([*:0]const u16, u32) callconv(.winapi) c_int;

fn setReadOnly(path: []const u8, on: bool) !void {
    if (builtin.os.tag == .windows) {
        // std.Io of Zig 0.17 cannot. FILE_ATTRIBUTE_READONLY or _NORMAL.
        var wide: [std.os.windows.PATH_MAX_WIDE:0]u16 = undefined;
        wide[try std.unicode.wtf8ToWtf16Le(&wide, path)] = 0;
        if (SetFileAttributesW(&wide, if (on) 0x1 else 0x80) == 0) return error.Unexpected;
        return;
    }
    const mode: u16 = if (on) 0o444 else 0o644;
    try std.Io.Dir.cwd().setFilePermissions(std.testing.io, path, @fromBackingInt(mode), .{});
}

/// Open the set alone and expect Busy; close it if it opened.
fn expectBusy(set: *const Set) !void {
    if (cwal.Conn.open(set.slice(), writer)) |w| {
        w.close();
        return error.OpenedAlthoughHeld;
    } else |err| try std.testing.expectEqual(error.Busy, err);
}

/// A child process: runs `body` with the member's path and its -shm's,
/// reports its byte, then waits for the parent before exiting.
const Child = struct {
    process: test_child.Child,

    fn spawn(comptime body: fn (path: [:0]const u8, shm: [:0]const u8) u8, set: *const Set) !Child {
        const run = struct {
            fn run(path: [:0]const u8, shm: [:0]const u8) !void {
                const result = body(path, shm);
                try test_child.parent.send(&.{result});
                var go: [1]u8 = undefined;
                test_child.parent.receive(&go) catch {};
            }
        }.run;
        return .{ .process = try test_child.spawn(run, .{ set.paths[1], set.shm }, .{}) };
    }

    fn report(child: *Child) !u8 {
        var b: [1]u8 = undefined;
        try child.process.receive(&b);
        return b[0];
    }

    /// Let the child exit (closing what it opened) and reap it.
    fn release(child: *Child) void {
        child.process.endInput();
        _ = child.process.wait() catch {};
    }
};

/// 1 if another process holds a lock on the -shm's dead-man-switch byte
/// (as every connection that maps it does), 0 if none does.
fn dmsHeldElsewhere(_: [:0]const u8, shm: [:0]const u8) u8 {
    const fd = os.open(shm.ptr, .{ .access = .read_write }) catch -1;
    if (fd < 0) return 2;
    defer os.close(fd);
    return @intFromBool(!os.tryProcessLock(fd, 128));
}

/// Open the member, read it, write a row, and keep the connection open.
fn holdPlain(path: [:0]const u8, _: [:0]const u8) u8 {
    const db = openPlain(path) catch return 0;
    if (c.sqlite3_exec(db, "insert into t(v) values ('child')", null, null, null) != c.SQLITE_OK) return 0;
    return 1;
}

/// As `holdPlain`, then lose the database-file locks without closing the
/// connection: close(2) of any descriptor of a file drops every POSIX lock
/// the process holds on it. The connection keeps the -shm mapped and its
/// dead-man-switch lock. On Windows no lock is lost like that, so there this
/// holds what the opener meets: the lock of a connection that maps the -shm.
fn holdPlainBroken(path: [:0]const u8, shm: [:0]const u8) u8 {
    if (builtin.os.tag == .windows) {
        const fd = os.open(shm, .{ .access = .read_write, .create = true }) catch return 0;
        return @intFromBool(os.ofd.tryLock(fd, 128, .shared));
    }
    if (holdPlain(path, shm) != 1) return 0;
    const fd = os.open(path.ptr, .{}) catch -1;
    if (fd < 0) return 0;
    os.close(fd);
    return 1;
}

/// A plain connection of this process has the second member open: the
/// alone open returns Busy, and the connection keeps its -shm (same inode)
/// and its lock on the dead-man-switch byte, which a raw open and close of
/// the -shm by the opener would have dropped.
fn sameProcessHolder(set: *Set) anyerror!void {
    const plain = try openPlain(set.paths[1]);
    var plain_open = true;
    defer if (plain_open) {
        _ = c.sqlite3_close(plain);
    };
    const before = inode(set.shm) orelse return error.NoShm;
    try expectBusy(set);
    try std.testing.expectEqual(before, inode(set.shm).?);
    var child = try Child.spawn(dmsHeldElsewhere, set);
    const held = try child.report();
    child.release();
    if (held != 1) return error.DmsLockLost;
    // The connection still works, and the set opens once it closed.
    if (c.sqlite3_exec(plain, "insert into t(v) values ('plain')", null, null, null) != c.SQLITE_OK) return error.Sqlite;
    _ = c.sqlite3_close(plain);
    plain_open = false;
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try std.testing.expectEqual(@as(i64, 1), try rowCount(w.db, "select count(*) from " ++ member ++ ".t"));
}

test "shm: an alone open returns Busy while a connection of this process has a member open" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try sameProcessHolder(&set);
}

test "shm: an alone open returns Busy while another process has a member open" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    var child = try Child.spawn(holdPlain, &set);
    var released = false;
    defer if (!released) child.release();
    try std.testing.expectEqual(@as(u8, 1), try child.report());
    const before = inode(set.shm) orelse return error.NoShm;
    try expectBusy(&set);
    try std.testing.expectEqual(before, inode(set.shm).?);
    child.release();
    released = true;
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try std.testing.expectEqual(@as(i64, 1), try rowCount(w.db, "select count(*) from " ++ member ++ ".t"));
}

/// A process maps the member's -shm but lost its database-file lock: the
/// opener owns the member, and the dead-man-switch byte refuses the reset.
fn brokenLockHolder(set: *Set) anyerror!void {
    var child = try Child.spawn(holdPlainBroken, set);
    defer child.release();
    try std.testing.expectEqual(@as(u8, 1), try child.report());
    try expectBusy(set);
}

test "shm: recovery does not reset a -shm another process still maps" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try brokenLockHolder(&set);
}

// A member this process cannot write cannot be owned (#296, `ownMember`):
// the alone open still opens the set, and leaves that member's -shm and the
// locks of the connection that maps it as they were.
test "shm: an alone open leaves the -shm of a member this process cannot write as it is" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const plain = try openPlain(set.paths[1]);
    defer _ = c.sqlite3_close(plain);
    try setReadOnly(set.paths[1], true);
    defer setReadOnly(set.paths[1], false) catch {};
    // Permissions are no barrier to root.
    const probe = os.open(set.paths[1].ptr, .{ .access = .read_write }) catch -1;
    if (probe >= 0) {
        os.close(probe);
        return error.SkipZigTest;
    }
    const before = inode(set.shm) orelse return error.NoShm;
    const r = try cwal.Conn.open(set.slice(), .{ .mode = .cwal, .role = .reader, .busy_timeout_ms = 0 });
    defer r.close();
    try std.testing.expectEqual(before, inode(set.shm).?);
    var child = try Child.spawn(dmsHeldElsewhere, &set);
    const held = try child.report();
    child.release();
    if (held != 1) return error.DmsLockLost;
    try std.testing.expectEqual(@as(i64, 0), try rowCount(plain, "select count(*) from t"));
    try std.testing.expectEqual(@as(i64, 0), try rowCount(r.db, "select count(*) from " ++ member ++ ".t"));
}

/// A -shm left by a connection that kept its WAL files: the next alone open
/// resets it in place, so it keeps its inode.
fn resetInPlace(set: *Set) anyerror!void {
    {
        const plain = try openPlain(set.paths[1]);
        defer _ = c.sqlite3_close(plain);
        var persist: c_int = 1;
        if (c.sqlite3_file_control(plain, "main", c.SQLITE_FCNTL_PERSIST_WAL, &persist) != c.SQLITE_OK) return error.Sqlite;
        if (c.sqlite3_exec(plain, "insert into t(v) values ('plain')", null, null, null) != c.SQLITE_OK) return error.Sqlite;
    }
    const before = inode(set.shm) orelse return error.NoShm;
    // Keep the old -shm's inode allocated until the check: if it were
    // unlinked and freed, the file SQLite creates next could be given the
    // same inode number, and a replacement would look like a reset in
    // place. Declared before `w`, so it closes after `w`.
    const keep = os.open(set.shm.ptr, .{}) catch -1;
    if (keep < 0) return error.NoShm;
    defer os.close(keep);
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    if (inode(set.shm) != before) return error.ShmReplaced;
    try std.testing.expectEqual(@as(i64, 1), try rowCount(w.db, "select count(*) from " ++ member ++ ".t"));
}

test "shm: recovery resets a -shm in place" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try resetInPlace(&set);
}

fn mutated(comptime mutation: []const u8, comptime body: fn (*Set) anyerror!void, expected: anyerror) !void {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const saved = cwal.fault.mutate;
    cwal.fault.mutate = mutation;
    defer cwal.fault.mutate = saved;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try std.testing.expectError(expected, body(&set));
}

test "shm: reading the heads before owning the members drops the holder's lock (mutation)" {
    // Closing a file drops no lock of another handle there.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try mutated("heads-before-ownership", sameProcessHolder, error.DmsLockLost);
}

test "shm: a reset without the dead-man-switch byte opens the set (mutation)" {
    try mutated("no-shm-dms-check", brokenLockHolder, error.OpenedAlthoughHeld);
}

test "shm: unlinking the -shm replaces it (mutation)" {
    try mutated("shm-unlink", resetInPlace, error.ShmReplaced);
}
