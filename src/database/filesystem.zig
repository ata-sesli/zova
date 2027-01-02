//! Where a Zova file may live (#296, D10): on a local writable filesystem,
//! read-only on read-only media or in a read-only directory, and never on a
//! network filesystem, whose locks and shared mappings are not coherent
//! across hosts. Nothing falls
//! back to a rollback journal. On Windows CWAL needs more of its place
//! (`requireCwal`, #304).
//!
//! `classify` runs on main's directory at create and open, on a store's
//! directory at bind, store creation and split, and on the destination's
//! directory at migrate.

const std = @import("std");
const builtin = @import("builtin");
const Error = @import("types.zig").Error;
const wasm_opfs = @import("paths.zig").wasm_opfs;
const emptied_file = @import("emptied_file.zig");
const sqlite = @import("../sqlite.zig");
const mapSqliteResultCode = @import("metadata.zig").mapSqliteResultCode;
const cwal_set = @import("cwal_set.zig");

pub const Location = union(enum) {
    /// A local filesystem this process can write in.
    local_writable,
    /// A read-only filesystem (a mounted image, a read-only bind mount, a
    /// CD): nothing can change the files.
    read_only_filesystem,
    /// A writable filesystem, in a directory this process cannot write in.
    /// Another user may still change the files.
    read_only_directory,
    /// A network filesystem; the payload names its type.
    network: []const u8,
};

/// Test builds only: the location `classify` reports instead of looking.
pub var test_override: if (builtin.is_test) ?Location else void = if (builtin.is_test) null else {};

/// Test builds only: the file, by the end of its path, that `classifyParent`
/// reports on a network share, whatever directory it is in.
pub var test_network_file: if (builtin.is_test) ?[]const u8 else void = if (builtin.is_test) null else {};

/// Classify the directory `dir_path` (`""` is the current directory).
/// Clears this thread's detail (`takeDetail`).
pub fn classify(dir_path: []const u8) Error!Location {
    detail = null;
    if (builtin.is_test) {
        if (test_override) |location| return location;
    }
    // The browser build has no host filesystem.
    if (wasm_opfs) return .local_writable;
    if (comptime builtin.os.tag == .windows) return windows.location(if (dir_path.len == 0) "." else dir_path);
    var buffer: [std.c.PATH_MAX]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&buffer, "{s}", .{if (dir_path.len == 0) "." else dir_path}, 0) catch return error.CantOpen;
    const info = try statDirectory(dir);
    if (info.network) |name| return .{ .network = name };
    if (info.read_only) return .read_only_filesystem;
    if (!canAccess(dir, .{ .write = true })) return .read_only_directory;
    return .local_writable;
}

/// Classify the directory holding the file `path`.
pub fn classifyParent(path: []const u8) Error!Location {
    if (builtin.is_test) if (test_network_file) |name| {
        if (std.mem.endsWith(u8, path, name)) return .{ .network = "nfs" };
    };
    return classify(std.fs.path.dirname(path) orelse "");
}

/// Refuse a new file at `path` unless its directory is local and writable:
/// `UnsupportedFilesystem` on a network filesystem, `ReadOnly` on read-only
/// media or in a read-only directory, each with a detail naming why.
pub fn requireWritableLocal(path: []const u8) Error!void {
    const dir = std.fs.path.dirname(path) orelse ".";
    switch (try classifyParent(path)) {
        .local_writable => {},
        .network => |name| return networkError(dir, name),
        .read_only_filesystem => {
            setDetail(error.ReadOnly, "{s} is on a read-only filesystem", .{dir});
            return error.ReadOnly;
        },
        .read_only_directory => {
            setDetail(error.ReadOnly, "the directory {s} is not writable", .{dir});
            return error.ReadOnly;
        },
    }
}

/// Refuse a set's store file at `path` on a network filesystem with
/// `UnsupportedFilesystem`, for a read-only open too.
pub fn refuseNetwork(path: []const u8) Error!void {
    switch (try classifyParent(path)) {
        .network => |name| return networkError(std.fs.path.dirname(path) orelse ".", name),
        else => {},
    }
}

