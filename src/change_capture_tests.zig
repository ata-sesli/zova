//! Change capture (#404): completeness against a snapshot oracle, blob-write
//! refusal, untracked tables, and the named mutations.
//!
//! The oracle copies every tracked table before a round, runs the round,
//! and computes the keys whose rows differ (EXCEPT in both directions). Each
//! must reach the table's sink. Over-reporting is allowed.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const test_support = @import("zova_test_support.zig");
const capture_mod = @import("change_capture.zig");

const c = sqlite.c;
const testing = std.testing;
const Capture = capture_mod.Capture;

pub const Tracked = struct {
    name: []const u8,
    /// Key columns of the oracle's copy, matched against sink k0, k1.
    keys: []const []const u8,
    /// Select list for the copy: the rowid is a column of its own.
    rows: []const u8 = "*",
};

pub const tracked = [_]Tracked{
    .{ .name = "a", .keys = &.{"id"} },
    .{ .name = "w", .keys = &.{ "k1", "k2" } },
    .{ .name = "p", .keys = &.{"id"} },
    .{ .name = "ch", .keys = &.{"id"} },
    .{ .name = "n", .keys = &.{"id"} },
    .{ .name = "r", .keys = &.{"rid"}, .rows = "rowid as rid, *" },
    .{ .name = "tk", .keys = &.{"t"} },
};

pub const schema_sql =
    \\pragma foreign_keys = on;
    \\create table a(id integer primary key, u1 text unique, u2 integer unique, x integer, s text, v integer);
    \\create unique index a_pu on a(x) where v > 50;
    \\create unique index a_eu on a(lower(s));
    \\create table w(k1 text, k2 integer, u integer unique, v integer, primary key(k1, k2)) without rowid;
    \\create table p(id integer primary key, v integer);
    \\create table ch(id integer primary key, pid integer references p(id) on delete cascade on update cascade, v integer);
    \\create table n(id integer primary key, pid integer references p(id) on delete set null on update set null, v integer);
    \\create table r(s text unique, v integer);
    \\create table tk(t text primary key, u integer unique, v integer);
    \\create table untracked(id integer primary key, u text unique, v integer);
    \\create table bl(id integer primary key, b blob);
    \\-- user triggers: on another tracked table, on their own table, and a
    \\-- REPLACE inside a trigger
    \\create trigger user_p_touch after update of v on p begin update ch set v = v + 1 where pid = new.id; end;
    \\create trigger user_a_self after insert on a when new.v = 7 begin update a set v = 8 where id = new.id; end;
    \\create trigger user_w_replace after insert on w when new.v = 5 begin
    \\  replace into a(id, u1, u2, x, s, v) values(new.u, 'u1', 2, 0, 'q' || new.u, 0);
    \\end;
    \\create trigger user_tk_before before delete on tk begin delete from n where id = old.v; end;
    \\-- user AFTER triggers that stop the statement without undoing the row
    \\create trigger user_tk_ignore after insert on tk when new.v = 99 begin select raise(ignore); end;
    \\create trigger user_r_fail after update on r when new.v = 98 begin select raise(fail, 'stop'); end;
;

/// Where an oracle database lives: in memory with the capture's own
/// hooks, or in a one-member CWAL Zova database, chained onto CWAL's.
const Backing = enum { memory, cwal };

