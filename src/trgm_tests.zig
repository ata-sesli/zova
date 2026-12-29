const std = @import("std");
const sqlite = @import("sqlite.zig");
const test_support = @import("zova_test_support.zig");
const trgm = @import("trgm.zig");
const zova = @import("zova.zig");

const expectAggregatesKeepText = test_support.expectAggregatesKeepText;
const testingDbPath = test_support.testingDbPath;

test "bundled trgm installs checks searches drops and reinstalls" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "trgm-lifecycle.zova");

    var db = try zova.Database.create(db_path);
    defer db.deinit();

    try db.installExtension("trgm");

    var info = try db.extensionInfo(std.testing.allocator, "trgm");
    defer info.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("trgm", info.name);
    try std.testing.expectEqualStrings("0.1.0", info.version);
    try std.testing.expectEqualStrings("_zova_ext_trgm_", info.storage_prefix);

    try db.checkExtension("trgm");
    try execSql(&db, "select zova_trgm_create_index('docs')");
    try execSql(&db, "select zova_trgm_put('docs', 'doc:1', 'record', 'messages', '1', 'attachment upload failed')");
    try execSql(&db, "select zova_trgm_put('docs', 'doc:2', 'record', 'messages', '2', 'database opened successfully')");
    try execSql(&db, "select zova_trgm_put('docs', 'doc:3', 'external', null, 'https://example.test', 'receipt processor')");

    {
        var stmt = try db.prepare(
            \\select document_id, target_type, target_namespace, target_ref, score
            \\from zova_trgm_search
            \\where index_name = 'docs'
            \\  and query = 'attachement failed'
            \\  and "limit" = 1
            \\order by rank
        );
        defer stmt.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
        try std.testing.expectEqualStrings("doc:1", stmt.columnText(0));
        try std.testing.expectEqualStrings("record", stmt.columnText(1));
        try std.testing.expectEqualStrings("messages", stmt.columnText(2));
        try std.testing.expectEqualStrings("1", stmt.columnText(3));
        try std.testing.expect(stmt.columnDouble(4) > 0.20);
        try std.testing.expectEqual(sqlite.Step.done, try stmt.step());
    }

    try db.dropExtension("trgm");
    try std.testing.expectError(error.ExtensionNotFound, db.extensionInfo(std.testing.allocator, "trgm"));
    try db.installExtension("trgm");
    try db.checkExtension("trgm");
}

test "trgm similarity documents typo punctuation case and utf8 behavior" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "trgm-similarity.zova");

    var db = try zova.Database.create(db_path);
    defer db.deinit();
    try db.installExtension("trgm");

    try expectSimilarity(&db, "attachment", "attachement", 0.50, 1.0);
    try expectSimilarity(&db, "receipt", "reciept", 0.35, 1.0);
    try expectSimilarity(&db, "database", "databse", 0.45, 1.0);
    try expectSimilarity(&db, "", "", 1.0, 1.0);
    try expectSimilarity(&db, "", "hello", 0.0, 0.0);
    try expectSimilarity(&db, "Hello, WORLD", "hello world", 1.0, 1.0);
    try expectSimilarity(&db, "İstanbul", "İstanbul", 1.0, 1.0);
}

test "trgm handles short strings and moderate document counts deterministically" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "trgm-short-moderate.zova");

    var db = try zova.Database.create(db_path);
    defer db.deinit();
    try db.installExtension("trgm");
    try execSql(&db, "select zova_trgm_create_index('docs')");

    try putWithBoundArgs(&db, "docs", "short:a", "record", "messages", "short:a", "a");
    try putWithBoundArgs(&db, "docs", "short:ab", "record", "messages", "short:ab", "ab");
    try putWithBoundArgs(&db, "docs", "short:abc", "record", "messages", "short:abc", "abc");
    try expectSearchIds(&db, "docs", "ab", 3, 0.0, &.{ "short:ab", "short:abc", "short:a" });

    var index: usize = 0;
    while (index < 128) : (index += 1) {
        var id_buffer: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buffer, "doc:{d:0>3}", .{index});
        var ref_buffer: [32]u8 = undefined;
        const target_ref = try std.fmt.bufPrint(&ref_buffer, "messages:{d}", .{index});
        var text_buffer: [160]u8 = undefined;
        const text = if (index == 42)
            try std.fmt.bufPrint(&text_buffer, "moderate corpus document target neon orbital attachment receipt database", .{})
        else
            try std.fmt.bufPrint(&text_buffer, "moderate corpus document {d:0>3} filler archive note", .{index});
        try putWithBoundArgs(&db, "docs", id, "record", "messages", target_ref, text);
    }

    try expectSearchIds(&db, "docs", "neon orbital attachment receipt databse", 1, 0.0, &.{"doc:042"});
}

test "trgm search respects upsert delete limit threshold transactions and read only" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "trgm-search.zova");

    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
        try db.installExtension("trgm");

        try execSql(&db, "select zova_trgm_create_index('docs')");
        try execSql(&db, "select zova_trgm_put('docs', 'a', 'record', 'messages', 'a', 'alpha attachment')");
        try execSql(&db, "select zova_trgm_put('docs', 'b', 'record', 'messages', 'b', 'alpha attachement')");
        try execSql(&db, "select zova_trgm_put('docs', 'c', 'record', 'messages', 'c', 'completely unrelated')");

        try expectSearchIds(&db, "docs", "alpha attachment", 10, 0.0, &.{ "a", "b" });
        try expectSearchIds(&db, "docs", "alpha attachment", 0, 0.0, &.{});
        try expectSearchIds(&db, "docs", "alpha attachment", 10, 0.80, &.{"a"});

        try execSql(&db, "select zova_trgm_put('docs', 'b', 'record', 'messages', 'b', 'database engine')");
        try expectSearchIds(&db, "docs", "alpha attachment", 10, 0.0, &.{"a"});

        try execSql(&db, "select zova_trgm_delete('docs', 'a')");
        try expectSearchIds(&db, "docs", "alpha attachment", 10, 0.0, &.{});

        try db.begin();
        try execSql(&db, "select zova_trgm_put('docs', 'tx', 'record', 'messages', 'tx', 'rollback text')");
        try db.rollback();
        try expectSearchIds(&db, "docs", "rollback text", 10, 0.0, &.{});

        try db.begin();
        try db.savepoint("sp1");
        try execSql(&db, "select zova_trgm_put('docs', 'sp', 'record', 'messages', 'sp', 'savepoint text')");
        try db.rollbackToSavepoint("sp1");
        try db.releaseSavepoint("sp1");
        try db.commit();
        try expectSearchIds(&db, "docs", "savepoint text", 10, 0.0, &.{});
    }

    {
        var readonly = try zova.Database.openWithOptions(db_path, .{ .read_only = true });
        defer readonly.deinit();
        try expectSearchIds(&readonly, "docs", "database engine", 10, 0.0, &.{"b"});
        try expectSqlError(&readonly, "select zova_trgm_put('docs', 'ro', 'record', 'messages', 'ro', 'blocked')");
    }
}

test "trgm validates zova owned object vector and graph targets" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "trgm-targets.zova");

    var db = try zova.Database.create(db_path);
    defer db.deinit();
    try db.installExtension("trgm");
    try execSql(&db, "select zova_trgm_create_index('targets')");

    const object_id = try db.putObject("attachment bytes");
    const chunk_id = zova.objectChunkId("loose chunk");
    try db.putObjectChunk(chunk_id, "loose chunk");
    try db.createVectorCollection("chunks", .{ .dimensions = 2, .metric = .cosine });
    try db.putVector("chunks", "vec:1", .{ .f32 = &.{ 1.0, 0.0 } });
    try db.createGraph("app");
    try db.putGraphNode(.{ .graph_name = "app", .node_id = "message:1", .kind = "message" });

    var object_hex_buffer: [64]u8 = undefined;
    const object_hex = try hexObjectId(&object_hex_buffer, object_id);
    var chunk_hex_buffer: [64]u8 = undefined;
    const chunk_hex = try hexObjectId(&chunk_hex_buffer, chunk_id);

    try putWithBoundArgs(&db, "targets", "object-doc", "object", null, object_hex, "object attachment");
    try putWithBoundArgs(&db, "targets", "chunk-doc", "object_chunk", null, chunk_hex, "loose chunk");
    try putWithBoundArgs(&db, "targets", "vector-doc", "vector", "chunks", "vec:1", "vector chunk");
    try putWithBoundArgs(&db, "targets", "graph-doc", "graph", "app", "message:1", "graph node");
    try db.checkExtension("trgm");

    try putExpectError(&db, "targets", "missing-object", "object", null, "0000000000000000000000000000000000000000000000000000000000000000", "missing");
    try putExpectError(&db, "targets", "missing-vector", "vector", "chunks", "missing", "missing");
    try putExpectError(&db, "targets", "missing-graph", "graph", "app", "missing", "missing");
}

