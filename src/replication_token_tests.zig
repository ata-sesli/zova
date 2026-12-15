//! Commit tokens and standby waits (#364, notes/replication-tokens-364.md):
//! a token is `durable_k` when nothing committed is left to cut, else the
//! next cut, which contains every commit finished before the token; its
//! 64-byte encoding is portable; `Standby.wait` reaches a token on the
//! standby's received or applied position, times out, and ends with
//! `Misuse` when the handle closes or is fenced.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const format = @import("replication_format.zig");
const replication = @import("replication.zig");
const sidecar_module = if (cwal_set.available) @import("replication_sidecar.zig") else struct {};
const standby_fx = @import("replication_standby_tests.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const Database = zova.Database;
const Token = replication.Token;
const Standby = replication.Standby;

fn open(path: [:0]const u8) !Database {
    return Database.openWithOptions(path, .{ .busy_timeout_ms = 5000 });
}

fn cut(db: *Database) !u64 {
    return cwal_set.replicationCut(db.cwal_conn.?);
}

fn sleepMs(ms: u64) void {
    _ = std.c.nanosleep(&.{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) }, null);
}

/// A replication-enabled set: main with table `t` and, with `with_store`,
/// vector store `vec` bound before replication was enabled.
const Set = struct {
    buffers: [3][std.fs.max_path_bytes]u8 = undefined,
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

test "token encoding: version, little-endian k and history id, the rest zero; anything else is InvalidArgument" {
    const id: replication.HistoryId = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    const token: Token = .{ .history_id = id, .k = 0x0102030405060708 };
    const bytes = token.encode();
    var want: [64]u8 = @splat(0);
    want[0] = 1;
    want[8..16].* = .{ 8, 7, 6, 5, 4, 3, 2, 1 };
    want[16..32].* = id;
    try testing.expectEqualSlices(u8, &want, &bytes);
    const back = try Token.decode(&bytes);
    try testing.expectEqual(token.k, back.k);
    try testing.expectEqualSlices(u8, &id, &back.history_id);
    // k 0: no envelope is needed yet.
    try testing.expectEqual(@as(u64, 0), (try Token.decode(&(Token{ .history_id = id, .k = 0 }).encode())).k);

    for ([_]usize{ 0, 1, 7, 32, 63 }) |at| {
        var bad = bytes;
        bad[at] ^= 0x40;
        try testing.expectError(error.InvalidArgument, Token.decode(&bad));
    }
}

test "commit token: durable_k with nothing to cut, the next cut while frames are uncopied or archived but uncut, on any handle's commits, read-only handles too" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, true);

    var db = try open(set.main);
    defer db.deinit();
    const id = (try db.historyPosition()).history_id;
    // A new history's first commit is main's history adoption (#402),
    // not cut yet.
    var token = try db.commitToken();
    try testing.expectEqual(@as(u64, 1), token.k);
    try testing.expectEqualSlices(u8, &id, &token.history_id);

    // Committed, not copied yet.
    try db.exec("insert into t values (1, 'a')");
    var status = try db.replicationStatus(testing.allocator);
    try testing.expect(status.copy_lag_bytes > 0);
    try testing.expectEqual(@as(u64, 1), (try db.commitToken()).k);
    try testing.expectEqual(@as(u64, 1), try cut(&db));
    // Idle after the cut: the cut holds every commit.
    try testing.expectEqual(@as(u64, 1), (try db.commitToken()).k);

    // Copied by a checkpoint, in no envelope yet.
    try db.exec("with recursive s(v) as (select 1 union all select v + 1 from s where v < 30) insert into t select v, randomblob(500) from s");
    try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
    status = try db.replicationStatus(testing.allocator);
    try testing.expectEqual(@as(u64, 0), status.copy_lag_bytes);
    try testing.expect(status.retained_bytes > 0);
    try testing.expectEqual(@as(u64, 2), (try db.commitToken()).k);
    try testing.expectEqual(@as(u64, 2), try cut(&db));
    try testing.expectEqual(@as(u64, 2), (try db.commitToken()).k);

    // A commit on the store only, through another handle: this handle's
    // token covers it too.
    {
        var other = try open(set.main);
        defer other.deinit();
        const view = try (try other.storeView(.vector, "vec")).vectors();
        try view.putVector("vec", "a", .{ .f32 = &.{ 1, 2 } });
    }
    try testing.expectEqual(@as(u64, 3), (try db.commitToken()).k);
    try testing.expectEqual(@as(u64, 3), try cut(&db));
    try testing.expectEqual(@as(u64, 3), (try db.commitToken()).k);

    // Inside an open transaction, its writes are not committed.
    try db.exec("begin");
    try db.exec("insert into t values (2, 'b')");
    try testing.expectError(error.ObjectTransactionActive, db.commitToken());
    try db.exec("rollback");
    try testing.expectEqual(@as(u64, 3), (try db.commitToken()).k);

    // A read-only handle, which has no history cache, reads the last
    // envelope without writing and gives the same tokens.
    {
        var reader = try Database.openWithOptions(set.main, .{ .read_only = true });
        defer reader.deinit();
        try testing.expectEqual(@as(u64, 3), (try reader.commitToken()).k);
        try db.exec("with recursive s(v) as (select 1 union all select v + 1 from s where v < 30) insert into t select v, randomblob(500) from s");
        try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
        try testing.expectEqual(@as(u64, 4), (try reader.commitToken()).k);
        try testing.expectEqual(@as(u64, 4), try cut(&db));
        try testing.expectEqual(@as(u64, 4), (try reader.commitToken()).k);
        try reader.exec("begin");
        try testing.expectError(error.ObjectTransactionActive, reader.commitToken());
        try reader.exec("rollback");
    }

    // A set without replication.
    const plain = try testingDbPath(&set.buffers[2], tmp.sub_path[0..], "plain.zova");
    var p = try Database.create(plain);
    defer p.deinit();
    try testing.expectError(error.Misuse, p.commitToken());
}

