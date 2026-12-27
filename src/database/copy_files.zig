//! The files of a copy (`Database.backupTo`, `Database.compactTo`), a new
//! database (`Database.create`) or a converted one: main, and one file per
//! bound store when a copy keeps its stores in files. A new store file
//! (`createObjectStore` and its like) is a main without stores here.
//! Each is written as `<final name>.<random hex>.unfinished` and gets its
//! final name once the whole copy is complete, so a file at a final name is
//! never part of a stopped copy (#675). Zova opens no main file of the
//! unfinished name, whose bindings may still name the original's stores.
//!
//! The browser cannot rename a file. Its package copies to a name of its
//! own and publishes that file itself, so there a copy is written under the
//! name the caller gave.

const std = @import("std");
const builtin = @import("builtin");
const bound_stores = @import("bound_stores.zig");
const cwal_set = @import("cwal_set.zig");
const filesystem = @import("filesystem.zig");
const node_state = @import("../cwal/node_state.zig");
const paths = @import("paths.zig");
const publication = @import("migration_publication.zig");
const repl_state = @import("../cwal/repl_state.zig");
const Schema = @import("../store_schema.zig").Schema;
const sidecar = @import("../replication_sidecar.zig");
const sqlite = @import("../sqlite.zig");
const Error = @import("types.zig").Error;
const max_bound_store_slot = @import("types.zig").max_bound_store_slot;

const allocator = std.heap.c_allocator;
const io = paths.defaultIo;

pub const File = struct {
    final: [:0]u8,
    /// Where the file is until `CopyFiles.publish` renames it.
    unfinished: [:0]u8,
    published: bool = false,
    use: Use,
    /// Which store this is, unset for main. The name is part of `final`.
    kind: bound_stores.StoreKind = undefined,
    name: []const u8 = "",

    /// Fails with `DestinationExists` when a file has the final name, or a
    /// deleted database left something there that `use` refuses. Writes
    /// nothing. Takes `final`, also when it fails.
    fn init(final: [:0]u8, use: Use) Error!File {
        errdefer allocator.free(final);
        try paths.ensureDestinationZovaPathAvailable(final);
        if (paths.wasm_opfs) return .{ .final = final, .unfinished = allocator.dupeSentinel(u8, final, 0) catch return error.OutOfMemory, .use = use };
        try refuseLeft(final, use);
        var random: [8]u8 = undefined;
        sqlite.c.sqlite3_randomness(random.len, &random);
        return .{ .final = final, .unfinished = std.fmt.allocPrintSentinel(allocator, "{s}.{x}" ++ paths.unfinished_suffix, .{ unfinishedStem(final), &random }, 0) catch return error.OutOfMemory, .use = use };
    }

    fn create(self: *const File) Error!void {
        if (paths.wasm_opfs) return;
        var file = std.Io.Dir.cwd().createFile(io(), self.unfinished, .{ .exclusive = true }) catch return error.CantOpen;
        file.close(io());
    }

    /// Create a second file for the same final name, to write another
    /// version of this one into.
    pub fn sibling(self: *const File) Error!File {
        var file: File = try .init(allocator.dupeSentinel(u8, self.final, 0) catch return error.OutOfMemory, self.use);
        errdefer file.deinit();
        try file.create();
        return file;
    }

    fn publish(self: *File) Error!void {
        if (!paths.wasm_opfs) {
            // Every connection to the file is closed, so its WAL is empty or
            // gone. A WAL with pages would stay behind under the old name.
            if (!publication.removeSidecars(self.unfinished, true)) return error.CantOpen;
            try refuseLeft(self.final, self.use);
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const left = self.use.deletesLeftWal() and try leftWal(self.final, &buffer) != null;
            try if (left) replaceLeftWal(self.unfinished, self.final) else renameNew(self.unfinished, self.final);
        }
        self.published = true;
    }

    pub fn remove(self: *const File) void {
        if (self.published or paths.wasm_opfs) return paths.deleteDestinationFile(self.final);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        for ([_][]const u8{ "-wal", "-shm", "-journal", "" }) |suffix| {
            const path = std.fmt.bufPrint(&buffer, "{s}{s}", .{ self.unfinished, suffix }) catch continue;
            std.Io.Dir.cwd().deleteFile(io(), path) catch {};
        }
    }

    pub fn deinit(self: *File) void {
        allocator.free(self.final);
        allocator.free(self.unfinished);
    }
};

