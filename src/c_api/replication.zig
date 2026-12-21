//! Replication entrypoints (#366, O3 alpha surface): enabling, disabling and
//! configuring replication on a CWAL set, its status and history, the
//! producer handle that cuts envelopes, and the standby handle that receives
//! and applies them (replication.zig).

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
const sized = @import("sized.zig");
const refuseReopen = @import("database.zig").refuseReopen;
const emptyBuffer = @import("results.zig").emptyBuffer;
const types = @import("types.zig");
const zova_database = types.zova_database;
const zova_database_acknowledge_standby_request = types.zova_database_acknowledge_standby_request;
const zova_database_enable_replication_request = types.zova_database_enable_replication_request;
const zova_database_export_bootstrap_request = types.zova_database_export_bootstrap_request;
const zova_database_read_envelope_request = types.zova_database_read_envelope_request;
const zova_database_replication_status_request = types.zova_database_replication_status_request;
const zova_database_set_replication_options_request = types.zova_database_set_replication_options_request;
const zova_producer = types.zova_producer;
const zova_producer_open_request = types.zova_producer_open_request;
const zova_producer_run_request = types.zova_producer_run_request;
const zova_prepared_xid = types.zova_prepared_xid;
const zova_replication_status = types.zova_replication_status;
const zova_replication_options = types.zova_replication_options;
const zova_replication_position = types.zova_replication_position;
const zova_standby = types.zova_standby;
const zova_standby_apply_request = types.zova_standby_apply_request;
const zova_standby_create_request = types.zova_standby_create_request;
const zova_standby_open_request = types.zova_standby_open_request;
const zova_standby_receive_request = types.zova_standby_receive_request;
const zova_standby_wait_request = types.zova_standby_wait_request;
const zova_standby_promote_request = types.zova_standby_promote_request;
const zova_replication_token = types.zova_replication_token;
const zova_status = types.zova_status;

/// A `zova_standby`: one applier, used by one caller at a time. `wait`
/// does not take `mutex`: any thread may wait while that caller works.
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

pub fn zova_database_set_replication_options(request: ?*const zova_database_set_replication_options_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const options = optionsFromAbi(handle, req.options) catch return .INVALID_ARGUMENT;
    handle.db.setReplicationOptions(options) catch |err| return failDb(handle, err);
    return okDb(handle);
}

pub fn zova_database_replication_status(request: ?*const zova_database_replication_status_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const out = req.out_status orelse return failDb(handle, error.InvalidArgument);
    const size = sized.callerSize(zova_replication_status, out) orelse return failDbStatusString(handle, .INVALID_ARGUMENT, sized.refusal(zova_replication_status));
    sized.write(zova_replication_status, out, size, .{});
    const st = handle.db.replicationStatus(allocator) catch |err| return failDb(handle, err);
    sized.write(zova_replication_status, out, size, statusToAbi(st));
    return okDb(handle);
}

pub fn statusToAbi(st: zova.Database.ReplicationStatus) zova_replication_status {
    return .{
        .enabled = @intFromBool(st.enabled),
        .producer_running = @intFromBool(st.producer_running),
        .invalidated = @intFromBool(st.invalidated),
        .invalidation_reason = @backingInt(st.invalidation_reason),
        .history_id = if (st.enabled) std.fmt.bytesToHex(st.history_id, .lower) else @splat('0'),
        .last_k = st.last_k,
        .copy_lag_bytes = st.copy_lag_bytes,
        .retained_bytes = st.retained_bytes,
        .invalidation_last_valid_k = st.invalidation_last_valid_k,
        .invalidation_time_ms = st.invalidation_time_ms,
        .history_adoption_pending = @intFromBool(st.history_adoption_pending),
        .has_main_history_id = @intFromBool(st.main_history_id != null),
        .path_adoption_pending = st.path_adoption_pending,
        .main_history_id = if (st.main_history_id) |id| std.fmt.bytesToHex(id, .lower) else @splat('0'),
        .open_prepared_records = st.open_prepared_records,
        .retired_prepared_sidecars = st.retired_prepared_sidecars,
    };
}

