//! Native object storage, manifests, chunks, range reads, and streaming writer.

const std = @import("std");
const builtin = @import("builtin");
const fastcdc = @import("object_fastcdc.zig");
const fixed_chunks = @import("object_fixed_chunks.zig");
const lz4 = @import("object_lz4.zig");
const Sha256 = @import("object_sha256.zig").Sha256;
pub const sqlite = @import("sqlite.zig");
const statement_cache = @import("statement_cache.zig");
const zova_error = @import("zova_error.zig");
const prepareSchemaSql = @import("database/metadata.zig").prepareSchemaSql;

const object_mutation_savepoint = @import("database/types.zig").object_mutation_savepoint;
const ObjectMutationScope = @import("database/types.zig").ObjectMutationScope;

// Short-lived scratch memory. Zig's generated-C WASM backend cannot compile the
// memory.grow intrinsics behind page_allocator, so the browser build uses libc.
const scratch_allocator = if (builtin.os.tag == .emscripten) std.heap.c_allocator else std.heap.page_allocator;

pub const Error = zova_error.Error;
pub const ObjectReaderError = Error || error{ObjectReaderClosed};

const range_blob_test_metrics = struct {
    var active: usize = 0;
    var max_active: usize = 0;
};

fn testRangeBlobOpened() void {
    if (builtin.is_test) {
        range_blob_test_metrics.active += 1;
        range_blob_test_metrics.max_active = @max(
            range_blob_test_metrics.max_active,
            range_blob_test_metrics.active,
        );
    }
}

fn testRangeBlobClosed() void {
    if (builtin.is_test) {
        std.debug.assert(range_blob_test_metrics.active > 0);
        range_blob_test_metrics.active -= 1;
    }
}

/// Test-only observability for the range reader's BLOB lifetime.
pub fn resetRangeBlobTestMetrics() void {
    if (builtin.is_test) {
        range_blob_test_metrics.active = 0;
        range_blob_test_metrics.max_active = 0;
    }
}

/// Test-only maximum number of range BLOB handles held concurrently.
pub fn maxRangeBlobTestHandles() usize {
    return if (builtin.is_test) range_blob_test_metrics.max_active else 0;
}

/// Test-only current number of range BLOB handles held concurrently.
pub fn activeRangeBlobTestHandles() usize {
    return if (builtin.is_test) range_blob_test_metrics.active else 0;
}

/// Object chunking profiles used by the internal storage prototype.
///
/// The public package does not expose the option-bearing facade until the
/// format migration widens the production schema.  The internal object layer
/// can nevertheless exercise both policies against an explicitly prepared
/// fixed 1 MiB storage profile.
pub const ObjectStorageProfile = enum {
    deduplication,
    streaming,
};

pub const ObjectPutOptions = struct {
    profile: ObjectStorageProfile = .deduplication,
};

/// Compression applied to chunks this handle writes. Reads decode every
/// stored encoding regardless of this setting.
pub const ObjectCompression = enum {
    /// Store chunk bytes as they are (the default).
    none,
    /// Store a chunk as an LZ4 block when that is smaller than the chunk.
    lz4,
};

/// Physical encoding of one `_zova_chunks.data` value (format 14). The row's
/// `chunk_hash` and `size_bytes` always describe the plaintext chunk.
pub const ChunkEncoding = enum(u8) {
    raw = 0,
    lz4 = 1,

    pub fn fromColumn(value: i64) Error!ChunkEncoding {
        return switch (value) {
            0 => .raw,
            1 => .lz4,
            else => error.ObjectCorrupt,
        };
    }

    fn column(self: ChunkEncoding) i64 {
        return @backingInt(self);
    }
};

/// Decode a stored chunk into `dst`, whose length is the plaintext size. The
/// caller still verifies the plaintext hash.
pub fn decodeChunk(encoding: ChunkEncoding, stored: []const u8, dst: []u8) Error!void {
    switch (encoding) {
        .raw => {
            if (stored.len != dst.len) return error.ObjectCorrupt;
            @memcpy(dst, stored);
        },
        .lz4 => {
            if (stored.len == 0 or stored.len >= dst.len) return error.ObjectCorrupt;
            lz4.decompress(dst, stored) catch return error.ObjectCorrupt;
        },
    }
}

/// Stored form of one chunk: the plaintext, or a smaller encoding of it.
const StoredChunk = struct {
    encoding: ChunkEncoding,
    data: []const u8,
};

/// Encode `plain` for storage. An encoding is kept only when it is smaller
/// than the plaintext; `scratch` must hold at least `plain.len - 1` bytes when
/// compression is enabled.
fn encodeChunk(compression: ObjectCompression, plain: []const u8, scratch: []u8) StoredChunk {
    switch (compression) {
        .none => {},
        .lz4 => if (plain.len > 1) {
            if (lz4.compress(scratch[0 .. plain.len - 1], plain)) |len| return .{ .encoding = .lz4, .data = scratch[0..len] };
        },
    }
    return .{ .encoding = .raw, .data = plain };
}

/// Rewrite a chunk-read query for a chunk table created before format 14,
/// which has no `encoding` column and stores every chunk raw.
fn rawChunkTableSql(comptime sql: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(20_000);
        const needle = "c.encoding";
        const replacement = "0";
        if (std.mem.indexOf(u8, sql, needle) == null) @compileError("chunk-read query does not select c.encoding");
        var buffer: [std.mem.replacementSize(u8, sql, needle, replacement)]u8 = undefined;
        _ = std.mem.replace(u8, sql, needle, replacement, &buffer);
        const final = buffer;
        return &final;
    }
}

/// Read an LZ4-encoded chunk blob by rowid and decode it into `dst`. Raw
/// chunks are read in place by the callers instead.
fn readEncodedChunkBlob(
    sqlite_db: *sqlite.Database,
    storage_schema: StorageSchema,
    rowid: i64,
    scratch: []u8,
    dst: []u8,
) Error!void {
    var blob = try sqlite.Blob.open(sqlite_db, storage_schema.sqliteName(), "_zova_chunks", "data", rowid);
    defer blob.deinit();
    const stored_len = try blob.bytes();
    if (stored_len == 0 or stored_len >= dst.len) return error.ObjectCorrupt;
    if (stored_len <= scratch.len) {
        try blob.read(scratch[0..stored_len], 0);
        return decodeChunk(.lz4, scratch[0..stored_len], dst);
    }
    const stored = try scratch_allocator.alloc(u8, stored_len);
    defer scratch_allocator.free(stored);
    try blob.read(stored, 0);
    return decodeChunk(.lz4, stored, dst);
}

const ChunkingPolicy = enum {
    fastcdc,
    fixed_1m,

    fn fromProfile(profile: ObjectStorageProfile) ChunkingPolicy {
        return switch (profile) {
            .deduplication => .fastcdc,
            .streaming => .fixed_1m,
        };
    }

    fn version(self: ChunkingPolicy) []const u8 {
        return switch (self) {
            .fastcdc => fastcdc.version,
            .fixed_1m => fixed_chunks.version,
        };
    }

    fn maxSize(self: ChunkingPolicy) usize {
        return switch (self) {
            .fastcdc => fastcdc.max_size,
            .fixed_1m => fixed_chunks.max_size,
        };
    }

    fn cut(self: ChunkingPolicy, input: []const u8) usize {
        return switch (self) {
            .fastcdc => fastcdc.cut(input),
            .fixed_1m => fixed_chunks.cut(input),
        };
    }
};

const PolicyStreamChunk = struct {
    offset: usize,
    bytes: []const u8,
};

const PolicyStreamChunker = union(ChunkingPolicy) {
    fastcdc: fastcdc.StreamChunker,
    fixed_1m: fixed_chunks.StreamChunker,

    fn init(policy: ChunkingPolicy) PolicyStreamChunker {
        return switch (policy) {
            .fastcdc => .{ .fastcdc = .empty },
            .fixed_1m => .{ .fixed_1m = .empty },
        };
    }

    fn write(self: *PolicyStreamChunker, allocator: std.mem.Allocator, bytes: []const u8) !usize {
        return switch (self.*) {
            .fastcdc => |*chunker| chunker.write(allocator, bytes),
            .fixed_1m => |*chunker| chunker.write(allocator, bytes),
        };
    }

    fn next(self: *PolicyStreamChunker) ?PolicyStreamChunk {
        return switch (self.*) {
            .fastcdc => |*chunker| if (chunker.next()) |chunk| .{ .offset = chunk.offset, .bytes = chunk.bytes } else null,
            .fixed_1m => |*chunker| if (chunker.next()) |chunk| .{ .offset = chunk.offset, .bytes = chunk.bytes } else null,
        };
    }

    fn consume(self: *PolicyStreamChunker, allocator: std.mem.Allocator, len: usize) void {
        switch (self.*) {
            .fastcdc => |*chunker| chunker.consume(allocator, len),
            .fixed_1m => |*chunker| chunker.consume(allocator, len),
        }
    }

    fn finish(self: *PolicyStreamChunker) void {
        switch (self.*) {
            .fastcdc => |*chunker| chunker.finish(),
            .fixed_1m => |*chunker| chunker.finish(),
        }
    }

    fn isFinished(self: *const PolicyStreamChunker) bool {
        return switch (self.*) {
            .fastcdc => |chunker| chunker.finished,
            .fixed_1m => |chunker| chunker.finished,
        };
    }

    fn deinit(self: *PolicyStreamChunker, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .fastcdc => |*chunker| chunker.deinit(allocator),
            .fixed_1m => |*chunker| chunker.deinit(allocator),
        }
    }
};

pub const objects_table = "_zova_objects";
pub const chunks_table = "_zova_chunks";
pub const object_chunks_table = "_zova_object_chunks";
pub const format10_objects_schema_sql =
    \\create table _zova_objects (
    \\  object_id blob not null primary key check (length(object_id) = 32),
    \\  size_bytes integer not null check (size_bytes >= 0),
    \\  chunk_count integer not null check (chunk_count >= 0),
    \\  chunker text not null check (chunker = 'fastcdc-v1')
    \\)
;
pub const format10_chunks_schema_sql =
    \\create table _zova_chunks (
    \\  chunk_hash blob not null primary key check (length(chunk_hash) = 32),
    \\  size_bytes integer not null check (size_bytes > 0 and size_bytes <= 65536),
    \\  data blob not null check (length(data) = size_bytes)
    \\)
;
pub const format10_object_chunks_schema_sql =
    \\create table _zova_object_chunks (
    \\  object_id blob not null check (length(object_id) = 32),
    \\  chunk_index integer not null check (chunk_index >= 0),
    \\  chunk_hash blob not null check (length(chunk_hash) = 32),
    \\  offset integer not null check (offset >= 0),
    \\  size_bytes integer not null check (size_bytes > 0 and size_bytes <= 65536),
    \\  primary key (object_id, chunk_index),
    \\  foreign key (object_id) references _zova_objects(object_id),
    \\  foreign key (chunk_hash) references _zova_chunks(chunk_hash)
    \\)
;
pub const objects_schema_sql =
    \\create table _zova_objects (
    \\  object_id blob not null primary key check (length(object_id) = 32),
    \\  size_bytes integer not null check (size_bytes >= 0),
    \\  chunk_count integer not null check (chunk_count >= 0),
    \\  chunker text not null check (chunker in ('fastcdc-v1', 'fixed-1m-v1'))
    \\)
;
/// Formats 11 to 13: every chunk is stored raw.
pub const format13_chunks_schema_sql =
    \\create table _zova_chunks (
    \\  chunk_hash blob not null primary key check (length(chunk_hash) = 32),
    \\  size_bytes integer not null check (size_bytes > 0 and size_bytes <= 1048576),
    \\  data blob not null check (length(data) = size_bytes)
    \\)
;
/// Format 14: `encoding` records how `data` is stored (`ChunkEncoding`).
/// `size_bytes` stays the plaintext size; an encoded value must be smaller.
/// `migrateFormat13To14` produces this exact text from the format-13 table.
pub const chunks_schema_sql =
    \\create table _zova_chunks (
    \\  chunk_hash blob not null primary key check (length(chunk_hash) = 32),
    \\  size_bytes integer not null check (size_bytes > 0 and size_bytes <= 1048576),
    \\  data blob not null check ((encoding = 0 and length(data) = size_bytes) or (encoding = 1 and length(data) < size_bytes)),
    \\  encoding integer not null default 0 check (encoding in (0, 1))
    \\)
;
pub const object_chunks_schema_sql =
    \\create table _zova_object_chunks (
    \\  object_id blob not null check (length(object_id) = 32),
    \\  chunk_index integer not null check (chunk_index >= 0),
    \\  chunk_hash blob not null check (length(chunk_hash) = 32),
    \\  offset integer not null check (offset >= 0),
    \\  size_bytes integer not null check (size_bytes > 0 and size_bytes <= 1048576),
    \\  primary key (object_id, chunk_index),
    \\  foreign key (object_id) references _zova_objects(object_id),
    \\  foreign key (chunk_hash) references _zova_chunks(chunk_hash)
    \\)
;
/// Format 13: serves chunk-reference checks (`not exists` in chunk deletes
/// and the `_zova_chunks` foreign-key child check) by `chunk_hash`.
pub const object_chunks_chunk_hash_index = "_zova_object_chunks_chunk_hash_idx";
pub const object_chunks_chunk_hash_index_sql =
    \\create index _zova_object_chunks_chunk_hash_idx on _zova_object_chunks(chunk_hash)
;

/// SHA-256 digest of full object bytes.
///
/// Zova object identity is content identity: the same bytes produce the same
/// raw 32-byte `ObjectId`.
pub const ObjectId = [32]u8;

