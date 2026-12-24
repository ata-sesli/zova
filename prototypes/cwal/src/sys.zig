//! The operating system calls the harness makes itself, apart from the
//! engine's. On POSIX systems they are the C library's; on Windows, where
//! only the integrated build runs, they use the engine's own layer
//! (`src/cwal/os_windows.zig`) and what it does not have: standard input and
//! output, and the process's counters.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const cwal_module = @import("cwal");

const windows = builtin.os.tag == .windows;
const os = cwal_module.integrated.os; // Windows only

/// SQLite's VFS for this system.
pub const vfs_name = if (windows) os.vfs_name else "unix";

const k32 = struct {
    const Handle = *anyopaque;
    const FileTime = extern struct {
        low: u32,
        high: u32,

        fn ns(t: FileTime) u64 {
            return (@as(u64, t.high) << 32 | t.low) * 100;
        }
    };
    const IoCounters = extern struct {
        read_ops: u64,
        write_ops: u64,
        other_ops: u64,
        read_bytes: u64,
        write_bytes: u64,
        other_bytes: u64,
    };
    const MemoryCounters = extern struct {
        size: u32 = @sizeOf(MemoryCounters),
        page_faults: u32,
        peak_working_set: usize,
        working_set: usize,
        quota: [4]usize,
        pagefile: usize,
        peak_pagefile: usize,
    };
    const Times = *const fn (Handle, *FileTime, *FileTime, *FileTime, *FileTime) callconv(.winapi) c_int;

    extern "kernel32" fn GetStdHandle(u32) callconv(.winapi) ?Handle;
    extern "kernel32" fn ReadFile(Handle, *anyopaque, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn WriteFile(Handle, *const anyopaque, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) Handle;
    extern "kernel32" fn GetCurrentThread() callconv(.winapi) Handle;
    extern "kernel32" fn GetProcessTimes(Handle, *FileTime, *FileTime, *FileTime, *FileTime) callconv(.winapi) c_int;
    extern "kernel32" fn GetThreadTimes(Handle, *FileTime, *FileTime, *FileTime, *FileTime) callconv(.winapi) c_int;
    extern "kernel32" fn GetProcessIoCounters(Handle, *IoCounters) callconv(.winapi) c_int;
    extern "kernel32" fn GetProcessHandleCount(Handle, *u32) callconv(.winapi) c_int;
    extern "kernel32" fn K32GetProcessMemoryInfo(Handle, *MemoryCounters, u32) callconv(.winapi) c_int;

    /// Kernel and user time.
    fn cpuNs(times: Times, of: Handle) u64 {
        var created: FileTime = undefined;
        var exited: FileTime = undefined;
        var kernel: FileTime = undefined;
        var user: FileTime = undefined;
        return if (times(of, &created, &exited, &kernel, &user) != 0) kernel.ns() + user.ns() else 0;
    }

    fn memory() ?MemoryCounters {
        var m: MemoryCounters = undefined;
        m.size = @sizeOf(MemoryCounters);
        return if (K32GetProcessMemoryInfo(GetCurrentProcess(), &m, m.size) != 0) m else null;
    }
};

/// Write to standard output, in one call and without translating newlines.
pub fn print(text: []const u8) void {
    if (!windows) {
        _ = c.write(1, text.ptr, text.len);
        return;
    }
    var n: u32 = undefined;
    _ = k32.WriteFile(k32.GetStdHandle(@bitCast(@as(i32, -11))) orelse return, text.ptr, @intCast(text.len), &n, null);
}

/// Read from standard input: 0 or less at its end.
pub fn readInput(buf: []u8) isize {
    if (!windows) return c.read(0, buf.ptr, buf.len);
    var n: u32 = undefined;
    // A pipe whose writer closed it fails with ERROR_BROKEN_PIPE.
    if (k32.ReadFile(k32.GetStdHandle(@bitCast(@as(i32, -10))) orelse return -1, buf.ptr, @intCast(buf.len), &n, null) == 0) return -1;
    return n;
}

/// Open a file for reading: negative if it cannot be opened.
pub fn open(path: [*:0]const u8) c_int {
    if (!windows) return c.open(path, c.O_RDONLY);
    return os.open(path, .{}) catch -1;
}

pub fn close(fd: c_int) void {
    if (!windows) {
        _ = c.close(fd);
    } else os.close(fd);
}

pub fn pread(fd: c_int, buf: []u8, offset: u63) isize {
    if (!windows) return c.pread(fd, buf.ptr, buf.len, offset);
    return os.pread(fd, buf.ptr, buf.len, offset);
}

/// Fill `buf` from the start of a file whose bytes other processes lock:
/// Windows refuses an ordinary read of a locked byte.
pub fn readStart(fd: c_int, buf: []u8) bool {
    return if (windows) os.readLocked(fd, buf) else pread(fd, buf, 0) == buf.len;
}

/// The size of the file at `path`; 0 if there is none.
pub fn sizeOf(path: [*:0]const u8) u64 {
    if (!windows) {
        var st: c.struct_stat = undefined;
        return if (c.stat(path, &st) == 0) @intCast(st.st_size) else 0;
    }
    const fd = os.open(path, .{}) catch return 0;
    defer os.close(fd);
    return @intCast(os.fileSize(fd) orelse 0);
}

pub fn sleepUs(us: u64) void {
    if (!windows) {
        _ = c.usleep(@intCast(us));
    } else os.sleepUs(us);
}

/// What joins directory `dir` and a file name: "/", which Windows takes too,
/// except in a \\?\ path, which it does not normalise.
pub fn separator(dir: []const u8) []const u8 {
    return if (windows and std.mem.startsWith(u8, dir, "\\\\?\\")) "\\" else "/";
}

/// End the process as a kill from outside does.
pub fn crash() void {
    if (!windows) {
        _ = c.kill(c.getpid(), 9);
    } else os.crash();
}

pub fn processId() c_int {
    return if (windows) os.processId() else c.getpid();
}

/// The CPU time of this thread.
pub fn threadCpuNs() u64 {
    if (windows) return k32.cpuNs(&k32.GetThreadTimes, k32.GetCurrentThread());
    var ru: c.struct_rusage = undefined;
    _ = c.getrusage(1, &ru); // RUSAGE_THREAD
    return cpuNs(&ru);
}

fn cpuNs(ru: *const c.struct_rusage) u64 {
    return @as(u64, @intCast(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec)) * 1_000_000_000 + @as(u64, @intCast(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec)) * 1000;
}

pub const Usage = struct { cpu_ns: u64 = 0, max_rss_kib: u64 = 0 };

/// This process's CPU time and largest resident set (on Windows, working
/// set).
pub fn usage() Usage {
    if (windows) return .{
        .cpu_ns = k32.cpuNs(&k32.GetProcessTimes, k32.GetCurrentProcess()),
        .max_rss_kib = if (k32.memory()) |m| m.peak_working_set / 1024 else 0,
    };
    var ru: c.struct_rusage = undefined;
    _ = c.getrusage(c.RUSAGE_SELF, &ru);
    return .{ .cpu_ns = cpuNs(&ru), .max_rss_kib = @intCast(if (@hasField(c.struct_rusage, "ru_maxrss")) ru.ru_maxrss else ru.unnamed_0.ru_maxrss) };
}

pub const Io = struct { wchar: u64 = 0, write_bytes: u64 = 0 };

/// The bytes this process wrote, and what of them went to storage. Windows
/// has no count of the second, which stays 0 there.
pub fn io() Io {
    if (windows) {
        var n: k32.IoCounters = undefined;
        return if (k32.GetProcessIoCounters(k32.GetCurrentProcess(), &n) != 0) .{ .wchar = n.write_bytes } else .{};
    }
    var buf: [1024]u8 = undefined;
    const text = readProc("/proc/self/io", &buf);
    var r: Io = .{};
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "wchar: ")) r.wchar = std.fmt.parseInt(u64, line[7..], 10) catch 0;
        if (std.mem.startsWith(u8, line, "write_bytes: ")) r.write_bytes = std.fmt.parseInt(u64, line[13..], 10) catch 0;
    }
    return r;
}

/// The resident set (on Windows, working set).
pub fn rssBytes() u64 {
    if (windows) return if (k32.memory()) |m| m.working_set else 0;
    var buf: [128]u8 = undefined;
    var it = std.mem.tokenizeScalar(u8, readProc("/proc/self/statm", &buf), ' ');
    _ = it.next();
    const pages = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
    return pages * 4096;
}

fn readProc(path: [*:0]const u8, buf: []u8) []const u8 {
    const fd = c.open(path, c.O_RDONLY);
    if (fd < 0) return "";
    defer _ = c.close(fd);
    const n = c.read(fd, buf.ptr, buf.len);
    return if (n > 0) buf[0..@intCast(n)] else "";
}

/// Open file descriptors of this process; on Windows, handles of every kind.
pub fn openFds() u64 {
    if (windows) {
        var n: u32 = undefined;
        return if (k32.GetProcessHandleCount(k32.GetCurrentProcess(), &n) != 0) n else 0;
    }
    const d = c.opendir("/proc/self/fd") orelse return 0;
    defer _ = c.closedir(d);
    var n: u64 = 0;
    while (c.readdir(d)) |e| {
        if (e.*.d_name[0] != '.') n += 1;
    }
    return n -| 1; // the directory stream's own descriptor
}
