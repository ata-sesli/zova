//! What a call that takes a file by path does to one that is not what it
//! expects, or that it only reads (#805): it changes no byte of it. Plain
//! SQLite does not know Zova's commits across files, and a connection of it
//! copies the WAL into the file when it closes. After a writer died inside
//! such a commit, main would keep its part of it, and no open of the set
//! would succeed again. Runs in the membership suite.

const std = @import("std");
const zova = @import("zova.zig");
const c_api = @import("c_api.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
const sqlite = @import("sqlite.zig");
const test_child = @import("test_child.zig");
const support = @import("zova_test_support.zig");
const Files = @import("database_emptied_file_tests.zig").Files;
const Set = @import("database_moved_store_tests.zig").Set;
const standby_tests = @import("replication_standby_tests.zig");
const membership = @import("database_cwal_membership_tests.zig");

const Database = zova.Database;
const testing = std.testing;
const a = testing.allocator;

/// Child: die at the `at`-th file change of a commit to main and both stores.
fn dieInCommit(main: [:0]const u8, at: u64) !void {
    var db = try Database.open(main);
    defer db.deinit();
    const images = try (try db.storeView(.vector, "images")).vectors();
    try db.begin();
    try db.exec("insert into t values (2)");
    _ = try db.putObject("second");
    try images.createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
    var buffer: [24]u8 = undefined;
    cwal_child.setHooks(&.{.{ "CWAL_CRASH_AT", try std.fmt.bufPrintSentinel(&buffer, "{d}", .{at}, 0) }});
    try db.commit();
}

/// The set opens and holds the whole commit of `dieInCommit` or nothing of it.
fn expectWhole(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    var stmt = try db.sqlite_db.prepare("select count(*) from t");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    const committed = stmt.columnInt64(0) == 2;
    const images = try (try db.storeView(.vector, "images")).vectors();
    try testing.expectEqual(committed, try images.hasVectorCollection("w"));
    try testing.expectEqual(committed, try db.hasObject(zova.objectId("second")));
}

const Case = struct { set: *Set, other: [:0]const u8, out: [:0]const u8 };

fn bindTo(case: *const Case, comptime kind: zova.StoreKind, path: [:0]const u8) !void {
    var db = try Database.open(case.other);
    defer db.deinit();
    try db.bindNamedStore(kind, "taken", path);
}

const Call = struct {
    name: []const u8,
    want: anyerror,
    /// The path that the message names.
    file: enum { main, objects, images, none } = .none,
    run: *const fn (case: *const Case) anyerror!void,
};

const calls = [_]Call{
    .{ .name = "convert main", .want = error.ZovaNameConflict, .file = .main, .run = struct {
        fn run(case: *const Case) !void {
            try zova.convertSqliteToZova(case.set.main, case.out);
        }
    }.run },
    .{ .name = "convert the object store", .want = error.ZovaNameConflict, .file = .objects, .run = struct {
        fn run(case: *const Case) !void {
            try zova.convertSqliteToZova(case.set.objects, case.out);
        }
    }.run },
    .{ .name = "convert the vector store", .want = error.ZovaNameConflict, .file = .images, .run = struct {
        fn run(case: *const Case) !void {
            try zova.convertSqliteToZova(case.set.images, case.out);
        }
    }.run },
    .{ .name = "bind main elsewhere as an object store", .want = error.NotZovaDatabase, .file = .main, .run = struct {
        fn run(case: *const Case) !void {
            try bindTo(case, .object, case.set.main);
        }
    }.run },
    .{ .name = "bind main elsewhere as a graph store", .want = error.NotZovaDatabase, .file = .main, .run = struct {
        fn run(case: *const Case) !void {
            try bindTo(case, .graph, case.set.main);
        }
    }.run },
    .{ .name = "split objects into main of another set", .want = error.DestinationExists, .run = struct {
        fn run(case: *const Case) !void {
            var db = try Database.open(case.other);
            defer db.deinit();
            _ = try db.splitNamedStore(.object, "taken", case.set.main);
        }
    }.run },
    .{ .name = "bind a listed store elsewhere", .want = error.MemberOwned, .file = .objects, .run = struct {
        fn run(case: *const Case) !void {
            try bindTo(case, .object, case.set.objects);
        }
    }.run },
    .{ .name = "bind a listed store elsewhere as another kind", .want = error.MemberOwned, .file = .images, .run = struct {
        fn run(case: *const Case) !void {
            try bindTo(case, .graph, case.set.images);
        }
    }.run },
};

/// Every call of `calls` on a set whose files are in the state `died`.
fn expectUntouched(case: *const Case, died: *const Files) !void {
    for (&calls) |*call| {
        errdefer std.debug.print("#805 {s}\n", .{call.name});
        try testing.expectError(call.want, call.run(case));
        const detail = zova.takeErrorDetail(@errorCast(call.want)) orelse "";
        errdefer std.debug.print("detail: {s}\n", .{detail});
        if (call.file != .none) try testing.expect(support.testingDetailHas(detail, switch (call.file) {
            .main => case.set.main,
            .objects => case.set.objects,
            .images => case.set.images,
            .none => unreachable,
        }));
        var after = try Files.read(case.set.tmp.dir);
        defer after.deinit();
        // The healthy database was open.
        var before: Files = .{ .arena = .init(a) };
        defer before.deinit();
        for (died.names.keys(), died.names.values()) |name, bytes| {
            try before.names.put(before.arena.allocator(), name, if (std.mem.startsWith(u8, name, "other.zova")) after.names.get(name).? else bytes);
        }
        try before.expectSame(&after);
        try expectWhole(case.set.main);
        try died.restore(case.set.tmp.dir);
    }
}

/// Null: `mutation` makes no difference at any kill point.
fn sweepCommit(replicated: bool, only: ?*const Call, mutation: [:0]const u8) !?anyerror {
    var set = try Set.init();
    defer set.deinit();
    const case: Case = .{ .set = &set, .other = try set.path("other.zova"), .out = try set.path("out.zova") };
    {
        var db = try Database.create(case.other);
        defer db.deinit();
    }
    if (replicated) {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.enableReplication(.{});
    }
    var closed = try Files.read(set.tmp.dir);
    defer closed.deinit();
    // Files that are put back get a later time than the close recorded.
    try support.testingNextFileTime();
    if (only == null and !replicated) try expectUntouched(&case, &closed);
    var at: u64 = 1;
    while (at < 400) : (at += 1) {
        var child = try cwal_child.spawn(dieInCommit, .{ set.main, at }, .{});
        const ended = try cwal_child.outcome(&child);
        try testing.expect(ended != .failed);
        var died = try Files.read(set.tmp.dir);
        defer died.deinit();
        // Or than the open of the child that died.
        try support.testingNextFileTime();
        errdefer std.debug.print("#805 killed at file change {d}, replicated: {}\n", .{ at, replicated });
        if (only) |call| {
            membership.setMutation(mutation);
            defer membership.setMutation("");
            _ = call.run(&case) catch {};
            membership.setMutation("");
            if (expectWhole(set.main)) |_| {} else |err| return @as(?anyerror, err);
        } else if (replicated) {
            for ([_][:0]const u8{ set.main, set.objects, set.images }) |path| {
                try testing.expectError(error.ZovaNameConflict, zova.convertSqliteToZova(path, case.out));
                var after = try Files.read(set.tmp.dir);
                defer after.deinit();
                try died.expectSame(&after);
            }
            try expectWhole(set.main);
        } else try expectUntouched(&case, &died);
        try closed.restore(set.tmp.dir);
        if (ended == .finished) break;
    } else return error.CommitNeverFinished;
    std.debug.print("#805 {d} kill points, replicated: {}\n", .{ at, replicated });
    return null;
}

test "#805 convert and bind change nothing in another set's files, whose commit died" {
    if (!cwal_set.available) return error.SkipZigTest;
    _ = try sweepCommit(false, null, "");
}

test "#805 convert changes nothing in a replicating set, whose commit died" {
    if (!cwal_set.available) return error.SkipZigTest;
    _ = try sweepCommit(true, null, "");
}

test "#805 mutations: convert and bind that open main with plain SQLite break the set" {
    if (!cwal_set.available or !@import("cwal/cwal.zig").hooks) return error.SkipZigTest;
    // Each check alone is enough for main, so both are off.
    for ([_]struct { *const Call, [:0]const u8 }{
        .{ &calls[0], "convert-opens-zova-file,convert-checkpoints-source" },
        .{ &calls[3], "bind-opens-main,bind-checkpoints-other-file" },
    }) |pair| {
        const err = try sweepCommit(false, pair[0], pair[1]) orelse return error.MutationNotCaught;
        try testing.expectEqual(error.CommitSetNeedsRepair, err);
    }
}

test "#805 convert refuses every kind of Zova file and leaves it alone" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const out = try set.path("out.zova");
    // Older formats and sets without CWAL, main and stores.
    const fixtures = try std.Io.Dir.cwd().openDir(testing.io, "tests/fixtures", .{ .iterate = true });
    defer fixtures.close(testing.io);
    var each = fixtures.iterate();
    var count: usize = 0;
    while (try each.next(testing.io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".zova") or
            !(std.mem.startsWith(u8, entry.name, "bound-") or std.mem.startsWith(u8, entry.name, "alpha1-"))) continue;
        count += 1;
        try fixtures.copyFile(entry.name, set.tmp.dir, entry.name, testing.io, .{});
        errdefer std.debug.print("#805 {s}\n", .{entry.name});
        const path = try set.path(entry.name);
        // The journal of a commit that a crash left: only an open of the
        // file's own version may roll it back.
        for ([_]bool{ false, true }) |journal| {
            const name = try std.fmt.allocPrint(a, "{s}-journal", .{entry.name});
            defer a.free(name);
            if (journal) try set.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "a journal" });
            defer if (journal) set.tmp.dir.deleteFile(testing.io, name) catch {};
            var before = try Files.read(set.tmp.dir);
            defer before.deinit();
            try testing.expectError(error.ZovaNameConflict, zova.convertSqliteToZova(path, out));
            var after = try Files.read(set.tmp.dir);
            defer after.deinit();
            try before.expectSame(&after);
        }
        try set.tmp.dir.deleteFile(testing.io, entry.name);
    }
    try testing.expect(count > 30);

    // A set that this process has open and writes on.
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.exec("insert into t values (3)");
        for ([_][:0]const u8{ set.main, set.objects }) |path| {
            try testing.expectError(error.ZovaNameConflict, zova.convertSqliteToZova(path, out));
        }
        try db.exec("insert into t values (4)");
    }
    var fixture: standby_tests.ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    var before = try Files.read(fixture.tmp.dir);
    defer before.deinit();
    for ([_][:0]const u8{ fixture.main, fixture.source.main }) |path| {
        try testing.expectError(error.ZovaNameConflict, zova.convertSqliteToZova(path, out));
    }
    var after = try Files.read(fixture.tmp.dir);
    defer after.deinit();
    try before.expectSame(&after);
}