const Db = struct {
    db: *sqlite.Database,
    capture: *Capture,
    backing: Backing,
    memory: sqlite.Database = undefined,
    zova_db: zova.Database = undefined,
    tmp: std.testing.TmpDir = undefined,

    fn init(self: *Db, allocator: std.mem.Allocator) !void {
        return self.initOn(allocator, .memory);
    }

    /// In place: the capture keeps a pointer to the connection.
    fn initOn(self: *Db, allocator: std.mem.Allocator, backing: Backing) !void {
        self.* = .{ .db = undefined, .capture = undefined, .backing = backing };
        switch (backing) {
            .memory => {
                self.memory = try sqlite.Database.open(":memory:");
                self.db = &self.memory;
            },
            .cwal => {
                self.tmp = std.testing.tmpDir(.{});
                errdefer self.tmp.cleanup();
                var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const path = try test_support.testingDbPath(&path_buffer, self.tmp.sub_path[0..], "oracle.zova");
                self.zova_db = try zova.Database.createWithOptions(path, .{ .commit_protocol = .cwal });
                errdefer self.zova_db.deinit();
                try testing.expectEqual(zova.Database.CommitProtocol.cwal, self.zova_db.commitProtocol());
                self.db = &self.zova_db.sqlite_db;
            },
        }
        errdefer self.close();
        try self.db.exec(schema_sql);
        self.capture = switch (backing) {
            .memory => try Capture.attach(allocator, self.db, .own),
            .cwal => try Capture.attachDatabase(allocator, &self.zova_db),
        };
        try testing.expectEqual(std.meta.Tag(Capture.Hooks).cwal == std.meta.activeTag(self.capture.hooks), backing == .cwal);
    }

    fn close(self: *Db) void {
        switch (self.backing) {
            .memory => self.memory.deinit(),
            .cwal => {
                self.zova_db.deinit();
                self.tmp.cleanup();
            },
        }
    }

    /// Track every oracle table, with a plain sink per table.
    fn track(self: *Db) !void {
        const tables = [_][]const u8{ "a", "w", "p", "ch", "n", "r", "tk", "bl" };
        for (tables) |name| {
            const key_columns: []const u8 = if (std.mem.eql(u8, name, "w")) "k0, k1" else "k0";
            var buf: [256]u8 = undefined;
            const create = try std.fmt.bufPrintSentinel(&buf, "create table sink_{s}({s})", .{ name, key_columns }, 0);
            try self.db.exec(create);
            var ins_buf: [128]u8 = undefined;
            const insert = try std.fmt.bufPrint(&ins_buf, "insert into sink_{s}({s})", .{ name, key_columns });
            try capture_mod.installTriggers(testing.allocator, self.db, "main", name, .{ .insert = insert });
            try self.capture.track("main", name);
        }
    }

    fn deinit(self: *Db) void {
        self.capture.deinit();
        self.close();
    }

    fn count(self: *Db, comptime fmt: []const u8, args: anytype) !i64 {
        var buf: [2048]u8 = undefined;
        var stmt = try self.db.prepare(try std.fmt.bufPrintSentinel(&buf, fmt, args, 0));
        defer stmt.deinit();
        _ = try stmt.step();
        return stmt.columnInt64(0);
    }

    fn execf(self: *Db, comptime fmt: []const u8, args: anytype) !void {
        var buf: [2048]u8 = undefined;
        try self.db.exec(try std.fmt.bufPrintSentinel(&buf, fmt, args, 0));
    }

    /// Copy every tracked table and empty the sinks.
    fn snapshot(self: *Db) !void {
        for (tracked) |t| {
            try self.execf("drop table if exists temp.snap_{s}", .{t.name});
            try self.execf("create table temp.snap_{s} as select {s} from main.{s}", .{ t.name, t.rows, t.name });
            try self.execf("delete from sink_{s}", .{t.name});
        }
    }

    /// Keys changed since the snapshot that no sink row reports.
    fn missing(self: *Db, changed: *i64) !i64 {
        var miss: i64 = 0;
        for (tracked) |t| {
            var match_buf: [128]u8 = undefined;
            const match = if (t.keys.len == 2)
                try std.fmt.bufPrint(&match_buf, "s.k0 is k.{s} and s.k1 is k.{s}", .{ t.keys[0], t.keys[1] })
            else
                try std.fmt.bufPrint(&match_buf, "s.k0 is k.{s}", .{t.keys[0]});
            var cols_buf: [64]u8 = undefined;
            const cols = if (t.keys.len == 2)
                try std.fmt.bufPrint(&cols_buf, "{s}, {s}", .{ t.keys[0], t.keys[1] })
            else
                t.keys[0];
            const n = t.name;
            changed.* += try self.count(
                "with d as (select * from (select {s} from main.{s} except select * from temp.snap_{s})" ++
                    " union all select * from (select * from temp.snap_{s} except select {s} from main.{s}))" ++
                    " select count(*) from (select distinct {s} from d)",
                .{ t.rows, n, n, n, t.rows, n, cols },
            );
            miss += try self.count(
                "with d as (select * from (select {s} from main.{s} except select * from temp.snap_{s})" ++
                    " union all select * from (select * from temp.snap_{s} except select {s} from main.{s}))," ++
                    " k as (select distinct {s} from d)" ++
                    " select count(*) from k where not exists(select 1 from sink_{s} s where {s})",
                .{ t.rows, n, n, n, t.rows, n, cols, n, match },
            );
        }
        return miss;
    }
};

pub const base_rows =
    \\insert into a values(1,'u1',1,1,'s1',60),(2,'u2',2,2,'s2',60),(3,'u3',3,3,'s3',60),(4,'u4',4,4,'s4',10);
    \\insert into w values('k',1,1,0),('k',2,2,0);
    \\insert into p values(1,0),(2,0);
    \\insert into ch values(1,1,0),(2,1,0),(3,2,0);
    \\insert into n values(1,1,0),(2,2,0);
    \\insert into r(rowid,s,v) values(1,'r1',0),(2,'r2',0);
    \\insert into tk values('t1',1,1),('t2',2,2);
;

/// One statement script against the base rows: the keys it changes must
/// all reach the sinks. Returns the number of missing keys.
fn caseMissing(backing: Backing, mutation: capture_mod.Mutation, case: Case) !i64 {
    var db: Db = undefined;
    try db.initOn(testing.allocator, backing);
    defer db.deinit();
    try db.track();
    try db.db.exec(base_rows);
    try db.snapshot();
    db.capture.mutation = mutation;
    db.db.exec(case.script) catch {};
    var changed: i64 = 0;
    const miss = try db.missing(&changed);
    if ((changed > 0) == case.unchanged) {
        std.debug.print("case '{s}': {d} keys changed\n", .{ case.label, changed });
        return error.TestUnexpectedResult;
    }
    return miss;
}

const Case = struct {
    label: []const u8,
    script: [:0]const u8,
    /// The script fails and changes nothing.
    unchanged: bool = false,
};

