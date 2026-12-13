//! Enabling and disabling replication on a CWAL set (#359): member-file
//! protection P3 (each WAL under the hidden name `<file>-zwal`, page-1
//! bytes 18/19 = 3 on disk), every state a stopped enable or disable
//! leaves, bind refusal, copies, and the opener matrix: foreign SQLite
//! openers must refuse every file of an enabled set without changing it.

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const replication_identity = @import("database/replication_identity.zig");
const node_state = if (cwal_set.available) @import("cwal/node_state.zig") else struct {};
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const sqlite = @import("sqlite.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const testingCreatePlain = @import("zova_test_support.zig").testingCreatePlain;
const testingUseWal = @import("zova_test_support.zig").testingUseWal;

const Database = zova.Database;

const Paths = struct {
    buffers: [5][std.fs.max_path_bytes]u8 = undefined,
    main: [:0]const u8 = undefined,
    store: [:0]const u8 = undefined,
    main_hidden: [:0]const u8 = undefined,
    store_hidden: [:0]const u8 = undefined,
    state_dir: [:0]const u8 = undefined,

    fn init(self: *Paths, tmp: *std.testing.TmpDir) !void {
        self.main = try testingDbPath(&self.buffers[0], tmp.sub_path[0..], "main.zova");
        self.store = try testingDbPath(&self.buffers[1], tmp.sub_path[0..], "store.zova");
        self.main_hidden = try std.fmt.bufPrintSentinel(&self.buffers[2], "{s}-zwal", .{self.main}, 0);
        self.store_hidden = try std.fmt.bufPrintSentinel(&self.buffers[3], "{s}-zwal", .{self.store}, 0);
        self.state_dir = try std.fmt.bufPrintSentinel(&self.buffers[4], "{s}-repl", .{self.main}, 0);
    }
};

/// A CWAL set of main and a vector store with three rows in `t`, closed.
fn createCwalSet(paths: *const Paths) !void {
    try zova.createVectorStore(paths.store);
    {
        var db = try testingCreatePlain(paths.main);
        defer db.deinit();
        try db.bindVectorStore(paths.store);
        _ = try testingUseWal(&db);
        try db.exec("create table t(x); insert into t values (1), (2), (3)");
    }
    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.setCommitProtocol(.cwal);
}

fn createEnabledSet(paths: *const Paths) !void {
    try createCwalSet(paths);
    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.enableReplication(.{});
}

fn exists(path: [:0]const u8) bool {
    return std.c.access(path.ptr, std.c.F_OK) == 0;
}

fn rawVersions(path: [:0]const u8) ![2]u8 {
    const fd = std.c.open(path.ptr, .{}, @as(c_uint, 0));
    if (fd < 0) return error.Open;
    defer _ = std.c.close(fd);
    var bytes: [2]u8 = undefined;
    if (std.c.pread(fd, &bytes, 2, 18) != 2) return error.Read;
    return bytes;
}

fn fileSize(path: [:0]const u8) !i64 {
    const fd = std.c.open(path.ptr, .{}, @as(c_uint, 0));
    if (fd < 0) return error.Open;
    defer _ = std.c.close(fd);
    const end = std.c.lseek(fd, 0, std.c.SEEK.END);
    if (end < 0) return error.Seek;
    return end;
}

fn queryCount(db: *Database, sql: [:0]const u8) !i64 {
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    try std.testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

/// Every file of both members has P3 and the state file exists.
fn expectProtectedFiles(paths: *const Paths) !void {
    for ([_][:0]const u8{ paths.main, paths.store }) |path| {
        try std.testing.expectEqual([2]u8{ 3, 3 }, try rawVersions(path));
    }
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][:0]const u8{ paths.main, paths.store }) |path| {
        const wal = try std.fmt.bufPrintSentinel(&buffer, "{s}-wal", .{path}, 0);
        try std.testing.expect(!exists(wal));
    }
    const state = try std.fmt.bufPrintSentinel(&buffer, "{s}/state", .{paths.state_dir}, 0);
    try std.testing.expect(exists(state));
}

