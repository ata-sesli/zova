//! The change-tracking accumulator (#408 C3): each tracked table's changed
//! keys, held in memory per connection and written to the log in
//! aggregate. Internal.
//!
//! The capture triggers pass every changed key to `_zova_ct_acc_add(id,
//! k0, ...)`. The table's first key in a transaction is inserted into its
//! virtual table `_zova_ct_acc_<id>` (module `_zova_ct_acc`), which joins
//! the transaction; later keys go to the buffer directly. Like FTS5's
//! pending data, the keys follow the transaction: SQLite reports
//! savepoints and statement journals to the joined table (`xSavepoint`,
//! `xRelease`, `xRollbackTo`), so the buffer follows ROLLBACK TO and failed
//! statements exactly, and transaction ends (`xCommit`, `xRollback`) clear
//! it. No trigger names the virtual table: a connection without the module
//! can still rename tables and columns (SQLite reparses every trigger), and
//! its writes to a tracked table fail on the unknown function.
//!
//! A flush writes buffered keys to the log at the transaction's revision,
//! then applies the summary and counter changes in aggregate: one counter
//! update, on which the enforcement trigger fires (once per flush, within
//! the transaction's allowance S). Flush points:
//! - `xSync`, inside COMMIT before the pager commits: every key. SQLite
//!   calls it before the commit hook, so under CWAL the write set, the
//!   markers check and a prepared transaction's page images include the
//!   flush.
//! - `xUpdate` and `xRelease`, when the innermost savepoint level's keys
//!   reach `flush_bytes`: that level's keys, which SQLite then rolls back
//!   with their writes. At `xRelease` the released level's journal is
//!   already closed, so the writes fall in its parent, where its keys
//!   now are. Never at `xSavepoint`: a flush there would run before the new
//!   statement's journal savepoint but a nested statement would open it.
//! - `flushPending`, for reads inside the writing transaction (pages,
//!   verification): every key, inside its own savepoint, keeping the keys of
//!   outer savepoint levels buffered (a later ROLLBACK TO may undo their
//!   writes but not their changes; a later flush finds them logged).
//!
//! Memory: each open savepoint level buffers below `flush_bytes` of keys
//! (one level up to twice that, after a release merges it into its parent,
//! until its next check), deduplicated by exact value (a REPLACE or repeated
//! update of one key holds it once). A flush resolves keys equal under the
//! log's collation and affinity by looking them up in the log.
//!
//! Fail-closed rules:
//! - A flush writes only `main`, and only after checking that this
//!   transaction allocated the table's revision (the state row's `txid`):
//!   that write made `main` part of the transaction's write set before CWAL
//!   took its markers, so no flush adds an unreserved member. Keys without
//!   it (a direct insert into the table) refuse the commit.
//! - A flush that fails may have written part of its changes, so the
//!   transaction can no longer commit (`xSync` fails) until it rolls back.
//! - A connection without the functions cannot write a tracked table ("no
//!   such function"); one whose tracker is detached, or that does not track
//!   the table, gets an error from the function or the table. Detaching with keys buffered
//!   leaves the transaction unable to commit.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const capture_mod = @import("change_capture.zig");

const c = sqlite.c;

pub const module_name = "_zova_ct_acc";
pub const function_name = "_zova_ct_acc_add";
pub const drain_function_name = "_zova_ct_acc_drain";
pub const enforce_function_name = "_zova_ct_acc_enforce";
pub const table_prefix = "_zova_ct_acc_";
const clientdata_key = "_zova_ct_acc";

/// Columns of `_zova_ct_state`: retained history over its budget.
pub const over_budget = "(rows_retained > key_budget or bytes_retained > byte_budget)";
/// Columns of `_zova_ct_state`: history over a hard limit, H_ret or H_rec.
pub const over_hard_limit = "(rows_retained > key_budget * retained_multiplier or bytes_retained > byte_budget * retained_multiplier" ++
    " or rows_reclaimable > key_budget * reclaimable_multiplier or bytes_reclaimable > byte_budget * reclaimable_multiplier)";

/// The innermost savepoint level's buffer size that triggers a flush.
pub const default_flush_bytes: usize = 1 << 20;
/// Buffer cost of a rowid key, and of a value key beyond its bytes.
const rowid_key_cost = 24;
const value_key_cost = 48;
/// Logical bytes of a log row beyond its key.
pub const row_overhead = 16;
/// Logical bytes of a rowid table's log row (`row_overhead` + 8).
pub const rowid_row_bytes = row_overhead + 8;

/// The logical bytes of a log row with key columns `{prefix}k0`..: 8 per
/// integer or real, the length of text or a blob, 0 for NULL, plus
/// `row_overhead`. The log stores no bytes column, so its writes do not
/// compute it; reads that need it compute it from the key.
pub fn writeRowBytes(w: *std.Io.Writer, prefix: []const u8, len: usize) !void {
    try w.print("{d}", .{row_overhead});
    for (0..len) |i| try w.print(" + (case typeof({s}k{d}) when 'integer' then 8 when 'real' then 8 when 'null' then 0 else octet_length({s}k{d}) end)", .{ prefix, i, prefix, i });
}

pub const max_columns = capture_mod.max_key_columns;

/// Test-only defects. Each must make a tracking test fail.
pub const Mutation = enum {
    none,
    /// `flush-unreserved`: a flush does not check that this transaction
    /// allocated the table's revision.
    flush_unreserved,
    /// `acc-rollback-to`: ROLLBACK TO keeps the keys it undid.
    rollback_to,
    /// `acc-rollback-to-first`: ROLLBACK TO the savepoint that began the
    /// transaction keeps the keys it undid.
    rollback_to_first,
    /// `acc-end-clear`: the end of a transaction keeps the buffer.
    end_clear,
    /// `acc-sync`: COMMIT does not flush.
    sync,
    /// `forget-outer`: a flush forgets the keys of outer savepoint levels.
    forget_outer,
    /// `unbounded-buffer`: no flush before COMMIT.
    unbounded_buffer,
    /// `acc-no-join`: a transaction's first key does not join the virtual
    /// table to the transaction.
    no_join,
    /// `acc-keep-joined`: the end of a transaction does not reset the
    /// join, so the next transaction's keys never join.
    keep_joined,
    /// `stale-vtab-cache`: removing an accumulator leaves the joined
    /// virtual table's cached registry and accumulator set.
    stale_vtab_cache,
    /// `vtab-triggers`: the capture triggers insert into the virtual table
    /// and drain from `_zova_ct_drain`, so a connection without the modules
    /// cannot rename tables or columns. Read by `Tracker.track`.
    vtab_triggers,
    /// `no-poison`: a failed flush leaves the transaction able to commit.
    no_poison,
    /// `poison-outlives`: a failed flush whose transaction SQLite rolled
    /// back refuses the next one too.
    poison_outlives,
    /// `no-read-flush`: reads inside the writing transaction do not flush.
    no_read_flush,
    /// `alias-count`: every key that names a log row moves it, also keys
    /// equal to its stored key under the log's collation and affinity.
    alias_count,
    /// `recount-at-cur`: a flush counts its rows by recounting the
    /// revision even when an earlier flush wrote rows there.
    recount_at_cur,
    /// `enforce-budget-only`: the BEFORE trigger calls
    /// `_zova_ct_acc_enforce` over a budget only, not over a hard limit
    /// alone. Read by `Tracker.track`.
    enforce_budget_only,
};

pub const Error = error{
    OutOfMemory,
    SqliteError,
    /// Keys buffered by a transaction that did not allocate the revision.
    Unreserved,
    /// A flush failed earlier in this transaction.
    Poisoned,
    Corrupt,
    /// Test fault (`Registry.fail_next_flush`, `fail_flush_after`).
    Fault,
};

/// The writing steps of a flush (`Registry.fail_flush_after`).
pub const FlushStep = enum { moves, insert, summaries, counters };

/// A buffer position: keys held and their cost.
const Pos = struct { keys: usize = 0, bytes: usize = 0 };

