//! A migration of a damaged source (#799). The step from format 10 to 11
//! copies the rows of the object tables into new tables and drops the old
//! ones with their indexes. A row that the disk lost was missing from the copy
//! without an error, because those indexes were the only sign of it.

const std = @import("std");
const backup = @import("database/backup.zig");
const c_api = @import("c_api_internal.zig");
const filesystem = @import("database/filesystem.zig");
const migration = @import("database/migration.zig");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");

const allocator = std.testing.allocator;
const cwd = std.Io.Dir.cwd;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn read(path: []const u8) ![]u8 {
    return cwd().readFileAlloc(io(), path, allocator, .limited(64 * 1024 * 1024));
}

/// What a page write that never reached the disk leaves out.
const Loss = enum {
    empty_object,
    loose_chunk,
    /// Two pages: the 39-byte object of the fixtures with its manifest.
    object,
    /// The page holds an older chunk in place of a newer one, so the table
    /// has as many rows as its index has entries.
    newer_chunk,
    /// The row of an application table, which no step touches.
    application_row,
    /// A store's row in the list of stores of a main that has stores.
    store_row,

    /// Rows added to the healthy file first.
    fn before(self: Loss) [:0]const u8 {
        return switch (self) {
            .empty_object => "insert into _zova_objects (object_id, size_bytes, chunk_count, chunker) values (zeroblob(32), 0, 0, 'fastcdc-v1')",
            .loose_chunk => "insert into _zova_chunks (chunk_hash, size_bytes, data) values (zeroblob(32), 5, cast('loose' as blob))",
            .object, .store_row => "",
            .newer_chunk =>
            \\insert into _zova_chunks (chunk_hash, size_bytes, data)
            \\values (x'804f51f71254c4081e37e7c887073560f4a6fa6cdad202e9ac67e032c43ed1e1', 5, cast('newer' as blob))
            ,
            .application_row => "create table notes (id text primary key, body text); insert into notes values ('a', 'one'), ('b', 'two')",
        };
    }

    fn lose(self: Loss) [:0]const u8 {
        return switch (self) {
            .empty_object => "delete from _zova_objects where object_id = zeroblob(32)",
            .loose_chunk => "delete from _zova_chunks where chunk_hash = zeroblob(32)",
            .object =>
            \\delete from _zova_object_chunks where object_id = (select object_id from _zova_objects where size_bytes = 39);
            \\delete from _zova_objects where size_bytes = 39
            ,
            .newer_chunk =>
            \\delete from _zova_chunks where data = cast('newer' as blob);
            \\insert into _zova_chunks (chunk_hash, size_bytes, data)
            \\values (x'da925a30e31f7fdaa7044e3e5ba4ae17670de82d677b0e7adf5700428a137a36', 5, cast('older' as blob))
            ,
            .application_row => "delete from notes where id = 'b'",
            .store_row => "delete from _zova_bound_stores where role = 'vector_store'",
        };
    }

    fn finding(self: Loss) []const u8 {
        return switch (self) {
            .newer_chunk => "missing from index",
            // The list is read before the copies are checked.
            .store_row => "SQLite cannot read all of it",
            else => "wrong # of entries in index",
        };
    }

    fn pages(self: Loss) usize {
        return if (self == .object) 2 else 1;
    }
};

fn exec(path: [:0]const u8, sql: [:0]const u8) !void {
    var raw = try sqlite.Database.open(path);
    defer raw.deinit();
    try raw.exec("pragma foreign_keys = off");
    try raw.exec(sql);
}

/// Damage `path`: the table pages that a delete of the rows changes hold the
/// state after it, and every other page, with the indexes, the state before.
fn damage(path: [:0]const u8, loss: Loss) !void {
    try exec(path, loss.before());
    const good = try read(path);
    defer allocator.free(good);
    try exec(path, loss.lose());
    const after = try read(path);
    defer allocator.free(after);

    const page_size = 4096;
    const table_leaf = 13;
    var stale: usize = 0;
    var offset: usize = page_size;
    while (offset + page_size <= @min(good.len, after.len)) : (offset += page_size) {
        const page = after[offset..][0..page_size];
        if (page[0] != table_leaf or std.mem.eql(u8, good[offset..][0..page_size], page)) continue;
        @memcpy(good[offset..][0..page_size], page);
        stale += 1;
    }
    try std.testing.expectEqual(loss.pages(), stale);
    try cwd().writeFile(io(), .{ .sub_path = path, .data = good });
}

