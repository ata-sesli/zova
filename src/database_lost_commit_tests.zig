//! After a crash, a file of the set lost its WAL, or the end of it (#937).
//! Recovery takes back only what the crash can have interrupted: if a later
//! commit shows that the missing one was finished, the open is refused and
//! every file stays as it is. Built with CWAL's test hooks (build.zig:
//! test-cwal-membership).

const std = @import("std");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const test_child = @import("test_child.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Database = zova.Database;
const setMutation = membership.setMutation;

pub const names = [_][]const u8{ "m.zova", "a.zova", "b.zova", "c.zova" };
const schemas = [_][]const u8{ "main", "vector_store", "vector_store_b", "vector_store_c" };
const m = 1;
const a = 2;
const b = 4;
const c = 8;
pub const all = m | a | b | c;
/// The commit also makes each of its files larger, which writes its page 1.
const grow = 16;
/// After the commit, a checkpoint of `c` alone: the next commit starts its WAL
/// again.
const copy_c = 32;

/// Commit `i`, from 1, writes the number `i` into each file of `masks[i - 1]`,
/// a file per bit. A text, because a child process gets it as an argument.
fn commitDie(main: [:0]const u8, masks: [:0]const u8) !void {
    var db = try membership.openWaiting(main);
    for (masks, 1..) |mask, i| try write(&db, mask - '0', i);
    test_child.exit(7);
}

fn write(db: *Database, mask: usize, value: usize) !void {
    try db.exec("begin");
    for (schemas, 0..) |schema, i| {
        if (mask & (@as(usize, 1) << @intCast(i)) == 0) continue;
        var buf: [100]u8 = undefined;
        try db.exec(try std.fmt.bufPrintSentinel(&buf, "insert into {s}.x values ({d})", .{ schema, value }, 0));
        if (mask & grow != 0) try db.exec(try std.fmt.bufPrintSentinel(&buf, "insert into {s}.y values (zeroblob(20000))", .{schema}, 0));
    }
    try db.exec("commit");
    if (mask & copy_c != 0) _ = try cwal_set.checkpoint(db.cwal_conn.?, 3, .passive);
}

pub const Set = struct {
    d: membership.Dir,
    main: [:0]const u8,
    replicated: bool,

    pub fn init(set: *Set, masks: []const u8, replicated: bool) !void {
        return set.initIn(membership.Dir.init(), masks, replicated);
    }

    /// Takes `dir`, which is empty.
    pub fn initIn(set: *Set, dir: membership.Dir, masks: []const u8, replicated: bool) !void {
        set.d = dir;
        errdefer set.d.deinit();
        set.main = try set.d.path(names[0]);
        set.replicated = replicated;
        try membership.createSet(set.main, try set.d.path(names[1]));
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            for ([_][]const u8{ "b", "c" }, names[2..]) |store, name| {
                const path = try set.d.path(name);
                try zova.createVectorStore(path);
                try db.bindNamedStore(.vector, store, path);
            }
            try db.exec("create table x(v); create table vector_store.x(v); create table vector_store_b.x(v); create table vector_store_c.x(v)");
            try db.exec("create table y(v); create table vector_store.y(v); create table vector_store_b.y(v); create table vector_store_c.y(v)");
            if (replicated) try db.enableReplication(.{});
        }
        var text: [16]u8 = undefined;
        for (masks, 0..) |mask, i| text[i] = '0' + mask;
        text[masks.len] = 0;
        var child = try test_child.spawn(commitDie, .{ set.main, text[0..masks.len :0] }, .{});
        try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
    }

    pub fn deinit(set: *Set) void {
        set.d.deinit();
    }

    pub fn walName(set: *const Set, buf: []u8, file: usize) ![]const u8 {
        return std.fmt.bufPrint(buf, "{s}{s}", .{ names[file], if (set.replicated) "-zwal" else "-wal" });
    }

    pub fn read(set: *Set, name: []const u8) !?[]u8 {
        return set.d.tmp.dir.readFileAlloc(io, name, gpa, .limited(16 << 20)) catch |err| if (err == error.FileNotFound) null else err;
    }

    /// The WAL of `file` as it was. The caller frees it.
    pub fn damage(set: *Set, file: usize, how: Damage) ![]u8 {
        var buf: [32]u8 = undefined;
        const wal = try set.walName(&buf, file);
        const bytes = (try set.read(wal)).?;
        errdefer gpa.free(bytes);
        switch (how) {
            .deleted => try set.d.tmp.dir.deleteFile(io, wal),
            .cut => try set.d.tmp.dir.writeFile(io, .{ .sub_path = wal, .data = bytes[0..endBeforeLast(bytes)] }),
        }
        return bytes;
    }

    fn restore(set: *Set, file: usize, bytes: []const u8) !void {
        var buf: [32]u8 = undefined;
        try set.d.tmp.dir.writeFile(io, .{ .sub_path = try set.walName(&buf, file), .data = bytes });
    }

    /// The file and what belongs to it, as the refusal advises.
    fn moveAway(set: *Set, file: usize) !void {
        for ([_][]const u8{ "", "-wal", "-zwal", "-cwal-own" }) |suffix| {
            var from: [32]u8 = undefined;
            var to: [32]u8 = undefined;
            set.d.tmp.dir.rename(try std.fmt.bufPrint(&from, "{s}{s}", .{ names[file], suffix }), set.d.tmp.dir, try std.fmt.bufPrint(&to, "away{s}", .{suffix}), io) catch |err| if (err != error.FileNotFound) return err;
        }
    }

    /// Every file that holds data. Free with `freeAll`.
    pub fn readAll(set: *Set) ![2 * names.len]?[]u8 {
        var files: [2 * names.len]?[]u8 = @splat(null);
        errdefer freeAll(files);
        for (names, 0..) |name, i| {
            var buf: [32]u8 = undefined;
            files[2 * i] = try set.read(name);
            files[2 * i + 1] = try set.read(try set.walName(&buf, i));
        }
        return files;
    }

    /// The commits in each file, as in `commitDie`'s masks.
    pub fn expectCommits(set: *Set, masks: []const u8) !void {
        var db = try membership.openWaiting(set.main);
        defer db.deinit();
        try expectIn(&db, masks, all);
        try membership.expectHealthy(&db);
    }
};

