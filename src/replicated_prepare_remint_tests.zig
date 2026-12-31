//! Re-minting the source history over outstanding prepared transactions
//! (#489), on the D6 fixture of `replicated_prepare_reenable_tests.zig`:
//! every prepare file moves through incarnation 0 into the new history,
//! every hold and vote stays, and a crash, a power loss or a failed write
//! at any step leaves files that the next writer open makes current.
//! Design: notes/zova-2.0-remint-prepares-489.md.
//!
//! Built with the test hooks (build.zig: test-replicated-prepare).

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const os = cwal.os;
const node_state = if (cwal_set.available) @import("cwal/node_state.zig") else struct {};
const replication = @import("replication.zig");
const crash = @import("replication_crash_tests.zig");
const standby_fx = @import("replication_standby_tests.zig");
const fx = @import("replication_export_tests.zig");
const re = @import("replicated_prepare_reenable_tests.zig");

const Database = zova.Database;
const Set = re.Set;
const a = testing.allocator;
const io = testing.io;

const on_one = re.on_one;
const on_two = re.on_two;
const on_main = re.on_main;
const xids = re.xids;

/// A `Set` whose history was enabled over its prepares: every file has the
/// identities of history 1, and the set is closed.
fn initEnabled(set: *Set) !void {
    try set.init();
    errdefer set.deinit();
    var db = try set.open();
    defer db.deinit();
    try db.enableReplication(.{});
}

fn historyId(db: *Database) ![16]u8 {
    return (try db.replicationStatus(a)).history_id;
}

/// The history is valid and its id is not `old`.
fn expectNewHistory(db: *Database, old: *const [16]u8) !void {
    const status = try db.replicationStatus(a);
    try testing.expect(!status.invalidated);
    try testing.expect(!std.mem.eql(u8, old, &status.history_id));
}

/// The history is invalidated by a re-mint, and by nothing else.
fn expectManual(db: *Database) !void {
    const status = try db.replicationStatus(a);
    try testing.expect(status.invalidated);
    try testing.expectEqual(Database.ReplicationInvalidationReason.manual, status.invalidation_reason);
}

// -- Re-mint --------------------------------------------------------------------

/// Two re-mints over three prepares, one on a fresh handle: each keeps every
/// hold and vote and gives the files the new history's identities; then a
/// standby bootstraps from the last history and follows the resolutions.
fn checkRemint() !void {
    var set: Set = undefined;
    try initEnabled(&set);
    defer set.deinit();
    var old: [16]u8 = undefined;
    {
        var db = try set.open();
        defer db.deinit();
        old = try historyId(&db);
        try db.remintHistory();
        try expectNewHistory(&db, &old);
        try re.expectHeld(&db);
        try set.expectOriginals(0);
        old = try historyId(&db);
    }
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const bootstrap = try set.path(&buffers[0], "bootstrap");
    const follower = try set.path(&buffers[1], "standby.zova");
    var db = try set.open();
    defer db.deinit();
    try re.expectHeld(&db);
    try db.remintHistory();
    try expectNewHistory(&db, &old);
    try re.expectHeld(&db);
    try set.expectOriginals(0);
    _ = try db.exportBootstrap(bootstrap, null);
    try replication.Standby.create(follower, bootstrap);
    var standby = try replication.Standby.open(a, follower);
    defer standby.close();
    try testing.expectEqual(@as(u32, 3), standby.openPreparedRecords());
    try re.resolveAll(&db);
    _ = try fx.cut(&db);
    try fx.follow(&db, &standby);
    try testing.expectEqual(@as(u32, 0), standby.openPreparedRecords());
    var reader = try Database.openWithOptions(follower, .{ .read_only = true });
    defer reader.deinit();
    for ([_]re.Store{ .a, .b, .c }) |store| try testing.expect(try re.has(&reader, store, "prepared") and try re.has(&reader, store, "after"));
    try testing.expectEqual(@as(i64, 0), try re.count(&reader, 100));
}

test "re-mint: outstanding prepares keep their holds and votes, take each new history's identities and resolve" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkRemint();
}

