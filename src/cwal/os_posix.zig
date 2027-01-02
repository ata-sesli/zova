//! The operating system calls of CWAL and replication on Linux and macOS
//! (#304): files, locks, shared memory, clocks and waits. No other engine
//! file calls the system directly, and none reads `errno`: a call that can
//! fail in a way its caller tells apart returns `Error`, every other one
//! returns null, false or -1.
//!
//! A file is a small integer, -1 for none.
const std = @import("std");
const builtin = @import("builtin");
const sys = @import("cwal_sys");
const cwal = @import("cwal.zig");
const max_path_bytes = @import("path_limit.zig").max_path_bytes;
const private_files = @import("private_files.zig");
const FileId = cwal.FileId;
const FileStamp = cwal.FileStamp;

/// The failures that callers tell apart; `Io` is every other one.
pub const Error = error{ NotFound, Exists, Busy, NotEmpty, Io };

/// How long what a dead process held can refuse a caller: not at all, a
/// process that has ended holds nothing.
pub const remnant_ms: u64 = 0;

pub const PathBuf = [max_path_bytes]u8;

fn failed() Error {
    return switch (std.c._errno().*) {
        sys.ENOENT => error.NotFound,
        sys.EEXIST => error.Exists,
        sys.EWOULDBLOCK => error.Busy,
        sys.ENOTEMPTY => error.NotEmpty,
        else => error.Io,
    };
}

fn interrupted() bool {
    return std.c._errno().* == sys.EINTR;
}

fn check(rc: c_int) Error!void {
    if (rc != 0) return failed();
}

// The functions that Zig's std declares as well are called through `std.c`,
// the others through `cwal_sys`: generated C must not declare one function
// twice with different types.

// ---------------------------------------------------------------------------
// Files
// ---------------------------------------------------------------------------

pub const OpenFlags = struct {
    access: enum { read, write, read_write } = .read,
    /// Create a missing file, readable by everyone and writable by its owner.
    create: bool = false,
    /// With `create`: `Exists` if there is a file already.
    exclusive: bool = false,
    truncate: bool = false,
    append: bool = false,
    /// Fail on a symbolic link.
    no_follow: bool = false,
};

/// Open a file; a child process does not inherit it.
pub fn open(path: [*:0]const u8, flags: OpenFlags) Error!c_int {
    if (flags.access != .read and private_files.isDatabase(path)) return error.Io;
    const private = try private_files.Opening.begin(path, flags.access != .read);
    defer private.end();
    var system: std.c.O = .{
        .ACCMODE = switch (flags.access) {
            .read => .RDONLY,
            .write => .WRONLY,
            .read_write => .RDWR,
        },
        .CREAT = flags.create,
        .EXCL = flags.exclusive,
        .TRUNC = flags.truncate,
        .APPEND = flags.append,
        .NOFOLLOW = flags.no_follow,
        .CLOEXEC = true,
    };
    const owner = (if (flags.create) Owner.of(path) else null) orelse return openWith(path, system);
    // Only a file that this call made may change hands: its name can lead to
    // another file of root, through a link that the database's user put there.
    system.EXCL = true;
    if (openWith(path, system)) |fd| {
        owner.give(fd, .file);
        return fd;
    } else |err| if (err != error.Exists or flags.exclusive) return err;
    system.EXCL = false;
    return openWith(path, system);
}

