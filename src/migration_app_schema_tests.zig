//! The application's views, triggers, indexes and foreign keys on the tables
//! that a migration builds again (#807). The step renames the old table, and
//! SQLite then rewrote every reference to it; the old table was dropped, so
//! they named a table that did not exist. A trigger or index on the table
//! itself went away with it. The migration reported success.

const std = @import("std");
const c_api = @import("c_api_internal.zig");
const filesystem = @import("database/filesystem.zig");
const migration = @import("database/migration.zig");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const Source = @import("migration_damaged_source_tests.zig").Source;

const allocator = std.testing.allocator;

const Rebuilt = struct {
    table: []const u8,
    key: []const u8,
    /// A column that exists in every format and that SQLite can update.
    column: []const u8,
};

/// Every table in `MigrationStep.rebuilds`; `alters` has only `_zova_chunks`.
const rebuilt_tables = [_]Rebuilt{
    .{ .table = "_zova_objects", .key = "object_id", .column = "chunker" },
    .{ .table = "_zova_chunks", .key = "chunk_hash", .column = "size_bytes" },
    .{ .table = "_zova_object_chunks", .key = "object_id, chunk_index", .column = "offset" },
    .{ .table = "_zova_bound_stores", .key = "role, name", .column = "path" },
};

/// `{T}` is the table, `{K}` its key, `{C}` its column.
fn fill(template: []const u8, table: Rebuilt) ![:0]u8 {
    const a = try std.mem.replaceOwned(u8, allocator, template, "{T}", table.table);
    defer allocator.free(a);
    const b = try std.mem.replaceOwned(u8, allocator, a, "{K}", table.key);
    defer allocator.free(b);
    const c = try std.mem.replaceOwned(u8, allocator, b, "{C}", table.column);
    defer allocator.free(c);
    return allocator.dupeSentinel(u8, c, 0);
}

const app_schema =
    \\create table "log ""{T}" (what);
    \\create table "kids {T}" (id integer primary key, {K}, foreign key ({K}) references {T} ({K}) on delete cascade);
    \\insert into "kids {T}" ({K}) select {K} from {T};
    \\create table "loose {T}" ({K}, foreign key ({K}) references "{T}" on delete set null);
    \\create view "all {T}" as select count(*) as n, count(x.{C}) from {T} as x;
    \\create trigger "note {T}" after insert on "loose {T}" begin insert into "log ""{T}" select count(*) from {T}; end;
    \\create trigger "into {T}" instead of insert on "all {T}" begin insert into "log ""{T}" select 'instead ' || count(*) from {T}; end;
    \\create trigger "second {T}" after update of {C} on {T} begin insert into "log ""{T}" select 'second' from {T} limit 1; end;
    \\create trigger "first {T}" after update of {C} on {T} when new.{C} is not null begin insert into "log ""{T}" values ('first'); end;
    \\create index "Ix {T}" on {T} ({C} collate nocase desc) where {C} <> 'none';
    \\create unique index "ux {T}" on {T} ({K}, {C});
    \\create index "text {T}" on {T} ({C}) where {C} <> "none";
;

const app_names = "name not like '\\_zova\\_%' escape '\\' and name not like 'sqlite\\_%' escape '\\'";

/// The rows of `sql`, each as SQLite prints it.
fn rows(db: *sqlite.Database, sql: [:0]const u8) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    while (try stmt.step() == .row) {
        var column: c_int = 0;
        while (column < sqlite.c.sqlite3_column_count(stmt.handle)) : (column += 1) {
            if (sqlite.c.sqlite3_column_text(stmt.handle, column)) |value| try text.appendSlice(allocator, std.mem.span(value));
            try text.append(allocator, '|');
        }
        try text.append(allocator, '\n');
    }
    return text.toOwnedSlice(allocator);
}

fn rowsOf(path: [:0]const u8, sql: [:0]const u8) ![]u8 {
    var db = try sqlite.Database.open(path);
    defer db.deinit();
    return rows(&db, sql);
}

fn expectRows(want: []const u8, db: *sqlite.Database, comptime template: []const u8, table: Rebuilt) !void {
    const sql = try fill(template, table);
    defer allocator.free(sql);
    errdefer std.debug.print("{s}: {s}\n", .{ sql, db.errorMessage() });
    const got = try rows(db, sql);
    defer allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

fn newPath(source: *const Source, buffer: []u8, name: []const u8) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buffer, "{s}/{s}.zova", .{ source.dir_buffer[0..source.dir_len], name }, 0);
}

