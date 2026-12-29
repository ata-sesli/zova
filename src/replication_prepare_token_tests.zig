//! The tokens of prepares and resolutions (#418). A token covers a
//! resolution if every standby that received it has the recorded outcome
//! and does not hold the transaction; each check here promotes a standby at
//! exactly the token's cut and asks it. The local result never depends on
//! the token: without one that can be shown to cover the operation, a
//! replicating set answers `unavailable`, and a set without a source
//! history `not_replicated`.
//!
//! Prepares go through the internal API; prepare_exposure_tests.zig has the
//! public one.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const replication = @import("replication.zig");
const fx = @import("replication_export_tests.zig");
const src_fx = @import("replication_prepare_source_tests.zig");
const protect = if (cwal_set.available) @import("cwal/protect.zig") else struct {};
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const Footprint = @import("sqlite.zig").Footprint;

const Database = zova.Database;
const Token = replication.Token;
const Xid = [16]u8;
const xidOf = src_fx.xidOf;
const cut = src_fx.cut;

const decisions = [_]zova.PreparedDecision{ .commit, .abort };

fn outcomeOf(decision: zova.PreparedDecision) zova.PreparedOutcome {
    return if (decision == .commit) .committed else .aborted;
}

/// Prepare a row of `t` with x = `value` as `xid`.
fn prepare(db: *Database, xid: Xid, value: u32) !zova.PreparedToken {
    try db.sqlite_db.beginDeclared(Footprint.member(0));
    errdefer db.sqlite_db.rollback() catch {};
    var sql: [96]u8 = undefined;
    try db.exec(try std.fmt.bufPrintSentinel(&sql, "insert into t values ({d}, 'p')", .{value}, 0));
    return cwal_set.prepare(db.cwal_conn.?, xid);
}

fn available(token: zova.PreparedToken) !Token {
    return switch (token) {
        .available => |t| t,
        else => |state| {
            std.debug.print("token {s}\n", .{@tagName(state)});
            return error.TokenNotAvailable;
        },
    };
}

fn expectState(want: zova.PreparedTokenState, token: zova.PreparedToken) !void {
    try testing.expectEqual(want, std.meta.activeTag(token));
}

/// A set with a bootstrap of its history, taken at `from`.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    set: fx.Set,
    from: u64,
    standbys: u32,

    fn init(self: *Fixture) !Database {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.set = .{};
        self.standbys = 0;
        try self.set.create(self.tmp.sub_path[0..]);
        var db = try fx.open(self.set.main);
        errdefer db.deinit();
        try fx.write(&db, 0);
        self.from = (try db.exportBootstrap(self.set.bootstrap, null)).k;
        return db;
    }

    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
    }

    fn path(self: *Fixture, buffer: []u8) ![:0]u8 {
        var name: [32]u8 = undefined;
        self.standbys += 1;
        return testingDbPath(buffer, self.tmp.sub_path[0..], try std.fmt.bufPrint(&name, "s{d}.zova", .{self.standbys}));
    }

    /// Promote a new standby at exactly cut `k`; it is at `buffer`'s path.
    fn promoteAt(self: *Fixture, db: *Database, k: u64, buffer: []u8) ![:0]u8 {
        const main = try self.path(buffer);
        try replication.Standby.create(main, self.set.bootstrap);
        var standby = try replication.Standby.open(testing.allocator, main);
        // `promote` closes it, also when it fails.
        var standby_open = true;
        errdefer if (standby_open) standby.close();
        const id = standby.positions().received.history_id;
        var at = self.from;
        while (at < k) {
            at += 1;
            const bytes = try db.readEnvelope(testing.allocator, id, at);
            defer testing.allocator.free(bytes);
            try standby.receive(bytes);
        }
        _ = try standby.apply(0);
        standby_open = false;
        try testing.expectEqual(k, (try standby.promote()).k);
        return main;
    }

    /// `xid`'s outcome on a standby promoted at cut `k`: `prepared` while
    /// it is held there.
    fn outcomeAt(self: *Fixture, db: *Database, k: u64, xid: Xid) !zova.PreparedOutcome {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        var promoted = try fx.open(try self.promoteAt(db, k, &buffer));
        defer promoted.deinit();
        return promoted.preparedOutcome(xid);
    }

    /// `token` names the history, at most one cut is missing and then the
    /// producer owes it, and a standby at the token answers `want`.
    fn expectCovers(self: *Fixture, db: *Database, token: Token, xid: Xid, want: zova.PreparedOutcome) !void {
        const at = try db.historyPosition();
        try testing.expectEqualSlices(u8, &at.history_id, &token.history_id);
        if (token.k > at.k) {
            try testing.expectEqual(at.k + 1, token.k);
            const status = try db.replicationStatus(testing.allocator);
            try testing.expect(status.copy_lag_bytes > 0 or try cwal_set.replicationCutOwed(db.cwal_conn.?));
            try testing.expectEqual(token.k, try cut(db));
        }
        try testing.expectEqual(want, try self.outcomeAt(db, token.k, xid));
    }
};