/// SHA-256 digest of one stored object chunk.
///
/// Chunk identity is content identity for the chunk bytes. Chunk ids are stable
/// object-transfer identifiers, not application metadata.
pub const ObjectChunkId = [32]u8;

/// Compute the content identity for a Zova object.
pub fn objectId(bytes: []const u8) ObjectId {
    var digest: ObjectId = undefined;
    Sha256.hash(bytes, &digest, .{});
    return digest;
}

/// Compute the content identity for a single Zova object chunk.
///
/// The returned id is the SHA-256 digest of the chunk byte slice. This helper
/// is useful for receive-side workflows that verify chunks before complete
/// object assembly exists.
pub fn objectChunkId(bytes: []const u8) ObjectChunkId {
    var digest: ObjectChunkId = undefined;
    Sha256.hash(bytes, &digest, .{});
    return digest;
}

/// One chunk entry in an object manifest.
///
/// Indexes are 0-based. Offsets and sizes are byte counts within the full
/// logical object.
pub const ObjectChunk = struct {
    index: u64,
    hash: ObjectChunkId,
    offset: u64,
    size_bytes: u64,
};

/// Owned object manifest returned by `Database.objectManifest`.
///
/// The manifest describes the logical object layout without exposing private
/// table details. `chunker` identifies the stored physical representation.
pub const ObjectManifest = struct {
    object_id: ObjectId,
    size_bytes: u64,
    chunk_count: u64,
    chunker: []const u8,
    chunks: []ObjectChunk,

    /// Free the owned chunk slice.
    pub fn deinit(self: *ObjectManifest, allocator: std.mem.Allocator) void {
        allocator.free(self.chunks);
    }
};

/// Owned chunk bytes returned by `Database.getObjectChunk`.
///
/// Call `deinit` with the same allocator passed to `getObjectChunk`.
pub const ObjectChunkData = struct {
    hash: ObjectChunkId,
    bytes: []u8,

    /// Free the owned chunk byte buffer.
    pub fn deinit(self: *ObjectChunkData, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
    }
};

/// Owned object bytes returned by `Database.getObject`.
///
/// v0.4 reads whole objects into memory. Call `deinit` with the same allocator
/// passed to `getObject` when the bytes are no longer needed.
pub const Object = struct {
    id: ObjectId,
    bytes: []u8,

    /// Free the owned byte buffer.
    pub fn deinit(self: *Object, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
    }
};

/// Sequential reader for one stored object.
///
/// The reader keeps the manifest statement active for its lifetime, pinning a
/// single SQLite read snapshot. Chunk bytes are read through one 64 KiB
/// scratch buffer and verified as they are consumed; no object-sized or
/// fixed-chunk-sized allocation is required.
pub const ObjectReader = struct {
    sqlite_db: *sqlite.Database,
    storage_schema: StorageSchema,
    id: ObjectId,
    size_bytes: u64,
    chunk_count: u64,
    policy: ChunkingPolicy,
    manifest: sqlite.Statement,
    blob: ?sqlite.Blob = null,
    expected_chunk_hash: ObjectChunkId = undefined,
    current_chunk_index: u64 = 0,
    current_chunk_offset: u64 = 0,
    current_chunk_size: u64 = 0,
    current_chunk_read: u64 = 0,
    next_chunk_index: u64 = 0,
    next_chunk_offset: u64 = 0,
    chunk_hasher: Sha256 = Sha256.init(.{}),
    object_hasher: Sha256 = Sha256.init(.{}),
    scratch: [64 * 1024]u8 = undefined,
    /// Plaintext of the current encoded chunk, allocated on the first one.
    decoded: []u8 = &.{},
    decoded_active: bool = false,
    finished: bool = false,
    closed: bool = false,

    /// Read up to `buffer.len` bytes and advance the logical position.
    /// Returning zero means the complete object has been verified.
    pub fn read(self: *ObjectReader, buffer: []u8) ObjectReaderError!usize {
        if (self.closed) return error.ObjectReaderClosed;
        if (buffer.len == 0 or self.finished) return 0;

        return self.readInner(buffer) catch |err| {
            self.deinit();
            return err;
        };
    }

    /// Close the reader and release its snapshot/blob handles.
    pub fn deinit(self: *ObjectReader) void {
        if (self.closed) return;
        if (self.blob) |*blob| blob.deinit();
        self.blob = null;
        scratch_allocator.free(self.decoded);
        self.decoded = &.{};
        self.decoded_active = false;
        self.manifest.deinit();
        self.closed = true;
    }

    fn readInner(self: *ObjectReader, buffer: []u8) Error!usize {
        var written: usize = 0;
        while (written < buffer.len and !self.finished) {
            const remaining = self.current_chunk_size - self.current_chunk_read;
            const requested = @min(@min(remaining, @as(u64, self.scratch.len)), @as(u64, buffer.len - written));
            const requested_usize: usize = @intCast(requested);

            const piece: []const u8 = if (self.blob) |*blob| piece: {
                try blob.read(self.scratch[0..requested_usize], self.current_chunk_read);
                break :piece self.scratch[0..requested_usize];
            } else if (self.decoded_active)
                self.decoded[@intCast(self.current_chunk_read)..][0..requested_usize]
            else
                return error.ObjectCorrupt;
            self.chunk_hasher.update(piece);
            self.object_hasher.update(piece);
            @memcpy(buffer[written .. written + requested_usize], piece);
            written += requested_usize;
            self.current_chunk_read += requested;

            if (self.current_chunk_read == self.current_chunk_size) {
                var chunk_digest: ObjectChunkId = undefined;
                var chunk_hasher = self.chunk_hasher;
                chunk_hasher.final(&chunk_digest);
                if (!std.mem.eql(u8, &chunk_digest, &self.expected_chunk_hash)) return error.ObjectCorrupt;

                if (self.blob) |*blob| blob.deinit();
                self.blob = null;
                self.decoded_active = false;
                try self.loadNextChunk();
            }
        }
        return written;
    }

    fn loadNextChunk(self: *ObjectReader) Error!void {
        switch (try self.manifest.step()) {
            .row => {
                const raw_index = self.manifest.columnInt64(0);
                if (raw_index < 0 or @as(u64, @intCast(raw_index)) != self.next_chunk_index) return error.ObjectCorrupt;

                const raw_hash = self.manifest.columnBlob(1);
                if (raw_hash.len != @sizeOf(ObjectChunkId)) return error.ObjectCorrupt;
                @memcpy(&self.expected_chunk_hash, raw_hash);

                const offset = try sqliteI64ToU64(self.manifest.columnInt64(2));
                const size = try sqliteI64ToU64(self.manifest.columnInt64(3));
                if (offset != self.next_chunk_offset or size == 0 or size > self.policy.maxSize()) return error.ObjectCorrupt;
                if (self.policy == .fixed_1m and self.next_chunk_index + 1 < self.chunk_count and size != fixed_chunks.chunk_size) {
                    return error.ObjectCorrupt;
                }
                if (offset > self.size_bytes or size > self.size_bytes - offset) return error.ObjectCorrupt;
                if (self.manifest.columnType(4) == .null) return error.ObjectCorrupt;

                const rowid = self.manifest.columnInt64(4);
                if (rowid <= 0) return error.ObjectCorrupt;
                const size_usize: usize = @intCast(size);
                var next_blob: ?sqlite.Blob = null;
                switch (try ChunkEncoding.fromColumn(self.manifest.columnInt64(5))) {
                    .raw => {
                        var blob = try sqlite.Blob.open(
                            self.sqlite_db,
                            self.storage_schema.sqliteName(),
                            "_zova_chunks",
                            "data",
                            rowid,
                        );
                        errdefer blob.deinit();
                        if (try blob.bytes() != size) return error.ObjectCorrupt;
                        next_blob = blob;
                    },
                    .lz4 => {
                        // An encoded chunk is decoded whole, then served from
                        // `decoded` and hashed as it is consumed, like a raw one.
                        if (self.decoded.len < size_usize) {
                            scratch_allocator.free(self.decoded);
                            self.decoded = &.{};
                            self.decoded = try scratch_allocator.alloc(u8, self.policy.maxSize());
                        }
                        try readEncodedChunkBlob(self.sqlite_db, self.storage_schema, rowid, &self.scratch, self.decoded[0..size_usize]);
                    },
                }

                self.current_chunk_index = self.next_chunk_index;
                self.current_chunk_offset = offset;
                self.current_chunk_size = size;
                self.current_chunk_read = 0;
                self.chunk_hasher = Sha256.init(.{});
                self.next_chunk_index += 1;
                self.next_chunk_offset += size;
                self.blob = next_blob;
                self.decoded_active = next_blob == null;
            },
            .done => {
                if (self.next_chunk_index != self.chunk_count or self.next_chunk_offset != self.size_bytes) return error.ObjectCorrupt;
                if (self.policy == .fixed_1m and self.chunk_count != fixed_chunks.countForSize(self.size_bytes)) return error.ObjectCorrupt;

                var digest: ObjectId = undefined;
                var hasher = self.object_hasher;
                hasher.final(&digest);
                if (!std.mem.eql(u8, &digest, &self.id)) return error.ObjectCorrupt;
                self.finished = true;
            },
        }
    }
};

/// Manifest rows and chunk rowids for an inclusive chunk-index range. Shared by
/// `readObjectRange` and `ObjectSeekableReader` under one statement-cache tag.
const object_range_by_index_sql =
    \\select /* zova_trace:object_range */ oc.chunk_index, oc.chunk_hash, oc.offset, oc.size_bytes, c.rowid, c.encoding
    \\from {s}_zova_object_chunks oc
    \\left join {s}_zova_chunks c on c.chunk_hash = oc.chunk_hash
    \\where oc.object_id = ?
    \\  and oc.chunk_index between ? and ?
    \\order by oc.chunk_index asc
;

