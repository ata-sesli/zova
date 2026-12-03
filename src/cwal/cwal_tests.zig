//! Behavior tests for the experimental CWAL module (integration phase 2).
//! Process crashes, power loss and races stay in the prototype's torture
//! suite until it is ported (phase 7).
const std = @import("std");
const cwal = @import("cwal.zig");
const c = @import("sqlite_c");

var registered = false;

fn registerOnce() void {
    if (registered) return;
    cwal.register();
    registered = true;
}

const Paths = struct {
    buf: [cwal.max_members + 1][256]u8 = undefined,
    list: [cwal.max_members + 1][]const u8 = undefined,
    len: usize = 0,

    fn add(paths: *Paths, sub_path: []const u8, name: []const u8) ![:0]const u8 {
        const z = try std.fmt.bufPrintSentinel(&paths.buf[paths.len], ".zig-cache/tmp/{s}/{s}", .{ sub_path, name }, 0);
        paths.list[paths.len] = z;
        paths.len += 1;
        return z;
    }

    fn slice(paths: *const Paths) []const []const u8 {
        return paths.list[0..paths.len];
    }
};

/// Creates a WAL-mode database with table `t(k integer primary key, v)`.
fn createMember(path: [:0]const u8) !void {
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null) != c.SQLITE_OK) return error.Sqlite;
    if (c.sqlite3_exec(db, "pragma journal_mode=wal; create table t(k integer primary key, v text)", null, null, null) != c.SQLITE_OK) return error.Sqlite;
}

fn count(conn: *cwal.Conn, comptime sql: [:0]const u8) !i64 {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(conn.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
    return c.sqlite3_column_int64(stmt, 0);
}

/// `pragma integrity_check` over every attached member reports "ok".
fn integrityOk(conn: *cwal.Conn) !bool {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(conn.db, "pragma integrity_check", -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
    return std.mem.eql(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)), "ok");
}

fn crossCommit(conn: *cwal.Conn, k: i64) !void {
    var buf: [160]u8 = undefined;
    try conn.exec("begin");
    errdefer conn.rollbackOpen();
    try conn.exec(try std.fmt.bufPrintSentinel(&buf, "insert into main.t values ({d}, 'x')", .{k}, 0));
    try conn.exec(try std.fmt.bufPrintSentinel(&buf, "insert into m1.t values ({d}, 'x')", .{k}, 0));
    try conn.commit();
}

fn copyFile(source: []const u8, dest: []const u8) !void {
    const io = std.testing.io;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, source, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = bytes });
}

const writer: cwal.Options = .{ .mode = .cwal, .role = .writer };
const reader: cwal.Options = .{ .mode = .cwal, .role = .reader };

/// Not expectError: its failure message would format the whole Conn,
/// and an unexpected Conn must be closed.
fn expectOpenError(expected: anyerror, paths: []const []const u8, options: cwal.Options) !void {
    if (cwal.Conn.open(paths, options)) |unexpected| {
        unexpected.close();
        return error.TestUnexpectedOpen;
    } else |err| try std.testing.expectEqual(expected, err);
}

test "max_members matches the SQLite attach limit" {
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &db));
    try std.testing.expectEqual(@as(c_int, cwal.max_members - 1), c.sqlite3_limit(db, c.SQLITE_LIMIT_ATTACHED, -1));
}

test "a connection attaches exactly max_members - 1 databases" {
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &db));
    var buf: [64]u8 = undefined;
    for (1..cwal.max_members) |i| {
        const sql = try std.fmt.bufPrintSentinel(&buf, "attach ':memory:' as a{d}", .{i}, 0);
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, sql.ptr, null, null, null));
    }
    try std.testing.expectEqual(c.SQLITE_ERROR, c.sqlite3_exec(db, "attach ':memory:' as one_too_many", null, null, null));
    try std.testing.expectEqualStrings("too many attached databases - max 30", std.mem.span(c.sqlite3_errmsg(db)));
}

test "a set with no members or more than max_members is refused" {
    registerOnce();
    const none: []const []const u8 = &.{};
    try expectOpenError(error.ProtocolViolation, none, writer);
    const many: [cwal.max_members + 1][]const u8 = @splat("unused.db");
    try expectOpenError(error.ProtocolViolation, &many, writer);
    const far_too_many: [4 * cwal.max_members][]const u8 = @splat("unused.db");
    try expectOpenError(error.ProtocolViolation, &far_too_many, reader);
}

test "a set of max_members commits across every member; one more is refused" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    var name: [16]u8 = undefined;
    for (0..cwal.max_members + 1) |i| {
        try createMember(try paths.add(&tmp.sub_path, try std.fmt.bufPrint(&name, "m{d}.db", .{i})));
    }
    const all = paths.slice();
    const set = all[0..cwal.max_members];

    // One member too many is refused before anything is opened or locked.
    try expectOpenError(error.ProtocolViolation, all, writer);

    const conn = try cwal.Conn.open(set, writer);
    var sql: [96]u8 = undefined;
    try conn.exec("begin");
    for (0..cwal.max_members) |i| {
        const schema = if (i == 0) "main" else try std.fmt.bufPrint(&name, "m{d}", .{i});
        try conn.exec(try std.fmt.bufPrintSentinel(&sql, "insert into {s}.t values (1, 'x')", .{schema}, 0));
    }
    try conn.commit();
    const full_mask: i64 = (1 << cwal.max_members) - 1;
    try std.testing.expectEqual(full_mask, try count(conn, "select mask from main._zova_cwal_marker where k = 0"));
    try std.testing.expectEqual(full_mask, try count(conn, "select mask from m30._zova_cwal_marker where k = 0"));
    conn.close();

    cwal.last_recovery = "none";
    const again = try cwal.Conn.open(set, reader);
    defer again.close();
    try std.testing.expectEqualStrings("none", cwal.last_recovery);
    try std.testing.expectEqual(@as(i64, 1), try count(again, "select count(*) from m30.t"));
}

test "register adds the cwal VFS without changing the default" {
    const before = c.sqlite3_vfs_find(null);
    registerOnce();
    try std.testing.expect(c.sqlite3_vfs_find("cwal") != null);
    try std.testing.expectEqual(before, c.sqlite3_vfs_find(null));
    try std.testing.expectEqualStrings("unix", std.mem.span(c.sqlite3_vfs_find(null).*.zName));
}

test "a cross-file commit writes both members and their markers" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));

    const conn = try cwal.Conn.open(paths.slice(), writer);
    try crossCommit(conn, 1);
    try crossCommit(conn, 2);
    try conn.autocommit("insert into main.t values (3, 'solo')");
    try std.testing.expectEqual(@as(i64, 3), try count(conn, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 2), try count(conn, "select count(*) from m1.t"));
    // Both members carry the newest cross-file transaction's marker. The
    // low 32 bits count transactions; the high bits hold the writer epoch.
    try std.testing.expectEqual(@as(i64, 2), try count(conn, "select txn & 4294967295 from main._zova_cwal_marker where k = 0"));
    try std.testing.expectEqual(@as(i64, 2), try count(conn, "select txn & 4294967295 from m1._zova_cwal_marker where k = 0"));
    try std.testing.expectEqual(@as(i64, 3), try count(conn, "select mask from m1._zova_cwal_marker where k = 0"));
    conn.close();

    // A later open sees everything and runs no recovery.
    cwal.last_recovery = "none";
    const again = try cwal.Conn.open(paths.slice(), reader);
    defer again.close();
    try std.testing.expectEqual(@as(i64, 3), try count(again, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 2), try count(again, "select count(*) from m1.t"));
    try std.testing.expectEqualStrings("none", cwal.last_recovery);
}

