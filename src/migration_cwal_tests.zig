//! 2.0 migrate (#297): 1.x sources, including Zova 1.6.0 cwal-1 sets, to a
//! format-16 destination that is CWAL by default or plain WAL on request; and
//! format-16 sources without CWAL to a CWAL destination (#687).
//!
//! Every test copies retained fixtures into a temporary directory. Sources
//! must stay byte-identical, and a cwal-1 source gains no `-wal`.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");

const Database = zova.Database;
const CommitProtocol = Database.CommitProtocol;

const fixture_dir = "tests/fixtures";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Store = struct { role: []const u8, suffix: []const u8, epoch_key: []const u8 };
const objects: Store = .{ .role = "object_store", .suffix = "objects", .epoch_key = "object_epoch" };
const vectors: Store = .{ .role = "vector_store", .suffix = "vectors", .epoch_key = "vector_epoch" };
const graphs: Store = .{ .role = "graph_store", .suffix = "graphs", .epoch_key = "graph_epoch" };

const Source = struct {
    /// Fixture stem: `<stem>.zova` is main, `<stem>.<suffix>.zova` a store.
    stem: []const u8,
    stores: []const Store = &.{},
    cwal1: bool = false,
};

const accepted_sources = [_]Source{
    .{ .stem = "format-15" },
    .{ .stem = "format-15-wal" },
    .{ .stem = "format-14" },
    .{ .stem = "bound-main-format-15", .stores = &.{ objects, vectors, graphs } },
    .{ .stem = "bound-wal-format-15", .stores = &.{ objects, vectors, graphs } },
    .{ .stem = "bound-main-format-14", .stores = &.{ objects, vectors, graphs } },
    .{ .stem = "cwal1-one", .cwal1 = true },
    .{ .stem = "cwal1-clean", .stores = &.{ objects, vectors }, .cwal1 = true },
};

const Set = struct {
    dir: []const u8,
    main: [:0]const u8,
    destination: [:0]const u8,
    /// Every source file: main, its stores and any `-wal` copied with them.
    files: std.ArrayList([:0]const u8) = .empty,
    hashes: std.ArrayList([32]u8) = .empty,

    fn deinit(self: *Set) void {
        const allocator = std.testing.allocator;
        for (self.files.items) |file| allocator.free(file);
        self.files.deinit(allocator);
        self.hashes.deinit(allocator);
        allocator.free(self.dir);
        allocator.free(self.main);
        allocator.free(self.destination);
    }

    fn snapshot(self: *Set) !void {
        self.hashes.clearRetainingCapacity();
        for (self.files.items) |file| try self.hashes.append(std.testing.allocator, try fileSha256(file));
    }

    fn expectUnchanged(self: *Set) !void {
        for (self.files.items, self.hashes.items) |file, expected| {
            const actual = try fileSha256(file);
            if (!std.mem.eql(u8, &expected, &actual)) {
                std.debug.print("source file changed: {s}\n", .{file});
                return error.TestUnexpectedResult;
            }
        }
    }
};

fn fileSha256(path: []const u8) ![32]u8 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io(), path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io(), path, .{}) catch return false;
    return true;
}

fn copyFixture(set: *Set, name: []const u8) !void {
    const allocator = std.testing.allocator;
    const from = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ fixture_dir, name });
    defer allocator.free(from);
    const to = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ set.dir, name }, 0);
    errdefer allocator.free(to);
    try std.Io.Dir.cwd().copyFile(from, std.Io.Dir.cwd(), to, io(), .{});
    try set.files.append(allocator, to);
}

