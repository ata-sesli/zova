//! Store files that something other than Zova copied or replaced
//! (notes/cwal-store-file-safety.md): a file copy of main meets the
//! original's stores (#632), and a store was replaced while the set was closed
//! (#631). Runs in the membership suite, whose build has the CWAL test hooks.

const std = @import("std");
const builtin = @import("builtin");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
const support = @import("zova_test_support.zig");
const test_child = @import("test_child.zig");
const Set = @import("database_moved_store_tests.zig").Set;
const replication = @import("replication.zig");
const standby_tests = if (cwal_set.available) @import("replication_standby_tests.zig") else struct {};
const relocate_tests = @import("database_relocate_tests.zig");
const export_tests = if (cwal_set.available) @import("replication_export_tests.zig") else struct {};

const Database = zova.Database;
const StoreMove = zova.StoreMove;
const testing = std.testing;
const a = testing.allocator;

/// A copy whose modification time is its own: Windows' clock moves every
/// 15.6 ms.
fn copy(set: *Set, from: []const u8, to: []const u8) !void {
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try set.tmp.dir.copyFile(from, set.tmp.dir, to, testing.io, .{});
    try testing.io.sleep(.fromMilliseconds(20), .awake);
}

fn delete(set: *Set, name: []const u8) !void {
    set.tmp.dir.deleteFile(testing.io, name) catch |err| if (err != error.FileNotFound) return err;
}

fn read(set: *Set, name: []const u8) ![]u8 {
    return set.tmp.dir.readFileAlloc(testing.io, name, a, .limited(64 << 20));
}

/// Commit main and both stores through the database at `path`.
fn commitAll(path: [:0]const u8) !void {
    var db = try Database.open(path);
    defer db.deinit();
    try commitWith(&db);
}

fn commitWith(db: *Database) !void {
    const images = try (try db.storeView(.vector, "images")).vectors();
    try db.begin();
    errdefer db.rollback() catch {};
    try db.exec("insert into t values ((select count(*) + 1 from t))");
    var name: [32]u8 = undefined;
    var stmt = try db.sqlite_db.prepare("select count(*) from t");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    const text = try std.fmt.bufPrint(&name, "row{d}", .{stmt.columnInt64(0)});
    _ = try db.putObject(text);
    try images.createVectorCollection(text, .{ .dimensions = 2, .metric = .l2 });
    try stmt.reset();
    try db.commit();
}

/// The database at `path` opens, has `rows` rows in main, and each of its
/// commits after the first in both stores.
fn expectRows(path: [:0]const u8, rows: i64) !void {
    for ([_]bool{ true, false }) |read_only| {
        var db = try Database.openWithOptions(path, .{ .read_only = read_only });
        defer db.deinit();
        var stmt = try db.sqlite_db.prepare("select count(*) from t");
        defer stmt.deinit();
        try testing.expect(try stmt.step() == .row);
        try testing.expectEqual(rows, stmt.columnInt64(0));
        const images = try (try db.storeView(.vector, "images")).vectors();
        var row: i64 = 2;
        while (row <= rows) : (row += 1) {
            var name: [32]u8 = undefined;
            const text = try std.fmt.bufPrint(&name, "row{d}", .{row});
            var object = try db.getObject(a, zova.objectId(text));
            object.deinit(a);
            try testing.expect(try images.hasVectorCollection(text));
        }
    }
}

fn expectDetail(err: zova.Error, parts: []const []const u8) !void {
    const detail = zova.takeErrorDetail(err) orelse return error.TestUnexpectedResult;
    for (parts) |part| if (!support.testingDetailHas(detail, part)) {
        std.debug.print("no \"{s}\" in: {s}\n", .{ part, detail });
        return error.TestUnexpectedResult;
    };
}

/// Neither kind of open gives the database at `path` the stores that
/// `original` lists, and the refusals change neither the stores nor `path`.
fn expectShared(set: *Set, path: [:0]const u8, original: []const u8) !void {
    const names = [_][]const u8{ "objects.zova", "stores/images.zova", "objects.zova-cwal-own", "stores/images.zova-cwal-own" };
    var before: [names.len][]u8 = undefined;
    var read_count: usize = 0;
    defer for (before[0..read_count]) |bytes| a.free(bytes);
    for (names) |name| {
        before[read_count] = try read(set, name);
        read_count += 1;
    }
    for ([_]bool{ false, true }) |read_only| {
        if (Database.openWithOptions(path, .{ .read_only = read_only })) |opened| {
            var db = opened;
            db.deinit();
            return error.CopyOpened;
        } else |err| if (err != error.MemberOwned) return err;
        try expectDetail(error.MemberOwned, &.{ std.fs.path.basename(original), "zova backup", "zova relocate-stores" });
    }
    for (names, before) |name, bytes| {
        const now = try read(set, name);
        defer a.free(now);
        try testing.expectEqualSlices(u8, bytes, now);
    }
}

fn setMutation(name: []const u8) void {
    cwal.fault.mutate = name;
}

test "#632 a file copy of main does not open with the original's stores, and the original keeps working" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try copy(&set, "main.zova", "copy.zova");
    const copied = try set.path("copy.zova");
    try expectShared(&set, copied, set.main);
    try expectRows(set.main, 1);
    {
        // The same while the original is open, which holds the stores.
        var db = try Database.open(set.main);
        defer db.deinit();
        try expectShared(&set, copied, set.main);
        try commitWith(&db);
        try expectShared(&set, copied, set.main);
    }
    try expectShared(&set, copied, set.main);
    try commitAll(set.main);
    try expectRows(set.main, 3);
}

test "#632 mutation shared-store-taken: a commit through the copy makes the original unusable" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try copy(&set, "main.zova", "copy.zova");
    const copied = try set.path("copy.zova");
    setMutation("shared-store-taken");
    defer setMutation("");
    try commitAll(copied);
    try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
}

/// Every file name of the set's directory that starts with `from`, copied
/// to the same name with `to` in its place.
fn copyFiles(set: *Set, from: []const u8, to: []const u8, side_files: bool) !void {
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    const dir_name = std.fs.path.dirname(from) orelse ".";
    var dir = try set.tmp.dir.openDir(testing.io, dir_name, .{ .iterate = true });
    defer dir.close(testing.io);
    var names: std.ArrayList([]const u8) = .empty;
    const base = std.fs.path.basename(from);
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, base)) continue;
        if (entry.name.len != base.len and !side_files) continue;
        try names.append(set.arena.allocator(), try set.arena.allocator().dupe(u8, entry.name));
    }
    for (names.items) |name| {
        const target = try std.fmt.allocPrint(set.arena.allocator(), "{s}{s}", .{ to, name[base.len..] });
        try dir.copyFile(name, set.tmp.dir, target, testing.io, .{});
    }
}

/// The copy `copy.zova` gets its own copies of both stores.
fn relocateCopy(set: *Set, side_files: bool) !void {
    try copyFiles(set, "main.zova", "copy.zova", side_files);
    try copyFiles(set, "objects.zova", "o.zova", side_files);
    try copyFiles(set, "stores/images.zova", "i.zova", side_files);
    _ = try Database.relocateStores(try set.path("copy.zova"), &.{
        .{ .kind = .object, .path = try set.path("o.zova") },
        .{ .kind = .vector, .name = "images", .path = try set.path("i.zova") },
    }, .{});
}

/// Whichever files were copied with it, a copy with its own store files is
/// a database of its own.
fn copyWithStores(side_files: bool, original_open: bool) !void {
    var set = try Set.init();
    defer set.deinit();
    {
        var db: ?Database = if (original_open) try Database.open(set.main) else null;
        defer if (db) |*open| open.deinit();
        try relocateCopy(&set, side_files);
    }
    const copied = try set.path("copy.zova");
    try expectRows(copied, 1);
    try commitAll(copied);
    try commitAll(set.main);
    try commitAll(set.main);
    try expectRows(copied, 2);
    try expectRows(set.main, 3);
}

test "#632 relocateStores gives a copy its own store files although the original's are in place" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |side_files| for ([_]bool{ false, true }) |original_open| try copyWithStores(side_files, original_open);
}

test "#632 mutation relocate-original-in-way: a copy cannot get its own store files" {
    if (!cwal_set.available) return error.SkipZigTest;
    setMutation("relocate-original-in-way");
    defer setMutation("");
    try testing.expectError(error.BoundStoreExists, copyWithStores(false, false));
}

test "#632 mutation shared-any-file: a copy that has its own files is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    // The copied record of a store names the original.
    setMutation("shared-any-file");
    defer setMutation("");
    try testing.expectError(error.MemberOwned, copyWithStores(true, false));
}

test "#632 relocateStores refuses a copy that would keep, or get, a store of the original" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try copy(&set, "main.zova", "copy.zova");
    try copy(&set, "stores/images.zova", "i.zova");
    const copied = try set.path("copy.zova");
    const images: StoreMove = .{ .kind = .vector, .name = "images", .path = try set.path("i.zova") };
    const cases = [_][]const StoreMove{
        // `objects.zova` stays shared.
        &.{images},
        // The stores as they are.
        &.{ images, .{ .kind = .object, .path = set.objects } },
        &.{ .{ .kind = .vector, .name = "images", .path = set.images }, .{ .kind = .object, .path = set.objects } },
    };
    for ([_]bool{ false, true }) |original_open| {
        var db: ?Database = if (original_open) try Database.open(set.main) else null;
        defer if (db) |*open| open.deinit();
        for (cases) |moves| {
            try testing.expectError(error.MemberOwned, Database.relocateStores(copied, moves, .{}));
            try expectDetail(error.MemberOwned, &.{ "main.zova", "zova backup" });
        }
    }
    try expectRows(set.main, 1);
    {
        setMutation("relocate-shared");
        defer setMutation("");
        _ = try Database.relocateStores(copied, cases[0], .{});
    }
}

test "#632 a set whose main was moved, linked or replaced opens" {
    if (!cwal_set.available) return error.SkipZigTest;
    { // Renamed: nothing is at the recorded path.
        var set = try Set.init();
        defer set.deinit();
        try set.rename("main.zova", "renamed.zova");
        const renamed = try set.path("renamed.zova");
        try commitAll(renamed);
        try expectRows(renamed, 2);
    }
    { // Moved to another file system: a new file, and the old one is gone.
        var set = try Set.init();
        defer set.deinit();
        try copy(&set, "main.zova", "moved.zova");
        try delete(&set, "main.zova");
        const moved = try set.path("moved.zova");
        try commitAll(moved);
        try expectRows(moved, 2);
    }
    { // Replaced in place, as by a restore.
        var set = try Set.init();
        defer set.deinit();
        try copy(&set, "main.zova", "restored.zova");
        try delete(&set, "main.zova");
        try set.rename("restored.zova", "main.zova");
        try commitAll(set.main);
        try expectRows(set.main, 2);
    }
    { // Through a link to its directory.
        var set = try Set.init();
        defer set.deinit();
        var target: [std.fs.max_path_bytes]u8 = undefined;
        const dir = target[0..try set.tmp.dir.realPath(testing.io, &target)];
        const link = try std.fmt.allocPrint(set.arena.allocator(), "{s}-link", .{dir});
        try support.testingLinkDirectory(dir, link);
        defer std.Io.Dir.cwd().deleteFile(testing.io, link) catch std.Io.Dir.cwd().deleteDir(testing.io, link) catch {};
        const linked = try std.fmt.allocPrintSentinel(set.arena.allocator(), "{s}/main.zova", .{link}, 0);
        try commitAll(linked);
        try commitAll(set.main);
        try expectRows(linked, 3);
    }
}

test "#632 mutations shared-with-gone and shared-with-itself: a moved and a replaced main are refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "shared-with-gone", "shared-with-itself" }) |mutation| {
        var set = try Set.init();
        defer set.deinit();
        try copy(&set, "main.zova", "moved.zova");
        try delete(&set, "main.zova");
        const gone = std.mem.eql(u8, mutation, "shared-with-gone");
        if (!gone) try set.rename("moved.zova", "main.zova");
        setMutation(mutation);
        defer setMutation("");
        if (Database.openWithOptions(if (gone) try set.path("moved.zova") else set.main, .{ .busy_timeout_ms = 50 })) |opened| {
            var db = opened;
            db.deinit();
            return error.MutationNotCaught;
        } else |err| try testing.expectEqual(if (gone) error.MemberOwned else error.Busy, err);
    }
}

/// Make `owner` the database that the record of `store` names.
fn writeRecord(set: *Set, store: []const u8, owner: []const u8) !void {
    const record = try read(set, "main.zova-cwal-own");
    defer a.free(record);
    const text = try std.mem.replaceOwned(u8, set.arena.allocator(), record, "main.zova", owner);
    const name = try std.fmt.allocPrint(set.arena.allocator(), "{s}-cwal-own", .{store});
    try set.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text });
}

/// `images` is unbound from main and bound to `second.zova`; then the
/// second database opens it although its record names main, which still has
/// a row of its own for the file, as 2.0.0-alpha.1 could leave it (#716).
fn boundTwice(set: *Set) ![:0]const u8 {
    const second = try set.path("second.zova");
    {
        var db = try Database.create(second);
        defer db.deinit();
        try db.exec("create table t(x)");
        setMutation("bind-over-listed");
        defer setMutation("");
        try db.bindNamedStore(.vector, "images", set.images);
        try db.bindNamedStore(.object, "default", blk: {
            const objects = try set.path("second-objects.zova");
            try zova.createObjectStore(objects);
            break :blk objects;
        });
    }
    try writeRecord(set, "stores/images.zova", "main.zova");
    return second;
}

test "#632 a store that was bound to another database since opens there" {
    if (!cwal_set.available) return error.SkipZigTest;
    { // The ordinary way.
        var set = try Set.init();
        defer set.deinit();
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.unbindNamedStore(.vector, "images");
        }
        const second = try set.path("second.zova");
        {
            var db = try Database.create(second);
            defer db.deinit();
            try db.bindNamedStore(.vector, "images", set.images);
        }
        for ([_][:0]const u8{ second, set.main, second }) |path| {
            var db = try Database.open(path);
            defer db.deinit();
            var stores = try db.listStores(a);
            defer stores.deinit(a);
            try testing.expectEqual(@as(usize, 1), stores.items.len);
        }
    }
    {
        var set = try Set.init();
        defer set.deinit();
        try commitAll(try boundTwice(&set));
    }
}

test "#632 mutation shared-any-binding: a row of an earlier binding takes the store away" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const second = try boundTwice(&set);
    setMutation("shared-any-binding");
    defer setMutation("");
    try testing.expectError(error.MemberOwned, Database.open(second));
}

/// Child: bind a store and die before main's checkpoint, so only main's WAL
/// lists it.
fn bindAndDie(main: [:0]const u8, store: [:0]const u8) !void {
    cwal_child.setHooks(&.{.{ "CWAL_KILL", "bind-committed" }});
    var db = try Database.open(main);
    defer db.deinit();
    try db.bindNamedStore(.vector, "more", store);
    return error.TestUnexpectedResult;
}

/// `solo.zova` has one store, which only its WAL lists, and is copied with
/// its WAL. The copy is refused as it was, and the original has the store.
fn copyWithWalList(original_open: bool) !void {
    var set = try Set.init();
    defer set.deinit();
    const solo = try set.path("solo.zova");
    const more = try set.path("more.zova");
    try zova.createVectorStore(more);
    {
        var db = try Database.create(solo);
        db.deinit();
    }
    var child = try cwal_child.spawn(bindAndDie, .{ solo, more }, .{});
    try testing.expect(try cwal_child.outcome(&child) == .killed);
    try copyFiles(&set, "solo.zova", "copy.zova", true);
    const wal = try read(&set, "copy.zova-wal");
    defer a.free(wal);
    try testing.expect(wal.len > 32);
    {
        var db: ?Database = if (original_open) try Database.open(solo) else null;
        defer if (db) |*open| open.deinit();
        if (Database.open(try set.path("copy.zova"))) |opened| {
            var copied = opened;
            copied.deinit();
            return error.CopyOpened;
        } else |err| try testing.expectEqual(error.MemberOwned, err);
        try expectDetail(error.MemberOwned, &.{ "solo.zova", "zova backup" });
    }
    const now = try read(&set, "copy.zova-wal");
    defer a.free(now);
    try testing.expectEqualSlices(u8, wal, now);
    var db = try Database.open(solo);
    defer db.deinit();
    var stores = try db.listStores(a);
    defer stores.deinit(a);
    try testing.expectEqual(@as(usize, 1), stores.items.len);
}

test "#632 a copy of main and its WAL, which alone lists a store, is refused and keeps the list" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |original_open| try copyWithWalList(original_open);
}

test "#632 mutation shared-refused-late: the copy's recovery drops the store from its list" {
    if (!cwal_set.available) return error.SkipZigTest;
    setMutation("shared-refused-late");
    defer setMutation("");
    for ([_]bool{ false, true }) |original_open| try testing.expectError(error.CopyOpened, copyWithWalList(original_open));
}

// What the check cannot see, or answers with a refusal that needs a person
// (notes/cwal-store-file-safety.md section 2.3).
test "#632 limits: without its record a store is taken, and the last opener of a shared store has it" {
    if (!cwal_set.available) return error.SkipZigTest;
    { // The records were deleted.
        var set = try Set.init();
        defer set.deinit();
        try copy(&set, "main.zova", "copy.zova");
        try delete(&set, "objects.zova-cwal-own");
        try delete(&set, "stores/images.zova-cwal-own");
        try expectRows(try set.path("copy.zova"), 1);
        // From here on the copy has them, and the original is refused until
        // the copy is gone.
        try expectShared(&set, set.main, "copy.zova");
        try delete(&set, "copy.zova");
        try expectRows(set.main, 1);
    }
    { // An original that nobody uses any more blocks its copy, until it is gone.
        var set = try Set.init();
        defer set.deinit();
        try copy(&set, "main.zova", "copy.zova");
        try expectShared(&set, try set.path("copy.zova"), set.main);
        try delete(&set, "main.zova");
        try commitAll(try set.path("copy.zova"));
        try expectRows(try set.path("copy.zova"), 2);
    }
    { // The other main cannot be read as a database.
        var set = try Set.init();
        defer set.deinit();
        try copy(&set, "main.zova", "copy.zova");
        try set.tmp.dir.writeFile(testing.io, .{ .sub_path = "main.zova", .data = "not a database" });
        try expectRows(try set.path("copy.zova"), 1);
    }
}

test "#632 one shared store of 30 refuses the copy" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    var moves: [30]StoreMove = undefined;
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        for (0..28) |i| {
            const name = try std.fmt.allocPrint(set.arena.allocator(), "s{d}", .{i});
            const path = try set.path(try std.fmt.allocPrint(set.arena.allocator(), "s{d}.zova", .{i}));
            try zova.createVectorStore(path);
            try db.bindNamedStore(.vector, name, path);
            const own = try std.fmt.allocPrint(set.arena.allocator(), "c{d}.zova", .{i});
            moves[i] = .{ .kind = .vector, .name = name, .path = try set.path(own) };
        }
    }
    try copy(&set, "main.zova", "copy.zova");
    const copied = try set.path("copy.zova");
    try expectShared(&set, copied, set.main);
    for (0..28) |i| try set.tmp.dir.copyFile(try std.fmt.allocPrint(set.arena.allocator(), "s{d}.zova", .{i}), set.tmp.dir, std.fs.path.basename(moves[i].path), testing.io, .{});
    try copy(&set, "objects.zova", "o.zova");
    try copy(&set, "stores/images.zova", "i.zova");
    moves[28] = .{ .kind = .object, .path = try set.path("o.zova") };
    moves[29] = .{ .kind = .vector, .name = "images", .path = try set.path("i.zova") };
    try testing.expectError(error.MemberOwned, Database.relocateStores(copied, moves[0..29], .{}));
    _ = try Database.relocateStores(copied, &moves, .{});
    try commitAll(copied);
    try commitAll(set.main);
    try expectRows(copied, 2);
    try expectRows(set.main, 2);
}

/// Child: the first process that opens a set after its copy was made, and
/// commits.
fn commitChild(main: [:0]const u8) !void {
    try commitAll(main);
}

test "#632 a set whose process is killed at any event keeps its stores from a copy" {
    if (!cwal_set.available) return error.SkipZigTest;
    var at: usize = 1;
    while (at < 2000) : (at += 5) {
        var set = try Set.init();
        defer set.deinit();
        try copy(&set, "main.zova", "copy.zova");
        var text: [16]u8 = undefined;
        const event = try std.fmt.bufPrint(&text, "{d}", .{at});
        var child = try cwal_child.spawn(commitChild, .{set.main}, .{ .env = &.{.{ "CWAL_CRASH_AT", event }} });
        const outcome = try cwal_child.outcome(&child);
        try testing.expect(outcome != .failed);
        try expectShared(&set, try set.path("copy.zova"), set.main);
        var db = try Database.open(set.main);
        defer db.deinit();
        try commitWith(&db);
        if (outcome == .finished) return;
    }
    return error.TestUnexpectedResult;
}

// ---------------------------------------------------------------------------
// A store file that something other than Zova replaced while the set was
// closed (#631)
// ---------------------------------------------------------------------------

/// One object in the object store alone, which leaves main as it is, by
/// design (#310).
fn commitObject(set: *Set, text: []const u8) !void {
    var db = try Database.open(set.main);
    defer db.deinit();
    _ = try db.putObject(text);
}

fn hasObject(set: *Set, text: []const u8) !bool {
    var db = try Database.openWithOptions(set.main, .{ .read_only = true });
    defer db.deinit();
    return db.hasObject(zova.objectId(text));
}

