//! Commits on one file that wait for each other share one sync (#953).
//! Built with CWAL's test hooks (build.zig: test-cwal-membership).

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const test_child = @import("test_child.zig");
const sqlite = @import("sqlite.zig");
const cwal_child = @import("cwal/child.zig");

const testing = std.testing;
const Database = zova.Database;

// ---- a process that runs one statement after another

/// A function of the program's own, which tells at once what it is given.
fn tell(context: ?*sqlite.c.sqlite3_context, argc: c_int, argv: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
    _ = argc;
    var out: [32]u8 = undefined;
    const value = sqlite.c.sqlite3_value_int64(argv[0]);
    test_child.parent.send(std.fmt.bufPrint(&out, "told {d}\n", .{value}) catch unreachable) catch {};
    sqlite.c.sqlite3_result_int64(context, value);
}

/// Answers each command with a line: `ok`, a number, or an error's name.
fn work(main: []const u8, busy_ms: u32) !void {
    const main_z = try testing.allocator.dupeSentinel(u8, main, 0);
    defer testing.allocator.free(main_z);
    var db = try Database.openWithOptions(main_z, .{ .busy_timeout_ms = busy_ms });
    defer db.deinit();
    try testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_function_v2(db.sqlite_db.handle, "tell", 1, sqlite.c.SQLITE_UTF8, null, tell, null, null, null));
    try test_child.parent.send("ready\n");
    var buffer: [4096]u8 = undefined;
    while (true) {
        const line = test_child.parent.read(buffer[0 .. buffer.len - 1]) catch return;
        if (line.len == 0 or line[0] == 'q') return;
        buffer[line.len] = 0;
        const sql = buffer[1..line.len :0];
        var out: [64]u8 = undefined;
        const answer = switch (line[0]) {
            'x' => if (db.exec(sql)) |_| "ok\n" else |err| try std.fmt.bufPrint(&out, "{t}\n", .{err}),
            // The first row, as soon as it is there; then the rest.
            'n' => number: {
                var stmt = db.sqlite_db.prepare(sql) catch |err| break :number try std.fmt.bufPrint(&out, "{t}\n", .{err});
                defer stmt.deinit();
                const row = stmt.step() catch |err| break :number try std.fmt.bufPrint(&out, "{t}\n", .{err});
                if (row != .row) break :number "none\n";
                try test_child.parent.send(try std.fmt.bufPrint(&out, "{d}\n", .{stmt.columnInt64(0)}));
                while (stmt.step() catch null) |next| if (next == .done) break;
                continue;
            },
            // Statements for so many milliseconds: how many, and the longest.
            'l' => loop: {
                const colon = std.mem.indexOfScalar(u8, sql, ':').?;
                const ms = try std.fmt.parseInt(i64, sql[0..colon], 10);
                const statement = try testing.allocator.dupeSentinel(u8, sql[colon + 1 ..], 0);
                defer testing.allocator.free(statement);
                const start = now();
                var n: u64 = 0;
                var longest: i64 = 0;
                while (now() - start < ms) : (n += 1) {
                    const before = now();
                    db.exec(statement) catch |err| break :loop try std.fmt.bufPrint(&out, "{t} after {d}, {d} ms\n", .{ err, n, now() - before });
                    longest = @max(longest, now() - before);
                }
                break :loop try std.fmt.bufPrint(&out, "{d} {d}\n", .{ n, longest });
            },
            's' => shared: {
                const stats = &db.cwal_conn.?.stats;
                break :shared try std.fmt.bufPrint(&out, "{d} {d} {d}\n", .{ stats.shared_commits, stats.group_syncs, stats.group_rewrites });
            },
            else => "what\n",
        };
        try test_child.parent.send(answer);
    }
}

/// Milliseconds.
fn now() i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(testing.io).nanoseconds, std.time.ns_per_ms));
}

