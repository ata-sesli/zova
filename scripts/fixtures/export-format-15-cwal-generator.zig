//! Format-15 journal-mode and CWAL fixture exporter for the 2.0 migrate tests.
//!
//! This program must be compiled against an unmodified checkout of the
//! released `v1.6.0` tag built with `-Dexperimental-cwal`; never against
//! current development sources. See
//! `scripts/export-format-15-cwal-fixtures.sh` for the supported invocation.
//!
//! Usage: export-format-15-cwal-fixtures <output-directory>
const std = @import("std");
const zova = @import("zova");

const populated_user_sql =
    \\create table user_documents (
    \\  id integer primary key,
    \\  title text not null,
    \\  body text not null,
    \\  word_count integer not null default 0,
    \\  created_at_unix integer not null
    \\);
    \\create index user_documents_title_idx on user_documents (title);
    \\create unique index user_documents_created_idx on user_documents (created_at_unix, id);
    \\create view user_document_titles as select id, title from user_documents order by id;
    \\create trigger user_documents_touch after insert on user_documents begin
    \\  update user_documents set word_count = length(new.body) where id = new.id;
    \\end;
    \\create table user_settings (
    \\  key text primary key,
    \\  value text not null
    \\) without rowid;
;

fn populateUserSql(db: *zova.Database) !void {
    try db.exec(populated_user_sql);

    var insert = try db.prepare(
        "insert into user_documents (title, body, created_at_unix) values (?, ?, ?)",
    );
    defer insert.deinit();

    const rows = [_]struct { title: []const u8, body: []const u8, at: i64 }{
        .{ .title = "alpha", .body = "alpha document body", .at = 1750000000 },
        .{ .title = "beta", .body = "beta document body with more words", .at = 1750000100 },
        .{ .title = "gamma", .body = "gamma", .at = 1750000200 },
    };

    for (rows) |row| {
        try insert.reset();
        try insert.bindText(1, row.title);
        try insert.bindText(2, row.body);
        try insert.bindInt64(3, row.at);
        _ = try insert.step();
    }

    var settings = try db.prepare("insert into user_settings (key, value) values (?, ?)");
    defer settings.deinit();

    const settings_rows = [_]struct { key: []const u8, value: []const u8 }{
        .{ .key = "theme", .value = "dark;light\nwith\ndelimiter" },
        .{ .key = "language", .value = "en-US" },
    };
    for (settings_rows) |row| {
        try settings.reset();
        try settings.bindText(1, row.key);
        try settings.bindText(2, row.value);
        _ = try settings.step();
    }
}

fn writeObjects(db: *zova.Database, alloc: std.mem.Allocator, bound_store: bool) !zova.ObjectId {
    // Small single-chunk payloads.
    const small_payloads = [_][]const u8{
        "first object payload: small enough for a single chunk.",
        "second object payload with modest size.",
    };

    var second_small_id: zova.ObjectId = undefined;
    for (small_payloads, 0..) |payload, index| {
        var writer = try db.objectWriter(alloc);
        defer writer.deinit();
        try writer.write(payload);
        const id = try writer.finish();
        if (index == 1) second_small_id = id;
    }

    // One deterministic multi-chunk payload well beyond the 64 KiB maximum
    // chunk size so manifest ordering, offsets/ranges, and repeated chunk rows
    // are represented in the fixture evidence.
    const large_size = 320 * 1024;
    const large_payload = try alloc.alloc(u8, large_size);
    defer alloc.free(large_payload);

    var state: u32 = 0x9e3779b9;
    for (large_payload) |*byte| {
        state = state *% 1664525 +% 1013904223;
        byte.* = @truncate(state >> 16);
    }

    var writer = try db.objectWriter(alloc);
    defer writer.deinit();
    try writer.write(large_payload);
    const large_id = try writer.finish();

    // With a bound store, object bytes live in the attached object_store
    // schema instead of main.
    const count_sql: [:0]const u8 = if (bound_store)
        "select count(*) from object_store._zova_object_chunks where object_id = ?"
    else
        "select count(*) from _zova_object_chunks where object_id = ?";
    var chunk_count = try db.prepare(count_sql);
    defer chunk_count.deinit();
    try chunk_count.bindBlob(1, &large_id);
    _ = try chunk_count.step();
    const chunks = chunk_count.columnInt64(0);
    if (chunks < 2) {
        std.debug.print("error: multi-chunk object produced only {d} chunk(s)\n", .{chunks});
        return error.MultiChunkObjectExpected;
    }

    return second_small_id;
}

fn hexId(out: *[64]u8, id: zova.ObjectId) []const u8 {
    const digits = "0123456789abcdef";
    for (id, 0..) |byte, index| {
        out[index * 2] = digits[byte >> 4];
        out[index * 2 + 1] = digits[byte & 0x0f];
    }
    return out;
}