pub fn zova_database_remint_history(db: ?*zova_database) callconv(.c) zova_status {
    const handle = lockDatabaseHandle(db) orelse return lockFailure(db);
    defer handle.mutex.unlock();
    handle.db.remintHistory() catch |err| return failDb(handle, err);
    return okDb(handle);
}

pub fn zova_database_read_envelope(request: ?*const zova_database_read_envelope_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const out = req.out_buffer orelse return failDb(handle, error.InvalidArgument);
    out.* = emptyBuffer();
    const history_id = historyIdFromAbi(req.history_id) orelse
        return failDbStatusString(handle, .INVALID_ARGUMENT, "history_id must be 32 hexadecimal characters");
    const bytes = handle.db.readEnvelope(allocator, history_id, req.k) catch |err| return failDb(handle, err);
    out.* = .{ .data = bytes.ptr, .len = bytes.len };
    return okDb(handle);
}

pub fn zova_database_history_position(db: ?*zova_database, out_position: ?*zova_replication_position) callconv(.c) zova_status {
    if (out_position) |out| out.* = .{};
    const handle = lockDatabaseHandle(db) orelse return lockFailure(db);
    defer handle.mutex.unlock();
    const out = out_position orelse return failDb(handle, error.InvalidArgument);
    const position = handle.db.historyPosition() catch |err| return failDb(handle, err);
    out.* = positionToAbi(position);
    return okDb(handle);
}

pub fn zova_database_commit_token(db: ?*zova_database, out_token: ?*zova_replication_token) callconv(.c) zova_status {
    if (out_token) |out| out.* = .{};
    const handle = lockDatabaseHandle(db) orelse return lockFailure(db);
    defer handle.mutex.unlock();
    const out = out_token orelse return failDb(handle, error.InvalidArgument);
    const token = handle.db.commitToken() catch |err| return failDb(handle, err);
    out.* = .{ .bytes = token.encode() };
    return okDb(handle);
}

pub fn zova_replication_token_position(token: ?*const zova_replication_token, out_position: ?*zova_replication_position) callconv(.c) zova_status {
    if (out_position) |out| out.* = .{};
    const in = token orelse return .INVALID_ARGUMENT;
    const out = out_position orelse return .INVALID_ARGUMENT;
    const decoded = replication.Token.decode(&in.bytes) catch return .INVALID_ARGUMENT;
    out.* = positionToAbi(.{ .history_id = decoded.history_id, .k = decoded.k });
    return .OK;
}

pub fn zova_database_export_bootstrap(request: ?*const zova_database_export_bootstrap_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    if (req.out_position) |out| out.* = .{};
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const dest_dir = req.dest_dir orelse return failDb(handle, error.InvalidArgument);
    const out = req.out_position orelse return failDb(handle, error.InvalidArgument);
    const name: ?[]const u8 = if (req.standby_name) |n| std.mem.span(n) else null;
    const position = handle.db.exportBootstrap(std.mem.span(dest_dir), name) catch |err| return failDb(handle, err);
    out.* = positionToAbi(position);
    return okDb(handle);
}

pub fn zova_database_acknowledge_standby(request: ?*const zova_database_acknowledge_standby_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const name = req.standby_name orelse return failDb(handle, error.InvalidArgument);
    const received = historyIdFromAbi(req.received.history_id) orelse
        return failDbStatusString(handle, .INVALID_ARGUMENT, "history_id must be 32 hexadecimal characters");
    const applied = historyIdFromAbi(req.applied.history_id) orelse
        return failDbStatusString(handle, .INVALID_ARGUMENT, "history_id must be 32 hexadecimal characters");
    handle.db.acknowledge(std.mem.span(name), .{ .history_id = received, .k = req.received.k }, .{ .history_id = applied, .k = req.applied.k }) catch |err| return failDb(handle, err);
    return okDb(handle);
}