pub const CwalRole = enum {
    main,
    store,

    /// Room for the longest name CWAL adds to the member's own: for main,
    /// the member gate of a store in a standby's sidecar directory.
    fn longestSuffix(role: CwalRole) usize {
        return switch (role) {
            .main => "-standby/members/31-18446744073709551615.zova-cwal-mgate".len,
            .store => "-cwal-mgate".len,
        };
    }
};

/// The longest path Windows takes without the `\\?\` prefix, which Zova
/// does not use (#304): `MAX_PATH` less the terminating zero.
const windows_path_max = 259;

/// The longest full path, in UTF-16 units, of a CWAL member on Windows.
pub fn cwalPathMax(role: CwalRole) usize {
    return windows_path_max - role.longestSuffix();
}

/// What `requireCwal` looks at.
pub const CwalPlace = struct {
    /// The file system's name, as Windows gives it.
    file_system: []const u8,
    /// The length of the member's full path in UTF-16 units.
    path_len: usize,
};

/// Test builds only: the place `requireCwal` checks instead of looking, on
/// every platform.
pub var test_cwal_place: if (builtin.is_test) ?CwalPlace else void = if (builtin.is_test) null else {};

/// Refuse a CWAL set member at `path` (the file need not exist) where
/// Windows cannot hold one (#304), each with a detail naming why:
///
/// - `UnsupportedFilesystem` on anything but NTFS, whose file ids tell a
///   member from its aliases;
/// - `CantOpen` if a name that CWAL or replication later puts beside the
///   file would be too long for Windows. So it fails here, not halfway
///   through a commit or an enable.
///
/// Nothing to check on other platforms.
pub fn requireCwal(path: []const u8, role: CwalRole) Error!void {
    var name: [64]u8 = undefined;
    const place: CwalPlace = place: {
        if (builtin.is_test) {
            if (test_cwal_place) |place| break :place place;
        }
        if (comptime builtin.os.tag != .windows) return;
        break :place try windows.cwalPlace(path, &name);
    };
    if (!std.ascii.eqlIgnoreCase(place.file_system, "NTFS")) {
        setDetail(error.UnsupportedFilesystem, "{s} is on {s}; a CWAL set on Windows needs NTFS", .{ path, place.file_system });
        return error.UnsupportedFilesystem;
    }
    if (place.path_len > cwalPathMax(role)) {
        setDetail(error.CantOpen, "the full path of {s} has {d} characters; on Windows a CWAL set's {s} file can have at most {d}", .{ path, place.path_len, @tagName(role), cwalPathMax(role) });
        return error.CantOpen;
    }
}

/// What the longest name that a set has beside a member adds to its name.
/// Those in a directory of their own are shorter.
const longest_beside = "-cwal-alive";

/// `requireCwal` for a member that the call makes, before it makes anything:
/// also `CantOpen`, with a detail, when the system cannot take the names of
/// the files beside it, as the set could not be opened then (#929). What
/// exists at `path` is left to the caller. Windows limits the whole path
/// instead, and the browser has its own names.
pub fn requireNewCwal(path: []const u8, role: CwalRole) Error!void {
    try requireCwal(path, role);
    if (wasm_opfs or comptime builtin.os.tag == .windows) return;
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const beside = std.fmt.bufPrint(&buffer, "{s}" ++ longest_beside, .{path}) catch return;
    // The limit is the file system's, so it is asked.
    std.Io.Dir.cwd().access(@import("paths.zig").defaultIo(), beside, .{}) catch |err| {
        if (err != error.NameTooLong or canAccess(path, .{})) return;
        const name = std.fs.path.basename(path);
        setDetail(error.CantOpen, "the name {s} has {d} bytes, which is too long: the files that Zova makes beside it need {d} more, and most systems take 255 in all; nothing was written; use a shorter name", .{ name, name.len, longest_beside.len });
        return error.CantOpen;
    };
}

/// `UnsupportedFilesystem`, with a detail naming `dir` and its filesystem
/// type.
pub fn networkError(dir: []const u8, name: []const u8) Error {
    setDetail(error.UnsupportedFilesystem, "{s} is on {s}; Zova databases need a local filesystem", .{ dir, name });
    return error.UnsupportedFilesystem;
}