/// Who gets the files and directories that root makes beside a database of
/// another user (#947), as SQLite does it for the WAL: that user could not
/// open the database afterwards if they belonged to root.
const Owner = struct {
    uid: std.c.uid_t,
    gid: std.c.gid_t,
    mode: std.c.mode_t,

    /// Null if what this process makes at `path` stays its own.
    fn of(path: [*:0]const u8) ?Owner {
        if (std.c.geteuid() != 0 or private_files.active != null) return null;
        const database = private_files.databaseOf(std.mem.span(path)) orelse return null;
        var buf: PathBuf = undefined;
        const name = std.fmt.bufPrintSentinel(&buf, "{s}", .{database}, 0) catch return null;
        const owner: Owner = if (builtin.os.tag == .linux) linux: {
            var stx: std.os.linux.Statx = undefined;
            if (std.c.statx(std.c.AT.FDCWD, name, 0, .{ .TYPE = true, .MODE = true, .UID = true, .GID = true }, &stx) != 0) return null;
            break :linux .{ .uid = stx.uid, .gid = stx.gid, .mode = stx.mode };
        } else other: {
            var st: std.c.Stat = undefined;
            if (std.c.stat(name, &st) != 0) return null;
            break :other .{ .uid = st.uid, .gid = st.gid, .mode = st.mode };
        };
        return if (owner.uid == 0 or !std.c.S.ISREG(owner.mode)) null else owner;
    }

    /// Best effort: root can go on if it may not do this, as on some network
    /// file systems. The file then stays as it was made.
    fn give(owner: Owner, fd: c_int, kind: enum { file, directory }) void {
        if (std.c.fchown(fd, owner.uid, owner.gid) != 0) return;
        // The user has to write the file even if the database is read-only.
        const file_mode = (owner.mode & 0o666) | 0o600;
        // Who may read a directory may also use what is in it.
        _ = std.c.fchmod(fd, if (kind == .file) file_mode else file_mode | ((file_mode & 0o444) >> 2));
    }
};

/// Open an existing file for reading and writing; null if this process may not
/// write it: no permission, or a file system that is read-only. Every other
/// failure is an error, so that nobody takes it for that.
pub fn openIfAllowed(path: [*:0]const u8) Error!?c_int {
    if (private_files.isDatabase(path)) return error.Io;
    const private = try private_files.Opening.begin(path, true);
    defer private.end();
    // Not every failure comes from the system.
    std.c._errno().* = 0;
    return openWith(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }) catch |err| switch (std.c._errno().*) {
        sys.EACCES, sys.EPERM, sys.EROFS => null,
        else => err,
    };
}

/// Open a directory, to sync it (`sync`) or to see that it is one.
pub fn openDir(path: [*:0]const u8) Error!c_int {
    return openWith(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
}

fn openWith(path: [*:0]const u8, flags: std.c.O) Error!c_int {
    var buf: PathBuf = undefined;
    const fd = std.c.open(try private_files.at(path, &buf), flags, @as(c_uint, 0o644));
    if (fd < 0) return failed();
    held_locks.forget(fd);
    return fd;
}

pub fn close(fd: c_int) void {
    held_locks.forget(fd);
    _ = sys.close(fd);
}

/// Read at `offset`: the number of bytes, fewer at the end of the file, or
/// -1.
pub fn pread(fd: c_int, buf: *anyopaque, len: usize, offset: anytype) isize {
    while (true) {
        const n = std.c.pread(fd, @ptrCast(buf), len, @intCast(offset));
        if (n >= 0 or !interrupted()) return n;
    }
}

/// Read the start of a file whose bytes other processes may lock and map:
/// false if it is shorter or the read fails.
pub fn readLocked(fd: c_int, buf: []u8) bool {
    return pread(fd, buf.ptr, buf.len, 0) == buf.len;
}

/// Write at `offset`: the number of bytes, or -1.
pub fn pwrite(fd: c_int, buf: *const anyopaque, len: usize, offset: anytype) isize {
    while (true) {
        const n = std.c.pwrite(fd, @ptrCast(buf), len, @intCast(offset));
        if (n >= 0 or !interrupted()) return n;
    }
}

/// Write `bytes` after what was written through `fd`, or at the end of the
/// file if it was opened with `append`. Best effort.
pub fn append(fd: c_int, bytes: []const u8) void {
    _ = sys.write(fd, bytes.ptr, bytes.len);
}

pub fn truncate(fd: c_int, len: u64) Error!void {
    return check(sys.ftruncate(fd, @intCast(len)));
}

/// A file's size without struct stat (opaque under musl's translate-c).
/// Moves the file offset; all I/O on these files is positional.
pub fn fileSize(fd: c_int) ?i64 {
    const size = sys.lseek(fd, 0, sys.SEEK_END);
    return if (size < 0) null else size;
}

pub const SyncKind = enum {
    /// The bytes, and the size if a read needs it.
    data,
    /// The bytes and every attribute.
    full,
};

/// SQLite's VFS for this system.
pub const vfs_name = "unix";

/// What separates the components of a path.
pub const separators = "/";

/// The last separator of a path.
pub fn lastSeparator(path: []const u8) ?usize {
    return std.mem.lastIndexOfAny(u8, path, separators);
}

/// Darwin's fsync neither flushes the drive's write cache nor orders writes;
/// only F_FULLFSYNC does both. The protocol depends on the order in which
/// synced WALs and markers reach the disk, so CWAL sets use it there.
pub const full_fsync = builtin.os.tag.isDarwin();

/// Sync `fd` to stable storage. On Darwin this is F_FULLFSYNC, with fsync
/// as the fallback for a filesystem that does not support it (as SQLite's
/// own full_fsync does).
pub fn sync(fd: c_int, kind: SyncKind) Error!void {
    if (full_fsync) {
        if (sys.fcntl(fd, sys.F_FULLFSYNC, @as(c_int, 0)) == 0) return;
        return check(sys.fsync(fd));
    }
    return check(switch (kind) {
        .data => std.c.fdatasync(fd),
        .full => sys.fsync(fd),
    });
}

/// Whether `path` names something, or why that cannot be told.
pub fn access(path: [*:0]const u8) Error!void {
    var buf: PathBuf = undefined;
    return check(sys.access(try private_files.at(path, &buf), sys.F_OK));
}

pub fn exists(path: [*:0]const u8) bool {
    return if (access(path)) |_| true else |_| false;
}

pub fn rename(from: [*:0]const u8, to: [*:0]const u8) Error!void {
    try private_files.own(from);
    try private_files.own(to);
    var from_buf: PathBuf = undefined;
    var to_buf: PathBuf = undefined;
    return check(sys.rename(try private_files.changing(from, &from_buf), try private_files.changing(to, &to_buf)));
}

pub fn unlink(path: [*:0]const u8) Error!void {
    var buf: PathBuf = undefined;
    return check(sys.unlink(try private_files.changing(path, &buf)));
}

/// Give the file at `from` the second name `to`.
pub fn link(from: [*:0]const u8, to: [*:0]const u8) Error!void {
    try private_files.own(from);
    var from_buf: PathBuf = undefined;
    var to_buf: PathBuf = undefined;
    return check(sys.link(try private_files.changing(from, &from_buf), try private_files.changing(to, &to_buf)));
}

pub fn mkdir(path: [*:0]const u8) Error!void {
    var buf: PathBuf = undefined;
    try check(std.c.mkdir(try private_files.changing(path, &buf), 0o755));
    const owner = Owner.of(path) orelse return;
    const fd = openWith(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }) catch return;
    defer close(fd);
    // The database's user can have put another directory of root in its place.
    if (isNewOfRoot(fd)) owner.give(fd, .directory);
}