test "commit token: an invalidated history fails with its stable error, since no further cut comes" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, false);

    var db = try open(set.main);
    defer db.deinit();
    try db.exec("insert into t values (1, 2)");
    try testing.expectEqual(@as(u64, 1), try cut(&db));
    try db.setReplicationOptions(.{ .copy_lag_limit_bytes = 1 });
    try db.exec("with recursive s(v) as (select 1 union all select v + 1 from s where v < 20) insert into t select v, randomblob(500) from s");
    db.cwal_conn.?.repl.?.fail_copy = true;
    _ = try db.checkpoint(.truncate);
    try testing.expect((try db.replicationStatus(testing.allocator)).invalidated);
    try testing.expectError(error.ReplicationHistoryInvalidated, db.commitToken());
}

/// The producer's run in a thread of its own.
const Runner = struct {
    producer: *replication.Producer,
    thread: std.Thread = undefined,
    result: ?anyerror = null,

    fn main(self: *Runner) void {
        self.producer.run() catch |err| {
            self.result = err;
        };
    }
};

test "commit token liveness: with a producer running, a token's cut comes; idle with history retained, the token is durable_k" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, true);

    var p = try replication.Producer.open(set.main, .{ .min_cut_interval_ms = 50 });
    defer p.close();
    var runner: Runner = .{ .producer = &p };
    runner.thread = try std.Thread.spawn(.{}, Runner.main, .{&runner});
    defer {
        p.stop();
        runner.thread.join();
    }

    var db = try open(set.main);
    defer db.deinit();
    for (0..3) |round| {
        try db.exec("insert into t values (1, randomblob(300))");
        const token = try db.commitToken();
        var waited: usize = 0;
        while ((try db.historyPosition()).k < token.k) : (waited += 1) {
            if (waited == 400) return error.TestUnexpectedResult;
            sleepMs(5);
        }
        // Idle: the producer cut every commit, the segments keep the
        // history, and a token needs no further cut.
        sleepMs(120);
        const at = (try db.historyPosition()).k;
        try testing.expectEqual(at, (try db.commitToken()).k);
        try testing.expect(at >= round + 1);
        const bytes = try db.readEnvelope(testing.allocator, token.history_id, 1);
        testing.allocator.free(bytes);
    }
    try testing.expectEqual(@as(?anyerror, null), runner.result);
}

