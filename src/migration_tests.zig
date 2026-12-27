//! Storage-format migration registry and per-file step tests.
//!
//! Covers the sequential adjacent migration registry and the exact
//! format 9 -> 10 -> ... -> 14 transformations over genuine fixtures:
//! successful transforms reopen as valid current-format databases, refusals
//! leave sources byte-identical, and schema failures roll back completely so
//! the recorded format version never advances.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const test_support = @import("zova_test_support.zig");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");

const Database = zova.Database;

const fixture_dir = "tests/fixtures";

test "migration hard-link publication preserves unicode paths and abort ownership" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const Publication = @import("database/migration_publication.zig").Publication;
    for ([_]bool{ false, true }) |committed| {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const destination = try test_support.testingDbPath(&path_buffer, &tmp.sub_path, if (committed) "published-ş.zova" else "aborted-ş.zova");
        {
            var publication = try Publication.init(std.testing.allocator, destination);
            defer publication.deinit();
            try publication.reserve(0, destination);
            const staged = try publication.stage(0);
            defer std.testing.allocator.free(staged);
            try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = staged, .data = "test payload" });
            try publication.publish(0);
            const staged_stat = try std.Io.Dir.cwd().statFile(io(), staged, .{});
            const final_stat = try std.Io.Dir.cwd().statFile(io(), destination, .{});
            try std.testing.expectEqual(staged_stat.inode, final_stat.inode);
            try std.testing.expect(final_stat.nlink >= 2);
            // Publishing again must not replace the now-published file.
            try std.testing.expectError(error.DestinationExists, publication.publish(0));
            publication.committed = committed;
        }
        if (committed) {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io(), destination, std.testing.allocator, .limited(64));
            defer std.testing.allocator.free(bytes);
            try std.testing.expectEqualStrings("test payload", bytes);
        } else {
            try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io(), destination, .{}));
        }
    }
}

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn fileSha256(path: []const u8) ![32]u8 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io(), path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

fn lowerHexAlloc(bytes: []const u8) ![]u8 {
    const digits = "0123456789abcdef";
    const out = try std.testing.allocator.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |byte, index| {
        out[index * 2] = digits[@intCast(byte >> 4)];
        out[index * 2 + 1] = digits[@intCast(byte & 0x0f)];
    }
    return out;
}

fn copyFixture(tmp_sub_path: []const u8, index: usize, name: []const u8) ![:0]const u8 {
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try std.fmt.bufPrintSentinel(&source_buffer, "{s}/{s}", .{ fixture_dir, name }, 0);

    var copy_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const copy_path = try std.fmt.bufPrintSentinel(&copy_buffer, ".zig-cache/tmp/{s}/migration-{d}-{s}", .{ tmp_sub_path, index, name }, 0);

    try std.Io.Dir.cwd().copyFile(source_path, std.Io.Dir.cwd(), copy_path, io(), .{});
    return try std.testing.allocator.dupeSentinel(u8, copy_path, 0);
}

fn scalarCount(db: *sqlite.Database, sql: [:0]const u8) !i64 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    return stmt.columnInt64(0);
}

fn scalarTextAlloc(db: *sqlite.Database, sql: [:0]const u8) ![]u8 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    return std.testing.allocator.dupe(u8, stmt.columnText(0));
}

fn expectScalarTextRaw(db: *sqlite.Database, sql: [:0]const u8, expected: []const u8) !void {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    try std.testing.expectEqualStrings(expected, stmt.columnText(0));
}

test "migration registry only registers adjacent steps with exact version pairs" {
    for (&zova.migration_steps) |*step| {
        try std.testing.expectEqual(step.from_version + 1, step.to_version);
        try std.testing.expect(zova.findMigrationStep(step.from_version, step.to_version) != null);
    }

    // Exact pair matching: no skipping, no catch-all.
    try std.testing.expect(zova.findMigrationStep(9, 10) != null);
    try std.testing.expect(zova.findMigrationStep(10, 11) != null);
    try std.testing.expect(zova.findMigrationStep(8, 10) == null);
    try std.testing.expect(zova.findMigrationStep(8, 9) == null);
    try std.testing.expect(zova.findMigrationStep(9, 11) == null);
    try std.testing.expect(zova.findMigrationStep(11, 12) != null);
    try std.testing.expect(zova.findMigrationStep(12, 13) != null);
    try std.testing.expect(zova.findMigrationStep(13, 14) != null);
    try std.testing.expect(zova.findMigrationStep(9, 9) == null);
    try std.testing.expect(zova.findMigrationStep(7, 8) == null);
}

test "genuine format11 migration preserves vector rows keys and database identity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try copyFixture(&tmp.sub_path, 136, "format-11.zova");
    defer std.testing.allocator.free(path);
    var raw = try sqlite.Database.open(path);
    var raw_open = true;
    defer if (raw_open) raw.deinit();
    const before = try scalarCount(&raw, "select sum(vector_key*17+collection_key*31+length(\"values\")) from _zova_vectors");
    var identity_stmt = try raw.prepare("select value from _zova_meta where key='database_id'");
    _ = try identity_stmt.step();
    const identity = try std.testing.allocator.dupe(u8, identity_stmt.columnText(0));
    defer std.testing.allocator.free(identity);
    identity_stmt.deinit();
    try std.testing.expectError(error.MigrationRequired, Database.open(path));
    try std.testing.expectEqual(@as(u32, 12), try zova.runMigrationStep(&raw));
    try std.testing.expectEqual(before, try scalarCount(&raw, "select sum(vector_key*17+collection_key*31+length(\"values\")) from _zova_vectors"));
    try expectScalarTextRaw(&raw, "select value from _zova_meta where key='database_id'", identity);
    try std.testing.expectEqual(@as(i64, 0), try scalarCount(&raw, "select count(*) from _zova_vector_changes"));
    try std.testing.expectEqual(try scalarCount(&raw, "select count(*) from _zova_vector_collections"), try scalarCount(&raw, "select count(*) from _zova_vector_sources where revision=0 and token=incarnation"));
    try std.testing.expectEqual(@as(u32, 13), try zova.runMigrationStep(&raw));
    try std.testing.expectEqual(@as(u32, 14), try zova.runMigrationStep(&raw));
    try std.testing.expectEqual(@as(u32, 15), try zova.runMigrationStep(&raw));
    try std.testing.expectEqual(@as(u32, 16), try zova.runMigrationStep(&raw));
    // As migration finishes its output: WAL mode, then the commit protocol.
    try finishStaged(&raw);
    raw.deinit();
    raw_open = false;
    var opened = try Database.open(path);
    defer opened.deinit();
}

test "format11 journal migration rolls back schema and identities on a mid-step SQL fault" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try copyFixture(&tmp.sub_path, 137, "format-11.zova");
    defer std.testing.allocator.free(path);
    const before = try fileSha256(path);
    {
        var raw = try sqlite.Database.open(path);
        defer raw.deinit();
        const deny = struct {
            fn call(_: ?*anyopaque, action: c_int, first: [*c]const u8, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8) callconv(.c) c_int {
                if (action == sqlite.c.SQLITE_CREATE_TRIGGER and first != null and std.mem.eql(u8, std.mem.span(first), "_zova_vector_change_insert")) return sqlite.c.SQLITE_DENY;
                return sqlite.c.SQLITE_OK;
            }
        }.call;
        try raw.setAuthorizer(deny, null);
        try std.testing.expectError(error.SqliteError, zova.runMigrationStep(&raw));
        try raw.setAuthorizer(null, null);
        try expectScalarTextRaw(&raw, "select value from _zova_meta where key='format_version'", "11");
        try std.testing.expectEqual(@as(i64, 0), try scalarCount(&raw, "select count(*) from sqlite_schema where name in ('_zova_vector_sources','_zova_vector_changes')"));
    }
    try std.testing.expectEqualSlices(u8, &before, &(try fileSha256(path)));
}

fn expectChunkIndexRaw(db: *sqlite.Database, expected: bool) !void {
    const count = try scalarCount(db, "select count(*) from sqlite_schema where type='index' and name='_zova_object_chunks_chunk_hash_idx' and tbl_name='_zova_object_chunks'");
    try std.testing.expectEqual(@as(i64, if (expected) 1 else 0), count);
}

test "genuine format12 migration adds the chunk-reference index and keeps auto_vacuum" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try copyFixture(&tmp.sub_path, 138, "format-12.zova");
    defer std.testing.allocator.free(path);
    var raw = try sqlite.Database.open(path);
    var raw_open = true;
    defer if (raw_open) raw.deinit();
    const manifest_rows = try scalarCount(&raw, "select count(*) from _zova_object_chunks");
    try std.testing.expectEqual(@as(i64, 0), try scalarCount(&raw, "pragma auto_vacuum"));
    try expectChunkIndexRaw(&raw, false);
    try std.testing.expectError(error.MigrationRequired, Database.open(path));

    try std.testing.expectEqual(@as(u32, 13), try zova.runMigrationStep(&raw));
    try expectChunkIndexRaw(&raw, true);
    try std.testing.expectEqual(manifest_rows, try scalarCount(&raw, "select count(*) from _zova_object_chunks"));
    try std.testing.expectEqual(@as(i64, 0), try scalarCount(&raw, "pragma auto_vacuum"));
    try std.testing.expectEqual(@as(u32, 14), try zova.runMigrationStep(&raw));
    try std.testing.expectEqual(@as(u32, 15), try zova.runMigrationStep(&raw));
    try std.testing.expectEqual(@as(u32, 16), try zova.runMigrationStep(&raw));
    // As migration finishes its output: WAL mode, then the commit protocol.
    try finishStaged(&raw);
    raw.deinit();
    raw_open = false;
    var opened = try Database.open(path);
    defer opened.deinit();
}

test "format12 migration rolls back when the index cannot be created" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try copyFixture(&tmp.sub_path, 139, "format-12.zova");
    defer std.testing.allocator.free(path);
    const before = try fileSha256(path);
    {
        var raw = try sqlite.Database.open(path);
        defer raw.deinit();
        const deny = struct {
            fn call(_: ?*anyopaque, action: c_int, first: [*c]const u8, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8) callconv(.c) c_int {
                if (action == sqlite.c.SQLITE_CREATE_INDEX and first != null and std.mem.eql(u8, std.mem.span(first), "_zova_object_chunks_chunk_hash_idx")) return sqlite.c.SQLITE_DENY;
                return sqlite.c.SQLITE_OK;
            }
        }.call;
        try raw.setAuthorizer(deny, null);
        try std.testing.expectError(error.SqliteError, zova.runMigrationStep(&raw));
        try raw.setAuthorizer(null, null);
        try expectScalarTextRaw(&raw, "select value from _zova_meta where key='format_version'", "12");
        try expectChunkIndexRaw(&raw, false);
    }
    try std.testing.expectEqualSlices(u8, &before, &(try fileSha256(path)));
}

