//! The bootstrap export (src/replication_export.zig, #363): a standby made
//! from `Database.exportBootstrap` follows the source through the envelopes
//! after the export's cut, with a producer cutting during the copy too; an
//! invalidated history fails the export (no producer running); a re-mint,
//! a bind and an unbind during the copy are refused; and the refusals.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const filesystem = @import("database/filesystem.zig");
const replication = @import("replication.zig");
const replication_export = if (cwal_set.available) @import("replication_export.zig") else struct {};
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const c = @import("sqlite_c");

const Database = zova.Database;

extern fn zova_page_read(db: ?*c.sqlite3, schema: [*:0]const u8, pgno: c_uint, out: ?*anyopaque, out_len: c_int) c_int;

pub fn open(path: [:0]const u8) !Database {
    return Database.openWithOptions(path, .{ .busy_timeout_ms = 5000 });
}

pub fn cut(db: *Database) !u64 {
    return cwal_set.replicationCut(db.cwal_conn.?);
}

fn monotonicNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn sleepMs(ms: u64) void {
    _ = std.c.nanosleep(&.{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) }, null);
}

/// A replication-enabled source (main with table `t`, vector store `vec`
/// with collection `vec`), plus the paths of a bootstrap and a standby.
pub const Set = struct {
    buffers: [4][std.fs.max_path_bytes]u8 = undefined,
    main: [:0]const u8 = undefined,
    store: [:0]const u8 = undefined,
    bootstrap: [:0]const u8 = undefined,
    standby: [:0]const u8 = undefined,

    pub fn create(self: *Set, sub_path: []const u8) !void {
        self.main = try testingDbPath(&self.buffers[0], sub_path, "main.zova");
        self.store = try testingDbPath(&self.buffers[1], sub_path, "vec.zova");
        self.bootstrap = try testingDbPath(&self.buffers[2], sub_path, "bootstrap");
        self.standby = try testingDbPath(&self.buffers[3], sub_path, "standby.zova");
        {
            var db = try Database.create(self.main);
            defer db.deinit();
            try db.exec("create table t(x, y)");
            try zova.createVectorStore(self.store);
            try db.bindNamedStore(.vector, "vec", self.store);
            const view = try (try db.storeView(.vector, "vec")).vectors();
            try view.createVectorCollection("vec", .{ .dimensions = 2, .metric = .l2 });
            try db.enableReplication(.{});
        }
        // The first read-write open starts every member's stream.
        var db = try open(self.main);
        db.deinit();
    }
};

/// Commit round `round` on the source: rows in `t` and one vector.
pub fn write(db: *Database, round: usize) !void {
    var sql: [160]u8 = undefined;
    try db.exec(try std.fmt.bufPrintSentinel(&sql, "with recursive s(v) as (select 1 union all select v + 1 from s where v < 40) insert into t select {d}, randomblob(600) from s", .{round}, 0));
    const view = try (try db.storeView(.vector, "vec")).vectors();
    var key: [16]u8 = undefined;
    try view.putVector("vec", try std.fmt.bufPrint(&key, "r{d}", .{round}), .{ .f32 = &.{ @floatFromInt(round), 1 } });
}

/// Receive and apply every envelope after the standby's received position
/// up to the source's last cut.
pub fn follow(source: *Database, standby: *replication.Standby) !void {
    const last = (try source.historyPosition()).k;
    var k = standby.positions().received.k;
    while (k < last) {
        k += 1;
        const bytes = try source.readEnvelope(testing.allocator, standby.positions().received.history_id, k);
        defer testing.allocator.free(bytes);
        try standby.receive(bytes);
    }
    _ = try standby.apply(0);
    try testing.expectEqual(last, standby.positions().applied.k);
}

fn queryText(db: *Database, buffer: []u8, sql: [:0]const u8) ![]const u8 {
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    const text = stmt.columnText(0);
    @memcpy(buffer[0..text.len], text);
    return buffer[0..text.len];
}

