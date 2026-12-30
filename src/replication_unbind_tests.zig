//! A store unbound from a replication-enabled set (#594): the unbind gives
//! the store's file the plain layout again (through
//! `cwal_set.pending_unbind_key` when a handle still holds it), the first
//! cut that does not see the store ends its stream, a bind into its slot
//! waits for that cut, and a standby removes the store's file once it
//! applies the cut. Crash sweeps: replication_crash_tests ("#594").

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal_set = @import("database/cwal_set.zig");
const os = @import("cwal/cwal.zig").os;
const replication = @import("replication.zig");
const standby_module = @import("replication_standby.zig");
const export_tests = @import("replication_export_tests.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const Database = zova.Database;
const Set = export_tests.Set;
const open = export_tests.open;
const cut = export_tests.cut;
const write = export_tests.write;
const follow = export_tests.follow;

/// Create vector store `name` beside the set at `path` (in `buffer`).
fn createStore(buffer: []u8, sub_path: []const u8, name: []const u8) ![:0]const u8 {
    var file: [64]u8 = undefined;
    const path = try testingDbPath(buffer, sub_path, try std.fmt.bufPrint(&file, "{s}.zova", .{name}));
    try zova.createVectorStore(path);
    return path;
}

/// Bind the vector store at `path` as `name` on `db`, with collection
/// `name` holding vector `r0`.
pub fn bindWithVector(db: *Database, name: []const u8, path: [:0]const u8) !void {
    try db.bindNamedStore(.vector, name, path);
    const view = try (try db.storeView(.vector, name)).vectors();
    try view.createVectorCollection(name, .{ .dimensions = 2, .metric = .l2 });
    try view.putVector(name, "r0", .{ .f32 = &.{ 1, 2 } });
}

fn listed(db: *Database, name: []const u8) !bool {
    _ = db.storeView(.vector, name) catch |err| switch (err) {
        error.BoundStoreNotFound => return false,
        else => return err,
    };
    return true;
}

/// Whether main lists an unbind whose file does not have the plain layout
/// yet.
pub fn pendingUnbind(db: *Database) !bool {
    var stmt = try db.sqlite_db.prepare("select count(*) from main._zova_meta where key = '" ++ cwal_set.pending_unbind_key ++ "'");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0) != 0;
}

fn exists(path: [:0]const u8) bool {
    return os.exists(path);
}

/// No file in `dir` whose name starts with `prefix` (a departed store's
/// `<slot>-<incarnation>.zova`): not the store, its SQLite companions or
/// its CWAL locks.
pub fn expectNoMemberFiles(dir: [:0]const u8, prefix: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var handle = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer handle.close(io);
    var it = handle.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        std.debug.print("{s}: {s} is left\n", .{ dir, entry.name });
        return error.DepartedFileKept;
    }
}

/// The source's archive of slot `slot`.
fn archivePath(buffer: []u8, main: []const u8, slot: usize) ![:0]const u8 {
    return std.fmt.bufPrintSentinel(buffer, "{s}-repl/archive-{d}", .{ main, slot }, 0);
}

/// The names of the member database files in the standby at `main`
/// (`<slot>-<incarnation>.zova`), joined with ' ' in `buffer`, sorted.
pub fn standbyMemberFiles(buffer: []u8, main: []const u8) ![]const u8 {
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try std.fmt.bufPrintSentinel(&dir_buffer, "{s}-standby/members", .{main}, 0);
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var names: [16][64]u8 = undefined;
    var lens: [16]usize = undefined;
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".zova")) continue;
        @memcpy(names[n][0..entry.name.len], entry.name);
        lens[n] = entry.name.len;
        n += 1;
    }
    var order: [16]usize = undefined;
    for (0..n) |i| order[i] = i;
    const Ctx = struct {
        names: *const [16][64]u8,
        lens: *const [16]usize,
        fn less(ctx: @This(), a: usize, b: usize) bool {
            return std.mem.lessThan(u8, ctx.names[a][0..ctx.lens[a]], ctx.names[b][0..ctx.lens[b]]);
        }
    };
    std.mem.sort(usize, order[0..n], Ctx{ .names = &names, .lens = &lens }, Ctx.less);
    var len: usize = 0;
    for (order[0..n], 0..) |i, j| {
        if (j > 0) {
            buffer[len] = ' ';
            len += 1;
        }
        @memcpy(buffer[len..][0..lens[i]], names[i][0..lens[i]]);
        len += lens[i];
    }
    return buffer[0..len];
}

