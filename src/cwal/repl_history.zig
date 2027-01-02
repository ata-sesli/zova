//! Cuts, envelopes and history segments (#360 part 2;
//! notes/replication-cuts-360.md, docs/replication-format.md).
//!
//! A cut copies every member's committed frames up to the member's header
//! at the cut (`takeCut(full)` under one unchanged seq), then writes
//! envelope k = durable_k + 1 into the history's current segment, makes it
//! durable, and only then stores `durable_k = k` (P-S1). A member's entry
//! is a delta when the previous envelope had the same incarnation in its
//! slot: the last archive record of every page copied after the previous
//! cut's cumulative count. Otherwise it is a bootstrap: every page at the
//! cut, read from the newest WAL frame at or before the cut's frame, or
//! else from the database file, both through SQLite's own file objects
//! while the cut's read transaction holds them.
//!
//! After `durable_k` is stored, every record of a member's archive is in a
//! durable envelope, so the archive is replaced by an empty one whose base
//! is the cut's cumulative count. Handles that cached the old archive's
//! descriptor drop it when they see `durable_k` change (`Source.lock`).
//!
//! Segments are `<main>-repl/segment-<first_k>`, 20 digits. Envelopes past
//! `durable_k` are a torn append: the next cut truncates them, and removes
//! a segment whose first envelope is past `durable_k`.
//!
//! Retention (#364, notes/replication-retention-364.md) removes whole
//! segments before `first_k`: the state that moves `first_k` (and marks the
//! standbys it expires) is stored before any segment is removed, and a
//! segment left before `first_k` by a crash is removed by the next
//! retention step or cache load.

const std = @import("std");
const format = @import("../replication_format.zig");
const repl_source = @import("repl_source.zig");
const repl_state = @import("repl_state.zig");
const cwal = @import("cwal.zig");
const max_path_bytes = @import("path_limit.zig").max_path_bytes;
const os = cwal.os;

const Source = repl_source.Source;
const Error = repl_source.Error;
const max_members = repl_source.max_members;
const crc32c = std.hash.crc.@"CRC-32/ISCSI";

/// A cut's records (#411), as the envelope format encodes them.
pub const Record = format.Record;
pub const Prepared = format.Prepared;
pub const PreparedMember = format.PreparedMember;
pub const Page = format.Page;
pub const RecordOutcome = format.Outcome;

pub const segment_prefix = "segment-";
pub const segment_digits = 20;
/// A segment takes no further envelope once it reaches this size.
pub const default_rotate_bytes: u64 = 64 << 20;

/// What a cut needs of one member, from the handle that took it.
pub const Member = struct {
    /// The member's wal-index header at the cut.
    live: repl_source.Live,
    /// The member's page count at the cut.
    db_pages: u32,
    wal: repl_source.WalReader,
    /// Reads the member's database file; a read past its end gives zeros.
    db: repl_source.WalReader,
};

/// A slot's entry in the last durable envelope.
const Prev = struct {
    incarnation: u64,
    cumulative: u64,
    db_pages: u32,
};

/// What a `Source` keeps of its history between cuts. Valid while
/// `k == durable_k` of the same history.
pub const Cache = struct {
    valid: bool = false,
    k: u64 = 0,
    history_id: [16]u8 = @splat(0),
    prev: [max_members]?Prev = @splat(null),
    /// The segment that holds envelope k; -1 when k is 0.
    fd: c_int = -1,
    first_k: u64 = 0,
    /// Where envelope k + 1 goes in it.
    end: u64 = 0,

    pub fn close(cache: *Cache) void {
        if (cache.fd >= 0) os.close(cache.fd);
        cache.* = .{};
    }
};

/// Where an envelope that a `Source` read lies (#948). The next read goes on
/// from it instead of walking the segment from its start. It stays right while
/// the history and the segment are the same: it is of an envelope up to
/// `durable_k`, and a torn append, its repair and the next cut change only
/// bytes after that one. Each use still checks the envelope's header in the
/// file, and takes its length from there. `k` 0: none.
pub const Place = struct {
    history_id: [16]u8 = @splat(0),
    first_k: u64 = 0,
    k: u64 = 0,
    off: u64 = 0,
    len: u64 = 0,

    /// Where to go on from for envelope `k` of segment `first_k`: this
    /// envelope or the one after it. Null if the place does not help.
    fn start(place: *const Place, src: *const Source, first_k: u64, k: u64) ?Start {
        if (place.k == 0 or place.k > k) return null;
        // Test mutations (#948): a place of another segment or history.
        if (place.first_k != first_k and !(cwal.hooks and cwal.fault.mutated("seek-place-other-segment"))) return null;
        if (!std.mem.eql(u8, &place.history_id, &src.state.history_id) and !(cwal.hooks and cwal.fault.mutated("seek-place-other-history"))) return null;
        if (place.k == k) return .{ .k = k, .off = place.off };
        // Test mutation: the place is not moved on.
        const kept = cwal.hooks and cwal.fault.mutated("seek-place-kept");
        return .{ .k = place.k + 1, .off = if (kept) place.off else place.off + place.len };
    }
};

/// Where a walk over envelope headers starts: envelope `k` at `off`.
const Start = struct { k: u64, off: u64 };

/// Test observation (#948): envelopes that reads on this thread walked past,
/// and reads done again from the segment's start.
pub threadlocal var test_seeks: struct { passed: u64 = 0, again: u64 = 0 } = .{};

/// Refuse to extend or read past an invalidated history.
fn refuseInvalidated(src: *const Source) Error!void {
    if (src.state.invalidation) |inval| {
        if (inval.reason == .discontinuity) return error.ReplicationHistoryDiscontinuity;
        return error.ReplicationHistoryInvalidated;
    }
}