/// A source set in a folder of its own.
pub const Source = struct {
    tmp: std.testing.TmpDir,
    dir_buffer: [std.fs.max_path_bytes]u8 = undefined,
    dir_len: usize = 0,
    /// A main with an object, a vector and a graph store.
    bound: bool,

    const suffixes = [_][]const u8{ "", ".objects", ".vectors", ".graphs" };

    pub fn init(format: u8, bound: bool) !Source {
        var self: Source = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }), .bound = bound };
        errdefer self.tmp.cleanup();
        self.dir_len = (try std.fmt.bufPrint(&self.dir_buffer, ".zig-cache/tmp/{s}", .{self.tmp.sub_path[0..]})).len;
        for (self.members()) |suffix| {
            var from_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const from = try std.fmt.bufPrint(&from_buffer, "tests/fixtures/{s}format-{d}{s}.zova", .{ if (bound) "bound-main-" else "", format, suffix });
            var to_buffer: [std.fs.max_path_bytes]u8 = undefined;
            try cwd().copyFile(from, cwd(), try self.path(&to_buffer, suffix), io(), .{});
        }
        if (bound) {
            var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
            var raw = try sqlite.Database.open(try self.path(&main_buffer, ""));
            defer raw.deinit();
            for (suffixes[1..], [_][]const u8{ "object_store", "vector_store", "graph_store" }) |suffix, role| {
                var update = try raw.prepare("update _zova_bound_stores set path = ?1 where role = ?2");
                defer update.deinit();
                var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
                try update.bindText(1, try self.path(&store_buffer, suffix));
                try update.bindText(2, role);
                try update.expectDone();
            }
        }
        return self;
    }

    pub fn deinit(self: *Source) void {
        self.tmp.cleanup();
    }

    fn members(self: *const Source) []const []const u8 {
        return if (self.bound) &suffixes else suffixes[0..1];
    }

    pub fn path(self: *const Source, buffer: []u8, suffix: []const u8) ![:0]u8 {
        return std.fmt.bufPrintSentinel(buffer, "{s}/old{s}.zova", .{ self.dir_buffer[0..self.dir_len], suffix }, 0);
    }

    pub fn migrate(self: *const Source, verify: bool) !void {
        var from_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var to_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const to = try std.fmt.bufPrintSentinel(&to_buffer, "{s}/new.zova", .{self.dir_buffer[0..self.dir_len]}, 0);
        try zova.migrateDatabase(try self.path(&from_buffer, ""), to, .{ .verify = verify });
    }

    /// The names of the folder and the bytes of every file in it.
    pub fn state(self: *Source) ![32]u8 {
        var sum: [32]u8 = @splat(0);
        var entries = self.tmp.dir.iterate();
        while (try entries.next(io())) |entry| {
            var hash = std.crypto.hash.sha2.Sha256.init(.{});
            hash.update(entry.name);
            if (entry.kind == .file) {
                const bytes = try self.tmp.dir.readFileAlloc(io(), entry.name, allocator, .limited(64 * 1024 * 1024));
                defer allocator.free(bytes);
                hash.update(bytes);
            }
            for (&sum, hash.finalResult()) |*byte, other| byte.* ^= other;
        }
        return sum;
    }

    /// The migration names the damaged file, and nothing in the folder changes.
    fn expectRefused(self: *Source, damaged: []const u8, loss: Loss, verify: bool) !void {
        const before = try self.state();
        try std.testing.expectError(error.Corrupt, self.migrate(verify));
        const detail = filesystem.takeDetail(error.Corrupt) orelse return error.TestExpectedDetail;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        for ([_][]const u8{ try self.path(&buffer, damaged), loss.finding(), "from a backup" }) |part| {
            if (std.mem.indexOf(u8, detail, part) == null) {
                std.debug.print("no \"{s}\" in: {s}\n", .{ part, detail });
                return error.TestUnexpectedDetail;
            }
        }
        try std.testing.expectEqual(before, try self.state());
    }
};