/// `commitToken` after a prepare covers it before any cut, also in the next
/// opener alone, where the page and what it owes are gone
/// (`producer-ignores-holds`, `token-ignores-owed`: the last cut, without
/// the prepare).
pub fn checkCommitTokenPrepared() !void {
    var f: Fixture = undefined;
    var db = try f.init();
    defer f.deinit();
    var open = true;
    defer if (open) db.deinit();
    const xid = xidOf(31);
    const first = try available(try prepare(&db, xid, 700));
    try testing.expectEqual(f.from + 1, first.k);
    try testing.expectEqual(first, try db.commitToken());
    db.deinit();
    open = false;
    db = try fx.open(f.set.main);
    open = true;
    try testing.expectEqual(first.k, (try db.commitToken()).k);
    // The cut before does not have the vote.
    try testing.expectEqual(zova.PreparedOutcome.unknown, try f.outcomeAt(&db, first.k - 1, xid));
    try f.expectCovers(&db, try db.commitToken(), xid, .prepared);
    try testing.expectEqual(first.k, (try db.commitToken()).k);
}

test "commit token: covers a prepare finished before the call, before any cut and after a restart" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkCommitTokenPrepared();
}

/// Retries on another handle, with either decision: before the cut, after
/// it, and after a restart with the cut still owed.
pub fn checkRetry() !void {
    for (decisions) |decision| {
        var f: Fixture = undefined;
        var db = try f.init();
        defer f.deinit();
        defer db.deinit();
        const xid = xidOf(32);
        _ = try prepare(&db, xid, 701);
        _ = try cut(&db);
        const first = try db.resolvePrepared(xid, decision);
        try testing.expect(first.recorded);
        const token = try available(first.token);
        try testing.expectEqual(f.from + 2, token.k);
        try testing.expectEqual(token, try db.commitToken());
        {
            var other = try fx.open(f.set.main);
            defer other.deinit();
            // The other decision too: the token is the recorded outcome's.
            for (decisions) |again| {
                const retry = try other.resolvePrepared(xid, again);
                try testing.expectEqual(outcomeOf(decision), retry.outcome);
                try testing.expect(!retry.recorded);
                try testing.expectEqual(token, try available(retry.token));
            }
            try testing.expectEqual(zova.PreparedOutcome.prepared, try f.outcomeAt(&db, token.k - 1, xid));
            try f.expectCovers(&other, token, xid, outcomeOf(decision));
            // Cut: no later cut is asked for.
            try testing.expectEqual(token, try available((try other.resolvePrepared(xid, decision)).token));
        }
    }
}

test "retry: another handle's retry, with either decision, has a token that covers the recorded outcome, before and after its cut" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkRetry();
}

const child_xid = xidOf(33);

