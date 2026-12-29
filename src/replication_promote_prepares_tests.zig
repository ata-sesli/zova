//! Promotion with prepared transactions open at the standby's applied cut
//! (#416, decisions 4 and 5): each record of the record store becomes a
//! ZPREP v1 file in `<main>-prep` before node state `promoting`, with the
//! record's id, marker number, images and base identities, and the store
//! identity of a set that does not replicate, once the record's is proven to
//! be the slot's. The promoted set holds and resolves them as if it had
//! prepared them. The kills, power losses and failed writes are in
//! src/replication_crash_tests.zig.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const node_state = if (cwal_set.available) @import("cwal/node_state.zig") else struct {};
const format = @import("replication_format.zig");
const replication = @import("replication.zig");
const sqlite = @import("sqlite.zig");
const c = @import("sqlite_c");
const sidecar_module = if (cwal_set.available) @import("replication_sidecar.zig") else struct {};
const standby_module = if (cwal_set.available) @import("replication_standby.zig") else struct {};
const store_fx = @import("replication_record_store_tests.zig");
const standby_fx = @import("replication_standby_tests.zig");
const support = @import("zova_test_support.zig");
const export_fx = @import("replication_export_tests.zig");

const Database = zova.Database;
const Stream = store_fx.Stream;
const Xid = format.Xid;
const a = testing.allocator;
const io = testing.io;
const windows = @import("builtin").os.tag == .windows;

/// Of `Stream.init`: a row of `t` with x = 101 is prepared on main as id 2,
/// the vector `p100` on the store as id 1. Both are open at cut 1.
const on_vec = store_fx.xidOf(1);
const on_main = store_fx.xidOf(2);

fn prepPath(buffer: []u8, main: [:0]const u8, xid: *const Xid, tmp: bool) ![:0]u8 {
    return cwal.Conn.sidecarPath(buffer, main, xid, tmp);
}

/// `<main>-prep` has one valid file for each prepare open at cut `n`, and no
/// others: the record's id, number, masks, page sizes, images and base
/// identities, main's installation, and store identities at incarnation 0.
pub fn expectFiles(stream: *const Stream, main: [:0]const u8, n: usize) !void {
    const want = stream.cuts.items[n].open.items;
    var ids: [cwal.max_holds + 1]Xid = undefined;
    try testing.expectEqual(want.len, try cwal.Conn.liveSidecars(main, &ids, false));
    const install = cwal.fileId(main.ptr).?;
    const node = (try node_state.read(main)).?;
    for (want) |w| {
        var it: format.RecordIterator = .{ .bytes = w.record, .remaining = 1, .off = 0 };
        const record = it.next().?.prepared;
        var got = try cwal.Conn.readSidecar(main, &w.xid) orelse return error.PrepareFileInvalid;
        defer got.deinit();
        try testing.expectEqualSlices(u8, &record.xid, &got.xid);
        try testing.expectEqual(record.number, got.num);
        try testing.expectEqual(record.wmask, got.wmask);
        try testing.expectEqual(record.rmask, got.rmask);
        try testing.expectEqual([3]u64{ install.dev, install.ino, install.btime }, [3]u64{ got.install_dev, got.install_ino, got.install_btime });
        try testing.expect(node.marker_floor >= record.number);
        var members = record.members();
        for (got.members[0..got.nmembers]) |*m| {
            const r = members.next().?;
            try testing.expectEqual([4]u32{ r.slot, r.page_size, r.ntrunc, r.page_count }, [4]u32{ m.slot, m.page_size, m.ntrunc, m.npages });
            try testing.expectEqualSlices(u8, r.page_bytes, got.bytes[m.offset..][0..r.page_bytes.len]);
            try testing.expectEqual([4]u32{ r.base.pages, r.base.trunk, r.base.free, r.base.cookie }, [4]u32{ m.base.pages, m.base.trunk, m.base.free, m.base.cookie });
            try testing.expectEqualSlices(u8, &r.base.hash, &m.base.hash);
            const store: [16]u8 = if (m.slot == 0) @splat(0) else cwal.storeIdentity(&node.findOverride(@intCast(m.slot)).?.store_id, 0);
            try testing.expectEqualSlices(u8, &store, &m.store);
        }
        try testing.expect(members.next() == null);
    }
}

