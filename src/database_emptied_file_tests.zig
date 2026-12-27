//! A file of 0 or 1 byte at the path of a database or a store, with the WAL
//! of the real file still beside it (#792): SQLite deletes such a WAL. Every
//! way to open the file refuses it and changes nothing, so the set has all
//! its commits once the real file is back. Runs in the membership suite.

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
const test_child = @import("test_child.zig");
const support = @import("zova_test_support.zig");
const replication = @import("replication.zig");
const standby_tests = @import("replication_standby_tests.zig");
const Set = @import("database_moved_store_tests.zig").Set;

const Database = zova.Database;
const testing = std.testing;
const a = testing.allocator;

/// Every file and directory below a test's directory, by name.
pub const Files = struct {
    arena: std.heap.ArenaAllocator,
    names: std.StringArrayHashMapUnmanaged([]const u8) = .empty,

    pub fn read(dir: std.Io.Dir) !Files {
        var files: Files = .{ .arena = .init(a) };
        errdefer files.deinit();
        const gpa = files.arena.allocator();
        var top = try dir.openDir(testing.io, ".", .{ .iterate = true });
        defer top.close(testing.io);
        var walker = try top.walk(gpa);
        while (try walker.next(testing.io)) |entry| {
            const name = try gpa.dupe(u8, entry.path);
            const bytes = if (entry.kind == .directory) "a directory" else try dir.readFileAlloc(testing.io, name, gpa, .limited(64 << 20));
            try files.names.put(gpa, name, bytes);
        }
        return files;
    }

    pub fn deinit(files: *Files) void {
        files.arena.deinit();
    }

    /// `now` has the same files with the same bytes. The contents of a
    /// `-shm` do not count: every reader writes there, and it holds nothing
    /// that the WAL does not have.
    pub fn expectSame(files: *const Files, now: *const Files) !void {
        var same = true;
        for (files.names.keys(), files.names.values()) |name, bytes| {
            const other = now.names.get(name) orelse {
                std.debug.print("  gone: {s} ({d} bytes)\n", .{ name, bytes.len });
                same = false;
                continue;
            };
            if (std.mem.eql(u8, bytes, other) or std.mem.endsWith(u8, name, "-shm")) continue;
            std.debug.print("  changed: {s} ({d} bytes, now {d})\n", .{ name, bytes.len, other.len });
            same = false;
        }
        for (now.names.keys()) |name| if (!files.names.contains(name)) {
            std.debug.print("  new: {s}\n", .{name});
            same = false;
        };
        if (!same) return error.FilesChanged;
    }

    /// Put every file back and delete the others.
    pub fn restore(files: *const Files, dir: std.Io.Dir) !void {
        var now = try read(dir);
        defer now.deinit();
        for (now.names.keys()) |name| if (!files.names.contains(name)) try dir.deleteFile(testing.io, name);
        for (files.names.keys(), files.names.values()) |name, bytes| {
            if (std.mem.eql(u8, bytes, "a directory")) continue;
            try dir.writeFile(testing.io, .{ .sub_path = name, .data = bytes });
        }
    }
};

/// The two files SQLite takes for a new database.
const contents = [_][]const u8{ "", "\x00" };

/// `result` is `want`, whose message names the empty file `path` and the WAL
/// or journal beside it.
fn expectRefused(want: anyerror, result: anyerror!void, path: []const u8, suffix: []const u8) !void {
    try testing.expectError(want, result);
    const detail = zova.takeErrorDetail(@errorCast(want)) orelse return error.NoDetail;
    errdefer std.debug.print("detail: {s}\n", .{detail});
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expect(support.testingDetailHas(detail, try std.fmt.bufPrint(&buffer, "{s} is empty", .{path})));
    try testing.expect(support.testingDetailHas(detail, try std.fmt.bufPrint(&buffer, "{s}{s} belongs", .{ path, suffix })));
}

/// Child: commit to main and both stores, then die with the set open.
fn commitAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    const images = try (try db.storeView(.vector, "images")).vectors();
    try db.begin();
    try db.exec("insert into t values (2)");
    _ = try db.putObject("in the WAL");
    try images.createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
    try db.commit();
    test_child.exit(0);
}

/// The set has the commit of `commitAndDie`.
fn expectCommit(main: [:0]const u8) !void {
    for ([_]bool{ true, false }) |read_only| {
        var db = try Database.openWithOptions(main, .{ .read_only = read_only });
        defer db.deinit();
        var stmt = try db.sqlite_db.prepare("select count(*) from t");
        defer stmt.deinit();
        try testing.expect(try stmt.step() == .row);
        try testing.expectEqual(@as(i64, 2), stmt.columnInt64(0));
        var object = try db.getObject(a, zova.objectId("in the WAL"));
        object.deinit(a);
        const images = try (try db.storeView(.vector, "images")).vectors();
        try testing.expect(try images.hasVectorCollection("w"));
    }
}