fn childResolve(comptime decision: @TypeOf(decisions[0])) fn (main: [:0]const u8) anyerror!void {
    return struct {
        fn run(main: [:0]const u8) anyerror!void {
            var db = try fx.open(main);
            _ = try prepare(&db, child_xid, 702);
            _ = try cut(&db);
            _ = try db.resolvePrepared(child_xid, decision);
        }
    }.run;
}

test "retry: after the resolving process died, also between its commit and its release, the token is the cut still owed" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "resolve-before-release" }) |at| {
        for (decisions) |decision| {
            var f: Fixture = undefined;
            var db = try f.init();
            defer f.deinit();
            db.deinit();
            switch (decision) {
                inline else => |d| try src_fx.inChild(f.set.main, at, childResolve(d)),
            }
            db = try fx.open(f.set.main);
            defer db.deinit();
            const retry = try db.resolvePrepared(child_xid, decision);
            try testing.expect(!retry.recorded);
            try testing.expectEqual(outcomeOf(decision), retry.outcome);
            const token = try available(retry.token);
            try testing.expectEqual(f.from + 2, token.k);
            try testing.expectEqual(zova.PreparedOutcome.prepared, try f.outcomeAt(&db, token.k - 1, child_xid));
            try f.expectCovers(&db, token, child_xid, outcomeOf(decision));
        }
    }
}

const lost_xid = xidOf(49);

/// The outcome is in main's database file, and frames the history has are
/// only in the WAL.
fn childResolveThenWrite(comptime decision: @TypeOf(decisions[0])) fn (main: [:0]const u8) anyerror!void {
    return struct {
        fn run(main: [:0]const u8) anyerror!void {
            var db = try fx.open(main);
            _ = try prepare(&db, lost_xid, 715);
            _ = try cut(&db);
            _ = try db.resolvePrepared(lost_xid, decision);
            _ = try cut(&db);
            _ = try db.checkpoint(.truncate);
            try db.exec("insert into t values (716, 'w')");
            _ = try cut(&db);
        }
    }.run;
}

test "retry: after a restart whose WAL does not continue the history, the outcome without a token" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (decisions) |decision| {
        var f: Fixture = undefined;
        var db = try f.init();
        defer f.deinit();
        db.deinit();
        switch (decision) {
            inline else => |d| try src_fx.inChild(f.set.main, "", childResolveThenWrite(d)),
        }
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        try std.Io.Dir.cwd().deleteFile(testing.io, try std.fmt.bufPrint(&buffer, "{s}" ++ protect.hidden_wal_suffix, .{f.set.main}));
        db = try fx.open(f.set.main);
        defer db.deinit();
        const status = try db.replicationStatus(testing.allocator);
        try testing.expect(status.invalidated);
        try testing.expectEqual(Database.ReplicationInvalidationReason.discontinuity, status.invalidation_reason);
        const retry = try db.resolvePrepared(lost_xid, decision);
        try testing.expect(!retry.recorded);
        try testing.expectEqual(outcomeOf(decision), retry.outcome);
        try expectState(.unavailable, retry.token);
    }
}

