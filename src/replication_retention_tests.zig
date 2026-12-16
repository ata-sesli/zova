//! Acknowledgements and history retention (#364 part 2,
//! notes/replication-retention-364.md): the state slot's standby table,
//! `acknowledge` and `forgetStandby`, an export's registration (a retention
//! floor, not a receipt), whole-segment reclamation from the lowest floor,
//! and the three policies at the retention limit: `invalidate` expires
//! only the lagging standbys, `retain` keeps their segments, and
//! `backpressure` refuses new writes until an acknowledgement or
//! `forgetStandby` relieves it, also after the shared page is rebuilt.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const replication = @import("replication.zig");
const repl_state = if (cwal_set.available) @import("cwal/repl_state.zig") else struct {};
const history_fx = @import("replication_history_tests.zig");
const source_fx = @import("replication_source_tests.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const Database = zova.Database;
const Position = replication.Position;
const open = history_fx.open;
const cut = history_fx.cut;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn loadState(main: [:0]const u8) !repl_state.State {
    return source_fx.loadState(main);
}

/// The first k of every segment file, ascending.
pub fn segments(main: []const u8, out: []u64) ![]u64 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}-repl", .{main});
    var dir = try std.Io.Dir.cwd().openDir(io(), path, .{ .iterate = true });
    defer dir.close(io());
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next(io())) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "segment-")) continue;
        out[n] = try std.fmt.parseInt(u64, entry.name["segment-".len..], 10);
        n += 1;
    }
    std.mem.sort(u64, out[0..n], {}, std.sort.asc(u64));
    return out[0..n];
}

fn segmentBytes(main: []const u8) !u64 {
    var firsts: [256]u64 = undefined;
    var total: u64 = 0;
    for (try segments(main, &firsts)) |first_k| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}-repl/segment-{d:0>20}", .{ main, first_k });
        const stat = try std.Io.Dir.cwd().statFile(io(), path, .{});
        total += stat.size;
    }
    return total;
}

/// One write and one cut, in a segment of its own (`rotate_bytes` 1).
fn step(db: *Database) !u64 {
    try db.exec("with recursive s(v) as (select 1 union all select v + 1 from s where v < 8) insert into t select v, randomblob(400) from s");
    return cut(db);
}

fn rotateEveryCut(db: *Database) void {
    db.cwal_conn.?.repl.?.rotate_bytes = 1;
}

fn at(db: *Database, k: u64) !Position {
    return .{ .history_id = (try db.historyPosition()).history_id, .k = k };
}

fn expectReadable(db: *Database, first_k: u64, last_k: u64) !void {
    const id = (try db.historyPosition()).history_id;
    if (first_k > 1) try testing.expectError(error.ReplicationHistoryUnavailable, db.readEnvelope(testing.allocator, id, first_k - 1));
    var k = first_k;
    while (k <= last_k) : (k += 1) {
        const bytes = try db.readEnvelope(testing.allocator, id, k);
        testing.allocator.free(bytes);
    }
}

fn standby(state: *repl_state.State, name: []const u8) ?repl_state.Standby {
    return if (state.findStandby(name)) |sb| sb.* else null;
}

