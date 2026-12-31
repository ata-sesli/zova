//! Shared CLI database, SQLite, validation, and formatting primitives.

const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova");
const sqlite = zova.sqlite;

const CommandContext = @import("types.zig").CommandContext;
const integrity = @import("integrity.zig");

pub const ExitCode = struct {
    pub const ok: u8 = 0;
    pub const unexpected: u8 = 1;
    pub const usage: u8 = 2;
    pub const open: u8 = 3;
    pub const check_failed: u8 = 4;
};

pub const cli_json_version = 1;

pub const default_list_limit = 10;

pub const max_list_limit = 100;

/// Tests set this to run once a command has made its change (or has failed to
/// make it), before the command reads the database again for its report.
pub var report_hook: ?*const fn () void = null;

pub fn beforeReport() void {
    if (@import("builtin").is_test) if (report_hook) |hook| hook();
}

/// Tests set this to let something happen between two of the reads that a
/// report takes its numbers from: another handle's commit, or an error in the
/// handle that reads.
pub var read_hook: ?*const fn (*zova.Database) void = null;

pub fn betweenReads(db: *zova.Database) void {
    if (@import("builtin").is_test) if (read_hook) |hook| hook(db);
}

/// Whether nothing is at `path`, or its directory is not there either: a
/// store that a salvage leaves out for that reason (#630).
/// Whether salvage leaves out the store at `path`: it has no file, or the
/// system does not say whether it has one (`isUnknownFile`).
pub fn isMissingFile(path: []const u8) bool {
    std.Io.Dir.cwd().access(defaultIo(), path, .{}) catch return true;
    return false;
}

/// Every call on `path` fails, as on a disk that failed and is still mounted
/// (#922).
pub fn isUnknownFile(path: []const u8) bool {
    std.Io.Dir.cwd().access(defaultIo(), path, .{}) catch |err| return err != error.FileNotFound;
    return false;
}

pub fn defaultIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn openDatabase(ctx: CommandContext, path: [:0]const u8) zova.Error!zova.Database {
    return zova.Database.openWithExtensions(path, ctx.registry);
}

/// Open a database for a command that only reads it. Every database opens
/// read-only, so the command runs beside the application's writers and never
/// takes a writer slot or a write lock from them (#299).
pub fn openInspectionDatabase(ctx: CommandContext, path: [:0]const u8) zova.Error!zova.Database {
    return openDatabaseWithOptions(ctx, path, .{ .read_only = true });
}

/// Open a database for `info`, `doctor` and `salvage`. They also read a database
/// without the cross-file commit protocol, which `open` refuses (#687):
/// `protocol` is what the raw probe read.
pub fn openReportedDatabase(ctx: CommandContext, path: [:0]const u8, protocol: ?zova.CommitProtocolProbe) zova.Error!zova.Database {
    return openInspectionDatabase(ctx, path) catch |err| {
        if (err != error.MigrationRequired or protocol != .plain_wal) return err;
        return zova.Database.openForExtensionInspectionWithExtensions(path, .{}, ctx.registry);
    };
}

/// Whether this handle's set uses the cross-file commit protocol. Not a
/// handle that `openReportedDatabase` or `salvage` opened outside it.
pub fn usesCwal(db: *const zova.Database) bool {
    return db.cwal_conn != null or db.immutable_cwal;
}

/// On a CWAL set, start one read of every member, so the checks that follow
/// see the members at one commit; end it with `endInspectionRead`. Other
/// sets need no read: false.
pub fn beginInspectionRead(db: *zova.Database) zova.Error!bool {
    if (!usesCwal(db)) return false;
    // A check that finds a page it cannot read must not stop the others.
    db.sqlite_db.readOnWhenDropped();
    try db.begin();
    return true;
}

/// Whether `db` still has the transaction that its reads began in. SQLite ends
/// it when a file cannot be read (EIO): what is read afterwards is a read of
/// its own again.
// badbox-ignore zig/autocommit-is-not-idle: a read-only handle has no write to be running
pub fn holdsRead(db: *const zova.Database) bool {
    return zova.sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) == 0;
}

/// The line of a text report whose `command` could not hold one read.
pub fn writeOneMomentText(writer: *std.Io.Writer, command: []const u8, one_moment: bool) !void {
    if (one_moment) return;
    try writer.print("one_moment: false ({s} could not hold one read of the source; if another program committed meanwhile, this may mix the states before and after that commit)\n", .{command});
}

pub fn endInspectionRead(db: *zova.Database, owns_read: bool) void {
    if (owns_read) db.rollback() catch {};
}

pub fn openDatabaseWithOptions(ctx: CommandContext, path: [:0]const u8, options: zova.OpenOptions) zova.Error!zova.Database {
    return zova.Database.openWithOptionsAndExtensions(path, options, ctx.registry);
}

