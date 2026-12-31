//! Bound-store attachment, binding metadata, and transactional epoch helpers.
//!
//! A main database binds up to 30 stores (`max_bound_store_slot`), several of
//! each kind. Each `_zova_bound_stores` row names one store by `(role, name)`
//! and gives it a unique `slot`. The `default` store of a kind is attached
//! under its kind's 1.x schema name (`object_store`, `vector_store`,
//! `graph_store`); any other store under `<kind>_store_<name>`.

const std = @import("std");
const filesystem = @import("filesystem.zig");
const sqlite = @import("../sqlite.zig");
const Schema = @import("../store_schema.zig").Schema;

const Error = @import("types.zig").Error;
const OpenOptions = @import("types.zig").OpenOptions;
const attachedMetadataU64 = @import("metadata.zig").attachedMetadataU64;
const readMetDamage = @import("metadata.zig").readMetDamage;
const attachedMetadataValueAlloc = @import("metadata.zig").attachedMetadataValueAlloc;
const bound_graph_store_schema_name = @import("types.zig").bound_graph_store_schema_name;
const bound_object_store_schema_name = @import("types.zig").bound_object_store_schema_name;
const bound_stores_table = @import("types.zig").bound_stores_table;
const bound_vector_store_schema_name = @import("types.zig").bound_vector_store_schema_name;
const max_bound_store_slot = @import("types.zig").max_bound_store_slot;
const ensurePathExists = @import("paths.zig").ensurePathExists;
const isValidStoreId = @import("metadata.zig").isValidStoreId;
const isZovaPath = @import("paths.zig").isZovaPath;
const wal_mode = @import("wal.zig");
const store_routing = @import("store_routing.zig");
const setAttachedMetadataValue = @import("metadata.zig").setAttachedMetadataValue;
const sqliteI64ToU64 = @import("metadata.zig").sqliteI64ToU64;
const tableExists = @import("metadata.zig").tableExists;
const validateAttachedGraphStoreAlloc = @import("validation.zig").validateAttachedGraphStoreAlloc;
const validateAttachedObjectStoreAlloc = @import("validation.zig").validateAttachedObjectStoreAlloc;
const validateAttachedVectorStoreAlloc = @import("validation.zig").validateAttachedVectorStoreAlloc;

/// The name a store gets when the caller names none.
pub const default_store_name = "default";

/// Longest store name (format 16's `_zova_bound_stores.name` check).
pub const max_store_name_len = 32;

/// Format 16's store name rule: 1-32 bytes of `[a-z0-9_]`, starting with a
/// letter. It keeps every schema name a plain identifier, distinct from
/// `main`, `temp` and every other store's.
pub fn isValidStoreName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_store_name_len) return false;
    if (name[0] < 'a' or name[0] > 'z') return false;
    for (name) |byte| switch (byte) {
        'a'...'z', '0'...'9', '_' => {},
        else => return false,
    };
    return true;
}

/// The three kinds of bound store. Every per-kind difference in this module
/// is derived from this value, so each operation is written once.
pub const StoreKind = enum {
    object,
    vector,
    graph,

    /// The `role` stored in the binding row, which is also the schema name
    /// of the kind's `default` store.
    pub fn role(self: StoreKind) [:0]const u8 {
        return switch (self) {
            .object => bound_object_store_schema_name,
            .vector => bound_vector_store_schema_name,
            .graph => bound_graph_store_schema_name,
        };
    }

    pub fn fromRole(text: []const u8) ?StoreKind {
        inline for (comptime std.meta.tags(StoreKind)) |kind| {
            if (std.mem.eql(u8, text, kind.role())) return kind;
        }
        return null;
    }

    /// Epoch metadata key in the store's own `_zova_meta`.
    pub fn epochKey(self: StoreKind) []const u8 {
        return switch (self) {
            inline else => |kind| @tagName(kind) ++ "_epoch",
        };
    }

    /// Attached schema of the store `name` of this kind, at `slot`.
    pub fn schema(self: StoreKind, name: []const u8, slot: u8) Schema {
        std.debug.assert(isValidStoreName(name));
        if (std.mem.eql(u8, name, default_store_name)) return Schema.init(self.role(), slot);
        var buffer: [@import("../store_schema.zig").max_name_len]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{s}_{s}", .{ self.role(), name }) catch unreachable;
        return Schema.init(text, slot);
    }

    pub fn validateAttachedAlloc(self: StoreKind, allocator: std.mem.Allocator, db: *sqlite.Database, schema_name: []const u8) Error![]u8 {
        return switch (self) {
            .object => validateAttachedObjectStoreAlloc(allocator, db, schema_name),
            .vector => validateAttachedVectorStoreAlloc(allocator, db, schema_name),
            .graph => validateAttachedGraphStoreAlloc(allocator, db, schema_name),
        };
    }

    /// `validateAttachedAlloc` for a store file opened alone, as the
    /// connection's `main`, where main's protocol key is not visible.
    pub fn validateStandaloneAlloc(self: StoreKind, allocator: std.mem.Allocator, db: *sqlite.Database) Error![]u8 {
        const validation = @import("validation.zig");
        const format_version = @import("types.zig").format_version;
        switch (self) {
            .object => try validation.validateObjectStoreDatabaseExpected(db, format_version),
            .vector => try validation.validateVectorStoreDatabaseExpected(db, format_version),
            .graph => try validation.validateGraphStoreDatabaseExpected(db, format_version),
        }
        return @import("metadata.zig").objectStoreIdAlloc(allocator, db);
    }
};

