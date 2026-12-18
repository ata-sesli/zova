//! Member-file protection P3 (#359, protect.zig): the layout transitions,
//! the CWAL VFS's WAL name mapping and the page-1 transform.
const std = @import("std");
const cwal = @import("cwal.zig");
const protect = cwal.protect;
const c = @import("sqlite_c");
const sys = @import("cwal_sys");

var registered = false;

fn registerOnce() void {
    if (registered) return;
    cwal.register();
    registered = true;
}

const Files = struct {
    db_buf: [256]u8 = undefined,
    wal_buf: [256]u8 = undefined,
    hidden_buf: [256]u8 = undefined,
    db: [:0]const u8 = undefined,
    wal: [:0]const u8 = undefined,
    hidden: [:0]const u8 = undefined,

    fn init(files: *Files, tmp: *std.testing.TmpDir) !void {
        files.db = try std.fmt.bufPrintSentinel(&files.db_buf, ".zig-cache/tmp/{s}/m.zova", .{tmp.sub_path}, 0);
        files.wal = try protect.walPath(&files.wal_buf, files.db, false);
        files.hidden = try protect.walPath(&files.hidden_buf, files.db, true);
    }
};

fn exists(path: [:0]const u8) bool {
    return std.c.access(path.ptr, std.c.F_OK) == 0;
}

fn size(path: [:0]const u8) i64 {
    const fd = std.c.open(path.ptr, .{}, @as(c_uint, 0));
    if (fd < 0) return -1;
    defer _ = std.c.close(fd);
    return cwal.fileSize(fd) orelse -1;
}

fn rawVersions(path: [:0]const u8) ![2]u8 {
    const fd = std.c.open(path.ptr, .{}, @as(c_uint, 0));
    if (fd < 0) return error.Open;
    defer _ = std.c.close(fd);
    var bytes: [2]u8 = undefined;
    if (std.c.pread(fd, &bytes, 2, 18) != 2) return error.Read;
    return bytes;
}

fn open(path: [:0]const u8, vfs: ?[*:0]const u8) !?*c.sqlite3 {
    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, vfs) != c.SQLITE_OK) {
        _ = c.sqlite3_close(db);
        return error.Sqlite;
    }
    return db;
}

fn exec(db: ?*c.sqlite3, sql: [:0]const u8) c_int {
    return c.sqlite3_exec(db, sql.ptr, null, null, null);
}

fn count(db: ?*c.sqlite3) !i64 {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, "select count(*) from t", -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
    return c.sqlite3_column_int64(stmt, 0);
}

/// A WAL-mode database with three rows in `t`, closed (no WAL left).
fn createPlain(path: [:0]const u8) !void {
    const db = try open(path, null);
    defer _ = c.sqlite3_close(db);
    try std.testing.expectEqual(c.SQLITE_OK, exec(db, "pragma journal_mode=wal; create table t(x); insert into t values (1), (2), (3)"));
}

test "the header bytes and WAL names of the protected layout" {
    try std.testing.expect(protect.versionsProtected(&.{ 3, 3 }));
    try std.testing.expect(!protect.versionsProtected(&.{ 2, 2 }));
    try std.testing.expect(!protect.versionsProtected(&.{ 3, 2 }));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a/m.zova-wal", try protect.walPath(&buf, "a/m.zova", false));
    try std.testing.expectEqualStrings("a/m.zova-zwal", try protect.walPath(&buf, "a/m.zova", true));
}

