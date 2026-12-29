//! Commits over several files of a CWAL set that don't go through `commit`
//! (#659): SQLite's own, when the last of the open statements that write
//! ends, and those of SQL text. They need commit markers too. Built with
//! CWAL's test hooks (build.zig: test-cwal-membership-2).

const std = @import("std");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_child = @import("cwal/child.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const statements = @import("database_cwal_open_statement_tests.zig");
const test_child = @import("test_child.zig");

const Database = zova.Database;
const Dir = membership.Dir;
const Pair = statements.Pair;
const Step = Pair.Step;
const fail = membership.fail;
const openWaiting = membership.openWaiting;
const setMutation = membership.setMutation;

const both = "select (select group_concat(n || w, ' ') from (select n, w from r order by n, w)) || ' | ' || (select group_concat(a, ' ') from (select a from vector_store.v order by a))";
const in_main = "insert into r select n + 10, 'a' from r returning n";
const in_store = "insert into vector_store.v select a + 10 from vector_store.v returning a";
/// Writes main and, for each row, the store.
const trigger = "create temp trigger both after insert on r begin insert into v values (new.n); end";
const ok = "ok";

const Case = struct { steps: []const Step, want: []const u8 };

/// The cases whose open write ends with `end`; false if one went wrong.
fn playAll(cases: []const Case, end: []const u8, quiet: bool) !bool {
    var good = true;
    for (cases, 0..) |case, i| {
        if (try statements.play(true, case.steps, both, case.want, quiet)) continue;
        good = false;
        if (!quiet) std.debug.print("^ case {d}, end {s}\n", .{ i, end });
    }
    return good;
}

fn endingWith(comptime end: []const u8, quiet: bool) !bool {
    return playAll(&.{
        .{
            .want = "1- 2- 3- 11a 12a 13a | 1 2 9",
            .steps = &.{
                .{ 'a', "open", in_main, "row" },
                .{ 'a', "exec", "insert into vector_store.v values (9)", ok },
                .{ 'a', "one", "select changes()", "1" },
                // Not saved before the open write has ended, and both reserved.
                .{ 'b', "one", both, "1- 2- 3- | 1 2" },
                .{ 'b', "exec", "insert into vector_store.v values (8)", "Busy" },
                .{ 'a', end, "", ok },
                .{ 'a', "one", "select changes()", "3" },
                .{ 'b', "one", both, "1- 2- 3- 11a 12a 13a | 1 2 9" },
                .{ 'b', "exec", "update r set w = w; update vector_store.v set a = a", ok },
            },
        },
        .{ .want = "1- 2- 3- 7a 8a | 1 2 11 12", .steps = &.{
            .{ 'a', "open", in_store, "row" },
            .{ 'a', "exec", "insert into r values (7, 'a'); insert into r values (8, 'a')", ok },
            .{ 'a', "exec", "update r set w = w", ok },
            .{ 'a', "one", "select changes()", "5" },
            .{ 'a', end, "", ok },
        } },
        // Two open writes, whichever ends first.
        .{ .want = "1- 2- 3- 11a 12a 13a | 1 2 11 12", .steps = &.{
            .{ 'a', "open1", in_main, "row" },
            .{ 'a', "open2", in_store, "row" },
            .{ 'a', end ++ "1", "", ok },
            .{ 'b', "one", both, "1- 2- 3- | 1 2" },
            .{ 'a', end ++ "2", "", ok },
        } },
        .{ .want = "1- 2- 3- 11a 12a 13a | 1 2 11 12", .steps = &.{
            .{ 'a', "open1", in_main, "row" },
            .{ 'a', "open2", in_store, "row" },
            .{ 'a', end ++ "2", "", ok },
            .{ 'a', end ++ "1", "", ok },
        } },
        // Undone by a rollback, the open statement still holds what follows.
        .{ .want = "1- 2- 3- 7a | 1 2 9", .steps = &.{
            .{ 'a', "begin", "", ok },
            .{ 'a', "open", in_main, "row" },
            .{ 'a', "rollback", "", ok },
            .{ 'a', "exec", "insert into r values (7, 'a')", ok },
            .{ 'a', "exec", "insert into vector_store.v values (9)", ok },
            .{ 'a', end, "", ok },
        } },
        // A write that fails on the store has locked it all the same.
        .{ .want = "1- 2- 3- 11a 12a 13a | 1 2", .steps = &.{
            .{ 'a', "open", in_main, "row" },
            .{ 'a', "exec", "insert into vector_store.v select abs(-9223372036854775808)", "SqliteError" },
            .{ 'a', end, "", ok },
        } },
        // So does one that changes nothing.
        .{ .want = "1- 2- 3- 11a 12a 13a | 1 2", .steps = &.{
            .{ 'a', "open", in_main, "row" },
            .{ 'a', "exec", "delete from vector_store.v where a = 77", ok },
            .{ 'a', end, "", ok },
        } },
        // One statement writes both, through a TEMP trigger.
        .{ .want = "1- 2- 3- 7a 8a | 1 2 7 8", .steps = &.{
            .{ 'a', "exec", trigger, ok },
            .{ 'a', "open", "insert into r values (7, 'a'), (8, 'a') returning n", "row" },
            .{ 'a', end, "", ok },
        } },
        .{ .want = "1- 2- 3- 7a | 1 2 7 11 12", .steps = &.{
            .{ 'a', "exec", trigger, ok },
            .{ 'a', "open", in_store, "row" },
            .{ 'a', "exec", "insert into r values (7, 'a')", ok },
            .{ 'a', end, "", ok },
        } },
        // A function that a write calls cannot write (#844).
        .{ .want = "1- 2- 3- | 1 2", .steps = &.{
            .{ 'a', "open", "insert into r select call('a insert into vector_store.v values (9)'), 'a' returning n", "SqliteError" },
        } },
        .{ .want = "1- 2- 3- 11a 12a 13a | 1 2 9", .steps = &.{
            .{ 'a', "open", in_main, "row" },
            .{ 'a', "one", "select call('a insert into vector_store.v values (9)')", "1" },
            .{ 'a', end, "", ok },
        } },
        // `BEGIN` takes the open write over: `commit` or `rollback` decides.
        .{ .want = "1- 2- 3- 7a 11a 12a 13a | 1 2 9", .steps = &.{
            .{ 'a', "open", in_main, "row" },
            .{ 'a', "exec", "insert into vector_store.v values (9)", ok },
            .{ 'a', "exec", "begin", ok },
            .{ 'a', end, "", ok },
            .{ 'a', "exec", "insert into r values (7, 'a')", ok },
            .{ 'a', "commit", "", ok },
        } },
        .{ .want = "1- 2- 3- | 1 2", .steps = &.{
            .{ 'a', "open", in_main, "row" },
            .{ 'a', "exec", "insert into vector_store.v values (9)", ok },
            .{ 'a', "exec", "begin", ok },
            .{ 'a', end, "", ok },
            .{ 'a', "rollback", "", ok },
        } },
    }, end, quiet);
}

test "#659: writes on several files that SQLite commits itself are all saved" {
    if (!cwal_set.available) return error.SkipZigTest;
    var good = true;
    inline for (.{ "done", "reset", "drop" }) |end| good = try endingWith(end, false) and good;
    if (!good) return error.TestUnexpectedResult;
    defer setMutation("");
    setMutation("open-write-unmarked");
    try std.testing.expect(!try endingWith("done", true));
    try std.testing.expect(!try endingWith("drop", true));
}

/// `sql` commits, or releases `s` after `start`.
fn sqlCommits(start: [:0]const u8, sql: [:0]const u8) !bool {
    if (try statements.play(true, &.{
        .{ 'a', "exec", start, ok },
        .{ 'a', "exec", "insert into r values (7, 'a')", ok },
        .{ 'a', "exec", "savepoint inner1; insert into vector_store.v values (9); release inner1", ok },
        // Nothing is saved yet.
        .{ 'b', "one", both, "1- 2- 3- | 1 2" },
        .{ 'a', "exec", sql, ok },
        .{ 'b', "one", both, "1- 2- 3- 7a | 1 2 9" },
        .{ 'b', "exec", "update r set w = w; update vector_store.v set a = a", ok },
    }, both, "1- 2- 3- 7a | 1 2 9", false)) return true;
    std.debug.print("^ {s}: {s}\n", .{ start, sql });
    return false;
}

test "#659: COMMIT, END and RELEASE in SQL text save writes on several files" {
    if (!cwal_set.available) return error.SkipZigTest;
    var good = true;
    for ([_][:0]const u8{ "commit", "END TRANSACTION", "-- c\n/* x */ commit", "\xef\xbb\xbfcommit", ";; /* */ ;end", "commit; select 1" }) |sql|
        good = try sqlCommits("begin", sql) and good;
    for ([_][:0]const u8{ "release s", "RELEASE SAVEPOINT 'S'", "/* x */ release [s]", "\xef\xbb\xbfrelease \"s\"", "commit", "savepoint s; release s; release s" }) |sql|
        good = try sqlCommits("savepoint s", sql) and good;
    if (!good) return error.TestUnexpectedResult;
    {
        const case = Commit.cases[5];
        var d = Dir.init();
        defer d.deinit();
        const main = try case.setup(&d);
        var db = try openWaiting(main);
        defer db.deinit();
        defer setMutation("");
        for ([_][:0]const u8{ "commit-unmarked", "" }) |mutation| {
            setMutation(mutation);
            const told = try case.write(&db);
            try std.testing.expectEqual(if (mutation.len == 0) null else @as(?anyerror, error.Misuse), told.end);
            try std.testing.expectEqual(mutation.len == 0, try case.saved(&db));
        }
    }
    const begin: []const Step = &.{
        .{ 'a', "exec", "begin", ok },
        .{ 'a', "exec", "insert into r values (7, 'a'); insert into vector_store.v values (9)", ok },
    };
    for ([_]Case{
        // Of a savepoint inside the transaction, which commits nothing.
        .{ .want = "1- 2- 3- | 1 2", .steps = begin ++ [_]Step{
            .{ 'a', "exec", "savepoint s; insert into r values (8, 'a'); release s", ok },
            .{ 'b', "one", both, "1- 2- 3- | 1 2" },
            .{ 'a', "exec", "rollback", ok },
        } },
        .{ .want = "1- 2- 3- 7a | 1 2 9", .steps = begin ++ [_]Step{
            .{ 'a', "exec", "savepoint s; insert into r values (8, 'a'); rollback to s; release s", ok },
            .{ 'a', "exec", "commit", ok },
        } },
        .{ .want = "1- 2- 3- 7a 8a | 1 2 9", .steps = begin ++ [_]Step{
            .{ 'a', "exec", "savepoint s; insert into r values (8, 'a'); release s", ok },
            .{ 'a', "commit", "", ok },
        } },
        // Beside an open query, and refused beside an open write.
        .{ .want = "1- 2- 3- 7a | 1 2 9", .steps = begin ++ [_]Step{
            .{ 'a', "open", "select n from r", "row" },
            .{ 'a', "exec", "commit", ok },
            .{ 'a', "done", "", ok },
        } },
        .{ .want = "1- 2- 3- 7a 8a | 1 2 9", .steps = begin ++ [_]Step{
            .{ 'a', "open", "insert into r values (8, 'a') returning n", "row" },
            .{ 'a', "exec", "commit", "Busy" },
            .{ 'a', "commit", "", "Busy" },
            .{ 'a', "done", "", ok },
            .{ 'b', "one", both, "1- 2- 3- | 1 2" },
            .{ 'a', "exec", "commit", ok },
        } },
        // The transaction has read what `b` changes.
        .{ .want = "1- 2- 3- 8b | 1 2", .steps = &.{
            .{ 'a', "exec", "begin", ok },
            .{ 'a', "one", "select count(*) from r", "3" },
            .{ 'b', "exec", "insert into r values (8, 'b')", ok },
            .{ 'a', "exec", "insert into vector_store.v values (9)", ok },
            .{ 'a', "exec", "commit", "Conflict" },
        } },
    }, 0..) |case, i| {
        if (try statements.play(true, case.steps, both, case.want, false)) continue;
        std.debug.print("^ case {d}\n", .{i});
        return error.TestUnexpectedResult;
    }
}

test "#659: a query that calls a function which writes another file" {
    if (!cwal_set.available) return error.SkipZigTest;
    const store_only = "select n from r where n < 4 and call('a insert into vector_store.v values (' || (n + 10) || ')')";
    const both_files = "select n from r where n < 4 and call('a insert into r values (' || (n + 10) || ', ''a'')')";
    for ([_]Case{
        // Each write of the function ends before the query has reached its
        // later rows.
        .{ .want = "1- 2- 3- | 1 2 11 12 13", .steps = &.{
            .{ 'a', "exec", store_only, ok },
        } },
        // The function's writes also write the store, through the trigger.
        .{ .want = "1- 2- 3- 11a 12a 13a | 1 2 11 12 13", .steps = &.{
            .{ 'a', "exec", trigger, ok },
            .{ 'a', "exec", both_files, ok },
        } },
        .{ .want = "1- 2- 3- 11a 12a 13a | 1 2 11 12 13", .steps = &.{
            .{ 'a', "exec", trigger, ok },
            .{ 'a', "open", both_files, "row" },
            .{ 'a', "done", "", ok },
        } },
    }, 0..) |case, i| {
        if (try statements.play(true, case.steps, both, case.want, false)) continue;
        std.debug.print("^ case {d}\n", .{i});
        return error.TestUnexpectedResult;
    }
}

test "#659: another handle's commit and hold end such a commit with an error, and save neither write" {
    if (!cwal_set.available) return error.SkipZigTest;
    const from_store = "insert into r select a + 10, 'a' from vector_store.v returning n";
    for ([_]Case{
        // `b` changes the store, which the open write has read, before the
        // second write reaches it.
        .{ .want = "1- 2- 3- | 1 2 3", .steps = &.{
            .{ 'a', "open", from_store, "row" },
            .{ 'b', "exec", "insert into vector_store.v values (3)", ok },
            .{ 'a', "exec", "insert into vector_store.v values (9)", "Conflict" },
            .{ 'a', "done", "", "Conflict" },
        } },
        // `b` holds the store, which the refused second write has read.
        .{ .want = "1- 2- 3- | 1 2 8", .steps = &.{
            .{ 'a', "open", in_main, "row" },
            .{ 'b', "begin", "", ok },
            .{ 'b', "exec", "insert into vector_store.v values (8)", ok },
            .{ 'a', "exec", "insert into vector_store.v values (9)", "Conflict" },
            .{ 'a', "done", "", "Busy" },
            .{ 'b', "commit", "", ok },
        } },
    }, 0..) |case, i| {
        if (try statements.play(true, case.steps, both, case.want, false)) continue;
        std.debug.print("^ case {d}\n", .{i});
        return error.TestUnexpectedResult;
    }
}

/// A set of `files` files, each with a table, and the writes of one commit
/// that SQLite makes itself.
const Commit = struct {
    files: u8,
    replication: bool,
    how: How,

    const How = enum {
        /// An open write on main, and one on each other file that joins it.
        joined,
        /// One statement with `RETURNING`, through a TEMP trigger.
        trigger,
        /// A transaction in SQL text.
        sql,
    };

    const added = "(n > 3)";

    fn setup(case: Commit, d: *Dir) ![:0]const u8 {
        const main = try d.path("main.zova");
        try membership.createSet(main, try d.path("store.zova"));
        var db = try Database.open(main);
        defer db.deinit();
        try db.exec("create table r(n); insert into r values (1); create table vector_store.v(n); insert into v values (1)");
        if (case.files == 3) {
            const extra = try d.path("extra.zova");
            try zova.createVectorStore(extra);
            try db.bindNamedStore(.vector, "extra", extra);
            try exec(&db, "create table {s}.x(n); insert into x values (1)");
        }
        if (case.replication) try db.enableReplication(.{});
        return main;
    }

    /// `sql` with the third file's schema name.
    fn exec(db: *Database, comptime sql: []const u8) !void {
        var name_buf: [200]u8 = undefined;
        var name: []const u8 = "";
        {
            var st = try db.sqlite_db.prepare("select '\"' || name || '\"' from pragma_database_list where file like '%extra.zova'");
            defer st.deinit();
            if (try st.step() == .row) name = try std.fmt.bufPrint(&name_buf, "{s}", .{st.columnText(0)});
        }
        var buf: [500]u8 = undefined;
        try db.exec(try std.fmt.bufPrintSentinel(&buf, sql, .{name}, 0));
    }

    /// What the caller was told of its writes.
    const Told = struct { joined: ?anyerror = null, end: ?anyerror = null };

    fn write(case: Commit, db: *Database) !Told {
        var told: Told = .{};
        if (case.how == .sql) {
            db.exec("begin; insert into r values (11), (12); insert into v values (11), (12); /* */ end transaction") catch |err| {
                told.end = err;
                db.rollback() catch {};
            };
            return told;
        }
        if (case.how == .trigger) try db.exec("create temp trigger t1 after insert on r begin insert into v values (new.n); end");
        var open = try db.sqlite_db.prepare("insert into r values (11), (12) returning n");
        defer open.deinit();
        if (open.step()) |step| try std.testing.expectEqual(.row, step) else |err| return .{ .end = err };
        if (case.how == .joined) {
            db.exec("insert into v values (11), (12)") catch |err| {
                told.joined = err;
            };
            // After an error the open write is undone, and a later write is
            // saved without it.
            if (case.files == 3 and told.joined == null) db.exec("insert into x values (11), (12)") catch |err| {
                told.joined = err;
            };
        }
        while (open.step()) |step| {
            if (step == .done) break;
        } else |err| told.end = err;
        return told;
    }

    /// Whether the writes are there: all of them, or none.
    fn saved(case: Commit, db: *Database) !bool {
        try membership.expectHealthy(db);
        var counts: [3]i64 = @splat(0);
        for ([_][:0]const u8{ "select count(*) from r where n > 10", "select count(*) from v where n > 10", "select count(*) from x where n > 10" }, 0..) |sql, i| {
            if (i == case.files) break;
            var st = try db.sqlite_db.prepare(sql);
            defer st.deinit();
            try std.testing.expectEqual(.row, try st.step());
            counts[i] = st.columnInt64(0);
            if (counts[i] != counts[0] or @rem(counts[i], 2) != 0) return fail("half of it is saved: {any}", .{counts});
        }
        return counts[0] != 0;
    }

    /// With `count`, tells how many events opening the set had.
    fn child(case: Commit, main: [:0]const u8, at: ?[:0]const u8, count: bool) !void {
        var db = try openWaiting(main);
        defer db.deinit();
        if (count) return test_child.parent.send(std.mem.asBytes(&cwal.fault.count()));
        if (at) |n| cwal_child.setHooks(&.{.{ "CWAL_CRASH_AT", n }});
        const told = try case.write(&db);
        if (told.joined) |err| return err;
        if (told.end) |err| return err;
    }

    const Death = enum {
        /// No other handle: the next open recovers.
        alone,
        /// A handle that is open throughout recovers as it writes.
        beside,
        /// As `alone`, with the writes not yet synced lost.
        power_loss,
    };

    /// The set before the writes, closed: every run starts from a copy.
    const Files = struct {
        d: Dir,
        main: [:0]const u8,
        list: std.ArrayList(File) = .empty,

        const File = struct { path: []const u8, bytes: []const u8 };

        fn init(case: Commit) !Files {
            var files: Files = .{ .d = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }), .arena = .init(std.testing.allocator) }, .main = undefined };
            errdefer files.d.deinit();
            files.main = try case.setup(&files.d);
            try @import("zova_test_support.zig").testingNextFileTime();
            const gpa = files.d.arena.allocator();
            var walker = try files.d.tmp.dir.walk(gpa);
            while (try walker.next(std.testing.io)) |entry| {
                if (entry.kind != .file) continue;
                try files.list.append(gpa, .{ .path = try gpa.dupe(u8, entry.path), .bytes = try files.d.tmp.dir.readFileAlloc(std.testing.io, entry.path, gpa, .unlimited) });
            }
            return files;
        }

        fn restore(files: *const Files) !void {
            const io = std.testing.io;
            const dir = files.d.tmp.dir;
            var it = dir.iterate();
            while (try it.next(io)) |entry| if (entry.kind == .file) try dir.deleteFile(io, entry.name) else {
                var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
                defer sub.close(io);
                var inner = sub.iterate();
                while (try inner.next(io)) |file| try sub.deleteFile(io, file.name);
            };
            for (files.list.items) |file| try dir.writeFile(io, .{ .sub_path = file.path, .data = file.bytes });
        }
    };

    /// Killed at event `at`. Null: it finished, all of it.
    fn die(case: Commit, files: *const Files, death: Death, at: u64) !?bool {
        membership.violation_buf[0] = 0;
        try files.restore();
        const main = files.main;
        var at_buf: [24]u8 = undefined;
        const n = try std.fmt.bufPrintSentinel(&at_buf, "{d}", .{at}, 0);
        var other: ?Database = if (death == .beside) try openWaiting(main) else null;
        defer if (other) |*w| w.deinit();
        const lost = death == .power_loss;
        // Unsynced writes are lost only if they are followed from the start.
        var dead = try cwal_child.spawn(child, .{ case, main, if (lost) null else n, false }, .{
            .env = if (lost) &.{ .{ "CWAL_POWERLOSS", "1" }, .{ "CWAL_CRASH_AT", n }, .{ "CWAL_SEED", n } } else &.{},
        });
        const outcome = try cwal_child.outcome(&dead);
        if (outcome == .failed) return fail("the write failed", .{});
        if (other) |*w| {
            try w.exec("insert into r values (4)");
            try w.exec("insert into v values (4)");
            _ = try case.saved(w);
            w.deinit();
            other = null;
        }
        const all = blk: {
            var db = try openWaiting(main);
            defer db.deinit();
            const all = try case.saved(&db);
            try db.putVector("v", "after", .{ .f32 = &.{ 3, 3 } });
            break :blk all;
        };
        var db = try openWaiting(main);
        defer db.deinit();
        if (try case.saved(&db) != all) return fail("it changed after the recovery", .{});
        if (outcome == .finished) return if (all) null else fail("it returned ok and is lost", .{});
        return all;
    }

    /// The last event of opening the set, when power losses are followed.
    fn opened(case: Commit, files: *const Files) !u64 {
        try files.restore();
        var counting = try cwal_child.spawn(child, .{ case, files.main, null, true }, .{ .env = &.{.{ "CWAL_POWERLOSS", "1" }} });
        var events: u64 = undefined;
        try counting.receive(std.mem.asBytes(&events));
        if (try cwal_child.outcome(&counting) != .finished) return error.ChildFailed;
        return events;
    }

    /// Every event of the writes and of closing the handle.
    fn sweep(case: Commit, death: Death, quiet: bool) !void {
        var rounds: cwal.PowerLossRounds = .init(death == .power_loss, cwal.fault.mutate);
        var files = try Files.init(case);
        defer files.d.deinit();
        const first = if (death == .power_loss) try case.opened(&files) else 1;
        while (rounds.next()) |_| {
            var kept: [2]usize = .{ 0, 0 };
            var at = first;
            const finished = while (at < 2000) : (at += 1) {
                var outcomes: cwal.PowerLossOutcomes = .init(at);
                while (outcomes.next()) {
                    const all = case.die(&files, death, at) catch |err| {
                        if (!quiet) std.debug.print("#659 {any}, {t} at {d}: {t} {s}\n", .{ case, death, at, err, std.mem.sliceTo(&membership.violation_buf, 0) });
                        return err;
                    } orelse break;
                    kept[@intFromBool(all)] += 1;
                } else continue;
                break true;
            } else false;
            if (!finished) return error.SweepTooLong;
            if (!quiet) std.debug.print("#659 {t}, {d} files, replication {}, {t}: {d} points, none saved {d}, all {d}\n", .{ case.how, case.files, case.replication, death, at - first, kept[0], kept[1] });
            if (kept[0] == 0 or kept[1] == 0) return error.PointNotReached;
        }
    }

    const cases = [_]Commit{
        .{ .files = 2, .replication = false, .how = .joined },
        .{ .files = 3, .replication = false, .how = .joined },
        .{ .files = 2, .replication = false, .how = .trigger },
        .{ .files = 2, .replication = true, .how = .joined },
        .{ .files = 3, .replication = true, .how = .joined },
        .{ .files = 2, .replication = false, .how = .sql },
    };
};

