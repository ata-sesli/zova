//! `zova index build|resume|cancel|status`: run an online index build,
//! continue or cancel one an earlier execution left, and report builds'
//! durable status (#419, docs/online-index.md). SIGINT and SIGTERM (on
//! Windows, Ctrl-C and Ctrl-Break) stop a running build at the next step
//! boundary; the build stays resumable and is never cancelled implicitly.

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

const usage_message = "index accepts build <file.zova> <create-index-sql>, resume <file.zova> <name>, cancel <file.zova> <name>, or status <file.zova> [name]";

const Action = enum { build, @"resume", cancel, status };

const Args = struct {
    action: Action,
    format: OutputFormat = .text,
    path: []const u8,
    operand: ?[]const u8 = null,
};

fn parseArgs(args: []const []const u8) ?Args {
    if (args.len == 0) return null;
    const action = std.meta.stringToEnum(Action, args[0]) orelse return null;
    var parsed: Args = .{ .action = action, .path = "" };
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
    if (action != .status and positional_len != 2) return null;
    parsed.path = positional[0];
    if (positional_len == 2) parsed.operand = positional[1];
    return parsed;
}

fn commandName(action: Action) []const u8 {
    return switch (action) {
        .build => "index build",
        .@"resume" => "index resume",
        .cancel => "index cancel",
        .status => "index status",
    };
}

pub fn indexCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseArgs(args) orelse {
        const format: OutputFormat = if (argsContain(args, "--json")) .json else .text;
        return usageErrorFormat(stderr, "index", format, usage_message);
    };
    const command = commandName(parsed.action);
    const path = try allocator.dupeSentinel(u8, parsed.path, 0);
    defer allocator.free(path);
    // Before the build starts: a signal during the start stops the build
    // before its first step.
    const signals: ?StopSignals = if (parsed.action == .status) null else StopSignals.install();
    defer if (signals) |s| s.uninstall();
    var db = (if (parsed.action == .status) openInspectionDatabase(ctx, path) else openDatabase(ctx, path)) catch |err| {
        if (parsed.action == .status) return openErrorFormat(stderr, command, parsed.format, err);
        return readWriteErrorFormat(stderr, command, parsed.format, parsed.path, err, openErrorFormat);
    };
    defer db.deinit();

    if (parsed.action == .status) return statusCommand(allocator, &db, parsed, stdout, stderr);

    const operand = parsed.operand.?;
    var early: ?zova.Database.IndexBuildViolation = null;
    defer if (early) |*v| v.deinit(allocator);
    const opened: ?*zova.Database.IndexBuild = switch (parsed.action) {
        .build => db.startIndexBuild(allocator, operand, .{}, &early),
        .@"resume" => db.resumeIndexBuild(allocator, operand, .{}),
        .cancel => db.cancelIndexBuild(allocator, operand, .{}),
        .status => unreachable,
    } catch |err| {
        if (early) |v| return refusedError(stderr, command, parsed.format, v);
        return readWriteErrorFormat(stderr, command, parsed.format, parsed.path, err, operationalErrorFormat);
    };
    // `IF NOT EXISTS` with the index present: nothing to build.
    const build = opened orelse {
        try writeRunResult(stdout, parsed.format, command, parsed.path, null);
        return ExitCode.ok;
    };
    defer build.deinit();

    const done = runUntilStopped(build) catch |err| {
        if (err == error.Constraint) {
            if (build.violation()) |v| return refusedError(stderr, command, parsed.format, v);
        }
        return readWriteErrorFormat(stderr, command, parsed.format, parsed.path, err, operationalErrorFormat);
    };
    if (!done) {
        const code = try operationalErrorFormat(stderr, command, parsed.format, error.Interrupted);
        if (parsed.format == .text) try stderr.print("{s}: stopped at a step boundary; the build is resumable\n", .{command});
        return code;
    }
    try writeRunResult(stdout, parsed.format, command, parsed.path, build.progress());
    return ExitCode.ok;
}

