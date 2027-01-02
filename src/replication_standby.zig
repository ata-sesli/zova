//! A replication standby's apply and redo (#363; notes/zova-2.0-replication-
//! design.md 4.2, feasibility B8).
//!
//! `Applier` owns the standby: its sidecar (src/replication_sidecar.zig) and
//! a dedicated CWAL connection in replica mode (`cwal.Options.replica`) that
//! has the page module (`zova_page_apply`, src/zova_sqlite.c) registered.
//!
//! Member files: main is the standby's main path; the member in slot `s`
//! with incarnation `i` is `<main>-standby/members/<s>-<i>.zova`, so a slot
//! that gets another member gets another file (P-R8).
//!
//! Applying envelope k:
//! 1. each bootstrap entry is written into its new member file, which no
//!    open set lists yet, and synced with its directory; then each
//!    `prepared` record, its stores checked, goes to the record store
//!    (#416), synced, named by no apply record yet;
//! 2. if the slots or incarnations changed, the connection is reopened on
//!    the new members;
//! 3. a declared transaction on exactly the members with page records or a
//!    truncation, one row per page into `temp.zova_page_apply`, then one
//!    truncation row per member that shrinks, then COMMIT (synchronous
//!    FULL);
//! 4. `sqlite3_db_release_memory`, so no stale decoded page survives
//!    (feasibility X5);
//! 5. the apply record names k and the prepared transactions open at it,
//!    which alone makes them this standby's; the record files of those k
//!    resolved are deleted.
//!
//! Recovery (`open`): the connection opens on the record's members, and CWAL
//! recovery ignores markers in replica mode; then every stored envelope
//! after the record is applied again in order (redo). A crash anywhere
//! leaves invariant I of B8 intact, so redo converges, also when it is
//! itself interrupted.
//!
//! Promotion (`Applier.promote`, #365, design F12) turns the standby into an
//! ordinary set that opens read-write; see `promote` for its steps.

const std = @import("std");
const c = @import("sqlite_c");
const cwal = @import("cwal/cwal.zig");
const max_path_bytes = @import("cwal/path_limit.zig").max_path_bytes;
const os = cwal.os;
const format = @import("replication_format.zig");
const sidecar_module = @import("replication_sidecar.zig");
const cwal_set = @import("database/cwal_set.zig");
const map_module = @import("replication_map.zig");
const commit_protocol = @import("database/commit_protocol.zig");
const replication_identity = @import("database/replication_identity.zig");
const node_state = @import("cwal/node_state.zig");
const filesystem = @import("database/filesystem.zig");
const isMissingPath = @import("database/paths.zig").isMissingPath;

const Sidecar = sidecar_module.Sidecar;
pub const Cut = sidecar_module.Cut;
pub const Member = sidecar_module.Member;
pub const Position = sidecar_module.Position;
pub const Record = sidecar_module.Record;

extern fn zova_page_apply_register(db: ?*c.sqlite3) c_int;

pub const Error = sidecar_module.Error || cwal.Error || error{
    /// `receive` or `apply` on a standby whose promotion started: call
    /// `promote` again to finish it.
    Promoting,
    /// Main, or a member file, is empty beside its WAL
    /// (database/emptied_file.zig).
    NotZovaDatabase,
    CommitSetNeedsRepair,
};

pub const members_name = map_module.members_name;

/// A promoted standby's sidecar directory is renamed `<main>-stores`
/// (#365); its member files stay in `members/` there.
pub const promoted_dir_suffix = "-stores";

/// The promotion's fence (#365): `<main>-standby/promote`, created before
/// the promotion's commit. While it exists the standby takes no envelope,
/// applies none and opens no reader; `promote` finishes the promotion.
pub const fence_name = "promote";

/// Whether the standby whose main file is `main_path` is being promoted.
pub fn promoting(main_path: []const u8) bool {
    var buffer: [max_path_bytes]u8 = undefined;
    const path = fencePath(&buffer, main_path) catch return false;
    return os.exists(path);
}

