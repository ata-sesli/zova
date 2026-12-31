//! Salvage planning, recovery execution, and report rendering.

const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova");

const CommandContext = @import("types.zig").CommandContext;
const DatabaseSummary = @import("types.zig").DatabaseSummary;
const DiagnosticReport = @import("types.zig").DiagnosticReport;
const isMissingFile = @import("common.zig").isMissingFile;
const ExitCode = @import("common.zig").ExitCode;
const OutputFormat = @import("types.zig").OutputFormat;
const SalvageCounts = @import("types.zig").SalvageCounts;
const SalvageExecutionResult = @import("types.zig").SalvageExecutionResult;
const SalvageLeftOut = @import("types.zig").SalvageLeftOut;
const SalvagePlan = @import("types.zig").SalvagePlan;
const SalvageRecoverability = @import("types.zig").SalvageRecoverability;
const UserSqlCopyResult = @import("types.zig").UserSqlCopyResult;
const UserSqlRowCopyResult = @import("types.zig").UserSqlRowCopyResult;
const SalvageFinding = @import("types.zig").SalvageFinding;
const SalvageFindings = @import("types.zig").SalvageFindings;
const StoreUserSql = @import("types.zig").StoreUserSql;
const freeStoreUserSql = @import("types.zig").freeStoreUserSql;
const betweenReads = @import("common.zig").betweenReads;
const holdsRead = @import("common.zig").holdsRead;
const writeOneMomentText = @import("common.zig").writeOneMomentText;
const boundedCommandErrorFormat = @import("parse.zig").boundedCommandErrorFormat;
const defaultIo = @import("common.zig").defaultIo;
const cli_json_version = @import("common.zig").cli_json_version;
const addLeftOutDocumentsIssue = @import("diagnostics.zig").addLeftOutDocumentsIssue;
const addPreparedTransactionsIssue = @import("diagnostics.zig").addPreparedTransactionsIssue;
const addRefusedCwalSetIssue = @import("diagnostics.zig").addRefusedCwalSetIssue;
const addDamagedStoresIssue = @import("diagnostics.zig").addDamagedStoresIssue;
const addLeftOutStoresIssue = @import("diagnostics.zig").addLeftOutStoresIssue;
const addUnfinishedUnbindsIssue = @import("diagnostics.zig").addUnfinishedUnbindsIssue;
const leftOutStores = @import("diagnostics.zig").leftOutStores;
const diagnosticErrorReport = @import("diagnostics.zig").diagnosticErrorReport;
const diagnosticIssueAreaText = @import("render.zig").diagnosticIssueAreaText;
const emptyDatabaseSummary = @import("inspect.zig").emptyDatabaseSummary;
const graphTargetTypeFromText = @import("common.zig").graphTargetTypeFromText;
const isExtensionHealthError = @import("common.zig").isExtensionHealthError;
const isValidGraphAsciiName = @import("diagnostics.zig").isValidGraphAsciiName;
const isValidGraphNodeId = @import("diagnostics.zig").isValidGraphNodeId;
const isValidGraphOptionalText = @import("diagnostics.zig").isValidGraphOptionalText;
const isZovaPath = @import("common.zig").isZovaPath;
const loadDatabaseSummary = @import("inspect.zig").loadDatabaseSummary;
const openReportedDatabase = @import("common.zig").openReportedDatabase;
const openErrorFormat = @import("render.zig").openErrorFormat;
const openErrorWithDetail = @import("render.zig").openErrorWithDetail;
const parseHex32 = @import("parse.zig").parseHex32;
const parseSalvageCommandArgs = @import("parse.zig").parseSalvageCommandArgs;
const quickCheck = @import("common.zig").quickCheck;
const salvageQuickCheck = @import("common.zig").salvageQuickCheck;
const StoreSlots = @import("common.zig").StoreSlots;
const takeCheckDetail = @import("common.zig").takeCheckDetail;
const quoteSqlIdentifierAlloc = @import("common.zig").quoteSqlIdentifierAlloc;
const runDiagnostics = @import("diagnostics.zig").runDiagnostics;
const salvageCommandUsageMessage = @import("parse.zig").salvageCommandUsageMessage;
const scalarU64 = @import("common.zig").scalarU64;
const StorePlace = @import("common.zig").StorePlace;
const storePlaces = @import("common.zig").storePlaces;
const usesCwal = @import("common.zig").usesCwal;
const usageErrorFormat = @import("render.zig").usageErrorFormat;
const writeDiagnosticIssueCountsJson = @import("render.zig").writeDiagnosticIssueCountsJson;
const writeDiagnosticIssuesJson = @import("render.zig").writeDiagnosticIssuesJson;
const writeDiagnosticSeverityCountsJson = @import("render.zig").writeDiagnosticSeverityCountsJson;
const writeErrorLine = @import("render.zig").writeErrorLine;
const writeJsonErrorDetail = @import("render.zig").writeJsonErrorDetail;
const writeJsonString = @import("render.zig").writeJsonString;

/// Zova's own mark in the header of a CWAL set's main file, not an
/// application's (`database/commit_protocol.zig`).
const cwal_application_id = 0x5A435731;

const ObjectPlace = StorePlace(zova.ObjectStoreView);
const VectorPlace = StorePlace(zova.VectorStoreView);
const GraphPlace = StorePlace(zova.GraphStoreView);

/// One read of the source, from before the first check until the copy is
/// done, so that the copy does not mix the states before and after another
/// handle's commit (#848). A source that does not allow it is salvaged
/// without, and the report says so (`one_moment`).
const SourceRead = struct {
    /// The files are read at one commit: with CWAL, or with one file.
    whole: bool,

    fn begin(source: *zova.Database) SourceRead {
        source.sqlite_db.readOnWhenDropped();
        source.begin() catch {};
        return .{ .whole = usesCwal(source) or !hasBoundStore(source) };
    }

    fn end(_: SourceRead, source: *zova.Database) void {
        if (holdsRead(source)) source.rollback() catch {};
    }

    fn oneMoment(self: SourceRead, source: *const zova.Database) bool {
        return self.whole and holdsRead(source);
    }
};

/// Also true when it cannot be told.
fn hasBoundStore(db: *zova.Database) bool {
    var list = db.prepare("select 1 from pragma_database_list where name not in ('main', 'temp')") catch return true;
    defer list.deinit();
    return (list.step() catch return true) == .row;
}

/// The source, open, or the command's exit code. `stderr` gets why not.
fn openSource(ctx: CommandContext, allocator: std.mem.Allocator, source: [:0]const u8, format: OutputFormat, refused_cwal_set: *bool, stderr: *std.Io.Writer) !union(enum) { open: zova.Database, failed: u8 } {
    // A CWAL set that refuses to open is read outside the protocol, and the
    // report names the members that hold its newest commit marker.
    const opened = openReportedDatabase(ctx, source, zova.classifyCommitProtocol(source) catch null) catch |err| {
        if (isExtensionHealthError(err)) {
            return .{ .open = zova.Database.openForExtensionInspectionWithExtensions(source, .{}, ctx.registry) catch |inspect_err| {
                return .{ .failed = try openErrorFormat(stderr, "salvage", format, inspect_err) };
            } };
        }
        if (err == error.CommitSetNeedsRepair) {
            refused_cwal_set.* = true;
            return .{ .open = zova.Database.openRefusedCwalSetForSalvageWithExtensions(source, ctx.registry) catch |salvage_err| {
                return .{ .failed = try openErrorFormat(stderr, "salvage", format, salvage_err) };
            } };
        }
        // Only another database's store explains `MemberOwned`: a main
        // file that another set holds may have its commits elsewhere.
        // The other two also say that a store has no file (#630), and
        // then what stops the salvage open is the reason to give.
        // `BoundStoreInvalid`: a store's file is not as main lists it.
        if (err == error.MemberOwned or err == error.BoundStoreInvalid or err == error.NotZovaDatabase or err == error.CantOpen) {
            // The salvage open replaces the detail of the first one.
            const detail = if (zova.takeErrorDetail(err)) |text| try allocator.dupe(u8, text) else null;
            defer if (detail) |text| allocator.free(text);
            var salvaged = zova.Database.openRefusedCwalSetForSalvageWithExtensions(source, ctx.registry) catch |salvage_err| {
                if (err == error.MemberOwned or err == error.BoundStoreInvalid) return .{ .failed = try openErrorWithDetail(stderr, "salvage", format, err, detail) };
                const why = zova.takeErrorDetail(salvage_err) orelse if (salvage_err == err) detail else null;
                return .{ .failed = try openErrorWithDetail(stderr, "salvage", format, salvage_err, why) };
            };
            const left_out = leftOutStores(&salvaged) catch 0;
            if (left_out != 0) return .{ .open = salvaged };
            salvaged.deinit();
            return .{ .failed = try openErrorWithDetail(stderr, "salvage", format, err, detail) };
        }
        return .{ .failed = try openErrorFormat(stderr, "salvage", format, err) };
    };
    return .{ .open = opened };
}

fn temporaryDir() []const u8 {
    const names: []const [:0]const u8 = if (builtin.os.tag == .windows) &.{ "TEMP", "TMP" } else &.{"TMPDIR"};
    for (names) |name| if (std.c.getenv(name)) |value| if (value[0] != 0) return std.mem.span(value);
    return if (builtin.os.tag == .windows) "." else "/var/tmp";
}

/// A new directory for `zova.UnchangedSource`: beside the destination, which
/// needs the space too, or with the other temporary files.
fn copiesPath(allocator: std.mem.Allocator, destination: ?[]const u8) ![]u8 {
    const dir = if (destination) |path| std.fs.path.dirname(path) orelse "." else temporaryDir();
    var id: [8]u8 = undefined;
    defaultIo().random(&id);
    return std.fs.path.join(allocator, &.{ dir, "zova-salvage-" ++ &std.fmt.bytesToHex(id, .lower) });
}

