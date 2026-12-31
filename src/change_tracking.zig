//! Change tracking: the net-change log, its consumers and retention budgets
//! (2.0 roadmap section 7, C3, #408). The public surface (#413) is the
//! `zova.Database` tracking methods, the C ABI and the bindings;
//! `docs/change-tracking.md` documents it.
//! Change capture (`change_capture.zig`, C2) finds every changed key; this
//! module writes the keys to a durable per-table log and keeps its history
//! bounded.
//!
//! # Objects
//!
//! Tracking covers tables of `main` only. Per database, in `main`:
//! - `_zova_ct_state`: one row per tracked table. Its `id` is the table's
//!   stable tracking identity: every other object is named by it, not by the
//!   table name, so a renamed table keeps its history.
//! - `_zova_ct_consumers`: one row per consumer of a tracked table.
//!
//! Per tracked table `id`:
//! - `_zova_ct_log_<id>`: one row per changed key, with the revision of its
//!   last change. The key columns copy the table's key: the rowid, or the
//!   PRIMARY KEY columns with their types' affinities and collations.
//! - `_zova_ct_rev_<id>`: the revision summary, `(rev, rows, bytes)` for
//!   every revision above the floor.
//! - `_zova_ct_acc_<id>`: a `_zova_ct_acc` virtual table, the transaction's
//!   changed keys in memory (`change_tracking_acc.zig`). The capture
//!   triggers pass keys to `_zova_ct_acc_add`, never naming the table, so a
//!   connection without the module can still rename tables and columns.
//!   Its flushes write the log, the summary and the counters in aggregate.
//! - trigger `_zova_ct_<id>_ld` on the log keeps the reclaimable counters;
//!   `_zova_ct_<id>_e` on the state row enforces the budgets.
//! - the capture triggers `_zova_ct_<id>_{i,u,d,pi,pu,bi,bu,bd}` on the table.
//!
//! # Revisions
//!
//! The first tracked write of a transaction allocates the table's next
//! revision (`rev`, with `txid` = the transaction's `_zova_ct_txn()`); every
//! key the transaction changes is logged at that revision, when its buffer
//! flushes: at COMMIT (`xSync`, before CWAL's commit hook takes the write
//! set and checks its markers, and before a prepared transaction's page
//! images are taken), when a savepoint level's keys reach the flush
//! threshold, and before reads of the log inside the writing transaction
//! (`page`, `verify`, `physicalPages`, `status`). The state row is
//! written by every transaction that writes the table, so writers of one
//! table are serialized (under CWAL by a conflict), and
//! revisions are committed in order. `txid` is compared in SQL, so a
//! revision rolled back with ROLLBACK TO is allocated again.
//!
//! Prepared transactions (two-phase CWAL commits): a prepared transaction's
//! revision is in its member's state row, and while the member is held no
//! other transaction can write that member, so no later revision can commit
//! before it, and no acknowledgement or maintenance can run on the table
//! (both write the state row). Resolving the prepared transaction applies
//! page images, which fire no trigger: a committed prepare is captured once,
//! an aborted one never.
//!
//! # Retention
//!
//! The floor separates retained history (revisions above it; consumers can
//! read them) from reclaimable history (at or below it; no consumer can).
//! The four counters are exact and transactional. Both budgets apply to
//! retained history.
//! - Enforcement runs in the commit path: at the first tracked write of a
//!   transaction (inside that statement) and at every buffer flush that
//!   changes a counter (the enforcement trigger fires once per flush),
//!   while a counter exceeds its budget, the floor crosses at most
//!   `summary_steps` (S) summaries in the whole transaction, expiring the
//!   consumers it passes. No log row is deleted.
//! - Reclamation deletes at most `reclaim_rows` (R) log rows per
//!   transaction: on acks, maintenance, and backpressure.
//! - Backpressure: at the first tracked write of a transaction, if
//!   retained history exceeds `retained_multiplier` (H_ret) times a budget,
//!   or reclaimable history `reclaimable_multiplier` (H_rec) times a budget,
//!   the write runs the bounded cleanup and, if a limit is still exceeded,
//!   fails with `TrackingBackpressure` (RAISE(ABORT)). ABORT undoes the
//!   refused statement, including the synchronous reclamation it ran: the
//!   statement changes nothing. It does not end an explicit transaction:
//!   earlier statements and open savepoints stay, and a retry in the same
//!   transaction is refused again (its allowances are spent). So writes
//!   may stay refused until an acknowledgement or `maintain` makes
//!   progress; maintenance needs no tracked write. Overshoot stays bounded:
//!   retained history <= H_ret plus one transaction's additions.
//!
//! The allowances S and R are per transaction (`Capture.remaining`):
//! spending is never undone, by ROLLBACK TO or a failed statement, so no
//! retry within a transaction exceeds them. Counters are SQL, so they roll
//! back exactly with the rows.
//!
//! Lease and lag expiry run in acknowledgements and maintenance only.
//!
//! # Lifecycle
//!
//! - Rename: the capture triggers follow the table; the stable id keeps the
//!   history.
//! - Drop, or a rebuild that drops the table: its capture triggers go with
//!   it, and the history is orphaned. Status reports it; consumers fail with
//!   `Orphaned`; only `untrack` removes it. A new table with the same name
//!   is not tracked.
//! - Backup copies pages, history included. Salvage (`zova salvage`) copies
//!   user objects only, so a salvaged database has no tracking.
//! - `untrack` removes the triggers, history and consumers; tracking the
//!   table again gives it a new id.
//! - Every connection that writes a tracked table needs an attached
//!   `Tracker`: without one the capture triggers fail (`no such
//!   function`). Every `zova.Database` handle attaches one at open (#413),
//!   again after a commit-protocol switch. A table tracked from another
//!   handle or process after a tracker attached is adopted at the
//!   connection's next write to it: the first SQL function that misses its
//!   tag reloads the tracked tables from `_zova_ct_state` (`Capture.adopt`),
//!   only on that miss. Detaching a tracker with tracked writes buffered
//!   leaves that transaction unable to commit.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const capture_mod = @import("change_capture.zig");
const acc_mod = @import("change_tracking_acc.zig");
const schemaSqlEqual = @import("database/metadata.zig").schemaSqlEqual;

const Capture = capture_mod.Capture;
const Footprint = sqlite.Footprint;
const c = sqlite.c;

/// S: revision summaries a transaction's floor advances may cross.
pub const summary_steps: u32 = 8;
/// R: log rows a transaction may reclaim.
pub const reclaim_rows: u32 = 1024;
/// Logical bytes of a log row beyond its key. A key value counts 8 bytes
/// for an integer or real, its length for text or a blob, 0 for NULL.
pub const row_overhead = acc_mod.row_overhead;

const capture_triggers = capture_mod.guarded_trigger_count;

/// Tracking is compiled in: not in the browser build, which has no Zova
/// SQLite helpers (`zova_sqlite.c`).
pub const available = !@import("database/paths.zig").wasm_opfs;

/// The most key columns a tracked table may have.
pub const max_key_columns = capture_mod.max_key_columns;

pub const Error = capture_mod.Error || error{
    /// A tracked write found retained or reclaimable history above a hard
    /// limit after the bounded cleanup. Retryable.
    TrackingBackpressure,
    /// The consumer's position fell below the floor (`Consumer.expired`).
    Expired,
    /// The table's history was reset since the consumer registered.
    IncarnationChanged,
    NoConsumer,
    NotTracked,
    AlreadyTracked,
    /// The tracked table was dropped: its history is orphaned.
    Orphaned,
};

/// Test-only defects. Each must make a tracking test fail.
pub const Mutation = enum {
    none,
    /// `delete-counter`: reclaiming a log row leaves the reclaimable
    /// counters unchanged.
    delete_counter,
    /// `consumer-expiry`: a budget floor advance does not expire the
    /// consumers it passes.
    consumer_expiry,
    /// `ack-beyond-head`: an ack past the head revision is accepted.
    ack_beyond_head,
    /// `declared-type`: the log's key columns copy the declared type text,
    /// not its affinity.
    declared_type,
    /// `cursor-unbound`: a cursor from another tracking of the table,
    /// history incarnation or consumer registration resumes a read.
    cursor_unbound,
    /// `window-allows-orphaned`: the online index builder's window reads
    /// the history of a dropped table.
    window_allows_orphaned,
    /// `name-freed-twice`: a status that fails after it copied the table's
    /// name frees the original again (#867).
    name_freed_twice,
};

pub const Id = i64;

pub const Budgets = struct {
    /// Retained log rows (distinct changed keys).
    keys: u64,
    /// Retained logical bytes.
    bytes: u64,
    /// H_ret: the hard limit on retained history, in budgets.
    retained_multiplier: u32 = 2,
    /// H_rec: the hard limit on reclaimable history, in budgets.
    reclaimable_multiplier: u32 = 1,

    fn check(b: Budgets) Error!void {
        const limit: u64 = std.math.maxInt(i64) / 1024;
        if (b.keys == 0 or b.bytes == 0 or b.keys > limit or b.bytes > limit) return error.InvalidArgument;
        if (b.retained_multiplier == 0 or b.reclaimable_multiplier == 0) return error.InvalidArgument;
        if (b.retained_multiplier > 1024 or b.reclaimable_multiplier > 1024) return error.InvalidArgument;
    }
};

pub const ExpiryReason = enum {
    key_budget,
    byte_budget,
    lag_limit,
    lease,

    fn parse(text: []const u8) ?ExpiryReason {
        return std.meta.stringToEnum(ExpiryReason, text);
    }
};

pub const ConsumerOptions = struct {
    /// Expire when the head is more than this many revisions past the
    /// consumer's position.
    lag_limit: i64 = std.math.maxInt(i64),
    /// Expire when the last ack is older than this.
    lease_ms: i64 = std.math.maxInt(i64),
};

pub const Consumer = struct {
    name: []u8,
    /// The last revision the consumer acknowledged.
    pos: i64,
    lag: i64,
    expired: ?ExpiryReason,
    /// Registered before the table's history was last reset.
    stale: bool,
};

