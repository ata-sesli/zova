//! Source history (#360, part 1): each member's committed WAL frames are
//! copied into its archive before SQLite may restart, truncate or delete
//! the WAL; the gate, the immediate Busy of a refused checkpoint (F16), the
//! last-close rule, generation adoption and discontinuity detection. Each
//! history is checked by offline replay: the archive applied to the
//! database file taken when the history started gives main's file.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal_set = @import("database/cwal_set.zig");
const repl_state = if (cwal_set.available) @import("cwal/repl_state.zig") else struct {};
const repl_source = if (cwal_set.available) @import("cwal/repl_source.zig") else struct {};
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const Database = zova.Database;

const history = [16]u8{ 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff };

fn execRaw(path: [:0]const u8, sql: [:0]const u8) !void {
    var raw = try sqlite.Database.open(path);
    defer raw.deinit();
    try raw.exec(sql);
}

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn readFile(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io(), path, testing.allocator, .unlimited);
}

/// A replication-enabled set: main with table `t`, the node state, an
/// adopted history id and the state file, then main's database file as the
/// history starts (`base`, owned by the caller).
pub const Set = struct {
    buffers: [2][std.fs.max_path_bytes]u8 = undefined,
    main: [:0]const u8 = undefined,
    archive: []const u8 = undefined,
    base: []u8 = &.{},

    pub fn create(self: *Set, tmp: *std.testing.TmpDir) !void {
        self.main = try testingDbPath(&self.buffers[0], tmp.sub_path[0..], "main.zova");
        self.archive = try std.fmt.bufPrint(&self.buffers[1], "{s}-repl/archive-0", .{self.main});
        {
            var db = try Database.create(self.main);
            defer db.deinit();
            try db.exec("create table t(x, y)");
            // Enabling ends at the state file's creation (#359); no stream
            // is started yet.
            try db.enableReplication(.{});
        }
        // The open finishes the enable (every member absent, no envelope
        // yet): `replStart`.
        var db = try open(self.main);
        defer db.deinit();
        try testing.expectEqual(repl_state.MemberStatus.streaming, (try loadState(self.main)).members[0].status);
        // Main's file now holds everything before the history's start.
        try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
        self.base = try readFile(self.main);
    }

    pub fn deinit(self: *Set) void {
        testing.allocator.free(self.base);
    }

    /// Apply the archive to `base` and compare the result with main's
    /// database file (whose WAL must be checkpointed).
    fn expectReplayMatches(self: *Set) !void {
        const archive = try readFile(self.archive);
        defer testing.allocator.free(archive);
        const replayed = try replay(self.base, archive);
        defer testing.allocator.free(replayed);
        const actual = try readFile(self.main);
        defer testing.allocator.free(actual);
        // P3 (#359) keeps page-1 bytes 18/19 at 3 in main's file (and in
        // `base`); the WAL frames, and so the archive, hold SQLite's 2.
        try testing.expectEqualSlices(u8, &.{ 3, 3 }, actual[18..20]);
        for ([_][]u8{ actual, replayed }) |file| @memset(file[18..20], 2);
        try testing.expectEqual(actual.len, replayed.len);
        try testing.expect(std.mem.eql(u8, actual, replayed));
    }
};

pub fn open(path: [:0]const u8) !Database {
    return Database.openWithOptions(path, .{ .busy_timeout_ms = 5000 });
}

/// The E3 offline replay: each record's page in archive order, the file
/// cut to the last commit record's size.
fn replay(base: []const u8, archive: []const u8) ![]u8 {
    try testing.expectEqualSlices(u8, repl_source.archive_magic, archive[0..8]);
    const page_size = std.mem.readInt(u32, archive[20..24], .little);
    const rec_len = repl_source.record_header_len + page_size;
    try testing.expectEqual(@as(usize, 0), (archive.len - repl_source.archive_header_len) % rec_len);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    try out.appendSlice(testing.allocator, base);
    var at: usize = repl_source.archive_header_len;
    var last_frame: u32 = 0;
    while (at < archive.len) : (at += rec_len) {
        const rec = archive[at..][0..rec_len];
        var crc = std.hash.crc.@"CRC-32/ISCSI".init();
        crc.update(rec[0..20]);
        crc.update(rec[repl_source.record_header_len..]);
        try testing.expectEqual(crc.final(), std.mem.readInt(u32, rec[20..24], .little));
        const frame = std.mem.readInt(u32, rec[8..12], .little);
        try testing.expect(frame != 0);
        last_frame = frame;
        const pgno = std.mem.readInt(u32, rec[12..16], .little);
        const end = @as(usize, pgno) * page_size;
        if (out.items.len < end) try out.appendNTimes(testing.allocator, 0, end - out.items.len);
        @memcpy(out.items[end - page_size .. end], rec[repl_source.record_header_len..]);
        const db_size = std.mem.readInt(u32, rec[16..20], .little);
        if (db_size != 0) out.shrinkRetainingCapacity(@as(usize, db_size) * page_size);
    }
    return out.toOwnedSlice(testing.allocator);
}

