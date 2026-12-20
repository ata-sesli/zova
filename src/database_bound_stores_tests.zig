//! Public-only Database behavior tests. No private implementation helpers.

const Database = @import("zova.zig").Database;
const createGraphStore = @import("zova.zig").createGraphStore;
const createObjectStore = @import("zova.zig").createObjectStore;
const createVectorStore = @import("zova.zig").createVectorStore;
const std = @import("std");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const testingCreatePlain = @import("zova_test_support.zig").testingCreatePlain;

test "bind and unbind graph store preserve external graph data" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "bind-graph-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "bind-graph-store.zova");
    try createGraphStore(store_path);

    var db = try testingCreatePlain(main_path);
    defer db.deinit();
    try db.bindGraphStore(store_path);
    try db.createGraph("deps");
    try db.putGraphNode(.{ .graph_name = "deps", .node_id = "a", .kind = "file" });
    var info = (try db.boundGraphStore(std.testing.allocator)).?;
    defer info.deinit(std.testing.allocator);

    try db.unbindGraphStore();
    try std.testing.expect(!(try db.hasGraph("deps")));
    try db.bindGraphStore(store_path);
    try std.testing.expect(try db.hasGraphNode("deps", "a"));
}

test "graph binding rejects nonempty main storage and active transactions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "graph-reject-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "graph-reject-store.zova");
    try createGraphStore(store_path);
    var db = try testingCreatePlain(main_path);
    defer db.deinit();
    try db.createGraph("local");
    try std.testing.expectError(error.BoundStoreExists, db.bindGraphStore(store_path));
    try db.deleteGraph("local");
    try db.begin();
    try std.testing.expectError(error.ObjectTransactionActive, db.bindGraphStore(store_path));
    try db.rollback();
}

test "sequential object reader routes through a bound object store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "reader-main.zova");
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "reader-objects.zova");
    try createObjectStore(store_path);

    var db = try testingCreatePlain(main_path);
    defer db.deinit();
    try db.bindObjectStore(store_path);

    const payload = "sequential bytes from the bound object store";
    const id = try db.putObjectWithOptions(payload, .{ .profile = .deduplication });
    var reader = try db.objectReader(id);
    defer reader.deinit();

    var output: [payload.len]u8 = undefined;
    try std.testing.expectEqual(output.len, try reader.read(&output));
    try std.testing.expectEqualSlices(u8, payload, &output);
    try std.testing.expectEqual(@as(usize, 0), try reader.read(&output));
}

test "failed bound object epoch update rolls back the entire caller operation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "epoch-failure-main.zova");
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "epoch-failure-store.zova");
    try createObjectStore(store_path);

    var db = try testingCreatePlain(main_path);
    defer db.deinit();
    try db.bindObjectStore(store_path);
    try db.exec("create table caller_work (value text not null)");
    try db.exec(
        "create temp trigger reject_object_epoch before update of epoch " ++
            "on main._zova_bound_stores begin select raise(abort, 'epoch update failed'); end",
    );

    try db.begin();
    try db.exec("insert into caller_work values ('earlier work')");
    const payload = "bound object whose epoch update fails";
    try std.testing.expectError(error.Constraint, db.putObject(payload));
    try std.testing.expect(!(try db.hasObject(@import("object.zig").objectId(payload))));

    var count = try db.sqlite_db.prepare("select count(*) from caller_work");
    defer count.deinit();
    try std.testing.expect((try count.step()) == .row);
    try std.testing.expectEqual(@as(i64, 1), count.columnInt64(0));
    try db.rollback();
}

test "a bind of an already bound store returns BoundStoreExists and keeps the bound store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "bound-bind-failure-main.zova");

    var old_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const old_store_path = try testingDbPath(&old_store_buffer, tmp.sub_path[0..], "bound-bind-failure-old.zova");

    var missing_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const missing_store_path = try testingDbPath(&missing_store_buffer, tmp.sub_path[0..], "bound-bind-failure-missing.zova");

    try createObjectStore(old_store_path);

    var db = try testingCreatePlain(main_path);
    defer db.deinit();
    try db.bindObjectStore(old_store_path);

    const id = try db.putObject("old store remains attached");
    try std.testing.expectError(error.BoundStoreExists, db.bindObjectStore(missing_store_path));
    try std.testing.expectError(error.BoundStoreExists, db.bindNamedStore(.object, "default", old_store_path));
    // The same file cannot be bound under a second name either.
    try std.testing.expectError(error.BoundStoreExists, db.bindNamedStore(.object, "other", old_store_path));
    try std.testing.expectError(error.InvalidArgument, db.bindNamedStore(.object, "Other", old_store_path));

    var object = try db.getObject(std.testing.allocator, id);
    defer object.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, "old store remains attached", object.bytes);

    var info = (try db.boundObjectStore(std.testing.allocator)).?;
    defer info.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.endsWith(u8, info.path, "bound-bind-failure-old.zova"));
}