const cases = [_]Case{
    .{ .label = "PK change (IPK)", .script = "update a set id = 10 where id = 1" },
    .{ .label = "composite PK change (WITHOUT ROWID)", .script = "update w set k2 = 7 where k2 = 1" },
    .{ .label = "rowid change (no declared key)", .script = "update r set rowid = 9 where rowid = 1" },
    .{ .label = "text PK change (rowid table)", .script = "update tk set t = 't9' where t = 't1'" },
    .{ .label = "REPLACE deleting 3 rows (pk, u1, u2)", .script = "replace into a values(1,'u2',3,7,'s7',0)" },
    .{ .label = "REPLACE via partial unique index", .script = "replace into a values(8,'u8',8,2,'s8',99)" },
    .{ .label = "REPLACE via expression unique index", .script = "replace into a values(8,'u8',8,8,'S3',0)" },
    .{ .label = "UPDATE OR REPLACE deleting another row", .script = "update or replace a set u1 = 'u2' where id = 1" },
    .{ .label = "REPLACE on a WITHOUT ROWID unique", .script = "replace into w values('z',1,2,5)" },
    .{ .label = "REPLACE on a rowid-table unique", .script = "replace into r(s, v) values('r1', 5)" },
    .{ .label = "REPLACE on a text-PK unique", .script = "replace into tk values('t3', 1, 3)" },
    .{ .label = "UPSERT do update", .script = "insert into a values(1,'u9',9,9,'s9',0) on conflict(id) do update set u1 = excluded.u1, v = 3" },
    .{ .label = "UPSERT do nothing, then REPLACE", .script = "insert into a values(1,'x',0,0,'x',0) on conflict do nothing; replace into a values(5,'u1',5,5,'s5',0)" },
    .{ .label = "REPLACE parent, FK cascade", .script = "replace into p values(1, 9)" },
    .{ .label = "REPLACE, then the statement fails (FK)", .script = "replace into ch values(1, 99, 0)", .unchanged = true },
    .{ .label = "FK on delete cascade and set null", .script = "delete from p where id = 1" },
    .{ .label = "FK on update cascade and set null", .script = "update p set id = 7 where id = 2" },
    .{ .label = "user trigger updates another table", .script = "update p set v = 5 where id = 1" },
    .{ .label = "user trigger updates its own table", .script = "insert into a values(20,'u20',20,20,'s20',7)" },
    .{ .label = "user trigger REPLACEs into another table", .script = "insert into w values('m', 1, 3, 5)" },
    .{ .label = "user BEFORE DELETE trigger deletes elsewhere", .script = "delete from tk where t = 't1'" },
    .{ .label = "DELETE all", .script = "delete from ch" },
    .{ .label = "user AFTER trigger RAISE(IGNORE)", .script = "insert into tk values('t5', 5, 99), ('t6', 6, 1)" },
    .{ .label = "REPLACE, then user RAISE(IGNORE)", .script = "replace into tk values('t7', 1, 99)" },
    .{ .label = "user AFTER trigger RAISE(FAIL), then commit", .script = "begin; update r set v = 98 where rowid = 1; commit" },
    .{ .label = "UPDATE OR REPLACE, then user RAISE(FAIL)", .script = "begin; update or replace r set s = 'r2', v = 98 where rowid = 1; commit" },
    .{ .label = "REPLACE in a rolled-back savepoint, then commit", .script = "begin; savepoint s; replace into a values(1,'u2',3,7,'s7',0); rollback to s; release s; insert into a values(30,'u30',30,30,'s30',0); commit" },
    .{ .label = "REPLACE in a released savepoint", .script = "begin; savepoint s; replace into a values(1,'u2',3,7,'s7',0); release s; commit" },
    .{ .label = "failed statement, then commit", .script = "begin; insert into a values(40,'u40',40,40,'s40',0); insert or fail into a values(41,'u40',41,41,'s41',0); replace into r(s, v) values('r2', 9); commit" },
};

