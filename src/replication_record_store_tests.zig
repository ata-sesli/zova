//! A standby's record store (#416): the transactions prepared on the
//! source at the standby's applied cut, each with its images in
//! `<main>-standby/prepared/<xid>`, named by the apply record. The apply
//! record alone says what is open: a file it does not name is deleted at
//! open, and a named one that is missing or damaged needs a bootstrap. A
//! record that does not continue the open set is never acknowledged; one of
//! another store than the standby has is never applied.
//!
//! Prepares go through the internal API: the public one refuses a
//! replication-enabled set until R5 (#418). The kills, power losses and
//! failed writes of the same stream are in src/replication_crash_tests.zig.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const format = @import("replication_format.zig");
const replication = @import("replication.zig");
const sidecar_module = if (cwal_set.available) @import("replication_sidecar.zig") else struct {};
const standby_module = if (cwal_set.available) @import("replication_standby.zig") else struct {};
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const Footprint = @import("sqlite.zig").Footprint;
const fx = @import("replication_export_tests.zig");
const src_fx = @import("replication_prepare_source_tests.zig");
const standby_fx = @import("replication_standby_tests.zig");

const Database = zova.Database;
const Xid = format.Xid;
const a = testing.allocator;
const io = testing.io;

/// Ids whose order is not the order they are prepared in.
fn xidOf(n: u8) Xid {
    var x: Xid = @splat(0x77);
    x[0] = n *% 0x9d;
    x[15] = n;
    return x;
}