/// The standby reads what the source reads: the rows of `t` and the
/// vectors of rounds 0..rounds.
pub fn expectSame(source: *Database, standby_path: [:0]const u8, rounds: usize) !void {
    var reader = try Database.openWithOptions(standby_path, .{ .read_only = true });
    defer reader.deinit();
    const sql = "select count(*) || ':' || total(x) || ':' || (select group_concat(h, '') from (select hex(substr(y, 1, 4)) as h from t order by rowid)) from t";
    var want: [8192]u8 = undefined;
    var got: [8192]u8 = undefined;
    try testing.expectEqualStrings(try queryText(source, &want, sql), try queryText(&reader, &got, sql));
    const view = try (try reader.storeView(.vector, "vec")).vectors();
    var key: [16]u8 = undefined;
    for (0..rounds) |round| try testing.expect(try view.hasVector("vec", try std.fmt.bufPrint(&key, "r{d}", .{round})));
    try testing.expect(!try view.hasVector("vec", try std.fmt.bufPrint(&key, "r{d}", .{rounds})));
}

fn exists(path: [:0]const u8) bool {
    return std.c.access(path.ptr, std.c.F_OK) == 0;
}

test "export: a standby created from an exported bootstrap starts at its cut and follows the source" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);

    var db = try open(set.main);
    defer db.deinit();
    try write(&db, 0);
    try testing.expectEqual(@as(u64, 1), try cut(&db));
    // Commits after the last cut, still in the WALs: the export's own cut
    // and its page copy include them.
    try write(&db, 1);
    try write(&db, 2);

    const position = try db.exportBootstrap(set.bootstrap, null);
    try testing.expectEqual(@as(u64, 2), position.k);
    try testing.expectEqualSlices(u8, &(try db.historyPosition()).history_id, &position.history_id);

    try replication.Standby.create(set.standby, set.bootstrap);
    var standby = try replication.Standby.open(testing.allocator, set.standby);
    defer standby.close();
    try testing.expectEqual(position, standby.positions().applied);
    try expectSame(&db, set.standby, 3);

    // Later commits ship through the history's envelopes.
    for (3..7) |round| {
        try write(&db, round);
        if (round % 2 == 0) _ = try cut(&db);
    }
    _ = try cut(&db);
    _ = try db.checkpoint(.truncate);
    try write(&db, 7);
    _ = try cut(&db);
    try follow(&db, &standby);
    try expectSame(&db, set.standby, 8);
}

test "export: a set whose WALs are empty (every handle closed) exports at its files" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);
    {
        var db = try open(set.main);
        defer db.deinit();
        try write(&db, 0);
        _ = try cut(&db);
        try write(&db, 1);
    }
    // The last close checkpointed and removed every WAL.
    var db = try open(set.main);
    defer db.deinit();
    const position = try db.exportBootstrap(set.bootstrap, null);
    try testing.expectEqual(@as(u64, 2), position.k);
    try replication.Standby.create(set.standby, set.bootstrap);
    var standby = try replication.Standby.open(testing.allocator, set.standby);
    defer standby.close();
    try expectSame(&db, set.standby, 2);
    try write(&db, 2);
    _ = try cut(&db);
    try follow(&db, &standby);
    try expectSame(&db, set.standby, 3);
}

test "export: refusals; a failed export leaves nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);

    var db = try open(set.main);
    defer db.deinit();
    try write(&db, 0);
    _ = try db.exportBootstrap(set.bootstrap, null);
    // The destination exists.
    try testing.expectError(error.DestinationExists, db.exportBootstrap(set.bootstrap, null));
    // Inside a transaction.
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const other = try testingDbPath(&buffer, tmp.sub_path[0..], "other");
    try db.exec("begin");
    try testing.expectError(error.ObjectTransactionActive, db.exportBootstrap(other, null));
    try db.exec("rollback");
    try testing.expect(!exists(other));
    // A read-only handle.
    {
        var reader = try Database.openWithOptions(set.main, .{ .read_only = true });
        defer reader.deinit();
        try testing.expectError(error.ReadOnly, reader.exportBootstrap(other, null));
    }
    try testing.expect(!exists(other));

    // A set without replication.
    var plain_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const plain = try testingDbPath(&plain_buffer, tmp.sub_path[0..], "plain.zova");
    var plain_db = try Database.create(plain);
    defer plain_db.deinit();
    try testing.expectError(error.Misuse, plain_db.exportBootstrap(other, null));
    try testing.expect(!exists(other));
}