pub fn salvageCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseSalvageCommandArgs(args) catch |err| {
        const format = boundedCommandErrorFormat(args);
        return usageErrorFormat(stderr, "salvage", format, salvageCommandUsageMessage(err));
    };
    if (!parsed.dry_run and !isZovaPath(parsed.destination_path.?)) {
        return usageErrorFormat(stderr, "salvage", parsed.format, "destination path must end in .zova");
    }

    const source = try allocator.dupeSentinel(u8, parsed.source_path, 0);
    defer allocator.free(source);

    // The source keeps its bytes, unless another program has it open.
    var unchanged: zova.UnchangedSource = .{};
    defer unchanged.end();
    const copies = try copiesPath(allocator, parsed.destination_path);
    defer allocator.free(copies);
    unchanged.begin(source, copies) catch |err| return openErrorFormat(stderr, "salvage", parsed.format, err);
    var refused_cwal_set = false;
    var db = while (true) {
        var failure: std.Io.Writer.Allocating = .init(allocator);
        defer failure.deinit();
        refused_cwal_set = false;
        var result = try openSource(ctx, allocator, source, parsed.format, &refused_cwal_set, &failure.writer);
        const counts = unchanged.opened() catch |err| {
            if (result == .open) result.open.deinit();
            return openErrorFormat(stderr, "salvage", parsed.format, err);
        };
        if (counts) switch (result) {
            .open => |opened| break opened,
            .failed => |code| {
                try stderr.writeAll(failure.written());
                return code;
            },
        };
        if (result == .open) result.open.deinit();
        unchanged.end();
    };
    defer db.deinit();
    const source_read = SourceRead.begin(&db);
    defer source_read.end(&db);

    var damaged_stores: StoreSlots = .empty;
    if (salvageQuickCheck(allocator, &db, &damaged_stores)) |_| {} else |err| {
        const file = takeCheckDetail(err) orelse "";
        const detail = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ @errorName(err), if (file.len == 0) "" else ": ", file });
        defer allocator.free(detail);
        const report = try diagnosticErrorReport(allocator, parsed.limit, .sqlite, "sqlite_quick_check", detail);
        var summary = try emptyDatabaseSummary(allocator);
        defer summary.deinit(allocator);
        var plan = buildSalvagePlan(summary, report);
        defer plan.deinit(allocator);
        plan.one_moment = source_read.oneMoment(&db);
        return if (parsed.dry_run)
            writeSalvageFailure(stderr, parsed.format, parsed.source_path, plan)
        else
            writeSalvageExecutionFailure(stderr, parsed.format, parsed.source_path, parsed.destination_path.?, plan);
    }

    var summary = loadDatabaseSummary(allocator, &db, source) catch |err| {
        const report = try diagnosticErrorReport(allocator, parsed.limit, .sqlite, "summary", @errorName(err));
        var empty_summary = try emptyDatabaseSummary(allocator);
        defer empty_summary.deinit(allocator);
        var plan = buildSalvagePlan(empty_summary, report);
        defer plan.deinit(allocator);
        plan.one_moment = source_read.oneMoment(&db);
        return if (parsed.dry_run)
            writeSalvageFailure(stderr, parsed.format, parsed.source_path, plan)
        else
            writeSalvageExecutionFailure(stderr, parsed.format, parsed.source_path, parsed.destination_path.?, plan);
    };
    defer summary.deinit(allocator);

    var report = runDiagnostics(allocator, &db, parsed.limit) catch |err| {
        const diagnostic_report = try diagnosticErrorReport(allocator, parsed.limit, .sqlite, "diagnostic_check", @errorName(err));
        var plan = buildSalvagePlan(summary, diagnostic_report);
        defer plan.deinit(allocator);
        plan.one_moment = source_read.oneMoment(&db);
        return if (parsed.dry_run)
            writeSalvageFailure(stderr, parsed.format, parsed.source_path, plan)
        else
            writeSalvageExecutionFailure(stderr, parsed.format, parsed.source_path, parsed.destination_path.?, plan);
    };

    // A set refused for another installation's prepares (#407) is not torn.
    var foreign_prepares = false;
    for (summary.preparedListed()) |entry| foreign_prepares = foreign_prepares or !entry.installed;
    // Nor is one that a commit marker shows to lack a store (#630).
    if (refused_cwal_set and !foreign_prepares and !hasMissingStore(&db)) addRefusedCwalSetIssue(allocator, &db, &report) catch |err| {
        report.deinit(allocator);
        return salvageExecutionErrorFormat(stderr, parsed.format, parsed.source_path, parsed.destination_path orelse "", err);
    };
    addDamagedStoresIssue(allocator, &db, damaged_stores, &report) catch |err| {
        report.deinit(allocator);
        return salvageExecutionErrorFormat(stderr, parsed.format, parsed.source_path, parsed.destination_path orelse "", err);
    };
    addLeftOutStoresIssue(allocator, &db, &report) catch |err| {
        report.deinit(allocator);
        return salvageExecutionErrorFormat(stderr, parsed.format, parsed.source_path, parsed.destination_path orelse "", err);
    };
    addUnfinishedUnbindsIssue(allocator, &db, &report) catch |err| {
        report.deinit(allocator);
        return salvageExecutionErrorFormat(stderr, parsed.format, parsed.source_path, parsed.destination_path orelse "", err);
    };
    addPreparedTransactionsIssue(allocator, summary.preparedListed(), summary.prepared_count, hasMissingStore(&db), &report) catch |err| {
        report.deinit(allocator);
        return salvageExecutionErrorFormat(stderr, parsed.format, parsed.source_path, parsed.destination_path orelse "", err);
    };

    var plan = buildSalvagePlan(summary, report);
    plan.recoverable.user_tables = countUserTables(allocator, &db, "") catch plan.recoverable.user_tables;
    plan.recoverable.user_schema_objects = countUserSchemaObjects(allocator, &db, "") catch 0;
    plan.recoverable.user_rows = countUserRows(allocator, &db, "") catch 0;
    plan.store_user_sql = storeUserSql(allocator, &db, null, &plan.findings) catch |err| {
        plan.deinit(allocator);
        return salvageExecutionErrorFormat(stderr, parsed.format, parsed.source_path, parsed.destination_path orelse "", err);
    };
    plan.left_out = leftOut(allocator, &db, summary) catch |err| {
        plan.deinit(allocator);
        return salvageExecutionErrorFormat(stderr, parsed.format, parsed.source_path, parsed.destination_path orelse "", err);
    };
    listMissingStores(allocator, &db, &plan.findings) catch |err| {
        plan.deinit(allocator);
        return salvageExecutionErrorFormat(stderr, parsed.format, parsed.source_path, parsed.destination_path orelse "", err);
    };
    listUnfinishedIndexes(allocator, &db, &plan.findings) catch |err| {
        plan.deinit(allocator);
        return salvageExecutionErrorFormat(stderr, parsed.format, parsed.source_path, parsed.destination_path orelse "", err);
    };
    applyExtensionSalvagePlan(allocator, &db, ctx.registry, &plan) catch |err| {
        plan.deinit(allocator);
        return salvageExecutionErrorFormat(stderr, parsed.format, parsed.source_path, parsed.destination_path orelse "", err);
    };

    if (!parsed.dry_run) {
        const destination = try allocator.dupeSentinel(u8, parsed.destination_path.?, 0);
        defer allocator.free(destination);
        var result = executeSalvage(allocator, &db, destination, &plan, ctx.registry) catch |err| {
            plan.deinit(allocator);
            return salvageExecutionErrorFormat(stderr, parsed.format, parsed.source_path, parsed.destination_path.?, err);
        };
        defer result.deinit(allocator);
        result.plan.one_moment = source_read.oneMoment(&db);

        if (!result.destination_verified) {
            return writeSalvageExecutionFailure(stderr, parsed.format, parsed.source_path, parsed.destination_path.?, result.plan);
        }

        switch (parsed.format) {
            .text => try writeSalvageExecutionText(stdout, parsed.source_path, parsed.destination_path.?, result),
            .json => try writeSalvageExecutionJson(stdout, parsed.source_path, parsed.destination_path.?, result),
        }
        return ExitCode.ok;
    }

    defer plan.deinit(allocator);
    plan.one_moment = source_read.oneMoment(&db);

    const has_issues = plan.report.issue_count != 0;
    if (has_issues) {
        switch (parsed.format) {
            .text => try writeSalvageDryRunText(stderr, parsed.source_path, plan),
            .json => try writeSalvageDryRunJson(stderr, parsed.source_path, plan),
        }
        return ExitCode.check_failed;
    }

    switch (parsed.format) {
        .text => try writeSalvageDryRunText(stdout, parsed.source_path, plan),
        .json => try writeSalvageDryRunJson(stdout, parsed.source_path, plan),
    }
    return ExitCode.ok;
}

fn writeSalvageFailure(stderr: *std.Io.Writer, format: OutputFormat, source_path: []const u8, plan: SalvagePlan) !u8 {
    switch (format) {
        .text => try writeSalvageDryRunText(stderr, source_path, plan),
        .json => try writeSalvageDryRunJson(stderr, source_path, plan),
    }
    return ExitCode.check_failed;
}

fn writeSalvageExecutionFailure(
    stderr: *std.Io.Writer,
    format: OutputFormat,
    source_path: []const u8,
    destination_path: []const u8,
    plan: SalvagePlan,
) !u8 {
    const result = SalvageExecutionResult{
        .plan = plan,
        .copied = .{},
        .destination_verified = false,
    };
    switch (format) {
        .text => try writeSalvageExecutionText(stderr, source_path, destination_path, result),
        .json => try writeSalvageExecutionJson(stderr, source_path, destination_path, result),
    }
    return ExitCode.check_failed;
}

fn salvageExecutionErrorFormat(
    stderr: *std.Io.Writer,
    format: OutputFormat,
    source_path: []const u8,
    destination_path: []const u8,
    err: anyerror,
) !u8 {
    switch (format) {
        .text => {
            try writeErrorLine(stderr, "salvage failed", .{}, err);
            try stderr.print("source: {s}\ndestination: {s}\n", .{ source_path, destination_path });
        },
        .json => {
            try stderr.writeAll("{\n");
            try stderr.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stderr.writeAll("  \"status\": \"error\",\n");
            try stderr.writeAll("  \"command\": \"salvage\",\n");
            try stderr.writeAll("  \"source_path\": ");
            try writeJsonString(stderr, source_path);
            try stderr.writeAll(",\n  \"destination_path\": ");
            try writeJsonString(stderr, destination_path);
            try stderr.writeAll(",\n  \"error\": ");
            try writeJsonString(stderr, @errorName(err));
            try writeJsonErrorDetail(stderr, err);
            try stderr.writeAll(",\n  \"destination_verified\": false\n");
            try stderr.writeAll("}\n");
        },
    }
    return ExitCode.check_failed;
}

fn writeSalvageDryRunText(writer: *std.Io.Writer, source_path: []const u8, plan: SalvagePlan) !void {
    const has_issues = plan.report.issue_count != 0;
    try writer.print(
        \\Zova salvage dry-run: {s}
        \\status: {s}
        \\dry_run: true
        \\will_write_destination: false
        \\recoverability: {s}
        \\recoverable_user_tables: {d}
        \\recoverable_user_schema_objects: {d}
        \\recoverable_user_rows: {d}
        \\recoverable_extensions: {d}
        \\recoverable_extension_private_objects: {d}
        \\recoverable_extension_documents: {d}
        \\recoverable_kv_entries: {d}
        \\recoverable_objects: {d}
        \\recoverable_chunks: {d}
        \\recoverable_loose_chunks: {d}
        \\recoverable_vector_collections: {d}
        \\recoverable_vectors: {d}
        \\skipped_user_tables: {d}
        \\skipped_user_schema_objects: {d}
        \\skipped_user_rows: {d}
        \\skipped_extensions: {d}
        \\skipped_extension_private_objects: {d}
        \\skipped_extension_documents: {d}
        \\skipped_kv_entries: {d}
        \\skipped_objects: {d}
        \\skipped_chunks: {d}
        \\skipped_loose_chunks: {d}
        \\skipped_vector_collections: {d}
        \\skipped_vectors: {d}
        \\
    , .{
        source_path,
        if (has_issues) "needs_attention" else "ok",
        salvageRecoverabilityText(plan.recoverability),
        plan.recoverable.user_tables,
        plan.recoverable.user_schema_objects,
        plan.recoverable.user_rows,
        plan.recoverable.extensions,
        plan.recoverable.extension_private_objects,
        plan.recoverable.extension_documents,
        plan.recoverable.kv_entries,
        plan.recoverable.objects,
        plan.recoverable.chunks,
        plan.recoverable.loose_chunks,
        plan.recoverable.vector_collections,
        plan.recoverable.vectors,
        plan.skipped.user_tables,
        plan.skipped.user_schema_objects,
        plan.skipped.user_rows,
        plan.skipped.extensions,
        plan.skipped.extension_private_objects,
        plan.skipped.extension_documents,
        plan.skipped.kv_entries,
        plan.skipped.objects,
        plan.skipped.chunks,
        plan.skipped.loose_chunks,
        plan.skipped.vector_collections,
        plan.skipped.vectors,
    });
    try writeGraphCountsText(writer, "recoverable", plan.recoverable);
    try writeGraphCountsText(writer, "skipped", plan.skipped);
    try writer.print(
        \\issue_count: {d}
        \\sqlite_issues: {d}
        \\bound_store_issues: {d}
        \\extension_issues: {d}
        \\object_issues: {d}
        \\chunk_issues: {d}
        \\vector_issues: {d}
        \\error_issues: {d}
        \\issues_truncated: {}
        \\
    , .{
        plan.report.issue_count,
        plan.report.issue_counts.sqlite,
        plan.report.issue_counts.bound_store,
        plan.report.issue_counts.extension,
        plan.report.issue_counts.object,
        plan.report.issue_counts.chunk,
        plan.report.issue_counts.vector,
        plan.report.severity_counts.errors,
        plan.report.issues_truncated,
    });

    try writeStoreUserSqlText(writer, plan.store_user_sql, "recoverable");
    try writeLeftOutText(writer, plan.left_out);
    try writeFindingsText(writer, plan.findings);
    try writeOneMomentText(writer, "salvage", plan.one_moment);
    try writer.writeAll("issues:\n");
    if (plan.report.issues.len == 0) {
        if (plan.report.issue_count == 0) {
            try writer.writeAll("  none\n");
        } else {
            try writer.writeAll("  no issue examples shown\n");
        }
    } else {
        for (plan.report.issues) |issue| {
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
            try writer.writeByte('\n');
        }
    }

    try writer.writeAll("suggested_actions:\n");
    try writeSalvageSuggestedActionsText(writer, source_path, has_issues);
}

