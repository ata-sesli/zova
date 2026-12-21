//! `zova replication`: enable, configure, inspect and remint replication on a
//! CWAL set, take a commit token, run its producer, export a bootstrap,
//! acknowledge or forget a standby, and create, inspect or promote a standby.
//! Envelope transport stays with the caller.

const builtin = @import("builtin");
const std = @import("std");
const zova = @import("zova");

const CommandContext = @import("types.zig").CommandContext;
const ExitCode = @import("common.zig").ExitCode;
const OutputFormat = @import("types.zig").OutputFormat;
const argsContain = @import("parse.zig").argsContain;
const cli_json_version = @import("common.zig").cli_json_version;
const openDatabase = @import("common.zig").openDatabase;
const openInspectionDatabase = @import("common.zig").openInspectionDatabase;
const openErrorFormat = @import("render.zig").openErrorFormat;
const operationalErrorFormat = @import("render.zig").operationalErrorFormat;
const readWriteErrorFormat = @import("render.zig").readWriteErrorFormat;
const usageErrorFormat = @import("render.zig").usageErrorFormat;
const writeJsonString = @import("render.zig").writeJsonString;

const usage_message = "replication accepts enable|set [--policy invalidate|retain|backpressure] [--copy-lag-limit <bytes>] [--retention-limit <bytes>] [--min-cut-interval <ms>] <main.zova>, disable <main.zova>, status <main.zova>, remint <main.zova>, token <main.zova>, produce [--min-cut-interval <ms>] <main.zova>, export [--standby <name>] <main.zova> <bootstrap-dir>, ack <main.zova> <standby-name> <history-id> <received-k> <applied-k>, forget <main.zova> <standby-name>, standby create <standby.zova> <bootstrap-dir>, standby status <standby.zova>, or standby promote <standby.zova>";

const Action = enum { enable, disable, set, status, remint, token, produce, @"export", ack, forget, standby_create, standby_status, standby_promote };

const ReplicationCommandArgs = struct {
    action: Action,
    format: OutputFormat = .text,
    options: zova.Database.ReplicationOptions = .{},
    path: []const u8,
    bootstrap_dir: []const u8 = "",
    /// `export --standby`, `ack` and `forget`.
    standby_name: ?[]const u8 = null,
    /// `ack`.
    received: zova.replication.Position = .{ .history_id = @splat(0), .k = 0 },
    applied: zova.replication.Position = .{ .history_id = @splat(0), .k = 0 },
};