/// The set opens read-write as a CWAL set without replication, with
/// nothing of P3 or the history left, and `t` holds `rows` rows.
fn expectDisabled(paths: *const Paths, rows: i64) !void {
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try std.testing.expectEqual(Database.CommitProtocol.cwal, db.commitProtocol());
        try std.testing.expect(!db.replicationEnabled());
        // Main keeps any history id it adopted (#402: transitions write no
        // page of main); the node state names no history.
        if (try node_state.read(paths.main)) |node| {
            try std.testing.expectEqual(node_state.Role.disabled, node.role);
            try std.testing.expect(node.current == null);
            try std.testing.expect(!node.history_adoption_pending);
        }
        try std.testing.expectEqual(rows, try queryCount(&db, "select count(*) from t"));
    }
    for ([_][:0]const u8{ paths.main, paths.store }) |path| {
        try std.testing.expectEqual([2]u8{ 2, 2 }, try rawVersions(path));
    }
    try std.testing.expect(!exists(paths.main_hidden));
    try std.testing.expect(!exists(paths.store_hidden));
    try std.testing.expect(!exists(paths.state_dir));
}

test "a CWAL set enables replication, opens writers and readers, and disables" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var history: [16]u8 = undefined;
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try std.testing.expect(!db.replicationEnabled());
        try db.enableReplication(.{ .policy = .retain });
        try std.testing.expect(db.replicationEnabled());
        try expectProtectedFiles(&paths);
        history = (try replication_identity.read(&db.sqlite_db)).?;
        // Enabling again changes nothing.
        try db.enableReplication(.{});
        try std.testing.expectEqualSlices(u8, &history, &(try replication_identity.read(&db.sqlite_db)).?);
        // Writes land in the hidden WALs; SQLite reads the true header.
        try db.exec("insert into t values (4)");
        try db.begin();
        try db.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
        try db.commit();
        try std.testing.expect(try fileSize(paths.main_hidden) > 32);
        try std.testing.expect(try fileSize(paths.store_hidden) > 32);
        try std.testing.expectEqual(@as(i64, 4), try queryCount(&db, "select count(*) from t"));

        var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
        defer reader.deinit();
        try std.testing.expect(reader.replicationEnabled());
        try std.testing.expectEqual(@as(i64, 4), try queryCount(&reader, "select count(*) from t"));
        try std.testing.expect(try reader.hasVectorCollection("c"));
        try std.testing.expectError(error.ReadOnly, reader.disableReplication());
    }
    try expectProtectedFiles(&paths);
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try std.testing.expect(db.replicationEnabled());
        try std.testing.expectEqualSlices(u8, &history, &(try replication_identity.read(&db.sqlite_db)).?);
        try std.testing.expectEqual(@as(i64, 4), try queryCount(&db, "select count(*) from t"));
        try db.disableReplication();
        try std.testing.expect(!db.replicationEnabled());
        try std.testing.expectEqual(@as(i64, 4), try queryCount(&db, "select count(*) from t"));
        // Disabling again changes nothing.
        try db.disableReplication();
    }
    try expectDisabled(&paths, 4);

    // A new enable starts a new history.
    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.enableReplication(.{});
    try std.testing.expect(!std.mem.eql(u8, &history, &(try replication_identity.read(&db.sqlite_db)).?));
}

test "enabling replication needs a CWAL set and the set alone" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    {
        var db = try testingCreatePlain(paths.main);
        defer db.deinit();
        _ = try testingUseWal(&db);
        try std.testing.expectError(error.Misuse, db.enableReplication(.{}));
        try std.testing.expectError(error.Misuse, db.disableReplication());
        try db.setCommitProtocol(.cwal);
        try db.exec("create table t(x)");
    }
    var db = try Database.open(paths.main);
    defer db.deinit();
    {
        var other = try Database.openWithOptions(paths.main, .{ .read_only = true });
        defer other.deinit();
        try std.testing.expectError(error.Busy, db.enableReplication(.{}));
    }
    try std.testing.expect(!db.replicationEnabled());
    try db.begin();
    try std.testing.expectError(error.ObjectTransactionActive, db.enableReplication(.{}));
    try db.rollback();
    try db.enableReplication(.{});
    try std.testing.expect(db.replicationEnabled());
    try std.testing.expectEqual([2]u8{ 3, 3 }, try rawVersions(paths.main));
}

