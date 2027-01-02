//! Storage-format migration steps and copy-forward member planning.

const std = @import("std");
const kv_impl = @import("../kv.zig");
const object_impl = @import("../object.zig");
const sqlite = @import("../sqlite.zig");

const DatabaseFormatInfo = @import("types.zig").DatabaseFormatInfo;
const FormatCompatibility = @import("types.zig").FormatCompatibility;
const Registry = @import("types.zig").ExtensionRegistry;
const ensureDestinationZovaPathAvailable = @import("paths.zig").ensureDestinationZovaPathAvailable;
const ensureSourcePathExists = @import("paths.zig").ensureSourcePathExists;
const extension_impl = @import("../extension.zig");
const Error = @import("types.zig").Error;
const MigrationStep = @import("types.zig").MigrationStep;
const backupMainDatabaseReporting = @import("backup.zig").backupMainDatabaseReporting;
const commit_protocol = @import("commit_protocol.zig");
const copy_files = @import("copy_files.zig");
const wal_mode = @import("wal.zig");
const cwal_set = @import("cwal_set.zig");
const bound_stores = @import("bound_stores.zig");
const ProgressCallback = @import("types.zig").ProgressCallback;
const ProgressMember = @import("types.zig").ProgressMember;
const bound_graph_store_role = @import("types.zig").bound_graph_store_role;
const bound_object_store_role = @import("types.zig").bound_object_store_role;
const bound_stores_schema_sql = @import("types.zig").bound_stores_schema_sql;
const bound_stores_table = @import("types.zig").bound_stores_table;
const bound_vector_store_role = @import("types.zig").bound_vector_store_role;
const defaultIo = @import("paths.zig").defaultIo;
const ensurePathExists = @import("paths.zig").ensurePathExists;
const expectMetadataValue = @import("metadata.zig").expectMetadataValue;
const format_version = @import("types.zig").format_version;
const isZovaPath = @import("paths.zig").isZovaPath;
const magic_value = @import("types.zig").magic_value;
const metadataValueAlloc = @import("metadata.zig").metadataValueAlloc;
const setAttachedMetadataValue = @import("metadata.zig").setAttachedMetadataValue;
const readMetDamage = @import("metadata.zig").readMetDamage;
const epoch_limit = @import("bound_stores.zig").epoch_limit;
const parseFormatVersion = @import("format.zig").parseFormatVersion;
const classifyFormatVersion = @import("format.zig").classifyFormatVersion;
const readFormatClassification = @import("format.zig").readFormatClassification;
const schemaSqlEqual = @import("metadata.zig").schemaSqlEqual;
const tableExists = @import("metadata.zig").tableExists;
const validateExtensionSchema = @import("validation.zig").validateExtensionSchema;
const validateGraphSchema = @import("validation.zig").validateGraphSchema;
const validateGraphStoreDatabaseExpected = @import("validation.zig").validateGraphStoreDatabaseExpected;
const validateKvSchema = @import("validation.zig").validateKvSchema;
const validateObjectSchemaExpected = @import("validation.zig").validateObjectSchemaExpected;
const validateObjectStoreDatabaseExpected = @import("validation.zig").validateObjectStoreDatabaseExpected;
const validateOptionalBoundStoreSchemaExpected = @import("validation.zig").validateOptionalBoundStoreSchemaExpected;
const validateVectorSchema = @import("validation.zig").validateVectorSchema;
const validateVectorStoreDatabaseExpected = @import("validation.zig").validateVectorStoreDatabaseExpected;

/// Probe one database's storage format without mutation.
///
/// The probe opens the file with a raw read-only SQLite connection, reads only
/// the historical identity metadata required for classification, and never
/// attaches bound stores, repairs schemas, or writes. Recognized but
/// incompatible databases probe successfully; malformed or non-Zova inputs are
/// rejected exactly as `Database.open` rejects them.
pub fn probeDatabaseFormat(path: [:0]const u8) Error!DatabaseFormatInfo {
    if (!isZovaPath(path)) return error.NotZovaPath;
    try ensurePathExists(path);

    var raw = openForReading(path) catch |err| switch (err) {
        error.SqliteError => return error.NotZovaDatabase,
        else => return err,
    };
    defer raw.deinit();

    try expectMetadataValue(&raw, "magic", magic_value, .magic);
    var info = try readFormatClassification(&raw);
    // A native open refuses a database of this format without CWAL, too
    // (#687). A store file never carries the flag, which is main's.
    if (cwal_set.available and info.compatibility == .current and !try commit_protocol.sqliteFlagSet(&raw)) {
        const role = try metadataValueAlloc(std.heap.c_allocator, &raw, "store_role");
        if (role) |text| std.heap.c_allocator.free(text) else info.compatibility = .migratable;
    }
    return info;
}

/// The message for `MigrationRequired` from an open (#293).
pub const migration_required_message = "this database was created by Zova 1.x; run `zova migrate`";

/// `MigrationRequired`, with its message, for a database of the current
/// format without CWAL (#687): a plain-WAL database of 2.0.0-alpha.1, or a
/// file the browser package exported.
pub fn refuseWithoutCwal() Error {
    @import("filesystem.zig").setDetail(error.MigrationRequired, "this database does not use the cross-file commit protocol; run `zova migrate <source> <destination>`", .{});
    return error.MigrationRequired;
}

/// Whether the flag in main's header is out of date: 2.0.0-alpha.1 cleared
/// it for a switch to plain WAL, and a crash stopped the switch before the
/// checkpoint. Such a set is one without CWAL. Only a main with a WAL needs
/// the look, which reads it through SQLite. Not for a cwal-1 set, whose
/// files are read without a trace.
pub fn leftCwal(path: [:0]const u8) Error!bool {
    if (requireEmptyWal(path)) |_| return false else |err| if (err != error.NoMigrationPath) return err;
    const value = try commitProtocolValue(path, .immutable);
    if (value) |text| {
        defer std.heap.c_allocator.free(text);
        if (std.mem.eql(u8, text, commit_protocol.cwal1_value)) return false;
    }
    var raw = try cwal_set.openReadOnly(path);
    defer raw.deinit();
    return !try commit_protocol.sqliteFlagSet(&raw);
}

/// What a raw probe reads of a database's commit protocol (#293).
pub const CommitProtocolProbe = enum {
    /// Format 16 with `commit_protocol = 'cwal-2'`, replication-enabled or
    /// not (replication is node-local, #402).
    cwal2,
    /// A Zova 1.6.0 experimental CWAL set.
    cwal1,
    /// Format 16 without CWAL.
    plain_wal,
    /// Any other 1.x database.
    legacy,
    /// A protocol or format this build cannot use.
    unsupported,

    pub fn label(self: CommitProtocolProbe) []const u8 {
        return switch (self) {
            .cwal2 => "cwal-2",
            .cwal1 => "cwal-1 (migrate required)",
            .plain_wal => "plain WAL (migrate required)",
            .legacy => "1.x (migrate required)",
            .unsupported => "unsupported",
        };
    }
};

/// Classify `path`'s commit protocol with raw read-only connections, without
/// the checks or recovery of an open, so a database that open refuses still
/// reports what it is. A CWAL set is read immutable through CWAL; a build
/// without CWAL reports it unsupported.
pub fn classifyCommitProtocol(path: [:0]const u8) Error!CommitProtocolProbe {
    const info = try probeDatabaseFormat(path);
    if (info.compatibility != .current and info.compatibility != .migratable) return .unsupported;
    const flagged = try commit_protocol.rawFlagSet(path);
    const value = commitProtocolValue(path, if (flagged) .immutable else .read_only) catch |err| switch (err) {
        error.UnsupportedZovaVersion => return .unsupported,
        else => return err,
    };
    defer if (value) |bytes| std.heap.c_allocator.free(bytes);
    if (info.format_version != parseFormatVersion(format_version).?) {
        const cwal1 = if (value) |bytes| std.mem.eql(u8, bytes, commit_protocol.cwal1_value) else false;
        return if (cwal1) .cwal1 else .legacy;
    }
    const bytes = value orelse return .plain_wal;
    // The probe found no flag, but a stopped switch can leave the key.
    if (std.mem.eql(u8, bytes, commit_protocol.cwal_value)) return if (info.compatibility == .current) .cwal2 else .plain_wal;
    return .unsupported;
}

pub const migration_steps = [_]MigrationStep{
    .{ .from_version = 9, .to_version = 10, .apply = migrateFormat9To10 },
    .{ .from_version = 10, .to_version = 11, .apply = migrateFormat10To11, .rebuilds = &.{
        .{ .table = object_impl.objects_table, .sql = object_impl.objects_schema_sql },
        .{ .table = object_impl.chunks_table, .sql = object_impl.format13_chunks_schema_sql },
        .{ .table = object_impl.object_chunks_table, .sql = object_impl.object_chunks_schema_sql },
    } },
    .{ .from_version = 11, .to_version = 12, .apply = migrateFormat11To12 },
    .{ .from_version = 12, .to_version = 13, .apply = migrateFormat12To13 },
    .{ .from_version = 13, .to_version = 14, .apply = migrateFormat13To14, .alters = &.{.{ .table = object_impl.chunks_table, .sql = object_impl.chunks_schema_sql }} },
    .{ .from_version = 14, .to_version = 15, .apply = migrateFormat14To15 },
    .{ .from_version = 15, .to_version = 16, .apply = migrateFormat15To16, .rebuilds = &.{.{ .table = bound_stores_table, .sql = bound_stores_schema_sql }} },
};

