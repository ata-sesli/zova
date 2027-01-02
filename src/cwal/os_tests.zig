//! What CWAL and replication expect of their OS layer (`cwal.os`, #304), on
//! every platform. lock_tests.zig has the byte locks.
const std = @import("std");
const builtin = @import("builtin");
const cwal = @import("cwal.zig");
const os = cwal.os;
const testing = std.testing;
const windows = builtin.os.tag == .windows;

const Dir = struct {
    tmp: std.testing.TmpDir,
    buffers: [4][256:0]u8 = undefined,
    used: usize = 0,

    fn init() Dir {
        return .{ .tmp = testing.tmpDir(.{}) };
    }

    /// The path of `name`; four live at a time.
    fn path(d: *Dir, name: []const u8) [:0]const u8 {
        const buffer = &d.buffers[d.used % d.buffers.len];
        d.used += 1;
        return std.fmt.bufPrintSentinel(buffer, ".zig-cache/tmp/{s}/{s}", .{ &d.tmp.sub_path, name }, 0) catch unreachable;
    }

    fn deinit(d: *Dir) void {
        d.tmp.cleanup();
    }
};

fn create(path: [:0]const u8, bytes: []const u8) !void {
    const fd = try os.open(path, .{ .access = .write, .create = true, .truncate = true });
    defer os.close(fd);
    try testing.expectEqual(@as(isize, @intCast(bytes.len)), os.pwrite(fd, bytes.ptr, bytes.len, 0));
}

fn expectContent(fd: c_int, expected: []const u8) !void {
    var buf: [64]u8 = undefined;
    const n = os.pread(fd, &buf, buf.len, 0);
    try testing.expect(n >= 0);
    try testing.expectEqualStrings(expected, buf[0..@intCast(n)]);
}

fn expectFile(path: [:0]const u8, expected: []const u8) !void {
    const fd = try os.open(path, .{});
    defer os.close(fd);
    try expectContent(fd, expected);
}

test "os: open creates, refuses and truncates as asked" {
    var d: Dir = .init();
    defer d.deinit();
    const f = d.path("f");
    try testing.expectError(error.NotFound, os.open(f, .{}));
    try testing.expectError(error.NotFound, os.open(d.path("none/f"), .{ .access = .write, .create = true }));
    try testing.expectError(error.NotFound, os.access(f));
    try create(f, "one");
    try testing.expect(os.exists(f));
    try testing.expectError(error.Exists, os.open(f, .{ .access = .write, .create = true, .exclusive = true }));
    // Creating without `exclusive` opens the file as it is.
    os.close(try os.open(f, .{ .access = .read_write, .create = true }));
    try expectFile(f, "one");
    const log = try os.open(f, .{ .access = .write, .append = true });
    os.append(log, " two");
    os.append(log, " three");
    os.close(log);
    try expectFile(f, "one two three");
    os.close(try os.open(f, .{ .access = .write, .truncate = true }));
    try expectFile(f, "");
    // A name outside ASCII.
    const other = d.path("\u{e9}\u{4e2d}");
    try create(other, "x");
    try expectFile(other, "x");
}

test "os: a file this process may not write is told from one that cannot be opened" {
    var d: Dir = .init();
    defer d.deinit();
    const f = d.path("f");
    try testing.expectError(error.NotFound, os.openIfAllowed(f));
    try create(f, "x");
    const fd = (try os.openIfAllowed(f)).?;
    try testing.expectEqual(@as(isize, 1), os.pwrite(fd, "y", 1, 0));
    os.close(fd);
    if (windows) {
        // Another program has it open and lets nobody write.
        var wide: [256:0]u16 = undefined;
        wide[try std.unicode.utf8ToUtf16Le(&wide, f)] = 0;
        const h = CreateFileW(&wide, 0x80000000, 0x1, null, 3, 0x80, null);
        try testing.expect(h != std.os.windows.INVALID_HANDLE_VALUE);
        try testing.expectError(error.Busy, os.openIfAllowed(f));
        _ = CloseHandle(h);
        try testing.expect(SetFileAttributesW(&wide, 0x1) != 0); // read-only
        defer _ = SetFileAttributesW(&wide, 0x80);
        try testing.expectEqual(@as(?c_int, null), try os.openIfAllowed(f));
    } else {
        // Something is wrong with the file, whoever asks.
        const dir = d.path("dir");
        try os.mkdir(dir);
        try testing.expectError(error.Io, os.openIfAllowed(dir));
        if (std.c.geteuid() == 0) return;
        try testing.expectEqual(@as(c_int, 0), std.c.chmod(f, 0o444));
        try testing.expectEqual(@as(?c_int, null), try os.openIfAllowed(f));
    }
    try expectFile(f, "y");
}