pub const CopyFiles = struct {
    main: File,
    stores: [max_bound_store_slot]File = undefined,
    count: usize = 0,
    complete: bool = false,

    /// Check the name of a copy at `path`. `create` makes the files.
    pub fn init(path: [:0]const u8, use: Use) Error!CopyFiles {
        return .{ .main = try .init(allocator.dupeSentinel(u8, path, 0) catch return error.OutOfMemory, use) };
    }

    /// Delete every file of a copy that did not complete.
    pub fn deinit(self: *CopyFiles) void {
        if (!self.complete) self.main.remove();
        self.main.deinit();
        self.dropStores();
    }

    fn dropStores(self: *CopyFiles) void {
        for (self.stores[0..self.count]) |*store| {
            if (!self.complete) store.remove();
            store.deinit();
        }
        self.count = 0;
    }

    /// Create the unfinished files, once every final name is checked.
    pub fn create(self: *CopyFiles) Error!void {
        try self.main.create();
        for (self.stores[0..self.count]) |*store| try store.create();
    }

    /// Take `file`, a `File.sibling` of main, as main's file. Main's `final`
    /// stays: every store's `use` points into it (#756).
    pub fn replaceMain(self: *CopyFiles, file: File) void {
        self.main.remove();
        allocator.free(self.main.unfinished);
        self.main.unfinished = file.unfinished;
        allocator.free(file.final);
    }

    /// Start again without any file. `create` comes next.
    pub fn restart(self: *CopyFiles) void {
        self.dropStores();
        paths.deleteDestinationFile(self.main.unfinished);
    }

    /// Add one bound store and check its final name (`storePath`).
    pub fn addStore(self: *CopyFiles, kind: bound_stores.StoreKind, name: []const u8) Error!void {
        const store = &self.stores[self.count];
        store.* = try .init(try storePath(allocator, self.main.final, kind, name), .{ .copied_store = self.main.final });
        store.kind = kind;
        store.name = store.final[store.final.len - ".zova".len - name.len ..][0..name.len];
        self.count += 1;
    }

    /// Record in the copied main where its copied stores are, or will be.
    pub fn setStorePaths(self: *const CopyFiles, comptime which: enum { unfinished, final }) Error!void {
        if (self.count == 0) return;
        var main = try sqlite.Database.open(self.main.unfinished);
        defer main.deinit();
        try cwal_set.stopTriggers(&main);
        try main.begin();
        {
            var update = try main.prepare("update main._zova_bound_stores set path = ?1 where role = ?2 and name = ?3");
            defer update.deinit();
            for (self.stores[0..self.count]) |*store| {
                try update.bindTextBorrowed(1, @field(store, @tagName(which)));
                try update.bindTextBorrowed(2, store.kind.role());
                try update.bindTextBorrowed(3, store.name);
                try update.expectDone();
                try update.reset();
            }
        }
        try main.commit();
    }

    /// Make the complete copy a CWAL set of its own, like every native
    /// database (#687). The browser has no CWAL.
    pub fn enableCwal(self: *const CopyFiles) Error!void {
        if (comptime !cwal_set.available) return;
        var schemas: [max_bound_store_slot]Schema = undefined;
        var stores: [max_bound_store_slot]cwal_set.StagedStore = undefined;
        for (self.stores[0..self.count], schemas[0..self.count], stores[0..self.count]) |*file, *schema, *store| {
            schema.* = file.kind.schema(file.name, 0);
            store.* = .{ .path = file.unfinished, .schema = schema.sqliteName() };
        }
        try cwal_set.enableStaged(self.main.unfinished, stores[0..self.count]);
    }

    /// Give every file its final name: the stores, then main, which is the
    /// copy's commit. No file is replaced: when another one took a name
    /// meanwhile, this fails with `DestinationExists` and `deinit` removes
    /// the files already renamed.
    pub fn publish(self: *CopyFiles) Error!void {
        for (self.stores[0..self.count]) |*store| {
            try store.publish();
            cwal_set.hit("copy-store-renamed");
        }
        // The stores' names are on disk before main's is.
        if (self.count != 0) syncDirectoryOf(self.main.final);
        try self.main.publish();
        self.complete = true;
        syncDirectoryOf(self.main.final);
        cwal_set.hit("copy-main-renamed");
    }
};

/// The file of a copied store, `<main's stem>.<kind>s.<name>.zova`.
pub fn storePath(gpa: std.mem.Allocator, main_path: []const u8, kind: bound_stores.StoreKind, name: []const u8) Error![:0]u8 {
    const stem = main_path[0 .. main_path.len - ".zova".len];
    return std.fmt.allocPrintSentinel(gpa, "{s}.{t}s.{s}.zova", .{ stem, kind, name }, 0) catch error.OutOfMemory;
}

/// What a file is for, which decides what a deleted database may have left
/// at its final name. All but the copies delete a WAL or journal, as
/// SQLite does with one beside an empty database file.
pub const Use = union(enum) {
    copy,
    /// The final name of the copy's main.
    copied_store: []const u8,
    convert,
    create,
    /// A store that no database lists yet. It goes beside everything: the
    /// bind checks what a deleted store left there.
    create_store,

    fn deletesLeftWal(self: Use) bool {
        return self == .convert or self == .create or self == .create_store;
    }
};

