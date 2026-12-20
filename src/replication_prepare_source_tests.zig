//! Prepared transactions in a source's history (#411, decisions 7.5): each
//! cut's open set O_k is the prepared holds in its snapshot; envelope k
//! carries O_k − O_(k−1) as `prepared` records (with the sidecar's images)
//! and O_(k−1) − O_k as `resolved` records (with the outcome the cut reads);
//! the `-repl` state stores O_durable with durable_k. A prepare's token
//! names the first cut whose snapshot follows the hold's install, a
//! resolution's the first after its release, and a producer cuts until
//! every token is durable. A resolution renames the sidecar to
//! `.zprep-retired`; the cut that stores an open set without it, or a
//! writer's open, deletes it.
//!
//! Prepares go through the internal API; prepare_exposure_tests.zig has the
//! public one.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const format = @import("replication_format.zig");
const replication = @import("replication.zig");
const fx = @import("replication_export_tests.zig");
const Footprint = @import("sqlite.zig").Footprint;

const Database = zova.Database;
const Xid = [16]u8;

pub fn xidOf(n: u8) Xid {
    var x: Xid = @splat(0);
    x[0] = 0x5a;
    x[15] = n;
    return x;
}

fn sleepMs(ms: u64) void {
    _ = std.c.nanosleep(&.{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) }, null);
}

fn monotonicMs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

const Member = enum { main, vec };

/// Prepare `xid` on `db`: on main a row of `t` with x = `value`, on the
/// store the vector `p<value>`.
pub fn prepare(db: *Database, member: Member, xid: Xid, value: u32) !void {
    const slot: u8 = switch (member) {
        .main => 0,
        .vec => (try db.storeView(.vector, "vec")).slot,
    };
    try db.sqlite_db.beginDeclared(Footprint.member(slot));
    errdefer db.sqlite_db.rollback() catch {};
    try db.notifications.begin();
    defer db.notifications.rollback();
    switch (member) {
        .main => {
            var sql: [96]u8 = undefined;
            try db.exec(try std.fmt.bufPrintSentinel(&sql, "insert into t values ({d}, 'p')", .{value}, 0));
        },
        .vec => {
            const view = try (try db.storeView(.vector, "vec")).vectors();
            var key: [16]u8 = undefined;
            try view.putVector("vec", try std.fmt.bufPrint(&key, "p{d}", .{value}), .{ .f32 = &.{ @floatFromInt(value), 2 } });
        },
    }
    _ = try cwal_set.prepare(db.cwal_conn.?, xid);
}

pub fn resolve(db: *Database, xid: Xid, commit_it: bool) !void {
    const r = try cwal_set.resolvePrepared(db.cwal_conn.?, xid, commit_it);
    try testing.expect(r.recorded);
}

const Rec = struct {
    kind: format.RecordKind,
    xid: Xid,
    outcome: format.Outcome = .unknown,
    wmask: u32 = 0,
    pages: usize = 0,
};

/// The records of envelope `k`.
fn records(db: *Database, k: u64, out: []Rec) !usize {
    const bytes = try db.readEnvelope(testing.allocator, (try db.historyPosition()).history_id, k);
    defer testing.allocator.free(bytes);
    const view = try format.decode(bytes);
    var it = view.records();
    var n: usize = 0;
    while (it.next()) |rec| : (n += 1) {
        out[n] = switch (rec) {
            .prepared => |p| blk: {
                var mask: u32 = 0;
                var pages: usize = 0;
                var members = p.members();
                while (members.next()) |m| {
                    mask |= @as(u32, 1) << @intCast(m.slot);
                    pages += m.page_count;
                }
                try testing.expectEqual(p.wmask, mask);
                break :blk .{ .kind = .prepared, .xid = p.xid, .wmask = p.wmask, .pages = pages };
            },
            .resolved => |r| .{ .kind = .resolved, .xid = r.xid, .outcome = r.outcome },
        };
    }
    return n;
}

fn expectRecords(db: *Database, k: u64, want: []const Rec) !void {
    var got: [16]Rec = undefined;
    const n = try records(db, k, &got);
    testing.expectEqual(want.len, n) catch |err| {
        std.debug.print("envelope {d}: {d} records, want {d}\n", .{ k, n, want.len });
        return err;
    };
    for (want, got[0..n]) |w, g| {
        try testing.expectEqual(w.kind, g.kind);
        try testing.expectEqualSlices(u8, &w.xid, &g.xid);
        try testing.expectEqual(w.outcome, g.outcome);
        if (w.kind == .prepared) {
            try testing.expectEqual(w.wmask, g.wmask);
            try testing.expect(g.pages > 0);
        }
    }
}

fn indexOf(set: []const Xid, xid: Xid) ?usize {
    for (set, 0..) |x, i| if (std.mem.eql(u8, &x, &xid)) return i;
    return null;
}

