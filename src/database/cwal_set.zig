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

const bound_stores = @import("bound_stores.zig");
const commit_protocol = @import("commit_protocol.zig");
const max_bound_store_slot = @import("types.zig").max_bound_store_slot;
const metadataValueAlloc = @import("metadata.zig").metadataValueAlloc;
const tableExists = @import("metadata.zig").tableExists;
const setAttachedMetadataValue = @import("metadata.zig").setAttachedMetadataValue;
const Error = @import("types.zig").Error;
const OpenOptions = @import("types.zig").OpenOptions;
const mapSqliteResultCode = @import("metadata.zig").mapSqliteResultCode;
const paths = @import("paths.zig");

/// The targets CWAL is qualified on: Linux and macOS, x86_64 and aarch64.
/// Keep in step with `cwalQualified` in build.zig and with
/// scripts/update-generated-c.sh, which supply CWAL's modules.
const qualified = switch (builtin.os.tag) {
    .linux, .macos => switch (builtin.cpu.arch) {
        .x86_64, .aarch64 => true,
        else => false,
    },
    else => false,
};

/// CWAL is compiled in.
pub const available = qualified and !paths.wasm_opfs;

comptime {
    // The browser build keeps its own path. Windows builds without CWAL
    // until #304 qualifies it. No other target falls back to plain WAL: its
    // default crash guarantees would differ from every other build's.
    if (!qualified and !paths.wasm_opfs and builtin.os.tag != .windows) {
        @compileError(std.fmt.comptimePrint("CWAL is not qualified on {s}-{s}; it is qualified on Linux and macOS, x86_64 and aarch64", .{
            @tagName(builtin.cpu.arch), @tagName(builtin.os.tag),
        }));
    }
}

const cwal = if (available) @import("../cwal/cwal.zig") else struct {};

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

    fn deinit(self: *Members) void {
        for (self.paths[0..self.len], self.schemas[0..self.len]) |path, schema| {
            allocator.free(path);
            allocator.free(schema);
        }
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
};

/// Read main's member list before anything opens the set: main's
/// `_zova_bound_stores` rows, read through an `immutable=1` connection that
/// takes no lock and neither reads nor maps `-wal` and `-shm`. A CWAL set's
/// membership changes only while every member is fully checkpointed, so the
/// database file holds the current list; the open path still compares it
/// with the list SQLite sees once the set is open
/// (`validateAttachedBoundStore`).
///
/// A set that declares another commit protocol than cwal-2 is refused here,
/// before any sidecar is created or any file is touched: a cwal-1 set (a
/// 1.6.0 `-Dexperimental-cwal` build's) with `MigrationRequired`, an
/// unknown protocol with `UnsupportedZovaVersion`.
fn readMembers(main_path: [:0]const u8) Error!Members {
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
    try members.add(main_path, "main", 0);
    if (!try tableExists(&db, "_zova_bound_stores")) return members;
    var stmt = try db.prepare("select role, name, slot, path from _zova_bound_stores order by slot");
    defer stmt.deinit();
    while (try stmt.step() == .row) {
        const slot = stmt.columnInt64(2);
        if (slot < 1 or slot > max_bound_store_slot) return error.BoundStoreInvalid;
        const path = stmt.columnText(3);
        if (!paths.isZovaPath(path)) return error.NotZovaPath;
        try paths.ensurePathExists(path);
        var schema_buffer: [96]u8 = undefined;
        const schema = memberSchemaName(&schema_buffer, stmt.columnText(0), stmt.columnText(1)) orelse return error.BoundStoreInvalid;
        try members.add(path, schema, @intCast(slot));
    }
    return members;
}

/// A store's attached schema name (#309): its role (`object_store`,
/// `vector_store`, `graph_store`) for the `default` store, `<role>_<name>`
/// otherwise. Null if it does not fit `buffer`.
fn memberSchemaName(buffer: []u8, role: []const u8, name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "default")) return std.fmt.bufPrint(buffer, "{s}", .{role}) catch null;
    return std.fmt.bufPrint(buffer, "{s}_{s}", .{ role, name }) catch null;
}

