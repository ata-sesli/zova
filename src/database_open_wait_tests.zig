//! An open beside an operation that holds the set alone (#791). Part of
//! test-cwal-membership.
const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const filesystem = @import("database/filesystem.zig");
const replication = @import("replication.zig");
const standby_tests = @import("replication_standby_tests.zig");
const test_child = @import("test_child.zig");
const cwal_child = @import("cwal/child.zig");
const Set = @import("database_relocate_tests.zig").Set;
const Database = zova.Database;
const testing = std.testing;

/// Every operation that holds the set alone, and the changes of the member
/// list that do not.
const Operation = enum {
    relocate,
    /// The removal of the store, whose file is lost (#630).
    drop,
    enable,
    disable,
    remint,
    /// The next open rolls back an enable that was killed.
    finish_enable,
    /// The next open finishes a promotion that was killed.
    finish_promotion,
    promote,
    bind,
    unbind,
    /// Another store in the slot of the one that was unbound.
    rebind,

    fn holdsAlone(self: Operation) bool {
        return switch (self) {
            .bind, .unbind, .rebind => false,
            else => true,
        };
    }

    /// Where it holds the set alone, and no longer the gate. The removal of
    /// lost stores does so from its open on.
    fn alonePoint(self: Operation) []const u8 {
        return if (self == .drop) "drop-opened" else "alone";
    }
};

fn run(operation: Operation, main: []const u8, moved: []const u8) !void {
    const main_z = try testing.allocator.dupeSentinel(u8, main, 0);
    defer testing.allocator.free(main_z);
    const moved_z = try testing.allocator.dupeSentinel(u8, moved, 0);
    defer testing.allocator.free(moved_z);
    switch (operation) {
        .relocate => _ = try Database.relocateStores(main_z, &.{.{ .kind = .object, .path = moved_z }}, .{}),
        .drop => {
            var dropped = try Database.dropLostStores(testing.allocator, main_z, &.{.{ .kind = .object }}, .{ .confirm_data_loss = true });
            dropped.deinit(testing.allocator);
        },
        .promote => {
            var handle = try replication.Standby.open(testing.allocator, main_z);
            _ = try handle.promote();
        },
        else => {
            var db = try Database.openWithOptions(main_z, .{ .busy_timeout_ms = 100 });
            defer db.deinit();
            switch (operation) {
                .enable => try db.enableReplication(.{}),
                .disable => try db.disableReplication(),
                .remint => try db.remintHistory(),
                .bind => try db.bindGraphStore(moved_z),
                .unbind => try db.unbindObjectStore(),
                .rebind => {
                    try db.unbindObjectStore();
                    try db.exec("pragma wal_checkpoint(passive)");
                    try db.bindObjectStore(moved_z);
                },
                else => {},
            }
        },
    }
}

const Fixture = struct {
    set: ?Set = null,
    standby: ?standby_tests.ZovaStandby = null,
    main: [:0]const u8 = undefined,
    moved: [:0]const u8 = "",
    dir_buffer: [std.fs.max_path_bytes]u8 = undefined,
    dir: []const u8 = undefined,

    fn init(self: *Fixture, operation: Operation) !void {
        self.* = .{};
        switch (operation) {
            .promote, .finish_promotion => {
                self.standby = @as(standby_tests.ZovaStandby, undefined);
                try self.standby.?.init(false);
                self.main = self.standby.?.main;
                self.dir = self.standby.?.dir;
                if (operation == .finish_promotion) try self.killed(.promote, "promote-retire");
            },
            else => {
                self.set = try Set.init();
                self.main = self.set.?.main;
                self.dir = try std.fmt.bufPrint(&self.dir_buffer, ".zig-cache/tmp/{s}", .{self.set.?.tmp.sub_path[0..]});
                switch (operation) {
                    .relocate => {
                        try self.set.?.rename("objects.zova", "moved.zova");
                        self.moved = try self.set.?.path("moved.zova");
                    },
                    .drop => try self.set.?.tmp.dir.deleteFile(testing.io, "objects.zova"),
                    .bind, .rebind => {
                        self.moved = try self.set.?.path("other.zova");
                        try if (operation == .bind) zova.createGraphStore(self.moved) else zova.createObjectStore(self.moved);
                    },
                    .disable, .remint => try run(.enable, self.main, ""),
                    .finish_enable => try self.killed(.enable, "repl_enable_checkpoints"),
                    else => {},
                }
            },
        }
    }

    fn deinit(self: *Fixture) void {
        if (self.set) |*set| set.deinit();
        if (self.standby) |*standby| standby.deinit();
    }

    fn killed(self: *Fixture, operation: Operation, point: []const u8) !void {
        var child = try cwal_child.spawn(run, .{ operation, self.main, self.moved }, .{ .env = &.{.{ "CWAL_KILL", point }} });
        try testing.expectEqual(.killed, try cwal_child.outcome(&child));
    }

    fn reached(self: *Fixture, child: *test_child.Child, point: []const u8) !void {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        return child.reaches(try std.fmt.bufPrint(&buffer, "{s}/{s}.reached", .{ self.dir, point }));
    }

    fn go(self: *Fixture, point: []const u8) !void {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "{s}/{s}.go", .{ self.dir, point });
        (try std.Io.Dir.cwd().createFile(testing.io, path, .{})).close(testing.io);
    }
};

/// Whether both files of the set can be read afterwards, and what the open saw.
fn openIt(operation: Operation, main: []const u8, read_only: bool) !void {
    const main_z = try testing.allocator.dupeSentinel(u8, main, 0);
    defer testing.allocator.free(main_z);
    var db = Database.openWithOptions(main_z, .{ .read_only = read_only, .busy_timeout_ms = 100 }) catch |err| {
        // A standby opens no reader from the promotion's fence on.
        if (operation == .promote and read_only and err == error.Busy) return;
        return err;
    };
    defer db.deinit();
    if (operation == .promote or operation == .finish_promotion) return;
    if (operation == .bind) _ = try db.hasGraphNode("g", "n");
    try testing.expectEqual(operation != .unbind and operation != .rebind and operation != .drop, try db.hasObject(zova.objectId("payload")));
    if (!read_only) _ = try db.putObject("beside");
}

fn openInThread(result: *anyerror!void, operation: Operation, main: []const u8, read_only: bool) void {
    result.* = openIt(operation, main, read_only);
}

