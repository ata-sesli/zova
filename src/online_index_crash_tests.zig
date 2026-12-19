//! Online index build process kills (#417, I3c D8). A forked process runs
//! a build, a cancellation or a refused unique build under writes, on a
//! plain-WAL file and on a CWAL set (main plus a vector store), and is
//! killed with SIGKILL at a named point of `src/online_index.zig`
//! (`crashPoint`, `CWAL_KILL=oi-<name>[:nth]`).
//!
//! After each kill this process opens the database and checks
//! `integrity_check` first: every committed state is a valid partial index,
//! mid-delete included. Then the database must be in one of three states:
//! no index and no row (a completed cancellation), a complete index (no
//! row), or a row that `resumeBuild` (a build) or `cancelBuild` (a
//! cancellation, a refusal, or a killed build the parent cancels) takes to
//! completion under more writes, with `integrity_check` after every step.
//! At the end no build row, no build consumer and no build-owned tracking
//! is left, and a built index equals the same index built offline on a
//! copy of the table: entries, order and stored statement.
//!
//! Built with CWAL's test hooks (build.zig: test-online-index-crash).

const std = @import("std");
const testing = std.testing;
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const online = @import("online_index.zig");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const oit = @import("online_index_tests.zig");

const Conn = oit.Conn;
const Spec = oit.Spec;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

const rows = 600;
const options: online.Options = .{ .initial_batch = 25, .min_batch = 25, .max_batch = 25, .max_duty_percent = 100 };

const Protocol = enum { wal, cwal };

const Target = enum {
    /// `b COLLATE NOCASE DESC, a, c DESC` on an INTEGER PRIMARY KEY table.
    composite,
    /// `upper(b) DESC, c WHERE ...` on a WITHOUT ROWID table.
    partial,
    /// UNIQUE `b COLLATE NOCASE DESC, a`, rows with distinct keys.
    unique,

    fn spec(t: Target) Spec {
        return switch (t) {
            .composite => oit.specs[0],
            .partial => oit.specs[6],
            .unique => oit.unique_specs[0].spec,
        };
    }
};

const Job = enum {
    /// Build to completion.
    build,
    /// Build until the index holds 100 entries, then cancel.
    cancel,
    /// A unique build that finds a duplicate written after its start and
    /// refuses: the refusal cleanup is a cancellation.
    refuse,
};

const Case = struct {
    target: Target,
    job: Job,
    point: [:0]const u8,
    /// For a killed `build`: the parent cancels its row instead of
    /// resuming it.
    parent_cancels: bool = false,
    /// The child's build runs with this mutation (negative controls).
    mutation: online.Mutation = .none,

    fn cancelled(case: Case) bool {
        return case.job != .build or case.parent_cancels;
    }
};