test "a member open in one set is refused to another set" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var a: Paths = .{};
    try createMember(try a.add(&tmp.sub_path, "a.db"));
    try createMember(try a.add(&tmp.sub_path, "shared.db"));
    var b: Paths = .{};
    try createMember(try b.add(&tmp.sub_path, "b.db"));
    _ = try b.add(&tmp.sub_path, "shared.db");

    const first = try cwal.Conn.open(a.slice(), writer);
    try expectOpenError(error.MemberOwned, b.slice(), reader);
    // Another handle of the same set may join.
    const same = try cwal.Conn.open(a.slice(), reader);
    same.close();
    first.close();
    // Once the first set is closed, the other set may take the member.
    const second = try cwal.Conn.open(b.slice(), writer);
    second.close();
}

test "a member listed twice in one set is a protocol violation" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    _ = try paths.add(&tmp.sub_path, "main.db");
    try expectOpenError(error.ProtocolViolation, paths.slice(), writer);
}

fn hardLink(existing: [:0]const u8, alias: [:0]const u8) !void {
    if (std.c.link(existing.ptr, alias.ptr) != 0) return error.Link;
}

fn unlinkPath(path: [:0]const u8) !void {
    if (std.c.unlink(path.ptr) != 0) return error.Unlink;
}

test "two names for one member in one set are a protocol violation" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    try createMember(main_path);
    try hardLink(main_path, try paths.add(&tmp.sub_path, "main-alias.db"));
    try expectOpenError(error.ProtocolViolation, paths.slice(), writer);
    try expectOpenError(error.ProtocolViolation, paths.slice(), reader);
}

test "a member with a second hard link is refused while the link exists" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    const s1 = try paths.add(&tmp.sub_path, "s1.db");
    try createMember(s1);
    var other: Paths = .{};
    const alias = try other.add(&tmp.sub_path, "alias.db");
    try hardLink(s1, alias);
    try expectOpenError(error.MemberOwned, paths.slice(), writer);
    try expectOpenError(error.MemberOwned, paths.slice(), reader);
    try unlinkPath(alias);
    const conn = try cwal.Conn.open(paths.slice(), writer);
    conn.close();
}

test "a file in two sets through a hard link is refused while the first set has it open" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var a: Paths = .{};
    try createMember(try a.add(&tmp.sub_path, "a.db"));
    const shared = try a.add(&tmp.sub_path, "shared.db");
    try createMember(shared);
    var b: Paths = .{};
    try createMember(try b.add(&tmp.sub_path, "b.db"));
    const alias = try b.add(&tmp.sub_path, "alias.db");
    // The same set, with its member named through the link.
    var a_alias: Paths = .{};
    _ = try a_alias.add(&tmp.sub_path, "a.db");
    _ = try a_alias.add(&tmp.sub_path, "alias.db");

    const first = try cwal.Conn.open(a.slice(), writer);
    defer first.close();
    try crossCommit(first, 1);
    try hardLink(shared, alias);
    try expectOpenError(error.MemberOwned, b.slice(), reader);
    try expectOpenError(error.MemberOwned, b.slice(), writer);
    try expectOpenError(error.MemberOwned, a_alias.slice(), reader);
    try expectOpenError(error.MemberOwned, a.slice(), reader);
    // Nothing reached the WAL of the alias name.
    var buf: [300]u8 = undefined;
    const alias_wal = try std.fmt.bufPrintSentinel(&buf, "{s}-wal", .{alias}, 0);
    try std.testing.expect(std.c.access(alias_wal.ptr, std.c.F_OK) != 0);
    try unlinkPath(alias);
    const same = try cwal.Conn.open(a.slice(), reader);
    defer same.close();
    try std.testing.expectEqual(@as(i64, 1), try count(same, "select count(*) from m1.t"));
    try std.testing.expect(try integrityOk(same));
}

test "recovery rolls back a cross-file commit that reached only one member" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    const s1_path = try paths.add(&tmp.sub_path, "s1.db");
    try createMember(main_path);
    try createMember(s1_path);

    // The crash image: main after transactions 1 and 2, s1 after 1 only, as
    // if the process died after main's WAL sync of transaction 2.
    var image: Paths = .{};
    const image_main = try image.add(&tmp.sub_path, "image-main.db");
    const image_s1 = try image.add(&tmp.sub_path, "image-s1.db");
    var buf: [2][300]u8 = undefined;
    {
        const conn = try cwal.Conn.open(paths.slice(), writer);
        defer conn.close();
        try crossCommit(conn, 1);
        try copyFile(s1_path, image_s1);
        try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{s1_path}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_s1}));
        try crossCommit(conn, 2);
        try copyFile(main_path, image_main);
        try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{main_path}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_main}));
    }

    cwal.last_recovery = "none";
    const conn = try cwal.Conn.open(image.slice(), writer);
    defer conn.close();
    try std.testing.expectEqualStrings("rollback", cwal.last_recovery);
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m1.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select txn & 4294967295 from main._zova_cwal_marker where k = 0"));
    // The set accepts new cross-file commits after the repair.
    try crossCommit(conn, 3);
    try std.testing.expectEqual(@as(i64, 2), try count(conn, "select count(*) from m1.t"));
}

/// Members in slots 0, 3, 17 and 30 (cwal-2): the schema names follow the
/// slots (`m3`, `m17`, `m30`).
const gap_slots = [_]u8{ 0, 3, 17, 30 };
const gap_schemas = [_][:0]const u8{ "main", "m3", "m17", "m30" };
const gap_writer: cwal.Options = .{ .mode = .cwal, .role = .writer, .slots = &gap_slots };
const gap_reader: cwal.Options = .{ .mode = .cwal, .role = .reader, .slots = &gap_slots };

fn gapCommit(conn: *cwal.Conn, k: i64) !void {
    var buf: [160]u8 = undefined;
    try conn.exec("begin");
    errdefer conn.rollbackOpen();
    for (gap_schemas) |schema| try conn.exec(try std.fmt.bufPrintSentinel(&buf, "insert into {s}.t values ({d}, 'x')", .{ schema, k }, 0));
    try conn.commit();
}

fn snapWord(main_path: []const u8, comptime T: type, offset: u64) !T {
    var buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}-cwal-snap", .{main_path}, 0);
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return error.Open;
    defer _ = std.c.close(fd);
    var bytes: [@sizeOf(T)]u8 = undefined;
    if (std.c.pread(fd, &bytes, bytes.len, @intCast(offset)) != bytes.len) return error.Read;
    return std.mem.readInt(T, &bytes, @import("builtin").cpu.arch.endian());
}