/// A source's envelopes after a bootstrap with a prepare open, and what a
/// standby has at each cut. No handle of the source stays open, so a test
/// can fork.
pub const Stream = struct {
    pub const Open = struct { xid: Xid, k: u64, record: []const u8 };
    const Image = struct { slot: u8, incarnation: u64, bytes: []u8 };
    pub const Cut = struct { open: std.ArrayList(Open) = .empty, images: std.ArrayList(Image) = .empty };

    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    set: fx.Set,
    buffers: [2][std.fs.max_path_bytes]u8,
    bootstrap_k: u64,
    /// Envelopes `bootstrap_k + 1` on.
    envelopes: std.ArrayList([]u8),
    /// `cuts[i]`: at `bootstrap_k + i`.
    cuts: std.ArrayList(Cut),
    /// The source of `initBind`.
    bound: ?standby_fx.ZovaStandby = null,

    pub fn init(self: *Stream) !void {
        self.* = .{ .arena = .init(a), .tmp = testing.tmpDir(.{}), .set = .{}, .buffers = undefined, .bootstrap_k = 0, .envelopes = .empty, .cuts = .empty };
        errdefer self.deinit();
        const keep = self.arena.allocator();
        try self.set.create(self.tmp.sub_path[0..]);
        {
            var db = try fx.open(self.set.main);
            defer db.deinit();
            var other = try fx.open(self.set.main);
            defer other.deinit();
            try fx.write(&db, 0);
            try src_fx.prepare(&other, .vec, xidOf(1), 100);
            const position = try db.exportBootstrap(self.set.bootstrap, null);
            self.bootstrap_k = position.k;
            // A second prepare beside the imported one.
            try src_fx.prepare(&other, .main, xidOf(2), 101);
            _ = try fx.cut(&db);
            try src_fx.resolve(&other, xidOf(1), true);
            _ = try fx.cut(&db);
            try src_fx.prepare(&other, .vec, xidOf(3), 102);
            _ = try fx.cut(&db);
            try src_fx.resolve(&other, xidOf(2), false);
            _ = try fx.cut(&db);
            // A cut without records, under an open prepare.
            try db.exec("insert into t values (7, 'free')");
            _ = try fx.cut(&db);
            // One record closes, the other opens.
            try src_fx.resolve(&other, xidOf(3), true);
            try src_fx.prepare(&other, .main, xidOf(4), 103);
            _ = try fx.cut(&db);
            try src_fx.resolve(&other, xidOf(4), true);
            _ = try fx.cut(&db);

            const last = (try db.historyPosition()).k;
            var k = position.k + 1;
            while (k <= last) : (k += 1) try self.envelopes.append(keep, try db.readEnvelope(keep, position.history_id, k));
        }
        try self.follow();
        // What the stream must cover: an imported prepare, two open at
        // once, and one closed and another opened in one envelope.
        var most_open: usize = 0;
        for (self.cuts.items) |cut| most_open = @max(most_open, cut.open.items.len);
        try testing.expect(self.cuts.items[0].open.items.len == 1 and most_open == 2);
        const both = try format.decode(self.envelopes.items[5]);
        try testing.expectEqual(@as(u32, 2), both.record_count);
    }

    /// A source whose first envelope binds store `two` with a prepare on it
    /// open, and whose second resolves it. A replicating set binds no store
    /// yet (#361), so the images are cut from closed files and the records
    /// are written here.
    pub fn initBind(self: *Stream) !void {
        self.* = .{ .arena = .init(a), .tmp = testing.tmpDir(.{}), .set = .{}, .buffers = undefined, .bootstrap_k = 0, .envelopes = .empty, .cuts = .empty };
        errdefer self.deinit();
        const keep = self.arena.allocator();
        // A plain `undefined` would leave the optional's own flag undefined.
        self.bound = @as(standby_fx.ZovaStandby, undefined);
        standby_fx.ZovaStandby.init(&self.bound.?, false) catch |err| {
            self.bound = null;
            return err;
        };
        const bound = &self.bound.?;
        self.set.bootstrap = try std.fmt.allocPrintSentinel(keep, "{s}/bootstrap", .{bound.dir}, 0);
        self.bootstrap_k = (try sidecar_module.readRecord(bound.main)).k;

        try bound.source.bind("two");
        const bind = try bound.source.cut();
        defer a.free(bind);
        const entry = blk: {
            var entries = (try format.decode(bind)).entries();
            while (entries.next()) |e| if (e.kind == .bootstrap) break :blk e;
            return error.NoBootstrapEntry;
        };
        var id: [32]u8 = undefined;
        {
            const path = try std.fmt.allocPrintSentinel(keep, "{s}/two.zova", .{bound.dir}, 0);
            var db = try @import("sqlite.zig").Database.open(path);
            defer db.deinit();
            var stmt = try db.prepare("select value from _zova_meta where key = 'store_id'");
            defer stmt.deinit();
            try testing.expect(try stmt.step() == .row);
            _ = try std.fmt.hexToBytes(&id, stmt.columnText(0));
        }
        const page: [4096]u8 = @splat(0x3c);
        const pages = [_]format.Page{.{ .pgno = 2, .image = &page }};
        const members = [_]format.PreparedMember{.{ .slot = entry.slot, .page_size = 4096, .ntrunc = entry.db_pages, .store = cwal.storeIdentity(&id, entry.incarnation), .base = .{ .pages = entry.db_pages, .trunk = 0, .free = 0, .cookie = 1, .hash = @splat(2) }, .pages = &pages }};
        try self.envelopes.append(keep, try withRecord(keep, bind, .{ .prepared = .{ .xid = xidOf(5), .number = 1, .wmask = @as(u32, 1) << @intCast(entry.slot), .rmask = 0, .members = &members } }));
        {
            var db = try Database.open(bound.source.main);
            defer db.deinit();
            try db.exec("create table t(x)");
        }
        const change = try bound.source.cut();
        defer a.free(change);
        try self.envelopes.append(keep, try withRecord(keep, change, .{ .resolved = .{ .xid = xidOf(5), .outcome = .aborted } }));
        try self.follow();
        try testing.expectEqual(@as(usize, 1), self.cuts.items[1].open.items.len);
    }

    pub fn deinit(self: *Stream) void {
        if (self.bound) |*bound| bound.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// The open set at each cut, from the records alone, and the images of
    /// a standby that applies one envelope per open.
    fn follow(self: *Stream) !void {
        const keep = self.arena.allocator();
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const prepared = try standby_fx.readFile(keep, try std.fmt.bufPrintSentinel(&path_buffer, "{s}/" ++ sidecar_module.bootstrap_prepared_name, .{self.set.bootstrap}, 0));
        const reference = try testingDbPath(&self.buffers[1], self.tmp.sub_path[0..], "reference.zova");
        try replication.Standby.create(reference, self.set.bootstrap);
        const record = try sidecar_module.readRecord(reference);
        var slots: u32 = undefined;
        var page_sizes: [format.max_slot + 1]u32 = undefined;
        record.cut.slotsAndPageSizes(&slots, &page_sizes);
        var open: std.ArrayList(Open) = .empty;
        const view = try format.decodeBootstrapPrepared(prepared, record.history_id, record.k, slots, &page_sizes);
        var it = view.records();
        while (it.next()) |r| try open.append(keep, .{ .xid = r.prepared.xid, .k = record.k, .record = r.prepared.bytes });
        try self.addCut(reference, &open);

        for (self.envelopes.items) |bytes| {
            const envelope = try format.decode(bytes);
            it = envelope.records();
            while (it.next()) |r| switch (r) {
                .prepared => |p| try open.append(keep, .{ .xid = p.xid, .k = envelope.k, .record = p.bytes }),
                .resolved => |r2| {
                    const at = for (open.items, 0..) |o, i| {
                        if (std.mem.eql(u8, &o.xid, &r2.xid)) break i;
                    } else return error.ResolvedNotOpen;
                    _ = open.orderedRemove(at);
                },
            };
            var handle = try replication.Standby.open(a, reference);
            {
                defer handle.close();
                try handle.receive(bytes);
                try testing.expectEqual(@as(usize, 1), try handle.apply(0));
            }
            try self.addCut(reference, &open);
        }
        try testing.expectEqual(@as(usize, 0), open.items.len);
    }

    fn addCut(self: *Stream, reference: [:0]const u8, open: *const std.ArrayList(Open)) !void {
        const keep = self.arena.allocator();
        var cut: Cut = .{ .open = try open.clone(keep) };
        std.mem.sort(Open, cut.open.items, {}, struct {
            fn less(_: void, x: Open, y: Open) bool {
                return std.mem.order(u8, &x.xid, &y.xid) == .lt;
            }
        }.less);
        const record = try sidecar_module.readRecord(reference);
        for (record.cut.slice()) |m| {
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const file = try standby_module.memberPath(&buffer, reference, m.slot, m.incarnation);
            try cut.images.append(keep, .{ .slot = m.slot, .incarnation = m.incarnation, .bytes = try standby_fx.readFile(keep, file) });
        }
        try self.cuts.append(keep, cut);
    }

    pub fn create(self: *const Stream, main: [:0]const u8) !void {
        try replication.Standby.create(main, self.set.bootstrap);
    }

    /// A standby at `main` that has applied `n` envelopes.
    pub fn standbyAt(self: *const Stream, main: [:0]const u8, n: usize) !void {
        try self.create(main);
        try self.advance(main, 0, n);
    }

    pub fn advance(self: *const Stream, main: [:0]const u8, from: usize, to: usize) !void {
        var handle = try replication.Standby.open(a, main);
        defer handle.close();
        for (self.envelopes.items[from..to]) |bytes| try handle.receive(bytes);
        _ = try handle.apply(0);
        try testing.expectEqual(self.bootstrap_k + to, handle.positions().applied.k);
    }

    /// The closed standby at `main` is exactly at cut `n`: the apply
    /// record's open set, the files of the record store (those and no
    /// others, each the source's record), and every member's pages.
    pub fn expectAt(self: *const Stream, main: [:0]const u8, n: usize) !void {
        const want = &self.cuts.items[n];
        const record = try sidecar_module.readRecord(main);
        try testing.expectEqual(self.bootstrap_k + n, record.k);
        try testing.expectEqual(want.open.items.len, record.open.slice().len);
        for (want.open.items, record.open.slice()) |w, *xid| {
            try testing.expectEqualSlices(u8, &w.xid, xid);
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const bytes = try standby_fx.readFile(a, try storePath(&buffer, main, xid));
            defer a.free(bytes);
            var slots: u32 = undefined;
            var page_sizes: [format.max_slot + 1]u32 = undefined;
            record.cut.slotsAndPageSizes(&slots, &page_sizes);
            const got = try format.decodePreparedRecordFile(bytes, record.history_id, xid, record.k, slots, &page_sizes);
            try testing.expectEqualSlices(u8, w.record, got.bytes);
            try testing.expectEqual(w.k, std.mem.readInt(u64, bytes[40..48], .little));
        }
        try testing.expectEqual(want.open.items.len, try storeFiles(main));
        try testing.expectEqual(want.images.items.len, record.cut.slice().len);
        for (want.images.items) |want_image| {
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            try standby_fx.expectImage(want_image.bytes, try standby_module.memberPath(&buffer, main, want_image.slot, want_image.incarnation));
        }
    }

    fn pathOf(self: *const Stream, buffer: []u8, name: []const u8) ![:0]const u8 {
        return testingDbPath(buffer, self.tmp.sub_path[0..], name);
    }
};

/// `bytes`, an envelope without records, with `record`.
fn withRecord(allocator: std.mem.Allocator, bytes: []const u8, record: format.Record) ![]u8 {
    const body = bytes.len - format.crc_len;
    const out = try allocator.alloc(u8, bytes.len + format.recordsLen(&.{record}));
    @memcpy(out[0..body], bytes[0..body]);
    _ = format.encodeRecords(&.{record}, out[body .. out.len - format.crc_len]);
    std.mem.writeInt(u64, out[8..16], out.len, .little);
    std.mem.writeInt(u32, out[44..48], 1, .little);
    reseal(out);
    return out;
}

/// Opening the standby asks for a bootstrap. A handle it returns instead,
/// as a mutation lets it, is closed.
fn expectOpenRefused(main: [:0]const u8) !void {
    if (replication.Standby.open(a, main)) |opened| {
        var handle = opened;
        handle.close();
        return error.StandbyOpened;
    } else |err| try testing.expectEqual(error.ReplicationNeedsBootstrap, err);
}

pub fn storePath(buffer: []u8, main: [:0]const u8, xid: *const Xid) ![:0]u8 {
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return sidecar_module.preparedPath(buffer, try sidecar_module.dirPath(&dir_buffer, main), xid);
}

/// How many files the record store has.
fn storeFiles(main: [:0]const u8) !usize {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/" ++ sidecar_module.prepared_name, .{main});
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| return if (err == error.FileNotFound) 0 else err;
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |_| n += 1;
    return n;
}

fn reseal(bytes: []u8) void {
    const end = bytes.len - format.crc_len;
    std.mem.writeInt(u32, bytes[end..][0..4], std.hash.crc.@"CRC-32/ISCSI".hash(bytes[0..end]), .little);
}

/// `bytes` with every `from` replaced by `to`, resealed.
fn replaced(bytes: []const u8, from: []const u8, to: []const u8) ![]u8 {
    const out = try a.dupe(u8, bytes);
    errdefer a.free(out);
    var off: usize = 0;
    var n: usize = 0;
    while (std.mem.indexOfPos(u8, out, off, from)) |at| : (n += 1) {
        @memcpy(out[at..][0..to.len], to);
        off = at + from.len;
    }
    try testing.expect(n > 0);
    reseal(out);
    return out;
}

// -- The stream -------------------------------------------------------------

test "record store: a standby holds exactly the source's open prepares at every cut, with their images" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]*const fn (*Stream) anyerror!void{ Stream.init, Stream.initBind }) |init| try checkStream(init);
}