fn migrateFormat15To16(db: *sqlite.Database) Error!void {
    // Format 16 rebuilds the binding table: named stores, a persistent CWAL
    // slot per store and one `epoch` column. A format-15 row is always the
    // `default` store of its role. Slots follow StoreKind order over the
    // roles present; `epoch` takes the row's own kind column, which format
    // 15 keeps equal to the store's `<kind>_epoch` (migration preflight
    // checks it). Store files are not touched.
    //
    // A 1.6.0 `-Dexperimental-cwal` set (cwal-1) also leaves its protocol in
    // every member: a marker table, and in main the `commit_protocol` key and
    // the application_id. Format 16 knows only cwal-2, so they are removed;
    // a CWAL migration output enables cwal-2 afresh.
    try stripCwal1(db);
    if (!try tableExists(db, bound_stores_table)) return;
    try db.exec("alter table _zova_bound_stores rename to _zova_bound_stores_format15");
    try db.exec(bound_stores_schema_sql);
    try db.exec(
        \\insert into _zova_bound_stores (role, name, slot, path, store_id, bound_set_id, epoch, created_at_unix)
        \\select role, 'default', row_number() over (order by kind_order), path, store_id, bound_set_id, epoch, created_at_unix
        \\from (
        \\  select *,
        \\    case role when 'object_store' then 1 when 'vector_store' then 2 when 'graph_store' then 3 end as kind_order,
        \\    case role when 'object_store' then object_epoch when 'vector_store' then vector_epoch when 'graph_store' then graph_epoch end as epoch
        \\  from _zova_bound_stores_format15
        \\);
        \\drop table _zova_bound_stores_format15;
    );
}

fn stripCwal1(db: *sqlite.Database) Error!void {
    const value = try metadataValueAlloc(std.heap.c_allocator, db, commit_protocol.meta_key);
    defer if (value) |text| std.heap.c_allocator.free(text);
    if (value) |text| if (!std.mem.eql(u8, text, commit_protocol.cwal1_value)) return error.UnsupportedZovaVersion;
    try db.exec("drop table if exists main." ++ commit_protocol.marker_table);
    if (value == null) return;
    try db.exec("delete from main._zova_meta where key = '" ++ commit_protocol.meta_key ++ "'");
    try db.exec("pragma main.application_id = 0");
}

fn migrateFormat14To15(db: *sqlite.Database) Error!void {
    // Format 15 only adds the optional CWAL markers
    // (`database/commit_protocol.zig`); a migrated set starts without them.
    _ = db;
}

/// `_zova_chunks` text exactly as SQLite stores it for a newly created table:
/// SQLite rewrites the leading keywords to `CREATE TABLE`. `VACUUM` (and so
/// `compactTo`) only replays schema rows that start with uppercase `CRE`.
pub const migrated_chunks_schema_sql = blk: {
    const keyword = "create table";
    if (!std.mem.startsWith(u8, object_impl.chunks_schema_sql, keyword)) @compileError("chunks_schema_sql must start with create table");
    break :blk "CREATE TABLE" ++ object_impl.chunks_schema_sql[keyword.len..];
};

fn migrateFormat13To14(db: *sqlite.Database) Error!void {
    // Existing chunks stay raw (`encoding = 0`), so no chunk data is
    // rewritten. The step appends the column, then relaxes the `data` length
    // check in place with SQLite's documented `writable_schema` procedure
    // for CHECK changes that every existing row already satisfies. The
    // stored text becomes exactly what a new table stores, and the schema
    // version bump makes every connection reparse it.
    if (!try tableExists(db, object_impl.chunks_table)) return;
    try db.exec("alter table _zova_chunks add column encoding integer not null default 0");

    var schema_version: i64 = undefined;
    {
        var read = try db.prepare("pragma schema_version");
        defer read.deinit();
        if (try read.step() != .row) return error.SqliteError;
        schema_version = read.columnInt64(0);
    }

    try db.exec("pragma writable_schema = on");
    defer db.exec("pragma writable_schema = off") catch {};
    {
        var update = try db.prepare("update sqlite_schema set sql = ?1 where type = 'table' and name = '_zova_chunks'");
        defer update.deinit();
        try update.bindTextBorrowed(1, migrated_chunks_schema_sql);
        try update.expectDone();
        if (db.changes() != 1) return error.NotZovaDatabase;
    }
    var buffer: [64]u8 = undefined;
    const bump = std.fmt.bufPrintSentinel(&buffer, "pragma schema_version = {d}", .{schema_version + 1}, 0) catch unreachable;
    try db.exec(bump);
}

fn migrateFormat12To13(db: *sqlite.Database) Error!void {
    // Every Zova file role carries the object tables. The step only adds the
    // chunk-reference index; the file keeps its `auto_vacuum` mode, and
    // `compactTo` is the conversion path to incremental mode.
    if (try tableExists(db, object_impl.object_chunks_table)) try db.exec(object_impl.object_chunks_chunk_hash_index_sql);
}

fn migrateFormat11To12(db: *sqlite.Database) Error!void {
    // Object/graph stores have no vector source. Main and vector-store files
    // initialize history in the very same file as their authoritative vectors.
    if (try tableExists(db, "_zova_vector_collections")) try @import("../vector_maintenance.zig").initialize(db);
}

pub fn findMigrationStep(from_version: u32, to_version: u32) ?*const MigrationStep {
    for (&migration_steps) |*step| {
        if (step.from_version == from_version and step.to_version == to_version) return step;
    }
    return null;
}

fn migrateFormat9To10(db: *sqlite.Database) Error!void {
    // Format 10 introduces the private key-value schema. Extension-owned
    // tables are left unchanged; normal open-time extension compatibility
    // validation applies after migration.
    try db.exec(kv_impl.kv_schema_sql);
    try validateKvSchema(db);
}

fn migrateFormat10To11(db: *sqlite.Database) Error!void {
    // Rename the format-10 tables out of the way first, then create the final
    // format-11 tables from their canonical schema declarations. This keeps
    // sqlite_master text identical to a newly-created format-11 database and
    // lets the whole rebuild roll back atomically with the migration step.
    try db.exec(
        \\alter table _zova_object_chunks rename to _zova_object_chunks_format10;
        \\alter table _zova_objects rename to _zova_objects_format10;
        \\alter table _zova_chunks rename to _zova_chunks_format10;
    );

    try db.exec(object_impl.objects_schema_sql);
    try db.exec(object_impl.format13_chunks_schema_sql);
    try db.exec(object_impl.object_chunks_schema_sql);

    try db.exec(
        \\insert into _zova_objects(object_id,size_bytes,chunk_count,chunker)
        \\select object_id,size_bytes,chunk_count,chunker from _zova_objects_format10;
        \\insert into _zova_chunks(chunk_hash,size_bytes,data)
        \\select chunk_hash,size_bytes,data from _zova_chunks_format10;
        \\insert into _zova_object_chunks(object_id,chunk_index,chunk_hash,offset,size_bytes)
        \\select object_id,chunk_index,chunk_hash,offset,size_bytes from _zova_object_chunks_format10;
        \\drop table _zova_object_chunks_format10;
        \\drop table _zova_objects_format10;
        \\drop table _zova_chunks_format10;
    );

    try @import("validation.zig").validateObjectSchemaExpected(db, "11");
}

/// Role-aware validation of one Zova file at an exact expected storage
/// format, structurally equivalent to the existing open-time and attach-time
/// validators while intentionally omitting only requirements introduced by
/// later formats (currently the format-10 private key-value schema that
/// migration itself adds).
///
/// Used by migration preflight so a forged or malformed file — wrong or
/// missing magic, missing metadata, malformed required tables, a store role
/// without its identity or schema, or a main with a malformed bound-store
/// table — can never be transformed. Object and KV validation is selected by
/// the exact source format so every adjacent step validates the schema that
/// actually existed at that version.
pub fn validateMigrationSourceSchema(db: *sqlite.Database, expected_format: []const u8) Error!void {
    if (try metadataValueAlloc(std.heap.c_allocator, db, "store_role")) |role| {
        defer std.heap.c_allocator.free(role);

        if (std.mem.eql(u8, role, bound_object_store_role)) {
            return validateObjectStoreDatabaseExpected(db, expected_format);
        }
        if (std.mem.eql(u8, role, bound_vector_store_role)) {
            return validateVectorStoreDatabaseExpected(db, expected_format);
        }
        if (std.mem.eql(u8, role, bound_graph_store_role)) {
            return validateGraphStoreDatabaseExpected(db, expected_format);
        }
        return error.NotZovaDatabase;
    }

    const expected_version = parseFormatVersion(expected_format) orelse return error.NotZovaDatabase;

    // Main database: every private schema plus the optional bound-store
    // table, with version-specific object and KV requirements.
    try expectMetadataValue(db, "magic", magic_value, .magic);
    try expectMetadataValue(db, "format_version", expected_format, .format_version);
    try validateExtensionSchema(db);
    try validateObjectSchemaExpected(db, expected_format);
    try @import("validation.zig").validateVectorSchemaExpected(db, expected_format);
    try validateGraphSchema(db);
    if (expected_version >= 10) try validateKvSchema(db);
    try validateOptionalBoundStoreSchemaExpected(db, expected_version);
}

/// Apply the single registered adjacent migration step for this database's
/// storage format and return the new version.
///
/// The exact expected source identity, version, role, and schema are validated
/// after `BEGIN IMMEDIATE` so validation and mutation share one stable
/// transaction. Schema work happens first, `_zova_meta.format_version` is
/// updated as the final statement, and every failure path rolls back
/// completely so the version never advances on SQL, allocation, constraint,
/// or validation failure.
pub fn runMigrationStep(db: *sqlite.Database) Error!u32 {
    const info = try readFormatClassification(db);

    const current = parseFormatVersion(format_version) orelse unreachable;
    const target = std.math.add(u32, info.format_version, 1) catch return error.NoMigrationPath;
    if (target > current or info.compatibility != .migratable) return error.NoMigrationPath;

    const step = findMigrationStep(info.format_version, target) orelse return error.NoMigrationPath;

    var format_buffer: [16]u8 = undefined;
    const expected_format = versionText(&format_buffer, info.format_version);

    const names = try AppNames.keep(db);
    defer names.release();
    try db.beginImmediate();
    errdefer db.rollback() catch {};

    try validateMigrationSourceSchema(db, expected_format);

    var on_tables = try AppSchema.read(db, step.rebuilds);
    defer on_tables.deinit();
    try step.apply(db);
    try on_tables.create(db);

    var version_buffer: [16]u8 = undefined;
    const version_text = versionText(&version_buffer, target);
    {
        var update = try db.prepare("update _zova_meta set value = ?1 where key = 'format_version'");
        defer update.deinit();
        try update.bindText(1, version_text);
        _ = try update.step();
    }

    // Metadata is the final mutation. Structural and referential validation
    // run afterward inside the same transaction and therefore still roll the
    // complete step back on failure.
    try validateMigrationSourceSchema(db, version_text);
    try validateForeignKeys(db);

    try db.commit();
    return target;
}