pub fn zova_database_forget_standby(db: ?*zova_database, standby_name: ?[*:0]const u8) callconv(.c) zova_status {
    const handle = lockDatabaseHandle(db) orelse return lockFailure(db);
    defer handle.mutex.unlock();
    const name = standby_name orelse return failDb(handle, error.InvalidArgument);
    handle.db.forgetStandby(std.mem.span(name)) catch |err| return failDb(handle, err);
    return okDb(handle);
}

pub fn historyIdFromAbi(hex: [types.ZOVA_REPLICATION_HISTORY_ID_LEN]u8) ?replication.HistoryId {
    var id: replication.HistoryId = undefined;
    const decoded = std.fmt.hexToBytes(&id, &hex) catch return null;
    if (decoded.len != id.len) return null;
    return id;
}

/// A `zova_producer`: `run` blocks on one thread while `stop` may come from
/// another, so the handle has no mutex; `running`, which `run` and `close`
/// both claim, refuses either during the other.
pub const ProducerHandle = struct {
    producer: replication.Producer,
    running: std.atomic.Value(bool) = .init(false),
};

/// Test hook: runs inside `zova_producer_close` once it decided to close.
pub var closing_hook: ?*const fn (producer: *zova_producer) void = null;

fn producerHandle(producer: ?*zova_producer) ?*ProducerHandle {
    const ptr = producer orelse return null;
    return @ptrCast(@alignCast(ptr));
}

pub fn zova_producer_open(request: ?*const zova_producer_open_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    clearMessage(req.out_error_message);
    const out = req.out_producer orelse return failMessage(req.out_error_message, error.InvalidArgument);
    out.* = null;
    const path = req.path orelse return failMessage(req.out_error_message, error.InvalidArgument);
    const handle = allocator.create(ProducerHandle) catch |err| return failMessage(req.out_error_message, err);
    handle.* = .{
        .producer = replication.Producer.open(std.mem.span(path), .{ .min_cut_interval_ms = req.min_cut_interval_ms }) catch |err| {
            allocator.destroy(handle);
            return failMessage(req.out_error_message, err);
        },
    };
    out.* = @ptrCast(handle);
    return .OK;
}

pub fn zova_producer_run(request: ?*const zova_producer_run_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    clearMessage(req.out_error_message);
    const handle = producerHandle(req.producer) orelse return failMessage(req.out_error_message, error.InvalidArgument);
    if (handle.running.swap(true, .acq_rel)) return failMessageStatusString(req.out_error_message, .MISUSE, "the producer is already running or is being closed");
    defer handle.running.store(false, .release);
    handle.producer.run() catch |err| return failMessage(req.out_error_message, err);
    return .OK;
}

pub fn zova_producer_stop(producer: ?*zova_producer) callconv(.c) zova_status {
    const handle = producerHandle(producer) orelse return .INVALID_ARGUMENT;
    handle.producer.stop();
    return .OK;
}

pub fn zova_producer_close(producer: ?*zova_producer) callconv(.c) zova_status {
    const handle = producerHandle(producer) orelse return .INVALID_ARGUMENT;
    // Claimed as a run claims it: one that starts now is refused, and does
    // not cut on a producer being closed.
    if (handle.running.swap(true, .acq_rel)) return .MISUSE;
    if (@import("builtin").is_test) if (closing_hook) |hook| hook(producer.?);
    handle.producer.close();
    allocator.destroy(handle);
    return .OK;
}

