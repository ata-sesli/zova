//! Shared test helpers for Zova implementation tests.

const std = @import("std");
const cwal_set = @import("database/cwal_set.zig");
const fastcdc = @import("object_fastcdc.zig");
const object = @import("object.zig");
const sqlite = @import("sqlite.zig");
const vector = @import("vector.zig");

/// Counts the statements on Zova's tables that SQLite had to prepare a second
/// time, for example because it estimates the rows again for a bound value.
pub const PreparedAgain = struct {
    count: usize = 0,

    pub fn install(self: *PreparedAgain, db: *sqlite.Database) void {
        _ = sqlite.c.sqlite3_trace_v2(db.handle, sqlite.c.SQLITE_TRACE_PROFILE, callback, self);
    }

    pub fn remove(_: *PreparedAgain, db: *sqlite.Database) void {
        _ = sqlite.c.sqlite3_trace_v2(db.handle, 0, null, null);
    }

    pub fn expectNone(self: *const PreparedAgain) !void {
        try std.testing.expectEqual(0, self.count);
    }

    fn callback(_: c_uint, context: ?*anyopaque, statement: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        const self: *PreparedAgain = @ptrCast(@alignCast(context.?));
        const handle: *sqlite.c.sqlite3_stmt = @ptrCast(@alignCast(statement.?));
        if (sqlite.c.sqlite3_stmt_status(handle, sqlite.c.SQLITE_STMTSTATUS_REPREPARE, 1) == 0) return 0;
        const sql = std.mem.span(sqlite.c.sqlite3_sql(handle) orelse return 0);
        if (std.mem.indexOf(u8, sql, "_zova_") == null) return 0;
        self.count += 1;
        return 0;
    }
};

const plain_members_max = 1 + @import("database/types.zig").max_bound_store_slot;

/// The members of a closed set, attached to one plain SQLite connection.
const PlainSet = struct {
    db: sqlite.Database,
    schemas: [plain_members_max][:0]const u8 = undefined,
    names: [plain_members_max][64]u8 = undefined,
    kinds: [plain_members_max][32]u8 = undefined,
    count: usize = 0,

    fn open(self: *PlainSet, main: [:0]const u8) !void {
        self.* = .{ .db = try .open(main) };
        errdefer self.db.deinit();
        self.schemas[0] = "main";
        self.count = 1;
        while (true) : (self.count += 1) {
            var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const path = path: {
                if (!try self.hasStores()) return;
                var stmt = try self.db.prepare("select path, role, slot from main._zova_bound_stores order by slot limit 1 offset ?1");
                defer stmt.deinit();
                try stmt.bindInt64(1, @intCast(self.count - 1));
                if (try stmt.step() != .row) return;
                const role = stmt.columnText(1);
                _ = try std.fmt.bufPrintSentinel(&self.kinds[self.count], "{s}", .{role[0 .. role.len - "_store".len]}, 0);
                self.schemas[self.count] = try std.fmt.bufPrintSentinel(&self.names[self.count], "store_{d}", .{stmt.columnInt64(2)}, 0);
                break :path try std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{stmt.columnText(0)}, 0);
            };
            try self.db.attachDatabase(path, self.schemas[self.count]);
        }
    }

    fn hasStores(self: *PlainSet) !bool {
        var stmt = try self.db.prepare("select 1 from main.sqlite_schema where name = '_zova_bound_stores'");
        defer stmt.deinit();
        return try stmt.step() == .row;
    }

    fn exec(self: *PlainSet, comptime fmt: []const u8, args: anytype) !void {
        var buffer: [512]u8 = undefined;
        try self.db.exec(try std.fmt.bufPrintSentinel(&buffer, fmt, args, 0));
    }

    fn checkpoint(self: *PlainSet) !void {
        for (self.schemas[0..self.count]) |schema| {
            const result = try self.db.walCheckpoint(schema, .truncate);
            try std.testing.expect(!result.busy and result.log_frames == 0);
        }
    }

    /// What is only in a WAL stays there.
    fn keepWal(self: *PlainSet) void {
        _ = sqlite.c.sqlite3_db_config(self.db.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    }
};

/// How far 2.0.0-alpha.1's switch from CWAL to plain WAL got.
pub const PlainState = enum {
    /// Its commit, which clears the header flag, is only in main's WAL.
    flag_in_wal,
    /// The members still have their marker tables.
    markers_left,
    done,
};