pub fn loadState(path: [:0]const u8) !repl_state.State {
    var file = try repl_state.File.open(path);
    defer file.close();
    _ = try file.lock(true);
    defer file.unlock();
    return file.load();
}

pub fn insertRows(db: *Database, first: usize, n: usize) !void {
    var buf: [128]u8 = undefined;
    for (first..first + n) |i| {
        const sql = try std.fmt.bufPrintSentinel(&buf, "insert into t values ({d}, zeroblob(3000))", .{i}, 0);
        try db.exec(sql);
    }
}

fn elapsedMs(start: std.Io.Timestamp) i64 {
    return @intCast(@divTrunc(start.durationTo(std.Io.Clock.awake.now(io())).toNanoseconds(), std.time.ns_per_ms));
}

test "a truncate checkpoint copies every committed frame first; the archive replays to main" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    defer set.deinit();

    var db = try open(set.main);
    defer db.deinit();
    try insertRows(&db, 0, 20);
    try db.exec("update t set x = x + 100 where x < 5");
    try db.exec("delete from t where x > 15");
    try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
    const state = try loadState(set.main);
    try testing.expect(state.invalidation == null);
    const m = state.members[0];
    try testing.expectEqual(repl_state.MemberStatus.streaming, m.status);
    try testing.expectEqual(repl_state.SealKind.restart, m.seal);
    try testing.expect(m.cumulative >= 22);
    try set.expectReplayMatches();

    // The next generation continues the history.
    try insertRows(&db, 100, 5);
    try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
    const after = try loadState(set.main);
    try testing.expect(after.invalidation == null);
    try testing.expect(after.members[0].generation > m.generation);
    try testing.expect(after.members[0].cumulative > m.cumulative);
    try set.expectReplayMatches();
}

test "a restart checkpoint whose copy fails returns busy at once and keeps the frames" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    defer set.deinit();

    var db = try open(set.main);
    defer db.deinit();
    try insertRows(&db, 0, 10);
    const before = try loadState(set.main);
    db.cwal_conn.?.repl.?.fail_copy = true;
    const start = std.Io.Clock.awake.now(io());
    const refused = (try db.checkpoint(.truncate)).members()[0];
    // F16: refused before SQLite is called, not after the 5 s busy timeout.
    try testing.expect(refused.busy);
    try testing.expect(elapsedMs(start) < 1000);
    const state = try loadState(set.main);
    try testing.expectEqual(before.members[0].cumulative, state.members[0].cumulative);
    try testing.expect(!sealedNow(state.members[0]));
    try testing.expect(state.invalidation == null);

    // The frames are still there: the next checkpoint copies them all.
    try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
    try testing.expect((try loadState(set.main)).members[0].cumulative > before.members[0].cumulative);
    try set.expectReplayMatches();
}

test "a writer does not restart a checkpointed WAL while its frames are uncopied" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    defer set.deinit();

    var db = try open(set.main);
    defer db.deinit();
    try insertRows(&db, 0, 10);
    // Backfill everything: SQLite's next writer would restart the WAL
    // (read-slot range lock), dropping the uncopied frames.
    try testing.expect(!(try db.checkpoint(.full)).members()[0].busy);
    try insertRows(&db, 10, 10);
    try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
    const state = try loadState(set.main);
    try testing.expect(state.invalidation == null);
    try set.expectReplayMatches();
}