const Worker = struct {
    child: test_child.Child,
    set: *Set,
    label: []const u8,
    buffer: [256]u8 = undefined,
    len: usize = 0,

    fn ask(w: *Worker, comptime kind: u8, sql: []const u8) !void {
        var buffer: [4096]u8 = undefined;
        buffer[0] = kind;
        @memcpy(buffer[1..][0..sql.len], sql);
        try w.child.send(buffer[0 .. sql.len + 1]);
    }

    /// The next line; null if none comes in time.
    fn answer(w: *Worker, ms: u64) !?[]const u8 {
        w.len = 0;
        while (w.len == 0 or w.buffer[w.len - 1] != '\n') {
            const more = try w.child.poll(w.buffer[w.len..], ms) orelse return null;
            w.len += more.len;
        }
        return w.buffer[0 .. w.len - 1];
    }

    fn expect(w: *Worker, want: []const u8) !void {
        errdefer std.debug.print("^ process {s}\n", .{w.label});
        try testing.expectEqualStrings(want, try w.answer(60_000) orelse "no answer");
    }

    /// It is at work, and nothing comes from it.
    fn expectWaits(w: *Worker) !void {
        errdefer std.debug.print("^ process {s}\n", .{w.label});
        if (try w.answer(150)) |line| try testing.expectEqualStrings("no answer", line);
    }

    fn write(w: *Worker, sql: []const u8) !void {
        try w.ask('x', sql);
        try w.expect("ok");
    }

    fn pointPath(w: *Worker, point: []const u8, comptime suffix: []const u8) ![:0]const u8 {
        return w.set.d.path(try std.fmt.allocPrint(w.set.d.arena.allocator(), "{s}.{s}." ++ suffix, .{ w.label, point }));
    }

    fn reached(w: *Worker, point: []const u8) !void {
        errdefer std.debug.print("^ process {s}, {s}\n", .{ w.label, point });
        try w.child.reaches(try w.pointPath(point, "reached"));
    }

    fn go(w: *Worker, point: []const u8) !void {
        (try std.Io.Dir.cwd().createFile(testing.io, try w.pointPath(point, "go"), .{})).close(testing.io);
    }

    fn end(w: *Worker) !void {
        try w.ask('q', "");
        try w.child.finish();
    }
};

const Set = struct {
    d: membership.Dir,
    main: [:0]const u8,
    /// Open from the start, so that the WAL is not empty: the commit that
    /// starts one shares nothing.
    first: ?Database = null,

    fn init(set: *Set) !void {
        set.* = .{ .d = .init(), .main = undefined };
        errdefer set.d.deinit();
        set.main = try set.d.path("main.zova");
        try membership.createSet(set.main, try set.d.path("store.zova"));
        var db = try membership.openWaiting(set.main);
        errdefer db.deinit();
        try db.exec("create table main.t(k integer primary key, v); create table vector_store.s(k integer primary key, v); insert into main.t values (0, 0)");
        set.first = db;
    }

    fn deinit(set: *Set) void {
        set.close();
        set.d.deinit();
    }

    fn close(set: *Set) void {
        if (set.first) |*db| db.deinit();
        set.first = null;
    }

    const Options = struct {
        busy_ms: u32 = 20_000,
        /// Hooks of this process, beside `group-always`: then it shares also
        /// if nobody waits, and a test knows which commits do.
        env: []const [2][]const u8 = &.{},
        mutate: []const u8 = "group-always",
        /// It dies while it opens the set.
        opens: bool = true,
    };

    fn worker(set: *Set, label: []const u8, options: Options) !Worker {
        var env: [8][2][]const u8 = undefined;
        env[0] = .{ "CWAL_MUTATE", options.mutate };
        env[1] = .{ "CWAL_LABEL", label };
        env[2] = .{ "CWAL_PAUSE_DIR", std.fs.path.dirname(set.main).? };
        @memcpy(env[3..][0..options.env.len], options.env);
        var w: Worker = .{
            .child = try cwal_child.spawn(work, .{ set.main, options.busy_ms }, .{ .env = env[0 .. 3 + options.env.len] }),
            .set = set,
            .label = label,
        };
        errdefer w.child.kill();
        if (options.opens) try w.expect("ready");
        return w;
    }

    /// What a handle opened now reads, and that the files are sound.
    fn expectRows(set: *Set, want: []const u8) !void {
        set.close();
        var db = try membership.openWaiting(set.main);
        defer db.deinit();
        try membership.expectHealthy(&db);
        var stmt = try db.sqlite_db.prepare("select group_concat(k, ' ') from (select k from main.t where k > 0 order by k)");
        defer stmt.deinit();
        try testing.expect(try stmt.step() == .row);
        try testing.expectEqualStrings(want, stmt.columnText(0));
    }
};