const member_files = [_][]const u8{ "main.zova", "objects.zova", "stores/images.zova" };

/// Both opens refuse the set because of `objects.zova`, twice, and change no
/// database file.
fn expectChanged(set: *Set) !void {
    var before: [member_files.len][]u8 = undefined;
    var read_count: usize = 0;
    defer for (before[0..read_count]) |bytes| a.free(bytes);
    for (member_files) |name| {
        before[read_count] = try read(set, name);
        read_count += 1;
    }
    for ([_]bool{ false, true, false, true }) |read_only| {
        if (Database.openWithOptions(set.main, .{ .read_only = read_only })) |opened| {
            var db = opened;
            db.deinit();
            return error.ChangedStoreOpened;
        } else |err| if (err != error.CommitSetNeedsRepair) return err;
        try expectDetail(error.CommitSetNeedsRepair, &.{ "objects.zova", "older copy", "zova relocate-stores" });
    }
    for (member_files, before) |name, bytes| {
        const now = try read(set, name);
        defer a.free(now);
        try testing.expectEqualSlices(u8, bytes, now);
    }
}

/// The set was closed, a copy of `objects.zova` made, then `later` committed,
/// and the copy put in the store's place. Its own file is `newest.zova`.
fn olderObjects(set: *Set, later: enum { store, all }) !void {
    try copy(set, "objects.zova", "older.zova");
    switch (later) {
        .store => try commitObject(set, "later"),
        .all => try commitAll(set.main),
    }
    try set.rename("objects.zova", "newest.zova");
    try set.rename("older.zova", "objects.zova");
}

fn acceptObjects(set: *Set) !u32 {
    const result = try Database.relocateStores(set.main, &.{.{ .kind = .object, .path = set.objects }}, .{});
    return result.unproven;
}

test "#631 an older copy of a store at its path is refused after a clean close, and its own file put back opens" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |all| {
        var set = try Set.init();
        defer set.deinit();
        try olderObjects(&set, if (all) .all else .store);
        try expectChanged(&set);
        try set.rename("newest.zova", "objects.zova");
        if (all) try expectRows(set.main, 2) else try testing.expect(try hasObject(&set, "later"));
    }
}

test "#631 mutation changed-unseen: the set opens without the later object" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try olderObjects(&set, .store);
    setMutation("changed-unseen");
    defer setMutation("");
    try testing.expect(!try hasObject(&set, "later"));
}

test "#631 relocateStores with the present path accepts the file, as unproven" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try olderObjects(&set, .store);
    try expectChanged(&set);
    try testing.expectEqual(@as(u32, 1), try acceptObjects(&set));
    try testing.expect(!try hasObject(&set, "later"));
    try testing.expect(try hasObject(&set, "payload"));
    try commitAll(set.main);
    try expectRows(set.main, 2);
    // Nothing is left to accept.
    try testing.expectEqual(@as(u32, 0), try acceptObjects(&set));
}

/// Child: relocate the object store, whose commit to main cannot be written.
fn relocateFails(main: [:0]const u8, path: [:0]const u8) !void {
    cwal_child.setHooks(&.{ .{ "CWAL_FAIL_TAG", "write-wal" }, .{ "CWAL_FAIL_AT", "1" }, .{ "CWAL_FAIL_KIND", "full" } });
    _ = Database.relocateStores(main, &.{.{ .kind = .object, .path = path }}, .{}) catch return;
    return error.TestUnexpectedResult;
}

/// The older file is at a new path, and its relocation fails: it is accepted
/// nowhere.
fn failedAcceptance(mutation: []const u8) !void {
    var set = try Set.init();
    defer set.deinit();
    try olderObjects(&set, .store);
    try set.rename("objects.zova", "moved.zova");
    var child = try cwal_child.spawn(relocateFails, .{ set.main, try set.path("moved.zova") }, .{ .env = &.{.{ "CWAL_MUTATE", mutation }} });
    try testing.expect(try cwal_child.outcome(&child) == .finished);
    try set.rename("moved.zova", "objects.zova");
    try expectChanged(&set);
}

test "#631 a relocation that fails to save accepts nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    try failedAcceptance("");
}

test "#631 mutation changed-stamp-lost: a failed relocation accepts the file" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectError(error.ChangedStoreOpened, failedAcceptance("changed-stamp-lost,live-accepted-early"));
}

/// `images` was moved, the older object store is at its path, and the
/// relocation names `images` alone. Returns the relocation of both.
fn relocateImagesOnly(set: *Set) ![2]StoreMove {
    try olderObjects(set, .store);
    try set.rename("stores/images.zova", "images.zova");
    const both = [_]StoreMove{
        .{ .kind = .vector, .name = "images", .path = try set.path("images.zova") },
        .{ .kind = .object, .path = set.objects },
    };
    if (Database.relocateStores(set.main, both[0..1], .{})) |_| return error.ChangedStoreOpened else |err| if (err != error.CommitSetNeedsRepair) return err;
    try expectDetail(error.CommitSetNeedsRepair, &.{ "object_store \"default\"", "objects.zova", "does not name it" });
    return both;
}

test "#631 a relocation accepts no changed store that it does not name" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |source| {
        var set = try Set.init();
        defer set.deinit();
        if (source) {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.enableReplication(.{});
        }
        const both = try relocateImagesOnly(&set);
        // The next opens still refuse the set, and the next relocation too.
        try set.rename("images.zova", "stores/images.zova");
        try expectChanged(&set);
        try set.rename("stores/images.zova", "images.zova");
        try testing.expectError(error.CommitSetNeedsRepair, Database.relocateStores(set.main, both[0..1], .{}));
        if (source) {
            // Its own files back: nothing interrupted the history.
            try set.rename("images.zova", "stores/images.zova");
            try set.rename("objects.zova", "older.zova");
            try set.rename("newest.zova", "objects.zova");
            try testing.expect(!try historyInvalidated(&set));
            try testing.expect(try hasObject(&set, "later"));
            try set.rename("objects.zova", "newest.zova");
            try set.rename("older.zova", "objects.zova");
            try set.rename("stores/images.zova", "images.zova");
        }
        // Only the object store's file is unproven.
        const result = try Database.relocateStores(set.main, &both, .{});
        try testing.expectEqual(@as(u32, 2), result.unproven);
        try testing.expect(!try hasObject(&set, "later"));
        try testing.expect(try hasObject(&set, "payload"));
        if (source) try testing.expect(try historyInvalidated(&set));
        try commitAll(set.main);
        try expectRows(set.main, 2);
    }
}

test "#631 mutation relocate-unnamed-changed: a relocation of one store accepts another" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    setMutation("relocate-unnamed-changed");
    defer setMutation("");
    try testing.expectError(error.ChangedStoreOpened, relocateImagesOnly(&set));
    try testing.expect(!try hasObject(&set, "later"));
}

/// What changes a store's file but not its contents or its size and time.
fn harmless(change: enum { renamed, linked, rights, copied }) !void {
    var set = try Set.init();
    defer set.deinit();
    try commitObject(&set, "later");
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    switch (change) {
        .renamed => {
            try set.rename("objects.zova", "away.zova");
            try set.rename("away.zova", "objects.zova");
        },
        .linked => {
            // std has no hard link on Windows.
            try @import("database/migration_publication.zig").hardLink(set.objects, try set.path("link.zova"));
            try delete(&set, "link.zova");
        },
        .rights => {
            if (@import("builtin").os.tag == .windows) return;
            for ([_]std.posix.mode_t{ 0o600, 0o644 }) |mode| {
                const file = try set.tmp.dir.openFile(testing.io, "objects.zova", .{});
                defer file.close(testing.io);
                try file.setPermissions(testing.io, .fromMode(mode));
            }
        },
        .copied => {
            try copyWithTime(&set, "objects.zova", "same.zova");
            try delete(&set, "objects.zova");
            try set.rename("same.zova", "objects.zova");
        },
    }
    try testing.expect(try hasObject(&set, "later"));
    try commitAll(set.main);
    try expectRows(set.main, 2);
}

fn touch(set: *Set, name: []const u8) !void {
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    const file = try set.tmp.dir.openFile(testing.io, name, .{ .mode = .read_write });
    defer file.close(testing.io);
    try file.setTimestampsNow(testing.io);
}

pub fn copyWithTime(set: *Set, from: []const u8, to: []const u8) !void {
    try copy(set, from, to);
    const stat = try set.tmp.dir.statFile(testing.io, from, .{});
    const file = try set.tmp.dir.openFile(testing.io, to, .{ .mode = .read_write });
    defer file.close(testing.io);
    try file.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = stat.mtime } });
}

test "#631 a store that was renamed, linked, copied with its time or given other rights opens" {
    if (!cwal_set.available) return error.SkipZigTest;
    try harmless(.renamed);
    try harmless(.linked);
    try harmless(.rights);
    try harmless(.copied);
}

test "#631 mutation changed-by-identity: a store that was copied with its time is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    setMutation("changed-by-identity");
    defer setMutation("");
    try testing.expectError(error.CommitSetNeedsRepair, harmless(.copied));
}

/// The whole set as it was before its last commit, as a file backup gives it.
fn restoreWhole(with_times: bool) !void {
    var set = try Set.init();
    defer set.deinit();
    const backups = [_][]const u8{ "b-main.zova", "b-objects.zova", "b-images.zova" };
    for (member_files, backups) |name, backup| try copyWithTime(&set, name, backup);
    try commitAll(set.main);
    for (member_files, backups) |name, backup| {
        try delete(&set, name);
        try (if (with_times) copyWithTime(&set, backup, name) else copy(&set, backup, name));
    }
    try expectRows(set.main, 1);
    try commitAll(set.main);
    try expectRows(set.main, 2);
}

test "#631 a set that was restored whole opens, with and without its files' times" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |with_times| try restoreWhole(with_times);
}

test "#631 mutation changed-with-main: a set that was restored whole is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    setMutation("changed-with-main");
    defer setMutation("");
    try testing.expectError(error.CommitSetNeedsRepair, restoreWhole(false));
}

test "#631 a store that was touched, or written by another program, is refused and can be accepted" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |written| {
        var set = try Set.init();
        defer set.deinit();
        if (written) {
            try testing.io.sleep(.fromMilliseconds(20), .awake);
            var db = try sqlite.Database.open(set.objects);
            defer db.deinit();
            try db.exec("create table other_program(x)");
        } else {
            try touch(&set, "objects.zova");
        }
        try expectChanged(&set);
        _ = try acceptObjects(&set);
        try commitAll(set.main);
        try expectRows(set.main, 2);
    }
}

/// The last close left frames in the images store's WAL, so that store got
/// no stamp. Its file cannot be refused for that, and another store's file is
/// compared all the same.
fn closedWithoutStamp(touched: ?[]const u8) !void {
    var set = try Set.init();
    defer set.deinit();
    _ = try relocate_tests.moveWithKeptWal(&set, .prepared_store, true);
    try set.rename("images.zova", "stores/images.zova");
    try set.rename("images.zova-wal", "stores/images.zova-wal");
    if (touched) |name| {
        try touch(&set, name);
        try testing.expectError(error.CommitSetNeedsRepair, hasObject(&set, "payload"));
        return expectDetail(error.CommitSetNeedsRepair, &.{ std.fs.path.basename(name), "older copy" });
    }
    try testing.expect(try hasObject(&set, "payload"));
}

test "#631 a close that left a store no stamp says nothing of that store alone" {
    if (!cwal_set.available) return error.SkipZigTest;
    try closedWithoutStamp(null);
    try closedWithoutStamp("objects.zova");
    // Its last checkpoint left it one in `live`.
    try closedWithoutStamp("stores/images.zova");
    setMutation("changed-no-stamp");
    defer setMutation("");
    try testing.expectError(error.CommitSetNeedsRepair, closedWithoutStamp(null));
}

/// The third OS page of `-cwal-snap`, which has the stamps.
fn stampsPage(set: *Set, bytes: *[4096]u8, comptime write: bool) !void {
    const fd = try cwal.os.open(try set.path("main.zova-cwal-snap"), .{ .access = .read_write });
    defer cwal.os.close(fd);
    const n = if (write) cwal.os.pwrite(fd, bytes, bytes.len, 8192) else cwal.os.pread(fd, bytes, bytes.len, 8192);
    try testing.expectEqual(@as(isize, bytes.len), @as(isize, @intCast(n)));
}

/// A power loss after a clean close kept the first page of `-cwal-snap`, with
/// the flag, and an earlier close's stamps.
fn olderStamps() !void {
    var set = try Set.init();
    defer set.deinit();
    try commitObject(&set, "first");
    var page: [4096]u8 = undefined;
    try stampsPage(&set, &page, false);
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try commitObject(&set, "second");
    try stampsPage(&set, &page, true);
    try testing.expect(try hasObject(&set, "second"));
}

test "#631 stamps that a power loss left older than the clean close refuse nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    try olderStamps();
    setMutation("changed-any-stamps");
    defer setMutation("");
    try testing.expectError(error.CommitSetNeedsRepair, olderStamps());
}

/// 2.0.0-alpha.1 closed the set last: it writes stamps, and leaves the bytes
/// of their sum as it finds them.
fn earlierRelease(sum: ?u64) !void {
    var set = try Set.init();
    defer set.deinit();
    const fd = try cwal.os.open(try set.path("main.zova-cwal-snap"), .{ .access = .read_write });
    defer cwal.os.close(fd);
    const layout: u32 = 10;
    try testing.expectEqual(@as(isize, 4), @as(isize, @intCast(cwal.os.pwrite(fd, std.mem.asBytes(&layout), 4, @offsetOf(cwal.SnapPage, "layout")))));
    const at = @offsetOf(cwal.SnapPage, "stamps_sum");
    if (sum) |value| try testing.expectEqual(@as(isize, 8), @as(isize, @intCast(cwal.os.pwrite(fd, std.mem.asBytes(&value), 8, at))));
    try touch(&set, "objects.zova");
    try expectRows(set.main, 1);
}

test "#631 the stamps of an earlier release refuse nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    try earlierRelease(0);
    try earlierRelease(12345);
    try testing.expectError(error.CommitSetNeedsRepair, earlierRelease(null));
}

/// Two sessions: a commit over all files, then one of the object store alone.
fn twoSessions(main: [:0]const u8) !void {
    for (0..2) |session| {
        var db = try Database.open(main);
        defer db.deinit();
        if (session == 0) try commitWith(&db) else _ = try db.putObject("later");
    }
}

/// End the two sessions at each event, by a kill or a power loss. Zova alone
/// wrote the set, so every open and every session after it works.
fn sessionSweep(seed: ?u64) !void {
    // All events but the locks and barriers of the shared memory, which leave
    // the files as they are.
    const tags = "open-alive,open-create,recover-begin,recover-reset-shm,reset-held,ckpt-reset,commit-hook,phase-two,write-wal,write-db,write-other,sync,sync-done,truncate,delete";
    var ended: usize = 0;
    var at: usize = 1;
    while (at < 3000) : (at += 1) {
        if (at % 50 == 0) std.debug.print("#631 event {d}\n", .{at});
        var buffers: [2][24]u8 = undefined;
        const env = [_][2][]const u8{
            .{ "CWAL_CRASH_TAG", tags },
            .{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&buffers[0], "{d}", .{at}) },
            .{ "CWAL_POWERLOSS", "1" },
            .{ "CWAL_SEED", try std.fmt.bufPrint(&buffers[1], "{d}", .{(seed orelse 0) + at}) },
        };
        var set = try Set.init();
        defer set.deinit();
        var child = try cwal_child.spawn(twoSessions, .{set.main}, .{ .env = env[0..if (seed == null) 2 else 4] });
        const outcome = try cwal_child.outcome(&child);
        try testing.expect(outcome != .failed);
        errdefer std.debug.print("#631 sessions ended at event {d}, seed {?d}\n", .{ at, seed });
        for (0..2) |_| {
            var db = try Database.open(set.main);
            defer db.deinit();
            try commitWith(&db);
        }
        if (outcome == .finished) break;
        ended += 1;
    } else return error.SweepTooLong;
    std.debug.print("#631 {s}: {d} ends, no refusal\n", .{ if (seed == null) "kill" else "power loss", ended });
    try testing.expect(ended > 20);
}

test "#631 a set that only Zova wrote opens after a kill at every event of two sessions" {
    if (!cwal_set.available) return error.SkipZigTest;
    try sessionSweep(null);
}

test "#631 a set that only Zova wrote opens after a power loss at every event of two sessions" {
    if (!cwal_set.available) return error.SkipZigTest;
    var rounds: cwal.PowerLossRounds = .init(true, "");
    while (rounds.next()) |_| try sessionSweep(11);
}

/// Child: accept the older object store.
fn acceptIn(main: [:0]const u8, path: [:0]const u8) !void {
    _ = try Database.relocateStores(main, &.{.{ .kind = .object, .path = path }}, .{});
}

fn historyInvalidated(set: *Set) !bool {
    var db = try Database.open(set.main);
    defer db.deinit();
    const status = try db.replicationStatus(a);
    return status.invalidated;
}

/// A source whose object store was replaced by an older copy, accepted by a
/// process that dies at `kill`. Whether its history is interrupted then.
fn sourceAccepts(mutation: []const u8, kill: []const u8) !bool {
    var set = try Set.init();
    defer set.deinit();
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.enableReplication(.{});
        try db.exec("insert into t values (2)");
    }
    try testing.expect(!try historyInvalidated(&set));
    try olderObjects(&set, .store);
    try expectChanged(&set);
    var child = try cwal_child.spawn(acceptIn, .{ set.main, set.objects }, .{ .env = &.{ .{ "CWAL_MUTATE", mutation }, .{ "CWAL_KILL", kill } } });
    const outcome = try cwal_child.outcome(&child);
    try testing.expect(if (kill.len == 0) outcome == .finished else outcome == .killed);
    if (kill.len != 0) {
        // Not accepted yet, or accepted with the history interrupted.
        if (expectChanged(&set)) |_| {
            _ = try acceptObjects(&set);
        } else |err| if (err != error.ChangedStoreOpened) return err;
    }
    try testing.expect(!try hasObject(&set, "later"));
    return historyInvalidated(&set);
}

test "#631 a replication source that accepts an older store has its history interrupted" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "recover-begin", "changed-accepted", "open-sqlite", "closed" }) |kill| {
        errdefer std.debug.print("#631 killed at '{s}'\n", .{kill});
        try testing.expect(try sourceAccepts("", kill));
    }
}

test "#631 mutations changed-history-goes-on and changed-flag-early: the history goes on over an older store" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expect(!try sourceAccepts("changed-history-goes-on", ""));
    // Dead between the cleared flag and the recorded interruption.
    try testing.expect(!try sourceAccepts("changed-flag-early", "recover-begin"));
}

/// Put `put` in place of the only store file of a standby, which is moved to
/// `take`.
fn swapStandbyStore(fixture: *standby_tests.ZovaStandby, file: []const u8, put: []const u8, take: []const u8) !void {
    try fixture.tmp.dir.rename(file, fixture.tmp.dir, take, testing.io);
    try fixture.tmp.dir.rename(put, fixture.tmp.dir, file, testing.io);
}

test "#631 a standby whose store file was replaced is refused, and goes on with its own file" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: standby_tests.ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const file = blk: {
        var db = try Database.openWithOptions(fixture.main, .{ .read_only = true });
        defer db.deinit();
        var stmt = try db.sqlite_db.prepare("select file from pragma_database_list where name not in ('main', 'temp')");
        defer stmt.deinit();
        try testing.expect(try stmt.step() == .row);
        const path = stmt.columnText(0);
        const at = std.mem.indexOf(u8, path, &fixture.tmp.sub_path).?;
        break :blk try a.dupe(u8, path[at + fixture.tmp.sub_path.len + 1 ..]);
    };
    defer a.free(file);
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try fixture.tmp.dir.copyFile(file, fixture.tmp.dir, "older", testing.io, .{});
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    for ([_][]const u8{ "b", "c" }, 0..) |id, round| {
        try standby_tests.sourcePut(&fixture, "one", id);
        const envelope = try fixture.source.cut();
        defer a.free(envelope);
        {
            var handle = try replication.Standby.open(a, fixture.main);
            defer handle.close();
            try handle.receive(envelope);
            try testing.expectEqual(@as(usize, 1), try handle.apply(0));
        }
        if (round == 1) break;
        const store_time = (try fixture.tmp.dir.statFile(testing.io, file, .{})).mtime;
        const main_time = try support.testingFileTime(fixture.main);
        try swapStandbyStore(&fixture, file, "older", "newest");
        errdefer std.debug.print("#631 closed with store {d}, main {d}; now {any}, {any}\n", .{ store_time.nanoseconds, main_time.nanoseconds, fixture.tmp.dir.statFile(testing.io, file, .{}), support.testingFileTime(fixture.main) });
        for (0..2) |_| {
            try testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(fixture.main, .{ .read_only = true }));
            try expectDetail(error.CommitSetNeedsRepair, &.{ std.fs.path.basename(file), "create this standby again" });
            try testing.expectError(error.CommitSetNeedsRepair, replication.Standby.open(a, fixture.main));
        }
        try swapStandbyStore(&fixture, file, "newest", "older");
    }
    var db = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    defer db.deinit();
    const vectors = try (try db.storeView(.vector, "one")).vectors();
    for ([_][]const u8{ "a", "b", "c" }) |id| try testing.expect(try vectors.hasVector("one", id));
}

test "#631 a refused open of a store as a database of its own does not change it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    for ([_]bool{ true, false }) |read_only| {
        try testing.expectError(error.BoundStoreInvalid, Database.openWithOptions(set.objects, .{ .read_only = read_only }));
        try expectRows(set.main, 1);
    }
}

