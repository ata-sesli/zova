//! Source history cuts (#360, part 2): envelopes and segments built from
//! the archives, `durable_k`, archive reclamation, `readEnvelope` and
//! `historyPosition`. Each cut is checked by offline replay (E3): every
//! envelope applied in order to empty images gives each member's file at
//! the cut. Part 3: discontinuity detection at open and `remintHistory`
//! (F10), and A3: writer processes with a producer process.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const format = @import("replication_format.zig");
const replication = @import("replication.zig");
const replication_identity = @import("database/replication_identity.zig");
const protect = if (cwal_set.available) @import("cwal/protect.zig") else struct {};
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const os = cwal.os;
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
const test_child = @import("test_child.zig");
const sqlite = @import("sqlite.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const Database = zova.Database;
const max_slots = format.max_entries;

/// A history id no node state names (a foreign writer or a restored main).
const foreign_history: replication_identity.HistoryId = @splat(0x5a);
fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn readFile(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io(), path, testing.allocator, .unlimited);
}

pub fn open(path: [:0]const u8) !Database {
    return Database.openWithOptions(path, .{ .busy_timeout_ms = 5000 });
}

pub fn cut(db: *Database) !u64 {
    return cwal_set.replicationCut(db.cwal_conn.?);
}

/// A replication-enabled set: main with table `t`, and vector store `vec`
/// bound before replication was enabled (a replicated set binds nothing).
/// `-Dpowerloss-scale=large` (#370 S1 step 5): a set with a store has six
/// object stores more (8 members), and each `a3Txn` writes rows and
/// objects of more than two pages to all of them.
pub const large = cwal_set.available and cwal.PowerLossRounds.large;
pub const extra_stores = if (large) 6 else 0;
const big_bytes = 9000;

pub const Set = struct {
    buffers: [2 + extra_stores][std.fs.max_path_bytes]u8 = undefined,
    main: [:0]const u8 = undefined,
    store: [:0]const u8 = undefined,
    /// With `large`: object stores `o1` to `o6`, slots 2 to 7.
    extra: [extra_stores][:0]const u8 = undefined,

    pub fn create(self: *Set, tmp: *std.testing.TmpDir, with_store: bool) !void {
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
                for (&self.extra, 0..) |*path, i| {
                    var name_buf: [16]u8 = undefined;
                    path.* = try testingDbPath(&self.buffers[2 + i], tmp.sub_path[0..], try std.fmt.bufPrint(&name_buf, "o{d}.zova", .{i + 1}));
                    try zova.createObjectStore(path.*);
                    try db.bindNamedStore(.object, extraName(&name_buf, i), path.*);
                }
            }
            try db.enableReplication(.{});
        }
        // The first read-write open starts every member's stream.
        var db = try open(self.main);
        db.deinit();
    }
};

/// The standby side of E3: one image per slot, built from envelopes only.
pub const Images = struct {
    files: [max_slots]std.ArrayList(u8) = @splat(.empty),
    present: [max_slots]bool = @splat(false),
    page_size: [max_slots]u32 = @splat(0),

    pub fn deinit(self: *Images) void {
        for (&self.files) |*f| f.deinit(testing.allocator);
    }

    /// Apply one envelope; returns how many entries were bootstraps.
    pub fn apply(self: *Images, bytes: []const u8, k: u64) !usize {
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
    pub fn expectMatches(self: *Images, slot: usize, path: []const u8) !void {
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
    var lens = [_]u64{ 65, 65 };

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
        // Kept archives, then archives that a cut replaces past a size
        // (#601).
        const archive_bytes: u64 = if (round < 7) repl_source.default_archive_bytes else 100_000;
        db.cwal_conn.?.repl.?.archive_bytes = archive_bytes;
        const k = try cut(&db);
        try testing.expectEqual(@as(u64, round + 1), k);
        const position = try db.historyPosition();
        try testing.expectEqual(k, position.k);
        try testing.expectEqualSlices(u8, &start.history_id, &position.history_id);

        const bytes = try db.readEnvelope(testing.allocator, position.history_id, k);
        defer testing.allocator.free(bytes);
        const bootstraps = try images.apply(bytes, k);
        try testing.expectEqual(@as(usize, if (k == 1) 2 else 0), bootstraps);

        // Every copied record is in a durable envelope, whether or not the
        // archive still holds it.
        try testing.expectEqual(@as(u64, 0), (try db.replicationStatus(testing.allocator)).retained_bytes);
        for ([_]usize{ 0, store_slot }) |slot| {
            const len = try archiveLen(set.main, slot);
            if (round < 7) try testing.expect(len >= lens[slot]) else try testing.expect(len <= 64 + archive_bytes);
            lens[slot] = len;
        }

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

const repl_source = if (cwal_set.available) @import("cwal/repl_source.zig") else struct {};
const repl_state = if (cwal_set.available) @import("cwal/repl_state.zig") else struct {};

var store_events: [16]repl_state.File.Event = undefined;
var store_event_count: usize = 0;

fn recordStoreEvent(event: repl_state.File.Event) void {
    store_events[store_event_count] = event;
    store_event_count += 1;
}

/// Cut, and check the archive syncs and state stores it made, in order.
fn expectCutStores(db: *Database, expected: []const repl_state.File.Event) !void {
    const file = &db.cwal_conn.?.repl.?.file;
    store_event_count = 0;
    file.trace = recordStoreEvent;
    defer file.trace = null;
    _ = try cut(db);
    try testing.expectEqualSlices(repl_state.File.Event, expected, store_events[0..store_event_count]);
}

test "a cut stores the state once, after a sync of each archive it appended to; a store between two copies syncs the first archive (#601)" {
    if (!cwal_set.available or extra_stores != 0) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, true);
    var db = try open(set.main);
    defer db.deinit();

    try a3Txn(&db, 0, 0);
    try expectCutStores(&db, &.{ .archive_synced, .archive_synced, .state_written, .state_synced });
    try db.exec("insert into t values (1, 'main only')");
    try expectCutStores(&db, &.{ .archive_synced, .state_written, .state_synced });
    // Nothing new: an empty envelope.
    try expectCutStores(&db, &.{ .state_written, .state_synced });

    // Both WALs start a generation that the cut adopts, each in a store of
    // its own. The second store counts the first member's copy.
    var other = try open(set.main);
    defer other.deinit();
    for ((try db.checkpoint(.truncate)).members()) |m| try testing.expect(!m.busy);
    try a3TxnUnadopted(&db, &other, 0, 1);
    try expectCutStores(&db, &.{
        .state_written,  .state_synced,
        .archive_synced, .state_written,
        .state_synced,   .archive_synced,
        .state_written,  .state_synced,
    });
}

test "a cut that fails after its copies counts them, so that the WAL can restart, and the next cut takes them (#601)" {
    if (!cwal_set.available or extra_stores != 0) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, true);
    var images: Images = .{};
    defer images.deinit();
    var db = try open(set.main);
    defer db.deinit();
    try a3Txn(&db, 0, 0);
    try testing.expectEqual(@as(u64, 1), try cut(&db));

    const id = (try db.historyPosition()).history_id;
    {
        // The next segment expires this one: no standby needs it.
        const bytes = try db.readEnvelope(testing.allocator, id, 1);
        defer testing.allocator.free(bytes);
        _ = try images.apply(bytes, 1);
    }

    // Nothing can create the next segment.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const blocked = try segmentPath(&buf, set.main, 2);
    try std.Io.Dir.cwd().createDir(io(), blocked, .default_dir);
    db.cwal_conn.?.repl.?.rotate_bytes = 1;
    try a3Txn(&db, 0, 1);
    if (cut(&db)) |_| return error.TestExpectedError else |_| {}
    var status = try db.replicationStatus(testing.allocator);
    try testing.expectEqual(@as(u64, 1), status.last_k);
    try testing.expectEqual(@as(u64, 0), status.copy_lag_bytes);
    try testing.expect(status.retained_bytes > 0);
    try testing.expectEqual(@as(u64, 2), (try db.commitToken()).k);
    for ((try db.checkpoint(.truncate)).members()) |m| try testing.expect(!m.busy);

    try std.Io.Dir.cwd().deleteDir(io(), blocked);
    try testing.expectEqual(@as(u64, 2), try cut(&db));
    status = try db.replicationStatus(testing.allocator);
    try testing.expectEqual(@as(u64, 0), status.retained_bytes);
    const bytes = try db.readEnvelope(testing.allocator, id, 2);
    defer testing.allocator.free(bytes);
    _ = try images.apply(bytes, 2);
    for ((try db.checkpoint(.truncate)).members()) |m| try testing.expect(!m.busy);
    try images.expectMatches(0, set.main);
    try images.expectMatches(1, set.store);
}

test "two handles cut in turn from archives that one of them replaces (#601)" {
    if (!cwal_set.available or extra_stores != 0) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, true);
    var images: Images = .{};
    defer images.deinit();
    var one = try open(set.main);
    defer one.deinit();
    var two = try open(set.main);
    defer two.deinit();
    two.cwal_conn.?.repl.?.archive_bytes = 0;
    const id = (try one.historyPosition()).history_id;
    for (0..8) |n| {
        // Kept, kept, replaced, kept, ...
        const db = if (n % 3 == 2) &two else &one;
        try a3Txn(&one, 0, n);
        const k = try cut(db);
        try testing.expectEqual(@as(u64, n + 1), k);
        try testing.expectEqual(n % 3 == 2, try archiveLen(set.main, 0) == 64);
        for ([_]*Database{ &one, &two }) |each| {
            try testing.expectEqual(@as(u64, 0), (try each.replicationStatus(testing.allocator)).retained_bytes);
            try testing.expectEqual(k, (try each.commitToken()).k);
        }
        const bytes = try one.readEnvelope(testing.allocator, id, k);
        defer testing.allocator.free(bytes);
        _ = try images.apply(bytes, k);
    }
    for ((try one.checkpoint(.truncate)).members()) |m| try testing.expect(!m.busy);
    try images.expectMatches(0, set.main);
    try images.expectMatches(1, set.store);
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
    // A standby at 0 keeps every envelope (#364 retention).
    const zero: replication.Position = .{ .history_id = (try db.historyPosition()).history_id, .k = 0 };
    try db.acknowledge("all", zero, zero);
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

test "cuts: refused inside a transaction or without replication; an invalidated history refuses cuts and later envelopes" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, false);

    var db = try open(set.main);
    defer db.deinit();
    try db.exec("insert into t values (1, 2)");
    try db.exec("begin");
    try testing.expectError(error.ObjectTransactionActive, cut(&db));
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