/// Copy a fixture set into `<tmp>/<label>/`. Store rows record bare sibling
/// names, so they are pointed at the copies, as the existing migration tests
/// do; a set with WAL frames is left as it is (a plain connection would
/// checkpoint them), which is fine for the sets that are refused.
fn setUp(tmp: *std.testing.TmpDir, label: []const u8, source: Source, wal_files: []const []const u8) !Set {
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path[0..], label });
    errdefer allocator.free(dir);
    try std.Io.Dir.cwd().createDirPath(io(), dir);
    var set: Set = .{
        .dir = dir,
        .main = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}.zova", .{ dir, source.stem }, 0),
        .destination = try std.fmt.allocPrintSentinel(allocator, "{s}/migrated.zova", .{dir}, 0),
    };
    errdefer set.deinit();

    var name_buffer: [256]u8 = undefined;
    try copyFixture(&set, try std.fmt.bufPrint(&name_buffer, "{s}.zova", .{source.stem}));
    for (source.stores) |store| {
        try copyFixture(&set, try std.fmt.bufPrint(&name_buffer, "{s}.{s}.zova", .{ source.stem, store.suffix }));
    }
    for (wal_files) |name| try copyFixture(&set, name);

    if (source.stores.len != 0 and wal_files.len == 0) {
        var raw = try sqlite.Database.open(set.main);
        defer raw.deinit();
        for (source.stores) |store| {
            var update = try raw.prepare("update _zova_bound_stores set path = ?1 where role = ?2");
            defer update.deinit();
            var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
            try update.bindText(1, try std.fmt.bufPrint(&path_buffer, "{s}/{s}.{s}.zova", .{ dir, source.stem, store.suffix }));
            try update.bindText(2, store.role);
            _ = try update.step();
        }
    }
    try set.snapshot();
    return set;
}

fn scalarText(db: *Database, sql: [:0]const u8, buffer: []u8) ![]const u8 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    const text = stmt.columnText(0);
    @memcpy(buffer[0..text.len], text);
    return buffer[0..text.len];
}

fn expectDestination(set: *Set, source: Source, protocol: CommitProtocol) !void {
    // The staged set was enabled with plain SQLite: no WAL content and no
    // CWAL sidecar beside the published files until the first open.
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "-wal", "-shm", "-cwal-writer", "-cwal-gate" }) |suffix| {
        const sidecar = try std.fmt.bufPrint(&path_buffer, "{s}{s}", .{ set.destination, suffix });
        if (exists(sidecar)) {
            std.debug.print("unexpected destination sidecar {s}\n", .{sidecar});
            return error.TestUnexpectedResult;
        }
    }

    const info = try zova.probeDatabaseFormat(set.destination);
    try std.testing.expectEqual(@as(u32, 16), info.format_version);
    try std.testing.expectEqual(zova.FormatCompatibility.current, info.compatibility);

    var db = try Database.open(set.destination);
    defer db.deinit();
    const expected: CommitProtocol = if (cwal_set.available) protocol else .plain_wal;
    try std.testing.expectEqual(expected, db.commitProtocol());

    var text_buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("ok", try scalarText(&db, "pragma main.quick_check", &text_buffer));
    try std.testing.expectEqualStrings("wal", try scalarText(&db, "pragma main.journal_mode", &text_buffer));
    try std.testing.expectEqualStrings("0", try scalarText(&db, "select count(*) from _zova_meta where key = 'commit_protocol' and value = 'cwal-1'", &text_buffer));

    // Design A output: each binding row's epoch is its store's `<kind>_epoch`,
    // and the stores take slots 1, 2, 3 in kind order under the name `default`.
    for (source.stores, 1..) |store, slot| {
        var sql_buffer: [256]u8 = undefined;
        const row_sql = try std.fmt.bufPrintSentinel(&sql_buffer, "select name || '/' || slot || '/' || epoch from _zova_bound_stores where role = '{s}'", .{store.role}, 0);
        var row_buffer: [64]u8 = undefined;
        const row = try scalarText(&db, row_sql, &row_buffer);
        const store_sql = try std.fmt.bufPrintSentinel(&sql_buffer, "select value from {s}._zova_meta where key = '{s}'", .{ store.role, store.epoch_key }, 0);
        var epoch_buffer: [32]u8 = undefined;
        const epoch = try scalarText(&db, store_sql, &epoch_buffer);
        var expected_buffer: [64]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected_buffer, "default/{d}/{s}", .{ slot, epoch }), row);
        const check_sql = try std.fmt.bufPrintSentinel(&sql_buffer, "pragma {s}.quick_check", .{store.role}, 0);
        try std.testing.expectEqualStrings("ok", try scalarText(&db, check_sql, &text_buffer));
    }
    // Every migrated subsystem is readable through the 2.0 handle.
    try std.testing.expectEqualStrings("3", try scalarText(&db, "select count(*) from user_documents", &text_buffer));
}