test "trgm validates object and vector targets routed through bound stores" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "trgm-bound-main.zova");
    var object_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const object_store_path = try testingDbPath(&object_store_buffer, tmp.sub_path[0..], "trgm-bound-objects.zova");
    var vector_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const vector_store_path = try testingDbPath(&vector_store_buffer, tmp.sub_path[0..], "trgm-bound-vectors.zova");

    try zova.createObjectStore(object_store_path);
    try zova.createVectorStore(vector_store_path);

    var db = try zova.Database.create(main_path);
    defer db.deinit();
    try db.bindObjectStore(object_store_path);
    try db.bindVectorStore(vector_store_path);
    try db.installExtension("trgm");
    try execSql(&db, "select zova_trgm_create_index('targets')");

    const object_id = try db.putObject("bound attachment bytes");
    var object_hex_buffer: [64]u8 = undefined;
    const object_hex = try hexObjectId(&object_hex_buffer, object_id);
    try db.createVectorCollection("chunks", .{ .dimensions = 2, .metric = .cosine });
    try db.putVector("chunks", "vec:bound", .{ .f32 = &.{ 1.0, 0.0 } });

    try putWithBoundArgs(&db, "targets", "bound-object", "object", null, object_hex, "bound object target");
    try putWithBoundArgs(&db, "targets", "bound-vector", "vector", "chunks", "vec:bound", "bound vector target");
    try db.checkExtension("trgm");

    // The index keeps the documents of deleted targets (#709).
    try db.deleteObject(object_id);
    try db.deleteVector("chunks", "vec:bound");
    try db.checkExtension("trgm");
    try putExpectError(&db, "targets", "bound-object", "object", null, object_hex, "deleted");
    try putExpectError(&db, "targets", "bound-vector", "vector", "chunks", "vec:bound", "deleted");
    for ([_]bool{ true, false }) |read_only| {
        var reopened = try zova.Database.openWithOptions(main_path, .{ .read_only = read_only });
        defer reopened.deinit();
        try expectSearchIds(&reopened, "targets", "bound target", 5, 0.0, &.{ "bound-object", "bound-vector" });
    }
}

test "#709: a database opens after a store with trigram targets is unbound, and after a split into a named store" {
    for ([_]zova.StoreKind{ .object, .vector, .graph }) |kind| for ([_]bool{ false, true }) |unbind| for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("#709: {t}, unbind {}, replicated {}\n", .{ kind, unbind, replicated });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
        const path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
        const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "store.zova");
        const backup_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "backup.zova");
        {
            var db = try zova.Database.create(path);
            defer db.deinit();
            try db.installExtension("trgm");
            try execSql(&db, "select zova_trgm_create_index('i')");
            if (replicated) try db.enableReplication(.{});
            var hex_buffer: [64]u8 = undefined;
            switch (kind) {
                .object => try putWithBoundArgs(&db, "i", "doc", "object", null, try hexObjectId(&hex_buffer, try db.putObject("attachment bytes")), "attachment upload failed"),
                .vector => {
                    try db.createVectorCollection("c", .{ .dimensions = 2, .metric = .cosine });
                    try db.putVector("c", "v", .{ .f32 = &.{ 1.0, 0.0 } });
                    try putWithBoundArgs(&db, "i", "doc", "vector", "c", "v", "attachment upload failed");
                },
                .graph => {
                    try db.createGraph("g");
                    try db.putGraphNode(.{ .graph_name = "g", .node_id = "n", .kind = "message" });
                    try putWithBoundArgs(&db, "i", "doc", "graph", "g", "n", "attachment upload failed");
                },
            }
            const name = if (unbind) "default" else "archive";
            _ = try db.splitNamedStore(kind, name, store_path);
            if (unbind) try db.unbindNamedStore(kind, name);
            try db.checkExtension("trgm");
        }
        for ([_]bool{ true, false }) |read_only| {
            var db = try zova.Database.openWithOptions(path, .{ .read_only = read_only });
            defer db.deinit();
            try expectSearchIds(&db, "i", "attachment", 5, 0.2, &.{"doc"});
            if (!read_only) try db.backupTo(backup_path, .{});
        }
        var backup = try zova.Database.open(backup_path);
        defer backup.deinit();
        try expectSearchIds(&backup, "i", "attachment", 5, 0.2, &.{"doc"});
    };
}

test "a document cannot be put again once its target is in a store of another name, and stays searchable" {
    for ([_]zova.StoreKind{ .object, .vector, .graph }) |kind| {
        errdefer std.debug.print("a target in a named {t} store\n", .{kind});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
        var db = try zova.Database.create(try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova"));
        defer db.deinit();
        try db.installExtension("trgm");
        try execSql(&db, "select zova_trgm_create_index('i')");
        var hex_buffer: [64]u8 = undefined;
        const namespace: ?[]const u8, const ref: []const u8 = switch (kind) {
            .object => .{ null, try hexObjectId(&hex_buffer, try db.putObject("attachment bytes")) },
            .vector => target: {
                try db.createVectorCollection("c", .{ .dimensions = 2, .metric = .cosine });
                try db.putVector("c", "v", .{ .f32 = &.{ 1.0, 0.0 } });
                break :target .{ "c", "v" };
            },
            .graph => target: {
                try db.createGraph("g");
                try db.putGraphNode(.{ .graph_name = "g", .node_id = "n", .kind = "message" });
                break :target .{ "g", "n" };
            },
        };
        for (0..2) |_| try putWithBoundArgs(&db, "i", "doc", @tagName(kind), namespace, ref, "attachment upload failed");
        _ = try db.splitNamedStore(kind, "archive", try testingDbPath(&buffers[1], tmp.sub_path[0..], "store.zova"));
        try std.testing.expectError(error.SqliteError, putWithBoundArgs(&db, "i", "doc", @tagName(kind), namespace, ref, "a new text"));
        try expectSearchIds(&db, "i", "attachment", 5, 0.2, &.{"doc"});
        try putWithBoundArgs(&db, "i", "doc", "external", null, "elsewhere", "attachment moved");
        try expectSearchIds(&db, "i", "attachment", 5, 0.2, &.{"doc"});
    }
}

const DeletedTarget = enum { object, object_chunk, vector, vector_collection, graph_node, whole_graph };

test "#709: a database opens after the target of a trigram document is deleted" {
    for (std.enums.values(DeletedTarget)) |kind| {
        deletedTarget(kind) catch |err| {
            std.debug.print("#709: target {t}\n", .{kind});
            return err;
        };
    }
}

fn deletedTarget(kind: DeletedTarget) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "deleted.zova");
    var backup_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const backup_path = try testingDbPath(&backup_buffer, tmp.sub_path[0..], "backup.zova");

    var hex_buffer: [64]u8 = undefined;
    var target_type: []const u8 = undefined;
    var namespace: ?[]const u8 = null;
    var ref: []const u8 = undefined;
    {
        var db = try zova.Database.create(path);
        defer db.deinit();
        try db.installExtension("trgm");
        try execSql(&db, "select zova_trgm_create_index('i')");
        const object_id = try db.putObject("attachment bytes");
        try db.createVectorCollection("c", .{ .dimensions = 2, .metric = .cosine });
        try db.putVector("c", "v", .{ .f32 = &.{ 1.0, 0.0 } });
        try db.createGraph("g");
        try db.putGraphNode(.{ .graph_name = "g", .node_id = "n", .kind = "message" });
        switch (kind) {
            .object => {
                target_type = "object";
                ref = try hexObjectId(&hex_buffer, object_id);
            },
            .object_chunk => {
                var manifest = try db.objectManifest(std.testing.allocator, object_id);
                defer manifest.deinit(std.testing.allocator);
                target_type = "object_chunk";
                ref = try hexObjectId(&hex_buffer, manifest.chunks[0].hash);
            },
            .vector, .vector_collection => {
                target_type = "vector";
                namespace = "c";
                ref = "v";
            },
            .graph_node, .whole_graph => {
                target_type = "graph";
                namespace = "g";
                ref = "n";
            },
        }
        try putWithBoundArgs(&db, "i", "gone", target_type, namespace, ref, "attachment upload failed");
        try putWithBoundArgs(&db, "i", "other", "record", null, "1", "receipt");
        switch (kind) {
            .object, .object_chunk => try db.deleteObject(object_id),
            .vector => try db.deleteVector("c", "v"),
            .vector_collection => try db.deleteVectorCollection("c"),
            .graph_node => try db.deleteGraphNode("g", "n"),
            .whole_graph => try db.deleteGraph("g"),
        }
        try db.checkExtension("trgm");
    }

    {
        var db = try zova.Database.openWithOptions(path, .{ .read_only = true });
        defer db.deinit();
        try expectSearchIds(&db, "i", "attachment", 5, 0.2, &.{"gone"});
    }
    var db = try zova.Database.open(path);
    defer db.deinit();
    try db.backupTo(backup_path, .{});
    {
        var backup = try zova.Database.open(backup_path);
        defer backup.deinit();
        try expectSearchIds(&backup, "i", "attachment", 5, 0.2, &.{"gone"});
    }

    // A put still needs the target, and a refused one changes nothing.
    try putExpectError(&db, "i", "gone", target_type, namespace, ref, "receipt");
    try expectSearchIds(&db, "i", "attachment", 5, 0.2, &.{"gone"});
    try putWithBoundArgs(&db, "i", "gone", "record", null, "2", "invoice");
    try expectSearchIds(&db, "i", "attachment", 5, 0.2, &.{});
    try expectSearchIds(&db, "i", "invoice", 5, 0.2, &.{"gone"});
    try execSql(&db, "select zova_trgm_delete('i', 'gone')");
    try expectSearchIds(&db, "i", "invoice", 5, 0.2, &.{});
    try db.checkExtension("trgm");
}