test "format12 source that already carries the chunk-reference index fails preflight" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try copyFixture(&tmp.sub_path, 140, "empty-main-format-12.zova");
    defer std.testing.allocator.free(path);
    var raw = try sqlite.Database.open(path);
    defer raw.deinit();
    try raw.exec(@import("object.zig").object_chunks_chunk_hash_index_sql);
    try std.testing.expectError(error.NotZovaDatabase, zova.runMigrationStep(&raw));
    try expectScalarTextRaw(&raw, "select value from _zova_meta where key='format_version'", "12");
}

test "migrateDatabase adds the index to every member of a format-12 bound set" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const set_dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/migrate-bound-12", .{tmp.sub_path[0..]});
    try std.Io.Dir.cwd().createDirPath(io(), set_dir);

    const members = [_][]const u8{
        "bound-main-format-12.zova",
        "bound-main-format-12.objects.zova",
        "bound-main-format-12.vectors.zova",
        "bound-main-format-12.graphs.zova",
    };
    var hashes_before: [members.len][32]u8 = undefined;
    inline for (members) |name| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        try copyFixtureInto(member_path, name);
    }

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_main = try std.fmt.bufPrintSentinel(&source_buffer, "{s}/bound-main-format-12.zova", .{set_dir}, 0);
    {
        // Relocate the bare sibling names to this directory, as the format-9
        // bound-set test does.
        var raw = try sqlite.Database.open(source_main);
        defer raw.deinit();
        inline for (.{
            .{ .role = "object_store", .suffix = "objects" },
            .{ .role = "vector_store", .suffix = "vectors" },
            .{ .role = "graph_store", .suffix = "graphs" },
        }) |entry| {
            var update = try raw.prepare("update _zova_bound_stores set path = ?1 where role = ?2");
            defer update.deinit();
            var sibling_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const sibling = try std.fmt.bufPrintSentinel(&sibling_buffer, "{s}/bound-main-format-12.{s}.zova", .{ set_dir, entry.suffix }, 0);
            try update.bindText(1, sibling);
            try update.bindText(2, entry.role);
            _ = try update.step();
        }
    }
    inline for (members, 0..) |name, index| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        hashes_before[index] = try fileSha256(member_path);
    }

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_main = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/migrated-set.zova", .{set_dir}, 0);
    try zova.migrateDatabase(source_main, dest_main, .{});

    inline for (members, 0..) |name, index| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        try std.testing.expectEqualSlices(u8, &hashes_before[index], &(try fileSha256(member_path)));
    }

    inline for (.{ "migrated-set.zova", "migrated-set.objects.zova", "migrated-set.vectors.zova", "migrated-set.graphs.zova" }) |name| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        var raw = try sqlite.Database.open(member_path);
        defer raw.deinit();
        try expectChunkIndexRaw(&raw, true);
        try std.testing.expectEqual(@as(i64, 0), try scalarCount(&raw, "pragma auto_vacuum"));
        try expectScalarTextRaw(&raw, "select value from _zova_meta where key='format_version'", "16");
    }
    try expectMigratedSetParity(std.testing.allocator, dest_main, true);
}

/// Compare the stored `_zova_chunks` text with `create_sql` as SQLite stores
/// a newly created table: the leading keywords become `CREATE TABLE`.
fn expectChunksSchemaRaw(db: *sqlite.Database, comptime create_sql: []const u8) !void {
    const stored = "CREATE TABLE" ++ create_sql["create table".len..];
    var stmt = try db.prepare("select sql from sqlite_schema where type='table' and name='_zova_chunks'");
    defer stmt.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    try std.testing.expectEqualStrings(stored, stmt.columnText(0));
}

test "genuine format13 migration adds raw chunk encodings without rewriting chunk data" {
    const object_impl = @import("object.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try copyFixture(&tmp.sub_path, 141, "format-13.zova");
    defer std.testing.allocator.free(path);
    var raw = try sqlite.Database.open(path);
    var raw_open = true;
    defer if (raw_open) raw.deinit();
    const before_count = try scalarCount(&raw, "select count(*) from _zova_chunks");
    const before_digest = try scalarCount(&raw, "select sum(length(data) * 7 + unicode(substr(data, 1, 1)) * rowid) from _zova_chunks");
    try std.testing.expect(before_count > 0);
    try expectChunksSchemaRaw(&raw, object_impl.format13_chunks_schema_sql);
    try std.testing.expectError(error.MigrationRequired, Database.open(path));

    try std.testing.expectEqual(@as(u32, 14), try zova.runMigrationStep(&raw));
    try expectChunksSchemaRaw(&raw, object_impl.chunks_schema_sql);
    {
        // A newly created format-14 file stores the identical text.
        const fresh_path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/fresh-format-14.zova", .{tmp.sub_path[0..]}, 0);
        defer std.testing.allocator.free(fresh_path);
        var fresh = try Database.create(fresh_path);
        fresh.deinit();
        var fresh_raw = try sqlite.Database.open(fresh_path);
        defer fresh_raw.deinit();
        try expectChunksSchemaRaw(&fresh_raw, object_impl.chunks_schema_sql);
    }
    try std.testing.expectEqual(before_count, try scalarCount(&raw, "select count(*) from _zova_chunks where encoding = 0"));
    try std.testing.expectEqual(before_digest, try scalarCount(&raw, "select sum(length(data) * 7 + unicode(substr(data, 1, 1)) * rowid) from _zova_chunks"));
    try expectScalarTextRaw(&raw, "pragma integrity_check", "ok");
    // The relaxed CHECK is live on this connection and on new ones.
    try std.testing.expectError(error.Constraint, raw.exec("insert into _zova_chunks (chunk_hash, size_bytes, data, encoding) values (zeroblob(32), 4, x'01020304', 1)"));
    try std.testing.expectError(error.Constraint, raw.exec("insert into _zova_chunks (chunk_hash, size_bytes, data, encoding) values (zeroblob(32), 4, x'01', 2)"));

    try std.testing.expectEqual(@as(u32, 15), try zova.runMigrationStep(&raw));
    try std.testing.expectEqual(@as(u32, 16), try zova.runMigrationStep(&raw));
    // As migration finishes its output: WAL mode, then the commit protocol.
    try finishStaged(&raw);
    raw.deinit();
    raw_open = false;
    var opened = try Database.open(path);
    defer opened.deinit();
    {
        var ids = try opened.prepare("select object_id from _zova_objects");
        defer ids.deinit();
        var seen: usize = 0;
        while (try ids.step() == .row) : (seen += 1) {
            var id: zova.ObjectId = undefined;
            @memcpy(&id, ids.columnBlob(0)[0..32]);
            var object = try opened.getObject(std.testing.allocator, id);
            object.deinit(std.testing.allocator);
        }
        try std.testing.expectEqual(@as(usize, 3), seen);
    }

    // New writes may compress once the handle opts in.
    opened.setObjectCompression(.lz4);
    const phrase = "format 14 stores compressible chunks in lz4 form. ";
    var text: [phrase.len * 200]u8 = undefined;
    for (0..200) |index| @memcpy(text[index * phrase.len ..][0..phrase.len], phrase);
    const id = try opened.putObject(&text);
    var stored = try opened.getObject(std.testing.allocator, id);
    defer stored.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &text, stored.bytes);
    {
        var stmt = try opened.prepare("select count(*) from _zova_chunks where encoding = 1");
        defer stmt.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(0));
    }
}

test "format13 migration rolls back the column and schema text on a late fault" {
    const object_impl = @import("object.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try copyFixture(&tmp.sub_path, 142, "format-13.zova");
    defer std.testing.allocator.free(path);
    const before = try fileSha256(path);
    {
        var raw = try sqlite.Database.open(path);
        defer raw.deinit();
        // Deny the schema-version bump, which runs after the column was added
        // and the schema text was rewritten.
        const deny = struct {
            fn call(_: ?*anyopaque, action: c_int, first: [*c]const u8, second: [*c]const u8, _: [*c]const u8, _: [*c]const u8) callconv(.c) c_int {
                if (action == sqlite.c.SQLITE_PRAGMA and first != null and second != null and std.mem.eql(u8, std.mem.span(first), "schema_version")) return sqlite.c.SQLITE_DENY;
                return sqlite.c.SQLITE_OK;
            }
        }.call;
        try raw.setAuthorizer(deny, null);
        try std.testing.expectError(error.SqliteError, zova.runMigrationStep(&raw));
        try raw.setAuthorizer(null, null);
        try expectScalarTextRaw(&raw, "select value from _zova_meta where key='format_version'", "13");
        try expectChunksSchemaRaw(&raw, object_impl.format13_chunks_schema_sql);
        try std.testing.expectEqual(@as(i64, 0), try scalarCount(&raw, "select count(*) from pragma_table_info('_zova_chunks') where name = 'encoding'"));
        try expectScalarTextRaw(&raw, "pragma writable_schema", "0");
    }
    try std.testing.expectEqualSlices(u8, &before, &(try fileSha256(path)));
}

test "genuine format14 migration changes only the format version and adds no CWAL markers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "format-14.zova", "empty-main-format-14.zova" }, 0..) |name, index| {
        const path = try copyFixture(&tmp.sub_path, 150 + index, name);
        defer std.testing.allocator.free(path);
        var raw = try sqlite.Database.open(path);
        var raw_open = true;
        defer if (raw_open) raw.deinit();
        const schema_digest = "select group_concat(type || name || coalesce(sql, ''), '|') from (select * from sqlite_schema order by name)";
        const meta_digest = "select group_concat(key || '=' || value, '|') from (select * from _zova_meta where key <> 'format_version' order by key)";
        const schema_before = try scalarTextAlloc(&raw, schema_digest);
        defer std.testing.allocator.free(schema_before);
        const meta_before = try scalarTextAlloc(&raw, meta_digest);
        defer std.testing.allocator.free(meta_before);
        try std.testing.expectError(error.MigrationRequired, Database.open(path));

        try std.testing.expectEqual(@as(u32, 15), try zova.runMigrationStep(&raw));
        try expectScalarTextRaw(&raw, "select value from _zova_meta where key='format_version'", "15");
        try expectScalarTextRaw(&raw, schema_digest, schema_before);
        try expectScalarTextRaw(&raw, meta_digest, meta_before);
        try std.testing.expectEqual(@as(i64, 0), try scalarCount(&raw, "select count(*) from sqlite_schema where name = '_zova_cwal_marker'"));
        try std.testing.expectEqual(@as(i64, 0), try scalarCount(&raw, "select count(*) from _zova_meta where key = 'commit_protocol'"));
        try std.testing.expectEqual(@as(i64, 0), try scalarCount(&raw, "pragma application_id"));
        try std.testing.expectEqual(@as(u32, 16), try zova.runMigrationStep(&raw));
        // As migration finishes its output: WAL mode, then the commit protocol.
        try finishStaged(&raw);
        raw.deinit();
        raw_open = false;
        var db = try Database.open(path);
        db.deinit();
    }
}