pub const Acc = struct {
    id: i64,
    /// The key is the rowid (`k0 integer primary key` in the log).
    rowid: bool,
    /// Key columns.
    len: u8,
    rowids: std.ArrayList(i64) = .empty,
    seen_rowids: std.AutoHashMapUnmanaged(i64, void) = .empty,
    /// Value keys, serialized (`serialize`), owned.
    values: std.ArrayList([]u8) = .empty,
    seen_values: std.StringHashMapUnmanaged(void) = .empty,
    scratch: std.ArrayList(u8) = .empty,
    end: Pos = .{},
    /// `marks[i]`: the buffer when savepoint level `i` began.
    marks: std.ArrayList(Pos) = .empty,
    /// Flush scratch: rows moved from each retained revision.
    revs: std.AutoHashMapUnmanaged(i64, [2]i64) = .empty,
    stmts: [std.enums.values(Stmt).len]?*c.sqlite3_stmt = @splat(null),
    /// Bytes of the value keys held.
    owned: usize = 0,
    /// The value keys a flush is writing: the table's rows while it runs.
    scan: []const []u8 = &.{},
    /// The virtual table joined the open transaction (`xBegin`, or an
    /// insert into it succeeded); cleared when the transaction ends.
    joined: bool = false,
    /// `insert into _zova_ct_acc_<id>(k0, ...) values (...)`: joins.
    join_stmt: ?*c.sqlite3_stmt = null,
    /// The joined virtual table caching this accumulator (`VTab.cache`).
    vtab: ?*VTab = null,

    fn deinit(acc: *Acc, a: std.mem.Allocator) void {
        for (&acc.stmts) |*s| {
            _ = c.sqlite3_finalize(s.*);
            s.* = null;
        }
        _ = c.sqlite3_finalize(acc.join_stmt);
        acc.join_stmt = null;
        acc.truncate(a, .{});
        acc.rowids.deinit(a);
        acc.seen_rowids.deinit(a);
        acc.values.deinit(a);
        acc.seen_values.deinit(a);
        acc.scratch.deinit(a);
        acc.marks.deinit(a);
        acc.revs.deinit(a);
    }

    pub fn pending(acc: *const Acc) bool {
        return acc.end.keys != 0;
    }

    /// Heap bytes the buffer holds now.
    pub fn memoryBytes(acc: *const Acc) usize {
        return acc.rowids.capacity * @sizeOf(i64) +
            acc.seen_rowids.capacity() * (@sizeOf(i64) + 1) +
            acc.values.capacity * @sizeOf([]u8) +
            acc.seen_values.capacity() * (@sizeOf([]const u8) + 1) +
            acc.owned + acc.scratch.capacity +
            acc.marks.capacity * @sizeOf(Pos) +
            acc.revs.capacity() * (@sizeOf(i64) + @sizeOf([2]i64) + 1);
    }

    /// The start of the innermost open savepoint level's keys.
    fn segmentStart(acc: *const Acc) Pos {
        return acc.marks.getLastOrNull() orelse .{};
    }

    fn segmentBytes(acc: *const Acc) usize {
        return acc.end.bytes - acc.segmentStart().bytes;
    }

    fn add(acc: *Acc, a: std.mem.Allocator, argv: []const ?*c.sqlite3_value) !void {
        if (acc.rowid) {
            if (c.sqlite3_value_type(argv[0]) != c.SQLITE_INTEGER) return error.Mismatch;
            return acc.addRowid(a, c.sqlite3_value_int64(argv[0]));
        }
        return acc.addValues(a, argv[0..acc.len]);
    }

    fn addRowid(acc: *Acc, a: std.mem.Allocator, key: i64) !void {
        {
            const gop = try acc.seen_rowids.getOrPut(a, key);
            if (gop.found_existing) return;
            acc.rowids.append(a, key) catch |err| {
                _ = acc.seen_rowids.remove(key);
                return err;
            };
            acc.end.keys += 1;
            acc.end.bytes += rowid_key_cost;
        }
    }

    fn addValues(acc: *Acc, a: std.mem.Allocator, argv: []const ?*c.sqlite3_value) !void {
        acc.scratch.clearRetainingCapacity();
        for (argv) |v| try serialize(&acc.scratch, a, v);
        const gop = try acc.seen_values.getOrPut(a, acc.scratch.items);
        if (gop.found_existing) return;
        const owned = a.dupe(u8, acc.scratch.items) catch |err| {
            acc.seen_values.removeByPtr(gop.key_ptr);
            return err;
        };
        gop.key_ptr.* = owned;
        acc.values.append(a, owned) catch |err| {
            _ = acc.seen_values.remove(owned);
            a.free(owned);
            return err;
        };
        acc.owned += owned.len;
        acc.end.keys += 1;
        acc.end.bytes += owned.len + value_key_cost;
    }

    /// Drop the keys after `to`.
    fn truncate(acc: *Acc, a: std.mem.Allocator, to: Pos) void {
        if (to.keys >= acc.end.keys) return;
        if (acc.rowid) {
            for (acc.rowids.items[to.keys..]) |k| _ = acc.seen_rowids.remove(k);
            acc.rowids.shrinkRetainingCapacity(to.keys);
        } else {
            for (acc.values.items[to.keys..]) |k| {
                _ = acc.seen_values.remove(k);
                acc.owned -= k.len;
                a.free(k);
            }
            acc.values.shrinkRetainingCapacity(to.keys);
        }
        acc.end = to;
    }

    fn clear(acc: *Acc, a: std.mem.Allocator) void {
        acc.truncate(a, .{});
        acc.marks.clearRetainingCapacity();
    }

    /// Savepoint level `i` begins. A level already recorded is another
    /// call for it: SQLite calls once per database a statement writes, and
    /// a second instance of the table (after a schema reload) joins with a
    /// call for the current level. Levels never reported began before any
    /// instance joined, with nothing buffered since: they start at the end.
    fn savepoint(acc: *Acc, a: std.mem.Allocator, i: usize) !void {
        if (i < acc.marks.items.len) return;
        try acc.marks.appendNTimes(a, acc.end, i + 1 - acc.marks.items.len);
    }

    /// Level `i` is released: its keys join its parent's.
    fn release(acc: *Acc, i: usize) void {
        if (i < acc.marks.items.len) acc.marks.shrinkRetainingCapacity(i);
    }

    /// ROLLBACK TO `level`: drop its keys; it stays open. SQLite does not
    /// count the savepoint that began the transaction and passes -1 for it:
    /// every key goes, and every level inside it ends (#851).
    fn rollbackTo(acc: *Acc, a: std.mem.Allocator, level: c_int) void {
        if (level < 0) return acc.clear(a);
        const i: usize = @intCast(level);
        if (i >= acc.marks.items.len) return;
        acc.truncate(a, acc.marks.items[i]);
        acc.marks.shrinkRetainingCapacity(i + 1);
    }
};

/// A key value: a type byte, then 8 bytes (integer, real), a 4-byte length
/// and the bytes (text, blob), or nothing (NULL).
fn serialize(out: *std.ArrayList(u8), a: std.mem.Allocator, v: ?*c.sqlite3_value) !void {
    switch (c.sqlite3_value_type(v)) {
        c.SQLITE_INTEGER => {
            const x = c.sqlite3_value_int64(v);
            try out.append(a, 1);
            try out.appendSlice(a, std.mem.asBytes(&x));
        },
        c.SQLITE_FLOAT => {
            const x = c.sqlite3_value_double(v);
            try out.append(a, 2);
            try out.appendSlice(a, std.mem.asBytes(&x));
        },
        c.SQLITE_TEXT, c.SQLITE_BLOB => |t| {
            const p: ?[*]const u8 = if (t == c.SQLITE_TEXT) c.sqlite3_value_text(v) else @ptrCast(c.sqlite3_value_blob(v));
            const n: u32 = @intCast(c.sqlite3_value_bytes(v));
            try out.append(a, if (t == c.SQLITE_TEXT) 3 else 4);
            try out.appendSlice(a, std.mem.asBytes(&n));
            if (n != 0) try out.appendSlice(a, p.?[0..n]);
        },
        else => try out.append(a, 5),
    }
}

/// Binds the columns of serialized key `key` to parameters `first`..,
/// borrowing its bytes until the statement's next step. Returns the bytes
/// read.
fn bindKey(s: *c.sqlite3_stmt, key: []const u8, len: u8, first: c_int) Error!usize {
    var at: usize = 0;
    for (0..len) |i| {
        const t = key[at];
        at += 1;
        const p = first + @as(c_int, @intCast(i));
        const rc = switch (t) {
            1, 2 => rc: {
                defer at += 8;
                break :rc if (t == 1) c.sqlite3_bind_int64(s, p, std.mem.bytesToValue(i64, key[at..][0..8])) else c.sqlite3_bind_double(s, p, std.mem.bytesToValue(f64, key[at..][0..8]));
            },
            3, 4 => rc: {
                const n = std.mem.bytesToValue(u32, key[at..][0..4]);
                const bytes = key[at + 4 ..][0..n];
                defer at += 4 + n;
                break :rc if (t == 3)
                    c.sqlite3_bind_text64(s, p, if (n == 0) "" else bytes.ptr, n, null, c.SQLITE_UTF8)
                else if (n == 0)
                    c.sqlite3_bind_zeroblob(s, p, 0)
                else
                    c.sqlite3_bind_blob64(s, p, bytes.ptr, n, null);
            },
            else => c.sqlite3_bind_null(s, p),
        };
        if (rc != c.SQLITE_OK) return error.SqliteError;
    }
    return at;
}