/// Take cut k = durable_k + 1 of `members` (null: not a member of the set
/// at the cut) and make envelope k durable. The caller holds the state
/// lock and the cut's read transaction. Returns k.
///
/// `register`: a standby name to register at k in the same state store
/// (the bootstrap export, #364), a retention floor only.
///
/// `open`: the open set O_k, ascending; `records`: the changes against the
/// open set at `durable_k`, ascending by xid (#411). The state store that
/// makes envelope k count also stores O_k (decisions 7.5 point 3).
pub fn cut(src: *Source, members: *const [max_members]?Member, register: ?[]const u8, open: []const [16]u8, records: []const Record) Error!u64 {
    std.debug.assert(open.len <= repl_state.max_open and records.len <= format.max_records);
    std.debug.assert(src.depth > 0);
    try refuseInvalidated(src);
    if (register) |name| try checkRegistration(&src.state, name);
    if (members[0] == null) return error.ReplicationStateCorrupt;
    // Every member of the cut streams. A stream with no member is a store
    // unbound since the last cut (#594): this envelope omits its entry,
    // and the store that makes the envelope count ends the stream.
    var departed: u32 = 0;
    for (src.state.members, 0..) |st, s| {
        if (members[s] != null and st.status != .streaming) return error.ReplicationStateCorrupt;
        if (members[s] == null and st.status == .streaming) departed |= @as(u32, 1) << @intCast(s);
    }
    // The store that makes the envelope count also counts the copies
    // (#601). A cut that fails before it still counts them, so that the
    // WALs can restart: they are archived, and the next cut takes them.
    errdefer src.countAppended() catch {};
    for (members, 0..) |maybe, s| {
        const m = maybe orelse continue;
        try src.append(s, m.live, m.wal);
        try refuseInvalidated(src);
        const st = &src.state.members[s];
        if (!std.mem.eql(u8, &st.salts, &m.live.salts) or st.frame != m.live.mx) return error.Io;
    }
    try loadCache(src);
    const k = src.state.durable_k + 1;

    const a = std.heap.c_allocator;
    var plans: [max_members]?Plan = @splat(null);
    defer for (&plans) |*p| if (p.*) |*each| each.deinit(a);
    var len: u64 = format.envelope_header_len + format.crc_len;
    var entry_count: u32 = 0;
    for (members, 0..) |maybe, s| {
        const m = maybe orelse continue;
        plans[s] = try plan(src, s, m);
        const p = &plans[s].?;
        len += format.entry_header_len + @as(u64, p.page_count) * (4 + @as(u64, p.page_size));
        entry_count += 1;
    }
    const records_len = format.recordsLen(records);
    len += records_len;

    const cache = &src.history;
    errdefer cache.close();
    var fresh = false;
    if (cache.fd < 0 or cache.end >= src.rotate_bytes) {
        try openSegment(src, k);
        fresh = true;
    }
    var out: Out = try .init(cache.fd, cache.end);
    defer out.deinit();
    var head: [format.envelope_header_len]u8 = @splat(0);
    @memcpy(head[0..4], format.envelope_magic);
    put32(&head, 4, format.format_version);
    put64(&head, 8, len);
    @memcpy(head[16..32], &src.state.history_id);
    put64(&head, 32, k);
    put32(&head, 40, entry_count);
    put32(&head, 44, @intCast(records.len));
    try out.write(&head);
    for (members, 0..) |maybe, s| {
        if (maybe) |m| try writeEntry(src, &out, s, m, &plans[s].?);
    }
    if (records.len != 0) {
        const bytes = a.alloc(u8, records_len) catch return error.Io;
        defer a.free(bytes);
        _ = format.encodeRecords(records, bytes);
        try out.write(bytes);
    }
    var crc_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_bytes, out.crc.final(), .little);
    try out.writeRaw(&crc_bytes);
    try out.flush();
    repl_state.crashPoint("repl-cut-appended");
    std.debug.assert(out.off - cache.end == len);
    // Bytes of an earlier torn append past this envelope.
    try repl_source.cellTruncate("segment", cache.fd, out.off);
    // Test mutation: `durable_k` counts an unsynced envelope (#369 A2).
    if (!(cwal.hooks and cwal.fault.mutated("segment-unsynced-cut"))) {
        try repl_source.cellSync("segment", cache.fd);
        if (fresh) try repl_source.cellSyncDir("segment", src.dir);
    }
    repl_state.crashPoint("repl-cut-synced");

    // The envelope is durable: count it, with the retention it allows.
    const before = src.state;
    src.state.durable_k = k;
    if (!(cwal.hooks and cwal.fault.mutated("repl-no-open-set"))) {
        src.state.open_count = @intCast(open.len);
        src.state.open = @splat(@splat(0));
        @memcpy(src.state.open[0..open.len], open);
    }
    if (register) |name| registerStandby(&src.state, name, k);
    // Test mutation: the departed stream is not ended.
    const end = if (cwal.hooks and cwal.fault.mutated("cut-keeps-departed")) 0 else departed;
    for (0..max_members) |s| {
        if (end & (@as(u32, 1) << @intCast(s)) == 0) continue;
        if (cwal.hooks) src.ended[s] = src.state.members[s].incarnation;
        src.state.members[s] = .{};
    }
    planRetention(src) catch |err| {
        src.state = before;
        return err;
    };
    src.store(null) catch |err| {
        src.state = before;
        return err;
    };
    cache.k = k;
    src.last_place = .{ .history_id = src.state.history_id, .first_k = cache.first_k, .k = k, .off = cache.end, .len = len };
    cache.end += len;
    for (&cache.prev, members, &plans) |*prev, maybe, p| {
        prev.* = if (maybe != null) .{ .incarnation = p.?.incarnation, .cumulative = p.?.cumulative, .db_pages = p.?.db_pages } else null;
    }
    src.archives_k = k;
    repl_state.crashPoint("repl-cut-counted");
    removeReclaimed(src);
    // An ended stream's archive: every record of it is in a durable
    // envelope. One a crash leaves is removed at the next load.
    for (0..max_members) |s| {
        if (end & (@as(u32, 1) << @intCast(s)) != 0) src.endArchive(s);
    }

    // Every archive record is in a durable envelope now. Start an archive
    // again at the cut once it is large; the next cut reads past the
    // records of a smaller one (#601), and of one whose replacement fails.
    for (members, &plans, 0..) |maybe, p, s| {
        if (maybe == null) continue;
        const archived = p.?.cumulative - (src.archiveBase(s) catch continue);
        if (archived * (repl_source.record_header_len + @as(u64, p.?.page_size)) <= src.archive_bytes) continue;
        _ = src.createArchive(s, p.?.incarnation, p.?.page_size, p.?.cumulative) catch {};
    }
    return k;
}