pub const Status = struct {
    /// The table's stable tracking id (diagnostics): a new one after an
    /// untrack and track.
    id: Id = 0,
    /// The table's current name; null when it was dropped (orphaned).
    name: ?[]u8,
    incarnation: i64,
    head: i64,
    floor: i64,
    rows_retained: i64,
    bytes_retained: i64,
    rows_reclaimable: i64,
    bytes_reclaimable: i64,
    budgets: Budgets,
    /// Over a budget with revisions left to cross: a transaction used its
    /// whole allowance S.
    enforcement_behind: bool,
    /// Over a budget with only the newest revision left: it is kept alone.
    oversized_revision: bool,
    /// Writes refused by backpressure on this connection.
    refused: u64,
    consumers: []Consumer,
    /// Pages of the log, its index and the summary (a page walk), when
    /// requested (`Tracker.physicalPages`).
    physical_pages: ?i64 = null,

    pub fn deinit(s: *Status, allocator: std.mem.Allocator) void {
        if (s.name) |n| allocator.free(n);
        for (s.consumers) |con| allocator.free(con.name);
        allocator.free(s.consumers);
    }
};

/// A consumer's place in a page sequence: the last row read.
pub const Cursor = struct {
    rev: i64,
    len: u8 = 0,
    keys: [capture_mod.max_key_columns]?*c.sqlite3_value = @splat(null),

    pub fn deinit(cur: *Cursor) void {
        for (cur.keys[0..cur.len]) |v| c.sqlite3_value_free(v);
        cur.len = 0;
    }
};

/// Log rows after a cursor, in (revision, key) order, read in the caller's
/// transaction.
pub const Page = struct {
    stmt: sqlite.Statement,
    key_len: u8,
    /// The head revision in the caller's snapshot.
    head: i64,

    pub fn deinit(p: *Page) void {
        p.stmt.deinit();
    }

    pub fn next(p: *Page) Error!bool {
        return try p.stmt.step() == .row;
    }

    pub fn rev(p: *Page) i64 {
        return p.stmt.columnInt64(0);
    }

    /// Key column `i` of the current row. Read it with `sqlite3_value_*`
    /// only while holding `hold()`.
    pub fn key(p: *Page, i: usize) ?*c.sqlite3_value {
        return c.sqlite3_column_value(p.stmt.handle, @intCast(i + 1));
    }

    /// The connection's mutex, for reading `key` values.
    pub fn hold(p: *Page) sqlite.ConnectionMutex {
        return .enter(p.stmt.handle);
    }

    /// The cursor after the current row. The caller frees it.
    pub fn cursor(p: *Page) Error!Cursor {
        var cur: Cursor = .{ .rev = p.rev() };
        errdefer cur.deinit();
        const held = p.hold();
        defer held.leave();
        for (0..p.key_len) |i| {
            cur.keys[i] = c.sqlite3_value_dup(p.key(i)) orelse return error.OutOfMemory;
            cur.len += 1;
        }
        return cur;
    }
};

pub const state_table = "_zova_ct_state";
pub const consumers_table = "_zova_ct_consumers";
/// A tracked table's log is `log_table_prefix` ++ its id: columns `k0`..
/// (the key, or `k0` the rowid) and `rev`.
pub const log_table_prefix = "_zova_ct_log_";

pub const state_schema_sql =
    \\create table _zova_ct_state(
    \\  id integer primary key autoincrement,
    \\  name text not null,
    \\  incarnation integer not null,
    \\  rev integer not null,
    \\  txid integer,
    \\  floor integer not null,
    \\  rows_retained integer not null,
    \\  bytes_retained integer not null,
    \\  rows_reclaimable integer not null,
    \\  bytes_reclaimable integer not null,
    \\  key_budget integer not null,
    \\  byte_budget integer not null,
    \\  retained_multiplier integer not null,
    \\  reclaimable_multiplier integer not null,
    \\  enf_floor integer
    \\) strict
;

pub const consumers_schema_sql =
    \\create table _zova_ct_consumers(
    \\  id integer not null,
    \\  name text not null,
    \\  incarnation integer not null,
    \\  pos integer not null,
    \\  expired text,
    \\  lag_limit integer not null,
    \\  lease_ms integer not null,
    \\  last_ack_ms integer not null,
    \\  registration integer not null,
    \\  primary key(id, name)
    \\) without rowid, strict
;