/// Main is renamed and used under the other name, whose last commit writes
/// the object store alone, and gets its own name back. Ends before main is
/// opened again.
fn underAnotherName(set: *Set) !void {
    try commitObject(set, "first");
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try set.rename("main.zova", "away.zova");
    {
        var db = try Database.open(try set.path("away.zova"));
        defer db.deinit();
        _ = try db.putObject("there");
    }
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try set.rename("away.zova", "main.zova");
}

test "#631 a store that this set wrote while main had another name opens" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try underAnotherName(&set);
    try testing.expect(try hasObject(&set, "there"));
    try commitAll(set.main);
    try expectRows(set.main, 2);
    // The check goes on from the next clean close.
    try commitObject(&set, "later");
    try touch(&set, "objects.zova");
    try expectChanged(&set);
}

test "#631 mutation changed-elsewhere: a store that this set wrote under another name is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try underAnotherName(&set);
    setMutation("changed-elsewhere");
    defer setMutation("");
    try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
}

/// The directory of a replication source is moved, a store is touched, and
/// a relocation accepts the stores at their new paths. Whether the history is
/// interrupted then. `opened_first`: an open failed in between.
fn movedAndTouched(opened_first: bool) !bool {
    var set = try Set.init();
    defer set.deinit();
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.enableReplication(.{});
        _ = try db.putObject("first");
    }
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try set.tmp.dir.createDir(testing.io, "moved", .default_dir);
    var dir = try set.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer dir.close(testing.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (!std.mem.eql(u8, entry.name, "moved")) try names.append(set.arena.allocator(), try set.arena.allocator().dupe(u8, entry.name));
    }
    for (names.items) |name| try set.rename(name, try std.fmt.allocPrint(set.arena.allocator(), "moved/{s}", .{name}));
    set.main = try set.path("moved/main.zova");
    // An open that finds no store at its old path keeps what shows the change.
    if (opened_first) try testing.expect(std.meta.isError(Database.open(set.main)));
    try touch(&set, "moved/objects.zova");
    _ = try Database.relocateStores(set.main, &.{
        .{ .kind = .object, .path = try set.path("moved/objects.zova") },
        .{ .kind = .vector, .name = "images", .path = try set.path("moved/stores/images.zova") },
    }, .{});
    return historyInvalidated(&set);
}

test "#631 a store that was changed after a source's directory was moved interrupts the history" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |opened_first| try testing.expect(try movedAndTouched(opened_first));
}

test "#631 mutation changed-after-move: the history of a moved source goes on over a changed store" {
    if (!cwal_set.available) return error.SkipZigTest;
    setMutation("changed-after-move");
    defer setMutation("");
    try testing.expect(!try movedAndTouched(false));
}

/// End the first open after `underAnotherName` at its event `at`, by a kill
/// or a power loss: the record that showed the other name is replaced early.
/// False if the open finished first.
fn elsewhereEnds(mutation: []const u8, at: usize, seed: ?u64) !bool {
    const tags = "open-alive,open-create,recover-begin,recover-reset-shm,reset-held,ckpt-reset,commit-hook,phase-two,write-wal,write-db,write-other,sync,sync-done,truncate,delete";
    var buffers: [2][24]u8 = undefined;
    const env = [_][2][]const u8{
        .{ "CWAL_MUTATE", mutation },
        .{ "CWAL_CRASH_TAG", tags },
        .{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&buffers[0], "{d}", .{at}) },
        .{ "CWAL_POWERLOSS", "1" },
        .{ "CWAL_SEED", try std.fmt.bufPrint(&buffers[1], "{d}", .{seed orelse 0}) },
    };
    var set = try Set.init();
    defer set.deinit();
    try underAnotherName(&set);
    var child = try cwal_child.spawn(commitAll, .{set.main}, .{ .env = env[0..if (seed == null) 3 else 5] });
    const outcome = try cwal_child.outcome(&child);
    try testing.expect(outcome != .failed);
    try testing.expect(try hasObject(&set, "there"));
    try commitAll(set.main);
    return outcome != .finished;
}

test "#631 a store written under another name opens after a kill or a power loss at every event of the next open" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]?u64{ null, 3 }) |base| {
        var at: usize = 1;
        while (true) : (at += 1) {
            const seed = if (base) |value| value + at else null;
            errdefer std.debug.print("#631 the open after another name ended at event {d}, seed {?d}\n", .{ at, seed });
            if (!try elsewhereEnds("", at, seed)) break;
            if (at == 1000) return error.SweepTooLong;
        }
        std.debug.print("#631 after another name, {s}: {d} ends, no refusal\n", .{ if (base == null) "kill" else "power loss", at - 1 });
        try testing.expect(at > 5);
    }
}

test "#631 mutation forgotten-unsynced: a power loss brings the stamps from before the other name back" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Once the store's record is written. The sync with the void stamps comes
    // after that of recovery (#931), so it is enough, and needed.
    for ([_][]const u8{ "", "snap-clean-unsynced" }) |mutation| {
        for (0..12) |seed| try testing.expect(try elsewhereEndsAt(mutation, "claim-recorded", 2, seed, true));
    }
    for (0..24) |seed| {
        _ = elsewhereEndsAt("forgotten-unsynced", "claim-recorded", 2, seed, true) catch |err| {
            try testing.expectEqual(error.CommitSetNeedsRepair, err);
            return;
        };
    }
    return error.MutationNotCaught;
}

/// End the first open after `underAnotherName` at the `nth` time it is at
/// `point`, by a kill or, with a `seed`, a power loss. False if it finished
/// first. `one`: the set has no other store than the object store.
fn elsewhereEndsAt(mutation: []const u8, point: []const u8, nth: usize, seed: ?u64, one: bool) !bool {
    var buffer: [40]u8 = undefined;
    var number: [24]u8 = undefined;
    const env = [_][2][]const u8{
        .{ "CWAL_MUTATE", mutation },
        .{ "CWAL_KILL", try std.fmt.bufPrint(&buffer, "{s}:{d}", .{ point, nth }) },
        .{ "CWAL_POWERLOSS", "1" },
        .{ "CWAL_SEED", try std.fmt.bufPrint(&number, "{d}", .{seed orelse 0}) },
    };
    var set = try Set.init();
    defer set.deinit();
    if (one) {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.unbindNamedStore(.vector, "images");
    }
    try underAnotherName(&set);
    var child = try cwal_child.spawn(commitObjectAt, .{ set.main, "back" }, .{ .env = env[0..if (seed != null) 4 else 2] });
    const outcome = try cwal_child.outcome(&child);
    try testing.expect(outcome != .failed);
    try testing.expect(try hasObject(&set, "there"));
    try commitObject(&set, "after");
    try testing.expect(try hasObject(&set, "after"));
    return outcome != .finished;
}

fn commitObjectAt(main: [:0]const u8, text: []const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    _ = try db.putObject(text);
}

test "#631 a store written under another name opens after an end between the stamps and the records" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]?u64{ null, 3 }) |seed| for ([_]bool{ false, true }) |one| {
        // The stamps are made void once, before the first store's record.
        // Main records itself too.
        for ([_][]const u8{ "claim-forgotten", "claim-recorded" }, [_]usize{ 1, if (one) 2 else 3 }) |point, times| {
            for (1..times + 1) |nth| {
                errdefer std.debug.print("#631 ended at {s}:{d}, seed {?d}, one store {}\n", .{ point, nth, seed, one });
                try testing.expect(try elsewhereEndsAt("", point, nth, seed, one));
            }
        }
    };
}

/// The path that a store's record names.
fn recordedPath(set: *Set, name: []const u8, buf: []u8) ![]const u8 {
    const text = try set.tmp.dir.readFile(testing.io, name, buf);
    var lines = std.mem.splitScalar(u8, text, '\n');
    try testing.expectEqualStrings("cwal-2", lines.next().?);
    return lines.next().?;
}

test "#631 an open that another store refuses after one was claimed back refuses nothing later" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "objects.zova-cwal-own", "stores/images.zova-cwal-own" }) |held| {
        var set = try Set.init();
        defer set.deinit();
        try underAnotherName(&set);
        {
            // As a bind that has not recorded itself yet.
            const fd = try cwal.os.open(try set.path(held), .{ .access = .read_write });
            defer cwal.os.close(fd);
            try cwal.os.lockFile(fd, .exclusive, .no_wait);
            for (0..2) |_| try testing.expect(std.meta.isError(Database.open(set.main)));
        }
        var buf: [1300]u8 = undefined;
        const path = try recordedPath(&set, "objects.zova-cwal-own", &buf);
        // A refused open writes no record (#894).
        try testing.expectEqualStrings("away.zova", std.fs.path.basename(path));
        try testing.expect(try hasObject(&set, "there"));
        try commitAll(set.main);
        try expectRows(set.main, 2);
        try touch(&set, "objects.zova");
        try expectChanged(&set);
    }
}

/// Main gets the name `alias.zova` and `-cwal-snap` that name too, which so
/// are the two files under another spelling of their path: only a file system
/// that ignores a letter's case has such names. The store is then touched.
/// Whether main opens.
fn touchedOpensByAnotherSpelling() !bool {
    var set = try Set.init();
    defer set.deinit();
    try commitObject(&set, "first");
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try set.rename("main.zova", "alias.zova");
    try cwal.os.link(try set.path("main.zova-cwal-snap"), try set.path("alias.zova-cwal-snap"));
    const alias = try set.path("alias.zova");
    try touch(&set, "objects.zova");
    if (Database.open(alias)) |opened| {
        var db = opened;
        db.deinit();
        return true;
    } else |err| if (err != error.CommitSetNeedsRepair) return err;
    try expectDetail(error.CommitSetNeedsRepair, &.{ "objects.zova", "older copy", "zova relocate-stores" });
    return false;
}

test "#631 a changed store is refused if main is opened by another spelling of its path" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expect(!try touchedOpensByAnotherSpelling());
    setMutation("changed-by-spelling");
    defer setMutation("");
    try testing.expect(try touchedOpensByAnotherSpelling());
}

test "#631 a changed store is refused after opens by a relative path, a symlink and other letter cases" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const own = set.main;
    set.tmp.dir.symLink(testing.io, "main.zova", "link.zova", .{}) catch |err| if (@import("builtin").os.tag != .windows) return err;
    const relative = try std.fmt.allocPrintSentinel(set.arena.allocator(), ".zig-cache/tmp/{s}/main.zova", .{set.tmp.sub_path}, 0);
    for ([_][:0]const u8{ relative, try set.path("link.zova"), try set.path("MAIN.zova") }) |spelling| {
        // Not every system has the last two names. An extension in other
        // letter cases names no database.
        std.Io.Dir.cwd().access(testing.io, spelling, .{}) catch continue;
        errdefer std.debug.print("#631 opened as {s}\n", .{spelling});
        // The other spelling last, then main's own, and the other way round.
        for ([_][2][:0]const u8{ .{ spelling, own }, .{ own, spelling } }) |names| {
            set.main = names[0];
            try commitObject(&set, spelling);
            try touch(&set, "objects.zova");
            set.main = names[1];
            try expectChanged(&set);
            _ = try acceptObjects(&set);
        }
    }
}

test "#631 a store replaced alone, with its record in place, is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const before = try read(&set, "objects.zova-cwal-own");
    defer a.free(before);
    try olderObjects(&set, .store);
    const record = try read(&set, "objects.zova-cwal-own");
    defer a.free(record);
    try testing.expectEqualStrings(before, record);
    try expectChanged(&set);
}

/// Rename the files of `dir` whose names start with `from`, or only that one.
fn renameAll(dir: std.Io.Dir, from: []const u8, to: []const u8, alone: bool) !void {
    if (alone) return dir.rename(from, dir, to, testing.io);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    var all = try dir.openDir(testing.io, ".", .{ .iterate = true });
    defer all.close(testing.io);
    var it = all.iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, from)) try names.append(arena.allocator(), try arena.allocator().dupe(u8, entry.name));
    }
    for (names.items) |name| {
        try dir.rename(name, dir, try std.fmt.allocPrint(arena.allocator(), "{s}{s}", .{ to, name[from.len..] }), testing.io);
    }
}

/// `underAnotherName` for a replication source.
fn sourceUnderAnotherName(alone: bool) !void {
    var set = try Set.init();
    defer set.deinit();
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.enableReplication(.{});
        _ = try db.putObject("first");
    }
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try renameAll(set.tmp.dir, "main.zova", "away.zova", alone);
    const away = try set.path("away.zova");
    if (alone) {
        // Without its side files it is no source, and does not open.
        for (0..2) |_| try testing.expectError(error.CommitSetNeedsRepair, Database.open(away));
    } else {
        var db = try Database.open(away);
        defer db.deinit();
        _ = try db.putObject("there");
    }
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try renameAll(set.tmp.dir, "away.zova", "main.zova", alone);
    try testing.expectEqual(!alone, try hasObject(&set, "there"));
    try testing.expect(!try historyInvalidated(&set));
    try commitObject(&set, "later");
    try touch(&set, "objects.zova");
    try expectChanged(&set);
}

test "#631 a source that was used under another name opens, and its history goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    try sourceUnderAnotherName(false);
    try sourceUnderAnotherName(true);
}

/// A standby whose main file, and its other files unless `alone`, have
/// another name while it applies, and get theirs back.
fn standbyUnderAnotherName(alone: bool) !void {
    var fixture: standby_tests.ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    for ([_][]const u8{ "a", "b", "c" }, 0..) |id, round| {
        try standby_tests.sourcePut(&fixture, "one", id);
        const envelope = try fixture.source.cut();
        defer a.free(envelope);
        try testing.io.sleep(.fromMilliseconds(20), .awake);
        if (round == 1) try renameAll(fixture.tmp.dir, "standby.zova", "away.zova", alone);
        const away = try std.fmt.allocPrintSentinel(a, "{s}/away.zova", .{fixture.dir}, 0);
        defer a.free(away);
        if (round == 1 and alone) {
            try testing.expectError(error.ReplicationNeedsBootstrap, replication.Standby.open(a, away));
            try testing.expect(std.meta.isError(Database.openWithOptions(away, .{ .read_only = true })));
            try renameAll(fixture.tmp.dir, "away.zova", "standby.zova", alone);
        }
        {
            var handle = try replication.Standby.open(a, if (round == 1 and !alone) away else fixture.main);
            defer handle.close();
            try handle.receive(envelope);
            try testing.expectEqual(@as(usize, 1), try handle.apply(0));
        }
        try testing.io.sleep(.fromMilliseconds(20), .awake);
        if (round == 1 and !alone) try renameAll(fixture.tmp.dir, "away.zova", "standby.zova", alone);
    }
    var db = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    defer db.deinit();
    const vectors = try (try db.storeView(.vector, "one")).vectors();
    for ([_][]const u8{ "a", "b", "c" }) |id| try testing.expect(try vectors.hasVector("one", id));
}

test "#631 a standby that was used under another name opens and applies" {
    if (!cwal_set.available) return error.SkipZigTest;
    try standbyUnderAnotherName(false);
    try standbyUnderAnotherName(true);
}

test "#631 a store that was unbound, used by another database and bound back opens" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.unbindNamedStore(.vector, "images");
    }
    const second = try set.path("second.zova");
    {
        var db = try Database.create(second);
        defer db.deinit();
        try db.bindNamedStore(.vector, "images", set.images);
        const images = try (try db.storeView(.vector, "images")).vectors();
        try images.createVectorCollection("second", .{ .dimensions = 2, .metric = .l2 });
    }
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try commitObject(&set, "without images");
    {
        var db = try Database.open(second);
        defer db.deinit();
        try db.unbindNamedStore(.vector, "images");
    }
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.bindNamedStore(.vector, "images", set.images);
    }
    try commitAll(set.main);
    try expectRows(set.main, 2);
}

fn createWithImages(second: [:0]const u8, images: [:0]const u8) !void {
    var db = try Database.create(second);
    defer db.deinit();
    try db.bindNamedStore(.vector, "images", images);
}

// Another database binds a store of this one while main has another name,
// and dies at each event. The set opens, or the refusal is about the bind,
// never about a change outside Zova.
test "#631 another database's bind that died while main was away is no change outside Zova" {
    if (!cwal_set.available) return error.SkipZigTest;
    const tags = "open-alive,open-create,recover-begin,recover-reset-shm,reset-held,ckpt-reset,commit-hook,phase-two,write-wal,write-db,write-other,sync,sync-done,truncate,delete";
    var opens: usize = 0;
    var refusals: usize = 0;
    var at: usize = 1;
    while (at < 1000) : (at += 1) {
        var buffer: [24]u8 = undefined;
        var set = try Set.init();
        defer set.deinit();
        try testing.io.sleep(.fromMilliseconds(20), .awake);
        try set.rename("main.zova", "away.zova");
        var child = try cwal_child.spawn(createWithImages, .{ try set.path("second.zova"), set.images }, .{ .env = &.{ .{ "CWAL_CRASH_TAG", tags }, .{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&buffer, "{d}", .{at}) } } });
        const outcome = try cwal_child.outcome(&child);
        try testing.expect(outcome != .failed);
        errdefer std.debug.print("#631 the bind ended at event {d}\n", .{at});
        try set.rename("away.zova", "main.zova");
        if (Database.open(set.main)) |opened| {
            var db = opened;
            db.deinit();
            opens += 1;
        } else |err| {
            if (err != error.CommitSetNeedsRepair and err != error.MemberOwned) return err;
            try expectDetail(err, &.{ "images.zova", "another database" });
            refusals += 1;
        }
        if (outcome == .finished) break;
    } else return error.SweepTooLong;
    std.debug.print("#631 a dead bind elsewhere: {d} opens, {d} refusals\n", .{ opens, refusals });
    try testing.expect(opens > 0 and refusals > 0);
}

// ---------------------------------------------------------------------------
// The same after a killed process or a power loss: `-cwal-snap` also shows
// each file as the last checkpoint left it (#631)
// ---------------------------------------------------------------------------

const Kill = struct {
    /// The commit writes all files, not the object store alone.
    cross: bool = false,
    checkpoint: bool = false,
};

/// Child: end here, as if killed, or with its power lost.
fn die() error{StillAlive} {
    cwal_child.setHooks(&.{.{ "CWAL_KILL", "test-die" }});
    cwal.test_delay.hit("test-die");
    return error.StillAlive;
}

/// Child: commit "later", and die with the set open.
fn commitAndDie(main: [:0]const u8, case: Kill) !void {
    var db = try Database.open(main);
    defer db.deinit();
    if (case.cross) try commitWith(&db) else _ = try db.putObject("later");
    if (case.checkpoint) _ = try db.checkpoint(.truncate);
    return die();
}

/// Run `body` in a process that dies in `die`, or at a kill point of `env`.
fn killed(comptime body: anytype, args: anytype, env: []const [2][]const u8) !void {
    var child = try cwal_child.spawn(body, args, .{ .env = env });
    try testing.expectEqual(.killed, try cwal_child.outcome(&child));
}

const wal_files = [_][]const u8{ "objects.zova-wal", "objects.zova-zwal", "objects.zova-shm" };
const newest_wal_files = [_][]const u8{ "newest.zova-wal", "newest.zova-zwal", "newest.zova-shm" };

/// Put `older.zova` in the object store's place, whose own file, and its WAL
/// if `take_wal`, get the name `newest.zova`.
fn putOlder(set: *Set, take_wal: bool) !void {
    try set.rename("objects.zova", "newest.zova");
    if (take_wal) for (wal_files, newest_wal_files) |name, away| {
        set.rename(name, away) catch |err| if (err != error.FileNotFound) return err;
    };
    try set.rename("older.zova", "objects.zova");
}

fn putNewest(set: *Set, take_wal: bool) !void {
    try set.rename("newest.zova", "objects.zova");
    if (take_wal) for (wal_files, newest_wal_files) |name, away| {
        set.rename(away, name) catch |err| if (err != error.FileNotFound) return err;
    };
}

test "#631 an older copy of a store is refused after a kill, and its own file put back opens" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (0..8) |n| {
        const case: Kill = .{ .cross = n & 1 != 0, .checkpoint = n & 2 != 0 };
        const take_wal = n & 4 != 0;
        errdefer std.debug.print("#631 after a kill, {any}, WAL {s}\n", .{ case, if (take_wal) "away" else "kept" });
        var set = try Set.init();
        defer set.deinit();
        try copy(&set, "objects.zova", "older.zova");
        try killed(commitAndDie, .{ set.main, case }, &.{});
        try putOlder(&set, take_wal);
        try expectChanged(&set);
        try putNewest(&set, take_wal);
        if (case.cross) try expectRows(set.main, 2) else try testing.expect(try hasObject(&set, "later"));
        // The check goes on from here.
        try touch(&set, "objects.zova");
        try expectChanged(&set);
    }
}

/// After a kill the object store is an older copy without a WAL.
fn olderAfterKill(set: *Set, case: Kill) !void {
    try copy(set, "objects.zova", "older.zova");
    try killed(commitAndDie, .{ set.main, case }, &.{});
    try putOlder(set, true);
}

test "#631 mutation live-unseen: after a kill the set opens without the later object" {
    if (!cwal_set.available) return error.SkipZigTest;
    setMutation("live-unseen");
    defer setMutation("");
    for ([_]bool{ false, true }) |checkpoint| {
        var set = try Set.init();
        defer set.deinit();
        try olderAfterKill(&set, .{ .checkpoint = checkpoint });
        try testing.expect(!try hasObject(&set, "later"));
    }
}

