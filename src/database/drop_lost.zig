//! Remove bound stores whose files are lost from a CWAL set (#630;
//! notes/cwal-store-file-safety.md section 4.2). `dropLostStores` opens the
//! set without them, lets the normal recovery and checks run on the other
//! members, removes the stores from main's list in one commit, and closes.
//!
//! Recovery counts a commit that wrote a lost store as complete if every
//! other member of it has the commit (`cwal.Lost`). The markers that name a
//! lost store keep the set from opening without it, so the commit also
//! writes its own marker into main and into each store whose newest marker
//! names one, as an unbind does (`cwal_set.markersNaming`).
//!
//! A prepared transaction that wrote a lost store, or that holds a member
//! that the commit writes, needs the caller's decision (`Plan`). The commit
//! carries it out: it applies the images of the other members, and records
//! every outcome in main, since the store that would have it can be lost.

const std = @import("std");
const sqlite = @import("../sqlite.zig");
const bound_stores = @import("bound_stores.zig");
const cwal_set = @import("cwal_set.zig");
const filesystem = @import("filesystem.zig");
const paths = @import("paths.zig");
const relocate = @import("relocate.zig");

const Error = @import("types.zig").Error;
const StoreKind = bound_stores.StoreKind;
const LostStore = bound_stores.LostStore;
const StoreMove = bound_stores.StoreMove;
const PreparedChoice = @import("types.zig").PreparedChoice;
const DropLostStoresOptions = @import("types.zig").DropLostStoresOptions;
const max_stores = @import("types.zig").max_bound_store_slot;
const available = cwal_set.available;
const mutated = cwal_set.mutated;
const cwal = if (available) @import("../cwal/cwal.zig") else struct {};
const allocator = std.heap.c_allocator;

/// The drop an open runs for (`cwal_set.open`).
pub const Drop = struct {
    engine: if (available) cwal.Lost else void = undefined,
    stores: []const LostStore,
    prepared: []const PreparedChoice,
    /// The stores that the same open relocates (`relocate.Relocation`).
    moves: []const StoreMove,
    /// Why `verify` refused the open.
    refusal: ?Error = null,

    pub fn init(stores: []const LostStore, options: DropLostStoresOptions) Drop {
        return .{ .engine = .{ .verify = verify }, .stores = stores, .prepared = options.prepared, .moves = options.moves };
    }

    /// The error of an open that `verify` stopped, with its detail; null if
    /// another check failed the open.
    pub fn refusedError(self: *const Drop) ?Error {
        return if (self.engine.refused) self.refusal else null;
    }

    /// Slots of the stores that this open leaves out, as a mask.
    pub fn slots(self: *const Drop) u32 {
        return self.engine.slots;
    }
};

/// The checks of the arguments.
pub fn checkArguments(stores: []const LostStore, options: DropLostStoresOptions) Error!void {
    if (stores.len == 0 or stores.len > max_stores) return error.InvalidArgument;
    for (stores, 0..) |store, i| {
        if (!bound_stores.isValidStoreName(store.name)) return error.InvalidArgument;
        for (stores[0..i]) |other| {
            if (other.kind == store.kind and std.mem.eql(u8, other.name, store.name)) return error.InvalidArgument;
        }
    }
    for (options.moves) |move| for (stores) |store| if (findMove(&.{move}, store.kind, store.name) != null) {
        filesystem.setDetail(error.InvalidArgument, "the {s} \"{s}\" is named as lost and with a new path; nothing was changed", .{ store.kind.role(), store.name });
        return error.InvalidArgument;
    };
    for (options.prepared, 0..) |choice, i| {
        if (std.mem.allEqual(u8, &choice.xid, 0)) return error.InvalidArgument;
        for (options.prepared[0..i]) |other| if (std.mem.eql(u8, &other.xid, &choice.xid)) {
            filesystem.setDetail(error.InvalidArgument, "the prepared transaction {x} is named twice; nothing was changed", .{&choice.xid});
            return error.InvalidArgument;
        };
    }
    if (options.confirm_data_loss) return;
    filesystem.setDetail(error.InvalidArgument, "removing a lost store gives up all of its data for good and needs an explicit confirmation; nothing was changed. A backup made before the loss is better, if there is one", .{});
    return error.InvalidArgument;
}