/// What `CopyFiles` checks before it writes a copy whose main file or store
/// file gets the name `final`; `main` is the copy's main for a store of it,
/// null for main itself.
pub fn checkName(final: [:0]const u8, main: ?[]const u8) Error!void {
    try paths.ensureDestinationZovaPathAvailable(final);
    if (!paths.wasm_opfs) try refuseLeft(final, if (main) |path| .{ .copied_store = path } else .copy);
}

/// Fails with `DestinationExists` when a deleted database left something at
/// `final` that `use` does not go beside.
fn refuseLeft(final: []const u8, use: Use) Error!void {
    if (!use.deletesLeftWal()) try refuseLeftWal(final);
    try refuseLeftCommits(final, use);
}

/// `final`, cut so that the unfinished name and its WAL's fit where the
/// final name does.
fn unfinishedStem(final: []const u8) []const u8 {
    const added = ".0123456789abcdef".len + paths.unfinished_suffix.len + "-journal".len;
    const windows = builtin.os.tag == .windows;
    const start = final.len - std.fs.path.basename(final).len;
    // A name can have 255 bytes; on Windows a whole path 259 characters.
    const longest = if (windows) 259 -| added else start + 255 - added;
    if (final.len <= longest) return final;
    var end = @max(longest, start);
    // Not inside a character.
    while (end > start and final[end] & 0xc0 == 0x80) end -= 1;
    return final[0..end];
}

/// Give `from` the name `to`, where a deleted database left a WAL or
/// journal. Taking the name first keeps another program from creating a
/// database there whose WAL this would delete. A crash can leave the empty
/// file.
fn replaceLeftWal(from: [:0]const u8, to: [:0]const u8) Error!void {
    try paths.reserveDestinationZovaFile(to);
    errdefer paths.deleteDestinationFile(to);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "-wal", "-journal" }) |suffix| {
        const path = std.fmt.bufPrint(&buffer, "{s}{s}", .{ to, suffix }) catch return error.CantOpen;
        std.Io.Dir.cwd().deleteFile(io(), path) catch |err| if (err != error.FileNotFound) return error.CantOpen;
    }
    const cwd = std.Io.Dir.cwd();
    cwd.rename(from, cwd, to, io()) catch return error.CantOpen;
}

/// SQLite would replay the WAL or journal of a deleted database into a copy
/// that takes its name.
fn refuseLeftWal(final: []const u8) Error!void {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try leftWal(final, &buffer) orelse return;
    filesystem.setDetail(error.DestinationExists, "{s} holds pages of a database that was at {s}; delete it, or copy to another name", .{ path, final });
    return error.DestinationExists;
}

/// The WAL or journal with pages at `final`, or null.
fn leftWal(final: []const u8, buffer: []u8) Error!?[]const u8 {
    for ([_][]const u8{ "-wal", "-journal" }) |suffix| {
        const path = std.fmt.bufPrint(buffer, "{s}{s}", .{ final, suffix }) catch return error.CantOpen;
        const stat = std.Io.Dir.cwd().statFile(io(), path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return error.CantOpen,
        };
        if (stat.size != 0) return path;
    }
    return null;
}

/// Fails with `DestinationExists` when a deleted database left prepared
/// transactions, a replication WAL with commits or its replication state at
/// `final` (#687), which Zova never deletes. Beside the prepares no writable
/// open accepts a main file, and beside the state not every open does; a
/// store's are never read. Beside the WAL replication cannot be enabled
/// (#705). A directory without a live prepare, or a WAL without a frame,
/// does not count. Writes nothing.
///
/// `create` is refused where the new database would not open, or where its
/// first open would delete the archives of the old one (#740). It goes beside
/// a replication WAL, and beside a `-node`, which that open renews, but not
/// beside both: the open would take the new main for a protected file of an
/// interrupted enable.
///
/// A copied store fails as well beside a `-cwal-own` that names another
/// database: its new marker would look like one that this database's bind
/// put back (`Conn.markerReset`), and no open accepts the copy. The record of
/// a set that had the copy's own names stays, and so does any beside main.
fn refuseLeftCommits(final: []const u8, use: Use) Error!void {
    if (comptime !cwal_set.available) return;
    if (use == .create_store) return;
    const prepared = if (use == .copied_store) 0 else cwal_set.leftPrepares(final) catch |err| {
        filesystem.setDetail(err, "{s}-prep cannot be read, so Zova cannot tell whether it holds prepared transactions; delete it, or use another name", .{final});
        return err;
    };
    if (prepared != 0) {
        filesystem.setDetail(error.DestinationExists, "{s}-prep holds {d} prepared transaction(s) of a database that was at {s}; delete it, or use another name", .{ final, prepared, final });
        return error.DestinationExists;
    }
    if (use != .create and try cwal_set.leftReplicationWal(final)) {
        filesystem.setDetail(error.DestinationExists, "{s}" ++ cwal_set.hidden_wal_suffix ++ " holds commits of a replicating database that was at {s}; delete it, or use another name", .{ final, final });
        return error.DestinationExists;
    }
    const own_main = switch (use) {
        .copied_store => |main| main,
        else => return refuseLeftReplication(final, use == .create),
    };
    var buffer: [cwal_set.owner_record_len]u8 = undefined;
    const owner = (try cwal_set.leftOwner(final, own_main, &buffer)) orelse return;
    filesystem.setDetail(error.DestinationExists, "{s}-cwal-own says that a store at {s} belonged to {s}; delete it, or use another name", .{ final, final, owner });
    return error.DestinationExists;
}