test "a protected file refuses a plain SQLite opener without a change and opens through the CWAL VFS" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var files: Files = .{};
    try files.init(&tmp);
    try createPlain(files.db);
    try std.testing.expectEqual([2]u8{ 2, 2 }, try rawVersions(files.db));
    try std.testing.expect(!try protect.isProtected(files.db));

    try protect.protect(files.db);
    try std.testing.expect(try protect.isProtected(files.db));
    try std.testing.expectEqual([2]u8{ 3, 3 }, try rawVersions(files.db));
    // Repeating a transition changes nothing.
    try protect.protect(files.db);

    // SQLite's unix VFS refuses the file.
    {
        const db = try open(files.db, null);
        defer _ = c.sqlite3_close(db);
        try std.testing.expectError(error.Sqlite, count(db));
        try std.testing.expectEqual(c.SQLITE_NOTADB, c.sqlite3_errcode(db));
    }
    try std.testing.expect(!exists(files.wal));
    try std.testing.expectEqual([2]u8{ 3, 3 }, try rawVersions(files.db));

    // The CWAL VFS reads and writes it, with its WAL under the hidden name.
    {
        const db = try open(files.db, "cwal");
        defer _ = c.sqlite3_close(db);
        try std.testing.expectEqual(@as(i64, 3), try count(db));
        // A schema change writes page 1.
        try std.testing.expectEqual(c.SQLITE_OK, exec(db, "create table u(y); insert into t values (4)"));
        try std.testing.expect(exists(files.hidden));
        try std.testing.expect(!exists(files.wal));
        try std.testing.expect(size(files.hidden) > 32);
        // The WAL's page-1 frame keeps the true version bytes.
        const fd = std.c.open(files.hidden.ptr, .{}, @as(c_uint, 0));
        defer _ = std.c.close(fd);
        var frame_header: [24]u8 = undefined;
        var page_bytes: [2]u8 = undefined;
        var at: i64 = 32;
        var page_size_bytes: [4]u8 = undefined;
        try std.testing.expectEqual(@as(isize, 4), std.c.pread(fd, &page_size_bytes, 4, 8));
        const page_size: i64 = std.mem.readInt(u32, &page_size_bytes, .big);
        var found = false;
        while (std.c.pread(fd, &frame_header, 24, at) == 24) : (at += 24 + page_size) {
            if (std.mem.readInt(u32, frame_header[0..4], .big) != 1) continue;
            try std.testing.expectEqual(@as(isize, 2), std.c.pread(fd, &page_bytes, 2, at + 24 + 18));
            try std.testing.expectEqual([2]u8{ 2, 2 }, page_bytes);
            found = true;
        }
        try std.testing.expect(found);
        // A checkpoint that copies page 1 keeps the file protected.
        try std.testing.expectEqual(c.SQLITE_OK, exec(db, "pragma wal_checkpoint(truncate)"));
        try std.testing.expectEqual([2]u8{ 3, 3 }, try rawVersions(files.db));
        try std.testing.expectEqual(@as(i64, 4), try count(db));
    }
    // The last close deleted the hidden WAL, not a `-wal`.
    try std.testing.expect(!exists(files.hidden));
    try std.testing.expect(!exists(files.wal));
    try std.testing.expectEqual([2]u8{ 3, 3 }, try rawVersions(files.db));

    try protect.unprotect(files.db);
    try protect.unprotect(files.db);
    try std.testing.expectEqual([2]u8{ 2, 2 }, try rawVersions(files.db));
    const db = try open(files.db, null);
    defer _ = c.sqlite3_close(db);
    try std.testing.expectEqual(@as(i64, 4), try count(db));
}

test "the CWAL VFS leaves an unprotected file's WAL and header bytes as SQLite writes them" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var files: Files = .{};
    try files.init(&tmp);
    try createPlain(files.db);
    const db = try open(files.db, "cwal");
    defer _ = c.sqlite3_close(db);
    try std.testing.expectEqual(c.SQLITE_OK, exec(db, "insert into t values (4)"));
    try std.testing.expect(exists(files.wal));
    try std.testing.expect(!exists(files.hidden));
    try std.testing.expectEqual(c.SQLITE_OK, exec(db, "pragma wal_checkpoint(truncate)"));
    try std.testing.expectEqual([2]u8{ 2, 2 }, try rawVersions(files.db));
}

test "the layout transitions keep the WAL in use and drop a stale one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var files: Files = .{};
    try files.init(&tmp);
    try createPlain(files.db);

    // A plain header names `-wal` as the WAL in use: protect renames it
    // over a stale hidden WAL.
    for ([_][:0]const u8{ files.wal, files.hidden }) |path| {
        const fd = std.c.open(path.ptr, .{ .CREAT = true, .ACCMODE = .WRONLY }, @as(c_uint, 0o644));
        _ = std.c.close(fd);
    }
    try protect.protect(files.db);
    try std.testing.expect(!exists(files.wal));
    try std.testing.expect(exists(files.hidden));

    // A protected header names the hidden WAL: unprotect renames it over a
    // stale `-wal`.
    {
        const fd = std.c.open(files.wal.ptr, .{ .CREAT = true, .ACCMODE = .WRONLY }, @as(c_uint, 0o644));
        _ = std.c.close(fd);
    }
    try protect.unprotect(files.db);
    try std.testing.expect(exists(files.wal));
    try std.testing.expect(!exists(files.hidden));

    // A plain header beside both: the hidden one is stale and goes.
    {
        const fd = std.c.open(files.hidden.ptr, .{ .CREAT = true, .ACCMODE = .WRONLY }, @as(c_uint, 0o644));
        _ = std.c.close(fd);
    }
    try protect.unprotect(files.db);
    try std.testing.expect(exists(files.wal));
    try std.testing.expect(!exists(files.hidden));

    // A WAL that holds frames refuses either transition.
    {
        const fd = std.c.open(files.wal.ptr, .{ .ACCMODE = .WRONLY }, @as(c_uint, 0));
        defer _ = std.c.close(fd);
        const junk: [64]u8 = @splat(1);
        try std.testing.expectEqual(@as(isize, 64), std.c.pwrite(fd, &junk, junk.len, 0));
    }
    try std.testing.expectError(error.ProtocolViolation, protect.protect(files.db));
    try std.testing.expectEqual([2]u8{ 2, 2 }, try rawVersions(files.db));
}