/// A bootstrap of cut 1 of a real history, built from envelope 1 (the first
/// cut bootstraps every member): `position` and `<slot>.zova`. Enough for
/// the standby's positions; main keeps the source's replication protection,
/// so readers refuse the standby until the export (#363) prepares it.
fn writeBootstrap(dir: [:0]const u8, envelope: []const u8) !void {
    try testing.expectEqual(@as(c_int, 0), std.c.mkdir(dir.ptr, 0o755));
    const view = try format.decode(envelope);
    try testing.expectEqual(@as(u64, 1), view.k);
    var entries = view.entries();
    while (entries.next()) |entry| {
        try testing.expectEqual(format.EntryKind.bootstrap, entry.kind);
        const image = try testing.allocator.alloc(u8, @as(usize, entry.db_pages) * entry.page_size);
        defer testing.allocator.free(image);
        @memset(image, 0);
        var pages = entry.pages();
        while (pages.next()) |page| @memcpy(image[(page.pgno - 1) * entry.page_size ..][0..entry.page_size], page.image);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try standby_fx.writeFile(try std.fmt.bufPrintSentinel(&buffer, "{s}/{d}.zova", .{ dir, entry.slot }, 0), image);
    }
    const record: sidecar_module.Record = .{ .history_id = view.history_id, .k = 1, .cut_generation = 1, .cut = sidecar_module.Cut.ofEnvelope(view) };
    var bytes: [sidecar_module.record_slot_len]u8 = undefined;
    sidecar_module.encodeBootstrapPosition(&record, &bytes);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try standby_fx.writeFile(try std.fmt.bufPrintSentinel(&buffer, "{s}/position", .{dir}, 0), &bytes);
    // Its open set (#414): none.
    var prepared: [format.bootstrapPreparedLen(&.{})]u8 = undefined;
    format.encodeBootstrapPrepared(view.history_id, 1, &.{}, &prepared);
    try standby_fx.writeFile(try std.fmt.bufPrintSentinel(&buffer, "{s}/prepared", .{dir}, 0), &prepared);
}

test "a source's token, sent as bytes, is reached by a standby of its history: at once on an idle source after a cut, else once received and applied" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp, true);
    const a = testing.allocator;

    var db = try open(set.main);
    defer db.deinit();
    try db.exec("insert into t values (1, 'one')");
    try testing.expectEqual(@as(u64, 1), try cut(&db));
    const id = (try db.historyPosition()).history_id;
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const bootstrap = try testingDbPath(&buffers[0], tmp.sub_path[0..], "bootstrap");
    {
        const envelope = try db.readEnvelope(a, id, 1);
        defer a.free(envelope);
        try writeBootstrap(bootstrap, envelope);
    }
    const standby_main = try testingDbPath(&buffers[1], tmp.sub_path[0..], "standby.zova");
    try Standby.create(standby_main, bootstrap);
    var handle = try Standby.open(a, standby_main);
    defer handle.close();

    // Idle after the cut, with the history retained: the token is the
    // standby's position, so the wait returns at once.
    const idle = try Token.decode(&(try db.commitToken()).encode());
    try testing.expectEqual(@as(u64, 1), idle.k);
    try testing.expect(try handle.wait(idle, .received, 0));
    try testing.expect(try handle.wait(idle, .applied, 0));

    // A commit: its token is the next cut, which the standby has not.
    try db.exec("insert into t values (2, 'two')");
    const bytes = (try db.commitToken()).encode();
    const token = try Token.decode(&bytes);
    try testing.expectEqual(@as(u64, 2), token.k);
    try testing.expect(!try handle.wait(token, .received, 0));
    try testing.expect(!try handle.wait(token, .applied, 20));
    try testing.expectEqual(@as(u64, 2), try cut(&db));
    const envelope = try db.readEnvelope(a, id, 2);
    defer a.free(envelope);
    try handle.receive(envelope);
    try testing.expect(try handle.wait(token, .received, 0));
    try testing.expect(!try handle.wait(token, .applied, 0));
    try testing.expectEqual(@as(usize, 1), try handle.apply(0));
    try testing.expect(try handle.wait(token, .applied, 0));
    try testing.expectEqual(token.k, handle.positions().applied.k);
}