test "the last close copies every frame before SQLite deletes the WAL; a failed copy keeps it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    defer set.deinit();

    {
        var db = try open(set.main);
        defer db.deinit();
        try insertRows(&db, 0, 10);
    }
    const closed = try loadState(set.main);
    try testing.expect(closed.invalidation == null);
    try testing.expectEqual(repl_state.SealKind.delete, closed.members[0].seal);
    try set.expectReplayMatches();

    // A new WAL after the delete: the next generation, adopted.
    {
        var db = try open(set.main);
        defer db.deinit();
        try insertRows(&db, 10, 5);
        db.cwal_conn.?.repl.?.fail_copy = true;
    }
    const kept = try loadState(set.main);
    try testing.expect(kept.invalidation == null);
    try testing.expect(kept.members[0].generation > closed.members[0].generation);
    try testing.expectEqual(closed.members[0].cumulative, kept.members[0].cumulative);
    {
        var db = try open(set.main);
        defer db.deinit();
        try testing.expectEqual(@as(i64, 15), try countRows(&db));
    }
    const done = try loadState(set.main);
    try testing.expect(done.invalidation == null);
    try testing.expect(done.members[0].cumulative > kept.members[0].cumulative);
    try set.expectReplayMatches();
}

/// A seal of the member's current generation (one of the previous
/// generation's stays until a later one replaces it).
fn sealedNow(m: repl_state.Member) bool {
    return m.seal != .none and std.mem.eql(u8, &m.seal_salts, &m.salts);
}

fn countRows(db: *Database) !i64 {
    return @import("zova_test_support.zig").testingCount(db, "select count(*) from t");
}

test "an enable interrupted before the streams started is finished by the next open" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    defer set.deinit();

    var db = try open(set.main);
    defer db.deinit();
    try insertRows(&db, 0, 1);
    try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
    const archive = try readFile(set.archive);
    defer testing.allocator.free(archive);
    try testing.expect(archive.len > repl_source.archive_header_len);
    try set.expectReplayMatches();
}

test "an open never starts an absent member once the history has begun" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    defer set.deinit();

    // The history has an envelope; main's stream ended (as a removed
    // member's would).
    {
        var file = try repl_state.File.open(set.main);
        defer file.close();
        _ = try file.lock(true);
        defer file.unlock();
        var state = try file.load();
        state.durable_k = 1;
        state.members[0] = .{};
        try file.store(&state, &.{});
    }
    var db = try open(set.main);
    defer db.deinit();
    try testing.expectEqual(repl_state.MemberStatus.absent, (try loadState(set.main)).members[0].status);
}

test "a set without replication, or not yet started, has no history source" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "plain.zova");
    {
        var db = try Database.create(path);
        defer db.deinit();
        try testing.expect(db.cwal_conn.?.repl == null);
    }
    // A history id in main alone does not enable replication: the node
    // state does (#402).
    try execRaw(path, "insert into _zova_meta (key, value) values ('history_id', '00112233445566778899aabbccddeeff'); " ++
        "pragma wal_checkpoint(truncate)");
    var db = try open(path);
    defer db.deinit();
    try testing.expect(db.cwal_conn.?.repl == null);
    try testing.expectError(error.ProtocolViolation, db.cwal_conn.?.replStart());
}

// ---------------------------------------------------------------------
// The engine over a synthetic WAL: generations, seals and discontinuity.
// ---------------------------------------------------------------------

const page = 512;

/// A WAL in memory: frames with given salts, page numbers and commit sizes.
const FakeWal = struct {
    bytes: [32 + 16 * (24 + page)]u8 = @splat(0),
    frames: u32 = 0,

    /// Start over in a new generation (a restart: frames are overwritten).
    fn restart(self: *FakeWal) void {
        self.frames = 0;
    }

    fn append(self: *FakeWal, salts: [8]u8, pgno: u32, db_size: u32) void {
        self.frames += 1;
        const at: usize = @intCast(repl_source.frameOffset(self.frames, page));
        std.mem.writeInt(u32, self.bytes[at..][0..4], pgno, .big);
        std.mem.writeInt(u32, self.bytes[at + 4 ..][0..4], db_size, .big);
        @memcpy(self.bytes[at + 8 ..][0..8], &salts);
        std.mem.writeInt(u64, self.bytes[at + 16 ..][0..8], 0x1000 + @as(u64, self.frames), .little);
        @memset(self.bytes[at + 24 ..][0..page], @truncate(self.frames *% 37 +% pgno));
    }

    fn reader(self: *FakeWal) repl_source.WalReader {
        return .{ .ctx = self, .read = read };
    }

    fn read(ctx: *anyopaque, buf: []u8, offset: u64) bool {
        const self: *FakeWal = @ptrCast(@alignCast(ctx));
        if (offset + buf.len > self.bytes.len) return false;
        @memcpy(buf, self.bytes[@intCast(offset)..][0..buf.len]);
        return true;
    }

    fn live(self: *const FakeWal, salts: [8]u8) repl_source.Live {
        return .{ .salts = salts, .mx = self.frames, .page_size = page };
    }
};

