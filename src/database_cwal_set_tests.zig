//! Experimental CWAL sets (database/cwal_set.zig): the open path, enabling
//! and disabling the protocol, and every state a stopped transition leaves
//! (notes/cwal-integration-260.md §7). Real process kills are phase 7.

const std = @import("std");
const zova = @import("zova.zig");
const commit_protocol = @import("database/commit_protocol.zig");
const cwal_set = @import("database/cwal_set.zig");
const sqlite = @import("sqlite.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const testingDetailHas = @import("zova_test_support.zig").testingDetailHas;
const testingCreatePlain = @import("zova_test_support.zig").testingCreatePlain;
const testingIsWal = @import("zova_test_support.zig").testingIsWal;
const testingUseWal = @import("zova_test_support.zig").testingUseWal;

const Database = zova.Database;

const Paths = struct {
    main_buffer: [std.fs.max_path_bytes]u8 = undefined,
    store_buffer: [std.fs.max_path_bytes]u8 = undefined,
    main: [:0]const u8 = undefined,
    store: [:0]const u8 = undefined,

    fn init(self: *Paths, tmp: *std.testing.TmpDir) !void {
        self.main = try testingDbPath(&self.main_buffer, tmp.sub_path[0..], "main.zova");
        self.store = try testingDbPath(&self.store_buffer, tmp.sub_path[0..], "store.zova");
    }
};

/// A main file bound to a vector store, both in WAL mode, closed.
fn createWalSet(paths: *const Paths) !void {
    try zova.createVectorStore(paths.store);
    var db = try testingCreatePlain(paths.main);
    defer db.deinit();
    try db.bindVectorStore(paths.store);
    _ = try testingUseWal(&db);
    try db.exec("create table t(x)");
}

/// `createWalSet`, then CWAL enabled.
fn createCwalSet(paths: *const Paths) !void {
    try createWalSet(paths);
    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.setCommitProtocol(.cwal);
}

fn queryCount(db: *Database, sql: [:0]const u8) !i64 {
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    try std.testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

fn markerTables(db: *Database) !i64 {
    return try queryCount(db, "select count(*) from main.sqlite_schema where name = '_zova_cwal_marker'") +
        try queryCount(db, "select count(*) from vector_store.sqlite_schema where name = '_zova_cwal_marker'");
}

/// The set opens read-write as a plain set, with nothing of CWAL left once
/// that open has finished or undone a stopped transition.
fn expectPlainAndClean(paths: *const Paths) !void {
    var db = try Database.open(paths.main);
    defer db.deinit();
    try std.testing.expect(!try commit_protocol.rawFlagSet(paths.main));
    try std.testing.expectEqual(Database.CommitProtocol.plain_wal, db.commitProtocol());
    try std.testing.expect(!try commit_protocol.mainDeclaresProtocol(&db.sqlite_db));
    try std.testing.expectEqual(@as(i64, 0), try markerTables(&db));
    try std.testing.expect(!try commit_protocol.sqliteFlagSet(&db.sqlite_db));
}

/// The set opens read-write as a CWAL set, once that open has finished a
/// stopped enable.
fn expectCwal(paths: *const Paths) !void {
    var db = try Database.open(paths.main);
    defer db.deinit();
    try std.testing.expect(try commit_protocol.rawFlagSet(paths.main));
    try std.testing.expectEqual(Database.CommitProtocol.cwal, db.commitProtocol());
    try std.testing.expectEqual(@as(i64, 2), try markerTables(&db));
}

test "a set enables CWAL, opens writers and readers, and disables" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createWalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.setCommitProtocol(.cwal);
    try std.testing.expectEqual(Database.CommitProtocol.cwal, db.commitProtocol());
    try std.testing.expect(try commit_protocol.rawFlagSet(paths.main));
    try std.testing.expectEqual(@as(i64, 2), try markerTables(&db));
    try db.exec("insert into t values (1)");

    // Writers and readers share the set.
    {
        var second = try Database.open(paths.main);
        defer second.deinit();
        try second.exec("insert into t values (2)");
        try std.testing.expectEqual(@as(i64, 2), try queryCount(&db, "select count(*) from t"));
        try second.exec("delete from t where rowid = 2");
    }
    {
        var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
        defer reader.deinit();
        try std.testing.expectEqual(Database.CommitProtocol.cwal, reader.commitProtocol());
        try std.testing.expectEqual(@as(i64, 1), try queryCount(&reader, "select count(*) from t"));
        try std.testing.expectError(error.ReadOnly, reader.exec("insert into t values (2)"));
        try std.testing.expectError(error.ReadOnly, reader.setCommitProtocol(.plain_wal));
        // Disable needs the set to itself.
        try std.testing.expectError(error.Busy, db.setCommitProtocol(.plain_wal));
    }

    try db.setCommitProtocol(.plain_wal);
    try std.testing.expectEqual(Database.CommitProtocol.plain_wal, db.commitProtocol());
    try std.testing.expect(try testingIsWal(&db, "main"));
    try std.testing.expect(try testingIsWal(&db, "vector_store"));
    try std.testing.expectEqual(@as(i64, 1), try queryCount(&db, "select count(*) from t"));
    try std.testing.expectEqual(@as(i64, 0), try markerTables(&db));
    try std.testing.expect(!try commit_protocol.mainDeclaresProtocol(&db.sqlite_db));
    try std.testing.expect(!try commit_protocol.rawFlagSet(paths.main));
}

test "enable is refused while another handle has the set open" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createWalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    {
        var other = try Database.open(paths.main);
        defer other.deinit();
        try std.testing.expectError(error.Busy, db.setCommitProtocol(.cwal));
        try other.exec("insert into t values (1)");
    }
    try db.exec("begin");
    try std.testing.expectError(error.ObjectTransactionActive, db.setCommitProtocol(.cwal));
    try db.exec("rollback");
    try std.testing.expectEqual(Database.CommitProtocol.plain_wal, db.commitProtocol());
    try std.testing.expect(!try commit_protocol.mainDeclaresProtocol(&db.sqlite_db));
    try db.exec("insert into t values (2)");
    try db.setCommitProtocol(.cwal);
    try std.testing.expectEqual(@as(i64, 2), try queryCount(&db, "select count(*) from t"));
}

test "enable is refused for in-memory and read-only handles and with an open statement" {
    if (!cwal_set.available) return error.SkipZigTest;
    var memory = try Database.createWithOptions(":memory:", .{ .commit_protocol = .plain_wal });
    defer memory.deinit();
    try std.testing.expectError(error.Misuse, memory.setCommitProtocol(.cwal));
    try std.testing.expectEqual(Database.CommitProtocol.plain_wal, memory.commitProtocol());

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createWalSet(&paths);
    var db = try Database.open(paths.main);
    defer db.deinit();
    {
        var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
        defer reader.deinit();
        try std.testing.expectError(error.ReadOnly, reader.setCommitProtocol(.cwal));
    }
    {
        var stmt = try db.prepare("select x from t");
        defer stmt.deinit();
        try std.testing.expectError(error.Misuse, db.setCommitProtocol(.cwal));
    }
    try std.testing.expect(!try commit_protocol.mainDeclaresProtocol(&db.sqlite_db));
    try db.setCommitProtocol(.cwal);
}

test "a set enables CWAL from new files outside WAL mode, with nothing written" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    {
        var db = try testingCreatePlain(paths.main);
        defer db.deinit();
        try db.exec("pragma main.journal_mode=delete");
        try std.testing.expect(!try testingIsWal(&db, "main"));
        try db.setCommitProtocol(.cwal);
        try std.testing.expectEqual(Database.CommitProtocol.cwal, db.commitProtocol());
        try std.testing.expect(try testingIsWal(&db, "main"));
        try db.setCommitProtocol(.plain_wal);
    }
    try zova.createVectorStore(paths.store);
    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.bindVectorStore(paths.store);
    // A native store is in WAL mode from its creation (#292, #293).
    try std.testing.expect(try testingIsWal(&db, "vector_store"));
    try db.setCommitProtocol(.cwal);
    try std.testing.expectEqual(@as(i64, 2), try markerTables(&db));
    try std.testing.expect(try testingIsWal(&db, "vector_store"));
}

test "a flagged set without marker tables needs repair" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createWalSet(&paths);
    {
        var raw = try sqlite.Database.open(paths.main);
        defer raw.deinit();
        try raw.exec("pragma main.application_id = 1514362673; pragma wal_checkpoint(truncate)");
    }
    try std.testing.expectError(error.CommitSetNeedsRepair, Database.open(paths.main));
    try std.testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(paths.main, .{ .read_only = true }));
}

test "an enable stopped at each step leaves a state the next open completes or undoes" {
    if (!cwal_set.available) return error.SkipZigTest;
    inline for (.{ .enable_key, .enable_markers, .enable_checkpoints, .enable_flag_commit }) |step| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var paths: Paths = .{};
        try paths.init(&tmp);
        try createWalSet(&paths);
        {
            var db = try Database.open(paths.main);
            defer db.deinit();
            cwal_set.test_stop = step;
            try std.testing.expectError(error.Interrupt, db.setCommitProtocol(.cwal));
        }
        try std.testing.expect(!try commit_protocol.rawFlagSet(paths.main));
        if (step == .enable_flag_commit) {
            // Past the commit point: a reader cannot finish it, a writer does.
            try std.testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(paths.main, .{ .read_only = true }));
            try expectCwal(&paths);
        } else {
            try expectPlainAndClean(&paths);
            var db = try Database.open(paths.main);
            defer db.deinit();
            try db.setCommitProtocol(.cwal);
        }
    }
}

test "enabling syncs with F_FULLFSYNC on Apple platforms" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createWalSet(&paths);

    // Stopped after the marker commits: what the enabling connection has
    // set is still on it. Plain fsync on Darwin neither flushes the drive
    // cache nor orders writes, and the markers must reach the disk before
    // main's raw flag.
    var db = try Database.open(paths.main);
    defer db.deinit();
    const darwin: i64 = @intFromBool(@import("builtin").os.tag.isDarwin());
    try std.testing.expectEqual(@as(i64, 0), try queryCount(&db, "pragma fullfsync"));
    cwal_set.test_stop = .enable_markers;
    try std.testing.expectError(error.Interrupt, db.setCommitProtocol(.cwal));
    try std.testing.expectEqual(darwin, try queryCount(&db, "pragma fullfsync"));
    try std.testing.expectEqual(darwin, try queryCount(&db, "pragma checkpoint_fullfsync"));
}

test "a disable stopped at each step leaves a state the next open completes or keeps" {
    if (!cwal_set.available) return error.SkipZigTest;
    inline for (.{ .disable_checkpoints, .disable_flag_commit, .disable_flag_checkpoint, .disable_markers }) |step| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var paths: Paths = .{};
        try paths.init(&tmp);
        try createCwalSet(&paths);
        {
            var db = try Database.open(paths.main);
            defer db.deinit();
            try db.exec("insert into t values (1)");
            cwal_set.test_stop = step;
            try std.testing.expectError(error.Interrupt, db.setCommitProtocol(.plain_wal));
        }
        switch (step) {
            .disable_checkpoints => try expectCwal(&paths),
            .disable_flag_commit => {
                // Before the commit point on disk: a reader opens the CWAL
                // set, the next writer alone finishes the disable.
                try std.testing.expect(try commit_protocol.rawFlagSet(paths.main));
                {
                    var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
                    defer reader.deinit();
                    try std.testing.expectEqual(Database.CommitProtocol.cwal, reader.commitProtocol());
                }
                try expectPlainAndClean(&paths);
            },
            else => try expectPlainAndClean(&paths),
        }
        var db = try Database.open(paths.main);
        defer db.deinit();
        try std.testing.expectEqual(@as(i64, 1), try queryCount(&db, "select count(*) from t"));
    }
}

