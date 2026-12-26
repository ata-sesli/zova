//! Format-16 state fixtures (M-F16), from
//! scripts/export-format-16-state-fixtures.sh: what each retained set holds,
//! read through a 2.0 handle. Set A (`cwal2-state-format-16`) is a cwal-2
//! set with a named object store and resolved prepared transactions; set B
//! (`wal-state-format-16`) a plain-WAL set, which a 2.0 handle opens only
//! after `migrate`. Both hold change tracking, one completed online index and
//! two interrupted builds.
//!
//! Every test copies the set into a temporary directory first: the retained
//! files are never opened. `zova check --deep` and `zova doctor` on the sets
//! are in tests/cli.zig.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const online = @import("online_index.zig");
const cwal_set = @import("database/cwal_set.zig");

const Database = zova.Database;
const testing = std.testing;
const fixture_dir = "tests/fixtures";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Member = struct {
    /// File name after the stem: `.zova` for main, `.objects.zova` for a store.
    suffix: []const u8,
    role: []const u8 = "",
    name: []const u8 = "default",
    epoch_key: []const u8 = "",
};

const main_member: Member = .{ .suffix = ".zova" };
const objects: Member = .{ .suffix = ".objects.zova", .role = "object_store", .epoch_key = "object_epoch" };
const vectors: Member = .{ .suffix = ".vectors.zova", .role = "vector_store", .epoch_key = "vector_epoch" };
const graphs: Member = .{ .suffix = ".graphs.zova", .role = "graph_store", .epoch_key = "graph_epoch" };
const archive: Member = .{ .suffix = ".archive.objects.zova", .role = "object_store", .name = "archive", .epoch_key = "object_epoch" };

const set_a = struct {
    const stem = "cwal2-state-format-16";
    const members = [_]Member{ main_member, objects, vectors, graphs, archive };
};
const set_b = struct {
    const stem = "wal-state-format-16";
    const members = [_]Member{ main_member, objects, vectors, graphs };
};

/// A copy of one set in its own temporary directory, store rows pointed at
/// the copies.
const Copy = struct {
    tmp: testing.TmpDir,
    dir: []u8,
    stem: []const u8,

    fn init(comptime stem: []const u8, members: []const Member) !Copy {
        const allocator = testing.allocator;
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        errdefer allocator.free(dir);
        var copy: Copy = .{ .tmp = tmp, .dir = dir, .stem = stem };
        for (members) |member| {
            var from_buffer: [std.fs.max_path_bytes]u8 = undefined;
            var to_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const from = try std.fmt.bufPrint(&from_buffer, "{s}/{s}{s}", .{ fixture_dir, stem, member.suffix });
            const to = try copy.path(&to_buffer, member);
            try std.Io.Dir.cwd().copyFile(from, std.Io.Dir.cwd(), to, io(), .{});
        }
        // Store rows record bare sibling names.
        var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var main_db = try sqlite.Database.open(try copy.path(&main_buffer, main_member));
        defer main_db.deinit();
        var update = try main_db.prepare("update _zova_bound_stores set path = ?1 || '/' || path");
        defer update.deinit();
        try update.bindText(1, dir);
        _ = try update.step();
        return copy;
    }

    fn deinit(self: *Copy) void {
        testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }

    fn path(self: *const Copy, buffer: []u8, member: Member) ![:0]const u8 {
        return std.fmt.bufPrintSentinel(buffer, "{s}/{s}{s}", .{ self.dir, self.stem, member.suffix }, 0);
    }

    /// Migrate a copy of set B beside itself and continue on the result;
    /// set A already uses the commit protocol. The migrated main records no
    /// store epoch any more, and everything else must survive.
    fn migrate(self: *Copy) !void {
        if (!std.mem.eql(u8, self.stem, set_b.stem)) return;
        var from_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var to_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const from = try self.path(&from_buffer, main_member);
        try testing.expectError(error.MigrationRequired, Database.open(from));
        self.stem = "migrated";
        try zova.migrateDatabase(from, try self.path(&to_buffer, main_member), .{});
    }

    fn rawOpen(self: *const Copy, member: Member) !sqlite.Database {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        return sqlite.Database.openWithFlags(try self.path(&buffer, member), .read_only);
    }

    fn open(self: *const Copy) !Database {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        return Database.open(try self.path(&buffer, main_member));
    }
};

