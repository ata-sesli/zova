//! Online index build entrypoints (#419): start, resume and cancel a build,
//! step it, read its progress and violation, and list builds' durable
//! status (zova.Database's index build methods; docs/online-index.md).

const std = @import("std");
const zova = @import("../zova.zig");

const DatabaseHandle = @import("handles.zig").DatabaseHandle;
const allocator = @import("values.zig").allocator;
const failDb = @import("errors.zig").failDb;
const failDbStatusString = @import("errors.zig").failDbStatusString;
const lockDatabaseCall = @import("handles.zig").lockDatabaseCall;
const lockDatabaseCallInTurn = @import("handles.zig").lockDatabaseCallInTurn;
const lockDatabaseHandle = @import("handles.zig").lockDatabaseHandle;
const lockFailure = @import("handles.zig").lockFailure;
const okDb = @import("errors.zig").okDb;
const sized = @import("sized.zig");
const types = @import("types.zig");
const zova_index_build = types.zova_index_build;
const zova_index_build_list = types.zova_index_build_list;
const zova_index_build_options = types.zova_index_build_options;
const zova_index_build_progress = types.zova_index_build_progress;
const zova_index_build_status = types.zova_index_build_status;
const zova_index_build_violation = types.zova_index_build_violation;
const zova_status = types.zova_status;

const Database = zova.Database;

/// A build handle: the Zig handle and its parent. Calls serialize through
/// the parent database mutex, which a step holds throughout.
pub const IndexBuildHandle = struct {
    db: *DatabaseHandle,
    build: *Database.IndexBuild,
};