test "object store binding changes are rejected inside active transactions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "bound-transaction-main.zova");

    var store_one_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_one_path = try testingDbPath(&store_one_buffer, tmp.sub_path[0..], "bound-transaction-one.zova");

    var store_two_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_two_path = try testingDbPath(&store_two_buffer, tmp.sub_path[0..], "bound-transaction-two.zova");

    try createObjectStore(store_one_path);
    try createObjectStore(store_two_path);

    var db = try testingCreatePlain(main_path);
    defer db.deinit();

    try db.begin();
    try std.testing.expectError(error.ObjectTransactionActive, db.bindObjectStore(store_one_path));
    try db.rollback();

    try db.bindObjectStore(store_one_path);

    try db.savepoint("sp");
    try std.testing.expectError(error.ObjectTransactionActive, db.unbindObjectStore());
    try std.testing.expectError(error.ObjectTransactionActive, db.bindObjectStore(store_two_path));
    try db.releaseSavepoint("sp");
}

test "object store files are not accepted as main databases" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "role-object-store.zova");

    try createObjectStore(store_path);
    try std.testing.expectError(error.BoundStoreInvalid, Database.open(store_path));
}

test "binding rows take the lowest free slot and count their own epoch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [4][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "slots-main.zova");
    const object_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "slots-object.zova");
    const vector_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "slots-vector.zova");
    const graph_path = try testingDbPath(&buffers[3], tmp.sub_path[0..], "slots-graph.zova");
    try createObjectStore(object_path);
    try @import("zova.zig").createVectorStore(vector_path);
    try createGraphStore(graph_path);

    var db = try testingCreatePlain(main_path);
    defer db.deinit();

    try db.bindObjectStore(object_path);
    try db.bindVectorStore(vector_path);
    try db.bindGraphStore(graph_path);
    try expectBindingRows(&db, "graph_store|default|3|0,object_store|default|1|0,vector_store|default|2|0");
    // A second bind of a bound store changes nothing.
    try std.testing.expectError(error.BoundStoreExists, db.bindObjectStore(object_path));
    try expectBindingRows(&db, "graph_store|default|3|0,object_store|default|1|0,vector_store|default|2|0");

    _ = try db.putObject("epoch");
    var object_info = (try db.boundObjectStore(std.testing.allocator)).?;
    defer object_info.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 1), object_info.object_epoch);
    var vector_info = (try db.boundVectorStore(std.testing.allocator)).?;
    defer vector_info.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 0), vector_info.vector_epoch);
    var graph_info = (try db.boundGraphStore(std.testing.allocator)).?;
    defer graph_info.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 0), graph_info.graph_epoch);
    try expectBindingRows(&db, "graph_store|default|3|0,object_store|default|1|1,vector_store|default|2|0");

    // Unbind frees a slot once its row is gone; the next bind takes the
    // lowest free one, whatever its kind held before.
    try db.unbindVectorStore();
    try db.unbindObjectStore();
    try expectBindingRows(&db, "graph_store|default|3|0");
    try db.bindVectorStore(vector_path);
    try expectBindingRows(&db, "graph_store|default|3|0,vector_store|default|1|0");
    try db.bindObjectStore(object_path);
    try expectBindingRows(&db, "graph_store|default|3|0,object_store|default|2|0,vector_store|default|1|0");
}

test "a bind with every slot taken returns BoundStoreLimit and leaves the store untouched" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "limit-main.zova");
    const graph_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "limit-graph.zova");
    const object_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "limit-object.zova");
    try createGraphStore(graph_path);
    try createObjectStore(object_path);

    var db = try testingCreatePlain(main_path);
    defer db.deinit();
    try db.bindGraphStore(graph_path);
    // Fill slots 2-30 with rows of other names, without store files.
    try db.exec(
        \\with recursive n(slot) as (select 2 union all select slot + 1 from n where slot < 30)
        \\insert into _zova_bound_stores (role, name, slot, path, store_id, bound_set_id, epoch, created_at_unix)
        \\select 'graph_store', 'store_' || slot, slot, 'unused.zova', printf('%064d', slot), printf('%064d', slot), 0, 0 from n
    );
    try std.testing.expectEqual(@as(i64, 30), try scalarInt(&db, "select count(*) from _zova_bound_stores"));

    const io = std.Io.Threaded.global_single_threaded.io();
    const before = try std.Io.Dir.cwd().readFileAlloc(io, object_path, std.testing.allocator, .limited(1 << 24));
    defer std.testing.allocator.free(before);
    try std.testing.expectError(error.BoundStoreLimit, db.bindObjectStore(object_path));
    const after = try std.Io.Dir.cwd().readFileAlloc(io, object_path, std.testing.allocator, .limited(1 << 24));
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualSlices(u8, before, after);

    var split_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const split_path = try testingDbPath(&split_buffer, tmp.sub_path[0..], "limit-split.zova");
    try std.testing.expectError(error.BoundStoreLimit, db.splitObjectStore(split_path));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, split_path, .{}));
    try std.testing.expect((try db.boundObjectStore(std.testing.allocator)) == null);
    try std.testing.expectEqual(@as(i64, 30), try scalarInt(&db, "select count(*) from _zova_bound_stores"));

    // Freeing one slot makes room again.
    try db.exec("delete from _zova_bound_stores where slot = 17");
    try db.bindObjectStore(object_path);
    try std.testing.expectEqual(@as(i64, 17), try scalarInt(&db, "select slot from _zova_bound_stores where role = 'object_store'"));
}