/// One member's entry: header fields and where each page comes from.
const Plan = struct {
    kind: format.EntryKind,
    page_size: u32,
    db_pages: u32,
    incarnation: u64,
    generation: u64,
    frame: u32,
    cumulative: u64,
    page_count: u32,
    /// Delta: ascending pages, each an archive record index or `zero`.
    /// Bootstrap: indexed by pgno - 1, a WAL frame or `zero` (the
    /// database file).
    sources: []u64,

    const zero = std.math.maxInt(u64);

    fn deinit(p: *Plan, a: std.mem.Allocator) void {
        a.free(p.sources);
    }
};

const DeltaPage = struct { pgno: u32, source: u64 };

fn plan(src: *Source, s: usize, m: Member) Error!Plan {
    const st = &src.state.members[s];
    const page_size = try src.archivePageSize(s);
    var p: Plan = .{
        .kind = .delta,
        .page_size = page_size,
        .db_pages = m.db_pages,
        .incarnation = st.incarnation,
        .generation = st.generation,
        .frame = st.frame,
        .cumulative = st.cumulative,
        .page_count = 0,
        .sources = &.{},
    };
    const prev = src.history.prev[s];
    if (prev == null or prev.?.incarnation != st.incarnation) {
        p.kind = .bootstrap;
        p.sources = try bootstrapSources(m, page_size);
        p.page_count = m.db_pages;
    } else {
        p.sources = try deltaSources(src, s, prev.?, st.cumulative, m.db_pages, page_size);
        p.page_count = @intCast(p.sources.len / 2);
    }
    return p;
}

/// The pages a delta carries, as (pgno, source) pairs flattened into one
/// slice: the last archive record of each page among the records after
/// `prev`'s cumulative count, without the pages a later commit cut off;
/// a page past the smallest size since `prev` that no later record wrote
/// is zero.
fn deltaSources(src: *Source, s: usize, prev: Prev, c: u64, db_pages: u32, page_size: u32) Error![]u64 {
    const a = std.heap.c_allocator;
    const base = try src.archiveBase(s);
    if (prev.cumulative < base or prev.cumulative > c) return error.ReplicationStateCorrupt;
    var latest: std.AutoHashMapUnmanaged(u32, u64) = .empty;
    defer latest.deinit(a);
    var min_size = prev.db_pages;
    var hi: u32 = 0;
    const fd = try src.archiveFd(s);
    const rec_len = repl_source.record_header_len + @as(u64, page_size);
    const batch: u64 = @max(1, (1 << 20) / rec_len);
    const buf = a.alloc(u8, @intCast(batch * rec_len)) catch return error.Io;
    defer a.free(buf);
    var j = prev.cumulative - base;
    const stop = c - base;
    while (j < stop) {
        const n = @min(batch, stop - j);
        try repl_source.readArchive(fd, buf[0..@intCast(n * rec_len)], repl_source.archive_header_len + j * rec_len);
        for (0..@intCast(n)) |i| {
            const rec = buf[@intCast(i * rec_len)..][0..repl_source.record_header_len];
            const pgno = std.mem.readInt(u32, rec[12..16], .little);
            const size = std.mem.readInt(u32, rec[16..20], .little);
            if (pgno == 0) return error.ReplicationStateCorrupt;
            latest.put(a, pgno, j + i) catch return error.Io;
            hi = @max(hi, pgno);
            if (size != 0) {
                min_size = @min(min_size, size);
                if (size < hi) {
                    try dropAbove(&latest, size);
                    hi = size;
                }
            }
        }
        j += n;
    }
    var pages: std.ArrayList(DeltaPage) = .empty;
    defer pages.deinit(a);
    var it = latest.iterator();
    while (it.next()) |e| {
        if (e.key_ptr.* <= db_pages) pages.append(a, .{ .pgno = e.key_ptr.*, .source = e.value_ptr.* }) catch return error.Io;
    }
    var pgno = min_size + 1;
    while (pgno <= db_pages) : (pgno += 1) {
        if (!latest.contains(pgno)) pages.append(a, .{ .pgno = pgno, .source = Plan.zero }) catch return error.Io;
    }
    std.mem.sort(DeltaPage, pages.items, {}, struct {
        fn less(_: void, x: DeltaPage, y: DeltaPage) bool {
            return x.pgno < y.pgno;
        }
    }.less);
    const out = a.alloc(u64, pages.items.len * 2) catch return error.Io;
    for (pages.items, 0..) |pg, i| {
        out[2 * i] = pg.pgno;
        out[2 * i + 1] = pg.source;
    }
    return out;
}

fn dropAbove(map: *std.AutoHashMapUnmanaged(u32, u64), size: u32) Error!void {
    const a = std.heap.c_allocator;
    var victims: std.ArrayList(u32) = .empty;
    defer victims.deinit(a);
    var it = map.keyIterator();
    while (it.next()) |key| {
        if (key.* > size) victims.append(a, key.*) catch return error.Io;
    }
    for (victims.items) |key| _ = map.remove(key);
}

