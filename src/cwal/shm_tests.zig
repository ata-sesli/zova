//! Recovery owns every member before it reads or resets a member's -shm
//! (#351, `ownMember` and `resetShm` in cwal.zig). An alone open must
//! return Busy while another connection, in this process or another one,
//! has a member open, and leave that connection's -shm and its locks as they
//! were; it must reset a -shm in place, never unlink it; and it must not
//! reset a -shm whose dead-man-switch byte another process still holds.
const std = @import("std");
const builtin = @import("builtin");
const cwal = @import("cwal.zig");
const c = @import("sqlite_c");
const sys = @import("cwal_sys");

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
            if (c.sqlite3_open_v2(set.paths[i].ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, "unix") != c.SQLITE_OK) return error.Sqlite;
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
    if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, "unix") != c.SQLITE_OK) return error.Sqlite;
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

/// The -shm's inode, or null if it does not exist. statx on Linux: Zig's
/// libc bindings give struct stat only elsewhere (as `cwal.fileId`).
fn inode(path: [:0]const u8) ?u64 {
    if (builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        if (std.c.statx(std.c.AT.FDCWD, path, 0, .{ .INO = true }, &stx) != 0) return null;
        return stx.ino;
    }
    var st: std.c.Stat = undefined;
    if (std.c.stat(path, &st) != 0) return null;
    return @intCast(st.ino);
}

/// Open the set alone and expect Busy; close it if it opened.
fn expectBusy(set: *const Set) !void {
    if (cwal.Conn.open(set.slice(), writer)) |w| {
        w.close();
        return error.OpenedAlthoughHeld;
    } else |err| try std.testing.expectEqual(error.Busy, err);
}

/// A forked child: runs `body` (which must not use SQLite connections of
/// the parent), reports its byte, then waits for the parent before exiting.
const Child = struct {
    pid: std.c.pid_t,
    from_child: c_int,
    to_child: c_int,

    fn spawn(comptime body: fn () u8) !Child {
        var up: [2]c_int = undefined;
        var down: [2]c_int = undefined;
        if (std.c.pipe(&up) != 0 or std.c.pipe(&down) != 0) return error.PipeFailed;
        const pid = std.c.fork();
        if (pid == 0) {
            _ = std.c.close(up[0]);
            _ = std.c.close(down[1]);
            const result = body();
            _ = std.c.write(up[1], @ptrCast(&result), 1);
            var go: u8 = 0;
            _ = std.c.read(down[0], @ptrCast(&go), 1);
            std.c._exit(0);
        }
        if (pid < 0) return error.ForkFailed;
        _ = std.c.close(up[1]);
        _ = std.c.close(down[0]);
        return .{ .pid = pid, .from_child = up[0], .to_child = down[1] };
    }

    fn report(child: *Child) !u8 {
        var b: u8 = 0;
        if (std.c.read(child.from_child, @ptrCast(&b), 1) != 1) return error.ChildDied;
        return b;
    }

    /// Let the child exit (closing what it opened) and reap it.
    fn release(child: *Child) void {
        const go: u8 = 1;
        _ = std.c.write(child.to_child, @ptrCast(&go), 1);
        var status: c_int = 0;
        _ = std.c.waitpid(child.pid, &status, 0);
        _ = std.c.close(child.from_child);
        _ = std.c.close(child.to_child);
    }
};

/// The member path a child works on (a child body takes no arguments).
var child_path: [:0]const u8 = undefined;
var child_shm: [:0]const u8 = undefined;

/// 1 if another process holds a lock on the -shm's dead-man-switch byte
/// (as every connection that maps it does), 0 if none does.
fn dmsHeldElsewhere() u8 {
    const fd = std.c.open(child_shm.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true });
    if (fd < 0) return 2;
    defer _ = std.c.close(fd);
    var fl = std.mem.zeroes(sys.struct_flock);
    fl.l_type = @intCast(sys.F_WRLCK);
    fl.l_whence = sys.SEEK_SET;
    fl.l_start = 128;
    fl.l_len = 1;
    if (sys.fcntl(fd, sys.F_GETLK, &fl) != 0) return 2;
    return @intFromBool(fl.l_type != sys.F_UNLCK);
}

/// Open the member, read it, write a row, and keep the connection open.
fn holdPlain() u8 {
    const db = openPlain(child_path) catch return 0;
    if (c.sqlite3_exec(db, "insert into t(v) values ('child')", null, null, null) != c.SQLITE_OK) return 0;
    return 1;
}

/// As `holdPlain`, then lose the database-file locks without closing the
/// connection: close(2) of any descriptor of a file drops every POSIX lock
/// the process holds on it. The connection keeps the -shm mapped and its
/// dead-man-switch lock.
fn holdPlainBroken() u8 {
    if (holdPlain() != 1) return 0;
    const fd = std.c.open(child_path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return 0;
    _ = std.c.close(fd);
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
    child_shm = set.shm;
    var child = try Child.spawn(dmsHeldElsewhere);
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
    child_path = set.paths[1];
    var child = try Child.spawn(holdPlain);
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
    child_path = set.paths[1];
    var child = try Child.spawn(holdPlainBroken);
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
    if (std.c.chmod(set.paths[1].ptr, 0o444) != 0) return error.ChmodFailed;
    defer _ = std.c.chmod(set.paths[1].ptr, 0o644);
    // Permissions are no barrier to root.
    const probe = std.c.open(set.paths[1].ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true });
    if (probe >= 0) {
        _ = std.c.close(probe);
        return error.SkipZigTest;
    }
    const before = inode(set.shm) orelse return error.NoShm;
    const r = try cwal.Conn.open(set.slice(), .{ .mode = .cwal, .role = .reader, .busy_timeout_ms = 0 });
    defer r.close();
    try std.testing.expectEqual(before, inode(set.shm).?);
    child_shm = set.shm;
    var child = try Child.spawn(dmsHeldElsewhere);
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
    const keep = std.c.open(set.shm.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (keep < 0) return error.NoShm;
    defer _ = std.c.close(keep);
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
    try mutated("heads-before-ownership", sameProcessHolder, error.DmsLockLost);
}

test "shm: a reset without the dead-man-switch byte opens the set (mutation)" {
    try mutated("no-shm-dms-check", brokenLockHolder, error.OpenedAlthoughHeld);
}

test "shm: unlinking the -shm replaces it (mutation)" {
    try mutated("shm-unlink", resetInPlace, error.ShmReplaced);
}
