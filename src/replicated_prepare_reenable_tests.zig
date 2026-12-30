//! Replication enabled while prepared transactions are outstanding (#416,
//! decision 6). An enable
//! checks every prepare first and carries its hold along; the writer open
//! after the commit point gives each prepare file the identities its stores
//! have in the new history, one atomic replacement per file. A crash, a
//! failed write or an invalidation in between leaves files with old and new
//! identities, which the next writer open completes; a prepare that was
//! valid before always resolves.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
const repl_state = if (cwal_set.available) @import("cwal/repl_state.zig") else struct {};
const node_state = if (cwal_set.available) @import("cwal/node_state.zig") else struct {};
const replication = @import("replication.zig");
const sqlite = @import("sqlite.zig");
const crash = @import("replication_crash_tests.zig");
const test_child = @import("test_child.zig");
const store_fx = @import("replication_record_store_tests.zig");
const standby_fx = @import("replication_standby_tests.zig");
const support = @import("zova_test_support.zig");
const source_fx = @import("replication_source_tests.zig");
const fx = @import("replication_export_tests.zig");
const protect = if (cwal_set.available) @import("cwal/protect.zig") else struct {};
const replication_identity = @import("database/replication_identity.zig");

const Database = zova.Database;
const Xid = zova.PreparedXid;
const a = testing.allocator;
const io = testing.io;

pub const Store = enum { a, b, c, d };
pub const stores = std.enums.values(Store);

/// The prepares of a `Set`: `on_one` writes store a, `on_two` writes b and
/// c, `on_main` writes main. Store d has no hold.
pub const on_one = store_fx.xidOf(1);
pub const on_two = store_fx.xidOf(2);
pub const on_main = store_fx.xidOf(3);
pub const xids = [_]Xid{ on_one, on_two, on_main };

pub fn member(store: Store) zova.PreparedMember {
    return .{ .store = .{ .kind = .vector, .name = @tagName(store) } };
}

pub fn put(db: *Database, store: Store, key: []const u8) !void {
    const view = try (try db.storeView(.vector, @tagName(store))).vectors();
    try view.putVector("v", key, .{ .f32 = &.{ 1, 2 } });
}

pub fn has(db: *Database, store: Store, key: []const u8) !bool {
    const view = try (try db.storeView(.vector, @tagName(store))).vectors();
    return view.hasVector("v", key);
}

pub fn insert(db: *Database, value: u32) !void {
    var sql: [64]u8 = undefined;
    try db.exec(try std.fmt.bufPrintSentinel(&sql, "insert into t values ({d})", .{value}, 0));
}

pub fn count(db: *Database, value: u32) !i64 {
    var sql: [64]u8 = undefined;
    var stmt = try db.sqlite_db.prepare(try std.fmt.bufPrintSentinel(&sql, "select count(*) from t where x = {d}", .{value}, 0));
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

/// Prepare `xids` on the open set.
pub fn prepareAll(db: *Database) !void {
    try db.beginPreparable(.{ .writes = &.{member(.a)} });
    try put(db, .a, "prepared");
    _ = try db.prepareTransaction(on_one);
    try db.beginPreparable(.{ .writes = &.{ member(.b), member(.c) } });
    try put(db, .b, "prepared");
    try put(db, .c, "prepared");
    _ = try db.prepareTransaction(on_two);
    try db.beginPreparable(.{ .writes = &.{.main} });
    try insert(db, 100);
    _ = try db.prepareTransaction(on_main);
}

/// Every held member refuses a write and the others take one; the prepared
/// rows are not visible and each prepare is undecided.
pub fn expectHeld(db: *Database) !void {
    for (xids) |xid| try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xid));
    for ([_]Store{ .a, .b, .c }) |store| {
        try testing.expectError(error.Busy, put(db, store, "other"));
        try testing.expect(!try has(db, store, "prepared"));
    }
    try testing.expectError(error.Busy, insert(db, 1));
    try testing.expectEqual(@as(i64, 0), try count(db, 100));
    try put(db, .d, "other");
}

/// Commit `on_one` and `on_two`, abort `on_main`; then every member takes
/// writes, and a repeat returns the recorded outcome whatever changed since.
pub fn resolveAll(db: *Database) !void {
    const outcomes = [_]zova.PreparedOutcome{ .committed, .committed, .aborted };
    for (xids, outcomes) |xid, outcome| {
        const r = try db.resolvePrepared(xid, if (outcome == .committed) .commit else .abort);
        try testing.expect(r.recorded);
        try testing.expectEqual(outcome, r.outcome);
    }
    for ([_]Store{ .a, .b, .c }) |store| {
        try testing.expect(try has(db, store, "prepared"));
        try put(db, store, "after");
    }
    try testing.expectEqual(@as(i64, 0), try count(db, 100));
    try insert(db, 2);
    for (xids, outcomes) |xid, outcome| {
        const again = try db.resolvePrepared(xid, .commit);
        try testing.expect(!again.recorded);
        try testing.expectEqual(outcome, again.outcome);
    }
}

pub const Files = [xids.len][]u8;

pub fn freeFiles(files: *const Files) void {
    for (files) |bytes| a.free(bytes);
}

