//! Check and doctor commands with diagnostic report rendering.

const std = @import("std");
const zova = @import("zova");

const CommandContext = @import("types.zig").CommandContext;
const DatabaseSummary = @import("types.zig").DatabaseSummary;
const DiagnosticReport = @import("types.zig").DiagnosticReport;
const ExitCode = @import("common.zig").ExitCode;
const OutputFormat = @import("types.zig").OutputFormat;
const boundedCommandErrorFormat = @import("parse.zig").boundedCommandErrorFormat;
const boundedCommandUsageMessage = @import("parse.zig").boundedCommandUsageMessage;
const checkErrorFormat = @import("render.zig").checkErrorFormat;
const cli_json_version = @import("common.zig").cli_json_version;
const deepCheckErrorFormat = @import("render.zig").deepCheckErrorFormat;
const diagnosticErrorReport = @import("diagnostics.zig").diagnosticErrorReport;
const diagnosticIssueAreaText = @import("render.zig").diagnosticIssueAreaText;
const doctorCheckErrorFormat = @import("render.zig").doctorCheckErrorFormat;
const isExtensionHealthError = @import("common.zig").isExtensionHealthError;
const loadDatabaseSummary = @import("inspect.zig").loadDatabaseSummary;
const openInspectionDatabase = @import("common.zig").openInspectionDatabase;
const beginInspectionRead = @import("common.zig").beginInspectionRead;
const endInspectionRead = @import("common.zig").endInspectionRead;
const openErrorFormat = @import("render.zig").openErrorFormat;
const openDatabaseWithOptions = @import("common.zig").openDatabaseWithOptions;
const openReportedDatabase = @import("common.zig").openReportedDatabase;
const parseBoundedCommandArgs = @import("parse.zig").parseBoundedCommandArgs;
const quickCheck = @import("common.zig").quickCheck;
const reportHasIssue = @import("render.zig").reportHasIssue;
const migrationRequiredMessage = @import("render.zig").migrationRequiredMessage;
const runDiagnostics = @import("diagnostics.zig").runDiagnostics;
const runDiagnosticsWithOptions = @import("diagnostics.zig").runDiagnosticsWithOptions;
const usageErrorFormat = @import("render.zig").usageErrorFormat;
const writeDiagnosticIssueCountsJson = @import("render.zig").writeDiagnosticIssueCountsJson;
const writeDiagnosticIssuesJson = @import("render.zig").writeDiagnosticIssuesJson;
const writeDiagnosticSeverityCountsJson = @import("render.zig").writeDiagnosticSeverityCountsJson;
const writeExtensionSuggestedActionsText = @import("render.zig").writeExtensionSuggestedActionsText;
const writeJsonString = @import("render.zig").writeJsonString;
const writeReplicationJson = @import("inspect_render.zig").writeReplicationJson;
const writeReplicationText = @import("inspect_render.zig").writeReplicationText;
const writePreparedJson = @import("inspect_render.zig").writePreparedJson;
const writePreparedText = @import("inspect_render.zig").writePreparedText;
const writeSuggestedActionsJson = @import("render.zig").writeSuggestedActionsJson;
const writeSuggestedActionsJsonForIssues = @import("render.zig").writeSuggestedActionsJsonForIssues;
const writeSuggestedActionsText = @import("render.zig").writeSuggestedActionsText;
const wal_epoch_mismatch_detail = @import("diagnostics.zig").wal_epoch_mismatch_detail;

pub fn checkCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    var deep = false;
    var format: OutputFormat = .text;
    var path_arg: ?[]const u8 = null;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--deep")) {
            if (deep) return usageErrorFormat(stderr, "check", format, "duplicate --deep");
            deep = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            if (format == .json) return usageErrorFormat(stderr, "check", format, "duplicate --json");
            format = .json;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return usageErrorFormat(stderr, "check", format, "unknown flag");
        } else if (path_arg == null) {
            path_arg = arg;
        } else {
            return usageErrorFormat(stderr, "check", format, "check accepts only [--json] [--deep] <file.zova>");
        }
    }

    const raw_path = path_arg orelse return usageErrorFormat(stderr, "check", format, "check requires <file.zova>");
    const path = try allocator.dupeSentinel(u8, raw_path, 0);
    defer allocator.free(path);

    var db = open_db: {
        const opened = openInspectionDatabase(ctx, path) catch |err| {
            if (deep and isExtensionHealthError(err)) {
                break :open_db zova.Database.openForExtensionInspectionWithExtensions(path, .{}, ctx.registry) catch |inspect_err| {
                    return openErrorFormat(stderr, "check", format, inspect_err);
                };
            }
            if (deep) {
                if (try writeBoundStoreOpenFailureCheck(ctx, allocator, stderr, format, path, err)) |exit_code| return exit_code;
            }
            return openErrorFormat(stderr, "check", format, err);
        };
        break :open_db opened;
    };
    defer db.deinit();
    const inspection_read = beginInspectionRead(&db) catch |err| return openErrorFormat(stderr, "check", format, err);
    defer endInspectionRead(&db, inspection_read);

    quickCheck(&db) catch |err| return checkErrorFormat(stderr, "check", format, "sqlite quick_check failed", err);

    if (deep) {
        var report = runDiagnosticsWithOptions(allocator, &db, 10, .{ .check_constraints = true }) catch |err| return deepCheckErrorFormat(stderr, format, err);
        defer report.deinit(allocator);
        // A CHECK constraint not verified leaves the check incomplete: it
        // fails like an issue, never reads ok (#526).
        if (report.issue_count != 0 or report.checkConstraintsIncomplete()) {
            switch (format) {
                .text => try writeDeepCheckFailureText(stderr, report),
                .json => try writeDeepCheckFailureJson(stderr, report),
            }
            return ExitCode.check_failed;
        }

        switch (format) {
            .text => try writeCheckText(stdout, report),
            .json => try writeCheckJson(stdout, report),
        }
        return ExitCode.ok;
    }

    switch (format) {
        .text => try writeCheckText(stdout, null),
        .json => try writeCheckJson(stdout, null),
    }
    return ExitCode.ok;
}