/// Refuse a store with a file before the set is opened, which would fail with
/// an error of its own if the file is no database. Main's database file
/// without its WAL can lack a row, or be torn; `verify` reads through the WAL.
pub fn precheck(main_path: [:0]const u8, stores: []const LostStore) Error!void {
    var db = cwal_set.openImmutable(main_path) catch return;
    defer db.deinit();
    var rows = bound_stores.loadBoundStoreRows(allocator, &db) catch return;
    defer rows.deinit(allocator);
    for (stores) |store| for (rows.items) |*row| {
        if (row.kind == store.kind and std.mem.eql(u8, row.name, store.name)) try refusePresent(row.kind, row.name, row.path);
    };
}

/// `cwal.Lost.verify`: recovery owns every member through `owners` and has
/// changed nothing yet.
fn verify(engine: *cwal.Lost, _: *cwal.Conn, owners: []const ?*sqlite.c.sqlite3) cwal.Error!void {
    const self: *Drop = @fieldParentPtr("engine", engine);
    verifyAll(self, owners) catch |err| {
        self.refusal = err;
        return error.ProtocolViolation;
    };
}

fn verifyAll(self: *Drop, owners: []const ?*sqlite.c.sqlite3) Error!void {
    var main: sqlite.Database = .{ .handle = owners[0] orelse return error.ReadOnly };
    // The rows through main's WAL and any override.
    var rows = try bound_stores.loadBoundStoreRows(allocator, &main);
    defer rows.deinit(allocator);
    var slots: u32 = 0;
    self.engine.unlisted = false;
    for (self.stores) |store| {
        const row = for (rows.items) |*row| {
            if (row.kind == store.kind and std.mem.eql(u8, row.name, store.name)) break row;
        } else {
            // The error of the open, unless recovery takes back the unbind
            // that removed the row.
            self.engine.unlisted = true;
            self.refusal = notBound(store, self.moves);
            continue;
        };
        try refusePresent(row.kind, row.name, row.path);
        slots |= @as(u32, 1) << @intCast(row.slot);
    }
    for (rows.items) |*row| {
        if (slots & (@as(u32, 1) << @intCast(row.slot)) != 0) continue;
        if (findMove(self.moves, row.kind, row.name) != null) continue;
        switch (paths.presence(row.path)) {
            .absent => {},
            .present => continue,
            .unknown => return refuseUnknown(row.kind, row.name, row.path),
        }
        const err = if (paths.ensurePathExists(row.path)) |_| error.Busy else |e| e;
        filesystem.setDetail(err, "the {s} \"{s}\" is not at its recorded path {s} either; nothing was changed. If it is lost too, name every lost store in one call; if it was moved, name its new path in the same call", .{ row.kind.role(), row.name, row.path });
        return err;
    }
    self.engine.slots = slots;
}

fn findMove(moves: []const StoreMove, kind: StoreKind, name: []const u8) ?*const StoreMove {
    for (moves) |*move| if (move.kind == kind and std.mem.eql(u8, move.name, name)) return move;
    return null;
}

/// `moves`: an earlier call can have ended after its commit, but before the
/// set forgot the former path of one of them (`save`).
fn notBound(store: LostStore, moves: []const StoreMove) Error {
    const relocate_them = if (moves.len == 0) "" else ". If the set does not open because a store that --relocate names is looked for at its former path, give its new path to zova relocate-stores";
    filesystem.setDetail(error.BoundStoreNotFound, "the set has no {s} \"{s}\"; nothing was changed; an earlier call may have removed it{s}", .{ store.kind.role(), store.name, relocate_them });
    return error.BoundStoreNotFound;
}

/// A store with a file at its recorded path is not lost, whatever the file
/// holds: only the caller can say that it is of no use. Nor is one lost whose
/// path does not answer (#922).
fn refusePresent(kind: StoreKind, name: []const u8, path: []const u8) Error!void {
    switch (paths.presence(path)) {
        .absent => return,
        .present => {},
        .unknown => return refuseUnknown(kind, name, path),
    }
    filesystem.setDetail(error.BoundStoreExists, "there is a file at {s}, the recorded path of the {s} \"{s}\", so the store is not lost; nothing was changed. To remove a store that still opens, unbind it; if the store was moved and this is another file, relocate it to its new path; if this file is not the store and the store is lost, move it away first", .{ path, kind.role(), name });
    return error.BoundStoreExists;
}