/// A CWAL set of main and four stores with `xids` prepared, closed.
pub const Set = struct {
    tmp: testing.TmpDir,
    buffers: [4][std.fs.max_path_bytes]u8 = undefined,
    main: [:0]const u8 = undefined,
    progress: [:0]const u8 = undefined,
    ids: [stores.len][32]u8 = undefined,
    slots: [stores.len]u8 = undefined,
    /// The prepare files as the prepares wrote them.
    original: Files = undefined,

    pub fn init(set: *Set) !void {
        set.* = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
        errdefer set.tmp.cleanup();
        set.main = try set.path(&set.buffers[0], "main.zova");
        set.progress = try set.path(&set.buffers[1], "progress");
        {
            var db = try Database.create(set.main);
            defer db.deinit();
            try db.exec("create table t(x)");
            inline for (stores, 0..) |store, i| {
                var buffer: [std.fs.max_path_bytes]u8 = undefined;
                const store_path = try set.path(&buffer, @tagName(store) ++ ".zova");
                try zova.createVectorStore(store_path);
                set.ids[i] = try storeId(store_path);
                try db.bindNamedStore(.vector, @tagName(store), store_path);
                const view = try db.storeView(.vector, @tagName(store));
                set.slots[i] = view.slot;
                try (try view.vectors()).createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
            }
            try prepareAll(&db);
        }
        set.original = try set.files();
    }

    pub fn deinit(set: *Set) void {
        freeFiles(&set.original);
        set.tmp.cleanup();
    }

    pub fn path(set: *const Set, buffer: []u8, name: []const u8) ![:0]const u8 {
        return std.fmt.bufPrintSentinel(buffer, ".zig-cache/tmp/{s}/{s}", .{ set.tmp.sub_path, name }, 0);
    }

    pub fn open(set: *const Set) !Database {
        return fx.open(set.main);
    }

    pub fn files(set: *const Set) !Files {
        var out: Files = undefined;
        for (&out, xids) |*bytes, xid| {
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            bytes.* = try standby_fx.readFile(a, try cwal.Conn.sidecarPath(&buffer, set.main, &xid, false));
        }
        return out;
    }

    /// How many of the closed set's prepare files on stores (two of the
    /// three) are the ones the prepares wrote. Every other one has the
    /// identities its stores have in the history and is otherwise the same,
    /// and main's file never changes.
    pub fn originals(set: *const Set) !usize {
        const now = try set.files();
        defer freeFiles(&now);
        var state: ?repl_state.State = null;
        var n: usize = 0;
        for (xids, now, set.original, 0..) |xid, bytes, before, i| {
            if (std.mem.eql(u8, bytes, before)) {
                if (i != 2) n += 1;
                continue;
            }
            if (state == null) state = try source_fx.loadState(set.main);
            var sc = try cwal.Conn.readSidecar(set.main, &xid) orelse return error.PrepareFileInvalid;
            defer sc.deinit();
            const masked = try a.dupe(u8, bytes);
            defer a.free(masked);
            for (sc.members[0..sc.nmembers]) |*m| {
                const id = &set.ids[std.mem.indexOfScalar(u8, &set.slots, @intCast(m.slot)) orelse return error.MainFileChanged];
                const incarnation = state.?.members[m.slot].incarnation;
                try testing.expect(incarnation != 0);
                try testing.expectEqualSlices(u8, &cwal.storeIdentity(id, incarnation), &m.store);
                const at = m.offset - cwal.Conn.sidecar_member_size + 16;
                @memcpy(masked[at..][0..16], before[at..][0..16]);
            }
            store_fx.reseal(masked);
            try testing.expectEqualSlices(u8, before, masked);
        }
        return n;
    }

    pub fn expectOriginals(set: *const Set, n: usize) !void {
        try testing.expectEqual(n, try set.originals());
    }

    /// Commit the enable without the writer open that follows it, as a
    /// process that died in between: role `enabled`, no stream, no prepare
    /// file changed.
    pub fn enableOnly(set: *const Set) !void {
        {
            var db = try set.open();
            defer db.deinit();
            var left_wal = false;
            try cwal_set.enableReplication(db.cwal_conn.?, &db.sqlite_db, .{}, &left_wal);
        }
        try testing.expectEqual(node_state.Role.enabled, (try node_state.read(set.main)).?.role);
        try set.expectOriginals(2);
    }

    /// Enable in a process that dies at `point`.
    fn enableKilledAt(set: *const Set, point: []const u8) !void {
        const enable = struct {
            fn run(main: [:0]const u8) !void {
                var db = try Database.open(main);
                defer db.deinit();
                try db.enableReplication(.{});
            }
        }.run;
        var child = try cwal_child.spawn(enable, .{set.main}, .{ .env = &.{.{ "CWAL_KILL", point }} });
        try testing.expectEqual(test_child.Result.killed, try child.wait());
    }

    /// Enable in a process that dies after the first prepare file's
    /// replacement: the streams have started, one file is translated.
    pub fn enablePartly(set: *const Set) !void {
        try set.enableKilledAt("promote-prep-renamed");
        try set.expectOriginals(1);
    }

    /// Invalidate the closed set's history as an open that found a
    /// discontinuity would have (`Source.invalidate`).
    pub fn invalidate(set: *const Set) !void {
        var file = try repl_state.File.open(set.main);
        defer file.close();
        _ = try file.lock(true);
        defer file.unlock();
        var state = try file.load();
        state.invalidation = .{ .reason = .discontinuity, .slot = 0, .k = state.durable_k, .time = 1 };
        try file.store(&state, &.{});
    }

    /// Replace the identity of member `store` in the file of `xid` with
    /// one of no store.
    pub fn spoil(set: *const Set, xid: *const Xid, store: Store) !void {
        var sc = try cwal.Conn.readSidecar(set.main, xid) orelse return error.PrepareFileInvalid;
        defer sc.deinit();
        const slot = set.slots[@backingInt(store)];
        for (sc.members[0..sc.nmembers]) |*m| {
            if (m.slot == slot) @memset(sc.bytes[m.offset - cwal.Conn.sidecar_member_size + 16 ..][0..16], 0xee);
        }
        store_fx.reseal(sc.bytes);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try standby_fx.writeFile(try cwal.Conn.sidecarPath(&buffer, set.main, xid, false), sc.bytes);
    }
};

fn storeId(path: [:0]const u8) ![32]u8 {
    var db = try sqlite.Database.open(path);
    defer db.deinit();
    var stmt = try db.prepare("select value from _zova_meta where key = 'store_id'");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    var id: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&id, stmt.columnText(0));
    return id;
}

