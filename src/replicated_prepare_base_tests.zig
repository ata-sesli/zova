//! #416 decision 1: the base identity (#405) of a prepare on a promoted
//! standby. An apply leaves page 1's change counter (bytes 24-27) and
//! version-valid-for (92-95) different from the source's
//! (docs/replication-format.md), so a base hash that read them refused
//! every prepare whose images include page 1.
//!
//! The prepare writes only main, whose store identity is the same on every
//! node, so the file promotion makes is the source's with main's
//! installation identity and the checksum replaced.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const replication = @import("replication.zig");
const fx = @import("replication_export_tests.zig");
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
/// `change` runs on the promoted node with its prepare file moved away, as a
/// write outside the hold.
fn run(commits: u32, change: ?[:0]const u8) !Result {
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
        // `promote` closes it, also when it fails.
        var standby_open = true;
        errdefer if (standby_open) standby.close();
        for (0..commits) |i| try grow(&db, 2 + @as(u32, @intCast(i)));
        _ = try fx.cut(&db);
        try fx.follow(&db, &standby);

        try db.beginPreparable(.{ .writes = &.{.main} });
        try grow(&db, 99);
        _ = try db.prepareTransaction(xid);
        _ = try fx.cut(&db);
        try fx.follow(&db, &standby);
        standby_open = false;
        _ = try standby.promote();

        var sc = (try cwal.Conn.readSidecar(set.main, &xid)).?;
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
    var differs = false;
    for (base, copy, 0..) |s, p, i| {
        if (s == p) continue;
        const off = i % page_size;
        // Nothing but page 1's counter fields may differ.
        try testing.expect(i < page_size and ((off >= 24 and off < 28) or (off >= 92 and off < 100)));
        differs = true;
    }
    // Both nodes compute the recorded hash, unless the mutation reads the
    // counter fields.
    var hashes: [2][16]u8 = undefined;
    for ([_][]const u8{ base, copy }, &hashes) |pages, *out| {
        var h: cwal.Conn.BaseHasher = .{};
        for (pgnos.items, 0..) |p, i| h.page(p, pages[i * page_size ..][0..page_size]);
        h.final(pgnos.items, out);
    }
    try testing.expectEqualSlices(u8, &want_hash, &hashes[0]);
    try testing.expectEqual(!differs or !cwal_set.mutated("base-hash-raw-counters"), std.mem.eql(u8, &want_hash, &hashes[1]));

    // The promoted node's file.
    const id = cwal.fileId(set.standby).?;
    std.mem.writeInt(u64, bytes[56..64], id.dev, .little);
    std.mem.writeInt(u64, bytes[64..72], id.ino, .little);
    std.mem.writeInt(u64, bytes[72..80], id.btime, .little);
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISCSI".hash(bytes[0 .. bytes.len - 4]), .little);
    {
        var sc = (try cwal.Conn.readSidecar(set.standby, &xid)).?;
        defer sc.deinit();
        try testing.expectEqualSlices(u8, bytes, sc.bytes);
    }

    if (change) |sql| {
        const cwd = std.Io.Dir.cwd();
        var buf: [1100]u8 = undefined;
        var away: [1100]u8 = undefined;
        const path = try cwal.Conn.sidecarPath(&buf, set.standby, &xid, false);
        const aside = try std.fmt.bufPrint(&away, "{s}-aside", .{set.standby});
        try cwd.rename(path, cwd, aside, testing.io);
        {
            var db = try fx.open(set.standby);
            defer db.deinit();
            try db.exec(sql);
        }
        try cwd.rename(aside, cwd, path, testing.io);
    }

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
    return result;
}

fn expectCommitted(commits: u32) !void {
    const r = try run(commits, null);
    try testing.expectEqual(commits > 0, r.counter_differs);
    try testing.expectEqual(@as(?anyerror, null), r.err);
    try testing.expectEqual(@as(i64, 40), r.rows);
}

test "base identity: a prepare commits on the promoted node, whatever its page 1 counters" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]u32{ 0, 1, 3 }) |commits| try expectCommitted(commits);
}

test "base identity: a hash over page 1's counters refuses the promoted node's commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    cwal.fault.mutate = "base-hash-raw-counters";
    // Nothing differs without a commit past the bootstrap.
    try expectCommitted(0);
    const r = try run(1, null);
    try testing.expect(r.counter_differs);
    try testing.expectEqual(@as(?anyerror, error.PreparedMemberChanged), r.err);
    try testing.expectEqual(@as(i64, 0), r.rows);
}

test "base identity: a changed base on the promoted node is still refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][:0]const u8{
        // Page 1 alone, outside the fields of the identity and the counters.
        "pragma user_version = 7",
        // A hashed data page, in place: the last rows share the page the
        // prepare appends to.
        "update t set y = randomblob(600) where rowid = (select max(rowid) from t)",
        // The page count, and the schema cookie.
        "create table u(v)",
    }) |change| {
        errdefer std.debug.print("not refused: {s}\n", .{change});
        const r = try run(1, change);
        try testing.expectEqual(@as(?anyerror, error.PreparedMemberChanged), r.err);
        try testing.expectEqual(@as(i64, 0), r.rows);
    }
}
