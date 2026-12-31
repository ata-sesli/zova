//! CLI help, error output, and shared JSON/diagnostic rendering.

const std = @import("std");
const zova = @import("zova");

const DiagnosticIssue = @import("types.zig").DiagnosticIssue;
const DiagnosticIssueArea = @import("types.zig").DiagnosticIssueArea;
const DiagnosticIssueCounts = @import("types.zig").DiagnosticIssueCounts;
const DiagnosticReport = @import("types.zig").DiagnosticReport;
const DiagnosticSeverityCounts = @import("types.zig").DiagnosticSeverityCounts;
const ExitCode = @import("common.zig").ExitCode;
const takeCheckDetail = @import("common.zig").takeCheckDetail;
const IntegrityFailure = @import("integrity.zig").Failure;
const OutputFormat = @import("types.zig").OutputFormat;
const cli_json_version = @import("common.zig").cli_json_version;
const isExtensionHealthError = @import("common.zig").isExtensionHealthError;

pub fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\usage:
        \\  zova [--extension <bundle.zovaext> ...] <command>
        \\  zova --version
        \\  zova --help
        \\  zova info <file.zova>
        \\  zova info --json <file.zova>
        \\  zova stats [--json] [--limit <n>] <file.zova>
        \\  zova objects [--json] [--limit <n>] [--store <name>] <file.zova>
        \\  zova object [--json] [--limit <n>] [--store <name>] <file.zova> <object-id>
        \\  zova chunks [--json] [--limit <n>] [--store <name>] <file.zova>
        \\  zova chunk [--json] [--limit <n>] [--store <name>] <file.zova> <chunk-id>
        \\  zova vectors [--json] [--limit <n>] [--store <name>] <file.zova>
        \\  zova vector-collection [--json] [--limit <n>] [--store <name>] <file.zova> <name>
        \\  zova graphs [--json] [--limit <n>] [--store <name>] <file.zova>
        \\  zova graph [--json] [--store <name>] <file.zova> <graph>
        \\  zova graph-node [--json] [--store <name>] <file.zova> <graph> <node-id>
        \\  zova graph-neighbors [--json] [--incoming] [--edge-type <type>] [--limit <n>] [--store <name>] <file.zova> <graph> <node-id>
        \\  zova graph-walk [--json] [--edge-type <type>] [--max-depth <n>] [--limit <n>] [--store <name>] <file.zova> <graph> <node-id>
        \\  zova tables [--json] [--limit <n>] <file.zova>
        \\  zova check [--deep] <file.zova>
        \\  zova check --json [--deep] <file.zova>
        \\  zova doctor [--json] [--limit <n>] <file.zova>
        \\  zova salvage --dry-run [--json] [--limit <n>] <source.zova>
        \\  zova salvage [--json] [--limit <n>] <source.zova> <destination.zova>
        \\  zova backup [--json] [--no-verify] [--progress] [--store-files] <source.zova> <destination.zova>
        \\  zova compact [--json] [--no-verify] [--progress] [--store-files] <source.zova> <destination.zova>
        \\  zova reclaim [--json] [--max-pages <n>] <file.zova>
        \\  zova replication enable [--json] [--policy invalidate|retain|backpressure] [--copy-lag-limit <bytes>] [--retention-limit <bytes>] [--min-cut-interval <ms>] <main.zova>
        \\  zova replication set [--json] [--policy invalidate|retain|backpressure] [--copy-lag-limit <bytes>] [--retention-limit <bytes>] [--min-cut-interval <ms>] <main.zova>
        \\  zova replication disable [--json] <main.zova>
        \\  zova replication status [--json] <main.zova>
        \\  zova replication remint [--json] <main.zova>
        \\  zova replication token [--json] <main.zova>
        \\  zova replication produce [--json] [--min-cut-interval <ms>] <main.zova>
        \\  zova replication export [--json] [--standby <name>] <main.zova> <bootstrap-dir>
        \\  zova replication ack [--json] <main.zova> <standby-name> <history-id> <received-k> <applied-k>
        \\  zova replication forget [--json] <main.zova> <standby-name>
        \\  zova replication standby create [--json] <standby.zova> <bootstrap-dir>
        \\  zova replication standby status [--json] <standby.zova>
        \\  zova replication standby promote [--json] <standby.zova>
        \\  zova tracking status [--json] <file.zova> [table]
        \\  zova index build [--json] <file.zova> <create-index-sql>
        \\  zova index resume [--json] <file.zova> <name>
        \\  zova index cancel [--json] <file.zova> <name>
        \\  zova index status [--json] <file.zova> [name]
        \\  zova restore [--json] [--no-verify] [--store-files] <backup.zova> <destination.zova>
        \\  zova split (--objects | --vectors | --graphs) [--json] [--name <name>] <main.zova> <store.zova>
        \\  zova object-store create [--json] <objects.zova>
        \\  zova object-store bind [--json] [--name <name>] <main.zova> <objects.zova>
        \\  zova object-store info [--json] [--name <name>] <main.zova>
        \\  zova object-store unbind [--json] [--name <name>] <main.zova>
        \\  zova vector-store create [--json] <vectors.zova>
        \\  zova vector-store bind [--json] [--name <name>] <main.zova> <vectors.zova>
        \\  zova vector-store info [--json] [--name <name>] <main.zova>
        \\  zova vector-store unbind [--json] [--name <name>] <main.zova>
        \\  zova graph-store create [--json] <graphs.zova>
        \\  zova graph-store bind [--json] [--name <name>] <main.zova> <graphs.zova>
        \\  zova graph-store info [--json] [--name <name>] <main.zova>
        \\  zova graph-store unbind [--json] [--name <name>] <main.zova>
        \\  zova relocate-stores [--json] <main.zova> <kind>-store:<name>=<path>...
        \\  zova drop-lost-stores [--json] <main.zova> <kind>-store:<name>... --confirm-data-loss
        \\    [--relocate <kind>-store:<name>=<path>]... [--commit-prepared <id> | --abort-prepared <id>]...
        \\  zova format [--json] <database.zova>
        \\  zova migrate [--json] [--no-verify] [--dry-run] [--progress] <source.zova> <destination.zova>
        \\  zova extension list [--json] <file.zova>
        \\  zova extension info [--json] <file.zova> <name>
        \\  zova extension check [--json] <file.zova> [name]
        \\  zova extension drop [--json] <file.zova> <name>
        \\  zova extension install [--json] <file.zova> <name>
        \\  zova extension upgrade [--json] <file.zova> <name>
        \\  zova extension rebuild [--json] <file.zova> <name>
        \\  zova extension trust [--json] <bundle.zovaext>
        \\  zova extension untrust [--json] <bundle.zovaext|name>
        \\  zova extension trusted [--json]
        \\  zova extension scaffold [--json] <dir> --name <name> --version <version>
        \\  zova extension build [--json] <dir>
        \\  zova extension pack [--json] <dir> --out <bundle.zovaext>
        \\  zova extension verify [--json] [--smoke] <bundle.zovaext>
        \\
        \\commands:
        \\  format inspect storage format and migration compatibility without mutation
        \\  migrate copy a database forward into the current storage format
        \\  info   print a bounded summary of a current-format Zova database
        \\  stats  print deeper bounded storage statistics
        \\  objects list bounded object metadata
        \\  object  inspect one object manifest without reading object bytes
        \\  chunks  list bounded chunk metadata
        \\  chunk   inspect one chunk reference summary without reading chunk bytes
        \\  vectors list bounded vector collection metadata without vector values
        \\  vector-collection inspect one collection and bounded vector ids
        \\  graphs list bounded graph metadata
        \\  graph inspect one graph summary
        \\  graph-node inspect one graph node without user row/object/vector data
        \\  graph-neighbors list bounded incoming or outgoing neighbors
        \\  graph-walk walk directed graph edges with depth and result bounds
        \\  tables  list bounded user/private table names without schema or rows
        \\  check  validate Zova identity/schema, store epochs and SQLite quick_check (--deep: integrity_check)
        \\  doctor explain database health and suggested recovery actions
        \\  salvage plan or copy best-effort recovery without mutating the source
        \\  backup create a verified snapshot copy without overwriting destination
        \\  compact create a verified space-reclaiming copy with VACUUM INTO
        \\  reclaim release free pages of incremental auto-vacuum files in place
        \\  restore restore a backup into a new destination file
        \\  split  move existing single-file object, vector, or graph storage into a new bound store
        \\  object-store manage bound object stores
        \\  vector-store manage bound vector stores
        \\  graph-store manage bound graph stores
        \\  relocate-stores save the new paths of store files that were moved, so that the set opens again
        \\  drop-lost-stores remove stores whose files are lost, with all their data, so that the set opens again
        \\
        \\bound stores:
        \\  a database binds at most 30 stores, each named 1 to 32 characters of a-z, 0-9 and _
        \\  --name <name> picks the store bind, info, unbind and split act on; default: default
        \\  info without --name lists every store of the kind
        \\  --store <name> picks the store a read command reads; default: default
        \\  backup, compact and restore copy a set whose stores are all named default into one file,
        \\  which holds only Zova's storage of each store; --store-files copies each store into its
        \\  own file beside the destination instead, keeping every table in it
        \\  extension inspect, trust, load, and manage process-provided extensions
        \\
        \\exit codes:
        \\  0 healthy/success
        \\  1 unexpected internal error
        \\  2 usage error
        \\  3 open or Zova identity error
        \\  4 integrity or corruption check failure
        \\
    );
}