fn writeSalvageDryRunJson(writer: *std.Io.Writer, source_path: []const u8, plan: SalvagePlan) !void {
    const has_issues = plan.report.issue_count != 0;
    try writer.writeAll("{\n");
    try writer.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
    try writer.print("  \"status\": \"{s}\",\n", .{if (has_issues) "needs_attention" else "ok"});
    try writer.writeAll("  \"command\": \"salvage\",\n");
    try writer.writeAll("  \"dry_run\": true,\n");
    try writer.writeAll("  \"will_write_destination\": false,\n");
    try writer.writeAll("  \"source_path\": ");
    try writeJsonString(writer, source_path);
    try writer.writeAll(",\n  \"recoverability\": ");
    try writeJsonString(writer, salvageRecoverabilityText(plan.recoverability));
    try writer.writeAll(",\n  \"recoverable\": ");
    try writeSalvageCountsJson(writer, plan.recoverable);
    try writer.writeAll(",\n  \"skipped\": ");
    try writeSalvageCountsJson(writer, plan.skipped);
    try writer.writeAll(",\n  \"store_user_sql\": ");
    try writeStoreUserSqlJson(writer, plan.store_user_sql, "recoverable");
    try writeLeftOutJson(writer, plan.left_out);
    try writeFindingsJson(writer, plan.findings);
    try writer.print(",\n  \"one_moment\": {}", .{plan.one_moment});
    try writer.print(",\n  \"issue_count\": {d},\n", .{plan.report.issue_count});
    try writer.writeAll("  \"issue_counts\": ");
    try writeDiagnosticIssueCountsJson(writer, plan.report.issue_counts);
    try writer.writeAll(",\n  \"severity_counts\": ");
    try writeDiagnosticSeverityCountsJson(writer, plan.report.severity_counts);
    try writer.print(",\n  \"issues_truncated\": {},\n", .{plan.report.issues_truncated});
    try writer.writeAll("  \"issues\": ");
    try writeDiagnosticIssuesJson(writer, plan.report.issues);
    try writer.writeAll(",\n  \"suggested_actions\": ");
    try writeSalvageSuggestedActionsJson(writer, has_issues);
    try writer.writeAll("\n}\n");
}

fn writeSalvageExecutionText(
    writer: *std.Io.Writer,
    source_path: []const u8,
    destination_path: []const u8,
    result: SalvageExecutionResult,
) !void {
    try writer.print(
        \\Zova salvage: {s}
        \\status: {s}
        \\dry_run: false
        \\will_write_destination: true
        \\destination: {s}
        \\destination_verified: {}
        \\recoverability: {s}
        \\copied_user_tables: {d}
        \\copied_user_schema_objects: {d}
        \\copied_user_rows: {d}
        \\copied_extensions: {d}
        \\copied_extension_private_objects: {d}
        \\copied_extension_documents: {d}
        \\copied_kv_entries: {d}
        \\copied_objects: {d}
        \\copied_chunks: {d}
        \\copied_loose_chunks: {d}
        \\copied_vector_collections: {d}
        \\copied_vectors: {d}
        \\skipped_user_tables: {d}
        \\skipped_user_schema_objects: {d}
        \\skipped_user_rows: {d}
        \\skipped_extensions: {d}
        \\skipped_extension_private_objects: {d}
        \\skipped_extension_documents: {d}
        \\skipped_kv_entries: {d}
        \\skipped_objects: {d}
        \\skipped_chunks: {d}
        \\skipped_loose_chunks: {d}
        \\skipped_vector_collections: {d}
        \\skipped_vectors: {d}
        \\issue_count: {d}
        \\issues_truncated: {}
        \\
    , .{
        source_path,
        if (result.destination_verified) "ok" else "error",
        destination_path,
        result.destination_verified,
        salvageRecoverabilityText(result.plan.recoverability),
        result.copied.user_tables,
        result.copied.user_schema_objects,
        result.copied.user_rows,
        result.copied.extensions,
        result.copied.extension_private_objects,
        result.copied.extension_documents,
        result.copied.kv_entries,
        result.copied.objects,
        result.copied.chunks,
        result.copied.loose_chunks,
        result.copied.vector_collections,
        result.copied.vectors,
        result.plan.skipped.user_tables,
        result.plan.skipped.user_schema_objects,
        result.plan.skipped.user_rows,
        result.plan.skipped.extensions,
        result.plan.skipped.extension_private_objects,
        result.plan.skipped.extension_documents,
        result.plan.skipped.kv_entries,
        result.plan.skipped.objects,
        result.plan.skipped.chunks,
        result.plan.skipped.loose_chunks,
        result.plan.skipped.vector_collections,
        result.plan.skipped.vectors,
        result.plan.report.issue_count,
        result.plan.report.issues_truncated,
    });

    try writeGraphCountsText(writer, "copied", result.copied);
    try writeGraphCountsText(writer, "skipped", result.plan.skipped);
    try writeStoreUserSqlText(writer, result.plan.store_user_sql, "copied");
    try writeLeftOutText(writer, result.plan.left_out);
    try writeFindingsText(writer, result.plan.findings);
    try writeOneMomentText(writer, "salvage", result.plan.one_moment);
    try writer.writeAll("issues:\n");
    if (result.plan.report.issues.len == 0) {
        if (result.plan.report.issue_count == 0) {
            try writer.writeAll("  none\n");
        } else {
            try writer.writeAll("  no issue examples shown\n");
        }
    } else {
        for (result.plan.report.issues) |issue| {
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
            try writer.writeByte('\n');
        }
    }

    try writer.writeAll("suggested_actions:\n");
    if (result.destination_verified) {
        try writer.writeAll("  run zova check --deep on the destination before replacing any live file\n");
    } else {
        try writer.writeAll("  restore from a recent backup if available\n");
        try writer.writeAll("  inspect the source with zova doctor before trying salvage again\n");
    }
}

fn writeSalvageExecutionJson(
    writer: *std.Io.Writer,
    source_path: []const u8,
    destination_path: []const u8,
    result: SalvageExecutionResult,
) !void {
    try writer.writeAll("{\n");
    try writer.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
    try writer.print("  \"status\": \"{s}\",\n", .{if (result.destination_verified) "ok" else "error"});
    try writer.writeAll("  \"command\": \"salvage\",\n");
    try writer.writeAll("  \"dry_run\": false,\n");
    try writer.writeAll("  \"will_write_destination\": true,\n");
    try writer.writeAll("  \"source_path\": ");
    try writeJsonString(writer, source_path);
    try writer.writeAll(",\n  \"destination_path\": ");
    try writeJsonString(writer, destination_path);
    try writer.print(",\n  \"destination_verified\": {},\n", .{result.destination_verified});
    try writer.writeAll("  \"recoverability\": ");
    try writeJsonString(writer, salvageRecoverabilityText(result.plan.recoverability));
    try writer.writeAll(",\n  \"copied\": ");
    try writeSalvageCountsJson(writer, result.copied);
    try writer.writeAll(",\n  \"recoverable\": ");
    try writeSalvageCountsJson(writer, result.plan.recoverable);
    try writer.writeAll(",\n  \"skipped\": ");
    try writeSalvageCountsJson(writer, result.plan.skipped);
    try writer.writeAll(",\n  \"store_user_sql\": ");
    try writeStoreUserSqlJson(writer, result.plan.store_user_sql, "copied");
    try writeLeftOutJson(writer, result.plan.left_out);
    try writeFindingsJson(writer, result.plan.findings);
    try writer.print(",\n  \"one_moment\": {}", .{result.plan.one_moment});
    try writer.print(",\n  \"issue_count\": {d},\n", .{result.plan.report.issue_count});
    try writer.writeAll("  \"issue_counts\": ");
    try writeDiagnosticIssueCountsJson(writer, result.plan.report.issue_counts);
    try writer.writeAll(",\n  \"severity_counts\": ");
    try writeDiagnosticSeverityCountsJson(writer, result.plan.report.severity_counts);
    try writer.print(",\n  \"issues_truncated\": {},\n", .{result.plan.report.issues_truncated});
    try writer.writeAll("  \"issues\": ");
    try writeDiagnosticIssuesJson(writer, result.plan.report.issues);
    try writer.writeAll(",\n  \"suggested_actions\": ");
    if (result.destination_verified) {
        try writer.writeAll("[");
        try writeJsonString(writer, "run zova check --deep on the destination before replacing any live file");
        try writer.writeAll("]");
    } else {
        try writer.writeAll("[");
        try writeJsonString(writer, "restore from a recent backup if available");
        try writer.writeAll(", ");
        try writeJsonString(writer, "inspect the source with zova doctor before trying salvage again");
        try writer.writeAll("]");
    }
    try writer.writeAll("\n}\n");
}

/// One line per bound store whose file holds application SQL objects
/// (#574); `label` is `recoverable` in a dry run and `copied` otherwise.
fn writeStoreUserSqlText(writer: *std.Io.Writer, stores: []const StoreUserSql, label: []const u8) !void {
    try writer.writeAll("store_user_sql:\n");
    if (stores.len == 0) return writer.writeAll("  none\n");
    for (stores) |store| {
        try writer.print(
            "  store={s}:{s} {s}_user_tables={d} {s}_user_schema_objects={d} {s}_user_rows={d} skipped_user_tables={d} skipped_user_schema_objects={d} skipped_user_rows={d} user_version={d}\n",
            .{
                @tagName(store.kind),        store.name,
                label,                       store.counts.copied_tables,
                label,                       store.counts.copied_schema_objects,
                label,                       store.counts.copied_rows,
                store.counts.skipped_tables, store.counts.skipped_schema_objects,
                store.counts.skipped_rows,   store.counts.user_version,
            },
        );
    }
}

fn writeStoreUserSqlJson(writer: *std.Io.Writer, stores: []const StoreUserSql, label: []const u8) !void {
    try writer.writeAll("[");
    for (stores, 0..) |store, index| {
        if (index != 0) try writer.writeAll(",");
        try writer.print("\n    {{\n      \"kind\": \"{s}\",\n      \"name\": ", .{@tagName(store.kind)});
        try writeJsonString(writer, store.name);
        try writer.print(
            ",\n      \"{s}\": {{ \"user_tables\": {d}, \"user_schema_objects\": {d}, \"user_rows\": {d} }}",
            .{ label, store.counts.copied_tables, store.counts.copied_schema_objects, store.counts.copied_rows },
        );
        try writer.print(
            ",\n      \"skipped\": {{ \"user_tables\": {d}, \"user_schema_objects\": {d}, \"user_rows\": {d} }},\n      \"user_version\": {d}\n    }}",
            .{ store.counts.skipped_tables, store.counts.skipped_schema_objects, store.counts.skipped_rows, store.counts.user_version },
        );
    }
    try writer.writeAll(if (stores.len == 0) "]" else "\n  ]");
}

fn writeGraphCountsText(writer: *std.Io.Writer, label: []const u8, counts: SalvageCounts) !void {
    try writer.print("{s}_graphs: {d}\n{s}_graph_nodes: {d}\n{s}_graph_edges: {d}\n", .{ label, counts.graphs, label, counts.graph_nodes, label, counts.graph_edges });
}

fn writeLeftOutText(writer: *std.Io.Writer, left_out: std.EnumSet(SalvageLeftOut)) !void {
    try writer.writeAll("left_out:\n");
    if (left_out.count() == 0) return writer.writeAll("  none\n");
    var items = left_out.iterator();
    while (items.next()) |item| try writer.print("  {t}: {s}\n", .{ item, item.detail() });
}

fn writeLeftOutJson(writer: *std.Io.Writer, left_out: std.EnumSet(SalvageLeftOut)) !void {
    try writer.writeAll(",\n  \"left_out\": [");
    var items = left_out.iterator();
    var first = true;
    while (items.next()) |item| : (first = false) try writer.print("{s}\"{t}\"", .{ if (first) "" else ", ", item });
    try writer.writeAll("]");
}