// Prepares made before the history, re-minted before any writer open
// translated them (the open after an enable, which an enable leaves to the
// next writer): the preflight takes them at incarnation 0.
test "re-mint: prepares still at incarnation 0 after an enable are re-minted too" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try set.enablePartly();
    var db = try set.open();
    defer db.deinit();
    const old = try historyId(&db);
    try db.remintHistory();
    try expectNewHistory(&db, &old);
    try re.expectHeld(&db);
    try set.expectOriginals(0);
    try re.resolveAll(&db);
    _ = try fx.cut(&db);
}

/// What a failed preflight finds.
const Bad = enum { store, base, damaged, missing };

/// The preflight: a prepare that no longer matches its members refuses the
/// re-mint, which changes nothing (no state, node state or prepare file),
/// and the handle goes on; the re-mint completes once it is repaired.
fn checkPreflight() !void {
    for (std.enums.values(Bad)) |bad| checkPreflightOf(bad) catch |err| {
        if (cwal.fault.mutate.len == 0) std.debug.print("preflight, {s}\n", .{@tagName(bad)});
        return err;
    };
}

fn checkPreflightOf(bad: Bad) !void {
    var set: Set = undefined;
    try initEnabled(&set);
    defer set.deinit();
    var buffers: [2][std.Io.Dir.max_path_bytes]u8 = undefined;
    const file = try cwal.Conn.sidecarPath(&buffers[0], set.main, &on_one, false);
    switch (bad) {
        // An open that finds it records a discontinuity first.
        .store => try set.spoil(&on_two, .c),
        // A write outside the hold, with the prepare's file away.
        .base => {
            const away = try set.path(&buffers[1], "away");
            try std.Io.Dir.cwd().rename(file, std.Io.Dir.cwd(), away, io);
            {
                var db = try set.open();
                defer db.deinit();
                try re.put(&db, .a, "foreign");
            }
            try std.Io.Dir.cwd().rename(away, std.Io.Dir.cwd(), file, io);
        },
        .damaged, .missing => {},
    }
    // An idle open and close first, so that what follows changes nothing.
    {
        var db = try set.open();
        db.deinit();
    }
    const kept = try standby_fx.readFile(a, file);
    defer a.free(kept);
    var db = try set.open();
    defer db.deinit();
    // The file goes bad under the open handle, which holds the prepare.
    switch (bad) {
        .damaged => {
            const garbage = try a.dupe(u8, kept);
            defer a.free(garbage);
            @memset(garbage[40..], 0x5a);
            try standby_fx.writeFile(file, garbage);
        },
        .missing => try std.Io.Dir.cwd().deleteFile(io, file),
        .store, .base => {},
    }
    const before = try Durable.read(&set);
    defer before.deinit();
    const status_before = try db.replicationStatus(a);
    try testing.expectError(error.PreparedMemberChanged, db.remintHistory());
    try before.expectSame(&set);
    const status_after = try db.replicationStatus(a);
    try testing.expectEqual(status_before.invalidated, status_after.invalidated);
    try testing.expectEqualSlices(u8, &status_before.history_id, &status_after.history_id);
    try testing.expectEqual(bad == .store, status_after.invalidated);
    try re.put(&db, .d, "other");
    switch (bad) {
        // The operator decides the bad one.
        .store, .base => {
            const xid = if (bad == .store) on_two else on_one;
            try testing.expectError(error.PreparedMemberChanged, db.resolvePrepared(xid, .commit));
            _ = try db.resolvePrepared(xid, .abort);
        },
        .damaged, .missing => try standby_fx.writeFile(file, kept),
    }
    const old = try historyId(&db);
    try db.remintHistory();
    try expectNewHistory(&db, &old);
    for (xids) |xid| {
        if (try db.preparedOutcome(xid) == .prepared) _ = try db.resolvePrepared(xid, .commit);
    }
    _ = try fx.cut(&db);
}