/// Where each page 1..db_pages at the cut comes from: the newest WAL frame
/// at or before the cut's frame that wrote it (and that no later commit
/// cut off), else the database file, else (past the smallest size a commit
/// set) zero.
fn bootstrapSources(m: Member, page_size: u32) Error![]u64 {
    const a = std.heap.c_allocator;
    const out = a.alloc(u64, m.db_pages) catch return error.Io;
    errdefer a.free(out);
    // `zero` stands for the database file here; `zero - 1` for a zero page.
    @memset(out, Plan.zero);
    // The smallest size a commit set, and the highest page written since
    // the last commit that cut pages off.
    var min_size: u32 = std.math.maxInt(u32);
    var hi: u32 = 0;
    var h: [24]u8 = undefined;
    var f: u32 = 1;
    while (f <= m.live.mx) : (f += 1) {
        if (!m.wal.read(m.wal.ctx, &h, repl_source.frameOffset(f, page_size))) return error.Io;
        if (!std.mem.eql(u8, h[8..16], &m.live.salts)) return error.Io;
        const pgno = std.mem.readInt(u32, h[0..4], .big);
        const size = std.mem.readInt(u32, h[4..8], .big);
        if (pgno == 0) return error.Io;
        if (pgno <= m.db_pages) out[pgno - 1] = f;
        hi = @max(hi, pgno);
        if (size == 0) continue;
        // Pages past `size` are cut off: the file's (below the smallest
        // size) and the frames' (below `hi`).
        const top = if (size < min_size) m.db_pages else @min(hi, m.db_pages);
        min_size = @min(min_size, size);
        if (size < top) @memset(out[size..top], zero_page);
        hi = @min(hi, size);
    }
    return out;
}

const zero_page = Plan.zero - 1;

fn writeEntry(src: *Source, out: *Out, s: usize, m: Member, p: *const Plan) Error!void {
    var h: [format.entry_header_len]u8 = @splat(0);
    put32(&h, 0, @intCast(s));
    put32(&h, 4, @backingInt(p.kind));
    put32(&h, 8, p.page_size);
    put32(&h, 12, p.db_pages);
    put64(&h, 16, p.incarnation);
    put64(&h, 24, p.generation);
    put32(&h, 32, p.frame);
    put64(&h, 40, p.cumulative);
    put32(&h, 48, p.page_count);
    try out.write(&h);
    const a = std.heap.c_allocator;
    const rec_len = repl_source.record_header_len + @as(usize, p.page_size);
    const buf = a.alloc(u8, rec_len) catch return error.Io;
    defer a.free(buf);
    const image = buf[repl_source.record_header_len..];
    var pgno_bytes: [4]u8 = undefined;
    switch (p.kind) {
        .delta => {
            const fd = if (p.page_count != 0) try src.archiveFd(s) else -1;
            var i: usize = 0;
            while (i < p.sources.len) : (i += 2) {
                const pgno: u32 = @intCast(p.sources[i]);
                const source = p.sources[i + 1];
                if (source == Plan.zero) {
                    @memset(image, 0);
                } else {
                    try repl_source.readArchive(fd, buf, repl_source.archive_header_len + source * rec_len);
                    var crc = crc32c.init();
                    crc.update(buf[0..20]);
                    crc.update(image);
                    if (crc.final() != std.mem.readInt(u32, buf[20..24], .little) or
                        std.mem.readInt(u32, buf[12..16], .little) != pgno) return error.ReplicationStateCorrupt;
                }
                std.mem.writeInt(u32, &pgno_bytes, pgno, .little);
                try out.write(&pgno_bytes);
                try out.write(image);
            }
        },
        .bootstrap => {
            for (p.sources, 1..) |source, pgno| {
                if (source == zero_page) {
                    @memset(image, 0);
                } else if (source == Plan.zero) {
                    if (!m.db.read(m.db.ctx, image, (pgno - 1) * @as(u64, p.page_size))) return error.Io;
                } else {
                    if (!m.wal.read(m.wal.ctx, image, repl_source.frameOffset(@intCast(source), p.page_size) + 24)) return error.Io;
                }
                std.mem.writeInt(u32, &pgno_bytes, @intCast(pgno), .little);
                try out.write(&pgno_bytes);
                try out.write(image);
            }
        },
    }
}

/// Buffered writes at increasing offsets, with the envelope's running CRC.
const Out = struct {
    fd: c_int,
    off: u64,
    buf: []u8,
    len: usize = 0,
    crc: crc32c = crc32c.init(),

    fn init(fd: c_int, off: u64) Error!Out {
        const buf = std.heap.c_allocator.alloc(u8, 1 << 20) catch return error.Io;
        return .{ .fd = fd, .off = off, .buf = buf };
    }

    fn deinit(o: *Out) void {
        std.heap.c_allocator.free(o.buf);
    }

    fn write(o: *Out, bytes: []const u8) Error!void {
        o.crc.update(bytes);
        try o.writeRaw(bytes);
    }

    fn writeRaw(o: *Out, bytes: []const u8) Error!void {
        var rest = bytes;
        while (rest.len != 0) {
            if (o.len == o.buf.len) try o.flush();
            const n = @min(rest.len, o.buf.len - o.len);
            @memcpy(o.buf[o.len..][0..n], rest[0..n]);
            o.len += n;
            rest = rest[n..];
        }
    }

    fn flush(o: *Out) Error!void {
        try repl_source.cellWrite("segment", o.fd, o.buf[0..o.len], o.off);
        o.off += o.len;
        o.len = 0;
    }
};

// ---------------------------------------------------------------------
// Segments
// ---------------------------------------------------------------------

fn segmentPath(src: *const Source, first_k: u64, buf: []u8) Error![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/" ++ segment_prefix ++ "{d:0>20}", .{ src.dir, first_k }, 0) catch error.Io;
}

/// The first k of every segment file, ascending.
fn listSegments(src: *const Source, a: std.mem.Allocator) Error![]u64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    var private: os.PathBuf = undefined;
    var dir = std.Io.Dir.cwd().openDir(io, std.mem.span(cwal.private_files.at(src.dir, &private) catch return error.Io), .{ .iterate = true }) catch return error.Io;
    defer dir.close(io);
    var list: std.ArrayList(u64) = .empty;
    errdefer list.deinit(a);
    var iterator = dir.iterate();
    while (iterator.next(io) catch return error.Io) |entry| {
        const name = entry.name;
        if (name.len != segment_prefix.len + segment_digits or !std.mem.startsWith(u8, name, segment_prefix)) continue;
        const first_k = std.fmt.parseInt(u64, name[segment_prefix.len..], 10) catch continue;
        if (first_k == 0) return error.ReplicationStateCorrupt;
        list.append(a, first_k) catch return error.Io;
    }
    std.mem.sort(u64, list.items, {}, std.sort.asc(u64));
    return list.toOwnedSlice(a) catch error.Io;
}

