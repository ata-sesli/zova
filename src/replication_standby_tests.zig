//! A standby's apply and redo (src/replication_standby.zig, #363): envelopes
//! cut from a source made of plain WAL SQLite files (page images after a
//! TRUNCATE checkpoint) are received, applied and redone after a failure at
//! each apply point, and the standby converges to the source: the same
//! rows, and the same bytes except page 1 bytes 24-27 and 92-99 (P-R7).

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const cwal_set = @import("database/cwal_set.zig");
const filesystem = @import("database/filesystem.zig");
const format = @import("replication_format.zig");
const sidecar_module = if (cwal_set.available) @import("replication_sidecar.zig") else struct {};
const standby = if (cwal_set.available) @import("replication_standby.zig") else struct {};
const replication = @import("replication.zig");
const zova = @import("zova.zig");
const test_support = @import("zova_test_support.zig");
const Database = zova.Database;
const c = @import("sqlite_c");
const sqlite = @import("sqlite.zig");
const replication_identity = @import("database/replication_identity.zig");
const node_state = @import("cwal/node_state.zig");
const windows_tests = @import("database_windows_tests.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const os = cwal.os;
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
const test_child = @import("test_child.zig");

/// `-Dpowerloss-scale=large` (#370 S1 step 5): the crash sweeps' fixtures
/// grow to 8 members, and their commits write more than one page per
/// member.
pub const large = cwal_set.available and cwal.PowerLossRounds.large;

pub const history = [16]u8{ 0xa0, 0xa1, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xab, 0xac, 0xad, 0xae, 0xaf };
pub const page_size = 4096;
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

    /// A member that is a file another handle writes (a Zova source): the
    /// cut reads its image without a connection of its own.
    fn addFile(source: *Source, slot: u32, incarnation: u64, path: []const u8) !void {
        const owned = try std.fmt.allocPrintSentinel(source.allocator, "{s}", .{path}, 0);
        var index: usize = 0;
        while (index < source.members.items.len and source.members.items[index].slot < slot) index += 1;
        try source.members.insert(source.allocator, index, .{ .slot = slot, .incarnation = incarnation, .path = owned });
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
            if (m.db != null) try exec(m.db, "pragma wal_checkpoint(TRUNCATE)");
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
        try os.mkdir(dir.ptr);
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
        // Its open set (#414): none.
        var prepared: [format.bootstrapPreparedLen(&.{})]u8 = undefined;
        format.encodeBootstrapPrepared(history, source.k, &.{}, &prepared);
        try writeFile(try std.fmt.bufPrintSentinel(&buffer, "{s}/prepared", .{dir}, 0), &prepared);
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

pub fn readFile(allocator: std.mem.Allocator, path: [:0]const u8) ![]u8 {
    const fd = os.open(path, .{}) catch -1;
    if (fd < 0) return error.Io;
    defer os.close(fd);
    const end = os.fileSize(fd) orelse -1;
    if (end < 0) return error.Io;
    const bytes = try allocator.alloc(u8, @intCast(end));
    errdefer allocator.free(bytes);
    try sidecar_module.readExact(fd, bytes, 0);
    return bytes;
}

pub fn writeFile(path: [:0]const u8, bytes: []const u8) !void {
    const fd = os.open(path, .{ .access = .read_write, .create = true, .truncate = true }) catch -1;
    if (fd < 0) return error.Io;
    defer os.close(fd);
    try sidecar_module.writeAll(fd, bytes, 0);
}

/// The source's envelope sequence: ordinary changes on main and on several
/// members, a bind, growth, shrink (VACUUM), an unbind and a slot reuse;
/// with `large`, then five more binds to 8 members, and a commit of rows of
/// three pages each on all of them.
pub const steps = small_steps ++ if (large) large_steps else [0]Step{};

const big_row = "insert into t(v) values (randomblob(9000))";
const large_steps = [_]Step{
    .{ .bind = .{ 1, 11 }, .sql = &.{ .{ 0, big_row }, .{ 1, big_row } } },
    .{ .bind = .{ 2, 12 }, .sql = &.{ .{ 2, big_row }, .{ 5, big_row } } },
    .{ .bind = .{ 4, 13 }, .sql = &.{ .{ 3, big_row }, .{ 4, big_row } } },
    .{ .bind = .{ 6, 14 }, .sql = &.{.{ 6, big_row }} },
    .{ .bind = .{ 7, 15 }, .sql = &.{ .{ 7, big_row }, .{ 0, "delete from t where k = 1" } } },
    .{ .sql = &.{ .{ 0, big_row }, .{ 1, big_row }, .{ 2, big_row }, .{ 3, big_row }, .{ 4, big_row }, .{ 5, big_row }, .{ 6, big_row }, .{ 7, big_row } } },
};

const small_steps = [_]Step{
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
pub const bootstrap_k = 2;

pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    dir: []u8,
    main: [:0]u8,
    /// A bootstrap of cut `bootstrap_k` (`Source.writeBootstrap`).
    bootstrap: [:0]u8,
    source: Source,
    envelopes: [steps.len][]u8,
    /// Each step's source images, by slot (null: not a member).
    expected: [steps.len][32]?[]u8,
    /// Each step's incarnation, by slot.
    incarnations: [steps.len][32]u64,
    /// The standby's apply record and main image at k = 0.
    initial: sidecar_module.Record,
    initial_main: []u8,

    pub fn init(fixture: *Fixture) !void {
        const a = testing.allocator;
        fixture.tmp = testing.tmpDir(.{});
        fixture.dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{fixture.tmp.sub_path});
        fixture.main = try std.fmt.allocPrintSentinel(a, "{s}/standby.zova", .{fixture.dir}, 0);
        fixture.bootstrap = try std.fmt.allocPrintSentinel(a, "{s}/bootstrap", .{fixture.dir}, 0);
        fixture.source = .{ .allocator = a, .dir = fixture.dir };
        try fixture.source.add(0, 1);
        try fixture.source.run(0, "insert into t(v) values ('initial')");
        fixture.initial = try fixture.source.initialRecord();
        fixture.initial_main = try a.dupe(u8, fixture.source.memberAt(0).image);
        try fixture.createStandby(fixture.main);
        for (steps, 0..) |step, i| {
            if (step.unbind) |slot| fixture.source.remove(slot);
            if (step.bind) |b| try fixture.source.add(b[0], b[1]);
            for (step.sql) |s| try fixture.source.run(s[0], s[1]);
            fixture.envelopes[i] = try fixture.source.cut();
            fixture.expected[i] = @splat(null);
            fixture.incarnations[i] = @splat(0);
            for (fixture.source.members.items) |m| {
                fixture.expected[i][m.slot] = try a.dupe(u8, m.image);
                fixture.incarnations[i][m.slot] = m.incarnation;
            }
            if (i + 1 == bootstrap_k) try fixture.source.writeBootstrap(fixture.bootstrap);
        }
    }

    pub fn deinit(fixture: *Fixture) void {
        const a = testing.allocator;
        a.free(fixture.initial_main);
        for (fixture.envelopes) |bytes| a.free(bytes);
        for (fixture.expected) |images| for (images) |image| if (image) |bytes| a.free(bytes);
        fixture.source.deinit();
        a.free(fixture.main);
        a.free(fixture.bootstrap);
        a.free(fixture.dir);
        fixture.tmp.cleanup();
    }

    /// A standby at `main` at k = 0 (main's initial image).
    pub fn createStandby(fixture: *Fixture, main: [:0]const u8) !void {
        try writeFile(main, fixture.initial_main);
        try standby.writeStandbyNode(main, fixture.initial.history_id);
        try sidecar_module.Sidecar.create(main, &fixture.initial);
    }

    /// Close the source's connections, so that none is open across a fork.
    pub fn closeSource(fixture: *Fixture) void {
        for (fixture.source.members.items) |*m| {
            _ = c.sqlite3_close(m.db);
            m.db = null;
        }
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

    pub fn expectFilesOf(fixture: *Fixture, main: [:0]const u8, index: usize) !void {
        for (fixture.expected[index], 0..) |maybe, slot| {
            const want = maybe orelse continue;
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = try standby.memberPath(&buffer, main, @intCast(slot), fixture.incarnations[index][slot]);
            try expectImage(want, path);
        }
    }
};

/// The file at `path` holds `want`, except page 1 bytes 24-27 and 92-99
/// (P-R7).
pub fn expectImage(want: []const u8, path: [:0]const u8) !void {
    const a = testing.allocator;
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

/// Apply with `max` and expect what it applied and that it read only
/// `envelopes`, or with `failed` that it fails with that error at the last.
fn expectApply(applier: *standby.Applier, max: usize, envelopes: []const []const u8, failed: ?anyerror) !void {
    var cost: u64 = 0;
    for (envelopes) |bytes| cost += format.segment_header_len + format.declared_len_end + bytes.len;
    const before = sidecar_module.test_store_reads;
    if (failed) |err| {
        try testing.expectError(err, applier.apply(max));
    } else try testing.expectEqual(envelopes.len, try applier.apply(max));
    try testing.expectEqual(cost, sidecar_module.test_store_reads.bytes - before.bytes);
    try testing.expectEqual(before.passed, sidecar_module.test_store_reads.passed);
}

test "#946 each apply reads its own envelope, with failed applies, failed receives and opens between them" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    const a = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // One envelope a segment, a few, all in one.
    for ([_]u64{ 1, 30_000, sidecar_module.default_segment_limit }, 0..) |limit, i| {
        const main = try std.fmt.allocPrintSentinel(a, "{s}/limit{d}.zova", .{ fixture.dir, i }, 0);
        defer a.free(main);
        try fixture.createStandby(main);
        var applier = try standby.Applier.open(a, main, .{});
        defer applier.close();
        applier.sidecar.segment_limit = limit;
        // A receive that fails has stored its envelope or not; a second one
        // after the next open says so.
        for (fixture.envelopes, 1..) |bytes, k| {
            if (k == 3) {
                applier.sidecar.fail_after = .envelope_written;
                try testing.expectError(error.Io, applier.receive(bytes));
                applier.close();
                // The open applies the first two.
                applier = try standby.Applier.open(a, main, .{});
                applier.sidecar.segment_limit = limit;
                try testing.expectEqual(@as(u64, 3), applier.appliedPosition().k);
                try testing.expect(!try applier.receive(bytes));
            } else try testing.expect(try applier.receive(bytes));
        }
        for (fixture.envelopes[3..], 4..) |bytes, k| {
            if (k % 2 == 0) {
                applier.fail_at = .{ .point = .before_commit, .k = k };
                try expectApply(&applier, 0, &.{bytes}, error.Io);
                applier.fail_at = null;
            }
            try expectApply(&applier, 1, &.{bytes}, null);
        }
        try testing.expectEqual(@as(usize, 0), try applier.apply(0));
    }
    for (0..3) |i| {
        const main = try std.fmt.allocPrintSentinel(a, "{s}/limit{d}.zova", .{ fixture.dir, i }, 0);
        defer a.free(main);
        try fixture.expectFilesOf(main, steps.len - 1);
    }
}

test "#946 a redo that stops in a backlog, a damaged envelope and the applies after them read no other envelope" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    const a = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    {
        var applier = try standby.Applier.open(a, fixture.main, .{});
        defer applier.close();
        try fixture.receiveAll(&applier);
        try expectApply(&applier, 2, fixture.envelopes[0..2], null);
    }
    const passed = sidecar_module.test_store_reads.passed;
    var applier = try standby.Applier.open(a, fixture.main, .{ .redo_max = 1 });
    defer applier.close();
    try testing.expectEqual(passed, sidecar_module.test_store_reads.passed);
    try testing.expectEqual(@as(u64, 3), applier.appliedPosition().k);
    try expectApply(&applier, 1, fixture.envelopes[3..4], null);

    // Envelope 5 is damaged, and valid envelopes follow it.
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const segment = try std.fmt.bufPrintSentinel(&buffer, "{s}-standby/envelopes/{d:0>20}.seg", .{ fixture.main, 1 }, 0);
    const stored = try readFile(a, segment);
    defer a.free(stored);
    const damaged = try a.dupe(u8, stored);
    defer a.free(damaged);
    var at: usize = format.segment_header_len;
    for (fixture.envelopes[0..4]) |bytes| at += bytes.len;
    damaged[at + fixture.envelopes[4].len - 10] ^= 1;
    try writeFile(segment, damaged);
    for (0..2) |_| {
        try expectApply(&applier, 0, fixture.envelopes[4..5], error.ReplicationNeedsBootstrap);
        try testing.expectEqual(@as(u64, 4), applier.appliedPosition().k);
    }
    try writeFile(segment, stored);
    try expectApply(&applier, 0, fixture.envelopes[4..], null);
    try testing.expectEqual(@as(u64, steps.len), applier.appliedPosition().k);
    applier.close();
    applier = try standby.Applier.open(a, fixture.main, .{});
    try fixture.expectFilesAt(steps.len - 1);
}

test "redo: an open that fails after a bind's map record frees the map once, with any number of stores" {
    if (!cwal_set.available) return error.SkipZigTest;
    const a = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    {
        var applier = try standby.Applier.open(a, fixture.main, .{});
        defer applier.close();
        try fixture.receiveAll(&applier);
    }
    // The map starts empty, and redo of the earlier envelopes adds to it.
    var k: u64 = steps.len;
    try testing.expectError(error.Io, standby.Applier.open(a, fixture.main, .{ .fail_at = .{ .point = .before_commit, .k = k } }));
    // One more store each time, so that one record finds the list full.
    for (8..18) |slot| {
        try fixture.source.add(@intCast(slot), 100 + slot);
        const envelope = try fixture.source.cut();
        defer a.free(envelope);
        {
            var applier = try standby.Applier.open(a, fixture.main, .{});
            defer applier.close();
            try testing.expectEqual(k, applier.appliedPosition().k);
            try testing.expect(try applier.receive(envelope));
        }
        k += 1;
        try testing.expectError(error.Io, standby.Applier.open(a, fixture.main, .{ .fail_at = .{ .point = .before_commit, .k = k } }));
    }
    var applier = try standby.Applier.open(a, fixture.main, .{});
    defer applier.close();
    try testing.expectEqual(k, applier.appliedPosition().k);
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

test "readPositions: a standby's positions read while its handle has it open, and null for a set that is not a standby" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const main = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/read.zova", .{fixture.dir}, 0);
    defer testing.allocator.free(main);
    try testing.expectEqual(@as(?replication.Positions, null), try replication.Standby.readPositions(testing.allocator, main));
    try replication.Standby.create(main, fixture.bootstrap);
    var read = (try replication.Standby.readPositions(testing.allocator, main)).?;
    try testing.expectEqualSlices(u8, &history, &read.received.history_id);
    try testing.expectEqualSlices(u8, &history, &read.applied.history_id);
    try testing.expectEqual(@as(u64, bootstrap_k), read.received.k);
    try testing.expectEqual(@as(u64, bootstrap_k), read.applied.k);
    {
        var handle = try replication.Standby.open(testing.allocator, main);
        defer handle.close();
        for (fixture.envelopes[bootstrap_k..]) |bytes| try handle.receive(bytes);
        // Received but not applied, while the handle holds the standby.
        read = (try replication.Standby.readPositions(testing.allocator, main)).?;
        try testing.expectEqual(@as(u64, steps.len), read.received.k);
        try testing.expectEqual(@as(u64, bootstrap_k), read.applied.k);
        try testing.expectEqual(@as(usize, 1), try handle.apply(1));
        read = (try replication.Standby.readPositions(testing.allocator, main)).?;
        try testing.expectEqual(@as(u64, steps.len), read.received.k);
        try testing.expectEqual(@as(u64, bootstrap_k + 1), read.applied.k);
        _ = try handle.apply(0);
    }
    read = (try replication.Standby.readPositions(testing.allocator, main)).?;
    try testing.expectEqual(@as(u64, steps.len), read.received.k);
    try testing.expectEqual(@as(u64, steps.len), read.applied.k);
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

/// A Zova CWAL source: main and its bound stores, cut into envelopes from
/// their images while no handle has the set open.
pub const ZovaSource = struct {
    source: Source,
    main: [:0]u8,
    /// Full-width incarnations (#406), as a source mints them: the first
    /// store gets UINT64_MAX, each next one the number below.
    next_incarnation: u64 = std.math.maxInt(u64),

    fn init(source: *ZovaSource, dir: []const u8) !void {
        const a = testing.allocator;
        source.* = .{ .source = .{ .allocator = a, .dir = dir }, .main = try std.fmt.allocPrintSentinel(a, "{s}/source.zova", .{dir}, 0) };
        var db = try Database.create(source.main);
        defer db.deinit();
        try testing.expect(db.cwal_conn != null);
        try source.source.addFile(0, 1, source.main);
    }

    fn deinit(source: *ZovaSource) void {
        source.source.deinit();
        testing.allocator.free(source.main);
    }

    fn storePath(source: *ZovaSource, buffer: []u8, name: []const u8) ![:0]u8 {
        return std.fmt.bufPrintSentinel(buffer, "{s}/{s}.zova", .{ source.source.dir, name }, 0);
    }

    /// Create vector store `name`, bind it and give it collection `name`
    /// with one vector.
    pub fn bind(source: *ZovaSource, name: []const u8) !void {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try source.storePath(&buffer, name);
        try zova.createVectorStore(path);
        var db = try Database.open(source.main);
        defer db.deinit();
        try db.bindNamedStore(.vector, name, path);
        const view = try (try db.storeView(.vector, name)).vectors();
        try view.createVectorCollection(name, .{ .dimensions = 2, .metric = .l2 });
        try view.putVector(name, "a", .{ .f32 = &.{ 1, 2 } });
        try source.syncMembers(&db);
    }

    pub fn unbind(source: *ZovaSource, name: []const u8) !void {
        var db = try Database.open(source.main);
        defer db.deinit();
        try db.unbindNamedStore(.vector, name);
        try source.syncMembers(&db);
    }

    /// Make the source's members the bound rows: a new row (or a slot with
    /// another path) gets a new incarnation.
    fn syncMembers(source: *ZovaSource, db: *Database) !void {
        var paths: [32]?[]u8 = @splat(null);
        defer for (paths) |p| if (p) |bytes| testing.allocator.free(bytes);
        {
            var stmt = try db.sqlite_db.prepare("select slot, path from main._zova_bound_stores");
            defer stmt.deinit();
            while (try stmt.step() == .row) paths[@intCast(stmt.columnInt64(0))] = try testing.allocator.dupe(u8, stmt.columnText(1));
        }
        var slot: u32 = 1;
        while (slot < paths.len) : (slot += 1) {
            const current = for (source.source.members.items) |m| {
                if (m.slot == slot) break m.path;
            } else null;
            if (current) |path| {
                if (paths[slot]) |want| if (std.mem.eql(u8, path, want)) continue;
                source.source.remove(slot);
            }
            if (paths[slot]) |want| {
                try source.source.addFile(slot, source.next_incarnation, want);
                source.next_incarnation -= 1;
            }
        }
    }

    /// The next envelope. Every handle is closed, so the files are
    /// checkpointed.
    pub fn cut(source: *ZovaSource) ![]u8 {
        for (source.source.members.items) |m| {
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const wal = try std.fmt.bufPrintSentinel(&buffer, "{s}-wal", .{m.path}, 0);
            const bytes = readFile(testing.allocator, wal) catch |err| switch (err) {
                error.Io => continue,
                else => return err,
            };
            defer testing.allocator.free(bytes);
            try testing.expectEqual(@as(usize, 0), bytes.len);
        }
        const bytes = try source.source.cut();
        for (source.source.members.items) |m| {
            // The fixture cuts 4096-byte pages: Zova's page size.
            try testing.expectEqual(@as(u16, page_size), std.mem.readInt(u16, m.image[16..18], .big));
        }
        return bytes;
    }
};

/// A standby of a Zova source bound to store `one` (and `two` with `two`),
/// created from a bootstrap of the source's first cut.
pub const ZovaStandby = struct {
    tmp: std.testing.TmpDir,
    dir: []u8,
    main: [:0]u8,
    source: ZovaSource,

    pub fn init(standby_fixture: *ZovaStandby, two: bool) !void {
        const a = testing.allocator;
        standby_fixture.tmp = testing.tmpDir(.{});
        standby_fixture.dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{standby_fixture.tmp.sub_path});
        standby_fixture.main = try std.fmt.allocPrintSentinel(a, "{s}/standby.zova", .{standby_fixture.dir}, 0);
        try standby_fixture.source.init(standby_fixture.dir);
        try standby_fixture.source.bind("one");
        if (two) try standby_fixture.source.bind("two");
        a.free(try standby_fixture.source.cut());
        const bootstrap = try std.fmt.allocPrintSentinel(a, "{s}/bootstrap", .{standby_fixture.dir}, 0);
        defer a.free(bootstrap);
        try standby_fixture.source.source.writeBootstrap(bootstrap);
        try replication.Standby.create(standby_fixture.main, bootstrap);
    }

    pub fn deinit(standby_fixture: *ZovaStandby) void {
        const a = testing.allocator;
        standby_fixture.source.deinit();
        a.free(standby_fixture.main);
        a.free(standby_fixture.dir);
        standby_fixture.tmp.cleanup();
    }

    /// Cut the source's next envelope and apply it on the standby.
    fn ship(standby_fixture: *ZovaStandby) !void {
        const bytes = try standby_fixture.source.cut();
        defer testing.allocator.free(bytes);
        var handle = try replication.Standby.open(testing.allocator, standby_fixture.main);
        defer handle.close();
        try handle.receive(bytes);
        try testing.expectEqual(@as(usize, 1), try handle.apply(0));
    }
};

fn storeCount(db: *Database) !usize {
    var list = try db.listStores(testing.allocator);
    defer list.deinit(testing.allocator);
    return list.items.len;
}

fn queryInt(db: *Database, sql: [:0]const u8) !i64 {
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

/// How many attached files are standby member files; every attached file
/// is the standby's main or one of them.
fn memberFiles(db: *Database, main: []const u8) !i64 {
    var stmt = try db.sqlite_db.prepare("select name, file from pragma_database_list where name <> 'temp'");
    defer stmt.deinit();
    var count: i64 = 0;
    while (try stmt.step() == .row) {
        const file = stmt.columnText(1);
        if (std.mem.eql(u8, stmt.columnText(0), "main")) {
            try testing.expect(std.mem.endsWith(u8, file, std.fs.path.basename(main)));
            continue;
        }
        const sep = std.fs.path.sep_str;
        try testing.expect(std.mem.indexOf(u8, file, sidecar_module.dir_suffix ++ sep ++ standby.members_name ++ sep) != null);
        count += 1;
    }
    return count;
}

fn hasCollection(db: *Database, store: []const u8) !bool {
    return (try (try db.storeView(.vector, store)).vectors()).hasVectorCollection(store);
}

test "a read-only open of a Zova standby reads its stores and follows a bind, an unbind and a slot reuse" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();

    var reader = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    defer reader.deinit();
    try testing.expectEqual(@as(usize, 1), try storeCount(&reader));
    try testing.expect(try hasCollection(&reader, "one"));
    try testing.expectEqual(@as(i64, 1), try memberFiles(&reader, fixture.main));

    // A bind: the open reader sees the new store at its next transaction.
    try fixture.source.bind("two");
    try fixture.ship();
    try testing.expectEqual(@as(usize, 2), try storeCount(&reader));
    try testing.expect(try hasCollection(&reader, "two"));
    try testing.expectEqual(@as(i64, 2), try memberFiles(&reader, fixture.main));
    const two_slot = try queryInt(&reader, "select slot from main._zova_bound_stores where name = 'two'");

    // An unbind.
    try fixture.source.unbind("two");
    try fixture.ship();
    try testing.expectEqual(@as(usize, 1), try storeCount(&reader));
    try testing.expectError(error.BoundStoreNotFound, reader.storeView(.vector, "two"));
    try testing.expectEqual(@as(i64, 1), try memberFiles(&reader, fixture.main));

    // A new store in the freed slot: a new incarnation, a new file.
    try fixture.source.bind("three");
    try testing.expectEqual(two_slot, try queryInt(&reader, "select max(slot) from main._zova_bound_stores") + 1);
    try fixture.ship();
    try testing.expectEqual(two_slot, try queryInt(&reader, "select slot from main._zova_bound_stores where name = 'three'"));
    try testing.expect(try hasCollection(&reader, "three"));
    try testing.expect(try hasCollection(&reader, "one"));
    try testing.expectEqual(@as(i64, 2), try memberFiles(&reader, fixture.main));

    // A second read-only open sees the same set.
    var second = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    defer second.deinit();
    try testing.expectEqual(@as(usize, 2), try storeCount(&second));
    try testing.expect(try hasCollection(&second, "three"));
}

/// The cross-process reader: it holds a transaction across the parent's
/// apply of an unbind, then sees it at its next one.
fn readerChild(main: [:0]const u8) !void {
    var byte: [1]u8 = undefined;
    try test_child.parent.receive(&byte);
    var reader = try Database.openWithOptions(main, .{ .read_only = true });
    defer reader.deinit();
    if (try storeCount(&reader) != 2) return error.Before;
    var schema_buffer: [64]u8 = undefined;
    var sql_buffer: [256]u8 = undefined;
    const two = try std.fmt.bufPrintSentinel(&sql_buffer, "select count(*) from \"{s}\".sqlite_master", .{try schemaOf(&reader, &schema_buffer, "two")}, 0);
    try reader.exec("begin");
    if (try queryInt(&reader, "select count(*) from main._zova_bound_stores") != 2) return error.Before;
    if (try memberFiles(&reader, main) != 2) return error.Before;
    try test_child.parent.send("1");
    try test_child.parent.receive(&byte);
    // The envelope is applied: inside its transaction the reader keeps
    // both members and their data.
    if (try queryInt(&reader, "select count(*) from main._zova_bound_stores") != 2) return error.During;
    if (try memberFiles(&reader, main) != 2) return error.During;
    if (try queryInt(&reader, two) == 0) return error.During;
    try reader.exec("commit");
    // Its next transaction has the new membership.
    if (try queryInt(&reader, "select count(*) from main._zova_bound_stores") != 1) return error.After;
    if (try storeCount(&reader) != 1) return error.After;
    if (try memberFiles(&reader, main) != 1) return error.After;
    if (!try hasCollection(&reader, "one")) return error.After;
}

fn schemaOf(db: *Database, buffer: []u8, name: []const u8) ![]const u8 {
    var list = try db.listStores(testing.allocator);
    defer list.deinit(testing.allocator);
    for (list.items) |*info| {
        if (std.mem.eql(u8, info.name, name)) return std.fmt.bufPrint(buffer, "{s}", .{info.schema().sqliteName()});
    }
    return error.NotFound;
}

test "a reader in another process keeps its members across an applied unbind until its next transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    try fixture.source.unbind("two");

    var child = try cwal_child.spawn(readerChild, .{fixture.main}, .{});
    defer child.kill();
    try child.send("g");
    var byte: [1]u8 = undefined;
    try child.receive(&byte);
    // The child is inside its transaction: apply the unbind.
    try fixture.ship();
    try child.send("g");
    try child.finish();

    // In this process too, a new reader has the new membership.
    var reader = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    defer reader.deinit();
    try testing.expectEqual(@as(usize, 1), try storeCount(&reader));
}