fn queryInt(db: *sqlite.Database, sql: [:0]const u8) !i64 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try testing.expectEqual(sqlite.Step.row, try stmt.step());
    return stmt.columnInt64(0);
}

/// Every row of `sql`, each column as text, joined with `|`, rows with `;`.
fn queryRows(allocator: std.mem.Allocator, db: *sqlite.Database, sql: [:0]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    while (try stmt.step() == .row) {
        if (out.items.len != 0) try out.append(allocator, ';');
        for (0..@intCast(stmt.columnCount())) |i| {
            if (i != 0) try out.append(allocator, '|');
            try out.appendSlice(allocator, stmt.columnText(@intCast(i)));
        }
    }
    return out.toOwnedSlice(allocator);
}

fn expectRows(db: *sqlite.Database, sql: [:0]const u8, expected: []const u8) !void {
    const rows = try queryRows(testing.allocator, db, sql);
    defer testing.allocator.free(rows);
    try testing.expectEqualStrings(expected, rows);
}

fn metaText(allocator: std.mem.Allocator, db: *sqlite.Database, key: []const u8) ![]u8 {
    var stmt = try db.prepare("select value from _zova_meta where key = ?1");
    defer stmt.deinit();
    try stmt.bindText(1, key);
    try testing.expectEqual(sqlite.Step.row, try stmt.step());
    return allocator.dupe(u8, stmt.columnText(0));
}

const private_schema_sql =
    "select type || ' ' || name || ' ' || coalesce(sql, '') from sqlite_master " ++
    "where name like '\\_zova\\_%' escape '\\' order by name";

/// The fixture's private schema, member by member, equals the schema this
/// build writes for the same set built the same way: the same user tables,
/// stores, extension, tracking of `user_documents` and builds whose state
/// rows hold the table's tracking (`user_documents`) and its own
/// (`user_settings`).
fn expectSchemaOfFreshSet(comptime stem: []const u8, members: []const Member, plain: bool) !void {
    const allocator = testing.allocator;
    var copy = try Copy.init(stem, members);
    defer copy.deinit();

    var fresh_tmp = testing.tmpDir(.{});
    defer fresh_tmp.cleanup();
    var fresh: Copy = .{ .tmp = fresh_tmp, .dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{fresh_tmp.sub_path[0..]}), .stem = "fresh" };
    defer allocator.free(fresh.dir);
    {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        for (members) |member| {
            const path = try fresh.path(&buffer, member);
            if (std.mem.eql(u8, member.role, "object_store")) try zova.createObjectStore(path);
            if (std.mem.eql(u8, member.role, "vector_store")) try zova.createVectorStore(path);
            if (std.mem.eql(u8, member.role, "graph_store")) try zova.createGraphStore(path);
        }
        var db = try Database.create(try fresh.path(&buffer, main_member));
        defer db.deinit();
        for (members) |member| {
            if (member.role.len == 0) continue;
            var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const kind: zova.StoreKind = if (std.mem.eql(u8, member.role, "object_store")) .object else if (std.mem.eql(u8, member.role, "vector_store")) .vector else .graph;
            try db.bindNamedStore(kind, member.name, try fresh.path(&store_buffer, member));
        }
        {
            var source = try copy.rawOpen(main_member);
            defer source.deinit();
            var tables = try source.prepare("select sql from sqlite_master where name in ('user_documents', 'user_settings') order by name");
            defer tables.deinit();
            while (try tables.step() == .row) {
                const sql = try allocator.dupeSentinel(u8, tables.columnText(0), 0);
                defer allocator.free(sql);
                try db.exec(sql);
            }
        }
        try db.installExtension("trgm");
        try db.trackTable("user_documents", .{ .keys = 1 << 20, .bytes = 1 << 30 });
        const one = online.Options{ .initial_batch = 1, .min_batch = 1, .max_batch = 1 };
        inline for (.{
            "CREATE INDEX a ON user_documents(created_at_unix DESC, title)",
            "CREATE INDEX b ON user_settings(value DESC)",
        }) |sql| {
            const build = (try online.Build.start(allocator, &db.sqlite_db, db.tracker.?, sql, one)).?;
            defer build.deinit();
        }
    }
    if (plain) {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        try @import("zova_test_support.zig").testingMakePlain(try fresh.path(&buffer, main_member), .done);
    }

    for (members) |member| {
        var fixture_db = try copy.rawOpen(member);
        defer fixture_db.deinit();
        var fresh_db = try fresh.rawOpen(member);
        defer fresh_db.deinit();
        const expected = try queryRows(allocator, &fresh_db, private_schema_sql);
        defer allocator.free(expected);
        const actual = try queryRows(allocator, &fixture_db, private_schema_sql);
        defer allocator.free(actual);
        try testing.expectEqualStrings(expected, actual);
    }
}