fn versionText(buffer: *[16]u8, version: u32) []const u8 {
    return std.fmt.bufPrint(buffer, "{d}", .{version}) catch unreachable;
}

/// Without this, SQLite rewrites the views, triggers and foreign keys of the
/// application when a step renames one of Zova's tables: they then name the
/// old table, which the step drops (#807). Foreign keys keep their text only
/// if they are off, which SQLite allows only outside a transaction. Off, the
/// drop also deletes no row of the application by a cascade. No trigger of
/// the application fires on the steps' own writes, such as the new version.
const AppNames = struct {
    const c = sqlite.c;
    const settings = [_]struct { op: c_int, value: c_int }{
        .{ .op = c.SQLITE_DBCONFIG_ENABLE_FKEY, .value = 0 },
        .{ .op = c.SQLITE_DBCONFIG_LEGACY_ALTER_TABLE, .value = 1 },
        .{ .op = c.SQLITE_DBCONFIG_ENABLE_TRIGGER, .value = 0 },
    };

    db: *sqlite.Database,
    before: [settings.len]c_int,

    fn keep(db: *sqlite.Database) Error!AppNames {
        var self: AppNames = .{ .db = db, .before = undefined };
        // -1 only reads the setting. No setting is changed if a read fails.
        for (settings, &self.before) |setting, *before| {
            if (c.sqlite3_db_config(db.handle, setting.op, @as(c_int, -1), before) != c.SQLITE_OK) return error.SqliteError;
        }
        self.set(.{ settings[0].value, settings[1].value, settings[2].value });
        return self;
    }

    fn release(self: AppNames) void {
        self.set(self.before);
    }

    fn set(self: AppNames, values: [settings.len]c_int) void {
        for (settings, values) |setting, value| _ = c.sqlite3_db_config(self.db.handle, setting.op, value, @as(?*c_int, null));
    }
};

/// The application's triggers and indexes on the tables that a step builds
/// again. They go away with the old table, so the step creates them again,
/// once its rows are written.
const AppSchema = struct {
    const Item = struct { kind: []const u8, name: []const u8, table: []const u8, sql: [:0]const u8 };

    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(Item) = .empty,

    fn read(db: *sqlite.Database, tables: []const MigrationStep.Table) Error!AppSchema {
        var self: AppSchema = .{ .arena = .init(std.heap.c_allocator) };
        errdefer self.deinit();
        if (tables.len == 0) return self;
        const allocator = self.arena.allocator();
        // In the order they were created: SQLite fires triggers by it. An
        // index of a constraint has no text and comes with the table.
        var stmt = try db.prepare(
            \\select type, name, sql from main.sqlite_schema
            \\where type in ('trigger', 'index') and sql is not null and tbl_name = ?1 collate nocase order by rowid
        );
        defer stmt.deinit();
        for (tables) |table| {
            try stmt.bindTextBorrowed(1, table.table);
            while (try stmt.step() == .row) {
                const sql = stmt.columnText(2);
                // Zova's own, which the step to format 13 creates.
                if (schemaSqlEqual(sql, object_impl.object_chunks_chunk_hash_index_sql)) continue;
                try self.items.append(allocator, .{
                    .kind = try allocator.dupe(u8, stmt.columnText(0)),
                    .name = try allocator.dupe(u8, stmt.columnText(1)),
                    .table = table.table,
                    .sql = try allocator.dupeSentinel(u8, sql, 0),
                });
            }
            try stmt.reset();
        }
        return self;
    }

    fn deinit(self: *AppSchema) void {
        self.arena.deinit();
    }

    fn create(self: *const AppSchema, db: *sqlite.Database) Error!void {
        for (self.items.items) |item| try db.exec(item.sql);
    }

    /// Refuse the source `path` of format `from`, open in `db`, if a step
    /// cannot create one of them again: an index that needs a collation or
    /// function of the application, or a column that the new table lacks.
    /// Each is tried on an empty table, on a connection without the
    /// application's functions, as the step has it. An index on a table that
    /// a step only alters stays, but its columns must mean the same.
    fn expectCreatable(db: *sqlite.Database, from: u32, path: []const u8) Error!void {
        try expectIndexNameFree(db, from, path);
        for (&migration_steps) |*step| {
            if (step.from_version < from) continue;
            var on_tables = try read(db, step.rebuilds);
            defer on_tables.deinit();
            if (on_tables.items.items.len == 0) continue;
            var trial = try sqlite.Database.open(":memory:");
            defer trial.deinit();
            for (step.rebuilds) |rebuild| try trial.exec(rebuild.sql);
            for (on_tables.items.items) |item| {
                trial.exec(item.sql) catch |err| {
                    if (err != error.SqliteError) return err;
                    const reason = trial.errorMessage();
                    return refuse(path, item, reason[0..@min(reason.len, 200)]);
                };
                if (try readsOtherwise(item, db, &trial) or try readsOtherwise(item, &trial, db))
                    return refuse(path, item, one_format_only);
            }
        }
        for (&migration_steps) |*step| {
            if (step.from_version < from) continue;
            var on_tables = try read(db, step.alters);
            defer on_tables.deinit();
            if (on_tables.items.items.len == 0) continue;
            var altered = try sqlite.Database.open(":memory:");
            defer altered.deinit();
            for (step.alters) |alter| try altered.exec(alter.sql);
            for (on_tables.items.items) |item| {
                if (try readsOtherwise(item, db, &altered) or try readsOtherwise(item, &altered, db))
                    return refuse(path, item, one_format_only);
            }
        }
    }

    const one_format_only = "it has a name in double quotes that is a column in only one of the two formats";

    /// The step to format 13 creates an index, and no other index, table or
    /// view may have its name (a trigger may). The step to format 11 drops
    /// one with the same text. A source of format 11 or 12 with an index of
    /// this name is not valid.
    fn expectIndexNameFree(db: *sqlite.Database, from: u32, path: []const u8) Error!void {
        if (from >= 13) return;
        var stmt = try db.prepare(
            \\select type, printf('%s "%s"', type, name) || iif(type = 'index', printf(' on the table "%.200s"', tbl_name), ''), sql
            \\from main.sqlite_schema where name = ?1 collate nocase and type <> 'trigger'
        );
        defer stmt.deinit();
        try stmt.bindTextBorrowed(1, object_impl.object_chunks_chunk_hash_index);
        if (try stmt.step() != .row) return;
        if (schemaSqlEqual(stmt.columnText(2), object_impl.object_chunks_chunk_hash_index_sql)) return;
        const err = error.SqliteError;
        @import("filesystem.zig").setDetail(err, "{s} has the {s}, but a migration creates an index of Zova's with this name. Nothing was migrated. Drop the {s}, migrate, then create it under another name", .{
            path, stmt.columnText(1), stmt.columnText(0),
        });
        return err;
    }

    fn refuse(path: []const u8, item: Item, reason: []const u8) Error {
        const err = error.SqliteError;
        @import("filesystem.zig").setDetail(err, "{s} has the {s} \"{s}\" on Zova's table {s}, which a migration changes, and Zova cannot build the {s} for the new table: {s}. Nothing was migrated. Drop the {s}, migrate, then create it in the new database", .{
            path, item.kind, item.name[0..@min(item.name.len, 200)], item.table, item.kind, reason, item.kind,
        });
        return err;
    }

    /// Whether an index has a column in double quotes that its table has in
    /// `with` and not in `without`. There SQLite reads the name as a text
    /// and reports no error, so the index would hold something else.
    fn readsOtherwise(item: Item, with: *sqlite.Database, without: *sqlite.Database) Error!bool {
        if (!std.mem.eql(u8, item.kind, "index")) return false;
        const columns = item.sql[std.mem.indexOfScalar(u8, item.sql, '(') orelse return false ..];
        var names = try with.prepare("select name from pragma_table_info(?1)");
        defer names.deinit();
        try names.bindTextBorrowed(1, item.table);
        var other = try without.prepare("select 1 from pragma_table_info(?1) where name = ?2 collate nocase");
        defer other.deinit();
        while (try names.step() == .row) {
            var buffer: [64]u8 = undefined;
            const quoted = std.fmt.bufPrint(&buffer, "\"{s}\"", .{names.columnText(0)}) catch continue;
            if (std.ascii.findIgnoreCase(columns, quoted) == null) continue;
            try other.reset();
            try other.bindTextBorrowed(1, item.table);
            try other.bindTextBorrowed(2, names.columnText(0));
            if (try other.step() == .done) return true;
        }
        return false;
    }
};

// badbox-ignore zig/migration-steps-unchecked: only tests of the steps call it
pub fn runMigrationsToCurrent(db: *sqlite.Database) Error!void {
    return runMigrationsToCurrentReporting(db, null, .main, 0);
}

/// Run every migration step, reporting `migrate` progress for `member` at
/// `slot` before the first step and after each committed step. The steps change
/// only Zova's own tables, but SQLite needs the collation of every index.
pub fn runMigrationsToCurrentReporting(db: *sqlite.Database, progress: ?ProgressCallback, member: ProgressMember, slot: u8) Error!void {
    try acceptAnyCollation(db);
    const current = parseFormatVersion(format_version) orelse unreachable;
    const start = try readFormatClassification(db);
    const total: u64 = if (start.format_version < current) current - start.format_version else 0;
    var done: u64 = 0;
    try ProgressCallback.emit(progress, .{ .phase = .migrate, .member = member, .slot = slot, .done = done, .total = total });
    while (true) {
        const info = try readFormatClassification(db);
        if (info.format_version == current and info.compatibility == .current) return;
        if (info.compatibility != .migratable) return error.NoMigrationPath;
        _ = try runMigrationStep(db);
        done = @min(done + 1, total);
        try ProgressCallback.emit(progress, .{ .phase = .migrate, .member = member, .slot = slot, .done = done, .total = total });
    }
}