/// What the report names one by one (#712): the application tables, indexes,
/// views and triggers that lost something, the tables whose copied rows
/// refer to a row that the copy does not have, and the unfinished indexes.
fn writeFindingsText(writer: *std.Io.Writer, findings: SalvageFindings) !void {
    inline for (.{ .{ "lost_user_sql", "rows" }, .{ "foreign_key_violations", "violations" } }) |entry| {
        const items = @field(findings, entry[0]).items;
        try writer.writeAll(entry[0] ++ ":\n");
        if (items.len == 0) try writer.writeAll("  none\n");
        for (items) |item| {
            try writer.print("  {s}=", .{item.kind});
            try writeJsonString(writer, item.name);
            if (item.store) |store| try writer.print(" store={s}", .{store});
            if (item.count) |count| {
                try writer.print(" {s}={d}", .{ entry[1], count });
            } else if (comptime std.mem.eql(u8, entry[0], "foreign_key_violations")) try writer.writeAll(" violations=unknown");
            try writer.writeAll("\n");
        }
    }
    try writer.writeAll("unfinished_indexes:\n");
    if (findings.unfinished_indexes.items.len == 0) try writer.writeAll("  none\n");
    for (findings.unfinished_indexes.items) |index| {
        try writer.writeAll("  index=");
        try writeJsonString(writer, index.name);
        try writer.writeAll(" sql=");
        try writeJsonString(writer, index.sql);
        try writer.writeAll("\n");
    }
    try writer.writeAll("missing_stores:\n");
    if (findings.missing_stores.items.len == 0) try writer.writeAll("  none\n");
    for (findings.missing_stores.items) |store| {
        try writer.print("  store={t}:{s} path=", .{ store.kind, store.name });
        try writeJsonString(writer, store.path);
        try writer.writeAll("\n");
    }
}

fn writeFindingsJson(writer: *std.Io.Writer, findings: SalvageFindings) !void {
    inline for (.{ .{ "lost_user_sql", "rows" }, .{ "foreign_key_violations", "violations" } }) |entry| {
        const items = @field(findings, entry[0]).items;
        try writer.writeAll(",\n  \"" ++ entry[0] ++ "\": [");
        for (items, 0..) |item, index| {
            try writer.print("{s}\n    {{ \"type\": \"{s}\", \"name\": ", .{ if (index == 0) "" else ",", item.kind });
            try writeJsonString(writer, item.name);
            try writer.writeAll(", \"store\": ");
            if (item.store) |store| try writeJsonString(writer, store) else try writer.writeAll("null");
            if (item.count) |count| try writer.print(", \"{s}\": {d} }}", .{ entry[1], count }) else try writer.writeAll(", \"" ++ entry[1] ++ "\": null }");
        }
        try writer.writeAll(if (items.len == 0) "]" else "\n  ]");
    }
    try writer.writeAll(",\n  \"unfinished_indexes\": [");
    for (findings.unfinished_indexes.items, 0..) |item, index| {
        try writer.print("{s}\n    {{ \"name\": ", .{if (index == 0) "" else ","});
        try writeJsonString(writer, item.name);
        try writer.writeAll(", \"sql\": ");
        try writeJsonString(writer, item.sql);
        try writer.writeAll(" }");
    }
    try writer.writeAll(if (findings.unfinished_indexes.items.len == 0) "]" else "\n  ]");
    try writer.writeAll(",\n  \"missing_stores\": [");
    for (findings.missing_stores.items, 0..) |store, index| {
        try writer.print("{s}\n    {{ \"kind\": \"{t}\", \"name\": ", .{ if (index == 0) "" else ",", store.kind });
        try writeJsonString(writer, store.name);
        try writer.writeAll(", \"path\": ");
        try writeJsonString(writer, store.path);
        try writer.writeAll(" }");
    }
    try writer.writeAll(if (findings.missing_stores.items.len == 0) "]" else "\n  ]");
}

fn writeSalvageCountsJson(writer: *std.Io.Writer, counts: SalvageCounts) !void {
    try writer.print(
        \\{{
        \\    "user_tables": {d},
        \\    "user_schema_objects": {d},
        \\    "user_rows": {d},
        \\    "extensions": {d},
        \\    "extension_private_objects": {d},
        \\    "extension_documents": {d},
        \\    "kv_entries": {d},
        \\    "graphs": {d},
        \\    "graph_nodes": {d},
        \\    "graph_edges": {d},
        \\    "objects": {d},
        \\    "chunks": {d},
        \\    "loose_chunks": {d},
        \\    "vector_collections": {d},
        \\    "vectors": {d}
        \\  }}
    , .{
        counts.user_tables,
        counts.user_schema_objects,
        counts.user_rows,
        counts.extensions,
        counts.extension_private_objects,
        counts.extension_documents,
        counts.kv_entries,
        counts.graphs,
        counts.graph_nodes,
        counts.graph_edges,
        counts.objects,
        counts.chunks,
        counts.loose_chunks,
        counts.vector_collections,
        counts.vectors,
    });
}

fn writeSalvageSuggestedActionsText(writer: *std.Io.Writer, source_path: []const u8, has_issues: bool) !void {
    if (!has_issues) {
        try writer.writeAll("  source appears recoverable\n");
        try writer.writeAll("  no destination was written\n");
        try writer.print("  run: zova salvage {s} <destination.zova>\n", .{source_path});
        return;
    }
    try writer.writeAll("  restore from a recent backup if available\n");
    try writer.print("  review this dry-run report before salvaging {s}\n", .{source_path});
    try writer.print("  run: zova salvage {s} <destination.zova>\n", .{source_path});
}

fn writeSalvageSuggestedActionsJson(writer: *std.Io.Writer, has_issues: bool) !void {
    if (!has_issues) {
        try writer.writeAll("[");
        try writeJsonString(writer, "source appears recoverable");
        try writer.writeAll(", ");
        try writeJsonString(writer, "no destination was written");
        try writer.writeAll(", ");
        try writeJsonString(writer, "run zova salvage <source.zova> <destination.zova> to create a recovery copy");
        try writer.writeAll("]");
        return;
    }
    try writer.writeAll("[");
    try writeJsonString(writer, "restore from a recent backup if available");
    try writer.writeAll(", ");
    try writeJsonString(writer, "review this dry-run report before salvaging");
    try writer.writeAll(", ");
    try writeJsonString(writer, "run zova salvage <source.zova> <destination.zova> to copy recoverable data into a new file");
    try writer.writeAll("]");
}

fn salvageRecoverabilityText(value: SalvageRecoverability) []const u8 {
    return switch (value) {
        .recoverable => "recoverable",
        .partially_recoverable => "partially_recoverable",
        .not_recoverable => "not_recoverable",
        .unknown => "unknown",
    };
}

fn buildSalvagePlan(summary: DatabaseSummary, report: DiagnosticReport) SalvagePlan {
    var recoverable = SalvageCounts{
        .user_tables = summary.user_table_count,
        .objects = summary.object_count,
        .chunks = summary.chunk_count,
        .loose_chunks = summary.loose_chunk_count,
        .vector_collections = summary.vector_collection_count,
        .vectors = summary.vector_count,
        .kv_entries = summary.kv_entry_count,
        .graphs = report.stats.graphs,
        .graph_nodes = report.stats.graph_nodes,
        .graph_edges = report.stats.graph_edges,
    };
    const skipped = SalvageCounts{
        .objects = @min(summary.object_count, report.issue_counts.object),
        .chunks = report.issue_counts.chunk,
        .vectors = @min(summary.vector_count, report.issue_counts.vector),
        .graph_edges = @min(report.stats.graph_edges, report.issue_counts.graph),
    };

    recoverable.objects = subtractClamped(recoverable.objects, skipped.objects);
    recoverable.chunks = subtractClamped(recoverable.chunks, skipped.chunks);
    recoverable.vectors = subtractClamped(recoverable.vectors, skipped.vectors);
    recoverable.graph_edges = subtractClamped(recoverable.graph_edges, skipped.graph_edges);

    const recoverability: SalvageRecoverability = if (report.issue_counts.sqlite != 0)
        .unknown
    else if (report.issue_count == 0)
        .recoverable
    else if (hasRecoverableData(recoverable))
        .partially_recoverable
    else
        .not_recoverable;

    return .{
        .report = report,
        .recoverability = recoverability,
        .recoverable = recoverable,
        .skipped = skipped,
    };
}

fn executeSalvage(
    allocator: std.mem.Allocator,
    source: *zova.Database,
    destination_path: [:0]const u8,
    plan: *SalvagePlan,
    registry: zova.ExtensionRegistry,
) !SalvageExecutionResult {
    if (plan.report.issue_counts.sqlite != 0) return error.Corrupt;

    // A store file holding application SQL objects (#574) stays a file of
    // its own, as a named store does.
    const store_files = plan.store_user_sql.len != 0 or try hasNamedStores(allocator, source);
    var destination = try zova.Database.createWithOptionsAndExtensions(destination_path, .{ .page_size = try pageSize(allocator, source, "") }, registry);
    defer destination.deinit();
    if (store_files) try bindDestinationStores(allocator, source, &destination, destination_path);

    var result_plan = plan.*;
    var copied = SalvageCounts{};
    const user_sql = try copyUserSql(allocator, source, &destination, "", null, &plan.findings);
    copied.user_tables = user_sql.copied_tables;
    copied.user_schema_objects = user_sql.copied_schema_objects;
    copied.user_rows = user_sql.copied_rows;
    result_plan.skipped.user_tables += user_sql.skipped_tables;
    result_plan.skipped.user_schema_objects += user_sql.skipped_schema_objects;
    result_plan.skipped.user_rows += user_sql.skipped_rows;
    result_plan.recoverable.user_tables = copied.user_tables;
    result_plan.recoverable.user_schema_objects = copied.user_schema_objects;
    result_plan.recoverable.user_rows = copied.user_rows;
    betweenReads(source);
    // One by one, as the application's rows (#712).
    const kv_rows = try copyTableRows(allocator, source, &destination, "", "_zova_kv", plan.recoverable.kv_entries);
    copied.kv_entries = kv_rows.copied_rows;
    result_plan.skipped.kv_entries = kv_rows.skipped_rows;
    result_plan.recoverable.kv_entries = kv_rows.copied_rows;
    const store_user_sql = try storeUserSql(allocator, source, &destination, &plan.findings);
    errdefer freeStoreUserSql(allocator, store_user_sql);
    var source_objects_buffer: [zova.max_bound_store_slot]ObjectPlace = undefined;
    const source_objects = try storePlaces(zova.ObjectStoreView, source, &source_objects_buffer);
    var source_vectors_buffer: [zova.max_bound_store_slot]VectorPlace = undefined;
    const source_vectors = try storePlaces(zova.VectorStoreView, source, &source_vectors_buffer);
    var source_graphs_buffer: [zova.max_bound_store_slot]GraphPlace = undefined;
    const source_graphs = try storePlaces(zova.GraphStoreView, source, &source_graphs_buffer);
    var destination_objects_buffer: [zova.max_bound_store_slot]ObjectPlace = undefined;
    const destination_objects = try storePlaces(zova.ObjectStoreView, &destination, &destination_objects_buffer);
    var destination_vectors_buffer: [zova.max_bound_store_slot]VectorPlace = undefined;
    const destination_vectors = try storePlaces(zova.VectorStoreView, &destination, &destination_vectors_buffer);
    for (source_objects) |*place| {
        const target = try destinationView(zova.ObjectStoreView, &destination, place);
        copied.objects += try copyValidObjects(allocator, source, place, target);
        copied.loose_chunks += try copyValidLooseChunks(allocator, source, place, target);
    }
    for (source_vectors) |*place| {
        try copyValidVectors(allocator, source, place, try destinationView(zova.VectorStoreView, &destination, place), &copied);
    }
    for (source_graphs) |*place| {
        const target = try destinationView(zova.GraphStoreView, &destination, place);
        try copyValidGraphs(allocator, source, place, target, destination_objects, destination_vectors, &copied);
    }
    // What the plan called recoverable and the destination refused is skipped.
    inline for (.{ "objects", "loose_chunks", "vector_collections", "vectors", "graphs", "graph_nodes", "graph_edges" }) |kind| {
        const refused = @field(plan.recoverable, kind) -| @field(copied, kind);
        @field(result_plan.skipped, kind) += refused;
        @field(result_plan.recoverable, kind) -= refused;
    }
    const extension_result = try zova.salvageInstalledExtensions(allocator, &source.sqlite_db, &destination.sqlite_db, registry, .copy);
    copied.extensions += extension_result.copied_extensions;
    copied.extension_private_objects += extension_result.copied_private_objects;
    result_plan.skipped.extensions = extension_result.skipped_extensions;
    result_plan.skipped.extension_private_objects = extension_result.skipped_private_objects;
    copied.extension_documents += extension_result.copied_documents;
    result_plan.skipped.extension_documents = extension_result.skipped_documents;
    result_plan.recoverable.extension_documents = copied.extension_documents;
    result_plan.recoverable.extensions = copied.extensions;
    result_plan.recoverable.extension_private_objects = copied.extension_private_objects;
    for (destination_objects) |*place| {
        const sql = try std.fmt.allocPrintSentinel(allocator, "select count(*) from {s}_zova_chunks", .{place.prefix()}, 0);
        defer allocator.free(sql);
        copied.chunks += try scalarU64(&destination, sql);
    }

    const destination_verified = try verifySalvageDestination(allocator, &destination);
    if (extension_result.skipped_documents != 0) {
        try addLeftOutDocumentsIssue(allocator, source, &destination, extension_result.skipped_documents, &plan.report);
        result_plan.report = plan.report;
    }
    // The plan's dry-run counts give way to what was copied; nothing fails
    // past this point, so the caller frees either the plan or the result.
    freeStoreUserSql(allocator, result_plan.store_user_sql);
    result_plan.store_user_sql = store_user_sql;
    result_plan.findings = plan.findings;
    refreshSalvageRecoverability(&result_plan);
    return .{
        .plan = result_plan,
        .copied = copied,
        .destination_verified = destination_verified,
    };
}

