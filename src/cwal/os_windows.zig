//! The operating system calls of CWAL and replication on Windows (#304),
//! with the functions of os_posix.zig. notes/cwal-windows.md has the
//! reasons, and tests/windows_cwal_probe.c shows on Windows CI what Windows
//! does where Microsoft does not say.
//!
//! A file is a small integer, -1 for none: a handle has 32 significant bits
//! (`Win32 handles are the same size on 32-bit and 64-bit Windows`), so the
//! integer is the handle itself.
const std = @import("std");
const max_path_bytes = @import("path_limit.zig").max_path_bytes;
const w = std.os.windows;
const cwal = @import("cwal.zig");
const private_files = @import("private_files.zig");
const FileId = cwal.FileId;
const FileStamp = cwal.FileStamp;

/// The failures that callers tell apart; `Io` is every other one.
pub const Error = error{ NotFound, Exists, Busy, NotEmpty, Io };

pub const PathBuf = [max_path_bytes]u8;

const k32 = struct {
    extern "kernel32" fn CreateFileW([*:0]const u16, w.DWORD, w.DWORD, ?*w.SECURITY_ATTRIBUTES, w.DWORD, w.DWORD, ?w.HANDLE) callconv(.winapi) w.HANDLE;
    extern "kernel32" fn CloseHandle(w.HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn ReadFile(w.HANDLE, *anyopaque, w.DWORD, ?*w.DWORD, ?*Overlapped) callconv(.winapi) c_int;
    extern "kernel32" fn WriteFile(w.HANDLE, *const anyopaque, w.DWORD, ?*w.DWORD, ?*Overlapped) callconv(.winapi) c_int;
    extern "kernel32" fn FlushFileBuffers(w.HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn GetFileSizeEx(w.HANDLE, *i64) callconv(.winapi) c_int;
    extern "kernel32" fn SetFileInformationByHandle(w.HANDLE, c_int, *const anyopaque, w.DWORD) callconv(.winapi) c_int;
    extern "kernel32" fn GetFileInformationByHandle(w.HANDLE, *ByHandle) callconv(.winapi) c_int;
    extern "kernel32" fn GetFileInformationByHandleEx(w.HANDLE, c_int, *anyopaque, w.DWORD) callconv(.winapi) c_int;
    extern "kernel32" fn GetFinalPathNameByHandleW(w.HANDLE, [*]u16, w.DWORD, w.DWORD) callconv(.winapi) w.DWORD;
    extern "kernel32" fn GetFullPathNameW([*:0]const u16, w.DWORD, [*]u16, ?*?[*:0]u16) callconv(.winapi) w.DWORD;
    extern "kernel32" fn GetFileAttributesW([*:0]const u16) callconv(.winapi) w.DWORD;
    extern "kernel32" fn CreateHardLinkW([*:0]const u16, [*:0]const u16, ?*w.SECURITY_ATTRIBUTES) callconv(.winapi) c_int;
    extern "kernel32" fn CreateDirectoryW([*:0]const u16, ?*w.SECURITY_ATTRIBUTES) callconv(.winapi) c_int;
    extern "kernel32" fn RemoveDirectoryW([*:0]const u16) callconv(.winapi) c_int;
    extern "kernel32" fn LockFileEx(w.HANDLE, w.DWORD, w.DWORD, w.DWORD, w.DWORD, *Overlapped) callconv(.winapi) c_int;
    extern "kernel32" fn UnlockFileEx(w.HANDLE, w.DWORD, w.DWORD, w.DWORD, *Overlapped) callconv(.winapi) c_int;
    extern "kernel32" fn CreateFileMappingW(w.HANDLE, ?*w.SECURITY_ATTRIBUTES, w.DWORD, w.DWORD, w.DWORD, ?[*:0]const u16) callconv(.winapi) ?w.HANDLE;
    extern "kernel32" fn MapViewOfFile(w.HANDLE, w.DWORD, w.DWORD, w.DWORD, usize) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn UnmapViewOfFile(*const anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn FlushViewOfFile(*const anyopaque, usize) callconv(.winapi) c_int;
    extern "kernel32" fn SwitchToThread() callconv(.winapi) c_int;
    extern "kernel32" fn Sleep(w.DWORD) callconv(.winapi) void;
    extern "kernel32" fn CreateWaitableTimerExW(?*w.SECURITY_ATTRIBUTES, ?[*:0]const u16, w.DWORD, w.DWORD) callconv(.winapi) ?w.HANDLE;
    extern "kernel32" fn SetWaitableTimer(w.HANDLE, *const i64, c_long, ?*const anyopaque, ?*anyopaque, c_int) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForSingleObject(w.HANDLE, w.DWORD) callconv(.winapi) w.DWORD;
    extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) c_int;
    extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) c_int;
    extern "kernel32" fn GetSystemTimeAsFileTime(*FileTime) callconv(.winapi) void;
    extern "kernel32" fn SetLastError(w.DWORD) callconv(.winapi) void;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) w.HANDLE;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) w.DWORD;
    extern "kernel32" fn TerminateProcess(w.HANDLE, c_uint) callconv(.winapi) c_int;
    extern "kernel32" fn GetModuleFileNameW(?w.HANDLE, [*]u16, w.DWORD) callconv(.winapi) w.DWORD;
    extern "kernel32" fn AcquireSRWLockExclusive(*?*anyopaque) callconv(.winapi) void;
    extern "kernel32" fn ReleaseSRWLockExclusive(*?*anyopaque) callconv(.winapi) void;
};

