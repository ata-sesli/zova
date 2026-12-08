//! Source history cuts (#360, part 2): envelopes and segments built from
//! the archives, `durable_k`, archive reclamation, `readEnvelope` and
//! `historyPosition`. Each cut is checked by offline replay (E3): every
//! envelope applied in order to empty images gives each member's file at
//! the cut.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const format = @import("replication_format.zig");
const replication = @import("replication.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const Database = zova.Database;
const max_slots = format.max_entries;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn readFile(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io(), path, testing.allocator, .unlimited);
}

fn open(path: [:0]const u8) !Database {
    return Database.openWithOptions(path, .{ .busy_timeout_ms = 5000 });
}

fn cut(db: *Database) !u64 {
    return cwal_set.replicationCut(db.cwal_conn.?);
}

/// A replication-enabled set: main with table `t`, and vector store `vec`
/// bound before replication was enabled (a replicated set binds nothing).
const Set = struct {
    buffers: [2][std.fs.max_path_bytes]u8 = undefined,
    main: [:0]const u8 = undefined,
    store: [:0]const u8 = undefined,

    fn create(self: *Set, tmp: *std.testing.TmpDir, with_store: bool) !void {
        self.main = try testingDbPath(&self.buffers[0], tmp.sub_path[0..], "main.zova");
        self.store = try testingDbPath(&self.buffers[1], tmp.sub_path[0..], "vec.zova");
        {
            var db = try Database.create(self.main);
            defer db.deinit();
            try db.exec("create table t(x, y)");
            if (with_store) {
                try zova.createVectorStore(self.store);
                try db.bindNamedStore(.vector, "vec", self.store);
                const view = try (try db.storeView(.vector, "vec")).vectors();
                try view.createVectorCollection("vec", .{ .dimensions = 2, .metric = .l2 });
            }
            try db.enableReplication(.{});
        }
        // The first read-write open starts every member's stream.
        var db = try open(self.main);
        db.deinit();
    }
};

/// The standby side of E3: one image per slot, built from envelopes only.
const Images = struct {
    files: [max_slots]std.ArrayList(u8) = @splat(.empty),
    present: [max_slots]bool = @splat(false),
    page_size: [max_slots]u32 = @splat(0),

    fn deinit(self: *Images) void {
        for (&self.files) |*f| f.deinit(testing.allocator);
    }

    /// Apply one envelope; returns how many entries were bootstraps.
    fn apply(self: *Images, bytes: []const u8, k: u64) !usize {
        const view = try format.decode(bytes);
        try testing.expectEqual(k, view.k);
        var bootstraps: usize = 0;
        var seen: [max_slots]bool = @splat(false);
        var it = view.entries();
        while (it.next()) |e| {
            seen[e.slot] = true;
            const img = &self.files[e.slot];
            if (e.kind == .bootstrap) {
                bootstraps += 1;
                img.clearRetainingCapacity();
            } else try testing.expect(self.present[e.slot]);
            self.present[e.slot] = true;
            self.page_size[e.slot] = e.page_size;
            const len = @as(usize, e.db_pages) * e.page_size;
            if (img.items.len < len) try img.appendNTimes(testing.allocator, 0, len - img.items.len) else img.shrinkRetainingCapacity(len);
            var pages = e.pages();
            while (pages.next()) |page| @memcpy(img.items[(page.pgno - 1) * e.page_size ..][0..e.page_size], page.image);
        }
        for (seen, self.present) |s, p| try testing.expectEqual(p, s);
        return bootstraps;
    }

    /// Slot `slot`'s image is the file at `path` (checkpointed), except
    /// page-1 bytes 18/19 (P3), 24-27 and 92-99 (format doc).
    fn expectMatches(self: *Images, slot: usize, path: []const u8) !void {
        const actual = try readFile(path);
        defer testing.allocator.free(actual);
        const img = self.files[slot].items;
        try testing.expectEqual(actual.len, img.len);
        for ([_][]u8{ actual, img }) |file| {
            @memset(file[18..20], 0);
            @memset(file[24..28], 0);
            @memset(file[92..100], 0);
        }
        try testing.expect(std.mem.eql(u8, actual, img));
    }
};

fn archiveLen(main: []const u8, slot: usize) !u64 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}-repl/archive-{d}", .{ main, slot });
    const stat = try std.Io.Dir.cwd().statFile(io(), path, .{});
    return stat.size;
}