fn refuseUnknown(kind: StoreKind, name: []const u8, path: []const u8) Error {
    filesystem.setDetail(error.CantOpen, "the system does not say whether there is a file at {s}, the recorded path of the {s} \"{s}\", so the store may not be lost; nothing was changed. " ++ paths.unknown_advice, .{ path, kind.role(), name });
    return error.CantOpen;
}

/// Remove the stores from the set that `conn` opened without them, in one
/// commit, and return their rows. `Busy`, with nothing changed, while another
/// handle has the set open or a prepared transaction is in the way. The same
/// commit saves the paths of `relocation`, which the set was opened with.
pub fn save(result_allocator: std.mem.Allocator, conn: *cwal_set.Conn, db: *sqlite.Database, drop: *const Drop, relocation: ?*const relocate.Relocation) Error!bound_stores.BoundStoreRows {
    if (!available) return error.UnsupportedZovaVersion;
    if (!cwal_set.isWriter(conn)) return error.ReadOnly;
    cwal_set.hit("drop-opened");
    // The open holds the set alone already, unless it finished a stopped
    // change of the set's replication.
    if (!conn.alone_held and !(conn.holdAloneOverPrepares() catch |err| return cwal_set.mapError(err))) return error.Busy;
    // Not if the stores stay: another handle would then share the set with the
    // torn commit, and copy it into main when it closes last.
    defer if (!conn.lost_pending or mutated("lost-released-early")) conn.releaseAlone() catch {};
    const lost = drop.slots();
    // The rows that recovery left, not those that `verify` read before it.
    var rows = try bound_stores.loadBoundStoreRows(result_allocator, db);
    errdefer rows.deinit(result_allocator);
    var keep: [max_stores]bool = @splat(false);
    for (rows.items, 0..) |*row, i| {
        keep[i] = lost & (@as(u32, 1) << @intCast(row.slot)) != 0;
        // The file may have come back since recovery looked.
        if (keep[i]) try refusePresent(row.kind, row.name, row.path);
    }
    try rows.retain(result_allocator, keep[0..rows.items.len]);
    for (drop.stores) |store| {
        for (rows.items) |*row| {
            if (row.kind == store.kind and std.mem.eql(u8, row.name, store.name)) break;
        } else return notBound(store, drop.moves);
    }
    // Nothing else can commit now, so the markers are read outside the
    // transaction, which declares only what it writes.
    var naming: u32 = 0;
    for (rows.items) |*row| naming |= try cwal_set.markersNaming(conn, db, row.slot);
    var plan: Plan = .{};
    try plan.make(conn, db, drop.prepared, lost, naming);
    // Before the commit, and synced: a crash between them leaves a history
    // that is interrupted for nothing, not one that goes on without the
    // commit.
    if (!mutated("drop-history-late")) try cwal_set.interruptHistory(conn, @ctz(lost));
    // Nor does an open refuse any more the changed files that the caller
    // accepts. After the commit this would be too late: it can write into
    // the WAL of such a file, which `relocateStores` then refuses.
    if (relocation != null) conn.acceptChanged() catch |err| return cwal_set.mapError(err);
    const lives = conn.liveNow();
    var committed = false;
    // Main still has the stores at the old paths then, where another file can
    // be (#931).
    errdefer if (!committed and relocation != null) conn.liveBack(conn.changed, &lives, false);
    if (relocation != null and !mutated("drop-accepts-late")) {
        conn.acceptedSaved() catch |err| return cwal_set.mapError(err);
        // The commit writes no database file. A death before it leaves the
        // stamps of the accepted files, so no other one is taken at the old
        // paths.
        if (!mutated("drop-stamps-late")) conn.acceptedStamped();
    }
    // No checkpoint before the commit (`Conn.lost_pending`): a commit of main
    // that a lost store lacks must stay in main's WAL until then. If the
    // store comes back before, an open rolls that commit back.
    if (mutated("drop-checkpoints-early")) _ = conn.checkpointMember(0) catch false;
    cwal_set.hit("drop-interrupted");

    if (mutated("drop-keeps-markers")) naming = 0;
    const written = naming | plan.written;
    {
        // The set is this handle's alone, and `plan` has a decision for each
        // prepared transaction that holds a member written here.
        conn.hold_exempt = true;
        defer conn.hold_exempt = false;
        try db.beginDeclared(.{ .read = 1 | written, .write = 1 | written });
        errdefer db.rollback() catch {};
        // The images first: SQL can follow them, but they cannot follow SQL.
        try plan.apply(conn, lost);
        // Main gets a marker also if no store does (`Conn.writeMarkers`).
        cwal_set.setMarkerExtra(conn, if (mutated("drop-main-unmarked")) naming else 1 | written);
        for (rows.items) |*row| try bound_stores.deleteBoundStoreRow(db, row.kind, row.name);
        if (relocation) |r| try relocate.updateRows(db, r.moves);
        // `-cwal-snap` has the size and time that the lost files must have. If
        // the commit tears, a store that comes back is still checked; once it
        // is whole, the set ignores the file.
        errdefer for (rows.items) |*row| cwal_set.storeStays(conn, row.slot);
        for (rows.items) |*row| try cwal_set.storeLeaving(conn, row.slot);
        try db.commit();
        committed = true;
    }
    conn.lostRemoved();
    if (relocation != null and mutated("drop-stamps-late")) conn.acceptedStamped();
    cwal_set.hit("drop-durable");
    // The stores are removed. What follows also happens at the next open or
    // checkpoint, so a failure is not the caller's.
    cwal_set.hit("drop-committed");
    _ = conn.checkpointMember(0) catch false;
    cwal_set.hit("drop-checkpointed");
    cwal_set.forgetLost(conn, lost);
    // The files and holds of the transactions that are resolved now.
    conn.sweepResolved();
    conn.sweepRetired();
    if (relocation) |r| {
        cwal_set.dropMovedOverrides(conn, r.slots[0..r.moves.len]) catch |err| {
            filesystem.setDetail(err, "the lost stores were removed and the new paths saved, but the set still looks for the moved stores at their old paths; relocate them to the same new paths again", .{});
            return err;
        };
        conn.unsaved = 0;
    }
    return rows;
}