// ---------------------------------------------------------------------
// Discontinuity at open and re-mint (#360 part 3, F10)
// ---------------------------------------------------------------------

fn sleepMs(ms: u64) void {
    os.sleepUs(ms * 1000);
}

fn monotonicMs() u64 {
    return os.monotonicNs() / std.time.ns_per_ms;
}

fn mainHistoryId(db: *Database) !replication.HistoryId {
    return (try replication_identity.read(&db.sqlite_db)).?;
}

test "a main whose history id changed outside the history is a discontinuity at the next open; a re-mint starts a new history that bootstraps every member" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, true);
    const store_slot: usize = 1;
    var old: replication.HistoryId = undefined;
    {
        var db = try open(set.main);
        defer db.deinit();
        db.cwal_conn.?.repl.?.rotate_bytes = 1;
        try db.exec("insert into t values (1, 2)");
        try testing.expectEqual(@as(u64, 1), try cut(&db));
        try db.exec("insert into t values (3, 4)");
        try testing.expectEqual(@as(u64, 2), try cut(&db));
        old = (try db.historyPosition()).history_id;
        // Main's history id changes without the history (as a foreign
        // writer or a restored main would change it).
        try db.sqlite_db.beginImmediate();
        try replication_identity.write(&db.sqlite_db, &foreign_history);
        try db.sqlite_db.commit();
        try testing.expect(!(try db.replicationStatus(testing.allocator)).invalidated);
    }

    var db = try open(set.main);
    defer db.deinit();
    const broken = try db.replicationStatus(testing.allocator);
    try testing.expect(broken.invalidated);
    try testing.expectEqual(Database.ReplicationInvalidationReason.discontinuity, broken.invalidation_reason);
    try testing.expectEqual(@as(u64, 2), broken.invalidation_last_valid_k);
    try testing.expectEqualSlices(u8, &old, &broken.history_id);
    try testing.expectError(error.ReplicationHistoryDiscontinuity, cut(&db));
    // The envelopes before it stay readable, and writes go on.
    testing.allocator.free(try db.readEnvelope(testing.allocator, old, 2));
    try db.exec("insert into t values (5, 6)");

    // Re-minting needs the set alone.
    {
        var other = try open(set.main);
        defer other.deinit();
        try testing.expectError(error.Busy, db.remintHistory());
    }
    try db.remintHistory();
    const fresh = try db.replicationStatus(testing.allocator);
    try testing.expect(!fresh.invalidated);
    try testing.expectEqual(@as(u64, 0), fresh.last_k);
    try testing.expect(!std.mem.eql(u8, &old, &fresh.history_id));
    // The re-mint wrote the node state only (#402): main adopts the new
    // history in a commit of its own, at the next open or producer pass.
    try testing.expect(fresh.history_adoption_pending);
    try testing.expectEqualSlices(u8, &foreign_history, &(try mainHistoryId(&db)));
    try testing.expectEqual(@as(usize, 0), try segmentCount(set.main));
    try testing.expectError(error.ReplicationHistoryMismatch, db.readEnvelope(testing.allocator, old, 1));

    // The first cut bootstraps every member from its pages.
    try db.exec("insert into t values (7, 8)");
    try testing.expectEqual(@as(u64, 1), try cut(&db));
    var images: Images = .{};
    defer images.deinit();
    {
        const bytes = try db.readEnvelope(testing.allocator, fresh.history_id, 1);
        defer testing.allocator.free(bytes);
        try testing.expectEqual(@as(usize, 2), try images.apply(bytes, 1));
    }
    for ((try db.checkpoint(.truncate)).members()) |m| try testing.expect(!m.busy);
    try images.expectMatches(0, set.main);
    try images.expectMatches(store_slot, set.store);

    // A new handle adopts and continues the new history.
    db.deinit();
    db = try open(set.main);
    try testing.expect(!(try db.replicationStatus(testing.allocator)).invalidated);
    try testing.expectEqualSlices(u8, &fresh.history_id, &(try mainHistoryId(&db)));
    try db.exec("insert into t values (9, 10)");
    try testing.expectEqual(@as(u64, 2), try cut(&db));
    {
        const bytes = try db.readEnvelope(testing.allocator, fresh.history_id, 2);
        defer testing.allocator.free(bytes);
        try testing.expectEqual(@as(usize, 0), try images.apply(bytes, 2));
    }
    for ((try db.checkpoint(.truncate)).members()) |m| try testing.expect(!m.busy);
    try images.expectMatches(0, set.main);
}

/// `restartAndCommit`'s handle and what went wrong, set while armed.
var other_handle: ?*Database = null;
var other_failed: ?anyerror = null;
var other_armed = false;

/// At a writer's open, before its discontinuity check takes the history
/// lock: another handle restarts main's WAL (a TRUNCATE checkpoint, which
/// copies and seals the generation) and commits the first transaction of
/// the next one. Runs once.
fn restartAndCommit(name: []const u8) void {
    if (!other_armed or !std.mem.eql(u8, name, "repl-check-open")) return;
    other_armed = false;
    const other = other_handle.?;
    const ckpt = other.checkpoint(.truncate) catch |err| {
        other_failed = err;
        return;
    };
    if (ckpt.members()[0].busy) {
        other_failed = error.CheckpointBusy;
        return;
    }
    other.exec("insert into t values (3, 4)") catch |err| {
        other_failed = err;
    };
}

test "a writer's open while another handle restarts the WAL and commits past it is no discontinuity" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, false);
    var b = try open(set.main);
    defer b.deinit();
    try b.exec("insert into t values (1, 2)");

    // The open's check runs while b moves main's WAL to its next
    // generation: the generation the open saw was copied and sealed, so
    // nothing broke the history.
    other_handle = &b;
    other_failed = null;
    other_armed = true;
    cwal.test_delay.point_hook = restartAndCommit;
    const opened = open(set.main);
    cwal.test_delay.point_hook = null;
    const hooked = !other_armed;
    other_armed = false;
    var a = try opened;
    defer a.deinit();
    try testing.expect(hooked);
    if (other_failed) |err| {
        std.debug.print("the other handle at the open: {s}\n", .{@errorName(err)});
        return err;
    }
    try testing.expect(!(try a.replicationStatus(testing.allocator)).invalidated);
    try a.exec("insert into t values (4, 5)");
    _ = try cut(&a);
    try testing.expect(!(try a.replicationStatus(testing.allocator)).invalidated);
}

