//! A bound store whose file is there but damaged (#938): the refused open
//! names the store, its file and what is wrong with it, whichever error it
//! returns.

const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const filesystem = @import("database/filesystem.zig");
const Set = @import("database_moved_store_tests.zig").Set;
const testingNamesPath = @import("zova_test_support.zig").testingNamesPath;

const standby_tests = if (cwal_set.available) @import("replication_standby_tests.zig") else struct {};

const Database = zova.Database;
const testing = std.testing;
const a = testing.allocator;

const Damage = enum {
    no_permission,
    empty,
    cut_in_header,
    cut_later,
    first_page_zeroed,
    text,
    directory,
    other_store,
    main_in_its_place,
    wal_no_permission,

    /// The error an open gives, the same as before it named the file.
    fn code(self: Damage) zova.Error {
        return switch (self) {
            .no_permission, .directory => error.CantOpen,
            .empty, .other_store => error.CommitSetNeedsRepair,
            .cut_in_header, .cut_later, .wal_no_permission => error.SqliteError,
            .first_page_zeroed, .text => error.BoundStoreInvalid,
            .main_in_its_place => error.MemberOwned,
        };
    }

    fn reason(self: Damage) []const u8 {
        return switch (self) {
            .no_permission => "cannot be read",
            .empty => "is empty",
            .cut_in_header, .cut_later => "is cut off",
            .first_page_zeroed, .text => "does not begin as a database file",
            .directory => "is a directory",
            .other_store => "is another store's file",
            .main_in_its_place => "is no store's file",
            .wal_no_permission => "-wal beside it cannot be read",
        };
    }

    fn needsPermissions(self: Damage) bool {
        return self == .no_permission or self == .wal_no_permission;
    }

    fn apply(self: Damage, set: *Set, name: []const u8) !void {
        const dir = set.tmp.dir;
        switch (self) {
            .no_permission => try dir.setFilePermissions(testing.io, name, @fromBackingInt(@intCast(0)), .{}),
            .empty => try dir.writeFile(testing.io, .{ .sub_path = name, .data = "" }),
            .cut_in_header, .cut_later => {
                const bytes = try dir.readFileAlloc(testing.io, name, a, .limited(1 << 24));
                defer a.free(bytes);
                try dir.writeFile(testing.io, .{ .sub_path = name, .data = bytes[0..if (self == .cut_later) 5000 else 50] });
            },
            .first_page_zeroed => {
                const bytes = try dir.readFileAlloc(testing.io, name, a, .limited(1 << 24));
                defer a.free(bytes);
                @memset(bytes[0..4096], 0);
                try dir.writeFile(testing.io, .{ .sub_path = name, .data = bytes });
            },
            .text => try dir.writeFile(testing.io, .{ .sub_path = name, .data = "not a database, but longer than the header of one: " ++ "not a database, but longer than the header of one." }),
            .directory => {
                try dir.deleteFile(testing.io, name);
                try dir.createDir(testing.io, name, .default_dir);
            },
            .other_store => {
                try dir.deleteFile(testing.io, name);
                const path = try set.path(name);
                if (std.mem.eql(u8, name, "objects.zova")) try zova.createObjectStore(path) else try zova.createVectorStore(path);
            },
            .main_in_its_place => {
                try dir.deleteFile(testing.io, name);
                var db = try Database.create(try set.path(name));
                db.deinit();
            },
            .wal_no_permission => {
                const wal = try std.fmt.allocPrint(a, "{s}-wal", .{name});
                defer a.free(wal);
                try dir.writeFile(testing.io, .{ .sub_path = wal, .data = "" });
                try dir.setFilePermissions(testing.io, wal, @fromBackingInt(@intCast(0)), .{});
            },
        }
    }
};

const How = enum {
    read_write,
    read_only,
    salvage,

    fn open(self: How, path: [:0]const u8) zova.Error!Database {
        return switch (self) {
            .read_write => Database.open(path),
            .read_only => Database.openWithOptions(path, .{ .read_only = true }),
            .salvage => Database.openRefusedCwalSetForSalvageWithExtensions(path, zova.ExtensionRegistry.empty()),
        };
    }
};

fn expectPart(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) != null) return;
    std.debug.print("no \"{s}\" in: {s}\n", .{ part, text });
    return error.TestUnexpectedResult;
}

const stores = [_]struct { name: []const u8, label: []const u8 }{
    .{ .name = "objects.zova", .label = "object_store \"default\"" },
    .{ .name = "stores/images.zova", .label = "vector_store \"images\"" },
};

/// `crashed`: the next open reads the markers, as after a crash. After a clean
/// close it first sees that the file was changed, and names it for that.
fn expectNamed(damage: Damage, name: []const u8, label: []const u8, how: How, crashed: bool) !void {
    var set = try Set.init();
    defer set.deinit();
    if (crashed) try set.copyMain();
    try damage.apply(&set, name);
    if (how.open(set.main)) |opened| {
        var db = opened;
        db.deinit();
        std.debug.print("opened\n", .{});
        return error.TestUnexpectedResult;
    } else |err| {
        const detail = zova.takeErrorDetail(err) orelse "";
        errdefer std.debug.print("{t}: {s}\n", .{ err, detail });
        if (crashed and how != .salvage) try testing.expectEqual(damage.code(), err);
        try testing.expect(testingNamesPath(detail, try set.path(name)));
        if (crashed or how == .salvage) {
            try expectPart(detail, "zova salvage");
            // A store that carries another database's claim is refused for that.
            if (err != error.MemberOwned) for ([_][]const u8{ label, damage.reason() }) |part| try expectPart(detail, part);
        }
    }
    // The advice of the detail: without the file, salvage reads the rest.
    for ([_][]const u8{ "", "-wal", "-shm", "-cwal-own" }) |suffix| {
        const from = try std.fmt.allocPrint(a, "{s}{s}", .{ name, suffix });
        defer a.free(from);
        const to = try std.fmt.allocPrint(a, "away{s}", .{suffix});
        defer a.free(to);
        set.rename(from, to) catch |err| if (err != error.FileNotFound) return err;
    }
    var db = try How.salvage.open(set.main);
    defer db.deinit();
    var left = try db.listStores(a);
    defer left.deinit(a);
    try testing.expectEqual(@as(usize, 1), left.items.len);
}

