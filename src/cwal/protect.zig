//! Member-file protection P3 of a replication-enabled set (#359,
//! notes/zova-2.0-replication-design.md F9 and 4.6).
//!
//! Every file of a replication-enabled set, main included, is protected:
//! - its WAL is named `<file>` ++ `hidden_wal_suffix` instead of `<file>-wal`,
//!   so a foreign SQLite opener finds no WAL to recover, checkpoint or
//!   delete;
//! - bytes 18 and 19 of its database file (SQLite's write and read format
//!   versions) hold `protected_version` (3) instead of 2, so a foreign opener
//!   refuses the file ("file is not a database") before it reads anything
//!   else.
//!
//! The CWAL VFS keeps both invisible to SQLite (cwal.zig, `vfsOpen`,
//! `vfsAccess`, `vfsDelete`, `ioRead`, `ioWrite`): it decides once, when it
//! opens a database file, whether the file is protected, from the raw bytes
//! 18/19. WAL frames keep the true value 2, because their checksums cover
//! it; a checkpoint that copies page 1 back writes 3 again.
//!
//! This module holds the on-disk layout and the file-level transitions
//! between the plain and the protected layout. A transition runs only while
//! the file's WAL holds no frame (after a TRUNCATE checkpoint), under the
//! set's exclusive access, so the WAL can be renamed while a connection
//! keeps it open.

const std = @import("std");
const c = @import("sqlite_c");
const cwal = @import("cwal.zig");
const os = cwal.os;

/// `Busy`: another handle refuses a rename or a delete (Windows only).
pub const Error = error{ Io, ProtocolViolation, Busy };

/// The name suffix of a protected file's WAL, in place of `-wal`.
pub const hidden_wal_suffix = "-zwal";
/// Bytes 18/19 of a protected database file on disk.
pub const protected_version: u8 = 3;
/// Bytes 18/19 of a WAL-mode database file, as SQLite reads and writes them.
pub const wal_version: u8 = 2;
/// The range of the database header that the protection rewrites.
pub const version_offset = 18;
pub const version_len = 2;

const wal_header_size = 32;
const max_path = 1100;

/// Whether bytes 18/19 of a database header mark the file protected.
pub fn versionsProtected(bytes: *const [version_len]u8) bool {
    return bytes[0] == protected_version and bytes[1] == protected_version;
}

/// What the raw files of one database path show.
pub const State = struct {
    /// Bytes 18/19 hold `protected_version`.
    protected: bool,
    /// Sizes of `<path>-wal` and of the hidden WAL; null when absent.
    wal_size: ?i64,
    hidden_size: ?i64,
};

/// Whether the database file at `path` is protected. False for a missing
/// file or one shorter than its header bytes 18/19.
pub fn isProtected(path: []const u8) Error!bool {
    var bytes: [version_len]u8 = undefined;
    return switch (try readDatabaseFile(path, &bytes, version_offset)) {
        .missing, .short => false,
        .full => versionsProtected(&bytes),
    };
}