test "os: positional reads and writes, size and truncate" {
    var d: Dir = .init();
    defer d.deinit();
    const fd = try os.open(d.path("f"), .{ .access = .read_write, .create = true });
    defer os.close(fd);
    try testing.expectEqual(@as(?i64, 0), os.fileSize(fd));
    try testing.expectEqual(@as(isize, 3), os.pwrite(fd, "abc", 3, 5));
    try testing.expectEqual(@as(?i64, 8), os.fileSize(fd));
    try expectContent(fd, "\x00\x00\x00\x00\x00abc");
    var buf: [4]u8 = undefined;
    try testing.expectEqual(@as(isize, 2), os.pread(fd, &buf, buf.len, 6));
    try testing.expectEqualStrings("bc", buf[0..2]);
    try testing.expectEqual(@as(isize, 0), os.pread(fd, &buf, buf.len, 8));
    try testing.expectEqual(@as(isize, 0), os.pread(fd, &buf, buf.len, 100));
    try os.sync(fd, .data);
    try os.sync(fd, .full);
    try os.truncate(fd, 6);
    try expectContent(fd, "\x00\x00\x00\x00\x00a");
    try os.truncate(fd, 9);
    try expectContent(fd, "\x00\x00\x00\x00\x00a\x00\x00\x00");
}

test "os: a replaced or deleted file stays with the handles that have it open" {
    var d: Dir = .init();
    defer d.deinit();
    const new = d.path("new");
    const final = d.path("final");
    try create(final, "old");
    try create(new, "new");
    const reader = try os.open(final, .{});
    defer os.close(reader);
    try os.rename(new, final);
    try testing.expect(!os.exists(new));
    try expectFile(final, "new");
    try expectContent(reader, "old");

    const second = try os.open(final, .{});
    defer os.close(second);
    try os.unlink(final);
    try testing.expect(!os.exists(final));
    try expectContent(second, "new");
    // The name is free at once.
    try create(final, "third");
    try expectFile(final, "third");
    try expectContent(second, "new");

    try testing.expectError(error.NotFound, os.unlink(new));
    try testing.expectError(error.NotFound, os.rename(new, final));
}

test "os: directories" {
    var d: Dir = .init();
    defer d.deinit();
    const dir = d.path("dir");
    const inside = d.path("dir/f");
    const moved = d.path("moved");
    try os.mkdir(dir);
    try testing.expectError(error.Exists, os.mkdir(dir));
    try create(inside, "x");
    try testing.expectError(error.NotEmpty, os.rmdir(dir));
    const fd = try os.openDir(dir);
    try os.sync(fd, .full);
    os.close(fd);
    try testing.expect(std.meta.isError(os.openDir(inside)));
    try testing.expectError(error.NotFound, os.openDir(moved));
    // A directory is no file.
    try testing.expect(std.meta.isError(os.unlink(dir)));
    try os.rename(dir, moved);
    try testing.expect(!os.exists(dir));
    try os.unlink(d.path("moved/f"));
    // Nothing of a deleted file is left to keep the directory.
    try os.rmdir(moved);
    try testing.expectError(error.NotFound, os.rmdir(moved));
}

