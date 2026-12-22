//! The replication state file (src/cwal/repl_state.zig, #358 O4 option (c)):
//! round trip, torn-slot fallback, the two fail-closed recovery cases, the
//! version refusal, store's sync order, the cross-handle lock and #302
//! creation.

const std = @import("std");
const testing = std.testing;
const cwal_set = @import("database/cwal_set.zig");
const os = @import("cwal/cwal.zig").os;
const repl_state = if (cwal_set.available) @import("cwal/repl_state.zig") else struct {};
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const history = [16]u8{ 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff };

fn sample() repl_state.State {
    var state: repl_state.State = .{
        .history_id = history,
        .policy = .retain,
        .copy_lag_limit_bytes = 1 << 30,
        .retention_limit_bytes = 1 << 34,
        .min_cut_interval_ms = 75,
        .invalidation = .{ .reason = .copy_lag, .slot = 2, .k = 77, .time = 1_800_000_000 },
        .first_k = 10,
        .durable_k = 42,
    };
    state.members[0] = .{ .status = .streaming, .incarnation = 1, .generation = 9, .frame = 300, .cumulative = 5000 };
    state.members[2] = .{ .status = .bootstrapping, .seal = .restart, .incarnation = 3, .generation = 4, .frame = 12, .seal_frame = 12, .cumulative = 12 };
    return state;
}

fn reseal(slot: *[repl_state.slot_len]u8) void {
    const crc = std.hash.crc.@"CRC-32/ISCSI".hash(slot[0..repl_state.crc_offset]);
    std.mem.writeInt(u32, slot[repl_state.crc_offset..][0..4], crc, .little);
}

test "a state slot round-trips and every field survives" {
    if (!cwal_set.available) return error.SkipZigTest;
    const state = sample();
    var slot: [repl_state.slot_len]u8 = undefined;
    repl_state.encodeSlot(&state, 7, &slot);
    const decoded = try repl_state.decodeSlot(&slot);
    try testing.expectEqual(@as(u64, 7), decoded.seq);
    try testing.expectEqualDeep(state, decoded.state);
}

test "a torn or corrupt newer slot falls back to the older valid slot" {
    if (!cwal_set.available) return error.SkipZigTest;
    var file: [repl_state.file_len]u8 = undefined;
    var older = sample();
    older.durable_k = 41;
    const newer = sample();
    repl_state.encodeSlot(&older, 4, file[0..repl_state.slot_len]);
    repl_state.encodeSlot(&newer, 5, file[repl_state.slot_len..]);
    const both = try repl_state.decodeFile(&file);
    try testing.expectEqual(@as(u1, 1), both.index);
    try testing.expectEqual(@as(u64, 42), both.decoded.state.durable_k);

    // A write torn after its header: the CRC fails.
    @memset(file[repl_state.slot_len + 4000 ..][0..100], 0xa5);
    const torn = try repl_state.decodeFile(&file);
    try testing.expectEqual(@as(u1, 0), torn.index);
    try testing.expectEqual(@as(u64, 41), torn.decoded.state.durable_k);
}

test "recovery fails closed when neither slot is valid" {
    if (!cwal_set.available) return error.SkipZigTest;
    var file: [repl_state.file_len]u8 = @splat(0);
    try testing.expectError(error.ReplicationStateCorrupt, repl_state.decodeFile(&file));

    const state = sample();
    repl_state.encodeSlot(&state, 1, file[0..repl_state.slot_len]);
    repl_state.encodeSlot(&state, 2, file[repl_state.slot_len..]);
    file[100] ^= 1;
    file[repl_state.slot_len + 100] ^= 1;
    try testing.expectError(error.ReplicationStateCorrupt, repl_state.decodeFile(&file));

    // Two valid slots with one sequence number: no newest state.
    repl_state.encodeSlot(&state, 3, file[0..repl_state.slot_len]);
    repl_state.encodeSlot(&state, 3, file[repl_state.slot_len..]);
    try testing.expectError(error.ReplicationStateCorrupt, repl_state.decodeFile(&file));
}

test "a slot whose CRC matches but whose fields break the rules is corrupt" {
    if (!cwal_set.available) return error.SkipZigTest;
    const state = sample();
    var slot: [repl_state.slot_len]u8 = undefined;
    const Mutation = struct { off: usize, value: u32 };
    const mutations = [_]Mutation{
        .{ .off = 16, .value = 0 }, // seq 0 (low word; high word is 0)
        .{ .off = 40, .value = 9 }, // unknown policy
        .{ .off = 76, .value = 1 }, // reserved
        .{ .off = 68, .value = 0 }, // invalidation without a reason
        .{ .off = 96, .value = 0 }, // first_k 0
        .{ .off = 96, .value = 50 }, // first_k past durable_k + 1
        .{ .off = 128 + 64 + 8, .value = 1 }, // an absent member (1) with an incarnation
        .{ .off = 128 + 8, .value = 0 }, // a streaming member with incarnation 0
        .{ .off = 128 + 28, .value = 5 }, // seal_frame without a seal
        .{ .off = 128 + 56, .value = 1 }, // seal_salts without a seal
    };
    for (mutations, 0..) |m, i| {
        repl_state.encodeSlot(&state, 1, &slot);
        std.mem.writeInt(u32, slot[m.off..][0..4], m.value, .little);
        reseal(&slot);
        testing.expectError(error.ReplicationStateCorrupt, repl_state.decodeSlot(&slot)) catch |err| {
            std.debug.print("mutation {d} at offset {d} was accepted\n", .{ i, m.off });
            return err;
        };
    }
}