/// Row 0 of a member's marker table: the last cross-file transaction that
/// wrote it, and that transaction's member set.
fn marker(db: *Database, comptime schema: []const u8) ![2]i64 {
    var stmt = try db.sqlite_db.prepare("select txn, mask from " ++ schema ++ "._zova_cwal_marker where k = 0");
    defer stmt.deinit();
    try std.testing.expect(try stmt.step() == .row);
    return .{ stmt.columnInt64(0), stmt.columnInt64(1) };
}

/// Both members carry the same new marker, for main and the vector store.
fn expectNewMarker(db: *Database, previous: i64) !i64 {
    const main_marker = try marker(db, "main");
    try std.testing.expectEqual(main_marker, try marker(db, "vector_store"));
    try std.testing.expectEqual(@as(i64, 0b11), main_marker[1]);
    try std.testing.expect(main_marker[0] > previous);
    return main_marker[0];
}

test "Zova's commit points write markers in every member a transaction writes" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        // A store write, epoch included, commits the store alone (#310), so
        // it writes no marker.
        const before = try marker(&db, "main");
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        try std.testing.expectEqual(before, try marker(&db, "main"));
        try std.testing.expectEqual(before, try marker(&db, "vector_store"));
        var txn = before[0];

        // A caller transaction, committed.
        try db.begin();
        try db.exec("insert into t values (1)");
        try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
        try db.commit();
        txn = try expectNewMarker(&db, txn);

        // An outermost savepoint, released.
        try db.savepoint("outer");
        try db.exec("insert into t values (2)");
        try db.putVector("v", "b", .{ .f32 = &.{ 3, 4 } });
        try db.releaseSavepoint("outer");
        txn = try expectNewMarker(&db, txn);

        // A single-file write needs no markers.
        try db.exec("insert into t values (3)");
        try std.testing.expectEqual(txn, (try marker(&db, "main"))[0]);
    }
    var db = try Database.open(paths.main);
    defer db.deinit();
    try std.testing.expectEqual(@as(i64, 3), try queryCount(&db, "select count(*) from t"));
    try std.testing.expect(try db.hasVector("v", "a"));
    try std.testing.expect(try db.hasVector("v", "b"));
}

test "only the commit that ends a transaction writes markers, not a release inside it (#303)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    const first = (try marker(&db, "main"))[0];

    // A caller transaction: its savepoints and Zova's own (each putVector
    // inside it is one) commit nothing when released.
    try db.begin();
    try db.exec("insert into t values (1)");
    try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    try db.savepoint("inner");
    try db.exec("insert into t values (2)");
    try db.releaseSavepoint("inner");
    try db.putVector("v", "b", .{ .f32 = &.{ 3, 4 } });
    try std.testing.expectEqual(first, (try marker(&db, "main"))[0]);
    try db.commit();
    // One marker number for the whole transaction.
    try std.testing.expectEqual(first + 1, try expectNewMarker(&db, first));

    // A transaction an outermost savepoint started commits at its release
    // only, also with a nested savepoint of the same name (names ignore
    // case) and one rolled back to.
    try db.savepoint("outer");
    try db.exec("insert into t values (3)");
    try db.putVector("v", "c", .{ .f32 = &.{ 5, 6 } });
    try db.savepoint("Outer");
    try db.exec("insert into t values (4)");
    try db.releaseSavepoint("OUTER");
    try std.testing.expect(sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) == 0);
    try db.savepoint("x");
    try db.exec("insert into t values (5)");
    try db.rollbackToSavepoint("x");
    try std.testing.expectEqual(first + 1, (try marker(&db, "main"))[0]);
    try db.releaseSavepoint("outer");
    try std.testing.expect(sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0);
    try std.testing.expectEqual(first + 2, try expectNewMarker(&db, first + 1));
    try std.testing.expectEqual(@as(i64, 4), try queryCount(&db, "select count(*) from t"));
    try std.testing.expect(try db.hasVector("v", "c"));
}

test "#659: a commit's markers don't count as the application's changes" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.exec("create table vector_store.notes(a)");
    for (0..4) |end| {
        const first = (try marker(&db, "main"))[0];
        const total = try queryCount(&db, "select total_changes()");
        if (end < 2) try db.begin() else try db.savepoint("s");
        try db.exec("insert into t values (1)");
        try db.exec("insert into vector_store.notes(rowid, a) select max(ifnull(rowid, 0)) + 1, 1 from vector_store.notes");
        try db.exec("insert into vector_store.notes values (2), (3)");
        const rowid = try queryCount(&db, "select last_insert_rowid()");
        // With an update that finds no row, `changes()` is 0.
        const last: i64 = if (end % 2 == 0) 2 else 0;
        if (last == 0) try db.exec("update t set rowid = rowid where rowid < 0");
        if (end < 2) try db.commit() else try db.exec("release s");
        _ = try expectNewMarker(&db, first);
        try std.testing.expectEqual(last, try queryCount(&db, "select changes()"));
        try std.testing.expectEqual(total + 4, try queryCount(&db, "select total_changes()"));
        try std.testing.expectEqual(rowid, try queryCount(&db, "select last_insert_rowid()"));
    }
}

test "#659: a cross-file write committed by SQL text is saved" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    try db.exec("begin");
    try db.exec("insert into t values (1)");
    try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    const first = (try marker(&db, "main"))[0];
    try db.exec("commit");
    try std.testing.expectEqual(first + 1, try expectNewMarker(&db, first));
    try std.testing.expect(sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0);
    var other = try Database.open(paths.main);
    defer other.deinit();
    try std.testing.expectEqual(@as(i64, 1), try queryCount(&other, "select count(*) from t"));
    try std.testing.expect(try other.hasVector("v", "a"));

    // One file needs no markers.
    try db.exec("begin; insert into t values (2); commit");
    try std.testing.expectEqual(@as(i64, 2), try queryCount(&db, "select count(*) from t"));
    try std.testing.expectEqual(first + 1, (try marker(&db, "main"))[0]);
}

test "a reader's transaction sees every member at one commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
    defer reader.deinit();
    try std.testing.expectError(error.ReadOnly, reader.beginImmediate());

    try reader.begin();
    try db.begin();
    try db.exec("insert into t values (1)");
    try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    try db.commit();
    // The reader's transaction started before that commit, on both members.
    try std.testing.expect(!try reader.hasVector("v", "a"));
    try std.testing.expectEqual(@as(i64, 0), try queryCount(&reader, "select count(*) from t"));
    try reader.commit();
    try std.testing.expect(try reader.hasVector("v", "a"));
    try std.testing.expectEqual(@as(i64, 1), try queryCount(&reader, "select count(*) from t"));
}

var inner_calls: usize = 0;

/// Denies inserts into `t`, counting every call.
fn denyInsertsIntoT(_: ?*anyopaque, action: c_int, first: [*c]const u8, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8) callconv(.c) c_int {
    inner_calls += 1;
    if (action == sqlite.c.SQLITE_INSERT and first != null and std.mem.eql(u8, std.mem.span(first), "t")) return sqlite.c.SQLITE_DENY;
    return sqlite.c.SQLITE_OK;
}

test "an authorizer set on a CWAL handle runs after CWAL's checks, which stay" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    const marker_write = "update main._zova_cwal_marker set txn = 0 where k = 0";
    try std.testing.expectError(error.SqliteError, db.exec(marker_write));

    // A statement prepared before the authorizer changes is authorized
    // again when it next runs.
    var insert = try db.sqlite_db.prepare("insert into t values (1)");
    defer insert.deinit();
    inner_calls = 0;
    // Through a fresh wrapper, as extension code builds one.
    var wrapper: sqlite.Database = .{ .handle = db.sqlite_db.handle };
    try wrapper.setAuthorizer(denyInsertsIntoT, null);
    try std.testing.expectError(error.SqliteError, insert.step());
    try std.testing.expect(inner_calls > 0);
    try std.testing.expectError(error.SqliteError, db.exec(marker_write));
    try std.testing.expectEqual(@as(i64, 0), try queryCount(&db, "select count(*) from t"));

    try wrapper.setAuthorizer(null, null);
    insert.reset() catch {};
    try std.testing.expect(try insert.step() == .done);
    try std.testing.expectError(error.SqliteError, db.exec(marker_write));
    try std.testing.expectError(error.SqliteError, db.exec("pragma journal_mode = delete"));
    try std.testing.expectEqual(@as(i64, 1), try queryCount(&db, "select count(*) from t"));
}

/// One cross-file transaction on the writer: row `i` in `t` and vector `i`.
fn crossCommit(db: *Database, i: u32) !void {
    var sql_buffer: [64]u8 = undefined;
    var id_buffer: [16]u8 = undefined;
    try db.begin();
    errdefer db.rollback() catch {};
    try db.exec(try std.fmt.bufPrintSentinel(&sql_buffer, "insert into t values ({d})", .{i}, 0));
    try db.putVector("v", try std.fmt.bufPrint(&id_buffer, "{d}", .{i}), .{ .f32 = &.{ 1, 2 } });
    try db.commit();
}

/// Whether row `i` of `t` and vector `i` are both present or both absent.
fn expectWhole(db: *Database, i: u32) !bool {
    var sql_buffer: [64]u8 = undefined;
    var id_buffer: [16]u8 = undefined;
    const row = try queryCount(db, try std.fmt.bufPrintSentinel(&sql_buffer, "select count(*) from t where x = {d}", .{i}, 0)) == 1;
    const vector = try db.hasVector("v", try std.fmt.bufPrint(&id_buffer, "{d}", .{i}));
    try std.testing.expectEqual(row, vector);
    return row;
}

test "a reader savepoint reads every member at one commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
    defer reader.deinit();

    try reader.savepoint("r");
    // Reading main first: SQLite would start the store's read only later.
    try std.testing.expectEqual(@as(i64, 0), try queryCount(&reader, "select count(*) from t"));
    try crossCommit(&db, 1);
    try std.testing.expect(!try expectWhole(&reader, 1));
    try reader.releaseSavepoint("r");
    try std.testing.expect(try expectWhole(&reader, 1));
}

var peek_writer: ?*Database = null;
var peek_reader: ?*Database = null;

/// SQL function for the test below: commit a cross-file transaction on the
/// writer, then report whether the reader sees its vector. The statement
/// that calls it has already started its read of main.
fn commitThenPeek(context: ?*sqlite.c.sqlite3_context, _: c_int, _: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
    crossCommit(peek_writer.?, 1) catch return sqlite.c.sqlite3_result_error(context, "commit failed", -1);
    const seen = peek_reader.?.hasVector("v", "1") catch return sqlite.c.sqlite3_result_error(context, "peek failed", -1);
    sqlite.c.sqlite3_result_int(context, @intFromBool(seen));
}

test "an autocommit select on a reader reads every member at one commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
    defer reader.deinit();
    peek_writer = &db;
    peek_reader = &reader;
    defer peek_writer = null;
    defer peek_reader = null;
    try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_function_v2(reader.sqlite_db.handle, "cwal_test_commit_then_peek", 0, sqlite.c.SQLITE_UTF8, null, commitThenPeek, null, null, null));

    var stmt = try reader.sqlite_db.prepare("select (select count(*) from main.t), cwal_test_commit_then_peek()");
    defer stmt.deinit();
    try std.testing.expect(try stmt.step() == .row);
    try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(0));
    try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(1));
    try std.testing.expect(try stmt.step() == .done);
    try std.testing.expect(sqlite.c.sqlite3_get_autocommit(reader.sqlite_db.handle) != 0);
    try std.testing.expect(try expectWhole(&reader, 1));
}

