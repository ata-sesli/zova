//! A backup, compaction, create, conversion or new store killed at each step
//! (#675, #687, #760): a file at the copy's
//! final name is a finished copy, and no file left behind opens the
//! original's stores. Runs in the membership suite, whose build has the
//! CWAL test hooks.

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
const sqlite = @import("sqlite.zig");
const test_child = @import("test_child.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const testingMakePlain = @import("zova_test_support.zig").testingMakePlain;
const testingSwitchToCwal = @import("zova_test_support.zig").testingSwitchToCwal;

const Database = zova.Database;
const testing = std.testing;
const io = testing.io;

const saved = "an object in the bound store";

const Copy = enum {
    backup,
    backup_files,
    compact,
    compact_files,

    fn run(self: Copy, db: *Database, out: [:0]const u8, progress: ?zova.ProgressCallback) !void {
        const files = self.hasFiles();
        switch (self) {
            .backup, .backup_files => try db.backupTo(out, .{ .store_files = files, .progress = progress }),
            .compact, .compact_files => try db.compactTo(out, .{ .store_files = files, .progress = progress }),
        }
    }

    fn hasFiles(self: Copy) bool {
        return self == .backup_files or self == .compact_files;
    }
};

/// A set in `src/` with an object store and a vector store, and an empty
/// directory `out/` for its copies.
const Fixture = struct {
    tmp: testing.TmpDir,
    buffers: [2][std.fs.max_path_bytes]u8 = undefined,

    fn init(self: *Fixture) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}) };
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDir(io, "src", .default_dir);
        try self.tmp.dir.createDir(io, "out", .default_dir);
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        var db = try Database.create(try self.main());
        defer db.deinit();
        const objects = try testingDbPath(&buffer, self.tmp.sub_path[0..], "src/objects.zova");
        try zova.createObjectStore(objects);
        try db.bindObjectStore(objects);
        const vectors = try testingDbPath(&buffer, self.tmp.sub_path[0..], "src/vectors.zova");
        try zova.createVectorStore(vectors);
        try db.bindNamedStore(.vector, "default", vectors);
        _ = try db.putObject(saved);
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    }

    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
    }

    fn main(self: *Fixture) ![:0]const u8 {
        return testingDbPath(&self.buffers[0], self.tmp.sub_path[0..], "src/main.zova");
    }

    fn out(self: *Fixture) ![:0]const u8 {
        return testingDbPath(&self.buffers[1], self.tmp.sub_path[0..], "out/copy.zova");
    }

    /// Check every file in `out/`, delete it, and return whether the copy's
    /// main was among them. Call with the original files gone.
    fn takeCopy(self: *Fixture) !bool {
        var dir = try self.tmp.dir.openDir(io, "out", .{ .iterate = true });
        defer dir.close(io);
        const finished = if (dir.access(io, "copy.zova", .{})) |_| true else |_| false;
        if (finished) {
            // A copy at its final name is a CWAL set of its own (#687).
            try testing.expect(try zova.classifyCommitProtocol(try self.out()) == .cwal2);
            // Its first open can be read-only.
            {
                var reader = try Database.openWithOptions(try self.out(), .{ .read_only = true });
                defer reader.deinit();
                try testing.expect(try reader.hasObject(zova.objectId(saved)));
            }
            var copy = try Database.open(try self.out());
            defer copy.deinit();
            try testing.expect(try copy.hasObject(zova.objectId(saved)));
            try testing.expect(try copy.hasVector("v", "a"));
        }
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            const path = try std.fmt.bufPrintSentinel(&buffer, ".zig-cache/tmp/{s}/out/{s}", .{ self.tmp.sub_path[0..], entry.name }, 0);
            if (std.mem.endsWith(u8, entry.name, ".unfinished")) {
                try testing.expectError(error.NotZovaPath, Database.open(path));
            } else if (std.mem.endsWith(u8, entry.name, ".zova")) {
                // A store file: whole, whether or not its main is here.
                var store = try sqlite.Database.open(path);
                defer store.deinit();
                var check = try store.prepare("select (select quick_check from pragma_quick_check), (select count(*) from _zova_meta) > 0");
                defer check.deinit();
                try testing.expectEqual(sqlite.Step.row, try check.step());
                try testing.expectEqualStrings("ok", check.columnText(0));
                try testing.expectEqual(@as(i64, 1), check.columnInt64(1));
            }
        }
        try self.tmp.dir.deleteTree(io, "out");
        try self.tmp.dir.createDir(io, "out", .default_dir);
        return finished;
    }
};