/// On an invalidated history a prepare, a resolution and a retry succeed
/// with `unavailable`, on every handle (`token-invalidated-ok`: a token no
/// cut will reach). After the re-mint, which the outstanding prepare
/// refuses, a retry's token is of the new history.
pub fn checkInvalidated() !void {
    for (decisions) |decision| {
        var f: Fixture = undefined;
        var db = try f.init();
        defer f.deinit();
        defer db.deinit();
        var other = try fx.open(f.set.main);
        defer other.deinit();
        const before = xidOf(34);
        _ = try available(try prepare(&other, before, 703));
        // Main is held, so the frames are the store's.
        const view = try (try db.storeView(.vector, "vec")).vectors();
        try db.setReplicationOptions(.{ .copy_lag_limit_bytes = 1 });
        try view.putVector("vec", "late", .{ .f32 = &.{ 5, 5 } });
        db.cwal_conn.?.repl.?.fail_copy = true;
        _ = try db.checkpoint(.truncate);
        db.cwal_conn.?.repl.?.fail_copy = false;
        try testing.expect((try db.replicationStatus(testing.allocator)).invalidated);

        const first = try other.resolvePrepared(before, decision);
        try testing.expect(first.recorded);
        try testing.expectEqual(outcomeOf(decision), first.outcome);
        try expectState(.unavailable, first.token);
        const during = xidOf(35);
        try expectState(.unavailable, try prepare(&db, during, 704));
        try testing.expectEqual(zova.PreparedOutcome.prepared, try other.preparedOutcome(during));
        // Another handle has the set open (#489: not the prepare).
        try testing.expectError(error.Busy, db.remintHistory());
        try expectState(.unavailable, (try db.resolvePrepared(during, decision)).token);
        for ([_]Xid{ before, during }) |xid| {
            const retry = try db.resolvePrepared(xid, decision);
            try testing.expectEqual(outcomeOf(decision), retry.outcome);
            try expectState(.unavailable, retry.token);
        }
        try testing.expectEqual(@as(usize, 0), try cwal_set.listPrepared(f.set.main, &.{}));
        try testing.expectError(error.ReplicationHistoryInvalidated, db.commitToken());

        const old = (try db.historyPosition()).history_id;
        other.deinit();
        other = undefined;
        db.remintHistory() catch |err| {
            other = try fx.open(f.set.main);
            return err;
        };
        other = try fx.open(f.set.main);
        const minted = try available((try db.resolvePrepared(before, decision)).token);
        try testing.expect(!std.mem.eql(u8, &old, &minted.history_id));
        try testing.expectEqualSlices(u8, &(try db.historyPosition()).history_id, &minted.history_id);
        // A standby joins the new history through a bootstrap of it.
        f.set.bootstrap = try testingDbPath(&f.set.buffers[2], f.tmp.sub_path[0..], "bootstrap2");
        f.from = (try db.exportBootstrap(f.set.bootstrap, null)).k;
        try testing.expect(f.from >= minted.k);
        for ([_]Xid{ before, during }) |xid| try testing.expectEqual(outcomeOf(decision), try f.outcomeAt(&db, f.from, xid));
    }
}

test "invalidated history: prepares, resolutions and retries succeed without a token; after a re-mint a retry's token is of the new history" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkInvalidated();
}

/// An id that is neither held nor recorded resolves nothing, so nothing
/// covers it (`token-unknown-ok`: a token).
pub fn checkUnknown() !void {
    var f: Fixture = undefined;
    var db = try f.init();
    defer f.deinit();
    defer db.deinit();
    for (decisions) |decision| {
        const r = try db.resolvePrepared(xidOf(36), decision);
        try testing.expectEqual(zova.PreparedOutcome.unknown, r.outcome);
        try testing.expect(!r.recorded);
        try expectState(.unavailable, r.token);
    }
    const xid = xidOf(37);
    _ = try prepare(&db, xid, 705);
    _ = try available((try db.resolvePrepared(xid, .commit)).token);
    try testing.expect(try db.forgetPrepared(xid));
    try expectState(.unavailable, (try db.resolvePrepared(xid, .commit)).token);
}

test "unknown outcome: no token, for an id never prepared and for a forgotten one" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkUnknown();
}