test "a Zova write while a query on the same writer is active returns Misuse" {
    // 2.0 behavior change: an autocommit query on a CWAL writer holds a read
    // of every member until it ends, and a write call's savepoint cannot
    // start inside that read. Plain WAL and the 1.x engine allowed it.
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    {
        var stmt = try db.prepare("select count(*) from t");
        defer stmt.deinit();
        try std.testing.expect(try stmt.step() == .row);
        try std.testing.expectError(error.Misuse, db.kvPut("ns", "key", "value"));
        try std.testing.expectError(error.Misuse, db.savepoint("s"));
        try std.testing.expect(try stmt.step() == .done);
    }
    // The refused write left nothing behind, and the handle writes once the
    // query has ended.
    try std.testing.expect(sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0);
    var missing = try db.kvGet(std.testing.allocator, "ns", "key");
    defer missing.deinit(std.testing.allocator);
    try std.testing.expect(!missing.found);
    try db.kvPut("ns", "key", "value");
    var got = try db.kvGet(std.testing.allocator, "ns", "key");
    defer got.deinit(std.testing.allocator);
    try std.testing.expect(got.found);
}

const BackupCommits = struct {
    writer: *Database,
    next: u32 = 0,

    fn report(context: ?*anyopaque, progress: @import("database/types.zig").Progress) zova.Error!void {
        const self: *BackupCommits = @ptrCast(@alignCast(context.?));
        if (progress.phase != .copy) return;
        crossCommit(self.writer, self.next) catch return error.SqliteError;
        self.next += 1;
    }
};

test "a backup taken during cross-file commits holds each commit whole" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);
    var backup_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const backup_path = try testingDbPath(&backup_buffer, tmp.sub_path[0..], "backup.zova");

    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    var commits: BackupCommits = .{ .writer = &db };
    try crossCommit(&db, commits.next);
    commits.next += 1;
    {
        var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
        defer reader.deinit();
        try reader.backupTo(backup_path, .{ .progress = .{ .context = &commits, .report = BackupCommits.report } });
    }
    // Commits ran while the copy was in progress.
    try std.testing.expect(commits.next > 2);

    var copy = try Database.open(backup_path);
    defer copy.deinit();
    var present: u32 = 0;
    for (0..commits.next) |i| present += @intFromBool(try expectWhole(&copy, @intCast(i)));
    try std.testing.expect(present >= 1);
}

test "raw SQL VACUUM on a CWAL handle fails and leaves the set valid" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);
    var into_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const into_path = try testingDbPath(&into_buffer, tmp.sub_path[0..], "into.zova");
    var into_sql_buffer: [std.fs.max_path_bytes + 32]u8 = undefined;
    const into_sql = try std.fmt.bufPrintSentinel(&into_sql_buffer, "vacuum into '{s}'", .{into_path}, 0);

    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        try crossCommit(&db, 1);
        try std.testing.expectError(error.SqliteError, db.exec("vacuum"));
        try std.testing.expectError(error.SqliteError, db.exec("vacuum vector_store"));
        try std.testing.expectError(error.SqliteError, db.exec(into_sql));
        try std.testing.expect(sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0);
        var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
        defer reader.deinit();
        try std.testing.expectError(error.SqliteError, reader.exec("vacuum"));
        try std.testing.expectError(error.SqliteError, reader.exec(into_sql));
    }
    try std.testing.expect(std.c.access(into_path.ptr, 0) != 0);
    try expectCwal(&paths);
    var db = try Database.open(paths.main);
    defer db.deinit();
    try std.testing.expect(try expectWhole(&db, 1));
    for ([_][:0]const u8{ "pragma main.integrity_check", "pragma vector_store.integrity_check" }) |sql| {
        var check = try db.sqlite_db.prepare(sql);
        defer check.deinit();
        try std.testing.expect(try check.step() == .row);
        try std.testing.expectEqualStrings("ok", check.columnText(0));
    }
    try crossCommit(&db, 2);
}

test "COMMIT in SQL text saves both files; one statement that writes two is refused, through exec and through a statement" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    var other = try Database.open(paths.main);
    defer other.deinit();
    const run = struct {
        fn run(on: *Database, sql: [:0]const u8, prepared: bool) !void {
            if (!prepared) return on.exec(sql);
            var stmt = try on.sqlite_db.prepare(sql);
            defer stmt.deinit();
            try std.testing.expectEqual(.done, try stmt.step());
        }
    }.run;
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    for ([_]bool{ false, true }, [_][:0]const u8{ "1", "2" }, 1..) |prepared, id, i| {
        try db.exec("begin");
        try db.exec(if (prepared) "insert into t values (2)" else "insert into t values (1)");
        try db.putVector("v", id, .{ .f32 = &.{ 1, 2 } });
        try run(&db, "commit", prepared);
        try std.testing.expect(sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0);
        try std.testing.expect(try expectWhole(&other, @intCast(i)));
    }

    // Outside a transaction, nothing can write the markers before this commit.
    try db.exec("create table vector_store.copies(x); create temp trigger copy after insert on t begin insert into copies values (new.x); end");
    for ([_]bool{ false, true }) |prepared| {
        try std.testing.expectError(error.Misuse, run(&db, "insert into t values (3)", prepared));
        try std.testing.expect(sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0);
        for ([_]*Database{ &db, &other }) |handle| {
            try std.testing.expectEqual(0, try queryCount(handle, "select (select count(*) from t where x = 3) + (select count(*) from vector_store.copies)"));
        }
    }
    // The same write in a transaction is saved.
    try db.exec("begin; insert into t values (3); commit");
    try std.testing.expectEqual(2, try queryCount(&other, "select (select count(*) from t where x = 3) + (select count(*) from vector_store.copies)"));
}

fn expectIntegrity(db: *Database) !void {
    for ([_][:0]const u8{ "pragma main.integrity_check", "pragma vector_store.integrity_check" }) |sql| {
        var check = try db.sqlite_db.prepare(sql);
        defer check.deinit();
        try std.testing.expect(try check.step() == .row);
        try std.testing.expectEqualStrings("ok", check.columnText(0));
    }
}

test "checkpoint copies frames on the writer and reports busy on a reader" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    try crossCommit(&db, 1);
    var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
    defer reader.deinit();

    for ([_]zova.CheckpointMode{ .passive, .truncate }) |mode| {
        const refused = try reader.checkpoint(mode);
        try std.testing.expectEqual(@as(usize, 2), refused.count);
        for (refused.members()) |member| {
            try std.testing.expect(member.busy);
            try std.testing.expectEqual(@as(u64, 0), member.checkpointed_frames);
        }
    }
    const done = try db.checkpoint(.passive);
    try std.testing.expectEqual(@as(usize, 2), done.count);
    for (done.members()) |member| {
        try std.testing.expect(!member.busy);
        try std.testing.expect(member.wal_frames > 0);
        try std.testing.expectEqual(member.wal_frames, member.checkpointed_frames);
    }
    try std.testing.expect(try expectWhole(&reader, 1));
}

test "autocommit writes on a CWAL writer keep main's WAL near SQLite's autocheckpoint size" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    // Each commit writes a few frames: without automatic checkpoints the
    // WAL would pass 4000 frames. A restart reuses the file from its start,
    // so its size is the largest the WAL grew.
    for (0..1500) |_| try db.exec("insert into t values (randomblob(3000))");
    var wal_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const wal_path = try std.fmt.bufPrint(&wal_buffer, "{s}-wal", .{paths.main});
    const wal = try std.Io.Dir.cwd().statFile(std.testing.io, wal_path, .{});
    try std.testing.expect(wal.size < 1500 * (24 + 4096));
}

test "Zova calls and caller transactions on a CWAL writer run the automatic checkpoint" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    const conn = db.cwal_conn.?;
    const value: [3000]u8 = @splat(7);
    var key_buffer: [32]u8 = undefined;
    var n: usize = 0;
    // Each commit writes at least one frame to main, so 1200 commits pass
    // the 1000-frame autocheckpoint size whatever the WAL held before.
    // A Zova call (declared on its footprint), a caller's `begin`
    // (optimistic) and `beginImmediate` (declared exclusive) each run it.
    for (0..3) |strategy| {
        const checkpoints = conn.stats.auto_checkpoints;
        for (0..1200) |_| {
            n += 1;
            const key = try std.fmt.bufPrint(&key_buffer, "k{d}", .{n});
            switch (strategy) {
                0 => try db.kvPut("ns", key, &value),
                1 => {
                    try db.begin();
                    try db.kvPut("ns", key, &value);
                    try db.commit();
                },
                else => {
                    try db.beginImmediate();
                    try db.kvPut("ns", key, &value);
                    try db.commit();
                },
            }
        }
        try std.testing.expect(conn.stats.auto_checkpoints > checkpoints);
    }
    var wal_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const wal_path = try std.fmt.bufPrint(&wal_buffer, "{s}-wal", .{paths.main});
    const wal = try std.Io.Dir.cwd().statFile(std.testing.io, wal_path, .{});
    try std.testing.expect(wal.size < 1500 * (24 + 4096));
}

test "a CWAL writer checkpoints per autocheckpoint size of new frames while other transactions overlap its commits" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    var others: [2]Database = .{ try Database.open(paths.main), try Database.open(paths.main) };
    defer for (&others) |*other| other.deinit();
    const value: [3000]u8 = @splat(7);
    var key_buffer: [32]u8 = undefined;
    // Two other handles' transactions overlap in turn, so each begin finds
    // a read mark older than the last commit: no checkpoint can copy the
    // whole WAL, no writer can restart it, and its frame count only grows
    // (SQLite's checkpoint starvation, as under several optimistic writers).
    // A checkpoint is due per 1000 frames not yet copied, not at every
    // begin once the WAL holds 1000 frames.
    try others[1].begin();
    for (0..1500) |n| {
        const other = &others[n % 2];
        try other.begin();
        const got = try other.kvGet(std.testing.allocator, "ns", "k0");
        got.deinit(std.testing.allocator);
        const key = try std.fmt.bufPrint(&key_buffer, "k{d}", .{n});
        try db.kvPut("ns", key, &value);
        try others[(n + 1) % 2].rollback();
    }
    try others[1499 % 2].rollback();
    var checkpoints = db.cwal_conn.?.stats.auto_checkpoints;
    for (&others) |*other| checkpoints += other.cwal_conn.?.stats.auto_checkpoints;
    try std.testing.expect(checkpoints > 0);
    try std.testing.expect(checkpoints < 50);
}

test "reclaimSpace releases free pages on the writer and is read-only on a reader" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    try crossCommit(&db, 1);
    try db.exec("create table big(b)");
    try db.exec("insert into big values (zeroblob(400000))");
    try db.exec("drop table big");
    var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
    defer reader.deinit();

    try std.testing.expectError(error.ReadOnly, reader.reclaimSpace(.{}));
    const result = try db.reclaimSpace(.{});
    try std.testing.expectEqual(@as(usize, 2), result.count);
    try std.testing.expect(result.members()[0].pages_released > 0);
    for (result.members()) |member| try std.testing.expectEqual(@as(u64, 0), member.free_pages_left);
    try std.testing.expect(try expectWhole(&reader, 1));
    try crossCommit(&db, 2);
}

test "a CWAL set accepts .cwal again and keeps every member in WAL mode" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
    defer reader.deinit();

    try db.setCommitProtocol(.cwal);
    try reader.setCommitProtocol(.cwal);
    try std.testing.expectError(error.ReadOnly, reader.setCommitProtocol(.plain_wal));
    try std.testing.expectEqual(Database.CommitProtocol.cwal, db.commitProtocol());
    try std.testing.expect(try testingIsWal(&db, "main"));
    try std.testing.expect(try testingIsWal(&db, "vector_store"));
    try crossCommit(&db, 1);
    try std.testing.expect(try expectWhole(&reader, 1));
}

