//! Every persistent native member of a set uses WAL, under CWAL and plain
//! WAL alike (#292, #293). These tests read each member's journal mode from
//! its file header, which reading leaves as it is, and force a member out
//! of WAL only to build a set that Zova must refuse.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const filesystem = @import("database/filesystem.zig");
const wal_mode = @import("database/wal.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const CommitProtocol = @import("database/types.zig").CommitProtocol;
const Database = zova.Database;
const testing = std.testing;

const JournalMode = enum { rollback, wal };

/// The journal mode a file's header records: bytes 18 and 19 are 1 for
/// the rollback journal and 2 for WAL.
fn headerMode(path: [:0]const u8) !JournalMode {
    const io = @import("database/paths.zig").defaultIo();
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var header: [20]u8 = undefined;
    try testing.expectEqual(@as(usize, 20), try file.readPositional(io, &.{&header}, 0));
    if (header[18] == 2 and header[19] == 2) return .wal;
    try testing.expectEqual(@as(u8, 1), header[18]);
    try testing.expectEqual(@as(u8, 1), header[19]);
    return .rollback;
}

/// Put a closed member file in the rollback journal with plain SQLite, as
/// only a test may.
fn forceRollback(path: [:0]const u8) !void {
    var raw = try sqlite.Database.open(path);
    defer raw.deinit();
    var stmt = try raw.prepare("pragma journal_mode=delete");
    defer stmt.deinit();
    try testing.expectEqual(sqlite.Step.row, try stmt.step());
    try testing.expectEqualStrings("delete", stmt.columnText(0));
}

/// Every `_zova_meta` row of a closed file, `key=value;` in key order.
fn metaRows(allocator: std.mem.Allocator, path: [:0]const u8) ![]u8 {
    var raw = try sqlite.Database.openWithFlags(path, .read_only);
    defer raw.deinit();
    var stmt = try raw.prepare("select key, value from _zova_meta order by key");
    defer stmt.deinit();
    var rows: std.ArrayList(u8) = .empty;
    errdefer rows.deinit(allocator);
    while (try stmt.step() == .row) try rows.print(allocator, "{s}={s};", .{ stmt.columnText(0), stmt.columnText(1) });
    return rows.toOwnedSlice(allocator);
}

fn hasTable(path: [:0]const u8, name: []const u8) !bool {
    var raw = try sqlite.Database.openWithFlags(path, .read_only);
    defer raw.deinit();
    var stmt = try raw.prepare("select 1 from sqlite_master where name = ?1");
    defer stmt.deinit();
    try stmt.bindText(1, name);
    return try stmt.step() == .row;
}

/// The protocols a native build creates: plain WAL always, CWAL where the
/// build has it.
const protocols: []const CommitProtocol = if (cwal_set.available) &.{ .plain_wal, .cwal } else &.{.plain_wal};

const Paths = struct {
    tmp: testing.TmpDir,
    buffers: [5][std.fs.max_path_bytes]u8 = undefined,

    fn init() Paths {
        return .{ .tmp = testing.tmpDir(.{}) };
    }

    fn deinit(self: *Paths) void {
        self.tmp.cleanup();
    }

    fn path(self: *Paths, index: usize, name: []const u8) ![:0]u8 {
        return testingDbPath(&self.buffers[index], self.tmp.sub_path[0..], name);
    }
};

test "journal mode: create, bind and split put every native member in WAL mode, plain WAL and CWAL" {
    for (protocols) |protocol| {
        var paths = Paths.init();
        defer paths.deinit();
        const main_path = try paths.path(0, "main.zova");
        const objects = try paths.path(1, "objects.zova");
        const graphs = try paths.path(2, "graphs.zova");
        const vectors = try paths.path(3, "vectors.zova");

        // A store file is created in WAL mode.
        try zova.createObjectStore(objects);
        try testing.expectEqual(JournalMode.wal, try headerMode(objects));
        try zova.createGraphStore(graphs);
        try testing.expectEqual(JournalMode.wal, try headerMode(graphs));
        // Bind puts a store that is out of WAL mode in it.
        try forceRollback(graphs);
        {
            var db = try Database.createWithOptions(main_path, .{ .commit_protocol = protocol });
            defer db.deinit();
            try db.bindObjectStore(objects);
            try db.bindGraphStore(graphs);
            _ = try db.splitVectorStore(vectors);
            for ([_][:0]const u8{ "main", "object_store", "graph_store", "vector_store" }) |schema| {
                try testing.expect(try wal_mode.isWal(&db.sqlite_db, schema));
            }
        }
        for ([_][:0]const u8{ main_path, objects, graphs, vectors }) |member| {
            try testing.expectEqual(JournalMode.wal, try headerMode(member));
        }
        var db = try Database.open(main_path);
        db.deinit();
    }
}

/// Every member `db` has attached is in WAL mode.
fn expectEveryMemberWal(db: *Database) !void {
    var names: [8][64]u8 = undefined;
    var lens: [8]usize = undefined;
    var count: usize = 0;
    {
        var list = try db.sqlite_db.prepare("pragma database_list");
        defer list.deinit();
        while (try list.step() == .row) {
            const name = list.columnText(1);
            if (std.mem.eql(u8, name, "temp")) continue;
            @memcpy(names[count][0..name.len], name);
            names[count][name.len] = 0;
            lens[count] = name.len;
            count += 1;
        }
    }
    try testing.expect(count >= 2);
    for (names[0..count], lens[0..count]) |*name, len| {
        try testing.expect(try wal_mode.isWal(&db.sqlite_db, name[0..len :0]));
    }
}

test "journal mode: backup and compact copies keep every member in WAL mode, and a compacted copy splits and reopens" {
    // A single file is compacted through `VACUUM INTO`; a set with a store
    // file is copied page by page.
    for (protocols) |protocol| for ([_]bool{ false, true }) |with_store| {
        var paths = Paths.init();
        defer paths.deinit();
        const main_path = try paths.path(0, "main.zova");
        const objects = try paths.path(1, "objects.zova");
        const backup = try paths.path(2, "backup.zova");
        const compact = try paths.path(3, "compact.zova");
        const vectors = try paths.path(4, "compact-vectors.zova");
        {
            var db = try Database.createWithOptions(main_path, .{ .commit_protocol = protocol });
            defer db.deinit();
            if (with_store) {
                // Not `default`, so each copy is a set with a store file.
                try zova.createObjectStore(objects);
                try db.bindNamedStore(.object, "archive", objects);
                _ = try (try (try db.storeView(.object, "archive")).objects()).putObject("kept");
            } else {
                _ = try db.putObject("kept");
            }
            try db.backupTo(backup, .{ .verify = true });
            try db.compactTo(compact, .{});
        }
        for ([_][:0]const u8{ backup, compact }) |copy| {
            try testing.expectEqual(JournalMode.wal, try headerMode(copy));
            var db = try Database.open(copy);
            defer db.deinit();
            if (with_store) try expectEveryMemberWal(&db);
        }
        {
            var db = try Database.open(compact);
            defer db.deinit();
            _ = try db.splitVectorStore(vectors);
        }
        var db = try Database.open(compact);
        defer db.deinit();
        try expectEveryMemberWal(&db);
    };
}

test "journal mode: the vector store a create makes is in WAL mode" {
    var paths = Paths.init();
    defer paths.deinit();
    const vectors = try paths.path(0, "vectors.zova");
    try zova.createVectorStore(vectors);
    try testing.expectEqual(JournalMode.wal, try headerMode(vectors));
}

/// Create a set of `protocol` with a bound object store, close it, and put
/// `member` (0 main, 1 the store) in the rollback journal.
fn mixedSet(paths: *Paths, protocol: CommitProtocol, member: usize) ![2][:0]u8 {
    const main_path = try paths.path(0, "main.zova");
    const objects = try paths.path(1, "objects.zova");
    try zova.createObjectStore(objects);
    {
        var db = try Database.createWithOptions(main_path, .{ .commit_protocol = protocol });
        defer db.deinit();
        try db.bindObjectStore(objects);
        _ = try db.putObject("kept");
    }
    const members = [2][:0]u8{ main_path, objects };
    try forceRollback(members[member]);
    return members;
}

test "journal mode: open refuses a plain native set whose members' journal modes differ, naming the member out of WAL" {
    for ([_]usize{ 1, 0 }) |member| {
        var paths = Paths.init();
        defer paths.deinit();
        const members = try mixedSet(&paths, .plain_wal, member);
        const other = members[1 - member];
        for ([_]bool{ false, true }) |read_only| {
            try testing.expectError(error.BoundStoreInvalid, Database.openWithOptions(members[0], .{ .read_only = read_only }));
            const detail = filesystem.takeDetail(error.BoundStoreInvalid) orelse return error.TestExpectedDetail;
            try testing.expect(std.mem.indexOf(u8, detail, members[member]) != null);
            try testing.expect(std.mem.indexOf(u8, detail, "uses the delete journal mode, not WAL") != null);
            try testing.expect(std.mem.indexOf(u8, detail, "recreate it") != null);
            // A refused open, read-only or not, converts nothing.
            try testing.expectEqual(JournalMode.rollback, try headerMode(members[member]));
            try testing.expectEqual(JournalMode.wal, try headerMode(other));
        }
    }
}

test "journal mode: open refuses a native set with every member, or a single file, out of WAL mode, plain WAL and CWAL" {
    // The rollback journal is not a supported native configuration, so
    // members that agree on it are refused as well.
    for (protocols) |protocol| for ([_]bool{ false, true }) |with_store| {
        var paths = Paths.init();
        defer paths.deinit();
        const main_path = try paths.path(0, "main.zova");
        const objects = try paths.path(1, "objects.zova");
        {
            var db = try Database.createWithOptions(main_path, .{ .commit_protocol = protocol });
            defer db.deinit();
            if (with_store) {
                try zova.createObjectStore(objects);
                try db.bindObjectStore(objects);
            }
            _ = try db.putObject("kept");
            _ = try db.checkpoint(.truncate);
        }
        try forceRollback(main_path);
        if (with_store) try forceRollback(objects);
        for ([_]bool{ false, true }) |read_only| {
            try testing.expectError(error.BoundStoreInvalid, Database.openWithOptions(main_path, .{ .read_only = read_only }));
            const detail = filesystem.takeDetail(error.BoundStoreInvalid) orelse return error.TestExpectedDetail;
            try testing.expect(std.mem.indexOf(u8, detail, main_path) != null);
            try testing.expect(std.mem.indexOf(u8, detail, "journal mode, not WAL") != null);
            try testing.expectEqual(JournalMode.rollback, try headerMode(main_path));
            if (with_store) try testing.expectEqual(JournalMode.rollback, try headerMode(objects));
        }
    };
}

test "journal mode: open refuses a CWAL set with a member out of WAL mode and converts nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]usize{ 1, 0 }) |member| {
        var paths = Paths.init();
        defer paths.deinit();
        const members = try mixedSet(&paths, .cwal, member);
        for ([_]bool{ false, true }) |read_only| {
            if (Database.openWithOptions(members[0], .{ .read_only = read_only })) |opened| {
                var db = opened;
                db.deinit();
                return error.TestExpectedError;
            } else |_| {}
            try testing.expectEqual(JournalMode.rollback, try headerMode(members[member]));
            try testing.expectEqual(JournalMode.wal, try headerMode(members[1 - member]));
        }
    }
}