const ntdll = struct {
    extern "ntdll" fn RtlGetLastNtStatus() callconv(.winapi) u32;
};

/// What a process held (locks, mapped views) can outlive it, by about a
/// millisecond where it was measured; nothing documents a limit. This is how
/// long a caller repeats what such a remnant refused (4.4, 3.7).
pub const remnant_ms: u64 = 1000;

const Overlapped = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: u32,
    offset_high: u32,
    event: ?w.HANDLE = null,

    fn at(offset: u64) Overlapped {
        return .{ .offset = @truncate(offset), .offset_high = @truncate(offset >> 32) };
    }
};

const FileTime = extern struct {
    low: u32,
    high: u32,

    fn ticks(t: FileTime) i64 {
        return @bitCast(@as(u64, t.high) << 32 | t.low);
    }
};

/// BY_HANDLE_FILE_INFORMATION
const ByHandle = extern struct {
    attributes: u32,
    created: FileTime,
    accessed: FileTime,
    written: FileTime,
    volume: u32,
    size_high: u32,
    size_low: u32,
    links: u32,
    index_high: u32,
    index_low: u32,
};

/// FILE_BASIC_INFO
const BasicInfo = extern struct {
    created: i64,
    accessed: i64,
    written: i64,
    changed: i64,
    attributes: u32,
};

// FILE_INFO_BY_HANDLE_CLASS
const file_basic_info = 0;
const file_end_of_file_info = 6;
const file_disposition_info_ex = 21;
const file_rename_info_ex = 22;

const generic_read: u32 = 0x80000000;
const generic_write: u32 = 0x40000000;
const file_append_data: u32 = 0x4;
const delete_access: u32 = 0x10000;
const synchronize: u32 = 0x100000;
const share_all: u32 = 0x7; // read, write, delete
const attribute_normal: u32 = 0x80;
const attribute_directory: u32 = 0x10;
const attribute_reparse_point: u32 = 0x400;
const flag_backup_semantics: u32 = 0x02000000;
const flag_open_reparse_point: u32 = 0x00200000;

fn handle(fd: c_int) w.HANDLE {
    return @ptrFromInt(@as(usize, @bitCast(@as(isize, fd))));
}

fn failed() Error {
    // Both read the thread's last failure, and neither changes it.
    const status = ntdll.RtlGetLastNtStatus();
    return switch (@backingInt(w.GetLastError())) {
        2, 3 => error.NotFound, // FILE_NOT_FOUND, PATH_NOT_FOUND
        80, 183 => error.Exists, // FILE_EXISTS, ALREADY_EXISTS
        // Another handle: SHARING_VIOLATION, LOCK_VIOLATION,
        // DELETE_PENDING, USER_MAPPED_FILE.
        32, 33, 303, 1224 => error.Busy,
        145 => error.NotEmpty, // DIR_NOT_EMPTY
        // ACCESS_DENIED is also what a file that someone is deleting gives
        // (STATUS_DELETE_PENDING), and a delete of a file that is mapped
        // (STATUS_CANNOT_DELETE).
        5 => if (status == 0xC0000056 or status == 0xC0000121) error.Busy else error.Io,
        else => error.Io,
    };
}

fn check(ok: c_int) Error!void {
    if (ok == 0) return failed();
}

/// A path as the system takes it.
const WidePath = struct {
    /// More than the 260 characters that CWAL supports (6.3 of the note).
    const max = 1024;
    buf: [max:0]u16,

    fn set(p: *WidePath, path: [*:0]const u8) Error![*:0]const u16 {
        var buf: PathBuf = undefined;
        const bytes = std.mem.span(try private_files.at(path, &buf));
        // No path has more UTF-16 units than bytes.
        if (bytes.len > max) return error.Io;
        const n = std.unicode.wtf8ToWtf16Le(&p.buf, bytes) catch return error.Io;
        p.buf[n] = 0;
        return p.buf[0..n :0].ptr;
    }

    /// The absolute form, for a rename's target.
    fn setFull(p: *WidePath, path: [*:0]const u8) Error![]const u16 {
        var given: WidePath = undefined;
        const n = k32.GetFullPathNameW(try given.set(path), max, &p.buf, null);
        if (n == 0) return failed();
        if (n >= max) return error.Io;
        return p.buf[0..n];
    }
};