/// The new file of a bound store (`Database.relocateStores`).
pub const StoreMove = struct {
    kind: StoreKind,
    name: []const u8 = default_store_name,
    /// Recorded in main as given, as `bind` does.
    path: [:0]const u8,
};

/// A bound store whose file is lost (`Database.dropLostStores`).
pub const LostStore = struct {
    kind: StoreKind,
    name: []const u8 = default_store_name,
};

/// One binding row.
pub const BoundStoreRow = struct {
    kind: StoreKind,
    name: []u8,
    slot: u8,
    path: []u8,
    store_id: []u8,
    bound_set_id: []u8,
    epoch: u64,

    pub fn schema(self: *const BoundStoreRow) Schema {
        return self.kind.schema(self.name, self.slot);
    }

    pub fn deinit(self: *BoundStoreRow, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.path);
        allocator.free(self.store_id);
        allocator.free(self.bound_set_id);
    }
};

/// Every binding row, ordered by slot.
pub const BoundStoreRows = struct {
    items: []BoundStoreRow = &.{},

    pub fn deinit(self: *BoundStoreRows, allocator: std.mem.Allocator) void {
        for (self.items) |*row| row.deinit(allocator);
        allocator.free(self.items);
        self.items = &.{};
    }

    /// Free and drop the rows for which `keep` has no true.
    pub fn retain(self: *BoundStoreRows, allocator: std.mem.Allocator, keep: []const bool) Error!void {
        var kept: usize = 0;
        for (keep) |k| kept += @intFromBool(k);
        const items = try allocator.alloc(BoundStoreRow, kept);
        kept = 0;
        for (self.items, keep) |*row, k| {
            if (k) {
                items[kept] = row.*;
                kept += 1;
            } else row.deinit(allocator);
        }
        allocator.free(self.items);
        self.items = items;
    }
};

const row_columns = "role, name, slot, path, store_id, bound_set_id, epoch";

/// A binding row, its path resolved (`store_routing.resolve`): `path` is
/// the store's file, which a node-state override can name.
fn readRow(allocator: std.mem.Allocator, stmt: *sqlite.Statement, routing: *const store_routing.Routing) Error!BoundStoreRow {
    const kind = StoreKind.fromRole(stmt.columnText(0)) orelse return error.BoundStoreInvalid;
    if (!isValidStoreName(stmt.columnText(1))) return error.BoundStoreInvalid;
    const slot = stmt.columnInt64(2);
    if (slot < 1 or slot > max_bound_store_slot) return error.BoundStoreInvalid;

    const name = try allocator.dupe(u8, stmt.columnText(1));
    errdefer allocator.free(name);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const resolved = try store_routing.resolve(routing, .{
        .slot = @intCast(slot),
        .role = stmt.columnText(0),
        .name = stmt.columnText(1),
        .store_id = stmt.columnText(4),
        .bound_set_id = stmt.columnText(5),
        .path = stmt.columnText(3),
    }, &path_buffer);
    const path = try allocator.dupe(u8, resolved);
    errdefer allocator.free(path);

    const store_id = try allocator.dupe(u8, stmt.columnText(4));
    errdefer allocator.free(store_id);
    if (!isValidStoreId(store_id)) return error.BoundStoreInvalid;

    const bound_set_id = try allocator.dupe(u8, stmt.columnText(5));
    errdefer allocator.free(bound_set_id);
    if (!isValidStoreId(bound_set_id)) return error.BoundStoreInvalid;

    const epoch = try sqliteI64ToU64(stmt.columnInt64(6));
    return .{
        .kind = kind,
        .name = name,
        .slot = @intCast(slot),
        .path = path,
        .store_id = store_id,
        .bound_set_id = bound_set_id,
        .epoch = epoch,
    };
}