test "#709: the check still refuses every damaged trigram index" {
    // A target that is gone is fine, so each of these starts from such an index.
    const document = "update _zova_ext_trgm_documents set ";
    const damages = [_][:0]const u8{
        document ++ "target_type = 'unknown'",
        document ++ "target_ref = null",
        document ++ "target_ref = ''",
        document ++ "target_ref = cast(x'76ff' as text)",
        document ++ "target_ref = cast(x'7600' as text)",
        document ++ "target_ref = printf('%.*c', 513, 'v')",
        document ++ "target_namespace = null",
        document ++ "target_namespace = ''",
        document ++ "target_type = 'object', target_ref = 'abc'",
        document ++ "target_type = 'object', target_ref = printf('%.*c', 64, 'x')",
        document ++ "target_type = 'object_chunk', target_ref = null",
        document ++ "target_type = 'graph', target_ref = null",
        document ++ "target_type = 'graph', target_namespace = ''",
        document ++ "document_id = ''",
        document ++ "index_name = 'none'",
        document ++ "term_count = term_count + 1",
        document ++ "term_count = -1",
        "delete from _zova_ext_trgm_documents",
        "delete from _zova_ext_trgm_postings where term = (select min(term) from _zova_ext_trgm_postings)",
        "delete from _zova_ext_trgm_terms where term = (select min(term) from _zova_ext_trgm_terms)",
        "update _zova_ext_trgm_terms set document_count = document_count + 1",
        "insert into _zova_ext_trgm_terms values ('none', x'616263', 0)",
        "update _zova_ext_trgm_meta set value = '9' where key = 'extension_version'",
        "drop table _zova_ext_trgm_postings",
    };
    var db = try zova.Database.createMemory();
    defer db.deinit();
    try db.installExtension("trgm");
    try execSql(&db, "select zova_trgm_create_index('i')");
    try db.createVectorCollection("c", .{ .dimensions = 2, .metric = .cosine });
    try db.putVector("c", "v", .{ .f32 = &.{ 1.0, 0.0 } });
    try putWithBoundArgs(&db, "i", "gone", "vector", "c", "v", "attachment upload failed");
    try db.deleteVector("c", "v");
    try db.exec("pragma ignore_check_constraints = on; pragma foreign_keys = off");
    for (damages, 0..) |sql, i| {
        errdefer std.debug.print("#709: damage {s}\n", .{sql});
        try db.checkExtension("trgm");
        try db.exec("begin");
        try db.exec(sql);
        try std.testing.expectError(error.ExtensionInvalid, db.checkExtension("trgm"));
        // #673: a rebuild repairs the rows, but not missing tables or metadata.
        if (i < damages.len - 2) {
            try db.rebuildExtension("trgm");
            try db.checkExtension("trgm");
        } else {
            try std.testing.expectError(error.ExtensionInvalid, db.rebuildExtension("trgm"));
        }
        try db.exec("rollback");
    }
}

test "object vector and graph stores coexist through reopen and backup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "three-store-main.zova");
    var object_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const object_path = try testingDbPath(&object_buffer, tmp.sub_path[0..], "three-store-objects.zova");
    var vector_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const vector_path = try testingDbPath(&vector_buffer, tmp.sub_path[0..], "three-store-vectors.zova");
    var graph_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const graph_path = try testingDbPath(&graph_buffer, tmp.sub_path[0..], "three-store-graph.zova");
    var backup_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const backup_path = try testingDbPath(&backup_buffer, tmp.sub_path[0..], "three-store-backup.zova");

    try zova.createObjectStore(object_path);
    try zova.createVectorStore(vector_path);
    try zova.createGraphStore(graph_path);

    const object_id = objectId: {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try db.bindObjectStore(object_path);
        try db.bindVectorStore(vector_path);
        try db.bindGraphStore(graph_path);
        try expectAttachedStoreCount(&db, 3);
        try expectStoreEpochs(&db, 0, 0, 0);

        const id = try db.putObject("three attached stores");
        try expectStoreEpochs(&db, 1, 0, 0);
        try db.createVectorCollection("chunks", .{ .dimensions = 2, .metric = .cosine });
        try db.putVector("chunks", "vec:three", .{ .f32 = &.{ 1.0, 0.0 } });
        try expectStoreEpochs(&db, 1, 2, 0);

        var object_hex_buffer: [64]u8 = undefined;
        const object_hex = try hexObjectId(&object_hex_buffer, id);
        try db.createGraph("links");
        try db.putGraphNode(.{ .graph_name = "links", .node_id = "object", .kind = "attachment", .target_type = .object, .target_ref = object_hex });
        try db.putGraphNode(.{ .graph_name = "links", .node_id = "vector", .kind = "embedding", .target_type = .vector, .target_namespace = "chunks", .target_ref = "vec:three" });
        try db.putGraphEdge(.{ .graph_name = "links", .from_node_id = "object", .edge_type = "embedded_as", .to_node_id = "vector" });
        try expectStoreEpochs(&db, 1, 2, 4);
        break :objectId id;
    };

    {
        var reopened = try zova.Database.open(main_path);
        defer reopened.deinit();
        try expectAttachedStoreCount(&reopened, 3);
        try expectStoreEpochs(&reopened, 1, 2, 4);

        var object = try reopened.getObject(std.testing.allocator, object_id);
        defer object.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(u8, "three attached stores", object.bytes);
        var vectors = try reopened.searchVectors(std.testing.allocator, "chunks", .{ .f32 = &.{ 1.0, 0.0 } }, 1);
        defer vectors.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), vectors.items.len);
        try std.testing.expectEqualStrings("vec:three", vectors.items[0].id);
        try expectThreeStoreGraphTargets(&reopened, object_id);
        var walk = try reopened.graphWalk(std.testing.allocator, .{ .graph_name = "links", .start_node_id = "object", .max_depth = 1, .limit = 10 });
        defer walk.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 2), walk.items.len);
        try std.testing.expectEqualStrings("vector", walk.items[1].node_id);

        try reopened.backupTo(backup_path, .{});
    }

    {
        var backup = try zova.Database.open(backup_path);
        defer backup.deinit();
        try std.testing.expectEqual(@as(i64, 1), try countSqlRows(&backup.sqlite_db, "select count(*) from pragma_database_list where name <> 'temp'"));
        try std.testing.expectEqual(@as(?zova.BoundObjectStoreInfo, null), try backup.boundObjectStore(std.testing.allocator));
        try std.testing.expectEqual(@as(?zova.BoundVectorStoreInfo, null), try backup.boundVectorStore(std.testing.allocator));
        try std.testing.expectEqual(@as(?zova.BoundGraphStoreInfo, null), try backup.boundGraphStore(std.testing.allocator));
        var object = try backup.getObject(std.testing.allocator, object_id);
        defer object.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(u8, "three attached stores", object.bytes);
        var vectors = try backup.searchVectors(std.testing.allocator, "chunks", .{ .f32 = &.{ 1.0, 0.0 } }, 1);
        defer vectors.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("vec:three", vectors.items[0].id);
        var walk = try backup.graphWalk(std.testing.allocator, .{ .graph_name = "links", .start_node_id = "object", .max_depth = 1, .limit = 10 });
        defer walk.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 2), walk.items.len);
        try expectThreeStoreGraphTargets(&backup, object_id);
    }
}

