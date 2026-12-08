//! `zova replication`: enable and disable replication on a CWAL set, and
//! create or inspect a standby. Envelope transport stays with the caller.

const std = @import("std");
const zova = @import("zova");

const CommandContext = @import("types.zig").CommandContext;
const ExitCode = @import("common.zig").ExitCode;
const OutputFormat = @import("types.zig").OutputFormat;
const argsContain = @import("parse.zig").argsContain;
const cli_json_version = @import("common.zig").cli_json_version;
const openDatabase = @import("common.zig").openDatabase;
const openErrorFormat = @import("render.zig").openErrorFormat;
const operationalErrorFormat = @import("render.zig").operationalErrorFormat;
const usageErrorFormat = @import("render.zig").usageErrorFormat;
const writeJsonString = @import("render.zig").writeJsonString;

const usage_message = "replication accepts enable [--policy invalidate|retain|backpressure] [--copy-lag-limit <bytes>] [--retention-limit <bytes>] <main.zova>, disable <main.zova>, standby create <standby.zova> <bootstrap-dir>, or standby status <standby.zova>";

const Action = enum { enable, disable, standby_create, standby_status };

const ReplicationCommandArgs = struct {
    action: Action,
    format: OutputFormat = .text,
    options: zova.Database.ReplicationOptions = .{},
    path: []const u8,
    bootstrap_dir: []const u8 = "",
};

const ParseError = error{
    MissingSubcommand,
    UnknownSubcommand,
    DuplicateJson,
    DuplicateFlag,
    MissingValue,
    InvalidPolicy,
    InvalidBytes,
    UnknownFlag,
    MissingPath,
    ExtraArgs,
};

fn parseArgs(args: []const []const u8) ParseError!ReplicationCommandArgs {
    if (args.len == 0) return error.MissingSubcommand;
    var rest = args[1..];
    const action: Action = if (std.mem.eql(u8, args[0], "enable"))
        .enable
    else if (std.mem.eql(u8, args[0], "disable"))
        .disable
    else if (std.mem.eql(u8, args[0], "standby")) blk: {
        if (rest.len == 0) return error.MissingSubcommand;
        const sub = rest[0];
        rest = rest[1..];
        if (std.mem.eql(u8, sub, "create")) break :blk .standby_create;
        if (std.mem.eql(u8, sub, "status")) break :blk .standby_status;
        return error.UnknownSubcommand;
    } else return error.UnknownSubcommand;

    var format: OutputFormat = .text;
    var policy: ?zova.Database.ReplicationPolicy = null;
    var copy_lag: ?u64 = null;
    var retention: ?u64 = null;
    var positional: [2][]const u8 = undefined;
    var positional_len: usize = 0;
    var index: usize = 0;
    while (index < rest.len) : (index += 1) {
        const arg = rest[index];
        if (std.mem.eql(u8, arg, "--json")) {
            if (format == .json) return error.DuplicateJson;
            format = .json;
        } else if (action == .enable and std.mem.eql(u8, arg, "--policy")) {
            if (policy != null) return error.DuplicateFlag;
            index += 1;
            if (index == rest.len) return error.MissingValue;
            policy = std.meta.stringToEnum(zova.Database.ReplicationPolicy, rest[index]) orelse return error.InvalidPolicy;
        } else if (action == .enable and std.mem.eql(u8, arg, "--copy-lag-limit")) {
            if (copy_lag != null) return error.DuplicateFlag;
            index += 1;
            if (index == rest.len) return error.MissingValue;
            copy_lag = std.fmt.parseInt(u64, rest[index], 10) catch return error.InvalidBytes;
        } else if (action == .enable and std.mem.eql(u8, arg, "--retention-limit")) {
            if (retention != null) return error.DuplicateFlag;
            index += 1;
            if (index == rest.len) return error.MissingValue;
            retention = std.fmt.parseInt(u64, rest[index], 10) catch return error.InvalidBytes;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownFlag;
        } else {
            if (positional_len == positional.len) return error.ExtraArgs;
            positional[positional_len] = arg;
            positional_len += 1;
        }
    }
    const wanted: usize = if (action == .standby_create) 2 else 1;
    if (positional_len < wanted) return error.MissingPath;
    if (positional_len > wanted) return error.ExtraArgs;
    return .{
        .action = action,
        .format = format,
        .options = .{
            .policy = policy orelse .invalidate,
            .copy_lag_limit_bytes = copy_lag orelse 0,
            .retention_limit_bytes = retention orelse 0,
        },
        .path = positional[0],
        .bootstrap_dir = if (wanted == 2) positional[1] else "",
    };
}