pub fn invalidated(db: *Database) !bool {
    return (try db.replicationStatus(a)).invalidated;
}

// -- Enable ------------------------------------------------------------------

/// An enable over three prepares keeps every hold and vote, translates
/// every file, and the prepares resolve; a standby follows the history.
fn checkEnable() !void {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    {
        var db = try set.open();
        defer db.deinit();
        try db.enableReplication(.{});
        try testing.expect(cwal_set.replicationEnabled(db.cwal_conn.?));
        try expectHeld(&db);
    }
    try set.expectOriginals(0);
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const bootstrap = try set.path(&buffers[0], "bootstrap");
    const follower = try set.path(&buffers[1], "standby.zova");
    var db = try set.open();
    defer db.deinit();
    try expectHeld(&db);
    try testing.expect(!try invalidated(&db));
    _ = try db.exportBootstrap(bootstrap, null);
    try replication.Standby.create(follower, bootstrap);
    var standby = try replication.Standby.open(a, follower);
    defer standby.close();
    try resolveAll(&db);
    _ = try fx.cut(&db);
    try fx.follow(&db, &standby);
    var reader = try Database.openWithOptions(follower, .{ .read_only = true });
    defer reader.deinit();
    for ([_]Store{ .a, .b, .c }) |store| try testing.expect(try has(&reader, store, "prepared") and try has(&reader, store, "after"));
    try testing.expectEqual(@as(i64, 0), try count(&reader, 100));
}

test "enable: outstanding prepares keep their holds and votes, take the history's identities and resolve" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkEnable();
}

/// The preflight: a prepare whose store or base is not what it was prepared
/// on refuses the enable, which changes nothing, and the handle goes on.
fn checkPreflight() !void {
    for ([_]bool{ true, false }) |store_changed| {
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        if (store_changed) {
            try set.spoil(&on_two, .c);
        } else {
            // A write outside the hold, with the prepare's file away.
            var buffers: [2][std.Io.Dir.max_path_bytes]u8 = undefined;
            const file = try cwal.Conn.sidecarPath(&buffers[0], set.main, &on_one, false);
            const away = try set.path(&buffers[1], "away");
            try std.Io.Dir.cwd().rename(file, std.Io.Dir.cwd(), away, io);
            {
                var db = try set.open();
                defer db.deinit();
                try put(&db, .a, "foreign");
            }
            try std.Io.Dir.cwd().rename(away, std.Io.Dir.cwd(), file, io);
        }
        const before = try set.files();
        defer freeFiles(&before);
        var db = try set.open();
        defer db.deinit();
        const node_before = try node_state.read(set.main);
        try testing.expectError(error.PreparedMemberChanged, db.enableReplication(.{}));
        try testing.expect(!cwal_set.replicationEnabled(db.cwal_conn.?));
        try testing.expectEqualDeep(node_before, try node_state.read(set.main));
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = try std.fmt.bufPrint(&buffer, "{s}" ++ repl_state.dir_suffix, .{set.main});
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, dir, .{}));
        const after = try set.files();
        defer freeFiles(&after);
        for (before, after) |x, y| try testing.expectEqualSlices(u8, x, y);
        try put(&db, .d, "other");
        const bad = if (store_changed) on_two else on_one;
        try testing.expectError(error.PreparedMemberChanged, db.resolvePrepared(bad, .commit));
        // The operator decides the bad one; its record is on store b.
        _ = try db.resolvePrepared(bad, .abort);
        try db.enableReplication(.{});
        try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(on_main));
        _ = try db.resolvePrepared(if (store_changed) on_one else on_two, .commit);
        _ = try db.resolvePrepared(on_main, .commit);
        try testing.expectEqual(@as(i64, 1), try count(&db, 100));
    }
}

test "enable: a prepare that no longer matches its members refuses it before anything changes" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkPreflight();
}

pub fn failRead(at: u64) void {
    cwal.fault.fail_seen = 0;
    cwal.fault.fail_at = at;
    cwal.fault.fail_tag = "prep-sidecar-open";
}

pub fn failNoRead() void {
    cwal.fault.fail_tag = null;
    cwal.fault.fail_at = 0;
}

/// A prepare file that cannot be opened at one of the reads of an enable,
/// or of the open that goes on with a partly translated one (`partly`):
/// the call fails as one to repeat, never as a changed member or a
/// discontinuity, and the repeat completes with every hold and vote.
fn checkUnreadable(partly: bool) !void {
    var at: u64 = 1;
    while (true) : (at += 1) {
        errdefer std.debug.print("prepare file read {d} failed, partly={}\n", .{ at, partly });
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        if (partly) try set.enablePartly();
        var failed = false;
        {
            defer failNoRead();
            if (partly) failRead(at);
            if (set.open()) |opened| {
                var db = opened;
                defer db.deinit();
                if (!partly) {
                    failRead(at);
                    db.enableReplication(.{}) catch |err| {
                        try testing.expectEqual(error.CantOpen, err);
                        failed = true;
                    };
                }
            } else |err| {
                try testing.expectEqual(error.CantOpen, err);
                failed = true;
            }
            // Past the last read: every one has failed once.
            if (cwal.fault.fail_seen < at) {
                try testing.expect(!failed and at > xids.len);
                return;
            }
        }
        try testing.expect(failed);
        var db = try set.open();
        defer db.deinit();
        if (!cwal_set.replicationEnabled(db.cwal_conn.?)) try db.enableReplication(.{});
        try testing.expect(!try invalidated(&db));
        try expectHeld(&db);
        try set.expectOriginals(0);
        try resolveAll(&db);
    }
}

test "enable: a prepare file that cannot be read fails the enable or the open, which can be repeated" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkUnreadable(false);
    try checkUnreadable(true);
}