test "genuine format15 migration of a single file changes only the format version" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "format-15.zova", "empty-main-format-15.zova" }, 0..) |name, index| {
        const path = try copyFixture(&tmp.sub_path, 160 + index, name);
        defer std.testing.allocator.free(path);
        var raw = try sqlite.Database.open(path);
        var raw_open = true;
        defer if (raw_open) raw.deinit();
        const schema_digest = "select group_concat(type || name || coalesce(sql, ''), '|') from (select * from sqlite_schema order by name)";
        const meta_digest = "select group_concat(key || '=' || value, '|') from (select * from _zova_meta where key <> 'format_version' order by key)";
        const schema_before = try scalarTextAlloc(&raw, schema_digest);
        defer std.testing.allocator.free(schema_before);
        const meta_before = try scalarTextAlloc(&raw, meta_digest);
        defer std.testing.allocator.free(meta_before);
        try std.testing.expectError(error.MigrationRequired, Database.open(path));

        try std.testing.expectEqual(@as(u32, 16), try zova.runMigrationStep(&raw));
        try expectScalarTextRaw(&raw, "select value from _zova_meta where key='format_version'", "16");
        try expectScalarTextRaw(&raw, schema_digest, schema_before);
        try expectScalarTextRaw(&raw, meta_digest, meta_before);
        // As migration finishes its output: WAL mode, then the commit protocol.
        try finishStaged(&raw);
        raw.deinit();
        raw_open = false;
        var db = try Database.open(path);
        db.deinit();
    }
}

test "format15 step rebuilds the binding table with default names, slots in kind order and each row's own epoch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try copyFixture(&tmp.sub_path, 162, "bound-main-format-15.zova");
    defer std.testing.allocator.free(path);
    var raw = try sqlite.Database.open(path);
    defer raw.deinit();
    const rows = "select group_concat(row, ',') from (select role || '|' || name || '|' || slot || '|' || epoch || '|' || path || '|' || store_id || '|' || bound_set_id || '|' || created_at_unix as row from _zova_bound_stores order by role)";
    const expected = try scalarTextAlloc(&raw,
        \\select group_concat(row, ',') from (
        \\  select role || '|default|' ||
        \\    case role when 'object_store' then 1 when 'vector_store' then 2 else 3 end || '|' ||
        \\    case role when 'object_store' then object_epoch when 'vector_store' then vector_epoch else graph_epoch end || '|' ||
        \\    path || '|' || store_id || '|' || bound_set_id || '|' || created_at_unix as row
        \\  from _zova_bound_stores order by role
        \\)
    );
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqual(@as(u32, 16), try zova.runMigrationStep(&raw));
    try expectScalarTextRaw(&raw, rows, expected);
    // The retained fixture's stores carry epochs 3, 6 and 9.
    try expectScalarTextRaw(&raw, "select group_concat(role || '=' || slot || '/' || epoch, ',') from (select * from _zova_bound_stores order by slot)", "object_store=1/3,vector_store=2/6,graph_store=3/9");
    try std.testing.expectEqual(@as(i64, 0), try scalarCount(&raw, "select count(*) from sqlite_schema where name = '_zova_bound_stores_format15'"));
    try @import("database/validation.zig").validateBoundStoreTable(&raw);
}

test "format15 step assigns slots in kind order over the roles present" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try copyFixture(&tmp.sub_path, 163, "bound-main-format-15.zova");
    defer std.testing.allocator.free(path);
    var raw = try sqlite.Database.open(path);
    defer raw.deinit();
    try raw.exec("delete from _zova_bound_stores where role = 'object_store'");
    try std.testing.expectEqual(@as(u32, 16), try zova.runMigrationStep(&raw));
    try expectScalarTextRaw(&raw, "select group_concat(role || '=' || slot, ',') from (select * from _zova_bound_stores order by slot)", "vector_store=1,graph_store=2");
}

test "format15 step rolls back when a row lacks its own epoch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try copyFixture(&tmp.sub_path, 164, "bound-main-format-15.zova");
    defer std.testing.allocator.free(path);
    var raw = try sqlite.Database.open(path);
    defer raw.deinit();
    try raw.exec("update _zova_bound_stores set vector_epoch = null where role = 'vector_store'");
    const schema_digest = "select group_concat(type || name || coalesce(sql, ''), '|') from (select * from sqlite_schema order by name)";
    const schema_before = try scalarTextAlloc(&raw, schema_digest);
    defer std.testing.allocator.free(schema_before);
    try std.testing.expectError(error.Constraint, zova.runMigrationStep(&raw));
    try expectScalarTextRaw(&raw, "select value from _zova_meta where key='format_version'", "15");
    try expectScalarTextRaw(&raw, schema_digest, schema_before);
}

test "migrateDatabase moves format-14 and format-15 bound sets to format 16 with slots and store epochs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "14", "15" }) |format| {
        var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const set_dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/migrate-bound-slots-" ++ format, .{tmp.sub_path[0..]});
        try std.Io.Dir.cwd().createDirPath(io(), set_dir);
        const prefix = "bound-main-format-" ++ format;
        inline for (.{ "", ".objects", ".vectors", ".graphs" }) |suffix| {
            var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/" ++ prefix ++ suffix ++ ".zova", .{set_dir}, 0);
            try copyFixtureInto(member_path, prefix ++ suffix ++ ".zova");
        }
        var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const source_main = try std.fmt.bufPrintSentinel(&source_buffer, "{s}/" ++ prefix ++ ".zova", .{set_dir}, 0);
        {
            var raw = try sqlite.Database.open(source_main);
            defer raw.deinit();
            inline for (.{
                .{ .role = "object_store", .suffix = "objects" },
                .{ .role = "vector_store", .suffix = "vectors" },
                .{ .role = "graph_store", .suffix = "graphs" },
            }) |entry| {
                var update = try raw.prepare("update _zova_bound_stores set path = ?1 where role = ?2");
                defer update.deinit();
                var sibling_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const sibling = try std.fmt.bufPrintSentinel(&sibling_buffer, "{s}/" ++ prefix ++ ".{s}.zova", .{ set_dir, entry.suffix }, 0);
                try update.bindText(1, sibling);
                try update.bindText(2, entry.role);
                _ = try update.step();
            }
        }

        var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const dest_main = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/migrated.zova", .{set_dir}, 0);
        try zova.migrateDatabase(source_main, dest_main, .{});

        {
            var raw = try sqlite.Database.open(dest_main);
            defer raw.deinit();
            try expectScalarTextRaw(&raw, "select value from _zova_meta where key='format_version'", "16");
            try expectScalarTextRaw(&raw, "select group_concat(role || '|' || name || '|' || slot, ',') from (select * from _zova_bound_stores order by slot)", "object_store|default|1,vector_store|default|2,graph_store|default|3");
            inline for (.{ .{ "object", "objects" }, .{ "vector", "vectors" }, .{ "graph", "graphs" } }) |entry| {
                var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const store_path = try std.fmt.bufPrintSentinel(&store_buffer, "{s}/migrated." ++ entry[1] ++ ".zova", .{set_dir}, 0);
                var store = try sqlite.Database.openWithFlags(store_path, .read_only);
                defer store.deinit();
                const store_epoch = try scalarCount(&store, "select cast(value as integer) from _zova_meta where key = '" ++ entry[0] ++ "_epoch'");
                try std.testing.expectEqual(store_epoch, try scalarCount(&raw, "select epoch from _zova_bound_stores where role = '" ++ entry[0] ++ "_store'"));
            }
        }
        // A CWAL open returns Busy while another connection has main open (#351).
        var db = try Database.open(dest_main);
        db.deinit();
    }
}

test "migrateDatabase keeps an application table in a store file (#574)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const set_dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/migrate-store-table", .{tmp.sub_path[0..]});
    try std.Io.Dir.cwd().createDirPath(io(), set_dir);
    const prefix = "bound-main-format-15";
    inline for (.{ "", ".objects", ".vectors", ".graphs" }) |suffix| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/" ++ prefix ++ suffix ++ ".zova", .{set_dir}, 0);
        try copyFixtureInto(member_path, prefix ++ suffix ++ ".zova");
    }
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_main = try std.fmt.bufPrintSentinel(&source_buffer, "{s}/" ++ prefix ++ ".zova", .{set_dir}, 0);
    {
        var raw = try sqlite.Database.open(source_main);
        defer raw.deinit();
        inline for (.{
            .{ .role = "object_store", .suffix = "objects" },
            .{ .role = "vector_store", .suffix = "vectors" },
            .{ .role = "graph_store", .suffix = "graphs" },
        }) |entry| {
            var update = try raw.prepare("update _zova_bound_stores set path = ?1 where role = ?2");
            defer update.deinit();
            var sibling_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const sibling = try std.fmt.bufPrintSentinel(&sibling_buffer, "{s}/" ++ prefix ++ ".{s}.zova", .{ set_dir, entry.suffix }, 0);
            try update.bindText(1, sibling);
            try update.bindText(2, entry.role);
            _ = try update.step();
        }
    }
    {
        var vectors_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const vectors_path = try std.fmt.bufPrintSentinel(&vectors_buffer, "{s}/" ++ prefix ++ ".vectors.zova", .{set_dir}, 0);
        var store = try sqlite.Database.open(vectors_path);
        defer store.deinit();
        try store.exec(
            \\create table ledger(id integer primary key, amount integer not null);
            \\create index ledger_amount on ledger(amount);
            \\insert into ledger(amount) values (4), (5);
        );
    }

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_main = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/migrated.zova", .{set_dir}, 0);
    try zova.migrateDatabase(source_main, dest_main, .{});

    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try std.fmt.bufPrintSentinel(&store_buffer, "{s}/migrated.vectors.zova", .{set_dir}, 0);
    {
        var store = try sqlite.Database.openWithFlags(store_path, .read_only);
        defer store.deinit();
        try std.testing.expectEqual(@as(i64, 9), try scalarCount(&store, "select sum(amount) from ledger"));
        try std.testing.expectEqual(@as(i64, 1), try scalarCount(&store, "select count(*) from sqlite_schema where type = 'index' and name = 'ledger_amount'"));
    }
    var db = try Database.open(dest_main);
    defer db.deinit();
    var rows = try db.prepare("select count(*) from vector_store.ledger");
    defer rows.deinit();
    try std.testing.expect((try rows.step()) == .row);
    try std.testing.expectEqual(@as(i64, 2), rows.columnInt64(0));
}