test "journal mode: bind refuses a foreign store before it changes the store's journal mode or contents" {
    for (protocols) |protocol| {
        var paths = Paths.init();
        defer paths.deinit();
        const main_path = try paths.path(0, "main.zova");
        const objects = try paths.path(1, "objects.zova");
        const vectors = try paths.path(2, "vectors.zova");
        const copy = try paths.path(3, "objects-copy.zova");
        // Claimed before, so a CWAL bind checks them once it has claimed
        // them; the #754 tests cover the check before the claim.
        inline for (.{ "vectors", "objects-copy" }) |name| {
            const own = try paths.path(4, name ++ ".zova-cwal-own");
            try std.Io.Dir.cwd().writeFile(@import("database/paths.zig").defaultIo(), .{ .sub_path = own, .data = "" });
        }

        var db = try Database.createWithOptions(main_path, .{ .commit_protocol = protocol });
        defer db.deinit();
        // A vector store bound as an object store.
        try zova.createVectorStore(vectors);
        try forceRollback(vectors);
        try testing.expectError(error.NotZovaDatabase, db.bindObjectStore(vectors));
        try testing.expectEqual(JournalMode.rollback, try headerMode(vectors));
        try testing.expect(!try hasTable(vectors, "_zova_cwal_marker"));

        // A copy of a store the set already binds, under another name.
        try zova.createObjectStore(objects);
        try db.bindObjectStore(objects);
        _ = try db.putObject("bound");
        _ = try db.checkpoint(.truncate);
        const io = @import("database/paths.zig").defaultIo();
        try std.Io.Dir.cwd().copyFile(objects, std.Io.Dir.cwd(), copy, io, .{});
        try forceRollback(copy);
        const before = try metaRows(testing.allocator, copy);
        defer testing.allocator.free(before);
        try testing.expectError(error.BoundStoreExists, db.bindNamedStore(.object, "copy", copy));
        try testing.expectEqual(JournalMode.rollback, try headerMode(copy));
        const after = try metaRows(testing.allocator, copy);
        defer testing.allocator.free(after);
        try testing.expectEqualStrings(before, after);
    }
}