fn targetedCases(backing: Backing) !void {
    var failures: usize = 0;
    for (cases) |case| {
        const miss = try caseMissing(backing, .none, case);
        if (miss != 0) {
            std.debug.print("{s}: case '{s}': {d} keys missing\n", .{ @tagName(backing), case.label, miss });
            failures += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

test "every targeted case reaches the sinks" {
    try targetedCases(.memory);
}

test "under CWAL, every targeted case reaches the sinks" {
    if (!cwal_set.available) return error.SkipZigTest;
    try targetedCases(.cwal);
}

// ------------------------------------------------------------ randomized

const Rng = std.Random.DefaultPrng;

fn conflict(r: std.Random) []const u8 {
    const all = [_][]const u8{ "", "or replace ", "or ignore ", "or abort ", "or fail ", "or rollback " };
    return all[r.uintLessThan(usize, all.len)];
}

pub fn randomOp(r: std.Random, buf: []u8) ![:0]const u8 {
    const k = r.uintLessThan(u32, 40);
    const cf = conflict(r);
    const u = struct {
        fn n(rr: std.Random, max: u32) u32 {
            return rr.uintLessThan(u32, max);
        }
    }.n;
    return switch (r.uintLessThan(u32, 26)) {
        0 => std.fmt.bufPrintSentinel(buf, "insert {s}into a(id,u1,u2,x,s,v) values({d},'u{d}',{d},{d},'S{d}',{d})", .{ cf, k, u(r, 40), u(r, 40), u(r, 20), u(r, 30), u(r, 100) }, 0),
        1 => std.fmt.bufPrintSentinel(buf, "insert into a(id,u1,u2,x,s,v) values({d},'u{d}',{d},{d},'s{d}',{d}) on conflict(id) do update set v=excluded.v, u1=excluded.u1", .{ k, u(r, 40), u(r, 40), u(r, 20), u(r, 30), u(r, 100) }, 0),
        2 => std.fmt.bufPrintSentinel(buf, "insert into a(id,u1,u2,x,s,v) values({d},'u{d}',{d},{d},'s{d}',{d}) on conflict do nothing", .{ k, u(r, 40), u(r, 40), u(r, 20), u(r, 30), u(r, 100) }, 0),
        3 => std.fmt.bufPrintSentinel(buf, "update {s}a set id={d} where id={d}", .{ cf, u(r, 40), k }, 0),
        4 => std.fmt.bufPrintSentinel(buf, "update {s}a set u1='u{d}', x={d}, v={d} where id={d}", .{ cf, u(r, 40), u(r, 20), u(r, 100), k }, 0),
        5 => std.fmt.bufPrintSentinel(buf, "update {s}a set s='S{d}' where id % 7 = {d}", .{ cf, u(r, 30), u(r, 7) }, 0),
        6 => std.fmt.bufPrintSentinel(buf, "delete from a where id={d} or u2={d}", .{ k, u(r, 40) }, 0),
        7 => std.fmt.bufPrintSentinel(buf, "insert {s}into w(k1,k2,u,v) values('k{d}',{d},{d},{d})", .{ cf, u(r, 8), u(r, 6), u(r, 40), u(r, 10) }, 0),
        8 => std.fmt.bufPrintSentinel(buf, "update {s}w set k2={d} where k1='k{d}'", .{ cf, u(r, 6), u(r, 8) }, 0),
        9 => std.fmt.bufPrintSentinel(buf, "update {s}w set k1='k{d}', u={d} where k2={d}", .{ cf, u(r, 8), u(r, 40), u(r, 6) }, 0),
        10 => std.fmt.bufPrintSentinel(buf, "delete from w where k1='k{d}' and k2={d}", .{ u(r, 8), u(r, 6) }, 0),
        11 => std.fmt.bufPrintSentinel(buf, "insert {s}into p(id,v) values({d},{d})", .{ cf, u(r, 15), u(r, 100) }, 0),
        12 => std.fmt.bufPrintSentinel(buf, "update {s}p set id={d} where id={d}", .{ cf, u(r, 15), u(r, 15) }, 0),
        13 => std.fmt.bufPrintSentinel(buf, "delete from p where id={d}", .{u(r, 15)}, 0),
        14 => std.fmt.bufPrintSentinel(buf, "insert {s}into ch(id,pid,v) values({d},{d},{d})", .{ cf, k, u(r, 15), u(r, 100) }, 0),
        15 => std.fmt.bufPrintSentinel(buf, "insert {s}into n(id,pid,v) values({d},{d},{d})", .{ cf, k, u(r, 15), u(r, 100) }, 0),
        16 => std.fmt.bufPrintSentinel(buf, "insert {s}into r(rowid,s,v) values({d},'r{d}',{d})", .{ cf, u(r, 30), u(r, 30), u(r, 100) }, 0),
        17 => std.fmt.bufPrintSentinel(buf, "update {s}r set rowid={d} where rowid={d}", .{ cf, u(r, 30), u(r, 30) }, 0),
        18 => std.fmt.bufPrintSentinel(buf, "update {s}r set s='r{d}' where rowid={d}", .{ cf, u(r, 30), u(r, 30) }, 0),
        19 => std.fmt.bufPrintSentinel(buf, "insert into r(s,v) values('r{d}',{d}) on conflict(s) do update set v=v+1", .{ u(r, 30), u(r, 100) }, 0),
        20 => std.fmt.bufPrintSentinel(buf, "delete from r where v > {d}", .{90 + u(r, 10)}, 0),
        21 => std.fmt.bufPrintSentinel(buf, "insert {s}into tk(t,u,v) values('t{d}',{d},{d})", .{ cf, u(r, 20), u(r, 20), u(r, 40) }, 0),
        22 => std.fmt.bufPrintSentinel(buf, "update {s}tk set t='t{d}' where u={d}", .{ cf, u(r, 20), u(r, 20) }, 0),
        23 => std.fmt.bufPrintSentinel(buf, "delete from tk where u={d}", .{u(r, 20)}, 0),
        24 => std.fmt.bufPrintSentinel(buf, "update p set v={d} where id={d}", .{ u(r, 100), u(r, 15) }, 0),
        else => std.fmt.bufPrintSentinel(buf, "replace into a(id,u1,u2,x,s,v) values({d},'u{d}',{d},{d},'S{d}',{d})", .{ k, u(r, 40), u(r, 40), u(r, 20), u(r, 30), 51 + u(r, 49) }, 0),
    };
}

const OracleResult = struct { statements: u64 = 0, failed: u64 = 0, changed: i64 = 0, missing: i64 = 0 };

fn oracle(backing: Backing, mutation: capture_mod.Mutation, seed: u64, rounds: usize) !OracleResult {
    var db: Db = undefined;
    try db.initOn(testing.allocator, backing);
    defer db.deinit();
    try db.track();
    db.capture.mutation = mutation;
    var prng = Rng.init(seed);
    const r = prng.random();
    var result: OracleResult = .{};
    var buf: [512]u8 = undefined;
    for (0..rounds) |_| {
        try db.snapshot();
        for (0..1 + r.uintLessThan(usize, 4)) |_| {
            var explicit = r.uintLessThan(u32, 4) != 0;
            var savepoints: u32 = 0;
            if (explicit) try db.db.exec("begin");
            for (0..1 + r.uintLessThan(usize, 12)) |_| {
                if (explicit and r.uintLessThan(u32, 6) == 0) {
                    try db.execf("savepoint sp{d}", .{savepoints});
                    savepoints += 1;
                }
                const op = try randomOp(r, &buf);
                result.statements += 1;
                db.db.exec(op) catch {
                    result.failed += 1;
                };
                // OR ROLLBACK ends the transaction.
                if (explicit and c.sqlite3_get_autocommit(db.db.handle) != 0) {
                    explicit = false;
                    savepoints = 0;
                }
                if (explicit and savepoints != 0 and r.uintLessThan(u32, 4) == 0) {
                    const which = r.uintLessThan(u32, savepoints);
                    if (r.boolean()) {
                        try db.execf("rollback to sp{d}", .{which});
                        savepoints = which + 1;
                    } else {
                        try db.execf("release sp{d}", .{which});
                        savepoints = which;
                    }
                }
            }
            if (explicit) try db.db.exec(if (r.uintLessThan(u32, 5) == 0) "rollback" else "commit");
        }
        result.missing += try db.missing(&result.changed);
    }
    return result;
}

fn randomOracle(backing: Backing, seeds: []const u64) !void {
    for (seeds) |seed| {
        const result = try oracle(backing, .none, seed, 300);
        if (result.missing != 0) std.debug.print("{s} seed {d}: {any}\n", .{ @tagName(backing), seed, result });
        try testing.expectEqual(@as(i64, 0), result.missing);
        // The run exercised changes and failing statements.
        try testing.expect(result.changed > 1000);
        try testing.expect(result.failed > 100);
    }
}

test "randomized oracle: no changed key is missing" {
    try randomOracle(.memory, &.{ 1, 2, 3 });
}

test "under CWAL, randomized oracle: no changed key is missing" {
    if (!cwal_set.available) return error.SkipZigTest;
    try randomOracle(.cwal, &.{ 4, 5 });
}

// ------------------------------------------------------- blob writes

fn blobWrite(db: *Db, table: [:0]const u8, rowid: i64) c_int {
    var blob: ?*c.sqlite3_blob = null;
    var rc = c.sqlite3_blob_open(db.db.handle, "main", table.ptr, "b", rowid, 1, &blob);
    if (rc != c.SQLITE_OK) return rc;
    rc = c.sqlite3_blob_write(blob, "XY", 2, 0);
    const close_rc = c.sqlite3_blob_close(blob);
    return if (rc != c.SQLITE_OK) rc else close_rc;
}

fn blobValue(db: *Db) !i64 {
    return db.count("select b = x'5859' from bl where id = 1", .{});
}

fn blobVeto(backing: Backing) !void {
    var db: Db = undefined;
    try db.initOn(testing.allocator, backing);
    defer db.deinit();
    try db.track();
    try db.db.exec("insert into bl values(1, x'0000'); create table blu(id integer primary key, b blob); insert into blu values(1, x'0000')");

    // Explicit transaction: the blob write succeeds, the commit is refused
    // and the transaction rolled back.
    try db.db.exec("begin");
    try testing.expectEqual(@as(c_int, c.SQLITE_OK), blobWrite(&db, "bl", 1));
    try testing.expectError(error.Constraint, db.db.exec("commit"));
    try testing.expect(c.sqlite3_get_autocommit(db.db.handle) != 0);
    try testing.expectEqual(@as(i64, 0), try blobValue(&db));

    // A rolled-back savepoint does not clear the refusal.
    try db.db.exec("begin; savepoint s");
    try testing.expectEqual(@as(c_int, c.SQLITE_OK), blobWrite(&db, "bl", 1));
    try db.db.exec("rollback to s; release s");
    try testing.expectError(error.Constraint, db.db.exec("commit"));

    // Autocommit: closing the blob commits, and that commit is refused.
    try testing.expect(blobWrite(&db, "bl", 1) != c.SQLITE_OK);
    try testing.expectEqual(@as(i64, 0), try blobValue(&db));
    try testing.expectEqual(@as(u64, 3), db.capture.stats.vetoed);

    // Untracked tables are not affected.
    try testing.expectEqual(@as(c_int, c.SQLITE_OK), blobWrite(&db, "blu", 1));
    try testing.expectEqual(@as(i64, 1), try db.count("select b = x'5859' from blu where id = 1", .{}));
    // Ordinary writes to the tracked table go on.
    try db.db.exec("update bl set b = x'5859' where id = 1");
    try testing.expectEqual(@as(i64, 1), try blobValue(&db));
}

test "an incremental blob write on a tracked table refuses the commit" {
    try blobVeto(.memory);
}

test "under CWAL, an incremental blob write on a tracked table refuses the commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    try blobVeto(.cwal);
}

test "blob-veto mutation: the blob write commits and no sink reports it" {
    var db: Db = undefined;
    try db.init(testing.allocator);
    defer db.deinit();
    try db.track();
    try db.db.exec("insert into bl values(1, x'0000'); delete from sink_bl");
    db.capture.mutation = .blob_veto;
    try testing.expectEqual(@as(c_int, c.SQLITE_OK), blobWrite(&db, "bl", 1));
    try testing.expectEqual(@as(i64, 1), try blobValue(&db));
    try testing.expectEqual(@as(i64, 0), try db.count("select count(*) from sink_bl", .{}));
}

// ------------------------------------------------------ other guards

test "untracked tables produce no sink rows and buffer nothing" {
    var db: Db = undefined;
    try db.init(testing.allocator);
    defer db.deinit();
    try db.track();
    try db.db.exec(
        \\insert into untracked values(1,'a',0),(2,'b',0),(3,'c',0);
        \\replace into untracked values(4,'a',1);
        \\update or replace untracked set u = 'b' where id = 3;
        \\insert into untracked values(2,'z',0) on conflict(id) do update set v = 9;
        \\delete from untracked where id = 2;
        \\begin; replace into untracked values(9,'c',0); savepoint s; delete from untracked; rollback to s; commit;
    );
    for (tracked) |t| try testing.expectEqual(@as(i64, 0), try db.count("select count(*) from sink_{s}", .{t.name}));
    for (db.capture.tables.items) |t| try testing.expect(!t.pending());
    try testing.expectEqual(@as(u64, 0), db.capture.stats.discarded);
}

test "a capture on an attached schema" {
    var db: Db = undefined;
    try db.init(testing.allocator);
    defer db.deinit();
    try db.db.exec(
        \\attach ':memory:' as aux;
        \\create table aux.t(id integer primary key, u text unique);
        \\create table aux.sink_t(k0);
        \\insert into aux.t values(1, 'a'), (2, 'b');
    );
    try capture_mod.installTriggers(testing.allocator, db.db, "aux", "t", .{ .insert = "insert into sink_t(k0)" });
    // Names are case-insensitive: the hook reports `aux` and `t`.
    try db.capture.track("AUX", "T");
    try db.db.exec("replace into aux.t values(3, 'a')");
    try testing.expectEqual(@as(i64, 2), try db.count("select count(distinct k0) from aux.sink_t where k0 in (1, 3)", .{}));
    // The same name in main is another table, and untracked.
    try db.db.exec("create table t(id integer primary key, u text unique); replace into t values(1, 'x'), (2, 'x')");
    try testing.expectEqual(@as(i64, 2), try db.count("select count(*) from aux.sink_t", .{}));
}

test "a connection that does not track the table refuses its writes" {
    var db: Db = undefined;
    try db.init(testing.allocator);
    defer db.deinit();
    try db.track();
    try db.db.exec(base_rows);
    db.capture.untrack("main", "a");
    try testing.expectError(error.SqliteError, db.db.exec("delete from a where id = 1"));
    try testing.expectError(error.SqliteError, db.db.exec("replace into a values(1,'u2',3,7,'s7',0)"));
    try testing.expectEqual(@as(i64, 4), try db.count("select count(*) from a", .{}));
}

test "a detached connection refuses writes to tracked tables" {
    var db = try sqlite.Database.open(":memory:");
    defer db.deinit();
    try db.exec("create table a(id integer primary key, u text unique); create table sink(k0); insert into a values(1, 'x')");
    try capture_mod.installTriggers(testing.allocator, &db, "main", "a", .{ .insert = "insert into sink(k0)" });
    const capture = try Capture.attach(testing.allocator, &db, .own);
    try capture.track("main", "a");
    try db.exec("delete from a");
    try db.exec("insert into a values(2, 'y')");
    capture.deinit();
    try testing.expectError(error.SqliteError, db.exec("insert into a values(3, 'z')"));
    try testing.expectError(error.SqliteError, db.exec("update a set id = 4"));
    try testing.expectError(error.SqliteError, db.exec("delete from a"));
    try testing.expectError(error.SqliteError, db.exec("replace into a values(3, 'y')"));
    try testing.expectEqual(@as(i64, 1), blk: {
        var stmt = try db.prepare("select count(*) from a");
        defer stmt.deinit();
        _ = try stmt.step();
        break :blk stmt.columnInt64(0);
    });
}

test "a key the hook cannot buffer refuses the commit" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var db: Db = undefined;
    try db.init(failing.allocator());
    defer db.deinit();
    try db.track();
    try db.db.exec(base_rows);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = 0;
    try testing.expectError(error.Constraint, db.db.exec("delete from a where id = 1"));
    try testing.expectEqual(@as(i64, 1), try db.count("select count(*) from a where id = 1", .{}));
    try testing.expectEqual(@as(u64, 1), db.capture.stats.vetoed);
}

test "lost-veto mutation: the delete commits and no sink reports it" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var db: Db = undefined;
    try db.init(failing.allocator());
    defer db.deinit();
    try db.track();
    try db.db.exec(base_rows);
    try db.db.exec("delete from sink_a");
    db.capture.mutation = .lost_veto;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = 0;
    try db.db.exec("delete from a where id = 1");
    try testing.expectEqual(@as(i64, 0), try db.count("select count(*) from a where id = 1", .{}));
    try testing.expectEqual(@as(i64, 0), try db.count("select count(*) from sink_a", .{}));
}