fn putVectorRows(
    db: *zova.Database,
    comptime element: std.meta.Tag(zova.VectorValuesConst),
    collection: []const u8,
    inputs: []const zova.VectorInput,
) !void {
    _ = element;
    try db.putVectors(collection, inputs);
}

fn populateVectors(db: *zova.Database) !void {
    try db.createVectorCollection("embeddings_f32", .{
        .dimensions = 4,
        .metric = .cosine,
        .element_type = .f32,
    });
    try db.createVectorCollection("embeddings_f16", .{
        .dimensions = 4,
        .metric = .l2,
        .element_type = .f16,
    });
    try db.createVectorCollection("embeddings_i8", .{
        .dimensions = 4,
        .metric = .cosine,
        .element_type = .i8,
    });

    const f32_rows = [_]zova.VectorInput{
        .{ .id = "f32-a", .values = .{ .f32 = &.{ 0.25, -0.5, 1.0, 2.0 } } },
        .{ .id = "f32-b", .values = .{ .f32 = &.{ -1.5, 0.125, 0.75, -2.25 } } },
    };
    try putVectorRows(db, .f32, "embeddings_f32", &f32_rows);

    // IEEE 754 binary16 bit patterns transported as u16.
    const f16_rows = [_]zova.VectorInput{
        .{ .id = "f16-a", .values = .{ .f16 = &.{ 0x3c00, 0xbc00, 0x4200, 0xc200 } } },
        .{ .id = "f16-b", .values = .{ .f16 = &.{ 0x3800, 0xb800, 0x4000, 0x4400 } } },
    };
    try putVectorRows(db, .f16, "embeddings_f16", &f16_rows);

    const i8_rows = [_]zova.VectorInput{
        .{ .id = "i8-a", .values = .{ .i8 = &.{ 12, -34, 56, -78 } } },
        .{ .id = "i8-b", .values = .{ .i8 = &.{ -100, 100, 7, -7 } } },
    };
    try putVectorRows(db, .i8, "embeddings_i8", &i8_rows);
}

fn populateGraphs(db: *zova.Database, object_target_hex: []const u8) !void {
    try db.createGraph("social");
    try db.createGraph("workflow");

    try db.putGraphNode(.{
        .graph_name = "social",
        .node_id = "alice",
        .kind = "person",
        .target_type = .record,
        .target_namespace = "user_documents",
        .target_ref = "1",
    });
    try db.putGraphNode(.{
        .graph_name = "social",
        .node_id = "bob",
        .kind = "person",
        .target_type = .object,
        .target_namespace = "objects",
        .target_ref = object_target_hex,
    });

    var social_keys: [2]i64 = undefined;
    try db.putGraphEdgesKeyed(&.{
        .{ .graph_name = "social", .from_node_id = "alice", .edge_type = "knows", .to_node_id = "bob" },
        .{ .graph_name = "social", .from_node_id = "bob", .edge_type = "follows", .to_node_id = "alice" },
    }, &social_keys);

    try db.replaceGraphEdgePayloads("social", &.{
        .{ .edge_key = social_keys[0], .payload = "edge payload knows" },
        .{ .edge_key = social_keys[1], .payload = "edge payload follows" },
    });

    try db.putGraphNode(.{
        .graph_name = "workflow",
        .node_id = "start",
        .kind = "state",
    });
    try db.putGraphNode(.{
        .graph_name = "workflow",
        .node_id = "done",
        .kind = "state",
    });

    var workflow_keys: [1]i64 = undefined;
    try db.putGraphEdgesKeyed(&.{
        .{ .graph_name = "workflow", .from_node_id = "start", .edge_type = "transitions-to", .to_node_id = "done" },
    }, &workflow_keys);
}

const Mode = enum { delete, wal, cwal };

fn finishMode(db: *zova.Database, mode: Mode) !void {
    if (mode == .delete) return;
    _ = try db.setJournalMode(.wal);
    if (mode == .cwal) try db.setCommitProtocol(.cwal);
}

fn createPopulatedDatabase(path: [:0]const u8, alloc: std.mem.Allocator, mode: Mode) !void {
    var db = try zova.Database.create(path);
    defer db.deinit();

    try populateUserSql(&db);
    try db.installExtension("trgm");
    const object_target_id = try writeObjects(&db, alloc, false);
    var target_hex_buffer: [64]u8 = undefined;
    try populateGraphs(&db, hexId(&target_hex_buffer, object_target_id));
    try populateVectors(&db);
    try finishMode(&db, mode);
    try db.kvPut("settings", "mode", @tagName(mode));
}