test "a migration refuses a file whose object tables lost a row, with and without verification (#799)" {
    for ([_]u8{ 9, 10 }) |format| for ([_][]const u8{ "", ".objects" }) |damaged| {
        for (std.enums.values(Loss)) |loss| for ([_]bool{ true, false }) |verify| {
            if (loss == .store_row) continue;
            errdefer std.debug.print("format {d}, file \"{s}\", {t}, verify {}\n", .{ format, damaged, loss, verify });
            var source = try Source.init(format, damaged.len != 0);
            defer source.deinit();
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            try damage(try source.path(&buffer, damaged), loss);
            try source.expectRefused(damaged, loss, verify);
        };
    };
}

test "a main with stores is checked without verification, for the step that rebuilds its store list (#799)" {
    for ([_]u8{ 9, 11, 15 }) |format| for ([_]Loss{ .application_row, .store_row }) |loss| {
        errdefer std.debug.print("format {d}, {t}\n", .{ format, loss });
        var source = try Source.init(format, true);
        defer source.deinit();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        try damage(try source.path(&buffer, ""), loss);
        try source.expectRefused("", loss, false);
    };
}

test "without verification, a file that no step rebuilds is migrated unchecked (#799)" {
    for ([_]u8{ 11, 15 }) |format| for ([_][]const u8{ "", ".objects" }) |damaged| {
        errdefer std.debug.print("format {d}, file \"{s}\"\n", .{ format, damaged });
        var source = try Source.init(format, damaged.len != 0);
        defer source.deinit();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        try damage(try source.path(&buffer, damaged), .empty_object);
        try source.expectRefused(damaged, .empty_object, true);
        try source.migrate(false);
    };
}

test "every retained format migrates, with an application's CHECK function and collation (#799)" {
    for (9..16) |format| for ([_]bool{ false, true }) |bound| for ([_]bool{ true, false }) |verify| {
        errdefer std.debug.print("format {d}, stores {}, verify {}\n", .{ format, bound, verify });
        var source = try Source.init(@intCast(format), bound);
        defer source.deinit();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const main = try source.path(&buffer, "");
        {
            var raw = try sqlite.Database.open(main);
            defer raw.deinit();
            const flags = sqlite.c.SQLITE_UTF8 | sqlite.c.SQLITE_DETERMINISTIC;
            try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_function_v2(raw.handle, "app_ok", 1, flags, null, appOk, null, null, null));
            try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_collation_v2(raw.handle, "app_order", sqlite.c.SQLITE_UTF8, null, appOrder, null));
            try raw.exec("create table checked (v check (app_ok(v))); insert into checked values (1)");
            try raw.exec("create table sorted (v text collate app_order primary key); insert into sorted values ('b'), ('a')");
            try raw.exec("create index sorted_v on sorted (v collate app_order)");
            try raw.exec("create table keyed (v text collate app_order primary key) without rowid; insert into keyed values ('b'), ('a')");
        }
        try source.migrate(verify);
    };
}

/// Whether a file with the application's tables `sql` migrates, in every
/// retained format, with and without stores and verification.
fn expectMigrates(sql: [:0]const u8, want: ?anyerror) !void {
    for (9..16) |format| for ([_]bool{ false, true }) |bound| for ([_]bool{ true, false }) |verify| {
        errdefer std.debug.print("format {d}, stores {}, verify {}: {s}\n", .{ format, bound, verify, sql });
        var source = try Source.init(@intCast(format), bound);
        defer source.deinit();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        {
            var raw = try sqlite.Database.open(try source.path(&buffer, ""));
            defer raw.deinit();
            try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_collation_v2(raw.handle, "app_order", sqlite.c.SQLITE_UTF8, null, appOrder, null));
            try raw.exec("pragma foreign_keys = off");
            try raw.exec(sql);
        }
        const before = try source.state();
        if (want) |err| {
            try std.testing.expectError(err, source.migrate(verify));
            try std.testing.expectEqual(before, try source.state());
        } else try source.migrate(verify);
    };
}

