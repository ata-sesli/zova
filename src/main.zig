const std = @import("std");
const cli = @import("cli");

pub fn main(init: std.process.Init) !u8 {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);

    // Streaming writers write at the descriptor's current offset. Positional
    // writers start at offset 0, which overwrites earlier content when the
    // shell shares the descriptor or opens it with O_APPEND on macOS.
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    defer stdout.flush() catch {};

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writerStreaming(init.io, &stderr_buffer);
    const stderr = &stderr_writer.interface;
    defer stderr.flush() catch {};

    const stderr_terminal = std.Io.File.stderr().supportsAnsiEscapeCodes(init.io) catch false;
    return cli.runWithOptions(allocator, args, stdout, stderr, .{ .stderr_terminal = stderr_terminal }) catch |err| {
        try stderr.print("unexpected error: {s}\n", .{@errorName(err)});
        return 1;
    };
}