/// A database file opened through SQLite's own "unix" VFS, for byte access
/// to a file that SQLite connections of this process may hold locks on
/// (#528). A POSIX record lock belongs to the process and the file, so
/// closing any descriptor of the file drops every lock the process holds on
/// it, including those of its SQLite connections (the EXCLUSIVE lock that
/// keeps outside connections out of recovery, the SHARED lock of every WAL
/// connection). SQLite's unix VFS counts the locks per file across its
/// connections and keeps a descriptor open while the file has any
/// (`unixClose`), so a file opened and closed here drops none. Opened as a
/// main database file: SQLite gives other file types no lock accounting.
const DbFile = struct {
    /// The VFS's file structure, then the name it keeps a pointer to.
    mem: []u8,

    fn open(path: []const u8, writable: bool) Error!?DbFile {
        const vfs = c.sqlite3_vfs_find(os.vfs_name) orelse return error.Io;
        const size: usize = @intCast(vfs.*.szOsFile);
        const name_at = std.mem.alignForward(usize, size, 8);
        const name_cap: usize = @intCast(vfs.*.mxPathname + 1);
        // The name, then a second terminating zero: unixOpen expects the
        // URI parameter list (empty here) after it.
        const mem = std.heap.c_allocator.alloc(u8, name_at + name_cap + 1) catch return error.Io;
        @memset(mem, 0);
        const self: DbFile = .{ .mem = mem };
        // xOpen takes the name xFullPathname gives, as the pager passes it
        // (sqlite3PagerOpen); unixOpen asserts an absolute main-database
        // name. SQLITE_OK_SYMLINK means a symlink was followed, which the
        // pager accepts without SQLITE_OPEN_NOFOLLOW.
        const given = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch {
            std.heap.c_allocator.free(mem);
            return error.Io;
        };
        const full_rc = vfs.*.xFullPathname.?(vfs, given.ptr, @intCast(name_cap), @ptrCast(mem[name_at..].ptr));
        std.heap.c_allocator.free(given);
        if (full_rc != c.SQLITE_OK and full_rc != c.SQLITE_OK_SYMLINK) {
            std.heap.c_allocator.free(mem);
            return error.Io;
        }
        const name: [*:0]const u8 = @ptrCast(mem[name_at..].ptr);
        // A symlink's own name was there before its target's.
        @memset(mem[name_at + std.mem.len(name) ..], 0);
        const flags = c.SQLITE_OPEN_MAIN_DB | if (writable) c.SQLITE_OPEN_READWRITE else c.SQLITE_OPEN_READONLY;
        var out_flags: c_int = 0;
        if (vfs.*.xOpen.?(vfs, name, self.file(), flags, &out_flags) != c.SQLITE_OK) {
            // A failed xOpen may leave methods that still need xClose.
            if (self.file().pMethods != null) _ = self.file().pMethods.*.xClose.?(self.file());
            const missing = !exists(name);
            std.heap.c_allocator.free(mem);
            return if (missing) null else error.Io;
        }
        // unixOpen falls back to read-only when it cannot open for writing.
        if (writable and out_flags & c.SQLITE_OPEN_READONLY != 0) {
            self.close();
            return error.Io;
        }
        return self;
    }

    fn file(self: DbFile) *c.sqlite3_file {
        return @ptrCast(@alignCast(self.mem.ptr));
    }

    fn close(self: DbFile) void {
        _ = self.file().pMethods.*.xClose.?(self.file());
        std.heap.c_allocator.free(self.mem);
    }

    fn read(self: DbFile, buf: []u8, offset: i64) Error!Read {
        return switch (self.file().pMethods.*.xRead.?(self.file(), buf.ptr, @intCast(buf.len), offset)) {
            c.SQLITE_OK => .full,
            c.SQLITE_IOERR_SHORT_READ => .short,
            else => error.Io,
        };
    }

    fn write(self: DbFile, bytes: []const u8, offset: i64) Error!void {
        if (self.file().pMethods.*.xWrite.?(self.file(), bytes.ptr, @intCast(bytes.len), offset) != c.SQLITE_OK) return error.Io;
    }

    /// fsync, F_FULLFSYNC on Darwin (`os.sync`'s choice).
    fn sync(self: DbFile) Error!void {
        if (self.file().pMethods.*.xSync.?(self.file(), c.SQLITE_SYNC_FULL) != c.SQLITE_OK) return error.Io;
    }
};

/// A database file that no other connection can open while this is
/// (private_files.zig). This process's own connections to it take no lock.
pub const LockedFile = struct {
    file: DbFile,

    /// `InUse` if a connection has it open; `Busy` if one lets no other in, as
    /// this does, or writes.
    pub fn open(path: []const u8) (Error || error{InUse})!LockedFile {
        const file = try DbFile.open(path, true) orelse return error.Io;
        errdefer file.close();
        const lock = file.file().pMethods.*.xLock.?;
        if (lock(file.file(), c.SQLITE_LOCK_SHARED) != c.SQLITE_OK) return error.Busy;
        // One of several that come here together gets this lock. The others
        // leave, and until then they look like a connection.
        if (lock(file.file(), c.SQLITE_LOCK_RESERVED) != c.SQLITE_OK) return error.Busy;
        const started = os.monotonicNs();
        while (lock(file.file(), c.SQLITE_LOCK_EXCLUSIVE) != c.SQLITE_OK) {
            if (os.monotonicNs() - started > 250 * std.time.ns_per_ms) return error.InUse;
            os.sleepUs(1000);
        }
        return .{ .file = file };
    }

    pub fn close(self: LockedFile) void {
        self.file.close();
    }
};

/// What `readDatabaseFile` found.
pub const Read = enum { missing, short, full };

/// Read `buf.len` bytes of the database file at `path` at `offset`, through
/// `DbFile`, so the read drops none of this process's locks on the file.
/// `short` when the file ends before.
pub fn readDatabaseFile(path: []const u8, buf: []u8, offset: i64) Error!Read {
    // Test mutation: a descriptor of its own, as before #528, whose close
    // drops the process's locks on the file.
    if (cwal.hooks and cwal.fault.mutated("raw-db-file")) return rawRead(path, buf, offset);
    const f = try DbFile.open(path, false) orelse return .missing;
    defer f.close();
    return f.read(buf, offset);
}