pub fn doctorCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseBoundedCommandArgs(args, false) catch |err| return usageErrorFormat(stderr, "doctor", boundedCommandErrorFormat(args), boundedCommandUsageMessage("doctor", err));
    if (parsed.store != null) return usageErrorFormat(stderr, "doctor", parsed.format, "doctor takes no --store: it covers every store");
    const path = try allocator.dupeSentinel(u8, parsed.path, 0);
    defer allocator.free(path);
    // Probed before the open, with raw connections, so a database the open
    // refuses still reports what it is.
    const protocol = zova.classifyCommitProtocol(path) catch null;

    var db = open_db: {
        const opened = openReportedDatabase(ctx, path, protocol) catch |err| {
            if (isExtensionHealthError(err)) {
                break :open_db zova.Database.openForExtensionInspectionWithExtensions(path, .{}, ctx.registry) catch |inspect_err| {
                    return openErrorFormat(stderr, "doctor", parsed.format, inspect_err);
                };
            }
            if (try writeBoundStoreOpenFailureDoctor(ctx, allocator, stderr, parsed.format, parsed.path, path, err)) |exit_code| return exit_code;
            if (protocol) |probe| switch (err) {
                error.MigrationRequired, error.UnsupportedZovaVersion => return doctorProtocolRefusalFormat(stderr, parsed.format, parsed.path, probe, err),
                else => {},
            };
            return openErrorFormat(stderr, "doctor", parsed.format, err);
        };
        break :open_db opened;
    };
    defer db.deinit();
    const inspection_read = beginInspectionRead(&db) catch |err| return openErrorFormat(stderr, "doctor", parsed.format, err);
    defer endInspectionRead(&db, inspection_read);

    quickCheck(&db) catch |err| return doctorCheckErrorFormat(stderr, parsed.format, parsed.path, "sqlite quick_check failed", err);

    var summary = loadDatabaseSummary(allocator, &db, path) catch |err| return doctorCheckErrorFormat(stderr, parsed.format, parsed.path, "summary failed", err);
    defer summary.deinit(allocator);
    summary.protocol = protocol;

    var report = runDiagnosticsWithOptions(allocator, &db, parsed.limit, .{ .check_constraints = true }) catch |err| return doctorCheckErrorFormat(stderr, parsed.format, parsed.path, "diagnostic check failed", err);
    defer report.deinit(allocator);

    if (needsAttention(summary, report)) {
        switch (parsed.format) {
            .text => try writeDoctorText(stderr, parsed.path, summary, report),
            .json => try writeDoctorJson(stderr, parsed.path, summary, report),
        }
        return ExitCode.check_failed;
    }

    switch (parsed.format) {
        .text => try writeDoctorText(stdout, parsed.path, summary, report),
        .json => try writeDoctorJson(stdout, parsed.path, summary, report),
    }
    return ExitCode.ok;
}

/// Whether a doctor report asks for something to be done. A database without
/// the cross-file commit protocol was read all the same, but no other
/// command opens it.
fn needsAttention(summary: DatabaseSummary, report: DiagnosticReport) bool {
    return summary.protocol == .plain_wal or report.issue_count != 0 or report.checkConstraintsIncomplete();
}

const migrate_action = "run 'zova migrate <source> <destination>'";

