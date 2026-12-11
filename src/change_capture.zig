//! Change capture for tracked tables (2.0 change tracking, roadmap C2,
//! #404). Internal: no public API, C ABI or storage-format change. The
//! durable log, consumers and retention (#408) write through a `Sink`.
//!
//! Triggers alone miss two kinds of change: rows SQLite deletes without
//! firing delete triggers (REPLACE conflict resolution, with
//! `recursive_triggers` off) and rows changed by incremental blob writes.
//! The connection's preupdate hook sees both. For each tracked table:
//! - the hook buffers the key of every deleted row (the pre phase);
//! - AFTER DELETE drains the buffer into the sink: the deleted row's own
//!   key, and any key a REPLACE buffered before it;
//! - AFTER INSERT and AFTER UPDATE write the new key, and the old key when
//!   an update changed it. Separate AFTER INSERT and AFTER UPDATE triggers,
//!   guarded by `_zova_ct_pending`, drain the keys a REPLACE buffered before
//!   its row write (`pre2`);
//! - an incremental blob write on a tracked table refuses the commit.
//!
//! The sink writes run inside the statement that changed the rows, so
//! statement failure, ROLLBACK TO and ROLLBACK undo them together with the
//! rows. Keys still buffered at commit come from statements that failed
//! after a REPLACE deletion: their changes were rolled back, so they are
//! discarded. Keys a later statement drains are over-reported, which
//! consumers tolerate (they re-read the row).
//!
//! The capture triggers must fire before every user trigger on the table:
//! a user AFTER trigger that runs RAISE(IGNORE) or RAISE(FAIL) skips the
//! triggers after it without undoing the row write. SQLite fires TEMP
//! triggers first, then the table's own from the newest down, so `track`
//! refuses a table whose capture triggers are missing or not the newest, or
//! that has a TEMP trigger (`error.CaptureTriggers`), and `installTriggers`
//! re-creates them as the newest. A trigger created on a tracked table
//! later, from any connection, needs the check again: the caller re-runs
//! `checkTriggers` when the schema changes.
//!
//! Every connection that writes a tracked table needs a `Capture` that
//! tracks the same tables. Without one the triggers fail (`no such
//! function`); with one that does not track the table, `_zova_ct_pending`
//! and `_zova_ct_drain` fail, so a write is refused rather than missed.
//!
//! Commit and rollback: on a plain-WAL connection `attach(.own)` installs
//! SQLite's commit and rollback hooks. Under CWAL the CWAL module owns them,
//! and `attach(.{ .cwal = conn })` chains the capture's veto and cleanup
//! onto them (`cwal.Conn.setTrackingHooks`): the veto runs before any CWAL
//! commit work, so a refused commit publishes nothing in any member.
//! `attachDatabase` picks the mode from the Zova handle.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {
    const TrackingHooks = void;
};

const c = sqlite.c;

pub const Error = sqlite.Error || error{
    OutOfMemory,
    /// A table has more key columns than `max_key_columns`.
    Unsupported,
    /// A tracked table's capture triggers are missing or do not fire first.
    CaptureTriggers,
};

/// The most key columns a tracked table may have: the width of
/// `_zova_ct_drain`.
pub const max_key_columns = 8;

/// Test-only defects. Each must make a capture test fail.
pub const Mutation = enum {
    none,
    /// `pre2-guard`: the pending guard never fires, so keys a REPLACE
    /// buffered before an insert or update are not drained.
    pre2_guard,
    /// `pre-delete`: the preupdate hook buffers no deleted keys.
    pre_delete,
    /// `blob-veto`: an incremental blob write does not refuse the commit.
    blob_veto,
    /// `lost-veto`: a key the hook could not buffer does not refuse the
    /// commit.
    lost_veto,
    /// `trigger-order`: `track` accepts capture triggers that do not fire
    /// first.
    trigger_order,
};