test "#631 relocateStores with the present path accepts an older store after a kill" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |checkpoint| {
        var set = try Set.init();
        defer set.deinit();
        try olderAfterKill(&set, .{ .checkpoint = checkpoint });
        try expectChanged(&set);
        _ = try acceptObjects(&set);
        try testing.expect(!try hasObject(&set, "later"));
        try commitAll(set.main);
        try expectRows(set.main, 2);
        try killed(commitAndDie, .{ set.main, Kill{ .cross = true } }, &.{});
        try expectRows(set.main, 3);
        try touch(&set, "objects.zova");
        try expectChanged(&set);
    }
}

// A documented limit: a relocation rolls nothing back.
test "#631 an older store is not accepted if the commit it lacks also wrote main" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try olderAfterKill(&set, .{ .cross = true });
    try expectChanged(&set);
    try testing.expectError(error.CommitSetNeedsRepair, acceptObjects(&set));
    try expectChanged(&set);
    try putNewest(&set, true);
    try expectRows(set.main, 2);
}

/// Child: commits that a checkpoint copies into the store's file, then one
/// that only its WAL has.
fn commitPastCheckpoint(main: [:0]const u8, source: bool) !void {
    var db = try Database.open(main);
    defer db.deinit();
    if (source) try db.enableReplication(.{});
    try putLarge(&db, 40);
    _ = try db.checkpoint(.truncate);
    _ = try db.putObject("later");
    return die();
}

/// Objects of 5000 different bytes each, so that the store's tables change
/// pages that an older copy has.
fn putLarge(db: *Database, seed: u64) !void {
    var random = std.Random.DefaultPrng.init(seed);
    for (0..40) |_| {
        var bytes: [5000]u8 = undefined;
        random.random().bytes(&bytes);
        _ = try db.putObject(&bytes);
    }
}

fn expectSound(set: *Set) !void {
    var db = try Database.open(set.main);
    defer db.deinit();
    var check = try db.prepare("pragma integrity_check");
    defer check.deinit();
    try testing.expect(try check.step() == .row);
    try testing.expectEqualStrings("ok", check.columnText(0));
}

fn hiddenOrPlainWal(set: *Set) ![]const u8 {
    return if (try cwal_set.isProtected(set.objects)) "objects.zova-zwal" else "objects.zova-wal";
}

/// After a kill the object store is an older copy, and its own file's WAL is
/// still beside it.
fn olderBesideWal(set: *Set, source: bool) !void {
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try putLarge(&db, 1);
        if (source) try db.enableReplication(.{});
    }
    try copy(set, "objects.zova", "older.zova");
    try killed(commitPastCheckpoint, .{ set.main, false }, &.{});
    try putOlder(set, false);
    try expectChanged(set);
}

/// Move the object store with its WAL to `moved.zova`.
fn moveObjects(set: *Set) ![:0]const u8 {
    try set.rename("objects.zova", "moved.zova");
    for (all_wal_files) |suffix| try renameSuffix(set, "objects.zova", "moved.zova", suffix);
    return set.path("moved.zova");
}

test "#631 an older store beside the WAL of its own file is not accepted" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |source| for ([_]bool{ false, true }) |moved| {
        errdefer std.debug.print("#631 replication {}, moved {}\n", .{ source, moved });
        var set = try Set.init();
        defer set.deinit();
        try olderBesideWal(&set, source);
        var wal = try hiddenOrPlainWal(&set);
        var path = set.objects;
        if (moved) {
            wal = if (source) "moved.zova-zwal" else "moved.zova-wal";
            path = try moveObjects(&set);
        }
        const before = try read(&set, wal);
        defer a.free(before);
        try testing.expectError(error.CommitSetNeedsRepair, Database.relocateStores(set.main, &.{.{ .kind = .object, .path = path }}, .{}));
        try expectDetail(error.CommitSetNeedsRepair, &.{ wal, "another copy", "its own WAL and its modification time", "without those commits" });
        const after = try read(&set, wal);
        defer a.free(after);
        try testing.expectEqualSlices(u8, before, after);
        if (moved) {
            try set.rename("moved.zova", "objects.zova");
            for (all_wal_files) |suffix| try renameSuffix(&set, "moved.zova", "objects.zova", suffix);
        }
        // Its own file is still good.
        try putNewest(&set, false);
        try testing.expect(try hasObject(&set, "later"));
        try expectSound(&set);
    };
}

test "#631 a store that was moved with its WAL after a kill is accepted, moved or copied with its time" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |source| for ([_]bool{ false, true }) |copied| {
        errdefer std.debug.print("#631 replication {}, copied {}\n", .{ source, copied });
        var set = try Set.init();
        defer set.deinit();
        try killed(commitPastCheckpoint, .{ set.main, source }, &.{});
        const path = try moveObjects(&set);
        if (copied) {
            try copyWithTime(&set, "moved.zova", "copy.zova");
            try delete(&set, "moved.zova");
            try set.rename("copy.zova", "moved.zova");
        }
        // An open meanwhile finds no file.
        try expectOpenFails(&set, true);
        _ = try Database.relocateStores(set.main, &.{.{ .kind = .object, .path = path }}, .{});
        try testing.expect(try hasObject(&set, "later"));
        try expectSound(&set);
        if (source) try testing.expect(!try historyInvalidated(&set));
    };
}

test "#631 an older store is accepted once the WAL of its own file is moved away" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |source| {
        errdefer std.debug.print("#631 replication {}\n", .{source});
        var set = try Set.init();
        defer set.deinit();
        try olderBesideWal(&set, source);
        try set.rename(try hiddenOrPlainWal(&set), "moved-wal");
        try testing.expectEqual(@as(u32, 1), try acceptObjects(&set));
        try testing.expect(!try hasObject(&set, "later"));
        try expectSound(&set);
        try testing.expectEqual(source, source and try historyInvalidated(&set));
    }
}

test "#631 mutation relocate-changed-wal: the WAL of the newer file damages the older store" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try olderBesideWal(&set, false);
    setMutation("relocate-changed-wal");
    defer setMutation("");
    _ = try acceptObjects(&set);
    try testing.expect(std.meta.isError(expectSound(&set)));
}

test "#631 a store's own file with another time and its WAL opens once main's -cwal-snap is deleted" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |source| for ([_]bool{ false, true }) |moved| {
        errdefer std.debug.print("#631 replication {}, moved {}\n", .{ source, moved });
        var set = try Set.init();
        defer set.deinit();
        try killed(commitPastCheckpoint, .{ set.main, source }, &.{});
        try touch(&set, "objects.zova");
        try expectChanged(&set);
        var path = set.objects;
        if (moved) {
            const wal = try hiddenOrPlainWal(&set);
            try set.rename(wal, if (wal[wal.len - 4] == 'z') "moved.zova-zwal" else "moved.zova-wal");
            try set.rename("objects.zova", "moved.zova");
            path = try set.path("moved.zova");
        }
        const move = [_]StoreMove{.{ .kind = .object, .path = path }};
        try testing.expectError(error.CommitSetNeedsRepair, Database.relocateStores(set.main, &move, .{}));
        try delete(&set, "main.zova-cwal-snap");
        if (moved) _ = try Database.relocateStores(set.main, &move, .{});
        try testing.expect(try hasObject(&set, "later"));
        try expectSound(&set);
        if (source) try testing.expect(!try historyInvalidated(&set));
    };
}

const AfterKill = enum { nothing, direct_open, renamed, copied_with_time, restored_whole };

fn harmlessAfterKill(what: AfterKill, checkpoint: bool) !void {
    var set = try Set.init();
    defer set.deinit();
    const backups = [_][]const u8{ "b-main.zova", "b-objects.zova", "b-images.zova" };
    for (member_files, backups) |name, backup| try copyWithTime(&set, name, backup);
    try killed(commitAndDie, .{ set.main, Kill{ .cross = true, .checkpoint = checkpoint } }, &.{});
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    switch (what) {
        .nothing => {},
        .direct_open => for ([_]bool{ true, false }) |read_only| {
            try testing.expectError(error.BoundStoreInvalid, Database.openWithOptions(set.objects, .{ .read_only = read_only }));
        },
        .renamed => {
            try set.rename("objects.zova", "away.zova");
            try set.rename("away.zova", "objects.zova");
        },
        .copied_with_time => {
            try copyWithTime(&set, "objects.zova", "same.zova");
            try delete(&set, "objects.zova");
            try set.rename("same.zova", "objects.zova");
        },
        .restored_whole => for (member_files, backups) |name, backup| {
            for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
                var buffer: [64]u8 = undefined;
                try delete(&set, try std.fmt.bufPrint(&buffer, "{s}{s}", .{ name, suffix }));
            }
            try copy(&set, backup, name);
        },
    }
    const rows: i64 = if (what == .restored_whole) 1 else 2;
    if (checkpoint) try expectRowsOf(&set, rows);
    // No stamp from before may be left either once main has a new one.
    try killed(mainAloneAndDie, .{set.main}, &.{.{ "CWAL_MUTATE", cwal.fault.mutate }});
    try expectRowsOf(&set, rows + 1);
    try commitAll(set.main);
    try expectRowsOf(&set, rows + 2);
}

/// Child: a commit to main alone, checkpointed.
fn mainAloneAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try db.exec("insert into t values (100)");
    _ = try db.checkpoint(.truncate);
    return die();
}

/// `expectRows` without the objects.
fn expectRowsOf(set: *Set, rows: i64) !void {
    for ([_]bool{ true, false }) |read_only| {
        var db = try Database.openWithOptions(set.main, .{ .read_only = read_only });
        defer db.deinit();
        var stmt = try db.sqlite_db.prepare("select count(*) from t");
        defer stmt.deinit();
        try testing.expect(try stmt.step() == .row);
        try testing.expectEqual(rows, stmt.columnInt64(0));
    }
}

test "#631 a set opens after a kill if no store was changed alone" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(AfterKill)) |what| for ([_]bool{ false, true }) |checkpoint| {
        errdefer std.debug.print("#631 after a kill: {t}, checkpointed {}\n", .{ what, checkpoint });
        try harmlessAfterKill(what, checkpoint);
    };
}

test "#631 mutations live-with-main and live-restored-kept: a set restored whole after a kill is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer setMutation("");
    for ([_][]const u8{ "live-with-main", "live-restored-kept" }) |mutation| {
        setMutation(mutation);
        // A clean close in between would give every store a stamp again.
        try testing.expectError(error.CommitSetNeedsRepair, harmlessAfterKill(.restored_whole, std.mem.eql(u8, mutation, "live-with-main")));
    }
}

// Documented limits: files that lost nothing, and are refused.
test "#631 limits: after a kill another program's read, or a copy without its time, is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |copied| {
        var set = try Set.init();
        defer set.deinit();
        try killed(commitAndDie, .{ set.main, Kill{} }, &.{});
        if (copied) {
            try copy(&set, "objects.zova", "same.zova");
            try delete(&set, "objects.zova");
            try set.rename("same.zova", "objects.zova");
        } else {
            try testing.io.sleep(.fromMilliseconds(20), .awake);
            var db = try sqlite.Database.open(set.objects);
            defer db.deinit();
            try db.exec("select count(*) from sqlite_schema");
        }
        try expectChanged(&set);
        // The other program's close checkpointed the WAL. Beside the copy it
        // still holds "later", as it would beside an older copy: the
        // caller says that it is the store's own by deleting -cwal-snap.
        if (copied) {
            try testing.expectError(error.CommitSetNeedsRepair, acceptObjects(&set));
            try delete(&set, "main.zova-cwal-snap");
        } else _ = try acceptObjects(&set);
        try testing.expect(try hasObject(&set, "later"));
        try expectSound(&set);
    }
}

/// During this process's next calls, the status of a member's file cannot be
/// read the `at`th time, and if `later`, never after that.
fn failStatus(at: usize, later: bool) void {
    cwal.fault.fail_seen = 0;
    cwal.fault.fail_at = at;
    cwal.fault.fail_sticky = later;
    cwal.fault.fail_tag = "member-status";
}

/// Whether the calls since `failStatus` read a status that often.
fn failedStatus() bool {
    cwal.fault.fail_tag = null;
    cwal.fault.fail_sticky = false;
    return cwal.fault.fail_seen >= cwal.fault.fail_at;
}

/// A store was changed after a clean close, or after a kill if `died`. An open
/// that cannot read a status does not accept it, and the next one refuses it.
/// Returns how many reads were made to fail.
fn changedUnread(died: bool, later: bool, mutation: []const u8) !usize {
    var set = try Set.init();
    defer set.deinit();
    if (died) try killed(commitAndDie, .{ set.main, Kill{ .cross = true, .checkpoint = true } }, &.{});
    try touch(&set, "objects.zova");
    for (1..100) |at| {
        for ([_]bool{ true, false }) |read_only| {
            errdefer std.debug.print("#919 died {}, status {d}, later ones too {}, read-only {}\n", .{ died, at, later, read_only });
            setMutation(mutation);
            failStatus(at, later);
            const opened = Database.openWithOptions(set.main, .{ .read_only = read_only });
            const failed = failedStatus();
            setMutation("");
            if (opened) |handle| {
                var db = handle;
                db.deinit();
                return error.ChangedStoreOpened;
            } else |err| try testing.expectEqual(if (failed) error.CantOpen else error.CommitSetNeedsRepair, err);
            if (!failed) return at - 1;
        }
        try expectChanged(&set);
    }
    return error.SweepTooLong;
}

test "#919 a store that changed is not accepted by an open that cannot read a file's status" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Main and the first store that differs are asked at least.
    for ([_]bool{ false, true }) |died| for ([_]bool{ false, true }) |later| try testing.expect(try changedUnread(died, later, "") >= 2);
}

test "#919 mutation unread-status-unchanged: an open that cannot read a file's status accepts a store that changed" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |died| try testing.expectError(error.ChangedStoreOpened, changedUnread(died, true, "unread-status-unchanged,unread-status-settled"));
}

/// After a kill another program checkpoints the object store, and main if
/// `main_too`. Whether the set is refused then; accepting the store loses
/// nothing.
fn refusedAfterOutsideCheckpoint(kill: Kill, pragma: [:0]const u8, main_too: bool) !bool {
    var set = try Set.init();
    defer set.deinit();
    try killed(commitAndDie, .{ set.main, kill }, &.{});
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    const files = [_][:0]const u8{ set.objects, set.main };
    for (files[0..if (main_too) 2 else 1]) |path| {
        var db = try sqlite.Database.open(path);
        defer db.deinit();
        try db.exec(pragma);
    }
    const refused = if (Database.open(set.main)) |opened| blk: {
        var db = opened;
        db.deinit();
        break :blk false;
    } else |err| if (err == error.CommitSetNeedsRepair) true else return err;
    if (refused) {
        try expectChanged(&set);
        try testing.expectEqual(@as(u32, 1), try acceptObjects(&set));
    }
    if (kill.cross) try expectRows(set.main, 2) else try testing.expect(try hasObject(&set, "later"));
    return refused;
}

test "#631 limits: after a kill another program's checkpoint is refused, and accepting the store loses nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |cross| for ([_]bool{ false, true }) |checkpoint| for ([_]bool{ false, true }) |main_too| {
        for ([_][:0]const u8{ "pragma wal_checkpoint(passive)", "pragma wal_checkpoint(truncate)" }) |pragma| {
            errdefer std.debug.print("#631 cross {}, checkpointed {}, main too {}, {s}\n", .{ cross, checkpoint, main_too, pragma });
            // Nothing is left to copy after Zova's own checkpoint, and a set
            // whose files all changed was perhaps restored whole.
            const refused = !checkpoint and !(cross and main_too);
            try testing.expectEqual(refused, try refusedAfterOutsideCheckpoint(.{ .cross = cross, .checkpoint = checkpoint }, pragma, main_too));
        }
    };
}

const live_tags = "open-alive,open-create,recover-begin,recover-reset-shm,reset-held,ckpt-reset,commit-hook,phase-two,write-wal,write-db,write-other,sync,sync-done,truncate,delete,raw-file-sync,live-sync";

/// Child: two sessions with complete and incomplete checkpoints.
fn checkpointSessions(main: [:0]const u8, images: [:0]const u8) !void {
    _ = images;
    for (0..2) |session| {
        var db = try Database.open(main);
        defer db.deinit();
        if (session == 0) try commitWith(&db) else _ = try db.putObject("later");
        _ = try db.checkpoint(.passive);
        {
            var reader = try Database.openWithOptions(main, .{ .read_only = true });
            defer reader.deinit();
            try reader.begin();
            _ = try reader.hasObject(zova.objectId("later"));
            _ = try db.putObject(if (session == 0) "p" else "q");
            _ = try db.checkpoint(.passive);
            try reader.rollback();
        }
        _ = try db.checkpoint(.truncate);
        _ = try db.putObject(if (session == 0) "r" else "s");
    }
}

/// Child: the images store leaves the set, another store takes its slot, and
/// is checkpointed.
fn membershipSessions(main: [:0]const u8, other: [:0]const u8) !void {
    for (0..2) |session| {
        var db = try Database.open(main);
        defer db.deinit();
        if (session == 0) {
            try db.unbindNamedStore(.vector, "images");
            try db.bindNamedStore(.vector, "images", other);
        }
        try commitWith(&db);
        _ = try db.checkpoint(.passive);
        try commitWith(&db);
    }
}

/// Child: the set becomes a replication source, and stops being one.
fn protectionSessions(main: [:0]const u8, other: [:0]const u8) !void {
    _ = other;
    for ([_]bool{ true, false }) |on| {
        var db = try Database.open(main);
        defer db.deinit();
        if (on) try db.enableReplication(.{}) else try db.disableReplication();
        try commitWith(&db);
        _ = try db.checkpoint(.passive);
        try commitWith(&db);
    }
}

/// End `sessions` at each event, by a kill or a power loss, in a set that only
/// Zova wrote. The first refusal is an error.
fn liveSweep(comptime sessions: anytype, name: []const u8, mutation: []const u8, seed: ?u64) !void {
    var ended: usize = 0;
    var at: usize = 1;
    while (at < 3000) : (at += 1) {
        var buffers: [2][24]u8 = undefined;
        const env = [_][2][]const u8{
            .{ "CWAL_MUTATE", mutation },
            .{ "CWAL_CRASH_TAG", live_tags },
            .{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&buffers[0], "{d}", .{at}) },
            .{ "CWAL_POWERLOSS", "1" },
            .{ "CWAL_SEED", try std.fmt.bufPrint(&buffers[1], "{d}", .{(seed orelse 0) + at}) },
        };
        var set = try Set.init();
        defer set.deinit();
        const other = try set.path("other.zova");
        try zova.createVectorStore(other);
        var child = try cwal_child.spawn(sessions, .{ set.main, other }, .{ .env = env[0..if (seed == null) 3 else 5] });
        const outcome = try cwal_child.outcome(&child);
        errdefer if (mutation.len == 0) std.debug.print("#631 {s} ended at event {d}, seed {?d}\n", .{ name, at, seed });
        try testing.expect(outcome != .failed);
        for (0..2) |_| {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.exec("insert into t values (100)");
            _ = try db.checkpoint(.passive);
        }
        if (outcome == .finished) break;
        ended += 1;
    } else return error.SweepTooLong;
    if (mutation.len != 0) return;
    std.debug.print("#631 {s}, {s}: {d} ends, no refusal\n", .{ name, if (seed == null) "kill" else "power loss", ended });
    try testing.expect(ended > 20);
}

test "#631 a set that only Zova wrote opens after a kill at every event of sessions with checkpoints" {
    if (!cwal_set.available) return error.SkipZigTest;
    try liveSweep(checkpointSessions, "checkpoints", "", null);
    try testing.expectError(error.CommitSetNeedsRepair, liveSweep(checkpointSessions, "", "live-kept", null));
}

test "#631 a set that only Zova wrote opens after a power loss at every event of sessions with checkpoints" {
    if (!cwal_set.available) return error.SkipZigTest;
    var rounds: cwal.PowerLossRounds = .init(true, "");
    while (rounds.next()) |_| try liveSweep(checkpointSessions, "checkpoints", "", 11);
}

test "#631 mutation live-unsynced: a power loss brings an older stamp back beside a newer file" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectError(error.CommitSetNeedsRepair, liveSweep(checkpointSessions, "", "live-unsynced", 11));
}

test "#631 a set that only Zova wrote opens after a kill or a power loss at every event of a bind in a used slot" {
    if (!cwal_set.available) return error.SkipZigTest;
    try liveSweep(membershipSessions, "membership", "", null);
    var rounds: cwal.PowerLossRounds = .init(true, "");
    while (rounds.next()) |_| try liveSweep(membershipSessions, "membership", "", 11);
    try testing.expectError(error.CommitSetNeedsRepair, liveSweep(membershipSessions, "", "live-slot-kept", null));
}

test "#631 a set that only Zova wrote opens after a kill or a power loss at every event of enabling and disabling replication" {
    if (!cwal_set.available) return error.SkipZigTest;
    try liveSweep(protectionSessions, "protection", "", null);
    var rounds: cwal.PowerLossRounds = .init(true, "");
    while (rounds.next()) |_| try liveSweep(protectionSessions, "protection", "", 11);
    try testing.expectError(error.CommitSetNeedsRepair, liveSweep(protectionSessions, "", "live-protection-kept", null));
}

/// Child: a checkpoint that dies at a kill point.
fn checkpointOnce(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    _ = try db.putObject("later");
    _ = try db.checkpoint(.passive);
    return die();
}

