//! Read-only integrity checks used by check, doctor, and salvage.

const std = @import("std");
const zova = @import("zova");
const sqlite = zova.sqlite;

const DiagnosticIssue = @import("types.zig").DiagnosticIssue;
const DiagnosticIssueArea = @import("types.zig").DiagnosticIssueArea;
const DiagnosticReport = @import("types.zig").DiagnosticReport;
const DatabaseSummary = @import("types.zig").DatabaseSummary;
const betweenReads = @import("common.zig").betweenReads;
const isMissingFile = @import("common.zig").isMissingFile;
const isUnknownFile = @import("common.zig").isUnknownFile;
const usesCwal = @import("common.zig").usesCwal;
const StorePlace = @import("common.zig").StorePlace;
const storePlaces = @import("common.zig").storePlaces;
const graphTargetTypeFromText = @import("common.zig").graphTargetTypeFromText;
const lowerHexAlloc = @import("common.zig").lowerHexAlloc;
const parseHex32 = @import("parse.zig").parseHex32;
const sqliteMetaValueAlloc = @import("common.zig").sqliteMetaValueAlloc;
const StoreSlots = @import("common.zig").StoreSlots;
const startsWithZovaPrefix = @import("common.zig").startsWithZovaPrefix;
const check_constraints = @import("check_constraints.zig");

const ObjectPlace = StorePlace(zova.ObjectStoreView);
const VectorPlace = StorePlace(zova.VectorStoreView);
const GraphPlace = StorePlace(zova.GraphStoreView);

pub const DiagnosticOptions = struct {
    /// Evaluate the CHECK constraints of every ordinary table (#526): one
    /// extra scan of each table that has them. `check --deep` and `doctor`.
    check_constraints: bool = false,
};

pub fn runDiagnostics(allocator: std.mem.Allocator, db: *zova.Database, issue_limit: usize) !DiagnosticReport {
    return runDiagnosticsWithOptions(allocator, db, issue_limit, .{});
}

pub fn runDiagnosticsWithOptions(allocator: std.mem.Allocator, db: *zova.Database, issue_limit: usize, options: DiagnosticOptions) !DiagnosticReport {
    var issues: std.ArrayList(DiagnosticIssue) = .empty;
    errdefer {
        for (issues.items) |*issue| issue.deinit(allocator);
        issues.deinit(allocator);
    }

    var report = DiagnosticReport{ .issue_limit = issue_limit };
    try validateBoundStores(allocator, db, &report, &issues);
    try validateExtensions(allocator, db, &report, &issues);

    // Every bound store of each kind, or main's own tables of a kind with
    // no store bound.
    var object_buffer: [zova.max_bound_store_slot]ObjectPlace = undefined;
    const object_places = try storePlaces(zova.ObjectStoreView, db, &object_buffer);
    var vector_buffer: [zova.max_bound_store_slot]VectorPlace = undefined;
    const vector_places = try storePlaces(zova.VectorStoreView, db, &vector_buffer);
    var graph_buffer: [zova.max_bound_store_slot]GraphPlace = undefined;
    const graph_places = try storePlaces(zova.GraphStoreView, db, &graph_buffer);

    for (object_places) |*place| try collectObjectStorageStats(allocator, db, place, &report, &issues);
    report.stats.object_deduplicated_bytes = report.stats.object_logical_bytes -| report.stats.object_referenced_chunk_bytes;
    for (object_places) |*place| {
        try validateObjects(allocator, db, place, &report, &issues);
        try validateLooseChunks(allocator, db, place, &report, &issues);
    }
    betweenReads(db);
    for (vector_places) |*place| try validateVectors(allocator, db, place, &report, &issues);
    for (graph_places) |*place| try validateGraphs(allocator, db, place, object_places, vector_places, &report, &issues);
    try validateCommitProtocol(allocator, db, &report, &issues);
    errdefer report.deinit(allocator);
    if (options.check_constraints) {
        const places: SchemaPlaces = .{ .objects = object_places, .vectors = vector_places, .graphs = graph_places };
        try verifyCheckConstraints(allocator, db, places, &report, &issues);
    }
    report.issues = try issues.toOwnedSlice(allocator);
    return report;
}

const SchemaPlaces = struct {
    objects: []const ObjectPlace,
    vectors: []const VectorPlace,
    graphs: []const GraphPlace,

    /// The bound store attached as `schema`, or null for main.
    fn storeName(self: SchemaPlaces, schema: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, schema, "main")) return null;
        inline for (.{ self.objects, self.vectors, self.graphs }) |places| {
            for (places) |*place| {
                const prefix = place.prefix();
                if (prefix.len == schema.len + 1 and std.mem.startsWith(u8, prefix, schema)) return place.name();
            }
        }
        return schema;
    }
};

const CheckedTable = struct { name: []u8, sql: []u8 };

/// The CHECK constraints of every ordinary table in main and in every bound
/// store, Zova's private tables included (#526). SQLite does not load them
/// on a read-only connection, so each is read back from its table's CREATE
/// TABLE text (`check_constraints.zig`) and evaluated in one scan of the
/// table, inside the caller's read. A violated constraint is an issue; one
/// that could not be read or evaluated is a `check_constraint_not_verified`
/// warning, which leaves the check incomplete.
fn verifyCheckConstraints(allocator: std.mem.Allocator, db: *zova.Database, places: SchemaPlaces, report: *DiagnosticReport, issues: *std.ArrayList(DiagnosticIssue)) !void {
    var warnings: std.ArrayList(DiagnosticReport.CheckConstraintWarning) = .empty;
    defer {
        for (warnings.items) |*warning| warning.deinit(allocator);
        warnings.deinit(allocator);
    }
    var counts: DiagnosticReport.CheckConstraintCounts = .{};

    var schemas: std.ArrayList([]u8) = .empty;
    defer {
        for (schemas.items) |schema| allocator.free(schema);
        schemas.deinit(allocator);
    }
    {
        var list = try db.prepare("select name from pragma_database_list where name <> 'temp' order by seq");
        defer list.deinit();
        while (try list.step() == .row) {
            const name = try allocator.dupe(u8, list.columnText(0));
            errdefer allocator.free(name);
            try schemas.append(allocator, name);
        }
    }

    var context: CheckContext = .{ .allocator = allocator, .db = db, .report = report, .issues = issues, .warnings = &warnings, .counts = &counts };
    for (schemas.items) |schema| {
        context.schema = schema;
        context.store = places.storeName(schema);
        const tables = try loadCheckedTables(allocator, db, schema);
        defer {
            for (tables) |table| {
                allocator.free(table.name);
                allocator.free(table.sql);
            }
            allocator.free(tables);
        }
        for (tables) |table| try context.verifyTable(table);
    }
    report.check_constraints = counts;
    report.check_constraint_warnings = try warnings.toOwnedSlice(allocator);
}

/// The ordinary tables of `schema` with their CREATE TABLE text: not
/// SQLite's own, not virtual tables.
fn loadCheckedTables(allocator: std.mem.Allocator, db: *zova.Database, schema: []const u8) ![]CheckedTable {
    var sql: std.Io.Writer.Allocating = .init(allocator);
    defer sql.deinit();
    try sql.writer.writeAll("select name, sql from ");
    try check_constraints.writeQuotedIdentifier(&sql.writer, schema);
    try sql.writer.writeAll(".sqlite_schema where type = 'table' and sql is not null and name not like 'sqlite\\_%' escape '\\' order by name");
    try sql.writer.writeByte(0);
    const text = sql.written();

    var tables: std.ArrayList(CheckedTable) = .empty;
    errdefer {
        for (tables.items) |table| {
            allocator.free(table.name);
            allocator.free(table.sql);
        }
        tables.deinit(allocator);
    }
    var stmt = try db.prepare(text[0 .. text.len - 1 :0]);
    defer stmt.deinit();
    while (try stmt.step() == .row) {
        const create = stmt.columnText(1);
        if (create.len >= "create virtual".len and std.ascii.eqlIgnoreCase(create[0.."create virtual".len], "create virtual")) continue;
        const name = try allocator.dupe(u8, stmt.columnText(0));
        errdefer allocator.free(name);
        const owned_sql = try allocator.dupe(u8, create);
        errdefer allocator.free(owned_sql);
        try tables.append(allocator, .{ .name = name, .sql = owned_sql });
    }
    return try tables.toOwnedSlice(allocator);
}