test "format-16 state fixtures: each member's private schema is the one this build writes" {
    try expectSchemaOfFreshSet(set_b.stem, &set_b.members, true);
    if (cwal_set.available) try expectSchemaOfFreshSet(set_a.stem, &set_a.members, false);
}

/// Every member of the set reports WAL mode (#292, #293, #465).
fn expectEveryMemberWal(comptime stem: []const u8, members: []const Member) !void {
    var copy = try Copy.init(stem, members);
    defer copy.deinit();
    for (members) |member| {
        var db = try copy.rawOpen(member);
        defer db.deinit();
        var stmt = try db.prepare("pragma journal_mode");
        defer stmt.deinit();
        try testing.expectEqual(sqlite.Step.row, try stmt.step());
        try testing.expectEqualStrings("wal", stmt.columnText(0));
    }
}

test "format-16 state fixtures: every member of both sets is in WAL mode" {
    try expectEveryMemberWal(set_a.stem, &set_a.members);
    try expectEveryMemberWal(set_b.stem, &set_b.members);
}

fn xid(byte: u8) zova.PreparedXid {
    var id: zova.PreparedXid = @splat(0);
    id[0] = 0x16;
    id[15] = byte;
    return id;
}

test "format-16 state fixtures: set A keeps its prepared outcomes where they were recorded" {
    if (!cwal_set.available) return error.SkipZigTest;
    var copy = try Copy.init(set_a.stem, &set_a.members);
    defer copy.deinit();
    {
        // An outcome row lives in the lowest member the transaction wrote.
        var main_db = try copy.rawOpen(main_member);
        defer main_db.deinit();
        try expectRows(&main_db, "select hex(xid), outcome from _zova_cwal_outcome order by xid", "16000000000000000000000000000001|1;16000000000000000000000000000002|2");
        var archive_db = try copy.rawOpen(archive);
        defer archive_db.deinit();
        try expectRows(&archive_db, "select hex(xid), outcome from _zova_cwal_outcome", "16000000000000000000000000000003|1");
        for ([_]Member{ objects, vectors, graphs }) |member| {
            var store_db = try copy.rawOpen(member);
            defer store_db.deinit();
            try testing.expectEqual(@as(i64, 0), try queryInt(&store_db, "select count(*) from _zova_cwal_outcome"));
        }
    }
    var db = try copy.open();
    defer db.deinit();
    try testing.expectEqual(zova.PreparedOutcome.committed, try db.preparedOutcome(xid(1)));
    try testing.expectEqual(zova.PreparedOutcome.aborted, try db.preparedOutcome(xid(2)));
    try testing.expectEqual(zova.PreparedOutcome.committed, try db.preparedOutcome(xid(3)));
    try testing.expectEqual(zova.PreparedOutcome.unknown, try db.preparedOutcome(xid(4)));
    // The committed prepare's row is there, the aborted one's is not.
    try expectRows(&db.sqlite_db, "select key from user_settings where key in ('prepared', 'aborted')", "prepared");
    const archive_objects = try (try db.storeView(.object, "archive")).objects();
    var object = try archive_objects.getObject(testing.allocator, zova.objectId("archived through a prepare"));
    defer object.deinit(testing.allocator);
    try testing.expectEqualStrings("archived through a prepare", object.bytes);
}