/// Replay every envelope's records from 1 to `upto`: ascending xids, a
/// `prepared` only outside the open set and with images, a `resolved` only
/// inside it and with a known outcome. Returns whether `xid` is open after
/// envelope `upto`.
pub fn openAt(db: *Database, upto: u64, xid: Xid) !bool {
    var open: [8]Xid = undefined;
    var n: usize = 0;
    var k: u64 = 1;
    while (k <= upto) : (k += 1) {
        var recs: [16]Rec = undefined;
        const count = try records(db, k, &recs);
        for (recs[0..count], 0..) |rec, i| {
            if (i > 0) try testing.expect(std.mem.order(u8, &recs[i - 1].xid, &rec.xid) == .lt);
            const at = indexOf(open[0..n], rec.xid);
            switch (rec.kind) {
                .prepared => {
                    try testing.expect(at == null);
                    try testing.expect(rec.pages > 0);
                    open[n] = rec.xid;
                    n += 1;
                },
                .resolved => {
                    try testing.expect(at != null);
                    try testing.expect(rec.outcome != .unknown);
                    open[at.?] = open[n - 1];
                    n -= 1;
                },
            }
        }
    }
    return indexOf(open[0..n], xid) != null;
}

/// The history's records agree with the open set the state stores.
fn expectStateOpenSet(db: *Database, want: []const Xid) !void {
    const state = db.cwal_conn.?.repl.?.state;
    try testing.expectEqual(want.len, state.openSet().len);
    for (want) |x| try testing.expect(indexOf(state.openSet(), x) != null);
    for (want) |x| try testing.expect(try openAt(db, state.durable_k, x));
}

fn exists(path: [:0]const u8) bool {
    return std.c.access(path.ptr, std.c.F_OK) == 0;
}

fn retiredExists(main: [:0]const u8, xid: Xid) !bool {
    var buf: [1100]u8 = undefined;
    return exists(try cwal.Conn.retiredSidecarPath(&buf, main, &xid));
}

pub fn cut(db: *Database) !u64 {
    return cwal_set.replicationCut(db.cwal_conn.?);
}

fn queryText(db: *Database, buffer: []u8, sql: [:0]const u8) ![]const u8 {
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    const text = stmt.columnText(0);
    @memcpy(buffer[0..text.len], text);
    return buffer[0..text.len];
}

/// The standby, applied up to the source's last cut, reads what the
/// source reads: `t` and the vectors `p<n>` for `n` in `keys`.
fn expectReplica(db: *Database, standby: *replication.Standby, path: [:0]const u8, keys: []const u32) !void {
    try fx.follow(db, standby);
    var reader = try Database.openWithOptions(path, .{ .read_only = true });
    defer reader.deinit();
    const sql = "select count(*) || ':' || total(x) from t";
    var want: [256]u8 = undefined;
    var got: [256]u8 = undefined;
    try testing.expectEqualStrings(try queryText(db, &want, sql), try queryText(&reader, &got, sql));
    const source = try (try db.storeView(.vector, "vec")).vectors();
    const replica = try (try reader.storeView(.vector, "vec")).vectors();
    var key: [16]u8 = undefined;
    for (keys) |n| {
        const name = try std.fmt.bufPrint(&key, "p{d}", .{n});
        try testing.expectEqual(try source.hasVector("vec", name), try replica.hasVector("vec", name));
    }
}

fn preparedRec(xid: Xid, wmask: u32) Rec {
    return .{ .kind = .prepared, .xid = xid, .wmask = wmask };
}

fn resolvedRec(xid: Xid, outcome: format.Outcome) Rec {
    return .{ .kind = .resolved, .xid = xid, .outcome = outcome };
}

