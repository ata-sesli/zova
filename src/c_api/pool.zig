//! Pool entrypoints: up to 64 writers and N
//! read-only readers, checked out by caller threads (pool.zig holds the
//! shared checkout logic).

const std = @import("std");
const zova = @import("../zova.zig");
const pool_impl = @import("../pool.zig");

const DatabaseHandle = @import("handles.zig").DatabaseHandle;
const databaseAbi = @import("handles.zig").databaseAbi;
const PoolHandle = @import("handles.zig").PoolHandle;
const SubscriptionHandle = @import("handles.zig").SubscriptionHandle;
const ZOVA_OPEN_READ_ONLY = @import("types.zig").ZOVA_OPEN_READ_ONLY;
const ZOVA_POOL_WAIT_FOREVER = @import("types.zig").ZOVA_POOL_WAIT_FOREVER;
const allocator = @import("values.zig").allocator;
const bundlePathSlices = @import("extensions.zig").bundlePathSlices;
const clearLastError = @import("errors.zig").clearLastError;
const clearMessage = @import("errors.zig").clearMessage;
const databaseHandleRaw = @import("handles.zig").databaseHandleRaw;
const deinitSqlFunctionRegistrations = @import("sql_functions.zig").deinitSqlFunctionRegistrations;
const failDbStatusString = @import("errors.zig").failDbStatusString;
const failMessage = @import("errors.zig").failMessage;
const failOpenMessage = @import("errors.zig").failOpenMessage;
const failMessageStatusString = @import("errors.zig").failMessageStatusString;
const objectCompressionFromAbi = @import("values.zig").objectCompressionFromAbi;
const pluginSlice = @import("database.zig").pluginSlice;
const detachViews = @import("handles.zig").detachViews;
const lockFailure = @import("handles.zig").lockFailure;
const poolHandle = @import("handles.zig").poolHandle;
const refuseView = @import("handles.zig").refuseView;
const storeViewHandle = @import("handles.zig").storeViewHandle;
const registerSqlFunctionOnHandles = @import("sql_functions.zig").registerSqlFunctionOnHandles;
const trustStoreOptions = @import("extensions.zig").trustStoreOptions;
const zova_database = @import("types.zig").zova_database;
const zova_pool = @import("types.zig").zova_pool;
const zova_pool_acquire_request = @import("types.zig").zova_pool_acquire_request;
const zova_pool_listen_request = @import("types.zig").zova_pool_listen_request;
const zova_pool_open_request = @import("types.zig").zova_pool_open_request;
const zova_pool_register_function_request = @import("types.zig").zova_pool_register_function_request;
const zova_pool_release_request = @import("types.zig").zova_pool_release_request;
const zova_pool_set_object_compression_request = @import("types.zig").zova_pool_set_object_compression_request;
const zova_status = @import("types.zig").zova_status;