/// Column `i` of a serialized key, as a result, borrowing its bytes.
// badbox-ignore zig/borrowed-sql-result: only the flush's own statement sees rows, and the keys are freed after it
fn resultColumn(ctx: ?*c.sqlite3_context, key: []const u8, i: usize) void {
    var at: usize = 0;
    var col: usize = 0;
    while (true) : (col += 1) {
        const t = key[at];
        at += 1;
        const n: usize = switch (t) {
            1, 2 => 8,
            3, 4 => 4 + std.mem.bytesToValue(u32, key[at..][0..4]),
            else => 0,
        };
        if (col < i) {
            at += n;
            continue;
        }
        switch (t) {
            1 => c.sqlite3_result_int64(ctx, std.mem.bytesToValue(i64, key[at..][0..8])),
            2 => c.sqlite3_result_double(ctx, std.mem.bytesToValue(f64, key[at..][0..8])),
            3, 4 => {
                const bytes = key[at + 4 ..][0 .. n - 4];
                if (t == 3)
                    c.sqlite3_result_text64(ctx, if (bytes.len == 0) "" else bytes.ptr, bytes.len, null, c.SQLITE_UTF8)
                else if (bytes.len == 0)
                    c.sqlite3_result_zeroblob(ctx, 0)
                else
                    c.sqlite3_result_blob64(ctx, bytes.ptr, bytes.len, null);
            },
            else => c.sqlite3_result_null(ctx),
        }
        return;
    }
}

const Stmt = enum {
    kick,
    reclaim,
    hard,
    state,
    groups,
    move,
    insert,
    value_groups,
    value_move,
    value_insert,
    value_insert_returning,
    recount,
    dec,
    empty,
    add,
    counters,
};

