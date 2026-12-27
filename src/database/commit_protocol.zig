//! On-disk markers of the experimental cross-file commit protocol (CWAL).
//!
//! A set in CWAL mode carries three durable markers (notes/cwal-integration-260.md §7):
//! the `_zova_cwal_marker` table in every member, `_zova_meta` key
//! `commit_protocol = 'cwal-2'` in main, and SQLite's `application_id` header
//! field in main, which is readable before SQLite opens the file.
//!
//! cwal-2 (format 16, notes/cwal-2-design.md) indexes members by persistent
//! slot: main is slot 0, each bound store the `slot` of its
//! `_zova_bound_stores` row, and marker masks use slot bits. cwal-1 (1.6.0
//! `-Dexperimental-cwal` builds, format 15) used dense member positions and
//! is refused with `MigrationRequired`. Both keep the same `application_id`,
//! so stable 1.x builds refuse either before SQLite opens the file.
//!
//! Enabling sets `commit_protocol` before it creates any marker table, and
//! disabling drops every marker table before it clears the key. So a marker
//! table never exists without the key, at any crash point, and validation can
//! require the key. The key without marker tables is an interrupted transition
//! and stays valid.
//!
//! Builds without CWAL refuse a set whose `application_id`
//! holds the CWAL value with `UnsupportedZovaVersion`, without letting SQLite
//! checkpoint it, because a plain open would act as an outsider and could
//! checkpoint a torn commit. CWAL builds open it through the protocol.

const std = @import("std");
const sqlite = @import("../sqlite.zig");

const Error = @import("types.zig").Error;
const metadataValueAlloc = @import("metadata.zig").metadataValueAlloc;
const prepareSchemaSql = @import("metadata.zig").prepareSchemaSql;
const schemaSqlEqual = @import("metadata.zig").schemaSqlEqual;
const wasm_opfs = @import("paths.zig").wasm_opfs;
const replication_identity = @import("replication_identity.zig");

/// First storage format that knows the protocol.
pub const first_format_version: u32 = 15;

/// `_zova_meta` key in main that names the commit protocol.
pub const meta_key = "commit_protocol";
/// The protocol value this release writes and opens.
pub const cwal_value = "cwal-2";
/// The value of 1.6.0 `-Dexperimental-cwal` builds: dense member positions.
pub const cwal1_value = "cwal-1";
// Replication is node-local (#402, r3-decisions D-1): main declares
// `cwal-2` whether or not the set replicates. Unreleased format-16 builds
// wrote `cwal-2-repl`; it is retired and refused like any unknown value.

pub const marker_table = "_zova_cwal_marker";
/// Row 0 holds `(txn, mask)` in every member; row 1 holds main's writer epoch.
pub const marker_schema_sql = "create table _zova_cwal_marker(k integer primary key, txn integer not null, mask integer not null)";

/// Every member's prepared-transaction outcomes (#401): `(xid, outcome)`,
/// keyed by the coordinator's 128-bit id; 1 committed, 2 aborted. Created
/// with the marker table, and under the same rules.
pub const outcome_table = "_zova_cwal_outcome";
pub const outcome_schema_sql = "create table _zova_cwal_outcome(xid blob primary key, outcome integer not null) without rowid";

/// The CWAL tables every member carries, with their exact definitions.
pub const member_tables = [_]struct { name: []const u8, sql: []const u8 }{
    .{ .name = marker_table, .sql = marker_schema_sql },
    .{ .name = outcome_table, .sql = outcome_schema_sql },
};

/// SQLite `application_id` of a CWAL set's main file: ASCII "ZCW1".
pub const application_id: i32 = 0x5A435731;

const sqlite_header_magic = "SQLite format 3\x00";
const application_id_offset = 68;