/// Every row that refers to one of Zova's tables, which a step can have built
/// again, has its parent. The application's other foreign keys are its own: a
/// step changes neither side. SQLite allows a row without its parent while
/// they are off, and finds no parent by a key in the order of a collation
/// that only the application has (`acceptAnyCollation`).
fn validateForeignKeys(db: *sqlite.Database) Error!void {
    // Only these tables: the check ends with an error at a foreign key that
    // SQLite cannot use.
    var orphans = try db.prepare(
        \\with referring(name) as materialized (
        \\  select t.name from main.sqlite_schema t where t.type = 'table' and (t.name like '\_zova\_%' escape '\' or exists (
        \\    select 1 from pragma_foreign_key_list(t.name, 'main') f where f."table" like '\_zova\_%' escape '\')))
        \\select 1 from referring r join pragma_foreign_key_check(r.name, 'main') c where c.parent like '\_zova\_%' escape '\' limit 1
    );
    defer orphans.deinit();
    if (try orphans.step() != .done) return error.NotZovaDatabase;
}

/// One planned bound-store member of a migration set.
///
/// `role` and `suffix` are static strings; the other five fields are owned.
pub const MigrateBindingPlan = struct {
    role: []const u8,
    suffix: []const u8,
    /// Role-specific epoch name shared by the binding row column and the
    /// store file's identity metadata key.
    epoch_key: []const u8,
    store_path: [:0]u8,
    store_id: []u8,
    bound_set_id: []u8,
    final_path: [:0]u8,
    staging_path: [:0]u8,
    /// True once this attempt created the destination placeholder; pre-existing
    /// destinations are never removed by cleanup.
    reserved: bool = false,
    /// True once this attempt exclusively created the staging file; cleanup
    /// only ever removes staging files this attempt owns.
    staged: bool = false,
    /// The epoch main recorded for the store.
    epoch: u64,

    pub fn deinit(self: *MigrateBindingPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.store_path);
        allocator.free(self.store_id);
        allocator.free(self.bound_set_id);
        allocator.free(self.final_path);
        allocator.free(self.staging_path);
    }
};

/// Collect the main database's bound-store rows, if any. Single-file mains
/// produce zero bindings.
pub fn collectMigrationBindings(
    allocator: std.mem.Allocator,
    source_path: [:0]const u8,
    access: SourceAccess,
    out: *[3]MigrateBindingPlan,
    count: *usize,
) Error!void {
    count.* = 0;

    var raw = try openMigrationSource(source_path, access);
    defer raw.deinit();
    if (!try tableExists(&raw, bound_stores_table)) return;

    inline for (.{
        .{ .role = bound_object_store_role, .suffix = "objects", .epoch_key = "object_epoch" },
        .{ .role = bound_vector_store_role, .suffix = "vectors", .epoch_key = "vector_epoch" },
        .{ .role = bound_graph_store_role, .suffix = "graphs", .epoch_key = "graph_epoch" },
    }) |entry| {
        const binding_sql = "select path, store_id, bound_set_id, " ++ entry.epoch_key ++ " from _zova_bound_stores where role = '" ++ entry.role ++ "' and name = 'default'";
        var stmt = try raw.prepare(binding_sql);
        defer stmt.deinit();

        if ((try stmt.step()) == .row) {
            const epoch_value = stmt.columnInt64(3);
            if (epoch_value < 0) return error.BoundStoreInvalid;
            const store_path = try allocator.dupeSentinel(u8, stmt.columnText(0), 0);
            errdefer allocator.free(store_path);
            const store_id = try allocator.dupe(u8, stmt.columnText(1));
            errdefer allocator.free(store_id);
            const bound_set_id = try allocator.dupe(u8, stmt.columnText(2));
            errdefer allocator.free(bound_set_id);
            const final_path = try allocator.dupeSentinel(u8, "", 0);
            errdefer allocator.free(final_path);
            const staging_path = try allocator.dupeSentinel(u8, "", 0);
            errdefer allocator.free(staging_path);
            out[count.*] = .{
                .role = entry.role,
                .suffix = entry.suffix,
                .epoch_key = entry.epoch_key,
                .store_path = store_path,
                .store_id = store_id,
                .bound_set_id = bound_set_id,
                .epoch = @intCast(epoch_value),
                .final_path = final_path,
                .staging_path = staging_path,
            };
            count.* += 1;
        }
    }
}

/// Validate one recorded bound store before any copying: the file must exist,
/// carry a genuine migratable format-9 schema under its role, and its stored
/// identity must match the main database's binding row exactly. A malformed
/// epoch says nothing about the store's identity or age, so it alone does not
/// stop the migration (#466); a well-formed one that differs does.
pub fn validateMigrationStoreBinding(
    binding: *MigrateBindingPlan,
    access: SourceAccess,
    expected_format: []const u8,
) Error!void {
    var store = openMigrationSource(binding.store_path, access) catch |err| switch (err) {
        error.CantOpen, error.SqliteError => return error.BoundStoreNotFound,
        else => return err,
    };
    defer store.deinit();

    const store_role = (try metadataValueAlloc(std.heap.c_allocator, &store, "store_role")) orelse return error.BoundStoreInvalid;
    defer std.heap.c_allocator.free(store_role);
    if (!std.mem.eql(u8, store_role, binding.role)) return error.BoundStoreInvalid;

    try validateMigrationSourceSchema(&store, expected_format);

    const store_id = (try metadataValueAlloc(std.heap.c_allocator, &store, "store_id")) orelse return error.BoundStoreInvalid;
    defer std.heap.c_allocator.free(store_id);
    if (!std.mem.eql(u8, store_id, binding.store_id)) return error.BoundStoreInvalid;

    const bound_set_id = (try metadataValueAlloc(std.heap.c_allocator, &store, "bound_set_id")) orelse return error.BoundStoreInvalid;
    defer std.heap.c_allocator.free(bound_set_id);
    if (!std.mem.eql(u8, bound_set_id, binding.bound_set_id)) return error.BoundStoreInvalid;

    const own = storedEpoch(&store, binding.epoch_key) catch |err| if (readMetDamage(&store, err)) null else return err;
    if (own) |epoch| if (epoch != binding.epoch) return error.BoundStoreInvalid;
    try AppSchema.expectCreatable(&store, parseFormatVersion(expected_format) orelse unreachable, binding.store_path);
}

/// The epoch a store file holds, or null when it is missing or one that no
/// write can count on from.
fn storedEpoch(store: *sqlite.Database, epoch_key: []const u8) Error!?u64 {
    const text = (try metadataValueAlloc(std.heap.c_allocator, store, epoch_key)) orelse return null;
    defer std.heap.c_allocator.free(text);
    const epoch = std.fmt.parseInt(u64, text, 10) catch return null;
    return if (epoch < epoch_limit) epoch else null;
}

/// What main knows about the epoch of a store that is copied.
pub const RecordedEpoch = struct {
    key: []const u8,
    value: u64,
    /// The store in the source, for messages.
    store_path: []const u8,
    /// The files of the source commit together, so another epoch in the store
    /// means a wrong or stale store. In WAL mode without CWAL they do not.
    exact: bool,
    /// Whether `zova salvage` reads the source: it does not before format 16.
    salvageable: bool,
};

/// Give the copy of a store whose epoch is malformed or cannot be read the
/// one main recorded: the migrated set would refuse every write to it
/// otherwise (#466). SQLite reads the epoch through the index of
/// `_zova_meta`, so the copy's index is built again first; damage that is
/// still there afterwards is in the table, and stops the migration.
pub fn repairCopiedEpoch(copy: *sqlite.Database, recorded: RecordedEpoch) Error!void {
    if (storedEpoch(copy, recorded.key) catch |err| if (readMetDamage(copy, err)) null else return err) |_| return;
    rebuildEpoch(copy, recorded) catch |err| {
        if (err != error.Constraint and !readMetDamage(copy, err)) return err;
        const advice = if (recorded.salvageable and salvageCopies(copy)) "`zova salvage` copies its data" else "restore the store from a backup, then migrate again";
        @import("filesystem.zig").setDetail(error.Corrupt, "the {s} in {s} cannot be read, and the damage around it cannot be repaired in a copy, so the set is not migrated and nothing was written; {s}", .{ recorded.key, recorded.store_path, advice });
        return error.Corrupt;
    };
}

/// Whether `zova salvage` copies this store: its file is sound, or only its
/// `_zova_meta` is damaged (`onlyMetadataFails` in cli/common.zig).
fn salvageCopies(copy: *sqlite.Database) bool {
    if (checkFinds(copy, "select 1 from pragma_quick_check where quick_check <> 'ok' limit 1") == false) return true;
    // An error is SQLite's answer for some damage.
    if (checkFinds(copy, "select 1 from pragma_quick_check('_zova_meta') where quick_check <> 'ok' limit 1") == false) return false;
    return checkFinds(copy,
        \\select 1 from sqlite_schema s, pragma_quick_check(s.name) c
        \\where s.type = 'table' and s.rootpage > 0 and s.name <> '_zova_meta' and c.quick_check <> 'ok' limit 1
    ) == false;
}

/// Whether `sql` returns a row; null if it fails.
fn checkFinds(db: *sqlite.Database, sql: [:0]const u8) ?bool {
    var stmt = db.prepare(sql) catch return null;
    defer stmt.deinit();
    return (stmt.step() catch return null) == .row;
}

fn rebuildEpoch(copy: *sqlite.Database, recorded: RecordedEpoch) Error!void {
    // Not the application's change, so none of its triggers fires (#813).
    try cwal_set.stopTriggers(copy);
    try copy.exec("reindex _zova_meta");
    if (try storedEpoch(copy, recorded.key)) |own| {
        if (recorded.exact and own != recorded.value) {
            @import("filesystem.zig").setDetail(error.BoundStoreInvalid, "the {s} in {s} is {d}, and its database recorded {d}, so it is a wrong or stale store; nothing was written", .{ recorded.key, recorded.store_path, own, recorded.value });
            return error.BoundStoreInvalid;
        }
    } else {
        if (recorded.value >= epoch_limit) return error.BoundStoreInvalid;
        var buffer: [20]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{d}", .{recorded.value}) catch unreachable;
        try setAttachedMetadataValue(copy, "main", recorded.key, text);
    }
    var stmt = try copy.prepare("pragma integrity_check(_zova_meta)");
    defer stmt.deinit();
    if (try stmt.step() != .row or !std.mem.eql(u8, stmt.columnText(0), "ok")) return error.Corrupt;
}

/// Copy one source member forward into a fresh staging file. Migration of the
/// staged copy is a separate step so each phase has its own fault boundary.
pub fn copyForwardMember(
    source: *sqlite.Database,
    staging_path: [:0]const u8,
    progress: ?ProgressCallback,
    member: ProgressMember,
    slot: u8,
) Error!void {
    var staged = try sqlite.Database.open(staging_path);
    defer staged.deinit();
    try backupMainDatabaseReporting(source, &staged, progress, member, slot);
}

/// Refuse a damaged source before the first format step: SQLite's quick_check
/// of the staged copy `staged_path`, and integrity_check of each table that a
/// step rebuilds from its rows (`MigrationStep.rebuilds`), because quick_check
/// only counts the entries of an index. An error names the file the copy came
/// from, `source_path`. Without `verify`, only a copy with such a table is
/// checked (#799).
pub fn checkStagedCopy(staged_path: [:0]const u8, source_path: []const u8, verify: bool) Error!void {
    // Read-only, as the verification after the steps reads it: SQLite then
    // drops the CHECK constraints, which can call an application's functions.
    var staged = try openMigrationSource(staged_path, if (cwal_set.available) .immutable else .read_only);
    defer staged.deinit();
    return checkOpenCopy(&staged, source_path, verify);
}

/// `checkStagedCopy` of a copy that is already open.
pub fn checkOpenCopy(staged: *sqlite.Database, source_path: []const u8, verify: bool) Error!void {
    const start = (try readFormatClassification(staged)).format_version;
    var rebuilt: usize = 0;
    for (&migration_steps) |*step| {
        if (step.from_version < start) continue;
        for (step.rebuilds) |rebuild| rebuilt += @intFromBool(try tableExists(staged, rebuild.table));
    }
    if (!verify and rebuilt == 0) return;
    try acceptAnyCollation(staged);
    expectCheckOk(staged, "pragma quick_check" ++ every_finding, source_path) catch |err| {
        // SQLite cannot run the check of a file that needs a function or a
        // tokenizer of the application. The verification refuses such a
        // file; without it, the tables that a step rebuilds are checked. An
        // I/O error is `SqliteError` too, but with a code of its own.
        const refused = err == error.SqliteError and sqlite.c.sqlite3_errcode(staged.handle) & 0xff == sqlite.c.SQLITE_ERROR;
        if (verify or !refused) return err;
    };
    for (&migration_steps) |*step| {
        if (step.from_version < start) continue;
        for (step.rebuilds) |rebuild| {
            if (!try tableExists(staged, rebuild.table)) continue;
            var buffer: [128]u8 = undefined;
            const sql = std.fmt.bufPrintSentinel(&buffer, "pragma integrity_check({s})", .{rebuild.table}, 0) catch unreachable;
            try expectCheckOk(staged, sql, source_path);
        }
    }
}

fn expectCheckOk(staged: *sqlite.Database, sql: [:0]const u8, source_path: []const u8) Error!void {
    var check = staged.prepare(sql) catch |err| return damagedSource(err, source_path, null);
    defer check.deinit();
    var orders: UnknownOrders = .{ .db = staged };
    var step = check.step() catch |err| return damagedSource(err, source_path, null);
    if (step == .done) return damagedSource(error.Corrupt, source_path, null);
    while (step == .row) : (step = check.step() catch |err| return damagedSource(err, source_path, null)) {
        const finding = check.columnText(0);
        if (std.mem.eql(u8, finding, "ok") or try orders.explain(finding)) continue;
        if (unreadPage(finding)) return error.SqliteError;
        return damagedSource(error.Corrupt, source_path, finding);
    }
}

/// SQLite's checks report a page that they could not read as a finding, an
/// overflow page without the error code.
fn unreadPage(finding: []const u8) bool {
    if (std.mem.indexOf(u8, finding, "failed to get page ") != null) return true;
    const marker = "unable to get the page. error code=";
    const start = (std.mem.indexOf(u8, finding, marker) orelse return false) + marker.len;
    const end = std.mem.indexOfNonePos(u8, finding, start, "0123456789") orelse finding.len;
    const code = std.fmt.parseInt(c_int, finding[start..end], 10) catch return false;
    return code & 0xff != sqlite.c.SQLITE_CORRUPT;
}

/// Stand in for every collation that the application registers on its own
/// connections: SQLite prepares a `quick_check` only with all of them. What it
/// then says about their order means nothing (`UnknownOrders`). Never for a
/// connection that writes or searches the application's tables, because the
/// order is not theirs.
pub fn acceptAnyCollation(db: *sqlite.Database) Error!void {
    if (sqlite.c.sqlite3_collation_needed(db.handle, null, addAnyCollation) != sqlite.c.SQLITE_OK) return error.SqliteError;
}

/// The argument of a `quick_check` whose findings `UnknownOrders` explains:
/// SQLite otherwise stops at 100, before it has read every table.
pub const every_finding = "(2147483647)";

/// Findings of SQLite's check that say no more than that the application has a
/// collation of its own: a table keeps its rows in that order, and this
/// connection knows another one (`acceptAnyCollation`), or SQLite's under the
/// same name, such as `NOCASE`.
pub const UnknownOrders = struct {
    db: *sqlite.Database,
    /// The last finding that was one: there is one for each row of the table.
    last: [256]u8 = undefined,
    len: usize = 0,

    pub fn explain(self: *UnknownOrders, finding: []const u8) Error!bool {
        const table = std.mem.cutPrefix(u8, finding, "row not in PRIMARY KEY order for ") orelse return false;
        if (std.mem.eql(u8, finding, self.last[0..self.len])) return true;
        // In any attached file: the check of all of them does not say which.
        var stmt = try self.db.prepare(
            \\select 1 from pragma_database_list d join pragma_index_list(?1, d.name) i join pragma_index_xinfo(i.name, d.name) c
            \\where i.origin = 'pk' and c.key and c.coll <> 'BINARY' collate nocase limit 1
        );
        defer stmt.deinit();
        try stmt.bindText(1, table);
        if (try stmt.step() == .done) return false;
        if (finding.len <= self.last.len) {
            @memcpy(self.last[0..finding.len], finding);
            self.len = finding.len;
        }
        return true;
    }
};

fn addAnyCollation(_: ?*anyopaque, db: ?*sqlite.c.sqlite3, encoding: c_int, name: [*c]const u8) callconv(.c) void {
    _ = sqlite.c.sqlite3_create_collation_v2(db, name, encoding, null, compareBytes, null);
}

fn compareBytes(_: ?*anyopaque, a_len: c_int, a: ?*const anyopaque, b_len: c_int, b: ?*const anyopaque) callconv(.c) c_int {
    const left: []const u8 = if (a) |bytes| @as([*]const u8, @ptrCast(bytes))[0..@intCast(a_len)] else "";
    const right: []const u8 = if (b) |bytes| @as([*]const u8, @ptrCast(bytes))[0..@intCast(b_len)] else "";
    return switch (std.mem.order(u8, left, right)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

/// Record that `source_path` is damaged, if `err` says so, and what to do.
/// `zova salvage` does not read these formats.
pub fn damagedSource(err: Error, source_path: []const u8, finding: ?[]const u8) Error {
    if (err != error.Corrupt) return err;
    var text = finding orelse "SQLite cannot read all of it";
    text = std.mem.cutPrefix(u8, text, "*** in database main ***\n") orelse text;
    text = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    @import("filesystem.zig").setDetail(error.Corrupt, "{s} is damaged ({s}); nothing was migrated. Restore the file from a backup, then migrate", .{ source_path, text[0..@min(text.len, 200)] });
    return error.Corrupt;
}

/// Put a staged member in WAL mode, the journal mode of every 2.0 output.
pub fn setStagedWal(staged: *sqlite.Database) Error!void {
    var stmt = try staged.prepare("pragma journal_mode=wal");
    defer stmt.deinit();
    if (try stmt.step() != .row or !std.ascii.eqlIgnoreCase(stmt.columnText(0), "wal")) return error.Misuse;
}

/// Enable cwal-2 on a staged, verified WAL set (`cwal_set.enableStaged`).
pub fn enableStagedCwal(staged_main_path: [:0]const u8, bindings: []const MigrateBindingPlan) Error!void {
    var stores: [3]cwal_set.StagedStore = undefined;
    for (bindings, stores[0..bindings.len]) |binding, *store| {
        // A migrated store is the `default` store of its role, attached
        // under the role (`cwal_set.memberSchemaName`).
        const schema = inline for (.{ bound_object_store_role, bound_vector_store_role, bound_graph_store_role }) |role| {
            if (std.mem.eql(u8, binding.role, role)) break role;
        } else return error.BoundStoreInvalid;
        store.* = .{ .path = binding.staging_path, .schema = schema };
    }
    try cwal_set.enableStaged(staged_main_path, stores[0..bindings.len]);
}

const MigrateRebindTarget = enum { staging, final };

/// Rewrite only the destination binding paths in a staged main database.
pub fn rebindMigrationSet(
    staged_main_path: [:0]const u8,
    bindings: []MigrateBindingPlan,
    target: MigrateRebindTarget,
) Error!void {
    // Such a main may have no list of stores at all.
    if (bindings.len == 0) return;
    var staged = try sqlite.Database.open(staged_main_path);
    defer staged.deinit();
    // Not the application's change, so none of its triggers fires (#807).
    try cwal_set.stopTriggers(&staged);

    var update = try staged.prepare("update _zova_bound_stores set path = ?1 where role = ?2 and name = 'default'");
    defer update.deinit();
    for (bindings) |*binding| {
        const destination = switch (target) {
            .staging => binding.staging_path,
            .final => binding.final_path,
        };
        try update.reset();
        try update.bindText(1, destination);
        try update.bindText(2, binding.role);
        _ = try update.step();
    }
}

/// Derive a destination sibling name `<stem>.<suffix>.zova` from a
/// destination whose name ends in `.zova`.
pub fn migrationSiblingPath(allocator: std.mem.Allocator, destination_path: []const u8, suffix: []const u8) Error![:0]u8 {
    const stem = destination_path[0 .. destination_path.len - ".zova".len];
    const length = stem.len + 1 + suffix.len + ".zova".len;
    const buffer = allocator.allocSentinel(u8, length, 0) catch return error.OutOfMemory;
    errdefer allocator.free(buffer);
    _ = std.fmt.bufPrint(buffer[0..length], "{s}.{s}.zova", .{ stem, suffix }) catch unreachable;
    return buffer;
}

/// How a migration reads its source members.
pub const SourceAccess = enum {
    /// Ordinary read-only connections, with SQLite's locks on main and every
    /// store (`SourceLocks`): a 1.x write locks only the files it changes.
    read_only,
    /// `immutable=1` connections, for a clean cwal-1 set: they never read a
    /// WAL, never checkpoint and take no locks, so nothing is written beside
    /// the source. The 1.6.0 writer lock (`Cwal1WriterLock`) stands in for
    /// SQLite's.
    immutable,
};

/// The access a migration of `source_path` uses: `immutable` for a main that
/// carries the CWAL application_id in its database file. A build without
/// CWAL cannot read such a set.
pub fn sourceAccess(source_path: [:0]const u8) Error!SourceAccess {
    if (!try commit_protocol.rawFlagSet(source_path)) return .read_only;
    if (!cwal_set.available) return error.UnsupportedZovaVersion;
    return if (try leftCwal(source_path)) .read_only else .immutable;
}

/// Whether a migration converts a format-16 source without CWAL. In the
/// browser package such a source is already what the output would be.
pub const converts_to_cwal = cwal_set.available;

/// SQLite's write lock on main and every store of a source without CWAL, in
/// that order, each on a connection of its own: a write there takes only the
/// lock of the files it changes, and plain WAL commits no file together with
/// another. Taking the lock also rolls back a rollback journal that a crash
/// left. `acquire` is for a format-16 source; a 1.x source's stores are locked
/// one by one with `lockLegacy`.
pub const SourceLocks = struct {
    held: [1 + @import("types.zig").max_bound_store_slot]sqlite.Database = undefined,
    count: usize = 0,

    pub fn acquire(self: *SourceLocks, main_path: [:0]const u8) Error!void {
        try self.lock(main_path);
        var rows = try bound_stores.loadBoundStoreRows(std.heap.c_allocator, &self.held[0]);
        defer rows.deinit(std.heap.c_allocator);
        for (rows.items) |row| {
            const path = std.heap.c_allocator.dupeSentinel(u8, row.path, 0) catch return error.OutOfMemory;
            defer std.heap.c_allocator.free(path);
            self.lock(path) catch |err| return if (err == error.CantOpen) error.BoundStoreNotFound else err;
        }
    }

    fn lock(self: *SourceLocks, path: [:0]const u8) Error!void {
        var db = try @import("filesystem.zig").openExisting(path, .read_write);
        // The source keeps its bytes: closing copies no WAL into it.
        _ = sqlite.c.sqlite3_db_config(db.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
        errdefer db.deinit();
        // SQLite opens a file that this process cannot write for reading, and
        // BEGIN IMMEDIATE then takes no lock and reports nothing.
        if (sqlite.c.sqlite3_db_readonly(db.handle, "main") == 1) return refuseReadOnly(path);
        try db.beginImmediate();
        self.held[self.count] = db;
        self.count += 1;
    }

    /// Lock one file of a 1.x source, whatever its journal mode. A file that
    /// this process cannot write is locked too when it uses the rollback
    /// journal: BEGIN IMMEDIATE then holds a shared lock, and every commit
    /// waits for that one. In WAL mode no commit does, so it is refused.
    pub fn lockLegacy(self: *SourceLocks, path: [:0]const u8) Error!void {
        if (isReadOnlyWal(path)) return refuseReadOnly(path);
        var db = try @import("filesystem.zig").openExisting(path, .read_write);
        errdefer db.deinit();
        try setCheckpointOnClose(&db, false);
        try db.beginImmediate();
        // Another program can have changed the journal mode before the lock.
        if (sqlite.c.sqlite3_db_readonly(db.handle, "main") == 1 and try wal_mode.isWal(&db, "main")) return refuseReadOnly(path);
        // With no commit in the WAL, closing changes nothing in the file and
        // removes the `-wal` and `-shm` that reading the source made.
        if (try hasEmptyWal(&db)) try setCheckpointOnClose(&db, true);
        self.held[self.count] = db;
        self.count += 1;
    }

    fn setCheckpointOnClose(db: *sqlite.Database, on: bool) Error!void {
        const rc = sqlite.c.sqlite3_db_config(db.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, @intFromBool(!on)), @as(?*c_int, null));
        if (rc != sqlite.c.SQLITE_OK) return error.SqliteError;
    }

    pub fn release(self: *SourceLocks) void {
        while (self.count > 0) {
            self.count -= 1;
            self.held[self.count].rollback() catch {};
            self.held[self.count].deinit();
        }
    }
};

/// A file in WAL mode that this process cannot write. False for a file that
/// cannot be read, which its open reports.
pub fn isReadOnlyWal(path: []const u8) bool {
    if (@import("filesystem.zig").isWritable(path)) return false;
    return wal_mode.fileIsWal(path) catch false;
}

fn refuseReadOnly(path: []const u8) Error {
    @import("filesystem.zig").setDetail(error.ReadOnly, "{s} is not writable, so a migration cannot keep other programs from writing to the set while it copies", .{path});
    return error.ReadOnly;
}

/// Whether the `-wal` of an open database is missing or empty.
fn hasEmptyWal(db: *sqlite.Database) Error!bool {
    return isEmptyOrMissing(std.mem.span(sqlite.c.sqlite3_filename_wal(sqlite.c.sqlite3_db_filename(db.handle, "main"))));
}

/// Open a source read-only; a file of a replication-enabled set reads through
/// the CWAL VFS (#359). SQLite gives the `-shm` that it leaves beside a WAL
/// file the permissions of that file. Beside a read-only one it would refuse
/// every write after the user has made the file writable, as `ReadOnly` asks
/// for. So such a file is read without one, unless it has a WAL to read (#770).
fn openForReading(path: [:0]const u8) Error!sqlite.Database {
    var db = try cwal_set.openReadOnly(path);
    if (comptime !cwal_set.available) return db;
    errdefer db.deinit();
    if (!isReadOnlyWal(path) or !try hasEmptyWal(&db)) return db;
    const immutable = try cwal_set.openImmutable(path);
    db.deinit();
    return immutable;
}

pub fn openMigrationSource(path: [:0]const u8, access: SourceAccess) Error!sqlite.Database {
    return switch (access) {
        .read_only => openForReading(path),
        .immutable => if (comptime cwal_set.available) cwal_set.openImmutable(path) else error.UnsupportedZovaVersion,
    };
}

/// Why `migrateDatabase` returned `NoMigrationPath` for a source it can read.
pub const MigrationRefusal = enum {
    /// Format 16.
    zova2,
    /// A cwal-1 set with a non-empty WAL in any member.
    unrecovered_cwal,

    pub fn message(self: MigrationRefusal) [:0]const u8 {
        return switch (self) {
            .zova2 => "already a Zova 2 database, which needs no migration",
            .unrecovered_cwal => "this CWAL set has unrecovered transactions; open it once with the Zova 1.6.0 build that created it (-Dexperimental-cwal), close it cleanly, then migrate",
        };
    }
};

/// Explain a `NoMigrationPath` from migrating `source_path`, by reading the
/// source again without writing it. Null when no refusal applies now, or the
/// source cannot be read.
pub fn migrationRefusal(source_path: [:0]const u8) ?MigrationRefusal {
    const access = sourceAccess(source_path) catch return null;
    if (access == .immutable) {
        requireCwal1Source(source_path) catch |err| return if (err == error.NoMigrationPath) .zova2 else null;
        requireEmptyWal(source_path) catch return .unrecovered_cwal;
    }
    const info = classifyMigrationSource(source_path, access) catch return null;
    if (info.compatibility == .current) return .zova2;
    if (access == .read_only) return null;
    var bindings: [3]MigrateBindingPlan = undefined;
    var count: usize = 0;
    defer for (bindings[0..count]) |*binding| binding.deinit(std.heap.c_allocator);
    collectMigrationBindings(std.heap.c_allocator, source_path, access, &bindings, &count) catch return null;
    for (bindings[0..count]) |binding| requireEmptyWal(binding.store_path) catch return .unrecovered_cwal;
    return null;
}

/// Accept a CWAL-flagged main only as a cwal-1 set (Zova 1.6.0
/// `-Dexperimental-cwal`). Any other flagged main, a cwal-2 set included, is
/// a Zova 2 database, which needs no migration, or one of a newer format.
pub fn requireCwal1Source(main_path: [:0]const u8) Error!void {
    const protocol = try commitProtocolValue(main_path, .immutable);
    defer if (protocol) |value| std.heap.c_allocator.free(value);
    if (protocol) |value| if (std.mem.eql(u8, value, commit_protocol.cwal1_value)) return;
    const format = try mainMetadataValue(main_path, .immutable, "format_version");
    defer if (format) |value| std.heap.c_allocator.free(value);
    if (format) |value| if (classifyFormatVersion(value) == .unsupported_future) return error.UnsupportedFutureFormat;
    return error.NoMigrationPath;
}

/// A cwal-1 member is clean when its `-wal` is absent or empty; 2.0 has no
/// cwal-1 recovery, so any WAL content refuses the set.
pub fn requireEmptyWal(member_path: []const u8) Error!void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const wal = std.fmt.bufPrint(&buffer, "{s}-wal", .{member_path}) catch return error.CantOpen;
    if (!try isEmptyOrMissing(wal)) return error.NoMigrationPath;
}

fn isEmptyOrMissing(path: []const u8) Error!bool {
    const stat = std.Io.Dir.cwd().statFile(defaultIo(), path, .{}) catch |err| return switch (err) {
        error.FileNotFound => true,
        else => error.CantOpen,
    };
    return stat.size == 0;
}

/// Main's `commit_protocol` metadata value, read through `access`.
fn commitProtocolValue(path: [:0]const u8, access: SourceAccess) Error!?[]u8 {
    return mainMetadataValue(path, access, commit_protocol.meta_key);
}

/// The value of main's metadata `key`, one that is written once, when the
/// database is created or migrated. Another process can be writing a CWAL
/// main meanwhile, and a checkpoint that copies only part of the WAL leaves
/// its database file torn, so an immutable read can fail with `Corrupt`
/// (#356). A read-only connection, which reads through the WAL, answers then.
fn mainMetadataValue(path: [:0]const u8, access: SourceAccess, key: []const u8) Error!?[]u8 {
    {
        var db = try openMigrationSource(path, access);
        defer db.deinit();
        if (metadataValueAlloc(std.heap.c_allocator, &db, key)) |value| {
            return value;
        } else |err| switch (err) {
            error.Corrupt => if (access != .immutable) return err,
            else => return err,
        }
    }
    var raw = try cwal_set.openReadOnly(path);
    defer raw.deinit();
    return metadataValueAlloc(std.heap.c_allocator, &raw, key);
}

/// The 1.6.0 writer exclusion of a cwal-1 set: an exclusive `flock` on
/// `<main>-cwal-writer`, which every 1.6.0 writer handle holds while open.
/// Holding it keeps a 1.6.0 writer out across the cleanliness check and the
/// copy. Where this process can make no lock file, a program with more rights
/// still can: `requireNoWriter` tells after the copy.
pub const Cwal1WriterLock = struct {
    file: ?std.Io.File = null,

    pub fn acquire(main_path: []const u8) Error!Cwal1WriterLock {
        const io = defaultIo();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try lockPath(&buffer, main_path);
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |open_err| switch (open_err) {
            error.FileNotFound => std.Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false, .exclusive = false }) catch |create_err| switch (create_err) {
                error.ReadOnlyFileSystem, error.AccessDenied, error.PermissionDenied => return .{},
                else => return error.CantOpen,
            },
            else => return error.CantOpen,
        };
        errdefer file.close(io);
        const locked = file.tryLock(io, .exclusive) catch return error.CantOpen;
        if (!locked) return error.Busy;
        return .{ .file = file };
    }

    fn lockPath(buffer: []u8, main_path: []const u8) Error![]const u8 {
        return std.fmt.bufPrint(buffer, "{s}-cwal-writer", .{main_path}) catch error.CantOpen;
    }

    /// After the copy: `Busy` if a 1.6.0 writer opened the set meanwhile. It
    /// makes the lock file before it writes and never deletes it, so without
    /// a file there was no writer. `CantOpen` if the system does not say.
    pub fn requireNoWriter(self: *const Cwal1WriterLock, main_path: []const u8) Error!void {
        if (self.file != null) return;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try lockPath(&buffer, main_path);
        std.Io.Dir.cwd().access(defaultIo(), path, .{}) catch |err| {
            if (err == error.FileNotFound) return;
            // The copy may lack what a writer wrote meanwhile (#920).
            @import("filesystem.zig").setDetail(error.CantOpen, "the system did not say whether {s} exists, so Zova cannot tell whether Zova 1.6.0 wrote to the source during the copy; nothing was migrated; try again", .{path});
            return error.CantOpen;
        };
        return error.Busy;
    }

    pub fn release(self: *Cwal1WriterLock) void {
        const file = self.file orelse return;
        const io = defaultIo();
        file.unlock(io);
        file.close(io);
        self.file = null;
    }
};