test "a read-only open completes an interrupted apply and leaves later received envelopes unapplied" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const a = testing.allocator;
    try fixture.source.bind("two");
    const bind = try fixture.source.cut();
    defer a.free(bind);
    try fixture.source.unbind("two");
    const unbind = try fixture.source.cut();
    defer a.free(unbind);
    {
        // The bind is committed, its apply record is not written.
        var applier = try standby.Applier.open(a, fixture.main, .{});
        defer applier.close();
        _ = try applier.receive(bind);
        _ = try applier.receive(unbind);
        applier.fail_at = .{ .point = .after_commit, .k = 2 };
        try testing.expectError(error.Io, applier.apply(0));
    }
    {
        var reader = try Database.openWithOptions(fixture.main, .{ .read_only = true });
        defer reader.deinit();
        try testing.expectEqual(@as(usize, 2), try storeCount(&reader));
        try testing.expect(try hasCollection(&reader, "two"));
    }
    // The reader applied only the bind; the standby's own open applies the
    // rest.
    try testing.expectEqual(@as(u64, 2), (try sidecar_module.readRecord(fixture.main)).k);
    var handle = try replication.Standby.open(a, fixture.main);
    defer handle.close();
    try testing.expectEqual(@as(u64, 3), handle.positions().applied.k);
}

