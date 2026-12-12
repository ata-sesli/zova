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
//! re-creates them as the newest.
//!
//! A trigger created on a tracked table later, from any connection, needs
//! the check again. A sink with `before` statements gets BEFORE triggers
//! too, and they call `_zova_ct_guard` for every row a statement changes:
//! when the connection's parsed schema changed since the last check (its
//! main or temp schema cookie moved), the guard re-reads the table's name
//! and key and re-checks the trigger order on the parsed schema, the one the
//! running statement was compiled from, and fails the statement with
//! `CaptureTriggers` if the order is broken. A statement compiled before the
//! change is re-prepared by SQLite before it runs, and a write through a
//! user trigger fires the guard of the table it writes, so no tracked row
//! changes under an unchecked trigger order.
//!
//! Triggers and the SQL functions name a table by its tag: its name for
//! `track`, a stable id for `trackTag` (change tracking, #408). The table's
//! current name is the one its `_zova_ct_<tag>_i` trigger is on, so a
//! renamed table keeps its capture.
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
    /// `revalidate`: the guard does not re-check the trigger order after a
    /// schema change.
    revalidate,
    /// `unbounded`: the per-transaction allowances never run out.
    unbounded,
    /// `no-adopt`: a lookup miss does not ask the owner to adopt newly
    /// tracked tables (`Capture.adopt`).
    no_adopt,
};

/// The per-transaction allowances of `_zova_ct_allowance` and
/// `_zova_ct_spend`.
pub const Allowance = enum(u2) {
    /// Revision summaries a floor advance may cross.
    summary_steps = 0,
    /// Log rows a reclamation may delete.
    reclaim_rows = 1,
};

extern fn zova_schema_cookies(db: ?*c.sqlite3, schema: [*:0]const u8, main_cookie: *c_int, temp_cookie: *c_int) c_int;
extern fn zova_trigger_table(db: ?*c.sqlite3, schema: [*:0]const u8, trigger: [*:0]const u8) ?[*:0]const u8;
extern fn zova_triggers_first(db: ?*c.sqlite3, schema: [*:0]const u8, table: [*:0]const u8, prefix: [*:0]const u8, count: c_int) c_int;
extern fn zova_table_key(db: ?*c.sqlite3, schema: [*:0]const u8, table: [*:0]const u8, columns: [*]c_int, count: c_int) c_int;

const Cookies = [2]c_int;

fn readCookies(db: ?*c.sqlite3, schema: [*:0]const u8) ?Cookies {
    var cookies: Cookies = undefined;
    if (zova_schema_cookies(db, schema, &cookies[0], &cookies[1]) != c.SQLITE_OK) return null;
    return cookies;
}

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
            // The statement form reads `schema` alone: the table-valued
            // `pragma_table_list` reads every attached schema, outside a
            // CWAL transaction's footprint.
            var w: std.Io.Writer = .fixed(&sql_buf);
            w.writeAll("pragma ") catch return error.InvalidArgument;
            writeIdent(&w, schema) catch return error.InvalidArgument;
            w.writeAll(".table_list(") catch return error.InvalidArgument;
            writeIdent(&w, table) catch return error.InvalidArgument;
            w.writeAll(")\x00") catch return error.InvalidArgument;
            var stmt = try db.prepare(sql_buf[0 .. w.end - 1 :0]);
            defer stmt.deinit();
            if (try stmt.step() != .row or !std.mem.eql(u8, stmt.columnText(2), "table")) return error.InvalidArgument;
            const without_rowid = stmt.columnInt64(4) != 0;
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

    /// The key of `schema.table` in the connection's parsed schema, or null
    /// for a missing table or an unsupported key. No SQL: safe in the
    /// preupdate hook and in SQL functions.
    fn parsed(db: ?*c.sqlite3, schema: [*:0]const u8, table: [*:0]const u8) ?Key {
        var key: Key = .{};
        const n = zova_table_key(db, schema, table, &key.columns, max_key_columns);
        if (n < 0) return null;
        if (n > 0) {
            key.rowid = false;
            key.len = @intCast(n);
        }
        return key;
    }
};