/// Classify a migration source with a raw read-only connection, before any
/// destination is touched.
pub fn classifyMigrationSource(source_path: [:0]const u8, access: SourceAccess) Error!DatabaseFormatInfo {
    var probe = try openMigrationSource(source_path, access);
    defer probe.deinit();
    return readFormatClassification(&probe);
}

/// Only migratable formats have a path to the current format.
pub fn requireMigratable(compatibility: FormatCompatibility) Error!void {
    switch (compatibility) {
        .migratable => {},
        .current => return error.NoMigrationPath,
        .unsupported_legacy => return error.UnsupportedLegacyFormat,
        .unsupported_future => return error.UnsupportedFutureFormat,
    }
}

/// Preflight the whole set before copying: the exact source schema plus every
/// recorded store's identity, role, epoch, schema, and cross-checked IDs.
pub fn preflightMigrationSet(
    source_path: [:0]const u8,
    access: SourceAccess,
    source_format_version: u32,
    bindings: []MigrateBindingPlan,
) Error!void {
    var snapshot = try openMigrationSource(source_path, access);
    defer snapshot.deinit();
    var source_format_buffer: [16]u8 = undefined;
    const source_format_text = std.fmt.bufPrint(&source_format_buffer, "{d}", .{source_format_version}) catch unreachable;
    validateMigrationSourceSchema(&snapshot, source_format_text) catch |err| return damagedSource(err, source_path, null);
    AppSchema.expectCreatable(&snapshot, source_format_version, source_path) catch |err| return damagedSource(err, source_path, null);
    for (bindings) |*binding| {
        validateMigrationStoreBinding(binding, access, source_format_text) catch |err| return damagedSource(err, binding.store_path, null);
    }
}