/// `openInWindow`'s state, set while armed: the path to open, the handle
/// it opened, `seen` of main's slot right after that open, and what went
/// wrong.
var window_path: [:0]const u8 = "";
var window_handle: ?Database = null;
var window_seen: u64 = 0;
var window_failed: ?anyerror = null;
var window_armed = false;
var window_seen_at: ?*const u64 = null;

/// At another handle's phase two, while its commit window is open: open a
/// writer handle, whose discontinuity check reads every member's WAL.
/// Runs once.
fn openInWindow(name: []const u8) void {
    if (!window_armed or !std.mem.eql(u8, name, "phase2")) return;
    window_armed = false;
    window_handle = open(window_path) catch |err| {
        window_failed = err;
        return;
    };
    window_seen = @atomicLoad(u64, window_seen_at.?, .seq_cst) & 0xffff_ffff;
}

/// #399 (X1): a writer handle that opens while another handle's commit
/// window is open on main must not raise main's `seen` past the frames
/// published before that commit: the window's commit may still fail or be
/// fenced and taken back. `raw`: under the mutation "repl-live-raw" (test
/// hooks only), which must raise it.
pub fn expectOpenInWindow(raw: bool) !void {
    if (!cwal_set.available) return error.SkipZigTest;
    if (raw and !cwal.hooks) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    // A store, so that a commit on main has a window (a one-member set's
    // commit has none).
    try set.create(&tmp, true);
    var a = try open(set.main);
    defer a.deinit();
    try a.exec("insert into t values (1, 2)");
    const shared = a.cwal_conn.?.repl.?.shared;
    const before = @atomicLoad(u64, &shared.seen[0], .seq_cst) & 0xffff_ffff;
    try testing.expect(before != 0);

    const saved_mutate = cwal.fault.mutate;
    defer cwal.fault.mutate = saved_mutate;
    if (raw) cwal.fault.mutate = "repl-live-raw";
    window_path = set.main;
    window_handle = null;
    window_failed = null;
    window_seen_at = &shared.seen[0];
    window_armed = true;
    cwal.test_delay.point_hook = openInWindow;
    const committed = a.exec("insert into t values (3, 4)");
    cwal.test_delay.point_hook = null;
    const hooked = !window_armed;
    window_armed = false;
    defer if (window_handle) |*b| b.deinit();
    try committed;
    try testing.expect(hooked);
    if (window_failed) |err| {
        std.debug.print("the open in the window: {s}\n", .{@errorName(err)});
        return err;
    }
    if (raw) {
        try testing.expect(window_seen > before);
        return;
    }
    try testing.expectEqual(before, window_seen);
    // The commit's own observation raises it once the window closed.
    const after = @atomicLoad(u64, &shared.seen[0], .seq_cst) & 0xffff_ffff;
    try testing.expect(after > before);
    try testing.expect(!(try a.replicationStatus(testing.allocator)).invalidated);
}

test "a writer's open during another handle's commit window does not raise seen past the published frames (#399)" {
    try expectOpenInWindow(false);
}

/// A child's body: it copies frames at a cut, commits more, and waits to be
/// killed.
fn commitPastCut(main: [:0]const u8) !void {
    var db = try open(main);
    try db.exec("insert into t values (1, 2)");
    _ = try cut(&db);
    try db.exec("insert into t values (3, 4)");
    try test_child.parent.send("r");
    var byte: [1]u8 = undefined;
    test_child.parent.receive(&byte) catch test_child.exit(1);
}

test "a member WAL removed while no handle had the set open is a discontinuity at the next open" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, false);

    // A writer in another process copies frames at a cut, commits more,
    // and is killed: its WAL keeps frames past the last copy, unsealed (a
    // clean last close would copy and seal them).
    {
        var child = try cwal_child.spawn(commitPastCut, .{set.main}, .{});
        defer child.kill();
        var byte: [1]u8 = undefined;
        try child.receive(&byte);
    }

    // A foreign change while no handle has the set open.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const wal = try std.fmt.bufPrint(&buf, "{s}" ++ protect.hidden_wal_suffix, .{set.main});
    try std.Io.Dir.cwd().deleteFile(io(), wal);

    var db = try open(set.main);
    defer db.deinit();
    // Reported by the open itself, before any copy or cut.
    const status = try db.replicationStatus(testing.allocator);
    try testing.expect(status.invalidated);
    try testing.expectEqual(Database.ReplicationInvalidationReason.discontinuity, status.invalidation_reason);
    try testing.expectEqual(@as(u64, 1), status.invalidation_last_valid_k);
    try testing.expectError(error.ReplicationHistoryDiscontinuity, cut(&db));
    try db.remintHistory();
    try db.exec("insert into t values (5, 6)");
    try testing.expectEqual(@as(u64, 1), try cut(&db));
}

fn killAtPhase2(name: []const u8) void {
    if (std.mem.eql(u8, name, "phase2")) cwal.test_delay.exitAt(name);
}

/// A child's body: exit code 0 at its point, before its window closes.
fn commitAndDie(main: [:0]const u8) !void {
    var db = try open(main);
    cwal.test_delay.point_hook = killAtPhase2;
    try db.exec("insert into t values (1, randomblob(3000))");
    return error.PointNotReached;
}

/// #416: a cut contains a durable commit on main alone whose writer died
/// before it closed its window. `unsettled`: under the mutation
/// "solo-cut-unsettled" (test hooks only), which leaves it out.
pub fn expectCutOfDeadSolo(unsettled: bool) !void {
    if (!cwal_set.available) return error.SkipZigTest;
    if (unsettled and !cwal.hooks) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    // A store, so that a commit on main has a window.
    try set.create(&tmp, true);
    var images: Images = .{};
    defer images.deinit();

    var db = try open(set.main);
    defer db.deinit();
    const history = (try db.historyPosition()).history_id;
    const first = try cut(&db);
    var child = try cwal_child.spawn(commitAndDie, .{set.main}, .{});
    try child.finish();

    const saved_mutate = cwal.fault.mutate;
    defer cwal.fault.mutate = saved_mutate;
    if (unsettled) cwal.fault.mutate = "solo-cut-unsettled";
    const second = try cut(&db);
    try testing.expectEqual(first + 1, second);
    for ([_]u64{ first, second }) |k| {
        const bytes = try db.readEnvelope(testing.allocator, history, k);
        defer testing.allocator.free(bytes);
        _ = try images.apply(bytes, k);
        if (k != second) continue;
        var pages: usize = 0;
        const view = try format.decode(bytes);
        var it = view.entries();
        while (it.next()) |e| {
            var each = e.pages();
            while (each.next()) |_| pages += 1;
        }
        try testing.expectEqual(unsettled, pages == 0);
    }
    if (unsettled) return;
    for ((try db.checkpoint(.truncate)).members()) |m| try testing.expect(!m.busy);
    try images.expectMatches(0, set.main);
}

test "a cut contains a durable single-member commit whose writer died before it closed its window (#416)" {
    try expectCutOfDeadSolo(false);
}

test "a re-mint over an outstanding prepared transaction keeps its hold and vote (#489)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, false);
    var db = try open(set.main);
    defer db.deinit();
    const before = try db.replicationStatus(testing.allocator);
    var xid: [16]u8 = @splat(0x6d);
    xid[0] = 1;
    try db.beginPreparable(.{ .writes = &.{.main} });
    try db.exec("insert into main.t values (7, 8)");
    _ = try db.prepareTransaction(xid);
    try db.remintHistory();
    // A new valid history; main stays held and the prepare undecided.
    const after = try db.replicationStatus(testing.allocator);
    try testing.expect(!after.invalidated);
    try testing.expect(!std.mem.eql(u8, &before.history_id, &after.history_id));
    try testing.expectError(error.Busy, db.exec("insert into main.t values (9, 9)"));
    try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xid));
    try testing.expect((try db.resolvePrepared(xid, .commit)).recorded);
    try db.exec("insert into main.t values (9, 9)");
    try testing.expectEqual(@as(u64, 1), try cut(&db));
}