/// A closed set and other databases that take a file of it.
const Case = struct {
    set: *Set,
    /// The emptied file.
    victim: [:0]const u8,
    /// A healthy database without stores.
    other: [:0]const u8,
    /// A name no file has.
    out: [:0]const u8,
};

const Call = struct {
    name: []const u8,
    run: *const fn (*const Case) anyerror!void,
    /// What it opens: the set, or only the emptied file.
    opens: enum { set, file } = .set,
    /// It takes stores only.
    only_store: bool = false,
    /// It reads no page of the emptied file, so it need not refuse; it
    /// changes no file all the same.
    unread: enum { never, store, always } = .never,
    /// `relocateStores` with this store.
    moves: ?[]const u8 = null,
};

fn openWith(path: [:0]const u8, options: zova.OpenOptions) !void {
    var db = try Database.openWithOptions(path, options);
    db.deinit();
}

const calls = [_]Call{
    .{ .name = "open", .run = struct {
        fn run(case: *const Case) !void {
            try openWith(case.set.main, .{});
        }
    }.run },
    .{ .name = "open read-only", .run = struct {
        fn run(case: *const Case) !void {
            try openWith(case.set.main, .{ .read_only = true });
        }
    }.run },
    .{ .name = "open the file itself", .opens = .file, .run = struct {
        fn run(case: *const Case) !void {
            try openWith(case.victim, .{});
        }
    }.run },
    .{ .name = "open the file itself read-only", .opens = .file, .run = struct {
        fn run(case: *const Case) !void {
            try openWith(case.victim, .{ .read_only = true });
        }
    }.run },
    .{ .name = "openForExtensionInspection", .run = struct {
        fn run(case: *const Case) !void {
            var db = try Database.openForExtensionInspection(case.set.main, .{ .read_only = true });
            db.deinit();
        }
    }.run },
    .{ .name = "openForLogicalInspection", .opens = .file, .run = struct {
        fn run(case: *const Case) !void {
            var db = try zova.openForLogicalInspection(case.victim);
            db.deinit();
        }
    }.run },
    .{ .name = "openCopySource", .run = struct {
        fn run(case: *const Case) !void {
            var db = try Database.openCopySource(case.set.main, zova.bundledExtensionRegistry(), .enforce);
            db.deinit();
        }
    }.run },
    .{ .name = "openRefusedCwalSetForSalvage", .run = struct {
        fn run(case: *const Case) !void {
            var db = try Database.openRefusedCwalSetForSalvageWithExtensions(case.set.main, zova.bundledExtensionRegistry());
            db.deinit();
        }
    }.run },
    .{ .name = "openSqliteReadOnly", .opens = .file, .run = struct {
        fn run(case: *const Case) !void {
            var db = try zova.openSqliteReadOnly(case.victim);
            defer db.deinit();
            try db.exec("select count(*) from sqlite_schema");
        }
    }.run },
    .{ .name = "probeDatabaseFormat", .opens = .file, .run = struct {
        fn run(case: *const Case) !void {
            _ = try zova.probeDatabaseFormat(case.victim);
        }
    }.run },
    .{ .name = "planMigration", .unread = .store, .run = struct {
        fn run(case: *const Case) !void {
            var plan = try zova.planMigration(a, case.set.main, case.out, .{}, zova.bundledExtensionRegistry());
            plan.deinit(a);
        }
    }.run },
    .{ .name = "migrateDatabase", .unread = .store, .run = struct {
        fn run(case: *const Case) !void {
            try zova.migrateDatabase(case.set.main, case.out, .{});
        }
    }.run },
    .{ .name = "restoreBackup", .run = struct {
        fn run(case: *const Case) !void {
            try zova.restoreBackup(case.set.main, case.out, .{});
        }
    }.run },
    .{ .name = "restoreBackupToMemory", .run = struct {
        fn run(case: *const Case) !void {
            var db = try zova.restoreBackupToMemory(case.set.main, .{});
            db.deinit();
        }
    }.run },
    .{ .name = "convertSqliteToZova", .opens = .file, .run = struct {
        fn run(case: *const Case) !void {
            try zova.convertSqliteToZova(case.victim, case.out);
        }
    }.run },
    .{ .name = "inspectPreparedTransactions", .unread = .always, .run = struct {
        fn run(case: *const Case) !void {
            _ = try zova.inspectPreparedTransactions(a, case.set.main);
        }
    }.run },
    .{ .name = "relocateStores", .moves = "objects.zova", .run = struct {
        fn run(case: *const Case) !void {
            _ = try Database.relocateStores(case.set.main, &.{.{ .kind = .object, .path = case.set.objects }}, .{});
        }
    }.run },
    .{ .name = "relocateStores of the other store", .moves = "stores/images.zova", .run = struct {
        fn run(case: *const Case) !void {
            _ = try Database.relocateStores(case.set.main, &.{.{ .kind = .vector, .name = "images", .path = case.set.images }}, .{});
        }
    }.run },
    .{ .name = "bind to another database", .opens = .file, .only_store = true, .run = struct {
        fn run(case: *const Case) !void {
            var db = try Database.open(case.other);
            defer db.deinit();
            try db.bindNamedStore(.object, "taken", case.victim);
        }
    }.run },
    .{ .name = "Producer.open", .run = struct {
        fn run(case: *const Case) !void {
            var producer = try replication.Producer.open(case.set.main, .{});
            producer.close();
        }
    }.run },
    .{ .name = "Standby.open", .unread = .always, .run = struct {
        fn run(case: *const Case) !void {
            var handle = try replication.Standby.open(a, case.set.main);
            handle.close();
        }
    }.run },
};