/// `Busy`: the call can't begin beside a write that runs outside a
/// transaction on the same handle. SQLite would let it begin but not commit,
/// and its rollback would undo the running write, whose remaining steps still
/// return rows as if they were saved (#662, #685, #772).
pub fn writeRunning() error{Busy} {
    setDetail(error.Busy, "a write is still running on this handle; read all its rows, or reset it, then try again", .{});
    return error.Busy;
}

/// The error of a write, or of a begin or end, in an SQL function that a
/// running write on the same handle calls (#844, #857).
pub const write_calls_this = "an SQL function cannot write, begin or end a transaction while a write that calls it is running";

pub fn writeCallsThis() error{Misuse} {
    setDetail(error.Misuse, write_calls_this ++ "; do it after that write has ended", .{});
    return error.Misuse;
}

/// The error of a savepoint in an SQL function that a query on the same handle
/// calls outside a transaction (#878).
pub const query_calls_this = "an SQL function cannot start a savepoint while a query that calls it is running outside a transaction";

pub fn queryCallsThis() error{Misuse} {
    setDetail(error.Misuse, query_calls_this ++ "; begin the transaction before the query, or use withSavepoint", .{});
    return error.Misuse;
}

/// Detail for this thread's last refusal here, and the error it goes with.
threadlocal var detail: ?anyerror = null;
threadlocal var detail_buffer: [1200]u8 = undefined;
threadlocal var detail_len: usize = 0;

pub fn setDetail(err: anyerror, comptime format: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(&detail_buffer, "zova: " ++ format, args) catch {
        detail = null;
        return;
    };
    detail_len = text.len;
    detail = err;
}

/// Put `now` in place of `was` in the last refusal's detail, if it has that.
pub fn correctDetail(was: []const u8, now: []const u8) void {
    if (detail == null) return;
    const at = std.mem.indexOf(u8, detail_buffer[0..detail_len], was) orelse return;
    const len = detail_len - was.len + now.len;
    if (len > detail_buffer.len) {
        detail = null;
        return;
    }
    const rest = detail_buffer[at + was.len .. detail_len];
    @memmove(detail_buffer[at + now.len ..][0..rest.len], rest);
    @memcpy(detail_buffer[at..][0..now.len], now);
    detail_len = len;
}

/// Forget this thread's last refusal.
pub fn clearDetail() void {
    detail = null;
}

/// Whether this thread's last refusal was `err` and has a detail.
pub fn hasDetail(err: anyerror) bool {
    return (detail orelse return false) == err;
}

/// The detail of this thread's last refusal, if it was `err`. Clears it.
pub fn takeDetail(err: anyerror) ?[]const u8 {
    const recorded = detail orelse return null;
    detail = null;
    return if (recorded == err) detail_buffer[0..detail_len] else null;
}

/// This process can write `path`.
pub fn isWritable(path: []const u8) bool {
    if (wasm_opfs) return true;
    if (comptime builtin.os.tag == .windows) return windows.writable(path);
    return canAccess(path, .{ .write = true });
}

/// `path` exists and this process has `options` access to it.
pub fn canAccess(path: []const u8, options: std.Io.Dir.AccessOptions) bool {
    std.Io.Dir.cwd().access(@import("paths.zig").defaultIo(), path, options) catch return false;
    return true;
}

/// Fails with `err` when SQLite would delete the WAL or journal beside
/// `path`, because the file there is empty (emptied_file.zig).
pub fn refuseEmptied(path: []const u8, err: Error) Error!void {
    var buffer: [emptied_file.max_len]u8 = undefined;
    const found = emptied_file.sideFile(path, &buffer) catch |failed| {
        setDetail(failed, "the system did not say whether {s} is empty and has a WAL or journal beside it, which SQLite would then delete; nothing was changed; try again", .{path});
        return failed;
    };
    const side = found orelse return;
    setDetail(err, "{s} is empty, but {s} belongs to the database that was there and can hold its last commits; nothing was changed; put the database's own file back at {s} and leave {s} where it is", .{ path, side, path, side });
    return err;
}

