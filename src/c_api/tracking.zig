//! Change-tracking entrypoints (#413): tracking tables, consumers, pages,
//! acknowledgements, maintenance and status (zova.Database's tracking
//! methods; docs/change-tracking.md).

const std = @import("std");
const zova = @import("../zova.zig");

const DatabaseHandle = @import("handles.zig").DatabaseHandle;
const allocator = @import("values.zig").allocator;
const failDb = @import("errors.zig").failDb;
const failDbStatusString = @import("errors.zig").failDbStatusString;
const lockDatabaseHandle = @import("handles.zig").lockDatabaseHandle;
const lockFailure = @import("handles.zig").lockFailure;
const okDb = @import("errors.zig").okDb;
const sized = @import("sized.zig");
const types = @import("types.zig");
const zova_database = types.zova_database;
const zova_status = types.zova_status;
const zova_sql_value = types.zova_sql_value;
const zova_tracking_budgets = types.zova_tracking_budgets;
const zova_tracking_entry = types.zova_tracking_entry;
const zova_tracking_page = types.zova_tracking_page;
const zova_tracking_status = types.zova_tracking_status;
const zova_tracking_consumer_status = types.zova_tracking_consumer_status;

fn budgetsFromAbi(b: zova_tracking_budgets) zova.Database.TrackingBudgets {
    return .{
        .keys = b.keys,
        .bytes = b.bytes,
        .retained_multiplier = if (b.retained_multiplier == 0) 2 else b.retained_multiplier,
        .reclaimable_multiplier = if (b.reclaimable_multiplier == 0) 1 else b.reclaimable_multiplier,
    };
}

fn expiryToAbi(reason: ?zova.Database.TrackingExpiryReason) u32 {
    return switch (reason orelse return types.ZOVA_TRACKING_EXPIRY_NONE) {
        .key_budget => types.ZOVA_TRACKING_EXPIRY_KEY_BUDGET,
        .byte_budget => types.ZOVA_TRACKING_EXPIRY_BYTE_BUDGET,
        .lag_limit => types.ZOVA_TRACKING_EXPIRY_LAG_LIMIT,
        .lease => types.ZOVA_TRACKING_EXPIRY_LEASE,
    };
}

fn text(value: ?[*:0]const u8) ?[]const u8 {
    return if (value) |v| std.mem.span(v) else null;
}

pub fn zova_database_track_table(request: ?*const types.zova_database_tracking_budgets_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const table = text(req.table) orelse return failDb(handle, error.InvalidArgument);
    handle.db.trackTable(table, budgetsFromAbi(req.budgets)) catch |err| return failDb(handle, err);
    return okDb(handle);
}

pub fn zova_database_untrack_table(db: ?*zova_database, table: ?[*:0]const u8) callconv(.c) zova_status {
    const handle = lockDatabaseHandle(db) orelse return lockFailure(db);
    defer handle.mutex.unlock();
    const name = text(table) orelse return failDb(handle, error.InvalidArgument);
    handle.db.untrackTable(name) catch |err| return failDb(handle, err);
    return okDb(handle);
}

pub fn zova_database_set_tracking_budgets(request: ?*const types.zova_database_tracking_budgets_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const table = text(req.table) orelse return failDb(handle, error.InvalidArgument);
    handle.db.setTrackingBudgets(table, budgetsFromAbi(req.budgets)) catch |err| return failDb(handle, err);
    return okDb(handle);
}

pub fn zova_database_register_tracking_consumer(request: ?*const types.zova_database_register_tracking_consumer_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    if (req.out_revision) |out| out.* = 0;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const table = text(req.table) orelse return failDb(handle, error.InvalidArgument);
    const consumer = text(req.consumer) orelse return failDb(handle, error.InvalidArgument);
    if (req.options.lag_limit < 0 or req.options.lease_ms < 0)
        return failDbStatusString(handle, .INVALID_ARGUMENT, "lag_limit and lease_ms must not be negative; 0 means no limit");
    const no_limit = std.math.maxInt(i64);
    const revision = handle.db.registerTrackingConsumer(table, consumer, .{
        .lag_limit = if (req.options.lag_limit == 0) no_limit else req.options.lag_limit,
        .lease_ms = if (req.options.lease_ms == 0) no_limit else req.options.lease_ms,
    }) catch |err| return failDb(handle, err);
    if (req.out_revision) |out| out.* = revision;
    return okDb(handle);
}

pub fn zova_database_unregister_tracking_consumer(request: ?*const types.zova_database_tracking_consumer_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const table = text(req.table) orelse return failDb(handle, error.InvalidArgument);
    const consumer = text(req.consumer) orelse return failDb(handle, error.InvalidArgument);
    handle.db.unregisterTrackingConsumer(table, consumer) catch |err| return failDb(handle, err);
    return okDb(handle);
}

