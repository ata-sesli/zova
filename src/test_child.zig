//! A test's child process (#304). Windows has no `fork`, so a child is this
//! test program started again, on every platform: the test runner
//! (src/test_child_runner.zig) sees the arguments of `spawn`, runs the body
//! they name and ends, before it looks at any test.
//!
//! A child shares nothing with its parent: a body gets what it needs as
//! arguments (anything `std.json` can write and read) or environment
//! variables. The two talk over the child's standard input and output:
//! `Child.send` and `receive` here, `parent.send` and `receive` there.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const File = std.Io.File;
/// The root of a test program is its test runner.
const runner = @import("root");

/// Runs `body` with its arguments, given as JSON.
fn entry(comptime body: anytype) runner.Child {
    return struct {
        fn run(json: []const u8) noreturn {
            const args = std.json.parseFromSliceLeaky(std.meta.ArgsTuple(@TypeOf(body)), std.heap.page_allocator, json, .{}) catch |err|
                std.debug.panic("test child: arguments {s}: {t}", .{ json, err });
            const result = @call(.auto, body, args);
            if (@typeInfo(@TypeOf(result)) == .error_union) {
                result catch |err| {
                    std.debug.print("test child: {t}\n", .{err});
                    exit(1);
                };
            }
            exit(0);
        }
    }.run;
}

/// End this process at once: no exit handler runs and nothing is closed
/// first, as when a process dies.
pub fn exit(code: u8) noreturn {
    if (builtin.os.tag == .windows) std.process.exit(code);
    std.c._exit(code);
}

pub const Options = struct {
    /// Added to this process's environment.
    env: []const [2][]const u8 = &.{},
    stderr: std.process.SpawnOptions.StdIo = .inherit,
};

/// Start a process that runs `body` with `args` (a tuple). It ends with exit
/// code 0 when `body` returns, or 1 when that returns an error.
pub fn spawn(comptime body: anytype, args: std.meta.ArgsTuple(@TypeOf(body)), options: Options) !Child {
    const gpa = testing.allocator;
    const json = try std.json.Stringify.valueAlloc(gpa, args, .{});
    defer gpa.free(json);
    var distance_buffer: [2 * @sizeOf(usize)]u8 = undefined;
    // The program can be loaded elsewhere in the child, but as a whole.
    const distance = try std.fmt.bufPrint(&distance_buffer, "{x}", .{@intFromPtr(entry(body)) -% @intFromPtr(&runner.child_anchor)});
    var exe_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe = exe_buffer[0..try std.process.executablePath(testing.io, &exe_buffer)];
    var env = try testing.environ.createMap(gpa);
    defer env.deinit();
    for (options.env) |kv| try env.put(kv[0], kv[1]);
    return .{ .process = try std.process.spawn(testing.io, .{
        .argv = &.{ exe, runner.child_flag, distance, json },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = options.stderr,
    }) };
}

/// How a child ended.
pub const Result = union(enum) {
    exited: u8,
    /// By a signal: `Child.kill`, or its own `cwal.fault.crash`.
    killed,

    fn of(status: c_int) Result {
        const bits: u32 = @bitCast(status);
        return if (std.c.W.IFEXITED(bits)) .{ .exited = std.c.W.EXITSTATUS(bits) } else .killed;
    }
};