/// Set by a stop signal while a build runs; an atomic store is safe in a
/// handler.
var stop_requested = std.atomic.Value(bool).init(false);

const StopSignals = if (builtin.os.tag == .windows) WindowsStopSignals else PosixStopSignals;

const PosixStopSignals = struct {
    previous_int: std.posix.Sigaction,
    previous_term: std.posix.Sigaction,

    fn handle(_: std.posix.SIG) callconv(.c) void {
        stop_requested.store(true, .seq_cst);
    }

    fn install() PosixStopSignals {
        stop_requested.store(false, .seq_cst);
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = handle },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        var signals: PosixStopSignals = undefined;
        std.posix.sigaction(.INT, &action, &signals.previous_int);
        std.posix.sigaction(.TERM, &action, &signals.previous_term);
        return signals;
    }

    fn uninstall(self: *const PosixStopSignals) void {
        std.posix.sigaction(.INT, &self.previous_int, null);
        std.posix.sigaction(.TERM, &self.previous_term, null);
    }
};

/// The C runtime turns the console's Ctrl-C into SIGINT and Ctrl-Break into
/// SIGBREAK, and runs the handler on a thread of its own. Windows never
/// delivers SIGTERM.
const WindowsStopSignals = struct {
    previous_int: ?*const anyopaque,
    previous_break: ?*const anyopaque,

    const sigint = 2;
    const sigbreak = 21;

    extern "c" fn signal(sig: c_int, handler: ?*const anyopaque) ?*const anyopaque;

    fn handle(sig: c_int) callconv(.c) void {
        // The runtime resets the signal to its default, which ends the
        // process, before it calls the handler.
        _ = signal(sig, &handle);
        stop_requested.store(true, .seq_cst);
    }

    fn install() WindowsStopSignals {
        stop_requested.store(false, .seq_cst);
        return .{ .previous_int = signal(sigint, &handle), .previous_break = signal(sigbreak, &handle) };
    }

    fn uninstall(self: *const WindowsStopSignals) void {
        _ = signal(sigint, self.previous_int);
        _ = signal(sigbreak, self.previous_break);
    }
};

/// Step until done (true) or until a stop signal arrives between steps
/// (false). Each step commits or rolls back on its own, so stopping (or
/// dying) at any point leaves a resumable build.
fn runUntilStopped(build: *zova.Database.IndexBuild) zova.Error!bool {
    while (!stop_requested.load(.seq_cst)) {
        if (try build.step()) return true;
    }
    return false;
}

/// `Constraint` from a unique build that found a duplicate key, naming the
/// key; nothing of the build is left.
fn refusedError(stderr: *std.Io.Writer, command: []const u8, format: OutputFormat, violation: zova.Database.IndexBuildViolation) !u8 {
    switch (format) {
        .text => {
            const code = try operationalErrorFormat(stderr, command, format, error.Constraint);
            try stderr.print("{s}: duplicate key ({s}):", .{ command, @tagName(violation.at) });
            for (violation.key, 0..) |part, i| try stderr.print("{s} {s}", .{ if (i == 0) "" else ",", part });
            try stderr.writeAll("\n");
            return code;
        },
        .json => {
            try stderr.writeAll("{\n");
            try stderr.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stderr.writeAll("  \"status\": \"error\",\n");
            try stderr.print("  \"command\": \"{s}\",\n", .{command});
            try stderr.writeAll("  \"kind\": \"operation failed\",\n");
            try stderr.writeAll("  \"error\": \"Constraint\",\n");
            try stderr.print("  \"violation\": {{\"at\": \"{s}\", \"key\": [", .{@tagName(violation.at)});
            for (violation.key, 0..) |part, i| {
                if (i != 0) try stderr.writeAll(", ");
                try writeJsonString(stderr, part);
            }
            try stderr.writeAll("]}\n}\n");
            // operationalErrorFormat's code for Constraint.
            return ExitCode.open;
        },
    }
}