test "format13 source that already carries a chunk encoding column fails preflight" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try copyFixture(&tmp.sub_path, 143, "empty-main-format-13.zova");
    defer std.testing.allocator.free(path);
    var raw = try sqlite.Database.open(path);
    defer raw.deinit();
    try raw.exec("alter table _zova_chunks add column encoding integer not null default 0");
    try std.testing.expectError(error.NotZovaDatabase, zova.runMigrationStep(&raw));
    try expectScalarTextRaw(&raw, "select value from _zova_meta where key='format_version'", "13");
}

test "migrateDatabase migrates every member of a format-13 bound set through format 14" {
    const object_impl = @import("object.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const set_dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/migrate-bound-13", .{tmp.sub_path[0..]});
    try std.Io.Dir.cwd().createDirPath(io(), set_dir);

    const members = [_][]const u8{
        "bound-main-format-13.zova",
        "bound-main-format-13.objects.zova",
        "bound-main-format-13.vectors.zova",
        "bound-main-format-13.graphs.zova",
    };
    var hashes_before: [members.len][32]u8 = undefined;
    inline for (members) |name| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        try copyFixtureInto(member_path, name);
    }

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_main = try std.fmt.bufPrintSentinel(&source_buffer, "{s}/bound-main-format-13.zova", .{set_dir}, 0);
    {
        var raw = try sqlite.Database.open(source_main);
        defer raw.deinit();
        inline for (.{
            .{ .role = "object_store", .suffix = "objects" },
            .{ .role = "vector_store", .suffix = "vectors" },
            .{ .role = "graph_store", .suffix = "graphs" },
        }) |entry| {
            var update = try raw.prepare("update _zova_bound_stores set path = ?1 where role = ?2");
            defer update.deinit();
            var sibling_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const sibling = try std.fmt.bufPrintSentinel(&sibling_buffer, "{s}/bound-main-format-13.{s}.zova", .{ set_dir, entry.suffix }, 0);
            try update.bindText(1, sibling);
            try update.bindText(2, entry.role);
            _ = try update.step();
        }
    }
    inline for (members, 0..) |name, index| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        hashes_before[index] = try fileSha256(member_path);
    }

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_main = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/migrated-set.zova", .{set_dir}, 0);
    try zova.migrateDatabase(source_main, dest_main, .{});

    inline for (members, 0..) |name, index| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        try std.testing.expectEqualSlices(u8, &hashes_before[index], &(try fileSha256(member_path)));
    }

    inline for (.{ "migrated-set.zova", "migrated-set.objects.zova", "migrated-set.vectors.zova", "migrated-set.graphs.zova" }) |name| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        var raw = try sqlite.Database.open(member_path);
        defer raw.deinit();
        try expectChunksSchemaRaw(&raw, object_impl.chunks_schema_sql);
        try std.testing.expectEqual(@as(i64, 0), try scalarCount(&raw, "select count(*) from _zova_chunks where encoding <> 0"));
        try expectScalarTextRaw(&raw, "select value from _zova_meta where key='format_version'", "16");
    }
    try expectMigratedSetParity(std.testing.allocator, dest_main, true);
}

test "genuine format-10 fixture hashes are immutable" {
    const fixtures = .{
        .{ .name = "empty-main-format-10.zova", .sha256 = "0d0797d37c6f55cad4b1e296920ee047b329f4a3859bbfd6e1c7e9c48b68a761" },
        .{ .name = "format-10.zova", .sha256 = "d0eda996bd5dbdac44f2c4abfada2433048c1c54e253ee101ac611cb9346f5a3" },
        .{ .name = "bound-main-format-10.zova", .sha256 = "1d6f96ca5f8b4152dace31b19a7bd618a58348d709737a513f521ee50ad19d36" },
        .{ .name = "bound-main-format-10.objects.zova", .sha256 = "5ea2086d1740a639a702fd330a4bd45a1e238462a306ac60ae59c666a59b2304" },
        .{ .name = "bound-main-format-10.vectors.zova", .sha256 = "9cc8dddd43ffa5b55c3a6142fb00bd27ec9a926551d9f39ec060e2a247ba6217" },
        .{ .name = "bound-main-format-10.graphs.zova", .sha256 = "51c6460eb5d8a8ff82be60a7a6cd83e97676ed6c3c85ebf07897b4c60717cc6c" },
        .{ .name = "empty-vector-store-format-10.zova", .sha256 = "dfbaebed1195878c1ad40ed32f4c6fcef7982923c42e7b509f10b8f8c253c8ff" },
        .{ .name = "empty-graph-store-format-10.zova", .sha256 = "c9bd4f66f77fe758292f5b34cdf49bd5291f0f165e6f3ea686897db9542faceb" },
    };

    inline for (fixtures) |fixture| {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ fixture_dir, fixture.name });
        const digest = try fileSha256(path);
        const actual = try lowerHexAlloc(&digest);
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(fixture.sha256, actual);
    }
}

test "genuine format-10 object schema migrates atomically to fixed-1MiB format 11" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const copy_path = try copyFixture(tmp.sub_path[0..], 0, "format-10.zova");
    defer std.testing.allocator.free(copy_path);

    const before_objects = blk: {
        var raw = try sqlite.Database.openWithFlags(copy_path, .read_only);
        defer raw.deinit();
        break :blk try scalarCount(&raw, "select count(*) from _zova_objects");
    };

    {
        var raw = try sqlite.Database.open(copy_path);
        defer raw.deinit();
        try std.testing.expectEqual(@as(u32, 11), try zova.runMigrationStep(&raw));
        try expectScalarTextRaw(&raw, "select value from _zova_meta where key = 'format_version'", "11");
        try std.testing.expectEqual(before_objects, try scalarCount(&raw, "select count(*) from _zova_objects"));
        try std.testing.expectEqual(@as(i64, 0), try scalarCount(
            &raw,
            "select count(*) from sqlite_master where name like '%_format10'",
        ));
        try @import("database/migration.zig").runMigrationsToCurrent(&raw);
        // As migration finishes its output: WAL mode, then the commit protocol.
        try finishStaged(&raw);
    }

    var db = try Database.open(copy_path);
    defer db.deinit();

    const bytes = try std.testing.allocator.alloc(u8, 1024 * 1024 + 7);
    defer std.testing.allocator.free(bytes);
    for (bytes, 0..) |*byte, index| byte.* = @truncate(index *% 131 +% 17);

    const id = try db.putObjectWithOptions(bytes, .{ .profile = .streaming });
    var manifest = try db.objectManifest(std.testing.allocator, id);
    defer manifest.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("fixed-1m-v1", manifest.chunker);
    try std.testing.expectEqual(@as(u64, 2), manifest.chunk_count);
    try std.testing.expectEqual(@as(u64, 1024 * 1024), manifest.chunks[0].size_bytes);
    try std.testing.expectEqual(@as(u64, 7), manifest.chunks[1].size_bytes);
}

test "genuine format-10 bound-store set migrates copy-forward to format 11" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const set_dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/format10-bound", .{tmp.sub_path[0..]});
    try std.Io.Dir.cwd().createDirPath(io(), set_dir);

    const members = [_][]const u8{
        "bound-main-format-10.zova",
        "bound-main-format-10.objects.zova",
        "bound-main-format-10.vectors.zova",
        "bound-main-format-10.graphs.zova",
    };
    inline for (members) |name| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        try copyFixtureInto(member_path, name);
    }

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_main = try std.fmt.bufPrintSentinel(&source_buffer, "{s}/bound-main-format-10.zova", .{set_dir}, 0);
    {
        var raw = try sqlite.Database.open(source_main);
        defer raw.deinit();
        inline for (.{
            .{ .role = "object_store", .suffix = "objects" },
            .{ .role = "vector_store", .suffix = "vectors" },
            .{ .role = "graph_store", .suffix = "graphs" },
        }) |entry| {
            var update = try raw.prepare("update _zova_bound_stores set path = ?1 where role = ?2");
            defer update.deinit();
            var sibling_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const sibling = try std.fmt.bufPrintSentinel(&sibling_buffer, "{s}/bound-main-format-10.{s}.zova", .{ set_dir, entry.suffix }, 0);
            try update.bindText(1, sibling);
            try update.bindText(2, entry.role);
            _ = try update.step();
        }
    }

    var source_hashes: [members.len][32]u8 = undefined;
    inline for (members, 0..) |name, index| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        source_hashes[index] = try fileSha256(member_path);
    }

    var destination_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination_main = try std.fmt.bufPrintSentinel(&destination_buffer, "{s}/migrated-format10.zova", .{set_dir}, 0);
    try zova.migrateDatabase(source_main, destination_main, .{});

    inline for (members, 0..) |name, index| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        const after_hash = try fileSha256(member_path);
        try std.testing.expectEqualSlices(u8, &source_hashes[index], &after_hash);
    }

    var db = try Database.open(destination_main);
    defer db.deinit();
    var object_store = (try db.boundObjectStore(std.testing.allocator)).?;
    defer object_store.deinit(std.testing.allocator);
    var vector_store = (try db.boundVectorStore(std.testing.allocator)).?;
    defer vector_store.deinit(std.testing.allocator);
    var graph_store = (try db.boundGraphStore(std.testing.allocator)).?;
    defer graph_store.deinit(std.testing.allocator);

    inline for (.{ "objects", "vectors", "graphs" }) |suffix| {
        var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const store_path = try std.fmt.bufPrintSentinel(&store_buffer, "{s}/migrated-format10.{s}.zova", .{ set_dir, suffix }, 0);
        var raw = try sqlite.Database.openWithFlags(store_path, .read_only);
        defer raw.deinit();
        try expectScalarTextRaw(&raw, "select value from _zova_meta where key = 'format_version'", @import("version.zig").format_version);
    }
}

