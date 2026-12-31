//! Which store of a database made an open fail (#938). The errors of SQLite
//! and of the checks do not say in which file they arose, and a set has up to
//! 30 stores. After such an error each listed store is looked at alone, and
//! the first one that is damaged goes into the error's detail.

const std = @import("std");
const sqlite = @import("../sqlite.zig");
const bound_stores = @import("bound_stores.zig");
const cwal_set = @import("cwal_set.zig");
const filesystem = @import("filesystem.zig");
const metadata = @import("metadata.zig");
const paths = @import("paths.zig");
const store_routing = @import("store_routing.zig");

const Error = @import("types.zig").Error;
const StoreMove = bound_stores.StoreMove;
const allocator = std.heap.c_allocator;

/// Give `err`, with which an open of the database at `main_path` failed, a
/// detail that names the damaged store, its file and the damage. Nothing if
/// the error has a detail already, or no store is damaged. Call it when this
/// open holds nothing of the database any more. Changes no file.
/// `moves` are the new files of moved stores.
pub fn name(err: anyerror, main_path: [:0]const u8, moves: []const StoreMove) void {
    if (!cwal_set.available or cwal_set.mutated("damaged-store-unnamed")) return;
    switch (err) {
        error.CantOpen, error.NotZovaDatabase, error.Corrupt, error.BoundStoreInvalid, error.SqliteError, error.CommitSetNeedsRepair => {},
        else => return,
    }
    if (filesystem.hasDetail(err)) return;
    const found = look(err, main_path, moves) catch false;
    // What the checks here refused is not what the open did.
    if (!found) filesystem.clearDetail();
}

fn look(err: anyerror, main_path: [:0]const u8, moves: []const StoreMove) Error!bool {
    var main = try cwal_set.openQuietly(main_path);
    defer main.deinit();
    if (moves.len != 0) try store_routing.attachMoves(&main, main_path, moves);
    var rows = try bound_stores.loadBoundStoreRows(allocator, &main);
    defer rows.deinit(allocator);
    // A standby has its own copy of each store; the rows name the source's.
    var copies = try cwal_set.standbyCopies(main_path);
    defer if (copies) |*list| list.deinit();
    const replicated = try cwal_set.isProtected(main_path);
    for (rows.items) |*row| {
        const path = if (copies) |*list| list.pathOf(row.slot) orelse continue else row.path;
        var buffer: [256]u8 = undefined;
        const damage = damageOf(row, path, &buffer) orelse continue;
        const first = if (damage.unread) "let this process read it, or, if it is damaged, " else "";
        if (copies != null) {
            filesystem.setDetail(err, "the {s} \"{s}\" cannot be used: {s} {s}; {s}make this standby again from its source", .{ row.kind.role(), row.name, path, damage.text, first });
        } else if (replicated) {
            filesystem.setDetail(err, "the {s} \"{s}\" cannot be used: {s} {s}; {s}put the store's own file back or restore a backup; to give up the store and all its data, move this file away, " ++ bound_stores.with_its_wal ++ ", and run `zova drop-lost-stores`", .{ row.kind.role(), row.name, path, damage.text, first });
        } else {
            filesystem.setDetail(err, "the {s} \"{s}\" cannot be used: {s} {s}; {s}put the store's own file back or restore a backup; to copy what the other files hold, move this file away, " ++ bound_stores.with_its_wal ++ ", and run `zova salvage`, or give up the store and all its data with `zova drop-lost-stores`", .{ row.kind.role(), row.name, path, damage.text, first });
        }
        return true;
    }
    return false;
}

const Damage = struct {
    /// Follows the file's path.
    text: []const u8,
    /// This process could not read it, which says nothing of its contents.
    unread: bool = false,
};

