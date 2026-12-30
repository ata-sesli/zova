//! A bootstrap export with open prepared transactions (#414, decisions 7.5
//! point 3): the export pins a floor before its cut, ships the members at
//! cut k and its open set O_k as `prepared` records in the bootstrap's
//! `prepared` file, with images from the live or the retired sidecar, and
//! releases the pin when it ends. While a live export holds a pin, no cut
//! deletes a retired sidecar; a dead export's pin is reclaimed. A standby
//! refuses a bootstrap without the file, or with a file that does not
//! match its position, and imports the open prepares (#416).
//!
//! Prepares go through the internal API; prepare_exposure_tests.zig has the
//! public one.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const os = cwal.os;
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
const test_child = @import("test_child.zig");
const format = @import("replication_format.zig");
const replication = @import("replication.zig");
const sidecar_module = @import("replication_sidecar.zig");
const replication_export = if (cwal_set.available) @import("replication_export.zig") else struct {};
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const fx = @import("replication_export_tests.zig");
const src_fx = @import("replication_prepare_source_tests.zig");

const Database = zova.Database;
const Xid = [16]u8;

fn xidOf(n: u8) Xid {
    var x: Xid = @splat(0);
    x[0] = 0x6b;
    x[15] = n;
    return x;
}

fn exists(path: [:0]const u8) bool {
    return os.exists(path);
}

fn retiredExists(main: [:0]const u8, xid: Xid) !bool {
    var buf: [1100]u8 = undefined;
    return exists(try cwal.Conn.retiredSidecarPath(&buf, main, &xid));
}

fn readFile(path: [:0]const u8) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Dir.cwd().readFileAlloc(io, path, testing.allocator, .unlimited);
}

fn writeFile(path: [:0]const u8, bytes: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

fn pathIn(buffer: []u8, dir: []const u8, name: []const u8) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buffer, "{s}/{s}", .{ dir, name }, 0);
}

/// The standby at `path` (closed) has exactly `want` open, in its apply
/// record.
fn expectStandbyOpen(path: [:0]const u8, want: []const Xid) !void {
    const record = try sidecar_module.readRecord(path);
    try testing.expectEqual(want.len, record.open.slice().len);
    for (want, record.open.slice()) |w, got| try testing.expectEqualSlices(u8, &w, &got);
}

/// Every export pin slot of `db`'s history is free.
fn expectNoPins(db: *Database) !void {
    const shared = db.cwal_conn.?.repl.?.shared;
    for (&shared.export_pins) |*floor| try testing.expectEqual(@as(u64, 0), @atomicLoad(u64, floor, .acquire));
}

/// A bootstrap's `prepared` file, checked against its `position`.
const Prepared = struct {
    bytes: []u8,
    view: format.BootstrapPreparedView,
    position: sidecar_module.Record,

    fn read(dir: [:0]const u8) !Prepared {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const position_bytes = try readFile(try pathIn(&buffer, dir, sidecar_module.bootstrap_position_name));
        defer testing.allocator.free(position_bytes);
        try testing.expectEqual(@as(usize, sidecar_module.record_slot_len), position_bytes.len);
        const position = try sidecar_module.decodeBootstrapPosition(position_bytes[0..sidecar_module.record_slot_len]);
        const bytes = try readFile(try pathIn(&buffer, dir, sidecar_module.bootstrap_prepared_name));
        errdefer testing.allocator.free(bytes);
        var slots: u32 = 0;
        var page_sizes: [format.max_slot + 1]u32 = @splat(0);
        for (position.cut.slice()) |m| {
            slots |= @as(u32, 1) << @intCast(m.slot);
            page_sizes[m.slot] = m.page_size;
        }
        const view = try format.decodeBootstrapPrepared(bytes, position.history_id, position.k, slots, &page_sizes);
        return .{ .bytes = bytes, .view = view, .position = position };
    }

    fn deinit(p: *Prepared) void {
        testing.allocator.free(p.bytes);
    }

    /// The xids of its records, in order.
    fn xids(p: *const Prepared, out: []Xid) usize {
        var it = p.view.records();
        var n: usize = 0;
        while (it.next()) |record| : (n += 1) out[n] = record.prepared.xid;
        return n;
    }
};