test "a re-mint stopped after either commit leaves the history invalidated until it runs again" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, false);
    for ([_]cwal_set.Step{ .repl_remint_invalidate, .repl_remint_mint }) |step| {
        var before: replication.HistoryId = undefined;
        {
            var db = try open(set.main);
            defer db.deinit();
            try db.exec("insert into t values (1, 2)");
            const k = try cut(&db);
            before = (try db.historyPosition()).history_id;
            cwal_set.test_stop = step;
            try testing.expectError(error.Interrupt, db.remintHistory());
            _ = k;
        }
        var db = try open(set.main);
        defer db.deinit();
        const status = try db.replicationStatus(testing.allocator);
        try testing.expect(status.invalidated);
        try testing.expectEqual(Database.ReplicationInvalidationReason.manual, status.invalidation_reason);
        try testing.expectEqualSlices(u8, &before, &status.history_id);
        try testing.expectEqual(step == .repl_remint_mint, !std.mem.eql(u8, &before, &(try mainHistoryId(&db))));
        try testing.expectError(error.ReplicationHistoryInvalidated, cut(&db));
        try db.remintHistory();
        const fresh = try db.replicationStatus(testing.allocator);
        try testing.expect(!fresh.invalidated);
        try testing.expect(fresh.history_adoption_pending);
        try testing.expectEqualSlices(u8, &(try mainHistoryId(&db)), &fresh.main_history_id.?);
        try db.exec("insert into t values (3, 4)");
        try testing.expectEqual(@as(u64, 1), try cut(&db));
    }
}

test "a discontinuity found at open that cannot be recorded fails the open (fail closed); the next open records it" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Source = @import("cwal/repl_source.zig").Source;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, false);
    defer Source.fail_invalidation_store = false;
    {
        var db = try open(set.main);
        defer db.deinit();
        try db.exec("insert into t values (1, 2)");
        try testing.expectEqual(@as(u64, 1), try cut(&db));
        // Main's history id changes without the history.
        try db.sqlite_db.beginImmediate();
        try replication_identity.write(&db.sqlite_db, &foreign_history);
        try db.sqlite_db.commit();
    }
    // The record of the discontinuity reaches the file but not the disk:
    // the open fails instead of going on with an unrecorded discontinuity.
    Source.fail_invalidation_store = true;
    try testing.expectError(error.CantOpen, open(set.main));
    Source.fail_invalidation_store = false;

    var db = try open(set.main);
    defer db.deinit();
    const status = try db.replicationStatus(testing.allocator);
    try testing.expect(status.invalidated);
    try testing.expectEqual(Database.ReplicationInvalidationReason.discontinuity, status.invalidation_reason);
    try testing.expectError(error.ReplicationHistoryDiscontinuity, cut(&db));
}

test "remintHistory: a valid history is given up; misuse without replication, in a transaction or read-only" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, false);
    {
        var db = try open(set.main);
        defer db.deinit();
        try db.exec("insert into t values (1, 2)");
        try testing.expectEqual(@as(u64, 1), try cut(&db));
        const old = (try db.historyPosition()).history_id;
        try db.exec("begin");
        try testing.expectError(error.ObjectTransactionActive, db.remintHistory());
        try db.exec("commit");
        // A running producer holds the set: Busy, and the history is
        // left as it was (not invalidated, same id).
        {
            var producer = try replication.Producer.open(set.main, .{});
            defer producer.close();
            try testing.expectError(error.Busy, db.remintHistory());
            const kept = try db.replicationStatus(testing.allocator);
            try testing.expect(!kept.invalidated);
            try testing.expectEqualSlices(u8, &old, &kept.history_id);
        }
        try db.remintHistory();
        const fresh = try db.replicationStatus(testing.allocator);
        try testing.expect(!fresh.invalidated);
        try testing.expect(!std.mem.eql(u8, &old, &fresh.history_id));
        try testing.expectEqual(@as(u64, 0), fresh.last_k);
    }
    {
        var ro = try Database.openWithOptions(set.main, .{ .read_only = true });
        defer ro.deinit();
        try testing.expectError(error.ReadOnly, ro.remintHistory());
    }
    const plain = try testingDbPath(&set.buffers[1], tmp.sub_path[0..], "plain.zova");
    var p = try Database.create(plain);
    defer p.deinit();
    try testing.expectError(error.Misuse, p.remintHistory());
}

// ---------------------------------------------------------------------
// A3: concurrent writer processes and a producer process (#360 part 3)
// ---------------------------------------------------------------------

const a3_writers = 3;
const a3_txns = 40;
/// How long one writer may keep retrying Busy or Conflict in all.
const a3_retry_ms = 120_000;

/// One transaction of writer `w`: row `w<w>-<n>` in main's `t` and a vector
/// with the same id in the store, committed together.
pub fn a3Txn(db: *Database, w: usize, n: usize) !void {
    var key_buf: [32]u8 = undefined;
    const key = try std.fmt.bufPrint(&key_buf, "w{d}-{d}", .{ w, n });
    var sql_buf: [96]u8 = undefined;
    try db.begin();
    errdefer db.rollback() catch {};
    try db.exec(try std.fmt.bufPrintSentinel(&sql_buf, "insert into t values ('{s}', randomblob({d}))", .{ key, if (large) big_bytes else 300 }, 0));
    const view = try (try db.storeView(.vector, "vec")).vectors();
    try view.putVector("vec", key, .{ .f32 = &.{ @floatFromInt(w), @floatFromInt(n) } });
    for (0..extra_stores) |i| {
        // Bytes of this key and store alone: content addressing stores
        // them anew.
        var bytes: [big_bytes]u8 = undefined;
        var prng = std.Random.DefaultPrng.init(std.hash.Wyhash.hash(i, key));
        prng.random().bytes(&bytes);
        var name_buf: [16]u8 = undefined;
        _ = try (try (try db.storeView(.object, extraName(&name_buf, i))).objects()).putObject(&bytes);
    }
    try db.commit();
}

/// `a3Txn` while `other` holds the history's lock, so that the commit
/// cannot adopt a WAL generation it starts: the next copy does. `other` is
/// open since before the checkpoint that ended the last generation: an open
/// adopts too.
pub fn a3TxnUnadopted(db: *Database, other: *Database, w: usize, n: usize) !void {
    const history = other.cwal_conn.?.repl.?;
    try testing.expect(try history.lock(true));
    defer history.unlock();
    try a3Txn(db, w, n);
}

fn extraName(buf: *[16]u8, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, "o{d}", .{i + 1}) catch unreachable;
}

/// A writer process: its open (retried on Busy), its transactions (retried
/// on Busy or Conflict), and a TRUNCATE checkpoint every ten (the gate's
/// inline copy, or Busy at once). Busy is immediate, so a retry costs
/// microseconds while the holder's commit, checkpoint or copy can take tens
/// of milliseconds (F_FULLFSYNC on macOS): the retries are bounded by time,
/// with a short sleep, not by count.
fn a3Writer(path: [:0]const u8, w: usize) void {
    const deadline = monotonicMs() + a3_retry_ms;
    var db = while (true) {
        break open(path) catch |err| {
            if (err == error.Busy and monotonicMs() <= deadline) {
                sleepMs(1);
                continue;
            }
            std.debug.print("A3 writer {d}: open: {s}\n", .{ w, @errorName(err) });
            test_child.exit(10);
        };
    };
    for (0..a3_txns) |n| {
        while (true) {
            a3Txn(&db, w, n) catch |err| switch (err) {
                error.Busy, error.Conflict => {
                    if (monotonicMs() > deadline) {
                        std.debug.print("A3 writer {d}, transaction {d}: still {s} after {d} ms\n", .{ w, n, @errorName(err), a3_retry_ms });
                        test_child.exit(11);
                    }
                    sleepMs(1);
                    continue;
                },
                else => {
                    std.debug.print("A3 writer {d}, transaction {d}: {s}\n", .{ w, n, @errorName(err) });
                    test_child.exit(12);
                },
            };
            break;
        }
        if (n % 10 == 9) _ = db.checkpoint(.truncate) catch |err| if (err != error.Busy) test_child.exit(13);
    }
    db.deinit();
}

