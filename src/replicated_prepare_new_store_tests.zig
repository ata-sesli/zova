//! A transaction prepared on a store that joined a replication-enabled set
//! by a bind or a split, before a cut has started the store's stream (#936).
//! The stream gives the store an identity that the prepare's file does not
//! have yet. The cut, the export or the resolution that finds it gives the
//! file that identity and goes on, so nobody has to open the set again.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
const test_child = @import("test_child.zig");
const replication = @import("replication.zig");
const fx = @import("replication_export_tests.zig");
const crash = @import("replication_crash_tests.zig");
const store_fx = @import("replication_record_store_tests.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const Database = zova.Database;
const xid = store_fx.xidOf(9);

const Join = enum { bind, split };

const Case = struct {
    join: Join = .bind,
    /// The transaction writes main too, the lowest store of the set.
    with_main: bool = false,
    decision: zova.PreparedDecision = .commit,
    /// Another handle, open since before the prepare, resolves.
    other: bool = false,

    fn member(case: Case) zova.PreparedMember {
        return .{ .store = switch (case.join) {
            .bind => .{ .kind = .vector, .name = "img" },
            .split => .{ .kind = .graph, .name = zova.default_store_name },
        } };
    }

    fn addStore(case: Case, db: *Database, path: [:0]const u8) !void {
        switch (case.join) {
            .bind => {
                try zova.createVectorStore(path);
                try db.bindNamedStore(.vector, "img", path);
                const view = try (try db.storeView(.vector, "img")).vectors();
                try view.createVectorCollection("img", .{ .dimensions = 2, .metric = .l2 });
            },
            .split => _ = try db.splitGraphStore(path),
        }
    }

    fn put(case: Case, db: *Database, key: []const u8) !void {
        switch (case.join) {
            .bind => {
                const view = try (try db.storeView(.vector, "img")).vectors();
                try view.putVector("img", key, .{ .f32 = &.{ 3, 4 } });
            },
            .split => try db.putGraphNode(.{ .graph_name = "g", .node_id = key, .kind = "k" }),
        }
    }

    fn has(case: Case, db: *Database, key: []const u8) !bool {
        return switch (case.join) {
            .bind => {
                const view = try (try db.storeView(.vector, "img")).vectors();
                return view.hasVector("img", key);
            },
            .split => db.hasGraphNode("g", key),
        };
    }

    fn prepare(case: Case, db: *Database) !void {
        const members = [_]zova.PreparedMember{ case.member(), .main };
        try db.beginPreparable(.{ .writes = members[0..if (case.with_main) 2 else 1] });
        try case.put(db, "prepared");
        if (case.with_main) try db.exec("insert into t values (77, 'prepared')");
        _ = try db.prepareTransaction(xid);
    }

    fn resolve(case: Case, db: *Database) !void {
        const r = try db.resolvePrepared(xid, case.decision);
        try testing.expect(r.recorded);
        try testing.expectEqual(@as(zova.PreparedOutcome, if (case.decision == .commit) .committed else .aborted), r.outcome);
    }

    /// `db` has the transaction's rows if it was committed and none if not.
    fn expectRows(case: Case, db: *Database, committed: bool) !void {
        try testing.expectEqual(committed, try case.has(db, "prepared"));
        var stmt = try db.sqlite_db.prepare("select count(*) from t where x = 77");
        defer stmt.deinit();
        try testing.expect(try stmt.step() == .row);
        try testing.expectEqual(@as(i64, @intFromBool(committed and case.with_main)), stmt.columnInt64(0));
    }

    fn expectStandby(case: Case, path: [:0]const u8, committed: bool) !void {
        var reader = try Database.openWithOptions(path, .{ .read_only = true });
        defer reader.deinit();
        try case.expectRows(&reader, committed);
    }
};

/// An enabled set with a standby, before the new store joins.
const Fixture = struct {
    tmp: testing.TmpDir,
    set: fx.Set = .{},
    buffer: [std.fs.max_path_bytes]u8 = undefined,
    store: [:0]const u8 = undefined,

    fn init(f: *Fixture) !void {
        f.* = .{ .tmp = testing.tmpDir(.{}) };
        errdefer f.tmp.cleanup();
        try f.set.create(f.tmp.sub_path[0..]);
        f.store = try testingDbPath(&f.buffer, f.tmp.sub_path[0..], "new.zova");
        var db = try fx.open(f.set.main);
        defer db.deinit();
        try db.createGraph("g");
        try fx.write(&db, 0);
        _ = try fx.cut(&db);
        _ = try db.exportBootstrap(f.set.bootstrap, null);
        try replication.Standby.create(f.set.standby, f.set.bootstrap);
    }

    fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
    }

    /// Resolve on `db`; then the store takes writes, the outcome is
    /// recorded, and the standby at `path` has the same rows.
    fn finish(f: *Fixture, case: Case, db: *Database, resolver: *Database, path: [:0]const u8) !void {
        _ = f;
        try case.resolve(resolver);
        const committed = case.decision == .commit;
        try case.expectRows(db, committed);
        try case.put(db, "after");
        const again = try db.resolvePrepared(xid, .abort);
        try testing.expect(!again.recorded);
        try testing.expectEqual(@as(zova.PreparedOutcome, if (committed) .committed else .aborted), again.outcome);
        _ = try fx.cut(db);
        try testing.expect(!(try db.replicationStatus(testing.allocator)).invalidated);
        var standby = try replication.Standby.open(testing.allocator, path);
        defer standby.close();
        try fx.follow(db, &standby);
        try case.expectStandby(path, committed);
        var reader = try Database.openWithOptions(path, .{ .read_only = true });
        defer reader.deinit();
        try testing.expect(try case.has(&reader, "after"));
    }
};