test "#631 a kill between a stamp's end, the file's change and the next stamp refuses nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    const at_write: [2][]const u8 = .{ "CWAL_CRASH_TAG", "write-db" };
    const Point = struct { env: []const [2][]const u8, seen: bool };
    for ([_]Point{
        .{ .env = &.{.{ "CWAL_KILL", "live-unsynced" }}, .seen = false },
        .{ .env = &.{.{ "CWAL_KILL", "live-unknown" }}, .seen = false },
        .{ .env = &.{ at_write, .{ "CWAL_CRASH_AT", "1" } }, .seen = false },
        .{ .env = &.{ at_write, .{ "CWAL_CRASH_AT", "2" } }, .seen = false },
        .{ .env = &.{.{ "CWAL_KILL", "live-known" }}, .seen = true },
    }) |point| {
        errdefer std.debug.print("#631 killed at {s} {s}\n", .{ point.env[point.env.len - 1][0], point.env[point.env.len - 1][1] });
        for ([_]bool{ false, true }) |replaced| {
            var set = try Set.init();
            defer set.deinit();
            try copy(&set, "objects.zova", "older.zova");
            try killed(checkpointOnce, .{set.main}, point.env);
            if (replaced and point.seen) {
                try putOlder(&set, true);
                try expectChanged(&set);
                try putNewest(&set, true);
            }
            try testing.expect(try hasObject(&set, "later"));
            try commitAll(set.main);
            try expectRows(set.main, 2);
        }
    }
}

/// How a set ends whose files have no stamp, or one that a change of their
/// headers made wrong.
const End = enum { main_checkpoint, store_checkpoint, enable, enable_disable };

/// Child: the set becomes a replication source, and stops being one if
/// `disable`. Then a copy of the object store is made, "later" committed, and
/// the process dies.
fn transitionAndDie(main: [:0]const u8, objects: [:0]const u8, older: [:0]const u8, disable: bool) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try db.enableReplication(.{});
    if (disable) try db.disableReplication();
    // Closing the copied file drops SQLite's locks on it, which nothing else
    // asks for here.
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try std.Io.Dir.cwd().copyFile(objects, std.Io.Dir.cwd(), older, testing.io, .{});
    _ = try db.putObject("later");
    return die();
}

/// Child: a commit to main alone, and no checkpoint.
fn mainAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try db.exec("insert into t values (100)");
    return die();
}

/// The set ends as `end`, with "later" in the object store and a copy from
/// before in `older.zova`. After a checkpoint that died, `opens` processes
/// open the set and die, with `env`.
fn endSet(set: *Set, end: End, opens: usize, env: []const [2][]const u8) !void {
    const mutation: [2][]const u8 = .{ "CWAL_MUTATE", cwal.fault.mutate };
    const at_write = [_][2][]const u8{ .{ "CWAL_CRASH_TAG", "write-db" }, .{ "CWAL_CRASH_AT", "1" } };
    switch (end) {
        .main_checkpoint => {
            try copy(set, "objects.zova", "older.zova");
            try commitObject(set, "later");
            try killed(mainAloneAndDie, .{set.main}, &at_write);
        },
        .store_checkpoint => {
            try copy(set, "objects.zova", "older.zova");
            try killed(checkpointOnce, .{set.main}, &at_write);
        },
        .enable, .enable_disable => return killed(transitionAndDie, .{ set.main, set.objects, try set.path("older.zova"), end == .enable_disable }, &.{mutation}),
    }
    for (0..opens) |_| {
        var all: [4][2][]const u8 = undefined;
        all[0] = mutation;
        @memcpy(all[1..][0..env.len], env);
        try killed(mainAndDie, .{set.main}, all[0 .. env.len + 1]);
    }
}

/// An older copy of the object store is refused after `end`, and its own file
/// accepted.
fn olderAfterEnd(end: End, mutation: []const u8) !void {
    var set = try Set.init();
    defer set.deinit();
    {
        setMutation(mutation);
        defer setMutation("");
        try endSet(&set, end, 1, &.{});
    }
    try putOlder(&set, true);
    try expectChanged(&set);
    try putNewest(&set, true);
    try commitAll(set.main);
    try testing.expect(try hasObject(&set, "later"));
}

test "#631 the first open after a kill inside a checkpoint, and a change of replication, bring the check back" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(End)) |end| {
        errdefer std.debug.print("#631 ended by {t}\n", .{end});
        try olderAfterEnd(end, "");
    }
}

test "#631 mutations live-main-unsettled, live-store-unsettled, live-protection-unstamped: an older copy opens" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]struct { End, []const u8 }{
        .{ .main_checkpoint, "live-main-unsettled" },
        .{ .store_checkpoint, "live-store-unsettled" },
        .{ .enable, "live-protection-unstamped" },
        .{ .enable_disable, "live-protection-unstamped" },
    }) |case| {
        errdefer std.debug.print("#631 ended by {t}, {s}\n", .{ case[0], case[1] });
        try testing.expectError(error.ChangedStoreOpened, olderAfterEnd(case[0], case[1]));
    }
}

// Documented limit: without one open after the kill, or after one that could
// not sync main, nothing shows the older copy. Neither fails an open.
test "#631 limits: an older copy put in place before an open has given main its stamp is not refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    const fails = [_][2][]const u8{ .{ "CWAL_FAIL_TAG", "live-sync" }, .{ "CWAL_FAIL_AT", "1" }, .{ "CWAL_FAIL_STICKY", "1" } };
    for ([_]struct { opens: usize, env: []const [2][]const u8 = &.{} }{
        .{ .opens = 0 },
        .{ .opens = 1, .env = &fails },
        .{ .opens = 1, .env = &.{.{ "CWAL_KILL", "live-settle-main" }} },
    }) |case| for ([_]bool{ false, true }) |again| {
        errdefer std.debug.print("#631 {d} opens, {d} settings, again {}\n", .{ case.opens, case.env.len, again });
        var set = try Set.init();
        defer set.deinit();
        try endSet(&set, .main_checkpoint, case.opens, case.env);
        if (again) try killed(mainAndDie, .{set.main}, &.{});
        try putOlder(&set, true);
        if (again) try expectChanged(&set) else try testing.expectError(error.ChangedStoreOpened, expectChanged(&set));
    };
}

const backup_files = [_][]const u8{ "b-main.zova", "b-objects.zova", "b-images.zova" };

/// Put the copies of all member files back, which have later times.
fn putBackups(set: *Set) !void {
    for (member_files, backup_files) |name, backup| {
        for ([_][]const u8{ "", "-wal", "-zwal", "-shm" }) |suffix| {
            var buffer: [64]u8 = undefined;
            try delete(set, try std.fmt.bufPrint(&buffer, "{s}{s}", .{ name, suffix }));
        }
        try copy(set, backup, name);
    }
}

/// The set was restored as a whole after `end`, and the first open dies at
/// `kill`. Every open after it must succeed.
fn restoredAfterEnd(end: End, opens: usize, kill: ?[]const u8, mutation: []const u8) !void {
    var set = try Set.init();
    defer set.deinit();
    for (member_files, backup_files) |name, backup| try copy(&set, name, backup);
    try endSet(&set, end, opens, &.{});
    try putBackups(&set);
    if (kill) |at| try killed(openAndDie, .{set.main}, &.{ .{ "CWAL_KILL", at }, .{ "CWAL_MUTATE", mutation } });
    // The directory of the enable is still beside main, which had not begun
    // one. A read-only open refuses that until a writer rolled it back.
    if (end == .enable) {
        var db = try Database.open(set.main);
        db.deinit();
    }
    try expectRowsOf(&set, 1);
    try commitAll(set.main);
    try expectRowsOf(&set, 2);
}

fn openAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    return die();
}

test "#631 a set restored whole after each of these ends opens, also if its first open is killed at any step" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(End)) |end| {
        for (0..2) |opens| {
            errdefer std.debug.print("#631 restored after {t}, {d} opens\n", .{ end, opens });
            try restoredAfterEnd(end, opens, null, "");
        }
        for ([_][]const u8{ "live-unsynced", "live-unknown", "live-settle-store", "live-settle-main", "live-known" }) |point| for (1..4) |nth| {
            var buffer: [48]u8 = undefined;
            const kill = try std.fmt.bufPrint(&buffer, "{s}:{d}", .{ point, nth });
            errdefer std.debug.print("#631 restored after {t}, killed at {s}\n", .{ end, kill });
            try restoredAfterEnd(end, 1, kill, "");
        };
    }
}

/// Child: an open that could not read a status dies. A close would repair the
/// stamps.
fn openUnreadAndDie(main: [:0]const u8) !void {
    const opened = Database.open(main);
    const failed = failedStatus();
    if (opened) |handle| {
        if (!failed) {
            var db = handle;
            return db.deinit();
        }
    } else |err| if (err != error.CantOpen or !failed) return err;
    return die();
}

/// The set was restored as a whole after a clean close, or after a kill if
/// `died`, and the first open cannot read a file's status. Every open after it
/// must succeed. Returns how many reads were made to fail.
fn restoredUnread(died: bool, mutation: []const u8) !usize {
    for (1..100) |at| {
        errdefer if (mutation.len == 0) std.debug.print("#919 restored, died {}, status {d}\n", .{ died, at });
        var set = try Set.init();
        defer set.deinit();
        for (member_files, backup_files) |name, backup| try copy(&set, name, backup);
        if (died) try endSet(&set, .main_checkpoint, 1, &.{}) else try commitAll(set.main);
        try putBackups(&set);
        var buffer: [24]u8 = undefined;
        var child = try cwal_child.spawn(openUnreadAndDie, .{set.main}, .{ .env = &.{
            .{ "CWAL_FAIL_TAG", "member-status" },
            .{ "CWAL_FAIL_AT", try std.fmt.bufPrint(&buffer, "{d}", .{at}) },
            .{ "CWAL_MUTATE", mutation },
        } });
        const outcome = try cwal_child.outcome(&child);
        try testing.expect(outcome != .failed);
        try expectRowsOf(&set, 1);
        try commitAll(set.main);
        try expectRowsOf(&set, 2);
        if (outcome == .finished) return at - 1;
    }
    return error.SweepTooLong;
}

test "#919 a set restored whole opens after an open that could not read a file's status and died" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |died| try testing.expect(try restoredUnread(died, "") >= 2 * member_files.len);
}

test "#919 mutation unread-status-settled: a restored set is refused after an open that could not read a file's status" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |died| try testing.expectError(error.CommitSetNeedsRepair, restoredUnread(died, "unread-status-settled"));
}

test "#631 mutation live-settled-in-order: a restored set whose first open was killed is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectError(error.CommitSetNeedsRepair, restoredAfterEnd(.main_checkpoint, 1, "live-settle-store:1", "live-settled-in-order"));
}

/// Child: the process before left the object store unsynced. This one opens
/// the set, and the power goes.
fn openUnsyncedAndDie(main: [:0]const u8, objects: [:0]const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, objects, std.heap.c_allocator, .limited(64 << 20));
    cwal.raw_file.leftUnsynced(objects, 0, bytes[0..100], bytes.len, false);
    return openAndDie(main);
}

fn unsyncedStores(mutation: []const u8) !void {
    for (0..20) |seed| {
        var buffer: [24]u8 = undefined;
        errdefer if (mutation.len == 0) std.debug.print("#631 unsynced store, seed {d}\n", .{seed});
        var set = try Set.init();
        defer set.deinit();
        try endSet(&set, .store_checkpoint, 0, &.{});
        try testing.io.sleep(.fromMilliseconds(20), .awake);
        try killed(openUnsyncedAndDie, .{ set.main, set.objects }, &.{
            .{ "CWAL_MUTATE", mutation },
            .{ "CWAL_POWERLOSS", "1" },
            .{ "CWAL_SEED", try std.fmt.bufPrint(&buffer, "{d}", .{seed * 977 + 3}) },
        });
        try testing.expect(try hasObject(&set, "later"));
    }
}

test "#631 a store gets its stamp back only once it is synced: a power loss refuses nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    try unsyncedStores("");
    try testing.expectError(error.CommitSetNeedsRepair, unsyncedStores("live-settled-unsynced"));
}

/// End `sessions` by a kill at each event. After one open that dies too, an
/// older copy of the object store is refused.
fn checkIsBack(comptime sessions: anytype, name: []const u8) !void {
    var at: usize = 1;
    while (at < 3000) : (at += 1) {
        var buffer: [24]u8 = undefined;
        errdefer std.debug.print("#631 {s} ended at event {d}\n", .{ name, at });
        var set = try Set.init();
        defer set.deinit();
        var child = try cwal_child.spawn(sessions, .{ set.main, set.images }, .{ .env = &.{
            .{ "CWAL_CRASH_TAG", live_tags },
            .{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&buffer, "{d}", .{at}) },
        } });
        const outcome = try cwal_child.outcome(&child);
        try testing.expect(outcome != .failed);
        try killed(mainAndDie, .{set.main}, &.{});
        try copy(&set, "objects.zova", "older.zova");
        try killed(commitAndDie, .{ set.main, Kill{} }, &.{});
        try putOlder(&set, true);
        try expectChanged(&set);
        if (outcome == .finished) break;
    } else return error.SweepTooLong;
    std.debug.print("#631 {s}: the check was back after {d} ends\n", .{ name, at - 1 });
    try testing.expect(at > 20);
}

test "#631 after a kill at every event of sessions with checkpoints, the next open brings the check back" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkIsBack(checkpointSessions, "checkpoints");
}

test "#631 after a kill at every event of enabling and disabling replication, the next open brings the check back" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkIsBack(protectionSessions, "protection");
}

/// Child: the write of a stamp's end to the disk fails, and with it the
/// checkpoint. The next one runs, and the power goes.
fn failedStampSync(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    _ = try db.putObject("later");
    // The sync at the end of the failed checkpoint would sign the file again.
    cwal_child.setHooks(&.{.{ "CWAL_FAIL_ALSO", "sync-snap,sync-db" }});
    if (db.checkpoint(.passive)) |_| return error.TestUnexpectedResult else |_| {}
    _ = try db.checkpoint(.passive);
    return die();
}

fn failedStampSyncs(mutation: []const u8) !void {
    for (0..40) |seed| {
        var buffer: [24]u8 = undefined;
        var set = try Set.init();
        defer set.deinit();
        try killed(failedStampSync, .{set.main}, &.{
            .{ "CWAL_MUTATE", mutation },
            .{ "CWAL_POWERLOSS", "1" },
            .{ "CWAL_SEED", try std.fmt.bufPrint(&buffer, "{d}", .{seed * 977 + 3}) },
        });
        try testing.expect(try hasObject(&set, "later"));
    }
}

test "#631 a stamp whose end did not reach the disk is written again before the file changes" {
    if (!cwal_set.available) return error.SkipZigTest;
    try failedStampSyncs("");
    try testing.expectError(error.CommitSetNeedsRepair, failedStampSyncs("live-sync-once"));
}

const Behind = enum { killed, sync_failed };

/// Child: a reader keeps the object store's checkpoint incomplete.
fn behindReader(main: [:0]const u8, how: Behind) !void {
    var db = try Database.open(main);
    defer db.deinit();
    _ = try db.putObject(&@as([200_000]u8, @splat('f')));
    var reader = try Database.openWithOptions(main, .{ .read_only = true });
    defer reader.deinit();
    try reader.begin();
    _ = try reader.hasObject(zova.objectId("later"));
    _ = try db.putObject("later");
    if (how == .sync_failed) cwal_child.setHooks(&.{ .{ "CWAL_FAIL_TAG", "sync-db" }, .{ "CWAL_FAIL_AT", "1" } });
    const did = try db.checkpoint(.passive);
    try testing.expect(did.entries[1].checkpointed_frames < did.entries[1].wal_frames);
    if (how == .killed) return die();
    try testing.expect(cwal.fault.failureCount() == 1);
    try reader.rollback();
    // The WAL is cut, so the file must have every frame by now.
    _ = try db.checkpoint(.truncate);
    return die();
}

fn olderBehindReader() !void {
    var set = try Set.init();
    defer set.deinit();
    try copy(&set, "objects.zova", "older.zova");
    try killed(behindReader, .{ set.main, .killed }, &.{});
    try putOlder(&set, true);
    try expectChanged(&set);
    try putNewest(&set, true);
    try testing.expect(try hasObject(&set, "later"));
}

test "#631 a store replaced after a kill behind an incomplete checkpoint is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    try olderBehindReader();
}

test "#631 mutation live-partial-unsynced: an incomplete checkpoint leaves the store without a stamp" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try copy(&set, "objects.zova", "older.zova");
    try killed(behindReader, .{ set.main, .killed }, &.{.{ "CWAL_MUTATE", "live-partial-unsynced" }});
    try putOlder(&set, true);
    try testing.expect(!try hasObject(&set, "later"));
}

/// The sync after an incomplete checkpoint fails, and takes the pages with
/// it. Whether the set has everything after a power loss.
fn failedPartialSyncs(mutation: []const u8) !bool {
    for (0..20) |seed| {
        var buffer: [24]u8 = undefined;
        var set = try Set.init();
        defer set.deinit();
        try killed(behindReader, .{ set.main, .sync_failed }, &.{
            .{ "CWAL_MUTATE", mutation },
            .{ "CWAL_POWERLOSS", "1" },
            .{ "CWAL_SEED", try std.fmt.bufPrint(&buffer, "{d}", .{seed * 977 + 3}) },
        });
        var db = Database.open(set.main) catch return false;
        defer db.deinit();
        var object = db.getObject(a, zova.objectId(&@as([200_000]u8, @splat('f')))) catch return false;
        object.deinit(a);
        if (!(db.hasObject(zova.objectId("later")) catch return false)) return false;
    }
    return true;
}

test "#631 a failed sync after an incomplete checkpoint copies every page again" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expect(try failedPartialSyncs(""));
    try testing.expect(!try failedPartialSyncs("live-partial-copied"));
}

/// Child: another store takes the images store's slot while an idle handle
/// still has that one there, which it then checkpoints.
fn staleHandle(main: [:0]const u8, other: [:0]const u8) !void {
    var idle = try Database.open(main);
    defer idle.deinit();
    var db = try Database.open(main);
    defer db.deinit();
    // The idle handle's read keeps the commit in the store's WAL.
    try idle.begin();
    _ = try (try (try idle.storeView(.vector, "images")).vectors()).hasVectorCollection("v");
    try commitWith(&db);
    const slot = idle.cwal_conn.?.present;
    // The unbind waits this long for that read.
    try db.setBusyTimeout(50);
    try db.unbindNamedStore(.vector, "images");
    try idle.rollback();
    // The slot is free once main's file no longer lists the store.
    _ = try db.checkpoint(.passive);
    try db.bindNamedStore(.vector, "images", other);
    try testing.expectEqual(slot, db.cwal_conn.?.present);
    try commitWith(&db);
    _ = try db.checkpoint(.passive);
    // The two files have the same size, so their times have to differ.
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try testing.expect(try idle.cwal_conn.?.checkpointMember(2));
    return die();
}

fn staleHandleEnds(mutation: []const u8) !void {
    var set = try Set.init();
    defer set.deinit();
    const other = try set.path("other.zova");
    try zova.createVectorStore(other);
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try killed(staleHandle, .{ set.main, other }, &.{.{ "CWAL_MUTATE", mutation }});
    try commitAll(set.main);
}

test "#631 a handle that still has a slot's earlier store does not stamp the later one" {
    if (!cwal_set.available) return error.SkipZigTest;
    try staleHandleEnds("");
    try testing.expectError(error.CommitSetNeedsRepair, staleHandleEnds("live-any-who"));
}

/// Child: a new store is bound, filled and checkpointed, while a reader keeps
/// the bind in main's WAL.
fn bindBehindReader(main: [:0]const u8, other: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try db.exec("insert into t values (100)");
    var reader = try Database.openWithOptions(main, .{ .read_only = true });
    defer reader.deinit();
    try reader.begin();
    try reader.exec("select count(*) from t");
    try db.bindNamedStore(.vector, "other", other);
    const vectors = try (try db.storeView(.vector, "other")).vectors();
    try vectors.createVectorCollection("later", .{ .dimensions = 2, .metric = .l2 });
    _ = try db.checkpoint(.passive);
    return die();
}

/// That store is then replaced by the copy from before its bind.
fn boundAndReplaced() !void {
    var set = try Set.init();
    defer set.deinit();
    const other = try set.path("other.zova");
    try zova.createVectorStore(other);
    try copy(&set, "other.zova", "older.zova");
    try killed(bindBehindReader, .{ set.main, other }, &.{});
    try delete(&set, "other.zova-wal");
    try delete(&set, "other.zova-shm");
    try set.rename("older.zova", "other.zova");
    try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
    try expectDetail(error.CommitSetNeedsRepair, &.{ "other.zova", "older copy" });
}

test "#631 a store that only main's WAL lists is compared too" {
    if (!cwal_set.available) return error.SkipZigTest;
    try boundAndReplaced();
    setMutation("live-file-listed");
    defer setMutation("");
    try testing.expect(std.meta.isError(boundAndReplaced()));
}

/// After a kill, main is renamed and used under the other name, whose last
/// commit writes the object store alone, and gets its own name back.
fn anotherNameAfterKill() !void {
    var set = try Set.init();
    defer set.deinit();
    try killed(commitAndDie, .{ set.main, Kill{ .cross = true, .checkpoint = true } }, &.{});
    for ([_][2][]const u8{ .{ "main.zova", "away.zova" }, .{ "away.zova", "main.zova" } }, 0..) |names, back| {
        try testing.io.sleep(.fromMilliseconds(20), .awake);
        for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
            var buffers: [2][64]u8 = undefined;
            set.rename(
                try std.fmt.bufPrint(&buffers[0], "{s}{s}", .{ names[0], suffix }),
                try std.fmt.bufPrint(&buffers[1], "{s}{s}", .{ names[1], suffix }),
            ) catch |err| if (err != error.FileNotFound) return err;
        }
        if (back == 1) break;
        var db = try Database.open(try set.path("away.zova"));
        defer db.deinit();
        _ = try db.putObject("there");
    }
    try testing.expect(try hasObject(&set, "there"));
    try expectRows(set.main, 2);
}

