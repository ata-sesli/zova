//! A Zova set in the cross-file commit protocol (CWAL): the open path, and
//! enabling and disabling the protocol
//! (notes/cwal-integration-260.md §3, §7, §8).
//!
//! Compiled into every native build for a qualified target (`qualified`).
//! The browser build and, until #304, Windows build without it
//! (`available` is false) and refuse a CWAL set with `UnsupportedZovaVersion`
//! (commit_protocol.zig). Any other target fails to compile.

const std = @import("std");
const builtin = @import("builtin");
const sqlite = @import("../sqlite.zig");
const max_path_bytes = @import("../cwal/path_limit.zig").max_path_bytes;

const bound_stores = @import("bound_stores.zig");
const commit_protocol = @import("commit_protocol.zig");
const max_bound_store_slot = @import("types.zig").max_bound_store_slot;
const metadataValueAlloc = @import("metadata.zig").metadataValueAlloc;
const tableExists = @import("metadata.zig").tableExists;
const isValidStoreId = @import("metadata.zig").isValidStoreId;
const setAttachedMetadataValue = @import("metadata.zig").setAttachedMetadataValue;
const Error = @import("types.zig").Error;
const OpenOptions = @import("types.zig").OpenOptions;
const mapSqliteResultCode = @import("metadata.zig").mapSqliteResultCode;
const paths = @import("paths.zig");
const wal_mode = @import("wal.zig");
const Footprint = sqlite.Footprint;

/// The targets CWAL is qualified on: Linux and macOS, x86_64 and aarch64,
/// and Windows x86_64 (#304).
/// Keep in step with `cwalQualified` in build.zig and with
/// scripts/update-generated-c.sh, which supply CWAL's modules.
const qualified = switch (builtin.os.tag) {
    .linux, .macos => switch (builtin.cpu.arch) {
        .x86_64, .aarch64 => true,
        else => false,
    },
    .windows => builtin.cpu.arch == .x86_64,
    else => false,
};

/// CWAL is compiled in.
pub const available = qualified and !paths.wasm_opfs;

comptime {
    // The browser build keeps its own path. No other target builds without
    // CWAL: every native database uses it (#687).
    if (!qualified and !paths.wasm_opfs) {
        @compileError(std.fmt.comptimePrint("CWAL is not qualified on {s}-{s}; it is qualified on Linux and macOS, x86_64 and aarch64, and on Windows x86_64", .{
            @tagName(builtin.cpu.arch), @tagName(builtin.os.tag),
        }));
    }
}

const cwal = if (available) @import("../cwal/cwal.zig") else struct {};
const change_capture = if (available) @import("../change_capture.zig") else struct {};
const standby = if (available) @import("../replication_standby.zig") else struct {};
const replication_sidecar = if (available) @import("../replication_sidecar.zig") else struct {};
const replication_export = if (available) @import("../replication_export.zig") else struct {};

/// A CWAL set handle. It owns the SQLite connection that the Zova handle
/// borrows.
pub const Conn = if (available) cwal.Conn else opaque {};

const allocator = std.heap.c_allocator;

/// Main (slot 0) plus one member per bound-store slot (1-30).
const max_set_members = 1 + max_bound_store_slot;

/// A set's members in slot order, main first. Each member keeps its
/// persistent slot (cwal-2): main is slot 0, a store the `slot` of its
/// `_zova_bound_stores` row.
const Members = struct {
    len: usize = 0,
    paths: [max_set_members][:0]u8 = undefined,
    schemas: [max_set_members][:0]u8 = undefined,
    slots: [max_set_members]u8 = undefined,
    /// Slots of a bind's candidate: its pending key, not a row (#295).
    pending: u32 = 0,
    /// Main is protected (P3): the set is replication-enabled and the
    /// handle keeps the source history (#360).
    replication: bool = false,
    /// Slots of listed stores with no file (`cwal.Options.missing`).
    missing: u32 = 0,
    /// A standby's list: the apply record's `cut_generation` it is from.
    cut_generation: u64 = 0,
    /// Main's file could not be read (`mainOnly`).
    rows_unread: bool = false,

    fn deinit(self: *Members) void {
        for (self.paths[0..self.len], self.schemas[0..self.len]) |path, schema| {
            allocator.free(path);
            allocator.free(schema);
        }
    }

    fn same(self: *const Members, other: *const Members) bool {
        if (self.len != other.len or self.pending != other.pending or self.replication != other.replication or self.missing != other.missing or self.rows_unread != other.rows_unread) return false;
        for (0..self.len) |i| {
            if (self.slots[i] != other.slots[i] or !std.mem.eql(u8, self.paths[i], other.paths[i]) or !std.mem.eql(u8, self.schemas[i], other.schemas[i])) return false;
        }
        return true;
    }

    fn add(self: *Members, path: []const u8, schema: []const u8, slot: u8) Error!void {
        if (self.len == max_set_members) return error.BoundStoreInvalid;
        const owned_path = try allocator.dupeSentinel(u8, path, 0);
        errdefer allocator.free(owned_path);
        self.schemas[self.len] = try allocator.dupeSentinel(u8, schema, 0);
        self.paths[self.len] = owned_path;
        self.slots[self.len] = slot;
        self.len += 1;
    }

    fn has(self: *const Members, slot: u8, schema: []const u8) bool {
        for (self.slots[0..self.len], self.schemas[0..self.len]) |s, name| {
            if (s == slot or std.mem.eql(u8, name, schema)) return true;
        }
        return false;
    }
};

/// Main's `_zova_meta` key that lists a bind's store from its key commit to
/// its activation (#295, notes/cwal-live-membership.md section 4.3), as
/// `<slot> <role> <name> <path>`, the path last.
pub const pending_bind_key = "cwal_pending_bind";

pub const PendingBind = struct {
    slot: u8,
    role: []const u8,
    name: []const u8,
    path: []const u8,
    /// The node id of the node that wrote it (#402), as `n:<32 hex>` before
    /// the slot. Untagged where the writer had no node state.
    node: ?[16]u8 = null,

    pub fn parse(value: []const u8) ?PendingBind {
        var parts = std.mem.splitScalar(u8, value, ' ');
        var first = parts.next() orelse return null;
        var node: ?[16]u8 = null;
        if (std.mem.startsWith(u8, first, "n:")) {
            const hex = first[2..];
            if (hex.len != 32) return null;
            var id: [16]u8 = undefined;
            _ = std.fmt.hexToBytes(&id, hex) catch return null;
            node = id;
            first = parts.next() orelse return null;
        }
        const role = parts.next() orelse return null;
        const name = parts.next() orelse return null;
        const path = parts.rest();
        const slot = std.fmt.parseInt(u8, first, 10) catch return null;
        if (slot < 1 or slot > max_bound_store_slot or role.len == 0 or name.len == 0 or path.len == 0) return null;
        return .{ .slot = slot, .role = role, .name = name, .path = path, .node = node };
    }

    pub fn format(self: PendingBind, allocator_: std.mem.Allocator) Error![]u8 {
        if (self.node) |id| {
            const hex = std.fmt.bytesToHex(id, .lower);
            return std.fmt.allocPrint(allocator_, "n:{s} {d} {s} {s} {s}", .{ &hex, self.slot, self.role, self.name, self.path }) catch error.NoMemory;
        }
        return std.fmt.allocPrint(allocator_, "{d} {s} {s} {s}", .{ self.slot, self.role, self.name, self.path }) catch error.NoMemory;
    }

    /// Whether the node whose state is `node` (null: none) wrote this value
    /// and so may attach and decide its candidate. A tagged value belongs
    /// to its node only; an untagged one only where no node state exists
    /// (r3-decisions 3.1).
    pub fn ownedBy(self: PendingBind, node: ?*const node_state.State) bool {
        if (!available) return true;
        const id = self.node orelse return node == null;
        const n = node orelse return false;
        return std.mem.eql(u8, &id, &n.node_id);
    }

    fn schema(self: PendingBind, buffer: []u8) ?[]const u8 {
        return memberSchemaName(buffer, self.role, self.name);
    }
};

/// Main's `_zova_meta` key that lists a store a replication-enabled set
/// unbound (#594), from the removal commit until its file has the plain
/// layout again, as `<slot> <path>`, the path last: the file the set had
/// attached. Tagged with the node that wrote it, like `pending_bind_key`
/// (#402): another node's value (a copy's, or the source's on a standby or
/// after a promotion) is inert.
pub const pending_unbind_key = "cwal_pending_unbind";

pub const PendingUnbind = struct {
    slot: u8,
    path: []const u8,
    node: ?[16]u8 = null,

    pub fn parse(value: []const u8) ?PendingUnbind {
        var rest = value;
        var node: ?[16]u8 = null;
        if (std.mem.startsWith(u8, rest, "n:")) {
            const end = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
            if (end != 2 + 32) return null;
            var id: [16]u8 = undefined;
            _ = std.fmt.hexToBytes(&id, rest[2..end]) catch return null;
            node = id;
            rest = rest[end + 1 ..];
        }
        const space = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
        const slot = std.fmt.parseInt(u8, rest[0..space], 10) catch return null;
        const path = rest[space + 1 ..];
        if (slot < 1 or slot > max_bound_store_slot or path.len == 0) return null;
        return .{ .slot = slot, .path = path, .node = node };
    }

    pub fn format(self: PendingUnbind, allocator_: std.mem.Allocator) Error![]u8 {
        if (self.node) |id| {
            const hex = std.fmt.bytesToHex(id, .lower);
            return std.fmt.allocPrint(allocator_, "n:{s} {d} {s}", .{ &hex, self.slot, self.path }) catch error.NoMemory;
        }
        return std.fmt.allocPrint(allocator_, "{d} {s}", .{ self.slot, self.path }) catch error.NoMemory;
    }

    /// As `PendingBind.ownedBy`.
    pub fn ownedBy(self: PendingUnbind, node: ?*const node_state.State) bool {
        const bind: PendingBind = .{ .slot = self.slot, .role = "", .name = "", .path = self.path, .node = self.node };
        return bind.ownedBy(node);
    }
};

/// Validate main's `pending_unbind_key` (#594): a value present must be
/// well formed. Plain SQL, so also where CWAL is not `available`.
pub fn validatePendingUnbind(db: *sqlite.Database) Error!void {
    const value = try metadataValueAlloc(std.heap.c_allocator, db, pending_unbind_key) orelse return;
    defer std.heap.c_allocator.free(value);
    if (PendingUnbind.parse(value) == null) return error.BoundStoreInvalid;
}

/// Read main's member list before anything opens the set: main's
/// `_zova_bound_stores` rows, read through an `immutable=1` connection that
/// takes no lock and neither reads nor maps `-wal` and `-shm`. The file
/// holds no commit a crash may have torn, so it lists every store a marker
/// recovery reads can name (#295 section 4.8); it can lag main's WAL, and
/// it is torn while a checkpoint of main is interrupted, which an alone
/// opener covers by adding the stores main lists through its WAL
/// (`cwal.Conn.addWalListed`). The reconcile after the open brings the
/// membership in line with what SQL sees.
///
/// A set that declares another commit protocol than cwal-2 is refused here,
/// before any sidecar is created or any file is touched: a cwal-1 set (a
/// 1.6.0 `-Dexperimental-cwal` build's) with `MigrationRequired`, an
/// unknown protocol with `UnsupportedZovaVersion`.
fn readMembers(main_path: [:0]const u8, routing: *const store_routing.Routing) Error!Members {
    var members: Members = .{};
    errdefer members.deinit();

    var db = try openImmutable(main_path);
    defer db.deinit();
    if (try tableExists(&db, "_zova_meta")) {
        if (try metadataValueAlloc(allocator, &db, commit_protocol.meta_key)) |value| {
            defer allocator.free(value);
            try commit_protocol.requireCurrent(value);
        }
    }
    // Replication is node-local (#402): main is protected (P3: raw bytes
    // 18/19, which no checkpoint of a protected file rewrites) exactly
    // while the set is replication-enabled. Without the history's directory
    // nothing attaches (`repl_source.Source.open`).
    members.replication = try isProtected(main_path);
    try members.add(main_path, "main", 0);
    if (!try tableExists(&db, "_zova_bound_stores")) return members;
    // Not through the index over the slots: an interrupted checkpoint can have
    // written only one of the two pages, and the index would then give a
    // store the slot of another one (#895). A row is whole on its own page.
    // That page can be the one that was not written, and then has whatever it
    // held before: `BoundStoreInvalid` for a row that is none (#908).
    var stmt = try db.prepare(if (mutated("rows-by-index")) "select role, name, slot, path, store_id, bound_set_id from _zova_bound_stores order by slot" else "select role, name, slot, path, store_id, bound_set_id from _zova_bound_stores not indexed order by slot");
    defer stmt.deinit();
    while (try stmt.step() == .row) {
        const slot = stmt.columnInt64(2);
        if (slot < 1 or slot > max_bound_store_slot) return error.BoundStoreInvalid;
        if (bound_stores.StoreKind.fromRole(stmt.columnText(0)) == null or !bound_stores.isValidStoreName(stmt.columnText(1)) or
            !isValidStoreId(stmt.columnText(4)) or !isValidStoreId(stmt.columnText(5))) return error.BoundStoreInvalid;
        var path_buffer: [max_path_bytes]u8 = undefined;
        const path = try store_routing.resolve(routing, .{
            .slot = @intCast(slot),
            .role = stmt.columnText(0),
            .name = stmt.columnText(1),
            .store_id = stmt.columnText(4),
            .bound_set_id = stmt.columnText(5),
            .path = stmt.columnText(3),
        }, &path_buffer);
        if (!paths.isZovaPath(path)) return error.NotZovaPath;
        // The file can lag main's WAL (#356): it still lists a store whose
        // unbind is not yet checkpointed, and that store's file may be
        // gone. As in `cwal.Conn.addWalListed`, a missing file holds no
        // frame and recovery refuses if a marker names it; the open then
        // requires every store SQL lists to exist (`openCwal`).
        (if (cwal.fault.shouldFail("check-listed")) error.CantOpen else paths.ensurePathExists(path)) catch {
            members.missing |= @as(u32, 1) << @intCast(slot);
            continue;
        };
        // Before recovery changes any member.
        try filesystem.refuseEmptied(path, error.CommitSetNeedsRepair);
        var schema_buffer: [96]u8 = undefined;
        const schema = memberSchemaName(&schema_buffer, stmt.columnText(0), stmt.columnText(1)) orelse return error.BoundStoreInvalid;
        try members.add(path, schema, @intCast(slot));
    }
    // A bind's candidate (#295 section 4.8): attached like a member, so
    // recovery can decide an activation a crash left in its window.
    if (try metadataValueAlloc(allocator, &db, pending_bind_key)) |value| {
        defer allocator.free(value);
        const pending = PendingBind.parse(value) orelse return error.BoundStoreInvalid;
        // Another node's candidate (a copy, or a source's on a standby) is
        // never attached here (#402).
        if (!pending.ownedBy(routing.node)) return members;
        var schema_buffer: [96]u8 = undefined;
        const schema = pending.schema(&schema_buffer) orelse return error.BoundStoreInvalid;
        // A slot or name a row holds would be a key the activation deleted;
        // a missing file holds no frame of any commit. The reconcile drops
        // the key either way.
        if (!members.has(pending.slot, schema) and paths.isZovaPath(pending.path)) {
            // A replication-enabled set's bind protects its candidate before
            // the set lists it (#575): one still plain holds no frame of
            // any commit, and a handle that attached it plain would write
            // it plain once it is active. The reconcile drops the key.
            if (members.replication and !try isProtected(pending.path)) return members;
            if (paths.ensurePathExists(pending.path)) |_| {
                try filesystem.refuseEmptied(pending.path, error.CommitSetNeedsRepair);
                try members.add(pending.path, schema, pending.slot);
                members.pending |= @as(u32, 1) << @intCast(pending.slot);
            } else |_| {}
        }
    }
    return members;
}

fn mainOnly(main_path: [:0]const u8) Error!Members {
    var members: Members = .{};
    errdefer members.deinit();
    // The protocol row is unreadable; main's protection tells (`readMembers`).
    members.replication = try isProtected(main_path);
    members.rows_unread = true;
    try members.add(main_path, "main", 0);
    return members;
}

/// A standby's member list before the open (#363, R5): the apply record's
/// cut, each store under the schema name main's database file gives its
/// slot (`m<slot>` if the file does not list it yet, or cannot be read: a
/// handle may be checkpointing into it). The reader resolver corrects both
/// after the open.
fn standbyMembers(main_path: [:0]const u8) Error!Members {
    var members: Members = .{};
    errdefer members.deinit();
    const record = replication_sidecar.readRecord(main_path) catch |err| return standbyError(err);
    members.cut_generation = record.cut_generation;
    try members.add(main_path, "main", 0);
    var db: ?sqlite.Database = openImmutable(main_path) catch null;
    defer if (db) |*file| file.deinit();
    const rows = if (db) |*file| tableExists(file, "_zova_bound_stores") catch false else false;
    for (record.cut.slice()[1..]) |member| {
        var path_buffer: [max_path_bytes]u8 = undefined;
        const path = standby.memberPath(&path_buffer, main_path, member.slot, member.incarnation) catch |err| return standbyError(err);
        try filesystem.refuseEmptied(path, error.CommitSetNeedsRepair);
        var schema_buffer: [96]u8 = undefined;
        const schema = (if (rows) fileSchemaName(&db.?, &schema_buffer, member.slot) else null) orelse
            std.fmt.bufPrint(&schema_buffer, "m{d}", .{member.slot}) catch unreachable;
        try members.add(path, schema, @intCast(member.slot));
    }
    return members;
}

/// The stores of a standby, which has its own copy of each file.
pub const StandbyCopies = struct {
    members: Members,

    pub fn pathOf(self: *const StandbyCopies, slot: u8) ?[]const u8 {
        const index = std.mem.indexOfScalar(u8, self.members.slots[0..self.members.len], slot) orelse return null;
        return self.members.paths[index];
    }

    pub fn deinit(self: *StandbyCopies) void {
        self.members.deinit();
    }
};

/// The copies of the standby at `main_path`; null if it is none.
pub fn standbyCopies(main_path: [:0]const u8) Error!?StandbyCopies {
    if (!available) unreachable;
    if (!replication_sidecar.exists(main_path)) return null;
    return .{ .members = try standbyMembers(main_path) };
}

/// Whether the standby's apply record is of another membership than
/// `cut_generation`, the one a member list was read at.
fn standbyListMoved(main_path: [:0]const u8, cut_generation: u64) bool {
    const record = replication_sidecar.readRecord(main_path) catch return false;
    return record.cut_generation != cut_generation;
}

/// The schema name main's database file gives `slot`, or null.
fn fileSchemaName(db: *sqlite.Database, buffer: *[96]u8, slot: u32) ?[]const u8 {
    var stmt = db.prepare("select role, name from _zova_bound_stores where slot = ?1") catch return null;
    defer stmt.deinit();
    stmt.bindInt64(1, slot) catch return null;
    if ((stmt.step() catch return null) != .row) return null;
    var name_buffer: [96]u8 = undefined;
    const name = memberSchemaName(&name_buffer, stmt.columnText(0), stmt.columnText(1)) orelse return null;
    @memcpy(buffer[0..name.len], name);
    return buffer[0..name.len];
}

fn standbyError(err: anyerror) Error {
    return switch (err) {
        error.ReplicationNeedsBootstrap => error.ReplicationNeedsBootstrap,
        error.ReplicationHistoryMismatch => error.ReplicationHistoryMismatch,
        error.ReplicationEnvelopeOutOfOrder => error.ReplicationEnvelopeOutOfOrder,
        error.ReplicationFormatCorrupt => error.ReplicationFormatCorrupt,
        error.UnsupportedZovaVersion => error.UnsupportedZovaVersion,
        error.NotZovaDatabase => error.NotZovaDatabase,
        error.CommitSetNeedsRepair => error.CommitSetNeedsRepair,
        error.NoMemory => error.NoMemory,
        else => mapError(err),
    };
}

/// The text of a column, "" for null. An error if there was no memory for it:
/// "" would be another path, name or id than the row has (#900).
fn columnText(statement: ?*sqlite.c.sqlite3_stmt, index: c_int) error{Sqlite}![]const u8 {
    const text = sqlite.c.sqlite3_column_text(statement, index) orelse
        return if (sqlite.c.sqlite3_errcode(sqlite.c.sqlite3_db_handle(statement)) & 0xff == sqlite.c.SQLITE_NOMEM) error.Sqlite else "";
    return std.mem.span(text);
}

/// `cwal.Options.store_id` (#407): the store id in the `_zova_meta` of
/// the store attached at slot `s`, read in the open transaction. False
/// when the table, the row or a valid 64-hex value is missing: such a
/// store cannot take part in a prepared transaction. An error when it could
/// not be read (#890).
// badbox-ignore zig/raw-sqlite-operation-bypass: it runs inside the engine's prepare or resolution, on its connection
fn readStoreId(conn: *Conn, s: usize, out: *[32]u8) cwal.Error!bool {
    var buf: [200]u8 = undefined;
    const sql = std.fmt.bufPrintSentinel(&buf, "select value from \"{s}\"._zova_meta where key = 'store_id'", .{conn.schemas[s]}, 0) catch return error.Io;
    var statement: ?*sqlite.c.sqlite3_stmt = null;
    defer _ = sqlite.c.sqlite3_finalize(statement);
    if (sqlite.zova_prepare(conn.db.?, sql.ptr, -1, 0, &statement, null) != sqlite.c.SQLITE_OK)
        return if (cwal.lacksTable(conn.db.?)) false else error.Sqlite;
    switch (sqlite.c.sqlite3_step(statement)) {
        sqlite.c.SQLITE_ROW => {},
        sqlite.c.SQLITE_DONE => return false,
        else => return error.Sqlite,
    }
    const value = try columnText(statement, 0);
    if (!isValidStoreId(value)) return false;
    _ = std.fmt.hexToBytes(out, value) catch return false;
    return true;
}

/// `cwal.Options.peek` (#710): the id of the store's last binding, and its
/// marker.
fn peekStore(path: [:0]const u8, owner: ?*sqlite.c.sqlite3, out: *cwal.Peek) cwal.Error!void {
    // The owner's connection stays the engine's.
    var db: sqlite.Database = if (owner) |handle| .{ .handle = handle } else openImmutable(path) catch return error.Sqlite;
    defer if (owner == null) db.deinit();
    errdefer out.damaged = sqlite.c.sqlite3_errcode(db.handle) & 0xff == sqlite.c.SQLITE_CORRUPT;
    out.marker = try cwal.markerOf(db.handle);
    var stmt = db.prepare("select value from _zova_meta where key = 'bound_set_id'") catch {
        // Not a store: it has no binding.
        return if (cwal.lacksTable(db.handle) or mutated("unread-binding-none")) {} else error.Sqlite;
    };
    defer stmt.deinit();
    if ((stmt.step() catch return error.Sqlite) != .row) return;
    const value = try columnText(stmt.handle, 0);
    if (isValidStoreId(value)) out.binding = value[0..64].*;
}

/// `cwal.Resolver` for a Zova set: main's binding rows and a bind's pending
/// key, read on the handle's own connection, so the committed frames in
/// main's WAL count too (#295 section 4.2): in a snapshot of main at a cut
/// (`Conn.listMembers`, #644), or, before recovery, on the connection that
/// owns main (`Conn.addWalListed`).
// badbox-ignore zig/raw-sqlite-operation-bypass: it runs inside the engine's begin, which a wrapper's step would start again
fn resolveMembers(conn: *Conn, out: *cwal.Listing) cwal.Error!void {
    const was_internal = conn.internal;
    conn.internal = true;
    defer conn.internal = was_internal;
    const db = conn.db.?;
    // In a relocation's recovery, `db` is an owner connection, whose own
    // routing lacks the moves.
    const routing = if (conn.relocation) |r| relocate.Relocation.of(r).routing else store_routing.forConnection(db) catch return error.Io;
    {
        var statement: ?*sqlite.c.sqlite3_stmt = null;
        defer _ = sqlite.c.sqlite3_finalize(statement);
        if (sqlite.zova_prepare(db, "select slot, role, name, path, store_id, bound_set_id from main._zova_bound_stores", -1, 0, &statement, null) == sqlite.c.SQLITE_OK) {
            while (true) {
                const rc = sqlite.c.sqlite3_step(statement);
                if (rc == sqlite.c.SQLITE_DONE) break;
                if (rc != sqlite.c.SQLITE_ROW) return error.Sqlite;
                const slot = sqlite.c.sqlite3_column_int64(statement, 0);
                if (slot < 1 or slot > max_bound_store_slot) return error.ProtocolViolation;
                var schema_buffer: [96]u8 = undefined;
                const schema = memberSchemaName(&schema_buffer, try columnText(statement, 1), try columnText(statement, 2)) orelse return error.ProtocolViolation;
                var path_buffer: [max_path_bytes]u8 = undefined;
                const path = store_routing.resolve(routing, .{
                    .slot = @intCast(slot),
                    .role = try columnText(statement, 1),
                    .name = try columnText(statement, 2),
                    .store_id = try columnText(statement, 4),
                    .bound_set_id = try columnText(statement, 5),
                    .path = try columnText(statement, 3),
                }, &path_buffer) catch return error.Io;
                try out.set(@intCast(slot), path, schema);
                const binding = try columnText(statement, 5);
                if (isValidStoreId(binding)) out.bindings[@intCast(slot)] = binding[0..64].*;
            }
        } else if (!std.mem.startsWith(u8, std.mem.span(sqlite.c.sqlite3_errmsg(db)), "no such table")) return error.Sqlite;
    }
    // The binder and openers hold the gate; other handles refresh without
    // it, at a begin or in fence recovery.
    if (!conn.gate_held and mutated("skip-pending-key")) return;
    var statement: ?*sqlite.c.sqlite3_stmt = null;
    defer _ = sqlite.c.sqlite3_finalize(statement);
    if (sqlite.zova_prepare(db, "select value from main._zova_meta where key = '" ++ pending_bind_key ++ "'", -1, 0, &statement, null) != sqlite.c.SQLITE_OK) return error.Sqlite;
    const rc = sqlite.c.sqlite3_step(statement);
    if (rc == sqlite.c.SQLITE_DONE) return;
    if (rc != sqlite.c.SQLITE_ROW) return error.Sqlite;
    const pending = PendingBind.parse(try columnText(statement, 0)) orelse return error.ProtocolViolation;
    // Another node's candidate is inert here (#402).
    if (!pending.ownedBy(routing.node)) return;
    if (out.paths[pending.slot] != null) return;
    var schema_buffer: [96]u8 = undefined;
    const schema = pending.schema(&schema_buffer) orelse return error.ProtocolViolation;
    out.set(pending.slot, pending.path, schema) catch return;
    out.pending |= @as(u32, 1) << @intCast(pending.slot);
}

/// After an `error.Sqlite` of CWAL: the error, and its detail, of the store
/// whose missing file made it. Null if another cause did.
pub fn takeMissingStore() ?Error {
    if (!available) return null;
    const path = cwal.missing.take() orelse return null;
    return missingStore(path, cwal.missing_schema.take());
}

/// A store that main's list names has no file at `path`: the error, and its
/// detail, that an open gives when main's database file lists it. A standby
/// has no `schema`: its rows name the source's files.
fn missingStore(path: []const u8, schema: ?[]const u8) Error {
    const found = blk: {
        const named = schema orelse {
            paths.ensurePathExists(path) catch |err| {
                filesystem.setDetail(err, "the standby's store file {s} is missing; put it back there, " ++ bound_stores.with_its_wal ++ ", or create this standby again from a new export", .{path});
                return err;
            };
            break :blk {};
        };
        const store = storeOfSchema(named) orelse break :blk paths.ensurePathExists(path);
        break :blk bound_stores.ensureStoreExists(store.role, store.name, path);
    };
    // It is back since.
    return if (found) |_| error.Busy else |err| err;
}

/// The store that `memberSchemaName` gave the name `schema`.
fn storeOfSchema(schema: []const u8) ?struct { role: []const u8, name: []const u8 } {
    for (std.enums.values(bound_stores.StoreKind)) |kind| {
        const rest = std.mem.cutPrefix(u8, schema, kind.role()) orelse continue;
        return .{ .role = kind.role(), .name = if (rest.len == 0) "default" else rest[1..] };
    }
    return null;
}

/// A store's attached schema name (#309): its role (`object_store`,
/// `vector_store`, `graph_store`) for the `default` store, `<role>_<name>`
/// otherwise. Null if it does not fit `buffer`.
pub fn memberSchemaName(buffer: []u8, role: []const u8, name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "default")) return std.fmt.bufPrint(buffer, "{s}", .{role}) catch null;
    return std.fmt.bufPrint(buffer, "{s}_{s}", .{ role, name }) catch null;
}

const filesystem = @import("filesystem.zig");
const replication_identity = @import("replication_identity.zig");
const replication = @import("../replication.zig");
const store_routing = @import("store_routing.zig");
const drop_lost = @import("drop_lost.zig");
const relocate = @import("relocate.zig");
const node_state = store_routing.node_state;
const repl_state = if (available) @import("../cwal/repl_state.zig") else struct {};
const protect = if (available) cwal.protect else struct {};

/// The WAL name suffix of a file of a replication-enabled set, in place of
/// `-wal` (P3, src/cwal/protect.zig).
pub const hidden_wal_suffix = "-zwal";
comptime {
    if (available) std.debug.assert(std.mem.eql(u8, hidden_wal_suffix, cwal.protect.hidden_wal_suffix));
}

/// Whether the database file `path` is in the protected layout (P3) of a
/// replication-enabled set: its raw bytes 18/19 hold 3. False for a missing
/// file, and in a build without CWAL.
pub fn isProtected(path: []const u8) Error!bool {
    if (!available) return false;
    return protect.isProtected(path) catch error.CantOpen;
}

/// What `readDatabaseBytes` found.
pub const DatabaseRead = enum { missing, short, full };

/// Read `buf.len` bytes of the database file `path` at `offset` without
/// SQLite's pager. Where CWAL is built (Linux, macOS) the read goes through
/// SQLite's unix VFS (`protect.readDatabaseFile`): a POSIX lock belongs to
/// the process, and closing a descriptor of our own would drop the locks
/// this process's connections hold on the file (#528). Elsewhere a plain
/// open: a Windows lock belongs to its handle, and the browser build has no
/// other connection to the file.
pub fn readDatabaseBytes(path: []const u8, buf: []u8, offset: u64) Error!DatabaseRead {
    if (available) return switch (protect.readDatabaseFile(path, buf, @intCast(offset)) catch return error.CantOpen) {
        .missing => .missing,
        .short => .short,
        .full => .full,
    };
    const io = paths.defaultIo();
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        else => error.CantOpen,
    };
    defer file.close(io);
    const read = file.readPositional(io, &.{buf}, offset) catch return error.CantOpen;
    return if (read == buf.len) .full else .short;
}

/// `path`'s WAL file name: `-wal`, or the hidden name of a protected file.
pub fn walPath(buffer: []u8, path: []const u8) Error![:0]u8 {
    const suffix = if (try isProtected(path)) hidden_wal_suffix else "-wal";
    return std.fmt.bufPrintSentinel(buffer, "{s}{s}", .{ path, suffix }, 0) catch error.CantOpen;
}

