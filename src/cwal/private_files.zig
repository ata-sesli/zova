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
//! it the usual way. One that reads the set through this file repaired
//! nothing: `PrivateFiles` waits for its end, and `held` says that it waited
//! in vain.

const std = @import("std");
const c = @import("sqlite_c");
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
/// the name (see `PrivateFiles.names`) is read in place, and copied before the
/// first open that may write.
pub const Opening = struct {
    paused: ?*PrivateFiles = null,

    pub fn begin(path: [*:0]const u8, writes: bool) Error!Opening {
        if (writes) {
            try own(path);
            return .{};
        }
        const files = active orelse return .{};
        var buf: os.PathBuf = undefined;
        if (try files.nameOf(path, &buf) == null) return .{};
        active = null;
        return .{ .paused = files };
    }

    pub fn end(opening: Opening) void {
        if (opening.paused) |files| active = files;
    }
};

/// Copy the file at `path` if the private directory has only its name: before
/// a write to it, and before a rename or a link of it or to it.
pub fn own(path: [*:0]const u8) Error!void {
    const files = active orelse return;
    var buf: os.PathBuf = undefined;
    const name = try files.nameOf(path, &buf) orelse return;
    active = null;
    defer active = files;
    PrivateFiles.copyFile(std.mem.span(path), name) catch {
        files.copy_failed = true;
        return error.Io;
    };
    files.dropName(name);
}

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
/// The directories that main has beside it. Any folder can have such a name.
const dir_suffixes = [_][]const u8{ "-prep", "-repl" };

const Kind = enum {
    /// Copied before the open.
    copied,
    /// What a replicating set keeps for its standbys: large, and hardly ever
    /// written by an open. The private directory gets an empty file of this
    /// name, so that a listing has it.
    named_only,
};

/// What the file `name` in main's directory `suffix` is; null for a file that
/// Zova does not make there.
fn kindIn(suffix: []const u8, name: []const u8) ?Kind {
    if (std.mem.eql(u8, suffix, "-prep")) {
        if (name.len < 32) return null;
        for (name[0..32]) |digit| if (!std.ascii.isHex(digit)) return null;
        for ([_][]const u8{ ".zprep", ".zprep.tmp", ".zprep-retired" }) |end| if (std.mem.eql(u8, name[32..], end)) return .copied;
        return null;
    }
    for ([_][]const u8{ "state", "state.new", "producer" }) |file| if (std.mem.eql(u8, name, file)) return .copied;
    const number = if (std.mem.startsWith(u8, name, "segment-"))
        name["segment-".len..]
    else if (std.mem.startsWith(u8, name, "archive-"))
        name["archive-".len .. name.len - @as(usize, if (std.mem.endsWith(u8, name, ".new")) ".new".len else 0)]
    else
        return null;
    if (number.len == 0) return null;
    for (number) |digit| if (!std.ascii.isDigit(digit)) return null;
    return .named_only;
}

/// The database file that the file or directory at `path`, one that Zova makes
/// beside it or in one of its directories, belongs to. Null for any other path.
pub fn databaseOf(path: []const u8) ?[]const u8 {
    if (beside(path)) |side| return path[0..side.len];
    // The last one: a folder above the database can have such a name as well.
    var len: ?usize = null;
    // A standby's directory, and its name after a promotion, too.
    inline for (dir_suffixes ++ [_][]const u8{ "-standby", "-stores" }) |suffix| {
        if (std.mem.endsWith(u8, path, suffix)) return path[0 .. path.len - suffix.len];
        if (std.mem.lastIndexOf(u8, path, suffix ++ os.separators[0..1])) |at_len| len = @max(len orelse 0, at_len);
    }
    return path[0 .. len orelse return null];
}

const Beside = struct {
    /// Where the database file's name ends in the path.
    len: usize,
    /// One of `dir_suffixes`, or a file in it: only main has them.
    in_dir: bool = false,
};

/// Null for a path that is not that of a side file.
fn beside(path: []const u8) ?Beside {
    for (suffixes) |suffix| {
        if (std.mem.endsWith(u8, path, suffix)) return .{ .len = path.len - suffix.len };
    }
    const dir_len = os.lastSeparator(path);
    for (dir_suffixes) |suffix| {
        if (std.mem.endsWith(u8, path, suffix)) return .{ .len = path.len - suffix.len, .in_dir = true };
        const end = dir_len orelse continue;
        if (std.mem.endsWith(u8, path[0..end], suffix) and kindIn(suffix, path[end + 1 ..]) != null) return .{ .len = end - suffix.len, .in_dir = true };
    }
    return null;
}

/// The longest name of a file that SQLite opens in the private directory.
const longest_name = std.fmt.comptimePrint("/{d}-journal", .{cwal.max_members - 1});