test "pre2-guard mutation: REPLACE deletions are missed" {
    var missed: usize = 0;
    for (cases) |case| {
        if (try caseMissing(.memory, .pre2_guard, case) != 0) missed += 1;
    }
    try testing.expect(missed >= 5);
    try testing.expect((try oracle(.memory, .pre2_guard, 1, 100)).missing > 0);
}

test "pre-delete mutation: deletions are missed" {
    try testing.expect(try caseMissing(.memory, .pre_delete, .{ .label = "DELETE all", .script = "delete from ch" }) != 0);
    try testing.expect((try oracle(.memory, .pre_delete, 1, 100)).missing > 0);
}

test "keys left by a failed statement are cleared at commit" {
    var db: Db = undefined;
    try db.init(testing.allocator);
    defer db.deinit();
    try db.track();
    try db.db.exec(base_rows);
    // Created after the capture triggers, so it fires before them: the
    // REPLACE has buffered ch 1 when the statement fails.
    try db.db.exec("create trigger user_raise after insert on ch when new.v = 77 begin select raise(abort, 'no'); end");
    try db.db.exec("begin");
    try testing.expectError(error.Constraint, db.db.exec("replace into ch values(1, 1, 77)"));
    try db.db.exec("commit");
    for (db.capture.tables.items) |t| try testing.expect(!t.pending());
    try testing.expectEqual(@as(i64, 3), try db.count("select count(*) from ch", .{}));
    try testing.expectEqual(@as(u64, 1), db.capture.stats.discarded);
}

