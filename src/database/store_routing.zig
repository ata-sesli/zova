//! The one store-path resolver (#402; experiments/2.0-feasibility
//! r3-decisions 7.2 and 7.6): every path that maps a bound store to its file
//! goes through `resolve`.
//!
//! A store's file is main's `_zova_bound_stores.path`, unless the node
//! state (`<main>-node`, src/cwal/node_state.zig) holds an override for its
//! slot whose key (slot, role, name, store id, bound-set id) matches the row
//! in every field. Then it is the override's path, relative to main's
//! directory. An override whose row changed (a rebind or an unbind) is
//! inert: the row is a different store, which main's path names.
//!
//! The node state is read once per connection and kept with it
//! (`sqlite3_set_clientdata`). Overrides change only by a promotion, which
//! no other handle sees, and by path adoption, which by invariant P leaves
//! every resolved file as it was.

const std = @import("std");
const sqlite = @import("../sqlite.zig");
const c = sqlite.c;

const Error = @import("types.zig").Error;
const filesystem = @import("filesystem.zig");
const StoreMove = @import("bound_stores.zig").StoreMove;
const available = @import("cwal_set.zig").available;
const mutated = @import("cwal_set.zig").mutated;
pub const node_state = if (available) @import("../cwal/node_state.zig") else struct {
    pub const State = void;
    pub const Override = void;
};

const clientdata_key = "_zova_routing";

pub const Routing = struct {
    /// Main's path, as the set was opened.
    main_path: []u8,
    /// Main's directory, canonical (`realpath`) where it resolves, without
    /// a trailing separator. Every handle joins an override to the same
    /// directory string, and path adoption writes that same string into
    /// main's row (#406): the CWAL handles compare member paths as strings.
    main_dir: []u8,
    node: ?*node_state.State = null,
    /// New files of moved stores, which take the place of the recorded ones
    /// (`relocate.zig`). The caller's memory: it outlives the connection.
    moves: []const StoreMove = &.{},

    pub fn deinit(self: *Routing) void {
        if (available) if (self.node) |n| std.heap.c_allocator.destroy(n);
        std.heap.c_allocator.free(self.main_dir);
        std.heap.c_allocator.free(self.main_path);
        std.heap.c_allocator.destroy(self);
    }
};

/// The node state of the set whose main file is `main_path`, mapped to Zova
/// errors; null when there is none.
pub fn readNodeState(main_path: []const u8) Error!?node_state.State {
    if (!available) return null;
    return node_state.read(main_path) catch |err| return nodeStateError(main_path, err);
}

pub fn nodeStateError(main_path: []const u8, err: anyerror) Error {
    return switch (err) {
        error.NodeStateCorrupt => blk: {
            filesystem.setDetail(error.CommitSetNeedsRepair, "the node state {s}-node is damaged", .{main_path});
            break :blk error.CommitSetNeedsRepair;
        },
        error.UnsupportedZovaVersion => error.UnsupportedZovaVersion,
        error.Busy => error.Busy,
        else => error.CantOpen,
    };
}

/// Read the routing of the set whose main file is `main_path`.
pub fn load(main_path: []const u8) Error!*Routing {
    const allocator = std.heap.c_allocator;
    const self = allocator.create(Routing) catch return error.NoMemory;
    errdefer allocator.destroy(self);
    const owned_path = allocator.dupe(u8, main_path) catch return error.NoMemory;
    errdefer allocator.free(owned_path);
    self.* = .{ .main_path = owned_path, .main_dir = try canonicalDir(main_path) };
    errdefer allocator.free(self.main_dir);
    if (available) {
        if (try readNodeState(main_path)) |state| {
            const node = allocator.create(node_state.State) catch return error.NoMemory;
            node.* = state;
            self.node = node;
        }
    }
    return self;
}

/// Main's directory as `realpath` gives it, or as `main_path` spells it
/// where it does not resolve (no realpath on the target, or no directory).
fn canonicalDir(main_path: []const u8) Error![]u8 {
    const allocator = std.heap.c_allocator;
    const dir = std.fs.path.dirname(main_path) orelse ".";
    if (comptime available) {
        const os = @import("../cwal/cwal.zig").os;
        var dir_buffer: os.PathBuf = undefined;
        if (std.fmt.bufPrintSentinel(&dir_buffer, "{s}", .{dir}, 0)) |dir_z| {
            var resolved_buffer: os.PathBuf = undefined;
            if (os.realPath(dir_z.ptr, &resolved_buffer)) |resolved| {
                return allocator.dupe(u8, resolved) catch error.NoMemory;
            }
        } else |_| {}
    }
    return allocator.dupe(u8, dir) catch error.NoMemory;
}

/// Give `db`, a connection to the main file `main_path`, that set's routing
/// with `moves`.
pub fn attachMoves(db: *sqlite.Database, main_path: []const u8, moves: []const StoreMove) Error!void {
    const routing = try load(main_path);
    routing.moves = moves;
    try attach(db.handle, routing);
}

fn destroyRouting(value: ?*anyopaque) callconv(.c) void {
    const self: *Routing = @ptrCast(@alignCast(value orelse return));
    self.deinit();
}