/// The cut's images, written out and opened with SQLite: each member
/// passes `integrity_check`, and main's rows and the store's vectors are
/// the same transactions (a cut is a state of both members at once).
/// Returns the number of transactions in the cut.
pub fn a3CheckCut(images: *Images, dir: []const u8) !u64 {
    var paths: [2][std.fs.max_path_bytes]u8 = undefined;
    const names = [2][]const u8{ "cut-main.db", "cut-vec.db" };
    var files: [2][:0]const u8 = undefined;
    for (0..2) |slot| {
        files[slot] = try testingDbPath(&paths[slot], dir, names[slot]);
        const bytes = try testing.allocator.dupe(u8, images.files[slot].items);
        defer testing.allocator.free(bytes);
        // A rollback-journal header, so SQLite reads the image alone.
        @memset(bytes[18..20], 1);
        try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = files[slot], .data = bytes });
    }
    var db = try sqlite.Database.openWithFlags(files[0], .read_only);
    defer db.deinit();
    var attach_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    try db.exec(try std.fmt.bufPrintSentinel(&attach_buf, "attach '{s}' as v", .{files[1]}, 0));
    try testing.expectEqualStrings("ok", try a3Text(&db, "pragma main.integrity_check"));
    try testing.expectEqualStrings("ok", try a3Text(&db, "pragma v.integrity_check"));
    const rows = try a3Int(&db, "select count(*) from t");
    try testing.expectEqual(rows, try a3Int(&db, "select count(*) from v._zova_vectors"));
    try testing.expectEqual(@as(u64, 0), try a3Int(&db, "select count(*) from t where x not in (select vector_id from v._zova_vectors)"));
    return rows;
}

var a3_text: [64]u8 = undefined;

fn a3Text(db: *sqlite.Database, sql: [:0]const u8) ![]const u8 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try testing.expectEqual(sqlite.Step.row, try stmt.step());
    const text = stmt.columnText(0);
    const n = @min(text.len, a3_text.len);
    @memcpy(a3_text[0..n], text[0..n]);
    return a3_text[0..n];
}

fn a3Int(db: *sqlite.Database, sql: [:0]const u8) !u64 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try testing.expectEqual(sqlite.Step.row, try stmt.step());
    return @intCast(stmt.columnInt64(0));
}

fn a3Producer(path: [:0]const u8) !void {
    var p = try replication.Producer.open(path, .{ .min_cut_interval_ms = 5 });
    try p.run();
}

test "A3: writer processes and a producer process: every cut is an atomic state of both members; the history replays to the files" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, true);

    // The producer, then the writers.
    var children: [a3_writers + 1]test_child.Child = undefined;
    var started: usize = 0;
    defer for (children[0..started]) |*child| child.kill();
    children[0] = try cwal_child.spawn(a3Producer, .{set.main}, .{});
    started = 1;
    for (0..a3_writers) |w| {
        children[1 + w] = try cwal_child.spawn(a3Writer, .{ set.main, w }, .{});
        started += 1;
    }

    var db = try open(set.main);
    defer db.deinit();
    const history_id = (try db.historyPosition()).history_id;
    var images: Images = .{};
    defer images.deinit();
    var applied: u64 = 0;
    var rows: u64 = 0;
    var running: usize = a3_writers;
    var exited: [a3_writers]bool = @splat(false);
    while (true) {
        // No gate, copy or cut ever breaks the history.
        try testing.expect(!(try db.replicationStatus(testing.allocator)).invalidated);
        const position = try db.historyPosition();
        try testing.expectEqualSlices(u8, &history_id, &position.history_id);
        while (applied < position.k) {
            applied += 1;
            const bytes = try db.readEnvelope(testing.allocator, history_id, applied);
            defer testing.allocator.free(bytes);
            _ = try images.apply(bytes, applied);
            const at = try a3CheckCut(&images, tmp.sub_path[0..]);
            // A later cut never loses a transaction.
            try testing.expect(at >= rows);
            rows = at;
        }
        if (running == 0) break;
        for (0..a3_writers) |w| {
            if (exited[w] or children[1 + w].running()) continue;
            try children[1 + w].finish();
            exited[w] = true;
            running -= 1;
        }
        sleepMs(2);
    }
    try testing.expect(applied > 3);

    // Stop the producer anywhere (a torn envelope past durable_k is
    // recovered), then one cut takes every committed transaction.
    children[0].kill();
    const last = try cut(&db);
    while (applied < last) {
        applied += 1;
        const bytes = try db.readEnvelope(testing.allocator, history_id, applied);
        defer testing.allocator.free(bytes);
        _ = try images.apply(bytes, applied);
        rows = try a3CheckCut(&images, tmp.sub_path[0..]);
    }
    try testing.expectEqual(@as(u64, a3_writers * a3_txns), rows);
    try testing.expect(!(try db.replicationStatus(testing.allocator)).invalidated);
    for ((try db.checkpoint(.truncate)).members()) |m| try testing.expect(!m.busy);
    try images.expectMatches(0, set.main);
    try images.expectMatches(1, set.store);
}

// ---------------------------------------------------------------------
// The place of the envelope read last (#948)
// ---------------------------------------------------------------------

const repl_history = if (cwal_set.available) @import("cwal/repl_history.zig") else struct {};

/// Envelope `k` as the set's segment files hold it.
fn storedEnvelope(main: []const u8, k: u64) ![]u8 {
    var first_k = k;
    const bytes = while (first_k > 0) : (first_k -= 1) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        break readFile(try segmentPath(&buf, main, first_k)) catch |err| if (err == error.FileNotFound) continue else return err;
    } else return error.FileNotFound;
    defer testing.allocator.free(bytes);
    var reader = try format.SegmentReader.init(bytes);
    while (true) switch (try reader.next()) {
        .envelope => |view| if (view.k == k) return testing.allocator.dupe(u8, view.bytes),
        .end, .torn => return error.FileNotFound,
    };
}

/// The durable bytes of the segment that holds envelope `k`: up to its end.
const Durable = struct {
    first_k: u64,
    bytes: []u8,

    fn read(main: []const u8, k: u64) !Durable {
        var first_k = k;
        while (first_k > 0) : (first_k -= 1) {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const all = readFile(try segmentPath(&buf, main, first_k)) catch |err| if (err == error.FileNotFound) continue else return err;
            defer testing.allocator.free(all);
            var reader = try format.SegmentReader.init(all);
            while (reader.next_k <= k) switch (try reader.next()) {
                .envelope => {},
                .end, .torn => return error.FileNotFound,
            };
            return .{ .first_k = first_k, .bytes = try testing.allocator.dupe(u8, all[0..reader.off]) };
        }
        return error.FileNotFound;
    }

    /// The segment still starts with them. Retention can remove it whole.
    fn expectKept(durable: *const Durable, main: []const u8) !void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const now = readFile(try segmentPath(&buf, main, durable.first_k)) catch |err| return if (err == error.FileNotFound) {} else err;
        defer testing.allocator.free(now);
        if (!std.mem.startsWith(u8, now, durable.bytes)) return error.DurableBytesLost;
    }
};

fn dieAtAppended(name: []const u8) void {
    if (std.mem.eql(u8, name, "repl-cut-appended")) cwal.test_delay.exitAt(name);
}

/// A child's body: exit code 0 once envelope k + 1 is appended to the segment
/// and not counted.
fn cutAndDie(main: [:0]const u8, rows: u32) !void {
    var db = try open(main);
    try insertRows(&db, rows);
    cwal.test_delay.point_hook = dieAtAppended;
    _ = try cut(&db);
    return error.PointNotReached;
}

fn insertRows(db: *Database, rows: u32) !void {
    var buf: [200]u8 = undefined;
    try db.exec(try std.fmt.bufPrintSentinel(&buf, "with recursive s(v) as (select 1 union all select v + 1 from s where v < {d}) insert into t select v, randomblob(300) from s", .{rows}, 0));
}