/// What the virtual table's callbacks reach on their connection
/// (`sqlite3_set_clientdata`): the attached tracker's accumulators.
pub const Registry = struct {
    allocator: std.mem.Allocator,
    db: *c.sqlite3,
    capture: *capture_mod.Capture,
    accs: std.ArrayList(*Acc) = .empty,
    mutation: Mutation = .none,
    flush_bytes: usize = default_flush_bytes,
    /// A flush's statements are running: the savepoint callbacks they cause
    /// are theirs, nested inside the levels recorded.
    flushing: bool = false,
    /// A flush failed in this transaction: it cannot commit.
    poisoned: bool = false,
    /// Test fault: the next flush fails after writing the log rows.
    fail_next_flush: bool = false,
    /// Test fault: the next flush fails right after this step's writes.
    fail_flush_after: ?FlushStep = null,
    stats: Stats = .{},

    pub const Stats = struct {
        flushes: u64 = 0,
        /// The most heap bytes one accumulator held.
        peak_bytes: usize = 0,
    };

    /// Register the module and the registry on `db`. At most one per
    /// connection.
    pub fn attach(allocator: std.mem.Allocator, db: *c.sqlite3, capture: *capture_mod.Capture) (Error || error{InvalidArgument})!*Registry {
        const old = c.sqlite3_get_clientdata(db, clientdata_key);
        if (old != null and old != poisonMarker()) return error.InvalidArgument;
        const self = try allocator.create(Registry);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .db = db, .capture = capture, .poisoned = old != null };
        if (c.sqlite3_create_module_v2(db, module_name, &module, null, null) != c.SQLITE_OK) return error.SqliteError;
        if (c.sqlite3_create_function_v2(db, function_name, -1, c.SQLITE_UTF8 | c.SQLITE_INNOCUOUS, null, addFn, null, null, null) != c.SQLITE_OK) return error.SqliteError;
        if (c.sqlite3_create_function_v2(db, enforce_function_name, 1, c.SQLITE_UTF8 | c.SQLITE_INNOCUOUS, null, enforceFn, null, null, null) != c.SQLITE_OK) return error.SqliteError;
        if (c.sqlite3_create_function_v2(db, drain_function_name, 3, c.SQLITE_UTF8 | c.SQLITE_INNOCUOUS, null, drainFn, null, null, null) != c.SQLITE_OK) return error.SqliteError;
        if (c.sqlite3_set_clientdata(db, clientdata_key, self, null) != c.SQLITE_OK) return error.OutOfMemory;
        return self;
    }

    /// Detach. With keys buffered (a transaction is open), the
    /// transaction cannot commit: its changes would be missing from the log.
    pub fn deinit(self: *Registry) void {
        var pending = self.poisoned;
        for (self.accs.items) |acc| {
            pending = pending or acc.pending();
            self.uncache(acc);
            acc.deinit(self.allocator);
            self.allocator.destroy(acc);
        }
        self.accs.deinit(self.allocator);
        _ = c.sqlite3_set_clientdata(self.db, clientdata_key, if (pending) poisonMarker() else null, null);
        self.allocator.destroy(self);
    }

    pub fn find(self: *Registry, id: i64) ?*Acc {
        for (self.accs.items) |acc| if (acc.id == id) return acc;
        return null;
    }

    /// Buffer table `id`'s keys: a rowid key, or `len` value columns.
    pub fn add(self: *Registry, id: i64, rowid: bool, len: u8) error{OutOfMemory}!void {
        if (self.find(id) != null) return;
        try self.accs.ensureUnusedCapacity(self.allocator, 1);
        const acc = try self.allocator.create(Acc);
        acc.* = .{ .id = id, .rowid = rowid, .len = len };
        self.accs.appendAssumeCapacity(acc);
    }

    /// The joined virtual table stops caching `acc`, which is going away.
    fn uncache(self: *Registry, acc: *Acc) void {
        if (self.mutation == .stale_vtab_cache) return;
        if (acc.vtab) |t| t.cache = null;
        acc.vtab = null;
    }

    pub fn remove(self: *Registry, id: i64) void {
        for (self.accs.items, 0..) |acc, i| {
            if (acc.id != id) continue;
            _ = self.accs.orderedRemove(i);
            self.uncache(acc);
            acc.deinit(self.allocator);
            self.allocator.destroy(acc);
            return;
        }
    }

    /// Flush every buffered key, for a read inside the writing
    /// transaction, inside its own savepoint: a failure changes nothing.
    pub fn flushPending(self: *Registry) Error!void {
        if (self.mutation == .no_read_flush) return;
        if (self.poisoned) return error.Poisoned;
        for (self.accs.items) |acc| {
            if (!acc.pending()) continue;
            self.flushing = true;
            defer self.flushing = false;
            sqlite.zova_reset_schemas(self.db);
            try exec(self.db, "savepoint _zova_ct_flush");
            self.write(acc, 0) catch |err| {
                exec(self.db, "rollback to _zova_ct_flush; release _zova_ct_flush") catch self.poison();
                return err;
            };
            try exec(self.db, "release _zova_ct_flush");
            self.forget(acc);
        }
    }

    /// Refuse the rest of the transaction. If SQLite has rolled it back whole
    /// for the failure, `end` has already run for it, and the next one starts
    /// clean (#849).
    fn poison(self: *Registry) void {
        if (c.sqlite3_txn_state(self.db, "main") == c.SQLITE_TXN_WRITE or self.mutation == .poison_outlives) self.poisoned = true;
    }

    /// Flush the keys from `from` and forget the innermost level's.
    /// A failure poisons the transaction.
    fn flush(self: *Registry, acc: *Acc, from: Pos) Error!void {
        if (acc.end.keys == from.keys) return;
        self.flushing = true;
        defer self.flushing = false;
        self.write(acc, from.keys) catch |err| {
            if (self.mutation != .no_poison) self.poison();
            return err;
        };
        self.forget(acc);
    }

    fn forget(self: *Registry, acc: *Acc) void {
        acc.truncate(self.allocator, if (self.mutation == .forget_outer) .{} else acc.segmentStart());
        if (self.mutation == .forget_outer) acc.marks.clearRetainingCapacity();
    }

    fn noteMemory(self: *Registry, acc: *const Acc) void {
        self.stats.peak_bytes = @max(self.stats.peak_bytes, acc.memoryBytes());
    }

    /// `_zova_ct_acc_enforce`: whether table `acc` is still over a hard
    /// limit after enforcement and reclamation.
    fn enforce(self: *Registry, acc: *Acc) Error!bool {
        try done(try self.stmt(acc, .kick));
        if (!try self.overHardLimit(acc)) return false;
        try done(try self.stmt(acc, .reclaim));
        const reclaimed = c.sqlite3_changes64(self.db);
        self.capture.spend(.reclaim_rows, @intCast(@min(reclaimed, std.math.maxInt(u32))));
        return self.overHardLimit(acc);
    }

    fn overHardLimit(self: *Registry, acc: *Acc) Error!bool {
        const s = try self.stmt(acc, .hard);
        defer _ = c.sqlite3_reset(s);
        if (c.sqlite3_step(s) != c.SQLITE_ROW) return error.SqliteError;
        return c.sqlite3_column_int(s, 0) != 0;
    }

    fn stmt(self: *Registry, acc: *Acc, kind: Stmt) Error!*c.sqlite3_stmt {
        if (acc.stmts[@backingInt(kind)]) |s| return s;
        var a: std.Io.Writer.Allocating = .init(self.allocator);
        defer a.deinit();
        writeSql(&a.writer, kind, acc.id, acc.len) catch return error.OutOfMemory;
        a.writer.writeByte(0) catch return error.OutOfMemory;
        const sql = a.written();
        var s: ?*c.sqlite3_stmt = null;
        if (sqlite.zova_prepare(self.db, sql.ptr, @intCast(sql.len), c.SQLITE_PREPARE_PERSISTENT, &s, null) != c.SQLITE_OK) return error.SqliteError;
        acc.stmts[@backingInt(kind)] = s;
        return s.?;
    }

    /// Write keys `from..` to the log at the transaction's revision, then
    /// the summaries and, once, the counters.
    fn write(self: *Registry, acc: *Acc, from: usize) Error!void {
        self.stats.flushes += 1;
        const st = try self.stmt(acc, .state);
        if (c.sqlite3_step(st) != c.SQLITE_ROW) {
            _ = c.sqlite3_reset(st);
            return error.Corrupt;
        }
        const cur = c.sqlite3_column_int64(st, 0);
        const floor = c.sqlite3_column_int64(st, 1);
        const txid_null = c.sqlite3_column_type(st, 2) == c.SQLITE_NULL;
        const txid = c.sqlite3_column_int64(st, 2);
        // Log rows at `cur`, from earlier flushes of this transaction.
        const at_cur = c.sqlite3_column_int64(st, 4);
        // No log row outside `cur`: no key moves, the old-revision lookup
        // is skipped.
        const older = c.sqlite3_column_int64(st, 3) != at_cur;
        _ = c.sqlite3_reset(st);
        if (self.mutation != .flush_unreserved and (self.capture.txn == 0 or txid_null or txid != self.capture.txn)) return error.Unreserved;

        acc.revs.clearRetainingCapacity();
        // Rows now at `cur` (new or moved), and moved from reclaimable.
        var added: [2]i64 = .{ 0, 0 };
        var reclaimed: [2]i64 = .{ 0, 0 };
        // The log rows: `break :write` when every key moved.
        write: {
            if (acc.rowid) {
                const keys = acc.rowids.items[from..];
                // The keys of the rows to move.
                var moves: std.ArrayList(i64) = .empty;
                defer moves.deinit(self.allocator);
                const groups = try self.stmt(acc, .groups);
                if (c.sqlite3_carray_bind(groups, 1, @ptrCast(@constCast(keys.ptr)), @intCast(keys.len), c.SQLITE_CARRAY_INT64, null) != c.SQLITE_OK) return error.SqliteError;
                _ = c.sqlite3_bind_int64(groups, 2, cur);
                while (older) {
                    const rc = c.sqlite3_step(groups);
                    if (rc == c.SQLITE_DONE) break;
                    if (rc != c.SQLITE_ROW) {
                        _ = c.sqlite3_reset(groups);
                        return error.SqliteError;
                    }
                    const rev = c.sqlite3_column_int64(groups, 0);
                    try self.moved(acc, rev, floor, .{ 1, rowid_row_bytes }, &added, &reclaimed);
                    try moves.append(self.allocator, c.sqlite3_column_int64(groups, 1));
                }
                _ = c.sqlite3_reset(groups);
                // The moves, then the new rows (see `writeSql`).
                if (moves.items.len != 0) {
                    const move = try self.stmt(acc, .move);
                    _ = c.sqlite3_bind_int64(move, 2, cur);
                    for (moves.items) |k| {
                        _ = c.sqlite3_bind_int64(move, 1, k);
                        try done(move);
                        if (c.sqlite3_changes64(self.db) != 1) return error.Corrupt;
                    }
                }
                try self.faultAfter(.moves);
                // Every key moved: none is new.
                if (moves.items.len == keys.len) break :write;
                const ins = try self.stmt(acc, .insert);
                if (c.sqlite3_carray_bind(ins, 1, @ptrCast(@constCast(keys.ptr)), @intCast(keys.len), c.SQLITE_CARRAY_INT64, null) != c.SQLITE_OK) return error.SqliteError;
                _ = c.sqlite3_bind_int64(ins, 2, cur);
                try done(ins);
                const inserted = c.sqlite3_changes64(self.db);
                added[0] += inserted;
                added[1] += inserted * rowid_row_bytes;
                try self.faultAfter(.insert);
            } else {
                // The table serves the keys as rows: the old revisions of the
                // log rows they name, their moves, then the new rows.
                acc.scan = acc.values.items[from..];
                defer acc.scan = &.{};
                var moved_rows: [2]i64 = .{ 0, 0 };
                // The stored keys of the rows to move, serialized, and how many
                // rows were named by their own stored key.
                var moves: std.ArrayList(u8) = .empty;
                defer moves.deinit(self.allocator);
                var own_rows: usize = 0;
                // Each log row once. Keys are distinct exactly, so a row is
                // named once by its own stored key; other keys equal to it under
                // the log's collation and affinity name it again (rare): those
                // count once, and not at all if its own key is in the flush.
                var scan_keys: std.StringHashMapUnmanaged(void) = .empty;
                defer scan_keys.deinit(self.allocator);
                var rows_seen: std.StringHashMapUnmanaged(void) = .empty;
                defer {
                    var it = rows_seen.keyIterator();
                    while (it.next()) |k| self.allocator.free(k.*);
                    rows_seen.deinit(self.allocator);
                }
                if (older) {
                    const groups = try self.stmt(acc, .value_groups);
                    _ = c.sqlite3_bind_int64(groups, 1, cur);
                    defer _ = c.sqlite3_reset(groups);
                    while (true) {
                        const rc = c.sqlite3_step(groups);
                        if (rc == c.SQLITE_DONE) break;
                        if (rc != c.SQLITE_ROW) return error.SqliteError;
                        // The row's key values are read outside SQLite.
                        const held = sqlite.ConnectionMutex.enter(groups);
                        defer held.leave();
                        const own = self.ownKey(groups, acc.len);
                        if (self.mutation != .alias_count and !own and !try self.firstAlias(acc, groups, &scan_keys, &rows_seen)) continue;
                        if (own) own_rows += 1;
                        for (0..acc.len) |i| try serialize(&moves, self.allocator, c.sqlite3_column_value(groups, @intCast(2 + i)));
                        const rows = [2]i64{ 1, c.sqlite3_column_int64(groups, 1) };
                        moved_rows[0] += rows[0];
                        moved_rows[1] += rows[1];
                        try self.moved(acc, c.sqlite3_column_int64(groups, 0), floor, rows, &added, &reclaimed);
                    }
                }
                // Each row the lookup counted moves, once: by its stored key.
                if (moves.items.len != 0) {
                    const move = try self.stmt(acc, .value_move);
                    _ = c.sqlite3_bind_int64(move, 1, cur);
                    defer _ = c.sqlite3_clear_bindings(move);
                    var at: usize = 0;
                    while (at < moves.items.len) {
                        at += try bindKey(move, moves.items[at..], acc.len, 2);
                        try done(move);
                        if (c.sqlite3_changes64(self.db) != 1) return error.Corrupt;
                    }
                }
                try self.faultAfter(.moves);
                // Every key moved its own row: none is new.
                if (own_rows == acc.scan.len) break :write;
                // The new rows. With no row at `cur` before, the revision's
                // rows are those moved and inserted: recounted through its
                // index, cheaper than RETURNING.
                var inserted: [2]i64 = .{ 0, 0 };
                if (at_cur == 0 or self.mutation == .recount_at_cur) {
                    const ins = try self.stmt(acc, .value_insert);
                    _ = c.sqlite3_bind_int64(ins, 1, cur);
                    try done(ins);
                    const changed = c.sqlite3_changes64(self.db);
                    const recount = try self.stmt(acc, .recount);
                    _ = c.sqlite3_bind_int64(recount, 1, cur);
                    defer _ = c.sqlite3_reset(recount);
                    if (c.sqlite3_step(recount) != c.SQLITE_ROW) return error.SqliteError;
                    const written = [2]i64{ c.sqlite3_column_int64(recount, 0), c.sqlite3_column_int64(recount, 1) };
                    if (self.mutation != .recount_at_cur and written[0] != changed + moved_rows[0]) return error.Corrupt;
                    inserted = .{ written[0] - moved_rows[0], written[1] - moved_rows[1] };
                } else {
                    const ins = try self.stmt(acc, .value_insert_returning);
                    _ = c.sqlite3_bind_int64(ins, 1, cur);
                    defer _ = c.sqlite3_reset(ins);
                    while (true) {
                        const rc = c.sqlite3_step(ins);
                        if (rc == c.SQLITE_DONE) break;
                        if (rc != c.SQLITE_ROW) return error.SqliteError;
                        inserted[0] += 1;
                        inserted[1] += c.sqlite3_column_int64(ins, 0);
                    }
                }
                added[0] += inserted[0];
                added[1] += inserted[1];
                try self.faultAfter(.insert);
            }
        }
        if (self.fail_next_flush) {
            self.fail_next_flush = false;
            return error.Fault;
        }

        // Rows moved from retained revisions leave their summaries.
        var moved_retained: [2]i64 = .{ 0, 0 };
        if (acc.revs.count() != 0) {
            const dec = try self.stmt(acc, .dec);
            const empty = try self.stmt(acc, .empty);
            var it = acc.revs.iterator();
            while (it.next()) |e| {
                moved_retained[0] += e.value_ptr[0];
                moved_retained[1] += e.value_ptr[1];
                // Every row of the revision moved: its summary goes.
                _ = c.sqlite3_bind_int64(empty, 1, e.key_ptr.*);
                _ = c.sqlite3_bind_int64(empty, 2, e.value_ptr[0]);
                try done(empty);
                if (c.sqlite3_changes64(self.db) != 0) continue;
                _ = c.sqlite3_bind_int64(dec, 1, e.key_ptr.*);
                _ = c.sqlite3_bind_int64(dec, 2, e.value_ptr[0]);
                _ = c.sqlite3_bind_int64(dec, 3, e.value_ptr[1]);
                try done(dec);
            }
        }
        if (added[0] != 0) {
            const add_s = try self.stmt(acc, .add);
            _ = c.sqlite3_bind_int64(add_s, 1, cur);
            _ = c.sqlite3_bind_int64(add_s, 2, added[0]);
            _ = c.sqlite3_bind_int64(add_s, 3, added[1]);
            try done(add_s);
        }
        try self.faultAfter(.summaries);
        // Retained history grows by the new rows and those moved from
        // reclaimable; the enforcement trigger fires on this update.
        const grown = [2]i64{ added[0] - moved_retained[0], added[1] - moved_retained[1] };
        if (grown[0] != 0 or grown[1] != 0 or reclaimed[0] != 0) {
            const counters = try self.stmt(acc, .counters);
            _ = c.sqlite3_bind_int64(counters, 1, grown[0]);
            _ = c.sqlite3_bind_int64(counters, 2, grown[1]);
            _ = c.sqlite3_bind_int64(counters, 3, reclaimed[0]);
            _ = c.sqlite3_bind_int64(counters, 4, reclaimed[1]);
            try done(counters);
        }
        try self.faultAfter(.counters);
    }

    fn faultAfter(self: *Registry, step: FlushStep) Error!void {
        if (self.fail_flush_after != step) return;
        self.fail_flush_after = null;
        return error.Fault;
    }

    const Buffered = union(enum) { ok, nomem, mismatch, flush: Error };

    /// A key: a rowid, or the key columns' values.
    const Key = union(enum) { rowid: i64, values: []const ?*c.sqlite3_value };

    /// Buffer one key, then flush the innermost level's keys once they
    /// reach `flush_bytes`.
    fn buffer(self: *Registry, acc: *Acc, key: Key) Buffered {
        const added = switch (key) {
            .rowid => |r| if (acc.rowid) acc.addRowid(self.allocator, r) else error.Mismatch,
            .values => |v| if (acc.rowid) acc.add(self.allocator, v) else acc.addValues(self.allocator, v),
        };
        added catch |err| return switch (err) {
            error.OutOfMemory => .nomem,
            error.Mismatch => .mismatch,
        };
        self.noteMemory(acc);
        if (!self.flushing and self.mutation != .unbounded_buffer and acc.segmentBytes() >= self.flush_bytes) {
            self.flush(acc, acc.segmentStart()) catch |err| return .{ .flush = err };
        }
        return .ok;
    }

    /// Insert one key into the table's virtual table, which joins the
    /// transaction (`xBegin`, then `xSavepoint` for the open levels) and
    /// buffers it.
    fn join(self: *Registry, acc: *Acc, key: Key) Error!void {
        const s = acc.join_stmt orelse blk: {
            var a: std.Io.Writer.Allocating = .init(self.allocator);
            defer a.deinit();
            const w = &a.writer;
            (struct {
                fn sql(wr: *std.Io.Writer, id: i64, len: u8) !void {
                    try wr.print("insert into main." ++ table_prefix ++ "{d}(", .{id});
                    for (0..len) |i| try wr.print("{s}k{d}", .{ if (i == 0) "" else ", ", i });
                    try wr.writeAll(") values (");
                    for (0..len) |i| try wr.print("{s}?{d}", .{ if (i == 0) "" else ", ", i + 1 });
                    try wr.writeAll(")");
                    try wr.writeByte(0);
                }
            }).sql(w, acc.id, acc.len) catch return error.OutOfMemory;
            const sql = a.written();
            var prepared: ?*c.sqlite3_stmt = null;
            if (sqlite.zova_prepare(self.db, sql.ptr, @intCast(sql.len), c.SQLITE_PREPARE_PERSISTENT, &prepared, null) != c.SQLITE_OK) return error.SqliteError;
            acc.join_stmt = prepared;
            break :blk prepared.?;
        };
        switch (key) {
            .rowid => |r| _ = c.sqlite3_bind_int64(s, 1, r),
            .values => |v| for (v, 1..) |k, i| {
                _ = c.sqlite3_bind_value(s, @intCast(i), k);
            },
        }
        const rc = c.sqlite3_step(s);
        _ = c.sqlite3_reset(s);
        _ = c.sqlite3_clear_bindings(s);
        if (rc != c.SQLITE_DONE) return if (rc == c.SQLITE_NOMEM) error.OutOfMemory else error.SqliteError;
        acc.joined = true;
    }

    /// Whether a `value_groups` row's key is the log row's stored key. The
    /// caller holds the connection's mutex.
    fn ownKey(self: *Registry, row: *c.sqlite3_stmt, len: u8) bool {
        _ = self;
        for (0..len) |i| {
            if (!sameValue(c.sqlite3_column_value(row, @intCast(2 + i)), c.sqlite3_column_value(row, @intCast(2 + len + i)))) return false;
        }
        return true;
    }

    /// For a `value_groups` row whose key is not the log row's own: whether
    /// it is the first to name the row, and the row's own key is not in the
    /// flush. The caller holds the connection's mutex.
    fn firstAlias(self: *Registry, acc: *Acc, row: *c.sqlite3_stmt, scan_keys: *std.StringHashMapUnmanaged(void), rows_seen: *std.StringHashMapUnmanaged(void)) Error!bool {
        if (scan_keys.count() == 0) {
            try scan_keys.ensureTotalCapacity(self.allocator, @intCast(acc.scan.len));
            for (acc.scan) |key| scan_keys.putAssumeCapacity(key, {});
        }
        acc.scratch.clearRetainingCapacity();
        for (0..acc.len) |i| try serialize(&acc.scratch, self.allocator, c.sqlite3_column_value(row, @intCast(2 + i)));
        if (scan_keys.contains(acc.scratch.items)) return false;
        const gop = try rows_seen.getOrPut(self.allocator, acc.scratch.items);
        if (gop.found_existing) return false;
        gop.key_ptr.* = self.allocator.dupe(u8, acc.scratch.items) catch |err| {
            rows_seen.removeByPtr(gop.key_ptr);
            return err;
        };
        return true;
    }

    /// Account `rows` (count, bytes) moved from revision `rev` to the
    /// current one.
    fn moved(self: *Registry, acc: *Acc, rev: i64, floor: i64, rows: [2]i64, added: *[2]i64, reclaimed: *[2]i64) Error!void {
        added[0] += rows[0];
        added[1] += rows[1];
        if (rev <= floor) {
            reclaimed[0] += rows[0];
            reclaimed[1] += rows[1];
            return;
        }
        const gop = try acc.revs.getOrPut(self.allocator, rev);
        if (!gop.found_existing) gop.value_ptr.* = .{ 0, 0 };
        gop.value_ptr[0] += rows[0];
        gop.value_ptr[1] += rows[1];
    }
};