/// A database the open refused for its format or commit protocol: what the
/// raw probe read, and what to do about it.
fn doctorProtocolRefusalFormat(stderr: *std.Io.Writer, format: OutputFormat, source_path: []const u8, protocol: zova.CommitProtocolProbe, err: anyerror) !u8 {
    const message: []const u8 = if (err == error.MigrationRequired) migrationRequiredMessage() else "this build of Zova cannot open this database";
    const action: []const u8 = if (err == error.MigrationRequired) migrate_action else "upgrade Zova";
    switch (format) {
        .text => try stderr.print(
            \\Zova doctor: {s}
            \\status: needs_attention
            \\protocol: {s}
            \\error: {s}: {s}
            \\suggested_actions:
            \\  {s}
            \\
        , .{ source_path, protocol.label(), @errorName(err), message, action }),
        .json => {
            try stderr.writeAll("{\n");
            try stderr.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stderr.writeAll("  \"status\": \"needs_attention\",\n  \"command\": \"doctor\",\n  \"source_path\": ");
            try writeJsonString(stderr, source_path);
            try stderr.writeAll(",\n  \"protocol\": ");
            try writeJsonString(stderr, protocol.label());
            try stderr.writeAll(",\n  \"error\": ");
            try writeJsonString(stderr, message);
            try stderr.writeAll(",\n  \"kind\": ");
            try writeJsonString(stderr, @errorName(err));
            try stderr.writeAll(",\n  \"suggested_actions\": [");
            try writeJsonString(stderr, action);
            try stderr.writeAll("]\n}\n");
        },
    }
    return ExitCode.open;
}

fn writeBoundStoreOpenFailureCheck(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    stderr: *std.Io.Writer,
    format: OutputFormat,
    path: [:0]const u8,
    open_err: anyerror,
) !?u8 {
    var db = openDatabaseWithOptions(ctx, path, .{}) catch return null;
    defer db.deinit();

    var has_bound_store = false;
    if (try db.boundObjectStore(allocator)) |info_value| {
        var info = info_value;
        info.deinit(allocator);
        has_bound_store = true;
    }
    if (try db.boundVectorStore(allocator)) |info_value| {
        var info = info_value;
        info.deinit(allocator);
        has_bound_store = true;
    }
    if (try db.boundGraphStore(allocator)) |info_value| {
        var info = info_value;
        info.deinit(allocator);
        has_bound_store = true;
    }
    if (!has_bound_store) return null;

    var report = try runDiagnostics(allocator, &db, 10);
    if (report.issue_count == 0) {
        report.deinit(allocator);
        report = try diagnosticErrorReport(allocator, 10, .bound_store, "bound_store_open_failed", @errorName(open_err));
    }
    defer report.deinit(allocator);

    switch (format) {
        .text => {
            try writeDeepCheckFailureText(stderr, report);
            if (reportHasIssue(report, .bound_store, "missing_or_unreadable_store")) {
                try stderr.writeAll("suggested_actions:\n");
                try writeMissingBoundStoreActions(stderr, path, report);
            }
        },
        .json => try writeDeepCheckFailureJson(stderr, report),
    }
    return ExitCode.check_failed;
}

fn writeBoundStoreOpenFailureDoctor(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    stderr: *std.Io.Writer,
    format: OutputFormat,
    source_path: []const u8,
    path: [:0]const u8,
    open_err: anyerror,
) !?u8 {
    var db = openDatabaseWithOptions(ctx, path, .{}) catch return null;
    defer db.deinit();

    var has_bound_store = false;
    if (try db.boundObjectStore(allocator)) |info_value| {
        var info = info_value;
        info.deinit(allocator);
        has_bound_store = true;
    }
    if (try db.boundVectorStore(allocator)) |info_value| {
        var info = info_value;
        info.deinit(allocator);
        has_bound_store = true;
    }
    if (try db.boundGraphStore(allocator)) |info_value| {
        var info = info_value;
        info.deinit(allocator);
        has_bound_store = true;
    }
    if (!has_bound_store) return null;

    quickCheck(&db) catch |err| return try doctorCheckErrorFormat(stderr, format, source_path, "sqlite quick_check failed", err);

    var summary = loadDatabaseSummary(allocator, &db, path) catch |err| return try doctorCheckErrorFormat(stderr, format, source_path, "summary failed", err);
    defer summary.deinit(allocator);

    var report = try runDiagnostics(allocator, &db, 10);
    if (report.issue_count == 0) {
        report.deinit(allocator);
        report = try diagnosticErrorReport(allocator, 10, .bound_store, "bound_store_open_failed", @errorName(open_err));
    }
    defer report.deinit(allocator);

    switch (format) {
        .text => try writeDoctorText(stderr, source_path, summary, report),
        .json => try writeDoctorJson(stderr, source_path, summary, report),
    }
    return ExitCode.check_failed;
}

