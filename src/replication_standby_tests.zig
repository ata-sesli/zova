//! A standby's apply and redo (src/replication_standby.zig, #363): envelopes
//! cut from a source made of plain WAL SQLite files (page images after a
//! TRUNCATE checkpoint) are received, applied and redone after a failure at
//! each apply point, and the standby converges to the source: the same
//! rows, and the same bytes except page 1 bytes 24-27 and 92-99 (P-R7).

const std = @import("std");
const testing = std.testing;
const cwal_set = @import("database/cwal_set.zig");
const format = @import("replication_format.zig");
const sidecar_module = if (cwal_set.available) @import("replication_sidecar.zig") else struct {};
const standby = if (cwal_set.available) @import("replication_standby.zig") else struct {};
const replication = @import("replication.zig");
const Database = @import("zova.zig").Database;
const c = @import("sqlite_c");

const history = [16]u8{ 0xa0, 0xa1, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xab, 0xac, 0xad, 0xae, 0xaf };
const page_size = 4096;
const marker_ddl = "create table _zova_cwal_marker(k integer primary key, txn integer not null, mask integer not null); insert into _zova_cwal_marker values (0, 0, 0);";

/// One source member: a plain WAL SQLite file and its image at the last cut.
const SourceMember = struct {
    slot: u32,
    incarnation: u64,
    path: [:0]u8,
    db: ?*c.sqlite3 = null,
    image: []u8 = &.{},
    cumulative: u64 = 0,
    /// The member had no image at the last cut: its next entry bootstraps.
    new: bool = true,
};