/// The path in `wide` without the `\\?\` that the system puts before it.
fn narrow(wide: []const u16, buf: *PathBuf) ?[:0]const u8 {
    const unc = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\UNC\\");
    const dos = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\");
    var out: usize = 0;
    var rest = wide;
    if (std.mem.startsWith(u16, wide, unc)) {
        buf[0..2].* = "\\\\".*;
        out = 2;
        rest = wide[unc.len..];
    } else if (std.mem.startsWith(u16, wide, dos)) {
        rest = wide[dos.len..];
    }
    // One unit is at most three bytes.
    if (out + rest.len * 3 >= buf.len) return null;
    out += std.unicode.wtf16LeToWtf8(buf[out..], rest);
    buf[out] = 0;
    return buf[0..out :0];
}

// ---------------------------------------------------------------------------
// Files
// ---------------------------------------------------------------------------

pub const OpenFlags = struct {
    access: enum { read, write, read_write } = .read,
    /// Create a missing file.
    create: bool = false,
    /// With `create`: `Exists` if there is a file already.
    exclusive: bool = false,
    truncate: bool = false,
    append: bool = false,
    /// Fail on a symbolic link.
    no_follow: bool = false,
};

/// Open a file; a child process does not inherit it. Others may read, write
/// and delete it meanwhile.
pub fn open(path: [*:0]const u8, flags: OpenFlags) Error!c_int {
    if (flags.access != .read and private_files.isDatabase(path)) return error.Io;
    const private = try private_files.Opening.begin(path, flags.access != .read);
    defer private.end();
    const write: u32 = if (flags.append) file_append_data | synchronize else generic_write;
    const wanted = switch (flags.access) {
        .read => generic_read,
        .write => write,
        .read_write => generic_read | write,
    };
    const disposition: u32 = if (flags.create)
        (if (flags.exclusive) 1 else if (flags.truncate) 2 else 4)
    else if (flags.truncate) 5 else 3;
    const fd = try openWith(path, wanted, disposition, if (flags.no_follow) flag_open_reparse_point else 0);
    if (flags.no_follow) {
        var info: ByHandle = undefined;
        if (k32.GetFileInformationByHandle(handle(fd), &info) == 0 or info.attributes & attribute_reparse_point != 0) {
            close(fd);
            return error.Io;
        }
    }
    return fd;
}

/// Open an existing file for reading and writing; null if this process may not
/// write it: no permission, the read-only attribute, or a volume that is
/// read-only. Every other failure is an error, so that nobody takes it for
/// that: `Busy` if another program has the file open and lets nobody write.
pub fn openIfAllowed(path: [*:0]const u8) Error!?c_int {
    if (private_files.isDatabase(path)) return error.Io;
    const private = try private_files.Opening.begin(path, true);
    defer private.end();
    // Not every failure comes from the system.
    k32.SetLastError(0);
    return openWith(path, generic_read | generic_write, 3, 0) catch |err| {
        // ACCESS_DENIED is also what a file that someone is deleting gives.
        if (err != error.Io) return err;
        return switch (@backingInt(w.GetLastError())) {
            5, 19 => null, // ACCESS_DENIED, WRITE_PROTECT
            else => err,
        };
    };
}

/// Open a directory, to sync it (`sync`) or to see that it is one. A sync
/// needs write access.
pub fn openDir(path: [*:0]const u8) Error!c_int {
    const fd = try openWith(path, generic_read | generic_write, 3, flag_backup_semantics);
    if (!isDirectory(fd)) {
        close(fd);
        return error.Io;
    }
    return fd;
}

fn isDirectory(fd: c_int) bool {
    var info: ByHandle = undefined;
    return k32.GetFileInformationByHandle(handle(fd), &info) != 0 and info.attributes & attribute_directory != 0;
}

fn openWith(path: [*:0]const u8, wanted: u32, disposition: u32, flags: u32) Error!c_int {
    var wide: WidePath = undefined;
    const h = k32.CreateFileW(try wide.set(path), wanted, share_all, null, disposition, attribute_normal | flags, null);
    if (h == w.INVALID_HANDLE_VALUE) return failed();
    return @truncate(@as(isize, @bitCast(@intFromPtr(h))));
}

pub fn close(fd: c_int) void {
    held_locks.forget(fd);
    _ = k32.CloseHandle(handle(fd));
}

/// Read at `offset`: the number of bytes, fewer at the end of the file, or
/// -1.
pub fn pread(fd: c_int, buf: *anyopaque, len: usize, offset: anytype) isize {
    var at: Overlapped = .at(@intCast(offset));
    var n: w.DWORD = 0;
    if (k32.ReadFile(handle(fd), buf, clamp(len), &n, &at) == 0) {
        return if (@backingInt(w.GetLastError()) == 38) 0 else -1; // HANDLE_EOF
    }
    return n;
}

/// Read the start of a file whose bytes other processes may lock and map:
/// false if it is shorter or the read fails. Through a view, which locks do
/// not apply to and which shows what other views wrote.
pub fn readLocked(fd: c_int, buf: []u8) bool {
    if ((fileSize(fd) orelse return false) < buf.len) return false;
    const section = k32.CreateFileMappingW(handle(fd), null, 0x2, 0, 0, null) orelse return false; // PAGE_READONLY
    defer _ = k32.CloseHandle(section);
    const view = k32.MapViewOfFile(section, 0x4, 0, 0, buf.len) orelse return false; // FILE_MAP_READ
    defer _ = k32.UnmapViewOfFile(view);
    @memcpy(buf, @as([*]const volatile u8, @ptrCast(view)));
    return true;
}