pub fn freeAll(files: [2 * names.len]?[]u8) void {
    for (files) |file| if (file) |bytes| gpa.free(bytes);
}

pub fn expectIn(db: *Database, masks: []const u8, files: usize) !void {
    for (schemas, 0..) |schema, i| {
        const bit = @as(usize, 1) << @intCast(i);
        if (files & bit == 0) continue;
        errdefer std.debug.print("in {s}\n", .{names[i]});
        var buf: [100]u8 = undefined;
        var stmt = try db.prepare(try std.fmt.bufPrintSentinel(&buf, "select v from {s}.x order by v", .{schema}, 0));
        defer stmt.deinit();
        for (masks, 1..) |mask, value| {
            if (mask & bit == 0) continue;
            try testing.expectEqual(.row, try stmt.step());
            try testing.expectEqual(@as(i64, @intCast(value)), stmt.columnInt64(0));
        }
        try testing.expectEqual(.done, try stmt.step());
    }
}

/// `cut`: the last commit is gone.
const Damage = enum { deleted, cut };

fn endBeforeLast(wal: []const u8) usize {
    const frame = 24 + @as(usize, std.mem.readInt(u32, wal[8..12], .big));
    var ends: [2]usize = .{ 32, 32 };
    var at: usize = 32;
    while (at + frame <= wal.len) : (at += frame) {
        // A WAL that started again has older frames after its end.
        if (!std.mem.eql(u8, wal[at + 8 ..][0..8], wal[16..24])) break;
        if (std.mem.readInt(u32, wal[at + 4 ..][0..4], .big) != 0) ends = .{ ends[1], at + frame };
    }
    return ends[0];
}

const Case = struct {
    masks: []const u8,
    file: usize,
    how: Damage,
};