/// How a report names a CHECK constraint: as SQLite does, by its
/// CONSTRAINT name or its expression, except in Zova's private tables, whose
/// schema SQL the CLI does not print: there by its position, `#N`.
fn constraintLabel(buffer: *[24]u8, table: []const u8, check: check_constraints.Check) []const u8 {
    if (!startsWithZovaPrefix(table)) return check.label();
    return std.fmt.bufPrint(buffer, "#{d}", .{check.ordinal}) catch unreachable;
}

const CheckContext = struct {
    allocator: std.mem.Allocator,
    db: *zova.Database,
    report: *DiagnosticReport,
    issues: *std.ArrayList(DiagnosticIssue),
    warnings: *std.ArrayList(DiagnosticReport.CheckConstraintWarning),
    counts: *DiagnosticReport.CheckConstraintCounts,
    schema: []const u8 = "",
    store: ?[]const u8 = null,

    fn verifyTable(self: *CheckContext, table: CheckedTable) !void {
        var extraction = try check_constraints.extract(self.allocator, table.sql);
        defer extraction.deinit(self.allocator);
        if (extraction.keywords == 0 and extraction.complete) return;
        if (!extraction.verifiable()) {
            self.counts.not_verified += extraction.unverifiedCount();
            try self.notVerified(table.name, null, "its CHECK constraints could not be read from its CREATE TABLE text");
            return;
        }

        // Each expression alone first, so one that cannot be evaluated (an
        // extension function or collation not loaded here) leaves the others
        // verified.
        var evaluable: std.ArrayList(check_constraints.Check) = .empty;
        defer evaluable.deinit(self.allocator);
        for (extraction.checks) |check| {
            const sql = try self.statementSql(table.name, "select 1", &.{check}, " limit 0");
            defer self.allocator.free(sql);
            if (self.db.prepare(sql)) |stmt_value| {
                var stmt = stmt_value;
                stmt.deinit();
                try evaluable.append(self.allocator, check);
            } else |err| {
                if (err == error.OutOfMemory) return err;
                self.counts.not_verified += 1;
                try self.notVerified(table.name, check, self.db.errorMessage());
            }
        }
        if (evaluable.items.len == 0) return;

        const sql = try self.countSql(table.name, evaluable.items);
        defer self.allocator.free(sql);
        const failing = try self.allocator.alloc(i64, evaluable.items.len);
        defer self.allocator.free(failing);
        scan: {
            var stmt = self.db.prepare(sql) catch |err| {
                if (err == error.OutOfMemory) return err;
                break :scan;
            };
            defer stmt.deinit();
            const step = stmt.step() catch |err| {
                if (err == error.OutOfMemory) return err;
                break :scan;
            };
            if (step != .row) break :scan;
            for (failing, 0..) |*count, index| count.* = stmt.columnInt64(@intCast(index));
            for (evaluable.items, failing) |check, count| {
                self.counts.verified += 1;
                if (count > 0) try self.violated(table.name, check, count);
            }
            return;
        }
        // The scan failed as a whole: none of its constraints was verified.
        self.counts.not_verified += evaluable.items.len;
        const message = try self.allocator.dupe(u8, self.db.errorMessage());
        defer self.allocator.free(message);
        for (evaluable.items) |check| try self.notVerified(table.name, check, message);
    }

    /// `head from "schema"."table" where not (expr)` and `tail`, NUL-terminated.
    fn statementSql(self: *CheckContext, table: []const u8, head: []const u8, checks: []const check_constraints.Check, tail: []const u8) ![:0]u8 {
        var sql: std.Io.Writer.Allocating = .init(self.allocator);
        defer sql.deinit();
        try sql.writer.writeAll(head);
        try self.writeFrom(&sql.writer, table);
        try sql.writer.writeAll(" where ");
        try check_constraints.writeViolation(&sql.writer, checks[0]);
        try sql.writer.writeAll(tail);
        return try self.allocator.dupeSentinel(u8, sql.written(), 0);
    }

    /// One scan counting the rows that break each constraint.
    fn countSql(self: *CheckContext, table: []const u8, checks: []const check_constraints.Check) ![:0]u8 {
        var sql: std.Io.Writer.Allocating = .init(self.allocator);
        defer sql.deinit();
        try sql.writer.writeAll("select ");
        for (checks, 0..) |check, index| {
            if (index != 0) try sql.writer.writeAll(", ");
            try sql.writer.writeAll("coalesce(sum(case when ");
            try check_constraints.writeViolation(&sql.writer, check);
            try sql.writer.writeAll(" then 1 else 0 end), 0)");
        }
        try self.writeFrom(&sql.writer, table);
        return try self.allocator.dupeSentinel(u8, sql.written(), 0);
    }

    fn writeFrom(self: *CheckContext, writer: *std.Io.Writer, table: []const u8) !void {
        try writer.writeAll(" from ");
        try check_constraints.writeQuotedIdentifier(writer, self.schema);
        try writer.writeByte('.');
        try check_constraints.writeQuotedIdentifier(writer, table);
    }

    fn violated(self: *CheckContext, table: []const u8, check: check_constraints.Check, count: i64) !void {
        var detail: std.Io.Writer.Allocating = .init(self.allocator);
        defer detail.deinit();
        var label_buffer: [24]u8 = undefined;
        try detail.writer.print("table {s}: CHECK constraint {s} fails for {d} row(s)", .{ table, constraintLabel(&label_buffer, table, check), count });
        try self.writeSampleRowids(&detail.writer, table, check);
        try addDiagnosticIssue(self.allocator, self.report, self.issues, .sqlite, "check_constraint", detail.written(), self.store, null, null, null, null);
    }

    /// Up to three rowids of rows that break `check`; none for a WITHOUT
    /// ROWID table, whose `rowid` does not resolve.
    fn writeSampleRowids(self: *CheckContext, writer: *std.Io.Writer, table: []const u8, check: check_constraints.Check) !void {
        const sql = try self.statementSql(table, "select rowid", &.{check}, " order by rowid limit 3");
        defer self.allocator.free(sql);
        var stmt = self.db.prepare(sql) catch |err| {
            if (err == error.OutOfMemory) return err;
            return;
        };
        defer stmt.deinit();
        var first = true;
        while (stmt.step() catch return == .row) {
            try writer.print("{s}{d}", .{ if (first) "; rowids: " else ", ", stmt.columnInt64(0) });
            first = false;
        }
    }

    fn notVerified(self: *CheckContext, table: []const u8, check: ?check_constraints.Check, reason: []const u8) !void {
        self.report.severity_counts.warning += 1;
        if (self.warnings.items.len >= self.report.issue_limit) return;
        var label_buffer: [24]u8 = undefined;
        // SQLite's message can quote a private table's expression.
        const shown_reason = if (startsWithZovaPrefix(table)) "SQLite could not evaluate it" else reason;
        const detail = if (check) |value|
            try std.fmt.allocPrint(self.allocator, "table {s}: CHECK constraint {s} was not verified: {s}", .{ table, constraintLabel(&label_buffer, table, value), shown_reason })
        else
            try std.fmt.allocPrint(self.allocator, "table {s}: CHECK constraints not verified: {s}", .{ table, reason });
        errdefer self.allocator.free(detail);
        const store = if (self.store) |name| try self.allocator.dupe(u8, name) else null;
        errdefer if (store) |name| self.allocator.free(name);
        try self.warnings.append(self.allocator, .{ .store = store, .detail = detail });
    }
};

/// Detail of the `<kind>_epoch_mismatch` warning on a set without the
/// cross-file commit protocol.
pub const wal_epoch_mismatch_detail = "this store's epoch differs from main's binding record; without the cross-file commit protocol a crash can leave a store at a different commit from main; compare the store's data with main's before you use the copy that `zova migrate` writes";

/// A set with a bound store and a member in WAL mode that is not in CWAL
/// mode. Open does not compare a store's epoch with main's on such a set.
fn isPlainWalSet(db: *zova.Database) !bool {
    if (try db.cwalState() != null) return false;
    var members: usize = 0;
    var wal = false;
    var list = try db.prepare("pragma database_list");
    defer list.deinit();
    while (try list.step() == .row) {
        const schema = list.columnText(1);
        if (std.mem.eql(u8, schema, "temp")) continue;
        members += 1;
        if (wal) continue;
        var sql_buffer: [96]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&sql_buffer, "pragma \"{s}\".journal_mode", .{schema}, 0) catch return error.InvalidArgument;
        var mode = try db.prepare(sql);
        defer mode.deinit();
        wal = try mode.step() == .row and std.ascii.eqlIgnoreCase(mode.columnText(0), "wal");
    }
    return members >= 2 and wal;
}