pub fn lowerHex32(dest: *[32]u8, bytes: *const [16]u8) void {
    const alphabet = "0123456789abcdef";
    for (bytes.*, 0..) |byte, index| {
        dest[index * 2] = alphabet[byte >> 4];
        dest[index * 2 + 1] = alphabet[byte & 0x0f];
    }
}

pub fn isExtensionHealthError(err: anyerror) bool {
    return switch (err) {
        error.ExtensionInvalid,
        error.ExtensionIncompatible,
        error.ExtensionUnavailable,
        error.ExtensionUntrusted,
        error.ExtensionLoadFailed,
        => true,
        else => false,
    };
}

pub fn isZovaPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".zova");
}

pub fn isValidCliVectorName(name: []const u8) bool {
    if (name.len == 0 or name.len > 255) return false;
    if (!std.unicode.utf8ValidateSlice(name)) return false;
    return !startsWithZovaPrefix(name);
}

pub fn isValidCliExtensionName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (startsWithZovaPrefix(name)) return false;
    for (name) |byte| {
        const ok = (byte >= 'A' and byte <= 'Z') or
            (byte >= 'a' and byte <= 'z') or
            (byte >= '0' and byte <= '9') or
            byte == '_' or byte == '.' or byte == ':' or byte == '-';
        if (!ok) return false;
    }
    return true;
}

pub fn startsWithZovaPrefix(name: []const u8) bool {
    const prefix = "_zova_";
    if (name.len < prefix.len) return false;
    for (prefix, 0..) |expected, index| {
        if (std.ascii.toLower(name[index]) != expected) return false;
    }
    return true;
}

pub fn lowerHexAlloc(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const digits = "0123456789abcdef";
    const out = try allocator.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |byte, index| {
        out[index * 2] = digits[@intCast(byte >> 4)];
        out[index * 2 + 1] = digits[@intCast(byte & 0x0f)];
    }
    return out;
}

pub fn graphTargetTypeText(target_type: zova.GraphTargetType) []const u8 {
    return switch (target_type) {
        .none => "none",
        .record => "record",
        .object => "object",
        .object_chunk => "object_chunk",
        .vector => "vector",
        .entity => "entity",
        .fact => "fact",
        .concept => "concept",
        .external => "external",
    };
}

pub fn graphTargetTypeFromText(text: []const u8) ?zova.GraphTargetType {
    if (std.mem.eql(u8, text, "none")) return .none;
    if (std.mem.eql(u8, text, "record")) return .record;
    if (std.mem.eql(u8, text, "object")) return .object;
    if (std.mem.eql(u8, text, "object_chunk")) return .object_chunk;
    if (std.mem.eql(u8, text, "vector")) return .vector;
    if (std.mem.eql(u8, text, "entity")) return .entity;
    if (std.mem.eql(u8, text, "fact")) return .fact;
    if (std.mem.eql(u8, text, "concept")) return .concept;
    if (std.mem.eql(u8, text, "external")) return .external;
    return null;
}

pub fn graphDirectionText(direction: zova.GraphNeighborDirection) []const u8 {
    return switch (direction) {
        .outgoing => "outgoing",
        .incoming => "incoming",
    };
}

pub fn fileSize(path: [:0]const u8) u64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    return @intCast(stat.size);
}

pub fn fileSizeWithSuffix(allocator: std.mem.Allocator, path: [:0]const u8, suffix: []const u8) !u64 {
    const joined_raw = try std.mem.concat(allocator, u8, &.{ path, suffix });
    defer allocator.free(joined_raw);
    const joined = try allocator.dupeSentinel(u8, joined_raw, 0);
    defer allocator.free(joined);
    return fileSize(joined);
}

/// SQLite `quick_check` of main and of every attached bound store. After a
/// failure, `takeCheckDetail` names the file.
pub fn quickCheck(allocator: std.mem.Allocator, db: *zova.Database) !void {
    return quickCheckFiles(allocator, db, null);
}

/// `quickCheck` for salvage, which copies nothing out of a store's
/// `_zova_meta`: a store passes if that table is damaged and every other one
/// is sound (#466). Its slot is then set in `failed`: SQLite reads a stale
/// page of another table as a sound one, and only the check of the whole file
/// can notice it, which that damage makes fail anyway.
pub fn salvageQuickCheck(allocator: std.mem.Allocator, db: *zova.Database, failed: *StoreSlots) !void {
    return quickCheckFiles(allocator, db, failed);
}

/// Bound stores by slot.
pub const StoreSlots = std.StaticBitSet(zova.max_bound_store_slot + 1);

