//! Repair the recorded paths of bound stores whose files were moved or
//! renamed (#629; notes/cwal-moved-store-file.md). `relocateStores` opens a
//! CWAL set with the new paths held in memory (`store_routing.Routing.moves`),
//! lets the normal recovery and identity checks run, saves the paths in one
//! commit to main, and closes.
//!
//! Before recovery changes a file, `verify` checks each file through its WAL
//! against main's binding row: a bind's `bound_set_id` can be in the WAL
//! only. Recovery then refuses to roll back a commit, since an older copy of
//! a store looks like a commit the crash interrupted.

const std = @import("std");
const sqlite = @import("../sqlite.zig");
const bound_stores = @import("bound_stores.zig");
const cwal_set = @import("cwal_set.zig");
const filesystem = @import("filesystem.zig");
const metadata = @import("metadata.zig");
const paths = @import("paths.zig");
const store_routing = @import("store_routing.zig");
const wal_mode = @import("wal.zig");
const max_path_bytes = @import("../cwal/path_limit.zig").max_path_bytes;

const Error = @import("types.zig").Error;
const StoreMove = bound_stores.StoreMove;
const max_moves = @import("types.zig").max_bound_store_slot;
const available = cwal_set.available;
const mutated = cwal_set.mutated;
const cwal = if (available) @import("../cwal/cwal.zig") else struct {};
const allocator = std.heap.c_allocator;

/// The relocation an open runs for (`cwal_set.open`).
pub const Relocation = struct {
    engine: if (available) cwal.Relocation else void = undefined,
    moves: []const StoreMove,
    /// The set's routing, with the moves, while the open runs.
    routing: *const store_routing.Routing = undefined,
    /// The slot of each move, once `verify` found it.
    slots: [max_moves]u8 = @splat(0),
    /// Why `verify` refused the open.
    refusal: ?Error = null,
    /// The first move whose store main does not list, and what recovery lacks
    /// to say whether a crash interrupted the store's removal (`missing`).
    unlisted: usize = 0,
    missing_buffer: [700]u8 = undefined,
    missing: []const u8 = "",

    pub fn init(moves: []const StoreMove) Relocation {
        return .{ .engine = .{ .verify = verify }, .moves = moves };
    }

    pub fn of(engine: *cwal.Relocation) *Relocation {
        return @fieldParentPtr("engine", engine);
    }

    /// The error of an open that recovery stopped for this relocation, with
    /// its detail; null if another check failed the open.
    /// `with_lost`: the open also goes on without lost stores.
    pub fn refusedError(self: *const Relocation, main_path: []const u8, with_lost: bool) ?Error {
        if (!self.engine.refused) return null;
        if (!self.engine.torn) if (self.refusal) |err| {
            if (err == error.BoundStoreNotFound and self.engine.unlisted and !mutated("relocate-unlisted-certain")) self.undecidedDetail(main_path);
            return err;
        };
        if (with_lost) {
            filesystem.setDetail(error.CommitSetNeedsRepair, "a crash interrupted a commit of {s}, or a moved or changed store file is an older copy; no store was removed; nothing was changed. If the files are the newest, put them, or symbolic links to them, back at their recorded paths, and remove the lost stores without naming new paths, which rolls the interrupted commit back; then relocate the stores. If a file is an older copy, find the newest one, or restore a backup of the set", .{main_path});
            return error.CommitSetNeedsRepair;
        }
        filesystem.setDetail(error.CommitSetNeedsRepair, "a crash interrupted a commit of {s}, or a store file is an older copy of the one that was moved; nothing was changed. If the files are the newest, put them, or symbolic links to them, back at their recorded paths, open the set read-write once, then relocate the stores", .{main_path});
        return error.CommitSetNeedsRepair;
    }

    /// Main does not list the store, and recovery stopped before it knew
    /// whether that is final. The store may still be bound, so its file must
    /// not be given up.
    fn undecidedDetail(self: *const Relocation, main_path: []const u8) void {
        const move = self.moves[self.unlisted];
        const unsure = "{s} lists no {s} \"{s}\", but Zova cannot tell whether a crash interrupted its removal: ";
        const keep = "; keep the file of \"{s}\" until then";
        const role = move.kind.role();
        if (self.missing.len != 0)
            filesystem.setDetail(error.BoundStoreNotFound, unsure ++ "{s}; put that file back first" ++ keep, .{ main_path, role, move.name, self.missing, move.name })
        else
            filesystem.setDetail(error.BoundStoreNotFound, unsure ++ "it could not finish the recovery; open the database read-write once, which finishes it or says what is in the way" ++ keep, .{ main_path, role, move.name, move.name });
    }

    /// The detail of an open that the engine refused before `verify`, because
    /// a moved store has the recorded path of one that the call does not
    /// name: two members with one file. False, and no detail, without one.
    pub fn sharedPathDetail(self: *const Relocation, main_path: [:0]const u8, members: []const [:0]u8) bool {
        for (self.moves) |move| {
            const file = idOf(move.path) orelse continue;
            var users: usize = 0;
            for (members) |path| if (idOf(path)) |id| {
                if (id.same(file)) users += 1;
            };
            if (users < 2) continue;
            self.takenDetail(main_path, move) catch filesystem.setDetail(error.CommitSetNeedsRepair, "the {s} \"{s}\" is now at {s}, the recorded path of another store of this set, and this call does not name that one; nothing was changed. " ++ name_it, .{ move.kind.role(), move.name, move.path });
            return true;
        }
        return false;
    }

    const name_it = "Name it with its present path in the same call. If its file is lost, first move this one, with its -wal, -zwal and -cwal-own files, to a name that no store had";

    /// Names the other store, if main's file, without its WAL, lists it.
    fn takenDetail(self: *const Relocation, main_path: [:0]const u8, move: StoreMove) !void {
        var db = try cwal_set.openImmutable(main_path);
        defer db.deinit();
        var rows = try bound_stores.loadBoundStoreRows(allocator, &db);
        defer rows.deinit(allocator);
        for (rows.items) |*row| {
            if (named(self, row) or !try atRecordedPath(move, row.path)) continue;
            filesystem.setDetail(error.CommitSetNeedsRepair, "the {s} \"{s}\" is now at {s}, where the {s} \"{s}\" was, and this call does not name the {s} \"{s}\"; nothing was changed. " ++ name_it, .{ move.kind.role(), move.name, move.path, row.kind.role(), row.name, row.kind.role(), row.name });
            return;
        }
        return error.BoundStoreNotFound;
    }

    /// Bit i: nothing shows that the file of `moves[i]` is the newest copy.
    pub fn unproven(self: *const Relocation) u32 {
        var bits: u32 = 0;
        for (self.moves, 0..) |_, i| {
            if (self.engine.unchanged & (@as(u32, 1) << @intCast(self.slots[i])) == 0) bits |= @as(u32, 1) << @intCast(i);
        }
        return bits;
    }
};

