//! Format-16 state fixture exporter (M-F16): the format-16 storage added
//! after the first format-16 fixtures (#358), in a cwal-2 set and a plain-WAL
//! set: prepared-transaction outcomes, change tracking, online index build
//! state and a named bound store.
//!
//! Format 16 is unreleased, so this program is compiled against the commit
//! `scripts/export-format-16-state-fixtures.sh` names, never against later
//! development sources. It replaces `src/online_index_benchmark.zig` there,
//! so it can drive the internal online index build (#412). The files it
//! writes are retained as they are and never regenerated.
//!
//! Usage: export-format-16-state-fixtures <output-directory>
//!
//! Every member of both sets is in WAL mode through the native API (#465);
//! the program sets no journal mode itself.
const std = @import("std");
const zova = @import("zova.zig");
const online = @import("online_index.zig");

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

/// More documents, written while the table is tracked: inserts (each with
/// its trigger's update), an update and a delete, in separate revisions.
fn writeTrackedChanges(db: *zova.Database) !void {
    var insert = try db.prepare("insert into user_documents (title, body, created_at_unix) values (?, ?, ?)");
    defer insert.deinit();
    for (0..12) |i| {
        var title: [32]u8 = undefined;
        var body: [64]u8 = undefined;
        try insert.reset();
        try insert.bindText(1, try std.fmt.bufPrint(&title, "tracked {d:0>2}", .{i}));
        try insert.bindText(2, try std.fmt.bufPrint(&body, "tracked document body number {d}", .{i}));
        try insert.bindInt64(3, 1750001000 + @as(i64, @intCast(i)) * 60);
        _ = try insert.step();
    }
    try db.exec("update user_documents set title = 'beta (edited)' where title = 'beta'");
    try db.exec("delete from user_documents where title = 'gamma'");
}

/// Change tracking and online index builds, on either commit protocol:
/// - `user_documents` tracked, with consumer `app` acknowledged part way;
/// - `user_documents_words_idx` built online to completion (no state row);
/// - `user_documents_recent_idx` (tracked table, `owns_tracking = 0`) and
///   `user_settings_value_idx` (untracked table, `owns_tracking = 1`)
///   interrupted after their first batches: each leaves its `building`
///   state row and a valid partial index.
fn populateTrackingAndBuilds(db: *zova.Database, alloc: std.mem.Allocator) !void {
    try db.trackTable("user_documents", .{ .keys = 1 << 20, .bytes = 1 << 30 });
    _ = try db.registerTrackingConsumer("user_documents", "app", .{});
    try writeTrackedChanges(db);
    try db.acknowledgeTracking("user_documents", "app", 6);

    const tracker = db.tracker orelse return error.NoTracker;
    const one = online.Options{ .initial_batch = 1, .min_batch = 1, .max_batch = 1 };
    {
        const build = (try online.Build.start(alloc, &db.sqlite_db, tracker, "CREATE INDEX user_documents_words_idx ON user_documents(word_count DESC, title COLLATE NOCASE)", .{})).?;
        defer build.deinit();
        try build.run();
    }
    {
        const build = (try online.Build.start(alloc, &db.sqlite_db, tracker, "CREATE INDEX user_documents_recent_idx ON user_documents(created_at_unix DESC, title) WHERE word_count > 20", one)).?;
        defer build.deinit();
        if (build.owns_tracking) return error.UnexpectedOwnership;
        for (0..3) |_| if (try build.step()) return error.BuildFinished;
    }
    {
        const build = (try online.Build.start(alloc, &db.sqlite_db, tracker, "CREATE INDEX user_settings_value_idx ON user_settings(value DESC)", one)).?;
        defer build.deinit();
        if (!build.owns_tracking) return error.UnexpectedOwnership;
        if (try build.step()) return error.BuildFinished;
    }
    // A write after the interruptions: SQLite maintains the partial indexes
    // and the log records it for the builds' consumers.
    try db.exec("insert into user_settings (key, value) values ('after-build', 'written after the builds stopped')");
    try db.exec("update user_documents set body = body || ' (after the builds stopped)' where title = 'tracked 03'");
}