/// The missing commit has a later one in another of its files, or a file has
/// two commits that the damaged one lacks.
const refused = [_]Case{
    // The case of #937: 3 is in main and `b` only.
    .{ .masks = &.{ all, a | b | c, m | b }, .file = 3, .how = .deleted },
    .{ .masks = &.{ all, a | b | c, m | b }, .file = 3, .how = .cut },
    // Main lacks it.
    .{ .masks = &.{ all, m | a | c, a | b }, .file = 0, .how = .deleted },
    .{ .masks = &.{ all, m | a | c, a | b }, .file = 0, .how = .cut },
    // The later one is in a single file, and outside a set's commit.
    .{ .masks = &.{ all, all, b }, .file = 3, .how = .deleted },
    .{ .masks = &.{ all, all, b }, .file = 3, .how = .cut },
    // Nothing is later than the missing ones, but they are two or more.
    .{ .masks = &.{ all, all }, .file = 3, .how = .deleted },
    .{ .masks = &.{ all, all, all }, .file = 0, .how = .deleted },
    .{ .masks = &.{ all, m | c, b | c }, .file = 3, .how = .deleted },
    // `c` has both of them, and `a` and `b` have the older one.
    .{ .masks = &.{ all, m | c }, .file = 0, .how = .deleted },
};

/// Index in `refused` of the first case without a later commit.
const only_missing = 6;

/// Every file that has the missing commit has a later one, and none of those
/// names the damaged file: only the older commits in the WALs show it.
const hidden = [_]Case{
    .{ .masks = &.{ all, all, m | a | b }, .file = 3, .how = .deleted },
    .{ .masks = &.{ all, all, m | a | b }, .file = 3, .how = .cut },
    .{ .masks = &.{ all, all, a | b | c }, .file = 0, .how = .deleted },
    .{ .masks = &.{ all, all, a | b | c }, .file = 0, .how = .cut },
    // Only one WAL still names it, under several later commits.
    .{ .masks = &.{ all, b | c, a | b, m | a, m | b }, .file = 3, .how = .cut },
    // The first page 1 in the WALs comes after the commits that show it.
    .{ .masks = &.{ all, all, m | a | b | grow }, .file = 3, .how = .deleted },
    .{ .masks = &.{ all, all, a | b | c | grow }, .file = 0, .how = .cut },
};

/// Index in `refused` of a case in which a file has both missing commits, and
/// another one only the older.
const both_in_one = 9;

/// Index in `hidden` of the first case in which the files grow.
const grown = 5;

fn expectRefused(set: *Set, case: Case) !void {
    const before = try set.readAll();
    defer freeAll(before);
    for ([_]bool{ false, true }) |read_only| {
        try testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(set.main, .{ .read_only = read_only }));
        const detail = zova.takeErrorDetail(error.CommitSetNeedsRepair) orelse return error.TestUnexpectedResult;
        errdefer std.debug.print("{s}\n", .{detail});
        var buf: [64]u8 = undefined;
        var wal: [32]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, detail, try std.fmt.bufPrint(&buf, "{s} lacks a commit", .{names[case.file]})) != null);
        try testing.expect(std.mem.indexOf(u8, detail, try std.fmt.bufPrint(&buf, "{s} was lost, cut short", .{try set.walName(&wal, case.file)})) != null);
        try testing.expectEqual(!set.replicated, std.mem.indexOf(u8, detail, "zova salvage") != null);
        try testing.expectEqual(case.file != 0, std.mem.indexOf(u8, detail, "zova drop-lost-stores") != null);
        const after = try set.readAll();
        defer freeAll(after);
        // SQLite makes an empty WAL where there is none.
        for (before, after) |x, y| try testing.expectEqualSlices(u8, x orelse "", y orelse "");
    }
}

test "#937: a set whose file lacks a finished commit is refused, unchanged, and opens with the WAL back" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (refused ++ hidden, 0..) |case, i| for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("case {d}, replicated {}\n", .{ i, replicated });
        var set: Set = undefined;
        try set.init(case.masks, replicated);
        defer set.deinit();
        const wal = try set.damage(case.file, case.how);
        defer gpa.free(wal);
        try expectRefused(&set, case);
        try set.restore(case.file, wal);
        try set.expectCommits(case.masks);
    };
}