/// The bytes of the `prepared` record of `xid` among `count` records at
/// `start` of `bytes` (an envelope or a `prepared` file).
fn recordBytes(bytes: []const u8, start: usize, count: u32, xid: Xid) ?[]const u8 {
    var it: format.RecordIterator = .{ .bytes = bytes, .remaining = count, .off = start };
    var at = start;
    while (it.next()) |record| {
        const end = it.off;
        switch (record) {
            .prepared => |p| if (std.mem.eql(u8, &p.xid, &xid)) return bytes[at..end],
            .resolved => {},
        }
        at = end;
    }
    return null;
}

/// The record of `xid` in the file equals the one in the envelope that
/// opened it, byte for byte: the same images.
fn expectSameRecord(db: *Database, file: *const Prepared, envelope_k: u64, xid: Xid) !void {
    const envelope = try db.readEnvelope(testing.allocator, file.position.history_id, envelope_k);
    defer testing.allocator.free(envelope);
    const view = try format.decode(envelope);
    const want = recordBytes(envelope, view.records_off, view.record_count, xid) orelse return error.RecordNotInEnvelope;
    const got = recordBytes(file.bytes, format.bootstrap_prepared_header_len, file.view.count, xid) orelse return error.RecordNotInBootstrap;
    try testing.expectEqualSlices(u8, want, got);
}

// -- Hooks ------------------------------------------------------------------

var hook_at: []const u8 = "";
var hook_run: ?*const fn () anyerror!void = null;
var hook_err: ?anyerror = null;
var hook_main: [:0]const u8 = "";
var hook_other: *Database = undefined;
var hook_third: *Database = undefined;
var hook_fourth: *Database = undefined;
var hook_xid: Xid = undefined;
var hook_dir: [:0]const u8 = "";

fn hookPoint(name: []const u8) void {
    const run = hook_run orelse return;
    if (!std.mem.eql(u8, name, hook_at)) return;
    hook_run = null;
    run() catch |err| {
        hook_err = err;
    };
}

fn arm(at: []const u8, run: *const fn () anyerror!void) void {
    hook_at = at;
    hook_err = null;
    hook_run = run;
    cwal.test_delay.point_hook = hookPoint;
}

/// Disarm; fail if the hook ran into an error or did not run.
fn disarm() !void {
    cwal.test_delay.point_hook = null;
    const missed = hook_run != null;
    hook_run = null;
    if (hook_err) |err| return err;
    if (missed) return error.HookNotReached;
}

/// Resolve the prepare and cut its `resolved` record: the cut's open set no
/// longer has it, so only a live pin keeps its retired sidecar.
fn resolveAndCut() anyerror!void {
    try src_fx.resolve(hook_other, hook_xid, true);
    _ = try fx.cut(hook_third);
    if (!try retiredExists(hook_main, hook_xid)) return error.RetiredDeletedUnderPin;
}

/// A second export runs to its end inside the first one, then the prepare
/// is resolved and cut.
fn exportThenResolve() anyerror!void {
    _ = try hook_fourth.exportBootstrap(hook_dir, null);
    try resolveAndCut();
}

// -- Racing resolution ------------------------------------------------------

/// A prepare open at the export's cut and resolved (and cut) after it, while
/// the export copies: the export reads its retired sidecar, which its pin
/// keeps (`export-pin-ignored` and `export-pin-late` delete it), and ships
/// it in `prepared` (`export-no-open-set` ships none). The record equals
/// the one of the envelope that opened it. The next cut after the export
/// deletes the sidecar.
pub fn checkRacingResolution() !void {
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
    hook_main = set.main;
    hook_other = &other;
    hook_third = &third;

    hook_xid = xidOf(1);
    try src_fx.prepare(&other, .main, hook_xid, 500);
    const opened_k = try fx.cut(&db);
    arm("export-cut-unlocked", resolveAndCut);
    const exported = db.exportBootstrap(set.bootstrap, null);
    try disarm();
    const position = try exported;
    try expectNoPins(&db);

    var file = try Prepared.read(set.bootstrap);
    defer file.deinit();
    var xids: [8]Xid = undefined;
    try testing.expectEqual(@as(usize, 1), file.xids(&xids));
    try testing.expectEqualSlices(u8, &hook_xid, &xids[0]);
    try testing.expectEqual(position.k, file.position.k);
    try expectSameRecord(&db, &file, opened_k, hook_xid);

    // A standby imports the prepare (#416), and the resolution's cut
    // closes it.
    try replication.Standby.create(set.standby, set.bootstrap);
    try expectStandbyOpen(set.standby, &.{hook_xid});
    {
        var standby = try replication.Standby.open(testing.allocator, set.standby);
        defer standby.close();
        try fx.follow(&db, &standby);
    }
    try expectStandbyOpen(set.standby, &.{});

    // The pin is gone: the next cut deletes the retired sidecar.
    try testing.expect(try retiredExists(set.main, hook_xid));
    _ = try fx.cut(&db);
    try testing.expect(!try retiredExists(set.main, hook_xid));
}