test "state slot: the standby table and retention fields round-trip; an all-zero area is an empty table; bad records are refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    var state: repl_state.State = .{ .history_id = @splat(7), .durable_k = 9, .first_k = 4, .history_bytes = 12345, .retention_full = true };
    state.standbys[0] = .{ .name_len = 3, .registered_k = 5, .received_k = 8, .applied_k = 6, .time = 77 };
    @memcpy(state.standbys[0].name[0..3], "abc");
    state.standbys[31] = .{ .name_len = 64, .received_k = 3, .applied_k = 3, .expired_k = 4 };
    @memset(&state.standbys[31].name, 'z');
    var slot: [repl_state.slot_len]u8 = undefined;
    repl_state.encodeSlot(&state, 2, &slot);
    var back = (try repl_state.decodeSlot(&slot)).state;
    try testing.expect(std.meta.eql(state, back));
    try testing.expectEqualStrings("abc", back.findStandby("abc").?.nameSlice());
    try testing.expect(back.findStandby("ab") == null);

    // A state without standbys or retention fields encodes the bytes it
    // did before #364: zero.
    const plain: repl_state.State = .{ .history_id = @splat(1) };
    repl_state.encodeSlot(&plain, 1, &slot);
    try testing.expect(std.mem.allEqual(u8, slot[112..128], 0));
    try testing.expect(std.mem.allEqual(u8, slot[repl_state.standbys_offset..repl_state.crc_offset], 0));

    const Bad = struct {
        fn refused(base: *const repl_state.State, comptime mutate: fn (*[repl_state.slot_len]u8) void) !void {
            var bytes: [repl_state.slot_len]u8 = undefined;
            repl_state.encodeSlot(base, 3, &bytes);
            mutate(&bytes);
            std.mem.writeInt(u32, bytes[repl_state.crc_offset..][0..4], std.hash.crc.@"CRC-32/ISCSI".hash(bytes[0..repl_state.crc_offset]), .little);
            try testing.expectError(error.ReplicationStateCorrupt, repl_state.decodeSlot(&bytes));
        }
    };
    const off = repl_state.standbys_offset;
    try Bad.refused(&state, struct {
        fn f(b: *[repl_state.slot_len]u8) void {
            b[120] = 2; // retention_full other than 0 or 1
        }
    }.f);
    try Bad.refused(&state, struct {
        fn f(b: *[repl_state.slot_len]u8) void {
            b[off] = 65; // name longer than 64 bytes
        }
    }.f);
    try Bad.refused(&state, struct {
        fn f(b: *[repl_state.slot_len]u8) void {
            b[off + 64 + 3] = 'x'; // name bytes past its length
        }
    }.f);
    try Bad.refused(&state, struct {
        fn f(b: *[repl_state.slot_len]u8) void {
            b[off + 24] = 9; // applied past received
        }
    }.f);
    try Bad.refused(&state, struct {
        fn f(b: *[repl_state.slot_len]u8) void {
            b[off + 50] = 1; // reserved
        }
    }.f);
    try Bad.refused(&state, struct {
        fn f(b: *[repl_state.slot_len]u8) void {
            b[off + repl_state.standby_len + 9] = 1; // a free record with a field set
        }
    }.f);
    try Bad.refused(&state, struct {
        fn f(b: *[repl_state.slot_len]u8) void {
            // The same name twice.
            @memcpy(b[off + repl_state.standby_len ..][0..repl_state.standby_len], b[off..][0..repl_state.standby_len]);
        }
    }.f);
}

test "no registered standby: the history keeps only the segment that holds the last cut" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: history_fx.Set = .{};
    try set.create(&tmp, false);
    var db = try open(set.main);
    defer db.deinit();
    try testing.expectEqual(Database.default_retention_limit_bytes, (try loadState(set.main)).retention_limit_bytes);
    rotateEveryCut(&db);
    for (1..5) |i| try testing.expectEqual(@as(u64, i), try step(&db));
    var firsts: [16]u64 = undefined;
    try testing.expectEqualSlices(u64, &.{4}, try segments(set.main, &firsts));
    const state = try loadState(set.main);
    try testing.expectEqual(@as(u64, 4), state.first_k);
    try testing.expectEqual(try segmentBytes(set.main), state.history_bytes);
    try expectReadable(&db, 4, 4);
}

test "acknowledge: positions only advance, retention keeps every envelope after the lowest received one, and forgetStandby releases it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: history_fx.Set = .{};
    try set.create(&tmp, false);
    var db = try open(set.main);
    defer db.deinit();
    rotateEveryCut(&db);
    try testing.expectEqual(@as(u64, 1), try step(&db));
    try db.acknowledge("slow", try at(&db, 1), try at(&db, 0));
    try db.acknowledge("fast", try at(&db, 1), try at(&db, 1));
    for (2..6) |i| try testing.expectEqual(@as(u64, i), try step(&db));
    // "slow" holds envelope 1, which it has: segments 2 onward stay.
    var firsts: [16]u64 = undefined;
    try testing.expectEqualSlices(u64, &.{ 2, 3, 4, 5 }, try segments(set.main, &firsts));
    try expectReadable(&db, 2, 5);

    try db.acknowledge("fast", try at(&db, 5), try at(&db, 4));
    // A lower acknowledgement than recorded changes nothing.
    try db.acknowledge("fast", try at(&db, 3), try at(&db, 2));
    var state = try loadState(set.main);
    try testing.expectEqual(@as(u64, 5), standby(&state, "fast").?.received_k);
    try testing.expectEqual(@as(u64, 4), standby(&state, "fast").?.applied_k);
    try testing.expectEqual(@as(u64, 0), standby(&state, "slow").?.applied_k);

    try db.acknowledge("slow", try at(&db, 3), try at(&db, 3));
    try testing.expectEqualSlices(u64, &.{ 4, 5 }, try segments(set.main, &firsts));
    try expectReadable(&db, 4, 5);
    try db.forgetStandby("slow");
    try db.forgetStandby("never registered");
    try testing.expectEqualSlices(u64, &.{5}, try segments(set.main, &firsts));
    state = try loadState(set.main);
    try testing.expect(standby(&state, "slow") == null);
    try testing.expectEqual(@as(u64, 5), state.first_k);
    try testing.expectEqual(try segmentBytes(set.main), state.history_bytes);
}