/// Give the destination the source's bound stores, each in a new file
/// beside the destination, `<stem>.<kind>s.<name>.zova`, bound under the
/// same name, as `backup` and `compact` copy such a set. Salvage calls this
/// for a set with a store not named `default` or a store file holding
/// application SQL objects; otherwise main's own tables take the stores'
/// data, and the destination is a single file.
fn bindDestinationStores(
    allocator: std.mem.Allocator,
    source: *zova.Database,
    destination: *zova.Database,
    destination_path: [:0]const u8,
) !void {
    var stores = try source.listStoresWithoutEpochs(allocator);
    defer stores.deinit(allocator);

    const stem = destination_path[0 .. destination_path.len - ".zova".len];
    for (stores.items) |store| {
        const kind_name = switch (store.kind) {
            .object => "objects",
            .vector => "vectors",
            .graph => "graphs",
        };
        const path = try std.fmt.allocPrintSentinel(allocator, "{s}.{s}.{s}.zova", .{ stem, kind_name, store.name }, 0);
        defer allocator.free(path);
        switch (store.kind) {
            .object => try zova.createObjectStore(path),
            .vector => try zova.createVectorStore(path),
            .graph => try zova.createGraphStore(path),
        }
        try destination.bindNamedStore(store.kind, store.name, path);
    }
}

/// Whether the source has a bound store not named `default`, which salvage
/// binds into the destination with `bindDestinationStores`.
fn hasNamedStores(allocator: std.mem.Allocator, source: *zova.Database) !bool {
    var stores = try source.listStoresWithoutEpochs(allocator);
    defer stores.deinit(allocator);
    for (stores.items) |store| {
        if (!std.mem.eql(u8, store.name, zova.default_store_name)) return true;
    }
    return false;
}

/// The destination view that takes the data of the source `place`: the
/// store of the same name, or main's own tables when the destination has no
/// store of that kind (`bindDestinationStores`).
fn destinationView(comptime View: type, destination: *zova.Database, place: *const StorePlace(View)) !View {
    var views: [zova.max_bound_store_slot]View = undefined;
    const first = destination.kindViews(View, &views)[0];
    if (first.slot == 0) return first;
    return switch (View) {
        zova.ObjectStoreView => (try destination.storeView(.object, place.name().?)).objects(),
        zova.VectorStoreView => (try destination.storeView(.vector, place.name().?)).vectors(),
        zova.GraphStoreView => (try destination.storeView(.graph, place.name().?)).graphs(),
        else => @compileError("destinationView takes a store view type"),
    };
}

fn applyExtensionSalvagePlan(
    allocator: std.mem.Allocator,
    source: *zova.Database,
    registry: zova.ExtensionRegistry,
    plan: *SalvagePlan,
) !void {
    const result = try zova.salvageInstalledExtensions(allocator, &source.sqlite_db, null, registry, .plan);
    plan.recoverable.extensions += result.copied_extensions;
    plan.recoverable.extension_private_objects += result.copied_private_objects;
    plan.recoverable.extension_documents += result.copied_documents;
    plan.skipped.extension_documents += result.skipped_documents;
    plan.skipped.extensions += result.skipped_extensions;
    plan.skipped.extension_private_objects += result.skipped_private_objects;
    refreshSalvageRecoverability(plan);
}

/// The text SQLite keeps before an object's name in `sqlite_schema.sql`,
/// which it stores without the schema name the object was created with.
const create_headers = [_][]const u8{
    "CREATE TABLE ",
    "CREATE VIRTUAL TABLE ",
    "CREATE INDEX ",
    "CREATE UNIQUE INDEX ",
    "CREATE VIEW ",
    "CREATE TRIGGER ",
};

/// `sql` as it creates the object in the schema `prefix` names (a schema
/// name and a dot, or empty for main), or null when `sql` does not start
/// with a header SQLite writes.
fn createSqlIn(allocator: std.mem.Allocator, sql: []const u8, prefix: []const u8) !?[:0]u8 {
    for (create_headers) |header| {
        if (sql.len > header.len and std.ascii.eqlIgnoreCase(sql[0..header.len], header)) {
            return try std.fmt.allocPrintSentinel(allocator, "{s}{s}{s}", .{ sql[0..header.len], prefix, sql[header.len..] }, 0);
        }
    }
    return null;
}

/// The name of the schema `prefix` names (a schema name and a dot, or empty
/// for main).
fn schemaName(prefix: []const u8) []const u8 {
    return if (prefix.len == 0) "main" else prefix[0 .. prefix.len - 1];
}

fn pageSize(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8) !u32 {
    const sql = try std.fmt.allocPrintSentinel(allocator, "pragma {s}page_size", .{prefix}, 0);
    defer allocator.free(sql);
    return std.math.cast(u32, try scalarU64(db, sql)) orelse error.Corrupt;
}

/// The application tables of a schema: name, SQL, whether it is a virtual
/// table, and whether its rows are its own. The tables in which FTS5 or
/// R-Tree keep a virtual table's data ("shadow" tables) belong to that
/// table and are not listed (#712). A virtual table without any computes
/// its rows (fts5vocab), so it has none to copy.
fn userTablesSql(allocator: std.mem.Allocator, prefix: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(allocator,
        \\select m.name, m.sql, l.type = 'virtual', l.type != 'virtual' or exists (
        \\  select 1 from pragma_table_list s where s.schema = l.schema and s.type = 'shadow' and {s}
        \\)
        \\from {s}sqlite_schema m join pragma_table_list l on l.name = m.name
        \\where m.type = 'table' and m.sql is not null and l.schema = '{s}' and l.type != 'shadow'
        \\  and lower(substr(m.name, 1, 6)) != '_zova_'
        \\  and lower(substr(m.name, 1, 7)) != 'sqlite_'
        \\order by l.type = 'virtual', m.name
    , .{ shadow_of_l, prefix, schemaName(prefix) }, 0);
}

/// SQLite's own rule: a shadow table is named after its virtual table, an
/// underscore, and a word without one.
const shadow_of_l = "substr(s.name, 1, length(l.name) + 1) = l.name || '_' and instr(substr(s.name, length(l.name) + 2), '_') = 0";

/// Copy the application tables, their rows, and the indexes, views and
/// triggers of the schema `prefix` names (a schema name and a dot, or empty
/// for main) into the same schema of the destination. What is lost, and
/// what refers to a lost row, goes into `findings` by name; `store` is the
/// store's name in the report, null for main.
fn copyUserSql(
    allocator: std.mem.Allocator,
    source: *zova.Database,
    destination: *zova.Database,
    prefix: []const u8,
    store: ?[]const u8,
    findings: *SalvageFindings,
) !UserSqlCopyResult {
    const tables_sql = try userTablesSql(allocator, prefix);
    defer allocator.free(tables_sql);
    var tables = try source.prepare(tables_sql);
    defer tables.deinit();

    // A row may refer to one that is copied after it, so the references are
    // checked once all rows are there.
    try destination.exec("pragma foreign_keys = off");
    var result = UserSqlCopyResult{};
    while ((try tables.step()) == .row) {
        const table_name = try allocator.dupe(u8, tables.columnText(0));
        defer allocator.free(table_name);
        const virtual = tables.columnInt64(2) != 0;
        const has_rows = tables.columnInt64(3) != 0;
        const counted: ?u64 = if (has_rows) countRowsInUserTable(allocator, source, prefix, table_name) catch null else null;
        const source_row_count = counted orelse 0;
        const created = created: {
            const schema_sql = (try createSqlIn(allocator, tables.columnText(1), prefix)) orelse break :created false;
            defer allocator.free(schema_sql);
            destination.exec(schema_sql) catch break :created false;
            break :created true;
        };
        const rows: UserSqlRowCopyResult = if (!created)
            .{ .skipped_rows = source_row_count }
        else if (virtual)
            copyVirtualTable(allocator, source, destination, prefix, table_name, source_row_count) catch .{ .skipped_rows = source_row_count }
        else
            copyTableRows(allocator, source, destination, prefix, table_name, source_row_count) catch .{ .skipped_rows = source_row_count };
        result.copied_rows += rows.copied_rows;
        result.skipped_rows += rows.skipped_rows;
        if (created) result.copied_tables += 1;
        if (!created or rows.skipped_rows != 0) {
            result.skipped_tables += 1;
            try findings.add(allocator, .lost_user_sql, store, "table", table_name, if (counted == null) null else rows.skipped_rows);
        }
    }
    try destination.exec("pragma foreign_keys = on");
    // Without any, the destination may have no file for the store.
    if (result.copied_tables != 0) try listForeignKeyViolations(allocator, destination, prefix, store, findings);

    try copySequences(allocator, source, destination, prefix);
    result.user_version = try copyUserVersion(allocator, source, destination, prefix);

    const schema_objects = try copyUserSchemaObjects(allocator, source, destination, prefix, store, findings);
    result.copied_schema_objects = schema_objects.copied_schema_objects;
    result.skipped_schema_objects = schema_objects.skipped_schema_objects;
    return result;
}

/// Name the tables with rows whose foreign key finds no row in the copy.
/// The rows stay: they are the application's data, and the source may have
/// had them so. A table that SQLite cannot check is named without a count: a
/// foreign key of it names columns that are not unique in the parent.
fn listForeignKeyViolations(
    allocator: std.mem.Allocator,
    destination: *zova.Database,
    prefix: []const u8,
    store: ?[]const u8,
    findings: *SalvageFindings,
) !void {
    const tables_sql = try userTablesSql(allocator, prefix);
    defer allocator.free(tables_sql);
    var tables = try destination.prepare(tables_sql);
    defer tables.deinit();
    while (try tables.step() == .row) {
        if (tables.columnInt64(2) != 0) continue;
        const name = tables.columnText(0);
        const count: ?u64 = countForeignKeyViolations(allocator, destination, prefix, name) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        if (count != 0) try findings.add(allocator, .foreign_key_violations, store, "table", name, count);
    }
}

/// One table at a time: a table that SQLite cannot check ends the check of
/// a whole file.
fn countForeignKeyViolations(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8, table_name: []const u8) !u64 {
    const quoted = try quoteSqlIdentifierAlloc(allocator, table_name);
    defer allocator.free(quoted);
    // The table-valued form reads main only.
    const sql = try std.fmt.allocPrintSentinel(allocator, "pragma {s}foreign_key_check({s})", .{ prefix, quoted }, 0);
    defer allocator.free(sql);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    var count: u64 = 0;
    while (try stmt.step() == .row) count += 1;
    return count;
}