fn rawRead(path: []const u8, buf: []u8, offset: i64) Error!Read {
    var name: [max_path]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&name, "{s}", .{path}, 0) catch return error.Io;
    const fd = os.open(z, .{}) catch |err| return if (err == error.NotFound) .missing else error.Io;
    defer os.close(fd);
    const n = os.pread(fd, buf.ptr, buf.len, offset);
    if (n < 0) return error.Io;
    return if (n == buf.len) .full else .short;
}

pub const exists = os.exists;

/// `path`'s WAL name in the layout given by `protected`.
pub fn walPath(buf: []u8, path: []const u8, protected: bool) Error![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}{s}", .{ path, if (protected) hidden_wal_suffix else "-wal" }, 0) catch error.Io;
}

pub fn inspect(path: []const u8) Error!State {
    var buf: [max_path]u8 = undefined;
    return .{
        .protected = try isProtected(path),
        .wal_size = try sizeOf(try walPath(&buf, path, false)),
        .hidden_size = try sizeOf(try walPath(&buf, path, true)),
    };
}

/// Switch `path` to the protected layout: the WAL is renamed to the hidden
/// name, then bytes 18/19 are set to 3. Each step is synced before the next
/// (#302: the WAL before its rename, a renamed entry's directory). Idempotent, so a transition
/// a crash stopped can be repeated. `ProtocolViolation` if a WAL holds
/// frames: the caller checkpoints (TRUNCATE) first.
///
/// `open` is the WAL as the caller's connection has it open, if it does
/// (`cwal.OpenWal`). The WAL in use is the one the header's layout names
/// (`-wal` for a plain header), so that one is renamed over a stale other
/// name, never the reverse.
pub fn protect(path: []const u8, open: ?cwal.OpenWal) Error!void {
    const state = try inspect(path);
    try requireNoFrames(state);
    var wal_buf: [max_path]u8 = undefined;
    var hidden_buf: [max_path]u8 = undefined;
    const wal = try walPath(&wal_buf, path, false);
    const hidden = try walPath(&hidden_buf, path, true);
    if (state.wal_size != null) {
        try syncWals(state, wal, hidden);
        if (state.protected and state.hidden_size != null) {
            unlink(wal) catch |err| return cwal.ioOrBusy(err);
        } else try renameWal(wal, hidden, open, true);
        try syncParent(path);
    }
    if (!state.protected) try writeVersions(path, protected_version);
}

/// Switch `path` back to the plain layout: the WALs are synced, bytes
/// 18/19 are set to 2, then the hidden WAL is renamed to `-wal`. The
/// reverse order of `protect`, so that every state between the two
/// transitions has an empty hidden WAL beside a plain header.
/// Idempotent; `ProtocolViolation` if a WAL holds frames. As in `protect`,
/// the WAL in use (the hidden one for a protected header) replaces a stale
/// other name.
///
/// The WALs are synced before the header (#527): a TRUNCATE checkpoint
/// truncates a WAL without syncing it, and a header made plain before the
/// truncation is durable could, after a power loss, sit beside a hidden
/// WAL whose checkpointed frames came back. A plain header names `-wal`,
/// so nothing would checkpoint them again, and the next `unprotect`
/// refuses them. With a protected header they are the WAL in use, which
/// the next checkpoint empties.
pub fn unprotect(path: []const u8, open: ?cwal.OpenWal) Error!void {
    const state = try inspect(path);
    try requireNoFrames(state);
    var wal_buf: [max_path]u8 = undefined;
    var hidden_buf: [max_path]u8 = undefined;
    const wal = try walPath(&wal_buf, path, false);
    const hidden = try walPath(&hidden_buf, path, true);
    // Test mutation: the header first, as before #527.
    const header_first = cwal.hooks and cwal.fault.mutated("unprotect-header-first");
    if (state.protected and header_first) try writeVersions(path, wal_version);
    if (state.hidden_size != null) try syncWals(state, wal, hidden);
    if (state.protected and !header_first) try writeVersions(path, wal_version);
    if (state.hidden_size != null) {
        if (state.protected or state.wal_size == null) {
            try renameWal(hidden, wal, open, false);
        } else unlink(hidden) catch |err| return cwal.ioOrBusy(err);
        try syncParent(path);
    }
}

/// Rename a WAL with no frame, `protected` saying which layout `to` is of.
/// The connection's own file is closed meanwhile, and opened again by the
/// name the WAL then has.
fn renameWal(from: [:0]const u8, to: [:0]const u8, open: ?cwal.OpenWal, protected: bool) Error!void {
    if (open) |w| w.close();
    cwal.test_delay.hit("protect-wal-closed");
    const renamed = rename(from, to);
    if (open) |w| try w.reopen(if (renamed) |_| protected else |_| !protected);
    renamed catch |err| return cwal.ioOrBusy(err);
}