/// Every binding row of main, ordered by slot. Empty when main has no
/// binding table.
pub fn loadBoundStoreRows(allocator: std.mem.Allocator, db: *sqlite.Database) Error!BoundStoreRows {
    if (!try tableExists(db, bound_stores_table)) return .{};
    const routing = try store_routing.forConnection(db.handle);
    var stmt = try db.prepare("select " ++ row_columns ++ " from main._zova_bound_stores order by slot");
    defer stmt.deinit();

    var rows: std.ArrayList(BoundStoreRow) = .empty;
    errdefer {
        for (rows.items) |*row| row.deinit(allocator);
        rows.deinit(allocator);
    }
    while ((try stmt.step()) == .row) {
        var row = try readRow(allocator, &stmt, routing);
        errdefer row.deinit(allocator);
        try rows.append(allocator, row);
    }
    return .{ .items = try rows.toOwnedSlice(allocator) };
}

/// The binding row of store `name` of `kind`, if main has one.
pub fn loadBoundStoreRow(allocator: std.mem.Allocator, db: *sqlite.Database, kind: StoreKind, name: []const u8) Error!?BoundStoreRow {
    if (!try tableExists(db, bound_stores_table)) return null;

    var stmt = try db.prepare("select " ++ row_columns ++ " from main._zova_bound_stores where role = ?1 and name = ?2");
    defer stmt.deinit();
    try stmt.bindTextBorrowed(1, kind.role());
    try stmt.bindTextBorrowed(2, name);

    return switch (try stmt.step()) {
        .done => null,
        .row => try readRow(allocator, &stmt, try store_routing.forConnection(db.handle)),
    };
}

/// `ensurePathExists` for a store main lists. The error's detail names the
/// store and `path`, its recorded file: the error alone reads as if main
/// were damaged (#629).
pub fn ensureStoreExists(role: []const u8, name: []const u8, path: []const u8) Error!void {
    ensurePathExists(path) catch |err| {
        missingStoreDetail(err, role, name, path);
        return err;
    };
}

/// How a message tells to move a store's file: its WAL can hold commits, and
/// without its record (`-cwal-own`) another database can bind it (#923). A
/// set with replication enabled, and a standby, name it `-zwal` (#820).
pub const with_its_wal = "together with every -wal, -zwal and -cwal-own file beside it, without overwriting one that is already there";

/// The detail of `err`, an open refused because the store `name` of `role`
/// has no file at `path`.
pub fn missingStoreDetail(err: Error, role: []const u8, name: []const u8, path: []const u8) void {
    filesystem.setDetail(err, "the {s} \"{s}\" is not at its recorded path {s}; if the file was moved or renamed, put it back there, " ++ with_its_wal ++ ", or, on a CWAL set, save its new path with `zova relocate-stores`; if it is lost, restore a backup, copy what the other files hold with `zova salvage`, or give up the store and all its data with `zova drop-lost-stores`", .{ role, name, path });
}

/// Attach every bound store of main without validating any, and return their
/// rows. Open attaches every store before validating any, so validation sees
/// the whole set. On failure every store this call attached is detached.
/// With `immutable_check`, each store is checked by it, then attached with
/// `immutable=1` (#296).
pub fn attachConfiguredBoundStores(allocator: std.mem.Allocator, db: *sqlite.Database, options: OpenOptions, immutable_check: ?*const fn ([]const u8) Error!void) Error!BoundStoreRows {
    var rows = try loadBoundStoreRows(allocator, db);
    errdefer rows.deinit(allocator);
    try attachRows(allocator, db, &rows, options, immutable_check);
    return rows;
}