/// Open the database at `path`, which must exist already. A file without
/// pages beside a WAL is `NotZovaDatabase` (`refuseEmptied`).
// badbox-ignore zig/existing-file-opened-unchecked: this is the check
pub fn openExisting(path: [:0]const u8, flags: sqlite.OpenFlags) Error!sqlite.Database {
    try refuseEmptied(path, error.NotZovaDatabase);
    if (cwal_set.readsPrivately(path)) return cwal_set.openThroughVfs(path, sqlite.c.SQLITE_OPEN_READONLY);
    return sqlite.Database.openWithFlags(path, flags);
}

/// Until `closeUnchanged`, or `keepWal` is taken back with `mayCheckpoint`,
/// closing `db` copies nothing from its WAL into the database file.
pub fn keepWal(db: *sqlite.Database) void {
    _ = sqlite.c.sqlite3_db_config(db.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
}

pub fn mayCheckpoint(db: *sqlite.Database) void {
    _ = sqlite.c.sqlite3_db_config(db.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 0), @as(?*c_int, null));
}

/// Close a connection that `keepWal` holds and that wrote nothing. With no
/// commit in the WAL, the close changes nothing in the database file and
/// removes the `-wal` and `-shm` that reading it made.
pub fn closeUnchanged(db: *sqlite.Database) void {
    const wal = std.mem.span(sqlite.c.sqlite3_filename_wal(sqlite.c.sqlite3_db_filename(db.handle, "main")));
    const io = @import("paths.zig").defaultIo();
    const empty = if (std.Io.Dir.cwd().statFile(io, wal, .{})) |stat| stat.size == 0 else |err| err == error.FileNotFound;
    if (empty) mayCheckpoint(db);
    db.deinit();
}

/// Attach the store at `path`, which must exist already, as `openExisting`.
// badbox-ignore zig/existing-file-opened-unchecked: this is the check
pub fn attachExisting(db: *sqlite.Database, path: []const u8, schema_name: []const u8) Error!void {
    try refuseEmptied(path, error.NotZovaDatabase);
    try db.attachDatabase(path, schema_name);
}

/// The `file:` URI that opens `path` with `immutable=1`: no lock, no
/// `-wal` or `-shm` read or created. Free it with `allocator`.
pub fn immutableUri(allocator: std.mem.Allocator, path: []const u8) Error![:0]u8 {
    // An `else` branch keeps `realpath` out of the browser build.
    return if (comptime opens_immutable) nativeImmutableUri(allocator, path) else error.CantOpen;
}

/// Whether this target can open a database immutable. The browser cannot.
pub const opens_immutable = !wasm_opfs;

fn nativeImmutableUri(allocator: std.mem.Allocator, path: []const u8) Error![:0]u8 {
    const on_windows = builtin.os.tag == .windows;
    var resolved_buffer: [if (on_windows) std.Io.Dir.max_path_bytes else std.c.PATH_MAX]u8 = undefined;
    const resolved: []const u8 = if (on_windows) resolved: {
        const len = std.Io.Dir.cwd().realPathFile(@import("paths.zig").defaultIo(), path, &resolved_buffer) catch return error.CantOpen;
        break :resolved resolved_buffer[0..len];
    } else resolved: {
        var path_buffer: [std.c.PATH_MAX]u8 = undefined;
        const path_z = std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{path}, 0) catch return error.CantOpen;
        break :resolved std.mem.span(std.c.realpath(path_z.ptr, &resolved_buffer) orelse return error.CantOpen);
    };
    var uri: std.ArrayList(u8) = .empty;
    errdefer uri.deinit(allocator);
    // `file:///C:/dir/name`: SQLite takes the drive from after the slash.
    try uri.appendSlice(allocator, if (on_windows) "file:///" else "file:");
    for (resolved) |byte| switch (byte) {
        '\\' => try uri.append(allocator, if (on_windows) '/' else byte),
        '%', '?', '#' => try uri.print(allocator, "%{X:0>2}", .{byte}),
        else => try uri.append(allocator, byte),
    };
    try uri.appendSlice(allocator, "?immutable=1");
    return uri.toOwnedSliceSentinel(allocator, 0);
}

