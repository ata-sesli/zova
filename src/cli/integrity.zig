//! SQLite's `integrity_check` of main and of every bound store, for
//! `check --deep` (#802).
//!
//! It finds what `quick_check` finds, and compares each index with its table
//! besides: a row that is in one and not in the other.
//!
//! For that it computes each index entry again, so it calls the functions
//! that an index expression, a partial index or a virtual column uses. One
//! that only the application has makes SQLite refuse the whole check. The
//! file then gets `quick_check`, and each table its own `integrity_check`; a
//! table that this one refuses too is a warning, not a failure, because the
//! file can be healthy.
//!
//! An application can also replace a function or collation that SQLite has,
//! such as `lower` or `NOCASE`. A healthy index that uses it then looks
//! damaged here. An index holds the real column values whatever its order, so
//! they are compared with the table's (`compareIndex`): if they are equal, only
//! the order is in doubt, and that is a warning too.

const std = @import("std");
const zova = @import("zova");

const sqlite = zova.sqlite;
const c = sqlite.c;
const Warning = @import("types.zig").DiagnosticReport.CheckConstraintWarning;

/// Why the check of a file did not end with `ok`.
pub const Failure = struct {
    err: anyerror,
    /// False when the check stopped before its end for a reason that says
    /// nothing about the file: `Busy`, memory, or an I/O error.
    damage: bool,
    /// The file, then SQLite's first finding or its error.
    message: []u8,
};

/// One file of the set.
pub const Place = struct {
    schema: []const u8,
    label: []const u8,
    path: []const u8,
    /// The bound store's name, or null for main.
    store: ?[]const u8 = null,
};