fn checkUnreadableEnable() !void {
    try checkUnreadable(false);
}

/// A resolver that died after its commit leaves the hold and a file whose
/// base is gone: the recorded outcome comes first, and the enable goes on.
fn checkOutcomeFirst() !void {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    {
        var db = try set.open();
        defer db.deinit();
        try killResolver(set.main);
        try testing.expectEqual(@as(u32, 2), holds(&db, &on_one));
        try db.enableReplication(.{});
        try testing.expectEqual(zova.PreparedOutcome.committed, try db.preparedOutcome(on_one));
        try testing.expectEqual(@as(u32, 0), holds(&db, &on_one));
        try testing.expect(try has(&db, .a, "prepared"));
        try testing.expect(!try invalidated(&db));
        try put(&db, .a, "after");
        const again = try db.resolvePrepared(on_one, .abort);
        try testing.expect(!again.recorded and again.outcome == .committed);
        _ = try db.resolvePrepared(on_two, .commit);
        _ = try db.resolvePrepared(on_main, .commit);
    }
}

pub fn holds(db: *Database, xid: *const Xid) u32 {
    for (db.cwal_conn.?.holdsNow()) |h| {
        if (h.state != 0 and std.mem.eql(u8, &h.xid, xid)) return h.state;
    }
    return 0;
}

/// A child process resolves `on_one` and dies before it deletes the prepare's
/// file.
pub fn killResolver(main: [:0]const u8) !void {
    var child = try cwal_child.spawn(resolveOne, .{main}, .{ .env = &.{.{ "CWAL_KILL", "resolve-before-unlink" }} });
    try testing.expectEqual(test_child.Result.killed, try child.wait());
}

fn resolveOne(main: [:0]const u8) !void {
    var db = try fx.open(main);
    _ = try db.resolvePrepared(on_one, .commit);
}

test "enable: the recorded outcome of a prepare comes before its base" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkOutcomeFirst();
}

// A file restored after its prepare was resolved is no vote in the new
// history either: nothing is translated, nothing invalidated.
test "enable: the file of a resolved prepare put back is removed, not translated" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    {
        var db = try set.open();
        defer db.deinit();
        try resolveAll(&db);
    }
    {
        var db = try set.open();
        defer db.deinit();
        try db.enableReplication(.{});
        _ = try fx.cut(&db);
    }
    for (xids, set.original) |xid, bytes| {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try standby_fx.writeFile(try cwal.Conn.sidecarPath(&buffer, set.main, &xid, false), bytes);
    }
    var db = try set.open();
    defer db.deinit();
    try testing.expectEqual(@as(usize, 0), try cwal_set.listPrepared(set.main, &.{}));
    try testing.expect(!try invalidated(&db));
    for ([_]Store{ .a, .b, .c }) |store| try put(&db, store, "more");
    try insert(&db, 3);
    try testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(on_two, .abort)).outcome);
    _ = try fx.cut(&db);
}

/// A `.zprep.tmp` is never a vote and never rebuilds a hold: not one a
/// failed prepare left, and not one an interrupted translation left.
fn checkLeftoverTmp() !void {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const other = store_fx.xidOf(9);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    {
        // A complete file for another id, on store d.
        const bytes = try store_fx.replaced(set.original[0], &on_one, &other);
        defer a.free(bytes);
        try standby_fx.writeFile(try cwal.Conn.sidecarPath(&buffer, set.main, &other, true), bytes);
    }
    try set.enableKilledAt("promote-prep-written");
    try set.expectOriginals(2);
    var listed: [8]cwal_set.PreparedTransaction = undefined;
    try testing.expectEqual(xids.len, try cwal_set.listPrepared(set.main, &listed));
    {
        var db = try set.open();
        defer db.deinit();
        try testing.expectEqual(zova.PreparedOutcome.unknown, try db.preparedOutcome(other));
        try testing.expectEqual(@as(u32, 0), holds(&db, &other));
        try expectHeld(&db);
    }
    try set.expectOriginals(0);
    for (xids ++ [_]Xid{other}) |xid| {
        const tmp = try cwal.Conn.sidecarPath(&buffer, set.main, &xid, true);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, tmp, .{}));
    }
    var db = try set.open();
    defer db.deinit();
    try resolveAll(&db);
}

test "enable: a leftover temporary prepare file is no vote and no hold" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkLeftoverTmp();
}

/// A reader that opens with the set enabled and prepare files not translated.
fn checkReader() !void {
    for ([_]bool{ true, false }) |started| {
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        if (started) try set.enablePartly() else try set.enableOnly();
        {
            var reader = try Database.openWithOptions(set.main, .{ .read_only = true });
            defer reader.deinit();
            try testing.expectEqual(@as(i64, 0), try count(&reader, 100));
            try testing.expect(!try has(&reader, .a, "prepared"));
            for ([_]zova.PreparedDecision{ .commit, .abort }) |decision| {
                try testing.expectError(error.ReadOnly, reader.resolvePrepared(on_one, decision));
            }
            if (fx.cut(&reader)) |_| return error.ReaderCut else |err| if (started) try testing.expectEqual(error.Busy, err);
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            const dir = try set.path(&buffer, "bootstrap");
            if (reader.exportBootstrap(dir, null)) |_| return error.ReaderExported else |err| try testing.expectEqual(error.ReadOnly, err);
            try testing.expectEqual(@as(u64, 0), (try reader.historyPosition()).k);
            try testing.expect(!try invalidated(&reader));
        }
        // The reader changed no file.
        try set.expectOriginals(if (started) 1 else 2);
        var db = try set.open();
        defer db.deinit();
        try expectHeld(&db);
        try resolveAll(&db);
        _ = try fx.cut(&db);
    }
}

test "enable: a reader that opens before the prepares are translated reads, and cannot resolve, cut or export" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkReader();
}