pub fn usageError(stderr: *std.Io.Writer, message: []const u8) !u8 {
    try stderr.print("usage error: {s}\n\n", .{message});
    try writeUsage(stderr);
    return ExitCode.usage;
}

pub fn usageErrorFormat(stderr: *std.Io.Writer, command: []const u8, format: OutputFormat, message: []const u8) !u8 {
    switch (format) {
        .text => return usageError(stderr, message),
        .json => {
            try writeJsonErrorHead(stderr, command, "error", message);
            try stderr.writeAll("\n}\n");
        },
    }
    return ExitCode.usage;
}

/// One line of text output: `format`, the name of `err`, and the engine's
/// detail of `err` if it recorded one.
pub fn writeErrorLine(stderr: *std.Io.Writer, comptime format: []const u8, args: anytype, err: anyerror) !void {
    try stderr.print(format ++ ": {s}", args ++ .{@errorName(err)});
    if (errorDetail(err)) |detail| try writeErrorDetail(stderr, detail);
    try stderr.writeByte('\n');
}

fn writeErrorDetail(stderr: *std.Io.Writer, detail: []const u8) !void {
    try stderr.writeAll(": ");
    try writeDetail(stderr, detail);
}

/// A path in the detail may hold a newline.
fn writeDetail(stderr: *std.Io.Writer, detail: []const u8) !void {
    for (detail) |byte| {
        if (std.ascii.isControl(byte)) try stderr.print("\\x{x:0>2}", .{byte}) else try stderr.writeByte(byte);
    }
}