fn tablesOf(format: u8, bound: bool) []const Rebuilt {
    if (format < 11) return if (bound) &rebuilt_tables else rebuilt_tables[0..3];
    return if (bound) rebuilt_tables[3..] else &.{};
}

/// `to` has the application's schema of `from` on `tables`, working, and
/// Zova's schema of `plain`, a migrated copy without any.
fn expectKept(from: [:0]const u8, to: [:0]const u8, plain: [:0]const u8, tables: []const Rebuilt) !void {
    const app_sql = "select type, name, tbl_name, sql from sqlite_schema where " ++ app_names ++ " order by type, name";
    const app_before = try rowsOf(from, app_sql);
    defer allocator.free(app_before);
    const app_after = try rowsOf(to, app_sql);
    defer allocator.free(app_after);
    try std.testing.expectEqualStrings(app_before, app_after);
    const zova_sql = "select type, name, tbl_name, sql from sqlite_schema where not (" ++ app_names ++ ") and tbl_name like '\\_zova\\_%' escape '\\' order by type, name";
    const zova_plain = try rowsOf(plain, zova_sql);
    defer allocator.free(zova_plain);
    const zova_after = try rowsOf(to, zova_sql);
    defer allocator.free(zova_after);
    try std.testing.expectEqualStrings(zova_plain, zova_after);

    var db = try sqlite.Database.open(to);
    defer db.deinit();
    var old = try sqlite.Database.open(from);
    defer old.deinit();
    try db.exec("pragma foreign_keys = on");
    for (tables) |table| {
        errdefer std.debug.print("table {s}\n", .{table.table});
        const count = try fill("select count(*) from {T}", table);
        defer allocator.free(count);
        const n = try rows(&db, count);
        defer allocator.free(n);
        var expected: [64]u8 = undefined;
        // The rows of the child, the view and the trigger of another table.
        try expectRows(n, &db, "select count(*) from \"kids {T}\"", table);
        try expectRows(try std.fmt.bufPrint(&expected, "{s}{s}", .{ n[0 .. n.len - 1], n }), &db, "select * from \"all {T}\"", table);
        try expectRows("", &db, "insert into \"loose {T}\" select {K} from {T} limit 1", table);
        try expectRows(n, &db, "select count(*) from {T} indexed by \"Ix {T}\" where {C} <> 'none'", table);
        if (std.mem.eql(u8, n, "0|\n")) continue;
        try expectRows(n, &db, "select what from \"log \"\"{T}\"", table);
        const instead = try fill("insert into \"all {T}\" values (1, 1)", table);
        defer allocator.free(instead);
        try db.exec(instead);
        try expectRows(try std.fmt.bufPrint(&expected, "instead {s}", .{n}), &db, "select what from \"log \"\"{T}\" order by rowid desc limit 1", table);
        // The foreign key refuses a parent that does not exist.
        const one_key = std.mem.indexOfScalar(u8, table.key, ',') == null;
        const orphan = try fill(if (one_key) "insert into \"loose {T}\" values (x'00')" else "insert into \"loose {T}\" values (x'00', 7)", table);
        defer allocator.free(orphan);
        try std.testing.expectError(error.Constraint, db.exec(orphan));
        // The triggers on the table fire in the order they did.
        const update = try fill("delete from \"log \"\"{T}\"; update {T} set {C} = {C} where rowid = (select min(rowid) from {T})", table);
        defer allocator.free(update);
        try db.exec(update);
        try old.exec(update);
        const log = try fill("select what from \"log \"\"{T}\" order by rowid", table);
        defer allocator.free(log);
        const fired = try rows(&db, log);
        defer allocator.free(fired);
        const old_fired = try rows(&old, log);
        defer allocator.free(old_fired);
        try std.testing.expectEqualStrings(old_fired, fired);
        try std.testing.expect(std.mem.indexOf(u8, fired, "first") != null and std.mem.indexOf(u8, fired, "second") != null);
    }
    try expectRows("ok|\n", &db, "pragma integrity_check", rebuilt_tables[0]);
    try expectRows("", &db, "pragma foreign_key_check", rebuilt_tables[0]);
}