/// `run` on this thread, and an open on another one of this process.
fn bothInOne(operation: Operation, main: []const u8, moved: []const u8, read_only: bool) !void {
    var result: anyerror!void = error.NotRun;
    const thread = try std.Thread.spawn(.{}, openLater, .{ &result, operation, main, read_only });
    const own = run(operation, main, moved);
    thread.join();
    try own;
    return result;
}

fn openLater(result: *anyerror!void, operation: Operation, main: []const u8, read_only: bool) void {
    // The other thread is at its pause by then; if not, nothing is lost.
    testing.io.sleep(.fromMilliseconds(500), .awake) catch {};
    openInThread(result, operation, main, read_only);
}

/// False if the open and the operation wait for each other.
fn beside(operation: Operation, read_only: bool, one_process: bool, mutation: []const u8) !bool {
    var fixture: Fixture = undefined;
    try fixture.init(operation);
    defer fixture.deinit();
    const env: []const [2][]const u8 = &.{
        .{ "CWAL_PAUSE", operation.alonePoint() }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "o" }, .{ "CWAL_MUTATE", mutation },
    };
    var holder = if (one_process)
        try cwal_child.spawn(bothInOne, .{ operation, fixture.main, fixture.moved, read_only }, .{ .env = env })
    else
        try cwal_child.spawn(run, .{ operation, fixture.main, fixture.moved }, .{ .env = env });
    var holder_open = true;
    defer if (holder_open) holder.kill();
    var name: [32]u8 = undefined;
    const paused = try std.fmt.bufPrint(&name, "o.{s}", .{operation.alonePoint()});
    try fixture.reached(&holder, paused);
    var opener: ?test_child.Child = if (one_process) null else try cwal_child.spawn(openIt, .{ operation, fixture.main, read_only }, .{ .env = &.{.{ "CWAL_MUTATE", mutation }} });
    var opener_open = !one_process;
    defer if (opener_open) opener.?.kill();
    try testing.io.sleep(.fromMilliseconds(if (one_process) 800 else 300), .awake);
    try testing.expect(holder.running());
    if (opener) |*child| try testing.expect(child.running());
    try fixture.go(paused);
    const limit: i64 = if (mutation.len == 0) 60_000 else 3_000;
    if (!try holder.endsWithin(limit)) return false;
    holder_open = false;
    try testing.expectEqual(.finished, try cwal_child.outcome(&holder));
    if (opener) |*child| {
        if (!try child.endsWithin(limit)) return false;
        opener_open = false;
        try testing.expectEqual(.finished, try cwal_child.outcome(child));
    }
    for ([_]bool{ true, false }) |reader| {
        var db = try Database.openWithOptions(fixture.main, .{ .read_only = reader });
        db.deinit();
    }
    return true;
}

test "#791 an open beside an operation that holds the set alone waits for it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Operation)) |operation| for ([_]bool{ true, false }) |read_only| {
        if (!operation.holdsAlone()) continue;
        for ([_]bool{ false, true }) |one_process| {
            errdefer std.debug.print("case {t} read_only={} one_process={}\n", .{ operation, read_only, one_process });
            if (!try beside(operation, read_only, one_process, "")) return error.WaitsForever;
        }
    };
}

test "#791 mutation open-waits-with-gate: the open and the operation wait for each other" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |one_process| {
        try testing.expect(!try beside(.relocate, true, one_process, "open-waits-with-gate"));
    }
}

/// `operation` runs and closes while an open is at `point`: "open-gate" when
/// it has read the set and gets the gate only then, "read-file" when it is
/// about to read main. `held`: a handle opened since keeps the set open.
fn after(operation: Operation, comptime point: []const u8, read_only: bool, held: bool, mutation: []const u8) !cwal_child.Outcome {
    var fixture: Fixture = undefined;
    try fixture.init(operation);
    defer fixture.deinit();
    // A reader that recovers the standby keeps other appliers out; one that
    // finds an applier does not.
    var applier: ?replication.Standby = if (operation == .promote) try replication.Standby.open(testing.allocator, fixture.main) else null;
    defer if (applier) |*handle| handle.close();
    var opener = try cwal_child.spawn(openIt, .{ operation, fixture.main, read_only }, .{ .env = &.{
        .{ "CWAL_PAUSE", point }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "o" }, .{ "CWAL_MUTATE", mutation },
    } });
    var opener_open = true;
    defer if (opener_open) opener.kill();
    try fixture.reached(&opener, "o." ++ point);
    if (applier) |handle| {
        // `promote` closes the handle, also when it fails.
        applier = null;
        var standby = handle;
        if (blocksPromotion(operation, point)) {
            try promotionBlocked(&fixture, &opener, &opener_open, &standby, point);
            return error.PromotionBlocked;
        }
        _ = try standby.promote();
    } else try run(operation, fixture.main, fixture.moved);
    var handle: ?Database = if (held) try Database.openWithOptions(fixture.main, .{ .read_only = operation == .promote }) else null;
    defer if (handle) |*db| db.deinit();
    try fixture.go("o." ++ point);
    if (!try opener.endsWithin(60_000)) return error.WaitsForever;
    opener_open = false;
    return cwal_child.outcome(&opener);
}

/// Windows renames no directory in which another handle has a file open, and
/// an open at "open-gate" has the stores' `-cwal-own` files in the standby's.
fn blocksPromotion(operation: Operation, point: []const u8) bool {
    return builtin.os.tag == .windows and operation == .promote and std.mem.eql(u8, point, "open-gate");
}

/// A promotion that `blocksPromotion` is `Busy` once its busy timeout has
/// passed, and an interrupted one: the open fails with that, and another
/// promotion ends it.
fn promotionBlocked(fixture: *Fixture, opener: *test_child.Child, opener_open: *bool, standby: *replication.Standby, comptime point: []const u8) !void {
    try testing.expectError(error.Busy, standby.promote());
    try testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(fixture.main, .{ .read_only = true }));
    try fixture.go("o." ++ point);
    if (!try opener.endsWithin(60_000)) return error.WaitsForever;
    opener_open.* = false;
    try testing.expectEqual(.failed, try cwal_child.outcome(opener));
    try run(.promote, fixture.main, fixture.moved);
    var db = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    db.deinit();
}

test "#791 an open uses nothing that it read before it had the gate" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Operation)) |operation| for ([_]bool{ true, false }) |read_only| {
        if (operation == .promote and !read_only) continue;
        inline for (.{ "open-gate", "read-file" }) |point| for ([_]bool{ false, true }) |held| {
            if (held and blocksPromotion(operation, point)) continue;
            errdefer std.debug.print("case {t} {s} read_only={} held={}\n", .{ operation, point, read_only, held });
            const outcome = after(operation, point, read_only, held, "");
            if (blocksPromotion(operation, point)) try testing.expectError(error.PromotionBlocked, outcome) else try testing.expectEqual(.finished, try outcome);
        };
    };
}