/// Seekable, verified reader for one stored object, for range serving.
///
/// The reader loads the chunk that holds the current position whole into one
/// reader-owned buffer of the profile's maximum chunk size and checks it
/// against its manifest SHA-256 before returning any of its bytes. Later reads
/// inside that chunk are served from the buffer, so each chunk is hashed once
/// per visit rather than once per call. Like a partial `readObjectRange`, it
/// verifies chunks, not the whole-object hash.
///
/// No SQLite snapshot stays pinned between calls: each chunk load runs in its
/// own short read transaction, or inside the caller's transaction when one is
/// active. If the object is deleted while the reader is open, the next read
/// that needs a new chunk returns `error.ObjectNotFound`. A failed read leaves
/// the position unchanged and the reader usable. Call `deinit` to free the
/// buffer; the reader must not outlive its database connection.
pub const ObjectSeekableReader = struct {
    db: Database,
    allocator: std.mem.Allocator,
    id: ObjectId,
    size_bytes: u64,
    /// Logical byte offset of the next read.
    position: u64 = 0,
    buffer: []u8 = &.{},
    /// Stored bytes of an encoded chunk, allocated on the first one.
    encoded: []u8 = &.{},
    /// The verified chunk held in `buffer`; `chunk_len == 0` means none.
    chunk_offset: u64 = 0,
    chunk_len: usize = 0,
    /// Index, end offset and policy of the last loaded chunk, so a
    /// sequential read can load the next index without searching the manifest.
    chunk_index: u64 = 0,
    chunk_end: u64 = 0,
    chunk_policy: ?ChunkingPolicy = null,

    /// Total object size in bytes.
    pub fn size(self: *const ObjectSeekableReader) u64 {
        return self.size_bytes;
    }

    /// Move the read position to an absolute byte offset. Offsets at or past
    /// the end are allowed and read zero bytes.
    pub fn seekTo(self: *ObjectSeekableReader, offset: u64) void {
        self.position = offset;
    }

    /// Read up to `buffer.len` bytes from the current position and advance it.
    /// Returns zero at or past the end. A read may span chunks; if a later
    /// chunk fails to load, the bytes already copied are returned and the
    /// next call reports the error.
    pub fn read(self: *ObjectSeekableReader, buffer: []u8) Error!usize {
        var written: usize = 0;
        while (written < buffer.len and self.position < self.size_bytes) {
            if (!self.holdsPosition()) {
                self.loadChunk() catch |err| {
                    if (written > 0) return written;
                    return err;
                };
            }
            const start: usize = @intCast(self.position - self.chunk_offset);
            const count = @min(self.chunk_len - start, buffer.len - written);
            @memcpy(buffer[written .. written + count], self.buffer[start .. start + count]);
            written += count;
            self.position += count;
        }
        return written;
    }

    /// Free the chunk buffer.
    pub fn deinit(self: *ObjectSeekableReader) void {
        self.allocator.free(self.buffer);
        self.buffer = &.{};
        self.allocator.free(self.encoded);
        self.encoded = &.{};
        self.chunk_len = 0;
    }

    fn holdsPosition(self: *const ObjectSeekableReader) bool {
        return self.chunk_len != 0 and self.position >= self.chunk_offset and
            self.position - self.chunk_offset < self.chunk_len;
    }

    fn loadChunk(self: *ObjectSeekableReader) Error!void {
        self.chunk_len = 0;
        const sqlite_db = self.db.sqlite_db;
        const owns_transaction = !hasActiveTransaction(sqlite_db);
        if (owns_transaction) try sqlite_db.begin();
        errdefer if (owns_transaction) sqlite_db.rollback() catch {};

        const chunk = try self.loadChunkInTransaction();
        if (owns_transaction) try sqlite_db.commit();
        self.chunk_offset = chunk.offset;
        self.chunk_len = chunk.len;
        self.chunk_index = chunk.index;
        self.chunk_end = chunk.offset + chunk.len;
        self.chunk_policy = chunk.policy;
    }

    fn loadChunkInTransaction(self: *ObjectSeekableReader) Error!struct { offset: u64, len: usize, index: u64, policy: ChunkingPolicy } {
        // Objects are immutable, but one may be deleted, or deleted and stored
        // again under another profile, between loads; read its current shape.
        const metadata = try loadObjectMetadata(self.db.statement_cache, self.db.sqlite_db, self.db.storage_schema, self.id);
        const policy = metadata.policy;
        const size_bytes = try sqliteI64ToU64(metadata.size_bytes);
        const chunk_count = try sqliteI64ToU64(metadata.chunk_count);
        if (size_bytes != self.size_bytes) return error.ObjectCorrupt;
        const max_chunk_count = switch (policy) {
            .fastcdc => size_bytes,
            .fixed_1m => fixed_chunks.countForSize(size_bytes),
        };
        if (chunk_count == 0 or chunk_count > max_chunk_count) return error.ObjectCorrupt;

        // Chunking is deterministic, so under the same policy the chunk after
        // the previous one starts where it ended.
        const follows_previous = self.chunk_policy == policy and self.position == self.chunk_end;
        const index = switch (policy) {
            .fixed_1m => self.position / fixed_chunks.chunk_size,
            .fastcdc => if (follows_previous)
                self.chunk_index + 1
            else
                try self.db.seekFastcdcChunk(self.id, self.position, chunk_count),
        };
        if (index >= chunk_count) return error.ObjectCorrupt;

        var lease = try self.db.acquireChunkRead(.object_range_fixed, object_range_by_index_sql);
        defer lease.release();
        const stmt = &lease.statement;
        try stmt.bindBlob(1, &self.id);
        try stmt.bindInt64(2, try u64ToSqliteI64(index));
        try stmt.bindInt64(3, try u64ToSqliteI64(index));
        if (try stmt.step() != .row) return error.ObjectCorrupt;

        if (stmt.columnInt64(0) != try u64ToSqliteI64(index)) return error.ObjectCorrupt;
        const raw_hash = stmt.columnBlob(1);
        if (raw_hash.len != @sizeOf(ObjectChunkId)) return error.ObjectCorrupt;
        var expected_hash: ObjectChunkId = undefined;
        @memcpy(&expected_hash, raw_hash);

        const chunk_offset = try sqliteI64ToU64(stmt.columnInt64(2));
        const chunk_size = try sqliteI64ToU64(stmt.columnInt64(3));
        if (chunk_size == 0 or chunk_size > policy.maxSize()) return error.ObjectCorrupt;
        if (policy == .fixed_1m) {
            if (chunk_offset != index * fixed_chunks.chunk_size) return error.ObjectCorrupt;
            if (index + 1 < chunk_count and chunk_size != fixed_chunks.chunk_size) return error.ObjectCorrupt;
        }
        if (chunk_offset > size_bytes or chunk_size > size_bytes - chunk_offset) return error.ObjectCorrupt;
        if (self.position < chunk_offset or self.position - chunk_offset >= chunk_size) return error.ObjectCorrupt;

        if (stmt.columnType(4) == .null) return error.ObjectCorrupt;
        const rowid = stmt.columnInt64(4);
        if (rowid <= 0) return error.ObjectCorrupt;

        if (self.buffer.len < policy.maxSize()) {
            const buffer = try self.allocator.alloc(u8, policy.maxSize());
            self.allocator.free(self.buffer);
            self.buffer = buffer;
        }
        const len: usize = @intCast(chunk_size);
        switch (try ChunkEncoding.fromColumn(stmt.columnInt64(5))) {
            .raw => {
                var blob = try sqlite.Blob.open(
                    self.db.sqlite_db,
                    self.db.storage_schema.sqliteName(),
                    "_zova_chunks",
                    "data",
                    rowid,
                );
                defer blob.deinit();
                if (try blob.bytes() != chunk_size) return error.ObjectCorrupt;
                try blob.read(self.buffer[0..len], 0);
            },
            .lz4 => {
                if (self.encoded.len < policy.maxSize()) {
                    const encoded = try self.allocator.alloc(u8, policy.maxSize());
                    self.allocator.free(self.encoded);
                    self.encoded = encoded;
                }
                try readEncodedChunkBlob(self.db.sqlite_db, self.db.storage_schema, rowid, self.encoded, self.buffer[0..len]);
            },
        }

        var actual_hash: ObjectChunkId = undefined;
        Sha256.hash(self.buffer[0..len], &actual_hash, .{});
        if (!std.mem.eql(u8, &actual_hash, &expected_hash)) return error.ObjectCorrupt;
        return .{ .offset = chunk_offset, .len = len, .index = index, .policy = policy };
    }
};

pub const StorageSchema = @import("store_schema.zig").Schema;

/// Buffered chunk bytes at which `ObjectWriter` commits its pending chunks.
/// Test builds use a small threshold so tests can cross it cheaply. A browser
/// worker's WebAssembly memory never shrinks, so the buffer would stay as
/// permanent footprint there; the browser build commits smaller batches.
pub const writer_commit_threshold_bytes: usize = if (builtin.is_test)
    1024 * 1024
else if (builtin.os.tag == .emscripten)
    4 * 1024 * 1024
else
    64 * 1024 * 1024;

/// Incremental writer for one content-addressed Zova object.
///
/// `ObjectWriter` accepts arbitrary byte slices, cuts chunks under the selected
/// profile as they become available, stores those chunks as loose chunks, and
/// assembles the final object on `finish`. It does not keep the full object in
/// memory: emitted chunks are buffered until `writer_commit_threshold_bytes`
/// of them are pending, so the caller's `write` size does not decide the
/// commit count. Each commit stores all pending chunks in one transaction, or
/// one savepoint inside a caller transaction, during the `write` that crosses
/// the threshold or during `finish`; no SQLite transaction stays open across
/// calls. A failed commit rolls back and drops every pending chunk, so a later
/// `finish` reports them missing instead of publishing. The writer must be
/// deinitialized; unfinished writers auto-cancel and never store pending
/// chunks.
pub const ObjectWriter = struct {
    sqlite_db: *sqlite.Database,
    storage_schema: StorageSchema = .main,
    allow_active_transactions: bool = false,
    allocator: std.mem.Allocator,
    policy: ChunkingPolicy = .fastcdc,
    compression: ObjectCompression = .none,
    /// Encoded-chunk scratch, allocated on the first compressed chunk.
    encode_buffer: []u8 = &.{},
    chunker: PolicyStreamChunker = .{ .fastcdc = .empty },
    hasher: Sha256 = Sha256.init(.{}),
    size_bytes: u64 = 0,
    chunks: std.ArrayList(ObjectChunk) = .empty,
    seen_chunks: std.ArrayList(ObjectChunkId) = .empty,
    /// Runs in every transaction of the writer, before it writes.
    guard: ?Guard = null,
    /// Hashed chunks not yet stored, in stream order, and their total size.
    /// Their bytes live in `slabs`, which are kept across commits so later
    /// batches reuse memory instead of faulting fresh pages in.
    pending: std.ArrayList(PendingChunk) = .empty,
    pending_bytes: usize = 0,
    slabs: std.ArrayList([]u8) = .empty,
    slab_index: usize = 0,
    slab_used: usize = 0,
    closed: bool = false,

    /// Fails once the set keeps its objects elsewhere than at `slot`, where
    /// the writer was opened (#663).
    pub const Guard = struct {
        context: *anyopaque,
        slot: u8,
        generation: u64,
        check: *const fn (Guard) Error!void,
    };

    fn checkGuard(self: *const ObjectWriter) Error!void {
        if (self.guard) |guard| try guard.check(guard);
    }

    const PendingChunk = struct {
        hash: ObjectChunkId,
        bytes: []const u8,
    };

    /// Retained metadata allocation sizes for the internal object benchmark.
    /// This is intentionally not re-exported through the package facade.
    pub const DescriptorMetrics = struct {
        chunks_len: usize,
        chunks_capacity: usize,
        seen_chunks_len: usize,
        seen_chunks_capacity: usize,
        chunker_buffer_capacity: usize,
    };

    fn init(
        sqlite_db: *sqlite.Database,
        storage_schema: StorageSchema,
        allow_active_transactions: bool,
        allocator: std.mem.Allocator,
        policy: ChunkingPolicy,
        compression: ObjectCompression,
    ) ObjectWriter {
        return .{
            .sqlite_db = sqlite_db,
            .storage_schema = storage_schema,
            .allow_active_transactions = allow_active_transactions,
            .allocator = allocator,
            .policy = policy,
            .compression = compression,
            .chunker = PolicyStreamChunker.init(policy),
            .hasher = Sha256.init(.{}),
        };
    }

    fn database(self: *ObjectWriter) Database {
        return .{
            .sqlite_db = self.sqlite_db,
            .storage_schema = self.storage_schema,
            .allow_active_transactions = self.allow_active_transactions,
        };
    }

    /// Report the writer's retained descriptor capacities for diagnostics.
    /// The arrays remain owned by the writer and are not copied.
    pub fn descriptorMetrics(self: *const ObjectWriter) DescriptorMetrics {
        const chunker_buffer_capacity = switch (self.chunker) {
            .fastcdc => |chunker| chunker.buffer.capacity,
            .fixed_1m => |chunker| chunker.buffer.capacity,
        };
        return .{
            .chunks_len = self.chunks.items.len,
            .chunks_capacity = self.chunks.capacity,
            .seen_chunks_len = self.seen_chunks.items.len,
            .seen_chunks_capacity = self.seen_chunks.capacity,
            .chunker_buffer_capacity = chunker_buffer_capacity,
        };
    }

    /// Append bytes to the streamed object.
    ///
    /// Empty writes are no-ops. Non-empty writes may be split into several
    /// FastCDC chunks internally. Single-file writers reject active caller
    /// transactions; bound object-store writers may join them through the
    /// attached object-store schema.
    pub fn write(self: *ObjectWriter, bytes: []const u8) Error!void {
        if (self.closed) return error.ObjectWriterClosed;
        if (self.chunker.isFinished()) return error.ObjectWriterClosed;
        try rejectActiveTransaction(self.sqlite_db, self.allow_active_transactions);
        if (bytes.len == 0) return;

        var offset: usize = 0;
        while (offset < bytes.len) {
            try self.bufferReadyChunks();

            const accepted = try self.chunker.write(self.allocator, bytes[offset..]);
            if (accepted == 0) {
                try self.bufferReadyChunks();
                continue;
            }

            try self.addSize(accepted);
            self.hasher.update(bytes[offset .. offset + accepted]);
            offset += accepted;
        }

        try self.bufferReadyChunks();
    }

    /// Finish the stream and return the object's content id.
    ///
    /// The final object id is SHA-256 of all bytes written. If the same valid
    /// object already exists, `finish` returns that id successfully, matching
    /// `Database.putObject`. After `finish`, all writer operations return
    /// `error.ObjectWriterClosed`; call `deinit` to free writer-owned buffers.
    pub fn finish(self: *ObjectWriter) Error!ObjectId {
        if (self.closed) return error.ObjectWriterClosed;
        try rejectActiveTransaction(self.sqlite_db, self.allow_active_transactions);

        self.chunker.finish();
        // The final chunks commit before assembly, so a failed assembly can be
        // retried without re-sending bytes.
        try self.bufferReadyChunks();
        try self.commitPendingChunks();
        var db = self.database();

        var final_hasher = self.hasher;
        var id: ObjectId = undefined;
        final_hasher.final(&id);

        // After a successful assembly the new manifest references every chunk
        // this writer stored, so loose-chunk cleanup is only needed when an
        // existing object (possibly chunked under another policy) wins.
        db.assembleWriterObject(self, id) catch |err| switch (err) {
            error.ObjectAlreadyExists => {
                try self.ensureExistingObjectIsValid(id);
                try self.deleteUnreferencedSeenChunks();
            },
            else => return err,
        };

        self.closed = true;
        return id;
    }

    /// Cancel an unfinished writer and remove unreferenced chunks it stored.
    ///
    /// Chunks already referenced by completed objects are preserved. After
    /// cancellation, all writer operations return `error.ObjectWriterClosed`.
    pub fn cancel(self: *ObjectWriter) Error!void {
        if (self.closed) return error.ObjectWriterClosed;
        try rejectActiveTransaction(self.sqlite_db, self.allow_active_transactions);

        self.dropPendingChunks();
        try self.deleteUnreferencedSeenChunks();
        self.closed = true;
    }

    /// Free writer-owned buffers.
    ///
    /// If the writer has not been finished or cancelled, `deinit` attempts to
    /// cancel it first and deliberately ignores cleanup errors.
    pub fn deinit(self: *ObjectWriter) void {
        if (!self.closed) {
            self.cancel() catch {};
        }
        self.dropPendingChunks();
        self.pending.deinit(self.allocator);
        for (self.slabs.items) |slab| self.allocator.free(slab);
        self.slabs.deinit(self.allocator);
        self.allocator.free(self.encode_buffer);
        self.encode_buffer = &.{};
        self.chunker.deinit(self.allocator);
        self.chunks.deinit(self.allocator);
        self.seen_chunks.deinit(self.allocator);
    }

    /// Chunk inserts for one commit of pending chunks. The transaction scope
    /// and insert statement are opened by the first stored chunk.
    const ChunkBatch = struct {
        scope: ?ObjectMutationScope = null,
        insert: ?sqlite.Statement = null,
        seen_chunks_len: usize,
    };

    fn beginChunkBatch(self: *ObjectWriter) ChunkBatch {
        return .{ .seen_chunks_len = self.seen_chunks.items.len };
    }

    fn chunkBatchInsert(self: *ObjectWriter, batch: *ChunkBatch) Error!*sqlite.Statement {
        if (batch.insert) |*stmt| return stmt;
        if (batch.scope == null) {
            batch.scope = try beginObjectMutation(self.sqlite_db, self.storage_schema);
            try self.checkGuard();
        }
        batch.insert = try prepareSchemaSql(self.sqlite_db,
            \\insert into {s}_zova_chunks (chunk_hash, size_bytes, data, encoding)
            \\values (?, ?, ?, ?)
            \\on conflict(chunk_hash) do nothing
        , .{self.storage_schema.prefix()});
        return &batch.insert.?;
    }

    fn commitChunkBatch(self: *ObjectWriter, batch: *ChunkBatch) Error!void {
        if (batch.insert) |*stmt| stmt.deinit();
        batch.insert = null;
        if (batch.scope) |scope| {
            try finishObjectMutation(self.sqlite_db, scope);
            batch.scope = null;
        }
    }

    /// Roll back a failed batch. Chunks it inserted are gone, so the writer
    /// no longer owns them for cleanup.
    fn abortChunkBatch(self: *ObjectWriter, batch: *ChunkBatch) void {
        if (batch.insert) |*stmt| stmt.deinit();
        batch.insert = null;
        if (batch.scope) |scope| {
            rollbackObjectMutation(self.sqlite_db, scope);
            batch.scope = null;
            self.seen_chunks.shrinkRetainingCapacity(batch.seen_chunks_len);
        }
    }

    /// Hash and copy every ready chunk out of the chunker, committing the
    /// pending chunks whenever they reach the commit threshold.
    fn bufferReadyChunks(self: *ObjectWriter) Error!void {
        while (self.chunker.next()) |chunk| {
            std.debug.assert(chunk.bytes.len > 0);
            std.debug.assert(chunk.bytes.len <= self.policy.maxSize());

            try self.pending.ensureUnusedCapacity(self.allocator, 1);
            try self.chunks.ensureUnusedCapacity(self.allocator, 1);
            const hash = objectChunkId(chunk.bytes);
            const bytes = try self.copyIntoSlab(chunk.bytes);
            self.pending.appendAssumeCapacity(.{ .hash = hash, .bytes = bytes });
            self.pending_bytes += bytes.len;
            self.chunks.appendAssumeCapacity(.{
                .index = @intCast(self.chunks.items.len),
                .hash = hash,
                .offset = @intCast(chunk.offset),
                .size_bytes = @intCast(chunk.bytes.len),
            });
            self.chunker.consume(self.allocator, chunk.bytes.len);

            if (self.pending_bytes >= writer_commit_threshold_bytes) try self.commitPendingChunks();
        }
    }

    /// Store every pending chunk in one transaction scope. Pending chunks are
    /// dropped whether or not the commit succeeds; after a failure their
    /// descriptors stay in `chunks`, so `finish` reports them missing.
    fn commitPendingChunks(self: *ObjectWriter) Error!void {
        defer self.dropPendingChunks();
        var batch = self.beginChunkBatch();
        errdefer self.abortChunkBatch(&batch);
        for (self.pending.items) |chunk| try self.storeChunk(&batch, chunk);
        try self.commitChunkBatch(&batch);
    }

    /// Copy one chunk into the current slab, moving to the next slab (and
    /// allocating it the first time) when the chunk does not fit. A slab holds
    /// four maximum-size chunks, so no allocation exceeds that.
    fn copyIntoSlab(self: *ObjectWriter, bytes: []const u8) Error![]const u8 {
        const slab_size = self.policy.maxSize() * 4;
        std.debug.assert(bytes.len <= slab_size);
        if (self.slab_index < self.slabs.items.len and slab_size - self.slab_used < bytes.len) {
            self.slab_index += 1;
            self.slab_used = 0;
        }
        if (self.slab_index == self.slabs.items.len) {
            try self.slabs.ensureUnusedCapacity(self.allocator, 1);
            self.slabs.appendAssumeCapacity(try self.allocator.alloc(u8, slab_size));
        }
        const dest = self.slabs.items[self.slab_index][self.slab_used..][0..bytes.len];
        @memcpy(dest, bytes);
        self.slab_used += bytes.len;
        return dest;
    }

    fn dropPendingChunks(self: *ObjectWriter) void {
        self.pending.clearRetainingCapacity();
        self.pending_bytes = 0;
        self.slab_index = 0;
        self.slab_used = 0;
    }

    fn storeChunk(self: *ObjectWriter, batch: *ChunkBatch, chunk: PendingChunk) Error!void {
        const hash = chunk.hash;
        if (self.compression != .none and self.encode_buffer.len == 0) {
            self.encode_buffer = try self.allocator.alloc(u8, self.policy.maxSize());
        }
        const stored = encodeChunk(self.compression, chunk.bytes, self.encode_buffer);
        const insert = try self.chunkBatchInsert(batch);
        try insert.bindBlob(1, &hash);
        try insert.bindInt64(2, try usizeToSqliteI64(chunk.bytes.len));
        try insert.bindBlob(3, stored.data);
        try insert.bindInt64(4, stored.encoding.column());
        try insert.expectDone();
        try insert.reset();
        try insert.clearBindings();

        if (self.sqlite_db.changes() > 0) {
            // Only chunks this writer inserted are its to clean up. A chunk
            // repeated later in the stream conflicts with this row, so each
            // hash is recorded once.
            try self.seen_chunks.append(self.allocator, hash);
        } else {
            // The object will reference a chunk stored earlier; verify it
            // before trusting it at `finish`.
            var db = self.database();
            var existing = try db.getObjectChunkWithPolicy(self.allocator, hash, self.policy);
            existing.deinit(self.allocator);
        }
    }

    /// Delete the writer's unreferenced chunks in one object mutation, as
    /// `deleteObject` does. A transaction per chunk made cleaning up a large
    /// write take minutes where each commit is slow, such as browser OPFS.
    fn deleteUnreferencedSeenChunks(self: *ObjectWriter) Error!void {
        if (self.seen_chunks.items.len == 0) return;
        const scope = try beginObjectMutation(self.sqlite_db, self.storage_schema);
        var committed = false;
        errdefer if (!committed) rollbackObjectMutation(self.sqlite_db, scope);
        try self.checkGuard();

        try deleteUnreferencedCandidateChunks(self.sqlite_db, self.storage_schema, self.seen_chunks.items);

        try finishObjectMutation(self.sqlite_db, scope);
        committed = true;
    }

    fn ensureExistingObjectIsValid(self: *ObjectWriter, id: ObjectId) Error!void {
        var db = self.database();
        var manifest = db.objectManifest(self.allocator, id) catch |err| switch (err) {
            error.ObjectNotFound, error.ObjectCorrupt => return error.ObjectCorrupt,
            else => return err,
        };
        defer manifest.deinit(self.allocator);

        const existing_policy = policyFromVersion(manifest.chunker) orelse return error.ObjectCorrupt;

        var hasher = Sha256.init(.{});
        var total_size: u64 = 0;
        for (manifest.chunks) |chunk| {
            var chunk_data = db.getObjectChunkWithPolicy(self.allocator, chunk.hash, existing_policy) catch |err| switch (err) {
                error.ObjectChunkNotFound, error.ObjectCorrupt => return error.ObjectCorrupt,
                else => return err,
            };

            if (@as(u64, @intCast(chunk_data.bytes.len)) != chunk.size_bytes) {
                chunk_data.deinit(self.allocator);
                return error.ObjectCorrupt;
            }

            hasher.update(chunk_data.bytes);
            total_size += chunk.size_bytes;
            chunk_data.deinit(self.allocator);
        }

        if (total_size != manifest.size_bytes) return error.ObjectCorrupt;

        var digest: ObjectId = undefined;
        hasher.final(&digest);
        if (!std.mem.eql(u8, &digest, &id)) return error.ObjectCorrupt;
    }

    fn addSize(self: *ObjectWriter, len: usize) Error!void {
        const amount: u64 = @intCast(len);
        const max_size: u64 = @intCast(std.math.maxInt(i64));
        if (amount > max_size - self.size_bytes) return error.ObjectTooLarge;
        self.size_bytes += amount;
    }
};