test "records: prepares and resolutions between cuts land in the envelopes their tokens name; a standby replaying the history matches the source" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);

    var db = try fx.open(set.main);
    defer db.deinit();
    const conn = db.cwal_conn.?;
    const vec: u32 = @as(u32, 1) << @intCast((try db.storeView(.vector, "vec")).slot);
    try fx.write(&db, 0);
    _ = try db.exportBootstrap(set.bootstrap, null);
    try replication.Standby.create(set.standby, set.bootstrap);
    var standby = try replication.Standby.open(testing.allocator, set.standby);
    defer standby.close();
    const keys = [_]u32{ 101, 105, 106 };

    // Prepared before a cut: `prepared` in the cut its token names.
    const x1 = xidOf(1);
    try prepare(&db, .main, x1, 100);
    var token = cwal_set.preparedToken(conn);
    try testing.expectEqualSlices(u8, &(try db.historyPosition()).history_id, &token.history_id);
    try testing.expectEqual(token.k, try cut(&db));
    try expectRecords(&db, token.k, &.{preparedRec(x1, 1)});
    // Still prepared at the next cut: nothing.
    const x2 = xidOf(2);
    try prepare(&db, .vec, x2, 101);
    token = cwal_set.preparedToken(conn);
    try testing.expectEqual(token.k, try cut(&db));
    try expectRecords(&db, token.k, &.{preparedRec(x2, vec)});
    try expectStateOpenSet(&db, &.{ x1, x2 });

    // A commit: `resolved` committed in the resolution's cut, whose pages
    // hold the commit (the standby reads it there); the retired sidecar
    // stays until that cut is stored.
    try resolve(&db, x1, true);
    try testing.expect(try retiredExists(set.main, x1));
    token = cwal_set.resolvedToken(conn);
    try testing.expectEqual(token.k, try cut(&db));
    try expectRecords(&db, token.k, &.{resolvedRec(x1, .committed)});
    try testing.expect(!try retiredExists(set.main, x1));
    try expectReplica(&db, &standby, set.standby, &keys);
    try resolve(&db, x2, false);
    token = cwal_set.resolvedToken(conn);
    try testing.expectEqual(token.k, try cut(&db));
    try expectRecords(&db, token.k, &.{resolvedRec(x2, .aborted)});
    try expectStateOpenSet(&db, &.{});

    // One cut with a resolution and a prepare, ascending by xid.
    const x3 = xidOf(3);
    const x4 = xidOf(4);
    try prepare(&db, .main, x3, 102);
    _ = try cut(&db);
    try resolve(&db, x3, true);
    try prepare(&db, .main, x4, 103);
    try testing.expectEqual(cwal_set.resolvedToken(conn).k, cwal_set.preparedToken(conn).k);
    try testing.expectEqual(cwal_set.preparedToken(conn).k, try cut(&db));
    try expectRecords(&db, (try db.historyPosition()).k, &.{ resolvedRec(x3, .committed), preparedRec(x4, 1) });

    // Prepared and resolved between two cuts: no record; both tokens name
    // the next cut, which holds the commit.
    const x5 = xidOf(5);
    try prepare(&db, .vec, x5, 105);
    const prepared_k = cwal_set.preparedToken(conn).k;
    try resolve(&db, x5, true);
    try testing.expectEqual(prepared_k, cwal_set.resolvedToken(conn).k);
    try testing.expect(try retiredExists(set.main, x5));
    try testing.expectEqual(prepared_k, try cut(&db));
    try expectRecords(&db, prepared_k, &.{});
    try testing.expect(!try retiredExists(set.main, x5));
    try expectReplica(&db, &standby, set.standby, &keys);

    // Open across cuts with commits to another member and an empty cut.
    {
        const view = try (try db.storeView(.vector, "vec")).vectors();
        try view.putVector("vec", "p106", .{ .f32 = &.{ 106, 2 } });
    }
    _ = try cut(&db);
    try expectRecords(&db, (try db.historyPosition()).k, &.{});
    _ = try cut(&db);
    try expectRecords(&db, (try db.historyPosition()).k, &.{});
    try resolve(&db, x4, true);
    try testing.expectEqual(cwal_set.resolvedToken(conn).k, try cut(&db));
    try expectRecords(&db, (try db.historyPosition()).k, &.{resolvedRec(x4, .committed)});
    try expectStateOpenSet(&db, &.{});
    _ = try openAt(&db, (try db.historyPosition()).k, x1);
    try expectReplica(&db, &standby, set.standby, &keys);
}

/// The open set is stored with its cut: a handle that loads the state
/// afresh does not emit the record again (`repl-no-open-set`).
pub fn checkOpenSetStored() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    const x = xidOf(6);
    {
        var db = try fx.open(set.main);
        defer db.deinit();
        try prepare(&db, .main, x, 150);
        try testing.expectEqual(cwal_set.preparedToken(db.cwal_conn.?).k, try cut(&db));
    }
    var db = try fx.open(set.main);
    defer db.deinit();
    try expectRecords(&db, try cut(&db), &.{});
    try expectStateOpenSet(&db, &.{x});
    try resolve(&db, x, false);
    try expectRecords(&db, try cut(&db), &.{resolvedRec(x, .aborted)});
}

test "open set: stored with its cut, so a later handle's cut continues it" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkOpenSetStored();
}

// -- Hooks ------------------------------------------------------------------

var hook_at: []const u8 = "";
var hook_run: ?*const fn () anyerror!void = null;
var hook_err: ?anyerror = null;
var hook_db: *Database = undefined;
var hook_other: *Database = undefined;
var hook_third: *Database = undefined;
var hook_xid: Xid = undefined;

/// The producer's idle gate (#411 wake tests): while armed, the producer
/// stops at `producer-idle`, after it read the commit sequence it will
/// wait on, until the test opens the gate.
const IdleGate = struct {
    armed: std.atomic.Value(bool) = .init(false),
    held: std.atomic.Value(bool) = .init(false),

    fn hit(g: *IdleGate) void {
        if (!g.armed.load(.acquire)) return;
        g.held.store(true, .release);
        while (g.armed.load(.acquire)) sleepMs(1);
        g.held.store(false, .release);
    }

    /// Arm the gate and wait until the producer is held at it.
    fn hold(g: *IdleGate, ms: u64) !void {
        g.armed.store(true, .release);
        const start = monotonicMs();
        while (!g.held.load(.acquire)) {
            if (monotonicMs() - start > ms) return error.ProducerNotIdle;
            sleepMs(1);
        }
    }

    /// Open the gate: the producer waits on the sequence it read, with its
    /// whole idle second ahead.
    fn open(g: *IdleGate) void {
        g.armed.store(false, .release);
        while (g.held.load(.acquire)) sleepMs(1);
    }
};
var idle_gate: IdleGate = .{};

fn hookPoint(name: []const u8) void {
    if (std.mem.eql(u8, name, "producer-idle")) return idle_gate.hit();
    const run = hook_run orelse return;
    if (!std.mem.eql(u8, name, hook_at)) return;
    hook_run = null;
    run() catch |err| {
        hook_err = err;
    };
}

pub fn arm(at: []const u8, run: *const fn () anyerror!void) void {
    hook_at = at;
    hook_err = null;
    hook_run = run;
    cwal.test_delay.point_hook = hookPoint;
}