/// Report a CWAL set's state, and a torn or broken set as an issue. Nothing
/// is repaired: a reader cannot, and the set's writer rolls back a torn
/// commit when it opens.
fn validateCommitProtocol(allocator: std.mem.Allocator, db: *zova.Database, report: *DiagnosticReport, issues: *std.ArrayList(DiagnosticIssue)) !void {
    const state = try db.cwalState() orelse return;
    report.commit_protocol = state;
    if (state.broken) {
        try addDiagnosticIssue(allocator, report, issues, .sqlite, "cwal_set_broken", "a cross-file commit failed or died after part of it had published and fenced its members; the next write transaction that needs them recovers them", null, null, null, null, null);
    }
    if (state.torn) {
        try addDiagnosticIssue(allocator, report, issues, .sqlite, "cwal_torn_commit", "a member's commit marker names a cross-file commit that another member it lists has not reached", null, null, null, null, null);
    }
}

/// For salvage of a CWAL set whose open was refused (`CommitSetNeedsRepair`)
/// and that was opened outside the protocol: one issue naming the members
/// that hold the newest commit marker, the members behind it, and members
/// without a marker. It is a `bound_store` issue, a disagreement between
/// the set's members, so salvage still copies what each member holds. Not
/// for a set that has a store without a file: that is why it was refused,
/// and `addLeftOutStoresIssue` says so.
pub fn addRefusedCwalSetIssue(allocator: std.mem.Allocator, db: *zova.Database, report: *DiagnosticReport) !void {
    var detail: std.Io.Writer.Allocating = .init(allocator);
    defer detail.deinit();
    const writer = &detail.writer;
    try writer.writeAll("the CWAL set refused to open because a torn cross-file commit cannot be rolled back safely; each member was read as its file holds it, outside the protocol");
    try writeMemberMarkers(allocator, db, writer);

    var issues: std.ArrayList(DiagnosticIssue) = .fromOwnedSlice(report.issues);
    report.issues = &.{};
    errdefer {
        for (issues.items) |*issue| issue.deinit(allocator);
        issues.deinit(allocator);
    }
    try addDiagnosticIssue(allocator, report, &issues, .bound_store, "cwal_set_needs_repair", detail.written(), null, null, null, null, null);
    report.issues = try issues.toOwnedSlice(allocator);
}

/// `; newest commit marker N: main; behind: vector_store (M); no marker: ...`,
/// and nothing for a set without markers.
fn writeMemberMarkers(allocator: std.mem.Allocator, db: *zova.Database, writer: *std.Io.Writer) !void {
    // Every attached member of the set, in attach order: main, then each
    // bound store.
    var schema_names: std.ArrayList([]u8) = .empty;
    defer {
        for (schema_names.items) |name| allocator.free(name);
        schema_names.deinit(allocator);
    }
    {
        var list = try db.prepare("select name from pragma_database_list where name <> 'temp' order by seq");
        defer list.deinit();
        while (try list.step() == .row) {
            const name = try allocator.dupe(u8, list.columnText(0));
            schema_names.append(allocator, name) catch |err| {
                allocator.free(name);
                return err;
            };
        }
    }
    const schemas = schema_names.items;
    const markers = try allocator.alloc(?i64, schemas.len);
    defer allocator.free(markers);
    @memset(markers, null);
    var newest: ?i64 = null;
    for (schemas, markers) |schema, *marker| {
        marker.* = try memberMarkerTxn(allocator, db, schema);
        if (marker.*) |txn| newest = @max(newest orelse txn, txn);
    }

    const txn = newest orelse return;
    try writer.print("; newest commit marker {d}:", .{txn});
    for (schemas, markers) |schema, marker| {
        if (marker == txn) try writer.print(" {s}", .{schema});
    }
    var behind = false;
    for (schemas, markers) |schema, marker| {
        const member_txn = marker orelse continue;
        if (member_txn == txn) continue;
        try writer.writeAll(if (behind) ", " else "; behind:");
        try writer.print(" {s} ({d})", .{ schema, member_txn });
        behind = true;
    }
    var unmarked = false;
    for (schemas, markers) |schema, marker| {
        if (marker != null) continue;
        try writer.writeAll(if (unmarked) ", " else "; no marker:");
        try writer.print(" {s}", .{schema});
        unmarked = true;
    }
}

/// The stores that main lists and `db`, opened for salvage, left out because
/// another database's bind took them (#716) or they have no file (#630).
pub fn leftOutStores(db: *zova.Database) !usize {
    var stores = try db.listStoresWithoutEpochs(std.heap.c_allocator);
    defer stores.deinit(std.heap.c_allocator);
    var stmt = db.prepare("select count(*) from main._zova_bound_stores") catch return 0;
    defer stmt.deinit();
    _ = try stmt.step();
    return @as(usize, @intCast(stmt.columnInt64(0))) - stores.items.len;
}

/// One `bound_store` issue per such store: salvage copies nothing of it.
pub fn addLeftOutStoresIssue(allocator: std.mem.Allocator, db: *zova.Database, report: *DiagnosticReport) !void {
    if (try leftOutStores(db) == 0) return;
    var stores = try db.listStoresWithoutEpochs(allocator);
    defer stores.deinit(allocator);
    var issues: std.ArrayList(DiagnosticIssue) = .fromOwnedSlice(report.issues);
    report.issues = &.{};
    errdefer {
        for (issues.items) |*issue| issue.deinit(allocator);
        issues.deinit(allocator);
    }
    var stmt = try db.prepare("select slot, role, name, path from main._zova_bound_stores order by slot");
    defer stmt.deinit();
    rows: while (try stmt.step() == .row) {
        for (stores.items) |store| if (store.slot == stmt.columnInt64(0)) continue :rows;
        const missing = isMissingFile(stmt.columnText(3));
        var markers: std.Io.Writer.Allocating = .init(allocator);
        defer markers.deinit();
        if (missing) try writeMemberMarkers(allocator, db, &markers.writer);
        const detail = try if (missing)
            std.fmt.allocPrint(allocator, "the {s} \"{s}\" has no file{s} at its recorded path {s}; it was left out, and nothing it held was copied; the other files may disagree about the last commit that wrote more than one file{s}", .{ stmt.columnText(1), stmt.columnText(2), if (isUnknownFile(stmt.columnText(3))) " that the system gives access to" else "", stmt.columnText(3), markers.written() })
        else
            std.fmt.allocPrint(allocator, "the {s} \"{s}\" at {s} is bound to another database, or is a copy from before it was last bound; it was left out, and nothing it holds was copied", .{ stmt.columnText(1), stmt.columnText(2), stmt.columnText(3) });
        defer allocator.free(detail);
        try addDiagnosticIssue(allocator, report, &issues, .bound_store, if (missing) "store_missing" else "store_of_another_database", detail, null, null, null, null, null);
    }
    report.issues = try issues.toOwnedSlice(allocator);
}

/// One `bound_store` issue per store that main's WAL no longer lists because
/// of an unbind that may never have finished: salvage copies nothing of it
/// (#930).
pub fn addUnfinishedUnbindsIssue(allocator: std.mem.Allocator, db: *zova.Database, report: *DiagnosticReport) !void {
    var stores = try db.listUnfinishedUnbinds(allocator);
    defer stores.deinit(allocator);
    if (stores.items.len == 0) return;
    var issues: std.ArrayList(DiagnosticIssue) = .fromOwnedSlice(report.issues);
    report.issues = &.{};
    errdefer {
        for (issues.items) |*issue| issue.deinit(allocator);
        issues.deinit(allocator);
    }
    for (stores.items) |store| {
        const detail = try std.fmt.allocPrint(allocator, "the {s} \"{s}\" at {s} was left out, and nothing it holds was copied: main's file lists it, and a commit that did not reach every file may have unbound it; to keep it, first accept its file with `zova relocate-stores <main.zova> {t}-store:{s}=<present path>`, which takes an unfinished unbind back, then open the database or salvage it again", .{ store.kind.role(), store.name, store.path, store.kind, store.name });
        defer allocator.free(detail);
        try addDiagnosticIssue(allocator, report, &issues, .bound_store, "store_unbind_unfinished", detail, null, null, null, null, null);
    }
    report.issues = try issues.toOwnedSlice(allocator);
}