/// The file of the standby's store in `slot`. A `ZovaSource` counts its
/// incarnations down from the largest.
fn memberFile(buffer: *[std.Io.Dir.max_path_bytes]u8, main: []const u8, slot: u8) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/" ++ standby.members_name ++ "/{d}-{d}.zova", .{ main, slot, std.math.maxInt(u64) - @as(u64, slot - 1) }, 0);
}

/// `result` is the refusal of a standby whose store file `file` is missing.
fn expectMissingFile(result: anytype, file: []const u8) !void {
    try testing.expectError(error.NotZovaDatabase, result);
    const detail = filesystem.takeDetail(error.NotZovaDatabase) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, detail, std.fs.path.basename(file)) != null);
    try testing.expect(std.mem.indexOf(u8, detail, "create this standby again") != null);
}

fn plantMissing() void {
    cwal.missing.buf[0..5].* = "older".*;
    cwal.missing.len = 5;
    cwal.missing_schema.len = 0;
}

test "#811 a standby names its missing store file, to its own handle and to a reader, and works once it is back" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ true, false }) |beside| {
        // Windows does not rename a file that a handle has open.
        if (beside and builtin.os.tag == .windows) continue;
        errdefer std.debug.print("#811 beside a reader: {}\n", .{beside});
        var fixture: ZovaStandby = undefined;
        try fixture.init(false);
        defer fixture.deinit();
        var buffers: [4][std.Io.Dir.max_path_bytes]u8 = undefined;
        const file = try memberFile(&buffers[0], fixture.main, 1);
        const away = try suffixed(&buffers[1], fixture.main, "-away");
        const own = try suffixed(&buffers[2], file, "-cwal-own");
        const mgate = try suffixed(&buffers[3], file, "-cwal-mgate");

        var reader: ?Database = if (beside) try Database.openWithOptions(fixture.main, .{ .read_only = true }) else null;
        defer if (reader) |*db| db.deinit();
        const cwd = std.Io.Dir.cwd();
        try cwd.rename(file, cwd, away, testing.io);
        if (!beside) for ([_][:0]const u8{ own, mgate }) |lock| cwd.deleteFile(testing.io, lock) catch |err| if (err != error.FileNotFound) return err;
        try expectMissingFile(replication.Standby.open(testing.allocator, fixture.main), file);
        try expectMissingFile(Database.openWithOptions(fixture.main, .{ .read_only = true }), file);
        try testing.expect(!pathExists(file));
        // Nothing is made for a store that is not there.
        if (!beside) for ([_][:0]const u8{ own, mgate }) |lock| try testing.expect(!pathExists(lock));

        try cwd.rename(away, cwd, file, testing.io);
        try sourcePut(&fixture, "one", "b");
        try fixture.ship();
        var db = try Database.openWithOptions(fixture.main, .{ .read_only = true });
        defer db.deinit();
        try testing.expect(try hasVector(&db, "one", "b"));
    }
}