pub const Checker = struct {
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    /// The tables and indexes that could not be verified.
    warnings: std.ArrayList(Warning) = .empty,
    /// `schema.index` of each index whose values are the table's, but whose
    /// order SQLite's own collation does not explain.
    reordered: std.StringHashMapUnmanaged(void) = .empty,

    pub fn deinit(self: *Checker) void {
        var names = self.reordered.keyIterator();
        while (names.next()) |name| self.allocator.free(name.*);
        self.reordered.deinit(self.allocator);
        for (self.warnings.items) |*warning| warning.deinit(self.allocator);
        self.warnings.deinit(self.allocator);
    }

    /// The first file whose check fails, or null when every file passes.
    /// Inside the caller's transaction, every file is read at one commit.
    pub fn checkSet(self: *Checker, db: *zova.Database, main_path: []const u8) !?Failure {
        if (try self.checkFile(.{ .schema = "main", .label = "the main database", .path = main_path })) |failure| return failure;
        var stores = try db.listStoresWithoutEpochs(self.allocator);
        defer stores.deinit(self.allocator);
        for (stores.items) |*store| {
            const schema = store.schema();
            var buffer: [128]u8 = undefined;
            const label = std.fmt.bufPrint(&buffer, "the {s} \"{s}\"", .{ store.kind.role(), store.name }) catch store.name;
            if (try self.checkFile(.{ .schema = schema.sqliteName(), .label = label, .path = store.path, .store = store.name })) |failure| return failure;
        }
        return null;
    }

    pub fn checkFile(self: *Checker, place: Place) !?Failure {
        const refusal = switch (try self.run("integrity_check", null, place)) {
            .ok => return null,
            .failed => |failure| return failure,
            .refused => |failure| failure,
        };
        const warned = self.warnings.items.len;
        const found = self.checkTables(place) catch |err| {
            self.allocator.free(refusal.message);
            return err;
        };
        // When every table passes alone, the refusal has another cause.
        if (found == null and self.warnings.items.len == warned) return refusal;
        self.allocator.free(refusal.message);
        return found;
    }

    fn checkTables(self: *Checker, place: Place) !?Failure {
        switch (try self.run("quick_check", null, place)) {
            .ok => {},
            .failed, .refused => |failure| return failure,
        }
        var sql_buffer: [256]u8 = undefined;
        const sql = try std.fmt.bufPrintSentinel(&sql_buffer, "select name from \"{s}\".sqlite_schema where type = 'table' and rootpage > 0 order by name", .{place.schema}, 0);
        var tables = self.db.prepare(sql) catch |err| return try self.errorFailure(place, err);
        defer tables.deinit();
        while ((tables.step() catch |err| return try self.errorFailure(place, err)) == .row) {
            const table = tables.columnText(0);
            switch (try self.run("integrity_check", table, place)) {
                .ok => {},
                .failed => |failure| return failure,
                .refused => |failure| {
                    defer self.allocator.free(failure.message);
                    try self.warn(place, "the indexes of table {s} were not compared with its rows: {s}", .{ table, failure.message });
                },
            }
        }
        return null;
    }

    fn warn(self: *Checker, place: Place, comptime format: []const u8, args: anytype) !void {
        const detail = try std.fmt.allocPrint(self.allocator, format, args);
        errdefer self.allocator.free(detail);
        const store = if (place.store) |name| try self.allocator.dupe(u8, name) else null;
        errdefer if (store) |name| self.allocator.free(name);
        try self.warnings.append(self.allocator, .{ .store = store, .detail = detail });
    }

    const Outcome = union(enum) {
        ok,
        failed: Failure,
        /// SQLite could not run the check: it does not know a function or a
        /// collation that the schema names.
        refused: Failure,
    };

    /// SQLite ends a check after this many findings, unless it gets another
    /// number.
    const default_most = 100;

    /// `check` of the whole file, or of one table and its indexes.
    fn run(self: *Checker, comptime check: []const u8, table: ?[]const u8, place: Place) !Outcome {
        const found = try self.runUpTo(check, table, place, default_most) orelse {
            // Every finding so far has an explanation, but SQLite stopped.
            // The pragma takes a table or a number, not both.
            if (table) |name| {
                try self.warn(place, "the indexes of table {s} were not all compared with its rows: SQLite stopped after {d} findings", .{ name, default_most });
                return .ok;
            }
            return try self.runUpTo(check, null, place, std.math.maxInt(c_int)) orelse .ok;
        };
        return found;
    }

    /// Null when SQLite may have stopped at its default number of findings.
    fn runUpTo(self: *Checker, comptime check: []const u8, table: ?[]const u8, place: Place, most: c_int) !?Outcome {
        var sql_buffer: [256]u8 = undefined;
        // `pragma_integrity_check` would take a number for a table's name.
        const sql = if (most == default_most)
            "select " ++ check ++ " from pragma_" ++ check ++ "(?1, ?2)"
        else
            try std.fmt.bufPrintSentinel(&sql_buffer, "pragma \"{s}\"." ++ check ++ "({d})", .{ place.schema, most }, 0);
        var stmt = self.db.prepare(sql) catch |err| return try self.stopped(place, err);
        defer stmt.deinit();
        if (most == default_most) {
            if (table) |name| try stmt.bindText(1, name);
            try stmt.bindText(2, place.schema);
        }
        var findings: usize = 0;
        while ((stmt.step() catch |err| return try self.stopped(place, err)) == .row) {
            const row = stmt.columnText(0);
            if (std.mem.eql(u8, row, "ok")) continue;
            findings += 1;
            const finding = try self.allocator.dupe(u8, firstFinding(row));
            defer self.allocator.free(finding);
            const unread = isReadError(finding);
            const doubt: Doubt = if (unread) .none else self.doubtOf(finding, place) catch |err| return .{ .failed = try self.errorFailure(place, err) };
            // `quick_check` leaves the order of a table to `integrity_check`,
            // which some tables refuse.
            if (doubt == .order or (comptime std.mem.eql(u8, check, "quick_check")) and doubt == .open and keyOrderTable(finding) != null) continue;
            return .{ .failed = .{
                .err = if (unread) error.SqliteError else error.CheckFailed,
                .damage = !unread,
                .message = try std.fmt.allocPrint(self.allocator, "in {s} ({s}): {s}{s}", .{ place.label, place.path, finding, if (doubt == .open) replaceable_note else "" }),
            } };
        }
        return if (most == default_most and findings >= default_most) null else .ok;
    }

    fn stopped(self: *Checker, place: Place, err: anyerror) !Outcome {
        const refused = c.sqlite3_errcode(self.db.handle) & 0xff == c.SQLITE_ERROR;
        const failure = try self.errorFailure(place, err);
        return if (refused) .{ .refused = failure } else .{ .failed = failure };
    }

    fn errorFailure(self: *Checker, place: Place, err: anyerror) !Failure {
        const code = c.sqlite3_errcode(self.db.handle) & 0xff;
        return .{
            .err = err,
            .damage = !saysNothingOfTheFile(code),
            .message = try std.fmt.allocPrint(self.allocator, "in {s} ({s}): {s}", .{ place.label, place.path, self.db.errorMessage() }),
        };
    }

    /// Whether a function or collation that the application replaced can
    /// explain a finding about an index.
    const Doubt = enum {
        /// No: the file is damaged.
        none,
        /// Perhaps, and nothing in the file can tell.
        open,
        /// The index has the table's values, so only its order is in doubt. A
        /// warning names it.
        order,
    };

    fn doubtOf(self: *Checker, finding: []const u8, place: Place) !Doubt {
        // The table itself is in this order: there is no second copy.
        if (keyOrderTable(finding)) |table| return if (try keyOrderReplaceable(self.db, place.schema, table)) .open else .none;

        const index_word = " index ";
        const at = std.mem.indexOf(u8, finding, index_word) orelse return .none;
        const index = finding[at + index_word.len ..];
        const key = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ place.schema, index });
        var keep = false;
        defer if (!keep) self.allocator.free(key);
        if (self.reordered.contains(key)) return .order;

        const uses = try self.replaceableIn(index, place.schema);
        if (uses == .nothing) return .none;
        switch (try self.compareIndex(index, place.schema)) {
            .different => return .none,
            .unknown => return .open,
            .equal => if (uses == .function) return .open,
        }
        try self.warn(place, "index {s} could not be verified without the application: it holds the values of its table, but SQLite says \"{s}\". A collation that the application replaces, such as NOCASE, explains that. If queries miss rows, run REINDEX in the application", .{ index, finding });
        try self.reordered.put(self.allocator, key, {});
        keep = true;
        return .order;
    }

    const Replaceable = enum { nothing, collation, function };

    /// What an application can replace of all that `index` depends on. An
    /// expression, a virtual column and a WHERE clause can use functions.
    fn replaceableIn(self: *Checker, index: []const u8, schema: []const u8) !Replaceable {
        var buffer: [1024]u8 = undefined;
        var stmt = try self.db.prepare(try std.fmt.bufPrintSentinel(&buffer,
            \\with owner(name) as (select tbl_name from "{s}".sqlite_schema where type = 'index' and name = ?1),
            \\  virtual(cid) as (select t.cid from owner, pragma_table_xinfo(owner.name, ?2) t where t.hidden = 2)
            \\select max(function) from (
            \\  select x.cid = -2 or x.cid in virtual as function from pragma_index_xinfo(?1, ?2) x
            \\  where x.key and (function or x.coll <> 'BINARY' collate nocase)
            \\  union all
            \\  select 1 from owner, pragma_index_list(owner.name, ?2) l where l.name = ?1 and l.partial)
        , .{schema}, 0));
        defer stmt.deinit();
        try stmt.bindText(1, index);
        try stmt.bindText(2, schema);
        if (try stmt.step() != .row or stmt.columnType(0) == .null) return .nothing;
        return if (stmt.columnInt64(0) != 0) .function else .collation;
    }

    pub const Comparison = enum { equal, different, unknown };

    /// Compare the column values and rowids that `index` holds with those of
    /// its table, byte for byte and with their types. Computed values are left
    /// out. `unknown` when SQLite cannot read them from the index alone, as
    /// with a partial index.
    pub fn compareIndex(self: *Checker, index: []const u8, schema: []const u8) !Comparison {
        var buffer: [2048]u8 = undefined;
        var texts = try self.db.prepare(try std.fmt.bufPrintSentinel(&buffer, compare_sql, .{schema}, 0));
        defer texts.deinit();
        try texts.bindText(1, index);
        try texts.bindText(2, schema);
        if (try texts.step() != .row or texts.columnType(0) == .null or texts.columnType(1) == .null) return .unknown;

        const explain = try std.mem.concatWithSentinel(self.allocator, u8, &.{ "explain query plan ", texts.columnText(0) }, 0);
        defer self.allocator.free(explain);
        {
            var plan = self.db.prepare(explain) catch |err| return self.unknownIfRefused(err);
            defer plan.deinit();
            if (try plan.step() != .row or std.mem.indexOf(u8, plan.columnText(3), " USING COVERING INDEX ") == null) return .unknown;
        }
        const sql = try self.allocator.dupeSentinel(u8, texts.columnText(1), 0);
        defer self.allocator.free(sql);
        var stmt = self.db.prepare(sql) catch |err| return self.unknownIfRefused(err);
        defer stmt.deinit();
        if (try stmt.step() != .row) return .unknown;
        return if (stmt.columnInt64(0) != 0) .different else .equal;
    }

    fn unknownIfRefused(self: *Checker, err: anyerror) !Comparison {
        return if (c.sqlite3_errcode(self.db.handle) & 0xff == c.SQLITE_ERROR) .unknown else err;
    }
};