/// What is the first to need the store's identity in the history.
const First = enum { cut, @"export", resolution };

/// Start the new store's stream and leave the prepare's file as it was, as
/// a cut that ended in between does.
fn startOnly(db: *Database) !void {
    const mutate = cwal.fault.mutate;
    cwal.fault.mutate = "cut-untranslated";
    defer cwal.fault.mutate = mutate;
    try testing.expectError(error.Busy, fx.cut(db));
}

fn check(case: Case, first: First) !void {
    errdefer std.debug.print("{any}, first {t}\n", .{ case, first });
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var db = try fx.open(f.set.main);
    defer db.deinit();
    try case.addStore(&db, f.store);
    var other = try fx.open(f.set.main);
    defer other.deinit();
    try case.prepare(&db);

    var path = f.set.standby;
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    switch (first) {
        .cut => {
            _ = try fx.cut(&db);
            var standby = try replication.Standby.open(testing.allocator, path);
            defer standby.close();
            try fx.follow(&db, &standby);
        },
        .@"export" => {
            const dir = try testingDbPath(&buffers[0], f.tmp.sub_path[0..], "bootstrap-2");
            path = try testingDbPath(&buffers[1], f.tmp.sub_path[0..], "standby-2.zova");
            _ = try db.exportBootstrap(dir, null);
            try replication.Standby.create(path, dir);
        },
        .resolution => try startOnly(&db),
    }
    try testing.expectEqual(zova.PreparedOutcome.prepared, try other.preparedOutcome(xid));
    try case.expectRows(&other, false);
    if (first != .resolution) try case.expectStandby(path, false);
    try f.finish(case, &db, if (case.other) &other else &db, path);
}

test "#936 a transaction prepared on a store bound or split just before resolves after the first cut or export, and a standby has the same rows" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(First)) |first| for (std.enums.values(Join)) |join| for ([_]bool{ false, true }) |with_main| {
        for ([_]zova.PreparedDecision{ .commit, .abort }) |decision| for ([_]bool{ false, true }) |other| {
            try check(.{ .join = join, .with_main = with_main, .decision = decision, .other = other }, first);
        };
    };
}

test "#936 a standby promoted with such a transaction open resolves it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]zova.PreparedDecision{ .commit, .abort }) |decision| {
        const case: Case = .{ .with_main = true, .decision = decision };
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        {
            var db = try fx.open(f.set.main);
            defer db.deinit();
            try case.addStore(&db, f.store);
            try case.prepare(&db);
            _ = try fx.cut(&db);
            var standby = try replication.Standby.open(testing.allocator, f.set.standby);
            try fx.follow(&db, &standby);
            _ = try standby.promote();
        }
        var promoted = try fx.open(f.set.standby);
        defer promoted.deinit();
        try testing.expectEqual(zova.PreparedOutcome.prepared, try promoted.preparedOutcome(xid));
        try case.resolve(&promoted);
        try case.expectRows(&promoted, decision == .commit);
    }
}

test "#936 a read-only handle does not change the prepare's file: its cut stays Busy until a writer has" {
    if (!cwal_set.available) return error.SkipZigTest;
    const case: Case = .{};
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var db = try fx.open(f.set.main);
    defer db.deinit();
    try case.addStore(&db, f.store);
    try case.prepare(&db);
    var reader = try Database.openWithOptions(f.set.main, .{ .read_only = true });
    defer reader.deinit();
    try startOnly(&db);
    try testing.expectError(error.Busy, fx.cut(&reader));
    _ = try fx.cut(&db);
    _ = try fx.cut(&reader);
    try f.finish(case, &db, &db, f.set.standby);
}

// -- Beside each other ----------------------------------------------------------