pub const PrivateFiles = struct {
    /// The private directory. SQLite opens files in it: an absolute name.
    dir: [:0]u8,
    members: std.ArrayList(Member) = .empty,
    /// The private files that are only a name: the set's own file is read.
    names: std.StringHashMapUnmanaged(void) = .empty,
    /// How long to wait for another salvage: as an open waits.
    patience: cwal.Patience,
    /// A database file named for the first time is one of the set.
    opening: bool = true,
    /// Another program has a file of the set open, or this one may not
    /// write, and so not lock, it.
    given_up: bool = false,
    /// Another salvage reads the set, or an open repairs it, for longer than
    /// `patience`.
    held: bool = false,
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
    /// them. `dir` must not exist yet. `Busy` with `given_up` or `held`.
    pub fn init(files: *PrivateFiles, main: []const u8, dir: []const u8, busy_timeout_ms: u64) Error!void {
        files.* = .{ .dir = cwal.fullPath(dir) catch return error.Io, .patience = .init(busy_timeout_ms) };
        errdefer allocator.free(files.dir);
        // SQLite checks the length of a database's name, but not that of the
        // WAL name it is given for it. This is its rule.
        const vfs = c.sqlite3_vfs_find(os.vfs_name) orelse return error.Io;
        if (files.dir.len + longest_name.len > vfs.*.mxPathname) return error.Io;
        try os.mkdirPrivate(files.dir);
        errdefer files.release();
        while (!try files.lockSet(main)) try files.wait();
        active = files;
    }

    /// False if another one holds the set for itself alone.
    fn lockSet(files: *PrivateFiles, main: []const u8) Error!bool {
        const gate = files.sideLock(main, "-cwal-gate") catch return files.giveUp();
        defer if (gate >= 0) os.close(gate);
        if (gate >= 0) os.lockFile(gate, .exclusive, .no_wait) catch |err| return if (err == error.Busy) false else files.giveUp();
        const alive = files.sideLock(main, "-cwal-alive") catch return files.giveUp();
        errdefer if (alive >= 0) os.close(alive);
        if (alive >= 0 and !cwal.fault.mutated("salvage-unlocked")) {
            // Each program that has the set open shares the lock. In this
            // order: another salvage can end between the two calls, and none
            // can begin while the gate is held.
            os.lockFile(alive, .shared, .no_wait) catch |err| {
                if (err != error.Busy or cwal.fault.mutated("salvage-gives-up")) return files.giveUp();
                os.close(alive);
                return false;
            };
            os.lockFile(alive, .exclusive, .no_wait) catch return files.giveUp();
        }
        try files.adopt(main);
        files.members.items[0].alive = alive;
        return true;
    }

    /// Before the next try of a lock that another salvage holds.
    fn wait(files: *PrivateFiles) Error!void {
        if (files.patience.pause(1000)) return;
        files.held = true;
        return error.Busy;
    }

    fn lockDatabase(files: *PrivateFiles, path: []const u8) Error!protect.LockedFile {
        while (true) return protect.LockedFile.open(path) catch |err| {
            if (err != error.Busy or cwal.fault.mutated("salvage-gives-up")) return files.giveUp();
            try files.wait();
            continue;
        };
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
        var names = files.names.keyIterator();
        while (names.next()) |name| allocator.free(name.*);
        files.names.deinit(allocator);
        std.Io.Dir.cwd().deleteTree(io(), files.dir) catch {};
    }

    pub fn usable(files: *const PrivateFiles) bool {
        return !files.given_up and !files.held and !files.copy_failed;
    }

    fn giveUp(files: *PrivateFiles) Error {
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
        const side = beside(path) orelse return @ptrCast(path.ptr);
        const len = side.len;
        const member = files.find(path[0..len]) orelse blk: {
            // Main is the first member.
            if ((side.in_dir or !files.opening) and !files.knows(path[0..len])) return @ptrCast(path.ptr);
            try files.adopt(path[0..len]);
            break :blk files.find(path[0..len]).?;
        };
        if (!files.usable()) return error.Io;
        return std.fmt.bufPrintSentinel(buf, "{s}/{d}{s}", .{ files.dir, member.number, path[len..] }, 0) catch error.Io;
    }

    /// The private file for `path` if that is only a name.
    fn nameOf(files: *PrivateFiles, path: [*:0]const u8, buf: *os.PathBuf) Error!?[:0]const u8 {
        if (files.names.size == 0) return null;
        const private = std.mem.span(try files.map(std.mem.span(path), buf));
        if (!files.names.contains(private)) return null;
        std.Io.Dir.cwd().access(io(), private, .{}) catch |err| {
            if (err != error.FileNotFound) return error.Io;
            // Deleted or renamed: what gets this name now is another file.
            files.dropName(private);
            return null;
        };
        return private;
    }

    fn dropName(files: *PrivateFiles, private: []const u8) void {
        if (files.names.fetchRemove(private)) |entry| allocator.free(entry.key);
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
        member.id = idOf(member.path) catch return files.giveUp();
        const name_at = if (os.lastSeparator(path)) |at_sep| at_sep + 1 else 0;
        const dir = allocator.dupeSentinel(u8, if (name_at == 0) "." else path[0..name_at], 0) catch return error.Io;
        defer allocator.free(dir);
        member.dir_id = idOf(dir) catch return files.giveUp();
        var locked = member.id == null or cwal.fault.mutated("salvage-unlocked");
        for (files.members.items) |*other| {
            if (same(member.id, other.id)) locked = true;
            const other_name = other.path[if (os.lastSeparator(other.path)) |at_sep| at_sep + 1 else 0..];
            if (same(member.dir_id, other.dir_id) and std.mem.eql(u8, other_name, path[name_at..])) member.number = other.number;
        }
        if (!locked) member.lock = try files.lockDatabase(member.path);
        errdefer if (member.lock) |lock| lock.close();
        if (member.number == files.members.items.len) files.copySideFiles(&member) catch |err| {
            if (err == error.Busy) return files.giveUp();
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
                const kind = kindIn(suffix, entry.name) orelse continue;
                const to = std.fmt.bufPrintSentinel(&to_buf, "{s}/{d}{s}/{s}", .{ files.dir, member.number, suffix, entry.name }, 0) catch return error.Io;
                if (kind == .named_only) {
                    os.close(try os.open(to, .{ .access = .write, .create = true }));
                    const name = allocator.dupe(u8, to) catch return error.Io;
                    errdefer allocator.free(name);
                    files.names.put(allocator, name, {}) catch return error.Io;
                    continue;
                }
                try copyFile(std.fmt.bufPrintSentinel(&from_buf, "{s}{s}/{s}", .{ member.path, suffix, entry.name }, 0) catch return error.Io, to);
            }
        }
    }

    /// With the time of the last write, which tells a record's age. Nothing
    /// if `from` is not there. `Busy` if it cannot be opened: the usual open
    /// says so. Not with `Dir.copyFile`, which panics on a full disk.
    fn copyFile(from: [:0]const u8, to: [:0]const u8) Error!void {
        const cwd = std.Io.Dir.cwd();
        const source = cwd.openFile(io(), from, .{}) catch |err| return if (err == error.FileNotFound) {} else error.Busy;
        defer source.close(io());
        const stat = source.stat(io()) catch return error.Io;
        // `Dir.setTimestamps` panics on Windows: the standard library has none.
        const copy = cwd.createFile(io(), to, .{}) catch return error.Io;
        defer copy.close(io());
        var buf: [64 << 10]u8 = undefined;
        var done: u64 = 0;
        while (done < stat.size) {
            const part = buf[0..@min(buf.len, stat.size - done)];
            const len = source.readPositionalAll(io(), part, done) catch return error.Io;
            if (len == 0) break;
            copy.writePositionalAll(io(), part[0..len], done) catch return error.Io;
            done += len;
        }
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
        try std.testing.expectEqual(base.len, beside(try std.fmt.bufPrint(&buf, base ++ "{s}", .{suffix})).?.len);
    }
    for ([_][]const u8{ "state", "state.new", "producer", "segment-00000000000000000001", "archive-0", "archive-30.new" }) |name| {
        var buf: [128]u8 = undefined;
        const found = beside(try std.fmt.bufPrint(&buf, base ++ "-repl/{s}", .{name})).?;
        try std.testing.expectEqual(Beside{ .len = base.len, .in_dir = true }, found);
        try std.testing.expectEqual(null, beside(try std.fmt.bufPrint(&buf, base ++ "-prep/{s}", .{name})));
    }
    const id = "0123456789abcdef0123456789abcdef";
    for ([_][]const u8{ ".zprep", ".zprep.tmp", ".zprep-retired" }) |end| {
        var buf: [128]u8 = undefined;
        try std.testing.expectEqual(base.len, beside(try std.fmt.bufPrint(&buf, base ++ "-prep/" ++ id ++ "{s}", .{end})).?.len);
        try std.testing.expectEqual(null, beside(try std.fmt.bufPrint(&buf, base ++ "-repl/" ++ id ++ "{s}", .{end})));
    }
    for ([_][]const u8{
        base,
        base ++ "-cwal-debug",
        base ++ "-b.zova",
        "x.zova",
        "",
        // A folder that only has such a name.
        "/data/201-repl/set.zova",
        "/data/201-prep/set.zova",
        "/data/201-repl/segment-a.zova",
        "/data/201-repl/archive-",
        "/data/201-repl/archive-.new",
        "/data/201-prep/0123.zprep",
    }) |path| try std.testing.expectEqual(null, beside(path));
}