/// What becomes of each prepared transaction that the caller named.
const Plan = struct {
    steps: [if (available) cwal.max_holds else 0]Step = undefined,
    len: usize = 0,
    /// The members that `apply` writes images into.
    written: u32 = 0,

    const Step = struct {
        xid: [16]u8,
        commit: bool,
        /// Without: only the outcome is left to record.
        images: bool,
    };

    /// Refuse, with nothing changed, unless the caller has decided on every
    /// prepared transaction that wrote a lost store or holds a member that
    /// the removal writes, and each decision can be carried out. The set is
    /// this handle's alone, so that this stays true.
    fn make(plan: *Plan, conn: *cwal_set.Conn, db: *sqlite.Database, choices: []const PreparedChoice, lost: u32, naming: u32) Error!void {
        conn.beginRead(0) catch |err| return cwal_set.mapError(err);
        defer conn.rollbackOpen();
        try refuseUndecided(conn, db, choices, lost, naming);
        for (choices) |choice| {
            const commit = choice.decision == .commit;
            const recorded = conn.recordedOutcome(choice.xid) catch |err| return cwal_set.mapError(err);
            if (recorded != .unknown) {
                // Only its file and hold can be left (`Conn.sweepResolved`).
                if ((recorded == .committed) != commit) return refuseDecided(choice.xid, recorded == .committed);
                continue;
            }
            for (conn.holdsNow()) |hold| {
                if (hold.state != 0 and std.mem.eql(u8, &hold.xid, &choice.xid)) break;
            } else {
                filesystem.setDetail(error.InvalidArgument, "the set has no prepared transaction {x}; nothing was changed", .{&choice.xid});
                return error.InvalidArgument;
            }
            var sc = try readFile(conn, &choice.xid);
            defer sc.deinit();
            const rest = sc.without(lost);
            const committed = try committedInRest(conn, db, &rest);
            if (committed and !commit) return refuseDecided(choice.xid, true);
            const images = commit and !committed and rest.nmembers != 0;
            if (images) conn.checkTranslatable(&rest) catch |err| {
                if (err == error.MemberChanged) filesystem.setDetail(error.PreparedMemberChanged, "the prepared transaction {x} no longer matches the files that it wrote, so it cannot be committed; nothing was changed. Abort it, or restore a backup", .{&choice.xid});
                return cwal_set.mapError(err);
            };
            if (images) plan.written |= rest.wmask;
            plan.steps[plan.len] = .{ .xid = choice.xid, .commit = commit, .images = images };
            plan.len += 1;
        }
    }

    /// In the transaction that removes the stores, before its SQL.
    fn apply(plan: *const Plan, conn: *cwal_set.Conn, lost: u32) Error!void {
        for (plan.steps[0..plan.len]) |*step| {
            if (!step.images) continue;
            var sc = try readFile(conn, &step.xid);
            defer sc.deinit();
            conn.applyPrepared(&sc.without(lost)) catch |err| return cwal_set.mapError(err);
        }
        for (plan.steps[0..plan.len]) |*step| conn.recordInMain(&step.xid, step.commit, plan.written) catch |err| return cwal_set.mapError(err);
    }
};

