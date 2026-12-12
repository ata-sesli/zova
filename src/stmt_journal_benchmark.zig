//! Statement-journal spill study (2.0 decision 2). One process measures one
//! configuration: SQLite's statement-journal spill threshold (or
//! temp_store=MEMORY as the in-memory reference) and one workload, on fresh
//! plain-WAL Zova databases. Run without eatmydata, ideally on tmpfs, through
//! scripts/bench-stmt-journal.sh, which interleaves configurations and
//! takes medians.
//!
//!   zova_stmt_journal_benchmark <dir> spill=<bytes|memory> workload=<name>
//!
//! Workloads:
//! - untracked: rows of a table with a UNIQUE index, no triggers;
//! - tracked: the same table with AFTER triggers writing each key to a log
//!   table (the shape of change-capture triggers);
//! - wide: tracked, plus eight indexed columns derived from the rowid, so a
//!   REPLACE (a new rowid) moves eight index entries to other pages and its
//!   statement journal holds about 20 pages (80 KiB at 4 KiB pages): between
//!   the 64 KiB default and 128 KiB;
//! - failed: one UPDATE over a large table that fails on its last row, so its
//!   statement journal holds every page; checks the rollback;
//! For untracked, tracked and wide: autocommit one-row statements, explicit
//! two-statement transactions, and batched rows in one transaction, for
//! insert, update, delete and replace.
//!
//! Prints one line of key=value pairs. Temporary-file writes come from the
//! preload shim bench/stmt_journal_tmpio.c when it is loaded.
const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const c = sqlite.c;

const single = 2000;
const batch = 20000;
const failed_rows = 100_000;

fn now() std.Io.Timestamp {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io());
}

fn perOp(start: std.Io.Timestamp, count: usize) f64 {
    const ns = start.durationTo(now()).toNanoseconds();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(count)) / 1000;
}

fn run(stmt: *sqlite.Statement, a: i64, b: i64) !void {
    try stmt.bindInt64(1, a);
    try stmt.bindInt64(2, b);
    _ = try stmt.step();
    try stmt.reset();
}

const TmpIo = extern struct { opens: u64, bytes: u64 };

fn tmpIo() TmpIo {
    const sym = std.c.dlsym(null, "zova_bench_tmpio") orelse return .{ .opens = 0, .bytes = 0 };
    const ptr: *const volatile TmpIo = @ptrCast(@alignCast(sym));
    return ptr.*;
}

fn sqliteHighwater() i64 {
    var current: i64 = 0;
    var high: i64 = 0;
    _ = c.sqlite3_status64(c.SQLITE_STATUS_MEMORY_USED, &current, &high, 1);
    return high;
}

fn resetHighwater() void {
    _ = sqliteHighwater();
}

fn removeDb(path: [:0]const u8) void {
    for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ path, suffix }, 0) catch continue;
        _ = std.c.unlink(name.ptr);
    }
}

const Out = struct {
    buf: [4096]u8 = undefined,
    len: usize = 0,
    fn add(self: *Out, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(self.buf[self.len..], fmt, args) catch return;
        self.len += written.len;
    }
};

const wide_columns =
    \\alter table t add column g1 text as (printf('%08x', (id * 2654435761) % 4294967296));
    \\alter table t add column g2 text as (printf('%08x', (id * 40503) % 4294967296));
    \\alter table t add column g3 text as (printf('%08x', (id * 2246822519) % 4294967296));
    \\alter table t add column g4 text as (printf('%08x', (id * 3266489917) % 4294967296));
    \\alter table t add column g5 text as (printf('%08x', (id * 668265263) % 4294967296));
    \\alter table t add column g6 text as (printf('%08x', (id * 374761393) % 4294967296));
    \\alter table t add column g7 text as (printf('%08x', (id * 2870177450) % 4294967296));
    \\alter table t add column g8 text as (printf('%08x', (id * 1597334677) % 4294967296));
    \\create index t_g1 on t(g1); create index t_g2 on t(g2); create index t_g3 on t(g3);
    \\create index t_g4 on t(g4); create index t_g5 on t(g5); create index t_g6 on t(g6);
    \\create index t_g7 on t(g7); create index t_g8 on t(g8);
;