test "os: a file's identity follows its links, not its name" {
    var d: Dir = .init();
    defer d.deinit();
    const a = d.path("a");
    const b = d.path("b");
    try create(a, "x");
    const first = try os.fileId(a);
    try testing.expectEqual(@as(u64, 1), first.links);
    try os.link(a, b);
    try testing.expectError(error.Exists, os.link(a, b));
    const second = try os.fileId(b);
    try testing.expect(first.same(second));
    try testing.expectEqual(first.btime, second.btime);
    try testing.expectEqual(@as(u64, 2), second.links);
    try testing.expectEqual(@as(u64, 2), (try os.fileId(a)).links);
    try os.unlink(b);
    // Another file under a name used before.
    try create(b, "x");
    try testing.expect(!first.same(try os.fileId(b)));
    try testing.expectError(error.NotFound, os.fileId(d.path("none")));

    var one: os.PathBuf = undefined;
    var two: os.PathBuf = undefined;
    try os.mkdir(d.path("dir"));
    const real = os.realPath(a, &one).?;
    try testing.expect(std.fs.path.isAbsolute(real));
    try testing.expectEqualStrings(real, os.realPath(d.path("dir/../a"), &two).?);
    try testing.expect(first.same(try os.fileId(real)));
    try testing.expectEqual(@as(?[:0]const u8, null), os.realPath(d.path("none"), &two));
}

test "os: a stamp changes with the file" {
    var d: Dir = .init();
    defer d.deinit();
    const f = d.path("f");
    try create(f, "one");
    const before = os.fileStamp(f).?;
    try testing.expectEqual(@as(u64, 3), before.size);
    const now = os.unixSeconds();
    try testing.expect(@abs(before.mtime_sec - now) < 60 and @abs(before.ctime_sec - now) < 60);
    try testing.expect(std.meta.eql(before, os.fileStamp(f).?));
    // More than a tick of any system's clock.
    os.sleepNs(50 * std.time.ns_per_ms);
    const fd = try os.open(f, .{ .access = .write });
    // Written when it was created, or later in the same tick.
    const created = (try os.fileId(f)).btime;
    const written = os.writtenNs(fd).?;
    try testing.expect(created <= written);
    try testing.expectEqual(@as(isize, 3), os.pwrite(fd, "two", 3, 0));
    try testing.expect(written < os.writtenNs(fd).?);
    os.close(fd);
    const after = os.fileStamp(f).?;
    try testing.expectEqual(before.size, after.size);
    try testing.expectEqual(before.ino, after.ino);
    try testing.expect(before.mtime_sec != after.mtime_sec or before.mtime_nsec != after.mtime_nsec);
    try testing.expect(before.ctime_sec != after.ctime_sec or before.ctime_nsec != after.ctime_nsec);
    try testing.expectEqual(@as(?cwal.FileStamp, null), os.fileStamp(d.path("none")));
}

test "os: mappings of one file share their bytes" {
    var d: Dir = .init();
    defer d.deinit();
    const f = d.path("f");
    const len = 16384;
    const a = try os.open(f, .{ .access = .read_write, .create = true });
    defer os.close(a);
    const b = try os.open(f, .{ .access = .read_write });
    defer os.close(b);
    const zeros: [len]u8 = @splat(0);
    try testing.expectEqual(@as(isize, len), os.pwrite(a, &zeros, len, 0));
    const first = os.mapShared(a, len) orelse return error.MapFailed;
    const second = os.mapShared(b, len) orelse return error.MapFailed;
    const from: *u64 = @ptrCast(first);
    const to: *u64 = @ptrCast(second);
    @atomicStore(u64, from, 7, .seq_cst);
    try testing.expectEqual(@as(u64, 7), @atomicLoad(u64, to, .seq_cst));
    try os.syncMapping(first, len, a);
    // Windows does not truncate under a view, which SQLite's first opener
    // meets with `-shm` (6.2 of the note).
    if (windows) try testing.expectError(error.Busy, os.truncate(a, 0));
    os.unmap(first, len);
    os.unmap(second, len);
    var word: u64 = undefined;
    try testing.expectEqual(@as(isize, 8), os.pread(b, &word, 8, 0));
    try testing.expectEqual(@as(u64, 7), word);
    try os.truncate(a, 0);
}