test "acknowledge refuses another history, positions past the last cut, applied past received, bad names, a 33rd name and a standby the history no longer reaches" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: history_fx.Set = .{};
    try set.create(&tmp, false);
    var db = try open(set.main);
    defer db.deinit();
    rotateEveryCut(&db);
    for (1..4) |i| try testing.expectEqual(@as(u64, i), try step(&db));
    const before = try loadState(set.main);

    var other = try at(&db, 1);
    other.history_id[0] ^= 1;
    try testing.expectError(error.ReplicationHistoryMismatch, db.acknowledge("a", other, try at(&db, 1)));
    try testing.expectError(error.ReplicationHistoryMismatch, db.acknowledge("a", try at(&db, 1), other));
    try testing.expectError(error.InvalidArgument, db.acknowledge("a", try at(&db, 4), try at(&db, 1)));
    try testing.expectError(error.InvalidArgument, db.acknowledge("a", try at(&db, 1), try at(&db, 2)));
    try testing.expectError(error.InvalidArgument, db.acknowledge("", try at(&db, 3), try at(&db, 3)));
    const long: [65]u8 = @splat('n');
    try testing.expectError(error.InvalidArgument, db.acknowledge(&long, try at(&db, 3), try at(&db, 3)));
    // Only segment 3 is retained: a new standby at 1 cannot continue.
    try testing.expectError(error.ReplicationHistoryUnavailable, db.acknowledge("late", try at(&db, 1), try at(&db, 1)));
    try testing.expect(std.meta.eql(before, try loadState(set.main)));
    // At 2 it needs envelope 3, which is retained.
    try db.acknowledge("late", try at(&db, 2), try at(&db, 2));

    try db.acknowledge(long[0..64], try at(&db, 3), try at(&db, 3));
    var name_buffer: [8]u8 = undefined;
    for (2..32) |i| try db.acknowledge(try std.fmt.bufPrint(&name_buffer, "s{d}", .{i}), try at(&db, 3), try at(&db, 3));
    try testing.expectError(error.InvalidArgument, db.acknowledge("one too many", try at(&db, 3), try at(&db, 3)));
    // A registered name still acknowledges.
    try db.acknowledge("s2", try at(&db, 3), try at(&db, 3));

    try db.exec("begin");
    try testing.expectError(error.ObjectTransactionActive, db.acknowledge("s2", try at(&db, 3), try at(&db, 3)));
    try testing.expectError(error.ObjectTransactionActive, db.forgetStandby("s2"));
    try db.exec("rollback");
    {
        var reader = try Database.openWithOptions(set.main, .{ .read_only = true });
        defer reader.deinit();
        try testing.expectError(error.ReadOnly, reader.acknowledge("s2", try at(&db, 3), try at(&db, 3)));
        try testing.expectError(error.ReadOnly, reader.forgetStandby("s2"));
    }
}

test "an export's standby name registers a retention floor at its cut, not a receipt, and keeps the envelopes after it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: history_fx.Set = .{};
    try set.create(&tmp, false);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const bootstrap = try testingDbPath(&buffer, tmp.sub_path[0..], "bootstrap");
    var db = try open(set.main);
    defer db.deinit();
    rotateEveryCut(&db);
    try testing.expectEqual(@as(u64, 1), try step(&db));
    const position = try db.exportBootstrap(bootstrap, "replica-1");
    try testing.expectEqual(@as(u64, 2), position.k);
    var state = try loadState(set.main);
    const sb = standby(&state, "replica-1").?;
    try testing.expectEqual(@as(u64, 2), sb.registered_k);
    try testing.expectEqual(@as(u64, 0), sb.received_k);
    try testing.expectEqual(@as(u64, 0), sb.applied_k);
    for (3..6) |i| try testing.expectEqual(@as(u64, i), try step(&db));
    // Envelopes 3 onward stay for the new standby; 1 and 2 go.
    try expectReadable(&db, 3, 5);

    // A name that does not fit fails the export before its cut.
    var other_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const other = try testingDbPath(&other_buffer, tmp.sub_path[0..], "other");
    try testing.expectError(error.InvalidArgument, db.exportBootstrap(other, ""));
    try testing.expectEqual(@as(u64, 5), (try db.historyPosition()).k);
}