test "promoted set: not replicated until it is enabled again, then a retry's token is of its new history" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (decisions) |decision| {
        var f: Fixture = undefined;
        var db = try f.init();
        defer f.deinit();
        defer db.deinit();
        const resolved = xidOf(38);
        const held = xidOf(39);
        _ = try prepare(&db, resolved, 706);
        _ = try cut(&db);
        const token = try available((try db.resolvePrepared(resolved, decision)).token);
        _ = try prepare(&db, held, 707);
        try testing.expectEqual(token.k, try cut(&db));

        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const main = try f.promoteAt(&db, token.k, &buffer);
        var promoted = try fx.open(main);
        defer promoted.deinit();
        const old = (try db.historyPosition()).history_id;
        const retry = try promoted.resolvePrepared(resolved, decision);
        try testing.expect(!retry.recorded);
        try testing.expectEqual(outcomeOf(decision), retry.outcome);
        try expectState(.not_replicated, retry.token);
        try expectState(.not_replicated, (try promoted.resolvePrepared(xidOf(40), decision)).token);
        const first = try promoted.resolvePrepared(held, decision);
        try testing.expect(first.recorded);
        try expectState(.not_replicated, first.token);

        try promoted.enableReplication(.{});
        for ([_]Xid{ resolved, held }) |xid| {
            const again = try promoted.resolvePrepared(xid, decision);
            try testing.expect(!again.recorded);
            try testing.expectEqual(outcomeOf(decision), again.outcome);
            const now = try available(again.token);
            try testing.expect(!std.mem.eql(u8, &old, &now.history_id));
            try testing.expectEqualSlices(u8, &(try promoted.historyPosition()).history_id, &now.history_id);
        }
        // Neither the prepare nor its outcome reached this node.
        try expectState(.unavailable, (try promoted.resolvePrepared(xidOf(40), decision)).token);
        // A standby joins the new history through a bootstrap of it, and
        // has both outcomes.
        f.set.bootstrap = try testingDbPath(&f.set.buffers[2], f.tmp.sub_path[0..], "bootstrap2");
        f.from = (try promoted.exportBootstrap(f.set.bootstrap, null)).k;
        for ([_]Xid{ resolved, held }) |xid| {
            try testing.expect(f.from >= (try available((try promoted.resolvePrepared(xid, decision)).token)).k);
            try testing.expectEqual(outcomeOf(decision), try f.outcomeAt(&promoted, f.from, xid));
        }
    }
}

test "set without replication: every token is not_replicated" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "plain.zova");
    var db = try Database.create(main);
    defer db.deinit();
    try db.exec("create table t(x, y)");
    const xid = xidOf(41);
    try db.beginPreparable(.{ .writes = &.{.main} });
    try db.exec("insert into t values (1, 2)");
    try expectState(.not_replicated, try db.prepareTransaction(xid));
    for (0..2) |_| try expectState(.not_replicated, (try db.resolvePrepared(xid, .commit)).token);
}

/// No token while a member has no stream in the history
/// (`token-unstreamed-ok`, and `token-invalidated-ok` for the first call),
/// nor for an id that is held (`token-held-ok`).
pub fn checkNotShown() !void {
    var f: Fixture = undefined;
    var db = try f.init();
    defer f.deinit();
    defer db.deinit();
    const conn = db.cwal_conn.?;
    const r = conn.repl.?;
    const a = xidOf(42);
    const b = xidOf(43);
    _ = try prepare(&db, a, 708);
    try testing.expect(conn.replResolvedToken(&a) == null);
    _ = try available((try db.resolvePrepared(a, .commit)).token);
    try testing.expect(conn.replResolvedToken(&a) != null);
    const vec = (try db.storeView(.vector, "vec")).slot;
    {
        _ = try r.lock(true);
        defer r.unlock();
        r.state.members[vec] = .{};
        try r.store(null);
    }
    try expectState(.unavailable, try prepare(&db, b, 709));
    const first = try db.resolvePrepared(b, .abort);
    try testing.expect(first.recorded);
    try expectState(.unavailable, first.token);
    const retry = try db.resolvePrepared(b, .abort);
    try testing.expectEqual(zova.PreparedOutcome.aborted, retry.outcome);
    try expectState(.unavailable, retry.token);
}

test "no token while a member has no stream, nor for a held id" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkNotShown();
}