/// Whether the directory that `fd` is open on belongs to root and is empty.
fn isNewOfRoot(fd: c_int) bool {
    const uid = if (builtin.os.tag == .linux) linux: {
        var stx: std.os.linux.Statx = undefined;
        if (std.c.statx(fd, "", std.c.AT.EMPTY_PATH, .{ .UID = true }, &stx) != 0) return false;
        break :linux stx.uid;
    } else other: {
        var st: std.c.Stat = undefined;
        if (std.c.fstat(fd, &st) != 0) return false;
        break :other st.uid;
    };
    if (uid != 0) return false;
    const dir: std.Io.Dir = .{ .handle = fd };
    var entries = dir.iterate();
    return (entries.next(std.Io.Threaded.global_single_threaded.io()) catch return false) == null;
}

/// A new directory whose files no other user can read.
pub fn mkdirPrivate(path: [*:0]const u8) Error!void {
    return check(std.c.mkdir(path, 0o700));
}

pub fn rmdir(path: [*:0]const u8) Error!void {
    var buf: PathBuf = undefined;
    return check(sys.rmdir(try private_files.changing(path, &buf)));
}

/// The absolute path of `path` without symbolic links; null if it does not
/// resolve.
pub fn realPath(path: [*:0]const u8, buf: *PathBuf) ?[:0]const u8 {
    const resolved = std.c.realpath(path, buf) orelse return null;
    return std.mem.span(resolved);
}

/// The path of the file `fd` is open on; null where the system cannot tell.
pub fn fdPath(fd: c_int, buf: *PathBuf) ?[:0]const u8 {
    switch (builtin.os.tag) {
        .linux => {
            var link_buf: [32]u8 = undefined;
            const name = std.fmt.bufPrintSentinel(&link_buf, "/proc/self/fd/{d}", .{fd}, 0) catch return null;
            const n = std.c.readlink(name.ptr, buf, buf.len - 1);
            if (n <= 0) return null;
            buf[@intCast(n)] = 0;
            return buf[0..@intCast(n) :0];
        },
        .macos => {
            if (std.c.fcntl(fd, std.c.F.GETPATH, buf) != 0) return null;
            return std.mem.sliceTo(@as([*:0]const u8, @ptrCast(buf)), 0);
        },
        else => return null,
    }
}