/// A tracked table's key, read from its schema.
pub const Key = struct {
    /// The key is the rowid: an INTEGER PRIMARY KEY, or no declared key.
    rowid: bool = true,
    len: u8 = 1,
    /// Table column indexes, in primary-key order (unused for a rowid key).
    columns: [max_key_columns]c_int = @splat(0),

    /// The key of `schema.table`: the declared PRIMARY KEY columns, or the
    /// rowid for an INTEGER PRIMARY KEY or a table with no declared key.
    pub fn read(db: *sqlite.Database, schema: []const u8, table: []const u8) Error!Key {
        var sql_buf: [512]u8 = undefined;
        var key: Key = .{};
        {
            var stmt = try prepare(db, &sql_buf, "select wr from pragma_table_list(?1) where lower(schema) = lower(?2) and type = 'table'", .{});
            defer stmt.deinit();
            try stmt.bindText(1, table);
            try stmt.bindText(2, schema);
            if (try stmt.step() != .row) return error.InvalidArgument;
            const without_rowid = stmt.columnInt64(0) != 0;
            if (!without_rowid) {
                var pk = try prepare(db, &sql_buf, "select count(*) from pragma_index_list(?1, ?2) where origin = 'pk'", .{});
                defer pk.deinit();
                try pk.bindText(1, table);
                try pk.bindText(2, schema);
                _ = try pk.step();
                if (pk.columnInt64(0) == 0) return key;
            }
        }
        key.rowid = false;
        key.len = 0;
        var stmt = try prepare(db, &sql_buf, "select cid from pragma_table_xinfo(?1, ?2) where pk > 0 order by pk", .{});
        defer stmt.deinit();
        try stmt.bindText(1, table);
        try stmt.bindText(2, schema);
        while (try stmt.step() == .row) {
            if (key.len == max_key_columns) return error.Unsupported;
            key.columns[key.len] = @intCast(stmt.columnInt64(0));
            key.len += 1;
        }
        if (key.len == 0) return error.InvalidArgument;
        return key;
    }
};

const Table = struct {
    schema: [:0]u8,
    name: [:0]u8,
    key: Key,
    /// Buffered keys: rowids for a rowid key, else `key.len` values per key.
    rowids: std.ArrayList(i64) = .empty,
    values: std.ArrayList(*c.sqlite3_value) = .empty,

    /// SQLite names are case-insensitive (ASCII): the preupdate hook gives
    /// the declared names, the triggers the names they were installed with.
    fn named(t: *const Table, schema: []const u8, table: []const u8) bool {
        return std.ascii.eqlIgnoreCase(t.name, table) and std.ascii.eqlIgnoreCase(t.schema, schema);
    }

    pub fn pending(t: *const Table) bool {
        return t.rowids.items.len != 0 or t.values.items.len != 0;
    }

    fn keyCount(t: *const Table) usize {
        return if (t.key.rowid) t.rowids.items.len else t.values.items.len / t.key.len;
    }

    fn clear(t: *Table) void {
        for (t.values.items) |v| c.sqlite3_value_free(v);
        t.values.clearRetainingCapacity();
        t.rowids.clearRetainingCapacity();
    }

    fn deinit(t: *Table, allocator: std.mem.Allocator) void {
        t.clear();
        t.values.deinit(allocator);
        t.rowids.deinit(allocator);
        allocator.free(t.schema);
        allocator.free(t.name);
        allocator.destroy(t);
    }
};

/// What the SQL functions reach. It outlives a `Capture`: SQLite frees it
/// with the drain module when the connection closes.
const Slot = struct { capture: ?*Capture };