fn fencePath(buffer: []u8, main_path: []const u8) Error![:0]u8 {
    return std.fmt.bufPrintSentinel(buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/" ++ fence_name, .{main_path}, 0) catch error.Io;
}

/// Test fault injection: the apply fails with `Io` at this point of
/// envelope `k`, leaving the files as a crash there would.
pub const Point = enum {
    /// Bootstrap files written, nothing committed.
    after_bootstrap,
    /// Every page row inserted, before COMMIT.
    before_commit,
    /// Committed, before the apply record.
    after_commit,
};

/// The path of the member in `slot` with `incarnation`.
pub const memberPath = map_module.memberPath;

/// Create a standby at `main_path` from the bootstrap in `bootstrap_dir`:
/// `position` (`encodeBootstrapPosition`: the history, `k` and the cut) and
/// `<slot>.zova` for each member of the cut, main's being `0.zova`, each
/// exactly `db_pages` pages of `page_size` bytes.
///
/// `prepared` holds the transactions prepared at the cut; the standby's
/// record store gets them, and its apply record names them (#416).
///
/// Neither `main_path` (nor its `-wal`, `-shm` or prepared sidecars,
/// `-prep`) nor `<main>-standby` may exist (`DestinationExists`; `Io` if the
/// system does not say whether one of the first four does). The files
/// are copied and synced first, the apply record is written last (#302): a
/// crash or an error before it (`Busy` too, on Windows, from a file another
/// program keeps open) leaves a standby that needs a bootstrap, which the
/// caller deletes and creates again.
pub fn create(main_path: []const u8, bootstrap_dir: []const u8) Error!void {
    var buffer: [max_path_bytes]u8 = undefined;
    const position_path = std.fmt.bufPrintSentinel(&buffer, "{s}/" ++ sidecar_module.bootstrap_position_name, .{bootstrap_dir}, 0) catch return error.Io;
    var record = try readBootstrapPosition(position_path);
    var prepared = try BootstrapPrepared.read(bootstrap_dir, &record);
    defer prepared.deinit();
    record.open = prepared.open;

    for ([_][]const u8{ "", "-wal", "-shm", cwal.Conn.sidecar_dir_suffix }) |suffix| {
        const name = std.fmt.bufPrintSentinel(&buffer, "{s}{s}", .{ main_path, suffix }, 0) catch return error.Io;
        // Test mutation: sidecars of an older set at this path are kept.
        if (std.mem.eql(u8, suffix, cwal.Conn.sidecar_dir_suffix) and cwal.fault.mutated("create-prep-leftover-ok")) continue;
        // A file that is there after all would become the new standby's (#920).
        if (cwal.certain.exists(name, "new-standby") catch |err| return cwal.ioOrBusy(err)) return error.DestinationExists;
    }
    try Sidecar.createDir(main_path);

    var dir_buffer: [max_path_bytes]u8 = undefined;
    const sidecar_dir = try sidecar_module.dirPath(&dir_buffer, main_path);
    if (record.cut.len > 1) {
        var members_buffer: [max_path_bytes]u8 = undefined;
        const members_dir = std.fmt.bufPrintSentinel(&members_buffer, "{s}/" ++ members_name, .{sidecar_dir}, 0) catch return error.Io;
        sidecar_module.cellMkdir("standby", members_dir) catch return error.Io;
        for (record.cut.slice()[1..]) |member| {
            var to_buffer: [max_path_bytes]u8 = undefined;
            try copyBootstrapMember(bootstrap_dir, member, try memberPath(&to_buffer, main_path, member.slot, member.incarnation));
            sidecar_module.crashPoint("create-member");
        }
        try sidecar_module.cellSyncDir("standby", members_dir);
    }
    try sidecar_module.cellSyncDir("standby", sidecar_dir);
    try sidecar_module.writePrepared(sidecar_dir, record.history_id, record.k, prepared.records[0..prepared.len]);
    var main_buffer: [max_path_bytes]u8 = undefined;
    try copyBootstrapMember(bootstrap_dir, record.cut.members[0], try memberPath(&main_buffer, main_path, 0, record.cut.members[0].incarnation));
    sidecar_module.crashPoint("create-main");
    try sidecar_module.cellSyncDir("standby", sidecar_module.parentOf(sidecar_dir));
    // Before the apply record, so a standby with a record always has one.
    try writeStandbyNode(main_buffer[0..main_path.len :0], record.history_id);
    try Sidecar.createRecord(main_path, &record);
}

/// The standby's node state (#402): a node of its own, on main's
/// installation (main's file must exist), following `history_id`.
pub fn writeStandbyNode(main_path: [:0]const u8, history_id: [16]u8) Error!void {
    const id = cwal.fileId(main_path.ptr) orelse return error.Io;
    var node: node_state.State = .{ .node_id = node_state.newNodeId(), .install_dev = id.dev, .install_ino = id.ino, .install_btime = id.btime, .role = .standby, .current = history_id };
    try writeNode(main_path, &node);
}

/// `Busy` when another program keeps the node state open (Windows only).
fn writeNode(main_path: []const u8, node: *const node_state.State) Error!void {
    node_state.write(main_path, node) catch |err| return if (err == error.Busy) error.Busy else error.Io;
}

/// A standby opens only on the node that created it (#402, r3-decisions
/// 7.6): its node state says `standby` (or `promoting`, a promotion a
/// crash stopped before it renamed the standby, #406) and names main's
/// installation. A file-level
/// copy of a standby, or one without node state, is refused: its sidecar
/// and envelope store belong to the original, which a copy must not follow
/// the source as. Create the copy again from a bootstrap.
pub fn checkNode(main_path: []const u8) Error!void {
    if (cwal.fault.mutated("standby-copy-ok")) return;
    const read = node_state.read(main_path) catch |err| return switch (err) {
        error.UnsupportedZovaVersion => error.UnsupportedZovaVersion,
        error.NodeStateCorrupt => refuseCopy(main_path, "its node state is damaged"),
        else => error.Io,
    };
    const node = read orelse return refuseCopy(main_path, "it has no node state");
    if (node.role != .standby and node.role != .promoting) return refuseCopy(main_path, "its node state is not a standby's");
    var buffer: [max_path_bytes]u8 = undefined;
    const main_z = std.fmt.bufPrintSentinel(&buffer, "{s}", .{main_path}, 0) catch return error.Io;
    const id = cwal.fileId(main_z.ptr) orelse return error.Io;
    if (!node_state.sameInstallation(&node, id)) return refuseCopy(main_path, "it was copied, restored or moved from where it was created");
}

fn refuseCopy(main_path: []const u8, why: []const u8) Error {
    filesystem.setDetail(error.ReplicationNeedsBootstrap, "{s} cannot open as a standby: {s}; create it again from a bootstrap", .{ main_path, why });
    return error.ReplicationNeedsBootstrap;
}

/// The bootstrap's `prepared` file (#414): required, also with no record.
/// Every bootstrap an export writes has it, and no build without it
/// shipped one, so a bootstrap without it is incomplete
/// (`ReplicationNeedsBootstrap`), never one with no open prepare. It must
/// name the position's history and k, its records must pass the envelope's
/// record checks against the position's cut, and each must be of the
/// stores the bootstrap has (#416).
const BootstrapPrepared = struct {
    bytes: []u8 = &.{},
    records: [sidecar_module.max_open]format.PreparedView = undefined,
    len: usize = 0,
    open: sidecar_module.OpenSet = .{},

    fn read(bootstrap_dir: []const u8, record: *const Record) Error!BootstrapPrepared {
        var buffer: [max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buffer, "{s}/" ++ sidecar_module.bootstrap_prepared_name, .{bootstrap_dir}, 0) catch return error.Io;
        const fd = os.open(path, .{}) catch |err| {
            if (err != error.NotFound) return error.Io;
            // Test mutation: a missing file read as an empty open set.
            if (cwal.fault.mutated("bootprep-absent-ok")) return .{};
            filesystem.setDetail(error.ReplicationNeedsBootstrap, "{s} has no {s} file: export the bootstrap again", .{ bootstrap_dir, sidecar_module.bootstrap_prepared_name });
            return error.ReplicationNeedsBootstrap;
        };
        defer os.close(fd);
        const size = sidecar_module.fileSize(fd) orelse return error.Io;
        const bytes = std.heap.c_allocator.alloc(u8, std.math.cast(usize, size) orelse return error.NoMemory) catch return error.NoMemory;
        var out: BootstrapPrepared = .{ .bytes = bytes };
        errdefer out.deinit();
        try sidecar_module.readExact(fd, bytes, 0);
        var slots: u32 = undefined;
        var page_sizes: [format.max_slot + 1]u32 = undefined;
        record.cut.slotsAndPageSizes(&slots, &page_sizes);
        const view = format.decodeBootstrapPrepared(bytes, record.history_id, record.k, slots, &page_sizes) catch |err| return switch (err) {
            error.UnsupportedZovaVersion => error.UnsupportedZovaVersion,
            error.ReplicationFormatCorrupt => error.ReplicationNeedsBootstrap,
        };
        // Test mutation: open prepares dropped at import.
        if (cwal.fault.mutated("bootprep-open-dropped")) return out;
        var it = view.records();
        while (it.next()) |r| {
            out.records[out.len] = r.prepared;
            out.len += 1;
            var members = r.prepared.members();
            while (members.next()) |m| {
                var member_buffer: [max_path_bytes]u8 = undefined;
                const member_path = std.fmt.bufPrintSentinel(&member_buffer, "{s}/{d}.zova", .{ bootstrap_dir, m.slot }, 0) catch return error.Io;
                try checkStore(m, record.cut.find(m.slot).?.incarnation, if (m.slot == 0) null else try fileStoreId(member_path));
            }
        }
        out.open = .ofBootstrap(view);
        return out;
    }

    fn deinit(self: *BootstrapPrepared) void {
        std.heap.c_allocator.free(self.bytes);
        self.* = undefined;
    }
};

/// A `prepared` record's member is of the store the standby has in its
/// slot: the record's identity (#407) is the one of `store_id` (null: the
/// file has none) at the cut's incarnation, and main's is zero.
/// `ReplicationNeedsBootstrap` if not: the record could never be resolved
/// here, and dropping it would drop a vote.
fn checkStore(m: format.PreparedMemberView, incarnation: u64, store_id: ?[32]u8) Error!void {
    const want: ?[16]u8 = if (m.slot == 0) @splat(0) else if (store_id) |id| cwal.storeIdentity(&id, incarnation) else null;
    if (want != null and std.mem.eql(u8, &want.?, &m.store)) return;
    if (cwal.fault.mutated("prep-store-unchecked")) return;
    filesystem.setDetail(error.ReplicationNeedsBootstrap, "a prepared transaction in the replication stream names another store than the standby has in slot {d}", .{m.slot});
    return error.ReplicationNeedsBootstrap;
}

/// The store id in the member file at `path`, which no connection has open
/// (closing a file drops this process's locks on it); null if there is no
/// file, it holds none, or it is damaged. A read that failed is an error: it
/// does not show another store (#890).
fn fileStoreId(path: [:0]const u8) Error!?[32]u8 {
    var db = filesystem.openImmutable(path) catch |err| return if (err == error.NotZovaDatabase or isMissingPath(path)) null else error.Sqlite;
    defer db.deinit();
    return storeIdIn(db.handle, "main");
}

fn storeIdIn(db: ?*c.sqlite3, schema: []const u8) Error!?[32]u8 {
    var sql_buffer: [96]u8 = undefined;
    const sql = std.fmt.bufPrintSentinel(&sql_buffer, "select value from \"{s}\"._zova_meta where key = 'store_id'", .{schema}, 0) catch return error.Io;
    var statement: ?*c.sqlite3_stmt = null;
    defer _ = c.sqlite3_finalize(statement);
    if (cwal.zova_prepare(db, sql.ptr, -1, 0, &statement, null) != c.SQLITE_OK) return if (cwal.lacksTable(db) or damaged(db)) null else error.Sqlite;
    switch (c.sqlite3_step(statement)) {
        c.SQLITE_ROW => {},
        c.SQLITE_DONE => return null,
        else => return if (damaged(db)) null else error.Sqlite,
    }
    const text = columnText(statement, 0) catch return error.Sqlite;
    var id: [32]u8 = undefined;
    if (text.len != 2 * id.len) return null;
    _ = std.fmt.hexToBytes(&id, text) catch return null;
    return id;
}

/// Whether the statement that `db` just failed to run failed because the file
/// is damaged: a repeated read finds the same, only another file helps.
fn damaged(db: ?*c.sqlite3) bool {
    return c.sqlite3_errcode(db) & 0xff == c.SQLITE_CORRUPT and !cwal.fault.mutated("damaged-store-unread");
}

fn readBootstrapPosition(path: [:0]const u8) Error!Record {
    const fd = os.open(path, .{}) catch |err| return if (err == error.NotFound) error.ReplicationNeedsBootstrap else error.Io;
    defer os.close(fd);
    if (sidecar_module.fileSize(fd) != sidecar_module.record_slot_len) return error.ReplicationNeedsBootstrap;
    var bytes: [sidecar_module.record_slot_len]u8 = undefined;
    try sidecar_module.readExact(fd, &bytes, 0);
    return sidecar_module.decodeBootstrapPosition(&bytes);
}

/// Copy `<bootstrap_dir>/<slot>.zova` to the new file `to`, checking its
/// size and page size against the cut, and sync it.
fn copyBootstrapMember(bootstrap_dir: []const u8, member: Member, to: [:0]const u8) Error!void {
    var buffer: [max_path_bytes]u8 = undefined;
    const from = std.fmt.bufPrintSentinel(&buffer, "{s}/{d}.zova", .{ bootstrap_dir, member.slot }, 0) catch return error.Io;
    // Only a missing file shows that this is not a whole bootstrap (#913).
    const in = os.open(from, .{}) catch |err| return if (err == error.NotFound or cwal.fault.mutated("unopened-bootstrap-missing")) error.ReplicationNeedsBootstrap else error.Io;
    defer os.close(in);
    const len = @as(u64, member.db_pages) * member.page_size;
    if (sidecar_module.fileSize(in) != len) return error.ReplicationFormatCorrupt;
    var header: [100]u8 = undefined;
    try sidecar_module.readExact(in, &header, 0);
    const stored = std.mem.readInt(u16, header[16..18], .big);
    if ((if (stored == 1) 65536 else @as(u32, stored)) != member.page_size) return error.ReplicationFormatCorrupt;

    const out = sidecar_module.cellCreateNew("standby", to) catch |err| return if (err == error.Exists) error.DestinationExists else error.Io;
    defer os.close(out);
    var chunk: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < len) {
        const n: usize = @intCast(@min(chunk.len, len - offset));
        try sidecar_module.readExact(in, chunk[0..n], offset);
        try sidecar_module.cellWrite("standby", out, chunk[0..n], offset);
        offset += n;
    }
    // A new file: fsync, not fdatasync, so its size reaches the disk.
    if (!(cwal.hooks and cwal.fault.mutated("standby-unsynced-copy"))) try sidecar_module.cellSync("standby", out, .full);
}