/// Open `path` read-only with `immutable=1` (filesystem.zig). A protected
/// file is read through the CWAL VFS, which undoes its page-1 transform;
/// SQLite's unix VFS would refuse it as not a database.
pub fn openImmutable(path: [:0]const u8) Error!sqlite.Database {
    const protected = try isProtected(path);
    hit("read-file");
    if (!protected) return filesystem.openImmutable(path);
    const uri = try filesystem.immutableUri(allocator, path);
    defer allocator.free(uri);
    return openThroughVfs(uri, sqlite.c.SQLITE_OPEN_READONLY | sqlite.c.SQLITE_OPEN_URI);
}

/// Open `path` read-only through SQLite, outside any protocol (as
/// `sqlite.Database.openWithFlags`); a protected file through the CWAL VFS,
/// which maps its WAL to the hidden name.
pub fn openReadOnly(path: [:0]const u8) Error!sqlite.Database {
    if (!try isProtected(path)) return filesystem.openExisting(path, .read_only);
    return openThroughVfs(path, sqlite.c.SQLITE_OPEN_READONLY);
}

/// Whether salvage reads the database at `path` through private files.
pub fn readsPrivately(path: [:0]const u8) bool {
    return if (available) cwal.private_files.reads(path) else false;
}

pub fn openThroughVfs(name: [:0]const u8, flags: c_int) Error!sqlite.Database {
    // Only a protected file or one of `PrivateFiles` comes here, and only a
    // CWAL build has them.
    if (!available) unreachable;
    ensureRegistered();
    var raw: ?*sqlite.c.sqlite3 = null;
    const rc = sqlite.c.sqlite3_open_v2(name.ptr, &raw, flags, "cwal");
    if (rc != sqlite.c.SQLITE_OK) {
        if (raw) |handle| _ = sqlite.c.sqlite3_close(handle);
        return mapSqliteResultCode(rc);
    }
    return .{ .handle = raw.? };
}

var registered = std.atomic.Value(u8).init(0);

/// Register the `cwal` VFS once per process.
pub fn ensureRegistered() void {
    if (registered.load(.acquire) == 2) return;
    if (registered.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
        cwal.register();
        registered.store(2, .release);
        return;
    }
    while (registered.load(.acquire) != 2) std.atomic.spinLoopHint();
}

pub fn mapError(err: anyerror) Error {
    if (available and err == error.ProtocolViolation) if (cwal.unclaimed.take()) |path| {
        filesystem.setDetail(error.CommitSetNeedsRepair, "a bind of {s} was interrupted, and the database that claimed this store last is no longer at its path, so Zova cannot tell whether the store is still this database's; nothing was changed; if the store is another database's, or you do not need it, move its file away and open this database again", .{path});
    };
    if (available and err == error.ProtocolViolation) if (cwal.marker_reset.take()) |path| {
        filesystem.setDetail(error.CommitSetNeedsRepair, "another database's bind of {s}, a store of this database, was interrupted or failed after this database stopped without closing, so Zova cannot tell whether this database's last commit is whole; nothing was changed; copy out what the files hold with zova salvage", .{path});
    };
    if (available and err == error.ProtocolViolation) if (cwal.store_changed.take()) |path| {
        const accept = if (cwal.store_changed_standby) "create this standby again from a new export" else "if this file is the one to use, accept it with zova relocate-stores, giving its present path";
        filesystem.setDetail(error.CommitSetNeedsRepair, "{s} was changed or replaced outside Zova since this database last used it, and it may be an older copy that lacks commits; nothing was changed; put the store's own file back, or {s}", .{ path, accept });
    };
    if (available and err == error.ProtocolViolation) if (cwal.lacks_commit.take()) |path| lacksCommitDetail(path);
    if (available and err == error.ProtocolViolation) if (cwal.relisted.take()) |schema| relistedDetail(schema);
    // Refused in the VFS: a member that no list before the open had.
    if (available and err == error.Sqlite) if (cwal.emptied.take()) |path| filesystem.refuseEmptied(path, error.CommitSetNeedsRepair) catch |refused| return refused;
    if (err == error.Sqlite) if (takeMissingStore()) |refused| return refused;
    if (available and err == error.MemberOwned) if (cwal.elsewhere.take()) |path| ownedElsewhereDetail(path);
    if (available and err == error.MemberOwned) if (cwal.shared.take()) |path| sharedStoreDetail(path);
    return switch (err) {
        error.Sqlite => error.SqliteError,
        error.Io => error.CantOpen,
        error.Broken, error.Fenced => error.CommitSetBroken,
        error.ProtocolViolation => error.CommitSetNeedsRepair,
        error.MemberOwned => error.MemberOwned,
        error.WriterBusy, error.Busy, error.Retry, error.Rebuild, error.Stale, error.Untranslated => error.Busy,
        error.Conflict => error.Conflict,
        error.MemberChanged => error.PreparedMemberChanged,
        error.ReplicationBackpressure => error.ReplicationBackpressure,
        error.ReplicationHistoryInvalidated => error.ReplicationHistoryInvalidated,
        error.ReplicationHistoryUnavailable => error.ReplicationHistoryUnavailable,
        error.ReplicationHistoryDiscontinuity => error.ReplicationHistoryDiscontinuity,
        error.ReplicationHistoryMismatch => error.ReplicationHistoryMismatch,
        error.ReplicationEnvelopeNotReady => error.ReplicationEnvelopeNotReady,
        error.InvalidArgument => error.InvalidArgument,
        error.ReplicationStateCorrupt => error.ReplicationFormatCorrupt,
        error.UnsupportedZovaVersion => error.UnsupportedZovaVersion,
        else => error.SqliteError,
    };
}

/// The detail of an open refused because the member at `path` lacks a commit
/// that another member has under newer ones (#937).
fn lacksCommitDetail(path: []const u8) void {
    const wal = cwal.lacks_commit_wal.take() orelse return;
    const format = "{s} lacks a commit that another file of this database has with newer ones after it, as if {s} was lost, cut short or replaced by an older copy; nothing was changed; put that file back as it was, or restore a backup";
    const drop = "to give up this store and all its data, move its file away, " ++ bound_stores.with_its_wal ++ ", and run `zova drop-lost-stores`";
    // `zova salvage` does not read the files of a replication-enabled set.
    const replicated = std.mem.endsWith(u8, wal, "-zwal");
    const args = .{ path, wal };
    if (cwal.lacks_commit_main) {
        if (replicated) filesystem.setDetail(error.CommitSetNeedsRepair, format, args) else filesystem.setDetail(error.CommitSetNeedsRepair, format ++ "; to copy what each file holds, run `zova salvage`", args);
    } else {
        if (replicated) filesystem.setDetail(error.CommitSetNeedsRepair, format ++ "; " ++ drop, args) else filesystem.setDetail(error.CommitSetNeedsRepair, format ++ "; to copy what each file holds, run `zova salvage`; " ++ drop, args);
    }
}

/// The detail of an open refused because a relocation saved a new path of the
/// store `schema` and ended before main's database file had it, and there is a
/// file at the path before it (#820). Another open cannot tell which file is
/// the store's; a relocation is told.
fn relistedDetail(schema: []const u8) void {
    const store = storeOfSchema(schema) orelse return;
    const old = cwal.relisted_from.take() orelse return;
    const new = cwal.relisted_to.take() orelse return;
    const format = "a relocation saved {s} as the path of the {s} \"{s}\" but did not finish, and there is a file at its path before that, {s}; nothing was changed; save the store's present path with `zova relocate-stores`, naming in one call every store that the relocation moved";
    const args = .{ new, store.role, store.name, old };
    if (filesystem.canAccess(new, .{})) {
        filesystem.setDetail(error.CommitSetNeedsRepair, format, args);
    } else filesystem.setDetail(error.CommitSetNeedsRepair, format ++ ", or, if the file at its path before that is the store's newest one and not an older copy, move it to the saved path, " ++ bound_stores.with_its_wal, args);
}

/// The message for a read-write open refused because every writer slot is
/// taken.
pub const writer_limit_message = std.fmt.comptimePrint("every CWAL writer slot is taken: a set admits at most {d} read-write handles at once; close one, or open read-only", .{if (available) cwal.max_writers else 64});

/// Detail for the last failed open on this thread, and the error it goes
/// with (`takeOpenDetail`).
threadlocal var open_detail: ?struct { err: anyerror, text: []const u8 } = null;

/// The detail of this thread's last failed CWAL open, if it failed with
/// `err`. Clears it.
pub fn takeOpenDetail(err: anyerror) ?[]const u8 {
    const detail = open_detail orelse return null;
    open_detail = null;
    return if (detail.err == err) detail.text else null;
}

/// The detail of `err`, an open refused because recovery could not open a
/// side file of the member `path` for writing: names those that this process
/// cannot write. SQLite creates them with the permissions of the database
/// file, and they stay when that file is made writable again. False, and no
/// detail, when both are writable or missing.
fn unwritableSideFilesDetail(err: Error, path: []const u8) bool {
    var buffers: [2][max_path_bytes]u8 = undefined;
    var files: [2][]const u8 = undefined;
    var len: usize = 0;
    for ([_][]const u8{ "-shm", "-wal" }, &buffers) |suffix, *buffer| {
        const file = std.fmt.bufPrint(buffer, "{s}{s}", .{ path, suffix }) catch return false;
        if (!filesystem.canAccess(file, .{}) or filesystem.isWritable(file)) continue;
        files[len] = file;
        len += 1;
    }
    switch (len) {
        0 => return false,
        1 => filesystem.setDetail(err, "{s} must be writable, but this process cannot write it; make it writable and open the database again", .{files[0]}),
        else => filesystem.setDetail(err, "{s} and {s} must be writable, but this process cannot write them; make them writable and open the database again", .{ files[0], files[1] }),
    }
    return true;
}

/// The detail of a writable open refused because the set holds prepared
/// transactions of another installation of main (#407, decisions 7.6): a
/// file-level copy, restore or cross-file-system move. Names the ids. False
/// when there are none.
fn foreignPreparesDetail(path: []const u8) bool {
    var ids: [cwal.max_holds]cwal.Xid = undefined;
    const n = cwal.Conn.foreignSidecars(path, &ids) catch return false;
    if (n == 0) return false;
    var list_buffer: [cwal.max_holds * 33]u8 = undefined;
    var list: std.ArrayList(u8) = .initBuffer(&list_buffer);
    for (ids[0..@min(n, ids.len)], 0..) |*xid, i| {
        if (i > 0) list.appendAssumeCapacity(' ');
        list.appendSliceAssumeCapacity(&std.fmt.bytesToHex(xid.*, .lower));
    }
    filesystem.setDetail(error.CommitSetNeedsRepair, "{s} has {d} prepared transactions made on another installation of this database (a file-level copy, a restore or a move across file systems): {s}; read-write opens are refused and nothing was changed; only the original installation can resolve them; this copy can still be opened read-only, inspected or salvaged", .{ path, n, list.items });
    return true;
}

/// The detail of an open refused because a commit marker names a store in
/// `absent` slots, which the open did not have: the first of them that
/// main's database file lists at a path with no file (#629). False, and no
/// detail, when it lists none, as when only main's WAL holds the store's row.
fn absentStoreDetail(path: [:0]const u8, routing: *const store_routing.Routing, absent: u32) bool {
    if (absent == 0) return false;
    var db = openImmutable(path) catch return false;
    defer db.deinit();
    var stmt = db.prepare("select slot, role, name, path, store_id, bound_set_id from _zova_bound_stores order by slot") catch return false;
    defer stmt.deinit();
    while ((stmt.step() catch return false) == .row) {
        const slot = std.math.cast(u5, stmt.columnInt64(0)) orelse return false;
        if (absent & (@as(u32, 1) << slot) == 0) continue;
        var path_buffer: [max_path_bytes]u8 = undefined;
        const store = store_routing.resolve(routing, .{
            .slot = slot,
            .role = stmt.columnText(1),
            .name = stmt.columnText(2),
            .store_id = stmt.columnText(4),
            .bound_set_id = stmt.columnText(5),
            .path = stmt.columnText(3),
        }, &path_buffer) catch return false;
        paths.ensurePathExists(store) catch {
            bound_stores.missingStoreDetail(error.CommitSetNeedsRepair, stmt.columnText(1), stmt.columnText(2), store);
            return true;
        };
    }
    return false;
}

/// The detail of an open refused because a prepare file is damaged (#416).
/// Names the first one.
fn damagedPreparesDetail(path: []const u8) void {
    var ids: [cwal.max_holds]cwal.Xid = undefined;
    const n = cwal.Conn.liveSidecars(path, &ids, false) catch return;
    for (ids[0..@min(n, ids.len)]) |*xid| {
        if (prepareFileState(path, xid) != .damaged) continue;
        return prepareFileDetail(path, xid, "is damaged");
    }
}

const PrepareFileState = enum { valid, damaged, missing, unreadable };

fn prepareFileState(path: []const u8, xid: *const cwal.Xid) PrepareFileState {
    const found = cwal.Conn.readSidecar(path, xid) catch |err| switch (err) {
        error.ProtocolViolation => return .damaged,
        error.Io => return .unreadable,
    };
    var sidecar = found orelse return .missing;
    sidecar.deinit();
    return .valid;
}

fn prepareFileDetail(path: []const u8, xid: *const cwal.Xid, comptime problem: []const u8) void {
    var buffer: [1100]u8 = undefined;
    const file = cwal.Conn.sidecarPath(&buffer, path, xid, false) catch return;
    filesystem.setDetail(error.CommitSetNeedsRepair, "the prepare file {s} " ++ problem ++ "; its transaction is still prepared: restore the file instead of retrying, and do not salvage the database to get past this, since a salvage drops every prepared transaction", .{file});
}

/// What an open read of the set before it had the gate (#791). Another
/// handle can bind or relocate a store, switch replication or promote the
/// standby in between, and close. `cwal.Conn.open` asks again under the gate.
const Unlocked = struct {
    path: [:0]const u8,
    is_standby: bool,
    routing: ?*store_routing.Routing,
    members: *const Members,
    look: *Look,
    /// Why the set could not be read again. It ends the open.
    failed: ?Error = null,

    fn current(context: *anyopaque) cwal.Current.Answer {
        const self: *Unlocked = @ptrCast(@alignCast(context));
        self.look.confirmed = true;
        const same = self.unchanged() catch |err| {
            // The open that starts again meets an error of the set itself,
            // and reports it. It does so once: the second reading has fewer
            // free file descriptors than the first, and may fail where the
            // first one never does.
            if (mutated("open-error-restarts") or (Look.explained(err) and !self.look.failed_check)) {
                self.look.failed_check = true;
                return .changed;
            }
            self.failed = err;
            return .failed;
        };
        self.look.failed_check = false;
        return if (same) .same else .changed;
    }

    /// `cwal.Current.stores` (#930). An open checks the same once more when
    /// SQL sees the stores.
    fn stores(context: *anyopaque, conn: *Conn, owners: *const [cwal.max_members]?*sqlite.c.sqlite3) bool {
        const self: *Unlocked = @ptrCast(@alignCast(context));
        checkStores(conn, owners) catch |err| {
            self.failed = err;
            return false;
        };
        return true;
    }

    fn checkStores(conn: *Conn, owners: *const [cwal.max_members]?*sqlite.c.sqlite3) Error!void {
        // The connections stay the engine's.
        var main: sqlite.Database = .{ .handle = owners[0] orelse return };
        var rows = try bound_stores.loadBoundStoreRows(allocator, &main);
        defer rows.deinit(allocator);
        for (rows.items) |*row| {
            if (!conn.has(row.slot)) continue;
            var store: sqlite.Database = if (owners[row.slot]) |owner| .{ .handle = owner } else try openQuietly(conn.paths[row.slot]);
            defer if (owners[row.slot] == null) store.deinit();
            try bound_stores.validateStoreAlone(&store, row, conn.paths[row.slot]);
        }
    }

    fn unchanged(self: *const Unlocked) Error!bool {
        try failReading("open-check-");
        // A standby's members are its applier's (`standbyListMoved`), until
        // it is promoted.
        if (self.is_standby) return replication_sidecar.exists(self.path) and !standby.promoting(self.path);
        const routing = self.routing.?;
        const node = try store_routing.readNodeState(self.path);
        if (!node_state.same(if (node) |*n| n else null, routing.node)) return false;
        var members = try listedMembers(self.path, routing, true);
        defer members.deinit();
        return members.same(self.members);
    }
};

/// What an open reads before it has the gate can be half of a change that
/// another handle is making, and fail for that reason alone. So the caller of
/// `open` reads again after such an error, this time while nobody can change
/// the set (`hold`), and believes only that second error.
pub const Look = struct {
    gate: c_int = -1,
    /// An error of the open now is one of the set: it was read under the
    /// gate, here or by `cwal.Conn.open`.
    confirmed: bool = false,
    /// The last reading under the gate failed with an error that a change of
    /// the set explains (`Unlocked.current`).
    failed_check: bool = false,
    /// An attempt rolled back a commit that a crash had interrupted.
    rolled_back: bool = false,
    /// The system did not say whether a listed store is there or what its
    /// header is, so the check of its journal mode is still to do
    /// (`refuseStoreOutOfWal`).
    mode_unchecked: bool = false,
    /// How long this open still waits for other processes.
    patience: if (available) cwal.Patience else void,
    /// The pause before the next attempt.
    pause_us: u32 = 1000,

    pub fn init(busy_timeout_ms: u32) Look {
        return .{ .patience = if (available) .init(busy_timeout_ms) else {} };
    }

    /// Call before each reading of the set.
    pub fn begin(_: *Look) void {
        // What a plain read of a file answers once another handle switched
        // replication on, after the open had looked which layout the file
        // has (`openImmutable`).
        sqlite.not_a_database = false;
    }

    /// Whether another handle that is changing the set, or changed it, can be
    /// the cause of `err`. Any other error, for want of file descriptors or
    /// memory for example or of a failed read, is the caller's at once.
    fn explained(err: OpenError) bool {
        return switch (err) {
            error.CommitSetNeedsRepair,
            error.CommitSetBroken,
            error.BoundStoreNotFound,
            error.BoundStoreInvalid,
            error.MemberOwned,
            error.Corrupt,
            error.PreparedMemberChanged,
            error.ReplicationNeedsBootstrap,
            error.ReplicationStandby,
            => true,
            else => false,
        };
    }

    /// The error of a call that gives up. Its detail must not say that
    /// nothing was changed after a rollback.
    pub fn gaveUp(self: *const Look, err: OpenError) Error {
        if (available and self.patience.ended) {
            filesystem.setDetail(error.Busy, "another process kept the database, or one of its store files, to itself for longer than this open waits, which is the busy timeout but at least {d} seconds; it may be recovering the database, moving a store or switching replication, or it may be stopped; try again, or raise the busy timeout", .{cwal.Patience.least_ms / 1000});
            return error.Busy;
        }
        if (self.rolled_back and !mutated("rollback-untold")) filesystem.correctDetail("nothing was changed", "a commit that a crash had interrupted was rolled back, and nothing else was changed");
        return @errorCast(err);
    }

    /// Wait until no handle holds the set of `path` alone, and keep the gate,
    /// without which none can begin to, until `release`. False if this
    /// process cannot: the set has no such files, or they are not writable.
    pub fn hold(self: *Look, path: []const u8) bool {
        if (!available or mutated("open-error-unconfirmed")) return false;
        self.confirmed = true;
        const os = cwal.os;
        const gate = openLockFile(path, "gate") orelse return false;
        const alive = openLockFile(path, "alive") orelse {
            os.close(gate);
            return false;
        };
        defer os.close(alive);
        while (true) {
            self.patience.lock(gate) catch break;
            os.lockFile(alive, .shared, .no_wait) catch |err| {
                if (err != error.Busy) break;
                // That handle needs the gate to finish.
                os.unlockFile(gate);
                if (!self.patience.pause(1000)) break;
                continue;
            };
            self.gate = gate;
            return true;
        }
        os.close(gate);
        return false;
    }

    /// `open` takes the gate itself.
    pub fn release(self: *Look) void {
        if (available and self.gate >= 0) cwal.os.close(self.gate);
        self.gate = -1;
    }

    fn openLockFile(path: []const u8, name: []const u8) ?c_int {
        var buffer: [std.c.PATH_MAX]u8 = undefined;
        const file = std.fmt.bufPrintSentinel(&buffer, "{s}-cwal-{s}", .{ path, name }, 0) catch return null;
        return cwal.os.open(file, .{ .access = .read_write }) catch null;
    }

    /// Whether the open that failed with `err` starts again.
    pub fn again(self: *Look, path: []const u8, err: OpenError) bool {
        self.release();
        // `Busy` says nothing about the set, and may have taken the whole
        // busy timeout.
        if (err == error.Busy) return false;
        if (err != error.OpenAgain) {
            if (self.confirmed or !(explained(err) or (err == error.SqliteError and sqlite.not_a_database) or mutated("open-error-restarts")) or !self.hold(path)) return false;
            filesystem.clearDetail();
            return true;
        }
        self.confirmed = false;
        if (!available) return true;
        defer self.pause_us = @min(2 * self.pause_us, 10_000);
        return self.patience.pause(self.pause_us);
    }
};

/// Test hook: the reading of the set by an open fails with the error that
/// CWAL_FAIL_TAG names after `tag`.
fn failReading(comptime tag: []const u8) Error!void {
    if (!available) return;
    inline for (.{ .{ "descriptors", error.CantOpen }, .{ "memory", error.NoMemory }, .{ "io", error.SqliteError }, .{ "repair", error.CommitSetNeedsRepair } }) |case| {
        if (cwal.fault.shouldFail(tag ++ case[0])) return case[1];
    }
}

/// Main's member list before the open. `gated`: this open has the gate.
fn listedMembers(path: [:0]const u8, routing: *const store_routing.Routing, gated: bool) Error!Members {
    return readMembers(path, routing) catch |err| switch (err) {
        // A crash during a checkpoint of main leaves its database file torn
        // until the next checkpoint. Open with main alone: an opener that
        // finds no other handle adds the stores main lists through its WAL
        // before recovery (`cwal.Conn.addWalListed`); another opener attaches
        // the page's members after the open (`reconcileOpen`).
        error.Corrupt => try mainOnly(path),
        // The same, or main is damaged. To look at its WAL can keep another
        // opener from recovering the set, so not without the gate: the open
        // starts again with it (`Look.again`).
        error.BoundStoreInvalid => if (gated and !try listDamaged(path) and !mutated("stale-rows-refused")) try mainOnly(path) else return err,
        else => return err,
    };
}

/// Whether main's store list is invalid with the commits in its WAL, too. An
/// open that cannot tell goes on, and reports what it finds.
fn listDamaged(path: [:0]const u8) Error!bool {
    if (mutated("damaged-list-stale")) return false;
    var db = openQuietly(path) catch |err| return if (err == error.NoMemory) err else false;
    defer db.deinit();
    var rows = bound_stores.loadBoundStoreRows(allocator, &db) catch |err| return switch (err) {
        error.NoMemory => err,
        else => err == error.BoundStoreInvalid,
    };
    defer rows.deinit(allocator);
    const value = metadataValueAlloc(allocator, &db, pending_bind_key) catch |err| return if (err == error.NoMemory) err else false;
    defer if (value) |v| allocator.free(v);
    return if (value) |v| PendingBind.parse(v) == null else false;
}

/// How often a standby reader recovers again after finding itself alone
/// (`open`) before it gives up with `Busy`.
const max_standby_open_attempts = 100;

/// Open the CWAL set whose main file is `path`: member ownership, the open
/// gate, recovery, then SQLite, with the bound stores attached under their
/// usual schema names. A read-write open takes one of the set's
/// `max_writers` writer slots (`Busy` when every one is taken); a
/// read-only open is a reader.
/// Fail closed (r3-decisions 7.2): a set whose files show replication (a
/// protected main or a `<main>-repl` directory) but which has no node state
/// lost it, and its routing and history cannot be known. A set that never
/// enabled replication has neither and needs no node state.
fn refuseMissingNodeState(path: [:0]const u8) Error!void {
    if (mutated("node-missing-ok")) return;
    const protected = try isProtected(path);
    const history = blk: {
        var buffer: [std.c.PATH_MAX]u8 = undefined;
        const dir = std.fmt.bufPrintSentinel(&buffer, "{s}" ++ repl_state.dir_suffix, .{path}, 0) catch return error.CantOpen;
        break :blk protect.exists(dir.ptr);
    };
    if (!protected and !history) return;
    filesystem.setDetail(error.CommitSetNeedsRepair, "{s} has {s} but no node state ({s}-node); it was lost or the set was copied without it, so the set's store routing and replication history are unknown. Restore the node state, or salvage the set", .{ path, if (protected) "replication-protected files" else "a replication history (-repl)", path });
    return error.CommitSetNeedsRepair;
}

/// The node's marker floor (#406): a promoted node's members hold the
/// source's markers, and the counter starts past them.
fn markerFloor(routing: ?*store_routing.Routing) u64 {
    if (!available) return 0;
    const r = routing orelse return 0;
    const node = r.node orelse return 0;
    return node.marker_floor;
}

/// `OpenAgain`: another handle holds the set alone, or changed what this open
/// had read. `zova.Database` starts its open again (`Look.again`).
pub const OpenError = Error || error{OpenAgain};

/// With `relocation`, its moves' files take the place of the recorded ones,
/// for as long as the handle is open (relocate.zig). With `drop`, the set is
/// opened without the lost stores it names (drop_lost.zig).
pub fn open(path: [:0]const u8, options: OpenOptions, relocation: ?*relocate.Relocation, drop: ?*drop_lost.Drop, look: *Look) OpenError!*Conn {
    if (!available) return error.UnsupportedZovaVersion;
    // A replication standby (#363): read-only handles follow its applier
    // (R4, R5). A read-write open was refused before (`ReplicationStandby`).
    const is_standby = options.read_only and replication_sidecar.exists(path);
    // A standby being promoted (#365) opens no reader until it is a set.
    if (is_standby and standby.promoting(path)) return unfinishedPromotion(path, look);
    return openSet(path, options, relocation, drop, look, is_standby) catch |err| {
        // A promotion moves the files whose names this open has read. The
        // one that starts again is `Busy` until they are, then opens the
        // new set.
        if (is_standby and err != error.Busy and !mutated("standby-error-unconfirmed") and (standby.promoting(path) or !replication_sidecar.exists(path))) return error.OpenAgain;
        return err;
    };
}

/// The answer to a reader of a standby whose promotion began: `Busy` while a
/// process does it, which holds the set alone (`cwal.Conn.closeAlone`).
/// Without one it was interrupted, and only another promotion ends that
/// (#804).
fn unfinishedPromotion(path: [:0]const u8, look: *Look) OpenError {
    if (!available or mutated("dead-promotion-busy")) return error.Busy;
    const os = cwal.os;
    // Under the gate, which `look` may have: a promotion gives the set up for
    // a moment to take it alone (`cwal.Conn.takeAlone`).
    const gate = if (look.gate >= 0) -1 else Look.openLockFile(path, "gate") orelse return error.Busy;
    defer if (gate >= 0) os.close(gate);
    if (gate >= 0) look.patience.lock(gate) catch return error.Busy;
    const alive = Look.openLockFile(path, "alive") orelse return error.Busy;
    defer os.close(alive);
    os.lockFile(alive, .shared, .no_wait) catch return error.Busy;
    if (!standby.promoting(path)) return error.OpenAgain;
    look.confirmed = true;
    filesystem.setDetail(error.CommitSetNeedsRepair, "a promotion of {s} was interrupted; open the standby and promote it again, as \"zova replication standby promote\" does, to finish it", .{path});
    return error.CommitSetNeedsRepair;
}