fn errorDetail(err: anyerror) ?[]const u8 {
    if (takeCheckDetail(err)) |detail| return detail;
    const detail = zova.takeErrorDetail(err) orelse return null;
    return std.mem.cutPrefix(u8, detail, "zova: ") orelse detail;
}

/// Why an open returned `MigrationRequired`: a 1.x database, or one without
/// the cross-file commit protocol.
pub fn migrationRequiredMessage() []const u8 {
    return errorDetail(error.MigrationRequired) orelse zova.migration_required_message;
}

fn operationalErrorExitCode(err: anyerror) u8 {
    return switch (err) {
        error.Corrupt,
        error.ObjectCorrupt,
        error.ObjectNotFound,
        error.ObjectChunkNotFound,
        error.VectorCorrupt,
        error.VectorCollectionNotFound,
        error.VectorNotFound,
        => ExitCode.check_failed,
        else => ExitCode.open,
    };
}

pub fn operationalErrorFormat(stderr: *std.Io.Writer, command: []const u8, format: OutputFormat, err: anyerror) !u8 {
    const exit_code = operationalErrorExitCode(err);
    const label = if (exit_code == ExitCode.check_failed) "verification failed" else "operation failed";
    switch (format) {
        .text => try writeErrorLine(stderr, "{s}: {s}", .{ command, label }, err),
        .json => try writeJsonErrorWithKind(stderr, command, label, err),
    }
    return exit_code;
}

