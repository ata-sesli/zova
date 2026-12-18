//! Read-only integrity checks used by check, doctor, and salvage.

const std = @import("std");
const zova = @import("zova");
const sqlite = zova.sqlite;

const DiagnosticIssue = @import("types.zig").DiagnosticIssue;
const DiagnosticIssueArea = @import("types.zig").DiagnosticIssueArea;
const DiagnosticReport = @import("types.zig").DiagnosticReport;
const DatabaseSummary = @import("types.zig").DatabaseSummary;
const StorePlace = @import("common.zig").StorePlace;
const storePlaces = @import("common.zig").storePlaces;
const graphTargetTypeFromText = @import("common.zig").graphTargetTypeFromText;
const lowerHexAlloc = @import("common.zig").lowerHexAlloc;
const parseHex32 = @import("parse.zig").parseHex32;
const sqliteMetaValueAlloc = @import("common.zig").sqliteMetaValueAlloc;
const startsWithZovaPrefix = @import("common.zig").startsWithZovaPrefix;

const ObjectPlace = StorePlace(zova.ObjectStoreView);
const VectorPlace = StorePlace(zova.VectorStoreView);
const GraphPlace = StorePlace(zova.GraphStoreView);

pub fn runDiagnostics(allocator: std.mem.Allocator, db: *zova.Database, issue_limit: usize) !DiagnosticReport {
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
    for (vector_places) |*place| try validateVectors(allocator, db, place, &report, &issues);
    for (graph_places) |*place| try validateGraphs(allocator, db, place, object_places, vector_places, &report, &issues);
    try validateCommitProtocol(allocator, db, &report, &issues);
    try checkWalBoundSet(db, &report);
    report.issues = try issues.toOwnedSlice(allocator);
    return report;
}

/// Detail of the `<kind>_epoch_mismatch` warning on a set with
/// `wal_bound_set`.
pub const wal_epoch_mismatch_detail = "this store's epoch differs from main's binding record; in a WAL bound set without the cross-file commit protocol a crash can leave a store at a different commit from main, and the set still opens; the next write to the store sets its epoch from main's again";

/// Detail of the `wal_bound_set` warning.
pub const wal_bound_set_detail = "this bound set uses plain WAL, without the cross-file commit protocol: a crash during a commit that writes several files can leave them at different commits, and the set still opens that way; open does not detect a stale copy of a store; a read transaction can see each file at a different commit; switch the set to the cross-file commit protocol when transactions must stay consistent across files";

/// Flag a set with a bound store and a member in WAL mode that is not in
/// CWAL mode. Advisory only: the set is valid, and plain WAL may be the
/// caller's informed choice (docs/concurrency.md, "Bound stores").
fn checkWalBoundSet(db: *zova.Database, report: *DiagnosticReport) !void {
    if (!try isPlainWalSet(db)) return;
    report.wal_bound_set = true;
    report.severity_counts.warning += 1;
}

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
/// the set's members, so salvage still copies what each member holds.
pub fn addRefusedCwalSetIssue(allocator: std.mem.Allocator, db: *zova.Database, report: *DiagnosticReport) !void {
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

    var detail: std.Io.Writer.Allocating = .init(allocator);
    defer detail.deinit();
    const writer = &detail.writer;
    try writer.writeAll("the CWAL set refused to open because a torn cross-file commit cannot be rolled back safely; each member was read as its file holds it, outside the protocol");
    if (newest) |txn| {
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
    }
    var unmarked = false;
    for (schemas, markers) |schema, marker| {
        if (marker != null) continue;
        try writer.writeAll(if (unmarked) ", " else "; no marker:");
        try writer.print(" {s}", .{schema});
        unmarked = true;
    }

    var issues: std.ArrayList(DiagnosticIssue) = .fromOwnedSlice(report.issues);
    report.issues = &.{};
    errdefer {
        for (issues.items) |*issue| issue.deinit(allocator);
        issues.deinit(allocator);
    }
    try addDiagnosticIssue(allocator, report, &issues, .bound_store, "cwal_set_needs_repair", detail.written(), null, null, null, null, null);
    report.issues = try issues.toOwnedSlice(allocator);
}