test "vacuum on the writer rebuilds main as one single-file commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        for (1..4) |i| try crossCommit(&db, @intCast(i));
        try db.exec("create table big(b)");
        try db.exec("insert into big values (zeroblob(400000))");
        try db.exec("drop table big");
        var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
        defer reader.deinit();
        try std.testing.expect(try queryCount(&db, "pragma main.freelist_count") > 0);

        try std.testing.expectError(error.ReadOnly, reader.vacuum());
        // Inside a transaction VACUUM is refused; the next commit still goes
        // through the commit hook.
        try db.begin();
        try std.testing.expectError(error.ObjectTransactionActive, db.vacuum());
        try db.rollback();
        try crossCommit(&db, 4);

        const conn = db.cwal_conn.?;
        const commits = conn.stats.commits;
        try db.vacuum();
        try std.testing.expectEqual(commits + 1, conn.stats.commits);
        try std.testing.expect(!conn.in_commit and !conn.windowOpen());
        try std.testing.expectEqual(@as(i64, 0), try queryCount(&db, "pragma main.freelist_count"));
        for (1..5) |i| try std.testing.expect(try expectWhole(&reader, @intCast(i)));
        // VACUUM may move the marker table: later cross-file commits and
        // recovery read its root page again.
        try crossCommit(&db, 5);
        try std.testing.expect(try expectWhole(&reader, 5));
    }
    try expectCwal(&paths);
    var db = try Database.open(paths.main);
    defer db.deinit();
    for (1..6) |i| try std.testing.expect(try expectWhole(&db, @intCast(i)));
    try expectIntegrity(&db);
}

/// `path`, which no Zova handle has opened yet, is a CWAL set of its own
/// (#687): the flag in main's header, a marker table without a commit in
/// every member, WAL mode with no WAL left, and no coordination file.
/// `stores` are the copied store files, as `<kind>s.<name>`. Opens it at the
/// end, read-only first.
fn expectFreshCwalCopy(path: [:0]const u8, stores: []const []const u8) !void {
    try std.testing.expect(try commit_protocol.rawFlagSet(path));
    const dir_path = std.fs.path.dirname(path).?;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    for (0..stores.len + 1) |index| {
        const file = if (index == 0) path else try std.fmt.bufPrintSentinel(&buffer, "{s}.{s}.zova", .{ path[0 .. path.len - ".zova".len], stores[index - 1] }, 0);
        var dir = try std.Io.Dir.cwd().openDir(std.testing.io, dir_path, .{ .iterate = true });
        defer dir.close(std.testing.io);
        var it = dir.iterate();
        while (try it.next(std.testing.io)) |entry| {
            const name = std.fs.path.basename(file);
            if (std.mem.startsWith(u8, entry.name, name)) try std.testing.expectEqualStrings(name, entry.name);
        }
        var db = try sqlite.Database.openWithFlags(file, .read_only);
        defer db.deinit();
        if (index == 0) try commit_protocol.validateMember(&db, "main");
        var stmt = try db.prepare("select (select journal_mode from pragma_journal_mode), (select count(*) from _zova_cwal_marker where txn <> 0 or mask <> 0), (select count(*) from _zova_cwal_marker), (select count(*) from _zova_cwal_outcome)");
        defer stmt.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
        try std.testing.expectEqualStrings("wal", stmt.columnText(0));
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(1));
        try std.testing.expectEqual(@as(i64, if (index == 0) 2 else 1), stmt.columnInt64(2));
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(3));
    }
    try expectOpensReadOnlyFirst(path);
}

test "every way to copy or convert a file writes a CWAL set (#687)" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Source = enum { cwal, plain, memory };
    for (std.enums.values(Source)) |source| {
        errdefer std.debug.print("source: {t}\n", .{source});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [6][std.fs.max_path_bytes]u8 = undefined;
        const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
        const backup_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "backup.zova");
        const compact_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "compact.zova");
        const restored_path = try testingDbPath(&buffers[3], tmp.sub_path[0..], "restored.zova");
        const unverified_path = try testingDbPath(&buffers[4], tmp.sub_path[0..], "unverified.zova");
        {
            var db = switch (source) {
                .cwal => try Database.create(main_path),
                .plain => try testingCreatePlain(main_path),
                .memory => try Database.createMemory(),
            };
            defer db.deinit();
            try db.exec("create table t(x); insert into t values (1)");
            // An application's own value gives way to the protocol's.
            if (source != .cwal) try db.exec("pragma application_id = 42");
            try db.backupTo(backup_path, .{});
            try db.backupTo(unverified_path, .{ .verify = false });
            // `VACUUM INTO` copies an in-memory database too.
            try db.compactTo(compact_path, .{});
        }
        try zova.restoreBackup(backup_path, restored_path, .{});
        for ([_][:0]const u8{ backup_path, unverified_path, compact_path }) |path| {
            errdefer std.debug.print("copy: {s}\n", .{path});
            // `restoreBackup` opened the backup, which a reader does not
            // change apart from its coordination files.
            if (path.ptr != backup_path.ptr) try expectFreshCwalCopy(path, &.{});
        }
        try expectFreshCwalCopy(restored_path, &.{});
        for ([_][:0]const u8{ backup_path, unverified_path, compact_path, restored_path }) |path| {
            errdefer std.debug.print("copy: {s}\n", .{path});
            var copy = try Database.open(path);
            defer copy.deinit();
            try std.testing.expectEqual(Database.CommitProtocol.cwal, copy.commitProtocol());
            try copy.exec("insert into t values (2)");
            try std.testing.expectEqual(@as(i64, 2), try queryCount(&copy, "select count(*) from t"));
        }
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const sqlite_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "app.db");
    const converted_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "converted.zova");
    {
        var raw = try sqlite.Database.open(sqlite_path);
        defer raw.deinit();
        try raw.exec("create table t(x); insert into t values (1); pragma application_id = 42");
    }
    try zova.convertSqliteToZova(sqlite_path, converted_path);
    try expectFreshCwalCopy(converted_path, &.{});
    var converted = try Database.open(converted_path);
    defer converted.deinit();
    try std.testing.expectEqual(Database.CommitProtocol.cwal, converted.commitProtocol());
    try std.testing.expectEqual(@as(i64, 1), try queryCount(&converted, "select count(*) from t"));
}

test "a copy keeps no marker of a set whose switch to plain WAL stopped (#687)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        try crossCommit(&db, 1);
        cwal_set.test_stop = .disable_flag_checkpoint;
        try std.testing.expectError(error.Interrupt, db.setCommitProtocol(.plain_wal));
    }
    // A reader finishes nothing, so its set still holds the markers.
    var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
    defer reader.deinit();
    try std.testing.expect(try queryCount(&reader, "select sum(txn) from main._zova_cwal_marker") != 0);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const out = try testingDbPath(&buffer, tmp.sub_path[0..], "copy.zova");
    try reader.backupTo(out, .{ .store_files = true });
    try expectFreshCwalCopy(out, &.{"vectors.default"});
    var copy = try Database.open(out);
    defer copy.deinit();
    try std.testing.expect(try expectWhole(&copy, 1));
}

test "a copy moved before its first open needs its stores relocated only when it has store files (#687)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);
    var buffers: [5][std.fs.max_path_bytes]u8 = undefined;
    const one = try testingDbPath(&buffers[0], tmp.sub_path[0..], "one.zova");
    const files = try testingDbPath(&buffers[1], tmp.sub_path[0..], "files.zova");
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        try crossCommit(&db, 1);
        try db.backupTo(one, .{});
        try db.backupTo(files, .{ .store_files = true });
    }
    try tmp.dir.createDir(std.testing.io, "moved", .default_dir);
    for ([_][]const u8{ "one.zova", "files.zova", "files.vectors.default.zova" }) |name| {
        var buffer: [64]u8 = undefined;
        try tmp.dir.rename(name, tmp.dir, try std.fmt.bufPrint(&buffer, "moved/{s}", .{name}), std.testing.io);
    }
    const moved_one = try testingDbPath(&buffers[2], tmp.sub_path[0..], "moved/one.zova");
    const moved_files = try testingDbPath(&buffers[3], tmp.sub_path[0..], "moved/files.zova");
    const moved_store = try testingDbPath(&buffers[4], tmp.sub_path[0..], "moved/files.vectors.default.zova");
    {
        var copy = try Database.open(moved_one);
        defer copy.deinit();
        try std.testing.expect(try expectWhole(&copy, 1));
    }
    if (Database.open(moved_files)) |opened| {
        var db = opened;
        db.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
    const relocated = try Database.relocateStores(moved_files, &.{.{ .kind = .vector, .name = "default", .path = moved_store }}, .{});
    // The set was never open, so no close recorded which file is the newest.
    try std.testing.expectEqual(@as(u32, 1), relocated.unproven);
    var copy = try Database.open(moved_files);
    defer copy.deinit();
    try std.testing.expect(try expectWhole(&copy, 1));
    try crossCommit(&copy, 2);
}

test "a copy with the most stores a set can have is a CWAL set of 31 files (#687)" {
    if (!cwal_set.available) return error.SkipZigTest;
    const count = 30;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [4][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
    const backup_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "backup.zova");
    const compact_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "compact.zova");
    const kinds = [_]zova.StoreKind{ .object, .vector, .graph };
    var name_buffers: [count][16]u8 = undefined;
    var names: [count][]const u8 = undefined;
    {
        var db = try Database.create(main_path);
        defer db.deinit();
        for (&names, 0..) |*name, i| {
            const kind = kinds[i % kinds.len];
            name.* = try std.fmt.bufPrint(&name_buffers[i], "{t}s.n{d}", .{ kind, i });
            const store = try testingDbPath(&buffers[3], tmp.sub_path[0..], name.*);
            var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const store_path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}.zova", .{store}, 0);
            switch (kind) {
                .object => try zova.createObjectStore(store_path),
                .vector => try zova.createVectorStore(store_path),
                .graph => try zova.createGraphStore(store_path),
            }
            try db.bindNamedStore(kind, name.*[std.mem.indexOfScalar(u8, name.*, '.').? + 1 ..], store_path);
        }
        try db.backupTo(backup_path, .{ .store_files = true });
        try db.compactTo(compact_path, .{ .store_files = true });
    }
    for ([_][:0]const u8{ backup_path, compact_path }) |path| {
        try expectFreshCwalCopy(path, &names);
        var copy = try Database.open(path);
        defer copy.deinit();
        try std.testing.expectEqual(Database.CommitProtocol.cwal, copy.commitProtocol());
        try std.testing.expectEqual(@as(i64, count), try queryCount(&copy, "select count(*) from _zova_bound_stores"));
    }
}