/// Check segment `fd`'s header: a source segment of this history starting
/// at `first_k`.
fn checkHeader(src: *const Source, fd: c_int, first_k: u64) Error!void {
    var h: [format.segment_header_len]u8 = undefined;
    try repl_source.readAll(fd, &h, 0);
    const header = format.SegmentHeader.decode(&h) catch |err| switch (err) {
        error.UnsupportedZovaVersion => return error.UnsupportedZovaVersion,
        error.ReplicationFormatCorrupt => return error.ReplicationStateCorrupt,
    };
    if (header.role != .source or header.first_k != first_k or !std.mem.eql(u8, &header.history_id, &src.state.history_id)) return error.ReplicationStateCorrupt;
}

/// Envelope `k` in segment `fd` that starts at `first_k`, walking the
/// envelope headers from `from`. The envelope ends inside the file: nothing
/// has checked a header's length before this (#951).
fn seek(src: *const Source, fd: c_int, first_k: u64, from: Start, k: u64) Error!Place {
    const size: u64 = @intCast(os.fileSize(fd) orelse return error.Io);
    var off = from.off;
    var at = from.k;
    while (true) : (at += 1) {
        var h: [format.envelope_header_len]u8 = undefined;
        try repl_source.readAll(fd, &h, off);
        if (!std.mem.eql(u8, h[0..4], format.envelope_magic)) return error.ReplicationStateCorrupt;
        if (get32(&h, 4) != format.format_version) return error.UnsupportedZovaVersion;
        const len = get64(&h, 8);
        // Test mutation (#948): another envelope's header is taken.
        const other = cwal.hooks and cwal.fault.mutated("seek-place-unchecked");
        if (len < format.min_envelope_len or (get64(&h, 32) != at and !other) or !std.mem.eql(u8, h[16..32], &src.state.history_id)) return error.ReplicationStateCorrupt;
        if (len > size -| off) return error.ReplicationStateCorrupt;
        if (at == k) return .{ .history_id = src.state.history_id, .first_k = first_k, .k = k, .off = off, .len = len };
        if (cwal.hooks) test_seeks.passed += 1;
        off += len;
    }
}

/// Bring `src.history` to `durable_k`: find the segment that holds it,
/// read its last envelope's entries, cut a torn tail, and remove
/// segments that start past it.
fn loadCache(src: *Source) Error!void {
    const cache = &src.history;
    if (cache.valid and cache.k == src.state.durable_k and std.mem.eql(u8, &cache.history_id, &src.state.history_id)) return;
    cache.close();
    const a = std.heap.c_allocator;
    const k = src.state.durable_k;
    const firsts = try listSegments(src, a);
    defer a.free(firsts);
    var removed = false;
    var holder: ?u64 = null;
    for (firsts) |first_k| {
        // Past `durable_k`: a torn append. Before `first_k`: reclaimed by
        // retention, which a crash kept from removing it.
        if (first_k > k or first_k < src.state.first_k) {
            var buf: [max_path_bytes]u8 = undefined;
            const path = try segmentPath(src, first_k, &buf);
            if (!repl_source.cellUnlink("segment", path)) return error.Io;
            removed = true;
        } else holder = first_k;
    }
    if (removed) try repl_source.cellSyncDir("segment", src.dir);
    var next: Cache = .{ .valid = true, .k = k, .history_id = src.state.history_id };
    if (k != 0) {
        const first_k = holder orelse return error.ReplicationStateCorrupt;
        var buf: [max_path_bytes]u8 = undefined;
        const path = try segmentPath(src, first_k, &buf);
        // badbox-ignore zig/unopened-as-invalid: #948 keeps the error of a listed segment that does not open
        const fd = os.open(path, .{ .access = .read_write }) catch return error.ReplicationStateCorrupt;
        errdefer os.close(fd);
        const last = try readEntries(src, fd, first_k, k, &next.prev, .cut);
        next.fd = fd;
        next.first_k = first_k;
        next.end = last.off + last.len;
        // A torn append after envelope k.
        try repl_source.cellTruncate("segment", fd, next.end);
    }
    cache.* = next;
}

/// Read envelope `k`'s entry headers from segment `fd` that starts at
/// `first_k` into `prev`; returns where the envelope is. `use` `.cut`: the
/// caller cuts the file at the envelope's end and makes the next envelope
/// from its entries, so the whole envelope is checked.
fn readEntries(src: *Source, fd: c_int, first_k: u64, k: u64, prev: *[max_members]?Prev, use: enum { read, cut }) Error!Place {
    try checkHeader(src, fd, first_k);
    const found = goOn: {
        const from = src.last_place.start(src, first_k, k) orelse break :goOn null;
        if (entriesFrom(src, fd, first_k, from, k, prev)) |place| {
            // Test mutation (#948): the file is cut at a place not checked.
            const unchecked = cwal.hooks and cwal.fault.mutated("seek-cut-unchecked");
            if (use == .read or unchecked or envelopeAt(fd, &place)) break :goOn place;
        } else |_| {}
        if (cwal.hooks) test_seeks.again += 1;
        break :goOn null;
    };
    src.last_place = found orelse place: {
        const place = try entriesFrom(src, fd, first_k, .{ .k = first_k, .off = format.segment_header_len }, k, prev);
        // The next envelope is made from these entries: a damaged one would
        // leave out pages that the standby then never gets (#963).
        if (use == .cut and !envelopeAt(fd, &place)) return error.ReplicationStateCorrupt;
        break :place place;
    };
    return src.last_place;
}

