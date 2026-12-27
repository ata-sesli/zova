//! An open beside an operation that holds the set alone (#791). Part of
//! test-cwal-membership.
const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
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
};

fn run(operation: Operation, main: []const u8, moved: []const u8) !void {
    const main_z = try testing.allocator.dupeSentinel(u8, main, 0);
    defer testing.allocator.free(main_z);
    const moved_z = try testing.allocator.dupeSentinel(u8, moved, 0);
    defer testing.allocator.free(moved_z);
    switch (operation) {
        .relocate => _ = try Database.relocateStores(main_z, &.{.{ .kind = .object, .path = moved_z }}, .{}),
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

    fn reached(self: *Fixture, point: []const u8) !void {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "{s}/{s}.reached", .{ self.dir, point });
        for (0..60_000) |_| {
            if (std.Io.Dir.cwd().access(testing.io, path, .{})) |_| return else |err| if (err != error.FileNotFound) return err;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.Timeout;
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
        if (operation == .promote and err == error.Busy) return;
        return err;
    };
    defer db.deinit();
    if (operation == .promote or operation == .finish_promotion) return;
    if (operation == .bind) _ = try db.hasGraphNode("g", "n");
    try testing.expectEqual(operation != .unbind and operation != .rebind, try db.hasObject(zova.objectId("payload")));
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

/// Wait at most `ms` for the child to end.
fn endsWithin(child: anytype, ms: usize) !bool {
    for (0..ms) |_| {
        if (!child.running()) return true;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return false;
}

/// False if the open and the operation wait for each other.
fn beside(operation: Operation, read_only: bool, one_process: bool, mutation: []const u8) !bool {
    var fixture: Fixture = undefined;
    try fixture.init(operation);
    defer fixture.deinit();
    const env: []const [2][]const u8 = &.{
        .{ "CWAL_PAUSE", "alone" }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "o" }, .{ "CWAL_MUTATE", mutation },
    };
    var holder = if (one_process)
        try cwal_child.spawn(bothInOne, .{ operation, fixture.main, fixture.moved, read_only }, .{ .env = env })
    else
        try cwal_child.spawn(run, .{ operation, fixture.main, fixture.moved }, .{ .env = env });
    var holder_open = true;
    defer if (holder_open) holder.kill();
    try fixture.reached("o.alone");
    var opener: ?test_child.Child = if (one_process) null else try cwal_child.spawn(openIt, .{ operation, fixture.main, read_only }, .{ .env = &.{.{ "CWAL_MUTATE", mutation }} });
    var opener_open = !one_process;
    defer if (opener_open) opener.?.kill();
    try testing.io.sleep(.fromMilliseconds(if (one_process) 800 else 300), .awake);
    try testing.expect(holder.running());
    if (opener) |*child| try testing.expect(child.running());
    try fixture.go("o.alone");
    const limit: usize = if (mutation.len == 0) 60_000 else 3_000;
    if (!try endsWithin(&holder, limit)) return false;
    holder_open = false;
    try testing.expectEqual(.finished, try cwal_child.outcome(&holder));
    if (opener) |*child| {
        if (!try endsWithin(child, limit)) return false;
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
        // Only its applier writes a standby.
        if (operation == .promote and !read_only) continue;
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
    try fixture.reached("o." ++ point);
    if (applier) |*handle| {
        // It closes the handle.
        _ = try handle.promote();
        applier = null;
    } else try run(operation, fixture.main, fixture.moved);
    var handle: ?Database = if (held) try Database.openWithOptions(fixture.main, .{ .read_only = operation == .promote }) else null;
    defer if (handle) |*db| db.deinit();
    try fixture.go("o." ++ point);
    if (!try endsWithin(&opener, 60_000)) return error.WaitsForever;
    opener_open = false;
    return cwal_child.outcome(&opener);
}

test "#791 an open uses nothing that it read before it had the gate" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Operation)) |operation| for ([_]bool{ true, false }) |read_only| {
        if (operation == .promote and !read_only) continue;
        inline for (.{ "open-gate", "read-file" }) |point| for ([_]bool{ false, true }) |held| {
            errdefer std.debug.print("case {t} {s} read_only={} held={}\n", .{ operation, point, read_only, held });
            try testing.expectEqual(.finished, try after(operation, point, read_only, held, ""));
        };
    };
}