test "an export that fails after its cut forgets the standby it registered" {
    if (!cwal_set.available) return error.SkipZigTest;
    const export_module = @import("replication_export.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: history_fx.Set = .{};
    try set.create(&tmp, false);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const bootstrap = try testingDbPath(&buffer, tmp.sub_path[0..], "bootstrap");
    var db = try open(set.main);
    defer db.deinit();
    export_module.test_during_copy = struct {
        fn fail() anyerror!void {
            return error.Injected;
        }
    }.fail;
    defer export_module.test_during_copy = null;
    try testing.expectError(error.CantOpen, db.exportBootstrap(bootstrap, "replica-1"));
    var state = try loadState(set.main);
    try testing.expectEqual(@as(u64, 1), state.durable_k);
    try testing.expect(standby(&state, "replica-1") == null);
}

test "invalidate at the retention limit expires only the lagging standby; the history stays valid for the others" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: history_fx.Set = .{};
    try set.create(&tmp, false);
    var db = try open(set.main);
    defer db.deinit();
    rotateEveryCut(&db);
    try testing.expectEqual(@as(u64, 1), try step(&db));
    try db.acknowledge("lagging", try at(&db, 1), try at(&db, 1));
    try db.acknowledge("healthy", try at(&db, 1), try at(&db, 1));
    for (2..5) |i| {
        try testing.expectEqual(@as(u64, i), try step(&db));
        try db.acknowledge("healthy", try at(&db, i), try at(&db, i));
    }
    var firsts: [16]u64 = undefined;
    const kept = (try segments(set.main, &firsts)).len;
    try testing.expectEqual(@as(usize, 3), kept);
    // A limit of a little over one segment: the next step reclaims.
    const limit = (try loadState(set.main)).history_bytes / 3 + 1;
    try db.setReplicationOptions(.{ .policy = .invalidate, .retention_limit_bytes = limit });
    var state = try loadState(set.main);
    try testing.expectEqual(@as(u64, 4), state.first_k);
    try testing.expectEqual(@as(u64, 4), standby(&state, "lagging").?.expired_k);
    try testing.expectEqual(@as(u64, 0), standby(&state, "healthy").?.expired_k);
    try testing.expect(state.invalidation == null);
    try testing.expect(state.history_bytes <= @max(limit, try segmentBytes(set.main)));
    try testing.expectError(error.ReplicationHistoryUnavailable, db.acknowledge("lagging", try at(&db, 4), try at(&db, 4)));
    try expectReadable(&db, 4, 4);

    // The healthy standby and the writes go on.
    try testing.expectEqual(@as(u64, 5), try step(&db));
    try db.acknowledge("healthy", try at(&db, 5), try at(&db, 5));
    try testing.expect(!(try db.replicationStatus(testing.allocator)).invalidated);

    // A new export under the expired name registers it again.
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const bootstrap = try testingDbPath(&buffer, tmp.sub_path[0..], "bootstrap");
    const position = try db.exportBootstrap(bootstrap, "lagging");
    state = try loadState(set.main);
    try testing.expectEqual(@as(u64, 0), standby(&state, "lagging").?.expired_k);
    try testing.expectEqual(position.k, standby(&state, "lagging").?.registered_k);
    try db.acknowledge("lagging", position, position);
}

test "retain at the retention limit keeps the segments a standby needs" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: history_fx.Set = .{};
    try set.create(&tmp, false);
    var db = try open(set.main);
    defer db.deinit();
    rotateEveryCut(&db);
    try db.setReplicationOptions(.{ .policy = .retain, .retention_limit_bytes = 1 });
    try testing.expectEqual(@as(u64, 1), try step(&db));
    try db.acknowledge("lagging", try at(&db, 1), try at(&db, 1));
    for (2..6) |i| try testing.expectEqual(@as(u64, i), try step(&db));
    const state = try loadState(set.main);
    try testing.expectEqual(@as(u64, 2), state.first_k);
    try testing.expect(!state.retention_full);
    try testing.expect(state.history_bytes > 1);
    try expectReadable(&db, 2, 5);
}