/// What is wrong with the file at `path` of the store that `row` binds, or
/// null. A file that is not there has a message of its own
/// (`bound_stores.missingStoreDetail`).
fn damageOf(row: *const bound_stores.BoundStoreRow, path: []const u8, buffer: []u8) ?Damage {
    const stat = std.Io.Dir.cwd().statFile(paths.defaultIo(), path, .{}) catch |err|
        return if (err == error.FileNotFound) null else .{ .text = "cannot be read", .unread = true };
    if (stat.kind == .directory) return .{ .text = "is a directory" };
    if (stat.size == 0) return .{ .text = "is empty" };

    var header: [100]u8 = undefined;
    switch (cwal_set.readDatabaseBytes(path, &header, 0) catch return .{ .text = "cannot be read", .unread = true }) {
        .missing => return null,
        .short => return .{ .text = std.fmt.bufPrint(buffer, "is cut off: it has only {d} bytes", .{stat.size}) catch "is cut off" },
        .full => {},
    }
    // A set with replication enabled changes the header (#359).
    const protected = cwal_set.isProtected(path) catch return null;
    if (!protected) {
        if (!std.mem.eql(u8, header[0..16], "SQLite format 3\x00")) return .{ .text = "does not begin as a database file: its first page is damaged, or it is another kind of file" };
        if (declaredSize(&header)) |size| if (stat.size < size) {
            // Pages that are only in the WAL are not missing.
            if (!hasWal(path)) return .{ .text = std.fmt.bufPrint(buffer, "is cut off: it has {d} of {d} bytes", .{ stat.size, size }) catch "is cut off" };
        };
    }
    for ([_][]const u8{ "-wal", cwal_set.hidden_wal_suffix }) |suffix| {
        const wal = std.fmt.allocPrint(allocator, "{s}{s}", .{ path, suffix }) catch return null;
        defer allocator.free(wal);
        if (paths.presence(wal) == .absent) continue;
        if (!filesystem.canAccess(wal, .{ .read = true })) return .{ .text = std.fmt.bufPrint(buffer, "cannot be used because the {s} beside it cannot be read", .{suffix}) catch unreachable, .unread = true };
    }

    return identityDamage(row, path, buffer) catch |err| switch (err) {
        // Another connection has the file, or this look had no memory.
        error.Busy, error.Locked, error.NoMemory => null,
        else => .{ .text = std.fmt.bufPrint(buffer, "is damaged: SQLite reports {t} when it is read", .{err}) catch "is damaged" },
    };
}

fn identityDamage(row: *const bound_stores.BoundStoreRow, path: []const u8, buffer: []u8) Error!?Damage {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    var store = try cwal_set.openQuietly(path_z);
    defer store.deinit();
    if (!try metadata.tableExists(&store, "_zova_meta")) return .{ .text = "is no store's file" };
    const role = try metadata.metadataValueAlloc(allocator, &store, "store_role");
    defer if (role) |text| allocator.free(text);
    const id = try metadata.metadataValueAlloc(allocator, &store, "store_id");
    defer if (id) |text| allocator.free(text);
    if (role == null or id == null) return .{ .text = "is no store's file" };
    if (!std.mem.eql(u8, role.?, row.kind.role()) or !std.mem.eql(u8, id.?, row.store_id)) return .{ .text = "is another store's file" };
    bound_stores.validateStoreAlone(&store, row, path) catch |err| switch (err) {
        error.BoundStoreInvalid => return .{ .text = "is a file of this store, but not as this database bound it" },
        error.NotZovaDatabase, error.UnsupportedZovaVersion => return .{ .text = std.fmt.bufPrint(buffer, "lacks what a store of this version has ({t})", .{err}) catch unreachable },
        else => return err,
    };
    return null;
}

/// The size that the header gives, if a version of SQLite that keeps it wrote
/// the file last.
fn declaredSize(header: *const [100]u8) ?u64 {
    const change = std.mem.readInt(u32, header[24..28], .big);
    const valid_for = std.mem.readInt(u32, header[92..96], .big);
    const pages = std.mem.readInt(u32, header[28..32], .big);
    if (change != valid_for or pages == 0) return null;
    const raw = std.mem.readInt(u16, header[16..18], .big);
    return @as(u64, pages) * if (raw == 1) 65536 else @as(u64, raw);
}

fn hasWal(path: []const u8) bool {
    if (!cwal_set.available) unreachable;
    return @import("../cwal/cwal.zig").hasFrames(path) catch false;
}