fn writeMain(db: *Database) !void {
    try db.exec("insert into t values (9000, 'after')");
}

fn writeVec(db: *Database) !void {
    const view = try (try db.storeView(.vector, "vec")).vectors();
    try view.putVector("vec", "after", .{ .f32 = &.{ 9, 9 } });
}

fn preparedRows(db: *Database) !i64 {
    var stmt = try db.sqlite_db.prepare("select count(*) from t where x = 101");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

fn hasPrepared(db: *Database) !bool {
    const view = try (try db.storeView(.vector, "vec")).vectors();
    return view.hasVector("vec", "p100");
}

/// The promoted set at `main`, with cut 1's prepares, refuses writes of
/// both held members; `commit_vec` decides the one on the store and its
/// opposite the one on main. Each resolution frees its member alone, a
/// repeat returns the recorded outcome whatever the members became, and a
/// cross-file commit numbers above the prepares.
pub fn expectResolves(stream: *const Stream, main: [:0]const u8, commit_vec: bool) !void {
    const decisions = [2]zova.PreparedDecision{ if (commit_vec) .commit else .abort, if (commit_vec) .abort else .commit };
    const outcomes = [2]zova.PreparedOutcome{ if (commit_vec) .committed else .aborted, if (commit_vec) .aborted else .committed };
    {
        var db = try Database.open(main);
        defer db.deinit();
        try testing.expectEqual(node_state.Role.promoted, (try node_state.read(main)).?.role);
        for ([_]Xid{ on_vec, on_main }) |xid| try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xid));
        try testing.expectError(error.Busy, writeMain(&db));
        try testing.expectError(error.Busy, writeVec(&db));
        try testing.expect(!try hasPrepared(&db) and try preparedRows(&db) == 0);

        const vec = try db.resolvePrepared(on_vec, decisions[0]);
        try testing.expect(vec.recorded);
        try testing.expectEqual(outcomes[0], vec.outcome);
        try testing.expectEqual(commit_vec, try hasPrepared(&db));
        // The member without a hold takes writes; main does not.
        try writeVec(&db);
        try testing.expectError(error.Busy, writeMain(&db));

        const row = try db.resolvePrepared(on_main, decisions[1]);
        try testing.expect(row.recorded);
        try testing.expectEqual(outcomes[1], row.outcome);
        try testing.expectEqual(@as(i64, if (commit_vec) 0 else 1), try preparedRows(&db));
        try writeMain(&db);
    }
    var db = try Database.open(main);
    defer db.deinit();
    // Both members are past the prepares' bases: the outcome comes first.
    for ([_]Xid{ on_vec, on_main }, outcomes) |xid, outcome| {
        for ([_]zova.PreparedDecision{ .commit, .abort }) |decision| {
            const again = try db.resolvePrepared(xid, decision);
            try testing.expect(!again.recorded);
            try testing.expectEqual(outcome, again.outcome);
        }
    }
    try testing.expectEqual(@as(usize, 0), try cwal_set.listPrepared(main, &.{}));
    try db.begin();
    try db.sqlite_db.exec("insert into t values (9001, 'both')");
    const view = try (try db.storeView(.vector, "vec")).vectors();
    try view.putVector("vec", "both", .{ .f32 = &.{ 1, 9 } });
    try db.commit();
    const number = try standby_fx.markerTxn(&db, "main");
    for (stream.cuts.items[1].open.items) |w| {
        var it: format.RecordIterator = .{ .bytes = w.record, .remaining = 1, .off = 0 };
        try testing.expect(number > it.next().?.prepared.number);
    }
}

fn promote(main: [:0]const u8) !void {
    var handle = try replication.Standby.open(a, main);
    _ = try handle.promote();
}

/// Promotion refuses the standby at `main`, at cut `n`, with
/// `ReplicationNeedsBootstrap`, and changes nothing: no fence, no prepare
/// file, the same node state, the same cut.
fn expectRefused(stream: *const Stream, main: [:0]const u8) !void {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const node = try std.fmt.bufPrintSentinel(&buffer, "{s}-node", .{main}, 0);
    const before = try standby_fx.readFile(a, node);
    defer a.free(before);
    try testing.expectError(error.ReplicationNeedsBootstrap, promote(main));
    const after = try standby_fx.readFile(a, node);
    defer a.free(after);
    try testing.expectEqualSlices(u8, before, after);
    try testing.expect(!standby_module.promoting(main));
    var ids: [1]Xid = undefined;
    try testing.expectEqual(@as(usize, 0), try cwal.Conn.liveSidecars(main, &ids, false));
    try testing.expectEqual(stream.bootstrap_k + 1, (try sidecar_module.readRecord(main)).k);
}