pub const Applier = struct {
    allocator: std.mem.Allocator,
    main_path: [:0]u8,
    sidecar: Sidecar,
    /// The slot-to-file map (R2).
    map: map_module.Writer,
    conn: ?*cwal.Conn = null,
    /// The applied position and the cut at it.
    applied: Record,
    /// Test fault injection (`Point`).
    fail_at: ?FailAt = null,
    /// The promotion's fence exists (`fence_name`).
    promoting: bool = false,
    /// `promote` closed `sidecar` and `map`.
    released: bool = false,

    pub const FailAt = struct { point: Point, k: u64 };

    pub const Options = struct {
        /// Test fault injection (`Point`), also during redo.
        fail_at: ?FailAt = null,
        /// The most stored envelopes redo applies; 0 means all of them.
        redo_max: usize = 0,
        /// The caller's patience. Null: the open has its own.
        patience: ?*cwal.Patience = null,
    };

    /// Open the standby whose main file is `main_path` and recover it.
    pub fn open(allocator: std.mem.Allocator, main_path: []const u8, options: Options) Error!Applier {
        try checkNode(main_path);
        const owned = allocator.dupeSentinel(u8, main_path, 0) catch return error.NoMemory;
        errdefer allocator.free(owned);
        var sidecar = try Sidecar.open(allocator, main_path);
        errdefer sidecar.close();
        return openLocked(allocator, owned, sidecar, options) catch |err| {
            // A promotion gave up the lock that this handle has now, and has
            // renamed the standby's directory since: nothing is missing.
            if (sidecar_module.exists(main_path) or cwal.fault.mutated("standby-renamed-told")) return err;
            cwal.missing.len = 0;
            return error.Busy;
        };
    }

    /// The rest of `open`, with the standby's lock.
    fn openLocked(allocator: std.mem.Allocator, main_path: [:0]u8, sidecar: Sidecar, options: Options) Error!Applier {
        sidecar_module.crashPoint("standby-locked");
        const map = try map_module.Writer.open(allocator, main_path, &sidecar.record);
        var applier: Applier = .{ .allocator = allocator, .main_path = main_path, .sidecar = sidecar, .map = map, .applied = sidecar.record, .fail_at = options.fail_at, .promoting = promoting(main_path) };
        // Not `map`: redo adds records to the applier's copy, which can move
        // its list to new memory and free the old.
        errdefer applier.map.close();
        removeUnmapped(main_path, &applier.map);
        errdefer if (applier.conn) |conn| conn.close();
        try applier.openConn(options.patience);
        // Under the gate `openConn` kept: the envelope after the record,
        // which an interrupted apply may have committed (recovery keeps it),
        // so that no reader opens at the record with that commit in place.
        // A promotion's fence is created after its final apply, so redo
        // finds nothing then.
        const redone = try applier.applyStored(1);
        applier.conn.?.unlockGate();
        if (redone == 1 and options.redo_max != 1) _ = try applier.applyStored(if (options.redo_max == 0) 0 else options.redo_max - 1);
        return applier;
    }

    pub fn close(self: *Applier) void {
        if (self.conn) |conn| conn.close();
        self.releaseFiles();
        self.allocator.free(self.main_path);
        self.* = undefined;
    }

    /// Close the files open in `<main>-standby`, with the standby's lock.
    fn releaseFiles(self: *Applier) void {
        if (self.released) return;
        self.map.close();
        self.sidecar.close();
        self.released = true;
    }

    pub fn receivedPosition(self: *const Applier) Position {
        return self.sidecar.received();
    }

    pub fn appliedPosition(self: *const Applier) Position {
        return .{ .history_id = self.applied.history_id, .k = self.applied.k };
    }

    /// Make an envelope durable in the envelope store (`Sidecar.receive`).
    pub fn receive(self: *Applier, bytes: []const u8) Error!bool {
        if (self.promoting) return error.Promoting;
        return self.sidecar.receive(bytes);
    }

    /// Apply up to `max` received envelopes in order, each atomically; 0
    /// means every received envelope. Returns how many it applied.
    pub fn apply(self: *Applier, max: usize) Error!usize {
        if (self.promoting) return error.Promoting;
        return self.applyStored(max);
    }

    fn applyStored(self: *Applier, max: usize) Error!usize {
        var cursor = self.sidecar.envelopes(self.applied.k);
        defer cursor.deinit();
        var count: usize = 0;
        while (max == 0 or count < max) {
            const view = (try cursor.next()) orelse break;
            try self.applyEnvelope(view);
            count += 1;
        }
        return count;
    }

    /// Promote the standby (#365; #406, r3-decisions 3.2 and 7.2): from
    /// here on its main path is an ordinary set that opens read-write,
    /// whose bound stores are the standby's member files. Every received
    /// envelope is applied first. `Busy` while a reader has the standby
    /// open (nothing changes then); `DestinationExists` if `<main>-stores`
    /// exists. The connection is closed afterwards; close the applier.
    ///
    /// Promotion writes no member, main included: the node state carries
    /// it. Steps, each durable before the next:
    /// 1. Apply every received envelope; hold the set alone
    ///    (`cwal.Conn.holdAlone`). Each prepared transaction open at the
    ///    applied cut must be of the stores the cut has (#416); if not,
    ///    `ReplicationNeedsBootstrap`, with nothing else changed.
    /// 2. The fence: `<main>-standby/promote`. From here on the standby
    ///    takes and applies no envelope and opens no reader.
    /// 3. Each of those transactions' prepare file in `<main>-prep`, with
    ///    the id, marker number, masks, images and base identities of its
    ///    record, main's installation, and each store's identity as this
    ///    node resolves it (`preparedStore`).
    /// 4. Node state `promoting`, the promotion's commit point: the ended
    ///    history and the last applied position, one routing override per
    ///    binding row (the row's key, the cut's incarnation, and the path
    ///    `<main>-stores/members/<slot>-<inc>.zova` relative to main's
    ///    directory), path adoption pending for each, and the marker floor,
    ///    the newest marker number in the members (the source's) and in the
    ///    open prepares.
    /// 5. The page's marker counter passes the floor (`raiseMarkerCounter`);
    ///    the connection and the files in `<main>-standby` close, which
    ///    releases the standby's lock: Windows renames no directory with an
    ///    open file in it (#304). The set stays held alone until step 8 is
    ///    done (`cwal.Conn.closeAlone`), so that an open can tell this
    ///    promotion from one that a crash stopped (#804).
    /// 6. `<main>-standby` is renamed `<main>-stores`, which ends the replica
    ///    role, and the parent directory is synced. The next open has the
    ///    set alone and rebuilds the prepares' holds from their files.
    /// 7. Node state `promoted`.
    /// 8. The sidecar's own files (`apply`, the fence, the envelope store,
    ///    the record store, the map) are removed from `<main>-stores`. A
    ///    crash here leaves them; nothing reads them.
    ///
    /// Main keeps its rows' paths (the source's), its history id and any
    /// pending-bind value (another node's, so inert here, #402). The
    /// overrides route the stores until path adoption rewrites the rows
    /// (`cwal_set.adoptPaths`).
    ///
    /// A crash before step 6 leaves a fenced standby: `promote` (after
    /// `open`) does step 3 and the rest again, from the same cut, and before the
    /// fence the standby can also go on applying. Until step 6 the apply
    /// record says what is prepared, not the prepare files. A crash after step 6
    /// leaves node state `promoting` with no standby: the next writer open
    /// with the set alone writes `promoted`; a reader is refused
    /// (`CommitSetNeedsRepair`) until then.
    ///
    /// Returns the promoted cut: the standby's applied position, in the
    /// history it followed, that the set's contents are.
    pub fn promote(self: *Applier) Error!Position {
        // As `open`: never as a copy of the standby that created the files.
        if (!cwal.fault.mutated("promote-copy-ok")) try checkNode(self.main_path);
        if (!self.promoting) _ = try self.applyStored(0);
        const promoted = self.appliedPosition();
        const conn = self.conn.?;
        if (!try conn.holdAlone()) return error.Busy;
        var alone = true;
        defer if (alone) conn.releaseAlone() catch {};

        var stores_buffer: [max_path_bytes]u8 = undefined;
        const stores_dir = try promotedDir(&stores_buffer, self.main_path);
        if (os.exists(stores_dir)) return error.DestinationExists;
        var node = try self.promotedNode(promoted, try newestMarker(conn));
        try self.checkPrepares(&node);
        if (!self.promoting) {
            try self.writeFence();
            self.promoting = true;
        }
        sidecar_module.crashPoint("promote-fence");

        const late = cwal.fault.mutated("promote-prep-late");
        if (!late) try self.writePrepares(&node);
        sidecar_module.crashPoint("promote-prepares");
        try writeNode(self.main_path, &node);
        if (cwal.fault.mutated("promote-writes-main")) try writeMainAsBefore(conn);
        sidecar_module.crashPoint("promote-state");
        if (late) try self.writePrepares(&node);
        raiseMarkerCounter(conn, node.marker_floor);
        alone = false;
        const wait_ms = conn.wait_ms;
        const early = cwal.fault.mutated("promotion-unlocked");
        if (early) try conn.releaseAlone();
        const alive = if (early) -1 else conn.closeAlone();
        defer if (alive >= 0) os.close(alive);
        if (early) conn.close();
        self.conn = null;
        self.releaseFiles();
        sidecar_module.crashPoint("promote-released");

        var dir_buffer: [max_path_bytes]u8 = undefined;
        const sidecar_dir = try sidecar_module.dirPath(&dir_buffer, self.main_path);
        try renameStandby(sidecar_dir, stores_dir, wait_ms);
        try sidecar_module.cellSyncDir("promote", sidecar_module.parentOf(sidecar_dir));
        sidecar_module.crashPoint("promote-retire");
        if (!cwal.fault.mutated("promote-skip-promoting")) try finishPromotion(self.main_path);
        sidecar_module.crashPoint("promote-promoted");
        removeSidecarFiles(stores_dir);
        return promoted;
    }

    /// Step 4 of `promote`: node state `promoting`, with the routing
    /// overrides of the promoted cut. Computed from the cut and main's rows
    /// alone, so a promotion done again after a crash writes the same.
    fn promotedNode(self: *Applier, promoted: Position, floor: u64) Error!node_state.State {
        var node = (node_state.read(self.main_path) catch return error.Io) orelse return error.Io;
        node.role = if (cwal.fault.mutated("promote-skip-promoting")) .promoted else .promoting;
        node.current = null;
        node.base = null;
        node.history_adoption_pending = false;
        node.ended = .{ .history_id = promoted.history_id, .k = promoted.k };
        node.marker_floor = floor;
        node.override_count = 0;
        node.path_adoption_pending = 0;
        try self.promotedOverrides(&node);
        return node;
    }

    /// The record of open prepare `xid`; its bytes are in `*bytes`, which
    /// the caller frees with the sidecar's allocator.
    fn openPrepare(self: *const Applier, xid: *const format.Xid, bytes: *[]u8) Error!format.PreparedView {
        bytes.* = try self.sidecar.readPrepared(xid);
        errdefer self.sidecar.allocator.free(bytes.*);
        var slots: u32 = undefined;
        var page_sizes: [format.max_slot + 1]u32 = undefined;
        self.applied.cut.slotsAndPageSizes(&slots, &page_sizes);
        return format.decodePreparedRecordFile(bytes.*, self.applied.history_id, xid, self.applied.k, slots, &page_sizes) catch |err| switch (err) {
            error.UnsupportedZovaVersion => error.UnsupportedZovaVersion,
            error.ReplicationFormatCorrupt => error.ReplicationNeedsBootstrap,
        };
    }

    /// Every open prepare can be moved to the promoted node `node`, whose
    /// marker floor rises to their numbers. Changes nothing else.
    fn checkPrepares(self: *const Applier, node: *node_state.State) Error!void {
        for (self.applied.open.slice()) |*xid| {
            var bytes: []u8 = undefined;
            const record = try self.openPrepare(xid, &bytes);
            defer self.sidecar.allocator.free(bytes);
            if (!cwal.fault.mutated("promote-floor-no-prepares")) node.marker_floor = @max(node.marker_floor, record.number);
            var members = record.members();
            while (members.next()) |m| _ = try self.preparedStore(node, m);
        }
    }

    /// The store identity (#407) of record member `m` on the promoted node,
    /// which does not replicate: incarnation 0. It replaces the record's only
    /// once that one is proven to be the slot's: the digest of the store id
    /// in main's replicated binding row and of the cut's incarnation (both in
    /// the slot's override), and the attached file is that store.
    /// `ReplicationNeedsBootstrap` if not (decision 5).
    fn preparedStore(self: *const Applier, node: *const node_state.State, m: format.PreparedMemberView) Error![16]u8 {
        // Main's is zero on every node.
        if (m.slot == 0) {
            try checkStore(m, 0, null);
            return @splat(0);
        }
        const o = node.findOverride(@intCast(m.slot)) orelse {
            filesystem.setDetail(error.ReplicationNeedsBootstrap, "a prepared transaction writes slot {d}, which has no store in main's bindings", .{m.slot});
            return error.ReplicationNeedsBootstrap;
        };
        if (!cwal.fault.mutated("promote-store-unchecked")) try checkStore(m, o.incarnation, o.store_id);
        var schema_buffer: [16]u8 = undefined;
        const file_id = try storeIdIn(self.conn.?.db, schemaName(&schema_buffer, m.slot));
        if ((file_id == null or !std.mem.eql(u8, &file_id.?, &o.store_id)) and !cwal.fault.mutated("promote-occupant-unchecked")) {
            filesystem.setDetail(error.ReplicationNeedsBootstrap, "the standby's file in slot {d}, which a prepared transaction writes, is not the store main's bindings name", .{m.slot});
            return error.ReplicationNeedsBootstrap;
        }
        if (cwal.fault.mutated("promote-store-untranslated")) return m.store;
        return cwal.storeIdentity(&o.store_id, 0);
    }

    /// Step 3 of `promote`: the open prepares' files in `<main>-prep`, and
    /// no others.
    fn writePrepares(self: *const Applier, node: *const node_state.State) Error!void {
        if (!cwal.fault.mutated("promote-prep-unlisted-ok")) try sidecar_module.removeUnlistedPrepares(self.main_path, &self.applied.open);
        if (cwal.fault.mutated("promote-prep-dropped")) return;
        for (self.applied.open.slice()) |*xid| {
            var bytes: []u8 = undefined;
            const record = try self.openPrepare(xid, &bytes);
            defer self.sidecar.allocator.free(bytes);
            const file = try self.encodePrepare(node, record);
            defer self.allocator.free(file);
            try sidecar_module.writePrepareFile(self.main_path, xid, file);
        }
    }

    /// `record` as a ZPREP v1 file of this installation; the caller frees it.
    fn encodePrepare(self: *const Applier, node: *const node_state.State, record: format.PreparedView) Error![]u8 {
        const Conn = cwal.Conn;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        var head: [Conn.sidecar_header_size]u8 = undefined;
        Conn.encodeSidecarHead(&head, &record.xid, record.number, record.wmask, record.rmask, cwal.fileId(self.main_path.ptr) orelse return error.Io);
        out.appendSlice(self.allocator, &head) catch return error.NoMemory;
        var members = record.members();
        while (members.next()) |m| {
            var member: [Conn.sidecar_member_size]u8 = undefined;
            Conn.encodeSidecarMember(&member, &.{
                .slot = m.slot,
                .page_size = m.page_size,
                .ntrunc = m.ntrunc,
                .npages = m.page_count,
                .offset = 0,
                .store = try self.preparedStore(node, m),
                .base = .{ .pages = m.base.pages, .trunk = m.base.trunk, .free = m.base.free, .cookie = m.base.cookie, .hash = m.base.hash },
            });
            out.appendSlice(self.allocator, &member) catch return error.NoMemory;
            // The same bytes in both formats: each page's number, then the page.
            out.appendSlice(self.allocator, m.page_bytes) catch return error.NoMemory;
        }
        var crc: [4]u8 = undefined;
        std.mem.writeInt(u32, &crc, std.hash.crc.@"CRC-32/ISCSI".hash(out.items), .little);
        out.appendSlice(self.allocator, &crc) catch return error.NoMemory;
        return out.toOwnedSlice(self.allocator) catch error.NoMemory;
    }

    /// One override per binding row: its key, the cut's incarnation of its
    /// slot, and its member file under `<main>-stores/members/`, relative to
    /// main's directory.
    fn promotedOverrides(self: *Applier, node: *node_state.State) Error!void {
        const db = self.conn.?.db;
        var statement: ?*c.sqlite3_stmt = null;
        defer _ = c.sqlite3_finalize(statement);
        if (cwal.zova_prepare(db, "select slot, role, name, store_id, bound_set_id from main._zova_bound_stores order by slot", -1, 0, &statement, null) != c.SQLITE_OK) {
            // A set that never bound a store has no `_zova_bound_stores`.
            if (std.mem.startsWith(u8, std.mem.span(c.sqlite3_errmsg(db)), "no such table")) return;
            return error.Sqlite;
        }
        const base = std.fs.path.basename(self.main_path);
        while (true) {
            const rc = c.sqlite3_step(statement);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.Sqlite;
            const slot = std.math.cast(u8, c.sqlite3_column_int64(statement, 0)) orelse return error.ProtocolViolation;
            if (slot < 1 or slot >= sidecar_module.max_members) return error.ProtocolViolation;
            // A row names a member of the cut: an activation adds both.
            const member = self.applied.cut.find(slot) orelse return error.ProtocolViolation;
            const kind = node_state.StoreKind.fromRole(try columnText(statement, 1)) orelse return error.ProtocolViolation;
            var store_id: [32]u8 = undefined;
            var bound_set_id: [32]u8 = undefined;
            _ = std.fmt.hexToBytes(&store_id, try columnText(statement, 3)) catch return error.ProtocolViolation;
            _ = std.fmt.hexToBytes(&bound_set_id, try columnText(statement, 4)) catch return error.ProtocolViolation;
            var path_buffer: [max_path_bytes]u8 = undefined;
            const relative = std.fmt.bufPrint(&path_buffer, "{s}" ++ promoted_dir_suffix ++ "/" ++ members_name ++ "/{d}-{d}.zova", .{ base, slot, member.incarnation }) catch return error.Io;
            const o = node_state.Override.init(slot, kind, try columnText(statement, 2), store_id, bound_set_id, member.incarnation, relative) catch return error.ProtocolViolation;
            node.putOverride(o);
            node.path_adoption_pending |= @as(u32, 1) << @intCast(slot);
        }
    }

    fn writeFence(self: *Applier) Error!void {
        var buffer: [max_path_bytes]u8 = undefined;
        const path = try fencePath(&buffer, self.main_path);
        // A fence left by an earlier attempt is kept (`open` finds it and
        // does not come here): only a new one is a create step.
        const fd = sidecar_module.cellCreateNew("fence", path) catch |err| fd: {
            if (err != error.Exists) return error.Io;
            break :fd os.open(path, .{ .access = .read_write }) catch return error.Io;
        };
        defer os.close(fd);
        try sidecar_module.cellSync("fence", fd, .full);
        if (!(cwal.hooks and cwal.fault.mutated("fence-dir-unsynced"))) try sidecar_module.cellSyncDir("fence", sidecar_module.parentOf(path));
    }

    fn failAt(self: *const Applier, point: Point, k: u64) Error!void {
        switch (point) {
            inline else => |p| sidecar_module.crashPoint("standby-" ++ @tagName(p)),
        }
        if (self.fail_at) |f| if (f.point == point and f.k == k) return error.Io;
    }

    fn applyEnvelope(self: *Applier, view: format.EnvelopeView) Error!void {
        std.debug.assert(view.k == self.applied.k + 1);
        const cut = Cut.ofEnvelope(view);
        // Main's file is the standby's main path for the whole history.
        if (cut.members[0].incarnation != self.applied.cut.members[0].incarnation) return error.ReplicationNeedsBootstrap;
        // `receive` checked this already.
        const open_after = self.applied.open.after(view) catch return error.ReplicationNeedsBootstrap;

        // The slots whose member file this call wrote.
        var written: u32 = 0;
        var entries = view.entries();
        while (entries.next()) |entry| {
            if (entry.kind != .bootstrap) continue;
            // A map record names only a complete file; once one does, a
            // handle may have it attached.
            if (self.map.records.has(view.k, entry.slot, entry.incarnation)) continue;
            try self.writeMemberFile(entry);
            written |= @as(u32, 1) << @intCast(entry.slot);
        }
        try self.failAt(.after_bootstrap, view.k);
        try self.storePrepared(view, &cut, written);

        const conn = self.conn.?;
        const db = conn.db;
        const membership_changed = !cut.sameMembership(&self.applied.cut);

        // Which members this envelope writes, and where each shrinks.
        var wmask: u32 = 0;
        var truncate_at: [sidecar_module.max_members]u32 = @splat(0);
        entries = view.entries();
        var index: usize = 0;
        while (entries.next()) |entry| : (index += 1) {
            if (entry.kind != .delta) continue;
            var schema_buffer: [16]u8 = undefined;
            const schema = schemaName(&schema_buffer, entry.slot);
            var sql_buffer: [64]u8 = undefined;
            const sql = std.fmt.bufPrintSentinel(&sql_buffer, "pragma {s}.page_count", .{schema}, 0) catch return error.Io;
            const pages = try queryInt(db, sql);
            if (entry.db_pages < pages) truncate_at[index] = entry.db_pages + 1;
            if (entry.page_count != 0 or truncate_at[index] != 0) wmask |= @as(u32, 1) << @intCast(entry.slot);
        }

        // A membership change becomes visible with a commit (R1), so an
        // envelope that writes no page still commits: a truncation of main
        // to its own size writes nothing but takes main's write lock.
        var touch_main: ?u64 = null;
        var change: MembershipChange = .{};
        // Redo in `open` runs under the gate already.
        const take_gate = membership_changed and !conn.gate_held;
        if (membership_changed) {
            if (wmask & 1 == 0) {
                touch_main = try queryInt(db, "pragma main.page_count");
                wmask |= 1;
            }
            if (take_gate) try conn.lockGate();
            change = self.changeMembership(view.k, &cut) catch |err| {
                if (take_gate) conn.unlockGate();
                return err;
            };
        }
        defer if (take_gate) conn.unlockGate();
        conn.replica_k = view.k;

        if (wmask != 0) {
            try conn.beginDeclared(0, wmask);
            errdefer {
                conn.rollbackOpen();
                conn.endCommit();
            }
            var insert: ?*c.sqlite3_stmt = null;
            if (cwal.zova_prepare(db, "insert into temp.zova_page_apply(schema, pgno, data) values (?1, ?2, ?3)", -1, 0, &insert, null) != c.SQLITE_OK) return error.Sqlite;
            defer _ = c.sqlite3_finalize(insert);
            entries = view.entries();
            index = 0;
            while (entries.next()) |entry| : (index += 1) {
                if (entry.kind != .delta) continue;
                var schema_buffer: [16]u8 = undefined;
                const schema = schemaName(&schema_buffer, entry.slot);
                var pages = entry.pages();
                while (pages.next()) |page| {
                    _ = c.sqlite3_bind_text(insert, 1, schema.ptr, @intCast(schema.len), c.SQLITE_STATIC);
                    _ = c.sqlite3_bind_int64(insert, 2, page.pgno);
                    _ = c.sqlite3_bind_blob(insert, 3, page.image.ptr, @intCast(page.image.len), c.SQLITE_STATIC);
                    try stepInsert(conn, insert);
                }
                if (truncate_at[index] != 0) {
                    _ = c.sqlite3_bind_text(insert, 1, schema.ptr, @intCast(schema.len), c.SQLITE_STATIC);
                    _ = c.sqlite3_bind_int64(insert, 2, truncate_at[index]);
                    _ = c.sqlite3_bind_null(insert, 3);
                    try stepInsert(conn, insert);
                }
            }
            if (touch_main) |pages| {
                _ = c.sqlite3_bind_text(insert, 1, "main", 4, c.SQLITE_STATIC);
                _ = c.sqlite3_bind_int64(insert, 2, @intCast(pages + 1));
                _ = c.sqlite3_bind_null(insert, 3);
                try stepInsert(conn, insert);
            }
            if (change.op != .none) conn.setMemberOp(change.op, change.op_slot, null);
            try self.failAt(.before_commit, view.k);
            try conn.commit();
            // Feasibility X5: no decoded page from before the apply may
            // serve a later statement.
            _ = c.sqlite3_db_release_memory(db);
        } else try self.failAt(.before_commit, view.k);
        // More members leave than the commit's one membership change: they
        // leave now. Readers resolve them through the map at the commit's
        // k, which no longer lists them, so nothing routes to them already.
        if (change.remove_after != 0) conn.changeMembers(.{ .remove = change.remove_after });
        try self.failAt(.after_commit, view.k);

        var next: Record = .{
            .history_id = self.applied.history_id,
            .k = view.k,
            .cut_generation = if (membership_changed) view.k else self.applied.cut_generation,
            .cut = cut,
            .open = open_after,
        };
        const before = self.applied.cut;
        try self.sidecar.writeRecord(&next);
        self.applied = next;
        // The files of the stores this envelope removed or replaced (#594),
        // now that the apply record no longer names them. A crash leaves
        // them to `removeUnmapped`.
        if (membership_changed) removeDeparted(self.main_path, &before, &cut);
    }

    /// Put the envelope's `prepared` records in the record store, once each
    /// is known to be of the stores of `cut`, before anything of the
    /// envelope is visible. `written`: the slots whose file this call
    /// wrote, which no connection has open.
    fn storePrepared(self: *Applier, view: format.EnvelopeView, cut: *const Cut, written: u32) Error!void {
        var records: [sidecar_module.max_open]format.PreparedView = undefined;
        var len: usize = 0;
        var it = view.records();
        while (it.next()) |record| {
            if (record != .prepared) continue;
            if (len == records.len) return error.ReplicationNeedsBootstrap;
            records[len] = record.prepared;
            len += 1;
            var members = record.prepared.members();
            while (members.next()) |m| {
                const incarnation = cut.find(m.slot).?.incarnation;
                const bit = @as(u32, 1) << @intCast(m.slot);
                const store_id: ?[32]u8 = if (m.slot == 0) null else if (written & bit != 0) from_file: {
                    var buffer: [max_path_bytes]u8 = undefined;
                    break :from_file try fileStoreId(try memberPath(&buffer, self.main_path, m.slot, incarnation));
                } else if (self.applied.cut.find(m.slot)) |have| attached: {
                    // A file the map lists already for this envelope: an
                    // interrupted attempt checked the same record before
                    // it listed the file.
                    if (have.incarnation != incarnation) continue;
                    var schema_buffer: [16]u8 = undefined;
                    const conn = self.conn.?;
                    const was_internal = conn.internal;
                    conn.internal = true;
                    defer conn.internal = was_internal;
                    break :attached try storeIdIn(conn.db, schemaName(&schema_buffer, m.slot));
                } else continue;
                try checkStore(m, incarnation, store_id);
            }
        }
        try sidecar_module.writePrepared(self.sidecar.dir, view.history_id, view.k, records[0..len]);
    }

    const MembershipChange = struct {
        /// The one change the commit carries (`cwal.Conn.setMemberOp`).
        op: cwal.MemberOp = .none,
        op_slot: usize = 0,
        /// Slots the set drops after the commit.
        remove_after: u32 = 0,
    };

    /// With the gate held, before the commit of envelope `k`, whose cut is
    /// `cut` (R1). The map gets the records of `k`, synced; then members
    /// the set gains join the page, active: no reader resolves them before
    /// the commit publishes `k`. This handle attaches the cut's files and
    /// detaches the rest. The commit carries one membership change, so that
    /// every handle refreshes its members at its next begin after it.
    /// Redo finds some of this done already and does the rest.
    fn changeMembership(self: *Applier, k: u64, cut: *const Cut) Error!MembershipChange {
        const conn = self.conn.?;
        const want = map_module.stateOf(cut);
        const have = self.map.records.stateAt(k);
        var records: [sidecar_module.max_members]map_module.Record = undefined;
        var count: usize = 0;
        for (1..sidecar_module.max_members) |slot| {
            if (want[slot] == have[slot]) continue;
            records[count] = .{ .k = k, .slot = @intCast(slot), .incarnation = want[slot] orelse 0, .present = want[slot] != null };
            count += 1;
        }
        try self.map.append(records[0..count]);

        var target: u32 = 0;
        var changed: u32 = 0;
        const before = map_module.stateOf(&self.applied.cut);
        for (1..sidecar_module.max_members) |slot| {
            const bit = @as(u32, 1) << @intCast(slot);
            if (want[slot] != null) target |= bit;
            if (want[slot] != before[slot]) changed |= bit;
        }
        // A slot may get another store, or the same one's next incarnation.
        for (1..sidecar_module.max_members) |slot| {
            if ((changed & target) >> @intCast(slot) & 1 == 0 or cwal.fault.mutated("live-incarnation-kept")) continue;
            var buffer: [max_path_bytes]u8 = undefined;
            try conn.liveForget(slot, try memberPath(&buffer, self.main_path, @intCast(slot), want[slot].?));
        }
        const page = conn.pageMembers();
        const added = target & ~page.present;
        if (added != 0) conn.changeMembers(.{ .grow = added, .activate = added });
        conn.replica_k = k;
        try conn.refreshMembers(true);
        if (conn.present & target != target) return error.ProtocolViolation;

        var out: MembershipChange = .{};
        const removed = page.present & ~target & ~@as(u32, 1);
        if (changed & target != 0) {
            out.op = .activate;
            out.op_slot = @ctz(changed & target);
            out.remove_after = removed;
        } else if (removed != 0) {
            out.op = .remove;
            out.op_slot = @ctz(removed);
            out.remove_after = removed & ~(@as(u32, 1) << @intCast(out.op_slot));
        }
        return out;
    }

    /// Write a bootstrap entry's pages as the member file of its slot and
    /// incarnation, replacing what an earlier, interrupted attempt left.
    fn writeMemberFile(self: *Applier, entry: format.EntryView) Error!void {
        if (entry.slot == 0) return error.ReplicationNeedsBootstrap;
        var dir_buffer: [max_path_bytes]u8 = undefined;
        const dir = try map_module.membersDir(&dir_buffer, self.main_path);
        var path_buffer: [max_path_bytes]u8 = undefined;
        const path = try memberPath(&path_buffer, self.main_path, entry.slot, entry.incarnation);
        for ([_][]const u8{ "-wal", "-shm", "" }) |suffix| {
            var buffer: [max_path_bytes]u8 = undefined;
            const name = std.fmt.bufPrintSentinel(&buffer, "{s}{s}", .{ path, suffix }, 0) catch return error.Io;
            // A WAL that stays would lie beside the new file (#920).
            if (cwal.certain.exists(name, "member") catch |err| return cwal.ioOrBusy(err)) try sidecar_module.cellUnlink("member", name);
        }
        const fd = try sidecar_module.cellCreate("member", path);
        defer os.close(fd);
        var pages = entry.pages();
        while (pages.next()) |page| {
            try sidecar_module.cellWrite("member", fd, page.image, @as(u64, page.pgno - 1) * entry.page_size);
            sidecar_module.crashPoint("standby-member-page");
        }
        // A new file: fsync, not fdatasync, so its size reaches the disk.
        if (!(cwal.hooks and cwal.fault.mutated("member-unsynced"))) try sidecar_module.cellSync("member", fd, .full);
        try sidecar_module.cellSyncDir("member", dir);
    }

    /// Open the applier's connection on the apply record's members, with
    /// the map at the record's k as its member list (`applierResolver`).
    // badbox-ignore zig/images-keep-schema: the applier writes members only as page images, never through a table
    fn openConn(self: *Applier, given: ?*cwal.Patience) Error!void {
        var own: cwal.Patience = .init(0);
        const patience = given orelse &own;
        cwal_set.ensureRegistered();
        const cut = &self.applied.cut;
        var path_buffers: [sidecar_module.max_members][max_path_bytes]u8 = undefined;
        var paths: [sidecar_module.max_members][]const u8 = undefined;
        var slots: [sidecar_module.max_members]u8 = undefined;
        for (cut.slice(), 0..) |member, i| {
            const path = try memberPath(&path_buffers[i], self.main_path, member.slot, member.incarnation);
            // Before recovery changes any member.
            if (member.slot == 0) {
                filesystem.refuseEmptied(path, error.NotZovaDatabase) catch |err| return if (err == error.CantOpen) error.Io else error.NotZovaDatabase;
            } else filesystem.refuseEmptied(path, error.CommitSetNeedsRepair) catch |err| return if (err == error.CantOpen) error.Io else error.CommitSetNeedsRepair;
            paths[i] = path;
            slots[i] = member.slot;
        }
        sidecar_module.crashPoint("standby-opening");
        const conn = while (true) break cwal.Conn.open(paths[0..cut.len], .{
            .mode = .cwal,
            .role = .writer,
            .slots = slots[0..cut.len],
            .require_markers = true,
            .autocheckpoint = cwal.Conn.auto_checkpoint_frames,
            .resolver = applierResolver,
            .replica = true,
            .hold_gate = true,
            .patience = patience,
        }) catch |err| {
            if (err != error.OpenAgain) return err;
            // A promotion gave up the lock that this applier has now, and
            // renames the directory next, which Windows refuses while a file
            // in it is open here (#804).
            if ((promoting(self.main_path) or !sidecar_module.exists(self.main_path)) and !cwal.fault.mutated("standby-waits-for-promotion")) return error.Busy;
            // Only this applier's lock lets anyone change what the record
            // says, so nothing has to be read again.
            if (!patience.pause(1000)) return error.Busy;
            continue;
        };
        errdefer conn.close();
        conn.replica_k = self.applied.k;
        // Another handle kept the set open across a crash: take the
        // members its page has at the record's k.
        try conn.refreshMembers(true);
        if (zova_page_apply_register(conn.db) != c.SQLITE_OK) return error.Sqlite;
        self.conn = conn;
    }
};