fn writeCheckText(stdout: *std.Io.Writer, report: ?DiagnosticReport) !void {
    try stdout.print("quick_check: ok\n", .{});
    if (report) |deep_report| {
        try stdout.print(
            \\deep_check: ok
            \\extensions_checked: {d}
            \\objects_checked: {d}
            \\chunks_checked: {d}
            \\object_logical_bytes: {d}
            \\object_physical_chunk_bytes: {d}
            \\object_referenced_chunk_bytes: {d}
            \\fastcdc_manifest_rows: {d}
            \\fixed_1m_manifest_rows: {d}
            \\fastcdc_chunk_rows: {d}
            \\fixed_1m_chunk_rows: {d}
            \\object_deduplicated_bytes: {d}
            \\object_corruption_issues: {d}
            \\vectors_checked: {d}
            \\loose_chunks: {d}
            \\graphs_checked: {d}
            \\graph_nodes_checked: {d}
            \\graph_edges_checked: {d}
            \\issue_count: {d}
            \\sqlite_issues: {d}
            \\bound_store_issues: {d}
            \\extension_issues: {d}
            \\object_issues: {d}
            \\chunk_issues: {d}
            \\vector_issues: {d}
            \\graph_issues: {d}
            \\error_issues: {d}
            \\
        , .{
            deep_report.stats.extensions,
            deep_report.stats.objects,
            deep_report.stats.chunks,
            deep_report.stats.object_logical_bytes,
            deep_report.stats.object_physical_chunk_bytes,
            deep_report.stats.object_referenced_chunk_bytes,
            deep_report.stats.fastcdc_manifest_rows,
            deep_report.stats.fixed_1m_manifest_rows,
            deep_report.stats.fastcdc_chunk_rows,
            deep_report.stats.fixed_1m_chunk_rows,
            deep_report.stats.object_deduplicated_bytes,
            deep_report.issue_counts.object + deep_report.issue_counts.chunk,
            deep_report.stats.vectors,
            deep_report.stats.loose_chunks,
            deep_report.stats.graphs,
            deep_report.stats.graph_nodes,
            deep_report.stats.graph_edges,
            deep_report.issue_count,
            deep_report.issue_counts.sqlite,
            deep_report.issue_counts.bound_store,
            deep_report.issue_counts.extension,
            deep_report.issue_counts.object,
            deep_report.issue_counts.chunk,
            deep_report.issue_counts.vector,
            deep_report.issue_counts.graph,
            deep_report.severity_counts.errors,
        });
        try writeCheckConstraintCountsText(stdout, deep_report);
        try writeCommitProtocolText(stdout, deep_report);
        try writeWarningsText(stdout, deep_report);
    }
    try stdout.print("status: ok\n", .{});
}

fn writeCheckJson(stdout: *std.Io.Writer, report: ?DiagnosticReport) !void {
    try stdout.writeAll("{\n");
    try stdout.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
    try stdout.writeAll("  \"status\": \"ok\",\n");
    try stdout.writeAll("  \"command\": \"check\",\n");
    try stdout.writeAll("  \"quick_check\": \"ok\"");
    if (report) |deep_report| {
        try stdout.print(
            \\,
            \\  "deep_check": "ok",
            \\  "checked": {{
            \\    "extensions": {d},
            \\    "objects": {d},
            \\    "chunks": {d},
            \\    "vectors": {d},
            \\    "loose_chunks": {d},
            \\    "graphs": {d},
            \\    "graph_nodes": {d},
            \\    "graph_edges": {d}
            \\  }},
            \\  "object_storage": {{
            \\    "logical_bytes": {d},
            \\    "physical_chunk_bytes": {d},
            \\    "referenced_chunk_bytes": {d},
            \\    "fastcdc_manifest_rows": {d},
            \\    "fixed_1m_manifest_rows": {d},
            \\    "fastcdc_chunk_rows": {d},
            \\    "fixed_1m_chunk_rows": {d},
            \\    "deduplicated_bytes": {d},
            \\    "corruption_issues": {d}
            \\  }},
            \\  "issue_count": {d},
            \\  "issue_counts":
        , .{
            deep_report.stats.extensions,
            deep_report.stats.objects,
            deep_report.stats.chunks,
            deep_report.stats.vectors,
            deep_report.stats.loose_chunks,
            deep_report.stats.graphs,
            deep_report.stats.graph_nodes,
            deep_report.stats.graph_edges,
            deep_report.stats.object_logical_bytes,
            deep_report.stats.object_physical_chunk_bytes,
            deep_report.stats.object_referenced_chunk_bytes,
            deep_report.stats.fastcdc_manifest_rows,
            deep_report.stats.fixed_1m_manifest_rows,
            deep_report.stats.fastcdc_chunk_rows,
            deep_report.stats.fixed_1m_chunk_rows,
            deep_report.stats.object_deduplicated_bytes,
            deep_report.issue_counts.object + deep_report.issue_counts.chunk,
            deep_report.issue_count,
        });
        try stdout.writeByte(' ');
        try writeDiagnosticIssueCountsJson(stdout, deep_report.issue_counts);
        try stdout.writeAll(",\n  \"severity_counts\": ");
        try writeDiagnosticSeverityCountsJson(stdout, deep_report.severity_counts);
        try stdout.writeAll(",\n  \"issues_truncated\": false,\n  \"issues\": [],\n  \"suggested_actions\": ");
        try writeSuggestedActionsJson(stdout, "", false);
        try writeCheckConstraintCountsJson(stdout, deep_report);
        try writeCommitProtocolJson(stdout, deep_report);
        try writeWarningsJson(stdout, deep_report);
    }
    try stdout.writeAll("\n}\n");
}