fn writeSql(w: *std.Io.Writer, kind: Stmt, id: i64, len: u8) !void {
    switch (kind) {
        // Enforcement for a table over budget: the enforcement trigger
        // fires on this update and spends the transaction's summary steps.
        .kick => try w.print("update main._zova_ct_state set rows_retained = rows_retained where id = {d} and " ++ over_budget, .{id}),
        // Reclamation of the oldest reclaimable rows, within the
        // transaction's allowance; the caller spends `changes()`.
        .reclaim => {
            try w.print("delete from main._zova_ct_log_{d} where (", .{id});
            try keyList(w, len);
            try w.writeAll(") in (select ");
            try keyList(w, len);
            try w.print(" from main._zova_ct_log_{d} where rev <= (select floor from main._zova_ct_state where id = {d})" ++
                " order by rev limit _zova_ct_allowance(1))", .{ id, id });
        },
        .hard => try w.print("select " ++ over_hard_limit ++ " from main._zova_ct_state where id = {d}", .{id}),
        // Log rows, and those at the current revision (its summary).
        .state => try w.print("select rev, floor, txid, rows_retained + rows_reclaimable," ++
            " coalesce((select rows from main._zova_ct_rev_{d} r where r.rev = s.rev), 0)" ++
            " from main._zova_ct_state s where id = {d}", .{ id, id }),
        .groups => try w.print("select l.rev, l.k0 from carray(?1) k join main._zova_ct_log_{d} l on l.k0 = k.value where l.rev <> ?2", .{id}),
        .dec => try w.print("update main._zova_ct_rev_{d} set rows = rows - ?2, bytes = bytes - ?3 where rev = ?1", .{id}),
        .empty => try w.print("delete from main._zova_ct_rev_{d} where rev = ?1 and rows = ?2", .{id}),
        // A flush moves the rows the old-revision lookup found, one by one
        // by stored key, then inserts the other keys. Not an upsert: OR
        // IGNORE needs no statement journal, which an upsert (or a NOT
        // NULL check that may abort) needs, and which copies every log page
        // the flush changes and spills to a temporary file over 64 KiB. A
        // flush that fails part-way fails its COMMIT or the statement that
        // triggered it, which undoes it. OR IGNORE skips only keys already
        // in the log: key columns are never NULL (`Tracker.track`).
        .move => try w.print("update or ignore main._zova_ct_log_{d} set rev = ?2 where k0 = ?1 and rev <> ?2", .{id}),
        .insert => try w.print("insert or ignore into main._zova_ct_log_{d}(k0, rev) select value, ?2 from carray(?1)", .{id}),
        .add => try w.print("insert into main._zova_ct_rev_{d}(rev, rows, bytes) values (?1, ?2, ?3)" ++
            " on conflict(rev) do update set rows = rows + excluded.rows, bytes = bytes + excluded.bytes", .{id}),
        .counters => try w.print("update main._zova_ct_state set rows_retained = rows_retained + ?1, bytes_retained = bytes_retained + ?2," ++
            " rows_reclaimable = rows_reclaimable - ?3, bytes_reclaimable = bytes_reclaimable - ?4 where id = {d}", .{id}),
        // The log rows the keys name, with the stored key and the key.
        .value_groups => {
            try w.writeAll("select l.rev, ");
            try writeRowBytes(w, "l.", len);
            for (0..len) |i| try w.print(", l.k{d}", .{i});
            for (0..len) |i| try w.print(", k.k{d}", .{i});
            try w.print(" from " ++ table_prefix ++ "{d} k cross join main._zova_ct_log_{d} l on ", .{ id, id });
            for (0..len) |i| try w.print("{s}l.k{d} = k.k{d}", .{ if (i == 0) "" else " and ", i, i });
            try w.writeAll(" where l.rev <> ?1");
        },
        .value_move => {
            try w.print("update or ignore main._zova_ct_log_{d} set rev = ?1 where", .{id});
            for (0..len) |i| try w.print(" k{d} = ?{d} and", .{ i, i + 2 });
            try w.writeAll(" rev <> ?1");
        },
        .value_insert, .value_insert_returning => {
            try w.print("insert or ignore into main._zova_ct_log_{d}(", .{id});
            try keyList(w, len);
            try w.writeAll(", rev) select ");
            try keyList(w, len);
            try w.print(", ?1 from " ++ table_prefix ++ "{d}", .{id});
            if (kind == .value_insert_returning) {
                try w.writeAll(" returning ");
                try writeRowBytes(w, "", len);
            }
        },
        // The rows at a revision, from the revision index alone.
        .recount => {
            try w.writeAll("select count(*), coalesce(sum(");
            try writeRowBytes(w, "", len);
            try w.print("), 0) from main._zova_ct_log_{d} where rev = ?1", .{id});
        },
    }
}