/// Open `path` read-only with `immutable=1` (`immutableUri`).
pub fn openImmutable(path: [:0]const u8) Error!sqlite.Database {
    try refuseEmptied(path, error.NotZovaDatabase);
    const uri = try immutableUri(std.heap.c_allocator, path);
    defer std.heap.c_allocator.free(uri);
    if (cwal_set.readsPrivately(path)) return cwal_set.openThroughVfs(uri, sqlite.c.SQLITE_OPEN_READONLY | sqlite.c.SQLITE_OPEN_URI);
    var raw: ?*sqlite.c.sqlite3 = null;
    const rc = sqlite.c.sqlite3_open_v2(uri.ptr, &raw, sqlite.c.SQLITE_OPEN_READONLY | sqlite.c.SQLITE_OPEN_URI, null);
    if (rc != sqlite.c.SQLITE_OK) {
        if (raw) |handle| _ = sqlite.c.sqlite3_close(handle);
        return mapSqliteResultCode(rc);
    }
    return .{ .handle = raw.? };
}

const DirectoryInfo = struct { network: ?[]const u8 = null, read_only: bool = false };

fn statDirectory(dir: [:0]const u8) Error!DirectoryInfo {
    return switch (builtin.os.tag) {
        .linux => statLinux(dir),
        .macos => statDarwin(dir),
        else => .{},
    };
}

/// The kernel's 64-bit `struct statfs` (x86_64 and aarch64).
const LinuxStatfs = extern struct {
    f_type: i64,
    f_bsize: i64,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_namelen: i64,
    f_frsize: i64,
    f_flags: i64,
    f_spare: [4]i64,
};

/// `ST_RDONLY` in `statfs` `f_flags`.
const linux_st_rdonly = 1;

fn statLinux(dir: [:0]const u8) Error!DirectoryInfo {
    if (@sizeOf(usize) != 8) return .{};
    const linux = std.os.linux;
    var info: LinuxStatfs = undefined;
    const rc = linux.syscall2(.statfs, @intFromPtr(dir.ptr), @intFromPtr(&info));
    if (linux.errno(rc) != .SUCCESS) return error.CantOpen;
    return .{
        .network = linuxNetworkName(@bitCast(info.f_type)),
        .read_only = info.f_flags & linux_st_rdonly != 0,
    };
}

/// The network filesystem a Linux `statfs` `f_type` names, if any. FUSE
/// (which may be local or remote) and 9P (WSL's Windows drives) are not
/// detected.
pub fn linuxNetworkName(f_type: u64) ?[]const u8 {
    return switch (f_type & 0xffff_ffff) {
        0x6969 => "nfs",
        0x517B => "smb",
        0xFF534D42 => "cifs",
        0xFE534D42 => "smb2",
        0x5346414F, 0x6B414653 => "afs",
        0x00C36400 => "ceph",
        // LL_SUPER_MAGIC, lustre/include/uapi/linux/lustre/lustre_user.h.
        0x0BD00BD0 => "lustre",
        else => null,
    };
}

/// Darwin `struct statfs` (64-bit inode layout).
const DarwinStatfs = extern struct {
    f_bsize: u32,
    f_iosize: i32,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_owner: u32,
    f_type: u32,
    f_flags: u32,
    f_fssubtype: u32,
    f_fstypename: [16]u8,
    f_mntonname: [1024]u8,
    f_mntfromname: [1024]u8,
    f_flags_ext: u32,
    f_reserved: [7]u32,
};

const darwin_mnt_rdonly = 1;

fn statDarwin(dir: [:0]const u8) Error!DirectoryInfo {
    const symbol = if (builtin.cpu.arch == .x86_64) "statfs$INODE64" else "statfs";
    const statfs = @extern(*const fn ([*:0]const u8, *DarwinStatfs) callconv(.c) c_int, .{ .name = symbol });
    var info: DarwinStatfs = undefined;
    if (statfs(dir.ptr, &info) != 0) return error.CantOpen;
    return .{
        .network = darwinNetworkName(std.mem.sliceTo(&info.f_fstypename, 0)),
        .read_only = info.f_flags & darwin_mnt_rdonly != 0,
    };
}

