//! EXPERIMENT (not production; #408 C3 alternative V). Accounting through a
//! transaction-participating virtual table, the FTS5 pattern: capture
//! triggers insert changed keys into `zova_exp_acc_N`, an in-memory set;
//! SQLite reports savepoints and statement rollbacks (`xSavepoint`,
//! `xRollbackTo`, `xRelease`) and transaction ends (`xRollback`,
//! `xCommit`); `xSync`, inside COMMIT before the pager commits, writes the
//! log rows and applies the summary and counter changes once, aggregated.
//! The enforcement trigger fires on that one counter update.
//!
//! Prototype limits: one integer key (rowid tables); one tracked table per
//! connection.
const std = @import("std");
const sqlite = @import("sqlite.zig");
const c = sqlite.c;

pub const Acc = struct {
    db: *c.sqlite3,
    id: i64,
    keys: std.ArrayList(i64) = .empty,
    seen: std.AutoHashMapUnmanaged(i64, usize) = .empty,
    /// marks[i]: keys.len when savepoint i began.
    marks: std.ArrayList(usize) = .empty,
    stmts: [8]?*c.sqlite3_stmt = @splat(null),
    allocator: std.mem.Allocator = std.heap.c_allocator,
    flushes: u64 = 0,

    fn clear(self: *Acc) void {
        self.keys.clearRetainingCapacity();
        self.seen.clearRetainingCapacity();
        self.marks.clearRetainingCapacity();
    }

    fn truncate(self: *Acc, len: usize) void {
        for (self.keys.items[len..]) |k| _ = self.seen.remove(k);
        self.keys.shrinkRetainingCapacity(len);
    }

    fn add(self: *Acc, key: i64) !void {
        const gop = try self.seen.getOrPut(self.allocator, key);
        if (gop.found_existing) return;
        gop.value_ptr.* = self.keys.items.len;
        try self.keys.append(self.allocator, key);
    }

    pub fn deinit(self: *Acc) void {
        for (&self.stmts) |*s| {
            _ = c.sqlite3_finalize(s.*);
            s.* = null;
        }
        self.keys.deinit(self.allocator);
        self.seen.deinit(self.allocator);
        self.marks.deinit(self.allocator);
    }

    fn stmt(self: *Acc, i: usize, comptime fmt: []const u8) !*c.sqlite3_stmt {
        if (self.stmts[i]) |s| return s;
        var buf: [1024]u8 = undefined;
        const sql = try std.fmt.bufPrintSentinel(&buf, fmt, .{ .id = self.id }, 0);
        var s: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v3(self.db, sql.ptr, -1, c.SQLITE_PREPARE_PERSISTENT, &s, null) != c.SQLITE_OK) return error.Sqlite;
        self.stmts[i] = s;
        return s.?;
    }

    fn done(s: *c.sqlite3_stmt) !void {
        const rc = c.sqlite3_step(s);
        _ = c.sqlite3_reset(s);
        if (rc != c.SQLITE_DONE and rc != c.SQLITE_ROW) return error.Sqlite;
    }

    /// Write the transaction's keys: log rows at the current revision,
    /// summaries and counters by aggregate.
    fn flush(self: *Acc) !void {
        if (self.keys.items.len == 0) return;
        self.flushes += 1;
        const keys = self.keys.items;
        const st = try self.stmt(0, "select rev, floor from _zova_ct_state where id = {[id]d}");
        if (c.sqlite3_step(st) != c.SQLITE_ROW) {
            _ = c.sqlite3_reset(st);
            return error.Sqlite;
        }
        const cur = c.sqlite3_column_int64(st, 0);
        const floor = c.sqlite3_column_int64(st, 1);
        _ = c.sqlite3_reset(st);

        // Rows moving from older revisions, per revision.
        var moved_ret: [2]i64 = .{ 0, 0 };
        var moved_rec: [2]i64 = .{ 0, 0 };
        const old = try self.stmt(1, "select l.rev, count(*), sum(l.bytes) from carray(?1) k join _zova_ct_log_{[id]d} l on l.k0 = k.value where l.rev <> ?2 group by l.rev");
        const dec = try self.stmt(2, "update _zova_ct_rev_{[id]d} set rows = rows - ?2, bytes = bytes - ?3 where rev = ?1");
        const empty = try self.stmt(3, "delete from _zova_ct_rev_{[id]d} where rev = ?1 and rows = 0");
        if (c.sqlite3_carray_bind(old, 1, @ptrCast(keys.ptr), @intCast(keys.len), c.SQLITE_CARRAY_INT64, null) != c.SQLITE_OK) return error.Sqlite;
        _ = c.sqlite3_bind_int64(old, 2, cur);
        while (true) {
            const rc = c.sqlite3_step(old);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) {
                _ = c.sqlite3_reset(old);
                return error.Sqlite;
            }
            const rev = c.sqlite3_column_int64(old, 0);
            const n = c.sqlite3_column_int64(old, 1);
            const b = c.sqlite3_column_int64(old, 2);
            if (rev <= floor) {
                moved_rec[0] += n;
                moved_rec[1] += b;
            } else {
                moved_ret[0] += n;
                moved_ret[1] += b;
                _ = c.sqlite3_bind_int64(dec, 1, rev);
                _ = c.sqlite3_bind_int64(dec, 2, n);
                _ = c.sqlite3_bind_int64(dec, 3, b);
                try done(dec);
                _ = c.sqlite3_bind_int64(empty, 1, rev);
                try done(empty);
            }
        }
        _ = c.sqlite3_reset(old);

        // The current revision's totals before and after the upsert.
        const at = try self.stmt(4, "select count(*), coalesce(sum(bytes), 0) from _zova_ct_log_{[id]d} where rev = ?1");
        _ = c.sqlite3_bind_int64(at, 1, cur);
        if (c.sqlite3_step(at) != c.SQLITE_ROW) return error.Sqlite;
        const before = [2]i64{ c.sqlite3_column_int64(at, 0), c.sqlite3_column_int64(at, 1) };
        _ = c.sqlite3_reset(at);
        const up = try self.stmt(5, "insert into _zova_ct_log_{[id]d}(k0, rev) select value, ?2 from carray(?1) where true on conflict(k0) do update set rev = excluded.rev where rev <> excluded.rev");
        if (c.sqlite3_carray_bind(up, 1, @ptrCast(keys.ptr), @intCast(keys.len), c.SQLITE_CARRAY_INT64, null) != c.SQLITE_OK) return error.Sqlite;
        _ = c.sqlite3_bind_int64(up, 2, cur);
        try done(up);
        _ = c.sqlite3_bind_int64(at, 1, cur);
        if (c.sqlite3_step(at) != c.SQLITE_ROW) return error.Sqlite;
        const after = [2]i64{ c.sqlite3_column_int64(at, 0), c.sqlite3_column_int64(at, 1) };
        _ = c.sqlite3_reset(at);

        const sum = try self.stmt(6, "insert into _zova_ct_rev_{[id]d}(rev, rows, bytes) values (?1, ?2, ?3) on conflict(rev) do update set rows = excluded.rows, bytes = excluded.bytes");
        _ = c.sqlite3_bind_int64(sum, 1, cur);
        _ = c.sqlite3_bind_int64(sum, 2, after[0]);
        _ = c.sqlite3_bind_int64(sum, 3, after[1]);
        try done(sum);
        // One counter update: the enforcement trigger fires here, once.
        const counters = try self.stmt(7, "update _zova_ct_state set rows_retained = rows_retained - ?1 + ?3, bytes_retained = bytes_retained - ?2 + ?4," ++
            " rows_reclaimable = rows_reclaimable - ?5, bytes_reclaimable = bytes_reclaimable - ?6 where id = {[id]d}");
        _ = c.sqlite3_bind_int64(counters, 1, moved_ret[0]);
        _ = c.sqlite3_bind_int64(counters, 2, moved_ret[1]);
        _ = c.sqlite3_bind_int64(counters, 3, after[0] - before[0]);
        _ = c.sqlite3_bind_int64(counters, 4, after[1] - before[1]);
        _ = c.sqlite3_bind_int64(counters, 5, moved_rec[0]);
        _ = c.sqlite3_bind_int64(counters, 6, moved_rec[1]);
        try done(counters);
        self.keys.clearRetainingCapacity();
        self.seen.clearRetainingCapacity();
    }
};