/// A read-write command that got `Busy` (#299). Under the multi-writer
/// commit protocol a running writer alone does not block one: another handle
/// writes to what the command needs, or holds every writer slot.
pub fn writerBusyFormat(stderr: *std.Io.Writer, command: []const u8, format: OutputFormat, path: []const u8) !u8 {
    const reason = errorDetail(error.Busy) orelse "another handle is writing to it or holds every writer slot; retry, close it, or use a read-only command";
    switch (format) {
        .text => {
            try stderr.print("zova: {s} is busy: ", .{path});
            try writeDetail(stderr, reason);
            try stderr.writeByte('\n');
        },
        .json => {
            try stderr.writeAll("{\n");
            try stderr.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stderr.writeAll("  \"status\": \"error\",\n");
            try stderr.writeAll("  \"command\": ");
            try writeJsonString(stderr, command);
            try stderr.writeAll(",\n  \"kind\": \"busy\",\n  \"error\": \"busy\",\n  \"message\": ");
            try writeJsonStringFormat(stderr, "zova: {s} is busy: {s}", .{ path, reason });
            try stderr.writeAll("\n}\n");
        },
    }
    return ExitCode.open;
}

/// The error of a read-write command on `path`: `Busy` gets the writer
/// message, anything else `fallback`'s report.
pub fn readWriteErrorFormat(
    stderr: *std.Io.Writer,
    command: []const u8,
    format: OutputFormat,
    path: []const u8,
    err: anyerror,
    comptime fallback: fn (*std.Io.Writer, []const u8, OutputFormat, anyerror) anyerror!u8,
) !u8 {
    if (err == error.Busy) return writerBusyFormat(stderr, command, format, path);
    return fallback(stderr, command, format, err);
}

pub fn openErrorFormat(stderr: *std.Io.Writer, command: []const u8, format: OutputFormat, err: anyerror) !u8 {
    if (isExtensionHealthError(err)) {
        switch (format) {
            .text => try writeErrorLine(stderr, "{s}: extension failed", .{command}, err),
            .json => try writeJsonErrorWithKind(stderr, command, "extension failed", err),
        }
        return ExitCode.check_failed;
    }

    switch (format) {
        .text => if (err == error.MigrationRequired)
            try stderr.print("{s} open failed: {s}: {s}\n", .{ command, @errorName(err), migrationRequiredMessage() })
        else
            try writeErrorLine(stderr, "{s} open failed", .{command}, err),
        .json => if (err == error.MigrationRequired)
            try writeJsonErrorWithKindAndMessage(stderr, command, "error", @errorName(err), migrationRequiredMessage())
        else
            try writeJsonErrorWithKind(stderr, command, "error", err),
    }
    return ExitCode.open;
}