fn buildHandle(build: ?*zova_index_build) ?*IndexBuildHandle {
    const ptr = build orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn text(value: ?[*:0]const u8) ?[]const u8 {
    return if (value) |v| std.mem.span(v) else null;
}

const bad_options = "max_duty_percent must be 1 to 100 (0 selects the default), and budgets without keys must be all 0";

fn optionsFromAbi(handle: *DatabaseHandle, options: ?*const zova_index_build_options) error{Refused}!Database.IndexBuildOptions {
    var out: Database.IndexBuildOptions = .{};
    const o = sized.read(zova_index_build_options, options orelse return out) catch |err| return refuseOptions(handle, switch (err) {
        error.Size => sized.refusal(zova_index_build_options),
        error.UnknownFields => sized.unknownFields(zova_index_build_options),
    });
    if (o.max_duty_percent > 100) return refuseOptions(handle, bad_options);
    // Keys 0 selects the default budgets, all of them.
    if (o.budgets.keys == 0 and (o.budgets.bytes != 0 or o.budgets.retained_multiplier != 0 or o.budgets.reclaimable_multiplier != 0)) return refuseOptions(handle, bad_options);
    if (o.batch_budget_us != 0) out.batch_budget_us = o.batch_budget_us;
    if (o.max_duty_percent != 0) out.max_duty_percent = @intCast(o.max_duty_percent);
    if (o.max_snapshots != 0) out.max_snapshots = o.max_snapshots;
    if (o.budgets.keys != 0) out.budgets = .{
        .keys = o.budgets.keys,
        .bytes = o.budgets.bytes,
        .retained_multiplier = if (o.budgets.retained_multiplier == 0) 2 else o.budgets.retained_multiplier,
        .reclaimable_multiplier = if (o.budgets.reclaimable_multiplier == 0) 1 else o.budgets.reclaimable_multiplier,
    };
    return out;
}

fn refuseOptions(handle: *DatabaseHandle, message: []const u8) error{Refused} {
    _ = failDbStatusString(handle, .INVALID_ARGUMENT, message);
    return error.Refused;
}

fn violationAt(at: Database.IndexBuildViolation.At) u32 {
    return switch (at) {
        .early => types.ZOVA_INDEX_VIOLATION_EARLY,
        .scan => types.ZOVA_INDEX_VIOLATION_SCAN,
        .late => types.ZOVA_INDEX_VIOLATION_LATE,
    };
}

/// A violation's C copy: the literals, NUL-terminated, in an arena.
const ViolationBox = struct {
    arena: std.heap.ArenaAllocator,
};

fn violationToAbi(v: Database.IndexBuildViolation) !zova_index_build_violation {
    const box = try allocator.create(ViolationBox);
    box.* = .{ .arena = .init(allocator) };
    errdefer {
        box.arena.deinit();
        allocator.destroy(box);
    }
    const arena = box.arena.allocator();
    const key = try arena.alloc([*:0]const u8, @max(v.key.len, 1));
    for (v.key, key[0..v.key.len]) |lit, *o| o.* = (try arena.dupeSentinel(u8, lit, 0)).ptr;
    return .{ .at = violationAt(v.at), .key = key.ptr, .key_len = v.key.len, .internal = box };
}

pub fn zova_index_build_violation_free(violation: ?*zova_index_build_violation) callconv(.c) void {
    const v = violation orelse return;
    if (v.internal) |internal| {
        const box: *ViolationBox = @ptrCast(@alignCast(internal));
        box.arena.deinit();
        allocator.destroy(box);
    }
    v.* = .{};
}

fn wrap(handle: *DatabaseHandle, build: *Database.IndexBuild, out: *?*zova_index_build) zova_status {
    const h = allocator.create(IndexBuildHandle) catch |err| {
        build.deinit();
        return failDb(handle, err);
    };
    h.* = .{ .db = handle, .build = build };
    handle.live_index_builds += 1;
    out.* = @ptrCast(h);
    return okDb(handle);
}

pub fn zova_database_start_index_build(request: ?*const types.zova_database_start_index_build_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const out = req.out_build orelse return failDb(handle, error.InvalidArgument);
    out.* = null;
    if (req.out_violation) |v| v.* = .{};
    const sql = text(req.sql) orelse return failDb(handle, error.InvalidArgument);
    const options = optionsFromAbi(handle, req.options) catch return .INVALID_ARGUMENT;
    var early: ?Database.IndexBuildViolation = null;
    defer if (early) |*v| v.deinit(allocator);
    const build = handle.db.startIndexBuild(allocator, sql, options, &early) catch |err| {
        if (early) |v| if (req.out_violation) |out_v| {
            // The status stays the refusal's; without memory for the copy,
            // the violation is reported empty.
            out_v.* = violationToAbi(v) catch .{};
        };
        return failDb(handle, err);
    } orelse return okDb(handle);
    return wrap(handle, build, out);
}

fn openBuild(request: ?*const types.zova_database_index_build_request, comptime cancel: bool) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const out = req.out_build orelse return failDb(handle, error.InvalidArgument);
    out.* = null;
    const name = text(req.name) orelse return failDb(handle, error.InvalidArgument);
    const options = optionsFromAbi(handle, req.options) catch return .INVALID_ARGUMENT;
    const build = (if (cancel)
        handle.db.cancelIndexBuild(allocator, name, options)
    else
        handle.db.resumeIndexBuild(allocator, name, options)) catch |err| return failDb(handle, err);
    return wrap(handle, build, out);
}

pub fn zova_database_resume_index_build(request: ?*const types.zova_database_index_build_request) callconv(.c) zova_status {
    return openBuild(request, false);
}

pub fn zova_database_cancel_index_build(request: ?*const types.zova_database_index_build_request) callconv(.c) zova_status {
    return openBuild(request, true);
}

pub fn zova_index_build_step(build: ?*zova_index_build, out_done: ?*u8) callconv(.c) zova_status {
    const h = buildHandle(build) orelse return .INVALID_ARGUMENT;
    // Callers step in a loop: a call waiting for the database goes first.
    lockDatabaseCallInTurn(h.db);
    defer h.db.mutex.unlock();
    if (out_done) |out| out.* = 0;
    const done = h.build.step() catch |err| return failDb(h.db, err);
    if (out_done) |out| out.* = @intFromBool(done);
    return okDb(h.db);
}