test "#937: what the refusal advises keeps every commit of the other files" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (refused ++ hidden, 0..) |case, i| for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("case {d}, replicated {}\n", .{ i, replicated });
        var set: Set = undefined;
        try set.init(case.masks, replicated);
        defer set.deinit();
        gpa.free(try set.damage(case.file, case.how));
        const others = all & ~(@as(usize, 1) << @intCast(case.file));
        if (!replicated) {
            var db = try Database.openRefusedCwalSetForSalvageWithExtensions(set.main, zova.ExtensionRegistry.empty());
            defer db.deinit();
            try expectIn(&db, case.masks, others);
        }
        if (case.file == 0) continue;
        try set.moveAway(case.file);
        var result = try Database.dropLostStores(gpa, set.main, &.{.{ .kind = .vector, .name = "c" }}, .{ .confirm_data_loss = true });
        result.deinit(gpa);
        var db = try membership.openWaiting(set.main);
        defer db.deinit();
        try expectIn(&db, case.masks, others);
    };
}

test "#937: a commit that a crash can have interrupted is taken back in every file" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Kept = struct { case: Case, left: []const u8 };
    for ([_]Kept{
        // Only the newest commit is missing: as after a crash.
        .{ .case = .{ .masks = &.{ all, all }, .file = 3, .how = .cut }, .left = &.{all} },
        .{ .case = .{ .masks = &.{ all, all }, .file = 0, .how = .cut }, .left = &.{all} },
        .{ .case = .{ .masks = &.{ all, a | b }, .file = 1, .how = .cut }, .left = &.{all} },
        // The newest in its files, with a later commit in the others.
        .{ .case = .{ .masks = &.{ all, m | a, b | c }, .file = 1, .how = .cut }, .left = &.{ all, 0, b | c } },
        // A later commit without a file of the missing one proves nothing.
        .{ .case = .{ .masks = &.{ all, a | c, m | b }, .file = 3, .how = .cut }, .left = &.{ all, 0, m | b } },
    }, 0..) |kept, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var set: Set = undefined;
        try set.init(kept.case.masks, false);
        defer set.deinit();
        gpa.free(try set.damage(kept.case.file, kept.case.how));
        try set.expectCommits(kept.left);
    }
}

/// The last commit of `masks` died after it reached main, and before it
/// reached `behind`. It does not name `file`, which then lost the one before.
const Under = struct {
    masks: []const u8,
    behind: []const usize,
    file: usize,

    fn damage(case: Under, set: *Set, how: Damage) ![]u8 {
        for (case.behind) |file| gpa.free(try set.damage(file, .cut));
        return set.damage(case.file, how);
    }
};

const under = [_]Under{
    .{ .masks = &.{ all, m | a, m | b }, .behind = &.{2}, .file = 1 },
    .{ .masks = &.{ all, m | a | b, m | b }, .behind = &.{2}, .file = 1 },
    .{ .masks = &.{ all, all, m | b | c }, .behind = &.{3}, .file = 1 },
    .{ .masks = &.{ all, all, m | b | c }, .behind = &.{ 2, 3 }, .file = 1 },
};

test "#937: an interrupted commit over a finished one that a file lacks: refused, and only the interrupted one is taken back" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (under, 0..) |case, i| for ([_]Damage{ .deleted, .cut }) |how| for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("case {d}, {t}, replicated {}\n", .{ i, how, replicated });
        const left = [_]u8{ case.masks[0], case.masks[1] };
        var set: Set = undefined;
        try set.init(case.masks, replicated);
        defer set.deinit();
        const wal = try case.damage(&set, how);
        defer gpa.free(wal);
        try expectRefused(&set, .{ .masks = case.masks, .file = case.file, .how = how });
        if (how == .cut) {
            try set.restore(case.file, wal);
            try set.expectCommits(&left);
            continue;
        }
        // Without the file, the finished commit stays in the others.
        try set.moveAway(case.file);
        var result = try Database.dropLostStores(gpa, set.main, &.{.{ .kind = .vector }}, .{ .confirm_data_loss = true });
        result.deinit(gpa);
        var db = try membership.openWaiting(set.main);
        defer db.deinit();
        try expectIn(&db, &left, all & ~(@as(usize, 1) << @intCast(case.file)));
    };
}