fn writeDeepCheckFailureText(stderr: *std.Io.Writer, report: DiagnosticReport) !void {
    try stderr.print(
        \\deep_check: {s}
        \\issue_count: {d}
        \\sqlite_issues: {d}
        \\bound_store_issues: {d}
        \\extension_issues: {d}
        \\object_issues: {d}
        \\chunk_issues: {d}
        \\vector_issues: {d}
        \\graph_issues: {d}
        \\error_issues: {d}
        \\issues_truncated: {}
        \\issues:
        \\
    , .{
        if (report.issue_count != 0) "failed" else "incomplete",
        report.issue_count,
        report.issue_counts.sqlite,
        report.issue_counts.bound_store,
        report.issue_counts.extension,
        report.issue_counts.object,
        report.issue_counts.chunk,
        report.issue_counts.vector,
        report.issue_counts.graph,
        report.severity_counts.errors,
        report.issues_truncated,
    });
    try writeCheckConstraintCountsText(stderr, report);
    try writeCheckConstraintWarningsText(stderr, report);
    if (report.issue_counts.object != 0 or report.issue_counts.chunk != 0) {
        try stderr.writeAll("object corruption: detected\n");
    }
    if (report.issue_counts.vector != 0) {
        try stderr.writeAll("vector corruption: detected\n");
    }
    if (report.issue_counts.graph != 0) {
        try stderr.writeAll("graph corruption: detected\n");
    }
    if (report.issue_counts.extension != 0) {
        try stderr.writeAll("extension issues: detected\n");
    }
    for (report.issues) |issue| {
        try stderr.print("  area={s} kind={s} severity={s} detail={s}", .{
            diagnosticIssueAreaText(issue.area),
            issue.kind,
            issue.severity,
            issue.detail,
        });
        if (issue.store) |value| try stderr.print(" store={s}", .{value});
        if (issue.object_id_hex) |value| try stderr.print(" object_id={s}", .{value});
        if (issue.chunk_hash_hex) |value| try stderr.print(" chunk_hash={s}", .{value});
        if (issue.collection_name) |value| try stderr.print(" collection={s}", .{value});
        if (issue.vector_id) |value| try stderr.print(" vector_id={s}", .{value});
        if (issue.graph_name) |value| try stderr.print(" graph={s}", .{value});
        if (issue.node_id) |value| try stderr.print(" node_id={s}", .{value});
        if (issue.edge_type) |value| try stderr.print(" edge_type={s}", .{value});
        try stderr.writeByte('\n');
    }
    if (report.issue_counts.extension != 0) {
        try stderr.writeAll("suggested_actions:\n");
        try writeExtensionSuggestedActionsText(stderr, "");
    }
}

fn writeDeepCheckFailureJson(stderr: *std.Io.Writer, report: DiagnosticReport) !void {
    try stderr.writeAll("{\n");
    try stderr.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
    try stderr.writeAll("  \"status\": \"error\",\n");
    try stderr.writeAll("  \"command\": \"check\",\n");
    try stderr.writeAll("  \"kind\": \"deep_check\",\n");
    if (report.issue_count != 0) {
        try stderr.writeAll("  \"deep_check\": \"failed\",\n  \"error\": \"corruption detected\",\n");
    } else {
        try stderr.writeAll("  \"deep_check\": \"incomplete\",\n  \"error\": \"check constraints not verified\",\n");
    }
    try stderr.print("  \"issue_count\": {d},\n", .{report.issue_count});
    try stderr.writeAll("  \"issue_counts\": ");
    try writeDiagnosticIssueCountsJson(stderr, report.issue_counts);
    try stderr.writeAll(",\n  \"severity_counts\": ");
    try writeDiagnosticSeverityCountsJson(stderr, report.severity_counts);
    try stderr.print(",\n  \"issues_truncated\": {},\n", .{report.issues_truncated});
    try stderr.writeAll("  \"issues\": ");
    try writeDiagnosticIssuesJson(stderr, report.issues);
    try stderr.writeAll(",\n  \"suggested_actions\": ");
    try writeSuggestedActionsJsonForIssues(stderr, "", true, report.issue_counts);
    try writeCheckConstraintCountsJson(stderr, report);
    try writeCheckConstraintWarningsJson(stderr, report);
    try stderr.writeAll("\n}\n");
}