fn writeRunResult(stdout: *std.Io.Writer, format: OutputFormat, command: []const u8, path: []const u8, progress: ?zova.Database.IndexBuildProgress) !void {
    switch (format) {
        .text => {
            try stdout.print("{s}: ok\n", .{command});
            try stdout.print("path: {s}\n", .{path});
            if (progress) |p| {
                try stdout.print("batches: {d}\nsnapshots: {d}\n", .{ p.batches, p.snapshots });
            } else {
                try stdout.writeAll("index exists: nothing to build\n");
            }
        },
        .json => {
            try stdout.writeAll("{\n");
            try stdout.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stdout.writeAll("  \"status\": \"ok\",\n");
            try stdout.print("  \"command\": \"{s}\",\n", .{command});
            try stdout.writeAll("  \"path\": ");
            try writeJsonString(stdout, path);
            if (progress) |p| {
                try stdout.print(",\n  \"built\": true,\n  \"batches\": {d},\n  \"snapshots\": {d}\n}}\n", .{ p.batches, p.snapshots });
            } else {
                try stdout.writeAll(",\n  \"built\": false\n}\n");
            }
        },
    }
}

fn statusCommand(allocator: std.mem.Allocator, db: *zova.Database, parsed: Args, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !u8 {
    const command = commandName(.status);
    var statuses: []zova.Database.IndexBuildStatus = &.{};
    var owned = false;
    var one: [1]zova.Database.IndexBuildStatus = undefined;
    if (parsed.operand) |name| {
        const status = db.indexBuildStatus(allocator, name) catch |err| return operationalErrorFormat(stderr, command, parsed.format, err);
        if (status) |s| {
            one[0] = s;
            statuses = one[0..1];
        }
    } else {
        statuses = db.listIndexBuilds(allocator) catch |err| return operationalErrorFormat(stderr, command, parsed.format, err);
        owned = true;
    }
    defer {
        for (statuses) |*status| status.deinit(allocator);
        if (owned) allocator.free(statuses);
    }
    if (parsed.operand != null and statuses.len == 0) {
        return operationalErrorFormat(stderr, command, parsed.format, error.NotFound);
    }
    switch (parsed.format) {
        .text => {
            try stdout.writeAll("index status: ok\n");
            try stdout.print("path: {s}\n", .{parsed.path});
            try stdout.print("builds: {d}\n", .{statuses.len});
            for (statuses) |status| {
                try stdout.print("index: {s}\n", .{status.name});
                try stdout.print("  table: {s}\n  state: {s}\n  unique: {s}\n  batches: {d}\n", .{ status.table, @tagName(status.state), if (status.unique) "yes" else "no", status.batches });
                try stdout.print("  target: {s}\n", .{status.target_sql});
            }
        },
        .json => {
            try stdout.writeAll("{\n");
            try stdout.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stdout.writeAll("  \"status\": \"ok\",\n");
            try stdout.print("  \"command\": \"{s}\",\n", .{command});
            try stdout.writeAll("  \"path\": ");
            try writeJsonString(stdout, parsed.path);
            try stdout.writeAll(",\n  \"builds\": [");
            for (statuses, 0..) |status, i| {
                try stdout.writeAll(if (i == 0) "\n    {\"name\": " else ",\n    {\"name\": ");
                try writeJsonString(stdout, status.name);
                try stdout.writeAll(", \"table\": ");
                try writeJsonString(stdout, status.table);
                try stdout.print(", \"state\": \"{s}\", \"unique\": {}, \"batches\": {d}, \"target_sql\": ", .{ @tagName(status.state), status.unique, status.batches });
                try writeJsonString(stdout, status.target_sql);
                try stdout.writeAll(", \"index_sql\": ");
                if (status.index_sql) |sql| try writeJsonString(stdout, sql) else try stdout.writeAll("null");
                try stdout.writeAll("}");
            }
            try stdout.writeAll(if (statuses.len == 0) "]\n}\n" else "\n  ]\n}\n");
        },
    }
    return ExitCode.ok;
}