test "another state version is refused, not taken as corrupt" {
    if (!cwal_set.available) return error.SkipZigTest;
    const state = sample();
    var file: [repl_state.file_len]u8 = undefined;
    repl_state.encodeSlot(&state, 1, file[0..repl_state.slot_len]);
    repl_state.encodeSlot(&state, 2, file[repl_state.slot_len..]);
    std.mem.writeInt(u32, file[repl_state.slot_len + 8 ..][0..4], 2, .little);
    reseal(file[repl_state.slot_len..]);
    try testing.expectError(error.UnsupportedZovaVersion, repl_state.decodeSlot(file[repl_state.slot_len..]));
    try testing.expectError(error.UnsupportedZovaVersion, repl_state.decodeFile(&file));
}

test "recovery fails closed when the retained history contradicts the state" {
    if (!cwal_set.available) return error.SkipZigTest;
    const state = sample(); // retains 10..42
    // Consistent: the archive holds the state's range, or more past it (an
    // archive synced before a store that never landed), or less before it
    // (pruning not yet caught up).
    try repl_state.checkHistory(&state, .{ .history_id = history, .first_k = 10, .last_k = 42 });
    try repl_state.checkHistory(&state, .{ .history_id = history, .first_k = 10, .last_k = 45 });
    try repl_state.checkHistory(&state, .{ .history_id = history, .first_k = 3, .last_k = 42 });

    var other = history;
    other[0] ^= 1;
    try testing.expectError(error.ReplicationStateCorrupt, repl_state.checkHistory(&state, .{ .history_id = other, .first_k = 10, .last_k = 42 }));
    // Durable history the archive lost.
    try testing.expectError(error.ReplicationStateCorrupt, repl_state.checkHistory(&state, .{ .history_id = history, .first_k = 10, .last_k = 41 }));
    // Retained history the archive pruned.
    try testing.expectError(error.ReplicationStateCorrupt, repl_state.checkHistory(&state, .{ .history_id = history, .first_k = 11, .last_k = 42 }));

    // A state that retains nothing yet accepts an empty archive.
    const empty: repl_state.State = .{ .history_id = history };
    try repl_state.checkHistory(&empty, .{ .history_id = history, .first_k = 1, .last_k = 0 });
}

var events: [8]repl_state.File.Event = undefined;
var event_count: usize = 0;

fn record(event: repl_state.File.Event) void {
    events[event_count] = event;
    event_count += 1;
}

test "create, load and store: the archive is synced before the state that permits reclamation" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");

    var initial: repl_state.State = .{ .history_id = history };
    initial.members[0] = .{ .status = .streaming, .incarnation = 1 };
    try repl_state.File.create(main, &initial);
    // #302: an existing state directory is never reused.
    try testing.expectError(error.Io, repl_state.File.create(main, &initial));

    var file = try repl_state.File.open(main);
    defer file.close();
    try testing.expect(try file.lock(true));
    var state = try file.load();
    try testing.expectEqualDeep(initial, state);
    try testing.expectEqual(@as(u64, 1), file.seq);

    var archive_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const archive_path = try testingDbPath(&archive_buffer, tmp.sub_path[0..], "segment");
    const archive = os.open(archive_path, .{ .access = .read_write, .create = true }) catch -1;
    try testing.expect(archive >= 0);
    defer os.close(archive);

    file.trace = record;
    event_count = 0;
    state.durable_k = 5;
    state.members[0].frame = 20;
    try file.store(&state, &.{archive});
    try testing.expectEqualSlices(repl_state.File.Event, &.{ .archive_synced, .state_written, .state_synced }, events[0..event_count]);
    state.durable_k = 6;
    try file.store(&state, &.{});
    file.unlock();

    var reread = try repl_state.File.open(main);
    defer reread.close();
    const loaded = try reread.load();
    try testing.expectEqual(@as(u64, 3), reread.seq);
    try testing.expectEqual(@as(u64, 6), loaded.durable_k);
    try testing.expectEqual(@as(u32, 20), loaded.members[0].frame);
}

test "state writers exclude each other across handles" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    const initial: repl_state.State = .{ .history_id = history };
    try repl_state.File.create(main, &initial);

    var first = try repl_state.File.open(main);
    defer first.close();
    var second = try repl_state.File.open(main);
    defer second.close();
    try testing.expect(try first.lock(false));
    try testing.expect(!try second.lock(false));
    first.unlock();
    try testing.expect(try second.lock(false));
    try testing.expect(!try first.lock(false));
}