fn checkStream(init: *const fn (*Stream) anyerror!void) !void {
    var stream: Stream = undefined;
    try init(&stream);
    defer stream.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try stream.pathOf(&buffer, "s.zova");
    try stream.create(main);
    try stream.expectAt(main, 0);
    for (0..stream.envelopes.items.len) |n| {
        try stream.advance(main, n, n + 1);
        try stream.expectAt(main, n + 1);
    }
    // All at once from the bootstrap.
    const again = try stream.pathOf(&buffer, "s2.zova");
    try stream.standbyAt(again, stream.envelopes.items.len);
    try stream.expectAt(again, stream.envelopes.items.len);
}

// -- The apply record is the authority ---------------------------------------

/// A whole record file the apply record does not name establishes nothing:
/// the open deletes it (`prep-sweep-skipped` keeps it).
pub fn checkUnlisted() !void {
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try stream.pathOf(&buffer, "s.zova");
    try stream.create(main);
    // The file the next envelope writes, before that envelope's record.
    var from_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const donor = try stream.pathOf(&from_buffer, "donor.zova");
    try stream.standbyAt(donor, 1);
    var source_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var target_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const bytes = try standby_fx.readFile(a, try storePath(&source_buffer, donor, &xidOf(2)));
    defer a.free(bytes);
    try standby_fx.writeFile(try storePath(&target_buffer, main, &xidOf(2)), bytes);
    {
        var handle = try replication.Standby.open(a, main);
        defer handle.close();
        try testing.expectEqual(@as(usize, 1), handle.applier.applied.open.len);
    }
    try stream.expectAt(main, 0);
    try stream.advance(main, 0, 1);
    try stream.expectAt(main, 1);
}