/// `openErrorFormat` with a detail of `err` that was taken before.
pub fn openErrorWithDetail(stderr: *std.Io.Writer, command: []const u8, format: OutputFormat, err: anyerror, detail: ?[]const u8) !u8 {
    const text = detail orelse return openErrorFormat(stderr, command, format, err);
    const message = std.mem.cutPrefix(u8, text, "zova: ") orelse text;
    switch (format) {
        .text => {
            try stderr.print("{s} open failed: {s}", .{ command, @errorName(err) });
            try writeErrorDetail(stderr, message);
            try stderr.writeByte('\n');
        },
        .json => {
            try writeJsonErrorHead(stderr, command, "error", @errorName(err));
            try stderr.writeAll(",\n  \"message\": ");
            try writeJsonStringFormat(stderr, "{f}", .{std.unicode.fmtUtf8(message)});
            try stderr.writeAll("\n}\n");
        },
    }
    return ExitCode.open;
}

pub fn checkErrorFormat(stderr: *std.Io.Writer, command: []const u8, format: OutputFormat, message: []const u8, err: anyerror) !u8 {
    switch (format) {
        .text => try writeErrorLine(stderr, "{s}", .{message}, err),
        .json => try writeJsonErrorWithKind(stderr, command, message, err),
    }
    return ExitCode.check_failed;
}

/// The file whose `integrity_check` did not end with `ok`, and why. A check
/// that stopped before its end found no damage, so it is an operation that
/// failed.
pub fn integrityFailureFormat(stderr: *std.Io.Writer, command: []const u8, format: OutputFormat, failure: IntegrityFailure) !u8 {
    const label = if (failure.damage) "sqlite integrity_check failed" else "sqlite integrity_check did not finish";
    switch (format) {
        .text => {
            try stderr.print("{s}: {s}", .{ label, @errorName(failure.err) });
            try writeErrorDetail(stderr, failure.message);
            try stderr.writeByte('\n');
        },
        .json => {
            try writeJsonErrorHead(stderr, command, label, @errorName(failure.err));
            try stderr.writeAll(",\n  \"message\": ");
            try writeJsonStringFormat(stderr, "{f}", .{std.unicode.fmtUtf8(failure.message)});
            try stderr.writeAll("\n}\n");
        },
    }
    return if (failure.damage) ExitCode.check_failed else ExitCode.open;
}

pub fn doctorCheckErrorFormat(stderr: *std.Io.Writer, format: OutputFormat, source_path: []const u8, message: []const u8, err: anyerror) !u8 {
    switch (format) {
        .text => {
            try stderr.print("Zova doctor: {s}\n", .{source_path});
            try writeErrorLine(stderr, "status: needs_attention\nerror: {s}", .{message}, err);
            try stderr.writeAll("suggested_actions:\n");
            try writeSuggestedActionsText(stderr, source_path, true);
        },
        .json => {
            try stderr.writeAll("{\n");
            try stderr.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stderr.writeAll("  \"status\": \"needs_attention\",\n");
            try stderr.writeAll("  \"command\": \"doctor\",\n");
            try stderr.writeAll("  \"source_path\": ");
            try writeJsonString(stderr, source_path);
            try stderr.writeAll(",\n  \"error\": ");
            try writeJsonString(stderr, message);
            try stderr.writeAll(",\n  \"kind\": ");
            try writeJsonString(stderr, @errorName(err));
            try writeJsonErrorDetail(stderr, err);
            try stderr.writeAll(",\n  \"suggested_actions\": ");
            try writeSuggestedActionsJson(stderr, source_path, true);
            try stderr.writeAll("\n}\n");
        },
    }
    return ExitCode.check_failed;
}

pub fn deepCheckErrorFormat(stderr: *std.Io.Writer, format: OutputFormat, err: anyerror) !u8 {
    const label = switch (err) {
        error.ObjectCorrupt,
        error.ObjectNotFound,
        error.ObjectChunkNotFound,
        => "object corruption",
        error.VectorCorrupt,
        error.VectorCollectionNotFound,
        error.VectorNotFound,
        => "vector corruption",
        else => "deep check failed",
    };
    switch (format) {
        .text => try writeErrorLine(stderr, "{s}", .{label}, err),
        .json => try writeJsonErrorWithKind(stderr, "check", label, err),
    }
    return ExitCode.check_failed;
}