/// Write at `offset`: the number of bytes, or -1.
pub fn pwrite(fd: c_int, buf: *const anyopaque, len: usize, offset: anytype) isize {
    var at: Overlapped = .at(@intCast(offset));
    var n: w.DWORD = 0;
    if (k32.WriteFile(handle(fd), buf, clamp(len), &n, &at) == 0) return -1;
    return n;
}

/// What one call can take; a caller sees the rest as a short transfer.
fn clamp(len: usize) w.DWORD {
    return @intCast(@min(len, 1 << 30));
}

/// Write `bytes` after what was written through `fd`, or at the end of the
/// file if it was opened with `append`. Best effort.
pub fn append(fd: c_int, bytes: []const u8) void {
    var n: w.DWORD = 0;
    _ = k32.WriteFile(handle(fd), bytes.ptr, clamp(bytes.len), &n, null);
}

/// `Busy` while a view of the file is mapped.
pub fn truncate(fd: c_int, len: u64) Error!void {
    const end: i64 = @intCast(len);
    return check(k32.SetFileInformationByHandle(handle(fd), file_end_of_file_info, &end, @sizeOf(i64)));
}

pub fn fileSize(fd: c_int) ?i64 {
    var size: i64 = undefined;
    return if (k32.GetFileSizeEx(handle(fd), &size) == 0) null else size;
}

/// SQLite's VFS for this system.
pub const vfs_name = "win32";

/// What separates the components of a path.
pub const separators = "\\/";

/// The last separator of a path.
pub fn lastSeparator(path: []const u8) ?usize {
    return std.mem.lastIndexOfAny(u8, path, separators);
}

/// FlushFileBuffers reaches the disk, so SQLite needs no setting for it.
pub const full_fsync = false;

pub const SyncKind = enum {
    /// The bytes, and the size if a read needs it.
    data,
    /// The bytes and every attribute.
    full,
};

/// Sync `fd`, opened for writing, to stable storage. There is one kind.
pub fn sync(fd: c_int, _: SyncKind) Error!void {
    return check(k32.FlushFileBuffers(handle(fd)));
}

/// Whether `path` names something, or why that cannot be told.
pub fn access(path: [*:0]const u8) Error!void {
    var wide: WidePath = undefined;
    if (k32.GetFileAttributesW(try wide.set(path)) == std.math.maxInt(u32)) return failed();
}

pub fn exists(path: [*:0]const u8) bool {
    return if (access(path)) |_| true else |_| false;
}

/// Open what `path` itself names, a link too, to rename or delete it.
fn openEntry(path: [*:0]const u8, access_mask: u32, flags: u32) Error!c_int {
    return openWith(path, delete_access | synchronize | access_mask, 3, flag_open_reparse_point | flags);
}

/// How long a rename or a delete is repeated while another handle refuses
/// it. A program that scans or copies files opens them for a moment, and a
/// process that was just killed can still have some open. The busy timeout
/// does not apply: a caller without one must not fail for such a moment.
const entry_retry_ms = 1000;

/// `change(args)`, repeated while it is `Busy`, at most `entry_retry_ms`.
fn whileBusy(comptime change: anytype, args: anytype) Error!void {
    const deadline = monotonicNs() + entry_retry_ms * std.time.ns_per_ms;
    while (true) {
        return @call(.auto, change, args) catch |err| {
            if (err != error.Busy or monotonicNs() >= deadline) return err;
            sleepUs(1000);
            continue;
        };
    }
}

/// Rename with POSIX semantics (Windows 10 1607): handles that have the
/// replaced file open keep it. `Busy` if one of them was opened without
/// FILE_SHARE_DELETE, as SQLite does, or if `from` is open that way, and
/// stays so for a second.
///
/// The renamed file is flushed: Windows stores a file's metadata, its name
/// too, when the file is flushed, and documents nothing about a flushed
/// directory (5.3 of notes/cwal-windows.md).
pub fn rename(from: [*:0]const u8, to: [*:0]const u8) Error!void {
    if (private_files.isDatabase(from) or private_files.isDatabase(to)) return error.Io;
    try private_files.own(from);
    try private_files.own(to);
    return whileBusy(renameOnce, .{ from, to });
}

fn renameOnce(from: [*:0]const u8, to: [*:0]const u8) Error!void {
    var target: WidePath = undefined;
    const name = try target.setFull(to);
    // FILE_RENAME_INFO with the name after it.
    const Info = extern struct {
        flags: u32,
        root: ?w.HANDLE,
        name_bytes: u32,
        name: [WidePath.max + 1]u16,
    };
    var info: Info = undefined;
    info.flags = 0x1 | 0x2; // REPLACE_IF_EXISTS, POSIX_SEMANTICS
    info.root = null;
    info.name_bytes = @intCast(name.len * 2);
    @memcpy(info.name[0..name.len], name);
    info.name[name.len] = 0;
    const fd = try openEntry(from, generic_write, flag_backup_semantics);
    defer close(fd);
    const len = @offsetOf(Info, "name") + (name.len + 1) * 2;
    if (k32.SetFileInformationByHandle(handle(fd), file_rename_info_ex, &info, @intCast(@max(len, 24))) == 0) {
        const err = failed();
        // A directory with an open file in it: ACCESS_DENIED, although this
        // handle may rename it.
        const denied = @backingInt(w.GetLastError()) == 5;
        return if (denied and isDirectory(fd)) error.Busy else err;
    }
    // Not `Busy`: the file has its new name.
    if (k32.FlushFileBuffers(handle(fd)) == 0) return error.Io;
}