/// The applier's `cwal.Resolver`: the map at the envelope it applies
/// (`Conn.replica_k`), under CWAL's default schema names.
fn applierResolver(conn: *cwal.Conn, out: *cwal.Listing) cwal.Error!void {
    var records = map_module.load(std.heap.c_allocator, conn.paths[0]) catch |err| return resolveError(err);
    defer records.deinit(std.heap.c_allocator);
    const state = records.stateAt(conn.replica_k);
    for (1..sidecar_module.max_members) |slot| {
        const incarnation = state[slot] orelse continue;
        var path_buffer: [max_path_bytes]u8 = undefined;
        const path = memberPath(&path_buffer, conn.paths[0], @intCast(slot), incarnation) catch return error.Io;
        var schema_buffer: [16]u8 = undefined;
        try out.set(slot, path, schemaName(&schema_buffer, @intCast(slot)));
    }
}

/// A standby reader's `cwal.Resolver` (R5): each store main's rows list,
/// under its usual schema name, at the file the map has for its slot at
/// the applied envelope. That envelope is the page's
/// (`ReplShared.standby_applied_k`, set by the commit that applied it) or,
/// after the page was reset, the apply record's. A slot the map has no
/// file for is not listed; a bind's pending key is not either, since a
/// cut lists only the source's active members.
pub fn readerResolver(conn: *cwal.Conn, out: *cwal.Listing) cwal.Error!void {
    const was_internal = conn.internal;
    conn.internal = true;
    defer conn.internal = was_internal;
    const main_path = conn.paths[0];
    const record = sidecar_module.readRecord(main_path) catch |err| return resolveError(err);
    const k = @max(conn.standbyAppliedK(), record.k);
    var records = map_module.load(std.heap.c_allocator, main_path) catch |err| return resolveError(err);
    defer records.deinit(std.heap.c_allocator);
    const state = records.stateAt(k);

    var statement: ?*c.sqlite3_stmt = null;
    defer _ = c.sqlite3_finalize(statement);
    if (cwal.zova_prepare(conn.db, "select slot, role, name from main._zova_bound_stores", -1, 0, &statement, null) != c.SQLITE_OK) {
        if (std.mem.startsWith(u8, std.mem.span(c.sqlite3_errmsg(conn.db)), "no such table")) return;
        return error.Sqlite;
    }
    while (true) {
        const rc = c.sqlite3_step(statement);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.Sqlite;
        const slot = c.sqlite3_column_int64(statement, 0);
        if (slot < 1 or slot >= sidecar_module.max_members) return error.ProtocolViolation;
        const incarnation = state[@intCast(slot)] orelse continue;
        var schema_buffer: [96]u8 = undefined;
        const role = columnText(statement, 1) catch return error.Sqlite;
        const name = columnText(statement, 2) catch return error.Sqlite;
        const schema = cwal_set.memberSchemaName(&schema_buffer, role, name) orelse return error.ProtocolViolation;
        var path_buffer: [max_path_bytes]u8 = undefined;
        const path = memberPath(&path_buffer, main_path, @intCast(slot), incarnation) catch return error.Io;
        try out.set(@intCast(slot), path, schema);
    }
}