/// One `bound_store` issue per store in `slots`, which failed the check of its
/// whole file though salvage copies it (`salvageQuickCheck`, #466).
pub fn addDamagedStoresIssue(allocator: std.mem.Allocator, db: *zova.Database, slots: StoreSlots, report: *DiagnosticReport) !void {
    if (slots.count() == 0) return;
    var stores = try db.listStoresWithoutEpochs(allocator);
    defer stores.deinit(allocator);
    var issues: std.ArrayList(DiagnosticIssue) = .fromOwnedSlice(report.issues);
    report.issues = &.{};
    errdefer {
        for (issues.items) |*issue| issue.deinit(allocator);
        issues.deinit(allocator);
    }
    for (stores.items) |store| {
        if (!slots.isSet(@intCast(store.slot))) continue;
        const detail = try std.fmt.allocPrint(allocator, "the check of the whole file {s} ({s} \"{s}\") failed: its table _zova_meta is damaged; no other damage was found, but old data that a disk error brought back can look sound, so what is copied from this store may be incomplete or old", .{ store.path, store.kind.role(), store.name });
        defer allocator.free(detail);
        try addDiagnosticIssue(allocator, report, &issues, .bound_store, "store_file_check_failed", detail, null, null, null, null, null);
    }
    report.issues = try issues.toOwnedSlice(allocator);
}

/// Salvage of a set with prepared transactions outstanding (#407): the
/// salvage output carries none of them, and only the installation they were
/// prepared on can resolve them.
pub fn addPreparedTransactionsIssue(allocator: std.mem.Allocator, prepared: []const DatabaseSummary.PreparedEntry, count: usize, store_missing: bool, report: *DiagnosticReport) !void {
    if (count == 0) return;
    var detail: std.Io.Writer.Allocating = .init(allocator);
    defer detail.deinit();
    const writer = &detail.writer;
    // Without a store's file the set does not open, so only the call that
    // removes the store can resolve them.
    const advice = if (store_missing)
        "if their changes are needed, put the missing store file back and resolve them, or, if it is lost, name them to `zova drop-lost-stores`, which removes the store and keeps what they wrote elsewhere"
    else
        "resolve them on the installation they were prepared on";
    try writer.print("{d} prepared transaction(s) are outstanding and are not carried into the salvage output; {s}:", .{ count, advice });
    for (prepared) |entry| {
        const id = std.fmt.bytesToHex(entry.xid, .lower);
        try writer.print(" {s} ({s})", .{ &id, if (entry.installed) "this installation" else "another installation" });
    }

    var issues: std.ArrayList(DiagnosticIssue) = .fromOwnedSlice(report.issues);
    report.issues = &.{};
    errdefer {
        for (issues.items) |*issue| issue.deinit(allocator);
        issues.deinit(allocator);
    }
    try addDiagnosticIssue(allocator, report, &issues, .bound_store, "prepared_transactions_outstanding", detail.written(), null, null, null, null, null);
    report.issues = try issues.toOwnedSlice(allocator);
}

/// The trigram documents that salvage left out (#708), so that the
/// application can put their text again. At most `issue_limit` names.
pub fn addLeftOutDocumentsIssue(allocator: std.mem.Allocator, source: *zova.Database, destination: *zova.Database, count: u64, report: *DiagnosticReport) !void {
    var detail: std.Io.Writer.Allocating = .init(allocator);
    defer detail.deinit();
    const writer = &detail.writer;
    try writer.print("{d} trigram document(s) are left out, because they are incomplete or malformed; put their text again:", .{count});

    var documents = try source.prepare("select index_name, document_id from _zova_ext_trgm_documents order by index_name, document_id");
    defer documents.deinit();
    var copied = try destination.prepare("select 1 from _zova_ext_trgm_documents where index_name = ? and document_id = ?");
    defer copied.deinit();
    var named: usize = 0;
    while (named < report.issue_limit and try documents.step() == .row) {
        const index_name = documents.columnText(0);
        const document_id = documents.columnText(1);
        if (!std.unicode.utf8ValidateSlice(index_name) or !std.unicode.utf8ValidateSlice(document_id)) continue;
        try copied.reset();
        try copied.bindText(1, index_name);
        try copied.bindText(2, document_id);
        if (try copied.step() == .row) continue;
        try writer.print(" {s} (index {s})", .{ document_id, index_name });
        named += 1;
    }
    if (named < count) try writer.print(" and {d} more", .{count - named});

    var issues: std.ArrayList(DiagnosticIssue) = .fromOwnedSlice(report.issues);
    report.issues = &.{};
    errdefer {
        for (issues.items) |*issue| issue.deinit(allocator);
        issues.deinit(allocator);
    }
    try addDiagnosticIssue(allocator, report, &issues, .extension, "trgm_documents_left_out", detail.written(), null, null, null, null, null);
    report.issues = try issues.toOwnedSlice(allocator);
}

/// Row 0 of a member's `_zova_cwal_marker`, or null without one.
fn memberMarkerTxn(allocator: std.mem.Allocator, db: *zova.Database, schema: []const u8) !?i64 {
    const sql = try std.fmt.allocPrintSentinel(allocator, "select txn from {s}._zova_cwal_marker where k = 0", .{schema}, 0);
    defer allocator.free(sql);
    var stmt = db.prepare(sql) catch return null;
    defer stmt.deinit();
    return switch (try stmt.step()) {
        .row => stmt.columnInt64(0),
        .done => null,
    };
}

/// Add the object storage sizes of one place to `report.stats`. A total
/// outside 0..2^63-1, from a negative size a damaged row holds, is an issue
/// and is not added.
fn collectObjectStorageStats(allocator: std.mem.Allocator, db: *zova.Database, place: *const ObjectPlace, report: *DiagnosticReport, issues: *std.ArrayList(DiagnosticIssue)) !void {
    const prefix = place.prefix();
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select
        \\  coalesce((select sum(size_bytes) from {s}_zova_objects), 0),
        \\  coalesce((select sum(size_bytes) from {s}_zova_chunks), 0),
        \\  coalesce((select sum(c.size_bytes) from {s}_zova_chunks c
        \\    where exists (select 1 from {s}_zova_object_chunks oc where oc.chunk_hash = c.chunk_hash)), 0),
        \\  coalesce((select count(*) from {s}_zova_object_chunks oc
        \\    join {s}_zova_objects o on o.object_id = oc.object_id where o.chunker = 'fastcdc-v1'), 0),
        \\  coalesce((select count(*) from {s}_zova_object_chunks oc
        \\    join {s}_zova_objects o on o.object_id = oc.object_id where o.chunker = 'fixed-1m-v1'), 0),
        \\  coalesce((select count(distinct oc.chunk_hash) from {s}_zova_object_chunks oc
        \\    join {s}_zova_objects o on o.object_id = oc.object_id where o.chunker = 'fastcdc-v1'), 0),
        \\  coalesce((select count(distinct oc.chunk_hash) from {s}_zova_object_chunks oc
        \\    join {s}_zova_objects o on o.object_id = oc.object_id where o.chunker = 'fixed-1m-v1'), 0)
    , .{ prefix, prefix, prefix, prefix, prefix, prefix, prefix, prefix, prefix, prefix, prefix, prefix }, 0);
    defer allocator.free(sql);

    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    if ((try stmt.step()) != .row) return error.CheckFailed;

    const totals = [_]*u64{
        &report.stats.object_logical_bytes,
        &report.stats.object_physical_chunk_bytes,
        &report.stats.object_referenced_chunk_bytes,
        &report.stats.fastcdc_manifest_rows,
        &report.stats.fixed_1m_manifest_rows,
        &report.stats.fastcdc_chunk_rows,
        &report.stats.fixed_1m_chunk_rows,
    };
    var out_of_range = false;
    for (totals, 0..) |total, column| {
        const value = std.math.cast(u64, stmt.columnInt64(@intCast(column))) orelse {
            out_of_range = true;
            continue;
        };
        total.* +|= value;
    }
    if (out_of_range) {
        try addDiagnosticIssue(allocator, report, issues, .object, "object_size_out_of_range", "the recorded sizes of objects or chunks add up to a negative total, so a row holds a negative size; the object storage totals leave it out", place.name(), null, null, null, null);
    }
}