const Source = struct {
    allocator: std.mem.Allocator,
    dir: []const u8,
    members: std.ArrayList(SourceMember) = .empty,
    k: u64 = 0,

    fn deinit(source: *Source) void {
        for (source.members.items) |*member| source.dropMember(member);
        source.members.deinit(source.allocator);
    }

    fn dropMember(source: *Source, member: *SourceMember) void {
        _ = c.sqlite3_close(member.db);
        source.allocator.free(member.image);
        source.allocator.free(member.path);
    }

    fn add(source: *Source, slot: u32, incarnation: u64) !void {
        const path = try std.fmt.allocPrintSentinel(source.allocator, "{s}/source-{d}-{d}.db", .{ source.dir, slot, incarnation }, 0);
        var member: SourceMember = .{ .slot = slot, .incarnation = incarnation, .path = path };
        try testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path.ptr, &member.db));
        try exec(member.db, "pragma page_size=4096; pragma journal_mode=wal; create table t(k integer primary key, v blob);" ++ marker_ddl);
        var index: usize = 0;
        while (index < source.members.items.len and source.members.items[index].slot < slot) index += 1;
        try source.members.insert(source.allocator, index, member);
    }

    fn remove(source: *Source, slot: u32) void {
        for (source.members.items, 0..) |*member, i| {
            if (member.slot != slot) continue;
            source.dropMember(member);
            _ = source.members.orderedRemove(i);
            return;
        }
        unreachable;
    }

    fn memberAt(source: *Source, slot: u32) *SourceMember {
        for (source.members.items) |*m| if (m.slot == slot) return m;
        unreachable;
    }

    fn run(source: *Source, slot: u32, sql: [:0]const u8) !void {
        try exec(source.memberAt(slot).db, sql);
    }

    /// Cut the next envelope: every member's changed pages since its last
    /// image, or all of them for a new member.
    fn cut(source: *Source) ![]u8 {
        const a = source.allocator;
        source.k += 1;
        var entries: std.ArrayList(format.Entry) = .empty;
        defer entries.deinit(a);
        var page_lists: std.ArrayList([]format.Page) = .empty;
        defer {
            for (page_lists.items) |list| a.free(list);
            page_lists.deinit(a);
        }
        var images: std.ArrayList([]u8) = .empty;
        defer {
            for (images.items) |image| a.free(image);
            images.deinit(a);
        }
        for (source.members.items) |*m| {
            try exec(m.db, "pragma wal_checkpoint(TRUNCATE)");
            const image = try readFile(a, m.path);
            try images.append(a, image);
            const db_pages: u32 = @intCast(image.len / page_size);
            var pages: std.ArrayList(format.Page) = .empty;
            errdefer pages.deinit(a);
            for (0..db_pages) |i| {
                const page = image[i * page_size ..][0..page_size];
                const changed = m.new or (i + 1) * page_size > m.image.len or !std.mem.eql(u8, page, m.image[i * page_size ..][0..page_size]);
                if (changed) try pages.append(a, .{ .pgno = @intCast(i + 1), .image = page });
            }
            const list = try pages.toOwnedSlice(a);
            try page_lists.append(a, list);
            m.cumulative += 1;
            try entries.append(a, .{
                .slot = m.slot,
                .kind = if (m.new) .bootstrap else .delta,
                .page_size = page_size,
                .db_pages = db_pages,
                .incarnation = m.incarnation,
                .generation = 1,
                .frame = @intCast(m.cumulative),
                .cumulative = m.cumulative,
                .pages = list,
            });
        }
        const envelope: format.Envelope = .{ .history_id = history, .k = source.k, .entries = entries.items };
        const bytes = try a.alloc(u8, format.encodedLen(envelope));
        format.encode(envelope, bytes);
        // The images become the members' last cut.
        for (source.members.items, images.items) |*m, image| {
            a.free(m.image);
            m.image = try a.dupe(u8, image);
            m.new = false;
        }
        return bytes;
    }

    /// A bootstrap of the last cut in `dir`: `position` and each member's
    /// image as `<slot>.zova`.
    fn writeBootstrap(source: *Source, dir: [:0]const u8) !void {
        try testing.expectEqual(@as(c_int, 0), std.c.mkdir(dir.ptr, 0o755));
        var record: sidecar_module.Record = .{ .history_id = history, .k = source.k, .cut_generation = source.k, .cut = .{} };
        for (source.members.items, 0..) |m, i| {
            record.cut.members[i] = .{
                .slot = @intCast(m.slot),
                .incarnation = m.incarnation,
                .generation = 1,
                .frame = @intCast(m.cumulative),
                .cumulative = m.cumulative,
                .page_size = page_size,
                .db_pages = @intCast(m.image.len / page_size),
            };
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            try writeFile(try std.fmt.bufPrintSentinel(&buffer, "{s}/{d}.zova", .{ dir, m.slot }, 0), m.image);
        }
        record.cut.len = @intCast(source.members.items.len);
        var bytes: [sidecar_module.record_slot_len]u8 = undefined;
        sidecar_module.encodeBootstrapPosition(&record, &bytes);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try writeFile(try std.fmt.bufPrintSentinel(&buffer, "{s}/position", .{dir}, 0), &bytes);
    }

    /// The cut at k = 0 for a standby made from main's current image.
    fn initialRecord(source: *Source) !sidecar_module.Record {
        const main = source.memberAt(0);
        try exec(main.db, "pragma wal_checkpoint(TRUNCATE)");
        source.allocator.free(main.image);
        main.image = try readFile(source.allocator, main.path);
        main.new = false;
        var record: sidecar_module.Record = .{ .history_id = history, .k = 0, .cut_generation = 0, .cut = .{} };
        record.cut.members[0] = .{ .slot = 0, .incarnation = main.incarnation, .page_size = page_size, .db_pages = @intCast(main.image.len / page_size) };
        record.cut.len = 1;
        return record;
    }
};

fn exec(db: ?*c.sqlite3, sql: [:0]const u8) !void {
    var message: [*c]u8 = null;
    if (c.sqlite3_exec(db, sql.ptr, null, null, &message) != c.SQLITE_OK) {
        std.debug.print("{s}: {s}\n", .{ sql, message });
        c.sqlite3_free(message);
        return error.Sqlite;
    }
}

fn readFile(allocator: std.mem.Allocator, path: [:0]const u8) ![]u8 {
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
    if (fd < 0) return error.Io;
    defer _ = std.c.close(fd);
    const end = std.c.lseek(fd, 0, std.c.SEEK.END);
    if (end < 0) return error.Io;
    const bytes = try allocator.alloc(u8, @intCast(end));
    errdefer allocator.free(bytes);
    try sidecar_module.readExact(fd, bytes, 0);
    return bytes;
}

fn writeFile(path: [:0]const u8, bytes: []const u8) !void {
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o644));
    if (fd < 0) return error.Io;
    defer _ = std.c.close(fd);
    try sidecar_module.writeAll(fd, bytes, 0);
}