/// The files a re-mint writes, of the closed or open set: the node state,
/// the source state and the prepare files that exist.
const Durable = struct {
    parts: [2 + xids.len]?[]u8,

    fn read(set: *const Set) !Durable {
        var out: Durable = .{ .parts = @splat(null) };
        errdefer out.deinit();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        out.parts[0] = try standby_fx.readFile(a, try std.fmt.bufPrintSentinel(&buffer, "{s}-node", .{set.main}, 0));
        out.parts[1] = try standby_fx.readFile(a, try std.fmt.bufPrintSentinel(&buffer, "{s}-repl/state", .{set.main}, 0));
        for (xids, out.parts[2..]) |xid, *part| {
            const path = try cwal.Conn.sidecarPath(&buffer, set.main, &xid, false);
            part.* = if (os.exists(path)) try standby_fx.readFile(a, path) else null;
        }
        return out;
    }

    fn deinit(self: *const Durable) void {
        for (self.parts) |part| if (part) |bytes| a.free(bytes);
    }

    fn expectSame(self: *const Durable, set: *const Set) !void {
        const now = try read(set);
        defer now.deinit();
        for (self.parts, now.parts) |before, after| {
            try testing.expectEqual(before == null, after == null);
            if (before) |bytes| try testing.expectEqualSlices(u8, bytes, after.?);
        }
    }
};

test "re-mint: a prepare that no longer matches its members refuses it before anything changes" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkPreflight();
}

// A prepare file that cannot be read now says nothing about the prepare:
// the re-mint fails as one to repeat, and the repeat completes.
test "re-mint: a prepare file that cannot be read fails the re-mint before anything changes, and it can be repeated" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try initEnabled(&set);
    defer set.deinit();
    var db = try set.open();
    defer db.deinit();
    const before = try Durable.read(&set);
    defer before.deinit();
    {
        defer re.failNoRead();
        re.failRead(1);
        try testing.expectError(error.CantOpen, db.remintHistory());
    }
    try before.expectSame(&set);
    try testing.expect(!try re.invalidated(&db));
    const old = try historyId(&db);
    try db.remintHistory();
    try expectNewHistory(&db, &old);
    try re.expectHeld(&db);
    try re.resolveAll(&db);
}

/// A resolver that died after its commit leaves the hold and a file whose
/// base is gone: the recorded outcome comes first, and the re-mint goes on.
fn checkOutcomeFirst() !void {
    var set: Set = undefined;
    try initEnabled(&set);
    defer set.deinit();
    var db = try set.open();
    defer db.deinit();
    try re.killResolver(set.main);
    try testing.expectEqual(@as(u32, 2), re.holds(&db, &on_one));
    const old = try historyId(&db);
    try db.remintHistory();
    try expectNewHistory(&db, &old);
    try testing.expectEqual(zova.PreparedOutcome.committed, try db.preparedOutcome(on_one));
    try testing.expect(try re.has(&db, .a, "prepared"));
    _ = try db.resolvePrepared(on_two, .commit);
    _ = try db.resolvePrepared(on_main, .commit);
    _ = try fx.cut(&db);
}

test "re-mint: the recorded outcome of a prepare comes before its base" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkOutcomeFirst();
}

test "re-mint: another handle or a producer makes it Busy, and nothing changes" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try initEnabled(&set);
    defer set.deinit();
    var db = try set.open();
    defer db.deinit();
    const before = try Durable.read(&set);
    defer before.deinit();
    {
        var other = try set.open();
        defer other.deinit();
        try testing.expectError(error.Busy, db.remintHistory());
        try testing.expectError(error.Busy, other.remintHistory());
    }
    try before.expectSame(&set);
    try testing.expect(!try re.invalidated(&db));
    try re.expectHeld(&db);
}

// -- Each step --------------------------------------------------------------------

/// The steps a re-mint over prepares stops after (`cwal_set.test_stop`):
/// those before `repl_remint_restart` leave history 1 invalidated, the
/// others the new history.
const stops = [_]cwal_set.Step{ .repl_remint_invalidate, .repl_remint_out, .repl_remint_mint, .repl_remint_restart, .repl_remint_start, .repl_remint_in };

fn checkStops() !void {
    for (stops) |stop| for ([_]bool{ false, true }) |cut| checkStop(stop, cut) catch |err| {
        if (cwal.fault.mutate.len == 0) std.debug.print("re-mint stopped after {s}, cut {}\n", .{ @tagName(stop), cut });
        return err;
    };
}