/// The detail of a call that failed with `err` because the full path of a
/// file is longer than SQLite takes. SQLite does not say so, and a moved file
/// that it cannot open can look like one that is not the store.
pub fn longPathDetail(err: Error, main_path: []const u8, moves: []const StoreMove) void {
    if (!available) return;
    if (err != error.CantOpen and err != error.BoundStoreInvalid) return;
    // Windows has a lower limit, with a detail of its own.
    filesystem.requireCwal(main_path, .main) catch return;
    if (excessBytes(main_path)) |bytes| return filesystem.setDetail(err, "the full path of the main file has {d} bytes, and SQLite takes at most {d}; nothing was changed. Move the database to a shorter path", .{ bytes, longestPath() });
    for (moves) |move| {
        filesystem.requireCwal(move.path, .store) catch return;
        if (excessBytes(move.path)) |bytes| return filesystem.setDetail(err, "the full path of the {s} \"{s}\" has {d} bytes, and SQLite takes at most {d}; nothing was changed. Move the file to a shorter path and name that one", .{ move.kind.role(), move.name, bytes, longestPath() });
    }
}

/// SQLite keeps 8 bytes for the longest suffix of its own (`sqlite3PagerOpen`).
fn longestPath() usize {
    const vfs = sqlite.c.sqlite3_vfs_find(null) orelse return std.math.maxInt(usize);
    return @as(usize, @intCast(vfs.*.mxPathname)) - 8;
}

/// The bytes of the full path of `path`, if they are too many.
fn excessBytes(path: []const u8) ?usize {
    var buffer: [max_path_bytes]u8 = undefined;
    const bytes = std.Io.Dir.cwd().realPathFile(paths.defaultIo(), path, &buffer) catch path.len;
    return if (bytes > longestPath()) bytes else null;
}