test "a copy takes nothing over from the coordination files a deleted database left at its name (#687)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
    const out = try testingDbPath(&buffers[1], tmp.sub_path[0..], "copy.zova");
    const out_store = try testingDbPath(&buffers[2], tmp.sub_path[0..], "copy.vectors.default.zova");
    const Deleted = enum { closed, died, replicating };
    for (std.enums.values(Deleted)) |deleted| {
        errdefer std.debug.print("deleted database: {t}\n", .{deleted});
        // An older database at the copy's names, with commits of its own.
        {
            var old = try Database.create(out);
            var open = true;
            defer if (open) old.deinit();
            try zova.createVectorStore(out_store);
            try old.bindNamedStore(.vector, "default", out_store);
            try old.createVectorCollection("old", .{ .dimensions = 2, .metric = .l2 });
            try old.exec("create table old(x)");
            for (0..5) |i| {
                try old.begin();
                try old.exec("insert into old values (1)");
                var id: [8]u8 = undefined;
                try old.putVector("old", try std.fmt.bufPrint(&id, "{d}", .{i}), .{ .f32 = &.{ 1, 2 } });
                try old.commit();
            }
            if (deleted == .replicating) try old.enableReplication(.{});
            old.deinit();
            open = false;
        }
        if (deleted == .died) {
            // What a dead process leaves: the clean-close flag clear, here
            // with a page update it did not finish (`seq` odd).
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            var snap = try std.Io.Dir.cwd().openFile(std.testing.io, try std.fmt.bufPrint(&buffer, "{s}-cwal-snap", .{out}), .{ .mode = .read_write });
            defer snap.close(std.testing.io);
            try snap.writePositionalAll(std.testing.io, &@as([4]u8, @splat(0)), 48);
            try snap.writePositionalAll(std.testing.io, &.{1}, 0);
        }
        for ([_][:0]const u8{ out, out_store }) |path| try std.Io.Dir.cwd().deleteFile(std.testing.io, path);
        for ([_][:0]const u8{ out, out_store }) |path| for ([_][]const u8{ "-wal", "-shm" }) |suffix| {
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            std.Io.Dir.cwd().deleteFile(std.testing.io, try std.fmt.bufPrint(&buffer, "{s}{s}", .{ path, suffix })) catch {};
        };
        // The files a copy is refused beside; the test below has them.
        if (deleted == .replicating) for ([_][]const u8{ "copy.zova-repl", "copy.zova-node" }) |left| try tmp.dir.deleteTree(std.testing.io, left);

        std.Io.Dir.cwd().deleteFile(std.testing.io, main_path) catch {};
        {
            var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const store = try std.fmt.bufPrintSentinel(&store_buffer, "{s}.{t}.vectors.zova", .{ main_path, deleted }, 0);
            var db = try Database.create(main_path);
            defer db.deinit();
            try zova.createVectorStore(store);
            try db.bindNamedStore(.vector, "default", store);
            try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
            try db.exec("create table t(x)");
            try db.backupTo(out, .{ .store_files = true });
        }
        try expectOpensReadOnlyFirst(out);
        for (0..2) |_| {
            var copy = try Database.open(out);
            defer copy.deinit();
            try std.testing.expect(!copy.replicationEnabled());
            try std.testing.expect(!try copy.hasVectorCollection("old"));
            try copy.begin();
            try copy.exec("insert into t values (1)");
            try copy.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
            try copy.commit();
            var reader = try Database.openWithOptions(out, .{ .read_only = true });
            defer reader.deinit();
            try std.testing.expect(try reader.hasVector("v", "a"));
        }
        try tmp.dir.deleteFile(std.testing.io, "copy.zova");
        try tmp.dir.deleteFile(std.testing.io, "copy.vectors.default.zova");
    }
}

/// A new copy opens read-only before anything opened it read-write, and
/// read-write after that.
fn expectOpensReadOnlyFirst(path: [:0]const u8) !void {
    {
        var reader = try Database.openWithOptions(path, .{ .read_only = true });
        defer reader.deinit();
        try reader.exec("select count(*) from sqlite_schema");
    }
    var writer = try Database.open(path);
    defer writer.deinit();
    try writer.exec("begin immediate; rollback");
}

/// What a deleted database can leave at the name of a copy (#687).
const LeftSet = enum {
    /// SQLite's own WAL and journal, with pages.
    wal,
    journal,
    prepared,
    replication_wal,
    // Nothing outstanding.
    empty_prep_dir,
    finished_prepares,
    empty_replication_wal,
    replication_wal_header,
    /// All that a replicating database leaves when it closes cleanly.
    replicating_closed,
    node,
    repl,
    standby,
    /// The claim of a database that is gone, and of one that is there.
    owner_gone,
    owner_there,

    fn refused(self: LeftSet, main: bool) bool {
        return switch (self) {
            .wal, .journal, .replication_wal => true,
            // Nothing reads these at a store's name.
            .prepared, .node, .repl, .standby => main,
            // Beside a store, for its `-cwal-own`.
            .replicating_closed => true,
            .owner_gone, .owner_there => !main,
            else => false,
        };
    }

    /// The leftover's own name, as the detail of a refusal gives it.
    fn suffix(self: LeftSet) []const u8 {
        return switch (self) {
            .wal => "-wal",
            .journal => "-journal",
            .prepared, .empty_prep_dir, .finished_prepares => "-prep",
            .replicating_closed, .repl => "-repl",
            .node => "-node",
            .standby => "-standby",
            .owner_gone, .owner_there => "-cwal-own",
            else => cwal_set.hidden_wal_suffix,
        };
    }

    /// Leave it at `path`: of a real database for the two with contents.
    fn leave(self: LeftSet, path: [:0]const u8) !void {
        const io = std.testing.io;
        const cwd = std.Io.Dir.cwd();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const left = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ path, self.suffix() });
        switch (self) {
            .wal => {
                var old = try sqlite.Database.open(path);
                defer old.deinit();
                try old.exec("pragma journal_mode = wal; create table left_behind(x); insert into left_behind values (1)");
                const wal = try cwd.readFileAlloc(io, left, std.testing.allocator, .limited(1 << 24));
                defer std.testing.allocator.free(wal);
                try std.testing.expect(wal.len > 32);
                old.deinit();
                old = try sqlite.Database.open(":memory:");
                try cwd.writeFile(io, .{ .sub_path = left, .data = wal });
            },
            .journal => {
                var old = try sqlite.Database.open(path);
                defer old.deinit();
                try old.exec("pragma journal_mode = delete; create table left_behind(x); insert into left_behind values (zeroblob(100000))");
                try old.exec("begin; update left_behind set x = randomblob(100000)");
                const journal = try cwd.readFileAlloc(io, left, std.testing.allocator, .limited(1 << 24));
                defer std.testing.allocator.free(journal);
                try std.testing.expect(journal.len != 0);
                try old.exec("rollback");
                old.deinit();
                old = try sqlite.Database.open(":memory:");
                try cwd.writeFile(io, .{ .sub_path = left, .data = journal });
            },
            .prepared => {
                var old = try Database.create(path);
                defer old.deinit();
                try old.exec("create table t(x)");
                try old.beginPreparable(.{ .writes = &.{.main} });
                try old.exec("insert into t values (1)");
                _ = try old.prepareTransaction(@splat(7));
            },
            .replication_wal => {
                var wal: []u8 = undefined;
                {
                    var old = try Database.create(path);
                    defer old.deinit();
                    try old.exec("create table t(x)");
                    try old.enableReplication(.{});
                    try old.exec("insert into t values (1)");
                    wal = try cwd.readFileAlloc(io, left, std.testing.allocator, .limited(1 << 24));
                }
                defer std.testing.allocator.free(wal);
                try std.testing.expect(wal.len > 32);
                try cwd.writeFile(io, .{ .sub_path = left, .data = wal });
            },
            .empty_prep_dir, .finished_prepares => {
                try cwd.createDir(io, left, .default_dir);
                if (self == .empty_prep_dir) return;
                var dir = try cwd.openDir(io, left, .{});
                defer dir.close(io);
                for ([_][]const u8{ ".zprep-retired", ".zprep.tmp" }) |ext| {
                    var name: [64]u8 = undefined;
                    try dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "{s}{s}", .{ &@as([32]u8, @splat('a')), ext }), .data = "x" });
                }
                return;
            },
            .empty_replication_wal => return cwd.writeFile(io, .{ .sub_path = left, .data = "" }),
            .replication_wal_header => return cwd.writeFile(io, .{ .sub_path = left, .data = &@as([32]u8, @splat(1)) }),
            .replicating_closed, .node, .repl => {
                var old = try Database.create(path);
                defer old.deinit();
                try old.exec("create table t(x)");
                try old.enableReplication(.{});
                try old.exec("insert into t values (1)");
            },
            .standby => return cwd.createDir(io, left, .default_dir),
            .owner_gone, .owner_there => {
                // The deleted file was a store of a database elsewhere.
                var other_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const other = try std.fmt.bufPrintSentinel(&other_buffer, "{s}/../other.zova", .{std.fs.path.dirname(path).?}, 0);
                cwd.deleteFile(io, other) catch {};
                {
                    var old = try Database.create(other);
                    defer old.deinit();
                    try zova.createVectorStore(path);
                    try old.bindNamedStore(.vector, "default", path);
                }
                if (self == .owner_gone) try cwd.deleteFile(io, other);
            },
        }
        // The rest of the database is gone.
        var parent = try cwd.openDir(io, std.fs.path.dirname(path).?, .{ .iterate = true });
        defer parent.close(io);
        var it = parent.iterate();
        while (try it.next(io)) |entry| {
            if (std.mem.eql(u8, entry.name, std.fs.path.basename(left))) continue;
            // All but the database file, SQLite's files included.
            if (self == .replicating_closed and !std.mem.eql(u8, entry.name, std.fs.path.basename(path))) continue;
            try parent.deleteTree(io, entry.name);
            it = parent.iterate();
        }
    }
};

/// The name and contents of every file under `dir`.
fn directoryState(dir: std.Io.Dir) !u64 {
    var walker = try dir.walk(std.testing.allocator);
    defer walker.deinit();
    var state: u64 = 0;
    while (try walker.next(std.testing.io)) |entry| {
        var hash: std.hash.Wyhash = .init(0);
        hash.update(entry.path);
        if (entry.kind == .file) {
            const bytes = try dir.readFileAlloc(std.testing.io, entry.path, std.testing.allocator, .limited(1 << 24));
            defer std.testing.allocator.free(bytes);
            hash.update(bytes);
        }
        // The order of a directory's entries does not count.
        state +%= hash.final();
    }
    return state;
}

test "a copy or conversion to a name with outstanding commits of a deleted database fails before it writes (#687)" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Entry = enum {
        backup,
        backup_files,
        backup_unverified,
        compact,
        compact_files,
        restore,
        restore_files,
        convert,

        fn hasFiles(self: @This()) bool {
            return self == .backup_files or self == .compact_files or self == .restore_files;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [5][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
    const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "store.zova");
    const sqlite_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "app.db");
    const out = try testingDbPath(&buffers[3], tmp.sub_path[0..], "out/copy.zova");
    const out_store = try testingDbPath(&buffers[4], tmp.sub_path[0..], "out/copy.vectors.default.zova");
    try zova.createVectorStore(store_path);
    var db = try Database.create(main_path);
    defer db.deinit();
    try db.bindVectorStore(store_path);
    try db.exec("create table t(x); insert into t values (1)");
    {
        var raw = try sqlite.Database.open(sqlite_path);
        defer raw.deinit();
        try raw.exec("create table t(x); insert into t values (1)");
    }
    for (std.enums.values(LeftSet)) |left| for ([_][:0]const u8{ out, out_store }) |at| for (std.enums.values(Entry)) |entry| {
        if (at.ptr == out_store.ptr and !entry.hasFiles()) continue;
        errdefer std.debug.print("{t} at {s}: {t}\n", .{ left, at, entry });
        try tmp.dir.deleteTree(std.testing.io, "out");
        try tmp.dir.createDir(std.testing.io, "out", .default_dir);
        try left.leave(at);
        var dir = try tmp.dir.openDir(std.testing.io, "out", .{ .iterate = true });
        defer dir.close(std.testing.io);
        const before = try directoryState(dir);

        _ = zova.takeErrorDetail(error.DestinationExists);
        const result = switch (entry) {
            .backup => db.backupTo(out, .{}),
            .backup_files => db.backupTo(out, .{ .store_files = true }),
            .backup_unverified => db.backupTo(out, .{ .verify = false }),
            .compact => db.compactTo(out, .{}),
            .compact_files => db.compactTo(out, .{ .store_files = true }),
            .restore => zova.restoreBackup(main_path, out, .{}),
            .restore_files => zova.restoreBackup(main_path, out, .{ .store_files = true }),
            .convert => zova.convertSqliteToZova(sqlite_path, out),
        };
        // A conversion deletes SQLite's own WAL and journal.
        if (left.refused(at.ptr == out.ptr) and !((left == .wal or left == .journal) and entry == .convert)) {
            try std.testing.expectError(error.DestinationExists, result);
            const detail = zova.takeErrorDetail(error.DestinationExists) orelse return error.NoDetail;
            errdefer std.debug.print("detail: {s}\n", .{detail});
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            const suffix = if (left == .replicating_closed and at.ptr == out_store.ptr) "-cwal-own" else left.suffix();
            const name = try std.fmt.bufPrint(&buffer, "zova: {s}{s}", .{ at, suffix });
            try std.testing.expect(std.mem.startsWith(u8, detail, name));
            try std.testing.expectEqual(before, try directoryState(dir));
            continue;
        }
        try result;
        try expectOpensReadOnlyFirst(out);
        for (0..2) |_| {
            var copy = try Database.open(out);
            defer copy.deinit();
            try copy.exec("insert into t values (2)");
            if (!copy.replicationEnabled()) try copy.enableReplication(.{});
        }
    };
}