/// Copy a virtual table's data as it is stored, its shadow tables' rows, all
/// or none. Reading the virtual table itself would miss what only they hold:
/// a contentless FTS5 table's index, and rowids.
/// No damaged index is copied: `quick_check` runs the check of FTS5 and
/// R-Tree too, a source that fails it is refused, and it runs again on the
/// finished copy.
fn copyVirtualTable(
    allocator: std.mem.Allocator,
    source: *zova.Database,
    destination: *zova.Database,
    prefix: []const u8,
    table_name: []const u8,
    source_row_count: u64,
) !UserSqlRowCopyResult {
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select s.name from pragma_table_list s join pragma_table_list l on l.schema = s.schema
        \\where s.schema = '{s}' and s.type = 'shadow' and l.type = 'virtual' and l.name = ?1 and {s}
        \\order by s.name
    , .{ schemaName(prefix), shadow_of_l }, 0);
    defer allocator.free(sql);
    var shadows = try source.prepare(sql);
    defer shadows.deinit();
    try shadows.bindText(1, table_name);

    try destination.begin();
    errdefer destination.rollback() catch {};
    while (try shadows.step() == .row) {
        const name = try allocator.dupe(u8, shadows.columnText(0));
        defer allocator.free(name);
        const quoted = try quoteSqlIdentifierAlloc(allocator, name);
        defer allocator.free(quoted);
        // The rows of the new, empty virtual table.
        const clear = try std.fmt.allocPrintSentinel(allocator, "delete from {s}{s}", .{ prefix, quoted }, 0);
        defer allocator.free(clear);
        try destination.exec(clear);
        const rows = try insertTableRows(allocator, source, destination, prefix, name, try countRowsInUserTable(allocator, source, prefix, name));
        if (rows.skipped_rows != 0) return error.Corrupt;
    }
    try destination.commit();
    return .{ .copied_rows = source_row_count };
}

/// Carry the AUTOINCREMENT counters of the copied tables over (#712). The
/// rows alone leave a counter at the highest id that still exists, so the
/// copy would use the ids of deleted rows again.
fn copySequences(allocator: std.mem.Allocator, source: *zova.Database, destination: *zova.Database, prefix: []const u8) !void {
    if (!try hasTable(allocator, source, prefix, "sqlite_sequence")) return;
    // Without it, no table that counts could be created.
    if (!try hasTable(allocator, destination, prefix, "sqlite_sequence")) return;
    const read_sql = try std.fmt.allocPrintSentinel(allocator, "select name, seq from {s}sqlite_sequence where lower(substr(name, 1, 6)) != '_zova_'", .{prefix}, 0);
    defer allocator.free(read_sql);
    var counters = try source.prepare(read_sql);
    defer counters.deinit();
    const delete_sql = try std.fmt.allocPrintSentinel(allocator, "delete from {s}sqlite_sequence where name = ?1", .{prefix}, 0);
    defer allocator.free(delete_sql);
    var delete = try destination.prepare(delete_sql);
    defer delete.deinit();
    const insert_sql = try std.fmt.allocPrintSentinel(allocator, "insert into {s}sqlite_sequence(name, seq) values (?1, ?2)", .{prefix}, 0);
    defer allocator.free(insert_sql);
    var insert = try destination.prepare(insert_sql);
    defer insert.deinit();
    while (try counters.step() == .row) {
        const name = try allocator.dupe(u8, counters.columnText(0));
        defer allocator.free(name);
        // A table that could not be created is reported as skipped.
        if (!try hasTable(allocator, destination, prefix, name)) continue;
        try delete.reset();
        try delete.bindText(1, name);
        try delete.expectDone();
        try insert.reset();
        try insert.bindText(1, name);
        try insert.bindInt64(2, counters.columnInt64(1));
        try insert.expectDone();
    }
}

fn hasTable(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8, name: []const u8) !bool {
    const sql = try std.fmt.allocPrintSentinel(allocator, "select 1 from {s}sqlite_schema where type = 'table' and name = ?1 collate nocase", .{prefix}, 0);
    defer allocator.free(sql);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindText(1, name);
    return try stmt.step() == .row;
}

fn readUserVersion(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8) !i64 {
    const sql = try std.fmt.allocPrintSentinel(allocator, "pragma {s}user_version", .{prefix}, 0);
    defer allocator.free(sql);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    if (try stmt.step() != .row) return 0;
    return stmt.columnInt64(0);
}

fn copyUserVersion(allocator: std.mem.Allocator, source: *zova.Database, destination: *zova.Database, prefix: []const u8) !i64 {
    const version = try readUserVersion(allocator, source, prefix);
    if (version == 0) return 0;
    const sql = try std.fmt.allocPrintSentinel(allocator, "pragma {s}user_version = {d}", .{ prefix, version }, 0);
    defer allocator.free(sql);
    try destination.exec(sql);
    return version;
}

/// The condition that keeps the placeholder of an unfinished online index
/// build, `create index ... where 0`, from passing for the index (#712).
fn finishedIndexes(allocator: std.mem.Allocator, source: *zova.Database, prefix: []const u8) ![]const u8 {
    if (prefix.len != 0 or !try hasTable(allocator, source, "", "_zova_index_builds")) return "";
    return "\n  and (type != 'index' or name collate nocase not in (select name from _zova_index_builds))";
}

/// The page size of a file that Zova creates.
const default_page_size = 4096;

/// What the source has that salvage leaves out on purpose (#712).
fn leftOut(allocator: std.mem.Allocator, source: *zova.Database, summary: DatabaseSummary) !std.EnumSet(SalvageLeftOut) {
    var result: std.EnumSet(SalvageLeftOut) = .empty;
    if (summary.replication != null) result.insert(.replication);
    inline for (.{
        .{ "_zova_ct_state", SalvageLeftOut.change_tracking },
        .{ "_zova_index_builds", SalvageLeftOut.unfinished_index_builds },
    }) |entry| {
        if (try hasTable(allocator, source, "", entry[0]) and try scalarU64(source, "select count(*) from " ++ entry[0]) != 0) result.insert(entry[1]);
    }
    try leftOutOfFile(allocator, source, "", &result);
    inline for (.{ zova.ObjectStoreView, zova.VectorStoreView, zova.GraphStoreView }) |View| {
        var buffer: [zova.max_bound_store_slot]StorePlace(View) = undefined;
        for (try storePlaces(View, source, &buffer)) |*place| {
            if (place.name() != null) try leftOutOfFile(allocator, source, place.prefix(), &result);
        }
    }
    return result;
}

fn hasMissingStore(source: *zova.Database) bool {
    var rows = source.prepare("select path from _zova_bound_stores") catch return false;
    defer rows.deinit();
    while ((rows.step() catch return false) == .row) if (isMissingFile(rows.columnText(0))) return true;
    return false;
}

/// The stores that the salvage open left out because they have no file (#630).
fn listMissingStores(allocator: std.mem.Allocator, source: *zova.Database, findings: *SalvageFindings) !void {
    if (try leftOutStores(source) == 0) return;
    var rows = try source.prepare("select role, name, path from _zova_bound_stores order by slot");
    defer rows.deinit();
    while (try rows.step() == .row) {
        if (!isMissingFile(rows.columnText(2))) continue;
        const role = rows.columnText(0);
        const kind = inline for (std.enums.values(zova.StoreKind)) |kind| {
            if (std.mem.eql(u8, role, @tagName(kind) ++ "_store")) break kind;
        } else continue;
        const name = try allocator.dupe(u8, rows.columnText(1));
        errdefer allocator.free(name);
        const path = try allocator.dupe(u8, rows.columnText(2));
        errdefer allocator.free(path);
        try findings.missing_stores.append(allocator, .{ .kind = kind, .name = name, .path = path });
    }
}

/// The name and SQL of each index whose online build had not finished, so
/// that it can be created again (#712).
fn listUnfinishedIndexes(allocator: std.mem.Allocator, source: *zova.Database, findings: *SalvageFindings) !void {
    if (!try hasTable(allocator, source, "", "_zova_index_builds")) return;
    var builds = try source.prepare("select name, target_sql from _zova_index_builds order by name");
    defer builds.deinit();
    while (try builds.step() == .row) {
        const name = try allocator.dupe(u8, builds.columnText(0));
        errdefer allocator.free(name);
        const sql = try allocator.dupe(u8, builds.columnText(1));
        errdefer allocator.free(sql);
        try findings.unfinished_indexes.append(allocator, .{ .name = name, .sql = sql });
    }
}

fn leftOutOfFile(allocator: std.mem.Allocator, source: *zova.Database, prefix: []const u8, result: *std.EnumSet(SalvageLeftOut)) !void {
    if (try hasTable(allocator, source, prefix, "sqlite_stat1")) result.insert(.planner_statistics);
    const objects = try std.fmt.allocPrintSentinel(allocator,
        \\select count(*) from {s}sqlite_schema
        \\where type in ('index', 'trigger')
        \\  and sql is not null
        \\  and lower(substr(name, 1, 6)) != '_zova_'
        \\  and lower(substr(tbl_name, 1, 6)) = '_zova_'
    , .{prefix}, 0);
    defer allocator.free(objects);
    if (try scalarU64(source, objects) != 0) result.insert(.objects_on_private_tables);
    const sql = try std.fmt.allocPrintSentinel(allocator, "pragma {s}application_id", .{prefix}, 0);
    defer allocator.free(sql);
    var stmt = try source.prepare(sql);
    defer stmt.deinit();
    if (try stmt.step() != .row) return;
    const id = stmt.columnInt64(0);
    if (id != 0 and id != cwal_application_id) result.insert(.application_id);
    // Main's page size is kept (`executeSalvage`).
    if (prefix.len != 0 and try pageSize(allocator, source, prefix) != default_page_size) result.insert(.page_size);
    if (prefix.len != 0) return;
    var encoding = try source.prepare("pragma encoding");
    defer encoding.deinit();
    if (try encoding.step() == .row and !std.mem.eql(u8, encoding.columnText(0), "UTF-8")) result.insert(.encoding);
}

fn copyUserSchemaObjects(
    allocator: std.mem.Allocator,
    source: *zova.Database,
    destination: *zova.Database,
    prefix: []const u8,
    store: ?[]const u8,
    findings: *SalvageFindings,
) !UserSqlCopyResult {
    const objects_sql = try std.fmt.allocPrintSentinel(allocator,
        \\select sql, type, name
        \\from {s}sqlite_master
        \\where type in ('index', 'view', 'trigger')
        \\  and sql is not null
        \\  and lower(substr(name, 1, 6)) != '_zova_'
        \\  and lower(substr(name, 1, 7)) != 'sqlite_'
        \\  and lower(substr(tbl_name, 1, 6)) != '_zova_'
        \\  and lower(substr(tbl_name, 1, 7)) != 'sqlite_'{s}
        \\order by
        \\  case type when 'index' then 0 when 'view' then 1 else 2 end,
        \\  name asc
    , .{ prefix, try finishedIndexes(allocator, source, prefix) }, 0);
    defer allocator.free(objects_sql);
    var objects = try source.prepare(objects_sql);
    defer objects.deinit();

    var result = UserSqlCopyResult{};
    while ((try objects.step()) == .row) {
        const created = created: {
            const schema_sql = (try createSqlIn(allocator, objects.columnText(0), prefix)) orelse break :created false;
            defer allocator.free(schema_sql);
            destination.exec(schema_sql) catch break :created false;
            break :created true;
        };
        if (created) {
            result.copied_schema_objects += 1;
            continue;
        }
        result.skipped_schema_objects += 1;
        const kind: []const u8 = inline for (.{ "index", "view" }) |kind| {
            if (std.mem.eql(u8, objects.columnText(1), kind)) break kind;
        } else "trigger";
        try findings.add(allocator, .lost_user_sql, store, kind, objects.columnText(2), null);
    }
    return result;
}

fn countUserTables(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8) !u64 {
    const tables_sql = try userTablesSql(allocator, prefix);
    defer allocator.free(tables_sql);
    const sql = try std.fmt.allocPrintSentinel(allocator, "select count(*) from ({s})", .{tables_sql}, 0);
    defer allocator.free(sql);
    return try scalarU64(db, sql);
}