fn interruptStatement(_: ?*anyopaque) callconv(.c) c_int {
    return 1;
}

test "#811 an error after a missing store file is not reported as that store's" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    // Another database: a SQLite error of its own at a begin.
    var other = try Database.open(fixture.source.main);
    defer other.deinit();
    const handle = other.sqlite_db.handle;
    c.sqlite3_progress_handler(@ptrCast(handle), 1, interruptStatement, null);
    const alone = if (other.begin()) |_| return error.TestUnexpectedResult else |err| err;
    c.sqlite3_progress_handler(@ptrCast(handle), 0, null, null);
    try testing.expect(alone != error.CantOpen and alone != error.NotZovaDatabase and alone != error.Busy);

    var buffers: [2][std.Io.Dir.max_path_bytes]u8 = undefined;
    const file = try memberFile(&buffers[0], fixture.main, 1);
    const cwd = std.Io.Dir.cwd();
    try cwd.rename(file, cwd, try suffixed(&buffers[1], fixture.main, "-away"), testing.io);
    try testing.expectError(error.NotZovaDatabase, replication.Standby.open(testing.allocator, fixture.main));
    c.sqlite3_progress_handler(@ptrCast(handle), 1, interruptStatement, null);
    const after = other.begin();
    c.sqlite3_progress_handler(@ptrCast(handle), 0, null, null);
    try testing.expectError(alone, after);
    try testing.expect(std.mem.indexOf(u8, other.sqlite_db.errorMessage(), std.fs.path.basename(file)) == null);
    try other.begin();
    try other.rollback();

    // One that nobody took: an open and a membership change forget it.
    if (cwal.hooks) {
        plantMissing();
        cwal.fault.mutate = "old-missing-kept";
        defer cwal.fault.mutate = "";
        var kept = try Database.open(fixture.source.main);
        defer kept.deinit();
        try testing.expect(cwal.missing.take() != null);
    }
    plantMissing();
    var second = try Database.open(fixture.source.main);
    defer second.deinit();
    try testing.expect(cwal.missing.take() == null);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const two = try fixture.source.storePath(&buffer, "two");
    try zova.createVectorStore(two);
    try second.bindNamedStore(.vector, "two", two);
    plantMissing();
    try other.begin();
    try other.rollback();
    try testing.expect(cwal.missing.take() == null);
}