fn emptiedFiles(replicated: bool) !void {
    var set = try Set.init();
    defer set.deinit();
    if (replicated) {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.enableReplication(.{});
    }
    const other = try set.path("other.zova");
    {
        var db = try Database.create(other);
        db.deinit();
    }
    var child = try cwal_child.spawn(commitAndDie, .{set.main}, .{});
    try testing.expect(try cwal_child.outcome(&child) == .finished);
    var died = try Files.read(set.tmp.dir);
    defer died.deinit();
    const suffix: []const u8 = if (replicated) "-zwal" else "-wal";
    for ([_][]const u8{ "main.zova", "objects.zova", "stores/images.zova" }) |victim| {
        const is_main = std.mem.eql(u8, victim, "main.zova");
        const path = try set.path(victim);
        for (contents) |bytes| for (&calls) |*call| {
            if (call.only_store and is_main) continue;
            errdefer std.debug.print("#792 {s}, {s} has {d} bytes, replicated: {}\n", .{ call.name, victim, bytes.len, replicated });
            try set.tmp.dir.writeFile(testing.io, .{ .sub_path = victim, .data = bytes });
            var before = try Files.read(set.tmp.dir);
            defer before.deinit();
            const result = call.run(&.{ .set = &set, .victim = path, .other = other, .out = try set.path("out.zova") });
            const moved = if (call.moves) |store| std.mem.eql(u8, store, victim) else false;
            const salvage = std.mem.eql(u8, call.name, "openRefusedCwalSetForSalvage");
            const want: anyerror = if (is_main or call.opens == .file or salvage) error.NotZovaDatabase else if (moved) error.BoundStoreInvalid else error.CommitSetNeedsRepair;
            if (call.unread == .always or (call.unread == .store and !is_main)) {
                result catch {};
            } else if (salvage and replicated and !is_main) {
                // Salvage reads no replicating set.
                try testing.expectError(error.CommitSetNeedsRepair, result);
            } else try expectRefused(want, result, path, suffix);
            var after = try Files.read(set.tmp.dir);
            defer after.deinit();
            // The healthy database was open.
            for (after.names.keys(), after.names.values()) |name, data| {
                if (std.mem.startsWith(u8, name, "other.zova")) try before.names.put(before.arena.allocator(), name, data);
            }
            try before.expectSame(&after);
            try died.restore(set.tmp.dir);
        };
    }
    try expectCommit(set.main);
}

test "#792 an empty file in place of a database or store keeps its WAL" {
    if (!cwal_set.available) return error.SkipZigTest;
    try emptiedFiles(false);
}

test "#792 an empty file in place of a replicating set's file keeps its WAL" {
    if (!cwal_set.available) return error.SkipZigTest;
    try emptiedFiles(true);
}