test "os: whole-file locks belong to the open file and convert" {
    var d: Dir = .init();
    defer d.deinit();
    const f = d.path("f");
    const a = try os.open(f, .{ .access = .read_write, .create = true });
    defer os.close(a);
    const b = try os.open(f, .{ .access = .read_write });
    try os.lockFile(a, .shared, .no_wait);
    try os.lockFile(b, .shared, .no_wait);
    // A failed conversion leaves none, except on Darwin: the shared lock
    // stays there.
    try testing.expectError(error.Busy, os.lockFile(a, .exclusive, .no_wait));
    if (builtin.os.tag.isDarwin()) {
        try testing.expectError(error.Busy, os.lockFile(b, .exclusive, .no_wait));
        os.unlockFile(a);
    }
    try os.lockFile(b, .exclusive, .no_wait);
    try testing.expectError(error.Busy, os.lockFile(a, .shared, .no_wait));
    // The lock keeps nobody from the content.
    try testing.expectEqual(@as(isize, 1), os.pwrite(a, "x", 1, 0));
    try expectContent(a, "x");
    // From exclusive to shared: one unlock is then enough.
    try os.lockFile(b, .shared, .no_wait);
    try os.lockFile(a, .shared, .no_wait);
    os.unlockFile(b);
    try os.lockFile(a, .exclusive, .no_wait);
    os.unlockFile(a);
    try os.lockFile(b, .exclusive, .no_wait);
    os.close(b);
    try os.lockFile(a, .exclusive, .no_wait);
}

test "os: clocks and waits" {
    const start = os.monotonicNs();
    os.sleepUs(2000);
    const waited = os.monotonicNs() - start;
    try testing.expect(waited >= 2 * std.time.ns_per_ms);
    var word: u32 = 1;
    // The word does not hold what the caller expects: no wait.
    const before = os.monotonicNs();
    os.waitWord(&word, 0, 5 * std.time.ns_per_s);
    try testing.expect(os.monotonicNs() - before < std.time.ns_per_s);
    os.waitWord(&word, 1, std.time.ns_per_ms);
    os.wakeWord(&word);
    // 2025-01-01
    try testing.expect(os.unixSeconds() > 1735689600);
    try testing.expect(os.processId() != 0);
}

// SQLite opens its files without FILE_SHARE_DELETE, so the engine meets such
// handles in every process that uses the set.
test "os: a handle that shares no delete makes a rename or delete Busy (Windows)" {
    if (!windows) return error.SkipZigTest;
    var d: Dir = .init();
    defer d.deinit();
    const f = d.path("f");
    const other = d.path("other");
    try create(f, "x");
    try create(other, "y");
    var wide: [256:0]u16 = undefined;
    wide[try std.unicode.utf8ToUtf16Le(&wide, f)] = 0;
    const h = CreateFileW(&wide, 0x80000000, 0x3, null, 3, 0x80, null);
    try testing.expect(h != std.os.windows.INVALID_HANDLE_VALUE);
    try testing.expectError(error.Busy, os.unlink(f));
    try testing.expectError(error.Busy, os.rename(f, d.path("new")));
    try testing.expectError(error.Busy, os.rename(other, f));
    try expectFile(f, "x");
    _ = CloseHandle(h);
    try os.rename(other, f);
    try expectFile(f, "y");
}

extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?*anyopaque) callconv(.winapi) std.os.windows.HANDLE;
extern "kernel32" fn CloseHandle(std.os.windows.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn SetFileAttributesW([*:0]const u16, u32) callconv(.winapi) c_int;

test "the database that a file beside it belongs to (#947)" {
    // Only root, which Windows does not have, asks.
    if (windows) return error.SkipZigTest;
    const databaseOf = cwal.private_files.databaseOf;
    for ([_][]const u8{
        "-cwal-lock",                  "-cwal-alive",                   "-cwal-gate",
        "-cwal-snap",                  "-cwal-mgate",                   "-cwal-own",
        "-node",                       "-node.new",                     "-zwal",
        "-prep",                       "-prep/0123.zprep.tmp",          "-repl",
        "-repl/state.new",             "-repl/archive-0",               "-repl/segment-1",
        "-repl/producer",              "-standby",                      "-standby/envelopes",
        "-standby/envelopes/0001.zev", "-standby/members/1-2.zova.new", "-stores/members",
    }) |suffix| {
        var buffer: [128]u8 = undefined;
        try testing.expectEqualStrings("/a-repl/m.zova", databaseOf(try std.fmt.bufPrint(&buffer, "/a-repl/m.zova{s}", .{suffix})).?);
    }
    // A store in a standby's directory has files of its own.
    try testing.expectEqualStrings("m.zova-standby/members/1-2.zova", databaseOf("m.zova-standby/members/1-2.zova-cwal-own").?);
    for ([_][]const u8{ "m.zova", "export/position", "m.zova.1234.unfinished" }) |path| try testing.expectEqual(null, databaseOf(path));
}