fn writeSnapLayout(main_path: []const u8, layout: u32) !void {
    var buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}-cwal-snap", .{main_path}, 0);
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDWR });
    if (fd < 0) return error.Open;
    defer _ = std.c.close(fd);
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, layout, @import("builtin").cpu.arch.endian());
    if (std.c.pwrite(fd, &bytes, bytes.len, 40) != bytes.len) return error.Write;
}

test "slots with gaps index the markers, and the shared page records them" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s3.db"));
    try createMember(try paths.add(&tmp.sub_path, "s17.db"));
    try createMember(try paths.add(&tmp.sub_path, "s30.db"));

    const conn = try cwal.Conn.open(paths.slice(), gap_writer);
    try std.testing.expectEqual(@as(u32, 4), conn.memberCount());
    try gapCommit(conn, 1);
    const mask: i64 = 1 | 1 << 3 | 1 << 17 | 1 << 30;
    try std.testing.expectEqual(mask, try count(conn, "select mask from main._zova_cwal_marker where k = 0"));
    try std.testing.expectEqual(mask, try count(conn, "select mask from m17._zova_cwal_marker where k = 0"));
    try std.testing.expectEqual(mask, try count(conn, "select mask from m30._zova_cwal_marker where k = 0"));
    // A commit of two members carries only their slots.
    try conn.exec("begin");
    try conn.exec("insert into m3.t values (2, 'x')");
    try conn.exec("insert into m30.t values (2, 'x')");
    try conn.commit();
    try std.testing.expectEqual(@as(i64, 1 << 3 | 1 << 30), try count(conn, "select mask from m30._zova_cwal_marker where k = 0"));
    try std.testing.expectEqual(mask, try count(conn, "select mask from main._zova_cwal_marker where k = 0"));

    // The opener that found the set closed recorded the slots, generation 0
    // and layout 2 (offsets 28, 32 and 40).
    try std.testing.expectEqual(@as(u32, @intCast(mask)), try snapWord(paths.list[0], u32, 28));
    try std.testing.expectEqual(@as(u64, 0), try snapWord(paths.list[0], u64, 32));
    try std.testing.expectEqual(cwal.snap_layout, try snapWord(paths.list[0], u32, 40));

    // A reader in the same slots sees one commit across them.
    const r = try cwal.Conn.open(paths.slice(), gap_reader);
    try r.beginRead(0);
    try std.testing.expectEqual(@as(i64, 2), try count(r, "select count(*) from m30.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(r, "select count(*) from m17.t"));
    try r.exec("commit");
    r.close();
    conn.close();
}

test "recovery rolls back a torn commit in every present slot of a set with gaps" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    var image: Paths = .{};
    const names = [_][]const u8{ "main.db", "s3.db", "s17.db", "s30.db" };
    const image_names = [_][]const u8{ "image-main.db", "image-s3.db", "image-s17.db", "image-s30.db" };
    for (names, image_names) |name, image_name| {
        try createMember(try paths.add(&tmp.sub_path, name));
        _ = try image.add(&tmp.sub_path, image_name);
    }
    // The crash image: slots 0 and 17 after transactions 1 and 2, slots 3
    // and 30 after 1 only.
    var buf: [2][300]u8 = undefined;
    {
        const conn = try cwal.Conn.open(paths.slice(), gap_writer);
        defer conn.close();
        try gapCommit(conn, 1);
        for ([_]usize{ 1, 3 }) |i| {
            try copyFile(paths.list[i], image.list[i]);
            try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{paths.list[i]}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image.list[i]}));
        }
        try gapCommit(conn, 2);
        for ([_]usize{ 0, 2 }) |i| {
            try copyFile(paths.list[i], image.list[i]);
            try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{paths.list[i]}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image.list[i]}));
        }
    }

    cwal.last_recovery = "none";
    const conn = try cwal.Conn.open(image.slice(), gap_writer);
    defer conn.close();
    try std.testing.expectEqualStrings("rollback", cwal.last_recovery);
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m3.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m17.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m30.t"));
    try std.testing.expect(try integrityOk(conn));
    try gapCommit(conn, 3);
    try std.testing.expectEqual(@as(i64, 2), try count(conn, "select count(*) from m17.t"));
}

test "handles of one main with different member lists join one set" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var two: Paths = .{};
    try createMember(try two.add(&tmp.sub_path, "main.db"));
    try createMember(try two.add(&tmp.sub_path, "s1.db"));
    var one: Paths = .{};
    _ = try one.add(&tmp.sub_path, "main.db");
    var three: Paths = .{};
    _ = try three.add(&tmp.sub_path, "main.db");
    _ = try three.add(&tmp.sub_path, "s1.db");
    try createMember(try three.add(&tmp.sub_path, "s2.db"));

    const w = try cwal.Conn.open(two.slice(), writer);
    defer w.close();
    try crossCommit(w, 1);
    // The set's identity is main's: a member list without s1, or with
    // another store, is the same set.
    const a = try cwal.Conn.open(one.slice(), reader);
    defer a.close();
    try std.testing.expectEqual(@as(i64, 1), try count(a, "select count(*) from main.t"));
    const b = try cwal.Conn.open(three.slice(), reader);
    defer b.close();
    try std.testing.expectEqual(@as(i64, 1), try count(b, "select count(*) from m1.t"));
    // s2 now belongs to this set: another main cannot take it.
    var other: Paths = .{};
    try createMember(try other.add(&tmp.sub_path, "other.db"));
    _ = try other.add(&tmp.sub_path, "s2.db");
    try expectOpenError(error.MemberOwned, other.slice(), reader);
}

test "an opener that finds another shared-page layout refuses the set" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));

    const w = try cwal.Conn.open(paths.slice(), writer);
    try writeSnapLayout(paths.list[0], 1);
    try expectOpenError(error.ProtocolViolation, paths.slice(), reader);
    try writeSnapLayout(paths.list[0], cwal.snap_layout);
    const r = try cwal.Conn.open(paths.slice(), reader);
    r.close();
    // An opener that finds the set closed initialises the page again.
    try writeSnapLayout(paths.list[0], 1);
    w.close();
    const again = try cwal.Conn.open(paths.slice(), reader);
    again.close();
    try std.testing.expectEqual(cwal.snap_layout, try snapWord(paths.list[0], u32, 40));
}

test "slots must start with main at 0, be distinct and below max_members" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    const cases = [_][]const u8{ &.{ 1, 0 }, &.{ 0, 0 }, &.{ 0, cwal.max_members }, &.{0} };
    for (cases) |slots| {
        var options = writer;
        options.slots = slots;
        try expectOpenError(error.ProtocolViolation, paths.slice(), options);
    }
}

/// Copies the newest WAL frame for `page` in `wal_path` into the database
/// file, as a checkpointer does page by page. Nothing else changes: the
/// marker page stays, and the -shm and nBackfill are untouched.
fn copyFrameToDatabase(db_path: []const u8, wal_path: []const u8, page: u32) !void {
    const io = std.testing.io;
    const wal = try std.Io.Dir.cwd().readFileAlloc(io, wal_path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(wal);
    const page_size = std.mem.readInt(u32, wal[8..12], .big);
    const frame_size = 24 + page_size;
    var newest: ?usize = null;
    var offset: usize = 32;
    while (offset + frame_size <= wal.len) : (offset += frame_size) {
        if (std.mem.readInt(u32, wal[offset..][0..4], .big) == page) newest = offset;
    }
    const at = newest orelse return error.TestPageNotInWal;
    const db = try std.Io.Dir.cwd().readFileAlloc(io, db_path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(db);
    const start = (page - 1) * page_size;
    try std.testing.expect(db.len >= start + page_size);
    @memcpy(db[start..][0..page_size], wal[at + 24 ..][0..page_size]);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = db_path, .data = db });
}

