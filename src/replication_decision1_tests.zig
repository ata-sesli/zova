//! #416 decision 1: the base identity (#405) hashes page 1 with its change
//! counter (bytes 24-27) and version-valid-for (92-95), which a standby's
//! apply rewrites (docs/replication-format.md). A prepare whose images
//! include page 1 is then refused on the promoted standby.
//!
//! Promotion does not convert records yet (#416), so the test makes the
//! promoted node's sidecar by hand: the source's, with main's installation
//! identity replaced. It writes only main, whose store identity is the
//! same on every node.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const replication = @import("replication.zig");
const fx = @import("replication_export_tests.zig");
const Footprint = @import("sqlite.zig").Footprint;
const c = @import("sqlite_c");

const Database = zova.Database;
const gpa = testing.allocator;
const page_size = 4096;

extern fn zova_page_read(db: ?*c.sqlite3, schema: [*:0]const u8, pgno: c_uint, out: ?*anyopaque, out_len: c_int) c_int;

fn grow(db: *Database, tag: u32) !void {
    var sql: [192]u8 = undefined;
    try db.exec(try std.fmt.bufPrintSentinel(&sql, "with recursive s(v) as (select 1 union all select v + 1 from s where v < 40) insert into t select {d}, randomblob(600) from s", .{tag}, 0));
}