pub fn inspectErrorFormat(stderr: *std.Io.Writer, command: []const u8, format: OutputFormat, err: anyerror) !u8 {
    const label = switch (err) {
        error.ObjectNotFound,
        error.ObjectChunkNotFound,
        => "not found",
        error.ObjectCorrupt => "object corruption",
        else => "inspection failed",
    };
    switch (format) {
        .text => try writeErrorLine(stderr, "{s}: {s}", .{ command, label }, err),
        .json => try writeJsonErrorWithKind(stderr, command, label, err),
    }
    return ExitCode.check_failed;
}

pub fn vectorInspectErrorFormat(stderr: *std.Io.Writer, command: []const u8, format: OutputFormat, err: anyerror) !u8 {
    const label = switch (err) {
        error.VectorCollectionNotFound => "not found",
        error.VectorCorrupt => "vector corruption",
        else => "inspection failed",
    };
    switch (format) {
        .text => try writeErrorLine(stderr, "{s}: {s}", .{ command, label }, err),
        .json => try writeJsonErrorWithKind(stderr, command, label, err),
    }
    return ExitCode.check_failed;
}

pub fn graphInspectErrorFormat(stderr: *std.Io.Writer, command: []const u8, format: OutputFormat, err: anyerror) !u8 {
    const label = switch (err) {
        error.GraphNotFound,
        error.GraphNodeNotFound,
        error.GraphEdgeNotFound,
        => "not found",
        error.GraphInvalid => "invalid graph input",
        else => "inspection failed",
    };
    switch (format) {
        .text => try writeErrorLine(stderr, "{s}: {s}", .{ command, label }, err),
        .json => try writeJsonErrorWithKind(stderr, command, label, err),
    }
    return ExitCode.check_failed;
}

pub fn writeStringArrayJson(stdout: *std.Io.Writer, items: []const []const u8) !void {
    try stdout.writeAll("[");
    for (items, 0..) |item, index| {
        if (index != 0) try stdout.writeAll(", ");
        try writeJsonString(stdout, item);
    }
    try stdout.writeAll("]");
}

pub fn writeNullableJsonString(writer: *std.Io.Writer, value: ?[]const u8) !void {
    if (value) |actual| {
        try writeJsonString(writer, actual);
    } else {
        try writer.writeAll("null");
    }
}

pub fn writeSuggestedActionsText(writer: *std.Io.Writer, source_path: []const u8, has_issues: bool) !void {
    if (!has_issues) {
        try writer.writeAll("  no action needed\n");
        return;
    }
    try writer.writeAll("  restore from a recent backup if available\n");
    try writer.print("  run zova check --deep {s}\n", .{source_path});
    try writer.print("  run zova salvage --dry-run {s}\n", .{source_path});
    try writer.print("  run zova salvage {s} <destination.zova>\n", .{source_path});
}

pub fn writeSuggestedActionsJson(writer: *std.Io.Writer, source_path: []const u8, has_issues: bool) !void {
    try writeSuggestedActionsJsonForIssues(writer, source_path, has_issues, null);
}

pub fn writeSuggestedActionsJsonForIssues(writer: *std.Io.Writer, source_path: []const u8, has_issues: bool, issue_counts: ?DiagnosticIssueCounts) !void {
    _ = source_path;
    if (!has_issues) {
        try writer.writeAll("[\"no action needed\"]");
        return;
    }
    try writer.writeAll("[");
    try writeJsonString(writer, "restore from a recent backup if available");
    try writer.writeAll(", ");
    try writeJsonString(writer, "run zova check --deep <file.zova>");
    try writer.writeAll(", ");
    try writeJsonString(writer, "run zova salvage --dry-run <file.zova>");
    try writer.writeAll(", ");
    try writeJsonString(writer, "run zova salvage <file.zova> <destination.zova>");
    if (issue_counts) |counts| {
        if (counts.extension != 0) {
            try writer.writeAll(", ");
            try writeJsonString(writer, "run zova extension list <file.zova>");
            try writer.writeAll(", ");
            try writeJsonString(writer, "run zova extension check <file.zova>");
            try writer.writeAll(", ");
            try writeJsonString(writer, "pass trusted dynamic bundles with zova --extension <bundle.zovaext> ... when required");
            try writer.writeAll(", ");
            try writeJsonString(writer, "run zova extension trust <bundle.zovaext> before using an untrusted bundle");
        }
    }
    try writer.writeAll("]");
}