test "#791 mutation open-unchecked: an open that uses what it read before the gate fails" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Not `promote`: a reader that fails beside one starts again anyway. Not
    // `remint`, `unbind` and `drop`: an open works with what it read before
    // one of them, or reads it again itself.
    for ([_]Operation{ .relocate, .enable, .disable, .finish_enable, .finish_promotion, .bind, .rebind }) |operation| {
        errdefer std.debug.print("case {t}\n", .{operation});
        try testing.expectEqual(.failed, try after(operation, "open-gate", true, false, "open-unchecked"));
    }
}

/// `operation` needs the gate while it holds the set alone, and an open has
/// it for longer than the busy timeout.
fn gateTaken(operation: Operation, mutation: []const u8) !cwal_child.Outcome {
    var fixture: Fixture = undefined;
    try fixture.init(operation);
    defer fixture.deinit();
    var holder = try cwal_child.spawn(run, .{ operation, fixture.main, fixture.moved }, .{ .env = &.{
        .{ "CWAL_PAUSE", operation.alonePoint() }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "h" }, .{ "CWAL_MUTATE", mutation },
    } });
    var holder_open = true;
    defer if (holder_open) holder.kill();
    var name: [32]u8 = undefined;
    const paused = try std.fmt.bufPrint(&name, "h.{s}", .{operation.alonePoint()});
    try fixture.reached(&holder, paused);
    var opener = try cwal_child.spawn(openIt, .{ operation, fixture.main, true }, .{ .env = &.{
        .{ "CWAL_PAUSE", "open-gated" }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "o" },
    } });
    var opener_open = true;
    defer if (opener_open) opener.kill();
    try fixture.reached(&opener, "o.open-gated");
    try fixture.go(paused);
    try testing.io.sleep(.fromMilliseconds(500), .awake);
    try fixture.go("o.open-gated");
    if (!try holder.endsWithin(60_000)) return error.WaitsForever;
    holder_open = false;
    if (!try opener.endsWithin(60_000)) return error.WaitsForever;
    opener_open = false;
    const outcome = try cwal_child.outcome(&holder);
    if (outcome == .finished) try testing.expectEqual(.finished, try cwal_child.outcome(&opener));
    return outcome;
}

test "#791 an operation that holds the set alone does not give up because an open has the gate" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Operation{ .relocate, .drop, .enable, .disable, .remint }) |operation| {
        errdefer std.debug.print("case {t}\n", .{operation});
        try testing.expectEqual(.finished, try gateTaken(operation, ""));
    }
    try testing.expectEqual(.failed, try gateTaken(.enable, "alone-gate-times-out"));
}

/// Where `operation` pauses, one step after the other.
fn steps(operation: Operation) []const []const u8 {
    return switch (operation) {
        .relocate => &.{ "relocate-committed", "relocate-checkpointed" },
        .drop => &.{ "drop-interrupted", "drop-durable", "drop-committed", "drop-checkpointed" },
        .enable => &.{ "repl_enable_switch", "repl_enable_checkpoints", "repl_enable_protect_store", "repl_enable_protect_main", "repl_enable_state" },
        .disable => &.{ "repl_disable_role", "repl_disable_state", "repl_disable_checkpoints", "repl_disable_unprotect_store", "repl_disable_unprotect_main" },
        .remint => &.{ "repl_remint_invalidate", "repl_remint_mint", "repl_remint_restart", "repl_remint_start" },
        .promote => &.{ "promote-fence", "promote-prepares", "promote-state", "promote-released", "promote-retire", "promote-promoted" },
        else => unreachable,
    };
}

/// An open begins at every step of `operation`.
fn everyStep(operation: Operation, read_only: bool, mutation: []const u8) !void {
    var fixture: Fixture = undefined;
    try fixture.init(operation);
    defer fixture.deinit();
    const points = steps(operation);
    var buffer: [512]u8 = undefined;
    var list: std.Io.Writer = .fixed(&buffer);
    for (points, 0..) |point, i| try list.print("{s}{s}", .{ if (i == 0) "" else ",", point });
    var holder = try cwal_child.spawn(run, .{ operation, fixture.main, fixture.moved }, .{ .env = &.{
        .{ "CWAL_PAUSE", list.buffered() }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "h" }, .{ "CWAL_MUTATE", mutation },
    } });
    var holder_open = true;
    defer if (holder_open) holder.kill();
    var openers: [8]test_child.Child = undefined;
    var opened: usize = 0;
    var waited: usize = 0;
    defer for (openers[waited..opened]) |*opener| opener.kill();
    for (points) |point| {
        errdefer std.debug.print("step {s}\n", .{point});
        var name: [64]u8 = undefined;
        const label = try std.fmt.bufPrint(&name, "h.{s}", .{point});
        try fixture.reached(&holder, label);
        openers[opened] = try cwal_child.spawn(openIt, .{ operation, fixture.main, read_only }, .{});
        opened += 1;
        try testing.io.sleep(.fromMilliseconds(150), .awake);
        try fixture.go(label);
    }
    if (!try holder.endsWithin(60_000)) return error.WaitsForever;
    holder_open = false;
    try testing.expectEqual(.finished, try cwal_child.outcome(&holder));
    for (openers[0..opened], points) |*opener, point| {
        if (!try opener.endsWithin(60_000)) return error.WaitsForever;
        waited += 1;
        errdefer std.debug.print("the open at {s}\n", .{point});
        try testing.expectEqual(.finished, try cwal_child.outcome(opener));
    }
}

test "#791 an open at any step of an operation that holds the set alone reports nothing of it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Operation{ .relocate, .drop, .enable, .disable, .remint, .promote }) |operation| for ([_]bool{ true, false }) |read_only| {
        errdefer std.debug.print("case {t} read_only={}\n", .{ operation, read_only });
        try everyStep(operation, read_only, "");
    };
}

test "#804 mutation promotion-unlocked: a reader takes a running promotion for an interrupted one" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectError(error.TestExpectedEqual, everyStep(.promote, true, "promotion-unlocked"));
}

/// `renamed`: the main file is an ordinary set's already.
fn openStandby(main: []const u8, renamed: bool) !void {
    try testing.expectError(if (renamed) error.ReplicationNeedsBootstrap else error.Busy, replication.Standby.open(testing.allocator, main));
}

