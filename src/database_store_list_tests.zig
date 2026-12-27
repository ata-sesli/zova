//! Calls of one handle after another handle bound, split off or unbound a
//! store: copies, checkpoints, change detection (#668) and the streaming
//! object writer (#663). CWAL sets only (#660).

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const sqlite = @import("sqlite.zig");
const test_support = @import("zova_test_support.zig");

const Database = zova.Database;

const saved = "an object that was saved before the change";

/// What the other handle does to the set's object store.
const Change = enum {
    bind,
    split,
    unbind,

    fn apply(self: Change, db: *Database, store: [:0]const u8) !void {
        switch (self) {
            .bind => try db.bindObjectStore(store),
            .split => _ = try db.splitObjectStore(store),
            .unbind => try db.unbindObjectStore(),
        }
    }
};

/// A CWAL set in `src/` whose object store `change` binds, splits off or
/// unbinds. `saved` is in the store to bind, in main, or in the bound store.
const Set = struct {
    tmp: std.testing.TmpDir,
    buffers: [3][std.fs.max_path_bytes]u8 = undefined,
    main: [:0]const u8 = undefined,
    store: [:0]const u8 = undefined,

    fn init(self: *Set, change: Change) !void {
        self.* = .{ .tmp = std.testing.tmpDir(.{}) };
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDir(std.testing.io, "src", .default_dir);
        self.main = try test_support.testingDbPath(&self.buffers[0], self.tmp.sub_path[0..], "src/main.zova");
        self.store = try test_support.testingDbPath(&self.buffers[1], self.tmp.sub_path[0..], "src/objects.zova");
        if (change != .split) try zova.createObjectStore(self.store);
        var db = try Database.create(self.main);
        defer db.deinit();
        try db.exec("create table t(x integer primary key)");
        if (change != .split) try db.bindObjectStore(self.store);
        _ = try db.putObject(saved);
        if (change == .bind) try db.unbindObjectStore();
    }

    fn deinit(self: *Set) void {
        self.tmp.cleanup();
    }

    fn copyPath(self: *Set) ![:0]const u8 {
        return test_support.testingDbPath(&self.buffers[2], self.tmp.sub_path[0..], "copy.zova");
    }

    /// Delete every original file, then open the copy and look for `saved`.
    fn copyHoldsSaved(self: *Set) !bool {
        try self.tmp.dir.deleteTree(std.testing.io, "src");
        var copy = try Database.openWithOptions(try self.copyPath(), .{ .read_only = true });
        defer copy.deinit();
        if (!try copy.hasObject(zova.objectId(saved))) return false;
        try test_support.testingExpectObjectBytes(&copy, zova.objectId(saved), saved);
        return true;
    }
};

/// Runs `change` on another handle at step `at` of a call: when the calling
/// handle starts its statement number `at`. A change that finds the set
/// locked runs at the next step instead.
const Interloper = struct {
    change: Change,
    other: *Database,
    store: [:0]const u8,
    at: usize,
    seen: usize = 0,
    done: bool = false,
    result: ?anyerror = null,

    fn traced(_: c_uint, context: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        const self: *Interloper = @ptrCast(@alignCast(context.?));
        defer self.seen += 1;
        if (self.done or self.seen < self.at) return 0;
        self.change.apply(self.other, self.store) catch |err| {
            if (err != error.Busy) {
                self.done = true;
                self.result = err;
            }
            return 0;
        };
        self.done = true;
        return 0;
    }

    fn watch(self: *Interloper, db: *Database) void {
        _ = sqlite.c.sqlite3_trace_v2(db.sqlite_db.handle, sqlite.c.SQLITE_TRACE_STMT, traced, self);
    }

    fn unwatch(db: *Database) void {
        _ = sqlite.c.sqlite3_trace_v2(db.sqlite_db.handle, 0, null, null);
    }
};

const Copy = enum {
    backup,
    backup_files,
    compact,
    compact_files,

    fn run(self: Copy, db: *Database, out: [:0]const u8) !void {
        switch (self) {
            .backup => try db.backupTo(out, .{}),
            .backup_files => try db.backupTo(out, .{ .store_files = true }),
            .compact => try db.compactTo(out, .{}),
            .compact_files => try db.compactTo(out, .{ .store_files = true }),
        }
    }
};

test "a copy made after another handle changed the stores opens without the original files (#668)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Change)) |change| for (std.enums.values(Copy)) |copy| {
        errdefer std.debug.print("{t} after {t}\n", .{ copy, change });
        var set: Set = undefined;
        try set.init(change);
        defer set.deinit();
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            var other = try Database.open(set.main);
            defer other.deinit();
            try change.apply(&other, set.store);
            try copy.run(&db, try set.copyPath());
        }
        try std.testing.expectEqual(change != .unbind, try set.copyHoldsSaved());
    };
}