/// A re-mint stopped after `stop`, as a process that died there. With `cut`,
/// its handle then tries one: that makes every file current first (#936), and
/// is still refused while the history is invalidated. A reader reads,
/// cannot resolve, cut or export, and changes no file; the next writer open
/// makes every file current, back to history 1 or on to the new one, with
/// no discontinuity; every prepare resolves, and a re-mint completes.
fn checkStop(stop: cwal_set.Step, cut: bool) !void {
    var set: Set = undefined;
    try initEnabled(&set);
    defer set.deinit();
    const new = @backingInt(stop) >= @backingInt(cwal_set.Step.repl_remint_restart);
    var old: [16]u8 = undefined;
    {
        var db = try set.open();
        defer db.deinit();
        old = try historyId(&db);
        cwal_set.test_stop = stop;
        defer cwal_set.test_stop = null;
        try testing.expectError(error.Interrupt, db.remintHistory());
        // A file at incarnation 0 is never cut (R-cut).
        if (cut) switch (stop) {
            .repl_remint_invalidate, .repl_remint_out, .repl_remint_mint => {
                try testing.expectError(error.ReplicationHistoryInvalidated, fx.cut(&db));
                try set.expectOriginals(0);
            },
            // Streams not started: this handle stands for a dead process,
            // whose cut is refused; a failed call starts them (`settleRemint`).
            .repl_remint_restart => if (fx.cut(&db)) |_| return error.TestUnexpectedResult else |_| {},
            .repl_remint_start, .repl_remint_in => {
                _ = try fx.cut(&db);
                try set.expectOriginals(0);
            },
            else => unreachable,
        };
    }
    {
        const before = try set.files();
        defer re.freeFiles(&before);
        var reader = try Database.openWithOptions(set.main, .{ .read_only = true });
        defer reader.deinit();
        try testing.expect(!try re.has(&reader, .a, "prepared"));
        try testing.expectError(error.ReadOnly, reader.resolvePrepared(on_one, .commit));
        // Once the files are current, as after a cut into the new history, a
        // reader can cut as on any set.
        const current = cut and (stop == .repl_remint_start or stop == .repl_remint_in);
        if (!current) if (fx.cut(&reader)) |_| return error.ReaderCut else |_| {};
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        try testing.expectError(error.ReadOnly, reader.exportBootstrap(try set.path(&buffer, "bootstrap"), null));
        const after = try set.files();
        defer re.freeFiles(&after);
        for (before, after) |x, y| try testing.expectEqualSlices(u8, x, y);
    }
    var db = try set.open();
    defer db.deinit();
    if (new) try expectNewHistory(&db, &old) else try expectManual(&db);
    try re.expectHeld(&db);
    try set.expectOriginals(0);
    if (!new) {
        try db.remintHistory();
        try expectNewHistory(&db, &old);
        try re.expectHeld(&db);
        try set.expectOriginals(0);
    }
    try re.resolveAll(&db);
    _ = try fx.cut(&db);
    try db.remintHistory();
}

test "re-mint: stopped after each step, the next writer open makes every file current, and every prepare resolves" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkStops();
}

// -- Failures inside the call ------------------------------------------------------

fn failPrepareFiles(at: u64) void {
    cwal.fault.fail_seen = 0;
    cwal.fault.fail_at = at;
    cwal.fault.fail_sticky = true;
    cwal.fault.fail_tag = comptime crash.cellTags("prep");
}

fn failNothing() void {
    cwal.fault.fail_tag = null;
    cwal.fault.fail_at = 0;
    cwal.fault.fail_sticky = false;
}