/// Whether the whole envelope `place.k` lies at `place`.
fn envelopeAt(fd: c_int, place: *const Place) bool {
    var crc = crc32c.init();
    var buf: [64 * 1024]u8 = undefined;
    const end = place.off + place.len - format.crc_len;
    var off = place.off;
    while (off < end) {
        const part = buf[0..@intCast(@min(buf.len, end - off))];
        repl_source.readAll(fd, part, off) catch return false;
        if (off == place.off and get64(part, 32) != place.k) return false;
        crc.update(part);
        off += part.len;
    }
    repl_source.readAll(fd, buf[0..format.crc_len], end) catch return false;
    return get32(&buf, 0) == crc.final();
}

/// Find envelope `k` from `from` and read its entry headers.
fn entriesFrom(src: *const Source, fd: c_int, first_k: u64, from: Start, k: u64, prev: *[max_members]?Prev) Error!Place {
    prev.* = @splat(null);
    const last = try seek(src, fd, first_k, from, k);
    var h: [format.envelope_header_len]u8 = undefined;
    try repl_source.readAll(fd, &h, last.off);
    var off = last.off + format.envelope_header_len;
    // The entries end before the CRC; their sizes are not checked yet either.
    const body_end = last.off + last.len - format.crc_len;
    for (0..get32(&h, 40)) |_| {
        var e: [format.entry_header_len]u8 = undefined;
        if (body_end - off < format.entry_header_len) return error.ReplicationStateCorrupt;
        try repl_source.readAll(fd, &e, off);
        const slot = get32(&e, 0);
        if (slot >= max_members) return error.ReplicationStateCorrupt;
        const page_size = get32(&e, 8);
        prev[slot] = .{ .incarnation = get64(&e, 16), .cumulative = get64(&e, 40), .db_pages = get32(&e, 12) };
        off += format.entry_header_len;
        const page_len = 4 + @as(u64, page_size);
        if (get32(&e, 48) > (body_end - off) / page_len) return error.ReplicationStateCorrupt;
        off += get32(&e, 48) * page_len;
    }
    // Prepared-transaction records (#411) follow the entries; without
    // records the entries end at the CRC.
    const end = off + format.crc_len;
    const has_records = get32(&h, 44) != 0;
    if (if (has_records) end >= last.off + last.len else end != last.off + last.len) return error.ReplicationStateCorrupt;
    return last;
}

/// Every slot's entry in envelope `durable_k`, read without writing: the
/// cache's when it holds `durable_k`, else from the segment, read-only
/// (what a torn tail after it holds does not matter). The state lock is
/// held.
fn lastCut(src: *Source, prev: *[max_members]?Prev) Error!void {
    const cache = &src.history;
    const k = src.state.durable_k;
    prev.* = @splat(null);
    if (cache.valid and cache.k == k and std.mem.eql(u8, &cache.history_id, &src.state.history_id)) {
        prev.* = cache.prev;
        return;
    }
    if (k == 0) return;
    const a = std.heap.c_allocator;
    const firsts = try listSegments(src, a);
    defer a.free(firsts);
    var holder: ?u64 = null;
    for (firsts) |first_k| {
        if (first_k <= k) holder = first_k;
    }
    const first_k = holder orelse return error.ReplicationStateCorrupt;
    var buf: [max_path_bytes]u8 = undefined;
    const path = try segmentPath(src, first_k, &buf);
    // badbox-ignore zig/unopened-as-invalid: #948 keeps the error of a listed segment that does not open
    const fd = os.open(path, .{}) catch return error.ReplicationStateCorrupt;
    defer os.close(fd);
    _ = try readEntries(src, fd, first_k, k, prev, .read);
}

/// Start segment `first_k` for envelope `first_k`. Made durable with the
/// envelope (`cut`).
fn openSegment(src: *Source, first_k: u64) Error!void {
    const cache = &src.history;
    var buf: [max_path_bytes]u8 = undefined;
    const path = try segmentPath(src, first_k, &buf);
    const fd = try repl_source.cellCreate("segment", path);
    errdefer os.close(fd);
    var h: [format.segment_header_len]u8 = undefined;
    (format.SegmentHeader{ .role = .source, .history_id = src.state.history_id, .first_k = first_k }).encode(&h);
    try repl_source.cellWrite("segment", fd, &h, 0);
    if (cache.fd >= 0) os.close(cache.fd);
    cache.fd = fd;
    cache.first_k = first_k;
    cache.end = format.segment_header_len;
}

// ---------------------------------------------------------------------
// Retention (#364)
// ---------------------------------------------------------------------

/// Refuse a registration of `name`: its length, or a new name when every
/// record is taken.
fn checkRegistration(state: *repl_state.State, name: []const u8) Error!void {
    if (name.len == 0 or name.len > repl_state.max_standby_name) return error.InvalidArgument;
    if (state.findStandby(name) != null) return;
    for (state.standbys) |sb| if (!sb.used()) return;
    return error.InvalidArgument;
}

/// Register `name` at `k` (checked by `checkRegistration`): a retention
/// floor, not an acknowledgement. A registered name starts again: no
/// acknowledgement, no expiry.
fn registerStandby(state: *repl_state.State, name: []const u8, k: u64) void {
    const sb = state.findStandby(name) orelse for (&state.standbys) |*free| {
        if (!free.used()) break free;
    } else unreachable;
    sb.* = .{ .name_len = @intCast(name.len), .registered_k = k, .time = os.unixSeconds() };
    @memcpy(sb.name[0..name.len], name);
}

/// The retention limit in force; 0: none.
fn retentionLimit(state: *const repl_state.State) u64 {
    return state.retention_limit_bytes;
}