pub const Capture = struct {
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    slot: *Slot,
    hooks: Hooks,
    /// The callbacks chained onto a CWAL handle (`hooks == .cwal`).
    tracking: cwal.TrackingHooks = undefined,
    tables: std.ArrayList(*Table) = .empty,
    /// An incremental blob write touched a tracked table in this
    /// transaction (sticky until commit or rollback, ROLLBACK TO included).
    blob_write: bool = false,
    /// The hook could not buffer a key (out of memory) in this transaction.
    lost: bool = false,
    mutation: Mutation = .none,
    stats: Stats = .{},

    pub const Stats = struct {
        /// Commits refused for a blob write or a lost key.
        vetoed: u64 = 0,
        /// Keys still buffered at a commit: from failed statements.
        discarded: u64 = 0,
    };

    pub const Hooks = union(enum) {
        /// Install SQLite's commit and rollback hooks. Only for a
        /// connection that has none (plain WAL): SQLite keeps one of each,
        /// and replacing CWAL's breaks its commits.
        own,
        /// Chain onto the hooks of this CWAL handle, whose SQLite
        /// connection is the one attached.
        cwal: *cwal_set.Conn,
    };

    /// Attach to a Zova handle's connection, chaining onto CWAL's hooks
    /// under CWAL. Switching the commit protocol reopens the connection: the
    /// caller attaches again.
    pub fn attachDatabase(allocator: std.mem.Allocator, db: *zova.Database) Error!*Capture {
        return attach(allocator, &db.sqlite_db, if (db.cwal_conn) |conn| .{ .cwal = conn } else .own);
    }

    /// Register the capture functions and the preupdate hook on `db`. The
    /// caller keeps `db` open while the capture is attached. At most one
    /// capture per connection: SQLite keeps one preupdate hook, and a second
    /// `attach` would replace the first's drain module.
    pub fn attach(allocator: std.mem.Allocator, db: *sqlite.Database, hooks: Hooks) Error!*Capture {
        const slot = try std.heap.c_allocator.create(Slot);
        slot.* = .{ .capture = null };
        var rc = c.sqlite3_create_module_v2(db.handle, "_zova_ct_drain", &drain_module, slot, destroySlot);
        if (rc != c.SQLITE_OK) {
            // SQLite calls the destructor when registration fails.
            return mapRc(rc);
        }
        rc = c.sqlite3_create_function_v2(db.handle, "_zova_ct_pending", 2, c.SQLITE_UTF8 | c.SQLITE_INNOCUOUS, slot, pendingFn, null, null, null);
        if (rc != c.SQLITE_OK) return mapRc(rc);

        const self = try allocator.create(Capture);
        self.* = .{ .allocator = allocator, .db = db, .slot = slot, .hooks = hooks };
        slot.capture = self;
        _ = c.sqlite3_preupdate_hook(db.handle, preupdate, self);
        switch (hooks) {
            .own => {
                _ = c.sqlite3_commit_hook(db.handle, commitHook, self);
                _ = c.sqlite3_rollback_hook(db.handle, rollbackHook, self);
            },
            .cwal => |conn| if (cwal_set.available) {
                self.tracking = .{ .ctx = self, .commit = &trackingCommit, .rollback = &trackingRollback };
                conn.setTrackingHooks(&self.tracking);
            } else unreachable,
        }
        return self;
    }

    /// Detach from the connection. The SQL functions stay registered and
    /// fail from now on, so tracked tables refuse writes on it.
    pub fn deinit(self: *Capture) void {
        _ = c.sqlite3_preupdate_hook(self.db.handle, null, null);
        switch (self.hooks) {
            .own => {
                _ = c.sqlite3_commit_hook(self.db.handle, null, null);
                _ = c.sqlite3_rollback_hook(self.db.handle, null, null);
            },
            .cwal => |conn| if (cwal_set.available) conn.setTrackingHooks(null) else unreachable,
        }
        self.slot.capture = null;
        for (self.tables.items) |t| t.deinit(self.allocator);
        self.tables.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Capture `schema.table` on this connection. Its triggers are
    /// installed separately (`installTriggers`), once per database, and must
    /// fire first (`checkTriggers`).
    pub fn track(self: *Capture, schema: []const u8, table: []const u8) Error!void {
        if (self.find(schema, table) != null) return;
        if (self.mutation != .trigger_order) try checkTriggers(self.allocator, self.db, schema, table);
        const key = try Key.read(self.db, schema, table);
        const t = try self.allocator.create(Table);
        errdefer self.allocator.destroy(t);
        const schema_z = try self.allocator.dupeSentinel(u8, schema, 0);
        errdefer self.allocator.free(schema_z);
        const name_z = try self.allocator.dupeSentinel(u8, table, 0);
        errdefer self.allocator.free(name_z);
        t.* = .{ .schema = schema_z, .name = name_z, .key = key };
        try self.tables.append(self.allocator, t);
    }

    pub fn untrack(self: *Capture, schema: []const u8, table: []const u8) void {
        for (self.tables.items, 0..) |t, i| {
            if (!t.named(schema, table)) continue;
            _ = self.tables.orderedRemove(i);
            t.deinit(self.allocator);
            return;
        }
    }

    fn find(self: *Capture, schema: []const u8, table: []const u8) ?*Table {
        for (self.tables.items) |t| {
            if (t.named(schema, table)) return t;
        }
        return null;
    }

    fn clear(self: *Capture) usize {
        var left: usize = 0;
        for (self.tables.items) |t| {
            left += t.keyCount();
            t.clear();
        }
        self.blob_write = false;
        self.lost = false;
        return left;
    }

    /// The commit hook: nonzero refuses the commit, and SQLite rolls the
    /// transaction back.
    fn onCommit(self: *Capture) c_int {
        const veto = (self.blob_write and self.mutation != .blob_veto) or
            (self.lost and self.mutation != .lost_veto);
        self.stats.discarded += self.clear();
        if (veto) self.stats.vetoed += 1;
        return @intFromBool(veto);
    }

    fn onRollback(self: *Capture) void {
        _ = self.clear();
    }

    fn buffer(self: *Capture, t: *Table, db: *c.sqlite3, rowid: i64) !void {
        if (t.key.rowid) return t.rowids.append(self.allocator, rowid);
        try t.values.ensureUnusedCapacity(self.allocator, t.key.len);
        const start = t.values.items.len;
        errdefer {
            for (t.values.items[start..]) |v| c.sqlite3_value_free(v);
            t.values.shrinkRetainingCapacity(start);
        }
        for (t.key.columns[0..t.key.len]) |column| {
            var old: ?*c.sqlite3_value = null;
            if (c.sqlite3_preupdate_old(db, column, &old) != c.SQLITE_OK) return error.OutOfMemory;
            const copy = c.sqlite3_value_dup(old) orelse return error.OutOfMemory;
            t.values.appendAssumeCapacity(copy);
        }
    }
};

fn preupdate(
    arg: ?*anyopaque,
    db: ?*c.sqlite3,
    op: c_int,
    schema: [*c]const u8,
    table: [*c]const u8,
    key1: c.sqlite3_int64,
    key2: c.sqlite3_int64,
) callconv(.c) void {
    _ = key2;
    if (op != c.SQLITE_DELETE) return;
    const self: *Capture = @ptrCast(@alignCast(arg.?));
    if (self.tables.items.len == 0) return;
    const t = self.find(std.mem.span(schema), std.mem.span(table)) orelse return;
    // An incremental blob write reaches the hook as a delete of the row it
    // changes in place.
    if (c.sqlite3_preupdate_blobwrite(db) >= 0) {
        self.blob_write = true;
        return;
    }
    if (self.mutation == .pre_delete) return;
    self.buffer(t, db.?, key1) catch {
        self.lost = true;
    };
}

fn trackingCommit(ctx: *anyopaque) c_int {
    const self: *Capture = @ptrCast(@alignCast(ctx));
    return self.onCommit();
}

/// Also runs when a read transaction ends: nothing is buffered then.
fn trackingRollback(ctx: *anyopaque) void {
    const self: *Capture = @ptrCast(@alignCast(ctx));
    self.onRollback();
}

fn commitHook(arg: ?*anyopaque) callconv(.c) c_int {
    const self: *Capture = @ptrCast(@alignCast(arg.?));
    return self.onCommit();
}

fn rollbackHook(arg: ?*anyopaque) callconv(.c) void {
    const self: *Capture = @ptrCast(@alignCast(arg.?));
    self.onRollback();
}

fn destroySlot(arg: ?*anyopaque) callconv(.c) void {
    const slot: *Slot = @ptrCast(@alignCast(arg.?));
    std.heap.c_allocator.destroy(slot);
}

fn mapRc(rc: c_int) sqlite.Error {
    return if (rc == c.SQLITE_NOMEM) error.NoMemory else error.SqliteError;
}

fn valueText(v: ?*c.sqlite3_value) []const u8 {
    const p = c.sqlite3_value_text(v) orelse return "";
    return p[0..@intCast(c.sqlite3_value_bytes(v))];
}

/// The tracked table named by a function's (schema, table) arguments, or an
/// error result: a connection without a capture, or one that does not track
/// the table, must not let a tracked write through.
fn lookup(slot: *Slot, schema: ?*c.sqlite3_value, table: ?*c.sqlite3_value, err: *[*c]const u8) ?struct { *Capture, *Table } {
    const capture = slot.capture orelse {
        err.* = "change capture is not attached to this connection";
        return null;
    };
    const t = capture.find(valueText(schema), valueText(table)) orelse {
        err.* = "table is not tracked on this connection";
        return null;
    };
    return .{ capture, t };
}

/// `_zova_ct_pending(schema, table)`: whether keys are buffered.
fn pendingFn(ctx: ?*c.sqlite3_context, argc: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    _ = argc;
    const slot: *Slot = @ptrCast(@alignCast(c.sqlite3_user_data(ctx).?));
    var err: [*c]const u8 = null;
    const found = lookup(slot, argv[0], argv[1], &err) orelse {
        c.sqlite3_result_error(ctx, err, -1);
        return;
    };
    const capture, const t = found;
    c.sqlite3_result_int(ctx, @intFromBool(t.pending() and capture.mutation != .pre2_guard));
}

// ---------------------------------------------------------------- drain

const drain_columns = max_key_columns;
const column_schema = drain_columns;
const column_table = drain_columns + 1;

const DrainTable = extern struct {
    base: c.sqlite3_vtab,
    slot: *Slot,
};

const DrainCursor = struct {
    base: c.sqlite3_vtab_cursor,
    key: Key = .{},
    rowids: std.ArrayList(i64) = .empty,
    values: std.ArrayList(*c.sqlite3_value) = .empty,
    allocator: std.mem.Allocator = std.heap.c_allocator,
    row: usize = 0,
    rows: usize = 0,

    fn release(cur: *DrainCursor) void {
        for (cur.values.items) |v| c.sqlite3_value_free(v);
        cur.values.deinit(cur.allocator);
        cur.rowids.deinit(cur.allocator);
        cur.values = .empty;
        cur.rowids = .empty;
        cur.row = 0;
        cur.rows = 0;
    }
};

const drain_module = c.sqlite3_module{
    .iVersion = 3,
    .xCreate = null,
    .xConnect = drainConnect,
    .xBestIndex = drainBestIndex,
    .xDisconnect = drainDisconnect,
    .xDestroy = null,
    .xOpen = drainOpen,
    .xClose = drainClose,
    .xFilter = drainFilter,
    .xNext = drainNext,
    .xEof = drainEof,
    .xColumn = drainColumn,
    .xRowid = drainRowid,
    .xUpdate = null,
    .xBegin = null,
    .xSync = null,
    .xCommit = null,
    .xRollback = null,
    .xFindFunction = null,
    .xRename = null,
    .xSavepoint = null,
    .xRelease = null,
    .xRollbackTo = null,
    .xShadowName = null,
    .xIntegrity = null,
};

fn drainConnect(
    db: ?*c.sqlite3,
    aux: ?*anyopaque,
    argc: c_int,
    argv: [*c]const [*c]const u8,
    pp_vtab: [*c][*c]c.sqlite3_vtab,
    pz_err: [*c][*c]u8,
) callconv(.c) c_int {
    _ = argc;
    _ = argv;
    _ = pz_err;
    const rc = c.sqlite3_declare_vtab(db,
        \\create table x(k0, k1, k2, k3, k4, k5, k6, k7, schema_name hidden, table_name hidden)
    );
    if (rc != c.SQLITE_OK) return rc;
    _ = c.sqlite3_vtab_config(db, c.SQLITE_VTAB_INNOCUOUS);
    const table = std.heap.c_allocator.create(DrainTable) catch return c.SQLITE_NOMEM;
    table.* = .{ .base = .{ .pModule = &drain_module, .nRef = 0, .zErrMsg = null }, .slot = @ptrCast(@alignCast(aux.?)) };
    pp_vtab.* = &table.base;
    return c.SQLITE_OK;
}

fn drainBestIndex(vtab: ?*c.sqlite3_vtab, info: ?*c.sqlite3_index_info) callconv(.c) c_int {
    _ = vtab;
    const idx = info.?;
    var have_schema = false;
    var have_table = false;
    for (0..@intCast(idx.nConstraint)) |i| {
        const constraint = idx.aConstraint[i];
        if (constraint.usable == 0 or constraint.op != c.SQLITE_INDEX_CONSTRAINT_EQ) continue;
        if (constraint.iColumn == column_schema) {
            idx.aConstraintUsage[i].argvIndex = 1;
            idx.aConstraintUsage[i].omit = 1;
            have_schema = true;
        } else if (constraint.iColumn == column_table) {
            idx.aConstraintUsage[i].argvIndex = 2;
            idx.aConstraintUsage[i].omit = 1;
            have_table = true;
        }
    }
    if (!have_schema or !have_table) return c.SQLITE_CONSTRAINT;
    idx.estimatedCost = 1;
    idx.estimatedRows = 1;
    return c.SQLITE_OK;
}

fn drainDisconnect(vtab: ?*c.sqlite3_vtab) callconv(.c) c_int {
    const table: *DrainTable = @fieldParentPtr("base", vtab.?);
    if (table.base.zErrMsg) |msg| c.sqlite3_free(msg);
    std.heap.c_allocator.destroy(table);
    return c.SQLITE_OK;
}

fn drainOpen(vtab: ?*c.sqlite3_vtab, pp_cursor: [*c]?*c.sqlite3_vtab_cursor) callconv(.c) c_int {
    const cursor = std.heap.c_allocator.create(DrainCursor) catch return c.SQLITE_NOMEM;
    cursor.* = .{ .base = .{ .pVtab = vtab } };
    pp_cursor.* = &cursor.base;
    return c.SQLITE_OK;
}

fn drainClose(cursor: ?*c.sqlite3_vtab_cursor) callconv(.c) c_int {
    const cur: *DrainCursor = @fieldParentPtr("base", cursor.?);
    cur.release();
    std.heap.c_allocator.destroy(cur);
    return c.SQLITE_OK;
}

/// Move the table's buffered keys into the cursor.
fn drainFilter(
    cursor: ?*c.sqlite3_vtab_cursor,
    idx_num: c_int,
    idx_str: [*c]const u8,
    argc: c_int,
    argv: [*c]?*c.sqlite3_value,
) callconv(.c) c_int {
    _ = idx_num;
    _ = idx_str;
    _ = argc;
    const cur: *DrainCursor = @fieldParentPtr("base", cursor.?);
    cur.release();
    const table: *DrainTable = @fieldParentPtr("base", @as(*c.sqlite3_vtab, @ptrCast(cur.base.pVtab)));
    var err: [*c]const u8 = null;
    const found = lookup(table.slot, argv[0], argv[1], &err) orelse {
        if (table.base.zErrMsg) |msg| c.sqlite3_free(msg);
        table.base.zErrMsg = c.sqlite3_mprintf("%s", err);
        return c.SQLITE_ERROR;
    };
    const capture, const t = found;
    cur.allocator = capture.allocator;
    cur.key = t.key;
    cur.rows = t.keyCount();
    cur.rowids = t.rowids;
    cur.values = t.values;
    t.rowids = .empty;
    t.values = .empty;
    return c.SQLITE_OK;
}

fn drainNext(cursor: ?*c.sqlite3_vtab_cursor) callconv(.c) c_int {
    const cur: *DrainCursor = @fieldParentPtr("base", cursor.?);
    cur.row += 1;
    return c.SQLITE_OK;
}

fn drainEof(cursor: ?*c.sqlite3_vtab_cursor) callconv(.c) c_int {
    const cur: *DrainCursor = @fieldParentPtr("base", cursor.?);
    return @intFromBool(cur.row >= cur.rows);
}

fn drainColumn(cursor: ?*c.sqlite3_vtab_cursor, ctx: ?*c.sqlite3_context, column: c_int) callconv(.c) c_int {
    const cur: *DrainCursor = @fieldParentPtr("base", cursor.?);
    const i: usize = @intCast(column);
    if (i >= cur.key.len) {
        c.sqlite3_result_null(ctx);
    } else if (cur.key.rowid) {
        c.sqlite3_result_int64(ctx, cur.rowids.items[cur.row]);
    } else {
        c.sqlite3_result_value(ctx, cur.values.items[cur.row * cur.key.len + i]);
    }
    return c.SQLITE_OK;
}

fn drainRowid(cursor: ?*c.sqlite3_vtab_cursor, rowid: [*c]c.sqlite3_int64) callconv(.c) c_int {
    const cur: *DrainCursor = @fieldParentPtr("base", cursor.?);
    rowid.* = @intCast(cur.row + 1);
    return c.SQLITE_OK;
}

// ------------------------------------------------------------- triggers

/// Where captured keys go. Every capture trigger body runs `prelude`, then
/// statements of the form
/// `<insert> select <key columns><extra> [from _zova_ct_drain(...)] where <cond> <suffix>;`
/// The insert's columns take the key columns, in key order, then `extra`.
/// `extra` must not add FROM terms (use scalar subqueries): a drain read
/// more than once would see an empty buffer.
pub const Sink = struct {
    /// Statements run first in every capture trigger, each ending in `;`.
    prelude: []const u8 = "",
    /// `insert into <table>(<columns>)`.
    insert: []const u8,
    /// Select-list expressions after the key columns, starting with `, `.
    extra: []const u8 = "",
    /// Text after the WHERE clause, such as an ON CONFLICT clause.
    suffix: []const u8 = "",
};

const trigger_suffixes = [_][]const u8{ "i", "u", "d", "pi", "pu" };

/// Create the capture triggers of `schema.table`, writing through `sink`,
/// as the table's newest triggers (an existing set is dropped first). Run in
/// the caller's transaction: once per database, and again when a user
/// trigger on the table is newer (`checkTriggers`).
pub fn installTriggers(allocator: std.mem.Allocator, db: *sqlite.Database, schema: []const u8, table: []const u8, sink: Sink) Error!void {
    try dropTriggers(allocator, db, schema, table);
    return writeTriggers(allocator, db, schema, table, sink) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => |e| e,
    };
}