test "trigger SQL quotes table, column and schema names" {
    var db = try sqlite.Database.open(":memory:");
    defer db.deinit();
    try db.exec(
        \\attach ':memory:' as "we""ird";
        \\create table "we""ird"."t ""x"""("k 1" text, "k'2" integer, v, primary key("k 1", "k'2")) without rowid;
        \\create table "we""ird".sink(k0, k1);
    );
    try capture_mod.installTriggers(testing.allocator, &db, "we\"ird", "t \"x\"", .{ .insert = "insert into sink(k0, k1)" });
    const capture = try Capture.attach(testing.allocator, &db, .own);
    defer capture.deinit();
    try capture.track("we\"ird", "t \"x\"");
    try db.exec(
        \\insert into "we""ird"."t ""x"""("k 1", "k'2", v) values('a', 1, 0), ('b', 2, 0);
        \\update "we""ird"."t ""x""" set "k'2" = 3 where "k 1" = 'a';
        \\delete from "we""ird"."t ""x""" where "k 1" = 'b';
    );
    var stmt = try db.prepare("select group_concat(k0 || k1, ',') from (select k0, k1 from \"we\"\"ird\".sink order by rowid)");
    defer stmt.deinit();
    _ = try stmt.step();
    try testing.expectEqualStrings("a1,b2,a3,a1,b2", stmt.columnText(0));
    try capture_mod.dropTriggers(testing.allocator, &db, "we\"ird", "t \"x\"");
    var count = try db.prepare("select count(*) from \"we\"\"ird\".sqlite_schema where type = 'trigger'");
    defer count.deinit();
    _ = try count.step();
    try testing.expectEqual(@as(i64, 0), count.columnInt64(0));
}

