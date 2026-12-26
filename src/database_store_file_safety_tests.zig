//! Store files that something other than Zova copied or replaced
//! (notes/cwal-store-file-safety.md): a file copy of main meets the
//! original's stores (#632). Runs in the membership suite, whose build has
//! the CWAL test hooks.

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
const support = @import("zova_test_support.zig");
const Set = @import("database_moved_store_tests.zig").Set;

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
    var set = try Set.init(.cwal);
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
    var set = try Set.init(.cwal);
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
    var set = try Set.init(.cwal);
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
    var set = try Set.init(.cwal);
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
        var set = try Set.init(.cwal);
        defer set.deinit();
        try set.rename("main.zova", "renamed.zova");
        const renamed = try set.path("renamed.zova");
        try commitAll(renamed);
        try expectRows(renamed, 2);
    }
    { // Moved to another file system: a new file, and the old one is gone.
        var set = try Set.init(.cwal);
        defer set.deinit();
        try copy(&set, "main.zova", "moved.zova");
        try delete(&set, "main.zova");
        const moved = try set.path("moved.zova");
        try commitAll(moved);
        try expectRows(moved, 2);
    }
    { // Replaced in place, as by a restore.
        var set = try Set.init(.cwal);
        defer set.deinit();
        try copy(&set, "main.zova", "restored.zova");
        try delete(&set, "main.zova");
        try set.rename("restored.zova", "main.zova");
        try commitAll(set.main);
        try expectRows(set.main, 2);
    }
    { // Through a link to its directory.
        var set = try Set.init(.cwal);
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
        var set = try Set.init(.cwal);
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
        var set = try Set.init(.cwal);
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
        var set = try Set.init(.cwal);
        defer set.deinit();
        try commitAll(try boundTwice(&set));
    }
}

test "#632 mutation shared-any-binding: a row of an earlier binding takes the store away" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init(.cwal);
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
    var set = try Set.init(.cwal);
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
        var set = try Set.init(.cwal);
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
        var set = try Set.init(.cwal);
        defer set.deinit();
        try copy(&set, "main.zova", "copy.zova");
        try expectShared(&set, try set.path("copy.zova"), set.main);
        try delete(&set, "main.zova");
        try commitAll(try set.path("copy.zova"));
        try expectRows(try set.path("copy.zova"), 2);
    }
    { // The other main cannot be read as a database.
        var set = try Set.init(.cwal);
        defer set.deinit();
        try copy(&set, "main.zova", "copy.zova");
        try set.tmp.dir.writeFile(testing.io, .{ .sub_path = "main.zova", .data = "not a database" });
        try expectRows(try set.path("copy.zova"), 1);
    }
}

test "#632 one shared store of 30 refuses the copy" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init(.cwal);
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
        var set = try Set.init(.cwal);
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
