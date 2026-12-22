//! `test_child.spawn` for a body that uses CWAL.
const std = @import("std");
const cwal = @import("cwal.zig");
const test_child = @import("../test_child.zig");

/// The child starts with the VFS registered and, in a build with the test
/// hooks, with the settings of this process that are not in its environment:
/// the mutation, and the round and the outcome of a power-loss sweep.
/// `options.env` can override them.
pub fn spawn(comptime body: anytype, args: std.meta.ArgsTuple(@TypeOf(body)), options: test_child.Options) !test_child.Child {
    const run = struct {
        fn run(body_args: std.meta.ArgsTuple(@TypeOf(body))) !void {
            cwal.register();
            const result = @call(.auto, body, body_args);
            if (@typeInfo(@TypeOf(result)) == .error_union) try result;
        }
    }.run;
    if (!cwal.hooks) return test_child.spawn(run, .{args}, options);
    const gpa = std.testing.allocator;
    var env: std.ArrayList([2][]const u8) = .empty;
    defer env.deinit(gpa);
    var buffers: [2][20]u8 = undefined;
    try env.append(gpa, .{ "CWAL_MUTATE", cwal.fault.mutate });
    try env.append(gpa, .{ "CWAL_ROUND", try std.fmt.bufPrint(&buffers[0], "{d}", .{cwal.PowerLossRounds.round}) });
    if (cwal.PowerLossOutcomes.outcome) |j| try env.append(gpa, .{ "CWAL_OUTCOME", try std.fmt.bufPrint(&buffers[1], "{d}", .{j}) });
    if (cwal.PowerLossOutcomes.report_path) |path| try env.append(gpa, .{ "CWAL_OUTCOME_FILE", path });
    try env.appendSlice(gpa, options.env);
    return test_child.spawn(run, .{args}, .{ .env = env.items, .stderr = options.stderr });
}