test "a table with more key columns than the drain carries is refused" {
    var db = try sqlite.Database.open(":memory:");
    defer db.deinit();
    try db.exec("create table wide(a, b, c, d, e, f, g, h, i, primary key(a, b, c, d, e, f, g, h, i)) without rowid");
    try testing.expectError(error.Unsupported, capture_mod.installTriggers(testing.allocator, &db, "main", "wide", .{ .insert = "insert into s(k0)" }));
}

test "two plain-WAL Zova connections share the capture triggers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try test_support.testingDbPath(&path_buffer, tmp.sub_path[0..], "capture.zova");

    // Plain WAL: under CWAL the commit hooks belong to the commit protocol,
    // and a capture attaches with `.external`.
    var first = try zova.Database.createWithOptions(db_path, .{ .commit_protocol = .plain_wal });
    defer first.deinit();
    try testing.expectEqual(zova.Database.CommitProtocol.plain_wal, first.commitProtocol());
    try first.sqlite_db.exec("create table t(id integer primary key, u text unique, v); create table sink(k0)");
    try capture_mod.installTriggers(testing.allocator, &first.sqlite_db, "main", "t", .{ .insert = "insert into sink(k0)" });
    // At most one capture per connection: not the handle's tracker too.
    first.detachTracker();
    const first_capture = try Capture.attach(testing.allocator, &first.sqlite_db, .own);
    defer first_capture.deinit();
    try first_capture.track("main", "t");

    var second = try zova.Database.open(db_path);
    defer second.deinit();
    // At most one capture per connection: not the handle's tracker too.
    second.detachTracker();
    const second_capture = try Capture.attach(testing.allocator, &second.sqlite_db, .own);
    defer second_capture.deinit();
    try second_capture.track("main", "t");

    try first.sqlite_db.exec("insert into t values(1, 'a', 0), (2, 'b', 0)");
    try second.sqlite_db.exec("begin immediate; replace into t values(3, 'a', 0); update t set id = 4 where id = 2; commit");
    // Zova's own writes go on, uncaptured.
    try second.kvPut("ns", "key", "value");

    var stmt = try first.sqlite_db.prepare("select group_concat(k0, ',') from (select k0 from sink order by rowid)");
    defer stmt.deinit();
    _ = try stmt.step();
    try testing.expectEqualStrings("1,2,1,3,4,2", stmt.columnText(0));

    // A connection without a capture cannot write the tracked table.
    var third = try zova.Database.open(db_path);
    defer third.deinit();
    try testing.expectError(error.SqliteError, third.sqlite_db.exec("delete from t"));
    try third.kvPut("ns", "other", "value");
}

/// A user trigger created after the capture triggers fires before them.
fn lateUserTrigger(mutation: capture_mod.Mutation) !i64 {
    var db: Db = undefined;
    try db.init(testing.allocator);
    defer db.deinit();
    try db.track();
    try db.db.exec(base_rows);
    db.capture.untrack("main", "a");
    try db.db.exec("create trigger user_a_late after insert on a when new.v = 99 begin select raise(ignore); end");
    db.capture.mutation = mutation;
    try db.capture.track("main", "a");
    try db.snapshot();
    try db.db.exec("replace into a values(50, 'u1', 2, 50, 's50', 99)");
    var changed: i64 = 0;
    const miss = try db.missing(&changed);
    try testing.expectEqual(@as(i64, 3), changed);
    return miss;
}