/// Result of the source-schema and bound-store preflight in a migration plan.
pub const MigrationPreflight = enum {
    passed,
    failed,
    /// Not run because an earlier check already rules the migration out.
    skipped,
};

/// SQLite page counts of one source member. Migration copies every page,
/// free pages included, so the staged copy is `copyBytes()` before any
/// format step runs.
pub const MigrationMemberSizes = struct {
    page_size: u64,
    page_count: u64,
    freelist_count: u64,

    pub fn copyBytes(self: MigrationMemberSizes) u64 {
        return self.page_count * self.page_size;
    }

    pub fn freeBytes(self: MigrationMemberSizes) u64 {
        return self.freelist_count * self.page_size;
    }
};

/// One file a migration would write: the main database or a bound store.
pub const MigrationPlanMember = struct {
    /// "main", "objects", "vectors" or "graphs"; static.
    role: []const u8,
    source_path: [:0]u8,
    destination_path: [:0]u8,
    destination_exists: bool = false,
    /// Null when the source member cannot be read.
    sizes: ?MigrationMemberSizes = null,

    fn deinit(self: *MigrationPlanMember, allocator: std.mem.Allocator) void {
        allocator.free(self.source_path);
        allocator.free(self.destination_path);
    }
};

/// One extension installed in the source main database.
pub const MigrationPlanExtension = struct {
    name: []u8,
    version: []u8,
    /// Shipped inside Zova itself, so no bundle is ever needed.
    bundled: bool,
    /// Null when the supplied registry satisfies the extension exactly as
    /// verification's open would; otherwise the error that open returns.
    availability: ?Error,

    fn deinit(self: *MigrationPlanExtension, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.version);
    }
};