pub fn zova_index_build_cancel(build: ?*zova_index_build) callconv(.c) zova_status {
    const h = buildHandle(build) orelse return .INVALID_ARGUMENT;
    lockDatabaseCall(h.db);
    defer h.db.mutex.unlock();
    h.build.cancel() catch |err| return failDb(h.db, err);
    return okDb(h.db);
}

pub fn zova_index_build_get_progress(build: ?*zova_index_build, out_progress: ?*zova_index_build_progress) callconv(.c) zova_status {
    const h = buildHandle(build) orelse return .INVALID_ARGUMENT;
    lockDatabaseCall(h.db);
    defer h.db.mutex.unlock();
    const out = out_progress orelse return failDb(h.db, error.InvalidArgument);
    const size = sized.callerSize(zova_index_build_progress, out) orelse return failDbStatusString(h.db, .INVALID_ARGUMENT, sized.refusal(zova_index_build_progress));
    const p = h.build.progress();
    sized.write(zova_index_build_progress, out, size, .{
        .phase = switch (p.phase) {
            .building => types.ZOVA_INDEX_BUILD_BUILDING,
            .validating => types.ZOVA_INDEX_BUILD_VALIDATING,
            .finishing => types.ZOVA_INDEX_BUILD_FINISHING,
            .cancelling => types.ZOVA_INDEX_BUILD_CANCELLING,
            .done => types.ZOVA_INDEX_BUILD_DONE,
        },
        .unique = @intFromBool(p.unique),
        .run_done = p.run_done,
        .run_total = p.run_total,
        .batches = p.batches,
        .snapshots = p.snapshots,
        .backlog_entries = p.backlog_entries,
        .cancel_entries = p.cancel_entries,
    });
    return okDb(h.db);
}

pub fn zova_index_build_get_violation(build: ?*zova_index_build, out_violation: ?*zova_index_build_violation) callconv(.c) zova_status {
    const h = buildHandle(build) orelse return .INVALID_ARGUMENT;
    lockDatabaseCall(h.db);
    defer h.db.mutex.unlock();
    const out = out_violation orelse return failDb(h.db, error.InvalidArgument);
    out.* = .{};
    const v = h.build.violation() orelse return okDb(h.db);
    out.* = violationToAbi(v) catch |err| return failDb(h.db, err);
    return okDb(h.db);
}

pub fn zova_index_build_destroy(build: ?*zova_index_build) callconv(.c) zova_status {
    const h = buildHandle(build) orelse return .INVALID_ARGUMENT;
    const db_handle = h.db;
    lockDatabaseCall(db_handle);
    defer db_handle.mutex.unlock();
    h.build.deinit();
    std.debug.assert(db_handle.live_index_builds > 0);
    db_handle.live_index_builds -= 1;
    allocator.destroy(h);
    return okDb(db_handle);
}

fn stateToAbi(state: Database.IndexBuildState) u32 {
    return switch (state) {
        .incomplete => types.ZOVA_INDEX_BUILD_INCOMPLETE,
        .awaiting_validation => types.ZOVA_INDEX_BUILD_AWAITING_VALIDATION,
        .declared => types.ZOVA_INDEX_BUILD_DECLARED,
        .cancel_interrupted => types.ZOVA_INDEX_BUILD_CANCEL_INTERRUPTED,
        .index_missing => types.ZOVA_INDEX_BUILD_INDEX_MISSING,
        .index_changed => types.ZOVA_INDEX_BUILD_INDEX_CHANGED,
    };
}

/// What a list owns: the array, its elements and every string.
const ListBox = struct {
    arena: std.heap.ArenaAllocator,

    fn destroy(box: *ListBox) void {
        const gpa = box.arena.child_allocator;
        box.arena.deinit();
        gpa.destroy(box);
    }
};

