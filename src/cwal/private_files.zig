//! Reads a set nobody has open without changing one of its files (#938): what
//! `zova salvage` opens its source through.
//!
//! An open repairs the set first, as after a crash, and writes only files
//! beside the database files: it cuts WALs, and rewrites `-cwal-own`,
//! `-cwal-snap`, `-shm`, `-prep` and `-repl`. While `active` is set, this
//! thread uses copies of those in a private directory, so the open does what
//! it always does and the set keeps its bytes. A database file itself is read
//! in place: a write to it fails.
//!
//! The database files are locked meanwhile, and the set's `-cwal-alive` if it
//! has one, so another program that opens the set gets `Busy`. If another
//! one has a file of the set open, `given_up` says so and every further call
//! fails: that program's open repaired the set already, and the caller opens
//! it the usual way.

const std = @import("std");
const cwal = @import("cwal.zig");
const os = cwal.os;
const protect = cwal.protect;
const Error = os.Error;

pub threadlocal var active: ?*PrivateFiles = null;

/// The file to use for `path`: its private copy, or `path` itself.
pub fn at(path: [*:0]const u8, buf: *os.PathBuf) Error![*:0]const u8 {
    const files = active orelse return path;
    return files.map(std.mem.span(path), buf);
}

/// `at` for a call that changes the file: none may change a database file.
pub fn changing(path: [*:0]const u8, buf: *os.PathBuf) Error![*:0]const u8 {
    if (isDatabase(path)) return error.Io;
    return at(path, buf);
}

/// Around the open of `path`. A file of which the private directory has only
/// the name (see `named_only`) is read in place, and copied before the first
/// open that may write.
pub const Opening = struct {
    paused: ?*PrivateFiles = null,

    pub fn begin(path: [*:0]const u8, writes: bool) Error!Opening {
        const files = active orelse return .{};
        const name = std.mem.span(path);
        if (!namedOnly(name[if (os.lastSeparator(name)) |sep| sep + 1 else 0..])) return .{};
        var buf: os.PathBuf = undefined;
        const private = std.mem.span(try at(path, &buf));
        if (private.ptr == name.ptr) return .{};
        const stat = std.Io.Dir.cwd().statFile(PrivateFiles.io(), private, .{}) catch |err| return if (err == error.FileNotFound) .{} else error.Io;
        if (stat.size != 0) return .{};
        if (!writes) {
            active = null;
            return .{ .paused = files };
        }
        PrivateFiles.copyFile(name, private) catch {
            files.copy_failed = true;
            return error.Io;
        };
        return .{};
    }

    pub fn end(opening: Opening) void {
        if (opening.paused) |files| active = files;
    }
};

pub fn isDatabase(path: [*:0]const u8) bool {
    const files = active orelse return false;
    for (files.members.items) |*member| if (std.mem.eql(u8, member.path, std.mem.span(path))) return true;
    return false;
}

/// Whether a connection to the database file at `path` must go through the
/// "cwal" VFS, which knows the private files: SQLite's own VFS does not.
pub fn reads(path: [*:0]const u8) bool {
    const files = active orelse return false;
    return files.opening or files.knows(std.mem.span(path));
}

/// Whether the database file at `path` is read in place and locked here.
pub fn holds(path: [*:0]const u8) Error!bool {
    const files = active orelse return false;
    if (!isDatabase(path)) {
        if (!files.opening and !files.knows(std.mem.span(path))) return false;
        try files.adopt(std.mem.span(path));
    }
    return if (files.usable()) true else error.Io;
}

/// The directory entry of a side file, without its database file's name.
const suffixes = [_][]const u8{ "-wal", "-zwal", "-shm", "-journal", "-node", "-node.new", "-cwal-own", "-cwal-mgate", "-cwal-gate", "-cwal-alive", "-cwal-lock", "-cwal-snap" };
const dir_suffixes = [_][]const u8{ "-prep", "-repl" };
/// What a replicating set keeps in `-repl` for its standbys: large, and hardly
/// ever written by an open. The private directory gets empty files of these
/// names, so that a listing has them.
const named_only = [_][]const u8{ "segment-", "archive-" };