/// The standby's member file of slot `slot` (`<slot>-<incarnation>.zova`).
pub fn slotFile(names: []const u8, slot: usize) ?[]const u8 {
    var prefix: [8]u8 = undefined;
    const p = std.fmt.bufPrint(&prefix, "{d}-", .{slot}) catch unreachable;
    var it = std.mem.tokenizeScalar(u8, names, ' ');
    while (it.next()) |name| if (std.mem.startsWith(u8, name, p)) return name;
    return null;
}

test "unbind on an enabled set: the file is plain, a bind into the slot waits for the cut that ends the stream, a standby removes the file and promotes" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);
    var img_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const img = try createStore(&img_buffer, tmp.sub_path[0..], "img");
    var img2_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const img2 = try createStore(&img2_buffer, tmp.sub_path[0..], "img2");
    var archive_buffer: [std.fs.max_path_bytes]u8 = undefined;
    // `vec` has slot 1, `img` then slot 2.
    const archive = try archivePath(&archive_buffer, set.main, 2);

    var departed_buffer: [64]u8 = undefined;
    var departed: []const u8 = undefined;
    {
        var db = try open(set.main);
        defer db.deinit();
        try write(&db, 0);
        try bindWithVector(&db, "img", img);
        _ = try cut(&db);
        _ = try db.exportBootstrap(set.bootstrap, null);
        try replication.Standby.create(set.standby, set.bootstrap);
        var standby = try replication.Standby.open(testing.allocator, set.standby);
        defer standby.close();
        var names_buffer: [1024]u8 = undefined;
        const names = try standbyMemberFiles(&names_buffer, set.standby);
        const file = slotFile(names, 2).?;
        @memcpy(departed_buffer[0..file.len], file);
        departed = departed_buffer[0..file.len];

        // The unbind leaves the file plain at once: no handle holds it.
        try db.unbindNamedStore(.vector, "img");
        try testing.expect(!try listed(&db, "img"));
        try testing.expect(!try cwal_set.isProtected(img));
        try testing.expect(!try pendingUnbind(&db));
        // Until a cut ends its stream, the slot stays the old store's.
        try testing.expect(exists(archive));
        try testing.expectError(error.Busy, db.bindNamedStore(.vector, "img2", img2));
        try testing.expect(!try cwal_set.isProtected(img2));
        try testing.expect(!try listed(&db, "img2"));

        _ = try cut(&db);
        try testing.expect(!exists(archive));
        try follow(&db, &standby);
        {
            var reader = try Database.openWithOptions(set.standby, .{ .read_only = true });
            defer reader.deinit();
            try testing.expect(!try listed(&reader, "img"));
            try testing.expect(try listed(&reader, "vec"));
        }
        try testing.expect(slotFile(try standbyMemberFiles(&names_buffer, set.standby), 2) == null);
        var members_buffer: [std.fs.max_path_bytes]u8 = undefined;
        try expectNoMemberFiles(try std.fmt.bufPrintSentinel(&members_buffer, "{s}-standby/members", .{set.standby}, 0), departed);

        // Now the slot takes a new store, with a stream of its own.
        try bindWithVector(&db, "img2", img2);
        try testing.expect(try cwal_set.isProtected(img2));
        _ = try cut(&db);
        try follow(&db, &standby);
        const now = slotFile(try standbyMemberFiles(&names_buffer, set.standby), 2).?;
        try testing.expect(!std.mem.eql(u8, now, departed));
        try export_tests.expectSame(&db, set.standby, 1);
        var reader = try Database.openWithOptions(set.standby, .{ .read_only = true });
        defer reader.deinit();
        const view = try (try reader.storeView(.vector, "img2")).vectors();
        try testing.expect(try view.hasVector("img2", "r0"));
    }

    // The promoted set has `vec` and `img2`, and no file of `img`.
    var standby = try replication.Standby.open(testing.allocator, set.standby);
    _ = try standby.promote();
    var promoted = try open(set.standby);
    defer promoted.deinit();
    try testing.expect(!try listed(&promoted, "img"));
    const view = try (try promoted.storeView(.vector, "img2")).vectors();
    try testing.expect(try view.hasVector("img2", "r0"));
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    try expectNoMemberFiles(try std.fmt.bufPrintSentinel(&path_buffer, "{s}" ++ standby_module.promoted_dir_suffix ++ "/" ++ standby_module.members_name, .{set.standby}, 0), departed);
    try export_tests.expectStoreUnder(&promoted, set.standby);
}