/// The text of a column, "" for null. An error if there was no memory for it:
/// "" would be another role or name than the row has (#912).
fn columnText(statement: ?*c.sqlite3_stmt, index: c_int) error{NoMemory}![]const u8 {
    const text = c.sqlite3_column_text(statement, index) orelse
        return if (c.sqlite3_errcode(c.sqlite3_db_handle(statement)) & 0xff == c.SQLITE_NOMEM) error.NoMemory else "";
    return std.mem.span(text);
}

fn resolveError(err: Error) cwal.Error {
    return switch (err) {
        error.Io, error.NoMemory, error.Busy => error.Io,
        else => error.ProtocolViolation,
    };
}

/// Before a read-only open of a standby (R4): if no applier has the
/// standby open, recover it as `Applier.open` does (CWAL recovery in
/// replica mode, then redo), holding the standby's lock. Redo applies only
/// the envelope after the record, the one an interrupted apply may have
/// committed without recording; later received envelopes wait for the
/// standby's own `apply`. Returns that applier, which the caller closes once
/// its own handle has the set open: until then no other applier can open,
/// and so none can die and leave the reader alone with an apply nobody
/// redid (#363). With an applier open, the standby is consistent at its last
/// commit and nothing is done (null). Like an ordinary CWAL handle that
/// finds itself alone, a read-only open can so write to the standby's files.
pub fn recoverForReader(main_path: []const u8, patience: *cwal.Patience) Error!?Applier {
    return Applier.open(std.heap.c_allocator, main_path, .{ .redo_max = 1, .patience = patience }) catch |err| switch (err) {
        error.Busy => return null,
        else => return err,
    };
}