test "#659: such a commit killed at every event is there in all of its files or in none" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (Commit.cases) |case| try case.sweep(.alone, false);
    for (Commit.cases[0..3]) |case| try case.sweep(.beside, false);
}

test "#659: such a commit after a power loss at every event is there in all of its files or in none" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (Commit.cases) |case| try case.sweep(.power_loss, false);
}

test "#659: the crash sweep finds a commit without markers" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer setMutation("");
    setMutation("no-markers");
    try std.testing.expect(std.meta.isError(Commit.cases[0].sweep(.alone, true)));
}

test "#659: ENOSPC or EIO at each operation of such a commit is reported, and nothing is half saved" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer cwal_child.setHooks(&.{ .{ "CWAL_FAIL_TAG", "" }, .{ "CWAL_FAIL_AT", "" }, .{ "CWAL_FAIL_KIND", "" } });
    for (Commit.cases) |case| for ([_][:0]const u8{ "write-marker", "write-wal", "sync-wal", "read-db,read-wal" }) |tag| for ([_][:0]const u8{ "full", "io" }) |kind| {
        var files = try Commit.Files.init(case);
        defer files.d.deinit();
        const main = files.main;
        var at: u64 = 1;
        while (at < 500) : (at += 1) {
            membership.violation_buf[0] = 0;
            try files.restore();
            var at_buf: [24]u8 = undefined;
            var told: Commit.Told = undefined;
            var failures: u64 = undefined;
            {
                var db = try openWaiting(main);
                defer db.deinit();
                cwal_child.setHooks(&.{ .{ "CWAL_FAIL_TAG", tag }, .{ "CWAL_FAIL_AT", try std.fmt.bufPrintSentinel(&at_buf, "{d}", .{at}, 0) }, .{ "CWAL_FAIL_KIND", kind } });
                told = case.write(&db) catch |err| .{ .end = err };
                failures = cwal.fault.failureCount();
                cwal_child.setHooks(&.{ .{ "CWAL_FAIL_TAG", "" }, .{ "CWAL_FAIL_AT", "" } });
            }
            var db = try openWaiting(main);
            defer db.deinit();
            const all = case.saved(&db) catch |err| {
                std.debug.print("#659 {any}, {s} {s} at {d}: {any}, {t} {s}\n", .{ case, kind, tag, at, told, err, std.mem.sliceTo(&membership.violation_buf, 0) });
                return err;
            };
            const good = told.joined == null and told.end == null;
            // As with `commit`: once every file has published, a failed sync
            // is an error, and recovery keeps the whole commit.
            const kept = all and std.mem.eql(u8, tag, "sync-wal");
            const unmarked = failures != 0 and std.mem.eql(u8, tag, "write-marker");
            if ((good != all and !kept) or (good and unmarked)) {
                std.debug.print("#659 {any}, {s} {s} at {d}: {any}, saved {}\n", .{ case, kind, tag, at, told, all });
                return error.TestUnexpectedResult;
            }
            if (failures == 0) break;
        } else return error.SweepTooLong;
        if (at == 1 and !std.mem.startsWith(u8, tag, "read")) return error.PointNotReached;
        std.debug.print("#659 {t}, {d} files, replication {}: {s} at {d} of {s}\n", .{ case.how, case.files, case.replication, kind, at - 1, tag });
    };
}