fn writeTriggers(allocator: std.mem.Allocator, db: *sqlite.Database, schema: []const u8, table: []const u8, sink: Sink) (Error || error{WriteFailed})!void {
    const key = try Key.read(db, schema, table);
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    if (!key.rowid) {
        var sql_buf: [512]u8 = undefined;
        var stmt = try prepare(db, &sql_buf, "select name from pragma_table_xinfo(?1, ?2) where pk > 0 order by pk", .{});
        defer stmt.deinit();
        try stmt.bindText(1, table);
        try stmt.bindText(2, schema);
        while (try stmt.step() == .row) {
            const name = try quoteIdent(allocator, stmt.columnText(0));
            errdefer allocator.free(name);
            try names.append(allocator, name);
        }
    }

    var a: std.Io.Writer.Allocating = .init(allocator);
    defer a.deinit();
    const w = &a.writer;
    const s = try quoteIdent(allocator, schema);
    defer allocator.free(s);
    const t = try quoteIdent(allocator, table);
    defer allocator.free(t);
    const ls = try quoteLiteral(allocator, schema);
    defer allocator.free(ls);
    const lt = try quoteLiteral(allocator, table);
    defer allocator.free(lt);

    const Gen = struct {
        w: *std.Io.Writer,
        key: Key,
        names: []const []const u8,
        sink: Sink,
        ls: []const u8,
        lt: []const u8,

        fn keys(g: @This(), prefix: []const u8) !void {
            if (g.key.rowid) return g.w.print("{s}.rowid", .{prefix});
            for (g.names, 0..) |n, i| try g.w.print("{s}{s}.{s}", .{ if (i == 0) "" else ", ", prefix, n });
        }

        fn row(g: @This(), prefix: []const u8, changed: bool) !void {
            try g.w.print("{s} select ", .{g.sink.insert});
            try g.keys(prefix);
            try g.w.print("{s} where ", .{g.sink.extra});
            if (!changed) {
                try g.w.writeAll("true");
            } else if (g.key.rowid) {
                try g.w.writeAll("old.rowid is not new.rowid");
            } else for (g.names, 0..) |n, i| {
                try g.w.print("{s}old.{s} is not new.{s}", .{ if (i == 0) "" else " or ", n, n });
            }
            try g.w.print(" {s};", .{g.sink.suffix});
        }

        fn drain(g: @This()) !void {
            try g.w.print("{s} select ", .{g.sink.insert});
            for (0..g.key.len) |i| try g.w.print("{s}k{d}", .{ if (i == 0) "" else ", ", i });
            try g.w.print("{s} from _zova_ct_drain({s}, {s}) where true {s};", .{ g.sink.extra, g.ls, g.lt, g.sink.suffix });
        }
    };
    const g: Gen = .{ .w = w, .key = key, .names = names.items, .sink = sink, .ls = ls, .lt = lt };

    for (trigger_suffixes) |suffix| {
        const name = try triggerName(allocator, table, suffix);
        defer allocator.free(name);
        const event = switch (suffix[suffix.len - 1]) {
            'i' => "insert",
            'u' => "update",
            else => "delete",
        };
        try w.print("create trigger {s}.{s} after {s} on {s} ", .{ s, name, event, t });
        if (suffix[0] == 'p') try w.print("when _zova_ct_pending({s}, {s}) ", .{ ls, lt });
        try w.print("begin {s} ", .{sink.prelude});
        if (suffix[0] == 'p' or suffix[0] == 'd') {
            try g.drain();
        } else {
            try g.row("new", false);
            if (suffix[0] == 'u') try g.row("old", true);
        }
        try w.writeAll(" end;\n");
    }
    try w.writeByte(0);
    const sql = a.written();
    try db.exec(sql[0 .. sql.len - 1 :0]);
}