const Runner = struct {
    producer: *replication.Producer,
    result: ?anyerror = null,
    thread: std.Thread = undefined,

    fn main(self: *Runner) void {
        self.producer.run() catch |err| {
            self.result = err;
        };
    }
};

/// The source path the copy hooks below open another handle of.
var hook_main: [:0]const u8 = undefined;
var hook_k: u64 = 0;

/// During the copy: commit on another handle and wait until the producer
/// has cut it.
fn commitAndWaitForProducer() anyerror!void {
    var other = try open(hook_main);
    defer other.deinit();
    const before = (try other.historyPosition()).k;
    try write(&other, 50);
    const start = monotonicNs();
    while ((try other.historyPosition()).k <= before) {
        if (monotonicNs() - start > 10 * std.time.ns_per_s) return error.Timeout;
        sleepMs(5);
    }
    hook_k = before + 1;
}

test "every tracking call on a standby fails with ReplicationStandby" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(&tmp.sub_path);
    {
        var source = try open(set.main);
        defer source.deinit();
        _ = try source.exportBootstrap(set.bootstrap, null);
    }
    try replication.Standby.create(set.standby, set.bootstrap);
    var db = try Database.openWithOptions(set.standby, .{ .read_only = true });
    defer db.deinit();
    const refused = error.ReplicationStandby;
    const a = testing.allocator;
    for ([_]bool{ false, true }) |in_transaction| {
        if (in_transaction) try db.begin();
        try testing.expectError(refused, db.trackTable("t", .{ .keys = 1, .bytes = 1 }));
        const detail = filesystem.takeDetail(refused) orelse return error.TestExpectedDetail;
        try testing.expect(std.mem.indexOf(u8, detail, "use the source") != null);
        try testing.expectError(refused, db.untrackTable("t"));
        try testing.expectError(refused, db.setTrackingBudgets("t", .{ .keys = 1, .bytes = 1 }));
        try testing.expectError(refused, db.registerTrackingConsumer("t", "c", .{}));
        try testing.expectError(refused, db.unregisterTrackingConsumer("t", "c"));
        try testing.expectError(refused, db.trackingConsumerExpiry("t", "c"));
        try testing.expectError(refused, db.readTrackingPage(a, "t", "c", null, .{}));
        try testing.expectError(refused, db.acknowledgeTracking("t", "c", 0));
        try testing.expectError(refused, db.maintainTracking("t"));
        try testing.expectError(refused, db.resetTracking("t"));
        try testing.expectError(refused, db.trackingStatus(a, "t", .{}));
        // A build writes, and its status is an ordinary read.
        try testing.expectError(error.ReadOnly, db.startIndexBuild(a, "create index ix on t(x)", .{}, null));
        try testing.expectEqual(@as(usize, 0), (try db.listIndexBuilds(a)).len);
        if (in_transaction) try db.commit();
    }
}