/// Apply the retention rules to `src.state`, which the caller stores next
/// (locked). The history keeps every envelope after the lowest floor of
/// its unexpired standbys, or with none, from the segment that holds
/// `durable_k`; whole segments only, and never the one that holds
/// `durable_k`. Over the retention limit with older segments still needed:
/// `invalidate` reclaims the oldest until under the limit (or only the
/// last remains) and expires the standbys that needed them; `retain` keeps
/// them; `backpressure` sets `retention_full`. Sets `first_k`,
/// `history_bytes` and `retention_full`. Nothing changes on an
/// invalidated history or before the first cut.
fn planRetention(src: *Source) Error!void {
    const state = &src.state;
    if (state.invalidation != null or state.durable_k == 0) return;
    const a = std.heap.c_allocator;
    const all = try listSegments(src, a);
    defer a.free(all);
    var firsts: std.ArrayList(u64) = .empty;
    defer firsts.deinit(a);
    var sizes: std.ArrayList(u64) = .empty;
    defer sizes.deinit(a);
    for (all) |first_k| {
        if (first_k < state.first_k or first_k > state.durable_k) continue;
        var buf: [max_path_bytes]u8 = undefined;
        const path = try segmentPath(src, first_k, &buf);
        const fd = os.open(path, .{}) catch return error.Io;
        defer os.close(fd);
        const end = os.fileSize(fd) orelse return error.Io;
        firsts.append(a, first_k) catch return error.Io;
        sizes.append(a, @intCast(end)) catch return error.Io;
    }
    const n = firsts.items.len;
    if (n == 0 or firsts.items[0] != state.first_k) return error.ReplicationStateCorrupt;
    const last = n - 1;

    var floor = state.durable_k;
    for (state.standbys) |sb| {
        if (sb.used() and sb.expired_k == 0) floor = @min(floor, sb.floor());
    }
    // Segment i holds envelopes firsts[i] through firsts[i + 1] - 1.
    var start: usize = 0;
    while (start < last and firsts.items[start + 1] - 1 <= floor) start += 1;
    var total: u64 = 0;
    for (sizes.items[start..]) |bytes| total += bytes;

    var full = false;
    const limit = retentionLimit(state);
    if (limit != 0 and total > limit and start < last) switch (state.policy) {
        .invalidate => while (total > limit and start < last) {
            total -= sizes.items[start];
            start += 1;
        },
        .retain => {},
        .backpressure => full = true,
    };
    const first_k = firsts.items[start];
    for (&state.standbys) |*sb| {
        if (sb.used() and sb.expired_k == 0 and sb.floor() + 1 < first_k) sb.expired_k = first_k;
    }
    state.first_k = first_k;
    state.history_bytes = total;
    state.retention_full = full;
}

/// Remove the segment files before the stored `first_k`. Best effort: a
/// segment left behind is removed by the next retention step or cache
/// load, and nothing reads before `first_k`.
fn removeReclaimed(src: *Source) void {
    const a = std.heap.c_allocator;
    const firsts = listSegments(src, a) catch return;
    defer a.free(firsts);
    var removed = false;
    for (firsts) |first_k| {
        if (first_k >= src.state.first_k) break;
        var buf: [max_path_bytes]u8 = undefined;
        const path = segmentPath(src, first_k, &buf) catch return;
        if (!repl_source.cellUnlink("segment", path)) break;
        removed = true;
        repl_state.crashPoint("repl-retain-unlinked");
    }
    if (removed) repl_source.cellSyncDir("segment", src.dir) catch {};
}

/// Plan retention on the loaded state, store it if anything changed since
/// `before`, then remove what it reclaims. Locked.
fn storeRetention(src: *Source, before: *const repl_state.State) Error!void {
    planRetention(src) catch |err| {
        src.state = before.*;
        return err;
    };
    if (std.meta.eql(src.state, before.*)) return;
    // Test mutation: the store counts as durable without its sync, and
    // the reclaimed segments go anyway.
    if (cwal.hooks and cwal.fault.mutated("retain-unsynced-store")) src.file.unsynced_once = true;
    src.store(null) catch |err| {
        src.state = before.*;
        return err;
    };
    repl_state.crashPoint("repl-retain-stored");
    removeReclaimed(src);
}

/// Record standby `name`'s positions (`Database.acknowledge`, #364): it
/// received every envelope through `received.k` and applied every one
/// through `applied.k`. Acknowledgements only advance: a lower value than
/// the recorded one is kept as recorded. A name the history does not hold
/// is registered by its first acknowledgement, unless the history no
/// longer holds the envelope after `received.k`. Then the retention
/// step runs. Errors: another history (`ReplicationHistoryMismatch`); the
/// history's stable error once it is invalidated;
/// `ReplicationHistoryUnavailable` for an expired standby or one the
/// history no longer reaches; `InvalidArgument` for positions past the
/// last cut, `applied.k > received.k`, a name of 0 or more than 64 bytes,
/// or a new name when 32 are registered.
pub fn acknowledge(src: *Source, name: []const u8, received: Position, applied: Position) Error!void {
    _ = try src.lock(true);
    defer src.unlock();
    if (!std.mem.eql(u8, &received.history_id, &src.state.history_id) or !std.mem.eql(u8, &applied.history_id, &src.state.history_id)) return error.ReplicationHistoryMismatch;
    try refuseInvalidated(src);
    if (applied.k > received.k or received.k > src.state.durable_k) return error.InvalidArgument;
    try checkRegistration(&src.state, name);
    const before = src.state;
    const now = os.unixSeconds();
    if (src.state.findStandby(name)) |sb| {
        if (sb.expired_k != 0) return error.ReplicationHistoryUnavailable;
        sb.received_k = @max(sb.received_k, received.k);
        sb.applied_k = @max(sb.applied_k, applied.k);
        sb.time = now;
    } else {
        if (received.k + 1 < src.state.first_k) return error.ReplicationHistoryUnavailable;
        registerStandby(&src.state, name, 0);
        const sb = src.state.findStandby(name).?;
        sb.received_k = received.k;
        sb.applied_k = applied.k;
    }
    try storeRetention(src, &before);
}

/// Stop retaining history for standby `name` (`Database.forgetStandby`,
/// #364), then run the retention step. An unknown name changes nothing.
pub fn forgetStandby(src: *Source, name: []const u8) Error!void {
    _ = try src.lock(true);
    defer src.unlock();
    const before = src.state;
    if (src.state.findStandby(name)) |sb| sb.* = .{};
    try storeRetention(src, &before);
}