fn writeDoctorText(writer: *std.Io.Writer, source_path: []const u8, summary: DatabaseSummary, report: DiagnosticReport) !void {
    const has_issues = report.issue_count != 0 or report.checkConstraintsIncomplete();
    const migrate = summary.protocol == .plain_wal;
    try writer.print(
        \\Zova doctor: {s}
        \\status: {s}
        \\
    , .{ source_path, if (needsAttention(summary, report)) "needs_attention" else "ok" });
    if (summary.protocol) |protocol| try writer.print("protocol: {s}\n", .{protocol.label()});
    try writeReplicationText(writer, summary.replication);
    try writePreparedText(writer, summary);
    try writer.print(
        \\quick_check: ok
        \\schema: ok
        \\extensions_checked: {d}
        \\objects_checked: {d}
        \\chunks_checked: {d}
        \\object_logical_bytes: {d}
        \\object_physical_chunk_bytes: {d}
        \\object_referenced_chunk_bytes: {d}
        \\fastcdc_manifest_rows: {d}
        \\fixed_1m_manifest_rows: {d}
        \\fastcdc_chunk_rows: {d}
        \\fixed_1m_chunk_rows: {d}
        \\object_deduplicated_bytes: {d}
        \\object_corruption_issues: {d}
        \\vectors_checked: {d}
        \\loose_chunks: {d}
        \\graphs_checked: {d}
        \\graph_nodes_checked: {d}
        \\graph_edges_checked: {d}
        \\user_tables: {d}
        \\private_tables: {d}
        \\issue_count: {d}
        \\sqlite_issues: {d}
        \\bound_store_issues: {d}
        \\extension_issues: {d}
        \\object_issues: {d}
        \\chunk_issues: {d}
        \\vector_issues: {d}
        \\graph_issues: {d}
        \\error_issues: {d}
        \\issues_truncated: {}
        \\
    , .{
        report.stats.extensions,
        report.stats.objects,
        report.stats.chunks,
        report.stats.object_logical_bytes,
        report.stats.object_physical_chunk_bytes,
        report.stats.object_referenced_chunk_bytes,
        report.stats.fastcdc_manifest_rows,
        report.stats.fixed_1m_manifest_rows,
        report.stats.fastcdc_chunk_rows,
        report.stats.fixed_1m_chunk_rows,
        report.stats.object_deduplicated_bytes,
        report.issue_counts.object + report.issue_counts.chunk,
        report.stats.vectors,
        report.stats.loose_chunks,
        report.stats.graphs,
        report.stats.graph_nodes,
        report.stats.graph_edges,
        summary.user_table_count,
        summary.private_table_count,
        report.issue_count,
        report.issue_counts.sqlite,
        report.issue_counts.bound_store,
        report.issue_counts.extension,
        report.issue_counts.object,
        report.issue_counts.chunk,
        report.issue_counts.vector,
        report.issue_counts.graph,
        report.severity_counts.errors,
        report.issues_truncated,
    });
    try writeCheckConstraintCountsText(writer, report);
    try writeCommitProtocolText(writer, report);
    try writeWarningsText(writer, report);

    try writer.writeAll("issues:\n");
    if (report.issues.len == 0) {
        if (report.issue_count == 0) {
            try writer.writeAll("  none\n");
        } else {
            try writer.writeAll("  no issue examples shown\n");
        }
    } else {
        for (report.issues) |issue| {
            try writer.print("  area={s} kind={s} severity={s} detail={s}", .{
                diagnosticIssueAreaText(issue.area),
                issue.kind,
                issue.severity,
                issue.detail,
            });
            if (issue.store) |value| try writer.print(" store={s}", .{value});
            if (issue.object_id_hex) |value| try writer.print(" object_id={s}", .{value});
            if (issue.chunk_hash_hex) |value| try writer.print(" chunk_hash={s}", .{value});
            if (issue.collection_name) |value| try writer.print(" collection={s}", .{value});
            if (issue.vector_id) |value| try writer.print(" vector_id={s}", .{value});
            if (issue.graph_name) |value| try writer.print(" graph={s}", .{value});
            if (issue.node_id) |value| try writer.print(" node_id={s}", .{value});
            if (issue.edge_type) |value| try writer.print(" edge_type={s}", .{value});
            try writer.writeByte('\n');
        }
    }

    try writer.writeAll("suggested_actions:\n");
    if (migrate) try writer.writeAll("  " ++ migrate_action ++ "\n");
    if (has_issues or !migrate) try writeSuggestedActionsText(writer, source_path, has_issues);
    if (reportHasIssue(report, .bound_store, "missing_or_unreadable_store")) {
        try writeMissingBoundStoreActions(writer, source_path, report);
    }
    if (report.issue_counts.extension != 0) {
        try writeExtensionSuggestedActionsText(writer, source_path);
    }
}