pub fn zova_database_tracking_consumer_expiry(request: ?*const types.zova_database_tracking_consumer_expiry_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const out = req.out_expiry orelse return failDb(handle, error.InvalidArgument);
    out.* = types.ZOVA_TRACKING_EXPIRY_NONE;
    const table = text(req.table) orelse return failDb(handle, error.InvalidArgument);
    const consumer = text(req.consumer) orelse return failDb(handle, error.InvalidArgument);
    const reason = handle.db.trackingConsumerExpiry(table, consumer) catch |err| return failDb(handle, err);
    out.* = expiryToAbi(reason);
    return okDb(handle);
}

/// A page's memory: the engine's page and the C arrays, in its arena.
const PageBox = struct {
    page: zova.Database.TrackingPage,
};

fn valueToAbi(value: zova.Database.TrackingValue) zova_sql_value {
    return switch (value) {
        .null => .{ .value_type = .NULL },
        .integer => |v| .{ .value_type = .INTEGER, .int64_value = v },
        .real => |v| .{ .value_type = .FLOAT, .double_value = v },
        .text => |v| .{ .value_type = .TEXT, .data = v.ptr, .data_len = v.len },
        .blob => |v| .{ .value_type = .BLOB, .data = v.ptr, .data_len = v.len },
    };
}

fn valuesToAbi(arena: std.mem.Allocator, values: []const zova.Database.TrackingValue) ![*]const zova_sql_value {
    const out = try arena.alloc(zova_sql_value, @max(values.len, 1));
    for (values, out[0..values.len]) |v, *o| o.* = valueToAbi(v);
    return out.ptr;
}

fn pageToAbi(box: *PageBox) !zova_tracking_page {
    const page = &box.page;
    const arena = page.arena.allocator();
    const entries = try arena.alloc(zova_tracking_entry, @max(page.entries.len, 1));
    for (page.entries, entries[0..page.entries.len]) |e, *o| {
        o.* = .{ .revision = e.rev, .key = try valuesToAbi(arena, e.key), .key_len = e.key.len };
        switch (e.row) {
            .not_read => {},
            .present => |values| {
                o.row_state = types.ZOVA_TRACKING_ROW_PRESENT;
                o.row = try valuesToAbi(arena, values);
            },
            .deleted => o.row_state = types.ZOVA_TRACKING_ROW_DELETED,
        }
    }
    const columns = try arena.alloc([*:0]const u8, @max(page.columns.len, 1));
    for (page.columns, columns[0..page.columns.len]) |name, *o| o.* = (try arena.dupeSentinel(u8, name, 0)).ptr;
    return .{
        .entries = entries.ptr,
        .len = page.entries.len,
        .columns = columns.ptr,
        .column_count = page.columns.len,
        .cursor = page.cursor.ptr,
        .cursor_len = page.cursor.len,
        .ack_revision = page.ack_revision,
        .head = page.head,
        .reached_head = @intFromBool(page.reached_head),
        .internal = box,
    };
}

pub fn zova_database_read_tracking_page(request: ?*const types.zova_database_read_tracking_page_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const out = req.out_page orelse return failDb(handle, error.InvalidArgument);
    out.* = .{};
    const table = text(req.table) orelse return failDb(handle, error.InvalidArgument);
    const consumer = text(req.consumer) orelse return failDb(handle, error.InvalidArgument);
    if (req.cursor_len != 0 and req.cursor == null) return failDb(handle, error.InvalidArgument);
    const cursor: ?[]const u8 = if (req.cursor) |c| c[0..req.cursor_len] else null;
    const box = allocator.create(PageBox) catch |err| return failDb(handle, err);
    box.* = .{
        .page = handle.db.readTrackingPage(allocator, table, consumer, cursor, .{
            .limit = if (req.limit == 0) 1000 else req.limit,
            .rows = req.keys_only == 0,
        }) catch |err| {
            allocator.destroy(box);
            return failDb(handle, err);
        },
    };
    out.* = pageToAbi(box) catch |err| {
        box.page.deinit();
        allocator.destroy(box);
        return failDb(handle, err);
    };
    return okDb(handle);
}

pub fn zova_tracking_page_free(page: ?*zova_tracking_page) callconv(.c) void {
    const p = page orelse return;
    if (p.internal) |internal| {
        const box: *PageBox = @ptrCast(@alignCast(internal));
        box.page.deinit();
        allocator.destroy(box);
    }
    p.* = .{};
}

pub fn zova_database_acknowledge_tracking(request: ?*const types.zova_database_acknowledge_tracking_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const table = text(req.table) orelse return failDb(handle, error.InvalidArgument);
    const consumer = text(req.consumer) orelse return failDb(handle, error.InvalidArgument);
    handle.db.acknowledgeTracking(table, consumer, req.revision) catch |err| return failDb(handle, err);
    return okDb(handle);
}

pub fn zova_database_maintain_tracking(request: ?*const types.zova_database_maintain_tracking_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    if (req.out_more) |out| out.* = 0;
    const table = text(req.table) orelse return failDb(handle, error.InvalidArgument);
    const more = handle.db.maintainTracking(table) catch |err| return failDb(handle, err);
    if (req.out_more) |out| out.* = @intFromBool(more);
    return okDb(handle);
}