fn validateExtensions(allocator: std.mem.Allocator, db: *zova.Database, report: *DiagnosticReport, issues: *std.ArrayList(DiagnosticIssue)) !void {
    var extensions = db.listExtensions(allocator) catch |err| {
        try addDiagnosticIssue(allocator, report, issues, .extension, "extension_registry_unreadable", @errorName(err), null, null, null, null, null);
        return;
    };
    defer extensions.deinit(allocator);

    report.stats.extensions = extensions.items.len;
    const unknown_storage = db.unknownExtensionStorage(allocator) catch |err| {
        try addDiagnosticIssue(allocator, report, issues, .extension, "extension_storage_unreadable", @errorName(err), null, null, null, null, null);
        return;
    };
    if (unknown_storage) |name| {
        defer allocator.free(name);
        try addDiagnosticIssue(allocator, report, issues, .extension, "unknown_extension_storage", name, null, null, null, null, null);
    }
    for (extensions.items) |item| {
        db.registerExtensionSqlForDiagnostics(item.name) catch |err| {
            var detail_buffer: [256]u8 = undefined;
            const detail = std.fmt.bufPrint(&detail_buffer, "{s}: {s}", .{ item.name, @errorName(err) }) catch @errorName(err);
            try addDiagnosticIssue(allocator, report, issues, .extension, extensionDiagnosticIssueKind(item.name, err), detail, null, null, null, null, null);
            continue;
        };
        db.checkExtension(item.name) catch |err| {
            var detail_buffer: [256]u8 = undefined;
            const detail = std.fmt.bufPrint(&detail_buffer, "{s}: {s}", .{ item.name, @errorName(err) }) catch @errorName(err);
            try addDiagnosticIssue(allocator, report, issues, .extension, extensionDiagnosticIssueKind(item.name, err), detail, null, null, null, null, null);
        };
    }
}

fn extensionDiagnosticIssueKind(name: []const u8, err: anyerror) []const u8 {
    if (err == error.ExtensionUnavailable) return "extension_unavailable";
    if (err == error.ExtensionIncompatible) return "extension_incompatible";
    if (err == error.ExtensionUntrusted) return "extension_untrusted";
    if (err == error.ExtensionLoadFailed) return "extension_load_failed";
    if (std.mem.eql(u8, name, "trgm")) return "trgm_check_failed";
    return "extension_check_failed";
}

/// One issue per bound store whose own epoch is malformed: `check` without
/// `--deep` (#466). It reads that value of each store and nothing else, so
/// it names every such store.
pub fn runStoreEpochDiagnostics(allocator: std.mem.Allocator, db: *zova.Database) !DiagnosticReport {
    var issues: std.ArrayList(DiagnosticIssue) = .empty;
    errdefer {
        for (issues.items) |*issue| issue.deinit(allocator);
        issues.deinit(allocator);
    }
    var report = DiagnosticReport{ .issue_limit = zova.max_bound_store_slot };
    var stores = try db.listStoresWithoutEpochs(allocator);
    defer stores.deinit(allocator);
    for (stores.items) |*store| {
        const schema = store.schema();
        switch (store.kind) {
            inline else => |kind| _ = try validateStoreEpoch(allocator, &db.sqlite_db, schema.sqliteName(), store.name, &report, &issues, @tagName(kind)),
        }
    }
    report.issues = try issues.toOwnedSlice(allocator);
    return report;
}

/// The epoch of the store attached to `db` as `schema`, or null after adding
/// the issue that says what is wrong with it.
fn validateStoreEpoch(
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    schema: []const u8,
    store_name: []const u8,
    report: *DiagnosticReport,
    issues: *std.ArrayList(DiagnosticIssue),
    comptime kind: []const u8,
) !?u64 {
    const text = (try requiredBoundStoreMetaValueAlloc(allocator, db, schema, store_name, report, issues, kind ++ "_epoch", "missing_" ++ kind ++ "_epoch", "BoundStoreInvalid", kind ++ "_epoch_unreadable")) orelse return null;
    defer allocator.free(text);
    // Zova reads a store whose epoch is at the limit or above, but refuses
    // every write to it.
    const epoch = std.fmt.parseInt(u64, text, 10) catch std.math.maxInt(u64);
    if (epoch < std.math.maxInt(i64)) return epoch;
    try addDiagnosticIssue(allocator, report, issues, .bound_store, kind ++ "_epoch_invalid", "BoundStoreInvalid", store_name, null, null, null, null);
    return null;
}

fn validateBoundStores(allocator: std.mem.Allocator, db: *zova.Database, report: *DiagnosticReport, issues: *std.ArrayList(DiagnosticIssue)) !void {
    // Under CWAL a store's own counter is its epoch and main keeps no copy
    // (#310), so only a plain set compares the two. Open accepts an epoch
    // mismatch on a plain WAL set, so check reports it as a warning there.
    const cwal = usesCwal(db);
    const plain_wal = try isPlainWalSet(db);
    var stores = try db.listStoresWithoutEpochs(allocator);
    defer stores.deinit(allocator);
    for (stores.items) |*store| {
        const warning: *bool = switch (store.kind) {
            .object => &report.epoch_mismatch_warnings.object,
            .vector => &report.epoch_mismatch_warnings.vector,
            .graph => &report.epoch_mismatch_warnings.graph,
        };
        switch (store.kind) {
            inline else => |kind| try validateOneBoundStore(
                allocator,
                report,
                issues,
                store.path,
                store.name,
                @tagName(kind),
                store.store_id,
                store.bound_set_id,
                if (cwal) null else store.epoch,
                if (plain_wal) warning else null,
            ),
        }
    }
}

fn validateOneBoundStore(
    allocator: std.mem.Allocator,
    report: *DiagnosticReport,
    issues: *std.ArrayList(DiagnosticIssue),
    path: []const u8,
    store_name: []const u8,
    comptime kind: []const u8,
    expected_store_id: []const u8,
    expected_bound_set_id: []const u8,
    /// Main's binding-row epoch; null on a CWAL set, which does not compare.
    expected_epoch: ?u64,
    /// Set instead of adding an issue when the epochs differ, on a plain WAL set.
    epoch_mismatch_warning: ?*bool,
) !void {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    // A store of a replication-enabled set reads through the CWAL VFS (#359).
    var store = zova.openSqliteReadOnly(path_z) catch |err| {
        @field(report, "missing_" ++ kind ++ "_store") = true;
        try addDiagnosticIssue(allocator, report, issues, .bound_store, "missing_or_unreadable_store", @errorName(err), store_name, null, null, null, null);
        return;
    };
    defer store.deinit();

    const magic = (try requiredBoundStoreMetaValueAlloc(allocator, &store, "main", store_name, report, issues, "magic", "missing_store_magic", "NotZovaDatabase", "store_magic_unreadable")) orelse return;
    defer allocator.free(magic);
    if (!std.mem.eql(u8, magic, "zova")) {
        try addDiagnosticIssue(allocator, report, issues, .bound_store, "store_magic_mismatch", "NotZovaDatabase", store_name, null, null, null, null);
        return;
    }

    const format_version = (try requiredBoundStoreMetaValueAlloc(allocator, &store, "main", store_name, report, issues, "format_version", "missing_store_format_version", "UnsupportedZovaVersion", "store_format_version_unreadable")) orelse return;
    defer allocator.free(format_version);
    if (!std.mem.eql(u8, format_version, zova.version.format_version)) {
        try addDiagnosticIssue(allocator, report, issues, .bound_store, "store_format_version_mismatch", "UnsupportedZovaVersion", store_name, null, null, null, null);
        return;
    }

    const role = (try requiredBoundStoreMetaValueAlloc(allocator, &store, "main", store_name, report, issues, "store_role", "missing_store_role", "BoundStoreInvalid", "store_role_unreadable")) orelse return;
    defer allocator.free(role);
    if (!std.mem.eql(u8, role, kind ++ "_store")) {
        try addDiagnosticIssue(allocator, report, issues, .bound_store, "store_role_mismatch", "BoundStoreInvalid", store_name, null, null, null, null);
        return;
    }

    const store_id = (try requiredBoundStoreMetaValueAlloc(allocator, &store, "main", store_name, report, issues, "store_id", "missing_store_id", "BoundStoreInvalid", "store_id_unreadable")) orelse return;
    defer allocator.free(store_id);
    if (!std.mem.eql(u8, store_id, expected_store_id)) {
        try addDiagnosticIssue(allocator, report, issues, .bound_store, "store_id_mismatch", "BoundStoreInvalid", store_name, null, null, null, null);
        return;
    }

    const bound_set_id = (try requiredBoundStoreMetaValueAlloc(allocator, &store, "main", store_name, report, issues, "bound_set_id", "missing_bound_set_id", "BoundStoreInvalid", "bound_set_id_unreadable")) orelse return;
    defer allocator.free(bound_set_id);
    if (!std.mem.eql(u8, bound_set_id, expected_bound_set_id)) {
        try addDiagnosticIssue(allocator, report, issues, .bound_store, "bound_set_id_mismatch", "BoundStoreInvalid", store_name, null, null, null, null);
        return;
    }

    const epoch = (try validateStoreEpoch(allocator, &store, "main", store_name, report, issues, kind)) orelse return;
    if (epoch != expected_epoch orelse return) {
        if (epoch_mismatch_warning) |warning| {
            warning.* = true;
            report.severity_counts.warning += 1;
            return;
        }
        try addDiagnosticIssue(allocator, report, issues, .bound_store, kind ++ "_epoch_mismatch", "BoundStoreInvalid", store_name, null, null, null, null);
    }
}