fn quickCheckFiles(allocator: std.mem.Allocator, db: *zova.Database, passed_failing: ?*StoreSlots) !void {
    check_detail.err = null;
    quickCheckSchema(db, "main", null) catch |err| {
        check_detail.set(err, "the main database");
        return err;
    };
    var stores = try db.listStoresWithoutEpochs(allocator);
    defer stores.deinit(allocator);
    for (stores.items) |*store| {
        const schema = store.schema();
        quickCheckSchema(db, schema.sqliteName(), null) catch |err| {
            if (passed_failing) |slots| if (onlyMetadataFails(db, schema.sqliteName())) {
                if (!(builtin.is_test and salvage_accepts_any_fault)) slots.set(@intCast(store.slot));
                continue;
            };
            var buffer: [std.fs.max_path_bytes + 100]u8 = undefined;
            check_detail.set(err, std.fmt.bufPrint(&buffer, "the {s} \"{s}\" ({s})", .{ store.kind.role(), store.name, store.path }) catch store.name);
            return err;
        };
    }
}

/// Whether `_zova_meta` itself is damaged, and every other table of the store
/// is sound. A failed check that no single table explains is damage of the
/// file, such as a page that two tables use or none does.
fn onlyMetadataFails(db: *zova.Database, schema: []const u8) bool {
    if (!(builtin.is_test and salvage_accepts_any_fault)) {
        if (quickCheckSchema(db, schema, "_zova_meta")) |_| return false else |err| switch (err) {
            error.CheckFailed, error.Corrupt => {},
            else => return false,
        }
    }
    var sql_buffer: [256]u8 = undefined;
    const sql = std.fmt.bufPrintSentinel(&sql_buffer, "select name from \"{s}\".sqlite_schema where type = 'table' and rootpage > 0 and name <> '_zova_meta'", .{schema}, 0) catch return false;
    var tables = db.prepare(sql) catch return false;
    defer tables.deinit();
    while ((tables.step() catch return false) == .row) quickCheckSchema(db, schema, tables.columnText(0)) catch return false;
    return true;
}

/// Test mutation: salvage also accepts a store of which only the check of the
/// whole file fails, and reports none that it accepts.
pub var salvage_accepts_any_fault = false;

/// Where the last `quickCheck` failed, for the message.
threadlocal var check_detail: struct {
    err: ?anyerror = null,
    buffer: [std.fs.max_path_bytes + 128]u8 = undefined,
    len: usize = 0,

    fn set(self: *@This(), err: anyerror, place: []const u8) void {
        const text = std.fmt.bufPrint(&self.buffer, "in {s}", .{place}) catch return;
        self.len = text.len;
        self.err = err;
    }
} = .{};

/// The file in which the last `quickCheck` failed with `err`.
pub fn takeCheckDetail(err: anyerror) ?[]const u8 {
    if ((check_detail.err orelse return null) != err) return null;
    check_detail.err = null;
    return check_detail.buffer[0..check_detail.len];
}

fn hasAttachedSchema(db: *zova.Database, comptime schema: []const u8) bool {
    var stmt = db.prepare("select 1 from " ++ schema ++ ".sqlite_master limit 1") catch return false;
    defer stmt.deinit();
    return true;
}

/// `table`: only that table and its indexes. The order of a table that only
/// the application knows is no failure: `check --deep` reports it.
fn quickCheckSchema(db: *zova.Database, schema: []const u8, table: ?[]const u8) !void {
    // The pragma takes a table, and stops after 100 findings, or their number.
    var buffer: [256]u8 = undefined;
    var stmt = try db.prepare(if (table != null)
        "select quick_check from pragma_quick_check(?1, ?2)"
    else
        try std.fmt.bufPrintSentinel(&buffer, "pragma \"{s}\".quick_check({d})", .{ schema, std.math.maxInt(c_int) }, 0));
    defer stmt.deinit();
    if (table) |name| {
        try stmt.bindText(1, name);
        try stmt.bindText(2, schema);
    }
    var findings: usize = 0;
    // SQLite repeats the finding for each row of the table.
    var last: [512]u8 = undefined;
    var last_len: usize = 0;
    while ((try stmt.step()) == .row) {
        const finding = stmt.columnText(0);
        if (std.mem.eql(u8, finding, "ok")) continue;
        findings += 1;
        if (table != null and findings == 100) return error.CheckFailed;
        if (std.mem.eql(u8, finding, last[0..last_len])) continue;
        const unordered = integrity.keyOrderTable(finding) orelse return error.CheckFailed;
        if (!try integrity.keyOrderReplaceable(&db.sqlite_db, schema, unordered)) return error.CheckFailed;
        last_len = if (finding.len <= last.len) finding.len else 0;
        @memcpy(last[0..last_len], finding[0..last_len]);
    }
}