// -- The other transitions ----------------------------------------------------

/// Every file of the closed set that a transition writes: main, the node
/// state, the source state and the prepare files.
pub const Durable = struct {
    parts: [6][]u8,

    pub fn read(set: *const Set) !Durable {
        var out: Durable = undefined;
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        out.parts[0] = try standby_fx.readFile(a, set.main);
        out.parts[1] = try standby_fx.readFile(a, try std.fmt.bufPrintSentinel(&buffer, "{s}-node", .{set.main}, 0));
        out.parts[2] = try standby_fx.readFile(a, try std.fmt.bufPrintSentinel(&buffer, "{s}" ++ repl_state.dir_suffix ++ "/" ++ repl_state.file_name, .{set.main}, 0));
        out.parts[3..].* = try set.files();
        return out;
    }

    pub fn deinit(self: *const Durable) void {
        for (self.parts) |bytes| a.free(bytes);
    }

    pub fn expectSame(self: *const Durable, set: *const Set) !void {
        const now = try read(set);
        defer now.deinit();
        for (self.parts, now.parts) |before, after| try testing.expectEqualSlices(u8, before, after);
    }
};

/// A transition that writes a held member or removes what the prepares
/// name keeps its refusal: only an enable, its rollback and a re-mint (#489)
/// run over a hold.
fn checkOthersRefuse() !void {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    {
        var db = try set.open();
        defer db.deinit();
        var not_begun = false;
        try testing.expectError(error.Busy, cwal_set.disableReplication(db.cwal_conn.?, &db.sqlite_db, &not_begun));
        try testing.expectError(error.Busy, db.unbindNamedStore(.vector, "a"));
        try expectHeld(&db);
    }
    try set.expectOriginals(2);
    {
        var db = try set.open();
        defer db.deinit();
        try db.enableReplication(.{});
    }
    // An idle open and close first, so that what follows changes nothing.
    {
        var db = try set.open();
        db.deinit();
    }
    const before = try Durable.read(&set);
    defer before.deinit();
    {
        var db = try set.open();
        defer db.deinit();
        try testing.expectError(error.Busy, db.disableReplication());
        // An unbind on a replication-enabled set (#594): `Busy` as on a
        // plain CWAL set, and its file stays protected.
        try testing.expectError(error.Busy, db.unbindNamedStore(.vector, "a"));
        try testing.expect(!try invalidated(&db));
        _ = try db.storeView(.vector, "a");
        var stmt = try db.sqlite_db.prepare("select count(*) from main._zova_meta where key = '" ++ cwal_set.pending_unbind_key ++ "'");
        defer stmt.deinit();
        try testing.expect(try stmt.step() == .row);
        try testing.expectEqual(@as(i64, 0), stmt.columnInt64(0));
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try testing.expect(try cwal_set.isProtected(try set.path(&buffer, "a.zova")));
    }
    try before.expectSame(&set);
    var db = try set.open();
    defer db.deinit();
    try expectHeld(&db);
    try db.remintHistory();
    try expectHeld(&db);
    try set.expectOriginals(0);
    try resolveAll(&db);
    _ = try fx.cut(&db);
    try db.remintHistory();
    try testing.expectEqual(@as(u64, 1), try fx.cut(&db));
    try db.disableReplication();
    try testing.expect(!cwal_set.replicationEnabled(db.cwal_conn.?));
}

test "outstanding prepares: disabling CWAL or replication and an unbind stay refused and change nothing; a re-mint keeps every hold" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkOthersRefuse();
}

// Role `enabled` without its state file, or with a member that is not
// protected, is damage, not an interrupted enable: the prepare files may
// name the history a rollback would remove. Zova itself never leads there,
// also not by an invalidation, which writes a slot of the state file in
// place. The set stays closed until the file is back; then all resolve.
test "outstanding prepares: an enabled set without its state file or with an unprotected member is not rolled back, and opens once repaired" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    {
        var db = try set.open();
        defer db.deinit();
        try db.enableReplication(.{});
    }
    var buffers: [3][std.Io.Dir.max_path_bytes]u8 = undefined;
    const state = try std.fmt.bufPrintSentinel(&buffers[0], "{s}" ++ repl_state.dir_suffix ++ "/" ++ repl_state.file_name, .{set.main}, 0);
    const away = try set.path(&buffers[1], "away");
    const free_store = try set.path(&buffers[2], "d.zova");
    for ([_]bool{ true, false }) |state_gone| {
        const time = try support.testingFileTime(free_store);
        if (state_gone) try std.Io.Dir.cwd().rename(state, std.Io.Dir.cwd(), away, io) else try protect.unprotect(free_store, null);
        try support.testingSetFileTime(free_store, time);
        try testing.expectError(error.Busy, set.open());
        try testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(set.main, .{ .read_only = true }));
        try testing.expectEqual(node_state.Role.enabled, (try node_state.read(set.main)).?.role);
        for (&xids) |*xid| {
            var sc = try cwal.Conn.readSidecar(set.main, xid) orelse return error.PrepareFileInvalid;
            sc.deinit();
        }
        if (state_gone) try std.Io.Dir.cwd().rename(away, std.Io.Dir.cwd(), state, io) else try protect.protect(free_store, null);
        try support.testingSetFileTime(free_store, time);
        var db = try set.open();
        defer db.deinit();
        try expectHeld(&db);
        try testing.expect(!try invalidated(&db));
    }
    var db = try set.open();
    defer db.deinit();
    try resolveAll(&db);
    _ = try fx.cut(&db);
}

// -- Invalidation --------------------------------------------------------------

/// How far the enable had come when the history was invalidated.
const Stage = enum { not_started, partly, done };