test "migration transforms genuine format-9 fixtures through adjacent steps into format 11" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Standalone mains transform and reopen through the full open path.
    const standalone_fixtures = [_][]const u8{
        "empty-main-format-9.zova",
        "format-9.zova",
    };

    inline for (standalone_fixtures, 0..) |name, index| {
        const copy_path = try copyFixture(tmp.sub_path[0..], index, name);
        defer std.testing.allocator.free(copy_path);

        const before_extension_rows = blk: {
            var raw = try sqlite.Database.openWithFlags(copy_path, .read_only);
            defer raw.deinit();
            break :blk scalarCount(&raw, "select count(*) from _zova_extensions");
        };

        var new_version: u32 = 0;
        {
            var raw = try sqlite.Database.open(copy_path);
            defer raw.deinit();
            new_version = try zova.runMigrationStep(&raw);

            // Version metadata is updated inside the same transaction.
            try expectScalarTextRaw(&raw, "select value from _zova_meta where key = 'format_version'", "10");
            try expectScalarTextRaw(&raw, "select value from _zova_meta where key = 'magic'", "zova");
        }
        try std.testing.expectEqual(@as(u32, 10), new_version);

        // Format 10 is now an intermediate format and remains rejected by the
        // normal open path until its own adjacent step has completed.
        try std.testing.expectError(error.MigrationRequired, Database.open(copy_path));
        {
            var raw = try sqlite.Database.open(copy_path);
            defer raw.deinit();
            try std.testing.expectEqual(@as(u32, 11), try zova.runMigrationStep(&raw));
            try @import("database/migration.zig").runMigrationsToCurrent(&raw);
            // As migration finishes its output: WAL mode, then the commit protocol.
            try finishStaged(&raw);
        }

        // The migrated file reopens through the full open path.
        var db = try Database.open(copy_path);
        defer db.deinit();

        // Extension records survive the transform unchanged.
        var raw = try sqlite.Database.openWithFlags(copy_path, .read_only);
        defer raw.deinit();
        try std.testing.expectEqual(try before_extension_rows, try scalarCount(&raw, "select count(*) from _zova_extensions"));
    }

    // Every member of the committed bound set transforms independently; the
    // migrated main then accepts its migrated stores through full open
    // validation including attach checks, using the recorded relative
    // sibling paths inside one directory.
    const bound_members = [_][]const u8{
        "bound-main-format-9.zova",
        "bound-main-format-9.objects.zova",
        "bound-main-format-9.vectors.zova",
        "bound-main-format-9.graphs.zova",
    };

    {
        var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const bound_dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/bound-set", .{tmp.sub_path[0..]});
        try std.Io.Dir.cwd().createDirPath(io(), bound_dir);
    }

    inline for (bound_members) |name| {
        var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const source_path = try std.fmt.bufPrintSentinel(&source_buffer, "{s}/{s}", .{ fixture_dir, name }, 0);

        var staged_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const staged_path = try std.fmt.bufPrintSentinel(&staged_buffer, ".zig-cache/tmp/{s}/bound-set/{s}", .{ tmp.sub_path[0..], name }, 0);

        const bytes = try std.Io.Dir.cwd().readFileAlloc(io(), source_path, std.testing.allocator, .limited(64 * 1024 * 1024));
        defer std.testing.allocator.free(bytes);
        try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = staged_path, .data = bytes });

        {
            var raw = try sqlite.Database.open(staged_path);
            defer raw.deinit();
            _ = try zova.runMigrationStep(&raw);
            _ = try zova.runMigrationStep(&raw);
            try expectScalarTextRaw(&raw, "select value from _zova_meta where key = 'format_version'", "11");
            try @import("database/migration.zig").runMigrationsToCurrent(&raw);
            // As migration finishes its output: WAL mode, then the commit protocol.
            try finishStaged(&raw);
        }
    }

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const staged_main = try std.fmt.bufPrintSentinel(&main_buffer, ".zig-cache/tmp/{s}/bound-set/bound-main-format-9.zova", .{tmp.sub_path[0..]}, 0);

    // The committed bound set records bare relative sibling names, which only
    // resolve from the exporter's working directory. Relocating a bound set is
    // the copy-forward orchestrator's job (#14): rewrite each binding path to
    // its relocated location before reopening. Here the rewrite emulates that
    // step so the migrated main is validated against its migrated stores.
    {
        var raw = try sqlite.Database.open(staged_main);
        defer raw.deinit();
        inline for (.{ "object_store", "vector_store", "graph_store" }) |role| {
            var update = try raw.prepare("update _zova_bound_stores set path = ?1 where role = ?2");
            defer update.deinit();
            var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const sibling = try std.fmt.bufPrintSentinel(
                &store_buffer,
                ".zig-cache/tmp/{s}/bound-set/bound-main-format-9.{s}.zova",
                .{ tmp.sub_path[0..], roleSuffix(role) },
                0,
            );
            try update.bindText(1, sibling);
            try update.bindText(2, role);
            _ = try update.step();
        }
    }

    var db = try Database.open(staged_main);
    defer db.deinit();

    var graph_info = (try db.boundGraphStore(std.testing.allocator)).?;
    defer graph_info.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 64), graph_info.store_id.len);
    try std.testing.expectEqual(@as(usize, 64), graph_info.bound_set_id.len);
}

/// Finish a single file that `raw` migrated step by step, as migration
/// finishes a staged one: open refuses a file without the commit protocol.
fn finishStaged(raw: *sqlite.Database) !void {
    try @import("database/migration.zig").setStagedWal(raw);
    if (cwal_set.available) try cwal_set.enable(raw, &.{"main"});
}

fn roleSuffix(role: []const u8) []const u8 {
    if (std.mem.eql(u8, role, "object_store")) return "objects";
    if (std.mem.eql(u8, role, "vector_store")) return "vectors";
    if (std.mem.eql(u8, role, "graph_store")) return "graphs";
    unreachable;
}

test "migrated populated format-9 database preserves object vector graph and extension content" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const copy_path = try copyFixture(tmp.sub_path[0..], 0, "format-9.zova");
    defer std.testing.allocator.free(copy_path);

    {
        var raw = try sqlite.Database.open(copy_path);
        defer raw.deinit();
        _ = try zova.runMigrationStep(&raw);
        _ = try zova.runMigrationStep(&raw);
        try @import("database/migration.zig").runMigrationsToCurrent(&raw);
        // As migration finishes its output: WAL mode, then the commit protocol.
        try finishStaged(&raw);
    }

    var db = try Database.open(copy_path);
    defer db.deinit();

    // Objects keep size and chunk topology across the transform.
    const expected_objects = [_]struct { size: i64, chunks: i64 }{
        .{ .size = 54, .chunks = 1 },
        .{ .size = 39, .chunks = 1 },
        .{ .size = 320 * 1024, .chunks = 32 },
    };
    inline for (expected_objects) |expected| {
        var stmt = try db.prepare("select chunk_count from _zova_objects where size_bytes = ?");
        defer stmt.deinit();
        try stmt.bindInt64(1, expected.size);
        try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
        try std.testing.expectEqual(expected.chunks, stmt.columnInt64(0));
    }

    // Vector collections keep all rows under their original names.
    var vectors = try db.prepare("select count(*) from _zova_vectors");
    defer vectors.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try vectors.step());
    try std.testing.expectEqual(@as(i64, 6), vectors.columnInt64(0));

    try std.testing.expect(try db.hasVectorCollection("embeddings_f32"));
    try std.testing.expect(try db.hasVectorCollection("embeddings_f16"));
    try std.testing.expect(try db.hasVectorCollection("embeddings_i8"));

    // Graphs keep names, nodes, typed edges, and payloads.
    try std.testing.expect(try db.hasGraph("social"));
    try std.testing.expect(try db.hasGraph("workflow"));
    try std.testing.expect(try db.hasGraphEdge("social", "alice", "knows", "bob"));

    // Bundled trgm extension record is intact.
    var extensions = try db.listExtensions(std.testing.allocator);
    defer extensions.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), extensions.items.len);
    try std.testing.expectEqualStrings("trgm", extensions.items[0].name);

    // The migrated KV store exists and is empty.
    var kv_count = try db.prepare("select count(*) from _zova_kv");
    defer kv_count.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try kv_count.step());
    try std.testing.expectEqual(@as(i64, 0), kv_count.columnInt64(0));

    try test_support.testingQuickCheckOk(&db.sqlite_db);
}

test "migration refuses current pre-migratable and future formats without mutation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Current format cannot migrate again; byte hash unchanged because the
    // refusal happens before any transaction begins.
    {
        var fresh_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const fresh_path = try std.fmt.bufPrintSentinel(&fresh_buffer, ".zig-cache/tmp/{s}/refuse-current.zova", .{tmp.sub_path[0..]}, 0);
        {
            var created = try Database.create(fresh_path);
            created.deinit();
        }

        const before = try fileSha256(fresh_path);
        {
            var raw = try sqlite.Database.open(fresh_path);
            defer raw.deinit();
            try std.testing.expectError(error.NoMigrationPath, zova.runMigrationStep(&raw));
        }
        const after = try fileSha256(fresh_path);
        try std.testing.expectEqualSlices(u8, &before, &after);
    }

    // Format 8 has no registered adjacent step (no skipping straight to 10)
    // and format 7 is likewise unmigratable; genuine fixture copies remain
    // byte-identical and still classify as unsupported legacy afterwards.
    const legacy_fixtures = [_][]const u8{
        "format-8.zova",
        "empty-format-7.zova",
    };
    inline for (legacy_fixtures, 0..) |name, index| {
        const copy_path = try copyFixture(tmp.sub_path[0..], 100 + index, name);
        defer std.testing.allocator.free(copy_path);

        const before = try fileSha256(copy_path);
        {
            var raw = try sqlite.Database.open(copy_path);
            defer raw.deinit();
            try std.testing.expectError(error.NoMigrationPath, zova.runMigrationStep(&raw));
        }
        const after = try fileSha256(copy_path);
        try std.testing.expectEqualSlices(u8, &before, &after);

        try std.testing.expectError(error.UnsupportedLegacyFormat, Database.open(copy_path));
    }

    // Future formats are never migratable.
    {
        var future_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const future_path = try std.fmt.bufPrintSentinel(&future_buffer, ".zig-cache/tmp/{s}/refuse-future.zova", .{tmp.sub_path[0..]}, 0);
        {
            var raw = try sqlite.Database.open(future_path);
            defer raw.deinit();
            try raw.exec(
                \\create table _zova_meta (key text primary key, value text not null);
                \\insert into _zova_meta (key, value) values ('magic', 'zova');
                \\insert into _zova_meta (key, value) values ('format_version', '16');
            );
        }

        const before = try fileSha256(future_path);
        {
            var raw = try sqlite.Database.open(future_path);
            defer raw.deinit();
            try std.testing.expectError(error.NoMigrationPath, zova.runMigrationStep(&raw));
        }
        const after = try fileSha256(future_path);
        try std.testing.expectEqualSlices(u8, &before, &after);
    }
}

