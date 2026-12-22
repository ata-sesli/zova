//! Lock-property tests for the multi-writer protocol (#314, step 1).
//! The protocol needs five properties of its lock primitive (`cwal.ofd`):
//! (a) a lock belongs to the open file description, not the process;
//! (b) shared and exclusive modes;
//! (c) a non-blocking try;
//! (d) telling that a holder is gone without disturbing a live holder;
//! (e) release when the holder dies, and on close.
//! Each test uses real processes where the property is about them. They run
//! in `zig build test-cwal` on every platform where CWAL is built, so CI
//! checks them on Linux and macOS (notes/cwal-multiwriter-engine.md).
const std = @import("std");
const cwal = @import("cwal.zig");
const test_child = @import("../test_child.zig");
const os = cwal.os;
const ofd = os.ofd;

const File = struct {
    tmp: std.testing.TmpDir,
    path: [256:0]u8 = undefined,

    fn init() !File {
        var f: File = .{ .tmp = std.testing.tmpDir(.{}) };
        _ = try std.fmt.bufPrintSentinel(&f.path, ".zig-cache/tmp/{s}/lock", .{&f.tmp.sub_path}, 0);
        return f;
    }

    /// A new open file description of the lock file.
    fn open(f: *File) !c_int {
        return openPath(&f.path);
    }

    fn deinit(f: *File) void {
        f.tmp.cleanup();
    }
};

fn openPath(path: [*:0]const u8) !c_int {
    return os.open(path, .{ .access = .read_write, .create = true });
}

/// A child process that runs `body(fd)` on its own open of the lock file,
/// reports its byte, then waits for the parent before exiting (or is
/// killed).
const Child = struct {
    process: test_child.Child,

    fn spawn(f: *File, comptime body: fn (c_int) u8) !Child {
        const run = struct {
            fn run(path: [:0]const u8) !void {
                const result = body(try openPath(path));
                try test_child.parent.send(&.{result});
                var go: [1]u8 = undefined;
                test_child.parent.receive(&go) catch {};
            }
        }.run;
        return .{ .process = try test_child.spawn(run, .{std.mem.sliceTo(&f.path, 0)}, .{}) };
    }

    /// The byte the child reported.
    fn report(child: *Child) !u8 {
        var b: [1]u8 = undefined;
        try child.process.receive(&b);
        return b[0];
    }

    /// Whether the child reported within `ms`.
    fn reported(child: *Child, ms: u64) !bool {
        var b: [1]u8 = undefined;
        return try child.process.poll(&b, ms) != null;
    }

    fn kill(child: *Child) void {
        child.process.kill();
    }

    fn release(child: *Child) void {
        child.process.endInput();
        _ = child.process.wait() catch {};
    }
};

fn holdExclusive(fd: c_int) u8 {
    return @intFromBool(ofd.tryLock(fd, 1, .exclusive));
}

fn holdShared(fd: c_int) u8 {
    return @intFromBool(ofd.tryLock(fd, 1, .shared));
}

test "lock (a): a lock belongs to the open file description, not the process" {
    var f = try File.init();
    defer f.deinit();
    const a = try f.open();
    defer os.close(a);
    const b = try f.open();
    defer os.close(b);
    // Two descriptions in one process exclude each other (classic POSIX
    // locks would not: they belong to the process).
    try std.testing.expect(ofd.tryLock(a, 1, .exclusive));
    try std.testing.expect(!ofd.tryLock(b, 1, .exclusive));
    try std.testing.expect(!ofd.tryLock(b, 1, .shared));
    try std.testing.expect(ofd.heldElsewhere(b, 1));
    // The holder's own lock does not count for it.
    try std.testing.expect(!ofd.heldElsewhere(a, 1));
    // A lock covers only its byte.
    try std.testing.expect(ofd.tryLock(b, 2, .exclusive));
    // Closing another description of the same file releases nothing
    // (classic POSIX locks would all be dropped).
    const other = try f.open();
    os.close(other);
    try std.testing.expect(!ofd.tryLock(b, 1, .shared));
    // A duplicated descriptor shares the description and its lock.
    const dup = std.c.dup(a);
    try std.testing.expect(dup >= 0);
    ofd.unlock(dup, 1);
    _ = std.c.close(dup);
    try std.testing.expect(ofd.tryLock(b, 1, .exclusive));
}

test "lock (b): shared and exclusive modes" {
    var f = try File.init();
    defer f.deinit();
    const a = try f.open();
    defer os.close(a);
    const b = try f.open();
    defer os.close(b);
    const x = try f.open();
    defer os.close(x);
    try std.testing.expect(ofd.tryLock(a, 1, .shared));
    try std.testing.expect(ofd.tryLock(b, 1, .shared));
    try std.testing.expect(!ofd.tryLock(x, 1, .exclusive));
    // A shared holder in another process conflicts the same way.
    var child = try Child.spawn(&f, holdShared);
    try std.testing.expectEqual(@as(u8, 1), try child.report());
    ofd.unlock(a, 1);
    ofd.unlock(b, 1);
    try std.testing.expect(!ofd.tryLock(x, 1, .exclusive));
    child.release();
    try std.testing.expect(ofd.tryLock(x, 1, .exclusive));
    try std.testing.expect(!ofd.tryLock(a, 1, .shared));
    // The holder gives up its exclusive lock for a shared one: readers get
    // in, and a writer does not.
    ofd.unlock(x, 1);
    try std.testing.expect(ofd.tryLock(x, 1, .shared));
    try std.testing.expect(ofd.tryLock(a, 1, .shared));
    try std.testing.expect(!ofd.tryLock(b, 1, .exclusive));
}

