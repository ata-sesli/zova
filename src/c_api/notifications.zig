//! Notification subscription and delivery entrypoint implementations.

const std = @import("std");

const SubscriptionHandle = @import("handles.zig").SubscriptionHandle;
const allocator = @import("values.zig").allocator;
const bytesConst = @import("values.zig").bytesConst;
const lockDatabaseHandle = @import("handles.zig").lockDatabaseHandle;
const lockFailure = @import("handles.zig").lockFailure;
const lockDatabaseCall = @import("handles.zig").lockDatabaseCall;
const failDb = @import("errors.zig").failDb;
const failMessage = @import("errors.zig").failMessage;
const fillNotification = @import("results.zig").fillNotification;
const okDb = @import("errors.zig").okDb;
const subscriptionHandle = @import("handles.zig").subscriptionHandle;
const zova_database_listen_request = @import("types.zig").zova_database_listen_request;
const zova_database_notify_request = @import("types.zig").zova_database_notify_request;
const zova_notification_free = @import("results.zig").zova_notification_free;
const zova_status = @import("types.zig").zova_status;
const zova_subscription = @import("types.zig").zova_subscription;
const zova_subscription_try_receive_request = @import("types.zig").zova_subscription_try_receive_request;

pub fn zova_database_notify(request: ?*const zova_database_notify_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const channel = req.channel orelse return failDb(handle, error.InvalidArgument);
    const payload = bytesConst(req.payload, req.payload_len) orelse return failDb(handle, error.InvalidArgument);
    handle.db.notify(std.mem.span(channel), payload) catch |err| return failDb(handle, err);
    return okDb(handle);
}

pub fn zova_database_listen(request: ?*const zova_database_listen_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const channel = req.channel orelse return failDb(handle, error.InvalidArgument);
    const out = req.out_subscription orelse return failDb(handle, error.InvalidArgument);
    out.* = null;

    const subscription = handle.db.listen(std.mem.span(channel)) catch |err| return failDb(handle, err);
    const subscription_handle = allocator.create(SubscriptionHandle) catch |err| {
        var cleanup = subscription;
        cleanup.deinit();
        return failDb(handle, err);
    };
    subscription_handle.* = .{ .parent = .{ .db = handle }, .subscription = subscription };
    handle.live_subscriptions += 1;
    out.* = @ptrCast(subscription_handle);
    return okDb(handle);
}

pub fn zova_subscription_try_receive(request: ?*const zova_subscription_try_receive_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = subscriptionHandle(req.subscription) orelse return .INVALID_ARGUMENT;
    switch (handle.parent) {
        .db => |db| {
            lockDatabaseCall(db);
            defer db.mutex.unlock();
            receive(handle, req) catch |err| return failDb(db, err);
            return okDb(db);
        },
        .pool => {
            receive(handle, req) catch |err| return failMessage(null, err);
            return .OK;
        },
    }
}

fn receive(handle: *SubscriptionHandle, req: *const zova_subscription_try_receive_request) !void {
    const out_notification = req.out_notification orelse return error.InvalidArgument;
    const out_has_notification = req.out_has_notification orelse return error.InvalidArgument;

    zova_notification_free(out_notification);
    out_has_notification.* = 0;
    var notification = try handle.subscription.tryReceive(allocator);
    if (notification) |*value| {
        defer value.deinit(allocator);
        try fillNotification(out_notification, value.*);
        out_has_notification.* = 1;
    }
}

pub fn zova_subscription_close(subscription: ?*zova_subscription) callconv(.c) zova_status {
    const handle = subscriptionHandle(subscription) orelse return .INVALID_ARGUMENT;
    switch (handle.parent) {
        .db => |db_handle| {
            lockDatabaseCall(db_handle);
            defer db_handle.mutex.unlock();
            handle.subscription.deinit();
            std.debug.assert(db_handle.live_subscriptions > 0);
            db_handle.live_subscriptions -= 1;
            allocator.destroy(handle);
            return okDb(db_handle);
        },
        .pool => |pool| {
            handle.subscription.deinit();
            allocator.destroy(handle);
            const previous = pool.live_subscriptions.fetchSub(1, .release);
            std.debug.assert(previous > 0);
            return .OK;
        },
    }
}
