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

fn bindStore(self: *Database, conn: *cwal_set.Conn) Error!void {
    try self.sqlite_db.commit();
    _ = cwal_set.checkpointMainFull(conn);
    try cwal_set.refresh(conn);
    try self.syncStores();
}