/// Another handle opens the standby at every step of its promotion: it must
/// not wait with files of the standby open, which the promotion renames.
fn standbyBeside(promoter: []const u8, mutation: []const u8) !void {
    var fixture: Fixture = undefined;
    try fixture.init(.promote);
    defer fixture.deinit();
    const points = comptime steps(.promote);
    var holder = try cwal_child.spawn(run, .{ .promote, fixture.main, fixture.moved }, .{ .env = &.{
        .{ "CWAL_PAUSE", comptime list: {
            var text: []const u8 = points[0];
            for (points[1..]) |point| text = text ++ "," ++ point;
            break :list text;
        } },
        .{ "CWAL_PAUSE_DIR", fixture.dir },
        .{ "CWAL_LABEL", "h" },
        .{ "CWAL_MUTATE", promoter },
    } });
    var holder_open = true;
    defer if (holder_open) holder.kill();
    var renamed = false;
    inline for (points) |point| {
        errdefer std.debug.print("step {s}\n", .{point});
        try fixture.reached(&holder, "h." ++ point);
        if (comptime std.mem.eql(u8, point, "promote-retire")) renamed = true;
        var other = try cwal_child.spawn(openStandby, .{ fixture.main, renamed }, .{ .env = &.{.{ "CWAL_MUTATE", mutation }} });
        var other_open = true;
        defer if (other_open) other.kill();
        if (!try other.endsWithin(if (mutation.len == 0) 60_000 else 3_000)) return error.WaitsForever;
        other_open = false;
        try testing.expectEqual(.finished, try cwal_child.outcome(&other));
        try fixture.go("h." ++ point);
    }
    if (!try holder.endsWithin(60_000)) return error.WaitsForever;
    holder_open = false;
    try testing.expectEqual(.finished, try cwal_child.outcome(&holder));
    var db = try Database.openWithOptions(fixture.main, .{ .read_only = true });
    db.deinit();
}

test "#804 another handle of a standby does not wait for its promotion" {
    if (!cwal_set.available) return error.SkipZigTest;
    try standbyBeside("", "");
    try testing.expectError(error.WaitsForever, standbyBeside("", "standby-waits-for-promotion"));
    // Without its lock to the end, the other handle opens the standby.
    try testing.expectError(error.TestExpectedEqual, standbyBeside("promotion-unlocked", ""));
}

/// Another handle has the standby's lock, which the promotion gave up, and
/// is at `point` when the promotion renames the standby's directory.
fn standbyRenamed(point: []const u8, mutation: []const u8) !void {
    var fixture: Fixture = undefined;
    try fixture.init(.promote);
    defer fixture.deinit();
    var holder = try cwal_child.spawn(run, .{ .promote, fixture.main, fixture.moved }, .{ .env = &.{
        .{ "CWAL_PAUSE", "promote-released,promote-retire" }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "h" },
    } });
    var holder_open = true;
    defer if (holder_open) holder.kill();
    try fixture.reached(&holder, "h.promote-released");
    var other = try cwal_child.spawn(openStandby, .{ fixture.main, false }, .{ .env = &.{
        .{ "CWAL_PAUSE", point }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "o" }, .{ "CWAL_MUTATE", mutation },
    } });
    var other_open = true;
    defer if (other_open) other.kill();
    var name: [64]u8 = undefined;
    const label = try std.fmt.bufPrint(&name, "o.{s}", .{point});
    try fixture.reached(&other, label);
    try fixture.go("h.promote-released");
    try fixture.reached(&holder, "h.promote-retire");
    try fixture.go(label);
    if (!try other.endsWithin(60_000)) return error.WaitsForever;
    other_open = false;
    const outcome = try cwal_child.outcome(&other);
    try fixture.go("h.promote-retire");
    if (!try holder.endsWithin(60_000)) return error.WaitsForever;
    holder_open = false;
    try testing.expectEqual(.finished, try cwal_child.outcome(&holder));
    try testing.expectEqual(.finished, outcome);
}

test "#804 another handle that a promotion's rename overtakes is Busy, and misses no store file" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Windows renames no directory in which the other handle has a file open.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_][]const u8{ "standby-locked", "standby-opening" }) |point| {
        errdefer std.debug.print("at {s}\n", .{point});
        try standbyRenamed(point, "");
        try testing.expectError(error.TestExpectedEqual, standbyRenamed(point, "standby-renamed-told"));
    }
}

test "#804 a promotion that was killed at any step: what an open says, and that its advice works" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (steps(.promote), 0..) |point, step| {
        errdefer std.debug.print("killed at {s}\n", .{point});
        var fixture: Fixture = undefined;
        try fixture.init(.promote);
        defer fixture.deinit();
        try fixture.killed(.promote, point);
        // The standby is renamed at "promote-retire".
        const advice: ?[]const u8 = if (step < 4) "was interrupted; open the standby and promote it again" else if (step == 4) "was interrupted; open the set read-write once" else null;
        if (advice) |text| for (0..2) |_| {
            try testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(fixture.main, .{ .read_only = true }));
            const detail = filesystem.takeDetail(error.CommitSetNeedsRepair) orelse return error.NoDetail;
            try testing.expect(std.mem.indexOf(u8, detail, text) != null);
        };
        if (step < 4) {
            try testing.expectError(error.ReplicationStandby, Database.openWithOptions(fixture.main, .{}));
            {
                cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "dead-promotion-busy" }});
                defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
                try testing.expectError(error.Busy, Database.openWithOptions(fixture.main, .{ .read_only = true }));
            }
            var handle = try replication.Standby.open(testing.allocator, fixture.main);
            _ = try handle.promote();
        } else if (step == 4) {
            var db = try Database.openWithOptions(fixture.main, .{});
            db.deinit();
        }
        for ([_]bool{ true, false }) |read_only| {
            var db = try Database.openWithOptions(fixture.main, .{ .read_only = read_only });
            db.deinit();
        }
    }
}

test "#791 mutation open-error-unconfirmed: an open reports what it read in the middle of a change" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectEqual(.failed, try after(.enable, "read-file", true, false, "open-error-unconfirmed"));
}