fn rootPage(conn: *cwal.Conn, comptime table: []const u8) !u32 {
    return @intCast(try count(conn, "select rootpage from main.sqlite_schema where name = '" ++ table ++ "'"));
}

/// The crash image of R6's partial-checkpoint case: main holds a torn
/// cross-file commit (transaction 2) in its WAL; s1 stops after transaction
/// 1. With `checkpoint_first`, main's WAL was emptied after transaction 1,
/// so no page of transaction 2 has an earlier copy in the WAL. Then an
/// outside checkpointer copied transaction 2's page of `t` into main's
/// database file and died before the marker page and before nBackfill.
fn partialCheckpointImage(tmp: *std.testing.TmpDir, image: *Paths, checkpoint_first: bool) !void {
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    const s1_path = try paths.add(&tmp.sub_path, "s1.db");
    try createMember(main_path);
    try createMember(s1_path);
    const image_main = try image.add(&tmp.sub_path, "image-main.db");
    const image_s1 = try image.add(&tmp.sub_path, "image-s1.db");
    var buf: [2][300]u8 = undefined;
    var t_root: u32 = 0;
    {
        const conn = try cwal.Conn.open(paths.slice(), writer);
        defer conn.close();
        try crossCommit(conn, 1);
        t_root = try rootPage(conn, "t");
        try std.testing.expect(t_root != try rootPage(conn, "_zova_cwal_marker"));
        if (checkpoint_first) try conn.exec("pragma main.wal_checkpoint(TRUNCATE)");
        try copyFile(s1_path, image_s1);
        try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{s1_path}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_s1}));
        try crossCommit(conn, 2);
        try copyFile(main_path, image_main);
        try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{main_path}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_main}));
    }
    try copyFrameToDatabase(image_main, try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_main}), t_root);
}

test "R6: a torn page checkpointed without an earlier WAL copy refuses recovery" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var image: Paths = .{};
    try partialCheckpointImage(&tmp, &image, true);
    // Transaction 1's version of the page is gone from both the database
    // file and the WAL, so recovery cannot roll back main.
    try expectOpenError(error.ProtocolViolation, image.slice(), writer);
}

test "R6: a torn page checkpointed over an earlier WAL copy is rolled back" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var image: Paths = .{};
    try partialCheckpointImage(&tmp, &image, false);
    // Transaction 1's copy of the page stays in the WAL and overrides the
    // database file, so the rollback is complete.
    cwal.last_recovery = "none";
    const conn = try cwal.Conn.open(image.slice(), writer);
    defer conn.close();
    try std.testing.expectEqualStrings("rollback", cwal.last_recovery);
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m1.t"));
    try std.testing.expect(try integrityOk(conn));
}

/// Whether the newest WAL frame of `page` holds the same bytes as the
/// database file's copy of the page.
fn walPageEqualsDatabase(db_path: []const u8, wal_path: []const u8, page: u32) !bool {
    const io = std.testing.io;
    const wal = try std.Io.Dir.cwd().readFileAlloc(io, wal_path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(wal);
    const page_size = std.mem.readInt(u32, wal[8..12], .big);
    const frame_size = 24 + page_size;
    var newest: ?usize = null;
    var offset: usize = 32;
    while (offset + frame_size <= wal.len) : (offset += frame_size) {
        if (std.mem.readInt(u32, wal[offset..][0..4], .big) == page) newest = offset;
    }
    const at = newest orelse return error.TestPageNotInWal;
    const db = try std.Io.Dir.cwd().readFileAlloc(io, db_path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(db);
    const start = (page - 1) * page_size;
    return std.mem.eql(u8, db[start..][0..page_size], wal[at + 24 ..][0..page_size]);
}

/// One cross-file commit that also inserts and deletes row 1 of main.u.
/// With secure_delete on, the second such commit leaves u's page with the
/// bytes the first left, but SQLite still writes it to the WAL.
fn crossCommitWithChurn(conn: *cwal.Conn, k: i64) !void {
    var buf: [160]u8 = undefined;
    try conn.exec("begin");
    errdefer conn.rollbackOpen();
    try conn.exec(try std.fmt.bufPrintSentinel(&buf, "insert into main.t values ({d}, 'x')", .{k}, 0));
    try conn.exec("insert into main.u values (1, 'churn')");
    try conn.exec("delete from main.u where k = 1");
    try conn.exec(try std.fmt.bufPrintSentinel(&buf, "insert into m1.t values ({d}, 'x')", .{k}, 0));
    try conn.commit();
}

/// The crash image of #327: main holds a torn cross-file commit
/// (transaction 2) that also rewrote u's page with unchanged content; s1
/// stops after transaction 1. Main's WAL was emptied after transaction 1,
/// so no page of transaction 2 has an earlier copy. Returns t's and u's
/// root pages; t's is lower.
fn unchangedRewriteImage(tmp: *std.testing.TmpDir, image: *Paths) !struct { t: u32, u: u32 } {
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    const s1_path = try paths.add(&tmp.sub_path, "s1.db");
    try createMember(main_path);
    try createMember(s1_path);
    const image_main = try image.add(&tmp.sub_path, "image-main.db");
    const image_s1 = try image.add(&tmp.sub_path, "image-s1.db");
    var buf: [2][300]u8 = undefined;
    var t_root: u32 = 0;
    var u_root: u32 = 0;
    {
        const conn = try cwal.Conn.open(paths.slice(), writer);
        defer conn.close();
        try conn.exec("pragma main.secure_delete=on");
        try conn.exec("create table main.u(k integer primary key, v text)");
        try crossCommitWithChurn(conn, 1);
        t_root = try rootPage(conn, "t");
        u_root = try rootPage(conn, "u");
        try std.testing.expect(t_root < u_root);
        try conn.exec("pragma main.wal_checkpoint(TRUNCATE)");
        try copyFile(s1_path, image_s1);
        try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{s1_path}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_s1}));
        try crossCommitWithChurn(conn, 2);
        try copyFile(main_path, image_main);
        try copyFile(try std.fmt.bufPrint(&buf[0], "{s}-wal", .{main_path}), try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_main}));
    }
    // Nothing was checkpointed after transaction 2, yet u's page in the WAL
    // equals the database file, and t's lower page does not.
    const image_wal = try std.fmt.bufPrint(&buf[1], "{s}-wal", .{image_main});
    try std.testing.expect(try walPageEqualsDatabase(image_main, image_wal, u_root));
    try std.testing.expect(!try walPageEqualsDatabase(image_main, image_wal, t_root));
    return .{ .t = t_root, .u = u_root };
}