test "the format-16 binding table rejects bad slots, names and epochs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "checks-main.zova");
    const graph_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "checks-graph.zova");
    try createGraphStore(graph_path);

    var db = try testingCreatePlain(main_path);
    defer db.deinit();
    try db.bindGraphStore(graph_path);

    const insert = "insert into _zova_bound_stores (role, name, slot, path, store_id, bound_set_id, epoch, created_at_unix) values ";
    const id = "printf('%064d', 7)";
    const rejected = [_][]const u8{
        // Duplicate slot: the graph store holds slot 1.
        "('vector_store', 'default', 1, 'x.zova', " ++ id ++ ", " ++ id ++ ", 0, 0)",
        // Slots outside 1-30, and a missing slot.
        "('vector_store', 'default', 0, 'x.zova', " ++ id ++ ", " ++ id ++ ", 0, 0)",
        "('vector_store', 'default', 31, 'x.zova', " ++ id ++ ", " ++ id ++ ", 0, 0)",
        "('vector_store', 'default', null, 'x.zova', " ++ id ++ ", " ++ id ++ ", 0, 0)",
        // Names: uppercase, leading digit, 33 characters, empty, punctuation.
        "('vector_store', 'Images', 2, 'x.zova', " ++ id ++ ", " ++ id ++ ", 0, 0)",
        "('vector_store', '1images', 2, 'x.zova', " ++ id ++ ", " ++ id ++ ", 0, 0)",
        "('vector_store', 'a23456789012345678901234567890123', 2, 'x.zova', " ++ id ++ ", " ++ id ++ ", 0, 0)",
        "('vector_store', '', 2, 'x.zova', " ++ id ++ ", " ++ id ++ ", 0, 0)",
        "('vector_store', 'my-images', 2, 'x.zova', " ++ id ++ ", " ++ id ++ ", 0, 0)",
        // Missing and negative epochs.
        "('vector_store', 'images', 2, 'x.zova', " ++ id ++ ", " ++ id ++ ", null, 0)",
        "('vector_store', 'images', 2, 'x.zova', " ++ id ++ ", " ++ id ++ ", -1, 0)",
    };
    inline for (rejected) |values| {
        try std.testing.expectError(error.Constraint, db.exec(insert ++ values));
    }
    // The longest valid name, digits and `_` after a leading letter.
    try db.exec(insert ++ "('vector_store', 'a234567890123456789012345678901_', 2, 'x.zova', " ++ id ++ ", " ++ id ++ ", 0, 0)");
    try std.testing.expectEqual(@as(i64, 2), try scalarInt(&db, "select count(*) from _zova_bound_stores"));
}

test "open refuses a binding table without the slot column" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "no-slot-main.zova");
    const graph_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "no-slot-graph.zova");
    try createGraphStore(graph_path);
    {
        var db = try testingCreatePlain(main_path);
        defer db.deinit();
        try db.bindGraphStore(graph_path);
    }
    {
        var raw = try @import("sqlite.zig").Database.open(main_path);
        defer raw.deinit();
        // `slot` is unique, so SQLite cannot drop it; renaming removes it as well.
        try raw.exec("alter table _zova_bound_stores rename column slot to member_slot");
    }
    try std.testing.expectError(error.NotZovaDatabase, Database.open(main_path));
}

/// The binding rows as `role|name|slot|epoch`, comma-separated, by role.
fn expectBindingRows(db: *Database, expected: []const u8) !void {
    var stmt = try db.prepare(
        \\select coalesce(group_concat(row, ','), '') from (
        \\  select role || '|' || name || '|' || slot || '|' || epoch as row from _zova_bound_stores order by role, name
        \\)
    );
    defer stmt.deinit();
    try std.testing.expectEqual(.row, try stmt.step());
    try std.testing.expectEqualStrings(expected, stmt.columnText(0));
}

fn scalarInt(db: *Database, sql: [:0]const u8) !i64 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try std.testing.expectEqual(.row, try stmt.step());
    return stmt.columnInt64(0);
}

/// Main's binding-row epoch and the attached store's epoch for one store kind.
fn boundEpochs(db: *Database, comptime kind: []const u8) ![2]i64 {
    var stmt = try db.prepare("select (select epoch from _zova_bound_stores where role = '" ++ kind ++ "_store')," ++
        " (select cast(value as integer) from " ++ kind ++ "_store._zova_meta where key = '" ++ kind ++ "_epoch')");
    defer stmt.deinit();
    try std.testing.expectEqual(.row, try stmt.step());
    return .{ stmt.columnInt64(0), stmt.columnInt64(1) };
}

