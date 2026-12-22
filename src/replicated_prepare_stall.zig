//! What a retry of `replicated_prepare_process_tests.zig` that does not get
//! through is waiting for (#517): the error, the engine line it came from,
//! and who holds what. Printed once well before the test's limit and once at
//! the limit. Only that test imports this.

const std = @import("std");
const builtin = @import("builtin");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const test_child = @import("test_child.zig");

const c = std.c;
const print = std.debug.print;

/// When a retry is first reported.
const first_ms = 20_000;

/// One operation that is tried until it succeeds or the test's limit ends it.
pub const Retry = struct {
    /// The set it runs on.
    path: [:0]const u8,
    start: u64,
    limit_ms: u64,
    op: [64]u8 = @splat(0),
    busy: u64 = 0,
    conflict: u64 = 0,
    reported: bool = false,

    /// `op` is printed as it is.
    pub fn init(path: [:0]const u8, now: u64, limit_ms: u64, comptime op: []const u8, args: anytype) Retry {
        var r: Retry = .{ .path = path, .start = now, .limit_ms = limit_ms };
        _ = std.fmt.bufPrint(&r.op, op, args) catch {};
        return r;
    }

    /// An attempt failed with `err`, which is `Busy` or `Conflict`. Whether
    /// the limit has passed. `trace` is the attempt's error return trace.
    pub fn failed(r: *Retry, now: u64, err: anyerror, trace: ?*const std.builtin.StackTrace) bool {
        if (err == error.Busy) r.busy += 1 else r.conflict += 1;
        const over = now > r.start + r.limit_ms;
        if (over or (!r.reported and now >= r.start + first_ms)) {
            r.reported = true;
            r.report(now, err, trace);
        }
        return over;
    }

    fn report(r: *const Retry, now: u64, err: anyerror, trace: ?*const std.builtin.StackTrace) void {
        print("stall: process {d}, {s}: {t} after {d} ms, attempts so far: Busy {d}, Conflict {d}\n", .{ c.getpid(), std.mem.sliceTo(&r.op, 0), err, now - r.start, r.busy, r.conflict });
        if (trace) |t| {
            print("stall: the last attempt's error came from\n", .{});
            std.debug.dumpErrorReturnTrace(t);
        }
        // The files are read in a process of its own: closing a `-shm` here
        // would drop every lock this process has on it (POSIX).
        const ended = if (test_child.spawn(state, .{r.path}, .{})) |started| ended: {
            var child = started;
            break :ended child.wait();
        } else |e| e;
        print("stall: end of report, {any}\n", .{ended});
    }
};

fn state(main: [:0]const u8) void {
    if (!cwal_set.available) return;
    print("stall: set {s}\n", .{main});
    sharedPage(main);
    engineLocks(main);
    if (builtin.os.tag == .linux) processes(main);
    files(main);
}