test "a migration leaves the application's foreign keys to the application (#799)" {
    for ([_][:0]const u8{
        // Without the collation, SQLite does not find these parents.
        \\create table parent (k text collate app_order primary key); insert into parent values ('a'), ('b'), ('c'), ('d'), ('e');
        \\create table child (k text references parent (k)); insert into child select k from parent;
        ,
        // A row without its parent, which SQLite allows with the keys off.
        \\create table parent (k integer primary key); create table "a ""child""" (k references parent (k)); insert into "a ""child""" values (7);
        ,
        // A foreign key that SQLite cannot use.
        "create table parent (k); create table child (k references parent (k)); insert into child values (7);",
    }) |sql| try expectMigrates(sql, null);
}

test "a migration refuses an application's row whose parent in a Zova table is not there (#799)" {
    // The parent's table is one that the step to format 11 builds again.
    try expectMigrates("create table child (k references _zova_objects (object_id)); insert into child values (x'00');", error.NotZovaDatabase);
}

test "a format-16 file without CWAL migrates and is backed up with an application's collation (#799)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    var paths: [3][:0]const u8 = undefined;
    for (&buffers, &paths, [_][]const u8{ "old", "new", "copy" }) |*buffer, *path, name| {
        path.* = try std.fmt.bufPrintSentinel(buffer, ".zig-cache/tmp/{s}/{s}.zova", .{ tmp.sub_path[0..], name }, 0);
    }
    try cwd().copyFile("tests/fixtures/alpha1-backup-format-16.zova", cwd(), paths[0], io(), .{});
    {
        var raw = try sqlite.Database.open(paths[0]);
        defer raw.deinit();
        try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_collation_v2(raw.handle, "app_order", sqlite.c.SQLITE_UTF8, null, appOrder, null));
        try raw.exec("create table sorted (v text); create index sorted_v on sorted (v collate app_order); insert into sorted values ('b'), ('a')");
    }
    try zova.migrateDatabase(paths[0], paths[1], .{});
    var db = try zova.Database.open(paths[1]);
    defer db.deinit();
    try db.backupTo(paths[2], .{});
}

/// A table whose rows are in the order of its primary key.
const Keyed = enum {
    /// In the order of a collation that only the application has.
    application_order,
    /// In the order of the application's own `NOCASE`.
    application_nocase,
    /// The first one with more rows than SQLite's check reports findings, and with
    /// a damaged table before and after it.
    application_order_and_damage,
    /// Not in the order that the primary key asks for.
    wrong_order,

    fn healthy(self: Keyed) bool {
        return self == .application_order or self == .application_nocase;
    }

    fn add(self: Keyed, path: [:0]const u8) !void {
        var raw = try sqlite.Database.open(path);
        defer raw.deinit();
        try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_collation_v2(raw.handle, "app_order", sqlite.c.SQLITE_UTF8, null, appOrder, null));
        if (self == .application_nocase) {
            try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_collation_v2(raw.handle, "nocase", sqlite.c.SQLITE_UTF8, null, appOrder, null));
            return raw.exec("create table keyed (v text collate nocase primary key) without rowid; insert into keyed values ('a'), ('c'), ('b')");
        }
        const damaged = self == .application_order_and_damage;
        if (damaged) try raw.exec("create table ahead (v); insert into ahead values (null)");
        if (self == .wrong_order) {
            try raw.exec("create table keyed (v text collate nocase primary key) without rowid; insert into keyed values ('a'), ('B')");
        } else {
            try raw.exec("create table keyed (v text collate app_order primary key) without rowid");
            try raw.exec("with recursive n(i) as (select 1 union all select i + 1 from n where i < 300) insert into keyed select printf('%03d', i) from n");
        }
        if (damaged) try raw.exec("create table behind (v); insert into behind values (null)");
        try raw.exec("pragma writable_schema = on");
        if (damaged) try raw.exec("update sqlite_schema set sql = replace(sql, '(v)', '(v not null)') where name in ('ahead', 'behind')");
        if (self == .wrong_order) try raw.exec("update sqlite_schema set sql = replace(sql, ' collate nocase', '') where name = 'keyed'");
    }
};