fn listToAbi(gpa: std.mem.Allocator, list: []const Database.IndexBuildStatus) std.mem.Allocator.Error!zova_index_build_list {
    // An empty list owns nothing.
    if (list.len == 0) return .{};
    const box = try gpa.create(ListBox);
    box.* = .{ .arena = .init(gpa) };
    errdefer box.destroy();
    const arena = box.arena.allocator();
    const builds = try arena.alloc(*const zova_index_build_status, list.len);
    for (list, builds) |st, *slot| {
        const element = try arena.create(zova_index_build_status);
        element.* = .{
            .name = (try arena.dupeSentinel(u8, st.name, 0)).ptr,
            .table = (try arena.dupeSentinel(u8, st.table, 0)).ptr,
            .target_sql = (try arena.dupeSentinel(u8, st.target_sql, 0)).ptr,
            .index_sql = if (st.index_sql) |t| (try arena.dupeSentinel(u8, t, 0)).ptr else null,
            .state = stateToAbi(st.state),
            .unique = @intFromBool(st.unique),
            .batches = st.batches,
        };
        slot.* = element;
    }
    return .{ .builds = builds.ptr, .len = builds.len, .internal = box };
}

pub fn zova_database_list_index_builds(request: ?*const types.zova_database_list_index_builds_request) callconv(.c) zova_status {
    const req = request orelse return .INVALID_ARGUMENT;
    const handle = lockDatabaseHandle(req.db) orelse return lockFailure(req.db);
    defer handle.mutex.unlock();
    const out = req.out_list orelse return failDb(handle, error.InvalidArgument);
    out.* = .{};
    var one: [1]Database.IndexBuildStatus = undefined;
    const list: []Database.IndexBuildStatus = if (text(req.name)) |name| blk: {
        const st = handle.db.indexBuildStatus(allocator, name) catch |err| return failDb(handle, err);
        if (st) |s| {
            one[0] = s;
            break :blk one[0..1];
        }
        break :blk one[0..0];
    } else handle.db.listIndexBuilds(allocator) catch |err| return failDb(handle, err);
    defer {
        for (list) |*st| st.deinit(allocator);
        if (req.name == null) allocator.free(list);
    }
    out.* = listToAbi(allocator, list) catch |err| return failDb(handle, err);
    return okDb(handle);
}

pub fn zova_index_build_list_free(list: ?*zova_index_build_list) callconv(.c) void {
    const l = list orelse return;
    if (l.internal) |internal| {
        const box: *ListBox = @ptrCast(@alignCast(internal));
        box.destroy();
    }
    l.* = .{};
}

test "an index build list is released whole, also when memory runs out" {
    const Build = struct {
        fn run(gpa: std.mem.Allocator, list: []const Database.IndexBuildStatus) !void {
            const out = try listToAbi(gpa, list);
            const box: *ListBox = @ptrCast(@alignCast(out.internal.?));
            defer box.destroy();
            try std.testing.expectEqual(list.len, out.len);
            for (list, out.builds.?[0..out.len]) |st, element| {
                try std.testing.expectEqual(@as(u32, @sizeOf(zova_index_build_status)), element.struct_size);
                try std.testing.expectEqualStrings(st.name, std.mem.span(element.name.?));
                try std.testing.expectEqual(st.index_sql == null, element.index_sql == null);
            }
        }
    };
    var list: [40]Database.IndexBuildStatus = undefined;
    for (&list, 0..) |*st, i| st.* = .{
        .name = @constCast("an index with a name of some length"),
        .table = @constCast("rows"),
        .target_sql = @constCast("create index i on rows(v)"),
        .index_sql = if (i % 2 == 0) @constCast("create index i on rows(v) where id <= 9") else null,
        .state = .incomplete,
        .unique = false,
        .batches = 1,
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Build.run, .{@as([]const Database.IndexBuildStatus, &list)});
    const empty = try listToAbi(std.testing.allocator, &.{});
    try std.testing.expectEqual(zova_index_build_list{}, empty);
}