/// Salvage of a set with prepared transactions outstanding (#407): the
/// salvage output carries none of them, and only the installation they were
/// prepared on can resolve them.
pub fn addPreparedTransactionsIssue(allocator: std.mem.Allocator, prepared: []const DatabaseSummary.PreparedEntry, count: usize, report: *DiagnosticReport) !void {
    if (count == 0) return;
    var detail: std.Io.Writer.Allocating = .init(allocator);
    defer detail.deinit();
    const writer = &detail.writer;
    try writer.print("{d} prepared transaction(s) are outstanding and are not carried into the salvage output; resolve them on the installation they were prepared on:", .{count});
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

fn validateBoundStores(allocator: std.mem.Allocator, db: *zova.Database, report: *DiagnosticReport, issues: *std.ArrayList(DiagnosticIssue)) !void {
    // Under CWAL a store's own counter is its epoch and main keeps no copy
    // (#310), so only a plain set compares the two. Open accepts an epoch
    // mismatch on a plain WAL set, so check reports it as a warning there.
    const cwal = db.commitProtocol() == .cwal;
    const plain_wal = try isPlainWalSet(db);
    var stores = try db.listStores(allocator);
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
                @tagName(kind) ++ "_store",
                store.store_id,
                store.bound_set_id,
                @tagName(kind) ++ "_epoch",
                "missing_" ++ @tagName(kind) ++ "_epoch",
                @tagName(kind) ++ "_epoch_unreadable",
                @tagName(kind) ++ "_epoch_invalid",
                @tagName(kind) ++ "_epoch_mismatch",
                if (cwal) null else try mainEpoch(db, store.slot),
                if (plain_wal) warning else null,
            ),
        }
    }
}

/// The epoch main's binding row records for the store in `slot`.
fn mainEpoch(db: *zova.Database, slot: u8) !u64 {
    var stmt = try db.prepare("select epoch from main._zova_bound_stores where slot = ?1");
    defer stmt.deinit();
    try stmt.bindInt64(1, slot);
    if (try stmt.step() != .row) return error.BoundStoreInvalid;
    return std.math.cast(u64, stmt.columnInt64(0)) orelse error.BoundStoreInvalid;
}