/// Turn the closed CWAL set at `main` into the plain-WAL set that Zova 1.6
/// and 2.0.0-alpha.1 made, which this release only migrates (#687).
pub fn testingMakePlain(main: [:0]const u8, state: PlainState) !void {
    // The set was closed just now.
    try testingNextFileTime();
    var set: PlainSet = undefined;
    try set.open(main);
    defer set.db.deinit();
    // Plain WAL kept each store's epoch in main's binding row too.
    for (set.schemas[1..set.count], set.kinds[1..set.count]) |schema, *kind| {
        try set.exec("update main._zova_bound_stores set epoch = (select value from {s}._zova_meta where key = '{s}_epoch') where slot = {s}", .{ schema, std.mem.sliceTo(kind, 0), schema["store_".len..] });
    }
    try set.checkpoint();
    if (state == .flag_in_wal) set.keepWal();
    try set.db.exec("pragma main.application_id = 0");
    if (state == .flag_in_wal) return;
    try set.checkpoint();
    if (state == .markers_left) return;
    try @import("database/commit_protocol.zig").removeLeftovers(&set.db, set.schemas[0..set.count]);
}

/// Run alpha.1's switch to CWAL on the closed plain-WAL set at `main`, up to
/// `stop`, or to its end. A crash point stops it as well.
pub fn testingSwitchToCwal(main: [:0]const u8, stop: ?cwal_set.Step) !void {
    var set: PlainSet = undefined;
    try set.open(main);
    defer set.db.deinit();
    cwal_set.test_stop = stop;
    defer cwal_set.test_stop = null;
    const result = cwal_set.enable(&set.db, set.schemas[0..set.count]);
    if (stop != null) try std.testing.expectError(error.Interrupt, result) else try result;
}

pub fn testingDbPath(buffer: []u8, sub_path: []const u8, filename: []const u8) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buffer, ".zig-cache/tmp/{s}/{s}", .{ sub_path, filename }, 0);
}

/// Until a file that is written now gets a later time than one written before,
/// also where the times move only once per clock tick (Windows, 15.6 ms). A
/// test that writes the files of a closed set again at once could give main
/// the time that the set's close recorded and a store a later one, and that
/// store counts as changed by something other than Zova (#631).
pub fn testingNextFileTime() !void {
    try std.testing.io.sleep(.fromMilliseconds(20), .awake);
}

/// The modification time of the file at `path`.
pub fn testingFileTime(path: []const u8) !std.Io.Timestamp {
    return (try std.Io.Dir.cwd().statFile(std.testing.io, path, .{})).mtime;
}

/// Give the file at `path` the time it had before a test changed it. A closed
/// set refuses a store file that something other than Zova changed (#631); a
/// test of a later check must get past that.
pub fn testingSetFileTime(path: []const u8, time: std.Io.Timestamp) !void {
    const file = try std.Io.Dir.cwd().openFile(std.testing.io, path, .{ .mode = .read_write });
    defer file.close(std.testing.io);
    try file.setTimestamps(std.testing.io, .{ .modify_timestamp = .{ .new = time } });
}

/// Whether `path` starts with `prefix`; Windows writes a separator either way.
pub fn testingPathStartsWith(path: []const u8, prefix: []const u8) bool {
    if (path.len < prefix.len) return false;
    for (path[0..prefix.len], prefix) |a, b| {
        const same = a == b or (@import("builtin").os.tag == .windows and std.fs.path.isSep(a) and std.fs.path.isSep(b));
        if (!same) return false;
    }
    return true;
}

/// Whether `text` names the path `path`; Windows writes a separator either way.
pub fn testingNamesPath(text: []const u8, path: []const u8) bool {
    for (0..text.len) |at| if (testingPathStartsWith(text[at..], path)) return true;
    return false;
}

/// Make `link` lead to the directory `target`: a junction on Windows, where
/// a symbolic link needs a privilege. Both are absolute paths.
pub fn testingLinkDirectory(target: []const u8, link: []const u8) !void {
    const testing = std.testing;
    if (@import("builtin").os.tag != .windows) return std.Io.Dir.cwd().symLink(testing.io, target, link, .{ .is_directory = true });
    const result = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "cmd.exe", "/c", "mklink", "/J", link, target } });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    if (!std.meta.eql(result.term, .{ .exited = 0 })) {
        std.debug.print("mklink: {any}: {s}{s}\n", .{ result.term, result.stdout, result.stderr });
        return error.Unexpected;
    }
}