test "export: a producer cuts k+1 while the export copies; the standby receives k+1 onward" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);

    var producer = try replication.Producer.open(set.main, .{ .min_cut_interval_ms = 1 });
    defer producer.close();
    var runner: Runner = .{ .producer = &producer };
    runner.thread = try std.Thread.spawn(.{}, Runner.main, .{&runner});
    var joined = false;
    defer if (!joined) {
        producer.stop();
        runner.thread.join();
    };

    var db = try open(set.main);
    defer db.deinit();
    for (0..3) |round| try write(&db, round);

    hook_main = set.main;
    replication_export.test_during_copy = commitAndWaitForProducer;
    defer replication_export.test_during_copy = null;
    const position = try db.exportBootstrap(set.bootstrap, null);
    replication_export.test_during_copy = null;
    // The producer cut the hook's commit after the export's cut: in k+1,
    // or later when a cut the producer decided on before the export's cut
    // came after it as an empty envelope (see the next test).
    try testing.expect(hook_k > position.k);

    try replication.Standby.create(set.standby, set.bootstrap);
    var standby = try replication.Standby.open(testing.allocator, set.standby);
    defer standby.close();
    try testing.expectEqual(position, standby.positions().applied);

    for (3..6) |round| try write(&db, round);
    producer.stop();
    runner.thread.join();
    joined = true;
    try testing.expectEqual(@as(?anyerror, null), runner.result);
    _ = try cut(&db);
    try follow(&db, &standby);
    try expectSame(&db, set.standby, 6);
    // Round 50 came through envelope k+1.
    var reader = try Database.openWithOptions(set.standby, .{ .read_only = true });
    defer reader.deinit();
    try testing.expect(try (try (try reader.storeView(.vector, "vec")).vectors()).hasVector("vec", "r50"));
}

// A producer decides to cut from a status read before it takes the history
// lock. When the export's cut takes the pending frames in between, the
// producer's cut comes after it with nothing new: an empty envelope k+1.
// The standby made from the bootstrap applies it and the envelopes after it.
test "export: an empty cut right after the export's cut; the standby follows through it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);

    var db = try open(set.main);
    defer db.deinit();
    for (0..3) |round| try write(&db, round);
    // The producer's decision: frames are waiting to be cut.
    const st = (try db.replicationStatus(testing.allocator));
    try testing.expect(st.copy_lag_bytes != 0 or st.retained_bytes != 0);
    const position = try db.exportBootstrap(set.bootstrap, null);
    // The producer's cut, after the export's: nothing new since cut k.
    try testing.expectEqual(position.k + 1, try cut(&db));
    const empty = try db.readEnvelope(testing.allocator, position.history_id, position.k + 1);
    defer testing.allocator.free(empty);
    try write(&db, 50);
    try testing.expectEqual(position.k + 2, try cut(&db));

    try replication.Standby.create(set.standby, set.bootstrap);
    var standby = try replication.Standby.open(testing.allocator, set.standby);
    defer standby.close();
    try testing.expectEqual(position, standby.positions().applied);
    try follow(&db, &standby);
    try testing.expectEqual(position.k + 2, standby.positions().applied.k);
    try expectSame(&db, set.standby, 3);
    var reader = try Database.openWithOptions(set.standby, .{ .read_only = true });
    defer reader.deinit();
    try testing.expect(try (try (try reader.storeView(.vector, "vec")).vectors()).hasVector("vec", "r50"));
}

/// During the copy: invalidate the history from another handle, as the
/// invalidate policy does when a restart cannot copy every frame.
fn invalidateHistory() anyerror!void {
    var other = try open(hook_main);
    defer other.deinit();
    try other.setReplicationOptions(.{ .copy_lag_limit_bytes = 1 });
    try write(&other, 60);
    other.cwal_conn.?.repl.?.fail_copy = true;
    _ = try other.checkpoint(.truncate);
    try testing.expect((try other.replicationStatus(testing.allocator)).invalidated);
}

test "export: a history invalidated during the copy fails the export, and no bootstrap is left" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);

    var db = try open(set.main);
    defer db.deinit();
    try write(&db, 0);
    hook_main = set.main;
    replication_export.test_during_copy = invalidateHistory;
    defer replication_export.test_during_copy = null;
    try testing.expectError(error.ReplicationHistoryInvalidated, db.exportBootstrap(set.bootstrap, null));
    replication_export.test_during_copy = null;
    try testing.expect(!exists(set.bootstrap));

    // An invalidated history exports nothing either.
    try testing.expectError(error.ReplicationHistoryInvalidated, db.exportBootstrap(set.bootstrap, null));
    try testing.expect(!exists(set.bootstrap));
}