fn writeMissingBoundStoreActions(writer: *std.Io.Writer, source_path: []const u8, report: DiagnosticReport) !void {
    if (report.missing_object_store) try writer.print("  run zova object-store bind {s} <objects.zova>\n", .{source_path});
    if (report.missing_vector_store) try writer.print("  run zova vector-store bind {s} <vectors.zova>\n", .{source_path});
    if (report.missing_graph_store) try writer.print("  run zova graph-store bind {s} <graphs.zova>\n", .{source_path});
}

fn writeDoctorJson(writer: *std.Io.Writer, source_path: []const u8, summary: DatabaseSummary, report: DiagnosticReport) !void {
    const has_issues = report.issue_count != 0 or report.checkConstraintsIncomplete();
    const migrate = summary.protocol == .plain_wal;
    try writer.writeAll("{\n");
    try writer.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
    try writer.print("  \"status\": \"{s}\",\n", .{if (needsAttention(summary, report)) "needs_attention" else "ok"});
    try writer.writeAll("  \"command\": \"doctor\",\n");
    try writer.writeAll("  \"source_path\": ");
    try writeJsonString(writer, source_path);
    if (summary.protocol) |protocol| {
        try writer.writeAll(",\n  \"protocol\": ");
        try writeJsonString(writer, protocol.label());
    }
    if (summary.replication) |replication| {
        try writer.writeAll(",\n  \"replication\": ");
        try writeReplicationJson(writer, replication);
    }
    if (summary.prepared_count != 0) {
        try writer.print(",\n  \"prepared_transaction_count\": {d},\n  \"prepared_transactions\": ", .{summary.prepared_count});
        try writePreparedJson(writer, summary);
    }
    if (summary.prepared_retired != 0) try writer.print(",\n  \"prepared_retired_sidecar_count\": {d}", .{summary.prepared_retired});
    try writer.print(
        \\,
        \\  "quick_check": "ok",
        \\  "schema": "ok",
        \\  "checked": {{
        \\    "extensions": {d},
        \\    "objects": {d},
        \\    "chunks": {d},
        \\    "vectors": {d},
        \\    "loose_chunks": {d},
        \\    "graphs": {d},
        \\    "graph_nodes": {d},
        \\    "graph_edges": {d}
        \\  }},
        \\  "object_storage": {{
        \\    "logical_bytes": {d},
        \\    "physical_chunk_bytes": {d},
        \\    "referenced_chunk_bytes": {d},
        \\    "fastcdc_manifest_rows": {d},
        \\    "fixed_1m_manifest_rows": {d},
        \\    "fastcdc_chunk_rows": {d},
        \\    "fixed_1m_chunk_rows": {d},
        \\    "deduplicated_bytes": {d},
        \\    "corruption_issues": {d}
        \\  }},
        \\  "tables": {{
        \\    "user": {d},
        \\    "private": {d}
        \\  }},
        \\  "issue_count": {d},
        \\  "issue_counts":
    , .{
        report.stats.extensions,
        report.stats.objects,
        report.stats.chunks,
        report.stats.vectors,
        report.stats.loose_chunks,
        report.stats.graphs,
        report.stats.graph_nodes,
        report.stats.graph_edges,
        report.stats.object_logical_bytes,
        report.stats.object_physical_chunk_bytes,
        report.stats.object_referenced_chunk_bytes,
        report.stats.fastcdc_manifest_rows,
        report.stats.fixed_1m_manifest_rows,
        report.stats.fastcdc_chunk_rows,
        report.stats.fixed_1m_chunk_rows,
        report.stats.object_deduplicated_bytes,
        report.issue_counts.object + report.issue_counts.chunk,
        summary.user_table_count,
        summary.private_table_count,
        report.issue_count,
    });
    try writer.writeByte(' ');
    try writeDiagnosticIssueCountsJson(writer, report.issue_counts);
    try writer.writeAll(",\n  \"severity_counts\": ");
    try writeDiagnosticSeverityCountsJson(writer, report.severity_counts);
    try writer.print(",\n  \"issues_truncated\": {},\n", .{report.issues_truncated});
    try writer.writeAll("  \"issues\": ");
    try writeDiagnosticIssuesJson(writer, report.issues);
    try writer.writeAll(",\n  \"suggested_actions\": ");
    if (migrate and !has_issues) {
        try writer.writeByte('[');
        try writeJsonString(writer, migrate_action);
        try writer.writeByte(']');
    } else try writeSuggestedActionsJsonForIssues(writer, source_path, has_issues, report.issue_counts);
    try writeCheckConstraintCountsJson(writer, report);
    try writeCommitProtocolJson(writer, report);
    try writeWarningsJson(writer, report);
    try writer.writeAll("\n}\n");
}