pub fn zova_pool_open(request: ?*const zova_pool_open_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    clearMessage(req.out_error_message);
    const out = req.out_pool orelse return failMessage(req.out_error_message, error.InvalidArgument);
    out.* = null;
    const path_z = req.path orelse return failMessage(req.out_error_message, error.InvalidArgument);
    const path = std.mem.span(path_z);
    if ((req.flags & ~ZOVA_OPEN_READ_ONLY) != 0) return failMessage(req.out_error_message, error.InvalidArgument);
    pool_impl.validatePath(path) catch return failMessageStatusString(
        req.out_error_message,
        .INVALID_ARGUMENT,
        "a pool needs a database file: an in-memory database belongs to one connection",
    );
    const reader_count = pool_impl.resolveReaderCount(req.reader_count) catch return failMessageStatusString(
        req.out_error_message,
        .INVALID_ARGUMENT,
        "reader_count must be at most 64",
    );
    const writer_count = pool_impl.resolveWriterCount(req.writer_count) catch return failMessageStatusString(
        req.out_error_message,
        .INVALID_ARGUMENT,
        pool_impl.writer_count_message,
    );
    const busy_timeout_ms = pool_impl.resolveBusyTimeout(req.busy_timeout_ms) catch |err| return failMessage(req.out_error_message, err);
    const read_only = (req.flags & ZOVA_OPEN_READ_ONLY) != 0;

    const bundle_paths = bundlePathSlices(allocator, req.extension_bundle_paths, req.extension_bundle_count) catch |err| {
        return failMessage(req.out_error_message, err);
    };
    defer allocator.free(bundle_paths);
    const plugins = pluginSlice(req.plugins, req.plugin_count) catch |err| return failMessage(req.out_error_message, err);

    const pool = allocator.create(PoolHandle) catch |err| return failMessage(req.out_error_message, err);
    pool.* = .{
        .checkout = pool_impl.Checkout.init(reader_count, writer_count),
        .writers = allocator.alloc(*DatabaseHandle, writer_count) catch |err| {
            allocator.destroy(pool);
            return failMessage(req.out_error_message, err);
        },
        .readers = &.{},
    };
    pool.readers = allocator.alloc(*DatabaseHandle, reader_count) catch |err| {
        allocator.free(pool.writers);
        allocator.destroy(pool);
        return failMessage(req.out_error_message, err);
    };

    var registry = zova.bundledExtensionRegistry();
    if (bundle_paths.len != 0 or plugins.len != 0) {
        pool.dynamic_extensions = zova.DynamicExtensionSet.loadWithPlugins(
            allocator,
            bundle_paths,
            trustStoreOptions(req.trust_store_path),
            plugins,
        ) catch |err| {
            destroyPool(pool, 0);
            return failMessage(req.out_error_message, err);
        };
        pool.extension_registry = zova.DynamicExtensionOwnedRegistry.init(allocator, &.{
            zova.bundledExtensionRegistry(),
            pool.dynamic_extensions.?.registry(),
        }) catch |err| {
            destroyPool(pool, 0);
            return failMessage(req.out_error_message, err);
        };
        registry = pool.extension_registry.?.registry();
    }

    // Members open in order: writer 0, 1, ..., then reader 0, 1, ...
    var opened: usize = 0;
    while (opened < writer_count + reader_count) : (opened += 1) {
        const is_writer = opened < writer_count;
        var db = pool_impl.openMember(path, if (is_writer) .writer else .reader, read_only, busy_timeout_ms, registry) catch |err| {
            destroyPool(pool, opened);
            return failOpenMessage(req.out_error_message, err);
        };
        if (opened == 0) pool_impl.checkWriterCount(&db, writer_count) catch {
            db.deinit();
            destroyPool(pool, opened);
            return failMessageStatusString(req.out_error_message, .INVALID_ARGUMENT, pool_impl.writer_count_message);
        };
        const handle = allocator.create(DatabaseHandle) catch |err| {
            db.deinit();
            destroyPool(pool, opened);
            return failMessage(req.out_error_message, err);
        };
        handle.* = .{
            .db = db,
            .pool = pool,
            .pool_slot = @intCast(if (is_writer) opened else opened - writer_count),
            .pool_writer = is_writer,
            .pool_idle = true,
        };
        pool_impl.shareNotifications(&handle.db, &pool.subscriptions);
        if (is_writer) pool.writers[opened] = handle else pool.readers[opened - writer_count] = handle;
    }
    out.* = @ptrCast(pool);
    return .OK;
}

/// Close the first `opened` members, then free the pool. The readers, which
/// are opened last, close first: only a read-write handle that closes last
/// copies the `-wal` files into the database files and deletes them.
fn destroyPool(pool: *PoolHandle, opened: usize) void {
    var index = opened;
    while (index > 0) {
        index -= 1;
        const handle = pool.member(index);
        handle.mutex.lock();
        clearLastError(handle);
        detachViews(handle);
        handle.db.deinit();
        deinitSqlFunctionRegistrations(handle);
        handle.mutex.unlock();
        allocator.destroy(handle);
    }
    pool.subscriptions.deinit();
    if (pool.extension_registry) |*registry| registry.deinit();
    if (pool.dynamic_extensions) |*dynamic_extensions| dynamic_extensions.deinit();
    allocator.free(pool.writers);
    allocator.free(pool.readers);
    allocator.destroy(pool);
}

pub fn zova_pool_close(pool_ptr: ?*zova_pool) callconv(.c) zova_status {
    const pool = poolHandle(pool_ptr) orelse return .INVALID_ARGUMENT;
    pool.checkout.lockIdle() catch return .MISUSE;
    if (pool.live_subscriptions.load(.acquire) != 0) {
        pool.checkout.unlockIdle();
        return .MISUSE;
    }
    // Every handle is back, release refused handles with live children, and
    // no pool subscription is open, so nothing else refers to the members.
    // The checkout lock is never released: the pool is freed below.
    destroyPool(pool, pool.memberCount());
    return .OK;
}

pub fn zova_pool_listen(request: ?*const zova_pool_listen_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const pool = poolHandle(req.pool) orelse return .INVALID_ARGUMENT;
    const out = req.out_subscription orelse return .INVALID_ARGUMENT;
    out.* = null;
    const channel = req.channel orelse return .INVALID_ARGUMENT;
    var subscription = pool.subscriptions.listen(std.mem.span(channel)) catch |err| return failMessage(null, err);
    const handle = allocator.create(SubscriptionHandle) catch |err| {
        subscription.deinit();
        return failMessage(null, err);
    };
    handle.* = .{ .parent = .{ .pool = pool }, .subscription = subscription };
    _ = pool.live_subscriptions.fetchAdd(1, .acq_rel);
    out.* = @ptrCast(handle);
    return .OK;
}

pub fn zova_pool_reader_count(pool_ptr: ?*zova_pool, out_count: ?*u32) callconv(.c) zova_status {
    const pool = poolHandle(pool_ptr) orelse return .INVALID_ARGUMENT;
    const out = out_count orelse return .INVALID_ARGUMENT;
    out.* = @intCast(pool.readers.len);
    return .OK;
}