pub fn quoteSqlIdentifierAlloc(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    var quote_count: usize = 0;
    for (name) |byte| {
        if (byte == '"') quote_count += 1;
    }

    const out = try allocator.alloc(u8, name.len + quote_count + 2);
    var index: usize = 0;
    out[index] = '"';
    index += 1;
    for (name) |byte| {
        out[index] = byte;
        index += 1;
        if (byte == '"') {
            out[index] = '"';
            index += 1;
        }
    }
    out[index] = '"';
    return out;
}

/// One place that holds data of a kind: a bound store, or main's own
/// tables while no store of that kind is bound (`Database.kindViews`).
pub fn StorePlace(comptime View: type) type {
    return struct {
        const Self = @This();

        view: View,
        prefix_buf: [96]u8 = undefined,
        prefix_len: usize = 0,
        /// Where the store's name starts in `prefix_buf`, or 0 for a
        /// `default` store and for main.
        name_start: usize = 0,

        /// The schema name and a dot, for qualifying private table names.
        pub fn prefix(self: *const Self) []const u8 {
            return self.prefix_buf[0..self.prefix_len];
        }

        /// The bound store's name, or null for main's own tables.
        pub fn name(self: *const Self) ?[]const u8 {
            if (self.view.slot == 0) return null;
            if (self.name_start == 0) return "default";
            return self.prefix_buf[self.name_start .. self.prefix_len - 1];
        }
    };
}

/// Every place that holds data of `View`'s kind, in slot order, written to
/// `buffer`.
pub fn storePlaces(
    comptime View: type,
    db: *zova.Database,
    buffer: *[zova.max_bound_store_slot]StorePlace(View),
) ![]StorePlace(View) {
    const kind: zova.StoreKind = switch (View) {
        zova.ObjectStoreView => .object,
        zova.VectorStoreView => .vector,
        zova.GraphStoreView => .graph,
        else => @compileError("storePlaces takes a store view type"),
    };
    var views: [zova.max_bound_store_slot]View = undefined;
    const found = db.kindViews(View, &views);
    for (found, buffer[0..found.len]) |view, *place| {
        const schema = try view.storageSchema();
        const schema_name = schema.sqliteName();
        place.* = .{ .view = view };
        place.prefix_len = (try std.fmt.bufPrint(&place.prefix_buf, "{s}.", .{schema_name})).len;
        // A store is attached as `<kind>_store` when named `default` and
        // `<kind>_store_<name>` otherwise.
        const default_schema = kind.role();
        if (view.slot != 0 and schema_name.len > default_schema.len) place.name_start = default_schema.len + 1;
    }
    return buffer[0..found.len];
}

/// The place `--store NAME` reads (#299): the bound store `name` of
/// `View`'s kind, or main's own tables while no store of the kind is bound
/// and `name` is `default`. A null `name` is `default`.
/// `BoundStoreNotFound` when no such place exists.
pub fn namedStorePlace(comptime View: type, db: *zova.Database, name: ?[]const u8) !StorePlace(View) {
    const wanted = name orelse "default";
    var buffer: [zova.max_bound_store_slot]StorePlace(View) = undefined;
    for (try storePlaces(View, db, &buffer)) |place| {
        if (std.mem.eql(u8, place.name() orelse "default", wanted)) return place;
    }
    return error.BoundStoreNotFound;
}

pub fn diagnosticGraphSchemaPrefix(db: *zova.Database) []const u8 {
    return if (hasAttachedSchema(db, "graph_store")) "graph_store." else "";
}

/// Read a non-negative count or sum. Only sums of stored object and chunk sizes
/// can be negative, and only when those private rows are damaged.
pub fn scalarU64(db: *zova.Database, sql: [:0]const u8) !u64 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    return switch (try stmt.step()) {
        .row => std.math.cast(u64, stmt.columnInt64(0)) orelse error.ObjectCorrupt,
        .done => 0,
    };
}

/// `schema`: the store's schema name in `db`, a plain identifier.
pub fn sqliteMetaValueAlloc(allocator: std.mem.Allocator, db: *sqlite.Database, schema: []const u8, key: []const u8) !?[]u8 {
    var sql_buffer: [128]u8 = undefined;
    const sql = std.fmt.bufPrintSentinel(&sql_buffer, "select value from \"{s}\"._zova_meta where key = ?", .{schema}, 0) catch unreachable;
    var stmt = try db.prepare(sql);
    defer stmt.deinit();

    try stmt.bindText(1, key);
    return switch (try stmt.step()) {
        .done => null,
        .row => try allocator.dupe(u8, stmt.columnText(0)),
    };
}

pub fn scalarTextAlloc(allocator: std.mem.Allocator, db: *zova.Database, sql: [:0]const u8) ![]u8 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    return switch (try stmt.step()) {
        .row => try allocator.dupe(u8, stmt.columnText(0)),
        .done => try allocator.dupe(u8, ""),
    };
}