/// Delete a file with POSIX semantics: its name is gone on return, and
/// handles that have it open keep it. `Busy` if one of them was opened
/// without FILE_SHARE_DELETE, or while a view of the file is mapped, and
/// stays so for a second.
pub fn unlink(path: [*:0]const u8) Error!void {
    if (private_files.isDatabase(path)) return error.Io;
    return whileBusy(unlinkOnce, .{path});
}

fn unlinkOnce(path: [*:0]const u8) Error!void {
    const fd = try openEntry(path, 0, 0);
    defer close(fd);
    const flags: u32 = 0x1 | 0x2; // DELETE, POSIX_SEMANTICS
    return check(k32.SetFileInformationByHandle(handle(fd), file_disposition_info_ex, &flags, @sizeOf(u32)));
}

/// Give the file at `from` the second name `to`.
pub fn link(from: [*:0]const u8, to: [*:0]const u8) Error!void {
    if (private_files.isDatabase(from) or private_files.isDatabase(to)) return error.Io;
    try private_files.own(from);
    var wide_from: WidePath = undefined;
    var wide_to: WidePath = undefined;
    return check(k32.CreateHardLinkW(try wide_to.set(to), try wide_from.set(from), null));
}

pub fn mkdir(path: [*:0]const u8) Error!void {
    var wide: WidePath = undefined;
    return check(k32.CreateDirectoryW(try wide.set(path), null));
}

/// Who can read the files in the new directory follows from the one it is in.
pub fn mkdirPrivate(path: [*:0]const u8) Error!void {
    return mkdir(path);
}

pub fn rmdir(path: [*:0]const u8) Error!void {
    return whileBusy(rmdirOnce, .{path});
}

fn rmdirOnce(path: [*:0]const u8) Error!void {
    var wide: WidePath = undefined;
    return check(k32.RemoveDirectoryW(try wide.set(path)));
}

/// Open `path` only to ask about it, whoever has it open.
fn openQuery(path: [*:0]const u8) Error!c_int {
    return openWith(path, 0, 3, flag_backup_semantics);
}

/// The absolute path of `path` without links and junctions; null if it does
/// not resolve.
pub fn realPath(path: [*:0]const u8, buf: *PathBuf) ?[:0]const u8 {
    const fd = openQuery(path) catch return null;
    defer close(fd);
    return fdPath(fd, buf);
}

/// `realPath`, or for a file that does not exist its directory's and the
/// last component: one name for a file, whatever junction, symbolic link,
/// short name or letter case `path` has.
pub fn resolveName(path: [:0]const u8, buf: *PathBuf) ?[:0]const u8 {
    if (realPath(path, buf)) |name| return name;
    const base = if (lastSeparator(path)) |i| i + 1 else 0;
    var dir_buf: PathBuf = undefined;
    // With its separator: `C:` alone is the drive's current directory.
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{if (base == 0) "." else path[0..base]}, 0) catch return null;
    var real: PathBuf = undefined;
    const name = realPath(dir, &real) orelse return null;
    const sep = if (std.mem.endsWith(u8, name, "\\")) "" else "\\";
    return std.fmt.bufPrintSentinel(buf, "{s}{s}{s}", .{ name, sep, path[base..] }, 0) catch null;
}

/// The path of the file `fd` is open on; null where the system cannot tell.
pub fn fdPath(fd: c_int, buf: *PathBuf) ?[:0]const u8 {
    var wide: [WidePath.max]u16 = undefined;
    const n = k32.GetFinalPathNameByHandleW(handle(fd), &wide, wide.len, 0);
    if (n == 0 or n >= wide.len) return null;
    return narrow(wide[0..n], buf);
}

/// Volume serial number, file index and creation time of a path, following
/// links. The index comes back after 65,535 reuses of a file record
/// (notes/cwal-windows.md, 5.2).
pub fn fileId(path: [*:0]const u8) Error!FileId {
    const fd = try openQuery(path);
    defer close(fd);
    var info: ByHandle = undefined;
    try check(k32.GetFileInformationByHandle(handle(fd), &info));
    return .{
        .dev = info.volume,
        .ino = @as(u64, info.index_high) << 32 | info.index_low,
        .links = info.links,
        .btime = sinceEpoch(info.created),
    };
}

/// A file time as nanoseconds since the epoch; 0 (unknown) for none.
fn sinceEpoch(time: FileTime) u64 {
    const since = time.ticks() - epoch_ticks;
    return if (since <= 0) 0 else @as(u64, @intCast(since)) *% ns_per_tick;
}