const s1 = [8]u8{ 1, 0, 0, 0, 0x5a, 0x17, 0xc3, 0x88 };
const s2 = [8]u8{ 2, 0, 0, 0, 0x09, 0x41, 0x7e, 0xd2 };

/// A state file and a `Source` for a main path with no database (the
/// engine never opens main).
const Engine = struct {
    buffer: [std.fs.max_path_bytes]u8 = undefined,
    path: [:0]const u8 = undefined,
    shared: repl_source.Shared = std.mem.zeroes(repl_source.Shared),
    src: *repl_source.Source = undefined,

    fn init(self: *Engine, tmp: *std.testing.TmpDir, start: repl_source.Live) !void {
        self.path = try testingDbPath(&self.buffer, tmp.sub_path[0..], "engine.zova");
        try repl_state.File.create(self.path, &.{ .history_id = history });
        self.src = (try repl_source.Source.open(self.path, &self.shared)).?;
        var starts: [repl_source.max_members]?repl_source.Source.Start = @splat(null);
        starts[0] = .{ .live = start, .page_size = page };
        try self.src.startMembers(&starts);
    }

    fn deinit(self: *Engine) void {
        self.src.close();
    }

    fn copy(self: *Engine, live: repl_source.Live, wal: *FakeWal) !void {
        _ = try self.src.lock(true);
        defer self.src.unlock();
        try self.src.copy(0, live, wal.reader());
    }
};

test "a generation that ended at a seal is followed by the next one" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wal: FakeWal = .{};
    var engine: Engine = .{};
    try engine.init(&tmp, wal.live(s1));
    defer engine.deinit();

    for (1..4) |i| wal.append(s1, @intCast(i), if (i == 3) 3 else 0);
    engine.src.postCommit(0, wal.live(s1));
    // Frames uncopied: the gate refuses; after the copy it seals.
    try testing.expect(!engine.src.gate(0, wal.live(s1)));
    try engine.copy(wal.live(s1), &wal);
    try testing.expect(engine.src.gate(0, wal.live(s1)));
    const sealed = (try loadState(engine.path)).members[0];
    try testing.expectEqual(repl_state.SealKind.restart, sealed.seal);
    try testing.expectEqual(@as(u32, 3), sealed.seal_frame);

    wal.restart();
    wal.append(s2, 4, 4);
    engine.src.postCommit(0, wal.live(s2));
    const next = (try loadState(engine.path)).members[0];
    try testing.expectEqual(sealed.generation + 1, next.generation);
    try testing.expectEqualSlices(u8, &s2, &next.salts);
    try testing.expectEqual(@as(u32, 0), next.frame);
    try engine.copy(wal.live(s2), &wal);
    const copied = (try loadState(engine.path)).members[0];
    try testing.expectEqual(@as(u64, 4), copied.cumulative);
    try testing.expect((try loadState(engine.path)).invalidation == null);
}

test "frames committed but never copied, then gone, are a durable discontinuity" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wal: FakeWal = .{};
    var engine: Engine = .{};
    try engine.init(&tmp, wal.live(s1));
    defer engine.deinit();

    for (1..4) |i| wal.append(s1, @intCast(i), if (i == 3) 3 else 0);
    // Only observed (the post-commit watermark), never copied.
    engine.src.postCommit(0, wal.live(s1));
    // A restart nobody gated.
    wal.restart();
    wal.append(s2, 1, 3);
    try testing.expectError(error.ReplicationHistoryDiscontinuity, engine.copy(wal.live(s2), &wal));
    const state = try loadState(engine.path);
    try testing.expectEqual(repl_state.InvalidationReason.discontinuity, state.invalidation.?.reason);
    try testing.expectEqual(@as(u32, 0), state.invalidation.?.slot);
    try testing.expectError(error.ReplicationHistoryDiscontinuity, engine.src.check());
    // An invalid history no longer holds the WAL back.
    try testing.expect(engine.src.gate(0, wal.live(s2)));
}