test "#937 mutation listed-unasked: an open takes back a finished commit under an interrupted one" {
    if (!cwal_set.available) return error.SkipZigTest;
    const case = under[0];
    var set: Set = undefined;
    try set.init(case.masks, false);
    defer set.deinit();
    gpa.free(try case.damage(&set, .cut));
    setMutation("listed-unasked");
    defer setMutation("");
    try set.expectCommits(case.masks[0..1]);
}

/// The last commit died before it reached `b`, and main lost commit 2, which
/// `c` has in its file only: its WAL starts with commit 3.
const copied = [_]u8{ all, m | a | c | copy_c, b | c, b | c };

/// The WAL of main as it was. The caller frees it.
fn damageCopied(set: *Set) ![]u8 {
    gpa.free(try set.damage(2, .cut));
    return set.damage(0, .cut);
}

test "#937: a finished commit over the one that a file lacks, and an interrupted one over both: refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("replicated {}\n", .{replicated});
        var set: Set = undefined;
        try set.init(&copied, replicated);
        defer set.deinit();
        const wal = try damageCopied(&set);
        defer gpa.free(wal);
        try expectRefused(&set, .{ .masks = &copied, .file = 0, .how = .cut });
        try set.restore(0, wal);
        try set.expectCommits(copied[0..3]);
    }
}

test "#937 mutation dropped-same-pass: an open takes finished commits back" {
    if (!cwal_set.available) return error.SkipZigTest;
    {
        const case = refused[both_in_one];
        var set: Set = undefined;
        try set.init(case.masks, false);
        defer set.deinit();
        gpa.free(try set.damage(case.file, case.how));
        setMutation("dropped-same-pass");
        defer setMutation("");
        try set.expectCommits(&.{});
    }
    var set: Set = undefined;
    try set.init(&copied, false);
    defer set.deinit();
    gpa.free(try damageCopied(&set));
    setMutation("dropped-same-pass");
    defer setMutation("");
    // Half of commit 2.
    try set.expectCommits(&.{ all, c, b | c });
}

/// Child: the interrupted commit of `under[0]`, killed at step `n` of it.
fn dieInLast(main: [:0]const u8, n: u32) !void {
    var db = try membership.openWaiting(main);
    try write(&db, all, 1);
    try write(&db, m | a, 2);
    steps_left = n;
    cwal.test_delay.point_hook = dieAtStep;
    try write(&db, m | b, 3);
    cwal.test_delay.point_hook = null;
    test_child.exit(7);
}

var steps_left: u32 = 0;

fn dieAtStep(_: []const u8) void {
    steps_left -|= 1;
    if (steps_left == 0) test_child.exit(9);
}

fn hasLast(set: *Set, file: usize) !bool {
    var db = try zova.openSqliteReadOnly(try set.d.path(names[file]));
    defer db.deinit();
    var stmt = try db.prepare("select count(*) from x where v = 3");
    defer stmt.deinit();
    try testing.expectEqual(.row, try stmt.step());
    return stmt.columnInt64(0) == 1;
}

test "#937: a finished commit under one that was killed at any step, and a file without its WAL" {
    if (!cwal_set.available) return error.SkipZigTest;
    var half: u32 = 0;
    for (1..200) |n| {
        errdefer std.debug.print("killed at step {d}\n", .{n});
        var set: Set = undefined;
        try set.init(&.{}, false);
        defer set.deinit();
        var child = try test_child.spawn(dieInLast, .{ set.main, @as(u32, @intCast(n)) }, .{});
        const end = try child.wait();
        if (std.meta.eql(end, .{ .exited = 7 })) break;
        try testing.expectEqual(test_child.Result{ .exited = 9 }, end);
        const in_main = try hasLast(&set, 0);
        const in_b = try hasLast(&set, 2);
        const wal = try set.damage(1, .cut);
        defer gpa.free(wal);
        if (!in_main or in_b) continue;
        half += 1;
        try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
        try set.restore(1, wal);
        try set.expectCommits(&.{ all, m | a });
    } else return error.TestUnexpectedResult;
    try testing.expect(half > 0);
}