pub const Tracker = struct {
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    capture: *Capture,
    /// The tracked tables' key buffers (`change_tracking_acc.zig`).
    acc: *acc_mod.Registry,
    mutation: Mutation = .none,
    /// The copy of the connection's handle `db` points to, when the tracker
    /// owns it (`attachOwned`).
    owned_db: ?*sqlite.Database = null,

    pub const Hooks = Capture.Hooks;

    /// Attach to a Zova handle's connection (see `Capture.attachDatabase`)
    /// and load every tracked table, in place of the tracker the handle
    /// attached at open (`zova.Database.detachTracker`): the caller owns
    /// this one. Attach again after the connection is reopened, such as by
    /// a commit-protocol switch.
    pub fn attachDatabase(allocator: std.mem.Allocator, db: *zova.Database) Error!*Tracker {
        db.detachTracker();
        return attach(allocator, &db.sqlite_db, if (db.cwal_conn) |conn| .{ .cwal = conn } else .own);
    }

    /// `attach` through a copy of the connection's handle that the tracker
    /// owns: for a `zova.Database`, a value that moves after it attaches.
    pub fn attachOwned(allocator: std.mem.Allocator, db: sqlite.Database, hooks: Capture.Hooks) Error!*Tracker {
        const copy = try allocator.create(sqlite.Database);
        errdefer allocator.destroy(copy);
        copy.* = db;
        const self = try attach(allocator, copy, hooks);
        self.owned_db = copy;
        return self;
    }

    pub fn attach(allocator: std.mem.Allocator, db: *sqlite.Database, hooks: Capture.Hooks) Error!*Tracker {
        const capture = try Capture.attach(allocator, db, hooks);
        errdefer capture.deinit();
        capture.allowance = .{ summary_steps, reclaim_rows };
        const registry = acc_mod.Registry.attach(allocator, db.handle, capture) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidArgument => error.InvalidArgument,
            else => error.SqliteError,
        };
        errdefer registry.deinit();
        const self = try allocator.create(Tracker);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .db = db, .capture = capture, .acc = registry };
        try self.load();
        capture.adopt = .{ .ctx = self, .run = adoptRun };
        return self;
    }

    /// Detach. With tracked writes buffered in an open transaction, that
    /// transaction can no longer commit.
    pub fn deinit(self: *Tracker) void {
        self.acc.deinit();
        self.capture.deinit();
        const allocator = self.allocator;
        const owned = self.owned_db;
        allocator.destroy(self);
        if (owned) |o| allocator.destroy(o);
    }

    /// Write the open transaction's buffered keys to the log, so reads in
    /// it see them. Same revision, same allowances.
    fn flushPending(self: *Tracker) Error!void {
        const before = self.db.beforeRaw();
        errdefer self.db.afterRaw(before);
        self.acc.flushPending() catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt => error.Corrupt,
            else => error.SqliteError,
        };
    }

    /// Buffer table `id`'s keys on this connection, shaped like its log.
    fn loadAcc(self: *Tracker, id: Id) Error!void {
        const key_len = try self.logKeyLen(id);
        var buf: [64]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&buf, "pragma main.table_list('_zova_ct_log_{d}')", .{id}, 0) catch unreachable;
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        if (try stmt.step() != .row) return error.Corrupt;
        try self.acc.add(id, stmt.columnInt64(4) == 0, key_len);
    }

    /// Track every table registered in `_zova_ct_state`.
    fn load(self: *Tracker) Error!void {
        try self.db.beginDeclared(Footprint.readOf(0));
        errdefer self.db.rollback() catch {};
        try self.loadIds();
        try self.db.commit();
    }

    /// Track the tables registered in `_zova_ct_state` that this
    /// connection has not loaded, in the running transaction.
    fn loadIds(self: *Tracker) Error!void {
        if (!try objectExists(self.db, state_table)) return;
        var stmt = try self.db.prepare("select id from main._zova_ct_state order by id");
        defer stmt.deinit();
        while (try stmt.step() == .row) {
            const id = stmt.columnInt64(0);
            if (self.acc.find(id) != null) continue;
            try self.trackId(id);
            // Without its log the table refuses writes on this connection
            // (validation reports it).
            self.loadAcc(id) catch |err| if (err != error.Corrupt) return err;
        }
    }

    /// `Capture.adopt`: a capture trigger named a table this connection has
    /// not loaded, tracked since it attached. Runs inside the writing
    /// statement, whose transaction reads the state rows; a failure leaves
    /// the miss, which refuses the write.
    fn adoptRun(ctx: *anyopaque) void {
        const self: *Tracker = @ptrCast(@alignCast(ctx));
        self.adopt() catch {};
    }

    /// `loadIds` inside a running statement: through SQLite directly, since
    /// a wrapped statement may begin and end a statement read of its own
    /// under a commit protocol, which would end the writing statement's
    /// transaction. Reads `main` only.
    fn adopt(self: *Tracker) Error!void {
        const h = self.db.handle;
        var ids: std.ArrayList(Id) = .empty;
        defer ids.deinit(self.allocator);
        {
            var st: ?*c.sqlite3_stmt = null;
            if (sqlite.zova_prepare(h, "select id from main._zova_ct_state order by id", -1, 0, &st, null) != c.SQLITE_OK) return error.SqliteError;
            defer _ = c.sqlite3_finalize(st);
            while (true) switch (c.sqlite3_step(st)) {
                c.SQLITE_ROW => {
                    const id = c.sqlite3_column_int64(st, 0);
                    if (self.acc.find(id) == null) try ids.append(self.allocator, id);
                },
                c.SQLITE_DONE => break,
                else => return error.SqliteError,
            };
        }
        for (ids.items) |id| {
            try self.trackId(id);
            // The log's shape, as `loadAcc` reads it.
            var buf: [256]u8 = undefined;
            const sql = std.fmt.bufPrintSentinel(&buf, "select (select count(*) from pragma_table_xinfo('_zova_ct_log_{d}', 'main') where name glob 'k[0-9]')," ++
                " (select instr(lower(sql), 'without rowid') = 0 from main.sqlite_schema where type = 'table' and name = '_zova_ct_log_{d}')", .{ id, id }, 0) catch unreachable;
            var st: ?*c.sqlite3_stmt = null;
            if (sqlite.zova_prepare(h, sql.ptr, -1, 0, &st, null) != c.SQLITE_OK) return error.SqliteError;
            defer _ = c.sqlite3_finalize(st);
            if (c.sqlite3_step(st) != c.SQLITE_ROW) return error.SqliteError;
            const key_len = c.sqlite3_column_int64(st, 0);
            // Without its log the table refuses writes on this connection
            // (validation reports it).
            if (c.sqlite3_column_type(st, 1) == c.SQLITE_NULL or key_len < 1 or key_len > capture_mod.max_key_columns) continue;
            try self.acc.add(id, c.sqlite3_column_int64(st, 1) != 0, @intCast(key_len));
        }
    }

    fn trackId(self: *Tracker, id: Id) Error!void {
        var buf: [24]u8 = undefined;
        const tag = std.fmt.bufPrint(&buf, "{d}", .{id}) catch unreachable;
        try self.capture.trackTag("main", tag, capture_triggers);
    }

    /// Start tracking `main.table`: create its log and capture triggers, in
    /// one transaction. Returns the table's tracking id.
    pub fn track(self: *Tracker, table: []const u8, budgets: Budgets) Error!Id {
        try budgets.check();
        try self.db.beginDeclared(Footprint.main);
        var id: Id = 0;
        var tag_buf: [24]u8 = undefined;
        self.trackIn(table, budgets, &id) catch |err| {
            self.db.rollback() catch {};
            if (id != 0) {
                self.capture.untrackTag("main", tagOf(&tag_buf, id));
                self.acc.remove(id);
            }
            return err;
        };
        self.db.commit() catch |err| {
            self.db.rollback() catch {};
            self.capture.untrackTag("main", tagOf(&tag_buf, id));
            self.acc.remove(id);
            return err;
        };
        return id;
    }

    fn trackIn(self: *Tracker, table: []const u8, budgets: Budgets, id_out: *Id) Error!void {
        const db = self.db;
        if (std.ascii.startsWithIgnoreCase(table, "_zova_") or std.ascii.startsWithIgnoreCase(table, "sqlite_")) return error.InvalidArgument;
        // An ordinary table: not a view, virtual or shadow table. The
        // statement form names main: the table-valued `pragma_table_list`
        // reads every attached schema, outside a main-only footprint.
        var without_rowid = false;
        {
            var sql: std.Io.Writer.Allocating = .init(self.allocator);
            defer sql.deinit();
            sql.writer.writeAll("pragma main.table_list(") catch return error.OutOfMemory;
            writeIdent(&sql.writer, table) catch return error.OutOfMemory;
            sql.writer.writeAll(")") catch return error.OutOfMemory;
            const z = sql.toOwnedSliceSentinel(0) catch return error.OutOfMemory;
            defer self.allocator.free(z);
            var stmt = try db.prepare(z);
            defer stmt.deinit();
            if (try stmt.step() != .row or !std.mem.eql(u8, stmt.columnText(2), "table")) return error.InvalidArgument;
            without_rowid = stmt.columnInt64(4) != 0;
        }
        {
            var stmt = try db.prepare("select count(*) from main.sqlite_schema where type = 'trigger' and tbl_name = ?1 collate nocase and name like '\\_zova\\_ct\\_%' escape '\\'");
            defer stmt.deinit();
            try stmt.bindText(1, table);
            _ = try stmt.step();
            if (stmt.columnInt64(0) != 0) return error.AlreadyTracked;
        }
        const key = try capture_mod.Key.read(db, "main", table);
        if (!key.rowid) {
            // A rowid table's PRIMARY KEY columns accept NULL unless declared
            // NOT NULL, and a NULL key names no row.
            var stmt = try db.prepare("select count(*) from pragma_table_xinfo(?1, 'main') where pk > 0 and \"notnull\" = 0");
            defer stmt.deinit();
            try stmt.bindText(1, table);
            _ = try stmt.step();
            if (!without_rowid and stmt.columnInt64(0) != 0) return error.Unsupported;
        }

        try db.exec("create table if not exists main." ++ state_schema_sql["create table ".len..] ++ ";");
        try db.exec("create table if not exists main." ++ consumers_schema_sql["create table ".len..] ++ ";");
        {
            var stmt = try db.prepare(
                \\insert into main._zova_ct_state(name, incarnation, rev, floor, rows_retained, bytes_retained,
                \\  rows_reclaimable, bytes_reclaimable, key_budget, byte_budget, retained_multiplier, reclaimable_multiplier)
                \\values (?1, ?2, 0, 0, 0, 0, 0, 0, ?3, ?4, ?5, ?6) returning id
            );
            defer stmt.deinit();
            try stmt.bindText(1, table);
            try stmt.bindInt64(2, nonce());
            try stmt.bindInt64(3, @intCast(budgets.keys));
            try stmt.bindInt64(4, @intCast(budgets.bytes));
            try stmt.bindInt64(5, budgets.retained_multiplier);
            try stmt.bindInt64(6, budgets.reclaimable_multiplier);
            if (try stmt.step() != .row) return error.SqliteError;
            id_out.* = stmt.columnInt64(0);
            _ = try stmt.step();
        }
        const id = id_out.*;
        const columns = try self.keyColumns(table, key);
        defer freeColumns(self.allocator, columns);
        try self.createObjects(id, columns);
        try self.acc.add(id, columns.len == 0, @intCast(@max(columns.len, 1)));
        const sink = try self.sinkFor(id, columns);
        defer sink.deinit(self.allocator);
        var tag_buf: [24]u8 = undefined;
        try capture_mod.installTagged(self.allocator, db, "main", table, tagOf(&tag_buf, id), sink.sink);
        try self.trackId(id);
        if (!self.capture.valid("main", tagOf(&tag_buf, id))) return error.CaptureTriggers;
    }

    /// A key column: its name, the type the log declares (the affinity,
    /// see `keyColumns`) and its collation.
    const Column = struct { name: []u8, decl: []u8, coll: []u8 };

    fn freeColumns(allocator: std.mem.Allocator, columns: []Column) void {
        for (columns) |col| {
            allocator.free(col.name);
            allocator.free(col.decl);
            allocator.free(col.coll);
        }
        allocator.free(columns);
    }

    /// The key columns of `main.table`: empty for a rowid key.
    fn keyColumns(self: *Tracker, table: []const u8, key: capture_mod.Key) Error![]Column {
        var list: std.ArrayList(Column) = .empty;
        errdefer {
            for (list.items) |col| {
                self.allocator.free(col.name);
                self.allocator.free(col.decl);
                self.allocator.free(col.coll);
            }
            list.deinit(self.allocator);
        }
        if (key.rowid) return list.toOwnedSlice(self.allocator);
        // The log declares each key column's affinity, never the declared
        // type text: a quoted type such as "check(0)" would otherwise give
        // the log a constraint that its OR IGNORE writes silently obey, and
        // a STRICT table's ANY (no affinity) would become NUMERIC and merge
        // distinct keys such as 1 and '1'. SQLite's affinity rules, in order
        // (https://sqlite.org/datatype3.html#determination_of_column_affinity).
        var stmt = try self.db.prepare(
            \\select ti.name, case when ?2 then ti.type
            \\  when (select strict from pragma_table_list(?1) where schema = 'main') and upper(ti.type) = 'ANY' then 'blob'
            \\  when instr(upper(ti.type), 'INT') then 'integer'
            \\  when instr(upper(ti.type), 'CHAR') or instr(upper(ti.type), 'CLOB') or instr(upper(ti.type), 'TEXT') then 'text'
            \\  when ti.type = '' or instr(upper(ti.type), 'BLOB') then 'blob'
            \\  when instr(upper(ti.type), 'REAL') or instr(upper(ti.type), 'FLOA') or instr(upper(ti.type), 'DOUB') then 'real'
            \\  else 'numeric' end, xi.coll
            \\from pragma_index_list(?1, 'main') il, pragma_index_xinfo(il.name, 'main') xi, pragma_table_xinfo(?1, 'main') ti
            \\where il.origin = 'pk' and xi.key = 1 and ti.cid = xi.cid
            \\order by xi.seqno
        );
        defer stmt.deinit();
        try stmt.bindText(1, table);
        try stmt.bindInt64(2, @intFromBool(self.mutation == .declared_type));
        while (try stmt.step() == .row) {
            try list.ensureUnusedCapacity(self.allocator, 1);
            const name = try self.allocator.dupe(u8, stmt.columnText(0));
            errdefer self.allocator.free(name);
            const decl = try self.allocator.dupe(u8, stmt.columnText(1));
            errdefer self.allocator.free(decl);
            const coll = try self.allocator.dupe(u8, stmt.columnText(2));
            list.appendAssumeCapacity(.{ .name = name, .decl = decl, .coll = coll });
        }
        if (list.items.len != key.len) return error.Unsupported;
        return list.toOwnedSlice(self.allocator);
    }

    fn createObjects(self: *Tracker, id: Id, columns: []const Column) Error!void {
        var a: std.Io.Writer.Allocating = .init(self.allocator);
        defer a.deinit();
        self.objectsSql(&a.writer, id, columns) catch return error.OutOfMemory;
        a.writer.writeByte(0) catch return error.OutOfMemory;
        const sql = a.written();
        try self.db.exec(sql[0 .. sql.len - 1 :0]);
    }

    fn objectsSql(self: *Tracker, w: *std.Io.Writer, id: Id, columns: []const Column) !void {
        // The log.
        try w.print("create table main._zova_ct_log_{d}(", .{id});
        if (columns.len == 0) {
            try w.writeAll("k0 integer primary key, rev integer not null);\n");
        } else {
            for (columns, 0..) |col, i| {
                try w.print("k{d} {s} collate ", .{ i, col.decl });
                try writeIdent(w, col.coll);
                try w.writeAll(", ");
            }
            try w.writeAll("rev integer not null, primary key(");
            try keyList(w, columns.len, "");
            try w.writeAll(")) without rowid;\n");
        }
        try w.print("create index main._zova_ct_log_{d}_rev on _zova_ct_log_{d}(rev);\n", .{ id, id });
        try w.print("create table main._zova_ct_rev_{d}(rev integer primary key, rows integer not null, bytes integer not null) strict;\n", .{id});

        // The changed keys' buffer (`change_tracking_acc.zig`): its flushes
        // write the log, the summaries and the counters.
        try w.print("create virtual table main." ++ acc_mod.table_prefix ++ "{d} using " ++ acc_mod.module_name ++ ";\n", .{id});

        // Reclamation's counters.
        if (self.mutation != .delete_counter) {
            try w.print("create trigger main._zova_ct_{d}_ld after delete on _zova_ct_log_{d} begin" ++
                " update _zova_ct_state set rows_reclaimable = rows_reclaimable - 1, bytes_reclaimable = bytes_reclaimable - (", .{ id, id });
            if (columns.len == 0) try w.print("{d}", .{acc_mod.rowid_row_bytes}) else try acc_mod.writeRowBytes(w, "old.", columns.len);
            try w.print(") where id = {d}; end;\n", .{id});
        } else {
            try w.print("create trigger main._zova_ct_{d}_ld after delete on _zova_ct_log_{d} begin select 0; end;\n", .{ id, id });
        }

        // Budget enforcement: at most the transaction's remaining summary
        // steps, never the newest revision, no log row deleted.
        try w.print("create trigger main._zova_ct_{d}_e after update of rows_retained, bytes_retained on _zova_ct_state" ++
            " when new.id = {d} and (new.rows_retained > new.key_budget or new.bytes_retained > new.byte_budget) and _zova_ct_allowance(0) > 0" ++
            " and exists (select 1 from _zova_ct_rev_{d} where rev > new.floor and rev < new.rev) begin" ++
            " update _zova_ct_state set enf_floor = coalesce(" ++
            "(select min(rev) from (select rev, sum(rows) over w as cr, sum(bytes) over w as cb from" ++
            " (select rev, rows, bytes from _zova_ct_rev_{d} where rev > new.floor and rev < new.rev order by rev limit _zova_ct_allowance(0))" ++
            " window w as (order by rev)) where new.rows_retained - cr <= new.key_budget and new.bytes_retained - cb <= new.byte_budget)," ++
            " (select max(rev) from (select rev from _zova_ct_rev_{d} where rev > new.floor and rev < new.rev order by rev limit _zova_ct_allowance(0))))" ++
            " where id = {d};", .{ id, id, id, id, id, id });
        if (self.mutation != .consumer_expiry) {
            try w.print(" update _zova_ct_consumers set expired = iif(new.rows_retained > new.key_budget, 'key_budget', 'byte_budget')" ++
                " where id = {d} and expired is null and pos < (select enf_floor from _zova_ct_state where id = {d});", .{ id, id });
        }
        try w.print(" select _zova_ct_spend(0, (select count(*) from _zova_ct_rev_{d} where rev > new.floor and rev <= (select enf_floor from _zova_ct_state where id = {d})));", .{ id, id });
        try moveSql(w, id, "");
        try w.writeAll(" end;\n");
    }

    /// Move the floor to `enf_floor` (when set): counters from retained to
    /// reclaimable, crossed summaries deleted. `prefix` qualifies the
    /// tables outside a trigger.
    fn moveSql(w: *std.Io.Writer, id: Id, prefix: []const u8) !void {
        try w.print(" update {s}_zova_ct_state set" ++
            " rows_retained = rows_retained - (select coalesce(sum(rows), 0) from {s}_zova_ct_rev_{d} where rev > floor and rev <= enf_floor)," ++
            " bytes_retained = bytes_retained - (select coalesce(sum(bytes), 0) from {s}_zova_ct_rev_{d} where rev > floor and rev <= enf_floor)," ++
            " rows_reclaimable = rows_reclaimable + (select coalesce(sum(rows), 0) from {s}_zova_ct_rev_{d} where rev > floor and rev <= enf_floor)," ++
            " bytes_reclaimable = bytes_reclaimable + (select coalesce(sum(bytes), 0) from {s}_zova_ct_rev_{d} where rev > floor and rev <= enf_floor)," ++
            " floor = enf_floor, enf_floor = null where id = {d} and enf_floor is not null;", .{ prefix, prefix, id, prefix, id, prefix, id, prefix, id, id });
        try w.print(" delete from {s}_zova_ct_rev_{d} where rev <= (select floor from {s}_zova_ct_state where id = {d});", .{ prefix, id, prefix, id });
    }

    const OwnedSink = struct {
        sink: capture_mod.Sink,
        buffer: []u8,

        fn deinit(s: OwnedSink, allocator: std.mem.Allocator) void {
            allocator.free(s.buffer);
        }
    };

    fn sinkFor(self: *Tracker, id: Id, columns: []const Column) Error!OwnedSink {
        const n = @max(columns.len, 1);
        var a: std.Io.Writer.Allocating = .init(self.allocator);
        defer a.deinit();
        const w = &a.writer;
        var ends: [7]usize = undefined;
        const vtab_triggers = self.acc.mutation == .vtab_triggers;
        const budget_only = self.acc.mutation == .enforce_budget_only;
        (struct {
            fn write(wr: *std.Io.Writer, tid: Id, len: usize, e: *[7]usize, vtab: bool, only_budget: bool) !void {
                if (vtab) {
                    try wr.print("insert into " ++ acc_mod.table_prefix ++ "{d}(", .{tid});
                    try keyList(wr, len, "");
                    try wr.writeAll(")");
                }
                e[6] = wr.end;
                e[0] = wr.end;
                if (!vtab) try wr.print(acc_mod.function_name ++ "({d}, ", .{tid});
                e[1] = wr.end;
                if (!vtab) try wr.writeAll(")");
                e[2] = wr.end;
                // The transaction's revision first: the previous one is
                // no longer the newest, so enforcement may cross it.
                try wr.print(" update _zova_ct_state set rev = rev + 1, txid = _zova_ct_txn() where id = {d};", .{tid});
                // Over a budget or a hard limit, enforcement (even when this
                // transaction adds no retained row: the enforcement trigger
                // spends the transaction's summary steps), then reclamation
                // while over a hard limit, then refusal if still over one.
                // A nested statement does that work only when needed: the
                // reclamation DELETE costs a write's first statement even
                // when it deletes nothing.
                const gate: []const u8 = if (only_budget) acc_mod.over_budget else acc_mod.over_budget ++ " or " ++ acc_mod.over_hard_limit;
                try wr.print(" select _zova_ct_refuse('main', '{d}'), raise(abort, 'TrackingBackpressure') from _zova_ct_state where id = {d}" ++
                    " and case when {s} then " ++ acc_mod.enforce_function_name ++ "({d}) else 0 end;", .{ tid, tid, gate, tid });
                e[3] = wr.end;
                try wr.print("(select txid from _zova_ct_state where id = {d}) is not _zova_ct_txn()", .{tid});
                e[4] = wr.end;
                if (!vtab) try wr.print("select " ++ acc_mod.drain_function_name ++ "({d}, 'main', '{d}');", .{ tid, tid });
                e[5] = wr.end;
            }
        }).write(w, id, n, &ends, vtab_triggers, budget_only) catch return error.OutOfMemory;
        const buffer = try a.toOwnedSlice();
        return .{ .buffer = buffer, .sink = .{
            .insert = buffer[0..ends[6]],
            .open = buffer[ends[0]..ends[1]],
            .close = buffer[ends[1]..ends[2]],
            .before = buffer[ends[2]..ends[3]],
            .before_when = buffer[ends[3]..ends[4]],
            .drain = buffer[ends[4]..ends[5]],
        } };
    }

    /// Stop tracking: drop the capture triggers, the log, its summary and
    /// consumers. Also removes an orphaned table's history.
    pub fn untrack(self: *Tracker, id: Id) Error!void {
        try self.db.beginDeclared(Footprint.main);
        errdefer self.db.rollback() catch {};
        try self.requireState(id);
        var tag_buf: [24]u8 = undefined;
        const tag = tagOf(&tag_buf, id);
        try capture_mod.dropTagged(self.allocator, self.db, "main", tag);
        var buf: [1024]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&buf,
            \\drop trigger if exists main._zova_ct_{d}_e;
            \\drop table if exists main._zova_ct_acc_{d};
            \\drop table if exists main._zova_ct_log_{d};
            \\drop table if exists main._zova_ct_rev_{d};
            \\delete from main._zova_ct_consumers where id = {d};
            \\delete from main._zova_ct_state where id = {d};
        , .{ id, id, id, id, id, id }, 0) catch unreachable;
        try self.db.exec(sql);
        try self.db.commit();
        self.capture.untrackTag("main", tag);
        self.acc.remove(id);
    }

    fn requireState(self: *Tracker, id: Id) Error!void {
        if (!try objectExists(self.db, state_table)) return error.NotTracked;
        var stmt = try self.db.prepare("select 1 from main._zova_ct_state where id = ?1");
        defer stmt.deinit();
        try stmt.bindInt64(1, id);
        if (try stmt.step() != .row) return error.NotTracked;
    }

    /// The tracked table's current name, or null if it was dropped.
    fn currentName(self: *Tracker, id: Id) Error!?[]u8 {
        var stmt = try self.db.prepare("select tbl_name from main.sqlite_schema where type = 'trigger' and name = ?1");
        defer stmt.deinit();
        var name_buf: [48]u8 = undefined;
        try stmt.bindText(1, std.fmt.bufPrint(&name_buf, "_zova_ct_{d}_i", .{id}) catch unreachable);
        if (try stmt.step() != .row) return null;
        return try self.allocator.dupe(u8, stmt.columnText(0));
    }

    /// Register consumer `name` (or re-register it, clearing an expiry) at
    /// the head revision, which it returns: the consumer sees every change
    /// committed after it.
    pub fn register(self: *Tracker, id: Id, name: []const u8, options: ConsumerOptions, now_ms: i64) Error!i64 {
        if (options.lag_limit < 0 or options.lease_ms < 0) return error.InvalidArgument;
        try self.db.beginDeclared(Footprint.main);
        errdefer self.db.rollback() catch {};
        try self.requireState(id);
        if (try self.currentName(id)) |n| self.allocator.free(n) else return error.Orphaned;
        var stmt = try self.db.prepare(
            \\insert or replace into main._zova_ct_consumers(id, name, incarnation, pos, expired, lag_limit, lease_ms, last_ack_ms, registration)
            \\select id, ?2, incarnation, rev, null, ?3, ?4, ?5, ?6 from main._zova_ct_state where id = ?1
            \\returning pos
        );
        defer stmt.deinit();
        try stmt.bindInt64(1, id);
        try stmt.bindText(2, name);
        try stmt.bindInt64(3, options.lag_limit);
        try stmt.bindInt64(4, options.lease_ms);
        try stmt.bindInt64(5, now_ms);
        try stmt.bindInt64(6, nonce());
        if (try stmt.step() != .row) return error.NotTracked;
        const pos = stmt.columnInt64(0);
        _ = try stmt.step();
        try self.db.commit();
        return pos;
    }

    pub fn unregister(self: *Tracker, id: Id, name: []const u8) Error!void {
        try self.db.beginDeclared(Footprint.main);
        errdefer self.db.rollback() catch {};
        try self.removeConsumer(id, name);
        try self.db.commit();
    }

    /// `unregister` in the caller's write transaction (the online index
    /// builder's cancellation, #417): `NoConsumer` if there is none.
    pub fn removeConsumer(self: *Tracker, id: Id, name: []const u8) Error!void {
        try self.requireState(id);
        var stmt = try self.db.prepare("delete from main._zova_ct_consumers where id = ?1 and name = ?2");
        defer stmt.deinit();
        try stmt.bindInt64(1, id);
        try stmt.bindText(2, name);
        try stmt.expectDone();
        if (self.db.changes() == 0) return error.NoConsumer;
    }

    const Live = struct { pos: i64, head: i64, incarnation: i64, registration: i64 };

    /// The consumer's position, or why it cannot read; in the caller's
    /// transaction.
    fn live(self: *Tracker, id: Id, name: []const u8) Error!Live {
        if (!try objectExists(self.db, state_table)) return error.NotTracked;
        var stmt = try self.db.prepare(
            \\select c.pos, c.expired, c.incarnation = s.incarnation, s.floor, s.rev, s.incarnation, c.registration
            \\from main._zova_ct_state s left join main._zova_ct_consumers c on c.id = s.id and c.name = ?2
            \\where s.id = +?1
        );
        defer stmt.deinit();
        try stmt.bindInt64(1, id);
        try stmt.bindText(2, name);
        if (try stmt.step() != .row) return error.NotTracked;
        if (stmt.columnType(0) == .null) return error.NoConsumer;
        if (stmt.columnType(1) != .null) return error.Expired;
        if (stmt.columnInt64(2) == 0) return error.IncarnationChanged;
        const pos = stmt.columnInt64(0);
        // Defensive: a live consumer is never below the floor.
        if (pos < stmt.columnInt64(3)) return error.Expired;
        return .{ .pos = pos, .head = stmt.columnInt64(4), .incarnation = stmt.columnInt64(5), .registration = stmt.columnInt64(6) };
    }

    pub const Window = struct {
        /// The consumer's position: it has applied every change through it.
        pos: i64,
        /// The head revision in the caller's snapshot.
        head: i64,
    };

    /// The consumer's position and the head, in the caller's open
    /// transaction, for a reader of the log table itself
    /// (`log_table_prefix` ++ id, rows `rev > pos and rev <= head`): the
    /// online index builder (#412). The same refusals as `page`.
    pub fn window(self: *Tracker, id: Id, name: []const u8) Error!Window {
        try self.flushPending();
        const l = try self.live(id, name);
        if (try self.currentName(id)) |n| self.allocator.free(n) else if (self.mutation != .window_allows_orphaned) return error.Orphaned;
        return .{ .pos = l.pos, .head = l.head };
    }

    /// Why consumer `name` expired, if it did.
    pub fn expiry(self: *Tracker, id: Id, name: []const u8) Error!?ExpiryReason {
        var stmt = try self.db.prepare("select expired from main._zova_ct_consumers where id = ?1 and name = ?2");
        defer stmt.deinit();
        try stmt.bindInt64(1, id);
        try stmt.bindText(2, name);
        if (try stmt.step() != .row) return error.NoConsumer;
        if (stmt.columnType(0) == .null) return null;
        return ExpiryReason.parse(stmt.columnText(0)) orelse error.Corrupt;
    }

    /// Up to `limit` log rows after `after` (or after the consumer's
    /// position), in the caller's open transaction: read them, and the rows
    /// they name, in that same transaction.
    pub fn page(self: *Tracker, id: Id, name: []const u8, after: ?*const Cursor, limit: u32) Error!Page {
        try self.flushPending();
        const l = try self.live(id, name);
        if (try self.currentName(id)) |n| self.allocator.free(n) else return error.Orphaned;
        const key_len = try self.logKeyLen(id);
        var buf: [1024]u8 = undefined;
        var fbs: std.Io.Writer = .fixed(&buf);
        const use_cursor = if (after) |cur| cur.rev >= l.pos and cur.len == key_len else false;
        writePageSql(&fbs, id, key_len, use_cursor) catch return error.InvalidArgument;
        fbs.writeByte(0) catch return error.InvalidArgument;
        const sql = fbs.buffered();
        var stmt = try self.db.prepare(sql[0 .. sql.len - 1 :0]);
        errdefer stmt.deinit();
        try stmt.bindInt64(1, l.pos);
        try stmt.bindInt64(2, limit);
        if (use_cursor) {
            const cur = after.?;
            try stmt.bindInt64(3, cur.rev);
            for (cur.keys[0..cur.len], 4..) |v, i| {
                if (c.sqlite3_bind_value(stmt.handle, @intCast(i), v) != c.SQLITE_OK) return error.SqliteError;
            }
        }
        return .{ .stmt = stmt, .key_len = key_len, .head = l.head };
    }

    fn writePageSql(w: *std.Io.Writer, id: Id, key_len: u8, use_cursor: bool) !void {
        try w.writeAll("select rev, ");
        try keyList(w, key_len, "");
        try w.print(" from main._zova_ct_log_{d} where rev > ?1", .{id});
        if (use_cursor) {
            try w.writeAll(" and (rev, ");
            try keyList(w, key_len, "");
            try w.writeAll(") > (?3");
            for (0..key_len) |i| try w.print(", ?{d}", .{i + 4});
            try w.writeAll(")");
        }
        try w.writeAll(" order by rev, ");
        try keyList(w, key_len, "");
        try w.writeAll(" limit +?2");
    }

    /// The tracking id of `main.table`, by its current name: the table its
    /// capture triggers are on. A dropped table's history (an orphan) is
    /// found by the name it was tracked under, when no tracked table has
    /// that name now.
    pub fn idOf(self: *Tracker, table: []const u8) Error!Id {
        if (!try objectExists(self.db, state_table)) return error.NotTracked;
        var stmt = try self.db.prepare(
            \\select coalesce(
            \\  (select cast(substr(name, 10, length(name) - 11) as integer) from main.sqlite_schema
            \\    where type = 'trigger' and tbl_name = ?1 collate nocase and name glob '_zova_ct_[0-9]*_i'),
            \\  (select s.id from main._zova_ct_state s where s.name = ?1 collate nocase
            \\    and not exists (select 1 from main.sqlite_schema where type = 'trigger' and name = '_zova_ct_' || s.id || '_i')
            \\    order by s.id desc limit 1))
        );
        defer stmt.deinit();
        try stmt.bindText(1, table);
        if (try stmt.step() != .row or stmt.columnType(0) == .null) return error.NotTracked;
        return stmt.columnInt64(0);
    }

    /// Replace the table's budgets and hard-limit multipliers, then run the
    /// bounded cleanup (`maintain`), which enforces them.
    pub fn setBudgets(self: *Tracker, id: Id, budgets: Budgets, now_ms: i64) Error!void {
        try budgets.check();
        try self.db.beginDeclared(Footprint.main);
        errdefer self.db.rollback() catch {};
        try self.requireState(id);
        {
            var stmt = try self.db.prepare(
                \\update main._zova_ct_state set key_budget = ?2, byte_budget = ?3,
                \\  retained_multiplier = ?4, reclaimable_multiplier = ?5 where id = ?1
            );
            defer stmt.deinit();
            try stmt.bindInt64(1, id);
            try stmt.bindInt64(2, @intCast(budgets.keys));
            try stmt.bindInt64(3, @intCast(budgets.bytes));
            try stmt.bindInt64(4, budgets.retained_multiplier);
            try stmt.bindInt64(5, budgets.reclaimable_multiplier);
            try stmt.expectDone();
        }
        _ = try self.cleanup(id, now_ms);
        try self.db.commit();
    }

    /// `read`: up to `limit` entries after `cursor` (null: after the
    /// consumer's position), with the current rows when `rows`.
    pub const ReadOptions = struct {
        limit: u32 = 1000,
        rows: bool = true,
    };

    /// Read a page of consumer `name`'s changes, and the rows they name, in
    /// one snapshot: the caller's transaction when one is open (after its
    /// buffered keys are flushed), else a read transaction of its own.
    // badbox-ignore zig/swallowed-commit-error: a read transaction, nothing was written
    pub fn read(self: *Tracker, allocator: std.mem.Allocator, id: Id, name: []const u8, cursor: ?[]const u8, options: ReadOptions) Error!ReadPage {
        if (options.limit == 0) return error.InvalidArgument;
        var decoded: ?CursorToken = null;
        if (cursor) |bytes| decoded = try CursorToken.decode(bytes);
        const own = c.sqlite3_get_autocommit(self.db.handle) != 0;
        if (own) {
            try self.db.beginDeclared(Footprint.readOf(0));
        } else {
            try self.flushPending();
        }
        defer if (own) self.db.commit() catch self.db.rollback() catch {};
        errdefer if (own) self.db.rollback() catch {};
        return self.readIn(allocator, id, name, if (decoded) |*d| d else null, options);
    }

    fn readIn(self: *Tracker, allocator: std.mem.Allocator, id: Id, name: []const u8, cursor: ?*const CursorToken, options: ReadOptions) Error!ReadPage {
        // A cursor names one tracking, history incarnation and registration
        // of its consumer: after an untrack and track, a reset, or a
        // registration since, it no longer resumes. An earlier tracking's
        // cursor is refused before its consumer is looked up.
        const bound = self.mutation != .cursor_unbound;
        if (cursor) |cur| if (bound and cur.id != id) return error.IncarnationChanged;
        const l = try self.live(id, name);
        if (cursor) |cur| if (bound and (cur.incarnation != l.incarnation or cur.registration != l.registration)) return error.IncarnationChanged;
        const table = try self.currentName(id) orelse return error.Orphaned;
        defer self.allocator.free(table);
        const key_len = try self.logKeyLen(id);
        if (cursor) |cur| if (cur.len != 0 and cur.len != key_len) return error.InvalidArgument;
        const columns = try self.keyColumns(table, try capture_mod.Key.read(self.db, "main", table));
        defer freeColumns(self.allocator, columns);

        var result: ReadPage = .{ .arena = .init(allocator), .head = l.head };
        errdefer result.deinit();
        const arena = result.arena.allocator();

        const use_cursor = if (cursor) |cur| cur.rev >= l.pos else false;
        var sql: std.Io.Writer.Allocating = .init(self.allocator);
        defer sql.deinit();
        writeReadSql(&sql.writer, id, table, columns, key_len, options.rows, if (use_cursor) cursor.?.len else null) catch return error.OutOfMemory;
        sql.writer.writeByte(0) catch return error.OutOfMemory;
        const text = sql.written();
        var stmt = try self.db.prepare(text[0 .. text.len - 1 :0]);
        defer stmt.deinit();
        try stmt.bindInt64(1, l.pos);
        try stmt.bindInt64(2, @as(i64, options.limit) + 1);
        if (use_cursor) {
            const cur = cursor.?;
            try stmt.bindInt64(3, cur.rev);
            for (cur.keys[0..cur.len], 4..) |v, i| try bindValue(&stmt, @intCast(i), v);
        }

        const row_start: usize = 1 + key_len + 1;
        const column_count: usize = @intCast(c.sqlite3_column_count(stmt.handle));
        if (options.rows) {
            const names = try arena.alloc([]const u8, column_count - row_start);
            for (names, row_start..) |*n, i| n.* = try arena.dupe(u8, std.mem.span(c.sqlite3_column_name(stmt.handle, @intCast(i)) orelse return error.OutOfMemory));
            result.columns = names;
        }
        var entries: std.ArrayList(Entry) = .empty;
        var extra_rev: ?i64 = null;
        while (try stmt.step() == .row) {
            const rev = stmt.columnInt64(0);
            if (entries.items.len == options.limit) {
                extra_rev = rev;
                break;
            }
            const key = try arena.alloc(Value, key_len);
            for (key, 1..) |*v, i| v.* = try columnValue(arena, &stmt, i);
            var entry: Entry = .{ .rev = rev, .key = key, .row = .not_read };
            if (options.rows) {
                if (stmt.columnInt64(@intCast(1 + key_len)) != 0) {
                    const values = try arena.alloc(Value, column_count - row_start);
                    for (values, row_start..) |*v, i| v.* = try columnValue(arena, &stmt, i);
                    entry.row = .{ .present = values };
                } else entry.row = .deleted;
            }
            try entries.append(arena, entry);
        }
        result.entries = entries.items;
        // Revisions are complete through `ack_revision`: every entry at or
        // below it is in this page or an earlier one. Keys only move to
        // later revisions, so resuming from the cursor misses none.
        if (extra_rev) |next| {
            const last = result.entries[result.entries.len - 1];
            result.ack_revision = if (next > last.rev) last.rev else last.rev - 1;
            result.cursor = try (CursorToken{ .id = id, .incarnation = l.incarnation, .registration = l.registration, .rev = last.rev, .len = key_len, .keys = keysOf(last.key) }).encode(arena);
        } else {
            result.reached_head = true;
            result.ack_revision = l.head;
            result.cursor = try (CursorToken{ .id = id, .incarnation = l.incarnation, .registration = l.registration, .rev = l.head }).encode(arena);
        }
        return result;
    }

    fn writeReadSql(w: *std.Io.Writer, id: Id, table: []const u8, columns: []const Column, key_len: u8, rows: bool, cursor_len: ?u8) !void {
        try w.writeAll("select l.rev, ");
        try keyList(w, key_len, "l.");
        if (rows) {
            if (columns.len == 0) {
                try w.writeAll(", t.rowid is not null, t.*");
            } else {
                try w.writeAll(", t.");
                try writeIdent(w, columns[0].name);
                try w.writeAll(" is not null, t.*");
            }
        }
        try w.print(" from main._zova_ct_log_{d} l", .{id});
        if (rows) {
            try w.writeAll(" left join main.");
            try writeIdent(w, table);
            try w.writeAll(" t on ");
            if (columns.len == 0) {
                try w.writeAll("t.rowid = l.k0");
            } else for (columns, 0..) |col, i| {
                if (i != 0) try w.writeAll(" and ");
                try w.writeAll("t.");
                try writeIdent(w, col.name);
                try w.print(" = l.k{d}", .{i});
            }
        }
        try w.writeAll(" where l.rev > ?1");
        if (cursor_len) |len| {
            if (len == 0) {
                try w.writeAll(" and l.rev > ?3");
            } else {
                try w.writeAll(" and (l.rev, ");
                try keyList(w, key_len, "l.");
                try w.writeAll(") > (?3");
                for (0..key_len) |i| try w.print(", ?{d}", .{i + 4});
                try w.writeAll(")");
            }
        }
        try w.writeAll(" order by l.rev, ");
        try keyList(w, key_len, "l.");
        try w.writeAll(" limit +?2");
    }

    fn logKeyLen(self: *Tracker, id: Id) Error!u8 {
        var buf: [96]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&buf, "select count(*) from pragma_table_xinfo('_zova_ct_log_{d}', 'main') where name glob 'k[0-9]'", .{id}, 0) catch unreachable;
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        _ = try stmt.step();
        const n = stmt.columnInt64(0);
        if (n < 1 or n > capture_mod.max_key_columns) return error.Corrupt;
        return @intCast(n);
    }

    /// Consumer `name` has applied every change through revision `upto`.
    /// Also expires consumers past their lag limit or lease, advances the
    /// floor to the lowest live position, and reclaims up to R rows.
    pub fn ack(self: *Tracker, id: Id, name: []const u8, upto: i64, now_ms: i64) Error!void {
        var times: AckTimes = .{};
        return self.ackTimed(id, name, upto, now_ms, &times);
    }

    /// The parts of one `ackTimed`.
    pub const AckTimes = struct {
        /// Taking the write lock: the begin, busy waits included.
        wait_ns: u64 = 0,
        /// Holding the lock, the commit (fsync) included.
        work_ns: u64 = 0,
    };

    /// `ack`, also giving how long it waited for the write lock and how
    /// long it held it (#417, G4 accounting).
    pub fn ackTimed(self: *Tracker, id: Id, name: []const u8, upto: i64, now_ms: i64, times: *AckTimes) Error!void {
        const asked = monotonicNs();
        try self.db.beginDeclared(Footprint.main);
        const held = monotonicNs();
        times.wait_ns = held - asked;
        errdefer self.db.rollback() catch {};
        const l = try self.live(id, name);
        if (upto > l.head and self.mutation != .ack_beyond_head) return error.InvalidArgument;
        {
            var stmt = try self.db.prepare("update main._zova_ct_consumers set pos = max(pos, ?3), last_ack_ms = ?4 where id = ?1 and name = ?2");
            defer stmt.deinit();
            try stmt.bindInt64(1, id);
            try stmt.bindText(2, name);
            try stmt.bindInt64(3, upto);
            try stmt.bindInt64(4, now_ms);
            try stmt.expectDone();
        }
        _ = try self.cleanup(id, now_ms);
        try self.db.commit();
        times.work_ns = monotonicNs() - held;
    }

    pub const Progress = struct {
        /// Reclaimable rows remain, or retained history is over a budget
        /// with revisions left to cross.
        more: bool,
    };

    /// Lease and lag expiry, floor advance, budget enforcement (up to S
    /// steps) and reclamation (up to R rows), in one transaction.
    pub fn maintain(self: *Tracker, id: Id, now_ms: i64) Error!Progress {
        try self.db.beginDeclared(Footprint.main);
        errdefer self.db.rollback() catch {};
        try self.requireState(id);
        const progress = try self.cleanup(id, now_ms);
        try self.db.commit();
        return progress;
    }

    fn cleanup(self: *Tracker, id: Id, now_ms: i64) Error!Progress {
        var a: std.Io.Writer.Allocating = .init(self.allocator);
        defer a.deinit();
        const w = &a.writer;
        (struct {
            fn write(wr: *std.Io.Writer, tid: Id, now: i64) !void {
                try wr.print(
                    \\update main._zova_ct_consumers set expired = iif((select rev from main._zova_ct_state where id = {d}) - pos > lag_limit, 'lag_limit', 'lease')
                    \\where id = {d} and expired is null
                    \\  and ((select rev from main._zova_ct_state where id = {d}) - pos > lag_limit or {d} - last_ack_ms > lease_ms);
                    \\update main._zova_ct_state set enf_floor = coalesce(
                    \\    (select min(c.pos) from main._zova_ct_consumers c
                    \\      where c.id = {d} and c.expired is null and c.incarnation = _zova_ct_state.incarnation),
                    \\    rev)
                    \\  where id = {d};
                    \\update main._zova_ct_state set enf_floor = null where id = {d} and enf_floor <= floor;
                , .{ tid, tid, tid, now, tid, tid, tid });
                try moveSql(wr, tid, "main.");
                // Budget enforcement through its trigger.
                try wr.print(" update main._zova_ct_state set rows_retained = rows_retained where id = {d};", .{tid});
                try wr.writeByte(0);
            }
        }).write(w, id, now_ms) catch return error.OutOfMemory;
        const sql = a.written();
        try self.db.exec(sql[0 .. sql.len - 1 :0]);
        try self.reclaim(id);
        var stmt = try self.db.prepare("select rows_reclaimable > 0 from main._zova_ct_state where id = ?1");
        defer stmt.deinit();
        try stmt.bindInt64(1, id);
        if (try stmt.step() != .row) return error.NotTracked;
        return .{ .more = stmt.columnInt64(0) != 0 or (try self.flags(id)).behind };
    }

    /// Delete up to the transaction's remaining R reclaimable log rows.
    fn reclaim(self: *Tracker, id: Id) Error!void {
        const allowance = self.capture.remaining(.reclaim_rows);
        if (allowance == 0) return;
        const key_len = try self.logKeyLen(id);
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        (struct {
            fn write(wr: *std.Io.Writer, tid: Id, len: u8) !void {
                try wr.print("delete from main._zova_ct_log_{d} where (", .{tid});
                try keyList(wr, len, "");
                try wr.writeAll(") in (select ");
                try keyList(wr, len, "");
                try wr.print(" from main._zova_ct_log_{d} where rev <= (select floor from main._zova_ct_state where id = {d}) order by rev limit +?1)", .{ tid, tid });
                try wr.writeByte(0);
            }
        }).write(&w, id, key_len) catch return error.InvalidArgument;
        const sql = w.buffered();
        var stmt = try self.db.prepare(sql[0 .. sql.len - 1 :0]);
        defer stmt.deinit();
        try stmt.bindInt64(1, allowance);
        try stmt.expectDone();
        self.capture.spend(.reclaim_rows, @intCast(self.db.changes()));
    }

    /// Discard the table's history: a new incarnation, the floor at the
    /// head. Every consumer must register again (`IncarnationChanged`).
    /// The rows are reclaimed by later acks and maintenance.
    pub fn reset(self: *Tracker, id: Id) Error!void {
        try self.db.beginDeclared(Footprint.main);
        errdefer self.db.rollback() catch {};
        try self.requireState(id);
        var a: std.Io.Writer.Allocating = .init(self.allocator);
        defer a.deinit();
        (struct {
            fn write(wr: *std.Io.Writer, tid: Id, inc: i64) !void {
                try wr.print("update main._zova_ct_state set incarnation = {d}, enf_floor = rev where id = {d} and rev > floor;", .{ inc, tid });
                try wr.print(" update main._zova_ct_state set incarnation = {d} where id = {d};", .{ inc, tid });
                try moveSql(wr, tid, "main.");
                try wr.writeByte(0);
            }
        }).write(&a.writer, id, nonce()) catch return error.OutOfMemory;
        const sql = a.written();
        try self.db.exec(sql[0 .. sql.len - 1 :0]);
        try self.db.commit();
    }

    const Flags = struct { over: bool, behind: bool, oversized: bool };

    fn flags(self: *Tracker, id: Id) Error!Flags {
        var buf: [512]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&buf,
            \\select s.rows_retained > s.key_budget or s.bytes_retained > s.byte_budget,
            \\  exists (select 1 from main._zova_ct_rev_{d} r where r.rev > s.floor and r.rev < s.rev)
            \\from main._zova_ct_state s where s.id = {d}
        , .{ id, id }, 0) catch unreachable;
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        if (try stmt.step() != .row) return error.NotTracked;
        const over = stmt.columnInt64(0) != 0;
        const crossable = stmt.columnInt64(1) != 0;
        return .{ .over = over, .behind = over and crossable, .oversized = over and !crossable };
    }

    /// The table's tracking status, read in one transaction.
    // badbox-ignore zig/swallowed-commit-error: a read transaction, nothing was written
    pub fn status(self: *Tracker, allocator: std.mem.Allocator, id: Id) Error!Status {
        try self.flushPending();
        try self.db.beginDeclared(Footprint.readOf(0));
        defer self.db.commit() catch self.db.rollback() catch {};
        try self.requireState(id);
        var st: Status = undefined;
        {
            var stmt = try self.db.prepare(
                \\select incarnation, rev, floor, rows_retained, bytes_retained, rows_reclaimable, bytes_reclaimable,
                \\  key_budget, byte_budget, retained_multiplier, reclaimable_multiplier
                \\from main._zova_ct_state where id = ?1
            );
            defer stmt.deinit();
            try stmt.bindInt64(1, id);
            if (try stmt.step() != .row) return error.NotTracked;
            st = .{
                .id = id,
                .name = null,
                .incarnation = stmt.columnInt64(0),
                .head = stmt.columnInt64(1),
                .floor = stmt.columnInt64(2),
                .rows_retained = stmt.columnInt64(3),
                .bytes_retained = stmt.columnInt64(4),
                .rows_reclaimable = stmt.columnInt64(5),
                .bytes_reclaimable = stmt.columnInt64(6),
                .budgets = .{
                    .keys = @intCast(stmt.columnInt64(7)),
                    .bytes = @intCast(stmt.columnInt64(8)),
                    .retained_multiplier = @intCast(stmt.columnInt64(9)),
                    .reclaimable_multiplier = @intCast(stmt.columnInt64(10)),
                },
                .enforcement_behind = false,
                .oversized_revision = false,
                .refused = 0,
                .consumers = &.{},
            };
        }
        const f = try self.flags(id);
        st.enforcement_behind = f.behind;
        st.oversized_revision = f.oversized;
        var tag_buf: [24]u8 = undefined;
        st.refused = self.capture.refused("main", tagOf(&tag_buf, id));
        const name = try self.currentName(id);
        errdefer if (self.mutation == .name_freed_twice) if (name) |n| self.allocator.free(n);
        st.name = if (name) |n| blk: {
            defer self.allocator.free(n);
            break :blk try allocator.dupe(u8, n);
        } else null;
        errdefer if (st.name) |n| allocator.free(n);

        var list: std.ArrayList(Consumer) = .empty;
        errdefer {
            for (list.items) |con| allocator.free(con.name);
            list.deinit(allocator);
        }
        var stmt = try self.db.prepare(
            \\select c.name, c.pos, s.rev - c.pos, c.expired, c.incarnation <> s.incarnation
            \\from main._zova_ct_consumers c join main._zova_ct_state s on s.id = c.id
            \\where c.id = +?1 order by c.name
        );
        defer stmt.deinit();
        try stmt.bindInt64(1, id);
        while (try stmt.step() == .row) {
            try list.ensureUnusedCapacity(allocator, 1);
            const cname = try allocator.dupe(u8, stmt.columnText(0));
            list.appendAssumeCapacity(.{
                .name = cname,
                .pos = stmt.columnInt64(1),
                .lag = stmt.columnInt64(2),
                .expired = if (stmt.columnType(3) == .null) null else ExpiryReason.parse(stmt.columnText(3)),
                .stale = stmt.columnInt64(4) != 0,
            });
        }
        st.consumers = try list.toOwnedSlice(allocator);
        return st;
    }

    /// Pages of the log b-trees (table and revision index), by a page walk
    /// (dbstat), on demand.
    pub fn physicalPages(self: *Tracker, id: Id) Error!i64 {
        try self.flushPending();
        var buf: [256]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&buf, "select count(*) from dbstat('main') where name in ('_zova_ct_log_{d}', '_zova_ct_log_{d}_rev', '_zova_ct_rev_{d}')", .{ id, id, id }, 0) catch unreachable;
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        _ = try stmt.step();
        return stmt.columnInt64(0);
    }

    /// Whether the counters and summaries equal a recount of the log, and
    /// no live consumer is below the floor. O(log size): for tests and
    /// deep validation. Runs in the caller's transaction, if any.
    pub fn verify(self: *Tracker, id: Id) Error!bool {
        try self.flushPending();
        var bytes_buf: [1536]u8 = undefined;
        var bw: std.Io.Writer = .fixed(&bytes_buf);
        acc_mod.writeRowBytes(&bw, "", try self.logKeyLen(id)) catch unreachable;
        const bytes = bw.buffered();
        var buf: [8192]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&buf,
            \\select
            \\  s.rows_retained = (select count(*) from main._zova_ct_log_{d} where rev > s.floor)
            \\  and s.bytes_retained = (select coalesce(sum({s}), 0) from main._zova_ct_log_{d} where rev > s.floor)
            \\  and s.rows_reclaimable = (select count(*) from main._zova_ct_log_{d} where rev <= s.floor)
            \\  and s.bytes_reclaimable = (select coalesce(sum({s}), 0) from main._zova_ct_log_{d} where rev <= s.floor)
            \\  and s.floor <= s.rev and s.enf_floor is null
            \\  and not exists (select 1 from main._zova_ct_log_{d} where rev > s.rev)
            \\  and not exists (select 1 from main._zova_ct_rev_{d} where rev <= s.floor)
            \\  and not exists (
            \\    select rev, rows, bytes from main._zova_ct_rev_{d}
            \\    except select rev, count(*), sum({s}) from main._zova_ct_log_{d} where rev > s.floor group by rev)
            \\  and not exists (
            \\    select rev, count(*), sum({s}) from main._zova_ct_log_{d} where rev > s.floor group by rev
            \\    except select rev, rows, bytes from main._zova_ct_rev_{d})
            \\  and not exists (select 1 from main._zova_ct_consumers c
            \\    where c.id = s.id and c.expired is null and c.incarnation = s.incarnation and c.pos < s.floor)
            \\from main._zova_ct_state s where s.id = {d}
        , .{ id, bytes, id, id, bytes, id, id, id, id, bytes, id, bytes, id, id, id }, 0) catch unreachable;
        var stmt = try self.db.prepare(sql);
        defer stmt.deinit();
        if (try stmt.step() != .row) return error.NotTracked;
        return stmt.columnInt64(0) != 0;
    }

    /// The error a tracked write failed with: `TrackingBackpressure` or
    /// `CaptureTriggers` from the capture triggers, else `err`.
    pub fn classify(self: *Tracker, err: anyerror) anyerror {
        const msg = self.db.errorMessage();
        if (std.mem.indexOf(u8, msg, "TrackingBackpressure") != null) return error.TrackingBackpressure;
        if (std.mem.indexOf(u8, msg, "CaptureTriggers") != null) return error.CaptureTriggers;
        return err;
    }
};