test "migration rolls back completely when schema work fails and never advances the version" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const copy_path = try copyFixture(tmp.sub_path[0..], 0, "format-9.zova");
    defer std.testing.allocator.free(copy_path);

    // Sabotage the step: a malformed pre-existing `_zova_kv` table makes the
    // authoritative CREATE fail mid-transaction.
    {
        var raw = try sqlite.Database.open(copy_path);
        defer raw.deinit();
        try raw.exec("create table _zova_kv (wrong text)");
    }

    {
        var raw = try sqlite.Database.open(copy_path);
        defer raw.deinit();
        try std.testing.expectError(error.SqliteError, zova.runMigrationStep(&raw));
    }

    // Rollback leaves the source exactly at format 9 with no partial schema
    // changes beyond the sabotaged table created by the test itself.
    var raw = try sqlite.Database.openWithFlags(copy_path, .read_only);
    defer raw.deinit();
    try expectScalarTextRaw(&raw, "select value from _zova_meta where key = 'format_version'", "9");
    try expectScalarTextRaw(&raw, "select count(*) from sqlite_master where type = 'table' and name = '_zova_kv'", "1");

    var quick_check = try raw.prepare("pragma quick_check");
    defer quick_check.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try quick_check.step());
    try std.testing.expectEqualStrings("ok", quick_check.columnText(0));
}

fn writeForgedDatabase(
    tmp_sub_path: []const u8,
    file_name: []const u8,
    magic_row: ?[]const u8,
    version_row: ?[]const u8,
) ![:0]const u8 {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/{s}", .{ tmp_sub_path, file_name }, 0);

    var raw = try sqlite.Database.open(db_path);
    defer raw.deinit();
    try raw.exec("create table _zova_meta (key text primary key, value text not null)");

    if (magic_row) |magic| {
        var insert = try raw.prepare("insert into _zova_meta (key, value) values ('magic', ?1)");
        defer insert.deinit();
        try insert.bindText(1, magic);
        _ = try insert.step();
    }
    if (version_row) |version| {
        var insert = try raw.prepare("insert into _zova_meta (key, value) values ('format_version', ?1)");
        defer insert.deinit();
        try insert.bindText(1, version);
        _ = try insert.step();
    }

    return try std.testing.allocator.dupeSentinel(u8, db_path, 0);
}

fn expectSourceRejectedWithoutKv(
    db_path: [:0]const u8,
    expected_version: ?[]const u8,
    expected_error: anyerror,
) !void {
    // The step must fail as a non-Zova database and never create the KV
    // table; the file must remain structurally sound.
    {
        var raw = try sqlite.Database.open(db_path);
        defer raw.deinit();
        try std.testing.expectError(expected_error, zova.runMigrationStep(&raw));
    }

    var raw = try sqlite.Database.openWithFlags(db_path, .read_only);
    defer raw.deinit();
    if (expected_version) |version| {
        try expectScalarTextRaw(&raw, "select value from _zova_meta where key = 'format_version'", version);
    } else {
        var missing = try raw.prepare("select count(*) from _zova_meta where key = 'format_version'");
        defer missing.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try missing.step());
        try std.testing.expectEqual(@as(i64, 0), missing.columnInt64(0));
    }
    try expectScalarTextRaw(&raw, "select count(*) from sqlite_master where type = 'table' and name = '_zova_kv'", "0");

    var quick_check = try raw.prepare("pragma quick_check");
    defer quick_check.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try quick_check.step());
    try std.testing.expectEqualStrings("ok", quick_check.columnText(0));
}

test "migration rejects forged format-9 files with bad or missing identity metadata" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cases = [_]struct { name: []const u8, magic: ?[]const u8, version: ?[]const u8 }{
        .{ .name = "forged-wrong-magic.zova", .magic = "not-zova", .version = "9" },
        .{ .name = "forged-missing-magic.zova", .magic = null, .version = "9" },
        .{ .name = "forged-missing-version.zova", .magic = "zova", .version = null },
    };

    inline for (cases) |case| {
        const db_path = try writeForgedDatabase(tmp.sub_path[0..], case.name, case.magic, case.version);
        defer std.testing.allocator.free(db_path);
        try expectSourceRejectedWithoutKv(db_path, case.version, error.NotZovaDatabase);
    }
}

test "migration rejects format-9 sources with malformed required tables" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A main database missing a required private schema.
    {
        const copy_path = try copyFixture(tmp.sub_path[0..], 0, "format-9.zova");
        defer std.testing.allocator.free(copy_path);

        {
            var raw = try sqlite.Database.open(copy_path);
            defer raw.deinit();
            try raw.exec("drop table _zova_objects");
        }

        try expectSourceRejectedWithoutKv(copy_path, "9", error.NotZovaDatabase);
    }

    // A main database whose required table exists but lost its shape.
    {
        const copy_path = try copyFixture(tmp.sub_path[0..], 1, "format-9.zova");
        defer std.testing.allocator.free(copy_path);

        {
            var raw = try sqlite.Database.open(copy_path);
            defer raw.deinit();
            try raw.exec(
                \\drop table _zova_object_chunks;
                \\create table _zova_object_chunks (
                \\  object_id blob not null,
                \\  chunk_index integer not null,
                \\  chunk_hash blob not null
                \\);
            );
        }

        try expectSourceRejectedWithoutKv(copy_path, "9", error.NotZovaDatabase);
    }

    // A store file whose role-required schema is broken.
    {
        const copy_path = try copyFixture(tmp.sub_path[0..], 2, "empty-vector-store-format-9.zova");
        defer std.testing.allocator.free(copy_path);

        {
            var raw = try sqlite.Database.open(copy_path);
            defer raw.deinit();
            try raw.exec("drop table _zova_vectors");
        }

        try expectSourceRejectedWithoutKv(copy_path, "9", error.NotZovaDatabase);
    }
}

test "migration rejects unknown store roles and store roles without their schema" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Unknown store_role value.
    {
        const copy_path = try copyFixture(tmp.sub_path[0..], 0, "empty-graph-store-format-9.zova");
        defer std.testing.allocator.free(copy_path);

        {
            var raw = try sqlite.Database.open(copy_path);
            defer raw.deinit();
            try raw.exec("update _zova_meta set value = 'quarantine' where key = 'store_role'");
        }

        try expectSourceRejectedWithoutKv(copy_path, "9", error.NotZovaDatabase);
    }

    // Role/schema mismatch: claims to be a graph store but its graph tables
    // were replaced by malformed shapes.
    {
        const copy_path = try copyFixture(tmp.sub_path[0..], 1, "empty-graph-store-format-9.zova");
        defer std.testing.allocator.free(copy_path);

        {
            var raw = try sqlite.Database.open(copy_path);
            defer raw.deinit();
            try raw.exec(
                \\drop table _zova_graph_edges;
                \\create table _zova_graph_edges (edge_key integer);
            );
        }

        try expectSourceRejectedWithoutKv(copy_path, "9", error.NotZovaDatabase);
    }
}

test "migration rejects mains with a malformed bound-store table" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A format-9 main whose optional _zova_bound_stores table lost its shape
    // must not be transformed; open-time validation would reject it too.
    {
        const copy_path = try copyFixture(tmp.sub_path[0..], 0, "bound-main-format-9.zova");
        defer std.testing.allocator.free(copy_path);

        {
            var raw = try sqlite.Database.open(copy_path);
            defer raw.deinit();
            try raw.exec(
                \\drop table _zova_bound_stores;
                \\create table _zova_bound_stores (role text);
            );
        }

        try expectSourceRejectedWithoutKv(copy_path, "9", error.NotZovaDatabase);
    }

    // Same for a populated single-file main carrying a malformed table.
    {
        const copy_path = try copyFixture(tmp.sub_path[0..], 1, "format-9.zova");
        defer std.testing.allocator.free(copy_path);

        {
            var raw = try sqlite.Database.open(copy_path);
            defer raw.deinit();
            try raw.exec("create table _zova_bound_stores (role text)");
        }

        try expectSourceRejectedWithoutKv(copy_path, "9", error.NotZovaDatabase);
    }
}

test "migration rejects stores with missing or invalid store identity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Missing store_id row on a vector store.
    {
        const copy_path = try copyFixture(tmp.sub_path[0..], 0, "empty-vector-store-format-9.zova");
        defer std.testing.allocator.free(copy_path);

        {
            var raw = try sqlite.Database.open(copy_path);
            defer raw.deinit();
            try raw.exec("delete from _zova_meta where key = 'store_id'");
        }

        try expectSourceRejectedWithoutKv(copy_path, "9", error.BoundStoreInvalid);
    }

    // Malformed store_id (wrong length) on a graph store.
    {
        const copy_path = try copyFixture(tmp.sub_path[0..], 1, "empty-graph-store-format-9.zova");
        defer std.testing.allocator.free(copy_path);

        {
            var raw = try sqlite.Database.open(copy_path);
            defer raw.deinit();
            try raw.exec("update _zova_meta set value = 'deadbeef' where key = 'store_id'");
        }

        try expectSourceRejectedWithoutKv(copy_path, "9", error.BoundStoreInvalid);
    }

    // Non-hex store_id characters on an object store.
    {
        const copy_path = try copyFixture(tmp.sub_path[0..], 2, "bound-main-format-9.objects.zova");
        defer std.testing.allocator.free(copy_path);

        {
            var raw = try sqlite.Database.open(copy_path);
            defer raw.deinit();
            var update = try raw.prepare("update _zova_meta set value = ?1 where key = 'store_id'");
            defer update.deinit();
            try update.bindText(1, &@as([64]u8, @splat('z')));
            _ = try update.step();
        }

        try expectSourceRejectedWithoutKv(copy_path, "9", error.BoundStoreInvalid);
    }
}

// ---------------------------------------------------------------------------
// migrateDatabase: offline copy-forward migration of a main database and its
// bound stores.
// ---------------------------------------------------------------------------