/// What a migration would copy and whether its checks pass, produced without
/// creating or modifying anything. See `planMigrationSet`.
pub const MigrationPlan = struct {
    source_format: u32,
    target_format: u32,
    compatibility: FormatCompatibility,
    verify: bool,
    members: []MigrationPlanMember,
    /// Empty when the migration uses none: a format-16 source is copied as
    /// `Database.backupTo` does it.
    recovery_directory: [:0]u8,
    recovery_directory_exists: bool,
    extensions: []MigrationPlanExtension,
    preflight: MigrationPreflight,
    /// The first error a real migration would return from the checks the plan
    /// repeats, in the real migration's order; null when all pass. Disk space
    /// and the copy itself are not part of it.
    failure: ?Error,

    /// Bytes the copy writes across every member, before format steps run.
    pub fn copyBytes(self: MigrationPlan) u64 {
        var total: u64 = 0;
        for (self.members) |member| {
            if (member.sizes) |sizes| total += sizes.copyBytes();
        }
        return total;
    }

    pub fn deinit(self: *MigrationPlan, allocator: std.mem.Allocator) void {
        for (self.members) |*member| member.deinit(allocator);
        allocator.free(self.members);
        for (self.extensions) |*item| item.deinit(allocator);
        allocator.free(self.extensions);
        allocator.free(self.recovery_directory);
        self.* = undefined;
    }
};