test "split object and vector stores preserve trgm metadata and target references" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var object_main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const object_main_path = try testingDbPath(&object_main_buffer, tmp.sub_path[0..], "trgm-split-object-main.zova");
    var object_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const object_store_path = try testingDbPath(&object_store_buffer, tmp.sub_path[0..], "trgm-split-object-store.zova");

    {
        var db = try zova.Database.create(object_main_path);
        defer db.deinit();
        try db.installExtension("trgm");
        try execSql(&db, "select zova_trgm_create_index('attachments')");
        const object_id = try db.putObject("single-file attachment before split");
        var object_hex_buffer: [64]u8 = undefined;
        const object_hex = try hexObjectId(&object_hex_buffer, object_id);
        try putWithBoundArgs(&db, "attachments", "attachment:1", "object", null, object_hex, "invoice attachment filename");

        _ = try db.splitObjectStore(object_store_path);
        try db.checkExtension("trgm");
        try expectSearchIds(&db, "attachments", "invoice filename", 1, 0.0, &.{"attachment:1"});
    }

    {
        var reopened = try zova.Database.open(object_main_path);
        defer reopened.deinit();
        try reopened.checkExtension("trgm");
        try expectSearchIds(&reopened, "attachments", "invoice filename", 1, 0.0, &.{"attachment:1"});
    }

    var vector_main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const vector_main_path = try testingDbPath(&vector_main_buffer, tmp.sub_path[0..], "trgm-split-vector-main.zova");
    var vector_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const vector_store_path = try testingDbPath(&vector_store_buffer, tmp.sub_path[0..], "trgm-split-vector-store.zova");

    {
        var db = try zova.Database.create(vector_main_path);
        defer db.deinit();
        try db.installExtension("trgm");
        try execSql(&db, "select zova_trgm_create_index('chunks')");
        try db.createVectorCollection("chunks", .{ .dimensions = 2, .metric = .cosine });
        try db.putVector("chunks", "chunk:1", .{ .f32 = &.{ 1.0, 0.0 } });
        try putWithBoundArgs(&db, "chunks", "chunk:1", "vector", "chunks", "chunk:1", "semantic chunk receipt text");

        _ = try db.splitVectorStore(vector_store_path);
        try db.checkExtension("trgm");
        try expectSearchIds(&db, "chunks", "reciept text", 1, 0.0, &.{"chunk:1"});
    }

    {
        var reopened = try zova.Database.open(vector_main_path);
        defer reopened.deinit();
        try reopened.checkExtension("trgm");
        try expectSearchIds(&reopened, "chunks", "reciept text", 1, 0.0, &.{"chunk:1"});
    }
}

test "trgm validates sql inputs and accepts app-owned target types" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "trgm-validation.zova");

    var db = try zova.Database.create(db_path);
    defer db.deinit();
    try db.installExtension("trgm");
    try execSql(&db, "select zova_trgm_create_index('docs')");

    try putWithBoundArgs(&db, "docs", "record-doc", "record", "messages", "1", "record title");
    try putWithBoundArgs(&db, "docs", "entity-doc", "entity", "people", "alice", "alice sesli");
    try putWithBoundArgs(&db, "docs", "fact-doc", "fact", "facts", "fact:1", "stored fact");
    try putWithBoundArgs(&db, "docs", "concept-doc", "concept", "concepts", "graph", "graph concept");
    try putWithBoundArgs(&db, "docs", "external-doc", "external", null, "https://example.test", "external ref");
    try putWithBoundArgs(&db, "docs", "record-null-ref", "record", "messages", null, "record without target ref");
    try putWithBoundArgs(&db, "docs", "external-null-ref", "external", null, null, "external without target ref");

    try putExpectError(&db, "docs", "bad-target", "unknown", null, "ref", "bad target");
    try expectSqlError(&db, "select zova_trgm_create_index('bad name')");
    try expectSqlError(&db, "select zova_trgm_put('missing', 'doc', 'record', 'messages', '1', 'text')");
    try expectSqlError(&db, "select document_id from zova_trgm_search where query = 'text'");
    try expectSqlError(&db, "select document_id from zova_trgm_search where index_name = 'docs'");
    try expectSqlError(&db, "select document_id from zova_trgm_search where index_name = 'docs' and query = 'text' and threshold = 1.5");
    try expectSqlError(&db, "select document_id from zova_trgm_search where index_name = 'docs' and query = 'text' and \"limit\" = -1");
    try expectSqlError(&db, "insert into zova_trgm_search(index_name, query) values ('docs', 'text')");
}

test "trgm check reports private table and posting corruption" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "trgm-corrupt.zova");

    var db = try zova.Database.create(db_path);
    defer db.deinit();
    try db.installExtension("trgm");
    try execSql(&db, "select zova_trgm_create_index('docs')");
    try execSql(&db, "select zova_trgm_put('docs', 'doc:1', 'record', 'messages', '1', 'hello world')");
    try db.checkExtension("trgm");

    try db.exec("delete from _zova_ext_trgm_terms");
    try std.testing.expectError(error.ExtensionInvalid, db.checkExtension("trgm"));
}

test "trgm check compares each document term count with its postings" {
    var db = try zova.Database.createMemory();
    defer db.deinit();
    try db.installExtension("trgm");
    try execSql(&db, "select zova_trgm_create_index('docs')");
    try execSql(&db, "select zova_trgm_put('docs', 'doc:1', 'record', 'messages', '1', 'hello world')");
    try execSql(&db, "select zova_trgm_put('docs', 'doc:2', 'record', 'messages', '2', 'upload failed')");
    try db.checkExtension("trgm");

    try db.exec("update _zova_ext_trgm_documents set term_count = term_count + 1 where document_id = 'doc:2'");
    try std.testing.expectError(error.ExtensionInvalid, db.checkExtension("trgm"));
    try db.exec("update _zova_ext_trgm_documents set term_count = term_count - 1 where document_id = 'doc:2'");
    try db.checkExtension("trgm");

    // A document without postings is valid only when its term count is zero.
    try db.exec(
        \\insert into _zova_ext_trgm_documents
        \\  (index_name, document_id, target_type, target_namespace, target_ref, normalized_len, text_hash, term_count, updated_at_unix)
        \\values ('docs', 'doc:3', 'record', 'messages', '3', 0, zeroblob(32), 0, 0)
    );
    try db.checkExtension("trgm");
    try db.exec("update _zova_ext_trgm_documents set term_count = 1 where document_id = 'doc:3'");
    try std.testing.expectError(error.ExtensionInvalid, db.checkExtension("trgm"));
}

test "trgm is preserved by backup compact and restore" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "trgm-source.zova");
    var backup_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const backup_path = try testingDbPath(&backup_buffer, tmp.sub_path[0..], "trgm-backup.zova");
    var compact_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const compact_path = try testingDbPath(&compact_buffer, tmp.sub_path[0..], "trgm-compact.zova");
    var restored_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const restored_path = try testingDbPath(&restored_buffer, tmp.sub_path[0..], "trgm-restored.zova");

    {
        var db = try zova.Database.create(source_path);
        defer db.deinit();
        try db.installExtension("trgm");
        try execSql(&db, "select zova_trgm_create_index('docs')");
        try execSql(&db, "select zova_trgm_put('docs', 'doc:1', 'record', 'messages', '1', 'attachment upload failed')");
        try db.backupTo(backup_path, .{});
        try db.compactTo(compact_path, .{});
    }

    try zova.restoreBackup(backup_path, restored_path, .{});

    try expectTrgmCopy(backup_path);
    try expectTrgmCopy(compact_path);
    try expectTrgmCopy(restored_path);
}

test "trgm salvage rebuilds terms from copied postings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "trgm-salvage-rebuild-source.zova");
    var destination_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination_path = try testingDbPath(&destination_buffer, tmp.sub_path[0..], "trgm-salvage-rebuild-destination.zova");

    {
        var db = try zova.Database.create(source_path);
        defer db.deinit();
        try db.installExtension("trgm");
        try execSql(&db, "select zova_trgm_create_index('docs')");
        try execSql(&db, "select zova_trgm_put('docs', 'doc:1', 'record', 'messages', '1', 'attachment upload failed')");
        try execSql(&db, "select zova_trgm_put('docs', 'doc:2', 'record', 'messages', '2', 'database opened successfully')");
    }
    {
        var raw = try sqlite.Database.open(source_path);
        defer raw.deinit();
        try raw.exec("delete from _zova_ext_trgm_terms");
    }

    try copyTrgmSalvage(source_path, destination_path, 1, 0);
    try expectTrgmCopy(destination_path);
}

test "trgm salvage copies valid subset when one document is unrecoverable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "trgm-salvage-subset-source.zova");
    var destination_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination_path = try testingDbPath(&destination_buffer, tmp.sub_path[0..], "trgm-salvage-subset-destination.zova");

    {
        var db = try zova.Database.create(source_path);
        defer db.deinit();
        try db.installExtension("trgm");
        try execSql(&db, "select zova_trgm_create_index('docs')");
        try execSql(&db, "select zova_trgm_put('docs', 'doc:good', 'record', 'messages', 'good', 'alpha attachment receipt')");
        try execSql(&db, "select zova_trgm_put('docs', 'doc:gone', 'record', 'messages', 'gone', 'zzzzzyyyyyxxxxx')");
        try execSql(&db, "select zova_trgm_put('docs', 'doc:bad', 'record', 'messages', 'bad', 'wwwwwvvvvvuuuuu')");
    }
    {
        var raw = try sqlite.Database.open(source_path);
        defer raw.deinit();
        try raw.exec(
            \\update _zova_ext_trgm_documents
            \\set target_type = 'vector',
            \\    target_namespace = 'missing',
            \\    target_ref = 'missing'
            \\where document_id = 'doc:gone'
        );
        // A vector reference without a vector id is malformed.
        try raw.exec("update _zova_ext_trgm_documents set target_type = 'vector', target_namespace = 'missing', target_ref = null where document_id = 'doc:bad'");
    }

    try copyTrgmSalvage(source_path, destination_path, 1, 0);

    var destination = try zova.Database.open(destination_path);
    defer destination.deinit();
    try destination.checkExtension("trgm");
    try std.testing.expectEqual(@as(i64, 2), try countSqlRows(&destination.sqlite_db, "select count(*) from _zova_ext_trgm_documents"));
    try expectSearchIds(&destination, "docs", "alpha attachment", 1, 0.0, &.{"doc:good"});
    try expectSearchIds(&destination, "docs", "zzzzzyyyyyxxxxx", 1, 0.80, &.{"doc:gone"});
    try expectSearchIds(&destination, "docs", "wwwwwvvvvvuuuuu", 1, 0.80, &.{});
}