/// Allow or deny this process to write `path`: the file's bytes, or new
/// files in the directory.
pub fn testingChmod(path: []const u8, mode: u16) !void {
    if (comptime @import("builtin").os.tag == .windows) return denyWrites(path, mode & 0o200 == 0);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = try std.fmt.bufPrintSentinel(&buffer, "{s}", .{path}, 0);
    if (std.c.chmod(path_z.ptr, mode) != 0) return error.Unexpected;
}

/// Set or clear Windows' read-only attribute of the file `path`, or its
/// write permission elsewhere.
pub fn testingSetReadOnly(path: []const u8, on: bool) !void {
    if (comptime @import("builtin").os.tag != .windows) return testingChmod(path, if (on) 0o444 else 0o644);
    // std.Io of Zig 0.17 cannot. FILE_ATTRIBUTE_READONLY or _NORMAL.
    var wide: [std.os.windows.PATH_MAX_WIDE:0]u16 = undefined;
    wide[try std.unicode.wtf8ToWtf16Le(&wide, path)] = 0;
    if (SetFileAttributesW(&wide, if (on) 0x1 else 0x80) == 0) return error.Unexpected;
}

extern "kernel32" fn SetFileAttributesW([*:0]const u16, u32) callconv(.winapi) c_int;

/// Windows has no mode bits: deny everyone, administrators too, the right to
/// write data (a directory: to add a file) and to append, on `path` alone.
fn denyWrites(path: []const u8, deny: bool) !void {
    const everyone = "*S-1-1-0";
    const argv: []const []const u8 = if (deny)
        &.{ "icacls", path, "/deny", everyone ++ ":(WD,AD)" }
    else
        &.{ "icacls", path, "/remove:d", everyone };
    const result = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    if (!std.meta.eql(result.term, .{ .exited = 0 })) {
        std.debug.print("icacls {s}: {any}: {s}{s}\n", .{ path, result.term, result.stdout, result.stderr });
        return error.Unexpected;
    }
}

pub fn testingWriteMetadata(db: *sqlite.Database, magic: []const u8, version_value: []const u8) !void {
    try db.exec(
        \\create table _zova_meta (
        \\  key text primary key,
        \\  value text not null
        \\);
    );

    var insert = try db.prepare("insert into _zova_meta (key, value) values (?, ?)");
    defer insert.deinit();

    try insert.bindText(1, "magic");
    try insert.bindText(2, magic);
    try std.testing.expectEqual(sqlite.Step.done, try insert.step());

    try insert.reset();
    try insert.clearBindings();

    try insert.bindText(1, "format_version");
    try insert.bindText(2, version_value);
    try std.testing.expectEqual(sqlite.Step.done, try insert.step());
}

pub fn testingExpectTableCount(db: *sqlite.Database, table_name: []const u8, expected: i64) !void {
    var count = try db.prepare(
        \\select count(*)
        \\from sqlite_master
        \\where type = 'table' and name = ?
    );
    defer count.deinit();

    try count.bindText(1, table_name);
    try std.testing.expectEqual(sqlite.Step.row, try count.step());
    try std.testing.expectEqual(expected, count.columnInt64(0));
}

/// Put every attached member of `db`'s set in WAL mode with SQL pragmas, as
/// a plain-WAL set before 2.0 creates one itself (#293). Returns the number
/// of members, which must all report WAL afterwards.
pub fn testingUseWal(db: anytype) !usize {
    return testingUseJournal(db, "wal");
}

/// Switch every attached schema to the rollback journal; returns how many.
/// A plain database is created in WAL mode (#293), so a test of the rollback
/// journal asks for it.
pub fn testingUseRollback(db: anytype) !usize {
    return testingUseJournal(db, "delete");
}

fn testingUseJournal(db: anytype, comptime mode: []const u8) !usize {
    var names: [4][32]u8 = undefined;
    var lens: [4]usize = undefined;
    var count: usize = 0;
    {
        var list = try db.prepare("pragma database_list");
        defer list.deinit();
        while (try list.step() == .row) {
            const name = list.columnText(1);
            if (std.mem.eql(u8, name, "temp")) continue;
            @memcpy(names[count][0..name.len], name);
            lens[count] = name.len;
            count += 1;
        }
    }
    for (names[0..count], lens[0..count]) |*name, len| {
        var sql_buffer: [80]u8 = undefined;
        const sql = try std.fmt.bufPrintSentinel(&sql_buffer, "pragma \"{s}\".journal_mode=" ++ mode, .{name[0..len]}, 0);
        var stmt = try db.prepare(sql);
        defer stmt.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
        try std.testing.expectEqualStrings(mode, stmt.columnText(0));
    }
    return count;
}

