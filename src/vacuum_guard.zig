//! Keeps `VACUUM` from giving the rows of a tracked table new row numbers
//! (#667).
//!
//! `VACUUM` numbers the rows of a table anew unless the table has a primary
//! key or an index (`xferOptimization` in SQLite). Change tracking logs such
//! a table's changes by row number, so a consumer would take a logged number
//! for another row. `VACUUM INTO` keeps the numbers.

const filesystem = @import("database/filesystem.zig");
const sqlite = @import("sqlite.zig");

/// Fail with `Misuse`, naming the table, while a tracked table of `main` has
/// neither a primary key nor an index.
pub fn check(db: *sqlite.Database) sqlite.Error!void {
    var stmt = try db.prepare(
        \\select t.tbl_name from main.sqlite_schema t
        \\where t.type = 'trigger' and t.name glob '_zova_ct_[0-9]*_i'
        \\  and not exists (select 1 from main.sqlite_schema i where i.type = 'index' and i.tbl_name = t.tbl_name collate nocase)
        \\  and not exists (select 1 from pragma_table_xinfo(t.tbl_name, 'main') where pk > 0)
        \\limit 1
    );
    defer stmt.deinit();
    if (try stmt.step() == .done) return;
    filesystem.setDetail(error.Misuse, "vacuum would renumber the rows of the tracked table \"{s}\", which has no primary key and no index; add one, untrack the table, or use a compact copy", .{stmt.columnText(0)});
    return error.Misuse;
}