fn requiredBoundStoreMetaValueAlloc(
    allocator: std.mem.Allocator,
    store: *sqlite.Database,
    schema: []const u8,
    store_name: []const u8,
    report: *DiagnosticReport,
    issues: *std.ArrayList(DiagnosticIssue),
    key: []const u8,
    missing_kind: []const u8,
    missing_detail: []const u8,
    unreadable_kind: []const u8,
) !?[]u8 {
    const value = sqliteMetaValueAlloc(allocator, store, schema, key) catch |err| {
        try addDiagnosticIssue(allocator, report, issues, .bound_store, unreadable_kind, @errorName(err), store_name, null, null, null, null);
        return null;
    };
    if (value) |actual| return actual;

    try addDiagnosticIssue(allocator, report, issues, .bound_store, missing_kind, missing_detail, store_name, null, null, null, null);
    return null;
}

pub fn diagnosticErrorReport(
    allocator: std.mem.Allocator,
    issue_limit: usize,
    area: DiagnosticIssueArea,
    kind: []const u8,
    detail: []const u8,
) !DiagnosticReport {
    var issues: std.ArrayList(DiagnosticIssue) = .empty;
    errdefer {
        for (issues.items) |*issue| issue.deinit(allocator);
        issues.deinit(allocator);
    }

    var report = DiagnosticReport{ .issue_limit = issue_limit };
    try addDiagnosticIssue(allocator, &report, &issues, area, kind, detail, null, null, null, null, null);
    report.issues = try issues.toOwnedSlice(allocator);
    return report;
}

fn validateObjects(allocator: std.mem.Allocator, db: *zova.Database, place: *const ObjectPlace, report: *DiagnosticReport, issues: *std.ArrayList(DiagnosticIssue)) !void {
    const prefix = place.prefix();
    const store = place.name();
    const view = place.view;
    const sql = try std.fmt.allocPrintSentinel(allocator, "select object_id from {s}_zova_objects order by hex(object_id)", .{prefix}, 0);
    defer allocator.free(sql);
    const chunk_sql = try std.fmt.allocPrintSentinel(
        allocator,
        "select size_bytes from {s}_zova_chunks where chunk_hash = ?",
        .{prefix},
        0,
    );
    defer allocator.free(chunk_sql);

    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    var chunk_stmt = try db.prepare(chunk_sql);
    defer chunk_stmt.deinit();

    while ((try stmt.step()) == .row) {
        const raw_id = stmt.columnBlob(0);
        if (raw_id.len != @sizeOf(zova.ObjectId)) {
            try addDiagnosticIssue(allocator, report, issues, .object, "object_id_shape", "ObjectCorrupt", store, raw_id, null, null, null);
            continue;
        }
        var id: zova.ObjectId = undefined;
        @memcpy(&id, raw_id);
        report.stats.objects += 1;

        var manifest = view.objectManifest(allocator, id) catch |err| {
            try addMissingManifestChunkIssues(allocator, db, place, report, issues, id);
            try addDiagnosticIssue(allocator, report, issues, .object, "object_manifest", @errorName(err), store, id[0..], null, null, null);
            continue;
        };
        defer manifest.deinit(allocator);
        for (manifest.chunks) |chunk| {
            report.stats.chunks += 1;
            try chunk_stmt.bindBlob(1, &chunk.hash);
            const chunk_error: ?[]const u8 = switch (try chunk_stmt.step()) {
                .done => "ObjectChunkNotFound",
                .row => blk: {
                    const stored_size = chunk_stmt.columnInt64(0);
                    if (stored_size <= 0 or @as(u64, @intCast(stored_size)) != chunk.size_bytes) {
                        break :blk "ObjectCorrupt";
                    }
                    // A range read of exactly this chunk decodes the stored
                    // bytes and checks them against the chunk hash.
                    const plain = try allocator.alloc(u8, @intCast(stored_size));
                    defer allocator.free(plain);
                    const read = view.readObjectRange(id, chunk.offset, plain) catch |err| switch (err) {
                        error.ObjectCorrupt => break :blk "ObjectCorrupt",
                        else => return err,
                    };
                    if (read != plain.len) break :blk "ObjectCorrupt";
                    break :blk null;
                },
            };
            try chunk_stmt.reset();
            try chunk_stmt.clearBindings();
            if (chunk_error) |detail| {
                try addDiagnosticIssue(allocator, report, issues, .chunk, "chunk_integrity", detail, store, id[0..], chunk.hash[0..], null, null);
            }
        }

        var object = view.getObject(allocator, id) catch |err| {
            try addDiagnosticIssue(allocator, report, issues, .object, "object_integrity", @errorName(err), store, id[0..], null, null, null);
            continue;
        };
        object.deinit(allocator);
    }
}

fn addMissingManifestChunkIssues(
    allocator: std.mem.Allocator,
    db: *zova.Database,
    place: *const ObjectPlace,
    report: *DiagnosticReport,
    issues: *std.ArrayList(DiagnosticIssue),
    object_id: zova.ObjectId,
) !void {
    const prefix = place.prefix();
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select oc.chunk_hash
        \\from {s}_zova_object_chunks oc
        \\left join {s}_zova_chunks c on c.chunk_hash = oc.chunk_hash
        \\where oc.object_id = ?
        \\  and c.chunk_hash is null
        \\order by oc.chunk_index asc
    , .{ prefix, prefix }, 0);
    defer allocator.free(sql);

    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindBlob(1, &object_id);

    while ((try stmt.step()) == .row) {
        const raw_hash = stmt.columnBlob(0);
        const kind: []const u8 = if (raw_hash.len == @sizeOf(zova.ObjectChunkId)) "missing_chunk" else "missing_chunk_id_shape";
        const detail: []const u8 = if (raw_hash.len == @sizeOf(zova.ObjectChunkId)) "ObjectChunkNotFound" else "ObjectCorrupt";
        try addDiagnosticIssue(allocator, report, issues, .chunk, kind, detail, place.name(), object_id[0..], raw_hash, null, null);
    }
}

fn validateLooseChunks(allocator: std.mem.Allocator, db: *zova.Database, place: *const ObjectPlace, report: *DiagnosticReport, issues: *std.ArrayList(DiagnosticIssue)) !void {
    const prefix = place.prefix();
    const store = place.name();
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select c.chunk_hash
        \\from {s}_zova_chunks c
        \\where not exists (
        \\  select 1 from {s}_zova_object_chunks oc where oc.chunk_hash = c.chunk_hash
        \\)
        \\order by hex(c.chunk_hash)
    , .{ prefix, prefix }, 0);
    defer allocator.free(sql);

    var stmt = try db.prepare(sql);
    defer stmt.deinit();

    while ((try stmt.step()) == .row) {
        const raw_hash = stmt.columnBlob(0);
        if (raw_hash.len != @sizeOf(zova.ObjectChunkId)) {
            try addDiagnosticIssue(allocator, report, issues, .chunk, "loose_chunk_id_shape", "ObjectCorrupt", store, null, raw_hash, null, null);
            continue;
        }
        var hash: zova.ObjectChunkId = undefined;
        @memcpy(&hash, raw_hash);
        report.stats.loose_chunks += 1;

        var chunk = place.view.getObjectChunk(allocator, hash) catch |err| {
            try addDiagnosticIssue(allocator, report, issues, .chunk, "loose_chunk_integrity", @errorName(err), store, null, hash[0..], null, null);
            continue;
        };
        chunk.deinit(allocator);
    }
}