test "record store: a file the apply record does not name is no vote and is deleted at open" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkUnlisted();
}

const Damage = enum { missing, torn, flipped, other_xid, later_k, two_records };

/// A standby whose named record file has `damage` needs a bootstrap, and
/// keeps its files.
fn checkDamage(damage: Damage) !void {
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try stream.pathOf(&buffer, "s.zova");
    // Two open prepares.
    try stream.standbyAt(main, 1);
    const open = stream.cuts.items[1].open.items;
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try storePath(&path_buffer, main, &open[0].xid);
    const bytes = try standby_fx.readFile(a, path);
    defer a.free(bytes);
    switch (damage) {
        .missing => try testing.expectEqual(@as(c_int, 0), std.c.unlink(path.ptr)),
        .torn => try standby_fx.writeFile(path, bytes[0 .. bytes.len / 2]),
        .flipped => {
            bytes[bytes.len / 2] ^= 1;
            try standby_fx.writeFile(path, bytes);
        },
        .other_xid => {
            var other_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const other = try standby_fx.readFile(a, try storePath(&other_buffer, main, &open[1].xid));
            defer a.free(other);
            try standby_fx.writeFile(path, other);
        },
        .later_k => {
            std.mem.writeInt(u64, bytes[40..48], stream.bootstrap_k + 2, .little);
            reseal(bytes);
            try standby_fx.writeFile(path, bytes);
        },
        .two_records => {
            // Both records in the first one's file.
            const len = format.bootstrap_prepared_header_len + open[0].record.len + open[1].record.len + format.crc_len;
            const both = try a.alloc(u8, len);
            defer a.free(both);
            @memcpy(both[0..format.bootstrap_prepared_header_len], bytes[0..format.bootstrap_prepared_header_len]);
            std.mem.writeInt(u64, both[16..24], len, .little);
            std.mem.writeInt(u32, both[48..52], 2, .little);
            @memcpy(both[format.bootstrap_prepared_header_len..][0..open[0].record.len], open[0].record);
            @memcpy(both[format.bootstrap_prepared_header_len + open[0].record.len ..][0..open[1].record.len], open[1].record);
            reseal(both);
            try standby_fx.writeFile(path, both);
        },
    }
    const files = try storeFiles(main);
    try expectOpenRefused(main);
    // A reader recovers the standby first, so it is refused too.
    try testing.expectError(error.ReplicationNeedsBootstrap, Database.openWithOptions(main, .{ .read_only = true }));
    try testing.expectEqual(files, try storeFiles(main));
    try testing.expectEqual(stream.bootstrap_k + 1, (try sidecar_module.readRecord(main)).k);
}