/// Drop the capture triggers of `schema.table`.
pub fn dropTriggers(allocator: std.mem.Allocator, db: *sqlite.Database, schema: []const u8, table: []const u8) Error!void {
    const s = try quoteIdent(allocator, schema);
    defer allocator.free(s);
    for (trigger_suffixes) |suffix| {
        const name = try triggerName(allocator, table, suffix);
        defer allocator.free(name);
        const sql = try std.fmt.allocPrintSentinel(allocator, "drop trigger if exists {s}.{s}", .{ s, name }, 0);
        defer allocator.free(sql);
        try db.exec(sql);
    }
}

/// Whether the capture triggers of `schema.table` all exist and fire before
/// every other trigger on it: they are the table's newest, and no TEMP
/// trigger names the table. `error.CaptureTriggers` if not.
pub fn checkTriggers(allocator: std.mem.Allocator, db: *sqlite.Database, schema: []const u8, table: []const u8) Error!void {
    const s = try quoteIdent(allocator, schema);
    defer allocator.free(s);
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select count(*) filter (where capture), min(rowid) filter (where capture),
        \\  max(rowid) filter (where not capture),
        \\  (select count(*) from temp.sqlite_schema where type = 'trigger' and lower(tbl_name) = lower(?1) and ?7)
        \\from (select rowid, lower(name) in (lower(?2), lower(?3), lower(?4), lower(?5), lower(?6)) as capture
        \\  from {s}.sqlite_schema where type = 'trigger' and lower(tbl_name) = lower(?1))
    , .{s}, 0);
    defer allocator.free(sql);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindText(1, table);
    for (trigger_suffixes, 2..) |suffix, i| {
        const name = try std.fmt.allocPrint(allocator, "_zova_ct_{s}_{s}", .{ table, suffix });
        defer allocator.free(name);
        try stmt.bindText(@intCast(i), name);
    }
    try stmt.bindInt64(7, @intFromBool(!std.ascii.eqlIgnoreCase(schema, "temp")));
    if (try stmt.step() != .row) return error.CaptureTriggers;
    if (stmt.columnInt64(0) != trigger_suffixes.len) return error.CaptureTriggers;
    if (stmt.columnType(2) != .null and stmt.columnInt64(2) > stmt.columnInt64(1)) return error.CaptureTriggers;
    if (stmt.columnInt64(3) != 0) return error.CaptureTriggers;
}

fn triggerName(allocator: std.mem.Allocator, table: []const u8, suffix: []const u8) ![]u8 {
    const raw = try std.fmt.allocPrint(allocator, "_zova_ct_{s}_{s}", .{ table, suffix });
    defer allocator.free(raw);
    return quoteIdent(allocator, raw);
}

fn quoteIdent(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    return quote(allocator, name, '"');
}

fn quoteLiteral(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    return quote(allocator, text, '\'');
}

fn quote(allocator: std.mem.Allocator, text: []const u8, q: u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, q);
    for (text) |ch| {
        if (ch == q) try out.append(allocator, q);
        try out.append(allocator, ch);
    }
    try out.append(allocator, q);
    return out.toOwnedSlice(allocator);
}

fn prepare(db: *sqlite.Database, buffer: []u8, comptime sql: []const u8, args: anytype) sqlite.Error!sqlite.Statement {
    return db.prepare(std.fmt.bufPrintSentinel(buffer, sql, args, 0) catch return error.InvalidArgument);
}