test "export: a prepare open at the export's cut and resolved during its copy ships with its images from the retired sidecar, which the export's pin keeps" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkRacingResolution();
}

// -- Concurrent exports -----------------------------------------------------

/// Two exports at once take two pin slots: the second one's release leaves
/// the first one's pin (`export-pin-slot-shared` shares a slot, without its
/// lock), so a cut during the first one's copy keeps the retired sidecar.
pub fn checkConcurrentExports() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var second_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const second = try testingDbPath(&second_buffer, tmp.sub_path[0..], "bootstrap-2");
    var db = try fx.open(set.main);
    defer db.deinit();
    var other = try fx.open(set.main);
    defer other.deinit();
    var third = try fx.open(set.main);
    defer third.deinit();
    var fourth = try fx.open(set.main);
    defer fourth.deinit();
    hook_main = set.main;
    hook_other = &other;
    hook_third = &third;
    hook_fourth = &fourth;
    hook_dir = second;

    hook_xid = xidOf(2);
    try src_fx.prepare(&other, .main, hook_xid, 501);
    arm("export-before-images", exportThenResolve);
    const exported = db.exportBootstrap(set.bootstrap, null);
    try disarm();
    _ = try exported;
    try expectNoPins(&db);
    for ([_][:0]const u8{ set.bootstrap, second }) |dir| {
        var file = try Prepared.read(dir);
        defer file.deinit();
        var xids: [8]Xid = undefined;
        try testing.expectEqual(@as(usize, 1), file.xids(&xids));
        try testing.expectEqualSlices(u8, &hook_xid, &xids[0]);
    }
    _ = try fx.cut(&db);
    try testing.expect(!try retiredExists(set.main, hook_xid));
}

test "export: two exports at once hold two pins; the second one's release keeps the first one's" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkConcurrentExports();
}

// -- Exporter death ---------------------------------------------------------

var exit_at: []const u8 = "";

fn exitAt(name: []const u8) void {
    if (std.mem.eql(u8, name, exit_at)) cwal.test_delay.exitAt(name);
}

/// The dying child: it says that it has the set open, waits, and exports.
fn exportAndDie(main: [:0]const u8, bootstrap: [:0]const u8) !void {
    var db = try fx.open(main);
    try test_child.parent.send("o");
    var byte: [1]u8 = undefined;
    try test_child.parent.receive(&byte);
    exit_at = "export-before-images";
    cwal.test_delay.point_hook = exitAt;
    _ = try db.exportBootstrap(bootstrap, null);
    return error.PointNotReached;
}

/// An export that dies at `export-before-images` leaves its pin's floor
/// with no holder: the next cut's deletion reclaims it and deletes the
/// retired sidecar (`export-pin-no-reclaim` keeps it). A handle stays open
/// throughout, so no recovery resets the page. The bootstrap has no
/// `position`.
pub fn checkExporterDeath() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var child = try cwal_child.spawn(exportAndDie, .{ set.main, set.bootstrap }, .{});
    defer child.kill();
    var byte: [1]u8 = undefined;
    try child.receive(&byte);
    var other = try fx.open(set.main);
    defer other.deinit();
    const xid = xidOf(3);
    try src_fx.prepare(&other, .main, xid, 502);
    try child.send("g");
    // Exit 0: it died at its point.
    try child.finish();

    // Its floor is still in the page, with nobody holding its byte.
    var floors: usize = 0;
    for (&other.cwal_conn.?.repl.?.shared.export_pins) |*floor| floors += @intFromBool(@atomicLoad(u64, floor, .acquire) != 0);
    try testing.expectEqual(@as(usize, 1), floors);
    try src_fx.resolve(&other, xid, true);
    _ = try fx.cut(&other);
    try testing.expect(!try retiredExists(set.main, xid));
    try expectNoPins(&other);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expect(!exists(try pathIn(&buffer, set.bootstrap, sidecar_module.bootstrap_position_name)));
    try testing.expectError(error.ReplicationNeedsBootstrap, replication.Standby.create(set.standby, set.bootstrap));
}