test "a WAL shorter than the copied frames is a discontinuity unless it still holds them" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wal: FakeWal = .{};
    var engine: Engine = .{};
    try engine.init(&tmp, wal.live(s1));
    defer engine.deinit();

    for (1..5) |i| wal.append(s1, @intCast(i), if (i == 4) 4 else 0);
    try engine.copy(wal.live(s1), &wal);
    // A live header behind the copy whose frames are intact in the file
    // (a wal-index rebuilt from an older header): no change.
    var behind = wal.live(s1);
    behind.mx = 2;
    try engine.copy(behind, &wal);
    try testing.expect((try loadState(engine.path)).invalidation == null);
    // The copied frames overwritten in place: lost.
    const at: usize = @intCast(repl_source.frameOffset(4, page));
    wal.bytes[at + 16] ^= 0xff;
    try testing.expectError(error.ReplicationHistoryDiscontinuity, engine.copy(behind, &wal));
}

test "a sealed generation the WAL returns to resumes from its seal" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wal: FakeWal = .{};
    var engine: Engine = .{};
    try engine.init(&tmp, wal.live(s1));
    defer engine.deinit();

    for (1..4) |i| wal.append(s1, @intCast(i), if (i == 3) 3 else 0);
    try engine.copy(wal.live(s1), &wal);
    try testing.expect(engine.src.gate(0, wal.live(s1)));
    const sealed = (try loadState(engine.path)).members[0];
    // The restarted header (new salts, no frames) is seen and adopted...
    engine.src.postCommit(0, .{ .salts = s2, .mx = 0, .page_size = page });
    try testing.expectEqualSlices(u8, &s2, &(try loadState(engine.path)).members[0].salts);
    // ...then the wal-index is rebuilt from the WAL file, which still
    // holds the sealed generation, and a commit follows it.
    wal.append(s1, 4, 4);
    try engine.copy(wal.live(s1), &wal);
    const state = try loadState(engine.path);
    try testing.expect(state.invalidation == null);
    try testing.expectEqualSlices(u8, &s1, &state.members[0].salts);
    try testing.expectEqual(sealed.generation + 2, state.members[0].generation);
    try testing.expectEqual(@as(u32, 4), state.members[0].frame);
    try testing.expectEqual(@as(u64, 4), state.members[0].cumulative);
}