pub const Database = struct {
    sqlite_db: *sqlite.Database,
    storage_schema: StorageSchema = .main,
    /// Whether the streaming `ObjectWriter` may run inside a caller-owned
    /// transaction. Synchronous object mutations always join a caller
    /// transaction through an internal savepoint; only the writer keeps this
    /// restriction, because it holds no transaction across `write` calls.
    allow_active_transactions: bool = false,
    /// Connection-owned cache, null when no owner supplied one. See
    /// `statement_cache` for the reuse and invalidation contract.
    statement_cache: ?*statement_cache.Cache = null,
    /// Compression for chunks written through this handle.
    compression: ObjectCompression = .none,
    /// True when `_zova_chunks` predates format 14 and has no `encoding`
    /// column. Set only for read-only logical inspection of migratable
    /// sources; every chunk in such a table is raw.
    raw_chunk_table: bool = false,

    /// Construct an object-layer handle over an explicitly prepared schema.
    ///
    /// This is intentionally not re-exported by the package facade. It lets
    /// focused storage tests construct an object-layer handle directly.
    pub fn initForPrototype(
        sqlite_db: *sqlite.Database,
        storage_schema: StorageSchema,
    ) Database {
        return .{
            .sqlite_db = sqlite_db,
            .storage_schema = storage_schema,
        };
    }

    fn prepareSchema(self: *Database, comptime sql_format: []const u8, args: anytype) Error!sqlite.Statement {
        return prepareSchemaSql(self.sqlite_db, sql_format, args);
    }

    /// Prepare a query that selects `c.encoding`, adapting it to a
    /// pre-format-14 chunk table when needed.
    fn prepareChunkRead(self: *Database, comptime sql_format: []const u8, args: anytype) Error!sqlite.Statement {
        if (self.raw_chunk_table) return prepareSchemaSql(self.sqlite_db, rawChunkTableSql(sql_format), args);
        return prepareSchemaSql(self.sqlite_db, sql_format, args);
    }

    /// Cached counterpart of `prepareChunkRead`. Adapted statements bypass
    /// the cache so they never share a tag with the format-14 text.
    fn acquireChunkRead(self: *Database, comptime tag: statement_cache.Tag, comptime sql: []const u8) Error!statement_cache.Lease {
        if (self.raw_chunk_table) return statement_cache.acquire(null, self.sqlite_db, tag, self.storage_schema.slot, rawChunkTableSql(sql), self.storage_schema.prefix());
        return self.acquire(tag, sql);
    }

    /// Check out the shared cached statement for `tag`, preparing `sql` when
    /// no idle statement is available.
    fn acquire(self: *Database, comptime tag: statement_cache.Tag, comptime sql: []const u8) Error!statement_cache.Lease {
        return statement_cache.acquire(
            self.statement_cache,
            self.sqlite_db,
            tag,
            self.storage_schema.slot,
            sql,
            self.storage_schema.prefix(),
        );
    }

    /// Create an incremental object writer for this database connection.
    ///
    /// The writer streams bytes through FastCDC-v1, stores verified loose
    /// chunks as they are emitted, and assembles the final content-addressed
    /// object on `ObjectWriter.finish`. Unlike the synchronous object
    /// mutations, writer operations reject active caller-owned transactions on
    /// the main store: the writer holds no transaction across `write` calls, so
    /// joining one would leave its loose chunks outside the caller's atomic
    /// scope. The Zova facade allows the writer inside caller transactions only
    /// for attached bound object stores.
    pub fn objectWriter(self: *Database, allocator: std.mem.Allocator) Error!ObjectWriter {
        try rejectActiveTransaction(self.sqlite_db, self.allow_active_transactions);
        return ObjectWriter.init(self.sqlite_db, self.storage_schema, self.allow_active_transactions, allocator, .fastcdc, self.compression);
    }

    /// Open a seekable, verified reader over one object. See
    /// `ObjectSeekableReader`; the reader pins no snapshot between calls.
    pub fn objectSeekableReader(self: *Database, allocator: std.mem.Allocator, id: ObjectId) Error!ObjectSeekableReader {
        const metadata = try loadObjectMetadata(self.statement_cache, self.sqlite_db, self.storage_schema, id);
        return .{
            .db = self.*,
            .allocator = allocator,
            .id = id,
            .size_bytes = try sqliteI64ToU64(metadata.size_bytes),
        };
    }

    /// Open a sequential reader over one object and pin its SQLite snapshot.
    /// The reader keeps one manifest statement active until EOF or `deinit`.
    pub fn objectReader(self: *Database, id: ObjectId) Error!ObjectReader {
        const metadata = try loadObjectMetadata(self.statement_cache, self.sqlite_db, self.storage_schema, id);
        const size_bytes = try sqliteI64ToU64(metadata.size_bytes);
        const chunk_count = try sqliteI64ToU64(metadata.chunk_count);
        var manifest = try self.prepareChunkRead(
            \\select /* zova_trace:object_reader_manifest */ oc.chunk_index, oc.chunk_hash, oc.offset, oc.size_bytes, c.rowid, c.encoding
            \\from {s}_zova_object_chunks oc
            \\left join {s}_zova_chunks c on c.chunk_hash = oc.chunk_hash
            \\where oc.object_id = ?
            \\order by oc.chunk_index asc
        , .{ self.storage_schema.prefix(), self.storage_schema.prefix() });
        // Once the reader owns the statement, only `reader.deinit` may
        // finalize it.
        manifest.bindBlob(1, &id) catch |err| {
            manifest.deinit();
            return err;
        };

        var reader = ObjectReader{
            .sqlite_db = self.sqlite_db,
            .storage_schema = self.storage_schema,
            .id = id,
            .size_bytes = size_bytes,
            .chunk_count = chunk_count,
            .policy = metadata.policy,
            .manifest = manifest,
        };
        errdefer reader.deinit();
        try reader.loadNextChunk();
        return reader;
    }

    /// Create an object writer for an explicitly selected internal profile.
    ///
    /// The package facade exposes this through the public storage profile.
    pub fn objectWriterWithOptions(self: *Database, allocator: std.mem.Allocator, options: ObjectPutOptions) Error!ObjectWriter {
        try rejectActiveTransaction(self.sqlite_db, self.allow_active_transactions);
        return ObjectWriter.init(
            self.sqlite_db,
            self.storage_schema,
            self.allow_active_transactions,
            allocator,
            ChunkingPolicy.fromProfile(options.profile),
            self.compression,
        );
    }

    /// Store raw bytes as a content-addressed Zova object.
    ///
    /// The returned id is the SHA-256 digest of the full byte slice. The write
    /// is operation-atomic: it owns a `begin immediate` transaction when no
    /// caller transaction is active, and otherwise joins the caller transaction
    /// through an internal savepoint without committing it. The Zova facade
    /// enables the same savepoint participation for attached bound object
    /// stores.
    pub fn putObject(self: *Database, bytes: []const u8) Error!ObjectId {
        return self.putObjectWithOptions(bytes, .{ .profile = .deduplication });
    }

    /// Store bytes using an explicitly selected internal chunking profile.
    ///
    /// Existing callers continue to use `putObject` and FastCDC-v1 unless
    /// they explicitly select the streaming profile.
    pub fn putObjectWithOptions(self: *Database, bytes: []const u8, options: ObjectPutOptions) Error!ObjectId {
        const policy = ChunkingPolicy.fromProfile(options.profile);
        const id = objectId(bytes);
        const size_bytes = try usizeToSqliteI64(bytes.len);

        const scope = try beginObjectMutation(self.sqlite_db, self.storage_schema);
        var committed = false;
        errdefer if (!committed) rollbackObjectMutation(self.sqlite_db, scope);

        if (try objectRowExists(self.statement_cache, self.sqlite_db, self.storage_schema, id)) {
            // Loading metadata validates the stored representation identifier;
            // the existing object remains authoritative and is never repacked
            // to satisfy the newly requested policy.
            _ = try loadObjectMetadata(self.statement_cache, self.sqlite_db, self.storage_schema, id);
            try finishObjectMutation(self.sqlite_db, scope);
            committed = true;
            return id;
        }

        // Existing objects need only their whole-object hash and stored metadata;
        // do not scan their bytes again to derive an unused chunk count.
        const chunk_count = try usizeToSqliteI64(countObjectChunks(policy, bytes));
        try insertObjectRow(self.sqlite_db, self.storage_schema, id, size_bytes, chunk_count, policy);

        var inserts = try ObjectInsertStatements.init(self.sqlite_db, self.storage_schema, self.compression);
        defer inserts.deinit();

        var offset: usize = 0;
        var chunk_index: i64 = 0;
        while (offset < bytes.len) {
            const chunk_len = policy.cut(bytes[offset..]);
            const chunk = bytes[offset .. offset + chunk_len];
            const chunk_hash = objectId(chunk);
            try inserts.insertChunk(chunk_hash, chunk);
            try inserts.insertManifest(
                id,
                chunk_index,
                chunk_hash,
                try usizeToSqliteI64(offset),
                try usizeToSqliteI64(chunk_len),
            );
            offset += chunk_len;
            chunk_index += 1;
        }

        try finishObjectMutation(self.sqlite_db, scope);
        committed = true;
        return id;
    }

    /// Load and verify an object by id.
    ///
    /// The returned object owns an allocated byte buffer. Missing ids return
    /// `error.ObjectNotFound`. Broken private object rows return
    /// `error.ObjectCorrupt` rather than being repaired.
    pub fn getObject(self: *Database, allocator: std.mem.Allocator, id: ObjectId) Error!Object {
        const metadata = try loadObjectMetadata(self.statement_cache, self.sqlite_db, self.storage_schema, id);
        const size = try sqliteI64ToUsize(metadata.size_bytes);
        const chunk_count = try sqliteI64ToUsize(metadata.chunk_count);
        var bytes = try allocator.alloc(u8, size);
        errdefer allocator.free(bytes);

        if (chunk_count == 0) {
            if (size != 0) return error.ObjectCorrupt;
            if (!std.mem.eql(u8, &objectId(bytes), &id)) return error.ObjectCorrupt;
            return .{ .id = id, .bytes = bytes };
        }

        var manifest = try self.prepareChunkRead(
            \\select oc.chunk_index, oc.chunk_hash, oc.offset, oc.size_bytes, c.data, c.encoding
            \\from {s}_zova_object_chunks oc
            \\left join {s}_zova_chunks c on c.chunk_hash = oc.chunk_hash
            \\where oc.object_id = ?
            \\order by oc.chunk_index asc
        , .{ self.storage_schema.prefix(), self.storage_schema.prefix() });
        defer manifest.deinit();

        try manifest.bindBlob(1, &id);

        var expected_index: i64 = 0;
        var expected_offset: usize = 0;
        while ((try manifest.step()) == .row) {
            if (manifest.columnInt64(0) != expected_index) return error.ObjectCorrupt;

            const chunk_hash = manifest.columnBlob(1);
            if (chunk_hash.len != @sizeOf(ObjectId)) return error.ObjectCorrupt;

            const offset = try sqliteI64ToUsize(manifest.columnInt64(2));
            const chunk_size = try sqliteI64ToUsize(manifest.columnInt64(3));
            if (offset != expected_offset) return error.ObjectCorrupt;
            if (chunk_size == 0 or chunk_size > metadata.policy.maxSize()) return error.ObjectCorrupt;
            if (metadata.policy == .fixed_1m and expected_index + 1 < chunk_count and chunk_size != fixed_chunks.chunk_size) {
                return error.ObjectCorrupt;
            }
            if (offset > bytes.len or chunk_size > bytes.len - offset) return error.ObjectCorrupt;
            if (manifest.columnType(4) == .null) return error.ObjectCorrupt;

            // Chunk bytes are not hashed one by one: the whole-object hash
            // below covers every returned byte.
            const encoding = try ChunkEncoding.fromColumn(manifest.columnInt64(5));
            try decodeChunk(encoding, manifest.columnBlob(4), bytes[offset .. offset + chunk_size]);
            expected_offset += chunk_size;
            expected_index += 1;
        }

        if (expected_index != @as(i64, @intCast(chunk_count))) return error.ObjectCorrupt;
        if (expected_offset != bytes.len) return error.ObjectCorrupt;
        if (metadata.policy == .fixed_1m and chunk_count != (bytes.len + fixed_chunks.chunk_size - 1) / fixed_chunks.chunk_size) {
            return error.ObjectCorrupt;
        }
        if (!std.mem.eql(u8, &objectId(bytes), &id)) return error.ObjectCorrupt;

        return .{ .id = id, .bytes = bytes };
    }

    /// Read a byte range from a logical object into a caller-provided buffer.
    ///
    /// This is the v0.6 object serving path: it avoids object-sized
    /// allocation and reads only the chunks that overlap the requested range.
    /// Partial reads verify every touched chunk by SHA-256 before copying its
    /// bytes. A read of the whole object verifies the full-object SHA-256
    /// instead, which covers every returned byte; on `error.ObjectCorrupt`
    /// the buffer contents are unspecified. `offset` is a 0-based byte offset
    /// in the full object. Offsets past the end return
    /// `error.ObjectRangeInvalid`; offsets at the end return `0`.
    pub fn readObjectRange(self: *Database, id: ObjectId, offset: u64, buffer: []u8) Error!usize {
        const metadata = try loadObjectMetadata(self.statement_cache, self.sqlite_db, self.storage_schema, id);
        const size = try sqliteI64ToU64(metadata.size_bytes);
        const chunk_count = try sqliteI64ToU64(metadata.chunk_count);

        const max_chunk_count = switch (metadata.policy) {
            .fastcdc => size,
            .fixed_1m => fixed_chunks.countForSize(size),
        };
        if ((size != 0 and chunk_count == 0) or chunk_count > max_chunk_count) return error.ObjectCorrupt;

        if (offset > size) return error.ObjectRangeInvalid;

        const available = size - offset;
        const read_len_u64 = @min(available, @as(u64, @intCast(buffer.len)));
        if (read_len_u64 == 0) return 0;

        if (chunk_count == 0) {
            if (size != 0) return error.ObjectCorrupt;
            if (!std.mem.eql(u8, &objectId(""), &id)) return error.ObjectCorrupt;
            return 0;
        }

        const read_end = offset + read_len_u64;
        const full_read = offset == 0 and read_len_u64 == size;
        if (full_read) try validateObjectManifestShape(self.sqlite_db, self.storage_schema, id, size, chunk_count, metadata.policy);

        var chunks = if (metadata.policy == .fixed_1m)
            try self.acquireChunkRead(.object_range_fixed, object_range_by_index_sql)
        else
            try self.acquireChunkRead(.object_range_fastcdc,
                \\select /* zova_trace:object_range */ oc.chunk_index, oc.chunk_hash, oc.offset, oc.size_bytes, c.rowid, c.encoding
                \\from {s}_zova_object_chunks oc
                \\left join {s}_zova_chunks c on c.chunk_hash = oc.chunk_hash
                \\where oc.object_id = ?
                \\  and oc.chunk_index >= ?
                \\order by oc.chunk_index asc
            );
        defer chunks.release();
        const chunk_stmt = &chunks.statement;

        try chunk_stmt.bindBlob(1, &id);
        if (metadata.policy == .fixed_1m) {
            const first_index = offset / fixed_chunks.chunk_size;
            const last_index = (read_end - 1) / fixed_chunks.chunk_size;
            try chunk_stmt.bindInt64(2, try u64ToSqliteI64(first_index));
            try chunk_stmt.bindInt64(3, try u64ToSqliteI64(last_index));
        } else {
            const first_index = if (offset == 0) 0 else try self.seekFastcdcChunk(id, offset, chunk_count);
            try chunk_stmt.bindInt64(2, try u64ToSqliteI64(first_index));
        }

        var scratch: [64 * 1024]u8 = undefined;
        var copied: usize = 0;
        const read_len: usize = @intCast(read_len_u64);
        // FastCDC rows are selected from the seek result onward, so their
        // positions are checked here: the first row must contain `offset` and
        // each later row must start where the previous one ended.
        var next_fastcdc: ?struct { index: u64, offset: u64 } = null;
        while (copied < read_len and (try chunk_stmt.step()) == .row) {
            const raw_index = chunk_stmt.columnInt64(0);
            if (raw_index < 0) return error.ObjectCorrupt;
            const chunk_index: u64 = @intCast(raw_index);

            const raw_hash = chunk_stmt.columnBlob(1);
            if (raw_hash.len != @sizeOf(ObjectChunkId)) return error.ObjectCorrupt;
            var expected_hash: ObjectChunkId = undefined;
            @memcpy(&expected_hash, raw_hash);

            const chunk_offset = try sqliteI64ToU64(chunk_stmt.columnInt64(2));
            const chunk_size = try sqliteI64ToU64(chunk_stmt.columnInt64(3));
            if (chunk_size == 0 or chunk_size > metadata.policy.maxSize()) return error.ObjectCorrupt;
            if (metadata.policy == .fixed_1m) {
                if (chunk_index > std.math.maxInt(u64) / @as(u64, fixed_chunks.chunk_size)) return error.ObjectCorrupt;
                if (chunk_offset != chunk_index * fixed_chunks.chunk_size) return error.ObjectCorrupt;
                if (chunk_index + 1 < chunk_count and chunk_size != fixed_chunks.chunk_size) return error.ObjectCorrupt;
            }
            if (chunk_offset > size or chunk_size > size - chunk_offset) return error.ObjectCorrupt;
            if (metadata.policy == .fastcdc) {
                if (next_fastcdc) |next| {
                    if (chunk_index != next.index or chunk_offset != next.offset) return error.ObjectCorrupt;
                } else if (chunk_offset > offset or offset - chunk_offset >= chunk_size) {
                    return error.ObjectCorrupt;
                }
                next_fastcdc = .{ .index = chunk_index + 1, .offset = chunk_offset + chunk_size };
            }

            if (chunk_stmt.columnType(4) == .null) return error.ObjectCorrupt;
            const rowid = chunk_stmt.columnInt64(4);
            if (rowid <= 0) return error.ObjectCorrupt;
            if (try ChunkEncoding.fromColumn(chunk_stmt.columnInt64(5)) != .raw) {
                copied += try self.copyEncodedRangeChunk(rowid, &scratch, expected_hash, chunk_offset, chunk_size, offset, buffer[0..read_len], full_read);
                continue;
            }
            const chunk_copied = blk: {
                var blob = try sqlite.Blob.open(
                    self.sqlite_db,
                    self.storage_schema.sqliteName(),
                    "_zova_chunks",
                    "data",
                    rowid,
                );
                testRangeBlobOpened();
                defer {
                    blob.deinit();
                    testRangeBlobClosed();
                }
                if (try blob.bytes() != chunk_size) return error.ObjectCorrupt;

                if (full_read) {
                    // The manifest shape was validated above, so every chunk
                    // lies inside the buffer; the whole-object hash below
                    // verifies the bytes.
                    const dest_start: usize = @intCast(chunk_offset);
                    const dest_len: usize = @intCast(chunk_size);
                    try blob.read(buffer[dest_start .. dest_start + dest_len], 0);
                    break :blk dest_len;
                }

                var hasher = Sha256.init(.{});
                var chunk_read: u64 = 0;
                var chunk_copied: usize = 0;
                while (chunk_read < chunk_size) {
                    const remaining = chunk_size - chunk_read;
                    const read_size: usize = @intCast(@min(remaining, @as(u64, scratch.len)));
                    try blob.read(scratch[0..read_size], chunk_read);
                    hasher.update(scratch[0..read_size]);

                    const part_start = chunk_offset + chunk_read;
                    const part_end = part_start + read_size;
                    const copy_start = @max(offset, part_start);
                    const copy_end = @min(read_end, part_end);
                    if (copy_start < copy_end) {
                        const src_start: usize = @intCast(copy_start - part_start);
                        const dest_start: usize = @intCast(copy_start - offset);
                        const copy_len: usize = @intCast(copy_end - copy_start);
                        @memcpy(buffer[dest_start .. dest_start + copy_len], scratch[src_start .. src_start + copy_len]);
                        chunk_copied += copy_len;
                    }
                    chunk_read += read_size;
                }

                var actual_chunk_hash: ObjectChunkId = undefined;
                hasher.final(&actual_chunk_hash);
                if (!std.mem.eql(u8, &actual_chunk_hash, &expected_hash)) return error.ObjectCorrupt;
                break :blk chunk_copied;
            };
            copied += chunk_copied;
        }

        if (copied != read_len) return error.ObjectCorrupt;
        if (full_read and !std.mem.eql(u8, &objectId(buffer[0..copied]), &id)) {
            return error.ObjectCorrupt;
        }

        return copied;
    }

    /// Decode one encoded chunk for `readObjectRange` and copy its part of
    /// `[offset, offset + out.len)` into `out`. A full read decodes straight
    /// into place and leaves verification to the whole-object hash; a partial
    /// read decodes the whole chunk and checks its hash before copying.
    fn copyEncodedRangeChunk(
        self: *Database,
        rowid: i64,
        scratch: []u8,
        expected_hash: ObjectChunkId,
        chunk_offset: u64,
        chunk_size: u64,
        offset: u64,
        out: []u8,
        full_read: bool,
    ) Error!usize {
        const len: usize = @intCast(chunk_size);
        if (full_read) {
            const start: usize = @intCast(chunk_offset);
            try readEncodedChunkBlob(self.sqlite_db, self.storage_schema, rowid, scratch, out[start..][0..len]);
            return len;
        }

        const plain = try scratch_allocator.alloc(u8, len);
        defer scratch_allocator.free(plain);
        try readEncodedChunkBlob(self.sqlite_db, self.storage_schema, rowid, scratch, plain);
        if (!std.mem.eql(u8, &objectChunkId(plain), &expected_hash)) return error.ObjectCorrupt;

        const copy_start = @max(offset, chunk_offset);
        const copy_end = @min(offset + out.len, chunk_offset + chunk_size);
        if (copy_start >= copy_end) return 0;
        const copy_len: usize = @intCast(copy_end - copy_start);
        const src_start: usize = @intCast(copy_start - chunk_offset);
        const dest_start: usize = @intCast(copy_start - offset);
        @memcpy(out[dest_start..][0..copy_len], plain[src_start..][0..copy_len]);
        return copy_len;
    }

    /// Return the index of the FastCDC chunk that contains byte `offset`.
    ///
    /// Manifest offsets increase with `chunk_index` (each chunk starts where
    /// the previous one ended), so a binary search over primary-key point
    /// lookups finds the chunk in about log2(chunk_count) steps instead of
    /// scanning the object's manifest. A manifest that breaks the invariant
    /// can steer the search to a wrong row; `readObjectRange` then rejects
    /// that row's position.
    fn seekFastcdcChunk(self: *Database, id: ObjectId, offset: u64, chunk_count: u64) Error!u64 {
        std.debug.assert(chunk_count > 0);
        var lease = try self.acquire(.object_chunk_seek,
            \\select /* zova_trace:object_chunk_seek */ offset
            \\from {s}_zova_object_chunks
            \\where object_id = ? and chunk_index = ?
        );
        defer lease.release();
        const stmt = &lease.statement;
        try stmt.bindBlob(1, &id);

        // Invariant: the answer lies in [low, high].
        var low: u64 = 0;
        var high: u64 = chunk_count - 1;
        while (low < high) {
            const mid = low + (high - low + 1) / 2;
            try stmt.bindInt64(2, try u64ToSqliteI64(mid));
            const mid_offset = switch (try stmt.step()) {
                .done => return error.ObjectCorrupt,
                .row => try sqliteI64ToU64(stmt.columnInt64(0)),
            };
            try stmt.reset();
            if (mid_offset <= offset) low = mid else high = mid - 1;
        }
        return low;
    }

    /// Return the public manifest for one object.
    ///
    /// The manifest validates object/chunk ordering, offsets, sizes, and chunk
    /// row presence. It does not hash every chunk byte; use `getObjectChunk`
    /// or `getObject` when byte-level verification is required.
    pub fn objectManifest(
        self: *Database,
        allocator: std.mem.Allocator,
        id: ObjectId,
    ) Error!ObjectManifest {
        const metadata = try loadObjectMetadata(self.statement_cache, self.sqlite_db, self.storage_schema, id);
        const size = try sqliteI64ToU64(metadata.size_bytes);
        const chunk_count = try sqliteI64ToU64(metadata.chunk_count);

        if (chunk_count == 0) {
            if (size != 0) return error.ObjectCorrupt;
            if (!std.mem.eql(u8, &objectId(""), &id)) return error.ObjectCorrupt;
            return .{
                .object_id = id,
                .size_bytes = 0,
                .chunk_count = 0,
                .chunker = metadata.policy.version(),
                .chunks = try allocator.alloc(ObjectChunk, 0),
            };
        }

        if (chunk_count > size) return error.ObjectCorrupt;
        if (try countObjectManifestRows(self.sqlite_db, self.storage_schema, id) != chunk_count) return error.ObjectCorrupt;

        const chunk_len = try sqliteI64ToUsize(metadata.chunk_count);
        var chunks = try allocator.alloc(ObjectChunk, chunk_len);
        errdefer allocator.free(chunks);

        var manifest = try self.prepareSchema(
            \\select oc.chunk_index, oc.chunk_hash, oc.offset, oc.size_bytes, c.size_bytes
            \\from {s}_zova_object_chunks oc
            \\left join {s}_zova_chunks c on c.chunk_hash = oc.chunk_hash
            \\where oc.object_id = ?
            \\order by oc.chunk_index asc
        , .{ self.storage_schema.prefix(), self.storage_schema.prefix() });
        defer manifest.deinit();

        try manifest.bindBlob(1, &id);

        var expected_index: u64 = 0;
        var expected_offset: u64 = 0;
        while ((try manifest.step()) == .row) {
            if (expected_index >= chunks.len) return error.ObjectCorrupt;

            const chunk_index = try sqliteI64ToU64(manifest.columnInt64(0));
            if (chunk_index != expected_index) return error.ObjectCorrupt;

            const raw_hash = manifest.columnBlob(1);
            if (raw_hash.len != @sizeOf(ObjectChunkId)) return error.ObjectCorrupt;
            var chunk_hash: ObjectChunkId = undefined;
            @memcpy(&chunk_hash, raw_hash);

            const offset = try sqliteI64ToU64(manifest.columnInt64(2));
            const chunk_size = try sqliteI64ToU64(manifest.columnInt64(3));
            if (offset != expected_offset) return error.ObjectCorrupt;
            if (chunk_size == 0 or chunk_size > metadata.policy.maxSize()) return error.ObjectCorrupt;
            if (offset > size or chunk_size > size - offset) return error.ObjectCorrupt;
            if (manifest.columnType(4) == .null) return error.ObjectCorrupt;

            const stored_chunk_size = try sqliteI64ToU64(manifest.columnInt64(4));
            if (stored_chunk_size != chunk_size) return error.ObjectCorrupt;

            chunks[@intCast(expected_index)] = .{
                .index = chunk_index,
                .hash = chunk_hash,
                .offset = offset,
                .size_bytes = chunk_size,
            };

            expected_offset += chunk_size;
            expected_index += 1;
        }

        if (expected_index != chunk_count) return error.ObjectCorrupt;
        if (expected_offset != size) return error.ObjectCorrupt;
        if (!validateManifestPolicyShape(size, chunks, metadata.policy)) return error.ObjectCorrupt;

        return .{
            .object_id = id,
            .size_bytes = size,
            .chunk_count = chunk_count,
            .chunker = metadata.policy.version(),
            .chunks = chunks,
        };
    }

    /// Return whether a stored object chunk exists by chunk hash.
    pub fn hasObjectChunk(self: *Database, hash: ObjectChunkId) Error!bool {
        var stmt = try self.prepareSchema(
            "select 1 from {s}_zova_chunks where chunk_hash = ? limit 1",
            .{self.storage_schema.prefix()},
        );
        defer stmt.deinit();

        try stmt.bindBlob(1, &hash);
        return switch (try stmt.step()) {
            .row => true,
            .done => false,
        };
    }

    /// Store one verified loose object chunk.
    ///
    /// `expected_hash` must be `objectChunkId(bytes)`. Empty chunks and chunks
    /// larger than FastCDC's maximum chunk size are rejected as
    /// `error.ObjectCorrupt`; hash mismatches return
    /// `error.ObjectChunkHashMismatch`. Existing valid chunks are accepted
    /// idempotently, and existing malformed chunk rows return
    /// `error.ObjectCorrupt` instead of being overwritten.
    ///
    /// This method stores only `_zova_chunks` rows. It does not create objects,
    /// manifests, transfer sessions, or user metadata, and it may run inside a
    /// caller-owned SQLite transaction.
    pub fn putObjectChunk(self: *Database, expected_hash: ObjectChunkId, bytes: []const u8) Error!void {
        return self.putObjectChunkWithPolicy(expected_hash, bytes, .fastcdc);
    }

    /// Store one verified loose chunk for an explicitly selected internal
    /// profile.
    pub fn putObjectChunkWithOptions(
        self: *Database,
        expected_hash: ObjectChunkId,
        bytes: []const u8,
        options: ObjectPutOptions,
    ) Error!void {
        return self.putObjectChunkWithPolicy(expected_hash, bytes, ChunkingPolicy.fromProfile(options.profile));
    }

    fn putObjectChunkWithPolicy(
        self: *Database,
        expected_hash: ObjectChunkId,
        bytes: []const u8,
        policy: ChunkingPolicy,
    ) Error!void {
        if (bytes.len == 0 or bytes.len > policy.maxSize()) return error.ObjectCorrupt;
        const actual_hash = objectChunkId(bytes);
        if (!std.mem.eql(u8, &actual_hash, &expected_hash)) return error.ObjectChunkHashMismatch;

        var existing = self.getObjectChunkWithPolicy(scratch_allocator, expected_hash, policy) catch |err| switch (err) {
            error.ObjectChunkNotFound => {
                try insertChunkRow(self.sqlite_db, self.storage_schema, expected_hash, bytes, self.compression);
                return;
            },
            else => return err,
        };
        existing.deinit(scratch_allocator);
    }

    /// Assemble a complete object from existing verified chunks.
    ///
    /// The supplied `chunks` are a public manifest, not bytes. Every referenced
    /// chunk must already exist in `_zova_chunks`, usually through
    /// `putObjectChunk` or another object. Zova validates manifest shape,
    /// verifies every stored chunk hash, streams the chunk bytes through
    /// SHA-256, and requires the final digest to equal `id` before writing the
    /// object row and manifest rows.
    ///
    /// Assembly owns a `begin immediate` transaction when no caller
    /// transaction is active and otherwise joins the caller transaction through
    /// an internal savepoint without committing it. Existing valid objects
    /// return `error.ObjectAlreadyExists`; invalid caller manifests return
    /// `error.ObjectManifestInvalid`.
    pub fn assembleObjectFromChunks(
        self: *Database,
        id: ObjectId,
        size_bytes: u64,
        chunks: []const ObjectChunk,
    ) Error!void {
        return self.assembleObjectFromChunksWithPolicy(id, size_bytes, chunks, .fastcdc);
    }

    /// Assemble an object using an explicitly selected internal profile.
    /// Fixed manifests are accepted only by an explicitly prepared prototype
    /// schema; the ordinary assembly path remains FastCDC-only.
    pub fn assembleObjectFromChunksWithOptions(
        self: *Database,
        id: ObjectId,
        size_bytes: u64,
        chunks: []const ObjectChunk,
        options: ObjectPutOptions,
    ) Error!void {
        return self.assembleObjectFromChunksWithPolicy(
            id,
            size_bytes,
            chunks,
            ChunkingPolicy.fromProfile(options.profile),
        );
    }

    fn assembleObjectFromChunksWithPolicy(
        self: *Database,
        id: ObjectId,
        size_bytes: u64,
        chunks: []const ObjectChunk,
        policy: ChunkingPolicy,
    ) Error!void {
        const scope = try beginObjectMutation(self.sqlite_db, self.storage_schema);
        var committed = false;
        errdefer if (!committed) rollbackObjectMutation(self.sqlite_db, scope);

        if (try objectRowExists(self.statement_cache, self.sqlite_db, self.storage_schema, id)) {
            var existing = self.getObject(scratch_allocator, id) catch |err| switch (err) {
                error.ObjectNotFound, error.ObjectCorrupt => return error.ObjectCorrupt,
                else => return err,
            };
            existing.deinit(scratch_allocator);
            return error.ObjectAlreadyExists;
        }

        const sorted_chunks = try self.validateAssemblyChunks(scratch_allocator, id, size_bytes, chunks, policy);
        defer scratch_allocator.free(sorted_chunks);

        try insertObjectRow(
            self.sqlite_db,
            self.storage_schema,
            id,
            try u64ToSqliteI64(size_bytes),
            try usizeToSqliteI64(sorted_chunks.len),
            policy,
        );

        var inserts = try ObjectInsertStatements.init(self.sqlite_db, self.storage_schema, self.compression);
        defer inserts.deinit();

        for (sorted_chunks) |chunk| {
            try inserts.insertManifest(
                id,
                try u64ToSqliteI64(chunk.index),
                chunk.hash,
                try u64ToSqliteI64(chunk.offset),
                try u64ToSqliteI64(chunk.size_bytes),
            );
        }

        try finishObjectMutation(self.sqlite_db, scope);
        committed = true;
    }

    /// Publish an object streamed through `ObjectWriter`.
    ///
    /// The writer derived `id` and every chunk hash from the bytes it was
    /// given, and verified each pre-existing chunk it reused, so unlike
    /// `assembleObjectFromChunks` this does not read the chunk bytes back. It
    /// still requires a contiguous manifest and checks that every chunk row is
    /// present with the expected size, which catches a chunk removed between
    /// `write` and `finish`. An existing object returns
    /// `error.ObjectAlreadyExists` without being verified here; the writer
    /// verifies it.
    fn assembleWriterObject(self: *Database, writer: *const ObjectWriter, id: ObjectId) Error!void {
        const size_bytes = writer.size_bytes;
        const chunks = writer.chunks.items;
        const policy = writer.policy;
        const scope = try beginObjectMutation(self.sqlite_db, self.storage_schema);
        var committed = false;
        errdefer if (!committed) rollbackObjectMutation(self.sqlite_db, scope);
        try writer.checkGuard();

        if (try objectRowExists(self.statement_cache, self.sqlite_db, self.storage_schema, id)) {
            return error.ObjectAlreadyExists;
        }

        var expected_offset: u64 = 0;
        for (chunks, 0..) |chunk, index| {
            if (chunk.index != index or chunk.offset != expected_offset) return error.ObjectManifestInvalid;
            if (chunk.size_bytes == 0 or chunk.size_bytes > policy.maxSize()) return error.ObjectManifestInvalid;
            expected_offset += chunk.size_bytes;
        }
        if (expected_offset != size_bytes) return error.ObjectManifestInvalid;
        if (!validateManifestPolicyShape(size_bytes, chunks, policy)) return error.ObjectManifestInvalid;

        {
            var stored = try self.prepareSchema(
                \\select size_bytes, length(data), encoding
                \\from {s}_zova_chunks
                \\where chunk_hash = ?
            , .{self.storage_schema.prefix()});
            defer stored.deinit();

            for (chunks) |chunk| {
                try stored.bindBlob(1, &chunk.hash);
                switch (try stored.step()) {
                    .done => return error.ObjectChunkNotFound,
                    .row => {
                        const expected_size = try u64ToSqliteI64(chunk.size_bytes);
                        const stored_len = stored.columnInt64(1);
                        const length_ok = switch (try ChunkEncoding.fromColumn(stored.columnInt64(2))) {
                            .raw => stored_len == expected_size,
                            .lz4 => stored_len > 0 and stored_len < expected_size,
                        };
                        if (stored.columnInt64(0) != expected_size or !length_ok) return error.ObjectCorrupt;
                    },
                }
                try stored.reset();
                try stored.clearBindings();
            }
        }

        try insertObjectRow(
            self.sqlite_db,
            self.storage_schema,
            id,
            try u64ToSqliteI64(size_bytes),
            try usizeToSqliteI64(chunks.len),
            policy,
        );

        var inserts = try ObjectInsertStatements.init(self.sqlite_db, self.storage_schema, self.compression);
        defer inserts.deinit();

        for (chunks) |chunk| {
            try inserts.insertManifest(
                id,
                try u64ToSqliteI64(chunk.index),
                chunk.hash,
                try u64ToSqliteI64(chunk.offset),
                try u64ToSqliteI64(chunk.size_bytes),
            );
        }

        try finishObjectMutation(self.sqlite_db, scope);
        committed = true;
    }

    /// Delete one unreferenced stored chunk by hash.
    ///
    /// This is cleanup for loose chunks, not object deletion. It removes a
    /// chunk only when no `_zova_object_chunks` row references it. Missing
    /// chunks and referenced chunks both return `false`.
    pub fn deleteObjectChunk(self: *Database, hash: ObjectChunkId) Error!bool {
        var stmt = try self.prepareSchema(
            \\delete from {s}_zova_chunks
            \\where chunk_hash = ?
            \\  and not exists (
            \\    select 1
            \\    from {s}_zova_object_chunks
            \\    where {s}_zova_object_chunks.chunk_hash = {s}_zova_chunks.chunk_hash
            \\  )
        , .{ self.storage_schema.prefix(), self.storage_schema.prefix(), self.storage_schema.prefix(), self.storage_schema.prefix() });
        defer stmt.deinit();

        try stmt.bindBlob(1, &hash);
        try stmt.expectDone();
        return self.sqlite_db.changes() > 0;
    }

    fn validateAssemblyChunks(
        self: *Database,
        allocator: std.mem.Allocator,
        id: ObjectId,
        size_bytes: u64,
        chunks: []const ObjectChunk,
        policy: ChunkingPolicy,
    ) Error![]ObjectChunk {
        if (size_bytes > std.math.maxInt(i64)) return error.ObjectTooLarge;

        if (size_bytes == 0) {
            if (chunks.len != 0) return error.ObjectManifestInvalid;
            if (!std.mem.eql(u8, &objectId(""), &id)) return error.ObjectManifestInvalid;
            return try allocator.alloc(ObjectChunk, 0);
        }

        if (chunks.len == 0) return error.ObjectManifestInvalid;

        const sorted_chunks = try allocator.dupe(ObjectChunk, chunks);
        errdefer allocator.free(sorted_chunks);
        std.mem.sort(ObjectChunk, sorted_chunks, {}, objectChunkIndexLessThan);

        var hasher = Sha256.init(.{});
        var expected_index: u64 = 0;
        var expected_offset: u64 = 0;

        for (sorted_chunks) |chunk| {
            if (chunk.index != expected_index) return error.ObjectManifestInvalid;
            if (chunk.offset != expected_offset) return error.ObjectManifestInvalid;
            if (chunk.size_bytes == 0 or chunk.size_bytes > policy.maxSize()) return error.ObjectManifestInvalid;
            if (chunk.offset > size_bytes or chunk.size_bytes > size_bytes - chunk.offset) {
                return error.ObjectManifestInvalid;
            }

            var stored_chunk = try self.getObjectChunkWithPolicy(allocator, chunk.hash, policy);
            defer stored_chunk.deinit(allocator);
            if (stored_chunk.bytes.len != chunk.size_bytes) return error.ObjectManifestInvalid;

            hasher.update(stored_chunk.bytes);
            expected_offset += chunk.size_bytes;
            expected_index += 1;
        }

        if (expected_offset != size_bytes) return error.ObjectManifestInvalid;

        if (!validateManifestPolicyShape(size_bytes, sorted_chunks, policy)) {
            return error.ObjectManifestInvalid;
        }

        var digest: ObjectId = undefined;
        hasher.final(&digest);
        if (!std.mem.eql(u8, &digest, &id)) return error.ObjectManifestInvalid;

        return sorted_chunks;
    }

    /// Load and verify a stored object chunk by chunk hash, whichever profile
    /// stored it: a loose chunk belongs to no object, so any size the format
    /// allows is valid (#718).
    ///
    /// Missing chunks return `error.ObjectChunkNotFound`. Malformed or
    /// hash-mismatched private chunk rows return `error.ObjectCorrupt`.
    pub fn getObjectChunk(
        self: *Database,
        allocator: std.mem.Allocator,
        hash: ObjectChunkId,
    ) Error!ObjectChunkData {
        return self.getObjectChunkWithPolicy(allocator, hash, .fixed_1m);
    }

    fn getObjectChunkWithPolicy(
        self: *Database,
        allocator: std.mem.Allocator,
        hash: ObjectChunkId,
        policy: ChunkingPolicy,
    ) Error!ObjectChunkData {
        var stmt = try self.prepareChunkRead(
            \\select c.size_bytes, c.data, c.encoding
            \\from {s}_zova_chunks c
            \\where c.chunk_hash = ?
        , .{self.storage_schema.prefix()});
        defer stmt.deinit();

        try stmt.bindBlob(1, &hash);
        switch (try stmt.step()) {
            .done => return error.ObjectChunkNotFound,
            .row => {
                const size = try sqliteI64ToUsize(stmt.columnInt64(0));
                if (size == 0 or size > policy.maxSize()) return error.ObjectCorrupt;

                const encoding = try ChunkEncoding.fromColumn(stmt.columnInt64(2));
                const bytes = try allocator.alloc(u8, size);
                errdefer allocator.free(bytes);
                try decodeChunk(encoding, stmt.columnBlob(1), bytes);
                if (!std.mem.eql(u8, &objectId(bytes), &hash)) return error.ObjectCorrupt;
                return .{ .hash = hash, .bytes = bytes };
            },
        }
    }

    /// Return whether an object id exists without loading object bytes.
    pub fn hasObject(self: *Database, id: ObjectId) Error!bool {
        return try objectRowExists(self.statement_cache, self.sqlite_db, self.storage_schema, id);
    }

    /// Return the original full object byte length.
    pub fn objectSize(self: *Database, id: ObjectId) Error!u64 {
        const metadata = try loadObjectMetadata(self.statement_cache, self.sqlite_db, self.storage_schema, id);
        return try sqliteI64ToU64(metadata.size_bytes);
    }

    /// Return the number of FastCDC chunks in the object manifest.
    pub fn objectChunkCount(self: *Database, id: ObjectId) Error!u64 {
        const metadata = try loadObjectMetadata(self.statement_cache, self.sqlite_db, self.storage_schema, id);
        return try sqliteI64ToU64(metadata.chunk_count);
    }

    /// Delete one Zova object and garbage-collect its unreferenced chunks.
    ///
    /// Delete owns a `begin immediate` transaction when no caller transaction is
    /// active and otherwise joins the caller transaction through an internal
    /// savepoint, so a failure discards only this delete. Missing or
    /// already-deleted ids return `error.ObjectNotFound`. User SQL rows that
    /// store this object id are not inspected or modified.
    pub fn deleteObject(self: *Database, id: ObjectId) Error!void {
        const scope = try beginObjectMutation(self.sqlite_db, self.storage_schema);
        var committed = false;
        errdefer if (!committed) rollbackObjectMutation(self.sqlite_db, scope);

        if (!try objectRowExists(self.statement_cache, self.sqlite_db, self.storage_schema, id)) return error.ObjectNotFound;

        const candidate_chunks = try collectDeleteCandidateChunks(scratch_allocator, self.sqlite_db, self.storage_schema, id);
        defer scratch_allocator.free(candidate_chunks);

        try deleteObjectManifestRows(self.sqlite_db, self.storage_schema, id);
        try deleteObjectRow(self.sqlite_db, self.storage_schema, id);
        try deleteUnreferencedCandidateChunks(self.sqlite_db, self.storage_schema, candidate_chunks);

        try finishObjectMutation(self.sqlite_db, scope);
        committed = true;
    }
};