pub fn checkMissing() !void {
    try checkDamage(.missing);
}
pub fn checkOtherXid() !void {
    try checkDamage(.other_xid);
}
pub fn checkLaterK() !void {
    try checkDamage(.later_k);
}
pub fn checkTwoRecords() !void {
    try checkDamage(.two_records);
}

test "record store: a missing, torn, damaged or wrong record file of an open prepare needs a bootstrap" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Damage)) |damage| checkDamage(damage) catch |err| {
        std.debug.print("damage: {t}\n", .{damage});
        return err;
    };
}

// -- Continuity ----------------------------------------------------------------

const history: format.HistoryId = @splat(0x42);
const page_size = 512;
var image: [page_size]u8 = @splat(0);

const Spec = struct {
    prepared: []const u8 = &.{},
    resolved: []const u8 = &.{},
    /// Of slot 3: kept, gone, or another incarnation (a bootstrap).
    slot3: enum { kept, gone, new } = .kept,
};

/// The open set after an envelope of `spec`; its prepares write slot 3.
fn afterSpec(open: *const sidecar_module.OpenSet, spec: Spec) !sidecar_module.OpenSet {
    var entries: [2]format.Entry = .{
        .{ .slot = 0, .kind = .delta, .page_size = page_size, .db_pages = 4, .incarnation = 1, .generation = 1, .frame = 1, .cumulative = 1, .pages = &.{} },
        .{ .slot = 3, .kind = .delta, .page_size = page_size, .db_pages = 1, .incarnation = 7, .generation = 1, .frame = 1, .cumulative = 1, .pages = &.{} },
    };
    const pages = [_]format.Page{.{ .pgno = 1, .image = &image }};
    if (spec.slot3 == .new) {
        entries[1].kind = .bootstrap;
        entries[1].incarnation = 8;
        entries[1].pages = &pages;
    }
    const members = [_]format.PreparedMember{.{ .slot = 3, .page_size = page_size, .ntrunc = 1, .store = @splat(1), .base = .{ .pages = 1, .trunk = 0, .free = 0, .cookie = 1, .hash = @splat(2) }, .pages = &pages }};
    var records: [16]format.Record = undefined;
    var n: usize = 0;
    for (spec.resolved) |x| {
        records[n] = .{ .resolved = .{ .xid = @splat(x), .outcome = .committed } };
        n += 1;
    }
    for (spec.prepared) |x| {
        records[n] = .{ .prepared = .{ .xid = @splat(x), .number = 1, .wmask = 1 << 3, .rmask = 0, .members = &members } };
        n += 1;
    }
    std.mem.sort(format.Record, records[0..n], {}, struct {
        fn id(r: format.Record) Xid {
            return switch (r) {
                inline else => |v| v.xid,
            };
        }
        fn less(_: void, x: format.Record, y: format.Record) bool {
            return std.mem.order(u8, &id(x), &id(y)) == .lt;
        }
    }.less);
    const envelope: format.Envelope = .{ .history_id = history, .k = 2, .entries = entries[0..if (spec.slot3 == .gone) 1 else 2], .records = records[0..n] };
    const bytes = try a.alloc(u8, format.encodedLen(envelope));
    defer a.free(bytes);
    format.encode(envelope, bytes);
    return open.after(try format.decode(bytes));
}