/// A SQL value read by `Tracker.read`, owned by its page.
pub const Value = union(enum) {
    null,
    integer: i64,
    real: f64,
    text: []const u8,
    blob: []const u8,
};

/// A log entry: the key changed at revision `rev` (its latest change), and
/// the row as of the page's snapshot.
pub const Entry = struct {
    rev: i64,
    /// The key values, in key order; a rowid key is one integer.
    key: []const Value,
    row: Row,

    pub const Row = union(enum) {
        /// Rows were not requested.
        not_read,
        /// The row exists: its values, in `ReadPage.columns` order.
        present: []const Value,
        /// No row has the key: it was deleted, or its key changed.
        deleted,
    };
};

pub const ReadPage = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry = &.{},
    /// The row columns' names, when rows were requested.
    columns: []const []const u8 = &.{},
    /// Resumes after this page (`CursorToken`, opaque to callers).
    cursor: []const u8 = &.{},
    /// Every change through this revision is in this page or an earlier
    /// one: acknowledge it once they are applied.
    ack_revision: i64 = 0,
    /// The page ends at the snapshot's head: no entry after it.
    reached_head: bool = false,
    /// The head revision in the page's snapshot.
    head: i64,

    pub fn deinit(p: *ReadPage) void {
        p.arena.deinit();
    }
};