fn expectTracking(comptime stem: []const u8, members: []const Member) !void {
    const allocator = testing.allocator;
    var copy = try Copy.init(stem, members);
    defer copy.deinit();
    try copy.migrate();
    var db = try copy.open();
    defer db.deinit();

    // Revisions 1-12 are the inserts of ids 4-15, 13 the update of id 2, 14
    // the delete of id 3, 15 the update of id 7. Every consumer had passed
    // revision 6, so ids 4-9's entries were reclaimed.
    try expectRows(&db.sqlite_db, "select k0, rev from _zova_ct_log_1 order by rev", "10|7;11|8;12|9;13|10;14|11;15|12;2|13;3|14;7|15");
    try expectRows(&db.sqlite_db, "select k0, rev from _zova_ct_log_2 order by rev", "after-build|1");

    var documents = try db.trackingStatus(allocator, "user_documents", .{});
    defer documents.deinit(allocator);
    try testing.expectEqual(@as(i64, 15), documents.head);
    try testing.expectEqual(@as(i64, 6), documents.floor);
    try testing.expectEqual(@as(i64, 9), documents.rows_retained);
    try testing.expectEqual(@as(u64, 1 << 20), documents.budgets.keys);
    try testing.expectEqual(@as(u64, 1 << 30), documents.budgets.bytes);
    try testing.expectEqual(@as(usize, 2), documents.consumers.len);
    for (documents.consumers) |consumer| {
        try testing.expect(consumer.expired == null and !consumer.stale);
        if (std.mem.eql(u8, consumer.name, "app")) {
            try testing.expectEqual(@as(i64, 6), consumer.pos);
        } else {
            try testing.expectEqualStrings("_zova_index_build:user_documents_recent_idx", consumer.name);
            try testing.expectEqual(@as(i64, 14), consumer.pos);
        }
    }

    var settings = try db.trackingStatus(allocator, "user_settings", .{});
    defer settings.deinit(allocator);
    try testing.expectEqual(@as(i64, 1), settings.head);
    try testing.expectEqual(@as(usize, 1), settings.consumers.len);
    try testing.expectEqualStrings("_zova_index_build:user_settings_value_idx", settings.consumers[0].name);
    try testing.expectEqual(@as(i64, 0), settings.consumers[0].pos);

    // `app` reads on from its acknowledgement.
    var page = try db.readTrackingPage(allocator, "user_documents", "app", null, .{});
    defer page.deinit();
    try testing.expect(page.reached_head);
    try testing.expectEqual(@as(i64, 15), page.ack_revision);
    const keys = [_]i64{ 10, 11, 12, 13, 14, 15, 2, 3, 7 };
    try testing.expectEqual(keys.len, page.entries.len);
    for (page.entries, keys, 7..) |entry, key, rev| {
        try testing.expectEqual(key, entry.key[0].integer);
        try testing.expectEqual(@as(i64, @intCast(rev)), entry.rev);
        try testing.expectEqual(key == 3, entry.row == .deleted);
    }
}

test "format-16 state fixtures: tracking log, consumers and acknowledgements" {
    try expectTracking(set_b.stem, &set_b.members);
    if (cwal_set.available) try expectTracking(set_a.stem, &set_a.members);
}

test "format-16 state fixtures: the named store keeps its identity in slot 4" {
    if (!cwal_set.available) return error.SkipZigTest;
    const allocator = testing.allocator;
    var copy = try Copy.init(set_a.stem, &set_a.members);
    defer copy.deinit();
    // A CWAL open owns every member: no other connection may stay open.
    var archive_db = try copy.rawOpen(archive);
    const store_id = try metaText(allocator, &archive_db, "store_id");
    defer allocator.free(store_id);
    const bound_set_id = try metaText(allocator, &archive_db, "bound_set_id");
    defer allocator.free(bound_set_id);
    const role = try metaText(allocator, &archive_db, "store_role");
    defer allocator.free(role);
    archive_db.deinit();
    try testing.expectEqualStrings("object_store", role);

    var db = try copy.open();
    defer db.deinit();
    var info = (try db.namedStoreInfo(allocator, .object, "archive")).?;
    defer info.deinit(allocator);
    try testing.expectEqual(@as(u8, 4), info.slot);
    try testing.expectEqualStrings(store_id, info.store_id);
    try testing.expectEqualStrings(bound_set_id, info.bound_set_id);
    try testing.expectEqual(@as(u64, 2), info.epoch);
    var default_objects = (try db.namedStoreInfo(allocator, .object, "default")).?;
    defer default_objects.deinit(allocator);
    try testing.expectEqual(@as(u8, 1), default_objects.slot);
    try testing.expect(!std.mem.eql(u8, store_id, default_objects.store_id));
}