test "a copy opens without the original files whenever another handle changes the stores (#668)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Change)) |change| for (std.enums.values(Copy)) |copy| {
        var changed: usize = 0;
        var copies: usize = 0;
        var at: usize = 0;
        while (true) : (at += 1) {
            errdefer std.debug.print("{t} with {t} at step {d}\n", .{ copy, change, at });
            var set: Set = undefined;
            try set.init(change);
            defer set.deinit();
            var interloper: Interloper = undefined;
            var copied = true;
            {
                var db = try Database.open(set.main);
                defer db.deinit();
                var other = try Database.open(set.main);
                defer other.deinit();
                try other.setBusyTimeout(1);
                interloper = .{ .change = change, .other = &other, .store = set.store, .at = at };
                interloper.watch(&db);
                defer Interloper.unwatch(&db);
                copy.run(&db, try set.copyPath()) catch |err| {
                    // Compacting writes to main first, and a change during
                    // that write refuses it.
                    const compacting = copy == .compact or copy == .compact_files;
                    if (!compacting or err != error.Conflict) return err;
                    copied = false;
                };
            }
            if (interloper.result) |err| return err;
            if (interloper.seen <= at) break;
            if (interloper.done) changed += 1;
            if (!copied) {
                try std.testing.expect(interloper.done);
                try std.testing.expectError(error.FileNotFound, set.tmp.dir.access(std.testing.io, "copy.zova", .{}));
                continue;
            }
            copies += 1;
            const holds = try set.copyHoldsSaved();
            // A split moves the object inside the set: no copy misses it.
            if (change == .split) try std.testing.expect(holds);
        }
        errdefer std.debug.print("{t} with {t}: {d} steps, {d} copies\n", .{ copy, change, at, copies });
        try std.testing.expect(changed != 0);
        try std.testing.expect(copies + 2 >= at);
    };
}

test "change detection, checkpoint and reclaimSpace follow another handle's stores (#668)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Change)) |change| {
        errdefer std.debug.print("after {t}\n", .{change});
        var set: Set = undefined;
        try set.init(change);
        defer set.deinit();
        var watching = try Database.open(set.main);
        defer watching.deinit();
        var checkpointing = try Database.open(set.main);
        defer checkpointing.deinit();
        var reclaiming = try Database.open(set.main);
        defer reclaiming.deinit();
        var other = try Database.open(set.main);
        defer other.deinit();

        _ = try watching.hasChanged();
        try std.testing.expect(!try watching.hasChanged());
        try change.apply(&other, set.store);
        try std.testing.expect(try watching.hasChanged());
        try std.testing.expect(!try watching.hasChanged());
        _ = try other.putObject("written after the change");
        try std.testing.expect(try watching.hasChanged());
        try std.testing.expect(!try watching.hasChanged());

        const members: usize = if (change == .unbind) 1 else 2;
        try std.testing.expectEqual(members, (try checkpointing.checkpoint(.passive)).count);
        try std.testing.expectEqual(members, (try reclaiming.reclaimSpace(.{})).count);
    }
}

test "a checkpoint works after this handle's own SQL noticed that another one changed the stores (#817)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Change)) |change| {
        errdefer std.debug.print("after {t}\n", .{change});
        var set: Set = undefined;
        try set.init(change);
        defer set.deinit();
        var db = try Database.open(set.main);
        defer db.deinit();
        var other = try Database.open(set.main);
        defer other.deinit();
        try change.apply(&other, set.store);
        // The statement brings the attached stores up to date, but not the
        // list that the calls of this handle use.
        try db.exec("insert into t values (1)");
        const members: usize = if (change == .unbind) 1 else 2;
        for (std.enums.values(zova.CheckpointMode)) |mode| {
            const result = try db.checkpoint(mode);
            try std.testing.expectEqual(members, result.count);
            for (result.entries[0..result.count]) |entry| try std.testing.expect(!entry.busy);
        }
        // A query that still reads main is refused as before (#702).
        try db.exec("begin");
        var query = try db.prepare("select x from t");
        defer query.deinit();
        try std.testing.expectEqual(.row, try query.step());
        try db.exec("commit");
        try std.testing.expectError(error.ObjectTransactionActive, db.checkpoint(.passive));
    }
}

test "a checkpoint and change detection work while another handle changes the stores between their steps (#818)" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Call = enum { passive, truncate, has_changed };
    for (std.enums.values(Change)) |change| for (std.enums.values(Call)) |call| {
        const members: usize = if (change == .unbind) 1 else 2;
        var changed_within: usize = 0;
        var at: usize = 0;
        while (true) : (at += 1) {
            errdefer std.debug.print("{t} at step {d} of {t}\n", .{ change, at, call });
            var set: Set = undefined;
            try set.init(change);
            defer set.deinit();
            var db = try Database.open(set.main);
            defer db.deinit();
            var other = try Database.open(set.main);
            defer other.deinit();
            try other.setBusyTimeout(1);
            _ = try db.hasChanged();
            var interloper: Interloper = .{ .change = change, .other = &other, .store = set.store, .at = at };
            interloper.watch(&db);
            defer Interloper.unwatch(&db);
            var noticed = false;
            switch (call) {
                .passive => try std.testing.expect((try db.checkpoint(.passive)).count <= 2),
                .truncate => try std.testing.expect((try db.checkpoint(.truncate)).count <= 2),
                .has_changed => noticed = try db.hasChanged(),
            }
            Interloper.unwatch(&db);
            if (interloper.result) |err| return err;
            if (interloper.done) {
                changed_within += 1;
                try std.testing.expect(noticed or try db.hasChanged());
                try std.testing.expectEqual(members, (try db.checkpoint(.passive)).count);
            }
            if (interloper.seen <= at) break;
        }
        try std.testing.expect(changed_within != 0);
    };
}