/// The checks that need no lock and write nothing: a file that is not a
/// store of this set is refused as it was, with no file made beside it.
pub fn precheck(main_path: [:0]const u8, moves: []const StoreMove) Error!void {
    if (!available) return error.UnsupportedZovaVersion;
    if (moves.len == 0 or moves.len > max_moves) return error.InvalidArgument;
    for (moves, 0..) |move, i| {
        if (!bound_stores.isValidStoreName(move.name)) return error.InvalidArgument;
        for (moves[0..i]) |other| {
            if (other.kind != move.kind or !std.mem.eql(u8, other.name, move.name)) continue;
            filesystem.setDetail(error.InvalidArgument, "the call names the {s} \"{s}\" twice; nothing was changed. Name each store once, with its present path", .{ move.kind.role(), move.name });
            return error.InvalidArgument;
        }
        if (!paths.isZovaPath(move.path)) return error.NotZovaPath;
        paths.ensurePathExists(move.path) catch |err| {
            if (err == error.NotZovaDatabase) filesystem.setDetail(err, "there is no file at {s}; nothing was changed", .{move.path});
            return err;
        };
        try filesystem.refuseEmptied(move.path, error.BoundStoreInvalid);
        try filesystem.requireWritableLocal(move.path);
        if (!filesystem.isWritable(move.path)) {
            filesystem.setDetail(error.ReadOnly, "{s} is not writable", .{move.path});
            return error.ReadOnly;
        }
        // Reads the file, so it refuses a directory, which has several links on
        // most file systems, before the link count does.
        if (!try cwal_set.isProtected(move.path) and !try wal_mode.fileIsWal(move.path)) return wal_mode.refuseMemberOutOfWal(move.path, "rollback");
        const file = cwal.fileId(move.path) orelse return error.CantOpen;
        if (file.links > 1) {
            filesystem.setDetail(error.MemberOwned, "{s} has more than one hard link", .{move.path});
            return error.MemberOwned;
        }
        for (moves[0..i]) |other| {
            const there = cwal.fileId(other.path) orelse continue;
            if (!there.same(file)) continue;
            filesystem.setDetail(error.InvalidArgument, "the call names {s} for the {s} \"{s}\" and for the {s} \"{s}\"; nothing was changed. Name each store with its own file", .{ move.path, other.kind.role(), other.name, move.kind.role(), move.name });
            return error.InvalidArgument;
        }
    }
    // Main's database file, without its WAL, can lack the row of a new bind;
    // `verify` reads through the WAL. Either file can also be torn by an
    // interrupted checkpoint, which recovery repairs.
    var db = cwal_set.openImmutable(main_path) catch return;
    defer db.deinit();
    var rows = bound_stores.loadBoundStoreRows(allocator, &db) catch return;
    defer rows.deinit(allocator);
    for (moves) |move| for (rows.items) |*row| {
        if (row.kind != move.kind or !std.mem.eql(u8, row.name, move.name)) continue;
        const id = fileStoreId(move.path) catch |err| switch (err) {
            error.Corrupt => continue,
            error.NoMemory => return err,
            else => return notTheStore(move),
        };
        defer allocator.free(id);
        if (!std.mem.eql(u8, id, row.store_id)) return notTheStore(move);
    };
}

fn notTheStore(move: StoreMove) Error {
    filesystem.setDetail(error.BoundStoreInvalid, "{s} is not the file of the {s} \"{s}\" that this set has bound", .{ move.path, move.kind.role(), move.name });
    return error.BoundStoreInvalid;
}

/// The file of `move`, read through its WAL, is not the store `row`: the file
/// or the WAL is wrong.
fn notTheStoreNow(move: StoreMove, row: *const bound_stores.BoundStoreRow) Error {
    var wal_buffer: WalBuffer = undefined;
    const wal = liveWal(&wal_buffer, move.path, "-wal") catch |err| return err;
    const right = isFileOf(move.path, row) catch |err| return err;
    if (!right or !holdsCommits(wal)) return notTheStore(move);
    filesystem.setDetail(error.BoundStoreInvalid, "{s} is the file of the {s} \"{s}\", but {s} is not its WAL: it holds commits of another store; nothing was changed. Move it beside the file of the store that it belongs to, and the WAL of this store, if it has one, to its place", .{ move.path, move.kind.role(), move.name, wal });
    return error.BoundStoreInvalid;
}

/// The store id in the database file at `path`, without its WAL. `CantOpen`
/// if the file cannot be read.
fn fileStoreId(path: [:0]const u8) Error![]u8 {
    var db = try cwal_set.openImmutable(path);
    defer db.deinit();
    return metadata.objectStoreIdAlloc(allocator, &db) catch |err|
        return if (sqlite.c.sqlite3_errcode(db.handle) & 0xff == sqlite.c.SQLITE_IOERR) error.CantOpen else err;
}

/// `cwal.Relocation.verify`: recovery owns every member through `owners`
/// and has changed nothing yet.
pub fn verify(engine: *cwal.Relocation, conn: *cwal.Conn, owners: []const ?*sqlite.c.sqlite3) cwal.Error!void {
    const self = Relocation.of(engine);
    // Recovery can run it again, after it rolled a commit back.
    engine.unbound = false;
    engine.unlisted = false;
    if (self.refusal != null) filesystem.clearDetail();
    self.refusal = null;
    engine.moved = 0;
    verifyAll(self, conn, owners) catch |err| {
        self.refusal = err;
        return error.ProtocolViolation;
    };
}