test "export: a dead export's pin is reclaimed by the next cut, which then deletes the retired sidecar" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkExporterDeath();
}

// -- Release and slot reuse -------------------------------------------------

fn failCopy() anyerror!void {
    return error.CopyFailed;
}

/// Each export releases its pin, also a failed one, so more exports than
/// pin slots run one after another (`export-pin-kept` leaves its floor
/// and its slot taken).
pub fn checkPinRelease() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try fx.open(set.main);
    defer db.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var name: [16]u8 = undefined;

    replication_export.test_during_copy = failCopy;
    const failed = db.exportBootstrap(try testingDbPath(&buffer, tmp.sub_path[0..], "failed"), null);
    replication_export.test_during_copy = null;
    try testing.expectError(error.CantOpen, failed);
    try expectNoPins(&db);

    for (0..cwal.repl_source.max_export_pins + 2) |i| {
        const dir = try testingDbPath(&buffer, tmp.sub_path[0..], try std.fmt.bufPrint(&name, "b{d}", .{i}));
        _ = try db.exportBootstrap(dir, null);
        try expectNoPins(&db);
    }
}

test "export: every export releases its pin, also a failed one, so later exports reuse the slots" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkPinRelease();
}

// -- Bootstrap plus envelopes -----------------------------------------------

/// The bootstrap's open set, followed through the envelopes after its cut,
/// is the source's: each `prepared` record opens an id not open, each
/// `resolved` record closes an open one with its outcome. At the last cut
/// the set equals the source's stored open set. Once every prepare is
/// resolved, a new export has an empty `prepared` file and makes a standby
/// that follows the source.
pub fn checkFollowRecords() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try fx.open(set.main);
    defer db.deinit();
    var a = try fx.open(set.main);
    defer a.deinit();
    var b = try fx.open(set.main);
    defer b.deinit();

    const x = xidOf(10);
    const y = xidOf(11);
    const z = xidOf(12);
    try fx.write(&db, 0);
    try src_fx.prepare(&a, .main, x, 600);
    const x_k = try fx.cut(&db);
    try src_fx.prepare(&b, .vec, y, 601);
    const position = try db.exportBootstrap(set.bootstrap, null);
    var file = try Prepared.read(set.bootstrap);
    defer file.deinit();
    var open: [8]Xid = undefined;
    var n = file.xids(&open);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqualSlices(u8, &x, &open[0]);
    try testing.expectEqualSlices(u8, &y, &open[1]);
    try expectSameRecord(&db, &file, x_k, x);
    try expectSameRecord(&db, &file, position.k, y);

    // A held member refuses other writes: only prepares and resolutions
    // until both are resolved.
    try src_fx.resolve(&a, x, true);
    _ = try fx.cut(&db);
    try src_fx.prepare(&a, .main, z, 602);
    _ = try fx.cut(&db);
    try src_fx.resolve(&b, y, false);
    _ = try fx.cut(&db);

    var outcomes: [2]format.Outcome = .{ .unknown, .unknown };
    const last = (try db.historyPosition()).k;
    var k = position.k + 1;
    while (k <= last) : (k += 1) {
        const bytes = try db.readEnvelope(testing.allocator, position.history_id, k);
        defer testing.allocator.free(bytes);
        const view = try format.decode(bytes);
        var it = view.records();
        while (it.next()) |record| switch (record) {
            .prepared => |p| {
                for (open[0..n]) |o| try testing.expect(!std.mem.eql(u8, &o, &p.xid));
                open[n] = p.xid;
                n += 1;
            },
            .resolved => |r| {
                const at = for (open[0..n], 0..) |o, i| {
                    if (std.mem.eql(u8, &o, &r.xid)) break i;
                } else return error.ResolvedNotOpen;
                open[at] = open[n - 1];
                n -= 1;
                if (std.mem.eql(u8, &r.xid, &x)) outcomes[0] = r.outcome;
                if (std.mem.eql(u8, &r.xid, &y)) outcomes[1] = r.outcome;
            },
        };
    }
    const stored = db.cwal_conn.?.repl.?.state.openSet();
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expectEqual(stored.len, n);
    try testing.expectEqualSlices(u8, &z, &open[0]);
    try testing.expectEqualSlices(u8, &z, &stored[0]);
    try testing.expectEqual(format.Outcome.committed, outcomes[0]);
    try testing.expectEqual(format.Outcome.aborted, outcomes[1]);

    // Every prepare resolved: an empty `prepared` file, and a standby.
    try src_fx.resolve(&a, z, true);
    try fx.write(&db, 1);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const again = try testingDbPath(&buffer, tmp.sub_path[0..], "bootstrap-again");
    _ = try db.exportBootstrap(again, null);
    var empty = try Prepared.read(again);
    defer empty.deinit();
    try testing.expectEqual(@as(u32, 0), empty.view.count);
    try replication.Standby.create(set.standby, again);
    var standby = try replication.Standby.open(testing.allocator, set.standby);
    defer standby.close();
    try fx.write(&db, 2);
    _ = try fx.cut(&db);
    try fx.follow(&db, &standby);
    try fx.expectSame(&db, set.standby, 3);
}