fn putVectors(db: *Database, round: usize, n: usize) !void {
    const view = try (try db.storeView(.vector, "vec")).vectors();
    var buf: [32]u8 = undefined;
    for (0..n) |i| {
        const key = try std.fmt.bufPrint(&buf, "r{d}-{d}", .{ round, i });
        try view.putVector("vec", key, .{ .f32 = &.{ @floatFromInt(round), @floatFromInt(i) } });
    }
}

test "every cut replays: envelopes applied in order give each member's file at the cut" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, true);
    var images: Images = .{};
    defer images.deinit();

    var db = try open(set.main);
    defer db.deinit();
    const start = try db.historyPosition();
    try testing.expectEqual(@as(u64, 0), start.k);
    const store_slot: usize = 1;

    var round: usize = 0;
    while (round < 14) : (round += 1) {
        switch (round % 7) {
            0 => {
                try db.exec("with recursive s(value) as (select 1 union all select value + 1 from s where value < 60) insert into t select value, randomblob(700) from s");
                try putVectors(&db, round, 5);
            },
            1 => try db.exec("update t set y = randomblob(900) where x % 3 = 0"),
            2 => {
                // A new WAL generation inside the interval.
                try db.exec("with recursive s(value) as (select 1 union all select value + 1 from s where value < 20) insert into t select value, randomblob(2000) from s");
                try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
                try db.exec("delete from t where x % 2 = 0");
                try putVectors(&db, round, 3);
            },
            3 => {
                // The file shrinks.
                try db.exec("delete from t where x > 10");
                try db.vacuum();
            },
            4 => {}, // An empty interval: deltas without pages.
            5 => {
                try db.exec("with recursive s(value) as (select 1 union all select value + 1 from s where value < 30) insert into t select value, zeroblob(5000) from s");
                _ = try db.checkpoint(.passive);
                try db.exec("update t set y = randomblob(10) where x < 5");
            },
            6 => {
                // A new handle reloads the history from its segments.
                db.deinit();
                db = try open(set.main);
                try putVectors(&db, round, 2);
            },
            else => unreachable,
        }
        const k = try cut(&db);
        try testing.expectEqual(@as(u64, round + 1), k);
        const position = try db.historyPosition();
        try testing.expectEqual(k, position.k);
        try testing.expectEqualSlices(u8, &start.history_id, &position.history_id);

        const bytes = try db.readEnvelope(testing.allocator, position.history_id, k);
        defer testing.allocator.free(bytes);
        const bootstraps = try images.apply(bytes, k);
        try testing.expectEqual(@as(usize, if (k == 1) 2 else 0), bootstraps);

        // Every copied record is in a durable envelope: the archives are
        // empty again.
        try testing.expectEqual(@as(u64, 64), try archiveLen(set.main, 0));
        try testing.expectEqual(@as(u64, 64), try archiveLen(set.main, store_slot));

        // Nothing is written between the cut and this checkpoint, so the
        // files hold the cut.
        const ckpt = try db.checkpoint(.truncate);
        for (ckpt.members()) |m| try testing.expect(!m.busy);
        try images.expectMatches(0, set.main);
        try images.expectMatches(store_slot, set.store);
    }
    try testing.expect(images.page_size[0] != 0);

    // Requests the history cannot serve.
    const position = try db.historyPosition();
    try testing.expectError(error.ReplicationEnvelopeNotReady, db.readEnvelope(testing.allocator, position.history_id, position.k + 1));
    var other = position.history_id;
    other[0] ^= 0xff;
    try testing.expectError(error.ReplicationHistoryMismatch, db.readEnvelope(testing.allocator, other, 1));
    try testing.expectError(error.InvalidArgument, db.readEnvelope(testing.allocator, position.history_id, 0));
}

fn segmentCount(main: []const u8) !usize {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}-repl", .{main});
    var dir = try std.Io.Dir.cwd().openDir(io(), path, .{ .iterate = true });
    defer dir.close(io());
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next(io())) |entry| {
        if (std.mem.startsWith(u8, entry.name, "segment-")) n += 1;
    }
    return n;
}

fn segmentPath(buf: []u8, main: []const u8, first_k: u64) ![]u8 {
    return std.fmt.bufPrint(buf, "{s}-repl/segment-{d:0>20}", .{ main, first_k });
}