pub fn zova_database_reset_tracking(db: ?*zova_database, table: ?[*:0]const u8) callconv(.c) zova_status {
    const handle = lockDatabaseHandle(db) orelse return lockFailure(db);
    defer handle.mutex.unlock();
    const name = text(table) orelse return failDb(handle, error.InvalidArgument);
    handle.db.resetTracking(name) catch |err| return failDb(handle, err);
    return okDb(handle);
}

/// What a status owns: the consumer array, its elements and every string.
const StatusBox = struct {
    arena: std.heap.ArenaAllocator,

    fn destroy(box: *StatusBox) void {
        const gpa = box.arena.child_allocator;
        box.arena.deinit();
        gpa.destroy(box);
    }
};

fn statusToAbi(gpa: std.mem.Allocator, st: *const zova.Database.TrackingStatus) std.mem.Allocator.Error!zova_tracking_status {
    const box = try gpa.create(StatusBox);
    box.* = .{ .arena = .init(gpa) };
    errdefer box.destroy();
    const arena = box.arena.allocator();
    const consumers = try arena.alloc(*const zova_tracking_consumer_status, st.consumers.len);
    for (st.consumers, consumers) |con, *slot| {
        const element = try arena.create(zova_tracking_consumer_status);
        element.* = .{
            .name = (try arena.dupeSentinel(u8, con.name, 0)).ptr,
            .revision = con.pos,
            .lag = con.lag,
            .expiry = expiryToAbi(con.expired),
            .stale = @intFromBool(con.stale),
        };
        slot.* = element;
    }
    return .{
        .id = st.id,
        .table = if (st.name) |n| (try arena.dupeSentinel(u8, n, 0)).ptr else null,
        .incarnation = st.incarnation,
        .head = st.head,
        .floor = st.floor,
        .rows_retained = st.rows_retained,
        .bytes_retained = st.bytes_retained,
        .rows_reclaimable = st.rows_reclaimable,
        .bytes_reclaimable = st.bytes_reclaimable,
        .budgets = .{
            .keys = st.budgets.keys,
            .bytes = st.budgets.bytes,
            .retained_multiplier = st.budgets.retained_multiplier,
            .reclaimable_multiplier = st.budgets.reclaimable_multiplier,
        },
        .enforcement_behind = @intFromBool(st.enforcement_behind),
        .oversized_revision = @intFromBool(st.oversized_revision),
        .refused = st.refused,
        .physical_pages = st.physical_pages orelse -1,
        .consumers = if (consumers.len == 0) null else consumers.ptr,
        .consumer_count = consumers.len,
        .internal = box,
    };
}

pub fn zova_database_tracking_status(request: ?*const types.zova_database_tracking_status_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const out = req.out_status orelse return failDb(handle, error.InvalidArgument);
    const size = sized.callerSize(zova_tracking_status, out) orelse return failDbStatusString(handle, .INVALID_ARGUMENT, sized.refusal(zova_tracking_status));
    sized.write(zova_tracking_status, out, size, .{});
    const table = text(req.table) orelse return failDb(handle, error.InvalidArgument);
    var st = handle.db.trackingStatus(allocator, table, .{ .physical_pages = req.physical_pages != 0 }) catch |err| return failDb(handle, err);
    defer st.deinit(allocator);
    sized.write(zova_tracking_status, out, size, statusToAbi(allocator, &st) catch |err| return failDb(handle, err));
    return okDb(handle);
}

pub fn zova_tracking_status_free(status: ?*zova_tracking_status) callconv(.c) void {
    const s = status orelse return;
    // A struct without a served size never held a status.
    const size = sized.callerSize(zova_tracking_status, s) orelse return;
    if (s.internal) |internal| {
        const box: *StatusBox = @ptrCast(@alignCast(internal));
        box.destroy();
    }
    sized.write(zova_tracking_status, s, size, .{});
}

test "a tracking status is released whole, also when memory runs out" {
    const Build = struct {
        fn run(gpa: std.mem.Allocator, st: *const zova.Database.TrackingStatus) !void {
            const out = try statusToAbi(gpa, st);
            const box: *StatusBox = @ptrCast(@alignCast(out.internal.?));
            defer box.destroy();
            try std.testing.expectEqual(st.consumers.len, out.consumer_count);
            try std.testing.expectEqual(st.consumers.len == 0, out.consumers == null);
            for (st.consumers, 0..) |con, i| {
                const element = out.consumers.?[i];
                try std.testing.expectEqual(@as(u32, @sizeOf(zova_tracking_consumer_status)), element.struct_size);
                try std.testing.expectEqualStrings(con.name, std.mem.span(element.name.?));
            }
        }
    };
    var consumers: [40]zova.Database.TrackingConsumer = undefined;
    for (&consumers) |*con| con.* = .{ .name = @constCast("a consumer with a name of some length"), .pos = 1, .lag = 2, .expired = null, .stale = false };
    var st: zova.Database.TrackingStatus = undefined;
    st = std.mem.zeroInit(zova.Database.TrackingStatus, .{ .name = @constCast("rows"), .consumers = &consumers });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Build.run, .{&st});
    st.consumers = &.{};
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Build.run, .{&st});
}