fn openSet(path: [:0]const u8, options: OpenOptions, relocation: ?*relocate.Relocation, drop: ?*drop_lost.Drop, look: *Look, is_standby: bool) OpenError!*Conn {
    open_detail = null;
    ensureRegistered();
    // Test point: a reader found a standby and has read nothing of it yet.
    if (is_standby) cwal.test_delay.hit("standby-found");
    // A standby's reader may recover it, which takes the gate.
    if (is_standby) look.release();
    try failReading("open-read-");
    // The set's routing, read once (G9) and kept with the connection.
    var routing: ?*store_routing.Routing = if (is_standby) null else try store_routing.load(path);
    defer if (routing) |r| r.deinit();
    if (routing) |r| if (r.node == null) try refuseMissingNodeState(path);
    if (relocation) |r| {
        routing.?.moves = r.moves;
        r.routing = routing.?;
    }
    var attempts: usize = 0;
    const conn = while (true) : (attempts += 1) {
        cwal.forgetNamed();
        // A standby reader keeps the applier that recovered the standby
        // until its own handle has the set open (`recoverForReader`).
        var recovery = if (is_standby) standby.recoverForReader(path, &look.patience) catch |err| return standbyError(err) else null;
        defer if (recovery) |*applier| applier.close();
        var members = if (is_standby) try standbyMembers(path) else try listedMembers(path, routing.?, look.gate >= 0);
        defer members.deinit();
        if (look.mode_unchecked and !is_standby) for (members.paths[1..members.len], members.slots[1..members.len]) |store, slot| {
            if (members.pending & @as(u32, 1) << @intCast(slot) != 0) continue;
            if (try isOutOfWal(store, false)) return wal_mode.refuseFileOutOfWal(store);
        };
        var unlocked: Unlocked = .{ .path = path, .is_standby = is_standby, .routing = routing, .members = &members, .look = look };
        // Test point: a standby reader has its member list, from the apply
        // record, and has not opened yet.
        if (is_standby) cwal.test_delay.hit("standby-members");
        var member_paths: [max_set_members][]const u8 = undefined;
        var member_schemas: [max_set_members][:0]const u8 = undefined;
        for (0..members.len) |index| {
            member_paths[index] = members.paths[index];
            member_schemas[index] = members.schemas[index];
            try filesystem.requireCwal(members.paths[index], if (index == 0) .main else .store);
            // The caller checked main's directory.
            if (index != 0) try filesystem.refuseNetwork(members.paths[index]);
        }
        var cwal_options: cwal.Options = .{
            .mode = .cwal,
            .role = if (options.read_only) .reader else .writer,
            .schemas = member_schemas[0..members.len],
            .slots = members.slots[0..members.len],
            .require_markers = true,
            // SQLite's default, as on a plain set.
            .autocheckpoint = 1000,
            .resolver = if (is_standby) standby.readerResolver else resolveMembers,
            .pending = members.pending,
            .replica = is_standby,
            .replication = members.replication,
            .hold_gate = is_standby,
            .store_id = readStoreId,
            .ctr_floor = markerFloor(routing),
            .missing = members.missing,
            .relocation = if (relocation) |r| &r.engine else null,
            .lost = if (drop) |d| &d.engine else null,
            .current = .{ .context = &unlocked, .check = Unlocked.current, .stores = if (is_standby) null else Unlocked.stores },
            .peek = if (is_standby) null else peekStore,
            .shares = if (is_standby) null else sharesStore,
            .rows_unread = members.rows_unread,
            .patience = &look.patience,
        };
        if (options.busy_timeout_ms != 0) cwal_options.busy_timeout_ms = std.math.cast(c_int, options.busy_timeout_ms) orelse std.math.maxInt(c_int);
        look.release();
        const attempt = cwal.Conn.open(member_paths[0..members.len], cwal_options);
        look.rolled_back = look.rolled_back or cwal.recovery_dropped;
        const opened = attempt catch |err| {
            // Not every return below reports it.
            defer cwal.missing.len = 0;
            if (err == error.OpenAgain) return error.OpenAgain;
            if (unlocked.failed) |failed| return failed;
            // An apply changed the standby's members after this handle read
            // its list, and may have removed a listed store's file since
            // (#594): list them again.
            if (is_standby and attempts < max_standby_open_attempts and standbyListMoved(path, members.cut_generation)) continue;
            if (err == error.WriterBusy) open_detail = .{ .err = error.Busy, .text = writer_limit_message };
            if (relocation) |r| if (r.refusedError(path, drop != null)) |refused| return refused;
            if (drop) |d| if (d.refusedError()) |refused| return refused;
            if (drop != null and err == error.ProtocolViolation) if (cwal.store_changed.take()) |changed| {
                filesystem.setDetail(error.CommitSetNeedsRepair, "{s} was changed or replaced outside Zova since this database last used it, and it may be an older copy that lacks commits; nothing was changed; put the store's own file back, or, if this file is the one to use, name it with its present path in the same call", .{changed});
                return error.CommitSetNeedsRepair;
            };
            if (cwal.recovery_unopened) |slot| {
                const index = std.mem.indexOfScalar(u8, members.slots[0..members.len], slot);
                if (index) |n| if (unwritableSideFilesDetail(mapError(err), members.paths[n])) return mapError(err);
            }
            if (err == error.ProtocolViolation) {
                if (relocation) |r| if (r.sharedPathDetail(path, members.paths[0..members.len])) return mapError(err);
                const named = if (routing) |r| absentStoreDetail(path, r, cwal.recovery_absent) else false;
                if (!named and (options.read_only or !foreignPreparesDetail(path))) damagedPreparesDetail(path);
            }
            return mapError(err);
        };
        if (!is_standby) {
            store_routing.attach(opened.db.?, routing.?) catch |err| {
                routing = null;
                opened.close();
                return err;
            };
            routing = null;
            break opened;
        }
        // The standby was busy at `recoverForReader`, and this handle
        // recovered the set alone: the applier closed or died since. A dead
        // one may have left an apply its record does not name, which only
        // redo repairs (#363). Close under the gate kept since the `-alive`
        // check, so that no handle opens on that state, and recover again.
        if (recovery == null and opened.recovered_alone) {
            opened.close();
            if (attempts == max_standby_open_attempts) return error.Busy;
            continue;
        }
        // A promotion fenced the standby while this handle waited for the
        // gate (#365), and ended: it holds the set alone. Look again.
        if (standby.promoting(path)) {
            opened.close();
            return error.OpenAgain;
        }
        opened.unlockGate();
        break opened;
    };
    errdefer conn.close();
    const coordination = try allocator.create(Coordination);
    coordination.* = .{ .conn = conn, .coordinator = undefined };
    const coordinator = &coordination.coordinator;
    coordinator.* = .{
        .context = coordination,
        .writes = conn.role == .writer,
        .begin = begin,
        .prepare_commit = prepareCommit,
        .at_start = atStart,
        .end_commit = endCommit,
        .commit_refused = commitRefused,
        .footprint_violation = footprintViolation,
        .denied_reason = deniedReason,
        .reads_schema = readsSchema,
        .refuse_undone = refuseUndone,
        .reads_undone = readsUndone,
        .count_reads = countReads,
        .set_authorizer = setAuthorizer,
        .savepoint = savepoint,
        .begin_statement_read = beginStatementRead,
        .begin_statement_write = beginStatementWrite,
        .join_statement = joinStatement,
        .commit_statements = commitStatements,
        .prepare_open_write = prepareOpenWrite,
        .open_write_marked = openWriteMarked,
        .end_statement_read = endStatementRead,
        .in_statement_read = inStatementRead,
        .rolled_back = rolledBack,
        .refused_commit = refusedCommit,
        .set_busy_timeout = setBusyTimeout,
        .refusal = refusal,
        .recover_statement = recoverStatement,
        .reads_unfinished = readsUnfinished,
        .kept_statement = keptStatement,
    };
    var db = connection(conn);
    // SQLite calls `destroyCoordinator` if this fails, too.
    try db.setCoordinator(coordinator, destroyCoordinator);
    conn.on_rollback = sqlite.rolledBackInStep;
    conn.lost_part = sqlite.lostPartInStep;
    conn.on_undone = sqlite.queriesUndone;
    try reconcileOpen(conn);
    return conn;
}

/// After the open, with SQL seeing main's WAL as well (#295 section 4.8):
/// reconcile under the gate. A bind holding it reconciles itself, so then
/// this handle only refreshes its attachments. A reader never changes the
/// set's members (#644): it follows the list and the page as they are.
fn reconcileOpen(conn: *Conn) Error!void {
    // A standby's membership is its applier's: only follow it.
    if (conn.replica) return conn.refreshMembers(true) catch |err| mapError(err);
    if (conn.owned_elsewhere != 0) try checkOwnedElsewhere(conn);
    if (conn.role != .writer and !mutated("reader-reconciles")) return conn.refreshMembers(true) catch |err| mapError(err);
    conn.lockGate() catch |err| {
        if (err != error.Busy) return mapError(err);
        return conn.refreshMembers(true) catch |e| mapError(e);
    };
    defer conn.unlockGate();
    // A commit on main that is still in progress past the wait: this handle
    // only follows the list and the page, as when another holds the gate. It
    // reads both at a cut and changes no slot, so nothing depends on how the
    // commit ends; if it changes the members, the next begin lists again.
    // The set waits for a later writer's open for its repairs.
    conn.settleMain() catch |err| {
        if (err != error.Busy or mutated("open-waits-or-fails")) return mapError(err);
        return conn.refreshMembers(true) catch |e| mapError(e);
    };
    try reconcileHeld(conn, .leave);
}

/// The open left out stores that main's database file lists but another
/// set owns (#295 section 9.3). Main's SQL, which sees its WAL, decides:
/// a store it no longer lists (the removal or the undo committed, or the
/// key is gone) is stale, and the open goes on without it, as with one
/// that only a dead bind's pending key lists (#710); one with a row belongs
/// to this set: `MemberOwned`. Without a record, the binding of the row
/// decides first (#917): the refresh claims the store, or refuses it.
fn checkOwnedElsewhere(conn: *Conn) Error!void {
    var listing: cwal.Listing = .{};
    defer listing.deinit();
    _ = conn.listMembers(&listing) catch |err| return mapError(err);
    for (1..cwal.max_members) |slot| {
        if (conn.owned_elsewhere & (@as(u32, 1) << @intCast(slot)) == 0) continue;
        const path = listing.paths[slot] orelse continue;
        if (listing.pending & (@as(u32, 1) << @intCast(slot)) != 0) continue;
        if (conn.elsewhere_unnamed & (@as(u32, 1) << @intCast(slot)) != 0 and !mutated("unnamed-refused")) {
            if (conn.refreshMembers(true)) |_| continue else |err| if (err != error.MemberOwned) return mapError(err);
            // It refused another one.
            if (conn.present & (@as(u32, 1) << @intCast(slot)) != 0) continue;
        }
        ownedElsewhereDetail(path);
        return error.MemberOwned;
    }
}

pub fn ownedElsewhereDetail(path: []const u8) void {
    var buffer: [1300]u8 = undefined;
    const recorded = cwal.Conn.recordedOwner(path, &buffer) catch null;
    filesystem.setDetail(error.MemberOwned, "{s}, which this database lists as its store, was bound to another database{s}{s}; put this database's own copy of the store back, or copy out what this database holds with zova salvage", .{ path, if (recorded == null) "" else ", ", recorded orelse "" });
}

/// The store at `path` is listed by the database that its record names and
/// by the one that was to use it (#632).
pub fn sharedStoreDetail(path: []const u8) void {
    var buffer: [1300]u8 = undefined;
    const other = (cwal.Conn.recordedOwner(path, &buffer) catch null) orelse "another database";
    filesystem.setDetail(error.MemberOwned, "{s} is also a store of {s}: one of the two databases is a file copy of the other, and a store file belongs to one database; to copy a database, use zova backup; to keep this copy, copy each store file and give it the copies with zova relocate-stores; or remove {s} if it is no longer used", .{ path, other, other });
}

/// Under the gate, so no membership change is in progress: bring the
/// page's membership in line with main's lists (#295 section 4.8). A
/// pending slot whose row exists becomes active; a slot that neither a row
/// nor the pending key lists is stale and leaves the set; a pending key
/// with no row is an abandoned bind, which a writer deletes. Then this
/// handle attaches and detaches to match; a detached store's ownership is
/// kept until main's database file no longer lists it.
///
/// A commit on main whose writer died is finished or rolled back first, so
/// the list is final (#644): read before that, it would lack a store whose
/// bind recovery then keeps, or have one it drops. A row whose slot the page
/// lacks, as an earlier version left it after reading such a list, gets its
/// slot back. No row is ever deleted here.
///
/// Undoing an abandoned bind writes main. While a prepared transaction
/// holds main, this fails with `Busy` and changes nothing.
pub fn reconcile(conn: *Conn) Error!void {
    return reconcileHeld(conn, .refuse);
}

/// What `reconcileHeld` does about an abandoned bind while a prepared
/// transaction holds main: fail with `Busy`, or leave its key and slot as
/// they are for a later reconcile. Only an open leaves it (#755): only a
/// read-write handle can resolve that transaction, so an open that failed
/// would lock the set for good. The store stays pending, as while a bind
/// runs, so nothing reads or writes it.
const HeldMain = enum { refuse, leave };

/// Undo the abandoned bind of `path`, which the pending key lists in
/// `slot`. False, with nothing changed, if a prepared transaction holds
/// main.
fn undoAbandoned(conn: *Conn, slot: u8, path: [:0]const u8) Error!bool {
    // Before the store is touched, and before a `Busy` of the store's own.
    if (conn.preparedHolder(0) != null) {
        _ = conn.releaseDecided(1);
        if (conn.preparedHolder(0) != null) return false;
    }
    // A replication-enabled set protected the candidate (#575).
    var claim: ?c_int = null;
    defer if (claim) |fd| cwal.os.close(fd);
    var protected = false;
    if (replicationEnabled(conn) and !mutated("reconcile-keeps-protection")) {
        // The store may be another set's by now (#710).
        protected = conn.has(slot) or !try certainlyExists(path, "dead-bind", "the store of an interrupted bind is another database's now") or blk: {
            claim = conn.claimDeadBind(path) catch |err| {
                if (err == error.Busy) deadBindDetail(path);
                return mapError(err);
            };
            break :blk claim != null;
        };
    }
    switch (try undoPendingBind(conn, slot, path, protected)) {
        .undone => return true,
        .held => return false,
        .store_busy => deadBindDetail(path),
        .main_busy => filesystem.setDetail(error.Busy, "a bind of {s} was interrupted, and undoing it writes the main database, which another writer is using; try again", .{path}),
    }
    return error.Busy;
}

const Undo = enum { undone, held, main_busy, store_busy };

/// Delete the key of a bind that never activated, and first, if
/// `protected`, undo `protectCandidate` while the key still lists the
/// store: a key deleted before would leave a protected file that nothing
/// lists. Main is reserved before the store changes, so a prepared
/// transaction that holds main leaves both as they are: `held` (#755).
fn undoPendingBind(conn: *Conn, slot: u8, path: []const u8, protected: bool) Error!Undo {
    if (protected and !emptyCandidateWal(conn, slot)) return .store_busy;
    hit("undo-main-free");
    const early = mutated("undo-store-first");
    if (protected and early and !unprotectCandidate(conn, slot, path)) return .store_busy;
    var db = connection(conn);
    db.beginDeclared(Footprint.main) catch |err| {
        if (err != error.Busy) return err;
        return if (conn.preparedHolder(0) != null) .held else .main_busy;
    };
    errdefer db.rollback() catch {};
    if (protected and !early and !unprotectCandidate(conn, slot, path)) {
        try db.rollback();
        return .store_busy;
    }
    try db.exec("delete from main._zova_meta where key = '" ++ pending_bind_key ++ "'");
    try db.commit();
    return .undone;
}

fn reconcileHeld(conn: *Conn, held: HeldMain) Error!void {
    if (!available) unreachable;
    conn.settleMain() catch |err| return mapError(err);
    conn.refreshMembers(true) catch |err| return mapError(err);
    var listing: cwal.Listing = .{};
    defer listing.deinit();
    const page = conn.listMembers(&listing) catch |err| return mapError(err);
    var change: Conn.MemberChange = .{};
    var abandoned: u32 = 0;
    for (1..cwal.max_members) |slot| {
        const bit = @as(u32, 1) << @intCast(slot);
        const key = listing.pending & bit != 0;
        const row = listing.paths[slot] != null and !key;
        if (key) abandoned |= bit;
        if (page.present & bit == 0) {
            // A store whose file is gone is reported by the open.
            if (row and conn.role == .writer and cwal.os.exists(listing.paths[slot].?) and !mutated("reconcile-no-slot-repair")) {
                change.grow |= bit;
                change.activate |= bit;
            }
            continue;
        }
        if (row) {
            if (page.pending & bit != 0) change.activate |= bit;
        } else if (!key) change.remove |= bit;
    }
    // A removal of lost stores leaves both to the next open. Each is a commit
    // of main alone, which has no marker: over one that a crash interrupted it
    // would look like a write from outside Zova, and recovery would refuse the
    // set once a lost store is back (#940).
    const later = conn.lost_pending and !mutated("lost-reconciled");
    if (abandoned != 0 and conn.role == .writer and !later) {
        const slot: u8 = @intCast(@ctz(abandoned));
        const path = listing.paths[slot].?;
        if (try undoAbandoned(conn, slot, path)) {
            change.remove |= abandoned & page.present;
        } else if (held == .refuse or mutated("open-refuses-held-bind")) {
            heldBindDetail(conn, path);
            return error.Busy;
        }
    }
    if (change.grow | change.remove | change.activate != 0) {
        conn.changeMembers(change);
        conn.refreshMembers(true) catch |err| return mapError(err);
    }
    // An unbind on a replication-enabled set that stopped before its store
    // had the plain layout again (#594). The store is not this set's any
    // more, so one that cannot be finished now does not keep the set from
    // opening (#730): the key stays for a later reconcile.
    if (conn.role == .writer and !later) finishPendingUnbind(conn) catch |err| {
        if (err != error.Busy) return err;
        filesystem.clearDetail();
    };
}

// The transaction layer of a CWAL handle (notes/cwal-integration-260.md §4,
// §5), installed on its connection: `sqlite.Database` routes `begin`,
// `beginImmediate`, `commit`, `savepoint`, `releaseSavepoint`,
// `setAuthorizer` and the start and end of every query here.

/// The coordinator a CWAL handle installs on its connection.
const Coordination = struct {
    coordinator: sqlite.Coordinator,
    conn: *Conn,
    /// `loadSchemas`'s statement, once prepared.
    schemas: ?*sqlite.c.sqlite3_stmt = null,
    /// The statements `keptStatement` keeps, replaced in turn.
    kept: [kept_count]Kept = @splat(.{}),
    kept_next: usize = 0,
    /// The statement that runs as its own optimistic transaction, and how
    /// often it had been prepared again when that began.
    own: ?*sqlite.c.sqlite3_stmt = null,
    own_reprepares: c_int = 0,
    /// A statement wrote inside the open query's own read (`joinStatement`).
    query_wrote: bool = false,
    /// The last transaction begun is the one `markPreparable` marked; every
    /// later begin, SQL text included, clears it.
    preparable: bool = false,
};

const kept_count = 8;
const kept_sql_max = 64;

/// A transaction-control statement `sqlite.Database.execKept` runs through
/// this handle's connection, by its SQL.
const Kept = struct {
    statement: ?*sqlite.c.sqlite3_stmt = null,
    len: usize = 0,
    sql: [kept_sql_max]u8 = undefined,
};

/// The slot for `sql`'s statement, or null when `sql` is too long or its
/// statement is running (a statement run while it runs is prepared anew).
/// The connection's savepoint names are few, so a full set replaces the
/// oldest statement that is not running.
fn keptStatement(context: *anyopaque, sql: [:0]const u8) ?*?*sqlite.c.sqlite3_stmt {
    const coordination = coordinationFrom(context);
    if (sql.len > kept_sql_max) return null;
    for (&coordination.kept) |*kept| {
        if (kept.statement == null or !std.mem.eql(u8, kept.sql[0..kept.len], sql)) continue;
        if (sqlite.c.sqlite3_stmt_busy(kept.statement) != 0) return null;
        return &kept.statement;
    }
    for (0..kept_count) |_| {
        const kept = &coordination.kept[coordination.kept_next];
        coordination.kept_next = (coordination.kept_next + 1) % kept_count;
        if (kept.statement != null and sqlite.c.sqlite3_stmt_busy(kept.statement) != 0) continue;
        _ = sqlite.c.sqlite3_finalize(kept.statement);
        kept.* = .{ .len = sql.len };
        @memcpy(kept.sql[0..sql.len], sql);
        return &kept.statement;
    }
    return null;
}

fn coordinationFrom(context: *anyopaque) *Coordination {
    return @ptrCast(@alignCast(context));
}

fn connFrom(context: *anyopaque) *Conn {
    return coordinationFrom(context).conn;
}

/// Instrumentation (#417): the total time `db`'s writing begins spent in
/// CWAL's automatic checkpoint (`Conn.autoCheckpoint`), which runs under
/// the member's write reservation before the begin takes its locks. 0 for
/// a connection without a CWAL coordinator (an in-memory database).
pub fn autoCheckpointNs(db: *const sqlite.Database) u64 {
    if (!available) return 0;
    const co = db.coordinator() orelse return 0;
    if (co.begin != &begin) return 0;
    return connFrom(co.context).stats.auto_checkpoint_ns;
}

/// A failed CWAL step: the SQLite error it stopped on, when there is one.
fn stepError(conn: *Conn, err: anyerror) sqlite.Error {
    if (err == error.Sqlite) if (takeMissingStore()) |refused| {
        if (refused == error.Busy) return error.Busy;
        var buffer: [2048]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buffer, "{s}", .{filesystem.takeDetail(refused) orelse "a store's file is missing"}, 0) catch "a store's file is missing";
        _ = sqlite.c.sqlite3_set_errmsg(conn.db, sqlite.c.SQLITE_CANTOPEN, text.ptr);
        return error.CantOpen;
    };
    return switch (err) {
        error.Sqlite => @errorCast(mapSqliteResultCode(sqlite.c.sqlite3_extended_errcode(conn.db))),
        error.Broken, error.Fenced => error.CommitSetBroken,
        error.Io => error.CantOpen,
        error.Busy, error.WriterBusy, error.Retry, error.Rebuild, error.Stale => error.Busy,
        error.Conflict => error.Conflict,
        error.ReplicationBackpressure => error.ReplicationBackpressure,
        else => error.SqliteError,
    };
}

/// Select the transaction's strategy at its begin (#315, D18). On a writer:
/// a Zova call's complete `footprint` (#313) that writes is declared on it
/// (R[s] SH on what it reads, EX on what it writes, waiting up to the busy
/// timeout); one that only reads, like a reader's transaction, reads every
/// member at one cut (the coordinated snapshot). `immediate` without a
/// footprint (`beginImmediate`) is declared exclusive on every member, and
/// never ends in `Conflict`. Any other begin is optimistic (OCC): a cut of
/// every member, R[s] EX at the first write to s, validated at commit;
/// `Conflict` when another writer got there first. The strategy never
/// changes within the transaction.
fn begin(context: *anyopaque, immediate: bool, footprint: ?sqlite.Footprint) sqlite.Error!void {
    const coordination = coordinationFrom(context);
    if (coordination.coordinator.conflicted) return error.Conflict;
    const conn = coordination.conn;
    // A Zova call routed its footprint to stores at the handle's member
    // set; the begin may refresh it (#295). A store it names that left the
    // set, or was replaced at its slot, meanwhile: `BoundStoreNotFound`.
    const stores: u32 = if (footprint) |f| (f.read | f.write) & ~@as(u32, 1) else 0;
    const serials = conn.attach_serial;
    try beginStrategy(coordination, immediate, footprint);
    if (stores == 0) return;
    var changed = stores & ~conn.present != 0;
    for (1..cwal.max_members) |slot| {
        if (stores & (@as(u32, 1) << @intCast(slot)) != 0 and conn.attach_serial[slot] != serials[slot]) changed = true;
    }
    if (!changed) return;
    conn.statement_read = null;
    conn.rollbackOpen();
    conn.endCommit();
    return error.BoundStoreNotFound;
}

fn beginStrategy(coordination: *Coordination, immediate: bool, footprint: ?sqlite.Footprint) sqlite.Error!void {
    const conn = coordination.conn;
    forgetEnded(conn);
    if (conn.writeRunning()) {
        // Zova's own calls end the transaction they begin, and SQLite cannot
        // commit one while a statement writes.
        if (footprint != null) return error.Busy;
        return joinWrite(coordination, if (immediate) .begin_immediate else .begin, "begin");
    }
    if (writeInRead(conn)) {
        if (footprint != null) return error.Busy;
        try adoptWrite(coordination, immediate);
        return conn.declare(null);
    }
    if (conn.retained.items.len != 0 and sqlite.c.sqlite3_get_autocommit(conn.db) != 0) conn.releaseRetained();
    var db = connection(conn);
    if (immediate and conn.role != .writer) return error.ReadOnly;
    // Inside the caller's open transaction, SQLite refuses the begin. Let it
    // do so before anything changes: the protocol's begins end a transaction
    // they find open when they fail, which would be the caller's (#496).
    if (!inQueryRead(conn) and sqlite.c.sqlite3_get_autocommit(conn.db) == 0) return db.exec("begin");
    coordination.coordinator.lost = false;
    coordination.preparable = false;
    const declared: ?Conn.Masks = if (footprint) |f| .{ .read = f.read, .write = f.write } else null;
    if (inQueryRead(conn)) {
        // A query still holds the read it started in autocommit mode: that
        // read becomes the caller's transaction, and on a writer its writes
        // are checked against that read (optimistic). A begin that must
        // not end in `Conflict` cannot adopt it.
        if (immediate) return error.Misuse;
        try refuseOldRead(conn);
        _ = adoptStatementRead(conn);
        if (conn.role == .writer) conn.declare(declared);
        return;
    }
    conn.statement_read = null;
    if (conn.role != .writer) {
        conn.beginRead(0) catch |err| return stepError(conn, err);
        return;
    }
    // SQLite loads every unloaded schema at the next prepare, reading each
    // member, as after a rollback of a schema change. Load them before a
    // declared transaction, so it reads its footprint only.
    if (footprint != null) try loadSchemas(coordination, &db);
    conn.any_sql = if (footprint) |f| f.any_sql else false;
    defer conn.any_sql = false;
    const started = if (footprint) |f|
        (if (f.write != 0) conn.beginDeclared(f.read | f.write, f.write) else conn.beginRead(0))
    else if (immediate)
        conn.beginDeclared(conn.present, conn.present)
    else
        conn.beginOcc();
    started catch |err| return stepError(conn, err);
    conn.declare(declared);
}

/// A savepoint that starts a transaction starts it as `begin` would without
/// a footprint: optimistic on a writer, one consistent read on a reader,
/// with the savepoint as its first statement.
fn savepoint(context: *anyopaque, sql: [:0]const u8) sqlite.Error!void {
    const coordination = coordinationFrom(context);
    if (coordination.coordinator.conflicted) return error.Conflict;
    const conn = coordination.conn;
    var db = connection(conn);
    if (sqlite.c.sqlite3_get_autocommit(conn.db) == 0) {
        // Inside a query's own read, releasing this savepoint would not end
        // the transaction, and that query's end would release it early. A
        // function or table that the query runs (a plugin's) ends its
        // savepoint before the query does: it is a part of that read. While
        // a statement writes, SQLite refuses that one too (`Busy`).
        if (inQueryRead(conn)) {
            if (inStatement(coordination)) return db.execKept(sql);
            return if (writeInRead(conn)) error.Busy else error.Misuse;
        }
        return db.execKept(sql);
    }
    forgetEnded(conn);
    // SQLite refuses it (`Busy`).
    if (conn.writeRunning()) return db.execKept(sql);
    conn.statement_read = null;
    coordination.coordinator.lost = false;
    coordination.preparable = false;
    if (conn.role != .writer) {
        conn.beginReadAs(0, sql) catch |err| return stepError(conn, err);
        return;
    }
    conn.beginOccAs(sql) catch |err| return stepError(conn, err);
    // A transaction a savepoint starts declares no footprint.
    conn.declare(null);
}

/// Before the first step of a query or a content PRAGMA in autocommit mode:
/// SQLite would start each member's read as the statement reaches it, so a
/// commit can land between them, and a dead commit's is not rolled back
/// (#653). Read every member at one point instead, in a transaction that
/// ends with the query, or at the PRAGMA's first row.
fn beginStatementRead(context: *anyopaque, statement: *sqlite.c.sqlite3_stmt) sqlite.Error!void {
    const coordination = coordinationFrom(context);
    const conn = coordination.conn;
    forgetEnded(conn);
    if (coordination.coordinator.conflicted) return error.Conflict;
    if (conn.writeRunning()) {
        conn.joined = true;
        return;
    }
    coordination.coordinator.lost = false;
    coordination.preparable = false;
    conn.recoverIdle();
    conn.beginRead(0) catch |err| return stepError(conn, err);
    conn.statement_read = statement;
    coordination.query_wrote = false;
}

/// Before any other statement in autocommit mode. After `Conflict`, a
/// `ROLLBACK` is the caller's rollback (done, with nothing to run) and any
/// other statement fails with `Conflict`. SQL text that starts a transaction
/// starts it as the API would, and the protocol runs it. On a writer,
/// `BEGIN` and `SAVEPOINT` are optimistic, and `BEGIN IMMEDIATE` and `BEGIN
/// EXCLUSIVE` declared exclusive on every member. On a reader, each is one
/// read of every member (#683). Any other statement runs on a writer as its
/// own optimistic transaction (`Conn.beginWriteStatement`), after the
/// automatic checkpoint SQLite would run after commits.
fn beginStatementWrite(context: *anyopaque, statement: *sqlite.c.sqlite3_stmt) sqlite.Error!bool {
    const coordination = coordinationFrom(context);
    const conn = coordination.conn;
    forgetEnded(conn);
    // Before anything else: an open write may have outlived the caller's
    // transaction, and nothing may join it before the caller's rollback.
    if (coordination.coordinator.conflicted) {
        if (!sqlite.isRollback(statement)) return error.Conflict;
        coordination.coordinator.lost = false;
        coordination.coordinator.conflicted = false;
        coordination.preparable = false;
        conn.undoFailedCommit();
        return true;
    }
    const kind = statementKind(statement);
    if (conn.writeRunning()) {
        const text = sqlite.c.sqlite3_sql(statement) orelse return false;
        // SQLite runs every other statement as a part of the open write.
        if (kind != .begin and kind != .begin_immediate) {
            conn.joined = true;
            return false;
        }
        try joinWrite(coordination, kind, std.mem.span(text));
        return true;
    }
    coordination.coordinator.lost = false;
    coordination.preparable = false;
    const sql: [:0]const u8 = std.mem.span(sqlite.c.sqlite3_sql(statement) orelse return false);
    if (conn.role != .writer) {
        if (kind == .other or kind == .commit) return false;
        conn.statement_read = null;
        // SQLite runs `BEGIN IMMEDIATE` on a read-only file as a read.
        conn.beginReadAs(0, if (kind == .begin_immediate) "begin" else sql) catch |err| return stepError(conn, err);
        return true;
    }
    switch (kind) {
        .begin, .savepoint => {
            conn.statement_read = null;
            conn.beginOccAs(sql) catch |err| return stepError(conn, err);
        },
        .begin_immediate => {
            conn.statement_read = null;
            conn.beginDeclaredAs(conn.present, conn.present, sql) catch |err| return stepError(conn, err);
        },
        .commit, .other => {
            if (copiesToTemp(statement)) {
                // Its commit validates nothing, as it writes no member. It
                // reads as a query does, in one read of every member (#654).
                try beginStatementRead(context, statement);
                coordination.coordinator.wrote = true;
                coordination.query_wrote = true;
                return false;
            }
            const writes = sqlite.c.sqlite3_stmt_readonly(statement) == 0;
            const settles = conn.stats.schema_settles + conn.stats.schema_moves;
            conn.beginWriteStatement(writes) catch |err| return stepError(conn, err);
            if (conn.stats.schema_settles + conn.stats.schema_moves != settles) prepareAgain(statement) catch |err| {
                conn.endStatement();
                return err;
            };
            conn.stack(writes and zova_keeps_to_itself(statement, @ptrCast(&change_capture.preupdate)) >= 0);
            coordination.own = statement;
            coordination.own_reprepares = reprepares(statement);
            if (writes) conn.write_open = true;
            return false;
        },
    }
    conn.declare(null);
    return true;
}

const StatementKind = enum { begin, begin_immediate, savepoint, commit, other };

/// What a statement in autocommit mode does to the transaction, from its
/// leading keywords.
fn statementKind(statement: *sqlite.c.sqlite3_stmt) StatementKind {
    var words = sqlite.SqlWords.of(statement);
    if (words.skip("savepoint")) return .savepoint;
    if (words.skip("commit") or words.skip("end")) return .commit;
    if (!words.skip("begin")) return .other;
    return if (words.skip("immediate") or words.skip("exclusive")) .begin_immediate else .begin;
}

/// The schemas were reloaded after `statement` was prepared, so SQLite would
/// prepare it again as it runs. Do that now, on the schemas loaded at a cut:
/// a later one then means that it loaded a schema itself (`endStatementRead`).
// badbox-ignore zig/raw-sqlite-operation-bypass: the hook gets the raw statement, and the reset's error is an earlier step's
fn prepareAgain(statement: *sqlite.c.sqlite3_stmt) sqlite.Error!void {
    if (sqlite.c.sqlite3_stmt_isexplain(statement) != 0) return;
    _ = sqlite.c.sqlite3_reset(statement);
    if (zova_prepare_again(statement) != sqlite.c.SQLITE_OK) return error.SqliteError;
}

/// SQLite helpers (`zova_sqlite.c`).
extern fn zova_temp_write_reads(statement: *sqlite.c.sqlite3_stmt) c_int;
extern fn zova_prepare_again(statement: *sqlite.c.sqlite3_stmt) c_int;
extern fn zova_uses_schema(statement: *sqlite.c.sqlite3_stmt, schema: [*:0]const u8) c_int;
extern fn zova_release_ends(db: *sqlite.c.sqlite3, name: ?[*:0]const u8) c_int;
extern fn zova_step(statement: *sqlite.c.sqlite3_stmt, keep: c_int) c_int;
extern fn zova_keeps_to_itself(statement: *sqlite.c.sqlite3_stmt, own: *const fn () callconv(.c) void) c_int;

