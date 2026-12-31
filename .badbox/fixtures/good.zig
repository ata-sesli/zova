// The accepted forms of the shapes in bad.zig, for `badbox test`. Not compiled.

fn commit(self: *Database) Error!void {
    self.db.commit() catch |err| {
        self.db.rollback() catch {};
        return err;
    };
    errdefer {
        self.db.rollbackToSavepoint("copy") catch {};
        self.db.releaseSavepoint("copy") catch {};
    }
}

fn holders(self: *Database) Error!u32 {
    const conn = self.cwal_conn orelse return error.Misuse;
    return conn.holders();
}

fn copyInto(self: *Database, path: [:0]const u8) Error!void {
    const read_scope = try self.beginRead(null);
    defer self.endRead(read_scope);
    try self.inlineBoundStoresIntoDestination(path, null);
}

fn hasChanged(self: *Database) Error!bool {
    try self.refreshStores();
    var buffer: [max_set_members]Member = undefined;
    return self.changed(self.setMembers(&buffer));
}

fn copyMembers(self: *Database) Error!void {
    const scope = try self.beginRead(null);
    defer self.endRead(scope);
    try self.syncStores();
    for (self.setMembers(&self.buffer)) |member| try self.copyMember(member);
}

fn appendIdentifier(buffer: *std.ArrayList(u8), name: []const u8) !void {
    try buffer.append(allocator, '"');
    for (name) |byte| {
        if (byte == '"') try buffer.append(allocator, '"');
        try buffer.append(allocator, byte);
    }
    try buffer.append(allocator, '"');
}

fn searchColumn(ctx: *c.sqlite3_context, row: Row) void {
    sqlite.resultText(ctx, row.id);
    c.sqlite3_result_blob64(ctx, row.copy.ptr, row.copy.len, c.sqlite3_free);
}

fn isPragma(statement: *c.sqlite3_stmt) bool {
    var words = SqlWords.of(statement);
    return words.skip("pragma");
}

fn bindStore(self: *Database, conn: *cwal_set.Conn) Error!void {
    try self.sqlite_db.commit();
    _ = cwal_set.checkpointMainFull(conn);
    self.refreshStores() catch {};
}

fn restoreIntoMemory(self: *Database, copy: *sqlite.Database) Error!void {
    try clearCommitProtocol(copy);
}

fn acquireMember(conn: *Conn, path: []const u8, id: []const u8) Error!c_int {
    const fd = try openSideFile(path, "own");
    if (!lock(fd, .exclusive, .no_wait)) return error.MemberOwned;
    if (try conn.recordedSet(fd, id) != .ours) return error.MemberOwned;
    if (os.pwrite(fd, id.ptr, id.len, 0) < 0) return error.Io;
    return fd;
}

fn listCandidate(self: *Database, conn: *cwal_set.Conn, path: [:0]const u8) Error!void {
    try cwal_set.refuseLeftStoreWal(path);
    try cwal_set.refuseOtherFile(path, identity);
    try cwal_set.prepareStore(conn, path);
    try cwal_set.writePendingKey(&self.sqlite_db, path);
}

fn endReplication(conn: *Conn, db: *sqlite.Database) Error!void {
    if (try replicationLayout(conn, db) == .disabled) return;
    try undoDeadBind(conn);
    try requireTransitionFiles(conn, .disable);
    try rollBackReplication(conn, db);
}

fn undoReplication(conn: *Conn, db: *sqlite.Database) Error!void {
    rollBackReplication(conn, db) catch |err| {
        _ = unwritableTransitionDetail(conn, err);
        return err;
    };
}

fn resetMarker(conn: *Conn, slot: u8, path: [:0]const u8, store: *sqlite.Database) Error!void {
    try conn.claimMember(slot, path);
    try claimStore(conn, slot, path);
    try store.exec("insert or replace into _zova_cwal_marker values (0, 0, 0)");
}