/// Step 7 of `promote`, and the repair of a promotion a crash stopped
/// after step 6 (`cwal_set.finishPromotion`): node state `promoted`.
pub fn finishPromotion(main_path: []const u8) Error!void {
    var node = (node_state.read(main_path) catch return error.Io) orelse return error.Io;
    if (node.role != .promoting) return;
    node.role = .promoted;
    try writeNode(main_path, &node);
}

/// Step 6 of `promote`, with no file of the standby open here. `Busy` when
/// another program keeps a file in it open past `wait_ms` (Windows only).
fn renameStandby(from: [:0]const u8, to: [:0]const u8, wait_ms: u64) Error!void {
    const deadline = os.monotonicNs() + wait_ms * std.time.ns_per_ms;
    while (true) {
        (if (cwal.hooks) cwal.raw_file.Cell("promote").rename(from, to) else os.rename(from, to)) catch |err| switch (err) {
            error.Busy => {
                if (os.monotonicNs() >= deadline) return error.Busy;
                os.sleepUs(1000);
                continue;
            },
            else => return error.Io,
        };
        return;
    }
}

/// Mutation `promote-writes-main`: the main commit promotion made before
/// #406 (its history id deleted), which the byte comparison must catch.
fn writeMainAsBefore(conn: *cwal.Conn) Error!void {
    try conn.beginDeclared(0, 1);
    errdefer {
        conn.rollbackOpen();
        conn.endCommit();
    }
    try conn.exec("delete from main._zova_meta where key = '" ++ replication_identity.meta_key ++ "'");
    try conn.commit();
}