/// A cut that failed after its announcement: the resolution's token names
/// the cut after the retaken one, a retry's the retaken one, and both cover
/// it. `commitToken` still names the first one, which the producer owes
/// (`token-ignores-want`: the cut before).
pub fn checkFailedCut() !void {
    var f: Fixture = undefined;
    var db = try f.init();
    defer f.deinit();
    defer db.deinit();
    const xid = xidOf(44);
    _ = try prepare(&db, xid, 710);
    _ = try cut(&db);
    {
        var failing = try fx.open(f.set.main);
        defer failing.deinit();
        failing.cwal_conn.?.repl.?.file.fail_before_write = true;
        try testing.expectError(error.CantOpen, cut(&failing));
    }
    const durable = f.from + 1;
    const first = try available((try db.resolvePrepared(xid, .commit)).token);
    try testing.expectEqual(durable + 2, first.k);
    const retry = try available((try db.resolvePrepared(xid, .commit)).token);
    try testing.expectEqual(durable + 1, retry.k);
    try f.expectCovers(&db, retry, xid, .committed);
    try testing.expectEqual(first, try db.commitToken());
    try f.expectCovers(&db, first, xid, .committed);
    try testing.expectEqual(first, try db.commitToken());
}

test "a cut that failed after its announcement: the first token and a retry's both cover the resolution" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkFailedCut();
}

var hook_resolver: *Database = undefined;
var hook_retrier: *Database = undefined;
var hook_first: zova.PreparedToken = .not_replicated;
var hook_retry: ?anyerror!zova.PreparedResolution = null;
var hook_thread: std.Thread = undefined;
const hook_xid = xidOf(45);

fn retryInThread() void {
    hook_retry = hook_retrier.resolvePrepared(hook_xid, .commit);
}

fn resolveInCut() anyerror!void {
    hook_first = (try hook_resolver.resolvePrepared(hook_xid, .commit)).token;
    hook_thread = try std.Thread.spawn(.{}, retryInThread, .{});
}

test "a retry while a cut runs on a snapshot without the resolution waits for it and names the next cut" {
    if (!cwal_set.available) return error.SkipZigTest;
    var f: Fixture = undefined;
    var db = try f.init();
    defer f.deinit();
    defer db.deinit();
    var resolver = try fx.open(f.set.main);
    defer resolver.deinit();
    var retrier = try fx.open(f.set.main);
    defer retrier.deinit();
    _ = try prepare(&db, hook_xid, 711);
    _ = try cut(&db);
    hook_resolver = &resolver;
    hook_retrier = &retrier;
    hook_retry = null;
    src_fx.arm("cut-snapped", resolveInCut);
    const k = cut(&db);
    try src_fx.disarm();
    hook_thread.join();
    const during = try k;
    const first = try available(hook_first);
    const retry = try hook_retry.?;
    try testing.expect(!retry.recorded);
    try testing.expectEqual(during + 1, first.k);
    try testing.expectEqual(first, try available(retry.token));
    try testing.expectEqual(zova.PreparedOutcome.prepared, try f.outcomeAt(&db, during, hook_xid));
    try f.expectCovers(&db, first, hook_xid, .committed);
}

test "status: prepares open at the last cut and retired sidecars, and a standby's open prepares" {
    if (!cwal_set.available) return error.SkipZigTest;
    var f: Fixture = undefined;
    var db = try f.init();
    defer f.deinit();
    defer db.deinit();
    const xid = xidOf(46);
    const Want = struct { open: u32, retired: u32 };
    const expect = struct {
        fn status(of: *Database, want: Want) !void {
            const st = try of.replicationStatus(testing.allocator);
            try testing.expectEqual(want, Want{ .open = st.open_prepared_records, .retired = st.retired_prepared_sidecars });
        }
    };
    try replication.Standby.create(f.set.standby, f.set.bootstrap);
    var standby = try replication.Standby.open(testing.allocator, f.set.standby);
    defer standby.close();
    try expect.status(&db, .{ .open = 0, .retired = 0 });
    _ = try prepare(&db, xid, 712);
    // Held, and not in the history yet.
    try expect.status(&db, .{ .open = 0, .retired = 0 });
    _ = try cut(&db);
    try expect.status(&db, .{ .open = 1, .retired = 0 });
    try testing.expectEqual(@as(u32, 0), standby.openPreparedRecords());
    try testing.expectEqual(@as(usize, 0), standby.openPreparedXids().len);
    try fx.follow(&db, &standby);
    try testing.expectEqual(@as(u32, 1), standby.openPreparedRecords());
    try testing.expectEqualSlices(Xid, &.{xid}, standby.openPreparedXids());
    _ = try db.resolvePrepared(xid, .commit);
    try expect.status(&db, .{ .open = 1, .retired = 1 });
    _ = try cut(&db);
    try expect.status(&db, .{ .open = 0, .retired = 0 });
    try fx.follow(&db, &standby);
    try testing.expectEqual(@as(u32, 0), standby.openPreparedRecords());
    try testing.expectEqual(@as(usize, 0), standby.openPreparedXids().len);
}