/// The retention step after an option change (`Source.setOptions`).
/// Locked; `before` is the state before the change.
pub fn retainAfterOptions(src: *Source, before: *const repl_state.State) Error!void {
    try storeRetention(src, before);
}

// ---------------------------------------------------------------------
// Reads
// ---------------------------------------------------------------------

/// Envelope `k` of history `history_id`, in `allocator`'s memory. Takes
/// the state lock. Reading in order walks past no envelope (#948).
pub fn readEnvelope(src: *Source, allocator: std.mem.Allocator, history_id: [16]u8, k: u64) Error![]u8 {
    _ = try src.lock(true);
    defer src.unlock();
    if (!std.mem.eql(u8, &history_id, &src.state.history_id)) return error.ReplicationHistoryMismatch;
    if (k > src.state.durable_k) {
        try refuseInvalidated(src);
        return error.ReplicationEnvelopeNotReady;
    }
    if (k < src.state.first_k) return error.ReplicationHistoryUnavailable;
    const a = std.heap.c_allocator;
    const firsts = try listSegments(src, a);
    defer a.free(firsts);
    var holder: ?u64 = null;
    for (firsts) |first_k| {
        if (first_k <= k) holder = first_k;
    }
    const first_k = holder orelse return error.ReplicationStateCorrupt;
    var buf: [max_path_bytes]u8 = undefined;
    const path = try segmentPath(src, first_k, &buf);
    // badbox-ignore zig/unopened-as-invalid: #948 keeps the error of a listed segment that does not open
    const fd = os.open(path, .{}) catch return error.ReplicationStateCorrupt;
    defer os.close(fd);
    try checkHeader(src, fd, first_k);
    // What is wrong from the place on is reported as a read from the
    // segment's start finds it.
    if (src.sent_place.start(src, first_k, k)) |from| {
        if (envelopeFrom(src, allocator, fd, first_k, from, k)) |bytes| return bytes else |_| {}
        if (cwal.hooks) test_seeks.again += 1;
    }
    return envelopeFrom(src, allocator, fd, first_k, .{ .k = first_k, .off = format.segment_header_len }, k);
}

/// Read and check envelope `k` of segment `fd`, found from `from`.
fn envelopeFrom(src: *Source, allocator: std.mem.Allocator, fd: c_int, first_k: u64, from: Start, k: u64) Error![]u8 {
    const at = try seek(src, fd, first_k, from, k);
    const bytes = allocator.alloc(u8, std.math.cast(usize, at.len) orelse return error.Io) catch return error.Io;
    errdefer allocator.free(bytes);
    try repl_source.readAll(fd, bytes, at.off);
    _ = format.decode(bytes) catch |err| switch (err) {
        error.UnsupportedZovaVersion => return error.UnsupportedZovaVersion,
        error.ReplicationFormatCorrupt => return error.ReplicationStateCorrupt,
    };
    src.sent_place = at;
    return bytes;
}

pub const Position = struct {
    history_id: [16]u8,
    /// The last durable envelope; 0 before the first cut.
    k: u64,
};

/// The history's position: its id and the last durable envelope.
pub fn position(src: *Source) Error!Position {
    _ = try src.lock(true);
    defer src.unlock();
    return .{ .history_id = src.state.history_id, .k = src.state.durable_k };
}

/// The cut a commit token names (#364, notes/replication-tokens-364.md):
/// a cut that contains every commit finished on the set before the call.
/// `durable_k` when no streaming member has committed frames left to copy
/// (`lives[s]`: slot s's live WAL) and none has copied frames past its
/// count in envelope `durable_k` (archived but uncut), else `durable_k + 1`:
/// the next cut takes this lock before the read it cuts at, and is the cut
/// a producer takes next, since it cuts while either is nonzero. `owed`:
/// the producer owes a cut that no frame asks for (`Conn.replCutOwed`), a
/// prepare or a resolution since cut `durable_k` (#418); `durable_k + 1`
/// then too. 0 means
/// no envelope is needed yet. Takes the state lock and writes nothing, so
/// any handle may ask; the history's stable error once it is invalidated.
pub fn tokenPosition(src: *Source, lives: *const [max_members]?repl_source.Live, owed: bool) Error!Position {
    _ = try src.lock(true);
    defer src.unlock();
    try refuseInvalidated(src);
    const k = src.state.durable_k;
    if (owed) return .{ .history_id = src.state.history_id, .k = k + 1 };
    for (src.state.members, 0..) |m, s| {
        if (m.status != .streaming) continue;
        if (lives[s]) |live| if (src.copyLag(s, live) != 0) return .{ .history_id = src.state.history_id, .k = k + 1 };
    }
    for (try uncutRecords(src)) |records| {
        if (records != 0) return .{ .history_id = src.state.history_id, .k = k + 1 };
    }
    return .{ .history_id = src.state.history_id, .k = k };
}

/// Per slot, the archive records that envelope `durable_k` does not cover:
/// copied but not cut. Locked.
pub fn uncutRecords(src: *Source) Error![max_members]u64 {
    var last: [max_members]?Prev = undefined;
    try lastCut(src, &last);
    var out: [max_members]u64 = @splat(0);
    for (src.state.members, last, &out, 0..) |m, prev, *records, s| {
        if (m.status != .streaming) continue;
        // A stream no envelope has yet counts from its archive's start,
        // which no cut has moved.
        const cut_at = if (prev != null and prev.?.incarnation == m.incarnation) prev.?.cumulative else try src.archiveBase(s);
        if (cut_at > m.cumulative) return error.ReplicationStateCorrupt;
        records.* = m.cumulative - cut_at;
    }
    return out;
}

fn get32(bytes: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, bytes[off..][0..4], .little);
}

fn get64(bytes: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, bytes[off..][0..8], .little);
}

fn put32(bytes: []u8, off: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[off..][0..4], value, .little);
}

fn put64(bytes: []u8, off: usize, value: u64) void {
    std.mem.writeInt(u64, bytes[off..][0..8], value, .little);
}
