//! A bound store whose file is not at its recorded path (#629,
//! notes/cwal-moved-store-file.md): the refused open names the store.

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const filesystem = @import("database/filesystem.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const CommitProtocol = @import("database/types.zig").CommitProtocol;
const Database = zova.Database;
const testing = std.testing;

/// A set in its own directory: main, an object store `default` in the same
/// directory, and a vector store `images` in `stores/`.
pub const Set = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    main: [:0]const u8,
    objects: [:0]const u8,
    images: [:0]const u8,

    pub fn init(protocol: CommitProtocol) !Set {
        var set: Set = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator), .main = undefined, .objects = undefined, .images = undefined };
        errdefer set.deinit();
        set.main = try set.path("main.zova");
        set.objects = try set.path("objects.zova");
        set.images = try set.path("stores/images.zova");
        try set.tmp.dir.createDir(testing.io, "stores", .default_dir);
        try zova.createObjectStore(set.objects);
        try zova.createVectorStore(set.images);
        var db = try Database.createWithOptions(set.main, .{ .commit_protocol = protocol });
        defer db.deinit();
        try db.exec("create table t(x)");
        try db.bindNamedStore(.object, "default", set.objects);
        try db.bindNamedStore(.vector, "images", set.images);
        // One commit that writes main and both stores.
        const images = try (try db.storeView(.vector, "images")).vectors();
        try db.begin();
        errdefer db.rollback() catch {};
        try db.exec("insert into t values (1)");
        _ = try db.putObject("payload");
        try images.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        try db.commit();
        return set;
    }

    pub fn deinit(set: *Set) void {
        set.arena.deinit();
        set.tmp.cleanup();
    }

    pub fn path(set: *Set, name: []const u8) ![:0]const u8 {
        const buffer = try set.arena.allocator().alloc(u8, std.fs.max_path_bytes);
        return testingDbPath(buffer, set.tmp.sub_path[0..], name);
    }

    pub fn rename(set: *Set, from: []const u8, to: []const u8) !void {
        try set.tmp.dir.rename(from, set.tmp.dir, to, testing.io);
    }

    /// Replace main with a copy of itself, a new file: its stamp no longer
    /// matches the last clean close, so the next open reads the markers, as
    /// after a crash.
    fn copyMain(set: *Set) !void {
        try set.tmp.dir.copyFile("main.zova", set.tmp.dir, "copy", testing.io, .{});
        try set.tmp.dir.deleteFile(testing.io, "main.zova");
        try set.rename("copy", "main.zova");
    }

    /// Both opens fail with `err`, whose detail names `store` and `file`.
    pub fn expectMissing(set: *Set, err: zova.Error, store: []const u8, file: []const u8) !void {
        for ([_]bool{ false, true }) |read_only| {
            try testing.expectError(err, Database.openWithOptions(set.main, .{ .read_only = read_only }));
            const detail = filesystem.takeDetail(err) orelse return error.TestUnexpectedResult;
            try testing.expect(std.mem.indexOf(u8, detail, store) != null);
            try testing.expect(std.mem.indexOf(u8, detail, file) != null);
        }
    }

    pub fn expectOpens(set: *Set) !void {
        var db = try Database.open(set.main);
        defer db.deinit();
        var stores = try db.listStores(testing.allocator);
        defer stores.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 2), stores.items.len);
    }
};

fn protocols() []const CommitProtocol {
    return if (cwal_set.available) &.{ .plain_wal, .cwal } else &.{.plain_wal};
}

test "a refused open names the bound store whose file is missing" {
    for (protocols()) |protocol| {
        var set = try Set.init(protocol);
        defer set.deinit();

        try set.rename("stores/images.zova", "stores/moved.zova");
        try set.expectMissing(error.NotZovaDatabase, "vector_store \"images\"", set.images);
        // With two missing, the first.
        try set.rename("objects.zova", "moved.zova");
        try set.expectMissing(error.NotZovaDatabase, "object_store \"default\"", set.objects);
        try set.rename("moved.zova", "objects.zova");
        try set.rename("stores/moved.zova", "stores/images.zova");
        try set.expectOpens();

        try set.rename("stores", "elsewhere");
        try set.expectMissing(error.CantOpen, "vector_store \"images\"", set.images);
        try set.rename("elsewhere", "stores");
        try set.expectOpens();
    }
}

test "an open that recovery refuses names the missing store a commit marker lists" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init(.cwal);
    defer set.deinit();

    try set.rename("stores/images.zova", "stores/moved.zova");
    try set.copyMain();
    try set.expectMissing(error.CommitSetNeedsRepair, "vector_store \"images\"", set.images);
    try set.rename("stores/moved.zova", "stores/images.zova");
    try set.expectOpens();
}