/// `len` random bytes, so no two chunks are equal.
fn testBytes(len: usize) ![]u8 {
    const bytes = try std.testing.allocator.alloc(u8, len);
    var random = std.Random.DefaultPrng.init(663);
    random.random().bytes(bytes);
    return bytes;
}

fn looseChunks(db: *Database, store: bool) !i64 {
    return test_support.testingCount(db, if (store)
        "select count(*) from object_store._zova_chunks where chunk_hash not in (select chunk_hash from object_store._zova_object_chunks)"
    else
        "select count(*) from main._zova_chunks where chunk_hash not in (select chunk_hash from main._zova_object_chunks)");
}

/// Makes the writer save its chunks when the next one is ready, as it does
/// after `writer_commit_threshold_bytes` of a large object.
fn saveNextChunk(writer: *zova.ObjectWriter) void {
    writer.inner.pending_bytes += 64 << 20;
}

/// Writes one object while another handle changes the stores at each step of
/// the last `write` and `finish`. `finish` either saves it where a new
/// handle finds it, or fails and saves nothing. With `chunks_first`, some of
/// its chunks are saved before the change.
fn writerSweep(change: Change, bytes: []const u8, chunks_first: bool) !void {
    var finished: usize = 0;
    var refused: usize = 0;
    var at: usize = 0;
    while (true) : (at += 1) {
        errdefer std.debug.print("{d} bytes with {t} at step {d}\n", .{ bytes.len, change, at });
        var set: Set = undefined;
        try set.init(change);
        defer set.deinit();
        var id: ?zova.ObjectId = null;
        var interloper: Interloper = undefined;
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            var other = try Database.open(set.main);
            defer other.deinit();
            try other.setBusyTimeout(1);
            var writer = try db.objectWriter(std.testing.allocator);
            defer writer.deinit();
            const first = bytes.len / 2;
            if (chunks_first) saveNextChunk(&writer);
            try writer.write(bytes[0..first]);
            try std.testing.expectEqual(chunks_first, writer.inner.seen_chunks.items.len != 0);
            if (chunks_first) saveNextChunk(&writer);
            interloper = .{ .change = change, .other = &other, .store = set.store, .at = at };
            interloper.watch(&db);
            defer Interloper.unwatch(&db);
            id = result: {
                writer.write(bytes[first..]) catch |err| break :result if (err == error.BoundStoreNotFound) null else return err;
                break :result writer.finish() catch |err| if (err == error.BoundStoreNotFound) null else return err;
            };
            Interloper.unwatch(&db);
            if (id == null) try writer.cancel();
        }
        // Main holds chunks of the unfinished object: it cannot be bound.
        if (interloper.result) |err| if (err != error.BoundStoreExists or change != .bind) return err;
        const last = interloper.seen <= at;

        var fresh = try Database.open(set.main);
        defer fresh.deinit();
        const in_store = switch (change) {
            .bind, .split => interloper.done and interloper.result == null,
            .unbind => !interloper.done,
        };
        if (id) |object_id| {
            finished += 1;
            try std.testing.expectEqual(zova.objectId(bytes), object_id);
            if (change == .unbind and !in_store) try fresh.bindObjectStore(set.store);
            try test_support.testingExpectObjectBytes(&fresh, object_id, bytes);
        } else {
            refused += 1;
            try std.testing.expect(interloper.done);
            try std.testing.expect(!try fresh.hasObject(zova.objectId(bytes)));
            if (in_store) try std.testing.expectEqual(@as(i64, 0), try looseChunks(&fresh, true));
        }
        try std.testing.expectEqual(@as(i64, 0), try looseChunks(&fresh, false));
        if (last) break;
    }
    try std.testing.expect(finished != 0);
    if (change != .bind or !chunks_first) try std.testing.expect(refused != 0);
}

test "a streaming writer saves its object where every handle finds it, or nothing (#663)" {
    if (!cwal_set.available) return error.SkipZigTest;
    const small = try testBytes(100);
    defer std.testing.allocator.free(small);
    const large = try testBytes(160 * 1024);
    defer std.testing.allocator.free(large);
    for (std.enums.values(Change)) |change| {
        try writerSweep(change, small, false);
        try writerSweep(change, large, true);
    }
}