test "an enable stopped at each step is rolled back by the next read-write open" {
    if (!cwal_set.available) return error.SkipZigTest;
    inline for (.{ .repl_enable_switch, .repl_enable_checkpoints, .repl_enable_protect_store, .repl_enable_protect_main }) |step| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var paths: Paths = .{};
        try paths.init(&tmp);
        try createCwalSet(&paths);
        {
            var db = try Database.open(paths.main);
            defer db.deinit();
            try db.exec("insert into t values (4)");
            cwal_set.test_stop = step;
            try std.testing.expectError(error.Interrupt, db.enableReplication(.{}));
        }
        // No state file yet: the history never began. A reader must not
        // roll it back.
        try std.testing.expect(!exists(paths.state_dir));
        try std.testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(paths.main, .{ .read_only = true }));
        try expectDisabled(&paths, 4);
        var db = try Database.open(paths.main);
        defer db.deinit();
        try db.enableReplication(.{});
        try std.testing.expect(db.replicationEnabled());
    }
}

test "enable removes a leftover replication state directory" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);
    // A state directory with a state that names another history.
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdir(paths.state_dir.ptr, 0o755));
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const state = try std.fmt.bufPrintSentinel(&buffer, "{s}/state", .{paths.state_dir}, 0);
    {
        const fd = std.c.open(state.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(c_uint, 0o644));
        try std.testing.expect(fd >= 0);
        _ = std.c.write(fd, "stale", 5);
        _ = std.c.close(fd);
    }
    // Without node state it is no leftover of this node: a copy, fail
    // closed (#402).
    try std.testing.expectError(error.CommitSetNeedsRepair, Database.open(paths.main));
    try std.testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(paths.main, .{ .read_only = true }));
    // With the node state a disable leaves, the open removes it.
    {
        const id = cwal.fileId(paths.main.ptr).?;
        var node: node_state.State = .{ .node_id = node_state.newNodeId(), .install_dev = id.dev, .install_ino = id.ino, .role = .disabling };
        try node_state.write(paths.main, &node);
    }
    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.enableReplication(.{});
    try expectProtectedFiles(&paths);
    try std.testing.expect(try fileSize(state) != 5);
}

test "a disable stopped at each step is completed by the next read-write open" {
    if (!cwal_set.available) return error.SkipZigTest;
    inline for (.{ .repl_disable_state, .repl_disable_checkpoints, .repl_disable_unprotect_store, .repl_disable_unprotect_main }) |step| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var paths: Paths = .{};
        try paths.init(&tmp);
        try createEnabledSet(&paths);
        {
            var db = try Database.open(paths.main);
            defer db.deinit();
            try db.exec("insert into t values (4)");
            cwal_set.test_stop = step;
            try std.testing.expectError(error.Interrupt, db.disableReplication());
        }
        // The state file is gone first: the history has ended.
        try std.testing.expect(!exists(paths.state_dir));
        try std.testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(paths.main, .{ .read_only = true }));
        try expectDisabled(&paths, 4);
    }
}