test "#937 mutation finished-undone: an open takes finished commits from files that are whole" {
    if (!cwal_set.available) return error.SkipZigTest;
    const case = refused[0];
    var set: Set = undefined;
    try set.init(case.masks, false);
    defer set.deinit();
    gpa.free(try set.damage(case.file, case.how));
    setMutation("finished-undone,dropped-twice,hidden-lack");
    defer setMutation("");
    var db = try membership.openWaiting(set.main);
    defer db.deinit();
    // Half of commit 2, and nothing says so.
    try expectIn(&db, &.{ m | b, b, m | b }, m | b);
    try testing.expect(std.meta.isError(expectIn(&db, case.masks, a)));
}

test "#937 mutation hidden-lack: a later commit hides that a file lost one" {
    if (!cwal_set.available) return error.SkipZigTest;
    const case = hidden[0];
    var set: Set = undefined;
    try set.init(case.masks, false);
    defer set.deinit();
    gpa.free(try set.damage(case.file, case.how));
    setMutation("hidden-lack");
    defer setMutation("");
    var db = try membership.openWaiting(set.main);
    defer db.deinit();
    try expectIn(&db, case.masks, m | a | b);
    try testing.expect(std.meta.isError(expectIn(&db, case.masks, c)));
}

test "#937 mutation hidden-by-growth: a later commit hides it if it makes the files larger" {
    if (!cwal_set.available) return error.SkipZigTest;
    const case = hidden[grown];
    var set: Set = undefined;
    try set.init(case.masks, false);
    defer set.deinit();
    gpa.free(try set.damage(case.file, case.how));
    setMutation("hidden-by-growth");
    defer setMutation("");
    var db = try membership.openWaiting(set.main);
    defer db.deinit();
    try expectIn(&db, case.masks, m | a | b);
    try testing.expect(std.meta.isError(expectIn(&db, case.masks, c)));
}

test "#937 mutation dropped-twice: an open takes back two finished commits" {
    if (!cwal_set.available) return error.SkipZigTest;
    const case = refused[only_missing];
    var set: Set = undefined;
    try set.init(case.masks, false);
    defer set.deinit();
    gpa.free(try set.damage(case.file, case.how));
    setMutation("dropped-twice");
    defer setMutation("");
    try set.expectCommits(&.{});
}

test "#937 mutation lacking-unnamed: the refusal does not name the file" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Case{ refused[0], refused[4], refused[only_missing] }) |case| {
        var set: Set = undefined;
        try set.init(case.masks, false);
        defer set.deinit();
        gpa.free(try set.damage(case.file, case.how));
        setMutation("lacking-unnamed");
        defer setMutation("");
        try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
        try testing.expect(zova.takeErrorDetail(error.CommitSetNeedsRepair) == null);
    }
}

/// Child: a store is unbound and bound again at once, so that it gets the slot
/// of a store that a commit in another one's WAL still names. It dies when
/// main has the note of the bind, or once the bind is whole.
fn rebindDie(main: [:0]const u8, store: [:0]const u8, whole: bool) !void {
    var db = try membership.openWaiting(main);
    try write(&db, all, 1);
    try db.unbindNamedStore(.vector, "c");
    if (!whole) cwal.test_delay.point_hook = dieAtNote;
    try db.bindNamedStore(.vector, "c", store);
    test_child.exit(8);
}

fn dieAtNote(point: []const u8) void {
    if (std.mem.eql(u8, point, "bind-pending")) test_child.exit(7);
}

fn rebound(whole: bool) !void {
    var set: Set = undefined;
    try set.init("", false);
    defer set.deinit();
    const store = try set.d.path(names[3]);
    var child = try test_child.spawn(rebindDie, .{ set.main, store, whole }, .{});
    try testing.expectEqual(test_child.Result{ .exited = if (whole) 8 else 7 }, try child.wait());
    var db = try membership.openWaiting(set.main);
    defer db.deinit();
    try expectIn(&db, &.{all}, if (whole) all else m | a | b);
}

test "#937: a store that is bound in the slot of another one lacks none of that one's commits" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    for ([_]bool{ false, true }) |whole| try rebound(whole);
}