test "opening a missing or short state file fails closed" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    try testing.expectError(error.Io, repl_state.File.open(main));

    const initial: repl_state.State = .{ .history_id = history };
    try repl_state.File.create(main, &initial);
    var state_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const state_path = try std.fmt.bufPrintSentinel(&state_buffer, "{s}-repl/state", .{main}, 0);
    {
        const fd = try os.open(state_path, .{ .access = .read_write });
        defer os.close(fd);
        try os.truncate(fd, repl_state.slot_len);
    }
    var file = try repl_state.File.open(main);
    defer file.close();
    try testing.expectError(error.ReplicationStateCorrupt, file.load());
}

test "a failed store poisons the handle: its slot may be visible, but it never stores again" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    const initial: repl_state.State = .{ .history_id = history };
    try repl_state.File.create(main, &initial);

    var file = try repl_state.File.open(main);
    defer file.close();
    try testing.expect(try file.lock(true));
    var state = try file.load();
    // The slot is written, its sync "fails".
    file.fail_after = .state_written;
    state.durable_k = 0;
    state.policy = .retain;
    try testing.expectError(error.Io, file.store(&state, &.{}));
    try testing.expect(file.poisoned);
    file.fail_after = null;
    // The written slot can be visible to another handle.
    var other = try repl_state.File.open(main);
    defer other.close();
    const seen = try other.load();
    try testing.expectEqual(@as(u64, 2), other.seq);
    try testing.expectEqual(repl_state.Policy.retain, seen.policy);
    // The poisoned handle refuses to store again, even after a reload.
    _ = try file.load();
    try testing.expectError(error.Io, file.store(&state, &.{}));
    file.unlock();

    // A new handle loads and stores past it.
    var fresh = try repl_state.File.open(main);
    defer fresh.close();
    try testing.expect(try fresh.lock(true));
    state = try fresh.load();
    state.policy = .backpressure;
    try fresh.store(&state, &.{});
    try testing.expectEqual(@as(u64, 3), fresh.seq);
    fresh.unlock();

    // A failed archive sync poisons too, before any slot is written.
    var bad = try repl_state.File.open(main);
    defer bad.close();
    try testing.expect(try bad.lock(true));
    state = try bad.load();
    try testing.expectError(error.Io, bad.store(&state, &.{-1}));
    try testing.expect(bad.poisoned);
    bad.unlock();
    var check = try repl_state.File.open(main);
    defer check.close();
    _ = try check.load();
    try testing.expectEqual(@as(u64, 3), check.seq);
}

/// A load returns the state its bytes decode to, whether it decodes them or
/// they are the bytes of its last decoding load (#601): unchanged bytes give
/// the same state, slot and sequence; bytes another handle stored, or any
/// other change, are decoded.
pub fn checkLoadAfterChange() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    const initial: repl_state.State = .{ .history_id = history };
    try repl_state.File.create(main, &initial);
    var a = try repl_state.File.open(main);
    defer a.close();
    var b = try repl_state.File.open(main);
    defer b.close();

    // Unchanged bytes: the same state, twice.
    try testing.expect(try a.lock(true));
    const first = try a.load();
    const again = try a.load();
    try testing.expectEqualDeep(first, again);
    try testing.expectEqual(@as(u64, 1), a.seq);
    try testing.expectEqual(@as(u1, 0), a.current);
    a.unlock();

    // Another handle's store.
    try testing.expect(try b.lock(true));
    var state = try b.load();
    state.durable_k = 5;
    try b.store(&state, &.{});
    b.unlock();
    try testing.expect(try a.lock(true));
    try testing.expectEqual(@as(u64, 5), (try a.load()).durable_k);
    try testing.expectEqual(@as(u64, 2), a.seq);
    try testing.expectEqual(@as(u1, 1), a.current);
    a.unlock();

    // Any other change: a corrupt newest slot falls back to the older one.
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}-repl/state", .{main}, 0);
    const fd = os.open(path, .{ .access = .read_write }) catch -1;
    try testing.expect(fd >= 0);
    defer os.close(fd);
    var byte: [1]u8 = undefined;
    const offset = repl_state.slot_len + repl_state.header_len;
    try testing.expectEqual(@as(isize, 1), os.pread(fd, &byte, 1, offset));
    byte[0] ^= 0xff;
    try testing.expectEqual(@as(isize, 1), os.pwrite(fd, &byte, 1, offset));
    try testing.expect(try a.lock(true));
    state = try a.load();
    try testing.expectEqual(@as(u64, 0), state.durable_k);
    try testing.expectEqual(@as(u64, 1), a.seq);
    try testing.expectEqual(@as(u1, 0), a.current);

    // A store after it: the next sequence, read back by both handles.
    state.durable_k = 6;
    try a.store(&state, &.{});
    try testing.expectEqual(@as(u64, 6), (try a.load()).durable_k);
    a.unlock();
    try testing.expect(try b.lock(true));
    try testing.expectEqual(@as(u64, 6), (try b.load()).durable_k);
    try testing.expectEqual(@as(u64, 2), b.seq);
    b.unlock();
}

test "#601: a load decodes the state again only when its bytes changed, and returns what they decode to" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkLoadAfterChange();
}