fn copyChild(main: [:0]const u8, out: [:0]const u8, copy: Copy) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try copy.run(&db, out, null);
}

test "a copy killed at each step leaves a finished copy or none, and can be repeated (#675)" {
    if (!cwal_set.available) return error.SkipZigTest;
    const points = [_]struct { name: []const u8, files_only: bool = false, finished: bool = false }{
        .{ .name = "copy-main-copied" },
        .{ .name = "copy-stores-copied", .files_only = true },
        .{ .name = "copy-verified" },
        // `cwal_set.enable`, whose steps have these names.
        .{ .name = "enable_key" },
        .{ .name = "enable_markers" },
        .{ .name = "enable_checkpoints" },
        .{ .name = "enable_flag_commit" },
        .{ .name = "copy-finished" },
        .{ .name = "copy-store-renamed", .files_only = true },
        .{ .name = "copy-main-renamed", .finished = true },
    };
    for (std.enums.values(Copy)) |copy| {
        for (points) |point| {
            if (point.files_only and !copy.hasFiles()) continue;
            errdefer std.debug.print("{t} killed at {s}\n", .{ copy, point.name });
            var f: Fixture = undefined;
            try f.init();
            defer f.deinit();
            var child = try cwal_child.spawn(copyChild, .{ try f.main(), try f.out(), copy }, .{ .env = &.{.{ "CWAL_KILL", point.name }} });
            try testing.expectEqual(.killed, try cwal_child.outcome(&child));

            try f.tmp.dir.rename("src", f.tmp.dir, "moved", io);
            try testing.expectEqual(point.finished, try f.takeCopy());
            try f.tmp.dir.rename("moved", f.tmp.dir, "src", io);

            var db = try Database.open(try f.main());
            defer db.deinit();
            try testing.expect(try db.hasObject(zova.objectId(saved)));
            try copy.run(&db, try f.out(), null);
        }
    }
}

fn createChild(_: [:0]const u8, out: [:0]const u8) !void {
    var db = try Database.create(out);
    db.deinit();
}

fn convertChild(source: [:0]const u8, out: [:0]const u8) !void {
    try zova.convertSqliteToZova(source, out);
}

test "a database whose create or conversion is killed at each step is complete or not there (#687)" {
    if (!cwal_set.available) return error.SkipZigTest;
    const steps = [_][]const u8{ "enable_key", "enable_markers", "enable_checkpoints", "enable_flag_commit" };
    inline for (.{ createChild, convertChild }, .{ "create-initialized", "copy-verified" }) |child_main, first| {
        for ([_][]const u8{first} ++ steps ++ [_][]const u8{"copy-main-renamed"}) |point| {
            errdefer std.debug.print("{s}: killed at {s}\n", .{ first, point });
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
            const source = try testingDbPath(&buffers[0], tmp.sub_path[0..], "app.db");
            const out = try testingDbPath(&buffers[1], tmp.sub_path[0..], "new.zova");
            {
                var raw = try sqlite.Database.open(source);
                defer raw.deinit();
                try raw.exec("create table t(x); insert into t values (1)");
            }
            var child = try cwal_child.spawn(child_main, .{ source, out }, .{ .env = &.{.{ "CWAL_KILL", point }} });
            try testing.expectEqual(.killed, try cwal_child.outcome(&child));

            const finished = std.mem.eql(u8, point, "copy-main-renamed");
            try testing.expectEqual(finished, if (tmp.dir.access(io, "new.zova", .{})) |_| true else |_| false);
            // What is left does not stop a second try.
            if (!finished) try child_main(source, out);
            try testing.expect(try zova.classifyCommitProtocol(out) == .cwal2);
            var db = try Database.open(out);
            defer db.deinit();
            try db.exec("create table if not exists t(x); insert into t values (2)");
        }
    }
}