test "backpressure at the retention limit refuses new writes on every handle until an acknowledgement or forgetStandby relieves it, also after the page is rebuilt" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: history_fx.Set = .{};
    try set.create(&tmp, false);
    {
        var db = try open(set.main);
        defer db.deinit();
        rotateEveryCut(&db);
        try testing.expectEqual(@as(u64, 1), try step(&db));
        try db.acknowledge("a", try at(&db, 1), try at(&db, 1));
        try db.acknowledge("b", try at(&db, 1), try at(&db, 1));
        try testing.expectEqual(@as(u64, 2), try step(&db));
        try testing.expectEqual(@as(u64, 3), try step(&db));
        const limit = (try loadState(set.main)).history_bytes / 2 - 1;
        try db.setReplicationOptions(.{ .policy = .backpressure, .retention_limit_bytes = limit });
        try testing.expect((try loadState(set.main)).retention_full);
        try testing.expectError(error.ReplicationBackpressure, db.exec("insert into t values (1, 1)"));
        var other = try open(set.main);
        defer other.deinit();
        try testing.expectError(error.ReplicationBackpressure, other.exec("insert into t values (1, 1)"));
        // Reads go on.
        try db.exec("select count(*) from t");
        // One standby catches up: the other still holds the segments.
        try db.acknowledge("a", try at(&db, 3), try at(&db, 3));
        try testing.expectError(error.ReplicationBackpressure, other.exec("insert into t values (1, 1)"));
    }
    // Every handle closed: the next opener resets the shared page, and
    // rebuilds the gate from the state.
    {
        var db = try open(set.main);
        defer db.deinit();
        try testing.expectError(error.ReplicationBackpressure, db.exec("insert into t values (1, 1)"));
        try db.forgetStandby("b");
        try testing.expect(!(try loadState(set.main)).retention_full);
        try db.exec("insert into t values (1, 1)");
    }
    {
        var db = try open(set.main);
        defer db.deinit();
        try db.exec("insert into t values (2, 2)");
        // An acknowledgement relieves it too: "c" alone holds history.
        try db.forgetStandby("a");
        rotateEveryCut(&db);
        try db.acknowledge("c", try at(&db, 3), try at(&db, 3));
        for (4..6) |i| try testing.expectEqual(@as(u64, i), try step(&db));
        try testing.expect((try loadState(set.main)).retention_full);
        try testing.expectError(error.ReplicationBackpressure, db.exec("insert into t values (3, 3)"));
        try db.acknowledge("c", try at(&db, 5), try at(&db, 4));
        try testing.expect(!(try loadState(set.main)).retention_full);
        try db.exec("insert into t values (3, 3)");
    }
}

test "a segment left before first_k by a crash is removed by the next retention step" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: history_fx.Set = .{};
    try set.create(&tmp, false);
    var db = try open(set.main);
    defer db.deinit();
    rotateEveryCut(&db);
    try testing.expectEqual(@as(u64, 1), try step(&db));
    try db.acknowledge("a", try at(&db, 1), try at(&db, 1));
    try testing.expectEqual(@as(u64, 2), try step(&db));
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}-repl/segment-{d:0>20}", .{ set.main, 2 });
    const saved = try std.Io.Dir.cwd().readFileAlloc(io(), path, testing.allocator, .unlimited);
    defer testing.allocator.free(saved);
    try testing.expectEqual(@as(u64, 3), try step(&db));
    try db.acknowledge("a", try at(&db, 3), try at(&db, 3));
    var firsts: [16]u64 = undefined;
    try testing.expectEqualSlices(u64, &.{3}, try segments(set.main, &firsts));
    // As if the process died after storing first_k 3 and before the unlink.
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = saved });
    try testing.expectEqualSlices(u64, &.{ 2, 3 }, try segments(set.main, &firsts));
    try expectReadable(&db, 3, 3);
    // The cut's retention step removes the orphan (and segment 3, which
    // "a" no longer needs).
    try testing.expectEqual(@as(u64, 4), try step(&db));
    try testing.expectEqualSlices(u64, &.{4}, try segments(set.main, &firsts));
}