pub fn openImmutable(path: [:0]const u8) Error!sqlite.Database {
    var resolved_buffer: [std.c.PATH_MAX]u8 = undefined;
    const resolved = std.c.realpath(path.ptr, &resolved_buffer) orelse return error.CantOpen;
    var uri: std.ArrayList(u8) = .empty;
    defer uri.deinit(allocator);
    try uri.appendSlice(allocator, "file:");
    for (std.mem.span(resolved)) |byte| switch (byte) {
        '%', '?', '#' => try uri.print(allocator, "%{X:0>2}", .{byte}),
        else => try uri.append(allocator, byte),
    };
    try uri.appendSlice(allocator, "?immutable=1");
    try uri.append(allocator, 0);

    var raw: ?*sqlite.c.sqlite3 = null;
    const rc = sqlite.c.sqlite3_open_v2(uri.items.ptr, &raw, sqlite.c.SQLITE_OPEN_READONLY | sqlite.c.SQLITE_OPEN_URI, null);
    if (rc != sqlite.c.SQLITE_OK) {
        if (raw) |handle| _ = sqlite.c.sqlite3_close(handle);
        return mapSqliteResultCode(rc);
    }
    return .{ .handle = raw.? };
}

var registered = std.atomic.Value(u8).init(0);

/// Register the `cwal` VFS once per process.
fn ensureRegistered() void {
    if (registered.load(.acquire) == 2) return;
    if (registered.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
        cwal.register();
        registered.store(2, .release);
        return;
    }
    while (registered.load(.acquire) != 2) std.atomic.spinLoopHint();
}

fn mapError(err: anyerror) Error {
    return switch (err) {
        error.Sqlite => error.SqliteError,
        error.Io => error.CantOpen,
        error.Broken => error.CommitSetBroken,
        error.ProtocolViolation => error.CommitSetNeedsRepair,
        error.MemberOwned => error.MemberOwned,
        error.WriterBusy => error.Busy,
        else => error.SqliteError,
    };
}

/// Open the CWAL set whose main file is `path`: member ownership, the open
/// gate, recovery, then SQLite, with the bound stores attached under their
/// usual schema names. A read-write open is the set's one writer (a second
/// one gets `Busy`); a read-only open is a reader.
pub fn open(path: [:0]const u8, options: OpenOptions) Error!*Conn {
    if (!available) return error.UnsupportedZovaVersion;
    ensureRegistered();
    var members = try readMembers(path);
    defer members.deinit();
    var member_paths: [max_set_members][]const u8 = undefined;
    var member_schemas: [max_set_members][:0]const u8 = undefined;
    for (0..members.len) |index| {
        member_paths[index] = members.paths[index];
        member_schemas[index] = members.schemas[index];
    }
    var cwal_options: cwal.Options = .{
        .mode = .cwal,
        .role = if (options.read_only) .reader else .writer,
        .schemas = member_schemas[0..members.len],
        .slots = members.slots[0..members.len],
        .require_markers = true,
        // SQLite's default, as on a plain set.
        .autocheckpoint = 1000,
    };
    if (options.busy_timeout_ms != 0) cwal_options.busy_timeout_ms = std.math.cast(c_int, options.busy_timeout_ms) orelse std.math.maxInt(c_int);
    const conn = cwal.Conn.open(member_paths[0..members.len], cwal_options) catch |err| return mapError(err);
    errdefer conn.close();
    const coordinator = try allocator.create(sqlite.Coordinator);
    coordinator.* = .{
        .context = conn,
        .begin = begin,
        .prepare_commit = prepareCommit,
        .end_commit = endCommit,
        .commit_refused = commitRefused,
        .set_authorizer = setAuthorizer,
        .savepoint = savepoint,
        .begin_statement_read = beginStatementRead,
        .begin_statement_write = beginStatementWrite,
        .end_statement_read = endStatementRead,
    };
    var db = connection(conn);
    db.setCoordinator(coordinator, destroyCoordinator) catch |err| {
        allocator.destroy(coordinator);
        return err;
    };
    return conn;
}