const ObjectMetadata = struct {
    size_bytes: i64,
    chunk_count: i64,
    policy: ChunkingPolicy,
};

fn hasActiveTransaction(db: *sqlite.Database) bool {
    return sqlite.c.sqlite3_get_autocommit(db.handle) == 0 or
        sqlite.c.sqlite3_txn_state(db.handle, null) != sqlite.c.SQLITE_TXN_NONE;
}

fn rejectActiveTransaction(db: *sqlite.Database, allow_active_transactions: bool) Error!void {
    if (!allow_active_transactions and hasActiveTransaction(db)) return error.ObjectTransactionActive;
}

/// Open the transaction scope for one synchronous object mutation.
///
/// Without a caller transaction the mutation owns a `begin immediate`
/// transaction. Inside a caller transaction it takes an internal savepoint, so
/// a failure undoes only this operation's chunks, manifests, and metadata while
/// the caller's earlier work survives. The caller transaction itself is never
/// committed or rolled back here.
/// Begin one object mutation of `schema`, declared to read and write that
/// member only (#313, database/footprint.zig).
fn beginObjectMutation(db: *sqlite.Database, schema: StorageSchema) Error!ObjectMutationScope {
    if (hasActiveTransaction(db)) {
        try db.savepoint(object_mutation_savepoint);
        return .savepoint;
    }

    try db.beginDeclared(.member(schema.slot));
    return .transaction;
}