fn expectMigratedSetParity(allocator: std.mem.Allocator, destination_path: []const u8, with_stores: bool) !void {
    // The published main reopens through the full open path and every public
    // meaning of the source survives the round trip.
    const owned_destination = try allocator.dupeSentinel(u8, destination_path, 0);
    defer allocator.free(owned_destination);
    var db = try zova.Database.open(owned_destination);
    defer db.deinit();

    if (!with_stores) {
        // Objects keep size and chunk topology.
        const expected_objects = [_]struct { size: i64, chunks: i64 }{
            .{ .size = 54, .chunks = 1 },
            .{ .size = 39, .chunks = 1 },
            .{ .size = 320 * 1024, .chunks = 32 },
        };
        inline for (expected_objects) |expected| {
            var stmt = try db.prepare("select chunk_count from _zova_objects where size_bytes = ?");
            defer stmt.deinit();
            try stmt.bindInt64(1, expected.size);
            try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
            try std.testing.expectEqual(expected.chunks, stmt.columnInt64(0));
        }

        var vectors = try db.prepare("select count(*) from _zova_vectors");
        defer vectors.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try vectors.step());
        try std.testing.expectEqual(@as(i64, 6), vectors.columnInt64(0));

        try std.testing.expect(try db.hasVectorCollection("embeddings_i8"));
        try std.testing.expect(try db.hasGraphEdge("social", "alice", "knows", "bob"));

        var extensions = try db.listExtensions(allocator);
        defer extensions.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), extensions.items.len);

        var kv_count = try db.prepare("select count(*) from _zova_kv");
        defer kv_count.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try kv_count.step());
        try std.testing.expectEqual(@as(i64, 0), kv_count.columnInt64(0));
        return;
    }

    // Bound set: store identity and epochs survive; binding paths point at
    // the published siblings; stores carry migrated KV schemas.
    var info = (try db.boundObjectStore(allocator)).?;
    defer info.deinit(allocator);
    try std.testing.expectEqualStrings("migrated-set.objects.zova", basenameOf(info.path));

    var graph_info = (try db.boundGraphStore(allocator)).?;
    defer graph_info.deinit(allocator);
    try std.testing.expectEqualStrings("migrated-set.graphs.zova", basenameOf(graph_info.path));

    var vector_info = (try db.boundVectorStore(allocator)).?;
    defer vector_info.deinit(allocator);
    try std.testing.expectEqualStrings("migrated-set.vectors.zova", basenameOf(vector_info.path));

    const stem = destination_path[0 .. destination_path.len - ".zova".len];
    inline for (.{ "objects", "vectors", "graphs" }) |suffix| {
        var sibling_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const sibling = try std.fmt.bufPrintSentinel(&sibling_buffer, "{s}.{s}.zova", .{ stem, suffix }, 0);
        var store_db = try sqlite.Database.openWithFlags(sibling, .read_only);
        defer store_db.deinit();
        try expectScalarTextRaw(&store_db, "select value from _zova_meta where key = 'format_version'", @import("version.zig").format_version);
        try expectScalarTextRaw(&store_db, "select count(*) from sqlite_master where type = 'table' and name = '_zova_kv'", "1");
    }
}

fn basenameOf(path: []const u8) []const u8 {
    return std.fs.path.basename(path);
}

test "migrateDatabase copies and migrates a single-file format-9 database" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try std.fmt.bufPrintSentinel(&source_buffer, ".zig-cache/tmp/{s}/migrate-single-source.zova", .{tmp.sub_path[0..]}, 0);
    try copyFixtureInto(source_path, "format-9.zova");
    const source_before = try fileSha256(source_path);

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try std.fmt.bufPrintSentinel(&dest_buffer, ".zig-cache/tmp/{s}/migrated-set.zova", .{tmp.sub_path[0..]}, 0);

    try zova.migrateDatabase(source_path, dest_path, .{});
    const source_after = try fileSha256(source_path);

    // Source preservation on success.
    try std.testing.expectEqualSlices(u8, &source_before, &source_after);
    // The source remains a rejected format-9 file.
    try std.testing.expectError(error.MigrationRequired, Database.open(source_path));

    // Destination is current-format and preserves public meaning.
    try expectMigratedSetParity(std.testing.allocator, dest_path, false);

    // Re-migrating the migrated destination is refused without mutation.
    const dest_hash = try fileSha256(dest_path);
    try std.testing.expectError(error.NoMigrationPath, zova.migrateDatabase(dest_path, source_path, .{}));
    const dest_after = try fileSha256(dest_path);
    try std.testing.expectEqualSlices(u8, &dest_hash, &dest_after);
}

test "migrateDatabase removes the recovery directory for a WAL-mode source" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try std.fmt.bufPrintSentinel(&source_buffer, ".zig-cache/tmp/{s}/wal-source.zova", .{tmp.sub_path[0..]}, 0);
    try copyFixtureInto(source_path, "format-11.zova");
    {
        var raw = try sqlite.Database.open(source_path);
        defer raw.deinit();
        try raw.exec("pragma journal_mode=wal");
    }

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try std.fmt.bufPrintSentinel(&dest_buffer, ".zig-cache/tmp/{s}/wal-migrated.zova", .{tmp.sub_path[0..]}, 0);
    try zova.migrateDatabase(source_path, dest_path, .{});

    var db = try Database.open(dest_path);
    db.deinit();
    var recovery_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const recovery_path = try std.fmt.bufPrint(&recovery_buffer, "{s}.migration-recovery", .{dest_path});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io(), recovery_path, .{}));
}

test "migrateDatabase copies and migrates the full bound-store set" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Stage the whole committed bound set under one directory so its
    // relative sibling bindings resolve.
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const set_dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/migrate-bound", .{tmp.sub_path[0..]});
    try std.Io.Dir.cwd().createDirPath(io(), set_dir);

    const members = [_][]const u8{
        "bound-main-format-9.zova",
        "bound-main-format-9.objects.zova",
        "bound-main-format-9.vectors.zova",
        "bound-main-format-9.graphs.zova",
    };
    inline for (members) |name| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        try copyFixtureInto(member_path, name);
    }

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_main = try std.fmt.bufPrintSentinel(&source_buffer, "{s}/bound-main-format-9.zova", .{set_dir}, 0);

    // Relocate the recorded sibling bindings to this test directory, exactly
    // like the #13 bound-set test: relative names only resolve from their
    // original working directory, and relocation is a caller concern before
    // migration begins.
    {
        var raw = try sqlite.Database.open(source_main);
        defer raw.deinit();
        inline for (.{
            .{ .role = "object_store", .suffix = "objects" },
            .{ .role = "vector_store", .suffix = "vectors" },
            .{ .role = "graph_store", .suffix = "graphs" },
        }) |entry| {
            var update = try raw.prepare("update _zova_bound_stores set path = ?1 where role = ?2");
            defer update.deinit();
            var sibling_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const sibling = try std.fmt.bufPrintSentinel(&sibling_buffer, "{s}/bound-main-format-9.{s}.zova", .{ set_dir, entry.suffix }, 0);
            try update.bindText(1, sibling);
            try update.bindText(2, entry.role);
            _ = try update.step();
        }
    }

    var hashes_before: [members.len][32]u8 = undefined;
    inline for (members, 0..) |name, index| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        hashes_before[index] = try fileSha256(member_path);
    }

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_main = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/migrated-set.zova", .{set_dir}, 0);

    try zova.migrateDatabase(source_main, dest_main, .{});

    // Every source file is byte-identical after a successful migration.
    inline for (members, 0..) |name, index| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        const member_after = try fileSha256(member_path);
        try std.testing.expectEqualSlices(u8, &hashes_before[index], &member_after);
    }

    try expectMigratedSetParity(std.testing.allocator, dest_main, true);

    // No staging files remain in the set directory.
    var dir = try std.Io.Dir.cwd().openDir(io(), set_dir, .{ .iterate = true });
    defer dir.close(io());
    var iterator = dir.iterate();
    while (try iterator.next(io())) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, entry.name, ".migrate-") == null);
        try std.testing.expect(std.mem.indexOf(u8, entry.name, ".migration-recovery") == null);
    }
}

test "migrateDatabase rejects existing destinations before any mutation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try std.fmt.bufPrintSentinel(&source_buffer, ".zig-cache/tmp/{s}/conflict-source.zova", .{tmp.sub_path[0..]}, 0);
    try copyFixtureInto(source_path, "format-9.zova");

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try std.fmt.bufPrintSentinel(&dest_buffer, ".zig-cache/tmp/{s}/taken.zova", .{tmp.sub_path[0..]}, 0);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = dest_path, .data = "occupied" });
    const dest_before = try fileSha256(dest_path);

    try std.testing.expectError(error.DestinationExists, zova.migrateDatabase(source_path, dest_path, .{}));

    // The occupied destination was not touched.
    const dest_conflict_after = try fileSha256(dest_path);
    try std.testing.expectEqualSlices(u8, &dest_before, &dest_conflict_after);
    // The source still classifies exactly as before.
    try std.testing.expectError(error.MigrationRequired, Database.open(source_path));
}

test "migrateDatabase cleans every created file when migration fails mid-flight" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try std.fmt.bufPrintSentinel(&source_buffer, ".zig-cache/tmp/{s}/fail-source.zova", .{tmp.sub_path[0..]}, 0);
    try copyFixtureInto(source_path, "format-9.zova");

    // Inject a mid-step fault: the staged main's version update touches
    // _zova_meta, where this index fails the step after KV creation, because
    // the version '10' counts as equal to the magic (a trigger does not fire
    // there, #807). The index lives only in this throwaway copy; installing
    // it changes the copy's bytes, so the preservation baseline is taken
    // after injection.
    {
        var raw = try sqlite.Database.open(source_path);
        defer raw.deinit();
        try raw.exec(
            \\create unique index migration_fault
            \\on _zova_meta (case when key = 'magic' or value = '10' then 1 end)
        );
    }
    const source_before = try fileSha256(source_path);

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try std.fmt.bufPrintSentinel(&dest_buffer, ".zig-cache/tmp/{s}/never-published.zova", .{tmp.sub_path[0..]}, 0);

    try std.testing.expectError(error.Constraint, zova.migrateDatabase(source_path, dest_path, .{}));

    // The source hash is unchanged and nothing was published.
    const source_fail_after = try fileSha256(source_path);
    try std.testing.expectEqualSlices(u8, &source_before, &source_fail_after);
    const dest_exists = blk: {
        std.Io.Dir.cwd().access(io(), dest_path, .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => return err,
        };
        break :blk true;
    };
    try std.testing.expect(!dest_exists);

    // No staging leftovers either.
    var dir_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try std.fmt.bufPrint(&dir_path_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    var dir = try std.Io.Dir.cwd().openDir(io(), dir_path, .{ .iterate = true });
    defer dir.close(io());
    var iterator = dir.iterate();
    while (try iterator.next(io())) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, entry.name, ".migrate-") == null);
        try std.testing.expect(std.mem.indexOf(u8, entry.name, ".migration-recovery") == null);
    }
}