test "migrate fails before it writes beside what a deleted database left, and so does its dry run (#749)" {
    if (!cwal_set.available) return error.SkipZigTest;
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [5][std.fs.max_path_bytes]u8 = undefined;
    const source = try testingDbPath(&buffers[0], tmp.sub_path[0..], "bound-main-format-15.zova");
    const out = try testingDbPath(&buffers[1], tmp.sub_path[0..], "out/copy.zova");
    const out_store = try testingDbPath(&buffers[2], tmp.sub_path[0..], "out/copy.vectors.zova");
    for ([_][]const u8{ "", ".objects", ".vectors", ".graphs" }) |member| {
        const from = try std.fmt.bufPrint(&buffers[3], "tests/fixtures/bound-main-format-15{s}.zova", .{member});
        try cwd.copyFile(from, tmp.dir, std.fs.path.basename(from), io, .{});
    }
    {
        // The fixture names its stores without a directory.
        var raw = try sqlite.Database.open(source);
        defer raw.deinit();
        var update = try raw.prepare("update _zova_bound_stores set path = ?1 || path");
        defer update.deinit();
        try update.bindText(1, try std.fmt.bufPrint(&buffers[4], "{s}/", .{std.fs.path.dirname(source).?}));
        try std.testing.expectEqual(sqlite.Step.done, try update.step());
    }
    const registry = zova.bundledExtensionRegistry();
    for (std.enums.values(LeftSet)) |left| for ([_][:0]const u8{ out, out_store }) |at| {
        errdefer std.debug.print("{t} at {s}\n", .{ left, at });
        try tmp.dir.deleteTree(io, "out");
        try tmp.dir.createDir(io, "out", .default_dir);
        try left.leave(at);
        var dir = try tmp.dir.openDir(io, "out", .{ .iterate = true });
        defer dir.close(io);
        const before = try directoryState(dir);
        const refused = left.refused(at.ptr == out.ptr);
        {
            var plan = try zova.planMigration(std.testing.allocator, source, out, .{}, registry);
            defer plan.deinit(std.testing.allocator);
            try std.testing.expectEqual(@as(?anyerror, if (refused) error.DestinationExists else null), plan.failure);
            try std.testing.expectEqual(before, try directoryState(dir));
        }
        _ = zova.takeErrorDetail(error.DestinationExists);
        const result = zova.migrateDatabase(source, out, .{});
        if (refused) {
            try std.testing.expectError(error.DestinationExists, result);
            const detail = zova.takeErrorDetail(error.DestinationExists) orelse return error.NoDetail;
            errdefer std.debug.print("detail: {s}\n", .{detail});
            const suffix = if (left == .replicating_closed and at.ptr == out_store.ptr) "-cwal-own" else left.suffix();
            var name_buffer: [std.fs.max_path_bytes]u8 = undefined;
            try std.testing.expect(testingDetailHas(detail, try std.fmt.bufPrint(&name_buffer, "{s}{s}", .{ at, suffix })));
            try std.testing.expectEqual(before, try directoryState(dir));
            continue;
        }
        try result;
        try expectOpensReadOnlyFirst(out);
        var migrated = try Database.open(out);
        defer migrated.deinit();
        try migrated.enableReplication(.{});
    };
}

test "a create refused beside what a deleted database left leaves no file, and works once that is gone (#740)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const out = try testingDbPath(&buffer, tmp.sub_path[0..], "out/copy.zova");
    for (std.enums.values(LeftSet)) |left| {
        errdefer std.debug.print("{t}\n", .{left});
        try tmp.dir.deleteTree(std.testing.io, "out");
        try tmp.dir.createDir(std.testing.io, "out", .default_dir);
        try left.leave(out);
        var dir = try tmp.dir.openDir(std.testing.io, "out", .{ .iterate = true });
        defer dir.close(std.testing.io);
        const before = try directoryState(dir);
        // Beside the others a new database opens.
        const refused = left == .prepared or left == .repl or left == .replicating_closed or left == .standby;
        if (refused) {
            _ = zova.takeErrorDetail(error.DestinationExists);
            try std.testing.expectError(error.DestinationExists, Database.create(out));
            const detail = zova.takeErrorDetail(error.DestinationExists) orelse return error.NoDetail;
            var name_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buffer, "{s}{s}", .{ out, left.suffix() });
            try std.testing.expect(testingDetailHas(detail, name));
            try std.testing.expectEqual(before, try directoryState(dir));
            try std.Io.Dir.cwd().deleteTree(std.testing.io, name);
        }
        {
            var db = try Database.create(out);
            defer db.deinit();
            try db.exec("create table t(x); insert into t values (1)");
        }
        try expectOpensReadOnlyFirst(out);
    }
}

test "a store file is created beside whatever a deleted database left, and takes nothing from it (#760)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const out = try testingDbPath(&buffer, tmp.sub_path[0..], "out/copy.zova");
    for (std.enums.values(LeftSet)) |left| for (std.enums.values(zova.StoreKind)) |kind| {
        errdefer std.debug.print("{t}, {t}\n", .{ left, kind });
        try tmp.dir.deleteTree(std.testing.io, "out");
        try tmp.dir.createDir(std.testing.io, "out", .default_dir);
        try left.leave(out);
        switch (kind) {
            .object => try zova.createObjectStore(out),
            .vector => try zova.createVectorStore(out),
            .graph => try zova.createGraphStore(out),
        }
        var raw = try sqlite.Database.open(out);
        defer raw.deinit();
        var stmt = try raw.prepare("select (select value from _zova_meta where key = 'store_role'), (select count(*) from sqlite_schema where name in ('t', 'left_behind')), (select integrity_check from pragma_integrity_check)");
        defer stmt.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
        try std.testing.expectEqualStrings(kind.role(), stmt.columnText(0));
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(1));
        try std.testing.expectEqualStrings("ok", stmt.columnText(2));
    };
}

test "a create beside any of the files a killed replicating database left opens, or fails and writes nothing (#740)" {
    if (!cwal_set.available) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const killed = try testingDbPath(&buffers[0], tmp.sub_path[0..], "killed/copy.zova");
    const out = try testingDbPath(&buffers[1], tmp.sub_path[0..], "out/copy.zova");
    try tmp.dir.createDir(io, "live", .default_dir);
    {
        var live_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var live = try Database.create(try testingDbPath(&live_buffer, tmp.sub_path[0..], "live/copy.zova"));
        defer live.deinit();
        try live.exec("create table t(x)");
        try live.enableReplication(.{});
        try live.exec("insert into t values (1)");
        try live.beginPreparable(.{ .writes = &.{.main} });
        try live.exec("insert into t values (2)");
        _ = try live.prepareTransaction(@splat(7));
        // What a kill leaves is what is there while the handle is open.
        try copyTree(tmp.dir, "live", "killed");
    }
    const suffixes = [_][]const u8{ "-node", "-repl", cwal_set.hidden_wal_suffix, "-prep", "-standby" };
    try tmp.dir.createDir(io, "killed/copy.zova-standby", .default_dir);
    try std.testing.expect(try cwal_set.leftReplicationWal(killed));
    try std.testing.expectEqual(@as(usize, 1), try cwal_set.leftPrepares(killed));
    // Every combination of those five, with and without the other files.
    for ([_]bool{ false, true }) |others| for (0..1 << suffixes.len) |set| {
        const node = set & 1 != 0;
        const repl = set & 2 != 0;
        const wal = set & 4 != 0;
        const prepared = set & 8 != 0;
        const standby = set & 16 != 0;
        errdefer std.debug.print("node {}, repl {}, zwal {}, prep {}, standby {}, others {}\n", .{ node, repl, wal, prepared, standby, others });
        try tmp.dir.deleteTree(io, "out");
        try copyTree(tmp.dir, "killed", "out");
        var dir = try tmp.dir.openDir(io, "out", .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            const suffix = entry.name["copy.zova".len..];
            const kept = for (suffixes, 0..) |one, i| {
                if (std.mem.eql(u8, suffix, one)) break set >> @intCast(i) & 1 != 0;
            } else others and suffix.len != 0;
            if (kept) continue;
            try dir.deleteTree(io, entry.name);
            it = dir.iterate();
        }
        const before = try directoryState(dir);
        if (prepared or standby or repl or node and wal) {
            _ = zova.takeErrorDetail(error.DestinationExists);
            try std.testing.expectError(error.DestinationExists, Database.create(out));
            try std.testing.expectEqual(before, try directoryState(dir));
            const detail = zova.takeErrorDetail(error.DestinationExists) orelse return error.NoDetail;
            errdefer std.debug.print("detail: {s}\n", .{detail});
            // The prepares are refused first, on their own.
            for (suffixes, 0..) |suffix, i| if (set >> @intCast(i) & 1 != 0 and prepared == (i == 3)) {
                var name_buffer: [std.fs.max_path_bytes]u8 = undefined;
                try std.testing.expect(testingDetailHas(detail, try std.fmt.bufPrint(&name_buffer, "{s}{s}", .{ out, suffix })));
            };
            continue;
        }
        {
            var db = try Database.create(out);
            defer db.deinit();
            try db.exec("create table t(x); insert into t values (1)");
        }
        try expectOpensReadOnlyFirst(out);
    };
}

/// Copy the directory `from` of `dir` to the new directory `to`.
fn copyTree(dir: std.Io.Dir, from: []const u8, to: []const u8) !void {
    const io = std.testing.io;
    var source = try dir.openDir(io, from, .{ .iterate = true });
    defer source.close(io);
    try dir.createDir(io, to, .default_dir);
    var target = try dir.openDir(io, to, .{});
    defer target.close(io);
    var walker = try source.walk(std.testing.allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| switch (entry.kind) {
        .directory => try target.createDir(io, entry.path, .default_dir),
        else => {
            const bytes = try source.readFileAlloc(io, entry.path, std.testing.allocator, .limited(1 << 26));
            defer std.testing.allocator.free(bytes);
            try target.writeFile(io, .{ .sub_path = entry.path, .data = bytes });
        },
    };
}

test "a second copy with store files to the name of a deleted one succeeds (#756)" {
    if (!cwal_set.available) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
    const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "store.zova");
    const out = try testingDbPath(&buffers[2], tmp.sub_path[0..], "copy.zova");
    try zova.createVectorStore(store_path);
    var db = try Database.create(main_path);
    defer db.deinit();
    try db.bindVectorStore(store_path);
    try db.exec("create table t(x); insert into t values (1)");
    for ([_]enum { backup, compact, restore }{ .backup, .compact, .restore }) |entry| for (0..3) |round| {
        errdefer std.debug.print("{t}, round {d}\n", .{ entry, round });
        switch (entry) {
            .backup => try db.backupTo(out, .{ .store_files = true }),
            .compact => try db.compactTo(out, .{ .store_files = true }),
            .restore => try zova.restoreBackup(main_path, out, .{ .store_files = true }),
        }
        {
            var copy = try Database.open(out);
            defer copy.deinit();
            try copy.exec("insert into t values (2)");
        }
        // The files that name the copy's stores' owner stay behind.
        try tmp.dir.access(io, "copy.vectors.default.zova-cwal-own", .{});
        try tmp.dir.deleteFile(io, "copy.zova");
        try tmp.dir.deleteFile(io, "copy.vectors.default.zova");
    };
}