test "export: the bootstrap's open set followed through the later envelopes is the source's; with none open, a standby follows the source" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkFollowRecords();
}

// -- Import checks ----------------------------------------------------------

/// `Standby.create` refuses a bootstrap without `prepared`
/// (`bootprep-absent-ok` accepts it), with a damaged one and with one of
/// another cut; a bootstrap with an empty one is accepted, and one with
/// open prepares is imported with them (`bootprep-open-dropped` drops
/// them).
pub fn checkImport() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try fx.open(set.main);
    defer db.deinit();
    var other = try fx.open(set.main);
    defer other.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;

    const position = try db.exportBootstrap(set.bootstrap, null);
    const prepared_path = try pathIn(&path_buffer, set.bootstrap, sidecar_module.bootstrap_prepared_name);
    const good = try readFile(prepared_path);
    defer testing.allocator.free(good);

    // Missing.
    try os.unlink(prepared_path.ptr);
    try testing.expectError(error.ReplicationNeedsBootstrap, replication.Standby.create(try testingDbPath(&buffer, tmp.sub_path[0..], "s-missing.zova"), set.bootstrap));
    // Damaged.
    const damaged = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(damaged);
    damaged[damaged.len - 1] ^= 1;
    try writeFile(prepared_path, damaged);
    try testing.expectError(error.ReplicationNeedsBootstrap, replication.Standby.create(try testingDbPath(&buffer, tmp.sub_path[0..], "s-damaged.zova"), set.bootstrap));
    // Another cut's.
    var other_cut: [format.bootstrapPreparedLen(&.{})]u8 = undefined;
    format.encodeBootstrapPrepared(position.history_id, position.k + 1, &.{}, &other_cut);
    try writeFile(prepared_path, &other_cut);
    try testing.expectError(error.ReplicationNeedsBootstrap, replication.Standby.create(try testingDbPath(&buffer, tmp.sub_path[0..], "s-other.zova"), set.bootstrap));
    // The export's own.
    try writeFile(prepared_path, good);
    try replication.Standby.create(try testingDbPath(&buffer, tmp.sub_path[0..], "s-good.zova"), set.bootstrap);

    // Open prepares at the cut.
    const xid = xidOf(20);
    try src_fx.prepare(&other, .main, xid, 700);
    var open_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const with_open = try testingDbPath(&open_buffer, tmp.sub_path[0..], "bootstrap-open");
    _ = try db.exportBootstrap(with_open, null);
    const s_open = try testingDbPath(&buffer, tmp.sub_path[0..], "s-open.zova");
    try replication.Standby.create(s_open, with_open);
    try expectStandbyOpen(s_open, &.{xid});
    try src_fx.resolve(&other, xid, true);
}

test "standby create: refuses a bootstrap without its prepared file, with a damaged one or another cut's, and imports open prepares" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkImport();
}

// A file that cannot be read does not show that the standby needs another
// bootstrap.
test "#890 standby create: a bootstrap file that cannot be read is a read error, not ReplicationNeedsBootstrap" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Windows has no such permission.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try fx.open(set.main);
    defer db.deinit();
    var other = try fx.open(set.main);
    defer other.deinit();
    const xid = xidOf(21);
    try src_fx.prepare(&other, .vec, xid, 701);
    _ = try db.exportBootstrap(set.bootstrap, null);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var store_buffer: [16]u8 = undefined;
    const store = try std.fmt.bufPrint(&store_buffer, "{d}.zova", .{(try db.storeView(.vector, "vec")).slot});
    for ([_][]const u8{ sidecar_module.bootstrap_position_name, store }) |name| {
        const path = try pathIn(&buffer, set.bootstrap, name);
        try testing.expectEqual(@as(c_int, 0), std.c.chmod(path.ptr, 0));
        try testing.expectError(error.SqliteError, replication.Standby.create(set.standby, set.bootstrap));
        try testing.expectEqual(@as(c_int, 0), std.c.chmod(path.ptr, 0o644));
    }
    try replication.Standby.create(set.standby, set.bootstrap);
    try expectStandbyOpen(set.standby, &.{xid});
    try src_fx.resolve(&other, xid, true);
}

