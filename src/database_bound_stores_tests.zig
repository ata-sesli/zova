//! Public-only Database behavior tests. No private implementation helpers.

const Database = @import("zova.zig").Database;
const createGraphStore = @import("zova.zig").createGraphStore;
const createObjectStore = @import("zova.zig").createObjectStore;
const std = @import("std");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const testingUseWal = @import("zova_test_support.zig").testingUseWal;

test "bind and unbind graph store preserve external graph data" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "bind-graph-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "bind-graph-store.zova");
    try createGraphStore(store_path);

    var db = try Database.create(main_path);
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
    var db = try Database.create(main_path);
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

    var db = try Database.create(main_path);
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

    var db = try Database.create(main_path);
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

test "failed replacement bind preserves the current attached object store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "bound-bind-failure-main.zova");

    var old_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const old_store_path = try testingDbPath(&old_store_buffer, tmp.sub_path[0..], "bound-bind-failure-old.zova");

    var missing_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const missing_store_path = try testingDbPath(&missing_store_buffer, tmp.sub_path[0..], "bound-bind-failure-missing.zova");

    try createObjectStore(old_store_path);

    var db = try Database.create(main_path);
    defer db.deinit();
    try db.bindObjectStore(old_store_path);

    const id = try db.putObject("old store remains attached");
    try std.testing.expectError(error.NotZovaDatabase, db.bindObjectStore(missing_store_path));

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

    var db = try Database.create(main_path);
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

test "binding rows take the lowest free slot, keep it on rebind and count their own epoch" {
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

    var db = try Database.create(main_path);
    defer db.deinit();

    // First pass inserts each row, second pass replaces it through the update path.
    for (0..2) |_| {
        try db.bindObjectStore(object_path);
        try db.bindVectorStore(vector_path);
        try db.bindGraphStore(graph_path);
        try expectBindingRows(&db, "graph_store|default|3|0,object_store|default|1|0,vector_store|default|2|0");
    }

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

    var db = try Database.create(main_path);
    defer db.deinit();
    try db.bindGraphStore(graph_path);
    // Fill slots 2-30 with rows of other names. Until the named-store API
    // (#309) exists, rows are the only way to occupy them.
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

    var db = try Database.create(main_path);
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
        var db = try Database.create(main_path);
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
    for ([_]bool{ true, false }) |wal| {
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
            var db = try Database.create(main_path);
            defer db.deinit();
            try db.bindObjectStore(object_path);
            try db.bindGraphStore(graph_path);
            if (wal) _ = try testingUseWal(&db);
            _ = try db.putObject("before the crash");
            try db.createGraph("g");
            for ([_][]const u8{ "a", "b", "c" }) |node| try db.putGraphNode(.{ .graph_name = "g", .node_id = node, .kind = "n" });
            epochs = .{ .object = (try boundEpochs(&db, "object"))[0], .graph = (try boundEpochs(&db, "graph"))[0] };
        }

        // The graph store is three bound writes behind main, the object store
        // one ahead.
        try setStoreEpoch(graph_path, "graph", epochs.graph - 3);
        try setStoreEpoch(object_path, "object", epochs.object + 1);

        if (!wal) {
            // A rollback-journal set commits its files together, so a
            // mismatch means a wrong or stale file: open refuses it.
            try std.testing.expectError(error.BoundStoreInvalid, Database.open(main_path));
            continue;
        }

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