const ParseError = error{
    MissingSubcommand,
    UnknownSubcommand,
    DuplicateJson,
    DuplicateFlag,
    MissingValue,
    InvalidPolicy,
    InvalidBytes,
    InvalidInterval,
    InvalidHistoryId,
    InvalidK,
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
    else if (std.mem.eql(u8, args[0], "set"))
        .set
    else if (std.mem.eql(u8, args[0], "status"))
        .status
    else if (std.mem.eql(u8, args[0], "remint"))
        .remint
    else if (std.mem.eql(u8, args[0], "token"))
        .token
    else if (std.mem.eql(u8, args[0], "produce"))
        .produce
    else if (std.mem.eql(u8, args[0], "export"))
        .@"export"
    else if (std.mem.eql(u8, args[0], "ack"))
        .ack
    else if (std.mem.eql(u8, args[0], "forget"))
        .forget
    else if (std.mem.eql(u8, args[0], "standby")) blk: {
        if (rest.len == 0) return error.MissingSubcommand;
        const sub = rest[0];
        rest = rest[1..];
        if (std.mem.eql(u8, sub, "create")) break :blk .standby_create;
        if (std.mem.eql(u8, sub, "status")) break :blk .standby_status;
        if (std.mem.eql(u8, sub, "promote")) break :blk .standby_promote;
        return error.UnknownSubcommand;
    } else return error.UnknownSubcommand;

    var format: OutputFormat = .text;
    var policy: ?zova.Database.ReplicationPolicy = null;
    var copy_lag: ?u64 = null;
    var retention: ?u64 = null;
    var min_cut: ?u32 = null;
    var standby_name: ?[]const u8 = null;
    const takes_options = action == .enable or action == .set;
    var positional: [5][]const u8 = undefined;
    var positional_len: usize = 0;
    var index: usize = 0;
    while (index < rest.len) : (index += 1) {
        const arg = rest[index];
        if (std.mem.eql(u8, arg, "--json")) {
            if (format == .json) return error.DuplicateJson;
            format = .json;
        } else if (takes_options and std.mem.eql(u8, arg, "--policy")) {
            if (policy != null) return error.DuplicateFlag;
            index += 1;
            if (index == rest.len) return error.MissingValue;
            policy = std.meta.stringToEnum(zova.Database.ReplicationPolicy, rest[index]) orelse return error.InvalidPolicy;
        } else if (takes_options and std.mem.eql(u8, arg, "--copy-lag-limit")) {
            if (copy_lag != null) return error.DuplicateFlag;
            index += 1;
            if (index == rest.len) return error.MissingValue;
            copy_lag = std.fmt.parseInt(u64, rest[index], 10) catch return error.InvalidBytes;
        } else if (takes_options and std.mem.eql(u8, arg, "--retention-limit")) {
            if (retention != null) return error.DuplicateFlag;
            index += 1;
            if (index == rest.len) return error.MissingValue;
            retention = std.fmt.parseInt(u64, rest[index], 10) catch return error.InvalidBytes;
        } else if ((takes_options or action == .produce) and std.mem.eql(u8, arg, "--min-cut-interval")) {
            if (min_cut != null) return error.DuplicateFlag;
            index += 1;
            if (index == rest.len) return error.MissingValue;
            min_cut = std.fmt.parseInt(u32, rest[index], 10) catch return error.InvalidInterval;
        } else if (action == .@"export" and std.mem.eql(u8, arg, "--standby")) {
            if (standby_name != null) return error.DuplicateFlag;
            index += 1;
            if (index == rest.len) return error.MissingValue;
            standby_name = rest[index];
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownFlag;
        } else {
            if (positional_len == positional.len) return error.ExtraArgs;
            positional[positional_len] = arg;
            positional_len += 1;
        }
    }
    const wanted: usize = switch (action) {
        .standby_create, .@"export", .forget => 2,
        .ack => 5,
        else => 1,
    };
    if (positional_len < wanted) return error.MissingPath;
    if (positional_len > wanted) return error.ExtraArgs;
    var received: zova.replication.Position = .{ .history_id = @splat(0), .k = 0 };
    var applied = received;
    if (action == .ack) {
        standby_name = positional[1];
        if (positional[2].len != 2 * received.history_id.len) return error.InvalidHistoryId;
        _ = std.fmt.hexToBytes(&received.history_id, positional[2]) catch return error.InvalidHistoryId;
        applied.history_id = received.history_id;
        received.k = std.fmt.parseInt(u64, positional[3], 10) catch return error.InvalidK;
        applied.k = std.fmt.parseInt(u64, positional[4], 10) catch return error.InvalidK;
    } else if (action == .forget) {
        standby_name = positional[1];
    }
    return .{
        .action = action,
        .format = format,
        .options = .{
            .policy = policy orelse .invalidate,
            .copy_lag_limit_bytes = copy_lag orelse 0,
            .retention_limit_bytes = retention orelse 0,
            .min_cut_interval_ms = min_cut orelse 0,
        },
        .path = positional[0],
        .bootstrap_dir = if (action == .standby_create or action == .@"export") positional[1] else "",
        .standby_name = standby_name,
        .received = received,
        .applied = applied,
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
        error.InvalidInterval => "--min-cut-interval requires a non-negative 32-bit integer of milliseconds",
        error.InvalidHistoryId => "history id must be 32 hexadecimal characters",
        error.InvalidK => "received and applied k must be non-negative 64-bit integers",
        error.UnknownFlag => "unknown flag",
        error.MissingPath => usage_message,
    };
}