/// During the copy: a re-mint, a bind and an unbind on another handle are
/// refused (the bind and the unbind with `Busy`, #575 and #594: they may
/// come after the export), so
/// the history and the members stay those of the export's cut.
fn changeHistoryOrMembers() anyerror!void {
    var other = try open(hook_main);
    defer other.deinit();
    try testing.expectError(error.Busy, other.remintHistory());
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buffer, "{s}-two.zova", .{hook_main}, 0);
    try zova.createVectorStore(path);
    try testing.expectError(error.Busy, other.bindNamedStore(.vector, "two", path));
    try testing.expect(!try cwal_set.isProtected(path));
    try testing.expectError(error.Busy, other.unbindNamedStore(.vector, "vec"));
    try write(&other, 70);
}

test "export: a re-mint, a bind and an unbind during the copy are refused; the export completes on its cut's members" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);

    var db = try open(set.main);
    defer db.deinit();
    for (0..2) |round| try write(&db, round);
    const before = try db.historyPosition();
    hook_main = set.main;
    replication_export.test_during_copy = changeHistoryOrMembers;
    defer replication_export.test_during_copy = null;
    const position = try db.exportBootstrap(set.bootstrap, null);
    replication_export.test_during_copy = null;
    try testing.expectEqualSlices(u8, &before.history_id, &position.history_id);

    try replication.Standby.create(set.standby, set.bootstrap);
    var standby = try replication.Standby.open(testing.allocator, set.standby);
    defer standby.close();
    // Round 70, committed during the copy, is after the cut.
    try write(&db, 2);
    _ = try cut(&db);
    try follow(&db, &standby);
    try expectSame(&db, set.standby, 3);
    var reader = try Database.openWithOptions(set.standby, .{ .read_only = true });
    defer reader.deinit();
    try testing.expect(try (try (try reader.storeView(.vector, "vec")).vectors()).hasVector("vec", "r70"));
}

test "zova_page_read: refuses a b-tree without a transaction, a wrong size, temp and a page past the end" {
    if (!cwal_set.available) return error.SkipZigTest;
    var db: ?*c.sqlite3 = null;
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &db));
    defer _ = c.sqlite3_close(db);
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, "pragma page_size=4096; create table t(x); insert into t values (1)", null, null, null));
    var page: [4096]u8 = undefined;
    try testing.expectEqual(c.SQLITE_MISUSE, zova_page_read(db, "main", 1, &page, page.len));
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, "begin; select count(*) from t", null, null, null));
    try testing.expectEqual(c.SQLITE_OK, zova_page_read(db, "main", 1, &page, page.len));
    try testing.expectEqualStrings("SQLite format 3\x00", page[0..16]);
    try testing.expectEqual(c.SQLITE_RANGE, zova_page_read(db, "main", 1, &page, 1024));
    try testing.expectEqual(c.SQLITE_RANGE, zova_page_read(db, "main", 3, &page, page.len));
    try testing.expectEqual(c.SQLITE_RANGE, zova_page_read(db, "main", 0, &page, page.len));
    try testing.expectEqual(c.SQLITE_ERROR, zova_page_read(db, "temp", 1, &page, page.len));
    try testing.expectEqual(c.SQLITE_ERROR, zova_page_read(db, "nope", 1, &page, page.len));
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, "commit", null, null, null));
}

const node_state = if (cwal_set.available) @import("cwal/node_state.zig") else struct {};

/// Each override of a promoted node carries the source's 64-bit incarnation
/// (random, so above UINT32_MAX but for a 2^-32 chance), the number its
/// path names.
fn expectFullWidth(node: *const node_state.State) !void {
    try testing.expect(node.override_count > 0);
    for (node.overrideSlice()) |*o| {
        var suffix: [32]u8 = undefined;
        try testing.expect(std.mem.endsWith(u8, o.path(), try std.fmt.bufPrint(&suffix, "-{d}.zova", .{o.incarnation})));
    }
}

