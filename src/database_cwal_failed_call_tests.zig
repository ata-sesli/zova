//! A Zova call that fails on a CWAL handle leaves the handle as it was: no
//! transaction is open that the caller would have to roll back (#738), and
//! what the call declared does not bind what comes after it (#739). Built
//! with CWAL's test hooks (build.zig: test-cwal-membership-2).

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const statements = @import("database_cwal_open_statement_tests.zig");
const membership = @import("database_cwal_membership_tests.zig");
const Pair = statements.Pair;
const Step = Pair.Step;
const ok = "ok";

const rows = "select group_concat(n || w, ' ') from (select n, w from r order by n, w)";

/// `a` has a query open that a transaction left behind, and `b` holds main
/// with a write. The query makes a call use a savepoint, which starts the
/// call's own transaction.
const beside_query = [_]Step{
    .{ 'a', "begin", "", ok },
    .{ 'a', "open", "select n from r", "row" },
    .{ 'a', "commit", "", ok },
    .{ 'b', "immediate", "", ok },
    .{ 'b', "exec", "insert into r values (9, 'b')", ok },
};

fn expectPlay(steps: []const Step, want: []const u8) !void {
    if (!try statements.play(true, steps, rows, want, false)) return error.TestUnexpectedResult;
}

test "#738: a call that fails with Conflict in its own transaction leaves the handle usable" {
    if (!cwal_set.available) return error.SkipZigTest;
    inline for (.{ "kv", "keys", "vector", "object", "trgm" }) |what| {
        errdefer std.debug.print("^ {s}\n", .{what});
        try expectPlay(&(beside_query ++ [_]Step{
            .{ 'a', what, "", "Conflict" },
            .{ 'a', "stuck", "", "no" },
            .{ 'b', "commit", "", ok },
            .{ 'a', "drop", "", ok },
            .{ 'a', "exec", "insert into r values (7, 'a')", ok },
            .{ 'a', "one", "select count(*) from r", "5" },
            .{ 'a', "savepoint", "", ok },
            .{ 'a', "release", "", ok },
            .{ 'a', "begin", "", ok },
            .{ 'a', "commit", "", ok },
            .{ 'a', what, "", ok },
        }), "1- 2- 3- 7a 9b");
        // The extension calls open a savepoint without a query too.
        try expectPlay(&(beside_query[3..5].* ++ [_]Step{
            .{ 'a', what, "", if (std.mem.eql(u8, what, "trgm")) "Conflict" else "Busy" },
            .{ 'a', "stuck", "", "no" },
            .{ 'b', "commit", "", ok },
            .{ 'a', what, "", ok },
        }), "1- 2- 3- 9b");
    }
}

test "#738: a call that fails with Conflict in the caller's transaction still blocks the handle until a rollback" {
    if (!cwal_set.available) return error.SkipZigTest;
    const holds = beside_query[3..5].*;
    inline for (.{ "kv", "keys", "vector", "object", "trgm" }) |what| {
        inline for (.{ "begin", "savepoint" }) |start| inline for (.{ false, true }) |query| {
            errdefer std.debug.print("^ {s} after {s}, query {}\n", .{ what, start, query });
            try expectPlay(&((if (query) beside_query[0..3].* else [_]Step{}) ++ [_]Step{
                .{ 'a', start, "", ok },
            } ++ holds ++ [_]Step{
                .{ 'a', what, "", "Conflict" },
                .{ 'a', "stuck", "", "yes" },
                .{ 'b', "commit", "", ok },
                .{ 'a', "exec", "insert into r values (7, 'a')", "Conflict" },
                .{ 'a', "commit", "", "Conflict" },
                .{ 'a', what, "", "Conflict" },
                .{ 'a', "rollback", "", ok },
            } ++ (if (query) [_]Step{.{ 'a', "drop", "", ok }} else [_]Step{}) ++ [_]Step{
                .{ 'a', "exec", "insert into r values (8, 'a')", ok },
            }), "1- 2- 3- 8a 9b");
        };
    }
}

test "#739: what a failed call declared does not bind the next statements" {
    if (!cwal_set.available) return error.SkipZigTest;
    const in_store = "insert into vector_store.v values (9)";
    try expectPlay(&.{
        .{ 'a', "delete", "", "ObjectNotFound" },
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", in_store, ok },
        .{ 'a', "drop", "", ok },
        .{ 'b', "one", "select count(*) from vector_store.v", "3" },
    }, "1- 2- 3-");
    // No transaction is open: this panicked in Debug.
    try expectPlay(&.{
        .{ 'a', "delete", "", "ObjectNotFound" },
        .{ 'a', "one", "select count(*) from vector_store.v", "2" },
        .{ 'a', "commit", "", "SqliteError" },
    }, "1- 2- 3-");
    // In SQL text, and for a transaction that the caller rolls back.
    try expectPlay(&.{
        .{ 'a', "immediate", "", ok },
        .{ 'a', "exec", "insert into r values (7, 'a'); rollback", ok },
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", in_store, ok },
        .{ 'a', "drop", "", ok },
    }, "1- 2- 3-");
}