test "a torn commit that rewrote a page unchanged is rolled back (#327)" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var image: Paths = .{};
    _ = try unchangedRewriteImage(&tmp, &image);
    // t's page differs from its newest frame, so no checkpoint reached u's
    // page: its match is an unchanged rewrite.
    cwal.last_recovery = "none";
    const conn = try cwal.Conn.open(image.slice(), writer);
    defer conn.close();
    try std.testing.expectEqualStrings("rollback", cwal.last_recovery);
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m1.t"));
    try std.testing.expectEqual(@as(i64, 0), try count(conn, "select count(*) from main.u"));
    try std.testing.expect(try integrityOk(conn));
}

test "a checkpoint that copied the pages below an unchanged rewrite still refuses recovery (#327)" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var image: Paths = .{};
    const roots = try unchangedRewriteImage(&tmp, &image);
    // An outside checkpointer copied t's page of transaction 2 and died.
    // Every page below u's now equals its newest frame, so the matches
    // cannot be told from a copy, and t's old version is gone.
    var buf: [300]u8 = undefined;
    try copyFrameToDatabase(image.list[0], try std.fmt.bufPrint(&buf, "{s}-wal", .{image.list[0]}), roots.t);
    try expectOpenError(error.ProtocolViolation, image.slice(), writer);
}

test "a CWAL set syncs with F_FULLFSYNC on Apple platforms" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));

    // Plain fsync on Darwin neither flushes the drive cache nor orders
    // writes, and the protocol depends on the order syncs reach the disk.
    const darwin = @import("builtin").os.tag.isDarwin();
    const conn = try cwal.Conn.open(paths.slice(), writer);
    try std.testing.expectEqual(@as(i64, @intFromBool(darwin)), try count(conn, "pragma fullfsync"));
    try std.testing.expectEqual(@as(i64, @intFromBool(darwin)), try count(conn, "pragma checkpoint_fullfsync"));
    if (darwin) {
        try std.testing.expectError(error.Sqlite, conn.exec("pragma fullfsync=0"));
        try std.testing.expectError(error.Sqlite, conn.exec("pragma checkpoint_fullfsync=0"));
        try std.testing.expectEqual(@as(i64, 1), try count(conn, "pragma fullfsync"));
    }
    try crossCommit(conn, 1);
    conn.close();

    // Plain mode makes no cross-file promise and keeps SQLite's defaults.
    const plain = try cwal.Conn.open(paths.slice(), .{ .mode = .plain, .role = .writer });
    defer plain.close();
    try std.testing.expectEqual(@as(i64, 0), try count(plain, "pragma fullfsync"));
}

test "plain mode commits across members without the protocol" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    const conn = try cwal.Conn.open(paths.slice(), .{ .mode = .plain, .role = .writer });
    defer conn.close();
    try crossCommit(conn, 1);
    try std.testing.expectEqual(@as(i64, 1), try count(conn, "select count(*) from m1.t"));
}

/// The checkpoint sequence number in a WAL header: SQLite increments it
/// each time the writer restarts the WAL from its first frame.
fn walCheckpointSeq(db_path: []const u8) !u32 {
    var buf: [300]u8 = undefined;
    const io = std.testing.io;
    var header: [16]u8 = undefined;
    const bytes = try std.Io.Dir.cwd().readFile(io, try std.fmt.bufPrint(&buf, "{s}-wal", .{db_path}), &header);
    if (bytes.len != header.len) return error.ShortWalHeader;
    return std.mem.readInt(u32, header[12..16], .big);
}

fn passiveCheckpoint(conn: *cwal.Conn, schema: [:0]const u8) !struct { log: c_int, done: c_int } {
    var log: c_int = 0;
    var done: c_int = 0;
    if (c.sqlite3_wal_checkpoint_v2(conn.db, schema.ptr, c.SQLITE_CHECKPOINT_PASSIVE, &log, &done) != c.SQLITE_OK) return error.Sqlite;
    return .{ .log = log, .done = done };
}

/// Frames in a member's WAL, from its size: valid until the WAL first
/// restarts (a restart rewrites the file from the start without truncating).
fn walFramesBySize(db_path: []const u8) !u64 {
    var buf: [300]u8 = undefined;
    const st = try std.Io.Dir.cwd().statFile(std.testing.io, try std.fmt.bufPrint(&buf, "{s}-wal", .{db_path}), .{});
    return if (st.size < 32) 0 else (st.size - 32) / (24 + 4096);
}

test "before a write, the writer checkpoints each member whose WAL reached the autocheckpoint size" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    const s1_path = try paths.add(&tmp.sub_path, "s1.db");
    try createMember(main_path);
    try createMember(s1_path);
    var options = writer;
    options.autocheckpoint = 20;
    const w = try cwal.Conn.open(paths.slice(), options);
    defer w.close();

    // Below the threshold, nothing is checkpointed.
    try crossCommit(w, 1);
    try std.testing.expect(try walFramesBySize(main_path) < 20);
    w.autoCheckpoint();
    try std.testing.expectEqual(@as(u64, 0), w.stats.auto_checkpoints);

    var k: i64 = 2;
    while (try walFramesBySize(main_path) < 20 or try walFramesBySize(s1_path) < 20) : (k += 1) {
        if (k > 100) return error.TestUnexpectedResult;
        try crossCommit(w, k);
    }
    // Not inside a transaction: SQLite refuses a checkpoint there.
    try w.exec("begin");
    w.autoCheckpoint();
    try std.testing.expectEqual(@as(u64, 0), w.stats.auto_checkpoints);
    try w.exec("rollback");

    const seq_main = try walCheckpointSeq(main_path);
    const seq_s1 = try walCheckpointSeq(s1_path);
    w.autoCheckpoint();
    try std.testing.expectEqual(@as(u64, 2), w.stats.auto_checkpoints);
    // Both WALs are fully copied: the next one is not checkpointed again,
    // and the next commit restarts each WAL from its first frame.
    w.autoCheckpoint();
    try std.testing.expectEqual(@as(u64, 2), w.stats.auto_checkpoints);
    try crossCommit(w, k);
    try std.testing.expectEqual(seq_main + 1, try walCheckpointSeq(main_path));
    try std.testing.expectEqual(seq_s1 + 1, try walCheckpointSeq(s1_path));
    // The restarted WALs hold one commit's frames, below the threshold.
    w.autoCheckpoint();
    try std.testing.expectEqual(@as(u64, 2), w.stats.auto_checkpoints);
}

test "without an autocheckpoint size the writer never checkpoints on its own" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    try createMember(main_path);
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    const w = try cwal.Conn.open(paths.slice(), writer);
    defer w.close();

    var k: i64 = 1;
    while (try walFramesBySize(main_path) < 20) : (k += 1) try crossCommit(w, k);
    w.autoCheckpoint();
    try std.testing.expectEqual(@as(u64, 0), w.stats.auto_checkpoints);
}