/// Reading a damaged file again does not help: the standby needs another
/// bootstrap. The file's first page is damaged behind its header, or all its
/// other pages are (`damaged-store-unread` reports a read error).
pub fn checkDamagedStore() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try fx.open(set.main);
    defer db.deinit();
    var other = try fx.open(set.main);
    defer other.deinit();
    const xid = xidOf(22);
    try src_fx.prepare(&other, .vec, xid, 702);
    _ = try db.exportBootstrap(set.bootstrap, null);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var store_buffer: [16]u8 = undefined;
    const store = try std.fmt.bufPrint(&store_buffer, "{d}.zova", .{(try db.storeView(.vector, "vec")).slot});
    const path = try pathIn(&buffer, set.bootstrap, store);
    const whole = try readFile(path);
    defer testing.allocator.free(whole);
    const broken = try testing.allocator.dupe(u8, whole);
    defer testing.allocator.free(broken);
    const header_len = 100;
    for ([_][2]usize{ .{ header_len, page_size }, .{ page_size, whole.len } }) |range| {
        @memcpy(broken, whole);
        @memset(broken[range[0]..range[1]], 0xee);
        try writeFile(path, broken);
        try testing.expectError(error.ReplicationNeedsBootstrap, replication.Standby.create(set.standby, set.bootstrap));
    }
    try writeFile(path, whole);
    try replication.Standby.create(set.standby, set.bootstrap);
    try expectStandbyOpen(set.standby, &.{xid});
    try src_fx.resolve(&other, xid, true);
}

test "#890 standby create: a damaged bootstrap file gives ReplicationNeedsBootstrap" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkDamagedStore();
}

/// Creates a standby from a bootstrap with a member file, main's or a store's,
/// that cannot be opened, and then without it. The bootstrap is still good.
pub fn checkUnopenedMember() !void {
    // Windows has no such permission.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try fx.open(set.main);
    defer db.deinit();
    _ = try db.exportBootstrap(set.bootstrap, null);
    var store_buffer: [16]u8 = undefined;
    const store = try std.fmt.bufPrint(&store_buffer, "{d}.zova", .{(try db.storeView(.vector, "vec")).slot});
    var n: usize = 0;
    for ([_][]const u8{ "0.zova", store }) |name| {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try pathIn(&buffer, set.bootstrap, name);
        var away_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const away = try std.fmt.bufPrintSentinel(&away_buffer, "{s}-away", .{path}, 0);
        for ([_]bool{ true, false }) |there| {
            // A create that failed leaves its files.
            var name_buffer: [32]u8 = undefined;
            var standby_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const standby = try testingDbPath(&standby_buffer, tmp.sub_path[0..], try std.fmt.bufPrint(&name_buffer, "unopened-{d}.zova", .{n}));
            n += 1;
            if (there) try testing.expectEqual(@as(c_int, 0), std.c.chmod(path.ptr, 0)) else try os.rename(path.ptr, away.ptr);
            const created = replication.Standby.create(standby, set.bootstrap);
            if (there) try testing.expectEqual(@as(c_int, 0), std.c.chmod(path.ptr, 0o644)) else try os.rename(away.ptr, path.ptr);
            try testing.expectError(if (there) error.SqliteError else error.ReplicationNeedsBootstrap, created);
        }
    }
    try replication.Standby.create(set.standby, set.bootstrap);
    try expectStandbyOpen(set.standby, &.{});
}

test "#913 standby create: a bootstrap's member file that cannot be opened is an error, not ReplicationNeedsBootstrap" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkUnopenedMember();
}

// -- Kills ------------------------------------------------------------------

/// The points of an export a process is killed at: before `prepared` is
/// synced, after it, and before and after `position`.
pub const export_kill_points = [_][]const u8{ "export-member", "export-prepared", "export-copied", "export-position" };