const cases = [_]Case{
    // Builds: after start, the snapshot, before and after the nth batch
    // commit, after the last batch, and the cleanup.
    .{ .target = .composite, .job = .build, .point = "oi-started" },
    .{ .target = .composite, .job = .build, .point = "oi-snapshot" },
    .{ .target = .composite, .job = .build, .point = "oi-batch-commit:1" },
    .{ .target = .composite, .job = .build, .point = "oi-batch:1" },
    .{ .target = .composite, .job = .build, .point = "oi-batch-commit:5" },
    .{ .target = .composite, .job = .build, .point = "oi-batch:5" },
    .{ .target = .composite, .job = .build, .point = "oi-last-batch" },
    .{ .target = .composite, .job = .build, .point = "oi-finishing" },
    .{ .target = .composite, .job = .build, .point = "oi-unregistered" },
    .{ .target = .composite, .job = .build, .point = "oi-untracked" },
    .{ .target = .partial, .job = .build, .point = "oi-snapshot" },
    .{ .target = .partial, .job = .build, .point = "oi-batch:3" },
    .{ .target = .partial, .job = .build, .point = "oi-last-batch" },
    .{ .target = .partial, .job = .build, .point = "oi-finishing" },
    // A killed build cancelled.
    .{ .target = .composite, .job = .build, .point = "oi-batch:3", .parent_cancels = true },
    .{ .target = .partial, .job = .build, .point = "oi-last-batch", .parent_cancels = true },
    // Unique builds: batches, the scan, a probe round, before and after the
    // declaration, the cleanup; and a declared build cancelled.
    .{ .target = .unique, .job = .build, .point = "oi-batch:2" },
    .{ .target = .unique, .job = .build, .point = "oi-last-batch" },
    .{ .target = .unique, .job = .build, .point = "oi-scanned" },
    .{ .target = .unique, .job = .build, .point = "oi-round" },
    .{ .target = .unique, .job = .build, .point = "oi-declare-commit" },
    .{ .target = .unique, .job = .build, .point = "oi-declared" },
    .{ .target = .unique, .job = .build, .point = "oi-finishing" },
    .{ .target = .unique, .job = .build, .point = "oi-scanned", .parent_cancels = true },
    .{ .target = .unique, .job = .build, .point = "oi-declared", .parent_cancels = true },
    // Cancellations: before and after the first transaction, mid-delete
    // (before and after the nth batch), before the final drop, the cleanup.
    .{ .target = .composite, .job = .cancel, .point = "oi-cancel-commit:1" },
    .{ .target = .composite, .job = .cancel, .point = "oi-cancel-batch:1" },
    .{ .target = .composite, .job = .cancel, .point = "oi-cancel-commit:3" },
    .{ .target = .composite, .job = .cancel, .point = "oi-cancel-batch:3" },
    .{ .target = .composite, .job = .cancel, .point = "oi-cancel-drop" },
    .{ .target = .composite, .job = .cancel, .point = "oi-finishing" },
    .{ .target = .composite, .job = .cancel, .point = "oi-untracked" },
    .{ .target = .partial, .job = .cancel, .point = "oi-cancel-batch:1" },
    .{ .target = .partial, .job = .cancel, .point = "oi-cancel-batch:2" },
    .{ .target = .partial, .job = .cancel, .point = "oi-cancel-drop" },
    // A refused unique build's cleanup.
    .{ .target = .unique, .job = .refuse, .point = "oi-cancel-batch:1" },
    .{ .target = .unique, .job = .refuse, .point = "oi-cancel-batch:4" },
    .{ .target = .unique, .job = .refuse, .point = "oi-cancel-drop" },
    .{ .target = .unique, .job = .refuse, .point = "oi-finishing" },
};

/// The build's statement.
fn targetSql(buf: []u8, spec: Spec) ![]const u8 {
    return std.fmt.bufPrint(buf, "CREATE {s}INDEX ix ON t({s}){s}{s}", .{ if (spec.unique) "UNIQUE " else "", spec.cols, if (spec.where != null) " WHERE " else "", spec.where orelse "" });
}