test "#708: salvage leaves out a trigram document that lost trigrams" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const postings = " from _zova_ext_trgm_postings where document_id = 'lost' and term in (select min(term) from _zova_ext_trgm_postings where document_id = 'lost')";
    const lowered = "update _zova_ext_trgm_documents set term_count = (select count(*) from _zova_ext_trgm_postings where document_id = 'lost') where document_id = 'lost'; ";
    const terms = "delete from _zova_ext_trgm_terms; insert into _zova_ext_trgm_terms select index_name, term, count(*) from _zova_ext_trgm_postings group by 1, 2; ";
    const cases = [_]struct { damage: [:0]const u8, skipped: u64, valid: bool = false }{
        // A process died during the put (#673).
        .{ .damage = "delete" ++ postings, .skipped = 1 },
        // An earlier salvage lowered term_count: the check cannot tell.
        .{ .damage = "delete" ++ postings ++ "; " ++ lowered ++ terms, .skipped = 1, .valid = true },
        .{ .damage = "delete from _zova_ext_trgm_postings where document_id = 'lost'", .skipped = 1 },
        .{ .damage = "update _zova_ext_trgm_postings set count = count + 1 where document_id = 'lost'", .skipped = 1, .valid = true },
        .{ .damage = "update _zova_ext_trgm_postings set count = 9223372036854775807 where document_id = 'lost'", .skipped = 1, .valid = true },
        .{ .damage = "update _zova_ext_trgm_documents set term_count = term_count + 1 where document_id = 'lost'", .skipped = 1 },
        // Only the counts per trigram are wrong: they are rebuilt.
        .{ .damage = "select 1", .skipped = 0, .valid = true },
        .{ .damage = "delete from _zova_ext_trgm_terms", .skipped = 0 },
        .{ .damage = "update _zova_ext_trgm_terms set document_count = document_count + 1", .skipped = 0 },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("#708: damage {s}\n", .{case.damage});
        var name_buffer: [32]u8 = undefined;
        var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], try std.fmt.bufPrint(&name_buffer, "source-{d}.zova", .{index}));
        {
            var db = try zova.Database.create(source_path);
            defer db.deinit();
            try db.installExtension("trgm");
            try execSql(&db, "select zova_trgm_create_index('docs')");
            try execSql(&db, "select zova_trgm_put('docs', 'lost', 'record', null, '1', 'attachment upload failed, attachment gone')");
            try execSql(&db, "select zova_trgm_put('docs', 'other', 'record', null, '2', 'aaaaaaaa upload')");
            try execSql(&db, "select zova_trgm_put('docs', 'empty', 'record', null, '3', '  ')");
            try execSql(&db, "select zova_trgm_put('docs', 'letter', 'record', null, '4', 'q')");
        }
        {
            var raw = try sqlite.Database.open(source_path);
            defer raw.deinit();
            try raw.exec(case.damage);
        }
        if (case.valid) {
            var db = try zova.Database.open(source_path);
            defer db.deinit();
            try db.checkExtension("trgm");
        } else try std.testing.expectError(error.ExtensionInvalid, zova.Database.open(source_path));

        const destination_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], try std.fmt.bufPrint(&name_buffer, "copy-{d}.zova", .{index}));
        {
            const registry = zova.bundledExtensionRegistry();
            var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
            var source = try sqlite.Database.open(try testingDbPath(&path_buffer, tmp.sub_path[0..], try std.fmt.bufPrint(&name_buffer, "source-{d}.zova", .{index})));
            defer source.deinit();
            var destination = try zova.Database.createWithExtensions(destination_path, registry);
            defer destination.deinit();
            for ([_]?*sqlite.Database{ null, &destination.sqlite_db }) |to| {
                const result = try zova.salvageInstalledExtensions(std.testing.allocator, &source, to, registry, if (to == null) .plan else .copy);
                try std.testing.expectEqual(@as(u64, 1), result.copied_extensions);
                try std.testing.expectEqual(4 - case.skipped, result.copied_documents);
                try std.testing.expectEqual(case.skipped, result.skipped_documents);
            }
        }
        var copy = try zova.Database.open(destination_path);
        defer copy.deinit();
        try copy.checkExtension("trgm");
        const left: i64 = @intCast(4 - case.skipped);
        try std.testing.expectEqual(left, try countSqlRows(&copy.sqlite_db, "select count(*) from _zova_ext_trgm_documents"));
        try std.testing.expectEqual(@as(i64, 0), try countSqlRows(&copy.sqlite_db, "select count(*) from _zova_ext_trgm_postings where document_id not in (select document_id from _zova_ext_trgm_documents)"));
        // Every document that is left scores right.
        try expectSearchIds(&copy, "docs", "attachment upload failed, attachment gone", 5, 1.0, if (case.skipped == 0) &.{"lost"} else &.{});
        try expectSearchIds(&copy, "docs", "aaaaaaaa upload", 5, 1.0, &.{"other"});
        try expectSearchIds(&copy, "docs", "q", 5, 1.0, &.{"letter"});
    }
}

test "trgm salvage skips a source row that violates a destination constraint" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "trgm-salvage-duplicate-source.zova");
    var destination_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination_path = try testingDbPath(&destination_buffer, tmp.sub_path[0..], "trgm-salvage-duplicate-destination.zova");

    {
        var db = try zova.Database.create(source_path);
        defer db.deinit();
        try db.installExtension("trgm");
        try execSql(&db, "select zova_trgm_create_index('docs')");
        try execSql(&db, "select zova_trgm_put('docs', 'doc:1', 'record', 'messages', '1', 'attachment upload failed')");
    }
    {
        // A damaged source can hold rows its own constraints should have
        // rejected. Rebuild the index table without them and add a second
        // index that reuses created_order, which the destination rejects.
        var raw = try sqlite.Database.open(source_path);
        defer raw.deinit();
        try raw.exec(
            \\create table saved_indexes as select name, created_order from _zova_ext_trgm_indexes;
            \\drop table _zova_ext_trgm_indexes;
            \\create table _zova_ext_trgm_indexes (name text, created_order integer);
            \\insert into _zova_ext_trgm_indexes select name, created_order from saved_indexes;
            \\insert into _zova_ext_trgm_indexes select 'docs_copy', created_order from saved_indexes;
            \\drop table saved_indexes;
        );
    }

    try copyTrgmSalvage(source_path, destination_path, 1, 0);

    var destination = try zova.Database.open(destination_path);
    defer destination.deinit();
    try destination.checkExtension("trgm");
    try std.testing.expectEqual(@as(i64, 1), try countSqlRows(&destination.sqlite_db, "select count(*) from _zova_ext_trgm_indexes"));
    try expectSearchIds(&destination, "docs", "attachement failed", 1, 0.0, &.{"doc:1"});
}

test "trgm salvage skips unrecoverable private storage without leaving tables" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "trgm-salvage-unrecoverable-source.zova");
    var destination_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination_path = try testingDbPath(&destination_buffer, tmp.sub_path[0..], "trgm-salvage-unrecoverable-destination.zova");

    {
        var db = try zova.Database.create(source_path);
        defer db.deinit();
        try db.installExtension("trgm");
        try execSql(&db, "select zova_trgm_create_index('docs')");
        try execSql(&db, "select zova_trgm_put('docs', 'doc:1', 'record', 'messages', '1', 'attachment upload failed')");
    }
    {
        var raw = try sqlite.Database.open(source_path);
        defer raw.deinit();
        try raw.exec("drop table _zova_ext_trgm_postings");
    }

    try copyTrgmSalvage(source_path, destination_path, 0, 1);

    var raw_destination = try sqlite.Database.open(destination_path);
    defer raw_destination.deinit();
    try std.testing.expectEqual(@as(i64, 0), try countSqlRows(&raw_destination, "select count(*) from _zova_extensions where name = 'trgm'"));
    try std.testing.expectEqual(@as(i64, 0), try countSqlRows(&raw_destination, "select count(*) from sqlite_master where name like '_zova_ext_trgm_%'"));
}

fn execSql(db: *zova.Database, sql: [:0]const u8) !void {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(0));
    try std.testing.expectEqual(sqlite.Step.done, try stmt.step());
}

fn expectAttachedStoreCount(db: *zova.Database, expected: i64) !void {
    try std.testing.expectEqual(expected, try countSqlRows(
        &db.sqlite_db,
        "select count(*) from pragma_database_list where name in ('object_store', 'vector_store', 'graph_store')",
    ));
}