/// Whether SQLite reports WAL mode for one attached schema of `db`.
pub fn testingIsWal(db: anytype, schema: []const u8) !bool {
    var sql_buffer: [80]u8 = undefined;
    const sql = try std.fmt.bufPrintSentinel(&sql_buffer, "pragma \"{s}\".journal_mode", .{schema}, 0);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    return std.ascii.eqlIgnoreCase(stmt.columnText(0), "wal");
}

pub fn testingCount(db: anytype, sql: [:0]const u8) !i64 {
    var count = try db.prepare(sql);
    defer count.deinit();

    try std.testing.expectEqual(sqlite.Step.row, try count.step());
    return count.columnInt64(0);
}

pub fn testingObjectManifestCount(db: anytype, id: object.ObjectId) !i64 {
    var count = try db.prepare("select count(*) from _zova_object_chunks where object_id = ?");
    defer count.deinit();

    try count.bindBlob(1, &id);
    try std.testing.expectEqual(sqlite.Step.row, try count.step());
    return count.columnInt64(0);
}

pub fn testingSharedChunkCount(db: anytype, left_id: object.ObjectId, right_id: object.ObjectId) !i64 {
    var count = try db.prepare(
        \\select count(*)
        \\from _zova_object_chunks left_chunks
        \\join _zova_object_chunks right_chunks
        \\  on right_chunks.chunk_hash = left_chunks.chunk_hash
        \\where left_chunks.object_id = ?
        \\  and right_chunks.object_id = ?
    );
    defer count.deinit();

    try count.bindBlob(1, &left_id);
    try count.bindBlob(2, &right_id);
    try std.testing.expectEqual(sqlite.Step.row, try count.step());
    return count.columnInt64(0);
}

pub fn testingExpectObjectMissing(db: anytype, id: object.ObjectId) !void {
    try std.testing.expect(!try db.hasObject(id));
    try std.testing.expectError(error.ObjectNotFound, db.objectSize(id));
    try std.testing.expectError(error.ObjectNotFound, db.objectChunkCount(id));
    try std.testing.expectError(error.ObjectNotFound, db.getObject(std.testing.allocator, id));
}

pub fn testingQuickCheckOk(db: anytype) !void {
    var stmt = try db.prepare("pragma quick_check");
    defer stmt.deinit();

    try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    try std.testing.expectEqualStrings("ok", stmt.columnText(0));
    try std.testing.expectEqual(sqlite.Step.done, try stmt.step());
}

pub fn testingIntegrityCheckOk(db: anytype) !void {
    var stmt = try db.prepare("pragma integrity_check");
    defer stmt.deinit();

    try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    try std.testing.expectEqualStrings("ok", stmt.columnText(0));
    try std.testing.expectEqual(sqlite.Step.done, try stmt.step());
}

pub fn testingPutLooseManifest(allocator: std.mem.Allocator, db: anytype, bytes: []const u8) ![]object.ObjectChunk {
    var chunks: std.ArrayList(object.ObjectChunk) = .empty;
    errdefer chunks.deinit(allocator);

    var offset: usize = 0;
    var index: u64 = 0;
    while (offset < bytes.len) {
        const chunk_len = fastcdc.cut(bytes[offset..]);
        const chunk_bytes = bytes[offset .. offset + chunk_len];
        const hash = object.objectChunkId(chunk_bytes);
        try db.putObjectChunk(hash, chunk_bytes);
        try chunks.append(allocator, .{
            .index = index,
            .hash = hash,
            .offset = @intCast(offset),
            .size_bytes = @intCast(chunk_len),
        });
        offset += chunk_len;
        index += 1;
    }

    return try chunks.toOwnedSlice(allocator);
}