fn verifyAll(self: *Relocation, conn: *cwal.Conn, owners: []const ?*sqlite.c.sqlite3) Error!void {
    var main: sqlite.Database = .{ .handle = owners[0] orelse return error.ReadOnly };
    // The rows as recorded, through main's WAL and any override: this
    // connection's own routing has no moves.
    var rows = try bound_stores.loadBoundStoreRows(allocator, &main);
    defer rows.deinit(allocator);
    try checkWalOwners(self, conn, rows.items);
    for (self.moves) |move| {
        if (findRow(rows.items, move)) |row| try checkTakenName(self, conn, move, row, rows.items);
    }
    for (self.moves, 0..) |move, i| {
        const row = findRow(rows.items, move) orelse {
            filesystem.setDetail(error.BoundStoreNotFound, "the set has no {s} \"{s}\"", .{ move.kind.role(), move.name });
            if (mutated("relocate-unlisted-refused")) return error.BoundStoreNotFound;
            // The error of the call, unless recovery takes back the unbind
            // that removed the row. It then runs this check again, which
            // makes the checks left out here.
            if (!self.engine.unlisted) self.unlisted = i;
            self.engine.unlisted = true;
            self.refusal = error.BoundStoreNotFound;
            continue;
        };
        const bit = @as(u32, 1) << @intCast(row.slot);
        self.slots[i] = row.slot;
        // A file that is where main has it, and that nothing shows as
        // changed, is no other than an open without the move would take. A
        // removal that died leaves main so: its commit has the new paths.
        if (conn.changed & bit != 0 or !try atRecordedPath(move, row.path) or mutated("moved-always")) self.engine.moved |= bit;
        if (self.engine.unlisted) continue;
        verifyMove(self, conn, owners, move, row, rows.items) catch |err| {
            // The error of the open, unless recovery rolls the bind or the
            // unbind back that left the store so.
            if (!self.engine.unbound) return err;
            self.refusal = err;
        };
        if (self.engine.unchanged & bit == 0) conn.unsaved |= bit;
    }
    if (self.engine.unlisted) return noteMissing(self, rows.items);
    // A store that is missing and not moved would fail the open later,
    // after recovery changed the set.
    for (rows.items) |*row| {
        for (self.moves) |move| {
            if (row.kind == move.kind and std.mem.eql(u8, row.name, move.name)) break;
        } else {
            const bit = @as(u32, 1) << @intCast(row.slot);
            if (conn.lost) |lost| if (lost.slots & bit != 0) continue;
            try bound_stores.ensureStoreExists(row.kind.role(), row.name, row.path);
            if (!conn.has(row.slot) and conn.owned_elsewhere & bit != 0) return refuseShared(row.path, row);
            // The caller accepts the files it names, no other (#631).
            if (conn.changed & bit != 0 and !mutated("relocate-unnamed-changed")) {
                filesystem.setDetail(error.CommitSetNeedsRepair, "the {s} \"{s}\" at {s} was changed or replaced outside Zova since this database last used it, and this call does not name it; nothing was changed; put the store's own file back, or, if this file is the one to use, name it in the same call with its present path", .{ row.kind.role(), row.name, row.path });
                return error.CommitSetNeedsRepair;
            }
        }
    }
}

/// Names a listed store whose file is not there: recovery may need it.
fn noteMissing(self: *Relocation, rows: []const bound_stores.BoundStoreRow) void {
    self.missing = "";
    for (rows) |*row| {
        const path = presentPath(self, row);
        if (!paths.isMissingPath(path)) continue;
        self.missing = std.fmt.bufPrint(&self.missing_buffer, "the {s} \"{s}\" is missing at {s}", .{ row.kind.role(), row.name, path }) catch "";
        return;
    }
}

/// Whether the file of `move` is also the one at the recorded path `old`. No
/// if the system does not say: it may never do again, as for a disk that died,
/// and a store must still be moved off it. Nothing is lost by a wrong no:
/// `checkOldPath` refuses what may be left at a recorded path (#920, #922).
fn atRecordedPath(move: StoreMove, old: []const u8) Error!bool {
    var old_buffer: [max_path_bytes + 1]u8 = undefined;
    const old_z = std.fmt.bufPrintSentinel(&old_buffer, "{s}", .{old}, 0) catch return error.CantOpen;
    const file = (cwal.certain.fileId(old_z, "old-path") catch null) orelse return false;
    return file.same(cwal.fileId(move.path) orelse return error.CantOpen);
}

/// The store of `moves` whose file is now at the path where `row` was, if it
/// is another one (#827).
fn takerOf(self: *const Relocation, row: *const bound_stores.BoundStoreRow, rows: []const bound_stores.BoundStoreRow) Error!?*const bound_stores.BoundStoreRow {
    for (self.moves) |move| {
        const other = findRow(rows, move) orelse continue;
        if (other != row and try atRecordedPath(move, row.path)) return other;
    }
    return null;
}

/// Another moved store may have taken the name that `row` had, and its WAL
/// has the name of the WAL of `row` then. That WAL must be its own: SQLite
/// would replay the commits of `row` into the wrong file. If nothing shows
/// whose it is, the move is refused; `checkWalOwners` refused one that is known
/// to be another store's. Checked before anything is read from the stores,
/// which a wrong WAL makes look like others.
fn checkTakenName(self: *const Relocation, conn: *cwal.Conn, move: StoreMove, row: *const bound_stores.BoundStoreRow, rows: []const bound_stores.BoundStoreRow) Error!void {
    if (mutated("relocate-taken-wal")) return;
    const taker = try takerOf(self, row, rows) orelse return;
    for (wal_suffixes) |suffix| {
        var wal_buffer: WalBuffer = undefined;
        const wal = try walWithCommits(&wal_buffer, row.path, suffix) orelse continue;
        if (conn.hadWal(taker.slot, wal)) continue;
        const open = if (conn.lost != null) "remove the lost stores without naming new paths" else "open the set, resolve every prepared transaction that is still undecided, and close it";
        filesystem.setDetail(error.CommitSetNeedsRepair, "the {s} \"{s}\" has taken the name of the {s} \"{s}\", and nothing shows whose commits {s} holds; nothing was changed. Put each file back at its recorded path together with its own -wal, -zwal and -cwal-own files, {s}, then move the files and relocate the stores again", .{ taker.kind.role(), taker.name, move.kind.role(), move.name, wal, open });
        return error.CommitSetNeedsRepair;
    }
}