const Table = struct {
    base: c.sqlite3_vtab,
    acc: *Acc,
};

const Cursor = struct {
    base: c.sqlite3_vtab_cursor,
};

fn connect(db: ?*c.sqlite3, aux: ?*anyopaque, argc: c_int, argv: [*c]const [*c]const u8, pp: [*c][*c]c.sqlite3_vtab, err: [*c][*c]u8) callconv(.c) c_int {
    _ = argc;
    _ = argv;
    _ = err;
    const rc = c.sqlite3_declare_vtab(db, "create table x(k0)");
    if (rc != c.SQLITE_OK) return rc;
    _ = c.sqlite3_vtab_config(db, c.SQLITE_VTAB_INNOCUOUS);
    const t = std.heap.c_allocator.create(Table) catch return c.SQLITE_NOMEM;
    t.* = .{ .base = .{ .pModule = &module, .nRef = 0, .zErrMsg = null }, .acc = @ptrCast(@alignCast(aux.?)) };
    pp.* = &t.base;
    return c.SQLITE_OK;
}

fn tableOf(v: ?*c.sqlite3_vtab) *Table {
    return @fieldParentPtr("base", v.?);
}

fn disconnect(v: ?*c.sqlite3_vtab) callconv(.c) c_int {
    std.heap.c_allocator.destroy(tableOf(v));
    return c.SQLITE_OK;
}