fn copyFixtureInto(destination_path: [:0]const u8, fixture_name: []const u8) !void {
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try std.fmt.bufPrintSentinel(&source_buffer, "{s}/{s}", .{ fixture_dir, fixture_name }, 0);

    try std.Io.Dir.cwd().copyFile(source_path, std.Io.Dir.cwd(), destination_path, io(), .{});
}

test "migrateDatabase cleans up after a fault at every phase boundary" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const points = [_]zova.MigrateFaultPoint{
        .after_destination_reservation,
        .after_main_copy,
        .after_main_migration,
        .after_store_copy,
        .after_store_migration,
        .after_validation,
        .after_store_publication,
        .before_main_publication,
    };

    const FaultHook = struct {
        var target: ?zova.MigrateFaultPoint = null;
        var target_occurrence: usize = 1;
        var counter: usize = 0;

        fn fire(point: zova.MigrateFaultPoint) zova.Error!void {
            if (target != null and target.? == point) {
                counter += 1;
                if (counter == target_occurrence) return error.CantOpen;
            }
        }

        fn reset(occurrence: usize) void {
            target_occurrence = occurrence;
            counter = 0;
        }
    };

    for (points) |point| {
        const is_per_store = point == .after_store_copy or point == .after_store_migration or point == .after_store_publication;
        const max_occurrence: usize = if (is_per_store) 3 else 1;
        for (1..max_occurrence + 1) |occurrence| {
            // Per-point staging directory so leftover assertions are exact.
            var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const set_dir = if (is_per_store)
                try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/fault-{s}-{d}", .{
                    tmp.sub_path[0..],
                    @tagName(point),
                    occurrence,
                })
            else
                try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/fault-{s}", .{
                    tmp.sub_path[0..],
                    @tagName(point),
                });
            try std.Io.Dir.cwd().createDirPath(io(), set_dir);

            const members = [_][]const u8{
                "bound-main-format-9.zova",
                "bound-main-format-9.objects.zova",
                "bound-main-format-9.vectors.zova",
                "bound-main-format-9.graphs.zova",
            };
            inline for (members) |name| {
                var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
                try copyFixtureInto(member_path, name);
            }

            var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const source_main = try std.fmt.bufPrintSentinel(&source_buffer, "{s}/bound-main-format-9.zova", .{set_dir}, 0);

            // Relocate bindings into this directory (caller concern before migration).
            {
                var raw = try sqlite.Database.open(source_main);
                defer raw.deinit();
                inline for (.{
                    .{ .role = "object_store", .suffix = "objects" },
                    .{ .role = "vector_store", .suffix = "vectors" },
                    .{ .role = "graph_store", .suffix = "graphs" },
                }) |entry| {
                    var update = try raw.prepare("update _zova_bound_stores set path = ?1 where role = ?2");
                    defer update.deinit();
                    var sibling_buffer: [std.fs.max_path_bytes]u8 = undefined;
                    const sibling = try std.fmt.bufPrintSentinel(&sibling_buffer, "{s}/bound-main-format-9.{s}.zova", .{ set_dir, entry.suffix }, 0);
                    try update.bindText(1, sibling);
                    try update.bindText(2, entry.role);
                    _ = try update.step();
                }
            }

            var hashes: [members.len][32]u8 = undefined;
            inline for (members, 0..) |name, index| {
                var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
                hashes[index] = try fileSha256(member_path);
            }

            var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const dest_main = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/migrated-set.zova", .{set_dir}, 0);

            FaultHook.reset(occurrence);
            FaultHook.target = point;

            try std.testing.expectError(
                error.CantOpen,
                zova.migrateDatabaseInternal(std.testing.allocator, source_main, dest_main, .{}, zova.bundledExtensionRegistry(), FaultHook.fire),
            );

            FaultHook.target = null;

            // Every source file is byte-identical after the failed attempt.
            inline for (members, 0..) |name, index| {
                var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
                const member_after = try fileSha256(member_path);
                try std.testing.expectEqualSlices(u8, &hashes[index], &member_after);
            }

            // The directory contains exactly the four sources: no destination
            // main, no published stores or placeholders, no staging leftovers.
            var dir = try std.Io.Dir.cwd().openDir(io(), set_dir, .{ .iterate = true });
            defer dir.close(io());
            var seen: usize = 0;
            var iterator = dir.iterate();
            while (try iterator.next(io())) |entry| {
                seen += 1;
                var matched = false;
                inline for (members) |name| {
                    if (std.mem.eql(u8, entry.name, name)) matched = true;
                }
                try std.testing.expect(matched);
            }
            try std.testing.expectEqual(@as(usize, members.len), seen);
        }
    }
}

test "migration rejects bound stores whose role mismatches the binding with verify disabled" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const set_dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/role-mismatch", .{tmp.sub_path[0..]});
    try std.Io.Dir.cwd().createDirPath(io(), set_dir);

    const members = [_][]const u8{
        "bound-main-format-9.zova",
        "bound-main-format-9.objects.zova",
        "bound-main-format-9.vectors.zova",
        "bound-main-format-9.graphs.zova",
    };
    inline for (members) |name| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        try copyFixtureInto(member_path, name);
    }

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_main = try std.fmt.bufPrintSentinel(&source_buffer, "{s}/bound-main-format-9.zova", .{set_dir}, 0);

    // Relocate bindings into this directory.
    {
        var raw = try sqlite.Database.open(source_main);
        defer raw.deinit();
        inline for (.{
            .{ .role = "object_store", .suffix = "objects" },
            .{ .role = "vector_store", .suffix = "vectors" },
            .{ .role = "graph_store", .suffix = "graphs" },
        }) |entry| {
            var update = try raw.prepare("update _zova_bound_stores set path = ?1 where role = ?2");
            defer update.deinit();
            var sibling_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const sibling = try std.fmt.bufPrintSentinel(&sibling_buffer, "{s}/bound-main-format-9.{s}.zova", .{ set_dir, entry.suffix }, 0);
            try update.bindText(1, sibling);
            try update.bindText(2, entry.role);
            _ = try update.step();
        }
    }

    // Tamper the objects store to claim it is a vector_store. The store files
    // carry every private schema, so self-validation would still pass, but the
    // binding requires object_store. With verify = false the mismatch must
    // still be caught in preflight under the lock.
    {
        var tamper_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const tamper_path = try std.fmt.bufPrintSentinel(&tamper_buffer, "{s}/bound-main-format-9.objects.zova", .{set_dir}, 0);
        var raw = try sqlite.Database.open(tamper_path);
        defer raw.deinit();
        try raw.exec("update _zova_meta set value = 'vector_store' where key = 'store_role'");
    }

    var hash_buffer: [members.len][32]u8 = undefined;
    inline for (members, 0..) |name, index| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        hash_buffer[index] = try fileSha256(member_path);
    }

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_main = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/migrated-set.zova", .{set_dir}, 0);

    try std.testing.expectError(
        error.BoundStoreInvalid,
        zova.migrateDatabaseInternal(std.testing.allocator, source_main, dest_main, .{ .verify = false }, zova.bundledExtensionRegistry(), null),
    );

    // Source hashes unchanged, nothing published, no staging leftovers.
    inline for (members, 0..) |name, index| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        const after = try fileSha256(member_path);
        try std.testing.expectEqualSlices(u8, &hash_buffer[index], &after);
    }

    var dir = try std.Io.Dir.cwd().openDir(io(), set_dir, .{ .iterate = true });
    defer dir.close(io());
    var seen: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next(io())) |entry| {
        seen += 1;
        var matched = false;
        inline for (members) |name| {
            if (std.mem.eql(u8, entry.name, name)) matched = true;
        }
        try std.testing.expect(matched);
    }
    try std.testing.expectEqual(@as(usize, members.len), seen);
}

test "collectMigrationBindings does not leak on allocation failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const set_dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/oom-bindings", .{tmp.sub_path[0..]});
    try std.Io.Dir.cwd().createDirPath(io(), set_dir);

    const members = [_][]const u8{
        "bound-main-format-9.zova",
        "bound-main-format-9.objects.zova",
        "bound-main-format-9.vectors.zova",
        "bound-main-format-9.graphs.zova",
    };
    inline for (members) |name| {
        var member_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const member_path = try std.fmt.bufPrintSentinel(&member_buffer, "{s}/{s}", .{ set_dir, name }, 0);
        try copyFixtureInto(member_path, name);
    }

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_main = try std.fmt.bufPrintSentinel(&source_buffer, "{s}/bound-main-format-9.zova", .{set_dir}, 0);

    // Relocate bindings as done for normal bound-set migration tests.
    {
        var raw = try sqlite.Database.open(source_main);
        defer raw.deinit();
        inline for (.{
            .{ .role = "object_store", .suffix = "objects" },
            .{ .role = "vector_store", .suffix = "vectors" },
            .{ .role = "graph_store", .suffix = "graphs" },
        }) |entry| {
            var update = try raw.prepare("update _zova_bound_stores set path = ?1 where role = ?2");
            defer update.deinit();
            var sibling_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const sibling = try std.fmt.bufPrintSentinel(&sibling_buffer, "{s}/bound-main-format-9.{s}.zova", .{ set_dir, entry.suffix }, 0);
            try update.bindText(1, sibling);
            try update.bindText(2, entry.role);
            _ = try update.step();
        }
    }

    // Each binding needs 5 allocations; 3 bindings need 15. Test every
    // failing point plus one past the end to exercise the success path.
    var fail_index: usize = 0;
    while (fail_index < 20) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var out: [3]zova.MigrateBindingPlan = undefined;
        var count: usize = 0;
        const result = zova.collectMigrationBindings(failing.allocator(), source_main, .read_only, &out, &count);
        if (result) |_| {
            // Success: free what was allocated and verify no leak.
            for (out[0..count]) |*binding| binding.deinit(failing.allocator());
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            // Prior completed bindings must be freed by the caller; the failing
            // binding's partial allocations are freed by errdefer inside
            // collectMigrationBindings.
            for (out[0..count]) |*binding| binding.deinit(failing.allocator());
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
}