const StoreMaker = struct {
    kind: zova.StoreKind,
    /// Split the store off the database, or create it by itself.
    split: bool,

    fn run(self: StoreMaker, main: [:0]const u8, out: [:0]const u8) !void {
        if (!self.split) return switch (self.kind) {
            .object => zova.createObjectStore(out),
            .vector => zova.createVectorStore(out),
            .graph => zova.createGraphStore(out),
        };
        var db = try Database.open(main);
        defer db.deinit();
        switch (self.kind) {
            .object => _ = try db.splitObjectStore(out),
            .vector => _ = try db.splitVectorStore(out),
            .graph => _ = try db.splitGraphStore(out),
        }
    }
};

fn storeChild(maker: StoreMaker, main: [:0]const u8, out: [:0]const u8) !void {
    try maker.run(main, out);
}

test "a store whose creation is killed at each step is complete or not there (#760)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(zova.StoreKind)) |kind| for ([_]bool{ false, true }) |split| {
        for ([_][]const u8{ "store-file-created", "store-initialized", "copy-main-renamed" }) |point| {
            errdefer std.debug.print("{t}, split {}, killed at {s}\n", .{ kind, split, point });
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDir(io, "out", .default_dir);
            var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
            const main = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
            const out = try testingDbPath(&buffers[1], tmp.sub_path[0..], "out/new.zova");
            {
                var db = try Database.create(main);
                db.deinit();
            }
            const maker: StoreMaker = .{ .kind = kind, .split = split };
            var child = try cwal_child.spawn(storeChild, .{ maker, main, out }, .{ .env = &.{.{ "CWAL_KILL", point }} });
            try testing.expectEqual(.killed, try cwal_child.outcome(&child));

            const finished = std.mem.eql(u8, point, "copy-main-renamed");
            var dir = try tmp.dir.openDir(io, "out", .{ .iterate = true });
            defer dir.close(io);
            var found = false;
            var it = dir.iterate();
            while (try it.next(io)) |entry| {
                if (std.mem.eql(u8, entry.name, "new.zova")) found = true else try testing.expect(std.mem.indexOf(u8, entry.name, ".unfinished") != null);
            }
            try testing.expectEqual(finished, found);
            // What is left does not stop a second try. A split takes the
            // finished store; a create keeps it.
            if (split or !finished) try maker.run(main, out) else try testing.expectError(error.DestinationExists, maker.run(main, out));
            var db = try Database.open(main);
            defer db.deinit();
            if (!split) try db.bindNamedStore(kind, "default", out);
            switch (kind) {
                .object => _ = try db.putObject(saved),
                .vector => try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 }),
                .graph => try db.createGraph("g"),
            }
        }
    };
}

fn migrateChild(main: [:0]const u8, out: [:0]const u8) !void {
    try zova.migrateDatabase(main, out, .{});
}

test "a migration of a plain-WAL set killed at each step leaves a finished copy or none (#687)" {
    if (!cwal_set.available) return error.SkipZigTest;
    const points = [_][]const u8{ "copy-main-copied", "copy-stores-copied", "copy-verified", "enable_key", "enable_markers", "enable_checkpoints", "enable_flag_commit", "copy-finished", "copy-store-renamed", "copy-main-renamed" };
    for (points) |point| {
        errdefer std.debug.print("killed at {s}\n", .{point});
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try testingMakePlain(try f.main(), .done);
        var child = try cwal_child.spawn(migrateChild, .{ try f.main(), try f.out() }, .{ .env = &.{.{ "CWAL_KILL", point }} });
        try testing.expectEqual(.killed, try cwal_child.outcome(&child));

        try f.tmp.dir.rename("src", f.tmp.dir, "moved", io);
        try testing.expectEqual(std.mem.eql(u8, point, "copy-main-renamed"), try f.takeCopy());
        try f.tmp.dir.rename("moved", f.tmp.dir, "src", io);

        // The source is still the plain-WAL set, and migrates again.
        try testing.expect(try zova.classifyCommitProtocol(try f.main()) == .plain_wal);
        try zova.migrateDatabase(try f.main(), try f.out(), .{});
        try testing.expect(try f.takeCopy());
    }
}