/// Moves the store file that an apply just wrote away before SQLite opens it.
const FileGone = struct {
    var file: [:0]const u8 = "";
    var away: [:0]const u8 = "";
    var moved = false;

    fn hit(name: []const u8) void {
        if (moved or !std.mem.eql(u8, name, "attach-checked")) return;
        moved = true;
        const cwd = std.Io.Dir.cwd();
        cwd.rename(file, cwd, away, testing.io) catch @panic("rename");
    }
};

test "#811 a standby's store file that goes away during the apply of its bind is named, and the apply runs once it is back" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    var fixture: ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.source.bind("two");
    const bytes = try fixture.source.cut();
    defer testing.allocator.free(bytes);
    var buffers: [2][std.Io.Dir.max_path_bytes]u8 = undefined;
    FileGone.file = try memberFile(&buffers[0], fixture.main, 2);
    FileGone.away = try suffixed(&buffers[1], fixture.main, "-away");
    FileGone.moved = false;
    {
        var handle = try replication.Standby.open(testing.allocator, fixture.main);
        defer handle.close();
        try handle.receive(bytes);
        cwal.test_delay.point_hook = FileGone.hit;
        defer cwal.test_delay.point_hook = null;
        try expectMissingFile(handle.apply(0), FileGone.file);
        try testing.expect(FileGone.moved);
    }
    // The open's redo applies the envelope, whose store the map lists now.
    try expectMissingFile(replication.Standby.open(testing.allocator, fixture.main), FileGone.file);
    const cwd = std.Io.Dir.cwd();
    try cwd.rename(FileGone.away, cwd, FileGone.file, testing.io);
    {
        var handle = try replication.Standby.open(testing.allocator, fixture.main);
        defer handle.close();
        try testing.expectEqual(@as(u64, 2), handle.positions().applied.k);
    }
    var db = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    defer db.deinit();
    try testing.expect(try hasCollection(&db, "two"));
}

// ---------------------------------------------------------------------------
// Promotion (#365)
// ---------------------------------------------------------------------------

/// Put vector `key` into store `name`'s collection on the source.
pub fn sourcePut(fixture: *ZovaStandby, name: []const u8, key: []const u8) !void {
    var db = try Database.open(fixture.source.main);
    defer db.deinit();
    const view = try (try db.storeView(.vector, name)).vectors();
    try view.putVector(name, key, .{ .f32 = &.{ 3, 4 } });
}

fn hasVector(db: *Database, store: []const u8, key: []const u8) !bool {
    const view = try (try db.storeView(.vector, store)).vectors();
    return view.hasVector(store, key);
}

fn suffixed(buffer: []u8, main: []const u8, suffix: []const u8) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buffer, "{s}{s}", .{ main, suffix }, 0);
}

fn pathExists(path: [:0]const u8) bool {
    return os.exists(path);
}