fn commandName(action: Action) []const u8 {
    return switch (action) {
        .enable => "replication enable",
        .disable => "replication disable",
        .set => "replication set",
        .status => "replication status",
        .remint => "replication remint",
        .token => "replication token",
        .produce => "replication produce",
        .@"export" => "replication export",
        .ack => "replication ack",
        .forget => "replication forget",
        .standby_create => "replication standby create",
        .standby_status => "replication standby status",
        .standby_promote => "replication standby promote",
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
            var db = openDatabase(ctx, path) catch |err| return readWriteErrorFormat(stderr, command, parsed.format, parsed.path, err, openErrorFormat);
            defer db.deinit();
            const result = if (parsed.action == .enable) db.enableReplication(parsed.options) else db.disableReplication();
            result catch |err| return readWriteErrorFormat(stderr, command, parsed.format, parsed.path, err, operationalErrorFormat);
            try writeToggleSuccess(stdout, parsed.format, command, parsed.path, db.replicationEnabled());
        },
        .set, .remint => {
            const path = try allocator.dupeSentinel(u8, parsed.path, 0);
            defer allocator.free(path);
            var db = openDatabase(ctx, path) catch |err| return readWriteErrorFormat(stderr, command, parsed.format, parsed.path, err, openErrorFormat);
            defer db.deinit();
            const result = if (parsed.action == .set) db.setReplicationOptions(parsed.options) else db.remintHistory();
            result catch |err| return readWriteErrorFormat(stderr, command, parsed.format, parsed.path, err, operationalErrorFormat);
            const position = db.historyPosition() catch |err| return readWriteErrorFormat(stderr, command, parsed.format, parsed.path, err, operationalErrorFormat);
            try writePositionSuccess(stdout, parsed.format, command, parsed.path, position);
        },
        .status => {
            const path = try allocator.dupeSentinel(u8, parsed.path, 0);
            defer allocator.free(path);
            var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, command, parsed.format, err);
            defer db.deinit();
            const status = db.replicationStatus(allocator) catch |err| return operationalErrorFormat(stderr, command, parsed.format, err);
            try writeReplicationStatus(stdout, parsed.format, parsed.path, status);
        },
        .token => {
            const path = try allocator.dupeSentinel(u8, parsed.path, 0);
            defer allocator.free(path);
            var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, command, parsed.format, err);
            defer db.deinit();
            const token = db.commitToken() catch |err| return operationalErrorFormat(stderr, command, parsed.format, err);
            try writeToken(stdout, parsed.format, parsed.path, token);
        },
        .produce => {
            const path = try allocator.dupeSentinel(u8, parsed.path, 0);
            defer allocator.free(path);
            var producer = zova.replication.Producer.open(path, .{ .min_cut_interval_ms = parsed.options.min_cut_interval_ms }) catch |err| return openErrorFormat(stderr, command, parsed.format, err);
            defer producer.close();
            const restore = installStopSignals(&producer);
            defer restore.uninstall();
            producer.run() catch |err| return operationalErrorFormat(stderr, command, parsed.format, err);
            const position = producer.db.historyPosition() catch |err| return operationalErrorFormat(stderr, command, parsed.format, err);
            try writePositionSuccess(stdout, parsed.format, command, parsed.path, position);
        },
        .@"export" => {
            const path = try allocator.dupeSentinel(u8, parsed.path, 0);
            defer allocator.free(path);
            var db = openDatabase(ctx, path) catch |err| return readWriteErrorFormat(stderr, command, parsed.format, parsed.path, err, openErrorFormat);
            defer db.deinit();
            const position = db.exportBootstrap(parsed.bootstrap_dir, parsed.standby_name) catch |err| return readWriteErrorFormat(stderr, command, parsed.format, parsed.path, err, operationalErrorFormat);
            try writePositionSuccess(stdout, parsed.format, command, parsed.path, position);
        },
        .ack, .forget => {
            const path = try allocator.dupeSentinel(u8, parsed.path, 0);
            defer allocator.free(path);
            var db = openDatabase(ctx, path) catch |err| return readWriteErrorFormat(stderr, command, parsed.format, parsed.path, err, openErrorFormat);
            defer db.deinit();
            const name = parsed.standby_name.?;
            const result = if (parsed.action == .ack) db.acknowledge(name, parsed.received, parsed.applied) else db.forgetStandby(name);
            result catch |err| return readWriteErrorFormat(stderr, command, parsed.format, parsed.path, err, operationalErrorFormat);
            try writeToggleSuccess(stdout, parsed.format, command, parsed.path, null);
        },
        .standby_create => {
            zova.replication.Standby.create(parsed.path, parsed.bootstrap_dir) catch |err| return operationalErrorFormat(stderr, command, parsed.format, err);
            try writeToggleSuccess(stdout, parsed.format, command, parsed.path, null);
        },
        .standby_status => {
            var standby = zova.replication.Standby.open(allocator, parsed.path) catch |err| return openErrorFormat(stderr, command, parsed.format, err);
            defer standby.close();
            try writeStandbyStatus(stdout, parsed.format, parsed.path, standby.positions(), standby.openPreparedXids());
        },
        .standby_promote => {
            var standby = zova.replication.Standby.open(allocator, parsed.path) catch |err| return openErrorFormat(stderr, command, parsed.format, err);
            // Promotion closes the standby whatever its result.
            const position = standby.promote() catch |err| return operationalErrorFormat(stderr, command, parsed.format, err);
            try writePositionSuccess(stdout, parsed.format, command, parsed.path, position);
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

fn writeStandbyStatus(stdout: *std.Io.Writer, format: OutputFormat, path: []const u8, positions: zova.replication.Positions, open_prepared: []const zova.PreparedXid) !void {
    const received = std.fmt.bytesToHex(positions.received.history_id, .lower);
    const applied = std.fmt.bytesToHex(positions.applied.history_id, .lower);
    switch (format) {
        .text => {
            try stdout.writeAll("replication standby status: ok\n");
            try stdout.print("path: {s}\n", .{path});
            try stdout.print("received: {s} {d}\n", .{ &received, positions.received.k });
            try stdout.print("applied: {s} {d}\n", .{ &applied, positions.applied.k });
            try stdout.print("open prepared records: {d}\n", .{open_prepared.len});
            for (open_prepared) |xid| try stdout.print("open prepared: {s}\n", .{&std.fmt.bytesToHex(xid, .lower)});
        },
        .json => {
            try stdout.writeAll("{\n");
            try stdout.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stdout.writeAll("  \"status\": \"ok\",\n");
            try stdout.writeAll("  \"command\": \"replication standby status\",\n");
            try stdout.writeAll("  \"path\": ");
            try writeJsonString(stdout, path);
            try stdout.print(",\n  \"received\": {{\"history_id\": \"{s}\", \"k\": {d}}}", .{ &received, positions.received.k });
            try stdout.print(",\n  \"applied\": {{\"history_id\": \"{s}\", \"k\": {d}}}", .{ &applied, positions.applied.k });
            try stdout.print(",\n  \"open_prepared_records\": {d},\n  \"open_prepared_xids\": [", .{open_prepared.len});
            for (open_prepared, 0..) |xid, index| try stdout.print("{s}\"{s}\"", .{ if (index == 0) "" else ", ", &std.fmt.bytesToHex(xid, .lower) });
            try stdout.writeAll("]\n}\n");
        },
    }
}

/// The producer `zova replication produce` runs; SIGINT and SIGTERM stop it.
/// `Producer.stop` is an atomic store and futex wakes, safe in a handler.
var signal_producer = std.atomic.Value(?*zova.replication.Producer).init(null);

fn stopSignalProducer(_: std.posix.SIG) callconv(.c) void {
    if (signal_producer.load(.seq_cst)) |producer| producer.stop();
}

const StopSignals = struct {
    previous_int: if (builtin.os.tag == .windows) void else std.posix.Sigaction = if (builtin.os.tag == .windows) {} else undefined,
    previous_term: if (builtin.os.tag == .windows) void else std.posix.Sigaction = if (builtin.os.tag == .windows) {} else undefined,

    fn uninstall(self: *const StopSignals) void {
        if (builtin.os.tag != .windows) {
            std.posix.sigaction(.INT, &self.previous_int, null);
            std.posix.sigaction(.TERM, &self.previous_term, null);
        }
        signal_producer.store(null, .seq_cst);
    }
};

fn installStopSignals(producer: *zova.replication.Producer) StopSignals {
    signal_producer.store(producer, .seq_cst);
    var signals: StopSignals = .{};
    if (builtin.os.tag != .windows) {
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = stopSignalProducer },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.INT, &action, &signals.previous_int);
        std.posix.sigaction(.TERM, &action, &signals.previous_term);
    }
    return signals;
}