fn switchChild(main: [:0]const u8) !void {
    try testingSwitchToCwal(main, null);
}

test "migrate and restore read a set whose switch to CWAL stopped before its commit (#687)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "enable_key", "enable_markers", "enable_checkpoints", "enable_flag_commit" }) |point| {
        errdefer std.debug.print("switch killed at {s}\n", .{point});
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try testingMakePlain(try f.main(), .done);
        var child = try cwal_child.spawn(switchChild, .{try f.main()}, .{ .env = &.{.{ "CWAL_KILL", point }} });
        try testing.expectEqual(.killed, try cwal_child.outcome(&child));

        if (std.mem.eql(u8, point, "enable_flag_commit")) {
            // The switch is committed: the next open for writing finishes it.
            try testing.expectError(error.CommitSetNeedsRepair, zova.migrateDatabase(try f.main(), try f.out(), .{}));
            try testing.expectError(error.CommitSetNeedsRepair, zova.restoreBackup(try f.main(), try f.out(), .{ .store_files = true }));
            try testing.expect(!try f.takeCopy());
            var db = try Database.open(try f.main());
            defer db.deinit();
            try testing.expect(db.cwal_conn != null);
            try testing.expect(try db.hasObject(zova.objectId(saved)));
            continue;
        }
        try zova.migrateDatabase(try f.main(), try f.out(), .{});
        try testing.expect(try f.takeCopy());
        try zova.restoreBackup(try f.main(), try f.out(), .{ .store_files = true });
        try testing.expect(try f.takeCopy());
    }
}

/// Makes the same copy with another handle while the first one runs.
const Rival = struct {
    copy: Copy,
    main: [:0]const u8,
    out: [:0]const u8,
    done: bool = false,

    fn report(context: ?*anyopaque, _: zova.Progress) zova.Error!void {
        const self: *Rival = @ptrCast(@alignCast(context.?));
        if (self.done) return;
        self.done = true;
        var db = try Database.open(self.main);
        defer db.deinit();
        self.copy.run(&db, self.out, null) catch return error.CantOpen;
    }
};

test "of two copies to one name the second to finish fails and leaves the first (#675)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Copy)) |copy| {
        errdefer std.debug.print("{t}\n", .{copy});
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        {
            var db = try Database.open(try f.main());
            defer db.deinit();
            var rival: Rival = .{ .copy = copy, .main = try f.main(), .out = try f.out() };
            try testing.expectError(error.DestinationExists, copy.run(&db, try f.out(), .{ .context = &rival, .report = Rival.report }));
            try testing.expect(rival.done);
        }
        {
            var dir = try f.tmp.dir.openDir(io, "out", .{ .iterate = true });
            defer dir.close(io);
            var it = dir.iterate();
            while (try it.next(io)) |entry| try testing.expect(std.mem.indexOf(u8, entry.name, ".unfinished") == null);
        }
        try testing.expect(try f.takeCopy());
    }
}