/// The network filesystem a macOS `statfs` `f_fstypename` names, if any.
pub fn darwinNetworkName(name: []const u8) ?[]const u8 {
    inline for (.{ "nfs", "smbfs", "afpfs", "webdav" }) |network| {
        if (std.mem.eql(u8, name, network)) return network;
    }
    return null;
}

/// The questions Windows answers through a handle, so a junction, a
/// symbolic link, a mapped or substituted drive counts as what it leads to.
const windows = struct {
    const w = std.os.windows;

    extern "kernel32" fn CreateFileW([*:0]const u16, w.DWORD, w.DWORD, ?*w.SECURITY_ATTRIBUTES, w.DWORD, w.DWORD, ?w.HANDLE) callconv(.winapi) w.HANDLE;
    extern "kernel32" fn CloseHandle(w.HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn GetFinalPathNameByHandleW(w.HANDLE, [*]u16, w.DWORD, w.DWORD) callconv(.winapi) w.DWORD;
    extern "kernel32" fn GetFullPathNameW([*:0]const u16, w.DWORD, [*]u16, ?*?[*:0]u16) callconv(.winapi) w.DWORD;
    extern "kernel32" fn GetVolumeInformationByHandleW(w.HANDLE, ?[*]u16, w.DWORD, ?*w.DWORD, ?*w.DWORD, ?*w.DWORD, ?[*]u16, w.DWORD) callconv(.winapi) c_int;

    /// `FILE_WRITE_DATA` of a file, `FILE_ADD_FILE` of a directory.
    const write_data = 0x2;
    const read_attributes = 0x80;
    /// `FILE_READ_ONLY_VOLUME`.
    const read_only_volume = 0x80000;

    const WideBuf = [w.PATH_MAX_WIDE:0]u16;

    fn widen(path: []const u8, buf: *WideBuf) Error![:0]const u16 {
        // No path has more UTF-16 units than bytes.
        if (path.len > buf.len) return error.CantOpen;
        const len = std.unicode.wtf8ToWtf16Le(buf, path) catch return error.CantOpen;
        buf[len] = 0;
        return buf[0..len :0];
    }

    /// Open the file or directory `path` with `wanted` access, sharing
    /// everything, or say why not.
    fn open(path: []const u8, wanted: w.DWORD) error{ CantOpen, AccessDenied }!w.HANDLE {
        var buf: WideBuf = undefined;
        const wide = widen(path, &buf) catch return error.CantOpen;
        // Share read, write and delete; OPEN_EXISTING; BACKUP_SEMANTICS,
        // which a directory needs.
        const h = CreateFileW(wide.ptr, wanted, 0x7, null, 3, 0x02000000, null);
        if (h != w.INVALID_HANDLE_VALUE) return h;
        return if (w.GetLastError() == .ACCESS_DENIED) error.AccessDenied else error.CantOpen;
    }

    fn location(dir: []const u8) Error!Location {
        const h = open(dir, read_attributes) catch return error.CantOpen;
        defer _ = CloseHandle(h);
        var buf: WideBuf = undefined;
        if (finalPath(h, &buf)) |path| {
            if (std.mem.startsWith(u16, path, std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\UNC\\"))) return .{ .network = "a network share" };
        }
        var flags: w.DWORD = 0;
        if (GetVolumeInformationByHandleW(h, null, 0, null, null, &flags, null, 0) != 0 and flags & read_only_volume != 0) return .read_only_filesystem;
        return if (writable(dir)) .local_writable else .read_only_directory;
    }

    /// False only if the system denies it: a file that another process does
    /// not share stays writable, and the open that follows reports it.
    fn writable(path: []const u8) bool {
        const h = open(path, write_data) catch |err| return err != error.AccessDenied;
        _ = CloseHandle(h);
        return true;
    }

    /// The path a handle leads to, with the `\\?\` before it; null on a file
    /// system that does not tell.
    fn finalPath(h: w.HANDLE, buf: *WideBuf) ?[]const u16 {
        const len = GetFinalPathNameByHandleW(h, buf, buf.len, 0);
        return if (len == 0 or len >= buf.len) null else buf[0..len];
    }

    fn cwalPlace(path: []const u8, name_buffer: *[64]u8) Error!CwalPlace {
        const h = open(std.fs.path.dirname(path) orelse ".", read_attributes) catch return error.CantOpen;
        defer _ = CloseHandle(h);
        var name: [16:0]u16 = undefined;
        if (GetVolumeInformationByHandleW(h, null, 0, null, null, null, &name, name.len) == 0) return error.CantOpen;
        const name_len = std.unicode.wtf16LeToWtf8(name_buffer, std.mem.sliceTo(&name, 0));

        // CWAL and SQLite use the path as given, and CWAL also the one with
        // the directory's links resolved.
        var given_buf: WideBuf = undefined;
        var buf: WideBuf = undefined;
        const given = GetFullPathNameW((try widen(path, &given_buf)).ptr, buf.len, &buf, null);
        if (given == 0 or given >= buf.len) return error.CantOpen;
        var len: usize = given;
        if (finalPath(h, &buf)) |dir| {
            const base = try widen(std.fs.path.basename(path), &given_buf);
            len = @max(len, dir.len - "\\\\?\\".len + 1 + base.len);
        }
        return .{ .file_system = name_buffer[0..name_len], .path_len = len };
    }
};

test "classify names every network filesystem it refuses" {
    const linux_table = [_]struct { u64, ?[]const u8 }{
        .{ 0x6969, "nfs" },
        .{ 0x517B, "smb" },
        .{ 0xFF534D42, "cifs" },
        .{ 0xFE534D42, "smb2" },
        .{ 0x5346414F, "afs" },
        .{ 0x6B414653, "afs" },
        .{ 0x00C36400, "ceph" },
        .{ 0x0BD00BD0, "lustre" },
        // ext4, btrfs, xfs, tmpfs: local.
        .{ 0xEF53, null },
        .{ 0x9123683E, null },
        .{ 0x58465342, null },
        .{ 0x01021994, null },
        // FUSE and 9P: not detected.
        .{ 0x65735546, null },
        .{ 0x01021997, null },
    };
    for (linux_table) |row| {
        const got = linuxNetworkName(row[0]);
        if (row[1]) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expect(got == null);
    }
    // statfs's f_type is a signed long: CIFS's magic arrives sign-extended.
    try std.testing.expectEqualStrings("cifs", linuxNetworkName(@bitCast(@as(i64, @as(i32, @bitCast(@as(u32, 0xFF534D42)))))).?);

    for ([_][]const u8{ "nfs", "smbfs", "afpfs", "webdav" }) |name| try std.testing.expectEqualStrings(name, darwinNetworkName(name).?);
    for ([_][]const u8{ "apfs", "hfs", "msdos", "exfat", "macfuse", "nfsx" }) |name| try std.testing.expect(darwinNetworkName(name) == null);
}

test "requireWritableLocal refuses network and read-only locations with a detail" {
    defer test_override = null;
    test_override = .{ .network = "nfs" };
    try std.testing.expectError(error.UnsupportedFilesystem, requireWritableLocal("/mnt/share/a.zova"));
    try std.testing.expectEqualStrings("zova: /mnt/share is on nfs; Zova databases need a local filesystem", takeDetail(error.UnsupportedFilesystem).?);
    try std.testing.expect(takeDetail(error.UnsupportedFilesystem) == null);

    test_override = .read_only_filesystem;
    try std.testing.expectError(error.ReadOnly, requireWritableLocal("/media/cd/a.zova"));
    try std.testing.expect(takeDetail(error.Busy) == null);

    test_override = .local_writable;
    try requireWritableLocal("a.zova");
}

test "classify sees a local directory and a directory it cannot write" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.c.PATH_MAX]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const dir = buffer[0..len];
    try std.testing.expectEqual(Location.local_writable, try classify(dir));
    if (std.c.getuid() == 0) return;
    var path_buffer: [std.c.PATH_MAX]u8 = undefined;
    const dir_z = try std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{dir}, 0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(dir_z.ptr, 0o555));
    defer _ = std.c.chmod(dir_z.ptr, 0o755);
    try std.testing.expectEqual(Location.read_only_directory, try classify(dir));
}