test "a copy beside an open query of the handle has the set at the query's commit (#758)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
    const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "store.zova");
    try zova.createVectorStore(store_path);
    var db = try Database.create(main_path);
    defer db.deinit();
    try db.bindVectorStore(store_path);
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    try db.exec("create table t(x); insert into t values (1), (2)");
    try db.putVector("v", "1", .{ .f32 = &.{ 1, 2 } });
    var other = try Database.open(main_path);
    defer other.deinit();
    var copies: usize = 0;
    // The query runs on its own, in a transaction, or since one that ended.
    for ([_]enum { alone, inside, after }{ .alone, .inside, .after }) |query| for ([_]bool{ false, true }) |compact| for ([_]bool{ false, true }) |files| {
        errdefer std.debug.print("{t}, compact {}, store files {}\n", .{ query, compact, files });
        copies += 1;
        var name: [40]u8 = undefined;
        const out = try testingDbPath(&buffers[2], tmp.sub_path[0..], try std.fmt.bufPrint(&name, "copy{d}.zova", .{copies}));
        const rows = try queryCount(&db, "select count(*) from t");
        if (query != .alone) try db.begin();
        {
            var select = try db.prepare("select x from t");
            defer select.deinit();
            try std.testing.expectEqual(sqlite.Step.row, try select.step());
            if (query == .after) try db.commit();
            // Not in the copy: neither the row nor the vector.
            if (query == .alone) {
                try other.begin();
                try other.exec("insert into t values (3)");
                try other.putVector("v", "late", .{ .f32 = &.{ 3, 4 } });
                try other.commit();
            }
            const result = if (compact) db.compactTo(out, .{ .store_files = files }) else db.backupTo(out, .{ .store_files = files });
            // `VACUUM INTO` runs neither beside a query nor in a transaction,
            // and starts nothing over an outdated view.
            if (compact and !files) {
                try std.testing.expectError(switch (query) {
                    .alone => error.Conflict,
                    .inside => error.ObjectTransactionActive,
                    .after => error.SqliteError,
                }, result);
            } else {
                try result;
                var copy = try Database.open(out);
                defer copy.deinit();
                try std.testing.expectEqual(rows, try queryCount(&copy, "select count(*) from t"));
                try std.testing.expect(try copy.hasVector("v", "1"));
                try std.testing.expect(!try copy.hasVector("v", "late"));
            }
            // The query goes on.
            try std.testing.expectEqual(sqlite.Step.row, try select.step());
        }
        if (query == .inside) try db.commit();
        if (query == .alone) try other.deleteVector("v", "late");
        try db.exec("insert into t values (4)");
    };
}

test "compactTo on the writer writes a standalone CWAL copy" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);
    var out_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const out = try testingDbPath(&out_buffer, tmp.sub_path[0..], "compact.zova");
    var reader_out_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const reader_out = try testingDbPath(&reader_out_buffer, tmp.sub_path[0..], "reader-compact.zova");

    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        for (1..3) |i| try crossCommit(&db, @intCast(i));
        var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
        defer reader.deinit();
        // VACUUM INTO cannot run inside the read that would hold the
        // members at one commit.
        try std.testing.expectError(error.ReadOnly, reader.compactTo(reader_out, .{}));
        try std.testing.expect(std.c.access(reader_out.ptr, 0) != 0);

        try db.compactTo(out, .{});
        try crossCommit(&db, 3);
    }
    try expectCwal(&paths);
    try expectFreshCwalCopy(out, &.{});
    var copy = try Database.open(out);
    defer copy.deinit();
    try std.testing.expectEqual(Database.CommitProtocol.cwal, copy.commitProtocol());
    try std.testing.expectEqual(@as(i64, 2), try queryCount(&copy, "select count(*) from t"));
    try std.testing.expect(try copy.hasVector("v", "1"));
    try std.testing.expect(try copy.hasVector("v", "2"));
    try std.testing.expect(!try copy.hasVector("v", "3"));
}

test "backupTo and compactTo copy a CWAL set with named stores as a CWAL set of its own" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [6][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "named-main.zova");
    const images_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "named-images.zova");
    const text_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "named-text.zova");
    const backup_path = try testingDbPath(&buffers[3], tmp.sub_path[0..], "named-backup.zova");
    const compact_path = try testingDbPath(&buffers[4], tmp.sub_path[0..], "named-compact.zova");
    const reader_path = try testingDbPath(&buffers[5], tmp.sub_path[0..], "named-reader.zova");
    try zova.createVectorStore(images_path);
    try zova.createVectorStore(text_path);
    {
        var db = try testingCreatePlain(main_path);
        defer db.deinit();
        try db.bindNamedStore(.vector, "images", images_path);
        try db.bindNamedStore(.vector, "text", text_path);
        _ = try testingUseWal(&db);
        try db.setCommitProtocol(.cwal);
    }
    {
        var db = try Database.open(main_path);
        defer db.deinit();
        try std.testing.expectEqual(Database.CommitProtocol.cwal, db.commitProtocol());
        try db.begin();
        try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("i", .{ .dimensions = 2, .metric = .l2 });
        try (try (try db.storeView(.vector, "text")).vectors()).createVectorCollection("t", .{ .dimensions = 2, .metric = .l2 });
        try db.commit();

        var reader = try Database.openWithOptions(main_path, .{ .read_only = true });
        defer reader.deinit();
        try std.testing.expectError(error.ReadOnly, reader.compactTo(reader_path, .{}));
        try std.testing.expect(std.c.access(reader_path.ptr, 0) != 0);
        try reader.backupTo(backup_path, .{ .verify = true });
        try db.compactTo(compact_path, .{ .verify = true });
    }
    for ([_][:0]const u8{ backup_path, compact_path }) |copy_path| {
        try expectFreshCwalCopy(copy_path, &.{ "vectors.images", "vectors.text" });
        var copy = try Database.open(copy_path);
        defer copy.deinit();
        try std.testing.expectEqual(Database.CommitProtocol.cwal, copy.commitProtocol());
        try std.testing.expect(try (try (try copy.storeView(.vector, "images")).vectors()).hasVectorCollection("i"));
        try std.testing.expect(try (try (try copy.storeView(.vector, "text")).vectors()).hasVectorCollection("t"));
    }
}

test "migrating a CWAL set finds no migration path" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);
    var out_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const out = try testingDbPath(&out_buffer, tmp.sub_path[0..], "migrated.zova");

    try std.testing.expectError(error.NoMigrationPath, zova.migrateDatabase(paths.main, out, .{}));
    try std.testing.expect(std.c.access(out.ptr, 0) != 0);
    try expectCwal(&paths);
}

test "markers are torn when a member lists another member with an older marker" {
    const Member = cwal_set.MemberState;
    const whole = [_]Member{
        .{ .schema = "main", .slot = 0, .marker_txn = 3, .marker_mask = 0b11 },
        .{ .schema = "vector_store", .slot = 1, .marker_txn = 3, .marker_mask = 0b11 },
    };
    try std.testing.expect(!cwal_set.markersTorn(&whole));
    // A later single-member commit leaves the markers as they were; a later
    // cross-file commit of other members raises only theirs.
    const later = [_]Member{
        .{ .schema = "main", .slot = 0, .marker_txn = 5, .marker_mask = 0b101 },
        .{ .schema = "object_store", .slot = 1, .marker_txn = 3, .marker_mask = 0b011 },
        .{ .schema = "vector_store", .slot = 2, .marker_txn = 5, .marker_mask = 0b101 },
    };
    try std.testing.expect(!cwal_set.markersTorn(&later));
    const torn = [_]Member{
        .{ .schema = "main", .slot = 0, .marker_txn = 3, .marker_mask = 0b11 },
        .{ .schema = "vector_store", .slot = 1, .marker_txn = 2, .marker_mask = 0b11 },
    };
    try std.testing.expect(cwal_set.markersTorn(&torn));
    // Mask bits are slots (cwal-2), not positions in the member list.
    const gap = [_]Member{
        .{ .schema = "main", .slot = 0, .marker_txn = 4, .marker_mask = 1 | 1 << 17 },
        .{ .schema = "object_store", .slot = 3, .marker_txn = 2, .marker_mask = 0 },
        .{ .schema = "graph_store", .slot = 17, .marker_txn = 4, .marker_mask = 1 | 1 << 17 },
    };
    try std.testing.expect(!cwal_set.markersTorn(&gap));
    const gap_torn = [_]Member{
        .{ .schema = "main", .slot = 0, .marker_txn = 4, .marker_mask = 1 | 1 << 17 },
        .{ .schema = "object_store", .slot = 3, .marker_txn = 2, .marker_mask = 0 },
        .{ .schema = "graph_store", .slot = 17, .marker_txn = 3, .marker_mask = 1 | 1 << 17 },
    };
    try std.testing.expect(cwal_set.markersTorn(&gap_torn));
}

test "cwalState reports a reader beside the writer, and null on a plain set" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);

    var writer = try Database.open(paths.main);
    defer writer.deinit();
    try writer.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    try crossCommit(&writer, 1);
    var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
    defer reader.deinit();

    const state = (try reader.cwalState()).?;
    try std.testing.expect(!state.writer and state.writer_present);
    try std.testing.expect(!state.window_open and !state.broken and !state.torn);
    const members = state.memberSlice();
    try std.testing.expectEqual(@as(usize, 2), members.len);
    try std.testing.expectEqualStrings("main", members[0].schema);
    try std.testing.expectEqualStrings("vector_store", members[1].schema);
    try std.testing.expectEqual(members[0].marker_txn, members[1].marker_txn);
    try std.testing.expectEqual(@as(i64, 0b11), members[1].marker_mask);
    try std.testing.expect((try writer.cwalState()).?.writer);

    var plain_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const plain_path = try testingDbPath(&plain_buffer, tmp.sub_path[0..], "plain.zova");
    var plain = try testingCreatePlain(plain_path);
    defer plain.deinit();
    try std.testing.expect(try plain.cwalState() == null);
    try std.testing.expectEqual(Database.CommitProtocol.cwal, try zova.probeCommitProtocol(paths.main));
    try std.testing.expectEqual(Database.CommitProtocol.plain_wal, try zova.probeCommitProtocol(plain_path));
}

test "cwal-2 indexes a store by its persistent slot, not its position" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createWalSet(&paths);
    // The vector store keeps slot 17, as after unbinding the stores that
    // held slots 1-16: the second member, at bit 17.
    {
        var raw = try sqlite.Database.open(paths.main);
        defer raw.deinit();
        try raw.exec("update _zova_bound_stores set slot = 17 where role = 'vector_store'");
    }
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try db.setCommitProtocol(.cwal);
        var value_buffer: [16]u8 = undefined;
        var stmt = try db.sqlite_db.prepare("select value from _zova_meta where key = 'commit_protocol'");
        defer stmt.deinit();
        try std.testing.expect(try stmt.step() == .row);
        try std.testing.expectEqualStrings("cwal-2", try std.fmt.bufPrint(&value_buffer, "{s}", .{stmt.columnText(0)}));
    }
    {
        var writer = try Database.open(paths.main);
        defer writer.deinit();
        try writer.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        try crossCommit(&writer, 1);
        const main_marker = try marker(&writer, "main");
        try std.testing.expectEqual(main_marker, try marker(&writer, "vector_store"));
        try std.testing.expectEqual(@as(i64, 1 | 1 << 17), main_marker[1]);

        var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
        defer reader.deinit();
        const state = (try reader.cwalState()).?;
        const members = state.memberSlice();
        try std.testing.expectEqual(@as(usize, 2), members.len);
        try std.testing.expectEqual(@as(u8, 0), members[0].slot);
        try std.testing.expectEqualStrings("vector_store", members[1].schema);
        try std.testing.expectEqual(@as(u8, 17), members[1].slot);
        try std.testing.expect(!state.torn);
    }
    var db = try Database.open(paths.main);
    defer db.deinit();
    try std.testing.expect(try expectWhole(&db, 1));
}

