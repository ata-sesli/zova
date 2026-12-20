//! The bootstrap export (#363): a replication-enabled source writes a
//! bootstrap directory, from which `Standby.create` makes a standby that
//! follows the source's history (docs/replication-format.md, "Bootstrap
//! directory" and "Bootstrap export").
//!
//! `exportBootstrap` takes the history's next cut k, as the producer does,
//! and inside that cut's read snapshot writes each member's pages as
//! `<dest>/<slot>.zova`: exactly its page count at cut k, read through
//! SQLite's pager (`zova_page_read` in src/zova_sqlite.c), WAL frames
//! included. `position` is written last and is the commit point: the
//! history, k, `cut_generation` k and the cut's members from envelope k's
//! entries. A directory without `position` is not a bootstrap, and
//! `Standby.create` refuses it with `ReplicationNeedsBootstrap`.
//!
//! The history lock is held only while the cut is taken, so a producer
//! keeps cutting k+1, k+2, ... while the pages are copied. The snapshot's
//! read mark keeps the members' WALs from restarting until the copy ends:
//! a long export grows them, and a RESTART or TRUNCATE checkpoint returns
//! busy meanwhile. Copy lag does not grow from the export while a producer
//! runs. A history invalidated (or re-minted) before `position` is written
//! fails the export with the history's error, and no `position` is
//! written.
//!
//! The export also writes `prepared` (#414) before `position`: a
//! `prepared` record, with its images, for every transaction in the cut's
//! open set O_k, also when there is none. The export pins its floor before
//! its cut, so no cut deletes a retired sidecar it reads; the images are
//! read after the history lock is released (`Conn.replExport`).

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("cwal_sys");
const c = @import("sqlite_c");
const cwal = @import("cwal/cwal.zig");
const format = @import("replication_format.zig");
const sidecar_module = @import("replication_sidecar.zig");

const Conn = cwal.Conn;
const Record = sidecar_module.Record;
const libc = sidecar_module.libc;

extern fn zova_page_read(db: ?*c.sqlite3, schema: [*:0]const u8, pgno: c_uint, out: ?*anyopaque, out_len: c_int) c_int;

pub const Error = sidecar_module.Error || Conn.ReplError;

pub const Position = sidecar_module.Position;

/// Test hook: runs inside the copy's read snapshot, after the first member
/// file is written (src/replication_export_tests.zig).
pub var test_during_copy: if (builtin.is_test) ?*const fn () anyerror!void else void = if (builtin.is_test) null else {};

/// Write a bootstrap of the source history at a new cut k to `dest_dir`,
/// which must not exist (`DestinationExists`), and return {history_id, k}.
/// On an error, the files it created are removed; a crash leaves
/// `dest_dir` without `position`. `standby_name`: register it for
/// retention at k in the cut's own state store (#364); an error after the
/// cut forgets it again, best effort.
pub fn exportBootstrap(conn: *Conn, dest_dir: []const u8, standby_name: ?[]const u8) Error!Position {
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buffer, "{s}", .{dest_dir}, 0) catch return error.Io;
    if (sidecar_module.cellMkdir("export", dir) != 0) return if (std.c._errno().* == sys.EEXIST) error.DestinationExists else error.Io;
    var copier: Copier = .{ .dir = dir };
    errdefer copier.removeFiles();
    // `copy` runs only after the cut, and its registration, is stored.
    errdefer if (standby_name) |name| if (copier.cut_stored) conn.replForgetStandby(name) catch {};

    const k = try conn.replExport(&copier, standby_name);
    sidecar_module.crashPoint("export-copied");

    // A history given up while the pages were copied: no bootstrap.
    const status = (try conn.replStatus()) orelse return error.ProtocolViolation;
    if (!std.mem.eql(u8, &status.history_id, &copier.history_id)) return error.ReplicationHistoryInvalidated;
    if (status.invalidation) |inval| return if (inval.reason == .discontinuity) error.ReplicationHistoryDiscontinuity else error.ReplicationHistoryInvalidated;

    const bytes = try conn.replReadEnvelope(std.heap.c_allocator, copier.history_id, k);
    defer std.heap.c_allocator.free(bytes);
    const view = format.decode(bytes) catch return error.ReplicationStateCorrupt;
    if (view.k != k or !std.mem.eql(u8, &view.history_id, &copier.history_id)) return error.ReplicationStateCorrupt;
    const record: Record = .{
        .history_id = copier.history_id,
        .k = k,
        // The standby's membership starts at k.
        .cut_generation = k,
        .cut = sidecar_module.Cut.ofEnvelope(view),
    };
    // Envelope k describes exactly the files written.
    if (record.cut.len != copier.count) return error.ReplicationStateCorrupt;
    for (record.cut.slice(), copier.files[0..copier.count]) |member, file| {
        if (member.slot != file.slot or member.page_size != file.page_size or member.db_pages != file.db_pages) return error.ReplicationStateCorrupt;
    }

    // The member files' and `prepared`'s names are durable before
    // `position` names them.
    try sidecar_module.cellSyncDir("export", dir);
    var position: [sidecar_module.record_slot_len]u8 = undefined;
    sidecar_module.encodeBootstrapPosition(&record, &position);
    try copier.writeFile(sidecar_module.bootstrap_position_name, &position);
    sidecar_module.crashPoint("export-position");
    try sidecar_module.cellSyncDir("export", dir);
    var parent_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const parent_path = std.fmt.bufPrintSentinel(&parent_buffer, "{s}", .{dest_dir}, 0) catch return error.Io;
    try sidecar_module.cellSyncDir("export", sidecar_module.parentOf(parent_path));
    return .{ .history_id = copier.history_id, .k = k };
}