/// Whether `statement` writes only TEMP tables and may read a member. One
/// that SQLite prepares again before it runs, because a schema changed, is
/// prepared now: a table it names may be another one since.
fn copiesToTemp(statement: *sqlite.c.sqlite3_stmt) bool {
    if (mutated("temp-write-uncut") or sqlite.c.sqlite3_stmt_readonly(statement) != 0) return false;
    const reads = zova_temp_write_reads(statement);
    if (reads >= 0) return reads == 1;
    // Its step reports the error.
    prepareAgain(statement) catch return false;
    return zova_temp_write_reads(statement) == 1;
}

fn reprepares(statement: *sqlite.c.sqlite3_stmt) c_int {
    return sqlite.c.sqlite3_stmt_status(statement, sqlite.c.SQLITE_STMTSTATUS_REPREPARE, 0);
}

/// `BEGIN` while a write statement is open in autocommit mode: SQLite makes
/// it a part of the transaction. So does the protocol: what it read and
/// wrote so far stays the transaction's, with the versions it started at.
fn joinWrite(coordination: *Coordination, kind: StatementKind, sql: [:0]const u8) sqlite.Error!void {
    const conn = coordination.conn;
    if (kind == .begin_immediate)
        conn.joinImmediate() catch |err| return stepError(conn, err)
    else
        conn.exec(sql) catch |err| return stepError(conn, err);
    conn.joined = true;
    // The caller's commit writes markers of its own.
    conn.endCommit();
    coordination.coordinator.lost = false;
    coordination.preparable = false;
}

/// Before the first step of a statement inside a query's own read (#658).
/// The caller is in autocommit mode. What the statement writes is committed
/// once it has ended (`commitStatements`), and a transaction it starts takes
/// the query's read over, as `begin` does (`adoptStatementRead`).
fn joinStatement(context: *anyopaque, statement: *sqlite.c.sqlite3_stmt) sqlite.Error!bool {
    const coordination = coordinationFrom(context);
    const conn = coordination.conn;
    const kind = statementKind(statement);
    if (kind == .begin_immediate and (coordination.coordinator.depth != 0 or !writeInRead(conn))) try sqlite.refuseBeginImmediate(conn.db.?);
    // SQLite does not call BEGIN IMMEDIATE read-only.
    if (sqlite.c.sqlite3_stmt_readonly(statement) == 0 and kind != .begin_immediate) {
        coordination.coordinator.wrote = true;
        coordination.query_wrote = true;
        return false;
    }
    if ((kind == .commit or sqlite.isRollback(statement)) and coordination.query_wrote) {
        // As SQLite says in autocommit mode: the write is already saved.
        const text = if (kind == .commit) "cannot commit - no transaction is active" else "cannot rollback - no transaction is active";
        _ = sqlite.c.sqlite3_set_errmsg(conn.db, sqlite.c.SQLITE_ERROR, text);
        return sqlite.recordFailure(conn.db.?, error.SqliteError);
    }
    if (coordination.coordinator.depth != 0) return false;
    if (writeInRead(conn)) {
        // SQLite refuses a savepoint while a statement writes.
        if (kind != .begin and kind != .begin_immediate) return false;
        try adoptWrite(coordination, kind == .begin_immediate);
        conn.declare(null);
        return true;
    }
    if (kind != .begin and kind != .savepoint) return false;
    const sql: [:0]const u8 = std.mem.span(sqlite.c.sqlite3_sql(statement) orelse return false);
    try refuseOldRead(conn);
    if (kind == .savepoint) {
        // The savepoint starts the transaction, so that its release ends it.
        conn.beginInRead(sql) catch |err| return stepError(conn, err);
    }
    _ = adoptStatementRead(conn);
    conn.declare(null);
    coordination.coordinator.lost = false;
    coordination.preparable = false;
    return true;
}

/// Commit what the ended statements of a caller in autocommit mode wrote
/// inside a query's own read, which goes on. A statement that still has rows
/// to return keeps SQLite from committing: it commits when it ends.
fn commitStatements(context: *anyopaque) sqlite.Error!void {
    const coordination = coordinationFrom(context);
    if (!inStatementRead(context)) {
        coordination.coordinator.wrote = false;
        return;
    }
    if (coordination.conn.openWriter() != null) return;
    coordination.coordinator.wrote = false;
    if (sqlite.c.sqlite3_txn_state(coordination.conn.db, null) != sqlite.c.SQLITE_TXN_WRITE) return;
    try commitInRead(coordination, true);
}

fn openWriteMarked(context: *anyopaque) bool {
    return connFrom(context).openWriteMarked();
}

fn prepareOpenWrite(context: *anyopaque) sqlite.Error!void {
    const conn = connFrom(context);
    conn.markOpenWrite() catch |err| {
        const failure = stepError(conn, err);
        sqlite.loseAll(conn.db.?, .own);
        return failure;
    };
}

fn commitInRead(coordination: *Coordination, reopen: bool) sqlite.Error!void {
    const conn = coordination.conn;
    const wrote = conn.touched().write;
    const result: sqlite.Error!void = if (conn.commitInRead(reopen)) |_| {} else |err| sqlite.recordFailure(conn.db.?, commitError(conn, err));
    conn.settleInRead(wrote, if (result) |_| true else |_| false, reopen);
    // What failed is still in the open transaction: nothing may commit it.
    if (sqlite.c.sqlite3_txn_state(conn.db, null) == sqlite.c.SQLITE_TXN_WRITE) sqlite.loseAll(conn.db.?, .own);
    return result;
}

fn commitError(conn: *Conn, err: anyerror) sqlite.Error {
    if (sqlite.c.sqlite3_extended_errcode(conn.db) != sqlite.c.SQLITE_CONSTRAINT_COMMITHOOK) return stepError(conn, err);
    return commitRefusal(conn);
}

fn endStatementRead(context: *anyopaque, statement: *sqlite.c.sqlite3_stmt) sqlite.Error!void {
    const coordination = coordinationFrom(context);
    const conn = coordination.conn;
    if (coordination.own == statement) {
        coordination.own = null;
        // It read the members one by one, not at a cut, and loaded their
        // schemas meanwhile (#644).
        if (reprepares(statement) != coordination.own_reprepares) conn.schemas_raw = true;
        // A write that joined it and is still open commits both.
        if (!conn.joined) conn.write_open = false;
    }
    if (conn.write_open and coordination.own == null and conn.openWriter() == null) conn.write_open = false;
    const settled = if (conn.settleStatement()) |_| true else |_| false;
    conn.endStatement();
    if (!settled) {
        coordination.coordinator.unsettled = true;
        return error.Busy;
    }
    const owner = conn.statement_read == @as(?*anyopaque, statement);
    const between = coordination.coordinator.depth == 0;
    if (owner) return endQueryRead(coordination, statement);
    if (between and coordination.coordinator.wrote) return commitStatements(context);
}

/// The query that owns the open read ended.
// badbox-ignore zig/swallowed-commit-error, zig/read-kept-for-any-statement: `sqlite3_txn_state` says that nothing was written there; the second is the mutation
fn endQueryRead(coordination: *Coordination, statement: *sqlite.c.sqlite3_stmt) sqlite.Error!void {
    const conn = coordination.conn;
    const reading = inQueryRead(conn);
    conn.statement_read = null;
    if (!reading) return;
    if (coordination.coordinator.owed != null) return sqlite.loseAll(conn.db.?, .own);
    if (coordination.coordinator.wrote) if (conn.openWriter()) |writer| {
        // A write that still has rows to return ends the read when it ends.
        conn.statement_read = writer;
        return;
    };
    coordination.coordinator.wrote = false;
    // SQLite keeps its snapshots for every query that is still open, so the
    // files written beside them stay this handle's until the last one ends
    // (#658).
    if (coordination.query_wrote and !mutated("first-query-ends-read")) conn.statement_read = if (mutated("read-kept-by-any-statement")) conn.openStatement() else sqlite.openStatement(conn.db.?, statement);
    const goes_on = conn.statement_read != null;
    if (sqlite.c.sqlite3_txn_state(conn.db, null) == sqlite.c.SQLITE_TXN_WRITE) return commitInRead(coordination, goes_on);
    if (goes_on) return;
    // It only read: a failed commit loses nothing.
    conn.exec("commit") catch conn.rollbackOpen();
    // Both fail inside a statement that is being stepped, while a content
    // PRAGMA is at its first row. The read stays the PRAGMA's, whose reset
    // ends it.
    if (sqlite.c.sqlite3_get_autocommit(conn.db) == 0 and sqlite.c.sqlite3_stmt_busy(statement) != 0) conn.statement_read = statement;
}

/// A `ROLLBACK` or `COMMIT` can end a query's read while the query still has
/// rows. The next transaction is not that query's: its end must not commit
/// it. And raw SQLite calls (`sqlite_db`, a blob opened for writing) can end
/// an open write that Zova's own statements joined, unseen.
fn forgetEnded(conn: *Conn) void {
    if (sqlite.c.sqlite3_get_autocommit(conn.db) == 0) return;
    if (!mutated("ended-read-kept")) conn.statement_read = null;
    if (!conn.write_open or conn.openWriter() != null) return;
    conn.write_open = false;
    conn.endStatement();
}

fn inStatementRead(context: *anyopaque) bool {
    return inQueryRead(connFrom(context));
}

/// Whether the open transaction is a query's own read. That stays a read
/// (`Txn.read`) while the caller writes in it; a writer's transaction that
/// the caller began never is one.
fn inQueryRead(conn: *Conn) bool {
    if (conn.statement_read == null or sqlite.c.sqlite3_get_autocommit(conn.db) != 0) return false;
    return conn.txn == .read or mutated("ended-read-commits");
}

/// Whether a write that still has rows to return runs in a query's own read:
/// one beside the query, or one that reads the members like a query
/// (`copiesToTemp`).
fn writeInRead(conn: *Conn) bool {
    return inQueryRead(conn) and conn.openWriter() != null;
}

/// `BEGIN` during such a write: as in `joinWrite`, the write becomes a part
/// of the caller's transaction, which takes the read over.
fn adoptWrite(coordination: *Coordination, immediate: bool) sqlite.Error!void {
    const conn = coordination.conn;
    try refuseOldRead(conn);
    if (immediate) conn.reserveAll(true) catch |err| return stepError(conn, err);
    _ = adoptStatementRead(conn);
    coordination.coordinator.wrote = false;
    coordination.coordinator.lost = false;
    coordination.preparable = false;
}

/// Whether the call comes from a function or table that a running statement
/// calls, so that it returns before that statement does.
fn inStatement(coordination: *const Coordination) bool {
    return coordination.coordinator.depth != 0;
}

/// A query that started beside one left open by an ended transaction reads as
/// that one does. If another handle had committed since, no transaction of a
/// writer may take that read over (#893): alone, its begin would fail too.
fn refuseOldRead(conn: *const Conn) sqlite.Error!void {
    if (conn.role == .writer and conn.views_old and !mutated("old-read-adopted")) return error.Conflict;
}

/// Hand a query's open read to the caller. False when there is none (a
/// recorded owner whose transaction already ended is cleared).
fn adoptStatementRead(conn: *Conn) bool {
    if (conn.statement_read == null) return false;
    conn.statement_read = null;
    return sqlite.c.sqlite3_get_autocommit(conn.db) == 0;
}

fn prepareCommit(context: *anyopaque, release: ?[:0]const u8) sqlite.Error!void {
    const conn = connFrom(context);
    if (coordinationFrom(context).coordinator.conflicted) return error.Conflict;
    // The open transaction is a query's own read, not the caller's: as
    // without CWAL, there is no transaction to commit. A savepoint within
    // the query (`savepoint`) commits nothing: what was written in it is
    // committed as the query's other writes are (`commitStatements`).
    if (inQueryRead(conn)) return if (release != null and inStatement(coordinationFrom(context))) {} else error.SqliteError;
    // Nor has the caller one beside an open write, whose markers stay (#855).
    if (sqlite.c.sqlite3_get_autocommit(conn.db) != 0 and !mutated("markers-cleared-without-transaction")) return;
    if (conn.role != .writer) return;
    // A release inside the transaction commits nothing: its markers would
    // be rewritten by the commit that ends it (#303). SQLite's own list of
    // savepoints tells which one ends it (#732).
    const commits = if (release) |name| zova_release_ends(conn.db.?, name.ptr) != 0 else true;
    if (commits) conn.writeMarkers() catch |err| return stepError(conn, err);
    checkFootprint(conn);
}

fn atStart(context: *anyopaque) bool {
    return zova_release_ends(connFrom(context).db.?, null) != 0;
}

/// Load every schema SQLite has not loaded: preparing a statement that
/// names any table does, and the temp schema is no member. The statement is
/// kept and stepped, without parsing it again on every begin (#303): a
/// reset of any schema clears the temp schema too, which expires it, so its
/// step prepares it again and loads them. When all are loaded, it reads
/// nothing. A failed step falls back to a fresh prepare for its error.
// badbox-ignore zig/raw-sqlite-operation-bypass: it runs inside a begin, reads no member and needs no read of its own
fn loadSchemas(coordination: *Coordination, db: *sqlite.Database) sqlite.Error!void {
    const sql = "select 1 from temp.sqlite_schema limit 0";
    if (coordination.schemas) |statement| {
        const rc = zova_step(statement, 0);
        _ = sqlite.c.sqlite3_reset(statement);
        if (rc == sqlite.c.SQLITE_DONE) return;
        _ = sqlite.c.sqlite3_finalize(statement);
        coordination.schemas = null;
    }
    const statement = try db.prepare(sql);
    coordination.schemas = statement.handle;
}

/// Finalize the statements a CWAL handle's coordination keeps, before its
/// connection closes or changes protocol.
pub fn releaseStatements(db: *sqlite.Database) void {
    if (!available) return;
    const coordination = coordinationOf(db) orelse return;
    if (coordination.schemas) |statement| _ = sqlite.c.sqlite3_finalize(statement);
    coordination.schemas = null;
    for (&coordination.kept) |*kept| _ = sqlite.c.sqlite3_finalize(kept.statement);
    coordination.kept = @splat(.{});
    coordination.conn.finalizeCached();
}

/// Debug builds panic when a declared transaction commits after reading or
/// writing a member outside its footprint (#313, database/footprint.zig).
/// A test that provokes one turns this off and reads `last_declared_commit`.
pub threadlocal var assert_footprints: bool = builtin.mode == .debug;

/// The footprint of the last declared commit on this thread, and the members
/// it read and wrote.
pub threadlocal var last_declared_commit: ?struct { declared: sqlite.Footprint, touched: sqlite.Footprint } = null;

fn checkFootprint(conn: *Conn) void {
    const declared = conn.declared orelse return;
    const touched = conn.touched();
    const footprint: sqlite.Footprint = .{ .read = declared.read, .write = declared.write };
    last_declared_commit = .{ .declared = footprint, .touched = .{ .read = touched.read, .write = touched.write } };
    const excess = footprint.excess(touched.read, touched.write);
    if (assert_footprints and !excess.isEmpty()) {
        std.debug.panic("a transaction declared to read slots 0x{x} and write 0x{x} also read 0x{x} and wrote 0x{x}", .{
            footprint.read, footprint.write, excess.read, excess.write,
        });
    }
}

fn endCommit(context: *anyopaque) void {
    const conn = connFrom(context);
    const declared = conn.declared;
    conn.endCommit();
    // A release inside the transaction, or a refused commit, leaves it open,
    // and its footprint with it.
    if (sqlite.c.sqlite3_get_autocommit(conn.db) == 0) conn.declared = declared;
}

/// SQL writes into a store that this handle has attached and main does not
/// list, only a bind's key (#911).
const unfinished_bind_error: sqlite.Error = error.BoundStoreNotFound;

fn unfinishedBind(conn: *const Conn) sqlite.Error {
    const slot = conn.unbound_refused;
    filesystem.setDetail(unfinished_bind_error, "the store \"{s}\" at {s} is not bound: its bind has not finished, or it failed; this statement changed nothing, and what its transaction changed before stays", .{ conn.schemas[slot], conn.paths[slot] });
    return unfinished_bind_error;
}

/// A cross-file commit that did not come through `prepareCommit` or
/// `prepareOpenWrite` (one statement that autocommits writes to two members)
/// carries no markers: `Misuse`, run it in a transaction.
fn commitRefused(context: *anyopaque) sqlite.Error {
    return commitRefusal(connFrom(context));
}

fn commitRefusal(conn: *Conn) sqlite.Error {
    defer conn.violation = false;
    if (conn.role != .writer) return error.ReadOnly;
    if (conn.violation) return error.Misuse;
    return switch (conn.refused) {
        .fenced => error.CommitSetBroken,
        .conflict, .moved => error.Conflict,
        .busy, .held, .peer_fence, .unsynced => error.Busy,
        .protocol, .rebuild, .footprint => error.Misuse,
        .unbound => unfinishedBind(conn),
        .backpressure => error.ReplicationBackpressure,
        .none => if (conn.isBroken()) error.CommitSetBroken else error.Constraint,
    };
}

/// Whether this protocol or change tracking has refused a commit since the
/// last call.
fn refusedCommit(context: *anyopaque) bool {
    const conn = connFrom(context);
    defer conn.commit_vetoed = false;
    return conn.commit_vetoed;
}

fn rolledBack(context: *anyopaque, lost: bool) void {
    const coordination = coordinationFrom(context);
    const conn = coordination.conn;
    conn.statement_read = null;
    conn.endStatement();
    conn.endCommit();
    coordination.coordinator.lost = false;
    coordination.coordinator.wrote = false;
    // `prepareTransaction` still says that this one was lost.
    if (lost) return;
    coordination.preparable = false;
    conn.undoFailedCommit();
}

fn setBusyTimeout(context: *anyopaque, milliseconds: u32) void {
    connFrom(context).setBusyTimeout(@intCast(milliseconds));
}

fn refusal(context: *anyopaque) ?sqlite.Error {
    return switch (connFrom(context).refused) {
        // `moved`: it started again as often as it may.
        .conflict, .moved => error.Conflict,
        .backpressure => error.ReplicationBackpressure,
        // A prepared transaction holds the member (#403): the transaction
        // stays open.
        .held => error.Busy,
        // A statement's own fence it could not recover (#598).
        .fenced => error.Busy,
        .unsynced => error.Busy,
        .unbound => unfinishedBind(connFrom(context)),
        else => null,
    };
}

/// A statement in autocommit mode failed on a fence that its own death
/// check recorded when it took the member: a peer died in a commit that
/// could not be discarded on the spot (#598; `Conn.deathCheck`), and
/// waiting would not clear it (`Conn.refusalCode`). The fence is recovered
/// now, outside any transaction, as a begin recovers a fence it finds
/// (`Conn.beginLoop`), within the busy timeout, and the statement runs
/// again: the peer's death is no `Busy` of its own. Nor is the hold it left
/// by dying after it had recorded a prepared transaction's outcome (#833):
/// that one is released also for a statement inside a transaction.
fn recoverStatement(context: *anyopaque, tries: u8) bool {
    const conn = connFrom(context);
    const inside = sqlite.c.sqlite3_get_autocommit(conn.db) == 0;
    if (conn.refused == .moved and !inside) return conn.restartStatement(tries);
    if (conn.refused == .held and conn.held_members != 0) {
        if (tries <= 8 and conn.releaseRefused()) return true;
        // The refusal's own message again.
        _ = sqlite.c.sqlite3_set_errmsg(conn.db, sqlite.c.SQLITE_LOCKED, null);
        return false;
    }
    if (inside) return false;
    if (conn.role != .writer or (conn.refused != .fenced and conn.refused != .peer_fence) or tries > 8) return false;
    if (mutated("no-statement-fence-recovery")) return false;
    // A schema change that met the fence of a commit elsewhere (#546).
    if (conn.refused == .peer_fence) {
        if (!conn.recoverPeerNow()) return false;
        conn.refused = .none;
        return true;
    }
    conn.recoverFence(conn.fenced_member) catch return false;
    conn.refused = .none;
    return true;
}

fn readsUnfinished(context: *anyopaque) bool {
    return connFrom(context).undoUnfinishedRead();
}

/// The lock gate refused a member outside the open transaction's declared
/// footprint (#313): a Zova call reached a member it did not declare.
fn footprintViolation(context: *anyopaque, buffer: []u8) ?[]const u8 {
    const refused = connFrom(context).takeFootprintRefusal() orelse return null;
    return std.fmt.bufPrint(buffer, "member \"{s}\" (slot {d}) is outside the footprint this transaction declared", .{ refused.schema, refused.slot }) catch buffer;
}

fn deniedReason(context: *anyopaque) ?[:0]const u8 {
    return connFrom(context).takeDeniedReason();
}

fn readsSchema(context: *anyopaque, schema: []const u8) void {
    connFrom(context).readsSchema(schema);
}

/// `Coordinator.refuse_undone`. While the caller's transaction is lost, each
/// statement gets its `Conflict` elsewhere, and the rollback runs.
fn refuseUndone(context: *anyopaque, statement: ?*sqlite.c.sqlite3_stmt, schema: ?[:0]const u8) sqlite.Error!void {
    const coordination = coordinationFrom(context);
    const conn = coordination.conn;
    const undone = conn.undoneReads();
    if (undone == 0) {
        if (coordination.coordinator.undone_open.items.len == 0) coordination.coordinator.undone = false;
        return;
    }
    if (coordination.coordinator.conflicted or mutated("undone-file-read")) return;
    for (conn.schemas, 0..) |name, m| {
        if (undone & (@as(u32, 1) << @intCast(m)) == 0) continue;
        const reads = if (statement) |s| zova_uses_schema(s, name.ptr) != 0 else std.ascii.eqlIgnoreCase(name, schema.?);
        if (reads) return sqlite.undoneRead(conn.db.?);
    }
}

/// `Coordinator.reads_undone`.
fn readsUndone(context: *anyopaque) bool {
    return connFrom(context).undoneReads() != 0;
}

fn countReads(context: *anyopaque, on: bool) void {
    connFrom(context).counts_reads = on;
}

fn setAuthorizer(context: *anyopaque, callback: ?sqlite.Authorizer, user: ?*anyopaque) void {
    connFrom(context).setInnerAuthorizer(callback, user);
}

fn destroyCoordinator(value: ?*anyopaque) callconv(.c) void {
    const coordinator: *sqlite.Coordinator = @ptrCast(@alignCast(value.?));
    sqlite.freeCoordinator(coordinator);
    allocator.destroy(@as(*Coordination, @fieldParentPtr("coordinator", coordinator)));
}

/// The SQLite connection a CWAL handle owns.
pub fn connection(conn: *Conn) sqlite.Database {
    return .{ .handle = conn.db.? };
}

/// Close a CWAL handle and the connection `db` borrowed from it.
pub fn close(conn: *Conn, db: *sqlite.Database) void {
    if (!available) unreachable;
    const cleanup = db.extension_sql_cleanup;
    const state = db.extension_sql_state;
    releaseStatements(db);
    conn.close();
    if (cleanup) |run| run(state);
    db.extension_sql_state = null;
    db.extension_sql_cleanup = null;
}

/// A read-only handle of a replication standby (#363).
pub fn isStandby(conn: *Conn) bool {
    if (!available) unreachable;
    return conn.replica;
}

/// Mark the transaction that just began as preparable
/// (`Database.beginPreparable`).
pub fn markPreparable(db: *sqlite.Database) void {
    if (coordinationOf(db)) |coordination| coordination.preparable = true;
}

/// Before a preparable transaction that reads `members`: the hold of a
/// decided one that wrote them would refuse its prepare (#833).
pub fn releaseDecided(conn: *Conn, members: u32) void {
    if (!available) unreachable;
    _ = conn.releaseDecided(members);
}

/// Whether the last transaction begun is one `markPreparable` marked. It
/// may have ended since.
pub fn markedPreparable(db: *sqlite.Database) bool {
    return if (coordinationOf(db)) |coordination| coordination.preparable else false;
}

fn coordinationOf(db: *sqlite.Database) ?*Coordination {
    if (!available) return null;
    const coordinator = db.coordinator() orelse return null;
    return @constCast(@fieldParentPtr("coordinator", coordinator));
}

pub fn isWriter(conn: *Conn) bool {
    if (!available) unreachable;
    return conn.role == .writer;
}

/// Checkpoint the member in `slot` on a writer handle through the engine,
/// which runs it under a non-blocking R[slot] EX (a checkpoint outside one
/// is refused by the VFS). A member the engine could not lock, or whose
/// checkpoint could not finish within the busy timeout, reports `busy`.
pub fn checkpoint(conn: *Conn, slot: u8, mode: sqlite.Database.WalCheckpointMode) Error!sqlite.Database.WalCheckpoint {
    if (!available) unreachable;
    const result = conn.checkpointMemberMode(slot, @backingInt(mode)) catch |err| return mapError(err);
    return .{ .busy = !result.ran, .log_frames = result.log_frames, .checkpointed_frames = result.checkpointed_frames };
}

/// Before `VACUUM` of main (`into = false`), which CWAL then commits as a
/// single-file commit, or `VACUUM INTO` (`into = true`), which writes only
/// its output file, on this handle (§6). A reader writes neither:
/// `ReadOnly`. Call `endVacuum` once the statement has run.
pub fn beginVacuum(conn: *Conn, into: bool) Error!void {
    if (!available) unreachable;
    if (conn.role != .writer) return error.ReadOnly;
    conn.beginVacuum(!into) catch |err| return mapError(err);
}

/// Main's live wal-index header, which every commit to main changes. Null
/// while it is not readable.
pub fn mainHeader(conn: *Conn) ?[48]u8 {
    if (!available) unreachable;
    return conn.mainHeader();
}

pub fn endVacuum(conn: *Conn) void {
    if (!available) unreachable;
    conn.endVacuum();
}

// -- Live membership (#295, notes/cwal-live-membership.md) -------------------

/// The membership generation this handle's member set is for.
pub fn generation(conn: *Conn) u64 {
    if (!available) unreachable;
    return conn.generation;
}

/// The slots this handle routes to: attached and not a bind's pending
/// store. Bit `s` is slot `s`.
pub fn activeMembers(conn: *Conn) u32 {
    if (!available) unreachable;
    return conn.activeMembers();
}

/// The slots attached on this handle, a bind's pending store included.
pub fn presentMembers(conn: *Conn) u32 {
    if (!available) unreachable;
    return conn.present;
}

/// Bumped each time this handle attaches a store at `slot`.
pub fn attachSerial(conn: *Conn, slot: u8) u32 {
    if (!available) unreachable;
    return conn.attach_serial[slot];
}

/// The schema name of the store attached at `slot`.
pub fn memberSchema(conn: *Conn, slot: u8) [:0]const u8 {
    if (!available) unreachable;
    return conn.schemas[slot];
}

/// The open checked main's rows against the members (`Conn.requireRows`).
pub fn requireRows(conn: *Conn) void {
    if (!available) unreachable;
    conn.requireRows();
}

/// Outside a transaction: bring this handle's member set up to the set's.
pub fn refresh(conn: *Conn) Error!void {
    if (!available) unreachable;
    if (sqlite.c.sqlite3_get_autocommit(conn.db) == 0 or conn.txn != .none) return;
    conn.refreshMembers(false) catch |err| return mapError(err);
}

pub fn lockGate(conn: *Conn) Error!void {
    if (!available) unreachable;
    conn.lockGate() catch |err| return mapError(err);
}

pub fn unlockGate(conn: *Conn) void {
    if (!available) unreachable;
    conn.binding = null;
    conn.unlockGate();
}

/// Test builds: a named point of a membership change, for crash and pause
/// tests (`cwal.test_delay.point_hook`).
pub fn hit(name: []const u8) void {
    if (!available) return;
    cwal.test_delay.hit(name);
}

/// Test builds: `path` is a store file a split just created and renamed
/// (#760) outside the CWAL VFS, so the power-loss model may drop its
/// directory entry as far as the one directory sync after that allows (#302).
pub fn createdOutside(path: [:0]const u8) void {
    if (!available or !cwal.hooks) return;
    cwal.raw_file.createdBySqlite(path);
}

pub fn mutated(name: []const u8) bool {
    if (!available) return false;
    return cwal.fault.mutated(name);
}

/// Bind step 4: the lowest slot that the page, main's rows (as SQL sees
/// them, in `db`'s open read) and main's database file (`fileSlots`) all
/// leave free, or `BoundStoreLimit`.
pub fn freeSlot(conn: *Conn, db: *sqlite.Database, file_slots: u32) Error!u8 {
    if (!available) unreachable;
    var taken = conn.pageMembers().present | file_slots;
    // A prepared transaction that read a store which was lost and dropped
    // since still holds its slot (#630); it would hold a new store there.
    if (!mutated("bind-held-slot")) for (conn.holdsNow()) |hold| if (hold.state != 0) {
        taken |= hold.wmask | hold.rmask;
    };
    {
        var stmt = try db.prepare("select slot from main._zova_bound_stores");
        defer stmt.deinit();
        while (try stmt.step() == .row) taken |= @as(u32, 1) << @intCast(stmt.columnInt64(0));
    }
    for (1..max_bound_store_slot + 1) |slot| {
        if (taken & (@as(u32, 1) << @intCast(slot)) == 0) return @intCast(slot);
    }
    return error.BoundStoreLimit;
}

/// Bind step 4, for the gate holder outside any transaction: the slots
/// main's database file lists, rows and pending key, as a mask. A slot the
/// file lists but SQL no longer does belongs to a store whose removal is
/// not yet in the file; an opener after a crash would still list that
/// store there, so the slot must stay free (section 4.7).
///
/// A checkpoint that copies only part of main's WAL (another connection
/// pins an older snapshot) skips every page written again after the
/// pinned frame, so the file can mix pages of different commits and read
/// as `Corrupt` until a checkpoint copies the whole WAL (#356). Then this
/// FULL-checkpoints main: once the file holds the whole WAL it lists what
/// SQL sees, and no later checkpoint can make it list a removed store again
/// (it copies only the newest version of a page, and the rows and the key
/// change only under the gate). `Busy` if a reader keeps the checkpoint
/// from finishing within the busy timeout.
pub fn fileSlots(conn: *Conn) Error!u32 {
    if (!available) unreachable;
    if (readFileSlots(conn.paths[0])) |slots| return slots else |err| switch (err) {
        error.Corrupt => {},
        else => return err,
    }
    if (!checkpointMainFull(conn)) return error.Busy;
    return 0;
}

/// The slots main's database file lists, read `immutable=1`. Only the
/// slot numbers: the files a stale row names may be gone. A slot out of
/// range is a torn page (`Corrupt`).
fn readFileSlots(main_path: [:0]const u8) Error!u32 {
    var db = try openImmutable(main_path);
    defer db.deinit();
    var slots: u32 = 0;
    if (try tableExists(&db, "_zova_bound_stores")) {
        // The rows that `readMembers` would read.
        var stmt = try db.prepare("select slot from _zova_bound_stores not indexed");
        defer stmt.deinit();
        while (try stmt.step() == .row) slots |= try slotBit(stmt.columnInt64(0));
    }
    if (try tableExists(&db, "_zova_meta")) {
        if (try metadataValueAlloc(allocator, &db, pending_bind_key)) |value| {
            defer allocator.free(value);
            const pending = PendingBind.parse(value) orelse return error.Corrupt;
            slots |= try slotBit(pending.slot);
        }
    }
    return slots;
}

fn slotBit(slot: i64) Error!u32 {
    if (slot < 1 or slot > max_bound_store_slot) return error.Corrupt;
    return @as(u32, 1) << @intCast(slot);
}