/// Overwrite a closed store's epoch, as a crash between the commits of main
/// and the store can leave it.
fn setStoreEpoch(path: [:0]const u8, comptime kind: []const u8, epoch: i64) !void {
    var store = try @import("sqlite.zig").Database.open(path);
    defer store.deinit();
    var stmt = try store.prepare("update _zova_meta set value = ? where key = '" ++ kind ++ "_epoch'");
    defer stmt.deinit();
    var buffer: [24]u8 = undefined;
    try stmt.bindText(1, try std.fmt.bufPrint(&buffer, "{d}", .{epoch}));
    try stmt.expectDone();
}

test "a plain WAL bound set opens with store epochs apart from main, and one write realigns them" {
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
        const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "epoch-gap-main.zova");
        const object_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "epoch-gap-object.zova");
        const graph_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "epoch-gap-graph.zova");
        try createObjectStore(object_path);
        try createGraphStore(graph_path);

        var epochs: struct { object: i64, graph: i64 } = undefined;
        {
            var db = try testingCreatePlain(main_path);
            defer db.deinit();
            try db.bindObjectStore(object_path);
            try db.bindGraphStore(graph_path);
            _ = try db.putObject("before the crash");
            try db.createGraph("g");
            for ([_][]const u8{ "a", "b", "c" }) |node| try db.putGraphNode(.{ .graph_name = "g", .node_id = node, .kind = "n" });
            epochs = .{ .object = (try boundEpochs(&db, "object"))[0], .graph = (try boundEpochs(&db, "graph"))[0] };
        }

        // The graph store is three bound writes behind main, the object store
        // one ahead.
        try setStoreEpoch(graph_path, "graph", epochs.graph - 3);
        try setStoreEpoch(object_path, "object", epochs.object + 1);

        var db = try Database.open(main_path);
        defer db.deinit();
        try std.testing.expect(try db.hasObject(@import("object.zig").objectId("before the crash")));
        try std.testing.expect(try db.hasGraphNode("g", "c"));
        try std.testing.expectEqual([2]i64{ epochs.graph, epochs.graph - 3 }, try boundEpochs(&db, "graph"));
        try std.testing.expectEqual([2]i64{ epochs.object, epochs.object + 1 }, try boundEpochs(&db, "object"));

        // The next bound write sets the store's epoch from main's row.
        try db.putGraphNode(.{ .graph_name = "g", .node_id = "d", .kind = "n" });
        _ = try db.putObject("after the crash");
        try std.testing.expectEqual([2]i64{ epochs.graph + 1, epochs.graph + 1 }, try boundEpochs(&db, "graph"));
        try std.testing.expectEqual([2]i64{ epochs.object + 1, epochs.object + 1 }, try boundEpochs(&db, "object"));
    }
}

test "a store view gives only the calls of its store's kind" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [4][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "kind-main.zova");
    const objects_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "kind-objects.zova");
    const vectors_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "kind-vectors.zova");
    const graphs_path = try testingDbPath(&buffers[3], tmp.sub_path[0..], "kind-graphs.zova");
    try createObjectStore(objects_path);
    try createVectorStore(vectors_path);
    try createGraphStore(graphs_path);

    var db = try testingCreatePlain(main_path);
    defer db.deinit();
    try db.bindNamedStore(.object, "docs", objects_path);
    try db.bindNamedStore(.vector, "images", vectors_path);
    try db.bindNamedStore(.graph, "social", graphs_path);

    const docs = try db.storeView(.object, "docs");
    _ = try (try docs.objects()).putObject("doc");
    try std.testing.expectError(error.Misuse, docs.vectors());
    try std.testing.expectError(error.Misuse, docs.graphs());

    const images = try db.storeView(.vector, "images");
    try (try images.vectors()).createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
    try std.testing.expectError(error.Misuse, images.objects());
    try std.testing.expectError(error.Misuse, images.graphs());

    const social = try db.storeView(.graph, "social");
    try (try social.graphs()).createGraph("g");
    try std.testing.expectError(error.Misuse, social.objects());
    try std.testing.expectError(error.Misuse, social.vectors());

    // A view of one name never reaches a store of another kind with the
    // same name.
    try std.testing.expectError(error.BoundStoreNotFound, db.storeView(.vector, "docs"));
    try std.testing.expectError(error.BoundStoreNotFound, db.storeView(.object, "social"));
}

