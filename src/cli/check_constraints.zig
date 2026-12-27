//! CHECK constraints of ordinary tables, verified on a read-only connection
//! (#526).
//!
//! SQLite drops a table's CHECK constraints when it loads the schema of a
//! read-only database (`sqlite3AddCheckConstraint`), so SQLite's own check in
//! `check --deep` and `doctor`, which open read-only, cannot report them.
//! This module reads each constraint back from the table's CREATE TABLE text
//! and evaluates it on the same connection. A row breaks a constraint when its
//! expression is false; NULL passes, as in SQLite, and `where not (expr)`
//! selects exactly those rows.
//!
//! A CHECK the tokenizer misses would read as a silent pass, so every bare
//! CHECK keyword is counted: a table whose keywords were not all extracted as
//! constraints, or whose text could not be read to the end, is not verified.

const std = @import("std");

pub const Check = struct {
    /// The CONSTRAINT name as written (quotes included), or null.
    name: ?[]const u8,
    /// Its position among the table's CHECK constraints, from 1.
    ordinal: usize,
    /// The text between the constraint's parentheses, untrimmed, so a
    /// trailing `--` comment keeps its newline. A slice of the SQL text.
    expr: []const u8,

    /// How SQLite names the constraint: its CONSTRAINT name, or its
    /// expression text.
    pub fn label(self: Check) []const u8 {
        return self.name orelse std.mem.trim(u8, self.expr, &std.ascii.whitespace);
    }
};

pub const Extraction = struct {
    checks: []Check,
    /// Every bare CHECK keyword token in the text.
    keywords: usize,
    /// False when the text could not be tokenized to its end, or a CHECK
    /// keyword had no balanced parenthesized expression after it.
    complete: bool,

    pub fn deinit(self: *Extraction, allocator: std.mem.Allocator) void {
        allocator.free(self.checks);
    }

    /// Whether every CHECK keyword of the text was extracted as a constraint.
    pub fn verifiable(self: Extraction) bool {
        return self.complete and self.checks.len == self.keywords;
    }

    /// How many constraints a table counts as not verified when it is not
    /// verifiable: one per CHECK keyword, and at least one.
    pub fn unverifiedCount(self: Extraction) usize {
        return @max(self.keywords, 1);
    }
};

const TokenKind = enum { word, quoted, string, open, close, other, end, unterminated };

const Token = struct {
    kind: TokenKind,
    start: usize,
    end: usize,

    fn text(self: Token, sql: []const u8) []const u8 {
        return sql[self.start..self.end];
    }

    fn isWord(self: Token, sql: []const u8, word: []const u8) bool {
        return self.kind == .word and std.ascii.eqlIgnoreCase(self.text(sql), word);
    }
};

fn isIdStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80;
}

fn isIdChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 0x80;
}

/// The next token after `pos.*`, skipping whitespace and comments, following
/// SQLite's tokenizer for the tokens that matter here: strings, quoted
/// identifiers, words and parentheses.
fn nextToken(sql: []const u8, pos: *usize) Token {
    var i = pos.*;
    while (i < sql.len) {
        if (std.ascii.isWhitespace(sql[i])) {
            i += 1;
        } else if (std.mem.startsWith(u8, sql[i..], "--")) {
            i = if (std.mem.indexOfScalarPos(u8, sql, i, '\n')) |newline| newline + 1 else sql.len;
        } else if (std.mem.startsWith(u8, sql[i..], "/*")) {
            // SQLite ends an unterminated block comment at the end of input.
            i = if (std.mem.indexOfPos(u8, sql, i + 2, "*/")) |close| close + 2 else sql.len;
        } else break;
    }
    if (i >= sql.len) {
        pos.* = sql.len;
        return .{ .kind = .end, .start = sql.len, .end = sql.len };
    }
    const start = i;
    const c = sql[i];
    const kind: TokenKind = switch (c) {
        '(' => blk: {
            i += 1;
            break :blk .open;
        },
        ')' => blk: {
            i += 1;
            break :blk .close;
        },
        '\'', '"', '`' => blk: {
            // A doubled quote stands for one quote character.
            i += 1;
            while (true) {
                const quote = std.mem.indexOfScalarPos(u8, sql, i, c) orelse break :blk .unterminated;
                i = quote + 1;
                if (i < sql.len and sql[i] == c) {
                    i += 1;
                    continue;
                }
                break :blk if (c == '\'') .string else .quoted;
            }
        },
        '[' => blk: {
            const close = std.mem.indexOfScalarPos(u8, sql, i + 1, ']') orelse break :blk .unterminated;
            i = close + 1;
            break :blk .quoted;
        },
        else => blk: {
            if (isIdStart(c)) {
                while (i < sql.len and isIdChar(sql[i])) i += 1;
                break :blk .word;
            }
            if (std.ascii.isDigit(c)) {
                // A number with its exponent, suffix or hex digits.
                while (i < sql.len and (isIdChar(sql[i]) or sql[i] == '.')) i += 1;
                break :blk .other;
            }
            i += 1;
            break :blk .other;
        },
    };
    if (kind == .unterminated) {
        pos.* = sql.len;
        return .{ .kind = .unterminated, .start = start, .end = sql.len };
    }
    pos.* = i;
    return .{ .kind = kind, .start = start, .end = i };
}