fn countUserSchemaObjects(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8) !u64 {
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select count(*)
        \\from {s}sqlite_master
        \\where type in ('index', 'view', 'trigger')
        \\  and sql is not null
        \\  and lower(substr(name, 1, 6)) != '_zova_'
        \\  and lower(substr(name, 1, 7)) != 'sqlite_'
        \\  and lower(substr(tbl_name, 1, 6)) != '_zova_'
        \\  and lower(substr(tbl_name, 1, 7)) != 'sqlite_'{s}
    , .{ prefix, try finishedIndexes(allocator, db, prefix) }, 0);
    defer allocator.free(sql);
    return try scalarU64(db, sql);
}

fn countUserRows(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8) !u64 {
    const tables_sql = try userTablesSql(allocator, prefix);
    defer allocator.free(tables_sql);
    var tables = try db.prepare(tables_sql);
    defer tables.deinit();

    var count: u64 = 0;
    while ((try tables.step()) == .row) {
        if (tables.columnInt64(3) == 0) continue;
        const table_name = try allocator.dupe(u8, tables.columnText(0));
        defer allocator.free(table_name);
        count += countRowsInUserTable(allocator, db, prefix, table_name) catch 0;
    }
    return count;
}

fn countRowsInUserTable(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8, table_name: []const u8) !u64 {
    const quoted_name = try quoteSqlIdentifierAlloc(allocator, table_name);
    defer allocator.free(quoted_name);

    const sql = try std.fmt.allocPrintSentinel(allocator, "select count(*) from {s}{s}", .{ prefix, quoted_name }, 0);
    defer allocator.free(sql);

    return try scalarU64(db, sql);
}

/// What `copyUserSql` would copy from the schema `prefix` names, for a dry
/// run: tables, schema objects and rows in the `copied_` fields.
fn countUserSql(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8) !UserSqlCopyResult {
    return .{
        .copied_tables = try countUserTables(allocator, db, prefix),
        .copied_schema_objects = countUserSchemaObjects(allocator, db, prefix) catch 0,
        .copied_rows = countUserRows(allocator, db, prefix) catch 0,
        .user_version = try readUserVersion(allocator, db, prefix),
    };
}

/// The application tables, indexes, views and triggers in each bound store's
/// file (#574): copied into the destination's store of the same kind and
/// name when `destination` is given, else counted for a dry run. Lists only
/// stores that hold such objects; the caller owns the result.
fn storeUserSql(allocator: std.mem.Allocator, source: *zova.Database, destination: ?*zova.Database, findings: *SalvageFindings) ![]StoreUserSql {
    var stores: std.ArrayList(StoreUserSql) = .empty;
    errdefer {
        for (stores.items) |store| allocator.free(store.name);
        stores.deinit(allocator);
    }
    inline for (.{
        .{ zova.ObjectStoreView, zova.StoreKind.object },
        .{ zova.VectorStoreView, zova.StoreKind.vector },
        .{ zova.GraphStoreView, zova.StoreKind.graph },
    }) |entry| {
        var places_buffer: [zova.max_bound_store_slot]StorePlace(entry[0]) = undefined;
        for (try storePlaces(entry[0], source, &places_buffer)) |*place| {
            // Main's own tables are copied by the main pass.
            const name = place.name() orelse continue;
            const label = try std.fmt.allocPrint(allocator, "{t}:{s}", .{ entry[1], name });
            defer allocator.free(label);
            const counts = if (destination) |target|
                try copyUserSql(allocator, source, target, place.prefix(), label, findings)
            else
                try countUserSql(allocator, source, place.prefix());
            if (counts.copied_tables + counts.skipped_tables + counts.copied_schema_objects + counts.skipped_schema_objects == 0 and counts.user_version == 0) continue;
            const owned_name = try allocator.dupe(u8, name);
            errdefer allocator.free(owned_name);
            try stores.append(allocator, .{ .kind = entry[1], .name = owned_name, .counts = counts });
        }
    }
    return stores.toOwnedSlice(allocator);
}

/// Copy a table's rows one by one, in one transaction.
fn copyTableRows(
    allocator: std.mem.Allocator,
    source: *zova.Database,
    destination: *zova.Database,
    prefix: []const u8,
    table_name: []const u8,
    source_row_count: u64,
) !UserSqlRowCopyResult {
    try destination.begin();
    errdefer destination.rollback() catch {};
    const result = try insertTableRows(allocator, source, destination, prefix, table_name, source_row_count);
    try destination.commit();
    return result;
}

/// The columns to copy: a rowid that a query can name, and every column but
/// the generated ones, which SQLite computes (#712).
fn copiedColumns(allocator: std.mem.Allocator, source: *zova.Database, prefix: []const u8, table_name: []const u8) !std.ArrayList([]u8) {
    var columns: std.ArrayList([]u8) = .empty;
    errdefer freeColumns(allocator, &columns);
    var info = try source.prepare("select name from pragma_table_xinfo(?1, ?2) where hidden = 0 order by cid");
    defer info.deinit();
    try info.bindText(1, table_name);
    try info.bindText(2, schemaName(prefix));
    // A column may have one of the rowid's names, and hides it then.
    var rowid_names = [_]?[]const u8{ "rowid", "_rowid_", "oid" };
    while (try info.step() == .row) {
        for (&rowid_names) |*name| {
            if (name.*) |value| if (std.ascii.eqlIgnoreCase(value, info.columnText(0))) {
                name.* = null;
            };
        }
        const quoted = try quoteSqlIdentifierAlloc(allocator, info.columnText(0));
        errdefer allocator.free(quoted);
        try columns.append(allocator, quoted);
    }
    var list = try source.prepare("select wr from pragma_table_list where schema = ?1 and name = ?2");
    defer list.deinit();
    try list.bindText(1, schemaName(prefix));
    try list.bindText(2, table_name);
    if (try list.step() != .row or list.columnInt64(0) != 0) return columns;
    for (rowid_names) |name| if (name) |value| {
        const owned = try allocator.dupe(u8, value);
        errdefer allocator.free(owned);
        try columns.insert(allocator, 0, owned);
        break;
    };
    return columns;
}

fn freeColumns(allocator: std.mem.Allocator, columns: *std.ArrayList([]u8)) void {
    for (columns.items) |column| allocator.free(column);
    columns.deinit(allocator);
}

fn insertTableRows(
    allocator: std.mem.Allocator,
    source: *zova.Database,
    destination: *zova.Database,
    prefix: []const u8,
    table_name: []const u8,
    source_row_count: u64,
) !UserSqlRowCopyResult {
    const quoted_name = try quoteSqlIdentifierAlloc(allocator, table_name);
    defer allocator.free(quoted_name);
    var columns = try copiedColumns(allocator, source, prefix, table_name);
    defer freeColumns(allocator, &columns);
    const column_list = try std.mem.join(allocator, ", ", columns.items);
    defer allocator.free(column_list);

    const select_sql = try std.fmt.allocPrintSentinel(allocator, "select {s} from {s}{s}", .{ column_list, prefix, quoted_name }, 0);
    defer allocator.free(select_sql);
    var read_rows = try source.prepare(select_sql);
    defer read_rows.deinit();

    const column_count: c_int = @intCast(columns.items.len);
    const placeholders = try allocator.alloc(u8, columns.items.len * 2);
    defer allocator.free(placeholders);
    for (0..columns.items.len) |index| placeholders[index * 2 ..][0..2].* = "?,".*;
    // `or abort`: a table's own conflict rule could drop or replace a row
    // without an error.
    const insert_sql = try std.fmt.allocPrintSentinel(allocator, "insert or abort into {s}{s} ({s}) values ({s})", .{ prefix, quoted_name, column_list, placeholders[0 .. placeholders.len - 1] }, 0);
    defer allocator.free(insert_sql);

    var insert_row = destination.prepare(insert_sql) catch return .{ .skipped_rows = source_row_count };
    defer insert_row.deinit();

    var result = UserSqlRowCopyResult{};
    // Rows behind a place that cannot be read count as skipped, below.
    while ((read_rows.step() catch .done) == .row) {
        var column_index: c_int = 0;
        var row_failed = false;
        while (column_index < column_count) : (column_index += 1) {
            const bind_index: c_int = column_index + 1;
            const bind_result = switch (read_rows.columnType(column_index)) {
                .integer => insert_row.bindInt64(bind_index, read_rows.columnInt64(column_index)),
                .float => insert_row.bindDouble(bind_index, read_rows.columnDouble(column_index)),
                .text => insert_row.bindText(bind_index, read_rows.columnText(column_index)),
                .blob => insert_row.bindBlob(bind_index, read_rows.columnBlob(column_index)),
                .null => insert_row.bindNull(bind_index),
            };
            bind_result catch {
                row_failed = true;
                break;
            };
        }
        if (!row_failed) {
            insert_row.expectDone() catch {
                row_failed = true;
            };
        }
        if (row_failed) {
            result.skipped_rows += 1;
        } else {
            result.copied_rows += 1;
        }
        insert_row.reset() catch {};
        insert_row.clearBindings() catch {};
    }
    result.skipped_rows = @max(result.skipped_rows, source_row_count -| result.copied_rows);
    return result;
}

fn copyValidObjects(allocator: std.mem.Allocator, source: *zova.Database, place: *const ObjectPlace, destination: zova.ObjectStoreView) !u64 {
    // The private tables of a bound store are in its attached schema; the
    // reads below go through the store's view.
    const sql = try std.fmt.allocPrintSentinel(allocator, "select object_id, chunker from {s}_zova_objects order by hex(object_id)", .{place.prefix()}, 0);
    defer allocator.free(sql);
    var objects = try source.prepare(sql);
    defer objects.deinit();

    var copied: u64 = 0;
    while ((try objects.step()) == .row) {
        const raw_id = objects.columnBlob(0);
        if (raw_id.len != @sizeOf(zova.ObjectId)) continue;

        var id: zova.ObjectId = undefined;
        @memcpy(&id, raw_id);
        var object = place.view.getObject(allocator, id) catch continue;

        defer object.deinit(allocator);

        // The same chunks as in the source: a graph node or a trigram
        // document can point at one (#712).
        const profile: zova.ObjectStorageProfile = if (std.mem.eql(u8, objects.columnText(1), "fixed-1m-v1")) .streaming else .deduplication;
        const copied_id = putObjectAs(allocator, destination, object.bytes, profile) catch continue;
        if (std.mem.eql(u8, copied_id[0..], id[0..])) copied += 1;
    }
    return copied;
}

fn putObjectAs(allocator: std.mem.Allocator, destination: zova.ObjectStoreView, bytes: []const u8, profile: zova.ObjectStorageProfile) !zova.ObjectId {
    if (profile == .deduplication) return destination.putObject(bytes);
    var writer = try destination.objectWriterWithOptions(allocator, .{ .profile = profile });
    defer writer.deinit();
    try writer.write(bytes);
    return writer.finish();
}

fn copyValidLooseChunks(allocator: std.mem.Allocator, source: *zova.Database, place: *const ObjectPlace, destination: zova.ObjectStoreView) !u64 {
    const prefix = place.prefix();
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select c.chunk_hash
        \\from {s}_zova_chunks c
        \\where not exists (
        \\  select 1 from {s}_zova_object_chunks oc where oc.chunk_hash = c.chunk_hash
        \\)
        \\order by hex(c.chunk_hash)
    , .{ prefix, prefix }, 0);
    defer allocator.free(sql);
    var chunks = try source.prepare(sql);
    defer chunks.deinit();

    var copied: u64 = 0;
    while ((try chunks.step()) == .row) {
        const raw_hash = chunks.columnBlob(0);
        if (raw_hash.len != @sizeOf(zova.ObjectChunkId)) continue;

        var hash: zova.ObjectChunkId = undefined;
        @memcpy(&hash, raw_hash);
        var chunk = place.view.getObjectChunk(allocator, hash) catch continue;

        // The profile is not stored with a loose chunk; `streaming` takes a
        // chunk of any size that the format allows (#718).
        destination.putObjectChunkWithOptions(hash, chunk.bytes, .{ .profile = .streaming }) catch {
            chunk.deinit(allocator);
            continue;
        };
        chunk.deinit(allocator);
        copied += 1;
    }
    return copied;
}