test "#631 a store that this set wrote under another name after a kill opens" {
    if (!cwal_set.available) return error.SkipZigTest;
    try anotherNameAfterKill();
    setMutation("live-elsewhere");
    defer setMutation("");
    try testing.expectError(error.CommitSetNeedsRepair, anotherNameAfterKill());
}

/// Write `value` over `field` of the closed set's shared page.
fn patchPage(set: *Set, at: usize, value: anytype) !void {
    const fd = try cwal.os.open(try set.path("main.zova-cwal-snap"), .{ .access = .read_write });
    defer cwal.os.close(fd);
    const bytes = std.mem.asBytes(&value);
    try testing.expectEqual(@as(isize, bytes.len), @as(isize, @intCast(cwal.os.pwrite(fd, bytes, bytes.len, @as(i64, @intCast(at))))));
}

test "#631 a stamp whose sum does not match it refuses nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    const at = @offsetOf(cwal.SnapPage, "live") + @sizeOf(cwal.LiveStamp) + @offsetOf(cwal.LiveStamp, "size");
    for ([_][]const u8{ "", "live-any-sum" }) |mutation| {
        var set = try Set.init();
        defer set.deinit();
        try killed(commitAndDie, .{ set.main, Kill{} }, &.{});
        try patchPage(&set, at, @as(u64, 12345));
        setMutation(mutation);
        defer setMutation("");
        if (mutation.len == 0) try testing.expect(try hasObject(&set, "later")) else try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
    }
}

/// An earlier release opened the set alone, which cleared the flag durably,
/// and checkpointed the object store, and a power loss kept nothing else of
/// what it wrote to the page. The next open dies too.
fn earlierReleaseDied(mutation: []const u8) !void {
    var set = try Set.init();
    defer set.deinit();
    try killed(commitAndDie, .{ set.main, Kill{} }, &.{});
    try patchPage(&set, @offsetOf(cwal.SnapPage, "clean"), @as(u32, 0));
    try touch(&set, "objects.zova");
    try killed(commitAndDie, .{ set.main, Kill{} }, &.{ .{ "CWAL_MUTATE", mutation }, .{ "CWAL_KILL", "recover-begin" } });
    try testing.expect(try hasObject(&set, "later"));
}

test "#631 stamps from before an earlier release used the set refuse nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    try earlierReleaseDied("");
    try testing.expectError(error.CommitSetNeedsRepair, earlierReleaseDied("live-early"));
}

// 2.0.0-alpha.2 and earlier write layout 10, which has no `live`.
test "#631 a set that a release with layout 10 used keeps its check after a clean close" {
    if (!cwal_set.available) return error.SkipZigTest;
    const layout = @offsetOf(cwal.SnapPage, "layout");
    for ([_]u32{ 0, 1 }) |clean| {
        var set = try Set.init();
        defer set.deinit();
        try olderObjects(&set, .store);
        try patchPage(&set, layout, @as(u32, 10));
        try patchPage(&set, @offsetOf(cwal.SnapPage, "clean"), clean);
        if (clean == 1) {
            try expectChanged(&set);
        } else {
            // It died: its page shows nothing.
            try testing.expect(!try hasObject(&set, "later"));
        }
    }
}

/// 2.0.0-alpha.3 writes layout 11. What its page says of the files counts,
/// also after a crash, which sets `clean` to 2.
fn layout11Used(clean: u32) !void {
    var set = try Set.init();
    defer set.deinit();
    try olderAfterKill(&set, .{});
    try patchPage(&set, layout_field, @as(u32, 11));
    if (clean == 1) try patchPage(&set, @offsetOf(cwal.SnapPage, "clean"), clean);
    try expectChanged(&set);
}

test "#546 a set that a release with layout 11 used keeps its check, also after a crash" {
    if (!cwal_set.available) return error.SkipZigTest;
    try layout11Used(2);
    try layout11Used(1);
    setMutation("layout-11-unknown");
    defer setMutation("");
    try testing.expectError(error.ChangedStoreOpened, layout11Used(2));
}

test "#631 a set that a release with an earlier layout has open is refused, and the other way round" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    var db = try Database.open(set.main);
    defer db.deinit();
    for ([_]u32{ 10, 11, cwal.snap_layout }) |layout| {
        try patchPage(&set, @offsetOf(cwal.SnapPage, "layout"), layout);
        if (Database.open(set.main)) |opened| {
            var other = opened;
            other.deinit();
            try testing.expectEqual(cwal.snap_layout, layout);
        } else |err| {
            try testing.expectEqual(error.CommitSetNeedsRepair, err);
            try testing.expect(layout != cwal.snap_layout);
        }
    }
}

/// Child: accept the older object store, and die with the set open.
fn acceptAndDie(main: [:0]const u8, path: [:0]const u8) !void {
    _ = try Database.relocateStores(main, &.{.{ .kind = .object, .path = path }}, .{});
}

/// A relocation that accepted the older store dies at `kill`, once its commit
/// is durable.
fn acceptedAndDied(mutation: []const u8, kill: []const u8) !void {
    var set = try Set.init();
    defer set.deinit();
    try olderAfterKill(&set, .{});
    try expectChanged(&set);
    try killed(acceptAndDie, .{ set.main, set.objects }, &.{ .{ "CWAL_MUTATE", mutation }, .{ "CWAL_KILL", kill } });
    if (std.mem.eql(u8, kill, "closed")) {
        // Before the page forgets the file that was replaced: the same call
        // has to be repeated.
        try expectChanged(&set);
        try testing.expect(try acceptObjects(&set) != 0);
    }
    try testing.expect(!try hasObject(&set, "later"));
}

test "#631 an older store that was accepted stays accepted if the relocation dies" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "closed", "relocate-committed" }) |kill| {
        errdefer std.debug.print("#631 killed at '{s}'\n", .{kill});
        try acceptedAndDied("", kill);
    }
    // The accepted file's own stamp, which comes next, replaces it too.
    try acceptedAndDied("live-accepted-kept", "relocate-committed");
    try testing.expectError(error.CommitSetNeedsRepair, acceptedAndDied("live-accepted-kept,live-accepted-unstamped", "relocate-committed"));
}

/// Child: a replication source that dies with a commit.
fn sourceAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try db.enableReplication(.{});
    _ = try db.putObject("later");
    try commitWith(&db);
    // Nothing in the WAL, which would keep a changed file from being accepted.
    _ = try db.checkpoint(.truncate);
    return die();
}

test "#631 a replication source that accepts a changed store after a kill has its history interrupted" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try killed(sourceAndDie, .{set.main}, &.{});
    try touch(&set, "objects.zova");
    try expectChanged(&set);
    _ = try acceptObjects(&set);
    try testing.expect(try historyInvalidated(&set));
}

/// Child: a standby applies the envelopes in these files, and dies. (An
/// envelope is longer than a command line of Windows can be.)
fn applyAndDie(main: [:0]const u8, envelopes: []const []const u8) !void {
    var handle = try replication.Standby.open(a, main);
    defer handle.close();
    for (envelopes) |path| {
        const envelope = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .unlimited);
        defer a.free(envelope);
        try handle.receive(envelope);
        try testing.expectEqual(@as(usize, 1), try handle.apply(0));
    }
    return die();
}

test "#631 mutation live-incarnation-kept: a standby's slot got another store, and a kill does not refuse it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][:0]const u8{ "", "live-incarnation-kept" }) |mutation| {
        var fixture: standby_tests.ZovaStandby = undefined;
        try fixture.init(true);
        defer fixture.deinit();
        {
            // Its close stamps both stores.
            var handle = try replication.Standby.open(a, fixture.main);
            handle.close();
        }
        // The next store's file has a time of its own.
        try support.testingNextFileTime();
        var files: [2][]u8 = undefined;
        for (&files, [_][]const u8{ "unbind", "bind" }, 0..) |*file, name, i| {
            if (i == 0) try fixture.source.unbind("two") else try fixture.source.bind("three");
            const envelope = try fixture.source.cut();
            defer a.free(envelope);
            try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = envelope });
            errdefer for (files[0..i]) |f| a.free(f);
            file.* = try std.fmt.allocPrint(a, "{s}/{s}", .{ std.fs.path.dirname(fixture.main).?, name });
        }
        defer for (files) |f| a.free(f);
        try killed(applyAndDie, .{ fixture.main, &.{ files[0], files[1] } }, &.{.{ "CWAL_MUTATE", mutation }});
        if (mutation.len != 0) {
            try testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(fixture.main, .{ .read_only = true }));
            continue;
        }
        var db = try Database.openWithOptions(fixture.main, .{ .read_only = true });
        defer db.deinit();
        try testing.expect(try (try (try db.storeView(.vector, "three")).vectors()).hasVector("three", "a"));
    }
}

test "#631 a standby whose store file was replaced after a kill is refused, and goes on with its own file" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: standby_tests.ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const file = blk: {
        var db = try Database.openWithOptions(fixture.main, .{ .read_only = true });
        defer db.deinit();
        var stmt = try db.sqlite_db.prepare("select file from pragma_database_list where name not in ('main', 'temp')");
        defer stmt.deinit();
        try testing.expect(try stmt.step() == .row);
        const path = stmt.columnText(0);
        const at = std.mem.indexOf(u8, path, &fixture.tmp.sub_path).?;
        break :blk try a.dupe(u8, path[at + fixture.tmp.sub_path.len + 1 ..]);
    };
    defer a.free(file);
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try fixture.tmp.dir.copyFile(file, fixture.tmp.dir, "older", testing.io, .{});
    try standby_tests.sourcePut(&fixture, "one", "b");
    const envelope = try fixture.source.cut();
    defer a.free(envelope);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "envelope", .data = envelope });
    const envelope_path = try std.fs.path.join(a, &.{ std.fs.path.dirname(fixture.main).?, "envelope" });
    defer a.free(envelope_path);
    try killed(applyAndDie, .{ fixture.main, &.{envelope_path} }, &.{});
    try swapStandbyStore(&fixture, file, "older", "newest");
    try testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(fixture.main, .{ .read_only = true }));
    try expectDetail(error.CommitSetNeedsRepair, &.{ std.fs.path.basename(file), "create this standby again" });
    try testing.expectError(error.CommitSetNeedsRepair, replication.Standby.open(a, fixture.main));
    try swapStandbyStore(&fixture, file, "newest", "older");
    var db = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    defer db.deinit();
    try testing.expect(try (try (try db.storeView(.vector, "one")).vectors()).hasVector("one", "b"));
}

// ---------------------------------------------------------------------------
// What `-cwal-snap` shows of a store outlives the opens without it: one that
// finds the file missing or unusable must not lose it (#631)
// ---------------------------------------------------------------------------

const Absent = enum {
    missing,
    /// Its file has no rights.
    no_rights,
    /// Another file is at its path.
    text_file,
    /// Another set's file is.
    other_store,
    /// A second link to its file, which no set may have.
    hard_link,

    fn possible(what: Absent) bool {
        return switch (what) {
            .missing, .text_file, .other_store => true,
            // Root reads a file without rights.
            .no_rights => builtin.os.tag != .windows and std.posix.system.getuid() != 0,
            .hard_link => builtin.os.tag != .windows,
        };
    }
};

const Before = enum { clean, killed, killed_checkpointed, killed_cross };

const Case = struct {
    before: Before,
    absent: Absent = .missing,
    source: bool = false,
    /// The images store is lost too.
    both: bool = false,
};

fn enableSource(set: *Set) !void {
    var db = try Database.open(set.main);
    defer db.deinit();
    try db.enableReplication(.{});
}

fn objectsMode(set: *Set, mode: std.posix.mode_t) !void {
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(set.objects, mode));
}

/// The set ended as in `case`, and the object store's own file is
/// `newest.zova` with its WAL, for `absent` with something else at its path.
fn loseObjects(set: *Set, case: Case) !void {
    if (case.source) try enableSource(set);
    {
        // The other files' newest marker names no lost store: recovery would
        // refuse the set for that, and nothing would get to the close.
        var db = try Database.open(set.main);
        defer db.deinit();
        if (case.both) {
            const third = try set.path("third.zova");
            try zova.createVectorStore(third);
            try db.bindNamedStore(.vector, "third", third);
        }
        const images = try (try db.storeView(.vector, if (case.both) "third" else "images")).vectors();
        try db.begin();
        errdefer db.rollback() catch {};
        try db.exec("create table without_objects(x)");
        try images.createVectorCollection("without_objects", .{ .dimensions = 2, .metric = .l2 });
        try db.commit();
    }
    try copy(set, "objects.zova", "older.zova");
    try copy(set, "stores/images.zova", "older-images.zova");
    switch (case.before) {
        .clean => if (case.both) try commitBoth(set.main) else try commitObject(set, "later"),
        .killed, .killed_checkpointed => if (case.both) try killed(commitBothAndDie, .{set.main}, &.{}) else try killed(commitAndDie, .{ set.main, Kill{ .checkpoint = case.before == .killed_checkpointed } }, &.{}),
        .killed_cross => try killed(commitAndDie, .{ set.main, Kill{ .cross = true } }, &.{}),
    }
    if (case.both) {
        try set.rename("stores/images.zova", "newest-images.zova");
        for (all_wal_files) |suffix| try renameSuffix(set, "stores/images.zova", "newest-images.zova", suffix);
    }
    switch (case.absent) {
        .no_rights => return objectsMode(set, 0),
        .hard_link => return @import("database/migration_publication.zig").hardLink(set.objects, try set.path("second.zova")),
        else => {},
    }
    try set.rename("objects.zova", "newest.zova");
    for (all_wal_files) |suffix| try renameSuffix(set, "objects.zova", "newest.zova", suffix);
    switch (case.absent) {
        .text_file => try set.tmp.dir.writeFile(testing.io, .{ .sub_path = "objects.zova", .data = "no database" }),
        .other_store => {
            var db = try Database.create(set.objects);
            db.deinit();
            // Its record of the set that owns it goes with the file.
            try delete(set, "objects.zova-cwal-own");
        },
        else => {},
    }
}

/// A commit to each store alone.
fn commitBoth(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    _ = try db.putObject("later");
    try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("later", .{ .dimensions = 2, .metric = .l2 });
}

fn commitBothAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    _ = try db.putObject("later");
    try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("later", .{ .dimensions = 2, .metric = .l2 });
    return die();
}

const all_wal_files = [_][]const u8{ "-wal", "-shm", "-zwal", "-zshm" };

fn renameSuffix(set: *Set, from: []const u8, to: []const u8, suffix: []const u8) !void {
    var buffers: [2][64]u8 = undefined;
    set.rename(try std.fmt.bufPrint(&buffers[0], "{s}{s}", .{ from, suffix }), try std.fmt.bufPrint(&buffers[1], "{s}{s}", .{ to, suffix })) catch |err| if (err != error.FileNotFound) return err;
}

/// The older copy is put in the lost store's place.
fn restoreOlder(set: *Set, case: Case) !void {
    switch (case.absent) {
        .no_rights => {
            try objectsMode(set, 0o644);
            try set.rename("objects.zova", "newest.zova");
        },
        .hard_link => {
            try delete(set, "second.zova");
            try set.rename("objects.zova", "newest.zova");
        },
        else => try delete(set, "objects.zova"),
    }
    for (all_wal_files) |suffix| {
        if (case.absent == .no_rights or case.absent == .hard_link) {
            try renameSuffix(set, "objects.zova", "newest.zova", suffix);
        } else {
            var buffer: [64]u8 = undefined;
            try delete(set, try std.fmt.bufPrint(&buffer, "objects.zova{s}", .{suffix}));
        }
    }
    try copyWithTime(set, "older.zova", "objects.zova");
    if (case.both) try copyWithTime(set, "older-images.zova", "stores/images.zova");
}

fn expectOpenFails(set: *Set, read_only: bool) !void {
    if (Database.openWithOptions(set.main, .{ .read_only = read_only })) |opened| {
        var db = opened;
        db.deinit();
        return error.OpenedWithoutStore;
    } else |_| {}
}

fn olderAfterAbsence(case: Case, opens: []const bool) !void {
    errdefer std.debug.print("#631 {any}, opens read-only: {any}\n", .{ case, opens });
    var set = try Set.init();
    defer set.deinit();
    try loseObjects(&set, case);
    for (opens) |read_only| try expectOpenFails(&set, read_only);
    try restoreOlder(&set, case);
    try expectChanged(&set);
    // Its own file is still good.
    try delete(&set, "objects.zova");
    try set.rename("newest.zova", "objects.zova");
    for (all_wal_files) |suffix| try renameSuffix(&set, "newest.zova", "objects.zova", suffix);
    if (case.both) {
        try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
        try expectDetail(error.CommitSetNeedsRepair, &.{"images.zova"});
        try delete(&set, "stores/images.zova");
        try set.rename("newest-images.zova", "stores/images.zova");
        for (all_wal_files) |suffix| try renameSuffix(&set, "newest-images.zova", "stores/images.zova", suffix);
    }
    if (case.before == .killed_cross) try expectRows(set.main, 2) else try testing.expect(try hasObject(&set, "later"));
    if (case.source) try testing.expect(!try historyInvalidated(&set));
}

test "#631 an older copy is refused after opens that could not use the store" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Absent)) |absent| {
        if (!absent.possible()) continue;
        for (std.enums.values(Before)) |before| for ([_]bool{ false, true }) |source| {
            for ([_][]const bool{ &.{true}, &.{false}, &.{ true, false, false } }) |opens| {
                try olderAfterAbsence(.{ .before = before, .absent = absent, .source = source }, opens);
            }
        };
    }
}

test "#631 older copies of two lost stores are refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Before{ .clean, .killed }) |before| for ([_]bool{ false, true }) |source| {
        try olderAfterAbsence(.{ .before = before, .source = source, .both = true }, &.{ true, false });
    };
}

test "#631 a source that accepts an older copy after an open without the store has its history interrupted" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Before{ .clean, .killed, .killed_checkpointed }) |before| {
        errdefer std.debug.print("#631 {t}\n", .{before});
        var set = try Set.init();
        defer set.deinit();
        const case: Case = .{ .before = before, .source = true };
        try loseObjects(&set, case);
        try expectOpenFails(&set, true);
        try restoreOlder(&set, case);
        try testing.expectEqual(@as(u32, 1), try acceptObjects(&set));
        try testing.expect(try historyInvalidated(&set));
        try testing.expect(!try hasObject(&set, "later"));
    }
}

/// Child: an open that fails.
fn openWithoutStore(main: [:0]const u8) !void {
    var db = Database.open(main) catch return;
    db.deinit();
    return error.OpenedWithoutStore;
}

test "#631 an older copy is refused after an open without the store that ended at any event" {
    if (!cwal_set.available) return error.SkipZigTest;
    const tags = "open-alive,open-create,recover-begin,recover-reset-shm,snap-synced,reset-held,ckpt-reset,write-db,write-other,sync,sync-done,truncate,delete";
    for ([_]Before{ .clean, .killed }) |before| for ([_]bool{ false, true }) |power| {
        var at: usize = 1;
        while (at < 400) : (at += 1) {
            errdefer std.debug.print("#631 {t}, power loss {}, event {d}\n", .{ before, power, at });
            var set = try Set.init();
            defer set.deinit();
            const case: Case = .{ .before = before };
            try loseObjects(&set, case);
            var buffer: [24]u8 = undefined;
            const env = [_][2][]const u8{
                .{ "CWAL_CRASH_TAG", tags },
                .{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&buffer, "{d}", .{at}) },
                .{ "CWAL_POWERLOSS", "1" },
                .{ "CWAL_SEED", "7" },
            };
            var child = try cwal_child.spawn(openWithoutStore, .{set.main}, .{ .env = env[0..if (power) 4 else 2] });
            const outcome = try cwal_child.outcome(&child);
            try expectOpenFails(&set, false);
            try restoreOlder(&set, case);
            try expectChanged(&set);
            if (outcome == .finished) break;
        } else return error.SweepTooLong;
        std.debug.print("#631 {t}, power loss {}: {d} events\n", .{ before, power, at });
    };
}

/// Child: the images store is unbound, and the process dies. A reader keeps
/// that commit out of main's file, which still lists the store.
fn unbindAndDie(main: [:0]const u8) !void {
    var reader = try Database.openWithOptions(main, .{ .read_only = true });
    defer reader.deinit();
    try reader.exec("begin; select count(*) from t");
    var db = try Database.open(main);
    defer db.deinit();
    try db.unbindNamedStore(.vector, "images");
    return die();
}

test "#631 the file of a store that was unbound before a kill may change" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |source| {
        errdefer std.debug.print("#631 replication {}\n", .{source});
        var set = try Set.init();
        defer set.deinit();
        if (source) try enableSource(&set);
        try killed(unbindAndDie, .{set.main}, &.{});
        try testing.expect((try set.tmp.dir.statFile(testing.io, if (source) "main.zova-zwal" else "main.zova-wal", .{})).size > 32);
        try touch(&set, "stores/images.zova");
        try testing.expect(try hasObject(&set, "payload"));
        try commitObject(&set, "later");
    }
}

test "#631 mutation live-departed-kept: an unbound store's changed file is refused after a kill" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try killed(unbindAndDie, .{set.main}, &.{.{ "CWAL_MUTATE", "live-departed-kept" }});
    try touch(&set, "stores/images.zova");
    try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
}

