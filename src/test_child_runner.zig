//! The test runner of the Zig suites (#304): Zig's own, but a process that
//! `spawn` in src/test_child.zig started runs its body instead and ends.
const std = @import("std");
const standard = @import("standard_test_runner");
const testing = std.testing;

pub const std_options = standard.std_options;
pub const fuzz = standard.fuzz;

/// The first argument of a child. The second is the distance of its `Child`
/// function from `child_anchor`, the third that function's argument.
pub const child_flag = "--zova-test-child";
pub const Child = *const fn (args: []const u8) noreturn;
pub fn child_anchor() void {}

pub fn main(init: std.process.Init.Minimal) void {
    const args = init.args.toSlice(std.heap.page_allocator) catch @panic("test arguments");
    if (args.len == 4 and std.mem.eql(u8, args[1], child_flag)) {
        const distance = std.fmt.parseInt(usize, args[2], 16) catch @panic("test child: body");
        // What Zig's runner gives a test.
        testing.environ = init.environ;
        testing.allocator_instance = .init(std.heap.page_allocator, .{});
        testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(init.args), .environ = init.environ });
        const child: Child = @ptrFromInt(@intFromPtr(&child_anchor) +% distance);
        child(args[3]);
    }
    standard.main(init);
}