/// Keep `routing` with the connection `db`, replacing any it had; the
/// connection frees it when it closes.
pub fn attach(db: *c.sqlite3, routing: *Routing) Error!void {
    // SQLite calls `destroyRouting` if this fails, too.
    if (c.sqlite3_set_clientdata(db, clientdata_key, routing, destroyRouting) != c.SQLITE_OK) return error.NoMemory;
}

/// Drop the routing kept with `db`; the next `forConnection` reads it again.
pub fn forget(db: *c.sqlite3) void {
    _ = c.sqlite3_set_clientdata(db, clientdata_key, null, null);
}

/// The routing of the set `db` has open as main, read and kept on first use.
pub fn forConnection(db: *c.sqlite3) Error!*const Routing {
    if (c.sqlite3_get_clientdata(db, clientdata_key)) |p| return @ptrCast(@alignCast(p));
    const name = c.sqlite3_db_filename(db, "main");
    const main_path: []const u8 = if (name) |n| std.mem.span(n) else "";
    // An in-memory or temporary main has no node state.
    const routing = try load(if (main_path.len == 0) "./" else main_path);
    try attach(db, routing);
    return routing;
}

/// The key of a binding row and the path it holds.
pub const Row = struct {
    slot: u8,
    role: []const u8,
    name: []const u8,
    store_id: []const u8,
    bound_set_id: []const u8,
    path: []const u8,
};

/// The file of the store `row` names: its move's; else an override's path,
/// joined to main's directory, where one matches the row in every field;
/// else the row's.
pub fn resolve(routing: *const Routing, row: Row, buffer: []u8) Error![]const u8 {
    for (routing.moves) |move| {
        if (std.mem.eql(u8, move.kind.role(), row.role) and std.mem.eql(u8, move.name, row.name)) return move.path;
    }
    if (!available) return row.path;
    if (mutated("route-no-override")) return row.path;
    const o = matching(routing, row) orelse return row.path;
    return overridePath(routing, o, buffer);
}

/// The file an override names: its relative path joined to main's
/// (canonical) directory. Path adoption writes exactly this into main's
/// row, so the resolver returns the same string before and after it
/// (invariant P).
pub fn overridePath(routing: *const Routing, o: *const node_state.Override, buffer: []u8) Error![]const u8 {
    return std.fmt.bufPrint(buffer, "{s}/{s}", .{ routing.main_dir, o.path() }) catch error.CantOpen;
}

/// The override that applies to `row`, if any.
pub fn matching(routing: *const Routing, row: Row) ?*const node_state.Override {
    if (!available) return null;
    const node = routing.node orelse return null;
    const o = node.findOverride(row.slot) orelse return null;
    return if (keyMatches(o, row)) o else null;
}

/// Whether the override `o` applies to `row`: every key field matches.
pub fn keyMatches(o: *const node_state.Override, row: Row) bool {
    if (!available) return false;
    if (o.slot != row.slot) return false;
    if (!std.mem.eql(u8, o.kind.role(), row.role)) return false;
    if (!std.mem.eql(u8, o.name(), row.name)) return false;
    if (!hexEquals(&o.store_id, row.store_id) and !mutated("route-any-store")) return false;
    if (!hexEquals(&o.bound_set_id, row.bound_set_id)) return false;
    return true;
}

/// Whether the 64 hexadecimal characters `text` (either case) are `raw`.
fn hexEquals(raw: *const [32]u8, text: []const u8) bool {
    if (text.len != 64) return false;
    var decoded: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&decoded, text) catch return false;
    return std.mem.eql(u8, &decoded, raw);
}

/// The node state kept with `db`'s routing (null: the set has none). The
/// copy changes only through `storeNode`.
pub fn nodeOf(db: *c.sqlite3) Error!?node_state.State {
    if (!available) return null;
    const routing = try forConnection(db);
    return if (routing.node) |n| n.* else null;
}

/// Write `state` as the node state of the set whose main file is
/// `main_path` (`node_state.write`), and keep it with `db`'s routing.
pub fn storeNode(db: *c.sqlite3, main_path: []const u8, state: *const node_state.State) Error!void {
    if (!available) unreachable;
    node_state.write(main_path, state) catch |err| return nodeStateError(main_path, err);
    const routing: *Routing = @constCast(try forConnection(db));
    if (routing.node) |n| {
        n.* = state.*;
    } else {
        const n = std.heap.c_allocator.create(node_state.State) catch return error.NoMemory;
        n.* = state.*;
        routing.node = n;
    }
}

/// Read the node state again from its file and keep it with `db`'s
/// routing: another handle may have written it since (history adoption).
pub fn reloadNode(db: *c.sqlite3) Error!?node_state.State {
    if (!available) return null;
    const routing: *Routing = @constCast(try forConnection(db));
    const fresh = try readNodeState(routing.main_path);
    if (fresh) |state| {
        if (routing.node) |n| {
            n.* = state;
        } else {
            const n = std.heap.c_allocator.create(node_state.State) catch return error.NoMemory;
            n.* = state;
            routing.node = n;
        }
    }
    return fresh;
}