/// Child: unbind the object store, whose commit writes main and the vector
/// store. A reader keeps it out of main's file, which still lists the store.
fn unbindObjects(main: [:0]const u8) !void {
    // The unbind's last checkpoints wait this long for the reader.
    var db = try Database.openWithOptions(main, .{ .busy_timeout_ms = 20 });
    // Last, because a reader leaves the WALs as they are.
    defer db.deinit();
    var reader = try Database.openWithOptions(main, .{ .read_only = true });
    defer reader.deinit();
    try reader.exec("begin; select count(*) from t");
    try db.unbindObjectStore();
}

const Replaced = struct { refused: usize = 0, unbound: usize = 0 };

/// An older copy, which lacks a commit over every file, takes the place of the
/// object store after `unbindObjects` ended at any event. The set opens only if
/// that unbound the store, and in no case loses the commit.
fn olderAfterUnbind(source: bool, mutation: []const u8) !Replaced {
    var ends: Replaced = .{};
    var at: usize = 1;
    while (at < 1000) : (at += 1) {
        errdefer if (mutation.len == 0) std.debug.print("#631 unbind, source {}, event {d}\n", .{ source, at });
        var set = try Set.init();
        defer set.deinit();
        if (source) try enableSource(&set);
        try copy(&set, "objects.zova", "older.zova");
        try killed(commitAndDie, .{ set.main, Kill{ .cross = true } }, &.{});
        var buffer: [24]u8 = undefined;
        var child = try cwal_child.spawn(unbindObjects, .{set.main}, .{ .env = &.{
            .{ "CWAL_MUTATE", mutation },
            .{ "CWAL_CRASH_TAG", live_tags },
            .{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&buffer, "{d}", .{at}) },
        } });
        const outcome = try cwal_child.outcome(&child);
        try testing.expect(outcome != .failed);
        {
            // The older copy has no WAL of its own.
            try set.rename("objects.zova", "newest.zova");
            for (all_wal_files) |suffix| try renameSuffix(&set, "objects.zova", "newest.zova", suffix);
            try set.rename("older.zova", "objects.zova");
        }
        setMutation(mutation);
        defer setMutation("");
        const opened = Database.open(set.main);
        if (opened) |handle| {
            var db = handle;
            defer db.deinit();
            if (try db.boundObjectStore(a)) |found| {
                var info = found;
                info.deinit(a);
                return error.OlderCopyAccepted;
            }
            ends.unbound += 1;
        } else |err| {
            try testing.expectEqual(error.CommitSetNeedsRepair, err);
            try expectDetail(err, &.{ "objects.zova", "changed or replaced outside Zova" });
            try set.rename("objects.zova", "older.zova");
            try set.rename("newest.zova", "objects.zova");
            for (all_wal_files) |suffix| try renameSuffix(&set, "newest.zova", "objects.zova", suffix);
            try expectRows(set.main, 2);
            ends.refused += 1;
        }
        if (outcome == .finished) return ends;
    }
    return error.SweepTooLong;
}

test "#631 an older copy after an unbind that was killed at any event: refused, unless the store is unbound" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |source| {
        const ends = try olderAfterUnbind(source, "");
        std.debug.print("#631 older copy after an unbind, source {}: {d} refused, {d} unbound\n", .{ source, ends.refused, ends.unbound });
        try testing.expect(ends.refused > 5 and ends.unbound > 5);
    }
}

/// Whether salvage of a refused set reads the object store, or names it as
/// left out. Only one of both.
fn salvageNamesObjects(set: *Set) !bool {
    var db = try Database.openRefusedCwalSetForSalvageWithExtensions(set.main, zova.bundledExtensionRegistry());
    defer db.deinit();
    var hidden = try db.listUnfinishedUnbinds(a);
    defer hidden.deinit(a);
    if (try db.boundObjectStore(a)) |found| {
        var info = found;
        info.deinit(a);
        try testing.expectEqual(0, hidden.items.len);
        return true;
    }
    if (hidden.items.len == 0) return false;
    try testing.expectEqual(1, hidden.items.len);
    try testing.expectEqual(.object, hidden.items[0].kind);
    try testing.expectEqualStrings(set.objects, hidden.items[0].path);
    return true;
}

const Accepted = struct { bound: usize = 0, unbound: usize = 0, refused: usize = 0 };

/// Another file takes the place of the object store after `unbindObjects`
/// ended at any event: the same content, written again, or for `older` a copy
/// that lacks the last commit over every file. A relocation accepts the first
/// if the unbind never finished, and never the second. It says that the store
/// is not bound if the unbind did finish.
fn acceptedAfterUnbind(source: bool, older: bool, mutation: []const u8) !Accepted {
    var ends: Accepted = .{};
    var at: usize = 1;
    while (at < 1000) : (at += 1) {
        errdefer if (mutation.len == 0) std.debug.print("#930 unbind, source {}, older {}, event {d}\n", .{ source, older, at });
        var set = try Set.init();
        defer set.deinit();
        if (source) try enableSource(&set);
        if (older) {
            try copy(&set, "objects.zova", "older.zova");
            try killed(commitAndDie, .{ set.main, Kill{ .cross = true } }, &.{});
        }
        var buffer: [24]u8 = undefined;
        var child = try cwal_child.spawn(unbindObjects, .{set.main}, .{ .env = &.{
            .{ "CWAL_CRASH_TAG", live_tags },
            .{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&buffer, "{d}", .{at}) },
        } });
        const outcome = try cwal_child.outcome(&child);
        try testing.expect(outcome != .failed);
        if (older) {
            try set.rename("objects.zova", "newest.zova");
            for (all_wal_files) |suffix| try renameSuffix(&set, "objects.zova", "newest.zova", suffix);
            try set.rename("older.zova", "objects.zova");
        } else try touch(&set, "objects.zova");
        setMutation(mutation);
        defer setMutation("");
        const opens = if (Database.open(set.main)) |handle| blk: {
            var db = handle;
            db.deinit();
            break :blk true;
        } else |err| blk: {
            try testing.expectEqual(error.CommitSetNeedsRepair, err);
            break :blk false;
        };
        const named = if (opens or source) null else try salvageNamesObjects(&set);
        if (acceptObjects(&set)) |_| {
            if (older) return error.OlderCopyAccepted;
            var db = try Database.open(set.main);
            defer db.deinit();
            var info = try db.boundObjectStore(a) orelse return error.StoreNotBound;
            info.deinit(a);
            try testing.expect(try db.hasObject(zova.objectId("payload")));
            // Salvage copied the store or said that it left it out.
            if (named) |it| if (!it) return error.StoreLeftOutUnnamed;
            ends.bound += 1;
        } else |err| switch (err) {
            // Only a finished unbind leaves the store unbound.
            error.BoundStoreNotFound => {
                if (!opens) return error.NoWayOut;
                try expectDetail(err, &.{"the set has no object_store"});
                ends.unbound += 1;
            },
            error.CommitSetNeedsRepair, error.BoundStoreInvalid => {
                if (!older) return err;
                try set.rename("objects.zova", "older.zova");
                try set.rename("newest.zova", "objects.zova");
                for (all_wal_files) |suffix| try renameSuffix(&set, "newest.zova", "objects.zova", suffix);
                try expectRows(set.main, 2);
                ends.refused += 1;
            },
            else => return err,
        }
        if (outcome == .finished) return ends;
    }
    return error.SweepTooLong;
}

test "#930 a store file replaced after an unbind that was killed at any event: a relocation accepts it, unless the store is unbound" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |source| for ([_]bool{ false, true }) |older| {
        const ends = try acceptedAfterUnbind(source, older, "");
        std.debug.print("#930 relocation after an unbind, source {}, older {}: {d} bound, {d} unbound, {d} refused\n", .{ source, older, ends.bound, ends.unbound, ends.refused });
        try testing.expect((if (older) ends.refused else ends.bound) > 5 and ends.unbound > 5);
    };
}

test "#930 mutation relocate-unlisted-refused: nothing accepts the file after a torn unbind" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectError(error.NoWayOut, acceptedAfterUnbind(false, false, "relocate-unlisted-refused"));
}

test "#930 mutation salvage-hides-unbind: salvage leaves the store out and does not say so" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectError(error.StoreLeftOutUnnamed, acceptedAfterUnbind(false, false, "salvage-hides-unbind"));
}

test "#930 a relocation that names a store which was never bound changes nothing after a torn commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try killed(commitAndDie, .{ set.main, Kill{ .cross = true } }, &.{.{ "CWAL_KILL", "sync-m0" }});
    const names = [_][]const u8{ "main.zova", "main.zova-wal", "main.zova-zwal" };
    var before: [names.len]?[]u8 = @splat(null);
    defer for (before) |bytes| if (bytes) |b| a.free(b);
    for (names, &before) |name, *bytes| bytes.* = read(&set, name) catch |err| if (err == error.FileNotFound) null else return err;
    try testing.expectError(error.BoundStoreNotFound, Database.relocateStores(set.main, &.{.{ .kind = .object, .name = "never", .path = set.objects }}, .{}));
    try expectDetail(error.BoundStoreNotFound, &.{"never"});
    for (names, before) |name, was| {
        const now = read(&set, name) catch |err| if (err == error.FileNotFound) null else return err;
        defer if (now) |bytes| a.free(bytes);
        try testing.expectEqual(was == null, now == null);
        if (was) |bytes| try testing.expectEqualSlices(u8, bytes, now.?);
    }
    try expectRows(set.main, 1);
}

/// Child: an unbind that fails, and what `after` says before the death.
fn failUnbindAndDie(main: [:0]const u8, after: enum { nothing, checkpoint }) !void {
    var db = try Database.open(main);
    defer db.deinit();
    cwal_child.setHooks(&.{ .{ "CWAL_FAIL_TAG", "write-wal" }, .{ "CWAL_FAIL_AT", "1" }, .{ "CWAL_FAIL_KIND", "full" } });
    if (db.unbindObjectStore()) |_| return error.UnbindDidNotFail else |_| {}
    cwal_child.setHooks(&.{ .{ "CWAL_FAIL_TAG", "" }, .{ "CWAL_FAIL_AT", "" }, .{ "CWAL_FAIL_KIND", "" } });
    if (after == .checkpoint) {
        _ = try db.putObject("later");
        _ = try db.checkpoint(.truncate);
    }
    return die();
}

test "#631 an older copy after a failed unbind and a kill is refused, and the store's own file opens" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "live-leaving-kept" }) |mutation| for ([_]bool{ false, true }) |checkpoint| {
        errdefer std.debug.print("#631 failed unbind, checkpoint {}, mutation \"{s}\"\n", .{ checkpoint, mutation });
        var set = try Set.init();
        defer set.deinit();
        try copy(&set, "objects.zova", "older.zova");
        const env = [_][2][]const u8{.{ "CWAL_MUTATE", mutation }};
        if (checkpoint) try killed(failUnbindAndDie, .{ set.main, .checkpoint }, &env) else try killed(failUnbindAndDie, .{ set.main, .nothing }, &env);
        try putOlder(&set, true);
        if (checkpoint and mutation.len != 0) {
            try testing.expect(!try hasObject(&set, "later"));
            continue;
        }
        try expectChanged(&set);
        try putNewest(&set, true);
        try testing.expectEqual(checkpoint, try hasObject(&set, "later"));
    };
}

test "#631 mutation live-departed-early: a torn unbind lets an older copy in" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectError(error.OlderCopyAccepted, olderAfterUnbind(false, "live-departed-early"));
}

test "#631 mutation live-leaving-passed: a torn unbind hides the older copy until a commit is lost" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Each of three rules is enough alone: the pass that ends after the torn
    // unbind, that a store which main no longer lists is no member (#895), and
    // that nothing is cut before the whole set is checked (#930). The copy also
    // lacks a commit that others have, which the rule of #937 would refuse it
    // for (`hidden-lack`), and `dropped-same-pass` can end the pass too.
    const three = [_][]const u8{ "live-leaving-passed", "unlisted-counted", "cut-each-pass" };
    inline for (0..three.len) |rule| {
        _ = try olderAfterUnbind(false, three[(rule + 1) % 3] ++ "," ++ three[(rule + 2) % 3] ++ ",hidden-lack,dropped-same-pass");
    }
    if (olderAfterUnbind(false, three[0] ++ "," ++ three[1] ++ "," ++ three[2] ++ ",hidden-lack,dropped-same-pass")) |_| return error.NothingLost else |err| std.debug.print("#631 live-leaving-passed: {t}\n", .{err});
}

/// The older copy is accepted after an open without the store.
fn olderOpensAfterAbsence(case: Case, page: []const [2]u32) !void {
    var set = try Set.init();
    defer set.deinit();
    try loseObjects(&set, case);
    for (page) |field| try patchPage(&set, field[0], field[1]);
    try expectOpenFails(&set, false);
    try restoreOlder(&set, case);
    try expectChanged(&set);
}

const layout_field = @offsetOf(cwal.SnapPage, "layout");

test "#631 mutation absent-stamp-unread: an open without the store lets the older copy in" {
    if (!cwal_set.available) return error.SkipZigTest;
    setMutation("absent-stamp-unread");
    defer setMutation("");
    for ([_]bool{ false, true }) |source| {
        try testing.expectError(error.ChangedStoreOpened, olderOpensAfterAbsence(.{ .before = .killed, .source = source }, &.{}));
    }
}

test "#631 an older copy is refused after opens without the store of a set that 2.0.0-alpha.2 closed" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Absent{ .missing, .no_rights, .text_file }) |absent| {
        if (!absent.possible()) continue;
        try olderOpensAfterAbsence(.{ .before = .clean, .absent = absent }, &.{.{ layout_field, 10 }});
        // The open dies after recovery began: only `live` is left.
        if (absent != .missing) continue;
        var set = try Set.init();
        defer set.deinit();
        const case: Case = .{ .before = .clean, .absent = absent };
        try loseObjects(&set, case);
        try patchPage(&set, layout_field, @as(u32, 10));
        try killed(openWithoutStore, .{set.main}, &.{.{ "CWAL_KILL", "snap-synced" }});
        try restoreOlder(&set, case);
        try expectChanged(&set);
    }
}

/// The page is from a clean close of 2.0.0-alpha.2, and the open without the
/// store dies.
fn carriedStamps(mutation: []const u8) !void {
    var set = try Set.init();
    defer set.deinit();
    const case: Case = .{ .before = .clean };
    try loseObjects(&set, case);
    try patchPage(&set, layout_field, @as(u32, 10));
    try killed(openWithoutStore, .{set.main}, &.{ .{ "CWAL_MUTATE", mutation }, .{ "CWAL_KILL", "snap-synced" } });
    try restoreOlder(&set, case);
    try expectChanged(&set);
}

test "#631 mutation stamps-not-carried: a killed open loses what the clean close recorded" {
    if (!cwal_set.available) return error.SkipZigTest;
    try carriedStamps("");
    try testing.expectError(error.ChangedStoreOpened, carriedStamps("stamps-not-carried"));
}

/// An earlier release used the set after a kill and changed the object store's
/// file, and died too. Then the file is away for one open.
fn earlierReleaseThenAway() !void {
    var set = try Set.init();
    defer set.deinit();
    try loseObjects(&set, .{ .before = .killed_checkpointed });
    try patchPage(&set, @offsetOf(cwal.SnapPage, "clean"), @as(u32, 0));
    try touch(&set, "newest.zova");
    try expectOpenFails(&set, false);
    try set.rename("newest.zova", "objects.zova");
    try testing.expect(try hasObject(&set, "later"));
}

test "#631 a store that an earlier release changed is not refused after an open without it" {
    if (!cwal_set.available) return error.SkipZigTest;
    try earlierReleaseThenAway();
    setMutation("absent-live-kept");
    defer setMutation("");
    try testing.expectError(error.CommitSetNeedsRepair, earlierReleaseThenAway());
}

/// A relocation of the older store, at a new path, fails to save or dies
/// before that (`kill`). It accepts nothing: back at its recorded path the
/// older file is refused, and the store's own file opens.
fn failedAcceptanceAfter(died: bool, kill: []const u8, mutation: []const u8) !void {
    var set = try Set.init();
    defer set.deinit();
    try copyWithTime(&set, "objects.zova", "older.zova");
    if (died) try killed(commitAndDie, .{ set.main, Kill{ .checkpoint = true } }, &.{}) else try commitObject(&set, "later");
    try putOlder(&set, true);
    try expectChanged(&set);
    try set.rename("objects.zova", "moved.zova");
    const moved = try set.path("moved.zova");
    if (kill.len == 0) {
        var child = try cwal_child.spawn(relocateFails, .{ set.main, moved }, .{ .env = &.{.{ "CWAL_MUTATE", mutation }} });
        try testing.expect(try cwal_child.outcome(&child) == .finished);
    } else try killed(acceptAndDie, .{ set.main, moved }, &.{ .{ "CWAL_MUTATE", mutation }, .{ "CWAL_KILL", kill } });
    try set.rename("moved.zova", "objects.zova");
    try expectChanged(&set);
    try putNewest(&set, true);
    try testing.expect(try hasObject(&set, "later"));
}

test "#631 a relocation that fails or dies before it is saved accepts nothing, after a kill too" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |died| for ([_][]const u8{ "", "changed-accepted", "relocate-opened" }) |kill| {
        errdefer std.debug.print("#631 died before {}, relocation killed at '{s}'\n", .{ died, kill });
        try failedAcceptanceAfter(died, kill, "");
    };
}

test "#631 mutation live-accepted-early: a relocation that fails or dies after a kill accepts the file" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "relocate-opened" }) |kill| {
        try testing.expectError(error.ChangedStoreOpened, failedAcceptanceAfter(true, kill, "live-accepted-early"));
    }
}

test "#631 mutation changed-stamp-stale: a failed relocation after a kill brings an earlier close's stamp back" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectError(error.ChangedStoreOpened, failedAcceptanceAfter(true, "", "changed-stamp-stale"));
}

/// What happens beside a handle that runs nothing any more, and closes last.
const Beside = enum {
    /// Another store gets the slot of `images`: of the same kind, of another
    /// kind, or from a split.
    bind_same,
    bind_other,
    split,
    /// The slot stays empty.
    unbind,
    /// A store gets an empty slot.
    bind_empty,

    fn file(case: Beside) ?[]const u8 {
        return switch (case) {
            .unbind => null,
            else => "new.zova",
        };
    }
};

fn writeNew(db: *Database, case: Beside, name: [:0]const u8) !void {
    switch (case) {
        .bind_same, .bind_empty => try (try (try db.storeView(.vector, "new")).vectors()).createVectorCollection(name, .{ .dimensions = 2, .metric = .l2 }),
        .split => try db.createVectorCollection(name, .{ .dimensions = 2, .metric = .l2 }),
        .bind_other => try db.createGraph(name),
        .unbind => {},
    }
}

/// `idle` was opened first, runs nothing after the change and closes last.
/// The new store's file from before its last commits stays as `older-new.zova`,
/// the object store's as `older.zova`.
fn closeStaleLast(set: *Set, case: Beside, read_only: bool, source: bool) !void {
    const new = try set.path("new.zova");
    if (source) {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.enableReplication(.{});
    }
    try copy(set, "objects.zova", "older.zova");
    var idle = try Database.openWithOptions(set.main, .{ .read_only = read_only });
    var idle_open = true;
    defer if (idle_open) idle.deinit();
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        _ = try db.putObject("later");
        const slots = db.cwal_conn.?.present;
        if (case != .bind_empty) {
            try db.unbindNamedStore(.vector, "images");
            // The slot is free once main's file no longer lists the store.
            _ = try db.checkpoint(.passive);
            // On a source it is free after the next cut.
            if (source) _ = try cwal_set.replicationCut(db.cwal_conn.?);
        }
        switch (case) {
            .bind_same, .bind_empty => {
                try zova.createVectorStore(new);
                try db.bindNamedStore(.vector, "new", new);
            },
            .bind_other => {
                try zova.createGraphStore(new);
                try db.bindNamedStore(.graph, "default", new);
            },
            .split => _ = try db.splitNamedStore(.vector, "default", new),
            // The store cannot come back meanwhile: `idle` still has its file.
            .unbind => try testing.expect(std.meta.isError(db.bindNamedStore(.vector, "images", set.images))),
        }
        if (case != .bind_empty and case != .unbind) try testing.expectEqual(slots, db.cwal_conn.?.present);
        try writeNew(&db, case, "first");
        _ = try db.checkpoint(.passive);
        if (case.file()) |name| try copy(set, name, "older-new.zova");
        try writeNew(&db, case, "second");
        _ = try db.checkpoint(.passive);
    }
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    idle_open = false;
    idle.deinit();
}

/// Every member in turn is replaced by its older copy, and put back.
fn expectEachChanged(set: *Set, case: Beside) !void {
    for ([_][2]?[]const u8{ .{ "objects.zova", "older.zova" }, .{ case.file(), "older-new.zova" } }) |pair| {
        const name = pair[0] orelse continue;
        try set.rename(name, "own.zova");
        try copy(set, pair[1].?, name);
        for ([_]bool{ true, false }) |read_only| {
            if (Database.openWithOptions(set.main, .{ .read_only = read_only })) |opened| {
                var db = opened;
                db.deinit();
                std.debug.print("an older {s} opened\n", .{name});
                return error.ChangedStoreOpened;
            } else |err| if (err != error.CommitSetNeedsRepair) return err;
            try expectDetail(error.CommitSetNeedsRepair, &.{ name, "older copy" });
        }
        try delete(set, name);
        try set.rename("own.zova", name);
    }
}

fn expectOpens(set: *Set) !void {
    for ([_]bool{ true, false, true }) |read_only| {
        var db = try Database.openWithOptions(set.main, .{ .read_only = read_only });
        defer db.deinit();
        try testing.expect(try db.hasObject(zova.objectId("later")));
    }
}