pub fn writeExtensionSuggestedActionsText(writer: *std.Io.Writer, source_path: []const u8) !void {
    if (source_path.len != 0) {
        try writer.print("  run zova extension list {s}\n", .{source_path});
        try writer.print("  run zova extension check {s}\n", .{source_path});
    } else {
        try writer.writeAll("  run zova extension list <file.zova>\n");
        try writer.writeAll("  run zova extension check <file.zova>\n");
    }
    try writer.writeAll("  pass trusted dynamic bundles with zova --extension <bundle.zovaext> ... when required\n");
    try writer.writeAll("  run zova extension trust <bundle.zovaext> before using an untrusted bundle\n");
}

pub fn writeDiagnosticIssueCountsJson(writer: *std.Io.Writer, counts: DiagnosticIssueCounts) !void {
    try writer.print(
        \\{{
        \\    "sqlite": {d},
        \\    "bound_store": {d},
        \\    "extension": {d},
        \\    "object": {d},
        \\    "chunk": {d},
        \\    "vector": {d},
        \\    "graph": {d}
        \\  }}
    , .{ counts.sqlite, counts.bound_store, counts.extension, counts.object, counts.chunk, counts.vector, counts.graph });
}

pub fn writeDiagnosticSeverityCountsJson(writer: *std.Io.Writer, counts: DiagnosticSeverityCounts) !void {
    try writer.print(
        \\{{
        \\    "info": {d},
        \\    "warning": {d},
        \\    "error": {d},
        \\    "fatal": {d}
        \\  }}
    , .{ counts.info, counts.warning, counts.errors, counts.fatal });
}

pub fn writeDiagnosticIssuesJson(writer: *std.Io.Writer, issues: []const DiagnosticIssue) !void {
    try writer.writeAll("[");
    for (issues, 0..) |issue, index| {
        if (index != 0) try writer.writeAll(", ");
        try writer.writeAll("{\"area\": ");
        try writeJsonString(writer, diagnosticIssueAreaText(issue.area));
        try writer.writeAll(", \"kind\": ");
        try writeJsonString(writer, issue.kind);
        try writer.writeAll(", \"severity\": ");
        try writeJsonString(writer, issue.severity);
        try writer.writeAll(", \"detail\": ");
        try writeJsonString(writer, issue.detail);
        if (issue.store) |value| {
            try writer.writeAll(", \"store\": ");
            try writeJsonString(writer, value);
        }
        if (issue.object_id_hex) |value| {
            try writer.writeAll(", \"object_id\": ");
            try writeJsonString(writer, value);
        }
        if (issue.chunk_hash_hex) |value| {
            try writer.writeAll(", \"chunk_hash\": ");
            try writeJsonString(writer, value);
        }
        if (issue.collection_name) |value| {
            try writer.writeAll(", \"collection\": ");
            try writeJsonString(writer, value);
        }
        if (issue.vector_id) |value| {
            try writer.writeAll(", \"vector_id\": ");
            try writeJsonString(writer, value);
        }
        if (issue.graph_name) |value| {
            try writer.writeAll(", \"graph\": ");
            try writeJsonString(writer, value);
        }
        if (issue.node_id) |value| {
            try writer.writeAll(", \"node_id\": ");
            try writeJsonString(writer, value);
        }
        if (issue.edge_type) |value| {
            try writer.writeAll(", \"edge_type\": ");
            try writeJsonString(writer, value);
        }
        try writer.writeAll("}");
    }
    try writer.writeAll("]");
}

