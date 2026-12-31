// The shapes of confirmed bugs, for `badbox test`. Not compiled.

fn endStatementRead(conn: *Conn) void {
    if (c.sqlite3_get_autocommit(conn.db) == 0) conn.exec("commit") catch conn.rollbackOpen();
    conn.db.commit() catch {};
    conn.exec("END") catch {};
}

fn refreshStores(self: *Database) Error!void {
    const conn = self.cwal_conn orelse return;
    try refresh(conn);
}

fn compactTo(self: *Database, path: [:0]const u8) Error!void {
    try self.vacuumInto(path);
    try self.inlineBoundStoresIntoDestination(path, null);
}

fn hasChanged(self: *Database) Error!bool {
    var buffer: [max_set_members]Member = undefined;
    return self.changed(self.setMembers(&buffer));
}

fn appendIdentifier(buffer: *std.ArrayList(u8), name: []const u8) !void {
    try buffer.append(allocator, '"');
    try buffer.appendSlice(allocator, name);
    try buffer.append(allocator, '"');
}

fn searchColumn(ctx: *c.sqlite3_context, row: Row) void {
    c.sqlite3_result_text(ctx, row.id.ptr, @intCast(row.id.len), null);
    c.sqlite3_result_blob64(ctx, row.key.ptr, row.key.len, null);
}

fn isPragma(statement: *c.sqlite3_stmt) bool {
    const text = sqlAfterTrivia(std.mem.span(c.sqlite3_sql(statement) orelse return false));
    return std.ascii.startsWithIgnoreCase(text, "pragma");
}

fn bindStore(self: *Database, conn: *cwal_set.Conn) Error!void {
    try self.sqlite_db.commit();
    _ = cwal_set.checkpointMainFull(conn);
    try cwal_set.refresh(conn);
    try self.syncStores();
}

fn restoreIntoMemory(self: *Database, copy: *sqlite.Database) Error!void {
    if (self.cwal_conn != null) try clearCommitProtocol(copy);
}

fn acquireMember(path: []const u8, id: []const u8) Error!c_int {
    const fd = try openSideFile(path, "own");
    if (!lock(fd, .exclusive, .no_wait)) return error.MemberOwned;
    if (os.pwrite(fd, id.ptr, id.len, 0) < 0) return error.Io;
    return fd;
}

fn listCandidate(self: *Database, conn: *cwal_set.Conn, path: [:0]const u8) Error!void {
    try cwal_set.prepareStore(conn, path);
    try cwal_set.writePendingKey(&self.sqlite_db, path);
}

fn endReplication(conn: *Conn, db: *sqlite.Database) Error!void {
    if (try replicationLayout(conn, db) == .disabled) return;
    try rollBackReplication(conn, db);
}

fn resetMarker(conn: *Conn, slot: u8, path: [:0]const u8, store: *sqlite.Database) Error!void {
    try conn.claimMember(slot, path);
    try store.exec("insert or replace into _zova_cwal_marker values (0, 0, 0)");
}

fn emptyWal(path: [:0]const u8) Error!void {
    var handle: ?*sqlite.c.sqlite3 = null;
    defer _ = sqlite.c.sqlite3_close_v2(handle);
    if (sqlite.c.sqlite3_open_v2(path.ptr, &handle, sqlite.c.SQLITE_OPEN_READWRITE, "cwal") != sqlite.c.SQLITE_OK) return error.CantOpen;
    if (sqlite.c.sqlite3_wal_checkpoint_v2(handle, "main", sqlite.c.SQLITE_CHECKPOINT_TRUNCATE, null, null) != sqlite.c.SQLITE_OK) return error.Busy;
}

fn copyNodes(destination: *sqlite.Database, schema: Schema) Error!void {
    var insert = try prepareSchemaSql(destination,
        \\insert into {s}_zova_graph_nodes
        \\  (graph_key, node_id)
        \\values (?, ?)
    , .{schema.prefix()});
    defer insert.deinit();
}

fn installRows(db: *sqlite.Database) Error!void {
    try db.savepoint("extension_lifecycle");
    errdefer {
        db.rollbackToSavepoint("extension_lifecycle") catch {};
        db.releaseSavepoint("extension_lifecycle") catch {};
    }
    try insertRows(db);
}

fn reserveNames(publication: *Publication, main: [:0]const u8) Error!void {
    try publication.reserve(0, main);
}