test "a copy beside the WAL or journal of a deleted database fails before it writes, and leaves that file (#675)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var db = try Database.open(try f.main());
    defer db.deinit();
    for (std.enums.values(Copy)) |copy| for ([_][]const u8{ "copy.zova", "copy.vectors.default.zova" }) |name| for ([_][]const u8{ "-wal", "-journal" }) |suffix| {
        const store_name = !std.mem.eql(u8, name, "copy.zova");
        if (store_name and !copy.hasFiles()) continue;
        errdefer std.debug.print("{t} beside {s}{s}\n", .{ copy, name, suffix });
        var buffer: [64]u8 = undefined;
        const left = try std.fmt.bufPrint(&buffer, "out/{s}{s}", .{ name, suffix });
        try f.tmp.dir.writeFile(io, .{ .sub_path = left, .data = "pages" });
        _ = zova.takeErrorDetail(error.DestinationExists);
        var steps: usize = 0;
        try testing.expectError(error.DestinationExists, copy.run(&db, try f.out(), .{ .context = &steps, .report = countStep }));
        const detail = zova.takeErrorDetail(error.DestinationExists) orelse return error.NoDetail;
        try testing.expect(std.mem.indexOf(u8, detail, left["out/".len..]) != null);
        try testing.expectEqual(@as(usize, 0), steps);
        {
            var dir = try f.tmp.dir.openDir(io, "out", .{ .iterate = true });
            defer dir.close(io);
            var it = dir.iterate();
            while (try it.next(io)) |entry| try testing.expectEqualStrings(left["out/".len..], entry.name);
        }
        var bytes: [8]u8 = undefined;
        try testing.expectEqualStrings("pages", try f.tmp.dir.readFile(io, left, &bytes));

        // An empty one holds nothing.
        try f.tmp.dir.writeFile(io, .{ .sub_path = left, .data = "" });
        try copy.run(&db, try f.out(), null);
        try testing.expect(try f.takeCopy());
    };
}

/// A copy reports no step before it writes.
fn countStep(context: ?*anyopaque, _: zova.Progress) zova.Error!void {
    const steps: *usize = @ptrCast(@alignCast(context.?));
    steps.* += 1;
}