test "#788 a handle that saw no change of the stores and closes last records the stores of now" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Beside)) |case| for (0..8) |n| {
        const mutation: []const u8 = if (n & 4 != 0) "close-list-fails" else "";
        errdefer std.debug.print("case {t} read_only={} source={} \"{s}\"\n", .{ case, n & 1 != 0, n & 2 != 0, mutation });
        // Each store's older copy is refused, also before the set was opened.
        for ([_]bool{ false, true }) |opened| {
            var set = try Set.init();
            defer set.deinit();
            {
                setMutation(mutation);
                defer setMutation("");
                try closeStaleLast(&set, case, n & 1 != 0, n & 2 != 0);
            }
            if (opened) try expectOpens(&set);
            try expectEachChanged(&set, case);
            try expectOpens(&set);
        }
    };
}

test "#788 mutations stale-list-stamped and stale-close-clean: a set that only Zova wrote does not open" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Beside{ .bind_same, .bind_other, .split }) |case| for ([_][]const u8{ "stale-list-stamped", "close-list-fails,stale-close-clean" }) |mutation| {
        errdefer std.debug.print("case {t} \"{s}\"\n", .{ case, mutation });
        var set = try Set.init();
        defer set.deinit();
        {
            setMutation(mutation);
            defer setMutation("");
            try closeStaleLast(&set, case, false, false);
        }
        try testing.expectError(error.CommitSetNeedsRepair, expectOpens(&set));
    };
}

test "#788 relocating stores and changing replication wait for every other handle" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |source| {
        var set = try Set.init();
        defer set.deinit();
        if (source) {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.enableReplication(.{});
        }
        var idle = try Database.openWithOptions(set.main, .{ .read_only = true });
        defer idle.deinit();
        try testing.expectError(error.Busy, acceptObjects(&set));
        var db = try Database.open(set.main);
        defer db.deinit();
        try testing.expectError(error.Busy, if (source) db.disableReplication() else db.enableReplication(.{}));
    }
}

/// A standby applies an unbind and a bind into the same slot, or a bind into
/// an empty one, beside a reader that closes last. With `keep`, the file of the
/// store that it takes out stays, as it does on Windows while the reader has it
/// open; without, the apply deletes it where the system lets it.
fn staleStandbyReader(reuse: bool, keep: bool, mutation: []const u8) !void {
    var fixture: standby_tests.ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    // The next store's file has a time of its own.
    try support.testingNextFileTime();
    var idle = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    var idle_open = true;
    defer if (idle_open) idle.deinit();
    {
        setMutation(if (keep) "standby-keeps-departed" else "");
        defer setMutation("");
        var handle = try replication.Standby.open(a, fixture.main);
        defer handle.close();
        for ([_]bool{ true, false }) |unbind| {
            if (unbind and !reuse) continue;
            if (unbind) try fixture.source.unbind("two") else try fixture.source.bind("three");
            const envelope = try fixture.source.cut();
            defer a.free(envelope);
            try handle.receive(envelope);
            try testing.expectEqual(@as(usize, 1), try handle.apply(0));
        }
    }
    {
        setMutation(mutation);
        defer setMutation("");
        idle_open = false;
        idle.deinit();
    }
    {
        var db = try Database.openWithOptions(fixture.main, .{ .read_only = true });
        defer db.deinit();
        try testing.expect(try (try (try db.storeView(.vector, "three")).vectors()).hasVector("three", "a"));
    }
    var handle = try replication.Standby.open(a, fixture.main);
    handle.close();
}

test "#788 a standby's reader that saw no change of the stores and closes last" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][2]bool{ .{ true, true }, .{ true, false }, .{ false, false } }) |case| for ([_][]const u8{ "", "close-list-fails" }) |mutation| {
        errdefer std.debug.print("case reuse={} keep={} \"{s}\"\n", .{ case[0], case[1], mutation });
        try staleStandbyReader(case[0], case[1], mutation);
    };
    // The reader records the file of the store that is gone for the slot's new
    // one.
    try testing.expectError(error.CommitSetNeedsRepair, staleStandbyReader(true, true, "stale-list-stamped"));
    // Once the file is deleted, the reader has no stamp for the slot.
    if (builtin.os.tag != .windows) try staleStandbyReader(true, false, "stale-list-stamped");
}

/// What another handle does while an open of the set waits for it (#791).
const Other = enum {
    /// The first open after a kill inside a checkpoint gives main, or the
    /// store, its stamp again.
    settle_main,
    settle_store,
    /// A relocation accepts an older object store at its path, after a kill or
    /// a clean close, or at a new path.
    accept_killed,
    accept_closed,
    accept_moved,
    enable,
    disable,

    fn accepts(self: Other) bool {
        return switch (self) {
            .accept_killed, .accept_closed, .accept_moved => true,
            else => false,
        };
    }

    /// Where it pauses.
    fn points(self: Other) []const []const u8 {
        return switch (self) {
            .settle_main => &.{ "open-gated", "live-settle-main", "live-known" },
            .settle_store => &.{ "open-gated", "live-settle-store", "live-known" },
            .accept_killed, .accept_closed, .accept_moved => &.{ "open-gated", "changed-accepted", "relocate-opened", "alone", "relocate-committed", "relocate-checkpointed" },
            .enable => &.{ "alone", "live-unknown", "live-known", "repl_enable_state" },
            .disable => &.{ "alone", "live-unknown", "live-known", "repl_disable_state" },
        };
    }

    fn init(self: Other, set: *Set) !void {
        switch (self) {
            .settle_main => try endSet(set, .main_checkpoint, 0, &.{}),
            .settle_store => try endSet(set, .store_checkpoint, 0, &.{}),
            .accept_killed => try olderAfterKill(set, .{}),
            .accept_closed, .accept_moved => {
                try olderObjects(set, .store);
                if (self == .accept_moved) try set.rename("objects.zova", "moved.zova");
            },
            .enable, .disable => {
                try commitObject(set, "later");
                if (self == .disable) try enableSource(set);
            },
        }
    }

    fn objects(self: Other, set: *Set) ![:0]const u8 {
        return if (self == .accept_moved) set.path("moved.zova") else set.objects;
    }
};

fn runOther(what: Other, main: [:0]const u8, objects: [:0]const u8) !void {
    if (what.accepts()) return acceptAndDie(main, objects);
    var db = try Database.open(main);
    defer db.deinit();
    switch (what) {
        .enable => try db.enableReplication(.{}),
        .disable => try db.disableReplication(),
        else => {},
    }
}

/// Child: an open that nothing may fail, and what it sees of the store.
fn openBehind(main: [:0]const u8, read_only: bool, later: bool) !void {
    var db = try Database.openWithOptions(main, .{ .read_only = read_only, .busy_timeout_ms = 100 });
    defer db.deinit();
    try testing.expect(try db.hasObject(zova.objectId("payload")));
    try testing.expectEqual(later, try db.hasObject(zova.objectId("later")));
    if (!read_only) _ = try db.putObject("beside");
}

/// Wait until `child` is at `point`.
fn pausedAt(set: *Set, child: *test_child.Child, label: []const u8, point: []const u8) !void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    return child.reaches(try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}/{s}.{s}.reached", .{ set.tmp.sub_path[0..], label, point }));
}

fn goOn(set: *Set, label: []const u8, point: []const u8) !void {
    var buffer: [128]u8 = undefined;
    const name = try std.fmt.bufPrint(&buffer, "{s}.{s}.go", .{ label, point });
    (try set.tmp.dir.createFile(testing.io, name, .{})).close(testing.io);
}

fn endsSoon(child: *test_child.Child) !cwal_child.Outcome {
    return if (try child.endsWithin(60_000)) cwal_child.outcome(child) else error.WaitsForever;
}

/// Another file in the object store's place is refused, also after a further
/// commit and a kill, and with its own file back the set opens.
fn expectStampsRight(set: *Set, objects: []const u8, later: bool) !void {
    for ([_]bool{ false, true }) |after_kill| {
        errdefer std.debug.print("stamps after a kill: {}\n", .{after_kill});
        if (after_kill) try killed(commitAndDie, .{ set.main, Kill{ .cross = true } }, &.{});
        try set.rename(objects, "own.zova");
        try copy(set, "own.zova", objects);
        for ([_]bool{ false, true }) |read_only| {
            try testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(set.main, .{ .read_only = read_only }));
            try expectDetail(error.CommitSetNeedsRepair, &.{ objects, "older copy" });
        }
        try delete(set, objects);
        try set.rename("own.zova", objects);
        for ([_]bool{ true, false }) |read_only| try openBehind(set.main, read_only, later);
    }
}

/// An open begins while the other handle is at `point`, or (`first`) has read
/// the set and waits for the gate while the other handle runs from its start
/// to its end. `dies`: the other handle is killed at `point` instead of going
/// on.
fn openBehindOther(what: Other, point: []const u8, read_only: bool, how: enum { waits, first, dies }) !void {
    var set = try Set.init();
    defer set.deinit();
    try what.init(&set);
    const objects = try what.objects(&set);
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{set.tmp.sub_path[0..]});
    const behind = .{ set.main, read_only, !what.accepts() };
    if (how == .first) {
        var opener = try cwal_child.spawn(openBehind, behind, .{ .env = &.{ .{ "CWAL_PAUSE", "open-gate" }, .{ "CWAL_PAUSE_DIR", dir }, .{ "CWAL_LABEL", "o" } } });
        var open = true;
        defer if (open) opener.kill();
        try pausedAt(&set, &opener, "o", "open-gate");
        try runOther(what, set.main, objects);
        try goOn(&set, "o", "open-gate");
        const outcome = try endsSoon(&opener);
        open = false;
        try testing.expectEqual(.finished, outcome);
    } else {
        var other = try cwal_child.spawn(runOther, .{ what, set.main, objects }, .{ .env = &.{ .{ "CWAL_PAUSE", point }, .{ "CWAL_PAUSE_DIR", dir }, .{ "CWAL_LABEL", "h" } } });
        var other_open = true;
        defer if (other_open) other.kill();
        try pausedAt(&set, &other, "h", point);
        var opener = try cwal_child.spawn(openBehind, behind, .{});
        var open = true;
        defer if (open) opener.kill();
        try testing.io.sleep(.fromMilliseconds(200), .awake);
        if (how == .dies) {
            other_open = false;
            other.kill();
        } else {
            try goOn(&set, "h", point);
            const outcome = try endsSoon(&other);
            other_open = false;
            try testing.expectEqual(.finished, outcome);
        }
        const outcome = try endsSoon(&opener);
        open = false;
        if (how == .dies and what.accepts() and !std.mem.startsWith(u8, point, "relocate-c")) {
            // Its acceptance was not saved, so the same call is repeated.
            try testing.expectEqual(.failed, outcome);
            if (what != .accept_moved) try expectChanged(&set);
            try runOther(what, set.main, objects);
        } else try testing.expectEqual(.finished, outcome);
    }
    try expectStampsRight(&set, std.fs.path.basename(objects), !what.accepts());
}

test "#631 #791 an open that waits for a handle that settles or accepts a changed file ends as one after it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Other)) |what| for ([_]bool{ true, false }) |read_only| {
        for (what.points()) |point| {
            errdefer std.debug.print("{t} at {s}, read_only={}\n", .{ what, point, read_only });
            try openBehindOther(what, point, read_only, .waits);
        }
        // Main lists the store's old path, where no file is.
        if (what == .accept_moved) continue;
        errdefer std.debug.print("{t} beside an open that has read the set, read_only={}\n", .{ what, read_only });
        try openBehindOther(what, "", read_only, .first);
    };
}

test "#631 #791 an open that waits for a handle that dies ends as one after the death" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Other{ .settle_main, .settle_store, .accept_killed, .accept_closed, .accept_moved }) |what| for (what.points()) |point| for ([_]bool{ true, false }) |read_only| {
        errdefer std.debug.print("{t} dies at {s}, read_only={}\n", .{ what, point, read_only });
        try openBehindOther(what, point, read_only, .dies);
    };
}

test "#631 #791 mutation relocation-shares-set: an open uses a changed store before its acceptance is saved, and stops that" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Other{ .accept_killed, .accept_closed }) |what| {
        var set = try Set.init();
        defer set.deinit();
        try what.init(&set);
        var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{set.tmp.sub_path[0..]});
        var other = try cwal_child.spawn(runOther, .{ what, set.main, set.objects }, .{ .env = &.{ .{ "CWAL_PAUSE", "relocate-opened" }, .{ "CWAL_PAUSE_DIR", dir }, .{ "CWAL_LABEL", "h" }, .{ "CWAL_MUTATE", "relocation-shares-set" } } });
        var other_open = true;
        defer if (other_open) other.kill();
        try pausedAt(&set, &other, "h", "relocate-opened");
        var db = try Database.openWithOptions(set.main, .{ .read_only = true });
        defer db.deinit();
        try testing.expect(!try db.hasObject(zova.objectId("later")));
        try goOn(&set, "h", "relocate-opened");
        const outcome = try endsSoon(&other);
        other_open = false;
        try testing.expectEqual(.failed, outcome);
    }
}

const leftover_xid: zova.PreparedXid = @splat(0x55);

/// A child's body: an aborted prepare over main and the object store leaves
/// its frames as all that the store's WAL has (#555), then every handle dies.
fn leaveFramesAndDie(main: [:0]const u8, source: bool) !void {
    var db = try Database.open(main);
    defer db.deinit();
    if (source) try db.enableReplication(.{});
    try putLarge(&db, 40);
    _ = try db.checkpoint(.truncate);
    try db.beginPreparable(.{ .writes = &.{ .main, .{ .store = .{ .kind = .object, .name = "default" } } } });
    try db.exec("insert into t values (99)");
    try putLarge(&db, 41);
    _ = try db.putObject("undecided");
    _ = try db.prepareTransaction(leftover_xid);
    if ((try db.resolvePrepared(leftover_xid, .abort)).outcome != .aborted) return error.TestUnexpectedResult;
    return die();
}

/// The store's WAL has frames.
fn expectLeftovers(set: *Set) !void {
    const stat = try set.tmp.dir.statFile(testing.io, try hiddenOrPlainWal(set), .{});
    try testing.expect(stat.size > 40 * 4096);
}

/// Nothing of the prepare is there, all else is, and both files take writes.
fn expectWithoutPrepare(path: [:0]const u8) !void {
    var db = try Database.open(path);
    defer db.deinit();
    try testing.expect(!try db.hasObject(zova.objectId("undecided")));
    try testing.expect(try db.hasObject(zova.objectId("payload")));
    {
        var stmt = try db.prepare("select count(*) from t where x = 99");
        defer stmt.deinit();
        try testing.expect(try stmt.step() == .row);
        try testing.expectEqual(@as(i64, 0), stmt.columnInt64(0));
        var check = try db.prepare("pragma integrity_check");
        defer check.deinit();
        try testing.expect(try check.step() == .row);
        try testing.expectEqualStrings("ok", check.columnText(0));
    }
    _ = try db.putObject("after");
    try testing.expect(try db.hasObject(zova.objectId("after")));
}

fn relocateLeftovers(source: bool) !void {
    var set = try Set.init();
    defer set.deinit();
    try killed(leaveFramesAndDie, .{ set.main, source }, &.{});
    try expectLeftovers(&set);
    try touch(&set, "objects.zova");
    try testing.expectEqual(@as(u32, 1), try acceptObjects(&set));
    try expectWithoutPrepare(set.main);
}

test "#555 a changed store whose WAL has only the frames of an aborted prepare is accepted" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |source| {
        errdefer std.debug.print("#555 relocate, replication {}\n", .{source});
        try relocateLeftovers(source);
    }
    // A WAL that cannot be read is taken for one with commits.
    cwal.fault.fail_tag = "scan-wal";
    cwal.fault.fail_seen = 0;
    cwal.fault.fail_at = 1;
    cwal.fault.fail_sticky = true;
    defer {
        cwal.fault.fail_tag = null;
        cwal.fault.fail_at = 0;
        cwal.fault.fail_sticky = false;
    }
    try testing.expectError(error.CommitSetNeedsRepair, relocateLeftovers(false));
}

test "#555 mutation leftovers-as-commits: the store is refused for frames that are no commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    setMutation("leftovers-as-commits");
    defer setMutation("");
    try testing.expectError(error.CommitSetNeedsRepair, relocateLeftovers(false));
}

const AfterLeftovers = enum { open, read_only, checkpoint, unbind, backup, compact, enable, disable, drop_lost, moved, bound_elsewhere, salvage };

fn afterLeftovers(what: AfterLeftovers, source: bool) !void {
    var set = try Set.init();
    defer set.deinit();
    try killed(leaveFramesAndDie, .{ set.main, source }, &.{});
    try expectLeftovers(&set);
    var path = set.main;
    switch (what) {
        .open => {},
        .read_only => {
            var db = try Database.openWithOptions(set.main, .{ .read_only = true });
            defer db.deinit();
            try testing.expect(!try db.hasObject(zova.objectId("undecided")));
        },
        .moved => {
            const moved = try moveObjects(&set);
            _ = try Database.relocateStores(set.main, &.{.{ .kind = .object, .path = moved }}, .{});
        },
        .drop_lost => {
            // The other store is the lost one.
            try set.tmp.dir.deleteFile(testing.io, "stores/images.zova");
            var result = try Database.dropLostStores(a, set.main, &.{.{ .kind = .vector, .name = "images" }}, .{ .confirm_data_loss = true });
            result.deinit(a);
        },
        .salvage => {
            var db = try Database.openRefusedCwalSetForSalvageWithExtensions(set.main, zova.bundledExtensionRegistry());
            defer db.deinit();
            try testing.expect(!try db.hasObject(zova.objectId("undecided")));
            try testing.expect(try db.hasObject(zova.objectId("payload")));
        },
        .bound_elsewhere => {
            // Another database is refused: the store is this one's.
            const other = try set.path("other.zova");
            var db = try Database.create(other);
            defer db.deinit();
            if (db.bindNamedStore(.object, "taken", set.objects)) |_| return error.TestUnexpectedResult else |_| {}
        },
        else => {
            var db = try Database.open(set.main);
            defer db.deinit();
            switch (what) {
                .checkpoint => _ = try db.checkpoint(.truncate),
                .unbind => {
                    try db.unbindNamedStore(.object, "default");
                    // The slot is free only after a cut without the store.
                    if (source) _ = try export_tests.cut(&db);
                    try db.bindNamedStore(.object, "default", set.objects);
                },
                .backup, .compact => {
                    path = try set.path("copy.zova");
                    if (what == .backup) try db.backupTo(path, .{}) else try db.compactTo(path, .{});
                },
                .enable => try db.enableReplication(.{}),
                .disable => try db.disableReplication(),
                else => unreachable,
            }
        },
    }
    try expectWithoutPrepare(path);
}

test "#555 what works on a database works the same beside the frames of an aborted prepare" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(AfterLeftovers)) |what| for ([_]bool{ false, true }) |source| {
        if (what == .enable and source or what == .disable and !source) continue;
        // A replicating set is never read outside the protocol.
        if (what == .salvage and source) continue;
        afterLeftovers(what, source) catch |err| {
            std.debug.print("#555 {t}, replication {}: {t}\n", .{ what, source, err });
            return err;
        };
    };
}

/// A second database that binds two stores of the first at each step of a
/// prepare there: one that the first lists, and one that it gave up.
const Binder = struct {
    var other: *Database = undefined;
    var listed: [:0]const u8 = undefined;
    var given_up: [:0]const u8 = undefined;
    var steps: usize = 0;
    var wrong: ?anyerror = null;

    fn atStep(name: []const u8) void {
        if (!std.mem.startsWith(u8, name, "prep-") and !std.mem.startsWith(u8, name, "fence-")) return;
        // Its own bind runs the hook too.
        cwal.test_delay.point_hook = null;
        defer cwal.test_delay.point_hook = atStep;
        bind() catch |err| {
            std.debug.print("#555 bind at {s}: {t}\n", .{ name, err });
            if (wrong == null) wrong = err;
        };
        steps += 1;
    }

    fn bind() !void {
        if (other.bindNamedStore(.object, "listed", listed)) |_| return error.ListedStoreBound else |err| {
            if (err != error.MemberOwned) return err;
        }
        try other.bindNamedStore(.object, "given_up", given_up);
        try other.unbindNamedStore(.object, "given_up");
    }
};

test "#555 a bind's look into a database that prepares finds which stores it lists" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    Binder.listed = set.objects;
    Binder.given_up = try set.path("given-up.zova");
    try zova.createObjectStore(Binder.given_up);
    var db = try Database.open(set.main);
    defer db.deinit();
    try db.bindNamedStore(.object, "given_up", Binder.given_up);
    try db.unbindNamedStore(.object, "given_up");
    var other = try Database.create(try set.path("other.zova"));
    defer other.deinit();
    Binder.other = &other;
    Binder.steps = 0;
    Binder.wrong = null;
    _ = try db.checkpoint(.truncate);
    try db.beginPreparable(.{ .writes = &.{ .main, .{ .store = .{ .kind = .object, .name = "default" } } } });
    try db.exec("insert into t values (99)");
    _ = try db.putObject("undecided");
    {
        cwal.test_delay.point_hook = Binder.atStep;
        defer cwal.test_delay.point_hook = null;
        _ = try db.prepareTransaction(leftover_xid);
    }
    if (Binder.wrong) |err| return err;
    try testing.expect(Binder.steps >= 4);
    try testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(leftover_xid, .commit)).outcome);
    try testing.expect(try db.hasObject(zova.objectId("undecided")));
}