/// A read position: `rev` and the last key read at it, or no key (`len`
/// 0) when every entry at or below `rev` was read. Bound to one tracking
/// id, history incarnation and consumer registration. Encoded as opaque,
/// versioned bytes: "ZCT" then version 1, then id, incarnation,
/// registration and rev (i64, little-endian), the key count, and per key a
/// type byte (0 null, 1 integer, 2 real, 3 text, 4 blob) with 8 bytes, or a
/// u32 length and the bytes.
pub const CursorToken = struct {
    id: Id,
    incarnation: i64,
    registration: i64,
    rev: i64,
    len: u8 = 0,
    keys: [capture_mod.max_key_columns]Value = @splat(.null),

    const magic = "ZCT\x01";

    pub fn encode(t: CursorToken, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var a: std.Io.Writer.Allocating = .init(allocator);
        errdefer a.deinit();
        const w = &a.writer;
        (struct {
            fn write(wr: *std.Io.Writer, tok: CursorToken) !void {
                try wr.writeAll(magic);
                for ([_]i64{ tok.id, tok.incarnation, tok.registration, tok.rev }) |n| try wr.writeInt(i64, n, .little);
                try wr.writeByte(tok.len);
                for (tok.keys[0..tok.len]) |v| switch (v) {
                    .null => try wr.writeByte(0),
                    .integer => |n| {
                        try wr.writeByte(1);
                        try wr.writeInt(i64, n, .little);
                    },
                    .real => |f| {
                        try wr.writeByte(2);
                        try wr.writeInt(u64, @bitCast(f), .little);
                    },
                    .text, .blob => |bytes| {
                        try wr.writeByte(if (v == .text) 3 else 4);
                        try wr.writeInt(u32, @intCast(bytes.len), .little);
                        try wr.writeAll(bytes);
                    },
                };
            }
        }).write(w, t) catch return error.OutOfMemory;
        return a.toOwnedSlice();
    }

    /// Text and blob keys point into `bytes`.
    pub fn decode(bytes: []const u8) Error!CursorToken {
        var r: std.Io.Reader = .fixed(bytes);
        const head = r.take(magic.len) catch return error.InvalidArgument;
        if (!std.mem.eql(u8, head, magic)) return error.InvalidArgument;
        var t: CursorToken = .{
            .id = r.takeInt(i64, .little) catch return error.InvalidArgument,
            .incarnation = r.takeInt(i64, .little) catch return error.InvalidArgument,
            .registration = r.takeInt(i64, .little) catch return error.InvalidArgument,
            .rev = r.takeInt(i64, .little) catch return error.InvalidArgument,
        };
        t.len = r.takeByte() catch return error.InvalidArgument;
        if (t.len > capture_mod.max_key_columns) return error.InvalidArgument;
        for (t.keys[0..t.len]) |*v| {
            const tag = r.takeByte() catch return error.InvalidArgument;
            v.* = switch (tag) {
                0 => .null,
                1 => .{ .integer = r.takeInt(i64, .little) catch return error.InvalidArgument },
                2 => .{ .real = @bitCast(r.takeInt(u64, .little) catch return error.InvalidArgument) },
                3, 4 => blk: {
                    const n = r.takeInt(u32, .little) catch return error.InvalidArgument;
                    const data = r.take(n) catch return error.InvalidArgument;
                    break :blk if (tag == 3) .{ .text = data } else .{ .blob = data };
                },
                else => return error.InvalidArgument,
            };
        }
        if (r.seek != bytes.len) return error.InvalidArgument;
        return t;
    }
};