/// Every file in the test directory, and every file of a directory in it:
/// its name and a hash of its bytes, sorted by name.
const DirImage = struct {
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct { name: []u8, hash: [32]u8 };

    fn take(tmp: *std.testing.TmpDir) !DirImage {
        var image: DirImage = .{};
        errdefer image.deinit();
        var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const dir_path = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        try image.addDir(dir_path, "");
        std.mem.sort(Entry, image.entries.items, {}, struct {
            fn less(_: void, a: Entry, b: Entry) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);
        return image;
    }

    fn addDir(self: *DirImage, dir_path: []const u8, prefix: []const u8) !void {
        const io = std.testing.io;
        var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer dir.close(io);
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            const name = try std.fmt.allocPrint(std.testing.allocator, "{s}{s}", .{ prefix, entry.name });
            errdefer std.testing.allocator.free(name);
            var hash: [32]u8 = @splat(0);
            if (entry.kind == .directory) {
                var sub_buffer: [std.fs.max_path_bytes]u8 = undefined;
                var prefix_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const sub_path = try std.fmt.bufPrint(&sub_buffer, "{s}/{s}", .{ dir_path, entry.name });
                const sub_prefix = try std.fmt.bufPrint(&prefix_buffer, "{s}/", .{name});
                try self.addDir(sub_path, sub_prefix);
            } else {
                const bytes = try dir.readFileAlloc(io, entry.name, std.testing.allocator, .limited(64 * 1024 * 1024));
                defer std.testing.allocator.free(bytes);
                std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
            }
            try self.entries.append(std.testing.allocator, .{ .name = name, .hash = hash });
        }
    }

    fn deinit(self: *DirImage) void {
        for (self.entries.items) |entry| std.testing.allocator.free(entry.name);
        self.entries.deinit(std.testing.allocator);
    }

    fn expectEqual(self: *const DirImage, other: *const DirImage) !void {
        try std.testing.expectEqual(self.entries.items.len, other.entries.items.len);
        for (self.entries.items, other.entries.items) |a, b| {
            try std.testing.expectEqualStrings(a.name, b.name);
            try std.testing.expectEqualSlices(u8, &a.hash, &b.hash);
        }
    }
};

test "a file of a replication-enabled set is refused as a bound store with nothing written" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createEnabledSet(&paths);
    // Frames left in both hidden WALs.
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try db.begin();
        try db.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
        try db.commit();
        _ = sqlite.c.sqlite3_db_config(db.sqlite_db.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    }
    var other_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const other_path = try testingDbPath(&other_buffer, tmp.sub_path[0..], "other.zova");
    var other = try testingCreatePlain(other_path);
    defer other.deinit();
    _ = try testingUseWal(&other);
    try other.exec("create table o(x)");

    var before = try DirImage.take(&tmp);
    defer before.deinit();
    try std.testing.expectError(error.BoundStoreInvalid, other.bindVectorStore(paths.store));
    try std.testing.expectError(error.BoundStoreInvalid, other.bindVectorStore(paths.main));
    try std.testing.expectError(error.BoundStoreInvalid, other.bindNamedStore(.vector, "v", paths.store));
    // A store is no set of its own, protected or not.
    try std.testing.expectError(error.NotZovaDatabase, Database.open(paths.store));
    var after = try DirImage.take(&tmp);
    defer after.deinit();
    try before.expectEqual(&after);

    // The enabled set itself changes no members yet (#361).
    var db = try Database.open(paths.main);
    defer db.deinit();
    var extra_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const extra = try testingDbPath(&extra_buffer, tmp.sub_path[0..], "extra.zova");
    try zova.createVectorStore(extra);
    try std.testing.expectError(error.Misuse, db.bindNamedStore(.vector, "extra", extra));
}

test "backupTo copies a replication-enabled set as a plain set without a history" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createEnabledSet(&paths);
    var backup_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const backup = try testingDbPath(&backup_buffer, tmp.sub_path[0..], "backup.zova");
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try db.exec("insert into t values (4)");
        try db.backupTo(backup, .{ .verify = true });
    }
    try std.testing.expectEqual([2]u8{ 2, 2 }, try rawVersions(backup));
    var copy = try Database.open(backup);
    defer copy.deinit();
    try std.testing.expectEqual(Database.CommitProtocol.plain_wal, copy.commitProtocol());
    try std.testing.expect(!copy.replicationEnabled());
    try std.testing.expect(try replication_identity.read(&copy.sqlite_db) == null);
    try std.testing.expectEqual(@as(i64, 4), try queryCount(&copy, "select count(*) from t"));
}