fn expectOpen(open: *const sidecar_module.OpenSet, want: []const u8) !void {
    try testing.expectEqual(want.len, open.slice().len);
    for (want, open.slice(), open.held[0..open.len]) |w, *xid, held| {
        try testing.expectEqual(@as(Xid, @splat(w)), xid.*);
        try testing.expectEqual(@as(u32, 1 << 3), held);
    }
}

/// A prepare of an open id and a resolution of one that is not open are
/// refused (`prep-open-unchecked` accepts them).
pub fn checkOpenSet() !void {
    const none: sidecar_module.OpenSet = .{};
    const two = try afterSpec(&none, .{ .prepared = &.{ 5, 2 } });
    try expectOpen(&two, &.{ 2, 5 });
    try expectOpen(&(try afterSpec(&two, .{ .prepared = &.{3}, .resolved = &.{5} })), &.{ 2, 3 });
    try expectOpen(&(try afterSpec(&two, .{ .resolved = &.{ 2, 5 } })), &.{});
    try testing.expectError(error.ReplicationFormatCorrupt, afterSpec(&two, .{ .prepared = &.{2} }));
    try testing.expectError(error.ReplicationFormatCorrupt, afterSpec(&two, .{ .resolved = &.{3} }));
}

/// At most `max_open`, the resolutions of the envelope counted first
/// (`prep-open-max` drops the one too many).
pub fn checkOpenSetMax() !void {
    const none: sidecar_module.OpenSet = .{};
    const full = try afterSpec(&none, .{ .prepared = &.{ 1, 2, 3, 4, 5, 6, 7, 8 } });
    try expectOpen(&full, &.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    try expectOpen(&(try afterSpec(&full, .{ .prepared = &.{9}, .resolved = &.{1} })), &.{ 2, 3, 4, 5, 6, 7, 8, 9 });
    try testing.expectError(error.ReplicationFormatCorrupt, afterSpec(&full, .{ .prepared = &.{9} }));
}

/// A member an open prepare holds neither leaves nor is replaced
/// (`prep-held-unchecked` lets it); once it is resolved, it may, in the
/// same cut too.
pub fn checkHeld() !void {
    const none: sidecar_module.OpenSet = .{};
    const one = try afterSpec(&none, .{ .prepared = &.{2} });
    try testing.expectError(error.ReplicationFormatCorrupt, afterSpec(&one, .{ .slot3 = .gone }));
    try testing.expectError(error.ReplicationFormatCorrupt, afterSpec(&one, .{ .slot3 = .new }));
    try expectOpen(&(try afterSpec(&one, .{ .resolved = &.{2}, .slot3 = .gone })), &.{});
    try expectOpen(&(try afterSpec(&one, .{ .resolved = &.{2}, .prepared = &.{3}, .slot3 = .new })), &.{3});
}

test "record store: the open set follows the envelopes' records, and refuses one that does not continue it" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkOpenSet();
    try checkOpenSetMax();
    try checkHeld();
}