/// The marker number in store `name`'s marker row (`main` for main).
pub fn markerTxn(db: *Database, name: []const u8) !i64 {
    var schema_buffer: [64]u8 = undefined;
    const schema = if (std.mem.eql(u8, name, "main")) "main" else try schemaOf(db, &schema_buffer, name);
    var sql_buffer: [128]u8 = undefined;
    const sql = try std.fmt.bufPrintSentinel(&sql_buffer, "select txn from \"{s}\"._zova_cwal_marker where k = 0", .{schema}, 0);
    return queryInt(db, sql);
}

/// The path main's binding row gives store `name`.
pub fn storeRowPath(db: *Database, buffer: []u8, name: []const u8) ![]const u8 {
    var stmt = try db.sqlite_db.prepare("select path from main._zova_bound_stores where name = ?1");
    defer stmt.deinit();
    try stmt.bindText(1, name);
    try testing.expect(try stmt.step() == .row);
    return std.fmt.bufPrint(buffer, "{s}", .{stmt.columnText(0)});
}

/// Check a promoted standby of `ZovaStandby.init(true)`: an ordinary
/// read-write set whose stores are its own files, with every vector the
/// source had at its last cut.
pub fn expectPromoted(fixture: *ZovaStandby, vectors: []const [2][]const u8) !void {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expect(!pathExists(try suffixed(&buffer, fixture.main, sidecar_module.dir_suffix)));
    try testing.expect(pathExists(try suffixed(&buffer, fixture.main, standby.promoted_dir_suffix)));
    try testing.expectError(error.ReplicationNeedsBootstrap, replication.Standby.open(testing.allocator, fixture.main));

    var db = try Database.open(fixture.main);
    defer db.deinit();
    try testing.expect(db.cwal_conn != null);
    try testing.expect(!db.replicationEnabled());
    try testing.expectEqual(@as(usize, 2), try storeCount(&db));
    for (vectors) |v| try testing.expect(try hasVector(&db, v[0], v[1]));
    // Every attached store is a file in `<main>-stores/members/`, and its
    // row names it.
    var resolved: os.PathBuf = undefined;
    const real_main = os.realPath(fixture.main, &resolved).?;
    const prefix = try std.fmt.bufPrint(&buffer, "{s}" ++ standby.promoted_dir_suffix ++ "/" ++ standby.members_name ++ "/", .{real_main});
    var stmt = try db.sqlite_db.prepare("select name, file from pragma_database_list where name not in ('main', 'temp')");
    defer stmt.deinit();
    var attached: usize = 0;
    while (try stmt.step() == .row) {
        try testing.expect(test_support.testingPathStartsWith(stmt.columnText(1), prefix));
        attached += 1;
    }
    try testing.expectEqual(@as(usize, 2), attached);
    for ([_][]const u8{ "one", "two" }) |name| {
        var row_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try testing.expect(test_support.testingPathStartsWith(try storeRowPath(&db, &row_buffer, name), prefix));
    }
    try db.exec("pragma main.quick_check");
}

/// A cross-file commit on the promoted set (main and store `one`), then a
/// commit on store `two` alone.
pub fn writePromoted(db: *Database) !void {
    try db.exec("create table if not exists promoted(x)");
    try db.begin();
    try db.sqlite_db.exec("insert into promoted values (1)");
    const one = try (try db.storeView(.vector, "one")).vectors();
    try one.putVector("one", "after", .{ .f32 = &.{ 5, 6 } });
    try db.commit();
    const two = try (try db.storeView(.vector, "two")).vectors();
    try two.putVector("two", "after", .{ .f32 = &.{ 7, 8 } });
}

test "promotion: a standby with a received envelope applies it and becomes a writable set on its own files" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    const a = testing.allocator;
    try sourcePut(&fixture, "one", "b");
    const bytes = try fixture.source.cut();
    defer a.free(bytes);
    {
        var handle = try replication.Standby.open(a, fixture.main);
        try handle.receive(bytes);
        const received = handle.positions().received;
        try testing.expect(handle.positions().applied.k < received.k);
        // The promoted cut is the last received one, applied.
        try testing.expectEqual(received, try handle.promote());
    }
    try expectPromoted(&fixture, &.{ .{ "one", "a" }, .{ "one", "b" }, .{ "two", "a" } });

    // The set is writable, and its stores are not the source's.
    {
        var db = try Database.open(fixture.main);
        defer db.deinit();
        try writePromoted(&db);
    }
    var db = try Database.open(fixture.main);
    defer db.deinit();
    try testing.expect(try hasVector(&db, "one", "after"));
    try testing.expect(try hasVector(&db, "two", "after"));
    var source = try Database.open(fixture.source.main);
    defer source.deinit();
    try testing.expect(!try hasVector(&source, "one", "after"));
}

test "promotion: a cross-file commit of the promoted set takes a marker number above every source marker" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    {
        var handle = try replication.Standby.open(testing.allocator, fixture.main);
        _ = try handle.promote();
    }
    var db = try Database.open(fixture.main);
    defer db.deinit();
    const before = try markerTxn(&db, "two");
    try testing.expect(before > 0);
    try writePromoted(&db);
    // Store two's marker is the source's bind of two; main's is the
    // promoted set's cross-file commit, which must be newer.
    try testing.expectEqual(before, try markerTxn(&db, "two"));
    try testing.expect(try markerTxn(&db, "main") > before);
}

test "promotion waits for readers: Busy while one has the standby open, and nothing changes" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    const a = testing.allocator;
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    {
        var reader = try Database.openWithOptions(fixture.main, .{ .read_only = true });
        defer reader.deinit();
        var handle = try replication.Standby.open(a, fixture.main);
        try testing.expectError(error.Busy, handle.promote());
        try testing.expect(!standby.promoting(fixture.main));
        try testing.expect(!pathExists(try suffixed(&buffer, fixture.main, standby.promoted_dir_suffix)));
        try testing.expectEqual(@as(usize, 2), try storeCount(&reader));
    }
    // Still a standby that applies envelopes.
    try sourcePut(&fixture, "two", "b");
    try fixture.ship();
    var handle = try replication.Standby.open(a, fixture.main);
    _ = try handle.promote();
    try expectPromoted(&fixture, &.{ .{ "one", "a" }, .{ "two", "a" }, .{ "two", "b" } });
}

test "#946 a promotion that is Busy applies the backlog, and the same handle goes on receiving and applying" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    var fixture: ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    const a = testing.allocator;
    var envelopes: [5][]const u8 = undefined;
    var made: usize = 0;
    defer for (envelopes[0..made]) |bytes| a.free(bytes);
    for (&envelopes, [_][]const u8{ "b", "c", "d", "e", "f" }) |*bytes, key| {
        try sourcePut(&fixture, "one", key);
        bytes.* = try fixture.source.cut();
        made += 1;
    }
    var applier = try standby.Applier.open(a, fixture.main, .{});
    defer applier.close();
    const passed = sidecar_module.test_store_reads.passed;
    {
        var reader = try Database.openWithOptions(fixture.main, .{ .read_only = true });
        defer reader.deinit();
        for (envelopes[0..2]) |bytes| try testing.expect(try applier.receive(bytes));
        try testing.expectError(error.Busy, applier.promote());
        try testing.expectEqual(applier.receivedPosition(), applier.appliedPosition());
        for (envelopes[2..4]) |bytes| try testing.expect(try applier.receive(bytes));
        try expectApply(&applier, 1, envelopes[2..3], null);
    }
    try testing.expect(try applier.receive(envelopes[4]));
    _ = try applier.promote();
    try testing.expectEqual(passed, sidecar_module.test_store_reads.passed);
    try expectPromoted(&fixture, &.{ .{ "one", "a" }, .{ "one", "b" }, .{ "one", "f" }, .{ "two", "a" } });
}