test "#792 ATTACH of an empty file in an application's SQL keeps the file's WAL" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| {
        var set = try Set.init();
        defer set.deinit();
        if (replicated) {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.enableReplication(.{});
        }
        const other = try set.path("other.zova");
        {
            var db = try Database.create(other);
            db.deinit();
        }
        var child = try cwal_child.spawn(commitAndDie, .{set.main}, .{});
        try testing.expect(try cwal_child.outcome(&child) == .finished);
        var died = try Files.read(set.tmp.dir);
        defer died.deinit();
        for ([_][]const u8{ "main.zova", "objects.zova" }) |victim| for (contents) |bytes| for ([_]bool{ false, true }) |read_only| {
            errdefer std.debug.print("#792 {s} has {d} bytes, replicated: {}, read-only: {}\n", .{ victim, bytes.len, replicated, read_only });
            try set.tmp.dir.writeFile(testing.io, .{ .sub_path = victim, .data = bytes });
            var before = try Files.read(set.tmp.dir);
            defer before.deinit();
            {
                var db = try Database.openWithOptions(other, .{ .read_only = read_only });
                defer db.deinit();
                const path = try set.path(victim);
                const sql = try std.fmt.allocPrintSentinel(a, "attach '{s}' as aux", .{path}, 0);
                defer a.free(sql);
                // No handle with a file attaches another (`cwal.authorize`).
                try testing.expectError(error.SqliteError, db.exec(sql));
                try testing.expectEqualStrings("not authorized", db.sqlite_db.errorMessage());
                // The handle works on.
                try db.exec("select count(*) from sqlite_schema");
            }
            var after = try Files.read(set.tmp.dir);
            defer after.deinit();
            // The healthy database was open.
            for (after.names.keys(), after.names.values()) |name, data| {
                if (std.mem.startsWith(u8, name, "other.zova")) try before.names.put(before.arena.allocator(), name, data);
            }
            try before.expectSame(&after);
            try died.restore(set.tmp.dir);
        };
        try expectCommit(set.main);
    }
}

/// Child: bind a third store and die once the bind has committed, before
/// main's database file lists the store.
fn bindAndDie(main: [:0]const u8, late: [:0]const u8) !void {
    cwal_child.setHooks(&.{.{ "CWAL_KILL", "bind-committed" }});
    var db = try Database.open(main);
    try db.bindNamedStore(.vector, "late", late);
}

test "#792 an empty file in place of a store that only main's WAL lists keeps its WAL" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const late = try set.path("late.zova");
    try zova.createVectorStore(late);
    var child = try cwal_child.spawn(bindAndDie, .{ set.main, late }, .{});
    try testing.expect(try cwal_child.outcome(&child) == .killed);
    var died = try Files.read(set.tmp.dir);
    defer died.deinit();
    try testing.expect(std.mem.indexOf(u8, died.names.get("main.zova").?, "late.zova") == null);
    for (contents) |bytes| for ([_]bool{ true, false }) |read_only| {
        errdefer std.debug.print("#792 {d} bytes, read-only: {}\n", .{ bytes.len, read_only });
        try set.tmp.dir.writeFile(testing.io, .{ .sub_path = "late.zova", .data = bytes });
        var before = try Files.read(set.tmp.dir);
        defer before.deinit();
        try expectRefused(error.CommitSetNeedsRepair, openWith(set.main, .{ .read_only = read_only }), late, "-wal");
        var after = try Files.read(set.tmp.dir);
        defer after.deinit();
        // Coordination data, which recovery begins to rebuild before it finds
        // the store in main's WAL.
        try before.names.put(before.arena.allocator(), "main.zova-cwal-snap", after.names.get("main.zova-cwal-snap").?);
        try before.expectSame(&after);
        try died.restore(set.tmp.dir);
    };
    var db = try Database.open(set.main);
    defer db.deinit();
    _ = try db.storeView(.vector, "late");
}

/// Child: apply `envelope` on the standby and die with it open.
fn applyAndDie(main: [:0]const u8, envelope: [:0]const u8) !void {
    const bytes = try standby_tests.readFile(std.heap.c_allocator, envelope);
    var handle = try replication.Standby.open(std.heap.c_allocator, main);
    try handle.receive(bytes);
    _ = try handle.apply(0);
    test_child.exit(0);
}

fn openStandby(main: [:0]const u8) !void {
    var handle = try replication.Standby.open(a, main);
    handle.close();
}