fn expectStoreEpochs(db: *zova.Database, object: i64, vector: i64, graph: i64) !void {
    var stmt = try db.prepare(
        \\select
        \\  (select cast(value as integer) from object_store._zova_meta where key = 'object_epoch'),
        \\  (select cast(value as integer) from vector_store._zova_meta where key = 'vector_epoch'),
        \\  (select cast(value as integer) from graph_store._zova_meta where key = 'graph_epoch')
    );
    defer stmt.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    try std.testing.expectEqual(object, stmt.columnInt64(0));
    try std.testing.expectEqual(vector, stmt.columnInt64(1));
    try std.testing.expectEqual(graph, stmt.columnInt64(2));
    try std.testing.expectEqual(sqlite.Step.done, try stmt.step());
}

fn expectThreeStoreGraphTargets(db: *zova.Database, object_id: zova.ObjectId) !void {
    var object_hex_buffer: [64]u8 = undefined;
    const object_hex = try hexObjectId(&object_hex_buffer, object_id);

    var object_node = try db.getGraphNode(std.testing.allocator, "links", "object");
    defer object_node.deinit(std.testing.allocator);
    try std.testing.expectEqual(zova.GraphTargetType.object, object_node.target_type);
    try std.testing.expectEqual(@as(?[]const u8, null), object_node.target_namespace);
    try std.testing.expectEqualStrings(object_hex, object_node.target_ref.?);

    var vector_node = try db.getGraphNode(std.testing.allocator, "links", "vector");
    defer vector_node.deinit(std.testing.allocator);
    try std.testing.expectEqual(zova.GraphTargetType.vector, vector_node.target_type);
    try std.testing.expectEqualStrings("chunks", vector_node.target_namespace.?);
    try std.testing.expectEqualStrings("vec:three", vector_node.target_ref.?);
}

fn expectTrgmCopy(path: [:0]const u8) !void {
    var db = try zova.Database.open(path);
    defer db.deinit();
    try db.checkExtension("trgm");
    try expectSearchIds(&db, "docs", "attachement failed", 1, 0.0, &.{"doc:1"});
}

fn copyTrgmSalvage(source_path: [:0]const u8, destination_path: [:0]const u8, expected_copied_extensions: u64, expected_skipped_extensions: u64) !void {
    const registry = zova.bundledExtensionRegistry();
    var source = try sqlite.Database.open(source_path);
    defer source.deinit();
    var destination = try zova.Database.createWithExtensions(destination_path, registry);
    defer destination.deinit();

    const result = try zova.salvageInstalledExtensions(
        std.testing.allocator,
        &source,
        &destination.sqlite_db,
        registry,
        .copy,
    );
    try std.testing.expectEqual(expected_copied_extensions, result.copied_extensions);
    try std.testing.expectEqual(expected_skipped_extensions, result.skipped_extensions);
    try std.testing.expectEqual(expected_copied_extensions != 0, result.installed_in_destination);
    if (expected_copied_extensions != 0) {
        try std.testing.expect(result.copied_private_objects > 0);
        try std.testing.expectEqual(@as(u64, 0), result.skipped_private_objects);
    } else {
        try std.testing.expectEqual(@as(u64, 0), result.copied_private_objects);
        try std.testing.expect(result.skipped_private_objects > 0);
    }
}

fn countSqlRows(db: *sqlite.Database, sql: [:0]const u8) !i64 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    const count = stmt.columnInt64(0);
    try std.testing.expectEqual(sqlite.Step.done, try stmt.step());
    return count;
}

fn expectSimilarity(db: *zova.Database, a: []const u8, b: []const u8, min: f64, max: f64) !void {
    var stmt = try db.prepare("select zova_trgm_similarity(?, ?)");
    defer stmt.deinit();
    try stmt.bindText(1, a);
    try stmt.bindText(2, b);
    try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    const score = stmt.columnDouble(0);
    try std.testing.expect(score >= min);
    try std.testing.expect(score <= max);
}

fn expectSearchIds(db: *zova.Database, index_name: []const u8, query: []const u8, limit: i64, threshold: f64, expected: []const []const u8) !void {
    var stmt = try db.prepare(
        \\select document_id
        \\from zova_trgm_search
        \\where index_name = ?
        \\  and query = ?
        \\  and "limit" = ?
        \\  and threshold = ?
        \\order by rank
    );
    defer stmt.deinit();
    try stmt.bindText(1, index_name);
    try stmt.bindText(2, query);
    try stmt.bindInt64(3, limit);
    try stmt.bindDouble(4, threshold);

    for (expected) |id| {
        try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
        try std.testing.expectEqualStrings(id, stmt.columnText(0));
    }
    try std.testing.expectEqual(sqlite.Step.done, try stmt.step());
}

fn expectSqlError(db: *zova.Database, sql: [:0]const u8) !void {
    var stmt = db.prepare(sql) catch |err| {
        try std.testing.expectEqual(error.SqliteError, err);
        return;
    };
    defer stmt.deinit();
    try std.testing.expectError(error.SqliteError, stmt.step());
}

fn putWithBoundArgs(
    db: *zova.Database,
    index_name: []const u8,
    document_id: []const u8,
    target_type: []const u8,
    target_namespace: ?[]const u8,
    target_ref: ?[]const u8,
    text: []const u8,
) !void {
    var stmt = try db.prepare("select zova_trgm_put(?, ?, ?, ?, ?, ?)");
    defer stmt.deinit();
    try stmt.bindText(1, index_name);
    try stmt.bindText(2, document_id);
    try stmt.bindText(3, target_type);
    if (target_namespace) |value| {
        try stmt.bindText(4, value);
    } else {
        try stmt.bindNull(4);
    }
    if (target_ref) |value| {
        try stmt.bindText(5, value);
    } else {
        try stmt.bindNull(5);
    }
    try stmt.bindText(6, text);
    try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(0));
}

fn putExpectError(
    db: *zova.Database,
    index_name: []const u8,
    document_id: []const u8,
    target_type: []const u8,
    target_namespace: ?[]const u8,
    target_ref: []const u8,
    text: []const u8,
) !void {
    var stmt = try db.prepare("select zova_trgm_put(?, ?, ?, ?, ?, ?)");
    defer stmt.deinit();
    try stmt.bindText(1, index_name);
    try stmt.bindText(2, document_id);
    try stmt.bindText(3, target_type);
    if (target_namespace) |value| {
        try stmt.bindText(4, value);
    } else {
        try stmt.bindNull(4);
    }
    try stmt.bindText(5, target_ref);
    try stmt.bindText(6, text);
    try std.testing.expectError(error.SqliteError, stmt.step());
}

fn hexObjectId(buffer: *[64]u8, id: [32]u8) ![]const u8 {
    const alphabet = "0123456789abcdef";
    for (id, 0..) |byte, index| {
        buffer[index * 2] = alphabet[byte >> 4];
        buffer[index * 2 + 1] = alphabet[byte & 0x0f];
    }
    return buffer[0..];
}

test "trgm module exports extension manifest" {
    const bundled = trgm.extension();
    try std.testing.expectEqualStrings("trgm", bundled.manifest.name);
    try std.testing.expectEqualStrings("_zova_ext_trgm_", bundled.manifest.storage_prefix);
}

/// Fails, or acts as a kill at, the `at`-th write to a trigram table.
const Trip = struct {
    at: usize,
    count: usize = 0,
    /// Copy the files there, as a kill would leave them, instead of failing.
    copy: ?std.Io.Dir = null,

    fn hit(ctx: ?*sqlite.c.sqlite3_context, _: c_int, _: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
        const self: *Trip = @ptrCast(@alignCast(sqlite.c.sqlite3_user_data(ctx).?));
        self.count += 1;
        var fails = self.count == self.at;
        if (fails) if (self.copy) |dir| {
            fails = false;
            for ([_][2][]const u8{ .{ "t.zova", "k.zova" }, .{ "t.zova-wal", "k.zova-wal" } }) |names| {
                dir.copyFile(names[0], dir, names[1], std.testing.io, .{}) catch {
                    fails = true;
                };
            }
        };
        sqlite.c.sqlite3_result_int(ctx, @intFromBool(fails));
    }
};

const trgm_rows =
    \\select (select group_concat(name, ' ') from _zova_ext_trgm_indexes) || '; '
    \\  || coalesce((select group_concat(document_id || term_count, ' ' order by document_id) from _zova_ext_trgm_documents), '') || '; '
    \\  || coalesce((select group_concat(document_id || hex(term) || count, ' ' order by document_id, term) from _zova_ext_trgm_postings), '') || '; '
    \\  || coalesce((select group_concat(hex(term) || document_count, ' ' order by term) from _zova_ext_trgm_terms), '')
;

fn textAlloc(db: *zova.Database, sql: [:0]const u8) ![]u8 {
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
    return std.testing.allocator.dupe(u8, stmt.columnText(0));
}

const TrgmCall = enum { select, trigger, insert_select, values, update };

