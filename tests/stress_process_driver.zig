//! Process roles of the multi-process stress test (issue #265), driven by
//! scripts/stress-multi-process.py. Each role is one process on its own
//! handle; the model is in stress_common.zig.
//!
//!   init   <dir> <config> <seed>              create the set
//!   writer <dir> <config> <seed>              commit generations from the
//!                                             current head until killed
//!   reader <dir> <config> <seed> <stop file>  check read transactions until
//!                                             the stop file exists
//!   verify <dir> <config> <seed>              check the closed set
//!
//! Exit status: 0 ok, 1 invariant violated, 3 (verify only) the files of a
//! bound WAL set ended at different commits, the documented limit of WAL
//! without the cross-file commit protocol.

const std = @import("std");
const zova = @import("zova");
const common = @import("stress_common.zig");

const allocator = std.heap.c_allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn isLockError(err: anyerror) bool {
    return err == error.Busy or err == error.BusySnapshot or err == error.Locked;
}

fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io(), path, .{}) catch return false;
    return true;
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 5) {
        std.debug.print("usage: {s} init|writer|reader|verify <dir> <config> <seed> [stop file]\n", .{args[0]});
        return 2;
    }
    const role = args[1];
    const paths = try common.SetPaths.init(allocator, args[2]);
    const config = common.Config.parse(args[3]) orelse return error.InvalidArgument;
    const seed = try std.fmt.parseInt(u64, args[4], 10);
    const payload_buffer = try allocator.alloc(u8, common.payload_buffer_len);
    var violation: common.Violation = .{};

    if (std.mem.eql(u8, role, "init")) {
        try common.createSet(paths, config);
        return 0;
    }

    if (std.mem.eql(u8, role, "writer")) {
        var db = try zova.Database.openWithOptions(paths.main, .{ .busy_timeout_ms = 5000 });
        defer db.deinit();
        var gen = try common.readHead(&db) + 1;
        std.debug.print("writer: start at gen {d}\n", .{gen});
        while (true) {
            writeOne(&db, seed, gen, payload_buffer) catch |err| {
                db.rollback() catch {};
                if (isLockError(err)) continue;
                return err;
            };
            if (gen % 100 == 0) std.debug.print("writer: committed gen {d}\n", .{gen});
            gen += 1;
        }
    }

    if (std.mem.eql(u8, role, "reader")) {
        if (args.len != 6) return error.InvalidArgument;
        // A read-write handle: after the writer is killed in rollback-journal
        // mode, the next reader must roll the hot journal back.
        var db = try zova.Database.openWithOptions(paths.main, .{ .busy_timeout_ms = 5000 });
        defer db.deinit();
        // Tell the runner this handle is open; it starts the writer after
        // every reader is ready.
        try std.Io.File.stdout().writeStreamingAll(io(), "ready\n");
        // Several readers share a seed; the start time separates their picks.
        var prng = std.Random.DefaultPrng.init(seed +% @as(u64, @truncate(@as(u96, @bitCast(std.Io.Clock.awake.now(io()).toNanoseconds())))));
        var reads: u64 = 0;
        var busy: u64 = 0;
        var last_head: u64 = 0;
        while (!exists(args[5])) {
            const head = readOne(&db, config, seed, prng.random(), payload_buffer, &violation) catch |err| {
                db.rollback() catch {};
                if (err == error.StressViolation) {
                    std.debug.print("reader: VIOLATION {s}\n", .{violation.text()});
                    return 1;
                }
                if (isLockError(err)) {
                    busy += 1;
                    continue;
                }
                return err;
            };
            if (head < last_head) {
                std.debug.print("reader: VIOLATION head moved back from {d} to {d}\n", .{ last_head, head });
                return 1;
            }
            last_head = head;
            reads += 1;
        }
        std.debug.print("reader: {d} reads, {d} busy, last head {d}\n", .{ reads, busy, last_head });
        return 0;
    }

    if (std.mem.eql(u8, role, "verify")) {
        var db = zova.Database.open(paths.main) catch |err| {
            // Every bound-store write also bumps an epoch in main and in the
            // store, and open refuses a set whose epochs differ. After a kill
            // in WAL mode that is how files at different commits show up.
            if (err == error.BoundStoreInvalid and !config.consistentAcrossFiles()) {
                std.debug.print("verify: open refused the set (BoundStoreInvalid), files at different commits\n", .{});
                return 3;
            }
            return err;
        };
        defer db.deinit();
        const result = common.verifyClosedSet(&db, allocator, config, seed, payload_buffer, &violation) catch |err| switch (err) {
            error.StressViolation => {
                std.debug.print("verify: VIOLATION {s}\n", .{violation.text()});
                return 1;
            },
            else => return err,
        };
        std.debug.print("verify: head {d}{s}\n", .{ result.head, if (result.cross_file_mismatch) ", files at different commits" else "" });
        return if (result.cross_file_mismatch) 3 else 0;
    }
    return error.InvalidArgument;
}

fn writeOne(db: *zova.Database, seed: u64, gen: u64, payload_buffer: []u8) !void {
    try db.beginImmediate();
    try common.writeGeneration(db, seed, gen, payload_buffer);
    try db.commit();
}

fn readOne(db: *zova.Database, config: common.Config, seed: u64, random: std.Random, payload_buffer: []u8, violation: *common.Violation) !u64 {
    try db.begin();
    const head = try common.checkView(db, allocator, config, seed, random, payload_buffer, violation);
    try db.rollback();
    return head;
}