/// M1 finding 1 (#360): two I/O failures, then the last close and a
/// reopen. A copied, sealed generation; a writer's restart of the header
/// whose first frame write fails (an empty generation while the file still
/// holds the sealed one); a close rule that seals with every WAL kept
/// (another member's copy failed); a reopen whose wal-index, rebuilt from
/// the file, is the sealed generation again. The archive must hold each
/// committed frame once, in order, and replay to the committed pages.
/// `mutate` overwrites the sealed generation's seal with the empty one's.
fn emptyGenerationScenario(mutate: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wal: FakeWal = .{};
    var engine: Engine = .{};
    try engine.init(&tmp, wal.live(s1));
    defer engine.deinit();
    engine.src.overwrite_empty_seal = mutate;

    // Commit 1 (page 1), copied; a RESTART checkpoint seals it.
    wal.append(s1, 1, 1);
    engine.src.postCommit(0, wal.live(s1));
    try testing.expect(engine.src.beforeRestart(0, wal.live(s1), wal.reader()));
    engine.src.afterRestart();
    const c1 = wal.bytes[@intCast(repl_source.frameOffset(1, page) + 24)..][0..page].*;
    // A writer's walRestartLog: the gate allows it, the header restarts
    // with new salts and no frame, and the frame write fails (I/O).
    try testing.expect(engine.src.gate(0, wal.live(s1)));
    const empty: repl_source.Live = .{ .salts = s2, .mx = 0, .page_size = page };
    engine.src.postCommit(0, empty);
    // The last close (the producer is dead): every WAL is kept because
    // another member's copy failed, but this member's rule ran.
    try testing.expect(engine.src.closeAllows(0, empty, wal.reader()));
    const closed = (try loadState(engine.path)).members[0];
    if (!mutate) try testing.expectEqualSlices(u8, &s1, &closed.seal_salts);

    // Reopen: a new shared page, and a wal-index rebuilt from the file,
    // which still holds the sealed generation.
    engine.src.close();
    engine.shared = std.mem.zeroes(repl_source.Shared);
    engine.src = (try repl_source.Source.open(engine.path, &engine.shared)).?;
    engine.src.overwrite_empty_seal = mutate;
    try engine.copy(wal.live(s1), &wal);
    // Commit 2 (page 1 again) in that generation, then a restart and
    // commit 3 (page 2) in the next.
    wal.append(s1, 1, 1);
    const c2 = wal.bytes[@intCast(repl_source.frameOffset(2, page) + 24)..][0..page].*;
    try engine.copy(wal.live(s1), &wal);
    try testing.expect(engine.src.beforeRestart(0, wal.live(s1), wal.reader()));
    engine.src.afterRestart();
    wal.restart();
    const s3 = [8]u8{ 3, 0, 0, 0, 0x77, 0x31, 0x0b, 0xe4 };
    wal.append(s3, 2, 2);
    const c3 = wal.bytes[@intCast(repl_source.frameOffset(1, page) + 24)..][0..page].*;
    try engine.copy(wal.live(s3), &wal);

    const state = try loadState(engine.path);
    try testing.expect(state.invalidation == null);
    try testing.expectEqual(@as(u64, 3), state.members[0].cumulative);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const archive = try readFile(try std.fmt.bufPrint(&path_buf, "{s}-repl/archive-0", .{engine.path}));
    defer testing.allocator.free(archive);
    // The archive sequence: commits 1, 2 and 3, each once, in order.
    const rec_len = repl_source.record_header_len + page;
    try testing.expectEqual(repl_source.archive_header_len + 3 * rec_len, archive.len);
    const want = [_]struct { pgno: u32, data: *const [page]u8 }{ .{ .pgno = 1, .data = &c1 }, .{ .pgno = 1, .data = &c2 }, .{ .pgno = 2, .data = &c3 } };
    for (want, 0..) |w, i| {
        const rec = archive[repl_source.archive_header_len + i * rec_len ..][0..rec_len];
        try testing.expectEqual(w.pgno, std.mem.readInt(u32, rec[12..16], .little));
        try testing.expectEqualSlices(u8, w.data, rec[repl_source.record_header_len..]);
    }
    // A standby applying the archive converges on the committed pages.
    const replayed = try replay(&.{}, archive);
    defer testing.allocator.free(replayed);
    try testing.expectEqualSlices(u8, &(c2 ++ c3), replayed);
}

test "an empty generation keeps the previous seal: two I/O failures copy each commit once (M1 finding 1)" {
    if (!cwal_set.available) return error.SkipZigTest;
    try emptyGenerationScenario(false);
}

test "M1 finding 1 mutation: an empty generation's seal overwriting the previous one is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    if (emptyGenerationScenario(true)) |_| return error.TestUnexpectedResult else |_| {}
}

// ---------------------------------------------------------------------
// Copy-lag limit and policies (#361)
// ---------------------------------------------------------------------

/// The history accounts for main's WAL: either it is invalidated, or its
/// archive replays to main's file (checkpointed). False when frames were
/// given up without a record, the A6 mutation's signature.
pub fn historyAccounted(set: *Set) !bool {
    const state = try loadState(set.main);
    if (state.invalidation != null) return true;
    const archive = try readFile(set.archive);
    defer testing.allocator.free(archive);
    // Only the records the state holds as copied: a failed copy leaves a
    // torn tail past them, which the next copy cuts.
    const page_size = std.mem.readInt(u32, archive[20..24], .little);
    const base = std.mem.readInt(u64, archive[48..56], .little);
    const end = repl_source.archive_header_len + (state.members[0].cumulative - base) * (repl_source.record_header_len + page_size);
    const replayed = try replay(set.base, archive[0..@intCast(end)]);
    defer testing.allocator.free(replayed);
    const actual = try readFile(set.main);
    defer testing.allocator.free(actual);
    if (actual.len != replayed.len) return false;
    @memset(actual[18..20], 2);
    @memset(replayed[18..20], 2);
    return std.mem.eql(u8, actual, replayed);
}