const count = "select count(*) from main.t";

// ---- one sync for several commits

test "#953: commits that wait for each other share a sync, and nobody sees them before it" {
    if (!cwal_set.available) return;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    var a = try set.worker("a", .{ .env = &.{.{ "CWAL_PAUSE", "group-marked-m0" }} });
    defer a.child.kill();
    var b = try set.worker("b", .{});
    defer b.child.kill();
    var d = try set.worker("d", .{});
    defer d.child.kill();
    var r = try set.worker("r", .{ .mutate = "" });
    defer r.child.kill();
    try a.ask('x', "insert into main.t values (1, 1)");
    try a.reached("group-marked-m0");
    // Both append beside the sync, and wait for the next one.
    try b.ask('x', "insert into main.t values (2, 2)");
    try b.expectWaits();
    try d.ask('x', "insert into main.t values (3, 3)");
    try d.expectWaits();
    // A reader neither waits nor sees them.
    try r.ask('n', count);
    try r.expect("1");
    try a.go("group-marked-m0");
    for ([_]*Worker{ &a, &b, &d }) |w| try w.expect("ok");
    try r.ask('n', count);
    try r.expect("4");
    // Two syncs for three commits.
    var syncs: u64 = 0;
    for ([_]*Worker{ &a, &b, &d }) |w| {
        try w.ask('s', "");
        const line = (try w.answer(60_000)).?;
        try testing.expect(line[0] == '1');
        syncs += line[2] - '0';
    }
    try testing.expectEqual(2, syncs);
    for ([_]*Worker{ &a, &b, &d, &r }) |w| try w.end();
    try set.expectRows("1 2 3");
}

// ---- a statement that hands something out

/// While a commit waits for its sync, another process runs `sql`. Whether it
/// answers before the sync has ended.
fn answersEarly(sql: []const u8, kind: enum { exec, row, store }, mutate: []const u8) !bool {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const point = if (kind == .store) "group-marked-m1" else "group-marked-m0";
    var a = try set.worker("a", .{ .env = &.{.{ "CWAL_PAUSE", point }} });
    defer a.child.kill();
    var b = try set.worker("b", .{ .mutate = mutate });
    defer b.child.kill();
    try a.ask('x', if (kind == .store) "insert into vector_store.s values (1, 1)" else "insert into main.t values (1, 1)");
    try a.reached(point);
    if (kind != .row) try b.ask('x', sql) else try b.ask('n', sql);
    const early = try b.answer(300) != null;
    try a.go(point);
    try a.expect("ok");
    if (!early) try testing.expect(try b.answer(60_000) != null);
    try b.end();
    try a.end();
    return early;
}

/// It reads the store, and writes main.
const tells = "insert into main.t select k + 10, tell(v) from vector_store.s where k = 1";
const telling = [_][]const u8{
    "update main.t set v = 5 where k = 1 returning k",
    "insert into main.t values (1, 7) returning k",
};

test "#953: a statement that returns rows, or fails, waits for the commits it has read" {
    if (!cwal_set.available) return;
    for (telling) |sql| {
        errdefer std.debug.print("^ {s}\n", .{sql});
        try testing.expect(!try answersEarly(sql, .row, "group-always"));
    }
    // A constraint says that the row is there; nothing changed says so too.
    try testing.expect(!try answersEarly("insert into main.t values (1, 7)", .exec, "group-always"));
    try testing.expect(!try answersEarly("update main.t set v = 1 where k = 77", .exec, "group-always"));
    try testing.expect(!try answersEarly(tells, .store, "group-always"));
    try testing.expect(!try answersEarly("begin immediate; select * from main.t; commit", .exec, "group-always"));
}