pub fn diagnosticIssueAreaText(area: DiagnosticIssueArea) []const u8 {
    return switch (area) {
        .sqlite => "sqlite",
        .bound_store => "bound_store",
        .extension => "extension",
        .object => "object",
        .chunk => "chunk",
        .vector => "vector",
        .graph => "graph",
    };
}

pub fn reportHasIssue(report: DiagnosticReport, area: DiagnosticIssueArea, kind: []const u8) bool {
    for (report.issues) |issue| {
        if (issue.area == area and std.mem.eql(u8, issue.kind, kind)) return true;
    }
    return false;
}

/// The fields every JSON error starts with. The caller ends the object.
fn writeJsonErrorHead(stderr: *std.Io.Writer, command: []const u8, kind: []const u8, err: []const u8) !void {
    try stderr.writeAll("{\n");
    try stderr.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
    try stderr.writeAll("  \"status\": \"error\",\n");
    try stderr.writeAll("  \"command\": ");
    try writeJsonString(stderr, command);
    try stderr.writeAll(",\n  \"kind\": ");
    try writeJsonString(stderr, kind);
    try stderr.writeAll(",\n  \"error\": ");
    try writeJsonString(stderr, err);
}

/// The `message` field: the engine's detail of `err`, if it recorded one.
/// A path in it may hold bytes that are not UTF-8, which JSON cannot.
pub fn writeJsonErrorDetail(stderr: *std.Io.Writer, err: anyerror) !void {
    const detail = errorDetail(err) orelse return;
    try stderr.writeAll(",\n  \"message\": ");
    try writeJsonStringFormat(stderr, "{f}", .{std.unicode.fmtUtf8(detail)});
}

pub fn writeJsonErrorWithKind(stderr: *std.Io.Writer, command: []const u8, kind: []const u8, err: anyerror) !void {
    try writeJsonErrorHead(stderr, command, kind, @errorName(err));
    try writeJsonErrorDetail(stderr, err);
    try stderr.writeAll("\n}\n");
}

/// `writeJsonErrorWithKind` with a `message` that says what to do.
pub fn writeJsonErrorWithKindAndMessage(stderr: *std.Io.Writer, command: []const u8, kind: []const u8, err: []const u8, message: []const u8) !void {
    try writeJsonErrorHead(stderr, command, kind, err);
    try stderr.writeAll(",\n  \"message\": ");
    try writeJsonString(stderr, message);
    try stderr.writeAll("\n}\n");
}

pub fn writeJsonErrorWithKindAndActions(stderr: *std.Io.Writer, command: []const u8, kind: []const u8, err: anyerror, issue_counts: DiagnosticIssueCounts) !void {
    try writeJsonErrorHead(stderr, command, kind, @errorName(err));
    try writeJsonErrorDetail(stderr, err);
    try stderr.writeAll(",\n  \"suggested_actions\": ");
    try writeSuggestedActionsJsonForIssues(stderr, "", true, issue_counts);
    try stderr.writeAll("\n}\n");
}

pub fn writeJsonStringFormat(writer: *std.Io.Writer, comptime format: []const u8, args: anytype) !void {
    var buffer: [std.fs.max_path_bytes * 3]u8 = undefined;
    const value = std.fmt.bufPrint(&buffer, format, args) catch return error.NoSpaceLeft;
    try writeJsonString(writer, value);
}

pub fn writeJsonString(writer: *std.Io.Writer, value: []const u8) !void {
    try writer.writeByte('"');
    for (value) |byte| {
        switch (byte) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try writer.print("\\u{x:0>4}", .{byte}),
            else => try writer.writeByte(byte),
        }
    }
    try writer.writeByte('"');
}