pub const Child = struct {
    process: std.process.Child,
    /// Set once `running` has seen the end.
    ended: ?Result = null,

    pub fn send(child: *Child, bytes: []const u8) !void {
        const stdin = child.process.stdin orelse return error.ChildDied;
        stdin.writeStreamingAll(testing.io, bytes) catch return error.ChildDied;
    }

    /// The child's `receive` fails from here on.
    pub fn endInput(child: *Child) void {
        const stdin = child.process.stdin orelse return;
        stdin.close(testing.io);
        child.process.stdin = null;
    }

    /// Fill `buffer`; `ChildDied` if the child ends first.
    pub fn receive(child: *Child, buffer: []u8) !void {
        const stdout = child.process.stdout orelse return error.ChildDied;
        return readAll(stdout, buffer);
    }

    /// Bytes the child sent, at least one; null if none come within
    /// `timeout_ms`.
    pub fn poll(child: *Child, buffer: []u8, timeout_ms: u64) !?[]u8 {
        const stdout = child.process.stdout orelse return error.ChildDied;
        const io = testing.io;
        if (builtin.os.tag == .windows) {
            // Zig 0.17's `Batch.cancel` waits for the read to end before it
            // cancels it, so ask the pipe instead.
            const deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(@intCast(timeout_ms)));
            while (true) {
                var ready: u32 = 0;
                if (PeekNamedPipe(stdout.handle, null, 0, null, &ready, null) == 0) return error.ChildDied;
                if (ready > 0) return buffer[0 .. stdout.readStreaming(io, &.{buffer}) catch return error.ChildDied];
                if (std.Io.Clock.awake.now(io).nanoseconds >= deadline.nanoseconds) return null;
                Sleep(1);
            }
        }
        var storage: [1]std.Io.Operation.Storage = undefined;
        var batch: std.Io.Batch = .init(&storage);
        batch.addAt(0, .{ .file_read_streaming = .{ .file = stdout, .data = &.{buffer} } });
        batch.awaitConcurrent(io, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(timeout_ms)), .clock = .awake } }) catch |err| switch (err) {
            // The read may still have ended before it was cancelled.
            error.Timeout => batch.cancel(io),
            else => |e| return e,
        };
        const done = batch.next() orelse return null;
        const n = done.result.file_read_streaming catch return error.ChildDied;
        return buffer[0..n];
    }

    /// Whether the child has not ended yet. How it ended is kept for `wait`.
    pub fn running(child: *Child) bool {
        const id = child.process.id orelse return false;
        if (child.ended != null) return false;
        if (builtin.os.tag == .windows) return WaitForSingleObject(id, 0) != 0;
        var status: c_int = undefined;
        if (std.c.waitpid(id, &status, std.c.W.NOHANG) != id) return true;
        child.ended = .of(status);
        return false;
    }

    /// Whether the child ends within `ms`. By the clock, not by a count of
    /// sleeps: one of 1 ms takes up to 16 on Windows, and 60,000 of them a
    /// quarter of an hour.
    pub fn endsWithin(child: *Child, ms: i64) !bool {
        const io = testing.io;
        const deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(ms));
        while (child.running()) {
            if (std.Io.Clock.awake.now(io).nanoseconds >= deadline.nanoseconds) return false;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        return true;
    }

    /// Wait until the child makes the file at `path`, as a pause does: at
    /// most a minute, and no longer than the child runs.
    pub fn reaches(child: *Child, path: []const u8) !void {
        const io = testing.io;
        const deadline = std.Io.Clock.awake.now(io).addDuration(.fromSeconds(60));
        while (true) {
            // Asked first: a child can make the file and end.
            const alive = child.running();
            if (std.Io.Dir.cwd().access(io, path, .{})) |_| return else |err| if (err != error.FileNotFound) return err;
            if (!alive) return error.ChildDied;
            if (std.Io.Clock.awake.now(io).nanoseconds >= deadline.nanoseconds) return error.Timeout;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
    }

    pub fn wait(child: *Child) !Result {
        if (child.ended) |result| {
            child.forget();
            return result;
        }
        if (builtin.os.tag == .windows) {
            // `process.wait` keeps only the low byte of the exit code.
            const id = child.process.id orelse return error.ChildDied;
            var code: u32 = 0;
            _ = WaitForSingleObject(id, std.math.maxInt(u32));
            if (GetExitCodeProcess(id, &code) != 0 and code == crash_code) {
                child.forget();
                return .killed;
            }
        }
        return switch (try child.process.wait(testing.io)) {
            .exited => |code| .{ .exited = code },
            else => .killed,
        };
    }

    /// Wait for the child to end with exit code 0.
    pub fn finish(child: *Child) !void {
        const result = try child.wait();
        if (std.meta.eql(result, .{ .exited = 0 })) return;
        std.debug.print("test child: {any}\n", .{result});
        return error.ChildFailed;
    }

    /// Kill the child and wait for its end. Nothing if it was waited for.
    pub fn kill(child: *Child) void {
        const id = child.process.id orelse return;
        if (child.ended != null) return child.forget();
        // `process.kill` sends SIGTERM.
        if (builtin.os.tag != .windows) _ = std.c.kill(id, .KILL);
        child.process.kill(testing.io);
    }

    /// Close what is left of a child `running` has already waited for.
    fn forget(child: *Child) void {
        for ([_]*?File{ &child.process.stdin, &child.process.stdout, &child.process.stderr }) |file| {
            if (file.*) |f| f.close(testing.io);
            file.* = null;
        }
        child.process.id = null;
    }
};

/// `crash_code` of src/cwal/os_windows.zig.
const crash_code = 0xC0DE;

extern "kernel32" fn GetExitCodeProcess(process: std.os.windows.HANDLE, code: *u32) callconv(.winapi) c_int;
extern "kernel32" fn PeekNamedPipe(pipe: std.os.windows.HANDLE, buffer: ?*anyopaque, size: u32, read: ?*u32, ready: ?*u32, left: ?*u32) callconv(.winapi) c_int;
extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;
extern "kernel32" fn WaitForSingleObject(handle: std.os.windows.HANDLE, milliseconds: u32) callconv(.winapi) u32;

/// The other end of `Child`, in the child.
pub const parent = struct {
    pub fn send(bytes: []const u8) !void {
        return File.stdout().writeStreamingAll(testing.io, bytes);
    }

    /// Fill `buffer`; an error if the parent closed its end or died.
    pub fn receive(buffer: []u8) !void {
        return readAll(.stdin(), buffer);
    }

    /// Bytes the parent sent, at least one.
    pub fn read(buffer: []u8) ![]u8 {
        return buffer[0..try File.stdin().readStreaming(testing.io, &.{buffer})];
    }
};

fn readAll(file: File, buffer: []u8) !void {
    var n: usize = 0;
    while (n < buffer.len) n += file.readStreaming(testing.io, &.{buffer[n..]}) catch return error.ChildDied;
}
