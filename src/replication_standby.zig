//! A replication standby's apply and redo (#363; notes/zova-2.0-replication-
//! design.md 4.2, feasibility B8).
//!
//! `Applier` owns the standby: its sidecar (src/replication_sidecar.zig) and
//! a dedicated CWAL connection in replica mode (`cwal.Options.replica`) that
//! has the page module (`zova_page_apply`, src/zova_sqlite.c) registered.
//!
//! Member files: main is the standby's main path; the member in slot `s`
//! with incarnation `i` is `<main>-standby/members/<s>-<i>.zova`, so a slot
//! that gets another member gets another file (P-R8).
//!
//! Applying envelope k:
//! 1. each bootstrap entry is written into its new member file, which no
//!    open set lists yet, and synced with its directory;
//! 2. if the slots or incarnations changed, the connection is reopened on
//!    the new members;
//! 3. a declared transaction on exactly the members with page records or a
//!    truncation, one row per page into `temp.zova_page_apply`, then one
//!    truncation row per member that shrinks, then COMMIT (synchronous
//!    FULL);
//! 4. `sqlite3_db_release_memory`, so no stale decoded page survives
//!    (feasibility X5);
//! 5. the apply record names k.
//!
//! Recovery (`open`): the connection opens on the record's members, and CWAL
//! recovery ignores markers in replica mode; then every stored envelope
//! after the record is applied again in order (redo). A crash anywhere
//! leaves invariant I of B8 intact, so redo converges, also when it is
//! itself interrupted.

const std = @import("std");
const c = @import("sqlite_c");
const cwal = @import("cwal/cwal.zig");
const sys = @import("cwal_sys");
const format = @import("replication_format.zig");
const sidecar_module = @import("replication_sidecar.zig");
const cwal_set = @import("database/cwal_set.zig");

const Sidecar = sidecar_module.Sidecar;
const syncDir = sidecar_module.syncDir;
const writeAll = sidecar_module.writeAll;
pub const Cut = sidecar_module.Cut;
pub const Member = sidecar_module.Member;
pub const Position = sidecar_module.Position;
pub const Record = sidecar_module.Record;

extern fn zova_page_apply_register(db: ?*c.sqlite3) c_int;

pub const Error = sidecar_module.Error || cwal.Error;

pub const members_name = "members";

/// Test fault injection: the apply fails with `Io` at this point of
/// envelope `k`, leaving the files as a crash there would.
pub const Point = enum {
    /// Bootstrap files written, nothing committed.
    after_bootstrap,
    /// Every page row inserted, before COMMIT.
    before_commit,
    /// Committed, before the apply record.
    after_commit,
};