fn rows(db: *Database, tag: u32) !i64 {
    var sql: [96]u8 = undefined;
    var stmt = try db.sqlite_db.prepare(try std.fmt.bufPrintSentinel(&sql, "select count(*) from t where x = {d}", .{tag}, 0));
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

/// Main's pages `pgnos` as a new reader sees them.
fn readPages(path: [:0]const u8, pgnos: []const u32) ![]u8 {
    var reader = try Database.openWithOptions(path, .{ .read_only = true });
    defer reader.deinit();
    const out = try gpa.alloc(u8, pgnos.len * page_size);
    errdefer gpa.free(out);
    const raw = reader.cwal_conn.?.db;
    try reader.begin();
    defer reader.rollback() catch {};
    _ = try rows(&reader, 0);
    for (pgnos, 0..) |p, i| try testing.expectEqual(c.SQLITE_OK, zova_page_read(raw, "main", p, out[i * page_size ..].ptr, page_size));
    return out;
}

const Result = struct { counter_differs: bool, err: ?anyerror, rows: i64 };

/// `commits` commits to main's page 1 in one cut, then a prepare that grows
/// main, then the promotion and the prepare's commit on the promoted node.
fn run(commits: u32) !Result {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    const xid: [16]u8 = @splat(0xd1);
    var pgnos: std.ArrayList(u32) = .empty;
    defer pgnos.deinit(gpa);
    var want_hash: [16]u8 = undefined;
    var base: []u8 = undefined;
    const bytes = blk: {
        var db = try fx.open(set.main);
        defer db.deinit();
        try grow(&db, 1);
        _ = try db.exportBootstrap(set.bootstrap, null);
        try replication.Standby.create(set.standby, set.bootstrap);
        var standby = try replication.Standby.open(gpa, set.standby);
        errdefer standby.close();
        for (0..commits) |i| try grow(&db, 2 + @as(u32, @intCast(i)));
        _ = try fx.cut(&db);
        try fx.follow(&db, &standby);

        try db.sqlite_db.beginDeclared(Footprint.member(0));
        try grow(&db, 99);
        try cwal_set.prepare(db.cwal_conn.?, xid);
        _ = try fx.cut(&db);
        try fx.follow(&db, &standby);
        _ = try standby.promote();

        var sc = cwal.Conn.readSidecar(set.main, &xid).?;
        defer sc.deinit();
        try testing.expectEqual(@as(usize, 1), sc.nmembers);
        const m = &sc.members[0];
        try testing.expectEqual(@as(u32, page_size), m.page_size);
        var off = m.offset;
        for (0..m.npages) |_| {
            const p = std.mem.readInt(u32, sc.bytes[off..][0..4], .little);
            if (p <= m.base.pages) try pgnos.append(gpa, p);
            off += 4 + page_size;
        }
        want_hash = m.base.hash;
        base = try readPages(set.main, pgnos.items);
        break :blk try gpa.dupe(u8, sc.bytes);
    };
    defer gpa.free(bytes);
    defer gpa.free(base);
    // The images replace page 1.
    try testing.expectEqual(@as(u32, 1), pgnos.items[0]);

    const copy = try readPages(set.standby, pgnos.items);
    defer gpa.free(copy);
    std.debug.print("\n{d} commit(s) in the cut; hashed base pages {any}\n", .{ commits, pgnos.items });
    var differs = false;
    for (base, copy, 0..) |s, p, i| {
        if (s == p) continue;
        const off = i % page_size;
        std.debug.print("  page {d} byte {d}: source {x:0>2}, promoted {x:0>2}\n", .{ pgnos.items[i / page_size], off, s, p });
        // Nothing but page 1's counter fields may differ.
        try testing.expect(i < page_size and ((off >= 24 and off < 28) or (off >= 92 and off < 100)));
        differs = true;
    }
    // The recorded hash is the source's pages; with the two fields zeroed
    // the two nodes hash the same.
    var hashes: [2][16]u8 = undefined;
    var masked: [2][16]u8 = undefined;
    for ([_][]u8{ base, copy }, 0..) |pages, n| {
        for ([_]*[16]u8{ &hashes[n], &masked[n] }, 0..) |out, mask| {
            if (mask == 1) {
                @memset(pages[24..28], 0);
                @memset(pages[92..100], 0);
            }
            var h: cwal.Conn.BaseHasher = .{};
            for (0..pgnos.items.len) |i| h.page(pages[i * page_size ..][0..page_size]);
            h.final(pgnos.items, out);
        }
    }
    std.debug.print("  base hash: recorded {x}, source {x}, promoted {x}\n  with the fields zeroed: source {x}, promoted {x}\n", .{ &want_hash, &hashes[0], &hashes[1], &masked[0], &masked[1] });
    try testing.expectEqualSlices(u8, &want_hash, &hashes[0]);
    try testing.expectEqualSlices(u8, &masked[0], &masked[1]);

    // The promoted node's sidecar.
    const id = cwal.fileId(set.standby).?;
    std.mem.writeInt(u64, bytes[56..64], id.dev, .little);
    std.mem.writeInt(u64, bytes[64..72], id.ino, .little);
    std.mem.writeInt(u64, bytes[72..80], id.btime, .little);
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISCSI".hash(bytes[0 .. bytes.len - 4]), .little);
    var buf: [1100]u8 = undefined;
    const io = testing.io;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, try cwal.Conn.sidecarDir(&buf, set.standby));
    try cwd.writeFile(io, .{ .sub_path = try cwal.Conn.sidecarPath(&buf, set.standby, &xid, false), .data = bytes });

    var db = try fx.open(set.standby);
    defer db.deinit();
    var result: Result = .{ .counter_differs = differs, .err = null, .rows = 0 };
    _ = db.resolvePrepared(xid, .commit) catch |err| {
        result.err = err;
    };
    if (result.err != null) {
        // Nothing applied; the transaction stays prepared.
        try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xid));
        try testing.expectEqual(@as(u64, 1), db.cwal_conn.?.stats.base_mismatches);
    }
    result.rows = try rows(&db, 99);
    std.debug.print("  commit on the promoted node: {?}, {d} of its 40 rows\n", .{ result.err, result.rows });
    return result;
}

test "decision 1: the hand-made conversion commits while page 1 is the same" {
    if (!cwal_set.available) return error.SkipZigTest;
    const r = try run(0);
    try testing.expect(!r.counter_differs);
    try testing.expectEqual(@as(?anyerror, null), r.err);
    try testing.expectEqual(@as(i64, 40), r.rows);
}

test "decision 1: after one commit past the bootstrap the promoted node commits too" {
    if (!cwal_set.available) return error.SkipZigTest;
    const r = try run(1);
    try testing.expect(r.counter_differs);
    try testing.expectEqual(@as(?anyerror, null), r.err);
    try testing.expectEqual(@as(i64, 40), r.rows);
}