const Source = enum { wal, wal_unfinished, wal_closed, wal_empty, delete, journal };

/// Child: leave the plain SQLite database at `path` as `how` says. Row 1 to
/// 200 are committed.
fn leaveSource(path: [:0]const u8, how: Source) !void {
    var db = try sqlite.Database.open(path);
    try db.exec(if (how == .delete or how == .journal) "pragma journal_mode=delete" else "pragma journal_mode=wal");
    try db.exec("create table app(id integer primary key, body)");
    const fill = "with recursive n(i) as (select 1 union all select i + 1 from n where i < 200) insert into app select i, 'row ' || i || hex(zeroblob(400)) from n";
    if (how == .wal_empty) {
        try db.exec(fill);
        try db.exec("pragma wal_checkpoint(truncate)");
    } else try db.exec(fill);
    if (how == .wal_closed or how == .delete) return db.deinit();
    if (how == .wal_unfinished or how == .journal) {
        // More pages than the cache holds, so some are written already.
        try db.exec("pragma cache_size=2");
        try db.exec("begin");
        try db.exec("update app set body = 'lost ' || body");
    }
    test_child.exit(0);
}

test "#805 convert copies a plain SQLite source and changes no byte of it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Source)) |how| {
        errdefer std.debug.print("#805 {s}\n", .{@tagName(how)});
        var set = try Set.init();
        defer set.deinit();
        const source = try set.path("app.sqlite");
        const out = try set.path("out.zova");
        var child = try cwal_child.spawn(leaveSource, .{ source, how }, .{});
        try testing.expect(try cwal_child.outcome(&child) == .finished);
        var before = try Files.read(set.tmp.dir);
        defer before.deinit();
        const wal = before.names.get("app.sqlite-wal");
        switch (how) {
            .wal, .wal_unfinished => try testing.expect(wal.?.len > 32),
            .wal_empty => try testing.expectEqual(@as(usize, 0), wal.?.len),
            .wal_closed, .delete => try testing.expect(wal == null),
            .journal => try testing.expect(before.names.get("app.sqlite-journal").?.len > 512),
        }
        try zova.convertSqliteToZova(source, out);
        var after = try Files.read(set.tmp.dir);
        defer after.deinit();
        const bytes = after.names.get("app.sqlite").?;
        if (how == .journal) {
            // SQLite rolled the unfinished transaction back.
            try testing.expect(!std.mem.eql(u8, before.names.get("app.sqlite").?, bytes));
            try testing.expect(after.names.get("app.sqlite-journal") == null);
        } else try testing.expectEqualSlices(u8, before.names.get("app.sqlite").?, bytes);
        switch (how) {
            .wal, .wal_unfinished => try testing.expectEqualSlices(u8, wal.?, after.names.get("app.sqlite-wal").?),
            // Nothing is left that was not there.
            else => for ([_][]const u8{ "app.sqlite-wal", "app.sqlite-shm" }) |name| try testing.expect(after.names.get(name) == null),
        }
        for ([_][:0]const u8{ source, out }) |path| {
            var db = try zova.openSqliteReadOnly(path);
            defer db.deinit();
            var stmt = try db.prepare("select count(*), sum(body like 'row %') from app");
            defer stmt.deinit();
            try testing.expect(try stmt.step() == .row);
            try testing.expectEqual(@as(i64, 200), stmt.columnInt64(0));
            try testing.expectEqual(@as(i64, 200), stmt.columnInt64(1));
        }
    }
}

test "#805 the C API's convert refuses a set whose commit died and changes nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const out = try set.path("out.zova");
    // In the middle of the commit: after some of the files, not all.
    var child = try cwal_child.spawn(dieInCommit, .{ set.main, 20 }, .{});
    try testing.expect(try cwal_child.outcome(&child) == .killed);
    var before = try Files.read(set.tmp.dir);
    defer before.deinit();
    var message: c_api.zova_message = .{ .data = null, .len = 0 };
    const status = c_api.zova_convert_sqlite_to_zova(&.{ .source_path = set.main.ptr, .dest_path = out.ptr, .out_error_message = &message });
    defer c_api.zova_message_free(&message);
    try testing.expectEqual(.ZOVA_NAME_CONFLICT, status);
    try testing.expect(support.testingDetailHas(message.data.?[0..message.len], set.main));
    var after = try Files.read(set.tmp.dir);
    defer after.deinit();
    try before.expectSame(&after);
    try expectWhole(set.main);
}