test "#659: a write that replication backpressure refuses returns the error, and what was accepted is saved" {
    if (!cwal_set.available) return error.SkipZigTest;
    const When = enum { before_the_open_write, by_the_open_write, before_the_joined_write };
    for (std.enums.values(When)) |when| {
        var d = Dir.init();
        defer d.deinit();
        const main = try Commit.cases[3].setup(&d);
        var db = try openWaiting(main);
        defer db.deinit();
        var other = try openWaiting(main);
        defer other.deinit();
        try std.testing.expectEqual(0, (try db.replicationStatus(std.testing.allocator)).copy_lag_bytes);
        try db.setReplicationOptions(.{ .policy = .backpressure, .copy_lag_limit_bytes = 1 });
        // Each file has its own copy lag.
        if (when == .before_the_open_write) try other.exec("insert into r values (3)");
        {
            var open = try db.sqlite_db.prepare("insert into r values (11), (12) returning n");
            defer open.deinit();
            if (when == .before_the_open_write) {
                try std.testing.expectError(error.ReplicationBackpressure, open.step());
            } else {
                try std.testing.expectEqual(.row, try open.step());
                const joined = "insert into v values (11), (12)";
                if (when == .before_the_joined_write) {
                    try other.exec("insert into vector_store.v values (3)");
                    try std.testing.expectError(error.ReplicationBackpressure, db.exec(joined));
                } else try db.exec(joined);
                try std.testing.expectEqual(.row, try open.step());
                try std.testing.expectEqual(.done, try open.step());
            }
        }
        var st = try other.sqlite_db.prepare("select (select group_concat(n, ' ') from r) || ' | ' || (select group_concat(n, ' ') from vector_store.v)");
        defer st.deinit();
        try std.testing.expectEqual(.row, try st.step());
        try std.testing.expectEqualStrings(switch (when) {
            .before_the_open_write => "1 3 | 1",
            .by_the_open_write => "1 11 12 | 1 11 12",
            .before_the_joined_write => "1 11 12 | 1 3",
        }, st.columnText(0));
    }
}