fn finishObjectMutation(db: *sqlite.Database, scope: ObjectMutationScope) Error!void {
    switch (scope) {
        .transaction => try db.commit(),
        .savepoint => try db.releaseSavepoint(object_mutation_savepoint),
    }
}

/// Undo one failed object mutation. Savepoint cleanup is best effort because
/// the caller's transaction is still open and owns the remaining cleanup.
fn rollbackObjectMutation(db: *sqlite.Database, scope: ObjectMutationScope) void {
    switch (scope) {
        .transaction => db.rollback() catch {},
        .savepoint => {
            db.rollbackToSavepoint(object_mutation_savepoint) catch {};
            db.releaseSavepoint(object_mutation_savepoint) catch {};
        },
    }
}

fn countObjectChunks(policy: ChunkingPolicy, bytes: []const u8) usize {
    var count: usize = 0;
    var offset: usize = 0;
    while (offset < bytes.len) {
        const chunk_len = policy.cut(bytes[offset..]);
        std.debug.assert(chunk_len > 0);
        count += 1;
        offset += chunk_len;
    }
    return count;
}

fn validateManifestPolicyShape(size_bytes: u64, chunks: []const ObjectChunk, policy: ChunkingPolicy) bool {
    if (policy == .fastcdc) return true;
    if (size_bytes == 0) return chunks.len == 0;
    if (chunks.len != (size_bytes + fixed_chunks.chunk_size - 1) / fixed_chunks.chunk_size) return false;

    var expected_offset: u64 = 0;
    for (chunks, 0..) |chunk, index| {
        if (chunk.offset != expected_offset or chunk.size_bytes == 0 or chunk.size_bytes > fixed_chunks.chunk_size) return false;
        if (index + 1 < chunks.len and chunk.size_bytes != fixed_chunks.chunk_size) return false;
        if (chunk.offset > size_bytes or chunk.size_bytes > size_bytes - chunk.offset) return false;
        expected_offset += chunk.size_bytes;
    }
    return expected_offset == size_bytes;
}