/// `attachConfiguredBoundStores` of `rows`, which the caller loaded.
// badbox-ignore zig/existing-file-opened-unchecked: every path is checked first, and the URI has the same path
pub fn attachRows(allocator: std.mem.Allocator, db: *sqlite.Database, rows: *const BoundStoreRows, options: OpenOptions, immutable_check: ?*const fn ([]const u8) Error!void) Error!void {
    var attached: usize = 0;
    errdefer for (rows.items[0..attached]) |*row| {
        const schema = row.schema();
        db.detachDatabase(schema.sqliteName()) catch {};
    };
    for (rows.items) |*row| try filesystem.refuseEmptied(row.path, error.NotZovaDatabase);
    for (rows.items) |*row| {
        const schema = row.schema();
        // Only the main file of an unfinished copy lists an unfinished store.
        if (!isZovaPath(row.path) and !@import("paths.zig").isUnfinishedCopyPath(row.path)) return error.NotZovaPath;
        try ensureStoreExists(row.kind.role(), row.name, row.path);
        if (immutable_check) |check| {
            try check(row.path);
            const uri = try filesystem.immutableUri(allocator, row.path);
            defer allocator.free(uri);
            try db.attachDatabase(uri, schema.sqliteName());
        } else try attachCheckedStore(db, schema.sqliteName(), row.path, options.read_only);
        attached += 1;
    }
}

/// Compare main's binding row with the attached store in one read
/// transaction, so another handle's commit cannot fall between the two
/// reads. Outside WAL mode that transaction sees every file at one commit,
/// so an epoch mismatch means a wrong or stale store. A malformed or unreadable
/// epoch in the store shows neither, and does not stop the open (#466).
///
/// On a plain WAL set (`isPlainWalSet`) the epochs are not compared: each
/// file commits, and is read, on its own, so a commit or a crash can leave a
/// store's epoch apart from main's. Such a set's store identity is still
/// checked. Both kinds are only read, to report, copy or migrate them.
pub fn validateConfiguredBoundStore(db: *sqlite.Database, expected: *const BoundStoreRow, plain_wal_set: bool) Error!void {
    try db.begin();
    errdefer db.rollback() catch {};
    var row = (try loadBoundStoreRow(std.heap.c_allocator, db, expected.kind, expected.name)) orelse return error.BoundStoreInvalid;
    defer row.deinit(std.heap.c_allocator);
    if (row.slot != expected.slot or !std.mem.eql(u8, row.path, expected.path)) return error.BoundStoreInvalid;
    const schema = row.schema();
    try validateAttachedIdentity(db, &row, schema.sqliteName());
    if (!plain_wal_set) {
        const epoch: ?u64 = attachedMetadataU64(db, schema.sqliteName(), row.kind.epochKey()) catch |err|
            if (err == error.BoundStoreInvalid or readMetDamage(db, err)) null else return err;
        if (epoch) |own| if (own < epoch_limit and own != row.epoch) return error.BoundStoreInvalid;
    }
    try db.rollback();
}

/// A set outside CWAL mode with a bound store and a member in WAL mode: the
/// set `zova doctor` reports with the `wal_bound_set` warning. `rows` are
/// the bound stores the caller has attached.
pub fn isPlainWalSet(db: *sqlite.Database, rows: []const BoundStoreRow) Error!bool {
    if (db.coordinator() != null or rows.len == 0) return false;
    if (try wal_mode.isWal(db, "main")) return true;
    for (rows) |*row| {
        const schema = row.schema();
        if (try wal_mode.isWal(db, schema.sqliteName())) return true;
    }
    return false;
}

/// Every persistent member of a native set uses WAL (#292, #293); the
/// rollback journal is not a supported native configuration. Refuse a set
/// with any member out of WAL mode, main included and with or without
/// bound stores, naming the member and its mode, and convert nothing.
/// `main_path` is the path the caller opened, so the detail names main as
/// the caller spelled it; `rows` are the bound stores the caller has
/// attached, named by their binding rows.
pub fn refuseMembersOutOfWal(db: *sqlite.Database, main_path: []const u8, rows: []const BoundStoreRow) Error!void {
    try wal_mode.refuseSchemaOutOfWal(db, "main", main_path);
    for (rows) |*row| {
        const schema = row.schema();
        try wal_mode.refuseSchemaOutOfWal(db, schema.sqliteName(), row.path);
    }
}