test "#791 mutation open-unchecked: an open that uses what it read before the gate fails" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Not `promote`: a reader that fails beside one starts again anyway.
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
        .{ "CWAL_PAUSE", "alone" }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "h" }, .{ "CWAL_MUTATE", mutation },
    } });
    var holder_open = true;
    defer if (holder_open) holder.kill();
    try fixture.reached("h.alone");
    var opener = try cwal_child.spawn(openIt, .{ operation, fixture.main, true }, .{ .env = &.{
        .{ "CWAL_PAUSE", "open-gated" }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "o" },
    } });
    var opener_open = true;
    defer if (opener_open) opener.kill();
    try fixture.reached("o.open-gated");
    try fixture.go("h.alone");
    try testing.io.sleep(.fromMilliseconds(500), .awake);
    try fixture.go("o.open-gated");
    if (!try endsWithin(&holder, 60_000)) return error.WaitsForever;
    holder_open = false;
    if (!try endsWithin(&opener, 60_000)) return error.WaitsForever;
    opener_open = false;
    const outcome = try cwal_child.outcome(&holder);
    if (outcome == .finished) try testing.expectEqual(.finished, try cwal_child.outcome(&opener));
    return outcome;
}

test "#791 an operation that holds the set alone does not give up because an open has the gate" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Operation{ .relocate, .enable, .disable, .remint }) |operation| {
        errdefer std.debug.print("case {t}\n", .{operation});
        try testing.expectEqual(.finished, try gateTaken(operation, ""));
    }
    try testing.expectEqual(.failed, try gateTaken(.enable, "alone-gate-times-out"));
}

/// Where `operation` pauses, one step after the other.
fn steps(operation: Operation) []const []const u8 {
    return switch (operation) {
        .relocate => &.{ "relocate-committed", "relocate-checkpointed" },
        .enable => &.{ "repl_enable_switch", "repl_enable_checkpoints", "repl_enable_protect_store", "repl_enable_protect_main", "repl_enable_state" },
        .disable => &.{ "repl_disable_role", "repl_disable_state", "repl_disable_checkpoints", "repl_disable_unprotect_store", "repl_disable_unprotect_main" },
        .remint => &.{ "repl_remint_invalidate", "repl_remint_mint", "repl_remint_restart", "repl_remint_start" },
        // At "promote-retire" the set lacks its last mark, and a reader takes
        // the promotion for an interrupted one: no lock tells them apart.
        .promote => &.{ "promote-fence", "promote-prepares", "promote-state", "promote-released", "promote-promoted" },
        else => unreachable,
    };
}

/// An open begins at every step of `operation`.
fn everyStep(operation: Operation, read_only: bool) !void {
    var fixture: Fixture = undefined;
    try fixture.init(operation);
    defer fixture.deinit();
    const points = steps(operation);
    var buffer: [512]u8 = undefined;
    var list: std.Io.Writer = .fixed(&buffer);
    for (points, 0..) |point, i| try list.print("{s}{s}", .{ if (i == 0) "" else ",", point });
    var holder = try cwal_child.spawn(run, .{ operation, fixture.main, fixture.moved }, .{ .env = &.{
        .{ "CWAL_PAUSE", list.buffered() }, .{ "CWAL_PAUSE_DIR", fixture.dir }, .{ "CWAL_LABEL", "h" },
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
        try fixture.reached(label);
        openers[opened] = try cwal_child.spawn(openIt, .{ operation, fixture.main, read_only }, .{});
        opened += 1;
        try testing.io.sleep(.fromMilliseconds(150), .awake);
        try fixture.go(label);
    }
    if (!try endsWithin(&holder, 60_000)) return error.WaitsForever;
    holder_open = false;
    try testing.expectEqual(.finished, try cwal_child.outcome(&holder));
    for (openers[0..opened], points) |*opener, point| {
        if (!try endsWithin(opener, 60_000)) return error.WaitsForever;
        waited += 1;
        errdefer std.debug.print("the open at {s}\n", .{point});
        try testing.expectEqual(.finished, try cwal_child.outcome(opener));
    }
}

test "#791 an open at any step of an operation that holds the set alone reports nothing of it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Operation{ .relocate, .enable, .disable, .remint, .promote }) |operation| for ([_]bool{ true, false }) |read_only| {
        if (operation == .promote and !read_only) continue;
        errdefer std.debug.print("case {t} read_only={}\n", .{ operation, read_only });
        try everyStep(operation, read_only);
    };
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
        try testing.expectEqual(.finished, try after(.promote, case[0], true, false, ""));
        try testing.expectEqual(.finished, try after(.promote, case[0], true, false, no_look));
        try testing.expectEqual(.failed, try after(.promote, case[0], true, false, case[1] ++ ",standby-error-unconfirmed"));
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
        if (!try endsWithin(&child, if (mutation.len == 0) 60_000 else 3_000)) return error.WaitsForever;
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