fn policyFromVersion(chunker: []const u8) ?ChunkingPolicy {
    if (std.mem.eql(u8, chunker, fastcdc.version)) return .fastcdc;
    if (std.mem.eql(u8, chunker, fixed_chunks.version)) return .fixed_1m;
    return null;
}

fn objectChunkIndexLessThan(_: void, left: ObjectChunk, right: ObjectChunk) bool {
    return left.index < right.index;
}

fn objectRowExists(
    cache: ?*statement_cache.Cache,
    db: *sqlite.Database,
    storage_schema: StorageSchema,
    id: ObjectId,
) Error!bool {
    var lease = try statement_cache.acquire(cache, db, .object_exists, storage_schema.slot, "select /* zova_trace:object_exists */ 1 from {s}_zova_objects where object_id = ? limit 1", storage_schema.prefix());
    defer lease.release();
    const stmt = &lease.statement;

    try stmt.bindBlob(1, &id);
    return switch (try stmt.step()) {
        .row => true,
        .done => false,
    };
}

fn countObjectManifestRows(db: *sqlite.Database, storage_schema: StorageSchema, id: ObjectId) Error!u64 {
    var stmt = try prepareSchemaSql(
        db,
        "select count(*) from {s}_zova_object_chunks where object_id = ?",
        .{storage_schema.prefix()},
    );
    defer stmt.deinit();

    try stmt.bindBlob(1, &id);
    std.debug.assert((try stmt.step()) == .row);
    return try sqliteI64ToU64(stmt.columnInt64(0));
}