test "#791 a reader of a standby that is promoted before it has the gate" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Without the second look, to see that a promotion alone starts it again.
    const no_look = "open-error-unconfirmed";
    inline for (.{ .{ "standby-found", no_look }, .{ "open-gate", no_look ++ ",open-unchecked" } }) |case| {
        errdefer std.debug.print("case {s}\n", .{case[0]});
        // The test before this one has this case.
        if (!blocksPromotion(.promote, case[0])) {
            try testing.expectEqual(.finished, try after(.promote, case[0], true, false, ""));
            try testing.expectEqual(.finished, try after(.promote, case[0], true, false, no_look));
            try testing.expectEqual(.failed, try after(.promote, case[0], true, false, case[1] ++ ",standby-error-unconfirmed"));
        }
    }
}

const fault = @import("cwal/cwal.zig").fault;

/// Open or relocate the set while its reading, `tag`, fails: at each time, or
/// only `once`. How many times it was read.
fn readingFails(operation: Operation, read_only: bool, tag: []const u8, once: bool, want: ?anyerror) !u64 {
    var fixture: Fixture = undefined;
    try fixture.init(operation);
    defer fixture.deinit();
    fault.fail_seen = 0;
    fault.fail_at = 1;
    fault.fail_sticky = !once;
    fault.fail_tag = tag;
    defer {
        fault.fail_tag = null;
        fault.fail_at = 0;
        fault.fail_sticky = false;
    }
    const result = if (operation == .relocate) run(operation, fixture.main, fixture.moved) else openIt(operation, fixture.main, read_only);
    if (want) |err| try testing.expectError(err, result) else try result;
    return fault.fail_seen;
}

test "#791 an open starts again only after an error that a change of the set explains" {
    if (!cwal_set.available) return error.SkipZigTest;
    inline for (.{ "open-read-", "open-check-" }) |reading| for ([_]struct { Operation, bool }{ .{ .enable, true }, .{ .enable, false }, .{ .relocate, false } }) |case| {
        errdefer std.debug.print("case " ++ reading ++ " {t} read_only={}\n", .{ case[0], case[1] });
        inline for (.{ .{ "descriptors", error.CantOpen }, .{ "memory", error.NoMemory }, .{ "io", error.SqliteError } }) |failure| {
            errdefer std.debug.print("failure " ++ failure[0] ++ "\n", .{});
            for ([_]bool{ true, false }) |once| try testing.expectEqual(1, try readingFails(case[0], case[1], reading ++ failure[0], once, failure[1]));
        }
        // An error of the set is read once more: it was half of a change, or
        // it is the answer.
        try testing.expectEqual(2, try readingFails(case[0], case[1], reading ++ "repair", false, error.CommitSetNeedsRepair));
        _ = try readingFails(case[0], case[1], reading ++ "repair", true, null);
    };
}

/// Open the set with at most `limit` file descriptors, if the operating
/// system allows this process that few.
fn openWithin(operation: Operation, main: []const u8, moved: []const u8, read_only: bool, limit: u32) !void {
    var limits = try std.posix.getrlimit(.NOFILE);
    limits.cur = limit;
    try std.posix.setrlimit(.NOFILE, limits);
    if (operation == .relocate) return run(operation, main, moved);
    const main_z = try testing.allocator.dupeSentinel(u8, main, 0);
    defer testing.allocator.free(main_z);
    var db = try Database.openWithOptions(main_z, .{ .read_only = read_only, .busy_timeout_ms = 100 });
    db.deinit();
}

/// Open the set with every number of file descriptors up to `most`: how many
/// of these opens fail. `error.WaitsForever` if one does not end.
fn fewDescriptors(operation: Operation, read_only: bool, most: u32, mutation: []const u8) !u32 {
    var refused: u32 = 0;
    var limit: u32 = 3;
    while (limit <= most) : (limit += 1) {
        errdefer std.debug.print("limit {d}\n", .{limit});
        var fixture: Fixture = undefined;
        try fixture.init(operation);
        defer fixture.deinit();
        var child = try cwal_child.spawn(openWithin, .{ operation, fixture.main, fixture.moved, read_only, limit }, .{ .env = &.{.{ "CWAL_MUTATE", mutation }} });
        var child_open = true;
        defer if (child_open) child.kill();
        if (!try child.endsWithin(if (mutation.len == 0) 60_000 else 3_000)) return error.WaitsForever;
        child_open = false;
        if (try cwal_child.outcome(&child) != .finished) {
            refused += 1;
            // The store is still at its new path, and main may list the old one.
            if (operation == .relocate) try run(operation, fixture.main, fixture.moved);
        }
        var db = try Database.openWithOptions(fixture.main, .{});
        defer db.deinit();
        try testing.expect(try db.hasObject(zova.objectId("payload")));
    }
    return refused;
}

test "#791 an open that runs out of file descriptors ends with an error" {
    if (!cwal_set.available or builtin.os.tag == .windows) return error.SkipZigTest;
    const most = 32;
    for ([_]struct { Operation, bool }{ .{ .unbind, true }, .{ .unbind, false }, .{ .disable, true }, .{ .relocate, false } }) |case| {
        errdefer std.debug.print("case {t} read_only={}\n", .{ case[0], case[1] });
        // Some have too few, and some enough.
        const refused = try fewDescriptors(case[0], case[1], most, "");
        try testing.expect(refused > 0 and refused < most - 3);
    }
}

test "#791 mutation open-error-restarts: an open that runs out of file descriptors never ends" {
    if (!cwal_set.available or builtin.os.tag == .windows) return error.SkipZigTest;
    try testing.expectError(error.WaitsForever, fewDescriptors(.unbind, true, 32, "open-error-restarts"));
}

// A bind of another database that claims a store at the same time (#795).

/// `main` binds the store at `path`, as another database than the one under
/// test.
fn bindInto(main: []const u8, kind: zova.StoreKind, path: []const u8) !void {
    const main_z = try testing.allocator.dupeSentinel(u8, main, 0);
    defer testing.allocator.free(main_z);
    const path_z = try testing.allocator.dupeSentinel(u8, path, 0);
    defer testing.allocator.free(path_z);
    var db = try Database.openWithOptions(main_z, .{ .busy_timeout_ms = 10_000 });
    defer db.deinit();
    try db.bindNamedStore(kind, "extra", path_z);
}

/// What meets the claim. Not the open that finishes a killed unbind on a set
/// with replication: a bind refuses that store before it claims it.
const User = enum {
    open,
    read,
    relocate,
    /// A handle that follows a bind of another handle of this process.
    attach,
    /// A bind of the store that the other one claims.
    bind,
};