/// The source's envelope sequence: ordinary changes on main and on several
/// members, a bind, growth, shrink (VACUUM), an unbind and a slot reuse.
const steps = [_]Step{
    .{ .sql = &.{.{ 0, "insert into t(v) values (randomblob(3000)), (randomblob(100))" }} },
    .{ .bind = .{ 3, 7 }, .sql = &.{ .{ 0, "insert into t(v) values ('bind 3')" }, .{ 3, "insert into t(v) values (randomblob(500))" } } },
    .{ .sql = &.{ .{ 0, "update t set v = randomblob(200) where k = 1" }, .{ 3, "insert into t(v) select randomblob(3000) from (select 1 union all select 2 union all select 3 union all select 4 union all select 5 union all select 6)" } } },
    .{ .sql = &.{.{ 3, "delete from t where k > 2; vacuum" }} },
    .{ .bind = .{ 5, 2 }, .sql = &.{ .{ 3, "insert into t(v) values ('three')" }, .{ 5, "insert into t(v) values ('five')" } } },
    .{ .unbind = 3, .sql = &.{.{ 0, "insert into t(v) values ('unbind 3')" }} },
    .{ .bind = .{ 3, 9 }, .sql = &.{.{ 3, "insert into t(v) values ('slot 3 reused')" }} },
    .{ .sql = &.{ .{ 0, "delete from t where k = 2" }, .{ 3, "insert into t(v) values (randomblob(5000))" }, .{ 5, "update t set v = 'five again'" } } },
};

const Step = struct {
    bind: ?struct { u32, u64 } = null,
    unbind: ?u32 = null,
    sql: []const struct { u32, [:0]const u8 },
};

/// The cut the fixture's bootstrap is of: main and slot 3.
const bootstrap_k = 2;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    dir: []u8,
    main: [:0]u8,
    /// A bootstrap of cut `bootstrap_k` (`Source.writeBootstrap`).
    bootstrap: [:0]u8,
    source: Source,
    envelopes: [steps.len][]u8,
    /// Each step's source images, by slot (null: not a member).
    expected: [steps.len][32]?[]u8,

    fn init(fixture: *Fixture) !void {
        const a = testing.allocator;
        fixture.tmp = testing.tmpDir(.{});
        fixture.dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{fixture.tmp.sub_path});
        fixture.main = try std.fmt.allocPrintSentinel(a, "{s}/standby.zova", .{fixture.dir}, 0);
        fixture.bootstrap = try std.fmt.allocPrintSentinel(a, "{s}/bootstrap", .{fixture.dir}, 0);
        fixture.source = .{ .allocator = a, .dir = fixture.dir };
        try fixture.source.add(0, 1);
        try fixture.source.run(0, "insert into t(v) values ('initial')");
        const initial = try fixture.source.initialRecord();
        try writeFile(fixture.main, fixture.source.memberAt(0).image);
        try sidecar_module.Sidecar.create(fixture.main, &initial);
        for (steps, 0..) |step, i| {
            if (step.unbind) |slot| fixture.source.remove(slot);
            if (step.bind) |b| try fixture.source.add(b[0], b[1]);
            for (step.sql) |s| try fixture.source.run(s[0], s[1]);
            fixture.envelopes[i] = try fixture.source.cut();
            fixture.expected[i] = @splat(null);
            for (fixture.source.members.items) |m| fixture.expected[i][m.slot] = try a.dupe(u8, m.image);
            if (i + 1 == bootstrap_k) try fixture.source.writeBootstrap(fixture.bootstrap);
        }
    }

    fn deinit(fixture: *Fixture) void {
        const a = testing.allocator;
        for (fixture.envelopes) |bytes| a.free(bytes);
        for (fixture.expected) |images| for (images) |image| if (image) |bytes| a.free(bytes);
        fixture.source.deinit();
        a.free(fixture.main);
        a.free(fixture.bootstrap);
        a.free(fixture.dir);
        fixture.tmp.cleanup();
    }

    fn receiveAll(fixture: *Fixture, applier: *standby.Applier) !void {
        for (fixture.envelopes) |bytes| _ = try applier.receive(bytes);
    }

    /// The standby's member files equal the source's images at step
    /// `index`, except page 1 bytes 24-27 and 92-99 (P-R7). The applier is
    /// closed, so every file is checkpointed.
    fn expectFilesAt(fixture: *Fixture, index: usize) !void {
        try fixture.expectFilesOf(fixture.main, index);
    }

    fn expectFilesOf(fixture: *Fixture, main: [:0]const u8, index: usize) !void {
        const a = testing.allocator;
        for (fixture.expected[index], 0..) |maybe, slot| {
            const want = maybe orelse continue;
            const incarnation = for (fixture.source.members.items) |m| {
                if (m.slot == slot) break m.incarnation;
            } else unreachable;
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = try standby.memberPath(&buffer, main, @intCast(slot), incarnation);
            const got = try readFile(a, path);
            defer a.free(got);
            try testing.expectEqual(want.len, got.len);
            const masked = [_][2]usize{ .{ 24, 28 }, .{ 92, 100 } };
            var start: usize = 0;
            for (masked) |range| {
                try testing.expectEqualSlices(u8, want[start..range[0]], got[start..range[0]]);
                start = range[1];
            }
            try testing.expectEqualSlices(u8, want[start..], got[start..]);
        }
    }
};