const Table = struct {
    schema: [:0]u8,
    name: [:0]u8,
    /// What triggers and SQL functions name the table by.
    tag: [:0]u8,
    /// How many capture triggers the table has: 5, or 8 with BEFORE guards.
    triggers: u8,
    key: Key,
    /// The schema cookies `name`, `key` and `valid` were read at.
    cookies: ?Cookies = null,
    /// `name` is the table the capture triggers are on.
    present: bool = true,
    /// The capture triggers exist and fire first.
    valid: bool = true,
    /// Statements refused by `_zova_ct_refuse` on this connection.
    refused: u64 = 0,
    /// Buffered keys: rowids for a rowid key, else `key.len` values per key.
    rowids: std.ArrayList(i64) = .empty,
    values: std.ArrayList(*c.sqlite3_value) = .empty,

    /// SQLite names are case-insensitive (ASCII): the preupdate hook gives
    /// the declared names, the triggers the names they were installed with.
    fn named(t: *const Table, schema: []const u8, table: []const u8) bool {
        return t.present and std.ascii.eqlIgnoreCase(t.name, table) and std.ascii.eqlIgnoreCase(t.schema, schema);
    }

    fn tagged(t: *const Table, schema: []const u8, tag: []const u8) bool {
        return std.ascii.eqlIgnoreCase(t.tag, tag) and std.ascii.eqlIgnoreCase(t.schema, schema);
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
        allocator.free(t.tag);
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
    /// This transaction's id for `_zova_ct_txn`: random, drawn at first use,
    /// 0 outside a transaction.
    txn: i64 = 0,
    /// Per-transaction allowances (`Allowance`) and what this transaction
    /// spent of them. Spending is never undone, ROLLBACK TO included, so
    /// retries within a transaction cannot exceed an allowance.
    allowance: [2]u32 = .{ std.math.maxInt(u32), std.math.maxInt(u32) },
    spent: [2]u32 = .{ 0, 0 },
    /// Called when a SQL function names a tag this capture does not track,
    /// before the miss fails the statement: the owner loads the tables
    /// tracked since it attached (`Tracker` adopts them). Only on a miss,
    /// so writes to tracked tables it knows and to untracked tables never
    /// run it.
    adopt: ?Adopt = null,

    pub const Adopt = struct {
        ctx: *anyopaque,
        run: *const fn (ctx: *anyopaque) void,
    };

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
        // At most one capture per connection: not the handle's tracker too.
        db.detachTracker();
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
        // None is deterministic: SQLite would evaluate a deterministic
        // function with constant arguments once per statement.
        const functions = [_]struct { [*:0]const u8, c_int, *const fn (?*c.sqlite3_context, c_int, [*c]?*c.sqlite3_value) callconv(.c) void }{
            .{ "_zova_ct_pending", 2, pendingFn },
            .{ "_zova_ct_guard", 2, guardFn },
            .{ "_zova_ct_refuse", 2, refuseFn },
            .{ "_zova_ct_txn", 0, txnFn },
            .{ "_zova_ct_allowance", 1, allowanceFn },
            .{ "_zova_ct_spend", 2, spendFn },
        };
        for (functions) |f| {
            rc = c.sqlite3_create_function_v2(db.handle, f[0], f[1], c.SQLITE_UTF8 | c.SQLITE_INNOCUOUS, slot, f[2], null, null, null);
            if (rc != c.SQLITE_OK) return mapRc(rc);
        }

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

    /// Capture `schema.table` on this connection, tagged by its name. Its
    /// triggers are installed separately (`installTriggers`), once per
    /// database, and must fire first (`checkTriggers`).
    pub fn track(self: *Capture, schema: []const u8, table: []const u8) Error!void {
        if (self.find(schema, table) != null) return;
        if (self.mutation != .trigger_order) try checkTriggers(self.allocator, self.db, schema, table);
        const key = try Key.read(self.db, schema, table);
        const t = try self.addTable(schema, table, table, trigger_suffixes.len);
        t.key = key;
        t.cookies = readCookies(self.db.handle, t.schema);
    }

    /// Capture the table whose capture triggers are tagged `tag` and number
    /// `triggers` (`installTagged`), found by its `_zova_ct_<tag>_i`
    /// trigger. Run inside a transaction, so the parsed schema is current. A
    /// table whose triggers are missing or out of order is still tracked:
    /// its guards refuse writes with `CaptureTriggers`.
    pub fn trackTag(self: *Capture, schema: []const u8, tag: []const u8, triggers: u8) Error!void {
        if (self.findTag(schema, tag) != null) return;
        const t = try self.addTable(schema, "", tag, triggers);
        const cookies = readCookies(self.db.handle, t.schema) orelse return error.InvalidArgument;
        self.refresh(t, cookies);
        if (self.lost) return error.OutOfMemory;
    }

    fn addTable(self: *Capture, schema: []const u8, name: []const u8, tag: []const u8, triggers: u8) Error!*Table {
        const t = try self.allocator.create(Table);
        errdefer self.allocator.destroy(t);
        const schema_z = try self.allocator.dupeSentinel(u8, schema, 0);
        errdefer self.allocator.free(schema_z);
        const name_z = try self.allocator.dupeSentinel(u8, name, 0);
        errdefer self.allocator.free(name_z);
        const tag_z = try self.allocator.dupeSentinel(u8, tag, 0);
        errdefer self.allocator.free(tag_z);
        t.* = .{ .schema = schema_z, .name = name_z, .tag = tag_z, .triggers = triggers, .key = .{} };
        try self.tables.append(self.allocator, t);
        return t;
    }

    pub fn untrack(self: *Capture, schema: []const u8, table: []const u8) void {
        for (self.tables.items, 0..) |t, i| {
            if (!t.named(schema, table)) continue;
            _ = self.tables.orderedRemove(i);
            t.deinit(self.allocator);
            return;
        }
    }

    pub fn untrackTag(self: *Capture, schema: []const u8, tag: []const u8) void {
        for (self.tables.items, 0..) |t, i| {
            if (!t.tagged(schema, tag)) continue;
            _ = self.tables.orderedRemove(i);
            t.deinit(self.allocator);
            return;
        }
    }

    /// Statements `_zova_ct_refuse` refused on this connection for the
    /// table tagged `tag`.
    pub fn refused(self: *Capture, schema: []const u8, tag: []const u8) u64 {
        const t = self.findTag(schema, tag) orelse return 0;
        return t.refused;
    }

    /// Whether the table tagged `tag` has its capture triggers in order, as
    /// of the last check.
    pub fn valid(self: *Capture, schema: []const u8, tag: []const u8) bool {
        const t = self.findTag(schema, tag) orelse return false;
        return t.valid;
    }

    fn find(self: *Capture, schema: []const u8, table: []const u8) ?*Table {
        for (self.tables.items) |t| {
            if (t.named(schema, table)) return t;
        }
        return null;
    }

    fn findTag(self: *Capture, schema: []const u8, tag: []const u8) ?*Table {
        for (self.tables.items) |t| {
            if (t.tagged(schema, tag)) return t;
        }
        return null;
    }

    /// Keys moved out of a table's buffer.
    pub const Taken = struct {
        allocator: std.mem.Allocator,
        /// Rowids for a rowid key, else `len` values per key.
        rowid: bool,
        len: usize,
        rowids: std.ArrayList(i64),
        values: std.ArrayList(*c.sqlite3_value),

        pub fn count(k: *const Taken) usize {
            return if (k.rowid) k.rowids.items.len else k.values.items.len / k.len;
        }

        pub fn deinit(k: *Taken) void {
            for (k.values.items) |v| c.sqlite3_value_free(v);
            k.values.deinit(k.allocator);
            k.rowids.deinit(k.allocator);
        }
    };

    /// Move the buffered keys of the table tagged `tag` out, as the drain
    /// does: for a sink that drains through its own function (`Sink.drain`).
    /// Null if the table is not tracked on this connection.
    pub fn take(self: *Capture, schema: []const u8, tag: []const u8) ?Taken {
        const t = self.findTag(schema, tag) orelse return null;
        const k: Taken = .{ .allocator = self.allocator, .rowid = t.key.rowid, .len = t.key.len, .rowids = t.rowids, .values = t.values };
        t.rowids = .empty;
        t.values = .empty;
        return k;
    }

    /// Re-read the name, key and trigger order of every table in `schema`
    /// whose cookies are not the connection's current ones. No SQL: runs in
    /// the preupdate hook and in SQL functions.
    fn refreshSchema(self: *Capture, schema: [*:0]const u8) void {
        const cookies = readCookies(self.db.handle, schema) orelse return;
        const name = std.mem.span(schema);
        for (self.tables.items) |t| {
            if (!std.ascii.eqlIgnoreCase(t.schema, name)) continue;
            if (t.cookies) |old| if (old[0] == cookies[0] and old[1] == cookies[1]) continue;
            self.refresh(t, cookies);
        }
    }

    fn refresh(self: *Capture, t: *Table, cookies: Cookies) void {
        const db = self.db.handle;
        t.cookies = cookies;
        t.valid = false;
        t.present = false;
        var trigger_buf: [256]u8 = undefined;
        const trigger = std.fmt.bufPrintSentinel(&trigger_buf, "_zova_ct_{s}_i", .{t.tag}, 0) catch return;
        var prefix_buf: [256]u8 = undefined;
        const prefix = std.fmt.bufPrintSentinel(&prefix_buf, "_zova_ct_{s}_", .{t.tag}, 0) catch return;
        // No trigger: dropped (with its table) or never created. The table
        // then matches no hook event, and its guards are gone with it.
        const current = zova_trigger_table(db, t.schema, trigger.ptr) orelse return;
        const name = std.mem.span(current);
        if (!std.mem.eql(u8, name, t.name)) {
            const copy = self.allocator.dupeSentinel(u8, name, 0) catch {
                // Fail closed: refuse writes and the commit.
                self.lost = true;
                return;
            };
            self.allocator.free(t.name);
            t.name = copy;
        }
        t.present = true;
        t.key = Key.parsed(db, t.schema, t.name) orelse return;
        t.valid = zova_triggers_first(db, t.schema, t.name, prefix.ptr, t.triggers) == 1;
    }

    /// What is left of this transaction's allowance `kind`.
    pub fn remaining(self: *const Capture, kind: Allowance) u32 {
        if (self.mutation == .unbounded) return std.math.maxInt(u32);
        const i = @backingInt(kind);
        return self.allowance[i] -| self.spent[i];
    }

    pub fn spend(self: *Capture, kind: Allowance, n: u32) void {
        const i = @backingInt(kind);
        self.spent[i] +|= n;
    }

    fn clear(self: *Capture) usize {
        var left: usize = 0;
        for (self.tables.items) |t| {
            left += t.keyCount();
            t.clear();
        }
        self.blob_write = false;
        self.lost = false;
        self.txn = 0;
        self.spent = .{ 0, 0 };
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
    // A rename or a column drop since the last check changes the names and
    // key columns to match.
    self.refreshSchema(schema);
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

/// The tracked table named by a function's (schema, tag) arguments, or an
/// error result: a connection without a capture, or one that does not track
/// the table, must not let a tracked write through.
fn lookup(slot: *Slot, schema: ?*c.sqlite3_value, table: ?*c.sqlite3_value, err: *[*c]const u8) ?struct { *Capture, *Table } {
    const capture = slot.capture orelse {
        err.* = "change capture is not attached to this connection";
        return null;
    };
    const t = capture.findTag(valueText(schema), valueText(table)) orelse adopted: {
        // A table tracked from another handle after this one attached.
        if (capture.adopt) |a| if (capture.mutation != .no_adopt) {
            a.run(a.ctx);
            if (capture.findTag(valueText(schema), valueText(table))) |t| break :adopted t;
        };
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

fn slotCapture(ctx: ?*c.sqlite3_context) ?*Capture {
    const slot: *Slot = @ptrCast(@alignCast(c.sqlite3_user_data(ctx).?));
    return slot.capture orelse {
        c.sqlite3_result_error(ctx, "change capture is not attached to this connection", -1);
        return null;
    };
}

/// `_zova_ct_guard(schema, tag)`: 1 if the table's capture triggers fire
/// first in the parsed schema the statement runs under, else the error
/// `CaptureTriggers`. Re-checks only after a schema change.
fn guardFn(ctx: ?*c.sqlite3_context, argc: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    _ = argc;
    const slot: *Slot = @ptrCast(@alignCast(c.sqlite3_user_data(ctx).?));
    var err: [*c]const u8 = null;
    const found = lookup(slot, argv[0], argv[1], &err) orelse {
        c.sqlite3_result_error(ctx, err, -1);
        return;
    };
    const capture, const t = found;
    if (capture.mutation != .revalidate) {
        const cookies = readCookies(capture.db.handle, t.schema) orelse {
            c.sqlite3_result_error(ctx, "CaptureTriggers", -1);
            return;
        };
        const old = t.cookies orelse Cookies{ -1, -1 };
        if (t.cookies == null or old[0] != cookies[0] or old[1] != cookies[1]) capture.refresh(t, cookies);
        if (!t.valid) {
            c.sqlite3_result_error(ctx, "CaptureTriggers", -1);
            return;
        }
    }
    c.sqlite3_result_int(ctx, 1);
}

/// `_zova_ct_refuse(schema, tag)`: count a statement refused for the table
/// (backpressure); returns 1.
fn refuseFn(ctx: ?*c.sqlite3_context, argc: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    _ = argc;
    const slot: *Slot = @ptrCast(@alignCast(c.sqlite3_user_data(ctx).?));
    var err: [*c]const u8 = null;
    _, const t = lookup(slot, argv[0], argv[1], &err) orelse {
        c.sqlite3_result_error(ctx, err, -1);
        return;
    };
    t.refused += 1;
    c.sqlite3_result_int(ctx, 1);
}

/// `_zova_ct_txn()`: this transaction's random nonzero id.
fn txnFn(ctx: ?*c.sqlite3_context, argc: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    _ = argc;
    _ = argv;
    const capture = slotCapture(ctx) orelse return;
    while (capture.txn == 0) c.sqlite3_randomness(@sizeOf(i64), &capture.txn);
    c.sqlite3_result_int64(ctx, capture.txn);
}

fn allowanceKind(ctx: ?*c.sqlite3_context, v: ?*c.sqlite3_value) ?usize {
    const kind = c.sqlite3_value_int64(v);
    if (kind < 0 or kind > 1) {
        c.sqlite3_result_error(ctx, "unknown allowance", -1);
        return null;
    }
    return @intCast(kind);
}

/// `_zova_ct_allowance(kind)`: what is left of this transaction's
/// allowance `kind` (`Allowance`).
fn allowanceFn(ctx: ?*c.sqlite3_context, argc: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    _ = argc;
    const capture = slotCapture(ctx) orelse return;
    const kind = allowanceKind(ctx, argv[0]) orelse return;
    c.sqlite3_result_int64(ctx, capture.remaining(@fromBackingInt(@intCast(kind))));
}

/// `_zova_ct_spend(kind, n)`: spend `n` of allowance `kind`; returns `n`.
fn spendFn(ctx: ?*c.sqlite3_context, argc: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    _ = argc;
    const capture = slotCapture(ctx) orelse return;
    const kind = allowanceKind(ctx, argv[0]) orelse return;
    const n = c.sqlite3_value_int64(argv[1]);
    if (n < 0) {
        c.sqlite3_result_error(ctx, "negative spend", -1);
        return;
    }
    capture.spend(@fromBackingInt(@intCast(kind)), @intCast(@min(n, std.math.maxInt(u32))));
    c.sqlite3_result_int64(ctx, n);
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
/// `<insert> select <open><key columns><close><extra> [from _zova_ct_drain(...)] where <cond> <suffix>;`
/// The insert's columns take the key columns, in key order, then `extra`.
/// `extra` must not add FROM terms (use scalar subqueries): a drain read
/// more than once would see an empty buffer.
pub const Sink = struct {
    /// Statements run first in every capture trigger, each ending in `;`.
    prelude: []const u8 = "",
    /// `insert into <table>(<columns>)`, or empty for a plain select.
    insert: []const u8,
    /// Text around the key columns in the select list, such as a function
    /// call: `f(` and `)`.
    open: []const u8 = "",
    close: []const u8 = "",
    /// Select-list expressions after the key columns, starting with `, `.
    extra: []const u8 = "",
    /// Text after the WHERE clause, such as an ON CONFLICT clause.
    suffix: []const u8 = "",
    /// When not empty, the statement (ending in `;`) that drains the
    /// table's buffered keys in place of the insert from `_zova_ct_drain`;
    /// it moves them out with `Capture.take`. No trigger then names a
    /// virtual table, so a connection without this module can still rename
    /// tables and columns (SQLite reparses every trigger).
    drain: []const u8 = "",
    /// When not empty, the table also gets a BEFORE INSERT, UPDATE and
    /// DELETE trigger, which run `_zova_ct_guard` for every row and then,
    /// when `before_when` holds, these statements (each ending in `;`).
    before: []const u8 = "",
    before_when: []const u8 = "true",
};

const trigger_suffixes = [_][]const u8{ "i", "u", "d", "pi", "pu" };
const guard_suffixes = [_][]const u8{ "bi", "bu", "bd" };

/// How many capture triggers a table has with BEFORE guards.
pub const guarded_trigger_count = trigger_suffixes.len + guard_suffixes.len;

/// How many capture triggers a table has with `sink`.
pub fn triggerCount(sink: Sink) u8 {
    return if (sink.before.len == 0) trigger_suffixes.len else trigger_suffixes.len + guard_suffixes.len;
}

/// Create the capture triggers of `schema.table`, writing through `sink`,
/// as the table's newest triggers (an existing set is dropped first). Run in
/// the caller's transaction: once per database, and again when a user
/// trigger on the table is newer (`checkTriggers`).
pub fn installTriggers(allocator: std.mem.Allocator, db: *sqlite.Database, schema: []const u8, table: []const u8, sink: Sink) Error!void {
    return installTagged(allocator, db, schema, table, table, sink);
}

/// `installTriggers` with the triggers and SQL function calls tagged `tag`
/// (`Capture.trackTag`).
pub fn installTagged(allocator: std.mem.Allocator, db: *sqlite.Database, schema: []const u8, table: []const u8, tag: []const u8, sink: Sink) Error!void {
    try dropTagged(allocator, db, schema, tag);
    return writeTriggers(allocator, db, schema, table, tag, sink) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => |e| e,
    };
}

fn writeTriggers(allocator: std.mem.Allocator, db: *sqlite.Database, schema: []const u8, table: []const u8, tag: []const u8, sink: Sink) (Error || error{WriteFailed})!void {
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
    const lt = try quoteLiteral(allocator, tag);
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
            try g.w.print("{s} select {s}", .{ g.sink.insert, g.sink.open });
            try g.keys(prefix);
            try g.w.print("{s}{s} where ", .{ g.sink.close, g.sink.extra });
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
            if (g.sink.drain.len != 0) return g.w.writeAll(g.sink.drain);
            try g.w.print("{s} select {s}", .{ g.sink.insert, g.sink.open });
            for (0..g.key.len) |i| try g.w.print("{s}k{d}", .{ if (i == 0) "" else ", ", i });
            try g.w.print("{s}{s} from _zova_ct_drain({s}, {s}) where true {s};", .{ g.sink.close, g.sink.extra, g.ls, g.lt, g.sink.suffix });
        }
    };
    const g: Gen = .{ .w = w, .key = key, .names = names.items, .sink = sink, .ls = ls, .lt = lt };

    if (sink.before.len != 0) for (guard_suffixes) |suffix| {
        const name = try triggerName(allocator, tag, suffix);
        defer allocator.free(name);
        const event = switch (suffix[suffix.len - 1]) {
            'i' => "insert",
            'u' => "update",
            else => "delete",
        };
        try w.print("create trigger {s}.{s} before {s} on {s} when _zova_ct_guard({s}, {s}) and ({s}) begin {s} end;\n", .{ s, name, event, t, ls, lt, sink.before_when, sink.before });
    };
    for (trigger_suffixes) |suffix| {
        const name = try triggerName(allocator, tag, suffix);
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
    return dropTagged(allocator, db, schema, table);
}

/// Drop the capture triggers tagged `tag` in `schema`.
pub fn dropTagged(allocator: std.mem.Allocator, db: *sqlite.Database, schema: []const u8, tag: []const u8) Error!void {
    const s = try quoteIdent(allocator, schema);
    defer allocator.free(s);
    for (trigger_suffixes ++ guard_suffixes) |suffix| {
        const name = try triggerName(allocator, tag, suffix);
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

/// `name` as a double-quoted SQL identifier.
fn writeIdent(w: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (name) |ch| {
        if (ch == '"') try w.writeByte('"');
        try w.writeByte(ch);
    }
    try w.writeByte('"');
}

fn prepare(db: *sqlite.Database, buffer: []u8, comptime sql: []const u8, args: anytype) sqlite.Error!sqlite.Statement {
    return db.prepare(std.fmt.bufPrintSentinel(buffer, sql, args, 0) catch return error.InvalidArgument);
}