fn addSchema(path: [:0]const u8, tables: []const Rebuilt) !void {
    var raw = try sqlite.Database.open(path);
    defer raw.deinit();
    for (tables) |table| {
        const sql = try fill(app_schema, table);
        defer allocator.free(sql);
        try raw.exec(sql);
    }
}

test "a migration keeps the application's schema on the tables that it builds again (#807)" {
    for ([_]u8{ 9, 10, 11, 14, 15 }) |format| for ([_]bool{ false, true }) |bound| for ([_]bool{ true, false }) |verify| {
        const tables = tablesOf(format, bound);
        if (tables.len == 0) continue;
        errdefer std.debug.print("format {d}, stores {}, verify {}\n", .{ format, bound, verify });
        var plain = try Source.init(format, bound);
        defer plain.deinit();
        try plain.migrate(verify);
        var source = try Source.init(format, bound);
        defer source.deinit();
        var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
        try addSchema(try source.path(&buffers[0], ""), tables);
        // An object store has the object tables of a main.
        const in_store = bound and format < 11;
        if (in_store) try addSchema(try source.path(&buffers[0], ".objects"), rebuilt_tables[0..3]);
        try source.migrate(verify);
        {
            var db = try zova.Database.open(try newPath(&source, &buffers[0], "new"));
            db.deinit();
        }
        for ([_][]const u8{ "", ".objects" }, [_][]const Rebuilt{ tables, rebuilt_tables[0..3] }) |suffix, in_file| {
            if (suffix.len != 0 and !in_store) continue;
            errdefer std.debug.print("file \"{s}\"\n", .{suffix});
            var name: [16]u8 = undefined;
            const new = try std.fmt.bufPrint(&name, "new{s}", .{suffix});
            try expectKept(try source.path(&buffers[0], suffix), try newPath(&source, &buffers[1], new), try newPath(&plain, &buffers[2], new), in_file);
        }
    };
}