/// A database of one protocol in a temporary directory.
const Set = struct {
    tmp: testing.TmpDir,
    protocol: Protocol,
    main_buf: [256]u8 = undefined,
    main_len: usize = 0,

    fn main(s: *const Set) [:0]const u8 {
        return s.main_buf[0..s.main_len :0];
    }

    fn init(s: *Set, protocol: Protocol, target: Target) !void {
        s.* = .{ .tmp = testing.tmpDir(.{}), .protocol = protocol };
        errdefer s.tmp.cleanup();
        const main_path = try std.fmt.bufPrintSentinel(&s.main_buf, ".zig-cache/tmp/{s}/main.{s}", .{ s.tmp.sub_path[0..], if (protocol == .cwal) "zova" else "db" }, 0);
        s.main_len = main_path.len;
        const spec = target.spec();
        if (protocol == .cwal) {
            var store_buf: [256]u8 = undefined;
            const store = try std.fmt.bufPrintSentinel(&store_buf, ".zig-cache/tmp/{s}/store.zova", .{s.tmp.sub_path[0..]}, 0);
            try zova.createVectorStore(store);
            var db = try zova.Database.create(main_path);
            defer db.deinit();
            try testing.expectEqual(zova.Database.CommitProtocol.cwal, db.commitProtocol());
            try db.bindVectorStore(store);
            try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
            try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
            try db.exec(oit.ddl(spec.shape));
        }
        var h = try s.open();
        defer h.deinit();
        var m = h.conn();
        if (protocol == .wal) try m.db.exec(oit.ddl(spec.shape));
        if (target == .unique) {
            try oit.uniqueFill(&m, spec.shape, rows);
        } else {
            var w: oit.Workload = .{ .rng = .init(1), .shape = spec.shape, .rows = rows };
            try w.fill(&m);
        }
    }

    fn deinit(s: *Set) void {
        s.tmp.cleanup();
    }

    fn open(s: *const Set) !Handle {
        return switch (s.protocol) {
            .wal => .{ .wal = try Conn.file(s.main()) },
            .cwal => .{ .cwal = try zova.Database.openWithOptions(s.main(), .{ .busy_timeout_ms = 5000 }) },
        };
    }
};

const Handle = union(Protocol) {
    wal: Conn,
    cwal: zova.Database,

    fn conn(h: *Handle) Conn {
        return switch (h.*) {
            .wal => |w| w,
            .cwal => |*d| .{ .db = &d.sqlite_db, .tracker = d.tracker.? },
        };
    }

    fn deinit(h: *Handle) void {
        switch (h.*) {
            .wal => |*w| w.deinit(),
            .cwal => |*d| d.deinit(),
        }
    }
};

/// Writes between steps. A unique target's keep every key as it is (one
/// log row per row), so the build declares; the others are random.
const Writes = struct {
    w: oit.Workload,
    target: Target,
    n: u32 = 0,

    fn init(target: Target, seed: u64) Writes {
        return .{ .w = .{ .rng = .init(seed), .shape = target.spec().shape, .rows = rows }, .target = target };
    }

    fn burst(x: *Writes, m: *Conn) !void {
        if (x.target != .unique) return x.w.burst(m, 2);
        // More than a batch: a probe round follows the scan.
        const lo = 1 + (x.n * 37) % (rows / 2 - 40);
        x.n += 1;
        try m.execf("UPDATE t SET c = c WHERE id BETWEEN {d} AND {d}", .{ lo, lo + 30 });
    }
};

/// The forked process: the case's job, from its start.
fn childJob(s: *const Set, case: Case) !void {
    var h = try s.open();
    defer h.deinit();
    var m = h.conn();
    var buf: [512]u8 = undefined;
    const sql = try targetSql(&buf, case.target.spec());
    var writes: Writes = .init(case.target, 2);
    var child_options = options;
    child_options.mutation = case.mutation;
    const build = (try online.Build.start(std.heap.c_allocator, m.db, m.tracker, sql, child_options)) orelse return error.NoBuild;
    defer build.deinit();
    var cancelled = false;
    var steps: usize = 0;
    while (true) : (steps += 1) {
        if (steps > 10_000) return error.TooManySteps;
        try writes.burst(&m);
        // Cancelled once the index holds 100 entries: at least three
        // delete batches of 25 before the drop.
        if (case.job == .cancel and !cancelled and try entries(&m) >= 100) {
            try build.cancel();
            cancelled = true;
        }
        // A copy of row 10 under a free number: a duplicate key.
        if (case.job == .refuse and steps == 3) try m.db.exec("INSERT INTO t(id, a, b, c) SELECT 100000, a, b, c FROM t WHERE id = 10");
        const done = build.step() catch |err| {
            if (case.job == .refuse and err == error.Constraint) return;
            return err;
        };
        if (done) return;
    }
}

/// The entries of the index b-tree.
fn entries(m: *Conn) !i64 {
    const dump = try oit.dumpIndex(std.heap.c_allocator, m.db, "main", "ix");
    std.heap.c_allocator.free(dump.text);
    return dump.count;
}