fn replaceMain(self: *CopyFiles, file: File) void {
    self.main.remove();
    self.main.deinit();
    self.main = file;
}

fn copyVectors(source: *sqlite.Database, destination: *sqlite.Database) Error!void {
    const started = try source.startSavepoint(copy_name);
    errdefer source.undoSavepoint(copy_name, started);
    try copyRows(source, destination);
}

fn disableReplication(conn: *Conn, db: *sqlite.Database) Error!void {
    const layout = try replicationLayout(conn, db);
    if (layout == .disabled) return;
    try requireTransitionFiles(conn, .disable);
}

fn undoBind(conn: *Conn, db: *sqlite.Database, slot: u8, path: []const u8) Error!void {
    if (!unprotectCandidate(conn, slot, path)) return error.Busy;
    try deletePendingKey(db);
}

fn createThing(path: [:0]const u8) Error!void {
    try reserveDestinationZovaFile(path);
    var raw = try sqlite.Database.open(path);
    defer raw.deinit();
    try initializeZovaSchema(&raw);
}

fn copySet(source: *sqlite.Database, bindings: []const Binding) Error!void {
    try source.beginImmediate();
    try copyForwardMember(source, "main");
    for (bindings) |binding| try copyForwardMember(binding.source, binding.staging_path);
}

fn migrateMember(staging_path: [:0]const u8, progress: ?ProgressCallback) Error!void {
    var staged = try sqlite.Database.open(staging_path);
    defer staged.deinit();
    try runMigrationsToCurrentReporting(&staged, progress, .main, 0);
}

fn runStep(db: *sqlite.Database, step: *const MigrationStep) Error!void {
    try db.beginImmediate();
    errdefer db.rollback() catch {};
    try step.apply(db);
    try db.commit();
}

fn reportBind(db: *Database, allocator: Allocator, out: *Writer) !void {
    try db.bindNamedStore(.object, "default", "objects.zova");
    const info = (try db.namedStoreInfo(allocator, .object, "default")).?;
    try out.print("{s}", .{info.store_id});
}

fn openStore(path: [:0]const u8) Error!sqlite.Database {
    var db = try sqlite.Database.openWithFlags(path, .read_only);
    try db.attachDatabase(path, "store");
    errdefer db.deinit();
    try db.exec("pragma query_only=on");
    return db;
}

fn readSource(source_path: [:0]const u8) Error!void {
    var source = try sqlite.Database.open(source_path);
    defer source.deinit();
    try source.exec("select 1");
}

fn takeName(from: []const u8, to: []const u8) Error!void {
    var buffer: [max_path_bytes]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    for ([_][]const u8{ "-wal", "-journal" }) |suffix| {
        const left = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ to, suffix });
        cwd.deleteFile(io, left) catch {};
    }
    try cwd.rename(from, cwd, to, io);
}

fn applyImages(conn: *Conn, images: []const Image) Error!void {
    if (zova_page_apply_register(conn.db) != c.SQLITE_OK) return error.Sqlite;
    for (images) |image| try conn.applyImage(image);
}

fn putHalf(db: *sqlite.Database) Error!void {
    try db.exec("begin immediate");
    errdefer db.exec("rollback") catch {};
    try db.exec("insert into t values (1)");
}

fn undoLevel(acc: *Acc, allocator: std.mem.Allocator, level: c_int) void {
    acc.rollbackTo(allocator, @intCast(level));
}

fn startRaw(db: *c.sqlite3) bool {
    return c.sqlite3_exec(db, "begin", null, null, null) == c.SQLITE_OK;
}

fn endRaw(db: *c.sqlite3) bool {
    return c.sqlite3_exec(db, "rollback", null, null, null) == c.SQLITE_OK;
}

fn commitPlain(co: *Coordinator) Error!void {
    try co.prepare_commit(co.context, null);
}

fn keepRead(conn: *Conn) void {
    conn.statement_read = conn.openStatement();
}

fn recordedOutcomeUnseen(db: *Database, conn: *Conn, xid: [16]u8) Error!Outcome {
    if (db.sqlite_db.conflicted()) return error.Conflict;
    return cwal_set.recordedOutcome(conn, xid);
}

fn flushUnseen(self: *Tracker) Error!void {
    self.acc.flushPending() catch return error.SqliteError;
}