fn bestIndex(v: ?*c.sqlite3_vtab, info: ?*c.sqlite3_index_info) callconv(.c) c_int {
    _ = v;
    info.?.estimatedCost = 1e9;
    return c.SQLITE_OK;
}

fn open(v: ?*c.sqlite3_vtab, pp: [*c][*c]c.sqlite3_vtab_cursor) callconv(.c) c_int {
    _ = v;
    const cur = std.heap.c_allocator.create(Cursor) catch return c.SQLITE_NOMEM;
    cur.* = .{ .base = .{ .pVtab = null } };
    pp.* = &cur.base;
    return c.SQLITE_OK;
}

fn close(cur: ?*c.sqlite3_vtab_cursor) callconv(.c) c_int {
    std.heap.c_allocator.destroy(@as(*Cursor, @fieldParentPtr("base", cur.?)));
    return c.SQLITE_OK;
}

fn filter(cur: ?*c.sqlite3_vtab_cursor, n: c_int, s: [*c]const u8, argc: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) c_int {
    _ = .{ cur, n, s, argc, argv };
    return c.SQLITE_OK;
}

fn next(cur: ?*c.sqlite3_vtab_cursor) callconv(.c) c_int {
    _ = cur;
    return c.SQLITE_OK;
}

fn eof(cur: ?*c.sqlite3_vtab_cursor) callconv(.c) c_int {
    _ = cur;
    return 1;
}

fn column(cur: ?*c.sqlite3_vtab_cursor, ctx: ?*c.sqlite3_context, i: c_int) callconv(.c) c_int {
    _ = .{ cur, ctx, i };
    return c.SQLITE_OK;
}

fn rowid(cur: ?*c.sqlite3_vtab_cursor, r: [*c]c.sqlite3_int64) callconv(.c) c_int {
    _ = cur;
    r.* = 0;
    return c.SQLITE_OK;
}

fn update(v: ?*c.sqlite3_vtab, argc: c_int, argv: [*c]?*c.sqlite3_value, r: [*c]c.sqlite3_int64) callconv(.c) c_int {
    // Inserts only: argv[0] null, argv[1] the rowid, argv[2] k0.
    if (argc < 3 or c.sqlite3_value_type(argv[0]) != c.SQLITE_NULL) return c.SQLITE_CONSTRAINT;
    const acc = tableOf(v).acc;
    acc.add(c.sqlite3_value_int64(argv[2])) catch return c.SQLITE_NOMEM;
    r.* = 0;
    return c.SQLITE_OK;
}

fn begin(v: ?*c.sqlite3_vtab) callconv(.c) c_int {
    tableOf(v).acc.clear();
    return c.SQLITE_OK;
}

fn sync(v: ?*c.sqlite3_vtab) callconv(.c) c_int {
    tableOf(v).acc.flush() catch return c.SQLITE_ERROR;
    return c.SQLITE_OK;
}

fn end(v: ?*c.sqlite3_vtab) callconv(.c) c_int {
    tableOf(v).acc.clear();
    return c.SQLITE_OK;
}

fn savepoint(v: ?*c.sqlite3_vtab, i: c_int) callconv(.c) c_int {
    const acc = tableOf(v).acc;
    const level: usize = @intCast(i);
    // Levels opened before the table joined the transaction held no key.
    if (acc.marks.items.len <= level) acc.marks.appendNTimes(acc.allocator, 0, level + 1 - acc.marks.items.len) catch return c.SQLITE_NOMEM;
    acc.marks.shrinkRetainingCapacity(level + 1);
    acc.marks.items[level] = acc.keys.items.len;
    return c.SQLITE_OK;
}