test "a check accepts the order of a collation that only the application has, and no other damage (#924)" {
    for (std.enums.values(Keyed)) |keyed| for ([_][]const u8{ "", ".objects" }) |file| for ([_]u8{ 11, 15 }) |format| {
        errdefer std.debug.print("{t}, file \"{s}\", format {d}\n", .{ keyed, file, format });
        var source = try Source.init(format, file.len != 0);
        defer source.deinit();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        try keyed.add(try source.path(&buffer, file));
        if (keyed.healthy()) {
            try source.migrate(true);
            continue;
        }
        const before = try source.state();
        try std.testing.expectError(error.Corrupt, source.migrate(true));
        const detail = filesystem.takeDetail(error.Corrupt) orelse return error.TestExpectedDetail;
        const finding = if (keyed == .wrong_order) "PRIMARY KEY order for keyed" else "NULL value in ";
        if (std.mem.indexOf(u8, detail, finding) == null) {
            std.debug.print("no \"{s}\" in: {s}\n", .{ finding, detail });
            return error.TestUnexpectedDetail;
        }
        try std.testing.expectEqual(before, try source.state());
    };
}

test "the check of a copy accepts the order of a collation that only the application has, and no other damage (#924)" {
    for (std.enums.values(Keyed)) |keyed| for ([_]bool{ false, true }) |attached| {
        errdefer std.debug.print("{t}, attached {}\n", .{ keyed, attached });
        var source = try Source.init(15, false);
        defer source.deinit();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try source.path(&buffer, "");
        try keyed.add(path);
        var db = try sqlite.Database.open(if (attached) ":memory:" else path);
        defer db.deinit();
        try migration.acceptAnyCollation(&db);
        if (attached) {
            var attach = try db.prepare("attach ?1 as store");
            defer attach.deinit();
            try attach.bindText(1, path);
            try attach.expectDone();
        }
        const checked = if (attached) backup.verifyQuickCheckAttached(&db, "store") else backup.verifyQuickCheckMain(&db);
        if (keyed.healthy()) try checked else try std.testing.expectError(error.Corrupt, checked);
    };
}

test "every copy of a set holds an application's table in the order of its collation (#924)" {
    for ([_]bool{ false, true }) |in_store| {
        errdefer std.debug.print("in a store {}\n", .{in_store});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [5][std.fs.max_path_bytes]u8 = undefined;
        var paths: [5][:0]const u8 = undefined;
        for (&buffers, &paths, [_][]const u8{ "main", "store", "backup", "compact", "restored" }) |*buffer, *path, name| {
            path.* = try std.fmt.bufPrintSentinel(buffer, ".zig-cache/tmp/{s}/{s}.zova", .{ tmp.sub_path[0..], name }, 0);
        }
        var db = try zova.Database.create(paths[0]);
        defer db.deinit();
        try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_collation_v2(db.sqlite_db.handle, "app_order", sqlite.c.SQLITE_UTF8, null, appOrder, null));
        if (in_store) {
            try zova.createObjectStore(paths[1]);
            try db.bindObjectStore(paths[1]);
        }
        const schema = if (in_store) "object_store" else "main";
        var sql_buffer: [200]u8 = undefined;
        try db.exec(try std.fmt.bufPrintSentinel(&sql_buffer, "create table {s}.keyed (v text collate app_order primary key) without rowid", .{schema}, 0));
        try db.exec(try std.fmt.bufPrintSentinel(&sql_buffer, "insert into {s}.keyed values ('a'), ('c'), ('b')", .{schema}, 0));
        try db.backupTo(paths[2], .{ .store_files = in_store });
        // Neither other copy is made of a store file with this table.
        if (!in_store) {
            try db.compactTo(paths[3], .{});
            try zova.restoreBackup(paths[2], paths[4], .{});
        }
        for (paths[2..if (in_store) 3 else 5]) |path| {
            var copy = try zova.Database.open(path);
            defer copy.deinit();
            try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_collation_v2(copy.sqlite_db.handle, "app_order", sqlite.c.SQLITE_UTF8, null, appOrder, null));
            var rows = try copy.prepare(try std.fmt.bufPrintSentinel(&sql_buffer, "select group_concat(v, '') from (select v from {s}.keyed order by v)", .{schema}, 0));
            defer rows.deinit();
            try std.testing.expectEqual(.row, try rows.step());
            try std.testing.expectEqualStrings("cba", rows.columnText(0));
        }
    }
}