fn writePositionSuccess(stdout: *std.Io.Writer, format: OutputFormat, command: []const u8, path: []const u8, position: zova.replication.Position) !void {
    const history_id = std.fmt.bytesToHex(position.history_id, .lower);
    switch (format) {
        .text => {
            try stdout.print("{s}: ok\n", .{command});
            try stdout.print("path: {s}\n", .{path});
            try stdout.print("history: {s} {d}\n", .{ &history_id, position.k });
        },
        .json => {
            try stdout.writeAll("{\n");
            try stdout.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stdout.writeAll("  \"status\": \"ok\",\n");
            try stdout.print("  \"command\": \"{s}\",\n", .{command});
            try stdout.writeAll("  \"path\": ");
            try writeJsonString(stdout, path);
            try stdout.print(",\n  \"history\": {{\"history_id\": \"{s}\", \"k\": {d}}}\n}}\n", .{ &history_id, position.k });
        },
    }
}

fn writeToken(stdout: *std.Io.Writer, format: OutputFormat, path: []const u8, token: zova.replication.Token) !void {
    const encoded = std.fmt.bytesToHex(token.encode(), .lower);
    const history_id = std.fmt.bytesToHex(token.history_id, .lower);
    switch (format) {
        .text => {
            try stdout.writeAll("replication token: ok\n");
            try stdout.print("path: {s}\n", .{path});
            try stdout.print("token: {s}\n", .{&encoded});
            try stdout.print("history: {s} {d}\n", .{ &history_id, token.k });
        },
        .json => {
            try stdout.writeAll("{\n");
            try stdout.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stdout.writeAll("  \"status\": \"ok\",\n");
            try stdout.writeAll("  \"command\": \"replication token\",\n");
            try stdout.writeAll("  \"path\": ");
            try writeJsonString(stdout, path);
            try stdout.print(",\n  \"token\": \"{s}\"", .{&encoded});
            try stdout.print(",\n  \"history\": {{\"history_id\": \"{s}\", \"k\": {d}}}\n}}\n", .{ &history_id, token.k });
        },
    }
}