/// stat(2) of a path, following symlinks. Zig's libc bindings give struct
/// stat only outside Linux, and statx(2) on Linux.
pub fn fileId(given: [*:0]const u8) Error!FileId {
    var buf: PathBuf = undefined;
    const path = try private_files.at(given, &buf);
    if (builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        try check(std.c.statx(std.c.AT.FDCWD, path, 0, .{ .NLINK = true, .INO = true, .BTIME = true }, &stx));
        const btime = if (stx.mask.BTIME) birthStamp(stx.btime.sec, stx.btime.nsec) else 0;
        return .{ .dev = @as(u64, stx.dev_major) << 32 | stx.dev_minor, .ino = stx.ino, .links = stx.nlink, .btime = btime };
    }
    var st: std.c.Stat = undefined;
    try check(std.c.stat(path, &st));
    const btime = if (@hasDecl(std.c.Stat, "birthtime")) birthStamp(st.birthtime().sec, st.birthtime().nsec) else 0;
    return .{ .dev = @bitCast(@as(i64, st.dev)), .ino = @intCast(st.ino), .links = @intCast(st.nlink), .btime = btime };
}

/// A file time as nanoseconds since the epoch; 0 (unknown) for none.
fn birthStamp(sec: anytype, nsec: anytype) u64 {
    if (sec <= 0) return 0;
    return @as(u64, @intCast(sec)) *% std.time.ns_per_s +% @as(u64, @intCast(nsec));
}

/// When an open file was last written, as `FileId.btime`; null if that
/// fails.
pub fn writtenNs(fd: c_int) ?u64 {
    if (builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        if (std.c.statx(fd, "", std.c.AT.EMPTY_PATH, .{ .MTIME = true }, &stx) != 0) return null;
        return birthStamp(stx.mtime.sec, stx.mtime.nsec);
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstat(fd, &st) != 0) return null;
    return birthStamp(st.mtime().sec, st.mtime().nsec);
}

/// `readStamp`; null if it fails.
pub fn fileStamp(path: [*:0]const u8) ?FileStamp {
    return readStamp(path) catch null;
}

/// stat(2) of a path, following symlinks.
pub fn readStamp(given: [*:0]const u8) Error!FileStamp {
    var buf: PathBuf = undefined;
    const path = try private_files.at(given, &buf);
    if (builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        try check(std.c.statx(std.c.AT.FDCWD, path, 0, .{ .INO = true, .SIZE = true, .MTIME = true, .CTIME = true }, &stx));
        return .{
            .dev = @as(u64, stx.dev_major) << 32 | stx.dev_minor,
            .ino = stx.ino,
            .size = stx.size,
            .mtime_sec = stx.mtime.sec,
            .mtime_nsec = stx.mtime.nsec,
            .ctime_sec = stx.ctime.sec,
            .ctime_nsec = stx.ctime.nsec,
        };
    }
    var st: std.c.Stat = undefined;
    try check(std.c.stat(path, &st));
    const mtime = st.mtime();
    const ctime = st.ctime();
    return .{
        .dev = @bitCast(@as(i64, st.dev)),
        .ino = @intCast(st.ino),
        .size = @intCast(st.size),
        .mtime_sec = @intCast(mtime.sec),
        .mtime_nsec = @intCast(mtime.nsec),
        .ctime_sec = @intCast(ctime.sec),
        .ctime_nsec = @intCast(ctime.nsec),
    };
}

/// Whether the stamp of the closed database file at `path` survives a power
/// loss. SQLite writes a member's file in a checkpoint and syncs it with
/// fsync afterwards, which keeps the size and the modification time too.
pub fn keepStamp(_: [*:0]const u8) bool {
    return true;
}

// ---------------------------------------------------------------------------
// Locks
// ---------------------------------------------------------------------------

pub const Access = enum { shared, exclusive };
pub const Wait = enum { wait, no_wait };