fn emptyWal(path: [:0]const u8) Error!void {
    var handle: ?*sqlite.c.sqlite3 = null;
    defer _ = sqlite.c.sqlite3_close_v2(handle);
    if (sqlite.c.sqlite3_open_v2(path.ptr, &handle, sqlite.c.SQLITE_OPEN_READWRITE, "cwal") != sqlite.c.SQLITE_OK) return error.CantOpen;
    var db: sqlite.Database = .{ .handle = handle.? };
    try db.exec("select 1 from sqlite_schema limit 1");
    try checkpointTruncate(&db, "main");
}

fn copyNodes(destination: *sqlite.Database, schema: Schema) Error!void {
    var insert = try prepareSchemaSql(destination,
        \\insert into {s}_zova_graph_nodes
        \\  (node_key, graph_key, node_id)
        \\values (?, ?, ?)
    , .{schema.prefix()});
    defer insert.deinit();
}

fn installRows(db: *sqlite.Database) Error!void {
    const started = try db.startSavepoint("extension_lifecycle");
    errdefer db.undoSavepoint("extension_lifecycle", started);
    try insertRows(db);
}

fn callerSavepoint(self: *Database, name: []const u8) Error!void {
    try self.sqlite_db.savepoint(name);
}

fn reserveNames(publication: *Publication, main: [:0]const u8) Error!void {
    try copy_files.checkName(main, null);
    try publication.reserve(0, main);
}

fn replaceMain(self: *CopyFiles, file: File) void {
    self.main.remove();
    allocator.free(self.main.unfinished);
    self.main.unfinished = file.unfinished;
    allocator.free(file.final);
}

fn endCopy(self: *CopyFiles) void {
    self.main.deinit();
    self.dropStores();
}

fn copyVectors(source: *sqlite.Database, destination: *sqlite.Database) Error!void {
    std.debug.assert(sqlite.c.sqlite3_get_autocommit(source.handle) == 0);
    try copyRows(source, destination);
}

fn undoBind(conn: *Conn, db: *sqlite.Database, slot: u8, path: []const u8) Error!void {
    try db.beginDeclared(Footprint.main);
    errdefer db.rollback() catch {};
    if (!unprotectCandidate(conn, slot, path)) return error.Busy;
    try db.exec("delete from main._zova_meta where key = 'cwal_pending_bind'");
    try db.commit();
}

fn createThing(path: [:0]const u8) Error!void {
    var files: CopyFiles = try .init(path, .create);
    defer files.deinit();
    try files.create();
    var raw = try sqlite.Database.open(files.main.unfinished);
    try initializeZovaSchema(&raw);
    raw.deinit();
    try files.publish();
}

fn copySet(locks: *SourceLocks, source: *sqlite.Database, bindings: []const Binding) Error!void {
    for (bindings) |binding| try locks.lockLegacy(binding.store_path);
    try copyForwardMember(source, "main");
    for (bindings) |binding| try copyForwardMember(binding.source, binding.staging_path);
}

fn migrateMember(staging_path: [:0]const u8, source_path: []const u8, progress: ?ProgressCallback) Error!void {
    try migration_impl.checkStagedCopy(staging_path, source_path, true);
    var staged = try sqlite.Database.open(staging_path);
    defer staged.deinit();
    try runMigrationsToCurrentReporting(&staged, progress, .main, 0);
}

fn runStep(db: *sqlite.Database, step: *const MigrationStep) Error!void {
    const names = try AppNames.keep(db);
    defer names.release();
    try db.beginImmediate();
    errdefer db.rollback() catch {};
    try step.apply(db);
    try db.commit();
}

fn reportBind(db: *Database, allocator: Allocator, out: *Writer) !void {
    try db.bindNamedStore(.object, "default", "objects.zova");
    const info = try db.namedStoreInfo(allocator, .object, "default") orelse return;
    try out.print("{s}", .{info.store_id});
}

