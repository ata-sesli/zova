//! Store files that something other than Zova copied or replaced
//! (notes/cwal-store-file-safety.md): a file copy of main meets the
//! original's stores (#632), and a store was replaced while the set was closed
//! (#631). Runs in the membership suite, whose build has the CWAL test hooks.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
const support = @import("zova_test_support.zig");
const Set = @import("database_moved_store_tests.zig").Set;
const replication = @import("replication.zig");
const standby_tests = if (cwal_set.available) @import("replication_standby_tests.zig") else struct {};
const relocate_tests = @import("database_relocate_tests.zig");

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
    try testing.expectError(error.ChangedStoreOpened, failedAcceptance("changed-stamp-lost"));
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

fn copyWithTime(set: *Set, from: []const u8, to: []const u8) !void {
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

/// A store was touched, and main's file cannot be asked at the next open.
fn touchedWithMainUnread(mutations: []const u8) !void {
    var set = try Set.init();
    defer set.deinit();
    try touch(&set, "objects.zova");
    setMutation(mutations);
    defer setMutation("");
    try commitAll(set.main);
}

test "#631 a store that changed is not refused if main's file cannot be asked" {
    if (!cwal_set.available) return error.SkipZigTest;
    try touchedWithMainUnread("main-stamp-unread");
    try testing.expectError(error.CommitSetNeedsRepair, touchedWithMainUnread("main-stamp-unread,changed-main-unread"));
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
/// no stamp, and then nothing is said about another store's file, which was
/// touched.
fn touchedWithoutStamp() !void {
    var set = try Set.init();
    defer set.deinit();
    _ = try relocate_tests.moveWithKeptWal(&set, .prepared_store, true);
    try set.rename("images.zova", "stores/images.zova");
    try set.rename("images.zova-wal", "stores/images.zova-wal");
    try touch(&set, "objects.zova");
    try testing.expect(try hasObject(&set, "payload"));
}

test "#631 a close that left a store no stamp proves nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    try touchedWithoutStamp();
    setMutation("changed-no-stamp");
    defer setMutation("");
    try testing.expectError(error.CommitSetNeedsRepair, touchedWithoutStamp());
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
/// interrupted then.
fn movedAndTouched() !bool {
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
    try touch(&set, "moved/objects.zova");
    _ = try Database.relocateStores(set.main, &.{
        .{ .kind = .object, .path = try set.path("moved/objects.zova") },
        .{ .kind = .vector, .name = "images", .path = try set.path("moved/stores/images.zova") },
    }, .{});
    return historyInvalidated(&set);
}

test "#631 a store that was changed after a source's directory was moved interrupts the history" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expect(try movedAndTouched());
}

test "#631 mutation changed-after-move: the history of a moved source goes on over a changed store" {
    if (!cwal_set.available) return error.SkipZigTest;
    setMutation("changed-after-move");
    defer setMutation("");
    try testing.expect(!try movedAndTouched());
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
    // The first event comes after the new record and before recovery.
    for (0..24) |seed| try testing.expect(try elsewhereEnds("", 1, seed));
    for (0..24) |seed| {
        _ = elsewhereEnds("forgotten-unsynced", 1, seed) catch |err| {
            try testing.expectEqual(error.CommitSetNeedsRepair, err);
            return;
        };
    }
    return error.MutationNotCaught;
}

/// End the first open after `underAnotherName` at the `nth` time it is at
/// `point`, by a kill or a power loss. False if it finished first. `one`:
/// the set has no other store than the object store.
fn elsewhereEndsAt(mutation: []const u8, point: []const u8, nth: usize, power_loss: bool, one: bool) !bool {
    var buffer: [40]u8 = undefined;
    const env = [_][2][]const u8{
        .{ "CWAL_MUTATE", mutation },
        .{ "CWAL_KILL", try std.fmt.bufPrint(&buffer, "{s}:{d}", .{ point, nth }) },
        .{ "CWAL_POWERLOSS", "1" },
        .{ "CWAL_SEED", "3" },
    };
    var set = try Set.init();
    defer set.deinit();
    if (one) {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.unbindNamedStore(.vector, "images");
    }
    try underAnotherName(&set);
    var child = try cwal_child.spawn(commitObjectAt, .{ set.main, "back" }, .{ .env = env[0..if (power_loss) 4 else 2] });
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
    for ([_]bool{ false, true }) |power_loss| for ([_]bool{ false, true }) |one| {
        // The stamps are made void once, before the first store's record.
        // Main records itself too.
        for ([_][]const u8{ "claim-forgotten", "claim-recorded" }, [_]usize{ 1, if (one) 2 else 3 }) |point, times| {
            for (1..times + 1) |nth| {
                errdefer std.debug.print("#631 ended at {s}:{d}, power loss {}, one store {}\n", .{ point, nth, power_loss, one });
                try testing.expect(try elsewhereEndsAt("", point, nth, power_loss, one));
            }
        }
    };
}

test "#631 mutation forgotten-late: the store's record is there before the stamps are void" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |power_loss| {
        try testing.expectError(error.CommitSetNeedsRepair, elsewhereEndsAt("forgotten-late", "claim-recorded", 2, power_loss, true));
    }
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
        const first = std.mem.startsWith(u8, held, "stores");
        const path = try recordedPath(&set, "objects.zova-cwal-own", &buf);
        try testing.expectEqualStrings(if (first) "main.zova" else "away.zova", std.fs.path.basename(path));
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
    for ([_][:0]const u8{ relative, try set.path("link.zova"), try set.path("MAIN.ZOVA") }) |spelling| {
        // Not every system has the last two names.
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