/// Lock the whole file (flock(2)). The lock belongs to the open file, not
/// to the process. `Busy` with `no_wait` when another one holds a
/// conflicting lock. A lock this file already holds is converted. After a
/// failed conversion it may hold none (Linux) or still the old one (Darwin):
/// a caller that needs a lock takes it again.
pub fn lockFile(fd: c_int, kind: Access, wait: Wait) Error!void {
    const op = (if (kind == .exclusive) sys.LOCK_EX else sys.LOCK_SH) | (if (wait == .no_wait) sys.LOCK_NB else 0);
    while (sys.flock(fd, op) != 0) {
        if (!interrupted()) return failed();
    }
}

pub fn unlockFile(fd: c_int) void {
    _ = sys.flock(fd, sys.LOCK_UN);
}

/// Take SQLite's own kind of lock on `byte`, exclusively and without
/// waiting: a POSIX record lock, which belongs to the process.
pub fn tryProcessLock(fd: c_int, byte: i64) bool {
    var fl = std.mem.zeroes(sys.struct_flock);
    fl.l_type = @intCast(sys.F_WRLCK);
    fl.l_whence = sys.SEEK_SET;
    fl.l_start = @intCast(byte);
    fl.l_len = 1;
    while (sys.fcntl(fd, sys.F_SETLK, &fl) != 0) {
        if (!interrupted()) return false;
    }
    return true;
}

/// One-byte open-file-description (OFD) locks, the lock primitive of the
/// multi-writer protocol (`-cwal-lock`, notes/cwal-multiwriter-engine.md).
/// A lock belongs to the open file description, not the process: two
/// handles in one process that open the file separately exclude each other,
/// closing another descriptor of the file releases nothing, and the kernel
/// releases a lock when its last descriptor closes, including at process
/// death. `src/cwal/lock_tests.zig` checks these properties on each platform.
///
/// A byte is never locked twice through one descriptor: a conversion works
/// here but not on Windows (#304), so test builds panic on one
/// (`held_locks`).
pub const ofd = struct {
    // F_OFD_GETLK, F_OFD_SETLK, F_OFD_SETLKW: Linux <bits/fcntl-linux.h>
    // (glibc defines them only with _GNU_SOURCE), Darwin <sys/fcntl.h>.
    const cmd: struct { getlk: c_int, setlk: c_int, setlkw: c_int } = switch (builtin.os.tag) {
        .linux => .{ .getlk = 36, .setlk = 37, .setlkw = 38 },
        else => .{ .getlk = 92, .setlk = 90, .setlkw = 91 },
    };

    fn request(fd: c_int, command: c_int, l_type: c_int, byte: i64, len: i64) bool {
        var fl = std.mem.zeroes(sys.struct_flock);
        fl.l_type = @intCast(l_type);
        fl.l_whence = sys.SEEK_SET;
        fl.l_start = @intCast(byte);
        fl.l_len = @intCast(len);
        while (true) {
            if (sys.fcntl(fd, command, &fl) == 0) return true;
            if (!interrupted()) return false;
        }
    }

    fn lock(fd: c_int, command: c_int, byte: i64, len: i64, kind: Access) bool {
        held_locks.requireFree(fd, byte, len);
        if (!request(fd, command, if (kind == .exclusive) sys.F_WRLCK else sys.F_RDLCK, byte, len)) return false;
        held_locks.set(fd, byte, len, true);
        return true;
    }

    /// Take `byte` without waiting. False if another description holds a
    /// conflicting lock.
    pub fn tryLock(fd: c_int, byte: i64, kind: Access) bool {
        return lock(fd, cmd.setlk, byte, 1, kind);
    }

    /// Take `byte`, waiting for conflicting holders.
    pub fn lockWait(fd: c_int, byte: i64, kind: Access) bool {
        return lock(fd, cmd.setlkw, byte, 1, kind);
    }

    pub fn unlock(fd: c_int, byte: i64) void {
        unlockRange(fd, byte, 1);
    }

    /// `tryLock` of `len` bytes from `byte`: all or none.
    pub fn tryLockRange(fd: c_int, byte: i64, len: i64, kind: Access) bool {
        return lock(fd, cmd.setlk, byte, len, kind);
    }

    pub fn unlockRange(fd: c_int, byte: i64, len: i64) void {
        held_locks.set(fd, byte, len, false);
        _ = request(fd, cmd.setlk, sys.F_UNLCK, byte, len);
    }

    /// Whether another open file description holds any lock on `byte`. It
    /// only queries, so a live holder keeps its lock; this description's own
    /// lock does not count. A failed query counts as held.
    pub fn heldElsewhere(fd: c_int, byte: i64) bool {
        const fl = query(fd, byte, 1) orelse return true;
        return fl.l_type != sys.F_UNLCK;
    }

    /// Whether another description holds a lock on one of `len` bytes from
    /// `byte`. A failed query counts as none.
    pub fn anyHeld(fd: c_int, byte: i64, len: i64) bool {
        const fl = query(fd, byte, len) orelse return false;
        return fl.l_type != sys.F_UNLCK;
    }

    /// The last of `len` bytes from `byte` that another description holds.
    pub fn lastHeld(fd: c_int, byte: i64, len: i64) ?i64 {
        var last: ?i64 = null;
        var from = byte;
        while (from < byte + len) {
            // It names one lock in the range, not the last one.
            const fl = query(fd, from, byte + len - from) orelse break;
            if (fl.l_type == sys.F_UNLCK) break;
            from = @as(i64, @intCast(fl.l_start)) + @as(i64, @intCast(fl.l_len));
            last = from - 1;
        }
        return last;
    }

    fn query(fd: c_int, byte: i64, len: i64) ?sys.struct_flock {
        var fl = std.mem.zeroes(sys.struct_flock);
        fl.l_type = @intCast(sys.F_WRLCK);
        fl.l_whence = sys.SEEK_SET;
        fl.l_start = @intCast(byte);
        fl.l_len = @intCast(len);
        while (true) {
            if (sys.fcntl(fd, cmd.getlk, &fl) == 0) return fl;
            if (!interrupted()) return null;
        }
    }
};