/// When an open file was last written, as `FileId.btime`; null if that
/// fails.
pub fn writtenNs(fd: c_int) ?u64 {
    var info: ByHandle = undefined;
    return if (k32.GetFileInformationByHandle(handle(fd), &info) == 0) null else sinceEpoch(info.written);
}

/// 1970 in the system's file times, which count 100 ns from 1601.
const epoch_ticks: i64 = 116444736000000000;
const ticks_per_s = 10_000_000;
const ns_per_tick = 100;

/// null if the path cannot be asked about.
pub fn fileStamp(path: [*:0]const u8) ?FileStamp {
    return stampOnce(path) catch null;
}

/// The stamp of the file at `path`, asked again for up to `entry_retry_ms`
/// while the answer is neither that nor that there is no file: a program that
/// deletes files or checks who opens them can refuse for a moment.
pub fn readStamp(path: [*:0]const u8) Error!FileStamp {
    const deadline = monotonicNs() + entry_retry_ms * std.time.ns_per_ms;
    while (true) {
        return stampOnce(path) catch |err| {
            if (err == error.NotFound or monotonicNs() >= deadline) return err;
            sleepUs(1000);
            continue;
        };
    }
}

/// The times move once per clock tick, up to 15.6 ms.
fn stampOnce(path: [*:0]const u8) Error!FileStamp {
    const fd = try openQuery(path);
    defer close(fd);
    var info: ByHandle = undefined;
    try check(k32.GetFileInformationByHandle(handle(fd), &info));
    var basic: BasicInfo = undefined;
    try check(k32.GetFileInformationByHandleEx(handle(fd), file_basic_info, &basic, @sizeOf(BasicInfo)));
    const written = basic.written - epoch_ticks;
    const changed = basic.changed - epoch_ticks;
    return .{
        .dev = info.volume,
        .ino = @as(u64, info.index_high) << 32 | info.index_low,
        .size = @as(u64, info.size_high) << 32 | info.size_low,
        .mtime_sec = @divFloor(written, ticks_per_s),
        .mtime_nsec = @intCast(@mod(written, ticks_per_s) * ns_per_tick),
        .ctime_sec = @divFloor(changed, ticks_per_s),
        .ctime_nsec = @intCast(@mod(changed, ticks_per_s) * ns_per_tick),
    };
}

/// Whether the stamp of the closed database file at `path` survives a power
/// loss. Windows may set the time of the last write as late as the close, so
/// SQLite's sync came before that, and the file is synced again.
pub fn keepStamp(path: [*:0]const u8) bool {
    const fd = open(path, .{ .access = .read_write }) catch return false;
    defer close(fd);
    return if (sync(fd, .full)) |_| true else |_| false;
}

// ---------------------------------------------------------------------------
// Locks
// ---------------------------------------------------------------------------

pub const Access = enum { shared, exclusive };
pub const Wait = enum { wait, no_wait };

fn lockByte(fd: c_int, byte: i64, kind: Access, wait: Wait) Error!void {
    const flags = @as(u32, if (kind == .exclusive) 0x2 else 0) | @as(u32, if (wait == .no_wait) 0x1 else 0);
    var at: Overlapped = .at(@intCast(byte));
    return check(k32.LockFileEx(handle(fd), flags, 0, 1, 0, &at));
}

fn unlockByte(fd: c_int, byte: i64) void {
    var at: Overlapped = .at(@intCast(byte));
    _ = k32.UnlockFileEx(handle(fd), 0, 1, 0, &at);
}

/// The byte that stands for the whole file. It is past the content: a lock
/// keeps other handles from reading and writing its range.
const whole_file_byte = 0x40000000;

/// Lock the whole file. The lock belongs to the handle, not to the process.
/// `Busy` with `no_wait` when another one holds a conflicting lock. A lock
/// this file already holds is converted by unlocking first: a failed
/// conversion leaves none, as on Linux (see os_posix.lockFile).
pub fn lockFile(fd: c_int, kind: Access, wait: Wait) Error!void {
    unlockFile(fd);
    return lockByte(fd, whole_file_byte, kind, wait);
}

pub fn unlockFile(fd: c_int) void {
    unlockByte(fd, whole_file_byte);
}

/// Take SQLite's own kind of lock on `byte`, exclusively and without
/// waiting. Here it belongs to the handle.
pub fn tryProcessLock(fd: c_int, byte: i64) bool {
    return if (lockByte(fd, byte, .exclusive, .no_wait)) |_| true else |_| false;
}