/// Disarm; fail if the hook ran into an error or did not run.
pub fn disarm() !void {
    cwal.test_delay.point_hook = null;
    const missed = hook_run != null;
    hook_run = null;
    if (hook_err) |err| return err;
    if (missed) return error.HookNotReached;
}

fn prepareOther() anyerror!void {
    try prepare(hook_other, .main, hook_xid, 200);
}

fn resolveOther() anyerror!void {
    try resolve(hook_other, hook_xid, true);
}

/// A hold installed or released after a cut's announcement, inside its
/// snapshot window, gets the next cut's token; `cut-announce-after-snap`
/// (the announcement after the snapshot) gives it this cut, which does
/// not contain it.
pub fn checkAnnounce() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try fx.open(set.main);
    defer db.deinit();
    var other = try fx.open(set.main);
    defer other.deinit();
    hook_other = &other;
    hook_xid = xidOf(7);

    arm("cut-snapped", prepareOther);
    const k = cut(&db);
    try disarm();
    _ = try k;
    const prepared = cwal_set.preparedToken(other.cwal_conn.?);
    while ((try db.historyPosition()).k < prepared.k) _ = try cut(&db);
    try testing.expect(try openAt(&db, prepared.k, hook_xid));

    arm("cut-snapped", resolveOther);
    const k2 = cut(&db);
    try disarm();
    _ = try k2;
    const resolved = cwal_set.resolvedToken(other.cwal_conn.?);
    while ((try db.historyPosition()).k < resolved.k) _ = try cut(&db);
    try testing.expect(!try openAt(&db, resolved.k, hook_xid));
}

test "tokens: a hold installed or released inside a cut's snapshot window names a cut that contains it" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkAnnounce();
}

/// The producer in a thread of its own.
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

fn waitFor(db: *Database, k: u64, limit_ms: u64) !void {
    const start = monotonicMs();
    while ((try db.historyPosition()).k < k) {
        if (monotonicMs() - start > limit_ms) {
            std.debug.print("cut {d} did not come within {d} ms (at {d})\n", .{ k, limit_ms, (try db.historyPosition()).k });
            return error.TokenNotReached;
        }
        sleepMs(2);
    }
}

/// A prepare after a cut's announcement and before its snapshot: the
/// snapshot holds it, but its token names the next cut, which has no page
/// change. A producer must still cut it (`token-no-want` idles), also when
/// the first attempt at the cut fails and is retried with the same k.
pub fn checkTokenWait(fail_first: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try fx.open(set.main);
    defer db.deinit();
    var other = try fx.open(set.main);
    defer other.deinit();
    hook_other = &other;
    hook_xid = xidOf(8);
    const before = (try db.historyPosition()).k;

    if (fail_first) {
        // The cut's state store fails before writing its slot: k is not
        // durable, the handle is poisoned, and the retry takes k again.
        db.cwal_conn.?.repl.?.file.fail_before_write = true;
    }
    arm("cut-announced", prepareOther);
    const first = cut(&db);
    try disarm();
    const token = cwal_set.preparedToken(other.cwal_conn.?);
    try testing.expectEqual(before + 2, token.k);
    if (fail_first) {
        try testing.expectError(error.CantOpen, first);
        var retry = try fx.open(set.main);
        defer retry.deinit();
        try testing.expectEqual(before + 1, try cut(&retry));
    } else try testing.expectEqual(before + 1, try first);
    // Its snapshot already holds the prepare.
    try expectRecords(&other, before + 1, &.{preparedRec(hook_xid, 1)});

    var p = try replication.Producer.open(set.main, .{ .min_cut_interval_ms = 20 });
    defer p.close();
    var runner: Runner = .{ .producer = &p };
    runner.thread = try std.Thread.spawn(.{}, Runner.main, .{&runner});
    defer {
        p.stop();
        runner.thread.join();
    }
    try waitFor(&other, token.k, 3000);
    try expectRecords(&other, token.k, &.{});
    try testing.expectEqual(@as(?anyerror, null), runner.result);
}

test "tokens: a token whose cut has no page change is cut by the producer, also after a failed attempt at the cut before it" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkTokenWait(false);
    try checkTokenWait(true);
}

fn expectHoldInstalled() anyerror!void {
    const holds = hook_db.cwal_conn.?.holdsNow();
    for (holds) |h| {
        if (h.state == 2 and std.mem.eql(u8, &h.xid, &hook_xid)) return;
    }
    return error.WakeBeforeHold;
}

/// The position before the resolution that `holdIdleProducer` runs in.
var hook_before: u64 = 0;

fn holdIdleProducer() anyerror!void {
    // The producer cuts the resolution's commit and is held idle before
    // the hold is released. It may have cut it before this runs.
    try waitFor(hook_db, hook_before + 1, 3000);
    try idle_gate.hold(3000);
}

