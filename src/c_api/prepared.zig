//! C ABI for prepared transactions (#410): a participant's side of a
//! two-phase commit run by an external coordinator. See include/zova.h and
//! docs/concurrency.md, "Prepared transactions".

const std = @import("std");
const zova = @import("../zova.zig");

const failDb = @import("errors.zig").failDb;
const failDbStatusString = @import("errors.zig").failDbStatusString;
const lockDatabaseHandle = @import("handles.zig").lockDatabaseHandle;
const lockFailure = @import("handles.zig").lockFailure;
const lockParentHandle = @import("handles.zig").lockParentHandle;
const okDb = @import("errors.zig").okDb;
const sized = @import("sized.zig");
const types = @import("types.zig");
const zova_database = types.zova_database;
const zova_database_begin_preparable_request = types.zova_database_begin_preparable_request;
const zova_prepared_member = types.zova_prepared_member;
const zova_prepared_resolution = types.zova_prepared_resolution;
const zova_prepared_transaction = types.zova_prepared_transaction;
const zova_prepared_xid = types.zova_prepared_xid;
const zova_replication_token = types.zova_replication_token;
const zova_status = types.zova_status;

/// The most members a preparable transaction can name: main and every
/// bound-store slot, each at most once per list.
const max_members = 1 + zova.max_bound_store_slot;

fn member(raw: zova_prepared_member) ?zova.PreparedMember {
    const kind: zova.StoreKind = switch (raw.member) {
        types.ZOVA_PROGRESS_MEMBER_MAIN => return .main,
        types.ZOVA_PROGRESS_MEMBER_OBJECT_STORE => .object,
        types.ZOVA_PROGRESS_MEMBER_VECTOR_STORE => .vector,
        types.ZOVA_PROGRESS_MEMBER_GRAPH_STORE => .graph,
        else => return null,
    };
    const name = if (raw.name) |value| std.mem.span(value) else zova.default_store_name;
    return .{ .store = .{ .kind = kind, .name = name } };
}

fn members(raw: ?[*]const zova_prepared_member, count: usize, out: *[max_members]zova.PreparedMember) ?[]const zova.PreparedMember {
    if (count == 0) return out[0..0];
    if (count > max_members) return null;
    const items = raw orelse return null;
    for (items[0..count], out[0..count]) |item, *slot| slot.* = member(item) orelse return null;
    return out[0..count];
}

pub fn zova_database_begin_preparable(request: ?*const zova_database_begin_preparable_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockParentHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    var read_buffer: [max_members]zova.PreparedMember = undefined;
    var write_buffer: [max_members]zova.PreparedMember = undefined;
    const reads = members(req.reads, req.read_count, &read_buffer) orelse return failDb(handle, error.InvalidArgument);
    const writes = members(req.writes, req.write_count, &write_buffer) orelse return failDb(handle, error.InvalidArgument);
    handle.db.beginPreparable(.{ .reads = reads, .writes = writes }) catch |err| return failDb(handle, err);
    return okDb(handle);
}

/// A `token_state` and its token.
const Token = struct {
    state: u32,
    token: zova_replication_token = .{},

    /// Also what a failed call reports: 0 would claim that the set has no
    /// history, which a failure does not show.
    const unavailable: Token = .{ .state = types.ZOVA_PREPARED_TOKEN_UNAVAILABLE };
};

/// R5 (#418), until the engine returns tokens: a set without a history has
/// none to give; any other has one that this build cannot name.
fn placeholderToken(db: *const zova.Database) Token {
    if (@hasField(zova.PreparedResolution, "token")) @compileError("the engine returns prepare and resolution tokens: use them");
    return if (db.replicationEnabled()) .unavailable else .{ .state = types.ZOVA_PREPARED_TOKEN_NOT_REPLICATED };
}

pub fn zova_database_prepare_transaction(db: ?*zova_database, xid: ?*const zova_prepared_xid, out_token: ?*zova_replication_token, out_token_state: ?*u32) callconv(.c) zova_status {
    if (out_token) |out| out.* = .{};
    if (out_token_state) |out| out.* = Token.unavailable.state;
    const handle = lockParentHandle(db) orelse return lockFailure(db);
    defer handle.mutex.unlock();
    // A NULL id is an all-zero one: InvalidArgument, and the transaction
    // ends as on any failed prepare.
    const bytes: zova.PreparedXid = if (xid) |id| id.bytes else @splat(0);
    handle.db.prepareTransaction(bytes) catch |err| return failDb(handle, err);
    const token = placeholderToken(&handle.db);
    if (out_token) |out| out.* = token.token;
    if (out_token_state) |out| out.* = token.state;
    return okDb(handle);
}