/// Main's binding row records each store's epoch: a mirror of the store's
/// own in a plain set, 0 under CWAL, where the store's epoch is store-local
/// (D15).
fn expectEpochs(comptime stem: []const u8, members: []const Member, mirrored: bool, epochs: []const u64) !void {
    const allocator = testing.allocator;
    var copy = try Copy.init(stem, members);
    defer copy.deinit();
    var main_db = try copy.rawOpen(main_member);
    for (members[1..], epochs) |member, epoch| {
        var store_db = try copy.rawOpen(member);
        defer store_db.deinit();
        const own = try metaText(allocator, &store_db, member.epoch_key);
        defer allocator.free(own);
        try testing.expectEqual(epoch, try std.fmt.parseInt(u64, own, 10));
        var stmt = try main_db.prepare("select epoch from _zova_bound_stores where role = ?1 and name = ?2");
        defer stmt.deinit();
        try stmt.bindText(1, member.role);
        try stmt.bindText(2, member.name);
        try testing.expectEqual(sqlite.Step.row, try stmt.step());
        try testing.expectEqual(if (mirrored) @as(i64, @intCast(epoch)) else 0, stmt.columnInt64(0));
    }
    // A CWAL open owns every member: no other connection may stay open.
    main_db.deinit();
    try copy.migrate();
    var db = try copy.open();
    defer db.deinit();
    for (members[1..], epochs) |member, epoch| {
        const kind: zova.StoreKind = if (std.mem.eql(u8, member.role, "object_store")) .object else if (std.mem.eql(u8, member.role, "vector_store")) .vector else .graph;
        var info = (try db.namedStoreInfo(allocator, kind, member.name)).?;
        defer info.deinit(allocator);
        try testing.expectEqual(epoch, info.epoch);
    }
}

test "format-16 state fixtures: store epochs, mirrored in main in set B only until it is migrated" {
    try expectEpochs(set_b.stem, &set_b.members, true, &.{ 4, 7, 9 });
    if (cwal_set.available) try expectEpochs(set_a.stem, &set_a.members, false, &.{ 4, 7, 9, 2 });
}

const build_rows =
    "user_documents_recent_idx|user_documents|1|0|building|CREATE INDEX user_documents_recent_idx ON user_documents(created_at_unix DESC, title) WHERE word_count > 20|14|3;" ++
    "user_settings_value_idx|user_settings|2|1|building|CREATE INDEX user_settings_value_idx ON user_settings(value DESC)|0|1";
const build_rows_sql = "select name, table_name, tracking_id, owns_tracking, phase, target_sql, consumed, batches from _zova_index_builds order by name";
const indexes_sql = "select name, sql from sqlite_master where type = 'index' and name in ('user_documents_recent_idx', 'user_settings_value_idx', 'user_documents_words_idx') order by name";

