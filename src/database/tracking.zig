//! Change tracking's public surface on `zova.Database` (#413): error
//! mapping and the clock. The engine is `change_tracking.zig`.

const std = @import("std");
const change_tracking = @import("../change_tracking.zig");
const filesystem = @import("filesystem.zig");
const online_index = @import("../online_index.zig");
const zova_error = @import("../zova_error.zig");

const Error = zova_error.Error;

/// The engine's errors as public ones: tracking errors get their own
/// names, a capture refusal its reason.
pub fn mapError(err: change_tracking.Error) Error {
    return switch (err) {
        error.Expired => error.TrackingExpired,
        error.IncarnationChanged => error.TrackingIncarnationChanged,
        error.NoConsumer => error.TrackingConsumerNotFound,
        error.NotTracked => error.TrackingNotTracked,
        error.AlreadyTracked => error.TrackingAlreadyTracked,
        error.Orphaned => error.TrackingOrphaned,
        error.Unsupported => blk: {
            filesystem.setDetail(error.InvalidArgument, "the table's key is not trackable: more than {d} key columns, or a nullable PRIMARY KEY column on a rowid table", .{change_tracking.max_key_columns});
            break :blk error.InvalidArgument;
        },
        error.CaptureTriggers => blk: {
            filesystem.setDetail(error.InvalidArgument, "the table has a TEMP trigger, or its capture triggers are missing or do not fire first", .{});
            break :blk error.InvalidArgument;
        },
        else => |e| e,
    };
}

/// Milliseconds of the wall clock, for consumer leases. A clock that
/// moves backward delays lease expiry; one that jumps forward can expire
/// leases early (docs/change-tracking.md).
pub fn nowMs() i64 {
    // Portable (Windows has no clock_gettime), as in extension_dynamic.zig.
    const ts = std.Io.Clock.now(.real, std.Io.Threaded.global_single_threaded.io());
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

/// A consumer name: 1 to 255 bytes, not starting with `_zova_` (Zova's
/// own consumers, such as an online index build's).
pub fn checkConsumer(name: []const u8) Error!void {
    if (name.len == 0 or name.len > 255) return error.InvalidArgument;
    if (!online_index.mutated(.consumer_prefix_open) and std.mem.startsWith(u8, name, "_zova_")) {
        filesystem.setDetail(error.InvalidArgument, "consumer names starting with _zova_ are reserved", .{});
        return error.InvalidArgument;
    }
}