pub fn copyLag(db: *Database) !u64 {
    return (try db.replicationStatus(testing.allocator)).copy_lag_bytes;
}

test "the default options select the default copy-lag limit and the invalidate policy" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    defer set.deinit();
    const state = try loadState(set.main);
    try testing.expectEqual(repl_state.Policy.invalidate, state.policy);
    try testing.expectEqual(Database.default_copy_lag_limit_bytes, state.copy_lag_limit_bytes);

    var db = try open(set.main);
    defer db.deinit();
    try db.setReplicationOptions(.{ .policy = .retain, .copy_lag_limit_bytes = 12345 });
    const after = try loadState(set.main);
    try testing.expectEqual(repl_state.Policy.retain, after.policy);
    try testing.expectEqual(@as(u64, 12345), after.copy_lag_limit_bytes);
    const status = try db.replicationStatus(testing.allocator);
    try testing.expect(status.enabled);
    try testing.expectEqualSlices(u8, &after.history_id, &status.history_id);
    try testing.expect(!status.invalidated);
    try testing.expect(!status.producer_running);
    try testing.expectEqual(@as(u64, 0), status.copy_lag_bytes);
    try insertRows(&db, 0, 3);
    try testing.expect(try copyLag(&db) > 0);
    try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
    const copied = try db.replicationStatus(testing.allocator);
    try testing.expectEqual(@as(u64, 0), copied.copy_lag_bytes);
    try testing.expect(copied.retained_bytes > 0);
}

test "a set without replication reports it disabled and refuses replication options" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "plain.zova");
    var db = try Database.create(path);
    defer db.deinit();
    try testing.expect(!(try db.replicationStatus(testing.allocator)).enabled);
    try testing.expectError(error.Misuse, db.setReplicationOptions(.{}));
}

test "invalidate: at the copy-lag limit the invalidation is recorded durably, then the WAL is released" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    defer set.deinit();

    var db = try open(set.main);
    defer db.deinit();
    try insertRows(&db, 0, 10);
    const lag = try copyLag(&db);
    try testing.expect(lag > 0);

    // One byte under the lag: below the limit, a failed copy refuses.
    try db.setReplicationOptions(.{ .policy = .invalidate, .copy_lag_limit_bytes = lag + 1 });
    db.cwal_conn.?.repl.?.fail_copy = true;
    try testing.expect((try db.checkpoint(.truncate)).members()[0].busy);
    try testing.expect((try loadState(set.main)).invalidation == null);

    // At the limit: the history is given up, the checkpoint runs.
    try db.setReplicationOptions(.{ .policy = .invalidate, .copy_lag_limit_bytes = lag });
    db.cwal_conn.?.repl.?.fail_copy = true;
    try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
    const state = try loadState(set.main);
    const inval = state.invalidation orelse return error.TestExpectedInvalidation;
    try testing.expectEqual(repl_state.InvalidationReason.copy_lag, inval.reason);
    try testing.expectEqual(@as(u32, 0), inval.slot);
    try testing.expectEqual(state.durable_k, inval.k);
    try testing.expect(inval.time > 0);
    const status = try db.replicationStatus(testing.allocator);
    try testing.expect(status.invalidated);
    try testing.expectEqual(Database.ReplicationInvalidationReason.copy_lag, status.invalidation_reason);
    try testing.expectEqual(inval.time * 1000, status.invalidation_time_ms);
    try testing.expect(try historyAccounted(&set));

    // An invalidated history no longer holds writes or checkpoints back.
    try insertRows(&db, 100, 5);
    try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
}

test "invalidate: a failed invalidation write keeps refusing and keeps the frames" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    defer set.deinit();

    var db = try open(set.main);
    defer db.deinit();
    try insertRows(&db, 0, 10);
    try db.setReplicationOptions(.{ .policy = .invalidate, .copy_lag_limit_bytes = 1 });
    const source = db.cwal_conn.?.repl.?;
    source.fail_copy = true;
    // The record's write reaches the file but not the disk (ENOSPC, EIO at
    // its sync): never durable, so no frame may be given up.
    source.file.fail_after = .state_written;
    try testing.expect((try db.checkpoint(.truncate)).members()[0].busy);
    source.file.fail_after = null;

    // The frames are still in the WAL: with the fault gone and a limit the
    // lag does not reach, the next checkpoint copies them all.
    try db.setReplicationOptions(.{ .policy = .invalidate, .copy_lag_limit_bytes = 0 });
    const state = try loadState(set.main);
    if (state.invalidation == null) {
        try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
        try set.expectReplayMatches();
    }
    try testing.expect(try historyAccounted(&set));
}