/// One-byte locks, the lock primitive of the multi-writer protocol
/// (`-cwal-lock`, notes/cwal-multiwriter-engine.md). A lock belongs to the
/// handle, and the system releases it when the handle closes; after a
/// process dies that can take a moment. `src/cwal/lock_tests.zig` checks
/// these properties.
///
/// A byte is never locked twice through one handle: a second lock would
/// stack, not convert, so `held_locks` refuses it.
pub const ofd = struct {
    /// Take `byte` without waiting. False if another handle holds a
    /// conflicting lock.
    pub fn tryLock(fd: c_int, byte: i64, kind: Access) bool {
        // `heldElsewhere` in another handle takes the byte for a moment.
        var tries: u32 = if (kind == .exclusive) 4 else 1;
        while (true) {
            if (lock(fd, byte, kind, .no_wait)) return true;
            tries -= 1;
            if (tries == 0) return false;
            _ = k32.SwitchToThread();
        }
    }

    /// Take `byte`, waiting for conflicting holders.
    pub fn lockWait(fd: c_int, byte: i64, kind: Access) bool {
        return lock(fd, byte, kind, .wait);
    }

    fn lock(fd: c_int, byte: i64, kind: Access, wait: Wait) bool {
        if (!held_locks.reserve(fd, byte)) return false;
        lockByte(fd, byte, kind, wait) catch return false;
        held_locks.set(fd, byte, true);
        return true;
    }

    pub fn unlock(fd: c_int, byte: i64) void {
        held_locks.set(fd, byte, false);
        unlockByte(fd, byte);
    }

    /// `tryLock` of `len` bytes from `byte`: all or none. Byte by byte,
    /// because an unlock must name the range of its lock: two tries over
    /// ranges that overlap can both fail.
    pub fn tryLockRange(fd: c_int, byte: i64, len: i64, kind: Access) bool {
        var b = byte;
        while (b < byte + len) : (b += 1) {
            if (tryLock(fd, b, kind)) continue;
            unlockRange(fd, byte, b - byte);
            return false;
        }
        return true;
    }

    pub fn unlockRange(fd: c_int, byte: i64, len: i64) void {
        var b = byte;
        while (b < byte + len) : (b += 1) unlock(fd, b);
    }

    /// Whether another handle holds `byte` exclusively; this handle's own
    /// lock does not count. There is no query, so a shared try asks: it
    /// fails against an exclusive holder and disturbs none, and two askers
    /// do not see each other. A failed try counts as held.
    pub fn heldElsewhere(fd: c_int, byte: i64) bool {
        // A shared lock would stack on this handle's own one, and nobody
        // else can hold the byte exclusively beside it.
        if (held_locks.has(fd, byte)) return false;
        lockByte(fd, byte, .shared, .no_wait) catch return true;
        unlockByte(fd, byte);
        return false;
    }

    /// Whether another handle holds one of `len` bytes from `byte`, of which
    /// this handle holds none; asked as in `heldElsewhere`.
    pub fn anyHeld(fd: c_int, byte: i64, len: i64) bool {
        var at: Overlapped = .at(@intCast(byte));
        check(k32.LockFileEx(handle(fd), 0x1, 0, @intCast(len), 0, &at)) catch return true;
        at = .at(@intCast(byte));
        _ = k32.UnlockFileEx(handle(fd), 0, @intCast(len), 0, &at);
        return false;
    }

    /// The last of `len` bytes from `byte` that another handle holds.
    pub fn lastHeld(fd: c_int, byte: i64, len: i64) ?i64 {
        if (!anyHeld(fd, byte, len)) return null;
        var b = byte + len;
        while (b > byte) {
            b -= 1;
            if (heldElsewhere(fd, b)) return b;
        }
        return null;
    }
};

/// The bytes each handle holds through `ofd`.
const held_locks = struct {
    /// Bytes 0 to 255: the last one in use is 128, the dead-man switch of a
    /// `-shm`. The queue's bytes of `-cwal-lock` follow, and are not kept.
    const Bits = u256;
    const Held = struct { fd: c_int, bits: Bits };
    const gpa = std.heap.c_allocator;
    var entries: std.ArrayList(Held) = .empty;
    var srw: ?*anyopaque = null;

    fn bit(byte: i64) Bits {
        if (byte >= @bitSizeOf(Bits)) return 0;
        return @as(Bits, 1) << @intCast(byte);
    }

    fn find(fd: c_int) ?*Held {
        for (entries.items) |*e| if (e.fd == fd) return e;
        return null;
    }

    /// Make room for a lock of `byte`. False without memory; a byte the
    /// handle holds already is a defect of the caller.
    fn reserve(fd: c_int, byte: i64) bool {
        k32.AcquireSRWLockExclusive(&srw);
        defer k32.ReleaseSRWLockExclusive(&srw);
        if (find(fd)) |e| {
            if (e.bits & bit(byte) != 0) std.debug.panic("lock byte {d} of handle {d}: already held", .{ byte, fd });
            return true;
        }
        entries.append(gpa, .{ .fd = fd, .bits = 0 }) catch return false;
        return true;
    }

    fn set(fd: c_int, byte: i64, held: bool) void {
        k32.AcquireSRWLockExclusive(&srw);
        defer k32.ReleaseSRWLockExclusive(&srw);
        const e = find(fd) orelse return;
        if (held) e.bits |= bit(byte) else e.bits &= ~bit(byte);
    }

    fn has(fd: c_int, byte: i64) bool {
        k32.AcquireSRWLockExclusive(&srw);
        defer k32.ReleaseSRWLockExclusive(&srw);
        const e = find(fd) orelse return false;
        return e.bits & bit(byte) != 0;
    }

    fn forget(fd: c_int) void {
        k32.AcquireSRWLockExclusive(&srw);
        defer k32.ReleaseSRWLockExclusive(&srw);
        const e = find(fd) orelse return;
        e.* = entries.items[entries.items.len - 1];
        entries.items.len -= 1;
    }
};