fn writeReplicationStatus(stdout: *std.Io.Writer, format: OutputFormat, path: []const u8, status: zova.Database.ReplicationStatus) !void {
    const history_id = std.fmt.bytesToHex(status.history_id, .lower);
    const id: []const u8 = if (status.enabled) &history_id else "";
    const reason = @tagName(status.invalidation_reason);
    switch (format) {
        .text => {
            try stdout.writeAll("replication status: ok\n");
            try stdout.print("path: {s}\n", .{path});
            try stdout.print("replication: {s}\n", .{if (status.enabled) "enabled" else "disabled"});
            if (!status.enabled) return;
            try stdout.print("history: {s} {d}\n", .{ id, status.last_k });
            try stdout.print("copy lag bytes: {d}\n", .{status.copy_lag_bytes});
            try stdout.print("retained bytes: {d}\n", .{status.retained_bytes});
            try stdout.print("producer: {s}\n", .{if (status.producer_running) "running" else "stopped"});
            if (status.history_adoption_pending) {
                const main_id = if (status.main_history_id) |m| std.fmt.bytesToHex(m, .lower) else @as([32]u8, @splat('0'));
                try stdout.print("history adoption: pending (main {s})\n", .{if (status.main_history_id != null) @as([]const u8, &main_id) else "none"});
            } else {
                try stdout.writeAll("history adoption: done\n");
            }
            try stdout.print("path adoption pending: {d}\n", .{status.path_adoption_pending});
            try stdout.print("open prepared records: {d}\n", .{status.open_prepared_records});
            try stdout.print("retired prepared sidecars: {d}\n", .{status.retired_prepared_sidecars});
            if (status.invalidated) {
                try stdout.print("invalidated: {s} (last valid {d}, at {d} ms)\n", .{ reason, status.invalidation_last_valid_k, status.invalidation_time_ms });
            } else {
                try stdout.writeAll("invalidated: no\n");
            }
        },
        .json => {
            try stdout.writeAll("{\n");
            try stdout.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stdout.writeAll("  \"status\": \"ok\",\n");
            try stdout.writeAll("  \"command\": \"replication status\",\n");
            try stdout.writeAll("  \"path\": ");
            try writeJsonString(stdout, path);
            try stdout.print(",\n  \"replication_enabled\": {}", .{status.enabled});
            try stdout.print(",\n  \"history_id\": \"{s}\",\n  \"last_k\": {d}", .{ id, status.last_k });
            try stdout.print(",\n  \"copy_lag_bytes\": {d},\n  \"retained_bytes\": {d}", .{ status.copy_lag_bytes, status.retained_bytes });
            try stdout.print(",\n  \"producer_running\": {}", .{status.producer_running});
            try stdout.print(",\n  \"history_adoption_pending\": {}", .{status.history_adoption_pending});
            if (status.main_history_id) |m| {
                try stdout.print(",\n  \"main_history_id\": \"{s}\"", .{&std.fmt.bytesToHex(m, .lower)});
            } else {
                try stdout.writeAll(",\n  \"main_history_id\": null");
            }
            try stdout.print(",\n  \"path_adoption_pending\": {d}", .{status.path_adoption_pending});
            try stdout.print(",\n  \"open_prepared_records\": {d},\n  \"retired_prepared_sidecars\": {d}", .{ status.open_prepared_records, status.retired_prepared_sidecars });
            if (status.invalidated) {
                try stdout.print(",\n  \"invalidation\": {{\"reason\": \"{s}\", \"last_valid_k\": {d}, \"time_ms\": {d}}}\n}}\n", .{ reason, status.invalidation_last_valid_k, status.invalidation_time_ms });
            } else {
                try stdout.writeAll(",\n  \"invalidation\": null\n}\n");
            }
        },
    }
}