// -- Promotion ---------------------------------------------------------------

pub fn checkPromote() !void {
    for ([_]bool{ true, false }) |commit_vec| {
        var stream: Stream = undefined;
        try stream.init();
        defer stream.deinit();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const main = try stream.pathOf(&buffer, "s.zova");
        try stream.create(main);
        {
            // Received and not applied yet: promotion applies it first.
            var handle = try replication.Standby.open(a, main);
            handle.receive(stream.envelopes.items[0]) catch |err| {
                handle.close();
                return err;
            };
            try testing.expectEqual(stream.bootstrap_k + 1, (try handle.promote()).k);
        }
        try expectFiles(&stream, main, 1);
        var listed: [4]cwal_set.PreparedTransaction = undefined;
        try testing.expectEqual(@as(usize, 2), try cwal_set.listPrepared(main, &listed));
        for (listed[0..2]) |l| try testing.expect(l.installed);
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const left = try std.fmt.bufPrint(&path_buffer, "{s}" ++ standby_module.promoted_dir_suffix ++ "/" ++ sidecar_module.prepared_name, .{main});
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, left, .{}));
        try expectResolves(&stream, main, commit_vec);
    }
}

test "promotion: the prepares open at the promoted cut are prepared on the promoted set, and resolve there" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkPromote();
}

/// `handle` lists the ids of the prepares open at cut `n`, ascending.
fn expectOpen(stream: *const Stream, handle: *const replication.Standby, n: usize) !void {
    const want = stream.cuts.items[n].open.items;
    const open = handle.openPreparedXids();
    try testing.expectEqual(want.len, open.len);
    for (want) |w| {
        for (open) |*xid| {
            if (std.mem.eql(u8, xid, &w.xid)) break;
        } else return error.TestExpectedEqual;
    }
}

test "promotion: a standby lists the ids at its applied cut, and they are the promoted set's (#605)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try stream.pathOf(&buffer, "s.zova");
    try stream.create(main);
    var ids: [2]Xid = undefined;
    {
        var handle = try replication.Standby.open(a, main);
        errdefer handle.close();
        try expectOpen(&stream, &handle, 0);
        try handle.receive(stream.envelopes.items[0]);
        // Received and not applied yet.
        try expectOpen(&stream, &handle, 0);
        try testing.expectEqual(@as(usize, 1), try handle.apply(0));
        try expectOpen(&stream, &handle, 1);
        const open = handle.openPreparedXids();
        try testing.expectEqual(ids.len, open.len);
        @memcpy(&ids, open);
        handle.close();
    }
    try testing.expect(std.mem.lessThan(u8, &ids[0], &ids[1]));
    try promote(main);
    var listed: [4]cwal_set.PreparedTransaction = undefined;
    try testing.expectEqual(ids.len, try cwal_set.listPrepared(main, &listed));
    for (&ids) |*id| {
        for (listed[0..ids.len]) |*l| {
            if (std.mem.eql(u8, id, &l.xid)) break;
        } else return error.TestExpectedEqual;
    }
}

test "promotion: a prepare on a store bound after the bootstrap keeps its identity, and its base is still checked" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stream: Stream = undefined;
    try stream.initBind();
    defer stream.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try stream.pathOf(&buffer, "s.zova");
    try stream.standbyAt(main, 1);
    try promote(main);
    try expectFiles(&stream, main, 1);
    var db = try Database.open(main);
    defer db.deinit();
    const xid = stream.cuts.items[1].open.items[0].xid;
    // Its record is synthetic: the store is right and the base is not.
    try testing.expectError(error.PreparedMemberChanged, db.resolvePrepared(xid, .commit));
    try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xid));
    try testing.expectEqual(@as(u64, 1), db.cwal_conn.?.stats.base_mismatches);
    try testing.expectEqual(zova.PreparedOutcome.aborted, (try db.resolvePrepared(xid, .abort)).outcome);
}