/// Equal values of one type, as `serialize` writes them.
fn sameValue(a: ?*c.sqlite3_value, b: ?*c.sqlite3_value) bool {
    const t = c.sqlite3_value_type(a);
    if (t != c.sqlite3_value_type(b)) return false;
    switch (t) {
        c.SQLITE_INTEGER => return c.sqlite3_value_int64(a) == c.sqlite3_value_int64(b),
        c.SQLITE_FLOAT => return @as(u64, @bitCast(c.sqlite3_value_double(a))) == @as(u64, @bitCast(c.sqlite3_value_double(b))),
        c.SQLITE_TEXT, c.SQLITE_BLOB => {
            const pa: ?[*]const u8 = if (t == c.SQLITE_TEXT) c.sqlite3_value_text(a) else @ptrCast(c.sqlite3_value_blob(a));
            const pb: ?[*]const u8 = if (t == c.SQLITE_TEXT) c.sqlite3_value_text(b) else @ptrCast(c.sqlite3_value_blob(b));
            const na: usize = @intCast(c.sqlite3_value_bytes(a));
            if (na != @as(usize, @intCast(c.sqlite3_value_bytes(b)))) return false;
            return na == 0 or std.mem.eql(u8, pa.?[0..na], pb.?[0..na]);
        },
        else => return true,
    }
}

fn keyList(w: *std.Io.Writer, len: u8) !void {
    for (0..len) |i| try w.print("{s}k{d}", .{ if (i == 0) "" else ", ", i });
}

fn done(s: *c.sqlite3_stmt) Error!void {
    const rc = c.sqlite3_step(s);
    _ = c.sqlite3_reset(s);
    if (rc != c.SQLITE_DONE and rc != c.SQLITE_ROW) return error.SqliteError;
}

fn exec(db: *c.sqlite3, sql: [*:0]const u8) Error!void {
    if (c.sqlite3_exec(db, sql, null, null, null) != c.SQLITE_OK) return error.SqliteError;
}

fn flushMessage(err: Error) [*:0]const u8 {
    return switch (err) {
        error.Unreserved => "change tracking: keys buffered without a tracked write",
        error.OutOfMemory => "out of memory",
        else => "change tracking: flush failed",
    };
}

/// A safe build found a joined table's cache out of date.
const stale_message = "change tracking: a joined table's cached state is stale";

var poison_marker: u8 = 0;

/// Clientdata left by a tracker detached with keys buffered.
fn poisonMarker() *anyopaque {
    return @ptrCast(&poison_marker);
}

// ---------------------------------------------------------- virtual table

const VTab = struct {
    base: c.sqlite3_vtab,
    db: *c.sqlite3,
    id: i64,
    /// From `xBegin` to the transaction's end: the registry and this
    /// table's accumulator, so the savepoint callbacks SQLite makes for
    /// every joined table at every statement skip the connection lookup.
    /// Cleared when the accumulator goes (`Registry.uncache`).
    cache: ?Cached = null,

    const Cached = struct { reg: *Registry, acc: *Acc };

    fn of(v: ?*c.sqlite3_vtab) *VTab {
        return @fieldParentPtr("base", v.?);
    }

    fn fail(t: *VTab, msg: []const u8) c_int {
        if (t.base.zErrMsg) |m| c.sqlite3_free(m);
        t.base.zErrMsg = c.sqlite3_mprintf("%.*s", @as(c_int, @intCast(msg.len)), msg.ptr);
        return c.SQLITE_ERROR;
    }

    const Lookup = union(enum) { detached, poisoned, registry: *Registry };

    fn lookup(t: *VTab) Lookup {
        const p = c.sqlite3_get_clientdata(t.db, clientdata_key) orelse return .detached;
        if (p == poisonMarker()) return .poisoned;
        const reg: *Registry = @ptrCast(@alignCast(p));
        return if (reg.poisoned) .poisoned else .{ .registry = reg };
    }

    /// The registry and accumulator of a joined table, unless detached or
    /// poisoned. Safe builds check the cache against the connection's
    /// registry before using it.
    fn joinedTarget(t: *VTab) error{StaleCache}!?Cached {
        if (t.cache) |cached| {
            if (std.debug.runtime_safety and !t.cacheCurrent()) return error.StaleCache;
            return if (cached.reg.poisoned) null else cached;
        }
        const reg = switch (t.lookup()) {
            .registry => |r| r,
            else => return null,
        };
        const acc = reg.find(t.id) orelse return null;
        return .{ .reg = reg, .acc = acc };
    }

    /// Whether the cache names the connection's registry and this table's
    /// accumulator. Checked before use in safe builds only.
    fn cacheCurrent(t: *VTab) bool {
        const cached = t.cache orelse return true;
        const p = c.sqlite3_get_clientdata(t.db, clientdata_key);
        return p == @as(?*anyopaque, cached.reg) and cached.reg.find(t.id) == cached.acc;
    }

    /// Release the cache at the transaction's end.
    fn uncache(t: *VTab) void {
        if (t.cache) |cached| {
            if (!std.debug.runtime_safety or t.cacheCurrent()) cached.acc.vtab = null;
        }
        t.cache = null;
    }

    /// The registry and this table's accumulator, or an error result.
    fn target(t: *VTab, rc: *c_int) ?struct { *Registry, *Acc } {
        switch (t.lookup()) {
            .detached => rc.* = t.fail("change tracking is not attached to this connection"),
            .poisoned => rc.* = t.fail("change tracking failed in this transaction: roll it back"),
            .registry => |reg| {
                if (reg.find(t.id)) |a| return .{ reg, a };
                rc.* = t.fail("table is not tracked on this connection");
            },
        }
        return null;
    }

    fn flushFailed(t: *VTab, err: Error) c_int {
        if (err == error.OutOfMemory) return c.SQLITE_NOMEM;
        return t.fail(std.mem.span(flushMessage(err)));
    }
};