test "several stores of each kind are listed and reached through views" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [7][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "named-main.zova");
    const vector_default = try testingDbPath(&buffers[1], tmp.sub_path[0..], "named-vectors.zova");
    const vector_images = try testingDbPath(&buffers[2], tmp.sub_path[0..], "named-vectors-images.zova");
    const vector_text = try testingDbPath(&buffers[3], tmp.sub_path[0..], "named-vectors-text.zova");
    const object_images = try testingDbPath(&buffers[4], tmp.sub_path[0..], "named-objects-images.zova");
    const object_docs = try testingDbPath(&buffers[5], tmp.sub_path[0..], "named-objects-docs.zova");
    const graph_social = try testingDbPath(&buffers[6], tmp.sub_path[0..], "named-graphs-social.zova");
    for ([_][:0]const u8{ vector_default, vector_images, vector_text }) |path| try createVectorStore(path);
    try createObjectStore(object_images);
    try createObjectStore(object_docs);
    try createGraphStore(graph_social);

    var db = try testingCreatePlain(main_path);
    defer db.deinit();
    try db.bindNamedStore(.vector, "images", vector_images);
    try db.bindVectorStore(vector_default);
    try db.bindNamedStore(.vector, "text", vector_text);
    try db.bindNamedStore(.object, "images", object_images);
    try db.bindNamedStore(.object, "docs", object_docs);
    try db.bindNamedStore(.graph, "social", graph_social);
    try std.testing.expectError(error.BoundStoreExists, db.bindNamedStore(.vector, "text", vector_text));
    try std.testing.expectError(error.InvalidArgument, db.bindNamedStore(.vector, "", vector_text));
    try std.testing.expectError(error.InvalidArgument, db.bindNamedStore(.vector, "a23456789012345678901234567890123", vector_text));
    try expectBindingRows(&db, "graph_store|social|6|0,object_store|docs|5|0,object_store|images|4|0,vector_store|default|2|0,vector_store|images|1|0,vector_store|text|3|0");

    {
        var stores = try db.listStores(std.testing.allocator);
        defer stores.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 6), stores.items.len);
        for (stores.items, 1..) |store, slot| try std.testing.expectEqual(@as(u8, @intCast(slot)), store.slot);
        try std.testing.expectEqualStrings("images", stores.items[0].name);
        try std.testing.expectEqual(.vector, stores.items[0].kind);
        try std.testing.expectEqualStrings(vector_images, stores.items[0].path);
    }
    {
        var info = (try db.namedStoreInfo(std.testing.allocator, .object, "docs")).?;
        defer info.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(object_docs, info.path);
        try std.testing.expect((try db.namedStoreInfo(std.testing.allocator, .object, "missing")) == null);
    }

    // Vectors written through each view land only in that store.
    const images = try (try db.storeView(.vector, "images")).vectors();
    const text = try (try db.storeView(.vector, "text")).vectors();
    try images.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
    try text.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
    try db.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
    try images.putVector("c", "image", .{ .f32 = &.{ 1.0, 0.0 } });
    try text.putVector("c", "text", .{ .f32 = &.{ 0.0, 1.0 } });
    try db.putVector("c", "default", .{ .f32 = &.{ 1.0, 1.0 } });
    try std.testing.expect(try images.hasVector("c", "image"));
    try std.testing.expect(!try images.hasVector("c", "text"));
    try std.testing.expect(!try text.hasVector("c", "image"));
    try std.testing.expect(!try db.hasVector("c", "image"));
    try std.testing.expect(try db.hasVector("c", "default"));
    try std.testing.expectEqual(@as(i64, 1), try scalarInt(&db, "select count(*) from vector_store_images._zova_vectors"));
    try std.testing.expectEqual(@as(i64, 1), try scalarInt(&db, "select count(*) from vector_store_text._zova_vectors"));
    try std.testing.expectEqual(@as(i64, 1), try scalarInt(&db, "select count(*) from vector_store._zova_vectors"));
    try std.testing.expectEqual(@as(i64, 0), try scalarInt(&db, "select count(*) from main._zova_vectors"));

    const docs = try (try db.storeView(.object, "docs")).objects();
    const doc_id = try docs.putObject("a document");
    try std.testing.expect(try docs.hasObject(doc_id));
    try std.testing.expect(!try (try (try db.storeView(.object, "images")).objects()).hasObject(doc_id));

    // Object and graph kinds have no default store: unnamed calls have
    // nowhere to go. A view of one kind rejects the others.
    try std.testing.expectError(error.BoundStoreNotFound, db.putObject("nowhere"));
    try std.testing.expectError(error.BoundStoreNotFound, db.createGraph("g"));
    try std.testing.expectError(error.Misuse, (try db.storeView(.vector, "images")).graphs());
    try std.testing.expectError(error.BoundStoreNotFound, db.storeView(.graph, "missing"));
    try std.testing.expectError(error.InvalidArgument, db.storeView(.graph, "Bad"));
    const social_view = try db.storeView(.graph, "social");
    try (try social_view.graphs()).createGraph("g");

    // A view outlives nothing: after unbind its calls fail, and a later store
    // bound at the same slot is not reached through it.
    try db.unbindNamedStore(.graph, "social");
    try std.testing.expect(!social_view.isValid());
    try std.testing.expectError(error.BoundStoreNotFound, (try social_view.graphs()).hasGraph("g"));
    try db.bindNamedStore(.graph, "social", graph_social);
    try std.testing.expectError(error.BoundStoreNotFound, (try social_view.graphs()).hasGraph("g"));
    try std.testing.expect(try (try (try db.storeView(.graph, "social")).graphs()).hasGraph("g"));

    try db.unbindNamedStore(.vector, "text");
    try std.testing.expectError(error.BoundStoreNotFound, text.hasVector("c", "text"));
    try std.testing.expectError(error.BoundStoreNotFound, db.unbindNamedStore(.vector, "text"));
    try std.testing.expect(try images.hasVector("c", "image"));
}

