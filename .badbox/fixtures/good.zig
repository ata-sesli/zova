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

fn bindStore(self: *Database, conn: *cwal_set.Conn) Error!void {
    try self.sqlite_db.commit();
    _ = cwal_set.checkpointMainFull(conn);
    self.refreshStores() catch {};
}
