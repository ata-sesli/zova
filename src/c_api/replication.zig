//! Replication entrypoints (#366, O3 alpha surface): enabling and disabling
//! replication on a CWAL set, and the standby handle that receives and
//! applies envelopes (replication.zig).

const std = @import("std");
const zova = @import("../zova.zig");
const replication = @import("../replication.zig");

const AbiMutex = @import("handles.zig").AbiMutex;
const DatabaseHandle = @import("handles.zig").DatabaseHandle;
const allocator = @import("values.zig").allocator;
const clearMessage = @import("errors.zig").clearMessage;
const failDb = @import("errors.zig").failDb;
const failDbStatusString = @import("errors.zig").failDbStatusString;
const failMessage = @import("errors.zig").failMessage;
const failMessageStatusString = @import("errors.zig").failMessageStatusString;
const lockDatabaseHandle = @import("handles.zig").lockDatabaseHandle;
const lockFailure = @import("handles.zig").lockFailure;
const okDb = @import("errors.zig").okDb;
const refuseReopen = @import("database.zig").refuseReopen;
const types = @import("types.zig");
const zova_database = types.zova_database;
const zova_database_enable_replication_request = types.zova_database_enable_replication_request;
const zova_replication_options = types.zova_replication_options;
const zova_replication_position = types.zova_replication_position;
const zova_standby = types.zova_standby;
const zova_standby_apply_request = types.zova_standby_apply_request;
const zova_standby_create_request = types.zova_standby_create_request;
const zova_standby_open_request = types.zova_standby_open_request;
const zova_standby_receive_request = types.zova_standby_receive_request;
const zova_status = types.zova_status;

/// A `zova_standby`: one applier, used by one caller at a time.
pub const StandbyHandle = struct {
    mutex: AbiMutex = .{},
    standby: replication.Standby,
};

fn standbyHandle(standby: ?*zova_standby) ?*StandbyHandle {
    const ptr = standby orelse return null;
    return @ptrCast(@alignCast(ptr));
}

pub fn zova_database_enable_replication(request: ?*const zova_database_enable_replication_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const options = optionsFromAbi(handle, req.options) catch return .INVALID_ARGUMENT;
    if (!handle.db.replicationEnabled()) {
        if (refuseReopen(handle, "enable replication")) |status| return status;
    }
    handle.db.enableReplication(options) catch |err| return failDb(handle, err);
    return okDb(handle);
}

pub fn zova_database_disable_replication(db: ?*zova_database) callconv(.c) zova_status {
    const handle = lockDatabaseHandle(db) orelse return lockFailure(db);
    defer handle.mutex.unlock();
    if (handle.db.replicationEnabled()) {
        if (refuseReopen(handle, "disable replication")) |status| return status;
    }
    handle.db.disableReplication() catch |err| return failDb(handle, err);
    return okDb(handle);
}

fn optionsFromAbi(handle: *DatabaseHandle, options: zova_replication_options) error{Refused}!zova.Database.ReplicationOptions {
    const policy: zova.Database.ReplicationPolicy = switch (options.policy) {
        0, types.ZOVA_REPLICATION_POLICY_INVALIDATE => .invalidate,
        types.ZOVA_REPLICATION_POLICY_RETAIN => .retain,
        types.ZOVA_REPLICATION_POLICY_BACKPRESSURE => .backpressure,
        else => {
            _ = failDbStatusString(handle, .INVALID_ARGUMENT, "unknown replication policy: use ZOVA_REPLICATION_POLICY_INVALIDATE, _RETAIN or _BACKPRESSURE");
            return error.Refused;
        },
    };
    // The producer (#362) reads the cut interval; until it exists no value
    // other than the default can take effect.
    if (options.min_cut_interval_ms != 0) {
        _ = failDbStatusString(handle, .INVALID_ARGUMENT, "min_cut_interval_ms is not supported yet; pass 0 for the default");
        return error.Refused;
    }
    return .{
        .policy = policy,
        .copy_lag_limit_bytes = options.copy_lag_limit_bytes,
        .retention_limit_bytes = options.retention_limit_bytes,
    };
}

pub fn zova_standby_create(request: ?*const zova_standby_create_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    clearMessage(req.out_error_message);
    const path = req.path orelse return failMessage(req.out_error_message, error.InvalidArgument);
    const bootstrap_dir = req.bootstrap_dir orelse return failMessage(req.out_error_message, error.InvalidArgument);
    replication.Standby.create(std.mem.span(path), std.mem.span(bootstrap_dir)) catch |err| return failMessage(req.out_error_message, err);
    return .OK;
}

pub fn zova_standby_open(request: ?*const zova_standby_open_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    clearMessage(req.out_error_message);
    const out = req.out_standby orelse return failMessage(req.out_error_message, error.InvalidArgument);
    out.* = null;
    const path = req.path orelse return failMessage(req.out_error_message, error.InvalidArgument);
    const handle = allocator.create(StandbyHandle) catch |err| return failMessage(req.out_error_message, err);
    handle.* = .{
        .standby = replication.Standby.open(allocator, std.mem.span(path)) catch |err| {
            allocator.destroy(handle);
            return failMessage(req.out_error_message, err);
        },
    };
    out.* = @ptrCast(handle);
    return .OK;
}

pub fn zova_standby_close(standby: ?*zova_standby) callconv(.c) zova_status {
    const handle = standbyHandle(standby) orelse return .INVALID_ARGUMENT;
    handle.standby.close();
    allocator.destroy(handle);
    return .OK;
}

pub fn zova_standby_receive(request: ?*const zova_standby_receive_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    clearMessage(req.out_error_message);
    const handle = standbyHandle(req.standby) orelse return failMessage(req.out_error_message, error.InvalidArgument);
    if (req.len != 0 and req.data == null) return failMessage(req.out_error_message, error.InvalidArgument);
    const bytes: []const u8 = if (req.len == 0) &.{} else req.data.?[0..req.len];
    handle.mutex.lock();
    defer handle.mutex.unlock();
    handle.standby.receive(bytes) catch |err| return failMessage(req.out_error_message, err);
    return .OK;
}

pub fn zova_standby_apply(request: ?*const zova_standby_apply_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    clearMessage(req.out_error_message);
    const handle = standbyHandle(req.standby) orelse return failMessage(req.out_error_message, error.InvalidArgument);
    if (req.out_applied) |out| out.* = 0;
    const max = std.math.cast(usize, req.max_envelopes) orelse std.math.maxInt(usize);
    handle.mutex.lock();
    defer handle.mutex.unlock();
    const applied = handle.standby.apply(max) catch |err| return failMessage(req.out_error_message, err);
    if (req.out_applied) |out| out.* = applied;
    return .OK;
}

pub fn zova_standby_positions(standby: ?*zova_standby, out_received: ?*zova_replication_position, out_applied: ?*zova_replication_position) callconv(.c) zova_status {
    const handle = standbyHandle(standby) orelse return .INVALID_ARGUMENT;
    if (out_received == null and out_applied == null) return .INVALID_ARGUMENT;
    handle.mutex.lock();
    defer handle.mutex.unlock();
    const positions = handle.standby.positions();
    if (out_received) |out| out.* = positionToAbi(positions.received);
    if (out_applied) |out| out.* = positionToAbi(positions.applied);
    return .OK;
}

pub fn positionToAbi(position: replication.Position) zova_replication_position {
    return .{ .history_id = std.fmt.bytesToHex(position.history_id, .lower), .k = position.k };
}