const Claim = struct {
    set: Set,
    dir_buffer: [128]u8 = undefined,
    dir: []const u8 = undefined,
    other: [:0]const u8 = undefined,
    path: [:0]const u8 = undefined,
    kind: zova.StoreKind = .object,
    follower: ?Database = null,
    binder: ?test_child.Child = null,

    fn init(self: *Claim, user: User) !void {
        self.* = .{ .set = try Set.init() };
        errdefer self.set.deinit();
        self.dir = try std.fmt.bufPrint(&self.dir_buffer, ".zig-cache/tmp/{s}", .{self.set.tmp.sub_path[0..]});
        self.other = try self.set.path("other-main.zova");
        self.path = self.set.objects;
        {
            var db = try Database.create(self.other);
            db.deinit();
        }
        switch (user) {
            .open, .read, .relocate => {},
            .attach, .bind => {
                self.path = try self.set.path("graphs.zova");
                self.kind = .graph;
                try zova.createGraphStore(self.path);
            },
        }
    }

    fn deinit(self: *Claim) void {
        if (self.binder) |*child| child.kill();
        if (self.follower) |*db| db.deinit();
        self.set.deinit();
    }

    /// The other database claims the store and stops there.
    fn claim(self: *Claim, mutation: []const u8, point: []const u8) !void {
        self.binder = try cwal_child.spawn(bindInto, .{ self.other, self.kind, self.path }, .{ .env = &.{
            .{ "CWAL_MUTATE", mutation }, .{ "CWAL_PAUSE", point }, .{ "CWAL_PAUSE_DIR", self.dir }, .{ "CWAL_LABEL", "b" },
        } });
        var buffer: [64]u8 = undefined;
        try self.reached(&self.binder.?, try std.fmt.bufPrint(&buffer, "b.{s}", .{point}));
    }

    fn reached(self: *Claim, child: *test_child.Child, point: []const u8) !void {
        var fixture: Fixture = .{ .dir = self.dir };
        return fixture.reached(child, point);
    }

    fn go(self: *Claim, point: []const u8) !void {
        var fixture: Fixture = .{ .dir = self.dir };
        return fixture.go(point);
    }

    fn use(self: *Claim, user: User, timeout_ms: u32) !void {
        switch (user) {
            .open, .read => {
                var db = try Database.openWithOptions(self.set.main, .{ .read_only = user == .read, .busy_timeout_ms = timeout_ms });
                defer db.deinit();
                try testing.expect(try db.hasObject(zova.objectId("payload")));
            },
            .relocate => _ = try Database.relocateStores(self.set.main, &.{.{ .kind = .object, .path = self.path }}, .{ .busy_timeout_ms = timeout_ms }),
            .attach => {
                const db = &self.follower.?;
                try db.setBusyTimeout(timeout_ms);
                try testing.expect(!try db.hasGraphNode("g", "n"));
            },
            .bind => {
                var db = try Database.openWithOptions(self.set.main, .{ .busy_timeout_ms = timeout_ms });
                defer db.deinit();
                try db.bindGraphStore(self.path);
            },
        }
    }
};

const End = enum { refused, killed };

fn endLater(claim: *Claim, end: End, point: []const u8) void {
    testing.io.sleep(.fromMilliseconds(300), .awake) catch {};
    switch (end) {
        .refused => claim.go(point) catch {},
        .killed => {
            claim.binder.?.kill();
            claim.binder = null;
        },
    }
}

/// `user` meets the claim: at first without waiting long enough, then until
/// the bind is refused, or dies.
fn meetClaim(user: User, end: End) !void {
    var claim: Claim = undefined;
    try claim.init(user);
    defer claim.deinit();
    if (user == .attach) {
        claim.follower = try Database.open(claim.set.main);
        var db = try Database.open(claim.set.main);
        defer db.deinit();
        try db.bindGraphStore(claim.path);
        _ = try db.checkpoint(.full);
    }
    // Refused, but it claims the store first, as every bind did before #795.
    // A store that no database lists is claimed anyway.
    const point = if (user == .bind) "bind-claimed" else "bind-claimed-listed";
    try claim.claim(if (user == .bind) "" else "bind-claims-listed", point);
    // 0 in the options of an open means the default, and none on a handle.
    for ([_]u32{ if (user == .attach) 0 else 1, 100 }) |timeout_ms| {
        const start = std.Io.Clock.awake.now(testing.io);
        try testing.expectError(error.Busy, claim.use(user, timeout_ms));
        const took = start.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds();
        errdefer std.debug.print("waited {d} ms of {d}\n", .{ took, timeout_ms });
        try testing.expect(took >= timeout_ms and took < 5_000);
    }
    var buffer: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&buffer, "b.{s}", .{point});
    const start = std.Io.Clock.awake.now(testing.io);
    const ender = try std.Thread.spawn(.{}, endLater, .{ &claim, end, name });
    const met = claim.use(user, 60_000);
    ender.join();
    // The other bind was not refused: the store is that database's now.
    if (user == .bind and end == .refused) {
        try testing.expectError(error.MemberOwned, met);
    } else try met;
    try testing.expect(start.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() >= 200);
    if (claim.binder) |*child| {
        const want: cwal_child.Outcome = if (user == .bind) .finished else .failed;
        try testing.expectEqual(want, try cwal_child.outcome(child));
        claim.binder = null;
    }
}

test "#795 whoever needs a store that another database's bind claims waits for the bind to be refused or to die" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(User)) |user| for (std.enums.values(End)) |end| {
        errdefer std.debug.print("case {t}, bind {t}\n", .{ user, end });
        try meetClaim(user, end);
    };
}

/// An open of a database whose store another one bound since, while a third
/// one claims it, is refused with `MemberOwned`.
fn openTaken(mutation: [:0]const u8) !void {
    var claim: Claim = undefined;
    try claim.init(.open);
    defer claim.deinit();
    const owner = try claim.set.path("owner.zova");
    {
        var db = try Database.create(owner);
        db.deinit();
    }
    var child = try cwal_child.spawn(bindInto, .{ owner, .object, claim.path }, .{ .env = &.{.{ "CWAL_MUTATE", "bind-over-listed" }} });
    try testing.expectEqual(.finished, try cwal_child.outcome(&child));
    try claim.claim("bind-claims-listed", "bind-claimed-listed");
    cwal_child.setHooks(&.{.{ "CWAL_MUTATE", mutation }});
    defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
    for ([_]u32{ 1, 100 }) |timeout_ms| for ([_]bool{ true, false }) |read_only| {
        _ = zova.takeErrorDetail(error.MemberOwned);
        if (Database.openWithOptions(claim.set.main, .{ .read_only = read_only, .busy_timeout_ms = timeout_ms })) |opened| {
            var db = opened;
            db.deinit();
            return error.NotRefused;
        } else |err| if (err != error.MemberOwned) return err;
        const detail = zova.takeErrorDetail(error.MemberOwned) orelse return error.NoDetail;
        try testing.expect(std.mem.indexOf(u8, detail, "objects.zova") != null);
        try testing.expect(std.mem.indexOf(u8, detail, "bound to another database") != null);
    };
}