fn optionsFromAbi(handle: *DatabaseHandle, in: ?*const zova_replication_options) error{Refused}!zova.Database.ReplicationOptions {
    const options = sized.read(zova_replication_options, in orelse return .{}) catch |err| {
        _ = failDbStatusString(handle, .INVALID_ARGUMENT, switch (err) {
            error.Size => sized.refusal(zova_replication_options),
            error.UnknownFields => sized.unknownFields(zova_replication_options),
        });
        return error.Refused;
    };
    if (options.reserved0 != 0) {
        _ = failDbStatusString(handle, .INVALID_ARGUMENT, "reserved0 of zova_replication_options must be 0");
        return error.Refused;
    }
    const policy: zova.Database.ReplicationPolicy = switch (options.policy) {
        0, types.ZOVA_REPLICATION_POLICY_INVALIDATE => .invalidate,
        types.ZOVA_REPLICATION_POLICY_RETAIN => .retain,
        types.ZOVA_REPLICATION_POLICY_BACKPRESSURE => .backpressure,
        else => {
            _ = failDbStatusString(handle, .INVALID_ARGUMENT, "unknown replication policy: use ZOVA_REPLICATION_POLICY_INVALIDATE, _RETAIN or _BACKPRESSURE");
            return error.Refused;
        },
    };
    return .{
        .policy = policy,
        .copy_lag_limit_bytes = options.copy_lag_limit_bytes,
        .retention_limit_bytes = options.retention_limit_bytes,
        .min_cut_interval_ms = options.min_cut_interval_ms,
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

pub fn zova_standby_wait(request: ?*const zova_standby_wait_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    clearMessage(req.out_error_message);
    if (req.out_reached) |out| out.* = 0;
    const handle = standbyHandle(req.standby) orelse return failMessage(req.out_error_message, error.InvalidArgument);
    const token_bytes = req.token orelse return failMessage(req.out_error_message, error.InvalidArgument);
    const token = replication.Token.decode(&token_bytes.bytes) catch |err| return failMessage(req.out_error_message, err);
    const which: replication.Standby.Which = switch (req.which) {
        types.ZOVA_STANDBY_RECEIVED => .received,
        types.ZOVA_STANDBY_APPLIED => .applied,
        else => return failMessage(req.out_error_message, error.InvalidArgument),
    };
    const timeout: ?u32 = if (req.timeout_ms == types.ZOVA_STANDBY_WAIT_FOREVER) null else req.timeout_ms;
    // No `handle.mutex`: the wait must not block the receiving caller, and
    // after it returns it touches only the caller's outputs.
    const reached = handle.standby.wait(token, which, timeout) catch |err| return failMessage(req.out_error_message, err);
    if (req.out_reached) |out| out.* = @intFromBool(reached);
    return .OK;
}

pub fn zova_standby_promote(request: ?*const zova_standby_promote_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    clearMessage(req.out_error_message);
    if (req.out_position) |out| out.* = .{};
    const handle = standbyHandle(req.standby) orelse return failMessage(req.out_error_message, error.InvalidArgument);
    // Promotion closes the standby whatever its result, so the handle is
    // freed here too.
    handle.mutex.lock();
    const result = handle.standby.promote();
    handle.mutex.unlock();
    allocator.destroy(handle);
    const position = result catch |err| return failMessage(req.out_error_message, err);
    if (req.out_position) |out| out.* = positionToAbi(position);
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

pub fn zova_standby_open_prepared_records(standby: ?*zova_standby, out_count: ?*u32) callconv(.c) zova_status {
    const handle = standbyHandle(standby) orelse return .INVALID_ARGUMENT;
    const out = out_count orelse return .INVALID_ARGUMENT;
    handle.mutex.lock();
    defer handle.mutex.unlock();
    out.* = handle.standby.openPreparedRecords();
    return .OK;
}

pub fn zova_standby_open_prepared_xids(standby: ?*zova_standby, out_xids: ?[*]zova_prepared_xid, capacity: usize, out_count: ?*usize) callconv(.c) zova_status {
    const handle = standbyHandle(standby) orelse return .INVALID_ARGUMENT;
    const count = out_count orelse return .INVALID_ARGUMENT;
    count.* = 0;
    if (capacity != 0 and out_xids == null) return .INVALID_ARGUMENT;
    handle.mutex.lock();
    defer handle.mutex.unlock();
    const xids = handle.standby.openPreparedXids();
    const n = @min(xids.len, capacity);
    if (n != 0) for (xids[0..n], out_xids.?[0..n]) |xid, *out| {
        out.* = .{ .bytes = xid };
    };
    count.* = xids.len;
    return .OK;
}

pub fn positionToAbi(position: replication.Position) zova_replication_position {
    return .{ .history_id = std.fmt.bytesToHex(position.history_id, .lower), .k = position.k };
}