/// An idle producer is woken by a prepare (its commit's WAL hook runs after
/// the hold is installed) and by a hold's release, which comes after the
/// resolution's commit (`release-no-wake`: it sleeps out its idle second). The producer is held
/// at its idle point, with the commit sequence it will wait on already
/// read, while each change is made; the 500 ms bound starts once it waits.
pub fn checkWake() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try fx.open(set.main);
    defer db.deinit();
    var p = try replication.Producer.open(set.main, .{ .min_cut_interval_ms = 20 });
    defer p.close();
    var runner: Runner = .{ .producer = &p };
    errdefer if (runner.result) |err| std.debug.print("producer: {s}\n", .{@errorName(err)});
    cwal.test_delay.point_hook = hookPoint;
    defer {
        idle_gate.open();
        cwal.test_delay.point_hook = null;
    }
    runner.thread = try std.Thread.spawn(.{}, Runner.main, .{&runner});
    defer {
        idle_gate.open();
        p.stop();
        runner.thread.join();
    }
    const xid = xidOf(9);
    try idle_gate.hold(3000);
    // The prepare's wake is its commit's WAL hook: the hold is installed
    // (state 2) when it runs, or a producer it wakes could idle again
    // without the hold.
    hook_db = &db;
    hook_xid = xid;
    arm("repl-wal-hook", expectHoldInstalled);
    const prepared = prepare(&db, .main, xid, 300);
    try disarm();
    try prepared;
    cwal.test_delay.point_hook = hookPoint;
    idle_gate.open();
    try waitFor(&db, cwal_set.preparedToken(db.cwal_conn.?).k, 500);

    hook_before = (try db.historyPosition()).k;
    arm("resolve-before-release", holdIdleProducer);
    const resolved = resolve(&db, xid, true);
    idle_gate.open();
    try disarm();
    try resolved;
    try waitFor(&db, cwal_set.resolvedToken(db.cwal_conn.?).k, 500);
    try testing.expect(!try openAt(&db, (try db.historyPosition()).k, xid));
    try testing.expectEqual(@as(?anyerror, null), runner.result);
}

test "producer: a prepare and a release wake an idle producer" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkWake();
}

var hook_path: [:0]const u8 = "";
/// What `releaseByOpen` does after the release: prepare `hook_other_xid`
/// in the freed hold, and cut.
var hook_reuse = false;
const hook_other_xid = xidOf(13);

/// A writer opens while a resolver is between its commit and its own
/// release: the open's sweep releases the hold.
fn releaseByOpen() anyerror!void {
    var opened = try fx.open(hook_path);
    defer opened.deinit();
    try testing.expectEqual(@as(u64, 1), opened.cwal_conn.?.stats.swept);
    if (!hook_reuse) return;
    try prepare(&opened, .vec, hook_other_xid, 601);
    // In the same hold as the resolved one.
    try testing.expectEqualSlices(u8, &hook_other_xid, &hook_db.cwal_conn.?.holdsNow()[0].xid);
    _ = try cut(&opened);
}

/// A resolution whose hold another writer's open released first still has
/// a token, of a cut that contains the resolution, also when another
/// prepare has the hold by then and a cut was taken (`release-gone-no-token`:
/// no history and k 0).
pub fn checkReleasedByOpen() !void {
    for ([_][]const u8{ "resolve-before-unlink", "resolve-before-release" }) |at| {
        for ([_]bool{ true, false }) |commit_it| {
            for ([_]bool{ false, true }) |reuse| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var set: fx.Set = .{};
                try set.create(tmp.sub_path[0..]);
                var db = try fx.open(set.main);
                defer db.deinit();
                const conn = db.cwal_conn.?;
                const xid = xidOf(12);
                try prepare(&db, .main, xid, 600);
                try testing.expectEqualSlices(u8, &xid, &conn.holdsNow()[0].xid);
                _ = try cut(&db);
                hook_db = &db;
                hook_path = set.main;
                hook_reuse = reuse;
                arm(at, releaseByOpen);
                const resolved = resolve(&db, xid, commit_it);
                try disarm();
                try resolved;
                const token = cwal_set.resolvedToken(conn);
                try testing.expectEqualSlices(u8, &(try db.historyPosition()).history_id, &token.history_id);
                // Cutting it takes one cut, and that one is owed.
                try testing.expect(try cwal_set.replicationCutOwed(conn));
                try testing.expectEqual(token.k, try cut(&db));
                try testing.expect(!try openAt(&db, token.k, xid));
                try testing.expectEqual(reuse, try openAt(&db, token.k, hook_other_xid));
                const outcome: format.Outcome = if (commit_it) .committed else .aborted;
                const first = if (reuse) token.k - 1 else token.k;
                var recs: [4]Rec = undefined;
                const n = try records(&db, first, &recs);
                try testing.expectEqual(@as(usize, if (reuse) 2 else 1), n);
                try testing.expectEqualSlices(u8, &xid, &recs[0].xid);
                try testing.expectEqual(outcome, recs[0].outcome);
                try testing.expect(!try cwal_set.replicationCutOwed(conn));
            }
        }
    }
}

/// A writer's open releases the hold, the producer cuts the release and
/// goes idle: it owes nothing when the resolver takes its own token.
fn releaseByOpenThenIdle() anyerror!void {
    try releaseByOpen();
    const start = monotonicMs();
    while (try cwal_set.replicationCutOwed(hook_db.cwal_conn.?)) {
        if (monotonicMs() - start > 5000) return error.ReleaseNotCut;
        sleepMs(1);
    }
    try idle_gate.hold(3000);
}