const wal_suffixes = [_][]const u8{ "-wal", cwal_set.hidden_wal_suffix };
const WalBuffer = [max_path_bytes + 8]u8;

/// The name that SQLite gives the WAL of a store file at `path` with this
/// suffix: beside the file that a symbolic link leads to, there or not.
fn walNamed(buffer: *WalBuffer, path: []const u8, suffix: []const u8) Error![:0]const u8 {
    if (mutated("relocate-linked-wal")) return std.fmt.bufPrintSentinel(buffer, "{s}{s}", .{ path, suffix }, 0) catch error.CantOpen;
    const full = cwal.fullPath(path) catch return error.CantOpen;
    defer allocator.free(full);
    return std.fmt.bufPrintSentinel(buffer, "{s}{s}", .{ full, suffix }, 0) catch error.CantOpen;
}

/// The frames that an aborted prepare left are no commit (#555).
fn holdsCommits(wal: [:0]const u8) bool {
    return cwal.Conn.walHoldsCommits(wal);
}

/// The WAL of a store file at `path` with this suffix, if it can hold commits.
fn walWithCommits(buffer: *WalBuffer, path: []const u8, suffix: []const u8) Error!?[:0]const u8 {
    const wal = try walNamed(buffer, path, suffix);
    return if (holdsCommits(wal)) wal else null;
}

/// `walWithCommits`, but `CantOpen` if the system does not say whether there is
/// a WAL, or does not let it be read.
fn walSeen(buffer: *WalBuffer, path: []const u8, suffix: []const u8) Error!?[:0]const u8 {
    const wal = try walNamed(buffer, path, suffix);
    const there = cwal.certain.opens(wal, "old-path") catch if (paths.isMissingPath(wal)) false else return error.CantOpen;
    return if (there and holdsCommits(wal)) wal else null;
}

/// Where the file of `row` is now: as the call names it, else as recorded.
fn presentPath(self: *const Relocation, row: *const bound_stores.BoundStoreRow) []const u8 {
    for (self.moves) |move| if (row.kind == move.kind and std.mem.eql(u8, row.name, move.name)) return move.path;
    return row.path;
}

/// The WAL that SQLite uses with the file at `path`; with the suffix `other`
/// if there is no file.
fn liveWal(buffer: *WalBuffer, path: []const u8, other: []const u8) Error![:0]const u8 {
    if (idOf(path) == null) return walNamed(buffer, path, other);
    return walNamed(buffer, path, if (try cwal_set.isProtected(path)) cwal_set.hidden_wal_suffix else "-wal");
}

/// The store whose last commit was in the WAL file at `wal`; null if nothing
/// shows it. The files do not say it, but `-cwal-snap` still has the salts
/// that a store's WAL had when that commit began.
fn ownerOf(conn: *cwal.Conn, rows: []const bound_stores.BoundStoreRow, wal: [:0]const u8) ?*const bound_stores.BoundStoreRow {
    for (rows) |*row| if (conn.hadWal(row.slot, wal)) return row;
    return null;
}

/// A WAL with commits, beside the present or at the recorded path of a store,
/// must not be one that is known to be another store's: SQLite would replay it
/// into the wrong file, or its commits would be missing from their own (#827).
/// The same for the store's own one under the suffix that its file does not
/// use, which only a renaming by hand leaves with commits.
fn checkWalOwners(self: *const Relocation, conn: *cwal.Conn, rows: []const bound_stores.BoundStoreRow) Error!void {
    if (mutated("relocate-wal-owners")) return;
    var misplaced: Misplaced = .{};
    for (rows) |*row| for ([_][]const u8{ presentPath(self, row), row.path }, 0..) |path, recorded| {
        // One store's present path can be the recorded one of another.
        if (recorded == 1 and presentAt(self, rows, path)) continue;
        for (wal_suffixes) |suffix| {
            var wal_buffer: WalBuffer = undefined;
            // One that nobody can read has no known owner: `checkOldPath`.
            const wal = (walSeen(&wal_buffer, path, suffix) catch |err| if (err == error.CantOpen) null else return err) orelse continue;
            const owner = ownerOf(conn, rows, wal) orelse continue;
            // Left behind at its old name: `checkOldPath`, which knows a file
            // copy of the database.
            if (recorded == 1 and owner == row) continue;
            var place_buffer: WalBuffer = undefined;
            const place = try liveWal(&place_buffer, presentPath(self, owner), suffix);
            const file = cwal.fileId(wal) orelse return error.CantOpen;
            if (cwal.fileId(place)) |at| if (at.same(file)) continue;
            // The file of a store that the call does not name: `checkOldPath`.
            if (!named(self, owner) and try isFileOf(path, owner)) continue;
            misplaced.add(wal, owner, place, if (!holdsCommits(place)) .free else if (ownerOf(conn, rows, place)) |there| (if (there == owner) .same_store else .free) else .unknown);
        }
    };
    return misplaced.refuse();
}