/// Healthy content that SQLite's quick_check cannot be prepared for without
/// the application.
const Unprepared = enum {
    tokenizer,
    not_null_function,

    fn add(self: Unprepared, path: [:0]const u8) !void {
        var raw = try sqlite.Database.open(path);
        defer raw.deinit();
        switch (self) {
            .tokenizer => try raw.exec(
                \\create virtual table notes_text using fts5(x);
                \\insert into notes_text values ('hello');
                \\pragma writable_schema = 1;
                \\update sqlite_schema set sql = 'CREATE VIRTUAL TABLE notes_text USING fts5(x, tokenize=''app_tokens'')' where name = 'notes_text';
            ),
            .not_null_function => {
                const flags = sqlite.c.SQLITE_UTF8 | sqlite.c.SQLITE_DETERMINISTIC;
                try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_function_v2(raw.handle, "app_ok", 1, flags, null, appOk, null, null, null));
                try raw.exec("create table computed (x, y not null as (app_ok(x))); insert into computed values ('hello')");
            },
        }
    }

    fn query(self: Unprepared) [:0]const u8 {
        return switch (self) {
            .tokenizer => "select c0 from notes_text_content",
            .not_null_function => "select x from computed",
        };
    }
};

test "without verification, a file that needs the application's tokenizer or function migrates (#799)" {
    for ([_]u8{ 9, 10, 15 }) |format| for ([_]bool{ false, true }) |bound| for (std.enums.values(Unprepared)) |content| {
        errdefer std.debug.print("format {d}, stores {}, {t}\n", .{ format, bound, content });
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        {
            var source = try Source.init(format, bound);
            defer source.deinit();
            const main = try source.path(&buffer, "");
            try content.add(main);
            try std.testing.expectError(error.SqliteError, source.migrate(true));
            try source.migrate(false);

            var db = try zova.Database.open(try std.fmt.bufPrintSentinel(&buffer, "{s}/new.zova", .{source.dir_buffer[0..source.dir_len]}, 0));
            defer db.deinit();
            var rows = try db.prepare(content.query());
            defer rows.deinit();
            try std.testing.expectEqual(.row, try rows.step());
            try std.testing.expectEqualStrings("hello", rows.columnText(0));
            try std.testing.expectEqual(.done, try rows.step());
            var ids = try db.prepare(if (bound) "select object_id from object_store._zova_objects" else "select object_id from main._zova_objects");
            defer ids.deinit();
            var objects: usize = 0;
            while (try ids.step() == .row) : (objects += 1) {
                var object = try db.getObject(allocator, ids.columnBlob(0)[0..32].*);
                object.deinit(allocator);
            }
            try std.testing.expect(objects > 0);
        }

        // The same file with a lost row in a table that a step rebuilds. From
        // format 11 on, only a main with stores has one: the list of them.
        if (format > 10 and !bound) continue;
        const losses: []const Loss = if (format > 10) &.{.store_row} else &.{ .empty_object, .newer_chunk };
        for (losses) |loss| {
            errdefer std.debug.print("damaged: {t}\n", .{loss});
            var source = try Source.init(format, bound);
            defer source.deinit();
            const main = try source.path(&buffer, "");
            try content.add(main);
            try damage(main, loss);
            try source.expectRefused("", loss, false);
        }
    };
}