fn keysOf(key: []const Value) [capture_mod.max_key_columns]Value {
    var keys: [capture_mod.max_key_columns]Value = @splat(.null);
    @memcpy(keys[0..key.len], key);
    return keys;
}

fn columnValue(arena: std.mem.Allocator, stmt: *sqlite.Statement, i: usize) error{OutOfMemory}!Value {
    const col: c_int = @intCast(i);
    return switch (c.sqlite3_column_type(stmt.handle, col)) {
        c.SQLITE_INTEGER => .{ .integer = c.sqlite3_column_int64(stmt.handle, col) },
        c.SQLITE_FLOAT => .{ .real = c.sqlite3_column_double(stmt.handle, col) },
        c.SQLITE_TEXT => blk: {
            const p = c.sqlite3_column_text(stmt.handle, col);
            const n: usize = @intCast(c.sqlite3_column_bytes(stmt.handle, col));
            break :blk .{ .text = if (p) |ptr| try arena.dupe(u8, ptr[0..n]) else "" };
        },
        c.SQLITE_BLOB => blk: {
            const p: ?[*]const u8 = @ptrCast(c.sqlite3_column_blob(stmt.handle, col));
            const n: usize = @intCast(c.sqlite3_column_bytes(stmt.handle, col));
            break :blk .{ .blob = if (p) |ptr| try arena.dupe(u8, ptr[0..n]) else "" };
        },
        else => .null,
    };
}