const Outcome = enum { finished, failed, killed };

/// Run the case's job in a forked process with `CWAL_KILL` set. No SQLite
/// connection of this process is open across the fork.
fn runChild(s: *const Set, case: Case) Outcome {
    const pid = std.c.fork();
    if (pid < 0) @panic("fork");
    if (pid == 0) {
        _ = setenv("CWAL_KILL", case.point.ptr, 1);
        cwal.reloadHooks();
        childJob(s, case) catch |err| {
            std.debug.print("child: {s}\n", .{@errorName(err)});
            std.c._exit(1);
        };
        std.c._exit(0);
    }
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    if (status & 0x7f != 0) return .killed;
    return if ((status >> 8) & 0xff == 0) .finished else .failed;
}

fn count(m: *Conn, sql: []const u8) !i64 {
    return m.int("{s}", .{sql});
}

/// The build row's phase, if there is a row.
fn rowPhase(m: *Conn, out: []u8) !?[]const u8 {
    if (try count(m, "select count(*) from sqlite_schema where name = '_zova_index_builds'") == 0) return null;
    var stmt = try m.db.prepare("select phase from _zova_index_builds where name = 'ix'");
    defer stmt.deinit();
    if (try stmt.step() != .row) return null;
    const text = stmt.columnText(0);
    @memcpy(out[0..text.len], text);
    return out[0..text.len];
}

/// The index equals the same index built offline on a copy of the table
/// in main (CWAL refuses ATTACH): entries, order and stored statement.
fn expectOracle(m: *Conn, spec: Spec) !void {
    const a = testing.allocator;
    try m.execf("CREATE TABLE t2{s}", .{oit.ddl(spec.shape)["CREATE TABLE t".len..]});
    defer m.db.exec("DROP TABLE t2") catch {};
    try m.db.exec("INSERT INTO t2 SELECT * FROM t");
    try m.execf("CREATE {s}INDEX ix2 ON t2({s}){s}{s}", .{ if (spec.unique) "UNIQUE " else "", spec.cols, if (spec.where != null) " WHERE " else "", spec.where orelse "" });
    const online_dump = try oit.dumpIndex(a, m.db, "main", "ix");
    defer a.free(online_dump.text);
    const offline_dump = try oit.dumpIndex(a, m.db, "main", "ix2");
    defer a.free(offline_dump.text);
    try testing.expectEqual(offline_dump.count, online_dump.count);
    try testing.expectEqualStrings(offline_dump.text, online_dump.text);
    var stmt = try m.db.prepare("select sql from sqlite_schema where name = 'ix'");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings(try targetSql(&buf, spec), stmt.columnText(0));
}

fn runCase(protocol: Protocol, case: Case) !void {
    errdefer std.debug.print("case {s} {s} {s} at {s}{s}\n", .{ @tagName(protocol), @tagName(case.target), @tagName(case.job), case.point, if (case.parent_cancels) ", parent cancels" else "" });
    var s: Set = undefined;
    try s.init(protocol, case.target);
    defer s.deinit();
    const outcome = runChild(&s, case);
    if (outcome != .killed) {
        std.debug.print("not killed: {s}\n", .{@tagName(outcome)});
        return error.NotKilled;
    }

    var h = try s.open();
    defer h.deinit();
    var m = h.conn();
    // Every committed state is a valid index.
    try testing.expect(try oit.integrityOk(m.db));
    var phase_buf: [32]u8 = undefined;
    const phase = try rowPhase(&m, &phase_buf);
    const has_index = try count(&m, "select count(*) from sqlite_schema where name = 'ix'") == 1;
    if (phase != null) {
        var writes: Writes = .init(case.target, 3);
        const build = if (case.cancelled())
            try online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "ix", options)
        else
            try online.Build.resumeBuild(testing.allocator, m.db, m.tracker, "ix", options);
        defer build.deinit();
        var steps: usize = 0;
        while (true) : (steps += 1) {
            if (steps > 10_000) return error.TooManySteps;
            try writes.burst(&m);
            if (try build.step()) break;
            try testing.expect(try oit.integrityOk(m.db));
        }
    } else {
        // No row: a completed cancellation leaves no index; a completed
        // build leaves its index.
        try testing.expectEqual(!case.cancelled(), has_index);
    }
    try expectFinished(&m, case);
}