test "promotion: a standby past its prepares' resolutions promotes without a prepare file" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try stream.pathOf(&buffer, "s.zova");
    const n = stream.envelopes.items.len;
    try stream.standbyAt(main, n);
    try promote(main);
    try expectFiles(&stream, main, n);
    var db = try Database.open(main);
    defer db.deinit();
    try writeMain(&db);
    try writeVec(&db);
}

// -- Store identity (decision 5) ----------------------------------------------

/// A record whose identity is not the slot's store is never translated
/// (`promote-store-unchecked` translates it).
pub fn checkStoreIdentity() !void {
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try stream.pathOf(&buffer, "s.zova");
    try stream.standbyAt(main, 1);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try store_fx.storePath(&path_buffer, main, &on_vec);
    const good = try standby_fx.readFile(a, path);
    defer a.free(good);
    const store = good[format.bootstrap_prepared_header_len + format.prepared_header_len + 16 ..][0..16];
    const other: [16]u8 = @splat(0xee);
    const bad = try store_fx.replaced(good, store, &other);
    defer a.free(bad);
    try standby_fx.writeFile(path, bad);
    try expectRefused(&stream, main);
    try standby_fx.writeFile(path, good);
    try promote(main);
    try expectFiles(&stream, main, 1);
}

/// The file attached in a prepare's slot is another store than main's row
/// names: the identity is never derived from the occupant or given to it
/// (`promote-occupant-unchecked`).
pub fn checkOccupant() !void {
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try stream.pathOf(&buffer, "s.zova");
    try stream.standbyAt(main, 1);
    const record = try sidecar_module.readRecord(main);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const member = record.cut.slice()[1];
    const path = try standby_module.memberPath(&path_buffer, main, member.slot, member.incarnation);
    const time = try support.testingFileTime(path);
    {
        var db = try sqlite.Database.open(path);
        defer db.deinit();
        try db.exec("update _zova_meta set value = replace(hex(zeroblob(32)), '0', 'a') where key = 'store_id'");
    }
    // The promotion must not rely on the open's check of the file.
    try support.testingSetFileTime(path, time);
    try expectRefused(&stream, main);
}

test "promotion: a prepare whose store identity is not the slot's store is refused, with nothing changed" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkStoreIdentity();
    try checkOccupant();
}

// -- Copies (decision 7) -------------------------------------------------------

/// `promote` refuses a main that is not the file its node state names.
fn checkOtherInstallation(main: [:0]const u8) !void {
    var handle = try replication.Standby.open(a, main);
    const node = (try node_state.read(main)).?;
    var other = node;
    other.install_ino +%= 1;
    node_state.write(main, &other) catch |err| {
        handle.close();
        return err;
    };
    try testing.expectError(error.ReplicationNeedsBootstrap, handle.promote());
    try node_state.write(main, &node);
}

/// The standby's main replaced by a copy under an open handle: `promote`
/// checks the installation again (`promote-copy-ok`), as `open` does.
/// Windows renames no open file, so there the copy waits for the close, and
/// `promote` finds a node state that names another file than main.
pub fn checkCopiedStandby() !void {
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const main = try stream.pathOf(&buffers[0], "s.zova");
    const kept = try stream.pathOf(&buffers[1], "kept.zova");
    try stream.standbyAt(main, 1);
    const cwd = std.Io.Dir.cwd();
    if (windows) {
        {
            var handle = try replication.Standby.open(a, main);
            defer handle.close();
            if (cwd.rename(main, cwd, kept, io)) |_| return error.TestExpectedError else |_| {}
        }
        try checkOtherInstallation(main);
        try cwd.rename(main, cwd, kept, io);
        try cwd.copyFile(kept, cwd, main, io, .{});
    } else {
        var handle = try replication.Standby.open(a, main);
        cwd.rename(main, cwd, kept, io) catch |err| {
            handle.close();
            return err;
        };
        cwd.copyFile(kept, cwd, main, io, .{}) catch |err| {
            handle.close();
            return err;
        };
        try testing.expectError(error.ReplicationNeedsBootstrap, handle.promote());
    }
    try testing.expectError(error.ReplicationNeedsBootstrap, replication.Standby.open(a, main));
    try testing.expect(!standby_module.promoting(main));
    try cwd.rename(kept, cwd, main, io);
    try promote(main);
    try expectFiles(&stream, main, 1);
}