/// Two handles that cut and read one history, in a random order of steps.
const PlaceModel = struct {
    set: *Set,
    dbs: [2]Database,
    is_open: [2]bool = @splat(false),
    /// The envelope each handle read last in this history; 0: none.
    last: [2]u64 = @splat(0),
    /// The last envelope each handle cut in this history; 0: none.
    cut_k: [2]u64 = @splat(0),
    history_id: replication.HistoryId = undefined,
    /// The last cut, and what "s" has acknowledged.
    k: u64 = 0,
    acked: u64 = 0,

    fn openHandle(model: *PlaceModel, i: usize, rotate: u64) !void {
        model.dbs[i] = try open(model.set.main);
        model.is_open[i] = true;
        model.last[i] = 0;
        model.cut_k[i] = 0;
        model.dbs[i].cwal_conn.?.repl.?.rotate_bytes = rotate;
    }

    fn closeHandle(model: *PlaceModel, i: usize) void {
        if (model.is_open[i]) model.dbs[i].deinit();
        model.is_open[i] = false;
    }

    /// The new history, with every envelope kept from its start.
    fn begin(model: *PlaceModel) !void {
        model.history_id = (try model.dbs[0].historyPosition()).history_id;
        model.k = 0;
        model.acked = 0;
        model.last = @splat(0);
        model.cut_k = @splat(0);
        try model.ack(0);
    }

    fn ack(model: *PlaceModel, k: u64) !void {
        const at: replication.Position = .{ .history_id = model.history_id, .k = k };
        try model.dbs[0].acknowledge("s", at, at);
        model.acked = k;
    }

    fn cutBy(model: *PlaceModel, i: usize, rows: u32) !void {
        try insertRows(&model.dbs[i], rows);
        const durable: ?Durable = if (model.k == 0) null else try .read(model.set.main, model.k);
        defer if (durable) |d| testing.allocator.free(d.bytes);
        const before = if (cwal.hooks) repl_history.test_seeks else {};
        try testing.expectEqual(model.k + 1, try cut(&model.dbs[i]));
        if (durable) |*d| try d.expectKept(model.set.main);
        if (cwal.hooks) {
            // It walks over what the other handle cut, not over its own.
            if (model.cut_k[i] != 0) try testing.expect(repl_history.test_seeks.passed - before.passed <= model.k - model.cut_k[i]);
            try testing.expectEqual(before.again, repl_history.test_seeks.again);
        }
        model.k += 1;
        model.cut_k[i] = model.k;
    }

    /// A cut whose state store fails: before its write the envelope does not
    /// count, after it the envelope does.
    fn failCut(model: *PlaceModel, i: usize, rows: u32, written: bool) !void {
        try insertRows(&model.dbs[i], rows);
        const durable: ?Durable = if (model.k == 0) null else try .read(model.set.main, model.k);
        defer if (durable) |d| testing.allocator.free(d.bytes);
        const file = &model.dbs[i].cwal_conn.?.repl.?.file;
        if (written) file.fail_after = .state_written else file.fail_before_write = true;
        const got = cut(&model.dbs[i]);
        file.fail_after = null;
        file.fail_before_write = false;
        if (got) |_| return error.TestExpectedError else |_| {}
        if (durable) |*d| try d.expectKept(model.set.main);
        model.k = (try model.dbs[i].replicationStatus(testing.allocator)).last_k;
    }

    fn read(model: *PlaceModel, i: usize, k: u64) !void {
        const before = if (cwal.hooks) repl_history.test_seeks else {};
        const got = try model.dbs[i].readEnvelope(testing.allocator, model.history_id, k);
        defer testing.allocator.free(got);
        const want = try storedEnvelope(model.set.main, k);
        defer testing.allocator.free(want);
        try testing.expectEqualSlices(u8, want, got);
        if (cwal.hooks) {
            const in_order = model.last[i] != 0 and (k == model.last[i] or k == model.last[i] + 1);
            if (in_order) try testing.expectEqual(before.passed, repl_history.test_seeks.passed);
            try testing.expectEqual(before.again, repl_history.test_seeks.again);
        }
        model.last[i] = k;
    }

    fn run(model: *PlaceModel, seed: u64, step: *usize) !void {
        var random_state: std.Random.DefaultPrng = .init(seed);
        const random = random_state.random();
        const rotate = ([_]u64{ 1, 20_000, 64 << 20 })[seed % 3];
        for (0..2) |i| try model.openHandle(i, rotate);
        try model.begin();
        while (step.* < 90) : (step.* += 1) {
            const i = random.uintLessThan(usize, 2);
            switch (random.uintLessThan(u8, 34)) {
                0...8 => try model.cutBy(i, random.intRangeAtMost(u32, 1, 30)),
                // In order.
                9...22 => if (model.last[i] < model.k and model.last[i] >= model.acked) try model.read(i, model.last[i] + 1),
                // Forward, backward or again.
                23...26 => if (model.acked < model.k) try model.read(i, random.intRangeAtMost(u64, model.acked + 1, model.k)),
                27 => try model.ack(random.intRangeAtMost(u64, model.acked, model.k)),
                28, 29 => if (cwal.hooks) {
                    // The commit stays for the next cut, the envelope not.
                    var child = try cwal_child.spawn(cutAndDie, .{ model.set.main, random.intRangeAtMost(u32, 1, 30) }, .{});
                    try child.finish();
                    try testing.expectError(error.ReplicationEnvelopeNotReady, model.dbs[i].readEnvelope(testing.allocator, model.history_id, model.k + 1));
                },
                30, 31 => try model.failCut(i, random.intRangeAtMost(u32, 1, 30), random.boolean()),
                32 => {
                    model.closeHandle(i);
                    try model.openHandle(i, rotate);
                },
                else => {
                    // A new history starts at envelope 1 again, in a
                    // segment of the same name.
                    const old = model.history_id;
                    const cuts = model.k;
                    model.closeHandle(1);
                    try model.dbs[0].remintHistory();
                    try model.openHandle(1, rotate);
                    try model.begin();
                    try testing.expect(!std.mem.eql(u8, &old, &model.history_id));
                    try testing.expectError(error.ReplicationHistoryMismatch, model.dbs[0].readEnvelope(testing.allocator, old, 1));
                    // As many cuts as the old one had, so that the other
                    // handle's place in it has the same segment and k.
                    if (random.boolean()) for (0..@intCast(@min(cuts, 12))) |_| try model.cutBy(random.uintLessThan(usize, 2), 3);
                },
            }
        }
    }
};

fn randomPlaces(seed: u64, step: *usize) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, false);
    var model: PlaceModel = .{ .set = &set, .dbs = undefined };
    defer for (0..2) |i| model.closeHandle(i);
    try model.run(seed, step);
}

test "#948 reading envelopes in order walks past none, with cuts, retention, killed cuts, re-mints and opens by two handles between them" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (0..9) |seed| {
        var step: usize = 0;
        errdefer std.debug.print("#948 seed {d}, step {d}\n", .{ seed, step });
        try randomPlaces(seed, &step);
    }
}

test "#948 a cut walks over the envelopes of the other handle only, also after many of its own" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]u64{ 64 << 20, 20_000, 1 }) |rotate| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var set: Set = .{};
        try set.create(&tmp, false);
        var model: PlaceModel = .{ .set = &set, .dbs = undefined };
        defer for (0..2) |i| model.closeHandle(i);
        for (0..2) |i| try model.openHandle(i, rotate);
        try model.begin();
        // A read does not move the place of the last cut. `cutBy` checks.
        for ([_]usize{ 1, 1, 12, 1, 2, 9 }, 0..) |cuts, turn| {
            for (0..cuts) |_| try model.cutBy(turn % 2, 3);
            for (0..2) |i| try model.read(i, 1);
        }
        for (1..model.k + 1) |k| try model.read(0, k);
    }
}

/// Handle 0 cuts, handle 1 cuts after it, and handle 0's next cut goes on
/// from its place. `again`: whether it has to start over.
fn cutFromPlace(case: enum { same_segment, new_segment, new_history }, again: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, false);
    var model: PlaceModel = .{ .set = &set, .dbs = undefined };
    defer for (0..2) |i| model.closeHandle(i);
    try model.openHandle(0, 64 << 20);
    try model.begin();
    for (0..2) |_| try model.cutBy(0, 9);
    if (case == .new_history) {
        try model.dbs[0].remintHistory();
        try model.begin();
    }
    try model.openHandle(1, if (case == .new_segment) 1 else 64 << 20);
    for (0..4) |_| try model.cutBy(1, 2);
    const durable: Durable = try .read(set.main, model.k);
    defer testing.allocator.free(durable.bytes);

    try insertRows(&model.dbs[0], 5);
    const before = repl_history.test_seeks;
    const got = cut(&model.dbs[0]);
    try durable.expectKept(set.main);
    try testing.expectEqual(model.k + 1, try got);
    try testing.expectEqual(before.again + @intFromBool(again), repl_history.test_seeks.again);
    const mutate = cwal.fault.mutate;
    defer cwal.fault.mutate = mutate;
    cwal.fault.mutate = "";
    for (1..model.k + 2) |k| {
        const bytes = try model.dbs[0].readEnvelope(testing.allocator, model.history_id, k);
        testing.allocator.free(bytes);
    }
}