test "journal mode: a bind that cannot put the store in WAL mode fails with Busy and publishes nothing" {
    for (protocols) |protocol| {
        var paths = Paths.init();
        defer paths.deinit();
        const main_path = try paths.path(0, "main.zova");
        const objects = try paths.path(1, "objects.zova");
        try zova.createObjectStore(objects);
        try forceRollback(objects);
        const before = try metaRows(testing.allocator, objects);
        defer testing.allocator.free(before);

        var db = try Database.createWithOptions(main_path, .{ .commit_protocol = protocol });
        defer db.deinit();
        {
            // Another connection's read keeps SQLite from switching.
            var reader = try sqlite.Database.open(objects);
            defer reader.deinit();
            try reader.exec("begin");
            try reader.exec("select count(*) from _zova_meta");
            try testing.expectError(error.Busy, db.bindObjectStore(objects));
            try reader.exec("rollback");
        }
        try testing.expect(try db.namedStoreInfo(testing.allocator, .object, "default") == null);
        try testing.expectEqual(JournalMode.rollback, try headerMode(objects));
        const after = try metaRows(testing.allocator, objects);
        defer testing.allocator.free(after);
        try testing.expectEqualStrings(before, after);
        // The store binds once nothing holds it.
        try db.bindObjectStore(objects);
        try testing.expectEqual(JournalMode.wal, try headerMode(objects));
    }
}