test "a transaction across two vector stores and main commits and rolls back atomically" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "named-tx-main.zova");
    const default_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "named-tx-default.zova");
    const images_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "named-tx-images.zova");
    try createVectorStore(default_path);
    try createVectorStore(images_path);

    var db = try testingCreatePlain(main_path);
    defer db.deinit();
    try db.exec("create table notes (body text not null)");
    try db.bindVectorStore(default_path);
    try db.bindNamedStore(.vector, "images", images_path);
    const images = try (try db.storeView(.vector, "images")).vectors();
    try db.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
    try images.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });

    try db.begin();
    try db.putVector("c", "rolled", .{ .f32 = &.{ 1.0, 0.0 } });
    try images.putVector("c", "rolled", .{ .f32 = &.{ 1.0, 0.0 } });
    try db.exec("insert into notes (body) values ('rolled')");
    try db.rollback();
    try std.testing.expect(!try db.hasVector("c", "rolled"));
    try std.testing.expect(!try images.hasVector("c", "rolled"));
    try std.testing.expectEqual(@as(i64, 0), try scalarInt(&db, "select count(*) from notes"));

    try db.begin();
    try db.putVector("c", "kept", .{ .f32 = &.{ 1.0, 0.0 } });
    try images.putVector("c", "kept", .{ .f32 = &.{ 1.0, 0.0 } });
    try db.exec("insert into notes (body) values ('kept')");
    try db.commit();
    try std.testing.expect(try db.hasVector("c", "kept"));
    try std.testing.expect(try images.hasVector("c", "kept"));
    try std.testing.expectEqual(@as(i64, 1), try scalarInt(&db, "select count(*) from notes"));
}

test "thirty stores open, take a cross-store transaction, and refuse a thirty-first" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "thirty-main.zova");
    const kinds = [_]@import("zova.zig").StoreKind{ .object, .vector, .graph };
    var names: [30][8]u8 = undefined;
    var name_slices: [30][]const u8 = undefined;
    var path_buffers: [31][std.fs.max_path_bytes]u8 = undefined;
    var paths: [31][:0]const u8 = undefined;
    for (0..31) |i| {
        var file_buffer: [32]u8 = undefined;
        const file = try std.fmt.bufPrint(&file_buffer, "thirty-{d}.zova", .{i});
        paths[i] = try testingDbPath(&path_buffers[i], tmp.sub_path[0..], file);
        switch (kinds[i % 3]) {
            .object => try createObjectStore(paths[i]),
            .vector => try createVectorStore(paths[i]),
            .graph => try createGraphStore(paths[i]),
        }
        if (i < 30) name_slices[i] = try std.fmt.bufPrint(&names[i], "s{d}", .{i});
    }
    {
        var db = try testingCreatePlain(main_path);
        defer db.deinit();
        for (0..30) |i| try db.bindNamedStore(kinds[i % 3], name_slices[i], paths[i]);
        try std.testing.expectError(error.BoundStoreLimit, db.bindNamedStore(.object, "extra", paths[30]));
    }

    var db = try Database.open(main_path);
    defer db.deinit();
    var stores = try db.listStores(std.testing.allocator);
    defer stores.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 30), stores.items.len);
    try std.testing.expectEqual(@as(i64, 31), try scalarInt(&db, "select count(*) from pragma_database_list where name <> 'temp'"));

    try db.begin();
    for (0..30) |i| {
        const view = try db.storeView(kinds[i % 3], name_slices[i]);
        switch (kinds[i % 3]) {
            .object => _ = try (try view.objects()).putObject(name_slices[i]),
            .vector => try (try view.vectors()).createVectorCollection(name_slices[i], .{ .dimensions = 2, .metric = .l2 }),
            .graph => try (try view.graphs()).createGraph(name_slices[i]),
        }
    }
    try db.rollback();
    try std.testing.expect(!try (try (try db.storeView(.graph, "s2")).graphs()).hasGraph("s2"));

    try db.begin();
    for (0..30) |i| {
        const view = try db.storeView(kinds[i % 3], name_slices[i]);
        switch (kinds[i % 3]) {
            .object => _ = try (try view.objects()).putObject(name_slices[i]),
            .vector => try (try view.vectors()).createVectorCollection(name_slices[i], .{ .dimensions = 2, .metric = .l2 }),
            .graph => try (try view.graphs()).createGraph(name_slices[i]),
        }
    }
    try db.commit();
    try std.testing.expect(try (try (try db.storeView(.graph, "s29")).graphs()).hasGraph("s29"));
    try std.testing.expect(try (try (try db.storeView(.vector, "s28")).vectors()).hasVectorCollection("s28"));

    // Putting the same bytes again returns the stored object's id.
    const s0_object = try (try (try db.storeView(.object, "s0")).objects()).putObject("s0");

    // Backup, compact and restore copy every store into its own file beside
    // the copy, bound to the copied main; in-memory restore cannot.
    var copy_buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const backup_path = try testingDbPath(&copy_buffers[0], tmp.sub_path[0..], "thirty-backup.zova");
    const compact_path = try testingDbPath(&copy_buffers[1], tmp.sub_path[0..], "thirty-compact.zova");
    const restored_path = try testingDbPath(&copy_buffers[2], tmp.sub_path[0..], "thirty-restored.zova");
    try db.backupTo(backup_path, .{ .verify = true });
    try db.compactTo(compact_path, .{ .verify = true });
    try @import("zova.zig").restoreBackup(backup_path, restored_path, .{ .verify = true });
    try std.testing.expectError(error.Misuse, @import("zova.zig").restoreBackupToMemory(backup_path, .{}));
    try std.testing.expectError(error.DestinationExists, db.backupTo(compact_path, .{}));

    for ([_][:0]const u8{ backup_path, compact_path, restored_path }) |copy_path| {
        var copy = try Database.open(copy_path);
        defer copy.deinit();
        var copy_stores = try copy.listStores(std.testing.allocator);
        defer copy_stores.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 30), copy_stores.items.len);
        const stem = copy_path[0 .. copy_path.len - ".zova".len];
        for (copy_stores.items) |entry| {
            const kind_name = switch (entry.kind) {
                .object => "objects",
                .vector => "vectors",
                .graph => "graphs",
            };
            var expected_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const expected = try std.fmt.bufPrint(&expected_buffer, "{s}.{s}.{s}.zova", .{ stem, kind_name, entry.name });
            try std.testing.expectEqualStrings(expected, entry.path);
        }
        try std.testing.expect(try (try (try copy.storeView(.graph, "s29")).graphs()).hasGraph("s29"));
        try std.testing.expect(try (try (try copy.storeView(.vector, "s28")).vectors()).hasVectorCollection("s28"));
        try std.testing.expect(try (try (try copy.storeView(.object, "s0")).objects()).hasObject(s0_object));
    }
}