test "#953 mutations: a statement that does not wait is seen" {
    if (!cwal_set.available) return;
    try testing.expect(try answersEarly("insert into main.t values (1, 7)", .exec, "group-always,group-unsettled"));
    try testing.expect(try answersEarly(tells, .store, "group-always,group-read-early"));
}

// ---- a sync that fails

/// Three commits, whose first one's sync fails once the others have appended.
fn syncFails(mutate: []const u8) !void {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    var a = try set.worker("a", .{ .mutate = mutate, .env = &.{ .{ "CWAL_PAUSE", "group-marked-m0" }, .{ "CWAL_FAIL_TAG", "sync-wal" }, .{ "CWAL_FAIL_AT", "1" } } });
    defer a.child.kill();
    var b = try set.worker("b", .{});
    defer b.child.kill();
    var d = try set.worker("d", .{});
    defer d.child.kill();
    try a.ask('x', "insert into main.t values (1, 1)");
    try a.reached("group-marked-m0");
    try b.ask('x', "insert into main.t values (2, 2)");
    try b.expectWaits();
    try d.ask('x', "insert into main.t values (3, 3)");
    try d.expectWaits();
    try a.go("group-marked-m0");
    for ([_]*Worker{ &a, &b, &d }) |w| {
        const line = (try w.answer(60_000)).?;
        errdefer std.debug.print("^ process {s}: {s}\n", .{ w.label, line });
        try testing.expect(!std.mem.eql(u8, line, "ok"));
    }
    try a.ask('n', count);
    try a.expect("1");
    // Each of them goes on.
    try d.write("insert into main.t values (4, 4)");
    try a.write("insert into main.t values (5, 5)");
    try b.write("insert into main.t values (6, 6)");
    for ([_]*Worker{ &a, &b, &d }) |w| try w.end();
    try set.expectRows("4 5 6");
}

test "#953: a shared sync that fails undoes every commit that stands on it" {
    if (!cwal_set.available) return;
    try syncFails("group-always");
}

test "#953 mutation group-failure-ignored: a commit whose sync failed is seen" {
    if (!cwal_set.available) return;
    if (syncFails("group-always,group-failure-ignored")) |_| return error.MutationNotCaught else |err| switch (err) {
        error.TestUnexpectedResult, error.TestExpectedEqual => {},
        else => return err,
    }
}

// ---- a process that syncs for others is stopped, or dies

/// Process a stops at `point` of a sync that it does also for b. Until it goes
/// on or dies, b waits, a new write is refused before it appends anything, and
/// reads go on.
fn leaderStops(point: []const u8, dies: bool) !void {
    errdefer std.debug.print("^ at {s}, dies {}\n", .{ point, dies });
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    var a = try set.worker("a", .{ .env = &.{.{ "CWAL_PAUSE", point }} });
    defer a.child.kill();
    var b = try set.worker("b", .{});
    defer b.child.kill();
    var w = try set.worker("w", .{ .busy_ms = 300 });
    defer w.child.kill();
    try a.ask('x', "insert into main.t values (1, 1)");
    try a.reached(point);
    try b.ask('x', "insert into main.t values (2, 2)");
    try b.expectWaits();
    // Longer than a slow drive takes.
    try testing.io.sleep(.fromMilliseconds(1100), .awake);
    try w.ask('n', count);
    try w.expect("1");
    const size = (try std.Io.Dir.cwd().statFile(testing.io, try set.d.path("main.zova-wal"), .{})).size;
    try w.ask('x', "insert into main.t values (3, 3)");
    try w.expect("Busy");
    try testing.expectEqual(size, (try std.Io.Dir.cwd().statFile(testing.io, try set.d.path("main.zova-wal"), .{})).size);
    try b.expectWaits();
    if (dies) a.child.kill() else {
        try a.go(point);
        try a.expect("ok");
    }
    try b.expect("ok");
    try w.write("insert into main.t values (4, 4)");
    try w.ask('n', count);
    try w.expect("4");
    try w.ask('s', "");
    try b.end();
    try w.expect(if (dies) "1 1 0" else "1 1 0");
    try w.end();
    if (!dies) try a.end();
    try set.expectRows("1 2 4");
}