/// Rows only while a flush of the table's value keys runs (`Acc.scan`).
const Cursor = struct { base: c.sqlite3_vtab_cursor, keys: []const []u8 = &.{}, at: usize = 0 };

/// `_zova_ct_acc_<id>` in main, with no arguments.
fn connect(db: ?*c.sqlite3, aux: ?*anyopaque, argc: c_int, argv: [*c]const [*c]const u8, pp: [*c][*c]c.sqlite3_vtab, err: [*c][*c]u8) callconv(.c) c_int {
    _ = aux;
    const name = std.mem.span(argv[2]);
    const id = blk: {
        if (argc != 3 or !std.mem.eql(u8, std.mem.span(argv[1]), "main") or !std.mem.startsWith(u8, name, table_prefix)) break :blk null;
        break :blk std.fmt.parseInt(i64, name[table_prefix.len..], 10) catch null;
    } orelse {
        err.* = c.sqlite3_mprintf("%s", "_zova_ct_acc: not a change-tracking table");
        return c.SQLITE_ERROR;
    };
    const rc = c.sqlite3_declare_vtab(db, "create table x(k0, k1, k2, k3, k4, k5, k6, k7)");
    if (rc != c.SQLITE_OK) return rc;
    _ = c.sqlite3_vtab_config(db, c.SQLITE_VTAB_INNOCUOUS);
    const t = std.heap.c_allocator.create(VTab) catch return c.SQLITE_NOMEM;
    t.* = .{ .base = .{ .pModule = &module, .nRef = 0, .zErrMsg = null }, .db = db.?, .id = id };
    pp.* = &t.base;
    return c.SQLITE_OK;
}

/// Distinct from `connect`, so the module has no eponymous table.
fn create(db: ?*c.sqlite3, aux: ?*anyopaque, argc: c_int, argv: [*c]const [*c]const u8, pp: [*c][*c]c.sqlite3_vtab, err: [*c][*c]u8) callconv(.c) c_int {
    return connect(db, aux, argc, argv, pp, err);
}

fn disconnect(v: ?*c.sqlite3_vtab) callconv(.c) c_int {
    const t = VTab.of(v);
    t.uncache();
    if (t.base.zErrMsg) |m| c.sqlite3_free(m);
    std.heap.c_allocator.destroy(t);
    return c.SQLITE_OK;
}

/// A full scan, no constraint used: reads see the keys a flush is
/// writing, and no rows otherwise.
fn bestIndex(v: ?*c.sqlite3_vtab, info: ?*c.sqlite3_index_info) callconv(.c) c_int {
    _ = v;
    info.?.estimatedCost = 1000;
    info.?.estimatedRows = 1000;
    return c.SQLITE_OK;
}

fn open(v: ?*c.sqlite3_vtab, pp: [*c][*c]c.sqlite3_vtab_cursor) callconv(.c) c_int {
    const cur = std.heap.c_allocator.create(Cursor) catch return c.SQLITE_NOMEM;
    cur.* = .{ .base = .{ .pVtab = v } };
    pp.* = &cur.base;
    return c.SQLITE_OK;
}

fn close(cur: ?*c.sqlite3_vtab_cursor) callconv(.c) c_int {
    std.heap.c_allocator.destroy(@as(*Cursor, @fieldParentPtr("base", cur.?)));
    return c.SQLITE_OK;
}

fn cursorOf(cur: ?*c.sqlite3_vtab_cursor) *Cursor {
    return @fieldParentPtr("base", cur.?);
}

fn filter(cur: ?*c.sqlite3_vtab_cursor, n: c_int, s: [*c]const u8, argc: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) c_int {
    _ = .{ n, s, argc, argv };
    const k = cursorOf(cur);
    k.* = .{ .base = k.base };
    switch (VTab.of(k.base.pVtab).lookup()) {
        .registry => |reg| if (reg.flushing) {
            if (reg.find(VTab.of(k.base.pVtab).id)) |acc| k.keys = acc.scan;
        },
        else => {},
    }
    return c.SQLITE_OK;
}

fn next(cur: ?*c.sqlite3_vtab_cursor) callconv(.c) c_int {
    cursorOf(cur).at += 1;
    return c.SQLITE_OK;
}

fn eof(cur: ?*c.sqlite3_vtab_cursor) callconv(.c) c_int {
    const k = cursorOf(cur);
    return @intFromBool(k.at >= k.keys.len);
}

fn column(cur: ?*c.sqlite3_vtab_cursor, ctx: ?*c.sqlite3_context, i: c_int) callconv(.c) c_int {
    const k = cursorOf(cur);
    const key = k.keys[k.at];
    var cols: usize = 0;
    var at: usize = 0;
    while (at < key.len) : (cols += 1) {
        const t = key[at];
        at += 1 + switch (t) {
            1, 2 => @as(usize, 8),
            3, 4 => 4 + @as(usize, std.mem.bytesToValue(u32, key[at + 1 ..][0..4])),
            else => 0,
        };
    }
    if (@as(usize, @intCast(i)) < cols) resultColumn(ctx, key, @intCast(i)) else c.sqlite3_result_null(ctx);
    return c.SQLITE_OK;
}

fn rowidFn(cur: ?*c.sqlite3_vtab_cursor, r: [*c]c.sqlite3_int64) callconv(.c) c_int {
    r.* = @intCast(cursorOf(cur).at);
    return c.SQLITE_OK;
}

/// Inserts only: argv[0] NULL, argv[1] the rowid, argv[2..] k0..k7.
fn update(v: ?*c.sqlite3_vtab, argc: c_int, argv: [*c]?*c.sqlite3_value, r: [*c]c.sqlite3_int64) callconv(.c) c_int {
    const t = VTab.of(v);
    if (argc != 2 + max_columns or c.sqlite3_value_type(argv[0]) != c.SQLITE_NULL) return t.fail("change tracking: insert only");
    var rc: c_int = c.SQLITE_OK;
    const reg, const acc = t.target(&rc) orelse return rc;
    r.* = 0;
    acc.joined = true;
    // The key's own columns, serialized as `_zova_ct_acc_add` does.
    return switch (reg.buffer(acc, .{ .values = argv[2 .. 2 + acc.len] })) {
        .ok => c.SQLITE_OK,
        .nomem => c.SQLITE_NOMEM,
        .mismatch => c.SQLITE_MISMATCH,
        .flush => |err| t.flushFailed(err),
    };
}

/// The registry and table `id`'s buffer for a SQL function, or an error
/// result.
fn functionTarget(ctx: ?*c.sqlite3_context, id: ?*c.sqlite3_value) ?struct { *Registry, *Acc } {
    const db = c.sqlite3_context_db_handle(ctx);
    const p = c.sqlite3_get_clientdata(db, clientdata_key) orelse {
        c.sqlite3_result_error(ctx, "change tracking is not attached to this connection", -1);
        return null;
    };
    const reg: *Registry = @ptrCast(@alignCast(p));
    if (p == poisonMarker() or reg.poisoned) {
        c.sqlite3_result_error(ctx, "change tracking failed in this transaction: roll it back", -1);
        return null;
    }
    const acc = reg.find(c.sqlite3_value_int64(id)) orelse {
        c.sqlite3_result_error(ctx, "table is not tracked on this connection", -1);
        return null;
    };
    return .{ reg, acc };
}