/// A copy of a database without stores while another process prepares a
/// transaction and dies or pauses there. The other process starts before the
/// copy, or when the copy's `VACUUM INTO` starts.
const PrepareBesideCopy = struct {
    main: [:0]const u8,
    dir: [:0]const u8,
    /// `CWAL_CRASH_AT` or `CWAL_PAUSE`, and its value.
    hook: [2][:0]const u8,
    child: ?test_child.Child = null,
    ended: ?cwal_child.Outcome = null,
    failed: ?anyerror = null,

    const xid: zova.PreparedXid = @splat(7);

    fn prepare(main: [:0]const u8, hook: [:0]const u8, value: [:0]const u8) !void {
        var db = try Database.open(main);
        defer db.deinit();
        cwal_child.setHooks(&.{.{ hook, value }});
        try db.beginPreparable(.{ .writes = &.{.main} });
        try db.exec("insert into t values (1)");
        _ = try db.prepareTransaction(xid);
    }

    /// Returns once the process has ended, or paused.
    fn start(self: *PrepareBesideCopy) !void {
        self.child = try cwal_child.spawn(prepare, .{ self.main, self.hook[0], self.hook[1] }, .{ .env = &.{ .{ "CWAL_PAUSE_DIR", self.dir }, .{ "CWAL_LABEL", "p" } } });
        if (std.mem.eql(u8, self.hook[0], "CWAL_CRASH_AT")) {
            self.ended = try cwal_child.outcome(&self.child.?);
            return;
        }
        var buffer: [std.fs.max_path_bytes + 64]u8 = undefined;
        const reached = try std.fmt.bufPrintSentinel(&buffer, "{s}/p.{s}.reached", .{ self.dir, self.hook[1] }, 0);
        for (0..15_000) |_| {
            if (cwal.os.exists(reached)) return;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.Timeout;
    }

    fn deinit(self: *PrepareBesideCopy) void {
        if (self.child) |*child| child.kill();
    }

    fn onStatement(_: c_uint, context: ?*anyopaque, _: ?*anyopaque, sql: ?*anyopaque) callconv(.c) c_int {
        const self: *PrepareBesideCopy = @ptrCast(@alignCast(context.?));
        const text: [*:0]const u8 = @ptrCast(sql.?);
        if (self.child == null and self.failed == null and std.mem.startsWith(u8, std.mem.span(text), "vacuum into")) self.start() catch |err| {
            self.failed = err;
        };
        return 0;
    }

    fn rows(path: [:0]const u8) !i64 {
        var db = try Database.openWithOptions(path, .{ .read_only = true });
        defer db.deinit();
        var stmt = try db.sqlite_db.prepare("select count(*) from t");
        defer stmt.deinit();
        try testing.expectEqual(sqlite.Step.row, try stmt.step());
        return stmt.columnInt64(0);
    }

    /// Whether the copy holds the row, which nobody has committed, and how
    /// the other process ended (null: it is paused).
    fn run(copy: Copy, at_vacuum: bool, hook: [2][:0]const u8) !struct { bool, ?cwal_child.Outcome } {
        errdefer std.debug.print("^ {t}, at vacuum {}, {s} {s}\n", .{ copy, at_vacuum, hook[0], hook[1] });
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
        const main = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
        const out = try testingDbPath(&buffers[1], tmp.sub_path[0..], "copy.zova");
        var db = try Database.create(main);
        defer db.deinit();
        try db.exec("create table t(x)");
        var beside: PrepareBesideCopy = .{ .main = main, .dir = try testingDbPath(&buffers[2], tmp.sub_path[0..], "."), .hook = hook };
        defer beside.deinit();
        if (at_vacuum) {
            _ = sqlite.c.sqlite3_trace_v2(db.sqlite_db.handle, sqlite.c.SQLITE_TRACE_STMT, onStatement, &beside);
        } else try beside.start();
        const copied = copy.run(&db, out, null);
        _ = sqlite.c.sqlite3_trace_v2(db.sqlite_db.handle, 0, null, null);
        if (beside.failed) |err| return err;
        try testing.expect(beside.child != null);
        try copied;
        return .{ try rows(out) != 0, beside.ended };
    }

    /// Make the copy once for each step of the prepare at which the other
    /// process can die, and once after it has prepared, then once for each
    /// named step at which it pauses. Returns how many copies hold the row.
    fn sweep(copy: Copy, at_vacuum: bool) !usize {
        var wrong: [2]usize = @splat(0);
        var at: u64 = 1;
        while (true) : (at += 1) {
            var number: [24]u8 = undefined;
            const has, const ended = try run(copy, at_vacuum, .{ "CWAL_CRASH_AT", try std.fmt.bufPrintSentinel(&number, "{d}", .{at}, 0) });
            if (has) wrong[0] += 1;
            switch (ended.?) {
                .killed => {},
                .failed => return error.TestUnexpectedResult,
                .finished => break,
            }
        }
        try testing.expect(at > 5);
        for ([_][:0]const u8{ "prep-before-rename", "prep-renamed", "prep-sidecar-durable", "prep-before-rollback" }) |point| {
            const has, _ = try run(copy, at_vacuum, .{ "CWAL_PAUSE", point });
            if (has) wrong[1] += 1;
        }
        std.debug.print("{t}, at vacuum {}: {d} deaths, wrong copies: {d} beside a dead prepare, {d} beside a paused one\n", .{ copy, at_vacuum, at - 1, wrong[0], wrong[1] });
        return wrong[0] + wrong[1];
    }
};

test "a copy without stores holds nothing of a transaction that is only prepared (#939)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Copy{ .backup, .compact, .compact_files }) |copy| try testing.expectEqual(0, try PrepareBesideCopy.sweep(copy, false));
    try testing.expectEqual(0, try PrepareBesideCopy.sweep(.compact, true));
}

test "mutation compact-main-unchecked: a compact copy holds rows that nobody has committed (#939)" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "compact-main-unchecked" }});
    defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
    try testing.expect(try PrepareBesideCopy.sweep(.compact, false) != 0);
    try testing.expect(try PrepareBesideCopy.sweep(.compact, true) != 0);
}