/// The vector store `vec` of `db` is a file under `<main>-stores/members/`.
pub fn expectStoreUnder(db: *Database, main: [:0]const u8) !void {
    var info = (try db.namedStoreInfo(testing.allocator, .vector, "vec")).?;
    defer info.deinit(testing.allocator);
    var real: [std.c.PATH_MAX]u8 = undefined;
    var prefix: [std.fs.max_path_bytes]u8 = undefined;
    const want = try std.fmt.bufPrint(&prefix, "{s}-stores/members/", .{std.mem.span(std.c.realpath(main.ptr, &real).?)});
    try testing.expect(std.mem.startsWith(u8, info.path, want));
}

test "promotion A to B to C: each promotion ends its history in the node state, and each node routes its own files" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const c_main = try testingDbPath(&buffers[0], tmp.sub_path[0..], "c.zova");
    const c_bootstrap = try testingDbPath(&buffers[1], tmp.sub_path[0..], "bootstrap-c");

    // A replicates to B; B is promoted.
    var a_history: [16]u8 = undefined;
    {
        var a = try open(set.main);
        defer a.deinit();
        try write(&a, 0);
        _ = try cut(&a);
        _ = try a.exportBootstrap(set.bootstrap, null);
        try replication.Standby.create(set.standby, set.bootstrap);
        var b = try replication.Standby.open(testing.allocator, set.standby);
        try write(&a, 1);
        _ = try cut(&a);
        try follow(&a, &b);
        a_history = (try a.historyPosition()).history_id;
        const promoted = try b.promote();
        try testing.expectEqualSlices(u8, &a_history, &promoted.history_id);
    }
    const b_node = (try node_state.read(set.standby)).?;
    try testing.expectEqual(node_state.Role.promoted, b_node.role);
    try expectFullWidth(&b_node);
    try testing.expectEqualSlices(u8, &a_history, &b_node.ended.?.history_id);

    // B replicates to C; C is promoted.
    var b_history: [16]u8 = undefined;
    {
        {
            var b = try open(set.standby);
            defer b.deinit();
            try expectStoreUnder(&b, set.standby);
            try b.enableReplication(.{});
        }
        var b = try open(set.standby);
        defer b.deinit();
        try write(&b, 2);
        _ = try cut(&b);
        _ = try b.exportBootstrap(c_bootstrap, null);
        try replication.Standby.create(c_main, c_bootstrap);
        var c_standby = try replication.Standby.open(testing.allocator, c_main);
        try write(&b, 3);
        _ = try cut(&b);
        try follow(&b, &c_standby);
        b_history = (try b.historyPosition()).history_id;
        try testing.expect(!std.mem.eql(u8, &a_history, &b_history));
        const promoted = try c_standby.promote();
        try testing.expectEqualSlices(u8, &b_history, &promoted.history_id);
        // B is unchanged by C's promotion and still routes its own files.
        try expectStoreUnder(&b, set.standby);
    }
    const c_node = (try node_state.read(c_main)).?;
    try testing.expectEqual(node_state.Role.promoted, c_node.role);
    try expectFullWidth(&c_node);
    try testing.expectEqualSlices(u8, &b_history, &c_node.ended.?.history_id);
    try testing.expect(!std.mem.eql(u8, &b_node.node_id, &c_node.node_id));

    var c_db = try open(c_main);
    defer c_db.deinit();
    try expectStoreUnder(&c_db, c_main);
    const view = try (try c_db.storeView(.vector, "vec")).vectors();
    var key: [16]u8 = undefined;
    for (0..4) |round| try testing.expect(try view.hasVector("vec", try std.fmt.bufPrint(&key, "r{d}", .{round})));
    try write(&c_db, 4);
    var b = try open(set.standby);
    defer b.deinit();
    try expectStoreUnder(&b, set.standby);
    const b_view = try (try b.storeView(.vector, "vec")).vectors();
    try testing.expect(!try b_view.hasVector("vec", "r4"));
}