/// The path of the member in `slot` with `incarnation`.
pub fn memberPath(buffer: []u8, main_path: []const u8, slot: u32, incarnation: u64) Error![:0]u8 {
    if (slot == 0) return std.fmt.bufPrintSentinel(buffer, "{s}", .{main_path}, 0) catch error.Io;
    return std.fmt.bufPrintSentinel(buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/" ++ members_name ++ "/{d}-{d}.zova", .{ main_path, slot, incarnation }, 0) catch error.Io;
}

pub const Applier = struct {
    allocator: std.mem.Allocator,
    main_path: [:0]u8,
    sidecar: Sidecar,
    conn: ?*cwal.Conn = null,
    /// The members `conn` is open on.
    conn_cut: Cut = .{},
    /// The applied position and the cut at it.
    applied: Record,
    /// Test fault injection (`Point`).
    fail_at: ?FailAt = null,

    pub const FailAt = struct { point: Point, k: u64 };

    pub const Options = struct {
        /// Test fault injection (`Point`), also during redo.
        fail_at: ?FailAt = null,
    };

    /// Open the standby whose main file is `main_path` and recover it.
    pub fn open(allocator: std.mem.Allocator, main_path: []const u8, options: Options) Error!Applier {
        const owned = allocator.dupeSentinel(u8, main_path, 0) catch return error.NoMemory;
        errdefer allocator.free(owned);
        var sidecar = try Sidecar.open(allocator, main_path);
        errdefer sidecar.close();
        var applier: Applier = .{ .allocator = allocator, .main_path = owned, .sidecar = sidecar, .applied = sidecar.record, .fail_at = options.fail_at };
        errdefer if (applier.conn) |conn| conn.close();
        try applier.openConn(&applier.applied.cut);
        try applier.redo();
        return applier;
    }

    pub fn close(self: *Applier) void {
        if (self.conn) |conn| conn.close();
        self.sidecar.close();
        self.allocator.free(self.main_path);
        self.* = undefined;
    }

    pub fn receivedPosition(self: *const Applier) Position {
        return self.sidecar.received();
    }

    pub fn appliedPosition(self: *const Applier) Position {
        return .{ .history_id = self.applied.history_id, .k = self.applied.k };
    }

    /// Make an envelope durable in the envelope store (`Sidecar.receive`).
    pub fn receive(self: *Applier, bytes: []const u8) Error!bool {
        return self.sidecar.receive(bytes);
    }

    /// Apply up to `max` received envelopes in order, each atomically; 0
    /// means every received envelope. Returns how many it applied.
    pub fn apply(self: *Applier, max: usize) Error!usize {
        var cursor = self.sidecar.envelopes(self.applied.k);
        defer cursor.deinit();
        var count: usize = 0;
        while (max == 0 or count < max) {
            const view = (try cursor.next()) orelse break;
            try self.applyEnvelope(view);
            count += 1;
        }
        return count;
    }

    /// Redo: apply every stored envelope after the record.
    fn redo(self: *Applier) Error!void {
        _ = try self.apply(0);
    }

    fn failAt(self: *const Applier, point: Point, k: u64) Error!void {
        if (self.fail_at) |f| if (f.point == point and f.k == k) return error.Io;
    }

    fn applyEnvelope(self: *Applier, view: format.EnvelopeView) Error!void {
        std.debug.assert(view.k == self.applied.k + 1);
        const cut = Cut.ofEnvelope(view);
        // Main's file is the standby's main path for the whole history.
        if (cut.members[0].incarnation != self.applied.cut.members[0].incarnation) return error.ReplicationNeedsBootstrap;

        var entries = view.entries();
        while (entries.next()) |entry| {
            if (entry.kind != .bootstrap) continue;
            // A member the connection has open is not rewritten under it.
            if (self.conn_cut.find(entry.slot)) |open_member| if (open_member.incarnation == entry.incarnation) self.closeConn();
            try self.writeMemberFile(entry);
        }
        try self.failAt(.after_bootstrap, view.k);

        const membership_changed = !cut.sameMembership(&self.conn_cut);
        if (membership_changed) try self.openConn(&cut);
        const conn = self.conn.?;
        const db = conn.db;

        // Which members this envelope writes, and where each shrinks.
        var wmask: u32 = 0;
        var truncate_at: [sidecar_module.max_members]u32 = @splat(0);
        entries = view.entries();
        var index: usize = 0;
        while (entries.next()) |entry| : (index += 1) {
            if (entry.kind != .delta) continue;
            var schema_buffer: [16]u8 = undefined;
            const schema = schemaName(&schema_buffer, entry.slot);
            var sql_buffer: [64]u8 = undefined;
            const sql = std.fmt.bufPrintSentinel(&sql_buffer, "pragma {s}.page_count", .{schema}, 0) catch return error.Io;
            const pages = try queryInt(db, sql);
            if (entry.db_pages < pages) truncate_at[index] = entry.db_pages + 1;
            if (entry.page_count != 0 or truncate_at[index] != 0) wmask |= @as(u32, 1) << @intCast(entry.slot);
        }

        if (wmask != 0) {
            try conn.beginDeclared(0, wmask);
            errdefer {
                conn.rollbackOpen();
                conn.endCommit();
            }
            var insert: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(db, "insert into temp.zova_page_apply(schema, pgno, data) values (?1, ?2, ?3)", -1, &insert, null) != c.SQLITE_OK) return error.Sqlite;
            defer _ = c.sqlite3_finalize(insert);
            entries = view.entries();
            index = 0;
            while (entries.next()) |entry| : (index += 1) {
                if (entry.kind != .delta) continue;
                var schema_buffer: [16]u8 = undefined;
                const schema = schemaName(&schema_buffer, entry.slot);
                var pages = entry.pages();
                while (pages.next()) |page| {
                    _ = c.sqlite3_bind_text(insert, 1, schema.ptr, @intCast(schema.len), c.SQLITE_STATIC);
                    _ = c.sqlite3_bind_int64(insert, 2, page.pgno);
                    _ = c.sqlite3_bind_blob(insert, 3, page.image.ptr, @intCast(page.image.len), c.SQLITE_STATIC);
                    try stepInsert(conn, insert);
                }
                if (truncate_at[index] != 0) {
                    _ = c.sqlite3_bind_text(insert, 1, schema.ptr, @intCast(schema.len), c.SQLITE_STATIC);
                    _ = c.sqlite3_bind_int64(insert, 2, truncate_at[index]);
                    _ = c.sqlite3_bind_null(insert, 3);
                    try stepInsert(conn, insert);
                }
            }
            try self.failAt(.before_commit, view.k);
            try conn.commit();
            // Feasibility X5: no decoded page from before the apply may
            // serve a later statement.
            _ = c.sqlite3_db_release_memory(db);
        } else try self.failAt(.before_commit, view.k);
        try self.failAt(.after_commit, view.k);

        var next: Record = .{
            .history_id = self.applied.history_id,
            .k = view.k,
            .cut_generation = if (cut.sameMembership(&self.applied.cut)) self.applied.cut_generation else view.k,
            .cut = cut,
        };
        try self.sidecar.writeRecord(&next);
        self.applied = next;
    }

    /// Write a bootstrap entry's pages as the member file of its slot and
    /// incarnation, replacing what an earlier, interrupted attempt left.
    fn writeMemberFile(self: *Applier, entry: format.EntryView) Error!void {
        if (entry.slot == 0) return error.ReplicationNeedsBootstrap;
        var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = std.fmt.bufPrintSentinel(&dir_buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/" ++ members_name, .{self.main_path}, 0) catch return error.Io;
        if (std.c.mkdir(dir.ptr, 0o755) == 0) {
            // #302: a new directory reaches the disk with its parent.
            try syncDir(dir);
            var parent_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            try syncDir(std.fmt.bufPrintSentinel(&parent_buffer, "{s}" ++ sidecar_module.dir_suffix, .{self.main_path}, 0) catch return error.Io);
        } else if (std.c._errno().* != sys.EEXIST) return error.Io;

        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try memberPath(&path_buffer, self.main_path, entry.slot, entry.incarnation);
        for ([_][]const u8{ "-wal", "-shm", "" }) |suffix| {
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const name = std.fmt.bufPrintSentinel(&buffer, "{s}{s}", .{ path, suffix }, 0) catch return error.Io;
            if (std.c.unlink(name.ptr) != 0 and std.c._errno().* != sys.ENOENT) return error.Io;
        }
        const fd = sidecar_module.libc.open(path.ptr, sys.O_RDWR | sys.O_CREAT | sys.O_EXCL | sys.O_CLOEXEC, 0o644);
        if (fd < 0) return error.Io;
        defer _ = sys.close(fd);
        var pages = entry.pages();
        while (pages.next()) |page| {
            try writeAll(fd, page.image, @as(u64, page.pgno - 1) * entry.page_size);
        }
        // A new file: fsync, not fdatasync, so its size reaches the disk.
        if (sidecar_module.syncDurably(fd, .full) != 0) return error.Io;
        try syncDir(dir);
    }

    fn closeConn(self: *Applier) void {
        if (self.conn) |conn| conn.close();
        self.conn = null;
        self.conn_cut = .{};
    }

    /// (Re)open the applier's connection on `cut`'s members.
    fn openConn(self: *Applier, cut: *const Cut) Error!void {
        self.closeConn();
        cwal_set.ensureRegistered();
        var path_buffers: [sidecar_module.max_members][std.Io.Dir.max_path_bytes]u8 = undefined;
        var paths: [sidecar_module.max_members][]const u8 = undefined;
        var slots: [sidecar_module.max_members]u8 = undefined;
        for (cut.slice(), 0..) |member, i| {
            paths[i] = try memberPath(&path_buffers[i], self.main_path, member.slot, member.incarnation);
            slots[i] = member.slot;
        }
        const conn = try cwal.Conn.open(paths[0..cut.len], .{
            .mode = .cwal,
            .role = .writer,
            .slots = slots[0..cut.len],
            .require_markers = true,
            .autocheckpoint = 1000,
            .replica = true,
        });
        errdefer conn.close();
        if (zova_page_apply_register(conn.db) != c.SQLITE_OK) return error.Sqlite;
        self.conn = conn;
        self.conn_cut = cut.*;
    }
};

/// The applier's schema name for `slot`: CWAL's default (`main`, `m<slot>`).
fn schemaName(buffer: []u8, slot: u32) [:0]const u8 {
    if (slot == 0) return "main";
    return std.fmt.bufPrintSentinel(buffer, "m{d}", .{slot}, 0) catch unreachable;
}

fn stepInsert(conn: *cwal.Conn, insert: ?*c.sqlite3_stmt) Error!void {
    const rc = c.sqlite3_step(insert);
    _ = c.sqlite3_reset(insert);
    if (rc != c.SQLITE_DONE) {
        return conn.refusalError() orelse error.Sqlite;
    }
}

fn queryInt(db: ?*c.sqlite3, sql: [:0]const u8) Error!u64 {
    var statement: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql.ptr, -1, &statement, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.Sqlite;
    return std.math.cast(u64, c.sqlite3_column_int64(statement, 0)) orelse error.Sqlite;
}