pub fn testingStreamObject(db: anytype, bytes: []const u8, pieces: []const usize) !object.ObjectId {
    var writer = try db.objectWriter(std.testing.allocator);
    defer writer.deinit();

    var offset: usize = 0;
    var piece_index: usize = 0;
    while (offset < bytes.len) {
        const requested = if (pieces.len == 0) bytes.len else pieces[piece_index % pieces.len];
        std.debug.assert(requested > 0);
        const len = @min(requested, bytes.len - offset);
        try writer.write(bytes[offset .. offset + len]);
        offset += len;
        piece_index += 1;
    }

    return try writer.finish();
}

pub const TestingTrackingAllocator = struct {
    backing: std.mem.Allocator,
    largest_request: usize = 0,

    pub fn allocator(self: *TestingTrackingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn record(self: *TestingTrackingAllocator, len: usize) void {
        self.largest_request = @max(self.largest_request, len);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TestingTrackingAllocator = @ptrCast(@alignCast(ctx));
        self.record(len);
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *TestingTrackingAllocator = @ptrCast(@alignCast(ctx));
        self.record(new_len);
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *TestingTrackingAllocator = @ptrCast(@alignCast(ctx));
        self.record(new_len);
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *TestingTrackingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

pub fn testingExpectObjectBytes(db: anytype, id: object.ObjectId, expected: []const u8) !void {
    var stored = try db.getObject(std.testing.allocator, id);
    defer stored.deinit(std.testing.allocator);

    try std.testing.expectEqualSlices(u8, &id, &stored.id);
    try std.testing.expectEqualSlices(u8, expected, stored.bytes);
}

pub fn testingExpectManifestsEqual(left: object.ObjectManifest, right: object.ObjectManifest) !void {
    try std.testing.expectEqualSlices(u8, &left.object_id, &right.object_id);
    try std.testing.expectEqual(left.size_bytes, right.size_bytes);
    try std.testing.expectEqual(left.chunk_count, right.chunk_count);
    try std.testing.expectEqualStrings(left.chunker, right.chunker);
    try std.testing.expectEqual(left.chunks.len, right.chunks.len);

    for (left.chunks, right.chunks) |left_chunk, right_chunk| {
        try std.testing.expectEqual(left_chunk.index, right_chunk.index);
        try std.testing.expectEqualSlices(u8, &left_chunk.hash, &right_chunk.hash);
        try std.testing.expectEqual(left_chunk.offset, right_chunk.offset);
        try std.testing.expectEqual(left_chunk.size_bytes, right_chunk.size_bytes);
    }
}

pub fn expectSearchIds(results: *const vector.VectorSearchResults, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, results.items.len);
    for (expected, 0..) |expected_id, index| {
        try std.testing.expectEqualStrings(expected_id, results.items[index].id);
    }
}

/// Aggregates over `column` of a join `from` that searches a virtual table
/// once per row of `q` keep the text of an earlier search (#674): they return
/// what the same query returns over a copy that SQLite made.
pub fn expectAggregatesKeepText(db: anytype, comptime column: []const u8, comptime from: []const u8, largest: []const u8) !void {
    inline for ([_][]const u8{ "select max({s})", "select min({s})", "select {s}, min(q.id)", "select {s}, max(q.id)" }, 0..) |select, i| {
        var copied = try db.prepare(std.fmt.comptimePrint(select ++ " from {s}", .{ column ++ " || ''", from }));
        defer copied.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try copied.step());
        var direct = try db.prepare(std.fmt.comptimePrint(select ++ " from {s}", .{ column, from }));
        defer direct.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try direct.step());
        try std.testing.expectEqualStrings(copied.columnText(0), direct.columnText(0));
        if (i == 0) try std.testing.expectEqualStrings(largest, direct.columnText(0));
    }
}

pub fn expectSqlPrepareOrStepError(db: anytype, sql: [:0]const u8) !void {
    var stmt = db.prepare(sql) catch return;
    defer stmt.deinit();

    _ = stmt.step() catch return;
    try std.testing.expect(false);
}

/// Whether the error detail `detail` has `part`. On Windows a detail has the
/// full path with `\`, and the tests' paths have `/`: both count as the same.
pub fn testingDetailHas(detail: []const u8, part: []const u8) bool {
    if (@import("builtin").os.tag != .windows) return std.mem.indexOf(u8, detail, part) != null;
    if (part.len > detail.len) return false;
    next: for (0..detail.len - part.len + 1) |at| {
        for (detail[at..][0..part.len], part) |a, b| {
            if ((if (a == '\\') '/' else a) != (if (b == '\\') '/' else b)) continue :next;
        }
        return true;
    }
    return false;
}