/// The newest marker number in the members, with the set held alone.
/// Those are the source's, which applies copied in with the pages; a
/// replica takes no marker number. The promoted node's marker floor is this
/// or the highest number of an open prepare.
fn newestMarker(conn: *cwal.Conn) Error!u64 {
    sidecar_module.crashPoint("promote-markers");
    var newest: u64 = 0;
    const was_internal = conn.internal;
    conn.internal = true;
    defer conn.internal = was_internal;
    for (0..sidecar_module.max_members) |slot| {
        if (!conn.has(slot)) continue;
        const marker = memberMarker(conn.db, conn.schemas[slot]) catch |err| if (cwal.fault.mutated("unread-newest-none")) continue else return err;
        newest = @max(newest, marker);
    }
    return newest;
}

/// The marker number of the member attached as `schema`; 0 if it has no marker
/// table, so no cross-file commit reached it. Its table list is read for that:
/// a statement that finds no such table can go by the list as this connection
/// read it before the last apply, if the read that shows a newer one fails. A
/// marker that could not be read is an error, or the promoted set could take
/// numbers that its members already have (#914).
fn memberMarker(db: ?*c.sqlite3, schema: []const u8) Error!u64 {
    var sql_buffer: [160]u8 = undefined;
    const tables = std.fmt.bufPrintSentinel(&sql_buffer, "select count(*) from \"{s}\".sqlite_schema where type = 'table' and name = '" ++ cwal.marker_table ++ "'", .{schema}, 0) catch return error.Io;
    if (try queryInt(db, tables) == 0) return 0;
    const sql = std.fmt.bufPrintSentinel(&sql_buffer, "select txn from \"{s}\"." ++ cwal.marker_table ++ " where k = 0", .{schema}, 0) catch return error.Io;
    var statement: ?*c.sqlite3_stmt = null;
    defer _ = c.sqlite3_finalize(statement);
    if (cwal.zova_prepare(db, sql.ptr, -1, 0, &statement, null) != c.SQLITE_OK) return error.Sqlite;
    return switch (c.sqlite3_step(statement)) {
        c.SQLITE_ROW => std.math.cast(u64, c.sqlite3_column_int64(statement, 0)) orelse error.ProtocolViolation,
        c.SQLITE_DONE => 0,
        else => error.Sqlite,
    };
}