/// A fresh handle: the parent's stays as it is.
fn exportKilled(main: [:0]const u8, bootstrap: [:0]const u8, at: []const u8) !void {
    var db = try fx.open(main);
    exit_at = at;
    cwal.test_delay.point_hook = exitAt;
    _ = try db.exportBootstrap(bootstrap, null);
    return error.PointNotReached;
}

/// An export killed at `at`, with a prepare open: before `position` the
/// bootstrap is refused; at `export-position` (written) it is complete,
/// and a standby imports its open prepare (#416). Needs CWAL's test hooks:
/// src/replication_crash_tests.zig runs it.
pub fn checkExportKill(at: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var other = try fx.open(set.main);
    defer other.deinit();
    const xid = xidOf(30);
    try src_fx.prepare(&other, .main, xid, 800);
    var child = try cwal_child.spawn(exportKilled, .{ set.main, set.bootstrap, at }, .{});
    try child.finish();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const complete = std.mem.eql(u8, at, "export-position");
    try testing.expectEqual(complete, exists(try pathIn(&buffer, set.bootstrap, sidecar_module.bootstrap_position_name)));
    if (complete) {
        var file = try Prepared.read(set.bootstrap);
        defer file.deinit();
        try testing.expectEqual(@as(u32, 1), file.view.count);
        try replication.Standby.create(set.standby, set.bootstrap);
        try expectStandbyOpen(set.standby, &.{xid});
    } else try testing.expectError(error.ReplicationNeedsBootstrap, replication.Standby.create(set.standby, set.bootstrap));
    try src_fx.resolve(&other, xid, true);
}

// -- Format -----------------------------------------------------------------

const page_size = 4096;
var page_image: [page_size]u8 = @splat(0x5c);
var synthetic_pages: [1]format.Page = undefined;
var synthetic_members: [1]format.PreparedMember = undefined;

fn syntheticRecord(n: u8) format.Record {
    synthetic_pages[0] = .{ .pgno = 2, .image = &page_image };
    synthetic_members[0] = .{ .slot = 0, .page_size = page_size, .ntrunc = 2, .store = @splat(1), .base = .{ .pages = 2, .trunk = 0, .free = 0, .cookie = 1, .hash = @splat(2) }, .pages = &synthetic_pages };
    return .{ .prepared = .{ .xid = xidOf(n), .number = 7, .wmask = 1, .rmask = 0, .members = &synthetic_members } };
}

const history: format.HistoryId = @splat(0x42);
const cut_k: u64 = 5;

fn pageSizes() [format.max_slot + 1]u32 {
    var sizes: [format.max_slot + 1]u32 = @splat(0);
    sizes[0] = page_size;
    return sizes;
}

fn reseal(bytes: []u8) void {
    const end = bytes.len - format.crc_len;
    std.mem.writeInt(u32, bytes[end..][0..4], std.hash.crc.@"CRC-32/ISCSI".hash(bytes[0..end]), .little);
}

/// A `prepared` file with `records`, `count` in its header and `extra`
/// zero bytes after them, sealed.
fn build(records: []const format.Record, count: u32, extra: usize) ![]u8 {
    const len = format.bootstrap_prepared_header_len + format.recordsLen(records) + extra + format.crc_len;
    const bytes = try testing.allocator.alloc(u8, len);
    @memset(bytes, 0);
    @memcpy(bytes[0..8], format.bootstrap_prepared_magic);
    std.mem.writeInt(u32, bytes[8..12], format.bootstrap_prepared_version, .little);
    std.mem.writeInt(u64, bytes[16..24], len, .little);
    @memcpy(bytes[24..40], &history);
    std.mem.writeInt(u64, bytes[40..48], cut_k, .little);
    std.mem.writeInt(u32, bytes[48..52], count, .little);
    _ = format.encodeRecords(records, bytes[format.bootstrap_prepared_header_len .. len - format.crc_len - extra]);
    reseal(bytes);
    return bytes;
}

fn valid() ![]u8 {
    const records = [_]format.Record{ syntheticRecord(1), syntheticRecord(2) };
    return build(&records, 2, 0);
}

fn badMagic() ![]u8 {
    const bytes = try valid();
    bytes[0] ^= 1;
    reseal(bytes);
    return bytes;
}

fn badVersion() ![]u8 {
    const bytes = try valid();
    std.mem.writeInt(u32, bytes[8..12], format.bootstrap_prepared_version + 1, .little);
    reseal(bytes);
    return bytes;
}