test "#795 a store that another database bound is refused as before while a third one claims it" {
    if (!cwal_set.available) return error.SkipZigTest;
    try openTaken("");
    try testing.expectError(error.Busy, openTaken("claimed-store-busy"));
}

test "#795 mutation bind-owns-at-once: a healthy database is refused while another one claims its store" {
    if (!cwal_set.available) return error.SkipZigTest;
    var claim: Claim = undefined;
    try claim.init(.open);
    defer claim.deinit();
    try claim.claim("bind-claims-listed", "bind-claimed-listed");
    cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "bind-owns-at-once" }});
    defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
    try testing.expectError(error.MemberOwned, claim.use(.open, 100));
    try testing.expectError(error.MemberOwned, claim.use(.relocate, 100));
}

/// An open that recovers its database needs the store with that database's
/// gate held, and the bind waits for that gate.
fn openBesideVisit(mutation: []const u8) !cwal_child.Outcome {
    var claim: Claim = undefined;
    try claim.init(.bind);
    defer claim.deinit();
    // Only main's WAL lists the store.
    var dead = try cwal_child.spawn(run, .{ .bind, claim.set.main, claim.path }, .{ .env = &.{.{ "CWAL_KILL", "bind-committed" }} });
    try testing.expectEqual(.killed, try cwal_child.outcome(&dead));
    try claim.claim(mutation, "bind-visits");
    var opener = try cwal_child.spawn(openWaiting, .{claim.set.main}, .{ .env = &.{
        .{ "CWAL_PAUSE", "claim-waits" }, .{ "CWAL_PAUSE_DIR", claim.dir }, .{ "CWAL_LABEL", "o" },
    } });
    var opener_open = true;
    defer if (opener_open) opener.kill();
    if (mutation.len != 0) {
        try claim.reached(&opener, "o.claim-waits");
        try claim.go("o.claim-waits");
    }
    try claim.go("b.bind-visits");
    if (!try opener.endsWithin(60_000)) return error.WaitsForever;
    opener_open = false;
    const outcome = try cwal_child.outcome(&opener);
    try testing.expectEqual(.failed, try cwal_child.outcome(&claim.binder.?));
    claim.binder = null;
    return outcome;
}

fn openWaiting(main: []const u8) !void {
    const main_z = try testing.allocator.dupeSentinel(u8, main, 0);
    defer testing.allocator.free(main_z);
    var db = try Database.openWithOptions(main_z, .{ .busy_timeout_ms = 2_000 });
    defer db.deinit();
    try testing.expect(!try db.hasGraphNode("g", "n"));
}

test "#795 an open and a bind that need each other's locks do not wait for each other" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectEqual(.finished, try openBesideVisit(""));
    // A bind that keeps its claim while it waits for the gate.
    try testing.expectEqual(.failed, try openBesideVisit("bind-claims-listed"));
}

/// Binds of the store at `path`, each refused, until the test ends this
/// process.
fn bindAgain(main: []const u8, kind: zova.StoreKind, path: []const u8) !void {
    while (true) {
        if (bindInto(main, kind, path)) |_| return error.NotRefused else |err| if (err != error.MemberOwned) return err;
    }
}

test "#795 no open of a database fails while another one tries to bind its store again and again" {
    if (!cwal_set.available) return error.SkipZigTest;
    var claim: Claim = undefined;
    try claim.init(.open);
    defer claim.deinit();
    claim.binder = try cwal_child.spawn(bindAgain, .{ claim.other, claim.kind, claim.path }, .{});
    // No busy timeout: a refused bind keeps nobody out, not even for a moment.
    for (0..100) |i| {
        errdefer std.debug.print("round {d}\n", .{i});
        try claim.use(.open, 0);
        try claim.use(.read, 0);
        try claim.use(.relocate, 0);
    }
    try testing.expect(claim.binder.?.running());
}

test "#795 a bind by a symbolic link of a store that another database lists is refused at once" {
    if (!cwal_set.available or builtin.os.tag == .windows) return error.SkipZigTest;
    var claim: Claim = undefined;
    try claim.init(.open);
    defer claim.deinit();
    const link = try claim.set.path("link.zova");
    try claim.set.tmp.dir.symLink(testing.io, "objects.zova", "link.zova", .{});
    var db = try Database.openWithOptions(claim.other, .{ .busy_timeout_ms = 60_000 });
    defer db.deinit();
    const start = std.Io.Clock.awake.now(testing.io);
    try testing.expectError(error.MemberOwned, db.bindObjectStore(link));
    const detail = zova.takeErrorDetail(error.MemberOwned) orelse return error.NoDetail;
    try testing.expect(std.mem.indexOf(u8, detail, "which still lists it") != null);
    try testing.expect(start.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 30_000);
}

// ---------------------------------------------------------------------------
// Another process that never ends what an open waits for (#918)
// ---------------------------------------------------------------------------

/// What keeps an open waiting: a lock file of the set or of its store, held as
/// a process holds it that was stopped at that place.
const Held = struct {
    fd: c_int,

    fn take(file: []const u8, comptime name: []const u8) !Held {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const os = @import("cwal/cwal.zig").os;
        const fd = try os.open(try std.fmt.bufPrintSentinel(&buffer, "{s}-cwal-" ++ name, .{file}, 0), .{ .access = .read_write, .create = true });
        errdefer os.close(fd);
        try os.lockFile(fd, .exclusive, .no_wait);
        return .{ .fd = fd };
    }

    fn release(self: Held) void {
        @import("cwal/cwal.zig").os.close(self.fd);
    }
};

/// The shortest wait of an open in this process.
fn setLeast(ms: ?u64) void {
    @import("cwal/cwal.zig").test_delay.least_wait_ms = ms;
}

fn nowMs() i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(testing.io).nanoseconds, std.time.ns_per_ms));
}

/// The call gave up with `Busy` after `least` ms, and not much later.
fn expectGaveUp(result: anyerror!void, began: i64, least: i64) !void {
    const took = nowMs() - began;
    try testing.expectError(error.Busy, result);
    errdefer std.debug.print("after {d} ms\n", .{took});
    try testing.expect(took >= least and took < least + 5_000);
}