test "#953: a process that is stopped in its sync holds up only the commits on that file" {
    if (!cwal_set.available) return;
    for ([_][]const u8{ "group-marked-m0", "sync-m0", "group-synced-m0" }) |point| try leaderStops(point, false);
}

test "#953: a process that dies in its sync leaves it to the next one" {
    if (!cwal_set.available) return;
    for ([_][]const u8{ "group-marked-m0", "sync-m0", "group-synced-m0" }) |point| try leaderStops(point, true);
}

/// Process a dies at `point` of its commit, and b's commit comes before or
/// after. What b was told is there, and a's is there or not.
fn committerDies(point: []const u8, before: bool) !void {
    errdefer std.debug.print("^ at {s}, b's commit first {}\n", .{ point, before });
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    var r = try set.worker("r", .{ .mutate = "" });
    defer r.child.kill();
    var a = try set.worker("a", .{ .env = &.{.{ "CWAL_PAUSE", point }} });
    defer a.child.kill();
    var b = try set.worker("b", .{ .env = &.{.{ "CWAL_PAUSE", if (before) "group-marked-m0" else "none" }} });
    defer b.child.kill();
    if (before) {
        try b.ask('x', "insert into main.t values (2, 2)");
        try b.reached("group-marked-m0");
    }
    try a.ask('x', "insert into main.t values (1, 1)");
    try a.reached(point);
    a.child.kill();
    try r.ask('n', "select count(*) from main.t where k = 2");
    try r.expect("0");
    if (before) try b.go("group-marked-m0") else try b.ask('x', "insert into main.t values (2, 2)");
    try b.expect("ok");
    try b.write("insert into main.t values (3, 3)");
    try r.ask('n', "select count(*) from main.t where k > 1");
    try r.expect("2");
    try r.ask('n', "select sum(k) from main.t");
    const seen = try testing.allocator.dupe(u8, (try r.answer(60_000)).?);
    defer testing.allocator.free(seen);
    try b.end();
    try r.end();
    try set.expectRows(if (std.mem.eql(u8, seen, "6")) "1 2 3" else "2 3");
}

test "#953: a process dies at each step of a commit that shares its sync" {
    if (!cwal_set.available) return;
    for ([_][]const u8{ "hook-begin", "hook", "write-m0", "hdr-m0", "phase2", "group-appended-m0", "group-waits-m0" }) |point| {
        for ([_]bool{ false, true }) |before| try committerDies(point, before);
    }
    for ([_][]const u8{ "group-marked-m0", "sync-m0", "group-synced-m0", "group-done-m0" }) |point| try committerDies(point, false);
}

// ---- everybody dies