/// The WAL files that are not beside their stores' files, for one message:
/// who corrects only some of them can lose the commits of the others.
const Misplaced = struct {
    text: [800]u8 = undefined,
    len: usize = 0,
    count: usize = 0,
    listed: usize = 0,

    /// What is at the place of the WAL: nothing or a WAL that has an entry of
    /// its own, one that may be anyone's, or another one of the same store.
    const Place = enum { free, unknown, same_store };

    fn add(self: *Misplaced, wal: []const u8, owner: *const bound_stores.BoundStoreRow, place: []const u8, at_place: Place) void {
        self.count += 1;
        if (self.listed + 1 != self.count) return;
        const store = .{ wal, owner.kind.role(), owner.name };
        const args = store ++ .{place};
        const what = "{s} holds commits of the {s} \"{s}\"";
        const whole = what ++ " and belongs at {s}";
        const room = self.text[self.len..];
        const entry = switch (at_place) {
            .free => std.fmt.bufPrint(room, whole ++ ". ", args),
            .unknown => std.fmt.bufPrint(room, whole ++ ", but a file with commits is there, and nothing shows whose they are: keep that file, and find its store before you relocate, or its commits can be missing. ", args),
            .same_store => std.fmt.bufPrint(room, whole ++ ", but a file with commits of that store is there too: keep both, and leave the newer one there. ", args),
        } catch switch (at_place) {
            // Long paths: the place is beside the store's file.
            .free => std.fmt.bufPrint(room, what ++ ". ", store),
            .unknown, .same_store => std.fmt.bufPrint(room, what ++ "; another file with commits is at its place: keep both. ", store),
        } catch return;
        self.len += entry.len;
        self.listed += 1;
    }

    fn refuse(self: *const Misplaced) Error!void {
        if (self.count == 0) return;
        const left = if (self.listed == self.count) "" else if (self.listed == 0) "The paths are too long for this message. " else "The names of the others do not fit in this message. ";
        filesystem.setDetail(error.CommitSetNeedsRepair, "{d} WAL {s} not beside the file of {s}; nothing was changed. {s}{s}Put each at its place, beside its store's file, without overwriting a file, then relocate the stores again", .{ self.count, if (self.count == 1) "file is" else "files are", if (self.count == 1) "its store" else "their stores", self.text[0..self.len], left });
        return error.CommitSetNeedsRepair;
    }
};

/// Whether the file at `path` is the present one of a store.
fn presentAt(self: *const Relocation, rows: []const bound_stores.BoundStoreRow, path: []const u8) bool {
    const file = idOf(path) orelse return false;
    for (rows) |*row| if (idOf(presentPath(self, row))) |id| if (id.same(file)) return true;
    return false;
}

fn idOf(path: []const u8) ?cwal.FileId {
    var buffer: [max_path_bytes + 1]u8 = undefined;
    return cwal.fileId(std.fmt.bufPrintSentinel(&buffer, "{s}", .{path}, 0) catch return null);
}

fn named(self: *const Relocation, row: *const bound_stores.BoundStoreRow) bool {
    for (self.moves) |move| if (row.kind == move.kind and std.mem.eql(u8, row.name, move.name)) return true;
    return false;
}

/// Whether the database file at `path`, without its WAL, is the store `row`.
fn isFileOf(path: []const u8, row: *const bound_stores.BoundStoreRow) Error!bool {
    var path_buffer: [max_path_bytes + 1]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{path}, 0) catch return error.CantOpen;
    if (cwal.fileId(path_z) == null) return false;
    const id = fileStoreId(path_z) catch |err| return if (err == error.NoMemory) err else false;
    defer allocator.free(id);
    return std.mem.eql(u8, id, row.store_id);
}

fn findRow(rows: []const bound_stores.BoundStoreRow, move: StoreMove) ?*const bound_stores.BoundStoreRow {
    for (rows) |*row| if (row.kind == move.kind and std.mem.eql(u8, row.name, move.name)) return row;
    return null;
}