test "#948 a cut after another handle's cuts keeps every durable byte, also from a wrong place" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    defer cwal.fault.mutate = "";
    for ([_][]const u8{ "", "seek-cut-unchecked" }) |mutate| {
        cwal.fault.mutate = mutate;
        try cutFromPlace(.same_segment, false);
        try cutFromPlace(.new_segment, false);
        try cutFromPlace(.new_history, false);
    }
    cwal.fault.mutate = "seek-place-kept";
    try cutFromPlace(.same_segment, true);
    cwal.fault.mutate = "seek-place-other-segment";
    try cutFromPlace(.new_segment, true);
    cwal.fault.mutate = "seek-place-other-history";
    try cutFromPlace(.new_history, true);
    // The headers pass at the place before the right one. The check of the
    // whole envelope finds it; without it, the cut loses the last one.
    cwal.fault.mutate = "seek-place-kept,seek-place-unchecked";
    try cutFromPlace(.same_segment, true);
    cwal.fault.mutate = "seek-place-kept,seek-place-unchecked,seek-cut-unchecked";
    try testing.expectError(error.DurableBytesLost, cutFromPlace(.same_segment, true));
}

/// A handle that read envelope 4 of a segment of six finds envelope 5
/// changed. 5 and 6 have the same length.
fn changedEnvelopes() !void {
    const Change = enum { magic, version, length, k, history, page, other_envelope, cut_short, segment_header, before_version, before_length };
    for (std.enums.values(Change)) |change| {
        errdefer std.debug.print("#948 change {t}\n", .{change});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var set: Set = .{};
        try set.create(&tmp, false);
        var model: PlaceModel = .{ .set = &set, .dbs = undefined };
        defer for (0..2) |i| model.closeHandle(i);
        try model.openHandle(0, 64 << 20);
        try model.begin();
        for (0..2) |_| try model.cutBy(0, 30);
        for (0..4) |_| {
            try model.dbs[0].exec("update t set x = x + 1 where rowid = 1");
            model.k += 1;
            try testing.expectEqual(model.k, try cut(&model.dbs[0]));
        }
        var at: usize = format.segment_header_len;
        for (1..5) |k| {
            const bytes = try storedEnvelope(set.main, k);
            defer testing.allocator.free(bytes);
            at += bytes.len;
        }
        const next = try storedEnvelope(set.main, 5);
        defer testing.allocator.free(next);
        const last = try storedEnvelope(set.main, 6);
        defer testing.allocator.free(last);
        try testing.expectEqual(next.len, last.len);

        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try segmentPath(&buf, set.main, 1);
        const whole = try readFile(path);
        defer testing.allocator.free(whole);
        const changed = try testing.allocator.dupe(u8, whole);
        defer testing.allocator.free(changed);
        switch (change) {
            .magic => changed[at] ^= 1,
            .version => changed[at + 4] ^= 1,
            .length => changed[at + 8] ^= 1,
            .k => changed[at + 32] ^= 1,
            .history => changed[at + 16] ^= 1,
            .page => changed[at + next.len - 50] ^= 1,
            .other_envelope => @memcpy(changed[at..][0..last.len], last),
            .cut_short => {},
            .segment_header => changed[20] ^= 1,
            // Envelope 1, and with its damage the next one too: the walk from
            // the segment's start has the say.
            .before_version => {
                changed[format.segment_header_len + 4] ^= 1;
                changed[at] ^= 1;
            },
            .before_length => {
                changed[format.segment_header_len + 8] ^= 1;
                changed[at + 4] ^= 1;
            },
        }
        const src = model.dbs[0].cwal_conn.?.repl.?;
        try model.read(0, 4);
        try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = if (change == .cut_short) changed[0 .. at + next.len - 1] else changed });
        // What a handle without a place gets, twice what one with it gets.
        const place = src.sent_place;
        src.sent_place = .{};
        const fresh = model.dbs[0].readEnvelope(testing.allocator, model.history_id, 5);
        if (fresh) |bytes| testing.allocator.free(bytes) else |_| {}
        const want: anyerror = switch (change) {
            .version, .before_version => error.UnsupportedZovaVersion,
            else => error.ReplicationFormatCorrupt,
        };
        try testing.expectError(want, fresh);
        src.sent_place = place;
        for (0..2) |_| {
            const got = model.dbs[0].readEnvelope(testing.allocator, model.history_id, 5);
            if (got) |bytes| testing.allocator.free(bytes) else |_| {}
            try testing.expectError(want, got);
        }
        try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = whole });
        for ([_]u64{ 5, 6 }) |k| try model.read(0, k);
    }
}

test "#948 an envelope changed on disk gives the error that a walk from the segment's start gives" {
    if (!cwal_set.available) return error.SkipZigTest;
    try changedEnvelopes();
}

test "#948 each wrong place is found" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    defer cwal.fault.mutate = "";
    for ([_][]const u8{ "seek-place-kept", "seek-place-other-segment", "seek-place-other-history" }) |name| {
        cwal.fault.mutate = name;
        for (0..9) |seed| {
            var step: usize = 0;
            randomPlaces(seed, &step) catch break;
        } else {
            std.debug.print("{s}: not found\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
    cwal.fault.mutate = "seek-place-unchecked";
    if (changedEnvelopes()) |_| return error.TestUnexpectedResult else |_| {}
}

// ---------------------------------------------------------------------
// Lengths in a damaged segment (#951)
// ---------------------------------------------------------------------

/// A set with envelopes 1 to 4 in one segment, and where each starts.
const Lengths = struct {
    set: Set = .{},
    path_buffer: [std.fs.max_path_bytes]u8 = undefined,
    path: []const u8 = undefined,
    history_id: replication.HistoryId = undefined,
    /// The segment's bytes, undamaged.
    whole: []u8 = undefined,
    /// Index k: where envelope k starts; 5: the segment's end.
    at: [6]usize = @splat(0),

    fn create(self: *Lengths, tmp: *std.testing.TmpDir) !void {
        try self.set.create(tmp, false);
        {
            var db = try open(self.set.main);
            defer db.deinit();
            self.history_id = (try db.historyPosition()).history_id;
            const zero: replication.Position = .{ .history_id = self.history_id, .k = 0 };
            try db.acknowledge("all", zero, zero);
            for (1..5) |k| {
                try insertRows(&db, 9);
                try testing.expectEqual(@as(u64, k), try cut(&db));
            }
        }
        self.at[1] = format.segment_header_len;
        for (1..5) |k| {
            const bytes = try storedEnvelope(self.set.main, k);
            defer testing.allocator.free(bytes);
            self.at[k + 1] = self.at[k] + bytes.len;
        }
        self.path = try segmentPath(&self.path_buffer, self.set.main, 1);
        self.whole = try readFile(self.path);
        errdefer testing.allocator.free(self.whole);
        try testing.expectEqual(self.at[5], self.whole.len);
    }

    fn write(self: *const Lengths, bytes: []const u8) !void {
        try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = self.path, .data = bytes });
    }

    /// Lengths of envelope `k` that go past the segment's end.
    fn tooLong(self: *const Lengths, k: usize) [6]u64 {
        const len = self.at[k + 1] - self.at[k];
        const room = self.whole.len - self.at[k];
        return .{ len | 21 << 32, room + 1, 1 << 40, 1 << 63, std.math.maxInt(u64) - self.at[k], std.math.maxInt(u64) };
    }
};

/// The read gives `want`, with no more memory than the segment has bytes.
fn expectReadFails(lengths: *const Lengths, db: *Database, k: u64, want: anyerror) !void {
    const memory = try testing.allocator.alloc(u8, lengths.whole.len);
    defer testing.allocator.free(memory);
    var fixed: std.heap.FixedBufferAllocator = .init(memory);
    try testing.expectError(want, db.readEnvelope(fixed.allocator(), lengths.history_id, k));
}