const BoundSetPaths = struct {
    main: [:0]const u8,
    objects: [:0]const u8,
    vectors: [:0]const u8,
    graphs: ?[:0]const u8,
};

fn createBoundSet(paths: BoundSetPaths, alloc: std.mem.Allocator, mode: Mode) !void {
    try zova.createObjectStore(paths.objects);
    try zova.createVectorStore(paths.vectors);
    if (paths.graphs) |graphs| try zova.createGraphStore(graphs);

    var main_db = try zova.Database.create(paths.main);
    defer main_db.deinit();

    try main_db.bindObjectStore(paths.objects);
    try main_db.bindVectorStore(paths.vectors);
    if (paths.graphs) |graphs| try main_db.bindGraphStore(graphs);

    try populateUserSql(&main_db);
    try main_db.installExtension("trgm");
    const bound_object_target_id = try writeObjects(&main_db, alloc, true);
    var bound_target_hex_buffer: [64]u8 = undefined;
    try populateGraphs(&main_db, hexId(&bound_target_hex_buffer, bound_object_target_id));
    try populateVectors(&main_db);
    try finishMode(&main_db, mode);
    // One more write per member under the final mode, so a CWAL set records
    // cross commits of its own.
    try main_db.kvPut("settings", "mode", @tagName(mode));
    _ = try main_db.putObject("written under the final commit protocol");
    try main_db.putVectors("embeddings_f32", &.{.{ .id = "f32-final", .values = .{ .f32 = &.{ 1, 2, 3, 4 } } }});
}

fn copyFile(io: std.Io, from: []const u8, to: []const u8) !void {
    try std.Io.Dir.cwd().copyFile(from, std.Io.Dir.cwd(), to, io, .{});
}

/// Build a cwal-1 set whose WALs hold a torn cross commit: the object store
/// is imaged after cross commit 1, main and the vector store after cross
/// commit 2. Recovery by 1.6.0 would roll main back to commit 1.
fn createTornSet(io: std.Io, alloc: std.mem.Allocator) !void {
    const paths = BoundSetPaths{
        .main = "cwal1-torn.zova",
        .objects = "cwal1-torn.objects.zova",
        .vectors = "cwal1-torn.vectors.zova",
        .graphs = null,
    };
    // Build the live set in a subdirectory under the same relative names, so
    // the imaged main records sibling paths.
    try std.Io.Dir.cwd().createDirPath(io, "torn-live");
    try std.process.setCurrentPath(io, "torn-live");
    try createBoundSet(paths, alloc, .cwal);
    {
        var db = try zova.Database.open(paths.main);
        defer db.deinit();
        if (db.commitProtocol() != .cwal) return error.NotCwal;
        _ = try db.putObject("torn cross commit 1");
        try copyFile(io, paths.objects, "../cwal1-torn.objects.zova");
        try copyFile(io, "cwal1-torn.objects.zova-wal", "../cwal1-torn.objects.zova-wal");
        _ = try db.putObject("torn cross commit 2");
        for ([_][]const u8{ paths.main, paths.vectors }) |name| {
            var from_buffer: [256]u8 = undefined;
            var to_buffer: [256]u8 = undefined;
            try copyFile(io, name, try std.fmt.bufPrint(&to_buffer, "../{s}", .{name}));
            const wal = try std.fmt.bufPrint(&from_buffer, "{s}-wal", .{name});
            std.Io.Dir.cwd().access(io, wal, .{}) catch continue;
            try copyFile(io, wal, try std.fmt.bufPrint(&to_buffer, "../{s}", .{wal}));
        }
    }
    try std.process.setCurrentPath(io, "..");
}

pub fn main(init: std.process.Init) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const args = try init.minimal.args.toSlice(alloc);
    if (args.len != 2) return 2;

    // Run from inside the output directory so bound stores are recorded as
    // stable relative sibling names instead of absolute temporary paths.
    try std.process.setCurrentPath(init.io, args[1]);

    try createPopulatedDatabase("format-15-wal.zova", alloc, .wal);
    try createBoundSet(.{
        .main = "bound-wal-format-15.zova",
        .objects = "bound-wal-format-15.objects.zova",
        .vectors = "bound-wal-format-15.vectors.zova",
        .graphs = "bound-wal-format-15.graphs.zova",
    }, alloc, .wal);
    try createPopulatedDatabase("cwal1-one.zova", alloc, .cwal);
    try createBoundSet(.{
        .main = "cwal1-clean.zova",
        .objects = "cwal1-clean.objects.zova",
        .vectors = "cwal1-clean.vectors.zova",
        .graphs = null,
    }, alloc, .cwal);
    try createTornSet(init.io, alloc);
    return 0;
}