fn validateVectors(allocator: std.mem.Allocator, db: *zova.Database, place: *const VectorPlace, report: *DiagnosticReport, issues: *std.ArrayList(DiagnosticIssue)) !void {
    const prefix = place.prefix();
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select c.name, v.vector_id
        \\from {s}_zova_vectors v
        \\join {s}_zova_vector_collections c on c.collection_key = v.collection_key
        \\order by c.name, v.vector_id
    , .{ prefix, prefix }, 0);
    defer allocator.free(sql);

    var stmt = try db.prepare(sql);
    defer stmt.deinit();

    while ((try stmt.step()) == .row) {
        const collection_name = stmt.columnText(0);
        const vector_id = stmt.columnText(1);
        report.stats.vectors += 1;
        var vector = place.view.getVector(allocator, collection_name, vector_id) catch |err| {
            try addDiagnosticIssue(allocator, report, issues, .vector, "vector_integrity", @errorName(err), place.name(), null, null, collection_name, vector_id);
            continue;
        };
        vector.deinit(allocator);
    }
}

/// Graph targets name no store, so an object, chunk or vector target counts
/// as present when any place of its kind holds it.
fn validateGraphs(
    allocator: std.mem.Allocator,
    db: *zova.Database,
    place: *const GraphPlace,
    object_places: []const ObjectPlace,
    vector_places: []const VectorPlace,
    report: *DiagnosticReport,
    issues: *std.ArrayList(DiagnosticIssue),
) !void {
    const prefix = place.prefix();
    const store = place.name();
    const graphs_sql = try std.fmt.allocPrintSentinel(allocator, "select name from {s}_zova_graphs order by name", .{prefix}, 0);
    defer allocator.free(graphs_sql);
    var graphs = try db.prepare(graphs_sql);
    defer graphs.deinit();
    while ((try graphs.step()) == .row) {
        const graph_name = graphs.columnText(0);
        report.stats.graphs += 1;
        if (!isValidGraphAsciiName(graph_name, 128)) {
            try addGraphDiagnosticIssue(allocator, report, issues, "graph_name_invalid", @errorName(error.GraphInvalid), store, graph_name, null, null);
        }
    }

    const nodes_sql = try std.fmt.allocPrintSentinel(allocator,
        \\select g.name, n.node_id, n.kind, n.target_type, n.target_namespace, n.target_ref
        \\from {s}_zova_graph_nodes n
        \\join {s}_zova_graphs g on g.graph_key = n.graph_key
        \\order by g.name, n.node_id
    , .{ prefix, prefix }, 0);
    defer allocator.free(nodes_sql);
    var nodes = try db.prepare(nodes_sql);
    defer nodes.deinit();
    while ((try nodes.step()) == .row) {
        const graph_name = nodes.columnText(0);
        const node_id = nodes.columnText(1);
        const kind = nodes.columnText(2);
        const target_type = nodes.columnText(3);
        report.stats.graph_nodes += 1;

        if (!isValidGraphAsciiName(graph_name, 128)) {
            try addGraphDiagnosticIssue(allocator, report, issues, "node_graph_name_invalid", @errorName(error.GraphInvalid), store, graph_name, node_id, null);
        }
        if (!isValidGraphNodeId(node_id)) {
            try addGraphDiagnosticIssue(allocator, report, issues, "node_id_invalid", @errorName(error.GraphInvalid), store, graph_name, node_id, null);
        }
        if (!isValidGraphAsciiName(kind, 128)) {
            try addGraphDiagnosticIssue(allocator, report, issues, "node_kind_invalid", @errorName(error.GraphInvalid), store, graph_name, node_id, null);
        }
        if (!isValidGraphTargetTypeText(target_type)) {
            try addGraphDiagnosticIssue(allocator, report, issues, "node_target_type_invalid", @errorName(error.GraphInvalid), store, graph_name, node_id, null);
        }
        if (nodes.columnType(4) != .null and !isValidGraphOptionalText(nodes.columnText(4))) {
            try addGraphDiagnosticIssue(allocator, report, issues, "node_target_namespace_invalid", @errorName(error.GraphInvalid), store, graph_name, node_id, null);
        }
        if (nodes.columnType(5) != .null and !isValidGraphOptionalText(nodes.columnText(5))) {
            try addGraphDiagnosticIssue(allocator, report, issues, "node_target_ref_invalid", @errorName(error.GraphInvalid), store, graph_name, node_id, null);
        }
        if (graphTargetTypeFromText(target_type)) |target_type_value| {
            try validateGraphTargetReference(
                allocator,
                store,
                object_places,
                vector_places,
                report,
                issues,
                graph_name,
                node_id,
                target_type_value,
                if (nodes.columnType(4) == .null) null else nodes.columnText(4),
                if (nodes.columnType(5) == .null) null else nodes.columnText(5),
            );
        }
    }

    const edges_sql = try std.fmt.allocPrintSentinel(allocator,
        \\select g.name, from_node.node_id, et.name, to_node.node_id,
        \\  from_node.node_id is null,
        \\  to_node.node_id is null,
        \\  et.edge_type_key is null,
        \\  typeof(e.payload) != 'blob'
        \\from {s}_zova_graph_edges e
        \\join {s}_zova_graphs g on g.graph_key = e.graph_key
        \\left join {s}_zova_graph_edge_types et on et.graph_key=e.graph_key and et.edge_type_key=e.edge_type_key
        \\left join {s}_zova_graph_nodes from_node
        \\  on from_node.graph_key = e.graph_key and from_node.node_key = e.from_node_key
        \\left join {s}_zova_graph_nodes to_node
        \\  on to_node.graph_key = e.graph_key and to_node.node_key = e.to_node_key
        \\order by g.name, from_node.node_id, et.name, to_node.node_id
    , .{ prefix, prefix, prefix, prefix, prefix }, 0);
    defer allocator.free(edges_sql);
    var edges = try db.prepare(edges_sql);
    defer edges.deinit();
    while ((try edges.step()) == .row) {
        const graph_name = edges.columnText(0);
        const from_node_id = edges.columnText(1);
        const missing_type = edges.columnInt64(6) != 0;
        const edge_type = if (missing_type) "" else edges.columnText(2);
        const to_node_id = edges.columnText(3);
        const missing_from = edges.columnInt64(4) != 0;
        const missing_to = edges.columnInt64(5) != 0;
        const invalid_payload = edges.columnInt64(7) != 0;
        report.stats.graph_edges += 1;

        if (!isValidGraphAsciiName(graph_name, 128)) {
            try addGraphDiagnosticIssue(allocator, report, issues, "edge_graph_name_invalid", @errorName(error.GraphInvalid), store, graph_name, from_node_id, edge_type);
        }
        if (!isValidGraphNodeId(from_node_id)) {
            try addGraphDiagnosticIssue(allocator, report, issues, "edge_from_node_invalid", @errorName(error.GraphInvalid), store, graph_name, from_node_id, edge_type);
        }
        if (!isValidGraphNodeId(to_node_id)) {
            try addGraphDiagnosticIssue(allocator, report, issues, "edge_to_node_invalid", @errorName(error.GraphInvalid), store, graph_name, to_node_id, edge_type);
        }
        if (missing_type) {
            try addGraphDiagnosticIssue(allocator, report, issues, "missing_edge_type", @errorName(error.GraphInvalid), store, graph_name, from_node_id, null);
        } else if (!isValidGraphAsciiName(edge_type, 128)) {
            try addGraphDiagnosticIssue(allocator, report, issues, "edge_type_invalid", @errorName(error.GraphInvalid), store, graph_name, from_node_id, edge_type);
        }
        if (missing_from) {
            try addGraphDiagnosticIssue(allocator, report, issues, "missing_edge_from_node", @errorName(error.GraphNodeNotFound), store, graph_name, from_node_id, edge_type);
        }
        if (missing_to) {
            try addGraphDiagnosticIssue(allocator, report, issues, "missing_edge_to_node", @errorName(error.GraphNodeNotFound), store, graph_name, to_node_id, edge_type);
        }
        if (invalid_payload) {
            try addGraphDiagnosticIssue(allocator, report, issues, "edge_payload_invalid", @errorName(error.GraphInvalid), store, graph_name, from_node_id, edge_type);
        }
    }
}