test "a refused open names the damaged store, its file and the damage" {
    if (!cwal_set.available) return error.SkipZigTest;
    var failed: usize = 0;
    for (std.enums.values(Damage)) |damage| {
        if (damage.needsPermissions() and (builtin.os.tag == .windows or std.c.geteuid() == 0)) continue;
        for (stores) |store| for (std.enums.values(How)) |how| for ([_]bool{ true, false }) |crashed| {
            expectNamed(damage, store.name, store.label, how, crashed) catch |err| {
                std.debug.print("{t} {s} {t} crashed={}: {t}\n\n", .{ damage, store.name, how, crashed, err });
                failed += 1;
            };
        };
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

fn expectDetail(err: anyerror, parts: []const []const u8, absent: []const u8) !void {
    const detail = zova.takeErrorDetail(err) orelse "";
    errdefer std.debug.print("{t}: {s}\n", .{ err, detail });
    for (parts) |part| try expectPart(detail, part);
    try testing.expect(std.mem.indexOf(u8, detail, absent) == null);
}

test "a replicated set names the damaged store without the advice to salvage, which does not read it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Damage{ .cut_in_header, .cut_later, .first_page_zeroed, .directory }) |damage| {
        var set = try Set.init();
        defer set.deinit();
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.enableReplication(.{});
        }
        try set.copyMain();
        try damage.apply(&set, "stores/images.zova");
        if (Database.open(set.main)) |opened| {
            var db = opened;
            db.deinit();
            return error.TestUnexpectedResult;
        } else |err| try expectDetail(err, &.{ "vector_store \"images\"", "images.zova", if (damage == .cut_later) "is " else damage.reason(), "zova drop-lost-stores" }, "zova salvage");
    }
}

test "a standby names its own copy of a damaged store" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: standby_tests.ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    var copies = (try cwal_set.standbyCopies(fixture.main)).?;
    defer copies.deinit();
    const path = copies.pathOf(1).?;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(1 << 24));
    defer a.free(bytes);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = bytes[0..50] });
    if (Database.openWithOptions(fixture.main, .{ .read_only = true })) |opened| {
        var db = opened;
        db.deinit();
        return error.TestUnexpectedResult;
    } else |err| try expectDetail(err, &.{ "\"one\"", path, "is cut off", "make this standby again" }, "zova salvage");
}

test "a call that moves or drops stores names the damaged one" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Damage{ .cut_later, .first_page_zeroed, .text }) |damage| {
        // The moved file itself.
        var set = try Set.init();
        defer set.deinit();
        try set.copyMain();
        try damage.apply(&set, "stores/images.zova");
        try set.rename("stores/images.zova", "moved.zova");
        const moved = try set.path("moved.zova");
        if (Database.relocateStores(set.main, &.{.{ .kind = .vector, .name = "images", .path = moved }}, .{})) |_| return error.TestUnexpectedResult else |err| try expectDetail(err, &.{ "vector_store \"images\"", "moved.zova", damage.reason() }, "journal mode");
        // Another store than the lost one.
        try set.rename("moved.zova", "stores/images.zova");
        try set.rename("objects.zova", "lost.zova");
        if (Database.dropLostStores(a, set.main, &.{.{ .kind = .object }}, .{ .confirm_data_loss = true })) |result| {
            var dropped = result;
            dropped.deinit(a);
            return error.TestUnexpectedResult;
        } else |err| try expectDetail(err, &.{ "vector_store \"images\"", "images.zova", damage.reason() }, "journal mode");
    }
}

fn setMutation(name: []const u8) void {
    @import("cwal/cwal.zig").fault.mutate = name;
}

test "mutations: without the look at each store, and with a journal mode for a file that has none, the tests above fail" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "damaged-store-unnamed", "zeroed-out-of-wal" }) |mutation| {
        var set = try Set.init();
        defer set.deinit();
        try set.copyMain();
        try Damage.first_page_zeroed.apply(&set, "objects.zova");
        setMutation(mutation);
        defer setMutation("");
        try testing.expectError(error.BoundStoreInvalid, Database.open(set.main));
        const detail = zova.takeErrorDetail(error.BoundStoreInvalid) orelse "";
        try testing.expect(std.mem.indexOf(u8, detail, stores[0].label) == null);
    }
}

test "an error that no store causes names none" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const bytes = try set.tmp.dir.readFileAlloc(testing.io, "main.zova", a, .limited(1 << 24));
    defer a.free(bytes);
    try set.tmp.dir.writeFile(testing.io, .{ .sub_path = "main.zova", .data = bytes[0..5000] });
    for (std.enums.values(How)) |how| {
        if (how.open(set.main)) |opened| {
            var db = opened;
            db.deinit();
            return error.TestUnexpectedResult;
        } else |err| {
            const detail = zova.takeErrorDetail(err) orelse "";
            try testing.expect(std.mem.indexOf(u8, detail, "_store") == null);
        }
    }
}