/// SQLite's SHARED lock: a read lock on its shared byte range, 510 bytes
/// from 2 past the pending byte at 1 GiB (sqlite3.c `SHARED_FIRST`).
const shared_first = 0x40000000 + 2;
const shared_size = 510;

/// The file a child checks (a child body takes no arguments).
var lock_path: [:0]const u8 = undefined;

/// Run in a child process: 1 if another process holds a lock on SQLite's
/// shared range of `lock_path`, 0 if none does. F_GETLK reports only other
/// processes' locks.
fn sharedLockSeen() u8 {
    const fd = std.c.open(lock_path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true });
    if (fd < 0) return 2;
    var fl = std.mem.zeroes(sys.struct_flock);
    fl.l_type = @intCast(sys.F_WRLCK);
    fl.l_whence = sys.SEEK_SET;
    fl.l_start = shared_first;
    fl.l_len = shared_size;
    if (sys.fcntl(fd, sys.F_GETLK, &fl) != 0) return 2;
    return @intFromBool(fl.l_type != sys.F_UNLCK);
}

/// Whether this process holds a SHARED lock on `path`, as another process
/// sees it.
fn holdsSharedLock(path: [:0]const u8) !bool {
    lock_path = path;
    const pid = std.c.fork();
    if (pid == 0) std.c._exit(sharedLockSeen());
    if (pid < 0) return error.ForkFailed;
    var status: c_int = 0;
    if (std.c.waitpid(pid, &status, 0) != pid) return error.WaitFailed;
    return switch ((status >> 8) & 0xff) {
        0 => false,
        1 => true,
        else => error.ChildFailed,
    };
}

// #528: a POSIX lock belongs to the process and the file, so closing any
// descriptor of the file drops all of them. The header reads and writes of
// protect.zig go through SQLite's unix VFS, which keeps a descriptor of a
// locked file open; a connection of this process keeps its SHARED lock
// across them. Control: the same read with a descriptor of its own.
test "header reads and writes keep this process's SQLite locks on the file (#528)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var files: Files = .{};
    try files.init(&tmp);
    try createPlain(files.db);
    const db = try open(files.db, null);
    defer _ = c.sqlite3_close(db);
    _ = c.sqlite3_db_config(db, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    // A WAL connection keeps its SHARED lock once it has read.
    try std.testing.expectEqual(@as(i64, 3), try count(db));
    try std.testing.expect(try holdsSharedLock(files.db));

    try std.testing.expect(!try protect.isProtected(files.db));
    try std.testing.expect(try holdsSharedLock(files.db));
    var header: [100]u8 = undefined;
    try std.testing.expectEqual(protect.Read.full, try protect.readDatabaseFile(files.db, &header, 0));
    try std.testing.expect(try holdsSharedLock(files.db));
    try std.testing.expectEqual(protect.Read.short, try protect.readDatabaseFile(files.db, &header, 1 << 20));
    try std.testing.expect(try holdsSharedLock(files.db));
    // The transitions write bytes 18/19 and sync them.
    try protect.protect(files.db);
    try std.testing.expectEqual([2]u8{ 3, 3 }, try rawVersionsKeepingLocks(files.db));
    try std.testing.expect(try holdsSharedLock(files.db));
    try protect.unprotect(files.db);
    try std.testing.expectEqual([2]u8{ 2, 2 }, try rawVersionsKeepingLocks(files.db));
    try std.testing.expect(try holdsSharedLock(files.db));

    // Control: a descriptor of its own drops the lock.
    _ = try rawVersions(files.db);
    try std.testing.expect(!try holdsSharedLock(files.db));
}

/// Bytes 18/19 as stored, read through `protect`.
fn rawVersionsKeepingLocks(path: [:0]const u8) ![2]u8 {
    var bytes: [2]u8 = undefined;
    if (try protect.readDatabaseFile(path, &bytes, protect.version_offset) != .full) return error.Read;
    return bytes;
}

test "a missing database file reads as missing (#528)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var files: Files = .{};
    try files.init(&tmp);
    var header: [100]u8 = undefined;
    try std.testing.expectEqual(protect.Read.missing, try protect.readDatabaseFile(files.db, &header, 0));
    try std.testing.expect(!try protect.isProtected(files.db));
}