test "a publication window asks readers to wait only when a later member's WAL restarts in it" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    const w = try cwal.Conn.open(paths.slice(), writer);
    defer w.close();

    try crossCommit(w, 1);
    // Every member fully copied: main's sync opens the next window, and m1
    // writes its first frame inside it, restarting its WAL there.
    for ([_][:0]const u8{ "main", "m1" }) |schema| {
        const done = try passiveCheckpoint(w, schema);
        try std.testing.expectEqual(done.log, done.done);
    }
    try crossCommit(w, 2);
    try std.testing.expectEqual(@as(u64, 1), w.stats.restart_windows);

    // Only main fully copied: main restarts before the window opens.
    _ = try passiveCheckpoint(w, "main");
    try crossCommit(w, 3);
    try std.testing.expectEqual(@as(u64, 1), w.stats.restart_windows);

    // A commit to m1 alone: m1's own sync opens the window, after its
    // restart.
    _ = try passiveCheckpoint(w, "m1");
    try w.autocommit("insert into m1.t values (4, 'x')");
    try std.testing.expectEqual(@as(u64, 1), w.stats.restart_windows);
    try std.testing.expect(try integrityOk(w));
}

fn walSize(db_path: []const u8) !u64 {
    var buf: [300]u8 = undefined;
    return (try std.Io.Dir.cwd().statFile(std.testing.io, try std.fmt.bufPrint(&buf, "{s}-wal", .{db_path}), .{})).size;
}

test "experiment: before a write, a fully copied later member's WAL is truncated and restarts before the window" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const e = &cwal.experiment;
    e.reset = .pending;
    e.guard = .off;
    e.resets = .{};
    defer experimentDefaults();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    const main_path = try paths.add(&tmp.sub_path, "main.db");
    const s1_path = try paths.add(&tmp.sub_path, "s1.db");
    try createMember(main_path);
    try createMember(s1_path);
    var options = writer;
    options.autocheckpoint = 1000;
    const w = try cwal.Conn.open(paths.slice(), options);
    defer w.close();

    try crossCommit(w, 1);
    for ([_][:0]const u8{ "main", "m1" }) |schema| {
        const done = try passiveCheckpoint(w, schema);
        try std.testing.expectEqual(done.log, done.done);
    }
    w.autoCheckpoint();
    // m1 only: main restarts before the window on its own.
    try std.testing.expectEqual(@as(u64, 1), e.resets.attempts);
    try std.testing.expectEqual(@as(u64, 1), e.resets.done);
    try std.testing.expectEqual(@as(u64, 0), try walSize(s1_path));
    try std.testing.expect(try walSize(main_path) > 0);
    // Nothing left to reset.
    w.autoCheckpoint();
    try std.testing.expectEqual(@as(u64, 1), e.resets.attempts);

    try crossCommit(w, 2);
    try std.testing.expectEqual(@as(u64, 0), w.stats.restart_windows);
    try std.testing.expectEqual(@as(i64, 2), try count(w, "select count(*) from m1.t"));
    try std.testing.expect(try integrityOk(w));
}

test "experiment: a WAL reset refused by a reader's read mark returns at once and restores the busy timeout" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const e = &cwal.experiment;
    e.reset = .replace;
    e.guard = .off;
    e.resets = .{};
    defer experimentDefaults();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    const s1_path = try paths.add(&tmp.sub_path, "s1.db");
    try createMember(s1_path);
    var options = writer;
    options.autocheckpoint = 1;
    options.busy_timeout_ms = 5000;
    const w = try cwal.Conn.open(paths.slice(), options);
    defer w.close();
    const r = try cwal.Conn.open(paths.slice(), reader);
    defer r.close();

    try crossCommit(w, 1);
    // The reader holds a read mark at m1's last frame.
    try r.beginRead(0);
    const start = cwal.monotonicNs();
    w.autoCheckpoint();
    const elapsed_ms = (cwal.monotonicNs() - start) / std.time.ns_per_ms;
    try std.testing.expect(elapsed_ms < 1000);
    // The TRUNCATE checkpoint copied every frame (the mark is at the WAL
    // end) but could not reset the WAL.
    try std.testing.expectEqual(@as(u64, 1), e.resets.attempts);
    try std.testing.expectEqual(@as(u64, 1), e.resets.busy_marks);
    try std.testing.expect(try walSize(s1_path) > 0);
    try std.testing.expectEqual(@as(i64, 5000), try count(w, "pragma busy_timeout"));

    try r.exec("commit");
    w.autoCheckpoint();
    try std.testing.expectEqual(@as(u64, 1), e.resets.done);
    try std.testing.expectEqual(@as(u64, 0), try walSize(s1_path));
    try std.testing.expectEqual(@as(i64, 5000), try count(w, "pragma busy_timeout"));
    try crossCommit(w, 2);
    try std.testing.expectEqual(@as(u64, 0), w.stats.restart_windows);
    try std.testing.expect(try integrityOk(w));
}

test "the writer guards a member whose WAL reset a reader refused, and the window admits readers" {
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    const s1_path = try paths.add(&tmp.sub_path, "s1.db");
    try createMember(s1_path);
    var options = writer;
    options.autocheckpoint = 1000;
    const w = try cwal.Conn.open(paths.slice(), options);
    defer w.close();
    const r = try cwal.Conn.open(paths.slice(), reader);
    defer r.close();

    try crossCommit(w, 1);
    // A reader that begins now holds read marks at each WAL's end (one that
    // began after a full checkpoint would read with mark 0, which refuses
    // nothing). The checkpoints still copy every frame.
    try r.beginRead(0);
    for ([_][:0]const u8{ "main", "m1" }) |schema| {
        const done = try passiveCheckpoint(w, schema);
        try std.testing.expectEqual(done.log, done.done);
    }
    // The reader's mark refuses m1's reset, so its restart stays pending
    // and the writer guards it.
    w.autoCheckpoint();
    try std.testing.expect(w.guard_open and w.guarded[1] and !w.guarded[0]);
    const before = try walSize(s1_path);
    try crossCommit(w, 2);
    // m1 appended instead of restarting: no restart window, and the commit
    // ended the guard.
    try std.testing.expectEqual(@as(u64, 0), w.stats.restart_windows);
    try std.testing.expect(!w.guard_open);
    try std.testing.expect(try walSize(s1_path) > before);
    try r.exec("commit");
    // With the reader gone, once m1's WAL is copied again the next write
    // resets it instead.
    _ = try passiveCheckpoint(w, "m1");
    w.autoCheckpoint();
    try std.testing.expect(!w.guard_open);
    try std.testing.expectEqual(@as(u64, 0), try walSize(s1_path));
    try std.testing.expectEqual(@as(i64, 2), try count(w, "select count(*) from m1.t"));
    try std.testing.expect(try integrityOk(w));
}

test "experiment: below the pressure threshold a window with a pending restart admits readers" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const e = &cwal.experiment;
    e.pressure_pct = 200;
    defer e.pressure_pct = 0;
    e.pressure = .{};
    defer e.pressure = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    const w = try cwal.Conn.open(paths.slice(), writer);
    defer w.close();

    // m1's WAL is fully copied and holds far fewer than 200% of 1000
    // frames: its restart in the next window does not make readers wait.
    w.autocheckpoint = 1000;
    try crossCommit(w, 1);
    for ([_][:0]const u8{ "main", "m1" }) |schema| {
        const done = try passiveCheckpoint(w, schema);
        try std.testing.expectEqual(done.log, done.done);
    }
    try crossCommit(w, 2);
    try std.testing.expectEqual(@as(u64, 0), w.stats.restart_windows);
    try std.testing.expectEqual(@as(u64, 1), e.pressure.admitted);

    // At or above the threshold (a 1-frame size), readers wait again.
    w.autocheckpoint = 1;
    for ([_][:0]const u8{ "main", "m1" }) |schema| _ = try passiveCheckpoint(w, schema);
    try crossCommit(w, 3);
    try std.testing.expectEqual(@as(u64, 1), w.stats.restart_windows);
    try std.testing.expectEqual(@as(u64, 1), e.pressure.selective);
    try std.testing.expectEqual(@as(u64, 1), e.pressure.switches);
    try std.testing.expectEqual(@as(i64, 3), try count(w, "select count(*) from m1.t"));
    try std.testing.expect(try integrityOk(w));
}