/// The index b-tree of `schema.index` in its own order: entry count and
/// every entry (type, quoted value and bytes of each column). As
/// `online_index_tests.dumpIndex`.
fn dumpIndex(allocator: std.mem.Allocator, db: *sqlite.Database, schema: [:0]const u8, index: []const u8) !struct { count: i64, text: []u8 } {
    const c = sqlite.c;
    var create: std.Io.Writer.Allocating = .init(allocator);
    defer create.deinit();
    var select: std.Io.Writer.Allocating = .init(allocator);
    defer select.deinit();
    var root: c_int = 0;
    {
        var buf: [256]u8 = undefined;
        var stmt = try db.prepare(try std.fmt.bufPrintSentinel(&buf, "select rootpage from {s}.sqlite_schema where type = 'index' and name = ?1", .{schema}, 0));
        defer stmt.deinit();
        try stmt.bindText(1, index);
        if (try stmt.step() != .row) return error.NoIndex;
        root = @intCast(stmt.columnInt64(0));
    }
    {
        var stmt = try db.prepare("select coll, \"desc\" from pragma_index_xinfo(?1, ?2) order by seqno");
        defer stmt.deinit();
        try stmt.bindText(1, index);
        try stmt.bindText(2, schema);
        try create.writer.writeAll("CREATE TABLE _zova_chk(");
        var keys: std.Io.Writer.Allocating = .init(allocator);
        defer keys.deinit();
        try select.writer.print("select count(*), coalesce(group_concat(", .{});
        var i: usize = 0;
        while (try stmt.step() == .row) : (i += 1) {
            try create.writer.print("e{d} COLLATE \"{s}\", ", .{ i, stmt.columnText(0) });
            try keys.writer.print("{s}e{d}{s}", .{ if (i == 0) "" else ", ", i, if (stmt.columnInt64(1) != 0) " DESC" else "" });
            try select.writer.print("{s}typeof(e{d}) || ':' || quote(e{d}) || ':' || hex(e{d})", .{ if (i == 0) "" else " || ',' || ", i, i, i });
        }
        try create.writer.print("PRIMARY KEY({s})) WITHOUT ROWID", .{keys.written()});
        try select.writer.print(", '|'), '') from (select * from {s}._zova_chk)", .{schema});
    }
    const create_sql = try create.toOwnedSliceSentinel(0);
    defer allocator.free(create_sql);
    const select_sql = try select.toOwnedSliceSentinel(0);
    defer allocator.free(select_sql);

    try db.begin();
    defer db.commit() catch {};
    defer _ = c.sqlite3_test_control(c.SQLITE_TESTCTRL_IMPOSTER, db.handle, "main", @as(c_int, 0), @as(c_int, 1));
    _ = c.sqlite3_test_control(c.SQLITE_TESTCTRL_IMPOSTER, db.handle, schema.ptr, @as(c_int, 1), root);
    const rc = c.sqlite3_exec(db.handle, create_sql.ptr, null, null, null);
    _ = c.sqlite3_test_control(c.SQLITE_TESTCTRL_IMPOSTER, db.handle, schema.ptr, @as(c_int, 0), @as(c_int, 0));
    if (rc != c.SQLITE_OK) return error.Imposter;
    var stmt = try db.prepare(select_sql);
    defer stmt.deinit();
    if (try stmt.step() != .row) return error.NoRow;
    return .{ .count = stmt.columnInt64(0), .text = try allocator.dupe(u8, stmt.columnText(1)) };
}

/// Index `index` of `table` holds what it holds built offline with its own
/// statement (`expectIndexesEqualOffline`); its entry count. `o` is an
/// attached in-memory database.
fn expectIndexEqualOffline(db: *sqlite.Database, index: []const u8, table: []const u8) !i64 {
    const allocator = testing.allocator;
    const index_sql = blk: {
        var stmt = try db.prepare("select sql from main.sqlite_master where name = ?1");
        defer stmt.deinit();
        try stmt.bindText(1, index);
        try testing.expectEqual(sqlite.Step.row, try stmt.step());
        break :blk try allocator.dupe(u8, stmt.columnText(0));
    };
    defer allocator.free(index_sql);
    const table_sql = blk: {
        var stmt = try db.prepare("select sql from main.sqlite_master where name = ?1");
        defer stmt.deinit();
        try stmt.bindText(1, table);
        try testing.expectEqual(sqlite.Step.row, try stmt.step());
        break :blk try allocator.dupe(u8, stmt.columnText(0));
    };
    defer allocator.free(table_sql);

    const prefix = try std.fmt.allocPrint(allocator, "CREATE INDEX {s} ON ", .{index});
    defer allocator.free(prefix);
    try testing.expect(std.mem.startsWith(u8, index_sql, prefix));
    const statements = try std.fmt.allocPrintSentinel(allocator,
        \\drop table if exists o.{s};
        \\CREATE TABLE o.{s};
        \\insert into o.{s} select * from main.{s};
        \\CREATE INDEX o.{s} ON {s};
    , .{ table, table_sql["CREATE TABLE ".len..], table, table, index, index_sql[prefix.len..] }, 0);
    defer allocator.free(statements);
    try db.exec(statements);

    const fixture = try dumpIndex(allocator, db, "main", index);
    defer allocator.free(fixture.text);
    const offline = try dumpIndex(allocator, db, "o", index);
    defer allocator.free(offline.text);
    try testing.expectEqual(offline.count, fixture.count);
    try testing.expectEqualStrings(offline.text, fixture.text);
    return fixture.count;
}