fn validateOneBoundStore(
    allocator: std.mem.Allocator,
    report: *DiagnosticReport,
    issues: *std.ArrayList(DiagnosticIssue),
    path: []const u8,
    store_name: []const u8,
    expected_role: []const u8,
    expected_store_id: []const u8,
    expected_bound_set_id: []const u8,
    epoch_key: []const u8,
    missing_epoch_kind: []const u8,
    unreadable_epoch_kind: []const u8,
    invalid_epoch_kind: []const u8,
    mismatch_epoch_kind: []const u8,
    /// Main's binding-row epoch; null on a CWAL set, which does not compare.
    expected_epoch: ?u64,
    /// Set instead of adding an issue when the epochs differ, on a plain WAL set.
    epoch_mismatch_warning: ?*bool,
) !void {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    // A store of a replication-enabled set reads through the CWAL VFS (#359).
    var store = zova.openSqliteReadOnly(path_z) catch |err| {
        if (std.mem.eql(u8, expected_role, "object_store")) report.missing_object_store = true;
        if (std.mem.eql(u8, expected_role, "vector_store")) report.missing_vector_store = true;
        if (std.mem.eql(u8, expected_role, "graph_store")) report.missing_graph_store = true;
        try addDiagnosticIssue(allocator, report, issues, .bound_store, "missing_or_unreadable_store", @errorName(err), store_name, null, null, null, null);
        return;
    };
    defer store.deinit();

    const magic = (try requiredBoundStoreMetaValueAlloc(allocator, &store, store_name, report, issues, "magic", "missing_store_magic", "NotZovaDatabase", "store_magic_unreadable")) orelse return;
    defer allocator.free(magic);
    if (!std.mem.eql(u8, magic, "zova")) {
        try addDiagnosticIssue(allocator, report, issues, .bound_store, "store_magic_mismatch", "NotZovaDatabase", store_name, null, null, null, null);
        return;
    }

    const format_version = (try requiredBoundStoreMetaValueAlloc(allocator, &store, store_name, report, issues, "format_version", "missing_store_format_version", "UnsupportedZovaVersion", "store_format_version_unreadable")) orelse return;
    defer allocator.free(format_version);
    if (!std.mem.eql(u8, format_version, zova.version.format_version)) {
        try addDiagnosticIssue(allocator, report, issues, .bound_store, "store_format_version_mismatch", "UnsupportedZovaVersion", store_name, null, null, null, null);
        return;
    }

    const role = (try requiredBoundStoreMetaValueAlloc(allocator, &store, store_name, report, issues, "store_role", "missing_store_role", "BoundStoreInvalid", "store_role_unreadable")) orelse return;
    defer allocator.free(role);
    if (!std.mem.eql(u8, role, expected_role)) {
        try addDiagnosticIssue(allocator, report, issues, .bound_store, "store_role_mismatch", "BoundStoreInvalid", store_name, null, null, null, null);
        return;
    }

    const store_id = (try requiredBoundStoreMetaValueAlloc(allocator, &store, store_name, report, issues, "store_id", "missing_store_id", "BoundStoreInvalid", "store_id_unreadable")) orelse return;
    defer allocator.free(store_id);
    if (!std.mem.eql(u8, store_id, expected_store_id)) {
        try addDiagnosticIssue(allocator, report, issues, .bound_store, "store_id_mismatch", "BoundStoreInvalid", store_name, null, null, null, null);
        return;
    }

    const bound_set_id = (try requiredBoundStoreMetaValueAlloc(allocator, &store, store_name, report, issues, "bound_set_id", "missing_bound_set_id", "BoundStoreInvalid", "bound_set_id_unreadable")) orelse return;
    defer allocator.free(bound_set_id);
    if (!std.mem.eql(u8, bound_set_id, expected_bound_set_id)) {
        try addDiagnosticIssue(allocator, report, issues, .bound_store, "bound_set_id_mismatch", "BoundStoreInvalid", store_name, null, null, null, null);
        return;
    }

    const epoch_text = (try requiredBoundStoreMetaValueAlloc(allocator, &store, store_name, report, issues, epoch_key, missing_epoch_kind, "BoundStoreInvalid", unreadable_epoch_kind)) orelse return;
    defer allocator.free(epoch_text);
    const epoch = std.fmt.parseInt(u64, epoch_text, 10) catch {
        try addDiagnosticIssue(allocator, report, issues, .bound_store, invalid_epoch_kind, "BoundStoreInvalid", store_name, null, null, null, null);
        return;
    };
    if (epoch != expected_epoch orelse return) {
        if (epoch_mismatch_warning) |warning| {
            warning.* = true;
            report.severity_counts.warning += 1;
            return;
        }
        try addDiagnosticIssue(allocator, report, issues, .bound_store, mismatch_epoch_kind, "BoundStoreInvalid", store_name, null, null, null, null);
    }
}

fn requiredBoundStoreMetaValueAlloc(
    allocator: std.mem.Allocator,
    store: *sqlite.Database,
    store_name: []const u8,
    report: *DiagnosticReport,
    issues: *std.ArrayList(DiagnosticIssue),
    key: []const u8,
    missing_kind: []const u8,
    missing_detail: []const u8,
    unreadable_kind: []const u8,
) !?[]u8 {
    const value = sqliteMetaValueAlloc(allocator, store, key) catch |err| {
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