/// Check one move against its `row`, whose path is the recorded one.
fn verifyMove(self: *Relocation, conn: *cwal.Conn, owners: []const ?*sqlite.c.sqlite3, move: StoreMove, row: *const bound_stores.BoundStoreRow, rows: []const bound_stores.BoundStoreRow) Error!void {
    const slot = row.slot;
    if (!conn.has(slot)) return if (conn.owned_elsewhere & (@as(u32, 1) << @intCast(slot)) != 0) refuseShared(move.path, row) else error.CantOpen;
    var store: sqlite.Database = .{ .handle = owners[slot] orelse return error.ReadOnly };
    const store_id = move.kind.validateStandaloneAlloc(allocator, &store) catch |err| return switch (err) {
        error.NoMemory, error.Busy => err,
        else => notTheStoreNow(move, row),
    };
    defer allocator.free(store_id);
    if (!std.mem.eql(u8, store_id, row.store_id)) return notTheStoreNow(move, row);
    const set_id = try metadata.metadataValueAlloc(allocator, &store, "bound_set_id");
    defer if (set_id) |id| allocator.free(id);
    if (set_id == null) self.engine.unbound = true;
    if ((set_id == null or !std.mem.eql(u8, set_id.?, row.bound_set_id)) and !mutated("relocate-any-bind")) {
        if (set_id != null and try cwal_set.namesOther(conn, move.path) and !mutated("relocate-other-unnamed")) {
            cwal_set.ownedElsewhereDetail(move.path);
            return error.MemberOwned;
        }
        bound_stores.otherBindingDetail(move.kind, move.name, move.path);
        return error.BoundStoreInvalid;
    }
    // Not a path that another moved store has now: `checkTakenName`.
    if (mutated("relocate-taken-refused") or try takerOf(self, row, rows) == null) try checkOldPath(conn, move, row, rows, store_id);
    if (conn.changed & (@as(u32, 1) << @intCast(slot)) != 0) try checkChangedWal(conn, move, slot);
}

/// A file that something other than Zova changed or replaced must not have a
/// WAL with commits beside it (#631). They follow the last checkpoint of the
/// store's own file; on an older copy, which lacks the pages of that
/// checkpoint, they make a damaged store. Nothing tells the store's own file
/// with another time from such a copy, so the caller decides.
fn checkChangedWal(conn: *cwal.Conn, move: StoreMove, slot: usize) Error!void {
    if (!conn.keepsWalCommits(slot) or mutated("relocate-changed-wal")) return;
    var wal_buffer: [max_path_bytes + 8]u8 = undefined;
    const wal = try cwal_set.walPath(&wal_buffer, move.path);
    filesystem.setDetail(error.CommitSetNeedsRepair, "{s} was changed or replaced outside Zova, and {s} holds commits that may belong to another copy of the {s} \"{s}\" and would then damage this one; nothing was changed. Put the store's own file back together with its own WAL and its modification time; or, to use this file without those commits, move {s} away, then relocate the store again", .{ move.path, wal, move.kind.role(), move.name, wal });
    return error.CommitSetNeedsRepair;
}

/// Another set has the file at `path` of the store `row` open, or lists it
/// by the same binding (#632).
fn refuseShared(path: []const u8, row: *const bound_stores.BoundStoreRow) Error {
    const taken = cwal_set.takenStore(path, row.bound_set_id) catch true;
    if (taken) cwal_set.ownedElsewhereDetail(path) else cwal_set.sharedStoreDetail(path);
    return error.MemberOwned;
}

/// The system does not say what is at the recorded path of `row`: a newer copy
/// of the store may be there, or a WAL with commits. The file of `move` is
/// taken only if the last clean close left it as it is, with every commit
/// (#922).
fn checkUnseen(conn: *cwal.Conn, move: StoreMove, row: *const bound_stores.BoundStoreRow) Error!void {
    if (conn.leftComplete(row.slot)) return;
    filesystem.setDetail(error.CantOpen, "the system does not say what is at {s}, the recorded path of the {s} \"{s}\", or beside it, and nothing shows that {s} is not an older copy of the store; nothing was changed. " ++ paths.unknown_advice, .{ row.path, move.kind.role(), move.name, move.path });
    return error.CantOpen;
}