/// Writes the read of an index and its comparison with the table. For a
/// WITHOUT ROWID table, `not indexed` can still use an index, so its primary
/// key is named. `count(*)` can use another index than the named one, `sum(1)`
/// does not.
const compare_sql =
    \\with owner(name) as (select tbl_name from "{s}".sqlite_schema where type = 'index' and name = ?1),
    \\  columns(name, hidden) as (select t.name, t.hidden from owner, pragma_table_xinfo(owner.name, ?2) t),
    \\  alias(name) as (select column1 from (values ('rowid'), ('_rowid_'), ('oid'))
    \\    where column1 not in (select lower(name) from columns) limit 1),
    \\  list(text) as (select group_concat(case x.cid when -1 then (select name from alias)
    \\      else format('"%w" collate binary, typeof("%w")', x.name, x.name) end, ', ')
    \\    from pragma_index_xinfo(?1, ?2) x
    \\    where x.cid >= -1 and not exists (select 1 from columns where columns.name = x.name and hidden = 2)),
    \\  source(ix, tab) as (select format('from "%w"."%w" indexed by "%w"', ?2, owner.name, ?1),
    \\    format('from "%w"."%w" ', ?2, owner.name) || case (select wr from pragma_table_list(owner.name) where schema = ?2)
    \\      when 0 then 'not indexed'
    \\      else (select format('indexed by "%w"', name) from pragma_index_list(owner.name, ?2) where origin = 'pk') end
    \\    from owner)
    \\select format('select %s %s', text, ix),
    \\  format('select exists (select %s %s except select %s %s) or exists (select %s %s except select %s %s)
    \\      or (select sum(1) %s) is not (select sum(1) %s)', text, ix, text, tab, text, tab, text, ix, ix, tab)
    \\from list, source where (select name from alias) is not null
;

/// The table that `finding` says is not in the order of its primary key.
pub fn keyOrderTable(finding: []const u8) ?[]const u8 {
    return std.mem.cutPrefix(u8, finding, "row not in PRIMARY KEY order for ");
}

/// Whether the primary key of a WITHOUT ROWID `table` uses a collation that
/// the application can replace, so that only the application knows its order.
pub fn keyOrderReplaceable(db: *zova.sqlite.Database, schema: []const u8, table: []const u8) !bool {
    var stmt = try db.prepare(
        \\select 1 from pragma_index_list(?1, ?2) l, pragma_index_xinfo(l.name, ?2) x
        \\where l.origin = 'pk' and x.key and x.coll <> 'BINARY' collate nocase
    );
    defer stmt.deinit();
    try stmt.bindText(1, table);
    try stmt.bindText(2, schema);
    return try stmt.step() == .row;
}

const replaceable_note = "; if the application replaces a function or collation that this index uses, such as lower() or NOCASE, the file can be healthy";

/// The first problem of a row, cut to a length that every report can hold. A
/// row of the page check starts with a line that names the schema, and holds
/// one problem on each line after it.
fn firstFinding(row: []const u8) []const u8 {
    var finding = row;
    if (std.mem.startsWith(u8, row, "*** in database ")) {
        const end = std.mem.indexOfScalar(u8, row, '\n') orelse row.len - 1;
        finding = row[end + 1 ..];
        finding = finding[0 .. std.mem.indexOfScalar(u8, finding, '\n') orelse finding.len];
    }
    return finding[0..@min(finding.len, 1024)];
}

/// Whether the page check could not read a page. SQLite reports that as a
/// row too, with the result code in its text.
pub fn isReadError(finding: []const u8) bool {
    if (std.mem.indexOf(u8, finding, "failed to get page ") != null) return true; // an overflow page
    const marker = "unable to get the page. error code=";
    const at = std.mem.indexOf(u8, finding, marker) orelse return false;
    const code = std.fmt.parseInt(c_int, finding[at + marker.len ..], 10) catch return false;
    return saysNothingOfTheFile(code & 0xff);
}

fn saysNothingOfTheFile(code: c_int) bool {
    return switch (code) {
        c.SQLITE_BUSY, c.SQLITE_LOCKED, c.SQLITE_NOMEM, c.SQLITE_INTERRUPT, c.SQLITE_IOERR, c.SQLITE_CANTOPEN, c.SQLITE_FULL, c.SQLITE_PROTOCOL => true,
        else => false,
    };
}