fn copyValidVectors(
    allocator: std.mem.Allocator,
    source: *zova.Database,
    place: *const VectorPlace,
    destination: zova.VectorStoreView,
    copied: *SalvageCounts,
) !void {
    var collections = try place.view.listVectorCollections(allocator);
    defer collections.deinit(allocator);
    const prefix = place.prefix();
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select v.vector_id
        \\from {s}_zova_vectors v
        \\join {s}_zova_vector_collections c on c.collection_key = v.collection_key
        \\where c.name = ?
        \\order by v.vector_id asc
    , .{ prefix, prefix }, 0);
    defer allocator.free(sql);

    for (collections.items) |collection| {
        destination.createVectorCollection(collection.name, .{
            .dimensions = collection.dimensions,
            .metric = collection.metric,
            .element_type = collection.element_type,
        }) catch continue;
        copied.vector_collections += 1;

        var vectors = try source.prepare(sql);
        defer vectors.deinit();
        try vectors.bindText(1, collection.name);

        while ((try vectors.step()) == .row) {
            const vector_id = try allocator.dupe(u8, vectors.columnText(0));

            var vector = place.view.getVector(allocator, collection.name, vector_id) catch {
                allocator.free(vector_id);
                continue;
            };

            destination.putVector(collection.name, vector.id, vector.values.asConst()) catch {
                vector.deinit(allocator);
                allocator.free(vector_id);
                continue;
            };
            vector.deinit(allocator);
            allocator.free(vector_id);
            copied.vectors += 1;
        }
    }
}

fn copyValidGraphs(
    allocator: std.mem.Allocator,
    source: *zova.Database,
    place: *const GraphPlace,
    destination: zova.GraphStoreView,
    destination_objects: []const ObjectPlace,
    destination_vectors: []const VectorPlace,
    copied: *SalvageCounts,
) !void {
    const prefix = place.prefix();
    // The keys and the order are the source's: an application may keep a
    // node's or an edge's key (#712). The put functions give out new ones,
    // so each row gets its own back before the next one is put.
    try destination.db.begin();
    errdefer destination.db.rollback() catch {};
    var destination_prefix_buffer: [128]u8 = undefined;
    const destination_prefix = try std.fmt.bufPrint(&destination_prefix_buffer, "{s}.", .{(try destination.storageSchema()).sqliteName()});
    var keep_graph = try prepareKeepKey(allocator, destination.db, destination_prefix, "_zova_graphs", "graph_key", "name = ?3");
    defer keep_graph.deinit();
    var keep_node = try prepareKeepKey(allocator, destination.db, destination_prefix, "_zova_graph_nodes", "node_key", "graph_key = ?3 and node_id = ?4");
    defer keep_node.deinit();
    var keep_edge = try prepareKeepKey(allocator, destination.db, destination_prefix, "_zova_graph_edges", "edge_key", "edge_key = ?3");
    defer keep_edge.deinit();
    const graphs_sql = try std.fmt.allocPrintSentinel(allocator, "select name, graph_key, created_order from {s}_zova_graphs order by created_order, name", .{prefix}, 0);
    defer allocator.free(graphs_sql);
    var graphs = try source.prepare(graphs_sql);
    defer graphs.deinit();
    while ((try graphs.step()) == .row) {
        const graph_name = graphs.columnText(0);
        if (!isValidGraphAsciiName(graph_name, 128)) continue;
        destination.createGraph(graph_name) catch continue;
        try keep_graph.reset();
        try keep_graph.bindText(3, graph_name);
        try keepKey(&keep_graph, graphs.columnInt64(1), graphs.columnInt64(2));
        copied.graphs += 1;
    }

    const nodes_sql = try std.fmt.allocPrintSentinel(allocator,
        \\select g.name, n.node_id, n.kind, n.target_type, n.target_namespace, n.target_ref, n.node_key, n.created_order, n.graph_key
        \\from {s}_zova_graph_nodes n
        \\join {s}_zova_graphs g on g.graph_key = n.graph_key
        \\order by n.created_order, g.name, n.node_id
    , .{ prefix, prefix }, 0);
    defer allocator.free(nodes_sql);
    var nodes = try source.prepare(nodes_sql);
    defer nodes.deinit();
    while ((try nodes.step()) == .row) {
        const graph_name = nodes.columnText(0);
        const node_id = nodes.columnText(1);
        const kind = nodes.columnText(2);
        const target_type_text = nodes.columnText(3);
        if (!isValidGraphAsciiName(graph_name, 128)) continue;
        if (!isValidGraphNodeId(node_id)) continue;
        if (!isValidGraphAsciiName(kind, 128)) continue;
        const target_type = graphTargetTypeFromText(target_type_text) orelse continue;
        const target_namespace = if (nodes.columnType(4) == .null) null else nodes.columnText(4);
        const target_ref = if (nodes.columnType(5) == .null) null else nodes.columnText(5);
        if (target_namespace) |value| {
            if (!isValidGraphOptionalText(value)) continue;
        }
        if (target_ref) |value| {
            if (!isValidGraphOptionalText(value)) continue;
        }
        if (!graphTargetReferenceAvailable(destination_objects, destination_vectors, target_type, target_namespace, target_ref)) continue;
        destination.putGraphNode(.{
            .graph_name = graph_name,
            .node_id = node_id,
            .kind = kind,
            .target_type = target_type,
            .target_namespace = target_namespace,
            .target_ref = target_ref,
        }) catch continue;
        try keep_node.reset();
        try keep_node.bindInt64(3, nodes.columnInt64(8));
        try keep_node.bindText(4, node_id);
        try keepKey(&keep_node, nodes.columnInt64(6), nodes.columnInt64(7));
        copied.graph_nodes += 1;
    }

    const edges_sql = try std.fmt.allocPrintSentinel(allocator,
        \\select g.name, from_node.node_id, et.name, to_node.node_id, e.payload, e.edge_key, e.created_order
        \\from {s}_zova_graph_edges e
        \\join {s}_zova_graphs g on g.graph_key = e.graph_key
        \\join {s}_zova_graph_edge_types et on et.graph_key=e.graph_key and et.edge_type_key=e.edge_type_key
        \\join {s}_zova_graph_nodes from_node on from_node.graph_key = e.graph_key and from_node.node_key = e.from_node_key
        \\join {s}_zova_graph_nodes to_node on to_node.graph_key = e.graph_key and to_node.node_key = e.to_node_key
        \\order by e.created_order, g.name, from_node.node_id, et.name, to_node.node_id
    , .{ prefix, prefix, prefix, prefix, prefix }, 0);
    defer allocator.free(edges_sql);
    var edges = try source.prepare(edges_sql);
    defer edges.deinit();
    while ((try edges.step()) == .row) {
        const graph_name = edges.columnText(0);
        const from_node_id = edges.columnText(1);
        const edge_type = edges.columnText(2);
        const to_node_id = edges.columnText(3);
        if (!isValidGraphAsciiName(graph_name, 128)) continue;
        if (!isValidGraphNodeId(from_node_id)) continue;
        if (!isValidGraphAsciiName(edge_type, 128)) continue;
        if (!isValidGraphNodeId(to_node_id)) continue;
        const edge: zova.GraphEdgeInput = .{
            .graph_name = graph_name,
            .from_node_id = from_node_id,
            .edge_type = edge_type,
            .to_node_id = to_node_id,
        };
        var edge_key: [1]i64 = undefined;
        destination.putGraphEdgesKeyed(&.{edge}, &edge_key) catch continue;
        const payload = edges.columnBlob(4);
        if (payload.len != 0) destination.replaceGraphEdgePayloads(graph_name, &.{.{ .edge_key = edge_key[0], .payload = payload }}) catch {
            // An edge without its payload would pass for a copied one.
            try destination.deleteGraphEdge(edge);
            continue;
        };
        try keep_edge.reset();
        try keep_edge.bindInt64(3, edge_key[0]);
        try keepKey(&keep_edge, edges.columnInt64(5), edges.columnInt64(6));
        copied.graph_edges += 1;
    }
    try destination.db.commit();
}

fn prepareKeepKey(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8, table: []const u8, key: []const u8, condition: []const u8) !zova.sqlite.Statement {
    const sql = try std.fmt.allocPrintSentinel(allocator, "update {s}{s} set {s} = ?1, created_order = ?2 where {s}", .{ prefix, table, key, condition }, 0);
    defer allocator.free(sql);
    return db.prepare(sql);
}

fn keepKey(stmt: *zova.sqlite.Statement, key: i64, created_order: i64) !void {
    try stmt.bindInt64(1, key);
    try stmt.bindInt64(2, created_order);
    try stmt.expectDone();
}

/// Graph targets name no store, so a target is available when any
/// destination place of its kind holds it.
fn graphTargetReferenceAvailable(
    objects: []const ObjectPlace,
    vectors: []const VectorPlace,
    target_type: zova.GraphTargetType,
    target_namespace: ?[]const u8,
    target_ref: ?[]const u8,
) bool {
    switch (target_type) {
        .object => {
            const ref = target_ref orelse return false;
            const id = parseHex32(ref) catch return false;
            for (objects) |place| if (place.view.hasObject(id) catch false) return true;
            return false;
        },
        .object_chunk => {
            const ref = target_ref orelse return false;
            const id = parseHex32(ref) catch return false;
            for (objects) |place| if (place.view.hasObjectChunk(id) catch false) return true;
            return false;
        },
        .vector => {
            const collection = target_namespace orelse return false;
            const vector_id = target_ref orelse return false;
            for (vectors) |place| if (place.view.hasVector(collection, vector_id) catch false) return true;
            return false;
        },
        else => return true,
    }
}

fn verifySalvageDestination(allocator: std.mem.Allocator, destination: *zova.Database) !bool {
    quickCheck(allocator, destination) catch return false;
    var report = runDiagnostics(allocator, destination, 0) catch return false;
    defer report.deinit(allocator);
    return report.issue_count == 0;
}

fn subtractClamped(value: u64, amount: u64) u64 {
    return if (amount >= value) 0 else value - amount;
}

fn refreshSalvageRecoverability(plan: *SalvagePlan) void {
    plan.recoverability = if (plan.report.issue_counts.sqlite != 0)
        .unknown
    else if (plan.report.issue_count == 0 and !hasSkippedData(plan.skipped) and !storeUserSqlSkipped(plan.store_user_sql))
        .recoverable
    else if (hasRecoverableData(plan.recoverable) or storeUserSqlCopied(plan.store_user_sql))
        .partially_recoverable
    else
        .not_recoverable;
}

fn hasRecoverableData(counts: SalvageCounts) bool {
    return counts.user_tables != 0 or
        counts.user_schema_objects != 0 or
        counts.user_rows != 0 or
        counts.extensions != 0 or
        counts.extension_private_objects != 0 or
        counts.extension_documents != 0 or
        counts.kv_entries != 0 or
        counts.graphs != 0 or
        counts.graph_nodes != 0 or
        counts.graph_edges != 0 or
        counts.objects != 0 or
        counts.chunks != 0 or
        counts.loose_chunks != 0 or
        counts.vector_collections != 0 or
        counts.vectors != 0;
}

fn storeUserSqlCopied(stores: []const StoreUserSql) bool {
    for (stores) |store| {
        if (store.counts.copied_tables + store.counts.copied_schema_objects + store.counts.copied_rows != 0) return true;
    }
    return false;
}

fn storeUserSqlSkipped(stores: []const StoreUserSql) bool {
    for (stores) |store| {
        if (store.counts.skipped_tables + store.counts.skipped_schema_objects + store.counts.skipped_rows != 0) return true;
    }
    return false;
}

fn hasSkippedData(counts: SalvageCounts) bool {
    return counts.user_tables != 0 or
        counts.user_schema_objects != 0 or
        counts.user_rows != 0 or
        counts.extensions != 0 or
        counts.extension_private_objects != 0 or
        counts.extension_documents != 0 or
        counts.kv_entries != 0 or
        counts.graphs != 0 or
        counts.graph_nodes != 0 or
        counts.graph_edges != 0 or
        counts.objects != 0 or
        counts.chunks != 0 or
        counts.loose_chunks != 0 or
        counts.vector_collections != 0 or
        counts.vectors != 0;
}