/// Validate the store a CWAL handle attached for `row` (cwal_set.zig) while
/// it opened the set from main's member list. The schema must be attached
/// and name the row's file.
pub fn validateCwalBoundStore(db: *sqlite.Database, row: *const BoundStoreRow) Error!void {
    const schema = row.schema();
    const attached = sqlite.c.sqlite3_db_filename(db.handle, schema.sqliteName().ptr) orelse return error.BoundStoreInvalid;
    const attached_path = std.mem.span(attached);

    const path_z = try std.heap.c_allocator.dupeSentinel(u8, row.path, 0);
    defer std.heap.c_allocator.free(path_z);
    const os = @import("../cwal/cwal.zig").os;
    var resolved_buffer: os.PathBuf = undefined;
    const resolved = os.realPath(path_z.ptr, &resolved_buffer) orelse return error.BoundStoreInvalid;
    if (!std.mem.eql(u8, resolved, attached_path)) return error.BoundStoreInvalid;

    validateAttachedIdentity(db, row, schema.sqliteName()) catch |err| return notAsBound(err, db, schema.sqliteName(), row, row.path);
    // Epochs are not compared: under CWAL the store's counter is the epoch
    // and main's binding-row column is not kept (#310).
}

/// `validateCwalBoundStore` on a replication standby (#363): the row names
/// the source's file, and the standby attaches its own copy of it
/// (`replication_map.memberPath`), so only the store's identity is
/// compared.
pub fn validateStandbyBoundStore(db: *sqlite.Database, row: *const BoundStoreRow) Error!void {
    try validateAttachedIdentity(db, row, row.schema().sqliteName());
}

/// Check that the attached store is the one the binding row names.
fn validateAttachedIdentity(db: *sqlite.Database, row: *const BoundStoreRow, schema_name: []const u8) Error!void {
    const actual_store_id = try row.kind.validateAttachedAlloc(std.heap.c_allocator, db, schema_name);
    defer std.heap.c_allocator.free(actual_store_id);
    if (!std.mem.eql(u8, actual_store_id, row.store_id)) return error.BoundStoreInvalid;

    const actual_bound_set_id = (try attachedMetadataValueAlloc(std.heap.c_allocator, db, schema_name, "bound_set_id")) orelse return error.BoundStoreInvalid;
    defer std.heap.c_allocator.free(actual_bound_set_id);
    if (!std.mem.eql(u8, actual_bound_set_id, row.bound_set_id)) return error.BoundStoreInvalid;
}

/// `err` of a check of the store that `row` binds, with the reason in the detail
/// if the file at `path`, attached as `schema_name`, is the store's but its
/// binding is not the row's (#923).
fn notAsBound(err: Error, db: *sqlite.Database, schema_name: []const u8, row: *const BoundStoreRow, path: []const u8) Error {
    if (err != error.BoundStoreInvalid) return err;
    const store_id = (attachedMetadataValueAlloc(std.heap.c_allocator, db, schema_name, "store_id") catch return err) orelse return err;
    defer std.heap.c_allocator.free(store_id);
    if (std.mem.eql(u8, store_id, row.store_id)) otherBindingDetail(row.kind, row.name, path);
    return err;
}

/// The detail of `BoundStoreInvalid` for a file with the store's id and another
/// binding than main's list has. Nothing shows which of the two reasons it is:
/// a store that another database bound has that one's record beside it, and is
/// refused with `MemberOwned`.
pub fn otherBindingDetail(kind: StoreKind, name: []const u8, path: []const u8) void {
    filesystem.setDetail(error.BoundStoreInvalid, "{s} is a file of the {s} \"{s}\", but not as this database bound it: it is a copy from before it was last bound, or another database bound it since; put this database's own copy of the store back, copy out what this database holds with zova salvage, or move the file away and give up the store and all its data with zova drop-lost-stores", .{ path, kind.role(), name });
}

/// `validateAttachedIdentity` for `store`, opened alone.
pub fn validateStoreAlone(store: *sqlite.Database, row: *const BoundStoreRow, path: []const u8) Error!void {
    storeAloneIsBound(store, row) catch |err| return notAsBound(err, store, "main", row, path);
}

fn storeAloneIsBound(store: *sqlite.Database, row: *const BoundStoreRow) Error!void {
    const store_id = try row.kind.validateStandaloneAlloc(std.heap.c_allocator, store);
    defer std.heap.c_allocator.free(store_id);
    if (!std.mem.eql(u8, store_id, row.store_id)) return error.BoundStoreInvalid;
    const set_id = (try @import("metadata.zig").metadataValueAlloc(std.heap.c_allocator, store, "bound_set_id")) orelse return error.BoundStoreInvalid;
    defer std.heap.c_allocator.free(set_id);
    if (!std.mem.eql(u8, set_id, row.bound_set_id)) return error.BoundStoreInvalid;
}