test "promotion: a fenced standby takes no envelope and opens no reader until promote finishes; an existing -stores is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    const a = testing.allocator;
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;

    // `<main>-stores` exists: refused before anything changes.
    const stores = try suffixed(&buffer, fixture.main, standby.promoted_dir_suffix);
    try os.mkdir(stores.ptr);
    {
        var handle = try replication.Standby.open(a, fixture.main);
        try testing.expectError(error.DestinationExists, handle.promote());
    }
    try testing.expect(!standby.promoting(fixture.main));
    try os.rmdir(stores.ptr);

    // A promotion that fenced the standby and stopped (as a crash would).
    try sourcePut(&fixture, "one", "b");
    const bytes = try fixture.source.cut();
    defer a.free(bytes);
    var fence_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try writeFile(try std.fmt.bufPrintSentinel(&fence_buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/" ++ standby.fence_name, .{fixture.main}, 0), "");
    var applied: replication.Position = undefined;
    {
        var handle = try replication.Standby.open(a, fixture.main);
        defer handle.close();
        try testing.expectError(error.Misuse, handle.receive(bytes));
        try testing.expectError(error.Misuse, handle.apply(0));
        applied = handle.positions().applied;
    }
    try testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(fixture.main, .{ .read_only = true }));
    try testing.expectError(error.ReplicationStandby, Database.open(fixture.main));
    var handle = try replication.Standby.open(a, fixture.main);
    try testing.expectEqual(applied, try handle.promote());
    // The envelope the fence refused is not in the promoted set.
    try expectPromoted(&fixture, &.{ .{ "one", "a" }, .{ "two", "a" } });
    var db = try Database.open(fixture.main);
    defer db.deinit();
    try testing.expect(!try hasVector(&db, "one", "b"));
}

/// Another handle that comes while `promote` has closed the standby's files.
const Second = struct {
    var main: [:0]const u8 = "";
    var result: ?anyerror = null;

    fn openOnce(name: []const u8) void {
        if (!std.mem.eql(u8, name, "promote-released")) return;
        var handle = replication.Standby.open(testing.allocator, main) catch |err| {
            result = err;
            return;
        };
        handle.close();
    }
};

test "promotion: another handle is Busy while the first has closed the standby's files, and has none of them open then (#304, #804)" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    var fixture: ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    Second.main = fixture.main;
    Second.result = null;
    cwal.test_delay.point_hook = Second.openOnce;
    defer cwal.test_delay.point_hook = null;
    var handle = try replication.Standby.open(testing.allocator, fixture.main);
    _ = try handle.promote();
    try testing.expectEqual(error.Busy, Second.result orelse return error.HookNotReached);
    try expectPromoted(&fixture, &.{ .{ "one", "a" }, .{ "two", "a" } });
    var db = try Database.open(fixture.main);
    defer db.deinit();
    try writePromoted(&db);
}

/// Give the source's main the history id the envelopes carry, as a
/// replicating source's main holds once adopted, and ship it.
fn shipSourceHistory(fixture: *ZovaStandby) !void {
    {
        var raw = try sqlite.Database.open(fixture.source.main);
        defer raw.deinit();
        const id = replication_identity.format(&history);
        var stmt = try raw.prepare("insert or replace into _zova_meta(key, value) values ('" ++ replication_identity.meta_key ++ "', ?1)");
        defer stmt.deinit();
        try stmt.bindText(1, &id);
        try testing.expect(try stmt.step() == .done);
    }
    try fixture.ship();
}

test "promotion: a standby of a replicating source comes out with replication off; main keeps its history id; an enable mints a new one" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    const a = testing.allocator;
    try shipSourceHistory(&fixture);

    var handle = try replication.Standby.open(a, fixture.main);
    const promoted = try handle.promote();
    // The last applied position of the old history.
    try testing.expectEqualSlices(u8, &history, &promoted.history_id);

    // Promotion neither enables replication nor mints a history (#365),
    // and writes no member (#406): the node state carries the role, the
    // ended history and position, the marker floor and one override per
    // store, each with its path adoption pending.
    try testing.expectEqual(zova.CommitProtocolProbe.cwal2, try zova.classifyCommitProtocol(fixture.main));
    {
        const node = (try node_state.read(fixture.main)).?;
        try testing.expectEqual(node_state.Role.promoted, node.role);
        try testing.expect(node.current == null);
        try testing.expectEqualSlices(u8, &history, &node.ended.?.history_id);
        try testing.expectEqual(promoted.k, node.ended.?.k);
        try testing.expect(node.marker_floor > 0);
        try testing.expectEqual(@as(u8, 2), node.override_count);
        for (node.overrideSlice()) |*o| {
            try testing.expect(node.path_adoption_pending & (@as(u32, 1) << @intCast(o.slot)) != 0);
            // The source's full-width incarnation, in the record and the path.
            try testing.expect(o.incarnation > std.math.maxInt(u32));
            var suffix: [32]u8 = undefined;
            try testing.expect(std.mem.endsWith(u8, o.path(), try std.fmt.bufPrint(&suffix, "-{d}.zova", .{o.incarnation})));
            var want: [64]u8 = undefined;
            try testing.expect(std.mem.startsWith(u8, o.path(), try std.fmt.bufPrint(&want, "standby.zova" ++ standby.promoted_dir_suffix ++ "/" ++ standby.members_name ++ "/{d}-", .{o.slot})));
        }
    }
    var state_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expect(!pathExists(try suffixed(&state_buffer, fixture.main, "-repl")));
    // The first writer open adopts the paths into main's rows.
    try expectPromoted(&fixture, &.{ .{ "one", "a" }, .{ "two", "a" } });
    {
        const node = (try node_state.read(fixture.main)).?;
        try testing.expectEqual(@as(u8, 0), node.override_count);
        try testing.expectEqual(@as(u32, 0), node.path_adoption_pending);
    }
    var db = try Database.open(fixture.main);
    defer db.deinit();
    try testing.expectEqualSlices(u8, &history, &(try replication_identity.read(&db.sqlite_db)).?);

    // The caller's explicit enable mints the new history, with main's id
    // as its base until main adopts it.
    try db.enableReplication(.{});
    try testing.expect(db.replicationEnabled());
    const status = try db.replicationStatus(testing.allocator);
    try testing.expect(!std.mem.eql(u8, &history, &status.history_id));
    try testing.expect(!status.invalidated);
    try writePromoted(&db);
}

/// A file's bytes, or null when it does not exist.
fn fileBytes(path: []const u8) !?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), path, testing.allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