/// Sync each WAL of `state` before its rename or unlink: a TRUNCATE
/// checkpoint truncates a WAL without syncing it, and a crash must not
/// keep the new name while it loses the truncation, bringing checkpointed
/// frames back under it (#369 A2).
fn syncWals(state: State, wal: [:0]const u8, hidden: [:0]const u8) Error!void {
    // Test mutation: the WAL is renamed unsynced, as before #369 A2.
    if (cwal.hooks and cwal.fault.mutated("protect-no-wal-sync")) return;
    if (state.wal_size != null) try syncFile(wal);
    if (state.hidden_size != null) try syncFile(hidden);
}

/// Sync the file at `path`: a fault event, an injectable failure and the
/// power-loss model's sync in test builds.
fn syncFile(path: [:0]const u8) Error!void {
    // Windows syncs only a file opened for writing.
    const fd = os.open(path, .{ .access = .read_write }) catch return error.Io;
    defer os.close(fd);
    if (cwal.hooks) {
        if (cwal.raw_file.failStep("raw-file-sync")) {
            cwal.raw_file.syncFailed(path);
            return error.Io;
        }
        cwal.raw_file.syncing(path);
    }
    os.sync(fd, .full) catch return error.Io;
    if (cwal.hooks) cwal.raw_file.synced(path);
}

/// Sync the database file at `path`, through `DbFile`. `Io` if this process
/// cannot write it: Windows syncs only a file opened for writing.
pub fn syncDatabaseFile(path: [:0]const u8) Error!void {
    const f = try DbFile.open(path, true) orelse return error.Io;
    defer f.close();
    if (cwal.hooks) {
        if (cwal.raw_file.failStep("live-sync")) {
            cwal.raw_file.syncFailed(path);
            return error.Io;
        }
        cwal.raw_file.syncing(path);
    }
    try f.sync();
    if (cwal.hooks) cwal.raw_file.synced(path);
}

/// Whether the hidden WAL of `path` holds a frame, the database file being
/// there or not.
pub fn leftFrames(path: []const u8) Error!bool {
    var buf: [max_path]u8 = undefined;
    return (try sizeOf(try walPath(&buf, path, true)) orelse 0) > wal_header_size;
}

/// A WAL with no frame: absent, empty, or a header only.
fn requireNoFrames(state: State) Error!void {
    if ((state.wal_size orelse 0) > wal_header_size) return error.ProtocolViolation;
    if ((state.hidden_size orelse 0) > wal_header_size) return error.ProtocolViolation;
}

/// Overwrite bytes 18/19 of `path`'s database file with `value`, synced.
/// Through `DbFile`: the handle that runs the transition has the file open.
fn writeVersions(path: []const u8, value: u8) Error!void {
    var buf: [max_path]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return error.Io;
    const f = try DbFile.open(path, true) orelse return error.Io;
    defer f.close();
    const bytes = [version_len]u8{ value, value };
    // Test builds: a fault event and an injectable failure at the write and
    // at the sync; the power-loss model holds the write until the sync.
    var held = false;
    if (cwal.hooks) {
        if (cwal.raw_file.failStep("raw-file-write")) {
            cwal.raw_file.writeFailed(z, version_offset, &bytes);
            return error.Io;
        }
        held = cwal.raw_file.held(z, version_offset, &bytes);
    }
    if (!held) try f.write(&bytes, version_offset);
    if (cwal.hooks) {
        if (cwal.raw_file.failStep("raw-file-sync")) {
            cwal.raw_file.syncFailed(z);
            return error.Io;
        }
        cwal.raw_file.syncing(z);
    }
    try f.sync();
    if (cwal.hooks) cwal.raw_file.synced(z);
}

fn sizeOf(path: [:0]const u8) Error!?i64 {
    const fd = os.open(path, .{}) catch |err| return if (err == error.NotFound) null else error.Io;
    defer os.close(fd);
    return os.fileSize(fd) orelse error.Io;
}

/// Sync the directory that holds `path`.
pub fn syncParent(path: []const u8) Error!void {
    var buf: [max_path]u8 = undefined;
    const dir: [:0]const u8 = if (os.lastSeparator(path)) |slash|
        (std.fmt.bufPrintSentinel(&buf, "{s}", .{if (slash == 0) "/" else path[0..slash]}, 0) catch return error.Io)
    else
        ".";
    const fd = os.openDir(dir) catch return error.Io;
    defer os.close(fd);
    if (cwal.hooks and cwal.raw_file.failStep("raw-dir-sync")) return error.Io;
    os.sync(fd, .full) catch return error.Io;
    if (cwal.hooks) cwal.raw_file.dirSynced(dir);
}