/// A finished build or cancellation: a valid database, no build row, no
/// build consumer, no build-owned tracking, and the index built (equal to
/// the oracle) or gone.
fn expectFinished(m: *Conn, case: Case) !void {
    try testing.expect(try oit.integrityOk(m.db));
    try testing.expectEqual(@as(i64, 0), try count(m, "select count(*) from _zova_index_builds"));
    try testing.expectEqual(@as(i64, 0), try count(m, "select count(*) from _zova_ct_consumers where name like '\\_zova\\_index\\_build:%' escape '\\'"));
    // The build started the table's tracking: it is gone.
    try testing.expectEqual(@as(i64, 0), try count(m, "select count(*) from _zova_ct_state"));
    if (case.cancelled()) {
        try testing.expectEqual(@as(i64, 0), try count(m, "select count(*) from sqlite_schema where name = 'ix'"));
    } else {
        try expectOracle(m, case.target.spec());
    }
}

test "online index: a build, cancellation or refusal killed at every point recovers to a valid index, on plain WAL" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (cases) |case| try runCase(.wal, case);
}

test "online index: a build, cancellation or refusal killed at every point recovers to a valid index, on CWAL" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (cases) |case| try runCase(.cwal, case);
}

// A negative control: a cancellation that deletes its top entries without
// lowering its bound leaves an index whose entries its coverage no longer
// counts; the integrity_check after a mid-delete kill finds it.
test "online index: a mid-delete kill of a cancellation that does not lower its bound fails integrity_check" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Protocol{ .wal, .cwal }) |protocol| {
        const case: Case = .{ .target = .composite, .job = .cancel, .point = "oi-cancel-batch:1", .mutation = .cancel_bound_not_lowered };
        var s: Set = undefined;
        try s.init(protocol, case.target);
        defer s.deinit();
        try testing.expectEqual(Outcome.killed, runChild(&s, case));
        var h = try s.open();
        defer h.deinit();
        const m = h.conn();
        oit.expecting_failure = true;
        defer oit.expecting_failure = false;
        try testing.expect(!try oit.integrityOk(m.db));
    }
}

// ENOSPC and EIO at a batch or a cancellation commit (Gate S S1, #370).
// A build does no file I/O of its own: its durable steps are SQLite commits
// on main. Each WAL write and the WAL sync of one build batch, and of a
// cancellation's first batch, fails in turn with ENOSPC or EIO (a sync
// fails with EIO either way), on a CWAL set: plain-WAL files use SQLite's
// default VFS, which has no fault hooks. Then the same build steps again
// (`retry`), or the database is opened again and the row resumed or
// cancelled (`reopen`), under more writes, to the end state the kill matrix
// checks.

/// The commit's durable steps: each frame write and the sync of the WAL.
const commit_fail_tags = "write-wal,sync-wal";

const Fault = enum { enospc, eio };
const Resume = enum { retry, reopen };

const FailRun = struct {
    /// `build` fails the third batch; `cancel` fails the cancellation's
    /// first batch, which also sets `finishing` and releases the consumer.
    job: Job,
    fault: Fault,
    /// The matching operation of the step that fails.
    at: u64,
    resume_by: Resume,
    mutation: online.Mutation = .none,
};

/// Fail the `at`th operation tagged `commit_fail_tags` from now on.
fn failFrom(at: u64, full: bool) void {
    cwal.fault.fail_seen = 0;
    cwal.fault.fail_at = at;
    cwal.fault.fail_sticky = false;
    cwal.fault.fail_full = full;
    cwal.fault.fail_tag = commit_fail_tags;
}