test "a set of default stores is still backed up into one file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "inline-main.zova");
    const vector_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "inline-vectors.zova");
    const backup_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "inline-backup.zova");
    try createVectorStore(vector_path);

    var db = try testingCreatePlain(main_path);
    defer db.deinit();
    try db.bindVectorStore(vector_path);
    try db.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
    try db.backupTo(backup_path, .{ .verify = true });

    var copy = try Database.open(backup_path);
    defer copy.deinit();
    var stores = try copy.listStores(std.testing.allocator);
    defer stores.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), stores.items.len);
    try std.testing.expect(try copy.hasVectorCollection("c"));
}

test "an all-default set with an application table in a store file is refused inline and kept with store_files (#574)" {
    try expectStoreFilesKeepApplicationTable(.plain_wal);
    // CWAL is unavailable on some platforms (Windows); plain WAL runs everywhere.
    if (comptime @import("database/cwal_set.zig").available) try expectStoreFilesKeepApplicationTable(.cwal);
}

/// An all-`default` set whose vector store file holds a table Zova does not
/// own: backup, compact and restore refuse the single-file copy, which would
/// drop the table, and leave no destination; with `store_files` they copy
/// each store into its own file and keep the table and its rows (#574).
fn expectStoreFilesKeepApplicationTable(protocol: Database.CommitProtocol) !void {
    const zova = @import("zova.zig");
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [10][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "app-main.zova");
    const object_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "app-objects.zova");
    const vector_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "app-vectors.zova");
    const graph_path = try testingDbPath(&buffers[3], tmp.sub_path[0..], "app-graphs.zova");
    const inline_path = try testingDbPath(&buffers[4], tmp.sub_path[0..], "app-inline.zova");
    const backup_path = try testingDbPath(&buffers[5], tmp.sub_path[0..], "app-backup.zova");
    const compact_path = try testingDbPath(&buffers[6], tmp.sub_path[0..], "app-compact.zova");
    const restored_path = try testingDbPath(&buffers[7], tmp.sub_path[0..], "app-restored.zova");
    const inline_store_path = try testingDbPath(&buffers[8], tmp.sub_path[0..], "app-inline.vectors.default.zova");
    try createObjectStore(object_path);
    try createVectorStore(vector_path);
    try createGraphStore(graph_path);

    var db = try testingCreatePlain(main_path);
    defer db.deinit();
    try db.bindObjectStore(object_path);
    try db.bindVectorStore(vector_path);
    try db.bindGraphStore(graph_path);
    if (protocol == .cwal) try db.setCommitProtocol(.cwal);
    const object_id = try db.putObject("payload");
    try db.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
    try db.createGraph("g");
    try db.exec("create table vector_store.ledger (request integer primary key, note text not null)");
    try db.exec("insert into vector_store.ledger (request, note) values (1, 'first'), (2, 'second')");

    // Without store_files every copy refuses and leaves nothing behind.
    try std.testing.expectError(error.Misuse, db.backupTo(inline_path, .{}));
    try std.testing.expectError(error.Misuse, db.compactTo(inline_path, .{}));
    for ([_][:0]const u8{ inline_path, inline_store_path }) |path| {
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, path, .{}));
    }

    try db.backupTo(backup_path, .{ .store_files = true });
    try db.compactTo(compact_path, .{ .store_files = true });
    try std.testing.expectError(error.Misuse, zova.restoreBackup(backup_path, inline_path, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, inline_path, .{}));
    try zova.restoreBackup(backup_path, restored_path, .{ .store_files = true });
    // An in-memory restore holds every store inline.
    try std.testing.expectError(error.Misuse, zova.restoreBackupToMemory(backup_path, .{}));
    try std.testing.expectError(error.InvalidArgument, zova.restoreBackupToMemory(backup_path, .{ .store_files = true }));

    for ([_][:0]const u8{ backup_path, compact_path, restored_path }) |copy_path| {
        var copy = try Database.open(copy_path);
        defer copy.deinit();
        var stores = try copy.listStores(std.testing.allocator);
        defer stores.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 3), stores.items.len);
        const stem = copy_path[0 .. copy_path.len - ".zova".len];
        for (stores.items) |entry| {
            try std.testing.expectEqualStrings("default", entry.name);
            const kind_name = switch (entry.kind) {
                .object => "objects",
                .vector => "vectors",
                .graph => "graphs",
            };
            var expected_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const expected = try std.fmt.bufPrint(&expected_buffer, "{s}.{s}.default.zova", .{ stem, kind_name });
            try std.testing.expectEqualStrings(expected, entry.path);
        }
        try std.testing.expectEqual(@as(i64, 2), try scalarInt(&copy, "select count(*) from vector_store.ledger"));
        try std.testing.expectEqual(@as(i64, 3), try scalarInt(&copy, "select sum(request) from vector_store.ledger"));
        try std.testing.expect(try copy.hasObject(object_id));
        try std.testing.expect(try copy.hasVectorCollection("c"));
        try std.testing.expect(try copy.hasGraph("g"));
    }

    // Without the table the single-file copy works as before.
    try db.exec("drop table vector_store.ledger");
    try db.backupTo(inline_path, .{});
    var copy = try Database.open(inline_path);
    defer copy.deinit();
    var stores = try copy.listStores(std.testing.allocator);
    defer stores.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), stores.items.len);
    try std.testing.expect(try copy.hasObject(object_id));
}