/// Before bind step 5: refuse a file at `path` that is not the store the
/// bind expects while the refusal still leaves no trace (#754). The claim
/// creates lock files beside the path, and SQLite's open creates a missing
/// database: an empty file where another database's store is missing makes
/// that database fail as a damaged set. Changes no file. A store that was
/// claimed before has its lock files, so `prepareStore` checks it instead,
/// with the store claimed; so it does with one that another connection
/// keeps busy.
pub fn refuseOtherFile(path: [:0]const u8, identity: anytype) Error!void {
    if (!available) unreachable;
    if (mutated("bind-claims-any-file")) return;
    const magic = "SQLite format 3\x00";
    var header: [magic.len]u8 = undefined;
    switch (try readDatabaseBytes(path, &header, 0)) {
        .missing => {
            // `CantOpen` where the directory is missing too.
            const err = if (paths.ensurePathExists(path)) |_| error.NotZovaDatabase else |err| err;
            filesystem.setDetail(err, "there is no file at {s}; nothing was bound and nothing was changed", .{path});
            return err;
        },
        .short => {
            try filesystem.refuseEmptied(path, error.NotZovaDatabase);
            return otherFile(path);
        },
        .full => if (!std.mem.eql(u8, &header, magic)) return otherFile(path),
    }
    if (try isProtected(path) or cwal.wasClaimed(path)) return;
    while (true) {
        const frames = cwal.hasFrames(path) catch |err| return mapError(err);
        checkQuietly(path, identity) catch |err| switch (err) {
            error.Busy, error.Locked => return,
            else => {
                // Without frames the file was read without locks. Another
                // connection may have begun to write it meanwhile.
                if (!frames and cwal.hasFrames(path) catch false) continue;
                return err;
            },
        };
        break;
    }
    if (filesystem.isWritable(path)) return;
    filesystem.setDetail(error.ReadOnly, "{s} is not writable; nothing was bound and nothing was changed", .{path});
    return error.ReadOnly;
}

fn checkQuietly(path: [:0]const u8, identity: anytype) Error!void {
    var store = try openQuietly(path);
    defer store.deinit();
    try checkIdentity(&store, path, identity);
}

/// `identity.check`, naming the file it refuses.
fn checkIdentity(store: *sqlite.Database, path: []const u8, identity: anytype) Error!void {
    identity.check(store) catch |err| return if (err == error.NotZovaDatabase) otherFile(path) else err;
}

fn otherFile(path: []const u8) Error {
    filesystem.setDetail(error.NotZovaDatabase, "{s} is not a Zova store of the kind to bind; nothing was bound", .{path});
    return error.NotZovaDatabase;
}

/// Bind step 5 (section 4.3): claim the store file at `path` for `slot`
/// (`MemberOwned` when another set owns it), then, through a plain
/// connection outside the set, put it in WAL mode with an empty WAL and its
/// marker row reset to (0, 0), as a fresh store's (section 3.2).
/// `identity.check(store)` runs on that connection first, before the file
/// is changed: a file that is not the store the bind expects stays as it
/// was (#292, #293).
pub fn prepareStore(conn: *Conn, slot: u8, path: [:0]const u8, identity: anytype) Error!void {
    if (!available) unreachable;
    try filesystem.refuseEmptied(path, error.NotZovaDatabase);
    errdefer conn.releaseClaim(slot, .release);
    try claimStore(conn, slot, path);
    hit("bind-claimed");
    if (try isProtected(path)) {
        try repairOrphan(conn, slot, path, identity);
    } else {
        // Another set's main, which plain SQLite must not open: closing it
        // would copy main's part of a commit that died into the file (#805).
        if (!mutated("bind-opens-main") and try commit_protocol.rawFlagSet(path)) return otherFile(path);
    }
    var store = try sqlite.Database.open(path);
    if (!wal_mode.mutated(.cwal_bind_prepares_before_identity)) {
        // A file that is not the store keeps its commits in its WAL.
        if (!mutated("bind-checkpoints-other-file")) filesystem.keepWal(&store);
        checkIdentity(&store, path, identity) catch |err| {
            filesystem.closeUnchanged(&store);
            return err;
        };
        filesystem.mayCheckpoint(&store);
    }
    defer store.deinit();
    conn.recordClaim(slot, path) catch |err| return mapError(err);
    try syncFully(&store);
    if (mutated("no-prepare-truncate")) return;
    {
        var stmt = try store.prepare("pragma journal_mode=wal");
        defer stmt.deinit();
        if (try stmt.step() != .row or !std.ascii.eqlIgnoreCase(stmt.columnText(0), "wal")) return error.Busy;
    }
    try store.exec("pragma synchronous=FULL");
    try store.exec("begin immediate");
    {
        errdefer store.rollback() catch {};
        try store.exec("create table if not exists _zova_cwal_marker(k integer primary key, txn integer not null, mask integer not null)");
        try store.exec("insert or replace into _zova_cwal_marker values (0, 0, 0)");
        try store.exec("create table if not exists _zova_cwal_outcome(xid blob primary key, outcome integer not null) without rowid");
        // How the prepared transactions of the database that had the store
        // ended: that one copied it at the unbind (`keepOutcomes`). Here an
        // id can be another transaction's (#927).
        if (!mutated("bind-keeps-outcomes")) try store.exec("delete from _zova_cwal_outcome");
        try store.exec("commit");
    }
    try checkpointTruncate(&store, "main");
}

/// Claim the store at `path`: `MemberOwned` if the database that claimed it
/// last still lists it, or if its list cannot be read for certain (#716). A
/// bind there would make the store unusable for that database, and one that
/// died or failed would leave it without the marker by which the other
/// database's recovery tells a whole commit from a torn one. Changes no file.
///
/// The store is claimed only once that database is found not to list it: an
/// open of that database that met the claim would have to wait, or fail
/// (#795). It can hold that database's gate then, so nothing here waits for
/// that gate with the claim taken.
fn claimStore(conn: *Conn, slot: u8, path: [:0]const u8) Error!void {
    conn.startClaims();
    while (true) {
        if (try claimOnce(conn, slot, path, null) == .yes) return;
        var buffer: [1300]u8 = undefined;
        // Without one, nothing shows whose the store was. A database that was
        // moved keeps its store: this bind changes the store's binding, so
        // that database's open fails.
        const recorded = (cwal.Conn.recordedOwner(path, &buffer) catch |err| return mapError(err)) orelse {
            // Given up since the claim was refused.
            if (conn.claimsOver()) return error.Busy;
            cwal.os.sleepUs(1000);
            continue;
        };
        var other_buffer: [1300]u8 = undefined;
        const other = std.fmt.bufPrintSentinel(&other_buffer, "{s}", .{recorded}, 0) catch return error.CantOpen;
        const late = mutated("bind-claims-listed");
        if (late or mutated("bind-over-listed")) {
            if (try claimOnce(conn, slot, path, other) != .yes) return error.Busy;
            hit("bind-claimed-listed");
            if (!late) return;
        }
        if (try isProtected(path)) return protectedElsewhere(path);
        hit("bind-visits");
        // Null if that database's gate stays taken.
        const visit: ?cwal.Visit = cwal.Visit.begin(other, conn.wait_ms) catch null;
        defer if (visit) |v| v.end();
        switch (if (visit) |v| listsStoreIn(v, other, path, null) catch .unclear else .unclear) {
            .no => {},
            .yes, .absent => {
                filesystem.setDetail(error.MemberOwned, "{s} is a store of {s}, which still lists it; the store was not bound; open that database and unbind the store there first", .{ path, other });
                return error.MemberOwned;
            },
            .unclear => {
                filesystem.setDetail(error.MemberOwned, "{s} was last a store of {s}, and it is not certain that this database no longer lists it; the store was not bound; open {s} once, close it, and bind the store again, or move the file away if it is not that database", .{ path, other, other });
                return error.MemberOwned;
            },
        }
        // The visit keeps that database from listing the store again.
        if (late or try claimOnce(conn, slot, path, other) == .yes) return;
        // The store changed hands meanwhile.
        if (conn.claimsOver()) return error.Busy;
        cwal.os.sleepUs(1000);
    }
}

fn claimOnce(conn: *Conn, slot: u8, path: [:0]const u8, not_listed: ?[]const u8) Error!cwal.Conn.Claimed {
    return conn.claimMember(slot, path, not_listed) catch |err| return switch (err) {
        error.ProtocolViolation => error.BoundStoreExists,
        else => mapError(err),
    };
}

fn protectedElsewhere(path: []const u8) Error {
    filesystem.setDetail(error.BoundStoreInvalid, "{s} is protected as a store of another replicating database; nothing was changed; open that database, and unbind the store there if it lists it, then bind it here again", .{path});
    return error.BoundStoreInvalid;
}

/// `absent`: by a path where no file is.
const Listed = enum { no, yes, absent, unclear };

/// `cwal.Options.shares`. A database that cannot be read says nothing.
fn sharesStore(conn: *Conn, path: [:0]const u8, binding: ?*const cwal.BindingId, other: [:0]const u8) cwal.Error!bool {
    const listed = listsStore(conn, other, path, binding) catch |err| return if (err == error.Busy) error.Busy else false;
    return listed == .yes or listed == .absent and mutated("shared-by-absent");
}

/// Whether the file at `old`, where main's row still leads, is a store of
/// the database that its record names (`listsStore`), so not this set's.
pub fn othersStore(conn: *Conn, old: [:0]const u8) Error!bool {
    var buffer: [1300]u8 = undefined;
    const other = try recordedOther(conn, old, &buffer) orelse return false;
    return sharesStore(conn, old, null, other) catch |err| mapError(err);
}

/// The path of another database that the record beside the store at `path`
/// names, whether or not it is still there.
fn recordedOther(conn: *const Conn, path: []const u8, buffer: *[1300]u8) Error!?[:0]const u8 {
    var record: [1300]u8 = undefined;
    const recorded = (cwal.Conn.recordedOwner(path, &record) catch |err| return mapError(err)) orelse return null;
    if (std.mem.eql(u8, recorded, conn.paths[0])) return null;
    const other = std.fmt.bufPrintSentinel(buffer, "{s}", .{recorded}, 0) catch return error.CantOpen;
    if (cwal.fileId(other)) |file| if (conn.main_id) |main| if (file.same(main)) return null;
    return other;
}

/// Whether the record beside the store at `path` names another database that
/// exists.
pub fn namesOther(conn: *const Conn, path: []const u8) Error!bool {
    if (!available) unreachable;
    var buffer: [1300]u8 = undefined;
    const other = try recordedOther(conn, path, &buffer) orelse return false;
    return cwal.fileId(other) != null;
}

/// Whether the closed or dead database at `main` lists the store at `path`,
/// as its next open would find it, and by the binding `expected`, if given.
/// An error means unclear.
fn listsStore(conn: *Conn, main: [:0]const u8, path: [:0]const u8, expected: ?*const cwal.BindingId) !Listed {
    const visit = try cwal.Visit.begin(main, conn.wait_ms);
    defer visit.end();
    return listsStoreIn(visit, main, path, expected);
}

/// As `listsStore`, during a visit of that database.
fn listsStoreIn(visit: cwal.Visit, main: [:0]const u8, path: [:0]const u8, expected: ?*const cwal.BindingId) !Listed {
    const binding = blk: {
        var store = try openQuietly(path);
        defer store.deinit();
        // A file that was never bound, or no store at all.
        if (!try tableExists(&store, "_zova_meta")) return .no;
        const value = try metadataValueAlloc(allocator, &store, "bound_set_id") orelse return .no;
        defer allocator.free(value);
        break :blk if (isValidStoreId(value)) value[0..64].* else return .no;
    };
    if (expected) |id| if (!std.mem.eql(u8, id, &binding)) return .no;
    var db = try openQuietly(main);
    defer db.deinit();
    if (!try tableExists(&db, "_zova_bound_stores")) {
        // Another file with that database's name says nothing about it.
        return if (try tableExists(&db, "_zova_meta") or mutated("listed-any-file")) .no else .unclear;
    }
    const routing = try store_routing.forConnection(db.handle);
    const this = try cwal.os.fileId(path.ptr);
    // Of the others, for the last commit's members.
    var rows: [max_bound_store_slot + 1]?[:0]u8 = @splat(null);
    defer for (rows) |listed| if (listed) |p| allocator.free(p);
    var stmt = try db.prepare("select slot, role, name, path, store_id, bound_set_id from _zova_bound_stores");
    defer stmt.deinit();
    while (try stmt.step() == .row) {
        const slot = stmt.columnInt64(0);
        _ = try slotBit(slot);
        var path_buffer: [max_path_bytes]u8 = undefined;
        const listed = try allocator.dupeSentinel(u8, try store_routing.resolve(routing, .{
            .slot = @intCast(slot),
            .role = stmt.columnText(1),
            .name = stmt.columnText(2),
            .store_id = stmt.columnText(4),
            .bound_set_id = stmt.columnText(5),
            .path = stmt.columnText(3),
        }, &path_buffer), 0);
        rows[@intCast(slot)] = listed;
        if (!std.mem.eql(u8, stmt.columnText(5), &binding) and !mutated("shared-any-binding")) continue;
        // A copy of a store that is still at its path is not that store.
        const there = cwal.os.fileId(listed.ptr) catch |err| if (err == error.NotFound) null else return err;
        if (there) |file| if (file.same(this) or mutated("shared-any-file")) return .yes;
        // The processes that use that database may have another directory.
        var beside_buffer: [max_path_bytes + 1]u8 = undefined;
        const beside = if (std.fs.path.isAbsolute(listed)) null else cwal.os.fileId((try std.fmt.bufPrintSentinel(&beside_buffer, "{s}/{s}", .{ routing.main_dir, listed }, 0)).ptr) catch |err| if (err == error.NotFound) null else return err;
        if (beside) |file| if (file.same(this)) return .yes;
        if (there == null and beside == null) return .absent;
    }
    // An open handle would hold the store if it still listed it.
    if (visit.live or mutated("listed-torn-unbind")) return .no;
    // The next open drops the last commit if it is torn, which can bring the
    // store back into the list.
    const marker = try cwal.markerOf(db.handle);
    for (1..rows.len) |slot| {
        if (marker.mask >> @intCast(slot) & 1 == 0) continue;
        var member = try openQuietly(rows[slot] orelse return .unclear);
        defer member.deinit();
        if ((try cwal.markerOf(member.handle)).txn < marker.txn) return .unclear;
    }
    return .no;
}

/// Whether the store at `path`, which main lists with the id `binding`, was
/// bound to another set since (#716). Changes no file.
pub fn takenStore(path: []const u8, binding: []const u8) Error!bool {
    if (!available) unreachable;
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    var store = try openQuietly(path_z);
    defer store.deinit();
    if (!try tableExists(&store, "_zova_meta")) return false;
    const found = try metadataValueAlloc(allocator, &store, "bound_set_id") orelse return false;
    defer allocator.free(found);
    return !std.mem.eql(u8, found, binding);
}

/// Reads a set nobody has open without changing its files: src/cwal/private_files.zig.
pub const PrivateFiles = if (available) cwal.private_files.PrivateFiles else struct {
    dir: [:0]u8,
    given_up: bool,
    held: bool,
    copy_failed: bool,
    opening: bool,

    pub fn init(_: *PrivateFiles, _: []const u8, _: []const u8, _: u64) error{ Busy, Io }!void {
        unreachable;
    }

    pub fn deinit(_: *PrivateFiles) void {}
};

/// Open the main file at `path` read-only through the CWAL VFS, which can
/// attach a protected store: a dead bind of another set can leave one.
pub fn openForSalvage(path: [:0]const u8) Error!sqlite.Database {
    try filesystem.refuseEmptied(path, error.NotZovaDatabase);
    return openThroughVfs(path, sqlite.c.SQLITE_OPEN_READONLY);
}

/// A read-only look at the file at `path` that sees the commits in its WAL
/// and changes neither.
pub fn openQuietly(path: [:0]const u8) Error!sqlite.Database {
    if (!available) unreachable;
    if (!(cwal.hasFrames(path) catch |err| return mapError(err))) return openImmutable(path);
    if (cwal.readAlone(path)) |handle| return .{ .handle = handle } else |err| if (err != error.Busy) return mapError(err);
    // Another connection has it open, so its wal-index is in use.
    const db = try openReadOnly(path);
    _ = sqlite.c.sqlite3_db_config(db.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    return db;
}

/// A bind found its store in the protected layout, although no set lists it
/// here: a bind on a replication-enabled set that died, whose database was
/// moved together with the store, or lost its key (#707, #710). Give it the
/// plain layout, if the store shows that it is no set's: `BoundStoreInvalid`
/// otherwise, with nothing changed.
fn repairOrphan(conn: *Conn, slot: u8, path: [:0]const u8, identity: anytype) Error!void {
    const found = conn.claimedOrphan(slot, path) catch |err| return mapError(err);
    // `prepareStore` left the marker at 0. A store that was bound before
    // still has that binding's id, so only the record can tell.
    const unbound = !found.commits and !found.other and (found.ours or (found.seen.marker.txn == 0 and found.seen.binding == null));
    if (!unbound) {
        if (!(found.ours and found.commits)) return protectedElsewhere(path);
        filesystem.setDetail(error.BoundStoreInvalid, "{s} was a store of this database, which no longer lists it, and {s}" ++ hidden_wal_suffix ++ " has commits that are not in the file yet, as after an interrupted unbind that was given up while the file was not there; nothing was changed. No command of this version can finish it: keep both files", .{ path, std.fs.path.basename(path) });
        return error.BoundStoreInvalid;
    }
    {
        var store = try openImmutable(path);
        defer store.deinit();
        try checkIdentity(&store, path, identity);
    }
    conn.recordClaim(slot, path) catch |err| return mapError(err);
    conn.dropLeftovers(path) catch |err| return mapError(err);
    protect.unprotect(path, null) catch |err| return mapProtectError(err);
}

/// Bind step 6: list the bind's store in main in a main-only commit. Other
/// handles attach the store from the key at their next begin, so fence
/// recovery of a dead activation finds the store's frames. An alone opener
/// reads the key through main's WAL (`addWalListed`), so the key needs no
/// checkpoint into main's database file.
///
/// Where the set has node state (#402), the key carries the node's id:
/// `PendingBind.ownedBy` attaches an untagged key only where none exists,
/// so an untagged one would leave the candidate unattached (#575).
pub fn writePendingKey(db: *sqlite.Database, pending: PendingBind) Error!void {
    if (!available) unreachable;
    var tagged = pending;
    if (!mutated("pending-key-untagged")) {
        if (try store_routing.nodeOf(db.handle)) |node| tagged.node = node.node_id;
    }
    const value = try tagged.format(allocator);
    defer allocator.free(value);
    try db.beginDeclared(Footprint.main);
    errdefer db.rollback() catch {};
    try setAttachedMetadataValue(db, "main", pending_bind_key, value);
    try db.commit();
}

/// A bind on a replication-enabled set (#575): `Busy` while a bootstrap
/// export copies. An export that begins during the bind is unaffected: its
/// cut has the new store active, with its first entry, or not at all.
pub fn refuseBindDuringExport(conn: *Conn) Error!void {
    if (!available) unreachable;
    if (conn.replExportRunning() catch |err| return mapError(err)) {
        filesystem.setDetail(error.Busy, "a bootstrap export is copying the set; bind the store after it ends", .{});
        return error.Busy;
    }
}

/// A bind reads every member under reservations, which a member with a
/// read-only wal-index refuses however often it is tried (#751): `ReadOnly`,
/// its detail naming the file. One that became read-only after this handle
/// opened it does not mind.
pub fn refuseBindBesideReadOnly(conn: *Conn) Error!void {
    if (!available) unreachable;
    for (0..cwal.max_members) |slot| {
        if (!conn.has(slot) or !conn.indexReadOnly(slot)) continue;
        filesystem.setDetail(error.ReadOnly, "{s} was not writable when this handle opened the set; no store was bound and nothing was changed; make it, its -wal and its -shm writable, then open the set again", .{conn.paths[slot]});
        return error.ReadOnly;
    }
}

/// An unbind on a replication-enabled set (#594): `Busy` while a bootstrap
/// export copies, so the export's members stay its cut's.
pub fn refuseUnbindDuringExport(conn: *Conn) Error!void {
    if (!available) unreachable;
    if (conn.replExportRunning() catch |err| return mapError(err)) {
        filesystem.setDetail(error.Busy, "a bootstrap export is copying the set; unbind the store after it ends", .{});
        return error.Busy;
    }
}

/// A bind on a replication-enabled set into `slot` (#594): `Busy` while
/// the history still has a stream there, of a store unbound since the last
/// durable cut. The cut that omits the slot ends the stream in the store
/// that makes its envelope count, so a new store in the slot always starts
/// a new stream after an envelope without the slot.
pub fn refuseBindIntoDepartedSlot(conn: *Conn, slot: u8) Error!void {
    if (!available) unreachable;
    if (conn.replSlotStreaming(slot) catch |err| return mapError(err)) {
        filesystem.setDetail(error.Busy, "slot {d} held a store unbound since the last replication cut; bind the store after the next cut", .{slot});
        return error.Busy;
    }
}

/// Unbind step 3 on a replication-enabled set (#594), inside the removal
/// transaction: list the departing store's file (`pending_unbind_key`), so
/// that a reconcile gives it the plain layout if the unbind stops before
/// it does. `Busy` if an earlier unbind's file is still listed, unless that
/// store was deleted since (`departedDeleted`).
pub fn writePendingUnbind(conn: *Conn, db: *sqlite.Database, slot: u8) Error!void {
    if (!available) unreachable;
    if (try metadataValueAlloc(allocator, db, pending_unbind_key)) |value| {
        defer allocator.free(value);
        const earlier = PendingUnbind.parse(value) orelse return error.BoundStoreInvalid;
        const node = try store_routing.nodeOf(db.handle);
        if (earlier.ownedBy(if (node) |*n| n else null) and !departedDeleted(earlier.path)) return unfinishedUnbind(earlier.path);
    }
    // Test mutation: the store leaves the set protected.
    if (mutated("unbind-no-unprotect")) return;
    var pending: PendingUnbind = .{ .slot = slot, .path = conn.paths[slot] };
    if (try store_routing.nodeOf(db.handle)) |node| pending.node = node.node_id;
    const value = try pending.format(allocator);
    defer allocator.free(value);
    try setAttachedMetadataValue(db, "main", pending_unbind_key, value);
}

/// After an unbind's removal commit on a replication-enabled set, and in a
/// writer's reconcile (#594): give the file `pending_unbind_key` lists the
/// plain layout, as an unbind on a set without replication leaves it, then
/// delete the key. The store left the set, so no handle writes it: frames
/// its WAL still holds (an unbind stopped before its TRUNCATE checkpoint)
/// are checkpointed through a connection of its own, which the CWAL VFS
/// gives the protected WAL. `Busy` while a handle of any set still holds
/// the store (`Conn.acquireUnowned`): it has not detached it yet, and its
/// SQLite may still use the protected WAL name. `Busy` too if the file is
/// missing, or cannot be read or changed (#730). The key stays then.
/// Another node's key is inert here.
pub fn finishPendingUnbind(conn: *Conn) Error!void {
    if (!available) unreachable;
    var db = connection(conn);
    const value = (try metadataValueAlloc(allocator, &db, pending_unbind_key)) orelse return;
    defer allocator.free(value);
    const pending = PendingUnbind.parse(value) orelse return error.BoundStoreInvalid;
    const node = try store_routing.nodeOf(conn.db.?);
    if (!pending.ownedBy(if (node) |*n| n else null)) return;
    // The slot's store is attached to this handle: the unbind that wrote
    // the key has not detached it yet.
    if (conn.has(pending.slot) and std.mem.eql(u8, conn.paths[pending.slot], pending.path)) return error.Busy;
    const path = allocator.dupeSentinel(u8, pending.path, 0) catch return error.NoMemory;
    defer allocator.free(path);
    if (!protect.exists(path.ptr)) {
        if (!mutated("departed-missing-dropped")) return unfinishedUnbind(path);
        return deletePendingUnbind(&db);
    }
    // This handle may still own the store (it retains the ownership of
    // a store it detached until main's database file holds the commit
    // that removed it, section 4.7): a FULL checkpoint of main first.
    if (conn.retainedMask() & (@as(u32, 1) << @intCast(pending.slot)) != 0) {
        _ = conn.checkpointMainFull() catch {};
        conn.releaseRetained();
    }
    switch (conn.acquireUnowned(path) catch return unfinishedUnbind(path)) {
        .held => return unfinishedUnbind(path),
        // The unbind had finished with the file, and died before it
        // deleted the key: another set bound the store since (#710).
        .other => {},
        .unowned => |unowned| {
            defer unowned.release();
            checkpointDeparted(path) catch |err| return if (mutated("departed-fails-open")) err else unfinishedUnbind(path);
            hit("unbind-departed-checkpointed");
            protect.unprotect(path, null) catch |err| return if (mutated("departed-fails-open")) mapProtectError(err) else unfinishedUnbind(path);
            hit("unbind-unprotected");
        },
    }
    try deletePendingUnbind(&db);
}

/// A bind or split takes the file at `path`: `Busy` while it is the store of
/// an unbind that is not finished (#730). The caller has reconciled.
pub fn refuseUnfinishedUnbind(conn: *Conn, path: [:0]const u8) Error!void {
    if (!available) unreachable;
    var db = connection(conn);
    const value = (try metadataValueAlloc(allocator, &db, pending_unbind_key)) orelse return;
    defer allocator.free(value);
    const pending = PendingUnbind.parse(value) orelse return error.BoundStoreInvalid;
    const node = try store_routing.nodeOf(conn.db.?);
    if (!pending.ownedBy(if (node) |*n| n else null)) return;
    // A folder that cannot be searched resolves no name: the names as given
    // then, so that a bind of another store goes on.
    if (!(cwal.sameName(pending.path, path) catch std.mem.eql(u8, pending.path, path))) return;
    if (!departedDeleted(pending.path)) return unfinishedUnbind(pending.path);
    try deletePendingUnbind(&db);
}

/// Whether the store a pending unbind lists was deleted: its folder can be
/// read, and has neither the store nor a WAL of either layout. Anything else
/// counts as a store that is still there. A store at the top of a drive that
/// is not mounted looks deleted, though: its folder is the mount point.
fn departedDeleted(path: []const u8) bool {
    const io = paths.defaultIo();
    const suffixes = [_][]const u8{ "", hidden_wal_suffix, "-wal" };
    var dir = std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(path) orelse ".", .{ .iterate = true }) catch return false;
    defer dir.close(io);
    const name = std.fs.path.basename(path);
    var it = dir.iterate();
    // The names, so that a link to a file that is not there counts.
    while (it.next(io) catch return false) |entry| {
        if (!std.ascii.startsWithIgnoreCase(entry.name, name)) continue;
        for (suffixes) |suffix| if (std.ascii.eqlIgnoreCase(entry.name[name.len..], suffix)) return false;
    }
    // The file system decides which names are one file's.
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    for (suffixes) |suffix| {
        const file = std.fmt.bufPrintSentinel(&buffer, "{s}{s}", .{ path, suffix }, 0) catch return false;
        if (cwal.os.access(file)) |_| return false else |err| if (err != error.NotFound) return false;
    }
    return true;
}

fn unfinishedUnbind(path: []const u8) Error {
    filesystem.setDetail(error.Busy, "{s}, which an earlier unbind removed from this database, does not have the plain layout yet: another handle still has it open, or the file is missing, damaged or cannot be changed; close the other handle or put the file right, and try again. If you do not need that store any more, delete it and its {s}" ++ hidden_wal_suffix, .{ path, std.fs.path.basename(path) });
    return error.Busy;
}

fn deletePendingUnbind(db: *sqlite.Database) Error!void {
    try db.beginDeclared(Footprint.main);
    errdefer db.rollback() catch {};
    try db.exec("delete from main._zova_meta where key = '" ++ pending_unbind_key ++ "'");
    try db.commit();
    hit("unbind-key-deleted");
}