/// Test hooks only: the guard on, as it is taken only with the resets on
/// (`experiment.guardActive`), with every reset refused by the
/// `CWAL_RESET_REFUSE` fault so a fully copied WAL keeps its restart
/// pending. `experimentDefaults` restores the defaults.
fn guardOn() void {
    const e = &cwal.experiment;
    e.guard = .on;
    e.reset = .pending;
    e.reset_refuse = true;
    e.guards = .{};
    e.resets = .{};
}

/// The production behavior: resets and guard on, no cap, no fault.
fn experimentDefaults() void {
    const e = &cwal.experiment;
    e.guard = .on;
    e.reset = .pending;
    e.reset_refuse = false;
    e.guard_max_pct = 0;
    e.guards = .{};
    e.resets = .{};
}

test "experiment: the writer's guard snapshot refuses a pending restart, admits readers and is released after the commit" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const e = &cwal.experiment;
    guardOn();
    defer experimentDefaults();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    const s1_path = try paths.add(&tmp.sub_path, "s1.db");
    try createMember(s1_path);
    var options = writer;
    options.autocheckpoint = 1000;
    const w = try cwal.Conn.open(paths.slice(), options);
    defer w.close();

    try crossCommit(w, 1);
    for ([_][:0]const u8{ "main", "m1" }) |schema| {
        const done = try passiveCheckpoint(w, schema);
        try std.testing.expectEqual(done.log, done.done);
    }
    const before = try walSize(s1_path);
    // The reset is refused: m1's restart stays pending, so the writer
    // guards it before the write.
    w.autoCheckpoint();
    try std.testing.expectEqual(@as(u64, 1), e.resets.busy_marks);
    try std.testing.expectEqual(@as(u64, 1), e.guards.acquires);
    try std.testing.expectEqual(@as(u64, 1), e.guards.members);
    try crossCommit(w, 2);
    // The window admitted readers, m1 appended instead of restarting, and
    // the guard was released after phase two.
    try std.testing.expectEqual(@as(u64, 0), w.stats.restart_windows);
    try std.testing.expectEqual(@as(u64, 1), e.guards.windows);
    try std.testing.expectEqual(@as(u64, 1), e.guards.releases);
    try std.testing.expect(try walSize(s1_path) > before);
    // Released: a checkpoint copies the appended frames, and without a
    // guard the next write restarts m1's WAL inside its window again.
    e.guard = .off;
    for ([_][:0]const u8{ "main", "m1" }) |schema| {
        const done = try passiveCheckpoint(w, schema);
        try std.testing.expectEqual(done.log, done.done);
    }
    try crossCommit(w, 3);
    try std.testing.expectEqual(@as(u64, 1), w.stats.restart_windows);
    try std.testing.expectEqual(@as(i64, 3), try count(w, "select count(*) from m1.t"));
    try std.testing.expect(try integrityOk(w));
}

/// Test hooks only: a writer over main and s1 whose s1 WAL is fully copied
/// (its restart pending) and that has just guarded s1 (`CWAL_GUARD`).
fn guardedWriter(paths: *Paths, tmp: *std.testing.TmpDir) !*cwal.Conn {
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    return guardWriter(paths);
}

fn guardWriter(paths: *const Paths) !*cwal.Conn {
    const w = try copiedWriter(paths);
    errdefer w.close();
    w.autoCheckpoint();
    try std.testing.expect(w.guard_open and w.guarded[1]);
    return w;
}

/// A writer over `paths` whose WALs are fully copied: every restart pending.
fn copiedWriter(paths: *const Paths) !*cwal.Conn {
    var options = writer;
    options.autocheckpoint = 1000;
    const w = try cwal.Conn.open(paths.slice(), options);
    errdefer w.close();
    try crossCommit(w, 1);
    for ([_][:0]const u8{ "main", "m1" }) |schema| {
        const done = try passiveCheckpoint(w, schema);
        try std.testing.expectEqual(done.log, done.done);
    }
    return w;
}

/// A TRUNCATE checkpoint of `path` by a plain connection (no busy wait):
/// SQLITE_BUSY while any handle holds read marks 1..4 on it.
fn truncateCheckpoint(path: [:0]const u8) !c_int {
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK) return error.Sqlite;
    // A fresh connection learns the database is in WAL mode on its first read.
    if (c.sqlite3_exec(db, "select count(*) from sqlite_schema", null, null, null) != c.SQLITE_OK) return error.Sqlite;
    var log: c_int = -1;
    const rc = c.sqlite3_wal_checkpoint_v2(db, "main", c.SQLITE_CHECKPOINT_TRUNCATE, &log, null);
    return if (rc == c.SQLITE_OK and log != 0) error.NotTruncated else rc;
}

/// `sqlite3_exec` without `Conn.exec`'s statement-end release, as a caller
/// stepping SQLite directly: only the guard's other release points apply.
fn rawExec(conn: *cwal.Conn, sql: [:0]const u8) !void {
    if (c.sqlite3_exec(conn.db, sql.ptr, null, null, null) != c.SQLITE_OK) return error.Sqlite;
}

const GuardExit = enum {
    write_commit,
    write_commit_open_query,
    read_commit,
    read_rollback,
    read_autocommit,
    read_release,
    failed_autocommit_write,
    failed_write_rollback,
    refused_commit,
    temp_commit,
    writer_checkpoint,
    empty_commit,
    empty_rollback,
};