fn failNone() void {
    cwal.fault.fail_tag = null;
    cwal.fault.fail_at = 0;
    cwal.fault.fail_full = false;
}

/// One run of the sweep. False when the step has fewer than `at` matching
/// operations, so nothing failed: the sweep's end.
fn failedCommitResumes(run: FailRun) !bool {
    errdefer std.debug.print("{s} {s} at operation {d}, {s}{s}\n", .{ @tagName(run.job), @tagName(run.fault), run.at, @tagName(run.resume_by), if (run.mutation != .none) ", mutated" else "" });
    const case: Case = .{ .target = .composite, .job = run.job, .point = "", .mutation = run.mutation };
    var s: Set = undefined;
    try s.init(.cwal, case.target);
    defer s.deinit();
    var h = try s.open();
    var open = true;
    defer if (open) h.deinit();
    var m = h.conn();
    var buf: [512]u8 = undefined;
    const sql = try targetSql(&buf, case.target.spec());
    var build_options = options;
    build_options.mutation = run.mutation;
    var build: ?*online.Build = (try online.Build.start(testing.allocator, m.db, m.tracker, sql, build_options)) orelse return error.NoBuild;
    defer if (build) |b| b.deinit();
    var writes: Writes = .init(case.target, 2);
    var batches: usize = 0;
    while (true) : (batches += 1) {
        try writes.burst(&m);
        if (run.job == .build and batches == 2) break;
        if (run.job == .cancel and try entries(&m) >= 100) {
            try build.?.cancel();
            break;
        }
        if (try build.?.step()) return error.FinishedEarly;
    }

    const failures = cwal.fault.failureCount();
    failFrom(run.at, run.fault == .enospc);
    const stepped = build.?.step();
    failNone();
    if (cwal.fault.failureCount() == failures) {
        _ = try stepped;
        return false;
    }
    _ = stepped catch {};

    switch (run.resume_by) {
        .retry => {},
        .reopen => {
            build.?.deinit();
            build = null;
            h.deinit();
            open = false;
            h = try s.open();
            open = true;
            m = h.conn();
            try testing.expect(try oit.integrityOk(m.db));
            build = if (case.cancelled())
                try online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "ix", build_options)
            else
                try online.Build.resumeBuild(testing.allocator, m.db, m.tracker, "ix", build_options);
        },
    }
    var steps: usize = 0;
    while (true) : (steps += 1) {
        if (steps > 10_000) return error.TooManySteps;
        try writes.burst(&m);
        if (try build.?.step()) break;
        try testing.expect(try oit.integrityOk(m.db));
    }
    try expectFinished(&m, case);
    return true;
}

test "online index: ENOSPC or EIO at each WAL write and sync of a batch or a cancellation commit, then a retry or a reopen, finishes the build or the cancellation" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Job{ .build, .cancel }) |job| {
        for ([_]Fault{ .enospc, .eio }) |fault| {
            for ([_]Resume{ .retry, .reopen }) |resume_by| {
                var at: u64 = 1;
                while (try failedCommitResumes(.{ .job = job, .fault = fault, .at = at, .resume_by = resume_by })) : (at += 1) {
                    if (at > 500) return error.SweepTooLong;
                }
                std.debug.print("{s}, {s}, {s}: {d} operations failed in turn\n", .{ @tagName(job), @tagName(fault), @tagName(resume_by), at - 1 });
                try testing.expect(at > 1);
            }
        }
    }
}

// A negative control: a batch or a cancellation that goes on after its
// commit failed, as if it had committed, keeps an index statement the
// database no longer has. Its next step finds the index changed.
test "online index: a batch or a cancellation that ignores its failed commit stops at its next step" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Job{ .build, .cancel }) |job| {
        try testing.expectError(error.IndexChanged, failedCommitResumes(.{ .job = job, .fault = .eio, .at = 1, .resume_by = .retry, .mutation = .commit_failure_ignored }));
    }
}