fn parseUsageMessage(err: ParseError) []const u8 {
    return switch (err) {
        error.MissingSubcommand, error.UnknownSubcommand, error.ExtraArgs => usage_message,
        error.DuplicateJson => "duplicate --json",
        error.DuplicateFlag => "duplicate flag",
        error.MissingValue => "flag requires a value",
        error.InvalidPolicy => "--policy requires invalidate, retain or backpressure",
        error.InvalidBytes => "byte limits require a non-negative integer",
        error.UnknownFlag => "unknown flag",
        error.MissingPath => usage_message,
    };
}

fn commandName(action: Action) []const u8 {
    return switch (action) {
        .enable => "replication enable",
        .disable => "replication disable",
        .standby_create => "replication standby create",
        .standby_status => "replication standby status",
    };
}

pub fn replicationCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseArgs(args) catch |err| {
        const format: OutputFormat = if (argsContain(args, "--json")) .json else .text;
        return usageErrorFormat(stderr, "replication", format, parseUsageMessage(err));
    };
    const command = commandName(parsed.action);
    switch (parsed.action) {
        .enable, .disable => {
            const path = try allocator.dupeSentinel(u8, parsed.path, 0);
            defer allocator.free(path);
            var db = openDatabase(ctx, path) catch |err| return openErrorFormat(stderr, command, parsed.format, err);
            defer db.deinit();
            const result = if (parsed.action == .enable) db.enableReplication(parsed.options) else db.disableReplication();
            result catch |err| return operationalErrorFormat(stderr, command, parsed.format, err);
            try writeToggleSuccess(stdout, parsed.format, command, parsed.path, db.replicationEnabled());
        },
        .standby_create => {
            zova.replication.Standby.create(parsed.path, parsed.bootstrap_dir) catch |err| return operationalErrorFormat(stderr, command, parsed.format, err);
            try writeToggleSuccess(stdout, parsed.format, command, parsed.path, null);
        },
        .standby_status => {
            var standby = zova.replication.Standby.open(allocator, parsed.path) catch |err| return openErrorFormat(stderr, command, parsed.format, err);
            defer standby.close();
            try writeStandbyStatus(stdout, parsed.format, parsed.path, standby.positions());
        },
    }
    return ExitCode.ok;
}

fn writeToggleSuccess(stdout: *std.Io.Writer, format: OutputFormat, command: []const u8, path: []const u8, enabled: ?bool) !void {
    switch (format) {
        .text => {
            try stdout.print("{s}: ok\n", .{command});
            try stdout.print("path: {s}\n", .{path});
            if (enabled) |value| try stdout.print("replication: {s}\n", .{if (value) "enabled" else "disabled"});
        },
        .json => {
            try stdout.writeAll("{\n");
            try stdout.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stdout.writeAll("  \"status\": \"ok\",\n");
            try stdout.print("  \"command\": \"{s}\",\n", .{command});
            try stdout.writeAll("  \"path\": ");
            try writeJsonString(stdout, path);
            if (enabled) |value| try stdout.print(",\n  \"replication_enabled\": {}", .{value});
            try stdout.writeAll("\n}\n");
        },
    }
}

fn writeStandbyStatus(stdout: *std.Io.Writer, format: OutputFormat, path: []const u8, positions: zova.replication.Positions) !void {
    const received = std.fmt.bytesToHex(positions.received.history_id, .lower);
    const applied = std.fmt.bytesToHex(positions.applied.history_id, .lower);
    switch (format) {
        .text => {
            try stdout.writeAll("replication standby status: ok\n");
            try stdout.print("path: {s}\n", .{path});
            try stdout.print("received: {s} {d}\n", .{ &received, positions.received.k });
            try stdout.print("applied: {s} {d}\n", .{ &applied, positions.applied.k });
        },
        .json => {
            try stdout.writeAll("{\n");
            try stdout.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stdout.writeAll("  \"status\": \"ok\",\n");
            try stdout.writeAll("  \"command\": \"replication standby status\",\n");
            try stdout.writeAll("  \"path\": ");
            try writeJsonString(stdout, path);
            try stdout.print(",\n  \"received\": {{\"history_id\": \"{s}\", \"k\": {d}}}", .{ &received, positions.received.k });
            try stdout.print(",\n  \"applied\": {{\"history_id\": \"{s}\", \"k\": {d}}}\n}}\n", .{ &applied, positions.applied.k });
        },
    }
}