test "#928: a standby and the set promoted from it know the outcomes of a store that was unbound" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);
    var img_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const img = try createStore(&img_buffer, tmp.sub_path[0..], "img");
    const ids = [_]zova.PreparedXid{ @splat(0x91), @splat(0x92) };
    const decisions = [_]zova.PreparedDecision{ .commit, .abort };
    const outcomes = [_]zova.PreparedOutcome{ .committed, .aborted };
    {
        var db = try open(set.main);
        defer db.deinit();
        try write(&db, 0);
        try bindWithVector(&db, "img", img);
        _ = try cut(&db);
        _ = try db.exportBootstrap(set.bootstrap, null);
        try replication.Standby.create(set.standby, set.bootstrap);
        var standby = try replication.Standby.open(testing.allocator, set.standby);
        defer standby.close();
        for (ids, decisions) |id, decision| {
            try db.beginPreparable(.{ .writes = &.{.{ .store = .{ .kind = .vector, .name = "img" } }} });
            const view = try (try db.storeView(.vector, "img")).vectors();
            try view.putVector("img", "p", .{ .f32 = &.{ 3, 4 } });
            _ = try db.prepareTransaction(id);
            try testing.expect((try db.resolvePrepared(id, decision)).recorded);
        }
        _ = try cut(&db);
        try db.unbindNamedStore(.vector, "img");
        _ = try cut(&db);
        try follow(&db, &standby);
        var reader = try Database.openWithOptions(set.standby, .{ .read_only = true });
        defer reader.deinit();
        try testing.expect(!try listed(&reader, "img"));
        for (ids, outcomes) |id, outcome| try testing.expectEqual(outcome, try reader.recordedPreparedOutcome(id));
    }
    var standby = try replication.Standby.open(testing.allocator, set.standby);
    _ = try standby.promote();
    var promoted = try open(set.standby);
    defer promoted.deinit();
    for (ids, outcomes, decisions) |id, outcome, decision| {
        const again = try promoted.resolvePrepared(id, decision);
        try testing.expectEqual(outcome, again.outcome);
        try testing.expect(!again.recorded);
    }
}

test "an unbind while another handle holds the store: the key keeps the file listed until a reconcile makes it plain; a second unbind waits" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);
    var img_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const img = try createStore(&img_buffer, tmp.sub_path[0..], "img");
    {
        var db = try open(set.main);
        defer db.deinit();
        try write(&db, 0);
        var other = try open(set.main);
        // The other handle reads `vec`: it holds the store.
        {
            const view = try (try other.storeView(.vector, "vec")).vectors();
            try testing.expect(try view.hasVector("vec", "r0"));
        }
        try db.unbindNamedStore(.vector, "vec");
        try testing.expect(!try listed(&db, "vec"));
        try testing.expect(try pendingUnbind(&db));
        try testing.expect(try cwal_set.isProtected(set.store));

        // The cut ends `vec`'s stream; `img` takes its slot.
        _ = try cut(&db);
        try bindWithVector(&db, "img", img);
        try testing.expect(try pendingUnbind(&db));
        // One unbind at a time is listed.
        try testing.expectError(error.Busy, db.unbindNamedStore(.vector, "img"));
        try testing.expect(try listed(&db, "img"));
        try testing.expect(try cwal_set.isProtected(img));

        // The other handle lets `vec` go at its next transaction.
        try other.exec("insert into t values (1, 'other')");
        other.deinit();
    }
    // A writer's open reconciles: the file is plain, the key gone.
    var db = try open(set.main);
    defer db.deinit();
    try testing.expect(!try pendingUnbind(&db));
    try testing.expect(!try cwal_set.isProtected(set.store));
    try db.unbindNamedStore(.vector, "img");
    try testing.expect(!try cwal_set.isProtected(img));
    try testing.expect(!try pendingUnbind(&db));
    // Plain SQLite reads both files again.
    for ([_][:0]const u8{ set.store, img }) |path| {
        var raw = try zova.openSqliteReadOnly(path);
        defer raw.deinit();
        var stmt = try raw.prepare("select count(*) from _zova_meta");
        defer stmt.deinit();
        try testing.expect(try stmt.step() == .row);
    }
}