// The opener matrix (A4): the sqlite3 CLI and Python's sqlite3 module, each
// reading, reading through a read-only URI and writing, against main and a
// store, while the set is clean, while frames sit in its hidden WALs, and
// while a Zova handle holds it open. Every opener must refuse and leave
// every file unchanged. A missing tool skips its rows. When ZOVA_V16_CLI
// names a Zova 1.6.0 `zova` binary, its info, check and compact commands are
// openers too: each must fail and change nothing.

const python_opener =
    \\import sqlite3, sys
    \\mode, path = sys.argv[1], sys.argv[2]
    \\try:
    \\    if mode == "ro":
    \\        con = sqlite3.connect("file:" + path + "?mode=ro", uri=True)
    \\    else:
    \\        con = sqlite3.connect(path)
    \\    if mode == "write":
    \\        con.execute("create table zz_foreign(x)")
    \\        con.commit()
    \\    else:
    \\        con.execute("select count(*) from sqlite_schema").fetchall()
    \\except sqlite3.DatabaseError as error:
    \\    print("refused:", error)
    \\    sys.exit(3)
    \\print("opened")
;

const Opener = struct {
    name: []const u8,
    argv: []const []const u8,
};

const RunResult = struct { code: u8, output: []u8 };

fn runOpener(argv: []const []const u8) !?RunResult {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    if (std.c.getenv("PATH")) |value| try env.put("PATH", std.mem.span(value));
    if (std.c.getenv("HOME")) |value| try env.put("HOME", std.mem.span(value));
    const result = std.process.run(std.testing.allocator, threaded.io(), .{
        .argv = argv,
        .environ_map = &env,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer std.testing.allocator.free(result.stderr);
    defer std.testing.allocator.free(result.stdout);
    const output = try std.mem.concat(std.testing.allocator, u8, &.{ result.stdout, result.stderr });
    return .{
        .code = switch (result.term) {
            .exited => |value| @intCast(@min(value, 255)),
            else => 255,
        },
        .output = output,
    };
}

fn toolAvailable(argv: []const []const u8) bool {
    const result = (runOpener(argv) catch return false) orelse return false;
    defer std.testing.allocator.free(result.output);
    return result.code == 0;
}

/// Run every opener against both members and require each to refuse with
/// every file of the test directory unchanged.
fn expectOpenersRefuse(tmp: *std.testing.TmpDir, paths: *const Paths, have_cli: bool, have_python: bool, state_name: []const u8) !void {
    for ([_][:0]const u8{ paths.main, paths.store }) |target| {
        var ro_buffer: [std.fs.max_path_bytes + 32]u8 = undefined;
        const ro_uri = try std.fmt.bufPrint(&ro_buffer, "file:{s}?mode=ro", .{target});
        const openers = [_]Opener{
            .{ .name = "sqlite3 read", .argv = &.{ "sqlite3", target, "select count(*) from sqlite_schema" } },
            .{ .name = "sqlite3 read-only URI", .argv = &.{ "sqlite3", ro_uri, "select count(*) from sqlite_schema" } },
            .{ .name = "sqlite3 write", .argv = &.{ "sqlite3", target, "create table zz_foreign(x)" } },
            .{ .name = "python read", .argv = &.{ "python3", "-I", "-c", python_opener, "read", target } },
            .{ .name = "python read-only URI", .argv = &.{ "python3", "-I", "-c", python_opener, "ro", target } },
            .{ .name = "python write", .argv = &.{ "python3", "-I", "-c", python_opener, "write", target } },
        };
        for (openers) |opener| {
            const is_cli = std.mem.eql(u8, opener.argv[0], "sqlite3");
            if (is_cli and !have_cli) continue;
            if (!is_cli and !have_python) continue;
            var before = try DirImage.take(tmp);
            defer before.deinit();
            const result = (try runOpener(opener.argv)).?;
            defer std.testing.allocator.free(result.output);
            // Refused by SQLite's own header check, not by a lock.
            if (result.code == 0 or std.mem.indexOf(u8, result.output, "not a database") == null) {
                std.debug.print("opener matrix: {s} did not refuse {s} ({s}): {s}\n", .{ opener.name, target, state_name, result.output });
                return error.TestUnexpectedResult;
            }
            var after = try DirImage.take(tmp);
            defer after.deinit();
            try before.expectEqual(&after);
        }
        if (std.c.getenv("ZOVA_V16_CLI")) |value| {
            const cli = std.mem.span(value);
            for ([_][]const u8{ "info", "check", "compact" }) |command| {
                var before = try DirImage.take(tmp);
                defer before.deinit();
                const result = (try runOpener(&.{ cli, command, target })) orelse return error.FileNotFound;
                defer std.testing.allocator.free(result.output);
                if (result.code == 0) {
                    std.debug.print("opener matrix: zova 1.6.0 {s} did not refuse {s} ({s}): {s}\n", .{ command, target, state_name, result.output });
                    return error.TestUnexpectedResult;
                }
                var after = try DirImage.take(tmp);
                defer after.deinit();
                try before.expectEqual(&after);
            }
        }
    }
}

test "foreign SQLite openers refuse every file of a replication-enabled set and change nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    const have_cli = toolAvailable(&.{ "sqlite3", "-version" });
    const have_python = toolAvailable(&.{ "python3", "-I", "-c", "import sqlite3" });
    if (!have_cli and !have_python) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createEnabledSet(&paths);

    // Clean: checkpointed, nothing open.
    try expectOpenersRefuse(&tmp, &paths, have_cli, have_python, "clean");

    // Frames: commits only in the hidden WALs, nothing open.
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try db.exec("insert into t values (4)");
        try db.begin();
        try db.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
        try db.commit();
        _ = sqlite.c.sqlite3_db_config(db.sqlite_db.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    }
    try std.testing.expect(try fileSize(paths.main_hidden) > 32);
    try std.testing.expect(try fileSize(paths.store_hidden) > 32);
    try expectOpenersRefuse(&tmp, &paths, have_cli, have_python, "frames");

    // Held: a Zova writer has the set open with frames.
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try db.exec("insert into t values (5)");
        try expectOpenersRefuse(&tmp, &paths, have_cli, have_python, "held");
        try std.testing.expectEqual(@as(i64, 5), try queryCount(&db, "select count(*) from t"));
    }
    var db = try Database.open(paths.main);
    defer db.deinit();
    try std.testing.expectEqual(@as(i64, 5), try queryCount(&db, "select count(*) from t"));
    try std.testing.expect(try db.hasVectorCollection("c"));
}