/// From the `at`th prepare file operation of a re-mint on, every one fails,
/// so the call's own translation fails too. The same handle then resolves
/// every prepare (`same`), translating first, or a new handle does; never
/// with `PreparedMemberChanged` (M6). Returns whether any operation
/// failed.
fn checkFailure(at: u64, same: bool) !bool {
    var set: Set = undefined;
    try initEnabled(&set);
    defer set.deinit();
    var db = try set.open();
    defer db.deinit();
    const old = try historyId(&db);
    var failed = false;
    {
        defer failNothing();
        failPrepareFiles(at);
        db.remintHistory() catch |err| {
            try testing.expectEqual(error.CantOpen, err);
            failed = true;
        };
        if (!failed) try testing.expect(cwal.fault.failSeen() < at);
    }
    if (!same) {
        db.deinit();
        db = try set.open();
    }
    try re.expectHeld(&db);
    try re.resolveAll(&db);
    const status = try db.replicationStatus(a);
    if (status.invalidated) {
        try testing.expectEqual(Database.ReplicationInvalidationReason.manual, status.invalidation_reason);
        try db.remintHistory();
    }
    try expectNewHistory(&db, &old);
    _ = try fx.cut(&db);
    return failed;
}

fn checkFailures() !void {
    try checkFailuresOn(true);
    try checkFailuresOn(false);
}

fn checkFailuresOn(same: bool) !void {
    var at: u64 = 1;
    while (at < 64) : (at += 1) {
        const failed = checkFailure(at, same) catch |err| {
            if (cwal.fault.mutate.len == 0) std.debug.print("re-mint failing from prepare file operation {d}, same handle {}\n", .{ at, same });
            return err;
        };
        if (!failed) break;
    } else return error.SweepTooLong;
    // Two files out and two in, each with several operations.
    try testing.expect(at > 8);
}

// Two tests: both sweeps in one take over five minutes on a slow Windows
// runner (#304).
test "re-mint: a failed prepare file write inside the call leaves every prepare resolvable on its handle" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkFailuresOn(true);
}

test "re-mint: a failed prepare file write inside the call leaves every prepare resolvable on a new handle" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkFailuresOn(false);
}

// -- A member that changes after the preflight ----------------------------------------

var changed: bool = false;

/// After the re-mint's invalidation, store b's incarnation is another.
fn changeAfterInvalidation(name: []const u8) void {
    if (std.mem.eql(u8, name, "repl_remint_invalidate")) changed = true;
}

var slot_b: usize = 0;

fn otherIncarnation(s: usize, incarnation: u64) u64 {
    return if (changed and s == slot_b) incarnation +% 1 else incarnation;
}

/// R-out-verified: a member whose identity is neither the one now nor the
/// one at incarnation 0 is never restamped. The re-mint stops with that
/// file untouched and the history invalidated; once the store is back, the
/// set opens and the re-mint completes.
fn checkUnverified() !void {
    var set: Set = undefined;
    try initEnabled(&set);
    defer set.deinit();
    slot_b = set.slots[@backingInt(re.Store.b)];
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file = try cwal.Conn.sidecarPath(&buffer, set.main, &on_two, false);
    const kept = try standby_fx.readFile(a, file);
    defer a.free(kept);
    {
        var db = try set.open();
        defer db.deinit();
        changed = false;
        cwal.test_delay.point_hook = changeAfterInvalidation;
        cwal.test_delay.incarnation_hook = otherIncarnation;
        defer {
            cwal.test_delay.point_hook = null;
            cwal.test_delay.incarnation_hook = null;
            changed = false;
        }
        try testing.expectError(error.PreparedMemberChanged, db.remintHistory());
        const now = try standby_fx.readFile(a, file);
        defer a.free(now);
        try testing.expectEqualSlices(u8, kept, now);
        try expectManual(&db);
    }
    var db = try set.open();
    defer db.deinit();
    try re.expectHeld(&db);
    try set.expectOriginals(0);
    try db.remintHistory();
    try re.resolveAll(&db);
}

test "re-mint: a member whose identity changes after the preflight stops it with that prepare file untouched" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkUnverified();
}

// -- Process kills and power loss -------------------------------------------------