fn appOrder(_: ?*anyopaque, a_len: c_int, a: ?*const anyopaque, b_len: c_int, b: ?*const anyopaque) callconv(.c) c_int {
    const left = @as([*]const u8, @ptrCast(a orelse return 0))[0..@intCast(a_len)];
    const right = @as([*]const u8, @ptrCast(b orelse return 0))[0..@intCast(b_len)];
    return switch (std.mem.order(u8, right, left)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

fn appKey(context: ?*sqlite.c.sqlite3_context, _: c_int, args: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
    sqlite.c.sqlite3_result_value(context, args[0]);
}

test "a migration refuses an index that it cannot create again, and names it (#807)" {
    const Case = struct { sql: []const u8, reason: []const u8 };
    const cases = [_]Case{
        .{ .sql = "create index \"app \"\"ix\" on {T} ({C} collate app_order)", .reason = "app_order" },
        .{ .sql = "create index \"app \"\"ix\" on {T} (app_key({C}))", .reason = "app_key" },
        .{ .sql = "create index \"app \"\"ix\" on {T} ({C}) where app_key({C}) = 1", .reason = "app_key" },
    };
    for ([_]u8{ 9, 10, 15 }) |format| for ([_]bool{ false, true }) |bound| for (tablesOf(format, bound)) |table| {
        for (cases) |case| try expectRefused(format, bound, table, case.sql, case.reason);
        if (!std.mem.eql(u8, table.table, "_zova_bound_stores")) continue;
        // Format 16 has no such column. SQLite takes the quoted name of a
        // missing column for a text, and so in the old format `"slot"`, which
        // is a column in format 16.
        try expectRefused(format, bound, table, "create index \"app \"\"ix\" on {T} (object_epoch)", "object_epoch");
        for ([_][]const u8{
            "create index \"app \"\"ix\" on {T} (\"Object_Epoch\")",
            "create index \"app \"\"ix\" on {T} ({C}) where \"object_epoch\" > 1",
            "create index \"app \"\"ix\" on {T} ({C}) where {C} <> \"slot\"",
        }) |quoted| try expectRefused(format, bound, table, quoted, "in double quotes");
    };
}

fn expectParts(parts: []const []const u8, text: []const u8) !void {
    for (parts) |part| {
        if (std.mem.indexOf(u8, text, part) != null) continue;
        std.debug.print("no \"{s}\" in: {s}\n", .{ part, text });
        return error.TestUnexpectedDetail;
    }
}

fn expectRefused(format: u8, bound: bool, table: Rebuilt, template: []const u8, reason: []const u8) !void {
    const sql = try fill(template, table);
    defer allocator.free(sql);
    errdefer std.debug.print("format {d}, stores {}: {s}\n", .{ format, bound, sql });
    var source = try Source.init(format, bound);
    defer source.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try source.path(&buffer, "");
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    // An object store has the object tables, too.
    const in_store = bound and format < 14 and !std.mem.eql(u8, table.table, "_zova_bound_stores");
    const path = try source.path(&path_buffer, if (in_store) ".objects" else "");
    {
        var raw = try sqlite.Database.open(path);
        defer raw.deinit();
        const flags = sqlite.c.SQLITE_UTF8 | sqlite.c.SQLITE_DETERMINISTIC;
        try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_function_v2(raw.handle, "app_key", 1, flags, null, appKey, null, null, null));
        try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_collation_v2(raw.handle, "app_order", sqlite.c.SQLITE_UTF8, null, appOrder, null));
        try raw.exec(sql);
    }
    const before = try source.state();
    var new_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const new = try newPath(&source, &new_buffer, "new");
    const parts = [_][]const u8{ path, "app \"ix", table.table, reason, "Nothing was migrated. Drop the index, migrate, then create it" };
    for ([_]bool{ true, false }) |verify| {
        errdefer std.debug.print("verify {}\n", .{verify});
        try std.testing.expectError(error.SqliteError, source.migrate(verify));
        try expectParts(&parts, filesystem.takeDetail(error.SqliteError) orelse return error.TestExpectedDetail);

        var plan = try zova.planMigration(allocator, main, new, .{ .verify = verify }, zova.bundledExtensionRegistry());
        defer plan.deinit(allocator);
        try std.testing.expectEqual(@as(?zova.Error, error.SqliteError), plan.failure);
        try std.testing.expectEqual(.failed, plan.preflight);
        try expectParts(&parts, zova.takeErrorDetail(error.SqliteError) orelse return error.TestExpectedDetail);

        var message = c_api.zova_message{ .data = null, .len = 0 };
        defer c_api.zova_message_free(&message);
        try std.testing.expectEqual(c_api.zova_status.SQLITE_ERROR, c_api.zova_database_migrate(&.{
            .source_path = main,
            .destination_path = new,
            .flags = if (verify) 0 else @import("c_api/types.zig").ZOVA_MIGRATE_NO_VERIFY,
            .out_error_message = &message,
        }));
        try expectParts(&parts, @as([*]const u8, @ptrCast(message.data.?))[0..message.len]);
        try std.testing.expectEqual(before, try source.state());
    }
    // The way out that the message names.
    var raw = try sqlite.Database.open(path);
    try raw.exec("drop index \"app \"\"ix\"");
    raw.deinit();
    try source.migrate(true);
}

test "a migration refuses an index with the name of a column that a step adds in double quotes (#807)" {
    const cases = [_][]const u8{
        "create index \"app \"\"ix\" on {T} (\"encoding\")",
        "create index \"app \"\"ix\" on {T} (size_bytes || \"Encoding\")",
        "create index \"app \"\"ix\" on {T} (size_bytes) where \"encoding\" = 0",
    };
    for ([_]u8{ 9, 10, 11, 12, 13 }) |format| for ([_]bool{ false, true }) |bound| for (cases) |case|
        try expectRefused(format, bound, rebuilt_tables[1], case, "double quotes");
}