/// The bytes each descriptor holds through `ofd`. Test builds only here;
/// it is what makes the engine keep to what Windows can do.
const held_locks = struct {
    const max_fds = 1024;
    const max_bytes = 128;
    var table: [max_fds][max_bytes / 64]u64 = @splat(@splat(0));

    /// The part of the lock in word `w`; none for a descriptor or a byte
    /// that the table does not cover.
    fn mask(byte: i64, len: i64, w: usize) u64 {
        var bits: u64 = 0;
        var b = byte;
        while (b < byte + len) : (b += 1) {
            if (b >= 0 and @divFloor(b, 64) == w) bits |= @as(u64, 1) << @intCast(@mod(b, 64));
        }
        return bits;
    }

    fn words(fd: c_int) ?*[max_bytes / 64]u64 {
        if (!cwal.hooks or fd < 0 or fd >= max_fds) return null;
        return &table[@intCast(fd)];
    }

    fn requireFree(fd: c_int, byte: i64, len: i64) void {
        const held = words(fd) orelse return;
        for (held, 0..) |*word, w| {
            if (@atomicLoad(u64, word, .seq_cst) & mask(byte, len, w) != 0) {
                std.debug.panic("lock bytes {d}..{d} of descriptor {d}: already held", .{ byte, byte + len, fd });
            }
        }
    }

    fn set(fd: c_int, byte: i64, len: i64, held: bool) void {
        for (words(fd) orelse return, 0..) |*word, w| {
            const bits = mask(byte, len, w);
            if (held) _ = @atomicRmw(u64, word, .Or, bits, .seq_cst) else _ = @atomicRmw(u64, word, .And, ~bits, .seq_cst);
        }
    }

    fn forget(fd: c_int) void {
        for (words(fd) orelse return) |*word| @atomicStore(u64, word, 0, .seq_cst);
    }
};

// ---------------------------------------------------------------------------
// Shared memory
// ---------------------------------------------------------------------------

pub const Mapping = *align(std.heap.page_size_min) anyopaque;

/// Map the first `len` bytes of `fd`, readable and writable and shared with
/// every process that maps the file; null if it fails.
pub fn mapShared(fd: c_int, len: usize) ?Mapping {
    return map(len, .{ .TYPE = .SHARED }, fd);
}

/// Zeroed memory that this process shares with the children it forks.
pub fn mapInherited(len: usize) ?Mapping {
    return map(len, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1);
}