fn openRead(main: [:0]const u8, read_only: bool, busy_timeout_ms: u32) anyerror!void {
    var db = try Database.openWithOptions(main, .{ .read_only = read_only, .busy_timeout_ms = busy_timeout_ms });
    db.deinit();
}

test "#918 an open gives up with Busy if another process keeps the set to itself" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer setLeast(null);
    for ([_]bool{ false, true }) |read_only| {
        errdefer std.debug.print("^ read_only={}\n", .{read_only});
        var fixture: Fixture = undefined;
        try fixture.init(.relocate);
        defer fixture.deinit();
        var holder = try cwal_child.spawn(run, .{ Operation.relocate, fixture.main, fixture.moved }, .{ .env = &.{ .{ "CWAL_PAUSE", "alone" }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "o" } } });
        var holder_open = true;
        defer if (holder_open) holder.kill();
        try fixture.reached(&holder, "o.alone");
        setLeast(300);
        const began = nowMs();
        try expectGaveUp(openRead(fixture.main, read_only, 1), began, 300);
        const detail = zova.takeErrorDetail(error.Busy) orelse return error.NoDetail;
        try testing.expect(std.mem.indexOf(u8, detail, "another process kept the database") != null);
        // A longer busy timeout counts.
        const again = nowMs();
        try expectGaveUp(openRead(fixture.main, read_only, 900), again, 900);
        setLeast(null);
        try fixture.go("o.alone");
        try testing.expectEqual(.finished, try cwal_child.outcome(&holder));
        holder_open = false;
        try openRead(fixture.main, read_only, 1);
    }
}

/// Each lock that an open can wait for is held by a process that was stopped.
fn gateHeld(operation: Operation, comptime name: []const u8, read_only: bool) !void {
    errdefer std.debug.print("^ {t} {s} read_only={}\n", .{ operation, name, read_only });
    var fixture: Fixture = undefined;
    try fixture.init(operation);
    defer fixture.deinit();
    var store: [std.fs.max_path_bytes]u8 = undefined;
    const of_store = comptime std.mem.eql(u8, name, "mgate");
    const held = try Held.take(if (of_store) try std.fmt.bufPrint(&store, "{s}/objects.zova", .{fixture.dir}) else fixture.main, name);
    {
        defer held.release();
        setLeast(300);
        defer setLeast(null);
        const began = nowMs();
        try expectGaveUp(openRead(fixture.main, read_only, 1), began, 300);
    }
    // An interrupted promotion is finished by its own command only.
    if (operation == .finish_promotion) return testing.expectError(error.CommitSetNeedsRepair, openRead(fixture.main, read_only, 1));
    try openRead(fixture.main, read_only, 1);
}

test "#918 an open waits for none of its locks without end" {
    if (!cwal_set.available) return error.SkipZigTest;
    inline for (.{ "gate", "mgate" }) |name| for ([_]bool{ false, true }) |read_only| {
        try gateHeld(.unbind, name, read_only);
    };
    // The readers of a standby, and of one whose promotion was interrupted.
    try gateHeld(.promote, "gate", true);
    try gateHeld(.finish_promotion, "gate", true);
}

test "#918 a call on an open handle waits for no lock without end" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer setLeast(null);
    var fixture: Fixture = undefined;
    try fixture.init(.bind);
    defer fixture.deinit();
    var db = try Database.openWithOptions(fixture.main, .{ .busy_timeout_ms = 100 });
    defer db.deinit();
    {
        const held = try Held.take(fixture.main, "gate");
        defer held.release();
        setLeast(300);
        const began = nowMs();
        try expectGaveUp(db.enableReplication(.{}), began, 300);
    }
    {
        const held = try Held.take(fixture.moved, "mgate");
        defer held.release();
        const began = nowMs();
        try expectGaveUp(db.bindGraphStore(fixture.moved), began, 300);
    }
    setLeast(null);
    try db.bindGraphStore(fixture.moved);
    _ = try db.hasGraphNode("g", "n");
    try db.enableReplication(.{});
}

/// An open whose own work takes longer than it may wait, and which then waits
/// for a moment.
fn waitsAfterWork() !void {
    const cwal = @import("cwal/cwal.zig");
    const Hook = struct {
        var held: ?Held = null;
        var thread: ?std.Thread = null;

        fn point(name: []const u8) void {
            if (thread != null or !std.mem.eql(u8, name, "open-gate")) return;
            testing.io.sleep(.fromMilliseconds(700), .awake) catch {};
            thread = std.Thread.spawn(.{}, letGo, .{}) catch null;
        }

        fn letGo() void {
            testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
            held.?.release();
            held = null;
        }
    };
    var fixture: Fixture = undefined;
    try fixture.init(.unbind);
    defer fixture.deinit();
    Hook.held = try .take(fixture.main, "gate");
    Hook.thread = null;
    setLeast(500);
    defer setLeast(null);
    cwal.test_delay.point_hook = Hook.point;
    defer cwal.test_delay.point_hook = null;
    defer if (Hook.thread) |thread| thread.join();
    try openRead(fixture.main, false, 1);
}

test "#918 only the time that an open waits counts" {
    if (!cwal_set.available) return error.SkipZigTest;
    try waitsAfterWork();
    fault.mutate = "own-work-counted";
    defer fault.mutate = "";
    try testing.expectError(error.Busy, waitsAfterWork());
}

test "#918 an open with a short busy timeout waits for another one's recovery" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]u32{ 0, 1 }) |busy_timeout_ms| {
        var fixture: Fixture = undefined;
        try fixture.init(.unbind);
        defer fixture.deinit();
        var opener = try cwal_child.spawn(openIt, .{ Operation.bind, fixture.main, true }, .{ .env = &.{ .{ "CWAL_PAUSE", "open-gated" }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "o" } } });
        defer opener.kill();
        try fixture.reached(&opener, "o.open-gated");
        const Later = struct {
            fn go(f: *Fixture) void {
                testing.io.sleep(.fromMilliseconds(2_000), .awake) catch {};
                f.go("o.open-gated") catch {};
            }
        };
        const began = nowMs();
        const thread = try std.Thread.spawn(.{}, Later.go, .{&fixture});
        defer thread.join();
        try openRead(fixture.main, false, busy_timeout_ms);
        try testing.expect(nowMs() - began >= 1_500);
    }
}