fn bindValue(stmt: *sqlite.Statement, i: c_int, v: Value) Error!void {
    const rc = switch (v) {
        .null => c.sqlite3_bind_null(stmt.handle, i),
        .integer => |n| c.sqlite3_bind_int64(stmt.handle, i, n),
        .real => |f| c.sqlite3_bind_double(stmt.handle, i, f),
        .text => |t| c.sqlite3_bind_text64(stmt.handle, i, t.ptr, t.len, c.SQLITE_STATIC, c.SQLITE_UTF8),
        .blob => |b| c.sqlite3_bind_blob64(stmt.handle, i, b.ptr, b.len, c.SQLITE_STATIC),
    };
    if (rc != c.SQLITE_OK) return error.SqliteError;
}

fn tagOf(buf: *[24]u8, id: Id) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{id}) catch unreachable;
}

fn nonce() i64 {
    var n: i64 = 0;
    c.sqlite3_randomness(@sizeOf(i64), &n);
    return n;
}

fn keyList(w: *std.Io.Writer, len: usize, prefix: []const u8) !void {
    for (0..len) |i| try w.print("{s}{s}k{d}", .{ if (i == 0) "" else ", ", prefix, i });
}

fn writeIdent(w: *std.Io.Writer, name: []const u8) !void {
    try w.writeByte('"');
    for (name) |ch| {
        if (ch == '"') try w.writeByte('"');
        try w.writeByte(ch);
    }
    try w.writeByte('"');
}