/// A TRUNCATE checkpoint of the store file at `path`, which left the set,
/// through a connection of its own on the CWAL VFS (P3: it finds the
/// hidden WAL of a protected file). Nothing to do when its WAL holds no
/// frame. `Busy` while a handle still reads it.
fn checkpointDeparted(path: [:0]const u8) Error!void {
    const state = protect.inspect(path) catch |err| return mapProtectError(err);
    if ((state.wal_size orelse 0) <= 32 and (state.hidden_size orelse 0) <= 32) return;
    var handle: ?*sqlite.c.sqlite3 = null;
    defer _ = sqlite.c.sqlite3_close_v2(handle);
    if (sqlite.c.sqlite3_open_v2(path.ptr, &handle, sqlite.c.SQLITE_OPEN_READWRITE, "cwal") != sqlite.c.SQLITE_OK) return error.CantOpen;
    // A damaged store keeps its files as they are: without this, the close
    // would copy the WAL into it and delete the WAL.
    if (!mutated("departed-closes-damaged")) _ = sqlite.c.sqlite3_db_config(handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    var db: sqlite.Database = .{ .handle = handle.? };
    // SQLite opens the WAL at a connection's first read. A checkpoint before
    // it does nothing and succeeds, with -1 frames in the WAL (#730).
    if (!mutated("departed-checkpoint-unread")) try db.exec("select 1 from sqlite_schema limit 1");
    try checkpointTruncate(&db, "main");
}

/// Bind step 6, on a replication-enabled set (#575): give the candidate at
/// `path` the protected layout (P3), with the key already listing it and
/// before the set attaches it. Its WAL holds no frame (`prepareStore` ended
/// with a TRUNCATE checkpoint).
pub fn protectCandidate(path: [:0]const u8) Error!void {
    if (!available) unreachable;
    if (mutated("bind-no-protect")) return;
    protect.protect(path, null) catch |err| return mapProtectError(err);
}

/// The detail of a dead bind that could not be undone now (#707).
fn deadBindDetail(path: []const u8) void {
    filesystem.setDetail(error.Busy, "a bind of {s} was interrupted, and undoing it needs that file, which another program has open or this process cannot change; close the other program or make the file writable, and try again", .{path});
}

/// The detail of a dead bind that a prepared transaction on main keeps
/// from being undone (#755).
fn heldBindDetail(conn: *Conn, path: []const u8) void {
    const format = "a bind of {s} was interrupted, and undoing it writes the main database, which ";
    if (conn.preparedHolder(0)) |xid| {
        filesystem.setDetail(error.Busy, format ++ "prepared transaction {x} holds; nothing was changed; resolve that transaction, then try again", .{ path, &xid });
    } else filesystem.setDetail(error.Busy, format ++ "a prepared transaction held; try again", .{path});
}

/// Before `unprotectCandidate`, outside a transaction: a TRUNCATE
/// checkpoint of the candidate if this handle has it attached (a dead
/// activation's dropped frames). False if it could not.
fn emptyCandidateWal(conn: *Conn, slot: u8) bool {
    if (!conn.has(slot)) return true;
    return conn.checkpointPolled(slot, sqlite.c.SQLITE_CHECKPOINT_TRUNCATE) catch false;
}

/// The undo of `protectCandidate`, for a bind that never activated: the
/// plain layout. False if it could not.
fn unprotectCandidate(conn: *Conn, slot: u8, path: []const u8) bool {
    // Never protected: the frames of the hidden name are a deleted
    // database's (#706). A candidate has none there while its header is plain.
    if ((leftReplicationWal(path) catch return false) and !(isProtected(path) catch return false) and !mutated("undo-stops-at-left-wal")) return true;
    if (!mutated("live-protection-kept")) conn.liveForget(slot, path) catch return false;
    protect.unprotect(path, if (conn.has(slot)) cwal.OpenWal.of(conn, slot) else null) catch return false;
    if (conn.has(slot)) cwal.setFileProtection(conn, slot, false);
    return true;
}

/// Bind step 7: add `slot` to the set as pending, and attach it here. This
/// handle may write the store then, until it gives up the gate.
pub fn grow(conn: *Conn, slot: u8) Error!void {
    if (!available) unreachable;
    conn.changeMembers(.{ .grow = @as(u32, 1) << @intCast(slot) });
    conn.refreshMembers(true) catch |err| return mapError(err);
    if (!conn.has(slot)) return error.BoundStoreInvalid;
    conn.binding = slot;
}

/// The last commit of a bind. The test failure "bind-commit-unreported" is
/// that of one which is whole in the files.
pub fn commitBind(db: *sqlite.Database) Error!void {
    if (!available) unreachable;
    hit("bind-committing");
    try db.commit();
    if (cwal.fault.shouldFail("bind-commit-unreported")) return error.SqliteError;
}

/// What became of a bind whose last commit failed.
pub const FailedBind = enum {
    /// Main does not list the store: the bind is to be undone.
    unbound,
    /// Main lists it: recovery kept the commit.
    bound,
    /// Main could not be read or recovered now. The store stays attached, as
    /// one that is not bound: no handle writes it, and the next bind, unbind
    /// or open by a writer finishes or undoes the bind.
    unknown,
};

/// After the rollback of a bind's last commit, with the gate held: finish or
/// roll back that commit, then ask main's list (#911).
pub fn settleFailedBind(conn: *Conn, slot: u8) FailedBind {
    if (!available) unreachable;
    if (mutated("failed-bind-unsettled")) return .unknown;
    const unread: FailedBind = if (mutated("failed-bind-detaches")) .unbound else .unknown;
    if (sqlite.c.sqlite3_get_autocommit(conn.db) == 0) return unread;
    hit("bind-commit-failed");
    conn.settleMain() catch return unread;
    var listing: cwal.Listing = .{};
    defer listing.deinit();
    const page = conn.listMembers(&listing) catch return unread;
    const bit = @as(u32, 1) << @intCast(slot);
    if (listing.paths[slot] == null or listing.pending & bit != 0) return .unbound;
    if (page.pending & bit != 0) conn.changeMembers(.{ .activate = bit });
    return .bound;
}

/// Undo a bind that failed between its prepare and its activation, outside
/// a transaction (section 4.6). Best effort: what it cannot undo, the next
/// reconcile does.
///
/// `replicated`: the set replicates, so the candidate may be protected
/// (#575). The key stays for the next reconcile if that cannot be undone,
/// or if another handle prepared a transaction on main since the bind wrote
/// the key (`undoPendingBind`).
pub fn undoBind(conn: *Conn, slot: u8, path: [:0]const u8, replicated: bool, key_written: bool, grown: bool) void {
    if (!available) unreachable;
    const protected = replicated and !mutated("bind-undo-keeps-protection");
    const deleted = !key_written or (undoPendingBind(conn, slot, path, protected) catch .main_busy) == .undone;
    // Shrink the set only after the undo commit. A handle's begin detaches
    // a slot the page no longer lists and retains the store from main's
    // commit at that point; before the undo commit, that commit still
    // lists the store, and a checkpoint up to it would release the store.
    if (grown) conn.changeMembers(.{ .remove = @as(u32, 1) << @intCast(slot) });
    // The store stays owned until main's database file no longer lists it.
    const retain: cwal.Retain = if (!key_written or mutated("undo-release-early")) .release else if (deleted) .until_checkpoint else .until_close;
    if (conn.has(slot)) {
        conn.detachMember(slot, retain) catch {};
    } else conn.releaseClaim(slot, retain);
    _ = conn.checkpointMainFull() catch {};
}

/// The membership change the open transaction's commit makes (section
/// 4.1), and the named point its window passes.
pub fn setMemberOp(conn: *Conn, activate: bool, slot: u8, point: ?[]const u8) void {
    if (!available) unreachable;
    conn.setMemberOp(if (activate) .activate else .remove, slot, point);
}

/// Before an unbind's removal commit: what `-cwal-snap` says of the store's
/// file counts only if that commit tears (#631). `storeStays` once it failed.
pub fn storeLeaving(conn: *Conn, slot: u8) Error!void {
    if (!available) unreachable;
    conn.liveLeaving(slot) catch |err| return mapError(err);
}

pub fn storeStays(conn: *Conn, slot: u8) void {
    if (!available) unreachable;
    conn.liveStays(slot);
}

/// Inside an unbind's removal transaction: the recorded outcomes of prepared
/// transactions that the store in `slot` has go into main (#928). If they
/// cannot be read, the unbind fails and changes nothing.
pub fn keepOutcomes(conn: *Conn, slot: u8) Error!void {
    if (!available) unreachable;
    conn.keepOutcomes(slot) catch |err| return mapError(err);
}

const RowMarker = struct { txn: i64 = 0, mask: i64 = 0 };

/// The marker of the member in `slot`. The file at the path of a store whose
/// bind died can be another one, without the table (#934): it then counts as
/// the store that was being bound, whose marker names no commit.
fn markerIn(conn: *Conn, db: *sqlite.Database, slot: usize) Error!RowMarker {
    var sql_buffer: [160]u8 = undefined;
    const schema = conn.schemas[slot];
    if (conn.pending & @as(u32, 1) << @intCast(slot) != 0 and !mutated("pending-marker-read")) {
        const sql = std.fmt.bufPrintSentinel(&sql_buffer, "select 1 from {s}.sqlite_schema where type = 'table' and name = '" ++ cwal.marker_table ++ "'", .{schema}, 0) catch return error.Misuse;
        var stmt = try db.prepare(sql);
        defer stmt.deinit();
        if (try stmt.step() != .row) return .{};
    }
    const sql = std.fmt.bufPrintSentinel(&sql_buffer, "select txn, mask from {s}." ++ cwal.marker_table ++ " where k = 0", .{schema}, 0) catch return error.Misuse;
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    if (try stmt.step() != .row) return error.CommitSetNeedsRepair;
    return .{ .txn = stmt.columnInt64(0), .mask = stmt.columnInt64(1) };
}

/// Inside an unbind's removal transaction, which holds R[m] EX on every
/// member: the stores whose marker names `slot` (fix B, section 4.5). The
/// commit writes its own marker into each.
pub fn markersNaming(conn: *Conn, db: *sqlite.Database, slot: u8) Error!u32 {
    if (!available) unreachable;
    var mask: u32 = 0;
    for (1..cwal.max_members) |member| {
        if (member == slot or !conn.has(member)) continue;
        const marker = try markerIn(conn, db, member);
        if ((marker.mask >> @intCast(slot)) & 1 != 0) mask |= @as(u32, 1) << @intCast(member);
    }
    return mask;
}

pub fn setMarkerExtra(conn: *Conn, mask: u32) void {
    if (!available) unreachable;
    conn.setMarkerExtra(mask);
}

/// Mark the set's source history, if it has one, as interrupted by the loss
/// of the store in `slot` (#630): the standbys may have commits of the store
/// that the set now gives up.
pub fn interruptHistory(conn: *Conn, slot: usize) Error!void {
    if (!available) unreachable;
    if (mutated("drop-history-goes-on")) return;
    conn.replInterrupt(slot) catch |err| return mapError(err);
}

/// After the commit that removed the lost stores in `slots`: drop the
/// overrides that routed to them, and the stamps the set kept for them.
pub fn forgetLost(conn: *Conn, slots: u32) void {
    if (!available) unreachable;
    conn.missing &= ~slots;
    var list: [max_bound_store_slot]u8 = undefined;
    var n: usize = 0;
    for (1..max_bound_store_slot + 1) |slot| if (slots & (@as(u32, 1) << @intCast(slot)) != 0) {
        list[n] = @intCast(slot);
        n += 1;
    };
    // An override of a slot whose row is gone routes nothing.
    dropMovedOverrides(conn, list[0..n]) catch filesystem.clearDetail();
}

/// Unbind steps 4 and 5 (section 4.5), best effort once the removal
/// committed: checkpoint main and the store, then detach it, keeping its
/// ownership until main's database file no longer lists it.
pub fn finishUnbind(conn: *Conn, slot: u8) void {
    if (!available) unreachable;
    _ = conn.checkpointMainFull() catch {};
    if (conn.has(slot)) _ = conn.checkpointPolled(slot, sqlite.c.SQLITE_CHECKPOINT_TRUNCATE) catch {};
    conn.refreshMembers(true) catch {
        _ = cwal.missing.take();
    };
    if (conn.has(slot)) conn.detachMember(slot, .until_checkpoint) catch {};
}

/// The bind of `slot` is committed: copy it into the store's file, which so
/// gets a stamp (`SnapPage.live`). Without one, a store file that another one
/// replaces would not be seen after a crash (#930). If the checkpoint fails,
/// the next one of the store gives the stamp.
pub fn checkpointBound(conn: *Conn, slot: u8) void {
    if (!available) unreachable;
    if (!mutated("bind-unstamped")) _ = conn.checkpointMember(slot) catch false;
}

/// FULL-checkpoint main, polling up to the busy timeout; false if it could
/// not finish.
pub fn checkpointMainFull(conn: *Conn) bool {
    if (!available) unreachable;
    return conn.checkpointMainFull() catch false;
}

/// One member's commit marker (row 0 of its `_zova_cwal_marker`): the last
/// cross-file commit that wrote the member, and that commit's members (bit
/// `s` is the member in slot `s`).
pub const MemberState = struct {
    schema: [:0]const u8,
    /// The member's persistent slot: 0 for main.
    slot: u8,
    marker_txn: i64,
    marker_mask: i64,
};

/// What one handle sees of its set, for `check --deep` and `doctor` (§6).
pub const State = struct {
    /// This handle is the set's writer.
    writer: bool,
    /// A handle, this one or another, holds a writer slot.
    writer_present: bool,
    /// A commit's publication window is open on some member.
    window_open: bool,
    /// Some member is fenced: a commit died or failed after publishing on
    /// part of its members, and fence recovery has not finished it yet.
    broken: bool,
    /// A member's marker names a cross-file commit that another member it
    /// lists has not reached.
    torn: bool,
    member_count: usize,
    members: [max_set_members]MemberState,

    pub fn memberSlice(self: *const State) []const MemberState {
        return self.members[0..self.member_count];
    }
};

/// The set's state through `conn`. The caller holds a read of every member
/// at one commit, so the markers agree with each other.
pub fn setState(conn: *Conn) Error!State {
    if (!available) unreachable;
    var result: State = .{
        .writer = conn.role == .writer,
        .writer_present = conn.writerPresent(),
        .window_open = conn.windowOpen(),
        .broken = conn.isBroken(),
        .torn = false,
        .member_count = 0,
        .members = undefined,
    };
    var db = connection(conn);
    for (0..cwal.max_members) |slot| {
        if (!conn.has(slot)) continue;
        const schema = conn.schemas[slot];
        const member = &result.members[result.member_count];
        result.member_count += 1;
        const marker = try markerIn(conn, &db, slot);
        member.* = .{ .schema = schema, .slot = @intCast(slot), .marker_txn = marker.txn, .marker_mask = marker.mask };
    }
    result.torn = markersTorn(result.memberSlice());
    return result;
}

/// A cross-file commit writes its marker into every member it lists, so a
/// listed member with an older marker never got that commit.
pub fn markersTorn(members: []const MemberState) bool {
    for (members) |member| {
        for (members) |other| {
            const listed = (member.marker_mask >> @intCast(other.slot)) & 1 != 0;
            if (listed and other.marker_txn < member.marker_txn) return true;
        }
    }
    return false;
}

/// Transition steps, for tests that stop a transition where a crash could
/// (`test_stop`). A stopped transition leaves its durable state as it is and
/// sets its connection not to checkpoint on close, like a killed process.
pub const Step = enum {
    enable_key,
    enable_markers,
    enable_checkpoints,
    enable_flag_commit,
    // Replication (#359, `enableReplication` and `disableReplication`).
    repl_enable_switch,
    repl_enable_checkpoints,
    repl_enable_protect_store,
    repl_enable_protect_main,
    repl_enable_state,
    repl_disable_role,
    repl_disable_state,
    repl_disable_checkpoints,
    repl_disable_unprotect_store,
    repl_disable_unprotect_main,
    // `remintHistory` (#360 part 3, #489), in order.
    repl_remint_invalidate,
    /// After each prepare file restamped to incarnation 0.
    repl_remint_out,
    repl_remint_mint,
    repl_remint_restart,
    repl_remint_start,
    /// After each prepare file translated into the new history.
    repl_remint_in,
};

/// Test builds only: stop the next transition after this step.
pub var test_stop: ?Step = null;

/// A prepared transaction outstanding on a set, from its live sidecar
/// (#407): its id, and whether it was prepared on main's installation as
/// it is now (a file-level copy's are not).
pub const PreparedTransaction = struct { xid: [16]u8, installed: bool };

/// The live prepared sidecars of the set whose main file is `path`, read
/// from the files without opening the set, at most `out.len`; returns how
/// many there are. None on a standby, whose files are an unfinished
/// promotion's (#416): its apply record says what is prepared.
pub fn listPrepared(path: []const u8, out: []PreparedTransaction) Error!usize {
    if (!available) return 0;
    if (replication_sidecar.exists(path) and !mutated("standby-prep-listed")) return 0;
    var ids: [cwal.max_holds + 1]cwal.Xid = undefined;
    const n = cwal.Conn.liveSidecars(path, &ids, false) catch |err| return mapError(err);
    var resolved: usize = 0;
    var listed: usize = 0;
    for (ids[0..@min(n, ids.len, out.len)]) |*xid| {
        const installed = (cwal.Conn.sidecarInstalled(path, xid) catch |err| return mapError(err)) orelse {
            // Resolved since the directory was read.
            resolved += 1;
            continue;
        };
        out[listed] = .{ .xid = xid.*, .installed = installed };
        listed += 1;
    }
    return n - resolved;
}

/// How many prepared transactions a deleted database left at `path`, where
/// no database is (`copy_files.refuseLeftCommits`). Unlike `listPrepared`,
/// also those of a standby: any of them stops an open.
pub fn leftPrepares(path: []const u8) Error!usize {
    if (!available) return 0;
    return cwal.Conn.liveSidecars(path, &.{}, false) catch |err| mapError(err);
}

/// Whether a deleted replicating database left a WAL with frames at `path`.
pub fn leftReplicationWal(path: []const u8) Error!bool {
    if (!available) return false;
    return protect.leftFrames(path) catch |err| mapProtectError(err);
}

pub const owner_record_len = 1300;

/// The database that a deleted store at `path` belonged to by its
/// `-cwal-own`, null if there is none or it is the one at `main_path`.
/// `buffer` holds the result.
pub fn leftOwner(path: []const u8, main_path: []const u8, buffer: *[owner_record_len]u8) Error!?[]const u8 {
    if (!available) return null;
    const owner = (cwal.Conn.recordedOwner(path, buffer) catch |err| return mapError(err)) orelse return null;
    return if (cwal.sameName(owner, main_path) catch |err| return mapError(err)) null else owner;
}

/// Retired prepared resources (#410, #411): ids with a `.zprep.tmp`
/// leftover or a `.zprep-retired` file, each once; never a live sidecar.
/// Diagnostic only (`cwal.Conn.retiredSidecars`).
pub fn retiredPrepared(path: []const u8) Error!usize {
    if (!available) return 0;
    return cwal.Conn.retiredSidecars(path) catch |err| mapError(err);
}

/// A prepared transaction's outcome as the public API reports it (#410).
pub const PreparedOutcome = enum(u32) { unknown = 0, prepared = 1, committed = 2, aborted = 3 };

fn publicOutcome(o: anytype) PreparedOutcome {
    return switch (o) {
        .unknown => .unknown,
        .prepared => .prepared,
        .committed => .committed,
        .aborted => .aborted,
    };
}

/// Prepare the open declared transaction as `xid` (`cwal.Conn.prepare`);
/// it ends either way. A duplicate id is `PreparedIdInUse`. Returns the
/// prepare's token; its absence never fails the prepare.
pub fn prepare(conn: *Conn, xid: [16]u8) Error!PreparedToken {
    if (!available) return error.UnsupportedZovaVersion;
    conn.prepare(xid) catch |err| return switch (err) {
        error.Duplicate => error.PreparedIdInUse,
        error.Misuse => error.Misuse,
        else => mapError(err),
    };
    return tokenAt(conn, conn.prep_token);
}

/// The public form of a prepare's or a resolution's token (#418).
fn tokenAt(conn: *Conn, at: anytype) PreparedToken {
    if (conn.repl == null) return .not_replicated;
    const p = at orelse return .unavailable;
    return .{ .available = .{ .history_id = p.history_id, .k = p.k } };
}

/// The detail of a resolution refused because the prepare file of `xid` is
/// damaged, or gone with no outcome recorded (#416).
fn unresolvableDetail(conn: *Conn, xid: *const [16]u8) void {
    switch (prepareFileState(conn.paths[0], xid)) {
        .damaged => prepareFileDetail(conn.paths[0], xid, "is damaged"),
        // Unless another handle resolved it since, which removes the file.
        .missing => if ((conn.lookupOutcome(xid.*) catch return) == .prepared) prepareFileDetail(conn.paths[0], xid, "is missing"),
        .valid, .unreadable => {},
    }
}

/// Commit or abort prepared transaction `xid` (`cwal.Conn.resolveOutcome`),
/// with the token that covers the resolution, also on a retry.
pub fn resolvePrepared(conn: *Conn, xid: [16]u8, commit_it: bool) Error!PreparedResolution {
    if (!available) return error.UnsupportedZovaVersion;
    try payOwedTranslation(conn);
    const r = conn.resolveOutcome(xid, commit_it) catch |first| again: {
        const err = if (first != error.Untranslated or mutated("resolve-untranslated")) first else blk: {
            try translatePrepares(conn);
            break :again conn.resolveOutcome(xid, commit_it) catch |second| break :blk second;
        };
        if (err == error.ProtocolViolation) unresolvableDetail(conn, &xid);
        return mapError(err);
    };
    return .{
        .outcome = publicOutcome(r.outcome),
        .recorded = r.recorded,
        // Nothing was resolved by `unknown`, so no token covers it.
        .token = tokenAt(conn, if (r.recorded)
            conn.resolve_token
        else if (r.outcome == .committed or r.outcome == .aborted or mutated("token-unknown-ok"))
            conn.replResolvedToken(&xid)
        else
            null),
    };
}

/// Whether a commit token covers a prepare or a resolution (#418). It never
/// says or changes what became of the transaction. The numbers are the C
/// ABI's.
pub const PreparedTokenState = enum(u32) {
    /// The set has no source history, so there is nothing to wait for.
    not_replicated = 0,
    /// Every standby whose received position reaches the token has the
    /// operation. Its cut may not exist yet: this is no durability, no
    /// standby receipt and no failover safety.
    available = 1,
    /// The set replicates, but no token can be shown to cover the
    /// operation. Not a failure, not an abort, and no replication evidence.
    unavailable = 2,
};

/// The token of a prepare or a resolution (#418), or why there is none.
pub const PreparedToken = union(PreparedTokenState) {
    not_replicated,
    available: replication.Token,
    unavailable,
};

/// What a resolution recorded (#410): the outcome after the call, whether
/// this call recorded it, and the token that covers it (#418).
pub const PreparedResolution = struct {
    outcome: PreparedOutcome,
    recorded: bool,
    token: PreparedToken,
};

/// `xid`'s outcome (`cwal.Conn.lookupOutcome`), in autocommit. `Busy` while
/// its hold is only reserved and this handle cannot settle it.
pub fn preparedOutcome(conn: *Conn, xid: [16]u8) Error!PreparedOutcome {
    if (!available) return error.UnsupportedZovaVersion;
    return publicOutcome(conn.lookupOutcome(xid) catch |err| return mapError(err));
}

/// `xid`'s recorded outcome read in the open transaction, holds ignored
/// (`cwal.Conn.recordedOutcome`).
pub fn recordedOutcome(conn: *Conn, xid: [16]u8) Error!PreparedOutcome {
    if (!available) return error.UnsupportedZovaVersion;
    return publicOutcome(conn.recordedOutcome(xid) catch |err| return mapError(err));
}

/// Delete `xid`'s recorded outcome (`cwal.Conn.forgetOutcome`): `Busy`
/// while it is held; false when nothing was recorded.
pub fn forgetPrepared(conn: *Conn, xid: [16]u8) Error!bool {
    if (!available) return error.UnsupportedZovaVersion;
    return conn.forgetOutcome(xid) catch |err| mapError(err);
}

fn stopAfter(db: *sqlite.Database, step: Step) Error!void {
    // A crash point of the process-kill tests (src/replication_crash_tests.zig).
    if (available) switch (step) {
        inline else => |s| replication_sidecar.crashPoint(@tagName(s)),
    };
    if (!builtin.is_test) return;
    if (test_stop != step) return;
    test_stop = null;
    _ = sqlite.c.sqlite3_db_config(db.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    return error.Interrupt;
}

/// Darwin's fsync neither flushes the drive's write cache nor orders writes
/// (cwal.zig `full_fsync`). Enabling depends on every member's marker table
/// reaching the disk before main's raw flag, so on Darwin the connection
/// that enables commits and checkpoints with F_FULLFSYNC, as CWAL handles
/// do.
fn syncFully(db: *sqlite.Database) Error!void {
    if (!builtin.os.tag.isDarwin()) return;
    try db.exec("pragma fullfsync=1");
    try db.exec("pragma checkpoint_fullfsync=1");
}

fn checkpointTruncate(db: *sqlite.Database, schema: [:0]const u8) Error!void {
    const result = try db.walCheckpoint(schema, .truncate);
    if (result.busy or result.log_frames != 0) return error.Busy;
}

/// Every member's WAL into its file, main's first, with the set held alone,
/// over outstanding prepares too (#416).
fn checkpointAll(conn: *Conn) Error!void {
    for (0..cwal.max_members) |slot| {
        if (conn.has(slot) and !(conn.checkpointAlone(slot) catch |err| return mapError(err))) return error.Busy;
    }
}

fn execPrint(db: *sqlite.Database, comptime fmt: []const u8, args: anytype) Error!void {
    var buffer: [256]u8 = undefined;
    const sql = std.fmt.bufPrintSentinel(&buffer, fmt, args, 0) catch return error.Misuse;
    try db.exec(sql);
}

/// Enable CWAL on a plain set through its only connection, `db`, whose
/// attached members are `schemas` (main first). The caller then opens the
/// set again; it takes the CWAL path. Steps (§7, decision 9):
///
/// 1. Exclusive locking mode and one write transaction on every member: it
///    fails with `Busy` while any other connection has a member open. The
///    locks stay until the end, so no plain connection opens meanwhile.
/// 2. `commit_protocol` in main, then each member's marker and outcome
///    tables (#401), each member its own synchronous commit: neither table
///    exists without the key.
/// 3. A full TRUNCATE checkpoint of every member.
/// 4. `application_id` in main (one commit), then a TRUNCATE checkpoint of
///    main, so the raw header shows the flag. This is the commit point.
///
/// A crash before step 4's checkpoint leaves a plain set; one between its
/// commit and checkpoint is finished by the next open (`finishEnable`).
// badbox-ignore zig/statement-prepare-inside-loop: another PRAGMA for each store, once
pub fn enable(db: *sqlite.Database, schemas: []const [:0]const u8) Error!void {
    if (!available) return error.UnsupportedZovaVersion;
    for (schemas) |schema| {
        var stmt = try db.prepare(blk: {
            var buffer: [96]u8 = undefined;
            break :blk std.fmt.bufPrintSentinel(&buffer, "pragma {s}.journal_mode", .{schema}, 0) catch return error.Misuse;
        });
        defer stmt.deinit();
        if (try stmt.step() != .row or !std.ascii.eqlIgnoreCase(stmt.columnText(0), "wal")) return error.Misuse;
    }

    // Read every member first, so each has its WAL open with a `-shm`
    // wal-index. A member whose first WAL access comes in exclusive locking
    // mode, as right after `journal_mode=wal` on this connection, keeps its
    // wal-index in heap memory and cannot return to normal locking: the open
    // that follows would find it locked.
    for (schemas) |schema| try execPrint(db, "select count(*) from {s}.sqlite_schema", .{schema});
    try db.exec("pragma locking_mode=exclusive");
    defer {
        db.exec("pragma locking_mode=normal") catch {};
        // Normal mode releases the locks at the end of the next transaction.
        for (schemas) |schema| execPrint(db, "select count(*) from {s}.sqlite_schema", .{schema}) catch {};
    }
    for (schemas) |schema| try execPrint(db, "pragma {s}.synchronous=FULL", .{schema});
    try syncFully(db);

    try db.exec("begin immediate");
    {
        errdefer db.rollback() catch {};
        try setAttachedMetadataValue(db, "main", commit_protocol.meta_key, commit_protocol.cwal_value);
        try db.exec("commit");
    }
    try stopAfter(db, .enable_key);

    for (schemas) |schema| {
        try db.exec("begin immediate");
        errdefer db.rollback() catch {};
        try execPrint(db, "create table if not exists {s}._zova_cwal_marker(k integer primary key, txn integer not null, mask integer not null)", .{schema});
        try execPrint(db, "insert or ignore into {s}._zova_cwal_marker values (0, 0, 0)", .{schema});
        if (std.mem.eql(u8, schema, "main")) try db.exec("insert or ignore into main._zova_cwal_marker values (1, 0, 0)");
        try execPrint(db, "create table if not exists {s}._zova_cwal_outcome(xid blob primary key, outcome integer not null) without rowid", .{schema});
        try db.exec("commit");
    }
    try stopAfter(db, .enable_markers);

    for (schemas) |schema| try checkpointTruncate(db, schema);
    try stopAfter(db, .enable_checkpoints);

    try execPrint(db, "pragma main.application_id = {d}", .{commit_protocol.application_id});
    try stopAfter(db, .enable_flag_commit);
    try checkpointTruncate(db, "main");
}

/// One store file of a set no handle can have open yet: a staged migration
/// or an unfinished copy.
pub const StagedStore = struct {
    path: [:0]const u8,
    /// The store's schema name (`memberSchemaName`).
    schema: [:0]const u8,
};

/// `enable` the set of `main_path` and `stores`, finished WAL files that no
/// other connection has open. Plain SQLite only: this writes no coordination
/// file and nothing about the files' place, which the first open adds.
pub fn enableStaged(main_path: [:0]const u8, stores: []const StagedStore) Error!void {
    if (comptime !available) return error.UnsupportedZovaVersion;
    var db = try sqlite.Database.open(main_path);
    defer db.deinit();
    // The application's triggers on Zova's tables must not change the copy.
    try stopTriggers(&db);
    var schemas: [cwal.max_members][:0]const u8 = undefined;
    schemas[0] = "main";
    for (stores, 1..) |store, index| {
        try filesystem.attachExisting(&db, store.path, store.schema);
        schemas[index] = store.schema;
    }
    try enable(&db, schemas[0 .. stores.len + 1]);
}

/// From now on, no trigger fires on this connection.
pub fn stopTriggers(db: *sqlite.Database) Error!void {
    return setTriggers(db, false);
}

/// Triggers fire on this connection again.
pub fn startTriggers(db: *sqlite.Database) Error!void {
    return setTriggers(db, true);
}

fn setTriggers(db: *sqlite.Database, on: bool) Error!void {
    if (sqlite.c.sqlite3_db_config(db.handle, sqlite.c.SQLITE_DBCONFIG_ENABLE_TRIGGER, @as(c_int, @intFromBool(on)), @as(?*c_int, null)) != sqlite.c.SQLITE_OK) return error.SqliteError;
}

/// Finish an enable that committed `application_id` but crashed before
/// checkpointing it (raw flag clear, SQLite flag set). No handle has opened
/// the set as CWAL, and every member was checkpointed with its marker
/// table, so a plain checkpoint of main is safe.
pub fn finishEnable(db: *sqlite.Database) Error!void {
    if (!available) return error.UnsupportedZovaVersion;
    try syncFully(db);
    try checkpointTruncate(db, "main");
}

// ---------------------------------------------------------------------------
// Replication: member-file protection and the enable and disable transitions
// (#359, notes/zova-2.0-replication-design.md F9 and 4.6)
// ---------------------------------------------------------------------------

/// The durable layout of a set's replication, as an open finds it.
pub const ReplicationLayout = enum {
    /// Node role `disabled` (or no node state) and no protected file.
    disabled,
    /// Node role `enabled`, every member protected, and the replication
    /// state file present: the commit point of an enable.
    enabled,
    /// Anything else: an enable or a disable a crash stopped, which a writer
    /// that holds the set alone rolls back (`finishReplicationTransition`).
    interrupted,
};

/// Policy and limits written into the state file by `enableReplication`.
pub const ReplicationSettings = struct {
    policy: u32 = 0,
    copy_lag_limit_bytes: u64 = 0,
    retention_limit_bytes: u64 = 0,
    min_cut_interval_ms: u32 = 0,
};

/// Decide the layout from the node role (#402), the protection the CWAL VFS
/// found when it opened each member, and the state file. Main is not read
/// for it: replication transitions never write main. The node state was
/// read at the open (`store_routing`); on a replication-enabled set this
/// also checks that the state file exists.
pub fn replicationLayout(conn: *Conn, db: *sqlite.Database) Error!ReplicationLayout {
    if (!available) unreachable;
    // Any history id main holds must be well formed (F10).
    try replication_identity.validate(db);
    const node = try store_routing.nodeOf(conn.db.?);
    var any = false;
    var all = true;
    for (0..cwal.max_members) |slot| {
        // A bind's candidate is the bind's to protect or unprotect (#575);
        // it is no member of the layout yet.
        if (!conn.has(slot) or conn.pending & (@as(u32, 1) << @intCast(slot)) != 0) continue;
        const protected = cwal.memberProtected(conn, slot);
        any = any or protected;
        all = all and protected;
    }
    const role: node_state.Role = if (node) |n| n.role else .disabled;
    var buffer: [std.c.PATH_MAX]u8 = undefined;
    const state_file = std.fmt.bufPrintSentinel(&buffer, "{s}" ++ repl_state.dir_suffix ++ "/" ++ repl_state.file_name, .{conn.paths[0]}, 0) catch return error.CantOpen;
    return switch (role) {
        // An `interrupted` set loses its history, so a check that fails must
        // not say it (#920).
        .enabled => if (all and try certainlyExists(state_file, "state", "replication was being switched off")) .enabled else .interrupted,
        .enabling, .disabling => .interrupted,
        // A promoted standby is an ordinary set with replication off.
        .disabled, .standby, .promoting, .promoted => if (any or leftStateFile(state_file)) .interrupted else .disabled,
    };
}

/// Whether a set without replication still has a state file. A check that
/// fails loses nothing: the set opens as it is, and a later open removes it.
fn leftStateFile(path: [:0]const u8) bool {
    return protect.exists(path.ptr);
}

/// Whether the set this handle has open is replication-enabled. Main is
/// protected exactly while it is (`ReplicationLayout`; an interrupted layout
/// never stays open).
pub fn replicationEnabled(conn: *const Conn) bool {
    if (!available) return false;
    return cwal.memberProtected(conn, 0);
}

/// `cwal.certain.exists`. If the check fails: `CantOpen`, or `Busy` on
/// Windows for a file that is being deleted, with a detail that says what
/// Zova cannot tell without it.
fn certainlyExists(path: [:0]const u8, comptime what: []const u8, comptime untold: []const u8) Error!bool {
    return cwal.certain.exists(path.ptr, what) catch |err| {
        const refused = mapError(cwal.ioOrBusy(err));
        filesystem.setDetail(refused, "the system did not say whether {s} exists, so Zova cannot tell whether " ++ untold ++ "; nothing was changed; try again", .{path});
        return refused;
    };
}

/// Whether the database at `main_path` is a standby by its sidecar
/// directory (#363).
pub fn hasStandbyDir(main_path: []const u8) Error!bool {
    if (!available) return false;
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // A path without room for the name has no such directory.
    const dir = replication_sidecar.dirPath(&buffer, main_path) catch return false;
    return certainlyExists(dir, "standby", "the database is a replication standby");
}

/// Refuse the set of `main` if its listed `store` is not in WAL mode, which
/// the open would switch. A missing store is the engine's to report.
pub fn refuseStoreOutOfWal(main: []const u8, store: []const u8, look: *Look) Error!void {
    var unsure = false;
    if (available) {
        const checked = if (cwal.fault.shouldFail("check-journal")) error.InputOutput else std.Io.Dir.cwd().access(paths.defaultIo(), store, .{});
        checked catch |err| {
            if (err == error.FileNotFound or cwal.fault.mutated("unsure-journal")) return;
            // A standby lists the source's stores, and must not depend on them.
            if (replication_sidecar.exists(main)) return;
            unsure = true;
        };
    } else if (!filesystem.canAccess(store, .{})) return;
    const refused = isOutOfWal(store, unsure) catch |err| {
        if (!unsure) return err;
        // The list can still have a store that was unbound, on a disk that
        // died since. `openSet` asks again about a store that it finds (#920).
        look.mode_unchecked = !mutated("journal-unchecked-forgotten");
        return;
    };
    if (refused) return wal_mode.refuseFileOutOfWal(store);
}

/// Whether the header of the store says that it is not in WAL mode. A
/// protected file's page 1 is transformed (#359), and only a CWAL set, all in
/// WAL mode, protects one.
fn isOutOfWal(store: []const u8, unsure: bool) Error!bool {
    if (unsure and (cwal.fault.shouldFail("check-journal-header") or mutated("journal-header-unread"))) return error.CantOpen;
    return !try isProtected(store) and !try wal_mode.fileIsWal(store);
}

/// The detail of an `unprotect` that a WAL with frames refused. A plain
/// header beside a hidden WAL with frames: a build before #527 synced the
/// header before the WAL's truncation, and a power loss inside a disable
/// brought the checkpointed frames back where nothing checkpoints them.
/// Or a deleted database left the hidden WAL, and a build before #705
/// began an enable beside it. Zova can tell neither of them from frames
/// that were never checkpointed, so the set stays refused.
fn unprotectRefusedDetail(path: []const u8) void {
    const state = protect.inspect(path) catch return;
    if (state.protected or state.hidden_size == null) return;
    filesystem.setDetail(error.CommitSetNeedsRepair, "{s} has a plain header beside {s}{s}, which still holds frames: either a replication disable that a power loss interrupted in a 2.0 pre-release build left it, or it belongs to a deleted database that was at this name before; Zova cannot tell which, nor whether the database file already holds those frames. If you know that it is a deleted database's, move that WAL away and open the set again; otherwise copy out what the files hold with zova salvage", .{ path, path, hidden_wal_suffix });
}

fn mapProtectError(err: anyerror) Error {
    return switch (err) {
        error.ProtocolViolation => error.CommitSetNeedsRepair,
        error.Busy => error.Busy,
        else => error.CantOpen,
    };
}

fn setProtection(conn: *Conn, db: *sqlite.Database, slot: usize, on: bool) Error!void {
    const path = conn.paths[slot];
    const wal = cwal.OpenWal.of(conn, slot);
    // Both write the file's header, which gets a new stamp below (#631).
    const lives = conn.liveNow();
    errdefer conn.liveBack(@as(u32, 1) << @intCast(slot), &lives, true);
    if (!mutated("live-protection-kept")) conn.liveForget(slot, path) catch |err| return mapError(err);
    if (on) protect.protect(path, wal) catch |err| return mapProtectError(err) else protect.unprotect(path, wal) catch |err| {
        if (err == error.ProtocolViolation) unprotectRefusedDetail(path);
        return mapProtectError(err);
    };
    cwal.setFileProtection(conn, slot, on);
    // Also of a header that a transition before this one wrote and then died.
    if (!mutated("live-protection-unstamped")) conn.liveSynced(slot);
    _ = db;
}

/// Enable replication on the CWAL set this writer handle has open, while no
/// other handle has it open (`Busy` otherwise). Main is not written (#402):
/// it adopts the new history later (`adopt`). Steps, each durable before
/// the next:
///
/// 1. Hold `-alive` exclusively (`Conn.holdAloneOverPrepares`); undo a bind
///    that died (`undoDeadBind`), as any open does, so what follows sees only
///    members; refuse a set with a file this process cannot write
///    (`requireTransitionFiles`); undo an interrupted transition
///    (`rollBackReplication`); refuse a hidden WAL a deleted database left
///    (`refuseLeftReplicationWals`); check every
///    outstanding prepare (`checkOutstandingPrepares`, #416), which the
///    enable carries along with its hold; remove a `<main>-repl/` a crashed
///    enable or disable left, never reusing it.
/// 2. Node state: role `enabling`, a fresh current history id, and main's
///    history id as the base with history adoption pending (`mint`).
/// 3. A TRUNCATE checkpoint of every member, main included, so no WAL
///    holds a frame. If one cannot complete, the enable is rolled back and
///    fails (report 3.1).
/// 4. Protect each store, then main (protect.zig: hidden WAL name, then
///    bytes 18/19 = 3).
/// 5. Create the replication state file (`repl_state.File.create`, #302).
/// 6. Node state: role `enabled`. This is the commit point.
///
/// The writer open that follows starts every member's stream in one state
/// store and then gives each outstanding prepare its stores' new identities
/// (`translatePrepares`), before any handle can resolve, cut or export.
///
/// An open that finds any state before step 6's end rolls it back
/// (`ReplicationLayout.interrupted`). No prepare file has changed by then,
/// so the holds and the prepares stay as they were.
///
/// `not_begun` is set when step 1 refused a deleted database's WAL (#705) or
/// could not tell the layout (#920): the enable has not begun, and the handle
/// may go on writing.
pub fn enableReplication(conn: *Conn, db: *sqlite.Database, settings: ReplicationSettings, not_begun: *bool) Error!void {
    if (!available) return error.UnsupportedZovaVersion;
    if (conn.role != .writer) return error.ReadOnly;
    // Writes no held member, and a write of one is still refused.
    if (!(conn.holdAloneOverPrepares() catch |err| return mapError(err))) return error.Busy;
    defer conn.releaseAlone() catch {};
    const layout = replicationLayout(conn, db) catch |err| {
        not_begun.* = true;
        return err;
    };
    if (layout == .enabled) return;
    if (layout == .disabled and !mutated("enable-keeps-dead-bind")) try undoDeadBind(conn);
    try requireTransitionFiles(conn, .enable);
    if (layout == .interrupted) try rollBackReplication(conn, db);
    try refuseLeftReplicationWals(conn, not_begun);
    try checkOutstandingPrepares(conn, .enable);
    // Retired sidecars of an earlier history (#411).
    cwal.Conn.removeRetired(conn.paths[0]);
    var initial: repl_state.State = .{ .history_id = undefined };
    initial.policy = std.enums.fromInt(repl_state.Policy, settings.policy) orelse return error.InvalidArgument;
    initial.copy_lag_limit_bytes = settings.copy_lag_limit_bytes;
    initial.retention_limit_bytes = settings.retention_limit_bytes;
    initial.min_cut_interval_ms = settings.min_cut_interval_ms;
    const main_path = conn.paths[0];
    protect.removeStateDir(main_path, repl_state.dir_suffix, repl_state.file_name) catch |err| return mapProtectError(err);
    // No `syncFully`: a CWAL handle set fullfsync and checkpoint_fullfsync
    // at open on Darwin, and its authorizer refuses changing them.

    var node = (try store_routing.nodeOf(conn.db.?)) orelse try freshNode(conn);
    try mint(&node, db);
    node.role = .enabling;
    try writeNode(conn, &node);
    try stopAfter(db, .repl_enable_switch);

    checkpointAll(conn) catch |err| {
        rollBackReplication(conn, db) catch {};
        return err;
    };
    try stopAfter(db, .repl_enable_checkpoints);

    enableProtected(conn, db, &node, &initial) catch |err| {
        // Windows only (#304): another program keeps a file of the set open
        // in a way that refuses its rename. Undo, so `Busy` means nothing
        // changed; if the undo is refused too, the handle turns read-only
        // and the next read-write open undoes it (`transitionUnfinished`).
        if (err == error.Busy) rollBackReplication(conn, db) catch {};
        return err;
    };
}

/// Before an enable or a disable of replication, for a handle that has the
/// set alone: finish or undo the membership change of a process that died
/// (`reconcile`). The page still lists the store of a dead bind, so an
/// enable would protect it (#753) and a disable would leave it protected
/// (#707), and no other database could bind it.
fn undoDeadBind(conn: *Conn) Error!void {
    try lockGate(conn);
    defer unlockGate(conn);
    try reconcile(conn);
}

/// Fails with `CommitSetNeedsRepair` when a deleted replicating database
/// left its WAL, with commits, at the name of a member (#705). `protect`
/// refuses that file, and so does the rollback of the enable, so an enable
/// that got there would leave a set no open accepts. No member is
/// protected here, so none of these WALs is the set's own. Writes nothing.
fn refuseLeftReplicationWals(conn: *Conn, found: *bool) Error!void {
    for (0..cwal.max_members) |slot| {
        if (!conn.has(slot)) continue;
        const path = conn.paths[slot];
        if (!try leftReplicationWal(path)) continue;
        found.* = true;
        filesystem.setDetail(error.CommitSetNeedsRepair, "{s}" ++ hidden_wal_suffix ++ " holds commits of another replicating database, probably a deleted one that was at {s}; replication was not enabled and nothing was changed; move that file away, or delete it if you do not need its commits, then enable replication again", .{ path, path });
        return error.CommitSetNeedsRepair;
    }
}

/// `refuseLeftReplicationWals` for the store a bind or split is about to
/// take, before it creates or writes anything (#706). A protected file's
/// WAL is its own (`refuseProtectedBind`).
pub fn refuseLeftStoreWal(path: []const u8) Error!void {
    if (mutated("bind-ignores-left-wal") or !try leftReplicationWal(path) or try isProtected(path)) return;
    filesystem.setDetail(error.CommitSetNeedsRepair, "{s}" ++ hidden_wal_suffix ++ " holds commits of another replicating database, probably a deleted one that was at {s}; the store was not bound and nothing was changed; move that file away, or delete it if you do not need its commits, then bind the store again", .{ path, path });
    return error.CommitSetNeedsRepair;
}

/// Fails with `ReadOnly`, its detail naming the file, unless this process can
/// write everything an enable or a disable of replication writes by name
/// (#751). One that began and then met such a file could not undo what it
/// did either, and left a set no open accepts until the file was writable.
/// Writes nothing.
fn requireTransitionFiles(conn: *Conn, comptime what: enum { enable, disable }) Error!void {
    var buffer: [max_path_bytes]u8 = undefined;
    const file = try unwritableTransitionFile(conn, &buffer) orelse return;
    filesystem.setDetail(error.ReadOnly, "{s} is not writable; replication was not " ++ @tagName(what) ++ "d and nothing was changed", .{file});
    return error.ReadOnly;
}

/// Set the detail of `err`, an open refused because it could not undo an
/// interrupted enable or disable of replication: the file this process
/// cannot write. False, and no detail, when it can write all of them.
pub fn unwritableTransitionDetail(conn: *Conn, err: Error) bool {
    if (!available) unreachable;
    var buffer: [max_path_bytes]u8 = undefined;
    const file = (unwritableTransitionFile(conn, &buffer) catch return false) orelse return false;
    filesystem.setDetail(err, "an enable or disable of replication was interrupted, and rolling it back needs {s} to be writable, which it is not; make it writable, then open the set read-write once, with no other handle open", .{file});
    return true;
}

/// The first file or directory that an enable or a disable of replication,
/// or its undo, writes, renames or removes and this process cannot: a
/// member's directory, database file or WAL (its `-shm` stays as it is), and
/// the replication state directory. Windows does not replace or remove a
/// file with the read-only attribute either: there also the node state and
/// what is in that directory. Clears this thread's detail.
fn unwritableTransitionFile(conn: *Conn, buffer: *[max_path_bytes]u8) Error!?[]const u8 {
    for (0..cwal.max_members) |slot| {
        if (!conn.has(slot)) continue;
        const path = conn.paths[slot];
        if (try filesystem.classifyParent(path) != .local_writable) return std.fs.path.dirname(path) orelse ".";
        for ([_][]const u8{ "", "-wal", hidden_wal_suffix }) |suffix| {
            if (try unwritable(buffer, path, suffix)) |file| return file;
        }
    }
    const on_windows = builtin.os.tag == .windows;
    if (on_windows) if (try unwritable(buffer, conn.paths[0], node_state.suffix)) |file| return file;
    const dir = std.fmt.bufPrint(buffer, "{s}" ++ repl_state.dir_suffix, .{conn.paths[0]}) catch return error.CantOpen;
    if (!filesystem.canAccess(dir, .{})) return null;
    if (try filesystem.classify(dir) != .local_writable) return dir;
    if (on_windows) {
        const io = std.Io.Threaded.global_single_threaded.io();
        var handle = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return error.CantOpen;
        defer handle.close(io);
        var entries = handle.iterate();
        while (entries.next(io) catch return error.CantOpen) |entry| {
            var name: [max_path_bytes]u8 = undefined;
            const file = std.fmt.bufPrint(&name, "{s}/{s}", .{ dir, entry.name }) catch return error.CantOpen;
            if (filesystem.isWritable(file)) continue;
            @memcpy(buffer[0..file.len], file);
            return buffer[0..file.len];
        }
    }
    return null;
}

/// `path` with `suffix`, in `buffer`, if that file exists and this process
/// cannot write it.
fn unwritable(buffer: *[max_path_bytes]u8, path: []const u8, suffix: []const u8) Error!?[]const u8 {
    const file = std.fmt.bufPrint(buffer, "{s}{s}", .{ path, suffix }) catch return error.CantOpen;
    return if (filesystem.canAccess(file, .{}) and !filesystem.isWritable(file)) file else null;
}

/// Steps 4 to 6 of `enableReplication`.
fn enableProtected(conn: *Conn, db: *sqlite.Database, node: *node_state.State, initial: *repl_state.State) Error!void {
    for (1..cwal.max_members) |slot| {
        if (!conn.has(slot)) continue;
        try setProtection(conn, db, slot, true);
        try stopAfter(db, .repl_enable_protect_store);
    }
    try setProtection(conn, db, 0, true);
    try stopAfter(db, .repl_enable_protect_main);

    initial.history_id = node.current.?;
    repl_state.File.create(conn.paths[0], initial) catch |err| return if (err == error.Busy) error.Busy else error.CantOpen;
    try stopAfter(db, .repl_enable_state);

    node.role = .enabled;
    try writeNode(conn, node);
}

/// The preflight of an enable over outstanding prepares (#416), with the
/// set alone: each one not resolved yet must pass the checks its commit
/// will run, so that none is carried into a history in which it could never
/// commit. Changes nothing; `PreparedMemberChanged` names the first that
/// fails. A re-mint's (#489) also takes a file still at incarnation 0,
/// which the next translation makes current.
fn checkOutstandingPrepares(conn: *Conn, comptime of: enum { enable, remint }) Error!void {
    const tag = if (of == .enable) "reenable" else "remint";
    if (mutated(tag ++ "-no-preflight")) return;
    for (conn.holdsNow()) |hold| {
        if (hold.state == 0) continue;
        // With the set alone every reservation's death check has run.
        if (hold.state != 2) return error.Busy;
        conn.beginRead(0) catch |err| return mapError(err);
        defer conn.rollbackOpen();
        // The outcome first: a resolved prepare's members may have changed.
        if ((conn.recordedOutcome(hold.xid) catch |err| return mapError(err)) != .unknown and !mutated(tag ++ "-outcome-late")) continue;
        // A damaged or missing file could never commit. One that cannot be
        // read now says nothing about the prepare.
        const checked = if (cwal.Conn.readSidecar(conn.paths[0], &hold.xid) catch |err| switch (err) {
            error.Io => return mapError(err),
            error.ProtocolViolation => null,
        }) |found| blk: {
            var sc = found;
            defer sc.deinit();
            break :blk if (of == .enable) conn.checkPrepared(&sc) else conn.checkTranslatable(&sc);
        } else error.MemberChanged;
        checked catch |err| {
            const what = if (of == .enable) "replication cannot be enabled" else "the history cannot be re-minted";
            if (err == error.MemberChanged) filesystem.setDetail(error.PreparedMemberChanged, "prepared transaction {x} does not match its members, so " ++ what ++ "; abort it or repair the set first", .{&hold.xid});
            return mapError(err);
        };
    }
}

/// Give the prepares made before the source history the store identities of
/// their members in it (#416, decision 6), at each writer's open of a
/// replication-enabled set, under the gate, once the streams have started
/// and any interrupted transition is rolled back. Also when a resolution, a
/// cut or an export finds a store whose stream began after the prepare
/// (`Untranslated`, #936); it holds no lock and no read then. Only the
/// file's recorded identities decide, so an open after a crash, a failed
/// write or an invalidation of the history goes on where the last one
/// stopped:
///
/// - already the identity now: nothing to do;
/// - the store's at incarnation 0: the file is replaced by the same one
///   with the identity now (`writePrepareFile`: synced, then renamed), under
///   the prepare's reservations, so no resolver runs meanwhile. Its hold
///   stands throughout, and before and after the rename the file is a valid
///   vote;
/// - neither, for any member: never translated. The file and its hold stay,
///   its commit is refused (`PreparedMemberChanged`), and the history
///   records a discontinuity before anything can be cut from it.
///
/// A resolved prepare is left to the sweep.
pub fn translatePrepares(conn: *Conn) Error!void {
    if (!available) return;
    if (conn.role != .writer or conn.replica or conn.repl == null) return;
    for (conn.holdsNow()) |hold| {
        if (hold.state == 2) break;
    } else return;
    hit("translate-prepares");
    conn.lockGate() catch |err| return mapError(err);
    defer conn.unlockGate();
    for (conn.holdsNow()) |hold| {
        if (hold.state == 2) translatePrepare(conn, &hold.xid, hold.wmask) catch |err| return mapError(err);
    }
}

fn translatePrepare(conn: *Conn, xid: *const cwal.Xid, wmask: u32) !void {
    {
        try conn.beginRead(0);
        defer conn.rollbackOpen();
        // A file gone under an outcome this read does not see yet
        // (`error.Retry`) has a resolver at work: the reservations below
        // wait for it.
        if (openPrepareStores(conn, xid)) |found| switch (found orelse return) {
            .current => return,
            .original => if (mutated("reenable-untranslated") or (mutated("remint-open-skips") and try conn.replInvalidated())) return,
            .other => {
                if (mutated("reenable-bad-silent")) return;
                return conn.replInvalidateDiscontinuity();
            },
        } else |err| if (err != error.Retry) return err;
    }
    conn.resolve_xid = xid.*;
    defer conn.resolve_xid = null;
    try conn.beginDeclared(0, wmask);
    defer {
        conn.rollbackOpen();
        conn.endCommit();
    }
    // Again under the reservations: another handle may have resolved it.
    const found = openPrepareStores(conn, xid) catch |err| return if (err == error.Retry) error.Io else err;
    if (found != .original) return;
    var sc = try cwal.Conn.readSidecar(conn.paths[0], xid) orelse return error.Io;
    defer sc.deinit();
    try conn.restampSidecar(&sc);
    try replication_sidecar.writePrepareFile(conn.paths[0], xid, sc.bytes);
}

/// The stores prepare `xid`'s file records, in the open transaction; null
/// if it is resolved, `Retry` if it has no file.
fn openPrepareStores(conn: *Conn, xid: *const cwal.Xid) !?cwal.Conn.SidecarStores {
    if (try conn.recordedOutcome(xid.*) != .unknown) return null;
    var sc = try cwal.Conn.readSidecar(conn.paths[0], xid) orelse return error.Retry;
    defer sc.deinit();
    return try conn.sidecarStores(&sc);
}

/// A node state for a set that has none: a new node id and main's
/// installation identity (7.6).
fn freshNode(conn: *Conn) Error!node_state.State {
    const id = cwal.fileId(conn.paths[0]) orelse return error.CantOpen;
    return .{ .node_id = node_state.newNodeId(), .install_dev = id.dev, .install_ino = id.ino, .install_btime = id.btime };
}

/// Write `node` as this set's node state and keep it with the handle.
/// Stale overrides are removed first (`pruneOverrides`).
fn writeNode(conn: *Conn, node: *const node_state.State) Error!void {
    var pruned = node.*;
    try pruneOverrides(conn, &pruned);
    try store_routing.storeNode(conn.db.?, conn.paths[0], &pruned);
}

/// Override removal (#406, r3-decisions 7.6): drop every override that
/// routes nothing any more, as main's database file has it. Either no row of
/// the file matches its key (an unbind, or a rebind, which gives the slot a
/// new store id), or the row that does holds its path (an adopted path).
///
/// The file decides, not what SQL sees through main's WAL (#416): the next
/// opener lists the stores from the file before it recovers anything
/// (`readMembers`), so while the file still holds the old path, only the
/// override keeps it from the old file. The file counts only while it holds
/// main's whole WAL, synced (`cwal.Conn.mainSettled`); otherwise every
/// override stays, which changes no route. Runs at every node-state write of
/// a handle (`writeNode`); a reader never writes the node state.
fn pruneOverrides(conn: *Conn, node: *node_state.State) Error!void {
    if (node.override_count == 0) return;
    if (mutated("prune-keeps-stale")) return;
    const routing = try store_routing.forConnection(conn.db.?);
    const settled = conn.mainSettled();
    if (settled == null and !mutated("path-adopt-unsettled") and !mutated("path-adopt-drop-early")) return;
    var file = openImmutable(conn.paths[0]) catch |err| return if (err == error.NoMemory) err else {};
    defer file.deinit();
    const source = if (mutated("path-adopt-drop-early")) conn.db.? else file.handle;
    var pruned = node.*;
    for (node.overrideSlice()) |*o| {
        const row = overrideRow(source, routing, o) catch return;
        if (row != .other_path) pruned.dropOverride(o.slot);
    }
    if (!mutated("path-adopt-unsettled") and !mutated("path-adopt-drop-early") and !std.meta.eql(settled, conn.mainSettled())) return;
    node.* = pruned;
}

/// What main's binding rows, read through `db`, hold for the override `o`.
const OverrideRow = enum {
    /// No row matches its key.
    none,
    /// The row that matches it holds another path.
    other_path,
    /// The row that matches it holds the override's path.
    its_path,
};

// badbox-ignore zig/raw-sqlite-operation-bypass: it runs inside the engine's begin, as `resolveMembers` does
fn overrideRow(db: *sqlite.c.sqlite3, routing: *const store_routing.Routing, o: *const node_state.Override) Error!OverrideRow {
    var statement: ?*sqlite.c.sqlite3_stmt = null;
    defer _ = sqlite.c.sqlite3_finalize(statement);
    if (sqlite.zova_prepare(db, "select role, name, store_id, bound_set_id, path from main._zova_bound_stores where slot = ?1", -1, 0, &statement, null) != sqlite.c.SQLITE_OK) {
        if (std.mem.startsWith(u8, std.mem.span(sqlite.c.sqlite3_errmsg(db)), "no such table")) return .none;
        return error.SqliteError;
    }
    _ = sqlite.c.sqlite3_bind_int64(statement, 1, o.slot);
    const rc = sqlite.c.sqlite3_step(statement);
    if (rc == sqlite.c.SQLITE_DONE) return .none;
    if (rc != sqlite.c.SQLITE_ROW) return error.SqliteError;
    const row: store_routing.Row = .{
        .slot = o.slot,
        .role = columnText(statement, 0) catch return error.NoMemory,
        .name = columnText(statement, 1) catch return error.NoMemory,
        .store_id = columnText(statement, 2) catch return error.NoMemory,
        .bound_set_id = columnText(statement, 3) catch return error.NoMemory,
        .path = columnText(statement, 4) catch return error.NoMemory,
    };
    if (!store_routing.keyMatches(o, row)) return .none;
    var path_buffer: [max_path_bytes]u8 = undefined;
    const routed = try store_routing.overridePath(routing, o, &path_buffer);
    return if (std.mem.eql(u8, routed, row.path)) .its_path else .other_path;
}

/// The mint rule (r3-decisions 7.2): a new current history id; the base is
/// main's history id as read now (a snapshot read, which a hold does not
/// block), or absent. Another mint before adoption reads the same
/// unadopted value, so only `current` moves; but where adoption committed
/// the current id to main and did not clear the base (its gate was busy,
/// or the process died in between), main holds the old current, which
/// becomes the base. Keeping the old base there would break invariant H.
///
/// The value read is never one F10 has not seen: an enable mints on a set
/// whose role is not `enabled`, where main's id is inert; a re-mint runs on
/// a writer whose open checked main's id (`checkHistoryIdentity`), and
/// only adoption, which writes the current id, writes it since.
fn mint(node: *node_state.State, db: *sqlite.Database) Error!void {
    if (!(node.history_adoption_pending and mutated("mint-keeps-base"))) {
        node.base = try replication_identity.read(db);
    }
    node.history_adoption_pending = true;
    var id: node_state.Id = undefined;
    sqlite.c.sqlite3_randomness(id.len, &id);
    node.current = id;
}

/// Replace the policy and limits of the replication-enabled set this handle
/// has open, durably in its state file (#361). Every handle of the set sees
/// them at once (the shared page). `Misuse` on a set without replication.
pub fn setReplicationOptions(conn: *Conn, settings: ReplicationSettings) Error!void {
    if (!available) return error.UnsupportedZovaVersion;
    if (conn.repl == null) return error.Misuse;
    const policy = std.enums.fromInt(repl_state.Policy, settings.policy) orelse return error.InvalidArgument;
    conn.replSetOptions(policy, settings.copy_lag_limit_bytes, settings.retention_limit_bytes, settings.min_cut_interval_ms) catch |err| return mapError(err);
}

pub const ReplicationStatus = if (available) cwal.repl_source.Source.Status else struct {};

/// The source history's status (#361); null on a set without replication.
pub fn replicationStatus(conn: *Conn) Error!?ReplicationStatus {
    if (!available) return null;
    return conn.replStatus() catch |err| mapError(err);
}

/// Whether the producer owes a cut for the open set or a token (#411,
/// `cwal.Conn.replCutOwed`).
pub fn replicationCutOwed(conn: *Conn) Error!bool {
    if (!available) return false;
    return conn.replCutOwed() catch |err| mapError(err);
}

/// The token of this handle's last prepare (`prep_token`) and of its last
/// hold release (`resolve_token`), #411; (none, 0) when no token covers it.
/// For tests and benchmarks: `prepare` and `resolvePrepared` return both.
pub fn preparedToken(conn: *Conn) HistoryPosition {
    if (!available) unreachable;
    const p = conn.prep_token orelse return .{ .history_id = @splat(0), .k = 0 };
    return .{ .history_id = p.history_id, .k = p.k };
}

pub fn resolvedToken(conn: *Conn) HistoryPosition {
    if (!available) unreachable;
    const p = conn.resolve_token orelse return .{ .history_id = @splat(0), .k = 0 };
    return .{ .history_id = p.history_id, .k = p.k };
}

/// Discontinuity detection at a writer's open (F10, #402 invariant H):
/// main's `history_id` must be the node's current history, or its base
/// while history adoption is pending; the source history must be the
/// node's current one. Anything else (main changed outside the history, a
/// re-mint stopped between its steps) is recorded as a discontinuity
/// unless the history is invalidated already. Nothing on a set without
/// replication.
pub fn checkHistoryIdentity(conn: *Conn, db: *sqlite.Database) Error!void {
    if (!available) return;
    if (conn.repl == null or conn.role != .writer) return;
    const node = (try store_routing.nodeOf(conn.db.?)) orelse return error.CommitSetNeedsRepair;
    const current = node.current orelse return error.CommitSetNeedsRepair;
    if (!historyAccepted(&node, try replication_identity.read(db))) {
        conn.replInvalidateDiscontinuity() catch |err| return mapError(err);
        return;
    }
    conn.replCheckIdentity(current) catch |err| return mapError(err);
}

/// The node state of the set this handle has open, as last read or
/// written through this connection (null: none).
pub fn nodeState(conn: *Conn) Error!?node_state.State {
    if (!available) return null;
    return store_routing.nodeOf(conn.db.?);
}

/// The installation check at a writer's open (#402, r3-decisions 7.6):
/// the node state belongs to main's installation, the device, inode and
/// birth time it records (`node_state.sameInstallation`). A file-level
/// copy, a restore or a move across file systems changes it; the birth
/// time tells a file created in place of main from main where the file
/// system reuses the inode number at once, as ext4 does. Live prepared sidecars of another installation already
/// failed the open (`cwal.Conn.open`, #407); otherwise the set is a new
/// node: the history, if any, is invalidated as a discontinuity first, then
/// the node state takes a new node id and main's identity, so the old
/// node's pending bind is inert here. Under the gate, re-read: another
/// handle may have done it.
pub fn checkInstallation(conn: *Conn) Error!void {
    if (!available) return;
    if (conn.role != .writer or conn.replica) return;
    const cached = (try store_routing.nodeOf(conn.db.?)) orelse return;
    const id = cwal.fileId(conn.paths[0]) orelse return error.CantOpen;
    if (node_state.sameInstallation(&cached, id)) return;
    if (mutated("install-skip")) return;
    conn.lockGate() catch |err| return mapError(err);
    defer conn.unlockGate();
    var node = (try store_routing.reloadNode(conn.db.?)) orelse return;
    if (node_state.sameInstallation(&node, id)) return;
    if (node.role == .enabled or node.role == .enabling) {
        conn.replInvalidateDiscontinuity() catch |err| return mapError(err);
    }
    node.node_id = node_state.newNodeId();
    node.install_dev = id.dev;
    node.install_ino = id.ino;
    node.install_btime = id.btime;
    try writeNode(conn, &node);
}

/// History adoption (#402, r3-decisions 3.4): commit the node's current
/// history id into main, then clear the base in the node state. A {main}
/// commit that never waits: a busy main, a prepared transaction holding
/// main, or an open transaction on this handle defers it to the next
/// opportunity (a writer's open, a resolution that releases main, a
/// producer tick). Invariant H holds at every crash point: before the
/// commit main holds the base, after it the current id, and both are
/// accepted while adoption is pending.
///
/// Other handles may adopt at the same time, so the node state is written
/// under the open/close gate, taken without waiting, and re-read under it:
/// a handle that finds adoption done writes nothing. Enable, disable and
/// re-mint hold the set alone, so only adoption writes the node state of
/// a set other handles have open.
pub fn adoptHistory(conn: *Conn, db: *sqlite.Database) Error!void {
    if (!available) return;
    if (conn.role != .writer or conn.replica) return;
    if (sqlite.c.sqlite3_get_autocommit(conn.db) == 0) return;
    const cached = (try store_routing.nodeOf(conn.db.?)) orelse return;
    if (!cached.history_adoption_pending or cached.role != .enabled) return;
    if (mutated("adopt-skip")) return;
    const wait_ms = conn.wait_ms;
    conn.setBusyTimeout(0);
    defer conn.setBusyTimeout(@intCast(wait_ms));
    adoptCommit(db, &cached.current.?) catch |err| switch (err) {
        error.Busy, error.ReplicationBackpressure => if (!mutated("adopt-busy-fails")) return else return err,
        else => return err,
    };
    hit("adopt-committed");
    conn.lockGate() catch |err| switch (err) {
        error.Busy => return,
        else => return mapError(err),
    };
    defer conn.unlockGate();
    var node = (try store_routing.reloadNode(conn.db.?)) orelse return;
    if (!node.history_adoption_pending or node.role != .enabled) return;
    // A re-mint since `cached` was read needs a handle of its own to adopt.
    if (!optionalIdEql(node.current, cached.current)) return;
    node.history_adoption_pending = false;
    node.base = null;
    try writeNode(conn, &node);
}

/// Path adoption (#406, r3-decisions 7.6): rewrite main's binding row of
/// each overridden slot to the override's path, then, once main's database
/// file holds the row, drop the override from the node state. Invariant P:
/// the resolver returns the same file before, during and after, since the
/// row and the override name the same file (`store_routing.overridePath`,
/// the same string too). Durable order: the {main} commit, a checkpoint of
/// main, the node state. An opener lists the stores from main's database
/// file, so the override, and its pending flag, stay until the file holds
/// the new path (`pruneOverrides`, #416): dropped at the commit, a crash
/// before the checkpoint would route to the old path, and to the old file if
/// one is still there.
///
/// The checkpoint is one PASSIVE attempt, which a reader of an older
/// snapshot or a commit in flight can stop; later calls try again. A slot
/// whose row already holds the path is not committed again.
///
/// Like history adoption it never waits and never blocks a transition: a
/// writer handle only, outside any transaction, no busy timeout; a busy
/// main, a hold on main or backpressure defers it to the next opportunity
/// (a writer's open, a resolution that releases main, a producer tick).
/// Roles `enabled`, `disabled` and `promoted` only. Each row is updated
/// only where its whole key still matches the override, so a rebind or an
/// unbind since makes the update a no-op and the override stale.
///
/// Identity: a slot is adopted only where this handle has the store
/// attached at the override's file (the same device and inode), whose
/// store id the open checked against the row (`validateCwalBoundStore`).
/// A file put at the override's path since is not adopted.
///
/// After adoption a slot has no override: its row's absolute path routes
/// it, as any bound store's, so moving the set's directory then breaks
/// its routing as it does for any set. Only slots whose adoption is still
/// pending route relative to main's directory.
pub fn adoptPaths(conn: *Conn, db: *sqlite.Database) Error!void {
    if (!available) return;
    if (conn.role != .writer or conn.replica) return;
    if (sqlite.c.sqlite3_get_autocommit(conn.db) == 0) return;
    const cached = (try store_routing.nodeOf(conn.db.?)) orelse return;
    if (cached.path_adoption_pending == 0) return;
    switch (cached.role) {
        .enabled, .disabled, .promoted => {},
        else => return,
    }
    const routing = try store_routing.forConnection(conn.db.?);
    var adopt: u32 = 0;
    for (cached.overrideSlice()) |*o| {
        const bit = @as(u32, 1) << @intCast(o.slot);
        if (cached.path_adoption_pending & bit == 0) continue;
        if (!conn.has(o.slot)) continue;
        if (try overrideRow(conn.db.?, routing, o) != .other_path and !mutated("path-adopt-any-row")) continue;
        if (!mutated("path-adopt-no-identity")) {
            var path_buffer: [max_path_bytes]u8 = undefined;
            const routed = try store_routing.overridePath(routing, o, &path_buffer);
            var z_buffer: [max_path_bytes + 1]u8 = undefined;
            const routed_z = std.fmt.bufPrintSentinel(&z_buffer, "{s}", .{routed}, 0) catch return error.CantOpen;
            const file = cwal.fileId(routed_z.ptr) orelse continue;
            const attached = conn.memberId(o.slot) orelse continue;
            if (!file.same(attached)) continue;
        }
        adopt |= bit;
    }
    if (adopt != 0 and mutated("path-adopt-drop-first")) {
        var node = cached;
        for (cached.overrideSlice()) |*o| {
            if (adopt & (@as(u32, 1) << @intCast(o.slot)) != 0) node.dropOverride(o.slot);
        }
        try store_routing.storeNode(conn.db.?, conn.paths[0], &node);
        hit("path-adopt-dropped");
    }
    const wait_ms = conn.wait_ms;
    if (!mutated("path-adopt-blocks")) conn.setBusyTimeout(0);
    defer conn.setBusyTimeout(@intCast(wait_ms));
    if (adopt != 0) {
        pathCommit(db, routing, &cached, adopt) catch |err| switch (err) {
            error.Busy, error.ReplicationBackpressure => return,
            else => return err,
        };
        hit("path-adopt-committed");
    }
    if (conn.mainSettled() == null and !mutated("path-adopt-drop-early")) _ = conn.checkpointMember(0) catch false;
    hit("path-adopt-checkpointed");
    var pruned = cached;
    try pruneOverrides(conn, &pruned);
    if (pruned.override_count == cached.override_count) return;
    conn.lockGate() catch |err| switch (err) {
        error.Busy => return,
        else => return mapError(err),
    };
    defer conn.unlockGate();
    var node = (try store_routing.reloadNode(conn.db.?)) orelse return;
    // `writeNode` drops the overrides main's database file no longer needs.
    try writeNode(conn, &node);
    hit("path-adopt-dropped");
}

/// Drop the overrides of `slots`, whose rows a relocation (#629) gave the
/// path to use, once main's database file holds the rows, from which the
/// next opener lists the stores. Until then the overrides still
/// route to the old files: `Busy`, and the relocation can be run again.
pub fn dropMovedOverrides(conn: *Conn, slots: []const u8) Error!void {
    var node = (try store_routing.reloadNode(conn.db.?)) orelse return;
    var found = false;
    for (slots) |slot| found = found or node.findOverride(slot) != null;
    if (!found) return;
    if (conn.mainSettled() == null) return error.Busy;
    for (slots) |slot| node.dropOverride(slot);
    try writeNode(conn, &node);
    hit("relocate-override-dropped");
}

/// Path adoption's {main} commit: per slot in `adopt`, the row's path
/// becomes the override's where the row still matches its whole key.
fn pathCommit(db: *sqlite.Database, routing: *const store_routing.Routing, node: *const node_state.State, adopt: u32) Error!void {
    try db.beginImmediate();
    errdefer db.rollback() catch {};
    const sql = if (mutated("path-adopt-any-row"))
        "update main._zova_bound_stores set path = ?1 where slot = ?2"
    else
        "update main._zova_bound_stores set path = ?1 where slot = ?2 and role = ?3 and name = ?4 and lower(store_id) = ?5 and lower(bound_set_id) = ?6";
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    for (node.overrideSlice()) |*o| {
        if (adopt & (@as(u32, 1) << @intCast(o.slot)) == 0) continue;
        var path_buffer: [max_path_bytes]u8 = undefined;
        const routed = try store_routing.overridePath(routing, o, &path_buffer);
        const store_hex = std.fmt.bytesToHex(o.store_id, .lower);
        const set_hex = std.fmt.bytesToHex(o.bound_set_id, .lower);
        try stmt.reset();
        try stmt.clearBindings();
        try stmt.bindText(1, routed);
        try stmt.bindInt64(2, o.slot);
        if (!mutated("path-adopt-any-row")) {
            try stmt.bindText(3, o.kind.role());
            try stmt.bindText(4, o.name());
            try stmt.bindText(5, &store_hex);
            try stmt.bindText(6, &set_hex);
        }
        try stmt.expectDone();
    }
    try db.commit();
}

/// Finish a promotion a crash stopped after it renamed the standby (#406,
/// `replication_standby.Applier.promote` step 7): node state `promoting`
/// becomes `promoted`, by a writer with the set alone (`Busy` otherwise).
/// Only the node state changes, so the holds of the prepares it brought
/// (#416) stay and do not stop it.
/// A reader is refused (`CommitSetNeedsRepair`) and writes nothing.
pub fn finishPromotion(conn: *Conn) Error!void {
    if (!available) return;
    const cached = (try store_routing.nodeOf(conn.db.?)) orelse return;
    if (cached.role != .promoting) return;
    if (conn.role != .writer) {
        filesystem.setDetail(error.CommitSetNeedsRepair, "a promotion of {s} was interrupted; open the set read-write once, with no other handle open, to finish it", .{conn.paths[0]});
        return error.CommitSetNeedsRepair;
    }
    if (!(conn.holdAloneOverPrepares() catch |err| return mapError(err))) return error.Busy;
    defer conn.releaseAlone() catch {};
    var node = (try store_routing.reloadNode(conn.db.?)) orelse return;
    if (node.role != .promoting) return;
    node.role = .promoted;
    try writeNode(conn, &node);
}

fn adoptCommit(db: *sqlite.Database, current: *const node_state.Id) Error!void {
    if (optionalIdEql(try replication_identity.read(db), current.*)) return;
    try db.beginImmediate();
    errdefer db.rollback() catch {};
    try replication_identity.write(db, current);
    try db.commit();
}

/// Invariant H: main's history id is the current one, or the base while
/// adoption is pending.
fn historyAccepted(node: *const node_state.State, main_id: ?node_state.Id) bool {
    if (optionalIdEql(main_id, node.current)) return true;
    return node.history_adoption_pending and optionalIdEql(main_id, node.base);
}

fn optionalIdEql(a: ?node_state.Id, b: ?node_state.Id) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, &a.?, &b.?);
}