/// Makes one read of an open SQLite file fail.
const FailedRead = struct {
    const c = sqlite.c;
    var methods: c.sqlite3_io_methods = undefined;
    var original: [*c]const c.sqlite3_io_methods = undefined;
    var left: usize = 0;
    var failed = false;

    fn failOnce(target: [*c]c.sqlite3_file, buffer: ?*anyopaque, amount: c_int, offset: c.sqlite3_int64) callconv(.c) c_int {
        if (left == 0 and !failed) {
            failed = true;
            return c.SQLITE_IOERR_READ;
        }
        left -|= 1;
        return original.*.xRead.?(target, buffer, amount, offset);
    }

    /// Returns the file, whose `pMethods` the caller puts back.
    fn install(db: *sqlite.Database, allowed: usize) !*c.sqlite3_file {
        var file: *c.sqlite3_file = undefined;
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_file_control(db.handle, "main", c.SQLITE_FCNTL_FILE_POINTER, @ptrCast(&file)));
        original = file.pMethods;
        methods = original.*;
        methods.xRead = failOnce;
        file.pMethods = &methods;
        left = allowed;
        failed = false;
        return file;
    }
};

test "a read error ends the check of the copy, and is not called damage (#799)" {
    var source = try Source.init(10, false);
    defer source.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try source.path(&buffer, "");
    try Unprepared.add(.not_null_function, main);
    for ([_]bool{ true, false }) |verify| {
        var allowed: usize = 0;
        while (allowed < 2000) : (allowed += 1) {
            errdefer std.debug.print("verify {}, reads before the error: {d}\n", .{ verify, allowed });
            var db = try sqlite.Database.openWithFlags(main, .read_only);
            defer db.deinit();
            try db.exec("pragma cache_size = 1; pragma mmap_size = 0");
            const file = try FailedRead.install(&db, allowed);
            defer file.pMethods = FailedRead.original;
            const result = migration.checkOpenCopy(&db, main, verify);
            if (!FailedRead.failed) {
                try if (verify) std.testing.expectError(error.SqliteError, result) else result;
                break;
            }
            try std.testing.expectError(error.SqliteError, result);
        } else return error.NeverPassed;
        try std.testing.expect(allowed > 10);
    }
}

fn appOk(context: ?*sqlite.c.sqlite3_context, _: c_int, _: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
    sqlite.c.sqlite3_result_int(context, 1);
}

/// Descending, which a check that compared keys in another order would refuse.
fn appOrder(_: ?*anyopaque, a_len: c_int, a: ?*const anyopaque, b_len: c_int, b: ?*const anyopaque) callconv(.c) c_int {
    const left = @as([*]const u8, @ptrCast(a orelse return 0))[0..@intCast(a_len)];
    const right = @as([*]const u8, @ptrCast(b orelse return 0))[0..@intCast(b_len)];
    return switch (std.mem.order(u8, right, left)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

test "the C API gives the damaged file's name and the way out as its message (#799)" {
    var source = try Source.init(10, true);
    defer source.deinit();
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store = try source.path(&store_buffer, ".objects");
    try damage(store, .object);
    const before = try source.state();

    var from_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var to_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var message = c_api.zova_message{ .data = null, .len = 0 };
    defer c_api.zova_message_free(&message);
    const status = c_api.zova_database_migrate(&.{
        .source_path = try source.path(&from_buffer, ""),
        .destination_path = try std.fmt.bufPrintSentinel(&to_buffer, "{s}/new.zova", .{source.dir_buffer[0..source.dir_len]}, 0),
        .flags = 0,
        .out_error_message = &message,
    });
    try std.testing.expectEqual(c_api.zova_status.CORRUPT, status);
    const text = @as([*]const u8, @ptrCast(message.data.?))[0..message.len];
    try std.testing.expect(std.mem.indexOf(u8, text, store) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "from a backup") != null);
    try std.testing.expectEqual(before, try source.state());
}