/// An invalidated history never keeps a valid prepare from resolving: not
/// before the streams started (the identities are still those of the
/// prepares), not with part of the files translated (the next open
/// translates the rest), not afterwards. A re-mint (#489) starts a new
/// history over them, whose identities they take.
fn checkInvalidated(stage: Stage) !void {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    switch (stage) {
        .not_started => try set.enableOnly(),
        .partly => try set.enablePartly(),
        .done => {
            var db = try set.open();
            defer db.deinit();
            try db.enableReplication(.{});
        },
    }
    try set.invalidate();
    {
        var db = try set.open();
        defer db.deinit();
        try testing.expect(try invalidated(&db));
        try expectHeld(&db);
    }
    try set.expectOriginals(if (stage == .not_started) 2 else 0);
    const before = try Durable.read(&set);
    defer before.deinit();
    {
        var db = try set.open();
        defer db.deinit();
        try testing.expectError(error.Busy, db.disableReplication());
        try testing.expectError(error.ReplicationHistoryDiscontinuity, fx.cut(&db));
    }
    try before.expectSame(&set);
    var db = try set.open();
    defer db.deinit();
    try expectHeld(&db);
    try db.remintHistory();
    try testing.expect(!try invalidated(&db));
    try expectHeld(&db);
    try set.expectOriginals(0);
    try resolveAll(&db);
    try insert(&db, 4);
    try testing.expectEqual(@as(u64, 1), try fx.cut(&db));
}

fn checkInvalidatedAll() !void {
    for (std.enums.values(Stage)) |stage| checkInvalidated(stage) catch |err| {
        if (cwal.fault.mutate.len == 0) std.debug.print("invalidated {s}\n", .{@tagName(stage)});
        return err;
    };
}

test "invalidation: before the streams start, between two prepare files and after them, a re-mint keeps every prepare, which then resolves" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkInvalidatedAll();
}

// The same with the discontinuity found by the open that has to translate:
// main names a foreign history before the streams start, or the node state
// another one with part of the files translated.
test "invalidation: the open that finds the discontinuity leaves every prepare resolvable" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Stage{ .not_started, .partly }) |stage| {
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        if (stage == .not_started) {
            var db = try set.open();
            defer db.deinit();
            _ = try db.resolvePrepared(on_main, .abort);
            var left_wal = false;
            try cwal_set.enableReplication(db.cwal_conn.?, &db.sqlite_db, .{}, &left_wal);
            const foreign: [16]u8 = @splat(0xf0);
            try db.sqlite_db.beginDeclared(sqlite.Footprint.member(0));
            try replication_identity.write(&db.sqlite_db, &foreign);
            try db.sqlite_db.commit();
        } else {
            try set.enablePartly();
            var node = (try node_state.read(set.main)).?;
            node.current = @splat(0xf0);
            try node_state.write(set.main, &node);
        }
        var db = try set.open();
        defer db.deinit();
        const status = try db.replicationStatus(a);
        try testing.expect(status.invalidated and status.invalidation_reason == .discontinuity);
        for (xids[0..2]) |xid| {
            try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xid));
            try testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(xid, .commit)).outcome);
        }
        if (stage == .partly) _ = try db.resolvePrepared(on_main, .abort);
        for ([_]Store{ .a, .b, .c }) |store| try testing.expect(try has(&db, store, "prepared"));
        try db.remintHistory();
        try testing.expectEqual(@as(u64, 1), try fx.cut(&db));
    }
}

// -- Identities of no store ------------------------------------------------------

/// After the commit point a prepare file names a store that the set does not
/// have: the open succeeds, leaves the whole file and its hold, and records
/// a discontinuity; the other prepares are translated and resolve.
fn checkBadIdentity() !void {
    for ([_]bool{ true, false }) |two_members| {
        var set: Set = undefined;
        try set.init();
        defer set.deinit();
        try set.enableOnly();
        // Of `on_two`'s members, b is right and c is not.
        const bad: usize = if (two_members) 1 else 0;
        try set.spoil(&xids[bad], if (two_members) .c else .a);
        const spoiled = try set.files();
        defer freeFiles(&spoiled);
        {
            var db = try set.open();
            defer db.deinit();
            try expectHeld(&db);
            const status = try db.replicationStatus(a);
            try testing.expect(status.invalidated and status.invalidation_reason == .discontinuity);
            try testing.expectEqual(@as(u64, 0), status.last_k);
            try testing.expectError(error.ReplicationHistoryDiscontinuity, fx.cut(&db));
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            try testing.expectError(error.ReplicationHistoryDiscontinuity, db.exportBootstrap(try set.path(&buffer, "bootstrap"), null));
        }
        const after = try set.files();
        defer freeFiles(&after);
        try testing.expectEqualSlices(u8, spoiled[bad], after[bad]);
        try testing.expect(!std.mem.eql(u8, spoiled[1 - bad], after[1 - bad]));
        var db = try set.open();
        defer db.deinit();
        try testing.expectError(error.PreparedMemberChanged, db.resolvePrepared(xids[bad], .commit));
        try testing.expectError(error.PreparedMemberChanged, db.resolvePrepared(xids[bad], .abort));
        for (xids, 0..) |xid, i| {
            if (i == bad) continue;
            try testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(xid, .commit)).outcome);
        }
        try testing.expectEqual(@as(i64, 1), try count(&db, 100));
        try insert(&db, 5);
        try testing.expectError(error.Busy, put(&db, if (two_members) .b else .a, "other"));
        try put(&db, if (two_members) .a else .b, "other");
        try put(&db, .d, "more");
        try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xids[bad]));
    }
}

test "identity: a prepare of another store is left whole, invalidates the history, and stops neither the open nor the other prepares" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkBadIdentity();
}

// -- A to B to C ------------------------------------------------------------------