test "commit token: a handle that has read no member yet still sees a store's uncut commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    var f: Fixture = undefined;
    var db = try f.init();
    defer f.deinit();
    defer db.deinit();
    const view = try (try db.storeView(.vector, "vec")).vectors();
    try view.putVector("vec", "late", .{ .f32 = &.{ 5, 5 } });
    for ([_]bool{ false, true }) |read_only| {
        var fresh = try Database.openWithOptions(f.set.main, .{ .read_only = read_only });
        defer fresh.deinit();
        try testing.expectEqual(f.from + 1, (try fresh.commitToken()).k);
    }
}

/// While a member's wal-index header is half-written, what it has to cut is
/// unknown: `commitToken` is `Busy` and a retry has no token, instead of a
/// token without the store's commit (`token-live-unknown-ok`).
pub fn checkTornHeader() !void {
    var f: Fixture = undefined;
    var db = try f.init();
    defer f.deinit();
    defer db.deinit();
    const xid = xidOf(47);
    _ = try prepare(&db, xid, 713);
    _ = try db.resolvePrepared(xid, .commit);
    _ = try cut(&db);
    const store = try db.storeView(.vector, "vec");
    try (try store.vectors()).putVector("vec", "late", .{ .f32 = &.{ 5, 5 } });
    const shm: [*]volatile u8 = @ptrCast(db.cwal_conn.?.member_db[store.slot].?.shm0.?);
    // SQLite writes the second copy first.
    shm[48 + 16] ^= 1;
    const torn = db.commitToken();
    const retry = db.cwal_conn.?.replResolvedToken(&xid);
    shm[48 + 16] ^= 1;
    try testing.expectError(error.Busy, torn);
    try testing.expect(retry == null);
    try testing.expectEqual(f.from + 2, (try db.commitToken()).k);
}

test "commit token: never misses a commit behind a half-written wal-index header" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkTornHeader();
}

test "unreadable history state: the first call and a retry resolve, the retry without a token" {
    if (!cwal_set.available) return error.SkipZigTest;
    var f: Fixture = undefined;
    var db = try f.init();
    defer f.deinit();
    defer db.deinit();
    const xid = xidOf(48);
    _ = try prepare(&db, xid, 714);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, "{s}-repl/state", .{f.set.main});
    const io = testing.io;
    const saved = try std.Io.Dir.cwd().readFileAlloc(io, path, testing.allocator, .unlimited);
    defer testing.allocator.free(saved);
    const garbage = try testing.allocator.alloc(u8, saved.len);
    defer testing.allocator.free(garbage);
    @memset(garbage, 0xff);
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    try file.writePositionalAll(io, garbage, 0);
    const first = db.resolvePrepared(xid, .commit);
    const retry = db.resolvePrepared(xid, .commit);
    const token = db.commitToken();
    try file.writePositionalAll(io, saved, 0);
    try testing.expect((try first).recorded);
    const found = try available((try first).token);
    try testing.expectEqual(zova.PreparedOutcome.committed, (try retry).outcome);
    try expectState(.unavailable, (try retry).token);
    try testing.expect(std.meta.isError(token));
    try testing.expectEqual(found, try available((try db.resolvePrepared(xid, .commit)).token));
    try f.expectCovers(&db, found, xid, .committed);
}