fn openBeside(main: []const u8, comptime suffix: []const u8, writable: bool) c_int {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}" ++ suffix, .{main}, 0) catch return -1;
    return c.open(path.ptr, .{ .ACCMODE = if (writable) .RDWR else .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
}

fn entry(comptime what: []const u8, i: usize, e: *const cwal.Entry) void {
    if (e.active != 0) print("  " ++ what ++ "[{d}] writes {b} reads {b} op {x} number {d} txn {d}\n", .{ i, e.wmask, e.rmask, e.op, e.num, e.tid });
}

/// The current version of the page every handle shares: windows, fences,
/// commits in flight and prepared holds. Masks have bit 0 for main.
fn sharedPage(main: []const u8) void {
    const fd = openBeside(main, "-cwal-snap", false);
    if (fd < 0) return print("  no shared page\n", .{});
    var page: cwal.SnapPage = undefined;
    var tries: usize = 0;
    while (true) : (tries += 1) {
        if (c.pread(fd, std.mem.asBytes(&page), @sizeOf(cwal.SnapPage), 0) != @sizeOf(cwal.SnapPage)) return print("  short shared page\n", .{});
        var seq: u64 = 0;
        _ = c.pread(fd, std.mem.asBytes(&seq), 8, 0);
        if ((seq == page.seq and seq % 2 == 0) or tries == 1000) break;
    }
    const d = &page.data[page.cur & 1];
    print("  shared page: seq {d} (read {d} times), checkpoints {d} running {d} started, members {b}, next number {d}\n", .{ page.seq, tries + 1, page.ckpt & 0xffffffff, page.ckpt >> 32, page.present, page.ctr });
    print("  windows {b}, fences {b}, holds {b}\n", .{ d.win, d.fence, d.hold_mask });
    for (&d.commit, 0..) |*e, w| entry("commit, slot ", w, e);
    for (&d.fenced, 0..) |*e, m| entry("fenced ", m, e);
    for (&d.holds, 0..) |*h, i| {
        if (h.state != 0) print("  hold[{d}] state {d} writes {b} reads {b} number {d} xid {x}\n", .{ i, h.state, h.wmask, h.rmask, h.num, &h.xid });
    }
    const r = &page.repl;
    print("  replication: commit {d}, waiters {d}, reserved {d}, gated {b}, policy {d}, retention full {d}, synced {d}\n", .{ r.commit_seq, r.waiters, r.reserved, r.gated, r.policy, r.retention_full, r.synced_seq });
}

/// Whoever holds them, this test's processes or not.
fn engineLocks(main: []const u8) void {
    const fd = openBeside(main, "-cwal-lock", true);
    if (fd < 0) return print("  no lock file\n", .{});
    print("  locked bytes of -cwal-lock (0 page, 1.. member reservations, 64.. writer slots):", .{});
    for (0..64 + cwal.max_writers) |byte| {
        if (cwal.ofd.heldElsewhere(fd, @intCast(byte))) print(" {d}", .{byte});
    }
    print("\n", .{});
}

// -- /proc -------------------------------------------------------------------------

fn slurp(path: [:0]const u8, buf: []u8) []const u8 {
    const fd = c.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
    if (fd < 0) return "";
    defer _ = c.close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const n = c.read(fd, buf[len..].ptr, buf.len - len);
        if (n <= 0) break;
        len += @intCast(n);
    }
    return buf[0..len];
}

const Stat = struct { ppid: c.pid_t, state: u8 };

/// Parent and state, from /proc/<pid>/stat.
fn statOf(pid: c.pid_t) ?Stat {
    var path: [64]u8 = undefined;
    var buf: [1024]u8 = undefined;
    const stat = slurp(std.fmt.bufPrintSentinel(&path, "/proc/{d}/stat", .{pid}, 0) catch return null, &buf);
    // The name in parentheses may hold anything.
    const end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, stat[end + 1 ..], ' ');
    const s = it.next() orelse return null;
    return .{ .state = s[0], .ppid = std.fmt.parseInt(c.pid_t, it.next() orelse return null, 10) catch return null };
}