test "a migration keeps an index on a table that a step only adds a column to (#807)" {
    for ([_]u8{ 11, 13, 14 }) |format| for ([_]bool{ true, false }) |verify| {
        errdefer std.debug.print("format {d}, verify {}\n", .{ format, verify });
        var source = try Source.init(format, false);
        defer source.deinit();
        var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
        const from = try source.path(&buffers[0], "");
        {
            var raw = try sqlite.Database.open(from);
            defer raw.deinit();
            try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_collation_v2(raw.handle, "app_order", sqlite.c.SQLITE_UTF8, null, appOrder, null));
            try raw.exec("create index ix on _zova_chunks (size_bytes collate app_order) where size_bytes <> 'encoding'");
            // Format 14 has the column, so its name in double quotes is one.
            if (format == 14) try raw.exec("create index quoted on _zova_chunks (\"encoding\")");
        }
        try source.migrate(verify);
        const sql = "select sql from sqlite_schema where name in ('ix', 'quoted') order by name";
        const want = try rowsOf(from, sql);
        defer allocator.free(want);
        const got = try rowsOf(try newPath(&source, &buffers[1], "new"), sql);
        defer allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
    };
}

test "a migration refuses the name of Zova's own index, and says so (#807)" {
    const name = "_zova_object_chunks_chunk_hash_idx";
    const Case = struct { kind: []const u8, sql: [:0]const u8, has: []const u8 };
    const cases = [_]Case{
        .{ .kind = "index", .sql = "create index " ++ name ++ " on _zova_object_chunks (offset)", .has = " has the index \"" ++ name ++ "\" on the table \"_zova_object_chunks\", but" },
        .{ .kind = "index", .sql = "create table app (x); create index " ++ name ++ " on app (x)", .has = " has the index \"" ++ name ++ "\" on the table \"app\", but" },
        .{ .kind = "table", .sql = "create table " ++ name ++ " (x)", .has = " has the table \"" ++ name ++ "\", but" },
        .{ .kind = "view", .sql = "create view " ++ name ++ " as select 1", .has = " has the view \"" ++ name ++ "\", but" },
    };
    for ([_]u8{ 9, 10, 11, 12 }) |format| for (cases) |case| {
        errdefer std.debug.print("format {d}: {s}\n", .{ format, case.sql });
        // Such an index makes the file no valid Zova database there.
        if (format >= 11 and std.mem.eql(u8, case.kind, "index")) continue;
        var source = try Source.init(format, false);
        defer source.deinit();
        var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
        const from = try source.path(&buffers[0], "");
        var raw = try sqlite.Database.open(from);
        defer raw.deinit();
        try raw.exec(case.sql);
        const parts = [_][]const u8{ from, case.has, "Nothing was migrated", "under another name" };
        try std.testing.expectError(error.SqliteError, source.migrate(true));
        try expectParts(&parts, filesystem.takeDetail(error.SqliteError) orelse return error.TestExpectedDetail);
        var plan = try zova.planMigration(allocator, from, try newPath(&source, &buffers[1], "new"), .{}, zova.bundledExtensionRegistry());
        defer plan.deinit(allocator);
        try std.testing.expectEqual(@as(?zova.Error, error.SqliteError), plan.failure);
        try expectParts(&parts, zova.takeErrorDetail(error.SqliteError) orelse return error.TestExpectedDetail);
        var drop: [64]u8 = undefined;
        try raw.exec(try std.fmt.bufPrintSentinel(&drop, "drop {s} " ++ name, .{case.kind}, 0));
        try source.migrate(true);
    };
    // A trigger can share its name with an index, and stays.
    for ([_]u8{ 9, 10, 11, 12 }) |format| {
        errdefer std.debug.print("format {d}: trigger\n", .{format});
        var source = try Source.init(format, false);
        defer source.deinit();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        {
            var raw = try sqlite.Database.open(try source.path(&buffer, ""));
            defer raw.deinit();
            try raw.exec("create table app (x); create trigger " ++ name ++ " after insert on app begin select 1; end");
        }
        try source.migrate(true);
        var new = try sqlite.Database.open(try newPath(&source, &buffer, "new"));
        defer new.deinit();
        const kinds = try rows(&new, "select type from sqlite_schema where name = '" ++ name ++ "' order by 1");
        defer allocator.free(kinds);
        try std.testing.expectEqualStrings("index|\ntrigger|\n", kinds);
    }
    // With Zova's own text it is what a later step creates.
    var source = try Source.init(10, false);
    defer source.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    {
        var raw = try sqlite.Database.open(try source.path(&buffer, ""));
        defer raw.deinit();
        try raw.exec("create index " ++ name ++ " on _zova_object_chunks(chunk_hash)");
    }
    try source.migrate(true);
}