fn map(len: usize, flags: std.c.MAP, fd: c_int) ?Mapping {
    const mapped = std.c.mmap(null, len, .{ .READ = true, .WRITE = true }, flags, fd, 0);
    return if (mapped == std.c.MAP_FAILED) null else @alignCast(mapped);
}

pub fn unmap(mapping: Mapping, len: usize) void {
    _ = std.c.munmap(@ptrCast(mapping), len);
}

/// Write a mapping of `fd` to the disk: msync, which POSIX defines for a
/// shared mapping, then F_FULLFSYNC on Darwin, whose msync does not flush
/// the drive's write cache (`sync`). On Linux, msync with MS_SYNC syncs the
/// file range as fdatasync does.
pub fn syncMapping(mapping: Mapping, len: usize, fd: c_int) Error!void {
    try check(std.c.msync(mapping, len, std.c.MSF.SYNC));
    if (full_fsync) try sync(fd, .full);
}

/// A wait on a shared-memory word that a wake from another process ends:
/// a futex on Linux, a shared ulock on macOS.
pub const has_wait_primitive = builtin.os.tag == .linux or builtin.os.tag == .macos;

/// Darwin's shared compare-and-wait, as `std.Io.Threaded` uses the private
/// variant for its futex. `__ulock_wait2` (64-bit ns timeout) exists from
/// macOS 11.
const darwin_shared_ulock: std.c.UL = .{ .op = .COMPARE_AND_WAIT_SHARED, .NO_ERRNO = true };

/// Wake every waiter on `word`, in any process (Linux futex, macOS shared
/// ulock; nothing elsewhere, where waits poll).
pub fn wakeWord(word: *u32) void {
    switch (builtin.os.tag) {
        .linux => _ = std.os.linux.futex_3arg(word, .{ .cmd = .WAKE, .private = false }, std.math.maxInt(i32)),
        .macos => {
            var flags = darwin_shared_ulock;
            flags.WAKE_ALL = true;
            // NO_ERRNO: a negative errno. ENOENT means nobody waited;
            // EINTR is a spurious failure, so retry it.
            while (std.c.__ulock_wake(flags, word, 0) == -@as(c_int, @backingInt(std.c.E.INTR))) {}
        },
        else => {},
    }
}

/// Sleep while `word` holds `expected`, `timeout_ns` at most (Linux futex,
/// macOS shared ulock; a plain sleep elsewhere). Spurious returns are
/// possible.
pub fn waitWord(word: *u32, expected: u32, timeout_ns: u64) void {
    switch (builtin.os.tag) {
        .linux => {
            const ts: std.os.linux.timespec = .{ .sec = @intCast(timeout_ns / std.time.ns_per_s), .nsec = @intCast(timeout_ns % std.time.ns_per_s) };
            _ = std.os.linux.futex_4arg(word, .{ .cmd = .WAIT, .private = false }, expected, &ts);
        },
        // A zero timeout means forever to the kernel: wait 1 ns instead.
        .macos => _ = std.c.__ulock_wait2(darwin_shared_ulock, word, expected, @max(timeout_ns, 1), 0),
        else => sleepNs(timeout_ns),
    }
}

// ---------------------------------------------------------------------------
// Time and the process
// ---------------------------------------------------------------------------

pub fn sleepUs(us: u64) void {
    _ = sys.usleep(@intCast(us));
}

pub fn sleepNs(ns: u64) void {
    var ts: std.c.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    while (std.c.nanosleep(&ts, &ts) != 0) {
        if (!interrupted()) return;
    }
}

pub fn monotonicNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

/// Seconds since the epoch; 0 if the clock cannot be read.
pub fn unixSeconds() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
    return @intCast(ts.sec);
}

pub fn processId() c_int {
    return sys.getpid();
}

pub fn getenv(name: [*:0]const u8) ?[*:0]const u8 {
    return sys.getenv(name);
}

/// The path of this process's program; null where the system cannot tell.
pub fn exePath(buf: []u8) ?[]const u8 {
    const n = std.c.readlink("/proc/self/exe", buf.ptr, buf.len);
    return if (n > 0) buf[0..@intCast(n)] else null;
}

/// End the process at once: no exit handler runs.
pub fn exit(code: u8) noreturn {
    sys._exit(code);
}

/// End the process as a kill from outside does.
pub fn crash() noreturn {
    _ = sys.kill(sys.getpid(), sys.SIGKILL);
    while (true) _ = sys.pause();
}