test "segments: rotation, a torn tail and a segment past durable_k are recovered; every envelope reads back" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, false);
    var images: Images = .{};
    defer images.deinit();

    var db = try open(set.main);
    defer db.deinit();
    // Every cut starts a new segment, then three cuts share one.
    db.cwal_conn.?.repl.?.rotate_bytes = 1;
    for (0..3) |i| {
        try db.exec("with recursive s(value) as (select 1 union all select value + 1 from s where value < 10) insert into t select value, randomblob(300) from s");
        try testing.expectEqual(@as(u64, i + 1), try cut(&db));
    }
    db.cwal_conn.?.repl.?.rotate_bytes = 64 << 20;
    for (3..5) |i| {
        try db.exec("update t set y = randomblob(400) where rowid % 4 = 0");
        try testing.expectEqual(@as(u64, i + 1), try cut(&db));
    }
    try testing.expectEqual(@as(usize, 3), try segmentCount(set.main));
    db.deinit();

    // A crash after appending envelope 6 to segment 3 and after starting
    // segment 7, before either was counted.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    {
        const path = try segmentPath(&buf, set.main, 3);
        var file = try std.Io.Dir.cwd().openFile(io(), path, .{ .mode = .read_write });
        defer file.close(io());
        const end = (try file.stat(io())).size;
        try file.writePositionalAll(io(), "ZENV\x01\x00\x00\x00torn envelope", end);
    }
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = try segmentPath(&buf, set.main, 7), .data = "ZOVAHSEG torn" });

    db = try open(set.main);
    try db.exec("insert into t values (1, 'after the crash')");
    try testing.expectEqual(@as(u64, 6), try cut(&db));
    try testing.expectEqual(@as(usize, 3), try segmentCount(set.main));

    const position = try db.historyPosition();
    var k: u64 = 1;
    while (k <= position.k) : (k += 1) {
        const bytes = try db.readEnvelope(testing.allocator, position.history_id, k);
        defer testing.allocator.free(bytes);
        _ = try images.apply(bytes, k);
    }
    try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
    try images.expectMatches(0, set.main);
}

test "cuts: misuse inside a transaction or without replication; an invalidated history refuses cuts and later envelopes" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, false);

    var db = try open(set.main);
    defer db.deinit();
    try db.exec("insert into t values (1, 2)");
    try db.exec("begin");
    try testing.expectError(error.Misuse, cut(&db));
    try db.exec("commit");
    try testing.expectEqual(@as(u64, 1), try cut(&db));

    // The invalidate policy at a tiny copy-lag limit, with the copy
    // failing: the checkpoint gives the history up.
    try db.setReplicationOptions(.{ .copy_lag_limit_bytes = 1 });
    try db.exec("with recursive s(value) as (select 1 union all select value + 1 from s where value < 20) insert into t select value, randomblob(500) from s");
    db.cwal_conn.?.repl.?.fail_copy = true;
    _ = try db.checkpoint(.truncate);
    const status = try db.replicationStatus(testing.allocator);
    try testing.expect(status.invalidated);
    try testing.expectEqual(@as(u64, 1), status.invalidation_last_valid_k);

    const position = try db.historyPosition();
    try testing.expectEqual(@as(u64, 1), position.k);
    try testing.expectError(error.ReplicationHistoryInvalidated, cut(&db));
    try testing.expectError(error.ReplicationHistoryInvalidated, db.readEnvelope(testing.allocator, position.history_id, 2));
    // The envelopes before the invalidation stay readable.
    const bytes = try db.readEnvelope(testing.allocator, position.history_id, 1);
    testing.allocator.free(bytes);

    // A set without replication.
    const plain = try testingDbPath(&set.buffers[1], tmp.sub_path[0..], "plain.zova");
    var p = try Database.create(plain);
    defer p.deinit();
    try testing.expectError(error.Misuse, p.historyPosition());
    try testing.expectError(error.Misuse, p.readEnvelope(testing.allocator, position.history_id, 1));
}

test "disable after cuts removes the segments with the history; a new enable starts a new history" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, false);
    var old: replication.HistoryId = undefined;
    {
        var db = try open(set.main);
        defer db.deinit();
        db.cwal_conn.?.repl.?.rotate_bytes = 1;
        for (0..3) |i| {
            try db.exec("insert into t values (1, 2)");
            try testing.expectEqual(@as(u64, i + 1), try cut(&db));
        }
        old = (try db.historyPosition()).history_id;
        try db.disableReplication();
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, "{s}-repl", .{set.main});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io(), dir, .{}));

    var db = try open(set.main);
    defer db.deinit();
    try db.enableReplication(.{});
    try db.exec("insert into t values (3, 4)");
    try testing.expectEqual(@as(u64, 1), try cut(&db));
    const position = try db.historyPosition();
    try testing.expect(!std.mem.eql(u8, &old, &position.history_id));
}