/// Writes the member files inside the cut's read snapshot
/// (`Conn.replExport`) and remembers what it wrote.
const Copier = struct {
    dir: [:0]const u8,
    history_id: format.HistoryId = @splat(0),
    files: [sidecar_module.max_members]File = undefined,
    count: usize = 0,
    position_written: bool = false,
    prepared_written: bool = false,
    cut_stored: bool = false,

    const File = struct { slot: u8, page_size: u32, db_pages: u32 };

    /// Called by `Conn.replExport` with every member of cut k, main first.
    pub fn copy(self: *Copier, db: ?*c.sqlite3, history_id: format.HistoryId, k: u64, members: []const Conn.ExportMember) Error!void {
        _ = k;
        self.cut_stored = true;
        self.history_id = history_id;
        const buffer = std.heap.c_allocator.alloc(u8, format.max_page_size) catch return error.NoMemory;
        defer std.heap.c_allocator.free(buffer);
        for (members) |member| {
            var name_buffer: [8]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buffer, "{d}.zova", .{member.slot}) catch unreachable;
            const fd = try self.create(name);
            self.files[self.count] = .{ .slot = member.slot, .page_size = member.page_size, .db_pages = member.db_pages };
            self.count += 1;
            defer _ = sys.close(fd);
            const page = buffer[0..member.page_size];
            var pgno: u32 = 1;
            while (pgno <= member.db_pages) : (pgno += 1) {
                const rc = zova_page_read(db, member.schema.ptr, pgno, page.ptr, @intCast(page.len));
                if (rc == c.SQLITE_NOMEM) return error.NoMemory;
                if (rc != c.SQLITE_OK) return error.Sqlite;
                try sidecar_module.cellWrite("export", fd, page, @as(u64, pgno - 1) * member.page_size);
            }
            sidecar_module.crashPoint("export-member");
            if (builtin.is_test and self.count == 1) if (test_during_copy) |hook| hook() catch return error.Io;
            // A new file: fsync, not fdatasync, so its size reaches the disk.
            // Test mutation: the member file is left unsynced.
            if (!(cwal.hooks and cwal.fault.mutated("export-unsynced-member"))) try sidecar_module.cellSync("export", fd, .full);
        }
    }

    /// Called by `Conn.replExport` with a `prepared` record for every
    /// transaction in O_k, ascending by xid: write `prepared` and fsync it.
    pub fn prepared(self: *Copier, history_id: format.HistoryId, k: u64, records: []const format.Record) Error!void {
        const bytes = std.heap.c_allocator.alloc(u8, format.bootstrapPreparedLen(records)) catch return error.NoMemory;
        defer std.heap.c_allocator.free(bytes);
        format.encodeBootstrapPrepared(history_id, k, records, bytes);
        const fd = try self.create(sidecar_module.bootstrap_prepared_name);
        self.prepared_written = true;
        defer _ = sys.close(fd);
        try sidecar_module.cellWrite("export", fd, bytes, 0);
        sidecar_module.crashPoint("export-prepared");
        try sidecar_module.cellSync("export", fd, .full);
    }

    fn create(self: *Copier, name: []const u8) Error!c_int {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buffer, "{s}/{s}", .{ self.dir, name }, 0) catch return error.Io;
        return sidecar_module.cellCreate("export", path);
    }

    fn writeFile(self: *Copier, name: []const u8, bytes: []const u8) Error!void {
        const fd = try self.create(name);
        self.position_written = true;
        defer _ = sys.close(fd);
        try sidecar_module.cellWrite("export", fd, bytes, 0);
        try sidecar_module.cellSync("export", fd, .full);
    }

    /// After a failed export: remove `position` first, then the member
    /// files and the directory. Best effort.
    fn removeFiles(self: *Copier) void {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (self.position_written) {
            if (std.fmt.bufPrintSentinel(&buffer, "{s}/" ++ sidecar_module.bootstrap_position_name, .{self.dir}, 0)) |path| {
                _ = sys.unlink(path.ptr);
            } else |_| {}
        }
        if (self.prepared_written) {
            if (std.fmt.bufPrintSentinel(&buffer, "{s}/" ++ sidecar_module.bootstrap_prepared_name, .{self.dir}, 0)) |path| {
                _ = sys.unlink(path.ptr);
            } else |_| {}
        }
        for (self.files[0..self.count]) |file| {
            if (std.fmt.bufPrintSentinel(&buffer, "{s}/{d}.zova", .{ self.dir, file.slot }, 0)) |path| {
                _ = sys.unlink(path.ptr);
            } else |_| {}
        }
        _ = sys.rmdir(self.dir.ptr);
    }
};