/// The part of `refuseLeftCommits` for the state of a replicating database or
/// a standby (`create`: only the part it does not go beside). The message
/// names everything there is.
fn refuseLeftReplication(final: []const u8, create: bool) Error!void {
    const wal = create and try cwal_set.leftReplicationWal(final);
    var names: [4 * std.Io.Dir.max_path_bytes]u8 = undefined;
    var len: usize = 0;
    var found: [4]bool = @splat(false);
    for ([_][]const u8{ sidecar.dir_suffix, repl_state.dir_suffix, node_state.suffix, cwal_set.hidden_wal_suffix }, &found, 0..) |suffix, *there, i| {
        if (i == 3 and !wal) break;
        const start = if (len == 0) 0 else len + 2;
        if (len != 0) names[len..][0..2].* = ", ".*;
        const path = std.fmt.bufPrint(names[start..], "{s}{s}", .{ final, suffix }) catch return error.CantOpen;
        std.Io.Dir.cwd().access(io(), path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return error.CantOpen,
        };
        len = start + path.len;
        there.* = true;
    }
    const standby, const repl, const node, _ = found;
    if (len == 0 or create and !standby and !repl and !(node and wal)) return;
    filesystem.setDetail(error.DestinationExists, "{s} left by a replicating database or standby that was at {s}; delete what it left, or use another name", .{ names[0..len], final });
    return error.DestinationExists;
}

/// Rename `from` to `to`, which must not exist.
fn renameNew(from: [:0]const u8, to: [:0]const u8) Error!void {
    const cwd = std.Io.Dir.cwd();
    if (builtin.os.tag == .linux) {
        // Not `renamePreserve`: it takes the EINVAL of a filesystem that
        // cannot do this for a bug of the caller.
        const linux = std.os.linux;
        while (true) switch (linux.errno(linux.renameat2(linux.AT.FDCWD, from, linux.AT.FDCWD, to, .{ .NOREPLACE = true }))) {
            .SUCCESS => return,
            .INTR => continue,
            .EXIST => return error.DestinationExists,
            .INVAL, .NOSYS, .OPNOTSUPP => break,
            else => return error.CantOpen,
        };
    } else {
        // Windows: a virus scanner or indexer can hold a new file open.
        var tries: usize = if (builtin.os.tag == .windows) 20 else 1;
        while (true) {
            tries -= 1;
            cwd.renamePreserve(from, cwd, to, io()) catch |err| switch (err) {
                error.PathAlreadyExists => return error.DestinationExists,
                error.OperationUnsupported => break,
                else => {
                    if (tries == 0) return error.CantOpen;
                    _ = sqlite.c.sqlite3_sleep(50);
                    continue;
                },
            };
            return;
        }
    }
    // The filesystem cannot rename without replacing.
    if (publication.hardLink(from, to)) |_| {
        cwd.deleteFile(io(), from) catch {};
        return;
    } else |err| if (err == error.DestinationExists) return err;
    // Nor can it link. Take the name with an empty file, then replace that.
    try paths.reserveDestinationZovaFile(to);
    cwd.rename(from, cwd, to, io()) catch {
        paths.deleteDestinationFile(to);
        return error.CantOpen;
    };
}

/// Best effort: the renames are complete without it, but a power loss could
/// undo them in any order.
fn syncDirectoryOf(path: []const u8) void {
    if (paths.wasm_opfs or builtin.os.tag == .windows) return;
    var dir = std.Io.Dir.cwd().openDir(io(), std.fs.path.dirname(path) orelse ".", .{ .iterate = true }) catch return;
    defer dir.close(io());
    _ = std.c.fsync(dir.handle);
}