pub fn zova_pool_writer_count(pool_ptr: ?*zova_pool, out_count: ?*u32) callconv(.c) zova_status {
    const pool = poolHandle(pool_ptr) orelse return .INVALID_ARGUMENT;
    const out = out_count orelse return .INVALID_ARGUMENT;
    out.* = @intCast(pool.writers.len);
    return .OK;
}

fn checkoutTimeout(timeout_ms: u32) pool_impl.Timeout {
    return if (timeout_ms == ZOVA_POOL_WAIT_FOREVER) null else timeout_ms;
}

fn handOut(handle: *DatabaseHandle, out: *?*zova_database) zova_status {
    handle.mutex.lock();
    defer handle.mutex.unlock();
    std.debug.assert(handle.pool_idle);
    handle.pool_idle = false;
    clearLastError(handle);
    out.* = databaseAbi(handle);
    return .OK;
}

pub fn zova_pool_acquire_reader(request: ?*const zova_pool_acquire_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const pool = poolHandle(req.pool) orelse return .INVALID_ARGUMENT;
    const out = req.out_db orelse return .INVALID_ARGUMENT;
    out.* = null;
    const slot = pool.checkout.acquireReader(checkoutTimeout(req.timeout_ms)) catch return .BUSY;
    return handOut(pool.readers[slot], out);
}

pub fn zova_pool_acquire_writer(request: ?*const zova_pool_acquire_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const pool = poolHandle(req.pool) orelse return .INVALID_ARGUMENT;
    const out = req.out_db orelse return .INVALID_ARGUMENT;
    out.* = null;
    const slot = pool.checkout.acquireWriter(checkoutTimeout(req.timeout_ms)) catch return .BUSY;
    return handOut(pool.writers[slot], out);
}

pub fn zova_pool_release(request: ?*const zova_pool_release_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const pool = poolHandle(req.pool) orelse return .INVALID_ARGUMENT;
    const handle = databaseHandleRaw(req.db) orelse {
        if (storeViewHandle(req.db)) |view| _ = refuseView(view);
        return lockFailure(req.db);
    };
    if (handle.pool != pool) return .INVALID_ARGUMENT;
    handle.mutex.lock();
    if (handle.pool_idle) {
        handle.mutex.unlock();
        return .MISUSE;
    }
    if (handle.live_statements != 0 or handle.live_writers != 0 or handle.live_readers != 0 or handle.live_subscriptions != 0 or handle.live_index_builds != 0 or handle.fresh_build_active) {
        defer handle.mutex.unlock();
        var message_buffer: [256]u8 = undefined;
        const message = std.fmt.bufPrint(
            &message_buffer,
            "cannot release a pool handle with live child handles: {d} statements, {d} object writers, {d} object readers, {d} subscriptions, {d} index builds, fresh build active={}",
            .{ handle.live_statements, handle.live_writers, handle.live_readers, handle.live_subscriptions, handle.live_index_builds, handle.fresh_build_active },
        ) catch "cannot release a pool handle with live child handles";
        return failDbStatusString(handle, .MISUSE, message);
    }
    pool_impl.resetForRelease(&handle.db);
    clearLastError(handle);
    handle.pool_idle = true;
    const slot = handle.pool_slot;
    const is_writer = handle.pool_writer;
    handle.mutex.unlock();
    if (is_writer) pool.checkout.releaseWriter(slot) else pool.checkout.releaseReader(slot);
    return .OK;
}

/// Hold every member idle and locked for a pool-wide change.
fn lockAllIdle(pool: *PoolHandle) bool {
    pool.checkout.lockIdle() catch return false;
    for (0..pool.memberCount()) |index| pool.member(index).mutex.lock();
    return true;
}

fn unlockAllIdle(pool: *PoolHandle) void {
    for (0..pool.memberCount()) |index| pool.member(index).mutex.unlock();
    pool.checkout.unlockIdle();
}

pub fn zova_pool_register_function(request: ?*const zova_pool_register_function_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const pool = poolHandle(req.pool) orelse return .INVALID_ARGUMENT;
    if (!lockAllIdle(pool)) return .MISUSE;
    defer unlockAllIdle(pool);
    var members: [pool_impl.max_reader_count + pool_impl.max_writer_count]*DatabaseHandle = undefined;
    for (0..pool.memberCount()) |index| members[index] = pool.member(index);
    return registerSqlFunctionOnHandles(members[0..pool.memberCount()], req);
}

pub fn zova_pool_set_object_compression(request: ?*const zova_pool_set_object_compression_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const pool = poolHandle(req.pool) orelse return .INVALID_ARGUMENT;
    const compression = objectCompressionFromAbi(req.compression) orelse return .INVALID_ARGUMENT;
    if (!lockAllIdle(pool)) return .MISUSE;
    defer unlockAllIdle(pool);
    for (0..pool.memberCount()) |index| pool.member(index).db.setObjectCompression(compression);
    return .OK;
}