fn rowWorkload(path: [:0]const u8, memory: bool, tracked: bool, wide: bool, out: *Out) !void {
    var db = try zova.Database.createWithOptions(path, .{ .commit_protocol = .plain_wal });
    defer {
        db.deinit();
        removeDb(path);
    }
    const raw = &db.sqlite_db;
    if (memory) try raw.exec("pragma temp_store = memory");
    try raw.exec(
        \\create table t(id integer primary key, u integer unique, v integer);
        \\create table log(k integer);
    );
    if (tracked) try raw.exec(
        \\create trigger t_i after insert on t begin insert into log values (new.id); end;
        \\create trigger t_u after update on t begin insert into log values (new.id); end;
        \\create trigger t_d after delete on t begin insert into log values (old.id); end;
    );
    if (wide) try raw.exec(wide_columns);
    var insert = try raw.prepare("insert into t(id, u, v) values(?1, ?1, ?2)");
    defer insert.deinit();
    var update = try raw.prepare("update t set v = ?2 where id = ?1");
    defer update.deinit();
    var delete = try raw.prepare("delete from t where id = ?1 and ?2 = ?2");
    defer delete.deinit();
    var replace = try raw.prepare("replace into t(id, u, v) values(?1 + 1000000000, ?1, ?2)");
    defer replace.deinit();
    var other = try raw.prepare("update log set k = k where rowid = ?1 and ?2 = ?2");
    defer other.deinit();
    const ops = [_]*sqlite.Statement{ &insert, &update, &delete, &replace };
    const names = [_][]const u8{ "insert", "update", "delete", "replace" };

    const io_start = tmpIo();
    resetHighwater();
    var usage_start: std.c.rusage = undefined;
    _ = std.c.getrusage(std.c.rusage.SELF, &usage_start);

    for (ops, names) |stmt, name| {
        // Autocommit one-row statements.
        if (stmt != &insert) {
            try raw.exec("delete from t");
            for (0..single) |k| try run(&insert, @intCast(k), 0);
        }
        var start = now();
        for (0..single) |k| try run(stmt, @intCast(k), 1);
        out.add(" auto_{s}_us={d:.2}", .{ name, perOp(start, single) });

        // Explicit transactions of two statements: the operation and a
        // second write, so the operation runs inside a transaction.
        try raw.exec("delete from t");
        try raw.exec("delete from log");
        try raw.exec("insert into log values (0)");
        if (stmt != &insert) for (0..single) |k| try run(&insert, @intCast(k), 0);
        start = now();
        for (0..single) |k| {
            try raw.exec("begin");
            try run(stmt, @intCast(k), 1);
            try run(&other, 1, 0);
            try raw.exec("commit");
        }
        out.add(" txn_{s}_us={d:.2}", .{ name, perOp(start, single) });

        // Batched rows in one transaction.
        try raw.exec("delete from t");
        if (stmt != &insert) {
            try raw.exec("begin");
            for (0..batch) |k| try run(&insert, @intCast(k), 0);
            try raw.exec("commit");
        }
        try raw.exec("begin");
        start = now();
        for (0..batch) |k| try run(stmt, @intCast(k), 1);
        try raw.exec("commit");
        out.add(" batch_{s}_us_row={d:.3}", .{ name, perOp(start, batch) });
        try raw.exec("delete from t");
        try raw.exec("delete from log");
    }

    var usage_end: std.c.rusage = undefined;
    _ = std.c.getrusage(std.c.rusage.SELF, &usage_end);
    const io_end = tmpIo();
    out.add(" sqlite_peak_kb={d} tmp_opens={d} tmp_write_kb={d} minflt={d} stime_ms={d}", .{
        @divTrunc(sqliteHighwater(), 1024),
        io_end.opens - io_start.opens,
        (io_end.bytes - io_start.bytes) / 1024,
        usage_end.minflt - usage_start.minflt,
        stimeMs(usage_end) - stimeMs(usage_start),
    });
}

fn stimeMs(usage: std.c.rusage) i64 {
    return @as(i64, @intCast(usage.stime.sec)) * 1000 + @divTrunc(@as(i64, @intCast(usage.stime.usec)), 1000);
}

fn queryCount(raw: *sqlite.Database, sql: [:0]const u8) !i64 {
    var stmt = try raw.prepare(sql);
    defer stmt.deinit();
    if (try stmt.step() != .row) return error.NoRow;
    return stmt.columnInt64(0);
}