test "promotion: a copied standby is refused, at open and in promote" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkCopiedStandby();
}

test "promotion: a copy of the promoted set does not hold or resolve its prepares" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const main = try stream.pathOf(&buffers[0], "s.zova");
    const copy = try stream.pathOf(&buffers[1], "copy.zova");
    try stream.standbyAt(main, 1);
    try promote(main);
    const cwd = std.Io.Dir.cwd();
    try cwd.copyFile(main, cwd, copy, io, .{});
    for ([_]Xid{ on_vec, on_main }) |xid| {
        var from: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var to: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try cwd.copyFile(try prepPath(&from, main, &xid, false), cwd, try prepPath(&to, copy, &xid, false), io, .{ .make_path = true });
    }
    if (Database.open(copy)) |opened| {
        var db = opened;
        db.deinit();
        return error.CopyOpened;
    } else |err| try testing.expectEqual(error.CommitSetNeedsRepair, err);
    try expectResolves(&stream, main, true);
}

// -- Files that are no votes ---------------------------------------------------

/// Valid prepare files and a leftover `.tmp` beside a standby, as an
/// unfinished promotion can leave them: the standby lists none
/// (`standby-prep-listed`), holds nothing for them and applies on
/// (`replica-prep-holds`), and its promotion keeps only those its apply
/// record names (`promote-prep-unlisted-ok`).
pub fn checkUnlistedFiles() !void {
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const donor = try stream.pathOf(&buffers[0], "donor.zova");
    try stream.standbyAt(donor, 1);
    try promote(donor);
    const main = try stream.pathOf(&buffers[1], "s.zova");
    try stream.standbyAt(main, 1);
    const install = cwal.fileId(main.ptr).?;
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.Io.Dir.cwd().createDirPath(io, try cwal.Conn.sidecarDir(&path_buffer, main));
    for ([_]Xid{ on_vec, on_main }) |xid| {
        const bytes = try standby_fx.readFile(a, try prepPath(&path_buffer, donor, &xid, false));
        defer a.free(bytes);
        std.mem.writeInt(u64, bytes[56..64], install.dev, .little);
        std.mem.writeInt(u64, bytes[64..72], install.ino, .little);
        std.mem.writeInt(u64, bytes[72..80], install.btime, .little);
        store_fx.reseal(bytes);
        try standby_fx.writeFile(try prepPath(&path_buffer, main, &xid, false), bytes);
        try standby_fx.writeFile(try prepPath(&path_buffer, main, &xid, true), bytes);
    }
    try testing.expectEqual(@as(usize, 0), try cwal_set.listPrepared(main, &.{}));
    {
        var handle = try replication.Standby.open(a, main);
        defer handle.close();
        for (handle.applier.conn.?.holdsNow()) |hold| try testing.expectEqual(@as(u32, 0), hold.state);
    }
    // Their resolutions, and a new prepare (id 3) open.
    const n = 4;
    try stream.advance(main, 1, n);
    try stream.expectAt(main, n);
    try promote(main);
    try expectFiles(&stream, main, n);
    var db = try Database.open(main);
    defer db.deinit();
    // The writer removed the leftovers; they were never votes.
    for ([_]Xid{ on_vec, on_main }) |xid| {
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, try prepPath(&path_buffer, main, &xid, true), .{}));
        try testing.expect(try db.preparedOutcome(xid) != .prepared);
    }
    try writeMain(&db);
    try testing.expectError(error.Busy, writeVec(&db));
}

test "promotion: prepare files and leftovers beside a standby are no votes" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkUnlistedFiles();
}

// -- The repair, over holds -----------------------------------------------------

/// A promotion stopped after the rename: the writer open finishes it with
/// the prepares' holds in place (`alone-prepares-refused` fails every open
/// for as long as one is outstanding).
pub fn checkRepair() !void {
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try stream.pathOf(&buffer, "s.zova");
    try stream.standbyAt(main, 1);
    try promote(main);
    var node = (try node_state.read(main)).?;
    node.role = .promoting;
    try node_state.write(main, &node);
    try standby_fx.checkPromotingRepair(main);
    try expectFiles(&stream, main, 1);
    try expectResolves(&stream, main, true);
}