fn validateObjectManifestShape(
    db: *sqlite.Database,
    storage_schema: StorageSchema,
    id: ObjectId,
    size: u64,
    chunk_count: u64,
    policy: ChunkingPolicy,
) Error!void {
    if (chunk_count == 0) {
        if (size != 0) return error.ObjectCorrupt;
        return;
    }
    if (chunk_count > size) return error.ObjectCorrupt;
    if (try countObjectManifestRows(db, storage_schema, id) != chunk_count) return error.ObjectCorrupt;

    var manifest = try prepareSchemaSql(db,
        \\select oc.chunk_index, oc.chunk_hash, oc.offset, oc.size_bytes, c.size_bytes
        \\from {s}_zova_object_chunks oc
        \\left join {s}_zova_chunks c on c.chunk_hash = oc.chunk_hash
        \\where oc.object_id = ?
        \\order by oc.chunk_index asc
    , .{ storage_schema.prefix(), storage_schema.prefix() });
    defer manifest.deinit();

    try manifest.bindBlob(1, &id);

    var expected_index: u64 = 0;
    var expected_offset: u64 = 0;
    while ((try manifest.step()) == .row) {
        const chunk_index = try sqliteI64ToU64(manifest.columnInt64(0));
        if (chunk_index != expected_index) return error.ObjectCorrupt;
        if (manifest.columnBlob(1).len != @sizeOf(ObjectChunkId)) return error.ObjectCorrupt;

        const offset = try sqliteI64ToU64(manifest.columnInt64(2));
        const chunk_size = try sqliteI64ToU64(manifest.columnInt64(3));
        if (offset != expected_offset) return error.ObjectCorrupt;
        if (chunk_size == 0 or chunk_size > policy.maxSize()) return error.ObjectCorrupt;
        if (policy == .fixed_1m and expected_index + 1 < chunk_count and chunk_size != fixed_chunks.chunk_size) {
            return error.ObjectCorrupt;
        }
        if (offset > size or chunk_size > size - offset) return error.ObjectCorrupt;
        if (manifest.columnType(4) == .null) return error.ObjectCorrupt;

        const stored_chunk_size = try sqliteI64ToU64(manifest.columnInt64(4));
        if (stored_chunk_size != chunk_size) return error.ObjectCorrupt;

        expected_offset += chunk_size;
        expected_index += 1;
    }

    if (expected_index != chunk_count) return error.ObjectCorrupt;
    if (expected_offset != size) return error.ObjectCorrupt;

    if (policy == .fixed_1m and chunk_count != (size + fixed_chunks.chunk_size - 1) / fixed_chunks.chunk_size) {
        return error.ObjectCorrupt;
    }
}

fn collectDeleteCandidateChunks(
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    storage_schema: StorageSchema,
    id: ObjectId,
) Error![]ObjectId {
    var chunks: std.ArrayList(ObjectId) = .empty;
    errdefer chunks.deinit(allocator);

    var stmt = try prepareSchemaSql(db,
        \\select distinct chunk_hash
        \\from {s}_zova_object_chunks
        \\where object_id = ?
    , .{storage_schema.prefix()});
    defer stmt.deinit();

    try stmt.bindBlob(1, &id);
    while ((try stmt.step()) == .row) {
        const candidate = stmt.columnBlob(0);
        if (candidate.len != @sizeOf(ObjectId)) return error.SqliteError;

        var chunk_hash: ObjectId = undefined;
        @memcpy(&chunk_hash, candidate);
        try chunks.append(allocator, chunk_hash);
    }

    return try chunks.toOwnedSlice(allocator);
}

fn deleteObjectManifestRows(db: *sqlite.Database, storage_schema: StorageSchema, id: ObjectId) Error!void {
    var stmt = try prepareSchemaSql(
        db,
        "delete from {s}_zova_object_chunks where object_id = ?",
        .{storage_schema.prefix()},
    );
    defer stmt.deinit();

    try stmt.bindBlob(1, &id);
    try stmt.expectDone();
}

fn deleteObjectRow(db: *sqlite.Database, storage_schema: StorageSchema, id: ObjectId) Error!void {
    var stmt = try prepareSchemaSql(
        db,
        "delete from {s}_zova_objects where object_id = ?",
        .{storage_schema.prefix()},
    );
    defer stmt.deinit();

    try stmt.bindBlob(1, &id);
    try stmt.expectDone();
}

fn deleteUnreferencedCandidateChunks(
    db: *sqlite.Database,
    storage_schema: StorageSchema,
    candidate_chunks: []const ObjectId,
) Error!void {
    var delete_chunk = try prepareSchemaSql(db,
        \\delete from {s}_zova_chunks
        \\where chunk_hash = ?
        \\  and not exists (
        \\    select 1
        \\    from {s}_zova_object_chunks
        \\    where {s}_zova_object_chunks.chunk_hash = {s}_zova_chunks.chunk_hash
        \\  )
    , .{ storage_schema.prefix(), storage_schema.prefix(), storage_schema.prefix(), storage_schema.prefix() });
    defer delete_chunk.deinit();

    for (candidate_chunks) |chunk_hash| {
        try delete_chunk.bindBlob(1, &chunk_hash);
        try delete_chunk.expectDone();
        try delete_chunk.reset();
        try delete_chunk.clearBindings();
    }
}

fn loadObjectMetadata(
    cache: ?*statement_cache.Cache,
    db: *sqlite.Database,
    storage_schema: StorageSchema,
    id: ObjectId,
) Error!ObjectMetadata {
    var lease = try statement_cache.acquire(cache, db, .object_metadata, storage_schema.slot,
        \\select /* zova_trace:object_metadata */ size_bytes, chunk_count, chunker
        \\from {s}_zova_objects
        \\where object_id = ?
    , storage_schema.prefix());
    defer lease.release();
    const stmt = &lease.statement;

    try stmt.bindBlob(1, &id);

    switch (try stmt.step()) {
        .done => return error.ObjectNotFound,
        .row => {
            const size_bytes = stmt.columnInt64(0);
            const chunk_count = stmt.columnInt64(1);
            if (size_bytes < 0 or chunk_count < 0) return error.ObjectCorrupt;
            const policy = policyFromVersion(stmt.columnText(2)) orelse return error.ObjectCorrupt;
            return .{
                .size_bytes = size_bytes,
                .chunk_count = chunk_count,
                .policy = policy,
            };
        },
    }
}

fn insertObjectRow(
    db: *sqlite.Database,
    storage_schema: StorageSchema,
    id: ObjectId,
    size_bytes: i64,
    chunk_count: i64,
    policy: ChunkingPolicy,
) Error!void {
    var stmt = try prepareSchemaSql(db,
        \\insert into {s}_zova_objects (object_id, size_bytes, chunk_count, chunker)
        \\values (?, ?, ?, ?)
        \\on conflict(object_id) do nothing
    , .{storage_schema.prefix()});
    defer stmt.deinit();

    try stmt.bindBlob(1, &id);
    try stmt.bindInt64(2, size_bytes);
    try stmt.bindInt64(3, chunk_count);
    try stmt.bindText(4, policy.version());
    try stmt.expectDone();
}

/// Reusable insert statements for one object publication.  Keeping these
/// prepared for the operation avoids preparing the same SQL once per chunk;
/// bindings are copied by SQLite and cleared after each execution.
const ObjectInsertStatements = struct {
    chunk: sqlite.Statement,
    manifest: sqlite.Statement,
    compression: ObjectCompression = .none,
    /// Encoded-chunk scratch, allocated on the first compressed chunk.
    encode_buffer: []u8 = &.{},

    fn init(db: *sqlite.Database, storage_schema: StorageSchema, compression: ObjectCompression) Error!ObjectInsertStatements {
        var chunk = try prepareSchemaSql(db,
            \\insert into {s}_zova_chunks (chunk_hash, size_bytes, data, encoding)
            \\values (?, ?, ?, ?)
            \\on conflict(chunk_hash) do nothing
        , .{storage_schema.prefix()});
        errdefer chunk.deinit();

        const manifest = try prepareSchemaSql(db,
            \\insert into {s}_zova_object_chunks (object_id, chunk_index, chunk_hash, offset, size_bytes)
            \\values (?, ?, ?, ?, ?)
        , .{storage_schema.prefix()});

        return .{ .chunk = chunk, .manifest = manifest, .compression = compression };
    }

    fn deinit(self: *ObjectInsertStatements) void {
        self.chunk.deinit();
        self.manifest.deinit();
        scratch_allocator.free(self.encode_buffer);
    }

    fn insertChunk(self: *ObjectInsertStatements, chunk_hash: ObjectId, chunk: []const u8) Error!void {
        if (self.compression != .none and self.encode_buffer.len < chunk.len) {
            scratch_allocator.free(self.encode_buffer);
            self.encode_buffer = &.{};
            self.encode_buffer = try scratch_allocator.alloc(u8, @max(chunk.len, fastcdc.max_size));
        }
        const stored = encodeChunk(self.compression, chunk, self.encode_buffer);
        try self.chunk.bindBlob(1, &chunk_hash);
        try self.chunk.bindInt64(2, try usizeToSqliteI64(chunk.len));
        try self.chunk.bindBlob(3, stored.data);
        try self.chunk.bindInt64(4, stored.encoding.column());
        try self.chunk.expectDone();
        try self.chunk.reset();
        try self.chunk.clearBindings();
    }

    fn insertManifest(
        self: *ObjectInsertStatements,
        id: ObjectId,
        chunk_index: i64,
        chunk_hash: ObjectId,
        offset: i64,
        size_bytes: i64,
    ) Error!void {
        try self.manifest.bindBlob(1, &id);
        try self.manifest.bindInt64(2, chunk_index);
        try self.manifest.bindBlob(3, &chunk_hash);
        try self.manifest.bindInt64(4, offset);
        try self.manifest.bindInt64(5, size_bytes);
        try self.manifest.expectDone();
        try self.manifest.reset();
        try self.manifest.clearBindings();
    }
};

fn insertChunkRow(
    db: *sqlite.Database,
    storage_schema: StorageSchema,
    chunk_hash: ObjectId,
    chunk: []const u8,
    compression: ObjectCompression,
) Error!void {
    const encode_buffer: []u8 = if (compression == .none) &.{} else try scratch_allocator.alloc(u8, chunk.len);
    defer scratch_allocator.free(encode_buffer);
    const stored = encodeChunk(compression, chunk, encode_buffer);

    var stmt = try prepareSchemaSql(db,
        \\insert into {s}_zova_chunks (chunk_hash, size_bytes, data, encoding)
        \\values (?, ?, ?, ?)
        \\on conflict(chunk_hash) do nothing
    , .{storage_schema.prefix()});
    defer stmt.deinit();

    try stmt.bindBlob(1, &chunk_hash);
    try stmt.bindInt64(2, try usizeToSqliteI64(chunk.len));
    try stmt.bindBlob(3, stored.data);
    try stmt.bindInt64(4, stored.encoding.column());
    try stmt.expectDone();
}

fn usizeToSqliteI64(value: usize) Error!i64 {
    if (value > std.math.maxInt(i64)) return error.ObjectTooLarge;
    return @intCast(value);
}

fn u64ToSqliteI64(value: u64) Error!i64 {
    if (value > std.math.maxInt(i64)) return error.ObjectTooLarge;
    return @intCast(value);
}

fn sqliteI64ToU64(value: i64) Error!u64 {
    if (value < 0) return error.ObjectCorrupt;
    return @intCast(value);
}

fn sqliteI64ToUsize(value: i64) Error!usize {
    const unsigned = try sqliteI64ToU64(value);
    if (unsigned > std.math.maxInt(usize)) return error.ObjectTooLarge;
    return @intCast(unsigned);
}