test "record store: receive never acknowledges a record that does not continue the received open set" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try stream.pathOf(&buffer, "s.zova");
    try stream.create(main);
    {
        var handle = try replication.Standby.open(a, main);
        defer handle.close();
        // Prepares the imported id again.
        const duplicate = try replaced(stream.envelopes.items[0], &xidOf(2), &xidOf(1));
        defer a.free(duplicate);
        try testing.expectError(error.ReplicationFormatCorrupt, handle.receive(duplicate));
        // Received, not applied: the second envelope continues that set.
        try handle.receive(stream.envelopes.items[0]);
        const unknown = try replaced(stream.envelopes.items[1], &xidOf(1), &xidOf(9));
        defer a.free(unknown);
        try testing.expectError(error.ReplicationFormatCorrupt, handle.receive(unknown));
        try testing.expectEqual(stream.bootstrap_k + 1, handle.positions().received.k);
        try handle.receive(stream.envelopes.items[1]);
        try testing.expectEqual(@as(usize, 2), try handle.apply(0));
    }
    try stream.expectAt(main, 2);
}

// -- Store identity --------------------------------------------------------------

/// A record of another store than the standby has in the slot is refused
/// before anything of it is stored (`prep-store-unchecked` stores it): in
/// a bootstrap, for a store the standby has, and for one the same envelope
/// brings.
pub fn checkStoreIdentity() !void {
    {
        var stream: Stream = undefined;
        try stream.initBind();
        defer stream.deinit();
        try testing.expectEqual(@as(usize, 1), try checkEnvelopeIdentity(&stream));
    }
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    try testing.expectEqual(@as(usize, 1), try checkEnvelopeIdentity(&stream));
    const other: [16]u8 = @splat(0xee);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/" ++ sidecar_module.bootstrap_prepared_name, .{stream.set.bootstrap}, 0);
    const good = try standby_fx.readFile(a, path);
    defer a.free(good);
    const store: *const [16]u8 = good[format.bootstrap_prepared_header_len + format.prepared_header_len + 16 ..][0..16];
    const bad = try replaced(good, store, &other);
    defer a.free(bad);
    try standby_fx.writeFile(path, bad);
    const main = try stream.pathOf(&buffer, "s-boot.zova");
    try testing.expectError(error.ReplicationNeedsBootstrap, stream.create(main));
    // Nothing was created.
    try standby_fx.writeFile(path, good);
    try stream.create(main);
    try stream.expectAt(main, 0);
}

/// Each envelope with a prepare on a store, with another identity. Returns
/// how many there were.
fn checkEnvelopeIdentity(stream: *const Stream) !usize {
    const other: [16]u8 = @splat(0xee);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var count: usize = 0;
    for (stream.envelopes.items, 0..) |bytes, n| {
        const envelope = try format.decode(bytes);
        var it = envelope.records();
        const store: [16]u8 = while (it.next()) |r| {
            if (r != .prepared) continue;
            var members = r.prepared.members();
            const m = members.next().?;
            // Main's identity is zero on every node.
            if (m.slot == 0) {
                try testing.expectEqual(@as([16]u8, @splat(0)), m.store);
                continue;
            }
            break m.store;
        } else continue;
        const bad = try replaced(bytes, &store, &other);
        defer a.free(bad);
        var name_buffer: [32]u8 = undefined;
        const main = try stream.pathOf(&buffer, try std.fmt.bufPrint(&name_buffer, "s{d}.zova", .{n}));
        try stream.standbyAt(main, n);
        {
            var handle = try replication.Standby.open(a, main);
            defer handle.close();
            try handle.receive(bad);
            try testing.expectError(error.ReplicationNeedsBootstrap, handle.apply(0));
        }
        // Redo refuses it as well; the record and its store stay at cut n.
        try expectOpenRefused(main);
        try testing.expectEqual(stream.bootstrap_k + n, (try sidecar_module.readRecord(main)).k);
        try testing.expectEqual(stream.cuts.items[n].open.items.len, try storeFiles(main));
        count += 1;
    }

    return count;
}

test "record store: a prepare of another store than the standby has is refused, in a bootstrap and in an envelope" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkStoreIdentity();
}

// -- The apply record's encoding --------------------------------------------------

/// An apply record slot, or a bootstrap's `position`, with these open ids.
fn slotWith(comptime kind: enum { apply, position }, xids: []const u8, count: u32) [sidecar_module.record_slot_len]u8 {
    var record: sidecar_module.Record = .{ .history_id = history, .k = 1, .cut_generation = 1, .cut = .{} };
    record.cut.members[0] = .{ .slot = 0, .incarnation = 1, .generation = 1, .frame = 1, .cumulative = 1, .page_size = page_size, .db_pages = 4 };
    record.cut.len = 1;
    var out: [sidecar_module.record_slot_len]u8 = undefined;
    switch (kind) {
        .apply => sidecar_module.encodeRecordSlot(&record, 1, &out),
        .position => sidecar_module.encodeBootstrapPosition(&record, &out),
    }
    std.mem.writeInt(u32, out[60..64], count, .little);
    for (xids, 0..) |x, i| @memset(out[sidecar_module.record_open_offset + i * 16 ..][0..16], x);
    reseal(&out);
    return out;
}