/// A closed database that every case starts from: creating it makes most of
/// the syncs of a case, and these tests prove nothing about syncs.
const TripStart = struct {
    tmp: std.testing.TmpDir,
    /// Its `trgm_rows`.
    rows: []u8,

    fn init() !TripStart {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var db = try zova.Database.create(try testingDbPath(&path_buffer, tmp.sub_path[0..], "start.zova"));
        defer db.deinit();
        try db.installExtension("trgm");
        try db.sqlite_db.exec(
            \\select zova_trgm_create_index('x'), zova_trgm_create_index('y');
            \\select zova_trgm_put('x', 'a', 'record', 'm', '1', 'abcd');
            \\select zova_trgm_put('x', 'b', 'record', 'm', '2', 'bcd');
            \\create table src(n);
            \\insert into src values (0);
            \\create table log(n);
        );
        return .{ .tmp = tmp, .rows = try textAlloc(&db, trgm_rows) };
    }

    fn deinit(self: *TripStart) void {
        std.testing.allocator.free(self.rows);
        self.tmp.cleanup();
    }
};

/// `call` with its `at`-th write failing. True when it had fewer writes.
/// Whatever happens, the trigram tables are as before or as after it, and
/// the database opens.
fn tripTrgm(start: *const TripStart, call: [:0]const u8, by: TrgmCall, in_transaction: bool, kill: bool, at: usize) !bool {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "t.zova");
    try start.tmp.dir.copyFile("start.zova", tmp.dir, "t.zova", std.testing.io, .{});
    var trip: Trip = .{ .at = at, .copy = if (kill) tmp.dir else null };
    const before = start.rows;
    var now: []u8 = undefined;
    var failed = false;
    {
        var db = try zova.Database.open(path);
        defer db.deinit();
        _ = sqlite.c.sqlite3_create_function_v2(db.sqlite_db.handle, "trip", 0, sqlite.c.SQLITE_UTF8, &trip, Trip.hit, null, null, null);
        var buf: [500]u8 = undefined;
        for ([_][]const u8{ "indexes", "documents", "postings", "terms" }) |table| for ([_][]const u8{ "insert", "delete" }) |change| {
            try db.sqlite_db.exec(try std.fmt.bufPrintSentinel(&buf, "create temp trigger {s}_{s} before {s} on main._zova_ext_trgm_{s} when trip() begin select raise(abort, 'trip'); end", .{ change, table, change, table }, 0));
        };
        if (by == .trigger) try db.sqlite_db.exec(try std.fmt.bufPrintSentinel(&buf, "create temp trigger on_src after insert on main.src begin select {s}; end", .{call}, 0));
        if (in_transaction) {
            try db.begin();
            try db.sqlite_db.exec("insert into log values (1)");
        }
        db.sqlite_db.exec(switch (by) {
            .select => try std.fmt.bufPrintSentinel(&buf, "select {s}", .{call}, 0),
            .trigger => "insert into src values (1)",
            .values => try std.fmt.bufPrintSentinel(&buf, "insert into log values ({s})", .{call}, 0),
            .update => try std.fmt.bufPrintSentinel(&buf, "update src set n = {s}", .{call}, 0),
            .insert_select => try std.fmt.bufPrintSentinel(&buf, "insert into log select 2 where {s}", .{call}, 0),
        }) catch {
            failed = true;
        };
        if (in_transaction) try db.commit();
        now = try textAlloc(&db, trgm_rows);
    }
    defer std.testing.allocator.free(now);
    if (failed) try std.testing.expectEqualStrings(before, now);
    try std.testing.expectEqual(!kill and trip.count >= at, failed);
    if (trip.count < at) try std.testing.expect(!std.mem.eql(u8, before, now));
    var copy_buffer: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][:0]const u8{ path, try testingDbPath(&copy_buffer, tmp.sub_path[0..], "k.zova") }) |file| {
        if (file.ptr != path.ptr and (!kill or trip.count < at)) continue;
        var db = try zova.Database.open(file);
        defer db.deinit();
        try db.checkExtension("trgm");
        const got = try textAlloc(&db, trgm_rows);
        defer std.testing.allocator.free(got);
        if (!std.mem.eql(u8, got, before)) try std.testing.expectEqualStrings(now, got);
    }
    return trip.count < at;
}

/// `call` with each of its writes failing in turn, however it is called.
fn tripEveryWrite(call: [:0]const u8) !void {
    var start = try TripStart.init();
    defer start.deinit();
    var wrong: usize = 0;
    for (std.enums.values(TrgmCall)) |by| for ([_]bool{ false, true }) |in_transaction| for ([_]bool{ false, true }) |kill| {
        var at: usize = 1;
        var bad: usize = 0;
        while (true) : (at += 1) {
            if (tripTrgm(&start, call, by, in_transaction, kill, at)) |over| {
                if (over) break;
            } else |err| {
                bad += 1;
                if (bad == 1) std.debug.print("{s} by {t}, transaction {}, kill {}, write {d}: {t}\n", .{ call[0..16], by, in_transaction, kill, at, err });
            }
            try std.testing.expect(at < 100);
        }
        try std.testing.expect(at > 5);
        wrong += bad;
    };
    try std.testing.expectEqual(0, wrong);
}

const trgm_put_again = "zova_trgm_put('x', 'a', 'record', 'm', '1', 'bcxyz')";
const trgm_delete_one = "zova_trgm_delete('x', 'a')";
const trgm_drop_one = "zova_trgm_drop_index('x')";

// One test each: together they need more than 10 minutes on a slow Windows
// runner, the limit for one test there.
test "#673: a trigram put happens completely or not at all" {
    try tripEveryWrite(trgm_put_again);
}

test "#673: a trigram delete happens completely or not at all" {
    try tripEveryWrite(trgm_delete_one);
}

test "#673: a trigram index drop happens completely or not at all" {
    try tripEveryWrite(trgm_drop_one);
}

/// Every row of the trigram tables that a rebuild may change.
const trgm_index_rows =
    \\select coalesce((select group_concat(name, ' ' order by name) from _zova_ext_trgm_indexes), '') || '; '
    \\  || coalesce((select group_concat(concat_ws(',', index_name, document_id, target_ref, normalized_len, hex(text_hash), term_count), ' ' order by index_name, document_id) from _zova_ext_trgm_documents), '') || '; '
    \\  || coalesce((select group_concat(concat_ws(',', index_name, document_id, hex(term), count), ' ' order by index_name, document_id, term) from _zova_ext_trgm_postings), '') || '; '
    \\  || coalesce((select group_concat(concat_ws(',', index_name, hex(term), document_count), ' ' order by index_name, term) from _zova_ext_trgm_terms), '')
;

/// Index `z` holds the text that a put into `x` was writing when it stopped.
fn createTrgmToDamage(path: [:0]const u8) !void {
    var db = try zova.Database.create(path);
    defer db.deinit();
    try db.installExtension("trgm");
    try db.sqlite_db.exec(
        \\select zova_trgm_create_index('x'), zova_trgm_create_index('z');
        \\select zova_trgm_put('x', 'a', 'record', 'm', '1', 'abcd');
        \\select zova_trgm_put('x', 'b', 'record', 'm', '2', 'bcd');
        \\select zova_trgm_put('x', 'empty', 'record', 'm', '3', '');
        \\select zova_trgm_put('z', 'a', 'record', 'm', '1', 'bcxyz');
    );
}

fn openTrgmForRebuild(path: [:0]const u8) !zova.Database {
    return zova.Database.openForExtensionUpgradeWithExtensions(path, .{}, zova.bundledExtensionRegistry());
}

fn trgmRowsAfter(call: [:0]const u8) ![]u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "expected.zova");
    try createTrgmToDamage(path);
    var db = try zova.Database.open(path);
    defer db.deinit();
    try db.sqlite_db.exec(call);
    return textAlloc(&db, trgm_index_rows);
}

/// Runs the first writes of `steps`, as a build without the fix of #673 did
/// one by one, and rebuilds. `expected[i]` is the index after i writes.
fn rebuildAfterEveryStep(steps: []const [:0]const u8, opens: []const bool, expected: []const []const u8) !void {
    for (0..steps.len + 1) |done| {
        errdefer std.debug.print("#673: rebuild after {d} of {d} writes\n", .{ done, steps.len });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "damaged.zova");
        try createTrgmToDamage(path);
        {
            var db = try zova.Database.open(path);
            defer db.deinit();
            for (steps[0..done]) |sql| try db.sqlite_db.exec(sql);
        }
        if (opens[done]) {
            var db = try zova.Database.open(path);
            db.deinit();
        } else {
            // An open refuses the damage and repairs nothing.
            for (0..2) |_| try std.testing.expectError(error.ExtensionInvalid, zova.Database.open(path));
        }
        {
            var db = try openTrgmForRebuild(path);
            defer db.deinit();
            try db.rebuildExtension("trgm");
        }
        var db = try zova.Database.open(path);
        defer db.deinit();
        const got = try textAlloc(&db, trgm_index_rows);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(expected[done], got);
    }
}