/// Start a new source history on the replication-enabled set this writer
/// handle has open, while no other handle has it open (`Busy` otherwise, and
/// beside a query left open since this handle prepared a transaction),
/// outside a transaction (F10). Main is not written (#402). Outstanding
/// prepared transactions keep their holds and votes (#489): each one's
/// file moves through its stores' identities at incarnation 0 into the
/// new history's (notes/zova-2.0-remint-prepares-489.md). Steps, each
/// durable before the next:
///
/// 0. With the set alone, check every outstanding prepare
///    (`checkOutstandingPrepares`); `PreparedMemberChanged` names one that
///    no longer matches its members, and nothing changes.
/// 1. Invalidate the history with reason `manual`, unless it is
///    invalidated already, so nothing extends it from here on.
/// 2. Restamp each outstanding prepare's file to its stores' identities at
///    incarnation 0 (`translateOut`), verified against the incarnations in
///    the state, which are kept until every file is at 0.
/// 3. Node state: a fresh current history id (`mint`; the base is the id
///    main holds).
/// 4. A new state with no envelope and no invalidation (the policy and
///    limits stay); this is the commit point. Then the old history's
///    segments are removed.
/// 5. Every member's stream starts at its live WAL, in one synced state
///    store; the first cut bootstraps every member.
/// 6. Each prepare's file takes its stores' identities in the new history
///    (`translatePrepares`, as after an enable).
///
/// A crash after step 1 leaves an invalidated history, and one after step
/// 3 one whose id differs from the node's; either way the history stays
/// invalidated until `remintHistory` runs again, and the next writer open
/// translates every file back to the old history's identities. A crash
/// after step 4 leaves an unstarted history, whose streams the next writer
/// open starts before it translates every file into the new history. A
/// failure inside the call translates back or on at once; if that fails
/// too, this handle's next resolve or re-mint does it first.
pub fn remintHistory(conn: *Conn, db: *sqlite.Database) Error!void {
    if (!available) return error.UnsupportedZovaVersion;
    if (conn.role != .writer) return error.ReadOnly;
    if (conn.repl == null) return error.Misuse;
    if (sqlite.c.sqlite3_get_autocommit(conn.db) == 0) return error.ObjectTransactionActive;
    // The members could not be compared: SQLite reads them as prepared (#858).
    if (conn.ownPrepares() != 0 and !mutated("remint-own-prepare")) {
        filesystem.setDetail(error.Busy, "a query that was open when this handle prepared a transaction still is; the history cannot be re-minted until the query ends", .{});
        return error.Busy;
    }
    // Or with a commit that was undone (#877).
    if (conn.undoneReads() != 0 and !mutated("remint-undone")) {
        filesystem.setDetail(error.Busy, "a query that was open when a commit of this handle was undone still is; the history cannot be re-minted until the query ends", .{});
        return error.Busy;
    }
    try payOwedTranslation(conn);
    // Writes no held member, and a write of one is still refused.
    const held = if (mutated("remint-hold-alone-plain")) conn.holdAlone() else conn.holdAloneOverPrepares();
    if (!(held catch |err| return mapError(err))) return error.Busy;
    defer conn.releaseAlone() catch {};
    try checkOutstandingPrepares(conn, .remint);
    // A resolver that died after recording its outcome left its hold and
    // file; the old history's identities in that file must not reach a
    // cut of the new one. The writer open after an enable sweeps them; a
    // re-mint does not reopen.
    if (!mutated("remint-no-sweep")) conn.sweepResolved();
    remintSteps(conn, db) catch |err| {
        // A test's stop stands for a crash: the next open recovers.
        if (err != error.Interrupt) settleRemint(conn);
        return err;
    };
}