pub fn isValidGraphAsciiName(name: []const u8, max_len: usize) bool {
    if (name.len == 0 or name.len > max_len) return false;
    if (startsWithZovaPrefix(name)) return false;
    for (name) |byte| {
        if (!((byte >= 'A' and byte <= 'Z') or
            (byte >= 'a' and byte <= 'z') or
            (byte >= '0' and byte <= '9') or
            byte == '_' or
            byte == '.' or
            byte == ':' or
            byte == '-')) return false;
    }
    return true;
}

pub fn isValidGraphNodeId(id: []const u8) bool {
    if (id.len == 0 or id.len > 512) return false;
    if (!std.unicode.utf8ValidateSlice(id)) return false;
    if (startsWithZovaPrefix(id)) return false;
    for (id) |byte| {
        if (byte == 0) return false;
    }
    return true;
}

pub fn isValidGraphOptionalText(value: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |byte| {
        if (byte == 0) return false;
    }
    return true;
}

fn isValidGraphTargetTypeText(text: []const u8) bool {
    return std.mem.eql(u8, text, "none") or
        std.mem.eql(u8, text, "record") or
        std.mem.eql(u8, text, "object") or
        std.mem.eql(u8, text, "object_chunk") or
        std.mem.eql(u8, text, "vector") or
        std.mem.eql(u8, text, "entity") or
        std.mem.eql(u8, text, "fact") or
        std.mem.eql(u8, text, "concept") or
        std.mem.eql(u8, text, "external");
}

fn validateGraphTargetReference(
    allocator: std.mem.Allocator,
    store: ?[]const u8,
    object_places: []const ObjectPlace,
    vector_places: []const VectorPlace,
    report: *DiagnosticReport,
    issues: *std.ArrayList(DiagnosticIssue),
    graph_name: []const u8,
    node_id: []const u8,
    target_type: zova.GraphTargetType,
    target_namespace: ?[]const u8,
    target_ref: ?[]const u8,
) !void {
    switch (target_type) {
        .object => {
            const ref = target_ref orelse {
                try addGraphDiagnosticIssue(allocator, report, issues, "node_object_target_missing", @errorName(error.ObjectNotFound), store, graph_name, node_id, null);
                return;
            };
            const id = parseHex32(ref) catch {
                try addGraphDiagnosticIssue(allocator, report, issues, "node_object_target_invalid", @errorName(error.GraphInvalid), store, graph_name, node_id, null);
                return;
            };
            if (!anyPlaceHas(object_places, "hasObject", .{id})) {
                try addGraphDiagnosticIssue(allocator, report, issues, "node_object_target_missing", @errorName(error.ObjectNotFound), store, graph_name, node_id, null);
            }
        },
        .object_chunk => {
            const ref = target_ref orelse {
                try addGraphDiagnosticIssue(allocator, report, issues, "node_chunk_target_missing", @errorName(error.ObjectChunkNotFound), store, graph_name, node_id, null);
                return;
            };
            const id = parseHex32(ref) catch {
                try addGraphDiagnosticIssue(allocator, report, issues, "node_chunk_target_invalid", @errorName(error.GraphInvalid), store, graph_name, node_id, null);
                return;
            };
            if (!anyPlaceHas(object_places, "hasObjectChunk", .{id})) {
                try addGraphDiagnosticIssue(allocator, report, issues, "node_chunk_target_missing", @errorName(error.ObjectChunkNotFound), store, graph_name, node_id, null);
            }
        },
        .vector => {
            const collection = target_namespace orelse {
                try addGraphDiagnosticIssue(allocator, report, issues, "node_vector_target_missing", @errorName(error.VectorNotFound), store, graph_name, node_id, null);
                return;
            };
            const vector_id = target_ref orelse {
                try addGraphDiagnosticIssue(allocator, report, issues, "node_vector_target_missing", @errorName(error.VectorNotFound), store, graph_name, node_id, null);
                return;
            };
            if (!anyPlaceHas(vector_places, "hasVector", .{ collection, vector_id })) {
                try addGraphDiagnosticIssue(allocator, report, issues, "node_vector_target_missing", @errorName(error.VectorNotFound), store, graph_name, node_id, null);
            }
        },
        else => {},
    }
}

/// Whether the view call `method` with `args` returns true for any place.
/// A place that cannot answer counts as not holding the target.
fn anyPlaceHas(places: anytype, comptime method: []const u8, args: anytype) bool {
    for (places) |place| {
        if (@call(.auto, @field(@TypeOf(place.view), method), .{place.view} ++ args) catch false) return true;
    }
    return false;
}

fn addDiagnosticIssue(
    allocator: std.mem.Allocator,
    report: *DiagnosticReport,
    issues: *std.ArrayList(DiagnosticIssue),
    area: DiagnosticIssueArea,
    kind: []const u8,
    detail: []const u8,
    store: ?[]const u8,
    object_id: ?[]const u8,
    chunk_hash: ?[]const u8,
    collection_name: ?[]const u8,
    vector_id: ?[]const u8,
) !void {
    report.issue_count += 1;
    report.severity_counts.errors += 1;
    switch (area) {
        .sqlite => report.issue_counts.sqlite += 1,
        .bound_store => report.issue_counts.bound_store += 1,
        .extension => report.issue_counts.extension += 1,
        .object => report.issue_counts.object += 1,
        .chunk => report.issue_counts.chunk += 1,
        .vector => report.issue_counts.vector += 1,
        .graph => report.issue_counts.graph += 1,
    }

    if (issues.items.len >= report.issue_limit) {
        report.issues_truncated = true;
        return;
    }

    const owned_kind = try allocator.dupe(u8, kind);
    const owned_detail = allocator.dupe(u8, detail) catch |err| {
        allocator.free(owned_kind);
        return err;
    };

    var issue = DiagnosticIssue{
        .area = area,
        .kind = owned_kind,
        .detail = owned_detail,
    };
    errdefer issue.deinit(allocator);

    if (store) |value| issue.store = try allocator.dupe(u8, value);
    if (object_id) |bytes| issue.object_id_hex = try lowerHexAlloc(allocator, bytes);
    if (chunk_hash) |bytes| issue.chunk_hash_hex = try lowerHexAlloc(allocator, bytes);
    if (collection_name) |value| issue.collection_name = try allocator.dupe(u8, value);
    if (vector_id) |value| issue.vector_id = try allocator.dupe(u8, value);

    try issues.append(allocator, issue);
}

fn addGraphDiagnosticIssue(
    allocator: std.mem.Allocator,
    report: *DiagnosticReport,
    issues: *std.ArrayList(DiagnosticIssue),
    kind: []const u8,
    detail: []const u8,
    store: ?[]const u8,
    graph_name: ?[]const u8,
    node_id: ?[]const u8,
    edge_type: ?[]const u8,
) !void {
    report.issue_count += 1;
    report.severity_counts.errors += 1;
    report.issue_counts.graph += 1;

    if (issues.items.len >= report.issue_limit) {
        report.issues_truncated = true;
        return;
    }

    const owned_kind = try allocator.dupe(u8, kind);
    const owned_detail = allocator.dupe(u8, detail) catch |err| {
        allocator.free(owned_kind);
        return err;
    };

    var issue = DiagnosticIssue{
        .area = .graph,
        .kind = owned_kind,
        .detail = owned_detail,
    };
    errdefer issue.deinit(allocator);

    if (store) |value| issue.store = try allocator.dupe(u8, value);
    if (graph_name) |value| issue.graph_name = try allocator.dupe(u8, value);
    if (node_id) |value| issue.node_id = try allocator.dupe(u8, value);
    if (edge_type) |value| issue.edge_type = try allocator.dupe(u8, value);

    try issues.append(allocator, issue);
}
