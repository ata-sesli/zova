//! `zova tracking status`: the change-tracking state of one tracked table, or
//! of every tracked table of main (#413).

const std = @import("std");
const zova = @import("zova");

const CommandContext = @import("types.zig").CommandContext;
const ExitCode = @import("common.zig").ExitCode;
const OutputFormat = @import("types.zig").OutputFormat;
const argsContain = @import("parse.zig").argsContain;
const cli_json_version = @import("common.zig").cli_json_version;
const openInspectionDatabase = @import("common.zig").openInspectionDatabase;
const openErrorFormat = @import("render.zig").openErrorFormat;
const operationalErrorFormat = @import("render.zig").operationalErrorFormat;
const usageErrorFormat = @import("render.zig").usageErrorFormat;
const writeJsonString = @import("render.zig").writeJsonString;

const usage_message = "tracking accepts status <file.zova> [table]";
const command = "tracking status";

const Args = struct {
    format: OutputFormat = .text,
    path: []const u8,
    table: ?[]const u8 = null,
};

fn parseArgs(args: []const []const u8) ?Args {
    if (args.len == 0 or !std.mem.eql(u8, args[0], "status")) return null;
    var parsed: Args = .{ .path = "" };
    var positional: [2][]const u8 = undefined;
    var positional_len: usize = 0;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            if (parsed.format == .json) return null;
            parsed.format = .json;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return null;
        } else {
            if (positional_len == positional.len) return null;
            positional[positional_len] = arg;
            positional_len += 1;
        }
    }
    if (positional_len == 0) return null;
    parsed.path = positional[0];
    if (positional_len == 2) parsed.table = positional[1];
    return parsed;
}

/// The names the tracked tables of main go by: the current name, or for an
/// orphan the name it was tracked under. Resolved like `Tracker.idOf`.
fn trackedTables(allocator: std.mem.Allocator, db: *zova.Database) ![][]u8 {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var exists = try db.prepare("select 1 from main.sqlite_schema where type = 'table' and name = '_zova_ct_state'");
    defer exists.deinit();
    if (try exists.step() != .row) return names.toOwnedSlice(allocator);
    var stmt = try db.prepare(
        \\select distinct coalesce(
        \\  (select t.tbl_name from main.sqlite_schema t where t.type = 'trigger' and t.name = '_zova_ct_' || s.id || '_i'),
        \\  s.name)
        \\from main._zova_ct_state s order by s.id
    );
    defer stmt.deinit();
    while (try stmt.step() == .row) {
        const name = try allocator.dupe(u8, stmt.columnText(0));
        errdefer allocator.free(name);
        try names.append(allocator, name);
    }
    return names.toOwnedSlice(allocator);
}

pub fn trackingCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseArgs(args) orelse {
        const format: OutputFormat = if (argsContain(args, "--json")) .json else .text;
        return usageErrorFormat(stderr, "tracking", format, usage_message);
    };
    const path = try allocator.dupeSentinel(u8, parsed.path, 0);
    defer allocator.free(path);
    var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, command, parsed.format, err);
    defer db.deinit();

    var statuses: std.ArrayList(zova.Database.TrackingStatus) = .empty;
    defer {
        for (statuses.items) |*status| status.deinit(allocator);
        statuses.deinit(allocator);
    }
    if (parsed.table) |table| {
        const status = db.trackingStatus(allocator, table, .{}) catch |err| return operationalErrorFormat(stderr, command, parsed.format, err);
        try statuses.append(allocator, status);
    } else {
        // Refused on a standby with or without a table, tracked or not.
        const standby = zova.replication.Standby.readPositions(allocator, path) catch |err| return operationalErrorFormat(stderr, command, parsed.format, err);
        if (standby != null) return operationalErrorFormat(stderr, command, parsed.format, error.ReplicationStandby);
        const names = trackedTables(allocator, &db) catch |err| return operationalErrorFormat(stderr, command, parsed.format, err);
        defer {
            for (names) |name| allocator.free(name);
            allocator.free(names);
        }
        try statuses.ensureTotalCapacity(allocator, names.len);
        for (names) |name| {
            const status = db.trackingStatus(allocator, name, .{}) catch |err| return operationalErrorFormat(stderr, command, parsed.format, err);
            statuses.appendAssumeCapacity(status);
        }
    }
    switch (parsed.format) {
        .text => try writeText(stdout, parsed.path, statuses.items),
        .json => try writeJson(stdout, parsed.path, statuses.items),
    }
    return ExitCode.ok;
}