test "#951 an envelope's length past the segment's end is found before memory is asked for, by a read of it or past it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var lengths: Lengths = .{};
    try lengths.create(&tmp);
    defer testing.allocator.free(lengths.whole);
    for (1..5) |k| for (lengths.tooLong(k)) |len| {
        errdefer std.debug.print("^ envelope {d}, length {d}\n", .{ k, len });
        // One handle goes on from the envelope before, one from the start.
        var placed = try open(lengths.set.main);
        defer placed.deinit();
        if (k > 1) testing.allocator.free(try placed.readEnvelope(testing.allocator, lengths.history_id, k - 1));
        var fresh = try open(lengths.set.main);
        defer fresh.deinit();
        const damaged = try testing.allocator.dupe(u8, lengths.whole);
        defer testing.allocator.free(damaged);
        std.mem.writeInt(u64, damaged[lengths.at[k] + 8 ..][0..8], len, .little);
        try lengths.write(damaged);
        for ([_]*Database{ &placed, &fresh }) |db| for (k..5) |read| {
            try expectReadFails(&lengths, db, read, error.ReplicationFormatCorrupt);
        };
        try lengths.write(lengths.whole);
        for ([_]*Database{ &placed, &fresh }) |db| testing.allocator.free(try db.readEnvelope(testing.allocator, lengths.history_id, 4));
    };
}

test "#951 a length in the last envelope that does not fit refuses the cut and the token after it, and changes no byte of the segment" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var lengths: Lengths = .{};
    try lengths.create(&tmp);
    defer testing.allocator.free(lengths.whole);
    const entry = lengths.at[4] + format.envelope_header_len;
    const Damage = struct { at: usize, bytes: [8]u8 };
    var damages: [9]Damage = undefined;
    for (lengths.tooLong(4), 0..) |len, i| damages[i] = .{ .at = lengths.at[4] + 8, .bytes = @bitCast(std.mem.nativeToLittle(u64, len)) };
    // The entry's page size and page count: an entry longer than the
    // envelope, also one longer than 64 bits can say.
    damages[6] = .{ .at = entry + 48, .bytes = .{ 0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0 } };
    damages[7] = .{ .at = entry + 48, .bytes = .{ 0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0 } };
    damages[8] = .{ .at = entry + 8, .bytes = .{ 0xff, 0xff, 0xff, 0xff } ++ lengths.whole[entry + 12 ..][0..4].* };
    for (damages, 0..) |damage, i| {
        errdefer std.debug.print("^ damage {d}\n", .{i});
        const damaged = try testing.allocator.dupe(u8, lengths.whole);
        defer testing.allocator.free(damaged);
        damaged[damage.at..][0..8].* = damage.bytes;
        if (i == 7) @memset(damaged[entry + 8 ..][0..4], 0xff);
        try lengths.write(damaged);
        var db = try open(lengths.set.main);
        defer db.deinit();
        try testing.expectError(error.ReplicationFormatCorrupt, db.commitToken());
        try testing.expectError(error.ReplicationFormatCorrupt, cut(&db));
        const now = try readFile(lengths.path);
        defer testing.allocator.free(now);
        try testing.expectEqualSlices(u8, damaged, now);
        try lengths.write(lengths.whole);
        _ = try db.commitToken();
    }
    // Undamaged again, the history goes on.
    var db = try open(lengths.set.main);
    defer db.deinit();
    try insertRows(&db, 3);
    try testing.expectEqual(@as(u64, 5), try cut(&db));
    for (1..6) |k| testing.allocator.free(try db.readEnvelope(testing.allocator, lengths.history_id, k));
}

// ---------------------------------------------------------------------
// The newest copy of the state is damaged (#950)
// ---------------------------------------------------------------------

const export_fx = @import("replication_export_tests.zig");

/// Damage the slot that holds the state of `main`'s source history.
fn damageNewestState(main: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}-repl/state", .{main});
    const bytes = try readFile(path);
    defer testing.allocator.free(bytes);
    const before = try repl_state.decodeFile(bytes[0..repl_state.file_len]);
    bytes[@as(usize, before.index) * repl_state.slot_len + 200] ^= 1;
    const after = try repl_state.decodeFile(bytes[0..repl_state.file_len]);
    try testing.expectEqual(before.decoded.seq - 1, after.decoded.seq);
    try testing.expectEqual(@as(u64, 3), before.decoded.state.durable_k);
    try testing.expectEqual(@as(u64, 2), after.decoded.state.durable_k);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = bytes });
}

/// Who cuts after the damage.
const Cutter = enum { same_handle, other_handle, after_reopen };

/// Envelope 3 went to a standby; the state that counted it is damaged.
/// Number 3 never names other content, and the standby never holds data
/// that the source did not have.
fn damagedState(cutter: Cutter) !void {
    errdefer std.debug.print("^ cut by {t}\n", .{cutter});
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: export_fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var one = try open(set.main);
    defer one.deinit();
    var two = try open(set.main);
    defer two.deinit();
    const id = (try one.historyPosition()).history_id;
    const zero: replication.Position = .{ .history_id = id, .k = 0 };
    try one.acknowledge("all", zero, zero);
    try export_fx.write(&one, 0);
    _ = try one.exportBootstrap(set.bootstrap, null);
    try replication.Standby.create(set.standby, set.bootstrap);
    var standby = try replication.Standby.open(testing.allocator, set.standby);
    defer standby.close();
    for (1..3) |round| {
        try export_fx.write(&one, round);
        try testing.expectEqual(@as(u64, round + 1), try cut(&one));
    }
    try export_fx.follow(&one, &standby);
    const sent = try storedEnvelope(set.main, 3);
    defer testing.allocator.free(sent);

    try damageNewestState(set.main);
    if (cutter == .after_reopen) {
        one.deinit();
        two.deinit();
        one = try open(set.main);
        two = try open(set.main);
    }
    for ([_]*Database{ if (cutter == .other_handle) &two else &one, &one, &two }, 3..) |db, round| {
        try export_fx.write(db, round);
        if (cut(db)) |k| {
            if (k <= 3) {
                std.debug.print("number {d} was given out again\n", .{k});
                return error.NumberGivenTwice;
            }
        } else |_| {}
    }
    for ([_]*Database{ &one, &two }) |db| {
        const now = db.readEnvelope(testing.allocator, id, 3) catch continue;
        defer testing.allocator.free(now);
        try testing.expectEqualSlices(u8, sent, now);
    }
}

test "#950 after damage to the newest state no cut number is given out twice, by the same handle" {
    if (!cwal_set.available) return error.SkipZigTest;
    try damagedState(.same_handle);
}

test "#950 after damage to the newest state no cut number is given out twice, by another handle" {
    if (!cwal_set.available) return error.SkipZigTest;
    try damagedState(.other_handle);
}

test "#950 after damage to the newest state no cut number is given out twice, after every handle closed" {
    if (!cwal_set.available) return error.SkipZigTest;
    try damagedState(.after_reopen);
}

test "#963 a cut after an envelope whose entry is damaged fails, and the standby keeps the source's data" {
    if (!cwal_set.available) return error.SkipZigTest;
    // The entry's database size in pages, and its count of records.
    for ([_]usize{ 12, 40 }) |field| {
        errdefer std.debug.print("^ entry field at {d}\n", .{field});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var set: export_fx.Set = .{};
        try set.create(tmp.sub_path[0..]);
        var one = try open(set.main);
        defer one.deinit();
        const id = (try one.historyPosition()).history_id;
        const zero: replication.Position = .{ .history_id = id, .k = 0 };
        try one.acknowledge("all", zero, zero);
        try export_fx.write(&one, 0);
        _ = try one.exportBootstrap(set.bootstrap, null);
        try replication.Standby.create(set.standby, set.bootstrap);
        var standby = try replication.Standby.open(testing.allocator, set.standby);
        defer standby.close();
        try export_fx.write(&one, 1);
        try testing.expectEqual(@as(u64, 2), try cut(&one));
        try export_fx.follow(&one, &standby);
        const first = try storedEnvelope(set.main, 1);
        defer testing.allocator.free(first);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try segmentPath(&buf, set.main, 1);
        const whole = try readFile(path);
        defer testing.allocator.free(whole);
        const damaged = try testing.allocator.dupe(u8, whole);
        defer testing.allocator.free(damaged);
        const at = format.segment_header_len + first.len + format.envelope_header_len + field;
        const old = std.mem.readInt(u32, whole[at..][0..4], .little);
        std.mem.writeInt(u32, damaged[at..][0..4], if (field == 12) 3 else old + 5, .little);
        try export_fx.write(&one, 2);
        try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = damaged });
        var two = try open(set.main);
        defer two.deinit();
        try testing.expectError(error.ReplicationFormatCorrupt, cut(&two));
        // The commits are kept, and the undamaged envelope goes on.
        try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = whole });
        try testing.expectEqual(@as(u64, 3), try cut(&two));
        try export_fx.follow(&two, &standby);
        try export_fx.expectSame(&two, set.standby, 3);
    }
}