test "migrate accepts every 1.x source, including clean cwal-1 sets, as CWAL or plain WAL" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (accepted_sources) |source| {
        inline for (.{ CommitProtocol.cwal, CommitProtocol.plain_wal }) |protocol| {
            var set = try setUp(&tmp, source.stem ++ "-" ++ @tagName(protocol), source, &.{});
            defer set.deinit();
            const result = zova.migrateDatabase(set.main, set.destination, .{ .commit_protocol = protocol });
            if (source.cwal1 and !cwal_set.available) {
                try std.testing.expectError(error.UnsupportedZovaVersion, result);
            } else {
                result catch |err| {
                    std.debug.print("migrating {s} as {s} failed: {s}\n", .{ source.stem, @tagName(protocol), @errorName(err) });
                    return err;
                };
                try expectDestination(&set, source, protocol);
            }
            try set.expectUnchanged();
            // Immutable reads never create a WAL beside a cwal-1 source.
            if (source.cwal1) {
                var wal_buffer: [std.fs.max_path_bytes]u8 = undefined;
                try std.testing.expect(!exists(try std.fmt.bufPrint(&wal_buffer, "{s}-wal", .{set.main})));
            }
        }
    }
}

test "migrate refuses a torn cwal-1 set and leaves it unchanged" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source: Source = .{ .stem = "cwal1-torn", .stores = &.{ objects, vectors }, .cwal1 = true };
    var set = try setUp(&tmp, "torn", source, &.{ "cwal1-torn.zova-wal", "cwal1-torn.objects.zova-wal", "cwal1-torn.vectors.zova-wal" });
    defer set.deinit();

    inline for (.{ CommitProtocol.cwal, CommitProtocol.plain_wal }) |protocol| {
        try std.testing.expectError(error.NoMigrationPath, zova.migrateDatabase(set.main, set.destination, .{ .commit_protocol = protocol }));
    }
    try std.testing.expectEqual(zova.MigrationRefusal.unrecovered_cwal, zova.migrationRefusal(set.main).?);
    try std.testing.expectEqualStrings(
        "this CWAL set has unrecovered transactions; open it once with the Zova 1.6.0 build that created it (-Dexperimental-cwal), close it cleanly, then migrate",
        zova.MigrationRefusal.unrecovered_cwal.message(),
    );
    var plan = try zova.planMigration(std.testing.allocator, set.main, set.destination, .{}, zova.bundledExtensionRegistry());
    defer plan.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?zova.Error, error.NoMigrationPath), plan.failure);

    try set.expectUnchanged();
    try std.testing.expect(!exists(set.destination));
}

test "migrate refuses a cwal-1 set whose store alone has WAL content" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source: Source = .{ .stem = "cwal1-clean", .stores = &.{ objects, vectors }, .cwal1 = true };
    var set = try setUp(&tmp, "store-wal", source, &.{});
    defer set.deinit();
    var wal_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_wal = try std.fmt.bufPrintSentinel(&wal_buffer, "{s}/cwal1-clean.vectors.zova-wal", .{set.dir}, 0);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = store_wal, .data = "not empty" });
    try set.files.append(std.testing.allocator, try std.testing.allocator.dupeSentinel(u8, store_wal, 0));
    try set.snapshot();

    try std.testing.expectError(error.NoMigrationPath, zova.migrateDatabase(set.main, set.destination, .{}));
    try std.testing.expectEqual(zova.MigrationRefusal.unrecovered_cwal, zova.migrationRefusal(set.main).?);
    try set.expectUnchanged();
    try std.testing.expect(!exists(set.destination));
}