fn namedOnly(name: []const u8) bool {
    for (named_only) |prefix| if (std.mem.startsWith(u8, name, prefix)) return true;
    return false;
}

/// Where the database file's name ends in the path of a side file; null for
/// any other path.
fn databaseLen(path: []const u8) ?usize {
    for (suffixes ++ dir_suffixes) |suffix| {
        if (std.mem.endsWith(u8, path, suffix)) return path.len - suffix.len;
    }
    const dir = path[0 .. os.lastSeparator(path) orelse return null];
    for (dir_suffixes) |suffix| {
        if (std.mem.endsWith(u8, dir, suffix)) return dir.len - suffix.len;
    }
    return null;
}

pub const PrivateFiles = struct {
    /// The private directory.
    dir: [:0]u8,
    members: std.ArrayList(Member) = .empty,
    /// A database file named for the first time is one of the set.
    opening: bool = true,
    /// Another program has a file of the set open, or this one may not
    /// write, and so not lock, it.
    given_up: bool = false,
    /// A side file could not be copied.
    copy_failed: bool = false,

    const allocator = std.heap.c_allocator;

    const Member = struct {
        path: [:0]u8,
        /// Names its private files: the index of the first member with this
        /// directory and file name.
        number: usize,
        dir_id: ?cwal.FileId,
        id: ?cwal.FileId,
        lock: ?protect.LockedFile = null,
        /// The set's `-cwal-alive`, held exclusively.
        alive: c_int = -1,
    };

    /// Lock the database whose main file is `main`, and use private files for
    /// it on this thread until `deinit`. Its stores follow as the open names
    /// them. `dir` must not exist yet.
    pub fn init(files: *PrivateFiles, main: []const u8, dir: []const u8, wait_ms: u64) Error!void {
        files.* = .{ .dir = allocator.dupeSentinel(u8, dir, 0) catch return error.Io };
        errdefer allocator.free(files.dir);
        try os.mkdir(files.dir);
        errdefer files.release();
        const gate = files.sideLock(main, "-cwal-gate") catch |err| return files.giveUp(err);
        defer if (gate >= 0) os.close(gate);
        if (gate >= 0) {
            var waited: u64 = 0;
            while (true) : (waited += 1) {
                if (os.lockFile(gate, .exclusive, .no_wait)) |_| break else |err| {
                    if (err != error.Busy or waited >= wait_ms) return files.giveUp(err);
                }
                os.sleepUs(1000);
            }
        }
        const alive = files.sideLock(main, "-cwal-alive") catch |err| return files.giveUp(err);
        const lock_alive = alive >= 0 and !cwal.fault.mutated("salvage-unlocked");
        if (lock_alive) os.lockFile(alive, .exclusive, .no_wait) catch |err| {
            os.close(alive);
            return files.giveUp(err);
        };
        files.adopt(main) catch |err| {
            if (alive >= 0) os.close(alive);
            return err;
        };
        files.members.items[0].alive = alive;
        active = files;
    }

    /// Every connection to the set is closed.
    pub fn deinit(files: *PrivateFiles) void {
        active = null;
        files.release();
        allocator.free(files.dir);
    }

    fn release(files: *PrivateFiles) void {
        for (files.members.items) |*member| {
            if (member.lock) |lock| lock.close();
            if (member.alive >= 0) os.close(member.alive);
            allocator.free(member.path);
        }
        files.members.deinit(allocator);
        std.Io.Dir.cwd().deleteTree(io(), files.dir) catch {};
    }

    pub fn usable(files: *const PrivateFiles) bool {
        return !files.given_up and !files.copy_failed;
    }

    fn giveUp(files: *PrivateFiles, _: Error) Error {
        files.given_up = true;
        return error.Busy;
    }

    /// -1 if there is no such file.
    fn sideLock(_: *PrivateFiles, main: []const u8, suffix: []const u8) Error!c_int {
        var buf: os.PathBuf = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ main, suffix }, 0) catch return error.Io;
        return os.open(path, .{ .access = .read_write }) catch |err| if (err == error.NotFound) -1 else err;
    }

    fn map(files: *PrivateFiles, path: []const u8, buf: *os.PathBuf) Error![*:0]const u8 {
        const len = databaseLen(path) orelse return @ptrCast(path.ptr);
        const member = files.find(path[0..len]) orelse blk: {
            if (!files.opening and !files.knows(path[0..len])) return @ptrCast(path.ptr);
            try files.adopt(path[0..len]);
            break :blk files.find(path[0..len]).?;
        };
        if (!files.usable()) return error.Io;
        return std.fmt.bufPrintSentinel(buf, "{s}/{d}{s}", .{ files.dir, member.number, path[len..] }, 0) catch error.Io;
    }

    /// Whether the database file at `path` is one of the set, by any name.
    fn knows(files: *PrivateFiles, path: []const u8) bool {
        if (files.find(path) != null) return true;
        var buf: os.PathBuf = undefined;
        const id = idOf(std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false) catch return false;
        for (files.members.items) |*member| if (same(member.id, id)) return true;
        return false;
    }

    fn find(files: *PrivateFiles, path: []const u8) ?*Member {
        for (files.members.items) |*member| if (std.mem.eql(u8, member.path, path)) return member;
        return null;
    }

    /// Lock the database file at `path`, unless it is held by another name or
    /// missing, and copy what is beside it.
    fn adopt(files: *PrivateFiles, path: []const u8) Error!void {
        if (!files.usable()) return error.Io;
        // What follows names the set's own files.
        const was = active;
        active = null;
        defer active = was;
        var member: Member = .{
            .path = allocator.dupeSentinel(u8, path, 0) catch return error.Io,
            .number = files.members.items.len,
            .dir_id = null,
            .id = null,
        };
        errdefer allocator.free(member.path);
        member.id = idOf(member.path) catch return files.giveUp(error.Io);
        const name_at = if (os.lastSeparator(path)) |at_sep| at_sep + 1 else 0;
        const dir = allocator.dupeSentinel(u8, if (name_at == 0) "." else path[0..name_at], 0) catch return error.Io;
        defer allocator.free(dir);
        member.dir_id = idOf(dir) catch return files.giveUp(error.Io);
        var locked = member.id == null or cwal.fault.mutated("salvage-unlocked");
        for (files.members.items) |*other| {
            if (same(member.id, other.id)) locked = true;
            const other_name = other.path[if (os.lastSeparator(other.path)) |at_sep| at_sep + 1 else 0..];
            if (same(member.dir_id, other.dir_id) and std.mem.eql(u8, other_name, path[name_at..])) member.number = other.number;
        }
        if (!locked) member.lock = protect.LockedFile.open(member.path) catch return files.giveUp(error.Busy);
        errdefer if (member.lock) |lock| lock.close();
        if (member.number == files.members.items.len) files.copySideFiles(&member) catch |err| {
            if (err == error.Busy) return files.giveUp(err);
            files.copy_failed = true;
            return error.Io;
        };
        files.members.append(allocator, member) catch return error.Io;
    }

    fn copySideFiles(files: *PrivateFiles, member: *const Member) Error!void {
        var from_buf: os.PathBuf = undefined;
        var to_buf: os.PathBuf = undefined;
        // SQLite gives a WAL that it creates the mode of its database file.
        const stand_in = std.fmt.bufPrintSentinel(&to_buf, "{s}/{d}", .{ files.dir, member.number }, 0) catch return error.Io;
        os.close(try os.open(stand_in, .{ .access = .write, .create = true }));
        for (suffixes) |suffix| {
            const from = std.fmt.bufPrintSentinel(&from_buf, "{s}{s}", .{ member.path, suffix }, 0) catch return error.Io;
            const to = std.fmt.bufPrintSentinel(&to_buf, "{s}/{d}{s}", .{ files.dir, member.number, suffix }, 0) catch return error.Io;
            // Undoing the write that a rollback journal belongs to changes
            // the database file.
            if (std.mem.eql(u8, suffix, "-journal")) {
                const stat = std.Io.Dir.cwd().statFile(io(), from, .{}) catch |err| if (err == error.FileNotFound) continue else return error.Io;
                if (stat.size != 0) return error.Busy;
                continue;
            }
            try copyFile(from, to);
        }
        for (dir_suffixes) |suffix| {
            const from = std.fmt.bufPrintSentinel(&from_buf, "{s}{s}", .{ member.path, suffix }, 0) catch return error.Io;
            var dir = std.Io.Dir.cwd().openDir(io(), from, .{ .iterate = true }) catch |err| if (err == error.FileNotFound) continue else return error.Io;
            defer dir.close(io());
            os.mkdir(std.fmt.bufPrintSentinel(&to_buf, "{s}/{d}{s}", .{ files.dir, member.number, suffix }, 0) catch return error.Io) catch return error.Io;
            var entries = dir.iterate();
            while (entries.next(io()) catch return error.Io) |entry| {
                if (namedOnly(entry.name)) {
                    os.close(try os.open(std.fmt.bufPrintSentinel(&to_buf, "{s}/{d}{s}/{s}", .{ files.dir, member.number, suffix, entry.name }, 0) catch return error.Io, .{ .access = .write, .create = true }));
                    continue;
                }
                const file = std.fmt.bufPrintSentinel(&from_buf, "{s}{s}/{s}", .{ member.path, suffix, entry.name }, 0) catch return error.Io;
                try copyFile(file, std.fmt.bufPrintSentinel(&to_buf, "{s}/{d}{s}/{s}", .{ files.dir, member.number, suffix, entry.name }, 0) catch return error.Io);
            }
        }
    }

    /// With the time of the last write, which tells a record's age. Nothing
    /// if `from` is not there. `Busy` if it cannot be opened: the usual open
    /// says so.
    fn copyFile(from: [:0]const u8, to: [:0]const u8) Error!void {
        const cwd = std.Io.Dir.cwd();
        const source = cwd.openFile(io(), from, .{}) catch |err| return if (err == error.FileNotFound) {} else error.Busy;
        defer source.close(io());
        const stat = source.stat(io()) catch return error.Io;
        cwd.copyFile(from, cwd, to, io(), .{ .permissions = .default_file }) catch return error.Io;
        // `Dir.setTimestamps` panics on Windows: the standard library has none.
        const copy = cwd.openFile(io(), to, .{ .mode = .read_write }) catch return error.Io;
        defer copy.close(io());
        copy.setTimestamps(io(), .{ .modify_timestamp = .{ .new = stat.mtime } }) catch return error.Io;
    }

    fn same(one: ?cwal.FileId, other: ?cwal.FileId) bool {
        return one != null and other != null and one.?.same(other.?);
    }

    fn idOf(path: [*:0]const u8) Error!?cwal.FileId {
        return os.fileId(path) catch |err| if (err == error.NotFound) null else err;
    }

    fn io() std.Io {
        return std.Io.Threaded.global_single_threaded.io();
    }
};

test "the database file's name in the path of a side file" {
    const base = "/a-wal/x-prep.zova";
    for (suffixes ++ dir_suffixes) |suffix| {
        var buf: [64]u8 = undefined;
        try std.testing.expectEqual(base.len, databaseLen(try std.fmt.bufPrint(&buf, base ++ "{s}", .{suffix})).?);
    }
    try std.testing.expectEqual(base.len, databaseLen(base ++ "-prep/0123.zprep").?);
    try std.testing.expectEqual(base.len, databaseLen(base ++ "-repl/state").?);
    for ([_][]const u8{ base, base ++ "-cwal-debug", base ++ "-b.zova", "x.zova", "" }) |path| try std.testing.expectEqual(null, databaseLen(path));
}