test "track refuses capture triggers that do not fire first" {
    try testing.expectError(error.CaptureTriggers, lateUserTrigger(.none));

    var db: Db = undefined;
    try db.init(testing.allocator);
    defer db.deinit();
    // Missing triggers.
    try testing.expectError(error.CaptureTriggers, db.capture.track("main", "a"));
    try db.track();
    // A TEMP trigger on the table fires first.
    db.capture.untrack("main", "a");
    try db.db.exec("create temp trigger user_temp after delete on main.a begin select 1; end");
    try testing.expectError(error.CaptureTriggers, db.capture.track("main", "a"));
    try db.db.exec("drop trigger temp.user_temp");
    // Re-installing makes the capture triggers the newest again.
    try db.db.exec("create trigger user_a_late after insert on a when new.v = 99 begin select raise(ignore); end");
    try testing.expectError(error.CaptureTriggers, db.capture.track("main", "a"));
    try capture_mod.installTriggers(testing.allocator, db.db, "main", "a", .{ .insert = "insert into sink_a(k0)" });
    try db.capture.track("main", "a");
    try db.db.exec(base_rows);
    try db.db.exec("delete from sink_a; replace into a values(50, 'u1', 2, 50, 's50', 99)");
    try testing.expectEqual(@as(i64, 3), try db.count("select count(distinct k0) from sink_a where k0 in (1, 2, 50)", .{}));
}

test "trigger-order mutation: a newer user trigger's RAISE(IGNORE) hides changes" {
    try testing.expect(try lateUserTrigger(.trigger_order) > 0);
}

test "under CWAL, a refused two-member commit publishes nothing in either member" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try test_support.testingDbPath(&main_buffer, tmp.sub_path[0..], "main.zova");
    const store_path = try test_support.testingDbPath(&store_buffer, tmp.sub_path[0..], "store.zova");
    try zova.createVectorStore(store_path);
    {
        var setup = try test_support.testingCreatePlain(main_path);
        defer setup.deinit();
        try setup.bindVectorStore(store_path);
        _ = try test_support.testingUseWal(&setup);
        try setup.exec("create table t(id integer primary key, b blob); create table sink(k0)");
        try capture_mod.installTriggers(testing.allocator, &setup.sqlite_db, "main", "t", .{ .insert = "insert into sink(k0)" });
    }
    {
        var setup = try zova.Database.open(main_path);
        defer setup.deinit();
        try setup.setCommitProtocol(.cwal);
    }
    {
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        try testing.expectEqual(zova.Database.CommitProtocol.cwal, db.commitProtocol());
        const capture = try Capture.attachDatabase(testing.allocator, &db);
        defer capture.deinit();
        try capture.track("main", "t");
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        try db.exec("insert into t values(1, x'0000')");

        // One transaction over both members, with a blob write on the
        // tracked table: the veto refuses it before CWAL publishes anything.
        try db.begin();
        try db.exec("insert into t values(2, x'0000')");
        try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
        var blob: ?*c.sqlite3_blob = null;
        try testing.expectEqual(@as(c_int, c.SQLITE_OK), c.sqlite3_blob_open(db.sqlite_db.handle, "main", "t", "b", 1, 1, &blob));
        try testing.expectEqual(@as(c_int, c.SQLITE_OK), c.sqlite3_blob_write(blob, "XY", 2, 0));
        try testing.expectEqual(@as(c_int, c.SQLITE_OK), c.sqlite3_blob_close(blob));
        try testing.expectError(error.Constraint, db.commit());
        try testing.expectEqual(@as(c_int, c.SQLITE_CONSTRAINT_COMMITHOOK), c.sqlite3_extended_errcode(db.sqlite_db.handle));
        try testing.expect(c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0);
        try testing.expectEqual(@as(u64, 1), capture.stats.vetoed);

        // Reads end read transactions, which runs the rollback callback:
        // nothing changes.
        try testing.expect(!try db.hasVector("v", "a"));
        try testing.expectEqual(@as(i64, 1), try test_support.testingCount(&db, "select count(*) from t"));
        try testing.expectEqual(@as(i64, 1), try test_support.testingCount(&db, "select count(*) from t where b = x'0000'"));
        try testing.expectEqual(@as(i64, 1), try test_support.testingCount(&db, "select count(*) from sink"));
        try testing.expectEqual(@as(u64, 0), capture.stats.discarded);

        // The next two-member transaction commits, captured.
        try db.begin();
        try db.exec("update t set id = 3 where id = 1");
        try db.putVector("v", "b", .{ .f32 = &.{ 3, 4 } });
        try db.commit();
        try testing.expectEqual(@as(i64, 2), try test_support.testingCount(&db, "select count(distinct k0) from sink where k0 in (1, 3)"));
    }
    // A fresh opener finds the committed transaction only.
    var db = try zova.Database.open(main_path);
    defer db.deinit();
    try testing.expect(!try db.hasVector("v", "a"));
    try testing.expect(try db.hasVector("v", "b"));
    try testing.expectEqual(@as(i64, 1), try test_support.testingCount(&db, "select count(*) from t where id = 3"));
}