/// The CHECK constraints of a CREATE TABLE statement. Column and table
/// constraints are both `CHECK ( expr )`, optionally after `CONSTRAINT name`;
/// CHECK is a reserved word in SQLite, so a bare CHECK token is always one.
pub fn extract(allocator: std.mem.Allocator, sql: []const u8) !Extraction {
    var checks: std.ArrayList(Check) = .empty;
    errdefer checks.deinit(allocator);
    var keywords: usize = 0;
    var complete = true;
    var pos: usize = 0;
    // The two significant tokens before the current one.
    var prev: ?Token = null;
    var prev2: ?Token = null;
    scan: while (true) {
        const token = nextToken(sql, &pos);
        switch (token.kind) {
            .end => break,
            .unterminated => {
                complete = false;
                break;
            },
            else => {},
        }
        if (!token.isWord(sql, "check")) {
            prev2 = prev;
            prev = token;
            continue;
        }
        keywords += 1;
        const open = nextToken(sql, &pos);
        if (open.kind != .open) {
            complete = false;
            if (open.kind == .end or open.kind == .unterminated) break;
            prev2 = null;
            prev = open;
            continue;
        }
        var depth: usize = 1;
        const close = while (true) {
            const inner = nextToken(sql, &pos);
            switch (inner.kind) {
                .open => depth += 1,
                .close => {
                    depth -= 1;
                    if (depth == 0) break inner;
                },
                .end, .unterminated => {
                    complete = false;
                    break :scan;
                },
                else => {},
            }
            // Not valid inside an expression; counted so the table is not
            // verified rather than read past.
            if (inner.isWord(sql, "check")) keywords += 1;
        };
        const expr = sql[open.end..close.start];
        if (std.mem.trim(u8, expr, &std.ascii.whitespace).len == 0) {
            complete = false;
        } else {
            var name: ?[]const u8 = null;
            if (prev2) |constraint| {
                if (prev) |candidate| {
                    const is_name = candidate.kind == .word or candidate.kind == .quoted or candidate.kind == .string;
                    if (constraint.isWord(sql, "constraint") and is_name) name = candidate.text(sql);
                }
            }
            try checks.append(allocator, .{ .name = name, .ordinal = checks.items.len + 1, .expr = expr });
        }
        prev2 = null;
        prev = null;
    }
    return .{ .checks = try checks.toOwnedSlice(allocator), .keywords = keywords, .complete = complete };
}

/// `name` as a double-quoted SQL identifier.
pub fn writeQuotedIdentifier(writer: *std.Io.Writer, name: []const u8) !void {
    try writer.writeByte('"');
    for (name) |c| {
        if (c == '"') try writer.writeByte('"');
        try writer.writeByte(c);
    }
    try writer.writeByte('"');
}

/// `not ( expr )`, with the expression on its own lines so that a trailing
/// `--` comment in it cannot reach the closing parenthesis.
pub fn writeViolation(writer: *std.Io.Writer, check: Check) !void {
    try writer.writeAll("not (\n");
    try writer.writeAll(check.expr);
    try writer.writeAll("\n)");
}