/// Step 5 of `promote`, with the set held alone: put the page's marker
/// counter past `floor`, every marker number in the members and the open
/// prepares. A cross-file commit of the promoted set must take a number above them all, or
/// recovery, which handles numbers newest first, would take a member's old
/// source marker for a torn commit. The node state keeps the floor too, for
/// an open that recovers the set alone (`cwal.Options.ctr_floor`).
fn raiseMarkerCounter(conn: *cwal.Conn, floor: u64) void {
    // A compare-and-swap loop, not `@atomicRmw(.Max)`: GCC has no
    // `__atomic_fetch_max` for the generated C to call.
    const page = conn.snap.?;
    var current = @atomicLoad(u64, &page.ctr, .seq_cst);
    while (current < floor) {
        current = @cmpxchgWeak(u64, &page.ctr, current, floor, .seq_cst, .seq_cst) orelse return;
    }
}

/// `<main>-stores` for `main_path`, absolute, so that the bound-store rows
/// that name its files do not depend on the working directory.
fn promotedDir(buffer: []u8, main_path: []const u8) Error![:0]u8 {
    var copy_buffer: [max_path_bytes]u8 = undefined;
    const copy = std.fmt.bufPrintSentinel(&copy_buffer, "{s}", .{main_path}, 0) catch return error.Io;
    const base = std.fs.path.basename(main_path);
    const parent = sidecar_module.parentOf(copy);
    var resolved: os.PathBuf = undefined;
    const dir = os.realPath(parent, &resolved) orelse return error.Io;
    const sep: []const u8 = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
    return std.fmt.bufPrintSentinel(buffer, "{s}{s}{s}" ++ promoted_dir_suffix, .{ dir, sep, base }, 0) catch error.Io;
}

/// The member files of `before` that `after` does not have (#594): a store
/// the source unbound. A reader that has one attached keeps it (it is
/// unlinked, not truncated); one that resolves its members again uses the
/// map, which no longer names it. Best effort.
fn removeDeparted(main_path: []const u8, before: *const sidecar_module.Cut, after: *const sidecar_module.Cut) void {
    // Test mutation: the standby keeps a removed store's file.
    if (cwal.hooks and cwal.fault.mutated("standby-keeps-departed")) return;
    var removed = false;
    for (before.slice()) |member| {
        if (member.slot == 0) continue;
        if (after.find(member.slot)) |now| if (now.incarnation == member.incarnation) continue;
        var buffer: [max_path_bytes]u8 = undefined;
        const path = memberPath(&buffer, main_path, member.slot, member.incarnation) catch continue;
        removeMemberFiles(path);
        removed = true;
    }
    if (!removed) return;
    var dir_buffer: [max_path_bytes]u8 = undefined;
    const dir = map_module.membersDir(&dir_buffer, main_path) catch return;
    sidecar_module.cellSyncDir("member", dir) catch {};
}

/// A member file's companions besides SQLite's: CWAL's ownership lock and
/// its gate (`cwal.Conn.acquireMember`).
const member_lock_suffixes = [_][]const u8{ "-cwal-own", "-cwal-mgate" };

/// A member file, its SQLite companions and then its CWAL locks. Best
/// effort. The path is never used again (a new incarnation is a new
/// name), so a handle that still holds a removed lock excludes nobody.
fn removeMemberFiles(path: [:0]const u8) void {
    for ([_][]const u8{ "-wal", "-shm", "" } ++ member_lock_suffixes) |suffix| {
        var buffer: [max_path_bytes]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buffer, "{s}{s}", .{ path, suffix }, 0) catch continue;
        // Windows deletes no file that SQLite has open, and each refusal
        // takes a second: leave the rest to `removeUnmapped`.
        if (os.exists(name)) sidecar_module.cellUnlink("member", name) catch |err| if (err == error.Busy) return;
    }
}

/// At the applier's open, under the standby's lock: remove each member
/// file that no record of the map names (#594), one whose removal a crash
/// interrupted (`removeDeparted`), or one a crashed apply wrote before its
/// map records (its redo writes it again).
fn removeUnmapped(main_path: []const u8, map: *const map_module.Writer) void {
    if (cwal.hooks and cwal.fault.mutated("standby-keeps-departed")) return;
    var dir_buffer: [max_path_bytes]u8 = undefined;
    const dir = map_module.membersDir(&dir_buffer, main_path) catch return;
    const io = std.Io.Threaded.global_single_threaded.io();
    var handle = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer handle.close(io);
    var removed = false;
    var iterator = handle.iterate();
    while (iterator.next(io) catch return) |entry| {
        const member = parseMemberName(entry.name) orelse continue;
        const mapped = for (map.records.items.items) |r| {
            if (r.present and r.slot == member.slot and r.incarnation == member.incarnation) break true;
        } else false;
        if (mapped) continue;
        var buffer: [max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buffer, "{s}/{s}", .{ dir, entry.name }, 0) catch continue;
        sidecar_module.cellUnlink("member", path) catch continue;
        removed = true;
    }
    if (removed) sidecar_module.cellSyncDir("member", dir) catch {};
}

/// `<slot>-<incarnation>.zova`, optionally with `-wal`, `-shm` or a CWAL
/// lock's suffix. A reader that attaches a store while its file is being
/// removed creates the locks again; the next open removes them.
fn parseMemberName(name: []const u8) ?struct { slot: u32, incarnation: u64 } {
    var base = name;
    for ([_][]const u8{ "-wal", "-shm" } ++ member_lock_suffixes) |suffix| {
        if (std.mem.endsWith(u8, base, suffix)) base = base[0 .. base.len - suffix.len];
    }
    if (!std.mem.endsWith(u8, base, ".zova")) return null;
    base = base[0 .. base.len - ".zova".len];
    const dash = std.mem.indexOfScalar(u8, base, '-') orelse return null;
    const slot = std.fmt.parseInt(u32, base[0..dash], 10) catch return null;
    const incarnation = std.fmt.parseInt(u64, base[dash + 1 ..], 10) catch return null;
    if (slot == 0 or slot >= sidecar_module.max_members) return null;
    return .{ .slot = slot, .incarnation = incarnation };
}

/// Step 8 of `promote`: what is left of the sidecar in `<main>-stores`.
/// Best effort: nothing reads these files any more.
fn removeSidecarFiles(stores_dir: [:0]const u8) void {
    for ([_][]const u8{ sidecar_module.record_name, fence_name, members_name ++ "/" ++ map_module.file_name }) |name| {
        var buffer: [max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buffer, "{s}/{s}", .{ stores_dir, name }, 0) catch continue;
        os.unlink(path) catch {};
    }
    var buffer: [max_path_bytes]u8 = undefined;
    const envelopes = std.fmt.bufPrintSentinel(&buffer, "{s}/" ++ sidecar_module.envelopes_name, .{stores_dir}, 0) catch return;
    removeFlatDir(envelopes);
    // The open prepares are in `<main>-prep` now.
    const prepared = std.fmt.bufPrintSentinel(&buffer, "{s}/" ++ sidecar_module.prepared_name, .{stores_dir}, 0) catch return;
    removeFlatDir(prepared);
    sidecar_module.cellSyncDir("promote", stores_dir) catch {};
}

/// Delete `dir` and the files in it.
fn removeFlatDir(dir: [:0]const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var handle = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer handle.close(io);
    var iterator = handle.iterate();
    while (iterator.next(io) catch return) |entry| {
        var buffer: [max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buffer, "{s}/{s}", .{ dir, entry.name }, 0) catch continue;
        os.unlink(path) catch {};
    }
    os.rmdir(dir) catch {};
}

/// The applier's schema name for `slot`: CWAL's default (`main`, `m<slot>`).
fn schemaName(buffer: []u8, slot: u32) [:0]const u8 {
    if (slot == 0) return "main";
    return std.fmt.bufPrintSentinel(buffer, "m{d}", .{slot}, 0) catch unreachable;
}

fn stepInsert(conn: *cwal.Conn, insert: ?*c.sqlite3_stmt) Error!void {
    const rc = c.sqlite3_step(insert);
    _ = c.sqlite3_reset(insert);
    if (rc != c.SQLITE_DONE) {
        return conn.refusalError() orelse error.Sqlite;
    }
}

fn queryInt(db: ?*c.sqlite3, sql: [:0]const u8) Error!u64 {
    var statement: ?*c.sqlite3_stmt = null;
    if (cwal.zova_prepare(db, sql.ptr, -1, 0, &statement, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.Sqlite;
    return std.math.cast(u64, c.sqlite3_column_int64(statement, 0)) orelse error.Sqlite;
}