pub fn attachStore(db: *sqlite.Database, schema_name: []const u8, path: []const u8, read_only: bool) Error!void {
    if (!isZovaPath(path)) return error.NotZovaPath;
    try attachCheckedStore(db, schema_name, path, read_only);
}

/// `attachStore` for a path whose name was checked.
fn attachCheckedStore(db: *sqlite.Database, schema_name: []const u8, path: []const u8, read_only: bool) Error!void {
    try ensurePathExists(path);
    try filesystem.attachExisting(db, path, schema_name);
    errdefer db.detachDatabase(schema_name) catch {};
    if (read_only) try db.setQueryOnly(true);
}

/// Delete every binding row of `kind`.
pub fn deleteBoundStoreRows(db: *sqlite.Database, kind: StoreKind) Error!void {
    if (!try tableExists(db, bound_stores_table)) return;

    var stmt = try db.prepare("delete from main._zova_bound_stores where role = ?1");
    defer stmt.deinit();
    try stmt.bindTextBorrowed(1, kind.role());
    try stmt.expectDone();
}

/// Delete the binding row of store `name` of `kind`.
pub fn deleteBoundStoreRow(db: *sqlite.Database, kind: StoreKind, name: []const u8) Error!void {
    var stmt = try db.prepare("delete from main._zova_bound_stores where role = ?1 and name = ?2");
    defer stmt.deinit();
    try stmt.bindTextBorrowed(1, kind.role());
    try stmt.bindTextBorrowed(2, name);
    try stmt.expectDone();
}

pub fn hasBoundStoreRow(db: *sqlite.Database, kind: StoreKind, name: []const u8) Error!bool {
    if (!try tableExists(db, bound_stores_table)) return false;

    var stmt = try db.prepare("select 1 from main._zova_bound_stores where role = ?1 and name = ?2 limit 1");
    defer stmt.deinit();
    try stmt.bindTextBorrowed(1, kind.role());
    try stmt.bindTextBorrowed(2, name);

    return switch (try stmt.step()) {
        .row => true,
        .done => false,
    };
}

/// Whether main binds any store of `kind`.
pub fn hasBoundStoreOfKind(db: *sqlite.Database, kind: StoreKind) Error!bool {
    if (!try tableExists(db, bound_stores_table)) return false;

    var stmt = try db.prepare("select 1 from main._zova_bound_stores where role = ?1 limit 1");
    defer stmt.deinit();
    try stmt.bindTextBorrowed(1, kind.role());

    return switch (try stmt.step()) {
        .row => true,
        .done => false,
    };
}

/// Insert the binding row of store `name` of `kind` at `slot`: a CWAL bind
/// chose the slot before its activation (#295).
pub fn insertBoundStoreRowAt(db: *sqlite.Database, kind: StoreKind, name: []const u8, slot: u8, path: []const u8, store_id: []const u8, bound_set_id: []const u8) Error!void {
    var stmt = try db.prepare("insert into main._zova_bound_stores (role, name, slot, path, store_id, bound_set_id, epoch, created_at_unix)" ++
        " values (?, ?, ?, ?, ?, ?, 0, unixepoch())");
    defer stmt.deinit();

    try stmt.bindTextBorrowed(1, kind.role());
    try stmt.bindTextBorrowed(2, name);
    try stmt.bindInt64(3, slot);
    try stmt.bindText(4, path);
    try stmt.bindText(5, store_id);
    try stmt.bindText(6, bound_set_id);
    try stmt.expectDone();
}

pub fn updateBoundStoreRow(db: *sqlite.Database, kind: StoreKind, name: []const u8, path: []const u8, store_id: []const u8, bound_set_id: []const u8) Error!void {
    var stmt = try db.prepare("update main._zova_bound_stores set path = ?, store_id = ?, bound_set_id = ?, epoch = 0 where role = ? and name = ?");
    defer stmt.deinit();

    try stmt.bindText(1, path);
    try stmt.bindText(2, store_id);
    try stmt.bindText(3, bound_set_id);
    try stmt.bindTextBorrowed(4, kind.role());
    try stmt.bindTextBorrowed(5, name);
    try stmt.expectDone();
}

/// A store whose epoch has reached this cannot be written: the counter stays
/// in the range of an SQLite integer, as in 1.6.
pub const epoch_limit: u64 = std.math.maxInt(i64);