// Two prepares made on A stay open across two promotions and two enables and
// resolve on the last node, whether or not it replicates.
test "promotion chain: prepares made on A are open on B and on C, re-enabled each time, and resolve" {
    if (!cwal_set.available) return error.SkipZigTest;
    const promote_fx = @import("replication_promote_prepares_tests.zig");
    var stream: store_fx.Stream = undefined;
    try stream.init();
    defer stream.deinit();
    const open_xids = [_]Xid{ store_fx.xidOf(1), store_fx.xidOf(2) };
    var buffers: [3][2][std.fs.max_path_bytes]u8 = undefined;
    const names = [_][2][]const u8{ .{ "b.zova", "b-boot" }, .{ "c.zova", "c-boot" }, .{ "d.zova", "d-boot" } };
    var nodes: [3][:0]const u8 = undefined;
    var boots: [3][:0]const u8 = undefined;
    for (names, 0..) |name, i| {
        nodes[i] = try stream.pathOf(&buffers[i][0], name[0]);
        boots[i] = try stream.pathOf(&buffers[i][1], name[1]);
    }
    try stream.standbyAt(nodes[0], 1);
    for (nodes, 0..) |node, i| {
        {
            var standby = try replication.Standby.open(a, node);
            _ = try standby.promote();
        }
        try promote_fx.expectFiles(&stream, node, 1);
        // The last node resolves without replication.
        if (i == 2) break;
        {
            var db = try fx.open(node);
            defer db.deinit();
            try db.enableReplication(.{});
            for (open_xids) |xid| try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xid));
            try testing.expectError(error.Busy, db.exec("insert into t values (9000, 'held')"));
            _ = try db.exportBootstrap(boots[i], null);
        }
        try replication.Standby.create(nodes[i + 1], boots[i]);
        // Resolved here too, in the other order of decisions.
        var db = try fx.open(node);
        defer db.deinit();
        try testing.expectEqual(zova.PreparedOutcome.aborted, (try db.resolvePrepared(open_xids[0], .abort)).outcome);
        try testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(open_xids[1], .commit)).outcome);
        _ = try fx.cut(&db);
    }
    try promote_fx.expectResolves(&stream, nodes[2], true);
}

// -- Kills, power loss and failed writes --------------------------------------------

/// The files of a closed set, put back before each run of a sweep: in place,
/// since a main file that is another inode is another installation.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    files: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn take(set: *const Set) !Snapshot {
        try support.testingNextFileTime();
        var self: Snapshot = .{ .arena = .init(a) };
        errdefer self.arena.deinit();
        const keep = self.arena.allocator();
        var walker = try set.tmp.dir.walk(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind == .file) try self.files.put(keep, try keep.dupe(u8, entry.path), try entry.dir.readFileAlloc(io, entry.basename, keep, .unlimited));
        }
        return self;
    }

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
    }

    pub fn restore(self: *const Snapshot, set: *const Set) !void {
        {
            var walker = try set.tmp.dir.walk(a);
            defer walker.deinit();
            while (try walker.next(io)) |entry| {
                if (entry.kind == .file and !self.files.contains(entry.path)) try entry.dir.deleteFile(io, entry.basename);
            }
        }
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        try set.tmp.dir.deleteTree(io, std.fs.path.basename(try std.fmt.bufPrint(&buffer, "{s}" ++ repl_state.dir_suffix, .{set.main})));
        var it = self.files.iterator();
        while (it.next()) |file| {
            // `<main>-repl/` of a snapshot taken with replication enabled.
            if (std.fs.path.dirname(file.key_ptr.*)) |dir| set.tmp.dir.createDir(io, dir, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
            try set.tmp.dir.writeFile(io, .{ .sub_path = file.key_ptr.*, .data = file.value_ptr.* });
        }
    }
};

/// An enable over three prepares, interrupted anywhere: the set is enabled
/// or not, every prepare file is a valid vote, every hold is rebuilt, the
/// history is valid, and the enable completes; then every prepare resolves.
const EnableScenario = struct {
    set: *const Set,

    const Context = struct {
        set: Set,
        snapshot: Snapshot,
        /// The sweep's runs that left the set enabled, by the number of
        /// prepare files not translated yet.
        partial: [3]usize = @splat(0),

        fn init(context: *Context) !void {
            context.partial = @splat(0);
            try context.set.init();
            errdefer context.set.deinit();
            context.snapshot = try .take(&context.set);
        }

        fn deinit(context: *Context) void {
            context.snapshot.deinit();
            context.set.deinit();
        }
    };

    pub fn init(s: *EnableScenario, context: *Context) !void {
        s.set = &context.set;
        try context.snapshot.restore(s.set);
    }

    pub fn deinit(_: *EnableScenario) void {}

    pub fn job(s: *const EnableScenario) crash.Job {
        return .{ .kind = .enable, .main = s.set.main, .progress = s.set.progress };
    }

    /// Whether the set was enabled.
    pub fn check(s: *EnableScenario, context: *Context, complete: bool) !bool {
        const node = try node_state.read(s.set.main);
        const enabled = node != null and node.?.role == .enabled;
        const left = try s.set.originals();
        if (complete) try testing.expect(enabled and left == 0);
        if (enabled) context.partial[left] += 1 else try testing.expectEqual(@as(usize, 2), left);
        {
            var db = try s.set.open();
            defer db.deinit();
            try testing.expectEqual(enabled, cwal_set.replicationEnabled(db.cwal_conn.?));
            try expectHeld(&db);
            if (enabled) try testing.expect(!try invalidated(&db));
        }
        if (!enabled) {
            try s.set.expectOriginals(2);
            var db = try s.set.open();
            defer db.deinit();
            try db.enableReplication(.{});
            try expectHeld(&db);
        }
        try s.set.expectOriginals(0);
        var db = try s.set.open();
        defer db.deinit();
        try resolveAll(&db);
        _ = try fx.cut(&db);
        try testing.expect(!try invalidated(&db));
        return enabled;
    }
};