test "A6 mutation: releasing the gate without the invalidation record is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    defer set.deinit();

    var db = try open(set.main);
    defer db.deinit();
    try insertRows(&db, 0, 10);
    try db.setReplicationOptions(.{ .policy = .invalidate, .copy_lag_limit_bytes = 1 });
    const source = db.cwal_conn.?.repl.?;
    source.fail_copy = true;
    source.skip_invalidation_record = true;
    try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
    try testing.expect(!try historyAccounted(&set));
}

test "retain: at the copy-lag limit the WAL keeps growing and nothing is given up" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    defer set.deinit();

    var db = try open(set.main);
    defer db.deinit();
    try db.setReplicationOptions(.{ .policy = .retain, .copy_lag_limit_bytes = 1 });
    try insertRows(&db, 0, 10);
    db.cwal_conn.?.repl.?.fail_copy = true;
    try testing.expect((try db.checkpoint(.truncate)).members()[0].busy);
    try testing.expect((try loadState(set.main)).invalidation == null);
    // Writes go on past the limit.
    try insertRows(&db, 100, 10);
    try testing.expect(try copyLag(&db) > 1);
    try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
    try testing.expectEqual(@as(u64, 0), try copyLag(&db));
    try set.expectReplayMatches();
}

test "backpressure: at the copy-lag limit new writes fail with ReplicationBackpressure until the copy catches up" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp);
    defer set.deinit();

    var db = try open(set.main);
    defer db.deinit();
    var other = try open(set.main);
    defer other.deinit();
    try insertRows(&db, 0, 5);
    const lag = try copyLag(&db);
    try testing.expect(lag > 0);

    // Under the limit by a byte: the next write runs, and its frames take
    // the lag past it.
    try db.setReplicationOptions(.{ .policy = .backpressure, .copy_lag_limit_bytes = lag + 1 });
    try insertRows(&db, 10, 1);
    try testing.expect(try copyLag(&db) >= lag + 1);
    // Every handle of the set refuses, not as a full disk or a busy lock.
    try testing.expectError(error.ReplicationBackpressure, insertRows(&db, 20, 1));
    try testing.expectError(error.ReplicationBackpressure, insertRows(&other, 30, 1));
    try testing.expectError(error.ReplicationBackpressure, db.exec("create table u(x)"));
    // Reads go on.
    try testing.expectEqual(@as(i64, 6), try countRows(&other));

    // A truncate checkpoint copies (it writes no frame), and writes resume.
    try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
    try testing.expectEqual(@as(u64, 0), try copyLag(&db));
    try insertRows(&other, 30, 1);
    try testing.expect((try loadState(set.main)).invalidation == null);
    try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
    try set.expectReplayMatches();

    // Leaving the policy releases the writers at once.
    try insertRows(&db, 40, 5);
    try db.setReplicationOptions(.{ .policy = .backpressure, .copy_lag_limit_bytes = 1 });
    try testing.expectError(error.ReplicationBackpressure, insertRows(&other, 50, 1));
    try db.setReplicationOptions(.{ .policy = .retain, .copy_lag_limit_bytes = 1 });
    try insertRows(&other, 50, 1);
}

/// An invalidation whose record did not become durable must not release the
/// WAL later in the same hold of the state lock (#493): a checkpoint asks
/// the gate more than once.
pub fn checkNestedAfterFailedStore() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var engine: Engine = .{};
    const live: repl_source.Live = .{ .salts = s1, .mx = 3, .page_size = page };
    try engine.init(&tmp, .{ .salts = s1, .mx = 0, .page_size = page });
    defer engine.deinit();
    const src = engine.src;
    _ = try src.lock(true);
    {
        defer src.unlock();
        src.file.fail_after = .state_written;
        try testing.expectError(error.Io, src.invalidate(.discontinuity, 0));
        try testing.expect(!src.gate(0, live));
    }
}

test "#493: a failed store refuses the gate for the rest of the hold" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkNestedAfterFailedStore();
}