const Waiter = struct {
    handle: *Standby,
    token: Token,
    which: Standby.Which,
    timeout_ms: ?u32 = null,
    thread: std.Thread = undefined,
    result: anyerror!bool = false,
    done: std.atomic.Value(bool) = .init(false),

    fn start(self: *Waiter) !void {
        self.thread = try std.Thread.spawn(.{}, main, .{self});
    }

    fn main(self: *Waiter) void {
        self.result = self.handle.wait(self.token, self.which, self.timeout_ms);
        self.done.store(true, .seq_cst);
    }

    /// Sleep long enough that the waiter blocks, and check it still does.
    fn expectBlocked(self: *Waiter) !void {
        sleepMs(50);
        try testing.expect(!self.done.load(.seq_cst));
    }
};

test "standby wait: a receive or apply in another thread wakes it; a timeout is false; another history is a mismatch" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: standby_fx.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var handle = try Standby.open(testing.allocator, fixture.main);
    defer handle.close();
    const token: Token = .{ .history_id = standby_fx.history, .k = 2 };

    try testing.expect(try handle.wait(.{ .history_id = standby_fx.history, .k = 0 }, .applied, 0));
    try testing.expect(!try handle.wait(token, .received, 0));
    try testing.expect(!try handle.wait(token, .received, 30));

    var received: Waiter = .{ .handle = &handle, .token = token, .which = .received };
    var applied: Waiter = .{ .handle = &handle, .token = token, .which = .applied, .timeout_ms = 10_000 };
    try received.start();
    try applied.start();
    try received.expectBlocked();
    try handle.receive(fixture.envelopes[0]);
    try received.expectBlocked();
    try handle.receive(fixture.envelopes[1]);
    received.thread.join();
    try testing.expect(try received.result);
    try applied.expectBlocked();
    try testing.expectEqual(@as(usize, 2), try handle.apply(0));
    applied.thread.join();
    try testing.expect(try applied.result);

    var other = standby_fx.history;
    other[0] ^= 1;
    try testing.expectError(error.ReplicationHistoryMismatch, handle.wait(.{ .history_id = other, .k = 1 }, .received, 0));
}

test "standby wait: close and fence end a blocked wait with Misuse at once; close returns after it has; a fenced handle refuses waits" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: standby_fx.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const token: Token = .{ .history_id = standby_fx.history, .k = 5 };

    {
        var handle = try Standby.open(testing.allocator, fixture.main);
        var waiter: Waiter = .{ .handle = &handle, .token = token, .which = .applied };
        try waiter.start();
        try waiter.expectBlocked();
        // Close returns only once the wait has left the handle; the waiter
        // thread records that after `wait` returns, so it may not have yet.
        handle.close();
        waiter.thread.join();
        try testing.expectError(error.Misuse, waiter.result);
    }
    {
        var handle = try Standby.open(testing.allocator, fixture.main);
        defer handle.close();
        var waiter: Waiter = .{ .handle = &handle, .token = token, .which = .received, .timeout_ms = 10_000 };
        try waiter.start();
        try waiter.expectBlocked();
        // Promotion's fence (#365). It returns once no wait is inside.
        handle.waits.shut();
        try testing.expectEqual(@as(u32, 0), handle.waits.waiters);
        waiter.thread.join();
        try testing.expectError(error.Misuse, waiter.result);
        try testing.expectError(error.Misuse, handle.wait(.{ .history_id = standby_fx.history, .k = 0 }, .received, 0));
    }
}