/// An enable has about 1200 events and the open after it 600, most of them
/// in a set's open and close. A sweep kills at every seventh to keep the
/// suite short; 1 kills at all. The named steps and each operation on a
/// prepare file are all in the power-loss sweep.
const kill_step = 7;

/// An enable killed at each `kill_step`th event until one finishes; with `point`,
/// the same of the writer open that rolls back or completes what an enable
/// killed at `point` left. With `mutation`, in that process.
fn sweepKills(context: *EnableScenario.Context, point: ?[:0]const u8, mutation: [:0]const u8) !crash.Stats {
    var stats: crash.Stats = .{};
    var at: u64 = 1;
    while (at <= 5000) : (at += kill_step) {
        var scenario: EnableScenario = undefined;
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
        const enabled = scenario.check(context, point == null and outcome == .finished) catch |err| {
            if (mutation.len == 0) std.debug.print("enable over prepares, after {s}: killed at event {d}: {s}\n", .{ point orelse "nothing", at, @errorName(err) });
            return err;
        };
        stats.add(outcome, @intFromBool(enabled), 0);
        if (outcome == .finished) return stats;
    }
    return error.SweepTooLong;
}

test "kills: an enable over prepares killed throughout keeps every hold and vote, and completes" {
    if (!cwal_set.available) return error.SkipZigTest;
    var context: EnableScenario.Context = undefined;
    try context.init();
    defer context.deinit();
    const stats = try sweepKills(&context, null, "");
    std.debug.print("enable over prepares: {d} runs, {d} killed, {d} not enabled, {d} enabled ({any} with 0, 1, 2 files left)\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced, context.partial });
    try testing.expect(stats.at_start > 0);
    for (context.partial) |n| try testing.expect(n > 0);
}

/// `repl_enable_state`: rolled back. The others: completed.
const open_points = [_][:0]const u8{ "repl_enable_state", "promote-prep-written", "promote-prep-renamed" };

test "kills: the open that rolls back or completes an interrupted enable over prepares, killed throughout, converges" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (open_points, 0..) |point, i| {
        var context: EnableScenario.Context = undefined;
        try context.init();
        defer context.deinit();
        const stats = try sweepKills(&context, point, "");
        std.debug.print("open after an enable killed at {s}: {d} runs, {d} killed\n", .{ point, stats.runs, stats.killed });
        try testing.expect(stats.killed > 0);
        try testing.expect(if (i == 0) stats.advanced == 0 else stats.at_start == 0);
    }
}

const enable_loss_tags = crash.cellTags("prep") ++ ",repl_enable_state,node-state-written,node-state-renamed,repl-state_written,promote-prep-written,promote-prep-renamed";

test "power loss at each step of an enable over prepares, and ENOSPC or EIO at each prepare file operation, keep every hold and vote, and the retry completes" {
    if (!cwal_set.available) return error.SkipZigTest;
    var context: EnableScenario.Context = undefined;
    try context.init();
    defer context.deinit();
    const stats = try crash.sweepCellPowerLoss(EnableScenario, &context, "enable over prepares", enable_loss_tags, "");
    const faults = try crash.sweepCellFailures(EnableScenario, &context, "enable over prepares", comptime crash.cellTags("prep"));
    std.debug.print("enable over prepares, power loss: {d} runs, {d} killed; {d} failed operations (ENOSPC and EIO)\n", .{ stats.runs, stats.killed, faults });
    // Of each of two files: its creation, write, sync, rename and
    // directory syncs, with each error.
    try testing.expect(stats.advanced > 0 and faults >= 2 * 2 * 5);
}

/// An enable that stopped before role `enabled` is rolled back, and the
/// prepare files are not touched: the history they would name is gone.
fn checkRolledBack() !void {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try set.enableKilledAt("repl_enable_state");
    {
        var db = try set.open();
        defer db.deinit();
        try testing.expect(!cwal_set.replicationEnabled(db.cwal_conn.?));
        try expectHeld(&db);
    }
    try set.expectOriginals(2);
    var db = try set.open();
    defer db.deinit();
    try resolveAll(&db);
}

test "enable mutations: no preflight, a late outcome check, an enable or checkpoint refused over a hold, files left untranslated, cut before translation, translated before a rollback or in part, a silent bad identity, every transition exempt and an unsynced file are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    const checks = [_]*const fn () anyerror!void{ checkEnable, checkPreflight, checkOutcomeFirst, checkReader, checkRolledBack, checkBadIdentity, checkOthersRefuse };
    for (checks) |check| try check();
    defer cwal.fault.mutate = "";
    const mutations = [_]struct { []const u8, *const fn () anyerror!void }{
        .{ "alone-prepares-refused", checkEnable },
        .{ "alone-checkpoint-held", checkEnable },
        .{ "reenable-untranslated", checkEnable },
        .{ "reenable-no-preflight", checkPreflight },
        .{ "reenable-outcome-late", checkOutcomeFirst },
        .{ "prep-unreadable-absent", checkUnreadableEnable },
        .{ "reenable-cut-untranslated", checkReader },
        .{ "reenable-before-rollback", checkRolledBack },
        .{ "reenable-partial-file", checkBadIdentity },
        .{ "reenable-bad-silent", checkBadIdentity },
        .{ "alone-over-prepares", checkOthersRefuse },
    };
    for (mutations) |mutation| {
        cwal.fault.mutate = mutation[0];
        const result = mutation[1]();
        cwal.fault.mutate = "";
        std.debug.print("mutation {s}: {any}\n", .{ mutation[0], result });
        try crash.expectCaught(mutation[0], result);
    }
    var context: EnableScenario.Context = undefined;
    try context.init();
    defer context.deinit();
    try crash.expectPowerLossCaught(EnableScenario, &context, crash.cellTags("prep"), "promote-prep-unsynced");
}