/// Every file in the test directory: its name and a hash of its bytes,
/// sorted by name.
const DirImage = struct {
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct { name: []u8, hash: [32]u8 };

    fn take(tmp: *std.testing.TmpDir) !DirImage {
        const io = std.testing.io;
        var image: DirImage = .{};
        errdefer image.deinit();
        var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const dir_path = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer dir.close(io);
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            const bytes = try dir.readFileAlloc(io, entry.name, std.testing.allocator, .limited(64 * 1024 * 1024));
            defer std.testing.allocator.free(bytes);
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
            const name = try std.testing.allocator.dupe(u8, entry.name);
            errdefer std.testing.allocator.free(name);
            try image.entries.append(std.testing.allocator, .{ .name = name, .hash = hash });
        }
        std.mem.sort(Entry, image.entries.items, {}, struct {
            fn less(_: void, a: Entry, b: Entry) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);
        return image;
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

test "a cwal-1 set needs migration and is left exactly as it was" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        try crossCommit(&db, 1);
    }
    // What a 1.6.0 `-Dexperimental-cwal` build leaves: the same flag and
    // marker tables, with the key naming cwal-1. Checkpointed into the file.
    {
        var raw = try sqlite.Database.open(paths.main);
        defer raw.deinit();
        try raw.exec("update _zova_meta set value = 'cwal-1' where key = 'commit_protocol'");
        try raw.exec("pragma wal_checkpoint(truncate)");
    }
    var before = try DirImage.take(&tmp);
    defer before.deinit();

    try std.testing.expectError(error.MigrationRequired, Database.open(paths.main));
    try std.testing.expectError(error.MigrationRequired, Database.openWithOptions(paths.main, .{ .read_only = true }));

    var after = try DirImage.take(&tmp);
    defer after.deinit();
    try before.expectEqual(&after);
}

/// Records whether any statement prepared while it is installed reads or
/// writes a table of main.
const MainAccess = struct {
    touched: bool = false,

    fn authorize(user: ?*anyopaque, action: c_int, _: [*c]const u8, _: [*c]const u8, database: [*c]const u8, _: [*c]const u8) callconv(.c) c_int {
        const self: *MainAccess = @ptrCast(@alignCast(user.?));
        switch (action) {
            sqlite.c.SQLITE_READ, sqlite.c.SQLITE_INSERT, sqlite.c.SQLITE_UPDATE, sqlite.c.SQLITE_DELETE => {
                if (database != null and std.mem.eql(u8, std.mem.span(database), "main")) self.touched = true;
            },
            else => {},
        }
        return sqlite.c.SQLITE_OK;
    }
};

fn mainBindingEpoch(db: *Database) !i64 {
    return try queryCount(db, "select epoch from main._zova_bound_stores where role = 'vector_store'");
}

fn storeEpoch(db: *Database) !u64 {
    var stores = try db.listStores(std.testing.allocator);
    defer stores.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), stores.items.len);
    return stores.items[0].epoch;
}

test "a bound-store write under CWAL advances the store's own epoch and neither reads nor writes main" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        try std.testing.expectEqual(Database.CommitProtocol.cwal, db.commitProtocol());
        const main_epoch = try mainBindingEpoch(&db);
        const main_marker = try marker(&db, "main");
        const before = try storeEpoch(&db);

        // A new handle prepares every statement while the authorizer runs.
        var access: MainAccess = .{};
        try db.sqlite_db.setAuthorizer(MainAccess.authorize, &access);
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
        try db.putVectors("v", &.{ .{ .id = "b", .values = .{ .f32 = &.{ 3, 4 } } }, .{ .id = "c", .values = .{ .f32 = &.{ 5, 6 } } } });
        try db.putVectors("v", &.{});
        try db.deleteVectors("v", &.{});
        // In a caller transaction each call still advances the epoch once,
        // and a rollback takes the advance back with the write.
        try db.begin();
        try db.putVector("v", "d", .{ .f32 = &.{ 7, 8 } });
        try db.rollback();
        try db.begin();
        try db.deleteVectors("v", &.{ "a", "b" });
        try db.commit();
        try db.sqlite_db.setAuthorizer(null, null);
        try std.testing.expect(!access.touched);

        try std.testing.expectEqual(before + 4, try storeEpoch(&db));
        try std.testing.expectEqual(main_epoch, try mainBindingEpoch(&db));
        try std.testing.expectEqual(main_marker, try marker(&db, "main"));
    }
    // The epochs of main's row and the store differ, and the set opens.
    var db = try Database.open(paths.main);
    defer db.deinit();
    try std.testing.expect(try mainBindingEpoch(&db) != @as(i64, @intCast(try storeEpoch(&db))));
    try std.testing.expect(try db.hasVector("v", "c"));
}

test "switching a CWAL set to plain WAL writes each store's epoch into main" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    try paths.init(&tmp);
    try createCwalSet(&paths);
    var db = try Database.open(paths.main);
    defer db.deinit();
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    const cwal_epoch = try storeEpoch(&db);
    try std.testing.expect(try mainBindingEpoch(&db) < @as(i64, @intCast(cwal_epoch)));

    try db.setCommitProtocol(.plain_wal);
    try std.testing.expectEqual(Database.CommitProtocol.plain_wal, db.commitProtocol());
    try std.testing.expectEqual(@as(i64, @intCast(cwal_epoch)), try mainBindingEpoch(&db));
    try std.testing.expectEqual(cwal_epoch, try storeEpoch(&db));
    // A plain write advances main's row and mirrors it: the epoch goes on
    // from the store's, never back to main's older value.
    try db.putVector("v", "b", .{ .f32 = &.{ 3, 4 } });
    try std.testing.expectEqual(cwal_epoch + 1, try storeEpoch(&db));
    try std.testing.expectEqual(@as(i64, @intCast(cwal_epoch + 1)), try mainBindingEpoch(&db));
}

test "create and convert beside the WAL or journal of a deleted database take nothing from it (#687)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "delete", "wal" }) |mode| for ([_]enum { create, create_plain, convert }{ .create, .create_plain, .convert }) |how| {
        errdefer std.debug.print("{s} {t}\n", .{ mode, how });
        const protocol: Database.CommitProtocol = if (how == .create_plain) .plain_wal else .cwal;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        var app_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const app = try testingDbPath(&app_buffer, tmp.sub_path[0..], "app.db");
        {
            var raw = try sqlite.Database.open(app);
            defer raw.deinit();
            try raw.exec("create table t(x)");
        }
        const path = try testingDbPath(&buffer, tmp.sub_path[0..], "new.zova");
        const suffix = if (std.mem.eql(u8, mode, "wal")) "-wal" else "-journal";
        {
            // A database whose last commits are only in its WAL, or whose
            // open transaction a journal would undo.
            var sql: [64]u8 = undefined;
            var old = try sqlite.Database.open(path);
            defer old.deinit();
            try old.exec(try std.fmt.bufPrintSentinel(&sql, "pragma journal_mode = {s}", .{mode}, 0));
            try old.exec("create table old(x); insert into old values (zeroblob(9000)); pragma cache_size = 1; begin; update old set x = randomblob(900000)");
            var name: [32]u8 = undefined;
            try tmp.dir.copyFile(try std.fmt.bufPrint(&name, "new.zova{s}", .{suffix}), tmp.dir, "kept", std.testing.io, .{});
        }
        try tmp.dir.deleteFile(std.testing.io, "new.zova");
        var name: [32]u8 = undefined;
        const left = try std.fmt.bufPrint(&name, "new.zova{s}", .{suffix});
        try tmp.dir.rename("kept", tmp.dir, left, std.testing.io);
        try std.testing.expect((try tmp.dir.statFile(std.testing.io, left, .{})).size > 1024);

        if (how == .convert) try zova.convertSqliteToZova(app, path);
        var db = if (how == .convert) try Database.open(path) else try Database.createWithOptions(path, .{ .commit_protocol = protocol });
        defer db.deinit();
        try std.testing.expectEqual(protocol, db.commitProtocol());
        var stmt = try db.prepare("select (select count(*) from sqlite_schema where name = 'old'), (select quick_check from pragma_quick_check)");
        defer stmt.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(0));
        try std.testing.expectEqualStrings("ok", stmt.columnText(1));
    };
}

test "create, backup and convert work with the longest file names (#687)" {
    if (!cwal_set.available or @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 255 bytes, less the longest name a CWAL set adds to it.
    const longest = 255 - "-cwal-mgate".len;
    var buffers: [4][std.fs.max_path_bytes]u8 = undefined;
    const source = try testingDbPath(&buffers[0], tmp.sub_path[0..], "app.db");
    {
        var raw = try sqlite.Database.open(source);
        defer raw.deinit();
        try raw.exec("create table t(x)");
    }
    var paths: [3][:0]const u8 = undefined;
    for (&paths, buffers[1..], "ghi") |*path, *buffer, letter| {
        var name: [longest]u8 = @splat(letter);
        @memcpy(name[longest - ".zova".len ..], ".zova");
        path.* = try testingDbPath(buffer, tmp.sub_path[0..], &name);
    }
    {
        var db = try Database.create(paths[0]);
        defer db.deinit();
        try db.exec("create table t(x)");
        try db.backupTo(paths[1], .{});
    }
    try zova.convertSqliteToZova(source, paths[2]);
    for (paths) |path| {
        var db = try Database.open(path);
        defer db.deinit();
        try std.testing.expectEqual(Database.CommitProtocol.cwal, db.commitProtocol());
        try db.exec("insert into t values (1)");
    }
}

test "a checkpoint names a query that an ended transaction left open (#702)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |set| {
        for ([_][:0]const u8{ "commit", "rollback" }) |end| {
            errdefer std.debug.print("#702: a set {}, after {s}\n", .{ set, end });
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var paths: Paths = .{};
            try paths.init(&tmp);
            if (set) try createCwalSet(&paths) else {
                var created = try Database.create(paths.main);
                defer created.deinit();
                try created.exec("create table t(x)");
            }
            var db = try Database.open(paths.main);
            defer db.deinit();
            var other = try Database.open(paths.main);
            defer other.deinit();
            try db.exec("insert into t values (1), (2); create temp table kept(x); insert into kept values (1), (2)");
            {
                try db.exec("begin");
                var query = try db.prepare("select x from t order by rowid");
                defer query.deinit();
                try std.testing.expectEqual(.row, try query.step());
                try db.exec(end);
                for ([_]bool{ false, true }) |committed| {
                    if (committed) try other.exec("insert into t values (3)");
                    inline for (std.meta.tags(zova.CheckpointMode)) |mode| {
                        try std.testing.expectError(error.ObjectTransactionActive, db.checkpoint(mode));
                        try std.testing.expectEqualStrings("zova: this call cannot run while a query is running on this handle; reset or finish it first", zova.takeErrorDetail(error.ObjectTransactionActive) orelse "");
                    }
                }
                // The query goes on, at its own commit.
                try std.testing.expectEqual(.row, try query.step());
                try std.testing.expectEqual(@as(i64, 2), query.columnInt64(0));
                try std.testing.expectEqual(.done, try query.step());
            }
            {
                // So does any query, one of a TEMP table too: SQLite then
                // keeps the read of each file that the transaction read.
                try db.exec("begin");
                try std.testing.expectEqual(@as(i64, 3), try queryCount(&db, "select count(*) from t"));
                var temp = try db.prepare("select x from kept");
                defer temp.deinit();
                try std.testing.expectEqual(.row, try temp.step());
                try db.exec(end);
                try std.testing.expectError(error.ObjectTransactionActive, db.checkpoint(.passive));
                try std.testing.expectEqual(.row, try temp.step());
            }
            const done = try db.checkpoint(.truncate);
            try std.testing.expectEqual(@as(usize, if (set) 2 else 1), done.count);
            for (done.entries[0..done.count]) |entry| try std.testing.expect(!entry.busy);
            try std.testing.expectEqual(@as(i64, 3), try queryCount(&db, "select count(*) from t"));
        }
    }
}