test "migrate holds off a cwal-1 set whose 1.6.0 writer is open" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set = try setUp(&tmp, "writer", .{ .stem = "cwal1-one", .cwal1 = true }, &.{});
    defer set.deinit();
    var lock_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const lock_path = try std.fmt.bufPrint(&lock_buffer, "{s}-cwal-writer", .{set.main});
    // A 1.6.0 writer handle holds this flock for its lifetime.
    const writer = try std.Io.Dir.cwd().createFile(io(), lock_path, .{ .read = true, .truncate = false });
    defer writer.close(io());
    try std.testing.expect(try writer.tryLock(io(), .exclusive));
    try std.testing.expectError(error.Busy, zova.migrateDatabase(set.main, set.destination, .{}));
    try std.testing.expect(!exists(set.destination));
    writer.unlock(io());
    try zova.migrateDatabase(set.main, set.destination, .{});
    try set.expectUnchanged();
}

test "migrate refuses a format-16 source that is already what it would write" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ CommitProtocol.cwal, CommitProtocol.plain_wal }) |protocol| {
        if (protocol == .cwal and !cwal_set.available) continue;
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/zova2-" ++ @tagName(protocol) ++ ".zova", .{tmp.sub_path[0..]}, 0);
        var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const destination = try std.fmt.bufPrintSentinel(&dest_buffer, ".zig-cache/tmp/{s}/zova2-" ++ @tagName(protocol) ++ "-out.zova", .{tmp.sub_path[0..]}, 0);
        {
            var db = try Database.create(path);
            defer db.deinit();
            if (cwal_set.available) try db.setCommitProtocol(protocol);
        }
        try std.testing.expectError(error.NoMigrationPath, zova.migrateDatabase(path, destination, .{ .commit_protocol = protocol }));
        try std.testing.expectEqual(zova.MigrationRefusal.zova2, zova.migrationRefusal(path).?);
        try std.testing.expect(!exists(destination));
    }
    try std.testing.expectEqualStrings(
        "already a Zova 2 database; use setCommitProtocol to change its commit protocol",
        zova.MigrationRefusal.zova2.message(),
    );
}

const PlainSource = struct {
    stem: []const u8,
    /// `<stem><suffix>` is a store file.
    stores: []const []const u8 = &.{},
    /// The value of KV `settings/mode`.
    mode: []const u8,
    /// The number of rows in `user_documents`.
    documents: []const u8 = "3",
};

/// Format-16 databases without CWAL: a set of the development series, and a
/// set with named stores and a backup that 2.0.0-alpha.1 wrote.
const plain_sources = [_]PlainSource{
    .{ .stem = "wal-state-format-16", .stores = &.{ ".objects.zova", ".vectors.zova", ".graphs.zova" }, .mode = "wal", .documents = "14" },
    .{ .stem = "alpha1-named-format-16", .stores = &.{ ".objects.zova", ".archive.objects.zova", ".images.vectors.zova" }, .mode = "plain" },
    .{ .stem = "alpha1-backup-format-16", .mode = "backup" },
};
const named_source = plain_sources[1];

/// Copy `source` into `<tmp>/<label>/` with its store rows naming the
/// copies. `rollback_journal` gives every file the browser's journal mode.
fn setUpPlain(tmp: *std.testing.TmpDir, label: []const u8, source: PlainSource, rollback_journal: bool) !Set {
    var set = try setUp(tmp, label, .{ .stem = source.stem }, &.{});
    errdefer set.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    for (source.stores) |suffix| try copyFixture(&set, try std.fmt.bufPrint(&buffer, "{s}{s}", .{ source.stem, suffix }));
    // A database without stores has no table of them.
    if (source.stores.len != 0) {
        var raw = try sqlite.Database.open(set.main);
        defer raw.deinit();
        var update = try raw.prepare("update _zova_bound_stores set path = ?1 || '/' || path");
        defer update.deinit();
        try update.bindText(1, set.dir);
        _ = try update.step();
    }
    if (rollback_journal) for (set.files.items) |file| {
        var raw = try sqlite.Database.open(file);
        defer raw.deinit();
        try raw.exec("pragma journal_mode=delete");
        const header = try std.Io.Dir.cwd().readFileAlloc(io(), file, std.testing.allocator, .unlimited);
        defer std.testing.allocator.free(header);
        try std.testing.expectEqual(@as(u8, 1), header[18]);
    };
    try set.snapshot();
    return set;
}