fn convertShared(fd: c_int) u8 {
    if (!ofd.tryLock(fd, 1, .shared)) return 2;
    // The panic's report is expected: keep it out of the test output.
    _ = std.c.close(2);
    return @intFromBool(ofd.tryLock(fd, 1, .exclusive));
}

// A conversion works here but not on Windows (#304), so no caller may rely
// on one.
test "lock: test builds panic when a descriptor locks a byte it holds" {
    if (!cwal.hooks) return error.SkipZigTest;
    var f = try File.init();
    defer f.deinit();
    var child = try Child.spawn(&f, convertShared);
    defer child.release();
    try std.testing.expectError(error.ChildDied, child.report());
}

fn waitExclusive(fd: c_int) u8 {
    test_child.parent.send("w") catch return 0;
    return @intFromBool(ofd.lockWait(fd, 1, .exclusive));
}

test "lock (c): a try returns at once; a wait blocks until the holder releases" {
    var f = try File.init();
    defer f.deinit();
    const a = try f.open();
    defer os.close(a);
    const b = try f.open();
    defer os.close(b);
    try std.testing.expect(ofd.tryLock(a, 1, .exclusive));
    var start: std.c.timespec = undefined;
    var end: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &start);
    try std.testing.expect(!ofd.tryLock(b, 1, .exclusive));
    _ = std.c.clock_gettime(.MONOTONIC, &end);
    const ns = (end.sec - start.sec) * std.time.ns_per_s + (end.nsec - start.nsec);
    try std.testing.expect(ns < 100 * std.time.ns_per_ms);

    // A waiting child is still blocked 100 ms after it has started, and gets
    // the lock once the parent releases it.
    var child = try Child.spawn(&f, waitExclusive);
    try std.testing.expectEqual(@as(u8, 'w'), try child.report());
    try std.testing.expect(!try child.reported(100));
    ofd.unlock(a, 1);
    try std.testing.expectEqual(@as(u8, 1), try child.report());
    try std.testing.expect(!ofd.tryLock(a, 1, .shared));
    child.release();
    try std.testing.expect(ofd.tryLock(a, 1, .exclusive));
}

fn holdSlot(fd: c_int) u8 {
    return @intFromBool(ofd.tryLock(fd, 64, .exclusive) and ofd.tryLock(fd, 2, .shared));
}

test "lock (d): a holder's presence is visible without disturbing it" {
    var f = try File.init();
    defer f.deinit();
    const a = try f.open();
    defer os.close(a);
    try std.testing.expect(!ofd.heldElsewhere(a, 64));
    var child = try Child.spawn(&f, holdSlot);
    try std.testing.expectEqual(@as(u8, 1), try child.report());
    // Exclusive and shared holders are both reported, repeatedly, and the
    // queries leave them holding.
    for (0..3) |_| {
        try std.testing.expect(ofd.heldElsewhere(a, 64));
        try std.testing.expect(ofd.heldElsewhere(a, 2));
    }
    try std.testing.expect(!ofd.tryLock(a, 64, .shared));
    try std.testing.expect(!ofd.tryLock(a, 2, .exclusive));
    try std.testing.expect(!ofd.heldElsewhere(a, 65));
    // Once the holder is gone, the query says so.
    child.kill();
    try std.testing.expect(!ofd.heldElsewhere(a, 64));
    try std.testing.expect(!ofd.heldElsewhere(a, 2));
}

test "lock (e): a holder's death and a close release its locks" {
    var f = try File.init();
    defer f.deinit();
    const a = try f.open();
    defer os.close(a);
    // Death of an exclusive holder (SIGKILL: no cleanup runs).
    var child = try Child.spawn(&f, holdExclusive);
    try std.testing.expectEqual(@as(u8, 1), try child.report());
    try std.testing.expect(!ofd.tryLock(a, 1, .shared));
    child.kill();
    try std.testing.expect(ofd.tryLock(a, 1, .exclusive));
    ofd.unlock(a, 1);
    // Death of a shared holder.
    child = try Child.spawn(&f, holdShared);
    try std.testing.expectEqual(@as(u8, 1), try child.report());
    try std.testing.expect(!ofd.tryLock(a, 1, .exclusive));
    child.kill();
    try std.testing.expect(ofd.tryLock(a, 1, .exclusive));
    ofd.unlock(a, 1);
    // Closing the holding description, in this process.
    const b = try f.open();
    try std.testing.expect(ofd.tryLock(b, 1, .exclusive));
    try std.testing.expect(!ofd.tryLock(a, 1, .shared));
    os.close(b);
    try std.testing.expect(ofd.tryLock(a, 1, .exclusive));
}