test "no trigger of the application fires during a migration (#807)" {
    for ([_]u8{ 9, 10, 11, 12, 13, 14, 15 }) |format| for ([_]bool{ false, true }) |bound| {
        errdefer std.debug.print("format {d}, stores {}\n", .{ format, bound });
        var source = try Source.init(format, bound);
        defer source.deinit();
        const members: []const []const u8 = if (bound) &.{ "", ".objects", ".vectors", ".graphs" } else &.{""};
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        for (members) |suffix| {
            var raw = try sqlite.Database.open(try source.path(&buffer, suffix));
            defer raw.deinit();
            const make = try rows(&raw,
                \\select printf('create trigger "%s on %s" after %s on %s begin insert into app_log values (''%s %s''); end;', e, name, e, name, e, name)
                \\from sqlite_schema, (select 'insert' as e union all select 'update' union all select 'delete')
                \\where type = 'table' and name like '\_zova\_%' escape '\'
            );
            defer allocator.free(make);
            try std.testing.expect(std.mem.indexOf(u8, make, "on _zova_meta") != null);
            for (make) |*byte| if (byte.* == '|') {
                byte.* = ' ';
            };
            const sql = try std.fmt.allocPrintSentinel(allocator, "create table app_log (what); {s}", .{make}, 0);
            defer allocator.free(sql);
            try raw.exec(sql);
        }
        try source.migrate(true);
        for (members) |suffix| {
            errdefer std.debug.print("file \"{s}\"\n", .{suffix});
            var name: [16]u8 = undefined;
            const fired = try rowsOf(try newPath(&source, &buffer, try std.fmt.bufPrint(&name, "new{s}", .{suffix})), "select * from app_log");
            defer allocator.free(fired);
            try std.testing.expectEqualStrings("", fired);
        }
    };
}

test "a step keeps the connection's settings, and no cascade deletes a row (#807)" {
    const c = sqlite.c;
    for ([_]u8{ 10, 15 }) |format| for ([_]c_int{ 0, 1 }) |keys| for ([_]c_int{ 0, 1 }) |legacy| for ([_]bool{ true, false }) |succeeds| {
        errdefer std.debug.print("format {d}, foreign_keys {d}, legacy_alter_table {d}, succeeds {}\n", .{ format, keys, legacy, succeeds });
        var source = try Source.init(format, true);
        defer source.deinit();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        // An object store has rows in its object tables, main in its store list.
        const table = if (format == 10) rebuilt_tables[0] else rebuilt_tables[3];
        const path = try source.path(&buffer, if (format == 10) ".objects" else "");
        try addSchema(path, &.{table});
        var db = try sqlite.Database.open(path);
        defer db.deinit();
        const child = "select count(*) from \"kids {T}\"";
        const sql = try fill(child, table);
        defer allocator.free(sql);
        const n = try rows(&db, sql);
        defer allocator.free(n);
        try std.testing.expect(!std.mem.eql(u8, n, "0|\n"));
        if (!succeeds) {
            // A row without its parent ends the step after it built the table.
            const orphan = try fill(if (format == 10) "insert into \"kids {T}\" ({K}) values (x'00')" else "insert into \"kids {T}\" ({K}) values ('a', 'b')", table);
            defer allocator.free(orphan);
            try db.exec("pragma foreign_keys = off");
            try db.exec(orphan);
        }
        const settings = [_]c_int{ c.SQLITE_DBCONFIG_ENABLE_FKEY, c.SQLITE_DBCONFIG_LEGACY_ALTER_TABLE, c.SQLITE_DBCONFIG_ENABLE_TRIGGER };
        for (settings, [_]c_int{ keys, legacy, keys }) |op, value|
            try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_db_config(db.handle, op, value, @as(?*c_int, null)));
        if (succeeds) {
            try std.testing.expectEqual(@as(u32, format) + 1, try migration.runMigrationStep(&db));
            try expectRows(n, &db, child, table);
        } else try std.testing.expectError(error.NotZovaDatabase, migration.runMigrationStep(&db));
        for (settings, [_]c_int{ keys, legacy, keys }) |op, want| {
            var value: c_int = -1;
            try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_db_config(db.handle, op, @as(c_int, -1), &value));
            try std.testing.expectEqual(want, value);
        }
    };
}