fn decision(raw: u32) ?zova.PreparedDecision {
    return switch (raw) {
        types.ZOVA_PREPARED_COMMIT => .commit,
        types.ZOVA_PREPARED_ABORT => .abort,
        else => null,
    };
}

fn outcomeCode(outcome: zova.PreparedOutcome) u32 {
    return switch (outcome) {
        .unknown => types.ZOVA_PREPARED_OUTCOME_UNKNOWN,
        .prepared => types.ZOVA_PREPARED_OUTCOME_PREPARED,
        .committed => types.ZOVA_PREPARED_OUTCOME_COMMITTED,
        .aborted => types.ZOVA_PREPARED_OUTCOME_ABORTED,
    };
}

pub fn zova_database_resolve_prepared(db: ?*zova_database, xid: ?*const zova_prepared_xid, decision_code: u32, out_resolution: ?*zova_prepared_resolution) callconv(.c) zova_status {
    const handle = lockDatabaseHandle(db) orelse return lockFailure(db);
    defer handle.mutex.unlock();
    // A refused size must leave the transaction as it was.
    const size = if (out_resolution) |out|
        sized.callerSize(zova_prepared_resolution, out) orelse return failDbStatusString(handle, .INVALID_ARGUMENT, sized.refusal(zova_prepared_resolution))
    else
        0;
    if (out_resolution) |out| sized.write(zova_prepared_resolution, out, size, .{ .token_state = Token.unavailable.state });
    const id = xid orelse return failDb(handle, error.InvalidArgument);
    const which = decision(decision_code) orelse return failDb(handle, error.InvalidArgument);
    const resolution = handle.db.resolvePrepared(id.bytes, which) catch |err| return failDb(handle, err);
    const token = placeholderToken(&handle.db);
    if (out_resolution) |out| sized.write(zova_prepared_resolution, out, size, .{
        .outcome = outcomeCode(resolution.outcome),
        .recorded = @intFromBool(resolution.recorded),
        .token_state = token.state,
        .token = token.token,
    });
    return okDb(handle);
}

pub fn zova_database_prepared_outcome(db: ?*zova_database, xid: ?*const zova_prepared_xid, out_outcome: ?*u32) callconv(.c) zova_status {
    const handle = lockDatabaseHandle(db) orelse return lockFailure(db);
    defer handle.mutex.unlock();
    const out = out_outcome orelse return failDb(handle, error.InvalidArgument);
    out.* = types.ZOVA_PREPARED_OUTCOME_UNKNOWN;
    const id = xid orelse return failDb(handle, error.InvalidArgument);
    out.* = outcomeCode(handle.db.preparedOutcome(id.bytes) catch |err| return failDb(handle, err));
    return okDb(handle);
}

pub fn zova_database_forget_prepared(db: ?*zova_database, xid: ?*const zova_prepared_xid, out_forgotten: ?*u8) callconv(.c) zova_status {
    const handle = lockDatabaseHandle(db) orelse return lockFailure(db);
    defer handle.mutex.unlock();
    if (out_forgotten) |out| out.* = 0;
    const id = xid orelse return failDb(handle, error.InvalidArgument);
    const forgotten = handle.db.forgetPrepared(id.bytes) catch |err| return failDb(handle, err);
    if (out_forgotten) |out| out.* = @intFromBool(forgotten);
    return okDb(handle);
}

pub fn zova_database_prepared_list(db: ?*zova_database, out_transactions: ?[*]zova_prepared_transaction, capacity: usize, out_count: ?*usize) callconv(.c) zova_status {
    const handle = lockDatabaseHandle(db) orelse return lockFailure(db);
    defer handle.mutex.unlock();
    const count = out_count orelse return failDb(handle, error.InvalidArgument);
    count.* = 0;
    if (capacity != 0 and out_transactions == null) return failDb(handle, error.InvalidArgument);
    const listed = handle.db.preparedTransactions(std.heap.c_allocator) catch |err| return failDb(handle, err);
    defer std.heap.c_allocator.free(listed);
    const n = @min(listed.len, capacity);
    if (n != 0) for (listed[0..n], out_transactions.?[0..n]) |entry, *out| {
        out.* = .{ .xid = .{ .bytes = entry.xid }, .installed = @intFromBool(entry.installed) };
    };
    count.* = listed.len;
    return okDb(handle);
}