/// A re-mint over three prepares, killed or cut by a power loss anywhere:
/// the next writer open finds history 1 valid or invalidated by the
/// re-mint, or the new history valid; every hold and vote is there, every
/// file current; then the re-mint completes and every prepare resolves.
const RemintScenario = struct {
    set: *const Set,

    const Context = struct {
        set: Set,
        snapshot: re.Snapshot,
        history: [16]u8 = undefined,
        /// Runs that found history 1 valid, invalidated, and the new one.
        found: [3]usize = @splat(0),

        fn init(context: *Context) !void {
            context.found = @splat(0);
            try initEnabled(&context.set);
            errdefer context.set.deinit();
            {
                var db = try context.set.open();
                defer db.deinit();
                context.history = try historyId(&db);
            }
            context.snapshot = try .take(&context.set);
        }

        fn deinit(context: *Context) void {
            context.snapshot.deinit();
            context.set.deinit();
        }
    };

    pub fn init(s: *RemintScenario, context: *Context) !void {
        s.set = &context.set;
        try context.snapshot.restore(s.set);
    }

    pub fn deinit(_: *RemintScenario) void {}

    pub fn job(s: *const RemintScenario) crash.Job {
        return .{ .kind = .remint, .main = s.set.main, .progress = s.set.progress };
    }

    /// Whether the new history was there.
    pub fn check(s: *RemintScenario, context: *Context, complete: bool) !bool {
        var db = try s.set.open();
        defer db.deinit();
        const status = try db.replicationStatus(a);
        if (status.invalidated) try testing.expectEqual(Database.ReplicationInvalidationReason.manual, status.invalidation_reason);
        const same = std.mem.eql(u8, &context.history, &status.history_id);
        const reminted = !status.invalidated and !same;
        if (complete) try testing.expect(reminted);
        context.found[if (reminted) 2 else if (status.invalidated) 1 else 0] += 1;
        try re.expectHeld(&db);
        try s.set.expectOriginals(0);
        if (!reminted) {
            try db.remintHistory();
            try expectNewHistory(&db, &context.history);
            try re.expectHeld(&db);
            try s.set.expectOriginals(0);
        }
        try re.resolveAll(&db);
        _ = try fx.cut(&db);
        try testing.expect(!try re.invalidated(&db));
        return reminted;
    }
};

/// A re-mint has about as many events as an enable; a sweep kills at
/// every seventh. Each named step and each prepare file operation are in
/// the power-loss sweep.
const kill_step = 7;

/// A re-mint killed at each `kill_step`th event until one finishes; with
/// `point`, the same of the writer open that recovers what a re-mint killed
/// at `point` left.
fn sweepKills(context: *RemintScenario.Context, point: ?[:0]const u8, mutation: [:0]const u8) !crash.Stats {
    var stats: crash.Stats = .{};
    var at: u64 = 1;
    while (at <= 5000) : (at += kill_step) {
        var scenario: RemintScenario = undefined;
        try scenario.init(context);
        defer scenario.deinit();
        var job = scenario.job();
        if (point) |p| {
            if (crash.runChild(&.{.{ "CWAL_KILL", p }}, &job) != .killed) return error.PointNotReached;
            job.kind = .open;
        }
        var at_buffer: [24]u8 = undefined;
        const outcome = crash.runChild(&.{ try crash.crashAtEnv(&at_buffer, at), .{ "CWAL_MUTATE", mutation } }, &job);
        if (outcome == .failed) return error.ChildFailed;
        const reminted = scenario.check(context, point == null and outcome == .finished) catch |err| {
            if (mutation.len == 0) std.debug.print("re-mint over prepares, after {s}: killed at event {d}: {s}\n", .{ point orelse "nothing", at, @errorName(err) });
            return err;
        };
        stats.add(outcome, @intFromBool(reminted), 0);
        if (outcome == .finished) return stats;
    }
    return error.SweepTooLong;
}

test "kills: a re-mint over prepares killed throughout keeps every hold and vote, and completes" {
    if (!cwal_set.available) return error.SkipZigTest;
    var context: RemintScenario.Context = undefined;
    try context.init();
    defer context.deinit();
    const stats = try sweepKills(&context, null, "");
    std.debug.print("re-mint over prepares: {d} runs, {d} killed ({any} found history 1 valid, invalidated, the new one)\n", .{ stats.runs, stats.killed, context.found });
    for (context.found) |n| try testing.expect(n > 0);
}