fn objectExists(db: *sqlite.Database, name: []const u8) Error!bool {
    var stmt = try db.prepare("select 1 from main.sqlite_schema where name = ?1");
    defer stmt.deinit();
    try stmt.bindText(1, name);
    return try stmt.step() == .row;
}

/// Format-16 validation of the tracking objects: either none exist, or the
/// registry and consumer tables have their exact schema, and every
/// registered table has its log, summary, key buffer (a `_zova_ct_acc`
/// virtual table, exact SQL) and accounting triggers, with no
/// tracking object left without a registry row. `false` if not.
///
/// Tracking triggers are those named `_zova_ct_<id>_*`; capture triggers
/// named for a table (`Capture.track`, internal and test use) are not
/// tracking objects.
pub fn validateSchema(db: *sqlite.Database) sqlite.Error!bool {
    var stmt = try db.prepare(
        \\select
        \\  (select sql from main.sqlite_schema where type = 'table' and name = '_zova_ct_state'),
        \\  (select sql from main.sqlite_schema where type = 'table' and name = '_zova_ct_consumers'),
        \\  (select count(*) from main.sqlite_schema where name like '\_zova\_ct\_%' escape '\'
        \\    and (type <> 'trigger' or name glob '_zova_ct_[0-9]*'))
    );
    defer stmt.deinit();
    if (try stmt.step() != .row) return false;
    if (stmt.columnType(0) == .null and stmt.columnType(1) == .null) return stmt.columnInt64(2) == 0;
    if (stmt.columnType(0) == .null or stmt.columnType(1) == .null) return false;
    if (!schemaSqlEqual(stmt.columnText(0), state_schema_sql)) return false;
    if (!schemaSqlEqual(stmt.columnText(1), consumers_schema_sql)) return false;

    // Every object named for an id needs that id's registry row, and every
    // registry row needs its objects. Capture triggers on a dropped table
    // are gone with it (an orphan, reported by status), so they are not
    // required.
    var objects = try db.prepare(
        \\with ids as (select id from main._zova_ct_state),
        \\required(name, type) as (
        \\  select '_zova_ct_log_' || id, 'table' from ids
        \\  union all select '_zova_ct_log_' || id || '_rev', 'index' from ids
        \\  union all select '_zova_ct_rev_' || id, 'table' from ids
        \\  union all select '_zova_ct_acc_' || id, 'table' from ids
        \\  union all select '_zova_ct_' || id || '_ld', 'trigger' from ids
        \\  union all select '_zova_ct_' || id || '_e', 'trigger' from ids),
        \\present as (select name, type from main.sqlite_schema where name like '\_zova\_ct\_%' escape '\'
        \\  and (type <> 'trigger' or name glob '_zova_ct_[0-9]*')
        \\  and name not in ('_zova_ct_state', '_zova_ct_consumers'))
        \\select
        \\  (select count(*) from required r where not exists (select 1 from present p where p.name = r.name and p.type = r.type)),
        \\  (select count(*) from present p where not exists (select 1 from required r where r.name = p.name)
        \\    and not (p.type = 'trigger' and exists (select 1 from ids
        \\      where p.name glob '_zova_ct_' || ids.id || '_[biudp]*'
        \\        and substr(p.name, length('_zova_ct_' || ids.id || '_') + 1) in ('i', 'u', 'd', 'pi', 'pu', 'bi', 'bu', 'bd')))),
        \\  (select count(*) from main._zova_ct_consumers c where not exists (select 1 from ids where ids.id = c.id)),
        \\  (select count(*) from main._zova_ct_state where floor > rev or rows_retained < 0 or bytes_retained < 0
        \\    or rows_reclaimable < 0 or bytes_reclaimable < 0 or key_budget <= 0 or byte_budget <= 0
        \\    or retained_multiplier <= 0 or reclaimable_multiplier <= 0 or enf_floor is not null),
        \\  (select count(*) from ids join main.sqlite_schema s on s.name = '_zova_ct_acc_' || ids.id
        \\    where s.sql is not 'CREATE VIRTUAL TABLE _zova_ct_acc_' || ids.id || ' using _zova_ct_acc')
    );
    defer objects.deinit();
    if (try objects.step() != .row) return false;
    for (0..5) |i| if (objects.columnInt64(@intCast(i)) != 0) return false;
    return true;
}

fn monotonicNs() u64 {
    const ts = std.Io.Clock.now(.awake, std.Io.Threaded.global_single_threaded.io());
    return @intCast(ts.nanoseconds);
}