/// The token of a resolution whose hold was released first wakes an idle
/// producer too (`release-no-wake`).
pub fn checkReleasedByOpenWake() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try fx.open(set.main);
    defer db.deinit();
    const xid = xidOf(14);
    try prepare(&db, .main, xid, 602);
    var p = try replication.Producer.open(set.main, .{ .min_cut_interval_ms = 20 });
    defer p.close();
    var runner: Runner = .{ .producer = &p };
    runner.thread = try std.Thread.spawn(.{}, Runner.main, .{&runner});
    defer {
        idle_gate.open();
        cwal.test_delay.point_hook = null;
        p.stop();
        runner.thread.join();
    }
    hook_db = &db;
    hook_path = set.main;
    hook_reuse = false;
    arm("resolve-before-release", releaseByOpenThenIdle);
    const resolved = resolve(&db, xid, true);
    idle_gate.open();
    try disarm();
    try resolved;
    const token = cwal_set.resolvedToken(db.cwal_conn.?);
    try waitFor(&db, token.k, 500);
    try testing.expect(!try openAt(&db, token.k, xid));
    try testing.expectEqual(@as(?anyerror, null), runner.result);
}

test "producer: the token of a resolution whose hold was released first wakes an idle producer" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkReleasedByOpenWake();
}

test "tokens: a resolution whose hold another writer's open released first names a cut that contains it" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkReleasedByOpen();
}

fn resolveAndSweep() anyerror!void {
    try resolve(hook_other, hook_xid, true);
    hook_third.cwal_conn.?.sweepRetired();
}

fn sweepAndCut() anyerror!void {
    hook_third.cwal_conn.?.sweepRetired();
    const k = try cut(hook_other);
    try expectRecords(hook_other, k, &.{preparedRec(hook_xid, 1)});
}

/// A cut whose snapshot holds a prepare that is resolved before the cut
/// reads its images reads the retired sidecar, which a writer open's sweep
/// meanwhile leaves alone: skipped while a cut holds the history lock
/// (`sweep-no-lock` deletes it), and kept while the hold is in place
/// (`sweep-ignores-holds` deletes it). The cut keeps it while the stored
/// open set has it (`retired-delete-early`); a resolution without rename
/// leaves the cut no image (`retire-unlinks`).
pub fn checkSweep() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try fx.open(set.main);
    defer db.deinit();
    var other = try fx.open(set.main);
    defer other.deinit();
    var third = try fx.open(set.main);
    defer third.deinit();
    hook_other = &other;
    hook_third = &third;

    // Resolved and swept between the cut's snapshot and its records.
    hook_xid = xidOf(10);
    try prepare(&other, .main, hook_xid, 400);
    arm("cut-snapped", resolveAndSweep);
    const k = cut(&db);
    try disarm();
    try expectRecords(&db, try k, &.{preparedRec(hook_xid, 1)});
    try testing.expect(try retiredExists(set.main, hook_xid));
    try testing.expectEqual(cwal_set.resolvedToken(other.cwal_conn.?).k, try cut(&db));
    try expectRecords(&db, (try db.historyPosition()).k, &.{resolvedRec(hook_xid, .committed)});
    try testing.expect(!try retiredExists(set.main, hook_xid));

    // Retired with the hold still in place: a sweep keeps it, and a cut
    // then reads it.
    hook_xid = xidOf(11);
    try prepare(&db, .main, hook_xid, 401);
    arm("resolve-before-release", sweepAndCut);
    const resolved = resolve(&db, hook_xid, true);
    try disarm();
    try resolved;
    _ = try cut(&db);
    try expectRecords(&db, (try db.historyPosition()).k, &.{resolvedRec(hook_xid, .committed)});
    try testing.expect(!try retiredExists(set.main, hook_xid));
}

test "retired sidecars: a sweep during a cut and a sweep under a hold keep the image the cut reads; the cut deletes it once its open set no longer has it" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkSweep();
}

// -- Kills ------------------------------------------------------------------

/// A hold that a process left behind, retired but not released, is
/// released by the next writer's open; a running producer then cuts the
/// `resolved` record although nothing committed (`producer-ignores-holds`
/// idles).
pub fn checkRecoveredRelease() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    try inChild(set.main, "resolve-before-release", childResolve);
    var p = try replication.Producer.open(set.main, .{ .min_cut_interval_ms = 20 });
    defer p.close();
    var runner: Runner = .{ .producer = &p };
    runner.thread = try std.Thread.spawn(.{}, Runner.main, .{&runner});
    defer {
        p.stop();
        runner.thread.join();
    }
    var db = try fx.open(set.main);
    defer db.deinit();
    const start = monotonicMs();
    while (try openAt(&db, (try db.historyPosition()).k, kill_xid)) {
        if (monotonicMs() - start > 3000) return error.ResolvedNotCut;
        sleepMs(5);
    }
    try testing.expectEqual(@as(?anyerror, null), runner.result);
}

fn childPrepareDies(main: [:0]const u8) anyerror!void {
    var db = try fx.open(main);
    _ = try cut(&db);
    try prepare(&db, .main, kill_xid, 510);
}