fn remintSteps(conn: *Conn, db: *sqlite.Database) Error!void {
    conn.replInvalidateManual() catch |err| return mapError(err);
    try stopAfter(db, .repl_remint_invalidate);
    const restart_first = mutated("remint-restart-before-out");
    if (!restart_first) try translateOut(conn, db);
    var node = (try store_routing.nodeOf(conn.db.?)) orelse return error.CommitSetNeedsRepair;
    try mint(&node, db);
    try writeNode(conn, &node);
    try stopAfter(db, .repl_remint_mint);
    conn.replRestart(node.current.?) catch |err| return mapError(err);
    try stopAfter(db, .repl_remint_restart);
    if (restart_first) try translateOut(conn, db);
    conn.replStart() catch |err| return mapError(err);
    try stopAfter(db, .repl_remint_start);
    for (conn.holdsNow()) |hold| {
        if (hold.state != 2) continue;
        conn.lockGate() catch |err| return mapError(err);
        defer conn.unlockGate();
        translatePrepare(conn, &hold.xid, hold.wmask) catch |err| return mapError(err);
        try stopAfter(db, .repl_remint_in);
    }
    // The new history bootstraps every member; the old one's retired
    // sidecars are no longer needed (#411).
    cwal.Conn.removeRetired(conn.paths[0]);
}

/// Step 2 of `remintHistory`: each outstanding prepare's file restamped to
/// its stores' identities at incarnation 0, under the prepare's
/// reservations. A file is restamped only if every one of its stores is
/// the one it records, now or at incarnation 0 (R-out-verified); a store
/// that changed since the preflight stops the re-mint with the file
/// untouched. A resolved prepare's file is left to the sweep.
fn translateOut(conn: *Conn, db: *sqlite.Database) Error!void {
    for (conn.holdsNow()) |hold| {
        if (hold.state != 2) continue;
        conn.lockGate() catch |err| return mapError(err);
        defer conn.unlockGate();
        translateOutOne(conn, &hold.xid, hold.wmask) catch |err| {
            if (err == error.MemberChanged) filesystem.setDetail(error.PreparedMemberChanged, "prepared transaction {x} no longer matches its members, so the history cannot be re-minted; abort it or repair the set first", .{&hold.xid});
            return mapError(err);
        };
        try stopAfter(db, .repl_remint_out);
    }
}

fn translateOutOne(conn: *Conn, xid: *const cwal.Xid, wmask: u32) !void {
    conn.resolve_xid = xid.*;
    defer conn.resolve_xid = null;
    try conn.beginDeclared(0, wmask);
    defer {
        conn.rollbackOpen();
        conn.endCommit();
    }
    // The sweep released every resolved prepare; one it could not is a
    // failure, not a file to carry into the new history.
    if (try conn.recordedOutcome(xid.*) != .unknown) return error.Io;
    var sc = try cwal.Conn.readSidecar(conn.paths[0], xid) orelse return error.Io;
    defer sc.deinit();
    if (try conn.sidecarStores(&sc) == .other and !mutated("remint-out-unverified")) return error.MemberChanged;
    const recorded = try std.heap.c_allocator.dupe(u8, sc.bytes);
    defer std.heap.c_allocator.free(recorded);
    try conn.restampSidecarAt(&sc, false);
    if (std.mem.eql(u8, recorded, sc.bytes)) return;
    try replication_sidecar.writePrepareFile(conn.paths[0], xid, sc.bytes);
}

/// After a failed re-mint, with the set still alone: start the streams if
/// it got past its commit point, then give every prepare file the
/// identities of the state as it is (`translatePrepares`). If that fails
/// too, this handle owes the translation (`payOwedTranslation`).
fn settleRemint(conn: *Conn) void {
    conn.translation_owed = true;
    if (conn.replUnstarted() catch return) conn.replStart() catch return;
    translatePrepares(conn) catch return;
    conn.translation_owed = false;
}

/// The translation a failed re-mint left owing on this handle (#489, M6):
/// before it resolves or re-mints, so a file not translated yet never
/// reads as a changed member. Its error (`CantOpen`, `Busy`) is the call's.
fn payOwedTranslation(conn: *Conn) Error!void {
    if (!conn.translation_owed or mutated("remint-owed-ignored")) return;
    try translatePrepares(conn);
    conn.translation_owed = false;
}

/// Take the next cut of the source history and make its envelope durable
/// (#360 part 2; the producer, #362, calls it). Autocommit only
/// (`ObjectTransactionActive` inside a transaction); `Misuse` on a set
/// without replication. Returns the envelope's k.
pub fn replicationCut(conn: *Conn) Error!u64 {
    if (!available) return error.UnsupportedZovaVersion;
    if (conn.repl == null) return error.Misuse;
    if (conn.txn != .none or sqlite.c.sqlite3_get_autocommit(conn.db) == 0) return error.ObjectTransactionActive;
    return conn.replCut() catch |err| {
        if (err != error.Untranslated or mutated("cut-untranslated")) return mapError(err);
        try translatePrepares(conn);
        return conn.replCut() catch |second| mapError(second);
    };
}

/// Take the source history's producer lease (#362) and return the
/// descriptor that holds it; `releaseProducerLease` gives it back, and so
/// does the holder's death. `Busy` while another producer holds it;
/// `Misuse` on a set without replication.
pub fn takeProducerLease(conn: *Conn) Error!c_int {
    if (!available) return error.UnsupportedZovaVersion;
    if (conn.repl == null) return error.Misuse;
    return conn.replTakeLease() catch |err| mapError(err);
}

pub fn releaseProducerLease(fd: c_int) void {
    if (!available) return;
    cwal.os.close(fd);
}

/// Whether a producer holds the lease of the set this handle has open.
pub fn producerRunning(conn: *Conn) bool {
    if (!available) return false;
    return conn.replProducerRunning();
}

/// The set's commit sequence: it changes after every commit (#362).
pub fn commitSeq(conn: *Conn) u64 {
    if (!available) return 0;
    return conn.replCommitSeq();
}

/// Sleep until the commit sequence passes `seen`, `timeout_ns` at most;
/// without a cross-process wait primitive, `poll_ns` at most.
pub fn waitCommit(conn: *Conn, seen: u64, timeout_ns: u64, poll_ns: u64) void {
    if (!available) return;
    conn.replWaitCommit(seen, timeout_ns, poll_ns);
}

/// Wake `waitCommit` sleepers of the set without a commit.
pub fn wakeCommitWaiters(conn: *Conn) void {
    if (!available) return;
    conn.replWakeCommitWaiters();
}

/// Sleep while `word` holds `expected`, `timeout_ns` at most; a plain
/// sleep of `timeout_ns` where there is no futex.
pub fn waitWord(word: *u32, expected: u32, timeout_ns: u64) void {
    if (!available) return;
    cwal.os.waitWord(word, expected, timeout_ns);
}

pub fn wakeWord(word: *u32) void {
    if (!available) return;
    cwal.os.wakeWord(word);
}

pub fn monotonicNs() u64 {
    return if (available) cwal.os.monotonicNs() else 0;
}

/// Envelope k of the source history (`Database.readEnvelope`).
pub fn readEnvelope(conn: *Conn, out_allocator: std.mem.Allocator, history_id: [16]u8, k: u64) Error![]u8 {
    if (!available) return error.UnsupportedZovaVersion;
    if (conn.repl == null) return error.Misuse;
    if (k == 0) return error.InvalidArgument;
    return conn.replReadEnvelope(out_allocator, history_id, k) catch |err| mapError(err);
}

/// Refuse a copy of the set beside a query that was open when this handle
/// prepared a transaction and still is. SQLite reads the set as prepared
/// until then, also for a query that began later, and the copy would take
/// rows that nobody has decided yet (#868). The same beside a query that was
/// open when a commit was undone: the copy would take undone rows (#877).
pub fn refuseCopyBesideOldQuery(conn: *Conn) Error!void {
    if (!available) unreachable;
    if (conn.undoneReads() != 0 and !mutated("copy-undone")) {
        filesystem.setDetail(error.Busy, "a query that was open when a commit of this handle was undone still is; the set cannot be copied until that query ends", .{});
        return error.Busy;
    }
    if (conn.ownPrepares() == 0 or mutated("copy-own-prepare")) return;
    filesystem.setDetail(error.Busy, "a query that was open when this handle prepared a transaction still is, or one that began beside it; the set cannot be copied until those queries end", .{});
    return error.Busy;
}

pub const HistoryPosition = struct { history_id: [16]u8, k: u64 };

/// Write a bootstrap of the source history at a new cut to `dest_dir`
/// (`Database.exportBootstrap`, #363). Autocommit only
/// (`ObjectTransactionActive` inside a transaction); `Misuse` on a set
/// without replication. `standby_name`: registered for retention at the
/// export's cut (#364).
pub fn exportBootstrap(conn: *Conn, dest_dir: []const u8, standby_name: ?[]const u8) Error!HistoryPosition {
    if (!available) return error.UnsupportedZovaVersion;
    if (conn.repl == null) return error.Misuse;
    if (conn.txn != .none or sqlite.c.sqlite3_get_autocommit(conn.db) == 0) return error.ObjectTransactionActive;
    const p = exportTranslated(conn, dest_dir, standby_name) catch |err| return switch (err) {
        error.DestinationExists => error.DestinationExists,
        error.NoMemory => error.NoMemory,
        else => mapError(err),
    };
    return .{ .history_id = p.history_id, .k = p.k };
}

/// The export's cut can start a store's stream too, as `replicationCut` does.
/// The failed export has taken away what it made at `dest_dir`.
fn exportTranslated(conn: *Conn, dest_dir: []const u8, standby_name: ?[]const u8) !replication_export.Position {
    return replication_export.exportBootstrap(conn, dest_dir, standby_name) catch |err| {
        if (err != error.Untranslated or mutated("cut-untranslated")) return err;
        try translatePrepares(conn);
        return replication_export.exportBootstrap(conn, dest_dir, standby_name);
    };
}

/// Record a standby's acknowledged positions (`Database.acknowledge`,
/// #364). Any handle with no transaction open; `Misuse` on a set without
/// replication.
pub fn acknowledge(conn: *Conn, standby_name: []const u8, received: HistoryPosition, applied: HistoryPosition) Error!void {
    if (!available) return error.UnsupportedZovaVersion;
    if (conn.repl == null) return error.Misuse;
    if (conn.txn != .none) return error.ObjectTransactionActive;
    conn.replAcknowledge(standby_name, .{ .history_id = received.history_id, .k = received.k }, .{ .history_id = applied.history_id, .k = applied.k }) catch |err| return mapError(err);
}

/// Stop retaining history for a standby (`Database.forgetStandby`, #364).
/// Any handle with no transaction open; `Misuse` on a set without
/// replication.
pub fn forgetStandby(conn: *Conn, standby_name: []const u8) Error!void {
    if (!available) return error.UnsupportedZovaVersion;
    if (conn.repl == null) return error.Misuse;
    if (conn.txn != .none) return error.ObjectTransactionActive;
    conn.replForgetStandby(standby_name) catch |err| return mapError(err);
}

/// The source history's id and last durable envelope.
pub fn historyPosition(conn: *Conn) Error!HistoryPosition {
    if (!available) return error.UnsupportedZovaVersion;
    if (conn.repl == null) return error.Misuse;
    const p = conn.replPosition() catch |err| return mapError(err);
    return .{ .history_id = p.history_id, .k = p.k };
}

/// The cut a commit token names (#364): one that contains every commit
/// finished on the set before the call. Any handle with no transaction
/// open; `Misuse` on a set without replication.
pub fn commitToken(conn: *Conn) Error!HistoryPosition {
    if (!available) return error.UnsupportedZovaVersion;
    if (conn.repl == null) return error.Misuse;
    if (conn.txn != .none) return error.ObjectTransactionActive;
    const p = conn.replToken() catch |err| return mapError(err);
    return .{ .history_id = p.history_id, .k = p.k };
}

/// Disable replication on the set this writer handle has open, while no
/// other handle has it open and no prepared transaction is outstanding
/// (`Busy` otherwise): `rollBackReplication` under `-alive` held
/// exclusively. Nothing to do on a disabled set.
///
/// A bind that died left its store protected, and only a set that still
/// replicates undoes that (#707), so the disable does it first: `Busy`, with
/// replication on and the store named, if it cannot now.
///
/// `ReadOnly`, with replication on, if this process cannot write a file the
/// disable writes (`requireTransitionFiles`). `not_begun` as for
/// `enableReplication`.
pub fn disableReplication(conn: *Conn, db: *sqlite.Database, not_begun: *bool) Error!void {
    if (!available) return error.UnsupportedZovaVersion;
    if (conn.role != .writer) return error.ReadOnly;
    if (!(conn.holdAlone() catch |err| return mapError(err))) return error.Busy;
    defer conn.releaseAlone() catch {};
    const layout = replicationLayout(conn, db) catch |err| {
        not_begun.* = true;
        return err;
    };
    if (layout == .disabled) return;
    if (layout == .enabled and !mutated("disable-keeps-dead-bind")) try undoDeadBind(conn);
    try requireTransitionFiles(conn, .disable);
    try rollBackReplication(conn, db);
    // No history is left to need them (#411).
    cwal.Conn.removeRetired(conn.paths[0]);
}

/// Whether an enable or a disable that failed left the set between the two
/// layouts. The handle must not write to it then; the next read-write open
/// rolls it back (`finishReplicationTransition`).
pub fn transitionUnfinished(conn: *Conn, db: *sqlite.Database) bool {
    return (replicationLayout(conn, db) catch return true) == .interrupted;
}

/// Roll back the interrupted enable or disable an open found
/// (`ReplicationLayout.interrupted`), on a writer handle while no other
/// handle has the set open (`Busy` otherwise; nothing changes then).
/// Outstanding prepares do not stop the rollback of an enable, which had
/// not changed them (#416). Under role `enabled` the layout is damaged and
/// their files may name the history that a rollback would remove, so there
/// they do (`Busy`).
pub fn finishReplicationTransition(conn: *Conn, db: *sqlite.Database) Error!void {
    if (!available) unreachable;
    if (conn.role != .writer) return error.CommitSetNeedsRepair;
    const node = try store_routing.nodeOf(conn.db.?);
    const unfinished = node != null and (node.?.role == .enabling or node.?.role == .disabling);
    if (!((if (unfinished) conn.holdAloneOverPrepares() else conn.holdAlone()) catch |err| return mapError(err))) return error.Busy;
    defer conn.releaseAlone() catch {};
    if (try replicationLayout(conn, db) != .interrupted) return;
    rollBackReplication(conn, db) catch |err| {
        if (err == error.CantOpen) _ = unwritableTransitionDetail(conn, err);
        return err;
    };
}

/// Return the set to the disabled layout, in the reverse order of
/// `enableReplication`; the caller holds the set alone. Main is not written
/// (#402). Steps:
///
/// 1. Node state: role `disabling`.
/// 2. Remove the replication state file and `<main>-repl/` (the commit
///    point of a disable: the history is gone from here on).
/// 3. A TRUNCATE checkpoint of every member.
/// 4. Unprotect each store, then main (protect.zig: bytes 18/19 = 2, then
///    the hidden WAL back to `-wal`).
/// 5. Node state: role `disabled`, no current history, no adoption
///    pending. Main's history id is meaningful only under the `enabled`
///    role, so a stale one is inert; the overrides stay.
///
/// Every step is idempotent, so an open that finds a state a crash left
/// anywhere in an enable or a disable runs the whole sequence again.
fn rollBackReplication(conn: *Conn, db: *sqlite.Database) Error!void {
    const main_path = conn.paths[0];
    // The history ends here: this handle's source must not gate the
    // checkpoints below or copy into the archives being removed (#360).
    conn.replDrop();
    var node = (try store_routing.nodeOf(conn.db.?)) orelse try freshNode(conn);
    if (node.role != .disabling) {
        node.role = .disabling;
        try writeNode(conn, &node);
    }
    try stopAfter(db, .repl_disable_role);
    protect.removeStateDir(main_path, repl_state.dir_suffix, repl_state.file_name) catch |err| return mapProtectError(err);
    try stopAfter(db, .repl_disable_state);

    try checkpointAll(conn);
    try stopAfter(db, .repl_disable_checkpoints);

    for (1..cwal.max_members) |slot| {
        if (!conn.has(slot)) continue;
        try setProtection(conn, db, slot, false);
        try stopAfter(db, .repl_disable_unprotect_store);
    }
    try setProtection(conn, db, 0, false);
    try stopAfter(db, .repl_disable_unprotect_main);

    node.role = .disabled;
    node.current = null;
    node.base = null;
    node.history_adoption_pending = false;
    try writeNode(conn, &node);
}

/// Refuse to bind `path` if it is a file of a replication-enabled set (F9):
/// checked before anything is written, the owner file included. A store that
/// a dead bind left protected passes: `prepareStore` decides, with the store
/// claimed (`repairOrphan`).
pub fn refuseProtectedBind(conn: ?*Conn, path: []const u8) Error!void {
    if (!available) return;
    if (try isProtected(path)) {
        if (conn) |own| if (own.maybeOrphan(path) catch |err| return mapError(err)) return;
        filesystem.setDetail(error.BoundStoreInvalid, "{s} belongs to a replication-enabled set and cannot be bound into another set", .{path});
        return error.BoundStoreInvalid;
    }
}