fn release(v: ?*c.sqlite3_vtab, i: c_int) callconv(.c) c_int {
    const acc = tableOf(v).acc;
    const level: usize = @intCast(i);
    if (level < acc.marks.items.len) acc.marks.shrinkRetainingCapacity(level);
    return c.SQLITE_OK;
}

fn rollbackTo(v: ?*c.sqlite3_vtab, i: c_int) callconv(.c) c_int {
    const acc = tableOf(v).acc;
    const level: usize = @intCast(i);
    // A level the table never saw began before its first key.
    acc.truncate(if (level < acc.marks.items.len) acc.marks.items[level] else 0);
    if (level < acc.marks.items.len) acc.marks.shrinkRetainingCapacity(level + 1);
    return c.SQLITE_OK;
}

const module = c.sqlite3_module{
    .iVersion = 2,
    .xCreate = connect,
    .xConnect = connect,
    .xBestIndex = bestIndex,
    .xDisconnect = disconnect,
    .xDestroy = disconnect,
    .xOpen = open,
    .xClose = close,
    .xFilter = filter,
    .xNext = next,
    .xEof = eof,
    .xColumn = column,
    .xRowid = rowid,
    .xUpdate = update,
    .xBegin = begin,
    .xSync = sync,
    .xCommit = end,
    .xRollback = end,
    .xFindFunction = null,
    .xRename = null,
    .xSavepoint = savepoint,
    .xRelease = release,
    .xRollbackTo = rollbackTo,
    .xShadowName = null,
    .xIntegrity = null,
};

/// Replace table `id`'s log-maintenance triggers with the accumulator.
/// `tag` is the capture tag (the decimal id), `table` the rowid table.
pub fn install(db: *c.sqlite3, id: i64, table: []const u8) !*Acc {
    const acc = try register(db, id);
    try installSchema(db, id, table);
    return acc;
}

/// Register the module on a connection (every connection that writes).
pub fn register(db: *c.sqlite3, id: i64) !*Acc {
    const acc = try std.heap.c_allocator.create(Acc);
    acc.* = .{ .db = db, .id = id };
    if (c.sqlite3_create_module_v2(db, "zova_ct_acc", &module, acc, null) != c.SQLITE_OK) return error.Sqlite;
    return acc;
}

/// Once per database, after `register`.
pub fn installSchema(db: *c.sqlite3, id: i64, table: []const u8) !void {
    var buf: [4096]u8 = undefined;
    const drain = "insert into zova_exp_acc_{0d}(k0) select k0 from _zova_ct_drain('main', '{0d}') where true;";
    const sql = try std.fmt.bufPrintSentinel(&buf, "create virtual table main.zova_exp_acc_{0d} using zova_ct_acc;" ++
        " drop trigger _zova_ct_{0d}_li; drop trigger _zova_ct_{0d}_lu;" ++
        // Kept as no-ops: format-16 validation requires the names.
        " create trigger main._zova_ct_{0d}_li after insert on _zova_ct_log_{0d} begin select 0; end;" ++
        " create trigger main._zova_ct_{0d}_lu after update of rev on _zova_ct_log_{0d} begin select 0; end;" ++
        " drop trigger _zova_ct_{0d}_i; drop trigger _zova_ct_{0d}_u; drop trigger _zova_ct_{0d}_d; drop trigger _zova_ct_{0d}_pi; drop trigger _zova_ct_{0d}_pu;" ++
        " create trigger main._zova_ct_{0d}_i after insert on {1s} begin insert into zova_exp_acc_{0d}(k0) values (new.rowid); end;" ++
        " create trigger main._zova_ct_{0d}_u after update on {1s} begin insert into zova_exp_acc_{0d}(k0) values (new.rowid);" ++
        " insert into zova_exp_acc_{0d}(k0) select old.rowid where old.rowid is not new.rowid; end;" ++
        " create trigger main._zova_ct_{0d}_d after delete on {1s} begin " ++ drain ++ " end;" ++
        " create trigger main._zova_ct_{0d}_pi after insert on {1s} when _zova_ct_pending('main', '{0d}') begin " ++ drain ++ " end;" ++
        " create trigger main._zova_ct_{0d}_pu after update on {1s} when _zova_ct_pending('main', '{0d}') begin " ++ drain ++ " end;", .{ id, table }, 0);
    var err: [*c]u8 = null;
    if (c.sqlite3_exec(db, sql.ptr, null, null, &err) != c.SQLITE_OK) {
        std.debug.print("acc install: {s}\n", .{err});
        c.sqlite3_free(err);
        return error.Sqlite;
    }
}