/// A commit is in the WAL and not synced, perhaps with a failed sync behind
/// it, and every process is gone. The next one may tell nobody about the
/// commit before it is on the disk. If it does not sync it, the power goes
/// once it has told: the WAL is then what it was before the commit.
fn everybodyDies(failed: bool, mutate: []const u8) !void {
    errdefer std.debug.print("^ failed sync {}, [{s}]\n", .{ failed, mutate });
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const wal = try set.d.path("main.zova-wal");
    const env: []const [2][]const u8 = if (failed)
        &.{ .{ "CWAL_FAIL_TAG", "sync-wal" }, .{ "CWAL_FAIL_AT", "1" }, .{ "CWAL_KILL", "group-synced-m0" } }
    else
        &.{.{ "CWAL_KILL", "group-marked-m0" }};
    var a = try set.worker("a", .{ .env = env });
    defer a.child.kill();
    const before = try std.Io.Dir.cwd().readFileAlloc(testing.io, wal, testing.allocator, .limited(64 << 20));
    defer testing.allocator.free(before);
    try testing.expect(before.len != 0);
    try a.ask('x', "insert into main.t values (1, 1)");
    try testing.expect(try a.child.endsWithin(60_000));
    set.close();

    if (mutate.len != 0) {
        var b = try set.worker("b", .{ .mutate = mutate });
        defer b.child.kill();
        try b.ask('n', "select count(*) from main.t where k = 1");
        try b.expect("1");
        b.child.kill();
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = wal, .data = before });
        return set.expectRows("1");
    }
    // It dies before the sync: the next one begins again. After it, nothing
    // can take the commit back.
    for ([_][]const u8{ "recover-keep-sync", "recover-kept" }) |event| {
        errdefer std.debug.print("^ at {s}\n", .{event});
        var b = try set.worker("b", .{ .mutate = "", .opens = false, .env = &.{ .{ "CWAL_CRASH_TAG", event }, .{ "CWAL_CRASH_AT", "1" } } });
        defer b.child.kill();
        if (b.answer(60_000)) |line| {
            std.debug.print("it opened the set: {s}\n", .{line orelse "no answer"});
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.ChildDied, err);
    }
    // A sync that fails there too: the open fails, and the next one syncs.
    {
        var b = try set.worker("b", .{ .mutate = "", .opens = false, .env = &.{ .{ "CWAL_FAIL_TAG", "recover-keep-sync" }, .{ "CWAL_FAIL_AT", "1" } } });
        defer b.child.kill();
        if (b.answer(60_000)) |line| {
            std.debug.print("it opened the set: {s}\n", .{line orelse "no answer"});
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.ChildDied, err);
    }
    try set.expectRows("1");
}

test "#953: the first open syncs a commit that nobody synced before it tells anybody" {
    if (!cwal_set.available) return;
    for ([_]bool{ false, true }) |failed| try everybodyDies(failed, "");
}

test "#953 mutation recover-not-kept: what the first open told is lost with the power" {
    if (!cwal_set.available) return;
    for ([_]bool{ false, true }) |failed| try testing.expectError(error.TestExpectedEqual, everybodyDies(failed, "recover-not-kept"));
}

// ---- a steady load

/// Seven processes write one row of main each, one statement after another,
/// and share their syncs of `sync_us`. Beside them this process saves 30 slices
/// of rows into the store, as a caller does: after `Conflict` it runs the slice
/// again. Nothing else may refuse it, `Busy` above all.
fn savesBeside(sync_us: []const u8) !void {
    const slices = 30;
    const rows = 200;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const db = &set.first.?;
    try db.exec("create table vector_store.map(save, k, v, primary key (save, k)) without rowid");
    for (0..7) |i| {
        var buffer: [64]u8 = undefined;
        try db.exec(try std.fmt.bufPrintSentinel(&buffer, "insert into main.t values ({d}, 0)", .{100 + i}, 0));
    }
    var workers: [7]Worker = undefined;
    var started: usize = 0;
    defer for (workers[0..started]) |*w| w.child.kill();
    const labels = [7][]const u8{ "1", "2", "3", "4", "5", "6", "7" };
    for (&workers, labels) |*w, label| {
        w.* = try set.worker(label, .{ .mutate = "", .env = &.{.{ "CWAL_WAL_SYNC_DELAY_US", sync_us }} });
        started += 1;
    }
    for (&workers, 100..) |*w, k| {
        var buffer: [96]u8 = undefined;
        try w.ask('l', try std.fmt.bufPrint(&buffer, "3000:update main.t set v = v + 1 where k = {d}", .{k}));
    }
    var insert = try db.sqlite_db.prepare("insert into vector_store.map values (?1, ?2, zeroblob(300))");
    defer insert.deinit();
    var conflicts: u32 = 0;
    for (0..slices) |slice| {
        again: while (true) {
            try db.begin();
            errdefer db.rollback() catch {};
            for (0..rows) |k| {
                try insert.bindInt64(1, @intCast(slice));
                try insert.bindInt64(2, @intCast((k * 7919) & 0xfffff));
                _ = insert.step() catch |err| {
                    insert.reset() catch {};
                    if (err != error.Conflict or conflicts == slices) return err;
                    conflicts += 1;
                    try db.rollback();
                    continue :again;
                };
                try insert.reset();
            }
            try db.commit();
            break;
        }
    }
    var shared: u64 = 0;
    for (&workers) |*w| {
        _ = (try w.answer(60_000)).?;
        try w.ask('s', "");
        var it = std.mem.tokenizeScalar(u8, (try w.answer(60_000)).?, ' ');
        shared += try std.fmt.parseInt(u64, it.next().?, 10);
    }
    // Otherwise this tested nothing.
    try testing.expect(shared != 0);
    var saved = try db.sqlite_db.prepare("select count(*) from vector_store.map");
    defer saved.deinit();
    _ = try saved.step();
    try testing.expectEqual(slices * rows, saved.columnInt64(0));
}