test "SQL helpers read a named vector store and a named graph store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "named-sql-main.zova");
    const vector_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "named-sql-vectors.zova");
    const graph_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "named-sql-graphs.zova");
    try createVectorStore(vector_path);
    try createGraphStore(graph_path);

    var db = try testingCreatePlain(main_path);
    defer db.deinit();
    try db.bindNamedStore(.vector, "images", vector_path);
    try db.bindNamedStore(.graph, "social", graph_path);
    const images = try (try db.storeView(.vector, "images")).vectors();
    try images.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
    try images.putVector("c", "near", .{ .f32 = &.{ 1.0, 0.0 } });
    try images.putVector("c", "far", .{ .f32 = &.{ 5.0, 0.0 } });
    const social = try (try db.storeView(.graph, "social")).graphs();
    try social.createGraph("g");
    try social.putGraphNodes(&.{ .{ .graph_name = "g", .node_id = "a", .kind = "person" }, .{ .graph_name = "g", .node_id = "b", .kind = "person" } });
    try social.putGraphEdge(.{ .graph_name = "g", .from_node_id = "a", .edge_type = "knows", .to_node_id = "b" });

    const query = [_]f32{ 1.0, 0.0 };
    {
        var stmt = try db.prepare(
            \\select vector_id from zova_vector_search
            \\where collection = 'c' and query_vector = ?1 and top_k = 1 and store = 'images'
        );
        defer stmt.deinit();
        try stmt.bindBlob(1, std.mem.sliceAsBytes(&query));
        try std.testing.expectEqual(.row, try stmt.step());
        try std.testing.expectEqualStrings("near", stmt.columnText(0));
        try std.testing.expectEqual(.done, try stmt.step());
    }
    {
        // Without a store name the helper follows the unnamed route: the
        // vector kind has stores but no default one.
        var stmt = try db.prepare(
            \\select vector_id from zova_vector_search
            \\where collection = 'c' and query_vector = ?1 and top_k = 1
        );
        defer stmt.deinit();
        try stmt.bindBlob(1, std.mem.sliceAsBytes(&query));
        try std.testing.expectError(error.SqliteError, stmt.step());
    }
    {
        var stmt = try db.prepare(
            \\select node_id from zova_graph_neighbors
            \\where graph_name = 'g' and source_node_id = 'a' and direction = 'outgoing'
            \\  and "limit" = 10 and store = 'social'
        );
        defer stmt.deinit();
        try std.testing.expectEqual(.row, try stmt.step());
        try std.testing.expectEqualStrings("b", stmt.columnText(0));
        try std.testing.expectEqual(.done, try stmt.step());
    }
    {
        var stmt = try db.prepare(
            \\select node_id from zova_graph_neighbors
            \\where graph_name = 'g' and source_node_id = 'a' and direction = 'outgoing'
            \\  and "limit" = 10 and store = 'missing'
        );
        defer stmt.deinit();
        try std.testing.expectError(error.SqliteError, stmt.step());
    }
    // Plain SQL reads a named store under its schema name.
    try std.testing.expectEqual(@as(i64, 2), try scalarInt(&db, "select count(*) from vector_store_images._zova_vectors"));
}