/// Every copy that `source` can become has its data and its own stores.
fn expectConverted(db: *Database, source: PlainSource) !void {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("ok", try scalarText(db, "pragma quick_check", &buffer));
    try std.testing.expectEqualStrings(source.documents, try scalarText(db, "select count(*) from user_documents", &buffer));
    var mode = try db.kvGet(std.testing.allocator, "settings", "mode");
    defer mode.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(source.mode, mode.value);
    if (!std.mem.eql(u8, source.stem, named_source.stem)) return;
    try std.testing.expect(try db.hasObject(zova.objectId("object of the default store")));
    const archive = try (try db.storeView(.object, "archive")).objects();
    try std.testing.expect(try archive.hasObject(zova.objectId("object of the archive store")));
    const images = try (try db.storeView(.vector, "images")).vectors();
    try std.testing.expect(try images.hasVector("pictures", "p"));
}

test "migrate converts a format-16 set without CWAL and leaves it as it was (#687)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (plain_sources) |source| inline for (.{ false, true }) |rollback_journal| {
        errdefer std.debug.print("{s}, rollback journal: {}\n", .{ source.stem, rollback_journal });
        var set = try setUpPlain(&tmp, source.stem ++ (if (rollback_journal) "-journal" else "-wal"), source, rollback_journal);
        defer set.deinit();

        var plan = try zova.planMigration(std.testing.allocator, set.main, set.destination, .{}, zova.bundledExtensionRegistry());
        defer plan.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(?zova.Error, null), plan.failure);
        try std.testing.expectEqual(zova.MigrationPreflight.passed, plan.preflight);
        try std.testing.expectEqual(1 + source.stores.len, plan.members.len);
        try std.testing.expectEqual(@as(u32, 16), plan.target_format);
        for (plan.members) |member| {
            try std.testing.expect(member.sizes != null);
            try std.testing.expect(!exists(member.destination_path));
        }

        try zova.migrateDatabase(set.main, set.destination, .{});
        try set.expectUnchanged();
        try std.testing.expect(try zova.probeCommitProtocol(set.destination) == .cwal);
        // The plan named the files the migration wrote.
        for (plan.members) |member| try std.testing.expect(exists(member.destination_path));

        // The copy does not use a file of the source.
        for (set.files.items) |file| try std.Io.Dir.cwd().deleteFile(io(), file);
        var db = try Database.open(set.destination);
        defer db.deinit();
        try expectConverted(&db, source);
        try db.kvPut("settings", "mode", "written");
    };
}

test "migrate keeps an application's table in a store file (#687)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set = try setUpPlain(&tmp, "labels", named_source, false);
    defer set.deinit();
    try zova.migrateDatabase(set.main, set.destination, .{});
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var store = try sqlite.Database.openWithFlags(try std.fmt.bufPrintSentinel(&buffer, "{s}/migrated.objects.archive.zova", .{set.dir}, 0), .read_only);
    defer store.deinit();
    var labels = try store.prepare("select x from labels");
    defer labels.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try labels.step());
    try std.testing.expectEqualStrings("kept", labels.columnText(0));
}

test "restore reads a format-16 file without CWAL, also a browser export (#687)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (plain_sources) |source| inline for (.{ false, true }) |rollback_journal| {
        errdefer std.debug.print("{s}, rollback journal: {}\n", .{ source.stem, rollback_journal });
        var set = try setUpPlain(&tmp, source.stem ++ (if (rollback_journal) "-journal" else "-wal"), source, rollback_journal);
        defer set.deinit();
        {
            try zova.restoreBackup(set.main, set.destination, .{ .store_files = true });
            var db = try Database.open(set.destination);
            defer db.deinit();
            try expectConverted(&db, source);
        }
        // Memory holds the stores inline, which leaves no place for the
        // application's table in one.
        if (comptime std.mem.eql(u8, source.stem, named_source.stem)) {
            try std.testing.expectError(error.Misuse, zova.restoreBackupToMemory(set.main, .{}));
        } else {
            var db = try zova.restoreBackupToMemory(set.main, .{});
            defer db.deinit();
            var mode = try db.kvGet(std.testing.allocator, "settings", "mode");
            defer mode.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings(source.mode, mode.value);
        }
        try set.expectUnchanged();
    };
}