test "Zova's own paths read a replication-enabled set and keep its protection" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createEnabledSet(&paths);
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const compact = try testingDbPath(&buffers[0], tmp.sub_path[0..], "compact.zova");
    const migrated = try testingDbPath(&buffers[1], tmp.sub_path[0..], "migrated.zova");
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try db.exec("create table big(b); insert into big values (zeroblob(400000)); drop table big");
        _ = sqlite.c.sqlite3_db_config(db.sqlite_db.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    }
    // Raw probes read through the CWAL VFS, frames included.
    try std.testing.expect(try zova.isReplicationProtected(paths.main));
    try std.testing.expect(try zova.isReplicationProtected(paths.store));
    try std.testing.expectEqual(zova.CommitProtocolProbe.cwal2, try zova.classifyCommitProtocol(paths.main));
    try std.testing.expectEqual(zova.FormatCompatibility.current, (try zova.probeDatabaseFormat(paths.main)).compatibility);
    {
        var raw = try zova.openSqliteReadOnly(paths.store);
        defer raw.deinit();
        var stmt = try raw.prepare("select value from _zova_meta where key = 'magic'");
        defer stmt.deinit();
        try std.testing.expect(try stmt.step() == .row);
    }
    try std.testing.expectError(error.NoMigrationPath, zova.migrateDatabase(paths.main, migrated, .{}));
    try std.testing.expect(!exists(migrated));
    try std.testing.expectError(error.CommitSetNeedsRepair, Database.openRefusedCwalSetForSalvageWithExtensions(paths.main, zova.bundledExtensionRegistry()));
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try std.testing.expectError(error.Misuse, db.setCommitProtocol(.plain_wal));
        try db.vacuum();
        _ = try db.checkpoint(.truncate);
        try db.compactTo(compact, .{ .verify = true });
        try std.testing.expectEqual(@as(i64, 3), try queryCount(&db, "select count(*) from t"));
    }
    try expectProtectedFiles(&paths);
    // A compact copy is a plain file outside WAL mode.
    try std.testing.expect(!try zova.isReplicationProtected(compact));
    var db = try Database.open(paths.main);
    defer db.deinit();
    try std.testing.expect(db.replicationEnabled());
    try std.testing.expectEqual(@as(i64, 3), try queryCount(&db, "select count(*) from t"));
}