fn expectRefused(bytes: *const [sidecar_module.record_slot_len]u8) !void {
    if (sidecar_module.decodeRecordSlot(bytes)) |_| return error.DefectAccepted else |err| try testing.expectEqual(error.ReplicationNeedsBootstrap, err);
}

/// The ids are nonzero and ascending (`apply-open-order`).
pub fn checkRecordOrder() !void {
    var slot = slotWith(.apply, &.{ 1, 2 }, 2);
    try testing.expectEqual(@as(usize, 2), (try sidecar_module.decodeRecordSlot(&slot)).record.open.slice().len);
    for ([_][]const u8{ &.{ 2, 1 }, &.{ 2, 2 }, &.{0} }) |xids| {
        slot = slotWith(.apply, xids, @intCast(xids.len));
        try expectRefused(&slot);
    }
}

/// At most `max_open` (`apply-open-max`).
pub fn checkRecordMax() !void {
    var slot = slotWith(.apply, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, 8);
    try testing.expectEqual(@as(usize, 8), (try sidecar_module.decodeRecordSlot(&slot)).record.open.slice().len);
    slot = slotWith(.apply, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, 9);
    try expectRefused(&slot);
}

/// Nothing after them (`apply-open-rest`).
pub fn checkRecordRest() !void {
    const slot = slotWith(.apply, &.{ 1, 2 }, 1);
    try expectRefused(&slot);
}

/// A bootstrap's `position` names none: they are in `prepared`
/// (`position-open-ok`).
pub fn checkPositionOpen() !void {
    var slot = slotWith(.position, &.{}, 0);
    _ = try sidecar_module.decodeBootstrapPosition(&slot);
    slot = slotWith(.position, &.{1}, 1);
    try testing.expectError(error.ReplicationNeedsBootstrap, sidecar_module.decodeBootstrapPosition(&slot));
}

test "record store: the apply record's open ids are checked; an apply record from before them has none" {
    if (!cwal_set.available) return error.SkipZigTest;
    const before = slotWith(.apply, &.{}, 0);
    try testing.expectEqual(@as(usize, 0), (try sidecar_module.decodeRecordSlot(&before)).record.open.slice().len);
    try checkRecordOrder();
    try checkRecordMax();
    try checkRecordRest();
    try checkPositionOpen();
}

// -- Create and promote ---------------------------------------------------------------

/// A standby is not created over another set's prepared sidecars
/// (`create-prep-leftover-ok` does).
pub fn checkLeftoverSidecars() !void {
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try stream.pathOf(&buffer, "s.zova");
    var dir_buffer: [1100]u8 = undefined;
    const dir = try cwal.Conn.sidecarDir(&dir_buffer, main);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    try testing.expectError(error.DestinationExists, stream.create(main));
    try std.Io.Dir.cwd().deleteTree(io, dir);
    try stream.create(main);
    try stream.expectAt(main, 0);
}

test "record store: a standby is not created beside another set's prepared sidecars" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkLeftoverSidecars();
}

/// Promotion with an open prepare is refused and the standby goes on
/// (`promote-open-prepares` promotes without its vote); with none open it
/// promotes.
pub fn checkPromote() !void {
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try stream.pathOf(&buffer, "s.zova");
    try stream.create(main);
    {
        var handle = try replication.Standby.open(a, main);
        // Received and not applied yet: promotion applies it first.
        handle.receive(stream.envelopes.items[0]) catch |err| {
            handle.close();
            return err;
        };
        try testing.expectError(error.Misuse, handle.promote());
    }
    try stream.expectAt(main, 1);
    const n = stream.envelopes.items.len;
    try stream.advance(main, 1, n);
    try stream.expectAt(main, n);
    var handle = try replication.Standby.open(a, main);
    _ = try handle.promote();
    var db = try Database.open(main);
    defer db.deinit();
    try testing.expectEqual(@as(usize, 0), try cwal_set.listPrepared(main, &.{}));
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const left = try std.fmt.bufPrint(&path_buffer, "{s}" ++ standby_module.promoted_dir_suffix ++ "/" ++ sidecar_module.prepared_name, .{main});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, left, .{}));
}

test "record store: a standby with an open prepare is not promoted, and goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkPromote();
}