// The transaction layer of a CWAL handle (notes/cwal-integration-260.md §4,
// §5), installed on its connection: `sqlite.Database` routes `begin`,
// `beginImmediate`, `commit`, `savepoint`, `releaseSavepoint`,
// `setAuthorizer` and the start and end of every query here.

fn connFrom(context: *anyopaque) *Conn {
    return @ptrCast(@alignCast(context));
}

/// A failed CWAL step: the SQLite error it stopped on, when there is one.
fn stepError(conn: *Conn, err: anyerror) sqlite.Error {
    return switch (err) {
        error.Sqlite => @errorCast(mapSqliteResultCode(sqlite.c.sqlite3_extended_errcode(conn.db))),
        error.Broken => error.CommitSetBroken,
        error.Io => error.CantOpen,
        else => error.SqliteError,
    };
}

/// The writer is the set's only writer, so taking the write lock up front
/// gains nothing, and `BEGIN IMMEDIATE` would write-lock every member: each
/// commit would count as cross-file and write markers everywhere. Its
/// transactions start deferred and lock only the members they write. A
/// reader's transaction reads every member at one point between commits.
fn begin(context: *anyopaque, immediate: bool, footprint: ?sqlite.Footprint) sqlite.Error!void {
    const conn = connFrom(context);
    var db = connection(conn);
    if (conn.role == .writer) {
        // SQLite loads every unloaded schema at the next prepare, reading
        // each member, as after a rollback of a schema change. Load them
        // before a declared transaction, so it reads its footprint only.
        if (footprint != null) try loadSchemas(&db);
        try db.exec("begin");
        conn.declare(if (footprint) |f| .{ .read = f.read, .write = f.write } else null);
        return;
    }
    if (immediate) return error.ReadOnly;
    // A query still holds the read it started in autocommit mode: that
    // read becomes the caller's transaction.
    if (adoptStatementRead(conn)) return;
    conn.beginRead(0) catch |err| return stepError(conn, err);
}

/// A savepoint that starts a reader's transaction opens the same
/// consistent read as `begin`, with the savepoint as its first statement.
fn savepoint(context: *anyopaque, sql: [:0]const u8) sqlite.Error!void {
    const conn = connFrom(context);
    var db = connection(conn);
    if (conn.role == .writer or sqlite.c.sqlite3_get_autocommit(conn.db) == 0) {
        // Inside a query's own read, releasing this savepoint would not end
        // the transaction, and that query's end would release it early.
        if (conn.role == .reader and conn.statement_read != null) return error.Misuse;
        const starts = conn.role == .writer and sqlite.c.sqlite3_get_autocommit(conn.db) != 0;
        try db.exec(sql);
        // A transaction a savepoint starts declares no footprint.
        if (starts) conn.declare(null);
        return;
    }
    conn.statement_read = null;
    conn.beginReadAs(0, sql) catch |err| return stepError(conn, err);
}

/// On a reader, before the first step of a query in autocommit mode: SQLite
/// would start each member's read as the query reaches it, so a commit can
/// land between them. Read every member at one point instead, in a
/// transaction that ends with the query.
fn beginStatementRead(context: *anyopaque, statement: *sqlite.c.sqlite3_stmt) sqlite.Error!void {
    const conn = connFrom(context);
    if (conn.role == .writer) return;
    conn.beginRead(0) catch |err| return stepError(conn, err);
    conn.statement_read = statement;
}

/// On the writer, before a statement that may start a transaction or write
/// in autocommit mode (`BEGIN`, a savepoint, an autocommit write): the
/// automatic checkpoint SQLite would run after commits (`autoCheckpoint`).
fn beginStatementWrite(context: *anyopaque) void {
    const conn = connFrom(context);
    if (conn.role == .writer) conn.autoCheckpoint();
}