fn failedWorkload(path: [:0]const u8, memory: bool, out: *Out) !void {
    var db = try zova.Database.createWithOptions(path, .{ .commit_protocol = .plain_wal });
    defer {
        db.deinit();
        removeDb(path);
    }
    const raw = &db.sqlite_db;
    if (memory) try raw.exec("pragma temp_store = memory");
    try raw.exec(
        \\create table big(id integer primary key, u integer unique, pad blob check (pad is not null));
        \\with recursive n(i) as (select 1 union all select i + 1 from n where i < 100000)
        \\  insert into big select i, i, randomblob(200) from n;
        \\create table snap as select id, u, pad from big;
    );
    try raw.exec("begin");
    try raw.exec("insert into big values (0, 0, x'00')");

    const io_start = tmpIo();
    resetHighwater();
    const start = now();
    // Rewrites every row, then fails the CHECK on the last one: the
    // statement journal holds every page of `big` and rolls them back.
    const failed = raw.exec("update big set pad = case when id = 100000 then null else randomblob(200) end, u = u + 1000000 where id > 0");
    const elapsed_ms = perOp(start, 1) / 1000;
    const io_end = tmpIo();
    if (failed) |_| return error.UpdateDidNotFail else |_| {}
    // Only the CHECK on the last row should stop the statement. Above a
    // 128 KiB spill threshold under WAL, SQLite 3.53.4 stops it with
    // SQLITE_FULL instead (see notes/zova-2.0-stmt-journal-spill.md); record
    // which error it was and still check the rollback.
    const message = std.mem.span(c.sqlite3_errmsg(raw.handle));
    const expected_error = std.mem.indexOf(u8, message, "CHECK constraint failed") != null;
    if (!expected_error) std.debug.print("failed workload: unexpected error: {s}\n", .{message});

    // The transaction continues, then commits; the failed statement must
    // have left no trace and the earlier insert must survive.
    const diff_sql = "select count(*) from big b join snap s using (id) where b.u is not s.u or b.pad is not s.pad";
    const diff_in_txn = try queryCount(raw, diff_sql);
    try raw.exec("insert into big values (100001, 100001, x'01')");
    try raw.exec("commit");
    const diff_after = try queryCount(raw, diff_sql);
    const rows = try queryCount(raw, "select count(*) from big");
    const intact = diff_in_txn == 0 and diff_after == 0 and rows == failed_rows + 2;
    out.add(" failed_ms={d:.1} expected_error={d} sqlite_peak_kb={d} tmp_opens={d} tmp_write_kb={d} rollback_ok={d}", .{
        elapsed_ms,
        @intFromBool(expected_error),
        @divTrunc(sqliteHighwater(), 1024),
        io_end.opens - io_start.opens,
        (io_end.bytes - io_start.bytes) / 1024,
        @intFromBool(intact),
    });
    if (!intact) return error.RollbackIncorrect;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) {
        std.debug.print("usage: {s} <dir> spill=<bytes|memory> workload=<untracked|tracked|wide|failed>\n", .{args[0]});
        return error.InvalidArgument;
    }
    const spill_arg = args[2];
    const workload_arg = args[3];
    if (!std.mem.startsWith(u8, spill_arg, "spill=") or !std.mem.startsWith(u8, workload_arg, "workload=")) return error.InvalidArgument;
    const spill = spill_arg["spill=".len..];
    const workload = workload_arg["workload=".len..];
    const memory = std.mem.eql(u8, spill, "memory");
    if (!memory) {
        const bytes = try std.fmt.parseInt(c_int, spill, 10);
        // Must precede SQLite's initialization (the first open).
        if (c.sqlite3_config(c.SQLITE_CONFIG_STMTJRNL_SPILL, bytes) != c.SQLITE_OK) return error.ConfigFailed;
    }
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/spill-{s}-{s}-{d}.zova", .{ args[1], spill, workload, std.c.getpid() }, 0);

    var out: Out = .{};
    out.add("spill={s} workload={s}", .{ spill, workload });
    if (std.mem.eql(u8, workload, "untracked")) {
        try rowWorkload(path, memory, false, false, &out);
    } else if (std.mem.eql(u8, workload, "tracked")) {
        try rowWorkload(path, memory, true, false, &out);
    } else if (std.mem.eql(u8, workload, "wide")) {
        try rowWorkload(path, memory, true, true, &out);
    } else if (std.mem.eql(u8, workload, "failed")) {
        try failedWorkload(path, memory, &out);
    } else return error.InvalidArgument;
    var usage: std.c.rusage = undefined;
    _ = std.c.getrusage(std.c.rusage.SELF, &usage);
    out.add(" maxrss_kb={d}\n", .{usage.maxrss});
    _ = std.c.write(1, &out.buf, out.len);
}