/// Holding the set alone over a prepare exempts the acquisition from the
/// hold alone: every other holder is refused, and so is a write of the held
/// member (`alone-write-held-ok`); another member takes writes.
pub fn checkAloneWrite() !void {
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try stream.pathOf(&buffer, "s.zova");
    // Id 3, on the store.
    try stream.standbyAt(main, 4);
    try promote(main);
    var db = try Database.open(main);
    defer db.deinit();
    const conn = db.cwal_conn.?;
    try testing.expectError(error.Busy, conn.holdAlone());
    {
        // Another connection still refuses it.
        var other = try Database.open(main);
        defer other.deinit();
        try testing.expect(!try conn.holdAloneOverPrepares());
    }
    try testing.expect(try conn.holdAloneOverPrepares());
    {
        defer conn.releaseAlone() catch {};
        try testing.expectError(error.Busy, writeVec(&db));
        // A transition's own statement, which declares no members: only
        // the gate of the set held alone stands before it.
        const slot = (try db.storeView(.vector, "vec")).slot;
        var sql: [128]u8 = undefined;
        const statement = "update \"{s}\"._zova_meta set value = value where key = 'store_id'";
        const held = try std.fmt.bufPrintSentinel(&sql, statement, .{conn.schemas[slot]}, 0);
        try testing.expectEqual(c.SQLITE_LOCKED, c.sqlite3_exec(conn.db, held.ptr, null, null, null));
        try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(conn.db, "insert into t values (9002, 'alone')", null, null, null));
    }
    try testing.expectError(error.Busy, writeVec(&db));
    const xid = stream.cuts.items[4].open.items[0].xid;
    try testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(xid, .commit)).outcome);
    try writeVec(&db);
}

test "promotion: a writer finishes an interrupted promotion over the prepares' holds, which still refuse writes" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkRepair();
    try checkAloneWrite();
}

/// A prepare that declared main as a write and wrote only the store: its
/// record says that it holds main, and the promoted set holds it (#884).
pub fn checkUnwritten() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: export_fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try export_fx.open(set.main);
    defer db.deinit();
    const vec: zova.PreparedMember = .{ .store = .{ .kind = .vector, .name = "vec" } };
    const slot: u5 = @intCast((try db.storeView(.vector, "vec")).slot);
    var early: [std.fs.max_path_bytes]u8 = undefined;
    const from_bootstrap = try support.testingDbPath(&early, tmp.sub_path[0..], "late.zova");
    _ = try db.exportBootstrap(set.bootstrap, null);
    try replication.Standby.create(set.standby, set.bootstrap);

    try db.beginPreparable(.{ .writes = &.{ .main, vec } });
    try writeVec(&db);
    _ = try db.prepareTransaction(on_vec);
    const k = try export_fx.cut(&db);
    {
        const bytes = try db.readEnvelope(a, (try db.historyPosition()).history_id, k);
        defer a.free(bytes);
        const view = try format.decode(bytes);
        var it = view.records();
        const record = it.next().?.prepared;
        try testing.expectEqual(@as(u32, 1) << slot, record.wmask);
        try testing.expectEqual(@as(u32, 1), record.rmask);
        try testing.expect(it.next() == null);
    }
    // Through an envelope, and through a bootstrap taken while it is open.
    {
        var standby = try replication.Standby.open(a, set.standby);
        errdefer standby.close();
        try export_fx.follow(&db, &standby);
        standby.close();
    }
    var second: [std.fs.max_path_bytes]u8 = undefined;
    const bootstrap = try support.testingDbPath(&second, tmp.sub_path[0..], "bootstrap2");
    _ = try db.exportBootstrap(bootstrap, null);
    try replication.Standby.create(from_bootstrap, bootstrap);
    for ([_][:0]const u8{ set.standby, from_bootstrap }, [_]zova.PreparedDecision{ .commit, .abort }) |main, decision| {
        try promote(main);
        var promoted = try Database.open(main);
        defer promoted.deinit();
        try testing.expectError(error.Busy, writeMain(&promoted));
        try testing.expectError(error.Busy, writeVec(&promoted));
        try testing.expect((try promoted.resolvePrepared(on_vec, decision)).recorded);
        try writeMain(&promoted);
        const view = try (try promoted.storeView(.vector, "vec")).vectors();
        try testing.expectEqual(decision == .commit, try view.hasVector("vec", "after"));
    }
}

test "promotion: a member declared as a write and not written is held on the promoted set (#884)" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkUnwritten();
}
