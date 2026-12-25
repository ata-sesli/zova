//! Exporter of format-16 files without CWAL as Zova 2.0.0-alpha.1 wrote them
//! (#687): a plain-WAL set with named stores, and a backup. Later versions
//! read both only to migrate or restore them.
//!
//! This program is compiled against the `v2.0.0-alpha.1` tag, never against
//! later sources (`scripts/export-format-16-alpha1-fixtures.sh`). It replaces
//! `src/online_index_benchmark.zig` there. The files it writes are retained
//! as they are and never regenerated.
//!
//! Usage: export-format-16-alpha1-fixtures <output-directory>
const std = @import("std");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");

fn populate(db: *zova.Database, mode: []const u8) !void {
    try db.exec(
        \\create table user_documents (id integer primary key, title text not null);
        \\create index user_documents_title_idx on user_documents (title);
        \\insert into user_documents (title) values ('alpha'), ('beta'), ('gamma');
    );
    try db.kvPut("settings", "mode", mode);
    _ = try db.putObject("object of the default store");
    try db.createGraph("links");
    try db.putGraphNode(.{ .graph_name = "links", .node_id = "a", .kind = "page" });
    try db.putGraphNode(.{ .graph_name = "links", .node_id = "b", .kind = "page" });
    try db.putGraphEdge(.{ .graph_name = "links", .from_node_id = "a", .edge_type = "to", .to_node_id = "b" });
}

pub fn main(init: std.process.Init) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const args = try init.minimal.args.toSlice(arena_state.allocator());
    if (args.len != 2) return 2;
    // Store rows then name bare sibling files.
    try std.process.setCurrentPath(init.io, args[1]);

    {
        try zova.createObjectStore("alpha1-named-format-16.objects.zova");
        try zova.createObjectStore("alpha1-named-format-16.archive.objects.zova");
        try zova.createVectorStore("alpha1-named-format-16.images.vectors.zova");
        {
            // A table of the application inside a store file.
            var store = try sqlite.Database.open("alpha1-named-format-16.archive.objects.zova");
            defer store.deinit();
            try store.exec("create table labels(x); insert into labels values ('kept')");
        }
        var db = try zova.Database.createWithOptions("alpha1-named-format-16.zova", .{ .commit_protocol = .plain_wal });
        defer db.deinit();
        try db.bindObjectStore("alpha1-named-format-16.objects.zova");
        try db.bindNamedStore(.object, "archive", "alpha1-named-format-16.archive.objects.zova");
        try db.bindNamedStore(.vector, "images", "alpha1-named-format-16.images.vectors.zova");
        try populate(&db, "plain");
        _ = try (try (try db.storeView(.object, "archive")).objects()).putObject("object of the archive store");
        const images = try (try db.storeView(.vector, "images")).vectors();
        try images.createVectorCollection("pictures", .{ .dimensions = 2, .metric = .l2 });
        try images.putVector("pictures", "p", .{ .f32 = &.{ 3, 4 } });
    }
    {
        var db = try zova.Database.create("source.zova");
        defer db.deinit();
        if (db.commitProtocol() != .cwal) return error.WrongProtocol;
        try populate(&db, "backup");
        try db.createVectorCollection("embeddings", .{ .dimensions = 2, .metric = .l2 });
        try db.putVector("embeddings", "a", .{ .f32 = &.{ 1, 2 } });
        try db.backupTo("alpha1-backup-format-16.zova", .{});
    }
    return 0;
}