test "apply: growth, shrink, bind, unbind and slot reuse converge to the source's bytes" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    {
        var applier = try standby.Applier.open(testing.allocator, fixture.main, .{});
        defer applier.close();
        try fixture.receiveAll(&applier);
        try testing.expectEqual(@as(u64, steps.len), applier.receivedPosition().k);
        try testing.expectEqual(@as(u64, 0), applier.appliedPosition().k);
        for (1..steps.len + 1) |k| {
            try testing.expectEqual(@as(usize, 1), try applier.apply(1));
            try testing.expectEqual(@as(u64, k), applier.appliedPosition().k);
            try testing.expectEqual(@as(u64, k), (try sidecar_module.readRecord(fixture.main)).k);
        }
        try testing.expectEqual(@as(usize, 0), try applier.apply(0));
        // Membership changed at the binds, the unbind and the reuse.
        try testing.expectEqual(@as(u64, 7), applier.applied.cut_generation);
    }
    try fixture.expectFilesAt(steps.len - 1);
}

test "redo: a failure at each apply point, also during redo, converges to the source" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Failure = union(enum) { apply: standby.Point, record: sidecar_module.Sidecar.Event };
    const failures = [_]Failure{
        .{ .apply = .after_bootstrap }, .{ .apply = .before_commit },
        .{ .apply = .after_commit },    .{ .record = .record_written },
        .{ .record = .record_synced },
    };
    for (failures) |failure| {
        for (1..steps.len + 1) |k| {
            var fixture: Fixture = undefined;
            try fixture.init();
            defer fixture.deinit();
            {
                var applier = try standby.Applier.open(testing.allocator, fixture.main, .{});
                defer applier.close();
                try fixture.receiveAll(&applier);
                if (k > 1) try testing.expectEqual(k - 1, try applier.apply(k - 1));
                switch (failure) {
                    .apply => |point| applier.fail_at = .{ .point = point, .k = k },
                    .record => |event| applier.sidecar.fail_after = event,
                }
                try testing.expectError(error.Io, applier.apply(0));
            }
            // The first redo fails at the same point again; the second
            // converges.
            if (failure == .apply) {
                try testing.expectError(error.Io, standby.Applier.open(testing.allocator, fixture.main, .{ .fail_at = .{ .point = failure.apply, .k = k } }));
            }
            {
                var applier = try standby.Applier.open(testing.allocator, fixture.main, .{});
                defer applier.close();
                try testing.expectEqual(@as(u64, steps.len), applier.appliedPosition().k);
                try testing.expectEqual(@as(u64, steps.len), applier.receivedPosition().k);
            }
            try fixture.expectFilesAt(steps.len - 1);
        }
    }
}

test "apply refuses a bootstrap of main, and the standby stays at its cut" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var applier = try standby.Applier.open(testing.allocator, fixture.main, .{});
    defer applier.close();
    // Main with another incarnation: its file cannot change under readers.
    const main = fixture.source.memberAt(0).image;
    // A bootstrap entry must carry every page; build one from the image.
    var pages: [64]format.Page = undefined;
    const count = main.len / page_size;
    for (0..count) |i| pages[i] = .{ .pgno = @intCast(i + 1), .image = main[i * page_size ..][0..page_size] };
    const value: format.Envelope = .{ .history_id = history, .k = 1, .entries = &.{.{
        .slot = 0,
        .kind = .bootstrap,
        .page_size = page_size,
        .db_pages = @intCast(count),
        .incarnation = 2,
        .generation = 1,
        .frame = 1,
        .cumulative = 1,
        .pages = pages[0..count],
    }} };
    const bytes = try testing.allocator.alloc(u8, format.encodedLen(value));
    defer testing.allocator.free(bytes);
    format.encode(value, bytes);
    try testing.expect(try applier.receive(bytes));
    try testing.expectError(error.ReplicationNeedsBootstrap, applier.apply(0));
    try testing.expectEqual(@as(u64, 0), applier.appliedPosition().k);
}