test "experiment: the writer's guard is released on every transaction exit and error path" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const e = &cwal.experiment;
    guardOn();
    defer experimentDefaults();
    for (std.enums.values(GuardExit)) |exit| {
        errdefer std.debug.print("exit path: {s}\n", .{@tagName(exit)});
        e.guards = .{};
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var paths: Paths = .{};
        const w = try guardedWriter(&paths, &tmp);
        defer w.close();
        // Later commits must not take a new guard: only the release counts.
        e.guard = .off;
        defer e.guard = .on;
        switch (exit) {
            .write_commit => try crossCommit(w, 2),
            .write_commit_open_query => {
                // A query still stepping keeps the writer's read
                // transaction open past the commit: only phase two ends
                // the guard.
                var stmt: ?*c.sqlite3_stmt = null;
                try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(w.db, "select k from main.t", -1, &stmt, null));
                defer _ = c.sqlite3_finalize(stmt);
                try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(stmt));
                try w.exec("begin");
                try w.exec("insert into main.t values (2, 'x')");
                try w.exec("insert into m1.t values (2, 'x')");
                try w.writeMarkers();
                defer w.endCommit();
                try rawExec(w, "commit");
                try std.testing.expect(!w.guard_open);
            },
            .read_commit => {
                try w.exec("begin");
                _ = try count(w, "select count(*) from m1.t");
                try std.testing.expect(w.guard_open);
                try w.exec("commit");
            },
            .read_rollback => {
                try w.exec("begin");
                _ = try count(w, "select count(*) from m1.t");
                try w.exec("rollback");
            },
            .read_autocommit => _ = try count(w, "select count(*) from m1.t"),
            .read_release => {
                try w.exec("savepoint s");
                _ = try count(w, "select count(*) from main.t");
                try w.exec("release s");
            },
            .failed_autocommit_write => try std.testing.expectError(error.Sqlite, w.exec("insert into m1.t values (1, 'dup')")),
            .failed_write_rollback => {
                try w.exec("begin");
                try w.exec("insert into main.t values (2, 'x')");
                try std.testing.expectError(error.Sqlite, w.exec("insert into m1.t values (1, 'dup')"));
                try w.exec("rollback");
            },
            .refused_commit => {
                // A cross-file commit without markers: the commit hook
                // refuses it and SQLite rolls it back.
                try w.exec("begin");
                try w.exec("insert into main.t values (2, 'x')");
                try w.exec("insert into m1.t values (2, 'x')");
                try std.testing.expectError(error.Sqlite, rawExec(w, "commit"));
                try std.testing.expect(!w.guard_open);
                w.rollbackOpen();
                w.violation = false;
            },
            .temp_commit => {
                try w.exec("begin");
                try w.exec("create temp table scratch(a)");
                try rawExec(w, "commit");
            },
            .writer_checkpoint => _ = try passiveCheckpoint(w, "m1"),
            .empty_commit, .empty_rollback => {
                // An empty transaction takes no lock and runs no commit
                // hook: the statement that ends it releases the guard.
                try w.exec("begin");
                try std.testing.expect(w.guard_open);
                try w.exec(if (exit == .empty_commit) "commit" else "rollback");
            },
        }
        try std.testing.expect(!w.guard_open);
        try std.testing.expect(!w.guarded[1]);
        try std.testing.expectEqual(@as(u64, 1), e.guards.releases);
        try std.testing.expect(try integrityOk(w));
    }
}

test "experiment: the guard refuses other handles' WAL restarts until it is released" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const e = &cwal.experiment;
    guardOn();
    defer experimentDefaults();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    const w = try guardedWriter(&paths, &tmp);
    defer w.close();
    // The guard holds a read mark on s1, so no handle can restart or
    // truncate its WAL; main is not guarded.
    try std.testing.expectEqual(c.SQLITE_BUSY, try truncateCheckpoint(paths.buf[1][0..paths.list[1].len :0]));
    try std.testing.expect(w.guard_open);
    e.guard = .off;
    try crossCommit(w, 2);
    try std.testing.expect(!w.guard_open);
    try std.testing.expectEqual(c.SQLITE_OK, try truncateCheckpoint(paths.buf[1][0..paths.list[1].len :0]));
}

test "experiment: holding the set alone closes the writer's guard connection" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    guardOn();
    defer experimentDefaults();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    const w = try guardedWriter(&paths, &tmp);
    defer w.close();
    // The guard connection shares `-alive` like any other handle: disabling
    // CWAL (`holdAlone`) would find the set busy if it stayed open.
    try std.testing.expect(try w.holdAlone());
    try std.testing.expect(w.guard == null and !w.guard_open);
    try w.releaseAlone();
    // The next write opens it again.
    w.autoCheckpoint();
    try std.testing.expect(w.guard_open and w.guarded[1]);
    try std.testing.expect(try integrityOk(w));
}

test "experiment: the guard is taken only with the resets on and has no size cap by default" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const e = &cwal.experiment;
    guardOn();
    defer experimentDefaults();
    try std.testing.expectEqual(@as(u64, 0), e.guard_max_pct);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    const w = try copiedWriter(&paths);
    defer w.close();
    // Without the resets, a guarded WAL would only grow: no guard.
    e.reset = .off;
    w.autoCheckpoint();
    try std.testing.expect(!w.guard_open);
    try std.testing.expectEqual(@as(u64, 0), e.guards.acquires);
    // With them (refused), the pending restart is guarded, uncapped.
    e.reset = .pending;
    w.autoCheckpoint();
    try std.testing.expect(w.guard_open and w.guarded[1]);
    try std.testing.expectEqual(@as(u64, 0), e.guards.capped);
    // The optional cap: a WAL at 100% of the autocheckpoint size or more
    // is left to selective admission.
    e.guard_max_pct = 100;
    w.autocheckpoint = 1;
    w.autoCheckpoint();
    try std.testing.expect(!w.guard_open);
    try std.testing.expectEqual(@as(u64, 1), e.guards.capped);
    try std.testing.expect(try integrityOk(w));
}

test "experiment: a writer's death releases its guard's read marks" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    // Only plain connections touch the set before the fork, and they are
    // closed: the child inherits no open files or POSIX lock state.
    try createMember(try paths.add(&tmp.sub_path, "main.db"));
    try createMember(try paths.add(&tmp.sub_path, "s1.db"));
    var to_parent: [2]c_int = undefined;
    var to_child: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&to_parent));
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&to_child));
    const pid = std.c.fork();
    if (pid == 0) {
        // Child: guard s1, report, then die without closing anything.
        _ = std.c.close(to_parent[0]);
        _ = std.c.close(to_child[1]);
        guardOn();
        const w = guardWriter(&paths) catch std.c._exit(2);
        const ok: u8 = if (w.guard_open and w.guarded[1]) 1 else 0;
        _ = std.c.write(to_parent[1], @ptrCast(&ok), 1);
        var go: u8 = 0;
        _ = std.c.read(to_child[0], @ptrCast(&go), 1);
        std.c._exit(0);
    }
    try std.testing.expect(pid > 0);
    // Only the child writes to the parent and reads from it: a child that
    // dies early ends the parent's read instead of blocking it.
    _ = std.c.close(to_parent[1]);
    _ = std.c.close(to_child[0]);
    defer _ = std.c.close(to_parent[0]);
    defer _ = std.c.close(to_child[1]);
    var ok: u8 = 0;
    try std.testing.expectEqual(@as(isize, 1), std.c.read(to_parent[0], @ptrCast(&ok), 1));
    try std.testing.expectEqual(@as(u8, 1), ok);
    // The live child's guard refuses the truncation; its death ends it.
    try std.testing.expectEqual(c.SQLITE_BUSY, try truncateCheckpoint(paths.buf[1][0..paths.list[1].len :0]));
    const go: u8 = 1;
    _ = std.c.write(to_child[1], @ptrCast(&go), 1);
    var status: c_int = 0;
    try std.testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
    try std.testing.expectEqual(c.SQLITE_OK, try truncateCheckpoint(paths.buf[1][0..paths.list[1].len :0]));
}

test "test hooks are compiled in only when the build asks for them" {
    try std.testing.expectEqual(@import("cwal_options").test_hooks, cwal.hooks);
    if (!cwal.hooks) {
        try std.testing.expect(!cwal.fault.mutated("no-gate"));
        try std.testing.expect(!cwal.fault.shouldFail("write-wal"));
        try std.testing.expect(!cwal.fault.powerLoss());
    }
}