test "#792 an empty file in place of a standby's file keeps its WAL" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: standby_tests.ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    {
        var db = try Database.open(fixture.source.main);
        defer db.deinit();
        try db.exec("create table t(x)");
    }
    try standby_tests.sourcePut(&fixture, "one", "b");
    const envelope = try fixture.source.cut();
    defer a.free(envelope);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "envelope", .data = envelope });
    const saved = try std.fmt.allocPrintSentinel(a, "{s}/envelope", .{fixture.dir}, 0);
    defer a.free(saved);
    var child = try cwal_child.spawn(applyAndDie, .{ fixture.main, saved }, .{});
    try testing.expect(try cwal_child.outcome(&child) == .finished);
    var died = try Files.read(fixture.tmp.dir);
    defer died.deinit();
    var emptied: usize = 0;
    for (died.names.keys()) |wal| {
        // The files of the standby that have a WAL: main and its store.
        const suffix: []const u8 = if (std.mem.endsWith(u8, wal, "-zwal")) "-zwal" else if (std.mem.endsWith(u8, wal, "-wal")) "-wal" else continue;
        const victim = wal[0 .. wal.len - suffix.len];
        if (!std.mem.startsWith(u8, victim, "standby") or died.names.get(wal).?.len == 0) continue;
        emptied += 1;
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ fixture.dir, victim });
        defer a.free(path);
        const is_main = std.mem.eql(u8, victim, "standby.zova");
        for (contents) |bytes| for ([_]bool{ true, false }) |reader| {
            errdefer std.debug.print("#792 {s} has {d} bytes, reader: {}\n", .{ victim, bytes.len, reader });
            try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = victim, .data = bytes });
            var before = try Files.read(fixture.tmp.dir);
            defer before.deinit();
            const result = if (reader) openWith(fixture.main, .{ .read_only = true }) else openStandby(fixture.main);
            try expectRefused(if (is_main) error.NotZovaDatabase else error.CommitSetNeedsRepair, result, path, suffix);
            var after = try Files.read(fixture.tmp.dir);
            defer after.deinit();
            try before.expectSame(&after);
            try died.restore(fixture.tmp.dir);
        };
    }
    try testing.expectEqual(@as(usize, 2), emptied);
    try openStandby(fixture.main);
    var db = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    defer db.deinit();
    const one = try (try db.storeView(.vector, "one")).vectors();
    try testing.expect(try one.hasVector("one", "b"));
}

test "#792 a link to an empty file finds the WAL beside the file" {
    if (!cwal_set.available or @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    var child = try cwal_child.spawn(commitAndDie, .{set.main}, .{});
    try testing.expect(try cwal_child.outcome(&child) == .finished);
    var died = try Files.read(set.tmp.dir);
    defer died.deinit();
    const link = try set.path("stores/link.zova");
    try set.tmp.dir.writeFile(testing.io, .{ .sub_path = "main.zova", .data = "" });
    try set.tmp.dir.symLink(testing.io, "../main.zova", "stores/link.zova", .{});
    for ([_]bool{ true, false }) |read_only| {
        try testing.expectError(error.NotZovaDatabase, openWith(link, .{ .read_only = read_only }));
        try testing.expect(support.testingDetailHas(zova.takeErrorDetail(error.NotZovaDatabase) orelse return error.NoDetail, "main.zova-wal belongs"));
    }
    try testing.expectError(error.NotZovaDatabase, zova.openSqliteReadOnly(link));
    try set.tmp.dir.deleteFile(testing.io, "stores/link.zova");
    try set.tmp.dir.writeFile(testing.io, .{ .sub_path = "main.zova", .data = died.names.get("main.zova").? });
    try expectCommit(set.main);
}

test "#792 an empty file in place of a 1.x or SQLite database keeps its rollback journal" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const old = try set.path("old.zova");
    const out = try set.path("out.zova");
    try set.tmp.dir.writeFile(testing.io, .{ .sub_path = "old.zova-journal", .data = "a journal" });
    for (contents) |bytes| {
        try set.tmp.dir.writeFile(testing.io, .{ .sub_path = "old.zova", .data = bytes });
        var before = try Files.read(set.tmp.dir);
        defer before.deinit();
        try expectRefused(error.NotZovaDatabase, zova.migrateDatabase(old, out, .{}), old, "-journal");
        try expectRefused(error.NotZovaDatabase, zova.convertSqliteToZova(old, out), old, "-journal");
        try expectRefused(error.NotZovaDatabase, openWith(old, .{}), old, "-journal");
        var after = try Files.read(set.tmp.dir);
        defer after.deinit();
        try before.expectSame(&after);
    }
}

test "#792 an empty file without a WAL gives the errors it gave before" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const path = try set.path("empty.zova");
    try set.tmp.dir.writeFile(testing.io, .{ .sub_path = "empty.zova", .data = "" });
    // An empty WAL holds nothing to lose.
    try set.tmp.dir.writeFile(testing.io, .{ .sub_path = "empty.zova-wal", .data = "" });
    try testing.expectError(error.NotZovaDatabase, openWith(path, .{}));
    try testing.expect(zova.takeErrorDetail(error.NotZovaDatabase) == null);
    try zova.convertSqliteToZova(path, try set.path("out.zova"));
}