/// A prepare whose process dies before any cut: the next opener alone
/// rebuilds its hold from the sidecar with the shared page zeroed, so no
/// token is owed and no commit follows. The producer still cuts it,
/// because the holds differ from the stored open set
/// (`producer-ignores-holds` idles).
pub fn checkRecoveredHold() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    try inChild(set.main, "", childPrepareDies);
    var p = try replication.Producer.open(set.main, .{ .min_cut_interval_ms = 20 });
    defer p.close();
    var runner: Runner = .{ .producer = &p };
    runner.thread = try std.Thread.spawn(.{}, Runner.main, .{&runner});
    defer {
        p.stop();
        runner.thread.join();
    }
    var db = try fx.open(set.main);
    defer db.deinit();
    const start = monotonicMs();
    while (!try openAt(&db, (try db.historyPosition()).k, kill_xid)) {
        if (monotonicMs() - start > 3000) return error.PreparedNotCut;
        sleepMs(5);
    }
    try testing.expectEqual(@as(?anyerror, null), runner.result);
}

test "producer: a hold rebuilt from its sidecar after every handle died is cut without a commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkRecoveredHold();
}

test "producer: a hold released by recovery is cut without a commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkRecoveredRelease();
}

var kill_at: []const u8 = "";

fn exitAt(name: []const u8) void {
    if (std.mem.eql(u8, name, kill_at)) cwal.test_delay.exitAt(name);
}

/// Run `body` in a child that exits at `at` (or at its end, with no
/// handle closed); fail unless it exited 0.
pub fn inChild(main: [:0]const u8, at: []const u8, body: *const fn (main: [:0]const u8) anyerror!void) !void {
    const pid = std.c.fork();
    if (pid < 0) return error.Fork;
    if (pid == 0) {
        kill_at = at;
        cwal.test_delay.point_hook = exitAt;
        body(main) catch |err| {
            std.debug.print("child: {s}\n", .{@errorName(err)});
            std.c._exit(3);
        };
        std.c._exit(if (at.len == 0) 0 else 4);
    }
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try testing.expectEqual(@as(c_int, 0), status);
}

const kill_xid = xidOf(12);

fn childResolve(main: [:0]const u8) anyerror!void {
    var db = try fx.open(main);
    try prepare(&db, .main, kill_xid, 500);
    _ = try cut(&db);
    try resolve(&db, kill_xid, true);
}

fn childResolveCut(main: [:0]const u8) anyerror!void {
    try childResolve(main);
    // The first cut passed this point too.
    kill_at = "repl-cut-before-retired";
    var db = try fx.open(main);
    _ = try cut(&db);
}

/// After the child: the next cut emits `resolved` committed (unless the
/// child's cut did), the commit is visible, and no retired sidecar is left.
fn expectResolvedAfterKill(main: [:0]const u8) !void {
    var db = try fx.open(main);
    defer db.deinit();
    const last = (try db.historyPosition()).k;
    var recs: [16]Rec = undefined;
    if (try records(&db, last, &recs) == 1 and recs[0].kind == .resolved) {
        try testing.expectEqual(format.Outcome.committed, recs[0].outcome);
    } else {
        try testing.expectEqual(last + 1, try cut(&db));
        try expectRecords(&db, last + 1, &.{resolvedRec(kill_xid, .committed)});
    }
    try testing.expect(!try openAt(&db, (try db.historyPosition()).k, kill_xid));
    try testing.expect(!try retiredExists(main, kill_xid));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("1", try queryText(&db, &buf, "select count(*) from t where x = 500"));
}

test "kills: between release and cut, between retire and release, and between the cut's state store and its deletion, the history still resolves the prepare and no retired sidecar stays" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Case = struct { at: []const u8, body: *const fn (main: [:0]const u8) anyerror!void };
    const cases = [_]Case{
        .{ .at = "", .body = childResolve },
        .{ .at = "resolve-before-release", .body = childResolve },
        .{ .at = "", .body = childResolveCut },
    };
    for (cases) |case| {
        // `repl-cut-before-retired` is a crash point of hook builds only.
        if (case.body == &childResolveCut and !cwal.hooks) continue;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var set: fx.Set = .{};
        try set.create(tmp.sub_path[0..]);
        try inChild(set.main, case.at, case.body);
        if (case.body == &childResolveCut) {
            // Stored without the prepare, not yet deleted: a writer's
            // open deletes it.
            try testing.expect(try retiredExists(set.main, kill_xid));
        }
        expectResolvedAfterKill(set.main) catch |err| {
            std.debug.print("kill at '{s}'\n", .{case.at});
            return err;
        };
    }
}

fn touch(path: [:0]const u8) !void {
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return error.Io;
    _ = std.c.close(fd);
}

test "retired count: ids with a temp leftover or a retired sidecar, each once; never a live sidecar" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    {
        // A live sidecar: an outstanding prepare.
        var db = try fx.open(set.main);
        defer db.deinit();
        try prepare(&db, .main, xidOf(20), 600);
    }
    try testing.expectEqual(@as(usize, 0), try zova.retiredPreparedSidecars(set.main));
    var buf: [1100]u8 = undefined;
    // Retired only, temp only, and both for one id.
    try touch(try cwal.Conn.retiredSidecarPath(&buf, set.main, &xidOf(21)));
    try touch(try cwal.Conn.sidecarPath(&buf, set.main, &xidOf(22), true));
    try touch(try cwal.Conn.retiredSidecarPath(&buf, set.main, &xidOf(23)));
    try touch(try cwal.Conn.sidecarPath(&buf, set.main, &xidOf(23), true));
    try testing.expectEqual(@as(usize, 3), try zova.retiredPreparedSidecars(set.main));
}