fn openStore(db: *sqlite.Database, path: [:0]const u8, schema: []const u8) Error!sqlite.Database {
    try filesystem.attachExisting(db, path, schema);
    return filesystem.openExisting(path, .read_only);
}

fn readSource(source_path: [:0]const u8) Error!void {
    var source = try sqlite.Database.open(source_path);
    filesystem.keepWal(&source);
    defer filesystem.closeUnchanged(&source);
    try source.exec("select 1");
}

fn removeUnfinished(self: *const File) void {
    var buffer: [max_path_bytes]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    for ([_][]const u8{ "-wal", "-journal", "" }) |suffix| {
        const path = std.fmt.bufPrint(&buffer, "{s}{s}", .{ self.unfinished, suffix }) catch continue;
        cwd.deleteFile(io, path) catch {};
    }
}

fn applyImages(conn: *Conn, images: []const Image) Error!void {
    for (images) |image| conn.forgetSchema(image.slot);
    if (zova_page_apply_register(conn.db) != c.SQLITE_OK) return error.Sqlite;
    for (images) |image| try conn.applyImage(image);
}

fn putWhole(db: *sqlite.Database) Error!void {
    try db.beginImmediate();
    errdefer db.rollback() catch {};
    try db.exec("insert into t values (1)");
}

fn undoSignedLevel(acc: *Acc, allocator: std.mem.Allocator, level: c_int) void {
    acc.rollbackTo(allocator, level);
}

fn startKept(db: *c.sqlite3) bool {
    return zova_exec(db, "begin") == c.SQLITE_OK;
}

fn endAll(db: *c.sqlite3) void {
    loseAll(db, .caller);
}

fn commitLooked(db: *c.sqlite3, co: *Coordinator, before: Before) Error!void {
    co.prepare_commit(co.context, null) catch |err| return before.commitFailed(db, err);
}

fn keepOwnRead(conn: *Conn, statement: *c.sqlite3_stmt) void {
    conn.statement_read = sqlite.openStatement(conn.db, statement);
}

fn recordedOutcomeSeen(db: *Database, conn: *Conn, xid: [16]u8) Error!Outcome {
    const was_open = db.sqlite_db.beforeRaw();
    errdefer db.sqlite_db.afterRaw(was_open);
    return cwal_set.recordedOutcome(conn, xid);
}

fn flushSeen(self: *Tracker) Error!void {
    const was_open = self.db.beforeRaw();
    errdefer self.db.afterRaw(was_open);
    self.acc.flushPending() catch return error.SqliteError;
}

fn loseTold(handle: *c.sqlite3) void {
    zova_writes_lost(handle);
    if (observerOf(handle)) |observer| observer.ended(observer.context, false);
}

fn copyOpenSetDecided(self: *Database, path: [:0]const u8) Error!void {
    try self.refuseUndecidedCopy();
    var files: CopyFiles = try .init(path, .copy);
    defer files.deinit();
    try self.copySetPages(&files, true, null);
}

fn heldFootprint(conn: *Conn, w: u32) u32 {
    return (if (conn.prep_xid != null) conn.decl_r | conn.decl_w else conn.decl_r) & ~w;
}

fn prepareWithoutQuery(self: *Db, conn: *Conn, xid: Xid) !Token {
    if (try self.queryOpen()) return error.ObjectTransactionActive;
    return cwal_set.prepare(conn, xid);
}

fn putEntry(context: *c.sqlite3_context, db: *Db) void {
    put(db) catch |err| {
        sqlite.functionFailed(db.handle, err, errorMessage(err));
        return resultError(context, errorMessage(err));
    };
}

fn openBlob(db: *Db, table: [*:0]const u8, row: i64) Error!c_int {
    if (db.conflicted()) return error.Conflict;
    var blob: ?*c.sqlite3_blob = null;
    return c.sqlite3_blob_open(db.handle, "main", table, "x", row, 0, &blob);
}