test "create: a standby from a bootstrap receives and applies through zova.replication.Standby" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const main = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/created.zova", .{fixture.dir}, 0);
    defer testing.allocator.free(main);
    try replication.Standby.create(main, fixture.bootstrap);
    try testing.expectError(error.DestinationExists, replication.Standby.create(main, fixture.bootstrap));
    {
        var handle = try replication.Standby.open(testing.allocator, main);
        defer handle.close();
        // One handle per standby.
        try testing.expectError(error.Busy, replication.Standby.open(testing.allocator, main));
        var positions = handle.positions();
        try testing.expectEqualSlices(u8, &history, &positions.applied.history_id);
        try testing.expectEqual(@as(u64, bootstrap_k), positions.applied.k);
        try testing.expectEqual(@as(u64, bootstrap_k), positions.received.k);
        // A repeat changes nothing; a gap and another history are refused.
        try handle.receive(fixture.envelopes[bootstrap_k - 1]);
        try testing.expectError(error.ReplicationEnvelopeOutOfOrder, handle.receive(fixture.envelopes[bootstrap_k + 1]));
        try testing.expectError(error.ReplicationFormatCorrupt, handle.receive("not an envelope at all"));
        for (fixture.envelopes[bootstrap_k..]) |bytes| try handle.receive(bytes);
        try testing.expectEqual(@as(usize, steps.len - bootstrap_k), try handle.apply(0));
        positions = handle.positions();
        try testing.expectEqual(@as(u64, steps.len), positions.applied.k);
        try testing.expectEqual(@as(u64, steps.len), positions.received.k);
    }
    try fixture.expectFilesOf(main, steps.len - 1);
}

test "create: refuses an existing destination and an invalid bootstrap, and fails closed" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = testing.allocator;
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;

    // The standby fixture's main file exists already.
    const taken = try std.fmt.allocPrintSentinel(a, "{s}/taken.zova", .{fixture.dir}, 0);
    defer a.free(taken);
    try writeFile(taken, "x");
    try testing.expectError(error.DestinationExists, replication.Standby.create(taken, fixture.bootstrap));

    // No bootstrap at all.
    const missing = try std.fmt.allocPrintSentinel(a, "{s}/missing.zova", .{fixture.dir}, 0);
    defer a.free(missing);
    try testing.expectError(error.ReplicationNeedsBootstrap, replication.Standby.create(missing, fixture.dir));

    // A member image of the wrong size: the creation stops before the
    // apply record, and the standby needs a bootstrap.
    const slot3 = try std.fmt.bufPrintSentinel(&buffer, "{s}/3.zova", .{fixture.bootstrap}, 0);
    const image = try readFile(a, slot3);
    defer a.free(image);
    try writeFile(slot3, image[0 .. image.len - page_size]);
    const short = try std.fmt.allocPrintSentinel(a, "{s}/short.zova", .{fixture.dir}, 0);
    defer a.free(short);
    try testing.expectError(error.ReplicationFormatCorrupt, replication.Standby.create(short, fixture.bootstrap));
    try testing.expectError(error.ReplicationNeedsBootstrap, replication.Standby.open(a, short));
    try testing.expectError(error.DestinationExists, replication.Standby.create(short, fixture.bootstrap));
    try writeFile(slot3, image);

    // A damaged position.
    const position = try std.fmt.bufPrintSentinel(&buffer, "{s}/position", .{fixture.bootstrap}, 0);
    const bytes = try readFile(a, position);
    defer a.free(bytes);
    bytes[40] ^= 1;
    try writeFile(position, bytes);
    const damaged = try std.fmt.allocPrintSentinel(a, "{s}/damaged.zova", .{fixture.dir}, 0);
    defer a.free(damaged);
    try testing.expectError(error.ReplicationNeedsBootstrap, replication.Standby.create(damaged, fixture.bootstrap));
}

test "an ordinary read-write open of a standby is refused with ReplicationStandby" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try testing.expectError(error.ReplicationStandby, Database.open(fixture.main));
    try testing.expectError(error.ReplicationStandby, Database.openWithOptions(fixture.main, .{}));
    // A read-only open is not refused for being a standby (the fixture's
    // files are plain SQLite, not Zova databases).
    if (Database.openWithOptions(fixture.main, .{ .read_only = true })) |opened| {
        var db = opened;
        db.deinit();
    } else |err| try testing.expect(err != error.ReplicationStandby);
}