fn loseUntold(handle: *c.sqlite3) void {
    zova_writes_lost(handle);
}

fn copyOpenSet(self: *Database, path: [:0]const u8) Error!void {
    var files: CopyFiles = try .init(path, .copy);
    defer files.deinit();
    try self.copySetPages(&files, true, null);
}

fn declaredFootprint(conn: *Conn, w: u32) u32 {
    return conn.decl_r & ~w;
}

fn prepareBesideQuery(conn: *Conn, xid: Xid) !Token {
    return cwal_set.prepare(conn, xid);
}

fn putEntry(context: *c.sqlite3_context, db: *Db) void {
    put(db) catch |err| return resultError(context, errorMessage(err));
}

fn searchEntries(cursor: *Cursor, db: *Db) c_int {
    find(db) catch |err| return setCursorError(cursor, errorMessage(err));
    return c.SQLITE_OK;
}

fn walkFrom(cursor: *Cursor, db: *Db) c_int {
    walk(db) catch |err| return setWalkCursorError(cursor, errorMessage(err));
    return c.SQLITE_OK;
}

fn openBlob(db: *Db, table: [*:0]const u8, row: i64) c_int {
    var blob: ?*c.sqlite3_blob = null;
    return c.sqlite3_blob_open(db.handle, "main", table, "x", row, 0, &blob);
}

fn compactSource(self: *Db) Error!void {
    try self.sqlite_db.exec("pragma main.auto_vacuum = incremental");
}

fn mainChanged(self: *Db, version: u32, has_stores: bool) Error!bool {
    if (has_stores and try self.dataVersion("main") != version) return true;
    return false;
}

fn stepOnce(self: *Statement) c_int {
    return c.sqlite3_step(self.handle);
}

fn endQuietly(self: *Statement) void {
    _ = c.sqlite3_reset(self.handle);
}

fn beginOverRead(conn: *Conn) void {
    _ = adoptStatementRead(conn);
    conn.declare(null);
}

fn activate(self: *Database, conn: *Conn, slot: u8) Error!void {
    var undo = true;
    errdefer if (undo) cwal_set.undoBind(conn, slot);
    cwal_set.setMemberOp(conn, true, slot, "bind-window");
    undo = false;
    try self.sqlite_db.commit();
}

fn walSize(wal: [:0]const u8) Error!i64 {
    const fd: c_int = os.open(wal, .{ .access = .read_write }) catch -1;
    return if (fd >= 0) fileSize(fd) orelse error.Io else 0;
}

fn layoutUnsure(all: bool, state_file: [:0]const u8) Layout {
    return if (all and protect.exists(state_file.ptr)) .enabled else .interrupted;
}

fn undoUnsure(conn: *Conn, slot: u8, path: [:0]const u8) Error!Undo {
    const protected = !cwal.os.exists(path) or try claimed(conn, path);
    return try undoPendingBind(conn, slot, path, protected);
}

fn openMember(path: [:0]const u8) Error!c_int {
    return os.open(path, .{}) catch return error.ReplicationNeedsBootstrap;
}

// zig/raw-prepare (#924)
fn readsBesideAnOpenStatement(db: *c.sqlite3, sql: [*:0]const u8) bool {
    var statement: ?*c.sqlite3_stmt = null;
    return c.sqlite3_prepare_v2(db, sql, -1, &statement, null) == c.SQLITE_OK;
}

fn stepEndStateOnly(self: *Statement, handle: *c.sqlite3, before: Before, frame: *Running) Error!Step {
    const result = self.stepChecked(frame);
    if (before.gone(handle)) before.lost(handle);
    return result;
}

fn argumentOrEmpty(value: ?*c.sqlite3_value) []const u8 {
    const text = c.sqlite3_value_text(value) orelse return "";
    return text[0..@intCast(c.sqlite3_value_bytes(value))];
}

// zig/panics-on-windows (#938)
fn keepTime(cwd: std.Io.Dir, to: [:0]const u8, stat: std.Io.File.Stat) Error!void {
    cwd.setTimestamps(io(), to, .{ .modify_timestamp = .{ .new = stat.mtime } }) catch return error.Io;
}

// zig/panics-on-full-disk (#938)
fn copyBeside(cwd: std.Io.Dir, from: [:0]const u8, to: [:0]const u8) Error!void {
    cwd.copyFile(from, cwd, to, io(), .{}) catch return error.Io;
}