/// The test's process, its children, and every other process that has a file
/// of the test open, each with the locks it has on them. A descriptor's
/// `lock:` line names the kind and the range. A lock taken through a
/// descriptor that a fork copied shows at every process that has it.
fn processes(main: []const u8) void {
    const test_pid = (statOf(c.getppid()) orelse return).ppid;
    var cwd: [std.fs.max_path_bytes]u8 = undefined;
    const n = c.readlink("/proc/self/cwd", &cwd, cwd.len);
    const base = if (std.fs.path.isAbsolute(main)) "" else cwd[0..@intCast(@max(n, 0))];
    const dir_path = std.fs.path.dirname(main) orelse return;
    const dir = c.opendir("/proc") orelse return;
    while (c.readdir(dir)) |e| {
        const pid = std.fmt.parseInt(c.pid_t, nameOf(e), 10) catch continue;
        const s = statOf(pid) orelse continue;
        if (pid == c.getpid()) continue;
        var shown = false;
        if (pid == test_pid or s.ppid == test_pid) showProcess(pid, s, test_pid, &shown);
        var buf: [64]u8 = undefined;
        // Another user's process, or one that ended.
        const fds = c.opendir((std.fmt.bufPrintSentinel(&buf, "/proc/{d}/fd", .{pid}, 0) catch continue).ptr) orelse continue;
        defer _ = c.closedir(fds);
        while (c.readdir(fds)) |fd| {
            const number = std.fmt.parseInt(u32, nameOf(fd), 10) catch continue;
            var target: [std.fs.max_path_bytes]u8 = undefined;
            const len = c.readlink((std.fmt.bufPrintSentinel(&buf, "/proc/{d}/fd/{d}", .{ pid, number }, 0) catch continue).ptr, &target, target.len);
            if (len <= 0) continue;
            var rest: []const u8 = target[0..@intCast(len)];
            if (!std.mem.startsWith(u8, rest, base)) continue;
            rest = std.mem.trimStart(u8, rest[base.len..], "/");
            if (!std.mem.startsWith(u8, rest, std.mem.trimStart(u8, dir_path, "/"))) continue;
            showProcess(pid, s, test_pid, &shown);
            var info: [4096]u8 = undefined;
            var lines = std.mem.tokenizeScalar(u8, slurp(std.fmt.bufPrintSentinel(&buf, "/proc/{d}/fdinfo/{d}", .{ pid, number }, 0) catch continue, &info), '\n');
            while (lines.next()) |line| {
                if (std.mem.startsWith(u8, line, "lock:")) print("    {s} {s}\n", .{ std.fs.path.basename(rest), line["lock:".len..] });
            }
        }
    }
}

fn showProcess(pid: c.pid_t, s: Stat, test_pid: c.pid_t, shown: *bool) void {
    if (shown.*) return;
    shown.* = true;
    var path: [64]u8 = undefined;
    var buf: [64]u8 = undefined;
    const wchan = slurp(std.fmt.bufPrintSentinel(&path, "/proc/{d}/wchan", .{pid}, 0) catch return, &buf);
    const who = if (pid == test_pid) " (the test)" else if (pid == c.getppid()) " (this retry)" else if (s.ppid != test_pid) " (NOT the test's child)" else "";
    print("  process {d}{s}: state {c}, in {s}\n", .{ pid, who, s.state, wchan });
}

fn nameOf(e: *const c.dirent) []const u8 {
    return std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0);
}

// -- The directory -----------------------------------------------------------------

/// Every file of the test with its size, and the wal-index of each member.
fn files(main: []const u8) void {
    const dir_path = std.fs.path.dirname(main) orelse return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = c.opendir((std.fmt.bufPrintSentinel(&buf, "{s}", .{dir_path}, 0) catch return).ptr) orelse return;
    while (c.readdir(dir)) |e| {
        const name = nameOf(e);
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir_path, name }, 0) catch continue;
        const fd = c.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
        if (fd < 0) continue;
        const size = c.lseek(fd, 0, c.SEEK.END);
        if (std.mem.endsWith(u8, name, "-shm")) walIndex(name, fd) else print("  {s}: {d} bytes\n", .{ name, size });
    }
}

fn walIndex(name: []const u8, fd: c_int) void {
    var head: [136]u8 align(8) = undefined;
    if (c.pread(fd, &head, head.len, 0) != head.len) return print("  {s}: short\n", .{name});
    const words: *const [34]u32 = @ptrCast(&head);
    print("  {s}: header copies {s}, change {d}, mxFrame {d}, salts {x}, nBackfill {d}, nBackfillAttempted {d}, read marks {any}\n", .{ name, if (std.mem.eql(u8, head[0..48], head[48..96])) "equal" else "DIFFER", words[2], words[4], head[32..40], words[24], words[32], words[25..30].* });
}