const trgm_stopped_removal = [_][:0]const u8{
    "delete from _zova_ext_trgm_postings where index_name = 'x' and document_id = 'a'",
    "delete from _zova_ext_trgm_documents where index_name = 'x' and document_id = 'a'",
};
const trgm_stopped_counts = [_][:0]const u8{
    "delete from _zova_ext_trgm_terms where index_name = 'x'",
    "insert into _zova_ext_trgm_terms select index_name, term, count(*) from _zova_ext_trgm_postings where index_name = 'x' group by index_name, term",
};

test "#673: a rebuild repairs an index after a put that stopped at any write" {
    const row =
        \\insert into _zova_ext_trgm_documents
        \\select 'x', document_id, target_type, target_namespace, target_ref, normalized_len, text_hash, term_count, updated_at_unix
        \\from _zova_ext_trgm_documents where index_name = 'z'
    ;
    const trigram = "insert into _zova_ext_trgm_postings select 'x', term, document_id, count from _zova_ext_trgm_postings p where index_name = 'z' and not exists (select 1 from _zova_ext_trgm_postings where index_name = 'x' and term = p.term and document_id = 'a') order by term limit 1";
    const trigrams: [7][:0]const u8 = @splat(trigram);
    const steps = trgm_stopped_removal ++ [_][:0]const u8{row} ++ trigrams ++ trgm_stopped_counts;
    const untouched = try trgmRowsAfter("select 1");
    defer std.testing.allocator.free(untouched);
    const gone = try trgmRowsAfter("select zova_trgm_delete('x', 'a')");
    defer std.testing.allocator.free(gone);
    const replaced = try trgmRowsAfter("select zova_trgm_put('x', 'a', 'record', 'm', '1', 'bcxyz')");
    defer std.testing.allocator.free(replaced);
    var opens: [steps.len + 1]bool = @splat(false);
    opens[0] = true;
    opens[steps.len] = true;
    var expected: [steps.len + 1][]const u8 = @splat(gone);
    expected[0] = untouched;
    // From the last trigram on, only the counts are wrong: nothing is lost.
    for (expected[trgm_stopped_removal.len + 1 + trigrams.len ..]) |*rows| rows.* = replaced;
    try rebuildAfterEveryStep(&steps, &opens, &expected);
}

test "#673: a rebuild repairs an index after a delete or a drop that stopped at any write" {
    const untouched = try trgmRowsAfter("select 1");
    defer std.testing.allocator.free(untouched);
    const gone = try trgmRowsAfter("select zova_trgm_delete('x', 'a')");
    defer std.testing.allocator.free(gone);
    try rebuildAfterEveryStep(&(trgm_stopped_removal ++ trgm_stopped_counts), &.{ true, false, false, false, true }, &.{ untouched, gone, gone, gone, gone });

    // `empty` has no trigrams to lose, so it stays until its row is deleted.
    const only_empty = try trgmRowsAfter("select zova_trgm_delete('x', 'a'), zova_trgm_delete('x', 'b')");
    defer std.testing.allocator.free(only_empty);
    const no_documents = try trgmRowsAfter("select zova_trgm_delete('x', 'a'), zova_trgm_delete('x', 'b'), zova_trgm_delete('x', 'empty')");
    defer std.testing.allocator.free(no_documents);
    const dropped = try trgmRowsAfter("select zova_trgm_drop_index('x')");
    defer std.testing.allocator.free(dropped);
    try rebuildAfterEveryStep(&.{
        "delete from _zova_ext_trgm_postings where index_name = 'x'",
        "delete from _zova_ext_trgm_terms where index_name = 'x'",
        "delete from _zova_ext_trgm_documents where index_name = 'x'",
        "delete from _zova_ext_trgm_indexes where name = 'x'",
    }, &.{ true, false, false, true, true }, &.{ untouched, only_empty, only_empty, no_documents, dropped });
}

test "#673: a rebuild deletes the document whose count an earlier salvage lowered, and no other" {
    var db = try zova.Database.createMemory();
    defer db.deinit();
    try db.installExtension("trgm");
    try execSql(&db, "select zova_trgm_create_index('i')");
    try execSql(&db, "select zova_trgm_put('i', 'short', 'record', 'm', '1', 'attachment upload failed')");
    try execSql(&db, "select zova_trgm_put('i', 'whole', 'record', 'm', '2', 'attachment upload failed')");
    try db.exec(
        \\delete from _zova_ext_trgm_postings where document_id = 'short' and term = (select min(term) from _zova_ext_trgm_postings);
        \\update _zova_ext_trgm_documents set term_count = term_count - 1 where document_id = 'short';
        \\update _zova_ext_trgm_terms set document_count = 1 where term = (select min(term) from _zova_ext_trgm_terms);
        \\update _zova_ext_trgm_documents set updated_at_unix = -1 where document_id = 'whole'
    );
    // The check cannot tell, but the scores of this document are wrong.
    try db.checkExtension("trgm");
    try db.rebuildExtension("trgm");
    try expectSearchIds(&db, "i", "attachment upload failed", 10, 0.0, &.{"whole"});
}

test "#673: a rebuild happens completely or not at all" {
    var at: usize = 1;
    while (true) : (at += 1) {
        try std.testing.expect(at < 100);
        var writes: usize = 0;
        for ([_]bool{ false, true }) |kill| {
            errdefer std.debug.print("#673: rebuild stopped at write {d}, kill {}\n", .{ at, kill });
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "t.zova");
            var copy_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const copy = try testingDbPath(&copy_buffer, tmp.sub_path[0..], "k.zova");
            var trip: Trip = .{ .at = at, .copy = if (kill) tmp.dir else null };
            try createTrgmToDamage(path);
            var db = try openTrgmForRebuild(path);
            defer db.deinit();
            // One document loses a trigram, one trigram has no document and all counts are gone.
            try db.sqlite_db.exec(
                \\delete from _zova_ext_trgm_postings where index_name = 'x' and document_id = 'a' and term = (select min(term) from _zova_ext_trgm_postings where index_name = 'x' and document_id = 'a');
                \\delete from _zova_ext_trgm_documents where index_name = 'z';
                \\delete from _zova_ext_trgm_terms where index_name = 'x';
            );
            const damaged = try textAlloc(&db, trgm_index_rows);
            defer std.testing.allocator.free(damaged);
            _ = sqlite.c.sqlite3_create_function_v2(db.sqlite_db.handle, "trip", 0, sqlite.c.SQLITE_UTF8, &trip, Trip.hit, null, null, null);
            var buf: [500]u8 = undefined;
            for ([_][]const u8{ "documents", "postings", "terms" }) |table| for ([_][]const u8{ "insert", "delete" }) |change| {
                try db.sqlite_db.exec(try std.fmt.bufPrintSentinel(&buf, "create temp trigger {s}_{s} before {s} on main._zova_ext_trgm_{s} when trip() begin select raise(abort, 'trip'); end", .{ change, table, change, table }, 0));
            };
            const result = db.rebuildExtension("trgm");
            writes = trip.count;
            if (writes >= at and !kill) {
                try std.testing.expectError(error.Constraint, result);
                const got = try textAlloc(&db, trgm_index_rows);
                defer std.testing.allocator.free(got);
                try std.testing.expectEqualStrings(damaged, got);
            } else {
                try result;
                try db.checkExtension("trgm");
            }
            if (writes < at or !kill) continue;
            var killed = try openTrgmForRebuild(copy);
            defer killed.deinit();
            const got = try textAlloc(&killed, trgm_index_rows);
            defer std.testing.allocator.free(got);
            try std.testing.expectEqualStrings(damaged, got);
            try killed.rebuildExtension("trgm");
            try killed.checkExtension("trgm");
        }
        if (writes < at) break;
    }
    try std.testing.expect(at > 10);
}

test "an aggregate over several trgm searches keeps the right text (#674)" {
    var db = try zova.Database.create(":memory:");
    defer db.deinit();
    try db.installExtension("trgm");
    try db.exec(
        \\select zova_trgm_create_index('x');
        \\select zova_trgm_put('x', 'document-number-1-of-three', 'record', 'namespace-number-1', 'reference-number-1', 'attachment upload failed');
        \\select zova_trgm_put('x', 'document-number-2-of-three', 'record', 'namespace-number-2', 'reference-number-2', 'database opened well');
        \\select zova_trgm_put('x', 'document-number-3-of-three', 'record', 'namespace-number-3', 'reference-number-3', 'receipt processor');
        \\create table searches(id integer primary key, text);
        \\insert into searches(text) values ('receipt processor'), ('database opened well'), ('attachment upload failed'), ('nothing like it zzz');
    );
    const from = "searches q, zova_trgm_search s where s.index_name = 'x' and s.query = q.text";
    try expectAggregatesKeepText(&db, "s.document_id", from, "document-number-3-of-three");
    try expectAggregatesKeepText(&db, "s.target_type", from, "record");
    try expectAggregatesKeepText(&db, "s.target_namespace", from, "namespace-number-3");
    try expectAggregatesKeepText(&db, "s.target_ref", from, "reference-number-3");
}