test "#937 mutation hidden-pending-judged: a dead bind makes a whole set refused" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("hidden-pending-judged");
    defer setMutation("");
    try testing.expectError(error.CommitSetNeedsRepair, rebound(false));
}

/// Child: `a` gets rows in a table that look like the marker of commit 5000 in
/// every file, and then the marker table gets that table's page. If
/// `checkpointed`, a checkpoint copies the page 1 of that commit into the file,
/// but a reader keeps the WAL.
fn moveMarkerDie(main: [:0]const u8, checkpointed: bool) !void {
    var db = try membership.openWaiting(main);
    try db.exec("insert into vector_store.like_marker values (0, 5000, 15)");
    // One commit, so that the WAL has a single schema number.
    try db.exec("begin; drop table vector_store.like_outcome; drop table vector_store.like_marker; commit");
    // Main's marker is older than the other two.
    try write(&db, m | a | b, 1);
    var reader = try membership.openWaiting(main);
    if (checkpointed) {
        try reader.exec("begin");
        try expectIn(&reader, &.{m | a | b}, m | a | b);
    }
    try write(&db, a | b, 2);
    if (checkpointed) _ = try db.checkpoint(.passive);
    test_child.exit(7);
}

fn movedMarker(checkpointed: bool) !void {
    var set: Set = undefined;
    set.d = membership.Dir.init();
    defer set.d.deinit();
    set.main = try set.d.path(names[0]);
    set.replicated = false;
    const store = try set.d.path(names[1]);
    try zova.createVectorStore(store);
    {
        // Before the bind, which makes the marker table.
        var plain = try @import("sqlite.zig").Database.open(store);
        defer plain.deinit();
        try plain.exec("create table x(v); create table like_marker(k integer primary key, a, b); create table like_outcome(v)");
    }
    {
        var db = try Database.create(set.main);
        defer db.deinit();
        try db.bindVectorStore(store);
        const other = try set.d.path(names[2]);
        try zova.createVectorStore(other);
        try db.bindNamedStore(.vector, "b", other);
        try db.exec("create table x(v); create table vector_store_b.x(v)");
    }
    const before = try markerRoot(store);
    var child = try test_child.spawn(moveMarkerDie, .{ set.main, checkpointed }, .{});
    try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
    if (checkpointed) {
        // The file has the page 1 that the WAL has too.
        const file = (try set.read(names[1])).?;
        defer gpa.free(file);
        const wal = (try set.read(names[1] ++ "-wal")).?;
        defer gpa.free(wal);
        try testing.expectEqualSlices(u8, file[24..44], pageOne(wal).?[24..44]);
    }
    {
        var db = try membership.openWaiting(set.main);
        defer db.deinit();
        try expectIn(&db, &.{ m | a | b, a | b }, m | a | b);
    }
    try testing.expect(try markerRoot(store) < before);
}

/// The first page 1 in `wal`.
fn pageOne(wal: []const u8) ?[]const u8 {
    const size: usize = std.mem.readInt(u32, wal[8..12], .big);
    var at: usize = 32;
    while (at + 24 + size <= wal.len) : (at += 24 + size) {
        if (std.mem.readInt(u32, wal[at..][0..4], .big) == 1) return wal[at + 24 ..][0..size];
    }
    return null;
}

fn markerRoot(store: [:0]const u8) !i64 {
    var db = try @import("sqlite.zig").Database.open(store);
    defer db.deinit();
    var stmt = try db.prepare("select rootpage from sqlite_schema where name = '" ++ cwal.marker_table ++ "'");
    defer stmt.deinit();
    try testing.expectEqual(.row, try stmt.step());
    return stmt.columnInt64(0);
}

test "#937: rows that look like a marker, on the page that the marker table has now, name no commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |checkpointed| try movedMarker(checkpointed);
}

test "#937 mutation hidden-copied-schema: they do if a checkpoint copied page 1" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("hidden-copied-schema");
    defer setMutation("");
    try testing.expectError(error.CommitSetNeedsRepair, movedMarker(true));
}

test "#937 mutation hidden-moved-root: they do" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("hidden-moved-root");
    defer setMutation("");
    try testing.expectError(error.CommitSetNeedsRepair, movedMarker(false));
}