/// Buffer one key for a SQL function: the transaction's first joins the
/// table's virtual table to the transaction, by inserting the key.
fn functionKey(ctx: ?*c.sqlite3_context, reg: *Registry, acc: *Acc, key: Registry.Key) bool {
    if (!acc.joined and reg.mutation != .no_join) {
        reg.join(acc, key) catch |err| {
            if (err == error.OutOfMemory) {
                c.sqlite3_result_error_nomem(ctx);
            } else {
                c.sqlite3_result_error(ctx, c.sqlite3_errmsg(reg.db), -1);
            }
            return false;
        };
        return true;
    }
    switch (reg.buffer(acc, key)) {
        .ok => return true,
        .nomem => c.sqlite3_result_error_nomem(ctx),
        .mismatch => c.sqlite3_result_error(ctx, "datatype mismatch", -1),
        .flush => |err| c.sqlite3_result_error(ctx, flushMessage(err), -1),
    }
    return false;
}

/// `_zova_ct_acc_add(id, k0, ...)`: buffer a key of table `id`.
fn addFn(ctx: ?*c.sqlite3_context, argc: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    if (argc < 2) return c.sqlite3_result_error(ctx, "change tracking: missing key", -1);
    const reg, const acc = functionTarget(ctx, argv[0]) orelse return;
    const keys = argv[1..@intCast(argc)];
    if (keys.len != acc.len) return c.sqlite3_result_error(ctx, "change tracking: wrong key columns", -1);
    if (functionKey(ctx, reg, acc, .{ .values = keys })) c.sqlite3_result_null(ctx);
}

/// `_zova_ct_acc_enforce(id)`: for a write's first statement in a
/// transaction over a budget or a hard limit (the BEFORE trigger's gate),
/// enforce the budget, then reclaim within the allowance while over a hard
/// limit. Returns 1 when still over a hard limit: the trigger refuses the
/// statement. Nested statements, cached; the refused statement's rollback
/// undoes them.
fn enforceFn(ctx: ?*c.sqlite3_context, argc: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    if (argc != 1) return c.sqlite3_result_error(ctx, "change tracking: wrong arguments", -1);
    const reg, const acc = functionTarget(ctx, argv[0]) orelse return;
    const hard = reg.enforce(acc) catch |err| {
        if (err == error.OutOfMemory) return c.sqlite3_result_error_nomem(ctx);
        c.sqlite3_result_error(ctx, c.sqlite3_errmsg(reg.db), -1);
        c.sqlite3_result_error_code(ctx, c.sqlite3_extended_errcode(reg.db));
        return;
    };
    c.sqlite3_result_int(ctx, @intFromBool(hard));
}

/// `_zova_ct_acc_drain(id, schema, tag)`: buffer the keys change capture
/// holds for table `id` (rows deleted without a delete trigger).
fn drainFn(ctx: ?*c.sqlite3_context, argc: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    if (argc != 3) return c.sqlite3_result_error(ctx, "change tracking: wrong arguments", -1);
    const reg, const acc = functionTarget(ctx, argv[0]) orelse return;
    var taken = reg.capture.take(valueText(argv[1]), valueText(argv[2])) orelse
        return c.sqlite3_result_error(ctx, "table is not tracked on this connection", -1);
    defer taken.deinit();
    if (taken.rowid != acc.rowid or (!taken.rowid and taken.len != acc.len)) return c.sqlite3_result_error(ctx, "change tracking: wrong key columns", -1);
    for (0..taken.count()) |i| {
        const key: Registry.Key = if (taken.rowid) .{ .rowid = taken.rowids.items[i] } else .{ .values = @ptrCast(taken.values.items[i * taken.len ..][0..taken.len]) };
        if (!functionKey(ctx, reg, acc, key)) return;
    }
    c.sqlite3_result_null(ctx);
}

fn valueText(v: ?*c.sqlite3_value) []const u8 {
    const p = c.sqlite3_value_text(v) orelse return "";
    return p[0..@intCast(c.sqlite3_value_bytes(v))];
}

fn begin(v: ?*c.sqlite3_vtab) callconv(.c) c_int {
    const t = VTab.of(v);
    switch (t.lookup()) {
        .registry => |reg| if (reg.find(t.id)) |acc| {
            acc.joined = true;
            t.uncache();
            t.cache = .{ .reg = reg, .acc = acc };
            acc.vtab = t;
        },
        else => {},
    }
    return c.SQLITE_OK;
}

/// COMMIT, before the pager commits and before the commit hook: write
/// every key. They stay buffered until `xCommit` or `xRollback`.
fn sync(v: ?*c.sqlite3_vtab) callconv(.c) c_int {
    const t = VTab.of(v);
    switch (t.lookup()) {
        // Detached with nothing buffered.
        .detached => return c.SQLITE_OK,
        .poisoned => return t.fail("change tracking failed in this transaction: roll it back"),
        .registry => |reg| {
            const acc = reg.find(t.id) orelse return c.SQLITE_OK;
            if (reg.mutation == .sync) return c.SQLITE_OK;
            if (!acc.pending()) return c.SQLITE_OK;
            reg.flushing = true;
            defer reg.flushing = false;
            reg.write(acc, 0) catch |err| {
                if (reg.mutation != .no_poison) reg.poison();
                return t.flushFailed(err);
            };
            return c.SQLITE_OK;
        },
    }
}

/// The transaction ended: clear the buffer and any poisoning.
fn end(v: ?*c.sqlite3_vtab) callconv(.c) c_int {
    const t = VTab.of(v);
    t.uncache();
    const p = c.sqlite3_get_clientdata(t.db, clientdata_key) orelse return c.SQLITE_OK;
    if (p == poisonMarker()) {
        _ = c.sqlite3_set_clientdata(t.db, clientdata_key, null, null);
        return c.SQLITE_OK;
    }
    const reg: *Registry = @ptrCast(@alignCast(p));
    reg.poisoned = false;
    const acc = reg.find(t.id) orelse return c.SQLITE_OK;
    if (reg.mutation != .keep_joined) acc.joined = false;
    if (reg.mutation != .end_clear) acc.clear(reg.allocator);
    return c.SQLITE_OK;
}

// SQLite passes a level below 0 only to `rollbackToFn`: the release of the
// savepoint that began the transaction is a commit.
fn savepointFn(v: ?*c.sqlite3_vtab, i: c_int) callconv(.c) c_int {
    const t = VTab.of(v);
    const found = (t.joinedTarget() catch return t.fail(stale_message)) orelse return c.SQLITE_OK;
    const reg, const acc = .{ found.reg, found.acc };
    if (reg.flushing) return c.SQLITE_OK;
    acc.savepoint(reg.allocator, @intCast(i)) catch return c.SQLITE_NOMEM;
    return c.SQLITE_OK;
}

fn releaseFn(v: ?*c.sqlite3_vtab, i: c_int) callconv(.c) c_int {
    const t = VTab.of(v);
    const found = (t.joinedTarget() catch return t.fail(stale_message)) orelse return c.SQLITE_OK;
    const reg, const acc = .{ found.reg, found.acc };
    if (reg.flushing) return c.SQLITE_OK;
    acc.release(@intCast(i));
    if (reg.mutation != .unbounded_buffer and acc.segmentBytes() >= reg.flush_bytes) {
        reg.flush(acc, acc.segmentStart()) catch |err| return t.flushFailed(err);
    }
    return c.SQLITE_OK;
}

fn rollbackToFn(v: ?*c.sqlite3_vtab, i: c_int) callconv(.c) c_int {
    const t = VTab.of(v);
    const found = (t.joinedTarget() catch return t.fail(stale_message)) orelse return c.SQLITE_OK;
    const reg, const acc = .{ found.reg, found.acc };
    if (reg.flushing or reg.mutation == .rollback_to) return c.SQLITE_OK;
    if (i < 0 and reg.mutation == .rollback_to_first) return c.SQLITE_OK;
    acc.rollbackTo(reg.allocator, i);
    return c.SQLITE_OK;
}

const module = c.sqlite3_module{
    .iVersion = 2,
    .xCreate = create,
    .xConnect = connect,
    .xBestIndex = bestIndex,
    .xDisconnect = disconnect,
    .xDestroy = disconnect,
    .xOpen = open,
    .xClose = close,
    .xFilter = filter,
    .xNext = next,
    .xEof = eof,
    .xColumn = column,
    .xRowid = rowidFn,
    .xUpdate = update,
    .xBegin = begin,
    .xSync = sync,
    .xCommit = end,
    .xRollback = end,
    .xFindFunction = null,
    .xRename = null,
    .xSavepoint = savepointFn,
    .xRelease = releaseFn,
    .xRollbackTo = rollbackToFn,
    .xShadowName = null,
    .xIntegrity = null,
};
