//! Gate A row A1's standby rows (#363) and the replication transitions'
//! process kills (#359). A child process runs a standby's create, receive,
//! apply or recovery through `zova.replication.Standby`, a set's
//! `enableReplication` or `disableReplication`, or a source's
//! `exportBootstrap` (#363), and is killed
//! at every CWAL event in turn (`CWAL_CRASH_AT`; the standby's and the
//! transitions' own steps are events too, see `crashPoint` in
//! src/replication_sidecar.zig) or at a named point (`CWAL_KILL`).
//!
//! After each kill, a recovery in this process (`Standby.open`) must reach
//! a cut (P-R1) at or after the last one the killed process reported
//! applied or received (P-R2, P-R4), with every received envelope applied,
//! the source's bytes except page 1 bytes 24-27 and 92-99 and SQLite's
//! integrity_check on every member (P-R7), each slot's file holding its own
//! incarnation's image (P-R8); then the standby continues to later
//! envelopes. Recovery is itself killed at every event, once and twice in a
//! row (P-R3). A damaged store or a missing sidecar fails closed (P-R6).
//!
//! The envelopes are the standby fixture's (src/replication_standby_tests.zig
//! `steps`): an ordinary change on main (k 1), a bind (2), growth on two
//! members (3), a shrink by VACUUM (4), a second bind (5), an unbind (6), a
//! slot reuse (7) and an ordinary change on three members (8). Built with
//! CWAL's test hooks (build.zig: test-replication-crash).

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
const test_child = @import("test_child.zig");
const protect = if (cwal_set.available) @import("cwal/protect.zig") else struct {};
const replication = @import("replication.zig");
const zova = @import("zova.zig");
const c = @import("sqlite_c");
const fixtures = @import("replication_standby_tests.zig");
const export_tests = @import("replication_export_tests.zig");
const history_fx = @import("replication_history_tests.zig");
const plugin_fx = @import("extension_plugin_tests.zig");
const source_fx = @import("replication_source_tests.zig");
const retention_fx = @import("replication_retention_tests.zig");
const prepare_source_fx = @import("replication_prepare_source_tests.zig");
const prepare_token_fx = @import("replication_prepare_token_tests.zig");
const export_prepared_fx = @import("replication_export_prepared_tests.zig");
const record_store_fx = @import("replication_record_store_tests.zig");
const promote_fx = @import("replication_promote_prepares_tests.zig");
const growth_fx = @import("replication_wal_growth_tests.zig");
const unbind_fx = @import("replication_unbind_tests.zig");
const state_fx = @import("replication_state_tests.zig");
const repl_state = if (cwal_set.available) @import("cwal/repl_state.zig") else struct {};
const sidecar_module = if (cwal_set.available) @import("replication_sidecar.zig") else struct {};
const standby = if (cwal_set.available) @import("replication_standby.zig") else struct {};
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const testingSetReadOnly = @import("zova_test_support.zig").testingSetReadOnly;
const testingChmod = @import("zova_test_support.zig").testingChmod;

const os = cwal.os;
const Database = zova.Database;
const PreparedOutcome = zova.PreparedOutcome;
const Fixture = fixtures.Fixture;
const n_envelopes: u64 = fixtures.steps.len;
/// `-Dpowerloss-scale=large`: an apply's segment limit, so that segments
/// roll over inside the sweep (S1 step 5).
const large_segment_limit = 32 << 10;

/// No sweep may need more runs than this: a bound on a broken loop, far
/// above the events of any one run (see `Stats`).
const max_runs = 5000;

// ---------------------------------------------------------------------------
// Jobs in child processes
// ---------------------------------------------------------------------------

pub const Outcome = cwal_child.Outcome;

/// What a child process does. Progress lines go to `progress`: `O<k>`
/// opened (and recovered) with k applied, `R<k>` received through k, `A<k>`
/// applied through k; at a source, `C<k>` cut k, `I1` the gate released
/// the WAL after an invalidation, `F<n>` n injected failures; in a
/// `prepare_cycle`, `Q<n>` its step n done. A write survives the kill.
pub const Job = struct {
    kind: enum { apply, recover, ship, create, enable, disable, remint, source_cut, source_auto_truncate, source_invalidate, source_retain, source_state, promote, export_bootstrap, open, adopt, adopt_enable, prepare_cycle, bind_cycle, unbind_cycle, torn_unbind, write_pair, write_stores, write_unbind, plugin_write },
    main: [:0]const u8,
    progress: [:0]const u8 = "",
    envelopes: []const []u8 = &.{},
    bootstrap: [:0]const u8 = "",
    /// A `bind_cycle`'s store file; an `unbind_cycle`'s second store; the
    /// store a `torn_unbind` binds first, empty if it is bound already.
    store: [:0]const u8 = "",
    /// An apply stores each envelope in a segment of its own, so that it
    /// starts and prunes segments (#369 A2).
    small_segments: bool = false,
    /// An enable first commits a table, so main's WAL holds frames for the
    /// enable's TRUNCATE checkpoint: an enable writes no page of main
    /// itself (#402).
    write_first: bool = false,
    /// What the process before this one wrote and did not sync, for the
    /// power-loss model (`Unsynced`).
    unsynced: Unsynced = .nothing,
    /// A `source_state` run (#493).
    state: StateJob = .{},
    /// An `adopt` run: killed at this many events after path adoption's
    /// commit of main (0: at the commit's point).
    after: u64 = 0,

    fn run(job: *const Job) !void {
        const a = std.heap.c_allocator;
        switch (job.kind) {
            .apply, .recover => {
                try job.unsynced.mark(job.main);
                defer if (job.unsynced != .nothing) sidecar_module.crashPoint("recovered");
                var handle = try replication.Standby.open(a, job.main);
                defer handle.close();
                if (job.small_segments) {
                    handle.applier.sidecar.segment_limit = 1;
                } else if (fixtures.large) {
                    // Envelopes share segments until a large one passes it.
                    handle.applier.sidecar.segment_limit = large_segment_limit;
                }
                job.note('O', handle.positions().applied.k);
                for (job.envelopes) |bytes| {
                    try handle.receive(bytes);
                    job.note('R', handle.positions().received.k);
                }
                if (job.kind == .apply) {
                    _ = try handle.apply(0);
                    job.note('A', handle.positions().applied.k);
                }
            },
            .ship => {
                // Receive everything, then apply one envelope at a time,
                // slowly enough for readers to interleave. A reader's
                // open that recovers the standby holds it briefly (Busy).
                var tries: usize = 0;
                var handle = while (true) : (tries += 1) {
                    break replication.Standby.open(a, job.main) catch |err| {
                        if (err != error.Busy or tries == 1000) return err;
                        os.sleepNs(std.time.ns_per_ms);
                        continue;
                    };
                };
                defer handle.close();
                job.note('O', handle.positions().applied.k);
                for (job.envelopes) |bytes| try handle.receive(bytes);
                job.note('R', handle.positions().received.k);
                while (try handle.apply(1) == 1) {
                    job.note('A', handle.positions().applied.k);
                    os.sleepNs(3 * std.time.ns_per_ms);
                }
            },
            .create => try replication.Standby.create(job.main, job.bootstrap),
            // A writer's open, which adopts pending paths (#406).
            .adopt => {
                adopt_after = job.after;
                cwal.test_delay.point_hook = adoptPoint;
                var db = try Database.open(job.main);
                db.deinit();
                return error.NoAdoption;
            },
            .adopt_enable => {
                // A reader of an older snapshot keeps the adopted path out
                // of main's database file until it ends.
                var pin = try Pin.init(job.main);
                var db = try Database.open(job.main);
                defer db.deinit();
                pin.deinit();
                if (try keptOverrides(job.main) != 1) return error.OverrideNotKept;
                try db.enableReplication(.{});
            },
            .open => {
                var db = try Database.open(job.main);
                db.deinit();
            },
            .export_bootstrap => {
                var db = try Database.open(job.main);
                defer db.deinit();
                _ = try db.exportBootstrap(job.bootstrap, null);
            },
            .prepare_cycle => try job.prepareCycle(),
            .bind_cycle => try job.bindCycle(),
            .unbind_cycle => try job.unbindCycle(),
            // Die in the unbind's commit, with main's part of it written
            // and store `t`'s not.
            .torn_unbind => {
                var pin: ?Pin = null;
                defer if (pin) |*reader| reader.deinit();
                // A reader of an older snapshot keeps the store's row out of
                // main's database file.
                if (job.store.len != 0) pin = try Pin.init(job.main);
                var db = try export_tests.open(job.main);
                defer db.deinit();
                if (job.store.len != 0) try OwnerScenario.fillPair(&db, job.store);
                cwal_child.setHooks(&.{.{ "CWAL_KILL", "sync-m0" }});
                try db.unbindNamedStore(.vector, "img");
            },
            // A commit over main and store `img`, then the death `CWAL_KILL`
            // asks for (#716).
            .write_pair => {
                var db = try export_tests.open(job.main);
                defer db.deinit();
                try OwnerScenario.writeLast(&db);
                cwal_set.hit("pair-written");
            },
            // A commit over main and both stores, `Q1`, then the unbind of
            // `img`, `Q2` (#730).
            .write_unbind => {
                var db = try export_tests.open(job.main);
                defer db.deinit();
                try OwnerScenario.writeAll(&db);
                job.note('Q', 1);
                db.unbindNamedStore(.vector, "img") catch |err| {
                    if (cwal.fault.failureCount() == 0) return err;
                    job.note('F', cwal.fault.failureCount());
                    return;
                };
                job.note('Q', 2);
            },
            .write_stores => {
                var db = try export_tests.open(job.main);
                defer db.deinit();
                try db.begin();
                for ([_][]const u8{ "img", "t" }) |name| {
                    try (try (try db.storeView(.vector, name)).vectors()).putVector("mine", "last", .{ .f32 = &.{ 1, 2 } });
                }
                try db.commit();
            },
            // A plugin's write in a query outside a transaction (#725).
            .plugin_write => {
                var pairs: plugin_fx.PairPlugin = undefined;
                try pairs.init();
                var db = try Database.openWithOptionsAndExtensions(job.main, .{}, pairs.registry());
                defer db.deinit();
                try db.exec("select zova_c_test_write_pair(2)");
                job.note('Q', 1);
            },
            .promote => {
                var handle = try replication.Standby.open(a, job.main);
                for (job.envelopes) |bytes| handle.receive(bytes) catch |err| {
                    handle.close();
                    return err;
                };
                _ = try handle.promote();
            },
            // An injected failure (CWAL_FAIL_TAG) fails the transition, or
            // the open: a pass, so long as the parent's checks hold.
            .enable, .disable, .remint => job.transition() catch |err| {
                if (cwal.fault.failureCount() == 0) return err;
                job.note('F', cwal.fault.failureCount());
            },
            .source_cut => {
                // Cross-member transactions, each followed by a TRUNCATE
                // checkpoint (the copy and seal) and a cut. The cut of round
                // 2 copies the frames itself and adopts both generations
                // between its copies (#601); the cut of round 3 replaces the
                // archives, which the others keep.
                var db = try history_fx.open(job.main);
                defer db.deinit();
                // Open before the first checkpoint (`a3TxnUnadopted`).
                var other = try history_fx.open(job.main);
                defer other.deinit();
                for (1..source_rounds + 1) |n| {
                    if (n == 2) {
                        try history_fx.a3TxnUnadopted(&db, &other, 0, n);
                    } else {
                        try history_fx.a3Txn(&db, 0, n);
                        _ = try db.checkpoint(.truncate);
                    }
                    if (n == 3) db.cwal_conn.?.repl.?.archive_bytes = 0;
                    job.note('C', try history_fx.cut(&db));
                }
            },
            .source_auto_truncate => {
                // Transactions with no copy between them, under a small
                // autocheckpoint size, so the writer's begins escalate to
                // TRUNCATE checkpoints (the copy and seal) on their own
                // (#590); then a cut. `T<n>`: those that restarted the WAL.
                var db = try history_fx.open(job.main);
                defer db.deinit();
                const conn = db.cwal_conn.?;
                conn.autocheckpoint = 1;
                for (1..auto_truncate_rounds + 1) |n| {
                    for (1..auto_truncate_txns + 1) |w| try history_fx.a3Txn(&db, w, n);
                    job.note('T', conn.stats.auto_truncates - conn.stats.auto_truncate_busy);
                    job.note('C', try history_fx.cut(&db));
                }
            },
            .source_retain => try job.retain(),
            .source_state => try job.sourceState(),
            .source_invalidate => job.invalidate() catch |err| {
                // An injected failure (CWAL_FAIL_TAG) may fail any state
                // store, the open's too: fail closed is a pass, so long as
                // the parent's checks hold.
                if (cwal.fault.failureCount() == 0) return err;
                job.note('F', cwal.fault.failureCount());
            },
        }
    }

    /// Enable, disable or re-mint replication; then `F<n>`, the failures
    /// injected through the handle's close.
    fn transition(job: *const Job) !void {
        {
            var db = try Database.open(job.main);
            defer db.deinit();
            if (job.write_first) try db.exec("create table w(x)");
            switch (job.kind) {
                .enable => try db.enableReplication(.{}),
                .remint => try db.remintHistory(),
                else => try db.disableReplication(),
            }
        }
        job.note('F', cwal.fault.failureCount());
    }

    /// Ten rows in the WAL, the invalidate policy's limit at their copy
    /// lag, then a copy that fails: the history is given up (recorded,
    /// then the WAL released). The connection stays open, so the WAL is not
    /// sealed before the copy.
    fn invalidate(job: *const Job) !void {
        var db = try source_fx.open(job.main);
        defer db.deinit();
        try source_fx.insertRows(&db, 0, 10);
        try db.setReplicationOptions(.{ .policy = .invalidate, .copy_lag_limit_bytes = try source_fx.copyLag(&db) });
        db.cwal_conn.?.repl.?.fail_copy = true;
        if (!(try db.checkpoint(.truncate)).members()[0].busy) job.note('I', 1);
        try source_fx.insertRows(&db, 100, 5);
        _ = try db.checkpoint(.truncate);
        job.note('F', cwal.fault.failureCount());
    }

    /// Retention steps (#364): cuts in a segment each while standby "b"
    /// acknowledges them and "a" holds envelope 1 (`B<k>`, `C<k>`); then
    /// `forgetStandby("a")` (`G1`); then "c" registers, falls behind, and
    /// a small invalidate limit expires it (`X1`).
    fn retain(job: *const Job) !void {
        var db = try history_fx.open(job.main);
        defer db.deinit();
        db.cwal_conn.?.repl.?.rotate_bytes = 1;
        db.cwal_conn.?.repl.?.archive_bytes = 0;
        const id = (try db.historyPosition()).history_id;
        for (0..retain_rounds) |i| {
            try history_fx.a3Txn(&db, 0, 1 + i);
            const k = try history_fx.cut(&db);
            job.note('C', k);
            try db.acknowledge("b", .{ .history_id = id, .k = k }, .{ .history_id = id, .k = k });
            job.note('B', k);
        }
        try db.forgetStandby("a");
        job.note('G', 1);
        const k = (try db.historyPosition()).k;
        try db.acknowledge("c", .{ .history_id = id, .k = k }, .{ .history_id = id, .k = k });
        for (0..2) |i| {
            try history_fx.a3Txn(&db, 0, 10 + i);
            const next = try history_fx.cut(&db);
            try db.acknowledge("b", .{ .history_id = id, .k = next }, .{ .history_id = id, .k = next });
            job.note('B', next);
        }
        try db.setReplicationOptions(.{ .policy = .invalidate, .retention_limit_bytes = 1 });
        job.note('X', 1);
    }

    /// A prepare on main and one on the vector store, the first committed
    /// and the second aborted, then the first forgotten: `Q1` through `Q5`
    /// after each step (`cycle_steps`).
    fn prepareCycle(job: *const Job) !void {
        var db = try export_tests.open(job.main);
        defer db.deinit();
        try prepare_source_fx.prepare(&db, .main, cycle_xids[0], cycle_row);
        job.note('Q', 1);
        try prepare_source_fx.prepare(&db, .vec, cycle_xids[1], cycle_row + 1);
        job.note('Q', 2);
        _ = try db.resolvePrepared(cycle_xids[0], .commit);
        job.note('Q', 3);
        _ = try db.resolvePrepared(cycle_xids[1], .abort);
        job.note('Q', 4);
        _ = try db.forgetPrepared(cycle_xids[0]);
        job.note('Q', 5);
    }

    /// On a replication-enabled set, bind vector store `img` at
    /// `job.store`, write to it, and cut: `Q1` through `Q3` after each step
    /// (#575), `C<k>` the cut.
    fn bindCycle(job: *const Job) !void {
        var db = try export_tests.open(job.main);
        defer db.deinit();
        try db.bindNamedStore(.vector, "img", job.store);
        job.note('Q', 1);
        const view = try (try db.storeView(.vector, "img")).vectors();
        try view.createVectorCollection("img", .{ .dimensions = 2, .metric = .l2 });
        try view.putVector("img", "r0", .{ .f32 = &.{ 1, 2 } });
        if (db.replicationEnabled()) job.note('K', (try db.commitToken()).k);
        job.note('Q', 2);
        if (db.replicationEnabled()) job.note('C', try export_tests.cut(&db));
        job.note('Q', 3);
    }

    /// On a replication-enabled set with vector store `img`: unbind it,
    /// bind vector store `img2` at `job.store` into its slot after the cut
    /// that ends `img`'s stream (#594), write to it and cut: `Q1` through
    /// `Q5` after each step, `C<k>` the cuts. A bind before that cut is
    /// refused; a defect that lets it through binds there.
    fn unbindCycle(job: *const Job) !void {
        var db = try export_tests.open(job.main);
        defer db.deinit();
        try db.unbindNamedStore(.vector, "img");
        job.note('Q', 1);
        const early = if (db.bindNamedStore(.vector, "img2", job.store)) |_| true else |err| switch (err) {
            error.Busy => false,
            else => return err,
        };
        var k = try export_tests.cut(&db);
        job.note('C', k);
        job.note('Q', 2);
        if (!early) try db.bindNamedStore(.vector, "img2", job.store);
        job.note('Q', 3);
        const view = try (try db.storeView(.vector, "img2")).vectors();
        try view.createVectorCollection("img2", .{ .dimensions = 2, .metric = .l2 });
        try view.putVector("img2", "r0", .{ .f32 = &.{ 1, 2 } });
        job.note('Q', 4);
        k = try export_tests.cut(&db);
        job.note('C', k);
        job.note('Q', 5);
    }

    /// Leave a state slot that is not durable (`StateJob`), then serve,
    /// acknowledge and checkpoint on the strength of it.
    fn sourceState(job: *const Job) !void {
        const state = job.state;
        if (state.who == .reopened) {
            try job.unsynced.mark(job.main);
            var db = try history_fx.open(job.main);
            defer db.deinit();
            return job.serve(&db);
        }
        var db = try history_fx.open(job.main);
        defer db.deinit();
        var other = if (state.who == .second) try history_fx.open(job.main) else null;
        defer if (other) |*o| o.deinit();
        db.cwal_conn.?.repl.?.rotate_bytes = 1;
        db.cwal_conn.?.repl.?.archive_bytes = 0;
        // The first process of a `reopened` run only dies (CWAL_KILL): its
        // writes stay in the page cache. The power is lost in the second,
        // which marks the slot this one left unsynced (`Unsynced.mark`).
        if (state.fail_at == 0) return job.stateWork(&db);
        // The power-loss model is on from the start: only what is synced
        // counts as durable.
        var buffer: [24]u8 = undefined;
        var at_buffer: [24]u8 = undefined;
        const fail_at = try std.fmt.bufPrintSentinel(&buffer, "{d}", .{state.fail_at}, 0);
        const at = try std.fmt.bufPrintSentinel(&at_buffer, "{d}", .{state.loss_at}, 0);
        var seed_buffer: [24]u8 = undefined;
        cwal_child.setHooks(&.{
            .{ "CWAL_POWERLOSS", "1" },
            .{ "CWAL_FAIL_TAG", if (job.unsynced == .state_failed) "repl-state-sync" else "repl-state-unsynced" },
            .{ "CWAL_FAIL_AT", fail_at },
            .{ "CWAL_SEED", try std.fmt.bufPrintSentinel(&seed_buffer, "{d}", .{state.seed + state.loss_at}, 0) },
            .{ "CWAL_FAIL_ALSO", state.settle_fail orelse "" },
        });
        job.stateWork(&db) catch |err| if (cwal.fault.failureCount() == 0) return err;
        if (cwal.fault.failureCount() == 0) return;
        job.note('F', 1);
        // The work may have tried, and failed, to make the slot durable.
        const settling = state.settle_fail != null and cwal.fault.failureCount() == 1;
        // Count the crash events from here on.
        cwal_child.setHooks(&.{
            .{ "CWAL_FAIL_AT", "0" },
            .{ "CWAL_CRASH_TAG", state_loss_tags },
            .{ "CWAL_CRASH_AT", at },
            .{ "CWAL_FAIL_ALSO", if (settling) state.settle_fail.? else "" },
        });
        const handle = if (other) |*o| o else &db;
        if (settling) {
            // A state that cannot be made durable is not served.
            if (handle.historyPosition()) |_| return error.ServedNonDurableState else |err| if (cwal.fault.failureCount() == 0) return err;
            repl_state.crashPoint("served");
        }
        try job.serve(handle);
    }

    /// `rounds` cuts, each shipped and acknowledged: every kind of state
    /// store of a source (copy, seal, generation, cut, retention).
    fn stateWork(job: *const Job, db: *Database) !void {
        const id = (try db.historyPosition()).history_id;
        for (0..job.state.rounds) |i| {
            try history_fx.a3Txn(db, 0, 1 + i);
            const k = try history_fx.cut(db);
            if (cwal.fault.failureCount() != 0) return;
            try job.shipOne(db, id, k);
            try db.acknowledge("b", .{ .history_id = id, .k = k }, .{ .history_id = id, .k = k });
            _ = try db.checkpoint(.truncate);
            if (cwal.fault.failureCount() != 0) return;
        }
    }

    /// Ship envelope k: `<progress>-<k>` and `S<k>`.
    fn shipOne(job: *const Job, db: *Database, history_id: replication.HistoryId, k: u64) !void {
        const bytes = try db.readEnvelope(std.heap.c_allocator, history_id, k);
        defer std.heap.c_allocator.free(bytes);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "{s}-{d}", .{ job.progress, k });
        try std.Io.Dir.cwd().writeFile(std.Io.Threaded.global_single_threaded.io(), .{ .sub_path = path, .data = bytes });
        job.note('S', k);
    }

    /// Ship every envelope the history holds, then let it reclaim them and
    /// the WAL.
    fn serve(job: *const Job, db: *Database) !void {
        const position = try db.historyPosition();
        var k: u64 = 2;
        while (k <= position.k) : (k += 1) {
            job.shipOne(db, position.history_id, k) catch |err| if (err != error.ReplicationHistoryUnavailable) return err;
        }
        repl_state.crashPoint("served");
        try db.acknowledge("b", position, position);
        repl_state.crashPoint("served");
        _ = try db.checkpoint(.truncate);
        repl_state.crashPoint("served");
    }

    fn note(job: *const Job, what: u8, k: u64) void {
        const fd = os.open(job.progress, .{ .access = .write, .create = true, .append = true }) catch return;
        defer os.close(fd);
        var buffer: [32]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, "{c}{d}\n", .{ what, k }) catch return;
        os.append(fd, line);
    }
};

/// Stop on a job built from undefined memory, in the parent: the child's
/// switch on its kind would be undefined behaviour and run some other job,
/// differently on each architecture (#595's `CutRun`), and a panic in the
/// child would count as a kill where it ends by a signal.
fn expectKind(job: *const Job) void {
    if (std.enums.fromInt(@TypeOf(job.kind), @backingInt(job.kind)) == null) @panic("a crash-test job of no kind");
}

/// Run `job` in a child process with `env` set.
pub fn runChild(env: []const [2][:0]const u8, job: *const Job) Outcome {
    return spawnAndWait(env, job) catch |err| std.debug.panic("a crash-test child: {t}", .{err});
}

fn spawnAndWait(env: []const [2][:0]const u8, job: *const Job) !Outcome {
    expectKind(job);
    const a = testing.allocator;
    // The mutation of a check in this process is not the job's.
    var child_env: std.ArrayList([2][]const u8) = .empty;
    defer child_env.deinit(a);
    try child_env.append(a, .{ "CWAL_MUTATE", "" });
    for (env) |kv| try child_env.append(a, .{ kv[0], kv[1] });
    // The envelopes are too long for a command line.
    const lengths = try a.alloc(usize, job.envelopes.len);
    defer a.free(lengths);
    for (lengths, job.envelopes) |*len, bytes| len.* = bytes.len;
    var sent = job.*;
    sent.envelopes = &.{};
    var child = try cwal_child.spawn(jobProcess, .{ sent, lengths }, .{ .env = child_env.items });
    defer child.kill();
    for (job.envelopes) |bytes| try child.send(bytes);
    return cwal_child.outcome(&child);
}

fn jobProcess(sent: Job, lengths: []const usize) !void {
    const a = std.heap.c_allocator;
    var job = sent;
    const envelopes = try a.alloc([]u8, lengths.len);
    for (envelopes, lengths) |*bytes, len| {
        bytes.* = try a.alloc(u8, len);
        try test_child.parent.receive(bytes.*);
    }
    job.envelopes = envelopes;
    // An injected failure (CWAL_FAIL_TAG) may fail any job: a pass, so
    // long as the parent's checks hold.
    job.run() catch |err| if (cwal.fault.failureCount() == 0) return err;
    // `F<n>`: the failures injected, some of them caught on the way.
    if (cwal.fault.failureCount() != 0) job.note('F', cwal.fault.failureCount());
    // Writes the power-loss model still holds (CWAL_POWERLOSS).
    cwal.flushPending();
}

pub fn crashAtEnv(buffer: []u8, at: u64) ![2][:0]const u8 {
    return .{ "CWAL_CRASH_AT", try std.fmt.bufPrintSentinel(buffer, "{d}", .{at}, 0) };
}

/// The most a killed process reported (`Job.note`).
pub const Reported = struct {
    received: u64 = 0,
    applied: u64 = 0,
    cut: u64 = 0,
    invalidated: bool = false,
    failures: u64 = 0,
    acknowledged: u64 = 0,
    forgot: bool = false,
    expired: bool = false,
    shipped: u64 = 0,
    /// The last `prepare_cycle` or `bind_cycle` step done.
    cycle: u64 = 0,
    /// A `bind_cycle`'s commit token.
    token: u64 = 0,
    /// A `source_auto_truncate` run's TRUNCATE checkpoints that restarted
    /// the WAL.
    truncated: u64 = 0,

    fn read(path: [:0]const u8) !Reported {
        var out: Reported = .{};
        const bytes = fixtures.readFile(testing.allocator, path) catch return out;
        defer testing.allocator.free(bytes);
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const k = try std.fmt.parseInt(u64, line[1..], 10);
            switch (line[0]) {
                'R' => out.received = @max(out.received, k),
                'O', 'A' => {
                    out.applied = @max(out.applied, k);
                    out.received = @max(out.received, k);
                },
                'C' => out.cut = @max(out.cut, k),
                'I' => out.invalidated = true,
                'F' => out.failures = k,
                'B' => out.acknowledged = @max(out.acknowledged, k),
                'G' => out.forgot = true,
                'X' => out.expired = true,
                'S' => out.shipped = @max(out.shipped, k),
                'Q' => out.cycle = @max(out.cycle, k),
                'K' => out.token = k,
                'T' => out.truncated = @max(out.truncated, k),
                else => return error.BadProgress,
            }
        }
        return out;
    }
};

// ---------------------------------------------------------------------------
// One standby per run
// ---------------------------------------------------------------------------

const Cell = struct {
    tmp: std.testing.TmpDir,
    buffers: [3][std.Io.Dir.max_path_bytes]u8,
    main: [:0]const u8,
    progress: [:0]const u8,
    dir: []const u8,

    fn init(cell: *Cell) !void {
        cell.tmp = testing.tmpDir(.{});
        cell.dir = try std.fmt.bufPrint(&cell.buffers[2], ".zig-cache/tmp/{s}", .{cell.tmp.sub_path});
        cell.main = try std.fmt.bufPrintSentinel(&cell.buffers[0], "{s}/standby.zova", .{cell.dir}, 0);
        cell.progress = try std.fmt.bufPrintSentinel(&cell.buffers[1], "{s}/progress", .{cell.dir}, 0);
    }

    fn deinit(cell: *Cell) void {
        cell.tmp.cleanup();
    }

    fn sidecarPath(cell: *const Cell, buffer: []u8, name: []const u8) ![:0]u8 {
        return std.fmt.bufPrintSentinel(buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/{s}", .{ cell.main, name }, 0);
    }
};

/// A standby at `main` that has applied envelopes 1 through `k`.
fn standbyAt(fx: *Fixture, main: [:0]const u8, k: u64) !void {
    try fx.createStandby(main);
    if (k == 0) return;
    var handle = try replication.Standby.open(testing.allocator, main);
    defer handle.close();
    for (fx.envelopes[0..k]) |bytes| try handle.receive(bytes);
    try testing.expectEqual(@as(usize, k), try handle.apply(0));
}

/// P-R7 and P-R8 at cut `k`, with every handle closed: each member's file
/// (its own slot and incarnation) holds the source's image at `k` except
/// page 1 bytes 24-27 and 92-99, and passes integrity_check.
fn expectCut(fx: *Fixture, main: [:0]const u8, k: u64) !void {
    if (k == 0) {
        try fixtures.expectImage(fx.initial_main, main);
        try expectIntegrity(main);
        return;
    }
    try fx.expectFilesOf(main, k - 1);
    for (fx.expected[k - 1], 0..) |maybe, slot| {
        if (maybe == null) continue;
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try expectIntegrity(try standby.memberPath(&buffer, main, @intCast(slot), fx.incarnations[k - 1][slot]));
    }
}

/// SQLite's integrity_check on the file alone (`immutable`: no WAL, no
/// locks, nothing written).
fn expectIntegrity(path: [:0]const u8) !void {
    var uri_buffer: [std.Io.Dir.max_path_bytes + 32]u8 = undefined;
    const uri = try std.fmt.bufPrintSentinel(&uri_buffer, "file:{s}?immutable=1", .{path}, 0);
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_open_v2(uri.ptr, &db, c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_URI, null));
    var stmt: ?*c.sqlite3_stmt = null;
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, "pragma integrity_check", -1, &stmt, null));
    defer _ = c.sqlite3_finalize(stmt);
    try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(stmt));
    try testing.expectEqualStrings("ok", std.mem.span(c.sqlite3_column_text(stmt, 0)));
}

/// Recover the standby after a killed (or finished) run that started at
/// `from` and was given envelopes through `to`, and check the cut it
/// reaches (P-R1 to P-R4, P-R7, P-R8). Returns it.
fn recoverAndCheck(fx: *Fixture, cell: *const Cell, from: u64, to: u64) !u64 {
    const reported = try Reported.read(cell.progress);
    var handle = try replication.Standby.open(testing.allocator, cell.main);
    const positions = handle.positions();
    handle.close();
    const applied = positions.applied.k;
    // Redo applies every received envelope.
    try testing.expectEqual(positions.received.k, applied);
    // No step back, nothing beyond what the run was given.
    try testing.expect(applied >= from and applied <= to);
    // Acknowledged positions survive (P-R4).
    try testing.expect(applied >= reported.applied);
    try testing.expect(positions.received.k >= reported.received);
    try expectCut(fx, cell.main, applied);
    return applied;
}

/// Continue the recovered standby at `k` through up to three more
/// envelopes, and check the cut.
fn continueFrom(fx: *Fixture, cell: *const Cell, k: u64) !void {
    const to = @min(k + 3, n_envelopes);
    if (to == k) return;
    {
        var handle = try replication.Standby.open(testing.allocator, cell.main);
        defer handle.close();
        for (fx.envelopes[k..to]) |bytes| try handle.receive(bytes);
        try testing.expectEqual(@as(usize, to - k), try handle.apply(0));
        try testing.expectEqual(to, handle.positions().applied.k);
    }
    try expectCut(fx, cell.main, to);
}

/// What a sweep did, for the summary line.
pub const Stats = struct {
    runs: usize = 0,
    killed: usize = 0,
    /// Recoveries that ended at the run's starting cut, and later.
    at_start: usize = 0,
    advanced: usize = 0,

    pub fn add(stats: *Stats, outcome: Outcome, applied: u64, from: u64) void {
        stats.runs += 1;
        if (outcome == .killed) stats.killed += 1;
        if (applied == from) stats.at_start += 1 else stats.advanced += 1;
    }

    /// Adds another power-loss round's runs.
    pub fn merge(stats: *Stats, other: Stats) void {
        stats.runs += other.runs;
        stats.killed += other.killed;
        stats.at_start += other.at_start;
        stats.advanced += other.advanced;
    }
};

// ---------------------------------------------------------------------------
// Standby apply and recovery
// ---------------------------------------------------------------------------

/// The envelopes a run at class `k` receives: k and, where there is one,
/// k + 1, so that a recovery redoes two envelopes (across the unbind and
/// the slot reuse at k = 6).
fn runEnd(k: u64) u64 {
    return @min(k + 1, n_envelopes);
}

/// Kill an apply of envelope `k` (from a standby at k - 1) at every event
/// until it finishes; recover, check, continue.
fn sweepApply(fx: *Fixture, k: u64) !Stats {
    var stats: Stats = .{};
    const to = runEnd(k);
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var cell: Cell = undefined;
        try cell.init();
        defer cell.deinit();
        try standbyAt(fx, cell.main, k - 1);
        const job: Job = .{ .kind = .apply, .main = cell.main, .progress = cell.progress, .envelopes = fx.envelopes[k - 1 .. to] };
        var at_buffer: [24]u8 = undefined;
        const outcome = runChild(&.{try crashAtEnv(&at_buffer, at)}, &job);
        if (outcome == .failed) return error.ChildFailed;
        const applied = recoverAndCheck(fx, &cell, k - 1, to) catch |err| {
            std.debug.print("apply k={d}: crash at event {d}: {s}\n", .{ k, at, @errorName(err) });
            return err;
        };
        if (outcome == .finished) try testing.expectEqual(to, applied);
        try continueFrom(fx, &cell, applied);
        stats.add(outcome, applied, k - 1);
        if (outcome == .finished) return stats;
    }
    return error.SweepTooLong;
}

test "under repl-live-raw, a writer's open during another handle's commit window raises seen (#399 mutation)" {
    try history_fx.expectOpenInWindow(true);
}

test "under solo-cut-unsettled, a cut leaves out a dead writer's durable commit (#416 mutation)" {
    try history_fx.expectCutOfDeadSolo(true);
}

test "an apply killed at every event of each envelope class recovers to a cut and continues" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fx.closeSource();
    var k: u64 = 1;
    while (k <= n_envelopes) : (k += 1) {
        const stats = try sweepApply(&fx, k);
        try testing.expect(stats.killed > 0 and stats.at_start > 0 and stats.advanced > 0);
    }
}

/// Bring a standby at k - 1 to a crash at the named point `pre` of an
/// apply that received envelopes k through `to`: the state a recovery
/// starts from. False if the run finished without reaching `pre`.
fn preCrash(fx: *Fixture, cell: *const Cell, k: u64, to: u64, pre: [:0]const u8) !bool {
    try standbyAt(fx, cell.main, k - 1);
    const job: Job = .{ .kind = .apply, .main = cell.main, .progress = cell.progress, .envelopes = fx.envelopes[k - 1 .. to] };
    return switch (runChild(&.{.{ "CWAL_KILL", pre }}, &job)) {
        .killed => true,
        .finished => false,
        .failed => error.ChildFailed,
    };
}

/// Kill the recovery of the state `pre` leaves at every event in turn
/// until one finishes. With `first`, every run's recovery is killed at
/// event `first` before: recovery interrupted twice in a row. Returns the
/// runs, or null if `pre` is not reached.
fn sweepRecovery(fx: *Fixture, k: u64, pre: [:0]const u8, first: ?u64) !?Stats {
    var stats: Stats = .{};
    const to = @min(k + 2, n_envelopes);
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var cell: Cell = undefined;
        try cell.init();
        defer cell.deinit();
        if (!try preCrash(fx, &cell, k, to, pre)) return null;
        const job: Job = .{ .kind = .recover, .main = cell.main, .progress = cell.progress };
        var at_buffer: [24]u8 = undefined;
        if (first) |f| {
            // A first recovery that finishes leaves nothing to interrupt.
            if (runChild(&.{try crashAtEnv(&at_buffer, f)}, &job) != .killed) return stats;
        }
        const outcome = runChild(&.{try crashAtEnv(&at_buffer, at)}, &job);
        if (outcome == .failed) return error.ChildFailed;
        const applied = recoverAndCheck(fx, &cell, k - 1, to) catch |err| {
            std.debug.print("recovery k={d} after {s}{s}: crash at event {d}: {s}\n", .{ k, pre, if (first != null) " and one killed recovery" else "", at, @errorName(err) });
            return err;
        };
        if (outcome == .finished) try testing.expectEqual(to, applied);
        try continueFrom(fx, &cell, applied);
        stats.add(outcome, applied, k - 1);
        if (outcome == .finished) return stats;
    }
    return error.SweepTooLong;
}

/// Where a recovery starts: nothing committed with three envelopes stored
/// (a crash in the redo of each in turn); inside COMMIT (main's frames
/// synced; a cross-member commit's windows open); committed without the
/// apply record (a lagging record: redo applies k again).
const recovery_starts = [_][:0]const u8{ "standby-before_commit", "sync-m0", "hook", "standby-after_commit" };

test "a recovery killed at every event converges" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fx.closeSource();
    var k: u64 = 1;
    while (k <= n_envelopes) : (k += 1) {
        for (recovery_starts) |pre| {
            // A pre-point the envelope's apply does not reach (no
            // cross-member commit) has nothing to recover from.
            const stats = (try sweepRecovery(&fx, k, pre, null)) orelse continue;
            try testing.expect(stats.killed > 0);
        }
    }
}

// The second recovery is killed at every event after a first one killed a
// quarter, half and three quarters of the way, for the bind, the shrink, and
// the unbind with the slot reuse after it, each from a torn commit and from a
// lagging record.
test "a recovery killed twice in a row converges" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fx.closeSource();
    for ([_]u64{ 2, 4, 6 }) |kk| {
        for ([_][:0]const u8{ "sync-m0", "standby-after_commit" }) |pre| {
            const events = ((try sweepRecovery(&fx, kk, pre, null)) orelse return error.NotReached).runs;
            for ([_]u64{ events / 4, events / 2, events * 3 / 4 }) |first| {
                const stats = (try sweepRecovery(&fx, kk, pre, first)) orelse return error.NotReached;
                try testing.expect(stats.killed > 0);
            }
        }
    }
}

test "a torn apply record falls back to the previous one and redo applies the envelope again" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fx.closeSource();
    var k: u64 = 1;
    while (k <= n_envelopes) : (k += 1) {
        var cell: Cell = undefined;
        try cell.init();
        defer cell.deinit();
        try standbyAt(&fx, cell.main, k - 1);
        var record_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const record_path = try cell.sidecarPath(&record_buffer, sidecar_module.record_name);
        const before = try fixtures.readFile(testing.allocator, record_path);
        defer testing.allocator.free(before);
        // Killed after the record's slot is written, before its sync.
        const job: Job = .{ .kind = .apply, .main = cell.main, .progress = cell.progress, .envelopes = fx.envelopes[k - 1 .. k] };
        try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", "sidecar-record_written" }}, &job));
        // Power loss tore it: the new slot's bytes fail their check.
        const after = try fixtures.readFile(testing.allocator, record_path);
        defer testing.allocator.free(after);
        const changed = std.mem.indexOfDiff(u8, before, after) orelse return error.RecordUnchanged;
        const slot_start = changed - changed % sidecar_module.record_slot_len;
        after[slot_start + sidecar_module.record_slot_len - 1] ^= 0xff;
        try fixtures.writeFile(record_path, after);
        try testing.expectEqual(k - 1, (try sidecar_module.readRecord(cell.main)).k);
        try testing.expectEqual(k, try recoverAndCheck(&fx, &cell, k - 1, k));
        try continueFrom(&fx, &cell, k);
    }
}

/// Flip a byte in the middle of the stored copy of `envelope`. False if
/// no segment holds it.
fn damageStored(cell: *const Cell, envelope: []const u8) !bool {
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const segment_dir = try std.fmt.bufPrint(&dir_buffer, "standby.zova{s}/{s}", .{ sidecar_module.dir_suffix, sidecar_module.envelopes_name });
    const io = std.testing.io;
    var dir = try cell.tmp.dir.openDir(io, segment_dir, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}/{s}", .{ cell.dir, segment_dir, entry.name }, 0);
        const bytes = try fixtures.readFile(testing.allocator, path);
        defer testing.allocator.free(bytes);
        const at = std.mem.indexOf(u8, bytes, envelope) orelse continue;
        bytes[at + envelope.len / 2] ^= 0x5a;
        try fixtures.writeFile(path, bytes);
        return true;
    }
    return false;
}

test "a damaged store or a missing sidecar fails closed after a crash, with the files unchanged" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fx.closeSource();
    for ([_]u64{ 1, 2, 6 }) |k| {
        var cell: Cell = undefined;
        try cell.init();
        defer cell.deinit();
        try standbyAt(&fx, cell.main, k - 1);
        // Envelopes k and k + 1 are durable, none is applied.
        const job: Job = .{ .kind = .apply, .main = cell.main, .progress = cell.progress, .envelopes = fx.envelopes[k - 1 .. k + 1] };
        try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", "standby-before_commit" }}, &job));
        // Damage envelope k, which is not the store's last, in the
        // segment that holds it.
        try testing.expect(try damageStored(&cell, fx.envelopes[k - 1]));
        // The same error at every open, and nothing applied.
        for (0..2) |_| {
            const err = replication.Standby.open(testing.allocator, cell.main);
            try testing.expectError(error.ReplicationNeedsBootstrap, err);
        }
        try expectCut(&fx, cell.main, k - 1);
        try testing.expectEqual(k - 1, (try sidecar_module.readRecord(cell.main)).k);
    }
    // A sidecar removed after a crash.
    var cell: Cell = undefined;
    try cell.init();
    defer cell.deinit();
    try standbyAt(&fx, cell.main, 2);
    const job: Job = .{ .kind = .apply, .main = cell.main, .progress = cell.progress, .envelopes = fx.envelopes[2..3] };
    try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", "standby-before_commit" }}, &job));
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buffer, "standby.zova{s}", .{sidecar_module.dir_suffix});
    try cell.tmp.dir.deleteTree(std.testing.io, dir);
    for (0..2) |_| try testing.expectError(error.ReplicationNeedsBootstrap, replication.Standby.open(testing.allocator, cell.main));
}

test "a standby creation killed at every event needs a bootstrap or is complete" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fx.closeSource();
    var stats: Stats = .{};
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var cell: Cell = undefined;
        try cell.init();
        defer cell.deinit();
        const job: Job = .{ .kind = .create, .main = cell.main, .bootstrap = fx.bootstrap };
        var at_buffer: [24]u8 = undefined;
        const outcome = runChild(&.{try crashAtEnv(&at_buffer, at)}, &job);
        if (outcome == .failed) return error.ChildFailed;
        if (replication.Standby.open(testing.allocator, cell.main)) |opened| {
            var handle = opened;
            const k = handle.positions().applied.k;
            handle.close();
            try testing.expectEqual(@as(u64, fixtures.bootstrap_k), k);
            stats.add(outcome, k, 0);
        } else |err| {
            try testing.expectEqual(error.ReplicationNeedsBootstrap, err);
            try testing.expect(outcome == .killed);
            // As documented: delete the standby, then create it again.
            if (replication.Standby.create(cell.main, fx.bootstrap)) |_| {} else |create_err| try testing.expectEqual(error.DestinationExists, create_err);
            var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            try cell.tmp.dir.deleteTree(std.testing.io, try std.fmt.bufPrint(&dir_buffer, "standby.zova{s}", .{sidecar_module.dir_suffix}));
            cell.tmp.dir.deleteFile(std.testing.io, "standby.zova") catch |delete_err| switch (delete_err) {
                error.FileNotFound => {},
                else => return delete_err,
            };
            try replication.Standby.create(cell.main, fx.bootstrap);
            stats.add(outcome, 0, 0);
        }
        try expectCut(&fx, cell.main, fixtures.bootstrap_k);
        try continueFrom(&fx, &cell, fixtures.bootstrap_k);
        if (outcome == .finished) break;
    } else return error.SweepTooLong;
    try testing.expect(stats.at_start > 0 and stats.advanced > 0);
}

test "an export killed at every event leaves no bootstrap or a complete one, and the source exports again" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stats: Stats = .{};
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var cell: Cell = undefined;
        try cell.init();
        defer cell.deinit();
        var set: export_tests.Set = .{};
        try set.create(cell.tmp.sub_path[0..]);
        {
            var db = try export_tests.open(set.main);
            defer db.deinit();
            try export_tests.write(&db, 0);
            _ = try export_tests.cut(&db);
            // Not cut yet: the export's own cut takes it.
            try export_tests.write(&db, 1);
        }
        const job: Job = .{ .kind = .export_bootstrap, .main = set.main, .bootstrap = set.bootstrap };
        var at_buffer: [24]u8 = undefined;
        const outcome = runChild(&.{try crashAtEnv(&at_buffer, at)}, &job);
        if (outcome == .failed) return error.ChildFailed;

        var db = try export_tests.open(set.main);
        defer db.deinit();
        if (replication.Standby.create(set.standby, set.bootstrap)) |_| {
            stats.add(outcome, 1, 0);
        } else |err| {
            try testing.expectEqual(error.ReplicationNeedsBootstrap, err);
            try testing.expect(outcome == .killed);
            // As documented: delete the directory and export again.
            try cell.tmp.dir.deleteTree(std.testing.io, "bootstrap");
            _ = try db.exportBootstrap(set.bootstrap, null);
            try replication.Standby.create(set.standby, set.bootstrap);
            stats.add(outcome, 0, 0);
        }
        var handle = try replication.Standby.open(testing.allocator, set.standby);
        defer handle.close();
        try export_tests.expectSame(&db, set.standby, 2);
        try export_tests.write(&db, 2);
        _ = try export_tests.cut(&db);
        try export_tests.follow(&db, &handle);
        try export_tests.expectSame(&db, set.standby, 3);
        if (outcome == .finished) break;
    } else return error.SweepTooLong;
    std.debug.print("export: {d} runs, {d} killed, {d} exported again, {d} complete\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced });
    try testing.expect(stats.at_start > 0 and stats.advanced > 0);
}

// ---------------------------------------------------------------------------
// Readers in other processes while the applier is killed (P-R1, P-R2)
// ---------------------------------------------------------------------------

/// The cuts of the reader test: cut 1 is the bootstrap (main and store
/// `one`); cut j > 1 inserts j into main's `t` and vector `v<j>` into
/// `one`; cut 4 binds store `two`, cut 6 unbinds it.
const reader_cuts = 12;

fn readerEnvelopes(fixture: *fixtures.ZovaStandby, out: *[reader_cuts - 1][]u8) !void {
    var j: u64 = 2;
    while (j <= reader_cuts) : (j += 1) {
        {
            var db = try Database.open(fixture.source.main);
            defer db.deinit();
            if (j == 2) try db.exec("create table t(x)");
            var sql_buffer: [64]u8 = undefined;
            try db.exec(try std.fmt.bufPrintSentinel(&sql_buffer, "insert into t values ({d})", .{j}, 0));
            var id_buffer: [16]u8 = undefined;
            const one = try (try db.storeView(.vector, "one")).vectors();
            try one.putVector("one", try std.fmt.bufPrint(&id_buffer, "v{d}", .{j}), .{ .f32 = &.{ 1, 1 } });
        }
        if (j == 4) try fixture.source.bind("two");
        if (j == 6) try fixture.source.unbind("two");
        out[j - 2] = try fixture.source.cut();
    }
}

/// The cut a reader's transaction sees, checked to be one: `t`'s maximum,
/// `one`'s vectors and the bound stores agree. The transaction is the API's
/// `begin`, a read of every member at one cut; SQL text `BEGIN` on a
/// read-only handle starts a plain SQLite transaction, which reads each
/// member as it is when first read.
fn readCut(db: *Database) !u64 {
    try db.begin();
    defer db.commit() catch {};
    const has_t = try queryInt(db, "select count(*) from main.sqlite_master where name = 't'") == 1;
    const m: u64 = if (has_t) @intCast(try queryInt(db, "select max(x) from t")) else 1;
    const one = try (try db.storeView(.vector, "one")).vectors();
    var id_buffer: [16]u8 = undefined;
    if (m > 1 and !try one.hasVector("one", try std.fmt.bufPrint(&id_buffer, "v{d}", .{m}))) return error.NotACutBehind;
    if (try one.hasVector("one", try std.fmt.bufPrint(&id_buffer, "v{d}", .{m + 1}))) return error.NotACutAhead;
    const stores = try queryInt(db, "select count(*) from main._zova_bound_stores");
    if (stores != @as(i64, if (m >= 4 and m < 6) 2 else 1)) return error.NotACutStores;
    return m;
}

/// A reader process: reads until it sees the last cut, never one before
/// one it saw, opening the standby again every 50 reads.
fn readerLoop(main: [:0]const u8) !void {
    var reads: usize = 0;
    var last: u64 = 0;
    // At least 0.5 ms a read: about 100 s at most.
    var rounds: usize = 0;
    while (rounds < 4000) : (rounds += 1) {
        var db = Database.openWithOptions(main, .{ .read_only = true, .busy_timeout_ms = 5000 }) catch |err| {
            std.debug.print("reader open after {d} reads at cut {d}: {s}\n", .{ reads, last, @errorName(err) });
            return err;
        };
        defer db.deinit();
        for (0..50) |_| {
            const m = readCut(&db) catch |err| {
                std.debug.print("reader read after {d} reads at cut {d}: {s}\n", .{ reads, last, @errorName(err) });
                return err;
            };
            if (m < last) return error.StepBack;
            last = m;
            reads += 1;
            if (m == reader_cuts) return;
            os.sleepUs(500);
        }
    }
    return error.Timeout;
}

test "readers in other processes see only cuts and never step back while the applier is killed" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: fixtures.ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    var envelopes: [reader_cuts - 1][]u8 = undefined;
    try readerEnvelopes(&fixture, &envelopes);
    defer for (envelopes) |bytes| testing.allocator.free(bytes);

    var readers: [2]?test_child.Child = @splat(null);
    defer for (&readers) |*reader| if (reader.*) |*child| child.kill();
    for (&readers) |*reader| reader.* = try cwal_child.spawn(readerLoop, .{fixture.main}, .{});
    var progress_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const progress = try std.fmt.bufPrintSentinel(&progress_buffer, "{s}/progress", .{fixture.dir}, 0);
    const job: Job = .{ .kind = .ship, .main = fixture.main, .progress = progress, .envelopes = &envelopes };
    var prng = std.Random.DefaultPrng.init(363);
    var kills: usize = 0;
    var runs: usize = 0;
    while (runs < 200) : (runs += 1) {
        var at_buffer: [24]u8 = undefined;
        const at = 20 + prng.random().uintLessThan(u64, 400);
        const outcome = runChild(&.{try crashAtEnv(&at_buffer, at)}, &job);
        if (outcome == .failed) return error.ChildFailed;
        if (outcome == .finished) break;
        kills += 1;
        // No applier runs for a while: the readers reopen meanwhile, and
        // one recovers the standby, applying the envelope the dead applier
        // left (`recoverForReader`), or opens it alone after another did.
        os.sleepNs(300 * std.time.ns_per_ms);
    } else return error.NeverFinished;
    for (&readers) |*reader| try reader.*.?.finish();
    try testing.expect(kills > 0);
    var handle = try replication.Standby.open(testing.allocator, fixture.main);
    defer handle.close();
    try testing.expectEqual(@as(u64, reader_cuts), handle.positions().applied.k);
}

/// The reader of the next test: it opens the standby and expects both
/// stores.
fn bindReader(main: [:0]const u8) !void {
    var db = try Database.openWithOptions(main, .{ .read_only = true });
    defer db.deinit();
    var list = try db.listStores(std.heap.c_allocator);
    defer list.deinit(std.heap.c_allocator);
    if (list.items.len != 2) return error.StoreMissing;
    if (!try (try (try db.storeView(.vector, "two")).vectors()).hasVectorCollection("two")) return error.StoreMissing;
}

pub fn touch(path: [:0]const u8) void {
    if (os.open(path, .{ .access = .write, .create = true })) |fd| os.close(fd) else |_| {}
}

pub fn waitForFile(path: [:0]const u8) !void {
    var tries: usize = 0;
    while (!os.exists(path)) : (tries += 1) {
        if (tries == 10_000) return error.Timeout;
        os.sleepNs(std.time.ns_per_ms);
    }
}

test "a reader whose member list predates an applied bind opens alone with the bound store" {
    if (!cwal_set.available) return error.SkipZigTest;
    const a = testing.allocator;
    var fixture: fixtures.ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.source.bind("two");
    const bytes = try fixture.source.cut();
    defer a.free(bytes);
    const reached = try std.fmt.allocPrintSentinel(a, "{s}/r.standby-members.reached", .{fixture.dir}, 0);
    defer a.free(reached);
    const go = try std.fmt.allocPrintSentinel(a, "{s}/r.standby-members.go", .{fixture.dir}, 0);
    defer a.free(go);

    // With the applier open, the reader's open recovers nothing (Busy) and
    // takes its member list from the apply record: store one alone.
    var handle = try replication.Standby.open(a, fixture.main);
    var handle_open = true;
    defer if (handle_open) handle.close();
    try handle.receive(bytes);
    var child = try cwal_child.spawn(bindReader, .{fixture.main}, .{ .env = &.{
        .{ "CWAL_PAUSE", "standby-members" }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "r" },
    } });
    defer child.kill();
    try waitForFile(reached);
    // The applier applies the bind and closes, the set's last handle.
    try testing.expectEqual(@as(usize, 1), try handle.apply(0));
    handle.close();
    handle_open = false;
    // The reader opens alone, with its list from before the bind.
    touch(go);
    try child.finish();
}

/// The reader of the next two tests: it opens the standby and expects
/// store `one` alone. With `refresh`, it says that it opened and reads
/// once told to, so that it lists store `two` in a refresh of its members.
fn unbindReader(main: [:0]const u8, refresh: bool) !void {
    var db = try Database.openWithOptions(main, .{ .read_only = true });
    defer db.deinit();
    if (refresh) {
        if (try boundStores(&db) != 1) return error.StoreListed;
        cwal_child.setHooks(&.{.{ "CWAL_PAUSE", "refresh-resolved" }});
        try test_child.parent.send("o");
        var byte: [1]u8 = undefined;
        try test_child.parent.receive(&byte);
    }
    if (try boundStores(&db) != 1) return error.StoreListed;
    var list = try db.listStores(std.heap.c_allocator);
    defer list.deinit(std.heap.c_allocator);
    if (list.items.len != 1) return error.StoreListed;
}

/// A reader paused at `pause` (`unbindReader`) while the applier applies
/// an unbind, which removes the store's file (#594), then resumes. With
/// `refresh`, the reader opened before the store's bind was applied.
fn readerAcrossUnbind(pause: [:0]const u8, refresh: bool) !void {
    const a = testing.allocator;
    var fixture: fixtures.ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.source.bind("two");
    const bind_bytes = try fixture.source.cut();
    defer a.free(bind_bytes);
    try fixture.source.unbind("two");
    const unbind_bytes = try fixture.source.cut();
    defer a.free(unbind_bytes);
    if (!refresh) {
        var handle = try replication.Standby.open(a, fixture.main);
        defer handle.close();
        try handle.receive(bind_bytes);
        try testing.expectEqual(@as(usize, 1), try handle.apply(0));
    }
    const reached = try std.fmt.allocPrintSentinel(a, "{s}/r.{s}.reached", .{ fixture.dir, pause }, 0);
    defer a.free(reached);
    const go = try std.fmt.allocPrintSentinel(a, "{s}/r.{s}.go", .{ fixture.dir, pause }, 0);
    defer a.free(go);
    var handle = try replication.Standby.open(a, fixture.main);
    var handle_open = true;
    defer if (handle_open) handle.close();
    var child: ?test_child.Child = null;
    defer if (child) |*ch| ch.kill();
    if (refresh) {
        child = try cwal_child.spawn(unbindReader, .{ fixture.main, true }, .{ .env = &.{ .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "r" } } });
        var byte: [1]u8 = undefined;
        try child.?.receive(&byte);
        try handle.receive(bind_bytes);
        try testing.expectEqual(@as(usize, 1), try handle.apply(0));
    }
    try handle.receive(unbind_bytes);
    // The reader lists store `two`, from the apply record (an open) or
    // the map at the bind (a refresh at its next read).
    if (child) |*ch| {
        try ch.send("g");
    } else child = try cwal_child.spawn(unbindReader, .{ fixture.main, false }, .{ .env = &.{
        .{ "CWAL_PAUSE", pause }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "r" },
    } });
    try waitForFile(reached);
    // The applier applies the unbind, which removes `two`'s file, and
    // closes, the set's last handle.
    try testing.expectEqual(@as(usize, 1), try handle.apply(0));
    handle.close();
    handle_open = false;
    touch(go);
    try child.?.finish();
    // Nothing of `two` is left once an applier opened: a reader's attach
    // after the removal created its CWAL locks again.
    var again = try replication.Standby.open(a, fixture.main);
    again.close();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try unbind_fx.expectNoMemberFiles(try std.fmt.bufPrintSentinel(&dir_buffer, "{s}-standby/members", .{fixture.main}, 0), "2-");
}

test "a reader whose member list predates an applied unbind opens without the removed store" {
    if (!cwal_set.available) return error.SkipZigTest;
    try readerAcrossUnbind("standby-members", false);
}

/// The reader of the next test. `damaged` is another database, with a damaged
/// prepare file, which each refusal must name.
fn readerThenDamaged(main: [:0]const u8, damaged: [:0]const u8) !void {
    try expectDamagedPrepare(damaged);
    {
        var db = try Database.openWithOptions(main, .{ .read_only = true });
        defer db.deinit();
        if (try boundStores(&db) != 2) return error.StoreListed;
    }
    try expectDamagedPrepare(damaged);
}

fn expectDamagedPrepare(path: [:0]const u8) !void {
    try testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(path, .{ .read_only = true }));
    const detail = zova.takeErrorDetail(error.CommitSetNeedsRepair) orelse return error.NoDetail;
    if (std.mem.indexOf(u8, detail, "is damaged") != null) return;
    std.debug.print("#843: {s}\n", .{detail});
    return error.WrongDetail;
}

/// A standby reader is refused over the file of a store that has left the
/// set, and lists the stores again. `mutation` is the reader's.
fn readerRefusedThenListsAgain(mutation: [:0]const u8) !Outcome {
    const a = testing.allocator;
    var fixture: fixtures.ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const damaged = try std.fmt.allocPrintSentinel(arena.allocator(), "{s}/damaged.zova", .{fixture.dir}, 0);
    {
        const xid: zova.PreparedXid = @splat(0x43);
        var db = try Database.create(damaged);
        defer db.deinit();
        try db.exec("create table t(x)");
        try db.beginPreparable(.{ .writes = &.{.main} });
        try db.exec("insert into t values (1)");
        _ = try db.prepareTransaction(xid);
        var buffer: [1100]u8 = undefined;
        const file = try cwal.Conn.sidecarPath(&buffer, damaged, &xid, false);
        const cwd = std.Io.Dir.cwd();
        const bytes = try cwd.readFileAlloc(testing.io, file, arena.allocator(), .limited(1 << 20));
        bytes[300] ^= 1;
        try cwd.writeFile(testing.io, .{ .sub_path = file, .data = bytes });
    }
    // Store `three` takes the slot that `two` leaves, and its file has a time
    // of its own.
    try @import("zova_test_support.zig").testingNextFileTime();
    try fixture.source.unbind("two");
    try fixture.source.bind("three");
    const envelope = try fixture.source.cut();
    defer a.free(envelope);
    const reached = try std.fmt.allocPrintSentinel(arena.allocator(), "{s}/r.standby-members.reached", .{fixture.dir}, 0);
    const go = try std.fmt.allocPrintSentinel(arena.allocator(), "{s}/r.standby-members.go", .{fixture.dir}, 0);
    var handle = try replication.Standby.open(a, fixture.main);
    var handle_open = true;
    defer if (handle_open) handle.close();
    try handle.receive(envelope);
    var child = try cwal_child.spawn(readerThenDamaged, .{ fixture.main, damaged }, .{ .env = &.{
        .{ "CWAL_PAUSE", "standby-members" }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "r" },
        .{ "CWAL_MUTATE", mutation },
    } });
    defer child.kill();
    try waitForFile(reached);
    {
        // As if the removal of `two`'s file had failed.
        cwal.fault.mutate = "standby-keeps-departed";
        defer cwal.fault.mutate = "";
        try testing.expectEqual(@as(usize, 1), try handle.apply(0));
    }
    handle.close();
    handle_open = false;
    touch(go);
    return cwal_child.outcome(&child);
}

test "#843 an error after a standby's open does not name a store that an earlier attempt was refused over" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectEqual(Outcome.finished, try readerRefusedThenListsAgain(""));
}

test "#843 mutation: a name kept from an earlier attempt is in another database's error" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectEqual(Outcome.failed, try readerRefusedThenListsAgain("old-names-kept"));
}

test "a reader that lists a store before an applied unbind removes its file reads without it" {
    if (!cwal_set.available) return error.SkipZigTest;
    try readerAcrossUnbind("refresh-resolved", true);
}

/// A child process of the next tests: it opens the standby, applying what
/// it received.
fn openStandby(main: [:0]const u8) !void {
    var handle = try replication.Standby.open(std.heap.c_allocator, main);
    handle.close();
}

fn spawnStandby(main: [:0]const u8, env: []const [2][]const u8) !test_child.Child {
    return cwal_child.spawn(openStandby, .{main}, .{ .env = env });
}

/// Run `openStandby` in a child that must be killed at `point`.
fn killStandbyAt(main: [:0]const u8, point: []const u8) !void {
    var child = try spawnStandby(main, &.{.{ "CWAL_KILL", point }});
    try testing.expectEqual(Outcome.killed, try cwal_child.outcome(&child));
}

/// The bound stores `db` sees, in one read of every member at a cut.
fn boundStores(db: *Database) !i64 {
    try db.begin();
    defer db.commit() catch {};
    return queryInt(db, "select count(*) from main._zova_bound_stores");
}

/// A cut that changes the store list, for the next tests (#651).
const ListChange = enum {
    unbind,
    bind,
    /// Store `three` takes a new slot and `two` leaves its own.
    swap,
    /// Store `three` takes the slot `two` leaves.
    reuse,

    fn before(change: ListChange) []const []const u8 {
        return if (change == .bind) &.{"one"} else &.{ "one", "two" };
    }

    fn after(change: ListChange) []const []const u8 {
        return switch (change) {
            .unbind => &.{"one"},
            .bind => &.{ "one", "two" },
            .swap, .reuse => &.{ "one", "three" },
        };
    }
};

/// `db` lists exactly `names`, and each name leads to its own store: its
/// collection is there and no other store's.
fn expectStores(db: *Database, names: []const []const u8) !void {
    try db.begin();
    defer db.commit() catch {};
    if (try queryInt(db, "select count(*) from main._zova_bound_stores") != names.len) return error.StoreListed;
    for (names) |name| {
        const store = try (try db.storeView(.vector, name)).vectors();
        for ([_][]const u8{ "one", "two", "three" }) |other| {
            if (try store.hasVectorCollection(other) != std.mem.eql(u8, name, other)) return error.WrongStore;
        }
    }
}

/// A reader of the next tests. An open one (`held`) reads when it is told
/// to; the other opens once.
fn listReader(main: [:0]const u8, change: ListChange, held: bool, killed: bool) !void {
    var db = Database.openWithOptions(main, .{ .read_only = true, .busy_timeout_ms = 5000 }) catch |err| {
        std.debug.print("#651 {s}, reader open: {s}\n", .{ @tagName(change), @errorName(err) });
        return err;
    };
    defer db.deinit();
    if (held) {
        try expectStores(&db, change.before());
        try test_child.parent.send("o");
        var byte: [1]u8 = undefined;
        try test_child.parent.receive(&byte);
    }
    expectStores(&db, if (killed) change.before() else change.after()) catch |err| {
        std.debug.print("#651 {s}, reader's read: {s}\n", .{ @tagName(change), @errorName(err) });
        return err;
    };
}

/// An applier is about to commit `change` while a reader has its first
/// member list (`held` = false) or is open. The applier then dies in the
/// commit, after it published and before its window closed, or finishes it.
/// The reader must see the cut before a dead commit, in every store.
/// `mutation` is the reader's.
fn readerBesideListChange(change: ListChange, held: bool, killed: bool, mutation: [:0]const u8) !void {
    const a = testing.allocator;
    var fixture: fixtures.ZovaStandby = undefined;
    try fixture.init(change != .bind);
    defer fixture.deinit();
    switch (change) {
        .unbind => try fixture.source.unbind("two"),
        .bind => try fixture.source.bind("two"),
        .swap => {
            try fixture.source.bind("three");
            try fixture.source.unbind("two");
        },
        .reuse => {
            try fixture.source.unbind("two");
            try fixture.source.bind("three");
        },
    }
    const bytes = try fixture.source.cut();
    defer a.free(bytes);
    // It keeps the set open, so no child recovers it alone.
    var holder = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    defer holder.deinit();
    var reader: ?test_child.Child = null;
    defer if (reader) |*child| child.kill();
    if (held) {
        reader = try cwal_child.spawn(listReader, .{ fixture.main, change, true, killed }, .{ .env = &.{.{ "CWAL_MUTATE", mutation }} });
        var byte: [1]u8 = undefined;
        try reader.?.receive(&byte);
    }
    {
        var handle = try replication.Standby.open(a, fixture.main);
        defer handle.close();
        try handle.receive(bytes);
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var paths: [4][:0]u8 = undefined;
    for ([_][]const u8{ "a.standby-before_commit.reached", "a.standby-before_commit.go", "r.standby-members.reached", "r.standby-members.go" }, &paths) |name, *path| {
        path.* = try std.fmt.allocPrintSentinel(arena.allocator(), "{s}/{s}", .{ fixture.dir, name }, 0);
    }
    const a_reached, const a_go, const r_reached, const r_go = paths;
    var applier = try spawnStandby(fixture.main, &.{
        .{ "CWAL_PAUSE", "standby-before_commit" }, .{ "CWAL_KILL", if (killed) "phase2" else "none" },
        .{ "CWAL_PAUSE_DIR", fixture.dir },         .{ "CWAL_LABEL", "a" },
    });
    defer applier.kill();
    try waitForFile(a_reached);
    if (!held) {
        // The applier lives, so this open recovers nothing.
        reader = try cwal_child.spawn(listReader, .{ fixture.main, change, false, killed }, .{ .env = &.{
            .{ "CWAL_PAUSE", "standby-members" }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "r" },
            .{ "CWAL_MUTATE", mutation },
        } });
        try waitForFile(r_reached);
    }
    touch(a_go);
    try testing.expectEqual(if (killed) Outcome.killed else Outcome.finished, try cwal_child.outcome(&applier));
    if (held) try reader.?.send("g") else touch(r_go);
    try reader.?.finish();
    try expectStores(&holder, if (killed) change.before() else change.after());
    // The next applier applies the change again; every reader sees it.
    if (killed) try testing.expectEqual(Outcome.finished, blk: {
        var again = try spawnStandby(fixture.main, &.{});
        break :blk try cwal_child.outcome(&again);
    });
    try expectStores(&holder, change.after());
}

test "#651: a standby reader beside a dying applier's change of the store list sees one cut" {
    if (!cwal_set.available) return error.SkipZigTest;
    var failed: ?anyerror = null;
    for (std.enums.values(ListChange)) |change| for ([_]bool{ false, true }) |held| for ([_]bool{ true, false }) |killed| {
        readerBesideListChange(change, held, killed, "") catch |err| {
            std.debug.print("#651 {s}, held {}, killed {}: {s}\n", .{ @tagName(change), held, killed, @errorName(err) });
            failed = failed orelse err;
        };
    };
    if (failed) |err| return err;
}

test "#651 mutation: a standby reader that lists outside a cut follows the dead commit's list" {
    if (!cwal_set.available) return error.SkipZigTest;
    // At its open, and in the refresh of an open handle.
    for ([_]bool{ false, true }) |held| {
        const change: ListChange = if (held) .swap else .unbind;
        if (readerBesideListChange(change, held, true, "standby-list-raw")) |_| return error.MutationNotCaught else |err| {
            try testing.expectEqual(error.ChildFailed, err);
        }
    }
}

test "a dead applier's published commit is not finished: readers see the applied cut until redo applies it" {
    if (!cwal_set.available) return error.SkipZigTest;
    const a = testing.allocator;
    var fixture: fixtures.ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.source.bind("two");
    const bytes = try fixture.source.cut();
    defer a.free(bytes);

    // A reader holds the set, so no child recovers it alone. It opens
    // before the standby receives the bind: a reader's open applies a
    // received envelope when no applier holds the standby.
    var holder = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    defer holder.deinit();
    {
        var handle = try replication.Standby.open(a, fixture.main);
        defer handle.close();
        try handle.receive(bytes);
    }
    try testing.expectEqual(@as(i64, 1), try boundStores(&holder));
    // Each child opens the standby, which applies the received bind. The
    // first is killed in its commit after it published, before its window
    // closes. The second finds that dead commit when its own transaction
    // begins, and is killed before it commits the envelope again.
    try killStandbyAt(fixture.main, "phase2");
    try killStandbyAt(fixture.main, "standby-before_commit");
    // The dead commit is rolled back, not finished: the reader still sees
    // the applied cut, whose envelope `ReplShared.standby_applied_k` names.
    try testing.expectEqual(@as(i64, 1), try boundStores(&holder));

    // A reader's open redoes the envelope, with no applier holding the
    // standby: every reader then sees the bind.
    var reader = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    defer reader.deinit();
    try testing.expectEqual(@as(i64, 2), try boundStores(&reader));
    try testing.expectEqual(@as(i64, 2), try boundStores(&holder));
}

/// A dead applier's commit is rolled back by the next applier, which dies at
/// `point`. Readers that open then must see a cut, also if every handle was
/// closed first (`closed`). The commit also changes main's schema, which an
/// open reads outside any cut: it fails if main's header counts frames that
/// its WAL does not have.
fn dieInStandbyRollback(point: []const u8, closed: bool, mutation: []const u8) !void {
    const a = testing.allocator;
    var fixture: fixtures.ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.source.bind("two");
    {
        var db = try Database.open(fixture.source.main);
        defer db.deinit();
        try db.exec("create table t(x)");
    }
    const bytes = try fixture.source.cut();
    defer a.free(bytes);
    // As in the test before: the holder keeps every child from being alone.
    var holder = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    var holding = true;
    defer if (holding) holder.deinit();
    {
        var handle = try replication.Standby.open(a, fixture.main);
        defer handle.close();
        try handle.receive(bytes);
    }
    try killStandbyAt(fixture.main, "phase2");
    var child = try spawnStandby(fixture.main, &.{ .{ "CWAL_KILL", point }, .{ "CWAL_MUTATE", mutation } });
    try testing.expectEqual(Outcome.killed, try cwal_child.outcome(&child));

    const held = boundStores(&holder) catch |err| {
        std.debug.print("{s}: a handle open since before the commit cannot read: {s}\n", .{ point, @errorName(err) });
        return error.TestUnexpectedResult;
    };
    try testing.expectEqual(@as(i64, 1), held);
    if (closed) {
        holder.deinit();
        holding = false;
    }
    // This open rolls back again and applies the envelope.
    var reader = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    defer reader.deinit();
    try testing.expectEqual(@as(i64, 2), try boundStores(&reader));
    if (!closed) try testing.expectEqual(@as(i64, 2), try boundStores(&holder));
}

test "#305: an applier that dies at any step of a dead commit's rollback leaves a standby that opens" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "fence-publish-m0", "fence-header-m0", "fence-published-m0", "fence-truncated-m0" }) |point| {
        for ([_]bool{ false, true }) |closed| dieInStandbyRollback(point, closed, "") catch |err| {
            std.debug.print("#305 standby, {s}, closed {}: {s}\n", .{ point, closed, @errorName(err) });
            return err;
        };
    }
}

test "#305 mutation rollback-cut-first: a standby does not open after its applier died" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectError(error.SqliteError, dieInStandbyRollback("fence-truncated-m0", false, "rollback-cut-first"));
}

/// `boundStores` on a new read-only handle of `main`, from a thread.
fn openAndCount(main: [:0]const u8, out: *anyerror!i64) void {
    var reader = Database.openWithOptions(main, .{ .read_only = true }) catch |err| {
        std.debug.print("reader open: {s}\n", .{@errorName(err)});
        out.* = err;
        return;
    };
    defer reader.deinit();
    out.* = boundStores(&reader);
}

test "an applier that recovers alone keeps the gate through its redo: readers open after the redo" {
    if (!cwal_set.available) return error.SkipZigTest;
    const a = testing.allocator;
    var fixture: fixtures.ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.source.bind("two");
    const bytes = try fixture.source.cut();
    defer a.free(bytes);
    const reached = try std.fmt.allocPrintSentinel(a, "{s}/r.standby-after_bootstrap.reached", .{fixture.dir}, 0);
    defer a.free(reached);
    const go = try std.fmt.allocPrintSentinel(a, "{s}/r.standby-after_bootstrap.go", .{fixture.dir}, 0);
    defer a.free(go);

    {
        var handle = try replication.Standby.open(a, fixture.main);
        defer handle.close();
        try handle.receive(bytes);
    }
    // A child opens the standby, which applies the received bind, and is
    // killed in its commit after it published, before its window closes.
    try killStandbyAt(fixture.main, "phase2");
    // Another opens it alone, so its recovery keeps that commit, which the
    // apply record does not name; it pauses in redo before it applies the
    // bind again.
    var child = try spawnStandby(fixture.main, &.{
        .{ "CWAL_PAUSE", "standby-after_bootstrap" }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "r" },
    });
    defer child.kill();

    // A reader's open while the redo is paused waits for the gate, and
    // opens with the bind applied and recorded. (Without the gate it opened
    // at the record, without `two`, while main listed it.)
    try waitForFile(reached);
    var result: anyerror!i64 = error.Unexpected;
    const thread = std.Thread.spawn(.{}, openAndCount, .{ fixture.main, &result }) catch |err| {
        touch(go);
        return err;
    };
    // Time for the reader to reach the gate, or, without it, to open.
    os.sleepNs(300 * std.time.ns_per_ms);
    touch(go);
    thread.join();
    try child.finish();
    try testing.expectEqual(@as(i64, 2), try result);

    var reader = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    defer reader.deinit();
    try testing.expectEqual(@as(i64, 2), try boundStores(&reader));
}

test "a reader that finds itself alone after its recovery was busy recovers again: the applier died" {
    if (!cwal_set.available) return error.SkipZigTest;
    const a = testing.allocator;
    var fixture: fixtures.ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.source.bind("two");
    const bytes = try fixture.source.cut();
    defer a.free(bytes);
    const reached = try std.fmt.allocPrintSentinel(a, "{s}/r.standby-after_bootstrap.reached", .{fixture.dir}, 0);
    defer a.free(reached);
    const go = try std.fmt.allocPrintSentinel(a, "{s}/r.standby-after_bootstrap.go", .{fixture.dir}, 0);
    defer a.free(go);

    {
        var handle = try replication.Standby.open(a, fixture.main);
        defer handle.close();
        try handle.receive(bytes);
    }
    // A child opens the standby, which applies the received bind, and is
    // killed in its commit after it published, before its window closes.
    try killStandbyAt(fixture.main, "phase2");
    // Another opens it alone, so its recovery keeps that commit, which the
    // apply record does not name; it pauses in redo, holding the standby
    // and the gate, and is killed there.
    var child = try spawnStandby(fixture.main, &.{
        .{ "CWAL_PAUSE", "standby-after_bootstrap" }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "r" },
    });
    defer child.kill();

    // The reader's recovery finds the standby busy, and its open waits for
    // the gate. The applier dies: the reader is the only handle, and the
    // set holds the bind, which the apply record does not name. (It opened
    // there, without `two`, while main listed it.)
    try waitForFile(reached);
    var result: anyerror!i64 = error.Unexpected;
    const thread = std.Thread.spawn(.{}, openAndCount, .{ fixture.main, &result }) catch |err| {
        touch(go);
        return err;
    };
    // Time for the reader to find the standby busy and reach the gate.
    os.sleepNs(300 * std.time.ns_per_ms);
    child.kill();
    thread.join();
    try testing.expectEqual(@as(i64, 2), try result);

    var reader = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    defer reader.deinit();
    try testing.expectEqual(@as(i64, 2), try boundStores(&reader));
}

// ---------------------------------------------------------------------------
// Enable and disable (#359)
// ---------------------------------------------------------------------------

const SetPaths = struct {
    buffers: [4][std.fs.max_path_bytes]u8 = undefined,
    main: [:0]const u8 = undefined,
    store: [:0]const u8 = undefined,
    state_dir: [:0]const u8 = undefined,
    progress: [:0]const u8 = undefined,

    fn init(paths: *SetPaths, tmp: *std.testing.TmpDir) !void {
        paths.main = try testingDbPath(&paths.buffers[0], tmp.sub_path[0..], "main.zova");
        paths.store = try testingDbPath(&paths.buffers[1], tmp.sub_path[0..], "store.zova");
        paths.state_dir = try std.fmt.bufPrintSentinel(&paths.buffers[2], "{s}-repl", .{paths.main}, 0);
        paths.progress = try testingDbPath(&paths.buffers[3], tmp.sub_path[0..], "progress");
    }
};

/// A CWAL set of main and a vector store with three rows in `t`, closed,
/// with replication enabled when `enabled`.
fn createSet(paths: *const SetPaths, enabled: bool) !void {
    try zova.createVectorStore(paths.store);
    {
        var db = try Database.create(paths.main);
        defer db.deinit();
        try db.bindVectorStore(paths.store);
        try db.exec("create table t(x); insert into t values (1), (2), (3)");
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    }
    var db = try Database.open(paths.main);
    defer db.deinit();
    if (enabled) try db.enableReplication(.{});
}

fn rawVersions(path: [:0]const u8) ![2]u8 {
    const fd = try os.open(path, .{});
    defer os.close(fd);
    var bytes: [2]u8 = undefined;
    if (os.pread(fd, &bytes, 2, 18) != 2) return error.Read;
    return bytes;
}

fn exists(path: [:0]const u8) bool {
    return os.exists(path);
}

fn queryInt(db: *Database, sql: [:0]const u8) !i64 {
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

/// Every row of `pragma quick_check` (all attached members) is "ok".
fn expectQuickCheck(db: *Database) !void {
    var stmt = try db.sqlite_db.prepare("pragma quick_check");
    defer stmt.deinit();
    while (try stmt.step() == .row) try testing.expectEqualStrings("ok", stmt.columnText(0));
}

/// After a killed, power-lost or failed transition: a reader opens, or is
/// refused while the transition is unfinished; the next writer finishes or
/// undoes it; the set is then wholly enabled or wholly disabled (every
/// member's bytes 18/19 and WAL name, and the state directory), with its
/// data in main and the store, and the opposite transition works. Returns
/// whether it was enabled.
fn checkTransition(paths: *const SetPaths) !bool {
    if (Database.openWithOptions(paths.main, .{ .read_only = true })) |opened| {
        var reader = opened;
        reader.deinit();
    } else |err| try testing.expectEqual(error.CommitSetNeedsRepair, err);
    var enabled: bool = undefined;
    {
        var db = try Database.open(paths.main);
        defer db.deinit();
        enabled = db.replicationEnabled();
        try testing.expect(db.cwal_conn != null);
        try testing.expectEqual(@as(i64, 3), try queryInt(&db, "select count(*) from t"));
        try testing.expect(try db.hasVectorCollection("v"));
        var vector = try db.getVector(testing.allocator, "v", "a");
        defer vector.deinit(testing.allocator);
        try testing.expectEqualSlices(f32, &.{ 1, 2 }, vector.values.f32);
        try expectQuickCheck(&db);
    }
    const want: u8 = if (enabled) 3 else 2;
    for ([_][:0]const u8{ paths.main, paths.store }) |path| {
        try testing.expectEqual([2]u8{ want, want }, try rawVersions(path));
        // No WAL under the other layout's name.
        var wal_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const other = try std.fmt.bufPrintSentinel(&wal_buffer, "{s}{s}", .{ path, if (enabled) "-wal" else "-zwal" }, 0);
        try testing.expect(!exists(other));
    }
    try testing.expectEqual(enabled, exists(paths.state_dir));
    var db = try Database.open(paths.main);
    defer db.deinit();
    if (enabled) try db.disableReplication() else try db.enableReplication(.{});
    try db.exec("insert into t values (4)");
    try testing.expectEqual(!enabled, db.replicationEnabled());
    return enabled;
}

/// `sweepTransitionRound` once per power-loss round (`cwal.PowerLossRounds`).
fn sweepTransition(enable: bool, power_loss: bool) !Stats {
    var stats: Stats = .{};
    var rounds: cwal.PowerLossRounds = .init(power_loss, "");
    while (rounds.next()) |_| stats.merge(try sweepTransitionRound(enable, power_loss));
    return stats;
}

/// Kill an enable or a disable at every event in turn until one finishes,
/// with the power-loss model on when `power_loss`.
fn sweepTransitionRound(enable: bool, power_loss: bool) !Stats {
    var stats: Stats = .{};
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var outcomes: cwal.PowerLossOutcomes = .init(at);
        while (outcomes.next()) {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            var paths: SetPaths = .{};
            try paths.init(&tmp);
            try createSet(&paths, !enable);
            const job: Job = .{ .kind = if (enable) .enable else .disable, .main = paths.main };
            var at_buffer: [24]u8 = undefined;
            var seed_buffer: [24]u8 = undefined;
            const seed = try std.fmt.bufPrintSentinel(&seed_buffer, "{d}", .{at}, 0);
            const env: []const [2][:0]const u8 = if (power_loss)
                &.{ try crashAtEnv(&at_buffer, at), .{ "CWAL_POWERLOSS", "1" }, .{ "CWAL_SEED", seed } }
            else
                &.{try crashAtEnv(&at_buffer, at)};
            const outcome = runChild(env, &job);
            if (outcome == .failed) return error.ChildFailed;
            const enabled = checkTransition(&paths) catch |err| {
                std.debug.print("{s}{s} at event {d}: {s}\n", .{ if (enable) "enable" else "disable", if (power_loss) ", power loss" else " killed", at, @errorName(err) });
                return err;
            };
            if (outcome == .finished) try testing.expectEqual(enable, enabled);
            // `at_start`: the transition was undone (enable) or not reached
            // (disable); `advanced`: it is done.
            stats.add(outcome, @intFromBool(enabled == enable), 0);
            if (outcome == .finished) return stats;
        }
    }
    return error.SweepTooLong;
}

test "an enable and a disable killed at every event leave the set wholly enabled or wholly disabled" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ true, false }) |enable| {
        const stats = try sweepTransition(enable, false);
        try testing.expect(stats.at_start > 0 and stats.advanced > 0);
    }
}

test "A2: power loss at every event of an enable and a disable leaves the set wholly enabled or wholly disabled" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ true, false }) |enable| {
        const stats = try sweepTransition(enable, true);
        std.debug.print("{s}, power loss: {d} runs, {d} killed, {d} not done, {d} done\n", .{ if (enable) "enable" else "disable", stats.runs, stats.killed, stats.at_start, stats.advanced });
        try testing.expect(stats.killed > 0 and stats.at_start > 0 and stats.advanced > 0);
    }
}

/// Every durable write and sync of an enable or a disable: the commits and
/// checkpoints (SQLite's), bytes 18/19 and the state file (raw-file-*), the
/// WAL renames, the state directory's creation and removal and the state
/// file's rename (raw-dir-op), and every directory sync (raw-dir-sync).
const transition_fail_tags = "write-wal,write-db,sync-wal,sync-db,truncate,raw-file-create,raw-file-write,raw-file-sync,raw-dir-op,raw-dir-sync";

test "A2: ENOSPC or EIO at each write or sync of an enable and a disable leaves the set wholly enabled or wholly disabled, and the retry works" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ true, false }) |enable| {
        for ([_]bool{ true, false }) |full| {
            var faults: usize = 0;
            var n: u64 = 1;
            while (n <= max_runs) : (n += 1) {
                var tmp = testing.tmpDir(.{});
                defer tmp.cleanup();
                var paths: SetPaths = .{};
                try paths.init(&tmp);
                try createSet(&paths, !enable);
                const job: Job = .{ .kind = if (enable) .enable else .disable, .main = paths.main, .progress = paths.progress };
                var n_buffer: [24]u8 = undefined;
                const env = [_][2][:0]const u8{
                    .{ "CWAL_FAIL_TAG", transition_fail_tags },
                    .{ "CWAL_FAIL_AT", try std.fmt.bufPrintSentinel(&n_buffer, "{d}", .{n}, 0) },
                    .{ "CWAL_FAIL_KIND", if (full) "full" else "io" },
                };
                try testing.expectEqual(Outcome.finished, runChild(&env, &job));
                const reported = try Reported.read(paths.progress);
                // The retry: `checkTransition` runs the failed transition
                // again when the set is where it started.
                const enabled = checkTransition(&paths) catch |err| {
                    std.debug.print("{s} with {s} at operation {d}: {s}\n", .{ if (enable) "enable" else "disable", if (full) "ENOSPC" else "EIO", n, @errorName(err) });
                    return err;
                };
                if (reported.failures == 0) {
                    try testing.expectEqual(enable, enabled);
                    break;
                }
                faults += 1;
            } else return error.SweepTooLong;
            std.debug.print("{s}, {s}: {d} failed operations\n", .{ if (enable) "enable" else "disable", if (full) "ENOSPC" else "EIO", faults });
            try testing.expect(faults > 0);
        }
    }
}

test "an enable and a disable killed at each named step" {
    if (!cwal_set.available) return error.SkipZigTest;
    // The enable's first node-state write (role `enabling`) and the
    // disable's (role `disabling`), killed before and after its rename
    // (#402), then each named step. An enable killed anywhere before its
    // last node-state write (role `enabled`) is undone; a disable killed
    // before its first rename stays enabled, and after it is completed.
    const points = [_]struct { [:0]const u8, bool, bool }{
        .{ "node-state-written", true, false },            .{ "node-state-renamed", true, false },
        .{ "repl_enable_switch", true, false },            .{ "repl_enable_checkpoints", true, false },
        .{ "repl_enable_protect_store", true, false },     .{ "repl_enable_protect_main", true, false },
        .{ "repl_enable_state", true, false },             .{ "node-state-written", false, true },
        .{ "node-state-renamed", false, false },           .{ "repl_disable_role", false, false },
        .{ "repl_disable_state", false, false },           .{ "repl_disable_checkpoints", false, false },
        .{ "repl_disable_unprotect_store", false, false }, .{ "repl_disable_unprotect_main", false, false },
    };
    for (points) |p| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var paths: SetPaths = .{};
        try paths.init(&tmp);
        try createSet(&paths, !p[1]);
        const job: Job = .{ .kind = if (p[1]) .enable else .disable, .main = paths.main };
        try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", p[0] }}, &job));
        const enabled = checkTransition(&paths) catch |err| {
            std.debug.print("{s} killed at {s}: {s}\n", .{ if (p[1]) "enable" else "disable", p[0], @errorName(err) });
            return err;
        };
        try testing.expectEqual(p[2], enabled);
    }
}

/// Kill an enable's reopen at each store of the state that starts the
/// streams, before and after its sync. The next writer open starts every
/// stream that is missing: a member left without one would be changed
/// outside the history for good, since only a history without any stream
/// is started (#416). Returns the kills.
fn sweepStart(mutation: [:0]const u8) !usize {
    var kills: usize = 0;
    for ([_][]const u8{ "repl-state_written", "repl-state_synced" }) |point| {
        var n: u64 = 1;
        while (n <= max_runs) : (n += 1) {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            var paths: SetPaths = .{};
            try paths.init(&tmp);
            try createSet(&paths, false);
            const job: Job = .{ .kind = .enable, .main = paths.main };
            var point_buffer: [40]u8 = undefined;
            const at = try std.fmt.bufPrintSentinel(&point_buffer, "{s}:{d}", .{ point, n }, 0);
            const outcome = runChild(&.{ .{ "CWAL_KILL", at }, .{ "CWAL_MUTATE", mutation } }, &job);
            if (outcome == .failed) return error.ChildFailed;
            var db = try Database.open(paths.main);
            defer db.deinit();
            const state = try source_fx.loadState(paths.main);
            for (0..2) |slot| {
                if (state.members[slot].status != .streaming) {
                    if (mutation.len == 0) std.debug.print("start killed at {s}: slot {d} has no stream\n", .{ at, slot });
                    return error.MemberNotStarted;
                }
            }
            try testing.expect(state.invalidation == null);
            try db.putVector("v", "b", .{ .f32 = &.{ 3, 4 } });
            try testing.expectEqual(@as(u64, 1), try history_fx.cut(&db));
            if (outcome == .finished) break;
            kills += 1;
        } else return error.SweepTooLong;
    }
    return kills;
}

test "#416 enable: killed at each state store that starts the streams, every member has one after the next open" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expect(try sweepStart("") > 0);
    try testing.expectError(error.MemberNotStarted, sweepStart("repl-start-each"));
}

/// An enable interrupted inside the state file's creation, before its
/// commit point (#369 A2): killed after the directory's creation, killed
/// before the file's first write reached it, power lost after the write
/// with the write still unsynced (several seeds), and ENOSPC creating the
/// file.
const CreateCase = struct { name: []const u8, env: []const [2][:0]const u8, power_loss: bool = false };
const create_cases = [_]CreateCase{
    .{ .name = "killed after mkdir", .env = &.{.{ "CWAL_KILL", "repl-state-dir-created" }} },
    .{ .name = "killed during the write", .env = &.{.{ "CWAL_KILL", "repl-state-file-created" }} },
    .{ .name = "power loss at the write", .env = &.{.{ "CWAL_KILL", "repl-state-file-written" }}, .power_loss = true },
    // The second file create: the first is the node state's (#402).
    .{ .name = "ENOSPC creating the file", .env = &.{ .{ "CWAL_FAIL_TAG", "raw-file-create" }, .{ "CWAL_FAIL_AT", "2" }, .{ "CWAL_FAIL_KIND", "full" } } },
};
const create_seeds = 24;

/// `runCreateCaseRound` once per power-loss round (`cwal.PowerLossRounds`).
fn runCreateCase(case: CreateCase, mutation: [:0]const u8, parent_mutation: []const u8) !void {
    var rounds: cwal.PowerLossRounds = .init(case.power_loss, mutation);
    while (rounds.next()) |_| try runCreateCaseRound(case, mutation, parent_mutation);
}

/// Run `case` (each seed of a power-loss case) on a disabled set, with
/// `mutation` in the child and `parent_mutation` here: the set opens, the
/// enable is rolled back wholly with the data and protection unchanged,
/// and the retried enable works (`checkTransition`).
fn runCreateCaseRound(case: CreateCase, mutation: [:0]const u8, parent_mutation: []const u8) !void {
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    const seeds: u64 = if (case.power_loss) create_seeds else 1;
    var seed: u64 = 1;
    while (seed <= seeds) : (seed += 1) {
        var outcomes: cwal.PowerLossOutcomes = .init(seed);
        // One crash point: its outcomes with the first seed only.
        if (seed > 1) outcomes.active = false;
        while (outcomes.next()) {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            var paths: SetPaths = .{};
            try paths.init(&tmp);
            try createSet(&paths, false);
            const job: Job = .{ .kind = .enable, .main = paths.main, .progress = paths.progress };
            var env_buffer: [6][2][:0]const u8 = undefined;
            var n: usize = 0;
            for (case.env) |kv| {
                env_buffer[n] = kv;
                n += 1;
            }
            var seed_buffer: [24]u8 = undefined;
            if (case.power_loss) {
                env_buffer[n] = .{ "CWAL_POWERLOSS", "1" };
                env_buffer[n + 1] = .{ "CWAL_SEED", try std.fmt.bufPrintSentinel(&seed_buffer, "{d}", .{seed}, 0) };
                n += 2;
            }
            env_buffer[n] = .{ "CWAL_MUTATE", mutation };
            n += 1;
            const outcome = runChild(env_buffer[0..n], &job);
            if (outcome == .failed) return error.ChildFailed;
            if (outcome == .finished) try testing.expect((try Reported.read(paths.progress)).failures > 0);
            cwal.fault.mutate = parent_mutation;
            // Rolled back: `checkTransition` enables again (the retry).
            try testing.expect(!try checkTransition(&paths));
            cwal.fault.mutate = saved;
        }
    }
}

test "A2: an enable interrupted inside the state file's creation rolls back, and the retry works" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (create_cases) |case| runCreateCase(case, "", "") catch |err| {
        std.debug.print("state file creation, {s}: {s}\n", .{ case.name, @errorName(err) });
        return err;
    };
}

test "A2 mutations: an in-place state file, or an open that needs the state file, are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    // The in-place create leaves `state` empty or torn: the cases that
    // reach the file catch it. An open that fails without the state file
    // (in every process) leaves no handle able to open the set: every case
    // catches it.
    const mutations = [_]struct { [:0]const u8, []const bool }{
        .{ "repl-state-in-place-create", &.{ false, true, true, false } },
        .{ "repl-source-needs-state", &.{ true, true, true, true } },
    };
    for (mutations) |m| {
        for (create_cases, m[1]) |case, caught| {
            const result = runCreateCase(case, m[0], m[0]);
            if (caught) {
                if (result) |_| {
                    std.debug.print("mutation {s} not caught: {s}\n", .{ m[0], case.name });
                    return error.MutationNotCaught;
                } else |_| {}
            } else try result;
        }
    }
}

/// Power lost at main's WAL rename, before its directory's sync: in an
/// enable, the third directory sync (the node state's, the store's, then
/// main's protect); in a disable, the fourth (the node state's, the state
/// directory's removal, then the store's and main's unprotect). Each was
/// confirmed by the WAL's name at the crash: some seeds keep the rename.
/// The TRUNCATE checkpoint before it did not
/// sync the WAL, so without the WAL's sync before the rename a crash can
/// keep the rename and lose the truncation (#369 A2). An enable writes no
/// page of main (#402), so its job commits a table first, leaving frames for
/// the checkpoint to truncate; a replicated set's
/// WAL is already empty when a disable checkpoints it, so the disable case
/// guards the window without reaching that state.
const WalRenameCase = struct { name: []const u8, enable: bool, at: [:0]const u8 };
const wal_rename_cases = [_]WalRenameCase{
    .{ .name = "enable, main's protect", .enable = true, .at = "3" },
    .{ .name = "disable, main's unprotect", .enable = false, .at = "4" },
};
const wal_rename_seeds = 8;

/// `runWalRenameCaseRound` once per power-loss round (`cwal.PowerLossRounds`).
fn runWalRenameCase(case: WalRenameCase, mutation: [:0]const u8) !void {
    var rounds: cwal.PowerLossRounds = .init(true, mutation);
    while (rounds.next()) |_| try runWalRenameCaseRound(case, mutation);
}

/// Run `case` for each seed with `mutation` in the child: the set opens,
/// is wholly enabled or disabled with its data, and the opposite transition
/// works (`checkTransition`).
fn runWalRenameCaseRound(case: WalRenameCase, mutation: [:0]const u8) !void {
    var seed: u64 = 1;
    while (seed <= wal_rename_seeds) : (seed += 1) {
        var outcomes: cwal.PowerLossOutcomes = .init(seed);
        // One crash point: its outcomes with the first seed only.
        if (seed > 1) outcomes.active = false;
        while (outcomes.next()) {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            var paths: SetPaths = .{};
            try paths.init(&tmp);
            try createSet(&paths, !case.enable);
            const job: Job = .{ .kind = if (case.enable) .enable else .disable, .main = paths.main, .write_first = case.enable };
            var seed_buffer: [24]u8 = undefined;
            const env = [_][2][:0]const u8{
                .{ "CWAL_CRASH_TAG", "raw-dir-sync" },
                .{ "CWAL_CRASH_AT", case.at },
                .{ "CWAL_POWERLOSS", "1" },
                .{ "CWAL_SEED", try std.fmt.bufPrintSentinel(&seed_buffer, "{d}", .{seed}, 0) },
                .{ "CWAL_MUTATE", mutation },
            };
            try testing.expectEqual(Outcome.killed, runChild(&env, &job));
            _ = try checkTransition(&paths);
        }
    }
}

test "A2: power lost at a WAL's rename in protect or unprotect never brings checkpointed frames back" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (wal_rename_cases) |case| runWalRenameCase(case, "") catch |err| {
        std.debug.print("WAL rename, {s}: {s}\n", .{ case.name, @errorName(err) });
        return err;
    };
}

test "A2 mutation: a WAL renamed without its sync is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    // The enable case only: see `wal_rename_cases`.
    const case = wal_rename_cases[0];
    if (runWalRenameCase(case, "protect-no-wal-sync")) |_| {
        std.debug.print("mutation protect-no-wal-sync not caught: {s}\n", .{case.name});
        return error.MutationNotCaught;
    } else |_| {}
}

/// `runDisableSyncSweepRound` once per power-loss round
/// (`cwal.PowerLossRounds`); returns the power-lost runs of all rounds.
fn runDisableSyncSweep(mutation: [:0]const u8) !usize {
    var killed: usize = 0;
    var rounds: cwal.PowerLossRounds = .init(true, mutation);
    while (rounds.next()) |_| killed += try runDisableSyncSweepRound(mutation);
    return killed;
}

/// #527: power lost at each file sync of a disable whose main WAL holds
/// frames when the disable checkpoints it (the job commits a table first).
/// The TRUNCATE checkpoint does not sync the hidden WAL's truncation. If
/// `unprotect` made the plain header durable before syncing the hidden
/// WAL, a power loss between the two brought the checkpointed frames back
/// beside a plain header, which names `-wal`: nothing checkpointed them
/// again and every open refused the set (`CommitSetNeedsRepair`). With the
/// WAL synced first, every cut leaves a set the next open finishes. Runs
/// each seed until the disable finishes; returns the number of power-lost
/// runs.
fn runDisableSyncSweepRound(mutation: [:0]const u8) !usize {
    var killed: usize = 0;
    var seed: u64 = 1;
    while (seed <= wal_rename_seeds) : (seed += 1) {
        var at: u64 = 1;
        events: while (at <= max_runs) : (at += 1) {
            var outcomes: cwal.PowerLossOutcomes = .init(at);
            // The outcomes of each sync with the first seed only.
            if (seed > 1) outcomes.active = false;
            while (outcomes.next()) {
                var tmp = testing.tmpDir(.{});
                defer tmp.cleanup();
                var paths: SetPaths = .{};
                try paths.init(&tmp);
                try createSet(&paths, true);
                const job: Job = .{ .kind = .disable, .main = paths.main, .write_first = true };
                var at_buffer: [24]u8 = undefined;
                var seed_buffer: [24]u8 = undefined;
                const env = [_][2][:0]const u8{
                    .{ "CWAL_CRASH_TAG", "raw-file-sync" },
                    .{ "CWAL_CRASH_AT", try std.fmt.bufPrintSentinel(&at_buffer, "{d}", .{at}, 0) },
                    .{ "CWAL_POWERLOSS", "1" },
                    .{ "CWAL_SEED", try std.fmt.bufPrintSentinel(&seed_buffer, "{d}", .{seed}, 0) },
                    .{ "CWAL_MUTATE", mutation },
                };
                const outcome = runChild(&env, &job);
                if (outcome == .failed) return error.ChildFailed;
                _ = checkTransition(&paths) catch |err| {
                    std.debug.print("disable with frames, power loss at file sync {d}, seed {d}: {s}\n", .{ at, seed, @errorName(err) });
                    return err;
                };
                if (outcome == .finished) break :events;
                killed += 1;
            }
        } else return error.SweepTooLong;
    }
    return killed;
}

test "A2: power lost at each file sync of a disable whose WALs held frames leaves a set the next open finishes (#527)" {
    if (!cwal_set.available) return error.SkipZigTest;
    const killed = try runDisableSyncSweep("");
    std.debug.print("disable with frames, power loss at each file sync: {d} runs killed\n", .{killed});
    try testing.expect(killed > 0);
}

test "A2 mutation: an unprotect that writes the header before it syncs the WAL is caught (#527)" {
    if (!cwal_set.available) return error.SkipZigTest;
    if (runDisableSyncSweep("unprotect-header-first")) |_| {
        std.debug.print("mutation unprotect-header-first not caught\n", .{});
        return error.MutationNotCaught;
    } else |_| {}
}

// ---------------------------------------------------------------------------
// Source copy, cut and invalidation (Gate A A1 and A2: #360, #361)
// ---------------------------------------------------------------------------

/// Transactions (each with a TRUNCATE checkpoint and a cut) of a
/// `source_cut` run.
const source_rounds = 3;

/// The named steps of the source (src/cwal/repl_state.zig `crashPoint`).
/// Every one is also a `CWAL_CRASH_AT` event.
const copy_cut_points = [_][:0]const u8{
    "repl-copy-appended", "repl-archive_synced", "repl-state-write", "repl-state_written",
    "repl-state_synced",  "repl-cut-appended",   "repl-cut-synced",  "repl-cut-counted",
};
const invalidation_points = [_][:0]const u8{ "repl-invalidate", "repl-state-write", "repl-state_written", "repl-state_synced" };

/// A source of main and vector store `vec`, with one cut (k 1) taken.
const CutRun = struct {
    /// `source_cut`, or `source_auto_truncate` (#590).
    kind: @FieldType(Job, "kind"),
    tmp: testing.TmpDir,
    set: history_fx.Set = .{},
    progress_buffer: [std.fs.max_path_bytes]u8 = undefined,
    progress: [:0]const u8 = undefined,

    /// `kind` is a parameter: callers start from an undefined `CutRun`.
    fn init(run: *CutRun, kind: @FieldType(Job, "kind")) !void {
        run.* = .{ .kind = kind, .tmp = testing.tmpDir(.{}) };
        errdefer run.tmp.cleanup();
        try run.set.create(&run.tmp, true);
        run.progress = try testingDbPath(&run.progress_buffer, run.tmp.sub_path[0..], "progress");
        var db = try history_fx.open(run.set.main);
        defer db.deinit();
        try history_fx.a3Txn(&db, 2, 0);
        try testing.expectEqual(@as(u64, 1), try history_fx.cut(&db));
    }

    fn deinit(run: *CutRun) void {
        run.tmp.cleanup();
    }

    fn job(run: *const CutRun) Job {
        return .{ .kind = run.kind, .main = run.set.main, .progress = run.progress };
    }

    /// After a killed (or finished) run: the history is never invalidated
    /// by a kill; every envelope the run reported cut is durable (P-S1);
    /// one more cut continues it; each envelope from 1 is an atomic state
    /// of both members (integrity_check, every row with its vector); and
    /// the replayed images are the checkpointed files. Returns the
    /// recovered `durable_k`.
    fn check(run: *CutRun) !u64 {
        const reported = try Reported.read(run.progress);
        var db = try history_fx.open(run.set.main);
        defer db.deinit();
        try testing.expect(!(try db.replicationStatus(testing.allocator)).invalidated);
        const position = try db.historyPosition();
        try testing.expect(position.k >= @max(reported.cut, 1));
        try testing.expect(position.k <= 1 + source_rounds);
        try history_fx.a3Txn(&db, 1, 0);
        const last = try history_fx.cut(&db);
        try testing.expectEqual(position.k + 1, last);
        var images: history_fx.Images = .{};
        defer images.deinit();
        var rows: u64 = 0;
        var k: u64 = 1;
        while (k <= last) : (k += 1) {
            const bytes = try db.readEnvelope(testing.allocator, position.history_id, k);
            defer testing.allocator.free(bytes);
            _ = try images.apply(bytes, k);
            const at = try history_fx.a3CheckCut(&images, run.tmp.sub_path[0..]);
            try testing.expect(at >= rows);
            rows = at;
        }
        try testing.expectEqual(@as(i64, @intCast(rows)), try queryInt(&db, "select count(*) from t"));
        for ((try db.checkpoint(.truncate)).members()) |m| try testing.expect(!m.busy);
        try images.expectMatches(0, run.set.main);
        try images.expectMatches(1, run.set.store);
        for (run.set.extra, 2..) |path, slot| try images.expectMatches(slot, path);
        return position.k;
    }
};

test "a source copy and cut killed at every event keeps every counted envelope, never invalidates, and continues" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stats: Stats = .{};
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var run: CutRun = undefined;
        try run.init(.source_cut);
        defer run.deinit();
        const job = run.job();
        var at_buffer: [24]u8 = undefined;
        const outcome = runChild(&.{try crashAtEnv(&at_buffer, at)}, &job);
        if (outcome == .failed) return error.ChildFailed;
        const k = run.check() catch |err| {
            std.debug.print("source cut: crash at event {d}: {s}\n", .{ at, @errorName(err) });
            return err;
        };
        if (outcome == .finished) try testing.expectEqual(@as(u64, 1 + source_rounds), k);
        stats.add(outcome, k, 1);
        if (outcome == .finished) break;
    } else return error.SweepTooLong;
    std.debug.print("source copy and cut: {d} runs, {d} killed, {d} at k 1, {d} later\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced });
    try testing.expect(stats.killed > 0 and stats.at_start > 0 and stats.advanced > 0);
}

// ---------------------------------------------------------------------------
// #590: a writer's automatic TRUNCATE checkpoints on a source
// ---------------------------------------------------------------------------

/// Cuts in a `source_auto_truncate` run, and transactions before each.
/// Small: every event of the run is a sweep's run, on every CI half.
const auto_truncate_rounds = 2;
const auto_truncate_txns = 2;

/// A `source_auto_truncate` run (`CutRun`): the writer's begins escalate
/// to TRUNCATE checkpoints, which copy the WAL into the history, seal it
/// and empty the WAL (`Conn.autoCheckpoint`).
const AutoTruncateScenario = struct {
    run: CutRun,

    fn init(s: *AutoTruncateScenario, _: anytype) !void {
        try s.run.init(.source_auto_truncate);
    }
    fn deinit(s: *AutoTruncateScenario) void {
        s.run.deinit();
    }
    fn job(s: *const AutoTruncateScenario) Job {
        return s.run.job();
    }
    /// `CutRun.check`; a complete run cut every round and restarted the
    /// WAL with at least one escalated TRUNCATE. Returns whether the run
    /// cut past k 1.
    fn check(s: *AutoTruncateScenario, _: anytype, complete: bool) !bool {
        const k = try s.run.check();
        if (complete) {
            try testing.expectEqual(@as(u64, 1 + auto_truncate_rounds), k);
            try testing.expect((try Reported.read(s.run.progress)).truncated > 0);
        }
        return k > 1;
    }
};

/// Kill (or with `power_loss`, power loss at) every event of a
/// `source_auto_truncate` run in turn until one finishes, once per
/// power-loss round.
fn sweepAutoTruncate(comptime label: []const u8, power_loss: bool) !Stats {
    var stats: Stats = .{};
    var rounds: cwal.PowerLossRounds = .init(power_loss, "");
    while (rounds.next()) |_| {
        var at: u64 = 1;
        while (at <= max_runs) : (at += 1) {
            var scenario: AutoTruncateScenario = undefined;
            try scenario.init({});
            defer scenario.deinit();
            const job = scenario.job();
            var at_buffer: [24]u8 = undefined;
            var seed_buffer: [24]u8 = undefined;
            const seed = try std.fmt.bufPrintSentinel(&seed_buffer, "{d}", .{at}, 0);
            const env: []const [2][:0]const u8 = if (power_loss)
                &.{ try crashAtEnv(&at_buffer, at), .{ "CWAL_POWERLOSS", "1" }, .{ "CWAL_SEED", seed } }
            else
                &.{try crashAtEnv(&at_buffer, at)};
            const outcome = runChild(env, &job);
            if (outcome == .failed) return error.ChildFailed;
            const advanced = scenario.check({}, outcome == .finished) catch |err| {
                std.debug.print(label ++ ": crash at event {d}: {s}\n", .{ at, @errorName(err) });
                return err;
            };
            stats.add(outcome, @intFromBool(advanced), 0);
            if (outcome == .finished) break;
        } else return error.SweepTooLong;
    }
    return stats;
}

test "#590: a source whose writer escalates to TRUNCATE checkpoints, killed at every event, keeps every counted envelope and continues" {
    if (!cwal_set.available) return error.SkipZigTest;
    const stats = try sweepAutoTruncate("automatic TRUNCATE, kills", false);
    std.debug.print("automatic TRUNCATE, kills: {d} runs, {d} killed, {d} at k 1, {d} later\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced });
    try testing.expect(stats.killed > 0 and stats.at_start > 0 and stats.advanced > 0);
}

/// The WAL, database-file, archive and cut-log operations of an
/// automatic TRUNCATE checkpoint and the cuts around it.
const auto_truncate_fail_tags = "write-wal,sync-wal,truncate,write-db,sync-db," ++ cellTags("archive") ++ "," ++ cellTags("segment");

test "#590 A2: ENOSPC or EIO at each WAL, database, archive or cut-log operation of a source whose writer escalates to TRUNCATE checkpoints recovers, and the source cuts again" {
    if (!cwal_set.available) return error.SkipZigTest;
    const faults = try sweepCellFailures(AutoTruncateScenario, {}, "automatic TRUNCATE", auto_truncate_fail_tags);
    std.debug.print("automatic TRUNCATE: {d} failed operations (ENOSPC and EIO)\n", .{faults});
    try testing.expect(faults > 0);
}

test "#590 A2: power loss at every event of a source whose writer escalates to TRUNCATE checkpoints keeps every counted envelope and continues" {
    if (!cwal_set.available) return error.SkipZigTest;
    const stats = try sweepAutoTruncate("automatic TRUNCATE, power loss", true);
    std.debug.print("automatic TRUNCATE, power loss: {d} runs, {d} killed, {d} at k 1, {d} later\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced });
    try testing.expect(stats.killed > 0 and stats.at_start > 0 and stats.advanced > 0);
}

test "#590 mutation no-auto-truncate: a source's WAL grows past the bound, and a run escalates nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    {
        defer cwal.fault.mutate = "";
        cwal.fault.mutate = "no-auto-truncate";
        const peak = try growth_fx.sourceCutEvery10Peak();
        std.debug.print("no-auto-truncate: WAL peak {d} KiB, bound {d} KiB\n", .{ peak / 1024, growth_fx.wal_bound / 1024 });
        try testing.expect(peak > growth_fx.wal_bound);
    }
    var scenario: AutoTruncateScenario = undefined;
    try scenario.init({});
    defer scenario.deinit();
    const job = scenario.job();
    try testing.expectEqual(Outcome.finished, runChild(&.{.{ "CWAL_MUTATE", "no-auto-truncate" }}, &job));
    if (scenario.check({}, true)) |_| return error.MutationNotCaught else |_| {}
}

/// A source of main alone (an archive, no store); the child does the rest
/// (`Job.invalidate`).
const InvalidationRun = struct {
    tmp: testing.TmpDir,
    set: source_fx.Set = .{},
    progress_buffer: [std.fs.max_path_bytes]u8 = undefined,
    progress: [:0]const u8 = undefined,

    fn init(run: *InvalidationRun) !void {
        run.* = .{ .tmp = testing.tmpDir(.{}) };
        errdefer run.tmp.cleanup();
        try run.set.create(&run.tmp);
        errdefer run.set.deinit();
        run.progress = try testingDbPath(&run.progress_buffer, run.tmp.sub_path[0..], "progress");
    }

    fn deinit(run: *InvalidationRun) void {
        run.set.deinit();
        run.tmp.cleanup();
    }

    fn job(run: *const InvalidationRun) Job {
        return .{ .kind = .source_invalidate, .main = run.set.main, .progress = run.progress };
    }

    /// After a killed, power-lost or failed run: an invalidation the run
    /// acted on (the WAL released) is durable; the history accounts for
    /// main's WAL (invalidated with reason copy_lag, or its archive
    /// replays to main's file, so no frame was given up without a
    /// record); status reports what the state holds; and the set goes on.
    /// Returns whether the history is invalidated.
    fn check(run: *InvalidationRun) !bool {
        const reported = try Reported.read(run.progress);
        var db = try source_fx.open(run.set.main);
        defer db.deinit();
        if (reported.invalidated) try testing.expect((try source_fx.loadState(run.set.main)).invalidation != null);
        try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
        try testing.expect(try source_fx.historyAccounted(&run.set));
        const state = try source_fx.loadState(run.set.main);
        const status = try db.replicationStatus(testing.allocator);
        try testing.expectEqual(state.invalidation != null, status.invalidated);
        if (state.invalidation) |inval| {
            try testing.expectEqual(@import("cwal/repl_state.zig").InvalidationReason.copy_lag, inval.reason);
            try testing.expectEqual(Database.ReplicationInvalidationReason.copy_lag, status.invalidation_reason);
        }
        try source_fx.insertRows(&db, 200, 2);
        try testing.expect(!(try db.checkpoint(.truncate)).members()[0].busy);
        try testing.expect(try source_fx.historyAccounted(&run.set));
        return state.invalidation != null;
    }
};

/// `sweepInvalidationRound` once per power-loss round (`cwal.PowerLossRounds`).
fn sweepInvalidation(comptime label: []const u8, power_loss: bool) !Stats {
    var stats: Stats = .{};
    var rounds: cwal.PowerLossRounds = .init(power_loss, "");
    while (rounds.next()) |_| stats.merge(try sweepInvalidationRound(label, power_loss));
    return stats;
}

/// Kill an invalidation run at every event in turn until one finishes,
/// with the power-loss model on when `power_loss`. Returns the runs.
fn sweepInvalidationRound(comptime label: []const u8, power_loss: bool) !Stats {
    var stats: Stats = .{};
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var outcomes: cwal.PowerLossOutcomes = .init(at);
        while (outcomes.next()) {
            var run: InvalidationRun = undefined;
            try run.init();
            defer run.deinit();
            const job = run.job();
            var at_buffer: [24]u8 = undefined;
            var seed_buffer: [24]u8 = undefined;
            const seed = try std.fmt.bufPrintSentinel(&seed_buffer, "{d}", .{at}, 0);
            const env: []const [2][:0]const u8 = if (power_loss)
                &.{ try crashAtEnv(&at_buffer, at), .{ "CWAL_POWERLOSS", "1" }, .{ "CWAL_SEED", seed } }
            else
                &.{try crashAtEnv(&at_buffer, at)};
            const outcome = runChild(env, &job);
            if (outcome == .failed) return error.ChildFailed;
            const invalidated = run.check() catch |err| {
                std.debug.print(label ++ ": crash at event {d}: {s}\n", .{ at, @errorName(err) });
                return err;
            };
            if (outcome == .finished) try testing.expect(invalidated);
            // `at_start`: not invalidated; `advanced`: invalidated.
            stats.add(outcome, @intFromBool(invalidated), 0);
            if (outcome == .finished) return stats;
        }
    }
    return error.SweepTooLong;
}

const retain_rounds = 3;
const retention_points = [_][:0]const u8{ "repl-cut-counted", "repl-retain-stored", "repl-retain-unlinked" };

/// A source of main and vector store `vec` with cut 1 taken, which
/// standbys "a" and "b" acknowledged; the child does the rest
/// (`Job.retain`).
const RetainRun = struct {
    tmp: testing.TmpDir,
    set: history_fx.Set = .{},
    progress_buffer: [std.fs.max_path_bytes]u8 = undefined,
    progress: [:0]const u8 = undefined,

    fn init(run: *RetainRun) !void {
        run.* = .{ .tmp = testing.tmpDir(.{}) };
        errdefer run.tmp.cleanup();
        try run.set.create(&run.tmp, true);
        run.progress = try testingDbPath(&run.progress_buffer, run.tmp.sub_path[0..], "progress");
        var db = try history_fx.open(run.set.main);
        defer db.deinit();
        try history_fx.a3Txn(&db, 2, 0);
        try testing.expectEqual(@as(u64, 1), try history_fx.cut(&db));
        const one: replication.Position = .{ .history_id = (try db.historyPosition()).history_id, .k = 1 };
        try db.acknowledge("a", one, one);
        try db.acknowledge("b", one, one);
    }

    fn deinit(run: *RetainRun) void {
        run.tmp.cleanup();
    }

    fn job(run: *const RetainRun) Job {
        return .{ .kind = .source_retain, .main = run.set.main, .progress = run.progress };
    }

    /// After a killed (or finished) run: the history is valid; every
    /// acknowledgement the run reported is durable, and so is a forget or
    /// expiry it reported; no unexpired standby needs an envelope before
    /// `first_k` (nothing it needs was reclaimed); every envelope from
    /// `first_k` reads back and the one before does not; and after one more
    /// cut, no segment before `first_k` is left. Returns whether the run
    /// reached the expiry.
    fn check(run: *RetainRun) !bool {
        const reported = try Reported.read(run.progress);
        var db = try history_fx.open(run.set.main);
        defer db.deinit();
        try testing.expect(!(try db.replicationStatus(testing.allocator)).invalidated);
        var state = try source_fx.loadState(run.set.main);
        const b = state.findStandby("b").?;
        try testing.expect(b.received_k >= reported.acknowledged);
        if (reported.forgot) try testing.expect(state.findStandby("a") == null);
        if (reported.expired) try testing.expect(state.findStandby("c").?.expired_k != 0);
        for (state.standbys) |sb| {
            if (sb.used() and sb.expired_k == 0) try testing.expect(sb.floor() + 1 >= state.first_k);
        }
        const position = try db.historyPosition();
        if (state.first_k > 1) try testing.expectError(error.ReplicationHistoryUnavailable, db.readEnvelope(testing.allocator, position.history_id, state.first_k - 1));
        var k = state.first_k;
        while (k <= position.k) : (k += 1) {
            const bytes = try db.readEnvelope(testing.allocator, position.history_id, k);
            testing.allocator.free(bytes);
        }
        // One more cut and its retention step leave no segment before
        // `first_k`.
        try history_fx.a3Txn(&db, 1, 0);
        _ = try history_fx.cut(&db);
        state = try source_fx.loadState(run.set.main);
        var firsts: [64]u64 = undefined;
        for (try retention_fx.segments(run.set.main, &firsts)) |first_k| try testing.expect(first_k >= state.first_k);
        return reported.expired;
    }
};

test "retention killed at every event: acknowledgements, forgets and expiries are durable before any segment goes, and no segment a standby needs is lost" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stats: Stats = .{};
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var run: RetainRun = undefined;
        try run.init();
        defer run.deinit();
        const job = run.job();
        var at_buffer: [24]u8 = undefined;
        const outcome = runChild(&.{try crashAtEnv(&at_buffer, at)}, &job);
        if (outcome == .failed) return error.ChildFailed;
        const expired = run.check() catch |err| {
            std.debug.print("retention: crash at event {d}: {s}\n", .{ at, @errorName(err) });
            return err;
        };
        if (outcome == .finished) try testing.expect(expired);
        stats.add(outcome, @intFromBool(expired), 0);
        if (outcome == .finished) break;
    } else return error.SweepTooLong;
    std.debug.print("retention: {d} runs, {d} killed, {d} before the expiry, {d} after\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced });
    try testing.expect(stats.killed > 0 and stats.at_start > 0);
}

test "retention killed at each named step: after the cut's store, after its own store, and between segment removals" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (retention_points) |point| {
        var run: RetainRun = undefined;
        try run.init();
        defer run.deinit();
        const job = run.job();
        expectKilledAt(point, runChild(&.{.{ "CWAL_KILL", point }}, &job)) catch |err| return err;
        _ = run.check() catch |err| {
            std.debug.print("retention: killed at {s}: {s}\n", .{ point, @errorName(err) });
            return err;
        };
    }
}

/// S1 step 3 (#370): the retention records. Power loss at the named steps
/// of a retention run's cuts, acknowledgements, forget and expiry: the
/// envelope's append and sync, each state store (the records), and the
/// segment removals after it. The segment cell's own operations are swept
/// in `A2 segments`.
const retain_loss_tags = "repl-cut-appended,repl-cut-synced,repl-state-write,repl-state_written,repl-state_synced,repl-cut-counted,repl-cut-before-retired,repl-retain-stored,repl-retain-unlinked";
/// ENOSPC and EIO at each state store's write and sync.
const retain_fail_tags = "repl-state-write,repl-state-sync";

test "S1 retention: power loss, ENOSPC or EIO at each step of acknowledgements, forgets and expiries keeps every reported record, and no segment a standby needs is lost" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try withFixture(&fx);
    defer fx.deinit();
    const stats = try sweepCellPowerLoss(RetainScenario, &fx, "retention", retain_loss_tags, "");
    std.debug.print("retention, power loss: {d} runs, {d} killed, {d} before the expiry, {d} after\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced });
    try testing.expect(stats.killed > 0 and stats.at_start > 0 and stats.advanced > 0);
    const faults = try sweepCellFailures(RetainScenario, &fx, "retention", retain_fail_tags);
    std.debug.print("retention: {d} failed operations (ENOSPC and EIO)\n", .{faults});
    try testing.expect(faults > 0);
}

test "S1 retention mutation: a retention store left unsynced is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    try expectTagsMutationCaught(RetainScenario, retain_loss_tags, "retain-unsynced-store");
}

test "an invalidation killed at every event is durable before the WAL is released, or nothing is given up" {
    if (!cwal_set.available) return error.SkipZigTest;
    const stats = try sweepInvalidation("invalidation", false);
    std.debug.print("invalidation: {d} runs, {d} killed, {d} not invalidated, {d} invalidated\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced });
    try testing.expect(stats.killed > 0 and stats.at_start > 0 and stats.advanced > 0);
}

fn expectKilledAt(point: []const u8, outcome: Outcome) !void {
    if (outcome == .killed) return;
    std.debug.print("{s}: not reached ({s})\n", .{ point, @tagName(outcome) });
    return error.PointNotReached;
}

test "the source killed at each named step of the copy, cut and invalidation" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (copy_cut_points) |point| {
        var run: CutRun = undefined;
        try run.init(.source_cut);
        defer run.deinit();
        const job = run.job();
        expectKilledAt(point, runChild(&.{.{ "CWAL_KILL", point }}, &job)) catch |err| return err;
        _ = run.check() catch |err| {
            std.debug.print("source cut: killed at {s}: {s}\n", .{ point, @errorName(err) });
            return err;
        };
    }
    for (invalidation_points) |point| {
        var run: InvalidationRun = undefined;
        try run.init();
        defer run.deinit();
        const job = run.job();
        expectKilledAt(point, runChild(&.{.{ "CWAL_KILL", point }}, &job)) catch |err| return err;
        _ = run.check() catch |err| {
            std.debug.print("invalidation: killed at {s}: {s}\n", .{ point, @errorName(err) });
            return err;
        };
    }
}

test "A2: power loss at every event of an invalidation leaves it durable before the WAL is released, or nothing given up" {
    if (!cwal_set.available) return error.SkipZigTest;
    const stats = try sweepInvalidation("invalidation, power loss", true);
    std.debug.print("invalidation, power loss: {d} runs, {d} killed, {d} not invalidated, {d} invalidated\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced });
    try testing.expect(stats.killed > 0 and stats.at_start > 0 and stats.advanced > 0);
}

test "A2: ENOSPC or EIO at each state write or sync of an invalidation keeps the frames until a durable record" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][:0]const u8{ "repl-state-write", "repl-state-sync" }) |tag| {
        var faults: usize = 0;
        var n: u64 = 1;
        while (n <= max_runs) : (n += 1) {
            var run: InvalidationRun = undefined;
            try run.init();
            defer run.deinit();
            const job = run.job();
            var n_buffer: [24]u8 = undefined;
            const env = [_][2][:0]const u8{
                .{ "CWAL_FAIL_TAG", tag },
                .{ "CWAL_FAIL_AT", try std.fmt.bufPrintSentinel(&n_buffer, "{d}", .{n}, 0) },
                .{ "CWAL_FAIL_KIND", "full" },
            };
            try testing.expectEqual(Outcome.finished, runChild(&env, &job));
            const reported = try Reported.read(run.progress);
            _ = run.check() catch |err| {
                std.debug.print("{s} failed at {d}: {s}\n", .{ tag, n, @errorName(err) });
                return err;
            };
            if (reported.failures == 0) break;
            faults += 1;
        } else return error.SweepTooLong;
        std.debug.print("{s}: {d} failed stores\n", .{ tag, faults });
        try testing.expect(faults > 0);
    }
}

// ---------------------------------------------------------------------------
// Promotion (#365)
// ---------------------------------------------------------------------------

/// A two-store standby with one more envelope cut on the source (store
/// one's vector `b`), not yet received.
fn promotionFixture(fixture: *fixtures.ZovaStandby) ![]u8 {
    try fixture.init(true);
    errdefer fixture.deinit();
    try fixtures.sourcePut(fixture, "one", "b");
    return fixture.source.cut();
}

/// After a killed promotion: the standby is still a standby or wholly
/// promoted. A standby takes readers unless it is fenced, is refused
/// read-write, and finishes the promotion with `open` and `promote`. The
/// promoted set has every vector of the source's last cut, is writable,
/// and its cross-file commits take marker numbers above the source's.
/// Returns whether it was still a standby.
fn checkPromotion(fixture: *fixtures.ZovaStandby, envelope: []const u8) !bool {
    const a = testing.allocator;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const was_standby = exists(try std.fmt.bufPrintSentinel(&buffer, "{s}" ++ sidecar_module.dir_suffix, .{fixture.main}, 0));
    if (was_standby) {
        const fenced = standby.promoting(fixture.main);
        if (Database.openWithOptions(fixture.main, .{ .read_only = true })) |opened| {
            var reader = opened;
            defer reader.deinit();
            try testing.expect(!fenced);
            try testing.expectEqual(@as(i64, 2), try queryInt(&reader, "select count(*) from main._zova_bound_stores"));
        } else |err| {
            try testing.expect(fenced);
            try testing.expectEqual(error.CommitSetNeedsRepair, err);
        }
        try testing.expectError(error.ReplicationStandby, Database.open(fixture.main));
        var handle = try replication.Standby.open(a, fixture.main);
        // A fence is created after the final apply, which had the envelope.
        if (!fenced) handle.receive(envelope) catch |err| {
            handle.close();
            return err;
        };
        const received = handle.positions().received;
        try testing.expectEqual(received, try handle.promote());
    }
    try fixtures.expectPromoted(fixture, &.{ .{ "one", "a" }, .{ "one", "b" }, .{ "two", "a" } });
    var db = try Database.open(fixture.main);
    defer db.deinit();
    const before = try fixtures.markerTxn(&db, "two");
    try fixtures.writePromoted(&db);
    try testing.expect(try fixtures.markerTxn(&db, "main") > before);
    return was_standby;
}

test "a promotion killed at every event leaves a standby that promotes again, or the promoted set" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stats: Stats = .{};
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var fixture: fixtures.ZovaStandby = undefined;
        const envelope = try promotionFixture(&fixture);
        defer fixture.deinit();
        defer testing.allocator.free(envelope);
        const job: Job = .{ .kind = .promote, .main = fixture.main, .envelopes = &.{envelope} };
        var at_buffer: [24]u8 = undefined;
        const outcome = runChild(&.{try crashAtEnv(&at_buffer, at)}, &job);
        if (outcome == .failed) return error.ChildFailed;
        const was_standby = checkPromotion(&fixture, envelope) catch |err| {
            std.debug.print("promotion killed at event {d}: {s}\n", .{ at, @errorName(err) });
            return err;
        };
        if (outcome == .finished) try testing.expect(!was_standby);
        // `at_start`: still a standby; `advanced`: promoted.
        stats.add(outcome, @intFromBool(!was_standby), 0);
        if (outcome == .finished) break;
    } else return error.SweepTooLong;
    std.debug.print("promotion: {d} runs, {d} killed, {d} still a standby, {d} promoted\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced });
    try testing.expect(stats.at_start > 0 and stats.advanced > 0);
}

test "a promotion killed at each named step" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Whether the standby is still fenced (not yet renamed) after the kill.
    const points = [_]struct { [:0]const u8, bool }{
        .{ "promote-fence", true }, .{ "promote-state", true }, .{ "promote-released", true }, .{ "promote-retire", false }, .{ "promote-promoted", false },
    };
    for (points) |p| {
        var fixture: fixtures.ZovaStandby = undefined;
        const envelope = try promotionFixture(&fixture);
        defer fixture.deinit();
        defer testing.allocator.free(envelope);
        const job: Job = .{ .kind = .promote, .main = fixture.main, .envelopes = &.{envelope} };
        try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", p[0] }}, &job));
        try testing.expect(standby.promoting(fixture.main) == p[1]);
        // Between the rename and node state `promoted`: a reader is refused
        // and a writer finishes the promotion.
        if (std.mem.eql(u8, p[0], "promote-retire")) try fixtures.checkPromotingRepair(fixture.main);
        try testing.expectEqual(p[1], try checkPromotion(&fixture, envelope));
    }
}

fn nodeBytes(main: [:0]const u8) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, "{s}-node", .{main});
    return std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), path, testing.allocator, .unlimited);
}

/// A promotion killed before the rename, at node state `promoting`, and
/// done again (killed at the same point once more): the node state it
/// writes is the same bytes, overrides included; then the promotion
/// completes. With `mutation` set in the children.
fn checkPromoteAgain(mutation: [:0]const u8) !void {
    var fixture: fixtures.ZovaStandby = undefined;
    const envelope = try promotionFixture(&fixture);
    defer fixture.deinit();
    defer testing.allocator.free(envelope);
    const first: Job = .{ .kind = .promote, .main = fixture.main, .envelopes = &.{envelope} };
    try testing.expectEqual(Outcome.killed, runChild(&.{ .{ "CWAL_KILL", "promote-state" }, .{ "CWAL_MUTATE", mutation } }, &first));
    const before = try nodeBytes(fixture.main);
    defer testing.allocator.free(before);
    try testing.expect(standby.promoting(fixture.main));
    // The fence refuses envelopes: the promotion again receives none.
    const again: Job = .{ .kind = .promote, .main = fixture.main };
    const outcome = runChild(&.{ .{ "CWAL_KILL", "promote-state" }, .{ "CWAL_MUTATE", mutation } }, &again);
    if (outcome != .killed) return error.PromotionNotRedone;
    const after = try nodeBytes(fixture.main);
    defer testing.allocator.free(after);
    try testing.expectEqualSlices(u8, before, after);
    const node = (try node_state.read(fixture.main)).?;
    try testing.expectEqual(node_state.Role.promoting, node.role);
    try testing.expectEqual(@as(u8, 2), node.override_count);
    try testing.expect(try checkPromotion(&fixture, envelope));
}

test "a promotion killed before the rename and done again writes the same node state" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkPromoteAgain("");
}

// A writer's open killed after path adoption's main commit and before its
// node-state write: main's row and the override name the same file, every
// path routes to it (invariant P), and the next node-state write removes the
// override.
test "path adoption killed between its main commit and its node-state write keeps invariant P" {
    if (!cwal_set.available) return error.SkipZigTest;
    try node_state_tests.checkAdoptionKilled(killedOpen);
}

fn killedOpen(main: [:0]const u8, point: [:0]const u8) !void {
    const job: Job = .{ .kind = .open, .main = main };
    try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", point }}, &job));
}

// ---------------------------------------------------------------------------
// Path adoption while the old source's store is still at its old path (#416)
// ---------------------------------------------------------------------------

var adopt_after: u64 = 0;

/// An `adopt` job's points: kill at event `adopt_after` from the commit;
/// stop once the override is dropped, without syncing anything more.
fn adoptPoint(name: []const u8) void {
    if (std.mem.eql(u8, name, "path-adopt-committed")) {
        if (adopt_after == 0) cwal.test_delay.crashAt(name);
        cwal.fault.crash_at = cwal.fault.count() + adopt_after;
    } else if (std.mem.eql(u8, name, "path-adopt-dropped")) cwal.test_delay.exitAt(name);
}

/// A reader whose open transaction keeps main's WAL from being copied past
/// its snapshot.
const Pin = struct {
    db: Database,

    fn init(main: [:0]const u8) !Pin {
        var pin: Pin = .{ .db = try Database.openWithOptions(main, .{ .read_only = true }) };
        errdefer pin.db.deinit();
        try pin.db.exec("begin");
        _ = try queryInt(&pin.db, "select count(*) from t");
        return pin;
    }
    fn deinit(pin: *Pin) void {
        pin.db.exec("rollback") catch {};
        pin.db.deinit();
    }
};

/// The overrides of the set at `main`, each of them with its path adoption
/// pending.
fn keptOverrides(main: [:0]const u8) !usize {
    const node = (try node_state.read(main)).?;
    if (@popCount(node.path_adoption_pending) != node.override_count) return error.PendingMismatch;
    return node.override_count;
}

/// Once the override is dropped, main's database file alone, without its
/// WAL, names the set's own store: the next open lists the stores from the
/// file. An open also refuses the old source's store, by its owner (#710),
/// so `AdoptFixture.check` alone would not see a file with the old path.
fn expectFileRoutes(main: [:0]const u8) !void {
    if (try keptOverrides(main) != 0) return;
    var uri_buffer: [std.fs.max_path_bytes + 32]u8 = undefined;
    const uri = try std.fmt.bufPrintSentinel(&uri_buffer, "file:{s}?immutable=1", .{main}, 0);
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_open_v2(uri.ptr, &db, c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_URI, null));
    var stmt: ?*c.sqlite3_stmt = null;
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, "select path from _zova_bound_stores where name = 'vec'", -1, &stmt, null));
    defer _ = c.sqlite3_finalize(stmt);
    try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(stmt));
    var real: os.PathBuf = undefined;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const own = try std.fmt.bufPrint(&buffer, "{s}-stores/members/", .{os.realPath(main, &real).?});
    if (!@import("zova_test_support.zig").testingPathStartsWith(std.mem.span(c.sqlite3_column_text(stmt, 0)), own)) return error.OldPathInFile;
}

extern "c" fn inotify_init1(flags: c_int) c_int;
extern "c" fn inotify_add_watch(fd: c_int, path: [*:0]const u8, mask: u32) c_int;

/// The directory of a source whose promoted standby must leave it alone:
/// every file's name and bytes, and on Linux any file opened for writing,
/// changed, created, renamed or removed there by any process.
const OldSource = struct {
    dir: [:0]const u8,
    sum: u64,
    watch: c_int = -1,

    fn init(dir: [:0]const u8) !OldSource {
        var self: OldSource = .{ .dir = dir, .sum = try sumDir(dir) };
        if (comptime builtin.os.tag == .linux) {
            // IN_MODIFY, IN_ATTRIB, IN_CLOSE_WRITE, IN_MOVED_*, IN_CREATE, IN_DELETE
            const mask: u32 = 0x2 | 0x4 | 0x8 | 0x40 | 0x80 | 0x100 | 0x200;
            self.watch = inotify_init1(0o4000 | 0o2000000);
            if (self.watch < 0 or inotify_add_watch(self.watch, dir.ptr, mask) < 0) return error.Watch;
        }
        return self;
    }
    fn deinit(self: *OldSource) void {
        if (comptime builtin.os.tag != .linux) return;
        if (self.watch >= 0) _ = std.c.close(self.watch);
    }

    fn sumDir(path: [:0]const u8) !u64 {
        const io = std.Io.Threaded.global_single_threaded.io();
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var sum: u64 = 0;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const bytes = try dir.readFileAlloc(io, entry.name, testing.allocator, .unlimited);
            defer testing.allocator.free(bytes);
            sum +%= std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, entry.name), bytes);
        }
        return sum;
    }

    fn expectUntouched(self: *const OldSource) !void {
        if (comptime builtin.os.tag == .linux) {
            var buffer: [4096]u8 align(8) = undefined;
            const n = std.c.read(self.watch, &buffer, buffer.len);
            if (n > 0) {
                const mask = std.mem.readInt(u32, buffer[4..8], builtin.cpu.arch.endian());
                const name = std.mem.sliceTo(buffer[16..@intCast(n)], 0);
                std.debug.print("the old source's {s} was touched (inotify mask {x})\n", .{ name, mask });
                return error.OldSourceTouched;
            }
        }
        if (try sumDir(self.dir) != self.sum) return error.OldSourceChanged;
    }
};

/// A set promoted from a standby of the source in `source/`, whose files are
/// all still there. No handle is open.
const AdoptFixture = struct {
    tmp: std.testing.TmpDir,
    set: export_tests.Set,
    buffers: [2][std.fs.max_path_bytes]u8,
    main: [:0]const u8,
    old: OldSource,

    fn init(self: *AdoptFixture) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const io = std.Io.Threaded.global_single_threaded.io();
        try self.tmp.dir.createDirPath(io, "source");
        var sub: [64]u8 = undefined;
        self.set = .{};
        try self.set.create(try std.fmt.bufPrint(&sub, "{s}/source", .{self.tmp.sub_path}));
        self.main = try testingDbPath(&self.buffers[0], &self.tmp.sub_path, "standby.zova");
        const bootstrap = try testingDbPath(&self.buffers[1], &self.tmp.sub_path, "bootstrap");
        {
            var db = try export_tests.open(self.set.main);
            defer db.deinit();
            try export_tests.write(&db, 0);
            _ = try export_tests.cut(&db);
            _ = try db.exportBootstrap(bootstrap, null);
        }
        try replication.Standby.create(self.main, bootstrap);
        var handle = try replication.Standby.open(testing.allocator, self.main);
        _ = try handle.promote();
        const dir = try std.fmt.bufPrintSentinel(&self.buffers[1], "{s}", .{std.fs.path.dirname(self.set.main).?}, 0);
        self.old = try OldSource.init(dir);
    }
    fn deinit(self: *AdoptFixture) void {
        self.old.deinit();
        self.tmp.cleanup();
    }

    /// `db` has the promoted set's own store, with the vector of round 0.
    fn expectOwnStore(self: *AdoptFixture, db: *Database) !void {
        try export_tests.expectStoreUnder(db, self.main);
        const view = try (try db.storeView(.vector, "vec")).vectors();
        try testing.expect(try view.hasVector("vec", "r0"));
    }

    fn open(self: *AdoptFixture, read_only: bool) !void {
        var db = try Database.openWithOptions(self.main, .{ .read_only = read_only });
        defer db.deinit();
        try self.expectOwnStore(&db);
        if (!read_only) {
            const view = try (try db.storeView(.vector, "vec")).vectors();
            try view.putVector("vec", "after", .{ .f32 = &.{ 7, 7 } });
        }
    }

    /// After a kill: the set opens on its own store for a reader and a
    /// writer, in either order, the writer drops the override, and the old
    /// source is untouched all along.
    fn check(self: *AdoptFixture, reader_first: bool) !void {
        if (reader_first) try self.open(true);
        try self.old.expectUntouched();
        try self.open(false);
        try self.old.expectUntouched();
        try testing.expectEqual(@as(usize, 0), try keptOverrides(self.main));
        try self.open(true);
        try self.open(false);
        try self.old.expectUntouched();
    }
};

/// `sweepAdoptionRound` once per power-loss round (`cwal.PowerLossRounds`),
/// summed.
fn sweepAdoption(power_loss: bool, reader_first: bool, mutation: [:0]const u8) !usize {
    var total: usize = 0;
    var rounds: cwal.PowerLossRounds = .init(power_loss, mutation);
    while (rounds.next()) |_| total += try sweepAdoptionRound(power_loss, reader_first, mutation);
    return total;
}

/// A writer's open killed at each event from path adoption's commit until
/// the override is dropped, with `mutation` in the killed process. With
/// `power_loss`, the writes it had not synced are lost or torn.
fn sweepAdoptionRound(power_loss: bool, reader_first: bool, mutation: [:0]const u8) !usize {
    var after: u64 = 0;
    while (after <= max_runs) : (after += 1) {
        var outcomes: cwal.PowerLossOutcomes = .init(after);
        while (outcomes.next()) {
            var fixture: AdoptFixture = undefined;
            try fixture.init();
            defer fixture.deinit();
            const job: Job = .{ .kind = .adopt, .main = fixture.main, .after = after };
            var seed: [24]u8 = undefined;
            const outcome = runChild(&.{
                .{ "CWAL_MUTATE", mutation },
                .{ "CWAL_SEED", try std.fmt.bufPrintSentinel(&seed, "{d}", .{after + 1}, 0) },
                .{ if (power_loss) "CWAL_POWERLOSS" else "CWAL_UNUSED", "1" },
            }, &job);
            if (outcome == .failed) return error.ChildFailed;
            try expectFileRoutes(fixture.main);
            fixture.check(reader_first) catch |err| {
                if (mutation.len == 0) std.debug.print("path adoption killed {d} events after its commit (power loss {}): {s}\n", .{ after, power_loss, @errorName(err) });
                return err;
            };
            if (outcome == .finished) return after;
        }
    }
    return error.SweepTooLong;
}

test "path adoption killed at every event from its commit to the dropped override never routes to the old source's store" {
    if (!cwal_set.available) return error.SkipZigTest;
    const writer = try sweepAdoption(false, false, "");
    const reader = try sweepAdoption(false, true, "");
    const loss = try sweepAdoption(true, false, "");
    const loss_reader = try sweepAdoption(true, true, "");
    std.debug.print("path adoption: {d} and {d} kills, {d} and {d} power losses\n", .{ writer, reader, loss, loss_reader });
    try testing.expect(writer > 5 and reader > 5 and loss > 5 and loss_reader > 5);
}

/// The second open of an interrupted adoption has about 200 events.
const second_kill_step = 3;

test "path adoption interrupted twice never routes to the old source's store" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][:0]const u8{ "path-adopt-committed", "path-adopt-checkpointed" }) |point| {
        var killed: usize = 0;
        var at: u64 = 1;
        while (at <= max_runs) : (at += second_kill_step) {
            var fixture: AdoptFixture = undefined;
            try fixture.init();
            defer fixture.deinit();
            const job: Job = .{ .kind = .open, .main = fixture.main };
            try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", point }}, &job));
            try testing.expectEqual(@as(usize, 1), try keptOverrides(fixture.main));
            var at_buffer: [24]u8 = undefined;
            const outcome = runChild(&.{try crashAtEnv(&at_buffer, at)}, &job);
            if (outcome == .failed) return error.ChildFailed;
            fixture.check(at % 2 == 0) catch |err| {
                std.debug.print("path adoption killed at {s}, then at event {d}: {s}\n", .{ point, at, @errorName(err) });
                return err;
            };
            if (outcome == .finished) break;
            killed += 1;
        } else return error.SweepTooLong;
        std.debug.print("path adoption killed at {s}: the next open killed at {d} events\n", .{ point, killed });
        try testing.expect(killed > 0);
    }
}

/// The override, and its pending flag, stay while main's WAL holds a commit
/// its database file lacks, even if the file already has the path; the next
/// open after main is checkpointed drops it.
fn checkOverrideUntilSettled() !void {
    var fixture: AdoptFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const promoted = (try node_state.read(fixture.main)).?;
    try fixture.open(false);
    try testing.expectEqual(@as(usize, 0), try keptOverrides(fixture.main));
    {
        var writer = try export_tests.open(fixture.main);
        defer writer.deinit();
        var pin = try Pin.init(fixture.main);
        defer pin.deinit();
        try export_tests.write(&writer, 1);
        try node_state.write(fixture.main, &promoted);
        try fixture.open(false);
        try testing.expectEqual(@as(usize, 1), try keptOverrides(fixture.main));
    }
    try fixture.open(false);
    try testing.expectEqual(@as(usize, 0), try keptOverrides(fixture.main));
    try fixture.old.expectUntouched();
}

test "path adoption: an override stays pending until main's database file holds its whole WAL" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkOverrideUntilSettled();
}

test "path adoption: an enable while an override is kept, killed at each step, keeps the set's own store" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][:0]const u8{ "", "repl_enable_switch", "repl_enable_checkpoints", "repl_enable_protect_store", "repl_enable_protect_main", "repl_enable_state" }) |point| {
        var fixture: AdoptFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const job: Job = .{ .kind = .adopt_enable, .main = fixture.main };
        try testing.expectEqual(if (point.len == 0) Outcome.finished else Outcome.killed, runChild(&.{.{ "CWAL_KILL", point }}, &job));
        try fixture.check(false);
    }
}

test "path adoption: a second promotion while an override is kept gives each set its own store" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: AdoptFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const promoted = (try node_state.read(fixture.main)).?;
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const second = try testingDbPath(&buffers[0], &fixture.tmp.sub_path, "second.zova");
    const bootstrap = try testingDbPath(&buffers[1], &fixture.tmp.sub_path, "bootstrap-2");
    {
        var db = try export_tests.open(fixture.main);
        defer db.deinit();
        try db.enableReplication(.{});
    }
    {
        var writer = try export_tests.open(fixture.main);
        defer writer.deinit();
        var pin = try Pin.init(fixture.main);
        defer pin.deinit();
        try export_tests.write(&writer, 1);
        // The state of an adoption whose checkpoint the reader stopped.
        var node = (try node_state.read(fixture.main)).?;
        node.putOverride(promoted.overrideSlice()[0]);
        node.path_adoption_pending = promoted.path_adoption_pending;
        try node_state.write(fixture.main, &node);

        var db = try export_tests.open(fixture.main);
        defer db.deinit();
        try testing.expectEqual(@as(usize, 1), try keptOverrides(fixture.main));
        _ = try export_tests.cut(&db);
        _ = try db.exportBootstrap(bootstrap, null);
        try replication.Standby.create(second, bootstrap);
        var handle = try replication.Standby.open(testing.allocator, second);
        _ = try handle.promote();
        try testing.expectEqual(@as(usize, 1), try keptOverrides(fixture.main));
        try fixture.expectOwnStore(&db);
    }
    // The second set's old path is the first set's store, which is there.
    const job: Job = .{ .kind = .open, .main = second };
    try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", "path-adopt-committed" }}, &job));
    for ([_]bool{ true, false }) |read_only| {
        var db = try Database.openWithOptions(second, .{ .read_only = read_only });
        defer db.deinit();
        try export_tests.expectStoreUnder(&db, second);
    }
    try testing.expectEqual(@as(usize, 0), try keptOverrides(second));
    try fixture.check(true);
}

test "#416 mutations: an override dropped at the adoption's commit, or before main's database file is settled, is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectError(error.OldPathInFile, sweepAdoption(false, false, "path-adopt-drop-early"));
    defer cwal.fault.mutate = "";
    cwal.fault.mutate = "path-adopt-unsettled";
    try expectCaught("path-adopt-unsettled", checkOverrideUntilSettled());
}

// ---------------------------------------------------------------------------
// Gate A A2: replication's other durable files (#369)
// ---------------------------------------------------------------------------

/// The fault tags of one durable-file cell (cwal.zig `raw_file.Cell`):
/// its files' creations, writes, syncs and truncations, its directory
/// entries, and its directory syncs.
pub fn cellTags(comptime cell: []const u8) [:0]const u8 {
    return cell ++ "-file-create," ++ cell ++ "-file-write," ++ cell ++ "-file-sync," ++ cell ++ "-file-truncate," ++ cell ++ "-dir-op," ++ cell ++ "-dir-sync";
}

/// A source's copies and cuts (`CutRun`): the archives, and the cut log's
/// appends.
const CutScenario = struct {
    run: CutRun,

    fn init(s: *CutScenario, _: *Fixture) !void {
        try s.run.init(.source_cut);
    }
    fn deinit(s: *CutScenario) void {
        s.run.deinit();
    }
    fn job(s: *const CutScenario) Job {
        return s.run.job();
    }
    /// Returns whether the run cut past k 1.
    fn check(s: *CutScenario, _: *Fixture, complete: bool) !bool {
        const k = try s.run.check();
        if (complete) try testing.expectEqual(@as(u64, 1 + source_rounds), k);
        return k > 1;
    }
};

/// A source's retention (`RetainRun`): a segment per cut, and the
/// segments it reclaims.
const RetainScenario = struct {
    run: RetainRun,

    fn init(s: *RetainScenario, _: *Fixture) !void {
        try s.run.init();
    }
    fn deinit(s: *RetainScenario) void {
        s.run.deinit();
    }
    fn job(s: *const RetainScenario) Job {
        return s.run.job();
    }
    /// Returns whether the run reached the expiry.
    fn check(s: *RetainScenario, _: *Fixture, complete: bool) !bool {
        const expired = try s.run.check();
        if (complete) try testing.expect(expired);
        return expired;
    }
};

/// The first envelope a standby apply run starts after, and the last it
/// receives.
const apply_from = 1;
const apply_to = @min(apply_from + 3, n_envelopes);

/// A standby at envelope 1 that receives envelopes 2 through 4, each in a
/// segment of its own, and applies them: the envelope store's appends,
/// new segments and pruning, and the apply record's writes.
const ApplyScenario = ApplyRun(apply_from, apply_to);

/// A standby at k 0, before its first open, that receives envelopes 1
/// through 3 and applies them: the members directory's and the map's
/// creation, then slot 3's bind at k 2 (its member file and map record).
const MapScenario = ApplyRun(0, 3);

/// A standby at k 4 that receives envelopes 5 through the last and
/// applies them: slot 5's bind, slot 3's unbind and its reuse, each with
/// its map records, and the member files of the two binds.
const MembershipScenario = ApplyRun(4, n_envelopes);

/// A standby at envelope `from` that receives envelopes `from + 1` through
/// `to`, each in a segment of its own, and applies them.
fn ApplyRun(comptime from: u64, comptime to: u64) type {
    return struct {
        const Self = @This();
        cell: Cell,
        envelopes: []const []u8 = &.{},

        fn init(s: *Self, fx: *Fixture) !void {
            s.envelopes = fx.envelopes[from..to];
            try s.cell.init();
            errdefer s.cell.deinit();
            try standbyAt(fx, s.cell.main, from);
        }
        fn deinit(s: *Self) void {
            s.cell.deinit();
        }
        fn job(s: *const Self) Job {
            return .{ .kind = .apply, .main = s.cell.main, .progress = s.cell.progress, .envelopes = s.envelopes, .small_segments = true };
        }
        /// Recovery reaches a cut no earlier than the run reported, and the
        /// standby goes on. Returns whether it applied past its start.
        fn check(s: *Self, fx: *Fixture, complete: bool) !bool {
            const applied = try recoverAndCheck(fx, &s.cell, from, to);
            if (complete) try testing.expectEqual(@as(u64, to), applied);
            try continueFrom(fx, &s.cell, applied);
            return applied > from;
        }
    };
}

/// A standby's creation: the sidecar directory and the apply record.
const CreateScenario = struct {
    cell: Cell,
    bootstrap: [:0]const u8 = "",

    fn init(s: *CreateScenario, fx: *Fixture) !void {
        try s.cell.init();
        s.bootstrap = fx.bootstrap;
    }
    fn deinit(s: *CreateScenario) void {
        s.cell.deinit();
    }
    fn job(s: *const CreateScenario) Job {
        return .{ .kind = .create, .main = s.cell.main, .progress = s.cell.progress, .bootstrap = s.bootstrap };
    }
    /// The standby is complete at the bootstrap, or needs one (then, as
    /// documented, delete it and create it again); either way it goes on.
    /// A valid apply record, the creation's last write, means complete:
    /// what it relies on was durable before it. Returns whether it was
    /// complete.
    fn check(s: *CreateScenario, fx: *Fixture, complete: bool) !bool {
        const cell = &s.cell;
        const recorded = try hasRecord(cell);
        var created = true;
        if (replication.Standby.open(testing.allocator, cell.main)) |opened| {
            var handle = opened;
            const k = handle.positions().applied.k;
            handle.close();
            try testing.expectEqual(@as(u64, fixtures.bootstrap_k), k);
        } else |err| {
            try testing.expectEqual(error.ReplicationNeedsBootstrap, err);
            try testing.expect(!complete and !recorded);
            created = false;
            var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            try cell.tmp.dir.deleteTree(std.testing.io, try std.fmt.bufPrint(&dir_buffer, "standby.zova{s}", .{sidecar_module.dir_suffix}));
            cell.tmp.dir.deleteFile(std.testing.io, "standby.zova") catch |delete_err| switch (delete_err) {
                error.FileNotFound => {},
                else => return delete_err,
            };
            try replication.Standby.create(cell.main, fx.bootstrap);
        }
        try expectCut(fx, cell.main, fixtures.bootstrap_k);
        try continueFrom(fx, cell, fixtures.bootstrap_k);
        return created;
    }
};

/// A standby that applied envelopes 1 through 3, then received 4 into its
/// last segment, where a crash tore the append halfway. The run opens it,
/// which truncates the torn tail and syncs the segment; then it receives 4
/// again, into a segment of its own, and applies it. The truncation's sync
/// is the only one: every envelope left in the segment is applied, so the
/// open does not write the last one again. A truncation that power loss
/// takes back leaves the torn tail in a segment that is no longer the last.
const TornTailScenario = struct {
    cell: Cell,
    envelopes: []const []u8 = &.{},

    fn init(s: *TornTailScenario, fx: *Fixture) !void {
        s.envelopes = fx.envelopes[3..4];
        try s.cell.init();
        errdefer s.cell.deinit();
        try standbyAt(fx, s.cell.main, 3);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var before: u64 = 0;
        {
            var handle = try replication.Standby.open(testing.allocator, s.cell.main);
            defer handle.close();
            before = try fileLength((try lastSegment(&buffer, s.cell.main)).?);
            try handle.receive(fx.envelopes[3]);
        }
        const segment = (try lastSegment(&buffer, s.cell.main)).?;
        const after = try fileLength(segment);
        try testing.expect(after > before + 1);
        try truncateFile(segment, before + (after - before) / 2);
    }
    fn deinit(s: *TornTailScenario) void {
        s.cell.deinit();
    }
    fn job(s: *const TornTailScenario) Job {
        return .{ .kind = .apply, .main = s.cell.main, .progress = s.cell.progress, .envelopes = s.envelopes, .small_segments = true };
    }
    /// As `ApplyRun`'s, from 3 to 4.
    fn check(s: *TornTailScenario, fx: *Fixture, complete: bool) !bool {
        const applied = try recoverAndCheck(fx, &s.cell, 3, 4);
        if (complete) try testing.expectEqual(@as(u64, 4), applied);
        try continueFrom(fx, &s.cell, applied);
        return applied > 3;
    }
};

fn fileLength(path: [:0]const u8) !u64 {
    const bytes = try fixtures.readFile(testing.allocator, path);
    defer testing.allocator.free(bytes);
    return bytes.len;
}

fn truncateFile(path: [:0]const u8, len: u64) !void {
    const fd = try os.open(path, .{ .access = .read_write });
    defer os.close(fd);
    try os.truncate(fd, len);
}

/// Whether the standby in `cell` has an apply record file with a valid
/// slot.
fn hasRecord(cell: *const Cell) !bool {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const bytes = fixtures.readFile(testing.allocator, try cell.sidecarPath(&buffer, sidecar_module.record_name)) catch return false;
    defer testing.allocator.free(bytes);
    if (bytes.len < sidecar_module.record_file_len) return false;
    _ = sidecar_module.decodeRecordFile(bytes[0..sidecar_module.record_file_len]) catch return false;
    return true;
}

/// Power loss at every event tagged `tags` in turn (the power-loss model
/// from the first event, seed = the crash's number) until a run finishes;
/// each time the files recover to a consistent state and the work goes on
/// (`Scenario.check`). With `mutation`, in the child.
pub fn sweepCellPowerLoss(comptime Scenario: type, fx: anytype, comptime label: []const u8, tags: [:0]const u8, mutation: [:0]const u8) !Stats {
    var stats: Stats = .{};
    var rounds: cwal.PowerLossRounds = .init(true, mutation);
    while (rounds.next()) |_| stats.merge(try sweepCellPowerLossSeeded(Scenario, fx, label, tags, mutation, 0));
    return stats;
}

/// `sweepCellPowerLoss` with the seeds after `seed`: which unsynced
/// operations each crash keeps.
fn sweepCellPowerLossSeeded(comptime Scenario: type, fx: anytype, comptime label: []const u8, tags: [:0]const u8, mutation: [:0]const u8, seed: u64) !Stats {
    var stats: Stats = .{};
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var outcomes: cwal.PowerLossOutcomes = .init(at);
        while (outcomes.next()) {
            var scenario: Scenario = undefined;
            try scenario.init(fx);
            defer scenario.deinit();
            const job = scenario.job();
            var at_buffer: [24]u8 = undefined;
            var seed_buffer: [24]u8 = undefined;
            const env = [_][2][:0]const u8{
                .{ "CWAL_CRASH_TAG", tags },
                try crashAtEnv(&at_buffer, at),
                .{ "CWAL_POWERLOSS", "1" },
                .{ "CWAL_SEED", try std.fmt.bufPrintSentinel(&seed_buffer, "{d}", .{seed + at}, 0) },
                .{ "CWAL_MUTATE", mutation },
            };
            const outcome = runChild(&env, &job);
            if (outcome == .failed) return error.ChildFailed;
            const advanced = scenario.check(fx, outcome == .finished) catch |err| {
                if (mutation.len == 0) std.debug.print(label ++ ", power loss at event {d}: {s}\n", .{ at, @errorName(err) });
                return err;
            };
            stats.add(outcome, @intFromBool(advanced), 0);
            if (outcome == .finished) return stats;
        }
    }
    return error.SweepTooLong;
}

/// A process kill (no power loss) at every event tagged `tags` in turn
/// until a run finishes; each time the files recover and the work goes on
/// (`Scenario.check`).
pub fn sweepCellKills(comptime Scenario: type, fx: anytype, comptime label: []const u8, tags: [:0]const u8) !Stats {
    return sweepCellKillsInner(Scenario, fx, label, tags, "");
}

fn sweepCellKillsInner(comptime Scenario: type, fx: anytype, comptime label: []const u8, tags: [:0]const u8, mutation: [:0]const u8) !Stats {
    var stats: Stats = .{};
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var scenario: Scenario = undefined;
        try scenario.init(fx);
        defer scenario.deinit();
        const job = scenario.job();
        var at_buffer: [24]u8 = undefined;
        const env = [_][2][:0]const u8{
            .{ "CWAL_CRASH_TAG", tags },
            try crashAtEnv(&at_buffer, at),
            .{ "CWAL_MUTATE", mutation },
        };
        const outcome = runChild(&env, &job);
        if (outcome == .failed) return error.ChildFailed;
        const advanced = scenario.check(fx, outcome == .finished) catch |err| {
            if (mutation.len == 0) std.debug.print(label ++ ", kill at event {d}: {s}\n", .{ at, @errorName(err) });
            return err;
        };
        stats.add(outcome, @intFromBool(advanced), 0);
        if (outcome == .finished) return stats;
    }
    return error.SweepTooLong;
}

/// ENOSPC, then EIO, at each operation tagged `tags` in turn until a run
/// injects none: each time the files recover to a consistent state and the
/// work goes on (`Scenario.check`: the retry). Returns the failed
/// operations.
pub fn sweepCellFailures(comptime Scenario: type, fx: anytype, comptime label: []const u8, tags: [:0]const u8) !usize {
    var faults: usize = 0;
    for ([_]bool{ true, false }) |full| {
        var n: u64 = 1;
        while (n <= max_runs) : (n += 1) {
            var scenario: Scenario = undefined;
            try scenario.init(fx);
            defer scenario.deinit();
            const job = scenario.job();
            var n_buffer: [24]u8 = undefined;
            const env = [_][2][:0]const u8{
                .{ "CWAL_FAIL_TAG", tags },
                .{ "CWAL_FAIL_AT", try std.fmt.bufPrintSentinel(&n_buffer, "{d}", .{n}, 0) },
                .{ "CWAL_FAIL_KIND", if (full) "full" else "io" },
            };
            try testing.expectEqual(Outcome.finished, runChild(&env, &job));
            const reported = try Reported.read(job.progress);
            _ = scenario.check(fx, reported.failures == 0) catch |err| {
                std.debug.print(label ++ " with {s} at operation {d}: {s}\n", .{ if (full) "ENOSPC" else "EIO", n, @errorName(err) });
                return err;
            };
            if (reported.failures == 0) break;
            faults += 1;
        } else return error.SweepTooLong;
    }
    return faults;
}

/// `sweepCellFailures` with `mutation` in the child, quietly: an error is
/// the mutation caught.
fn sweepCellFailuresMutated(comptime Scenario: type, fx: anytype, tags: [:0]const u8, mutation: [:0]const u8) !void {
    for ([_]bool{ true, false }) |full| {
        var n: u64 = 1;
        while (n <= max_runs) : (n += 1) {
            var scenario: Scenario = undefined;
            try scenario.init(fx);
            defer scenario.deinit();
            const job = scenario.job();
            var n_buffer: [24]u8 = undefined;
            const env = [_][2][:0]const u8{
                .{ "CWAL_FAIL_TAG", tags },
                .{ "CWAL_FAIL_AT", try std.fmt.bufPrintSentinel(&n_buffer, "{d}", .{n}, 0) },
                .{ "CWAL_FAIL_KIND", if (full) "full" else "io" },
                .{ "CWAL_MUTATE", mutation },
            };
            if (runChild(&env, &job) != .finished) return error.ChildFailed;
            const reported = try Reported.read(job.progress);
            _ = try scenario.check(fx, reported.failures == 0);
            if (reported.failures == 0) break;
        } else return error.SweepTooLong;
    }
}

/// The standby fixture, which the standby scenarios use.
fn withFixture(fx: *Fixture) !void {
    try fx.init();
    fx.closeSource();
}

fn sweepCell(comptime Scenario: type, comptime cell: []const u8, comptime label: []const u8) !void {
    try sweepTags(Scenario, cellTags(cell), label);
}

/// `sweepCell`, with power loss also at the named steps `points` (#370):
/// steps that are no file operation, so no ENOSPC or EIO.
fn sweepCellPoints(comptime Scenario: type, comptime cell: []const u8, comptime points: []const u8, comptime label: []const u8) !void {
    try sweepLossTags(Scenario, comptime cellTags(cell) ++ "," ++ points, cellTags(cell), label);
}

/// Power loss at each event tagged `tags`, then ENOSPC and EIO at each.
fn sweepTags(comptime Scenario: type, tags: [:0]const u8, comptime label: []const u8) !void {
    try sweepLossTags(Scenario, tags, tags, label);
}

/// Power loss at each event tagged `loss_tags`, then ENOSPC and EIO at
/// each operation tagged `fail_tags`.
fn sweepLossTags(comptime Scenario: type, loss_tags: [:0]const u8, fail_tags: [:0]const u8, comptime label: []const u8) !void {
    var fx: Fixture = undefined;
    try withFixture(&fx);
    defer fx.deinit();
    const stats = try sweepCellPowerLoss(Scenario, &fx, label, loss_tags, "");
    std.debug.print(label ++ ", power loss: {d} runs, {d} killed, {d} at the start, {d} later\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced });
    try testing.expect(stats.killed > 0);
    const faults = try sweepCellFailures(Scenario, &fx, label, fail_tags);
    std.debug.print(label ++ ": {d} failed operations (ENOSPC and EIO)\n", .{faults});
    try testing.expect(faults > 0);
}

/// `mutation` makes the cell's power-loss sweep fail.
fn expectCellMutationCaught(comptime Scenario: type, comptime cell: []const u8, mutation: [:0]const u8) !void {
    try expectTagsMutationCaught(Scenario, cellTags(cell), mutation);
}

fn expectTagsMutationCaught(comptime Scenario: type, tags: [:0]const u8, mutation: [:0]const u8) !void {
    var fx: Fixture = undefined;
    try withFixture(&fx);
    defer fx.deinit();
    try expectPowerLossCaught(Scenario, &fx, tags, mutation);
}

/// `mutation` makes a power-loss sweep fail. A crash that happens to keep
/// the unsynced operations hides it, so up to 16 sweeps, each with its own
/// seeds.
pub fn expectPowerLossCaught(comptime Scenario: type, fx: anytype, tags: [:0]const u8, mutation: [:0]const u8) !void {
    for (0..16) |set| {
        if (sweepCellPowerLossSeeded(Scenario, fx, "", tags, mutation, set * max_runs)) |_| continue else |err| {
            if (err == error.SweepTooLong or err == error.ChildFailed) return err;
            return;
        }
    }
    std.debug.print("mutation {s} not caught\n", .{mutation});
    return error.MutationNotCaught;
}

test "A2 archives: power loss, ENOSPC or EIO at each archive operation of a copy and cut recover, and the source cuts again" {
    if (!cwal_set.available) return error.SkipZigTest;
    try sweepCell(CutScenario, "archive", "archives");
}

test "A2 segments: power loss, ENOSPC or EIO at each cut-log operation of a cut or retention recover, and the source cuts again" {
    if (!cwal_set.available) return error.SkipZigTest;
    try sweepCell(CutScenario, "segment", "cut log");
    try sweepCell(RetainScenario, "segment", "cut log, retention");
}

test "A2 apply record: power loss, ENOSPC or EIO at each record operation of a creation or an apply recover, and the standby goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    try sweepCell(CreateScenario, "record", "apply record, creation");
    try sweepCellPoints(ApplyScenario, "record", record_points, "apply record");
}

test "A2 envelope store: power loss, ENOSPC or EIO at each store operation of a receive, apply and prune recover, and the standby goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    try sweepCellPoints(ApplyScenario, "store", store_points, "envelope store");
}

test "A2 mutations: an unsynced archive, cut, apply record or received envelope is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    try expectCellMutationCaught(CutScenario, "archive", "archive-unsynced-store");
    try expectCellMutationCaught(CutScenario, "archive", "cut-archive-unsynced");
    try expectCellMutationCaught(CutScenario, "segment", "segment-unsynced-cut");
    try expectCellMutationCaught(ApplyScenario, "record", "record-unsynced");
    try expectCellMutationCaught(ApplyScenario, "store", "store-unsynced-receive");
}

// ---------------------------------------------------------------------
// S1 (#370): power loss, ENOSPC and EIO at the standby's creation, its map
// and member files, a torn tail's repair, a promotion from the fence on,
// and node-state writes; each with a mutation that removes the sync the
// recovery relies on.
// ---------------------------------------------------------------------

/// A creation's own files, its node state (its file and named steps) and
/// its apply record.
const creation_tags = cellTags("standby") ++ "," ++ cellTags("raw") ++ ",node-state-written,node-state-renamed," ++ cellTags("record");

/// A promotion's operations from the fence on: the fence, the prepare
/// files, node states `promoting` and `promoted`, and the rename that ends
/// the standby.
const promote_fence_fail_tags = cellTags("fence") ++ "," ++ cellTags("prep") ++ "," ++ cellTags("raw") ++ "," ++ cellTags("promote");
/// The same, and the named steps between them.
const promote_fence_loss_tags = promote_fence_fail_tags ++ ",promote-fence,promote-prepares,node-state-written,node-state-renamed,promote-state,promote-retire,promote-promoted";

/// `creation_tags`, and the creation's named steps: each member and main copied,
/// the sidecar created.
const creation_loss_tags = creation_tags ++ ",create-member,create-main,sidecar-record_created";

/// Named steps that are no file operation, swept with power loss beside
/// their cell's operations (#370): until this they were swept with kills
/// only. Every one is reached by its scenario.
const map_points = "map-written,map-synced,map-rewritten,map-renamed";
const member_points = "standby-member-page";
const record_points = "sidecar-record_written,sidecar-record_synced,standby-after_bootstrap,standby-before_commit,standby-after_commit";
const store_points = "sidecar-segment_created,sidecar-segment_dir_synced,sidecar-envelope_written,sidecar-envelope_synced,sidecar-segment_deleted";

test "S1 standby creation: power loss, ENOSPC or EIO at each operation of a creation, node state included, recover, and the standby goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    try sweepLossTags(CreateScenario, creation_loss_tags, creation_tags, "standby creation");
}

test "S1 map and member files: power loss, ENOSPC or EIO at each map and member-file operation of an apply recover, and the standby goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    try sweepCellPoints(MapScenario, "map", map_points, "map, creation and a bind");
    try sweepCellPoints(MembershipScenario, "map", map_points, "map, bind, unbind and reuse");
    try sweepCellPoints(MembershipScenario, "member", member_points, "member files");
}

/// A standby at envelope 4 applies the rest, beside a WAL that an earlier
/// attempt left at the name of the next store file, while the check for it
/// fails.
fn applyBesideWal(fx: *Fixture, at: u64, sticky: bool) !void {
    var cell: Cell = undefined;
    try cell.init();
    defer cell.deinit();
    try standbyAt(fx, cell.main, 4);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const member = found: {
        for (4..n_envelopes) |i| for (1..32) |slot| {
            const incarnation = fx.incarnations[i][slot];
            if (incarnation == 0 or incarnation == fx.incarnations[3][slot]) continue;
            break :found try standby.memberPath(&buffer, cell.main, @intCast(slot), incarnation);
        };
        return error.NoNewStore;
    };
    var wal_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const wal = try std.fmt.bufPrint(&wal_buffer, "{s}-wal", .{member});
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(testing.io, .{ .sub_path = wal, .data = "an earlier attempt's" });
    {
        var handle = try replication.Standby.open(testing.allocator, cell.main);
        defer handle.close();
        for (fx.envelopes[4..n_envelopes]) |bytes| try handle.receive(bytes);
        cwal.fault.fail_tag = "check-member";
        cwal.fault.fail_at = at;
        cwal.fault.fail_sticky = sticky;
        cwal.fault.fail_seen = 0;
        defer {
            cwal.fault.fail_tag = null;
            cwal.fault.fail_at = 0;
            cwal.fault.fail_sticky = false;
        }
        const result = handle.apply(0);
        try testing.expect(cwal.fault.failSeen() >= at);
        try testing.expectError(error.SqliteError, result);
        try testing.expect(handle.positions().applied.k < n_envelopes);
    }
    // Opening it goes on with the received envelopes.
    {
        var handle = try replication.Standby.open(testing.allocator, cell.main);
        defer handle.close();
        _ = try handle.apply(0);
        try testing.expectEqual(@as(u64, n_envelopes), handle.positions().applied.k);
    }
    try expectCut(fx, cell.main, n_envelopes);
    var left: [32]u8 = undefined;
    if (cwd.readFile(testing.io, wal, &left)) |bytes| try testing.expect(!std.mem.startsWith(u8, bytes, "an earlier")) else |err| try testing.expectEqual(error.FileNotFound, err);
}

test "#920 a standby's new store file does not go beside an old WAL when the check for it fails" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try withFixture(&fx);
    defer fx.deinit();
    // The checks are for -wal, -shm and the file itself.
    for (1..4) |at| for ([_]bool{ false, true }) |sticky| {
        errdefer std.debug.print("#920 member check {d}, every later one fails: {}\n", .{ at, sticky });
        try applyBesideWal(&fx, at, sticky);
    };
    cwal.fault.mutate = "unsure-member";
    defer cwal.fault.mutate = "";
    if (applyBesideWal(&fx, 1, false)) |_| return error.MutationMissed else |_| {}
}

test "S1 torn tail: power loss, ENOSPC or EIO at each envelope-store operation of a torn tail's repair and the receive after it recover, and the standby goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    try sweepCellPoints(TornTailScenario, "store", store_points, "torn-tail repair");
}

test "S1 promotion: power loss, ENOSPC or EIO at each operation from the fence on, node state included, leaves a standby that promotes again or the promoted set" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    const stats = try sweepCellPowerLoss(PromotePreparesScenario, &stream, "promotion from the fence", promote_fence_loss_tags, "");
    const faults = try sweepCellFailures(PromotePreparesScenario, &stream, "promotion from the fence", promote_fence_fail_tags);
    std.debug.print("promotion from the fence, power loss: {d} runs, {d} killed, {d} still a standby, {d} promoted; {d} failed operations (ENOSPC and EIO)\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced, faults });
    try testing.expect(stats.at_start > 0 and stats.advanced > 0 and faults > 0);
}

test "S1 mutations: an unsynced standby copy, node state, map rewrite, member file, torn-tail repair or fence entry is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    try expectTagsMutationCaught(CreateScenario, creation_loss_tags, "standby-unsynced-copy");
    try expectTagsMutationCaught(CreateScenario, creation_loss_tags, "node-state-unsynced");
    try expectTagsMutationCaught(MapScenario, comptime cellTags("map") ++ "," ++ map_points, "map-unsynced-rewrite");
    try expectTagsMutationCaught(MembershipScenario, comptime cellTags("member") ++ "," ++ member_points, "member-unsynced");
    try expectTagsMutationCaught(TornTailScenario, comptime cellTags("store") ++ "," ++ store_points, "store-unsynced-repair");
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    try expectPowerLossCaught(PromotePreparesScenario, &stream, promote_fence_loss_tags, "fence-dir-unsynced");
    try expectPowerLossCaught(PromotePreparesScenario, &stream, promote_fence_loss_tags, "node-state-unsynced");
}

// ---------------------------------------------------------------------
// S1 step 3 (#370): power loss, ENOSPC and EIO at an export's files.
// ---------------------------------------------------------------------

/// A bootstrap export's operations: its directory, member files,
/// `prepared` and `position`, and the named steps between them; under
/// power loss also its own cut (`replExport` through `replCutOpen`): the
/// cut's envelope, the state store and the retired sidecars' deletion.
const export_fail_tags = cellTags("export");
const export_loss_tags = export_fail_tags ++ ",export-member,export-prepared,export-copied,export-position," ++ cut_loss_points;

/// The named steps of a cut (`replCutOpen`, `repl_history.cut`) and of the
/// state store it ends with.
const cut_loss_points = "repl-cut-appended,repl-cut-synced,repl-state-write,repl-state_written,repl-state_synced,repl-cut-counted,repl-cut-before-retired";

/// An export of a source with one cut and a commit not cut yet, as the
/// export kill sweep's: the export's own cut, the member files, `prepared`
/// and `position`.
const ExportScenario = struct {
    cell: Cell,
    set: export_tests.Set,

    fn init(s: *ExportScenario, _: anytype) !void {
        try s.cell.init();
        errdefer s.cell.deinit();
        s.set = .{};
        try s.set.create(s.cell.tmp.sub_path[0..]);
        var db = try export_tests.open(s.set.main);
        defer db.deinit();
        try export_tests.write(&db, 0);
        _ = try export_tests.cut(&db);
        // Not cut yet: the export's own cut takes it.
        try export_tests.write(&db, 1);
    }
    fn deinit(s: *ExportScenario) void {
        s.cell.deinit();
    }
    fn job(s: *const ExportScenario) Job {
        return .{ .kind = .export_bootstrap, .main = s.set.main, .bootstrap = s.set.bootstrap, .progress = s.cell.progress };
    }
    /// A valid `position`, the export's last write, means a complete
    /// bootstrap: everything it names was durable before it. Without one,
    /// as documented, delete the directory and export again. Either way a
    /// standby follows the source. Returns whether the bootstrap was
    /// complete.
    fn check(s: *ExportScenario, _: anytype, complete: bool) !bool {
        const recorded = try validPosition(s.set.bootstrap);
        var db = try export_tests.open(s.set.main);
        defer db.deinit();
        var exported = true;
        if (replication.Standby.create(s.set.standby, s.set.bootstrap)) |_| {} else |err| {
            try testing.expectEqual(error.ReplicationNeedsBootstrap, err);
            try testing.expect(!complete and !recorded);
            exported = false;
            try s.cell.tmp.dir.deleteTree(std.testing.io, "bootstrap");
            _ = try db.exportBootstrap(s.set.bootstrap, null);
            try replication.Standby.create(s.set.standby, s.set.bootstrap);
        }
        var handle = try replication.Standby.open(testing.allocator, s.set.standby);
        defer handle.close();
        try export_tests.expectSame(&db, s.set.standby, 2);
        try export_tests.write(&db, 2);
        _ = try export_tests.cut(&db);
        try export_tests.follow(&db, &handle);
        try export_tests.expectSame(&db, s.set.standby, 3);
        return exported;
    }
};

/// Whether `<dir>/position` holds a bootstrap position.
fn validPosition(dir: [:0]const u8) !bool {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buffer, "{s}/" ++ sidecar_module.bootstrap_position_name, .{dir}, 0);
    const bytes = fixtures.readFile(testing.allocator, path) catch return false;
    defer testing.allocator.free(bytes);
    if (bytes.len != sidecar_module.record_slot_len) return false;
    _ = sidecar_module.decodeBootstrapPosition(bytes[0..sidecar_module.record_slot_len]) catch return false;
    return true;
}

test "S1 export: power loss, ENOSPC or EIO at each operation of an export leaves no bootstrap or a complete one, and the source exports again" {
    if (!cwal_set.available) return error.SkipZigTest;
    var none: void = {};
    const stats = try sweepCellPowerLoss(ExportScenario, &none, "export", export_loss_tags, "");
    std.debug.print("export, power loss: {d} runs, {d} killed, {d} exported again, {d} complete\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced });
    try testing.expect(stats.at_start > 0 and stats.advanced > 0);
    const faults = try sweepCellFailures(ExportScenario, &none, "export", export_fail_tags);
    std.debug.print("export: {d} failed operations (ENOSPC and EIO)\n", .{faults});
    try testing.expect(faults > 0);
}

test "S1 export mutation: a member file left unsynced is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    var none: void = {};
    try expectPowerLossCaught(ExportScenario, &none, export_loss_tags, "export-unsynced-member");
}

// ---------------------------------------------------------------------
// #402 guards and their mutations: each check passes, and fails with the
// named defect (CWAL_MUTATE, set in this hooked build directly).
// ---------------------------------------------------------------------

const node_state = if (cwal_set.available) @import("cwal/node_state.zig") else struct {};
const node_state_tests = @import("replication_node_state_tests.zig");
const format_tests = @import("replication_format_tests.zig");
const replication_format = @import("replication_format.zig");

fn nodeSet(tmp: *std.testing.TmpDir, buffer: []u8) ![:0]const u8 {
    const main = try testingDbPath(buffer, tmp.sub_path[0..], "main.zova");
    var db = try Database.create(main);
    defer db.deinit();
    try db.exec("create table t(x); insert into t values (1)");
    try db.enableReplication(.{});
    return main;
}

/// A re-minted history is adopted by main at the next open.
fn checkAdoption() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try nodeSet(&tmp, &buffer);
    {
        var db = try Database.open(main);
        defer db.deinit();
        try db.remintHistory();
        try testing.expect((try db.replicationStatus(testing.allocator)).history_adoption_pending);
    }
    var db = try Database.open(main);
    defer db.deinit();
    const status = try db.replicationStatus(testing.allocator);
    try testing.expect(!status.history_adoption_pending);
    try testing.expectEqualSlices(u8, &status.history_id, &status.main_history_id.?);
}

/// A writer open that finds main busy skips history adoption and opens.
fn checkBusyAdoption() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try nodeSet(&tmp, &buffer);
    var holder = try Database.open(main);
    defer holder.deinit();
    try holder.remintHistory();
    try holder.sqlite_db.beginImmediate();
    defer holder.sqlite_db.rollback() catch {};
    var db = try Database.open(main);
    defer db.deinit();
    try testing.expect((try db.replicationStatus(testing.allocator)).history_adoption_pending);
}

/// A main file replaced in place gets a new node id and invalidates the
/// history.
fn checkInstallation() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try nodeSet(&tmp, &buffer);
    const before = (try node_state.read(main)).?;
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, main, testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    try std.Io.Dir.cwd().deleteFile(io, main);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = main, .data = bytes });
    // Undetectable where the inode number is reused and no birth time is
    // reported (fuse2fs, some network file systems).
    const now = cwal.fileId(main.ptr).?;
    if (now.dev == before.install_dev and now.ino == before.install_ino and now.btime == 0) return error.SkipZigTest;
    var db = try Database.open(main);
    defer db.deinit();
    try testing.expect(!std.mem.eql(u8, &before.node_id, &(try node_state.read(main)).?.node_id));
    const status = try db.replicationStatus(testing.allocator);
    try testing.expect(status.invalidated);
    try testing.expectEqual(Database.ReplicationInvalidationReason.discontinuity, status.invalidation_reason);
}

/// A main file created again with main's inode number (ext4 reuses it at
/// once) is told apart by its birth time: a node state recording another
/// birth time gets a new node id.
fn checkBirthTime() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try nodeSet(&tmp, &buffer);
    var node = (try node_state.read(main)).?;
    if (node.install_btime == 0) return error.SkipZigTest;
    node.install_btime +%= 1;
    try node_state.write(main, &node);
    var db = try Database.open(main);
    defer db.deinit();
    try testing.expect(!std.mem.eql(u8, &node.node_id, &(try node_state.read(main)).?.node_id));
}

/// Whether `check` ran: false if it skipped (the file system cannot show it).
fn ran(result: anyerror!void) !bool {
    result catch |err| {
        if (err == error.SkipZigTest) return false;
        return err;
    };
    return true;
}

/// A replicated set without node state fails closed.
fn checkMissingNode() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try nodeSet(&tmp, &buffer);
    try node_state.remove(main);
    if (Database.open(main)) |opened| {
        var db = opened;
        db.deinit();
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.CommitSetNeedsRepair, err);
}

/// A standby whose node state names another installation (a copy) needs a
/// bootstrap.
fn checkStandbyCopy(fx: *Fixture) !void {
    var cell: Cell = undefined;
    try cell.init();
    defer cell.deinit();
    try fx.createStandby(cell.main);
    var node = (try node_state.read(cell.main)).?;
    node.install_ino +%= 1;
    try node_state.write(cell.main, &node);
    if (replication.Standby.open(testing.allocator, cell.main)) |opened| {
        var handle = opened;
        handle.close();
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.ReplicationNeedsBootstrap, err);
}

/// A re-mint over an outstanding prepared transaction (#489) keeps it: it
/// commits in the new history.
fn checkRemintPrepares() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try nodeSet(&tmp, &buffer);
    var db = try Database.open(main);
    defer db.deinit();
    var xid: [16]u8 = @splat(0x6e);
    xid[0] = 1;
    const conn = db.cwal_conn.?;
    try conn.beginDeclared(1, 1);
    try conn.exec("insert into main.t values (2)");
    try conn.prepare(xid);
    try db.remintHistory();
    try testing.expect((try conn.resolveOutcome(xid, true)).recorded);
    try testing.expectEqual(@as(u64, 1), try history_fx.cut(&db));
}

pub fn expectCaught(mutation: []const u8, result: anyerror!void) !void {
    if (result) |_| {
        std.debug.print("mutation {s} not caught\n", .{mutation});
        return error.MutationNotCaught;
    } else |_| {}
}

test "#402 mutations: skipped adoption, adoption failing on a busy main, a resolver that ignores overrides or store ids, skipped installation check, ignored birth time, missing node state, a copied standby and a mint that keeps a stale base are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try checkAdoption();
    try checkBusyAdoption();
    try node_state_tests.checkMatchingOverride();
    try node_state_tests.checkMismatchedOverride();
    const installation = try ran(checkInstallation());
    const birth_time = try ran(checkBirthTime());
    try checkMissingNode();
    try checkStandbyCopy(&fx);
    try checkRemintPrepares();
    try node_state_tests.checkRemintAfterAdoptedId();
    defer cwal.fault.mutate = "";
    cwal.fault.mutate = "adopt-skip";
    try expectCaught("adopt-skip", checkAdoption());
    cwal.fault.mutate = "adopt-busy-fails";
    try expectCaught("adopt-busy-fails", checkBusyAdoption());
    cwal.fault.mutate = "route-no-override";
    try expectCaught("route-no-override", node_state_tests.checkMatchingOverride());
    cwal.fault.mutate = "route-any-store";
    try expectCaught("route-any-store", node_state_tests.checkMismatchedOverride());
    if (installation) {
        cwal.fault.mutate = "install-skip";
        try expectCaught("install-skip", checkInstallation());
    }
    if (birth_time) {
        cwal.fault.mutate = "install-no-btime";
        try expectCaught("install-no-btime", checkBirthTime());
    }
    cwal.fault.mutate = "node-missing-ok";
    try expectCaught("node-missing-ok", checkMissingNode());
    cwal.fault.mutate = "standby-copy-ok";
    try expectCaught("standby-copy-ok", checkStandbyCopy(&fx));
    cwal.fault.mutate = "mint-keeps-base";
    try expectCaught("mint-keeps-base", node_state_tests.checkRemintAfterAdoptedId());
}

test "#406 mutations: a promotion that writes main or skips `promoting`, an ignored marker floor, path adoption that drops first, waits, ignores the key or the file's identity, and kept stale overrides are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Each check passes without its mutation.
    try fixtures.checkPromotionWritesNoFile();
    try checkPromoteAgain("");
    try fixtures.checkMarkerFloor();
    try node_state_tests.checkBusyPathAdoption();
    try node_state_tests.checkStalePendingOverride();
    try node_state_tests.checkPathIdentity();
    try node_state_tests.checkPrune();
    try node_state_tests.checkFullWidthIncarnation();
    defer cwal.fault.mutate = "";
    cwal.fault.mutate = "promote-writes-main";
    try expectCaught("promote-writes-main", fixtures.checkPromotionWritesNoFile());
    cwal.fault.mutate = "";
    try expectCaught("promote-skip-promoting", checkPromoteAgain("promote-skip-promoting"));
    cwal.fault.mutate = "marker-floor-ignored";
    try expectCaught("marker-floor-ignored", fixtures.checkMarkerFloor());
    cwal.fault.mutate = "path-adopt-drop-first";
    try expectCaught("path-adopt-drop-first", node_state_tests.checkBusyPathAdoption());
    cwal.fault.mutate = "path-adopt-blocks";
    try expectCaught("path-adopt-blocks", node_state_tests.checkBusyPathAdoption());
    cwal.fault.mutate = "path-adopt-any-row";
    try expectCaught("path-adopt-any-row", node_state_tests.checkStalePendingOverride());
    cwal.fault.mutate = "path-adopt-no-identity";
    try expectCaught("path-adopt-no-identity", node_state_tests.checkPathIdentity());
    cwal.fault.mutate = "prune-keeps-stale";
    try expectCaught("prune-keeps-stale", node_state_tests.checkPrune());
    cwal.fault.mutate = "node-incarnation-u32";
    try expectCaught("node-incarnation-u32", node_state_tests.checkFullWidthIncarnation());
}

/// Decode `bytes` in a child with `mutation` on: whether the mutation is
/// caught, that is the child accepts them or dies (a read out of bounds),
/// rather than refusing them as without it.
fn decodeCaught(comptime decode: anytype, mutation: []const u8, bytes: []const u8) !bool {
    const run = struct {
        fn run(len: usize) !void {
            const received = try std.heap.c_allocator.alloc(u8, len);
            try test_child.parent.receive(received);
            _ = decode(received) catch return;
            return error.Accepted;
        }
    }.run;
    var child = try cwal_child.spawn(run, .{bytes.len}, .{ .env = &.{.{ "CWAL_MUTATE", mutation }} });
    defer child.kill();
    try child.send(bytes);
    return try cwal_child.outcome(&child) != .finished;
}

test "#409 mutations: each record check of the envelope decoder, turned off, is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (format_tests.mutation_cases) |case| {
        const bytes = try case.build();
        defer testing.allocator.free(bytes);
        try testing.expectError(error.ReplicationFormatCorrupt, replication_format.decode(bytes));
        // Control: a child without the mutation refuses them.
        try testing.expect(!try decodeCaught(replication_format.decode, "", bytes));
        if (!try decodeCaught(replication_format.decode, case.mutation, bytes)) {
            std.debug.print("mutation {s} not caught\n", .{case.mutation});
            return error.MutationNotCaught;
        }
    }
}

/// A state slot with open set `xids` (count `count`), resealed.
fn openSetSlot(xids: []const [16]u8, count: u32) [repl_state.slot_len]u8 {
    const state: repl_state.State = .{ .history_id = @splat(7), .durable_k = 3, .first_k = 1 };
    var slot: [repl_state.slot_len]u8 = undefined;
    repl_state.encodeSlot(&state, 1, &slot);
    std.mem.writeInt(u32, slot[repl_state.open_offset..][0..4], count, .little);
    for (xids, 0..) |x, i| @memcpy(slot[repl_state.open_offset + 8 + i * 16 ..][0..16], &x);
    const crc = std.hash.crc.@"CRC-32/ISCSI".hash(slot[0..repl_state.crc_offset]);
    std.mem.writeInt(u32, slot[repl_state.crc_offset..][0..4], crc, .little);
    return slot;
}

/// The open-set rules of the state decoder: no all-zero id, ascending.
fn checkOpenSetDecode() !void {
    const a: [16]u8 = @splat(1);
    const b: [16]u8 = @splat(2);
    var slot = openSetSlot(&.{ a, b }, 2);
    try testing.expectEqual(@as(usize, 2), (try repl_state.decodeSlot(&slot)).state.openSet().len);
    slot = openSetSlot(&.{ b, a }, 2);
    try testing.expectError(error.ReplicationStateCorrupt, repl_state.decodeSlot(&slot));
    slot = openSetSlot(&.{ a, a }, 2);
    try testing.expectError(error.ReplicationStateCorrupt, repl_state.decodeSlot(&slot));
    slot = openSetSlot(&.{@as([16]u8, @splat(0))}, 1);
    try testing.expectError(error.ReplicationStateCorrupt, repl_state.decodeSlot(&slot));
}

test "#411 mutations: an open set not stored, a late cut announcement, owed tokens and open-set changes the producer ignores, unlinked or early-deleted retired sidecars, a sweep without the lock or blind to holds, and a lax open-set decoder are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Each check passes without its mutation.
    try prepare_source_fx.checkOpenSetStored();
    try prepare_source_fx.checkAnnounce();
    try prepare_source_fx.checkTokenWait(true);
    try prepare_source_fx.checkWake();
    try prepare_source_fx.checkReleasedByOpen();
    try prepare_source_fx.checkReleasedByOpenWake();
    try prepare_source_fx.checkSweep();
    try prepare_source_fx.checkRecoveredRelease();
    try prepare_source_fx.checkRecoveredHold();
    try checkOpenSetDecode();
    defer cwal.fault.mutate = "";
    const cases = [_]struct { mutation: []const u8, check: *const fn () anyerror!void }{
        .{ .mutation = "repl-no-open-set", .check = prepare_source_fx.checkOpenSetStored },
        .{ .mutation = "cut-announce-after-snap", .check = prepare_source_fx.checkAnnounce },
        .{ .mutation = "token-no-want", .check = checkTokenWaitRetry },
        .{ .mutation = "release-no-wake", .check = prepare_source_fx.checkWake },
        .{ .mutation = "release-no-wake", .check = prepare_source_fx.checkReleasedByOpenWake },
        .{ .mutation = "release-gone-no-token", .check = prepare_source_fx.checkReleasedByOpen },
        .{ .mutation = "wal-hook-before-hold", .check = prepare_source_fx.checkWake },
        .{ .mutation = "retire-unlinks", .check = prepare_source_fx.checkSweep },
        .{ .mutation = "retired-delete-early", .check = prepare_source_fx.checkSweep },
        .{ .mutation = "sweep-ignores-holds", .check = prepare_source_fx.checkSweep },
        .{ .mutation = "sweep-no-lock", .check = prepare_source_fx.checkSweep },
        .{ .mutation = "producer-ignores-holds", .check = prepare_source_fx.checkRecoveredHold },
        .{ .mutation = "open-set-decode-lax", .check = checkOpenSetDecode },
    };
    for (cases) |case| {
        cwal.fault.mutate = case.mutation;
        const result = case.check();
        // The wake-order check's negative control fails at that check.
        if (std.mem.eql(u8, case.mutation, "wal-hook-before-hold")) {
            try testing.expectError(error.WakeBeforeHold, result);
        } else try expectCaught(case.mutation, result);
    }
}

test "#418 mutations: tokens that ignore owed cuts, holds, an invalidated history, a member without a stream, a held id, an unknown outcome and a half-written header are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    const cases = [_]struct { mutation: []const u8, check: *const fn () anyerror!void }{
        .{ .mutation = "token-ignores-owed", .check = prepare_token_fx.checkCommitTokenPrepared },
        .{ .mutation = "producer-ignores-holds", .check = prepare_token_fx.checkCommitTokenPrepared },
        .{ .mutation = "token-ignores-want", .check = prepare_token_fx.checkFailedCut },
        .{ .mutation = "token-invalidated-ok", .check = prepare_token_fx.checkInvalidated },
        .{ .mutation = "token-invalidated-ok", .check = prepare_token_fx.checkNotShown },
        .{ .mutation = "token-unstreamed-ok", .check = prepare_token_fx.checkNotShown },
        .{ .mutation = "token-held-ok", .check = prepare_token_fx.checkNotShown },
        .{ .mutation = "token-unknown-ok", .check = prepare_token_fx.checkUnknown },
        .{ .mutation = "token-live-unknown-ok", .check = prepare_token_fx.checkTornHeader },
    };
    // Each check passes without its mutation.
    for (cases) |case| try case.check();
    defer cwal.fault.mutate = "";
    for (cases) |case| {
        cwal.fault.mutate = case.mutation;
        try expectCaught(case.mutation, case.check());
    }
}

fn checkTokenWaitRetry() anyerror!void {
    try prepare_source_fx.checkTokenWait(true);
}

test "#411 recovery: a process killed at every point of a cut leaves the exact open set of the last durable cut in the state" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    for (prepare_source_fx.cut_kill_points) |at| {
        prepare_source_fx.checkOpenSetRecovery(at) catch |err| {
            std.debug.print("killed at {s}\n", .{at});
            return err;
        };
    }
}

test "S1 cut open set: power loss at every step of a cut that adds a prepare leaves the exact open set of the last durable cut in the state" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    var runs: usize = 0;
    var finished: usize = 0;
    var rounds: cwal.PowerLossRounds = .init(true, "");
    while (rounds.next()) |_| {
        var at: u64 = 1;
        events: while (at <= max_runs) : (at += 1) {
            var outcomes: cwal.PowerLossOutcomes = .init(at);
            while (outcomes.next()) {
                runs += 1;
                const done = prepare_source_fx.checkOpenSetPowerLoss(at, 0, "") catch |err| {
                    std.debug.print("cut open set, power loss at event {d}: {s}\n", .{ at, @errorName(err) });
                    return err;
                };
                if (done) {
                    finished += 1;
                    break :events;
                }
            }
        } else return error.SweepTooLong;
    }
    std.debug.print("cut open set, power loss: {d} runs, {d} finished\n", .{ runs, finished });
    try testing.expect(runs > finished);
}

test "S1 cut open set mutation: a cut counted before its envelope is synced is caught" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    for (0..16) |set| {
        var at: u64 = 1;
        while (at <= max_runs) : (at += 1) {
            const done = prepare_source_fx.checkOpenSetPowerLoss(at, set * max_runs, "segment-unsynced-cut") catch |err| {
                if (err == error.ChildFailed) return err;
                return;
            };
            if (done) break;
        } else return error.SweepTooLong;
    }
    std.debug.print("mutation segment-unsynced-cut not caught\n", .{});
    return error.MutationNotCaught;
}

test "#414 kills: an export killed before its position leaves no bootstrap; one killed after it leaves a complete one, whose open prepare a standby imports" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (export_prepared_fx.export_kill_points) |at| {
        export_prepared_fx.checkExportKill(at) catch |err| {
            std.debug.print("killed at {s}\n", .{at});
            return err;
        };
    }
}

test "#414 mutations: each check of a bootstrap's prepared file, turned off, is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (export_prepared_fx.mutation_cases) |case| {
        const bytes = try case.build();
        defer testing.allocator.free(bytes);
        if (export_prepared_fx.decode(bytes)) |_| return error.DefectAccepted else |_| {}
        // Control: a child without the mutation refuses them.
        try testing.expect(!try decodeCaught(export_prepared_fx.decode, "", bytes));
        if (!try decodeCaught(export_prepared_fx.decode, case.mutation, bytes)) {
            std.debug.print("mutation {s} not caught\n", .{case.mutation});
            return error.MutationNotCaught;
        }
    }
}

test "#414 mutations: an export pinned late, a pin ignored, shared, kept or never reclaimed, an export without its open set, and an importer that accepts a missing prepared file, drops open prepares or reports a damaged store as a read error are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Each check passes without its mutation.
    try export_prepared_fx.checkRacingResolution();
    try export_prepared_fx.checkConcurrentExports();
    try export_prepared_fx.checkExporterDeath();
    try export_prepared_fx.checkPinRelease();
    try export_prepared_fx.checkImport();
    try export_prepared_fx.checkDamagedStore();
    // Not on Windows, whose files have no such mode.
    if (builtin.os.tag != .windows) try export_prepared_fx.checkUnopenedMember();
    defer cwal.fault.mutate = "";
    const cases = [_]struct { mutation: []const u8, check: *const fn () anyerror!void }{
        .{ .mutation = "export-pin-late", .check = export_prepared_fx.checkRacingResolution },
        .{ .mutation = "export-pin-ignored", .check = export_prepared_fx.checkRacingResolution },
        .{ .mutation = "export-no-open-set", .check = export_prepared_fx.checkRacingResolution },
        .{ .mutation = "export-pin-slot-shared", .check = export_prepared_fx.checkConcurrentExports },
        .{ .mutation = "export-pin-no-reclaim", .check = export_prepared_fx.checkExporterDeath },
        .{ .mutation = "export-pin-kept", .check = export_prepared_fx.checkPinRelease },
        .{ .mutation = "bootprep-absent-ok", .check = export_prepared_fx.checkImport },
        .{ .mutation = "bootprep-open-dropped", .check = export_prepared_fx.checkImport },
        .{ .mutation = "damaged-store-unread", .check = export_prepared_fx.checkDamagedStore },
        .{ .mutation = "unopened-bootstrap-missing", .check = export_prepared_fx.checkUnopenedMember },
    };
    for (cases) |case| {
        cwal.fault.mutate = case.mutation;
        try expectCaught(case.mutation, case.check());
    }
}

// ---------------------------------------------------------------------------
// #416: the standby's record store of open prepares
// ---------------------------------------------------------------------------

const Stream = record_store_fx.Stream;

/// A standby at cut `from` of a stream with prepares that receives every
/// later envelope and applies them: record files written, named and
/// deleted.
const RecordApplyScenario = struct {
    cell: Cell,
    envelopes: []const []u8 = &.{},

    fn init(s: *RecordApplyScenario, stream: *Stream) !void {
        s.envelopes = stream.envelopes.items;
        try s.cell.init();
        errdefer s.cell.deinit();
        try stream.create(s.cell.main);
    }
    fn deinit(s: *RecordApplyScenario) void {
        s.cell.deinit();
    }
    fn job(s: *const RecordApplyScenario) Job {
        return .{ .kind = .apply, .main = s.cell.main, .progress = s.cell.progress, .envelopes = s.envelopes };
    }
    /// Recovery reaches a cut no earlier than the run reported, with
    /// exactly that cut's open prepares, and the standby goes on to the
    /// end. Returns whether it applied past its start.
    fn check(s: *RecordApplyScenario, stream: *Stream, complete: bool) !bool {
        const n = try recoverStream(stream, s.cell.main, s.cell.progress);
        if (complete) try testing.expectEqual(s.envelopes.len, n);
        return n > 0;
    }
};

/// Recover the standby at `main`, check it, and follow the stream to its
/// end. Returns the envelopes the recovered standby had applied.
fn recoverStream(stream: *Stream, main: [:0]const u8, progress: [:0]const u8) !usize {
    const reported = try Reported.read(progress);
    var handle = try replication.Standby.open(testing.allocator, main);
    const positions = handle.positions();
    handle.close();
    try testing.expectEqual(positions.received.k, positions.applied.k);
    try testing.expect(positions.applied.k >= reported.applied and positions.received.k >= reported.received);
    const n: usize = @intCast(positions.applied.k - stream.bootstrap_k);
    try stream.expectAt(main, n);
    const end = stream.envelopes.items.len;
    if (n < end) {
        try stream.advance(main, n, end);
        try stream.expectAt(main, end);
    }
    return n;
}

/// A standby's creation from a bootstrap with an open prepare.
const RecordCreateScenario = struct {
    cell: Cell,
    bootstrap: [:0]const u8 = "",

    fn init(s: *RecordCreateScenario, stream: *Stream) !void {
        try s.cell.init();
        s.bootstrap = stream.set.bootstrap;
    }
    fn deinit(s: *RecordCreateScenario) void {
        s.cell.deinit();
    }
    fn job(s: *const RecordCreateScenario) Job {
        return .{ .kind = .create, .main = s.cell.main, .progress = s.cell.progress, .bootstrap = s.bootstrap };
    }
    /// The standby is complete, with the imported prepare, or needs a
    /// bootstrap: never one without its votes.
    fn check(s: *RecordCreateScenario, stream: *Stream, complete: bool) !bool {
        const cell = &s.cell;
        var created = true;
        if (replication.Standby.open(testing.allocator, cell.main)) |opened| {
            var handle = opened;
            handle.close();
        } else |err| {
            try testing.expectEqual(error.ReplicationNeedsBootstrap, err);
            try testing.expect(!complete);
            created = false;
            var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            try cell.tmp.dir.deleteTree(std.testing.io, try std.fmt.bufPrint(&dir_buffer, "standby.zova{s}", .{sidecar_module.dir_suffix}));
            for ([_][]const u8{ "standby.zova", "standby.zova-node", "standby.zova-node.new" }) |name| cell.tmp.dir.deleteFile(std.testing.io, name) catch |delete_err| switch (delete_err) {
                error.FileNotFound => {},
                else => return delete_err,
            };
            try stream.create(cell.main);
        }
        try stream.expectAt(cell.main, 0);
        _ = try recoverStream(stream, cell.main, cell.progress);
        return created;
    }
};

/// Kill `Scenario`'s run at every event in turn until one finishes; with
/// `pre`, kill the recovery of what a run killed at that point left.
fn sweepKills(comptime Scenario: type, stream: *Stream, comptime label: []const u8, pre: ?[:0]const u8) !Stats {
    var stats: Stats = .{};
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var scenario: Scenario = undefined;
        try scenario.init(stream);
        defer scenario.deinit();
        var job = scenario.job();
        if (pre) |point| {
            // `<point>`, or `<point>:<n>`: the nth time.
            if (runChild(&.{.{ "CWAL_KILL", point }}, &job) != .killed) return error.PointNotReached;
            job = .{ .kind = .recover, .main = scenario.cell.main, .progress = scenario.cell.progress };
        }
        var at_buffer: [24]u8 = undefined;
        const outcome = runChild(&.{try crashAtEnv(&at_buffer, at)}, &job);
        if (outcome == .failed) return error.ChildFailed;
        const advanced = scenario.check(stream, outcome == .finished) catch |err| {
            std.debug.print(label ++ "{s}{s}: killed at event {d}: {s}\n", .{ if (pre != null) " recovery after " else "", pre orelse "", at, @errorName(err) });
            return err;
        };
        stats.add(outcome, @intFromBool(advanced), 0);
        if (outcome == .finished) return stats;
    }
    return error.SweepTooLong;
}

const stream_inits = [_]*const fn (*Stream) anyerror!void{ Stream.init, Stream.initBind };

test "#416 record store: an apply or a creation killed at every event recovers to a cut with exactly its open prepares" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (stream_inits, 0..) |init, i| {
        var stream: Stream = undefined;
        try init(&stream);
        defer stream.deinit();
        const applied = try sweepKills(RecordApplyScenario, &stream, "record store, apply", null);
        std.debug.print("record store, apply: {d} runs, {d} killed, {d} at the start, {d} later\n", .{ applied.runs, applied.killed, applied.at_start, applied.advanced });
        try testing.expect(applied.killed > 0 and applied.at_start > 0 and applied.advanced > 0);
        if (i != 0) continue;
        const created = try sweepKills(RecordCreateScenario, &stream, "record store, creation", null);
        std.debug.print("record store, creation: {d} runs, {d} killed, {d} incomplete, {d} complete\n", .{ created.runs, created.killed, created.at_start, created.advanced });
        try testing.expect(created.killed > 0 and created.at_start > 0);
    }
}

test "#416 record store: a recovery from each step of the record store, killed at every event, converges" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    for ([_][:0]const u8{ "sidecar-prepared_written", "sidecar-prepared_durable", "standby-after_commit", "sidecar-prepared_deleted" }) |pre| {
        const stats = try sweepRecordRecovery(&stream, pre);
        std.debug.print("record store, recovery after {s}: {d} runs, {d} killed\n", .{ pre, stats.runs, stats.killed });
        try testing.expect(stats.killed > 0);
    }
}

/// As `sweepKills`, but the finished recovery need not have every envelope:
/// the killed run had received them all, so redo applies them all.
fn sweepRecordRecovery(stream: *Stream, pre: [:0]const u8) !Stats {
    return sweepKills(RecordApplyScenario, stream, "record store", pre);
}

test "#416 record store: power loss, ENOSPC or EIO at each record store operation of a creation or an apply recover, and the standby goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    const tags = comptime cellTags("prepared") ++ ",sidecar-prepared_written,sidecar-prepared_durable,sidecar-prepared_deleted";
    inline for (.{ RecordCreateScenario, RecordApplyScenario }, .{ "record store, creation", "record store, apply" }) |Scenario, label| {
        const stats = try sweepCellPowerLoss(Scenario, &stream, label, tags, "");
        const faults = try sweepCellFailures(Scenario, &stream, label, tags);
        std.debug.print(label ++ ", power loss: {d} runs, {d} killed; {d} failed operations (ENOSPC and EIO)\n", .{ stats.runs, stats.killed, faults });
        try testing.expect(stats.killed > 0 and faults > 0);
    }
    // The apply record's own writes, with ids in it.
    const record = try sweepCellPowerLoss(RecordApplyScenario, &stream, "record store, apply record", comptime cellTags("record"), "");
    try testing.expect(record.killed > 0);
}

/// What a process that died, or whose sync failed, left in a sidecar's
/// files without making it durable. The next process reads it, but a power
/// loss can still take it away.
const Unsynced = enum {
    nothing,
    /// The newest apply record.
    record,
    record_failed,
    /// The last stored envelope.
    envelope,
    envelope_failed,
    /// A source's newest state slot (#493). `state_failed` only within the
    /// process whose sync failed (`StateJob`).
    state,
    state_failed,
    /// A creation's sidecar directory, and its record file's second slot.
    creation,

    const torn: [sidecar_module.record_slot_len]u8 = @splat(0);
    const torn_state: [repl_state.slot_len]u8 = @splat(0);

    /// Tell this process's power-loss model, before it opens the standby.
    fn mark(unsynced: Unsynced, main: [:0]const u8) !void {
        const a = std.heap.c_allocator;
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        switch (unsynced) {
            .nothing, .state_failed => {},
            .record, .record_failed => {
                const path = try std.fmt.bufPrintSentinel(&buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/" ++ sidecar_module.record_name, .{main}, 0);
                const bytes = try fixtures.readFile(a, path);
                const found = try sidecar_module.decodeRecordFile(bytes[0..sidecar_module.record_file_len]);
                cwal.raw_file.leftUnsynced(path, @as(u64, found.index) * torn.len, &torn, bytes.len, unsynced == .record_failed);
            },
            .state => {
                const path = try std.fmt.bufPrintSentinel(&buffer, "{s}" ++ repl_state.dir_suffix ++ "/" ++ repl_state.file_name, .{main}, 0);
                const bytes = try fixtures.readFile(a, path);
                const found = try repl_state.decodeFile(bytes[0..repl_state.file_len]);
                // The writer died, but lost no power: its slot is whole. If
                // it were torn, `found` would be the older, durable slot.
                _ = try repl_state.decodeSlot(bytes[@as(usize, found.index ^ 1) * repl_state.slot_len ..][0..repl_state.slot_len]);
                cwal.raw_file.leftUnsynced(path, @as(u64, found.index) * repl_state.slot_len, &torn_state, bytes.len, false);
            },
            .envelope, .envelope_failed => {
                const path = try lastSegment(&buffer, main) orelse return;
                const bytes = try fixtures.readFile(a, path);
                var reader = try @import("replication_format.zig").SegmentReader.init(bytes);
                var last: ?usize = null;
                while (true) {
                    const at = reader.off;
                    if (try reader.next() != .envelope) break;
                    last = at;
                }
                if (last) |at| cwal.raw_file.leftUnsynced(path, at, "", at, unsynced == .envelope_failed);
            },
            .creation => {
                cwal.raw_file.leftUnsyncedDir(try std.fmt.bufPrintSentinel(&buffer, "{s}" ++ sidecar_module.dir_suffix, .{main}, 0));
                const path = try std.fmt.bufPrintSentinel(&buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/" ++ sidecar_module.record_name, .{main}, 0);
                cwal.raw_file.leftUnsynced(path, torn.len, "", torn.len, true);
            },
        }
    }
};

/// The last segment of the envelope store of the standby at `main`.
fn lastSegment(buffer: []u8, main: [:0]const u8) !?[:0]u8 {
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&dir_buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/" ++ sidecar_module.envelopes_name, .{main});
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, path, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var last: ?u64 = null;
    var it = dir.iterate();
    while (try it.next(std.testing.io)) |entry| {
        if (entry.name.len < sidecar_module.segment_digits) continue;
        last = @max(last orelse 0, try std.fmt.parseInt(u64, entry.name[0..sidecar_module.segment_digits], 10));
    }
    return try std.fmt.bufPrintSentinel(buffer, "{s}/{d:0>20}" ++ sidecar_module.segment_extension, .{ path, last orelse return null }, 0);
}

/// The events of a recovery at which losing power matters: every step of
/// the sidecar's files, each redone commit, and its end.
const recovery_loss_tags = cellTags("record") ++ "," ++ cellTags("store") ++ "," ++ cellTags("prepared") ++ ",standby-before_commit,standby-after_commit,recovered";

/// Bring a standby to the `n`th time a run leaves `unsynced` behind: killed
/// after the write, or with its sync failed. False if the run has no nth.
fn leaveUnsynced(scenario: *RecordApplyScenario, unsynced: Unsynced, n: u64) !bool {
    var job = scenario.job();
    job.small_segments = true;
    var buffer: [64]u8 = undefined;
    switch (unsynced) {
        .record, .envelope => {
            const point = try std.fmt.bufPrintSentinel(&buffer, "sidecar-{s}_written:{d}", .{ if (unsynced == .record) "record" else "envelope", n }, 0);
            return switch (runChild(&.{.{ "CWAL_KILL", point }}, &job)) {
                .killed => true,
                .finished => false,
                .failed => error.ChildFailed,
            };
        },
        .record_failed, .envelope_failed => {
            const env = [_][2][:0]const u8{
                .{ "CWAL_FAIL_TAG", if (unsynced == .record_failed) "record-file-sync" else "store-file-sync" },
                .{ "CWAL_FAIL_AT", try std.fmt.bufPrintSentinel(&buffer, "{d}", .{n}, 0) },
                .{ "CWAL_FAIL_KIND", "io" },
            };
            if (runChild(&env, &job) != .finished) return error.ChildFailed;
            return (try Reported.read(job.progress)).failures != 0;
        },
        .nothing, .state, .state_failed, .creation => unreachable,
    }
}

/// `sweepUnsyncedRound` once per power-loss round (`cwal.PowerLossRounds`).
fn sweepUnsynced(stream: *Stream, unsynced: Unsynced, mutation: [:0]const u8) !Stats {
    var stats: Stats = .{};
    var rounds: cwal.PowerLossRounds = .init(true, mutation);
    while (rounds.next()) |_| stats.merge(try sweepUnsyncedRound(stream, unsynced, mutation));
    return stats;
}

/// Lose power at every event of the recovery from each `unsynced` state,
/// its end included. Each time the standby recovers with exactly its cut's
/// prepares, nothing the recovery reported is lost, and it follows the
/// stream to its end.
fn sweepUnsyncedRound(stream: *Stream, unsynced: Unsynced, mutation: [:0]const u8) !Stats {
    var stats: Stats = .{};
    // A run's first record sync is its open's, over a durable record.
    var n: u64 = if (unsynced == .record_failed) 2 else 1;
    while (true) : (n += 1) {
        var at: u64 = 1;
        events: while (at <= max_runs) : (at += 1) {
            var outcomes: cwal.PowerLossOutcomes = .init(at);
            while (outcomes.next()) {
                var scenario: RecordApplyScenario = undefined;
                try scenario.init(stream);
                defer scenario.deinit();
                if (!try leaveUnsynced(&scenario, unsynced, n)) return stats;
                const job: Job = .{ .kind = .recover, .main = scenario.cell.main, .progress = scenario.cell.progress, .unsynced = unsynced };
                var at_buffer: [24]u8 = undefined;
                var seed_buffer: [24]u8 = undefined;
                const outcome = runChild(&.{
                    .{ "CWAL_CRASH_TAG", recovery_loss_tags },
                    try crashAtEnv(&at_buffer, at),
                    .{ "CWAL_POWERLOSS", "1" },
                    .{ "CWAL_SEED", try std.fmt.bufPrintSentinel(&seed_buffer, "{d}", .{at}, 0) },
                    .{ "CWAL_MUTATE", mutation },
                }, &job);
                if (outcome == .failed) return error.ChildFailed;
                if (outcome == .finished) break :events;
                const advanced = scenario.check(stream, false) catch |err| {
                    if (mutation.len == 0) std.debug.print("unsynced {t} {d}, power loss at event {d} of the recovery: {s}\n", .{ unsynced, n, at, @errorName(err) });
                    return err;
                };
                stats.add(outcome, @intFromBool(advanced), 0);
            }
        } else return error.SweepTooLong;
    }
}

// ---------------------------------------------------------------------
// S1 step 3 (#370): power loss, ENOSPC and EIO at the primary's prepare
// sidecars.
// ---------------------------------------------------------------------

const cycle_xids = [_][16]u8{ @splat(0x51), @splat(0x52) };
const cycle_row = 900;

/// A prepare's sidecar: its directory, temporary file, write, sync, rename
/// and directory syncs, and a resolution's retirement of it (a rename on a
/// replication-enabled set).
const prepare_fail_tags = cellTags("prep") ++ ",prep-sidecar-fsync";
const prepare_loss_tags = prepare_fail_tags ++ ",prep-sidecar-durable";

/// `Job.prepareCycle` on a set of main and vector store `vec` (the export
/// tests' set): replication-enabled, where a resolution retires the
/// sidecar, or with replication disabled (`Context.plain`), where it
/// unlinks it.
const PrepareCycleScenario = struct {
    cell: Cell,
    set: export_tests.Set,
    plain: bool,

    const Context = struct { plain: bool };

    fn init(s: *PrepareCycleScenario, context: *const Context) !void {
        try s.cell.init();
        errdefer s.cell.deinit();
        s.set = .{};
        s.plain = context.plain;
        try s.set.create(s.cell.tmp.sub_path[0..]);
        var db = try export_tests.open(s.set.main);
        defer db.deinit();
        try export_tests.write(&db, 0);
        if (s.plain) try db.disableReplication() else _ = try export_tests.cut(&db);
    }
    fn deinit(s: *PrepareCycleScenario) void {
        s.cell.deinit();
    }
    fn job(s: *const PrepareCycleScenario) Job {
        return .{ .kind = .prepare_cycle, .main = s.set.main, .progress = s.cell.progress };
    }
    /// Each step the run reported is durable, and a step it did not report
    /// happened whole or not at all (`expectCycleOutcome`). Then every
    /// prepare still held is resolved as the run meant to, main holds the
    /// first prepare's row exactly when it committed, no hold is left, and
    /// a replication-enabled set's history cuts. Returns whether every step
    /// was reported.
    fn check(s: *PrepareCycleScenario, _: *const Context, complete: bool) !bool {
        const done = (try Reported.read(s.cell.progress)).cycle;
        if (complete) try testing.expectEqual(@as(u64, cycle_steps), done);
        var db = try export_tests.open(s.set.main);
        defer db.deinit();
        const first = try db.preparedOutcome(cycle_xids[0]);
        const second = try db.preparedOutcome(cycle_xids[1]);
        // The first: prepared at 1, committed at 3, forgotten at 5.
        try expectCycleOutcome(first, done, .{ .prepared = 1, .resolved = 3, .forgotten = 5 }, .committed);
        // The second: prepared at 2, aborted at 4.
        try expectCycleOutcome(second, done, .{ .prepared = 2, .resolved = 4, .forgotten = std.math.maxInt(u64) }, .aborted);
        if (first == .prepared) _ = try db.resolvePrepared(cycle_xids[0], .commit);
        if (second == .prepared) _ = try db.resolvePrepared(cycle_xids[1], .abort);
        {
            var stmt = try db.prepare("select count(*) from t where x = " ++ std.fmt.comptimePrint("{d}", .{cycle_row}));
            defer stmt.deinit();
            _ = try stmt.step();
            const committed = first != .unknown or done >= 3;
            try testing.expectEqual(@as(i64, @intFromBool(committed)), stmt.columnInt64(0));
        }
        const left = try db.preparedTransactions(testing.allocator);
        defer testing.allocator.free(left);
        try testing.expectEqual(@as(usize, 0), left.len);
        if (!s.plain) _ = try export_tests.cut(&db);
        return done == cycle_steps;
    }
};

/// The steps of `Job.prepareCycle` at which one id was prepared, resolved
/// and forgotten.
const CycleSteps = struct { prepared: u64, resolved: u64, forgotten: u64 };

/// `outcome` of an id with `steps` after a run that reported steps 1
/// through `done`: each reported step is durable, and the next step, not
/// reported, may have happened.
fn expectCycleOutcome(outcome: PreparedOutcome, done: u64, steps: CycleSteps, decided: PreparedOutcome) !void {
    const allowed: []const PreparedOutcome = if (done >= steps.forgotten)
        &.{.unknown}
    else if (done + 1 == steps.forgotten)
        &.{ decided, .unknown }
    else if (done >= steps.resolved)
        &.{decided}
    else if (done + 1 == steps.resolved)
        &.{ .prepared, decided }
    else if (done >= steps.prepared)
        &.{.prepared}
    else if (done + 1 == steps.prepared)
        &.{ .unknown, .prepared }
    else
        &.{.unknown};
    if (std.mem.indexOfScalar(PreparedOutcome, allowed, outcome) == null) {
        std.debug.print("after step {d}: outcome {s}\n", .{ done, @tagName(outcome) });
        return error.TestUnexpectedOutcome;
    }
}
const cycle_steps = 5;

test "S1 prepare sidecars: power loss, ENOSPC or EIO at each sidecar operation of a prepare, resolution and forget keeps every returned step, and the set goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    inline for (.{ false, true }) |plain| {
        const context: PrepareCycleScenario.Context = .{ .plain = plain };
        const label = if (plain) "prepare sidecars, plain" else "prepare sidecars, replication";
        const stats = try sweepCellPowerLoss(PrepareCycleScenario, &context, label, prepare_loss_tags, "");
        std.debug.print("{s}, power loss: {d} runs, {d} killed, {d} before the last step, {d} complete\n", .{ label, stats.runs, stats.killed, stats.at_start, stats.advanced });
        try testing.expect(stats.killed > 0 and stats.at_start > 0 and stats.advanced > 0);
        const faults = try sweepCellFailures(PrepareCycleScenario, &context, label, prepare_fail_tags);
        std.debug.print("{s}: {d} failed operations (ENOSPC and EIO)\n", .{ label, faults });
        try testing.expect(faults > 0);
    }
}

test "S1 prepare sidecars mutation: a sidecar left unsynced is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    inline for (.{ false, true }) |plain| {
        const context: PrepareCycleScenario.Context = .{ .plain = plain };
        try expectPowerLossCaught(PrepareCycleScenario, &context, prepare_loss_tags, "prep-sidecar-unsynced");
    }
}

// ---------------------------------------------------------------------
// #575 (S1, #370): a store bound on a replication-enabled set, its P3
// protection and the cut that starts its stream.
// ---------------------------------------------------------------------

/// The bind's named steps (`cwal_set.hit`), the stream start's, and the
/// cut's.
const bind_points = "bind-gate,bind-recorded,bind-prepared,bind-pending,bind-protected,bind-attached,bind-window,bind-committed,bind-checkpointed,repl-cut-started," ++ cut_loss_points;
/// Every durable write and sync of the bind and the cut: SQLite's commits
/// and checkpoints, the store's bytes 18/19 and its WAL renames
/// (raw-file-*, raw-dir-*), the archives, the cut log and the state.
const bind_fail_tags = transition_fail_tags ++ "," ++ cellTags("archive") ++ "," ++ cellTags("segment") ++ ",repl-state-write,repl-state-sync," ++ cellTags("own");
const bind_loss_tags = bind_fail_tags ++ "," ++ bind_points;

/// `Job.bindCycle` on the export tests' set after round 0 and a cut, with
/// a standby created from a bootstrap of that cut.
const BindScenario = struct {
    cell: Cell,
    set: export_tests.Set,
    store_buffer: [std.Io.Dir.max_path_bytes]u8,
    store: [:0]const u8,

    const Context = struct {};

    fn init(s: *BindScenario, _: *const Context) !void {
        try s.cell.init();
        errdefer s.cell.deinit();
        s.set = .{};
        try s.set.create(s.cell.tmp.sub_path[0..]);
        s.store = try testingDbPath(&s.store_buffer, s.cell.tmp.sub_path[0..], "img.zova");
        try zova.createVectorStore(s.store);
        var db = try export_tests.open(s.set.main);
        defer db.deinit();
        try export_tests.write(&db, 0);
        _ = try export_tests.cut(&db);
        _ = try db.exportBootstrap(s.set.bootstrap, null);
        try replication.Standby.create(s.set.standby, s.set.bootstrap);
    }
    fn deinit(s: *BindScenario) void {
        s.cell.deinit();
    }
    fn job(s: *const BindScenario) Job {
        return .{ .kind = .bind_cycle, .main = s.set.main, .store = s.store, .progress = s.cell.progress };
    }
    /// Each reported step is durable: the store is bound, holds `r0`, and
    /// the history has the reported cut. The store's file is protected
    /// exactly when the set lists it (an abandoned bind's candidate is
    /// unprotected by the open's reconcile). Then the bind and the write
    /// are retried as needed, a cut follows, and the standby, which knew
    /// nothing of the store, follows it and reads what the source reads.
    fn check(s: *BindScenario, _: *const Context, complete: bool) !bool {
        const reported = try Reported.read(s.cell.progress);
        const done = reported.cycle;
        if (complete) try testing.expectEqual(@as(u64, 3), done);
        var db = try export_tests.open(s.set.main);
        defer db.deinit();
        const listed = if (db.storeView(.vector, "img")) |_| true else |err| switch (err) {
            error.BoundStoreNotFound => false,
            else => return err,
        };
        if (done >= 1) try testing.expect(listed);
        try testing.expectEqual(listed, try cwal_set.isProtected(s.store));
        if (!listed) try db.bindNamedStore(.vector, "img", s.store);
        try testing.expect(try cwal_set.isProtected(s.store));
        const view = try (try db.storeView(.vector, "img")).vectors();
        if (!try view.hasVectorCollection("img")) try view.createVectorCollection("img", .{ .dimensions = 2, .metric = .l2 });
        const has = try view.hasVector("img", "r0");
        if (done >= 2) try testing.expect(has);
        if (!has) try view.putVector("img", "r0", .{ .f32 = &.{ 1, 2 } });
        try testing.expect((try db.historyPosition()).k >= reported.cut);
        _ = try export_tests.cut(&db);
        var follower = try replication.Standby.open(testing.allocator, s.set.standby);
        defer follower.close();
        // The cut the token named, and the cut reported, have the store
        // with `r0`: the first cut after the bind starts its stream.
        // A survivor (`sweepBindSurvivor`) may have taken the standby past
        // them already, having checked it against its own view.
        for ([_]u64{ reported.token, reported.cut }) |k| {
            if (k == 0 or k <= follower.positions().received.k) continue;
            try followTo(&db, &follower, k);
            try expectStandbyR0(s.set.standby);
        }
        try export_tests.follow(&db, &follower);
        try export_tests.expectSame(&db, s.set.standby, 1);
        try expectStandbyR0(s.set.standby);
        return done == 3;
    }
};

/// Receive and apply the source's envelopes after the standby's received
/// position through k.
fn followTo(source: *Database, follower: *replication.Standby, k: u64) !void {
    var at = follower.positions().received.k;
    while (at < k) {
        at += 1;
        const bytes = try source.readEnvelope(testing.allocator, follower.positions().received.history_id, at);
        defer testing.allocator.free(bytes);
        try follower.receive(bytes);
    }
    _ = try follower.apply(0);
    try testing.expectEqual(k, follower.positions().applied.k);
}

fn expectStandbyR0(path: [:0]const u8) !void {
    var reader = try Database.openWithOptions(path, .{ .read_only = true });
    defer reader.deinit();
    const view = (try reader.storeView(.vector, "img")).vectors() catch return error.StoreNotOnStandby;
    try testing.expect(try view.hasVector("img", "r0"));
}

test "#575 bind on an enabled set: a kill or power loss at each step of the bind, its protection and its first cut, and ENOSPC or EIO at each write, keep every returned step; the standby follows the store" {
    if (!cwal_set.available) return error.SkipZigTest;
    const context: BindScenario.Context = .{};
    const kills = try sweepCellKills(BindScenario, &context, "bind", bind_points);
    std.debug.print("bind, kill: {d} runs, {d} killed\n", .{ kills.runs, kills.killed });
    try testing.expect(kills.killed > 0);
    const stats = try sweepCellPowerLoss(BindScenario, &context, "bind", bind_loss_tags, "");
    std.debug.print("bind, power loss: {d} runs, {d} killed, {d} before the last step, {d} complete\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced });
    try testing.expect(stats.killed > 0 and stats.at_start > 0 and stats.advanced > 0);
    const faults = try sweepCellFailures(BindScenario, &context, "bind", bind_fail_tags);
    std.debug.print("bind: {d} failed operations (ENOSPC and EIO)\n", .{faults});
    try testing.expect(faults > 0);
}

/// The binder killed at each event tagged `tags` while another handle has
/// the set open. That handle survives: it commits to main (its death check
/// and fence recovery decide the dead bind), cuts, and a standby follows
/// it. A cut never has a commit that the recovery dropped: the standby has
/// the store exactly when the survivor lists it, and reads what it reads.
/// Then `BindScenario.check` from a fresh open.
fn sweepBindSurvivor(tags: [:0]const u8) !Stats {
    const context: BindScenario.Context = .{};
    var stats: Stats = .{};
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var s: BindScenario = undefined;
        try s.init(&context);
        defer s.deinit();
        const job = s.job();
        var at_buffer: [24]u8 = undefined;
        var outcome: Outcome = undefined;
        {
            var w = try export_tests.open(s.set.main);
            defer w.deinit();
            outcome = runChild(&.{ .{ "CWAL_CRASH_TAG", tags }, try crashAtEnv(&at_buffer, at) }, &job);
            if (outcome == .failed) return error.ChildFailed;
            w.exec("insert into t values (999, 'survivor')") catch |err| {
                std.debug.print("bind survivor, kill at event {d}: write {s}\n", .{ at, @errorName(err) });
                return err;
            };
            const listed = if (w.storeView(.vector, "img")) |_| true else |err| switch (err) {
                error.BoundStoreNotFound => false,
                else => return err,
            };
            if ((try Reported.read(s.cell.progress)).cycle >= 1) try testing.expect(listed);
            _ = try export_tests.cut(&w);
            var follower = try replication.Standby.open(testing.allocator, s.set.standby);
            defer follower.close();
            try export_tests.follow(&w, &follower);
            var reader = try Database.openWithOptions(s.set.standby, .{ .read_only = true });
            defer reader.deinit();
            const on_standby = if (reader.storeView(.vector, "img")) |_| true else |err| switch (err) {
                error.BoundStoreNotFound => false,
                else => return err,
            };
            if (on_standby != listed) {
                std.debug.print("bind survivor, kill at event {d}: listed {}, on the standby {}\n", .{ at, listed, on_standby });
                return error.StandbyDiffers;
            }
        }
        _ = s.check(&context, outcome == .finished) catch |err| {
            std.debug.print("bind survivor, kill at event {d}: {s}\n", .{ at, @errorName(err) });
            return err;
        };
        stats.add(outcome, 0, 0);
        if (outcome == .finished) return stats;
    }
    return error.SweepTooLong;
}

test "#575 bind killed at each event while another handle has the set open: the survivor's cuts never have a commit its recovery dropped" {
    if (!cwal_set.available) return error.SkipZigTest;
    const stats = try sweepBindSurvivor(bind_loss_tags);
    std.debug.print("bind with a survivor, kill: {d} runs, {d} killed\n", .{ stats.runs, stats.killed });
    try testing.expect(stats.killed > 0);
}

test "#705 bind killed at each event: another open handle still disables and enables replication" {
    if (!cwal_set.available) return error.SkipZigTest;
    const context: BindScenario.Context = .{};
    var killed: usize = 0;
    for (1..max_runs) |at| {
        var s: BindScenario = undefined;
        try s.init(&context);
        defer s.deinit();
        const job = s.job();
        var db = try export_tests.open(s.set.main);
        defer db.deinit();
        var at_buffer: [24]u8 = undefined;
        const outcome = runChild(&.{ .{ "CWAL_CRASH_TAG", bind_loss_tags }, try crashAtEnv(&at_buffer, at) }, &job);
        if (outcome == .failed) return error.ChildFailed;
        errdefer std.debug.print("bind, then an enable, kill at event {d}\n", .{at});
        try db.disableReplication();
        // The dead bind's store may still have a WAL of its own: it is not
        // one that a deleted database left.
        try db.enableReplication(.{});
        try testing.expect(db.replicationEnabled());
        try export_tests.write(&db, 1);
        if (outcome == .finished) {
            std.debug.print("bind, then an enable, kill: {d} killed\n", .{killed});
            return testing.expect(killed > 0);
        }
        killed += 1;
    }
    return error.SweepTooLong;
}

// ---------------------------------------------------------------------------
// A store that a dead bind or a stale list names, bound to another database
// since (#710)
// ---------------------------------------------------------------------------

/// Two databases, `a` and `b`, and one store file that both bind in turn.
const OwnerScenario = struct {
    cell: Cell,
    buffers: [4][std.Io.Dir.max_path_bytes]u8,
    a: [:0]const u8,
    b: [:0]const u8,
    store: [:0]const u8,
    spare: [:0]const u8,

    /// How `b` ended after it bound the store.
    const End = enum { committed, checkpointed, closed, open };

    fn init(s: *OwnerScenario, a_replicates: bool, b_replicates: bool) !void {
        try s.cell.init();
        errdefer s.cell.deinit();
        const dir = s.cell.tmp.sub_path[0..];
        s.a = try testingDbPath(&s.buffers[0], dir, "a.zova");
        s.b = try testingDbPath(&s.buffers[1], dir, "b.zova");
        s.store = try testingDbPath(&s.buffers[2], dir, "img.zova");
        s.spare = try testingDbPath(&s.buffers[3], dir, "spare.zova");
        try zova.createVectorStore(s.store);
        try zova.createObjectStore(s.spare);
        for ([_][:0]const u8{ s.a, s.b }, [_]bool{ a_replicates, b_replicates }) |path, replicates| {
            var db = try Database.create(path);
            defer db.deinit();
            if (replicates) try db.enableReplication(.{});
        }
    }
    fn deinit(s: *OwnerScenario) void {
        s.cell.deinit();
    }
    fn job(s: *const OwnerScenario, main: [:0]const u8) Job {
        return .{ .kind = .bind_cycle, .main = main, .store = s.store, .progress = s.cell.progress };
    }
    fn kill(s: *const OwnerScenario, main: [:0]const u8, point: [:0]const u8) !void {
        const j = s.job(main);
        try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", point }}, &j));
    }
    /// Move the marker numbers of the database at `path` past the other's.
    fn advance(s: *const OwnerScenario, path: [:0]const u8) !void {
        var db = try export_tests.open(path);
        defer db.deinit();
        for (0..6) |_| {
            try db.bindNamedStore(.object, "spare", s.spare);
            try db.unbindNamedStore(.object, "spare");
            if (db.replicationEnabled()) _ = try export_tests.cut(&db);
        }
    }
    /// `b` binds the store and ends as `end` says. The handle if it stays
    /// open.
    fn bindB(s: *const OwnerScenario, end: End) !?Database {
        return s.bindAs(end, "");
    }
    /// `bindB` of a store that `a` still lists, as earlier releases bound it.
    fn takeB(s: *const OwnerScenario, end: End) !?Database {
        return s.bindAs(end, "bind-over-listed");
    }
    fn bindAs(s: *const OwnerScenario, end: End, mutation: [:0]const u8) !?Database {
        switch (end) {
            .committed, .checkpointed => {
                const point: [:0]const u8 = if (end == .committed) "bind-committed" else "bind-checkpointed";
                const j = s.job(s.b);
                try testing.expectEqual(Outcome.killed, runChild(&.{ .{ "CWAL_MUTATE", mutation }, .{ "CWAL_KILL", point } }, &j));
            },
            .closed, .open => {
                var db = try export_tests.open(s.b);
                errdefer db.deinit();
                {
                    cwal_child.setHooks(&.{.{ "CWAL_MUTATE", mutation }});
                    defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
                    try db.bindNamedStore(.vector, "img", s.store);
                }
                const view = try (try db.storeView(.vector, "img")).vectors();
                // The first database may have written it before its death.
                if (!try view.hasVectorCollection("img")) try view.createVectorCollection("img", .{ .dimensions = 2, .metric = .l2 });
                try view.putVector("img", "r0", .{ .f32 = &.{ 1, 2 } });
                if (end == .open) return db;
                db.deinit();
            },
        }
        return null;
    }
    /// `b` has the store, with what it wrote, and still writes it.
    fn checkB(s: *const OwnerScenario, end: End, live: ?*Database) !void {
        var own: ?Database = null;
        defer if (own) |*db| db.deinit();
        const db = live orelse blk: {
            own = try export_tests.open(s.b);
            break :blk &own.?;
        };
        const view = try (try db.storeView(.vector, "img")).vectors();
        if (end == .closed or end == .open) {
            try testing.expect(try view.hasVector("img", "r0"));
        } else try view.createVectorCollection("img", .{ .dimensions = 2, .metric = .l2 });
        try view.putVector("img", "r1", .{ .f32 = &.{ 3, 4 } });
        try testing.expect(try view.hasVector("img", "r1"));
        try testing.expectEqual(db.replicationEnabled(), try cwal_set.isProtected(s.store));
    }
    /// Bind the store as `img`, and commit over it and store `t`, whose
    /// marker names it then: an unbind of `img` writes `t` as well.
    fn fillPair(db: *Database, store: [:0]const u8) !void {
        try db.bindNamedStore(.vector, "img", store);
        const img = try (try db.storeView(.vector, "img")).vectors();
        const other = try (try db.storeView(.vector, "t")).vectors();
        try img.createVectorCollection("mine", .{ .dimensions = 2, .metric = .l2 });
        try db.begin();
        try img.putVector("mine", "r", .{ .f32 = &.{ 1, 2 } });
        try other.putVector("mine", "r", .{ .f32 = &.{ 1, 2 } });
        try db.commit();
    }
    /// Give `a` store `t`, and with `bound` the shared store as well
    /// (`fillPair`).
    fn addPair(s: *const OwnerScenario, bound: bool) !void {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try testingDbPath(&buffer, s.cell.tmp.sub_path[0..], "t.zova");
        try zova.createVectorStore(path);
        var db = try export_tests.open(s.a);
        defer db.deinit();
        try db.exec("create table t(x)");
        try db.bindNamedStore(.vector, "t", path);
        try (try (try db.storeView(.vector, "t")).vectors()).createVectorCollection("mine", .{ .dimensions = 2, .metric = .l2 });
        if (bound) try fillPair(&db, s.store);
        if (db.replicationEnabled()) _ = try export_tests.cut(&db);
    }
    /// `a`'s unbind dies half written; not `bound`: after it bound the
    /// store, all in main's WAL.
    fn tearUnbind(s: *const OwnerScenario, bound: bool) !void {
        const j: Job = .{ .kind = .torn_unbind, .main = s.a, .store = if (bound) "" else s.store, .progress = s.cell.progress };
        try testing.expectEqual(Outcome.killed, runChild(&.{}, &j));
    }
    /// `a` still has the store and what it wrote to it, and writes both.
    fn checkPair(s: *const OwnerScenario) !void {
        for ([_]bool{ true, false }) |read_only| {
            var db = try Database.openWithOptions(s.a, .{ .read_only = read_only, .busy_timeout_ms = 5000 });
            defer db.deinit();
            const img = try (try db.storeView(.vector, "img")).vectors();
            const other = try (try db.storeView(.vector, "t")).vectors();
            try testing.expect(try img.hasVector("mine", "r") and try other.hasVector("mine", "r"));
            if (read_only) continue;
            try db.begin();
            try img.putVector("mine", "r2", .{ .f32 = &.{ 1, 2 } });
            try other.putVector("mine", "r2", .{ .f32 = &.{ 1, 2 } });
            try db.commit();
            try testing.expectEqual(db.replicationEnabled(), try cwal_set.isProtected(s.store));
        }
    }
    /// The commit of a `write_pair` job.
    fn writeLast(db: *Database) !void {
        try writePair(db, "last");
    }
    /// A commit over main and the store.
    fn writePair(db: *Database, comptime id: [:0]const u8) !void {
        const img = try (try db.storeView(.vector, "img")).vectors();
        try db.begin();
        try db.exec("insert into t values('" ++ id ++ "')");
        try img.putVector("mine", id, .{ .f32 = &.{ 1, 2 } });
        try db.commit();
    }
    /// A commit over main, the store and `t`.
    fn writeAll(db: *Database) !void {
        try db.begin();
        try db.exec("insert into t values('last')");
        for ([_][]const u8{ "img", "t" }) |name| try (try (try db.storeView(.vector, name)).vectors()).putVector("mine", "last", .{ .f32 = &.{ 1, 2 } });
        try db.commit();
    }
    fn killWrite(s: *const OwnerScenario, point: [:0]const u8) !void {
        const j: Job = .{ .kind = .write_pair, .main = s.a, .progress = s.cell.progress };
        try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", point }}, &j));
    }
    /// `checkLast`, then again once a commit of `a` was torn: that open
    /// checks every marker, and the store's record names `a` by then.
    fn checkLastTwice(s: *const OwnerScenario) !void {
        try s.checkLast(true);
        try s.killWrite("sync-m0");
        try s.checkLast(true);
    }
    fn hasLast(db: *Database, part: enum { main, store }) !bool {
        if (part == .store) return (try (try db.storeView(.vector, "img")).vectors()).hasVector("mine", "last");
        var stmt = try db.prepare("select count(*) from t where x = 'last'");
        defer stmt.deinit();
        _ = try stmt.step();
        return stmt.columnInt64(0) != 0;
    }
    /// `a` has both parts of that commit or neither, and both if `there`.
    fn checkLast(s: *const OwnerScenario, there: bool) !void {
        var db = try export_tests.open(s.a);
        defer db.deinit();
        const main = try hasLast(&db, .main);
        try testing.expectEqual(main, try hasLast(&db, .store));
        if (there and !main) return error.LostCommit;
    }
    /// `a` lists the store, which is another database's: every open is
    /// refused, names the store and leaves its files alone.
    fn checkRefused(s: *const OwnerScenario) !void {
        const before = try storeFiles(testing.allocator, s.store);
        defer testing.allocator.free(before);
        for ([_]bool{ true, false, true, false }) |read_only| {
            _ = zova.takeErrorDetail(error.MemberOwned);
            if (Database.openWithOptions(s.a, .{ .read_only = read_only, .busy_timeout_ms = 5000 })) |opened| {
                var db = opened;
                db.deinit();
                return error.NotRefused;
            } else |err| if (err != error.MemberOwned) return err;
            try expectDetail(error.MemberOwned, &.{s.store});
        }
        const after = try storeFiles(testing.allocator, s.store);
        defer testing.allocator.free(after);
        try testing.expect(std.mem.eql(u8, before, after));
    }
    /// `a` opens read-only and for writing without the store, and binds
    /// another one.
    fn checkA(s: *const OwnerScenario) !void {
        for ([_]bool{ true, false }) |read_only| {
            var db = try Database.openWithOptions(s.a, .{ .read_only = read_only, .busy_timeout_ms = 5000 });
            defer db.deinit();
            try testing.expectError(error.BoundStoreNotFound, db.storeView(.vector, "img"));
            if (read_only) continue;
            try db.exec("create table if not exists after_a(x)");
            try db.bindNamedStore(.object, "spare2", s.spare);
            try db.unbindNamedStore(.object, "spare2");
        }
    }
};

/// The bytes of every file of the store at `path`, for a comparison.
fn storeFiles(a: std.mem.Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for ([_][]const u8{ "", "-wal", cwal_set.hidden_wal_suffix, "-cwal-own" }) |suffix| {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ path, suffix });
        const bytes = std.Io.Dir.cwd().readFileAlloc(testing.io, name, a, .limited(64 << 20)) catch |err| switch (err) {
            error.FileNotFound => {
                try out.appendSlice(a, "absent;");
                continue;
            },
            else => return err,
        };
        defer a.free(bytes);
        // An open creates an empty WAL.
        if (bytes.len == 0) {
            try out.appendSlice(a, "absent;");
            continue;
        }
        try out.print(a, "{s} {d};", .{ suffix, bytes.len });
        try out.appendSlice(a, bytes);
    }
    return out.toOwnedSlice(a);
}

fn expectUnchangedByA(s: *const OwnerScenario) !void {
    const before = try storeFiles(testing.allocator, s.store);
    defer testing.allocator.free(before);
    try s.checkA();
    const after = try storeFiles(testing.allocator, s.store);
    defer testing.allocator.free(after);
    try testing.expect(std.mem.eql(u8, before, after));
}

/// `a`'s bind dies at `point`, `b` binds the store and ends as `end`, then
/// `a` opens.
fn deadBindThenOther(a_replicates: bool, b_replicates: bool, point: [:0]const u8, end: OwnerScenario.End) !void {
    var s: OwnerScenario = undefined;
    try s.init(a_replicates, b_replicates);
    defer s.deinit();
    try s.advance(s.b);
    try s.kill(s.a, point);
    // After `bind-committed` the first database lists the store, in its WAL.
    const listed = std.mem.eql(u8, point, "bind-committed");
    var live = if (listed) try s.takeB(end) else try s.bindB(end);
    defer if (live) |*db| db.deinit();
    try expectUnchangedByA(&s);
    try s.checkB(end, if (live) |*db| db else null);
}

const all_ends = [_]OwnerScenario.End{ .committed, .checkpointed, .closed, .open };

test "#710 a dead bind's store bound to another database since: neither database loses it, and both open" {
    if (!cwal_set.available) return error.SkipZigTest;
    var failed: usize = 0;
    for ([_]bool{ false, true }) |a_replicates| for ([_]bool{ false, true }) |b_replicates| {
        for ([_][:0]const u8{ "bind-pending", "bind-attached", "bind-window", "bind-committed" }) |point| {
            // A replicating database protected the store by then, so nobody
            // else can bind it before that database's next open.
            if (a_replicates and !std.mem.eql(u8, point, "bind-pending")) continue;
            for (all_ends) |end| deadBindThenOther(a_replicates, b_replicates, point, end) catch |err| {
                failed += 1;
                std.debug.print("#710 a replicates={} b replicates={} a dies at {s}, b {t}: {t}\n", .{ a_replicates, b_replicates, point, end, err });
            };
        }
    };
    try testing.expectEqual(@as(usize, 0), failed);
}

/// `deadBindThenOther` of two replicating databases, while the first one's
/// check for the store fails.
fn deadBindUnsure(end: OwnerScenario.End, sticky: bool, mutation: []const u8) !void {
    var s: OwnerScenario = undefined;
    try s.init(true, true);
    defer s.deinit();
    try s.advance(s.b);
    try s.kill(s.a, "bind-pending");
    var live = try s.bindB(end);
    defer if (live) |*db| db.deinit();
    const before = try storeFiles(testing.allocator, s.store);
    defer testing.allocator.free(before);
    {
        // The bind above resets the hooks.
        cwal.fault.mutate = mutation;
        cwal.fault.fail_tag = "check-dead-bind";
        cwal.fault.fail_at = 1;
        cwal.fault.fail_sticky = sticky;
        cwal.fault.fail_seen = 0;
        defer {
            cwal.fault.mutate = "";
            cwal.fault.fail_tag = null;
            cwal.fault.fail_at = 0;
            cwal.fault.fail_sticky = false;
        }
        const result = export_tests.open(s.a);
        const after = try storeFiles(testing.allocator, s.store);
        defer testing.allocator.free(after);
        try testing.expect(std.mem.eql(u8, before, after));
        try testing.expect(cwal.fault.failSeen() > 0);
        try testing.expectError(error.CantOpen, result);
    }
    try expectUnchangedByA(&s);
    try s.checkB(end, if (live) |*db| db else null);
}

test "#920 a dead bind's store is left alone when the check for it fails" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (all_ends) |end| for ([_]bool{ false, true }) |sticky| {
        errdefer std.debug.print("#920 b {t}, every later check fails: {}\n", .{ end, sticky });
        try deadBindUnsure(end, sticky, "");
    };
    if (deadBindUnsure(.closed, false, "unsure-dead-bind")) |_| return error.MutationMissed else |_| {}
}

test "#710 an unbound store bound to another database since: the first database's stale list does not touch it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var failed: usize = 0;
    for ([_]bool{ false, true }) |b_replicates| for (all_ends) |end| {
        var s: OwnerScenario = undefined;
        try s.init(false, b_replicates);
        defer s.deinit();
        {
            var db = try export_tests.open(s.a);
            defer db.deinit();
            try db.bindNamedStore(.vector, "img", s.store);
        }
        try s.advance(s.b);
        const j: Job = .{ .kind = .unbind_cycle, .main = s.a, .store = s.store, .progress = s.cell.progress };
        try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", "unbind-committed" }}, &j));
        var live = try s.bindB(end);
        defer if (live) |*db| db.deinit();
        const result = if (expectUnchangedByA(&s)) |_| s.checkB(end, if (live) |*db| db else null) else |err| err;
        result catch |err| {
            failed += 1;
            std.debug.print("#710 unbind, b replicates={} b {t}: {t}\n", .{ b_replicates, end, err });
        };
    };
    try testing.expectEqual(@as(usize, 0), failed);
}

test "#710 an unbind that died with its store plain again: the next open leaves another database's protected store alone" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (all_ends) |end| {
        var s: OwnerScenario = undefined;
        try s.init(true, true);
        defer s.deinit();
        {
            var db = try export_tests.open(s.a);
            defer db.deinit();
            try db.bindNamedStore(.vector, "img", s.store);
        }
        const j: Job = .{ .kind = .unbind_cycle, .main = s.a, .store = s.store, .progress = s.cell.progress };
        try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", "unbind-unprotected" }}, &j));
        errdefer std.debug.print("#710 unbind-unprotected, b {t}\n", .{end});
        var live = try s.bindB(end);
        defer if (live) |*db| db.deinit();
        try expectUnchangedByA(&s);
        try s.checkB(end, if (live) |*db| db else null);
    }
}

fn unbindJob(s: *const OwnerScenario) Job {
    return .{ .kind = .unbind_cycle, .main = s.a, .store = s.store, .progress = s.cell.progress };
}

test "#710 a torn unbind, its store bound to another database since: the first one is refused, names the store and changes nothing of it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var failed: usize = 0;
    for ([_]bool{ false, true }) |b_replicates| for (all_ends) |end| {
        var s: OwnerScenario = undefined;
        try s.init(false, b_replicates);
        defer s.deinit();
        try s.addPair(true);
        try s.advance(s.b);
        // This database's own copy of the store, for the way back.
        const own = try std.Io.Dir.cwd().readFileAlloc(testing.io, s.store, testing.allocator, .limited(64 << 20));
        defer testing.allocator.free(own);
        try s.tearUnbind(true);
        var live = try s.takeB(end);
        const refused = s.checkRefused();
        const kept = s.checkB(end, if (live) |*db| db else null);
        if (live) |*db| db.deinit();
        const back = if (moveDatabase(s.store, s.spare, false)) |_| blk: {
            try @import("zova_test_support.zig").testingNextFileTime();
            try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = s.store, .data = own });
            // The set died, and the copy has another modification time: it
            // counts as a replaced store until a relocation accepts it.
            if (Database.open(s.a)) |opened| {
                var db = opened;
                db.deinit();
                break :blk error.NotRefused;
            } else |err| if (err != error.CommitSetNeedsRepair) break :blk err;
            try expectDetail(error.CommitSetNeedsRepair, &.{ s.store, "changed or replaced outside Zova" });
            _ = Database.relocateStores(s.a, &.{.{ .kind = .vector, .name = "img", .path = s.store }}, .{}) catch |err| break :blk err;
            break :blk s.checkPair();
        } else |err| err;
        for ([_]anyerror!void{ refused, kept, back }, [_][]const u8{ "a refused", "b", "a with its own copy" }) |result, what| result catch |err| {
            failed += 1;
            std.debug.print("#710 torn unbind, b replicates={} b {t}, {s}: {t}\n", .{ b_replicates, end, what, err });
        };
    };
    try testing.expectEqual(@as(usize, 0), failed);
}

test "#710 a finished unbind that wrote another store too, its store bound to another database since: both open" {
    if (!cwal_set.available) return error.SkipZigTest;
    var failed: usize = 0;
    for ([_]bool{ false, true }) |b_replicates| for (all_ends) |end| {
        var s: OwnerScenario = undefined;
        try s.init(false, b_replicates);
        defer s.deinit();
        try s.addPair(true);
        try s.advance(s.b);
        const j = unbindJob(&s);
        try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", "unbind-committed" }}, &j));
        var live = try s.bindB(end);
        defer if (live) |*db| db.deinit();
        const result = if (expectUnchangedByA(&s)) |_| s.checkB(end, if (live) |*db| db else null) else |err| err;
        result catch |err| {
            failed += 1;
            std.debug.print("#710 unbind over a pair, b replicates={} b {t}: {t}\n", .{ b_replicates, end, err });
        };
    };
    try testing.expectEqual(@as(usize, 0), failed);
}

test "#710 a torn unbind that nobody followed: the first database keeps the store" {
    if (!cwal_set.available) return error.SkipZigTest;
    var failed: usize = 0;
    for ([_]enum { stays, renamed, copied }{ .stays, .renamed, .copied }) |moves| for ([_]bool{ false, true }) |unlisted| {
        var s: OwnerScenario = undefined;
        try s.init(false, false);
        defer s.deinit();
        try s.addPair(!unlisted);
        try s.tearUnbind(!unlisted);
        try testing.expectEqual(!unlisted, try listsInFile(s.a));
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (moves != .stays) {
            const moved = try testingDbPath(&buffer, s.cell.tmp.sub_path[0..], "moved.zova");
            try moveDatabase(s.a, moved, moves == .copied);
            s.a = moved;
        }
        cwal.last_recovery = "";
        const result = s.checkPair();
        try testing.expectEqualStrings("rollback", cwal.last_recovery);
        result catch |err| {
            failed += 1;
            std.debug.print("#710 torn unbind alone, {t}, only in the WAL={}: {t}\n", .{ moves, unlisted, err });
        };
    };
    try testing.expectEqual(@as(usize, 0), failed);
}

test "#710 an unbind of a replicating database that died: no other database can bind the store before it is plain again" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |b_replicates| for ([_][:0]const u8{ "sync-m0", "unbind-window", "unbind-committed", "unbind-checkpointed" }) |point| {
        const torn = std.mem.eql(u8, point, "sync-m0");
        errdefer std.debug.print("#710 replicating unbind dies at {s}, b replicates={}\n", .{ point, b_replicates });
        var s: OwnerScenario = undefined;
        try s.init(true, b_replicates);
        defer s.deinit();
        try s.addPair(true);
        const j = unbindJob(&s);
        if (torn) try s.tearUnbind(true) else try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", point }}, &j));
        // The store keeps the replicating layout until the unbind is final.
        try testing.expect(try cwal_set.isProtected(s.store));
        const before = try storeFiles(testing.allocator, s.store);
        defer testing.allocator.free(before);
        _ = zova.takeErrorDetail(error.BoundStoreInvalid);
        try testing.expectError(error.BoundStoreInvalid, s.bindB(.closed));
        try expectDetail(error.BoundStoreInvalid, &.{ s.store, "replication-enabled set" });
        const after = try storeFiles(testing.allocator, s.store);
        defer testing.allocator.free(after);
        try testing.expect(std.mem.eql(u8, before, after));
        if (torn or std.mem.eql(u8, point, "unbind-window")) {
            try s.checkPair();
            continue;
        }
        {
            var a = try export_tests.open(s.a);
            defer a.deinit();
            try testing.expectError(error.BoundStoreNotFound, a.storeView(.vector, "img"));
        }
        try testing.expect(!try cwal_set.isProtected(s.store));
        _ = try s.bindB(.closed);
        try s.checkB(.closed, null);
    };
}

/// `a`'s bind dies at an event, or loses power there. `b` binds the store
/// next, and then `a` opens. If `a` lists the store, `b`'s bind is refused
/// and `a` has it; otherwise nothing of `b`'s is lost, and `a` opens
/// without it.
const TakenScenario = struct {
    s: OwnerScenario,

    const Context = struct { a_replicates: bool, b_replicates: bool, survivor: bool = false };

    fn init(t: *TakenScenario, context: *const Context) !void {
        try t.s.init(context.a_replicates, context.b_replicates);
        errdefer t.s.deinit();
        try t.s.advance(t.s.b);
    }
    fn deinit(t: *TakenScenario) void {
        t.s.deinit();
    }
    fn job(t: *const TakenScenario) Job {
        return t.s.job(t.s.a);
    }
    fn check(t: *TakenScenario, context: *const Context, complete: bool) !bool {
        const s = &t.s;
        if (complete) return true;
        const before = try storeFiles(testing.allocator, s.store);
        defer testing.allocator.free(before);
        const bound = if (s.bindB(.closed)) |_| true else |err| switch (err) {
            // `a` had protected it.
            error.BoundStoreInvalid => if (context.a_replicates) false else return err,
            error.MemberOwned => false,
            else => return err,
        };
        if (!bound) {
            const after = try storeFiles(testing.allocator, s.store);
            defer testing.allocator.free(after);
            // A refused bind changes nothing, its owner record included.
            try testing.expect(std.mem.eql(u8, before, after));
            // Closed again before the next bind: the handle may keep the
            // store until main's checkpoint.
            const listed = blk: {
                var a = try export_tests.open(s.a);
                defer a.deinit();
                break :blk if (a.storeView(.vector, "img")) |_| true else |err| switch (err) {
                    error.BoundStoreNotFound => false,
                    else => return err,
                };
            };
            try testing.expectEqual(listed and context.a_replicates, try cwal_set.isProtected(s.store));
            if ((try Reported.read(s.cell.progress)).cycle >= 1) try testing.expect(listed);
            if (listed) return true;
            _ = try s.bindB(.closed);
        } else {
            const taken = try storeFiles(testing.allocator, s.store);
            defer testing.allocator.free(taken);
            try testing.expect((try Reported.read(s.cell.progress)).cycle == 0);
            try s.checkA();
            const after = try storeFiles(testing.allocator, s.store);
            defer testing.allocator.free(after);
            try testing.expect(std.mem.eql(u8, taken, after));
        }
        try s.checkB(.closed, null);
        return false;
    }
};

fn tableExists(db: anytype, name: []const u8) !bool {
    var stmt = db.prepare("select 1 from sqlite_schema where type = 'table' and name = ?1") catch |err| return if (err == error.Corrupt) true else err;
    defer stmt.deinit();
    try stmt.bindText(1, name);
    return (stmt.step() catch |err| return if (err == error.Corrupt) true else err) == .row;
}

/// Whether the database file at `path`, without its WAL, has the store's
/// row, or is part old and part new after a kill in the checkpoint that
/// writes it.
fn listsInFile(path: [:0]const u8) !bool {
    var db = try cwal_set.openImmutable(path);
    defer db.deinit();
    // The first bind of a database creates the table.
    if (!try tableExists(&db, "_zova_bound_stores")) return false;
    var stmt = db.prepare("select count(*) from _zova_bound_stores where name = 'img'") catch |err| return if (err == error.Corrupt) true else err;
    defer stmt.deinit();
    _ = stmt.step() catch |err| return if (err == error.Corrupt) true else err;
    return stmt.columnInt64(0) != 0;
}

test "#710 a bind killed or without power at each event, its store bound elsewhere next: the first database's open changes no byte of the store" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |a_replicates| {
        const context: TakenScenario.Context = .{ .a_replicates = a_replicates, .b_replicates = !a_replicates };
        const kills = try sweepCellKills(TakenScenario, &context, "taken store", bind_loss_tags);
        const losses = try sweepCellPowerLoss(TakenScenario, &context, "taken store", bind_loss_tags, "");
        std.debug.print("taken store, a replicates={}: {d} kills, {d} power losses\n", .{ a_replicates, kills.killed, losses.killed });
        try testing.expect(kills.killed > 0 and losses.killed > 0);
    }
}

/// `a`'s dead bind left its key, and `b`'s own bind of the store dies at an
/// event, or loses power there. Both open next, `a` first: every step `b`
/// reported is there, and the store is protected exactly while `b`
/// replicates and has it.
const TakerScenario = struct {
    s: OwnerScenario,

    const Context = TakenScenario.Context;

    fn init(t: *TakerScenario, context: *const Context) !void {
        try t.s.init(context.a_replicates, context.b_replicates);
        errdefer t.s.deinit();
        try t.s.advance(t.s.a);
        try t.s.kill(t.s.a, "bind-pending");
    }
    fn deinit(t: *TakerScenario) void {
        t.s.deinit();
    }
    fn job(t: *const TakerScenario) Job {
        return t.s.job(t.s.b);
    }
    fn check(t: *TakerScenario, _: *const Context, complete: bool) !bool {
        const s = &t.s;
        const done = (try Reported.read(s.cell.progress)).cycle;
        if (complete) try testing.expectEqual(@as(u64, 3), done);
        if (done >= 1) try expectUnchangedByA(s) else try s.checkA();
        var db = try export_tests.open(s.b);
        defer db.deinit();
        const listed = if (db.storeView(.vector, "img")) |_| true else |err| switch (err) {
            error.BoundStoreNotFound => false,
            else => return err,
        };
        if (done >= 1) try testing.expect(listed);
        if (!listed) {
            try testing.expect(!try cwal_set.isProtected(s.store));
            try db.bindNamedStore(.vector, "img", s.store);
        }
        try testing.expectEqual(db.replicationEnabled(), try cwal_set.isProtected(s.store));
        const view = try (try db.storeView(.vector, "img")).vectors();
        if (done >= 2) try testing.expect(try view.hasVector("img", "r0"));
        if (!try view.hasVectorCollection("img")) try view.createVectorCollection("img", .{ .dimensions = 2, .metric = .l2 });
        try view.putVector("img", "r1", .{ .f32 = &.{ 3, 4 } });
        return done == 3;
    }
};

test "#710 the second database's bind killed or without power at each event: it loses no reported step to the first one's open" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |b_replicates| {
        const context: TakerScenario.Context = .{ .a_replicates = !b_replicates, .b_replicates = b_replicates };
        const kills = try sweepCellKills(TakerScenario, &context, "taking bind", bind_loss_tags);
        const losses = try sweepCellPowerLoss(TakerScenario, &context, "taking bind", bind_loss_tags, "");
        std.debug.print("taking bind, b replicates={}: {d} kills, {d} power losses\n", .{ b_replicates, kills.killed, losses.killed });
        try testing.expect(kills.killed > 0 and losses.killed > 0);
        const faults = try sweepCellFailures(TakerScenario, &context, "taking bind", bind_fail_tags);
        try testing.expect(faults > 0);
    }
}

test "#710 another handle of the first database survives its bind's death: it goes on without the store once another database bound it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |follow_first| {
        var at: u64 = 1;
        while (at <= max_runs) : (at += 1) {
            var s: OwnerScenario = undefined;
            try s.init(false, true);
            defer s.deinit();
            try s.advance(s.b);
            errdefer std.debug.print("#710 survivor, follows first={}, kill at event {d}\n", .{ follow_first, at });
            var outcome: Outcome = undefined;
            var bound = false;
            {
                var w = try export_tests.open(s.a);
                defer w.deinit();
                const j = s.job(s.a);
                var at_buffer: [24]u8 = undefined;
                outcome = runChild(&.{ .{ "CWAL_CRASH_TAG", bind_loss_tags }, try crashAtEnv(&at_buffer, at) }, &j);
                if (outcome == .failed) return error.ChildFailed;
                if (follow_first) try w.exec("create table w1(x)");
                bound = if (s.bindB(.closed)) |_| true else |err| switch (err) {
                    // The survivor has the store attached, or lists it.
                    error.MemberOwned => false,
                    else => return err,
                };
                const before = try storeFiles(testing.allocator, s.store);
                defer testing.allocator.free(before);
                try w.exec("create table w2(x)");
                if (bound) {
                    const after = try storeFiles(testing.allocator, s.store);
                    defer testing.allocator.free(after);
                    try testing.expect(std.mem.eql(u8, before, after));
                }
            }
            if (bound) {
                try expectUnchangedByA(&s);
                try s.checkB(.closed, null);
            }
            if (outcome == .finished) break;
        } else return error.SweepTooLong;
    }
}

test "#710 a database moved after its bind died" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |a_replicates| for ([_]bool{ false, true }) |copied| {
        for ([_][:0]const u8{ "bind-pending", "bind-protected", "bind-attached", "bind-window" }) |point| {
            if (!a_replicates and std.mem.eql(u8, point, "bind-protected")) continue;
            errdefer std.debug.print("#710 moved a, replicates={} copied={} a dies at {s}\n", .{ a_replicates, copied, point });
            var s: OwnerScenario = undefined;
            try s.init(a_replicates, false);
            defer s.deinit();
            try s.kill(s.a, point);
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const moved = try testingDbPath(&buffer, s.cell.tmp.sub_path[0..], "moved.zova");
            try moveDatabase(s.a, moved, copied);
            s.a = moved;
            // Nobody else took the store: the bind is undone as at the old
            // path, and the store can be bound again.
            try s.checkA();
            try testing.expect(!try cwal_set.isProtected(s.store));
            _ = try s.bindB(.closed);
            try expectUnchangedByA(&s);
            try s.checkB(.closed, null);
        }
    };
}

/// The store's record as if the database it names had had the inode number
/// that `a`'s main, a file created after the record, has now.
fn reuseInode(s: *const OwnerScenario) !void {
    var name_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "{s}-cwal-own", .{s.store});
    const cwd = std.Io.Dir.cwd();
    const record = try cwd.readFileAlloc(testing.io, name, testing.allocator, .limited(4096));
    defer testing.allocator.free(record);
    const written = (try cwd.statFile(testing.io, name, .{})).mtime;
    const path_end = std.mem.lastIndexOfScalar(u8, record[0 .. record.len - 1], '\n').?;
    try testing.expect(std.mem.endsWith(u8, record[0..path_end], "b.zova"));
    const id = cwal.fileId(s.a.ptr).?;
    var buffer: [4096]u8 = undefined;
    const reused = try std.fmt.bufPrint(&buffer, "{s}\n{d}:{d}\n", .{ record[0..path_end], id.dev, id.ino });
    try cwd.writeFile(testing.io, .{ .sub_path = name, .data = reused });
    var file = try cwd.openFile(testing.io, name, .{ .mode = .read_write });
    defer file.close(testing.io);
    try file.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = written } });
}

/// `a`'s bind or unbind of the store dies at `point`. `b` binds the store,
/// commits to it and ends as `end`. Then `b` is deleted, and `a` is moved by
/// a copy that gets the inode number `b` had: `a` must not take the store for
/// its own.
fn reusedInode(b_replicates: bool, point: [:0]const u8, end: ListedEnd) !void {
    var s: OwnerScenario = undefined;
    try s.init(false, b_replicates);
    defer s.deinit();
    const unbind = std.mem.startsWith(u8, point, "unbind");
    if (unbind) {
        {
            var db = try export_tests.open(s.a);
            defer db.deinit();
            try db.bindNamedStore(.vector, "img", s.store);
        }
        const j = unbindJob(&s);
        try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", point }}, &j));
    } else try s.kill(s.a, point);
    {
        var swapped = s;
        std.mem.swap([:0]const u8, &swapped.a, &swapped.b);
        try end.prepare(&swapped);
    }
    try deleteDatabase(s.b);
    // A file system's clock may stand still for some milliseconds.
    try std.Io.sleep(testing.io, .fromMilliseconds(50), .awake);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const moved = try testingDbPath(&buffer, s.cell.tmp.sub_path[0..], "moved.zova");
    try moveDatabase(s.a, moved, true);
    s.a = moved;
    try reuseInode(&s);
    const before = try storeFiles(testing.allocator, s.store);
    defer testing.allocator.free(before);
    // Nothing shows whose the commits in the store's WAL are, so a dead
    // bind's key does not take them.
    if (end == .died and !unbind) {
        try testing.expectError(error.CommitSetNeedsRepair, Database.open(s.a));
        try expectDetail(error.CommitSetNeedsRepair, &.{s.store});
    } else try s.checkA();
    const after = try storeFiles(testing.allocator, s.store);
    defer testing.allocator.free(after);
    try testing.expect(std.mem.eql(u8, before, after));
}

test "#710 a deleted database whose inode number another one's main got: the other one leaves the store alone" {
    if (!cwal_set.available) return error.SkipZigTest;
    var failed: usize = 0;
    for ([_]bool{ false, true }) |b_replicates| for ([_][:0]const u8{ "bind-pending", "bind-attached", "unbind-committed" }) |point| for ([_]ListedEnd{ .closed, .died }) |end| {
        reusedInode(b_replicates, point, end) catch |err| {
            failed += 1;
            std.debug.print("#710 inode, b replicates={} a dies at {s}, b {t}: {t}\n", .{ b_replicates, point, end, err });
        };
    };
    try testing.expectEqual(@as(usize, 0), failed);
}

test "#710 mutation: the inode number alone taken for a moved database is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "own-inode-only" }});
    defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
    if (reusedInode(false, "bind-pending", .closed)) |_| return error.MutationNotCaught else |_| {}
}

test "#710 a database and its store moved together after the bind died: the store can be bound at its new place" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][:0]const u8{ "bind-pending", "bind-protected", "bind-attached", "bind-window" }) |point| {
        errdefer std.debug.print("#710 moved a and store, a dies at {s}\n", .{point});
        var s: OwnerScenario = undefined;
        try s.init(true, false);
        defer s.deinit();
        try s.kill(s.a, point);
        var buffers: [2][std.Io.Dir.max_path_bytes]u8 = undefined;
        const a = try testingDbPath(&buffers[0], s.cell.tmp.sub_path[0..], "moved.zova");
        const store = try testingDbPath(&buffers[1], s.cell.tmp.sub_path[0..], "moved-img.zova");
        try moveDatabase(s.a, a, false);
        try moveDatabase(s.store, store, false);
        s.a = a;
        s.store = store;
        try s.checkA();
        var db = try export_tests.open(s.a);
        defer db.deinit();
        try db.bindNamedStore(.vector, "img", s.store);
        const view = try (try db.storeView(.vector, "img")).vectors();
        try view.createVectorCollection("img", .{ .dimensions = 2, .metric = .l2 });
    }
}

/// Rename every file of the database at `from`, or copy them to new files
/// and delete the old ones, as a move across file systems does.
fn moveDatabase(from: []const u8, to: []const u8, copied: bool) !void {
    const cwd = std.Io.Dir.cwd();
    const dir_path = std.fs.path.dirname(from).?;
    var dir = try cwd.openDir(testing.io, dir_path, .{ .iterate = true });
    defer dir.close(testing.io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| testing.allocator.free(name);
        names.deinit(testing.allocator);
    }
    const base = std.fs.path.basename(from);
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| if (std.mem.startsWith(u8, entry.name, base)) try names.append(testing.allocator, try testing.allocator.dupe(u8, entry.name));
    for (names.items) |name| {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const target = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ std.fs.path.basename(to), name[base.len..] });
        const stat = try dir.statFile(testing.io, name, .{});
        if (copied and stat.kind == .file) {
            try dir.copyFile(name, dir, target, testing.io, .{});
            try dir.deleteFile(testing.io, name);
        } else try dir.rename(name, dir, target, testing.io);
    }
}

/// `a`'s open dies in the recovery that drops its torn unbind and lists its
/// stores again; the next open finishes it.
const TornScenario = struct {
    s: OwnerScenario,

    const Context = struct { bound: bool };

    fn init(t: *TornScenario, context: *const Context) !void {
        try t.s.init(false, false);
        errdefer t.s.deinit();
        try t.s.addPair(context.bound);
        try t.s.tearUnbind(context.bound);
    }
    fn deinit(t: *TornScenario) void {
        t.s.deinit();
    }
    fn job(t: *const TornScenario) Job {
        return .{ .kind = .open, .main = t.s.a, .progress = t.s.cell.progress };
    }
    fn check(t: *TornScenario, _: *const Context, _: bool) !bool {
        try t.s.checkPair();
        return true;
    }
};

const torn_tags = "recover-begin,recover-truncate,recover-fsync,recover-reset-shm";

test "#710 the recovery of a torn unbind killed or without power at each event: the next open finishes it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |bound| {
        const context: TornScenario.Context = .{ .bound = bound };
        const kills = try sweepCellKills(TornScenario, &context, "torn unbind", torn_tags);
        const losses = try sweepCellPowerLoss(TornScenario, &context, "torn unbind", torn_tags, "");
        std.debug.print("torn unbind, in main's file={}: {d} kills, {d} power losses\n", .{ bound, kills.killed, losses.killed });
        try testing.expect(kills.killed >= 5 and losses.killed >= 5);
    }
}

test "#710 mutation: the list of a torn unbind kept is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    var s: OwnerScenario = undefined;
    try s.init(false, false);
    defer s.deinit();
    try s.addPair(false);
    try s.tearUnbind(false);
    {
        cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "torn-list-kept" }});
        defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
        try testing.expectError(error.CommitSetNeedsRepair, Database.open(s.a));
    }
    try s.checkPair();
}

test "#710 mutations: a claim before the record is read, a record that is not synced and a dead activation kept are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    const context: TakerScenario.Context = .{ .a_replicates = false, .b_replicates = true };
    try expectPowerLossCaught(TakerScenario, &context, bind_loss_tags, "claim-record-unsynced");
    for ([_]struct { [:0]const u8, [:0]const u8 }{
        .{ "claim-before-record", "bind-pending" },
        .{ "taken-activation-kept", "bind-committed" },
    }) |case| {
        const mutation, const point = case;
        var s: OwnerScenario = undefined;
        try s.init(false, false);
        defer s.deinit();
        try s.advance(s.b);
        try s.kill(s.a, point);
        _ = try s.takeB(.closed);
        const before = try storeFiles(testing.allocator, s.store);
        defer testing.allocator.free(before);
        const open_job: Job = .{ .kind = .open, .main = s.a, .progress = s.cell.progress };
        const outcome = runChild(&.{.{ "CWAL_MUTATE", mutation }}, &open_job);
        const after = try storeFiles(testing.allocator, s.store);
        defer testing.allocator.free(after);
        if (outcome == .finished and std.mem.eql(u8, before, after)) {
            std.debug.print("mutation {s} not caught\n", .{mutation});
            return error.MutationNotCaught;
        }
    }
}

// ---------------------------------------------------------------------------
// A bind beside a deleted database's WAL (#706), and a disable after a dead
// bind (#707)
// ---------------------------------------------------------------------------

/// A WAL with frames at the replication name of `path`, as a deleted
/// replicating database leaves one.
fn leaveWal(path: []const u8) !void {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const name = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ path, cwal_set.hidden_wal_suffix });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = name, .data = &@as([4096]u8, @splat(7)) });
}

fn deleteLeftWal(path: []const u8) !void {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.Io.Dir.cwd().deleteFile(testing.io, try std.fmt.bufPrint(&buffer, "{s}{s}", .{ path, cwal_set.hidden_wal_suffix }));
}

fn expectDetail(err: anyerror, parts: []const []const u8) !void {
    const detail = zova.takeErrorDetail(err) orelse return error.NoDetail;
    for (parts) |part| if (!@import("zova_test_support.zig").testingDetailHas(detail, part)) {
        std.debug.print("no \"{s}\" in: {s}\n", .{ part, detail });
        return error.TestUnexpectedResult;
    };
}

// ---------------------------------------------------------------------------
// A store that a closed database still lists (#716)
// ---------------------------------------------------------------------------

/// How `a` ended, with the store bound.
const ListedEnd = enum {
    closed,
    /// Its last commit, over main and the store, is in their WALs.
    died,
    /// That commit is in main's WAL only.
    torn,

    fn prepare(end: ListedEnd, s: *const OwnerScenario) !void {
        try s.addPair(true);
        const point: [:0]const u8 = switch (end) {
            .closed => {
                var db = try export_tests.open(s.a);
                defer db.deinit();
                return OwnerScenario.writeLast(&db);
            },
            .died => "pair-written",
            .torn => "sync-m0",
        };
        try s.killWrite(point);
    }
};

/// The files of both databases' mains and of the store.
fn listedFiles(s: *const OwnerScenario) ![3][]u8 {
    var out: [3][]u8 = undefined;
    for (&out, [_][]const u8{ s.a, s.b, s.store }, 0..) |*bytes, path, done| {
        bytes.* = storeFiles(testing.allocator, path) catch |err| {
            for (out[0..done]) |earlier| testing.allocator.free(earlier);
            return err;
        };
    }
    return out;
}

/// Fails, and says where, if a file differs between `before` and now.
fn expectListedUnchanged(s: *const OwnerScenario, before: [3][]u8) !void {
    const after = try listedFiles(s);
    defer freeListed(after);
    for (before, after, [_][]const u8{ "a", "b", "the store" }) |old, now, what| {
        const at = std.mem.findDiff(u8, old, now) orelse continue;
        std.debug.print("files of {s} changed: {d} bytes, now {d}, first at {d}\n", .{ what, old.len, now.len, at });
        return error.FilesChanged;
    }
}

fn freeListed(files: [3][]u8) void {
    for (files) |bytes| testing.allocator.free(bytes);
}

/// `b`'s bind of the store fails with `MemberOwned`, names the store and `a`
/// and changes no file.
fn expectBindRefused(s: *const OwnerScenario, store: [:0]const u8) !void {
    var db = try export_tests.open(s.b);
    defer db.deinit();
    // A first bind creates the database's own table of stores.
    try testing.expectError(error.MemberOwned, db.bindNamedStore(.vector, "img", store));
    const before = try listedFiles(s);
    defer freeListed(before);
    for (0..2) |_| {
        _ = zova.takeErrorDetail(error.MemberOwned);
        if (db.bindNamedStore(.vector, "img", store)) |_| return error.NotRefused else |err| if (err != error.MemberOwned) return err;
        try expectDetail(error.MemberOwned, &.{ store, s.a });
    }
    try expectListedUnchanged(s, before);
    // The handle goes on.
    try db.exec("create table if not exists after_b(x)");
}

test "#716 a bind of a store that a closed or dead database lists fails, names both files and changes nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var failed: usize = 0;
    for ([_]bool{ false, true }) |b_replicates| for ([_]ListedEnd{ .closed, .died, .torn }) |end| {
        var s: OwnerScenario = undefined;
        try s.init(false, b_replicates);
        defer s.deinit();
        try end.prepare(&s);
        const refused = expectBindRefused(&s, s.store);
        const kept = s.checkLast(end != .torn);
        for ([_]anyerror!void{ refused, kept, s.checkPair() }, [_][]const u8{ "b", "a's last commit", "a" }) |result, what| result catch |err| {
            failed += 1;
            std.debug.print("#716 a {t}, b replicates={}, {s}: {t}\n", .{ end, b_replicates, what, err });
        };
    };
    try testing.expectEqual(@as(usize, 0), failed);
}

/// `b`'s refused bind of a store that `a` lists, in a child whose operations
/// fail one by one: the files of `a` and of the store stay as they were.
const RefusedScenario = struct {
    s: OwnerScenario,
    before: [2][]u8,

    const Context = struct { end: ListedEnd, b_replicates: bool };

    fn init(t: *RefusedScenario, context: *const Context) !void {
        try t.s.init(false, context.b_replicates);
        errdefer t.s.deinit();
        try context.end.prepare(&t.s);
        t.before[0] = try storeFiles(testing.allocator, t.s.a);
        errdefer testing.allocator.free(t.before[0]);
        t.before[1] = try storeFiles(testing.allocator, t.s.store);
    }
    fn deinit(t: *RefusedScenario) void {
        for (t.before) |bytes| testing.allocator.free(bytes);
        t.s.deinit();
    }
    fn job(t: *const RefusedScenario) Job {
        return t.s.job(t.s.b);
    }
    fn check(t: *RefusedScenario, context: *const Context, _: bool) !bool {
        try testing.expectEqual(@as(u64, 0), (try Reported.read(t.s.cell.progress)).cycle);
        for (t.before, [_][]const u8{ t.s.a, t.s.store }) |before, path| {
            const after = try storeFiles(testing.allocator, path);
            defer testing.allocator.free(after);
            if (!std.mem.eql(u8, before, after)) return error.FilesChanged;
        }
        try t.s.checkLast(context.end != .torn);
        try t.s.checkPair();
        return true;
    }
};

const refused_fail_tags = bind_fail_tags ++ ",read-db,read-wal,open-db,open-wal";

test "#716 a refused bind whose operations fail changes nothing of a closed first database and its store" {
    try sweepRefusedFaults(.closed);
}

test "#716 a refused bind whose operations fail changes nothing of a first database that died, and its store" {
    try sweepRefusedFaults(.died);
}

test "#716 a refused bind whose operations fail changes nothing of a first database with a torn commit, and its store" {
    try sweepRefusedFaults(.torn);
}

fn sweepRefusedFaults(end: ListedEnd) !void {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |b_replicates| {
        errdefer std.debug.print("#716 refused bind, a {t}, b replicates={}\n", .{ end, b_replicates });
        const context: RefusedScenario.Context = .{ .end = end, .b_replicates = b_replicates };
        var faults: usize = 0;
        // Both kinds take the same paths: one combination runs both.
        const kinds: []const [:0]const u8 = if (end == .closed and !b_replicates) &.{ "io", "full" } else &.{"io"};
        for (kinds) |kind| {
            var n: usize = 1;
            while (n <= max_runs) : (n += 1) {
                var t: RefusedScenario = undefined;
                try t.init(&context);
                defer t.deinit();
                const j = t.job();
                var n_buffer: [24]u8 = undefined;
                const outcome = runChild(&.{ .{ "CWAL_FAIL_TAG", refused_fail_tags }, .{ "CWAL_FAIL_AT", try std.fmt.bufPrintSentinel(&n_buffer, "{d}", .{n}, 0) }, .{ "CWAL_FAIL_KIND", kind } }, &j);
                errdefer std.debug.print("#716 operation {d} fails, {s}\n", .{ n, kind });
                _ = try t.check(&context, false);
                // Without a failed operation, the child ends with the bind's
                // `MemberOwned`.
                if (outcome == .failed) break;
                try testing.expectEqual(Outcome.finished, outcome);
                faults += 1;
            } else return error.SweepTooLong;
        }
        std.debug.print("#716 refused bind, a {t}, b replicates={}: {d} failed operations\n", .{ end, b_replicates, faults });
        try testing.expect(faults > 0);
    }
}

test "#716 a bind beside the open first database: refused while it lists the store, and not noticed by it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ true, false }) |listed| {
        errdefer std.debug.print("#716 beside an open a, listed={}\n", .{listed});
        var s: OwnerScenario = undefined;
        try s.init(false, false);
        defer s.deinit();
        try s.addPair(true);
        var a = try export_tests.open(s.a);
        defer a.deinit();
        if (!listed) try a.unbindNamedStore(.vector, "img");
        try a.exec("insert into t values('before')");
        var reader = try Database.openWithOptions(s.a, .{ .read_only = true });
        defer reader.deinit();
        try reader.exec("begin");
        try testing.expectEqual(@as(i64, 1), try rowsOf(&reader));
        // Its open write goes on over the bind.
        try a.begin();
        try a.exec("insert into t values('during')");
        const before = try storeFiles(testing.allocator, s.a);
        defer testing.allocator.free(before);
        const store_before = try storeFiles(testing.allocator, s.store);
        defer testing.allocator.free(store_before);
        var b = try Database.openWithOptions(s.b, .{ .busy_timeout_ms = 200 });
        defer b.deinit();
        if (listed) {
            try testing.expectError(error.MemberOwned, b.bindNamedStore(.vector, "img", s.store));
            const after = try storeFiles(testing.allocator, s.store);
            defer testing.allocator.free(after);
            try testing.expect(std.mem.eql(u8, store_before, after));
        } else try b.bindNamedStore(.vector, "img", s.store);
        const after = try storeFiles(testing.allocator, s.a);
        defer testing.allocator.free(after);
        try testing.expect(std.mem.eql(u8, before, after));
        try testing.expectEqual(@as(i64, 1), try rowsOf(&reader));
        try a.commit();
        try testing.expectEqual(@as(i64, 1), try rowsOf(&reader));
        try reader.exec("commit");
        try testing.expectEqual(@as(i64, 2), try rowsOf(&reader));
        if (listed) try (try (try a.storeView(.vector, "img")).vectors()).putVector("mine", "r3", .{ .f32 = &.{ 1, 2 } });
    }
}

fn rowsOf(db: *Database) !i64 {
    var stmt = try db.prepare("select count(*) from t");
    defer stmt.deinit();
    _ = try stmt.step();
    return stmt.columnInt64(0);
}

test "#716 only a path where nothing is lets the bind go ahead: any other file there, or one that cannot be read, refuses it" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Case = enum { empty, text, sqlite, directory, no_permission, link_to_itself, gone };
    for ([_][:0]const u8{ "", "listed-any-file" }) |mutation| for (std.enums.values(Case)) |case| {
        if (mutation.len != 0 and case != .sqlite) continue;
        if (builtin.os.tag == .windows and (case == .no_permission or case == .link_to_itself)) continue;
        errdefer std.debug.print("#716 at the first database's path: {t}, mutation '{s}'\n", .{ case, mutation });
        var s: OwnerScenario = undefined;
        try s.init(false, false);
        defer s.deinit();
        try ListedEnd.prepare(.closed, &s);
        const cwd = std.Io.Dir.cwd();
        if (builtin.os.tag != .windows and case == .no_permission) {
            try cwd.setFilePermissions(testing.io, s.a, .fromMode(0), .{});
            // The superuser reads it all the same.
            if (cwd.openFile(testing.io, s.a, .{})) |file| {
                file.close(testing.io);
                continue;
            } else |_| {}
        } else try deleteDatabase(s.a);
        switch (case) {
            .empty, .text => try cwd.writeFile(testing.io, .{ .sub_path = s.a, .data = if (case == .empty) "" else &@as([4096]u8, @splat('x')) }),
            .sqlite => {
                try cwd.writeFile(testing.io, .{ .sub_path = s.a, .data = "" });
                var other = try @import("sqlite.zig").Database.openWithFlags(s.a, .read_write);
                defer other.deinit();
                try other.exec("create table t(x)");
            },
            .directory => try cwd.createDir(testing.io, s.a, .default_dir),
            .link_to_itself => try cwd.symLink(testing.io, std.fs.path.basename(s.a), s.a, .{}),
            .no_permission, .gone => {},
        }
        var db = try export_tests.open(s.b);
        defer db.deinit();
        const before = try storeFiles(testing.allocator, s.store);
        defer testing.allocator.free(before);
        cwal_child.setHooks(&.{.{ "CWAL_MUTATE", mutation }});
        const result = db.bindNamedStore(.vector, "img", s.store);
        cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
        if (case == .gone or mutation.len != 0) {
            try result;
            continue;
        }
        try testing.expectError(error.MemberOwned, result);
        try expectDetail(error.MemberOwned, &.{ s.store, s.a });
        const after = try storeFiles(testing.allocator, s.store);
        defer testing.allocator.free(after);
        try testing.expect(std.mem.eql(u8, before, after));
        if (builtin.os.tag != .windows and case == .no_permission) {
            try cwd.setFilePermissions(testing.io, s.a, .fromMode(0o600), .{});
            try s.checkPair();
        }
    };
}

test "#716 a moved database whose store another database bound since is refused, names the store and keeps its data" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]ListedEnd{ .closed, .died, .torn }) |end| for ([_]bool{ false, true }) |copied| {
        for ([_][:0]const u8{ "", "bind-recorded", "bind-prepared", "bind-pending", "bind-attached", "bind-window" }) |point| {
            errdefer std.debug.print("#716 moved a, {t}, copied={}, b dies at '{s}'\n", .{ end, copied, point });
            var s: OwnerScenario = undefined;
            try s.init(false, false);
            defer s.deinit();
            try end.prepare(&s);
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const moved = try testingDbPath(&buffer, s.cell.tmp.sub_path[0..], "moved.zova");
            try moveDatabase(s.a, moved, copied);
            s.a = moved;
            if (point.len != 0) {
                try s.kill(s.b, point);
                // The first open at a new path writes it into the record of
                // the database's own file, and nothing else.
                const store_before = try storeFiles(testing.allocator, s.store);
                defer testing.allocator.free(store_before);
                if (export_tests.open(s.a)) |opened| {
                    var db = opened;
                    db.deinit();
                } else |err| {
                    try testing.expectEqual(error.CommitSetNeedsRepair, err);
                    const store_after = try storeFiles(testing.allocator, s.store);
                    defer testing.allocator.free(store_after);
                    try testing.expect(std.mem.eql(u8, store_before, store_after));
                }
                _ = try checkDamaged(&s, end);
                continue;
            }
            _ = try s.bindB(.closed);
            try s.checkRefused();
            const before = try listedFiles(&s);
            defer freeListed(before);
            {
                var db = try Database.openRefusedCwalSetForSalvageWithExtensions(s.a, .{});
                defer db.deinit();
                try testing.expect(try OwnerScenario.hasLast(&db, .main));
                try testing.expectError(error.BoundStoreNotFound, db.storeView(.vector, "img"));
            }
            try expectListedUnchanged(&s, before);
            // The store has what it held, for its new database.
            var b = try export_tests.open(s.b);
            defer b.deinit();
            const view = try (try b.storeView(.vector, "img")).vectors();
            try testing.expect(try view.hasVector("mine", "r"));
            try testing.expectEqual(end != .torn, try view.hasVector("mine", "last"));
        }
    };
}

test "#716 a closed database that another program wrote, its store's marker reset: it stays refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    const sqlite = @import("sqlite.zig");
    for ([_]bool{ true, false }) |before_bind| for ([_]bool{ true, false }) |in_wal| {
        errdefer std.debug.print("#716 written by another program, before the bind={}, in the WAL={}\n", .{ before_bind, in_wal });
        var s: OwnerScenario = undefined;
        try s.init(false, false);
        defer s.deinit();
        try ListedEnd.prepare(.closed, &s);
        const j = s.job(s.b);
        const env = [_][2][:0]const u8{ .{ "CWAL_MUTATE", "bind-over-listed" }, .{ "CWAL_KILL", "bind-prepared" } };
        if (!before_bind) try testing.expectEqual(Outcome.killed, runChild(&env, &j));
        // Not in the same tick of the file system clock as the close (`FileStamp`).
        try std.Io.sleep(testing.io, .fromMilliseconds(50), .awake);
        {
            // One commit over both files, of which only this one's part is
            // there, as a program that died in it leaves them.
            var raw = try sqlite.Database.openWithFlags(s.a, .read_write);
            defer raw.deinit();
            if (in_wal) _ = sqlite.c.sqlite3_db_config(raw.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
            try raw.exec("insert into t values('elsewhere')");
        }
        if (before_bind) try testing.expectEqual(Outcome.killed, runChild(&env, &j));
        try testing.expect(try checkDamaged(&s, .closed) == .refused);
    };
}

test "#716 a store that a dead bind committed is the first database's" {
    if (!cwal_set.available) return error.SkipZigTest;
    var s: OwnerScenario = undefined;
    try s.init(false, false);
    defer s.deinit();
    // The store's row is in main's WAL only.
    try s.kill(s.a, "bind-committed");
    try testing.expect(!try listsInFile(s.a));
    try expectBindRefused(&s, s.store);
}

test "#716 a torn unbind: no other database can bind the store, before and after the first one's next open" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ true, false }) |in_file| {
        errdefer std.debug.print("#716 torn unbind, in main's file={}\n", .{in_file});
        var s: OwnerScenario = undefined;
        try s.init(false, false);
        defer s.deinit();
        try s.addPair(in_file);
        try s.tearUnbind(in_file);
        try expectBindRefused(&s, s.store);
        try s.checkPair();
        try expectBindRefused(&s, s.store);
    }
}

test "#716 the store of a deleted database, a copy of a store and one whose name another database took can be bound" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]ListedEnd{ .closed, .died }) |end| for ([_]enum { deleted, replaced, copy }{ .deleted, .replaced, .copy }) |case| {
        errdefer std.debug.print("#716 way out, a {t}, {t}\n", .{ end, case });
        // The copy would lack what the dead one's WAL holds.
        if (case == .copy and end == .died) continue;
        var s: OwnerScenario = undefined;
        try s.init(false, false);
        defer s.deinit();
        try end.prepare(&s);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const aside = try testingDbPath(&buffer, s.cell.tmp.sub_path[0..], "aside.zova");
        var store = s.store;
        if (case == .copy) {
            for ([_][]const u8{ "", "-cwal-own" }) |suffix| {
                var names: [2][std.Io.Dir.max_path_bytes]u8 = undefined;
                const cwd = std.Io.Dir.cwd();
                try cwd.copyFile(try std.fmt.bufPrint(&names[0], "{s}{s}", .{ s.store, suffix }), cwd, try std.fmt.bufPrint(&names[1], "{s}{s}", .{ aside, suffix }), testing.io, .{});
            }
            store = aside;
        } else {
            try deleteDatabase(s.a);
            if (case == .replaced) {
                var other = try Database.create(s.a);
                other.deinit();
            }
        }
        var db = try export_tests.open(s.b);
        defer db.deinit();
        try db.bindNamedStore(.vector, "img", store);
        const view = try (try db.storeView(.vector, "img")).vectors();
        try testing.expect(try view.hasVector("mine", "r"));
        if (end == .died) try testing.expect(try view.hasVector("mine", "last"));
        if (case == .copy) try s.checkPair();
    };
}

test "#716 a store moved with its record is still the first database's" {
    if (!cwal_set.available) return error.SkipZigTest;
    var s: OwnerScenario = undefined;
    try s.init(false, false);
    defer s.deinit();
    try s.addPair(true);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const moved = try testingDbPath(&buffer, s.cell.tmp.sub_path[0..], "moved-img.zova");
    try moveDatabase(s.store, moved, false);
    var db = try export_tests.open(s.b);
    defer db.deinit();
    try testing.expectError(error.MemberOwned, db.bindNamedStore(.vector, "img", moved));
    try expectDetail(error.MemberOwned, &.{ moved, s.a });
}

/// Before #716 a bind took a store that another database still listed, and a
/// bind that died or failed left it that way. `a` then has its last commit
/// whole, or is refused and says which store, twice the same; a salvage reads
/// what both files hold.
fn checkDamaged(s: *const OwnerScenario, end: ListedEnd) !enum { opened, refused } {
    const before = try listedFiles(s);
    defer freeListed(before);
    // A bind of a replicating database can leave the store protected, which
    // only a writer undoes.
    const protected = try cwal_set.isProtected(s.store);
    for ([_]bool{ !(protected and end == .closed), false, true, false }) |read_only| {
        _ = zova.takeErrorDetail(error.CommitSetNeedsRepair);
        if (Database.openWithOptions(s.a, .{ .read_only = read_only, .busy_timeout_ms = 5000 })) |opened| {
            var db = opened;
            db.deinit();
            try s.checkLast(end != .torn);
            try s.checkPair();
            return .opened;
        } else |err| if (err != error.CommitSetNeedsRepair) return err;
        try expectDetail(error.CommitSetNeedsRepair, &.{s.store});
        try expectListedUnchanged(s, before);
    }
    var db = try Database.openRefusedCwalSetForSalvageWithExtensions(s.a, .{});
    defer db.deinit();
    if (!try OwnerScenario.hasLast(&db, .main)) return error.SalvageLacksMain;
    if (try OwnerScenario.hasLast(&db, .store) != (end != .torn)) return error.SalvageStore;
    return .refused;
}

test "#716 a store that an earlier release's bind took from its database, the bind dead or failed: no part of a commit is dropped" {
    if (!cwal_set.available) return error.SkipZigTest;
    var failed: usize = 0;
    var refused: usize = 0;
    var opened: usize = 0;
    for ([_]ListedEnd{ .closed, .died, .torn }) |end| for ([_]bool{ false, true }) |b_replicates| {
        // A step of zero dies at a point; the others fail at that step.
        var step: usize = 0;
        const points = [_][:0]const u8{ "bind-recorded", "bind-prepared", "bind-pending", "bind-attached", "bind-window" };
        while (step < points.len + 80) : (step += 1) {
            var s: OwnerScenario = undefined;
            try s.init(false, b_replicates);
            defer s.deinit();
            try end.prepare(&s);
            var n_buffer: [24]u8 = undefined;
            const j = s.job(s.b);
            if (step < points.len) {
                try testing.expectEqual(Outcome.killed, runChild(&.{ .{ "CWAL_MUTATE", "bind-over-listed" }, .{ "CWAL_KILL", points[step] } }, &j));
            } else {
                const n = try std.fmt.bufPrintSentinel(&n_buffer, "{d}", .{step - points.len + 1}, 0);
                _ = runChild(&.{ .{ "CWAL_MUTATE", "bind-over-listed" }, .{ "CWAL_FAIL_TAG", bind_fail_tags }, .{ "CWAL_FAIL_AT", n }, .{ "CWAL_FAIL_KIND", "full" } }, &j);
                // The bind finished: the store is `b`'s.
                if ((try Reported.read(s.cell.progress)).cycle != 0) break;
            }
            if (checkDamaged(&s, end)) |how| {
                if (how == .refused) refused += 1 else opened += 1;
                // No commit can be torn.
                if (end == .closed and how != .opened) {
                    failed += 1;
                    std.debug.print("#716 a {t}, b replicates={}, step {d}: refused\n", .{ end, b_replicates, step });
                }
            } else |err| {
                failed += 1;
                std.debug.print("#716 a {t}, b replicates={}, step {d}: {t}\n", .{ end, b_replicates, step, err });
            }
        } else return error.SweepTooLong;
    };
    std.debug.print("#716 damaged stores: {d} opened, {d} refused\n", .{ opened, refused });
    try testing.expectEqual(@as(usize, 0), failed);
    try testing.expect(opened > 0 and refused > 0);
}

/// `a` died in a commit over its two stores, which only the shared one has:
/// its marker alone shows that.
fn tearStores(s: *const OwnerScenario) !void {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, s.cell.tmp.sub_path[0..], "t.zova");
    try zova.createVectorStore(path);
    {
        var db = try export_tests.open(s.a);
        defer db.deinit();
        for ([_][]const u8{ "img", "t" }, [_][:0]const u8{ s.store, path }) |name, file| {
            try db.bindNamedStore(.vector, name, file);
            try (try (try db.storeView(.vector, name)).vectors()).createVectorCollection("mine", .{ .dimensions = 2, .metric = .l2 });
        }
    }
    const j: Job = .{ .kind = .write_stores, .main = s.a, .progress = s.cell.progress };
    try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", "sync-m1" }}, &j));
}

/// `a` opens without any part of that commit (true), or is refused with the
/// store's name (false).
fn opensWithoutTorn(s: *const OwnerScenario) !bool {
    _ = zova.takeErrorDetail(error.CommitSetNeedsRepair);
    var db = export_tests.open(s.a) catch |err| {
        if (err != error.CommitSetNeedsRepair) return err;
        try expectDetail(err, &.{s.store});
        return false;
    };
    defer db.deinit();
    for ([_][]const u8{ "img", "t" }) |name| {
        if (try (try (try db.storeView(.vector, name)).vectors()).hasVector("mine", "last")) return error.HalfCommit;
    }
    return true;
}

test "#716 a store with a torn commit that no other file has, bound by an earlier release: the set does not open with half of it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var refused: usize = 0;
    for ([_][:0]const u8{ "", "bind-recorded", "bind-prepared", "bind-pending", "bind-window" }) |point| {
        errdefer std.debug.print("#716 torn over the stores, b dies at '{s}'\n", .{point});
        var s: OwnerScenario = undefined;
        try s.init(false, false);
        defer s.deinit();
        try tearStores(&s);
        if (point.len != 0) {
            const j = s.job(s.b);
            try testing.expectEqual(Outcome.killed, runChild(&.{ .{ "CWAL_MUTATE", "bind-over-listed" }, .{ "CWAL_KILL", point } }, &j));
        }
        // The second open gives the same result.
        const opened = try opensWithoutTorn(&s);
        try testing.expectEqual(opened, try opensWithoutTorn(&s));
        if (point.len == 0) try testing.expect(opened);
        if (!opened) refused += 1;
    }
    try testing.expect(refused >= 3);
}

/// `a` closed, and a bind of `b` died once it had put the store's marker back
/// to 0. `a`'s next open dies at an event, or loses power there.
const ResetScenario = struct {
    s: OwnerScenario,

    const Context = struct {};

    fn init(t: *ResetScenario, _: *const Context) !void {
        try t.s.init(false, false);
        errdefer t.s.deinit();
        try ListedEnd.prepare(.closed, &t.s);
        const j = t.s.job(t.s.b);
        try testing.expectEqual(Outcome.killed, runChild(&.{ .{ "CWAL_MUTATE", "bind-over-listed" }, .{ "CWAL_KILL", "bind-prepared" } }, &j));
    }
    fn deinit(t: *ResetScenario) void {
        t.s.deinit();
    }
    fn job(t: *const ResetScenario) Job {
        return .{ .kind = .open, .main = t.s.a, .progress = t.s.cell.progress };
    }
    fn check(t: *ResetScenario, _: *const Context, _: bool) !bool {
        try t.s.checkLastTwice();
        try t.s.checkPair();
        return true;
    }
};

const reset_tags = "recover-restore-marker,recover-marker-restored,snap-synced,recover-begin,recover-truncate,recover-fsync,recover-reset-shm," ++ cellTags("own");

test "#716 the repair of a store's marker killed or without power at each event: the next open has the whole commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    const context: ResetScenario.Context = .{};
    for ([_][:0]const u8{ "recover-restore-marker", "recover-marker-restored", "snap-synced", "recover-begin" }) |point| {
        errdefer std.debug.print("#716 repair killed at {s}\n", .{point});
        var t: ResetScenario = undefined;
        try t.init(&context);
        defer t.deinit();
        const j = t.job();
        try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", point }}, &j));
        _ = try t.check(&context, false);
    }
    const kills = try sweepCellKills(ResetScenario, &context, "reset marker", reset_tags);
    const losses = try sweepCellPowerLoss(ResetScenario, &context, "reset marker", reset_tags, "");
    std.debug.print("reset marker: {d} kills, {d} power losses\n", .{ kills.killed, losses.killed });
    try testing.expect(kills.killed >= 3 and losses.killed >= 3);
}

test "#631 mutation changed-by-repair: a killed repair of a store's marker looks like a replaced store" {
    if (!cwal_set.available) return error.SkipZigTest;
    const context: ResetScenario.Context = .{};
    // The claim of the store forgets the stamps too, unless the other set's
    // main had this one's path. Without that (`changed-elsewhere`), the repair
    // alone has to.
    for ([_][:0]const u8{ "", "changed-elsewhere", "changed-elsewhere,changed-by-repair", "changed-elsewhere,live-by-repair" }, 0..) |mutation, n| for ([_]u32{ cwal.snap_layout, 11 }) |layout| {
        errdefer std.debug.print("#631 {s}, layout {d}\n", .{ mutation, layout });
        // Dead at each step of recording the store as this set's again, and
        // just after it.
        var refused: usize = 0;
        for (1..9) |at| {
            var t: ResetScenario = undefined;
            try t.init(&context);
            defer t.deinit();
            // 2.0.0-alpha.3 may have used the set last (#546).
            try setLayout(t.s.a, layout);
            var buffer: [24]u8 = undefined;
            const j = t.job();
            _ = runChild(&.{ .{ "CWAL_MUTATE", mutation }, .{ "CWAL_CRASH_TAG", reset_tags }, try crashAtEnv(&buffer, at) }, &j);
            if (Database.open(t.s.a)) |opened| {
                var db = opened;
                db.deinit();
            } else |err| {
                try testing.expectEqual(error.CommitSetNeedsRepair, err);
                try expectDetail(err, &.{"changed or replaced outside Zova"});
                refused += 1;
            }
        }
        try testing.expectEqual(n >= 2, refused != 0);
    };
}

/// Make the shared page of a set that no process has open look as if a release
/// with this layout wrote it.
fn setLayout(main: [:0]const u8, layout: u32) !void {
    var buffer: [1024]u8 = undefined;
    const fd = try cwal.os.open(try std.fmt.bufPrintSentinel(&buffer, "{s}-cwal-snap", .{main}, 0), .{ .access = .read_write });
    defer cwal.os.close(fd);
    const bytes = std.mem.asBytes(&layout);
    try testing.expectEqual(@as(isize, bytes.len), @as(isize, @intCast(cwal.os.pwrite(fd, bytes, bytes.len, @offsetOf(cwal.SnapPage, "layout")))));
}

test "#716 a store's marker of 0 without another database's record: the set stays refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Without the check that the store's file is as the close left it (#631),
    // which refuses first.
    for ([_][:0]const u8{ "changed-unseen", "changed-unseen,reset-without-record" }, [_]bool{ false, true }) |mutation, opens| {
        var s: OwnerScenario = undefined;
        try s.init(false, false);
        defer s.deinit();
        try ListedEnd.prepare(.closed, &s);
        // The close recorded the files' times. A file system's clock may
        // stand still for some milliseconds, and an edit in that time goes
        // unseen (`FileStamp`).
        try std.Io.sleep(testing.io, .fromMilliseconds(50), .awake);
        // As a store that lost its WAL before its first commit was copied.
        {
            var db = try @import("sqlite.zig").Database.openWithFlags(s.store, .read_write);
            defer db.deinit();
            try db.exec("update _zova_cwal_marker set txn = 0 where k = 0");
        }
        cwal_child.setHooks(&.{.{ "CWAL_MUTATE", mutation }});
        defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
        if (Database.open(s.a)) |opened| {
            var db = opened;
            db.deinit();
            try testing.expect(opens);
        } else |err| {
            try testing.expectEqual(error.CommitSetNeedsRepair, err);
            try testing.expect(!opens);
        }
    }
}

test "#716 mutations: a bind that goes ahead, and a recovery that takes a reset marker for a torn commit, are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]struct { [:0]const u8, enum { bind, torn_unbind, closed, died, torn_stores } }{
        .{ "bind-over-listed", .bind },
        .{ "listed-torn-unbind", .torn_unbind },
        .{ "reset-marker-kept", .closed },
        .{ "reset-marker-torn", .died },
        .{ "reset-store-recorded", .died },
        .{ "reset-marker-torn", .torn_stores },
        .{ "reset-unclean", .torn_stores },
    }) |case| {
        const name, const kind = case;
        for ([_][:0]const u8{ "", name }) |mutation| {
            var s: OwnerScenario = undefined;
            try s.init(false, false);
            defer s.deinit();
            switch (kind) {
                .bind => try ListedEnd.prepare(.closed, &s),
                .torn_unbind => {
                    try s.addPair(true);
                    try s.tearUnbind(true);
                },
                .closed, .died, .torn_stores => {
                    if (kind == .torn_stores) try tearStores(&s) else try ListedEnd.prepare(if (kind == .closed) .closed else .died, &s);
                    const j = s.job(s.b);
                    try testing.expectEqual(Outcome.killed, runChild(&.{ .{ "CWAL_MUTATE", "bind-over-listed" }, .{ "CWAL_KILL", "bind-prepared" } }, &j));
                },
            }
            const result: anyerror!void = blk: {
                cwal_child.setHooks(&.{.{ "CWAL_MUTATE", mutation }});
                defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
                switch (kind) {
                    .bind, .torn_unbind => break :blk expectBindRefused(&s, s.store),
                    .closed => break :blk s.checkLastTwice(),
                    .died => _ = checkDamaged(&s, .died) catch |err| break :blk err,
                    .torn_stores => _ = opensWithoutTorn(&s) catch |err| break :blk err,
                }
            };
            if (mutation.len == 0) try result else if (result) |_| {
                std.debug.print("mutation {s} not caught\n", .{mutation});
                return error.MutationNotCaught;
            } else |_| {}
        }
    }
}

test "#716 a salvage of a database whose store another database has reads the rest and leaves that store out" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |b_replicates| for ([_]ListedEnd{ .closed, .died }) |end| {
        errdefer std.debug.print("#716 salvage, a {t}, b replicates={}\n", .{ end, b_replicates });
        var s: OwnerScenario = undefined;
        try s.init(false, b_replicates);
        defer s.deinit();
        try end.prepare(&s);
        const j = s.job(s.b);
        try testing.expectEqual(Outcome.finished, runChild(&.{.{ "CWAL_MUTATE", "bind-over-listed" }}, &j));
        try s.checkRefused();
        const before = try listedFiles(&s);
        defer freeListed(before);
        {
            var db = try Database.openRefusedCwalSetForSalvageWithExtensions(s.a, .{});
            defer db.deinit();
            try testing.expect(try OwnerScenario.hasLast(&db, .main));
            try testing.expectError(error.BoundStoreNotFound, db.storeView(.vector, "img"));
            try testing.expect(try (try (try db.storeView(.vector, "t")).vectors()).hasVectorCollection("mine"));
            var stores = try db.listStores(testing.allocator);
            defer stores.deinit(testing.allocator);
            try testing.expectEqual(@as(usize, 1), stores.items.len);
        }
        try expectListedUnchanged(&s, before);
    };
}

// A plain main and a protected store whose last commits are in its hidden
// WAL.
test "#716 a salvage of a set with a protected store has the commits in the store's hidden WAL" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ true, false }) |later| try salvageHidden(later);
}

fn salvageHidden(later: bool) !void {
    errdefer std.debug.print("#716 hidden WAL, refused={}\n", .{later});
    var s: OwnerScenario = undefined;
    try s.init(true, false);
    defer s.deinit();
    try ListedEnd.prepare(.closed, &s);
    const names = [_][]const u8{ "", cwal_set.hidden_wal_suffix };
    var held: [names.len][]u8 = @splat(&.{});
    defer for (held) |bytes| testing.allocator.free(bytes);
    const cwd = std.Io.Dir.cwd();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    {
        var db = try export_tests.open(s.a);
        defer db.deinit();
        try (try (try db.storeView(.vector, "img")).vectors()).putVector("mine", "hidden", .{ .f32 = &.{ 5, 6 } });
        for (names, &held) |suffix, *bytes| bytes.* = try cwd.readFileAlloc(testing.io, try std.fmt.bufPrint(&buffer, "{s}{s}", .{ s.store, suffix }), testing.allocator, .limited(64 << 20));
        try testing.expect(std.mem.find(u8, held[0], "hidden") == null and std.mem.find(u8, held[1], "hidden") != null);
        if (later) try OwnerScenario.writePair(&db, "later");
    }
    // With `later`, main has a commit that the store's files, put back, lack:
    // the set is refused.
    try protect.unprotect(s.a, null);
    for (names, held) |suffix, bytes| try cwd.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ s.store, suffix }), .data = bytes });
    try testing.expect(!try cwal_set.isProtected(s.a) and try cwal_set.isProtected(s.store));
    const before = try listedFiles(&s);
    defer freeListed(before);
    {
        var db = try Database.openRefusedCwalSetForSalvageWithExtensions(s.a, .{});
        defer db.deinit();
        const view = try (try db.storeView(.vector, "img")).vectors();
        try testing.expect(try view.hasVector("mine", "last") and try view.hasVector("mine", "hidden"));
    }
    try expectListedUnchanged(&s, before);
    if (Database.open(s.a)) |opened| {
        var db = opened;
        db.deinit();
        try testing.expect(!later);
    } else |err| {
        try testing.expectEqual(error.CommitSetNeedsRepair, err);
        try testing.expect(later);
    }
}

fn deleteDatabase(path: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, std.fs.path.dirname(path).?, .{ .iterate = true });
    defer dir.close(testing.io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| testing.allocator.free(name);
        names.deinit(testing.allocator);
    }
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| if (std.mem.startsWith(u8, entry.name, std.fs.path.basename(path))) try names.append(testing.allocator, try testing.allocator.dupe(u8, entry.name));
    for (names.items) |name| try dir.deleteTree(testing.io, name);
}

test "#710 a refused open after a torn unbind: the second open gives the same result and changes nothing more" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |read_only_first| {
        errdefer std.debug.print("#710 second open, read-only first={}\n", .{read_only_first});
        var s: OwnerScenario = undefined;
        try s.init(false, false);
        defer s.deinit();
        try s.addPair(true);
        try s.tearUnbind(true);
        _ = try s.takeB(.closed);
        var files: ?[3][]u8 = null;
        defer if (files) |f| freeListed(f);
        for ([_]bool{ read_only_first, false, true, false }, 0..) |read_only, n| {
            _ = zova.takeErrorDetail(error.MemberOwned);
            try testing.expectError(error.MemberOwned, Database.openWithOptions(s.a, .{ .read_only = read_only, .busy_timeout_ms = 5000 }));
            try expectDetail(error.MemberOwned, &.{s.store});
            // The first writer removes the torn commit.
            if (n < 1 or read_only_first and n < 2) {
                if (files) |f| freeListed(f);
                files = try listedFiles(&s);
                continue;
            }
            const now = try listedFiles(&s);
            defer freeListed(now);
            for (files.?, now) |old, new| try testing.expect(std.mem.eql(u8, old, new));
        }
        try s.checkB(.closed, null);
    }
}

// ---------------------------------------------------------------------------
// An unbind on a replicating set whose store still has commits in its WAL
// (#730)
// ---------------------------------------------------------------------------

/// `a` opens twice and has no unfinished unbind. If it lost the store, that
/// is plain again and can be bound to `b`, with vector `last` if `last`; if
/// it kept the store, it reads the vector there. Whether it kept it.
fn checkDeparted(s: *const OwnerScenario, last: bool) !bool {
    var kept = false;
    for (0..2) |_| {
        var db = try export_tests.open(s.a);
        defer db.deinit();
        try testing.expect(!try unbind_fx.pendingUnbind(&db));
        kept = try listedStore(&db, "img");
        try testing.expectEqual(kept, try cwal_set.isProtected(s.store));
        try testing.expect(try (try (try db.storeView(.vector, "t")).vectors()).hasVector("mine", "r"));
        if (kept and last) try testing.expect(try OwnerScenario.hasLast(&db, .store));
        _ = try export_tests.cut(&db);
    }
    if (kept) return true;
    var b = (try s.bindB(.open)).?;
    defer b.deinit();
    const view = try (try b.storeView(.vector, "img")).vectors();
    try testing.expect(try view.hasVector("mine", "r"));
    if (last) try testing.expect(try view.hasVector("mine", "last"));
    return false;
}

/// Which handle closes last, or a reader that outlives the next open.
const LastHandle = enum { reader, writer, still_open };

/// `a` commits over main and both stores and unbinds the store while another
/// handle reads it, so the unbind is not finished.
fn unbindBesideReader(s: *const OwnerScenario, last: LastHandle) !void {
    var reader = try export_tests.open(s.a);
    var reading = true;
    defer if (reading) reader.deinit();
    {
        var writer = try export_tests.open(s.a);
        defer writer.deinit();
        try reader.begin();
        try testing.expect(try (try (try reader.storeView(.vector, "img")).vectors()).hasVector("mine", "r"));
        try OwnerScenario.writeAll(&writer);
        try writer.unbindNamedStore(.vector, "img");
        try testing.expect(try unbind_fx.pendingUnbind(&writer));
        if (last != .still_open) try reader.commit();
        if (last == .writer) {
            reader.deinit();
            reading = false;
        }
    }
    if (last != .still_open) return;
    // Not finished yet, and in use.
    var db = try export_tests.open(s.a);
    defer db.deinit();
    try testing.expect(try unbind_fx.pendingUnbind(&db));
    try db.exec("insert into t values('beside')");
    try reader.commit();
}

test "#730 an unbind beside a reading handle: the database opens for writing again, and the store has its commits" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(LastHandle)) |last| {
        errdefer std.debug.print("#730 reader, last: {t}\n", .{last});
        var s: OwnerScenario = undefined;
        try s.init(true, false);
        defer s.deinit();
        try s.addPair(true);
        try unbindBesideReader(&s, last);
        try testing.expect(!try checkDeparted(&s, true));
    }
}

/// `a`'s unbind dies, loses power or fails at an event, with a commit over
/// main and both stores in their WALs.
const DepartedScenario = struct {
    s: OwnerScenario,

    const Context = struct {};

    fn init(d: *DepartedScenario, _: *const Context) !void {
        try d.s.init(true, false);
        errdefer d.s.deinit();
        try d.s.addPair(true);
    }
    fn deinit(d: *DepartedScenario) void {
        d.s.deinit();
    }
    fn job(d: *const DepartedScenario) Job {
        return .{ .kind = .write_unbind, .main = d.s.a, .progress = d.s.cell.progress };
    }
    fn check(d: *DepartedScenario, _: *const Context, complete: bool) !bool {
        const done = (try Reported.read(d.s.cell.progress)).cycle;
        if (complete) try testing.expectEqual(@as(u64, 2), done);
        const kept = try checkDeparted(&d.s, done >= 1);
        if (done >= 2) try testing.expect(!kept);
        return !kept;
    }
};

const departed_points = "unbind-gate,unbind-window,unbind-committed,unbind-checkpointed,unbind-departed-checkpointed,unbind-unprotected,unbind-key-deleted";

test "#730 an unbind over a WAL with commits, killed or without power at each step, or failing at each write: the database opens and no commit is lost" {
    if (!cwal_set.available) return error.SkipZigTest;
    const context: DepartedScenario.Context = .{};
    const kills = try sweepCellKills(DepartedScenario, &context, "#730 unbind", departed_points ++ "," ++ unbind_fail_tags);
    std.debug.print("#730 unbind, kill: {d} runs, {d} killed\n", .{ kills.runs, kills.killed });
    try testing.expect(kills.killed > 0);
    const stats = try sweepCellPowerLoss(DepartedScenario, &context, "#730 unbind", departed_points ++ "," ++ unbind_fail_tags, "");
    std.debug.print("#730 unbind, power loss: {d} runs, {d} killed, {d} kept the store, {d} without it\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced });
    try testing.expect(stats.killed > 0 and stats.at_start > 0 and stats.advanced > 0);
    const faults = try sweepCellFailures(DepartedScenario, &context, "#730 unbind", unbind_fail_tags);
    std.debug.print("#730 unbind: {d} failed operations\n", .{faults});
    try testing.expect(faults > 0);
}

/// What is wrong with the unbound store when the database opens next.
const Unfinishable = enum { missing, folder_missing, read_only, no_header, empty, plain_header };

/// `a`'s unbind is not finished, and its store has a fault: `a` opens and works, an unbind or a bind that needs the unfinished
/// one is refused with the store's name, and once the store is right again,
/// the next open finishes it. `listed`: main's database file still lists the
/// store, so the open's recovery looks for it too.
fn unfinishable(fault_kind: Unfinishable, listed: bool, disable: bool) !void {
    var s: OwnerScenario = undefined;
    try s.init(true, false);
    defer s.deinit();
    const cwd = std.Io.Dir.cwd();
    // The store has a folder of its own.
    var buffers: [5][std.Io.Dir.max_path_bytes]u8 = undefined;
    const folder = try std.fmt.bufPrint(&buffers[0], "{s}/drive", .{s.cell.dir});
    try cwd.createDirPath(testing.io, folder);
    s.store = try testingDbPath(&buffers[1], s.cell.tmp.sub_path[0..], "drive/img.zova");
    try zova.createVectorStore(s.store);
    try s.addPair(true);
    if (listed) {
        const j: Job = .{ .kind = .write_unbind, .main = s.a, .progress = s.cell.progress };
        try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", "unbind-committed" }}, &j));
    } else try unbindBesideReader(&s, .writer);
    try testing.expect(try cwal_set.isProtected(s.store));

    const away = try std.fmt.bufPrint(&buffers[2], "{s}/away", .{s.cell.dir});
    const whole = try cwd.readFileAlloc(testing.io, s.store, testing.allocator, .limited(64 << 20));
    defer testing.allocator.free(whole);
    switch (fault_kind) {
        .missing => try cwd.rename(s.store, cwd, away, testing.io),
        .folder_missing => try cwd.rename(folder, cwd, away, testing.io),
        .read_only => try testingSetReadOnly(s.store, true),
        .no_header, .empty, .plain_header => {
            const damaged = try testing.allocator.dupe(u8, whole);
            defer testing.allocator.free(damaged);
            switch (fault_kind) {
                .no_header => @memset(damaged[0..16], 'x'),
                .plain_header => @memset(damaged[18..20], 2),
                else => {},
            }
            try cwd.writeFile(testing.io, .{ .sub_path = s.store, .data = if (fault_kind == .empty) "" else damaged });
        },
    }
    for (0..2) |n| {
        var db = try export_tests.open(s.a);
        defer db.deinit();
        try testing.expect(try unbind_fx.pendingUnbind(&db));
        try testing.expect(!try listedStore(&db, "img"));
        try db.exec("insert into t values('goes on')");
        _ = try export_tests.cut(&db);
        for ([_]bool{ true, false }) |unbind| {
            _ = zova.takeErrorDetail(error.Busy);
            if (builtin.os.tag == .windows and !unbind and fault_kind == .folder_missing) {
                // On Windows, a bind first looks at the folder's file system.
                try testing.expectError(error.CantOpen, db.bindNamedStore(.vector, "again", s.store));
                continue;
            }
            try testing.expectError(error.Busy, if (unbind) db.unbindNamedStore(.vector, "t") else db.bindNamedStore(.vector, "again", s.store));
            try expectDetail(error.Busy, &.{s.store});
        }
        try testing.expect(try unbind_fx.pendingUnbind(&db));
        // A bind of another store does not need it.
        if (n == 0) {
            try db.bindNamedStore(.object, "spare", s.spare);
            _ = try export_tests.cut(&db);
        }
        if (n == 1 and disable) try db.disableReplication();
    }
    switch (fault_kind) {
        .missing => try cwd.rename(away, cwd, s.store, testing.io),
        .folder_missing => try cwd.rename(away, cwd, folder, testing.io),
        .read_only => try testingSetReadOnly(s.store, false),
        .no_header, .empty, .plain_header => try cwd.writeFile(testing.io, .{ .sub_path = s.store, .data = whole }),
    }
    {
        var db = try export_tests.open(s.a);
        defer db.deinit();
        try testing.expect(!try unbind_fx.pendingUnbind(&db));
        try testing.expect(!try cwal_set.isProtected(s.store));
        try testing.expectEqual(!disable, db.replicationEnabled());
        try db.unbindNamedStore(.vector, "t");
    }
    var b = (try s.bindB(.open)).?;
    defer b.deinit();
    try testing.expect(try (try (try b.storeView(.vector, "img")).vectors()).hasVector("mine", "last"));
}

test "#730 an unbound store that is missing, read-only or damaged: the database opens, names it where it is in the way, and finishes the unbind later" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Unfinishable)) |kind| for ([_]bool{ false, true }) |listed| {
        // A recovery that needs a damaged store fails, as for any member.
        if (listed and kind != .missing and kind != .folder_missing and kind != .read_only) continue;
        errdefer std.debug.print("#730 {t}, still listed={}\n", .{ kind, listed });
        try unfinishable(kind, listed, !listed);
    };
}

test "#730 a deleted unbound store does not stand in the way of the next unbind or split" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]enum { unbind, split }{ .unbind, .split }) |op| {
        errdefer std.debug.print("#730 deleted, {t}\n", .{op});
        var s: OwnerScenario = undefined;
        try s.init(true, false);
        defer s.deinit();
        try s.addPair(true);
        const j: Job = .{ .kind = .write_unbind, .main = s.a, .progress = s.cell.progress };
        try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", "unbind-committed" }}, &j));
        try deleteDatabase(s.store);
        {
            var db = try export_tests.open(s.a);
            defer db.deinit();
            try testing.expect(try unbind_fx.pendingUnbind(&db));
            _ = try export_tests.cut(&db);
            if (op == .unbind) try db.unbindNamedStore(.vector, "t") else _ = try db.splitObjectStore(s.store);
            try testing.expect(!try unbind_fx.pendingUnbind(&db));
        }
        var db = try export_tests.open(s.a);
        defer db.deinit();
        try testing.expect(!try unbind_fx.pendingUnbind(&db));
        try testing.expectEqual(op == .split, try cwal_set.isProtected(s.store));
        if (op == .unbind) try testing.expectError(error.BoundStoreNotFound, db.storeView(.vector, "t"));
    }
}

/// `s.store` in a folder of its own, `drive`, bound to `a`, whose unbind of
/// it dies at `point`.
fn unbindOnDrive(s: *OwnerScenario, buffers: *[2][std.Io.Dir.max_path_bytes]u8, point: [:0]const u8) ![]const u8 {
    const drive = try std.fmt.bufPrint(&buffers[0], "{s}/drive", .{s.cell.dir});
    try std.Io.Dir.cwd().createDirPath(testing.io, drive);
    s.store = try testingDbPath(&buffers[1], s.cell.tmp.sub_path[0..], "drive/img.zova");
    try zova.createVectorStore(s.store);
    try s.addPair(true);
    const j: Job = .{ .kind = .write_unbind, .main = s.a, .progress = s.cell.progress };
    try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", point }}, &j));
    return drive;
}

/// What makes it uncertain that the store was deleted.
const Uncertain = enum { hidden_wal, plain_wal, link, no_listing, no_search, no_access };

test "#730 an unbound store counts as deleted only if its folder can be read and has none of its files" {
    if (!cwal_set.available) return error.SkipZigTest;
    const cwd = std.Io.Dir.cwd();
    var s: OwnerScenario = undefined;
    try s.init(true, false);
    defer s.deinit();
    var buffers: [2][std.Io.Dir.max_path_bytes]u8 = undefined;
    const drive = try unbindOnDrive(&s, &buffers, "unbind-committed");
    try deleteDatabase(s.store);
    const windows = @import("builtin").os.tag == .windows;
    for (std.enums.values(Uncertain)) |uncertain| {
        errdefer std.debug.print("#730 uncertain, {t}\n", .{uncertain});
        // Links need a privilege on Windows, and folders have no mode there.
        // An administrator reads every folder.
        const mode = uncertain == .no_listing or uncertain == .no_search or uncertain == .no_access;
        if (windows and (mode or uncertain == .link)) continue;
        if (!windows and mode and std.c.geteuid() == 0) continue;
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const file = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ s.store, switch (uncertain) {
            .hidden_wal => cwal_set.hidden_wal_suffix,
            .plain_wal => "-wal",
            else => "",
        } });
        switch (uncertain) {
            .hidden_wal, .plain_wal => try cwd.writeFile(testing.io, .{ .sub_path = file, .data = "" }),
            .link => try cwd.symLink(testing.io, "not-mounted/img.zova", file, .{}),
            .no_listing => try testingChmod(drive, 0o300),
            .no_search => try testingChmod(drive, 0o600),
            .no_access => try testingChmod(drive, 0),
        }
        defer if (mode) testingChmod(drive, 0o755) catch {};
        {
            var db = try export_tests.open(s.a);
            defer db.deinit();
            _ = try export_tests.cut(&db);
            for ([_]bool{ true, false }) |unbind| {
                _ = zova.takeErrorDetail(error.Busy);
                if (!unbind and (uncertain == .no_search or uncertain == .no_access)) {
                    // The split itself cannot reach the folder.
                    try testing.expectError(error.CantOpen, db.splitObjectStore(s.store));
                    continue;
                }
                try testing.expectError(error.Busy, if (unbind) db.unbindNamedStore(.vector, "t") else if (db.splitObjectStore(s.store)) |_| {} else |err| err);
                try expectDetail(error.Busy, &.{s.store});
            }
            // A bind of another store does not need it.
            if (uncertain == .no_access) try db.bindNamedStore(.object, "spare", s.spare);
            try testing.expect(try unbind_fx.pendingUnbind(&db));
        }
        if (!mode) try cwd.deleteFile(testing.io, file);
    }
    var db = try export_tests.open(s.a);
    defer db.deinit();
    _ = try export_tests.cut(&db);
    try db.unbindNamedStore(.vector, "t");
    try testing.expect(!try unbind_fx.pendingUnbind(&db));
}

test "#730 an unbound store at a mount point comes back after another unbind took its place" {
    if (!cwal_set.available) return error.SkipZigTest;
    // With commits in its WAL, without, and with only such frames as a
    // prepare leaves (#555).
    try backAtMountPoint("unbind-committed", false);
    try backAtMountPoint("unbind-departed-checkpointed", false);
    try backAtMountPoint("unbind-departed-checkpointed", true);
}

test "#555 mutation leftovers-as-commits: a store that came back is refused for frames that are no commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "leftovers-as-commits" }});
    defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
    try testing.expectError(error.BoundStoreInvalid, backAtMountPoint("unbind-departed-checkpointed", true));
}

/// Make the WAL at `path` one whose frames are no commit: each has another
/// salt than the header.
fn writeLeftovers(s: *OwnerScenario, path: []const u8) !void {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const name = try testingDbPath(&buffer, s.cell.tmp.sub_path[0..], "frames.db");
    var db = try @import("sqlite.zig").Database.open(name);
    defer db.deinit();
    try db.exec("pragma journal_mode = wal; create table t(x); insert into t values (zeroblob(9000))");
    var wal_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fmt.bufPrint(&wal_buffer, "{s}-wal", .{name}), testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    var at: usize = 32;
    while (at < bytes.len) : (at += 24 + 4096) bytes[at + 8] ^= 0xff;
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = bytes });
}

fn backAtMountPoint(point: [:0]const u8, leftovers: bool) !void {
    const cwd = std.Io.Dir.cwd();
    {
        errdefer std.debug.print("#730 back, killed at {s}, leftovers {}\n", .{ point, leftovers });
        var s: OwnerScenario = undefined;
        try s.init(true, false);
        defer s.deinit();
        var buffers: [2][std.Io.Dir.max_path_bytes]u8 = undefined;
        const drive = try unbindOnDrive(&s, &buffers, point);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const away = try std.fmt.bufPrint(&buffer, "{s}/away", .{s.cell.dir});
        try cwd.rename(drive, cwd, away, testing.io);
        try cwd.createDirPath(testing.io, drive);
        {
            var db = try export_tests.open(s.a);
            defer db.deinit();
            _ = try export_tests.cut(&db);
            try db.unbindNamedStore(.vector, "t");
            _ = try export_tests.cut(&db);
        }
        try cwd.deleteDir(testing.io, drive);
        try cwd.rename(away, cwd, drive, testing.io);
        if (leftovers) {
            var wal_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            try writeLeftovers(&s, try std.fmt.bufPrint(&wal_buffer, "{s}" ++ cwal_set.hidden_wal_suffix, .{s.store}));
        }
        const before = try storeFiles(testing.allocator, s.store);
        defer testing.allocator.free(before);
        const commits = std.mem.eql(u8, point, "unbind-committed");
        {
            // Another database refuses it either way.
            var b = try export_tests.open(s.b);
            defer b.deinit();
            _ = zova.takeErrorDetail(error.BoundStoreInvalid);
            try testing.expectError(error.BoundStoreInvalid, b.bindNamedStore(.vector, "img", s.store));
            try expectDetail(error.BoundStoreInvalid, &.{s.store});
        }
        {
            var db = try export_tests.open(s.a);
            defer db.deinit();
            _ = zova.takeErrorDetail(error.BoundStoreInvalid);
            const bound = db.bindNamedStore(.vector, "img", s.store);
            if (commits) {
                try testing.expectError(error.BoundStoreInvalid, bound);
                try expectDetail(error.BoundStoreInvalid, &.{ s.store, cwal_set.hidden_wal_suffix, "was a store of this database", "nothing was changed" });
                const after = try storeFiles(testing.allocator, s.store);
                defer testing.allocator.free(after);
                try testing.expectEqualStrings(before, after);
                return;
            }
            // The way back: bind it here, and unbind it again.
            try bound;
            try testing.expect(try (try (try db.storeView(.vector, "img")).vectors()).hasVector("mine", "last"));
            _ = try export_tests.cut(&db);
            try db.unbindNamedStore(.vector, "img");
        }
        var b = (try s.bindB(.open)).?;
        defer b.deinit();
        try testing.expect(try (try (try b.storeView(.vector, "img")).vectors()).hasVector("mine", "last"));
    }
}

test "#730 mutations: a checkpoint before the first read, an open that fails, a damaged store changed and a missing one given up are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][:0]const u8{ "departed-checkpoint-unread", "departed-fails-open", "departed-closes-damaged", "departed-missing-dropped" }) |mutation| {
        cwal_child.setHooks(&.{.{ "CWAL_MUTATE", mutation }});
        defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
        const kind: Unfinishable = if (std.mem.eql(u8, mutation, "departed-missing-dropped")) .missing else .no_header;
        if (unfinishable(kind, false, false)) |_| {
            std.debug.print("#730 mutation {s} not caught\n", .{mutation});
            return error.MutationNotCaught;
        } else |_| {}
    }
}

test "#706 a bind or a split beside the replication WAL of a deleted database fails and changes nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]enum { bind, split }{ .bind, .split }) |op| {
        errdefer std.debug.print("#706 {t}\n", .{op});
        var s: OwnerScenario = undefined;
        try s.init(true, false);
        defer s.deinit();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = if (op == .bind) s.store else try testingDbPath(&buffer, s.cell.tmp.sub_path[0..], "new.zova");
        try leaveWal(path);
        const before = try storeFiles(testing.allocator, path);
        defer testing.allocator.free(before);
        var db = try export_tests.open(s.a);
        defer db.deinit();
        for (0..2) |_| {
            _ = zova.takeErrorDetail(error.CommitSetNeedsRepair);
            try testing.expectError(error.CommitSetNeedsRepair, if (op == .bind) db.bindNamedStore(.vector, "img", path) else if (db.splitVectorStore(path)) |_| {} else |err| err);
            try expectDetail(error.CommitSetNeedsRepair, &.{ path, cwal_set.hidden_wal_suffix, "the store was not bound" });
            const after = try storeFiles(testing.allocator, path);
            defer testing.allocator.free(after);
            try testing.expect(std.mem.eql(u8, before, after));
            // The set goes on.
            try db.exec("create table if not exists after_a(x)");
            _ = try export_tests.cut(&db);
        }
        try deleteLeftWal(path);
        if (op == .bind) try db.bindNamedStore(.vector, "img", path) else _ = try db.splitVectorStore(path);
        try testing.expect(try cwal_set.isProtected(path));
    }
}

test "#706 a database that an earlier version left with a dead bind beside such a WAL opens, and binds once the WAL is gone" {
    if (!cwal_set.available) return error.SkipZigTest;
    var s: OwnerScenario = undefined;
    try s.init(true, false);
    defer s.deinit();
    try s.kill(s.a, "bind-pending");
    try leaveWal(s.store);
    const open_job: Job = .{ .kind = .open, .main = s.a, .progress = s.cell.progress };
    try testing.expectEqual(Outcome.failed, runChild(&.{.{ "CWAL_MUTATE", "undo-stops-at-left-wal" }}, &open_job));
    try s.checkA();
    try deleteLeftWal(s.store);
    var db = try export_tests.open(s.a);
    defer db.deinit();
    try db.bindNamedStore(.vector, "img", s.store);
}

test "#707 a disable after another handle's bind died: the store is plain again and can be bound" {
    if (!cwal_set.available) return error.SkipZigTest;
    const context: BindScenario.Context = .{};
    var killed: usize = 0;
    for (1..max_runs) |at| {
        var s: BindScenario = undefined;
        try s.init(&context);
        defer s.deinit();
        errdefer std.debug.print("#707 bind, then a disable, kill at event {d}\n", .{at});
        const job = s.job();
        var db = try export_tests.open(s.set.main);
        defer db.deinit();
        var at_buffer: [24]u8 = undefined;
        const outcome = runChild(&.{ .{ "CWAL_CRASH_TAG", bind_loss_tags }, try crashAtEnv(&at_buffer, at) }, &job);
        if (outcome == .failed) return error.ChildFailed;
        try db.disableReplication();
        try testing.expect(!try cwal_set.isProtected(s.store));
        if (db.storeView(.vector, "img")) |_| {} else |err| {
            if (err != error.BoundStoreNotFound) return err;
            try db.bindNamedStore(.vector, "img", s.store);
        }
        if (outcome == .finished) return testing.expect(killed > 0);
        killed += 1;
    }
    return error.SweepTooLong;
}

test "#707 a disable that cannot undo a dead bind now fails with Busy, names the store and leaves replication on" {
    if (!cwal_set.available) return error.SkipZigTest;
    const context: BindScenario.Context = .{};
    var s: BindScenario = undefined;
    try s.init(&context);
    defer s.deinit();
    var db = try export_tests.open(s.set.main);
    defer db.deinit();
    const job = s.job();
    try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", "bind-protected" }}, &job));
    {
        // Another program holds the store, as a bind of another database
        // does while it looks at it.
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const own = try std.fmt.bufPrintSentinel(&buffer, "{s}-cwal-own", .{s.store}, 0);
        const fd = try cwal.os.open(own, .{ .access = .read_write });
        defer cwal.os.close(fd);
        try cwal.os.lockFile(fd, .exclusive, .no_wait);
        _ = zova.takeErrorDetail(error.Busy);
        try testing.expectError(error.Busy, db.disableReplication());
        try expectDetail(error.Busy, &.{s.store});
    }
    try testing.expect(db.replicationEnabled());
    try db.exec("insert into t values (999, 'still on')");
    _ = try export_tests.cut(&db);
    try db.disableReplication();
    try testing.expect(!try cwal_set.isProtected(s.store));
}

/// Bind the store with another handle of `a` open, killed at event `at`,
/// enable replication on that handle, then use the store where it belongs:
/// in `a` if the bind had committed, else in `b`.
fn enableAfterDeadBind(at: usize, mutation: [:0]const u8) !Outcome {
    var s: OwnerScenario = undefined;
    try s.init(false, false);
    defer s.deinit();
    var listed = false;
    var outcome: Outcome = undefined;
    {
        var db = try export_tests.open(s.a);
        defer db.deinit();
        const job = s.job(s.a);
        var at_buffer: [24]u8 = undefined;
        outcome = runChild(&.{ .{ "CWAL_CRASH_TAG", bind_loss_tags }, try crashAtEnv(&at_buffer, at) }, &job);
        if (outcome == .failed) return error.ChildFailed;
        {
            cwal_child.setHooks(&.{.{ "CWAL_MUTATE", mutation }});
            defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
            try db.enableReplication(.{});
        }
        if (db.storeView(.vector, "img")) |_| listed = true else |err| if (err != error.BoundStoreNotFound) return err;
        try testing.expectEqual(listed, try cwal_set.isProtected(s.store));
        try db.exec("create table after_enable(x)");
        _ = try export_tests.cut(&db);
    }
    if (listed) return outcome;
    _ = try s.bindB(.closed);
    try s.checkB(.closed, null);
    var db = try export_tests.open(s.a);
    defer db.deinit();
    try testing.expect(db.replicationEnabled());
    try testing.expectError(error.BoundStoreNotFound, db.storeView(.vector, "img"));
    return outcome;
}

test "#753 an enable after another handle's bind died: the store is plain and another database can bind it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (1..max_runs) |at| {
        errdefer std.debug.print("#753 bind, then an enable, kill at event {d}\n", .{at});
        if (try enableAfterDeadBind(at, "") == .finished) return testing.expect(at > 1);
    }
    return error.SweepTooLong;
}

/// An outstanding prepare that writes main, or only the store `spare`.
fn enableOverPrepare(point: [:0]const u8, holds_main: bool) !void {
    var s: OwnerScenario = undefined;
    try s.init(false, false);
    defer s.deinit();
    const xid: zova.PreparedXid = @splat(7);
    {
        var db = try export_tests.open(s.a);
        defer db.deinit();
        try db.exec("create table p(x)");
        try db.bindNamedStore(.object, "spare", s.spare);
        try s.kill(s.a, point);
        const member: zova.PreparedMember = if (holds_main) .main else .{ .store = .{ .kind = .object, .name = "spare" } };
        try db.beginPreparable(.{ .writes = &.{member} });
        if (holds_main) try db.exec("insert into p values (1)") else _ = try (try (try db.storeView(.object, "spare")).objects()).putObject("prepared");
        _ = try db.prepareTransaction(xid);
        if (holds_main) {
            _ = zova.takeErrorDetail(error.Busy);
            try testing.expectError(error.Busy, db.enableReplication(.{}));
            try expectDetail(error.Busy, &.{ s.store, "prepared transaction" });
            try testing.expect(!db.replicationEnabled());
            try testing.expect(!try cwal_set.isProtected(s.store));
            // The handle still writes: it resolves the prepare.
            _ = try db.resolvePrepared(xid, .commit);
        }
        try db.enableReplication(.{});
        try testing.expect(!try cwal_set.isProtected(s.store));
        if (!holds_main) _ = try db.resolvePrepared(xid, .commit);
        try db.exec("insert into p values (2)");
        _ = try export_tests.cut(&db);
    }
    _ = try s.bindB(.closed);
    try s.checkB(.closed, null);
}

test "#753 an enable beside a prepared transaction undoes a dead bind, or fails with Busy and names the store" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][:0]const u8{ "bind-pending", "bind-attached" }) |point| for ([_]bool{ true, false }) |holds_main| {
        errdefer std.debug.print("#753 bind dies at {s}, prepare holds main={}\n", .{ point, holds_main });
        try enableOverPrepare(point, holds_main);
    };
}

test "#753 mutation: an enable that keeps a dead bind is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (1..max_runs) |at| {
        if ((enableAfterDeadBind(at, "enable-keeps-dead-bind") catch |err| return if (err == error.ChildFailed) err else {}) == .finished) return error.MutationNotCaught;
    }
    return error.SweepTooLong;
}

/// A set with a dead bind of the store and prepared transactions that hold
/// main (#755).
const HeldBind = struct {
    s: OwnerScenario = undefined,
    replicated: bool,
    b_replicated: bool = false,
    backup_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,

    const first: zova.PreparedXid = @splat(7);
    const second: zova.PreparedXid = @splat(8);

    fn init(t: *HeldBind, point: [:0]const u8) !void {
        try t.s.init(t.replicated, t.b_replicated);
        errdefer t.s.deinit();
        if (t.b_replicated) try t.s.advance(t.s.b);
        var db = try export_tests.open(t.s.a);
        defer db.deinit();
        try db.exec("create table p(x)");
        try db.bindNamedStore(.object, "spare", t.s.spare);
        if (t.replicated) _ = try export_tests.cut(&db);
        try t.s.kill(t.s.a, point);
        try db.beginPreparable(.{ .writes = &.{.main} });
        try db.exec("insert into p values (1)");
        _ = try db.prepareTransaction(first);
    }
    fn deinit(t: *HeldBind) void {
        t.s.deinit();
    }

    fn count(db: *Database, sql: [:0]const u8) !i64 {
        var stmt = try db.prepare(sql);
        defer stmt.deinit();
        _ = try stmt.step();
        return stmt.columnInt64(0);
    }
    fn hasKey(db: *Database) !bool {
        return try count(db, "select count(*) from _zova_meta where key = '" ++ cwal_set.pending_bind_key ++ "'") != 0;
    }
    fn spare(db: *Database) !zova.ObjectStoreView {
        return (try db.storeView(.object, "spare")).objects();
    }

    /// The set reads as before the prepared transaction, read-only.
    fn readOnly(t: *const HeldBind, rows: i64) !void {
        var db = try Database.openWithOptions(t.s.a, .{ .read_only = true });
        defer db.deinit();
        try testing.expectEqual(rows, try count(&db, "select count(*) from p"));
        try testing.expectError(error.BoundStoreNotFound, db.storeView(.vector, "img"));
    }

    /// What works while main is held, and what is refused and changes
    /// nothing.
    fn use(t: *HeldBind, db: *Database, round: u8) !void {
        try testing.expectEqual(@as(i64, 0), try count(db, "select count(*) from p"));
        try testing.expectError(error.BoundStoreNotFound, db.storeView(.vector, "img"));
        _ = try (try spare(db)).putObject(&.{ 'u', round });
        try testing.expectError(error.Busy, db.exec("insert into p values (9)"));
        try testing.expectEqualStrings("ok", blk: {
            var stmt = try db.prepare("pragma main.integrity_check");
            defer stmt.deinit();
            _ = try stmt.step();
            break :blk if (std.mem.eql(u8, stmt.columnText(0), "ok")) "ok" else "damaged";
        });
        var name: [16]u8 = undefined;
        const backup = try testingDbPath(&t.backup_buffer, t.s.cell.tmp.sub_path[0..], try std.fmt.bufPrint(&name, "backup{d}.zova", .{round}));
        try db.backupTo(backup, .{});
        {
            var copy = try Database.open(backup);
            defer copy.deinit();
            try testing.expectEqual(@as(i64, 0), try count(&copy, "select count(*) from p"));
            try testing.expect(!try hasKey(&copy));
        }

        const members = db.cwal_conn.?.pageMembers();
        const before = try storeFiles(testing.allocator, t.s.store);
        defer testing.allocator.free(before);
        var holder: [32]u8 = undefined;
        _ = try std.fmt.bufPrint(&holder, "{x}", .{&first});
        for (0..5) |call| {
            errdefer std.debug.print("#755 refused call {d}\n", .{call});
            _ = zova.takeErrorDetail(error.Busy);
            switch (call) {
                0 => try testing.expectError(error.Busy, db.bindNamedStore(.vector, "img", t.s.store)),
                1 => try testing.expectError(error.Busy, db.unbindNamedStore(.object, "spare")),
                2 => try testing.expectError(error.Busy, db.splitNamedStore(.vector, "img", t.s.store)),
                3 => if (t.replicated) continue else try testing.expectError(error.Busy, db.enableReplication(.{})),
                else => {
                    if (!t.replicated) continue;
                    if (db.disableReplication()) |_| return error.DisabledOverPrepare else |_| continue;
                },
            }
            // In round 1 the enable is refused for the other open handle.
            if (call != 3 or round == 0) try expectDetail(error.Busy, &.{ t.s.store, &holder });
        }
        const after = try storeFiles(testing.allocator, t.s.store);
        defer testing.allocator.free(after);
        try testing.expectEqualStrings(before, after);
        try testing.expectEqual(members.present, db.cwal_conn.?.pageMembers().present);
        try testing.expectEqual(members.pending, db.cwal_conn.?.pageMembers().pending);
        try testing.expect(try hasKey(db));
    }

    const After = enum { bind_here, bind_elsewhere, die_first };

    /// The prepares are resolved: the next reconcile undoes the bind.
    fn finish(t: *HeldBind, after: After, rows: i64) !void {
        if (after == .die_first) {
            // Every death of that reconcile, one after another on this set.
            const job: Job = .{ .kind = .open, .main = t.s.a, .progress = t.s.cell.progress };
            for (1..max_runs) |at| {
                errdefer std.debug.print("#755 the open that undoes the bind, killed at event {d}\n", .{at});
                var at_buffer: [24]u8 = undefined;
                switch (runChild(&.{ .{ "CWAL_CRASH_TAG", bind_loss_tags }, try crashAtEnv(&at_buffer, at) }, &job)) {
                    .killed => try t.readOnly(rows),
                    .finished => break,
                    .failed => return error.ChildFailed,
                }
            } else return error.SweepTooLong;
        }
        {
            var db = try export_tests.open(t.s.a);
            defer db.deinit();
            try testing.expect(!try hasKey(&db));
            try testing.expectEqual(@as(u32, 0), db.cwal_conn.?.pageMembers().pending);
            try testing.expect(!try cwal_set.isProtected(t.s.store));
            try testing.expectEqual(rows, try count(&db, "select count(*) from p"));
            try db.exec("insert into p values (3)");
            if (after == .bind_here) {
                try db.bindNamedStore(.vector, "img", t.s.store);
                try (try (try db.storeView(.vector, "img")).vectors()).createVectorCollection("img", .{ .dimensions = 2, .metric = .l2 });
                try testing.expectEqual(t.replicated, try cwal_set.isProtected(t.s.store));
            }
            if (t.replicated) _ = try export_tests.cut(&db);
        }
        if (after != .bind_here) {
            _ = try t.s.bindB(.closed);
            try t.s.checkB(.closed, null);
            try t.readOnly(rows + 1);
        }
    }
};

test "#755 a set with a dead bind opens while a prepared transaction holds main, and the bind is undone once it is resolved" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][:0]const u8{ "bind-pending", "bind-protected", "bind-attached" }) |point| for ([_]bool{ false, true }) |replicated| {
        if (!replicated and std.mem.eql(u8, point, "bind-protected")) continue;
        for ([_]zova.PreparedDecision{ .commit, .abort }) |decision| for ([_]HeldBind.After{ .bind_here, .bind_elsewhere, .die_first }) |after| {
            // The sweep is slow, and only the replicated undo differs.
            if (after == .die_first and (decision == .abort or !std.mem.eql(u8, point, "bind-attached"))) continue;
            errdefer std.debug.print("#755 bind dies at {s}, replicated={}, {t}, then {t}\n", .{ point, replicated, decision, after });
            var t: HeldBind = .{ .replicated = replicated };
            try t.init(point);
            defer t.deinit();
            try t.readOnly(0);
            {
                var db = try export_tests.open(t.s.a);
                defer db.deinit();
                try t.use(&db, 0);
                // A second prepared transaction, on a store.
                try db.beginPreparable(.{ .writes = &.{.{ .store = .{ .kind = .object, .name = "spare" } }} });
                _ = try (try HeldBind.spare(&db)).putObject("prepared");
                _ = try db.prepareTransaction(HeldBind.second);
            }
            {
                // Beside a second handle, which opens over both.
                var db = try export_tests.open(t.s.a);
                defer db.deinit();
                var other = try export_tests.open(t.s.a);
                defer other.deinit();
                try testing.expectError(error.Busy, (try HeldBind.spare(&db)).putObject("held"));
                _ = try other.resolvePrepared(HeldBind.second, decision);
                try t.use(&db, 1);
                _ = try db.resolvePrepared(HeldBind.first, decision);
                try db.exec("insert into p values (2)");
            }
            try t.finish(after, if (decision == .commit) 2 else 1);
        };
    };
}

/// `b` binds the store while `a`, closed, still has the key of its dead bind
/// and a prepared transaction that holds main. `a` never touches the store.
fn heldBindThenOther(t: *HeldBind, point: [:0]const u8, end: OwnerScenario.End) !void {
    try t.init(point);
    defer t.deinit();
    var live = try t.s.bindB(end);
    defer if (live) |*db| db.deinit();
    const before = try storeFiles(testing.allocator, t.s.store);
    defer testing.allocator.free(before);
    for (0..3) |round| {
        var db = try export_tests.open(t.s.a);
        defer db.deinit();
        try testing.expectError(error.BoundStoreNotFound, db.storeView(.vector, "img"));
        _ = try (try HeldBind.spare(&db)).putObject(&.{ 'o', @intCast(round) });
        // The key goes with the first open after the resolve.
        try testing.expectEqual(round < 2, try HeldBind.hasKey(&db));
        if (round == 1) _ = try db.resolvePrepared(HeldBind.first, .commit);
        if (round == 2) try db.exec("insert into p values (2)");
    }
    const after = try storeFiles(testing.allocator, t.s.store);
    defer testing.allocator.free(after);
    try testing.expect(std.mem.eql(u8, before, after));
    try t.s.checkB(end, if (live) |*db| db else null);
}

test "#755 a store bound to another database while a prepared transaction keeps the dead bind's key is left alone" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| for ([_]bool{ false, true }) |b_replicated| for ([_][:0]const u8{ "bind-pending", "bind-attached" }) |point| {
        // A replicating database protected the store by then.
        if (replicated and !std.mem.eql(u8, point, "bind-pending")) continue;
        for (all_ends) |end| {
            errdefer std.debug.print("#755 a replicates={} b replicates={} a dies at {s}, b {t}\n", .{ replicated, b_replicated, point, end });
            var t: HeldBind = .{ .replicated = replicated, .b_replicated = b_replicated };
            try heldBindThenOther(&t, point, end);
        }
    };
}

/// Prepare a transaction on main at a named point of another handle.
const PrepareAt = struct {
    var db: ?*Database = null;
    var point: []const u8 = "";
    var failed: ?anyerror = null;

    fn arm(handle: *Database, at: []const u8) void {
        db = handle;
        point = at;
        failed = null;
        cwal.test_delay.point_hook = run;
    }
    fn run(name: []const u8) void {
        if (!std.mem.eql(u8, name, point)) return;
        cwal.test_delay.point_hook = null;
        prepare() catch |err| {
            failed = err;
        };
    }
    fn prepare() !void {
        try db.?.beginPreparable(.{ .writes = &.{.main} });
        try db.?.exec("insert into p values (1)");
        _ = try db.?.prepareTransaction(HeldBind.first);
    }
    fn done() !void {
        const reached = cwal.test_delay.point_hook == null;
        cwal.test_delay.point_hook = null;
        if (failed) |err| return err;
        if (!reached) return error.PointNotReached;
    }
};

/// Another handle prepares a transaction on main while a bind is undone:
/// by a later open (`undo`), or by the bind itself, whose activation the
/// transaction refuses.
fn prepareDuringUndo(replicated: bool, undo: bool) !void {
    var s: OwnerScenario = undefined;
    try s.init(replicated, false);
    defer s.deinit();
    {
        var holder = try export_tests.open(s.a);
        defer holder.deinit();
        try holder.exec("create table p(x)");
        if (undo) {
            try s.kill(s.a, "bind-attached");
            PrepareAt.arm(&holder, "undo-main-free");
            var db = export_tests.open(s.a);
            if (db) |*opened| opened.deinit() else |_| {}
            try PrepareAt.done();
            _ = try db;
        } else {
            var db = try export_tests.open(s.a);
            defer db.deinit();
            PrepareAt.arm(&holder, "bind-attached");
            const bound = db.bindNamedStore(.vector, "img", s.store);
            try PrepareAt.done();
            try testing.expectError(error.Busy, bound);
        }
        // As the bind left it: the key lists it, and it is protected.
        try testing.expect(try HeldBind.hasKey(&holder));
        try testing.expectEqual(replicated, try cwal_set.isProtected(s.store));
    }
    {
        var db = try export_tests.open(s.a);
        defer db.deinit();
        _ = try db.resolvePrepared(HeldBind.first, .commit);
        try db.bindNamedStore(.vector, "img", s.store);
        try db.unbindNamedStore(.vector, "img");
        if (replicated) _ = try export_tests.cut(&db);
        try testing.expect(!try HeldBind.hasKey(&db));
    }
    _ = try s.bindB(.closed);
    try s.checkB(.closed, null);
}

test "#755 a transaction prepared on main while a bind is undone leaves the store and its key as they were" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| for ([_]bool{ false, true }) |undo| {
        errdefer std.debug.print("#755 prepare during the undo, replicated={}, by a later open={}\n", .{ replicated, undo });
        try prepareDuringUndo(replicated, undo);
    };
}

/// A handle prepares on main after an unbind died with the store's file
/// still its own to give back; then the set is opened, and the store bound
/// elsewhere, before or after the transaction is resolved.
fn unbindThenPrepare(replicated: bool, point: [:0]const u8, early: bool) !void {
    var s: OwnerScenario = undefined;
    try s.init(replicated, false);
    defer s.deinit();
    {
        var db = try export_tests.open(s.a);
        defer db.deinit();
        try db.exec("create table p(x)");
        try db.bindNamedStore(.vector, "img", s.store);
        if (replicated) _ = try export_tests.cut(&db);
    }
    {
        var holder = try export_tests.open(s.a);
        defer holder.deinit();
        const j: Job = .{ .kind = .unbind_cycle, .main = s.a, .store = s.store, .progress = s.cell.progress };
        try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", point }}, &j));
        PrepareAt.db = &holder;
        try PrepareAt.prepare();
    }
    for (0..2) |_| {
        // Every open gives the file back; a replicating set's key is deleted
        // once main is free.
        var db = try export_tests.open(s.a);
        defer db.deinit();
        try testing.expectError(error.BoundStoreNotFound, db.storeView(.vector, "img"));
        try testing.expect(!try cwal_set.isProtected(s.store));
        try testing.expectEqual(@as(i64, @intFromBool(replicated)), try HeldBind.count(&db, unbind_key_count));
    }
    if (early) _ = try s.bindB(.closed);
    {
        var db = try export_tests.open(s.a);
        defer db.deinit();
        _ = try db.resolvePrepared(HeldBind.first, .commit);
    }
    {
        var db = try export_tests.open(s.a);
        defer db.deinit();
        try testing.expectEqual(@as(i64, 0), try HeldBind.count(&db, unbind_key_count));
        try testing.expectEqual(@as(i64, 1), try HeldBind.count(&db, "select count(*) from p"));
    }
    if (!early) _ = try s.bindB(.closed);
    try s.checkB(.closed, null);
}

const unbind_key_count = "select count(*) from _zova_meta where key = '" ++ cwal_set.pending_unbind_key ++ "'";

test "#755 a set with a dead unbind opens while a prepared transaction holds main, and the store can be bound elsewhere" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| for ([_][:0]const u8{ "unbind-committed", "unbind-checkpointed" }) |point| for ([_]bool{ false, true }) |early| {
        errdefer std.debug.print("#755 unbind dies at {s}, replicated={}, bound elsewhere before the resolve={}\n", .{ point, replicated, early });
        try unbindThenPrepare(replicated, point, early);
    };
}

test "#755 mutations: an open that a held bind refuses, and an undo that changes the store first, are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
    {
        var t: HeldBind = .{ .replicated = false };
        try t.init("bind-attached");
        defer t.deinit();
        cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "open-refuses-held-bind" }});
        try testing.expectError(error.Busy, export_tests.open(t.s.a));
        try expectDetail(error.Busy, &.{t.s.store});
    }
    // The same without a crash: a prepare refused a live bind.
    try testing.expectError(error.Busy, prepareDuringUndo(false, false));
    cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "undo-store-first" }});
    if (prepareDuringUndo(true, false)) |_| return error.MutationNotCaught else |_| {}
}

test "#706 and #707 mutations: a bind that ignores a left WAL and a disable that keeps a dead bind are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    {
        var s: OwnerScenario = undefined;
        try s.init(true, false);
        defer s.deinit();
        try leaveWal(s.store);
        const before = try storeFiles(testing.allocator, s.store);
        defer testing.allocator.free(before);
        const job = s.job(s.a);
        _ = runChild(&.{.{ "CWAL_MUTATE", "bind-ignores-left-wal" }}, &job);
        const after = try storeFiles(testing.allocator, s.store);
        defer testing.allocator.free(after);
        try testing.expect(!std.mem.eql(u8, before, after));
    }
    const context: BindScenario.Context = .{};
    var s: BindScenario = undefined;
    try s.init(&context);
    defer s.deinit();
    var db = try export_tests.open(s.set.main);
    defer db.deinit();
    const job = s.job();
    try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", "bind-protected" }}, &job));
    cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "disable-keeps-dead-bind" }});
    defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
    try db.disableReplication();
    try testing.expect(try cwal_set.isProtected(s.store));
    // As a version before #707 left it: the bind repairs the store.
    try db.bindNamedStore(.vector, "img", s.store);
    try testing.expect(!try cwal_set.isProtected(s.store));
}

test "#575 mutations: a candidate left protected by an undo or by the reconcile of an abandoned bind, a store bound unprotected and a cut that skips the new store are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    const context: BindScenario.Context = .{};
    // In the child: a bind that fails after the protection and undoes it,
    // and a bind that never protects.
    for ([_][:0]const u8{ "bind-undo-keeps-protection", "bind-no-protect" }) |mutation| {
        if (sweepCellFailuresMutated(BindScenario, &context, bind_fail_tags, mutation)) |_| {
            std.debug.print("mutation {s} not caught\n", .{mutation});
            return error.MutationNotCaught;
        } else |err| if (err == error.SweepTooLong or err == error.ChildFailed) return err;
    }
    // A cut that does not start the new store's stream.
    for ([_][:0]const u8{"cut-skips-new-member"}) |mutation| {
        var m: BindScenario = undefined;
        try m.init(&context);
        defer m.deinit();
        const job = m.job();
        try testing.expectEqual(Outcome.finished, runChild(&.{.{ "CWAL_MUTATE", mutation }}, &job));
        if (m.check(&context, true)) |_| {
            std.debug.print("mutation {s} not caught\n", .{mutation});
            return error.MutationNotCaught;
        } else |_| {}
    }
    // The open after a bind killed once its candidate was protected.
    var s: BindScenario = undefined;
    try s.init(&context);
    defer s.deinit();
    const job = s.job();
    try testing.expectEqual(Outcome.killed, runChild(&.{.{ "CWAL_KILL", "bind-protected" }}, &job));
    const open_job: Job = .{ .kind = .open, .main = s.set.main, .progress = s.cell.progress };
    try testing.expectEqual(Outcome.finished, runChild(&.{.{ "CWAL_MUTATE", "reconcile-keeps-protection" }}, &open_job));
    if (s.check(&context, false)) |_| {
        std.debug.print("mutation reconcile-keeps-protection not caught\n", .{});
        return error.MutationNotCaught;
    } else |_| {}
}

// ---------------------------------------------------------------------
// #594 (S1, #370): a store unbound from a replication-enabled set, the
// return of its file to the plain layout, the cut that ends its stream,
// a bind into its slot after that cut, and a standby that follows.
// ---------------------------------------------------------------------

/// The unbind's named steps (`cwal_set.hit`) and those of the bind and the
/// cuts after it.
const unbind_points = "unbind-gate,unbind-committed,unbind-checkpointed,unbind-departed-checkpointed,unbind-unprotected,unbind-key-deleted," ++ bind_points;
/// Every durable write and sync of the unbind, the bind and the cuts: as
/// the bind's (the store's bytes 18/19 and WAL renames are raw-file-*,
/// raw-dir-*; an ended stream's archive is removed with archive-dir-op).
const unbind_fail_tags = bind_fail_tags;
const unbind_loss_tags = unbind_fail_tags ++ "," ++ unbind_points;

/// `Job.unbindCycle` on the export tests' set with vector store `img`
/// bound (slot 2, vector `r0`), after round 0 and a cut, with a standby
/// created from a bootstrap of that cut.
const UnbindScenario = struct {
    cell: Cell,
    set: export_tests.Set,
    store_buffers: [2][std.Io.Dir.max_path_bytes]u8,
    img: [:0]const u8,
    img2: [:0]const u8,
    /// The standby's member file of `img`.
    departed_buffer: [64]u8,
    departed: []const u8,

    const Context = struct {};

    fn init(s: *UnbindScenario, _: *const Context) !void {
        try s.cell.init();
        errdefer s.cell.deinit();
        s.set = .{};
        try s.set.create(s.cell.tmp.sub_path[0..]);
        s.img = try testingDbPath(&s.store_buffers[0], s.cell.tmp.sub_path[0..], "img.zova");
        s.img2 = try testingDbPath(&s.store_buffers[1], s.cell.tmp.sub_path[0..], "img2.zova");
        try zova.createVectorStore(s.img);
        try zova.createVectorStore(s.img2);
        {
            var db = try export_tests.open(s.set.main);
            defer db.deinit();
            try export_tests.write(&db, 0);
            try unbind_fx.bindWithVector(&db, "img", s.img);
            _ = try export_tests.cut(&db);
            _ = try db.exportBootstrap(s.set.bootstrap, null);
        }
        try replication.Standby.create(s.set.standby, s.set.bootstrap);
        var names: [1024]u8 = undefined;
        const file = unbind_fx.slotFile(try unbind_fx.standbyMemberFiles(&names, s.set.standby), 2) orelse return error.NoMemberFile;
        @memcpy(s.departed_buffer[0..file.len], file);
        s.departed = s.departed_buffer[0..file.len];
    }
    fn deinit(s: *UnbindScenario) void {
        s.cell.deinit();
    }
    fn job(s: *const UnbindScenario) Job {
        return .{ .kind = .unbind_cycle, .main = s.set.main, .store = s.img2, .progress = s.cell.progress };
    }
    /// Each reported step is durable. After a writer's open (its
    /// reconcile) a store's file is protected exactly when the set lists
    /// it, and no unbind is pending. Then the unbind, the bind and the
    /// write are retried as needed, with a cut after each, and the
    /// standby, which had `img`, follows: it has `img2` and no file of
    /// `img`, and reads what the source reads.
    fn check(s: *UnbindScenario, _: *const Context, complete: bool) !bool {
        const reported = try Reported.read(s.cell.progress);
        const done = reported.cycle;
        if (complete) try testing.expectEqual(@as(u64, 5), done);
        var db = try export_tests.open(s.set.main);
        defer db.deinit();
        const img = try listedStore(&db, "img");
        const img2 = try listedStore(&db, "img2");
        if (done >= 1) try testing.expect(!img);
        if (done >= 3) try testing.expect(img2);
        try testing.expect(!(img and img2));
        try testing.expectEqual(img, try cwal_set.isProtected(s.img));
        try testing.expectEqual(img2, try cwal_set.isProtected(s.img2));
        try testing.expect(!try unbind_fx.pendingUnbind(&db));
        try testing.expect((try db.historyPosition()).k >= reported.cut);
        if (img) {
            try db.unbindNamedStore(.vector, "img");
            try testing.expect(!try cwal_set.isProtected(s.img));
        }
        _ = try export_tests.cut(&db);
        if (!img2) try db.bindNamedStore(.vector, "img2", s.img2);
        const view = try (try db.storeView(.vector, "img2")).vectors();
        if (!try view.hasVectorCollection("img2")) try view.createVectorCollection("img2", .{ .dimensions = 2, .metric = .l2 });
        const has = try view.hasVector("img2", "r0");
        if (done >= 4) try testing.expect(has);
        if (!has) try view.putVector("img2", "r0", .{ .f32 = &.{ 1, 2 } });
        _ = try export_tests.cut(&db);
        var follower = try replication.Standby.open(testing.allocator, s.set.standby);
        defer follower.close();
        try export_tests.follow(&db, &follower);
        try export_tests.expectSame(&db, s.set.standby, 1);
        try expectUnbindOnStandby(s.set.standby, s.departed);
        return done == 5;
    }
};

fn listedStore(db: *Database, name: []const u8) !bool {
    _ = db.storeView(.vector, name) catch |err| switch (err) {
        error.BoundStoreNotFound => return false,
        else => return err,
    };
    return true;
}

/// The standby at `main` has `img2` with `r0` and no `img`, and of `img`'s
/// file, `departed`, nothing is left: the slot's file is another.
fn expectUnbindOnStandby(main: [:0]const u8, departed: []const u8) !void {
    var reader = try Database.openWithOptions(main, .{ .read_only = true });
    defer reader.deinit();
    if (try listedStore(&reader, "img")) return error.DepartedOnStandby;
    const view = (try reader.storeView(.vector, "img2")).vectors() catch return error.StoreNotOnStandby;
    try testing.expect(try view.hasVector("img2", "r0"));
    try expectNoDepartedFile(main, departed);
}

fn expectNoDepartedFile(main: [:0]const u8, departed: []const u8) !void {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&buffer, "{s}-standby/members", .{main}, 0);
    try unbind_fx.expectNoMemberFiles(dir, departed);
}

test "#594 unbind on an enabled set: a kill or power loss at each step of the unbind, the stream's end and the bind after it, and ENOSPC or EIO at each write, keep every returned step; the standby follows" {
    if (!cwal_set.available) return error.SkipZigTest;
    const context: UnbindScenario.Context = .{};
    const kills = try sweepCellKills(UnbindScenario, &context, "unbind", unbind_points);
    std.debug.print("unbind, kill: {d} runs, {d} killed\n", .{ kills.runs, kills.killed });
    try testing.expect(kills.killed > 0);
    const stats = try sweepCellPowerLoss(UnbindScenario, &context, "unbind", unbind_loss_tags, "");
    std.debug.print("unbind, power loss: {d} runs, {d} killed, {d} before the last step, {d} complete\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced });
    try testing.expect(stats.killed > 0 and stats.at_start > 0 and stats.advanced > 0);
    const faults = try sweepCellFailures(UnbindScenario, &context, "unbind", unbind_fail_tags);
    std.debug.print("unbind: {d} failed operations (ENOSPC and EIO)\n", .{faults});
    try testing.expect(faults > 0);
}

/// The unbinder killed at each event tagged `tags` while another handle
/// has the set open and holds `img`, so the unbind leaves its file to a
/// reconcile. That handle survives: it commits to main, cuts, and a
/// standby follows it. The standby lists exactly what the survivor lists
/// and reads what it reads. Then `UnbindScenario.check` from a fresh
/// open, whose reconcile makes `img`'s file plain.
fn sweepUnbindSurvivor(tags: [:0]const u8) !Stats {
    const context: UnbindScenario.Context = .{};
    var stats: Stats = .{};
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var s: UnbindScenario = undefined;
        try s.init(&context);
        defer s.deinit();
        const job = s.job();
        var at_buffer: [24]u8 = undefined;
        var outcome: Outcome = undefined;
        {
            var w = try export_tests.open(s.set.main);
            defer w.deinit();
            {
                const view = try (try w.storeView(.vector, "img")).vectors();
                try testing.expect(try view.hasVector("img", "r0"));
            }
            outcome = runChild(&.{ .{ "CWAL_CRASH_TAG", tags }, try crashAtEnv(&at_buffer, at) }, &job);
            if (outcome == .failed) return error.ChildFailed;
            // A commit killed after it restarted main's WAL is fenced by
            // the survivor's death check inside SQLite's lock call; the
            // write recovers the fence and runs again (#598): no `Busy`.
            w.exec("insert into t values (999, 'survivor')") catch |err| {
                std.debug.print("unbind survivor, kill at event {d}: write {s}\n", .{ at, @errorName(err) });
                return err;
            };
            const listed = [_]bool{ try listedStore(&w, "img"), try listedStore(&w, "img2") };
            if ((try Reported.read(s.cell.progress)).cycle >= 1) try testing.expect(!listed[0]);
            _ = try export_tests.cut(&w);
            var follower = try replication.Standby.open(testing.allocator, s.set.standby);
            defer follower.close();
            try export_tests.follow(&w, &follower);
            var reader = try Database.openWithOptions(s.set.standby, .{ .read_only = true });
            defer reader.deinit();
            const on_standby = [_]bool{ try listedStore(&reader, "img"), try listedStore(&reader, "img2") };
            if (!std.mem.eql(bool, &listed, &on_standby)) {
                std.debug.print("unbind survivor, kill at event {d}: listed {any}, on the standby {any}\n", .{ at, listed, on_standby });
                return error.StandbyDiffers;
            }
            try export_tests.expectSame(&w, s.set.standby, 1);
        }
        _ = s.check(&context, outcome == .finished) catch |err| {
            std.debug.print("unbind survivor, kill at event {d}: {s}\n", .{ at, @errorName(err) });
            return err;
        };
        stats.add(outcome, 0, 0);
        if (outcome == .finished) return stats;
    }
    return error.SweepTooLong;
}

test "#594 unbind killed at each event while another handle holds the store: the survivor's cuts and its standby agree, and a reconcile makes the file plain" {
    if (!cwal_set.available) return error.SkipZigTest;
    const stats = try sweepUnbindSurvivor(unbind_loss_tags);
    std.debug.print("unbind with a survivor, kill: {d} runs, {d} killed\n", .{ stats.runs, stats.killed });
    try testing.expect(stats.killed > 0);
}

/// A real source's history over an unbind (#594): a bootstrap with `vec`
/// and `img` (slot 2), then the envelopes of the cut that ends `img`'s
/// stream and of the cut that starts `img2`'s in the same slot.
const UnbindHistory = struct {
    tmp: std.testing.TmpDir,
    set: export_tests.Set,
    store_buffers: [2][std.Io.Dir.max_path_bytes]u8,
    envelopes: std.ArrayList([]u8) = .empty,
    /// The bootstrap's position: the envelopes follow it.
    from_k: u64 = 0,

    fn init(h: *UnbindHistory) !void {
        h.* = .{ .tmp = testing.tmpDir(.{}), .set = .{}, .store_buffers = undefined };
        errdefer h.deinit();
        try h.set.create(h.tmp.sub_path[0..]);
        const img = try testingDbPath(&h.store_buffers[0], h.tmp.sub_path[0..], "img.zova");
        const img2 = try testingDbPath(&h.store_buffers[1], h.tmp.sub_path[0..], "img2.zova");
        try zova.createVectorStore(img);
        try zova.createVectorStore(img2);
        var db = try export_tests.open(h.set.main);
        defer db.deinit();
        try export_tests.write(&db, 0);
        try unbind_fx.bindWithVector(&db, "img", img);
        _ = try export_tests.cut(&db);
        const from = try db.exportBootstrap(h.set.bootstrap, null);
        h.from_k = from.k;
        try db.unbindNamedStore(.vector, "img");
        _ = try export_tests.cut(&db);
        try unbind_fx.bindWithVector(&db, "img2", img2);
        const last = try export_tests.cut(&db);
        for (from.k + 1..last + 1) |k| {
            const bytes = try db.readEnvelope(testing.allocator, from.history_id, k);
            errdefer testing.allocator.free(bytes);
            try h.envelopes.append(testing.allocator, bytes);
        }
        try testing.expectEqual(@as(usize, 2), h.envelopes.items.len);
    }
    fn deinit(h: *UnbindHistory) void {
        for (h.envelopes.items) |bytes| testing.allocator.free(bytes);
        h.envelopes.deinit(testing.allocator);
        h.tmp.cleanup();
    }
};

/// A standby created from `UnbindHistory`'s bootstrap that receives its
/// envelopes, then applies them or promotes.
const UnbindStandbyScenario = struct {
    cell: Cell,
    history: *const UnbindHistory,
    promote: bool,
    departed_buffer: [64]u8,
    departed: []const u8,

    const Context = struct { history: *const UnbindHistory, promote: bool };

    fn init(s: *UnbindStandbyScenario, fx: *const Context) !void {
        s.history = fx.history;
        s.promote = fx.promote;
        try s.cell.init();
        errdefer s.cell.deinit();
        try replication.Standby.create(s.cell.main, fx.history.set.bootstrap);
        var names: [1024]u8 = undefined;
        const file = unbind_fx.slotFile(try unbind_fx.standbyMemberFiles(&names, s.cell.main), 2) orelse return error.NoMemberFile;
        @memcpy(s.departed_buffer[0..file.len], file);
        s.departed = s.departed_buffer[0..file.len];
    }
    fn deinit(s: *UnbindStandbyScenario) void {
        s.cell.deinit();
    }
    fn job(s: *const UnbindStandbyScenario) Job {
        return .{ .kind = if (s.promote) .promote else .apply, .main = s.cell.main, .progress = s.cell.progress, .envelopes = s.history.envelopes.items };
    }
    /// A standby that finished its apply has no file of `img` before any
    /// other open. Otherwise the standby opens (recovering), receives what
    /// it lacks and applies or promotes again; then it, or the promoted
    /// set, has `img2` and no file of `img`. Returns whether the run got
    /// past the unbind's envelope (applied) or promoted.
    fn check(s: *UnbindStandbyScenario, _: *const Context, complete: bool) !bool {
        const main = s.cell.main;
        const envelopes = s.history.envelopes.items;
        const reported = try Reported.read(s.cell.progress);
        if (complete and !s.promote) try expectNoDepartedFile(main, s.departed);
        const was_standby = sidecar_module.exists(main);
        if (complete and s.promote) try testing.expect(!was_standby);
        if (was_standby) {
            const fenced = standby.promoting(main);
            var handle = try replication.Standby.open(testing.allocator, main);
            if (!fenced) {
                const received: usize = @intCast(handle.positions().received.k - s.history.from_k);
                for (envelopes[received..]) |bytes| handle.receive(bytes) catch |err| {
                    handle.close();
                    return err;
                };
            }
            if (s.promote) {
                _ = try handle.promote();
            } else {
                defer handle.close();
                _ = try handle.apply(0);
                try testing.expectEqual(s.history.from_k + envelopes.len, handle.positions().applied.k);
            }
        }
        if (s.promote) {
            var db = try export_tests.open(main);
            defer db.deinit();
            try testing.expect(!try listedStore(&db, "img"));
            const view = try (try db.storeView(.vector, "img2")).vectors();
            try testing.expect(try view.hasVector("img2", "r0"));
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const dir = try std.fmt.bufPrintSentinel(&buffer, "{s}" ++ standby.promoted_dir_suffix ++ "/" ++ standby.members_name, .{main}, 0);
            try unbind_fx.expectNoMemberFiles(dir, s.departed);
            return !was_standby;
        }
        try expectUnbindOnStandby(main, s.departed);
        return reported.applied > s.history.from_k;
    }
};

/// `UnbindStandbyScenario` killed at every event in turn until a run
/// finishes, with `mutation` in the child.
fn sweepUnbindStandby(context: *const UnbindStandbyScenario.Context, mutation: [:0]const u8) !Stats {
    var stats: Stats = .{};
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var s: UnbindStandbyScenario = undefined;
        try s.init(context);
        defer s.deinit();
        const job = s.job();
        var at_buffer: [24]u8 = undefined;
        const outcome = runChild(&.{ try crashAtEnv(&at_buffer, at), .{ "CWAL_MUTATE", mutation } }, &job);
        if (outcome == .failed) return error.ChildFailed;
        const advanced = s.check(context, outcome == .finished) catch |err| {
            if (mutation.len == 0) std.debug.print("standby over an unbind ({s}), killed at event {d}: {s}\n", .{ if (context.promote) "promote" else "apply", at, @errorName(err) });
            return err;
        };
        stats.add(outcome, @intFromBool(advanced), 0);
        if (outcome == .finished) return stats;
    }
    return error.SweepTooLong;
}

test "#594 standby over a real source's unbind: an apply or a promotion killed at every event recovers, removes the departed store's file and has the store bound into its slot" {
    if (!cwal_set.available) return error.SkipZigTest;
    var history: UnbindHistory = undefined;
    try history.init();
    defer history.deinit();
    for ([_]bool{ false, true }) |promote| {
        const context: UnbindStandbyScenario.Context = .{ .history = &history, .promote = promote };
        const stats = try sweepUnbindStandby(&context, "");
        std.debug.print("standby over an unbind ({s}): {d} runs, {d} killed, {d} before, {d} after\n", .{ if (promote) "promote" else "apply", stats.runs, stats.killed, stats.at_start, stats.advanced });
        try testing.expect(stats.killed > 0 and stats.at_start > 0 and stats.advanced > 0);
    }
}

test "#594 mutations: a cut that keeps the departed stream, an unbind that leaves the file protected, a bind before the cut, a reused incarnation and a standby that keeps the departed file are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    const context: UnbindScenario.Context = .{};
    for ([_][:0]const u8{ "cut-keeps-departed", "unbind-no-unprotect", "rebind-before-cut", "reuse-same-incarnation" }) |mutation| {
        var m: UnbindScenario = undefined;
        try m.init(&context);
        defer m.deinit();
        const job = m.job();
        const outcome = runChild(&.{.{ "CWAL_MUTATE", mutation }}, &job);
        // The cut that keeps the stream leaves the bind after it refused.
        if (outcome != .finished) {
            std.debug.print("mutation {s}: the run {s}\n", .{ mutation, @tagName(outcome) });
            continue;
        }
        if (m.check(&context, true)) |_| {
            std.debug.print("mutation {s} not caught\n", .{mutation});
            return error.MutationNotCaught;
        } else |err| std.debug.print("mutation {s}: {s}\n", .{ mutation, @errorName(err) });
    }
    var history: UnbindHistory = undefined;
    try history.init();
    defer history.deinit();
    for ([_]bool{ false, true }) |promote| {
        const standby_context: UnbindStandbyScenario.Context = .{ .history = &history, .promote = promote };
        if (sweepUnbindStandby(&standby_context, "standby-keeps-departed")) |_| {
            std.debug.print("mutation standby-keeps-departed not caught ({s})\n", .{if (promote) "promote" else "apply"});
            return error.MutationNotCaught;
        } else |err| if (err == error.SweepTooLong or err == error.ChildFailed) return err;
    }
}

test "#416 record store: power lost during or after a recovery from an unsynced record or envelope loses nothing it relied on" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    var failed = false;
    for ([_]Unsynced{ .record, .record_failed, .envelope, .envelope_failed }) |unsynced| {
        const stats = sweepUnsynced(&stream, unsynced, "") catch {
            failed = true;
            continue;
        };
        std.debug.print("recovery from an unsynced {t}, power loss: {d} killed, {d} at the start, {d} later\n", .{ unsynced, stats.killed, stats.at_start, stats.advanced });
        try testing.expect(stats.killed > 0);
    }
    try testing.expect(!failed);
}

/// The files in `name` of the sidecar of the standby at `main`.
fn sidecarFiles(main: [:0]const u8, name: []const u8) !usize {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/{s}", .{ main, name });
    var dir = std.Io.Dir.cwd().openDir(std.testing.io, path, .{ .iterate = true }) catch |err| return if (err == error.FileNotFound) 0 else err;
    defer dir.close(std.testing.io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(std.testing.io)) |_| count += 1;
    return count;
}

test "#416 record store: a recovery that cannot make its record or its last envelope durable fails and deletes nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    const Step = struct { unsynced: Unsynced, tag: [:0]const u8 };
    const steps = [_]Step{
        .{ .unsynced = .record, .tag = "record-file-write" },
        .{ .unsynced = .record, .tag = "record-file-sync" },
        .{ .unsynced = .envelope, .tag = "store-file-write" },
        .{ .unsynced = .envelope, .tag = "store-file-sync" },
    };
    for (steps) |step| for ([_][:0]const u8{ "full", "io" }) |kind| for ([_]bool{ false, true }) |power_loss| {
        // With `power_loss`, once per power-loss round (`cwal.PowerLossRounds`).
        var rounds: cwal.PowerLossRounds = .init(power_loss, "");
        while (rounds.next()) |_| {
            var n: u64 = 1;
            events: while (true) : (n += 1) {
                var outcomes: cwal.PowerLossOutcomes = .init(n);
                while (outcomes.next()) {
                    var scenario: RecordApplyScenario = undefined;
                    try scenario.init(&stream);
                    defer scenario.deinit();
                    const main = scenario.cell.main;
                    if (!try leaveUnsynced(&scenario, step.unsynced, n)) break :events;
                    const before = [_]usize{ try sidecarFiles(main, sidecar_module.envelopes_name), try sidecarFiles(main, sidecar_module.prepared_name) };
                    const job: Job = .{ .kind = .recover, .main = main, .progress = scenario.cell.progress, .unsynced = step.unsynced };
                    const env = [_][2][:0]const u8{
                        .{ "CWAL_FAIL_TAG", step.tag },
                        .{ "CWAL_FAIL_AT", "1" },
                        .{ "CWAL_FAIL_KIND", kind },
                        .{ "CWAL_CRASH_TAG", "recovered" },
                        .{ "CWAL_CRASH_AT", "1" },
                        .{ "CWAL_POWERLOSS", "1" },
                    };
                    // With `power_loss`, the power fails right after the open did.
                    const outcome = runChild(if (power_loss) &env else env[0..3], &job);
                    try testing.expectEqual(if (power_loss) Outcome.killed else .finished, outcome);
                    if (!power_loss) {
                        try testing.expectEqual(@as(u64, 1), (try Reported.read(job.progress)).failures);
                        try testing.expectEqual(before, [_]usize{ try sidecarFiles(main, sidecar_module.envelopes_name), try sidecarFiles(main, sidecar_module.prepared_name) });
                    }
                    _ = scenario.check(&stream, false) catch |err| {
                        std.debug.print("unsynced {t} {d}, {s} ({s}) in the recovery{s}: {s}\n", .{ step.unsynced, n, step.tag, kind, if (power_loss) ", then power loss" else "", @errorName(err) });
                        return err;
                    };
                }
            }
            try testing.expect(n > 1);
        }
    };
}

/// `sweepUnsyncedCreationRound` once per power-loss round
/// (`cwal.PowerLossRounds`).
fn sweepUnsyncedCreation(stream: *Stream, mutation: [:0]const u8) !void {
    var rounds: cwal.PowerLossRounds = .init(true, mutation);
    while (rounds.next()) |_| try sweepUnsyncedCreationRound(stream, mutation);
}

/// Lose power at every event of the first open of a standby whose creation
/// ended before it synced its files and directories. The standby is there with
/// its prepare if that open finished, and needs a bootstrap otherwise.
fn sweepUnsyncedCreationRound(stream: *Stream, mutation: [:0]const u8) !void {
    const seeds = 8;
    var run: u64 = seeds;
    while (run <= max_runs) : (run += 1) {
        var outcomes: cwal.PowerLossOutcomes = .init(run);
        while (outcomes.next()) {
            const at = run / seeds;
            var scenario: RecordCreateScenario = undefined;
            try scenario.init(stream);
            defer scenario.deinit();
            if (runChild(&.{.{ "CWAL_KILL", "sidecar-record_created" }}, &scenario.job()) != .killed) return error.PointNotReached;
            const job: Job = .{ .kind = .recover, .main = scenario.cell.main, .progress = scenario.cell.progress, .unsynced = .creation };
            var at_buffer: [24]u8 = undefined;
            var seed_buffer: [24]u8 = undefined;
            const outcome = runChild(&.{
                .{ "CWAL_CRASH_TAG", recovery_loss_tags },
                try crashAtEnv(&at_buffer, at),
                .{ "CWAL_POWERLOSS", "1" },
                .{ "CWAL_SEED", try std.fmt.bufPrintSentinel(&seed_buffer, "{d}", .{run}, 0) },
                .{ "CWAL_MUTATE", mutation },
            }, &job);
            if (outcome == .failed) return error.ChildFailed;
            if (outcome == .finished) return testing.expect(at > 1);
            const opened = (try Reported.read(job.progress)).applied != 0;
            const created = try scenario.check(stream, false);
            if (opened and !created) {
                if (mutation.len == 0) std.debug.print("interrupted creation: the opened standby is gone after power loss at event {d}\n", .{at});
                return error.StandbyLost;
            }
        }
    }
    return error.SweepTooLong;
}

test "#416 record store: power lost after the first open of an interrupted creation keeps the standby" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    try sweepUnsyncedCreation(&stream, "");
}

test "#416 mutations: each guard of the record store, the open set and its import, turned off, is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    const cases = [_]struct { mutation: []const u8, check: *const fn () anyerror!void }{
        .{ .mutation = "prep-sweep-skipped", .check = record_store_fx.checkUnlisted },
        .{ .mutation = "prep-record-missing-ok", .check = record_store_fx.checkMissing },
        .{ .mutation = "prep-record-xid", .check = record_store_fx.checkOtherXid },
        .{ .mutation = "prep-record-k", .check = record_store_fx.checkLaterK },
        .{ .mutation = "prep-record-count", .check = record_store_fx.checkTwoRecords },
        .{ .mutation = "prep-open-unchecked", .check = record_store_fx.checkOpenSet },
        .{ .mutation = "prep-open-max", .check = record_store_fx.checkOpenSetMax },
        .{ .mutation = "prep-held-unchecked", .check = record_store_fx.checkHeld },
        .{ .mutation = "prep-store-unchecked", .check = record_store_fx.checkStoreIdentity },
        .{ .mutation = "apply-open-order", .check = record_store_fx.checkRecordOrder },
        .{ .mutation = "apply-open-max", .check = record_store_fx.checkRecordMax },
        .{ .mutation = "apply-open-rest", .check = record_store_fx.checkRecordRest },
        .{ .mutation = "position-open-ok", .check = record_store_fx.checkPositionOpen },
        .{ .mutation = "create-prep-leftover-ok", .check = record_store_fx.checkLeftoverSidecars },
    };
    defer cwal.fault.mutate = "";
    for (cases) |case| {
        cwal.fault.mutate = "";
        try case.check();
        cwal.fault.mutate = case.mutation;
        try expectCaught(case.mutation, case.check());
    }
    cwal.fault.mutate = "";
    // A record file named before it is durable, lost with the power.
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    try expectPowerLossCaught(RecordApplyScenario, &stream, comptime cellTags("prepared") ++ ",sidecar-prepared_written,sidecar-prepared_durable,sidecar-prepared_deleted", "prep-record-unsynced");
    // What an open relies on without making it durable.
    const open_cases = [_]struct { [:0]const u8, Unsynced }{
        .{ "open-record-unsynced", .record },
        .{ "open-record-not-rewritten", .record_failed },
        .{ "open-tail-unsynced", .envelope },
        .{ "open-tail-not-rewritten", .envelope_failed },
        .{ "open-dirs-unsynced", .creation },
        .{ "open-record-not-rewritten", .creation },
    };
    for (open_cases) |case| {
        const result: anyerror!void = if (case[1] == .creation) sweepUnsyncedCreation(&stream, case[0]) else if (sweepUnsynced(&stream, case[1], case[0])) |_| {} else |err| err;
        if (result) |_| {
            std.debug.print("mutation {s} not caught from {t}\n", .{ case[0], case[1] });
            return error.MutationNotCaught;
        } else |err| if (err == error.SweepTooLong or err == error.ChildFailed) return err;
    }
}

// ---------------------------------------------------------------------------
// #416: promotion with open prepares
// ---------------------------------------------------------------------------

/// A standby with two prepares open once it applies the one envelope the
/// run receives, then promotes.
const PromotePreparesScenario = struct {
    cell: Cell,
    envelopes: []const []u8 = &.{},

    fn init(s: *PromotePreparesScenario, stream: *Stream) !void {
        s.envelopes = stream.envelopes.items[0..1];
        try s.cell.init();
        errdefer s.cell.deinit();
        try stream.create(s.cell.main);
    }
    fn deinit(s: *PromotePreparesScenario) void {
        s.cell.deinit();
    }
    fn job(s: *const PromotePreparesScenario) Job {
        return .{ .kind = .promote, .main = s.cell.main, .progress = s.cell.progress, .envelopes = s.envelopes };
    }
    /// Node state `promoting` or later means that every open prepare's
    /// file is durable and valid. Before the rename the files are no votes
    /// and the promotion runs again; then both prepares hold and resolve.
    /// Returns whether it was already renamed.
    fn check(s: *PromotePreparesScenario, stream: *Stream, complete: bool) !bool {
        const main = s.cell.main;
        const is_standby = sidecar_module.exists(main);
        if (complete) try testing.expect(!is_standby);
        const node = (try node_state.read(main)).?;
        if (node.role != .standby) try promote_fx.expectFiles(stream, main, 1);
        if (is_standby) {
            try testing.expectEqual(@as(usize, 0), try cwal_set.listPrepared(main, &.{}));
            const fenced = standby.promoting(main);
            if (node.role == .promoting) try testing.expect(fenced);
            var handle = try replication.Standby.open(testing.allocator, main);
            if (!fenced and handle.positions().received.k == stream.bootstrap_k) handle.receive(s.envelopes[0]) catch |err| {
                handle.close();
                return err;
            };
            _ = try handle.promote();
        } else try testing.expect(node.role != .standby);
        try promote_fx.expectFiles(stream, main, 1);
        try promote_fx.expectResolves(stream, main, true);
        return !is_standby;
    }
};

test "#416 promotion: killed at every event with prepares open, it promotes again or is promoted, and each prepare resolves" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    const stats = try sweepKills(PromotePreparesScenario, &stream, "promotion with prepares", null);
    std.debug.print("promotion with prepares: {d} runs, {d} killed, {d} still a standby, {d} promoted\n", .{ stats.runs, stats.killed, stats.at_start, stats.advanced });
    try testing.expect(stats.at_start > 0 and stats.advanced > 0);
}

/// What a promotion killed at `point` left, then `kind` (the promotion
/// again, or the writer open that finishes it) killed at every event.
fn sweepPromoteAfter(stream: *Stream, point: [:0]const u8, kind: @FieldType(Job, "kind"), mutation: [:0]const u8) !Stats {
    var stats: Stats = .{};
    var at: u64 = 1;
    while (at <= max_runs) : (at += 1) {
        var scenario: PromotePreparesScenario = undefined;
        try scenario.init(stream);
        defer scenario.deinit();
        const first = scenario.job();
        if (runChild(&.{ .{ "CWAL_KILL", point }, .{ "CWAL_MUTATE", mutation } }, &first) != .killed) return error.PointNotReached;
        if (kind == .promote) try testing.expect(standby.promoting(scenario.cell.main));
        const again: Job = .{ .kind = kind, .main = scenario.cell.main, .progress = scenario.cell.progress };
        var at_buffer: [24]u8 = undefined;
        const outcome = runChild(&.{ try crashAtEnv(&at_buffer, at), .{ "CWAL_MUTATE", mutation } }, &again);
        if (outcome == .failed) return error.ChildFailed;
        const advanced = scenario.check(stream, outcome == .finished) catch |err| {
            if (mutation.len == 0) std.debug.print("after {s}: killed at event {d}: {s}\n", .{ point, at, @errorName(err) });
            return err;
        };
        stats.add(outcome, @intFromBool(advanced), 0);
        if (outcome == .finished) return stats;
    }
    return error.SweepTooLong;
}

test "#416 promotion: killed at each step with prepares open, its repair killed at every event converges" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    const cases = [_]struct { [:0]const u8, @FieldType(Job, "kind") }{
        .{ "promote-fence", .promote },    .{ "promote-prep-written", .promote }, .{ "promote-prep-renamed", .promote },
        .{ "promote-prepares", .promote }, .{ "promote-state", .promote },        .{ "promote-retire", .open },
        .{ "promote-promoted", .open },
    };
    for (cases) |case| {
        const stats = try sweepPromoteAfter(&stream, case[0], case[1], "");
        std.debug.print("promotion with prepares, repair after {s}: {d} runs, {d} killed\n", .{ case[0], stats.runs, stats.killed });
        try testing.expect(stats.killed > 0);
    }
}

/// The prepare files' operations and the steps after them, where the node
/// state already vouches for the files.
const promote_loss_tags = cellTags("prep") ++ ",promote-prepares,node-state-written,node-state-renamed,promote-state,promote-retire,promote-promoted";

test "#416 promotion: power loss at each step from the first prepare file on, and ENOSPC or EIO at each prepare file operation, leaves a standby that promotes again or the promoted set" {
    if (!cwal_set.available) return error.SkipZigTest;
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    const stats = try sweepCellPowerLoss(PromotePreparesScenario, &stream, "promotion with prepares", promote_loss_tags, "");
    const faults = try sweepCellFailures(PromotePreparesScenario, &stream, "promotion with prepares", comptime cellTags("prep"));
    std.debug.print("promotion with prepares, power loss: {d} runs, {d} killed; {d} failed operations (ENOSPC and EIO)\n", .{ stats.runs, stats.killed, faults });
    try testing.expect(stats.advanced > 0 and faults > 0);
}

test "#416 mutations: each guard of a promotion with open prepares, turned off, is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    const cases = [_]struct { mutation: []const u8, check: *const fn () anyerror!void }{
        .{ .mutation = "promote-prep-dropped", .check = promote_fx.checkPromote },
        .{ .mutation = "promote-store-untranslated", .check = promote_fx.checkPromote },
        .{ .mutation = "promote-floor-no-prepares", .check = promote_fx.checkPromote },
        .{ .mutation = "promote-store-unchecked", .check = promote_fx.checkStoreIdentity },
        .{ .mutation = "promote-occupant-unchecked", .check = promote_fx.checkOccupant },
        .{ .mutation = "promote-copy-ok", .check = promote_fx.checkCopiedStandby },
        .{ .mutation = "promote-prep-unlisted-ok", .check = promote_fx.checkUnlistedFiles },
        .{ .mutation = "standby-prep-listed", .check = promote_fx.checkUnlistedFiles },
        .{ .mutation = "replica-prep-holds", .check = promote_fx.checkUnlistedFiles },
        .{ .mutation = "alone-prepares-refused", .check = promote_fx.checkRepair },
        .{ .mutation = "alone-write-held-ok", .check = promote_fx.checkAloneWrite },
    };
    defer cwal.fault.mutate = "";
    for (cases) |case| {
        cwal.fault.mutate = "";
        try case.check();
        cwal.fault.mutate = case.mutation;
        try expectCaught(case.mutation, case.check());
    }
    cwal.fault.mutate = "";
    var stream: Stream = undefined;
    try stream.init();
    defer stream.deinit();
    // The files written after node state `promoting`.
    if (sweepPromoteAfter(&stream, "promote-state", .promote, "promote-prep-late")) |_| {
        std.debug.print("mutation promote-prep-late not caught\n", .{});
        return error.MutationNotCaught;
    } else |err| if (err == error.SweepTooLong or err == error.ChildFailed or err == error.PointNotReached) return err;
    // A file named before it is durable, lost with the power.
    if (sweepCellPowerLoss(PromotePreparesScenario, &stream, "", promote_loss_tags, "promote-prep-unsynced")) |_| {
        std.debug.print("mutation promote-prep-unsynced not caught\n", .{});
        return error.MutationNotCaught;
    } else |err| if (err == error.SweepTooLong or err == error.ChildFailed) return err;
}

// ---------------------------------------------------------------------------
// The source's state file (#493)
// ---------------------------------------------------------------------------

const StateJob = struct {
    /// Which handle relies on the state slot that is not durable: the one
    /// whose store left it, another live one, or one that opens after the
    /// process died.
    who: enum { same, second, reopened } = .same,
    /// Cuts of the work. The second also adopts a new WAL generation and
    /// reclaims the envelope the first one shipped.
    rounds: usize = 1,
    /// The state store that fails after its write; 0: none, in the first
    /// process of a `reopened` run.
    fail_at: u64 = 0,
    /// The event after it at which the power is lost.
    loss_at: u64 = 0,
    /// Added to `loss_at`: which unsynced writes the power loss keeps.
    seed: u64 = 0,
    /// The step of making the slot durable that fails once.
    settle_fail: ?[:0]const u8 = null,
};

/// The events at which losing the state slot matters: after it was served,
/// before a segment removal, and with the next slot or the rewritten one
/// unsynced.
const state_loss_tags = "segment-dir-op,repl-state_written,repl-state_rewritten,served";

/// A source of main and store `vec` with segments of one envelope each, and
/// a standby "b" created from its bootstrap.
const StateRun = struct {
    tmp: testing.TmpDir,
    set: history_fx.Set = .{},
    buffers: [3][std.fs.max_path_bytes]u8 = undefined,
    progress: [:0]const u8 = undefined,
    standby_main: [:0]const u8 = undefined,

    fn init(run: *StateRun) !void {
        run.* = .{ .tmp = testing.tmpDir(.{}) };
        errdefer run.tmp.cleanup();
        try run.set.create(&run.tmp, true);
        run.progress = try testingDbPath(&run.buffers[0], run.tmp.sub_path[0..], "progress");
        run.standby_main = try testingDbPath(&run.buffers[1], run.tmp.sub_path[0..], "standby.zova");
        const bootstrap = try testingDbPath(&run.buffers[2], run.tmp.sub_path[0..], "bootstrap");
        {
            var db = try history_fx.open(run.set.main);
            defer db.deinit();
            try history_fx.a3Txn(&db, 2, 0);
            const at = try db.exportBootstrap(bootstrap, "b");
            try testing.expectEqual(@as(u64, 1), at.k);
        }
        try replication.Standby.create(run.standby_main, bootstrap);
    }

    fn deinit(run: *StateRun) void {
        run.tmp.cleanup();
    }

    fn rows(db: *Database) ![]const u8 {
        var stmt = try db.prepare("select group_concat(x || hex(y)) from (select x, y from t order by x)");
        defer stmt.deinit();
        _ = try stmt.step();
        return testing.allocator.dupe(u8, stmt.columnText(0));
    }

    /// After a killed, power-lost or finished run: the standby receives
    /// what the source shipped, the source commits other work and cuts
    /// past it, and the standby follows. It must hold the source's rows,
    /// every shipped envelope must be the source's, and the history is
    /// whole: not invalidated, and readable from `first_k`.
    fn check(run: *StateRun) !void {
        const a = testing.allocator;
        const reported = try Reported.read(run.progress);
        var follower = try replication.Standby.open(a, run.standby_main);
        var closed = false;
        defer if (!closed) follower.close();
        var db = try history_fx.open(run.set.main);
        defer db.deinit();
        const position = try db.historyPosition();
        var k: u64 = 2;
        while (k <= reported.shipped) : (k += 1) {
            const bytes = try run.shipped(k);
            defer a.free(bytes);
            try follower.receive(bytes);
        }
        _ = try follower.apply(0);
        try testing.expect(!(try db.replicationStatus(a)).invalidated);
        var n: usize = 0;
        while (n < 3) : (n += 1) {
            try history_fx.a3Txn(&db, 1, n);
            _ = try history_fx.cut(&db);
        }
        const last = (try db.historyPosition()).k;
        k = 2;
        while (k <= reported.shipped) : (k += 1) {
            const bytes = try run.shipped(k);
            defer a.free(bytes);
            const own = db.readEnvelope(a, position.history_id, k) catch |err| if (err == error.ReplicationHistoryUnavailable) continue else return err;
            defer a.free(own);
            if (!std.mem.eql(u8, own, bytes)) return error.EnvelopeReused;
        }
        k = follower.positions().received.k + 1;
        while (k <= last) : (k += 1) {
            const bytes = try db.readEnvelope(a, position.history_id, k);
            defer a.free(bytes);
            try follower.receive(bytes);
        }
        _ = try follower.apply(0);
        follower.close();
        closed = true;
        var reader = try Database.openWithOptions(run.standby_main, .{ .read_only = true });
        defer reader.deinit();
        const theirs = try rows(&reader);
        defer a.free(theirs);
        const ours = try rows(&db);
        defer a.free(ours);
        if (!std.mem.eql(u8, ours, theirs)) return error.StandbyDiverged;
        if (position.k < reported.shipped) return error.ShippedEnvelopeLost;
        k = (try source_fx.loadState(run.set.main)).first_k;
        while (k <= last) : (k += 1) a.free(try db.readEnvelope(a, position.history_id, k));
    }

    fn shipped(run: *const StateRun, k: u64) ![]u8 {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        return fixtures.readFile(testing.allocator, try std.fmt.bufPrintSentinel(&buffer, "{s}-{d}", .{ run.progress, k }, 0));
    }
};

const StateCase = struct { who: @FieldType(StateJob, "who"), unsynced: Unsynced, rounds: usize = 1 };
const state_cases = [_]StateCase{
    .{ .who = .same, .unsynced = .state },
    .{ .who = .same, .unsynced = .state_failed },
    .{ .who = .second, .unsynced = .state },
    .{ .who = .second, .unsynced = .state_failed, .rounds = 2 },
    .{ .who = .reopened, .unsynced = .state, .rounds = 2 },
};

/// `sweepSourceStateRound` once per power-loss round
/// (`cwal.PowerLossRounds`), summed.
fn sweepSourceState(case: StateCase, settle_fail: ?[:0]const u8, kind: [:0]const u8, mutation: [:0]const u8, seed: u64) !usize {
    var total: usize = 0;
    var rounds: cwal.PowerLossRounds = .init(true, mutation);
    while (rounds.next()) |_| total += try sweepSourceStateRound(case, settle_fail, kind, mutation, seed);
    return total;
}

/// Leave each state store of a source's work unsynced in turn (its writer
/// died before the sync, or the sync failed), then lose the power at each
/// later event, the end included. Returns the losses.
fn sweepSourceStateRound(case: StateCase, settle_fail: ?[:0]const u8, kind: [:0]const u8, mutation: [:0]const u8, seed: u64) !usize {
    var losses: usize = 0;
    var n: u64 = 1;
    while (n <= max_runs) : (n += 1) {
        var at: u64 = 1;
        events: while (at <= max_runs) : (at += 1) {
            var outcomes: cwal.PowerLossOutcomes = .init(at);
            while (outcomes.next()) {
                var run: StateRun = undefined;
                try run.init();
                defer run.deinit();
                var job: Job = .{ .kind = .source_state, .main = run.set.main, .progress = run.progress, .unsynced = case.unsynced, .state = .{ .who = case.who, .rounds = case.rounds, .fail_at = n, .loss_at = at, .seed = seed, .settle_fail = settle_fail } };
                var n_buffer: [40]u8 = undefined;
                var at_buffer: [24]u8 = undefined;
                var seed_buffer: [24]u8 = undefined;
                var outcome: Outcome = undefined;
                if (case.who == .reopened) {
                    var first = job;
                    first.state = .{ .who = .same, .rounds = case.rounds };
                    const point = try std.fmt.bufPrintSentinel(&n_buffer, "repl-state_written:{d}", .{n}, 0);
                    switch (runChild(&.{.{ "CWAL_KILL", point }}, &first)) {
                        .killed => {},
                        .finished => return losses,
                        .failed => return error.ChildFailed,
                    }
                    const at_env = try crashAtEnv(&at_buffer, at);
                    outcome = runChild(&.{
                        .{ "CWAL_CRASH_TAG", state_loss_tags },
                        at_env,
                        .{ "CWAL_POWERLOSS", "1" },
                        .{ "CWAL_SEED", try std.fmt.bufPrintSentinel(&seed_buffer, "{d}", .{seed + at}, 0) },
                        .{ "CWAL_MUTATE", mutation },
                    }, &job);
                } else {
                    outcome = runChild(&.{ .{ "CWAL_MUTATE", mutation }, .{ "CWAL_FAIL_KIND", kind } }, &job);
                    if (outcome == .finished and (try Reported.read(run.progress)).failures == 0) return losses;
                }
                if (outcome == .failed) return error.ChildFailed;
                if (outcome == .killed) losses += 1;
                run.check() catch |err| {
                    if (mutation.len == 0) std.debug.print("source state, {t} handle, {t}: store {d}, power loss at event {d}: {s}\n", .{ case.who, case.unsynced, n, at, @errorName(err) });
                    return err;
                };
                if (outcome == .finished) break :events;
            }
        } else return error.SweepTooLong;
    }
    return error.SweepTooLong;
}

test "#493 source state: power lost after a handle relied on an unsynced state slot never reuses a shipped envelope or loses history" {
    if (!cwal_set.available) return error.SkipZigTest;
    var failed = false;
    for (state_cases) |case| {
        const losses = sweepSourceState(case, null, "io", "", 0) catch {
            failed = true;
            continue;
        };
        std.debug.print("source state, {t} handle, {t}: {d} power losses\n", .{ case.who, case.unsynced, losses });
        try testing.expect(losses > 0);
    }
    try testing.expect(!failed);
}

test "#493 source state: a state slot that cannot be made durable is not served, and the retry serves it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][2][:0]const u8{ .{ "repl-state-rewrite", "full" }, .{ "repl-state-resync", "io" } }) |step| {
        for ([_]@FieldType(StateJob, "who"){ .same, .second }) |who| {
            const losses = try sweepSourceState(.{ .who = who, .unsynced = .state_failed }, step[0], step[1], "", 0);
            try testing.expect(losses > 0);
        }
    }
}

test "#493 mutations: a state slot served without its rewrite or sync, or counted durable early, and a nested lock after a failed store are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    const failed: StateCase = .{ .who = .second, .unsynced = .state_failed };
    const cases = [_]struct { [:0]const u8, StateCase }{
        .{ "repl-state-unsettled", .{ .who = .same, .unsynced = .state_failed } },
        .{ "repl-state-unsettled", state_cases[4] },
        .{ "repl-state-not-rewritten", failed },
        .{ "repl-state-not-resynced", failed },
        .{ "repl-synced-early", failed },
    };
    for (cases) |case| {
        // Which writes a power loss keeps is the seed's: one set of seeds
        // may keep the very slot the mutation leaves at risk.
        const caught = for (0..16) |set| {
            _ = sweepSourceState(case[1], null, "io", case[0], set * 1000) catch |err| break err;
        } else {
            std.debug.print("mutation {s} not caught\n", .{case[0]});
            return error.MutationNotCaught;
        };
        if (caught == error.SweepTooLong or caught == error.ChildFailed) return caught;
        std.debug.print("mutation {s} ({t} handle): {s}\n", .{ case[0], case[1].who, @errorName(caught) });
    }
    defer cwal.fault.mutate = "";
    cwal.fault.mutate = "repl-nested-poisoned-ok";
    try expectCaught("repl-nested-poisoned-ok", source_fx.checkNestedAfterFailedStore());
}

// ---------------------------------------------------------------------
// S1 step 4 (#370), group E: power loss, ENOSPC and EIO at the record of
// a discontinuity that an open finds.
// ---------------------------------------------------------------------

/// The open's discontinuity record: its named point, and its state store's
/// write and sync.
const discontinuity_loss_tags = "repl-invalidate,repl-state-write,repl-state_written,repl-state-sync,repl-state_synced";
const discontinuity_fail_tags = "repl-state-write,repl-state-sync";

/// As "a member WAL removed while no handle had the set open is a
/// discontinuity at the next open" (replication_history_tests.zig): a
/// writer in another process copies frames at cut 1, commits more and is
/// killed, and main's WAL is then removed. The run opens the set, which
/// finds the discontinuity and records it. A record that a crash or power
/// loss lost is found again by the next open, which the check makes: it
/// must report the discontinuity at k 1 and refuse a cut, and a re-mint
/// starts a new history that cuts.
const DiscontinuityScenario = struct {
    cell: Cell,
    set: history_fx.Set,

    fn init(s: *DiscontinuityScenario, _: anytype) !void {
        try s.cell.init();
        errdefer s.cell.deinit();
        s.set = .{};
        try s.set.create(&s.cell.tmp, false);
        {
            var child = try cwal_child.spawn(writer, .{s.set.main}, .{});
            defer child.kill();
            var byte: [1]u8 = undefined;
            try child.receive(&byte);
        }
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const wal = try std.fmt.bufPrint(&buffer, "{s}" ++ protect.hidden_wal_suffix, .{s.set.main});
        try std.Io.Dir.cwd().deleteFile(std.testing.io, wal);
    }
    /// Runs until it is killed.
    fn writer(main: [:0]const u8) !void {
        var db = try history_fx.open(main);
        try db.exec("insert into t values (1, 2)");
        _ = try history_fx.cut(&db);
        try db.exec("insert into t values (3, 4)");
        try test_child.parent.send("r");
        var byte: [1]u8 = undefined;
        try test_child.parent.receive(&byte);
    }
    fn deinit(s: *DiscontinuityScenario) void {
        s.cell.deinit();
    }
    fn job(s: *const DiscontinuityScenario) Job {
        return .{ .kind = .open, .main = s.set.main, .progress = s.cell.progress };
    }
    fn check(s: *DiscontinuityScenario, _: anytype, complete: bool) !bool {
        var db = try history_fx.open(s.set.main);
        defer db.deinit();
        const status = try db.replicationStatus(testing.allocator);
        try testing.expect(status.invalidated);
        try testing.expectEqual(Database.ReplicationInvalidationReason.discontinuity, status.invalidation_reason);
        try testing.expectEqual(@as(u64, 1), status.invalidation_last_valid_k);
        try testing.expectError(error.ReplicationHistoryDiscontinuity, history_fx.cut(&db));
        try db.remintHistory();
        try db.exec("insert into t values (5, 6)");
        try testing.expectEqual(@as(u64, 1), try history_fx.cut(&db));
        return complete;
    }
};

test "S1 discontinuity: power loss, ENOSPC or EIO at an open's discontinuity record leaves it recorded or found again, and a re-mint goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    var none: void = {};
    const stats = try sweepCellPowerLoss(DiscontinuityScenario, &none, "discontinuity", discontinuity_loss_tags, "");
    std.debug.print("discontinuity, power loss: {d} runs, {d} killed\n", .{ stats.runs, stats.killed });
    try testing.expect(stats.killed > 0);
    const faults = try sweepCellFailures(DiscontinuityScenario, &none, "discontinuity", discontinuity_fail_tags);
    std.debug.print("discontinuity: {d} failed operations (ENOSPC and EIO)\n", .{faults});
    try testing.expect(faults > 0);
}

test "S1 discontinuity mutation: a new generation adopted durably before the discontinuity's record is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    var none: void = {};
    try expectPowerLossCaught(DiscontinuityScenario, &none, discontinuity_loss_tags, "discontinuity-adopt-first");
}

test "#601 mutation: a load that returns its last decoded state for changed bytes is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer cwal.fault.mutate = "";
    cwal.fault.mutate = "repl-state-stale-decode";
    try expectCaught("repl-state-stale-decode", state_fx.checkLoadAfterChange());
}

/// A plugin's call that writes twice, in a query outside a transaction.
const PluginWriteScenario = struct {
    tmp: testing.TmpDir,
    buffers: [2][std.fs.max_path_bytes]u8 = undefined,
    pairs: plugin_fx.PairPlugin = undefined,
    main: [:0]const u8 = undefined,
    progress: [:0]const u8 = undefined,

    fn init(s: *PluginWriteScenario, replicated: bool) !void {
        s.* = .{ .tmp = testing.tmpDir(.{}) };
        errdefer s.tmp.cleanup();
        s.main = try testingDbPath(&s.buffers[0], s.tmp.sub_path[0..], "main.zova");
        s.progress = try testingDbPath(&s.buffers[1], s.tmp.sub_path[0..], "progress");
        try s.pairs.init();
        try s.pairs.create(s.main);
        if (replicated) {
            var db = try Database.openWithOptionsAndExtensions(s.main, .{}, s.pairs.registry());
            defer db.deinit();
            try db.enableReplication(.{});
        }
        var db = try Database.openWithOptionsAndExtensions(s.main, .{}, s.pairs.registry());
        defer db.deinit();
        try db.exec("select zova_c_test_write_pair(1)");
    }
    fn deinit(s: *PluginWriteScenario) void {
        s.tmp.cleanup();
    }
    fn job(s: *const PluginWriteScenario) Job {
        return .{ .kind = .plugin_write, .main = s.main, .progress = s.progress };
    }
    /// The call's two rows are there or neither is, both once the call
    /// returned, and the next call works. Returns whether they are.
    fn check(s: *PluginWriteScenario, replicated: bool, complete: bool) !bool {
        const reported = try Reported.read(s.progress);
        var db = try Database.openWithOptionsAndExtensions(s.main, .{}, s.pairs.registry());
        defer db.deinit();
        const written = try queryInt(&db, "select count(*) from _zova_ext_c_test_rows where id = 2");
        try testing.expect(written == 0 or written == 2);
        if (complete or reported.cycle == 1) try testing.expectEqual(@as(i64, 2), written);
        try db.exec("select zova_c_test_write_pair(3)");
        try testing.expectEqual(4 + written, try queryInt(&db, "select zova_c_test_read(0)"));
        try expectQuickCheck(&db);
        if (replicated) {
            _ = try history_fx.cut(&db);
            try testing.expect(!(try db.replicationStatus(testing.allocator)).invalidated);
        }
        return written == 2;
    }
};

test "#725 a plugin's write in a query outside a transaction, killed at every event, happens completely or not at all" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| for ([_]bool{ false, true }) |power_loss| {
        var stats: Stats = .{};
        var at: u64 = 1;
        while (at <= max_runs) : (at += 1) {
            errdefer std.debug.print("#725 replicated={}, power loss={}, event {d}\n", .{ replicated, power_loss, at });
            var s: PluginWriteScenario = undefined;
            try s.init(replicated);
            defer s.deinit();
            var at_buffer: [24]u8 = undefined;
            var seed_buffer: [24]u8 = undefined;
            const job = s.job();
            const outcome = runChild(&.{
                try crashAtEnv(&at_buffer, at),
                .{ "CWAL_POWERLOSS", if (power_loss) "1" else "" },
                .{ "CWAL_SEED", try std.fmt.bufPrintSentinel(&seed_buffer, "{d}", .{at}, 0) },
            }, &job);
            if (outcome == .failed) return error.ChildFailed;
            stats.add(outcome, @intFromBool(try s.check(replicated, outcome == .finished)), 0);
            if (outcome == .finished) break;
        } else return error.SweepTooLong;
        std.debug.print("#725 replicated={}, power loss={}: {d} runs, {d} killed, {d} without the write, {d} with it\n", .{ replicated, power_loss, stats.runs, stats.killed, stats.at_start, stats.advanced });
        try testing.expect(stats.at_start > 0 and stats.advanced > 1);
    };
}