/// Promotion writes no member, main included (#406): main's file and WAL,
/// and every member's file and WAL, are the same bytes after a promotion
/// as before it (the members now under `<main>-stores/members/`). The
/// source's main holds a history id, which the promotion before #406
/// deleted in a main commit (mutation `promote-writes-main`).
pub fn checkPromotionWritesNoFile() !void {
    var fixture: ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    const a = testing.allocator;
    try shipSourceHistory(&fixture);

    var handle = try replication.Standby.open(a, fixture.main);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| a.free(n);
        names.deinit(a);
    }
    var before: std.ArrayList(?[]u8) = .empty;
    defer {
        for (before.items) |b| if (b) |bytes| a.free(bytes);
        before.deinit(a);
    }
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "", "-wal" }) |suffix| {
        try names.append(a, try std.fmt.allocPrint(a, "{s}{s}", .{ fixture.main, suffix }));
    }
    {
        const members = try std.fmt.bufPrint(&buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/" ++ standby.members_name, .{fixture.main});
        var dir = try std.Io.Dir.cwd().openDir(io(), members, .{ .iterate = true });
        defer dir.close(io());
        var iterator = dir.iterate();
        while (try iterator.next(io())) |entry| {
            // Member files and their WALs; `map` is the sidecar's, which
            // promotion removes.
            if (entry.kind != .file or !(std.mem.endsWith(u8, entry.name, ".zova") or std.mem.endsWith(u8, entry.name, ".zova-wal"))) continue;
            try names.append(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ standby.members_name, entry.name }));
        }
    }
    try testing.expect(names.items.len >= 4);
    for (names.items, 0..) |name, i| {
        const path = if (i < 2) name else try std.fmt.bufPrint(&buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/{s}", .{ fixture.main, name });
        try before.append(a, try fileBytes(path));
    }
    _ = try handle.promote();
    for (names.items, before.items, 0..) |name, want, i| {
        const path = if (i < 2) name else try std.fmt.bufPrint(&buffer, "{s}" ++ standby.promoted_dir_suffix ++ "/{s}", .{ fixture.main, name });
        const got = try fileBytes(path);
        defer if (got) |bytes| a.free(bytes);
        if (want == null or got == null) {
            // SQLite removes a WAL with no frames at the last close: an empty
            // WAL (at most its 32-byte header) and none are the same.
            const present = want orelse got;
            if (present != null and present.?.len > 32) {
                std.debug.print("promotion {s} {s}\n", .{ if (got == null) "removed" else "created", path });
                return error.PromotionWroteAFile;
            }
            continue;
        }
        if (!std.mem.eql(u8, want.?, got.?)) {
            std.debug.print("promotion changed {s}\n", .{path});
            return error.PromotionWroteAFile;
        }
    }
}

test "promotion writes no member: main's and every store's file and WAL keep their bytes" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkPromotionWritesNoFile();
}

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// The marker floor (#406): with the shared page's counter lost (zeroed)
/// while the page still says the set closed cleanly, an open reads no
/// marker, and only the node state's floor keeps the promoted set's
/// cross-file commits above the source's marker numbers (mutation
/// `marker-floor-ignored`).
pub fn checkMarkerFloor() !void {
    var fixture: ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    {
        var handle = try replication.Standby.open(testing.allocator, fixture.main);
        _ = try handle.promote();
    }
    // The first writer open adopts the paths; it closes cleanly.
    {
        var db = try Database.open(fixture.main);
        db.deinit();
    }
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const snap = try std.fmt.bufPrintSentinel(&buffer, "{s}-cwal-snap", .{fixture.main}, 0);
    const fd = os.open(snap, .{ .access = .read_write }) catch -1;
    try testing.expect(fd >= 0);
    {
        defer os.close(fd);
        const zero: [8]u8 = @splat(0);
        // `SnapPage.ctr`, after `seq` and `cur`.
        try testing.expectEqual(@as(isize, 8), os.pwrite(fd, &zero, 8, 16));
    }
    var db = try Database.open(fixture.main);
    defer db.deinit();
    const before = try markerTxn(&db, "two");
    try testing.expect(before > 0);
    try writePromoted(&db);
    try testing.expect(try markerTxn(&db, "main") > before);
}

test "promotion: the node state's marker floor keeps commits above the source's markers when the page's counter is lost" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkMarkerFloor();
}

/// Promotion's repair (#406): with node state `promoting` and the standby
/// renamed (a crash between steps 6 and 7), a reader is refused with
/// `CommitSetNeedsRepair` and a writer that has the set alone finishes the
/// promotion; then a reader opens.
pub fn checkPromotingRepair(main: [:0]const u8) !void {
    try testing.expectEqual(node_state.Role.promoting, (try node_state.read(main)).?.role);
    try testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(main, .{ .read_only = true }));
    try testing.expectEqual(node_state.Role.promoting, (try node_state.read(main)).?.role);
    {
        var db = try Database.open(main);
        db.deinit();
    }
    try testing.expectEqual(node_state.Role.promoted, (try node_state.read(main)).?.role);
    var reader = try Database.openWithOptions(main, .{ .read_only = true });
    reader.deinit();
}

test "promotion: a promotion stopped after the rename refuses a reader until a writer finishes it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    {
        var handle = try replication.Standby.open(testing.allocator, fixture.main);
        _ = try handle.promote();
    }
    // As a crash between the rename and node state `promoted` leaves it.
    var node = (try node_state.read(fixture.main)).?;
    node.role = .promoting;
    try node_state.write(fixture.main, &node);
    try checkPromotingRepair(fixture.main);
    try expectPromoted(&fixture, &.{ .{ "one", "a" }, .{ "two", "a" } });
}

test "a node state another process does not share makes a standby's create and promotion Busy, and both can be done again (Windows)" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    var node_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const node_path = try std.fmt.bufPrint(&node_buffer, "{s}-node", .{fixture.main});

    // Before the rename of the standby: it stays one, fenced, and is
    // promoted when asked again.
    var holder = try windows_tests.Holder.start(node_path);
    {
        var handle = try replication.Standby.open(testing.allocator, fixture.main);
        try testing.expectError(error.Busy, handle.promote());
    }
    try testing.expectError(error.ReplicationStandby, Database.open(fixture.main));
    try holder.end();
    {
        var handle = try replication.Standby.open(testing.allocator, fixture.main);
        _ = try handle.promote();
    }

    // After it, with only the role `promoted` missing: the next read-write
    // open writes that.
    var node = (try node_state.read(fixture.main)).?;
    node.role = .promoting;
    try node_state.write(fixture.main, &node);
    holder = try windows_tests.Holder.start(node_path);
    try testing.expectError(error.Busy, standby.finishPromotion(fixture.main));
    try testing.expectError(error.Busy, Database.open(fixture.main));
    try holder.end();
    try expectPromoted(&fixture, &.{ .{ "one", "a" }, .{ "two", "a" } });
    try testing.expectEqual(node_state.Role.promoted, (try node_state.read(fixture.main)).?.role);

    // A create that finds an older node state in use leaves its files, as a
    // crash does: they are deleted before the next try.
    var bootstrap_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const bootstrap = try std.fmt.bufPrint(&bootstrap_buffer, "{s}/bootstrap", .{fixture.dir});
    var other_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const other = try std.fmt.bufPrintSentinel(&other_buffer, "{s}/other.zova", .{fixture.dir}, 0);
    var other_node_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const other_node = try std.fmt.bufPrint(&other_node_buffer, "{s}-node", .{other});
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = other_node, .data = "old" });
    holder = try windows_tests.Holder.start(other_node);
    try testing.expectError(error.Busy, replication.Standby.create(other, bootstrap));
    try testing.expectError(error.DestinationExists, replication.Standby.create(other, bootstrap));
    try holder.end();
    var other_dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.Io.Dir.cwd().deleteFile(io(), other);
    try std.Io.Dir.cwd().deleteTree(io(), try std.fmt.bufPrint(&other_dir_buffer, "{s}-standby", .{other}));
    try replication.Standby.create(other, bootstrap);
    var handle = try replication.Standby.open(testing.allocator, other);
    handle.close();
}