/// Whether main's raw database header holds the CWAL `application_id`.
///
/// Reads the first 100 bytes without SQLite's pager, so it sees only
/// checkpointed content. A file shorter than a SQLite header, or one
/// without SQLite's magic, is not a CWAL set; SQLite reports what it is.
/// Another handle of this process may have the file open: the read keeps
/// its locks (`cwal_set.readDatabaseBytes`, #528).
pub fn rawFlagSet(path: [:0]const u8) Error!bool {
    if (wasm_opfs) return false;
    var header: [100]u8 = undefined;
    return switch (try @import("cwal_set.zig").readDatabaseBytes(path, &header, 0)) {
        .missing, .short => false,
        .full => headerHasFlag(&header),
    };
}

pub fn headerHasFlag(header: *const [100]u8) bool {
    if (!std.mem.eql(u8, header[0..sqlite_header_magic.len], sqlite_header_magic)) return false;
    return std.mem.readInt(i32, header[application_id_offset..][0..4], .big) == application_id;
}

/// Refuse a CWAL set before SQLite opens it.
pub fn refuseRawFlag(path: [:0]const u8) Error!void {
    if (try rawFlagSet(path)) return error.UnsupportedZovaVersion;
}

/// Refuse a CWAL set whose flag SQLite sees, including a flag that is still
/// only in the WAL. The connection is set not to checkpoint when it closes,
/// so refusing never copies WAL content into the database file.
pub fn refuseSqliteFlag(db: *sqlite.Database) Error!void {
    const value = readApplicationId(db) catch |err| switch (err) {
        error.SqliteError => return error.NotZovaDatabase,
        else => return err,
    };
    if (value != application_id) return;
    _ = sqlite.c.sqlite3_db_config(db.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    return error.UnsupportedZovaVersion;
}

/// Whether main's `application_id`, as SQLite sees it (including a value
/// still only in the WAL), is the CWAL flag.
pub fn sqliteFlagSet(db: *sqlite.Database) Error!bool {
    const value = readApplicationId(db) catch |err| switch (err) {
        error.SqliteError => return error.NotZovaDatabase,
        else => return err,
    };
    return value == application_id;
}

/// Remove what an enable that never committed its flag, or a disable that
/// committed it, left on a plain set: every member's marker and outcome
/// tables, then main's key (decision 9 keeps "no marker table without the
/// key"). `schemas` are the attached members, main first.
pub fn removeLeftovers(db: *sqlite.Database, schemas: []const [:0]const u8) Error!void {
    for (schemas) |schema| {
        for (member_tables) |table| {
            var buffer: [96]u8 = undefined;
            const sql = std.fmt.bufPrintSentinel(&buffer, "drop table if exists {s}.{s}", .{ schema, table.name }, 0) catch return error.Misuse;
            try db.exec(sql);
        }
    }
    try db.exec("delete from main._zova_meta where key = '" ++ meta_key ++ "'");
}

/// The browser package's import (#687): turn the CWAL copy at `path`, one
/// file that no connection has open, into a database without CWAL. Leaves
/// every other file as it is; the open that follows judges it. An import
/// that fails or stops here is removed, so this needs no crash safety.
///
/// A file of a replicating database, or one whose bind or unbind did not
/// finish, is not a finished copy: `UnsupportedZovaVersion`.
pub fn importCopy(path: [:0]const u8) Error!void {
    var db = try @import("filesystem.zig").openExisting(path, .read_write);
    defer db.deinit();
    // The browser has no shared memory. SQLite reads a file whose header
    // says WAL without it only under this mode, set before the first read.
    try db.exec("pragma locking_mode=exclusive");
    if (!(sqliteFlagSet(&db) catch return)) return;
    // Another protocol, `cwal-1` included: the open refuses it.
    const value = try metadataValueAlloc(std.heap.c_allocator, &db, meta_key) orelse return;
    defer std.heap.c_allocator.free(value);
    if (!std.mem.eql(u8, value, cwal_value)) return;
    const cwal_set = @import("cwal_set.zig");
    for ([_][]const u8{ replication_identity.meta_key, cwal_set.pending_bind_key, cwal_set.pending_unbind_key }) |key| {
        const left = try metadataValueAlloc(std.heap.c_allocator, &db, key) orelse continue;
        std.heap.c_allocator.free(left);
        @import("filesystem.zig").setDetail(error.UnsupportedZovaVersion, "the file is not a finished copy of a CWAL database (it has {s}); import a copy that `zova backup` made", .{key});
        return error.UnsupportedZovaVersion;
    }
    {
        var mode = try db.prepare("pragma main.journal_mode=delete");
        defer mode.deinit();
        if (try mode.step() != .row or !std.mem.eql(u8, mode.columnText(0), "delete")) return error.Busy;
    }
    try db.begin();
    errdefer db.rollback() catch {};
    try removeLeftovers(&db, &.{"main"});
    try db.exec("pragma main.application_id = 0");
    try db.commit();
}

fn readApplicationId(db: *sqlite.Database) Error!i64 {
    var stmt = try db.prepare("pragma main.application_id");
    defer stmt.deinit();
    if (try stmt.step() != .row) return error.NotZovaDatabase;
    return stmt.columnInt64(0);
}

/// Whether main's `_zova_meta` declares the CWAL protocol. Any other value is
/// a commit protocol this release does not know, such as a later protocol
/// version, so the file is refused as unsupported rather than as not Zova.
pub fn mainDeclaresProtocol(db: *sqlite.Database) Error!bool {
    const value = try metadataValueAlloc(std.heap.c_allocator, db, meta_key) orelse return false;
    defer std.heap.c_allocator.free(value);
    try requireCurrent(value);
    return true;
}

/// Accept `cwal_value`: a cwal-1 set needs migration (#297), any other
/// value is a protocol this release does not know.
pub fn requireCurrent(value: []const u8) Error!void {
    if (std.mem.eql(u8, value, cwal_value)) return;
    if (std.mem.eql(u8, value, cwal1_value)) return error.MigrationRequired;
    return error.UnsupportedZovaVersion;
}

/// Validate main's protocol key and the marker and outcome tables of
/// member `schema_name` (`main` or an attached store). Each table needs
/// main's key and its exact definition. For main, also its history id
/// (`replication_identity`) and a pending unbind's key (#594).
pub fn validateMember(db: *sqlite.Database, schema_name: []const u8) Error!void {
    const declared = try mainDeclaresProtocol(db);
    if (std.mem.eql(u8, schema_name, "main")) {
        try replication_identity.validate(db);
        try @import("cwal_set.zig").validatePendingUnbind(db);
    }
    for (member_tables) |table| {
        var stmt = try prepareSchemaSql(db, "select sql from {s}.sqlite_schema where name = ?1", .{schema_name});
        defer stmt.deinit();
        try stmt.bindTextBorrowed(1, table.name);
        switch (try stmt.step()) {
            .done => {},
            .row => {
                if (!declared) return error.NotZovaDatabase;
                if (!schemaSqlEqual(stmt.columnText(0), table.sql)) return error.NotZovaDatabase;
                if (try stmt.step() != .done) return error.NotZovaDatabase;
            },
        }
    }
}

/// Validate the marker and outcome tables of a store file opened alone.
/// Main is not visible, so only the definitions are checked; a store never
/// carries main's protocol or history keys.
pub fn validateStandaloneStore(db: *sqlite.Database) Error!void {
    for ([_][]const u8{ meta_key, replication_identity.meta_key }) |main_only_key| {
        if (try metadataValueAlloc(std.heap.c_allocator, db, main_only_key)) |value| {
            std.heap.c_allocator.free(value);
            return error.NotZovaDatabase;
        }
    }
    for (member_tables) |table| {
        var stmt = try db.prepare("select sql from main.sqlite_schema where name = ?1");
        defer stmt.deinit();
        try stmt.bindTextBorrowed(1, table.name);
        switch (try stmt.step()) {
            .done => {},
            .row => if (!schemaSqlEqual(stmt.columnText(0), table.sql)) return error.NotZovaDatabase,
        }
    }
}