/// Advisory warnings of a check or doctor report; they do not change its
/// status or exit code.
fn writeWarningsText(writer: *std.Io.Writer, report: DiagnosticReport) !void {
    if (!report.epoch_mismatch_warnings.any() and report.check_constraint_warnings.len == 0) return;
    try writer.writeAll("warnings:\n");
    inline for (.{ "object", "vector", "graph" }) |kind| {
        if (@field(report.epoch_mismatch_warnings, kind)) {
            try writer.print("  kind=" ++ kind ++ "_epoch_mismatch severity=warning detail={s}\n", .{wal_epoch_mismatch_detail});
        }
    }
    try writeCheckConstraintWarningLines(writer, report);
}

fn writeWarningsJson(writer: *std.Io.Writer, report: DiagnosticReport) !void {
    try writer.writeAll(",\n  \"warnings\": [");
    var first = true;
    inline for (.{ "object", "vector", "graph" }) |kind| {
        if (@field(report.epoch_mismatch_warnings, kind)) {
            if (!first) try writer.writeAll(", ");
            first = false;
            try writer.writeAll("{\"kind\": \"" ++ kind ++ "_epoch_mismatch\", \"severity\": \"warning\", \"detail\": ");
            try writeJsonString(writer, wal_epoch_mismatch_detail);
            try writer.writeByte('}');
        }
    }
    for (report.check_constraint_warnings) |warning| {
        if (!first) try writer.writeAll(", ");
        first = false;
        try writer.writeAll("{\"kind\": \"check_constraint_not_verified\", \"severity\": \"warning\", \"detail\": ");
        try writeJsonString(writer, warning.detail);
        if (warning.store) |store| {
            try writer.writeAll(", \"store\": ");
            try writeJsonString(writer, store);
        }
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
}

fn writeCheckConstraintWarningLines(writer: *std.Io.Writer, report: DiagnosticReport) !void {
    for (report.check_constraint_warnings) |warning| {
        try writer.print("  kind=check_constraint_not_verified severity=warning detail={s}", .{warning.detail});
        if (warning.store) |store| try writer.print(" store={s}", .{store});
        try writer.writeByte('\n');
    }
}

/// The not-verified CHECK constraints of a failed or incomplete deep check,
/// which has no other warnings section.
fn writeCheckConstraintWarningsText(writer: *std.Io.Writer, report: DiagnosticReport) !void {
    if (report.check_constraint_warnings.len == 0) return;
    try writer.writeAll("warnings:\n");
    try writeCheckConstraintWarningLines(writer, report);
}

fn writeCheckConstraintWarningsJson(writer: *std.Io.Writer, report: DiagnosticReport) !void {
    var only_constraints = report;
    only_constraints.epoch_mismatch_warnings = .{};
    try writeWarningsJson(writer, only_constraints);
}

/// How many CHECK constraints a deep check or doctor verified (#526).
fn writeCheckConstraintCountsText(writer: *std.Io.Writer, report: DiagnosticReport) !void {
    const counts = report.check_constraints orelse return;
    try writer.print("check_constraints: {d} verified, {d} not verified\n", .{ counts.verified, counts.not_verified });
}

fn writeCheckConstraintCountsJson(writer: *std.Io.Writer, report: DiagnosticReport) !void {
    const counts = report.check_constraints orelse return;
    try writer.print(",\n  \"check_constraints\": {{\"verified\": {d}, \"not_verified\": {d}}}", .{ counts.verified, counts.not_verified });
}

/// The CWAL state of a check or doctor report, on a set in CWAL mode.
fn writeCommitProtocolText(writer: *std.Io.Writer, report: DiagnosticReport) !void {
    const state = report.commit_protocol orelse return;
    try writer.print(
        \\commit_protocol: cwal
        \\cwal_handle: {s}
        \\cwal_writer_present: {}
        \\cwal_window_open: {}
        \\cwal_broken: {}
        \\cwal_torn: {}
        \\
    , .{ if (state.writer) "writer" else "reader", state.writer_present, state.window_open, state.broken, state.torn });
    for (state.memberSlice()) |member| {
        try writer.print("cwal_member: {s} slot={d} marker_txn={d} marker_mask={d}\n", .{ member.schema, member.slot, member.marker_txn, member.marker_mask });
    }
}

fn writeCommitProtocolJson(writer: *std.Io.Writer, report: DiagnosticReport) !void {
    const state = report.commit_protocol orelse return;
    try writer.print(
        \\,
        \\  "commit_protocol": {{
        \\    "mode": "cwal",
        \\    "handle": "{s}",
        \\    "writer_present": {},
        \\    "window_open": {},
        \\    "broken": {},
        \\    "torn": {},
        \\    "members": [
    , .{ if (state.writer) "writer" else "reader", state.writer_present, state.window_open, state.broken, state.torn });
    for (state.memberSlice(), 0..) |member, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.writeAll("\n      {\"schema\": ");
        try writeJsonString(writer, member.schema);
        try writer.print(", \"slot\": {d}, \"marker_txn\": {d}, \"marker_mask\": {d}}}", .{ member.slot, member.marker_txn, member.marker_mask });
    }
    try writer.writeAll("\n    ]\n  }");
}