fn endStatementRead(context: *anyopaque, statement: *sqlite.c.sqlite3_stmt) void {
    const conn = connFrom(context);
    conn.endStatement();
    if (conn.statement_read != @as(?*anyopaque, statement)) return;
    conn.statement_read = null;
    // The transaction only read: a failed commit loses nothing.
    if (sqlite.c.sqlite3_get_autocommit(conn.db) == 0) conn.exec("commit") catch conn.rollbackOpen();
}

/// Hand a query's open read to the caller. False when there is none (a
/// recorded owner whose transaction already ended is cleared).
fn adoptStatementRead(conn: *Conn) bool {
    if (conn.statement_read == null) return false;
    conn.statement_read = null;
    return sqlite.c.sqlite3_get_autocommit(conn.db) == 0;
}

fn prepareCommit(context: *anyopaque) sqlite.Error!void {
    const conn = connFrom(context);
    if (conn.role != .writer) {
        // The open transaction is a query's own read, not the caller's: as
        // without CWAL, there is no transaction to commit.
        if (conn.statement_read != null and sqlite.c.sqlite3_get_autocommit(conn.db) == 0) return error.SqliteError;
        return;
    }
    conn.writeMarkers() catch |err| return stepError(conn, err);
    checkFootprint(conn);
}

/// Load every schema SQLite has not loaded: naming any table does, and the
/// temp schema is no member. When all are loaded, the prepare reads nothing.
fn loadSchemas(db: *sqlite.Database) sqlite.Error!void {
    var statement = try db.prepare("select 1 from temp.sqlite_schema limit 0");
    statement.deinit();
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
    connFrom(context).endCommit();
}

/// A cross-file commit that did not come through `prepareCommit` (SQL text
/// `COMMIT`, `END` or `RELEASE`, or a statement that autocommits writes to
/// two members) carries no markers: `Misuse`, use Zova's transaction API.
fn commitRefused(context: *anyopaque) sqlite.Error {
    const conn = connFrom(context);
    defer conn.violation = false;
    if (conn.role != .writer) return error.ReadOnly;
    if (conn.isBroken()) return error.CommitSetBroken;
    if (conn.violation) return error.Misuse;
    return error.Constraint;
}

fn setAuthorizer(context: *anyopaque, callback: ?sqlite.Authorizer, user: ?*anyopaque) void {
    connFrom(context).setInnerAuthorizer(callback, user);
}

fn destroyCoordinator(value: ?*anyopaque) callconv(.c) void {
    allocator.destroy(@as(*sqlite.Coordinator, @ptrCast(@alignCast(value.?))));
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
    conn.close();
    if (cleanup) |run| run(state);
    db.extension_sql_state = null;
    db.extension_sql_cleanup = null;
}

pub fn isWriter(conn: *Conn) bool {
    if (!available) unreachable;
    return conn.role == .writer;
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

pub fn endVacuum(conn: *Conn) void {
    if (!available) unreachable;
    conn.endVacuum();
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
    /// A handle, this one or another, holds the writer role.
    writer_present: bool,
    /// A writer's publication window is open: the shared seqlock is odd.
    window_open: bool,
    /// A writer rolled back after a member published; the set opens again
    /// only after every handle closes.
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
        var sql_buffer: [128]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&sql_buffer, "select txn, mask from {s}._zova_cwal_marker where k = 0", .{schema}, 0) catch unreachable;
        var stmt = try db.prepare(sql);
        defer stmt.deinit();
        if (try stmt.step() != .row) return error.CommitSetNeedsRepair;
        member.* = .{ .schema = schema, .slot = @intCast(slot), .marker_txn = stmt.columnInt64(0), .marker_mask = stmt.columnInt64(1) };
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
    disable_checkpoints,
    disable_flag_commit,
    disable_flag_checkpoint,
    disable_markers,
};

/// Test builds only: stop the next transition after this step.
pub var test_stop: ?Step = null;