const recovery_xids = [_]Xid{ xidOf(30), xidOf(31) };

fn childCutKilled(main: [:0]const u8) anyerror!void {
    const at = kill_at;
    kill_at = "";
    var db = try fx.open(main);
    try prepare(&db, .main, recovery_xids[0], 700);
    _ = try cut(&db);
    try prepare(&db, .vec, recovery_xids[1], 701);
    kill_at = at;
    _ = try cut(&db);
}

/// The cut points a process can die at, from its announcement to the
/// retired-sidecar deletion after its state store (hook builds).
pub const cut_kill_points = [_][]const u8{
    "cut-announced",           "cut-snapped",      "repl-cut-appended",  "repl-cut-synced",
    "repl-cut-counted",        "repl-state-write", "repl-state_written", "repl-state_synced",
    "repl-cut-before-retired",
};

/// A process dies at `at` in the cut that adds the second prepare to the
/// open set. The state a new handle loads from the file has the exact open
/// set of its durable cut (the first prepare alone before that cut's store,
/// both after it), as the history's records give it, and the next cut
/// continues it: no duplicate and no lost record.
pub fn checkOpenSetRecovery(at: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    const pid = std.c.fork();
    if (pid < 0) return error.Fork;
    if (pid == 0) {
        kill_at = at;
        cwal.test_delay.point_hook = exitAt;
        childCutKilled(set.main) catch std.c._exit(3);
        std.c._exit(4);
    }
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try testing.expectEqual(@as(c_int, 0), status);
    try expectOpenSetRecovered(set.main);
}

/// The cut's operations that power loss is injected at (#370 S1 step 3):
/// the cut log's, the cut's named steps and its state store.
pub const cut_loss_tags = "segment-file-create,segment-file-write,segment-file-sync,segment-file-truncate,segment-dir-op,segment-dir-sync," ++
    "repl-cut-appended,repl-cut-synced,repl-state-write,repl-state_written,repl-state_synced,repl-cut-counted,repl-cut-before-retired";

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

/// As `checkOpenSetRecovery`, with power loss at event `at` tagged
/// `cut_loss_tags` of the cut that adds the second prepare, seed
/// `seed + at`, and test mutation `mutation` from that cut on. Returns
/// whether the cut finished first.
pub fn checkOpenSetPowerLoss(at: u64, seed: u64, mutation: [:0]const u8) !bool {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    const pid = std.c.fork();
    if (pid < 0) return error.Fork;
    if (pid == 0) {
        childCutPowerLoss(set.main, at, seed, mutation) catch std.c._exit(3);
        // Writes the power-loss model still holds.
        cwal.flushPending();
        std.c._exit(0);
    }
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    const killed = status & 0x7f != 0;
    if (!killed and status != 0) return error.ChildFailed;
    try expectOpenSetRecovered(set.main);
    return !killed;
}

fn childCutPowerLoss(main: [:0]const u8, at: u64, seed: u64, mutation: [:0]const u8) anyerror!void {
    var db = try fx.open(main);
    try prepare(&db, .main, recovery_xids[0], 700);
    _ = try cut(&db);
    try prepare(&db, .vec, recovery_xids[1], 701);
    // Only what is synced from here on counts as durable.
    var at_buffer: [24]u8 = undefined;
    var seed_buffer: [24]u8 = undefined;
    _ = setenv("CWAL_POWERLOSS", "1", 1);
    _ = setenv("CWAL_CRASH_TAG", cut_loss_tags, 1);
    _ = setenv("CWAL_CRASH_AT", try std.fmt.bufPrintSentinel(&at_buffer, "{d}", .{at}, 0), 1);
    _ = setenv("CWAL_SEED", try std.fmt.bufPrintSentinel(&seed_buffer, "{d}", .{seed + at}, 0), 1);
    _ = setenv("CWAL_MUTATE", mutation, 1);
    cwal.reloadHooks();
    _ = try cut(&db);
}

/// The state a new handle loads from main's files has the exact open set
/// of its durable cut, as the history's records give it, and the next cut
/// continues it.
fn expectOpenSetRecovered(main: [:0]const u8) !void {
    var db = try fx.open(main);
    defer db.deinit();
    const r = db.cwal_conn.?.repl.?;
    const state = r.state;
    // Recorded with its cut: replaying the history to durable_k gives the
    // same set.
    for (recovery_xids, 0..) |x, i| {
        const in_state = indexOf(state.openSet(), x) != null;
        try testing.expectEqual(try openAt(&db, state.durable_k, x), in_state);
        if (i == 0) try testing.expect(in_state);
    }
    var n: usize = 0;
    for (recovery_xids) |x| {
        if (try openAt(&db, state.durable_k, x)) n += 1;
    }
    try testing.expectEqual(n, state.openSet().len);
    _ = try cut(&db);
    for (recovery_xids) |x| try testing.expect(try openAt(&db, (try db.historyPosition()).k, x));
    try testing.expectEqual(@as(usize, 2), r.state.openSet().len);
}