fn compactSource(self: *Db, copy: *sqlite.Database) Error!void {
    var mode = try self.prepare("pragma main.auto_vacuum = incremental");
    try mode.finalize();
    try copy.exec("pragma main.auto_vacuum = incremental");
}

fn mainChanged(self: *Db, version: u32) Error!bool {
    if (try self.dataVersion("main") != version) return true;
    return false;
}

fn stepOnce(self: *Statement) c_int {
    return stepRaw(self.handle);
}

fn endQuietly(self: *Statement) void {
    _ = resetRaw(self.handle);
}

fn beginOverCurrentRead(conn: *Conn) Error!void {
    try refuseOldRead(conn);
    _ = adoptStatementRead(conn);
    conn.declare(null);
}

fn activate(self: *Database, conn: *Conn, slot: u8) Error!void {
    var undo = true;
    errdefer if (undo) cwal_set.undoBind(conn, slot);
    cwal_set.setMemberOp(conn, true, slot, "bind-window");
    undo = false;
    self.sqlite_db.commit() catch |err| {
        undo = cwal_set.settleFailedBind(conn, slot) == .unbound;
        return err;
    };
}

fn walSize(wal: [:0]const u8) Error!i64 {
    const fd: c_int = os.open(wal, .{ .access = .read_write }) catch |err| if (err == error.NotFound) -1 else return error.Io;
    return if (fd >= 0) fileSize(fd) orelse error.Io else 0;
}

fn layoutCertain(all: bool, state_file: [:0]const u8) Error!Layout {
    return if (all and try cwal.certain.exists(state_file.ptr, "state")) .enabled else .interrupted;
}

fn undoCertain(conn: *Conn, slot: u8, path: [:0]const u8) Error!Undo {
    const protected = !try cwal.certain.exists(path, "dead-bind") or try claimed(conn, path);
    return try undoPendingBind(conn, slot, path, protected);
}

fn openMember(path: [:0]const u8) Error!c_int {
    return os.open(path, .{}) catch |err| return if (err == error.NotFound) error.ReplicationNeedsBootstrap else error.Io;
}

// zig/raw-prepare (#924)
fn readsBesideAnOpenStatement(db: *c.sqlite3, sql: [*:0]const u8) bool {
    var statement: ?*c.sqlite3_stmt = null;
    return sqlite.zova_prepare(db, sql, -1, 0, &statement, null) == c.SQLITE_OK;
}

fn stepLostPart(self: *Statement, handle: *c.sqlite3, before: Before, frame: *Running) Error!Step {
    const result = self.stepChecked(frame);
    if (frame.lostPart()) return partLost(handle);
    if (before.gone(handle)) before.lost(handle);
    return result;
}

fn argumentText(value: ?*c.sqlite3_value) error{NoMemory}![]const u8 {
    const text = c.sqlite3_value_text(value) orelse
        return if (c.sqlite3_value_type(value) == c.SQLITE_NULL) "" else error.NoMemory;
    return text[0..@intCast(c.sqlite3_value_bytes(value))];
}

// zig/panics-on-windows (#938)
fn keepTime(cwd: std.Io.Dir, to: [:0]const u8, stat: std.Io.File.Stat) Error!void {
    const copy = cwd.openFile(io(), to, .{ .mode = .read_write }) catch return error.Io;
    defer copy.close(io());
    copy.setTimestamps(io(), .{ .modify_timestamp = .{ .new = stat.mtime } }) catch return error.Io;
}

// zig/panics-on-full-disk (#938)
fn copyBeside(source: std.Io.File, copy: std.Io.File, buf: []u8) Error!void {
    var done: u64 = 0;
    while (true) {
        const len = source.readPositionalAll(io(), buf, done) catch return error.Io;
        if (len == 0) return;
        copy.writePositionalAll(io(), buf[0..len], done) catch return error.Io;
        done += len;
    }
}