fn readFile(conn: *cwal_set.Conn, xid: *const [16]u8) Error!cwal.Conn.Sidecar {
    return (cwal.Conn.readSidecar(conn.paths[0], xid) catch |err| return cwal_set.mapError(err)) orelse {
        filesystem.setDetail(error.CommitSetNeedsRepair, "the file of the prepared transaction {x} is gone, and no outcome is recorded; nothing was changed", .{xid});
        return error.CommitSetNeedsRepair;
    };
}

/// Whether the prepare has committed in the members of `rest`, though only a
/// lost store had its outcome: their newest marker is then the prepare's,
/// since its hold let nothing else commit there. Recovery leaves no commit
/// that only some of them have.
// badbox-ignore zig/statement-prepare-inside-loop: one statement for each file, whose schema name it has
fn committedInRest(conn: *cwal_set.Conn, db: *sqlite.Database, rest: *const cwal.Conn.Sidecar) Error!bool {
    var have: usize = 0;
    for (rest.members[0..rest.nmembers]) |member| {
        var sql_buffer: [128]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&sql_buffer, "select txn from {s}._zova_cwal_marker where k = 0", .{conn.schemas[member.slot]}, 0) catch return error.Misuse;
        var stmt = try db.prepare(sql);
        defer stmt.deinit();
        if (try stmt.step() != .row) return error.CommitSetNeedsRepair;
        have += @intFromBool(@as(u64, @bitCast(stmt.columnInt64(0))) == rest.num);
    }
    if (have == 0 or mutated("drop-applies-again")) return false;
    if (have == rest.nmembers) return true;
    filesystem.setDetail(error.CommitSetNeedsRepair, "the prepared transaction {x} is committed in only some of the files that it wrote; nothing was changed", .{&rest.xid});
    return error.CommitSetNeedsRepair;
}

fn refuseDecided(xid: [16]u8, committed: bool) Error {
    filesystem.setDetail(error.InvalidArgument, "the prepared transaction {x} was already {s}; nothing was changed", .{ &xid, if (committed) "committed" else "aborted" });
    return error.InvalidArgument;
}

/// `Busy`, naming each prepared transaction that is in the way of the removal
/// and not in `choices`. One that is in no way of it stays as it is.
fn refuseUndecided(conn: *cwal_set.Conn, db: *sqlite.Database, choices: []const PreparedChoice, lost: u32, naming: u32) Error!void {
    var buffer: [800]u8 = undefined;
    var list: std.Io.Writer = .fixed(&buffer);
    for (conn.holdsNow()) |hold| {
        if (hold.state == 0) continue;
        for (choices) |choice| {
            if (std.mem.eql(u8, &choice.xid, &hold.xid)) break;
        } else {
            const holds = hold.wmask | hold.rmask;
            const reason = if (hold.wmask & lost != 0)
                "wrote a lost store"
            else if (holds & 1 != 0)
                "holds main"
            else if (holds & naming != 0)
                "holds a store that the removal must write"
            else
                continue;
            if ((conn.recordedOutcome(hold.xid) catch |err| return cwal_set.mapError(err)) != .unknown) continue;
            const committed = hold.wmask & lost != 0 and committed: {
                var sc = try readFile(conn, &hold.xid);
                defer sc.deinit();
                break :committed try committedInRest(conn, db, &sc.without(lost));
            };
            list.print("{s}{x} ({s}{s})", .{ if (list.end == 0) "" else ", ", &hold.xid, reason, if (committed) "; already committed in the other files" else "" }) catch {};
        }
    }
    if (list.end == 0) return;
    filesystem.setDetail(error.Busy, "prepared transactions are in the way: {s}; nothing was changed. Name each one with its coordinator's decision in the same call: a commit keeps only what it wrote outside the lost stores, an abort nothing", .{list.buffered()});
    return error.Busy;
}