fn expiryName(reason: ?zova.Database.TrackingExpiryReason) []const u8 {
    return if (reason) |r| @tagName(r) else "none";
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn writeText(stdout: *std.Io.Writer, path: []const u8, statuses: []const zova.Database.TrackingStatus) !void {
    try stdout.writeAll("tracking status: ok\n");
    try stdout.print("path: {s}\n", .{path});
    try stdout.print("tracked tables: {d}\n", .{statuses.len});
    for (statuses) |status| {
        if (status.name) |name| {
            try stdout.print("table: {s}\n", .{name});
        } else {
            try stdout.writeAll("table: (dropped)\n");
        }
        try stdout.print("  id: {d}\n  incarnation: {d}\n  head: {d}\n  floor: {d}\n", .{ status.id, status.incarnation, status.head, status.floor });
        try stdout.print("  retained: {d} rows, {d} bytes\n", .{ status.rows_retained, status.bytes_retained });
        try stdout.print("  reclaimable: {d} rows, {d} bytes\n", .{ status.rows_reclaimable, status.bytes_reclaimable });
        try stdout.print("  budgets: {d} keys, {d} bytes, retained x{d}, reclaimable x{d}\n", .{ status.budgets.keys, status.budgets.bytes, status.budgets.retained_multiplier, status.budgets.reclaimable_multiplier });
        try stdout.print("  enforcement behind: {s}\n  oversized revision: {s}\n", .{ yesNo(status.enforcement_behind), yesNo(status.oversized_revision) });
        try stdout.print("  consumers: {d}\n", .{status.consumers.len});
        for (status.consumers) |consumer| {
            try stdout.print("    {s}: revision {d}, lag {d}, expired {s}, stale {s}\n", .{ consumer.name, consumer.pos, consumer.lag, expiryName(consumer.expired), yesNo(consumer.stale) });
        }
    }
}

fn writeJson(stdout: *std.Io.Writer, path: []const u8, statuses: []const zova.Database.TrackingStatus) !void {
    try stdout.writeAll("{\n");
    try stdout.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
    try stdout.writeAll("  \"status\": \"ok\",\n");
    try stdout.print("  \"command\": \"{s}\",\n", .{command});
    try stdout.writeAll("  \"path\": ");
    try writeJsonString(stdout, path);
    try stdout.writeAll(",\n  \"tables\": [");
    for (statuses, 0..) |status, i| {
        try stdout.writeAll(if (i == 0) "\n    {\"table\": " else ",\n    {\"table\": ");
        if (status.name) |name| try writeJsonString(stdout, name) else try stdout.writeAll("null");
        try stdout.print(", \"id\": {d}, \"incarnation\": {d}, \"head\": {d}, \"floor\": {d}", .{ status.id, status.incarnation, status.head, status.floor });
        try stdout.print(", \"rows_retained\": {d}, \"bytes_retained\": {d}, \"rows_reclaimable\": {d}, \"bytes_reclaimable\": {d}", .{ status.rows_retained, status.bytes_retained, status.rows_reclaimable, status.bytes_reclaimable });
        try stdout.print(", \"budgets\": {{\"keys\": {d}, \"bytes\": {d}, \"retained_multiplier\": {d}, \"reclaimable_multiplier\": {d}}}", .{ status.budgets.keys, status.budgets.bytes, status.budgets.retained_multiplier, status.budgets.reclaimable_multiplier });
        try stdout.print(", \"enforcement_behind\": {}, \"oversized_revision\": {}", .{ status.enforcement_behind, status.oversized_revision });
        try stdout.writeAll(", \"consumers\": [");
        for (status.consumers, 0..) |consumer, j| {
            if (j != 0) try stdout.writeAll(", ");
            try stdout.writeAll("{\"name\": ");
            try writeJsonString(stdout, consumer.name);
            try stdout.print(", \"revision\": {d}, \"lag\": {d}, \"expired\": ", .{ consumer.pos, consumer.lag });
            if (consumer.expired) |reason| try stdout.print("\"{s}\"", .{@tagName(reason)}) else try stdout.writeAll("null");
            try stdout.print(", \"stale\": {}}}", .{consumer.stale});
        }
        try stdout.writeAll("]}");
    }
    try stdout.writeAll(if (statuses.len == 0) "]\n}\n" else "\n  ]\n}\n");
}