/// Slots that may have an archive in `<main>-repl` (`repl_state.max_members`).
const archive_slots = 31;

/// The source history's segments (repl_history.zig): `segment-` and 20
/// digits.
const segment_prefix = "segment-";
const segment_digits = 20;

/// The producer's lease file (repl_source.zig `producer_lease_name`).
const producer_lease_name = "producer";

/// Remove the replication state directory `<main>-repl` and the state file,
/// archives, segments and producer lease file in it, then sync its parent. Nothing to do when it
/// is absent. Any other entry in it fails with `ProtocolViolation`, leaving
/// it in place.
pub fn removeStateDir(main_path: []const u8, dir_suffix: []const u8, file_name: []const u8) Error!void {
    var dir_buf: [max_path]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}{s}", .{ main_path, dir_suffix }, 0) catch return error.Io;
    var file_buf: [max_path]u8 = undefined;
    const file = std.fmt.bufPrintSentinel(&file_buf, "{s}/{s}", .{ dir, file_name }, 0) catch return error.Io;
    unlink(file) catch |err| if (err != error.NotFound) return cwal.ioOrBusy(err);
    // The state file of a creation a crash interrupted (repl_state.zig
    // `File.create`).
    const new_file = std.fmt.bufPrintSentinel(&file_buf, "{s}/{s}.new", .{ dir, file_name }, 0) catch return error.Io;
    unlink(new_file) catch |err| if (err != error.NotFound) return cwal.ioOrBusy(err);
    // The source history's archives (repl_source.zig): `archive-<slot>`,
    // and `archive-<slot>.new` while one is being created.
    for (0..archive_slots) |slot| {
        inline for (.{ "", ".new" }) |suffix| {
            const archive = std.fmt.bufPrintSentinel(&file_buf, "{s}/archive-{d}" ++ suffix, .{ dir, slot }, 0) catch return error.Io;
            unlink(archive) catch |err| if (err != error.NotFound) return cwal.ioOrBusy(err);
        }
    }
    try removeSegments(dir);
    const lease = std.fmt.bufPrintSentinel(&file_buf, "{s}/" ++ producer_lease_name, .{dir}, 0) catch return error.Io;
    unlink(lease) catch |err| if (err != error.NotFound) return cwal.ioOrBusy(err);
    rmdir(dir) catch |err| return switch (err) {
        error.NotFound => {},
        error.NotEmpty, error.Exists => error.ProtocolViolation,
        else => cwal.ioOrBusy(err),
    };
    try syncParent(main_path);
}

/// Remove every history segment in `dir` (a disable, or a re-mint's old
/// history).
pub fn removeSegments(dir: [:0]const u8) Error!void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var handle = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return error.Io,
    };
    defer handle.close(io);
    var iterator = handle.iterate();
    var buf: [max_path]u8 = undefined;
    while (iterator.next(io) catch return error.Io) |entry| {
        const name = entry.name;
        if (name.len != segment_prefix.len + segment_digits or !std.mem.startsWith(u8, name, segment_prefix)) continue;
        _ = std.fmt.parseUnsigned(u64, name[segment_prefix.len..], 10) catch continue;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, name }, 0) catch return error.Io;
        unlink(path) catch |err| if (err != error.NotFound) return cwal.ioOrBusy(err);
    }
}

/// Whether `<main>-repl` exists.
pub fn stateDirExists(main_path: []const u8, dir_suffix: []const u8) Error!bool {
    var dir_buf: [max_path]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}{s}", .{ main_path, dir_suffix }, 0) catch return error.Io;
    const fd = os.openDir(dir) catch |err| return if (err == error.NotFound) false else error.Io;
    os.close(fd);
    return true;
}

/// Entry changes, through CWAL's fault model in test builds (#369 A2:
/// fault events, injected failures, the power-loss model's volatile
/// directory entries).
fn rename(from: [:0]const u8, to: [:0]const u8) os.Error!void {
    return if (cwal.hooks) cwal.raw_file.rename(from, to) else os.rename(from, to);
}

fn unlink(path: [:0]const u8) os.Error!void {
    return if (cwal.hooks) cwal.raw_file.unlink(path) else os.unlink(path);
}

fn rmdir(dir: [:0]const u8) os.Error!void {
    return if (cwal.hooks) cwal.raw_file.rmdir(dir) else os.rmdir(dir);
}