/// Each index, the two interrupted builds' partial indexes with their
/// coverage predicate and the completed one, holds in its b-tree, entry by
/// entry and in order, what the same index built offline over the table's
/// rows holds: the offline oracle is `CREATE INDEX` with the index's own
/// statement in an in-memory copy of the table.
fn expectIndexesEqualOffline(main_path: [:0]const u8) !void {
    const Case = struct { index: []const u8, table: []const u8, entries: i64 };
    const cases = [_]Case{
        .{ .index = "user_documents_recent_idx", .table = "user_documents", .entries = 3 },
        .{ .index = "user_settings_value_idx", .table = "user_settings", .entries = 2 },
        .{ .index = "user_documents_words_idx", .table = "user_documents", .entries = 14 },
    };
    var db = try sqlite.Database.open(main_path);
    defer db.deinit();
    try db.exec("attach ':memory:' as o");
    for (cases) |case| try testing.expectEqual(case.entries, try expectIndexEqualOffline(&db, case.index, case.table));
    try db.exec("detach o");
    try expectRows(&db, "pragma integrity_check", "ok");
}

fn expectBuildsSurvive(comptime stem: []const u8, members: []const Member) !void {
    const allocator = testing.allocator;
    var copy = try Copy.init(stem, members);
    defer copy.deinit();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var main_path = try copy.path(&main_buffer, main_member);
    const before_indexes = blk: {
        var main_db = try copy.rawOpen(main_member);
        defer main_db.deinit();
        try expectRows(&main_db, build_rows_sql, build_rows);
        break :blk try queryRows(allocator, &main_db, indexes_sql);
    };
    defer allocator.free(before_indexes);
    try expectIndexesEqualOffline(main_path);
    try copy.migrate();
    main_path = try copy.path(&main_buffer, main_member);

    {
        // Open read-write (validation) and check every member.
        var db = try copy.open();
        defer db.deinit();
        var schemas = try db.sqlite_db.prepare("select name from pragma_database_list where name != 'temp'");
        defer schemas.deinit();
        var checked: usize = 0;
        while (try schemas.step() == .row) : (checked += 1) {
            const sql = try std.fmt.allocPrintSentinel(allocator, "pragma \"{s}\".integrity_check", .{schemas.columnText(0)}, 0);
            defer allocator.free(sql);
            try expectRows(&db.sqlite_db, sql, "ok");
        }
        try testing.expectEqual(members.len, checked);
        try expectRows(&db.sqlite_db, build_rows_sql, build_rows);
    }

    {
        var main_db = try copy.rawOpen(main_member);
        defer main_db.deinit();
        try expectRows(&main_db, build_rows_sql, build_rows);
        const after_indexes = try queryRows(allocator, &main_db, indexes_sql);
        defer allocator.free(after_indexes);
        try testing.expectEqualStrings(before_indexes, after_indexes);
    }
    try expectIndexesEqualOffline(main_path);
}

test "format-16 state fixtures: interrupted builds keep their rows and partial indexes, equal to the offline oracle, through open" {
    try expectBuildsSurvive(set_b.stem, &set_b.members);
    if (cwal_set.available) try expectBuildsSurvive(set_a.stem, &set_a.members);
}

const interrupted = [_]struct { name: []const u8, table: []const u8 }{
    .{ .name = "user_documents_recent_idx", .table = "user_documents" },
    .{ .name = "user_settings_value_idx", .table = "user_settings" },
};

/// The SHA-256 of every retained file of the set: the tests copy them and
/// must never change them.
fn fixtureDigest(comptime stem: []const u8, members: []const Member) ![32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (members) |member| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "{s}/{s}{s}", .{ fixture_dir, stem, member.suffix });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io(), name, testing.allocator, .unlimited);
        defer testing.allocator.free(bytes);
        h.update(name);
        h.update(bytes);
    }
    return h.finalResult();
}