test "migrate of a format-16 set waits for no writer and creates no missing store (#687)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set = try setUpPlain(&tmp, "refused", named_source, false);
    defer set.deinit();
    for (set.files.items) |file| {
        errdefer std.debug.print("writer in {s}\n", .{file});
        var writer = try sqlite.Database.open(file);
        defer writer.deinit();
        try writer.beginImmediate();
        try std.testing.expectError(error.Busy, zova.migrateDatabase(set.main, set.destination, .{}));
        try std.testing.expect(!exists(set.destination));
        try writer.rollback();
    }

    const store = set.files.items[2];
    try std.Io.Dir.cwd().deleteFile(io(), store);
    try std.testing.expectError(error.BoundStoreNotFound, zova.migrateDatabase(set.main, set.destination, .{}));
    var plan = try zova.planMigration(std.testing.allocator, set.main, set.destination, .{}, zova.bundledExtensionRegistry());
    defer plan.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?zova.Error, error.BoundStoreNotFound), plan.failure);
    try std.testing.expectEqual(zova.MigrationPreflight.failed, plan.preflight);
    try std.testing.expect(!exists(store));
    try std.testing.expect(!exists(set.destination));
}

test "migrate of a format-16 set refuses a file whose write lock it cannot take (#687)" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Permissions are no barrier to root.
    if (@import("builtin").os.tag != .windows and std.c.getuid() == 0) return error.SkipZigTest;
    const setReadOnly = @import("zova_test_support.zig").testingSetReadOnly;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // SQLite gives the `-shm` it makes beside a read-only file the same
    // permissions, so each case has a set of its own.
    inline for (0..1 + named_source.stores.len) |index| {
        var set = try setUpPlain(&tmp, std.fmt.comptimePrint("read-only-{d}", .{index}), named_source, false);
        defer set.deinit();
        const file = set.files.items[index];
        errdefer std.debug.print("read-only: {s}\n", .{file});
        try setReadOnly(file, true);
        defer setReadOnly(file, false) catch {};
        // SQLite opens the file for reading, and BEGIN IMMEDIATE then takes
        // no lock and reports nothing: another process could go on writing.
        try std.testing.expectError(error.ReadOnly, zova.migrateDatabase(set.main, set.destination, .{}));
        const detail = zova.takeErrorDetail(error.ReadOnly) orelse return error.NoDetail;
        try std.testing.expect(std.mem.indexOf(u8, detail, std.fs.path.basename(file)) != null);
        var plan = try zova.planMigration(std.testing.allocator, set.main, set.destination, .{}, zova.bundledExtensionRegistry());
        defer plan.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(?zova.Error, error.ReadOnly), plan.failure);
        try std.testing.expect(!exists(set.destination));
    }
}

test "migrate of a format-16 set never replaces a file at a store's new name (#687)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set = try setUpPlain(&tmp, "existing", named_source, false);
    defer set.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const taken = try std.fmt.bufPrint(&buffer, "{s}/migrated.vectors.images.zova", .{set.dir});
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = taken, .data = "mine" });
    var plan = try zova.planMigration(std.testing.allocator, set.main, set.destination, .{}, zova.bundledExtensionRegistry());
    defer plan.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?zova.Error, error.DestinationExists), plan.failure);
    for (plan.members) |member| try std.testing.expectEqual(std.mem.eql(u8, member.destination_path, taken), member.destination_exists);
    try std.testing.expectError(error.DestinationExists, zova.migrateDatabase(set.main, set.destination, .{}));
    try std.testing.expect(!exists(set.destination));
    const kept = try std.Io.Dir.cwd().readFileAlloc(io(), taken, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("mine", kept);
}

test "a 1.x source that migrates has no refusal to explain" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set = try setUp(&tmp, "no-refusal", .{ .stem = "format-15-wal" }, &.{});
    defer set.deinit();
    try std.testing.expectEqual(@as(?zova.MigrationRefusal, null), zova.migrationRefusal(set.main));
}