/// Plan a migration with the same classification, binding collection,
/// destination naming and preflight code `migrateDatabaseInternal` runs, but
/// read-only: no destination, sibling, staging file or recovery directory is
/// created and the source is never written. Path and source-existence errors
/// are returned; every later check is recorded in `failure`.
///
/// The source is not locked, so the plan describes the set as it is now.
/// `check_source` opens a format-16 source without CWAL as the migration
/// would, and is null when that migration is refused (`converts_to_cwal`).
pub fn planMigrationSet(
    allocator: std.mem.Allocator,
    source_path: [:0]const u8,
    destination_path: [:0]const u8,
    verify: bool,
    registry: Registry,
    bundled_registry: Registry,
    check_source: ?*const fn ([:0]const u8, Registry) Error!void,
) Error!MigrationPlan {
    if (!isZovaPath(source_path)) return error.NotZovaPath;
    if (!isZovaPath(destination_path)) return error.NotZovaPath;
    try ensureSourcePathExists(source_path);
    const access = try sourceAccess(source_path);
    var failure: ?Error = null;
    if (access == .immutable) {
        requireCwal1Source(source_path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => failure = err,
        };
        if (failure == null) requireEmptyWal(source_path) catch |err| {
            failure = err;
        };
    }
    const info = try classifyMigrationSource(source_path, access);
    if (info.compatibility == .current and access == .read_only) if (check_source) |check| {
        return planWithoutCwal(allocator, source_path, destination_path, info, verify, registry, bundled_registry, check);
    };

    requireMigratable(info.compatibility) catch |err| {
        if (failure == null) failure = err;
    };
    // As `SourceLocks.lockLegacy` refuses it, here and before the preflight.
    if (failure == null and access == .read_only and isReadOnlyWal(source_path)) failure = error.ReadOnly;

    var bindings: [3]MigrateBindingPlan = undefined;
    var binding_count: usize = 0;
    defer for (bindings[0..binding_count]) |*binding| binding.deinit(allocator);
    var bindings_collected = true;
    collectMigrationBindings(allocator, source_path, access, &bindings, &binding_count) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            bindings_collected = false;
            if (failure == null) failure = err;
        },
    };

    var members: std.ArrayList(MigrationPlanMember) = .empty;
    defer {
        for (members.items) |*member| member.deinit(allocator);
        members.deinit(allocator);
    }
    try members.ensureTotalCapacity(allocator, 1 + binding_count);
    {
        const source = try allocator.dupeSentinel(u8, source_path, 0);
        errdefer allocator.free(source);
        const destination = try allocator.dupeSentinel(u8, destination_path, 0);
        members.appendAssumeCapacity(.{ .role = "main", .source_path = source, .destination_path = destination });
    }
    for (bindings[0..binding_count]) |*binding| {
        const source = try allocator.dupeSentinel(u8, binding.store_path, 0);
        errdefer allocator.free(source);
        const destination = try migrationSiblingPath(allocator, destination_path, binding.suffix);
        members.appendAssumeCapacity(.{ .role = binding.suffix, .source_path = source, .destination_path = destination });
    }
    for (members.items) |*member| member.sizes = readMemberSizes(member.source_path, access) catch null;
    if (access == .immutable and failure == null) {
        for (bindings[0..binding_count]) |binding| requireEmptyWal(binding.store_path) catch |err| {
            if (failure == null) failure = err;
        };
    }

    // Destination checks in the real migration's order: main, the recovery
    // directory, then each sibling.
    const recovery_directory = try @import("migration_publication.zig").recoveryDirectoryPath(allocator, destination_path);
    errdefer allocator.free(recovery_directory);
    const recovery_directory_exists = pathExists(recovery_directory);
    for (members.items, 0..) |*member, index| {
        copy_files.checkName(member.destination_path, if (index == 0) null else destination_path) catch |err| {
            if (err == error.OutOfMemory) return err;
            member.destination_exists = pathExists(member.destination_path);
            if (failure == null) failure = err;
        };
        if (index == 0 and recovery_directory_exists and failure == null) failure = error.DestinationExists;
        if (index == 0 and failure == null) @import("filesystem.zig").requireWritableLocal(member.destination_path) catch |err| {
            failure = err;
        };
        if (converts_to_cwal and failure == null) @import("filesystem.zig").requireNewCwal(member.destination_path, if (index == 0) .main else .store) catch |err| {
            failure = err;
        };
    }

    var preflight: MigrationPreflight = .skipped;
    const locked = access == .immutable or for (bindings[0..binding_count]) |binding| {
        if (isReadOnlyWal(binding.store_path)) break false;
    } else true;
    if (info.compatibility == .migratable and bindings_collected and !locked) {
        preflight = .failed;
        if (failure == null) failure = error.ReadOnly;
    } else if (info.compatibility == .migratable and bindings_collected) {
        if (preflightMigrationSet(source_path, access, info.format_version, bindings[0..binding_count])) |_| {
            preflight = .passed;
        } else |err| {
            if (err == error.OutOfMemory) return err;
            preflight = .failed;
            if (failure == null) failure = err;
        }
    }

    const extensions = try planExtensions(allocator, source_path, access, registry, bundled_registry, verify, &failure);
    errdefer {
        for (extensions) |*item| item.deinit(allocator);
        allocator.free(extensions);
    }
    const member_slice = try members.toOwnedSlice(allocator);

    return .{
        .source_format = info.format_version,
        .target_format = parseFormatVersion(format_version) orelse unreachable,
        .compatibility = info.compatibility,
        .verify = verify,
        .members = member_slice,
        .recovery_directory = recovery_directory,
        .recovery_directory_exists = recovery_directory_exists,
        .extensions = extensions,
        .preflight = preflight,
        .failure = failure,
    };
}

/// `planMigrationSet` for a format-16 source without CWAL, with the checks
/// of `migrateWithoutCwal` in their order.
fn planWithoutCwal(
    allocator: std.mem.Allocator,
    source_path: [:0]const u8,
    destination_path: [:0]const u8,
    info: DatabaseFormatInfo,
    verify: bool,
    registry: Registry,
    bundled_registry: Registry,
    check_source: *const fn ([:0]const u8, Registry) Error!void,
) Error!MigrationPlan {
    const filesystem = @import("filesystem.zig");
    var failure: ?Error = null;
    filesystem.requireWritableLocal(destination_path) catch |err| {
        failure = err;
    };
    if (failure == null) filesystem.requireNewCwal(destination_path, .main) catch |err| {
        failure = err;
    };
    var rows: bound_stores.BoundStoreRows = .{};
    defer rows.deinit(std.heap.c_allocator);
    {
        var raw = try openMigrationSource(source_path, .read_only);
        defer raw.deinit();
        rows = bound_stores.loadBoundStoreRows(std.heap.c_allocator, &raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // `check_source` meets it, too.
            else => .{},
        };
    }

    var preflight: MigrationPreflight = .passed;
    // As `SourceLocks` reports it.
    const missing = for (rows.items) |row| {
        if (!pathExists(row.path)) break true;
    } else false;
    const writable = for (rows.items) |row| {
        if (!filesystem.isWritable(row.path)) break false;
    } else filesystem.isWritable(source_path);
    if (if (missing) error.BoundStoreNotFound else if (!writable) error.ReadOnly else check_source(source_path, registry)) |_| {} else |err| {
        if (err == error.OutOfMemory) return err;
        preflight = .failed;
        if (failure == null) failure = err;
    }

    var members: std.ArrayList(MigrationPlanMember) = .empty;
    defer {
        for (members.items) |*member| member.deinit(allocator);
        members.deinit(allocator);
    }
    try members.ensureTotalCapacity(allocator, 1 + rows.items.len);
    for (0..1 + rows.items.len) |index| {
        const row = if (index == 0) null else &rows.items[index - 1];
        const source = try allocator.dupeSentinel(u8, if (row) |store| store.path else source_path, 0);
        errdefer allocator.free(source);
        const destination = if (row) |store|
            try copy_files.storePath(allocator, destination_path, store.kind, store.name)
        else
            try allocator.dupeSentinel(u8, destination_path, 0);
        members.appendAssumeCapacity(.{
            .role = if (row) |store| switch (store.kind) {
                inline else => |kind| @tagName(kind) ++ "s",
            } else "main",
            .source_path = source,
            .destination_path = destination,
        });
        const member = &members.items[index];
        member.sizes = readMemberSizes(member.source_path, .read_only) catch null;
        copy_files.checkName(destination, if (row == null) null else destination_path) catch |err| {
            if (err == error.OutOfMemory) return err;
            member.destination_exists = pathExists(destination);
            if (failure == null) failure = err;
        };
    }

    const extensions = try planExtensions(allocator, source_path, .read_only, registry, bundled_registry, verify, &failure);
    errdefer {
        for (extensions) |*item| item.deinit(allocator);
        allocator.free(extensions);
    }
    const recovery_directory = try allocator.dupeSentinel(u8, "", 0);
    errdefer allocator.free(recovery_directory);
    return .{
        .source_format = info.format_version,
        .target_format = info.format_version,
        .compatibility = .migratable,
        .verify = verify,
        .members = try members.toOwnedSlice(allocator),
        .recovery_directory = recovery_directory,
        .recovery_directory_exists = false,
        .extensions = extensions,
        .preflight = preflight,
        .failure = failure,
    };
}

/// Report every installed extension against the supplied registry. Verification
/// opens the migrated main with that registry, so with `verify` an unavailable
/// extension is a migration failure; without it no extension code is loaded.
fn planExtensions(
    allocator: std.mem.Allocator,
    source_path: [:0]const u8,
    access: SourceAccess,
    registry: Registry,
    bundled_registry: Registry,
    verify: bool,
    failure: *?Error,
) Error![]MigrationPlanExtension {
    var raw = try openMigrationSource(source_path, access);
    defer raw.deinit();
    var installed = extension_impl.listInstalled(allocator, &raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (failure.* == null) failure.* = err;
            return allocator.alloc(MigrationPlanExtension, 0);
        },
    };
    defer installed.deinit(allocator);

    const registry_error: ?Error = if (registry.validate()) |_| null else |err| err;
    var result: std.ArrayList(MigrationPlanExtension) = .empty;
    errdefer {
        for (result.items) |*item| item.deinit(allocator);
        result.deinit(allocator);
    }
    try result.ensureTotalCapacity(allocator, installed.items.len);
    for (installed.items) |item| {
        const availability: ?Error = registry_error orelse
            if (extension_impl.ensureAvailable(registry, item)) |_| null else |err| err;
        if (verify and availability != null and failure.* == null) failure.* = availability;
        const name = try allocator.dupe(u8, item.name);
        errdefer allocator.free(name);
        const version_text = try allocator.dupe(u8, item.version);
        result.appendAssumeCapacity(.{
            .name = name,
            .version = version_text,
            .bundled = bundled_registry.find(item.name) != null,
            .availability = availability,
        });
    }
    return result.toOwnedSlice(allocator);
}

fn readMemberSizes(path: [:0]const u8, access: SourceAccess) Error!MigrationMemberSizes {
    var db = try openMigrationSource(path, access);
    defer db.deinit();
    return .{
        .page_size = try pragmaCount(&db, "pragma page_size"),
        .page_count = try pragmaCount(&db, "pragma page_count"),
        .freelist_count = try pragmaCount(&db, "pragma freelist_count"),
    };
}

fn pragmaCount(db: *sqlite.Database, sql: [:0]const u8) Error!u64 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    if ((try stmt.step()) != .row) return error.NotZovaDatabase;
    const value = stmt.columnInt64(0);
    if (value < 0) return error.NotZovaDatabase;
    return @intCast(value);
}

fn pathExists(path: []const u8) bool {
    const io = defaultIo();
    if (std.fs.path.isAbsolute(path)) {
        std.Io.Dir.accessAbsolute(io, path, .{}) catch return false;
        return true;
    }
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}