/// The store's own epoch. An error names the store: the rest of it can be
/// read, so nothing else shows which one is damaged (#466).
pub fn readBoundEpoch(db: *sqlite.Database, kind: StoreKind, schema: *const Schema) Error!u64 {
    return attachedMetadataU64(db, schema.sqliteName(), kind.epochKey()) catch |err| switch (err) {
        error.BoundStoreInvalid => invalidEpoch(kind, schema),
        error.SqliteError, error.Corrupt => {
            filesystem.setDetail(err, "the {s} of the {s} \"{s}\" cannot be read: {s}", .{ kind.epochKey(), kind.role(), schemaStoreName(kind, schema), db.errorMessage() });
            return err;
        },
        else => err,
    };
}

fn invalidEpoch(kind: StoreKind, schema: *const Schema) error{BoundStoreInvalid} {
    filesystem.setDetail(error.BoundStoreInvalid, "the {s} of the {s} \"{s}\" is missing, not a whole number, negative or too large; unbind the store and bind it again to reset it", .{ kind.epochKey(), kind.role(), schemaStoreName(kind, schema) });
    return error.BoundStoreInvalid;
}

/// The store name in `StoreKind.schema`'s schema name.
fn schemaStoreName(kind: StoreKind, schema: *const Schema) []const u8 {
    const text = schema.sqliteName();
    return if (text.len == kind.role().len) default_store_name else text[kind.role().len + 1 ..];
}

/// Advance by one the epoch of the store attached as `schema`: the store's
/// own `_zova_meta.<kind>_epoch`. Main is neither read nor written, so a
/// store write commits that store alone (#310).
pub fn incrementBoundEpoch(db: *sqlite.Database, kind: StoreKind, schema: *const Schema) Error!void {
    const epoch = try readBoundEpoch(db, kind, schema);
    if (epoch >= epoch_limit) return invalidEpoch(kind, schema);
    var epoch_buffer: [32]u8 = undefined;
    const epoch_text = std.fmt.bufPrint(&epoch_buffer, "{d}", .{epoch + 1}) catch return error.BoundStoreInvalid;
    return setAttachedMetadataValue(db, schema.sqliteName(), kind.epochKey(), epoch_text);
}

// Per-kind entry points. The public `Bound*StoreInfo` types name their epoch
// field after the store, so the loaders translate the shared row.

pub fn copyStoreId(value: []const u8) Error![64]u8 {
    if (!isValidStoreId(value)) return error.BoundStoreInvalid;
    var result: [64]u8 = undefined;
    @memcpy(result[0..], value);
    return result;
}

pub fn hasActiveTransaction(db: *sqlite.Database) bool {
    return sqlite.c.sqlite3_get_autocommit(db.handle) == 0 or
        sqlite.c.sqlite3_txn_state(db.handle, null) != sqlite.c.SQLITE_TXN_NONE;
}

/// Whether the caller has a transaction open. The read a CWAL set opens for
/// a query in autocommit mode is not the caller's.
pub fn inCallerTransaction(db: *sqlite.Database) bool {
    return sqlite.c.sqlite3_get_autocommit(db.handle) == 0 and !sqlite.inStatementRead(db.handle);
}

/// The refusal of a Zova call that cannot run while `db` has a transaction
/// open, the caller's or a running query's.
pub fn transactionActive(db: *sqlite.Database) error{ObjectTransactionActive} {
    if (inCallerTransaction(db))
        filesystem.setDetail(error.ObjectTransactionActive, "this call cannot run inside an open transaction; commit or roll back first", .{})
    else
        filesystem.setDetail(error.ObjectTransactionActive, "this call cannot run while a query is running on this handle; reset or finish it first", .{});
    return error.ObjectTransactionActive;
}

pub fn rejectReservedZovaNames(db: *sqlite.Database) Error!void {
    var objects = try db.prepare("select name from sqlite_master where name is not null");
    defer objects.deinit();

    while ((try objects.step()) == .row) {
        const name = objects.columnText(0);
        if (isReservedZovaName(name)) return error.ZovaNameConflict;
    }
}

pub fn isReservedZovaName(name: []const u8) bool {
    const reserved_prefix = "_zova_";
    return name.len >= reserved_prefix.len and
        std.ascii.eqlIgnoreCase(name[0..reserved_prefix.len], reserved_prefix);
}