test "#953: a big save goes on beside seven writers that share their syncs" {
    if (!cwal_set.available) return;
    try savesBeside("2000");
}

test "#953: a big save goes on beside seven writers on a slow disk" {
    if (!cwal_set.available) return;
    try savesBeside("20000");
}

// Seven writers keep one file busy, and every commit shares its sync. Reads
// see new commits, and a transaction of either kind and a checkpoint get
// through.
test "#953: nobody is shut out while seven writers share their syncs without a pause" {
    if (!cwal_set.available) return;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const db = &set.first.?;
    for (0..7) |i| {
        var buffer: [64]u8 = undefined;
        try db.exec(try std.fmt.bufPrintSentinel(&buffer, "insert into main.t values ({d}, 0)", .{100 + i}, 0));
    }
    var workers: [7]Worker = undefined;
    var started: usize = 0;
    defer for (workers[0..started]) |*w| w.child.kill();
    const labels = [7][]const u8{ "1", "2", "3", "4", "5", "6", "7" };
    for (&workers, labels) |*w, label| {
        w.* = try set.worker(label, .{ .env = &.{.{ "CWAL_WAL_SYNC_DELAY_US", "5000" }} });
        started += 1;
    }
    for (&workers, 100..) |*w, k| {
        var buffer: [96]u8 = undefined;
        try w.ask('l', try std.fmt.bufPrint(&buffer, "4000:update main.t set v = v + 1 where k = {d}", .{k}));
    }
    var sum = try db.sqlite_db.prepare("select sum(v) from main.t where k >= 100");
    defer sum.deinit();
    var seen: i64 = 0;
    // Twenty times something new, before, between and after the others.
    const Step = enum { begin, immediate, checkpoint, end };
    for (std.enums.values(Step)) |step| {
        errdefer std.debug.print("^ before {t}\n", .{step});
        const start = now();
        var changes: u32 = 0;
        while (changes < 20) {
            try testing.expect(now() - start < 60_000);
            try testing.expect(try sum.step() == .row);
            const v = sum.columnInt64(0);
            try sum.reset();
            try testing.expect(v >= seen);
            if (v != seen) changes += 1;
            seen = v;
        }
        switch (step) {
            .begin => {
                // `Conflict` is its answer to a commit since its begin. A few
                // in a row, and the next begin reserves the file.
                var tries: u32 = 0;
                while (true) : (tries += 1) {
                    try testing.expect(tries < 50);
                    try db.begin();
                    errdefer db.rollback() catch {};
                    db.exec("insert into main.t values (1, 1)") catch |err| {
                        if (err != error.Conflict) return err;
                        try db.rollback();
                        continue;
                    };
                    try db.commit();
                    break;
                }
            },
            .immediate => {
                try db.beginImmediate();
                errdefer db.rollback() catch {};
                try db.exec("insert into main.t values (2, 2)");
                try db.commit();
            },
            .checkpoint => {
                const start_ckpt = now();
                while ((try db.checkpoint(.full)).entries[0].busy) try testing.expect(now() - start_ckpt < 60_000);
            },
            .end => {},
        }
    }
    for (&workers) |*w| {
        // A number, and no error's name.
        const line = (try w.answer(60_000)).?;
        errdefer std.debug.print("^ process {s}: {s}\n", .{ w.label, line });
        try testing.expect(std.ascii.isDigit(line[0]));
    }
}
