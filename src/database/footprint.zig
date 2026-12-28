//! Transaction footprints and their registry (#313, Design B for CWAL).
//!
//! A footprint names the members of a set that a transaction reads and
//! writes, as CWAL member slots: bit `s` is slot `s`, main is slot 0, and a
//! bound store's slot is its binding row's slot (1-30). Under multi-writer
//! CWAL (#314) a transaction with a complete footprint is declared: it takes
//! shared reservations on its read members and exclusive ones on its write
//! members at begin. Any other transaction uses optimistic concurrency
//! (#315 chooses). A connection without CWAL ignores footprints and keeps
//! `BEGIN IMMEDIATE`.
//!
//! # Registry
//!
//! Each Zova-owned call that opens its own transaction registers its
//! footprint beside the call by starting the transaction with
//! `sqlite.Database.beginDeclared`. A call is declared only when that
//! footprint is complete, whatever the call's origin. After #310 every data
//! call reads and writes the one member S it routes to: the slot of the
//! store a view names, or main when no store of that kind is bound.
//!
//! Declared, R = W = {S} unless noted:
//! - object, vector and graph mutations through a store view
//!   (`Database.beginBatchMutation`, src/zova.zig), including the object
//!   subsystem's own transactions (`beginObjectMutation`, src/object.zig):
//!   puts, chunk puts, assembly, deletes, and `ObjectWriter` chunk commits,
//!   `finish` and `cancel`;
//! - KV batches, R = W = {main} (src/kv.zig);
//! - reads of one member that issue several statements
//!   (`Database.beginRead`), R = {S}, W = {} (KV reads: R = {main});
//! - fresh-build sessions that open their own transaction
//!   (`Database.beginFreshBuild`, src/c_api/fresh_build.zig): R = W = {main,
//!   the default graph store, the default vector store}, each store only when
//!   bound. The session fills and checks main's tables and loads graphs and
//!   vectors into those stores; ordinary calls on the handle are refused
//!   while it is open. A session inside a caller transaction joins it.
//!
//! Not declared:
//! - plugin operations: they pin main, `graph_store` and `vector_store`, and
//!   their host `query` reads any schema (src/extension_plugin.zig);
//! - trigram SQL functions, which read a member chosen by argument values
//!   (src/trgm.zig);
//! - application SQL, app-registered SQL functions, and transactions the
//!   application opens (`Database.begin`, `beginImmediate`, `savepoint`). A
//!   Zova call inside such a transaction joins it through a savepoint, and
//!   the application's transaction decides;
//! - calls that run as one autocommit statement and open no transaction of
//!   their own (single KV puts and deletes, single-row reads);
//! - store management (bind, unbind, create and drop store), migration,
//!   backup, compaction and maintenance, which change or copy the set as a
//!   whole, and reads across members (`listStores`, `cwalState`).
//!
//! SQLite loads every unloaded schema at the next prepare, for example after
//! a rollback of a schema change, and reads each member to do it. A declared
//! CWAL transaction loads them before it begins (src/database/cwal_set.zig),
//! so the transaction itself reads its footprint only.
//!
//! # Enforcement
//!
//! Under CWAL the lock gate (src/cwal/cwal.zig) refuses a WAL read lock on a
//! member outside R ∪ W and a WAL write lock on a member outside W while a
//! declared transaction is open. The statement fails with `Misuse`, and the
//! failure's message names the member's schema and slot; the transaction
//! stays open. Debug builds also check each declared transaction at commit:
//! the members it wrote must be in W and the members it read in R ∪ W
//! (`excess`, src/database/cwal_set.zig).

/// The members a transaction reads and writes, as slot bits.
pub const Footprint = struct {
    read: u32 = 0,
    write: u32 = 0,
    /// The transaction runs the caller's SQL, in which a name without a
    /// schema can mean a table of any member: the begin compares the schemas
    /// of the others too (#824).
    any_sql: bool = false,

    /// Read and write main.
    pub const main: Footprint = member(0);

    /// Read and write the member in `slot`.
    pub fn member(slot: u8) Footprint {
        const bit = slotBit(slot);
        return .{ .read = bit, .write = bit };
    }

    /// Read the member in `slot` and write nothing.
    pub fn readOf(slot: u8) Footprint {
        return .{ .read = slotBit(slot) };
    }

    /// The accesses outside this footprint, from the members a transaction
    /// read and wrote: writes outside W, and reads outside R ∪ W.
    pub fn excess(self: Footprint, read: u32, write: u32) Footprint {
        return .{ .read = read & ~(self.read | self.write), .write = write & ~self.write };
    }

    pub fn isEmpty(self: Footprint) bool {
        return self.read == 0 and self.write == 0;
    }
};

pub fn slotBit(slot: u8) u32 {
    return @as(u32, 1) << @intCast(slot);
}

test "a footprint's excess is writes outside W and reads outside R and W" {
    const std = @import("std");
    const fp: Footprint = .{ .read = slotBit(0), .write = slotBit(3) };
    try std.testing.expect(fp.excess(slotBit(0) | slotBit(3), slotBit(3)).isEmpty());
    try std.testing.expectEqual(Footprint{ .read = slotBit(5), .write = slotBit(0) }, fp.excess(slotBit(5), slotBit(0) | slotBit(3)));
    try std.testing.expectEqual(Footprint{ .read = slotBit(7), .write = slotBit(7) }, Footprint.member(7));
    try std.testing.expectEqual(Footprint{ .read = 1 }, Footprint.readOf(0));
}