fn badLength() ![]u8 {
    const bytes = try valid();
    std.mem.writeInt(u64, bytes[16..24], bytes.len + 1, .little);
    reseal(bytes);
    return bytes;
}

fn badCrc() ![]u8 {
    const bytes = try valid();
    bytes[bytes.len - 1] ^= 1;
    return bytes;
}

fn badReserved() ![]u8 {
    const bytes = try valid();
    bytes[60] = 1;
    reseal(bytes);
    return bytes;
}

fn badIdentity() ![]u8 {
    const bytes = try valid();
    std.mem.writeInt(u64, bytes[40..48], cut_k + 1, .little);
    reseal(bytes);
    return bytes;
}

fn badCount() ![]u8 {
    var records: [format.max_bootstrap_prepared + 1]format.Record = undefined;
    for (&records, 0..) |*r, i| r.* = syntheticRecord(@intCast(i + 1));
    return build(&records, records.len, 0);
}

/// A `prepared` body under the `resolved` kind: only the kind check
/// refuses it.
fn badKind() ![]u8 {
    const bytes = try valid();
    std.mem.writeInt(u32, bytes[format.bootstrap_prepared_header_len..][0..4], @backingInt(format.RecordKind.resolved), .little);
    reseal(bytes);
    return bytes;
}

fn badOrder() ![]u8 {
    const records = [_]format.Record{ syntheticRecord(2), syntheticRecord(1) };
    return build(&records, 2, 0);
}

fn badTrailing() ![]u8 {
    const records = [_]format.Record{syntheticRecord(1)};
    return build(&records, 1, 4);
}

/// A `prepared` file that one check refuses, and the mutation that turns
/// that check off.
pub const MutationCase = struct { mutation: []const u8, build: *const fn () anyerror![]u8 };

pub const mutation_cases = [_]MutationCase{
    .{ .mutation = "bootprep-magic", .build = badMagic },
    .{ .mutation = "bootprep-version", .build = badVersion },
    .{ .mutation = "bootprep-length", .build = badLength },
    .{ .mutation = "bootprep-crc", .build = badCrc },
    .{ .mutation = "bootprep-reserved", .build = badReserved },
    .{ .mutation = "bootprep-identity", .build = badIdentity },
    .{ .mutation = "bootprep-count-max", .build = badCount },
    .{ .mutation = "bootprep-kind", .build = badKind },
    .{ .mutation = "bootprep-xid-order", .build = badOrder },
    .{ .mutation = "bootprep-trailing", .build = badTrailing },
};

/// Decode a `prepared` file of cut `cut_k` of `history`, slot 0 only.
pub fn decode(bytes: []const u8) format.Error!format.BootstrapPreparedView {
    const sizes = pageSizes();
    return format.decodeBootstrapPrepared(bytes, history, cut_k, 1, &sizes);
}

test "prepared file: encodes and decodes its records; each check refuses its defect" {
    const records = [_]format.Record{ syntheticRecord(1), syntheticRecord(2) };
    const bytes = try testing.allocator.alloc(u8, format.bootstrapPreparedLen(&records));
    defer testing.allocator.free(bytes);
    format.encodeBootstrapPrepared(history, cut_k, &records, bytes);
    const view = try decode(bytes);
    try testing.expectEqual(@as(u32, 2), view.count);
    var it = view.records();
    var n: u8 = 0;
    while (it.next()) |record| : (n += 1) {
        try testing.expectEqualSlices(u8, &xidOf(n + 1), &record.prepared.xid);
        try testing.expectEqual(@as(u64, 7), record.prepared.number);
    }
    try testing.expectEqual(@as(u8, 2), n);
    const built = try valid();
    defer testing.allocator.free(built);
    try testing.expectEqualSlices(u8, bytes, built);

    var empty: [format.bootstrapPreparedLen(&.{})]u8 = undefined;
    format.encodeBootstrapPrepared(history, cut_k, &.{}, &empty);
    try testing.expectEqual(@as(u32, 0), (try decode(&empty)).count);

    for (mutation_cases) |case| {
        const bad = try case.build();
        defer testing.allocator.free(bad);
        if (decode(bad)) |_| {
            std.debug.print("{s}: accepted\n", .{case.mutation});
            return error.DefectAccepted;
        } else |_| {}
    }
    const other_version = try badVersion();
    defer testing.allocator.free(other_version);
    try testing.expectError(error.UnsupportedZovaVersion, decode(other_version));
}