/// Translated back to history 1 (`repl_remint_out`), on to the new one
/// (the others).
const open_points = [_][:0]const u8{ "repl_remint_out", "repl_remint_restart", "repl_remint_start", "repl_remint_in" };

test "kills: the open that recovers an interrupted re-mint over prepares, killed throughout, converges" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (open_points, 0..) |point, i| {
        var context: RemintScenario.Context = undefined;
        try context.init();
        defer context.deinit();
        const stats = try sweepKills(&context, point, "");
        std.debug.print("open after a re-mint killed at {s}: {d} runs, {d} killed\n", .{ point, stats.runs, stats.killed });
        try testing.expect(stats.killed > 0);
        try testing.expect(if (i == 0) stats.advanced == 0 else stats.at_start == 0);
    }
}

/// With the manual invalidation's own steps: its named point and its state
/// store's write, written and synced events.
pub const remint_loss_tags = crash.cellTags("prep") ++ ",repl-invalidate,repl-state-write,repl-state_synced,repl_remint_invalidate,repl_remint_out,repl_remint_mint,repl_remint_restart,repl_remint_start,repl_remint_in,node-state-written,node-state-renamed,repl-state_written,promote-prep-written,promote-prep-renamed";
const remint_fail_tags = crash.cellTags("prep") ++ ",repl-state-write,repl-state-sync";

test "power loss at each step of a re-mint over prepares, and ENOSPC or EIO at each prepare file operation or state store, keep every hold and vote, and the retry completes" {
    if (!cwal_set.available) return error.SkipZigTest;
    var context: RemintScenario.Context = undefined;
    try context.init();
    defer context.deinit();
    const stats = try crash.sweepCellPowerLoss(RemintScenario, &context, "re-mint over prepares", remint_loss_tags, "");
    const faults = try crash.sweepCellFailures(RemintScenario, &context, "re-mint over prepares", remint_fail_tags);
    std.debug.print("re-mint over prepares, power loss: {d} runs, {d} killed; {d} failed operations (ENOSPC and EIO)\n", .{ stats.runs, stats.killed, faults });
    // Of each of two files, out and in: its creation, write, sync, rename
    // and directory syncs, with each error.
    try testing.expect(stats.advanced > 0 and faults >= 2 * 2 * 2 * 5);
}

// -- Mutations ------------------------------------------------------------------------

test "re-mint mutations: no preflight, a late outcome check, no sweep of resolved holds, an unverified restamp, a restart before the files are at 0, an open that skips them, an ignored owed translation, a plain hold, a cut before translation, and an unsynced state, an in-place file or an unsynced manual invalidation are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    const checks = [_]*const fn () anyerror!void{ checkRemint, checkPreflight, checkOutcomeFirst, checkUnverified, checkStops, checkFailures };
    for (checks) |check| try check();
    defer cwal.fault.mutate = "";
    const mutations = [_]struct { []const u8, *const fn () anyerror!void }{
        .{ "remint-no-preflight", checkPreflight },
        .{ "remint-outcome-late", checkOutcomeFirst },
        .{ "remint-no-sweep", checkOutcomeFirst },
        .{ "remint-out-unverified", checkUnverified },
        .{ "remint-restart-before-out", checkStops },
        .{ "remint-open-skips", checkStops },
        // A resolution would translate the file itself (#936).
        .{ "remint-owed-ignored,resolve-untranslated", checkFailures },
        .{ "remint-hold-alone-plain", checkRemint },
        .{ "reenable-cut-untranslated", checkStops },
    };
    for (mutations) |mutation| {
        cwal.fault.mutate = mutation[0];
        const result = mutation[1]();
        cwal.fault.mutate = "";
        cwal_set.test_stop = null;
        std.debug.print("mutation {s}: {any}\n", .{ mutation[0], result });
        try crash.expectCaught(mutation[0], result);
    }
    for ([_][:0]const u8{ "remint-in-before-sync", "remint-tmp-in-place", "invalidate-unsynced" }) |mutation| {
        var context: RemintScenario.Context = undefined;
        try context.init();
        defer context.deinit();
        try crash.expectPowerLossCaught(RemintScenario, &context, remint_loss_tags, mutation);
    }
}