// ---------------------------------------------------------------------------
// Shared memory
// ---------------------------------------------------------------------------

pub const Mapping = *align(std.heap.page_size_min) anyopaque;

/// Map the first `len` bytes of `fd`, readable and writable and shared with
/// every process that maps the file; null if it fails. The file has `len`
/// bytes already: a mapping would grow it, with bytes nobody defines.
pub fn mapShared(fd: c_int, len: usize) ?Mapping {
    const size = fileSize(fd) orelse return null;
    if (size < len) return null;
    const section = k32.CreateFileMappingW(handle(fd), null, 0x4, 0, 0, null) orelse return null; // PAGE_READWRITE
    // The view keeps the section.
    defer _ = k32.CloseHandle(section);
    return @alignCast(k32.MapViewOfFile(section, 0x2 | 0x4, 0, 0, len) orelse return null); // FILE_MAP_WRITE, _READ
}

pub fn unmap(mapping: Mapping, _: usize) void {
    _ = k32.UnmapViewOfFile(mapping);
}

/// Write a mapping of `fd` to the disk. FlushViewOfFile alone does not wait
/// for the disk.
pub fn syncMapping(mapping: Mapping, len: usize, fd: c_int) Error!void {
    try check(k32.FlushViewOfFile(mapping, len));
    try sync(fd, .full);
}

/// WaitOnAddress ends only for a wake of its own process, so waits poll.
pub const has_wait_primitive = false;

pub fn wakeWord(_: *u32) void {}

/// Sleep, `timeout_ns` at most.
pub fn waitWord(word: *u32, expected: u32, timeout_ns: u64) void {
    if (@atomicLoad(u32, word, .seq_cst) == expected) sleepNs(timeout_ns);
}

// ---------------------------------------------------------------------------
// Time and the process
// ---------------------------------------------------------------------------

pub fn sleepUs(us: u64) void {
    sleepNs(us *| std.time.ns_per_us);
}

/// A high-resolution timer waits about 0.5 ms at least; an ordinary one, on
/// Windows before 1803, a clock tick.
pub fn sleepNs(ns: u64) void {
    if (ns == 0) {
        _ = k32.SwitchToThread();
        return;
    }
    const all_access = 0x1F0003;
    const high_resolution = 0x2;
    const timer = k32.CreateWaitableTimerExW(null, null, high_resolution, all_access) orelse
        k32.CreateWaitableTimerExW(null, null, 0, all_access) orelse
        return k32.Sleep(@intCast(@min(ns / std.time.ns_per_ms + 1, std.math.maxInt(u32) - 1)));
    defer _ = k32.CloseHandle(timer);
    // Negative: from now on.
    const due = -@as(i64, @intCast(@max(1, @min(ns, std.math.maxInt(i64)) / ns_per_tick)));
    if (k32.SetWaitableTimer(timer, &due, 0, null, null, 0) != 0) _ = k32.WaitForSingleObject(timer, std.math.maxInt(u32));
}

pub fn monotonicNs() u64 {
    var frequency: i64 = undefined;
    var count: i64 = undefined;
    _ = k32.QueryPerformanceFrequency(&frequency);
    _ = k32.QueryPerformanceCounter(&count);
    return @intCast(@divFloor(@as(i128, count) * std.time.ns_per_s, frequency));
}

/// Seconds since 1970.
pub fn unixSeconds() i64 {
    var now: FileTime = undefined;
    k32.GetSystemTimeAsFileTime(&now);
    return @divFloor(now.ticks() - epoch_ticks, ticks_per_s);
}

pub fn processId() c_int {
    return @bitCast(k32.GetCurrentProcessId());
}

pub fn getenv(name: [*:0]const u8) ?[*:0]const u8 {
    return std.c.getenv(name);
}

/// The path of this process's program; null where the system cannot tell.
pub fn exePath(buf: []u8) ?[]const u8 {
    var wide: [WidePath.max]u16 = undefined;
    const n = k32.GetModuleFileNameW(null, &wide, wide.len);
    if (n == 0 or n == wide.len or @as(usize, n) * 3 > buf.len) return null;
    return buf[0..std.unicode.wtf16LeToWtf8(buf, wide[0..n])];
}

/// End the process at once: no exit handler runs.
pub fn exit(code: u8) noreturn {
    _ = k32.TerminateProcess(k32.GetCurrentProcess(), code);
    unreachable;
}

/// The exit code of a process that ended in `crash`. Windows has no signals,
/// so the code says it.
pub const crash_code = 0xC0DE;

/// End the process as a kill from outside does.
pub fn crash() noreturn {
    _ = k32.TerminateProcess(k32.GetCurrentProcess(), crash_code);
    unreachable;
}