/// Runs on another handle of the set at a point of the call under test.
const Beside = struct {
    var db: *Database = undefined;
    var case: Case = undefined;
    var at: []const u8 = "";
    var what: enum { cut, resolution } = undefined;
    var result: anyerror!void = {};

    fn hook(name: []const u8) void {
        if (!std.mem.eql(u8, name, at)) return;
        cwal.test_delay.point_hook = null;
        result = switch (what) {
            .cut => if (fx.cut(db)) |_| {} else |err| err,
            .resolution => case.resolve(db),
        };
    }
};

fn checkBeside(what: @TypeOf(Beside.what), decision: zova.PreparedDecision) !void {
    errdefer std.debug.print("a {t} beside it, {t}\n", .{ what, decision });
    const case: Case = .{ .with_main = true, .decision = decision };
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var db = try fx.open(f.set.main);
    defer db.deinit();
    try case.addStore(&db, f.store);
    var other = try fx.open(f.set.main);
    defer other.deinit();
    try case.prepare(&db);
    Beside.db = &other;
    Beside.case = case;
    Beside.what = what;
    // The resolution has read the file, the cut gives it the identity; or
    // the cut has found the file without it, and the resolution runs first.
    Beside.at = if (what == .cut) "resolve-read" else "translate-prepares";
    Beside.result = error.PointNotReached;
    cwal.test_delay.point_hook = Beside.hook;
    defer cwal.test_delay.point_hook = null;
    if (what == .cut) try case.resolve(&db) else _ = try fx.cut(&db);
    try Beside.result;
    try case.expectRows(&db, decision == .commit);
    _ = try fx.cut(&db);
    var standby = try replication.Standby.open(testing.allocator, f.set.standby);
    defer standby.close();
    try fx.follow(&db, &standby);
    try case.expectStandby(f.set.standby, decision == .commit);
}

test "#936 a resolution beside the first cut: whichever is first, both succeed" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    for ([_]zova.PreparedDecision{ .commit, .abort }) |decision| {
        try checkBeside(.cut, decision);
        try checkBeside(.resolution, decision);
    }
}

// -- Kills ----------------------------------------------------------------------

/// The first cut after the prepare, in a process that dies at an event of it.
fn cutChild(main: [:0]const u8, store: [:0]const u8, at: [:0]const u8) !void {
    const case: Case = .{ .with_main = true };
    var db = try fx.open(main);
    defer db.deinit();
    try case.addStore(&db, store);
    try case.prepare(&db);
    cwal_child.setHooks(&.{.{ "CWAL_CRASH_AT", at }});
    _ = try fx.cut(&db);
    cwal_child.setHooks(&.{.{ "CWAL_CRASH_AT", "0" }});
}

test "#936 the first cut killed at each event: the transaction stays open, resolves, and the standby has the same rows" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    var at: u64 = 1;
    var killed: usize = 0;
    while (true) : (at += 1) {
        if (at > 1000) return error.SweepTooLong;
        errdefer std.debug.print("killed at event {d} of the cut\n", .{at});
        const case: Case = .{ .with_main = true, .decision = if (at % 2 == 0) .commit else .abort };
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        // It lists the new store when it needs it, with no open of its own.
        var survivor = try fx.open(f.set.main);
        defer survivor.deinit();
        var buffer: [24]u8 = undefined;
        var child = try cwal_child.spawn(cutChild, .{ f.set.main, f.store, try std.fmt.bufPrintSentinel(&buffer, "{d}", .{at}, 0) }, .{});
        const result = try child.wait();
        if (result != .killed and !std.meta.eql(result, .{ .exited = 0 })) return error.ChildFailed;
        try testing.expectEqual(zova.PreparedOutcome.prepared, try survivor.preparedOutcome(xid));
        try case.expectRows(&survivor, false);
        if (at % 4 < 2) _ = try fx.cut(&survivor);
        if (at % 3 == 0) {
            var db = try fx.open(f.set.main);
            defer db.deinit();
            try f.finish(case, &db, &db, f.set.standby);
        } else try f.finish(case, &survivor, &survivor, f.set.standby);
        if (result != .killed) break;
        killed += 1;
    }
    std.debug.print("#936: the first cut killed at {d} events\n", .{killed});
    try testing.expect(killed > 10);
}

test "#936 mutations: a cut, an export or a resolution that stops at the store's earlier identity is caught" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    defer cwal.fault.mutate = "";
    for ([_]struct { [:0]const u8, First }{
        .{ "cut-untranslated", .cut },
        .{ "cut-untranslated", .@"export" },
        .{ "resolve-untranslated", .resolution },
    }) |mutation| {
        cwal.fault.mutate = mutation[0];
        const result = check(.{ .with_main = true }, mutation[1]);
        cwal.fault.mutate = "";
        try crash.expectCaught(mutation[0], result);
    }
    // The resolution that has read the file before the cut changed it.
    cwal.fault.mutate = "resolve-untranslated";
    const result = checkBeside(.cut, .commit);
    cwal.fault.mutate = "";
    try crash.expectCaught("resolve-untranslated", result);
}