fn stopAfter(db: *sqlite.Database, step: Step) Error!void {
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
/// 2. `commit_protocol` in main, then each member's marker table, each its
///    own synchronous commit: a marker table never exists without the key.
/// 3. A full TRUNCATE checkpoint of every member.
/// 4. `application_id` in main (one commit), then a TRUNCATE checkpoint of
///    main, so the raw header shows the flag. This is the commit point.
///
/// A crash before step 4's checkpoint leaves a plain set; one between its
/// commit and checkpoint is finished by the next open (`finishEnable`).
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
        errdefer db.exec("rollback") catch {};
        try setAttachedMetadataValue(db, "main", commit_protocol.meta_key, commit_protocol.cwal_value);
        try db.exec("commit");
    }
    try stopAfter(db, .enable_key);

    for (schemas) |schema| {
        try db.exec("begin immediate");
        errdefer db.exec("rollback") catch {};
        try execPrint(db, "create table if not exists {s}._zova_cwal_marker(k integer primary key, txn integer not null, mask integer not null)", .{schema});
        try execPrint(db, "insert or ignore into {s}._zova_cwal_marker values (0, 0, 0)", .{schema});
        if (std.mem.eql(u8, schema, "main")) try db.exec("insert or ignore into main._zova_cwal_marker values (1, 0, 0)");
        try db.exec("commit");
    }
    try stopAfter(db, .enable_markers);

    for (schemas) |schema| try checkpointTruncate(db, schema);
    try stopAfter(db, .enable_checkpoints);

    try execPrint(db, "pragma main.application_id = {d}", .{commit_protocol.application_id});
    try stopAfter(db, .enable_flag_commit);
    try checkpointTruncate(db, "main");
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

/// Disable CWAL through the set's writer handle while no other handle has
/// the set open. The caller then opens the set again; it takes the plain
/// path. Steps (§7, decision 9):
///
/// 1. Hold `-alive` exclusively (`Busy` while another handle is open), and
///    run a full TRUNCATE checkpoint of every member. The writer handle
///    holds the writer lock, so no other handle can leave a torn commit.
/// 2. Clear `application_id` (one commit), then checkpoint main: the raw
///    flag is clear. This is the commit point.
/// 3. Drop every marker table, then clear `commit_protocol`.
///
/// A crash before step 2's checkpoint leaves a CWAL set; the next writer
/// open that finds the SQLite flag clear finishes the disable.
pub fn disable(conn: *Conn, db: *sqlite.Database) Error!void {
    if (!available) return error.UnsupportedZovaVersion;
    if (conn.role != .writer) return error.ReadOnly;
    if (!(conn.holdAlone() catch |err| return mapError(err))) return error.Busy;
    defer conn.releaseAlone() catch {};
    if (try commit_protocol.sqliteFlagSet(db)) {
        // Plain WAL keeps the epoch in main's binding rows; CWAL kept it in
        // each store only (#310). A disable that stops later repeats this.
        try db.begin();
        errdefer db.rollback() catch {};
        try bound_stores.mirrorStoreEpochs(db);
        try db.commit();
    }
    var schema_buffer: [max_set_members][:0]const u8 = undefined;
    var count: usize = 0;
    for (0..cwal.max_members) |slot| {
        if (!conn.has(slot)) continue;
        schema_buffer[count] = conn.schemas[slot];
        count += 1;
    }
    const schemas = schema_buffer[0..count];
    for (schemas) |schema| try checkpointTruncate(db, schema);
    try stopAfter(db, .disable_checkpoints);

    if (try commit_protocol.sqliteFlagSet(db)) try db.exec("pragma main.application_id = 0");
    try stopAfter(db, .disable_flag_commit);
    try checkpointTruncate(db, "main");
    try stopAfter(db, .disable_flag_checkpoint);

    for (schemas) |schema| {
        var buffer: [128]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&buffer, "drop table if exists {s}._zova_cwal_marker", .{schema}, 0) catch return error.Misuse;
        conn.execInternal(sql) catch |err| return mapError(err);
    }
    try stopAfter(db, .disable_markers);
    try db.exec("delete from main._zova_meta where key = 'commit_protocol'");
}