test "replication cannot be enabled, nor CWAL disabled, while a prepared transaction is outstanding" {
    if (!cwal_set.available) return error.SkipZigTest;
    const filesystem = @import("database/filesystem.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);
    var xid: [16]u8 = @splat(0x5c);
    xid[0] = 1;
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        // Prepare through the CWAL connection: internal until P6 (#401).
        const conn = db.cwal_conn.?;
        try conn.beginDeclared(1, 1);
        try conn.exec("insert into main.t values (4)");
        try conn.prepare(xid);
        try std.testing.expectError(error.Misuse, db.enableReplication(.{}));
        const detail = filesystem.takeDetail(error.Misuse).?;
        try std.testing.expect(std.mem.indexOf(u8, detail, "replication cannot be enabled while 1 prepared transaction(s) are outstanding") != null);
        try std.testing.expect(!db.replicationEnabled());
        try std.testing.expect(!exists(paths.state_dir));
    }
    // The sidecar alone keeps it outstanding: a fresh handle rebuilds the
    // hold, and a disable of CWAL is refused too.
    var db = try Database.open(paths.main);
    defer db.deinit();
    try std.testing.expectError(error.Misuse, db.enableReplication(.{}));
    try std.testing.expectError(error.Misuse, db.setCommitProtocol(.plain_wal));
    try std.testing.expect(std.mem.indexOf(u8, filesystem.takeDetail(error.Misuse).?, "CWAL cannot be disabled") != null);
    const conn = db.cwal_conn.?;
    try std.testing.expect((try conn.resolveOutcome(xid, true)).recorded);
    try db.enableReplication(.{});
    try std.testing.expect(db.replicationEnabled());
    var stmt = try db.prepare("select count(*) from t");
    defer stmt.deinit();
    try std.testing.expectEqual(.row, try stmt.step());
    try std.testing.expectEqual(@as(i64, 4), stmt.columnInt64(0));
}

test "a prepared transaction on a protected set commits over its base after checkpoints (#405)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createEnabledSet(&paths);
    var xid: [16]u8 = @splat(0x5d);
    xid[0] = 2;
    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.exec("insert into t values (4)");
    const conn = db.cwal_conn.?;
    try conn.beginDeclared(1, 1);
    try conn.exec("insert into main.t values (5)");
    try conn.prepare(xid);
    // Page 1's bytes 18/19 are 3 on disk and 2 to SQLite: a checkpoint
    // writes the base's page 1 back to the file, still protected.
    _ = try db.checkpoint(.truncate);
    try expectProtectedFiles(&paths);
    // A disable needs the set alone, which the hold refuses.
    try std.testing.expectError(error.Busy, db.disableReplication());
    const resolver = db.cwal_conn.?;
    try std.testing.expect((try resolver.resolveOutcome(xid, true)).recorded);
    try std.testing.expectEqual(@as(u64, 0), resolver.stats.base_mismatches);
    try std.testing.expectEqual(@as(i64, 5), try queryCount(&db, "select count(*) from t"));
    try std.testing.expect(db.replicationEnabled());
}
