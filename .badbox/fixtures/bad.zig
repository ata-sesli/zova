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

fn isPragma(statement: *c.sqlite3_stmt) bool {
    const text = sqlAfterTrivia(std.mem.span(c.sqlite3_sql(statement) orelse return false));
    return std.ascii.startsWithIgnoreCase(text, "pragma");
}