/// Resume both interrupted builds of a copy of the set through a 2.0
/// handle to the end, a batch of 1, integrity_check after every step; then
/// each index equals offline CREATE INDEX with its target statement, no
/// build row or consumer is left, owned tracking (`user_settings`, by its
/// build) is gone and the table's own (`user_documents`, the application's
/// consumer) stays. The retained files are unchanged.
fn expectResumed(comptime stem: []const u8, members: []const Member) !void {
    const digest = try fixtureDigest(stem, members);
    var copy = try Copy.init(stem, members);
    defer copy.deinit();
    try copy.migrate();
    {
        var db = try copy.open();
        defer db.deinit();
        for (interrupted) |b| {
            const opts: online.Options = .{ .initial_batch = 1, .min_batch = 1, .max_batch = 1, .max_duty_percent = 100 };
            const build = try online.Build.resumeBuild(testing.allocator, &db.sqlite_db, db.tracker.?, b.name, opts);
            defer build.deinit();
            var steps: usize = 0;
            while (!try build.step()) : (steps += 1) {
                if (steps > 1000) return error.TooManySteps;
                try expectRows(&db.sqlite_db, "pragma main.integrity_check", "ok");
            }
        }
    }
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var db = try sqlite.Database.open(try copy.path(&main_buffer, main_member));
    defer db.deinit();
    try expectRows(&db, build_rows_sql, "");
    try expectRows(&db, indexes_sql, "user_documents_recent_idx|CREATE INDEX user_documents_recent_idx ON user_documents(created_at_unix DESC, title) WHERE word_count > 20;" ++
        "user_documents_words_idx|CREATE INDEX user_documents_words_idx ON user_documents(word_count DESC, title COLLATE NOCASE);" ++
        "user_settings_value_idx|CREATE INDEX user_settings_value_idx ON user_settings(value DESC)");
    try expectRows(&db, "select id || ',' || name from _zova_ct_consumers order by id, name", "1,app");
    try expectRows(&db, "select id from _zova_ct_state order by id", "1");
    try db.exec("attach ':memory:' as o");
    for (interrupted) |b| try testing.expect(try expectIndexEqualOffline(&db, b.name, b.table) > 0);
    try db.exec("detach o");
    try expectRows(&db, "pragma integrity_check", "ok");
    try testing.expectEqual(digest, try fixtureDigest(stem, members));
}

test "format-16 state fixtures: a 2.0 handle resumes both interrupted builds to the offline index" {
    try expectResumed(set_b.stem, &set_b.members);
    if (cwal_set.available) try expectResumed(set_a.stem, &set_a.members);
}

/// Cancel both interrupted builds of a copy of the set through a 2.0
/// handle, a batch of 1, integrity_check after every step: each index and
/// row goes, no build consumer is left, owned tracking goes and the
/// application's stays; the completed index and the retained files are
/// unchanged.
fn expectCancelled(comptime stem: []const u8, members: []const Member) !void {
    const digest = try fixtureDigest(stem, members);
    var copy = try Copy.init(stem, members);
    defer copy.deinit();
    try copy.migrate();
    {
        var db = try copy.open();
        defer db.deinit();
        for (interrupted) |b| {
            const opts: online.Options = .{ .initial_batch = 1, .min_batch = 1, .max_batch = 1, .max_duty_percent = 100 };
            const build = try online.Build.cancelBuild(testing.allocator, &db.sqlite_db, db.tracker.?, b.name, opts);
            defer build.deinit();
            var steps: usize = 0;
            while (!try build.step()) : (steps += 1) {
                if (steps > 1000) return error.TooManySteps;
                try expectRows(&db.sqlite_db, "pragma main.integrity_check", "ok");
            }
            // One entry a batch, then the drop.
            try testing.expect(steps >= 2);
        }
    }
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var db = try sqlite.Database.open(try copy.path(&main_buffer, main_member));
    defer db.deinit();
    try expectRows(&db, build_rows_sql, "");
    try expectRows(&db, indexes_sql, "user_documents_words_idx|CREATE INDEX user_documents_words_idx ON user_documents(word_count DESC, title COLLATE NOCASE)");
    try expectRows(&db, "select id || ',' || name from _zova_ct_consumers order by id, name", "1,app");
    try expectRows(&db, "select id from _zova_ct_state order by id", "1");
    try db.exec("attach ':memory:' as o");
    try testing.expectEqual(@as(i64, 14), try expectIndexEqualOffline(&db, "user_documents_words_idx", "user_documents"));
    try db.exec("detach o");
    try expectRows(&db, "pragma integrity_check", "ok");
    try testing.expectEqual(digest, try fixtureDigest(stem, members));
}

test "format-16 state fixtures: a 2.0 handle cancels both interrupted builds a batch at a time" {
    try expectCancelled(set_b.stem, &set_b.members);
    if (cwal_set.available) try expectCancelled(set_a.stem, &set_a.members);
}