fn xid(byte: u8) zova.PreparedXid {
    var id: zova.PreparedXid = @splat(0);
    id[0] = 0x16;
    id[15] = byte;
    return id;
}

/// Three resolved prepared transactions: committed and aborted on main,
/// committed on the named object store `archive` (its outcome row is on
/// that store, its lowest write member). Nothing stays prepared, so no
/// sidecar remains.
fn populateOutcomes(db: *zova.Database) !void {
    try db.beginPreparable(.{ .writes = &.{.main} });
    try db.exec("insert into user_settings (key, value) values ('prepared', 'committed through a prepare')");
    try db.prepareTransaction(xid(1));
    if (!(try db.resolvePrepared(xid(1), .commit)).recorded) return error.NotRecorded;

    try db.beginPreparable(.{ .writes = &.{.main} });
    try db.exec("insert into user_settings (key, value) values ('aborted', 'never visible')");
    try db.prepareTransaction(xid(2));
    if (!(try db.resolvePrepared(xid(2), .abort)).recorded) return error.NotRecorded;

    const archive: zova.PreparedMember = .{ .store = .{ .kind = .object, .name = "archive" } };
    try db.beginPreparable(.{ .writes = &.{archive} });
    _ = try (try (try db.storeView(.object, "archive")).objects()).putObject("archived through a prepare");
    try db.prepareTransaction(xid(3));
    if (!(try db.resolvePrepared(xid(3), .commit)).recorded) return error.NotRecorded;
}

const SetPaths = struct {
    main: [:0]const u8,
    objects: [:0]const u8,
    vectors: [:0]const u8,
    graphs: [:0]const u8,
    archive: ?[:0]const u8 = null,
};

fn createStateSet(paths: SetPaths, protocol: zova.Database.CommitProtocol, mode: []const u8, alloc: std.mem.Allocator) !void {
    try zova.createObjectStore(paths.objects);
    try zova.createVectorStore(paths.vectors);
    try zova.createGraphStore(paths.graphs);
    if (paths.archive) |p| try zova.createObjectStore(p);

    var db = try zova.Database.createWithOptions(paths.main, .{ .commit_protocol = protocol });
    defer db.deinit();
    try db.bindObjectStore(paths.objects);
    try db.bindVectorStore(paths.vectors);
    try db.bindGraphStore(paths.graphs);
    if (paths.archive) |p| try db.bindNamedStore(.object, "archive", p);
    if (db.commitProtocol() != protocol) return error.WrongProtocol;

    try populateUserSql(&db);
    try db.installExtension("trgm");
    const object_target_id = try writeObjects(&db, alloc, true);
    var target_hex_buffer: [64]u8 = undefined;
    try populateGraphs(&db, hexId(&target_hex_buffer, object_target_id));
    try populateVectors(&db);
    if (paths.archive != null) {
        _ = try (try (try db.storeView(.object, "archive")).objects()).putObject("archive store object");
        try populateOutcomes(&db);
    }
    try populateTrackingAndBuilds(&db, alloc);
    // One commit over main, the object and the vector store.
    try db.begin();
    try db.kvPut("settings", "mode", mode);
    _ = try db.putObject("written in one commit over three members");
    try db.putVectors("embeddings_f32", &.{.{ .id = "f32-final", .values = .{ .f32 = &.{ 1, 2, 3, 4 } } }});
    try db.commit();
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

    try createStateSet(.{
        .main = "cwal2-state-format-16.zova",
        .objects = "cwal2-state-format-16.objects.zova",
        .vectors = "cwal2-state-format-16.vectors.zova",
        .graphs = "cwal2-state-format-16.graphs.zova",
        .archive = "cwal2-state-format-16.archive.objects.zova",
    }, .cwal, "cwal-2", alloc);
    try createStateSet(.{
        .main = "wal-state-format-16.zova",
        .objects = "wal-state-format-16.objects.zova",
        .vectors = "wal-state-format-16.vectors.zova",
        .graphs = "wal-state-format-16.graphs.zova",
    }, .plain_wal, "wal", alloc);
    return 0;
}