/// The recorded path `old` must not hold what the new file may lack: another
/// copy of the store, or a WAL that was left behind. Neither counts if the
/// file is a store of the database that this one is a file copy of (#632).
fn checkOldPath(conn: *cwal.Conn, move: StoreMove, row: *const bound_stores.BoundStoreRow, rows: []const bound_stores.BoundStoreRow, store_id: []const u8) Error!void {
    const old = row.path;
    var unnamed: ?*const bound_stores.BoundStoreRow = null;
    var old_buffer: [max_path_bytes + 1]u8 = undefined;
    const old_z = std.fmt.bufPrintSentinel(&old_buffer, "{s}", .{old}, 0) catch return error.CantOpen;
    const there = cwal.certain.fileId(old_z, "old-path") catch if (paths.isMissingPath(old)) null else return checkUnseen(conn, move, row);
    if (there) |file| {
        // A symbolic link at the old path is the same file.
        if (file.same(cwal.fileId(move.path) orelse return error.CantOpen)) return;
        const old_id: ?[]u8 = fileStoreId(old_z) catch |err| switch (err) {
            error.NoMemory => return err,
            error.CantOpen => return checkUnseen(conn, move, row),
            else => null,
        };
        defer if (old_id) |id| allocator.free(id);
        if (old_id != null and std.mem.eql(u8, old_id.?, store_id)) {
            if (!mutated("relocate-original-in-way") and try cwal_set.othersStore(conn, old_z)) return;
            filesystem.setDetail(error.BoundStoreExists, "the recorded path {s} also holds a copy of the {s} \"{s}\"; keep the newer file and remove the other", .{ old, move.kind.role(), move.name });
            return error.BoundStoreExists;
        }
        if (old_id) |id| for (rows) |*other| {
            if (other != row and std.mem.eql(u8, other.store_id, id)) unnamed = other;
        };
    }
    if (mutated("relocate-ignores-old-wal")) return;
    for (wal_suffixes) |suffix| {
        var wal_buffer: WalBuffer = undefined;
        const wal = (walSeen(&wal_buffer, old, suffix) catch |err| return if (err == error.CantOpen) checkUnseen(conn, move, row) else err) orelse continue;
        const role = move.kind.role();
        var new_buffer: WalBuffer = undefined;
        const new = try liveWal(&new_buffer, move.path, suffix);
        if (unnamed) |other| {
            filesystem.setDetail(error.CommitSetNeedsRepair, "the {s} \"{s}\" is now at {s}, where the {s} \"{s}\" was, and this call does not name it; nothing was changed. Leave {s} where it is, and name the {s} \"{s}\" with its present path in the same call", .{ other.kind.role(), other.name, old, role, move.name, wal, other.kind.role(), other.name });
        } else if (holdsCommits(new)) {
            // One of them must go, and no advice may cost the other.
            if (conn.hadWal(row.slot, new)) {
                filesystem.setDetail(error.CommitSetNeedsRepair, "{s} and {s} both hold commits, and the {s} \"{s}\" used the second one last; nothing was changed. Keep the first one too, and find its store before you relocate, or its commits can be missing. Move it away, then relocate the stores again", .{ wal, new, role, move.name });
            } else if (conn.hadWal(row.slot, wal)) {
                filesystem.setDetail(error.CommitSetNeedsRepair, "{s} and {s} both hold commits, and the {s} \"{s}\" used the first one last; nothing was changed. Keep the second one too, and find its store before you relocate, or its commits can be missing. Move it away, then the first one to its place, then relocate the stores again", .{ wal, new, role, move.name });
            } else filesystem.setDetail(error.CommitSetNeedsRepair, "{s} and {s} both hold commits, and nothing shows which of them the {s} \"{s}\" used last; nothing was changed. Keep both, leave only the store's own one beside its file, under the name of the second, then relocate the stores again", .{ wal, new, role, move.name });
        } else filesystem.setDetail(error.CommitSetNeedsRepair, "{s} holds commits that may be missing from the {s} \"{s}\"; move it to {s}, or beside the file of the store that it belongs to, or elsewhere if it is another database's", .{ wal, role, move.name, new });
        return error.CommitSetNeedsRepair;
    }
}

/// The path column of every moved store, in one commit to main; then main's
/// database file takes it, and a promoted set's overrides of the moved
/// stores, which would win over the column, are dropped (#406). `Busy` while
/// another handle has the set open or a prepared transaction holds main.
pub fn save(conn: *cwal_set.Conn, db: *sqlite.Database, relocation: *const Relocation) Error!void {
    if (!available) return error.UnsupportedZovaVersion;
    cwal_set.hit("relocate-opened");
    if (!(conn.holdAloneOverPrepares() catch |err| return cwal_set.mapError(err))) return error.Busy;
    defer conn.releaseAlone() catch {};
    saveRows(db, relocation.moves) catch |err| {
        if (err == error.Busy) for (conn.holdsNow()) |hold| if (hold.state != 0 and (hold.wmask | hold.rmask) & 1 != 0) {
            filesystem.setDetail(error.Busy, "a prepared transaction holds main, so the new paths cannot be saved; put a symbolic link to each moved file at its recorded path, open the set, resolve the transaction, then relocate the stores", .{});
            break;
        };
        return err;
    };
    conn.acceptedSaved() catch |err| return cwal_set.mapError(err);
    conn.acceptedStamped();
    cwal_set.hit("relocate-committed");
    _ = conn.checkpointMember(0) catch false;
    cwal_set.hit("relocate-checkpointed");
    try cwal_set.dropMovedOverrides(conn, relocation.slots[0..relocation.moves.len]);
    conn.unsaved = 0;
}

fn saveRows(db: *sqlite.Database, moves: []const StoreMove) Error!void {
    // Main alone: a prepared transaction may hold a store.
    try db.beginDeclared(.main);
    errdefer db.rollback() catch {};
    try updateRows(db, moves);
    try db.commit();
}

/// The path column of every moved store, in the caller's transaction.
// badbox-ignore zig/copying-text-binds-inside-loop: runs once for a relocation, with one row for each moved store
pub fn updateRows(db: *sqlite.Database, moves: []const StoreMove) Error!void {
    var stmt = try db.prepare("update main._zova_bound_stores set path = ?1 where role = ?2 and name = ?3 and path <> ?1");
    defer stmt.deinit();
    for (moves, 0..) |move, i| {
        try stmt.reset();
        try stmt.clearBindings();
        try stmt.bindText(1, move.path);
        try stmt.bindText(2, move.kind.role());
        try stmt.bindText(3, move.name);
        try stmt.expectDone();
        if (mutated("relocate-one-by-one") and i + 1 < moves.len) {
            try db.commit();
            cwal_set.hit("relocate-committed");
            try db.beginDeclared(.main);
        }
    }
}
