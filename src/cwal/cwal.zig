//! CWAL (experimental): coordinated WAL publication and recovery across a
//! small, fixed set of SQLite files (a main database plus attached stores).
//! Ported from `prototypes/cwal/src/cwal.zig` (integration phase 2); only
//! built with `-Dexperimental-cwal`. Not part of the public API.
//!
//! The VFS wraps SQLite's "unix" VFS and registers as "cwal", never as the
//! default VFS. It adds:
//! - test hooks, compiled in only when the build sets
//!   `cwal_options.test_hooks`: a global event counter over every write,
//!   sync, truncate, lock and protocol step, with a crash (SIGKILL) at a
//!   chosen event, an optional power-loss model that loses or tears
//!   unsynced writes, I/O error injection, protocol mutations, delay and
//!   pause points, and a debug log;
//! - the coordination protocol, enabled per connection (`Mode.cwal`):
//!   a seqlock publication window with snapshot reads, commit markers,
//!   checkpoint gating, a checkpoint counter for snapshot opens, and
//!   open-time recovery.
//!
//! The protocol never edits SQLite's shared memory. It reads the documented
//! wal-index header (walformat.html) while the writer holds the WAL write
//! lock, and repairs WAL files only when no connection has the set open.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("sqlite_c");
const max_path_bytes = @import("path_limit.zig").max_path_bytes;
/// The operating system calls (#304).
pub const private_files = @import("private_files.zig");
pub const os = if (builtin.os.tag == .windows) @import("os_windows.zig") else @import("os_posix.zig");
/// The source history of a replication-enabled set (#360).
pub const repl_source = @import("repl_source.zig");
pub const repl_history = @import("repl_history.zig");
const emptied_file = @import("../database/emptied_file.zig");
const repl_state = @import("repl_state.zig");

/// Fault injection, mutations, delay and pause points, and the debug log.
/// False in every build except CWAL's own tests.
pub const hooks = @import("cwal_options").test_hooks;

fn bufPrintZ(buf: []u8, comptime fmt: []const u8, args: anytype) std.fmt.BufPrintError![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0);
}

pub const max_members = 31;

/// A mask that names every slot, whether a member has it or not.
const all_members: u32 = std.math.maxInt(u32);

/// The mask bit of member slot `s`.
fn slotBit(s: usize) u32 {
    return @as(u32, 1) << @intCast(s);
}

/// The slots of `mask` as one run of consecutive slots, if they are one.
fn slotRun(mask: u32) ?struct { lo: usize, len: usize } {
    if (mask == 0) return null;
    const lo: usize = @ctz(mask);
    const len: usize = @popCount(mask);
    if (@as(u64, mask) >> @intCast(lo) != (@as(u64, 1) << @intCast(len)) - 1) return null;
    return .{ .lo = lo, .len = len };
}

/// Every member's marker table, in Zova's private `_zova_` namespace. Row 0
/// holds `(txn, mask)` in every member; row 1 holds main's writer epoch.
pub const marker_table = "_zova_cwal_marker";
/// Every member's prepared-transaction outcomes (#401): `(xid, outcome)`,
/// 1 committed, 2 aborted, keyed by the coordinator's 128-bit id. A
/// prepare inserts its own committed row into its lowest write member, so
/// the images it holds carry the row and applying them records the commit
/// atomically; an abort records an aborted row on the same member in a
/// commit of its own. Protected like the marker table.
pub const outcome_table = "_zova_cwal_outcome";
pub const outcome_schema_sql = "create table " ++ outcome_table ++ "(xid blob primary key, outcome integer not null) without rowid";
const shm_region_size = 32768;
/// The -shm byte every connection that maps the file holds shared and its
/// first user holds exclusively while it reinitialises it (sqlite3.c
/// UNIX_SHM_DMS).
const shm_dms = 128;

// SQLite WAL constants (sqlite3.c: WAL_WRITE_LOCK, WAL_CKPT_LOCK, WAL_HDRSIZE,
// WAL_FRAME_HDRSIZE).
const wal_write_lock = 0;
const native_endian = builtin.cpu.arch.endian();
const wal_ckpt_lock = 1;
/// WAL_READ_LOCK(0): a checkpointer takes it after choosing how far to
/// copy and before recording that choice (nBackfillAttempted).
const wal_read_lock0 = 3;
pub const wal_header_size = 32;
/// What the set leaves of a WAL it empties while a commit's window is open:
/// its header, which SQLite takes for an empty WAL and never leaves alone
/// itself (`rollBackMember`).
const emptied_wal_size = wal_header_size;
const wal_frame_header_size = 24;

pub const ofd = os.ofd;

fn envU64(name: [*:0]const u8) ?u64 {
    return std.fmt.parseInt(u64, std.mem.span(os.getenv(name) orelse return null), 10) catch null;
}

// ---------------------------------------------------------------------------
// Fault injection
// ---------------------------------------------------------------------------

pub const fault = struct {
    var events: u64 = 0;
    /// Crash at this event (`CWAL_CRASH_AT`). Tests may set it from a point.
    pub var crash_at: u64 = 0;
    var crash_tag: ?[]const u8 = null;
    var tagged: u64 = 0;
    var trace: bool = false;
    const rng_start: u64 = 0x9e3779b97f4a7c15;
    pub var rng: u64 = rng_start;
    pub var powerloss: bool = false;
    /// The power-loss model is on (never outside test builds).
    pub inline fn powerLoss() bool {
        return hooks and powerloss;
    }
    /// Test-only protocol mutations, to show the tests detect each defect:
    /// "no-gate" (no seqlock window), "no-lock-gate", "no-ckpt-gate",
    /// "no-seq-check", "no-snapshot-open", "no-solo-window", "no-markers",
    /// "commit-unmarked" (also without markers, but refused for that),
    /// "open-write-unmarked" (only a commit that SQLite makes itself, #659),
    /// "no-marker-rollback", "no-cross-flag", "no-ckpt-validate" (accept a
    /// skipped checkpoint lock without checking the counter), "no-ckpt-skip"
    /// (always take the real lock), "ckpt-past-cut" (skip it with the WAL
    /// past the cut, #416), "ckpt-past-cut-late" (only if the WAL moves
    /// during the open), "ckpt-race-skips" (skip it again after a retried
    /// open), "no-ckpt-reset" (a writer does not clear
    /// checkpointers left by dead processes), "no-discard-unpublished" (a
    /// writer keeps frames a dead writer wrote past mxFrame),
    /// "no-rollback-discard" (a writer keeps the frames of its own failed
    /// single-member commit past mxFrame), "no-rollback-broken" (a writer
    /// whose truncation of those frames failed keeps committing),
    /// "no-txn-epoch"
    /// (marker numbers continue from the newest published one), "no-open-gate"
    /// (opens and closes do not take the open/close gate),
    /// "open-waits-with-gate" (an open waits, with the gate, for a handle
    /// that holds the set alone, #791), "open-unchecked" (an open uses what
    /// was read before it had the gate, though it changed since),
    /// "open-error-unconfirmed" (an open reports an error of that reading
    /// without looking again), "open-error-restarts" (an open starts again
    /// after every error of either reading, also one that no change of the
    /// set explains), "standby-error-unconfirmed" (also when a
    /// promotion moved the standby's files meanwhile),
    /// "relocation-shares-set" (a relocation lets an open in between its
    /// recovery and its save),
    /// "alone-gate-times-out" (a handle that holds the set alone waits for
    /// the gate only up to its busy timeout), "no-late-alone"
    /// (no `-alive` check after SQLite has mapped the wal-indexes),
    /// "no-early-heads" (the late-alone path reads the wal-index heads after
    /// SQLite has mapped them), "heads-process-wide" (a shared open reads
    /// the heads only when no other handle of this process is registered,
    /// the condition before T2), "heads-despite-handle" (a shared open
    /// reads the heads even while another handle of this set in this
    /// process has the members mapped, so closing the `-shm` descriptor
    /// drops that handle's locks, its write-lock pin included),
    /// "no-write-lock-pin" (the set's handles do not pin SQLite's WAL write
    /// lock, `pinWriteLock`), "no-map-pin" (a handle pins a member only at
    /// its first write-lock request, not when it maps it), "foreign-fence-ok"
    /// and "foreign-closed-ok" (fence recovery, and recovery of a closed
    /// set, do not look for commits from outside the protocol past a dead
    /// commit's start, `WalTail`), "foreign-read-ok" (nor do reads in its
    /// window), "no-mark-skip" (declared reads raise a read
    /// mark as SQLite does), "mark-skip-unchecked" (a declared read refuses
    /// the mark update even when no mark is usable, `keepsReadMark`),
    /// "no-ownership" (no member ownership),
    /// "path-keyed-ownership" (members compared by path and hard links
    /// accepted, as before T7), "no-repair-lock" (recovery does not own
    /// the members before it reads or changes their files),
    /// "heads-before-ownership" (an alone opener reads the wal-index heads
    /// before recovery owns the members), "shm-unlink" (recovery unlinks
    /// each -shm instead of resetting it in place), "no-shm-dms-check" (the
    /// reset does not take the -shm's dead-man-switch byte), "no-root-check" (recovery
    /// does not compare the marker root page with the torn commit's copy),
    /// "no-torn-page-check" (recovery does not look for a page of the torn
    /// commit that an outside checkpointer copied before it died, R6),
    /// "snap-clean-unsynced" (an alone open clears the clean-close flag of
    /// `-cwal-snap` without making it durable, #561), "snap-model-off"
    /// (a power loss leaves `-cwal-snap` as the mapping has it, #567),
    /// "open-rebuilds-inside" (a snapshot open that holds SQLite's
    /// checkpoint lock rebuilds a torn wal-index inside the open, before
    /// #554),
    /// "occ-no-first-wait" (an optimistic transaction does not wait for its
    /// first reservation), "gate-torn-at-once" (the write gate takes an
    /// invalid wal-index header for a torn one at once, though a live
    /// writer may be between its two copies, before #565),
    /// "gate-rebuild-no-refusal" (a rebuild the gate cannot take R[m] EX
    /// for records no refusal, so the write fails with SQLITE_BUSY that no
    /// busy handler retries, before #565), "stmt-occ-no-read-set" (a
    /// statement's optimistic commit validates no member it read),
    /// "no-statement-trace" (SQLite is built without the reports of started
    /// statements: every member counts, as it must), "trace-missing-trusted"
    /// (the same, but the missing reports are taken for "nothing was read"),
    /// "schema-change-unmarked", "schema-change-partial" (a transaction that
    /// changes a schema counts only what it read), "schema-change-unwaited",
    /// "schema-gen-unchecked", "schema-mark-ignored", "schema-uncounted-owner",
    /// "schema-uncounted-death", "schema-uncounted-fence",
    /// "partial-fence-ignored", "fence-loses-mark", "dead-mark-unsettled",
    /// "temp-schema-counted", "joined-schema-unchecked",
    /// "join-schema-unchecked", "join-versions-kept", "layout-11-unknown",
    /// "schema-read-uncounted" (a blob handle or a backup does not count),
    /// "open-statement-uncounted" (a statement left open at the `begin` does
    /// not count), "occ-no-generation-check" (an
    /// optimistic commit ignores a membership change since its begin),
    /// "no-generation-restart" (a begin keeps the handle's old membership
    /// generation), "pending-store-written" (any handle may write a store
    /// whose bind is not finished), "failed-bind-unsettled" (a bind whose
    /// commit failed leaves the store attached), "failed-bind-detaches" (it
    /// detaches the store though it could not read main's list) (all #911).
    /// Live membership (#295): "skip-pending-key" (handles
    /// that do not hold the gate ignore a bind's pending key, so they do
    /// not attach its store before the activation), "list-raw" (the member
    /// list is read outside a cut), "reconcile-unresolved" (a writer's open
    /// reconciles while a dead commit on main is unresolved),
    /// "reader-reconciles" (a read-only open changes the page's slots),
    /// "schema-no-discard" (schemas read outside a cut stay cached),
    /// "schema-unchecked" (a transaction or statement starts without a
    /// look at the schemas of changed members), "statements-unexpired"
    /// (statements prepared before a schema was loaded again stay as they
    /// are), "schema-wait-unchecked" (a write that waited for another commit
    /// goes on with the tables of before), "schema-first-only" (one that
    /// writes two members compares them only at its first reservation),
    /// "schema-later-reads" (one that started again does not notice what
    /// changed since it compared them) (all #824),
    /// "attach-no-discard" (those a late attach read do), "route-by-page"
    /// (a member is active when the page says so), "row-no-slot-ok" (a store
    /// whose slot is missing is left out silently), "reconcile-no-slot-repair"
    /// (a writer's open does not add it), "raw-no-retry" (a failed read
    /// outside a cut is not tried again), "list-full-cut" (the member list
    /// always asks for main's wal-index header), "open-waits-or-fails" (a
    /// writer's open beside a commit on main that stays in progress is
    /// `Busy`) (all #644), "no-wal-listing" (an
    /// alone opener lists the stores from main's database file only, not
    /// through main's WAL),
    /// "generation-outside-window" (a membership commit's change is applied
    /// in a page update after its window closed), "own-release-early" (a
    /// removed member's ownership is given up at its detach),
    /// "undo-release-early" (an undone bind gives up the store's ownership at
    /// once), "no-prepare-truncate" (a bind's prepare leaves the store's WAL
    /// and marker as they were), "solo-skip-any" (a single-member commit
    /// skips its page updates (`soloCommit`) in a set of any size, not only
    /// in a one-member set), "repl-live-raw" (replication reads a member's
    /// live WAL header during another handle's commit window, #399),
    /// "solo-cut-unsettled" (a cut keeps the state before a dead
    /// single-member commit, #416), "solo-cut-no-recheck" (a cut takes R[m]
    /// though the page changed after it).
    /// Prepared transactions (#401): "prepare-beside-query" (a prepare goes
    /// ahead while a query is open on its handle, #887),
    /// "prep-valid-commit-frame" (a
    /// prepare's commit frame reaches the disk valid), "prep-no-flag" (a
    /// prepare's entry lacks `prep_flag`, so a dead one can be finished),
    /// "prep-no-rollback" (phase two leaves the prepare's frames
    /// published), "prep-cut-kept" (phase two cuts them from the WAL, as
    /// before #555), "prep-large-uncut" (it leaves any number of them),
    /// "fence-prep-uncut" (so does the recovery of a dead prepare),
    /// "dead-commit-uncut" (and that of a dead commit), "leftovers-as-commits"
    /// (a WAL with only such frames counts as one with commits),
    /// "damaged-frame-ignored" (one with a damaged commit does not),
    /// "prep-no-ctr" (recovery does not raise the marker counter past the
    /// sidecars' numbers), "prep-no-hold" (a hold does not make R EX run the
    /// slow check, so it refuses nothing),
    /// "prep-no-outcome" (a prepare's images carry no committed outcome
    /// row), "prep-always-apply" (a resolution ignores a recorded
    /// outcome), "prep-no-abort-guard" (an abort ignores a recorded
    /// commit), "prep-no-duplicate-check" (a prepare does not look for its
    /// id's hold, sidecar or outcome), "outcome-raw-read" (a lookup reads
    /// the members outside a cut), "outcome-unprotected" (the authorizer
    /// lets SQL write the outcome table), "prep-read-held-ok" (a prepare
    /// may read a member another prepare write-holds, and a resolver may
    /// write over other prepares' read holds: round two's rule, #403),
    /// "prep-read-check-off" (only the prepare-time read-hold check is
    /// skipped, so a resolver meets the overlap it reports),
    /// "prep-occ-held-conflict" (an optimistic write to a held member is
    /// refused as contention, `Conflict`, not `Busy`), "prep-no-base-check"
    /// (a commit resolution applies its images without checking the base
    /// identity, #405), "prep-remove-held-ok" (a `remove` commit or a
    /// detach of a slot a prepare holds goes ahead, #407),
    /// "unlisted-held-kept" (a handle keeps a store that the set no longer
    /// has while a prepare holds its slot, #932),
    /// "prep-no-install-check" (a writer opens a set whose live sidecar
    /// was prepared on another installation of main, and recovery rebuilds
    /// its hold, #407), "prep-no-sweep" (an open leaves holds whose outcome
    /// is recorded, #407), "prep-no-store-check" (a resolution writes
    /// members without checking their store identity, #407),
    /// "cut-untranslated" (a cut or an export) and "resolve-untranslated"
    /// (a resolution) end `Busy` at a prepare made before the first cut
    /// started its store's stream (both #936),
    /// "prep-forget-held-ok" (a forget deletes the outcome record of a
    /// held id, #410),
    /// "outcome-any-member" (a record in any file counts for a held id),
    /// "bind-keeps-outcomes" (a bind leaves the store's records in it),
    /// "forget-first-only" (a forget deletes one record), all #927,
    /// "unbind-takes-outcomes" (an unbind copies none into main, #928),
    /// "prep-main-record-unread" (a prepare does not look for one in main),
    /// "outcome-holds-late" (a lookup reads the holds after the recorded
    /// outcome, so a resolution in between looks like `unknown`, #416),
    /// "outcome-reserved-prepared" (a lookup takes a hold that is only
    /// reserved for a prepare, #416), "prep-settle-no-sync" (a dead
    /// prepare's hold is kept without syncing its sidecar's directory,
    /// #416), "prep-unreadable-absent" (a sidecar that cannot be read counts
    /// as one that is not there), "prep-install-unread-here" (one whose
    /// header cannot be read counts as this installation's),
    /// "prep-lost-released" (a resolution releases a hold that has neither
    /// sidecar nor outcome), "prep-settle-unread-drops" (a dead prepare's
    /// hold goes when its sidecar cannot be read), "prep-unlink-late" (a
    /// failed prepare's hold goes before its sidecar), "prep-unlink-unchecked"
    /// (and goes even if the sidecar could not be removed),
    /// "prep-unlink-unsynced" (a hold goes before the removal of its
    /// sidecar is synced, #833),
    /// "prep-dir-unsynced" (a prepare does not sync the entry of a
    /// `<main>-prep` it did not make) (all #416). A rebuild's
    /// nBackfillAttempted past a torn commit (#416): "no-attempted-heal" (a
    /// read leaves it), "no-attempted-rollback" (fence recovery leaves it too),
    /// "attempted-unchecked" (lowered, and the WAL truncated, without
    /// looking for a checkpoint's copies). Fence recovery and checkpoints
    /// from outside (#416): "fence-no-ckpt-lock" (one may run meanwhile),
    /// "fence-ckpt-held" (its lock is held while recovery waits for a reader),
    /// "fence-keep-backfill" (nBackfill stays after harmless copies),
    /// "no-cut-check" (a database file cut short goes unnoticed). A rebuild
    /// in a dead commit's window (#416): "rebuild-forgets" (the raised value
    /// stays), "rebuild-keeps-solo" (restored for a single-member commit
    /// too), "rebuild-any-index" (restored from an index made anew),
    /// "unfinished-rebuild-trusted" (recovery takes the value of one whose
    /// rebuild may have died before it wrote it), "unfinished-rebuild-read"
    /// (a snapshot opens on it), "rebuild-no-vouch" (the header does not
    /// record that the value was checked). The
    /// comparison with the database file (#416): "whole-page-only" (a page
    /// copied in part counts as not copied), "read-error-differs" (so does
    /// one that cannot be read). A WAL truncation left unsynced
    /// (`truncateDurably`, #370): "recover-truncate-unsynced",
    /// "fence-truncate-unsynced", "discard-truncate-unsynced" and
    /// "rollback-truncate-unsynced".
    /// A commit that fails, and what clears its fence (#874, #906, #892):
    /// "restart-unfinished" (the restart of a WAL that failed between the
    /// wal-index and the file stays half done), "restart-uncopied" (it is
    /// finished without knowing that the database file has the old frames),
    /// "restart-any-salt" (and whatever the wal-index's salts are),
    /// "discard-unopened-ok" (a WAL that cannot be opened counts as one without
    /// frames), "old-wal-outside" (a WAL from before a restart counts as
    /// someone else's work), "query-fence-kept" (a query leaves a fence),
    /// "query-fence-beside" (it recovers one beside another query),
    /// "query-fence-waits" (it waits for locks and readers), "query-fence-again"
    /// (every query tries again), "failed-commit-closed" (a close leaves the
    /// failed commit in the files).
    /// A write that lost its transaction (#883, sqlite.zig): "own-rollback-noted"
    /// (also one that asked for the rollback), "lost-write-is-done" (it reports
    /// success), "lost-write-commits" (what it writes afterwards is saved),
    /// "lost-part-by-success-only" (its own error hides the loss),
    /// "index-terms-kept" (FTS5 keeps the terms that it was given afterwards).
    /// A query beside a commit that was undone after it published a file
    /// (#877): "undone-view-trusted" (the handle reads on), "undone-query-goes-on"
    /// (the query does), "undone-file-read" (a new query may read the file),
    /// "undone-schema-kept" (what was prepared on it stays),
    /// "undone-schema-corrupt" (a prepare that finds its pages gone calls the
    /// file damaged), "copy-undone" and "remint-undone" (a copy and a new
    /// history take it).
    /// Memory that runs out: "memory-release-stays-open" (in memory, a release
    /// that lost the transaction leaves it open, #880), "index-terms-unprotected"
    /// (FTS5 loses terms with a write that failed, #869), "row-text-unready" (a
    /// step returns a row whose texts still need memory, #912).
    /// TEMP in a prepare (#881): "prepare-commits-temp" (it is committed before
    /// the prepare file is safe), "prepare-temp-full" (its first phase fails as
    /// on a full disk).
    /// A member file's stamp while the set is open (`LiveStamp`, #631):
    /// "live-unseen" (a change that a stamp shows after a death is ignored),
    /// "live-with-main" (it counts although main changed too), "live-kept" (a
    /// checkpoint writes the file under its old stamp), "live-unsynced" (the
    /// stamp's end stays in memory), "live-sync-once" (a failed sync of it is
    /// not repeated), "live-partial-unsynced" (an incomplete checkpoint leaves
    /// no stamp), "live-partial-copied" (its failed sync counts as done),
    /// "live-any-sum" (a torn stamp counts), "live-any-who" (a handle stamps
    /// the slot of a store it does not have), "live-early" (stamps from before
    /// another build count once an open began), "live-file-listed" (a store
    /// that only main's WAL lists is not compared), "live-elsewhere" (the
    /// stamps count after another name's commits), "live-restored-kept" (an
    /// open keeps a stamp its file does not match), and stamps that outlive a
    /// slot's store ("live-slot-kept"), a relocation ("live-accepted-kept"), a
    /// store's unbind ("live-departed-kept"), a
    /// protection change ("live-protection-kept") and a standby's new
    /// incarnation ("live-incarnation-kept"). The first open after a death
    /// gives no stamp to main ("live-main-unsettled") or a store
    /// ("live-store-unsettled"), gives it to a file it did not sync
    /// ("live-settled-unsynced"), or goes through the members once, main first
    /// ("live-settled-in-order"); a protection change gives none
    /// ("live-protection-unstamped"). A store whose bind is not finished gets
    /// one ("live-pending-stamped"), or a bind that only main's WAL has whole
    /// counts as unfinished ("wal-bind-unfinished", #934). An open demands a
    /// marker table of such a store ("pending-needs-marker"), or demands none
    /// if recovery drops the bind's last commit ("dropped-bind-never-bound"),
    /// or `cwalState` reads the table that such a store lacks
    /// ("pending-marker-read", #934). What shows that a store which was
    /// away, or whose relocation failed, came back as an older copy:
    /// "absent-stamp-unread" (after a clean close `live` is not asked),
    /// "stamps-not-carried" (an open that dies loses a clean close's stamps),
    /// "live-accepted-early" (a relocation drops the stamp before it is saved),
    /// "changed-stamp-stale" (one that fails after a death leaves an earlier
    /// close's stamp); "absent-live-kept" (a stamp from before an earlier
    /// release used the set stays). "live-by-repair" (the repair of a
    /// store's marker leaves them). An unbind that tore: "live-departed-early"
    /// (its store has no stamp when it is back) and "live-leaving-passed" (one
    /// pass judges the commits under it too); one that failed:
    /// "live-leaving-kept" (its store never gets a stamp again). A call that is
    /// refused or fails (#931): "forgotten-at-claim" (the record of a file that
    /// is refused later costs all stamps), "live-lost-unsynced" (a stamp that
    /// could not be made unknown is lost), "live-not-back" (a removal or a
    /// protection change that fails leaves none), "accepted-flag-cleared" (a
    /// relocation that takes a changed store passes through a page that says
    /// nothing). A last closer whose list of stores is out
    /// of date (#788): "stale-list-stamped" (records the stores it had),
    /// "close-list-fails" (cannot read the list again) and
    /// "stale-close-clean" (and marks the close as clean).
    /// A member whose status cannot be read (#919): "unread-status-unchanged"
    /// (counts as unchanged), "unread-status-settled" (keeps its stamp) and
    /// "settle-clean-lost" (a relocation that ends there takes away the proof
    /// of which files are unchanged).
    /// "complete-by-live" (a store as its last checkpoint left it counts as
    /// one that has every commit, #922).
    /// "not-a-database-no-marker" (recovery takes a member that is no database
    /// for one without the commit, #915).
    /// "relisted-unnamed" (a refusal does not name the store whose path is
    /// another one in main's WAL than in its file, #820) and
    /// "relisted-refused-early" (also when that commit is torn, #930).
    /// The unbinds that main's file does not have yet (#895):
    /// "rebound-store-refused" (a store that has another slot in main's WAL),
    /// "listed-twice-refused" (or has both in main's file), "unlisted-counted"
    /// (recovery takes a store that main no longer lists for a member),
    /// "unlisted-lacks" (reads no marker of it, but expects its commits),
    /// "unlisted-attached" (the open attaches it) and "rows-by-index" (the
    /// rows are read through their index, a page of its own).
    /// "recovered-once" (recovery does not look
    /// at the commits under those that it dropped, #630),
    /// "recovered-under-main-only" (only if it dropped one of main),
    /// "cut-each-pass" (it drops them before it looks there, #930),
    /// "cut-unchecked" (or although another program wrote to the files
    /// meanwhile), "cut-by-ctime" (a set owner counts as such a write, #945),
    /// "cut-by-size" (one that keeps the size does not), "cut-before-check"
    /// (or before it knows that each store is the bound one). Before a removal of
    /// a lost store is durable: "lost-checkpointed" (a checkpoint or the
    /// close copies the torn commit), "lost-shared" (another open gets in),
    /// "lost-clean-lost" (a refused open takes away the proof of which files
    /// are unchanged), "moved-always" (a store that is where main has it counts
    /// as moved),
    /// "relocate-unlisted-refused" (a relocation does not take back the torn
    /// unbind of a store that it names, #930),
    /// "unnamed-refused" (an open beside another handle refuses a store without
    /// a record, whatever its binding, #917),
    /// "relocate-unlisted-unsaid" (one that finds none to take back gives
    /// another reason than that the store is not bound),
    /// "relocate-unlisted-certain" (one that could not find out says so all
    /// the same, #930),
    /// "salvage-hides-unbind" (salvage does not say that it leaves out a
    /// store whose unbind may never have finished, #930),
    /// "lost-swept-early" (the open takes away the file of a prepare whose
    /// outcome recovery can still take back),
    /// "lost-accepted-early" (a refused one has ended the history for a store
    /// that it accepts as changed),
    /// "lost-released-early" (one gets in between a refusal and the close).
    /// A commit that a member lacks under a later one without it (#937):
    /// "hidden-lack" (nothing looks for it), "hidden-pending-judged" (a store
    /// whose bind is not finished is judged by commits of the one that had its
    /// slot), "hidden-moved-root" (another table's rows count as markers),
    /// "hidden-by-growth" (a commit that makes the file larger hides it),
    /// "hidden-copied-schema" (the schema's number is taken from the file even
    /// if a checkpoint copied a later page 1 into it).
    /// "empty-wal-restarted" (a TRUNCATE checkpoint that finds the WAL empty
    /// gives it new salts, #955), "emptied-wal-refused" (a transaction that
    /// began before the WAL was emptied cannot write).
    /// Commits that share a sync (#953): "no-group" (none does),
    /// "group-always" (also if nobody waits; not a defect),
    /// "group-read-unvalidated" (a transaction does not count them among the
    /// changes of what it has read), "group-declared-early" (a declared read
    /// does not wait for them),
    /// "group-unsettled" (nobody waits for those it stands on),
    /// "group-read-early" (a write hands out rows of another file that are not
    /// synced), "group-unmarked" (a leader leaves no mark, so nobody sees that
    /// it died), "group-not-rewritten" (the next leader syncs without writing
    /// the frames again), "group-rewrite-once" (commits after the dead leader's
    /// do not remember that they must be), "group-end-unchecked" (whatever
    /// valid frames are there are written again), "group-failure-ignored" (a
    /// failed sync counts), "group-cut-unsettled" (a dead writer's frames are
    /// cut before the commits ahead of them are synced),
    /// "group-dead-finished" (a dead writer's shared commit counts as synced),
    /// "group-fence-completed" (recovery finishes a commit whose sync failed),
    /// "recover-not-kept" (the first open does not sync what it finds),
    /// "recover-keep-unsaid" (it goes on if it cannot open or read a WAL).
    pub var mutate: []const u8 = "";
    pub var syncs: u64 = 0;
    /// I/O error injection: with CWAL_FAIL_TAG (a comma-separated list of
    /// operation tags, see `shouldFail`) and CWAL_FAIL_AT=n, the nth matching
    /// operation fails; with CWAL_FAIL_STICKY=1 every later one fails too
    /// (a full or dying disk). CWAL_FAIL_KIND=full makes writes fail with
    /// SQLITE_FULL (ENOSPC) instead of SQLITE_IOERR_WRITE (EIO).
    /// CWAL_FAIL_ALSO (a comma-separated list of tags) fails the first
    /// operation with each of those tags as well, independently.
    pub var fail_tag: ?[]const u8 = null;
    var fail_also: ?[]const u8 = null;
    var also_done: u64 = 0;
    pub var fail_at: u64 = 0;
    pub var fail_sticky: bool = false;
    pub var fail_full: bool = false;
    pub var fail_seen: u64 = 0;
    var failures: u64 = 0;
    /// Test-only (CWAL_DEBUG=1): protocol decisions appended to
    /// `<main>-cwal-debug`.
    pub var debug: bool = false;
    /// Test-only crash coverage (Gate S S1, #370): with CWAL_COVER_DIR, each
    /// crash at an event or a named kill point, and each injected failure,
    /// leaves a file in that directory naming its kind, its tag and the call
    /// stack (`cover`), which scripts/crash-tag-coverage.py resolves to the
    /// durable steps every sweep reaches.
    var cover_dir: ?[*:0]const u8 = null;

    pub fn init() void {
        if (!hooks) return;
        cover_dir = os.getenv("CWAL_COVER_DIR");
        crash_at = envU64("CWAL_CRASH_AT") orelse 0;
        powerloss = (envU64("CWAL_POWERLOSS") orelse 0) != 0;
        if (powerloss) overlay.readDirSync();
        trace = (envU64("CWAL_TRACE") orelse 0) != 0;
        // With CWAL_CRASH_TAG (a comma-separated list), CWAL_CRASH_AT counts
        // only events with one of those tags.
        if (os.getenv("CWAL_CRASH_TAG")) |tag| crash_tag = std.mem.span(tag);
        if (os.getenv("CWAL_MUTATE")) |m| mutate = std.mem.span(m);
        debug = (envU64("CWAL_DEBUG") orelse 0) != 0;
        PowerLossOutcomes.initChild();
        // Round r of a power-loss sweep (`PowerLossRounds`) adds r << 32,
        // so round 0 is the sweep's own seed.
        const seed = (envU64("CWAL_SEED") orelse 1) +% (PowerLossRounds.round << 32);
        // Set, not mixed into the current value: a process may come here more
        // than once, and a second mix of the same seed would undo the first.
        rng = rng_start ^ (seed *% 0x2545f4914f6cdd1d);
        snap_model.seed(seed);
        if (os.getenv("CWAL_FAIL_TAG")) |tag| fail_tag = std.mem.span(tag);
        if (os.getenv("CWAL_FAIL_ALSO")) |tag| fail_also = std.mem.span(tag);
        fail_at = envU64("CWAL_FAIL_AT") orelse 0;
        fail_sticky = (envU64("CWAL_FAIL_STICKY") orelse 0) != 0;
        if (os.getenv("CWAL_FAIL_KIND")) |kind| fail_full = std.mem.eql(u8, std.mem.span(kind), "full");
    }

    /// Whether this operation must fail (see `fail_tag`). Tags: write-wal,
    /// write-db, write-other, sync-wal, sync-db, sync-other, truncate,
    /// read-wal, read-db, compare-read (recovery reads the database file to
    /// look for copies, #416), open-wal, reopen-wal (`OpenWal.reopen`), open-db, recover-truncate, recover-fsync,
    /// discard-truncate, discard-fsync, rollback-truncate, rollback-fsync,
    /// prep-sidecar-fsync (a prepare's sidecar sync, before its rename),
    /// prep-rollback (a prepare's rollback of a member after its sidecar
    /// was written, #410), prep-sidecar-open (EMFILE), prep-sidecar-read and
    /// prep-sidecar-alloc (reading a sidecar, #416). open-read-<error> and
    /// open-check-<error> are the readings of the set by an open, before it
    /// has the gate and then under it (#791, `cwal_set.failReading`). A prepare's directory
    /// steps are raw-dir-sync and prep-dir-op (`raw_file.Cell`). write-marker
    /// is the marker update of one member (#659), sync-snap the write of
    /// `-cwal-snap` to the disk (#631), live-sync the sync of a member's
    /// database file before it gets a stamp (`Conn.liveSynced`),
    /// member-status the size and times of one member's file (`Conn.stampOf`),
    /// scan-wal a read of a frame in the search for commits (`walScan`),
    /// recover-keep-open and recover-keep-read the open and the reading of a
    /// WAL that recovery writes again (`keepWal`), recover-keep-sync its sync,
    /// accept-changed the step of `acceptChanged` after a source's history is
    /// interrupted (#630), bind-commit-unreported the result of a bind's last
    /// commit, which is whole (#911).
    pub fn shouldFail(tag: []const u8) bool {
        if (!hooks) return false;
        if (fail_also) |also| {
            var it = std.mem.splitScalar(u8, also, ',');
            var i: u6 = 0;
            while (it.next()) |w| : (i += 1) {
                if (!std.mem.eql(u8, tag, w)) continue;
                const bit = @as(u64, 1) << i;
                if (@atomicRmw(u64, &also_done, .Or, bit, .seq_cst) & bit != 0) break;
                _ = @atomicRmw(u64, &failures, .Add, 1, .seq_cst);
                if (trace) std.debug.print("fail also {s}\n", .{tag});
                cover(if (fail_full) "enospc" else "eio", tag, true);
                return true;
            }
        }
        const want = fail_tag orelse return false;
        var it = std.mem.splitScalar(u8, want, ',');
        while (it.next()) |w| {
            if (!std.mem.eql(u8, tag, w)) continue;
            const n = @atomicRmw(u64, &fail_seen, .Add, 1, .seq_cst) + 1;
            if (fail_at == 0 or n < fail_at or (n > fail_at and !fail_sticky)) return false;
            _ = @atomicRmw(u64, &failures, .Add, 1, .seq_cst);
            if (trace) std.debug.print("fail {d} {s}\n", .{ n, tag });
            cover(if (fail_full) "enospc" else "eio", tag, true);
            return true;
        }
        return false;
    }

    /// Operations matching CWAL_FAIL_TAG so far, and how many were failed.
    pub fn failSeen() u64 {
        return @atomicLoad(u64, &fail_seen, .seq_cst);
    }

    pub fn failureCount() u64 {
        return @atomicLoad(u64, &failures, .seq_cst);
    }

    /// CWAL_MUTATE is a comma-separated list of test-only defects.
    pub fn mutated(name: []const u8) bool {
        if (!hooks) return false;
        var it = std.mem.tokenizeScalar(u8, mutate, ',');
        while (it.next()) |m| if (std.mem.eql(u8, m, name)) return true;
        return false;
    }

    pub fn count() u64 {
        return @atomicLoad(u64, &events, .seq_cst);
    }

    /// Events matching CWAL_CRASH_TAG so far.
    pub fn taggedCount() u64 {
        return @atomicLoad(u64, &tagged, .seq_cst);
    }

    pub fn event(tag: []const u8) void {
        if (!hooks) return;
        const n = @atomicRmw(u64, &events, .Add, 1, .seq_cst) + 1;
        if (trace) std.debug.print("event {d} {s}\n", .{ n, tag });
        if (crash_tag != null) crashTagged(tag) else if (crash_at != 0 and n == crash_at) crashAt(tag);
    }

    /// A crash point that only CWAL_CRASH_TAG selects. It is not an event,
    /// so untagged CWAL_CRASH_AT numbers stay as they were. Probes:
    /// commit-sync-first (a WAL sync in a cross-file commit before its
    /// window opens: no member has published), commit-sync-next (a WAL sync
    /// with the window open: earlier members have published, this one is
    /// durable but not published).
    pub fn probe(tag: []const u8) void {
        if (!hooks) return;
        if (trace) std.debug.print("probe {s}\n", .{tag});
        crashTagged(tag);
    }

    fn crashTagged(tag: []const u8) void {
        const want = crash_tag orelse return;
        var it = std.mem.splitScalar(u8, want, ',');
        while (it.next()) |w| {
            if (!std.mem.eql(u8, tag, w)) continue;
            if (@atomicRmw(u64, &tagged, .Add, 1, .seq_cst) + 1 == crash_at) crashAt(tag);
            return;
        }
    }

    /// A crash at an event or probe tagged `tag`.
    fn crashAt(tag: []const u8) noreturn {
        cover(if (powerloss) "powerloss" else "kill", tag, true);
        crash();
    }

    /// Records a crash or an injected failure for CWAL_COVER_DIR: one file
    /// per distinct kind, tag and call stack (offsets from the executable's
    /// base), created by the first process that reaches it. Its line is
    /// `kind tag base addresses...`, then `exe path`.
    pub fn cover(kind: []const u8, tag: []const u8, with_stack: bool) void {
        var path_buf: [1100]u8 = undefined;
        _ = coverAt(kind, tag, with_stack, &path_buf);
    }

    /// `cover`: the record's path in `path_buf` if this call created it.
    /// Inline, so that the stack it records has no frame of its own.
    inline fn coverAt(kind: []const u8, tag: []const u8, with_stack: bool, path_buf: *[1100]u8) ?[:0]const u8 {
        if (!hooks) return null;
        const dir = cover_dir orelse return null;
        var addresses: [24]usize = undefined;
        const frames: []const usize = if (with_stack) std.debug.captureCurrentStackTrace(.{}, &addresses).return_addresses else &.{};
        const base = std.process.getBaseAddress();
        var exe_buf: [1024]u8 = undefined;
        const exe = os.exePath(&exe_buf) orelse "?";
        var hash = std.hash.Fnv1a_64.init();
        hash.update(kind);
        hash.update(" ");
        hash.update(tag);
        hash.update(exe);
        for (frames) |a| hash.update(std.mem.asBytes(&(a -% base)));
        var text_buf: [2048]u8 = undefined;
        var w: std.Io.Writer = .fixed(&text_buf);
        w.print("{s} {s} {x}", .{ kind, tag, base }) catch return null;
        for (frames) |a| w.print(" {x}", .{a}) catch return null;
        w.print("\nexe {s}\n", .{exe}) catch return null;
        const path = std.fmt.bufPrintSentinel(path_buf, "{s}/{s}-{x:0>16}", .{ std.mem.span(dir), kind, hash.final() }, 0) catch return null;
        const fd = os.open(path, .{ .access = .write, .create = true, .exclusive = true }) catch return null;
        os.append(fd, w.buffered());
        os.close(fd);
        return path;
    }

    pub fn random() u64 {
        rng ^= rng << 13;
        rng ^= rng >> 7;
        rng ^= rng << 17;
        return rng;
    }

    pub fn crash() noreturn {
        if (powerloss) overlay.powerLoss();
        os.crash();
    }
};

/// Test builds only (Gate S S1, #370): the seed rounds of a power-loss
/// sweep. `-Dpowerloss-seeds=N` gives rounds 0 to N-1 and
/// `-Dpowerloss-shard=i/n` keeps the rounds r with r mod n = i-1. A sweep
/// runs once per round it keeps; a forked child inherits `round`, and the
/// power-loss model's seed is CWAL_SEED + (round << 32). Round 0 is the
/// sweep as it ran before rounds; a mutation run keeps only round 0, since
/// another seed need not catch it.
pub const PowerLossRounds = struct {
    const options = @import("cwal_options");
    /// The round a sweep runs now, which `fault.init` adds to the seed.
    pub var round: u64 = 0;
    /// `-Dpowerloss-scale=large` (S1 step 5): the sweeps' fixtures have 8
    /// members and commits of more than one page per member.
    pub const large = options.powerloss_large;
    /// Whether `round` belongs to a sweep (not a mutation run).
    pub var sweeping: bool = false;

    next_round: u64 = 0,
    /// Whether to run every round this build keeps, or round 0 once.
    sweep: bool,

    /// The rounds of a sweep: all rounds this build keeps when `power_loss`
    /// and the run has no mutation, otherwise round 0 alone.
    pub fn init(power_loss: bool, mutation: []const u8) PowerLossRounds {
        return .{ .sweep = power_loss and mutation.len == 0 };
    }

    /// The next round, set as `round`, or null after the last (`round` is
    /// then 0 again).
    pub fn next(rounds: *PowerLossRounds) ?u64 {
        const last: u64 = if (rounds.sweep) options.powerloss_seeds else 1;
        while (rounds.next_round < last) {
            const r = rounds.next_round;
            rounds.next_round += 1;
            if (rounds.sweep and r % options.powerloss_shards != options.powerloss_shard) continue;
            round = r;
            sweeping = rounds.sweep;
            if (rounds.sweep and options.powerloss_seeds > 1) std.debug.print("power-loss round {d} of {d}\n", .{ r + 1, options.powerloss_seeds });
            return r;
        }
        round = 0;
        sweeping = false;
        return null;
    }
};

/// Test builds only (Gate S S1 step 7, #370): every outcome of a small
/// power loss. A power-loss sweep samples one outcome per event and seed:
/// each unsynced write dropped, written, torn or scattered (`overlay`).
/// With `-Dpowerloss-exhaustive=N`, an event whose power loss leaves n
/// unsynced writes, 0 < n <= N, also runs once per outcome j < 4^n: write i
/// takes mode (j >> 2i) & 3. Where a torn write stops and which sectors a
/// scattered write keeps, and the metadata choices, still come from the
/// seed. The shards share the outcomes (j mod n = i-1), in the first round
/// each shard runs; mutation runs and kill-only runs have none.
///
/// A sweep runs each event as `while (outcomes.next()) { ... }`: the
/// sampled run first, then the outcomes, each a fresh scenario.
pub const PowerLossOutcomes = struct {
    const options = @import("cwal_options");
    const none = std.math.maxInt(u64);
    /// The outcome a child process applies at its power loss, or null.
    pub var outcome: ?u64 = null;
    /// The file a child leaves the count of unsynced writes of its power
    /// loss in, while a sweep asks for it.
    pub var report_path: ?[:0]const u8 = null;
    var report_buf: [64]u8 = undefined;
    /// `-Dpowerloss-exhaustive`; a test of this type sets it.
    pub var max_writes: u64 = options.powerloss_exhaustive;
    pub const shard = options.powerloss_shard;
    pub const shards = options.powerloss_shards;

    at: u64,
    started: bool = false,
    active: bool,
    count: u64 = 0,
    next_outcome: u64 = 0,

    /// The outcomes of event `at` (for the log).
    pub fn init(at: u64) PowerLossOutcomes {
        const active = hooks and max_writes > 0 and PowerLossRounds.sweeping and
            PowerLossRounds.round == options.powerloss_shard;
        return .{ .at = at, .active = active };
    }

    /// Whether to run the event once more: first the sampled run, then
    /// each outcome of this shard, as `outcome`.
    pub fn next(o: *PowerLossOutcomes) bool {
        if (!o.started) {
            o.started = true;
            outcome = null;
            if (o.active) startReport();
            return true;
        }
        if (!o.active) return false;
        if (o.count == 0) {
            const n = takeReport();
            // No unsynced write: the sampled run was the only outcome.
            if (n == none or n == 0 or n > max_writes) return o.stop();
            o.count = @as(u64, 1) << @intCast(2 * n);
            o.next_outcome = shard;
            std.debug.print("power-loss event {d}: {d} unsynced writes, all {d} outcomes\n", .{ o.at, n, o.count });
        }
        if (o.next_outcome >= o.count) return o.stop();
        outcome = o.next_outcome;
        o.next_outcome += shards;
        return true;
    }

    fn stop(o: *PowerLossOutcomes) bool {
        o.active = false;
        outcome = null;
        return false;
    }

    fn startReport() void {
        report_path = bufPrintZ(&report_buf, ".zig-cache/tmp/power-loss-{d}", .{os.processId()}) catch unreachable;
        os.unlink(report_path.?.ptr) catch {};
    }

    /// The unsynced writes of the last power loss, `none` when there was
    /// none.
    fn takeReport() u64 {
        const path = report_path orelse return none;
        report_path = null;
        const fd = os.open(path.ptr, .{}) catch return none;
        defer os.unlink(path.ptr) catch {};
        defer os.close(fd);
        var n: u64 = undefined;
        if (os.pread(fd, &n, @sizeOf(u64), 0) != @sizeOf(u64)) return none;
        return n;
    }

    /// In a child that shares no memory with the sweep.
    fn initChild() void {
        if (envU64("CWAL_OUTCOME")) |j| outcome = j;
        if (os.getenv("CWAL_OUTCOME_FILE")) |path| report_path = std.mem.span(path);
        if (envU64("CWAL_ROUND")) |r| PowerLossRounds.round = r;
    }

    /// At a power loss: the mode of unsynced write `i`, and the count
    /// for the sweep.
    fn mode(i: u64) ?u64 {
        const j = outcome orelse return null;
        // Test mutation: an outcome run samples like any other.
        if (fault.mutated("pl-outcome-ignored")) return null;
        return if (i < 32) (j >> @intCast(2 * i)) & 3 else 0;
    }

    var sub_rng: u64 = 0;

    /// In an outcome run: where a torn write stops and which sectors a
    /// scattered one keeps, from a stream of the outcome's own, so that
    /// the seed's stream draws the same in every outcome.
    fn random() ?u64 {
        const j = outcome orelse return null;
        if (sub_rng == 0) sub_rng = (j +% 1) *% 0x9e3779b97f4a7c15;
        sub_rng ^= sub_rng << 13;
        sub_rng ^= sub_rng >> 7;
        sub_rng ^= sub_rng << 17;
        return sub_rng;
    }

    fn report(n: u64) void {
        const path = report_path orelse return;
        const fd = os.open(path.ptr, .{ .access = .write, .create = true, .truncate = true }) catch @panic("power-loss outcomes: report");
        defer os.close(fd);
        if (os.pwrite(fd, &n, @sizeOf(u64), 0) != @sizeOf(u64)) @panic("power-loss outcomes: report");
    }
};

/// Power-loss model. While enabled, writes stay in memory until the file is
/// synced, as if they sat in a volatile cache. A crash persists a random
/// subset of them: each is dropped, written, torn to a prefix at 512-byte
/// granularity, or scattered (each 512-byte sector written or not), so
/// unsynced writes can be lost, reordered or torn. Metadata is volatile
/// too, until the operation SQLite or the protocol uses to make it durable:
/// a truncation until the file is synced (a crash may restore the cut
/// bytes); a new file's directory entry until its directory is synced (a
/// crash may remove the file); a deletion likewise (a crash may bring the
/// file back). SQLite syncs the directory at a new WAL's first sync and
/// never when it deletes a WAL. A sync that fails (injected) persists some
/// of the file's pending writes and keeps the rest only in this process's
/// view, never on disk, as Linux may after a writeback error. Single-threaded
/// use only: power-loss runs use one writer process. `-cwal-snap`, written
/// through a shared mapping, has a model of its own (`snap_model`).
///
/// CWAL_PL_DIRSYNC sets what a directory sync makes durable (#302):
/// `durable` (the default, Linux) as above; `darwin`, where SQLite's
/// directory sync is a plain fsync, which hands the directory's entry
/// changes to the drive's volatile cache only, and the next F_FULLFSYNC of
/// any file (every sync this model sees) flushes that cache, while Zova's
/// own directory syncs are F_FULLFSYNC; `darwin-fallback`, as `darwin`, but
/// F_FULLFSYNC on a directory fails and Zova's directory syncs fall back
/// to a plain fsync; `never` (a negative control), where SQLite's
/// directory sync never makes anything durable.
const overlay = struct {
    const DirSync = enum { durable, darwin, darwin_fallback, never };
    var dir_mode: DirSync = .durable;

    fn readDirSync() void {
        const value = std.mem.span(os.getenv("CWAL_PL_DIRSYNC") orelse return);
        dir_mode = if (std.mem.eql(u8, value, "darwin"))
            .darwin
        else if (std.mem.eql(u8, value, "darwin-fallback"))
            .darwin_fallback
        else if (std.mem.eql(u8, value, "never"))
            .never
        else if (std.mem.eql(u8, value, "durable"))
            .durable
        else
            @panic("CWAL_PL_DIRSYNC: durable, darwin, darwin-fallback or never");
    }

    const Pending = struct { offset: i64, data: []u8 };
    const Slot = struct {
        path: [:0]u8,
        pending: std.ArrayList(Pending) = .empty,
        /// Writes a failed sync did not persist: visible here, never on disk.
        ghosts: std.ArrayList(Pending) = .empty,
        /// An unsynced truncation: the bytes it cut.
        undo: ?Pending = null,
        /// The directory entry was created and its directory not synced since.
        created: bool = false,
        /// Deleted without a directory sync: the file, renamed aside.
        deleted: ?[:0]u8 = null,
        /// The creation or deletion reached the drive's cache through a
        /// plain fsync of its directory, not stable storage (#302).
        handed: bool = false,
        /// What a dead process wrote and did not sync (`leftUnsynced`).
        before: ?Before = null,
    };
    /// A crash restores `data` at `offset` and the file's size `size`,
    /// until a sync makes the later bytes durable. `clean`: that process's
    /// sync failed and the kernel dropped the dirty state, so only a sync
    /// after the bytes are written again does.
    const Before = struct { offset: i64, data: []const u8, size: i64, clean: bool };
    var slots: std.ArrayList(Slot) = .empty;
    const allocator = std.heap.c_allocator;
    /// What the last power loss did, for CWAL_PL_LOG.
    var lost_entries: u64 = 0;
    /// Of the entry changes a crash lost or undid: those a plain directory
    /// fsync had handed to the drive's cache (#302).
    var handed_lost: u64 = 0;
    var revived: u64 = 0;
    var undone_truncates: u64 = 0;
    var scattered: u64 = 0;
    var ghost_writes: u64 = 0;
    var unsynced_writes: u64 = 0;

    fn find(path: []const u8, create: bool) ?*Slot {
        for (slots.items) |*slot| if (std.mem.eql(u8, slot.path, path)) return slot;
        if (!create) return null;
        const owned = allocator.dupeSentinel(u8, path, 0) catch @panic("oom");
        slots.append(allocator, .{ .path = owned }) catch @panic("oom");
        return &slots.items[slots.items.len - 1];
    }

    fn add(path: []const u8, offset: i64, bytes: []const u8) void {
        const slot = find(path, true).?;
        if (slot.before) |*b| if (offset <= b.offset and offset + @as(i64, @intCast(bytes.len)) > b.offset) {
            b.clean = false;
        };
        // A new write replaces what a failed sync left of the same bytes.
        var i: usize = 0;
        while (i < slot.ghosts.items.len) {
            const g = slot.ghosts.items[i];
            if (g.offset >= offset and g.offset + @as(i64, @intCast(g.data.len)) <= offset + @as(i64, @intCast(bytes.len))) {
                allocator.free(g.data);
                _ = slot.ghosts.orderedRemove(i);
            } else i += 1;
        }
        const copy = allocator.dupe(u8, bytes) catch @panic("oom");
        slot.pending.append(allocator, .{ .offset = offset, .data = copy }) catch @panic("oom");
    }

    fn hasWrites(slot: *Slot) bool {
        return slot.pending.items.len != 0 or slot.ghosts.items.len != 0;
    }

    fn maxEnd(slot: *Slot) i64 {
        var end: i64 = 0;
        for ([_][]Pending{ slot.ghosts.items, slot.pending.items }) |list| {
            for (list) |p| end = @max(end, p.offset + @as(i64, @intCast(p.data.len)));
        }
        return end;
    }

    fn applyTo(slot: *Slot, buffer: []u8, offset: i64) void {
        for ([_][]Pending{ slot.ghosts.items, slot.pending.items }) |list| {
            for (list) |p| {
                const start = @max(offset, p.offset);
                const end = @min(offset + @as(i64, @intCast(buffer.len)), p.offset + @as(i64, @intCast(p.data.len)));
                if (start >= end) continue;
                const dst = buffer[@intCast(start - offset)..@intCast(end - offset)];
                @memcpy(dst, p.data[@intCast(start - p.offset)..@intCast(end - p.offset)]);
            }
        }
    }

    fn writeRaw(path: [:0]const u8, offset: i64, bytes: []const u8) void {
        const fd = os.open(renamedTo(path), .{ .access = .write }) catch return;
        defer os.close(fd);
        _ = os.pwrite(fd, bytes.ptr, bytes.len, offset);
    }

    fn truncateRaw(path: [:0]const u8, size: i64) void {
        const fd = os.open(renamedTo(path), .{ .access = .write }) catch return;
        defer os.close(fd);
        os.truncate(fd, @intCast(size)) catch {};
    }

    fn freeList(list: *std.ArrayList(Pending)) void {
        for (list.items) |p| allocator.free(p.data);
        list.clearRetainingCapacity();
    }

    fn flush(path: []const u8) void {
        const slot = find(path, false) orelse return;
        for (slot.pending.items) |p| writeRaw(slot.path, p.offset, p.data);
        freeList(&slot.pending);
    }

    fn discard(path: []const u8) void {
        const slot = find(path, false) orelse return;
        freeList(&slot.pending);
        freeList(&slot.ghosts);
    }

    /// An injected sync failure: some pending writes reach the disk, the
    /// rest stay visible to this process only.
    fn failSync(path: []const u8) void {
        const slot = find(path, false) orelse return;
        if (slot.before) |*b| b.clean = true;
        for (slot.pending.items) |p| {
            if (fault.random() % 2 == 0) {
                writeRaw(slot.path, p.offset, p.data);
                allocator.free(p.data);
            } else {
                slot.ghosts.append(allocator, p) catch @panic("oom");
                ghost_writes += 1;
            }
        }
        slot.pending.clearRetainingCapacity();
    }

    /// A successful sync: the file's truncation is durable, and with
    /// `dir_sync` (SQLite's directory sync after the file's) so is every
    /// directory change in its directory.
    fn synced(path: []const u8, dir_sync: bool) void {
        if (find(path, false)) |slot| {
            if (slot.undo) |u| allocator.free(u.data);
            slot.undo = null;
            if (slot.before) |b| if (!b.clean) {
                slot.before = null;
            };
        }
        // On Darwin every file sync this model sees is F_FULLFSYNC, which
        // flushes the drive's cache; SQLite syncs the directory after it.
        cacheFlushed();
        if (dir_sync) dirSynced(path);
    }

    fn dirName(path: []const u8) []const u8 {
        const slash = os.lastSeparator(path) orelse return ".";
        return path[0..slash];
    }

    /// SQLite synced the directory that holds `path`: a plain fsync on
    /// Darwin, which ignores `PRAGMA fullfsync` there (#302).
    fn dirSynced(path: []const u8) void {
        switch (dir_mode) {
            .durable => syncedDir(dirName(path)),
            .darwin, .darwin_fallback => handedDir(dirName(path)),
            .never => {},
        }
    }

    /// Zova synced directory `dir` itself: F_FULLFSYNC on Darwin, with a
    /// plain fsync as the fallback.
    fn ownDirSynced(dir: []const u8) void {
        switch (dir_mode) {
            .durable => syncedDir(dir),
            .darwin, .never => {
                cacheFlushed();
                syncedDir(dir);
            },
            .darwin_fallback => handedDir(dir),
        }
    }

    /// A plain fsync of directory `dir` on Darwin: its entry changes so far
    /// reach the drive's volatile cache, and a crash before the next cache
    /// flush may still lose them.
    fn handedDir(dir: []const u8) void {
        for (dir_ops.items) |*op| {
            if (std.mem.eql(u8, op.dir, dir)) op.handed = true;
        }
        for (slots.items) |*slot| {
            if (std.mem.eql(u8, dirName(slot.path), dir) and (slot.created or slot.deleted != null)) slot.handed = true;
        }
    }

    /// The drive flushed its cache (F_FULLFSYNC of any file): every entry
    /// change a plain directory fsync handed to it is durable.
    fn cacheFlushed() void {
        if (dir_mode == .durable) return;
        var removed: std.ArrayList([:0]u8) = .empty;
        defer {
            for (removed.items) |dir| allocator.free(dir);
            removed.deinit(allocator);
        }
        var i: usize = 0;
        while (i < dir_ops.items.len) {
            const op = &dir_ops.items[i];
            if (!op.handed) {
                i += 1;
                continue;
            }
            if (op.kind == .rmdir) removed.append(allocator, dupeZ(op.path)) catch @panic("oom");
            freeOp(op, false);
            _ = dir_ops.orderedRemove(i);
        }
        // A removed directory's own changes went before its removal.
        for (removed.items) |dir| dirOpsSynced(dir);
        for (slots.items) |*slot| {
            if (!slot.handed) continue;
            slot.handed = false;
            slot.created = false;
            if (slot.deleted) |saved| {
                os.unlink(saved) catch {};
                allocator.free(saved);
                slot.deleted = null;
            }
        }
    }

    /// A successful sync of directory `dir`: every entry change in it is
    /// durable.
    fn syncedDir(dir: []const u8) void {
        dirOpsSynced(dir);
        for (slots.items) |*slot| {
            if (!std.mem.eql(u8, dirName(slot.path), dir)) continue;
            slot.created = false;
            slot.handed = false;
            if (slot.deleted) |saved| {
                os.unlink(saved) catch {};
                allocator.free(saved);
                slot.deleted = null;
            }
        }
    }

    fn created(path: []const u8) void {
        const slot = find(path, true).?;
        slot.created = true;
        slot.handed = false;
    }

    /// Before truncating `path` to `size` (earlier writes already flushed):
    /// keep the bytes a crash before the next sync may bring back. Two
    /// unsynced truncations are lost or kept together.
    fn truncating(path: []const u8, size: i64) void {
        const slot = find(path, true).?;
        var i: usize = 0;
        while (i < slot.ghosts.items.len) {
            const g = &slot.ghosts.items[i];
            if (g.offset >= size) {
                allocator.free(g.data);
                _ = slot.ghosts.swapRemove(i);
                continue;
            }
            const end = g.offset + @as(i64, @intCast(g.data.len));
            if (end > size) g.data = g.data[0..@intCast(size - g.offset)];
            i += 1;
        }
        const fd = os.open(renamedTo(slot.path), .{}) catch return;
        defer os.close(fd);
        var end = fileSize(fd) orelse return;
        if (slot.undo) |u| {
            if (size >= u.offset) return;
            end = u.offset;
        }
        if (end <= size) return;
        const cut = allocator.alloc(u8, @intCast(end - size)) catch @panic("oom");
        if (os.pread(fd, cut.ptr, cut.len, size) != cut.len) {
            allocator.free(cut);
            return;
        }
        if (slot.undo) |u| {
            const joined = std.mem.concat(allocator, u8, &.{ cut, u.data }) catch @panic("oom");
            allocator.free(cut);
            allocator.free(u.data);
            slot.undo = .{ .offset = size, .data = joined };
        } else slot.undo = .{ .offset = size, .data = cut };
    }

    /// Before truncating `path` to `size` with writes still held: the held
    /// writes past `size` go with the cut, the rest stay held (a
    /// truncation does not make them durable), and the bytes it cuts on
    /// disk may come back at a crash before the next sync.
    fn truncatingHeld(path: []const u8, size: i64) void {
        const slot = find(path, true).?;
        var i: usize = 0;
        while (i < slot.pending.items.len) {
            const p = &slot.pending.items[i];
            if (p.offset >= size) {
                allocator.free(p.data);
                _ = slot.pending.orderedRemove(i);
                continue;
            }
            if (p.offset + @as(i64, @intCast(p.data.len)) > size) p.data = p.data[0..@intCast(size - p.offset)];
            i += 1;
        }
        truncating(path, size);
    }

    /// Delete `path` as a file system without a directory sync would: the
    /// file is renamed aside and may come back at a crash. Returns the
    /// unix VFS result for a missing file.
    fn delete(path: [:0]const u8, sync_dir: c_int) c_int {
        if (!os.exists(path)) return unix_vfs.*.xDelete.?(unix_vfs, path.ptr, sync_dir);
        const slot = find(path, true).?;
        freeList(&slot.pending);
        freeList(&slot.ghosts);
        if (slot.undo) |u| allocator.free(u.data);
        slot.undo = null;
        slot.handed = false;
        if (slot.created or slot.deleted != null) {
            // Its creation was never durable: at a crash the older file (if
            // a deletion before it was not durable either) or nothing.
            os.unlink(path) catch {};
            slot.created = false;
        } else {
            const saved = std.fmt.allocPrintSentinel(allocator, "{s}-cwal-deleted", .{path}, 0) catch @panic("oom");
            os.rename(path, saved) catch {
                allocator.free(saved);
                return c.SQLITE_IOERR_DELETE;
            };
            slot.deleted = saved;
        }
        if (sync_dir & 1 != 0) dirSynced(path);
        return c.SQLITE_OK;
    }

    /// A directory entry change outside SQLite that no sync of its directory
    /// has made durable yet: the protection steps and the replication state
    /// directory (protect.zig, repl_state.zig `File.create`; #369 A2). A
    /// crash keeps a random prefix of each directory's changes, in order,
    /// and undoes the rest; an rmdir kept keeps every change inside the
    /// directory. Renames stay within one directory.
    const DirOp = struct {
        kind: enum { create, rename, unlink, mkdir, rmdir },
        /// The directory holding the entry.
        dir: [:0]u8,
        /// The entry (a rename's new name, the directory itself for mkdir
        /// and rmdir).
        path: [:0]u8,
        /// A rename's old name.
        from: ?[:0]u8 = null,
        /// Moved aside: the file an unlink removed, or the one a rename
        /// replaced. It leaves the directory, so an rmdir after the unlink
        /// works.
        saved: ?[:0]u8 = null,
        kept: bool = false,
        /// As `Slot.handed`.
        handed: bool = false,
    };
    var dir_ops: std.ArrayList(DirOp) = .empty;
    /// Every rename `opRename` made, in order, for the life of the process:
    /// a file SQLite keeps open across one (a WAL that protect.zig renames)
    /// keeps its old name in its slot, and its held writes go to the file
    /// under its new name.
    const Renamed = struct { from: [:0]u8, to: [:0]u8 };
    var renames: std.ArrayList(Renamed) = .empty;

    /// The name of the file a slot named `path` now has.
    fn renamedTo(path: [:0]const u8) [:0]const u8 {
        var out = path;
        for (renames.items) |r| {
            if (std.mem.eql(u8, out, r.from)) out = r.to;
        }
        return out;
    }
    var asides: u64 = 0;
    var undone_dir_ops: u64 = 0;

    fn dupeZ(bytes: []const u8) [:0]u8 {
        return allocator.dupeSentinel(u8, bytes, 0) catch @panic("oom");
    }

    /// A name for a file moved aside: in the directory above the entry's,
    /// so the entry's directory can still be removed.
    fn asidePath(path: []const u8) [:0]u8 {
        asides += 1;
        return std.fmt.allocPrintSentinel(allocator, "{s}/cwal-aside-{d}-{d}", .{ dirName(dirName(path)), os.processId(), asides }, 0) catch @panic("oom");
    }

    fn record(op: DirOp) void {
        dir_ops.append(allocator, op) catch @panic("oom");
    }

    fn freeOp(op: *DirOp, keep_saved: bool) void {
        if (op.saved) |s| {
            if (!keep_saved) os.unlink(s) catch {};
            allocator.free(s);
        }
        if (op.from) |f| allocator.free(f);
        allocator.free(op.path);
        allocator.free(op.dir);
    }

    fn opCreated(path: []const u8) void {
        record(.{ .kind = .create, .dir = dupeZ(dirName(path)), .path = dupeZ(path) });
        // A new file under a name an earlier file was renamed from (an
        // archive's temporary name): writes to that name are its own.
        var i: usize = 0;
        while (i < renames.items.len) {
            const r = renames.items[i];
            if (!std.mem.eql(u8, r.from, path)) {
                i += 1;
                continue;
            }
            allocator.free(r.from);
            allocator.free(r.to);
            _ = renames.orderedRemove(i);
        }
    }

    fn opRename(from: [:0]const u8, to: [:0]const u8) os.Error!void {
        const saved: ?[:0]u8 = if (os.exists(to)) asidePath(to) else null;
        errdefer if (saved) |s| allocator.free(s);
        if (saved) |s| try os.link(to, s);
        errdefer if (saved) |s| os.unlink(s) catch {};
        try os.rename(from, to);
        record(.{ .kind = .rename, .dir = dupeZ(dirName(to)), .path = dupeZ(to), .from = dupeZ(from), .saved = saved });
        renames.append(allocator, .{ .from = dupeZ(from), .to = dupeZ(to) }) catch @panic("oom");
    }

    fn opUnlink(path: [:0]const u8) os.Error!void {
        const aside = asidePath(path);
        errdefer allocator.free(aside);
        try os.rename(path, aside);
        record(.{ .kind = .unlink, .dir = dupeZ(dirName(path)), .path = dupeZ(path), .saved = aside });
    }

    fn opDir(kind: @FieldType(DirOp, "kind"), dir: [:0]const u8) void {
        record(.{ .kind = kind, .dir = dupeZ(dirName(dir)), .path = dupeZ(dir) });
    }

    /// `dir` was synced: its entry changes are durable, and so is
    /// everything inside a directory whose removal is.
    fn dirOpsSynced(dir: []const u8) void {
        var i: usize = 0;
        while (i < dir_ops.items.len) {
            const op = &dir_ops.items[i];
            if (std.mem.eql(u8, op.dir, dir) and op.kind == .rmdir) dirOpsSynced(op.path);
            if (!std.mem.eql(u8, op.dir, dir)) {
                i += 1;
                continue;
            }
            freeOp(op, false);
            _ = dir_ops.orderedRemove(i);
        }
    }

    /// Remove `dir` and what it holds (an undone mkdir).
    fn removeTree(dir: [:0]const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    }

    /// At a crash: keep a random prefix of each directory's pending entry
    /// changes, then undo the rest, the latest first.
    fn dirOpsLost() void {
        for (dir_ops.items, 0..) |*op, i| {
            // The first change of this directory picks its prefix.
            var first = true;
            for (dir_ops.items[0..i]) |prev| if (std.mem.eql(u8, prev.dir, op.dir)) {
                first = false;
                break;
            };
            if (!first) continue;
            var count: u64 = 0;
            for (dir_ops.items[i..]) |o| count += @intFromBool(std.mem.eql(u8, o.dir, op.dir));
            var keep = fault.random() % (count + 1);
            for (dir_ops.items[i..]) |*o| {
                if (keep == 0) break;
                if (!std.mem.eql(u8, o.dir, op.dir)) continue;
                o.kept = true;
                keep -= 1;
            }
        }
        // A removed directory was empty: what it held went before it.
        for (dir_ops.items) |op| if (op.kind == .rmdir and op.kept) {
            for (dir_ops.items) |*o| if (std.mem.eql(u8, o.dir, op.path)) {
                o.kept = true;
            };
        };
        var i = dir_ops.items.len;
        while (i > 0) {
            i -= 1;
            const op = &dir_ops.items[i];
            if (op.kept) {
                freeOp(op, false);
                continue;
            }
            undone_dir_ops += 1;
            if (op.handed) handed_lost += 1;
            switch (op.kind) {
                .create => must(os.unlink(op.path), op.path),
                .rename => {
                    must(os.rename(op.path, op.from.?), op.path);
                    if (op.saved) |s| must(os.rename(s, op.path), op.path);
                },
                .unlink => must(os.rename(op.saved.?, op.path), op.path),
                .mkdir => removeTree(op.path),
                .rmdir => os.mkdir(op.path) catch {},
            }
            freeOp(op, true);
        }
        dir_ops.clearRetainingCapacity();
    }

    fn flushAll() void {
        for (dir_ops.items) |*op| freeOp(op, false);
        dir_ops.clearRetainingCapacity();
        for (slots.items) |*slot| {
            flush(slot.path);
            // A failed sync's writes never reach the disk.
            freeList(&slot.ghosts);
            if (slot.deleted) |saved| {
                os.unlink(saved) catch {};
                allocator.free(saved);
                slot.deleted = null;
            }
        }
    }

    /// A step of a crash that must happen: skipped, the sweep would count a
    /// loss that it did not make. An entry that is already gone is fine.
    fn must(result: os.Error!void, path: []const u8) void {
        result catch |err| if (err != error.NotFound) {
            std.debug.print("power-loss model: {s}: {t}\n", .{ path, err });
            os.exit(70);
        };
    }

    fn powerLoss() void {
        for (slots.items) |*slot| {
            if (slot.deleted) |saved| {
                if (fault.random() % 2 == 0) {
                    // The deletion (and any re-creation) is lost.
                    must(os.rename(saved, slot.path), slot.path);
                    revived += 1;
                    if (slot.handed) handed_lost += 1;
                    continue;
                }
                must(os.unlink(saved), saved);
            }
            if (slot.created and fault.random() % 3 == 0) {
                must(os.unlink(slot.path), slot.path);
                lost_entries += 1;
                if (slot.handed) handed_lost += 1;
                continue;
            }
            if (slot.before) |b| {
                writeRaw(slot.path, b.offset, b.data);
                truncateRaw(slot.path, b.size);
            }
            if (slot.undo) |u| {
                if (fault.random() % 2 == 0) {
                    writeRaw(slot.path, u.offset, u.data);
                    undone_truncates += 1;
                }
            }
            for (slot.pending.items) |p| {
                const i = unsynced_writes;
                unsynced_writes += 1;
                // Drawn in every run, so that an outcome run
                // (`PowerLossOutcomes`) makes the seed's other choices.
                const drawn = fault.random() % 4;
                switch (PowerLossOutcomes.mode(i) orelse drawn) {
                    0 => {},
                    1 => writeRaw(slot.path, p.offset, p.data),
                    2 => {
                        const sectors = (p.data.len + 511) / 512;
                        const keep = @min(p.data.len, (PowerLossOutcomes.random() orelse fault.random()) % (sectors + 1) * 512);
                        writeRaw(slot.path, p.offset, p.data[0..keep]);
                    },
                    else => {
                        var s: usize = 0;
                        while (s < p.data.len) : (s += 512) {
                            if ((PowerLossOutcomes.random() orelse fault.random()) % 2 == 0) writeRaw(slot.path, p.offset + @as(i64, @intCast(s)), p.data[s..@min(p.data.len, s + 512)]);
                        }
                        scattered += 1;
                    },
                }
            }
        }
        PowerLossOutcomes.report(unsynced_writes);
        dirOpsLost();
        // After the files above: the model of `-cwal-snap` draws from a
        // random stream of its own.
        snap_model.powerLoss();
        if (os.getenv("CWAL_PL_LOG")) |log_path| {
            if (os.open(log_path, .{ .access = .write, .create = true, .append = true })) |fd| {
                var buf: [256]u8 = undefined;
                const line = std.fmt.bufPrint(&buf, "pl unsynced_writes={d} lost_entries={d} revived={d} undone_truncates={d} scattered={d} ghosts={d} undone_dir_ops={d} handed_lost={d} failures={d} snap_pages_older={d}\n", .{ unsynced_writes, lost_entries, revived, undone_truncates, scattered, ghost_writes, undone_dir_ops, handed_lost, fault.failureCount(), snap_model.older_pages }) catch "";
                os.append(fd, line);
                os.close(fd);
            } else |_| {}
        }
    }
};

/// Test builds only (#304): the power-loss model renames and deletes files
/// that this process has open. Windows refuses that for a file that SQLite
/// opened, without FILE_SHARE_DELETE, so SQLite's opens get it while the
/// model is on.
const share_delete = struct {
    const w = std.os.windows;
    const CreateFile = fn ([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?w.HANDLE) callconv(.winapi) w.HANDLE;
    var create_file: ?*const CreateFile = null;

    fn install() void {
        if (builtin.os.tag != .windows or create_file != null) return;
        create_file = @ptrCast(unix_vfs.*.xGetSystemCall.?(unix_vfs, "CreateFileW"));
        std.debug.assert(unix_vfs.*.xSetSystemCall.?(unix_vfs, "CreateFileW", @ptrCast(&open)) == c.SQLITE_OK);
    }

    fn open(path: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?w.HANDLE) callconv(.winapi) w.HANDLE {
        const share_delete_flag = 0x4;
        return create_file.?(path, access, if (fault.powerLoss()) share | share_delete_flag else share, security, disposition, flags, template);
    }
};

/// Test builds only (#567): the power-loss model of `-cwal-snap`, which
/// the set's handles write through a shared mapping that the VFS, and so
/// `overlay`, never sees. Writeback stores each of the mapping's OS pages
/// at any time and in any order, so after a power loss each 4 KiB page may
/// be its last synced version (`Conn.syncSnap`) or any version written
/// since. A later open can be misled (#561) only by a version with the
/// clean-close flag set or new member stamps: the last handle's clean close
/// (`Conn.close`) and the end of an alone open (`Conn.recoverAlone`).
/// Between them the flag stays clear, which costs a marker read at most.
///
/// The candidates are kept in the file's tail, past the shared page, so
/// that every process of the set sees them and they go with the file
/// (a lost creation, a deletion): a header at `snap_page_size`, then the
/// versions, the synced one first and then those written since, oldest
/// first. A power loss leaves each OS page as it is now or as one of the
/// candidates, chosen with a random stream of its own, so that a seed gives
/// the other files the same images as before this model. The page that
/// results is then the synced version. A process models only the
/// `-cwal-snap` files it opened.
const snap_model = struct {
    const os_page = 4096;
    /// Versions kept. When full, the oldest written version goes: enough for
    /// the last clean close to stay through a session of a few checkpoints.
    const max_versions = 16;
    const magic: u32 = 0x4c444d53;
    const Header = extern struct { magic: u32, count: u32 };
    const Page = [snap_page_size]u8;

    var rng: u64 = 1;
    /// `-cwal-snap` files this process opened, and how many of its
    /// handles have each open now.
    var paths: std.ArrayList(Known) = .empty;
    const Known = struct { path: [:0]u8, open: u32 };
    /// OS pages the last power loss left older than the mapping, for
    /// CWAL_PL_LOG.
    var older_pages: u64 = 0;

    /// From the power-loss seed, as `fault.rng`.
    fn seed(value: u64) void {
        rng = (value *% 0x9e3779b97f4a7c15) ^ 0x6a09e667f3bcc909;
        if (rng == 0) rng = 1;
    }

    fn random() u64 {
        rng ^= rng << 13;
        rng ^= rng >> 7;
        rng ^= rng << 17;
        return rng;
    }

    fn versionAt(i: usize) i64 {
        return @intCast((2 + i) * snap_page_size);
    }

    /// The number of versions in the tail, null if it has none.
    fn count(fd: c_int) ?usize {
        var header: Header = undefined;
        if (os.pread(fd, &header, @sizeOf(Header), snap_page_size) != @sizeOf(Header)) return null;
        if (header.magic != magic or header.count == 0 or header.count > max_versions) return null;
        return header.count;
    }

    fn setCount(fd: c_int, n: usize) void {
        const header: Header = .{ .magic = magic, .count = @intCast(n) };
        _ = os.pwrite(fd, &header, @sizeOf(Header), snap_page_size);
    }

    fn pageOf(page: *const SnapPage) *const Page {
        return @ptrCast(page);
    }

    /// `-cwal-snap` of the set whose main file is `main`, open as `fd` and
    /// mapped as `page`. `created`: it had no page before this open.
    fn opened(main: []const u8, fd: c_int, page: *const SnapPage, created: bool) void {
        if (find(main)) |known| {
            known.open += 1;
        } else {
            var buf: [1100]u8 = undefined;
            const path = bufPrintZ(&buf, "{s}-cwal-snap", .{main}) catch return;
            paths.append(overlay.allocator, .{ .path = overlay.dupeZ(path), .open = 1 }) catch @panic("oom");
        }
        if (created or count(fd) == null) synced(fd, page);
    }

    /// A handle of this process closed the `-cwal-snap` of `main`.
    fn closed(main: []const u8) void {
        if (find(main)) |known| known.open -|= 1;
    }

    fn find(main: []const u8) ?*Known {
        var buf: [1100]u8 = undefined;
        const path = bufPrintZ(&buf, "{s}-cwal-snap", .{main}) catch return null;
        for (paths.items) |*known| {
            if (std.mem.eql(u8, known.path, path)) return known;
        }
        return null;
    }

    /// The mapping reached the disk: it is the only version.
    fn synced(fd: c_int, page: *const SnapPage) void {
        syncedImage(fd, pageOf(page));
    }

    fn syncedImage(fd: c_int, image: *const Page) void {
        if (os.pwrite(fd, image, image.len, versionAt(0)) != image.len) return;
        setCount(fd, 1);
    }

    /// A version that writeback may have stored.
    fn written(fd: c_int, page: *const SnapPage) void {
        const n = count(fd) orelse return synced(fd, page);
        var last = n;
        if (n == max_versions) {
            var older: Page = undefined;
            for (2..n) |i| {
                if (os.pread(fd, &older, older.len, versionAt(i)) != older.len) return;
                if (os.pwrite(fd, &older, older.len, versionAt(i - 1)) != older.len) return;
            }
            last = n - 1;
        }
        if (os.pwrite(fd, pageOf(page), snap_page_size, versionAt(last)) != snap_page_size) return;
        setCount(fd, last + 1);
    }

    /// Only files the crashing process has open: a set it does not have
    /// open is a set the simulated machine does not write, and the model
    /// leaves its file alone, as the engine does.
    fn powerLoss() void {
        for (paths.items) |known| {
            if (known.open == 0) continue;
            const path = known.path;
            const fd = os.open(path, .{ .access = .read_write }) catch continue;
            defer os.close(fd);
            const n = count(fd) orelse continue;
            var image: Page = undefined;
            if (os.pread(fd, &image, image.len, 0) != image.len) continue;
            if (!fault.mutated("snap-model-off")) {
                var at: usize = 0;
                while (at < image.len) : (at += os_page) {
                    // `n`: the page as it is now.
                    const pick = random() % (n + 1);
                    if (pick == n) continue;
                    var older: [os_page]u8 = undefined;
                    if (os.pread(fd, &older, os_page, versionAt(pick) + @as(i64, @intCast(at))) != os_page) continue;
                    if (!std.mem.eql(u8, &older, image[at..][0..os_page])) older_pages += 1;
                    @memcpy(image[at..][0..os_page], &older);
                }
                _ = os.pwrite(fd, &image, image.len, 0);
            }
            syncedImage(fd, &image);
        }
    }
};

/// Test builds only: the fault model for a file this process writes
/// through its own descriptor, not through SQLite (the replication state
/// file, #361 A2). Callers reach it only when `hooks` is set.
pub const raw_file = struct {
    const PathBuf = os.PathBuf;

    /// `path` as the power-loss model names files: its directory's real
    /// path (absolute, symlinks resolved, as SQLite names a database file)
    /// and its last component, so that every caller's name for a file or a
    /// directory is the same key: with the system's separator, as SQLite and
    /// `os.fdPath` give it. `path` itself when its directory does not
    /// resolve.
    fn modelPath(path: [:0]const u8, buf: *PathBuf) [:0]const u8 {
        if (!fault.powerLoss()) return path;
        const slash = os.lastSeparator(path);
        var dir_buf: PathBuf = undefined;
        const dir = bufPrintZ(&dir_buf, "{s}", .{if (slash) |i| (if (i == 0) "/" else path[0..i]) else "."}) catch return path;
        var real: PathBuf = undefined;
        const r = os.realPath(dir, &real) orelse return path;
        const base = if (slash) |i| path[i + 1 ..] else path;
        const sep = os.separators[0..1];
        return bufPrintZ(buf, "{s}{s}{s}", .{ r, if (std.mem.endsWith(u8, r, sep)) "" else sep, base }) catch path;
    }

    /// Directory `dir` as the power-loss model names it.
    fn modelDir(dir: [:0]const u8, buf: *PathBuf) [:0]const u8 {
        if (!fault.powerLoss()) return dir;
        return os.realPath(dir, buf) orelse dir;
    }

    /// Before writing `bytes` at `offset`: true when the power-loss model
    /// holds them until the next sync (the caller writes nothing).
    pub fn held(path: [:0]const u8, offset: u64, bytes: []const u8) bool {
        if (!fault.powerLoss()) return false;
        var buf: PathBuf = undefined;
        overlay.add(modelPath(path, &buf), @intCast(offset), bytes);
        return true;
    }

    /// After reading `bytes` at `offset`: this process's unsynced writes
    /// there, which the page cache would show every handle (#493), also
    /// those written under a name the file was renamed from.
    pub fn view(path: [:0]const u8, offset: u64, bytes: []u8) void {
        if (!fault.powerLoss()) return;
        var buf: PathBuf = undefined;
        const p = modelPath(path, &buf);
        for (overlay.slots.items) |*slot| {
            if (std.mem.eql(u8, overlay.renamedTo(slot.path), p)) overlay.applyTo(slot, bytes, @intCast(offset));
        }
    }

    /// The size of `path` that this process sees: `size`, its size on
    /// disk, or the end of an unsynced write past it (`view`).
    pub fn seenSize(path: [:0]const u8, size: u64) u64 {
        if (!fault.powerLoss()) return size;
        var buf: PathBuf = undefined;
        const p = modelPath(path, &buf);
        var end: u64 = size;
        for (overlay.slots.items) |*slot| {
            if (!std.mem.eql(u8, overlay.renamedTo(slot.path), p)) continue;
            for ([_][]overlay.Pending{ slot.ghosts.items, slot.pending.items }) |list| {
                for (list) |w| end = @max(end, @as(u64, @intCast(w.offset)) + w.data.len);
            }
        }
        return end;
    }

    /// An injected write failure (ENOSPC, EIO): a prefix of whole sectors
    /// reaches the file, or the power-loss model.
    pub fn writeFailed(path: [:0]const u8, offset: u64, bytes: []const u8) void {
        const sectors = (bytes.len + 511) / 512;
        const keep = @min(bytes.len, (fault.random() % (sectors + 1)) * 512);
        if (keep == 0) return;
        var buf: PathBuf = undefined;
        const p = modelPath(path, &buf);
        if (fault.powerLoss()) overlay.add(p, @intCast(offset), bytes[0..keep]) else overlay.writeRaw(p, @intCast(offset), bytes[0..keep]);
    }

    /// Under the power-loss model: a process that died left the bytes of
    /// `path` from `offset` on unsynced, and before them the file held
    /// `before` there and had `size` bytes. `clean`: its sync failed
    /// (`overlay.Before`). `before` must outlive the process's use.
    pub fn leftUnsynced(path: [:0]const u8, offset: u64, before: []const u8, size: u64, clean: bool) void {
        var buf: PathBuf = undefined;
        if (!fault.powerLoss()) return;
        overlay.find(modelPath(path, &buf), true).?.before = .{ .offset = @intCast(offset), .data = before, .size = @intCast(size), .clean = clean };
    }

    /// As `leftUnsynced`, for directory `dir`'s own entry.
    pub fn leftUnsyncedDir(dir: [:0]const u8) void {
        var buf: PathBuf = undefined;
        if (fault.powerLoss()) overlay.opDir(.mkdir, modelPath(dir, &buf));
    }

    /// Before the file's sync: the held writes reach the file.
    pub fn syncing(path: [:0]const u8) void {
        var buf: PathBuf = undefined;
        if (fault.powerLoss()) overlay.flush(modelPath(path, &buf));
    }

    /// An injected sync failure: some held writes reach the disk, the rest
    /// never do.
    pub fn syncFailed(path: [:0]const u8) void {
        var buf: PathBuf = undefined;
        if (fault.powerLoss()) overlay.failSync(modelPath(path, &buf));
    }

    pub fn synced(path: [:0]const u8) void {
        var buf: PathBuf = undefined;
        if (fault.powerLoss()) overlay.synced(modelPath(path, &buf), false);
    }

    /// A fault event before a raw durable step, and its injected failure
    /// (`CWAL_FAIL_TAG`): true when the step fails, which its caller gets
    /// as `Io`. Tags: raw-file-create, raw-file-write, raw-file-sync (a
    /// file's creation and bytes), raw-dir-op (an entry created, renamed or
    /// removed), raw-dir-sync (a directory's sync) (#369 A2); and the same
    /// steps of replication's other durable files under their cell's prefix
    /// (`Cell`).
    pub fn failStep(comptime tag: []const u8) bool {
        fault.event(tag);
        return fault.shouldFail(tag);
    }

    /// `rename(2)` (within one directory), volatile until the directory's
    /// sync under the power-loss model.
    pub fn rename(from: [:0]const u8, to: [:0]const u8) os.Error!void {
        return renameIn("raw", from, to);
    }

    /// `unlink(2)`, volatile likewise. A missing file is no step.
    pub fn unlink(path: [:0]const u8) os.Error!void {
        return unlinkIn("raw", path);
    }

    pub fn mkdir(dir: [:0]const u8) os.Error!void {
        if (failStep("raw-dir-op")) return error.Io;
        try os.mkdir(dir);
        var buf: PathBuf = undefined;
        if (fault.powerLoss()) overlay.opDir(.mkdir, modelPath(dir, &buf));
    }

    /// `rmdir(2)`, volatile likewise. A missing directory is no step.
    pub fn rmdir(dir: [:0]const u8) os.Error!void {
        if (!os.exists(dir)) return os.rmdir(dir);
        if (failStep("raw-dir-op")) return error.Io;
        var buf: PathBuf = undefined;
        const p = modelPath(dir, &buf);
        try os.rmdir(dir);
        if (fault.powerLoss()) overlay.opDir(.rmdir, p);
    }

    /// A file `path` was created (its entry volatile until the directory's
    /// sync).
    pub fn created(path: [:0]const u8) void {
        var buf: PathBuf = undefined;
        if (fault.powerLoss()) overlay.opCreated(modelPath(path, &buf));
    }

    /// A file created outside the CWAL VFS, whose directory was synced
    /// before the call returned: a new store file (`createStore`, #302). Its
    /// entry is as durable as that sync makes it.
    pub fn createdBySqlite(path: [:0]const u8) void {
        var buf: PathBuf = undefined;
        if (!fault.powerLoss()) return;
        const p = modelPath(path, &buf);
        overlay.opCreated(p);
        overlay.dirSynced(p);
    }

    /// Directory `dir` was synced.
    pub fn dirSynced(dir: [:0]const u8) void {
        var buf: PathBuf = undefined;
        if (fault.powerLoss()) overlay.ownDirSynced(modelDir(dir, &buf));
    }

    fn renameIn(comptime cell: []const u8, from: [:0]const u8, to: [:0]const u8) os.Error!void {
        if (failStep(cell ++ "-dir-op")) return error.Io;
        if (!fault.powerLoss()) return os.rename(from, to);
        var from_buf: PathBuf = undefined;
        var to_buf: PathBuf = undefined;
        return overlay.opRename(modelPath(from, &from_buf), modelPath(to, &to_buf));
    }

    fn unlinkIn(comptime cell: []const u8, path: [:0]const u8) os.Error!void {
        if (!os.exists(path)) return os.unlink(path);
        if (failStep(cell ++ "-dir-op")) return error.Io;
        if (!fault.powerLoss()) return os.unlink(path);
        var buf: PathBuf = undefined;
        return overlay.opUnlink(modelPath(path, &buf));
    }

    /// The test hooks of one of replication's other durable files (#369
    /// A2): `archive` (a source member's archive), `segment` (the source
    /// history's segments: the cut log), `record` (a standby's apply
    /// record) and `store` (a standby's envelope store); the prepare files
    /// (`prepared`, `prep`: also a prepare's own sidecar and its retiring);
    /// and (#370) `export` (a bootstrap export), `map` (a standby's
    /// slot-to-file map), `standby` (a standby's creation), `member` (a
    /// standby's member files), `fence` (the promotion's fence) and
    /// `promote` (the promotion's rename of the sidecar directory and its
    /// directory syncs). Called only in
    /// test builds, around the module's own system calls, on a descriptor
    /// whose path the power-loss model keys. Fault events and injectable
    /// failures `<cell>-file-create`, `-file-write`, `-file-sync`,
    /// `-file-truncate`, `<cell>-dir-op` and `-dir-sync`.
    pub fn Cell(comptime cell: []const u8) type {
        return struct {
            /// Before `open(2)` with `O_CREAT`: false when it fails.
            pub fn creating() bool {
                return !failStep(cell ++ "-file-create");
            }

            /// After the create: the entry is volatile until its
            /// directory's sync.
            pub fn created(fd: c_int) void {
                if (!fault.powerLoss()) return;
                var buf: PathBuf = undefined;
                if (os.fdPath(fd, &buf)) |p| overlay.opCreated(p);
            }

            pub const Write = enum { write, held, failed };

            /// Before writing `bytes` at `offset`: write them, or the
            /// power-loss model holds them, or an injected failure (a torn
            /// prefix reaches the file or the model).
            pub fn write(fd: c_int, bytes: []const u8, offset: u64) Write {
                var buf: PathBuf = undefined;
                if (failStep(cell ++ "-file-write")) {
                    if (os.fdPath(fd, &buf)) |p| writeFailed(p, offset, bytes);
                    return .failed;
                }
                if (!fault.powerLoss()) return .write;
                const p = os.fdPath(fd, &buf) orelse return .write;
                overlay.add(p, @intCast(offset), bytes);
                return .held;
            }

            /// Read `bytes` at `offset` as the page cache shows them, with
            /// the writes that the power-loss model holds: false past the
            /// end. Null without the model, or when a read fails: read the
            /// file as usual.
            pub fn read(fd: c_int, bytes: []u8, offset: u64) ?bool {
                if (!fault.powerLoss()) return null;
                var buf: PathBuf = undefined;
                const p = os.fdPath(fd, &buf) orelse return null;
                if (offset + bytes.len > seenSize(p, @intCast(fileSize(fd) orelse return null))) return false;
                @memset(bytes, 0);
                var done: usize = 0;
                while (done < bytes.len) {
                    const n = os.pread(fd, bytes[done..].ptr, bytes.len - done, offset + done);
                    if (n < 0) return null;
                    if (n == 0) break;
                    done += @intCast(n);
                }
                view(p, offset, bytes);
                return true;
            }

            /// Before the sync: false when it fails (some held writes reach
            /// the disk, the rest never do).
            pub fn syncing(fd: c_int) bool {
                var buf: PathBuf = undefined;
                const p = os.fdPath(fd, &buf);
                if (failStep(cell ++ "-file-sync")) {
                    if (fault.powerLoss()) if (p) |path| overlay.failSync(path);
                    return false;
                }
                if (fault.powerLoss()) if (p) |path| overlay.flush(path);
                return true;
            }

            pub fn synced(fd: c_int) void {
                if (!fault.powerLoss()) return;
                var buf: PathBuf = undefined;
                if (os.fdPath(fd, &buf)) |p| overlay.synced(p, false);
            }

            /// Before `ftruncate(2)` to `size`: false when it fails. The
            /// truncation cuts the held writes past `size`, keeps the
            /// others held, and is lost at a crash before the next sync.
            pub fn truncating(fd: c_int, size: u64) bool {
                if (failStep(cell ++ "-file-truncate")) return false;
                if (!fault.powerLoss()) return true;
                var buf: PathBuf = undefined;
                const p = os.fdPath(fd, &buf) orelse return true;
                overlay.truncatingHeld(p, @intCast(size));
                return true;
            }

            pub fn rename(from: [:0]const u8, to: [:0]const u8) os.Error!void {
                return renameIn(cell, from, to);
            }

            pub fn unlink(path: [:0]const u8) os.Error!void {
                return unlinkIn(cell, path);
            }

            pub fn mkdir(dir: [:0]const u8) os.Error!void {
                if (failStep(cell ++ "-dir-op")) return error.Io;
                try os.mkdir(dir);
                var buf: PathBuf = undefined;
                if (fault.powerLoss()) overlay.opDir(.mkdir, modelPath(dir, &buf));
            }

            /// Before a directory's sync: false when it fails.
            pub fn dirSyncing() bool {
                return !failStep(cell ++ "-dir-sync");
            }

            pub fn dirSynced(dir: [:0]const u8) void {
                raw_file.dirSynced(dir);
            }
        };
    }
};

/// Persist writes held by the power-loss model. Call before a normal exit.
pub fn flushPending() void {
    if (fault.powerLoss()) overlay.flushAll();
}

/// The end of a WAL that recovery does not cut: that of the file.
const whole_wal: i64 = std.math.maxInt(i64);

/// The commits that a recovery has found to drop, and has not dropped yet. It
/// looks at all of them before it changes a file: a later pass can refuse the
/// set, for example because a store's file is not the store's, and the commits
/// must still be there once that is put right (#930). So each pass sees the
/// WALs end where the passes before it are going to cut them.
const Cuts = struct {
    list: std.ArrayList(Cut) = .empty,
    /// The newest commit among them that no death can have interrupted, or 0
    /// (`recoverOnce`).
    finished: u64 = 0,
    /// The first member that lacks it.
    lacks: StorePath = .{},

    /// The cuts of the recovery that runs on this thread.
    threadlocal var current: ?*const Cuts = null;

    const Cut = struct {
        /// The member's database file. Its slot can change between passes.
        path: [:0]u8,
        wal: [:0]u8,
        fd: c_int,
        keep: i64,
        /// The number of the dropped commit, and its members by slot.
        txn: u64,
        mask: u32,
        /// The members of the set in the pass that dropped it.
        listed: u32,
        /// Both files as they were when the pass checked them.
        file_stamp: FileStamp,
        wal_stamp: FileStamp,

        /// Nothing but Zova has written to them since. The passes lock the
        /// member one after the other, and in between another program can.
        fn asChecked(cut: *const Cut) bool {
            const file = os.fileStamp(cut.path.ptr) orelse return false;
            const wal = os.fileStamp(cut.wal.ptr) orelse return false;
            if (fault.mutated("cut-by-ctime")) return file.same(cut.file_stamp) and wal.same(cut.wal_stamp);
            return file.unwritten(cut.file_stamp) and wal.unwritten(cut.wal_stamp);
        }
    };

    /// Takes `fd`, the WAL of the member at `path`, unless it fails.
    fn add(cuts: *Cuts, path: []const u8, fd: c_int, keep: i64, marker: Marker, listed: u32) Error!void {
        const allocator = std.heap.c_allocator;
        var buf: [1100]u8 = undefined;
        const wal = allocator.dupeSentinel(u8, memberWalPath(&buf, path) catch return error.Io, 0) catch return error.Io;
        errdefer allocator.free(wal);
        // This pass did not see the cut of the one before, and the next one
        // would not see this one either.
        if (keep >= end(wal)) return error.ProtocolViolation;
        const file = allocator.dupeSentinel(u8, path, 0) catch return error.Io;
        errdefer allocator.free(file);
        cuts.list.append(allocator, .{
            .path = file,
            .wal = wal,
            .fd = fd,
            .keep = keep,
            .txn = marker.txn,
            .mask = marker.mask,
            .listed = listed,
            .file_stamp = os.fileStamp(file.ptr) orelse return error.Io,
            .wal_stamp = os.fileStamp(wal.ptr) orelse return error.Io,
        }) catch return error.Io;
    }

    /// The commit that a pass before dropped from the member at `path`: the
    /// one over its newest commit now.
    fn above(cuts: *const Cuts, path: []const u8) ?*const Cut {
        var last: ?*const Cut = null;
        for (cuts.list.items) |*cut| {
            if (std.mem.eql(u8, cut.path, path)) last = cut;
        }
        return last;
    }

    /// Whether a pass before dropped commit `txn` from the member at `path`.
    fn has(cuts: *const Cuts, path: []const u8, txn: u64) bool {
        for (cuts.list.items) |cut| {
            if (cut.txn == txn and std.mem.eql(u8, cut.path, path)) return true;
        }
        return false;
    }

    /// Where the WAL named `path`, or the one of the database file `path`,
    /// ends for this thread.
    fn end(path: []const u8) i64 {
        var at: i64 = whole_wal;
        const cuts = current orelse return at;
        for (cuts.list.items) |cut| {
            if (std.mem.eql(u8, cut.wal, path) or std.mem.eql(u8, cut.path, path)) at = @min(at, cut.keep);
        }
        return at;
    }

    fn clear(cuts: *Cuts) void {
        const allocator = std.heap.c_allocator;
        for (cuts.list.items) |cut| {
            os.close(cut.fd);
            allocator.free(cut.path);
            allocator.free(cut.wal);
        }
        cuts.list.clearAndFree(allocator);
    }
};

/// Truncate `fd` (the file at `path`) to `size` and sync it, with fault
/// events, injectable failures and the power-loss model's volatile
/// truncation.
fn truncateDurably(fd: c_int, path: [:0]const u8, size: i64, comptime tag: []const u8) Error!void {
    fault.event(tag ++ "-truncate");
    if (fault.shouldFail(tag ++ "-truncate")) return error.Io;
    if (fault.powerLoss()) overlay.truncating(path, size);
    os.truncate(fd, @intCast(size)) catch return error.Io;
    fault.event(tag ++ "-fsync");
    if (fault.shouldFail(tag ++ "-fsync")) return error.Io;
    // Test mutation (#370 step 4): the truncation is left unsynced, so a
    // power loss before the file's next sync brings the cut frames back.
    if (hooks and fault.mutated(tag ++ "-truncate-unsynced")) return;
    os.sync(fd, .full) catch return error.Io;
    if (fault.powerLoss()) overlay.synced(path, false);
}

// ---------------------------------------------------------------------------
// VFS
// ---------------------------------------------------------------------------

const Kind = enum(u8) { main_db, wal, other };

const File = extern struct {
    base: c.sqlite3_file,
    real: [*c]c.sqlite3_file,
    path: [*c]const u8,
    kind: Kind,
    member: u8,
    conn_id: u32,
    /// The first wal-index region, once mapped (test checks only).
    shm0: ?*anyopaque,
    /// A WAL opened for creation: SQLite's unix VFS syncs the directory at
    /// its first sync (power-loss model only).
    dir_sync_pending: bool,
    /// This connection holds SQLite's WAL write lock SHARED on the member,
    /// through the unix VFS, from when it maps the wal-index until it
    /// unmaps it (`pinWriteLock`).
    pinned: bool,
    /// A database file in the protected layout of a replication-enabled set
    /// (P3, protect.zig), decided from its raw bytes 18/19 when it opens and
    /// changed only by `setFileProtection`.
    protected: bool,
    /// The next protected database file open in this process
    /// (`protected_files`).
    next_protected: ?*File,
    /// A protected file's WAL: the hidden name SQLite's unix VFS opened, kept
    /// for as long as the file is open.
    wal_name: [wal_name_len]u8,
    /// The name SQLite opened the file by: a WAL's plain name, whatever its
    /// database file's layout. SQLite keeps it as long as the file.
    given: [*c]const u8,
    /// A database file that `private_files` holds: nothing is written to it,
    /// its locks are taken already, and the wal-index is `private_shm`.
    private: bool,
    /// The name of the private file open here instead of `path`.
    private_name: [*c]u8,
    private_shm: [*c]?*anyopaque,
    private_shm_len: c_int,
};

/// SQLite's unix VFS limits paths to 512 bytes (MAX_PATHNAME); room for the
/// hidden suffix and two terminators (a `sqlite3_filename` ends with two).
const wal_name_len = 512 + protect.hidden_wal_suffix.len + 2;

/// Member-file protection P3 of replication-enabled sets.
pub const protect = @import("protect.zig");

/// The protected database files open through this VFS in this process,
/// linked through `File.next_protected`. A WAL name maps to the hidden name
/// while its database file is in this list. A process with no protected
/// file pays one atomic load per WAL open, access or delete.
var protected_files: ?*File = null;
var protected_count = std.atomic.Value(u32).init(0);
var protected_lock = std.atomic.Value(bool).init(false);

fn lockProtected() void {
    while (protected_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

fn unlockProtected() void {
    protected_lock.store(false, .release);
}

fn addProtected(f: *File) void {
    lockProtected();
    defer unlockProtected();
    if (f.protected) return;
    f.protected = true;
    f.next_protected = protected_files;
    protected_files = f;
    _ = protected_count.fetchAdd(1, .release);
}

fn removeProtected(f: *File) void {
    lockProtected();
    defer unlockProtected();
    if (!f.protected) return;
    f.protected = false;
    var link = &protected_files;
    while (link.*) |entry| : (link = &entry.next_protected) {
        if (entry == f) {
            link.* = f.next_protected;
            break;
        }
    }
    f.next_protected = null;
    _ = protected_count.fetchSub(1, .release);
}

/// Whether the database file `path` is open in this process in the
/// protected layout.
fn openProtected(path: []const u8) bool {
    if (protected_count.load(.acquire) == 0) return false;
    lockProtected();
    defer unlockProtected();
    var it = protected_files;
    while (it) |f| : (it = f.next_protected) {
        if (std.mem.eql(u8, std.mem.span(f.path), path)) return true;
    }
    return false;
}

/// The database file of the WAL name `name` if that file is protected (its
/// WAL then has the hidden name), else null.
fn protectedWalOf(name: [*c]const u8) ?[]const u8 {
    if (name == null or protected_count.load(.acquire) == 0) return null;
    const span = std.mem.span(name);
    if (!std.mem.endsWith(u8, span, "-wal")) return null;
    const db = span[0 .. span.len - "-wal".len];
    return if (openProtected(db)) db else null;
}

/// The WAL path of the member database file `path` in its current layout:
/// the protected layout if a file open in this process says so, else as its
/// raw header says (recovery runs before SQLite opens the member). The
/// header read keeps this process's locks on the file (#528: recovery's
/// EXCLUSIVE lock that keeps outside checkpoints out until it truncates).
fn memberWalPath(buf: []u8, path: []const u8) Error![:0]u8 {
    const protected = openProtected(path) or (protect.isProtected(path) catch return error.Io);
    return protect.walPath(buf, path, protected) catch error.Io;
}

/// Switch the protection of member `slot`'s database file open on `conn`,
/// after `protect.protect` or `protect.unprotect` changed it on disk. The
/// caller holds the set alone (`Conn.holdAlone`), so no other file of the
/// set is open in this or another process; or `slot` is the candidate of a
/// bind that never activated (#575), which no handle reads or writes.
pub fn setFileProtection(conn: *Conn, slot: usize, on: bool) void {
    const f = conn.member_db[slot] orelse return;
    if (on) addProtected(f) else removeProtected(f);
}

/// A member's WAL as a connection has it open, for the rename of a
/// protection change (protect.zig). SQLite's pager holds the shim's file, so
/// the file under it can be closed and opened again by its new name; Windows
/// renames no file that SQLite has open (#304). Only while the caller holds
/// the set alone and the WAL holds no frame: nobody uses the WAL then, and
/// SQLite takes no lock on it.
pub const OpenWal = struct {
    file: *File,

    /// Member `slot`'s WAL; null if `conn` does not have it open.
    pub fn of(conn: *Conn, slot: usize) ?OpenWal {
        return .{ .file = conn.member_wal[slot] orelse return null };
    }

    /// Until `reopen`, every call on the file fails with an I/O error.
    pub fn close(w: OpenWal) void {
        _ = realMethods(w.file).xClose.?(w.file.real);
        w.file.base.pMethods = &closed_methods;
    }

    /// Open the WAL, which exists, by the name of the layout given by
    /// `protected`. If that fails the file stays closed: the transition
    /// fails, and the next open of the set repairs it.
    pub fn reopen(w: OpenWal, protected: bool) error{Io}!void {
        const f = w.file;
        f.path = f.given;
        if (protected) {
            const plain = std.mem.span(f.given);
            @memset(&f.wal_name, 0);
            _ = std.fmt.bufPrint(f.wal_name[0 .. f.wal_name.len - 2], "{s}" ++ protect.hidden_wal_suffix, .{plain[0 .. plain.len - "-wal".len]}) catch return error.Io;
            f.path = @ptrCast(&f.wal_name);
        }
        if (fault.shouldFail("reopen-wal")) return error.Io;
        const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_WAL;
        var out_flags: c_int = 0;
        if (unix_vfs.*.xOpen.?(unix_vfs, f.path, f.real, flags, &out_flags) != c.SQLITE_OK) {
            if (f.real.*.pMethods != null) _ = f.real.*.pMethods.*.xClose.?(f.real);
            return error.Io;
        }
        f.base.pMethods = &io_methods;
        // The rename's caller syncs the directory.
        f.dir_sync_pending = false;
    }
};

/// The methods of a WAL that `OpenWal.close` closed.
const closed_methods = c.sqlite3_io_methods{
    .iVersion = 1,
    .xClose = &closedClose,
    .xRead = &closedRead,
    .xWrite = &closedWrite,
    .xTruncate = &closedTruncate,
    .xSync = &closedSync,
    .xFileSize = &closedFileSize,
    .xLock = &closedSync,
    .xUnlock = &closedSync,
    .xCheckReservedLock = &closedCheckReservedLock,
    .xFileControl = &closedFileControl,
    .xSectorSize = &closedSectorSize,
    .xDeviceCharacteristics = &closedDeviceCharacteristics,
};

fn closedClose(file: [*c]c.sqlite3_file) callconv(.c) c_int {
    forgetWal(asFile(file));
    return c.SQLITE_OK;
}

fn closedRead(_: [*c]c.sqlite3_file, _: ?*anyopaque, _: c_int, _: c.sqlite3_int64) callconv(.c) c_int {
    return c.SQLITE_IOERR_READ;
}

fn closedWrite(_: [*c]c.sqlite3_file, _: ?*const anyopaque, _: c_int, _: c.sqlite3_int64) callconv(.c) c_int {
    return c.SQLITE_IOERR_WRITE;
}

fn closedTruncate(_: [*c]c.sqlite3_file, _: c.sqlite3_int64) callconv(.c) c_int {
    return c.SQLITE_IOERR_TRUNCATE;
}

fn closedSync(_: [*c]c.sqlite3_file, _: c_int) callconv(.c) c_int {
    return c.SQLITE_IOERR_FSYNC;
}

fn closedFileSize(_: [*c]c.sqlite3_file, _: [*c]c.sqlite3_int64) callconv(.c) c_int {
    return c.SQLITE_IOERR_FSTAT;
}

fn closedCheckReservedLock(_: [*c]c.sqlite3_file, _: [*c]c_int) callconv(.c) c_int {
    return c.SQLITE_IOERR_CHECKRESERVEDLOCK;
}

fn closedFileControl(_: [*c]c.sqlite3_file, _: c_int, _: ?*anyopaque) callconv(.c) c_int {
    return c.SQLITE_NOTFOUND;
}

fn closedSectorSize(_: [*c]c.sqlite3_file) callconv(.c) c_int {
    return 4096;
}

fn closedDeviceCharacteristics(_: [*c]c.sqlite3_file) callconv(.c) c_int {
    return 0;
}

fn forgetWal(f: *File) void {
    const conn = connFor(f) orelse return;
    if (conn.member_wal[f.member] == f) conn.member_wal[f.member] = null;
}

/// Whether member `slot`'s database file open on `conn` is protected.
pub fn memberProtected(conn: *const Conn, slot: usize) bool {
    const f = conn.member_db[slot] orelse return false;
    return f.protected;
}

/// Bytes 18/19 of a database file as stored, without the transform: the
/// power-loss model's unsynced writes included, no fault injection.
fn rawVersions(f: *File) ?[protect.version_len]u8 {
    var bytes: [protect.version_len]u8 = undefined;
    const rc = realMethods(f).xRead.?(f.real, &bytes, bytes.len, protect.version_offset);
    if (rc != c.SQLITE_OK) return null;
    if (fault.powerLoss()) {
        if (overlay.find(pathSlice(f), false)) |slot| overlay.applyTo(slot, &bytes, protect.version_offset);
    }
    return bytes;
}

/// Overlap of `[offset, offset + len)` with the protected header bytes, as
/// indexes into the buffer.
fn versionRange(offset: i64, len: usize) ?struct { lo: usize, hi: usize } {
    const lo = @max(offset, protect.version_offset);
    const hi = @min(offset + @as(i64, @intCast(len)), protect.version_offset + protect.version_len);
    if (lo >= hi) return null;
    return .{ .lo = @intCast(lo - offset), .hi = @intCast(hi - offset) };
}

var unix_vfs: [*c]c.sqlite3_vfs = null;
var cwal_vfs: c.sqlite3_vfs = undefined;

/// Test-only delays that widen races.
pub const test_delay = struct {
    /// Sleep inside the publication window.
    pub var window_delay_us: u32 = 0;
    /// Test-only: sleep inside a snapshot open's checkpoint-lock region, and
    /// inside a checkpoint between choosing its end frame and recording it,
    /// to widen the race the checkpoint counter must catch.
    pub var ckpt_open_delay_us: u32 = 0;
    pub var ckpt_scan_delay_us: u32 = 0;
    /// Sleep after an opener found another handle holding `-alive`, before
    /// SQLite maps the wal-indexes: widens the window in which that handle
    /// can die (see aloneAfterMapping).
    pub var alive_delay_us: u32 = 0;
    /// In place of `Patience.least_ms`.
    pub var least_wait_ms: ?u64 = null;
    /// Sleep between a commit's two wal-index header copies (`hdr-m`):
    /// widens the window in which another handle sees a live writer's
    /// header as torn (#565).
    pub var hdr_delay_us: u32 = 0;
    /// Sleep in each sync of a member's database file, as a slow drive or
    /// F_FULLFSYNC does.
    pub var db_sync_delay_us: u32 = 0;
    /// Sleep so long in each sync of a WAL, as on a slow drive (#953).
    pub var wal_sync_delay_us: u32 = 0;
    /// How long `waitCommit` sleeps at most where waits poll (Windows), for
    /// a test of what ends the wait. Null: the caller's `poll_ns`.
    pub var commit_poll_ns: ?u64 = null;
    /// `CWAL_DELAY_POINTS=name=us[,name=us...]`: sleep at named points
    /// around the checkpoint counter (see `point`).
    var points: [8]struct { name: []const u8, us: u32 } = undefined;
    var npoints: usize = 0;

    fn parsePoints() void {
        const value = std.mem.span(os.getenv("CWAL_DELAY_POINTS") orelse return);
        var it = std.mem.tokenizeScalar(u8, value, ',');
        while (it.next()) |item| {
            const eq = std.mem.indexOfScalar(u8, item, '=') orelse continue;
            if (npoints == points.len) break;
            points[npoints] = .{ .name = item[0..eq], .us = std.fmt.parseInt(u32, item[eq + 1 ..], 10) catch continue };
            npoints += 1;
        }
    }

    /// A crash point (fault event) and an optional test delay. Points:
    /// ckpt-pre-inc (exclusive checkpoint lock granted, counter not yet
    /// raised), ckpt-locked (raised), ckpt-pre-dec (checkpoint done, count
    /// not yet retired), ckpt-post-dec (retired, real lock not yet
    /// released), open-take and open-release (a snapshot open's skipped
    /// shared lock, before it reads the counter), reset-held (a writer
    /// holds every member's checkpoint lock, before it clears the count).
    pub fn point(name: []const u8) void {
        if (!hooks) return;
        fault.event(name);
        for (points[0..npoints]) |p| {
            if (std.mem.eql(u8, p.name, name)) os.sleepUs(p.us);
        }
    }

    /// `CWAL_PAUSE_AT=name` with `CWAL_PAUSE_FILE=path`: the first time this
    /// process reaches pause point `name`, it creates `path.reached` and
    /// waits until `path.go` exists (exit 5 after 30 s), so a test can act
    /// at that exact point. Not an event. Points: open-shared (a shared open
    /// has read the wal-index heads; SQLite has not mapped them yet),
    /// recover-begin (an alone open has read the heads; recovery has not
    /// read any marker yet), recover-truncate (recovery has checked every
    /// torn member and not truncated any).
    var pause_at: ?[]const u8 = null;
    var pause_file: ?[]const u8 = null;
    var paused: bool = false;

    pub fn pause(name: []const u8) void {
        if (!hooks) return;
        const want = pause_at orelse return;
        const base = pause_file orelse return;
        if (!std.mem.eql(u8, want, name) or @atomicRmw(bool, &paused, .Xchg, true, .seq_cst)) return;
        var record_buf: [1100]u8 = undefined;
        const record = pausedAt(name, &record_buf);
        defer resumed(record);
        var buf: [1100]u8 = undefined;
        const reached = bufPrintZ(&buf, "{s}.reached", .{base}) catch return;
        if (os.open(reached, .{ .access = .write, .create = true })) |fd| os.close(fd) else |_| {}
        const go = bufPrintZ(&buf, "{s}.go", .{base}) catch return;
        const deadline = monotonicNs() + 30 * std.time.ns_per_s;
        while (!os.exists(go)) {
            if (monotonicNs() > deadline) {
                std.debug.print("pause {s}: timed out\n", .{name});
                resumed(record);
                os.exit(5);
            }
            os.sleepUs(1000);
        }
    }

    /// A process paused at `name` (`pause`, CWAL_PAUSE) that a test kills
    /// there dies at that point: record a kill there (CWAL_COVER_DIR)
    /// while it waits, and take the record back if it goes on (`resumed`).
    /// Inline, so that the record's stack starts at the pause.
    inline fn pausedAt(name: []const u8, buf: *[1100]u8) ?[:0]const u8 {
        return fault.coverAt("kill-point", name, true, buf);
    }

    fn resumed(record: ?[:0]const u8) void {
        if (record) |path| os.unlink(path) catch {};
    }

    /// For a test's `point_hook`: the process ends at named point `name`
    /// (exit 0), recorded as a kill there (CWAL_COVER_DIR).
    pub fn exitAt(name: []const u8) noreturn {
        fault.cover("kill-point", name, true);
        os.exit(0);
    }

    /// For a test's `point_hook` and CWAL_KILL: crash at named point `name`
    /// (`fault.crash`), recorded as a kill or a power loss there.
    pub fn crashAt(name: []const u8) noreturn {
        fault.cover(if (fault.powerloss) "powerloss-point" else "kill-point", name, true);
        fault.crash();
    }

    /// Protocol points for the process tests (`hit`): `CWAL_PAUSE` and
    /// `CWAL_KILL` are lists of `name[:nth]` (nth hit, default the first).
    /// A pause creates `{CWAL_PAUSE_DIR}/{CWAL_LABEL}.{name}.reached` and
    /// waits until `.go` exists (exit 5 after 120 s); a kill crashes the
    /// process (`fault.crash`). Per-member points are named `prefix<slot>`
    /// (`hitm`). Points: rex-m and rsh-m (R[m] granted), hook-begin and
    /// hook (commit hook entered; windows open), page (a page update about
    /// to become current), write-m (a commit's first frame on m), sync-m (m's
    /// commit frame synced), hdr-m (m publishing), phase2 and closed (phase
    /// two; windows closed), wunlock-m (m's WAL write lock released inside a
    /// commit), cut-m (a cut read m's header), solo-cut-m (a cut is before
    /// a published commit that writes m alone), snap (a cut taken, snapshots
    /// not opened), pin-m (a read without a cut pinned m),
    /// recover-begin and recover-truncate (alone recovery), snap-synced
    /// (an alone open made the cleared clean-close flag durable, #561),
    /// rebuilt-m (wal-index rebuilt outside a transaction), ckpt-m (a
    /// checkpoint of m holds R[m]), fence-begin, fence-reserved,
    /// fence-publish-m, fence-header-m, fence-published-m, fence-truncated-m
    /// and fence-member-m (online fence recovery: m's header about to go
    /// back, between its two copies, back, the WAL cut, m done),
    /// attempted-m (m's nBackfillAttempted about to be lowered),
    /// slot-locked (an open holds a writer slot's byte and has not looked
    /// whether a dead writer's commit is still in it), open-sqlite (an open
    /// has its writer slot, SQLite not open yet), claim-forgotten and
    /// claim-recorded (an open made the stamps of an earlier close void, and
    /// recorded itself as a member's owner), live-unsynced, live-unknown and
    /// live-known (a file's `LiveStamp` ended in memory, on the disk too, and
    /// set anew) (all #631), read-file (a file's protection is known, and
    /// the file is not open yet), standby-found (a reader found a standby,
    /// and has read nothing of it), open-gate (an open has read the set's
    /// files, but does not hold the gate yet), open-gated (it holds the gate,
    /// and has not looked for other handles), alone (a handle holds the set
    /// alone, and no longer the gate), lost-closing (a removal of lost stores
    /// that did not commit closes), schema-waits and schema-wait-marked (a
    /// schema change waits for other commits, and has marked that it does),
    /// queued (a wait took a place, `Queue`).
    const Hit = struct { name: []const u8, nth: u32, seen: u32 = 0 };
    var pauses: [16]Hit = undefined;
    var npauses: usize = 0;
    var kills: [16]Hit = undefined;
    var nkills: usize = 0;
    var pause_dir: ?[]const u8 = null;
    var label: []const u8 = "p";

    fn parseList(env: [*:0]const u8, out: *[16]Hit, count: *usize) void {
        const value = os.getenv(env) orelse return;
        var it = std.mem.tokenizeScalar(u8, std.mem.span(value), ',');
        while (it.next()) |item| {
            if (count.* == out.len) break;
            const colon = std.mem.indexOfScalar(u8, item, ':');
            const name = if (colon) |i| item[0..i] else item;
            const nth = if (colon) |i| std.fmt.parseInt(u32, item[i + 1 ..], 10) catch 1 else 1;
            out[count.*] = .{ .name = name, .nth = nth };
            count.* += 1;
        }
    }

    fn parseHits() void {
        parseList("CWAL_PAUSE", &pauses, &npauses);
        parseList("CWAL_KILL", &kills, &nkills);
        if (os.getenv("CWAL_PAUSE_DIR")) |v| pause_dir = std.mem.span(v);
        if (os.getenv("CWAL_LABEL")) |v| label = std.mem.span(v);
    }

    fn matches(list: []Hit, name: []const u8) bool {
        for (list) |*h| {
            if (!std.mem.eql(u8, h.name, name)) continue;
            h.seen += 1;
            if (h.seen == h.nth) return true;
        }
        return false;
    }

    /// Test builds of the library that embeds CWAL (Zova's) run this at
    /// every named point, as CWAL_KILL and CWAL_PAUSE do in hook builds.
    pub var point_hook: ?*const fn (name: []const u8) void = null;
    /// Tests: replace the replication incarnation a store identity is
    /// computed from (`storeIdentityNow`), to stand for a new incarnation.
    pub var incarnation_hook: ?*const fn (s: usize, incarnation: u64) u64 = null;

    pub fn hit(name: []const u8) void {
        if (point_hook) |run| run(name);
        if (!hooks or npauses + nkills == 0) return;
        if (matches(kills[0..nkills], name)) crashAt(name);
        if (!matches(pauses[0..npauses], name)) return;
        const dir = pause_dir orelse return;
        var record_buf: [1100]u8 = undefined;
        const record = pausedAt(name, &record_buf);
        defer resumed(record);
        var buf: [1100]u8 = undefined;
        const reached = bufPrintZ(&buf, "{s}/{s}.{s}.reached", .{ dir, label, name }) catch return;
        if (os.open(reached, .{ .access = .write, .create = true })) |fd| os.close(fd) else |_| {}
        const go = bufPrintZ(&buf, "{s}/{s}.{s}.go", .{ dir, label, name }) catch return;
        const deadline = monotonicNs() + 120 * std.time.ns_per_s;
        while (!os.exists(go)) {
            if (monotonicNs() > deadline) {
                std.debug.print("pause {s}: timed out\n", .{name});
                resumed(record);
                os.exit(5);
            }
            os.sleepUs(1000);
        }
    }

    pub fn hitm(comptime prefix: []const u8, m: usize) void {
        if (point_hook == null and (!hooks or npauses + nkills == 0)) return;
        var buf: [32]u8 = undefined;
        hit(std.fmt.bufPrint(&buf, prefix ++ "{d}", .{m}) catch return);
    }
};

/// Test builds only (T8 option 1 experiments): reader admission and WAL
fn registerHooks() void {
    fault.init();
    test_delay.window_delay_us = @intCast(envU64("CWAL_WINDOW_DELAY_US") orelse 0);
    test_delay.ckpt_open_delay_us = @intCast(envU64("CWAL_CKPT_OPEN_DELAY_US") orelse 0);
    test_delay.ckpt_scan_delay_us = @intCast(envU64("CWAL_CKPT_SCAN_DELAY_US") orelse 0);
    test_delay.alive_delay_us = @intCast(envU64("CWAL_ALIVE_DELAY_US") orelse 0);
    test_delay.least_wait_ms = envU64("CWAL_LEAST_WAIT_MS");
    test_delay.hdr_delay_us = @intCast(envU64("CWAL_HDR_DELAY_US") orelse 0);
    test_delay.wal_sync_delay_us = @intCast(envU64("CWAL_WAL_SYNC_DELAY_US") orelse 0);
    test_delay.parsePoints();
    if (os.getenv("CWAL_PAUSE_AT")) |v| test_delay.pause_at = std.mem.span(v);
    if (os.getenv("CWAL_PAUSE_FILE")) |v| test_delay.pause_file = std.mem.span(v);
    test_delay.parseHits();
}

/// Test builds only: read the test hook settings from the environment again,
/// as `register` does, for a forked process-test child that set its own
/// environment after the parent registered the VFS. Counters start over.
pub fn reloadHooks() void {
    if (!hooks) return;
    fault.mutate = "";
    fault.crash_tag = null;
    fault.fail_tag = null;
    fault.fail_also = null;
    fault.fail_at = 0;
    fault.fail_sticky = false;
    fault.fail_full = false;
    fault.fail_seen = 0;
    fault.failures = 0;
    fault.also_done = 0;
    fault.events = 0;
    fault.tagged = 0;
    test_delay.npauses = 0;
    test_delay.nkills = 0;
    test_delay.pause_dir = null;
    test_delay.label = "p";
    registerHooks();
}

/// Registers the "cwal" VFS (not as the default). Call once per process
/// before the first `Conn.open`.
pub fn register() void {
    if (hooks) registerHooks();
    unix_vfs = c.sqlite3_vfs_find(os.vfs_name);
    std.debug.assert(unix_vfs != null);
    if (hooks) share_delete.install();
    cwal_vfs = unix_vfs.*;
    cwal_vfs.iVersion = 2;
    cwal_vfs.pNext = null;
    cwal_vfs.zName = "cwal";
    cwal_vfs.szOsFile = @intCast(@sizeOf(File) + @as(usize, @intCast(unix_vfs.*.szOsFile)));
    cwal_vfs.xOpen = &vfsOpen;
    cwal_vfs.xDelete = &vfsDelete;
    cwal_vfs.xAccess = &vfsAccess;
    cwal_vfs.xSleep = &vfsSleep;
    _ = c.sqlite3_vfs_register(&cwal_vfs, 0);
}

fn asFile(p: [*c]c.sqlite3_file) *File {
    return @ptrCast(@alignCast(p));
}

fn realMethods(f: *File) *const c.sqlite3_io_methods {
    return f.real.*.pMethods;
}

// The unix VFS's shared memory of `f`. For a private file it is memory of the
// connection alone, so its locks have nobody to keep out.

fn shmMap(f: *File, region: c_int, size: c_int, extend: c_int, out: [*c]?*volatile anyopaque) c_int {
    if (!f.private) return realMethods(f).xShmMap.?(f.real, region, size, extend, out);
    out.* = null;
    if (region >= f.private_shm_len) {
        if (extend == 0) return c.SQLITE_OK;
        const grown = c.sqlite3_realloc64(@ptrCast(f.private_shm), @sizeOf(?*anyopaque) * (@as(u64, @intCast(region)) + 1)) orelse return c.SQLITE_IOERR_NOMEM;
        f.private_shm = @ptrCast(@alignCast(grown));
        while (f.private_shm_len <= region) : (f.private_shm_len += 1) {
            const memory = c.sqlite3_malloc(size) orelse return c.SQLITE_IOERR_NOMEM;
            @memset(@as([*]u8, @ptrCast(memory))[0..@intCast(size)], 0);
            f.private_shm[@intCast(f.private_shm_len)] = memory;
        }
    }
    out.* = f.private_shm[@intCast(region)];
    return c.SQLITE_OK;
}

fn shmLock(f: *File, offset: c_int, n: c_int, flags: c_int) c_int {
    return if (f.private) c.SQLITE_OK else realMethods(f).xShmLock.?(f.real, offset, n, flags);
}

fn shmBarrier(f: *File) void {
    if (!f.private) realMethods(f).xShmBarrier.?(f.real);
}

fn shmUnmap(f: *File, delete_flag: c_int) c_int {
    if (!f.private) return realMethods(f).xShmUnmap.?(f.real, delete_flag);
    freePrivateShm(f);
    return c.SQLITE_OK;
}

fn freePrivateShm(f: *File) void {
    for (0..@intCast(f.private_shm_len)) |i| c.sqlite3_free(f.private_shm[i]);
    c.sqlite3_free(@ptrCast(f.private_shm));
    f.private_shm = null;
    f.private_shm_len = 0;
}

fn pathSlice(f: *File) []const u8 {
    return std.mem.span(f.path);
}

fn vfsOpen(vfs: [*c]c.sqlite3_vfs, name: c.sqlite3_filename, file: [*c]c.sqlite3_file, flags: c_int, out_flags: [*c]c_int) callconv(.c) c_int {
    _ = vfs;
    const f = asFile(file);
    f.base.pMethods = null;
    f.real = @ptrCast(@alignCast(@as([*]u8, @ptrCast(f)) + @sizeOf(File)));
    f.path = name;
    f.given = name;
    f.kind = if (flags & c.SQLITE_OPEN_MAIN_DB != 0) .main_db else if (flags & c.SQLITE_OPEN_WAL != 0) .wal else .other;
    f.member = 0;
    f.conn_id = 0;
    f.shm0 = null;
    f.dir_sync_pending = false;
    f.pinned = false;
    f.protected = false;
    f.next_protected = null;
    f.private = false;
    f.private_name = null;
    f.private_shm = null;
    f.private_shm_len = 0;
    if (name != null and f.kind != .other) {
        if (c.sqlite3_uri_parameter(name, "cwal")) |id| f.conn_id = std.fmt.parseInt(u32, std.mem.span(id), 10) catch 0;
        if (c.sqlite3_uri_parameter(name, "cwm")) |m| f.member = std.fmt.parseInt(u8, std.mem.span(m), 10) catch 0;
    }
    if (f.kind != .other and fault.shouldFail(if (f.kind == .wal) "open-wal" else "open-db")) return c.SQLITE_CANTOPEN;
    if (f.kind == .main_db and name != null) {
        var side: [emptied_file.max_len]u8 = undefined;
        const found = emptied_file.sideFile(std.mem.span(name), &side) catch return c.SQLITE_CANTOPEN;
        if (found != null) {
            emptied.set(std.mem.span(name));
            return c.SQLITE_CANTOPEN;
        }
    }
    if (f.kind == .main_db and name != null) f.private = private_files.holds(name) catch return c.SQLITE_CANTOPEN;
    // A protected file's WAL has the hidden name (P3).
    var open_name = name;
    if (f.kind == .wal) {
        if (protectedWalOf(name)) |db| {
            @memset(&f.wal_name, 0);
            _ = std.fmt.bufPrint(f.wal_name[0 .. f.wal_name.len - 2], "{s}" ++ protect.hidden_wal_suffix, .{db}) catch return c.SQLITE_CANTOPEN;
            open_name = @ptrCast(&f.wal_name);
            f.path = open_name;
        }
    }
    // By the set's own name: `os.exists` looks for the private file itself.
    const creating = open_name != null and flags & c.SQLITE_OPEN_CREATE != 0 and !os.exists(open_name);
    if (open_name != null and !f.private and private_files.active != null) {
        var buf: os.PathBuf = undefined;
        const used = private_files.at(open_name, &buf) catch return c.SQLITE_CANTOPEN;
        if (used != @as([*:0]const u8, @ptrCast(open_name))) {
            // `f.path` stays the set's own name, by which the rest of this
            // file knows the WAL. SQLite's VFS keeps a pointer to `open_name`.
            const len = std.mem.len(used);
            const copy: [*]u8 = @ptrCast(c.sqlite3_malloc64(len + 2) orelse return c.SQLITE_NOMEM);
            @memcpy(copy[0..len], used[0..len]);
            @memset(copy[len..][0..2], 0);
            f.private_name = copy;
            open_name = copy;
        }
    }
    const rc = unix_vfs.*.xOpen.?(unix_vfs, open_name, f.real, flags, out_flags);
    if (rc != c.SQLITE_OK) {
        if (f.real.*.pMethods != null) _ = f.real.*.pMethods.*.xClose.?(f.real);
        c.sqlite3_free(f.private_name);
        return rc;
    }
    f.base.pMethods = &io_methods;
    if (creating) {
        if (fault.powerLoss()) overlay.created(std.mem.span(open_name));
        fault.event("open-create");
    }
    f.dir_sync_pending = f.kind == .wal and flags & c.SQLITE_OPEN_CREATE != 0;
    if (f.kind == .main_db) {
        if (connFor(f)) |conn| conn.member_db[f.member] = f;
        if (rawVersions(f)) |bytes| {
            if (protect.versionsProtected(&bytes)) addProtected(f);
        }
    } else if (f.kind == .wal) {
        if (connFor(f)) |conn| conn.member_wal[f.member] = f;
    }
    return rc;
}

/// SQLite's busy handler sleeps up to 100 ms between two tries of a write,
/// longer the longer it has waited. If it waits for a reservation, the time
/// goes into the queue for it, and ends when the handle has it.
fn vfsSleep(_: [*c]c.sqlite3_vfs, us: c_int) callconv(.c) c_int {
    const conn = queue_waiter orelse return unix_vfs.*.xSleep.?(unix_vfs, us);
    queue_waiter = null;
    conn.waitTurn(@intCast(@max(us, 0)));
    return us;
}

fn vfsDelete(vfs: [*c]c.sqlite3_vfs, name: [*c]const u8, sync_dir: c_int) callconv(.c) c_int {
    _ = vfs;
    fault.event("delete");
    var buf: [wal_name_len]u8 = undefined;
    const target: [*c]const u8 = if (protectedWalOf(name)) |db|
        (protect.walPath(&buf, db, true) catch return c.SQLITE_IOERR_DELETE).ptr
    else
        name;
    var private: os.PathBuf = undefined;
    const used = private_files.changing(target, &private) catch return c.SQLITE_IOERR_DELETE;
    if (fault.powerLoss()) return overlay.delete(std.mem.span(used), sync_dir);
    return unix_vfs.*.xDelete.?(unix_vfs, used, sync_dir);
}

fn vfsAccess(vfs: [*c]c.sqlite3_vfs, name: [*c]const u8, flags: c_int, out: [*c]c_int) callconv(.c) c_int {
    _ = vfs;
    var private: os.PathBuf = undefined;
    if (protectedWalOf(name)) |db| {
        var buf: [wal_name_len]u8 = undefined;
        const hidden = protect.walPath(&buf, db, true) catch return c.SQLITE_IOERR_ACCESS;
        return unix_vfs.*.xAccess.?(unix_vfs, private_files.at(hidden.ptr, &private) catch return c.SQLITE_IOERR_ACCESS, flags, out);
    }
    return unix_vfs.*.xAccess.?(unix_vfs, private_files.at(name, &private) catch return c.SQLITE_IOERR_ACCESS, flags, out);
}

const io_methods = c.sqlite3_io_methods{
    // Version 2: shared memory but no xFetch, so SQLite never maps database
    // pages and every read passes through the power-loss model.
    .iVersion = 2,
    .xClose = &ioClose,
    .xRead = &ioRead,
    .xWrite = &ioWrite,
    .xTruncate = &ioTruncate,
    .xSync = &ioSync,
    .xFileSize = &ioFileSize,
    .xLock = &ioLock,
    .xUnlock = &ioUnlock,
    .xCheckReservedLock = &ioCheckReservedLock,
    .xFileControl = &ioFileControl,
    .xSectorSize = &ioSectorSize,
    .xDeviceCharacteristics = &ioDeviceCharacteristics,
    .xShmMap = &ioShmMap,
    .xShmLock = &ioShmLock,
    .xShmBarrier = &ioShmBarrier,
    .xShmUnmap = &ioShmUnmap,
};

fn ioClose(file: [*c]c.sqlite3_file) callconv(.c) c_int {
    const f = asFile(file);
    if (f.protected) removeProtected(f);
    if (f.kind == .main_db) {
        if (connFor(f)) |conn| {
            if (conn.member_db[f.member] == f) conn.member_db[f.member] = null;
        }
    } else if (f.kind == .wal) forgetWal(f);
    freePrivateShm(f);
    defer c.sqlite3_free(f.private_name);
    return realMethods(f).xClose.?(f.real);
}

fn realSize(f: *File) i64 {
    var size: c.sqlite3_int64 = 0;
    if (realMethods(f).xFileSize.?(f.real, &size) != c.SQLITE_OK) return 0;
    return size;
}

/// A protected database file reads back bytes 18/19 as 2 (P3).
fn ioRead(file: [*c]c.sqlite3_file, buffer: ?*anyopaque, amount: c_int, offset: c.sqlite3_int64) callconv(.c) c_int {
    const rc = readThrough(file, buffer, amount, offset);
    const f = asFile(file);
    if (hooks and (f.kind == .main_db or f.kind == .wal)) if (connFor(f)) |conn| {
        // What a schema load reads is counted with the schemas.
        if (conn.txn == .occ and !conn.stmt_occ and Conn.zova_loading_schema(conn.db.?) == 0) conn.paged |= slotBit(f.member);
    };
    if (f.protected and (rc == c.SQLITE_OK or rc == c.SQLITE_IOERR_SHORT_READ)) {
        if (versionRange(offset, @intCast(amount))) |range| {
            const bytes = @as([*]u8, @ptrCast(buffer.?))[range.lo..range.hi];
            for (bytes) |*byte| {
                if (byte.* == protect.protected_version) byte.* = protect.wal_version;
            }
        }
    }
    return rc;
}

/// A protected database file stores bytes 18/19 as 3 (P3). The bytes are
/// changed in a copy, in one write, so no write leaves 2 on disk.
fn ioWrite(file: [*c]c.sqlite3_file, buffer: ?*const anyopaque, amount: c_int, offset: c.sqlite3_int64) callconv(.c) c_int {
    const f = asFile(file);
    if (f.private) return c.SQLITE_READONLY;
    if (f.kind == .main_db) if (connFor(f)) |conn| {
        conn.liveChanging(f.member) catch return c.SQLITE_IOERR_WRITE;
    };
    if (f.protected) {
        if (versionRange(offset, @intCast(amount))) |range| {
            const copy = std.heap.c_allocator.alloc(u8, @intCast(amount)) catch return c.SQLITE_IOERR_NOMEM;
            defer std.heap.c_allocator.free(copy);
            @memcpy(copy, @as([*]const u8, @ptrCast(buffer.?))[0..copy.len]);
            for (copy[range.lo..range.hi]) |*byte| {
                if (byte.* == protect.wal_version) byte.* = protect.protected_version;
            }
            return writeThrough(file, copy.ptr, amount, offset);
        }
    }
    return writeThrough(file, buffer, amount, offset);
}

fn readThrough(file: [*c]c.sqlite3_file, buffer: ?*anyopaque, amount: c_int, offset: c.sqlite3_int64) c_int {
    const f = asFile(file);
    if (f.kind != .other and fault.shouldFail(if (f.kind == .wal) "read-wal" else "read-db")) return c.SQLITE_IOERR_READ;
    if (!fault.powerLoss()) return realMethods(f).xRead.?(f.real, buffer, amount, offset);
    const slot = overlay.find(pathSlice(f), false) orelse return realMethods(f).xRead.?(f.real, buffer, amount, offset);
    if (!overlay.hasWrites(slot)) return realMethods(f).xRead.?(f.real, buffer, amount, offset);
    const bytes = @as([*]u8, @ptrCast(buffer.?))[0..@intCast(amount)];
    const logical = @max(realSize(f), overlay.maxEnd(slot));
    var rc = realMethods(f).xRead.?(f.real, buffer, amount, offset);
    if (rc != c.SQLITE_OK and rc != c.SQLITE_IOERR_SHORT_READ) return rc;
    overlay.applyTo(slot, bytes, offset);
    rc = c.SQLITE_OK;
    if (offset + amount > logical) {
        const valid: usize = if (logical > offset) @intCast(logical - offset) else 0;
        @memset(bytes[valid..], 0);
        rc = c.SQLITE_IOERR_SHORT_READ;
    }
    return rc;
}

fn writeThrough(file: [*c]c.sqlite3_file, buffer: ?*const anyopaque, amount: c_int, offset: c.sqlite3_int64) c_int {
    const f = asFile(file);
    const tag = switch (f.kind) {
        .main_db => "write-db",
        .wal => "write-wal",
        .other => "write-other",
    };
    // What comes after a cut that recovery has still to make would be lost.
    if (f.kind == .wal and Cuts.end(pathSlice(f)) != whole_wal) return c.SQLITE_IOERR_WRITE;
    // A statement that writes frames before its commit, as its pages do not fit
    // in the cache: nothing on the page names them, so they come only after
    // durable ones (#953). SQLite keeps the page in memory if it is refused.
    if (f.kind == .wal) if (connFor(f)) |conn| if (conn.stacking and !conn.in_commit and conn.group(f.member).state != .none) {
        conn.settle(f.member, conn.waitEnd()) catch return c.SQLITE_BUSY;
    };
    fault.event(tag);
    var bytes = @as([*]const u8, @ptrCast(buffer.?))[0..@intCast(amount)];
    var out = buffer;
    // A prepare's commit frame reaches the disk with a wrong salt-1, so no
    // WAL recovery ever accepts the prepare's frames (#401): only phase two
    // (`preparePhaseTwo`) reads them back, from the file.
    var prep_header: [wal_frame_header_size]u8 = undefined;
    if (f.kind == .wal) {
        if (connFor(f)) |conn| {
            if (!conn.observeWalWrite(f.member, bytes)) return c.SQLITE_IOERR_WRITE;
            if (conn.prep_xid != null and conn.in_commit and bytes.len == wal_frame_header_size and std.mem.readInt(u32, bytes[4..8], .big) != 0 and !fault.mutated("prep-valid-commit-frame")) {
                prep_header = bytes[0..wal_frame_header_size].*;
                prep_header[8] ^= 0xff;
                bytes = &prep_header;
                out = &prep_header;
            }
        }
    }
    if (fault.shouldFail(tag)) {
        // A failed write may have written a prefix of its sectors.
        const sectors = (bytes.len + 511) / 512;
        const keep = @min(bytes.len, (fault.random() % (sectors + 1)) * 512);
        if (keep != 0) {
            if (fault.powerLoss()) overlay.add(pathSlice(f), offset, bytes[0..keep]) else _ = realMethods(f).xWrite.?(f.real, bytes.ptr, @intCast(keep), offset);
        }
        return if (fault.fail_full) c.SQLITE_FULL else c.SQLITE_IOERR_WRITE;
    }
    if (fault.powerLoss()) {
        overlay.add(pathSlice(f), offset, bytes);
        return c.SQLITE_OK;
    }
    return realMethods(f).xWrite.?(f.real, out, amount, offset);
}

fn ioTruncate(file: [*c]c.sqlite3_file, size: c.sqlite3_int64) callconv(.c) c_int {
    const f = asFile(file);
    if (f.private) return c.SQLITE_READONLY;
    if (f.kind == .main_db) if (connFor(f)) |conn| {
        conn.liveChanging(f.member) catch return c.SQLITE_IOERR_TRUNCATE;
    };
    fault.event("truncate");
    if (fault.shouldFail("truncate")) return c.SQLITE_IOERR_TRUNCATE;
    // Model truncation as ordered after earlier writes to the file, and
    // lost if the file is not synced before a crash.
    if (fault.powerLoss()) {
        overlay.flush(pathSlice(f));
        overlay.truncating(pathSlice(f), size);
    }
    return realMethods(f).xTruncate.?(f.real, size);
}

fn ioSync(file: [*c]c.sqlite3_file, flags: c_int) callconv(.c) c_int {
    const f = asFile(file);
    // The commit shares its sync (`Conn.shareCommit`).
    if (f.kind == .wal) if (connFor(f)) |conn| {
        if (conn.in_commit and conn.share and conn.commit_frame & slotBit(f.member) != 0) return c.SQLITE_OK;
    };
    const rc = syncFile(file, flags);
    if (f.kind == .main_db) if (connFor(f)) |conn| {
        // A sync that failed took the error with it: another one would
        // succeed without the lost writes.
        conn.db_unsynced &= ~slotBit(f.member);
        if (rc == c.SQLITE_OK) conn.liveKnown(f.member);
    };
    return rc;
}

fn syncFile(file: [*c]c.sqlite3_file, flags: c_int) c_int {
    const f = asFile(file);
    fault.event("sync");
    if (fault.shouldFail(switch (f.kind) {
        .main_db => "sync-db",
        .wal => "sync-wal",
        .other => "sync-other",
    })) {
        if (fault.powerLoss()) overlay.failSync(pathSlice(f));
        return c.SQLITE_IOERR_FSYNC;
    }
    if (fault.powerLoss()) overlay.flush(pathSlice(f));
    _ = @atomicRmw(u64, &fault.syncs, .Add, 1, .seq_cst);
    if ((hooks or builtin.is_test) and f.kind == .main_db and test_delay.db_sync_delay_us != 0) os.sleepUs(test_delay.db_sync_delay_us);
    if (hooks and f.kind == .wal and test_delay.wal_sync_delay_us != 0) os.sleepUs(test_delay.wal_sync_delay_us);
    const rc = realMethods(f).xSync.?(f.real, flags);
    if (rc == c.SQLITE_OK and fault.powerLoss()) {
        overlay.synced(pathSlice(f), f.dir_sync_pending);
        f.dir_sync_pending = false;
    }
    fault.event("sync-done");
    if (f.kind == .wal) {
        // With synchronous=FULL, SQLite syncs a member's WAL after writing
        // its commit frame and before publishing it in the wal-index.
        if (connFor(f)) |conn| {
            if (rc == c.SQLITE_OK and conn.in_commit and conn.commit_frame & slotBit(f.member) != 0) {
                if (@popCount(conn.hook_w) >= 2) fault.probe(if (conn.synced_any) "commit-sync-next" else "commit-sync-first");
                conn.synced_any = true;
                test_delay.hitm("sync-m", f.member);
            }
        }
    }
    return rc;
}

fn ioFileSize(file: [*c]c.sqlite3_file, out: [*c]c.sqlite3_int64) callconv(.c) c_int {
    const f = asFile(file);
    const rc = realMethods(f).xFileSize.?(f.real, out);
    if (rc == c.SQLITE_OK and fault.powerLoss()) {
        if (overlay.find(pathSlice(f), false)) |slot| out.* = @max(out.*, overlay.maxEnd(slot));
    }
    // SQLite takes the frames up to the file's size. Only recovery's own
    // connections open a member while it has cuts to make.
    if (rc == c.SQLITE_OK and f.kind == .wal) out.* = @min(out.*, Cuts.end(pathSlice(f)));
    return rc;
}

fn ioLock(file: [*c]c.sqlite3_file, level: c_int) callconv(.c) c_int {
    const f = asFile(file);
    fault.event("lock");
    // In WAL mode SQLite takes an EXCLUSIVE database-file lock only to
    // checkpoint on close or to leave WAL mode, and while it holds that lock
    // it skips the shared-memory checkpoint lock. Gate it the same way.
    if (level == c.SQLITE_LOCK_EXCLUSIVE and f.kind == .main_db) {
        if (connFor(f)) |conn| {
            if (conn.lost_pending and !fault.mutated("lost-checkpointed")) return c.SQLITE_BUSY;
            // Allowed only while no other handle has the set open: an alone
            // opener switching a member to WAL mode, a last close, a
            // `holdAlone` holder.
            if (conn.mode == .cwal and !fault.mutated("no-lock-gate") and !conn.alone_held and !(conn.gate_held and conn.opened_alone)) {
                conn.stats.checkpoint_denied += 1;
                return c.SQLITE_BUSY;
            }
        }
    }
    return if (f.private) c.SQLITE_OK else realMethods(f).xLock.?(f.real, level);
}

fn ioUnlock(file: [*c]c.sqlite3_file, level: c_int) callconv(.c) c_int {
    const f = asFile(file);
    return if (f.private) c.SQLITE_OK else realMethods(f).xUnlock.?(f.real, level);
}

fn ioCheckReservedLock(file: [*c]c.sqlite3_file, out: [*c]c_int) callconv(.c) c_int {
    const f = asFile(file);
    if (f.private) {
        out.* = 0;
        return c.SQLITE_OK;
    }
    return realMethods(f).xCheckReservedLock.?(f.real, out);
}

fn ioFileControl(file: [*c]c.sqlite3_file, op: c_int, arg: ?*anyopaque) callconv(.c) c_int {
    const f = asFile(file);
    if (op == c.SQLITE_FCNTL_TRACE) {
        if (fault.mutated("no-statement-trace") or fault.mutated("trace-missing-trusted")) return c.SQLITE_NOTFOUND;
        // A statement that uses this database starts.
        if (f.kind == .main_db) if (connFor(f)) |conn| {
            if (conn.counts_reads) conn.txn_read |= slotBit(f.member);
        };
        return c.SQLITE_NOTFOUND;
    }
    // Every handle of a private file believes that it is the last one when it
    // closes (`ioLock`), and would delete the WAL that another one has open.
    if (op == c.SQLITE_FCNTL_PERSIST_WAL and f.private) {
        @as(*c_int, @ptrCast(@alignCast(arg.?))).* = 1;
        return c.SQLITE_OK;
    }
    const rc = realMethods(f).xFileControl.?(f.real, op, arg);
    if (op == c.SQLITE_FCNTL_COMMIT_PHASETWO and f.kind == .main_db) {
        if (connFor(f)) |conn| {
            if (conn.in_commit and conn.share) return conn.sharePhaseTwo();
            conn.phaseTwo();
        }
    }
    return rc;
}

fn ioSectorSize(file: [*c]c.sqlite3_file) callconv(.c) c_int {
    const f = asFile(file);
    return realMethods(f).xSectorSize.?(f.real);
}

fn ioDeviceCharacteristics(file: [*c]c.sqlite3_file) callconv(.c) c_int {
    const f = asFile(file);
    return realMethods(f).xDeviceCharacteristics.?(f.real);
}

fn ioShmMap(file: [*c]c.sqlite3_file, page: c_int, size: c_int, extend: c_int, out: [*c]?*volatile anyopaque) callconv(.c) c_int {
    const f = asFile(file);
    var rc = shmMap(f, page, size, extend, out);
    // The first opener truncates the file, which Windows refuses while a
    // process that is ending still has a view of it (3.7 of
    // notes/cwal-windows.md). SQLite reports an I/O error for that, not
    // busy, and keeps its handles, so the same call can be made again.
    if (os.remnant_ms != 0 and rc == c.SQLITE_IOERR_TRUNCATE) {
        const deadline = monotonicNs() + os.remnant_ms * std.time.ns_per_ms;
        while (rc == c.SQLITE_IOERR_TRUNCATE and monotonicNs() < deadline) {
            os.sleepUs(1000);
            rc = shmMap(f, page, size, extend, out);
        }
    }
    if (rc == c.SQLITE_OK and page == 0 and out.* != null) f.shm0 = @volatileCast(out.*);
    return rc;
}

fn ioShmLock(file: [*c]c.sqlite3_file, offset: c_int, n: c_int, flags: c_int) callconv(.c) c_int {
    const f = asFile(file);
    fault.event("shm-lock");
    const conn: ?*Conn = if (connFor(f)) |cn| (if (cn.mode == .cwal) cn else null) else null;
    // Exclusive locks on the checkpoint byte: checkpoints, snapshot recovery
    // and wal-index recovery (which locks 1..2).
    const ckpt_exclusive = offset <= wal_ckpt_lock and wal_ckpt_lock < offset + n and flags & c.SQLITE_SHM_EXCLUSIVE != 0;
    if (conn) |cn| {
        // A write, or SQLite's own wal-index rebuild. SQLite asks for this
        // byte alone, never within a range (sqlite3.c: every WAL_WRITE_LOCK
        // request has n = 1).
        if (offset == wal_write_lock and n == 1) return cn.writeLockRequest(f, flags);
        if (cn.opening and offset == wal_ckpt_lock and n == 1 and flags & c.SQLITE_SHM_SHARED != 0) {
            if (cn.ckptLockShared(f.member, flags & c.SQLITE_SHM_LOCK != 0)) return c.SQLITE_OK;
        }
        // A checkpoint runs only under R[m] EX (`checkpointMember`), or
        // while no other handle has the set open.
        if (offset == wal_ckpt_lock and n == 1 and flags == c.SQLITE_SHM_LOCK | c.SQLITE_SHM_EXCLUSIVE) {
            if (cn.lost_pending and !fault.mutated("lost-checkpointed")) return c.SQLITE_BUSY;
            const own = cn.ckpt_member != null and cn.ckpt_member.? == f.member;
            if (!fault.mutated("no-ckpt-gate") and !cn.alone_held and !own) {
                cn.stats.checkpoint_denied += 1;
                return c.SQLITE_BUSY;
            }
        }
        // SQLite asks read slots 1..4 in turn, from slot 1, to raise a mark.
        if (flags == c.SQLITE_SHM_LOCK | c.SQLITE_SHM_EXCLUSIVE and n == 1 and
            offset > wal_read_lock0 and offset < wal_read_lock0 + 5 and keepsReadMark(cn, f))
        {
            if (offset == wal_read_lock0 + 1) cn.stats.mark_skips += 1;
            return c.SQLITE_BUSY;
        }
        // SQLite restarts the WAL before a transaction's first frame, once it
        // is checkpointed and no reader uses it, whoever holds its write
        // lock. Another handle may have committed there since if this one
        // has not reserved the member, and only `checkpointMember` and a
        // handle alone with the set may then overwrite it (#837). To SQLite
        // this is a reader in the way: it appends.
        if (offset == wal_read_lock0 + 1 and n == 4 and flags == c.SQLITE_SHM_LOCK | c.SQLITE_SHM_EXCLUSIVE and
            cn.r_ex & slotBit(f.member) == 0 and !cn.alone_held and !fault.mutated("unreserved-restart"))
        {
            cn.log("no WAL restart without the reservation (member {d})", .{f.member});
            return c.SQLITE_BUSY;
        }
        // The retention gate (#360 G1): SQLite takes read slots 1..4
        // exclusive together only to restart or truncate the WAL.
        if (cn.repl) |r| if (offset == wal_read_lock0 + 1 and n == 4 and flags == c.SQLITE_SHM_LOCK | c.SQLITE_SHM_EXCLUSIVE) {
            const live = liveOf(f) orelse return c.SQLITE_BUSY;
            if (!r.gate(f.member, live)) return c.SQLITE_BUSY;
        };
        // A read of a member the open transaction did not declare (#313).
        if (flags == c.SQLITE_SHM_LOCK | c.SQLITE_SHM_SHARED and n == 1 and
            offset >= wal_read_lock0 and offset < wal_read_lock0 + 5 and cn.outsideFootprint(f.member, false))
            return cn.refusalCode();
        if (ckpt_exclusive and flags & c.SQLITE_SHM_UNLOCK != 0 and cn.ckpt_ex[f.member]) {
            // Retire the checkpointer after everything it wrote but before
            // it releases the lock: the counter includes a live process
            // exactly while it holds the lock (see resetCheckpointers).
            test_delay.point("ckpt-pre-dec");
            cn.syncPartialCheckpoint(f);
            cn.ckpt_ex[f.member] = false;
            _ = @atomicRmw(u64, &cn.snap.?.ckpt, .Sub, 1, .seq_cst);
            test_delay.point("ckpt-post-dec");
        }
        if (cn.ckpt_ex[f.member] and offset == wal_read_lock0 and n == 1 and flags == c.SQLITE_SHM_LOCK | c.SQLITE_SHM_EXCLUSIVE and hooks and test_delay.ckpt_scan_delay_us != 0) {
            os.sleepUs(test_delay.ckpt_scan_delay_us);
        }
    }
    if (conn) |cn| if (offset == 1 and n >= 2 and flags == c.SQLITE_SHM_UNLOCK | c.SQLITE_SHM_EXCLUSIVE) cn.rebuilt(f.member);
    const rc = shmLock(f, offset, n, flags);
    if (conn) |cn| {
        if (offset == 1 and n >= 2 and flags == c.SQLITE_SHM_LOCK | c.SQLITE_SHM_EXCLUSIVE and rc == c.SQLITE_OK)
            cn.rebuildStarts(f.member);
        if (offset == 1 and n >= 2 and flags & c.SQLITE_SHM_EXCLUSIVE != 0 and flags & c.SQLITE_SHM_LOCK != 0)
            cn.log("wal-index recovery lock member {d} rc={d}", .{ f.member, rc });
        if (ckpt_exclusive and flags & c.SQLITE_SHM_LOCK != 0 and rc == c.SQLITE_OK) {
            // Announce the checkpointer before SQLite, holding the lock, can
            // look at read marks or write anything.
            test_delay.point("ckpt-pre-inc");
            _ = @atomicRmw(u64, &cn.snap.?.ckpt, .Add, ckpt_started + 1, .seq_cst);
            // Full barrier: the increment must be visible before this
            // checkpointer loads any read mark (a reader stores its mark,
            // then loads the counter). On ARM64 a seq_cst read-modify-write
            // does not order later plain loads after its store. SQLite's
            // walIndexReadHdr also issues one before the scan.
            shmBarrier(f);
            cn.ckpt_ex[f.member] = true;
            cn.stats.ckpt_locks += 1;
            test_delay.point("ckpt-locked");
        }
        // A read of the member: SQLite starts each read on one read mark.
        if (rc == c.SQLITE_OK and n == 1 and flags == c.SQLITE_SHM_LOCK | c.SQLITE_SHM_SHARED and
            offset >= wal_read_lock0 and offset < wal_read_lock0 + 5)
        {
            const durable = cn.readsDurable(f.member);
            if (durable != .yes) {
                _ = shmLock(f, offset, n, c.SQLITE_SHM_UNLOCK | c.SQLITE_SHM_SHARED);
                // SQLite takes `SQLITE_BUSY` as a sign to start again.
                return if (durable == .again) c.SQLITE_BUSY else cn.refusalCode();
            }
            if (cn.joined and !cn.joinRead(f.member)) {
                _ = shmLock(f, offset, n, c.SQLITE_SHM_UNLOCK | c.SQLITE_SHM_SHARED);
                return cn.refusalCode();
            }
            cn.read_touched |= slotBit(f.member);
            cn.noteView(f.member);
            if (hooks) test_delay.hitm("read-m", f.member);
            if ((cn.txn == .none or cn.cut_mask & slotBit(f.member) == 0) and !cn.readsFinal(f)) cn.rawRead();
        }
    }
    return rc;
}

/// Whether to refuse, without a system call, SQLite's exclusive request on
/// read slot 1..4 of f's member, by which a read raises that slot's mark to
/// the head before it locks it shared (sqlite3.c walTryBeginRead). Only in a
/// declared transaction holding R[m] (taken before its first statement),
/// and only while some mark is usable: not READMARK_NOT_USED and at or below
/// the live mxFrame. SQLite then reads at the best usable mark, locked
/// shared and checked as it does when other readers hold every slot. Its
/// snapshot is still the head (R[m] keeps other writers out, the write-lock
/// pin keeps out connections outside the protocol); a lower mark only
/// limits how far a checkpoint may copy meanwhile, and no CWAL checkpoint
/// of m runs under R[m]. Without a usable mark SQLite would retry until
/// SQLITE_PROTOCOL, so the request goes to the VFS. Optimistic reads keep
/// SQLite's update: one at an opened snapshot older than the head scans
/// for a mark at or below that snapshot, which this check cannot see.
fn keepsReadMark(conn: *const Conn, f: *const File) bool {
    if (conn.txn != .declared or (conn.r_ex | conn.r_sh) & slotBit(f.member) == 0) return false;
    if (fault.mutated("no-mark-skip")) return false;
    if (fault.mutated("mark-skip-unchecked")) return true;
    const shm: [*]u8 = @ptrCast(f.shm0 orelse return false);
    const mx = @atomicLoad(u32, @as(*u32, @ptrCast(@alignCast(@volatileCast(shm + 16)))), .seq_cst);
    for (1..5) |r| {
        const mark = @atomicLoad(u32, @as(*u32, @ptrCast(@alignCast(@volatileCast(shm + 100 + 4 * r)))), .seq_cst);
        if (mark != 0xffffffff and mark <= mx) return true;
    }
    return false;
}

/// Take SQLite's WAL write lock on f's member SHARED for this connection,
/// through the unix VFS, and keep it until `unpinWriteLock`. The protocol's
/// own write locks never reach the unix VFS (`Conn.writeLockRequest`); the
/// pin is what keeps every connection outside the protocol from taking the
/// lock meanwhile, in this process (SQLite's per-file lock counts) and in
/// others (the fcntl lock): such a connection cannot write the member, run
/// a FULL, RESTART or TRUNCATE checkpoint, or rebuild the wal-index while a
/// handle of the set may be writing it. Only the first pin of a file in this
/// process makes a system call. Fails (SQLITE_BUSY) while such a connection
/// holds the write lock.
fn pinWriteLock(f: *File) c_int {
    if (f.pinned or fault.mutated("no-write-lock-pin")) return c.SQLITE_OK;
    const rc = shmLock(f, wal_write_lock, 1, c.SQLITE_SHM_LOCK | c.SQLITE_SHM_SHARED);
    if (rc == c.SQLITE_OK) f.pinned = true;
    return rc;
}

/// Release the pin before the wal-index is unmapped: SQLite's unix VFS
/// frees a connection's lock state at unmap without releasing its locks, so
/// a pin held through it would keep the write lock taken in this process
/// until every connection to the file closed.
fn unpinWriteLock(f: *File) void {
    if (!f.pinned) return;
    _ = shmLock(f, wal_write_lock, 1, c.SQLITE_SHM_UNLOCK | c.SQLITE_SHM_SHARED);
    f.pinned = false;
}

/// A member's WAL as its wal-index header describes it, all 0 before
/// SQLite mapped it: the frame count (mxFrame), how many of them no
/// checkpoint has copied yet (less nBackfill) and the first salt, which
/// changes at each restart. A fully copied WAL has no uncopied frames: the
/// writer's first frame of its next transaction restarts it, unless a
/// reader holds one of read marks 1..4. `page` is the page size.
const WalFrames = struct {
    frames: u32 = 0,
    uncopied: u32 = 0,
    salt: u32 = 0,
    page: u32 = 0,

    /// `count` frames of 4 KiB pages, for this WAL: as many bytes of larger
    /// pages, and as many frames of smaller ones, because a WAL's readers
    /// look up frames.
    fn limit(wal: WalFrames, count: u32) u32 {
        return framesFor(count, wal.page);
    }
};

/// `WalFrames.limit` for pages of `page` bytes.
fn framesFor(count: u32, page: u32) u32 {
    if (page <= 4096) return count;
    return @max(1, count / (page / 4096));
}

fn walFrames(f: ?*File) WalFrames {
    const shm: [*]u8 = @ptrCast((f orelse return .{}).shm0 orelse return .{});
    const mx_frame = @atomicLoad(u32, @as(*u32, @ptrCast(@alignCast(shm + 16))), .seq_cst);
    const salt = @atomicLoad(u32, @as(*u32, @ptrCast(@alignCast(shm + 32))), .seq_cst);
    const backfill = @atomicLoad(u32, @as(*u32, @ptrCast(@alignCast(shm + 96))), .seq_cst);
    // 65536 is stored as 1.
    const page: u32 = @atomicLoad(u16, @as(*u16, @ptrCast(@alignCast(shm + 14))), .seq_cst);
    return .{ .frames = mx_frame, .uncopied = mx_frame -| backfill, .salt = salt, .page = if (page == 1) 65536 else page };
}

fn ioShmBarrier(file: [*c]c.sqlite3_file) callconv(.c) void {
    const f = asFile(file);
    // SQLite issues barriers around wal-index header writes, so this marks
    // the points where a member publishes a commit.
    fault.event("shm-barrier");
    if (hooks and f.kind == .main_db) {
        if (connFor(f)) |conn| {
            const b = slotBit(f.member);
            if (conn.in_commit and conn.frame_seen & b != 0 and conn.write_locked & b != 0) {
                test_delay.hitm("hdr-m", f.member);
                if (test_delay.hdr_delay_us > 0) os.sleepUs(test_delay.hdr_delay_us);
            }
        }
    }
    shmBarrier(f);
}

fn ioShmUnmap(file: [*c]c.sqlite3_file, delete_flag: c_int) callconv(.c) c_int {
    const f = asFile(file);
    unpinWriteLock(f);
    return shmUnmap(f, delete_flag);
}

// ---------------------------------------------------------------------------
// WAL files and commit markers
// ---------------------------------------------------------------------------

/// SQLite's WAL checksum (sqlite3.c walChecksumBytes): words are big-endian
/// when the header magic has its low bit set, little-endian otherwise.
fn walChecksum(big: bool, bytes: []const u8, s: *[2]u32) void {
    const endian: std.builtin.Endian = if (big) .big else .little;
    var i: usize = 0;
    while (i < bytes.len) : (i += 8) {
        s[0] +%= std.mem.readInt(u32, bytes[i..][0..4], endian) +% s[1];
        s[1] +%= std.mem.readInt(u32, bytes[i + 4 ..][0..4], endian) +% s[0];
    }
}

/// `page_frame` is the offset of the commit's last frame for `page`; `end` is
/// the offset just past the commit's last frame.
const LastCommit = struct { start: i64, end: i64 = 0, writes_page: bool, page_frame: i64 = 0 };

/// The last commit in the WAL behind `fd`: the offset at which it starts (the
/// end of the commit before it, or the end of the header if it is the only
/// one), and whether one of its frames holds database page `page`. Frames
/// are accepted as SQLite's WAL recovery accepts them: the header is valid,
/// and each frame carries the header salts and continues the checksum
/// chain. Null if the WAL holds no valid commit.
fn walLastCommit(fd: c_int, limit: i64, page: u32) ?LastCommit {
    var unread: Unread = .no;
    return walScan(fd, limit, page, &unread);
}

/// Write the commits of a WAL again as they are, and sync it. They can be there
/// only in the system's memory: the process that wrote them died before its
/// sync, or its sync failed, which the system tells once (#953). Whoever reads
/// them next would lose them with the power.
fn keepWal(fd: c_int, path: [:0]const u8) Error!void {
    var unread: Unread = .no;
    const found = walScan(fd, whole_wal, 0, &unread);
    if (fault.shouldFail("recover-keep-read")) unread = .failed;
    // There can be commits after those it found.
    if (unread == .failed and !fault.mutated("recover-keep-unsaid")) return error.Io;
    const last = found orelse return;
    fault.event("recover-keep");
    const size = 256 * 1024;
    const buffer = std.heap.c_allocator.alloc(u8, size) catch return error.Io;
    defer std.heap.c_allocator.free(buffer);
    var offset: i64 = 0;
    while (offset < last.end) {
        const part = buffer[0..@intCast(@min(size, last.end - offset))];
        if (os.pread(fd, part.ptr, part.len, offset) != @as(isize, @intCast(part.len))) return error.Io;
        if (fault.powerLoss()) overlay.add(path, offset, part) else if (os.pwrite(fd, part.ptr, part.len, offset) != @as(isize, @intCast(part.len))) return error.Io;
        offset += @intCast(part.len);
    }
    fault.event("recover-keep-sync");
    if (fault.shouldFail("recover-keep-sync")) return error.Io;
    if (fault.powerLoss()) overlay.flush(path);
    os.sync(fd, .full) catch return error.Io;
    if (fault.powerLoss()) overlay.synced(path, false);
    fault.event("recover-kept");
}

/// Whether a search of a WAL left something out: `failed` if a read failed or
/// memory ran out, `damaged` if what it read is not the header of a WAL, or a
/// frame of this WAL that is damaged or cut short: it can have been a commit.
const Unread = enum { no, damaged, failed };

/// `walLastCommit`; sets `unread`. The WAL ends at `limit` if the file is
/// longer (`Cuts.end`).
fn walScan(fd: c_int, limit: i64, page: u32, unread: *Unread) ?LastCommit {
    var header: [wal_header_size]u8 = undefined;
    const got = os.pread(fd, &header, header.len, 0);
    unread.* = if (got < 0) .failed else .damaged;
    if (got != header.len) return null;
    const magic = std.mem.readInt(u32, header[0..4], .big);
    if (magic & 0xffff_fffe != 0x377f_0682) return null;
    const big = magic & 1 != 0;
    const page_size = std.mem.readInt(u32, header[8..12], .big);
    if (page_size < 512 or page_size > 65536 or page_size & (page_size - 1) != 0) return null;
    var s: [2]u32 = .{ 0, 0 };
    walChecksum(big, header[0..24], &s);
    if (s[0] != std.mem.readInt(u32, header[24..28], .big) or s[1] != std.mem.readInt(u32, header[28..32], .big)) return null;
    unread.* = .no;
    const frame_size: usize = wal_frame_header_size + page_size;
    const frame = std.heap.c_allocator.alloc(u8, frame_size) catch {
        unread.* = .failed;
        return null;
    };
    defer std.heap.c_allocator.free(frame);
    var last: ?i64 = null;
    var prev: i64 = wal_header_size;
    var group_writes = false;
    var last_writes = false;
    var group_frame: i64 = 0;
    var last_frame: i64 = 0;
    var offset: i64 = wal_header_size;
    while (offset < limit) : (offset += @intCast(frame_size)) {
        const n = os.pread(fd, frame.ptr, frame_size, offset);
        if (n < 0 or fault.shouldFail("scan-wal")) unread.* = .failed;
        if (n < 16 or unread.* != .no) break;
        if (!std.mem.eql(u8, frame[8..16], header[16..24])) break;
        unread.* = if (fault.mutated("damaged-frame-ignored")) .no else .damaged;
        if (n != frame_size) break;
        if (std.mem.readInt(u32, frame[0..4], .big) == 0) break;
        walChecksum(big, frame[0..8], &s);
        walChecksum(big, frame[wal_frame_header_size..], &s);
        if (s[0] != std.mem.readInt(u32, frame[16..20], .big) or s[1] != std.mem.readInt(u32, frame[20..24], .big)) break;
        unread.* = .no;
        if (std.mem.readInt(u32, frame[0..4], .big) == page) {
            group_writes = true;
            group_frame = offset;
        }
        if (std.mem.readInt(u32, frame[4..8], .big) != 0) {
            if (last) |end| prev = end;
            last = offset + @as(i64, @intCast(frame_size));
            last_writes = group_writes;
            last_frame = group_frame;
            group_writes = false;
        }
    }
    return if (last) |end| .{ .start = prev, .end = end, .writes_page = last_writes, .page_frame = last_frame } else null;
}

/// The commits in a WAL from a dead commit's start on. Nothing of the set
/// commits on a member after a dead cross-file commit (the members are
/// fenced), so the WAL holds at most that one commit there, and a second is
/// from outside the protocol. One commit alone is not proof: if the dead
/// commit's frames were never published, an outside commit overwrote them.
/// The dead commit is told by its marker number: `writeMarkers` writes it
/// into every write member before the COMMIT that opens the windows, and the
/// commit hook refuses a cross-file commit without it. So a writer that
/// died before its markers left no window, and one that died later left
/// either a commit with the number or no valid commit on the member. The
/// commit frames of a prepare have a wrong salt and never count as one; its
/// resolver commits the prepare's own marker page.
const WalTail = struct {
    commits: u32 = 0,
    /// The first commit writes the marker number asked for.
    own: bool = false,
    /// The offset at which the first commit that writes it starts.
    marked: ?i64 = null,
    /// The file ends before the dead commit's start, though the WAL was not
    /// restarted: frames from before it are missing.
    short: bool = false,
};

/// The valid commits of the WAL behind `fd` past the header `saved` that a
/// dead commit's window saved, or all of them without one. If the WAL was
/// restarted since `saved`, they start at its first frame. `limit`: as for
/// `walScan`. Adds the marker of each of them to `older`.
fn walTail(fd: c_int, limit: i64, saved: ?*const [48]u8, num: u64, mask: u32, older: ?*OlderMarkers) Error!WalTail {
    var tail: WalTail = .{};
    var header: [wal_header_size]u8 = undefined;
    const got = os.pread(fd, &header, header.len, 0);
    if (got < 0) return error.Io;
    if (got != header.len) return tail;
    const magic = std.mem.readInt(u32, header[0..4], .big);
    if (magic & 0xffff_fffe != 0x377f_0682) return tail;
    const big = magic & 1 != 0;
    const page_size = std.mem.readInt(u32, header[8..12], .big);
    if (page_size < 512 or page_size > 65536 or page_size & (page_size - 1) != 0) return tail;
    var s: [2]u32 = .{ 0, 0 };
    walChecksum(big, header[0..24], &s);
    if (s[0] != std.mem.readInt(u32, header[24..28], .big) or s[1] != std.mem.readInt(u32, header[28..32], .big)) return tail;
    const frame_size: usize = wal_frame_header_size + page_size;
    const frame = std.heap.c_allocator.alloc(u8, frame_size) catch return error.Io;
    defer std.heap.c_allocator.free(frame);
    var offset: i64 = wal_header_size;
    if (saved) |h| if (std.mem.eql(u8, header[16..24], h[32..40]) and hdrMx(h) != 0) {
        offset += @as(i64, hdrMx(h)) * @as(i64, @intCast(frame_size));
        if ((fileSize(fd) orelse return error.Io) < offset) {
            tail.short = !fault.mutated("short-wal-emptied");
            return tail;
        }
        // The checksum chain goes on from the last kept frame's.
        var sums: [8]u8 = undefined;
        if (os.pread(fd, &sums, sums.len, offset - @as(i64, @intCast(frame_size)) + 16) != sums.len) return error.Io;
        s = .{ std.mem.readInt(u32, sums[0..4], .big), std.mem.readInt(u32, sums[4..8], .big) };
    };
    var start = offset;
    var marked = false;
    while (offset < limit) : (offset += @intCast(frame_size)) {
        const n = os.pread(fd, frame.ptr, frame_size, offset);
        if (n < 0) return error.Io;
        if (n != frame_size) break;
        if (!std.mem.eql(u8, frame[8..16], header[16..24])) break;
        if (std.mem.readInt(u32, frame[0..4], .big) == 0) break;
        walChecksum(big, frame[0..8], &s);
        walChecksum(big, frame[wal_frame_header_size..], &s);
        if (s[0] != std.mem.readInt(u32, frame[16..20], .big) or s[1] != std.mem.readInt(u32, frame[20..24], .big)) break;
        const page = frame[wal_frame_header_size..];
        if (pageMarker(page)) |marker| {
            if (marker.txn == num and marker.mask == mask) marked = true;
        }
        if (older) |o| o.frame(std.mem.readInt(u32, frame[0..4], .big), page);
        if (std.mem.readInt(u32, frame[4..8], .big) == 0) continue;
        if (older) |o| o.commit();
        if (marked) {
            if (tail.commits == 0) tail.own = true;
            if (tail.marked == null) tail.marked = start;
        }
        tail.commits += 1;
        start = offset + @as(i64, @intCast(frame_size));
        marked = false;
    }
    return tail;
}

/// The newest commit in a WAL that names each member, from the markers of all
/// its commits.
const OlderMarkers = struct {
    /// The marker table's root page now.
    root: u32,
    txn: [max_members]u64 = @splat(0),
    schema: ?u32 = null,
    /// Page 1 of the database file.
    file: ?PageOne = null,
    /// Of the commit that is being read.
    marker: ?Marker = null,
    moved: bool = false,

    const PageOne = struct {
        /// No later version of the page has a lower one.
        change: u32,
        /// The schema's number, which only grows.
        schema: u32,

        const size = 44;

        fn of(page: *const [size]u8) PageOne {
            return .{ .change = std.mem.readInt(u32, page[24..28], .big), .schema = std.mem.readInt(u32, page[40..44], .big) };
        }
    };

    fn frame(older: *OlderMarkers, number: u32, page: []const u8) void {
        if (number == older.root) older.marker = pageMarker(page);
        if (number != 1) return;
        const one: PageOne = .of(page[0..PageOne.size]);
        // The first page 1 in the WAL, which a commit also writes to make the
        // file larger. Unless a checkpoint copied this version or a later one
        // into the file, the file has the version before it.
        if (older.schema == null and !fault.mutated("hidden-by-growth")) if (older.file) |file| {
            if (file.change < one.change or fault.mutated("hidden-copied-schema")) older.schema = file.schema;
        };
        if (older.schema != one.schema) older.moved = true;
        older.schema = one.schema;
    }

    fn commit(older: *OlderMarkers) void {
        // Dropping a table or VACUUM can move the marker table to a page that
        // had another table's rows, which can look like a marker. Both change
        // the schema's number. What it was before the first page 1 in the WAL
        // is not known if a checkpoint copied that page (`frame`).
        if (older.moved and !fault.mutated("hidden-moved-root")) older.txn = @splat(0);
        if (older.marker) |marker| for (&older.txn, 0..) |*txn, i| {
            if (marker.mask & slotBit(i) != 0) txn.* = @max(txn.*, marker.txn);
        };
        older.marker = null;
        older.moved = false;
    }
};

/// The row k = 0 of the marker table, if `page` is that table. Main's has a
/// second row, k = 1 (`Conn.createMarkers` in cwal_set.zig), so the table is
/// always one leaf. Read from the image, not through the schema: a connection
/// outside the protocol may have changed that, and dropping a table can move
/// another one's root page (auto_vacuum).
fn pageMarker(page: []const u8) ?Marker {
    const cells = std.mem.readInt(u16, page[3..5], .big);
    if (page[0] != 0x0d or cells == 0 or cells > 2) return null;
    // The cells are in key order.
    const at: usize = std.mem.readInt(u16, page[8..10], .big);
    // Payload size, rowid 0, then a record header of 4 bytes: k is the
    // rowid, stored as NULL, and the types of txn and mask.
    if (at < 10 or at + 6 > page.len) return null;
    const cell = page[at..];
    if (cell[0] < 4 or cell[0] > 4 + 16 or cell[1] != 0 or cell[2] != 4 or cell[3] != 0) return null;
    if (2 + @as(usize, cell[0]) > cell.len) return null;
    var body = cell[6 .. 2 + @as(usize, cell[0])];
    const txn = recordInt(cell[4], &body) orelse return null;
    const members = recordInt(cell[5], &body) orelse return null;
    return .{ .txn = @bitCast(txn), .mask = std.math.cast(u32, members) orelse return null };
}

/// The integer of SQLite serial type `kind` at the start of `body`, which
/// then starts after it.
fn recordInt(kind: u8, body: *[]const u8) ?i64 {
    const size: usize = switch (kind) {
        1...4 => kind,
        5 => 6,
        6 => 8,
        8 => return 0,
        9 => return 1,
        else => return null,
    };
    if (size > body.len) return null;
    var v: i64 = @as(i8, @bitCast(body.*[0]));
    for (body.*[1..size]) |byte| v = v << 8 | byte;
    body.* = body.*[size..];
    return v;
}

/// `root` is the marker table's root page, which every marker update writes.
pub const Marker = struct { txn: u64 = 0, mask: u32 = 0, root: u32 = 0 };

/// The name SQLite gives a file: absolute, with symlinks resolved. SQLite
/// puts a database's -wal and -shm next to this name, so recovery and the
/// set's lock files must use it too. SQLite on Windows resolves nothing,
/// so there it is given the resolved name. The caller frees it (`c_allocator`).
pub fn fullPath(p: []const u8) Error![:0]u8 {
    const vfs = c.sqlite3_vfs_find(os.vfs_name) orelse return error.Io;
    var in: [1100]u8 = undefined;
    const z = bufPrintZ(&in, "{s}", .{p}) catch return error.Io;
    if (builtin.os.tag == .windows) {
        var real: os.PathBuf = undefined;
        if (os.resolveName(z, &real)) |name| return std.heap.c_allocator.dupeSentinel(u8, name, 0) catch error.Io;
    }
    var out: [1024]u8 = @splat(0);
    // SQLITE_OK_SYMLINK (SQLITE_OK with an extended code) means a symlink
    // was followed.
    if (vfs.*.xFullPathname.?(vfs, z.ptr, out.len, &out) & 0xff != c.SQLITE_OK) return error.Io;
    return std.heap.c_allocator.dupeSentinel(u8, std.mem.sliceTo(&out, 0), 0) catch error.Io;
}

/// Whether two names are one file's (`fullPath`), the file being there or not.
pub fn sameName(a: []const u8, b: []const u8) Error!bool {
    const x = try fullPath(a);
    defer std.heap.c_allocator.free(x);
    const y = try fullPath(b);
    defer std.heap.c_allocator.free(y);
    return std.mem.eql(u8, x, y);
}

/// A file by device and inode, and its number of hard links. `btime` is
/// its birth time in nanoseconds since the epoch, 0 where the file system
/// does not report one: a file deleted and created again can reuse the
/// inode number (ext4 does at once) but not the birth time.
pub const FileId = struct {
    dev: u64,
    ino: u64,
    links: u64,
    btime: u64 = 0,

    pub fn same(a: FileId, b: FileId) bool {
        return a.dev == b.dev and a.ino == b.ino;
    }
};

/// The file at a path, following symlinks; null if that fails.
pub fn fileId(path: [*:0]const u8) ?FileId {
    return os.fileId(path) catch null;
}

/// Checks of a path whose "nothing is there" makes the caller delete or
/// overwrite something, or take a set for another kind. Only the system's own
/// "not found" counts as that, any other error is returned: after a disk error
/// `os.exists` and `fileId` answer the same as for a missing file (#920).
/// `what` is the check for tests: the tag `check-<what>` makes it fail.
pub const certain = struct {
    pub fn exists(path: [*:0]const u8, comptime what: []const u8) os.Error!bool {
        const checked = if (fault.shouldFail("check-" ++ what)) error.Io else os.access(path);
        checked catch |err| return if (isMissing(err, what)) false else err;
        return true;
    }

    pub fn fileId(path: [*:0]const u8, comptime what: []const u8) os.Error!?FileId {
        const checked = if (fault.shouldFail("check-" ++ what)) error.Io else os.fileId(path);
        return checked catch |err| if (isMissing(err, what)) null else err;
    }

    /// Whether there is a file at `path`, which this process can open. Not for
    /// a file that has locks of this process.
    pub fn opens(path: [*:0]const u8, comptime what: []const u8) os.Error!bool {
        const opened = if (fault.shouldFail("check-" ++ what)) error.Io else os.open(path, .{});
        os.close(opened catch |err| return if (isMissing(err, what)) false else err);
        return true;
    }

    // Test mutations unsure-<what>: any error means missing, as before #920.
    fn isMissing(err: os.Error, comptime what: []const u8) bool {
        return err == error.NotFound or fault.mutated("unsure-" ++ what);
    }
};

/// A file's identity, size and change times. Equal stamps mean nothing
/// wrote the file in between, up to the file system's timestamp
/// granularity: a same-size write within one tick goes unseen.
pub const FileStamp = extern struct {
    dev: u64 = 0,
    ino: u64 = 0,
    size: u64 = 0,
    mtime_sec: i64 = 0,
    mtime_nsec: u64 = 0,
    ctime_sec: i64 = 0,
    ctime_nsec: u64 = 0,

    fn same(a: FileStamp, b: FileStamp) bool {
        return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
    }

    /// The same file, which nothing wrote to in between. Not its change time:
    /// as root, SQLite sets the owner of a WAL each time it opens it (#945).
    fn unwritten(a: FileStamp, b: FileStamp) bool {
        if (a.dev != b.dev or a.ino != b.ino) return false;
        return if (fault.mutated("cut-by-size")) a.size == b.size else a.sameContent(b);
    }

    /// The same size and modification time. A rename keeps both; so does a
    /// copy that preserves times.
    fn sameContent(a: FileStamp, b: FileStamp) bool {
        return a.size == b.size and a.mtime_sec == b.mtime_sec and a.mtime_nsec == b.mtime_nsec;
    }
};

/// What a member's database file must be while its set is open, or after its
/// last process died (#631). Only a checkpoint, and a change of its protection,
/// writes the file. Before the first write the stamp becomes unknown, on the
/// disk too, and once the file is synced it shows the new size and time, while
/// the checkpoint lock, or having the set alone, still keeps others out. After
/// a death in between, the next open that has the set alone syncs the file and
/// gives it its stamp (`Conn.settleLive`). So a stamp that counts is never older than
/// the file, whatever a power loss keeps of the page.
pub const LiveStamp = extern struct {
    size: u64 = 0,
    mtime_ns: i64 = 0,
    /// `whoOf` the file's path. A handle that has not seen a membership change
    /// yet can still checkpoint the store that had the slot before.
    who: u64 = 0,
    /// `sumOf` the rest, or one of the values below.
    sum: u64 = unknown,

    /// Shows nothing, and so does the disk.
    const unknown: u64 = 0;
    /// Shows nothing, but the disk may still show the stamp before.
    const unsynced: u64 = 1;
    /// `who` of a store whose unbind may not have committed (`liveLeaving`).
    const leaving: u64 = 1;

    fn of(stamp: FileStamp, who: u64) LiveStamp {
        var live: LiveStamp = .{ .size = stamp.size, .mtime_ns = @truncate(@as(i128, stamp.mtime_sec) * std.time.ns_per_s + stamp.mtime_nsec), .who = who };
        live.sum = live.sumOf();
        return live;
    }

    fn sumOf(live: LiveStamp) u64 {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&live)[0..@offsetOf(LiveStamp, "sum")]) | 2;
    }

    fn known(live: LiveStamp) bool {
        return live.sum == live.sumOf() or fault.mutated("live-any-sum") and live.sum > unsynced;
    }

    fn shows(live: LiveStamp, now: FileStamp) bool {
        const other: LiveStamp = .of(now, live.who);
        return live.size == other.size and live.mtime_ns == other.mtime_ns;
    }

    fn whoOf(path: []const u8) u64 {
        return std.hash.Wyhash.hash(1, path) | 2;
    }
};

/// Header and checkpoint info of a member's wal-index (`-shm`), read raw:
/// the first connection to open the member truncates it.
const ShmHead = [136]u8;

fn readShmHead(path: [:0]const u8) ?ShmHead {
    var buf: [1100]u8 = undefined;
    const shm_path = bufPrintZ(&buf, "{s}-shm", .{path}) catch return null;
    const fd = os.open(shm_path, .{}) catch return null;
    defer os.close(fd);
    var shm: ShmHead = undefined;
    if (!os.readLocked(fd, &shm)) return null;
    return shm;
}

/// Whether a completed checkpoint copied WAL frames past byte offset keep
/// into the database file, according to the wal-index. CWAL checkpoints
/// only between commits, so this means a connection outside the protocol
/// checkpointed a torn commit; truncating the WAL would no longer remove it.
/// Detected: nBackfill past keep in this WAL's wal-index, or a wal-index one
/// restart ahead of this WAL (SQLite restarts a WAL only after checkpointing
/// all of it, and a writer that dies before writing the new WAL header
/// leaves the old frames). A checkpointer that died before finishing
/// (nBackfill not yet advanced), or a lost -shm, is not detected.
fn backfilledPast(head: ?ShmHead, wal_fd: c_int, keep: i64) Error!bool {
    const shm = head orelse return false;
    // Two equal, initialised copies of the header.
    if (!std.mem.eql(u8, shm[0..48], shm[48..96]) or shm[12] == 0) return false;
    var header: [wal_header_size]u8 = undefined;
    if (os.pread(wal_fd, &header, header.len, 0) != header.len) return error.Io;
    // A restart increments salt-1 (walRestartHdr); both are stored big-endian.
    if (std.mem.readInt(u32, shm[32..36], .big) == std.mem.readInt(u32, header[16..20], .big) +% 1) return true;
    if (!std.mem.eql(u8, shm[32..40], header[16..24])) return false;
    const frame_size: i64 = wal_frame_header_size + @as(i64, std.mem.readInt(u32, header[8..12], .big));
    const kept_frames = @divTrunc(keep - wal_header_size, frame_size);
    return std.mem.readInt(u32, shm[96..100], native_endian) > kept_frames;
}

/// Whether the wal-index shows that no checkpoint started to copy WAL
/// frames past byte offset keep. SQLite sets nBackfillAttempted before the
/// first copy. Only a WAL restart lowers it, with new salts, and recovery,
/// after its check; a rebuild sets it to the last frame. Not known without
/// a valid header for this WAL, or in an index made anew whose rebuild may
/// have died between the header and that value: its read marks are still 0,
/// or a checkpoint that died as well has set them (`attemptedKnown`).
fn noneAttemptedPast(head: ?ShmHead, wal_fd: c_int, keep: i64) bool {
    const shm = head orelse return false;
    if (!hdrValid(shm[0..48], shm[0..48]) or std.mem.readInt(u32, shm[108..112], native_endian) == 0) return false;
    var header: [wal_header_size]u8 = undefined;
    if (os.pread(wal_fd, &header, header.len, 0) != header.len) return false;
    if (!std.mem.eql(u8, shm[32..40], header[16..24])) return false;
    const frame_size: i64 = wal_frame_header_size + @as(i64, std.mem.readInt(u32, header[8..12], .big));
    const kept: u32 = @intCast(@divTrunc(keep - wal_header_size, frame_size));
    if (!attemptedKnown(shm[0..48], kept) and !fault.mutated("unfinished-rebuild-trusted")) return false;
    return std.mem.readInt(u32, shm[128..132], native_endian) <= kept;
}

/// A member's commit marker as SQLite sees the file (database plus valid
/// WAL frames). Opened through this VFS without a connection id, so the
/// power-loss model applies but no protocol hook runs; the connection does
/// not checkpoint on close. Busy if another connection holds the file for
/// longer than `wait_ms`, as for `ownMember`.
fn readMarker(path: [:0]const u8, wait_ms: c_int) Error!Marker {
    var db: ?*c.sqlite3 = null;
    defer if (db) |d| {
        _ = c.sqlite3_close(d);
    };
    if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, "cwal") != c.SQLITE_OK) return error.Sqlite;
    _ = c.sqlite3_db_config(db, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    _ = c.sqlite3_busy_timeout(db, wait_ms);
    return markerIn(db, false);
}

/// Open a member for recovery so that no other connection uses it until the
/// returned handle closes (#351). In exclusive locking mode SQLite takes an
/// EXCLUSIVE database-file lock before it opens the WAL and keeps the
/// wal-index in heap memory, so it neither reads nor rebuilds the member's
/// -shm. Every other connection of this SQLite library, in any process,
/// takes a SHARED lock before it maps the -shm and holds it while it has the
/// member open in WAL mode (sqlite3WalClose relies on the same rule), so an
/// open outside connection makes this fail with Busy after `wait_ms`, and a
/// later one gets SQLITE_BUSY. In this process the lock goes through
/// SQLite's per-inode lock accounting, so it sees other connections here as
/// well, and SQLite defers closing a descriptor of a locked file. Close it
/// with sqlite3_close; it never checkpoints. Null when SQLite opens the
/// member read-only (this process cannot write it, #296): the EXCLUSIVE
/// lock needs a descriptor open for writing, so the member cannot be
/// owned, and recovery must leave its -shm alone.
fn ownMember(path: [:0]const u8, wait_ms: c_int) Error!?*c.sqlite3 {
    var db: ?*c.sqlite3 = null;
    errdefer if (db) |d| {
        _ = c.sqlite3_close(d);
    };
    if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, "cwal") != c.SQLITE_OK) return error.Sqlite;
    if (c.sqlite3_db_readonly(db, "main") == 1) {
        _ = c.sqlite3_close(db);
        return null;
    }
    _ = c.sqlite3_db_config(db, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    // What it writes stays in the WAL, so the file keeps its `LiveStamp`.
    _ = c.sqlite3_wal_autocheckpoint(db, 0);
    _ = c.sqlite3_busy_timeout(db, wait_ms);
    if (c.sqlite3_exec(db, "pragma locking_mode=exclusive", null, null, null) != c.SQLITE_OK) return error.Sqlite;
    return switch (c.sqlite3_exec(db, "select count(*) from sqlite_schema", null, null, null) & 0xff) {
        c.SQLITE_OK => db.?,
        c.SQLITE_BUSY => error.Busy,
        else => error.Sqlite,
    };
}

/// How long an open, or a call on an open handle, waits in all for other
/// processes that keep the set or a store file to themselves (#918): the busy
/// timeout, but not less than `least_ms`. Only the waits count, not what the
/// call does between them, such as a long recovery.
pub const Patience = struct {
    left_ns: u64,
    /// A wait ended for want of patience: the call fails with `Busy`.
    ended: bool = false,
    began_ns: u64,

    /// What an open with busy timeout 0 waits for a lock, too.
    pub const least_ms = 10_000;

    pub fn init(busy_timeout_ms: u64) Patience {
        const least = if (hooks) test_delay.least_wait_ms orelse least_ms else least_ms;
        return .{ .left_ns = @max(busy_timeout_ms, least) *| std.time.ns_per_ms, .began_ns = monotonicNs() };
    }

    /// Take `fd` exclusively.
    pub fn lock(self: *Patience, fd: c_int) error{ Busy, Io }!void {
        var pause_us: u32 = 50;
        while (true) {
            os.lockFile(fd, .exclusive, .no_wait) catch |err| {
                if (err != error.Busy) return error.Io;
                if (!self.pause(pause_us)) return error.Busy;
                pause_us = @min(2 * pause_us, 1000);
                continue;
            };
            return;
        }
    }

    /// Sleep before another try. False if the time is up.
    pub fn pause(self: *Patience, us: u32) bool {
        const start = monotonicNs();
        if (fault.mutated("own-work-counted")) self.left_ns -|= start - self.began_ns;
        if (self.left_ns == 0 and !fault.mutated("waits-forever")) {
            self.ended = true;
            return false;
        }
        os.sleepUs(us);
        self.left_ns -|= monotonicNs() - start;
        return true;
    }
};

/// Another set, looked at from outside (#716). `end` when done.
pub const Visit = struct {
    gate: c_int = -1,
    alive: c_int = -1,
    /// A handle has the set open. Otherwise none does, and none can until
    /// `end`.
    live: bool = false,

    /// Look at the set of the database at `main`. Busy if its gate stays
    /// taken for `wait_ms`. Creates no file.
    pub fn begin(main: []const u8, wait_ms: u64) Error!Visit {
        var self: Visit = .{};
        errdefer self.end();
        // No set was ever open here without them.
        self.gate = try openThere(main, "gate") orelse return self;
        const deadline = monotonicNs() + wait_ms * std.time.ns_per_ms;
        while (true) {
            if (os.lockFile(self.gate, .exclusive, .no_wait)) |_| break else |err| if (err != error.Busy) return error.Io;
            // Never wait without end: that set's bind may wait for ours.
            if (monotonicNs() >= deadline) return error.Busy;
            os.sleepUs(1000);
        }
        self.alive = try openThere(main, "alive") orelse return self;
        os.lockFile(self.alive, .exclusive, .no_wait) catch |err| {
            if (err != error.Busy) return error.Io;
            self.live = true;
        };
        return self;
    }

    fn openThere(main: []const u8, suffix: []const u8) Error!?c_int {
        var buf: [1100]u8 = undefined;
        const path = bufPrintZ(&buf, "{s}-cwal-{s}", .{ main, suffix }) catch return error.Io;
        return os.open(path, .{ .access = .read_write }) catch |err| if (err == error.NotFound) null else error.Io;
    }

    pub fn end(self: Visit) void {
        if (self.alive >= 0) os.close(self.alive);
        if (self.gate >= 0) os.close(self.gate);
    }
};

/// Whether the WAL in use beside the database at `path` holds a frame.
pub fn hasFrames(path: []const u8) Error!bool {
    const state = try protect.inspect(path);
    return @max(state.wal_size orelse 0, state.hidden_size orelse 0) > wal_header_size;
}

/// Whether a set ever claimed the store at `path`: a claim creates its
/// owner file, which stays.
pub fn wasClaimed(path: []const u8) bool {
    var buf: [1100]u8 = undefined;
    const own = bufPrintZ(&buf, "{s}-cwal-own", .{path}) catch return false;
    return os.exists(own);
}

/// A connection to a database that no handle has open, which sees its WAL
/// and changes no file (`ownMember`). Busy if another connection has it open.
pub fn readAlone(path: [:0]const u8) Error!*c.sqlite3 {
    return try ownMember(path, 0) orelse error.Io;
}

/// Reinitialise a member's -shm in place, as SQLite's first user does
/// (unixLockSharedMemory): take the dead-man-switch byte exclusively and
/// truncate the file to 3 bytes, so the next connection to map it rebuilds
/// the wal-index from the WAL. Called while `ownMember` holds the member, so
/// no connection of this SQLite library has it mapped and this process
/// holds no lock on it that closing `fd` would drop. Never unlinks: a
/// connection that opened the old file would keep its own wal-index and
/// lock bytes on it. Busy when another process still holds the byte (its
/// database lock was lost, for example by a close of another descriptor).
fn resetShm(path: [:0]const u8) Error!void {
    var buf: [1100]u8 = undefined;
    const shm = bufPrintZ(&buf, "{s}-shm", .{path}) catch return error.Io;
    if (fault.mutated("shm-unlink")) {
        fault.event("recover-reset-shm");
        os.unlink(shm) catch {};
        return;
    }
    const fd = os.open(shm, .{ .access = .read_write, .no_follow = true }) catch |err| return if (err == error.NotFound) {} else error.Io;
    defer os.close(fd);
    if (!fault.mutated("no-shm-dms-check") and !os.tryProcessLock(fd, shm_dms)) return error.Busy;
    fault.event("recover-reset-shm");
    os.truncate(fd, 3) catch return error.Io;
}

/// Whether database page `page` in the file at `path` equals the WAL frame
/// at `frame` (a page image the last commit wrote): a checkpoint copied that
/// commit's version of the page. Independent of the wal-index, so it holds
/// when a later connection rebuilt the -shm and lost nBackfill. With `db`
/// (`databaseFile`) it reads through that file: closing another descriptor
/// of the database would drop its handle's POSIX locks.
fn pageCheckpointed(db: ?*c.sqlite3_file, path: [:0]const u8, wal_fd: c_int, page: u32, frame: i64) Error!bool {
    var header: [wal_header_size]u8 = undefined;
    if (os.pread(wal_fd, &header, header.len, 0) != header.len) return error.Io;
    const page_size: usize = std.mem.readInt(u32, header[8..12], .big);
    const buf = std.heap.c_allocator.alloc(u8, 2 * page_size) catch return error.Io;
    defer std.heap.c_allocator.free(buf);
    if (os.pread(wal_fd, buf.ptr, page_size, frame + wal_frame_header_size) != page_size) return error.Io;
    const at: i64 = @as(i64, page - 1) * @as(i64, @intCast(page_size));
    if (!try readDatabase(db, path, buf[page_size..], at)) return false;
    return std.mem.eql(u8, buf[0..page_size], buf[page_size..]);
}

/// The open file of `handle`'s database `schema`; null without a handle.
fn databaseFile(handle: ?*c.sqlite3, schema: [*:0]const u8) Error!?*c.sqlite3_file {
    var file: ?*c.sqlite3_file = null;
    if (c.sqlite3_file_control(handle orelse return null, schema, c.SQLITE_FCNTL_FILE_POINTER, @ptrCast(&file)) != c.SQLITE_OK or file == null) return error.Io;
    return file;
}

/// Read `buf.len` bytes of the database file at `at`; false if the file
/// ends before. A read that fails is an error, not a difference: the caller
/// has not seen whether the page was copied (#416). With `db` it reads
/// through that file, as `pageCheckpointed` explains; without, through
/// `protect.readDatabaseFile`, whose close drops no lock either (#528).
fn readDatabase(db: ?*c.sqlite3_file, path: [:0]const u8, buf: []u8, at: i64) Error!bool {
    if (fault.shouldFail("compare-read")) return if (fault.mutated("read-error-differs")) false else error.Io;
    if (db) |file| return switch (file.pMethods.*.xRead.?(file, buf.ptr, @intCast(buf.len), at)) {
        c.SQLITE_OK => true,
        c.SQLITE_IOERR_SHORT_READ => false,
        else => error.Io,
    };
    return switch (try protect.readDatabaseFile(path, buf, at)) {
        .missing => error.Io,
        .short => false,
        .full => true,
    };
}

/// The smallest part of a page write that a killed process leaves: the
/// kernel writes a page of its cache at a time, from the start.
const written_unit = 4096;

/// Whether a checkpointer copied a page of the torn commit (WAL frames
/// `start`..`end`) whose previous version exists nowhere else: no frame
/// before `start` holds that page, so the database file held the only
/// copy. Recovery cannot roll such a page back. A copied page that does
/// have an earlier frame is harmless: after truncation that frame is the
/// newest copy in the WAL, readers use it, and the next checkpoint (with
/// nBackfill reset by the rebuilt -shm) writes it over the file.
///
/// This catches a checkpointer that died after a partial copy, before the
/// marker page (`pageCheckpointed`) and before advancing nBackfill
/// (`backfilledPast`). Pages past the kept database size are ignored:
/// nothing committed refers to them.
///
/// SQLite also writes pages whose content did not change, and such a torn
/// page compares equal without any checkpoint (#327). A match counts only
/// if a checkpoint could have reached it: SQLite's checkpoint copies the
/// newest frame of each page in ascending page order, and one that copied a
/// frame of the torn commit, the last commit in the WAL, ran to the end of
/// the WAL. So if a lower page's database copy differs from its newest
/// frame, no checkpoint got as far as the matching page, and the match is
/// an unchanged rewrite. This relies on the copies reaching the file in
/// order, which holds when the checkpointer dies but not across a power
/// loss before its sync; an outside checkpoint cut short by power loss can
/// go undetected. With no lower page to compare, a match still counts.
///
/// `partial`: a checkpoint may have died within a page. Of a page larger
/// than the kernel's it can leave the first part alone, which is neither
/// version, so the first `written_unit` bytes decide (#416). A commit that
/// changed only the rest of the page then counts as copied too, so the
/// caller passes false if it knows that no checkpoint started.
/// Runs only when recovery repairs a torn set, and before a torn commit's
/// `nBackfillAttempted` is lowered (`lowerAttempted`).
fn tornPageCheckpointed(db: ?*c.sqlite3_file, path: [:0]const u8, wal_fd: c_int, start: i64, end: i64, partial: bool) Error!bool {
    const allocator = std.heap.c_allocator;
    var header: [wal_header_size]u8 = undefined;
    if (os.pread(wal_fd, &header, header.len, 0) != header.len) return error.Io;
    const page_size: usize = std.mem.readInt(u32, header[8..12], .big);
    const compared = if (partial and !fault.mutated("whole-page-only")) @min(page_size, written_unit) else page_size;
    const frame_size: i64 = wal_frame_header_size + @as(i64, @intCast(page_size));
    // Pages with an earlier copy in the WAL, and the database size after
    // the last kept commit.
    var earlier: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer earlier.deinit(allocator);
    var kept_pages: u32 = 0;
    var fh: [wal_frame_header_size]u8 = undefined;
    var offset: i64 = wal_header_size;
    while (offset < start) : (offset += frame_size) {
        if (os.pread(wal_fd, &fh, fh.len, offset) != fh.len) return error.Io;
        earlier.put(allocator, std.mem.readInt(u32, fh[0..4], .big), {}) catch return error.Io;
        const commit_pages = std.mem.readInt(u32, fh[4..8], .big);
        if (commit_pages != 0) kept_pages = commit_pages;
    }
    // The torn commit's newest frame per page without an earlier copy, and
    // the database size after the torn commit.
    var torn: std.AutoHashMapUnmanaged(u32, i64) = .empty;
    defer torn.deinit(allocator);
    var torn_pages: u32 = 0;
    offset = start;
    while (offset < end) : (offset += frame_size) {
        if (os.pread(wal_fd, &fh, fh.len, offset) != fh.len) return error.Io;
        const page = std.mem.readInt(u32, fh[0..4], .big);
        if (!earlier.contains(page)) torn.put(allocator, page, offset) catch return error.Io;
        const commit_pages = std.mem.readInt(u32, fh[4..8], .big);
        if (commit_pages != 0) torn_pages = commit_pages;
    }
    if (torn.count() == 0) return false;
    // With no kept commit in the WAL, the database file's header holds the
    // kept size, unless page 1 itself was copied, which the loop below
    // catches. 0 when unknown: no page is skipped.
    if (kept_pages == 0) {
        var db_header: [100]u8 = undefined;
        if (try readDatabase(db, path, &db_header, 0)) kept_pages = std.mem.readInt(u32, db_header[28..32], .big);
    }
    const buf = allocator.alloc(u8, 2 * page_size) catch return error.Io;
    defer allocator.free(buf);
    // The lowest matching page: a checkpoint that reached any match reached
    // this one.
    var lowest: ?u32 = null;
    var it = torn.iterator();
    while (it.next()) |entry| {
        const page = entry.key_ptr.*;
        if (kept_pages != 0 and page > kept_pages) continue;
        if (lowest != null and page > lowest.?) continue;
        if (os.pread(wal_fd, buf.ptr, page_size, entry.value_ptr.* + wal_frame_header_size) != page_size) return error.Io;
        const at: i64 = @as(i64, page - 1) * @as(i64, @intCast(page_size));
        if (try readDatabase(db, path, buf[page_size..], at) and std.mem.eql(u8, buf[0..compared], buf[page_size..][0..compared])) lowest = page;
    }
    const match = lowest orelse return false;
    return !try lowerPageUncopied(db, path, wal_fd, end, match, torn_pages, buf);
}

/// Whether the database `file` ends before a page of the last commit before
/// WAL offset `start` that no frame there holds: SQLite's checkpoint cuts
/// the file to the size of the commit it copied before it records that it
/// finished, so one that died in between lost the page. Otherwise a page is
/// in the file or in the WAL.
fn keptPagesCut(file: *c.sqlite3_file, wal_fd: c_int, start: i64) Error!bool {
    const allocator = std.heap.c_allocator;
    var header: [wal_header_size]u8 = undefined;
    if (os.pread(wal_fd, &header, header.len, 0) != header.len) return error.Io;
    const page_size: i64 = std.mem.readInt(u32, header[8..12], .big);
    var bytes: c.sqlite3_int64 = 0;
    if (file.pMethods.*.xFileSize.?(file, &bytes) != c.SQLITE_OK) return error.Io;
    const in_file: u32 = @intCast(@divTrunc(bytes, page_size));
    var past: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer past.deinit(allocator);
    var kept: u32 = 0;
    var fh: [wal_frame_header_size]u8 = undefined;
    var offset: i64 = wal_header_size;
    while (offset < start) : (offset += wal_frame_header_size + page_size) {
        if (os.pread(wal_fd, &fh, fh.len, offset) != fh.len) return error.Io;
        const page = std.mem.readInt(u32, fh[0..4], .big);
        if (page > in_file) past.put(allocator, page, {}) catch return error.Io;
        const commit_pages = std.mem.readInt(u32, fh[4..8], .big);
        if (commit_pages != 0) kept = commit_pages;
    }
    // No commit there: the size is in the file's header, as it was before
    // the torn commit unless page 1 was copied (`tornPageCheckpointed`).
    if (kept == 0) {
        var count: [4]u8 = undefined;
        if (file.pMethods.*.xRead.?(file, &count, count.len, 28) != c.SQLITE_OK) return error.Io;
        kept = std.mem.readInt(u32, &count, .big);
    }
    // SQLite never writes the page that holds its lock bytes.
    const lock_bytes: u32 = @intCast(@divTrunc(0x40000000, page_size) + 1);
    var page = in_file + 1;
    while (page <= kept) : (page += 1) if (page != lock_bytes and !past.contains(page)) return true;
    return false;
}

/// Whether a page below `below` (and within `size`, the database size a
/// checkpoint to `end` copies up to) has a database copy that differs from
/// its newest WAL frame before `end`: a checkpoint to `end` would have
/// written that frame, so none got past it. `buf` holds two pages.
fn lowerPageUncopied(db: ?*c.sqlite3_file, path: [:0]const u8, wal_fd: c_int, end: i64, below: u32, size: u32, buf: []u8) Error!bool {
    const allocator = std.heap.c_allocator;
    const page_size = buf.len / 2;
    const frame_size: i64 = wal_frame_header_size + @as(i64, @intCast(page_size));
    var newest: std.AutoHashMapUnmanaged(u32, i64) = .empty;
    defer newest.deinit(allocator);
    var fh: [wal_frame_header_size]u8 = undefined;
    var offset: i64 = wal_header_size;
    while (offset < end) : (offset += frame_size) {
        if (os.pread(wal_fd, &fh, fh.len, offset) != fh.len) return error.Io;
        const page = std.mem.readInt(u32, fh[0..4], .big);
        if (page < below and (size == 0 or page <= size)) newest.put(allocator, page, offset) catch return error.Io;
    }
    var it = newest.iterator();
    while (it.next()) |entry| {
        if (os.pread(wal_fd, buf.ptr, page_size, entry.value_ptr.* + wal_frame_header_size) != page_size) return error.Io;
        const at: i64 = @as(i64, entry.key_ptr.* - 1) * @as(i64, @intCast(page_size));
        if (!try readDatabase(db, path, buf[page_size..], at) or !std.mem.eql(u8, buf[0..page_size], buf[page_size..])) return true;
    }
    return false;
}

/// Whether the statement that `db` just failed to prepare failed because its
/// table does not exist or the file is no database. Any other failure, a read
/// error or low memory, says nothing about what the file holds (#900).
pub fn lacksTable(db: ?*c.sqlite3) bool {
    return switch (c.sqlite3_errcode(db) & 0xff) {
        c.SQLITE_ERROR => std.mem.startsWith(u8, std.mem.span(c.sqlite3_errmsg(db)), "no such table"),
        c.SQLITE_NOTADB => true,
        else => false,
    };
}

/// A member's marker, for a file that may be another program's: one that is no
/// database has none.
pub fn markerOf(db: ?*c.sqlite3) Error!Marker {
    return markerIn(db, true);
}

/// The marker of a member that recovery compares: `owner` holds it, or its file
/// is opened to read it. A member that is no database is damaged. Taken for one
/// that lacks the commit, it would cost the other files that commit (#915).
fn recoveredMarker(owner: ?*c.sqlite3, path: [:0]const u8, wait_ms: c_int) Error!Marker {
    return if (owner) |db| markerIn(db, false) else readMarker(path, wait_ms);
}

fn markerIn(db: ?*c.sqlite3, any_file: bool) Error!Marker {
    var stmt: ?*c.sqlite3_stmt = null;
    if (zova_prepare(db, "select txn, mask, (select rootpage from sqlite_schema where name = '" ++ marker_table ++ "') from " ++ marker_table ++ " where k = 0", -1, 0, &stmt, null) != c.SQLITE_OK) {
        // No table yet: no cross-file commit has happened. A marker that
        // could not be read is not that: recovery would take the member for
        // one that lacks the commit, and drop the commit everywhere (#900).
        const damaged = !any_file and c.sqlite3_errcode(db) & 0xff == c.SQLITE_NOTADB and !fault.mutated("not-a-database-no-marker");
        return if (!damaged and lacksTable(db) or fault.mutated("unread-marker-none")) .{} else markerUnread(db);
    }
    defer _ = c.sqlite3_finalize(stmt);
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => .{ .txn = @intCast(c.sqlite3_column_int64(stmt, 0)), .mask = @intCast(c.sqlite3_column_int64(stmt, 1)), .root = @intCast(c.sqlite3_column_int64(stmt, 2)) },
        c.SQLITE_DONE => .{},
        else => markerUnread(db),
    };
}

fn markerUnread(db: ?*c.sqlite3) Error {
    return if (c.sqlite3_errcode(db) & 0xff == c.SQLITE_BUSY) error.Busy else error.Sqlite;
}

// ---------------------------------------------------------------------------
// Shared page and lock file (notes/cwal-multiwriter-engine.md)
// ---------------------------------------------------------------------------

/// Writable handles one set admits at once: one writer slot each.
pub const max_writers = 64;

/// `-cwal-lock` bytes, OFD locks (`ofd`): the page lock, the members'
/// reservations `R[s]`, the writer slots, and per member the places of those
/// who wait for its reservation (`Queue`).
const lock_page: i64 = 0;
const lock_r0: i64 = 1;
const lock_slot0: i64 = 64;
const lock_queue0: i64 = 256;

/// The wait of a handle that holds no reservation that the wait could block,
/// or takes them in slot order, for R[m] (#952).
///
/// Each member has a row of places, lock bytes of `-cwal-lock`. Who has waited
/// `after_ns` takes the place behind all others and moves forward one place
/// at a time, never letting go of one before it holds the next: nobody passes
/// another. Only the first place asks for R[m], and who comes later asks only
/// while no place is taken. Shorter waits have no order: a turn costs a pause
/// between two commits, which matters where commits take microseconds.
///
/// It adds no deadlock: everyone in the row waits for the holder of R[m] and
/// for nobody else, and a handle has one place at most. The system frees the
/// place of a process that dies. That of a stopped one stays taken. So who sees
/// R[m] free `stuck_looks` times, `look_ns` apart, and has not moved leaves the
/// row and ignores it for `ignore_ns`. One look is not enough: a checkpoint,
/// which does not queue, can be quicker than the first place. Nor need R[m]
/// stay free between them: those who ignore the row may keep it busy.
pub const Queue = struct {
    pub const places = max_writers;
    const after_ns = 5 * std.time.ns_per_ms;
    const look_ns = 20 * std.time.ns_per_ms;
    const stuck_looks = 5;
    const ignore_ns = 5 * std.time.ns_per_s;
    /// Where commits take microseconds, a look at the row before each would
    /// cost a part of them.
    const empty_ns = 200 * std.time.ns_per_us;

    m: u8 = 0,
    /// When the wait began; 0 for none.
    since: u64 = 0,
    place: ?u8 = null,
    /// When it took this place.
    moved: u64 = 0,
    /// How often it saw R[m] free from this place, and when last.
    looks: u8 = 0,
    free: u64 = 0,
    /// R[m] came during a busy handler's sleep: the statement's next try
    /// finds it held.
    granted: bool = false,
    /// The handle's last optimistic transaction waited and has not committed.
    /// Most likely those who wrote meanwhile gave it `Conflict`. Its next run
    /// waits beside the row (`beside`), not behind the others: it would be too
    /// old again each time.
    again: bool = false,
    beside: bool = false,
    /// How long the busy handler has slept for this statement.
    slept_us: u64 = 0,
    /// Per member, until when the row is ignored.
    ignored: [max_members]u64 = @splat(0),
    /// The members whose rows were empty at `empty_at`.
    empty: u32 = 0,
    empty_at: u64 = 0,

    pub fn byte(m: usize, place: usize) i64 {
        return lock_queue0 + @as(i64, @intCast(m * places + place));
    }

    /// The sleep before the next look, in us: short against the wait so far.
    /// Only the first two places need to be quick.
    fn pause(q: *const Queue, now: u64) u64 {
        const from = if (q.place != null) q.moved else q.since;
        const least: u64 = if ((q.place orelse 0) > 1) 500 else 50;
        return std.math.clamp((now - from) / 16 / std.time.ns_per_us, least, 1000);
    }
};

/// The handle whose write a busy reservation has just refused, for the sleep
/// of SQLite's busy handler (`vfsSleep`). Never kept past the statement.
threadlocal var queue_waiter: ?*Conn = null;

/// `S[s]` bytes, one for each member: held, exclusive, by the handle that syncs
/// the member's WAL for commits that share the sync (#953). They follow the
/// bytes that the queue for the reservations takes (#952).
const lock_s0: i64 = 2304;

/// A commit in flight, owned by writer slot `w` (`Data.commit[w]`), or a
/// fenced one (`Data.fenced`): its write members, its read intent (the
/// read-only members whose `R` its owner holds until its windows close),
/// and its marker number (0 for a single-member commit). Present from the
/// commit hook until the windows close; the owner holds `R` on every member
/// meanwhile, so an acquirer of `R` that finds an entry knows the owner
/// died or failed. Except for an entry with `appended_flag`: its commit is in
/// the WAL and in the wal-index, its owner has given `R` back, and it ends when
/// a sync covers frame `num` ("Shared syncs").
pub const Entry = extern struct {
    active: u32 = 0,
    wmask: u32 = 0,
    rmask: u32 = 0,
    /// The commit's membership change (`MemberOp.encode`, #295), applied by
    /// the page update that closes its windows when the commit is kept, and
    /// the marks `prep_flag`, `schema_flag` and `partial_flag`.
    op: u32 = 0,
    tid: u64 = 0,
    num: u64 = 0,

    /// An appended commit (`appended_flag`) published the wal-index header
    /// `h`. What changes from one commit to the next is kept here, in the
    /// fields it does not need: it reads no other member and has no number.
    fn append(e: *Entry, h: *const [48]u8) void {
        e.op |= appended_flag;
        e.rmask = std.mem.readInt(u32, h[8..12], native_endian);
        e.num = @as(u64, hdrPages(h)) << 32 | hdrMx(h);
        e.tid = @bitCast(h[24..32].*);
    }

    fn mx(e: *const Entry) u32 {
        return @truncate(e.num);
    }

    /// The header that `append` was given, whose other fields are as in `base`.
    fn header(e: *const Entry, base: *const [48]u8) [48]u8 {
        var h = base.*;
        std.mem.writeInt(u32, h[8..12], e.rmask, native_endian);
        std.mem.writeInt(u32, h[16..20], e.mx(), native_endian);
        std.mem.writeInt(u32, h[20..24], @intCast(e.num >> 32), native_endian);
        h[24..32].* = @bitCast(e.tid);
        hdrSeal(&h);
        return h;
    }
};

/// A membership change a commit carries in its page entry (#295,
/// notes/cwal-live-membership.md section 4.1). When the commit is kept, the
/// page update that closes its windows (the owner's `closeWindows`, a death
/// check finishing it, or fence recovery completing it) applies it:
/// `activate` (a bind's store, already in `present` since the bind grew the
/// set) bumps `generation`; `remove` takes the slot out of `present` and
/// bumps `generation`. A dropped commit applies nothing.
pub const MemberOp = enum(u8) {
    none = 0,
    activate = 1,
    remove = 2,

    /// `kind << 8 | slot`; 0 for none.
    pub fn encode(kind: MemberOp, slot: usize) u32 {
        if (kind == .none) return 0;
        return @as(u32, @backingInt(kind)) << 8 | @as(u32, @intCast(slot));
    }

    fn kindOf(op: u32) MemberOp {
        return std.enums.fromInt(MemberOp, @as(u8, @truncate(op >> 8))) orelse .none;
    }

    fn slotOf(op: u32) usize {
        return op & 0xff;
    }
};

/// One copy of the page's double-buffered state.
pub const Data = extern struct {
    /// Slots with an open publication window (saved header in `hdr`).
    win: u32,
    /// Slots in a fenced commit's footprint: no writer, reservation or
    /// checkpoint until fence recovery.
    fence: u32,
    /// Per slot, bumped when a commit on it ends (its window closes). A
    /// one-member set's commit (`soloCommit`) bumps none.
    ver: [max_members]u64,
    /// Per slot, the wal-index header saved when its window opened. It stays
    /// after the window closes, which `hadWal` uses.
    hdr: [max_members][48]u8,
    /// Per writer slot, its commit in flight.
    commit: [max_writers]Entry,
    /// Fenced commits, each at its lowest write slot. Fenced footprints are
    /// disjoint: a fenced slot admits no reservation.
    fenced: [max_members]Entry,
    /// Every prepared hold's members (state 2), for the lock-free check in
    /// `deathCheckNeeded` (#401).
    hold_mask: u32,
    /// Raised by the page update that keeps a commit marked `schema_flag`
    /// (#546).
    schema_gen: u32,
    /// Prepared transactions' holds (#401). A held member admits no R EX
    /// but its resolver's (`heldByPrepare`).
    holds: [max_holds]Hold,

    /// The wal-index header of member m's newest commit: of those that wait
    /// for a shared sync (#953) if there is one, else the saved one.
    fn head(d: *const Data, m: usize) [48]u8 {
        var out = d.hdr[m];
        for (&d.commit) |*e| {
            if (isAppended(e, slotBit(m)) and e.mx() > hdrMx(&out)) out = e.header(&d.hdr[m]);
        }
        return out;
    }
};

/// A prepared transaction's hold (#401). `state` 1: reserved by a prepare
/// whose sidecar may not be durable yet; 2: prepared (sidecar durable).
/// The sidecar is named by `xid` (`sidecarPath`), never by the index.
pub const Hold = extern struct {
    state: u32 = 0,
    wmask: u32 = 0,
    rmask: u32 = 0,
    pad: u32 = 0,
    /// The prepare's marker number: the images carry markers with it, and
    /// resolution commits them under it.
    num: u64 = 0,
    xid: Xid = @splat(0),
};
pub const max_holds = 8;
/// A prepared transaction's id: 128 bits, chosen by the coordinator,
/// never reused (not even after `forgetOutcome`). All zeros is no id.
pub const Xid = [16]u8;
/// `Entry.op` bit of a prepare's commit entry (#401). A dead or failed
/// prepare is always rolled back, never finished.
const prep_flag: u32 = 1 << 31;
/// `Entry.op` bit of a commit that changes a member's schema (#546). SQLite
/// answers some questions from the schemas alone, and then nothing shows
/// which member was asked. So a transaction that commits without counting
/// every member (`partial_flag`) counts every schema: `Data.schema_gen` must
/// be as it was when it began, and its commit never overlaps one marked here.
const schema_flag: u32 = 1 << 30;
const partial_flag: u32 = 1 << 29;
/// `Entry.op` bits of a commit on one member that shares its sync (#953):
/// - `shared_flag`: its owner does not sync the WAL itself. A death check that
///   finds it published makes it an appended one.
/// - `appended_flag`: published in the wal-index without a sync, `R` given back.
/// - `failed_flag`: the sync failed. On a commit's own entry it is the message
///   to its owner, who clears it, and the entry then names no member; on a
///   fenced commit it says that commits of several handles were undone.
/// - `syncing_flag`: a sync that should cover it has begun. If it is still
///   there when nobody holds `S`, that handle died, and nobody knows how its
///   sync ended: the frames are written again before the next one.
/// - `rewrite_flag`: that has happened while the commit was there, so its frames
///   are written again before every sync that covers it.
/// The six bits from `leader_shift` on name the writer slot that set
/// `syncing_flag`.
const shared_flag: u32 = 1 << 16;
const appended_flag: u32 = 1 << 17;
const failed_flag: u32 = 1 << 18;
const syncing_flag: u32 = 1 << 19;
const leader_shift = 20;
const leader_bits: u32 = (max_writers - 1) << leader_shift;
const rewrite_flag: u32 = 1 << 26;
/// How long `SnapPage.schema_wait` lasts. A waiter renews it; that of one
/// that died runs out.
const schema_wait_ns: u64 = 100 * std.time.ns_per_ms;
/// How long the next schema change leaves transactions alone after one that
/// refused some of them (`SnapPage.schema_rest`).
const schema_rest_ns: u64 = 50 * std.time.ns_per_ms;

/// Page shared by every handle of a set (`main.db-cwal-snap`). Updated only
/// under the page lock: `seq` turns odd, the next version is written into
/// the other `data` copy, `cur` flips, `seq` turns even. A holder that dies
/// mid-update leaves `seq` odd and `cur` naming the old, complete copy; the
/// next holder only makes `seq` even again.
pub const SnapPage = extern struct {
    seq: u64,
    cur: u64,
    /// Commit-marker numbers, taken with a fetch-add.
    ctr: u64,
    /// Checkpoint counter: low 32 bits, checkpointers holding (or taking)
    /// the exclusive checkpoint lock on any member; high 32 bits, how many
    /// have started. See `Conn.ckptLockShared`.
    ckpt: u64,
    /// Membership changes so far (#295). An opener that finds no other
    /// handle starts it at 0.
    generation: u64,
    /// Membership (cwal-2): the set's slot mask, bit `s` for slot `s`.
    present: u32,
    /// Page layout version, `snap_layout`. An opener that is not alone and
    /// finds another value refuses the set: another process runs a build
    /// with an incompatible page.
    layout: u32,
    /// `closed_cleanly` when the last handle closed (`close`, with no window
    /// open and no member fenced) rather than died; the next opener that is
    /// alone clears it before it shares `-alive`. See `recover`. `stamps_live`
    /// from then on: `live` counts. 0 if neither holds.
    clean: u32,
    /// Members of `present` a bind added that its activation has not
    /// committed yet (#295 section 4.1): attached by every handle, routed
    /// by none. Changes with `generation`.
    pending: u32,
    /// `stampsSum` of `stamps` when they show what a store's file must be
    /// (#631), 0 otherwise; written before `clean`, in the same disk sector.
    /// After a power loss the OS page of the stamps can be older than this
    /// one, and an older build leaves the sum as it finds it: then the sums
    /// differ, and the stamps only save reading the markers.
    stamps_sum: u64,
    data: [2]Data,
    /// Per slot, its member file as the last handle left it, written before
    /// `clean` is set. A write outside the protocol changes it. See `recover`.
    stamps: [max_members]FileStamp,
    /// Replication (#358): volatile state shared by a replicated set's
    /// handles, zero on any other set. The durable state is the replication
    /// state file (`repl_state.zig`).
    repl: ReplShared,
    /// Per slot, its member file while the set is open (#631).
    live: [max_members]LiveStamp,
    /// Until when (`monotonicNs`) transactions that would commit without
    /// counting every member fail instead, so that a schema change that waits
    /// for such commits gets its turn (#546, `awaitPartials`); 0 for none.
    schema_wait: u64,
    /// The other way round: until when a schema change waits before it
    /// commits, so that such transactions get theirs (`restForOthers`).
    schema_rest: u64,
    /// Set by a transaction that a schema change made fail; the end of the
    /// next one clears it and starts such a rest.
    schema_refused: u32,
    _: u32,
    /// Per slot, since when (`monotonicNs`) a handle syncs it for the commits
    /// that share the sync (#953), or 0.
    sync_since: [max_members]u64,
    /// Per slot, how many shared syncs failed. Changes with `data`, but for a
    /// handle that dies inside that update.
    sync_fails: [max_members]u64,
};

const closed_cleanly: u32 = 1;
const stamps_live: u32 = 2;

/// The shared page's replication fields (layout 7): `repl_source.Shared`.
const ReplShared = repl_source.Shared;
const snap_page_size = 16384;
/// `SnapPage.layout` of a multi-writer set. 5: `Entry.op` (#295). 6: the
/// set's handles no longer take SQLite's WAL write lock, only pin it
/// (`pinWriteLock`); a build that still takes it would wait on every pin.
/// 7: `repl` (#358), so that a build without replication never shares a
/// replicated set's page. 8: `Data.holds` (#401). 9: the cut announcement
/// and owed tokens in `repl` (#411). 10: export pins in `repl` (#414).
/// 11: `live` (#631); the rest is as in 10. 12: `Data.schema_gen` and the
/// marks that go with it (#546); a build without them would change a schema
/// unseen; and `schema_wait` to `schema_refused`. The stamps are as in 11.
/// 13: commits that share a sync (`appended_flag`, #953), which a build without
/// them would take for dead ones. The stamps are as in 11.
pub const snap_layout: u32 = 13;

/// Whether `SnapPage.live` of a page of this layout counts.
fn hasLive(layout: u32) bool {
    return layout == snap_layout or layout == 12 or (layout == 11 and !fault.mutated("layout-11-unknown"));
}

/// What a page that no process has open says about how its last one ended.
const Ended = enum {
    /// Nothing: a death, a power loss, or a build with another layout.
    unknown,
    /// By a clean close: `stamps` counts, and so does `ctr`.
    closed,
    /// By a death: `live` counts.
    died,

    fn of(page: *const SnapPage) Ended {
        const clean = @atomicLoad(u32, &page.clean, .seq_cst);
        return switch (@atomicLoad(u32, &page.layout, .seq_cst)) {
            10 => if (clean == closed_cleanly) .closed else .unknown,
            else => |layout| if (!hasLive(layout)) .unknown else if (clean == closed_cleanly) .closed else if (clean == stamps_live) .died else .unknown,
        };
    }
};

comptime {
    std.debug.assert(@sizeOf(Entry) == 32);
    std.debug.assert(@offsetOf(SnapPage, "seq") == 0);
    std.debug.assert(@offsetOf(SnapPage, "cur") == 8);
    std.debug.assert(@offsetOf(SnapPage, "ctr") == 16);
    std.debug.assert(@offsetOf(SnapPage, "ckpt") == 24);
    std.debug.assert(@offsetOf(SnapPage, "generation") == 32);
    std.debug.assert(@offsetOf(SnapPage, "present") == 40);
    std.debug.assert(@offsetOf(SnapPage, "layout") == 44);
    std.debug.assert(@offsetOf(SnapPage, "clean") == 48);
    std.debug.assert(@offsetOf(SnapPage, "stamps_sum") == 56);
    std.debug.assert(@offsetOf(SnapPage, "data") == 64);
    std.debug.assert(@sizeOf(FileStamp) == 56);
    std.debug.assert(@offsetOf(Data, "ver") == 8);
    std.debug.assert(@offsetOf(Data, "hdr") == 256);
    std.debug.assert(@offsetOf(Data, "commit") == 1744);
    std.debug.assert(@offsetOf(Data, "fenced") == 3792);
    std.debug.assert(@sizeOf(Hold) == 40);
    std.debug.assert(@offsetOf(Data, "holds") == 4792);
    std.debug.assert(@offsetOf(SnapPage, "stamps") == 10288);
    std.debug.assert(@offsetOf(SnapPage, "repl") == 12024);
    std.debug.assert(@sizeOf(ReplShared) == 656);
    std.debug.assert(@offsetOf(SnapPage, "live") == 12680 and @sizeOf(LiveStamp) == 32);
    std.debug.assert(@offsetOf(SnapPage, "repl") + @offsetOf(ReplShared, "standby_applied_k") == 12304);
    std.debug.assert(@offsetOf(SnapPage, "schema_wait") == 13672);
    std.debug.assert(@offsetOf(SnapPage, "sync_since") == 13696);
    std.debug.assert(@sizeOf(SnapPage) <= snap_page_size);
}
const ckpt_started: u64 = 1 << 32;

/// Whether `e` is a commit on the member with bit `b` that waits for a shared
/// sync (#953).
fn isAppended(e: *const volatile Entry, b: u32) bool {
    return e.active != 0 and e.wmask & b != 0 and e.op & appended_flag != 0;
}

fn hdrMx(h: *const [48]u8) u32 {
    return std.mem.readInt(u32, h[16..20], native_endian);
}

fn hdrSaltsEqual(a: *const [48]u8, b: *const [48]u8) bool {
    return std.mem.eql(u8, a[32..40], b[32..40]);
}

fn hdrPages(h: *const [48]u8) u32 {
    return std.mem.readInt(u32, h[20..24], native_endian);
}

// The wal-index hash tables (SQLite's walHashGet and walFindFrame, 3.55.0):
// 32 KiB regions, each an array of HASHTABLE_NPAGE page numbers and then
// HASHTABLE_NSLOT u16 slots; region 0's array starts after the 136-byte
// header, so it holds HASHTABLE_NPAGE_ONE frames.
const walindex_hdr_size = 136;
const hash_npage = 4096;
const hash_nslot = 2 * hash_npage;
const hash_npage_one = hash_npage - walindex_hdr_size / 4;

/// The newest frame of the WAL generation `f`'s wal-index holds, at or
/// below `mx`, that holds page `pgno`; null if none does. The caller keeps
/// frames up to `mx` from being rewritten (by holding the member's write
/// reservation).
fn walIndexFrame(f: *File, pgno: u32, mx: u32) error{ProtocolViolation}!?u32 {
    if (mx == 0) return null;
    var region: usize = (mx + hash_npage - hash_npage_one - 1) / hash_npage;
    while (true) : (region -= 1) {
        var base: ?*volatile anyopaque = null;
        if (shmMap(f, @intCast(region), shm_region_size, 0, &base) != c.SQLITE_OK or base == null) return error.ProtocolViolation;
        const words: [*]volatile u32 = @ptrCast(@alignCast(base.?));
        const slots: [*]volatile u16 = @ptrCast(@alignCast(words + hash_npage));
        const pgnos = if (region == 0) words + walindex_hdr_size / 4 else words;
        const zero: u32 = if (region == 0) 0 else hash_npage_one + @as(u32, @intCast(region - 1)) * hash_npage;
        var key: usize = (@as(usize, pgno) *% 383) & (hash_nslot - 1);
        var found: ?u32 = null;
        var collide: usize = hash_nslot;
        while (true) {
            const h: u32 = slots[key];
            if (h == 0) break;
            const frame = h + zero;
            if (frame <= mx and pgnos[(h - 1) & (hash_npage - 1)] == pgno) {
                if (found == null or frame > found.?) found = frame;
            }
            if (collide == 0) return error.ProtocolViolation;
            collide -= 1;
            key = (key + 1) & (hash_nslot - 1);
        }
        if (found != null or region == 0) return found;
    }
}

/// Whether a commit has published on a member since its window saved
/// `saved`. A WAL restart (at the commit's first frame) rewrites the live
/// header with mxFrame 0 and new salts before anything is published.
fn publishedSince(live: *const [48]u8, saved: *const [48]u8) bool {
    const mx = hdrMx(live);
    if (mx == 0) return false;
    return !hdrSaltsEqual(live, saved) or mx > hdrMx(saved);
}

/// Whether nBackfillAttempted can be trusted about the frames past `end` of
/// a dead or fenced commit, from the first copy of the wal-index header.
/// A rebuild replaces the header before it sets the value, so one that died
/// in between, over an index made anew, leaves a 0 that says nothing. This
/// can happen while the set is open: a handle that attaches a store late
/// (`attachMember`) maps its wal-index outside the gate.
///
/// SQLite writes the first copy last, and a new index is all zeros. A
/// rebuild's header has change counter 0; each commit raises the counter,
/// and the commit in question is the member's last one. So counter 0 with
/// frames past `end` is a rebuild that nobody has checked yet, whatever the
/// read marks and the value are by now. `vouchRebuilt` records the check.
///
/// A commit after an unfinished rebuild raises the counter over a 0 that
/// nobody wrote. If that commit dies, its own `end` is past every frame the
/// rebuild saw, and a checkpoint that copies a later one sets the value
/// first, so 0 is then right. A counter that wraps to 0 costs a comparison.
/// Writes from outside the protocol on top of the dead commit break this
/// rule; `Conn.foreign` records them when a handle maps the member, and the
/// pin it then holds keeps later ones out.
fn attemptedKnown(first: *const [48]u8, end: u32) bool {
    if (!hdrValid(first, first)) return false;
    return std.mem.readInt(u32, first[8..12], native_endian) != 0 or hdrMx(first) <= end;
}

/// Whether a wal-index header is one SQLite accepts (walIndexTryHdr): both
/// copies equal, initialised, and its checksum valid.
fn hdrValid(a: *const [48]u8, b: *const [48]u8) bool {
    if (!std.mem.eql(u8, a, b) or a[12] != 1) return false;
    var s: [2]u32 = .{ 0, 0 };
    walChecksum(native_endian == .big, a[0..40], &s);
    return s[0] == std.mem.readInt(u32, a[40..44], native_endian) and s[1] == std.mem.readInt(u32, a[44..48], native_endian);
}

/// Recompute a wal-index header's checksum (native byte order, as
/// walIndexWriteHdr does).
fn hdrSeal(h: *[48]u8) void {
    var s: [2]u32 = .{ 0, 0 };
    walChecksum(native_endian == .big, h[0..40], &s);
    std.mem.writeInt(u32, h[40..44], s[0], native_endian);
    std.mem.writeInt(u32, h[44..48], s[1], native_endian);
}

/// A member's wal-index, mapped (region 0).
fn shmOf(f: *File) ?[*]volatile u8 {
    if (f.shm0 == null) {
        var region: ?*volatile anyopaque = null;
        if (shmMap(f, 0, shm_region_size, 0, &region) != c.SQLITE_OK or region == null) return null;
        f.shm0 = @volatileCast(region);
    }
    return @ptrCast(f.shm0.?);
}

/// Read both header copies (copy 0 first: SQLite writes copy 1, then copy
/// 0). Null if the wal-index is not mapped; otherwise whether it is valid.
fn readHeaderCopies(f: *File, out: *[48]u8) ?bool {
    const shm = shmOf(f) orelse return null;
    var second: [48]u8 = undefined;
    for (out, 0..) |*b, i| b.* = shm[i];
    shmBarrier(f);
    for (&second, 0..) |*b, i| b.* = shm[48 + i];
    return hdrValid(out, &second);
}

/// f's member's live WAL, for the source history (#360); null if the
/// wal-index header is not mapped or not valid.
fn liveOf(f: *File) ?repl_source.Live {
    var h: [48]u8 = undefined;
    if (!(readHeaderCopies(f, &h) orelse return null)) return null;
    const psz = std.mem.readInt(u16, h[14..16], native_endian);
    return .{
        .salts = h[32..40].*,
        .mx = hdrMx(&h),
        .page_size = if (psz == 1) 65536 else psz,
    };
}

fn lowestSlot(mask: u32) usize {
    return @ctz(mask);
}

// ---------------------------------------------------------------------------
// Connections
// ---------------------------------------------------------------------------

pub const Mode = enum { plain, cwal };
pub const Role = enum { writer, reader };

/// `Busy`: a reservation was not granted in time, or every writer slot is
/// taken (`WriterBusy`, `max_writers`). `Conflict`: an optimistic
/// transaction's member changed since its cut. `Fenced`: a member belongs
/// to a fenced commit that recovery did not finish. `Retry`: a snapshot
/// could not open at the cut. `Rebuild`: a member's wal-index needs a
/// rebuild outside the transaction (the begin restarts, N3). `Stale`: the
/// set's membership changed since this handle last refreshed it (the begin
/// restarts, #315). `ReplicationBackpressure`: a replicated set's
/// backpressure policy refused a write while the copy lags by its limit
/// (#361).
/// `MemberChanged`: a commit resolution found a member it writes changed
/// since the prepare (its base, #405, or its store identity, #407), or an
/// abort its lowest write member (its store identity).
/// `Untranslated`: a prepare's file records a store as it was before the
/// store's stream in the history began (#936). The caller gives the file the
/// identities of now (cwal_set.zig `translatePrepares`) and tries again.
/// `OpenAgain`: only `Conn.open` returns it. Another handle holds the set
/// alone (`holdAlone`) and may be changing what the caller read before the
/// open, or one did so before this open got the gate (`Options.current`). The
/// caller reads all of it again and opens again.
pub const Error = error{ Sqlite, Broken, WriterBusy, Io, ProtocolViolation, MemberOwned, Busy, Conflict, Fenced, Retry, Rebuild, Stale, ReplicationBackpressure, MemberChanged, Untranslated, OpenAgain };

/// The error of a rename or a delete that failed: `Busy` if another handle
/// refuses it, which only Windows does.
pub fn ioOrBusy(err: os.Error) error{ Io, Busy } {
    return if (err == error.Busy) error.Busy else error.Io;
}

/// Whether the set is still as the caller of `Conn.open` read it before:
/// its members and everything else the open was given (`Options.current`).
pub const Current = struct {
    context: *anyopaque,
    check: *const fn (context: *anyopaque) Answer,
    /// Before recovery drops a commit: whether each store that main will list
    /// then is the bound one. `owners`: recovery's connection to each member,
    /// null for one that this process cannot write. If false, the caller keeps
    /// the error, as for `failed`.
    stores: ?*const fn (context: *anyopaque, conn: *Conn, owners: *const [max_members]?*c.sqlite3) bool = null,

    /// `failed`: the caller could not read the set again, for want of a file
    /// descriptor for example. That says nothing about the set, and the caller
    /// keeps the error, which ends the open.
    pub const Answer = enum { same, changed, failed };
};

/// Why the VFS gate or the commit hook refused SQLite (`Conn.refused`).
/// `footprint`: a WAL lock on a member outside the open transaction's
/// declared footprint (`declare`, #313). `backpressure`: a write on a
/// member whose copy lags by the replication backpressure limit (#361).
/// `held`: a write to a member a prepared transaction holds (#401): `Busy`
/// at once, whatever the busy timeout, with no wait on the hold, even in an
/// optimistic transaction (#403). An optimistic transaction stays open, but
/// retrying the write in it is not a retry strategy: `Busy` while the hold
/// lasts, then `Conflict` once it is resolved; only a new transaction,
/// begun after the resolution, can make the write. A hold whose outcome is
/// already recorded is released instead (`Conn.releaseRefused`, #833).
///
/// `peer_fence`: another handle's fenced commit, on members that this commit
/// does not touch, must be recovered before it (`Conn.awaitPartials`).
///
/// `moved`: another commit ended while a statement waited to write, so it
/// starts again (`restartStatement`).
///
/// `unsynced`: the sync that commits share did not end in time (#953).
pub const Refusal = enum { none, busy, conflict, fenced, protocol, rebuild, footprint, backpressure, held, peer_fence, moved, unbound, unsynced };

/// The kind of the transaction this module runs on a handle.
pub const Txn = enum {
    none,
    /// One cut of every member (`beginRead`). On a writer, its writes are
    /// validated against the cut, as `occ`.
    read,
    /// A declared footprint: reservations taken at begin (`beginDeclared`).
    declared,
    /// Optimistic: a cut at begin, `R[s]` EX at the first write to `s`,
    /// validated against the cut (`beginOcc`).
    occ,
};

pub const Options = struct {
    mode: Mode,
    role: Role,
    synchronous: [:0]const u8 = "FULL",
    cache_pages: i32 = 0,
    /// SQLite's busy timeout, and how long a reservation, a read retry or
    /// fence recovery waits.
    busy_timeout_ms: c_int = 10_000,
    /// What is left of the caller's patience, while the open runs. Null: the
    /// open has its own.
    patience: ?*Patience = null,
    /// Schema name of each member, `paths.len` of them, the first `main`.
    /// The handle copies them. Default: `m<slot>` (`main` for slot 0).
    schemas: ?[]const [:0]const u8 = null,
    /// Persistent slot of each member, `paths.len` of them, the first 0,
    /// all distinct and below `max_members`. Slots index the marker masks,
    /// the shared page's per-slot state, the reservations, the `cwm=` URIs
    /// and every per-member array. Default: 0, 1, 2, ... in `paths` order.
    slots: ?[]const u8 = null,
    /// Refuse a set whose members do not all have a marker table already
    /// (`ProtocolViolation`) instead of creating them: a Zova set creates
    /// them when it enables the protocol.
    require_markers: bool = false,
    /// A managed set's store ids (#407): the 32-byte id of the store at
    /// slot `s` (never main), read inside the caller's open transaction.
    /// False when it is missing or unreadable: a prepare writing that slot
    /// is refused, and a resolution's check fails. Null: every store
    /// identity is the zero sentinel (`storeIdentity`).
    store_id: ?StoreIdFn = null,
    /// Checkpoint a member once its WAL holds this many frames; 0 never
    /// does. In CWAL mode a writer runs it before a write transaction
    /// (`autoCheckpoint`), and the count is for pages of up to 4 KiB: of
    /// larger ones so many fewer that the WAL has the same size. In plain
    /// mode it is SQLite's own autocheckpoint.
    autocheckpoint: u32 = 0,
    /// Lists the set's members as main's SQL sees them, for
    /// `refreshMembers` (#295). Null: a refresh only adopts the page's
    /// membership generation.
    resolver: ?Resolver = null,
    /// Slots of a bind's candidate (`pending`) at open: an opener that is
    /// alone puts them on the page as pending (#295 section 4.8).
    pending: u32 = 0,
    /// A replication standby's applier (#363, design 4.2): its commits
    /// write no markers, since the source's markers arrive inside the page
    /// images, and recovery ignores markers, since redo from the standby's
    /// envelope store repairs a torn apply (feasibility B8, report 3.7).
    replica: bool = false,
    /// Keep the gate after the open, as `lockGate` takes it, until
    /// `unlockGate`. A standby's applier (#363) holds it until its redo has
    /// applied the envelope an interrupted apply may have committed: its
    /// recovery keeps that commit, which the apply record does not name yet,
    /// and an opener waits for the gate.
    hold_gate: bool = false,
    /// The set is replication-enabled (main protected, #402): the handle opens the source history
    /// (`repl_source.zig`), runs the retention gate and observes commits.
    /// Read once at open; without it no replication code runs (4.5).
    replication: bool = false,
    /// A floor for the shared page's marker counter, applied when this
    /// handle recovers the set alone: a promoted node's marker floor
    /// (#406), above every marker number its members copied from the
    /// source. 0: none.
    ctr_floor: u64 = 0,
    /// Slots of listed stores whose file is missing, which this open is
    /// without: their stamps stay on the shared page (`stampMembers`).
    missing: u32 = 0,
    /// The open repairs the paths of moved stores: see `Relocation`.
    relocation: ?*Relocation = null,
    /// The open goes on without stores whose files are lost: see `Lost`.
    lost: ?*Lost = null,
    /// Asked under the gate, before the open uses what the caller read
    /// without it (`OpenAgain`).
    current: ?Current = null,
    /// Reads a store that another set claimed last, before this handle may
    /// claim it (#710, `Claim`). Null: whoever finds a store unowned claims
    /// it.
    peek: ?PeekFn = null,
    /// Tells a store that this set moved with from one it shares with
    /// another set (#632, `Conn.mayTake`). Null: not asked.
    shares: ?SharesFn = null,
    /// Main's database file could not be read, so its rows are not known.
    rows_unread: bool = false,
};

/// An open that repairs the recorded paths of moved stores (#629,
/// src/database/relocate.zig). It needs the set alone (`Busy` otherwise),
/// always reads the markers, and refuses to roll back a commit: a store
/// file that is an older copy looks like a commit the crash interrupted.
/// Together with `Lost`, where no other open can repair the set, it rolls one
/// back if each moved store that lacks it is in `unchanged`.
pub const Relocation = struct {
    /// Checks the moved files with every member owned through `owners`,
    /// before recovery changes a file. An error stops the open.
    verify: *const fn (self: *Relocation, conn: *Conn, owners: []const ?*c.sqlite3) Error!void,
    /// Slots whose file, before any rollback, still has the size and
    /// modification time that the last close recorded, with no crash since.
    unchanged: u32 = 0,
    /// The slots of the stores whose file is not the one that main records,
    /// or that was changed, as the last `verify` found them.
    moved: u32 = 0,
    /// `verify` found a store that main lists but that is not bound itself.
    /// An interrupted bind looks like that too, so recovery reads the
    /// markers before it refuses.
    unbound: bool = false,
    /// Main does not list a store that the call names. If its row is gone by a
    /// torn unbind, recovery takes that back and lists the members again, as
    /// for `Lost.unlisted`: the open rolls nothing back while it refuses the
    /// store's file (#930), and only this call can accept that file. Still set
    /// when recovery stopped before it knew whether there is such an unbind.
    unlisted: bool = false,
    /// Recovery stopped: `verify` failed, or a commit would have been rolled
    /// back (`torn`). It has changed no file unless
    /// `Conn.recovery_cut`.
    refused: bool = false,
    torn: bool = false,
};

/// An open that goes on without stores whose files are lost (#630,
/// src/database/drop_lost.zig). It needs the set alone (`Busy` otherwise)
/// and always reads the markers. A commit that wrote a lost store counts as
/// complete if every other member of it has the commit, and is rolled back
/// like any other torn commit if one of those lacks it.
pub const Lost = struct {
    /// Checks main's list with every member owned through `owners`, before
    /// recovery changes a file, and sets `slots`. An error stops the open.
    /// Runs again if recovery lists the members again (`recoverOnce`).
    verify: *const fn (self: *Lost, conn: *Conn, owners: []const ?*c.sqlite3) Error!void,
    /// The slots of the lost stores, as the last `verify` found them.
    slots: u32 = 0,
    /// Main does not list one of the stores. Its row can be gone by a torn
    /// unbind only: recovery then takes that back and lists the members
    /// again, and otherwise stops the open with nothing changed.
    unlisted: bool = false,
    /// `verify` stopped the open.
    refused: bool = false,
};

/// The members a set lists (#295): per slot, the member's resolved path
/// and schema name. `set` copies them; `deinit` frees them.
pub const Listing = struct {
    paths: [max_members]?[:0]u8 = @splat(null),
    schemas: [max_members]?[:0]u8 = @splat(null),
    /// Listed only by a bind's pending key, not by a row.
    pending: u32 = 0,
    /// Per row, the id of the binding (`bound_set_id`), which the store
    /// holds as well while it is this set's.
    bindings: [max_members]?BindingId = @splat(null),

    pub fn set(self: *Listing, s: usize, path: []const u8, schema: []const u8) Error!void {
        if (s == 0 or s >= max_members or self.paths[s] != null) return error.ProtocolViolation;
        const full = try fullPath(path);
        errdefer std.heap.c_allocator.free(full);
        self.schemas[s] = std.heap.c_allocator.dupeSentinel(u8, schema, 0) catch return error.Io;
        self.paths[s] = full;
    }

    pub fn deinit(self: *Listing) void {
        for (&self.paths, &self.schemas) |*path, *schema| {
            if (path.*) |p| std.heap.c_allocator.free(p);
            if (schema.*) |n| std.heap.c_allocator.free(n);
            path.* = null;
            schema.* = null;
        }
    }

    /// The listed slots, main included.
    pub fn mask(self: *const Listing) u32 {
        var out: u32 = 1;
        for (self.paths, 0..) |path, s| {
            if (path != null) out |= slotBit(s);
        }
        return out;
    }
};

/// The id both files of a binding hold.
pub const BindingId = [64]u8;

/// What a store file says of itself, read without changing any of its files
/// (`Options.peek`).
pub const Peek = struct {
    /// Null if it was never bound. An unbind leaves the id.
    binding: ?BindingId = null,
    marker: Marker = .{},
    /// The file could not be read because its content is damaged, as a power
    /// loss during a checkpoint leaves it. Set with the error.
    damaged: bool = false,
};

/// Fill `out` from the store at `path`: through `owner` (`ownMember`) if its
/// WAL holds frames, else through a connection of the function's own that
/// ignores the WAL.
pub const PeekFn = *const fn (path: [:0]const u8, owner: ?*c.sqlite3, out: *Peek) Error!void;

/// Whether the database at `other` lists the store at `path`, this very
/// file, by the binding the store has now, and `binding` is that one (null:
/// whichever). Then `conn`'s main, which lists it too, is a file copy of
/// that database. Busy if that database is being opened or closed.
pub const SharesFn = *const fn (conn: *Conn, path: [:0]const u8, binding: ?*const BindingId, other: [:0]const u8) Error!bool;

/// Read the 32-byte id of the store at slot `s` (never main) into `out`, in
/// `conn`'s open transaction; false when it is missing or invalid, an error
/// when it could not be read (`Options.store_id`, #407, #890).
pub const StoreIdFn = *const fn (conn: *Conn, s: usize, out: *[32]u8) Error!bool;

/// ZPREP v1 store identity (#407): BLAKE3 in key-derivation mode with the
/// context string `store_identity_context`, over the 32-byte store id
/// followed by the replication incarnation as 8 bytes little endian (0
/// without replication), truncated to its first 16 bytes. An all-zero
/// result is never recorded: zero is the sentinel for "no store identity"
/// (main, and sets without `Options.store_id`).
pub const store_identity_context = "zova ZPREP v1 store identity";
pub fn storeIdentity(store_id: *const [32]u8, incarnation: u64) [16]u8 {
    var input: [40]u8 = undefined;
    @memcpy(input[0..32], store_id);
    std.mem.writeInt(u64, input[32..40], incarnation, .little);
    var h = std.crypto.hash.Blake3.initKdf(store_identity_context, .{});
    h.update(&input);
    var out: [16]u8 = undefined;
    h.final(&out);
    return out;
}

/// Fill `out` with every store the set lists now (the rows and a bind's
/// pending key), read in autocommit on `conn`'s own connection.
pub const Resolver = *const fn (conn: *Conn, out: *Listing) Error!void;

/// The ownership of a detached member, kept until main's database file
/// holds the commit that stopped listing it (`hdr`: main's wal-index header
/// just after that commit; #295 section 4.7).
const Retained = struct { fd: c_int, slot: u8, hdr: [48]u8 = @splat(0), known: bool = false };

/// What a detach does with the member's ownership (#295 section 4.7).
pub const Retain = enum {
    /// Give it up now: no list an opener reads names the store.
    release,
    /// Keep it until main's database file holds main's current commit.
    until_checkpoint,
    /// Keep it until the handle closes: the commit that stops listing the
    /// store did not happen.
    until_close,
};

var registry: [256]?*Conn = @splat(null);
/// Per registry slot, the hash of its handle's set identity (`setHash`), 0
/// when free. Read instead of the other handle's `Conn`, which its owner
/// may be freeing.
var registry_set: [256]u64 = @splat(0);

/// Claim a free registry slot (1..255). Slot 0 means "not a CWAL file".
fn claimSlot(conn: *Conn) ?u32 {
    for (1..registry.len) |i| {
        if (@cmpxchgStrong(?*Conn, &registry[i], null, conn, .seq_cst, .seq_cst) == null) return @intCast(i);
    }
    return null;
}

fn connFor(f: *File) ?*Conn {
    if (f.conn_id == 0 or f.conn_id >= registry.len) return null;
    return registry[f.conn_id];
}

pub const Stats = struct {
    commits: u64 = 0,
    cross_commits: u64 = 0,
    /// Commits that skipped both page updates (`soloCommit`).
    solo_commits: u64 = 0,
    /// Commits that shared their sync (#953), the syncs this handle did for
    /// such commits, how many commits those covered, and how many of them
    /// wrote the frames again after another handle died in its sync.
    shared_commits: u64 = 0,
    group_syncs: u64 = 0,
    group_covered: u64 = 0,
    group_rewrites: u64 = 0,
    /// Cuts that asked whether a published single-member commit's writer is
    /// alive (`settledCut`).
    solo_queries: u64 = 0,
    /// Declared reads that kept an existing read mark (`keepsReadMark`).
    mark_skips: u64 = 0,
    /// Cuts and pinned reads taken again because the page changed.
    seq_retries: u64 = 0,
    /// Reads that opened snapshots at a cut.
    snapshot_reads: u64 = 0,
    /// Snapshot opens that failed, so the begin ran again.
    snapshot_retries: u64 = 0,
    /// Snapshot opens during which a checkpoint started, or the member's
    /// WAL moved past the cut (each is retried).
    ckpt_races: u64 = 0,
    /// Snapshot opens that took the real checkpoint lock because a
    /// checkpoint was running, or the open before was retried.
    ckpt_fallbacks: u64 = 0,
    /// Snapshot opens that took it because the member's WAL was already
    /// past the cut.
    ckpt_past_cut: u64 = 0,
    /// Exclusive checkpoint locks this handle was granted (checkpoints and
    /// wal-index recovery).
    ckpt_locks: u64 = 0,
    /// Exclusive checkpoint locks the gate refused.
    checkpoint_denied: u64 = 0,
    /// Times a writer's counter reset found another handle holding a
    /// member's checkpoint lock and waited.
    reset_waits: u64 = 0,
    /// Checkpoints `autoCheckpoint` ran, and the time its checkpoint
    /// attempts took, each under the member's R[m] EX (#417).
    auto_checkpoints: u64 = 0,
    auto_checkpoint_ns: u64 = 0,
    /// TRUNCATE checkpoints `autoCheckpoint` escalated to (#590), and how
    /// many of them could not restart the WAL in their reader wait.
    auto_truncates: u64 = 0,
    auto_truncate_busy: u64 = 0,
    /// WAL bytes past mxFrame this handle dropped (dead or failed commits).
    discarded_bytes: u64 = 0,
    /// Death checks: dead single-member commits finished or discarded, dead
    /// multi-member commits fenced.
    finished_dead: u64 = 0,
    discarded_dead: u64 = 0,
    fenced_dead: u64 = 0,
    /// This handle's failed commits: fenced (a member had published, or the
    /// truncation failed), or truncated.
    fenced_failed: u64 = 0,
    truncated_failed: u64 = 0,
    gate_refusals: u64 = 0,
    /// Waits for a reservation that took a place (`Queue`), and those that
    /// left a row that did not move.
    queued: u64 = 0,
    queue_left: u64 = 0,
    rebuild_restarts: u64 = 0,
    /// Begins that found the membership generation changed and refreshed
    /// this handle's member set first (#315).
    generation_restarts: u64 = 0,
    /// Members attached and detached after the open (#295).
    attaches: u64 = 0,
    detaches: u64 = 0,
    /// Online fence recoveries this handle ran, and how each ended.
    fence_recoveries: u64 = 0,
    fence_completed: u64 = 0,
    fence_dropped: u64 = 0,
    /// Prepared transactions (#401): R EX refused by a hold, prepares
    /// this handle made, and resolutions it recorded.
    prep_refusals: u64 = 0,
    /// A resolver found its write member held by another prepare too: an
    /// invariant violation under the read-hold rule (#403).
    hold_overlaps: u64 = 0,
    /// Resolutions refused because a write member's base no longer
    /// matched its prepare's base identity (#405).
    base_mismatches: u64 = 0,
    prepared: u64 = 0,
    resolved: u64 = 0,
    /// Times every schema was dropped and read again at a cut (#644).
    schema_settles: u64 = 0,
    /// Times SQLite had loaded a schema again, and every statement had to be
    /// prepared again (`schemasChecked`).
    schema_moves: u64 = 0,
    /// Files read for their schema, at a begin or for a comparison
    /// (`pinMembers`).
    pins: u64 = 0,
    /// Statements that started again because a commit ended while they
    /// waited to write (`moved`).
    statement_restarts: u64 = 0,
    /// Reads outside a cut that failed and were tried again (#644).
    raw_retries: u64 = 0,
    /// Resolutions refused because a member's store identity no longer
    /// matched its prepare's (#407).
    identity_mismatches: u64 = 0,
    /// Holds this handle released because their outcome was already
    /// recorded: at its open (#407), or when one refused a write (#833).
    swept: u64 = 0,
    /// Retired sidecars deleted (#411).
    retired_deleted: u64 = 0,
};

/// Callbacks a caller chains onto a CWAL handle's SQLite commit and
/// rollback hooks (`Conn.setTrackingHooks`), which this module owns (#404).
pub const TrackingHooks = struct {
    ctx: *anyopaque,
    /// Runs first in every commit, before this module's commit work.
    /// Nonzero refuses the commit: SQLite rolls the transaction back and
    /// runs `rollback`.
    commit: *const fn (ctx: *anyopaque) c_int,
    /// Runs first in every rollback, a refused commit's included. SQLite
    /// also runs it when a read transaction ends.
    rollback: *const fn (ctx: *anyopaque) void,
};

pub const Conn = struct {
    id: u32,
    mode: Mode,
    role: Role,
    db: ?*c.sqlite3 = null,
    /// The members' slots (`Options.slots`): bit `s` for slot `s`. Every
    /// per-member array below is indexed by slot.
    present: u32,
    /// The shared page's membership generation this handle's member set
    /// and routing are for: set at open, and refreshed at the next begin
    /// once the page's has changed (#315). An optimistic commit is refused
    /// unless the page still has it.
    generation: u64 = 0,
    /// SQLite may have cached a schema it read outside a cut, from a commit
    /// that was then rolled back (`reloadSchemas`, #644), or the one that this
    /// handle prepared (#840).
    schemas_raw: bool = false,
    /// An open statement makes SQLite read, and load, the schema that this
    /// handle prepared; it is dropped when that statement ends (#840).
    schemas_held: bool = false,
    /// `attachMember` runs (test mutation "attach-no-discard").
    attaching: bool = false,
    /// The members the next cut covers: all, or main alone while
    /// `listMembers` reads the member list.
    cut_mask: u32 = std.math.maxInt(u32),
    /// The page's members at the last cut, under the same `seq`.
    cut_present: u32 = 0,
    cut_pending: u32 = 0,
    /// Members attached but not yet active: those main's list names only by
    /// a bind's pending key (#295). A row makes a member active for this
    /// handle even while the page still has its slot pending (#644).
    pending: u32 = 0,
    /// The open has checked main's rows against the members (`requireRows`).
    rows_required: bool = false,
    /// Main's file identity, part of the set's identity (`identity`).
    main_id: ?FileId = null,
    paths: [max_members][:0]u8 = undefined,
    /// Each member's schema name on `db` (`Options.schemas`), owned.
    schemas: [max_members][:0]const u8 = schema_names,
    member_db: [max_members]?*File = @splat(null),
    /// The same for the members' WAL files (`OpenWal`).
    member_wal: [max_members]?*File = @splat(null),
    /// Each member's `pinMembers` and `writeMarkers` statements, prepared
    /// at first use and kept (`stepCached`).
    pin_stmts: [max_members]?*c.sqlite3_stmt = @splat(null),
    marker_stmts: [max_members]?*c.sqlite3_stmt = @splat(null),
    /// `begin`, which starts most transactions (`execStart`).
    begin_stmt: ?*c.sqlite3_stmt = null,
    /// `commit`, for `commitInRead`.
    commit_stmt: ?*c.sqlite3_stmt = null,
    /// The footprint the open transaction declared (#313), as slot masks,
    /// or null when it declared none (`declare`).
    declared: ?Masks = null,
    /// The members this handle took a WAL read lock on since `declare`.
    read_touched: u32 = 0,
    /// The version of each member at which SQLite last compared the schema it
    /// has with the file's (`pinMembers`, #824). `unknown_view` is none.
    schema_ver: [max_members]u64 = @splat(std.math.maxInt(u64)),
    /// The same for a set's only member, whose commits change no version
    /// (`soloCommit`): its wal-index header.
    schema_hdr: [48]u8 = @splat(0),
    /// The changes counted (`Data.schema_gen`) when SQLite had the schema of
    /// every member as in its file, and the membership then. As long as both
    /// are the same no file is read to compare them, whatever rows other
    /// handles commit. Null if not known, and for a set with one member,
    /// whose commits count nothing (`soloCommit`).
    schemas_at: ?struct { gen: u32, generation: u64 } = null,
    /// SQLite goes on reading some member as it was before the versions the
    /// transaction noted (`keepViews`).
    views_old: bool = false,
    /// `zova_schema_loads` when the statements were last known to fit.
    /// A detach takes its database out of that number, so it sets this to
    /// one that no sum has.
    schema_loads: u64 = 0,
    /// The members the transaction from `begin` has used (#546): a statement
    /// that names the member started, or `readsSchema`. Until the begin is
    /// complete, and if this is not known, all of them.
    txn_read: u32 = all_members,
    /// Off while a statement of Zova names databases that it does not read
    /// (`sqlite.Database.countReads`).
    counts_reads: bool = true,
    /// SQLite reports each statement that starts (`SQLITE_FCNTL_TRACE`).
    traces_statements: bool = false,
    /// `Data.schema_gen` when the transaction began.
    cut_schema: u32 = 0,
    /// The mark this commit has set, 0 for none (`markSchemaWait`).
    schema_wait: u64 = 0,
    /// Per member, the schema cookie in the file when SQLite got its write
    /// lock; null if it was not known.
    base_cookie: [max_members]?u32 = @splat(null),
    /// The marks of the commit under way (`Entry.op`).
    hook_marks: u32 = 0,
    /// A member of a fenced commit that stopped a commit of this handle
    /// which does not touch it (`awaitPartials`): recovered before the next
    /// transaction.
    peer_fence: ?u8 = null,
    /// A member of this handle's own commit that failed and is still fenced
    /// (`failedCommit`).
    own_fence: ?u8 = null,
    /// The members of the commit under way whose database file held their
    /// whole WAL before it (`saveHeader`).
    wal_copied: u32 = 0,
    /// The fenced commit that a query tried to recover last (`recoverIdle`).
    idle_tried: Entry = .{},
    /// Test check: the members from which a transaction that counts what it
    /// uses has read a page. The commit hook compares them with `txn_read`.
    paged: if (hooks) u32 else void = if (hooks) 0 else {},
    /// The version of each member that SQLite reads (`noteView`), as long as
    /// it holds a read of the member. `unknown_view` equals no version.
    view_ver: [max_members]u64 = @splat(0),
    /// The transaction that this handle prepared on the member, if SQLite has
    /// begun no read of it since (`ownPrepares`).
    own_prepare: [max_members]?Xid = @splat(null),
    /// The members that a failed commit of this handle had published before it
    /// was undone, until the next read of each begins (`undoneReads`, #877).
    undone: u32 = 0,
    /// The member of the last `footprint` refusal (`takeFootprintRefusal`).
    footprint_refused: ?u8 = null,
    /// The member of the last `unbound` refusal.
    unbound_refused: u8 = 0,
    /// The member whose bind this handle runs, until it gives up the gate: it
    /// alone may write that store before main lists it (`gateWrite`).
    binding: ?u8 = null,
    alive_fd: c_int = -1,
    /// Per member, `-cwal-own`, held shared while this handle is open (see
    /// `acquireMembers`).
    own_fd: [max_members]c_int = @splat(-1),
    /// Per member, the file's identity when this handle attached it (null
    /// if unknown); `memberId`.
    member_id: [max_members]?FileId = @splat(null),
    /// Listed slots this opener left out because another set owns their
    /// store (#295 section 9.3); the open fails with MemberOwned if main
    /// still lists one once SQL sees its WAL.
    owned_elsewhere: u32 = 0,
    /// Those of `owned_elsewhere` whose store has no record, so that only its
    /// binding shows whose it is. A recovery asks for it (`addWalListed`);
    /// an open beside another handle runs none.
    elsewhere_unnamed: u32 = 0,
    /// Their paths.
    elsewhere: [max_members]?[:0]u8 = @splat(null),
    /// Of those, the slots whose row only main's WAL has: the activation of
    /// a bind that died, on a store that another set took since. Recovery
    /// drops that commit (#710).
    taken: u32 = 0,
    /// Rows of main's database file at open.
    file_rows: u32 = 0,
    /// Per slot, the binding id of main's row as recovery reads it.
    listed: [max_members]?BindingId = @splat(null),
    /// The stores that main lists as recovery reads it, through its WAL.
    wal_listed: ?u32 = null,
    /// The stores that had a row in one of those lists.
    rows_listed: u32 = 0,
    /// Per slot, `LiveStamp.who` from before `liveLeaving`, for `liveStays`.
    leaving_who: [max_members]u64 = @splat(LiveStamp.leaving),
    /// Stores that main lists, claimed for recovery while their record names
    /// another set. The claim stays exclusive and the record as it is until
    /// recovery succeeded (#716).
    unrecorded: u32 = 0,
    /// Stores claimed for recovery that have no record, whose record names
    /// this set by an older path, or that only a dead bind's key lists. As
    /// for `unrecorded`: a refused open changes no record (#894).
    record_due: u32 = 0,
    /// A store that this open claimed has a record that names another path
    /// (`claimedElsewhere`): `-cwal-snap`'s stamps show nothing to this open,
    /// and go before its record does (`forgetElsewhere`).
    stamps_elsewhere: bool = false,
    rows_unread: bool = false,
    /// The first store that main's WAL lists at another path than its file,
    /// where nothing is: recovery refuses the set, unless it drops that commit.
    relisted: ?usize = null,
    /// Main keeps the source history: a commit of its WAL may be in there.
    archives: bool = false,
    /// Slots a dead bind's pending key lists whose store another set claimed
    /// since: the last refresh did not attach them (#710).
    left_alone: u32 = 0,
    peek: ?PeekFn = null,
    shares: ?SharesFn = null,
    set_hash: u64 = 0,
    /// Open/close gate (`-gate`), held exclusively while this handle opens
    /// (until SQLite has mapped every member's wal-index) or closes.
    gate_fd: c_int = -1,
    gate_held: bool = false,
    /// This handle found `-alive` free at its open-time check.
    opened_alone: bool = false,
    /// This handle's open recovered the set as its only handle
    /// (`recoverAlone`), at the `-alive` check or after mapping.
    recovered_alone: bool = false,
    /// Each member's wal-index head, read before SQLite mapped it (see
    /// `readShmHeads`).
    shm_heads: [max_members]?ShmHead = @splat(null),
    /// `-cwal-lock`, this handle's own open file description: its OFD locks
    /// (page lock, reservations, writer slot) are this handle's.
    lock_fd: c_int = -1,
    snap_fd: c_int = -1,
    snap: ?*SnapPage = null,
    /// Writer slot (writers only).
    slot: ?u8 = null,
    /// `Options.patience`, until the open is done.
    patience: ?*Patience = null,
    /// `Options.busy_timeout_ms`.
    wait_ms: u64 = 0,
    /// `Options.autocheckpoint`.
    autocheckpoint: u32 = 0,
    /// Each member's WAL when `autoCheckpoint` last tried it.
    auto_checkpoint_wal: [max_members]WalFrames = @splat(.{}),
    /// Each member's WAL when `autoCheckpoint` last escalated it to a
    /// TRUNCATE checkpoint that did not restart it; null after a restart.
    auto_truncate_wal: [max_members]?WalFrames = @splat(null),
    /// How long each member's next escalation waits for readers.
    auto_truncate_wait: [max_members]u64 = @splat(auto_truncate_wait_ms),
    /// When readers refused the longest wait: the time before which
    /// `autoCheckpoint` does not escalate the member again.
    auto_truncate_after_ns: [max_members]u64 = @splat(0),

    // Reservations held, EX and SH. Of the EX ones: taken by the gate for
    // SQLite's own wal-index rebuild (`temp_r`), and for a write outside a
    // transaction of this module or beside a query, until its commit
    // (`stmt_r`).
    r_ex: u32 = 0,
    r_sh: u32 = 0,
    temp_r: u32 = 0,
    stmt_r: u32 = 0,
    /// Members whose wal-index must be rebuilt outside a transaction (N3).
    rebuild: u32 = 0,
    /// The member whose `Fenced` stopped the last reservation.
    fenced_member: u8 = 0,
    /// `holdAlone`: no other handle has the set open; the gates let this
    /// one write and checkpoint without reservations.
    alone_held: bool = false,
    /// A relocation's handle: it has `-alive` exclusively from its recovery
    /// until it closes. An open in between would use a changed store whose
    /// acceptance is not saved, and the relocation would then be `Busy`.
    keeps_alive: bool = false,
    /// `close` leaves the `-alive` file open and puts it here (`closeAlone`).
    alive_to: ?*c_int = null,
    /// A re-mint over prepares (#489) failed and so did its own
    /// translation back or on: some prepare file may not have the
    /// identities now. The next resolve or re-mint on this handle
    /// translates first (Zova's `translatePrepares`).
    translation_owed: bool = false,
    /// `Options.replica`.
    replica: bool = false,
    /// A replica's applier: the envelope its next commit applies, published
    /// as `ReplShared.standby_applied_k` when the commit's windows close.
    replica_k: u64 = 0,
    /// The source history (`Options.replication`), or null.
    repl: ?*repl_source.Source = null,
    /// `replCut`: the next read takes a cut with every member's header.
    full_cut: bool = false,
    /// The holds in the last full cut's snapshot (#411): the source of the
    /// cut's open set.
    cut_holds: [max_holds]Hold = @splat(.{}),

    // Transaction state.
    txn: Txn = .none,
    tid: u64 = 0,
    decl_r: u32 = 0,
    decl_w: u32 = 0,
    cut: [max_members][48]u8 = undefined,
    cut_seq: u64 = 0,
    cut_win: u32 = 0,
    /// The fenced members at the cut (`takeCut`).
    cut_fence: u32 = 0,
    /// Members whose cut is the state before a published commit that writes
    /// only them (`takeCut`, `settledCut`).
    cut_solo: u32 = 0,
    /// Members whose window in this cut is the one of `foreign`.
    cut_foreign: u32 = 0,
    /// The membership generation at the cut (`takeCut`, `takeVersions`).
    cut_generation: u64 = 0,
    cut_ver: [max_members]u64 = @splat(0),
    /// Members whose WAL write lock SQLite holds now.
    write_locked: u32 = 0,
    /// The markers `writeMarkers` wrote for the next commit.
    marker_num: u64 = 0,
    marker_mask: u32 = 0,
    /// A commit the hook approved is in progress: its windows are open.
    in_commit: bool = false,
    hook_w: u32 = 0,
    hook_ro: u32 = 0,
    /// The commit in progress is a one-member set's (`soloCommit`): it
    /// opened no window, and `solo_hdr` is its member's header before it.
    hook_solo: bool = false,
    solo_hdr: [48]u8 = undefined,
    /// The statement that runs hands nothing to the caller before its commit
    /// is durable, so it may read and extend commits that are not yet
    /// (`stack`, #953).
    stacking: bool = false,
    /// R[m] is taken for SQLite's wal-index rebuild, or to put right what it
    /// did (`healFailedOpen`): no wait for a sync.
    rebuilding: bool = false,
    /// The commit in progress shares its sync, and its member's header from
    /// before it (#953).
    share: bool = false,
    share_hdr: [48]u8 = undefined,
    frame_seen: u32 = 0,
    commit_frame: u32 = 0,
    synced_any: bool = false,
    /// The commit in progress has written a commit frame to some member.
    any_commit_frame: bool = false,
    /// The commit hook refused a cross-file commit that carried no markers.
    violation: bool = false,
    refused: Refusal = .none,
    /// The last commit was refused by this module's hook or by the caller's
    /// (`tracking`), and not by a hook that replaced it.
    commit_vetoed: bool = false,
    /// During the commit of a prepare: SQLite's TEMP file, which the hook took
    /// aside (`prepareTemp`), and the error if it could not.
    temp_aside: ?*anyopaque = null,
    temp_rc: c_int = c.SQLITE_OK,
    /// The member this handle checkpoints now (`checkpointMember`).
    ckpt_member: ?u8 = null,
    /// Prepared transactions (#401). `prep_xid`: set while `prepare`
    /// commits; `prep_index`: the hold its phase two reserved; `prep_err`:
    /// how phase two ended. `resolve_xid`: set while `resolveOutcome`
    /// holds the prepare's members. `hold_exempt`: a reservation that
    /// writes no page (a checkpoint, a wal-index rebuild).
    prep_xid: ?Xid = null,
    prep_index: ?usize = null,
    prep_err: ?Error = null,
    /// The transaction that `prepare` commits changed a schema.
    prep_schema: bool = false,
    /// This handle has synced the entry of `<main>-prep` (`writeSidecar`).
    prep_dir_synced: bool = false,
    /// The token of the last prepare's hold install, and of the last
    /// resolution's hold release, on a replication-enabled set (#411):
    /// (history, k), every cut at or after k contains the change. Null
    /// when no token covers it (`holdToken`), after a prepare that failed,
    /// and after a resolution that failed or found no hold.
    prep_token: ?repl_history.Position = null,
    resolve_token: ?repl_history.Position = null,
    resolve_xid: ?Xid = null,
    hold_exempt: bool = false,
    /// The members whose hold refused a write, until `releaseRefused` has
    /// looked at it. `held_later`: members it could not look at inside what
    /// was open; the next begin does (#833).
    held_members: u32 = 0,
    held_later: u32 = 0,
    /// Called when SQLite has rolled back, whoever asked for it.
    on_rollback: ?*const fn (db: *c.sqlite3) void = null,
    /// Whether a write that is running has lost a part of what it wrote, so
    /// that nothing may commit until it ends (#883, sqlite.zig).
    lost_part: ?*const fn (db: *c.sqlite3) bool = null,
    /// Called when a failed commit is undone after it had published a member.
    on_undone: ?*const fn (db: *c.sqlite3) void = null,
    /// The caller's hooks (`setTrackingHooks`, #404).
    tracking: ?*const TrackingHooks = null,

    /// A statement of this handle's own is running: the authorizer lets it
    /// write the marker tables.
    internal: bool = false,
    /// The application's authorizer, consulted after CWAL's own checks
    /// (`setInnerAuthorizer`).
    inner_authorizer: ?Authorizer = null,
    inner_context: ?*anyopaque = null,
    /// Why `authorize` refused the last statement, if it says more than
    /// SQLite's "not authorized" (`takeDeniedReason`).
    denied_reason: ?[:0]const u8 = null,
    /// The statement whose autocommit read transaction this handle started
    /// (database/cwal_set.zig), ended when that statement finishes.
    statement_read: ?*anyopaque = null,
    /// A statement that writes in autocommit mode is between its first step
    /// and its end (`beginWriteStatement`), or one that joined it still is:
    /// SQLite commits them all when the last one ends. Until then nothing
    /// else may begin, end or roll back a transaction on this handle, or
    /// release its reservations (#657).
    write_open: bool = false,
    /// Another statement started while `write_open`. It reads each member as
    /// it is when it reaches it, not at a cut (`joinRead`).
    joined: bool = false,
    /// `commitInRead` is committing: the transaction goes on.
    keep_read: bool = false,
    /// SQLite rolled back since the last statement ended (`endStatement`).
    rolled_back: bool = false,
    /// Snapshot opens in progress (`ckptLockShared`).
    opening: bool = false,
    /// Per member, during a snapshot open: SQLite's shared checkpoint lock
    /// was granted without a real lock, at checkpoint count `ckpt_start`.
    ckpt_skipped: [max_members]bool = @splat(false),
    ckpt_start: [max_members]u32 = @splat(0),
    /// A checkpoint started while a skipped lock was "held".
    ckpt_race: bool = false,
    /// This snapshot open follows a raced one: take every real lock.
    ckpt_real: bool = false,
    /// The member whose snapshot the last `openSnapshots` could not open
    /// because of its `nBackfillAttempted` (`healFailedOpen`).
    failed_open: ?u8 = null,
    /// Per member: when this handle mapped it, a connection outside the
    /// protocol had worked on it after a dead commit (`pinMapped`). The
    /// header that commit's window saved.
    foreign: [max_members]?[48]u8 = @splat(null),
    /// The wal-index before the rebuild that runs now: its first header copy
    /// and nBackfillAttempted.
    rebuild_start: ?struct { hdr: [48]u8, attempted: u32 } = null,
    /// This handle's SQLite found main's wal-index empty and rebuilt it: no
    /// handle had it mapped (`aloneAfterMapping`).
    main_index_new: bool = false,
    /// Per member: this handle holds an exclusive lock on the checkpoint
    /// byte that the counter includes.
    ckpt_ex: [max_members]bool = @splat(false),
    /// The open optimistic transaction is one statement's own
    /// (`beginWriteStatement`): its read set is the members it took a read
    /// lock on, and SQLite's busy handler retries its first write.
    stmt_occ: bool = false,
    /// The statement of `stmt_occ` can start again: it began outside any
    /// other, and has returned no row.
    restarts: bool = false,
    /// The reservations that `releaseAll` leaves: this handle compares the
    /// schemas under them.
    kept_r: u32 = 0,
    /// The reservations with which a statement started again.
    restart_r: u32 = 0,
    /// The declared transaction that begins runs the caller's SQL.
    any_sql: bool = false,
    /// When the statement first had to wait to write, or 0.
    wait_start: u64 = 0,
    /// SQLite's busy timeout is not `wait_ms` for this statement
    /// (`shortenWait`).
    wait_short: bool = false,
    /// The members that an open statement held as they were when this one
    /// began.
    views_held: u32 = 0,
    /// Per member, the optimistic first writes refused on it in a row; the
    /// backoff before the first reservation grows with it.
    occ_fails: [max_members]u8 = @splat(0),
    /// Backoff jitter state.
    rng: u64 = 0,
    queue: Queue = .{},
    /// The current read uses snapshots, with these mxFrame values.
    snapshot_open: bool = false,
    snapshot_mx: [max_members]u32 = @splat(0),
    stats: Stats = .{},

    // Live membership (#295).
    /// `Options.resolver`, `synchronous`, `cache_pages` and
    /// `require_markers`, for members attached after the open.
    resolver: ?Resolver = null,
    synchronous: [:0]const u8 = "FULL",
    cache_pages: i32 = 0,
    require_markers: bool = false,
    /// `Options.ctr_floor`.
    ctr_floor: u64 = 0,
    /// `Options.missing`, and `Options.relocation` while `open` runs.
    missing: u32 = 0,
    relocation: ?*Relocation = null,
    /// `Options.lost`, while `open` runs.
    lost: ?*Lost = null,
    /// This handle opened the set without its lost stores, and the commit that
    /// removes them (`lostRemoved`) is not done. A commit that wrote one of
    /// them counts as complete here, but an open with the store's file back
    /// may have to roll it back. So nothing copies it into a database file,
    /// and the close is that of a handle that died.
    lost_pending: bool = false,
    /// `Options.current`.
    current: ?Current = null,
    /// The set was closed cleanly before this handle recovered it alone.
    began_clean: bool = false,
    /// How the last process ended before that recovery.
    ended: Ended = .unknown,
    /// Stores whose file something other than Zova changed since then
    /// (`checkChanged`), which a relocation accepts.
    changed: u32 = 0,
    /// Such stores that only main's file, or a torn unbind, still lists.
    leaving: u32 = 0,
    /// Members whose database file has writes of this handle that no sync
    /// followed yet.
    db_unsynced: u32 = 0,
    /// Slots a relocation found unproven (`Relocation.unchanged`) and has
    /// not saved the path of: a close leaves them the stamp they had, if
    /// `changed` has them, or none, so that the next relocation finds them
    /// unproven too.
    unsaved: u32 = 0,
    /// The recovery of this open has rolled a commit back.
    recovery_cut: bool = false,
    /// `Options.store_id`, and the store identities `prepare` captured for
    /// its write members (`captureMember` writes them).
    store_id: ?StoreIdFn = null,
    prep_store: [max_members][16]u8 = @splat(@splat(0)),
    /// Per slot, bumped each time this handle attaches a member there, so a
    /// caller that routes by slot tells a store from one attached later at
    /// the same slot.
    attach_serial: [max_members]u32 = @splat(0),
    /// The membership change the next commit carries, its window's pause
    /// point (`setMemberOp`), and the members its markers also go to
    /// (`setMarkerExtra`).
    member_op: u32 = 0,
    member_pause: ?[]const u8 = null,
    marker_extra: u32 = 0,
    /// Per slot, ownership claimed for a store that is not attached yet (a
    /// bind's prepared store, `claimMember`).
    claimed_fd: [max_members]c_int = @splat(-1),
    /// When the wait for the binds that hold this handle's stores ends
    /// (`acquireMember`, #795), 0 until one is met. One open, refresh or bind
    /// waits `wait_ms` in all, for however many stores.
    claim_deadline: u64 = 0,
    /// The ownership of members this handle detached, each kept until
    /// main's database file no longer lists its store (`Retain`). Per file,
    /// not per slot: a slot can be bound again meanwhile.
    retained: std.ArrayList(Retained) = .empty,
    /// `opened_alone`, saved while `lockGate` holds the gate.
    gate_saved_alone: bool = false,

    const allocator = std.heap.c_allocator;

    /// Open the set: `paths[0]` is the main database, the rest are attached
    /// as `m1`, `m2`, ... In CWAL mode the first handle to open a set that no
    /// other handle has open runs recovery, and a writer takes one of
    /// `max_writers` writer slots (`WriterBusy` when none is free).
    pub fn open(paths: []const []const u8, options: Options) Error!*Conn {
        recovery_absent = 0;
        recovery_unopened = null;
        recovery_dropped = false;
        forgetMissing();
        // One connection attaches every member but main, within SQLite's
        // SQLITE_MAX_ATTACHED (30 in Zova's native builds).
        if (paths.len == 0 or paths.len > max_members) return error.ProtocolViolation;
        if (options.schemas) |names| {
            if (names.len != paths.len or !std.mem.eql(u8, names[0], "main")) return error.ProtocolViolation;
        }
        var present: u32 = 0;
        if (options.slots) |slots| {
            if (slots.len != paths.len or slots[0] != 0) return error.ProtocolViolation;
            for (slots) |s| {
                if (s >= max_members or present & slotBit(s) != 0) return error.ProtocolViolation;
                present |= slotBit(s);
            }
        } else present = @intCast((@as(u64, 1) << @intCast(paths.len)) - 1);
        const conn = allocator.create(Conn) catch return error.Io;
        conn.* = .{
            .id = 0,
            .mode = options.mode,
            .role = options.role,
            .present = 0,
            .autocheckpoint = options.autocheckpoint,
            .wait_ms = @intCast(@max(options.busy_timeout_ms, 0)),
            .patience = options.patience,
            .resolver = options.resolver,
            .synchronous = options.synchronous,
            .cache_pages = options.cache_pages,
            .require_markers = options.require_markers,
            .store_id = options.store_id,
            .pending = options.pending,
            .ctr_floor = options.ctr_floor,
            .missing = options.missing,
            .relocation = options.relocation,
            .lost = options.lost,
            .current = options.current,
            .peek = options.peek,
            .shares = options.shares,
            .rows_unread = options.rows_unread,
            .archives = options.replication,
        };
        for (paths, 0..) |p, i| {
            const s: usize = if (options.slots) |slots| slots[i] else i;
            const name: [:0]const u8 = if (options.schemas) |names| names[i] else schema_names[s];
            const path = fullPath(p) catch {
                conn.freeMembers();
                return error.Io;
            };
            const schema = allocator.dupeSentinel(u8, name, 0) catch {
                allocator.free(path);
                conn.freeMembers();
                return error.Io;
            };
            conn.paths[s] = path;
            conn.schemas[s] = schema;
            conn.present |= slotBit(s);
        }
        std.debug.assert(conn.present == present);
        conn.main_id = fileId(conn.paths[0].ptr);
        conn.replica = options.replica;
        const id = claimSlot(conn) orelse {
            conn.freeMembers();
            return error.Io;
        };
        conn.id = id;
        conn.set_hash = conn.setHash();
        @atomicStore(u64, &registry_set[id], conn.set_hash, .seq_cst);
        errdefer conn.close();

        // A live sidecar prepared on another installation of main (a
        // file-level copy, #407, decisions 7.6): the copy fails closed
        // before it reads or changes any file, so two writable copies never
        // act as the same prepared participant. A reader may open it.
        if (options.mode == .cwal and options.role == .writer and !options.replica and !fault.mutated("prep-no-install-check")) {
            var ids: [1]Xid = undefined;
            const n = try foreignSidecars(conn.paths[0], &ids);
            if (n > 0) {
                conn.log("open refused: {d} prepared sidecars of another installation of main", .{n});
                return error.ProtocolViolation;
            }
        }

        conn.lost_pending = options.lost != null;
        if (options.mode == .cwal) {
            // A member publishes only after its WAL sync, which SQLite runs
            // at commit only with synchronous=FULL or EXTRA.
            if (!std.ascii.eqlIgnoreCase(options.synchronous, "FULL") and !std.ascii.eqlIgnoreCase(options.synchronous, "EXTRA")) return error.ProtocolViolation;
            // A standby lists its members' files itself, so each must be
            // there: seen before this handle makes a lock file or recovers.
            if (options.replica) for (1..max_members) |i| {
                if (conn.has(i)) if (conn.missingMember(conn.paths[i], conn.schemas[i])) return error.Sqlite;
            };
            try conn.acquireMembers();
            try conn.openCoordination();
            if (options.replication) conn.repl = repl_source.Source.open(conn.paths[0], &conn.snap.?.repl) catch return error.Io;
            // A removal of lost stores can still be refused, so it does this
            // itself, right before its commit.
            if (!conn.lost_pending or fault.mutated("lost-accepted-early")) try conn.acceptChanged();
        }
        try conn.openSqlite(options);
        if (options.mode == .cwal and try conn.aloneAfterMapping()) {
            // Every other handle closed or died between the `-alive` check
            // and SQLite mapping the wal-indexes, so this handle may have been
            // the first to map one, and SQLite then rebuilt it from the WAL
            // file, publishing any frames a dead writer left past mxFrame.
            // Recover as the first handle would have. Close without a
            // checkpoint: the rebuilt state may be torn.
            conn.log("alone after mapping", .{});
            conn.closeUnchecked();
            if (fault.mutated("no-early-heads")) conn.readShmHeads();
            try conn.recoverAlone();
            try conn.openSqlite(options);
        }
        if (options.mode == .cwal) {
            _ = c.sqlite3_commit_hook(conn.db, &commitHook, conn);
            _ = c.sqlite3_rollback_hook(conn.db, &rollbackHook, conn);
            for (0..max_members) |i| {
                if (!conn.has(i)) continue;
                var sql_buf: [200]u8 = undefined;
                const q = bufPrintZ(&sql_buf, "select count(*) from {s}.sqlite_schema where type = 'table' and name = '" ++ marker_table ++ "'", .{conn.schemas[i]}) catch return error.Io;
                if (try conn.rawU64(q) != 0) continue;
                if (conn.neverBound() & slotBit(i) != 0) continue;
                if (options.require_markers) return error.ProtocolViolation;
                if (options.role != .writer) continue;
                // One single-member commit per statement. Zova creates both
                // tables when it enables CWAL or binds a store.
                const schema = conn.schemas[i];
                try conn.exec(bufPrintZ(&sql_buf, "create table if not exists {s}." ++ marker_table ++ "(k integer primary key, txn integer not null, mask integer not null)", .{schema}) catch return error.Io);
                try conn.exec(bufPrintZ(&sql_buf, "insert or ignore into {s}." ++ marker_table ++ " values (0, 0, 0)", .{schema}) catch return error.Io);
                try conn.execInternal(bufPrintZ(&sql_buf, "create table if not exists {s}." ++ outcome_table ++ "(xid blob primary key, outcome integer not null) without rowid", .{schema}) catch return error.Io);
            }
            // Finish an enable interrupted after its commit point (the
            // state file) but before the streams started, under the gate so
            // that no other handle writes meanwhile (#360).
            // Otherwise check each stream against its live WAL (F10).
            if (options.role == .writer) if (conn.repl) |r| {
                if (r.unstarted() catch return error.Io) try conn.replStart() else try conn.replCheckOpen();
            };
            if (options.role == .writer) conn.resetCheckpointers();
            if (options.relocation != null and !fault.mutated("relocation-shares-set")) {
                if (!lock(conn.alive_fd, .exclusive, .no_wait)) return error.Busy;
                conn.keeps_alive = true;
            }
            // From recovery until the lost stores are removed no other handle
            // gets in: it would take the torn commit for a whole one, and its
            // close would checkpoint it.
            if (conn.lost_pending and !fault.mutated("lost-shared") and !try conn.takeAlone(true)) return error.Busy;
            if (options.hold_gate) {
                conn.gate_saved_alone = conn.opened_alone;
                conn.opened_alone = false;
            } else conn.releaseGate();
            _ = c.sqlite3_set_authorizer(conn.db, &authorize, conn);
            // Not before a lost store is removed (#630): if it comes back
            // instead, recovery takes back the commit that recorded an
            // outcome and that the store lacks. The file is then the vote.
            if (options.role == .writer and !conn.replica and (!conn.lost_pending or fault.mutated("lost-swept-early"))) {
                conn.sweepResolved();
                conn.sweepRetired();
            }
        }
        conn.relocation = null;
        conn.lost = null;
        conn.patience = null;
        return conn;
    }

    pub const Authorizer = *const fn (?*anyopaque, c_int, [*c]const u8, [*c]const u8, [*c]const u8, [*c]const u8) callconv(.c) c_int;

    /// Statements the application may not run on a CWAL handle: writes to
    /// the marker tables, dropping or altering them or putting triggers on
    /// them, pragmas that would take a member out of the protocol (journal
    /// mode, locking mode, sync level, writable schema, and the application
    /// id, which marks main as a CWAL file, #713), and ATTACH or DETACH,
    /// which would change the set this handle commits. What these checks
    /// allow, the inner authorizer then decides.
    fn authorize(arg: ?*anyopaque, action: c_int, a1: [*c]const u8, a2: [*c]const u8, db_name: [*c]const u8, trigger: [*c]const u8) callconv(.c) c_int {
        const conn: *Conn = @ptrCast(@alignCast(arg.?));
        if (conn.internal) return c.SQLITE_OK;
        conn.denied_reason = null;
        if (action == c.SQLITE_PRAGMA and a2 != null and isName(a1, "application_id") and !fault.mutated("no-authorizer")) {
            conn.log("authorizer denied a change of application_id", .{});
            conn.denied_reason = "application_id cannot be changed: Zova marks a CWAL database with it";
            return c.SQLITE_DENY;
        }
        const deny = !fault.mutated("no-authorizer") and switch (action) {
            c.SQLITE_INSERT, c.SQLITE_UPDATE, c.SQLITE_DELETE, c.SQLITE_DROP_TABLE, c.SQLITE_DROP_TEMP_TABLE => isMarker(a1),
            c.SQLITE_ALTER_TABLE, c.SQLITE_CREATE_TRIGGER, c.SQLITE_CREATE_TEMP_TRIGGER => isMarker(a2),
            c.SQLITE_PRAGMA => a2 != null and (isName(a1, "journal_mode") or isName(a1, "locking_mode") or isName(a1, "synchronous") or isName(a1, "writable_schema") or
                (os.full_fsync and (isName(a1, "fullfsync") or isName(a1, "checkpoint_fullfsync")))),
            // Also refuses VACUUM and VACUUM INTO, which attach their
            // output as `vacuum_db` (sqlite3RunVacuum) through this check,
            // unless `beginVacuum` approved them.
            c.SQLITE_ATTACH, c.SQLITE_DETACH => true,
            else => false,
        };
        if (deny) {
            conn.log("authorizer denied action {d} {s}", .{ action, if (a1 != null) std.mem.span(a1) else "" });
            return c.SQLITE_DENY;
        }
        const inner = conn.inner_authorizer orelse return c.SQLITE_OK;
        return inner(conn.inner_context, action, a1, a2, db_name, trigger);
    }

    /// The reason for the last refusal, once: the caller reports it.
    pub fn takeDeniedReason(conn: *Conn) ?[:0]const u8 {
        defer conn.denied_reason = null;
        return conn.denied_reason;
    }

    /// Set (or, with null, clear) the authorizer consulted after CWAL's own
    /// checks, in place of `sqlite3_set_authorizer`, which would replace
    /// them. Like that call, it expires the handle's prepared statements, so
    /// each is authorized again under the new authorizer.
    pub fn setInnerAuthorizer(conn: *Conn, callback: ?Authorizer, context: ?*anyopaque) void {
        conn.inner_authorizer = callback;
        conn.inner_context = context;
        if (conn.mode == .cwal) _ = c.sqlite3_set_authorizer(conn.db, &authorize, conn);
    }

    fn isName(name: [*c]const u8, want: []const u8) bool {
        return name != null and std.ascii.eqlIgnoreCase(std.mem.span(name), want);
    }

    fn isMarker(name: [*c]const u8) bool {
        return isName(name, marker_table) or (isName(name, outcome_table) and !fault.mutated("outcome-unprotected"));
    }

    /// After openSqlite, while the gate is held: whether no other handle has
    /// the set open any more although one had at the `-alive` check.
    ///
    /// Every live handle has main's wal-index mapped (`openCoordination`). So
    /// if SQLite made that index anew just now, whoever still holds `-alive`
    /// is a dead process whose locks the system has not all released: Windows
    /// does that some time after the death, in no documented order (#304).
    /// Wait for it, within the busy timeout, instead of trusting an index
    /// rebuilt without recovery; `Busy` if the lock stays. A store's index
    /// says nothing: a live handle can have the store not attached yet, and
    /// `pinMapped` looks at what happened to a store meanwhile.
    fn aloneAfterMapping(conn: *Conn) Error!bool {
        if (conn.opened_alone or fault.mutated("no-late-alone")) return false;
        const deadline = monotonicNs() + conn.wait_ms * std.time.ns_per_ms;
        while (true) {
            if (lock(conn.alive_fd, .exclusive, .no_wait)) return true;
            // A failed conversion drops the shared lock (flock(2)). Take it
            // back: only openers holding the gate take `-alive` exclusively.
            if (!lock(conn.alive_fd, .shared, .wait)) return error.Io;
            if (!conn.main_index_new or fault.mutated("no-lingering-alive")) return false;
            if (monotonicNs() >= deadline) {
                conn.log("main's wal-index was gone, but -alive is still held", .{});
                conn.closeUnchecked();
                return error.Busy;
            }
            os.sleepUs(1000);
        }
    }

    /// Close SQLite without a checkpoint: the wal-indexes it just rebuilt may
    /// count a torn commit.
    fn closeUnchecked(conn: *Conn) void {
        _ = c.sqlite3_db_config(conn.db, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
        conn.finalizeCached();
        _ = c.sqlite3_close_v2(conn.db);
        conn.db = null;
    }

    /// Open SQLite on every member and, in CWAL mode, map its wal-index.
    fn openSqlite(conn: *Conn, options: Options) Error!void {
        const id = conn.id;
        var uri_buf: [1024]u8 = undefined;
        const main_uri = bufPrintZ(&uri_buf, "file:{s}?cwal={d}&cwm=0", .{ conn.paths[0], id }) catch return error.Io;
        var db: ?*c.sqlite3 = null;
        if (c.sqlite3_open_v2(main_uri.ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_URI, "cwal") != c.SQLITE_OK) {
            if (hooks) std.debug.print("sqlite: open {s}: {s}\n", .{ conn.paths[0], c.sqlite3_errmsg(db) });
            if (db) |d| _ = c.sqlite3_close(d);
            return error.Sqlite;
        }
        conn.db = db;
        if (!fault.mutated("index-terms-unprotected")) zova_keep_index_terms(db);
        conn.traces_statements = c.sqlite3_compileoption_used("USE_FCNTL_TRACE") != 0 and !fault.mutated("no-statement-trace");
        _ = c.sqlite3_busy_timeout(db, options.busy_timeout_ms);
        // A store that main no longer lists, or whose name another one has in
        // main's file, which a checkpoint that died left half old: that name
        // can be another store's by now (#895). As if it was attached, and
        // then detached by the refresh that ends the open, which also attaches
        // a store that main does list.
        var left = conn.unlisted();
        for (1..max_members) |i| for (1..i) |j| {
            if ((conn.present & ~left) & slotBit(i) != 0 and conn.has(j) and left & slotBit(j) == 0 and std.mem.eql(u8, conn.schemas[i], conn.schemas[j])) left |= slotBit(i);
        };
        if (fault.mutated("unlisted-attached")) left = 0;
        conn.present &= ~left;
        errdefer conn.present |= left;
        for (0..max_members) |i| {
            if (i == 0 or !conn.has(i)) continue;
            var sql_buf: [1200]u8 = undefined;
            const sql = bufPrintZ(&sql_buf, "attach 'file:{s}?cwal={d}&cwm={d}' as {s}", .{ conn.paths[i], id, i, conn.schemas[i] }) catch return error.Io;
            conn.rawExec(sql) catch |err| {
                if (err == error.Sqlite) _ = conn.missingMember(conn.paths[i], conn.schemas[i]);
                return err;
            };
        }
        for (0..max_members) |i| {
            if (!conn.has(i)) continue;
            var sql_buf: [128]u8 = undefined;
            const schema = conn.schemas[i];
            try conn.rawExec(bufPrintZ(&sql_buf, "pragma {s}.synchronous={s}", .{ schema, options.synchronous }) catch return error.Io);
            if (options.cache_pages != 0) try conn.rawExec(bufPrintZ(&sql_buf, "pragma {s}.cache_size={d}", .{ schema, options.cache_pages }) catch return error.Io);
        }
        // A CWAL handle checkpoints before a write instead (`autoCheckpoint`).
        _ = c.sqlite3_wal_autocheckpoint(db, if (options.mode == .plain) @intCast(options.autocheckpoint) else 0);
        // The post-commit observation (#360). CWAL turns SQLite's own
        // autocheckpoint off above, so the WAL hook is free; none on a set
        // without replication.
        if (conn.repl != null) _ = c.sqlite3_wal_hook(db, replWalHook, conn);
        if (options.mode == .cwal) {
            // Connection-wide: SQLite's commit and checkpoint syncs on every
            // member become F_FULLFSYNC.
            if (os.full_fsync) try conn.rawExec("pragma fullfsync=1; pragma checkpoint_fullfsync=1");
            // Every member must be in WAL mode. Switch one that is not (WAL
            // mode persists); this fails while another connection has it
            // open in another mode.
            for (0..max_members) |i| {
                if (!conn.has(i)) continue;
                var sql_buf: [64]u8 = undefined;
                const sql = bufPrintZ(&sql_buf, "pragma {s}.journal_mode=wal", .{conn.schemas[i]}) catch return error.Io;
                if (!try conn.rawIs(sql, "wal")) {
                    conn.log("member {d} is not in WAL mode", .{i});
                    return error.ProtocolViolation;
                }
            }
            // Read every member once, so each pager has its WAL open (which
            // sqlite3_snapshot_open requires) and its wal-index mapped.
            for (0..max_members) |i| {
                if (!conn.has(i)) continue;
                var sql_buf: [96]u8 = undefined;
                try conn.rawExec(bufPrintZ(&sql_buf, "select count(*) from {s}.sqlite_schema", .{conn.schemas[i]}) catch return error.Io);
                if (conn.member_db[i] == null) return error.ProtocolViolation;
                try conn.pinMapped(i);
            }
        }
        for (1..max_members) |i| {
            if (left & slotBit(i) == 0) continue;
            conn.log("member {d} not attached: main does not list it", .{i});
            // Another set's claim, by the store's record, stays that set's.
            conn.forgetMember(i, if (conn.unrecorded & slotBit(i) != 0) .release else .until_checkpoint);
            conn.unrecorded &= ~slotBit(i);
        }
    }

    /// This handle just mapped member m's wal-index: keep connections
    /// outside the protocol from writing it from now until the handle
    /// unmaps it (`pinWriteLock`), whether or not it ever writes. A dead
    /// commit's recovery would otherwise delete what they committed on top
    /// of it (#416). `Busy` if one holds the write lock past the timeout.
    ///
    /// One may have written m before, while no live handle had it mapped:
    /// see whether one did after the commit of the window open on m. Not
    /// main: every live handle maps it, and one that opens and finds itself
    /// alone runs recovery again (`aloneAfterMapping`).
    fn pinMapped(conn: *Conn, m: usize) Error!void {
        if (fault.mutated("no-map-pin")) return;
        _ = try conn.walWriteLock(m, conn.wait_ms);
        conn.foreign[m] = null;
        if (m == 0 or fault.mutated("foreign-read-ok")) return;
        var d: Data = undefined;
        _ = conn.readPage(&d);
        // Commits that wait for a shared sync are the set's own.
        if (d.win & ~appendedOnly(&d) & slotBit(m) == 0) return;
        const e = entryOfWindow(&d, m);
        if (try conn.outsideWork(m, &d.hdr[m], e.num, e.wmask) != .none) conn.foreign[m] = d.hdr[m];
    }

    /// What a connection outside the protocol did to member m after the dead
    /// or fenced commit `num` whose window saved `saved`, while no live
    /// handle had m mapped. Nothing of the set is missed or mistaken for it:
    /// this handle has m pinned, and a live commit's window is only seen by
    /// `pinMapped`, whose record ends with that window.
    const Outside = enum {
        none,
        /// Committed on top of the dead commit.
        follows,
        /// Committed over the dead commit's unpublished frames, or restarted
        /// the WAL after a checkpoint and then committed.
        replaced,
        /// Checkpointed the dead commit and emptied or restarted the WAL.
        copied,
        /// Cut off frames from before the dead commit (`WalTail.short`).
        /// SQLite does not do this: the file is damaged.
        cut,
    };

    fn outsideWork(conn: *Conn, m: usize, saved: *const [48]u8, num: u64, mask: u32) Error!Outside {
        if (try conn.walNotRestarted(m, saved)) return .none;
        const tail = try conn.memberTail(m, saved, num, mask);
        // A commit without a number (a single-member one) is not told apart
        // from another: alone, it is taken as the dead one.
        const kind: Outside = if (tail.short)
            .cut
        else if (tail.commits != 0 and !tail.own and num != 0)
            .replaced
        else if (tail.commits > 1)
            .follows
        else if (num != 0 and try conn.databaseMarker(m) == num)
            .copied
        else
            .none;
        if (kind != .none) conn.log("member {d}: outside work after commit {d}: {s}, {d} commits", .{ m, num, @tagName(kind), tail.commits });
        return kind;
    }

    /// Whether m's WAL had been restarted in the wal-index before the commit
    /// that saved `saved`, and the file is still the WAL from before that
    /// restart (#874), as after a checkpoint that could not empty it. Nobody has
    /// written the WAL since then, and its commits are in the database file.
    fn walNotRestarted(conn: *Conn, m: usize, saved: *const [48]u8) Error!bool {
        if (hdrMx(saved) != 0 or fault.mutated("old-wal-outside")) return false;
        var buf: [1100]u8 = undefined;
        const wal = memberWalPath(&buf, conn.paths[m]) catch return error.Io;
        const fd = os.open(wal, .{}) catch |err| return if (err == error.NotFound) false else error.Io;
        defer os.close(fd);
        var header: [wal_header_size]u8 = undefined;
        const got = os.pread(fd, &header, header.len, 0);
        if (got < 0) return error.Io;
        return got == header.len and std.mem.readInt(u32, header[16..20], .big) +% 1 == std.mem.readInt(u32, saved[32..36], .big);
    }

    /// Whether m's WAL file is still the one of the header `saved`.
    fn sameWal(conn: *Conn, m: usize, saved: *const [48]u8) Error!bool {
        var buf: [1100]u8 = undefined;
        const wal = memberWalPath(&buf, conn.paths[m]) catch return error.Io;
        const fd = os.open(wal, .{}) catch |err| return if (err == error.NotFound) false else error.Io;
        defer os.close(fd);
        var header: [wal_header_size]u8 = undefined;
        const got = os.pread(fd, &header, header.len, 0);
        if (got < 0) return error.Io;
        return got == header.len and std.mem.eql(u8, header[16..24], saved[32..40]);
    }

    /// The marker number in m's database file while its wal-index counts no
    /// frame, so that SQLite reads the file alone; null otherwise.
    fn databaseMarker(conn: *Conn, m: usize) Error!?u64 {
        var live: [48]u8 = undefined;
        if (!(readHeaderCopies(conn.member_db[m].?, &live) orelse false) or hdrMx(&live) != 0) return null;
        const was_internal = conn.internal;
        conn.internal = true;
        defer conn.internal = was_internal;
        var buf: [160]u8 = undefined;
        const table = bufPrintZ(&buf, "select count(*) from {s}.sqlite_schema where type = 'table' and name = '" ++ marker_table ++ "'", .{conn.schemas[m]}) catch return error.Io;
        if (try conn.queryU64(table) == 0) return null;
        return try conn.queryU64(bufPrintZ(&buf, "select txn from {s}." ++ marker_table ++ " where k = 0", .{conn.schemas[m]}) catch return error.Io);
    }

    /// The commit whose window is open on m: one in flight or dead, or a
    /// fenced one. Its `num` is 0 for a single-member commit.
    fn entryOfWindow(d: *const Data, m: usize) Entry {
        for (d.commit) |e| if (e.active != 0 and e.wmask & slotBit(m) != 0) return e;
        for (d.fenced) |e| if (e.active != 0 and e.wmask & slotBit(m) != 0) return e;
        return .{};
    }

    /// `walTail` of member m's WAL.
    fn memberTail(conn: *Conn, m: usize, saved: *const [48]u8, num: u64, mask: u32) Error!WalTail {
        var buf: [1100]u8 = undefined;
        const wal = memberWalPath(&buf, conn.paths[m]) catch return error.Io;
        const fd = os.open(wal, .{}) catch |err| return if (err == error.NotFound) .{} else error.Io;
        defer os.close(fd);
        return walTail(fd, whole_wal, saved, num, mask, null);
    }

    fn releaseGate(conn: *Conn) void {
        if (!conn.gate_held) return;
        os.unlockFile(conn.gate_fd);
        conn.gate_held = false;
    }

    const schema_names: [max_members][:0]const u8 = blk: {
        @setEvalBranchQuota(100_000);
        var names: [max_members][:0]const u8 = undefined;
        names[0] = "main";
        for (1..max_members) |i| names[i] = std.fmt.comptimePrint("m{d}", .{i});
        break :blk names;
    };

    pub fn schemaName(i: usize) [:0]const u8 {
        return schema_names[i];
    }

    /// A number above every commit marker numbered so far: the next one is
    /// this or later.
    pub fn nextTxn(conn: *const Conn) u64 {
        const page = conn.snap orelse return 1;
        return @atomicLoad(u64, &page.ctr, .seq_cst) + 1;
    }

    /// Take `-alive` exclusively if no other handle has the set open, and
    /// keep it until `releaseAlone`: openers then start again (`OpenAgain`)
    /// until it is shared, and this handle writes and checkpoints without
    /// reservations.
    /// Before that, it finishes or recovers what dead handles left (death
    /// checks and fence recovery on every member). False, with nothing
    /// changed, when another handle has the set open. Runs under the gate,
    /// because a flock(2) conversion drops the old lock first and only gate
    /// holders may take `-alive` exclusively.
    ///
    /// `Busy` while a prepared transaction holds a member.
    pub fn holdAlone(conn: *Conn) Error!bool {
        // Before the gate: this can read the set's members.
        _ = conn.releaseDecided(conn.present);
        const alone = try conn.takeAlone(false);
        if (alone) test_delay.hit("alone");
        return alone;
    }

    /// `holdAlone` over outstanding prepared transactions (#416), for a
    /// transition that writes no held member: every hold stays and every
    /// other check runs, and `gateWrite` refuses a write of a held member.
    pub fn holdAloneOverPrepares(conn: *Conn) Error!bool {
        const alone = try conn.takeAlone(true);
        if (alone) test_delay.hit("alone");
        return alone;
    }

    fn takeAlone(conn: *Conn, over_prepares: bool) Error!bool {
        if (conn.mode != .cwal) return error.ProtocolViolation;
        // An open that still has the gate keeps it.
        if (!conn.gate_held) try conn.lockPatiently(conn.gate_fd);
        defer if (!conn.gate_held) os.unlockFile(conn.gate_fd);
        if (!lock(conn.alive_fd, .exclusive, .no_wait)) {
            if (!lock(conn.alive_fd, .shared, .wait)) return error.Io;
            return false;
        }
        const exempt_was = conn.hold_exempt;
        conn.hold_exempt = exempt_was or (over_prepares and !fault.mutated("alone-prepares-refused")) or fault.mutated("alone-over-prepares");
        const acquired = conn.acquireDeclared(conn.present, conn.present);
        conn.hold_exempt = exempt_was;
        acquired catch |err| {
            if (!conn.keeps_alive) _ = lock(conn.alive_fd, .shared, .wait);
            return err;
        };
        conn.releaseAll();
        conn.alone_held = true;
        return true;
    }

    /// Share `-alive` again after `holdAlone`, unless this is a relocation's
    /// handle.
    pub fn releaseAlone(conn: *Conn) Error!void {
        conn.alone_held = false;
        if (conn.keeps_alive) return;
        if (!lock(conn.gate_fd, .exclusive, .wait)) return error.Io;
        defer os.unlockFile(conn.gate_fd);
        if (!lock(conn.alive_fd, .shared, .wait)) return error.Io;
    }

    /// The commit that removes the lost stores is durable: checkpoints and
    /// the close are those of any other handle again.
    pub fn lostRemoved(conn: *Conn) void {
        conn.lost_pending = false;
    }

    /// Run `sql` with the authorizer's marker-table checks suspended, for a
    /// caller that maintains the marker tables itself (disabling CWAL).
    pub fn execInternal(conn: *Conn, sql: [:0]const u8) Error!void {
        const was_internal = conn.internal;
        conn.internal = true;
        defer conn.internal = was_internal;
        try conn.exec(sql);
    }

    /// `close` for a handle that holds the set alone (`holdAlone`) and has more
    /// to change in its files. No other handle opens the set until the caller
    /// closes the file that this returns, or its process ends.
    pub fn closeAlone(conn: *Conn) c_int {
        var alive: c_int = -1;
        conn.alone_held = false;
        conn.alive_to = &alive;
        conn.close();
        return alive;
    }

    pub fn close(conn: *Conn) void {
        if (queue_waiter == conn) queue_waiter = null;
        if (conn.lost_pending) test_delay.hit("lost-closing");
        conn.undoBeforeClose();
        // `opened_alone` lets ioLock grant SQLite's EXCLUSIVE lock under the
        // gate while the open runs. A close retakes the gate: its checkpoint
        // is allowed only through `alone_held` below, which refuses it while
        // a window is open or a member is fenced (a torn commit must never
        // reach a database file).
        if (!fault.mutated("close-ignores-fence")) conn.opened_alone = false;
        // Unmap the wal-indexes and leave `-alive` under the gate (see
        // openCoordination). An open that did not get the gate has neither.
        if (conn.alive_fd >= 0 and !conn.gate_held and !fault.mutated("no-open-gate")) conn.gate_held = lock(conn.gate_fd, .exclusive, .wait);
        // The last handle to close checkpoints on close (SQLite's EXCLUSIVE
        // lock, see ioLock) if no commit is unfinished. A failed conversion
        // drops the shared `-alive` lock, which a closer under the gate may.
        const pending = conn.lost_pending and !fault.mutated("lost-checkpointed");
        if (pending) conn.alone_held = false;
        if (!pending and conn.mode == .cwal and conn.gate_held and conn.snap != null and conn.db != null and lock(conn.alive_fd, .exclusive, .no_wait)) {
            const masks = conn.pageMasks();
            if (masks.win | masks.fence == 0) conn.alone_held = true;
        }
        // The stores to record below: the set's, not those this handle had.
        var closing: Closing = .{};
        defer closing.listing.deinit();
        const known = conn.alone_held and conn.closingStores(&closing);
        // SQLite rolls back an open transaction here, which may run the
        // rollback hook: the page and the lock file stay until it is done.
        conn.finalizeCached();
        if (conn.alone_held) conn.replCloseRule();
        // A handle that only reads changes no file, also when it closes last:
        // the next writer that does copies the WALs (#938). Empty ones go.
        if (conn.role == .reader and conn.anyWalFrames() and !fault.mutated("reader-checkpoints")) if (conn.db) |db| {
            _ = c.sqlite3_db_config(db, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
        };
        if (conn.db) |db| _ = c.sqlite3_close_v2(db);
        conn.db = null;
        if (conn.repl) |r| r.close();
        conn.repl = null;
        // Lost stores were not removed: this handle has the set alone, and
        // committed nothing.
        if (pending and conn.began_clean and !conn.recovery_cut and !fault.mutated("lost-clean-lost")) if (conn.snap) |page| {
            if (conn.asRecorded(&page.stamps)) @atomicStore(u32, &page.clean, closed_cleanly, .seq_cst);
        };
        // The last handle closed with every commit finished: the next
        // opener that is alone may skip reading the markers if no member
        // file changed since (`recover`).
        if (conn.alone_held) if (conn.snap) |page| {
            // Otherwise the next open asks `live`, as after a death.
            if (known and conn.stampMembers(page, &closing)) @atomicStore(u32, &page.clean, closed_cleanly, .seq_cst);
            if (hooks) snap_model.written(conn.snap_fd, page);
        };
        if (conn.snap) |page| {
            os.unmap(@ptrCast(@alignCast(page)), snap_page_size);
            if (hooks) snap_model.closed(conn.paths[0]);
        }
        conn.snap = null;
        if (conn.alive_to) |to| std.mem.swap(c_int, to, &conn.alive_fd);
        // Closing the lock file releases this handle's writer slot and
        // reservations.
        for ([_]*c_int{ &conn.lock_fd, &conn.snap_fd, &conn.alive_fd }) |fd| {
            if (fd.* >= 0) os.close(fd.*);
            fd.* = -1;
        }
        conn.releaseGate();
        if (conn.gate_fd >= 0) os.close(conn.gate_fd);
        conn.gate_fd = -1;
        // Give up the members last: until here this handle had them open.
        // A close that could not checkpoint main gives up retained members
        // too, as a crash would (#295 section 9.3).
        for (&conn.own_fd, &conn.claimed_fd) |*fd, *claimed| {
            for ([_]*c_int{ fd, claimed }) |each| {
                if (each.* >= 0) os.close(each.*);
                each.* = -1;
            }
        }
        for (conn.retained.items) |kept| os.close(kept.fd);
        conn.retained.deinit(allocator);
        if (conn.id != 0) {
            @atomicStore(u64, &registry_set[conn.id], 0, .seq_cst);
            @atomicStore(?*Conn, &registry[conn.id], null, .seq_cst);
        }
        conn.freeMembers();
    }

    // -----------------------------------------------------------------
    // Replication (#360): the hooks into `repl_source.Source`.
    // -----------------------------------------------------------------

    /// Member m's live WAL from its wal-index header; null if the header is
    /// not mapped or not valid. While a commit window is open on m (another
    /// handle's commit, between its phase one and the close of its
    /// windows), the window's frames are not published yet: a failed or
    /// fenced commit takes them back. So report the window's saved header,
    /// as a cut does (`takeCut`), or a window whose commit restarted the
    /// WAL as the database file alone (#399, X1). Otherwise an open during
    /// the window raises `seen` past what is published: phantom copy lag,
    /// refused checkpoints and, under a copy-lag limit, an invalidation.
    /// The mutation "repl-live-raw" reads the live header.
    fn replLive(conn: *Conn, m: usize) ?repl_source.Live {
        const f = conn.member_db[m] orelse return null;
        const p = conn.snap orelse return liveOf(f);
        if (fault.mutated("repl-live-raw")) return liveOf(f);
        while (true) {
            const s1 = conn.evenSeq();
            const d: *volatile Data = &p.data[@atomicLoad(u64, &p.cur, .seq_cst) & 1];
            const windowed = d.win & slotBit(m) != 0;
            var saved: [48]u8 = undefined;
            if (windowed) for (&saved, 0..) |*byte, i| {
                byte.* = d.hdr[m][i];
            };
            var out = liveOf(f) orelse return null;
            if (windowed) out.mx = if (std.mem.eql(u8, saved[32..40], &out.salts)) hdrMx(&saved) else 0;
            if (@atomicRmw(u64, &p.seq, .Add, 0, .seq_cst) == s1) return out;
            conn.stats.seq_retries += 1;
        }
    }

    /// A reader of member m's WAL file through SQLite's own file object
    /// for it (`SQLITE_FCNTL_JOURNAL_POINTER`), so the copy needs no WAL
    /// path and passes through this VFS (power-loss model included).
    fn replWal(conn: *Conn, m: usize) ?repl_source.WalReader {
        const db = conn.db orelse return null;
        var file: ?*c.sqlite3_file = null;
        if (c.sqlite3_file_control(db, conn.schemas[m].ptr, c.SQLITE_FCNTL_JOURNAL_POINTER, @ptrCast(&file)) != c.SQLITE_OK) return null;
        const wal = file orelse return null;
        if (wal.pMethods == null) return null;
        return .{ .ctx = wal, .read = replWalRead };
    }

    fn replWalRead(ctx: *anyopaque, buf: []u8, offset: u64) bool {
        const file: *c.sqlite3_file = @ptrCast(@alignCast(ctx));
        return file.pMethods.*.xRead.?(file, buf.ptr, @intCast(buf.len), @intCast(offset)) == c.SQLITE_OK;
    }

    /// The last close checkpoints and deletes every WAL without the
    /// gate's lock (#360 G1): it may only once every frame is copied. Copy
    /// first; a member that cannot be copied keeps its WAL.
    fn replCloseRule(conn: *Conn) void {
        const r = conn.repl orelse return;
        const db = conn.db orelse return;
        var keep = false;
        for (0..max_members) |m| {
            if (!conn.has(m)) continue;
            const live = conn.replLive(m) orelse {
                keep = true;
                continue;
            };
            const wal = conn.replWal(m) orelse {
                keep = true;
                continue;
            };
            if (!r.closeAllows(m, live, wal)) keep = true;
        }
        if (keep) _ = c.sqlite3_db_config(db, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    }

    /// SQLite's WAL hook, after each commit, once per member that got
    /// frames: the post-commit observation (#360).
    fn replWalHook(arg: ?*anyopaque, _: ?*c.sqlite3, schema: [*c]const u8, _: c_int) callconv(.c) c_int {
        const conn: *Conn = @ptrCast(@alignCast(arg.?));
        const r = conn.repl orelse return c.SQLITE_OK;
        const name = std.mem.span(schema);
        for (0..max_members) |m| {
            if (!conn.has(m) or !std.mem.eql(u8, conn.schemas[m], name)) continue;
            if (conn.replLive(m)) |live| r.postCommit(m, live);
            break;
        }
        // The producer's wake-up (#362). The hook runs after the whole
        // commit has published, so a cut it wakes sees the commit, and
        // after a prepare's phase two, so it sees the prepare's hold
        // (#411, pinned by the test point).
        test_delay.hit("repl-wal-hook");
        repl_source.notifyCommit(r.shared);
        return c.SQLITE_OK;
    }

    /// Start the source history of every member that has none: its stream
    /// begins at its live WAL's committed end (enabling checkpoints main
    /// first, #359). Needs the set's `-repl` state (`Options.replication`
    /// and an existing state file).
    pub fn replStart(conn: *Conn) Error!void {
        const r = conn.repl orelse return error.ProtocolViolation;
        _ = r.lock(true) catch return error.Io;
        defer r.unlock();
        var starts: [max_members]?repl_source.Source.Start = @splat(null);
        for (0..max_members) |m| {
            // A bind's candidate starts at the first cut after its
            // activation (#575).
            if (!conn.replicates(m) or r.member(m).status != .absent) continue;
            const page_size = try conn.pageSize(m);
            const live = conn.replLive(m) orelse repl_source.Live{ .salts = @splat(0), .mx = 0, .page_size = page_size };
            starts[m] = .{ .live = live, .page_size = page_size };
        }
        r.startMembers(&starts) catch return error.Io;
    }

    /// Discontinuity detection at a writer's open (F10,
    /// `Source.checkOpen`): a discontinuity is recorded, not returned.
    /// The open holds no reservation, so the live headers are read under
    /// the history lock (`checkOpen` nests it), where no WAL restarts (the
    /// gate takes the lock). A header read before it may be a generation
    /// behind the state another handle has moved on since: a false
    /// discontinuity.
    fn replCheckOpen(conn: *Conn) Error!void {
        const r = conn.repl orelse return;
        test_delay.hit("repl-check-open");
        _ = r.lock(true) catch return error.Io;
        defer r.unlock();
        var lives: [max_members]?repl_source.Live = @splat(null);
        var wals: [max_members]?repl_source.WalReader = @splat(null);
        for (0..max_members) |m| {
            if (!conn.has(m) or conn.pending & slotBit(m) != 0) continue;
            lives[m] = conn.replLive(m);
            wals[m] = conn.replWal(m);
        }
        r.checkOpen(&lives, &wals) catch return error.Io;
    }

    /// Compare the node's current history id with the source history's
    /// (F10, #402): a mismatch means the history changed outside the node
    /// state (a re-mint stopped between its steps), and is recorded as a
    /// discontinuity at slot 0 unless the history is invalidated already.
    pub fn replCheckIdentity(conn: *Conn, current_history_id: [16]u8) ReplError!void {
        const r = conn.repl orelse return;
        _ = try r.lock(true);
        defer r.unlock();
        if (std.mem.eql(u8, &r.state.history_id, &current_history_id)) return;
        try r.invalidate(.discontinuity, 0);
    }

    /// Record a discontinuity at slot 0 unless the history is invalidated
    /// already: main's `history_id` is neither the node's current history
    /// nor its unadopted base (#402 invariant H), so main changed outside
    /// this history.
    pub fn replInvalidateDiscontinuity(conn: *Conn) ReplError!void {
        const r = conn.repl orelse return;
        _ = try r.lock(true);
        defer r.unlock();
        try r.invalidate(.discontinuity, 0);
    }

    /// Record a discontinuity at the slot of a store that the set loses
    /// (#630), unless the history is invalidated already.
    pub fn replInterrupt(conn: *Conn, slot: usize) Error!void {
        const r = conn.repl orelse return;
        _ = r.lock(true) catch return error.Io;
        defer r.unlock();
        r.invalidate(.discontinuity, slot) catch return error.Io;
    }

    /// Give up the source history unless it is invalidated already
    /// (`remintHistory`'s first step): reason `manual`.
    pub fn replInvalidateManual(conn: *Conn) ReplError!void {
        const r = conn.repl orelse return error.ProtocolViolation;
        _ = try r.lock(true);
        defer r.unlock();
        try r.invalidate(.manual, 0);
    }

    /// Start a new source history named `history_id` (re-mint, F10): a
    /// new state, and the old history's segments removed. The caller holds
    /// the set alone, wrote `history_id` to the node state as the current
    /// history, and starts every member's stream next (`replStart`; a
    /// writer's open does if the caller stops first).
    pub fn replRestart(conn: *Conn, history_id: [16]u8) ReplError!void {
        const r = conn.repl orelse return error.ProtocolViolation;
        {
            _ = try r.lock(true);
            defer r.unlock();
            try r.restart(history_id);
        }
        protect.removeSegments(r.dir) catch return error.Io;
    }

    /// Whether the source history was enabled or re-minted and its streams
    /// not started yet (`Source.unstarted`).
    pub fn replUnstarted(conn: *Conn) Error!bool {
        const r = conn.repl orelse return false;
        return r.unstarted() catch error.Io;
    }

    /// Whether the source history is invalidated.
    pub fn replInvalidated(conn: *Conn) Error!bool {
        const r = conn.repl orelse return false;
        _ = r.lock(true) catch return error.Io;
        defer r.unlock();
        return r.state.invalidation != null;
    }

    /// A reader of member m's database file through SQLite's own file
    /// object for it; a read past the file's end gives zeros, as SQLite
    /// reads it.
    fn replDb(conn: *Conn, m: usize) ?repl_source.WalReader {
        const db = conn.db orelse return null;
        var file: ?*c.sqlite3_file = null;
        if (c.sqlite3_file_control(db, conn.schemas[m].ptr, c.SQLITE_FCNTL_FILE_POINTER, @ptrCast(&file)) != c.SQLITE_OK) return null;
        const f = file orelse return null;
        if (f.pMethods == null) return null;
        return .{ .ctx = f, .read = replDbRead };
    }

    fn replDbRead(ctx: *anyopaque, buf: []u8, offset: u64) bool {
        const file: *c.sqlite3_file = @ptrCast(@alignCast(ctx));
        const rc = file.pMethods.*.xRead.?(file, buf.ptr, @intCast(buf.len), @intCast(offset));
        return rc == c.SQLITE_OK or rc == c.SQLITE_IOERR_SHORT_READ;
    }

    /// Member m's page count in the open read transaction.
    fn pageCount(conn: *Conn, m: usize) Error!u32 {
        var buf: [96]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&buf, "pragma \"{s}\".page_count", .{conn.schemas[m]}, 0) catch return error.Io;
        conn.internal = true;
        defer conn.internal = false;
        var stmt: ?*c.sqlite3_stmt = null;
        if (zova_prepare(conn.db, sql.ptr, -1, 0, &stmt, null) != c.SQLITE_OK) return error.Io;
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Io;
        return std.math.cast(u32, c.sqlite3_column_int64(stmt, 0)) orelse error.Io;
    }

    pub const ReplError = Error || repl_source.Error;

    /// Take the next cut of the source history and make its envelope
    /// durable (#360 part 2): under the history's state lock, a read
    /// transaction at a cut with every member's header, each member copied
    /// to its header there, then `repl_history.cut`. Autocommit only.
    /// Returns the envelope's k.
    pub fn replCut(conn: *Conn) ReplError!u64 {
        const r = conn.repl orelse return error.ProtocolViolation;
        if (conn.mode != .cwal or conn.txn != .none or c.sqlite3_get_autocommit(conn.db) == 0) return error.ProtocolViolation;
        _ = try r.lock(true);
        defer r.unlock();
        var members: [max_members]?repl_history.Member = @splat(null);
        const k = try conn.replCutOpen(r, &members, null);
        conn.rollbackOpen();
        return k;
    }

    /// Under the history lock: begin the cut's read transaction (one
    /// snapshot of every member), collect `members` at it and take cut k.
    /// On success the read transaction stays open for the caller to end
    /// (`rollbackOpen`); on an error it is rolled back.
    fn replCutOpen(conn: *Conn, r: *repl_source.Source, members: *[max_members]?repl_history.Member, standby_name: ?[]const u8) ReplError!u64 {
        // Announce cut k before its snapshot (#411): a hold installed or
        // released after this is in the snapshot of cut k + 1 and later,
        // which its token names. Cuts are numbered under the history lock
        // the caller holds.
        const k = r.state.durable_k + 1;
        const late = fault.mutated("cut-announce-after-snap");
        if (!late) conn.announceCut(k);
        test_delay.hit("cut-announced");
        conn.full_cut = true;
        const begun = conn.beginRead(0);
        conn.full_cut = false;
        try begun;
        errdefer conn.rollbackOpen();
        test_delay.hit("cut-snapped");
        if (late) conn.announceCut(k);
        var starts: [max_members]?repl_source.Source.Start = @splat(null);
        var starting = false;
        const extendable = r.extendable();
        for (0..max_members) |m| {
            if (!conn.has(m) or conn.pending & slotBit(m) != 0) continue;
            const h = &conn.cut[m];
            const psz = std.mem.readInt(u16, h[14..16], native_endian);
            members[m] = .{
                .live = .{ .salts = h[32..40].*, .mx = hdrMx(h), .page_size = if (psz == 1) 65536 else psz },
                .db_pages = try conn.pageCount(m),
                .wal = conn.replWal(m) orelse return error.Io,
                .db = conn.replDb(m) orelse return error.Io,
            };
            // A store bound since the history began (#575): its stream
            // starts here, at this cut's header, so the cut's entry is a
            // bootstrap of every page at the cut, the bind's commit
            // included (no envelope has the slot yet).
            // The page size is the file's: a WAL with no frame has none
            // in its header.
            if (extendable and r.state.members[m].status == .absent and !fault.mutated("cut-skips-new-member")) {
                starts[m] = .{ .live = members[m].?.live, .page_size = try conn.pageSize(m) };
                starting = true;
            }
        }
        if (starting) {
            r.startMembers(&starts) catch return error.Io;
            repl_state.crashPoint("repl-cut-started");
        }
        if (fault.mutated("cut-skips-new-member")) for (0..max_members) |m| {
            if (members[m] != null and r.state.members[m].status == .absent) members[m] = null;
        };
        var records: CutRecords = .{};
        defer records.deinit();
        try conn.cutRecords(r, &records);
        const cut_k = try repl_history.cut(r, members, standby_name, records.open[0..records.open_count], records.list.items);
        repl_state.crashPoint("repl-cut-before-retired");
        conn.deleteRetired(r);
        return cut_k;
    }

    fn announceCut(conn: *Conn, k: u64) void {
        conn.pageLock();
        defer conn.pageUnlock();
        repl_source.atomicMax(&conn.snap.?.repl.cut_k, k);
    }

    /// A cut's open set and records (#411), with the sidecars whose images
    /// the `prepared` records borrow.
    const CutRecords = struct {
        open: [max_holds]Xid = undefined,
        open_count: usize = 0,
        list: std.ArrayList(repl_history.Record) = .empty,
        arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator),
        sidecars: [max_holds]?Sidecar = @splat(null),

        fn deinit(cr: *CutRecords) void {
            for (&cr.sidecars) |*sc| if (sc.*) |*each| each.deinit();
            cr.list.deinit(std.heap.c_allocator);
            cr.arena.deinit();
        }
    };

    /// The cut's open set O_k, the xids of the holds in state 2 in its
    /// snapshot, and its records against the open set at `durable_k`
    /// (decisions 7.5 point 3): `prepared` for O_k - O_(k-1), with the
    /// images of the live sidecar or else the retired one; `resolved` for
    /// O_(k-1) - O_k, with the outcome the cut's pages hold. Ascending by
    /// xid. In the cut's read transaction, under the history lock.
    fn cutRecords(conn: *Conn, r: *repl_source.Source, out: *CutRecords) ReplError!void {
        const gpa = std.heap.c_allocator;
        for (conn.cut_holds) |h| {
            if (h.state != 2) continue;
            out.open[out.open_count] = h.xid;
            out.open_count += 1;
        }
        const now = out.open[0..out.open_count];
        std.mem.sort(Xid, now, {}, xidLess);
        const prev = r.state.openSet();
        var i: usize = 0;
        var j: usize = 0;
        while (i < now.len or j < prev.len) {
            const order: std.math.Order = if (i == now.len) .gt else if (j == prev.len) .lt else std.mem.order(u8, &now[i], &prev[j]);
            switch (order) {
                .eq => {
                    i += 1;
                    j += 1;
                },
                .lt => {
                    const record = try conn.preparedRecord(&now[i], out, i);
                    out.list.append(gpa, .{ .prepared = record }) catch return error.Io;
                    i += 1;
                },
                .gt => {
                    out.list.append(gpa, .{ .resolved = .{ .xid = prev[j], .outcome = conn.cutOutcome(&prev[j]) } }) catch return error.Io;
                    j += 1;
                },
            }
        }
    }

    fn xidLess(_: void, a: Xid, b: Xid) bool {
        return std.mem.order(u8, &a, &b) == .lt;
    }

    /// The `prepared` record of `xid` from its sidecar: the live one, else
    /// the retired one (#411; the content of both is the same, written
    /// once). The hold in the cut's snapshot was in state 2, so the sidecar
    /// was durable; the history lock keeps the retired one from deletion
    /// (`deleteRetired`).
    fn preparedRecord(conn: *Conn, xid: *const Xid, out: *CutRecords, at: usize) ReplError!repl_history.Prepared {
        const a = out.arena.allocator();
        var buf: [1100]u8 = undefined;
        const live = try sidecarPath(&buf, conn.paths[0], xid, false);
        // Only a live one that is gone has been retired.
        const sc_found = try readSidecarAt(live, xid) orelse blk: {
            const retired = try retiredSidecarPath(&buf, conn.paths[0], xid);
            break :blk try readSidecarAt(retired, xid);
        };
        out.sidecars[at] = sc_found orelse {
            conn.log("cut: prepared {x} has no sidecar", .{xid});
            return error.Io;
        };
        const sc = &out.sidecars[at].?;
        try conn.checkCutStores(sc);
        const members = a.alloc(repl_history.PreparedMember, sc.nmembers) catch return error.Io;
        for (sc.members[0..sc.nmembers], members) |sm, *pm| {
            const pages = a.alloc(repl_history.Page, sm.npages) catch return error.Io;
            var off = sm.offset;
            for (pages) |*pg| {
                pg.* = .{ .pgno = std.mem.readInt(u32, sc.bytes[off..][0..4], .little), .image = sc.bytes[off + 4 ..][0..sm.page_size] };
                off += 4 + sm.page_size;
            }
            pm.* = .{
                .slot = sm.slot,
                .page_size = sm.page_size,
                .ntrunc = sm.ntrunc,
                .store = sm.store,
                .base = .{ .pages = sm.base.pages, .trunk = sm.base.trunk, .free = sm.base.free, .cookie = sm.base.cookie, .hash = sm.base.hash },
                .pages = pages,
            };
        }
        return .{ .xid = xid.*, .number = sc.num, .wmask = sc.wmask, .rmask = sc.rmask, .members = members };
    }

    /// A prepare enters the history only with the identities its stores
    /// have in it (#416). One made before the history, or before this very
    /// cut started the stream of a store it names (#936), is `Untranslated`.
    /// One of other stores is a discontinuity.
    fn checkCutStores(conn: *Conn, sc: *const Sidecar) ReplError!void {
        if (fault.mutated("reenable-cut-untranslated")) return;
        switch (try conn.sidecarStores(sc)) {
            .current => {},
            .original => return error.Untranslated,
            .other => {
                try conn.replInvalidateDiscontinuity();
                return error.ReplicationHistoryDiscontinuity;
            },
        }
    }

    /// `xid`'s outcome in the cut's pages, for its `resolved` record:
    /// informational (the outcome row is authoritative), so a read that
    /// fails reports `unknown`. The open set does not say what the
    /// transaction wrote, so a record in any file counts.
    fn cutOutcome(conn: *Conn, xid: *const Xid) repl_history.RecordOutcome {
        for (0..max_members) |m| {
            if (!conn.has(m) or conn.pending & slotBit(m) != 0) continue;
            const o = conn.outcomeOn(m, xid) catch return .unknown;
            switch (o) {
                .committed => return .committed,
                .aborted => return .aborted,
                else => {},
            }
        }
        return .unknown;
    }

    /// A member of the cut `replExport` exports: its slot, its schema on
    /// this connection, and its page size and page count at the cut.
    pub const ExportMember = struct { slot: u8, schema: [:0]const u8, page_size: u32, db_pages: u32 };

    /// Take the history's next cut k as `replCut` does, release the
    /// history lock once envelope k is durable, and then, in the SAME read
    /// transaction, call `context.copy(conn.db, history_id, k, members)`
    /// (#363, the bootstrap export): every member reads exactly as at cut
    /// k, while other handles may cut k+1 and later. `history_id` is read
    /// under the lock. The read transaction ends when `copy` returns or
    /// fails. Preconditions as `replCut`; `copy` runs no SQL on this
    /// connection. `standby_name`: a standby name the cut's state store
    /// registers at k for retention (#364). Returns k.
    ///
    /// Then (#414, decisions 7.5 point 3) `context.prepared(history_id, k,
    /// records)` with a `prepared` record for every transaction in O_k, the
    /// open set the cut stored, ascending by xid, its images read from the
    /// live sidecar or else the retired one. The export pins a floor of k
    /// under the history lock before it takes the cut (`pinExport`), so no
    /// cut deletes a retired sidecar the export still reads
    /// (`deleteRetired`), and releases it when it returns or fails. The
    /// images are read without the history lock. `Busy` while
    /// `repl_source.max_export_pins` exports run.
    pub fn replExport(conn: *Conn, context: anytype, standby_name: ?[]const u8) !u64 {
        const r = conn.repl orelse return error.ProtocolViolation;
        if (conn.mode != .cwal or conn.txn != .none or c.sqlite3_get_autocommit(conn.db) == 0) return error.ProtocolViolation;
        _ = try r.lock(true);
        var locked = true;
        defer if (locked) r.unlock();
        // Test mutation: pin after the cut, once the lock is released.
        const pin_late = fault.mutated("export-pin-late");
        var pin: ?ExportPin = null;
        defer if (pin) |p| conn.unpinExport(r, p);
        if (!pin_late) pin = try conn.pinExport(r, r.state.durable_k + 1);
        var members: [max_members]?repl_history.Member = @splat(null);
        const k = try conn.replCutOpen(r, &members, standby_name);
        defer conn.rollbackOpen();
        const history_id = r.state.history_id;
        // O_k, as the cut stored it.
        var open_set: [max_holds]Xid = undefined;
        var open_count: usize = 0;
        if (!fault.mutated("export-no-open-set")) {
            const stored = r.state.openSet();
            @memcpy(open_set[0..stored.len], stored);
            open_count = stored.len;
        }
        // The page size the cut wrote (its archive's): an empty WAL's
        // wal-index header carries none.
        var list: [max_members]ExportMember = undefined;
        var n: usize = 0;
        for (members, 0..) |maybe, m| {
            const member = maybe orelse continue;
            list[n] = .{ .slot = @intCast(m), .schema = conn.schemas[m], .page_size = try r.archivePageSize(m), .db_pages = member.db_pages };
            n += 1;
        }
        r.unlock();
        locked = false;
        test_delay.hit("export-cut-unlocked");
        if (pin_late) {
            _ = try r.lock(true);
            defer r.unlock();
            pin = try conn.pinExport(r, k);
        }

        try context.copy(conn.db, history_id, k, list[0..n]);

        test_delay.hit("export-before-images");
        var records: CutRecords = .{};
        defer records.deinit();
        for (open_set[0..open_count], 0..) |*xid, i| {
            const record = try conn.preparedRecord(xid, &records, i);
            records.list.append(std.heap.c_allocator, .{ .prepared = record }) catch return error.Io;
        }
        try context.prepared(history_id, k, records.list.items);
        return k;
    }

    /// A bootstrap export's pin (#414): slot `slot` of
    /// `repl_source.Shared.export_pins`, owned through the OFD lock that
    /// `fd` holds on its byte of the producer lease file.
    pub const ExportPin = struct { fd: c_int, slot: u8 };

    fn leasePath(buf: []u8, r: *repl_source.Source) Error![:0]u8 {
        return std.fmt.bufPrintSentinel(buf, "{s}/" ++ repl_source.producer_lease_name, .{r.dir}, 0) catch error.Io;
    }

    /// Under the history lock: take a free pin slot, one whose byte no
    /// open file description holds (a slot a dead export left is free),
    /// and publish `floor` in it. `Busy` when every slot is held.
    fn pinExport(conn: *Conn, r: *repl_source.Source, floor: u64) ReplError!ExportPin {
        _ = conn;
        std.debug.assert(r.depth > 0 and floor != 0);
        var buf: [max_path_bytes]u8 = undefined;
        const fd = os.open(try leasePath(&buf, r), .{ .access = .read_write, .create = true }) catch return error.Io;
        for (0..repl_source.max_export_pins) |i| {
            // Test mutation: take slot 0 without its lock.
            if (fault.mutated("export-pin-slot-shared")) {
                @atomicStore(u64, &r.shared.export_pins[0], floor, .seq_cst);
                return .{ .fd = fd, .slot = 0 };
            }
            if (!ofd.tryLock(fd, repl_source.exportPinByte(i), .exclusive)) continue;
            @atomicStore(u64, &r.shared.export_pins[i], floor, .seq_cst);
            return .{ .fd = fd, .slot = @intCast(i) };
        }
        os.close(fd);
        return error.Busy;
    }

    /// Release `pin`: zero its floor, then drop its byte (closing the
    /// descriptor), so no later owner's floor is zeroed. Needs no lock.
    fn unpinExport(conn: *Conn, r: *repl_source.Source, pin: ExportPin) void {
        _ = conn;
        // Test mutation: a pin never released.
        if (fault.mutated("export-pin-kept")) return;
        @atomicStore(u64, &r.shared.export_pins[pin.slot], 0, .seq_cst);
        os.close(pin.fd);
    }

    /// Whether a bootstrap export is copying (#575: a bind waits for it).
    pub fn replExportRunning(conn: *Conn) ReplError!bool {
        const r = conn.repl orelse return false;
        _ = try r.lock(true);
        defer r.unlock();
        return conn.exportPinned(r);
    }

    /// Whether slot s still has a stream in the history (#594): a store
    /// unbound since the last durable cut. Its slot takes no new store
    /// until a durable envelope omits it.
    pub fn replSlotStreaming(conn: *Conn, s: usize) ReplError!bool {
        const r = conn.repl orelse return false;
        _ = try r.lock(true);
        defer r.unlock();
        if (fault.mutated("rebind-before-cut")) return false;
        return r.state.members[s].status != .absent;
    }

    /// Under the history lock: whether a live export holds a pin. A slot
    /// with a floor whose byte no open file description holds belongs to
    /// an export that died: its floor is zeroed. A failed query counts as
    /// a live pin.
    fn exportPinned(conn: *Conn, r: *repl_source.Source) bool {
        _ = conn;
        std.debug.assert(r.depth > 0);
        var buf: [max_path_bytes]u8 = undefined;
        var fd: c_int = -1;
        defer if (fd >= 0) {
            os.close(fd);
        };
        for (0..repl_source.max_export_pins) |i| {
            if (@atomicLoad(u64, &r.shared.export_pins[i], .seq_cst) == 0) continue;
            if (fd < 0) {
                const path = leasePath(&buf, r) catch return true;
                fd = os.open(path, .{}) catch return true;
            }
            // A fresh description: this handle's own export counts as held.
            if (ofd.heldElsewhere(fd, repl_source.exportPinByte(i))) return true;
            // Test mutation: a dead export's pin is never reclaimed.
            if (fault.mutated("export-pin-no-reclaim")) return true;
            @atomicStore(u64, &r.shared.export_pins[i], 0, .seq_cst);
        }
        return false;
    }

    /// Envelope k of the source history, in `allocator`'s memory.
    pub fn replReadEnvelope(conn: *Conn, a: std.mem.Allocator, history_id: [16]u8, k: u64) ReplError![]u8 {
        const r = conn.repl orelse return error.ProtocolViolation;
        return repl_history.readEnvelope(r, a, history_id, k);
    }

    /// The source history's id and last durable envelope.
    pub fn replPosition(conn: *Conn) ReplError!repl_history.Position {
        const r = conn.repl orelse return error.ProtocolViolation;
        return repl_history.position(r);
    }

    /// The source history's status (#361); null on a set without one.
    pub fn replStatus(conn: *Conn) Error!?repl_source.Source.Status {
        const r = conn.repl orelse return null;
        var lives: [max_members]?repl_source.Live = @splat(null);
        for (0..max_members) |m| {
            if (conn.has(m)) lives[m] = conn.replLive(m);
        }
        return r.status(&lives) catch error.Io;
    }

    /// Whether the producer owes a cut that no WAL frame asks for (#411):
    /// the holds in state 2 now differ from the open set at `durable_k`
    /// (a prepare or a release changed it), or a prepare's or a
    /// resolution's token names a cut past `durable_k`.
    pub fn replCutOwed(conn: *Conn) ReplError!bool {
        const r = conn.repl orelse return false;
        _ = try r.lock(true);
        defer r.unlock();
        return conn.cutOwed(r);
    }

    /// `replCutOwed` under the history lock.
    fn cutOwed(conn: *Conn, r: *repl_source.Source) bool {
        if (r.tokenOwed() and !fault.mutated("token-ignores-want")) return true;
        if (fault.mutated("producer-ignores-holds")) return false;
        var now: [max_holds]Xid = undefined;
        var n: usize = 0;
        for (conn.holdsNow()) |h| {
            if (h.state != 2) continue;
            now[n] = h.xid;
            n += 1;
        }
        std.mem.sort(Xid, now[0..n], {}, xidLess);
        const prev = r.state.openSet();
        if (prev.len != n) return true;
        for (prev, now[0..n]) |a, b| if (!std.mem.eql(u8, &a, &b)) return true;
        return false;
    }

    /// Whether member m takes part in the history's cuts.
    fn replicates(conn: *const Conn, m: usize) bool {
        return conn.has(m) and conn.pending & slotBit(m) == 0;
    }

    /// The cut a commit token names (#364): `repl_history.tokenPosition`
    /// with this handle's view of every member's live WAL, and the cut the
    /// producer owes for a prepare or a resolution (#418).
    pub fn replToken(conn: *Conn) ReplError!repl_history.Position {
        const r = conn.repl orelse return error.ProtocolViolation;
        const lives = conn.tokenLives() orelse return error.Busy;
        _ = try r.lock(true);
        defer r.unlock();
        return repl_history.tokenPosition(r, &lives, conn.tokenCutOwed(r));
    }

    /// Every member's live WAL, for a token. A header that another handle is
    /// writing reads as unknown for an instant, and that member may have
    /// commits to cut: wait it out. Null if one stays unknown (its writer
    /// stopped or died there): a token without it could miss a commit.
    fn tokenLives(conn: *Conn) ?[max_members]?repl_source.Live {
        var lives: [max_members]?repl_source.Live = @splat(null);
        for (0..max_members) |m| {
            if (!conn.has(m)) continue;
            lives[m] = conn.replLive(m);
            if (!conn.replicates(m) or fault.mutated("token-live-unknown-ok")) continue;
            var waited_ms: u32 = 0;
            while (lives[m] == null) : (waited_ms += 1) {
                if (waited_ms == 100) return null;
                os.sleepUs(1000);
                lives[m] = conn.replLive(m);
            }
        }
        return lives;
    }

    fn tokenCutOwed(conn: *Conn, r: *repl_source.Source) bool {
        return !fault.mutated("token-ignores-owed") and conn.cutOwed(r);
    }

    /// The token of `xid`'s resolution after its outcome was found recorded
    /// (#418): the cut `replToken` names now, taken after that outcome was
    /// read. Null when it cannot be shown to cover the resolution: the
    /// history is invalidated or unreadable, a member has no stream in it or
    /// its WAL cannot be read, or `xid` is still held.
    pub fn replResolvedToken(conn: *Conn, xid: *const Xid) ?repl_history.Position {
        const r = conn.repl orelse return null;
        const lives = conn.tokenLives() orelse return null;
        _ = r.lock(true) catch return null;
        defer r.unlock();
        if (!fault.mutated("token-unstreamed-ok")) for (0..max_members) |m| {
            if (conn.replicates(m) and r.state.members[m].status != .streaming) return null;
        };
        const holds = conn.holdsNow();
        if (holdOf(&holds, xid) != null and !fault.mutated("token-held-ok")) return null;
        return repl_history.tokenPosition(r, &lives, conn.tokenCutOwed(r)) catch null;
    }

    /// Record a standby's acknowledged positions (#364):
    /// `repl_history.acknowledge`.
    pub fn replAcknowledge(conn: *Conn, name: []const u8, received: repl_history.Position, applied: repl_history.Position) ReplError!void {
        const r = conn.repl orelse return error.ProtocolViolation;
        return repl_history.acknowledge(r, name, received, applied);
    }

    /// Stop retaining history for a standby (#364):
    /// `repl_history.forgetStandby`.
    pub fn replForgetStandby(conn: *Conn, name: []const u8) ReplError!void {
        const r = conn.repl orelse return error.ProtocolViolation;
        return repl_history.forgetStandby(r, name);
    }

    /// Replace the source history's policy and limits, durably (#361).
    pub fn replSetOptions(conn: *Conn, policy: repl_source.Policy, copy_lag_limit_bytes: u64, retention_limit_bytes: u64, min_cut_interval_ms: u32) Error!void {
        const r = conn.repl orelse return error.ProtocolViolation;
        r.setOptions(policy, copy_lag_limit_bytes, retention_limit_bytes, min_cut_interval_ms) catch return error.Io;
    }

    /// Take the source history's producer lease (#362): an OFD lock on
    /// `<main>-repl/producer`, which the kernel releases when its holder's
    /// descriptor closes, also at the holder's death. Returns the
    /// descriptor that holds it; `Busy` while another producer holds it.
    pub fn replTakeLease(conn: *Conn) ReplError!c_int {
        const r = conn.repl orelse return error.ProtocolViolation;
        var buf: [max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/" ++ repl_source.producer_lease_name, .{r.dir}, 0) catch return error.Io;
        const fd = os.open(path, .{ .access = .read_write, .create = true }) catch return error.Io;
        if (!ofd.tryLock(fd, 0, .exclusive)) {
            os.close(fd);
            return error.Busy;
        }
        return fd;
    }

    /// Whether a producer holds the source history's lease (a query that
    /// takes nothing).
    pub fn replProducerRunning(conn: *Conn) bool {
        const r = conn.repl orelse return false;
        var buf: [max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/" ++ repl_source.producer_lease_name, .{r.dir}, 0) catch return false;
        const fd = os.open(path, .{}) catch return false;
        defer os.close(fd);
        return ofd.heldElsewhere(fd, 0);
    }

    /// The source history's commit sequence (`repl_source.Shared`).
    pub fn replCommitSeq(conn: *Conn) u64 {
        const r = conn.repl orelse return 0;
        return repl_source.commitSeq(r.shared);
    }

    /// Sleep until a commit after `seen` (`repl_source.waitCommit`).
    pub fn replWaitCommit(conn: *Conn, seen: u64, timeout_ns: u64, poll_ns: u64) void {
        const r = conn.repl orelse return;
        repl_source.waitCommit(r.shared, seen, timeout_ns, poll_ns);
    }

    /// Wake the waiters of the commit sequence without a commit.
    pub fn replWakeCommitWaiters(conn: *Conn) void {
        const r = conn.repl orelse return;
        repl_source.wakeCommitWaiters(r.shared);
    }

    /// Drop the source history (a disable, #359): from here on this handle
    /// neither copies nor gates. The caller holds the set alone.
    pub fn replDrop(conn: *Conn) void {
        if (conn.repl) |r| r.close();
        conn.repl = null;
    }

    fn pageSize(conn: *Conn, m: usize) Error!u32 {
        var buf: [96]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&buf, "pragma \"{s}\".page_size", .{conn.schemas[m]}, 0) catch return error.Io;
        var stmt: ?*c.sqlite3_stmt = null;
        if (zova_prepare(conn.db, sql.ptr, -1, 0, &stmt, null) != c.SQLITE_OK) return error.Io;
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Io;
        return std.math.cast(u32, c.sqlite3_column_int(stmt, 0)) orelse error.Io;
    }

    /// Before a RESTART or TRUNCATE checkpoint of member m: copy and seal,
    /// holding the history lock through the checkpoint. False: refuse it
    /// now, without calling SQLite (F16).
    fn replBeforeRestart(conn: *Conn, r: *repl_source.Source, m: usize) bool {
        const live = conn.replLive(m) orelse return false;
        const wal = conn.replWal(m) orelse return false;
        return r.beforeRestart(m, live, wal);
    }

    /// Free each member's path and schema name, then the handle.
    fn freeMembers(conn: *Conn) void {
        for (0..max_members) |s| {
            if (conn.elsewhere[s]) |path| allocator.free(path);
            if (!conn.has(s)) continue;
            allocator.free(conn.paths[s]);
            allocator.free(conn.schemas[s]);
        }
        allocator.destroy(conn);
    }

    /// Leave out the store of slot `s`, which another set owns. Takes `path`.
    fn leaveOut(conn: *Conn, s: usize, path: [:0]u8) void {
        conn.owned_elsewhere |= slotBit(s);
        conn.elsewhere_unnamed &= ~slotBit(s);
        if (conn.elsewhere[s]) |old| allocator.free(old);
        conn.elsewhere[s] = path;
    }

    /// Whether slot `s` is a member of this handle's set.
    /// The identity member `s`'s file had when this handle attached it
    /// (`fileId`), or null: a store whose path was given another file since
    /// is not the one this handle has (#406 path adoption).
    pub fn memberId(conn: *const Conn, s: usize) ?FileId {
        return if (conn.has(s)) conn.member_id[s] else null;
    }

    pub fn has(conn: *const Conn, s: usize) bool {
        return conn.present & slotBit(s) != 0;
    }

    /// Number of members.
    pub fn memberCount(conn: *const Conn) u32 {
        return @popCount(conn.present);
    }

    fn log(conn: *Conn, comptime fmt: []const u8, args: anytype) void {
        if (!hooks or !fault.debug) return;
        var pbuf: [1100]u8 = undefined;
        const path = bufPrintZ(&pbuf, "{s}-cwal-debug", .{conn.paths[0]}) catch return;
        const fd = os.open(path, .{ .access = .write, .create = true, .append = true }) catch return;
        defer os.close(fd);
        var buf: [512]u8 = undefined;
        const head = std.fmt.bufPrint(&buf, "{d} {s} ev={d} ", .{ os.processId(), @tagName(conn.role), fault.count() }) catch return;
        const body = std.fmt.bufPrint(buf[head.len..], fmt ++ "\n", args) catch return;
        os.append(fd, buf[0 .. head.len + body.len]);
    }

    fn queryIs(conn: *Conn, sql: [:0]const u8, want: []const u8) Error!bool {
        var stmt: ?*c.sqlite3_stmt = null;
        defer _ = c.sqlite3_finalize(stmt);
        if (zova_prepare(conn.db, sql.ptr, -1, 0, &stmt, null) != c.SQLITE_OK or c.sqlite3_step(stmt) != c.SQLITE_ROW) {
            if (hooks) std.debug.print("sqlite: {s}: {s}\n", .{ sql, c.sqlite3_errmsg(conn.db) });
            return error.Sqlite;
        }
        // No text: NULL, or no memory for it in a UTF-16 database (#912).
        const text = c.sqlite3_column_text(stmt, 0) orelse return if (c.sqlite3_errcode(conn.db) == c.SQLITE_NOMEM) error.Sqlite else false;
        return std.ascii.eqlIgnoreCase(std.mem.span(text), want);
    }

    fn queryU64(conn: *Conn, sql: [:0]const u8) Error!u64 {
        var stmt: ?*c.sqlite3_stmt = null;
        defer _ = c.sqlite3_finalize(stmt);
        if (zova_prepare(conn.db, sql.ptr, -1, 0, &stmt, null) != c.SQLITE_OK or c.sqlite3_step(stmt) != c.SQLITE_ROW) {
            if (hooks) std.debug.print("sqlite: {s}: {s}\n", .{ sql, c.sqlite3_errmsg(conn.db) });
            return error.Sqlite;
        }
        return @intCast(c.sqlite3_column_int64(stmt, 0));
    }

    /// Run `sql`. A failure the gate or the commit hook caused returns its
    /// reason (`Busy`, `Conflict`, `Fenced`, `ProtocolViolation`,
    /// `Rebuild`); any other failure returns `Sqlite`.
    pub fn exec(conn: *Conn, sql: [:0]const u8) Error!void {
        defer conn.endStatement();
        conn.refused = .none;
        const rc = zova_exec(conn.db, sql.ptr);
        if (rc != c.SQLITE_OK) {
            conn.endKeptRead();
            if (hooks) std.debug.print("sqlite: {s}: {s}\n", .{ sql, c.sqlite3_errmsg(conn.db) });
            return conn.statementError();
        }
    }

    /// A statement failed: SQLite may have kept a read that nothing needs
    /// (#871, `sqlite.zig`: `endKeptRead`).
    fn endKeptRead(conn: *Conn) void {
        if (!fault.mutated("read-kept")) zova_end_reads(conn.db);
    }

    /// Run `sql` as `exec` does, binding `params` to ?1 and ?2, through the
    /// statement kept in `slot`: prepared at first use, then stepped and
    /// reset (#303: parsing these on every read or commit cost more than
    /// running them). SQLite prepares a kept statement again after a schema
    /// change.
    fn stepCached(conn: *Conn, slot: *?*c.sqlite3_stmt, sql: [:0]const u8, params: ?struct { i64, i64 }) Error!void {
        defer conn.endStatement();
        conn.refused = .none;
        if (slot.* == null and zova_prepare(conn.db, sql.ptr, -1, c.SQLITE_PREPARE_PERSISTENT, slot, null) != c.SQLITE_OK) {
            if (hooks) std.debug.print("sqlite: {s}: {s}\n", .{ sql, c.sqlite3_errmsg(conn.db) });
            return conn.statementError();
        }
        const stmt = slot.*.?;
        if (params) |p| {
            _ = c.sqlite3_bind_int64(stmt, 1, p[0]);
            _ = c.sqlite3_bind_int64(stmt, 2, p[1]);
        }
        var rc = zova_step(stmt, 0);
        while (rc == c.SQLITE_ROW) rc = zova_step(stmt, 0);
        _ = c.sqlite3_reset(stmt);
        if (rc != c.SQLITE_DONE) {
            conn.endKeptRead();
            if (hooks) std.debug.print("sqlite: {s}: {s}\n", .{ sql, c.sqlite3_errmsg(conn.db) });
            return conn.statementError();
        }
    }

    /// Finalize the statements `stepCached` keeps (before the connection
    /// closes, or for a caller that needs none open).
    pub fn finalizeCached(conn: *Conn) void {
        for (&conn.pin_stmts) |*stmt| {
            _ = c.sqlite3_finalize(stmt.*);
            stmt.* = null;
        }
        for (&conn.marker_stmts) |*stmt| {
            _ = c.sqlite3_finalize(stmt.*);
            stmt.* = null;
        }
        _ = c.sqlite3_finalize(conn.begin_stmt);
        conn.begin_stmt = null;
        _ = c.sqlite3_finalize(conn.commit_stmt);
        conn.commit_stmt = null;
    }

    /// Run a transaction's first statement: `begin` through the statement
    /// kept in `begin_stmt` (#303: parsing it on every transaction cost
    /// about 0.7 us of a 22 us commit), any other one (a `savepoint`, or
    /// `begin` with a mode) as `exec` does.
    fn execStart(conn: *Conn, start: [:0]const u8) Error!void {
        if (std.mem.eql(u8, start, "begin")) return conn.stepCached(&conn.begin_stmt, start, null);
        return conn.exec(start);
    }

    /// Why the last statement failed: its refusal, or `Conflict` when SQLite
    /// refused a write on a stale snapshot (as Zova's `connectionError`
    /// does; the only check of a one-member set's optimistic write since
    /// #294), else `Sqlite`.
    fn statementError(conn: *const Conn) Error {
        if (conn.refusalError()) |err| return err;
        if (c.sqlite3_extended_errcode(conn.db) == c.SQLITE_BUSY_SNAPSHOT) return error.Conflict;
        return error.Sqlite;
    }

    /// The error for the refusal of the last statement, if the gate or the
    /// commit hook refused it.
    pub fn refusalError(conn: *const Conn) ?Error {
        return switch (conn.refused) {
            .none => null,
            .busy, .held, .peer_fence => error.Busy,
            .conflict, .moved => error.Conflict,
            .fenced => error.Fenced,
            .protocol, .footprint, .unbound => error.ProtocolViolation,
            .rebuild => error.Rebuild,
            .backpressure => error.ReplicationBackpressure,
            .unsynced => error.Busy,
        };
    }

    /// After each statement: once no transaction is open, end this module's
    /// transaction and release its reservations. An empty transaction takes
    /// no lock and runs no commit hook, so nothing else marks its end; nor
    /// does a commit that SQLite abandoned without phase two or the rollback
    /// hook.
    pub fn endStatement(conn: *Conn) void {
        if (conn.mode != .cwal or conn.db == null) return;
        queue_waiter = null;
        conn.endWait();
        conn.queue.slept_us = 0;
        if (c.sqlite3_get_autocommit(conn.db) == 0) return;
        // Never under a write that is still running. None can start beside such
        // a query: each is refused (`Conflict`).
        defer if (conn.schemas_held and !conn.readsUnknown() and conn.openWriter() == null) conn.dropPrepared();
        if (conn.rolled_back) {
            conn.rolled_back = false;
            if (conn.role == .writer and conn.openWriter() != null and !fault.mutated("rollback-ends-write")) conn.keepOpenWrite();
        }
        if (conn.write_open and !fault.mutated("open-write-released")) return;
        if (conn.in_commit) conn.failedCommit();
        if (conn.keep_read) return;
        if (conn.txn == .none and conn.r_ex | conn.r_sh == 0) return;
        conn.releaseAll();
        conn.resetTxn();
    }

    fn openLockFile(conn: *Conn, suffix: []const u8) Error!c_int {
        return openSideFile(conn.paths[0], suffix);
    }

    /// `<base>-cwal-<suffix>`, created if missing.
    fn openSideFile(base: []const u8, suffix: []const u8) Error!c_int {
        var buf: [1100]u8 = undefined;
        const path = bufPrintZ(&buf, "{s}-cwal-{s}", .{ base, suffix }) catch return error.Io;
        const creating = fault.powerLoss() and !os.exists(path);
        const fd = os.open(path, .{ .access = .read_write, .create = true }) catch return error.Io;
        if (creating) overlay.created(path);
        return fd;
    }

    /// Take `fd`, which another process can keep for as long as it likes, a
    /// stopped one for example, exclusively. `Busy` once the patience of the
    /// open that is running, or else of this call, is at its end.
    fn lockPatiently(conn: *const Conn, fd: c_int) Error!void {
        var own: Patience = .init(conn.wait_ms);
        try (conn.patience orelse &own).lock(fd);
    }

    fn lock(fd: c_int, kind: os.Access, wait: os.Wait) bool {
        return if (os.lockFile(fd, kind, wait)) |_| true else |_| false;
    }

    /// `-alive` is held shared by every open handle and taken exclusively
    /// by an opener that finds no other: that opener runs recovery. SQLite
    /// itself rebuilds a member's wal-index from the WAL file, accepting
    /// every valid frame, whenever a process maps it while no other process
    /// has it mapped. Frames a dead writer wrote but never published would
    /// then appear without recovery. The gate makes the two conditions the
    /// same: a handle holds it from before it looks at `-alive` until
    /// SQLite has mapped every member, and while it unmaps them and leaves
    /// `-alive`. So whenever the gate is free, every holder of `-alive` has
    /// every wal-index mapped. A holder can still die (dropping both) while
    /// an opener holds the gate, so the opener checks `-alive` again once
    /// SQLite has mapped every member (aloneAfterMapping): if a holder is
    /// left, it had the wal-indexes mapped throughout, and the opener did
    /// not rebuild one.
    fn openCoordination(conn: *Conn) Error!void {
        conn.gate_fd = try conn.openLockFile("gate");
        test_delay.hit("open-gate");
        if (!fault.mutated("no-open-gate")) {
            try conn.lockPatiently(conn.gate_fd);
            conn.gate_held = true;
        }
        conn.alive_fd = try conn.openLockFile("alive");
        conn.lock_fd = try conn.openLockFile("lock");
        try conn.mapSnap();

        test_delay.hit("open-gated");
        fault.event("open-alive");
        if (lock(conn.alive_fd, .exclusive, .no_wait)) {
            try conn.requireCurrent();
            conn.opened_alone = true;
            // `recover` reads the heads once it owns every member (#351).
            if (fault.mutated("heads-before-ownership")) conn.readShmHeads();
            try conn.recoverAlone();
        } else {
            if (conn.relocation != null or conn.lost != null) return error.Busy;
            // Never wait here for a handle that holds the set alone: it needs
            // the gate to give that up (`releaseAlone`), and both would wait
            // forever (#791).
            const wait: os.Wait = if (fault.mutated("open-waits-with-gate")) .wait else .no_wait;
            os.lockFile(conn.alive_fd, .shared, wait) catch |err| return if (err == error.Busy) error.OpenAgain else error.Io;
            try conn.requireCurrent();
            // No recovery runs, which would have done it.
            try conn.recordRecovered();
            // The handle that opened alone initialised the page before it
            // shared `-alive`; another layout is another build's page.
            if (@atomicLoad(u32, &conn.snap.?.layout, .seq_cst) != snap_layout) {
                conn.log("shared page layout {d}", .{conn.snap.?.layout});
                return error.ProtocolViolation;
            }
            const page = conn.pageMembers();
            conn.generation = page.generation;
            conn.pending = page.pending & conn.present;
            // Reading a member's -shm opens and closes it, and close(2)
            // drops every POSIX lock this process holds on the file, which
            // would break another connection of this process that has the
            // member open. Member ownership (acquireMembers) leaves only
            // handles of this same set with a member open, and such a handle
            // also rules out the late-alone path (closes take the gate). So
            // read the heads unless this process has another handle of this
            // set.
            if (fault.mutated("heads-process-wide")) {
                if (conn.onlyHandleInProcess()) conn.readShmHeads();
            } else if (fault.mutated("heads-despite-handle") or !conn.otherHandleOfSet()) conn.readShmHeads();
            test_delay.pause("open-shared");
            if (hooks and test_delay.alive_delay_us != 0) os.sleepUs(test_delay.alive_delay_us);
        }
        if (conn.role == .writer) try conn.claimWriterSlot();
        test_delay.hit("open-sqlite");
    }

    /// This open has the gate, and no handle holds the set alone: from here
    /// on, nothing changes what the caller read before, unless it changed
    /// already.
    fn requireCurrent(conn: *Conn) Error!void {
        const current = conn.current orelse return;
        const answer = current.check(current.context);
        if (fault.mutated("open-unchecked")) return;
        return switch (answer) {
            .same => {},
            .changed => error.OpenAgain,
            .failed => error.Io,
        };
    }

    /// Open and map `-cwal-snap`, if this handle has not done it yet.
    fn mapSnap(conn: *Conn) Error!void {
        if (conn.snap != null) return;
        if (conn.snap_fd < 0) conn.snap_fd = try conn.openLockFile("snap");
        const snap_size = fileSize(conn.snap_fd) orelse return error.Io;
        if (snap_size < snap_page_size) os.truncate(conn.snap_fd, snap_page_size) catch return error.Io;
        conn.snap = @ptrCast(os.mapShared(conn.snap_fd, snap_page_size) orelse return error.Io);
        if (hooks) snap_model.opened(conn.paths[0], conn.snap_fd, conn.snap.?, snap_size < snap_page_size);
    }

    /// Take the first free writer slot whose page entry is inactive. An
    /// active entry is a dead writer's commit, left for a death check.
    fn claimWriterSlot(conn: *Conn) Error!void {
        for (0..max_writers) |w| {
            const byte = lock_slot0 + @as(i64, @intCast(w));
            if (!ofd.tryLock(conn.lock_fd, byte, .exclusive)) continue;
            test_delay.hit("slot-locked");
            conn.pageLock();
            const e = conn.view().commit[w];
            // A message to a handle that died before it read it.
            const unread = e.active != 0 and e.wmask == 0 and e.op & failed_flag != 0;
            if (unread) {
                const d = conn.pageBegin();
                d.commit[w] = .{};
                conn.pageCommit(false);
            }
            conn.pageUnlock();
            if (e.active != 0 and !unread) {
                ofd.unlock(conn.lock_fd, byte);
                continue;
            }
            conn.slot = @intCast(w);
            return;
        }
        conn.log("no free writer slot (at most {d} writable handles)", .{max_writers});
        return error.WriterBusy;
    }

    /// Read each member's wal-index head for `recover`. On the late-alone
    /// path (see `open`) recovery runs after SQLite has mapped, and so
    /// possibly rebuilt, the wal-indexes, which loses nBackfill; it uses the
    /// heads read here, before `openSqlite`.
    fn readShmHeads(conn: *Conn) void {
        for (0..max_members) |i| {
            if (conn.has(i)) conn.shm_heads[i] = readShmHead(conn.paths[i]);
        }
    }

    /// Whether another handle of this process has this set open (or is
    /// opening it). A hash collision only skips reading the heads.
    fn otherHandleOfSet(conn: *Conn) bool {
        for (1..registry.len) |i| {
            if (i != conn.id and @atomicLoad(u64, &registry_set[i], .seq_cst) == conn.set_hash) return true;
        }
        return false;
    }

    /// The set's identity (cwal-2): main's resolved path and main's file
    /// identity (device and inode), independent of the member list, so
    /// handles of one main with different member lists (a live bind or
    /// unbind, #295) are one set. A missing main (its open fails later)
    /// has identity 0:0.
    fn identity(conn: *const Conn) Error![]u8 {
        const id = conn.main_id orelse FileId{ .dev = 0, .ino = 0, .links = 0 };
        return std.fmt.allocPrint(allocator, "cwal-2\n{s}\n{d}:{d}\n", .{ conn.paths[0], id.dev, id.ino }) catch error.Io;
    }

    /// Never 0, which marks a free registry slot.
    fn setHash(conn: *const Conn) u64 {
        const id = conn.main_id orelse FileId{ .dev = 0, .ino = 0, .links = 0 };
        var h = std.hash.Wyhash.init(0);
        h.update(conn.paths[0]);
        h.update(std.mem.asBytes(&id.dev));
        h.update(std.mem.asBytes(&id.ino));
        return h.final() | 1;
    }

    /// Each member file belongs to one set at a time (REVIEW.md R4).
    /// Recovery, the checkpoint counter and the open/close gate live next to
    /// the main file, so two sets sharing a member, or one main opened with
    /// two member lists, would recover and checkpoint that member under
    /// different locks. Per member, `-cwal-own` is held shared by every
    /// handle of the owning set and records the set's identity. An opener
    /// decides under the member's `-cwal-mgate` (exclusive, held briefly):
    /// if it can lock `-cwal-own` exclusively, no handle owns the member, so
    /// it records its own identity and keeps the lock shared; otherwise it
    /// joins only if the recorded identity is its own, and fails with
    /// MemberOwned if not. The record is written only under the exclusive
    /// lock, which needs every owner gone, so while any handle holds the
    /// lock shared it names that handle's set. Afterwards it names the set
    /// that claimed the member last, which an opener with an old list reads
    /// before it claims (#710, `Claim`). flock(2) locks belong to the open
    /// file description, so handles of one process exclude each other like
    /// handles of different processes.
    ///
    /// Aliases (T7). A bind mount gives a file a second path in the same
    /// directory inode, so both paths reach one `-cwal-own` and the recorded
    /// identity refuses the other path; a member reached twice in one set is
    /// found by device and inode (`fileId`). A hard link gives the file a
    /// second directory entry whose `-wal`, `-shm` and `-cwal-*` files are
    /// separate, and only a lock on the member file itself could join them,
    /// which SQLite's own locks rule out on macOS. So a member with more
    /// than one link is refused (MemberOwned) while the link exists. A
    /// member renamed or replaced while a set has it open is not detected.
    fn acquireMembers(conn: *Conn) Error!void {
        if (fault.mutated("no-ownership")) return;
        const path_keyed = fault.mutated("path-keyed-ownership");
        var ids: [max_members]?FileId = @splat(null);
        for (0..max_members) |i| {
            if (!conn.has(i)) continue;
            if (!path_keyed) {
                // A missing member fails later, when SQLite opens it.
                ids[i] = os.fileId(conn.paths[i].ptr) catch |err| if (err == error.NotFound) null else return error.Io;
            }
            for (0..i) |j| {
                if (!conn.has(j)) continue;
                const same_file = ids[i] != null and ids[j] != null and ids[i].?.same(ids[j].?);
                if (!same_file and !std.mem.eql(u8, conn.paths[i], conn.paths[j])) continue;
                // A checkpoint of main that died can leave both the slot that
                // an unbind freed and the one that a later bind took in the
                // file (#895). Main's WAL still has every page of it, and says
                // which slot counts: `addWalListed`, or a refresh.
                if (j == 0 or !conn.keepsWalFrames(0) or fault.mutated("listed-twice-refused")) return error.ProtocolViolation;
                const old = if (conn.pending & slotBit(j) != 0) j else i;
                conn.log("slot {d}: main's file lists {s} twice", .{ old, conn.paths[old] });
                conn.forgetMember(old, .release);
                ids[old] = null;
                if (old == i) break;
            }
        }
        for (ids) |id| {
            if (id != null and id.?.links > 1) return error.MemberOwned;
        }
        const id = try conn.identity();
        defer allocator.free(id);
        conn.file_rows = conn.present & ~conn.pending;
        for (0..max_members) |i| {
            if (!conn.has(i)) continue;
            conn.member_id[i] = ids[i];
            var refused: Refused = .busy;
            conn.own_fd[i] = conn.acquireMember(conn.paths[i], id, if (i == 0) .any else if (conn.pending & slotBit(i) != 0) .{ .key = true } else .file, &refused) catch |err| {
                // #295 section 9.3: once every handle of the set is gone,
                // main's database file can still list a store that a removal
                // or an undo took out (not yet checkpointed), and another set
                // may have claimed it since. Open without it; after the open,
                // with SQL seeing main's WAL, the open fails with MemberOwned
                // only if main still lists it (`owned_elsewhere`).
                if (err != error.MemberOwned or i == 0 or conn.resolver == null) return err;
                conn.log("slot {d}: {s} is owned by another set; opening without it", .{ i, conn.paths[i] });
                conn.leaveOut(i, conn.paths[i]);
                if (refused == .unnamed) conn.elsewhere_unnamed |= slotBit(i);
                conn.present &= ~slotBit(i);
                conn.pending &= ~slotBit(i);
                allocator.free(conn.schemas[i]);
                conn.schemas[i] = schema_names[i];
                continue;
            };
            if (refused == .unrecorded) conn.unrecorded |= slotBit(i);
            if (refused == .due) conn.record_due |= slotBit(i);
        }
    }

    /// Why this handle claims a store, which decides whether it may when the
    /// store's record names another set (#710). Main's list can be old: a
    /// bind that died left its key, or main's database file still has the row
    /// of a finished unbind. Another set may have bound the store since, and
    /// recovering, checkpointing or unprotecting it here would take that
    /// set's commits.
    const Claim = union(enum) {
        /// Main, or a set without `peek`.
        any,
        /// A bind, which may take a store nobody holds, unless its record
        /// names another database that exists. The record stays as it was
        /// until `recordClaim`.
        bind,
        /// The pending key of a bind that died; true: as `Row.deferred`.
        key: bool,
        /// A row of main's database file, which can lag main's WAL. As with
        /// `Row.deferred`.
        file,
        /// A row that main lists now.
        row: Row,
        /// A store of a relocation, which compares its rows' bindings itself
        /// and says more, with the binding of main's row, if read already.
        /// The record can name the database that bound the store since
        /// (#923).
        relocated: Row,

        const Row = struct {
            /// Its binding's id.
            binding: ?BindingId,
            /// Keep the claim exclusive, and the record as it is, for
            /// `recordRecovered`.
            deferred: bool = false,
        };

        fn deferred(claim: Claim) bool {
            return switch (claim) {
                .file => true,
                .row => |row| row.deferred,
                .relocated => |row| row.deferred and !fault.mutated("relocated-recorded-early"),
                .key => |late| late,
                .any, .bind => false,
            };
        }
    };

    /// Why `acquireMember` failed with MemberOwned.
    const Refused = enum {
        /// This process cannot tell: it cannot write the store, so it cannot
        /// read it alone.
        busy,
        /// A handle that has not recorded itself, or not decided yet, holds
        /// the store alone at the moment: a bind, or an open of a dead set.
        claiming,
        /// Another set has the store open.
        held,
        /// Nobody has it open, and it is another set's by its record.
        recorded,
        /// As `recorded`, but it has no record: it is another set's if main's
        /// row, which this claim does not know, has another binding (#917).
        unnamed,
        /// As `recorded`, and the other set lists it by the same binding, so
        /// one main is a file copy of the other (#632).
        shared,
        /// Not refused: claimed, with the record of another set kept
        /// (`Claim.Row.deferred`).
        unrecorded,
        /// As `unrecorded`, for one without the record of another set, or
        /// listed by a dead bind's key.
        due,
    };

    /// Whom a store's record names.
    const Recorded = enum {
        /// Nobody: no claim, or one from before a power loss.
        none,
        ours,
        /// A database that exists.
        other,
        /// One that is no longer at the recorded path.
        gone,
    };

    fn recordedSet(conn: *const Conn, fd: c_int, id: []const u8) Error!Recorded {
        var buf: [1300]u8 = undefined;
        const text = (try readRecord(fd, &buf)) orelse return .none;
        if (OwnerRecord.is(text, id)) return .ours;
        const record = OwnerRecord.parse(text) orelse return .none;
        if (std.mem.eql(u8, record.path, conn.paths[0]) and !fault.mutated("shared-with-itself")) return .ours;
        var path_buf: [1300]u8 = undefined;
        const path = bufPrintZ(&path_buf, "{s}", .{record.path}) catch return .none;
        const there = os.fileId(path.ptr) catch |err| if (err == error.NotFound) null else return .other;
        if (conn.main_id) |main| {
            if (there) |other| if (other.same(main) and !fault.mutated("shared-with-itself")) return .ours;
            // Main was renamed, and perhaps another database took its name.
            // The recorded database existed when the record was written, so a
            // main created after that only got a deleted one's inode number.
            const older = main.btime != 0 and main.btime <= os.writtenNs(fd) orelse 0;
            const moved = record.dev == main.dev and record.ino == main.ino and (older or fault.mutated("own-inode-only"));
            if (moved and (there == null or there.?.ino != main.ino)) return .ours;
        }
        return if (there == null) .gone else .other;
    }

    /// `identity`'s text, read back.
    const OwnerRecord = struct {
        path: []const u8,
        dev: u64,
        ino: u64,

        /// The first whole record in `text`. The end of an older, longer one
        /// can follow it (`putRecord`).
        fn parse(text: []const u8) ?OwnerRecord {
            const head = "cwal-2\n";
            if (!std.mem.startsWith(u8, text, head)) return null;
            const body = text[head.len..];
            // A path may hold a newline.
            var at = std.mem.indexOfScalar(u8, body, '\n') orelse return null;
            var last: ?OwnerRecord = null;
            while (std.mem.indexOfScalarPos(u8, body, at + 1, '\n')) |end| : (at = end) {
                const line = body[at + 1 .. end];
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                if (at == 0) continue;
                last = .{
                    .path = body[0..at],
                    .dev = std.fmt.parseUnsigned(u64, line[0..colon], 10) catch continue,
                    .ino = std.fmt.parseUnsigned(u64, line[colon + 1 ..], 10) catch continue,
                };
                if (!fault.mutated("owner-last-record")) break;
            }
            return last;
        }

        /// Whether the first record in `text` is `id` (`identity`).
        fn is(text: []const u8, id: []const u8) bool {
            return if (fault.mutated("owner-last-record")) std.mem.eql(u8, text, id) else std.mem.startsWith(u8, text, id);
        }
    };

    /// The bytes of an open `-cwal-own`, null if it is empty: a record, which
    /// the end of an older one can follow (`OwnerRecord.parse`).
    fn readRecord(fd: c_int, buf: []u8) Error!?[]const u8 {
        const size = fileSize(fd) orelse return error.Io;
        if (size <= 0 or size > buf.len) return null;
        const len: usize = @intCast(size);
        const got = os.pread(fd, buf.ptr, len, 0);
        if (got < 0 or @as(usize, @intCast(got)) != len) return error.Io;
        return buf[0..len];
    }

    fn recordIs(fd: c_int, id: []const u8) Error!bool {
        var buf: [1300]u8 = undefined;
        return OwnerRecord.is(try readRecord(fd, &buf) orelse return false, id);
    }

    /// Whether this handle may claim the store at `path`, which nobody holds
    /// and whose record, in `fd`, does not name this set, as `claim` says. The
    /// caller holds the store's gate and its ownership exclusively. It changes
    /// no file.
    /// `ProtocolViolation`, with the store in `unclaimed`, when nothing shows
    /// whose the store is.
    ///
    /// Without a record, which a power loss can take, the store's own binding
    /// decides: another set may have bound it since (#917).
    fn mayTake(conn: *Conn, path: [:0]const u8, claim: Claim, recorded: Recorded, fd: c_int) Error!Taking {
        if (recorded == .none and claim != .key and fault.mutated("unrecorded-row-taken")) return .yes;
        switch (claim) {
            .any => return .yes,
            // `acquireMemberOnce` decides it.
            .bind => unreachable,
            // The list may be old: `addWalListed`, or a refresh, decides by
            // main's list as it is now.
            .file => return .no,
            .row => |row| {
                const binding = row.binding;
                var store: Peeked = .{};
                // Beside another handle of this set, that one has the store
                // open: its record was lost since.
                const beside = recorded == .none and !row.deferred;
                conn.peekInto(path, &store, if (beside) 0 else conn.wait_ms) catch |err| {
                    // A binding that cannot be read is not another one.
                    // Recovery may restore the file, and the open checks it.
                    if (recorded == .none and (store.seen.damaged or err == error.MemberOwned or (beside and err == error.Busy)) and !fault.mutated("unread-binding-refused")) return .yes;
                    return err;
                };
                const found = store.seen.binding;
                if (binding == null or found == null) return if (recorded != .other) .yes else .no;
                if (!std.mem.eql(u8, &found.?, &binding.?)) return .no;
                // This set was moved, or main is a file copy of the one that
                // the record names, and a commit here would be torn there.
                return if (try conn.sharesStore(path, &binding.?, recorded, fd)) .shared else .yes;
            },
            .relocated => |row| return if (!fault.mutated("relocate-shared") and try conn.sharesStore(path, if (row.binding) |*id| id else null, recorded, fd)) .shared else .yes,
            .key => {
                if (recorded == .other) return .no;
                // The database was moved after its bind died, or another one
                // that took the store was. The bind left the marker at 0
                // (`prepareStore`), and only its activation writes frames.
                const store = try conn.peekStore(path);
                if (!store.frames and store.seen.marker.txn != 0) return .no;
                // Frames with a binding can be another set's commits.
                if (recorded == .none) return if (store.frames and store.seen.binding != null and !fault.mutated("unrecorded-key-taken")) .no else .yes;
                if (!store.frames and (!store.protected or store.seen.binding == null)) return .yes;
                conn.log("{s}: listed by a dead bind, last claimed by a database that is gone", .{path});
                unclaimed.set(path);
                return error.ProtocolViolation;
            },
        }
    }

    const Taking = enum { yes, no, shared };

    /// Whether the set that the record in `fd` names still has the store at
    /// `path` (`SharesFn`).
    fn sharesStore(conn: *Conn, path: [:0]const u8, binding: ?*const BindingId, recorded: Recorded, fd: c_int) Error!bool {
        const shares = conn.shares orelse return false;
        if (recorded == .gone and fault.mutated("shared-with-gone")) return true;
        if (recorded != .other or fault.mutated("shared-store-taken")) return false;
        var text_buf: [1300]u8 = undefined;
        const record = OwnerRecord.parse(try readRecord(fd, &text_buf) orelse return false) orelse return false;
        var buf: [1300]u8 = undefined;
        return shares(conn, path, binding, bufPrintZ(&buf, "{s}", .{record.path}) catch return error.Io);
    }

    /// As `sharesStore`, for a store that another set has open.
    fn sharesHeld(conn: *Conn, path: [:0]const u8, binding: ?BindingId) Error!bool {
        const shares = conn.shares orelse return false;
        const own = binding orelse return false;
        var record_buf: [1300]u8 = undefined;
        const other = try recordedOwner(path, &record_buf) orelse return false;
        var buf: [1300]u8 = undefined;
        return shares(conn, path, &own, bufPrintZ(&buf, "{s}", .{other}) catch return error.Io);
    }

    const Peeked = struct { seen: Peek = .{}, frames: bool = false, protected: bool = false };

    /// Read the store at `path`, which nobody holds, without changing its
    /// files.
    fn peekStore(conn: *Conn, path: [:0]const u8) Error!Peeked {
        var out: Peeked = .{};
        try conn.peekInto(path, &out, conn.wait_ms);
        return out;
    }

    /// `peekStore`, for a caller that asks why it failed, waiting for at most
    /// `ms` while someone has the store open.
    fn peekInto(conn: *Conn, path: [:0]const u8, out: *Peeked, ms: u64) Error!void {
        const peek = conn.peek orelse return error.ProtocolViolation;
        const state = try protect.inspect(path);
        out.* = .{
            .frames = @min(@max(state.wal_size orelse 0, state.hidden_size orelse 0), Cuts.end(path)) > wal_header_size,
            .protected = state.protected,
        };
        var owner: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(owner);
        if (out.frames) {
            owner = try ownMember(path, std.math.cast(c_int, ms) orelse std.math.maxInt(c_int));
            // This process cannot write the store, so it cannot read it alone.
            if (owner == null) return error.MemberOwned;
        }
        try peek(path, owner, &out.seen);
    }

    /// `acquireMemberOnce`, repeated for `os.remnant_ms` while another set owns
    /// the member: that set's last process may be a dead one.
    ///
    /// While a bind claims the store, nothing shows yet whose it is: wait for
    /// it (#795), then Busy, or MemberOwned if the record names another
    /// database by then. A bind waits for nothing that this handle can hold
    /// while it has the claim (`cwal_set.claimStore`), so the two waits form no
    /// circle.
    ///
    /// The open of a dead set holds its claims until its recovery accepted the
    /// stores. An open of the same database waits for that as it would at the
    /// set's gate, however long it takes.
    fn acquireMember(conn: *Conn, path: [:0]const u8, id: []const u8, claim: Claim, refused: *Refused) Error!c_int {
        const deadline = monotonicNs() + os.remnant_ms * std.time.ns_per_ms;
        const as: Claim = switch (claim) {
            .any, .bind, .relocated => claim,
            .key => if (conn.peek == null) .any else claim,
            .file => if (conn.peek == null) .any else if (conn.relocation != null) .{ .relocated = .{ .binding = null, .deferred = true } } else claim,
            .row => |row| if (conn.peek == null) .any else if (conn.relocation != null) .{ .relocated = row } else claim,
        };
        const opens = as.deferred() and !fault.mutated("own-recovery-busy");
        var beside = false;
        while (true) {
            refused.* = .busy;
            return conn.acquireMemberOnce(path, id, as, null, refused) catch |err| {
                if (err != error.MemberOwned) return err;
                if (refused.* == .claiming and !fault.mutated("bind-owns-at-once")) {
                    if (conn.claim_deadline == 0) conn.claim_deadline = monotonicNs() + conn.wait_ms * std.time.ns_per_ms;
                    const waited = beside;
                    beside = opens and try conn.openedBeside();
                    // Once more after the other open ended.
                    if (monotonicNs() >= conn.claim_deadline and !beside and !waited) {
                        if (try conn.recordNamesOther(path, id)) return err;
                        return error.Busy;
                    }
                    test_delay.hit("claim-waits");
                } else if (refused.* == .recorded or refused.* == .unnamed or refused.* == .shared or monotonicNs() >= deadline) return err;
                os.sleepUs(1000);
                continue;
            };
        }
    }

    /// Whether another handle holds this set's gate, as one does while it
    /// opens. Not while this handle does.
    fn openedBeside(conn: *const Conn) Error!bool {
        if (conn.gate_held) return false;
        const fd = try openSideFile(conn.paths[0], "gate");
        defer os.close(fd);
        return !lock(fd, .shared, .no_wait);
    }

    /// Whether the record beside the store at `path` names another database
    /// that exists. Locks nothing.
    fn recordNamesOther(conn: *const Conn, path: [:0]const u8, id: []const u8) Error!bool {
        if (fault.mutated("claimed-store-busy")) return false;
        const fd = try openSideFile(path, "own");
        defer os.close(fd);
        return try conn.recordedSet(fd, id) == .other;
    }

    /// Whether the record in `fd` names a database at another path, which so
    /// claimed the store since the last close here: another set, or this one
    /// while main had another name. Its handles used the `-cwal-snap` of that
    /// path. Another spelling of this path (a letter's case) names the same
    /// main and the same `-cwal-snap`.
    fn claimedElsewhere(conn: *Conn, fd: c_int) Error!bool {
        var buf: [1300]u8 = undefined;
        const text = try readRecord(fd, &buf) orelse return false;
        const record = OwnerRecord.parse(text) orelse return false;
        if (std.mem.eql(u8, record.path, conn.paths[0])) return false;
        const main = conn.main_id orelse return true;
        if (record.dev != main.dev or record.ino != main.ino or fault.mutated("changed-by-spelling")) return true;
        var snaps: [2]FileId = undefined;
        for ([_][]const u8{ record.path, conn.paths[0] }, &snaps) |path, *snap| {
            var name: [1400]u8 = undefined;
            const file = bufPrintZ(&name, "{s}-cwal-snap", .{path}) catch return true;
            snap.* = fileId(file.ptr) orelse return true;
        }
        return !snaps[0].same(snaps[1]);
    }

    /// A store was claimed elsewhere (`claimedElsewhere`). Its handles there
    /// stamped it in another `-cwal-snap`, and the stamps in this one no
    /// longer show what the store's file must be (#631). That is durable
    /// before this set's name replaces the evidence, and not done earlier: the
    /// store can be a file that a relocation names and that recovery refuses,
    /// and then the stamps still show what the set's own files must be (#931).
    /// A replicated set is used
    /// under another name only together with its side files, so its stamps
    /// stay right, and a change they show must interrupt its history. The
    /// caller holds the store's ownership exclusively.
    fn forgetStamps(conn: *Conn) Error!void {
        if (!conn.forgets()) return;
        try conn.mapSnap();
        const page = conn.snap.?;
        if (Ended.of(page) == .unknown) return;
        var shown = @atomicLoad(u64, &page.stamps_sum, .seq_cst) != 0;
        const live = hasLive(@atomicLoad(u32, &page.layout, .seq_cst)) and !fault.mutated("live-elsewhere");
        if (live) for (&page.live) |*stamp| {
            if (@atomicLoad(u64, &stamp.sum, .seq_cst) != LiveStamp.unknown) shown = true;
        };
        if (!shown) return;
        conn.log("a store was claimed under another name since the last close", .{});
        const before = page.*;
        @atomicStore(u64, &page.stamps_sum, 0, .seq_cst);
        if (live) voidLive(page);
        if (!fault.mutated("forgotten-unsynced")) {
            conn.syncSnap() catch |err| {
                // The record stays, so nothing is forgotten.
                for (&page.live, before.live) |*stamp, then| @atomicStore(u64, &stamp.sum, then.sum, .seq_cst);
                @atomicStore(u64, &page.stamps_sum, before.stamps_sum, .seq_cst);
                return err;
            };
        } else if (hooks) snap_model.written(conn.snap_fd, page);
        test_delay.hit("claim-forgotten");
    }

    fn forgets(conn: *const Conn) bool {
        if (conn.archives and !fault.mutated("changed-after-move")) return false;
        return !fault.mutated("changed-elsewhere");
    }

    /// `forgetStamps`, if this open claimed a store whose record names another
    /// path: recovery accepted the stores, and their records are next.
    fn forgetElsewhere(conn: *Conn) Error!void {
        if (!conn.stamps_elsewhere) return;
        try conn.forgetStamps();
        conn.stamps_elsewhere = false;
    }

    /// No stamp in `live` of this layout's page counts any more, once the
    /// caller has synced it.
    fn voidLive(page: *SnapPage) void {
        for (&page.live) |*stamp| {
            if (@atomicLoad(u64, &stamp.sum, .seq_cst) != LiveStamp.unknown) @atomicStore(u64, &stamp.sum, LiveStamp.unsynced, .seq_cst);
        }
    }

    fn acquireMemberOnce(conn: *Conn, path: [:0]const u8, id: []const u8, claim: Claim, not_listed: ?[]const u8, refused: *Refused) Error!c_int {
        const gate = try openSideFile(path, "mgate");
        // Closing the descriptor releases the gate.
        defer os.close(gate);
        try conn.lockPatiently(gate);
        const fd = try openSideFile(path, "own");
        errdefer os.close(fd);
        const unowned = if (os.lockFile(fd, .exclusive, .no_wait)) |_| true else |err| if (err == error.Busy) false else return error.Io;
        if (unowned) {
            // The binder keeps the lock exclusive until `recordClaim`. While
            // the store may be another database's, its opens must not see that
            // lock (#795): it goes with the gate here.
            if (claim == .bind) {
                var buf: [1300]u8 = undefined;
                if (try conn.recordedSet(fd, id) != .other) return fd;
                const record = OwnerRecord.parse((try readRecord(fd, &buf)) orelse return fd) orelse return fd;
                if (not_listed) |other| if (std.mem.eql(u8, record.path, other)) return fd;
                refused.* = .recorded;
                return error.MemberOwned;
            }
            // Test mutation: claim first, as before #710.
            if (claim != .any and !fault.mutated("claim-before-record")) {
                const recorded = try conn.recordedSet(fd, id);
                if (recorded != .ours) switch (try conn.mayTake(path, claim, recorded, fd)) {
                    .no, .shared => |taking| {
                        refused.* = if (taking == .shared) .shared else if (recorded == .none) .unnamed else .recorded;
                        return error.MemberOwned;
                    },
                    .yes => {},
                };
                const others = (recorded == .other or recorded == .gone) and claim != .key;
                if (claim.deferred() and !fault.mutated(if (others) "reset-store-recorded" else "unrecorded-store-claimed") and
                    (recorded != .ours or !try recordIs(fd, id)))
                {
                    refused.* = if (others) .unrecorded else .due;
                    if (try conn.claimedElsewhere(fd)) {
                        if (fault.mutated("forgotten-at-claim")) try conn.forgetStamps() else if (conn.forgets()) conn.stamps_elsewhere = true;
                    }
                    return fd;
                }
            }
            const by_other = try conn.claimedElsewhere(fd);
            if (by_other) try conn.forgetStamps();
            // Synced so that the next open at the other path finds this one.
            try putRecord(fd, id, by_other);
            test_delay.hit("claim-recorded");
            // flock(2) converts by unlocking first; openers wait at the gate.
            if (!lock(fd, .shared, .wait)) return error.Io;
            return fd;
        }
        // Owned: by holders of shared locks, whose set the record names, or
        // by a bind that has not recorded itself yet and holds it exclusively.
        if (!lock(fd, .shared, .no_wait)) {
            refused.* = .claiming;
            return error.MemberOwned;
        }
        var buf: [1300]u8 = undefined;
        const recorded = try readRecord(fd, &buf);
        if (recorded != null and OwnerRecord.is(recorded.?, id)) return fd;
        refused.* = .held;
        return error.MemberOwned;
    }

    /// Make this set the recorded owner of the store it claimed for slot `s`
    /// (`claimMember`), durably: the record's bytes and its directory entry
    /// reach the disk before the bind changes the store, and so before main
    /// lists it (#710). Whoever opens a database with an old list of the
    /// store then sees whose it is, after a power loss as well.
    pub fn recordClaim(conn: *Conn, s: usize, path: []const u8) Error!void {
        const fd = conn.claimed_fd[s];
        if (fd < 0) return error.ProtocolViolation;
        const full = try fullPath(path);
        defer allocator.free(full);
        const id = try conn.identity();
        defer allocator.free(id);
        try conn.writeOwner(fd, full, id, true);
        // The slot may still show the store that had it before.
        if (!fault.mutated("live-slot-kept")) try conn.liveForget(s, full);
        test_delay.hit("bind-recorded");
    }

    /// Write `id` as the record in `fd`, and sync it if `durable`. The caller
    /// holds the store's gate and its ownership exclusively. A death at any
    /// point leaves the record of before or this one, never none: a store
    /// without a record is anybody's (#894). So the new one is written over
    /// the old one, and only then is the rest of a longer one cut off.
    fn putRecord(fd: c_int, id: []const u8, durable: bool) Error!void {
        const modelled = hooks and durable;
        const cell = if (hooks) raw_file.Cell("own") else struct {};
        const longer = (fileSize(fd) orelse return error.Io) > id.len;
        // Test mutation: cut first.
        if (fault.mutated("owner-cut-first")) os.truncate(fd, 0) catch return error.Io;
        test_delay.hit("owner-write");
        const held = if (modelled) switch (cell.write(fd, id, 0)) {
            .write => false,
            .held => true,
            .failed => return error.Io,
        } else false;
        if (!held) {
            const wrote = os.pwrite(fd, id.ptr, id.len, 0);
            if (wrote < 0 or @as(usize, @intCast(wrote)) != id.len) return error.Io;
        }
        test_delay.hit("owner-written");
        if (longer) {
            // The cut must not reach the disk before the record.
            try syncRecord(fd, modelled);
            if (modelled and !cell.truncating(fd, id.len)) return error.Io;
            os.truncate(fd, id.len) catch return error.Io;
            test_delay.hit("owner-cut");
        }
        // Test mutation: the record may not survive a power loss.
        if (durable and !fault.mutated("claim-record-unsynced")) try syncRecord(fd, modelled);
    }

    fn syncRecord(fd: c_int, modelled: bool) Error!void {
        const cell = if (hooks) raw_file.Cell("own") else struct {};
        if (hooks and modelled and !cell.syncing(fd)) return error.Io;
        os.sync(fd, .full) catch return error.Io;
        if (hooks and modelled) cell.synced(fd);
    }

    /// Write `id` as the record of the store at `path`, and share the claim
    /// `fd` of it.
    fn writeOwner(conn: *const Conn, fd: c_int, path: []const u8, id: []const u8, durable: bool) Error!void {
        const gate = try openSideFile(path, "mgate");
        defer os.close(gate);
        try conn.lockPatiently(gate);
        var buf: [1300]u8 = undefined;
        const recorded = try readRecord(fd, &buf);
        // Another handle of this set may hold the store too, which then has
        // its record already.
        if (recorded == null or !std.mem.eql(u8, recorded.?, id)) {
            try putRecord(fd, id, durable);
        } else if (durable) try syncRecord(fd, hooks);
        if (durable and !fault.mutated("claim-record-unsynced")) try protect.syncParent(path);
        if (!lock(fd, .shared, .wait)) return error.Io;
    }

    /// Recovery accepted the stores that this open claimed: record that they
    /// are this set's. Those that another set's record named are its own
    /// again only if main still lists them.
    fn recordRecovered(conn: *Conn) Error!void {
        try conn.forgetElsewhere();
        try conn.recordStores(conn.unrecorded & ~conn.unlisted(), true);
        try conn.recordStores(conn.record_due, false);
    }

    /// Record the claims of `stores` (`unrecorded` or `record_due`).
    fn recordStores(conn: *Conn, stores: u32, others: bool) Error!void {
        if (stores == 0) return;
        try conn.forgetElsewhere();
        const id = try conn.identity();
        defer allocator.free(id);
        for (1..max_members) |s| {
            if (stores & slotBit(s) == 0 or conn.own_fd[s] < 0) continue;
            // Synced so that the next open at the other path finds this one.
            const durable = others or try conn.claimedElsewhere(conn.own_fd[s]);
            try conn.writeOwner(conn.own_fd[s], conn.paths[s], id, durable);
            if (!others) test_delay.hit("claim-recorded");
            conn.unrecorded &= ~slotBit(s);
            conn.record_due &= ~slotBit(s);
        }
    }

    /// A store file that left the set (#594), with its gate and its
    /// ownership (`acquireMember`) taken exclusively: no handle of any set
    /// holds the store, and openers wait at the gate until `release`.
    pub const Unowned = struct {
        gate: c_int,
        own: c_int,

        pub fn release(u: Unowned) void {
            os.close(u.own);
            os.close(u.gate);
        }
    };

    /// `Unowned` for a store file this set listed, or why not.
    pub const Departed = union(enum) {
        unowned: Unowned,
        /// A handle of this set still has it attached, or retains it.
        held,
        /// Another set claimed it since (#710).
        other,
    };

    pub fn acquireUnowned(conn: *Conn, path: []const u8) Error!Departed {
        const full = try fullPath(path);
        defer allocator.free(full);
        const id = try conn.identity();
        defer allocator.free(id);
        const deadline = monotonicNs() + conn.wait_ms * std.time.ns_per_ms;
        while (true) {
            const gate = try openSideFile(full, "mgate");
            errdefer os.close(gate);
            try conn.lockPatiently(gate);
            const own = try openSideFile(full, "own");
            errdefer os.close(own);
            const free = if (os.lockFile(own, .exclusive, .no_wait)) |_| true else |err| if (err == error.Busy) false else return error.Io;
            // A bind's exclusive lock comes before its record: wait for it
            // (#795), then `held`.
            const readable = free or lock(own, .shared, .no_wait);
            const other = readable and !fault.mutated("claim-before-record") and try conn.recordedSet(own, id) == .other;
            if (free and !other) return .{ .unowned = .{ .gate = gate, .own = own } };
            os.close(own);
            os.close(gate);
            if (other) return .other;
            if (readable or monotonicNs() >= deadline or fault.mutated("bind-owns-at-once")) return .held;
            test_delay.hit("claim-waits");
            os.sleepUs(1000);
        }
    }

    /// Whom the record of the store at `path` names, and the store's own
    /// contents, for a bind that claimed it (`claimMember`) and found it
    /// protected. Changes no file. `Busy` while another handle holds it.
    /// `commits`: its WAL holds a commit. Frames alone do not count, as a
    /// prepare can leave some (`leavesFrames`).
    pub const Orphan = struct { ours: bool, other: bool, commits: bool, seen: Peek };

    pub fn claimedOrphan(conn: *Conn, s: usize, path: []const u8) Error!Orphan {
        const full = try fullPath(path);
        defer allocator.free(full);
        // Shared when another handle of this set still holds the store.
        os.lockFile(conn.claimed_fd[s], .exclusive, .no_wait) catch |err| {
            if (err != error.Busy) return error.Io;
            // A failed conversion drops the shared lock (flock(2)).
            if (!lock(conn.claimed_fd[s], .shared, .wait)) return error.Io;
            return error.Busy;
        };
        const id = try conn.identity();
        defer allocator.free(id);
        const recorded = try conn.recordedSet(conn.claimed_fd[s], id);
        const store = try conn.peekStore(full);
        return .{ .ours = recorded == .ours, .other = recorded == .other, .commits = store.frames and holdsCommits(full), .seen = store.seen };
    }

    /// Before the store at `path`, which this handle claimed and whose WAL has
    /// no commits (`claimedOrphan`), gets the plain layout: empty that WAL.
    /// Only a WAL without frames may get another name (`protect.unprotect`).
    pub fn dropLeftovers(conn: *Conn, path: []const u8) Error!void {
        const full = try fullPath(path);
        defer allocator.free(full);
        const state = try protect.inspect(full);
        if ((state.hidden_size orelse 0) <= wal_header_size) return;
        var buf: [1100]u8 = undefined;
        const wal = try protect.walPath(&buf, full, true);
        const fd = os.open(wal, .{ .access = .read_write }) catch return error.Io;
        defer os.close(fd);
        try truncateDurably(fd, wal, emptied_wal_size, "orphan");
        conn.log("{s}: frames of a prepare removed", .{full});
    }

    /// Whether a bind may look closer at the protected store at `path`
    /// (`claimedOrphan`): the database its record names is this one or gone,
    /// or it has no record and was never bound. Creates and locks nothing, so
    /// the answer can change.
    pub fn maybeOrphan(conn: *Conn, path: []const u8) Error!bool {
        const full = try fullPath(path);
        defer allocator.free(full);
        var buf: [1100]u8 = undefined;
        const own = bufPrintZ(&buf, "{s}-cwal-own", .{full}) catch return error.Io;
        const recorded: Recorded = blk: {
            const fd = os.open(own, .{ .access = .read }) catch |err| {
                if (err == error.NotFound) break :blk .none;
                return error.Io;
            };
            defer os.close(fd);
            const id = try conn.identity();
            defer allocator.free(id);
            break :blk try conn.recordedSet(fd, id);
        };
        if (recorded != .none) return recorded != .other;
        const peek = conn.peek orelse return false;
        const state = try protect.inspect(full);
        if (@max(state.wal_size orelse 0, state.hidden_size orelse 0) > wal_header_size) return false;
        var seen: Peek = .{};
        try peek(full, null, &seen);
        return seen.marker.txn == 0 and seen.binding == null;
    }

    /// The main database that the record beside `path` names (`buf` holds it),
    /// null without a record. Creates and locks nothing.
    pub fn recordedOwner(path: []const u8, buf: *[1300]u8) Error!?[]const u8 {
        const full = try fullPath(path);
        defer allocator.free(full);
        var name_buf: [1100]u8 = undefined;
        const own = bufPrintZ(&name_buf, "{s}-cwal-own", .{full}) catch return error.Io;
        const fd = os.open(own, .{ .access = .read }) catch |err| return if (err == error.NotFound) null else error.Io;
        defer os.close(fd);
        const text = (try readRecord(fd, buf)) orelse return null;
        return if (OwnerRecord.parse(text)) |record| record.path else null;
    }

    /// Under the gate: claim the store of a dead bind's key, for the undo of
    /// its protection, unless this handle has it already. Null if another set
    /// claimed it since. `os.close` releases it.
    pub fn claimDeadBind(conn: *Conn, path: []const u8) Error!?c_int {
        const full = try fullPath(path);
        defer allocator.free(full);
        const id = try conn.identity();
        defer allocator.free(id);
        var refused: Refused = .busy;
        conn.claim_deadline = 0;
        return conn.acquireMember(full, id, .{ .key = false }, &refused) catch |err| {
            if (err != error.MemberOwned) return err;
            return if (refused == .busy) error.Busy else null;
        };
    }

    fn onlyHandleInProcess(conn: *Conn) bool {
        for (1..registry.len) |i| {
            if (i != conn.id and @atomicLoad(?*Conn, &registry[i], .seq_cst) != null) return false;
        }
        return true;
    }

    /// Before recovery reads markers (#295): add every store that main
    /// lists through its WAL and the opener's member list lacks. That list
    /// comes from main's database file, which a crash during a checkpoint
    /// of main leaves torn, part old pages and part new, so it can miss the
    /// row of an activation that main's WAL holds. Such a checkpoint held
    /// R[main] exclusively, so no commit window was open on main and its WAL
    /// holds complete commits only. A torn commit in main's WAL (no
    /// checkpoint in progress) can drop a row the file still lists, so the
    /// two lists are combined. An extra member is harmless: a member that
    /// no marker of a present member names takes no part in a decision.
    /// One that does not exist holds no frame and is skipped, as is one
    /// another set owns; recovery refuses if a marker names it.
    ///
    /// A store can be in another slot in main's file than in its WAL, if it
    /// was unbound and bound again since the last checkpoint of main (#895).
    /// The WAL's slot counts: a bind writes its first commit after the unbind
    /// is whole on every member, so no recovery brings the old slot back.
    fn addWalListed(conn: *Conn, owners: *[max_members]?*c.sqlite3) Error!void {
        const resolver = conn.resolver orelse return;
        if (fault.mutated("no-wal-listing")) return;
        if (conn.db != null) return error.ProtocolViolation;
        // Main's owner handle when recovery owns main: another connection
        // would get SQLITE_BUSY.
        var db: ?*c.sqlite3 = owners[0];
        defer if (owners[0] == null) if (db) |d| {
            _ = c.sqlite3_close(d);
        };
        if (db == null) {
            if (c.sqlite3_open_v2(conn.paths[0].ptr, &db, c.SQLITE_OPEN_READWRITE, "cwal") != c.SQLITE_OK) return error.Sqlite;
            _ = c.sqlite3_db_config(db, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
        }
        var listing: Listing = .{};
        defer listing.deinit();
        conn.db = db;
        defer conn.db = null;
        try resolver(conn, &listing);
        conn.listed = listing.bindings;
        conn.wal_listed = listing.mask();
        conn.rows_listed |= listing.mask() & ~listing.pending;
        const id = try conn.identity();
        defer allocator.free(id);
        for (1..max_members) |s| {
            const path = listing.paths[s] orelse continue;
            if (conn.has(s)) {
                if (std.mem.eql(u8, conn.paths[s], path)) {
                    // The bind's last commit can be in main's WAL only.
                    if (!conn.replica and !fault.mutated("wal-bind-unfinished")) conn.pending = (conn.pending & ~slotBit(s)) | (listing.pending & slotBit(s));
                    continue;
                }
                conn.log("slot {d}: main's file lists {s}, its WAL {s}", .{ s, conn.paths[s], path });
                // A standby's rows name the source's files.
                if (conn.replica or !std.mem.eql(u8, conn.schemas[s], listing.schemas[s].?)) return error.ProtocolViolation;
                // The store is back at the old path. If the commit that has
                // the new one is torn, recovery drops it, and the old path
                // counts again. A file at the new path may be the store's own,
                // which has the commit.
                const gone = if (os.fileId(path.ptr)) |_| false else |err| err == error.NotFound;
                const refuse = !gone or conn.relocation != null and conn.lost == null or fault.mutated("relisted-refused-early");
                if (refuse or conn.relisted == null) relisted_to.set(path);
                if (refuse) return conn.refuseRelisted(s);
                if (conn.relisted == null) conn.relisted = s;
                continue;
            }
            const file = fileId(path.ptr);
            var head: ?ShmHead = null;
            for (0..max_members) |j| {
                if (!conn.has(j)) continue;
                const same_file = file != null and conn.member_id[j] != null and file.?.same(conn.member_id[j].?);
                if (!same_file and !std.mem.eql(u8, conn.paths[j], path)) continue;
                // Unbound and bound again (#895): main's file still has the
                // slot that the unbind freed.
                if (conn.unlisted() & slotBit(j) == 0 or fault.mutated("rebound-store-refused")) return error.ProtocolViolation;
                if (file == null) continue;
                conn.log("slot {d}: {s} is in slot {d} in main's WAL", .{ j, path, s });
                head = conn.shm_heads[j];
                if (owners[j]) |owner| _ = c.sqlite3_close(owner);
                owners[j] = null;
                conn.unrecorded &= ~slotBit(j);
                conn.record_due &= ~slotBit(j);
                conn.changed &= ~slotBit(j);
                conn.forgetMember(j, .release);
            }
            if (file == null or file.?.links > 1) continue;
            const row = listing.pending & slotBit(s) == 0;
            var refused: Refused = .busy;
            const fd = conn.acquireMember(path, id, if (row) .{ .row = .{ .binding = listing.bindings[s], .deferred = true } } else .{ .key = true }, &refused) catch |err| {
                if (err != error.MemberOwned) return err;
                conn.log("slot {d}: {s} listed in main's WAL is owned by another set", .{ s, path });
                if (row and conn.relocation == null and !fault.mutated("shared-refused-late") and (refused == .shared or refused == .held and try conn.sharesHeld(path, listing.bindings[s]))) {
                    // Nothing was changed yet: the list may only be in main's
                    // WAL, and recovery would drop that activation (`taken`).
                    shared.set(path);
                    return err;
                }
                conn.leaveOut(s, path);
                listing.paths[s] = null;
                // Another set bound the store, so this activation never
                // reached it, or the store has no part of it left: like a
                // commit one of its members lacks, recovery drops it.
                const file_row = conn.rows_unread or conn.file_rows & slotBit(s) != 0;
                if (row and !file_row and !conn.archives and conn.relocation == null and refused != .busy and refused != .claiming and !fault.mutated("taken-activation-kept")) conn.taken |= slotBit(s);
                continue;
            };
            conn.owned_elsewhere &= ~slotBit(s);
            if (refused == .unrecorded) conn.unrecorded |= slotBit(s);
            if (refused == .due) conn.record_due |= slotBit(s);
            conn.log("slot {d}: {s} added from main's WAL", .{ s, path });
            conn.paths[s] = path;
            conn.schemas[s] = listing.schemas[s].?;
            listing.paths[s] = null;
            listing.schemas[s] = null;
            conn.own_fd[s] = fd;
            conn.member_id[s] = file.?;
            conn.present |= slotBit(s);
            if (listing.pending & slotBit(s) != 0) conn.pending |= slotBit(s);
            if (fault.mutated("no-repair-lock")) {
                conn.shm_heads[s] = readShmHead(conn.paths[s]);
            } else if (try conn.ownMemberLogged(s)) |owner| {
                owners[s] = owner;
                // The late-alone path read it before SQLite mapped the -shm.
                conn.shm_heads[s] = head orelse readShmHead(conn.paths[s]);
            }
        }
    }

    /// Main lists the store of slot `s` at `relisted_to`, but it is at the
    /// path that main's database file has.
    fn refuseRelisted(conn: *Conn, s: usize) Error {
        if (!fault.mutated("relisted-unnamed")) {
            relisted.set(conn.schemas[s]);
            relisted_from.set(conn.paths[s]);
        }
        return error.ProtocolViolation;
    }

    /// The members that main, read through its WAL, no longer lists: their
    /// unbind is not in its database file yet. Only while the set is opened.
    /// A standby's members are those of its apply record.
    fn unlisted(conn: *const Conn) u32 {
        if (conn.replica) return 0;
        return conn.present & ~((conn.wal_listed orelse return 0) | 1);
    }

    /// With `-alive` held exclusively (no other handle has the set open):
    /// repair interrupted commits before SQLite reads any WAL file, reset
    /// the shared page, then share `-alive`.
    fn recoverAlone(conn: *Conn) Error!void {
        conn.log("alone", .{});
        conn.recovered_alone = true;
        const p = conn.snap.?;
        // Read and clear the clean-close flag before recovery: from here
        // until this handle's last close, a death leaves it clear.
        const ended: Ended = .of(p);
        const clean = ended == .closed;
        conn.began_clean = clean;
        conn.ended = ended;
        conn.changed = 0;
        try conn.checkChanged();
        // The stamps of another layout's page are no stamps. They are gone
        // from the disk before `clean` can say that they count.
        if (!hasLive(@atomicLoad(u32, &p.layout, .seq_cst))) p.live = @splat(.{});
        // An earlier release cleared the flag and may have changed any file:
        // `settleLive` compares the members' stamps, and another store's goes.
        if (ended == .unknown and !fault.mutated("absent-live-kept")) for (&p.live, 0..) |*stamp, i| {
            if (!conn.has(i)) try conn.liveUnknown(stamp);
        };
        if ((clean or fault.mutated("reset-unclean")) and conn.relocation == null and (conn.unrecorded | conn.owned_elsewhere != 0 or fault.mutated("reset-without-record"))) try conn.restoreReset();
        // `acceptChanged` clears the flag for a store that was changed.
        const kept = conn.changed != 0 and !fault.mutated("changed-flag-early");
        if (!kept and clean) {
            carryStamps(p);
            // So that `live` counts from here, not only once this open ends
            // well. The rest of the page is as in layout 10, whose stamps in
            // `live` must be gone from the disk first.
            if (@atomicLoad(u32, &p.layout, .seq_cst) == 10) {
                try conn.syncSnap();
                @atomicStore(u32, &p.layout, snap_layout, .seq_cst);
            }
        }
        if (!kept) @atomicStore(u32, &p.clean, if (conn.changed != 0) 0 else conn.openedClean(), .seq_cst);
        // The cleared flag reaches the disk before any commit can take a
        // number (#561). The page is a shared mapping: writeback stores its
        // OS pages in any order, so a power loss could otherwise keep an
        // older first page (a set flag and an old counter) beside newer
        // stamps of a later clean close, and the next alone open would
        // trust that counter. With the flag durably clear, the disk shows
        // it set only after this session's own last close wrote it; if that
        // close's stamps or flag did not reach the disk, recovery reads the
        // markers.
        if (!kept and !fault.mutated("snap-clean-unsynced")) {
            try conn.syncSnap();
            test_delay.hit("snap-synced");
        }
        const max_txn = conn.recover(clean) catch |err| {
            conn.keepProof(clean);
            return err;
        };
        // `settleLive` asks the page which binds are unfinished.
        conn.pending &= conn.present;
        @atomicStore(u32, &p.pending, conn.pending, .seq_cst);
        conn.settleLive(clean) catch |err| {
            if (!fault.mutated("settle-clean-lost")) conn.keepProof(clean);
            return err;
        };
        const seq = @atomicLoad(u64, &p.seq, .seq_cst);
        const layout = @atomicLoad(u32, &p.layout, .seq_cst);
        if (!hasLive(layout) and layout != 10) {
            // Another layout's header: its counters mean something else.
            @atomicStore(u64, &p.ctr, 0, .seq_cst);
            @atomicStore(u64, &p.ckpt, 0, .seq_cst);
        }
        p.data = std.mem.zeroes([2]Data);
        p.repl = std.mem.zeroes(ReplShared);
        @atomicStore(u64, &p.schema_wait, 0, .seq_cst);
        @atomicStore(u64, &p.schema_rest, 0, .seq_cst);
        @atomicStore(u32, &p.schema_refused, 0, .seq_cst);
        for (&p.sync_since) |*since| @atomicStore(u64, since, 0, .seq_cst);
        @atomicStore(u64, &p.cur, 0, .seq_cst);
        // Prepared transactions' holds, from their sidecars (#401). Their
        // marker numbers are on no member yet, and resolution commits
        // under them: the counter starts past them too.
        const prep_max = try conn.rebuildHolds(&p.data[0]);
        const prep_floor = if (fault.mutated("prep-no-ctr")) max_txn else @max(max_txn, prep_max);
        // A promoted node's floor (#406): numbers its members' copied
        // source markers took, which a clean open does not read.
        const ctr_floor = if (fault.mutated("marker-floor-ignored")) prep_floor else @max(prep_floor, conn.ctr_floor);
        const taken = if (fault.mutated("recovery-lowers-counter")) 0 else @atomicLoad(u64, &p.ctr, .seq_cst);
        @atomicStore(u64, &p.ctr, @max(taken, ctr_floor), .seq_cst);
        // Membership, from the member list this handle read at open.
        @atomicStore(u32, &p.present, conn.present, .seq_cst);
        @atomicStore(u64, &p.generation, 0, .seq_cst);
        @atomicStore(u32, &p.layout, snap_layout, .seq_cst);
        if (conn.changed == 0) @atomicStore(u32, &p.clean, stamps_live, .seq_cst);
        // A holder that died mid-update left `seq` odd.
        @atomicStore(u64, &p.seq, (seq | 1) + 1, .seq_cst);
        conn.generation = 0;
        if (hooks) snap_model.written(conn.snap_fd, p);
        if (!lock(conn.alive_fd, .shared, .wait)) return error.Io;
    }

    /// This open ends with an error after it cleared the clean-close flag. The
    /// recovery for a relocation or a removal of lost stores writes no database
    /// file, so if it dropped no commit the stamps still show which files are
    /// as the last close left them.
    fn keepProof(conn: *Conn, clean: bool) void {
        if ((conn.relocation != null or conn.lost != null and !fault.mutated("lost-clean-lost")) and !conn.recovery_cut and clean and !fault.mutated("relocate-clean-lost")) @atomicStore(u32, &conn.snap.?.clean, closed_cleanly, .seq_cst);
    }

    /// Refuse a set with a store that something other than Zova changed since
    /// its last process ended, or let a relocation decide (`changed`). Nothing
    /// is written, so the next open answers the same.
    fn checkChanged(conn: *Conn) Error!void {
        const p = conn.snap.?;
        conn.leaving = 0;
        conn.changed |= switch (conn.ended) {
            .unknown => 0,
            .closed => try conn.changedStores(p, true),
            .died => try conn.changedStores(p, false),
        };
        if (conn.changed == 0 or conn.relocation != null) return;
        store_changed.set(conn.paths[@ctz(conn.changed)]);
        store_changed_standby = conn.replica;
        return conn.refuseRecovery("a store's file was changed outside Zova", @atomicLoad(u64, &p.ctr, .seq_cst));
    }

    /// `clean` of a set that this handle opens alone, until it is recovered:
    /// a death meanwhile leaves the stamps that count now.
    fn openedClean(conn: *Conn) u32 {
        const p = conn.snap.?;
        const live = conn.ended != .unknown and hasLive(@atomicLoad(u32, &p.layout, .seq_cst));
        return if (live or fault.mutated("live-early")) stamps_live else 0;
    }

    /// The stores whose file has another size or modification time than Zova
    /// left it with, although main has the same: something other than Zova
    /// changed or replaced that file alone, perhaps with an older copy, which
    /// nothing else would show (#631). A restore of the whole set changes main
    /// too, or keeps all times. None if the page says nothing of main. A store
    /// that it says nothing of is left out, and so is one that another set
    /// claimed since, which is not among the members yet (`acquireMembers`).
    fn changedStores(conn: *Conn, page: *const SnapPage, closed: bool) Error!u32 {
        const same = try conn.asLeft(page, closed, 0) orelse false;
        if (!same and !fault.mutated(if (closed) "changed-with-main" else "live-with-main")) return 0;
        var changed: u32 = 0;
        for (1..max_members) |i| {
            if (!conn.has(i) or try conn.asLeft(page, closed, i) orelse true) continue;
            if (page.live[i].who == LiveStamp.leaving and (conn.wal_listed orelse 0) & slotBit(i) == 0) conn.leaving |= slotBit(i) else changed |= slotBit(i);
        }
        return if (fault.mutated(if (closed) "changed-unseen" else "live-unseen")) 0 else changed;
    }

    /// The size and times of member `i`'s file; null if there is no such file,
    /// which SQLite's open of it reports. While they cannot be read, nothing
    /// shows whether the file is as Zova left it: this open ends before it
    /// accepts an older copy or leaves a stamp that the file does not match
    /// (#919).
    fn stampOf(conn: *Conn, i: usize) Error!?FileStamp {
        if (fault.shouldFail("member-status")) return error.Io;
        return os.readStamp(conn.paths[i].ptr) catch |err| if (err == error.NotFound) null else error.Io;
    }

    /// Whether member `i`'s file is as Zova left it, or null if the page says
    /// nothing of it or there is no such file. A clean close's stamp counts
    /// first. It gives none to a store that the last handle did not have,
    /// because the file was missing or unusable: `live` still shows what a
    /// checkpoint left of it.
    fn asLeft(conn: *Conn, page: *const SnapPage, closed: bool, i: usize) Error!?bool {
        const found = conn.stampOf(i) catch |err| if (fault.mutated("unread-status-unchanged")) null else return err;
        const now = found orelse return null;
        const then = page.stamps[i];
        if (closed and stampsCount(page) and !conn.stamps_elsewhere and (then.size != 0 or fault.mutated("changed-no-stamp"))) {
            return if (fault.mutated("changed-by-identity")) now.same(then) else now.sameContent(then);
        }
        if (closed and fault.mutated("absent-stamp-unread")) return null;
        if (conn.stamps_elsewhere and !fault.mutated("live-elsewhere")) return null;
        const live = &page.live[i];
        if (!hasLive(@atomicLoad(u32, &page.layout, .seq_cst)) or !live.known()) return null;
        return live.shows(now);
    }

    /// Whether the last handle closed the set cleanly, with every commit in the
    /// files, and main and member `i` are as it left them: nothing newer of
    /// that store can be elsewhere (#922). `live` does not show it: the store's
    /// WAL can have commits that came after the checkpoint.
    pub fn leftComplete(conn: *Conn, i: usize) bool {
        const p = conn.snap orelse return false;
        if (fault.mutated("complete-by-live")) return (conn.asLeft(p, false, i) catch null) orelse false;
        if (conn.ended != .closed or conn.stamps_elsewhere or !stampsCount(p)) return false;
        for ([_]usize{ 0, i }) |m| {
            const now = (conn.stampOf(m) catch null) orelse return false;
            if (p.stamps[m].size == 0 or !now.sameContent(p.stamps[m])) return false;
        }
        return true;
    }

    /// Whether `stamps` are those of the last clean close, and synced.
    fn stampsCount(page: *const SnapPage) bool {
        return page.stamps_sum == stampsSum(&page.stamps) or fault.mutated("changed-any-stamps");
    }

    /// Before the page stops saying that the set was closed cleanly: what that
    /// close left of each file goes to `live`, also of a store that this handle
    /// does not have. So neither a death nor a close loses it before the store
    /// is back.
    fn carryStamps(page: *SnapPage) void {
        if (!stampsCount(page) or fault.mutated("stamps-not-carried")) return;
        for (&page.live, page.stamps) |*live, then| {
            if (then.size == 0 or live.known() and live.shows(then)) continue;
            live.* = .of(then, live.who);
        }
    }

    /// Member `i`'s database file is about to change: a checkpoint holds its
    /// lock, or this handle has the set alone.
    fn liveChanging(conn: *Conn, i: usize) Error!void {
        const p = conn.snap orelse return;
        conn.db_unsynced |= slotBit(i);
        if (fault.mutated("live-kept")) return;
        const who = LiveStamp.whoOf(conn.paths[i]);
        for (&p.live, 0..) |*stamp, j| {
            // Another handle may have the store under another spelling of its
            // path, so the slot's own stamp goes in any case.
            if (j == i or stamp.who == who) try conn.liveUnknown(stamp);
        }
    }

    /// Make `stamp` unknown, on the disk too, unless it is. If that fails, the
    /// caller does not change the file, and the stamp stays (#931).
    fn liveUnknown(conn: *Conn, stamp: *LiveStamp) Error!void {
        const before = @atomicLoad(u64, &stamp.sum, .seq_cst);
        if (before == LiveStamp.unknown) return;
        // A death in between leaves `unsynced`, so that the next caller syncs
        // again.
        @atomicStore(u64, &stamp.sum, if (fault.mutated("live-sync-once")) LiveStamp.unknown else LiveStamp.unsynced, .seq_cst);
        test_delay.hit("live-unsynced");
        if (!fault.mutated("live-unsynced")) {
            conn.syncSnap() catch |err| {
                if (!fault.mutated("live-sync-once") and !fault.mutated("live-lost-unsynced")) @atomicStore(u64, &stamp.sum, before, .seq_cst);
                return err;
            };
        } else if (hooks) snap_model.written(conn.snap_fd, conn.snap.?);
        @atomicStore(u64, &stamp.sum, LiveStamp.unknown, .seq_cst);
        test_delay.hit("live-unknown");
    }

    /// Whether the bind of member `i` has not finished. The store is not the
    /// set's yet, so what happens to its file is no change of the set, and
    /// the file gets no stamp (#934). The page has the answer as soon as the
    /// bind's last commit is visible, which this handle may not have read yet.
    /// A standby's members are those of its apply record.
    fn bindUnfinished(conn: *const Conn, i: usize) bool {
        if (conn.replica or fault.mutated("live-pending-stamped")) return false;
        return @atomicLoad(u32, &conn.snap.?.pending, .seq_cst) & slotBit(i) != 0;
    }

    /// Member `i`'s database file is synced, and nothing else changes it now.
    fn liveKnown(conn: *Conn, i: usize) void {
        const p = conn.snap orelse return;
        if (conn.bindUnfinished(i)) return;
        const stamp = &p.live[i];
        const who = LiveStamp.whoOf(conn.paths[i]);
        if (stamp.who != who and !fault.mutated("live-any-who")) return;
        const now: LiveStamp = .of(os.fileStamp(conn.paths[i].ptr) orelse return, who);
        stamp.size = now.size;
        stamp.mtime_ns = now.mtime_ns;
        if (fault.mutated("live-any-who")) stamp.who = who;
        @atomicStore(u64, &stamp.sum, now.sum, .seq_cst);
        if (hooks) snap_model.written(conn.snap_fd, p);
        test_delay.hit("live-known");
    }

    /// Slot `s` has, or is about to get, the store at `path`, whose file
    /// something other than a checkpoint changes: a bind, a relocation or a
    /// change of its protection. It has no stamp until `liveSynced` or its next
    /// checkpoint.
    pub fn liveForget(conn: *Conn, s: usize, path: []const u8) Error!void {
        const p = conn.snap orelse return;
        const who = LiveStamp.whoOf(path);
        for (&p.live, 0..) |*stamp, j| {
            if (j != s and stamp.who != who) continue;
            try conn.liveUnknown(stamp);
            stamp.who = if (j == s) who else 0;
        }
    }

    /// The stamps in `live`, for `liveBack`.
    pub const Lives = [max_members]LiveStamp;

    pub fn liveNow(conn: *Conn) Lives {
        return if (conn.snap) |p| p.live else @splat(.{});
    }

    /// A call that dropped the stamps of `members`, or gave them others, has
    /// failed, and with it what the stamps would have hidden: they are as
    /// `before` again (#931). With `unwritten`, only that of a file which the
    /// call did not write.
    pub fn liveBack(conn: *Conn, members: u32, before: *const Lives, unwritten: bool) void {
        const p = conn.snap orelse return;
        if (fault.mutated("live-not-back")) return;
        for (&p.live, before, 0..) |*stamp, then, i| {
            if (members & slotBit(i) == 0 or !then.known()) continue;
            if (unwritten and !then.shows(os.fileStamp(conn.paths[i].ptr) orelse continue)) continue;
            @atomicStore(u64, &stamp.sum, LiveStamp.unsynced, .seq_cst);
            stamp.size = then.size;
            stamp.mtime_ns = then.mtime_ns;
            stamp.who = then.who;
            @atomicStore(u64, &stamp.sum, then.sum, .seq_cst);
        }
        if (hooks) snap_model.written(conn.snap_fd, p);
        conn.syncSnap() catch {};
    }

    /// Before the commit that takes slot `s` out of the set. Main's file can
    /// still list the store after a death, but once that commit is whole, what
    /// is in the store's file is no longer this set's business. So the stamp
    /// counts only while the set has the store (`changedStores`), and no
    /// checkpoint gives it another one. A store that gets the slot drops it.
    pub fn liveLeaving(conn: *Conn, s: usize) Error!void {
        const p = conn.snap orelse return;
        if (fault.mutated("live-departed-kept") or fault.mutated("live-slot-kept")) return;
        const stamp = &p.live[s];
        const then = stamp.*;
        conn.leaving_who[s] = then.who;
        if (!then.known() or fault.mutated("live-departed-early")) {
            try conn.liveUnknown(stamp);
            stamp.who = LiveStamp.leaving;
            return;
        }
        @atomicStore(u64, &stamp.sum, LiveStamp.unsynced, .seq_cst);
        var left = then;
        left.who = LiveStamp.leaving;
        stamp.who = left.who;
        @atomicStore(u64, &stamp.sum, left.sumOf(), .seq_cst);
        try conn.syncSnap();
        test_delay.hit("live-leaving");
    }

    /// That commit failed: the store keeps slot `s`. This handle can lack it,
    /// and its path, if its file is lost (#630).
    pub fn liveStays(conn: *Conn, s: usize) void {
        const p = conn.snap orelse return;
        const stamp = &p.live[s];
        if (stamp.who != LiveStamp.leaving or fault.mutated("live-leaving-kept")) return;
        const known = stamp.known();
        @atomicStore(u64, &stamp.sum, if (known) LiveStamp.unsynced else stamp.sum, .seq_cst);
        stamp.who = if (conn.has(s)) LiveStamp.whoOf(conn.paths[s]) else conn.leaving_who[s];
        if (known) @atomicStore(u64, &stamp.sum, stamp.sumOf(), .seq_cst);
        if (hooks) snap_model.written(conn.snap_fd, p);
    }

    /// The checkpoint of `f`'s member ends with copied pages that SQLite did
    /// not sync, since a reader kept it from copying every frame. Sync them,
    /// or a death would leave the file without a stamp. If that fails, a later
    /// sync would not report the lost writes, so SQLite copies every frame
    /// again: it still has the checkpoint lock, and any reader can use a lower
    /// nBackfill.
    fn syncPartialCheckpoint(conn: *Conn, f: *File) void {
        if (conn.db_unsynced & slotBit(f.member) == 0 or fault.mutated("live-partial-unsynced")) return;
        if (ioSync(@ptrCast(f), if (os.full_fsync) c.SQLITE_SYNC_FULL else c.SQLITE_SYNC_NORMAL) == c.SQLITE_OK or fault.mutated("live-partial-copied")) return;
        const attempted = conn.attemptedOf(f.member) orelse return;
        const backfill: *u32 = @ptrFromInt(@intFromPtr(attempted) - 128 + 96);
        @atomicStore(u32, backfill, 0, .seq_cst);
        conn.log("member {d}: sync after a partial checkpoint failed, nBackfill 0", .{f.member});
    }

    /// Nothing changes member `i`'s database file now, but a process that died
    /// or a write past SQLite may have left it unsynced: sync it, or a power
    /// loss could keep its stamp and an older file. If that fails, the file
    /// stays without a stamp, and a change of it unseen.
    pub fn liveSynced(conn: *Conn, i: usize) void {
        if (!fault.mutated("live-settled-unsynced")) protect.syncDatabaseFile(conn.paths[i]) catch |err| {
            conn.log("member {d}: no stamp, its sync failed: {s}", .{ i, @errorName(err) });
            return;
        };
        conn.liveKnown(i);
    }

    /// The file of member `i` as it is now, if `settleLive` gives it a stamp.
    fn settles(conn: *Conn, i: usize) Error!?FileStamp {
        // `acceptChanged` drops the stamp of a store that was changed.
        if (!conn.has(i) or conn.changed & slotBit(i) != 0 or conn.bindUnfinished(i)) return null;
        // Main's file lists it still, but its unbind is done.
        if (conn.snap.?.live[i].who == LiveStamp.leaving) if (conn.wal_listed) |listed| if (listed & slotBit(i) == 0) return null;
        return conn.stampOf(i) catch |err| if (fault.mutated("unread-status-settled")) null else err;
    }

    /// Recovery is done, and this handle still has the set alone: `live` gets
    /// this handle's paths, and every file a stamp. One that its file does not
    /// match goes, or a later death would show a change that this open has
    /// accepted, as with a set restored as a whole. After a clean close, a
    /// file as that close left it needs no sync if its checkpoint was complete.
    /// Any other file without a stamp does (`liveSynced`): a process died in
    /// its checkpoint, for example.
    ///
    /// All stamps that do not match go first, and main gets its new one last.
    /// A death in between must not leave main as its stamp shows it beside a
    /// store that still has the stamp of a file from before the restore.
    fn settleLive(conn: *Conn, clean: bool) Error!void {
        const p = conn.snap.?;
        const proven = clean and p.stamps_sum == stampsSum(&p.stamps);
        // The mutation goes through the members once, main first.
        const in_order = fault.mutated("live-settled-in-order");
        if (!in_order) for (&p.live, 0..) |*stamp, i| {
            const now = try conn.settles(i) orelse continue;
            if (stamp.known() and (stamp.shows(now) or fault.mutated("live-restored-kept"))) continue;
            try conn.liveUnknown(stamp);
        };
        for (0..max_members) |n| {
            const i = if (in_order) n else (n + 1) % max_members;
            const stamp = &p.live[i];
            const now = try conn.settles(i) orelse continue;
            const who = LiveStamp.whoOf(conn.paths[i]);
            if (stamp.known()) {
                if (stamp.shows(now)) {
                    if (stamp.who != who) stamp.* = .of(now, who);
                    continue;
                }
                if (!in_order) continue;
                try conn.liveUnknown(stamp);
            }
            test_delay.hit(if (i == 0) "live-settle-main" else "live-settle-store");
            if (proven and now.sameContent(p.stamps[i]) and !conn.keepsWalFrames(i)) {
                stamp.* = .of(now, who);
                continue;
            }
            stamp.* = .{ .who = who };
            if (!fault.mutated(if (i == 0) "live-main-unsettled" else "live-store-unsettled")) conn.liveSynced(i);
        }
    }

    /// A relocation takes stores that something other than Zova changed, and
    /// checked them. A source history cannot go on from them: the standbys
    /// may have commits that such a file lacks (F10). The interruption is
    /// recorded before the evidence, the clean-close flag, goes.
    pub fn acceptChanged(conn: *Conn) Error!void {
        if (conn.changed == 0) return;
        if (conn.repl) |r| if (!fault.mutated("changed-history-goes-on")) {
            _ = r.lock(true) catch return error.Io;
            defer r.unlock();
            r.invalidate(.discontinuity, @ctz(conn.changed)) catch return error.Io;
        };
        test_delay.hit("changed-accepted");
        if (fault.shouldFail("accept-changed")) return error.Io;
        const p = conn.snap.?;
        // `live` refuses the file until the relocation is saved
        // (`acceptedSaved`), also after a death or a failure.
        if (conn.began_clean) carryStamps(p);
        if (fault.mutated("live-accepted-early")) try conn.acceptedSaved();
        // The disk has them before it says that they count, and never that
        // nothing does: a sync that fails, or a power loss, must not accept
        // the files (#931).
        if (fault.mutated("accepted-flag-cleared")) @atomicStore(u32, &p.clean, 0, .seq_cst);
        try conn.syncSnap();
        @atomicStore(u32, &p.clean, stamps_live, .seq_cst);
        try conn.syncSnap();
    }

    /// The relocation that takes the changed stores is saved: what
    /// `-cwal-snap` still says of the files before them goes. A death before
    /// this leaves them refused, and the same relocation can be repeated.
    pub fn acceptedSaved(conn: *Conn) Error!void {
        for (0..max_members) |i| {
            if (conn.changed & slotBit(i) != 0 and !fault.mutated("live-accepted-kept")) try conn.liveForget(i, conn.paths[i]);
        }
    }

    /// After `acceptedSaved`, with the set still held alone: from here on,
    /// another file in the place of one of the taken stores is seen, also after
    /// a death (#930).
    pub fn acceptedStamped(conn: *Conn) void {
        if (fault.mutated("live-accepted-unstamped")) return;
        for (0..max_members) |i| {
            if (conn.changed & slotBit(i) != 0 and conn.has(i)) conn.liveSynced(i);
        }
    }

    /// Write `-cwal-snap`'s mapping to the disk.
    fn syncSnap(conn: *Conn) Error!void {
        if (fault.shouldFail("sync-snap")) return error.Io;
        os.syncMapping(@ptrCast(@alignCast(conn.snap.?)), snap_page_size, conn.snap_fd) catch return error.Io;
        if (hooks) snap_model.synced(conn.snap_fd, conn.snap.?);
    }

    /// Repair interrupted cross-file commits. Runs only while this handle is
    /// the only one with the set open, before SQLite opens any member. For
    /// every marker number on the members, newest first: commit `n` is torn
    /// if a member of its mask has an older newest marker (`<`); it is then
    /// dropped from the members whose newest commit it is. A dead or failed
    /// commit's members were fenced, so nothing committed on them after it.
    /// Repeated until nothing is torn, and only then are the WALs cut
    /// (`Cuts`), so that a refusal leaves the set as the crash left it. If a
    /// member lacks a commit that was finished, its WAL was lost or damaged,
    /// and the set is refused. The commit under a dropped one is as a
    /// rule whole: its members were not fenced when the newer one began. But
    /// the removal of a lost store (`Lost`) can follow a commit that the store
    /// lacks (#630), and a dead bind can hide that the store has another set
    /// (#710). Once such a commit of main is dropped, main's list has the
    /// store again. A pass takes back only what a member lacks: dropping a
    /// member's newest commit never puts its marker under a commit it has.
    /// So a crash between two cuts changes nothing: the next open finds the
    /// rest of them. Idempotent, so a crash during recovery leaves it to
    /// be run again. Returns the newest marker number found.
    fn recover(conn: *Conn, clean: bool) Error!u64 {
        var max_txn: u64 = 0;
        var began_clean = clean;
        var cuts: Cuts = .{};
        defer cuts.clear();
        // Another set's recovery can run inside this one (`shares`).
        const outer = Cuts.current;
        Cuts.current = &cuts;
        defer Cuts.current = outer;
        if (conn.relocation) |r| r.unlisted = false;
        while (conn.recoverOnce(began_clean, &cuts, &max_txn) catch |err| {
            // Whatever it refuses the set for, main does not list the store
            // that the call names: that is the reason the caller can use.
            if (conn.relocation) |r| if (r.unlisted and !fault.mutated("relocate-unlisted-unsaid")) switch (err) {
                error.ProtocolViolation, error.MemberOwned, error.Busy => r.refused = true,
                else => {},
            };
            return err;
        }) {
            if (conn.relocation) |r| r.unlisted = false;
            test_delay.pause("recover-again");
            test_delay.hit("recover-again");
            began_clean = false;
        }
        try conn.recordRecovered();
        return max_txn;
    }

    /// Whether it added a commit to `cuts`, so that the members must be listed
    /// and checked again without it. If it finds none, it makes the cuts.
    /// `clean`: the set was closed cleanly (`began_clean`).
    fn recoverOnce(conn: *Conn, clean: bool, cuts: *Cuts, max_txn: *u64) Error!bool {
        conn.taken = 0;
        conn.relisted = null;
        fault.event("recover-begin");
        test_delay.pause("recover-begin");
        test_delay.hit("recover-begin");
        // Before it reads or changes a member's files, recovery owns every
        // member (`ownMember`), and Busy if another connection has one open
        // (#351): until the handles close, no other connection can map a
        // -shm, so reading the heads (open and close) drops no lock of this
        // process, a torn commit cannot be checkpointed before its WAL is
        // truncated, and each -shm can be reset for the next connection.
        var owners: [max_members]?*c.sqlite3 = @splat(null);
        defer for (owners) |l| {
            if (l) |d| _ = c.sqlite3_close(d);
        };
        // A member this process cannot write is not owned (`ownMember`):
        // recovery neither reads nor resets its -shm, and refuses with Busy
        // if a repair would truncate its WAL.
        const owning = !fault.mutated("no-repair-lock");
        if (owning) {
            for (0..max_members) |i| {
                if (conn.has(i)) owners[i] = try conn.ownMemberLogged(i);
            }
        }
        // Nothing to repair, and no marker read needed (#303), when the
        // last handle closed rather than died, no member has a WAL frame and
        // every member file is as that handle left it. A torn commit needs a
        // death, which leaves the flag clear, or a write outside the
        // protocol: one not yet checkpointed leaves WAL frames, and one
        // checkpointed changes the member's stamp. The page's counter, of the
        // current layout, is past every marker number, so `recoverAlone`
        // needs no maximum from the members.
        if (conn.relocation) |r| if (cuts.list.items.len == 0 and !conn.recovery_cut) {
            r.unchanged = if (clean) conn.sameContent(&conn.snap.?.stamps) else 0;
        };
        last_recovery_read_markers = conn.relocation != null or conn.lost != null or conn.owned_elsewhere != 0 or !(clean and !conn.anyWalFrames() and conn.membersUnchanged(&conn.snap.?.stamps));
        if (!last_recovery_read_markers) {
            // A standby reader's member list is the apply record's cut,
            // read before this open held `-alive`: an applier may have
            // applied a membership change and closed since. No applier has
            // the set open now, so its record is final: resolve again. (An
            // applier's list is its own record, under the standby's lock.)
            if (conn.replica and conn.role == .reader) try conn.addWalListed(&owners);
            try conn.resetShms(if (owning) &owners else null);
            return false;
        }
        // The late-alone path read them before SQLite mapped the -shm files.
        if (conn.opened_alone and !fault.mutated("heads-before-ownership")) {
            for (0..max_members) |i| {
                if (conn.has(i) and (!owning or owners[i] != null)) conn.shm_heads[i] = readShmHead(conn.paths[i]);
            }
        }
        try conn.addWalListed(&owners);
        if (conn.lost) |l| l.verify(l, conn, &owners) catch |err| {
            l.refused = true;
            return err;
        };
        // The list has the stores that a process bound before it died.
        if (!fault.mutated("live-file-listed")) try conn.checkChanged();
        if (conn.relocation) |r| r.verify(r, conn, &owners) catch |err| {
            r.refused = true;
            return err;
        };
        const lost = if (conn.lost) |l| l.slots else 0;
        var markers: [max_members]Marker = @splat(.{});
        for (0..max_members) |i| {
            if (!conn.has(i)) continue;
            // A standby's markers are the source's: recovery must not roll
            // back an apply by them (report 3.7).
            markers[i] = if (conn.replica) .{} else try recoveredMarker(owners[i], conn.paths[i], conn.busyWait());
            max_txn.* = @max(max_txn.*, markers[i].txn);
            conn.log("recover member {d} txn={d} mask={d}", .{ i, markers[i].txn, markers[i].mask });
            if (try conn.markerReset(i, owners[i], markers[i])) {
                marker_reset.set(conn.paths[i]);
                return conn.refuseRecovery("a store's marker was reset by another set's bind", max_txn.*);
            }
        }
        // A store that main no longer lists is no member (#895): the unbind
        // renewed every marker that named it, and its own can name stores
        // that were unbound after it. It lacks no commit either. If the unbind
        // is torn, the next pass lists the store again, once it is cut.
        const members = if (fault.mutated("unlisted-counted") or fault.mutated("unlisted-lacks")) conn.present else conn.present & ~conn.unlisted();
        if (fault.mutated("unlisted-lacks")) for (&markers, 0..) |*marker, i| {
            if (conn.unlisted() & slotBit(i) != 0) marker.* = .{};
        };
        var fds: [max_members]c_int = @splat(-1);
        defer for (fds) |fd| {
            if (fd >= 0) os.close(fd);
        };
        var keep: [max_members]i64 = @splat(0);
        var dropped: u32 = 0;
        var done: u32 = 0;
        var newest_only = fault.mutated("single-newest-recovery");
        while (true) {
            // The newest number not yet handled.
            var n: u64 = 0;
            for (0..max_members) |i| {
                if (members & ~done & slotBit(i) != 0 and markers[i].txn > n) n = markers[i].txn;
            }
            if (n == 0) break;
            var holders: u32 = 0;
            var mask: u32 = 0;
            for (0..max_members) |i| {
                if (members & slotBit(i) == 0 or markers[i].txn != n) continue;
                // Marker numbers are unique: every member with this number
                // carries the same member set.
                if (holders != 0 and markers[i].mask != mask) return conn.refuseRecovery("markers disagree", n);
                mask = markers[i].mask;
                holders |= slotBit(i);
            }
            done |= holders;
            // Main alone still has the dead activation of a store that
            // another set took (#710).
            const taken = if (holders == 1) mask & conn.taken else 0;
            // The members whose files can tell whether they have the commit.
            const needed = mask & ~taken & ~lost;
            if (needed & ~members != 0 and mask & holders == holders and fds[0] >= 0 and !fault.mutated("torn-list-kept")) {
                conn.log("marker {d} names a store that a torn commit of main may have unlisted", .{n});
                break;
            }
            if (needed & conn.owned_elsewhere != 0) {
                // The commit needs a store another set has claimed (#295
                // section 9.3): main still lists it.
                conn.log("marker {d} names a store another set owns", .{n});
                elsewhere.set(conn.elsewhere[@ctz(needed & conn.owned_elsewhere)].?);
                return error.MemberOwned;
            }
            if (mask & holders != holders or needed & ~members != 0) {
                recovery_absent = needed & ~members;
                return conn.refuseRecovery("marker outside its member set", n);
            }
            var torn = taken != 0;
            var lacking: u32 = 0;
            // One of those that lack it, and not because a pass before
            // dropped it there.
            var lacks_at: ?usize = null;
            for (0..max_members) |i| {
                if (needed & slotBit(i) == 0) continue;
                const lacks = if (fault.mutated("ne-rule")) markers[i].txn != n else markers[i].txn < n;
                if (!lacks) continue;
                lacking |= slotBit(i);
                if (lacks_at == null and !cuts.has(conn.paths[i], n)) lacks_at = i;
            }
            if (lacking != 0) torn = true;
            // This pass drops a later commit from one of its members, and has
            // not read what that one has below it: a finished commit there can
            // show that this one was finished too. The next pass decides.
            if (torn and needed & dropped != 0 and !fault.mutated("dropped-same-pass")) break;
            // A dead or failed commit keeps its members until it is cut, and
            // each commit is synced in all of them before the next can begin
            // there. So a later one that stays, in any member, shows that this
            // one was finished: the member that lacks it lost it (#937). A
            // commit that is no member's newest one: `requireOlder`.
            if (torn and cuts.finished == 0 and !fault.mutated("finished-undone")) for (0..max_members) |i| {
                if (needed & ~(if (fault.mutated("dropped-proves")) 0 else dropped) & slotBit(i) == 0 or markers[i].txn <= n) continue;
                cuts.finished = n;
                if (lacks_at) |at| cuts.lacks.set(conn.paths[at]);
            };
            // Neither does a crash leave two interrupted commits in one
            // member, one over the other. Only a removal of lost stores can
            // commit over one: it takes the store that lacks the commit out of
            // main's list, and does not name it. If main had the upper one and
            // still listed that store, it was no removal. If main lost it,
            // nothing tells.
            if (torn and cuts.finished == 0 and !fault.mutated("dropped-twice")) for (0..max_members) |i| {
                if (holders & slotBit(i) == 0) continue;
                const above = cuts.above(conn.paths[i]) orelse continue;
                const stays = if (cuts.has(conn.paths[0], above.txn) and !fault.mutated("listed-unasked")) above.listed else 0;
                if (above.mask & 1 != 0 and mask & ~holders & ~above.mask & ~stays != 0 and !fault.mutated("removal-proves")) continue;
                cuts.finished = n;
                if (lacks_at) |at| cuts.lacks.set(conn.paths[at]);
            };
            // An older copy of a moved store lacks a commit too.
            if (torn) if (conn.relocation) |r| if ((conn.lost == null and !r.unlisted or lacking & r.moved & ~r.unchanged != 0) and !fault.mutated("relocate-rolls-back")) {
                r.refused = true;
                r.torn = !r.unlisted;
                return conn.refuseRecovery("a relocation rolls nothing back", n);
            };
            if (torn and !fault.mutated("no-marker-rollback")) {
                last_recovery = "rollback";
                for (0..max_members) |i| {
                    if (holders & slotBit(i) == 0) continue;
                    if (owning and owners[i] == null) {
                        conn.log("recover member {d}: cannot repair a member this process cannot write", .{i});
                        return error.Busy;
                    }
                    var buf: [1100]u8 = undefined;
                    const wal = memberWalPath(&buf, conn.paths[i]) catch return error.Io;
                    fds[i] = os.open(wal, .{ .access = .read_write }) catch {
                        recovery_unopened = @intCast(i);
                        return conn.refuseRecovery("no WAL", n);
                    };
                    const last = walLastCommit(fds[i], Cuts.end(wal), markers[i].root) orelse return conn.refuseRecovery("no commit in WAL", n);
                    // A commit from outside the protocol on top of the torn
                    // one: that one is not the last, and dropping it would
                    // delete the other. One that writes every page (VACUUM)
                    // writes the marker's root page too, with its number.
                    if (!fault.mutated("foreign-closed-ok") and (try walTail(fds[i], Cuts.end(wal), null, n, mask, null)).marked != last.start) {
                        if (lacks_at) |at| conn.nameLacking(conn.paths[at]);
                        return conn.refuseRecovery("a commit from outside the protocol follows the torn one", n);
                    }
                    // A torn commit is never checkpointed: its members are
                    // fenced. A connection outside the protocol may have
                    // checkpointed it, and may then have written a commit of
                    // its own, which the marker update is not part of. The
                    // heads read at open miss a checkpoint made after it, and
                    // the -shm read now has lost nBackfill if a marker read
                    // above rebuilt it; comparing the marker root page does
                    // not depend on the wal-index.
                    // The heads are those of owned members, which no one
                    // checkpoints, except on the late-alone path.
                    const untouched = noneAttemptedPast(conn.shm_heads[i], fds[i], last.start) and
                        (conn.opened_alone or noneAttemptedPast(readShmHead(conn.paths[i]), fds[i], last.start));
                    if (!fault.mutated("no-backfill-check") and (!last.writes_page or
                        try backfilledPast(conn.shm_heads[i], fds[i], last.start) or
                        try backfilledPast(readShmHead(conn.paths[i]), fds[i], last.start) or
                        (!fault.mutated("no-root-check") and try pageCheckpointed(try databaseFile(owners[i], "main"), conn.paths[i], fds[i], markers[i].root, last.page_frame)) or
                        (!fault.mutated("no-torn-page-check") and try tornPageCheckpointed(try databaseFile(owners[i], "main"), conn.paths[i], fds[i], last.start, last.end, !untouched))))
                    {
                        return conn.refuseRecovery("torn commit already checkpointed", n);
                    }
                    keep[i] = last.start;
                    dropped |= slotBit(i);
                }
            }
            if (newest_only) {
                newest_only = false;
                break;
            }
            // It may be the unbind of a store whose file was changed. The next
            // pass sees main's list without it, before it drops anything that
            // only an older copy of that store lacks.
            if (torn and conn.leaving != 0 and holders & 1 != 0 and !fault.mutated("live-leaving-passed")) break;
            // The next pass finds the store in main's list, or refuses.
            if (torn) if (conn.relocation) |r| if (r.unlisted) break;
        }
        var again = false;
        for (fds) |fd| again = again or fd >= 0;
        if (conn.relocation) |r| if ((r.unbound or r.unlisted) and !again) {
            r.refused = true;
            r.unlisted = false;
            return conn.refuseRecovery("a moved store is not bound", max_txn.*);
        };
        if (conn.lost) |l| if (l.unlisted and !again) {
            l.refused = true;
            return conn.refuseRecovery("a lost store is not bound", max_txn.*);
        };
        const only_under_main = fds[0] < 0 and fault.mutated("recovered-under-main-only");
        for (&fds, 0..) |*fd, i| {
            if (fd.* < 0) continue;
            try cuts.add(conn.paths[i], fd.*, keep[i], markers[i], members);
            fd.* = -1;
        }
        const next = again and !only_under_main and !fault.mutated("recovered-once") and !fault.mutated("single-newest-recovery");
        if (!next) if (conn.relisted) |s| return conn.refuseRelisted(s);
        // Test mutation: each pass cuts what it found, as before #930.
        if (next and !fault.mutated("cut-each-pass")) return true;
        if (!next and cuts.list.items.len != 0 and !fault.mutated("cut-before-check")) try conn.requireBound(members, &markers, &owners);
        // Last, so that a refusal that knows the cause comes first.
        if (!next and cuts.finished != 0) {
            if (cuts.lacks.take()) |path| conn.nameLacking(path);
            return conn.refuseRecovery("a member lacks a finished commit", cuts.finished);
        }
        if (!next) try conn.requireOlder(members, lost, &markers, &owners);
        try conn.cutAll(cuts, if (owning) &owners else null, clean);
        return next;
    }

    /// The stores of dead binds, which need no marker table (#934): a file
    /// without one is not the store that was being bound, which has it before
    /// main names it, and undoing the bind needs none. If main had the bind's
    /// last commit before recovery dropped anything, the bind may have been
    /// whole: the open is refused then, and drops nothing (#930).
    fn neverBound(conn: *const Conn) u32 {
        if (fault.mutated("pending-needs-marker")) return 0;
        return conn.pending & ~(if (fault.mutated("dropped-bind-never-bound")) 0 else conn.rows_listed);
    }

    /// Refuse a set with a file that is not the bound store: the open would do
    /// it after recovery, and the commits that this file lacks would be gone.
    fn requireBound(conn: *Conn, members: u32, markers: *const [max_members]Marker, owners: *const [max_members]?*c.sqlite3) Error!void {
        if (conn.require_markers) for (markers, 0..) |marker, i| {
            if (members & ~conn.neverBound() & slotBit(i) != 0 and marker.root == 0) return conn.refuseRecovery("a member has no marker", 0);
        };
        const current = conn.current orelse return;
        const check = current.stores orelse return;
        if (!check(current.context, conn, owners)) return error.Io;
    }

    /// Refuse a set in which a member lacks a commit that is no member's
    /// newest one: each member that has it also has a later one without the
    /// member that lacks it (#937). The numbers in a file only grow, and a
    /// commit under another one was finished, so its members had it or a later
    /// one. Only the WALs still have the older commits: once they are copied
    /// into the database files, nothing shows the loss.
    ///
    /// Not judged: a store whose bind is not finished, because its slot may
    /// have been another store's; one that another set took or that is being
    /// removed; one that main does not list; and a standby, whose markers are
    /// the source's.
    fn requireOlder(conn: *Conn, members: u32, lost: u32, markers: *const [max_members]Marker, owners: *const [max_members]?*c.sqlite3) Error!void {
        if (conn.replica or fault.mutated("hidden-lack")) return;
        const unfinished = if (fault.mutated("hidden-pending-judged")) 0 else conn.pending;
        const judged = members & ~unfinished & ~conn.taken & ~lost;
        for (0..max_members) |i| {
            if (members & slotBit(i) == 0) continue;
            // No commit in it is newer than its marker.
            const behind = for (markers, 0..) |marker, j| {
                if (judged & slotBit(j) != 0 and marker.txn < markers[i].txn) break true;
            } else false;
            if (!behind) continue;
            var buf: [1100]u8 = undefined;
            const wal = memberWalPath(&buf, conn.paths[i]) catch return error.Io;
            const fd = os.open(wal, .{}) catch |err| if (err == error.NotFound) continue else return error.Io;
            defer os.close(fd);
            var older: OlderMarkers = .{ .root = markers[i].root };
            var page: [OlderMarkers.PageOne.size]u8 = undefined;
            if (try protect.readDatabaseFile(conn.paths[i], &page, 0) == .full) older.file = .of(&page);
            _ = try walTail(fd, Cuts.end(wal), null, 0, 0, &older);
            for (markers, older.txn, 0..) |marker, txn, j| {
                if (judged & slotBit(j) == 0 or marker.txn >= txn) continue;
                // Refuses a file that is not the bound store, which knows more.
                try conn.requireBound(members, markers, owners);
                conn.nameLacking(conn.paths[j]);
                return conn.refuseRecovery("a member lacks an older commit", txn);
            }
        }
    }

    /// Drop the commits of `cuts`, in the order in which they were found, so
    /// that a death in between leaves the next open the rest of them.
    ///
    /// Unless the set was closed cleanly (`clean`), what stays in the WALs is
    /// then written again (`keepWal`). A process that may not write them leaves
    /// them as they are. Who joins it then reads commits that the power can
    /// still take. Any other failure to open or read them fails the open.
    fn cutAll(conn: *Conn, cuts: *Cuts, owners: ?*const [max_members]?*c.sqlite3, clean: bool) Error!void {
        for (cuts.list.items) |*cut| {
            const owned = for (0..max_members) |i| {
                if (conn.has(i) and std.mem.eql(u8, conn.paths[i], cut.path)) break if (owners) |o| o[i] != null else true;
            } else false;
            if (owned and cut.asChecked() or fault.mutated("cut-unchecked")) continue;
            conn.log("recover {s}: used by another program meanwhile", .{cut.path});
            return error.Busy;
        }
        test_delay.pause("recover-truncate");
        test_delay.hit("recover-truncate");
        if (cuts.list.items.len != 0) conn.recovery_cut = true;
        for (cuts.list.items) |*cut| {
            try truncateDurably(cut.fd, cut.wal, cut.keep, "recover");
            recovery_dropped = true;
        }
        cuts.clear();
        if (!clean and !fault.mutated("recover-not-kept")) for (0..max_members) |i| {
            if (!conn.has(i)) continue;
            if (owners) |o| if (o[i] == null) continue;
            var buf: [1100]u8 = undefined;
            const wal = memberWalPath(&buf, conn.paths[i]) catch return error.Io;
            const opened = if (fault.shouldFail("recover-keep-open")) error.Io else os.openIfAllowed(wal);
            const fd = opened catch |err| {
                if (err == error.NotFound or fault.mutated("recover-keep-unsaid")) continue;
                return if (err == error.Busy) error.Busy else error.Io;
            } orelse {
                const readable = os.open(wal, .{}) catch |err| return if (err == error.Busy) error.Busy else error.Io;
                os.close(readable);
                continue;
            };
            defer os.close(fd);
            try keepWal(fd, wal);
        };
        // A wal-index built before the truncation (by a dead handle, or by
        // this one on the late-alone path) may list frames past it.
        try conn.resetShms(owners);
    }

    /// Whether a bind of another set put the marker of member `i` back to 0
    /// (`cwal_set.prepareStore`), before binds refused a store that another
    /// set lists (#716): the store still has the binding that main's row
    /// names. That holds for a set whose first commit is torn and for a store
    /// that lost its WAL too, so its record must also say that another set
    /// claimed it last (`unrecorded`).
    fn markerReset(conn: *Conn, i: usize, owner: ?*c.sqlite3, marker: Marker) Error!bool {
        if (i == 0 or marker.txn != 0 or conn.relocation != null or fault.mutated("reset-marker-torn")) return false;
        if (conn.unrecorded & slotBit(i) == 0) return false;
        const peek = conn.peek orelse return false;
        const binding = conn.listed[i] orelse return false;
        var seen: Peek = .{};
        try peek(conn.paths[i], owner, &seen);
        const found = seen.binding orelse return false;
        return std.mem.eql(u8, &found, &binding);
    }

    /// Give each store that another set's bind reset its marker back, if this
    /// set was closed, not left by a death: then no commit is torn. Otherwise
    /// the marker could have shown a torn commit, which that bind put into the
    /// store's file, and `recoverOnce` refuses.
    ///
    /// Runs before `recoverAlone` clears the clean-close flag, so that a death
    /// in here leaves the next open the same evidence.
    fn restoreReset(conn: *Conn) Error!void {
        var owners: [max_members]?*c.sqlite3 = @splat(null);
        defer for (owners) |l| {
            if (l) |d| _ = c.sqlite3_close(d);
        };
        for (0..max_members) |i| {
            if (conn.has(i)) owners[i] = try conn.ownMemberLogged(i);
        }
        // An open leaves a store that another set claimed out until main's
        // list says whose it is.
        try conn.addWalListed(&owners);
        if (fault.mutated("reset-without-record")) conn.unrecorded = conn.present & ~@as(u32, 1);
        if (conn.unrecorded == 0 or conn.relisted != null) return;
        const stamps = &conn.snap.?.stamps;
        if (!fault.mutated("reset-unclean")) for (0..max_members) |i| {
            if (!conn.has(i) or conn.unrecorded & slotBit(i) != 0) continue;
            const now = os.fileStamp(conn.paths[i].ptr) orelse return;
            if (conn.keepsWalFrames(i) or !now.same(stamps[i])) return;
        };
        var markers: [max_members]Marker = @splat(.{});
        var reset: u32 = 0;
        for (0..max_members) |i| {
            if (!conn.has(i)) continue;
            markers[i] = try recoveredMarker(owners[i], conn.paths[i], conn.busyWait());
            if (try conn.markerReset(i, owners[i], markers[i])) reset |= slotBit(i);
        }
        if (reset != 0 and !fault.mutated("changed-by-repair")) {
            // The other set's bind and this change the stores, and a death
            // leaves the clean-close flag, or `stamps_live` a little later:
            // the next open must not take that for a change outside Zova
            // (`changedStores`).
            const page = conn.snap.?;
            @atomicStore(u64, &page.stamps_sum, 0, .seq_cst);
            if (hasLive(@atomicLoad(u32, &page.layout, .seq_cst)) and !fault.mutated("live-by-repair")) voidLive(page);
            try conn.syncSnap();
        }
        for (0..max_members) |i| {
            if (reset & slotBit(i) == 0) continue;
            // The newest commit that names it. Without one, no commit that
            // recovery can still meet does.
            var newest: Marker = .{};
            for (0..max_members) |j| {
                if (conn.has(j) and markers[j].mask & slotBit(i) != 0 and markers[j].txn > newest.txn) newest = markers[j];
            }
            const owner = owners[i] orelse return error.Busy;
            conn.log("recover member {d}: marker reset by another set's bind, back to {d}", .{ i, newest.txn });
            if (!fault.mutated("reset-marker-kept")) try restoreMarker(owner, newest);
        }
        // The others wait for recovery (`record_due`).
        try conn.recordStores(conn.unrecorded & ~conn.unlisted(), true);
    }

    fn restoreMarker(owner: *c.sqlite3, marker: Marker) Error!void {
        test_delay.hit("recover-restore-marker");
        var buf: [200]u8 = undefined;
        const sql = bufPrintZ(&buf, "pragma synchronous=full; insert or replace into " ++ marker_table ++ " values (0, {d}, {d})", .{ marker.txn, marker.mask }) catch return error.Io;
        if (c.sqlite3_exec(owner, sql, null, null, null) != c.SQLITE_OK) return error.Io;
        test_delay.hit("recover-marker-restored");
    }

    /// `resetShm` of every member, or with `owners` of every owned one.
    /// Busy leaves the rest as they are: the next alone open recovers again.
    fn resetShms(conn: *Conn, owners: ?*const [max_members]?*c.sqlite3) Error!void {
        for (0..max_members) |i| {
            if (!conn.has(i)) continue;
            if (owners) |o| if (o[i] == null) continue;
            resetShm(conn.paths[i]) catch |err| {
                conn.log("recover member {d}: cannot reset its -shm: {s}", .{ i, @errorName(err) });
                if (err == error.Io) recovery_unopened = @intCast(i);
                return err;
            };
        }
    }

    fn busyWait(conn: *const Conn) c_int {
        return std.math.cast(c_int, conn.wait_ms) orelse std.math.maxInt(c_int);
    }

    /// `ownMember` of member `i`, logging a refusal and a read-only member.
    fn ownMemberLogged(conn: *Conn, i: usize) Error!?*c.sqlite3 {
        const owner = ownMember(conn.paths[i], conn.busyWait()) catch |err| {
            conn.log("recover member {d}: cannot lock out other connections: {s}", .{ i, @errorName(err) });
            return err;
        };
        if (owner == null) conn.log("recover member {d}: opened read-only, not owned", .{i});
        return owner;
    }

    /// The stores that the last close records (`stampMembers`).
    const Closing = struct {
        listing: Listing = .{},
        /// The file of each member, main included.
        paths: [max_members]?[:0]const u8 = @splat(null),
        /// The slots of listed stores that this handle opened without.
        missing: u32 = 0,
    };

    /// This handle has the set alone and closes. If the members changed since
    /// it last began a transaction, its own list is out of date: a slot can
    /// have another store by now, and that store must not get the stamp of the
    /// one before, nor none (#788). So main's list is read again. False if it
    /// cannot be: then this close must not record anything.
    fn closingStores(conn: *Conn, closing: *Closing) bool {
        closing.missing = conn.missing;
        const stale = conn.membershipStale(conn.pageMembers().generation) and !fault.mutated("stale-list-stamped");
        for (0..max_members) |i| {
            if (conn.has(i) and !conn.bindUnfinished(i)) closing.paths[i] = conn.paths[i];
        }
        if (!stale) return true;
        // The mutation records the outdated list.
        const failed = fault.mutated("stale-close-clean");
        // Nothing may be open or running: the list needs a view of its own.
        const busy = conn.txn != .none or c.sqlite3_get_autocommit(conn.db) == 0 or c.sqlite3_txn_state(conn.db, null) > c.SQLITE_TXN_NONE;
        if (busy or fault.mutated("close-list-fails")) return failed;
        const members = conn.listMembers(&closing.listing) catch |err| {
            conn.log("close: cannot list the members again: {s}", .{@errorName(err)});
            return failed;
        };
        closing.missing &= closing.listing.mask() & ~members.present;
        for (1..max_members) |i| {
            closing.paths[i] = if (members.present & slotBit(i) != 0 and !conn.bindUnfinished(i)) closing.listing.paths[i] else null;
        }
        return true;
    }

    /// Record every member's stamp; false if one cannot be read. A member
    /// whose WAL kept frames gets none: its file alone lacks their commits,
    /// so a relocation must not take it for the newest without that WAL. The
    /// next open reads the markers in any case while the frames are there,
    /// and without a stamp also once they are gone. A listed
    /// store whose file is missing keeps its stamp (#629), which shows a
    /// relocation that the file it is given is as that close left it. Only
    /// if the set was closed cleanly before: after a crash, the stamp can be
    /// older than the store's last commits. `live` then still shows whether
    /// the file is another one (`asLeft`).
    fn stampMembers(conn: *Conn, page: *SnapPage, closing: *const Closing) bool {
        const stamps = &page.stamps;
        var lasting = true;
        for (0..max_members) |i| {
            const path = closing.paths[i];
            if (path != null and conn.unsaved & conn.changed & slotBit(i) != 0 and !fault.mutated("changed-stamp-lost")) {
                // After a death only `live` shows the change.
                if (!conn.began_clean and !fault.mutated("changed-stamp-stale")) stamps[i] = .{};
                continue;
            }
            const before = stamps[i];
            if (path == null and conn.began_clean and closing.missing & slotBit(i) != 0 and !fault.mutated("missing-stamp-erased")) continue;
            stamps[i] = .{};
            const file = path orelse continue;
            if (conn.unsaved & slotBit(i) != 0) continue;
            if (walKeepsFrames(file) and !fault.mutated("kept-wal-stamped")) continue;
            stamps[i] = os.fileStamp(file.ptr) orelse return false;
            // A stamp that outlives its file's time in a power loss would
            // show a change that nobody made. Main's can only show less.
            if (i != 0 and !stamps[i].sameContent(before) and !os.keepStamp(file.ptr)) lasting = false;
        }
        page.stamps_sum = if (lasting) stampsSum(stamps) else 0;
        return true;
    }

    /// Never 0.
    fn stampsSum(stamps: *const [max_members]FileStamp) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(stamps)) | 1;
    }

    /// The members whose file has the size and modification time of its
    /// stamp.
    fn sameContent(conn: *Conn, stamps: *const [max_members]FileStamp) u32 {
        var same: u32 = 0;
        for (0..max_members) |i| {
            if (!conn.has(i)) continue;
            const now = os.fileStamp(conn.paths[i].ptr) orelse continue;
            if (now.sameContent(stamps[i])) same |= slotBit(i);
        }
        return same;
    }

    /// Whether each member file has the content of its stamp, but for those
    /// that a relocation found unproven, and no WAL has a frame.
    fn asRecorded(conn: *Conn, stamps: *const [max_members]FileStamp) bool {
        const same = conn.sameContent(stamps) | conn.unsaved;
        for (0..max_members) |i| if (conn.has(i) and same & slotBit(i) == 0) return false;
        return !conn.anyWalFrames();
    }

    /// Whether every member file has the stamp the last closer recorded.
    fn membersUnchanged(conn: *Conn, stamps: *const [max_members]FileStamp) bool {
        for (0..max_members) |i| {
            if (!conn.has(i)) continue;
            const now = os.fileStamp(conn.paths[i].ptr) orelse return false;
            if (!now.same(stamps[i])) return false;
        }
        return true;
    }

    /// Whether some member's WAL file may hold a frame.
    fn anyWalFrames(conn: *Conn) bool {
        for (0..max_members) |i| {
            if (conn.has(i) and conn.keepsWalFrames(i)) return true;
        }
        return false;
    }

    /// Whether member `i`'s WAL file holds a commit, as SQLite's recovery
    /// would find it, or cannot be read.
    pub fn keepsWalCommits(conn: *Conn, i: usize) bool {
        return conn.keepsWalFrames(i) and holdsCommits(conn.paths[i]);
    }

    fn holdsCommits(path: [:0]const u8) bool {
        var buf: [1100]u8 = undefined;
        for ([_]bool{ false, true }) |hidden| {
            if (walHoldsCommits(protect.walPath(&buf, path, hidden) catch return true)) return true;
        }
        return false;
    }

    /// The same for one WAL file by its own name. One with contents that are
    /// no WAL counts as one that cannot be read.
    pub fn walHoldsCommits(wal: [:0]const u8) bool {
        const fd = os.open(wal, .{}) catch |err| return err != error.NotFound;
        defer os.close(fd);
        if (@min(fileSize(fd) orelse return true, Cuts.end(wal)) <= wal_header_size) return false;
        if (fault.mutated("leftovers-as-commits")) return true;
        var unread: Unread = .no;
        return walScan(fd, Cuts.end(wal), 1, &unread) != null or unread != .no;
    }

    /// Whether member `i`'s WAL file may hold a frame: it exists and is
    /// longer than its header, or cannot be checked.
    pub fn keepsWalFrames(conn: *Conn, i: usize) bool {
        return walKeepsFrames(conn.paths[i]);
    }

    fn walKeepsFrames(path: [:0]const u8) bool {
        var buf: [1100]u8 = undefined;
        const wal = memberWalPath(&buf, path) catch return true;
        const fd = os.open(wal, .{}) catch |err| return err != error.NotFound;
        defer os.close(fd);
        const size = fileSize(fd) orelse return true;
        return @min(size, Cuts.end(wal)) > wal_header_size;
    }

    /// For the error of a refusal: the member at `path` lacks a commit.
    fn nameLacking(conn: *const Conn, path: []const u8) void {
        if (fault.mutated("lacking-unnamed")) return;
        var buf: [1100]u8 = undefined;
        lacks_commit_wal.set(memberWalPath(&buf, path) catch return);
        lacks_commit.set(path);
        lacks_commit_main = std.mem.eql(u8, path, conn.paths[0]);
    }

    fn refuseRecovery(conn: *Conn, why: []const u8, n: u64) Error {
        last_recovery = "refused";
        conn.log("recovery refused at marker {d}: {s}", .{ n, why });
        if (hooks) std.debug.print("cwal: recovery refused at marker {d}: {s}\n", .{ n, why });
        return error.ProtocolViolation;
    }

    // -- Shared page ------------------------------------------------------------

    fn pageLock(conn: *Conn) void {
        while (!ofd.lockWait(conn.lock_fd, lock_page, .exclusive)) os.sleepUs(100);
        const p = conn.snap.?;
        // A holder died mid-update: its version never became current.
        if (@atomicLoad(u64, &p.seq, .seq_cst) & 1 != 0) _ = @atomicRmw(u64, &p.seq, .Add, 1, .seq_cst);
    }

    fn pageUnlock(conn: *Conn) void {
        ofd.unlock(conn.lock_fd, lock_page);
    }

    /// The current version, under the page lock.
    fn view(conn: *Conn) *Data {
        const p = conn.snap.?;
        return &p.data[@atomicLoad(u64, &p.cur, .seq_cst) & 1];
    }

    /// Start an update under the page lock: the next version, initialised
    /// from the current one.
    fn pageBegin(conn: *Conn) *Data {
        const p = conn.snap.?;
        _ = @atomicRmw(u64, &p.seq, .Add, 1, .seq_cst);
        const cur = @atomicLoad(u64, &p.cur, .seq_cst) & 1;
        p.data[cur ^ 1] = p.data[cur];
        return &p.data[cur ^ 1];
    }

    /// Publish the next version. `quiet` (mutation no-solo-window only)
    /// leaves `seq` as readers last saw it.
    fn pageCommit(conn: *Conn, quiet: bool) void {
        const p = conn.snap.?;
        test_delay.hit("page");
        const cur = @atomicLoad(u64, &p.cur, .seq_cst) & 1;
        @atomicStore(u64, &p.cur, cur ^ 1, .seq_cst);
        if (quiet) {
            _ = @atomicRmw(u64, &p.seq, .Sub, 1, .seq_cst);
        } else {
            _ = @atomicRmw(u64, &p.seq, .Add, 1, .seq_cst);
        }
    }

    /// Wait for an even `seq` without the page lock, repairing one a dead
    /// holder left odd. Returns it.
    fn evenSeq(conn: *Conn) u64 {
        const p = conn.snap.?;
        var spins: u32 = 0;
        while (true) {
            const s1 = @atomicLoad(u64, &p.seq, .seq_cst);
            if (s1 & 1 == 0) return s1;
            spins += 1;
            if (spins % 1000 == 0 and ofd.tryLock(conn.lock_fd, lock_page, .exclusive)) {
                if (@atomicLoad(u64, &p.seq, .seq_cst) == s1) _ = @atomicRmw(u64, &p.seq, .Add, 1, .seq_cst);
                conn.pageUnlock();
            }
            os.sleepUs(20);
        }
    }

    /// Lock-free copy of the current version; returns its (even) seq.
    fn readPage(conn: *Conn, out: *Data) u64 {
        const p = conn.snap.?;
        while (true) {
            const s1 = conn.evenSeq();
            const src: *volatile Data = &p.data[@atomicLoad(u64, &p.cur, .seq_cst) & 1];
            out.* = src.*;
            if (@atomicRmw(u64, &p.seq, .Add, 0, .seq_cst) == s1) return s1;
            conn.stats.seq_retries += 1;
        }
    }

    /// The current version's `fence` and `win`, lock-free, and which windows
    /// are only those of appended commits (`appendedOnly`).
    fn pageMasks(conn: *Conn) struct { fence: u32, win: u32, appended: u32 } {
        const page = conn.snap orelse return .{ .fence = 0, .win = 0, .appended = 0 };
        while (true) {
            const s1 = conn.evenSeq();
            const d: *volatile Data = &page.data[@atomicLoad(u64, &page.cur, .seq_cst) & 1];
            const fence = d.fence;
            const win = d.win;
            const appended = if (win == 0) 0 else win & appendedOnly(d);
            if (@atomicRmw(u64, &page.seq, .Add, 0, .seq_cst) == s1) return .{ .fence = fence, .win = win, .appended = appended };
        }
    }

    /// Record a fenced commit: its footprint's `fence` bits and its entry
    /// in `fenced`, at its lowest write slot. Inside a page update.
    fn recordFence(d: *Data, e: Entry, foot: u32) void {
        d.fence |= foot;
        if (e.wmask == 0) return;
        const i = lowestSlot(e.wmask);
        if (d.fenced[i].active != 0) {
            // Cannot happen: a fenced slot admits no reservation, so no
            // commit on it. Keep both footprints in one record.
            d.fenced[i].wmask |= e.wmask;
            d.fenced[i].rmask |= e.rmask;
            d.fenced[i].op |= e.op & (schema_flag | partial_flag | failed_flag);
            return;
        }
        d.fenced[i] = e;
        d.fenced[i].active = 1;
        if (fault.mutated("fence-wset-only")) d.fenced[i].rmask = 0;
        if (fault.mutated("fence-loses-mark")) d.fenced[i].op &= ~(schema_flag | partial_flag);
    }

    // -- wal-index headers ------------------------------------------------------

    /// Whether member m's live wal-index header is valid now.
    fn shmHeaderValid(conn: *Conn, m: usize) bool {
        const f = conn.member_db[m] orelse return false;
        var hdr: [48]u8 = undefined;
        return readHeaderCopies(f, &hdr) orelse false;
    }

    /// Whether member m's wal-index header is torn, so that SQLite asks
    /// for the WAL write lock to rebuild it. By `liveHeader`'s rule: only
    /// a holder of R[m] EX writes the header, so an invalid one is torn
    /// when this handle holds R[m] or can take R[m] EX now (its writer
    /// died between the two copies, or it is uninitialised). Otherwise a
    /// live writer is between its two copies: wait, up to the busy
    /// timeout, for a valid header or a free R[m] (#565). An unmapped
    /// wal-index counts as torn, as before.
    fn headerTorn(conn: *Conn, m: usize) bool {
        const f = conn.member_db[m] orelse return true;
        var hdr: [48]u8 = undefined;
        if (readHeaderCopies(f, &hdr) orelse false) return false;
        if (fault.mutated("gate-torn-at-once")) return true;
        if ((conn.r_ex | conn.r_sh) & slotBit(m) != 0) return true;
        const deadline = monotonicNs() + conn.wait_ms * std.time.ns_per_ms;
        var tries: u32 = 0;
        while (true) : (tries += 1) {
            if (tries % 64 == 0 and conn.tryR(m, true)) {
                const valid = readHeaderCopies(f, &hdr) orelse false;
                ofd.unlock(conn.lock_fd, rByte(m));
                return !valid;
            }
            // The rebuild path then refuses the write as `Busy`.
            if (monotonicNs() > deadline) return true;
            os.sleepUs(10);
            if (readHeaderCopies(f, &hdr) orelse return true) return false;
        }
    }

    /// A member's live wal-index header. Only a holder of R[m] EX updates
    /// it, so an invalid header is definitive when the caller holds R[m]
    /// (`held`) or can take R[m] EX now: its writer died between the two
    /// copies, or the wal-index is uninitialised. That needs a rebuild
    /// (error.Rebuild, N3). Otherwise a live writer is publishing: wait.
    /// A held wal-index that is not mapped also needs a rebuild: SQLite
    /// emptied the -shm when the last other handle died, and the dead
    /// commit's death check runs before SQLite rebuilds it.
    fn liveHeader(conn: *Conn, m: usize, out: *[48]u8, held: bool) Error!void {
        const f = conn.member_db[m] orelse return error.ProtocolViolation;
        var tries: u32 = 0;
        while (true) : (tries += 1) {
            const mapped = readHeaderCopies(f, out) orelse
                if (held and !fault.mutated("no-unmapped-rebuild")) return conn.needRebuild(m) else return error.ProtocolViolation;
            if (mapped) return;
            if (held) return conn.needRebuild(m);
            if (tries % 256 == 255 and conn.tryR(m, true)) {
                const valid = readHeaderCopies(f, out) orelse false;
                ofd.unlock(conn.lock_fd, rByte(m));
                if (!valid) return conn.needRebuild(m);
                return;
            }
            if (tries > 100_000) return error.ProtocolViolation;
            os.sleepUs(10);
        }
    }

    /// Whether this handle can only read the wal-index of member `m`, as
    /// for a file that was read-only when SQLite made its `-shm`. A declared
    /// transaction that reads the member then ends in `Busy`: `shmOf` does
    /// not take a wal-index it cannot write.
    pub fn indexReadOnly(conn: *Conn, m: usize) bool {
        const f = conn.member_db[m] orelse return false;
        if (f.shm0 != null) return false;
        var region: ?*volatile anyopaque = null;
        // Or its extended code READONLY_CANTINIT, when no other process has it.
        return shmMap(f, 0, shm_region_size, 0, &region) & 0xff == c.SQLITE_READONLY;
    }

    fn needRebuild(conn: *Conn, m: usize) Error {
        conn.log("member {d}: wal-index needs a rebuild", .{m});
        conn.rebuild |= slotBit(m);
        return error.Rebuild;
    }

    /// Rebuild the wal-index of each member in `mask`, outside a
    /// transaction: a read of the member makes SQLite run its recovery,
    /// which the gate grants under R[m] EX.
    fn rebuildMembers(conn: *Conn, mask: u32) Error!void {
        for (0..max_members) |m| {
            if (mask & slotBit(m) == 0 or !conn.has(m)) continue;
            var buf: [96]u8 = undefined;
            conn.exec(bufPrintZ(&buf, "select count(*) from {s}.sqlite_schema", .{conn.schemas[m]}) catch return error.Io) catch |err| {
                conn.log("rebuild member {d} failed: {s}", .{ m, @errorName(err) });
                return error.Busy;
            };
            conn.rebuild &= ~slotBit(m);
            test_delay.hitm("rebuilt-m", m);
        }
    }

    // -- Reservations -----------------------------------------------------------

    fn rByte(m: usize) i64 {
        return lock_r0 + @as(i64, @intCast(m));
    }

    fn tryR(conn: *Conn, m: usize, ex: bool) bool {
        return ofd.tryLock(conn.lock_fd, rByte(m), if (ex) .exclusive else .shared);
    }

    fn dropR(conn: *Conn, m: usize) void {
        ofd.unlock(conn.lock_fd, rByte(m));
        const b = ~slotBit(m);
        conn.r_ex &= b;
        conn.r_sh &= b;
        conn.temp_r &= b;
        conn.stmt_r &= b;
    }

    fn releaseAll(conn: *Conn) void {
        const held = (conn.r_ex | conn.r_sh) & ~conn.kept_r;
        if (held == 0) return;
        // Consecutive slots (a writer's whole set): one request, not one
        // per member.
        if (slotRun(held)) |run| {
            ofd.unlockRange(conn.lock_fd, rByte(run.lo), @intCast(run.len));
            conn.r_ex &= ~held;
            conn.r_sh &= ~held;
            conn.temp_r &= ~held;
            conn.stmt_r &= ~held;
            return;
        }
        for (0..max_members) |m| {
            if (held & slotBit(m) != 0) conn.dropR(m);
        }
    }

    /// Take R[m] (waiting up to the busy timeout if `wait`), then run the
    /// death check. On error R[m] is not held.
    fn acquireR(conn: *Conn, m: usize, ex: bool, wait: bool) Error!void {
        if (!wait) {
            if (!conn.tryR(m, ex)) return error.Busy;
        } else {
            const deadline = monotonicNs() + conn.wait_ms * std.time.ns_per_ms;
            if (!conn.waitR(m, ex, deadline, null)) return error.Busy;
        }
        try conn.heldR(m, ex);
        // Without `wait`, only the death check is wanted.
        if (!ex and wait) try conn.settleDeclared(m);
    }

    /// A declared read of member m, whose R[m] is held shared, reads the last
    /// commit: it must be durable (#953). On error R[m] is released.
    fn settleDeclared(conn: *Conn, m: usize) Error!void {
        if (conn.group(m).state == .none or fault.mutated("group-declared-early")) return;
        conn.r_sh &= ~slotBit(m);
        try conn.settleHeld(m);
        conn.r_sh |= slotBit(m);
    }

    /// Take R[m] when it is this handle's turn (`Queue`), until `deadline`.
    /// Before it has a place it sleeps about `backoff_us`, doubled each time up
    /// to 4 ms, or 100 us for null.
    fn waitR(conn: *Conn, m: usize, ex: bool, deadline: u64, backoff_us: ?u64) bool {
        defer conn.endWait();
        var delay_us = backoff_us orelse 100;
        while (!(conn.mayAsk(m) and conn.tryR(m, ex))) {
            const now = monotonicNs();
            // The row is no reason to fail: R[m] may be free.
            if (now > deadline) return conn.tryR(m, ex);
            conn.moveUp(m, now);
            if (conn.queue.place != null) {
                os.sleepUs(conn.queue.pause(now));
            } else if (backoff_us == null) {
                os.sleepUs(delay_us);
            } else {
                os.sleepUs(delay_us / 2 + conn.nextRandom() % (delay_us / 2 + 1));
                // Beside the row, as quick as its first place.
                delay_us = @min(delay_us * 2, @as(u64, if (conn.queue.beside) 1000 else 4000));
            }
        }
        return true;
    }

    /// Whether this handle may ask for R[m] now: nobody waits in the row, or
    /// this handle is the first in it. One that does not wait at all asks at
    /// any time.
    fn mayAsk(conn: *Conn, m: usize) bool {
        if (conn.wait_ms == 0 or conn.queue.beside or fault.mutated("no-queue")) return true;
        if (conn.queue.place) |place| return place == 0;
        return conn.ignoresQueue(m) or conn.rowsEmpty(m, 1);
    }

    /// Whether nobody waits in the rows of `len` members from `m`, now or a
    /// moment ago (`Queue.empty_ns`).
    fn rowsEmpty(conn: *Conn, m: usize, len: usize) bool {
        const q = &conn.queue;
        const rows = @as(u32, @intCast((@as(u64, 1) << @intCast(len)) - 1)) << @intCast(m);
        const now = monotonicNs();
        if (q.empty & rows == rows and now - q.empty_at < Queue.empty_ns) return true;
        q.empty = 0;
        if (ofd.anyHeld(conn.lock_fd, Queue.byte(m, 0), @intCast(len * Queue.places))) return false;
        q.empty = rows;
        q.empty_at = now;
        return true;
    }

    fn ignoresQueue(conn: *Conn, m: usize) bool {
        const until = &conn.queue.ignored[m];
        if (until.* == 0) return false;
        if (monotonicNs() < until.*) return true;
        until.* = 0;
        return false;
    }

    /// One step of a wait for R[m]: take a place once the wait is long
    /// enough, move forward, and leave a row that does not move.
    fn moveUp(conn: *Conn, m: usize, now: u64) void {
        const q = &conn.queue;
        if (q.since == 0 or q.m != m) {
            conn.leaveQueue();
            q.m = @intCast(m);
            q.since = now;
        }
        if (q.beside or fault.mutated("no-queue") or conn.ignoresQueue(m)) return;
        var place: u8 = q.place orelse last: {
            if (now - q.since < Queue.after_ns) return;
            const first = Queue.byte(m, 0);
            const behind = if (ofd.lastHeld(conn.lock_fd, first, Queue.places)) |last| last + 1 - first else 0;
            // Full, or somebody else took it: the next step looks again.
            if (behind >= Queue.places or !ofd.tryLock(conn.lock_fd, first + behind, .exclusive)) return;
            conn.stats.queued += 1;
            q.moved = now;
            break :last @intCast(behind);
        };
        const taken = q.place == null;
        q.place = place;
        if (taken) test_delay.hit("queued");
        while (place > 0 and ofd.tryLock(conn.lock_fd, Queue.byte(m, place - 1), .exclusive)) {
            ofd.unlock(conn.lock_fd, Queue.byte(m, place));
            place -= 1;
            q.place = place;
            q.moved = now;
            q.looks = 0;
        }
        if (place == 0 or fault.mutated("queue-stuck")) return;
        if ((q.looks != 0 and now - q.free < Queue.look_ns) or ofd.heldElsewhere(conn.lock_fd, rByte(m))) return;
        q.looks += 1;
        q.free = now;
        if (q.looks < Queue.stuck_looks) return;
        conn.log("the queue for member {d} does not move", .{m});
        conn.endWait();
    }

    /// A wait ends without its turn, or after it. If it saw R[m] free and has
    /// not moved since, the next ones ignore the row: a stopped first place
    /// would cost each its whole busy timeout.
    fn endWait(conn: *Conn) void {
        const q = &conn.queue;
        if (q.looks != 0 and !fault.mutated("queue-stuck")) {
            conn.stats.queue_left += 1;
            q.ignored[q.m] = monotonicNs() + Queue.ignore_ns;
        }
        conn.leaveQueue();
    }

    /// Whether the busy handler will not sleep again for this statement. Such
    /// a try asks for R[m] in any case.
    fn lastTry(conn: *Conn) bool {
        return conn.queue.slept_us >= @as(u64, @intCast(@max(zova_busy_timeout(conn.db), 0))) * std.time.us_per_ms;
    }

    /// Whether the busy handler's sleep has just ended with R[m].
    fn grantedTurn(conn: *const Conn, m: usize) bool {
        return conn.queue.granted and conn.queue.m == m;
    }

    fn leaveQueue(conn: *Conn) void {
        const q = &conn.queue;
        q.granted = false;
        if (q.since == 0) return;
        q.since = 0;
        q.looks = 0;
        const place = q.place orelse return;
        q.place = null;
        if (!fault.mutated("queue-place-kept")) ofd.unlock(conn.lock_fd, Queue.byte(q.m, place));
    }

    /// The sleep of SQLite's busy handler for a statement whose first write
    /// found R[m] taken (`statementOccWrite`). It ends early only with R[m]
    /// held, or if the death check fails, which the statement's next try then
    /// reports: the handler counts the whole sleep.
    fn waitTurn(conn: *Conn, us: u64) void {
        const m = conn.queue.m;
        conn.queue.slept_us += us;
        const end = monotonicNs() + us * std.time.ns_per_us;
        while (true) {
            if (conn.mayAsk(m) and conn.tryR(m, true)) {
                conn.leaveQueue();
                conn.heldR(m, true) catch return;
                conn.queue.granted = true;
                return;
            }
            const now = monotonicNs();
            if (now >= end) return;
            conn.moveUp(m, now);
            os.sleepUs(@min(conn.queue.pause(now), (end - now) / std.time.ns_per_us + 1));
        }
    }

    /// An optimistic transaction's first reservation, R[m] EX, while it
    /// holds no other: wait for it up to the busy timeout, with a
    /// randomized exponential backoff that starts longer after repeated
    /// failures on m (#315 section 5; notes/cwal-multiwriter-engine.md), then
    /// in turn (`Queue`).
    /// Holding nothing, the wait cannot deadlock (#312).
    fn acquireFirst(conn: *Conn, m: usize) Error!void {
        if (fault.mutated("occ-no-first-wait")) return conn.acquireR(m, true, false);
        conn.queue.beside = conn.queue.again and !fault.mutated("queue-again");
        defer conn.queue.beside = false;
        conn.queue.again = false;
        if (conn.mayAsk(m) and conn.tryR(m, true)) return conn.heldR(m, true);
        conn.queue.again = true;
        const deadline = monotonicNs() + conn.wait_ms * std.time.ns_per_ms;
        if (!conn.waitR(m, true, deadline, @as(u64, 20) << @intCast(@min(conn.occ_fails[m], 6)))) return error.Busy;
        return conn.heldR(m, true);
    }

    fn nextRandom(conn: *Conn) u64 {
        if (conn.rng == 0) conn.rng = (monotonicNs() ^ (@as(u64, conn.id) << 32)) | 1;
        conn.rng ^= conn.rng << 13;
        conn.rng ^= conn.rng >> 7;
        conn.rng ^= conn.rng << 17;
        return conn.rng;
    }

    /// The rest of `acquireR`, once R[m] is held: the death check, then
    /// record it. On error R[m] is released.
    fn heldR(conn: *Conn, m: usize, ex: bool) Error!void {
        if (conn.deathCheckNeeded(m, ex)) {
            conn.pageLock();
            conn.deathCheck(m, ex) catch |err| {
                conn.pageUnlock();
                ofd.unlock(conn.lock_fd, rByte(m));
                if (err == error.Fenced) conn.fenced_member = @intCast(m);
                return err;
            };
            // A prepared transaction holds m (#401): refused at once, with
            // no wait on the hold.
            if (ex) switch (conn.heldByPrepare(m)) {
                .free => {},
                .held => {
                    conn.pageUnlock();
                    ofd.unlock(conn.lock_fd, rByte(m));
                    conn.stats.prep_refusals += 1;
                    // Told apart from contention by the write's refusal.
                    if (!fault.mutated("prep-occ-held-conflict")) conn.refused = .held;
                    conn.held_members |= slotBit(m);
                    return error.Busy;
                },
                // A resolver's write member that another prepare read
                // (#403): the read-hold rule makes it impossible.
                .overlap => {
                    conn.pageUnlock();
                    ofd.unlock(conn.lock_fd, rByte(m));
                    conn.log("hold overlap on member {d}", .{m});
                    conn.stats.hold_overlaps += 1;
                    return error.ProtocolViolation;
                },
            };
            conn.pageUnlock();
        }
        // What comes next reads the member where the last commit left it. Only
        // a statement that hands out nothing before its own commit is durable
        // may do that beside commits that are not (#953).
        // Nor does a wal-index rebuild need it, which writes no file.
        if (ex and !conn.rebuilding and conn.group(m).state != .none and (!conn.stacking or conn.syncStalls(m))) try conn.settleHeld(m);
        if (ex) conn.r_ex |= slotBit(m) else conn.r_sh |= slotBit(m);
        if (ex) test_delay.hitm("rex-m", m) else test_delay.hitm("rsh-m", m);
    }

    /// `settle`, holding R[m] that is not recorded yet. On error R[m] is
    /// released.
    fn settleHeld(conn: *Conn, m: usize) Error!void {
        conn.settle(m, conn.waitEnd()) catch |err| {
            ofd.unlock(conn.lock_fd, rByte(m));
            if (err == error.Fenced) conn.fenced_member = @intCast(m);
            if (err == error.Busy and conn.stmt_occ) conn.refused = .unsynced;
            return err;
        };
    }

    /// Lock-free, holding R[m]: whether the current page names m in an
    /// entry the death check must look at, or fences it. Entries naming m
    /// appear only under R[m], so an unchanged, clean version stays clean.
    fn deathCheckNeeded(conn: *Conn, m: usize, ex: bool) bool {
        if (fault.mutated("always-death-check")) return true;
        const p = conn.snap.?;
        const b = slotBit(m);
        while (true) {
            const s1 = conn.evenSeq();
            const d: *volatile Data = &p.data[@atomicLoad(u64, &p.cur, .seq_cst) & 1];
            var need = d.fence & b != 0 or (ex and d.hold_mask & b != 0 and !fault.mutated("prep-no-hold"));
            if (!need) {
                for (0..max_writers) |w| {
                    if (d.commit[w].active != 0 and d.commit[w].op & appended_flag == 0 and (d.commit[w].wmask & b != 0 or (ex and d.commit[w].rmask & b != 0))) {
                        need = true;
                        break;
                    }
                }
            }
            if (@atomicRmw(u64, &p.seq, .Add, 0, .seq_cst) == s1) return need;
        }
    }

    /// How long a death check waits for the slot byte of a writer that holds
    /// no reservation, before it takes that writer for a live one.
    const slot_recheck_ms = 1000;

    fn slotAlive(conn: *Conn, w: usize) bool {
        if (conn.slot != null and conn.slot.? == w) return true;
        return ofd.heldElsewhere(conn.lock_fd, lock_slot0 + @as(i64, @intCast(w)));
    }

    /// Called holding R[m] and the page lock. An entry that names m as a
    /// write member, or (for EX) as a read member, belongs to a writer that
    /// no longer holds R[m]: it died, or failed and could not undo.
    ///
    /// A dead writer's slot byte can still be held for a moment: by an open
    /// that took it and waits for the page lock to see that the slot is not
    /// free (`claimWriterSlot`), or by a dying process whose locks do not go
    /// at once (#304). So a held byte is asked for again, up to
    /// `slot_recheck_ms`, with the page lock released between two tries: an
    /// open needs it before it can give the byte back. The entries are read
    /// again each time.
    fn deathCheck(conn: *Conn, m: usize, ex: bool) Error!void {
        const b = slotBit(m);
        var dead: [max_writers]usize = undefined;
        var ndead: usize = 0;
        const deadline = monotonicNs() + slot_recheck_ms * std.time.ns_per_ms;
        while (true) {
            ndead = 0;
            for (conn.view().commit, 0..) |e, w| {
                if (e.active == 0 or e.op & appended_flag != 0) continue;
                if (e.wmask & b != 0 or (ex and e.rmask & b != 0)) {
                    dead[ndead] = w;
                    ndead += 1;
                }
            }
            const live = for (dead[0..ndead]) |w| {
                if (conn.slotAlive(w)) break w;
            } else break;
            if (monotonicNs() > deadline or fault.mutated("no-slot-recheck")) {
                conn.log("live writer slot {d} named member {d} without its reservation", .{ live, m });
                if (hooks) std.debug.print("cwal: LIVE: slot {d} is alive but R[{d}] was free\n", .{ live, m });
                return error.ProtocolViolation;
            }
            conn.pageUnlock();
            os.sleepUs(100);
            conn.pageLock();
        }
        for (dead[0..ndead]) |w| {
            const e = conn.view().commit[w];
            conn.log("dead commit {d} wmask={x} rmask={x} found on member {d}", .{ e.tid, e.wmask, e.rmask, m });
            fault.event("death-check");
            if (fault.mutated("no-death-check") or fault.mutated("no-death-fence")) {
                const d = conn.pageBegin();
                d.win &= ~e.wmask;
                d.commit[w] = .{};
                conn.pageCommit(false);
                continue;
            }
            // A dead commit of a standby's applier (#363) is not finished:
            // only its windows' close publishes the envelope it applies, and
            // redo applies that envelope again. It is fenced, and
            // `recoverFence` rolls it back.
            // A dead prepare's commit (#401) is never finished: its commit
            // frame is invalid on disk, and phase two had not taken its
            // images. It is fenced, and fence recovery rolls it back.
            const solo = @popCount(e.wmask) == 1 and e.wmask & b != 0 and !conn.replica and e.op & prep_flag == 0;
            if (solo) {
                var live: [48]u8 = undefined;
                try conn.liveHeader(m, &live, true);
                // It stands on commits that wait for a sync (#953).
                const stands = conn.group(m).state == .waits;
                if (publishedSince(&live, if (stands) &conn.view().head(m) else &conn.view().hdr[m])) {
                    if (e.op & shared_flag != 0 and !fault.mutated("group-dead-finished")) {
                        // Nobody has synced it: as if its owner had gone on.
                        const d = conn.pageBegin();
                        d.commit[w].append(&live);
                        conn.pageCommit(false);
                        conn.stats.finished_dead += 1;
                        continue;
                    }
                    // Published on its one member: finish it, with its
                    // membership change (#295).
                    const d = conn.pageBegin();
                    d.win &= ~b;
                    d.ver[m] += 1;
                    if (!fault.mutated("schema-uncounted-death")) countSchema(d, e.op);
                    conn.applyMemberOp(e.op);
                    d.commit[w] = .{};
                    conn.pageCommit(false);
                    conn.stats.finished_dead += 1;
                } else {
                    // Not published: discard its frames durably, so a crash
                    // cannot bring it back after commits that read around it.
                    if (stands and !fault.mutated("group-cut-unsettled")) {
                        // A reader waits for no sync. The next writer does.
                        if (conn.rebuilding) return error.Rebuild;
                        // The cut syncs the WAL too (`failedShare`).
                        conn.pageUnlock();
                        const settled = conn.settle(m, conn.waitEnd());
                        conn.pageLock();
                        try settled;
                    }
                    if (!fault.mutated("no-solo-discard")) {
                        conn.discardUnpublished(m, &conn.view().hdr[m], false, "discard") catch {
                            const d = conn.pageBegin();
                            recordFence(d, e, e.wmask | e.rmask);
                            d.commit[w] = .{};
                            conn.pageCommit(false);
                            return error.Fenced;
                        };
                    }
                    const d = conn.pageBegin();
                    d.win &= ~b;
                    d.commit[w] = .{};
                    conn.pageCommit(false);
                    conn.stats.discarded_dead += 1;
                }
                continue;
            }
            const d = conn.pageBegin();
            recordFence(d, e, if (fault.mutated("fence-wset-only")) e.wmask else e.wmask | e.rmask);
            d.commit[w] = .{};
            conn.pageCommit(false);
            conn.stats.fenced_dead += 1;
            return error.Fenced;
        }
        if (conn.view().fence & b != 0) return error.Fenced;
    }

    /// Exclude every writer of member m while the caller, holding R[m] EX,
    /// rewrites its WAL: R[m] excludes the set's handles, and this
    /// connection's pin on SQLite's write lock every connection outside the
    /// protocol (`pinWriteLock`), waiting up to `ms` for one that holds it.
    fn walWriteLock(conn: *Conn, m: usize, ms: u64) Error!*File {
        const f = conn.member_db[m] orelse return error.ProtocolViolation;
        const deadline = monotonicNs() + ms * std.time.ns_per_ms;
        while (pinWriteLock(f) != c.SQLITE_OK) {
            if (monotonicNs() > deadline) return error.Busy;
            os.sleepUs(100);
        }
        return f;
    }

    /// Member m's wal-index header from before the commit under way, for its
    /// window. Also notes in `wal_copied` whether a checkpoint has copied the
    /// whole WAL into the database file and synced that: a commit that restarts
    /// the WAL resets nBackfill, so it is too late to ask after a failure
    /// (#874).
    fn saveHeader(conn: *Conn, m: usize, out: *[48]u8) Error!void {
        conn.wal_copied &= ~slotBit(m);
        try conn.liveHeader(m, out, true);
        const shm: [*]u8 = @ptrCast(conn.member_db[m].?.shm0 orelse return);
        const backfill = @atomicLoad(u32, @as(*u32, @ptrCast(@alignCast(shm + 96))), .seq_cst);
        var again: [48]u8 = undefined;
        conn.liveHeader(m, &again, true) catch return;
        if (hdrMx(out) != 0 and backfill == hdrMx(out) and std.mem.eql(u8, out, &again)) conn.wal_copied |= slotBit(m);
    }

    /// Whether the WAL of member m was restarted in the wal-index, by the
    /// commit that saved `saved` or before it, and the database file holds
    /// everything that was in it. `copied` is that commit's bit in
    /// `wal_copied`.
    fn restartedCopied(saved: *const [48]u8, live: *const [48]u8, copied: bool) bool {
        if (hdrMx(live) != 0) return false;
        // Before it: a header without frames says that the file has them all.
        // One without a page size has seen no WAL that could be restarted: what
        // is in the file, the commit itself wrote.
        if (hdrMx(saved) == 0) return hdrSaltsEqual(saved, live) and walPageSize(live) != 0;
        // One restart adds 1 to the first salt.
        const next = std.mem.readInt(u32, saved[32..36], .big) +% 1;
        return (copied or fault.mutated("restart-uncopied")) and
            (next == std.mem.readInt(u32, live[32..36], .big) or fault.mutated("restart-any-salt"));
    }

    /// The page size in a wal-index header, 0 before its first commit.
    fn walPageSize(hdr: *const [48]u8) u32 {
        const sz: u32 = std.mem.readInt(u16, hdr[14..16], native_endian);
        return (sz & 0xfe00) + ((sz & 1) << 16);
    }

    /// The header that SQLite writes into a WAL file that it restarts, for
    /// wal-index header `live`; null if that names no page size. `number` is the
    /// WAL's checkpoint number, which nothing depends on.
    fn restartedWal(live: *const [48]u8, number: u32) ?[wal_header_size]u8 {
        const page_size = walPageSize(live);
        if (page_size == 0) return null;
        const big = live[13] != 0;
        var out: [wal_header_size]u8 = undefined;
        std.mem.writeInt(u32, out[0..4], 0x377f_0682 | @as(u32, @intFromBool(big)), .big);
        std.mem.writeInt(u32, out[4..8], 3007000, .big);
        std.mem.writeInt(u32, out[8..12], page_size, .big);
        std.mem.writeInt(u32, out[12..16], number, .big);
        @memcpy(out[16..24], live[32..40]);
        var sums: [2]u32 = .{ 0, 0 };
        walChecksum(big, out[0..24], &sums);
        std.mem.writeInt(u32, out[24..28], sums[0], .big);
        std.mem.writeInt(u32, out[28..32], sums[1], .big);
        return out;
    }

    /// Durably truncate member m's WAL to its published end, under the
    /// member's write exclusion (`walWriteLock`; the caller holds R[m]).
    /// `saved` is the header from before the commit, and `copied` says that
    /// the database file held the whole WAL then (`wal_copied`). On an error
    /// the caller fences the commit, and `rollBackMember` does the rest.
    ///
    /// SQLite restarts a WAL in the wal-index first and then in the file. If the
    /// commit failed in between, the restart is finished here: the file gets the
    /// new header and no frame (#874).
    fn discardUnpublished(conn: *Conn, m: usize, saved: *const [48]u8, copied: bool, comptime tag: []const u8) Error!void {
        _ = try conn.walWriteLock(m, 2000);
        var hdr: [48]u8 = undefined;
        try conn.liveHeader(m, &hdr, true);
        var buf: [1100]u8 = undefined;
        const wal = memberWalPath(&buf, conn.paths[m]) catch return error.Io;
        const mx = hdrMx(&hdr);
        // Only a file that is not there is an empty WAL, and only if the
        // wal-index counts no frame of it.
        const fd = (if (fault.shouldFail(tag ++ "-open-wal")) error.Io else os.open(wal, .{ .access = .read_write })) catch |err| {
            if (fault.mutated("discard-unopened-ok") or (err == error.NotFound and mx == 0)) return;
            return if (err == error.NotFound) error.ProtocolViolation else error.Io;
        };
        defer os.close(fd);
        const size = fileSize(fd) orelse return error.Io;
        var keep: i64 = emptied_wal_size;
        var file_hdr: [wal_header_size]u8 = undefined;
        const got = os.pread(fd, &file_hdr, file_hdr.len, 0);
        if (mx != 0) {
            if (got != file_hdr.len or !std.mem.eql(u8, file_hdr[16..24], hdr[32..40])) return error.ProtocolViolation;
            keep = frameEnd(&hdr);
        } else if (size > keep and got == file_hdr.len and restartedCopied(saved, &hdr, copied) and !fault.mutated("restart-unfinished")) {
            const number = std.mem.readInt(u32, file_hdr[12..16], .big);
            const anew = restartedWal(&hdr, number +% 1) orelse return error.ProtocolViolation;
            const current = restartedWal(&hdr, number).?;
            if (!std.mem.eql(u8, &file_hdr, &current)) {
                conn.log(tag ++ " member {d}: the restart of its WAL is finished", .{m});
                if (fault.shouldFail(tag ++ "-restart")) return error.Io;
                if (fault.powerLoss()) {
                    overlay.add(wal, 0, &anew);
                    fault.event(tag ++ "-restart");
                    overlay.flush(wal);
                } else if (os.pwrite(fd, &anew, anew.len, 0) != anew.len) return error.Io;
                test_delay.hitm(tag ++ "-restarted-m", m);
            }
        } else if (hdrMx(saved) != 0 and got == file_hdr.len and std.mem.eql(u8, file_hdr[16..24], saved[32..40]) and !fault.mutated("discard-old-wal")) {
            // The commit restarted the WAL in the wal-index, and failed
            // before its WAL header: the file is still the WAL from before
            // it. Cut here, it would look like one that lost those frames;
            // left beside the new wal-index header, its commits would look
            // like someone else's (`outsideWork`). Recovery puts the saved
            // header back.
            conn.log(tag ++ " member {d}: the WAL is from before the commit", .{m});
            return error.ProtocolViolation;
        }
        conn.log(tag ++ " member {d} mx={d} size={d} keep={d}", .{ m, mx, size, keep });
        if (size <= keep) return;
        try truncateDurably(fd, wal, keep, tag);
        conn.stats.discarded_bytes += @intCast(size - keep);
    }

    /// The WAL file offset just past frame mxFrame of header `hdr`.
    fn frameEnd(hdr: *const [48]u8) i64 {
        const mx = hdrMx(hdr);
        if (mx == 0) return 0;
        return wal_header_size + mx * frameSize(hdr);
    }

    /// The bytes of one frame in the WAL of header `hdr`.
    fn frameSize(hdr: *const [48]u8) i64 {
        const sz: u32 = std.mem.readInt(u16, hdr[14..16], native_endian);
        return wal_frame_header_size + (sz & 0xfe00) + ((sz & 1) << 16);
    }

    // -- Shared syncs (#953) ------------------------------------------------------
    //
    // Commits on one member that wait for each other share one sync of its WAL.
    // Such a commit appends its frames and publishes them in the wal-index while
    // it holds R[m], gives R[m] back (`appended_flag`), and ends when a sync that
    // started later has succeeded. `Data.hdr[m]` is the header of the durable end
    // while the member's window is open, and `Data.head(m)` that of the newest
    // appended commit.
    //
    // - Whoever needs the sync first takes S[m] and syncs for all (`groupSync`).
    //   Only one handle syncs at a time, also if it is slow or stopped: of two
    //   syncs at once, one could be told of an error and the other not.
    // - A handle that died in its sync leaves `syncing_flag`. Its sync may have
    //   failed, and the system reports an error once. So the next one writes the
    //   frames again before its own sync, and so does every later one for the
    //   commits that were there already (`rewrite_flag`).
    // - A sync that failed undoes every commit after the durable end, through a
    //   fence (`failGroup`).
    // - Nothing that is not durable leaves the set: a read takes its cut at
    //   `Data.hdr[m]`, and a write that hands something to its caller, or that
    //   does more than one statement, waits for the sync first (`settle`).

    /// A commit that somebody waits for takes longer than this only on a slow
    /// drive, or because the process that syncs is stopped: new writes then
    /// wait before they append anything.
    const sync_stall_ns: u64 = std.time.ns_per_s;

    const Group = struct {
        state: enum { none, waits, failed } = .none,
        /// The last durable frame and the last appended one.
        durable: u32 = 0,
        head: u32 = 0,
        fails: u64 = 0,
    };

    fn sByte(m: usize) i64 {
        return lock_s0 + @as(i64, @intCast(m));
    }

    /// The commits on member m that wait for a sync, lock-free.
    fn group(conn: *Conn, m: usize) Group {
        const p = conn.snap orelse return .{};
        const b = slotBit(m);
        while (true) {
            const s1 = conn.evenSeq();
            const d: *volatile Data = &p.data[@atomicLoad(u64, &p.cur, .seq_cst) & 1];
            var out: Group = .{ .fails = p.sync_fails[m] };
            if (groupFailed(d, b)) {
                out.state = .failed;
            } else if (d.win & b != 0) for (0..max_writers) |w| {
                if (!isAppended(&d.commit[w], b)) continue;
                out.state = .waits;
                out.durable = std.mem.readInt(u32, @volatileCast(d.hdr[m][16..20]), native_endian);
                out.head = @max(out.head, @as(u32, @truncate(d.commit[w].num)));
            };
            if (@atomicRmw(u64, &p.seq, .Add, 0, .seq_cst) == s1) return out;
        }
    }

    /// Whether a shared sync of the member with bit `b` failed, and its fence
    /// has not been recovered yet.
    fn groupFailed(d: *const volatile Data, b: u32) bool {
        if (d.fence & b == 0) return false;
        return for (0..max_members) |i| {
            if (d.fenced[i].active != 0 and d.fenced[i].wmask & b != 0 and d.fenced[i].op & failed_flag != 0) break true;
        } else false;
    }

    /// The members whose open window is only that of appended commits. Their
    /// durable end has not moved, so they are as they were before it opened.
    fn appendedOnly(d: *const volatile Data) u32 {
        var appended: u32 = 0;
        var other: u32 = 0;
        for (0..max_writers) |w| {
            if (d.commit[w].active == 0) continue;
            if (d.commit[w].op & appended_flag != 0) appended |= d.commit[w].wmask else other |= d.commit[w].wmask;
        }
        return appended & ~other;
    }

    /// Close the window of the members in `b` that no commit names. Inside a
    /// page update.
    fn closeUnused(d: *Data, b: u32) void {
        var used: u32 = 0;
        for (&d.commit) |*e| {
            if (e.active != 0) used |= e.wmask;
        }
        d.win &= ~(b & ~used);
    }

    /// Whether the sync of member m has been running for long.
    fn syncStalls(conn: *Conn, m: usize) bool {
        const since = @atomicLoad(u64, &conn.snap.?.sync_since[m], .seq_cst);
        return since != 0 and monotonicNs() -| since > sync_stall_ns;
    }

    /// Until every commit that is appended to member m now is durable, syncing
    /// it here if nobody does. `Busy` after `deadline`, `Fenced` if the sync
    /// failed. With R[m] held none is left after it.
    fn settle(conn: *Conn, m: usize, deadline: u64) Error!void {
        if (fault.mutated("group-unsettled")) return;
        const first = conn.group(m);
        var late = false;
        while (true) {
            const now = conn.group(m);
            if (now.state == .failed or now.fails != first.fails) return error.Fenced;
            if (now.state == .none or now.durable >= first.head) return;
            if (late) return error.Busy;
            if (ofd.tryLock(conn.lock_fd, sByte(m), .exclusive)) {
                const done = conn.groupSync(m, false);
                ofd.unlock(conn.lock_fd, sByte(m));
                if (!done) os.sleepUs(1000);
            } else os.sleepUs(100);
            late = monotonicNs() > deadline;
        }
    }

    /// The end of the busy timeout, for a statement from its first wait on.
    fn waitEnd(conn: *Conn) u64 {
        if (conn.stmt_occ and conn.wait_start == 0) conn.wait_start = monotonicNs();
        const start = if (conn.stmt_occ) conn.wait_start else monotonicNs();
        return start + conn.wait_ms * std.time.ns_per_ms;
    }

    /// A statement in autocommit mode may hand out nothing that it read before
    /// its commit is durable: `keeps` says so of its program
    /// (`zova_keeps_to_itself`). Nor may anything else of this handle run
    /// beside it that could.
    pub fn stack(conn: *Conn, keeps: bool) void {
        conn.stacking = keeps and conn.mode == .cwal and conn.role == .writer and !conn.replica and conn.repl == null and
            !conn.alone_held and conn.txn == .occ and conn.stmt_occ and !conn.joined and
            conn.views_held == 0 and !fault.mutated("no-group");
    }

    /// A statement that could stand on commits that are not durable ends
    /// without a commit of its own. What it says, a constraint for example,
    /// then waits for them.
    pub fn settleStatement(conn: *Conn) Error!void {
        // It starts again, or is refused, and says nothing.
        if (!conn.stacking or conn.kept_r != 0 or conn.refused == .unsynced) return;
        for (0..max_members) |m| {
            if ((conn.read_touched | conn.r_ex) & slotBit(m) != 0) try conn.settle(m, conn.waitEnd());
        }
    }

    /// Sync member m's WAL for every commit appended to it by now, holding
    /// S[m]. False if this handle could not open the WAL: another one may be
    /// able to, unless `last`, which counts as a failed sync.
    // badbox-ignore zig/unopened-as-missing: no failed open counts as a missing file: the sync is tried again, or has failed
    fn groupSync(conn: *Conn, m: usize, last: bool) bool {
        const p = conn.snap.?;
        const b = slotBit(m);
        var buf: [1100]u8 = undefined;
        const wal = memberWalPath(&buf, conn.paths[m]) catch return false;
        const fd: c_int = if (fault.shouldFail("group-open-wal")) -1 else os.open(wal, .{ .access = .read_write }) catch -1;
        if (fd < 0 and !last) return false;
        defer if (fd >= 0) os.close(fd);
        conn.pageLock();
        var waits = false;
        var again = false;
        const cur = conn.view();
        for (&cur.commit) |*e| {
            if (!isAppended(e, b)) continue;
            waits = true;
            if (e.op & (syncing_flag | rewrite_flag) != 0) again = true;
        }
        if (!waits) {
            conn.pageUnlock();
            return true;
        }
        const base = cur.hdr[m];
        const head = cur.head(m);
        const fails = p.sync_fails[m];
        @atomicStore(u64, &p.sync_since[m], monotonicNs(), .seq_cst);
        if (!fault.mutated("group-unmarked")) {
            const d = conn.pageBegin();
            for (&d.commit) |*e| {
                if (e.active == 0 or e.wmask & b == 0) continue;
                if (again and !fault.mutated("group-rewrite-once")) e.op |= rewrite_flag;
                if (e.op & appended_flag == 0) continue;
                e.op = (e.op & ~leader_bits) | syncing_flag | @as(u32, conn.slot orelse 0) << leader_shift;
            }
            conn.pageCommit(false);
        }
        conn.pageUnlock();
        test_delay.hitm("group-marked-m", m);
        const ok = fd >= 0 and conn.syncShared(m, fd, wal, &base, &head, again);
        test_delay.hitm("group-synced-m", m);
        conn.pageLock();
        const d = conn.pageBegin();
        // A commit after these may have failed meanwhile, and undone them too.
        // Its fence is there as long as S[m] is held (`recoverFenceIn`).
        if (p.sync_fails[m] != fails) {} else if (!ok and !fault.mutated("group-failure-ignored")) conn.failGroup(d, m) else {
            d.hdr[m] = head;
            d.ver[m] += 1;
            for (&d.commit) |*e| {
                if (!isAppended(e, b) or e.mx() > hdrMx(&head)) continue;
                e.* = .{};
                conn.stats.group_covered += 1;
            }
            closeUnused(d, b);
            conn.stats.group_syncs += 1;
        }
        conn.pageCommit(false);
        @atomicStore(u64, &p.sync_since[m], 0, .seq_cst);
        conn.pageUnlock();
        test_delay.hitm("group-done-m", m);
        return true;
    }

    fn syncShared(conn: *Conn, m: usize, fd: c_int, wal: [:0]const u8, base: *const [48]u8, head: *const [48]u8, again: bool) bool {
        if (again and !fault.mutated("group-not-rewritten")) {
            conn.stats.group_rewrites += 1;
            rewriteFrames(fd, wal, base, head) catch {
                conn.log("member {d}: frames {d} to {d} cannot be written again", .{ m, hdrMx(base) + 1, hdrMx(head) });
                return false;
            };
            test_delay.hitm("group-rewritten-m", m);
        }
        fault.event("sync");
        if (fault.shouldFail("sync-wal")) {
            if (fault.powerLoss()) overlay.failSync(wal);
            return false;
        }
        if (fault.powerLoss()) overlay.flush(wal);
        _ = @atomicRmw(u64, &fault.syncs, .Add, 1, .seq_cst);
        if (hooks and test_delay.wal_sync_delay_us != 0) os.sleepUs(test_delay.wal_sync_delay_us);
        os.sync(fd, .full) catch return false;
        if (fault.powerLoss()) overlay.synced(wal, false);
        fault.event("sync-done");
        test_delay.hitm("sync-m", m);
        return true;
    }

    /// Write the frames after `base` up to `head` again as they are, so that the
    /// next sync writes them to the disk whatever became of an earlier one.
    /// They must be the commits that lead to `head`: the chain of checksums
    /// starts at `base` and ends at `head`. Without the end, frames of a commit
    /// that failed at the same place, and were cut, could pass.
    fn rewriteFrames(fd: c_int, wal: [:0]const u8, base: *const [48]u8, head: *const [48]u8) Error!void {
        if (!hdrSaltsEqual(base, head)) return error.ProtocolViolation;
        const size: usize = @intCast(frameSize(head));
        const frame = std.heap.c_allocator.alloc(u8, size) catch return error.Io;
        defer std.heap.c_allocator.free(frame);
        const big = head[13] != 0;
        var s: [2]u32 = .{ std.mem.readInt(u32, base[24..28], native_endian), std.mem.readInt(u32, base[28..32], native_endian) };
        var offset = frameEnd(base);
        const end = frameEnd(head);
        while (offset < end) : (offset += @intCast(size)) {
            @memset(frame, 0);
            if (os.pread(fd, frame.ptr, size, offset) < 0) return error.Io;
            if (fault.powerLoss()) if (overlay.find(wal, false)) |slot| overlay.applyTo(slot, frame, offset);
            if (!std.mem.eql(u8, frame[8..16], head[32..40])) return error.ProtocolViolation;
            walChecksum(big, frame[0..8], &s);
            walChecksum(big, frame[wal_frame_header_size..], &s);
            if (s[0] != std.mem.readInt(u32, frame[16..20], .big) or s[1] != std.mem.readInt(u32, frame[20..24], .big)) return error.ProtocolViolation;
            fault.event("group-rewrite");
            if (fault.powerLoss()) {
                overlay.add(wal, offset, frame);
            } else if (os.pwrite(fd, frame.ptr, size, offset) != @as(isize, @intCast(size))) return error.Io;
        }
        if (fault.mutated("group-end-unchecked")) return;
        if (s[0] != std.mem.readInt(u32, head[24..28], native_endian) or s[1] != std.mem.readInt(u32, head[28..32], native_endian)) return error.ProtocolViolation;
    }

    /// The commits after member m's durable end are undone: fence it, and tell
    /// each owner. Inside a page update.
    fn failGroup(conn: *Conn, d: *Data, m: usize) void {
        const b = slotBit(m);
        conn.log("member {d}: the commits that shared a sync are undone", .{m});
        conn.snap.?.sync_fails[m] += 1;
        recordFence(d, .{ .active = 1, .wmask = b, .op = failed_flag }, b);
        for (&d.commit) |*e| {
            if (e.active != 0 and e.wmask & b != 0) e.* = .{ .active = 1, .op = failed_flag };
        }
        conn.stats.fenced_failed += 1;
    }

    /// A writing statement starts to read member m, outside a cut and where the
    /// last commit left it. If that commit is not durable, and the statement
    /// hands something out before its own one is, settle it, and SQLite reads
    /// the wal-index again. Under R[m], so that nobody
    /// appends meanwhile; otherwise SQLite would never find the same header
    /// twice beside a steady stream of commits.
    fn readsDurable(conn: *Conn, m: u8) enum { yes, again, refused } {
        if (conn.txn != .occ or !conn.stmt_occ or conn.stacking or conn.role != .writer) return .yes;
        if (conn.group(m).state == .none or fault.mutated("group-read-early")) return .yes;
        if (conn.refused == .unsynced) conn.refused = .none;
        // With another member reserved, it must not wait for this one.
        const alone = conn.r_ex | conn.r_sh == 0;
        const done: Error!void = if (conn.r_ex & slotBit(m) == 0 and alone) held: {
            conn.acquireR(m, true, true) catch |err| break :held err;
            conn.dropR(m);
        } else conn.settle(m, conn.waitEnd());
        done catch |err| {
            conn.stats.gate_refusals += 1;
            if (err == error.Fenced) conn.fenced_member = m;
            conn.refused = switch (err) {
                error.Fenced => .fenced,
                error.Busy => if (conn.refused == .held) .held else .unsynced,
                error.Rebuild => .rebuild,
                else => .protocol,
            };
            return .refused;
        };
        return .again;
    }

    /// Whether other handles wait for member m, in its row (`Queue`), so that
    /// the commit under way gives R[m] back before its sync. Alone, a commit
    /// that syncs itself costs less.
    fn othersWait(conn: *Conn, m: usize) bool {
        return !conn.rowsEmpty(m, 1) or fault.mutated("group-always");
    }

    /// Whether the commit of member m, which reads no other one, shares its
    /// sync, and its header before it. It must if it stands on commits that are
    /// not durable. Called in the commit hook, holding R[m]. `Busy` or `Fenced`
    /// if it stands on some and cannot share.
    fn mayShare(conn: *Conn, m: usize, plain: bool) Error!bool {
        const waits = conn.group(m).state != .none;
        if (!waits and !(plain and conn.stacking and conn.othersWait(m))) return false;
        if (plain and conn.stacking) {
            try conn.saveHeader(m, &conn.share_hdr);
            // A commit that starts the WAL, or starts it again, is its own sync.
            if (hdrMx(&conn.share_hdr) != 0 and conn.wal_copied & slotBit(m) == 0) return true;
        }
        if (waits) try conn.settle(m, conn.waitEnd());
        return false;
    }

    const Fate = enum { waits, saved, failed };

    fn sharedFate(conn: *Conn) Fate {
        const p = conn.snap.?;
        const w = conn.slot.?;
        while (true) {
            const s1 = conn.evenSeq();
            const d: *volatile Data = &p.data[@atomicLoad(u64, &p.cur, .seq_cst) & 1];
            const active = d.commit[w].active;
            const op = d.commit[w].op;
            if (@atomicRmw(u64, &p.seq, .Add, 0, .seq_cst) != s1) continue;
            return if (active == 0) .saved else if (op & failed_flag != 0) .failed else .waits;
        }
    }

    /// The rest of a commit that shares its sync, once it is published: give
    /// R[m] back and wait until a sync has covered it. Nothing limits the wait:
    /// the commit is in the WAL, and only the sync can tell what becomes of it.
    fn shareCommit(conn: *Conn) c_int {
        const m = lowestSlot(conn.hook_w);
        const b = slotBit(m);
        const w = conn.slot.?;
        var live: [48]u8 = undefined;
        const known = if (conn.liveHeader(m, &live, true)) |_| true else |_| false;
        conn.pageLock();
        const cur = conn.view();
        const schema_known = conn.schema_ver[m] == cur.ver[m];
        const schema_gen = cur.schema_gen;
        if (cur.commit[w].op & failed_flag == 0) {
            const d = conn.pageBegin();
            if (!known) {
                conn.failGroup(d, m);
            } else if (hdrMx(&live) <= hdrMx(&d.hdr[m])) {
                // It wrote nothing, and what it read is durable.
                d.commit[w] = .{};
                closeUnused(d, b);
            } else {
                d.commit[w].append(&live);
                // Nothing else of the header may have changed.
                if (!std.mem.eql(u8, &d.commit[w].header(&d.hdr[m]), &live)) conn.failGroup(d, m);
            }
            conn.pageCommit(false);
        }
        conn.pageUnlock();
        test_delay.hitm("group-appended-m", m);
        conn.dropR(m);
        test_delay.hitm("group-waits-m", m);
        var unopened: u64 = 0;
        const fate = while (true) {
            const fate = conn.sharedFate();
            if (fate != .waits) break fate;
            if (!ofd.tryLock(conn.lock_fd, sByte(m), .exclusive)) {
                os.sleepUs(100);
                continue;
            }
            const done = conn.groupSync(m, unopened != 0 and monotonicNs() > unopened);
            ofd.unlock(conn.lock_fd, sByte(m));
            if (done) continue;
            if (unopened == 0) unopened = conn.waitEnd();
            os.sleepUs(1000);
        };
        conn.share = false;
        if (fate == .failed) {
            conn.log("the sync that this commit shared failed", .{});
            conn.in_commit = false;
            conn.clearOwnEntry(m);
            conn.markUndone(b);
            return c.SQLITE_IOERR_FSYNC;
        }
        conn.stats.shared_commits += 1;
        // SQLite reads this commit, and what came after it, from here on.
        conn.view_ver[m] = unknown_view;
        if (schema_known) {
            conn.pageLock();
            const d = conn.view();
            if (d.schema_gen == schema_gen) conn.schema_ver[m] = d.ver[m];
            conn.pageUnlock();
        }
        conn.commitEnded();
        return c.SQLITE_OK;
    }

    /// Take the message of a failed sync, and recover the member before this
    /// handle's next transaction.
    fn clearOwnEntry(conn: *Conn, m: usize) void {
        conn.pageLock();
        const d = conn.pageBegin();
        d.commit[conn.slot.?] = .{};
        conn.pageCommit(false);
        conn.pageUnlock();
        conn.own_fence = @intCast(m);
    }

    /// `endFailed` of a commit that was to share its sync and failed before it
    /// was appended. Its frames are cut, which syncs the WAL: first the commits
    /// below are synced, or that sync could take the error of theirs.
    fn failedShare(conn: *Conn) u32 {
        conn.share = false;
        const m = lowestSlot(conn.hook_w);
        const b = slotBit(m);
        if (conn.r_ex & b == 0) return b;
        if (!fault.mutated("group-cut-unsettled")) while (true) {
            conn.settle(m, conn.waitEnd()) catch |err| if (err == error.Busy) continue;
            break;
        };
        var live: [48]u8 = undefined;
        const known = if (conn.liveHeader(m, &live, true)) |_| true else |_| false;
        var cut = known and !publishedSince(&live, &conn.share_hdr) and conn.sharedFate() != .failed;
        if (cut) conn.discardUnpublished(m, &conn.share_hdr, false, "rollback") catch {
            cut = false;
        };
        if (!cut) {
            conn.pageLock();
            if (conn.view().commit[conn.slot.?].op & failed_flag == 0) {
                const d = conn.pageBegin();
                conn.failGroup(d, m);
                conn.pageCommit(false);
            }
            conn.pageUnlock();
            conn.clearOwnEntry(m);
            return b;
        }
        conn.pageLock();
        const d = conn.pageBegin();
        d.commit[conn.slot.?] = .{};
        closeUnused(d, b);
        conn.pageCommit(false);
        conn.pageUnlock();
        conn.stats.truncated_failed += 1;
        return 0;
    }

    // -- VFS gate ---------------------------------------------------------------

    /// `gateWrite` with the set held alone, which takes no reservation: a
    /// prepared transaction's hold still refuses a write of its members
    /// (#416). A checkpoint and a wal-index rebuild write no page content.
    fn aloneWrite(conn: *Conn, m: u8) bool {
        if (conn.ckpt_member != null or !conn.shmHeaderValid(m) or fault.mutated("alone-write-held-ok")) return true;
        conn.pageLock();
        const held = conn.heldByPrepare(m) != .free;
        conn.pageUnlock();
        if (!held) return true;
        conn.stats.gate_refusals += 1;
        conn.refused = .held;
        return false;
    }

    /// SQLite asks for member m's WAL write lock.
    fn gateWrite(conn: *Conn, m: u8) bool {
        conn.refused = .none;
        if (fault.mutated("no-gate")) return true;
        if (conn.pending & slotBit(m) != 0 and conn.binding != m and conn.ckpt_member == null and !conn.replica and
            !conn.headerTorn(m) and !fault.mutated("pending-store-written"))
        {
            // A store that only a bind's key names is not the set's: the
            // bind can still be undone, and a commit's marker that names the
            // store would then stop every recovery (#911).
            conn.stats.gate_refusals += 1;
            conn.refused = .unbound;
            conn.unbound_refused = m;
            return false;
        }
        if (conn.alone_held) return conn.aloneWrite(m);
        // A wal-index rebuild only reads the member.
        // With a torn header, SQLite asks for the lock to rebuild the
        // wal-index, not to write (a write after an invalid header ends in
        // SQLITE_BUSY_SNAPSHOT, before any frame).
        const rebuild = conn.headerTorn(m);
        if (conn.declared != null and conn.outsideFootprint(m, !rebuild)) return false;
        const b = slotBit(m);
        // The replication backpressure policy (#361), before any frame: a
        // checkpoint of m (which copies) and a rebuild write none.
        if (!rebuild and conn.ckpt_member == null) if (conn.repl) |r| if (repl_source.backpressureArmed(r.shared)) if (conn.member_db[m]) |f| if (liveOf(f)) |live| {
            if (repl_source.backpressured(r.shared, m, live)) {
                conn.stats.gate_refusals += 1;
                conn.refused = .backpressure;
                return false;
            }
        };
        if (conn.r_ex & b != 0 and (rebuild or !conn.grantedTurn(m))) return true;
        if (!rebuild) {
            switch (conn.txn) {
                .declared => if (!fault.mutated("no-footprint-gate")) {
                    // Writing an undeclared member.
                    conn.stats.gate_refusals += 1;
                    conn.refused = .protocol;
                    return false;
                } else return conn.statementWrite(m),
                .occ => return conn.firstWrite(m),
                .read => return if (conn.role == .writer) conn.firstWrite(m) else conn.statementWrite(m),
                .none => return conn.statementWrite(m),
            }
        }
        // A wal-index rebuild (SQLite's own recovery). A transaction that
        // holds R[m] SH cannot upgrade it without risking a deadlock: it
        // ends and rebuilds outside (N3).
        if (conn.r_sh & b != 0) {
            if (conn.txn != .none or c.sqlite3_get_autocommit(conn.db) == 0) {
                conn.refused = .rebuild;
                conn.rebuild |= b;
            }
            return false;
        }
        // A snapshot open that holds SQLite's checkpoint lock: SQLite's
        // recovery needs that byte exclusively and cannot run inside it,
        // and the open would retry for about 10 s while every other
        // recovery waits for the byte (#554). It ends, and rebuilds outside.
        if (conn.opening and !conn.ckpt_skipped[m] and !fault.mutated("open-rebuilds-inside")) {
            conn.refused = .rebuild;
            conn.rebuild |= b;
            return false;
        }
        // A wal-index rebuild writes no file, so a prepared transaction's
        // hold does not refuse it (#401).
        const exempt_was = conn.hold_exempt;
        conn.hold_exempt = true;
        defer conn.hold_exempt = exempt_was;
        conn.rebuilding = true;
        defer conn.rebuilding = false;
        conn.acquireR(m, true, false) catch |err| switch (err) {
            // A fenced member stays readable, and its wal-index may need
            // rebuilding (every process that had its -shm open is gone).
            // The rebuild writes no file; the fence keeps every writer and
            // checkpointer off m, and its windows stay open, so readers
            // still see m as it was before the dead commit (N2).
            // error.Rebuild: the death check itself needs the header; the
            // dead commit is handled at the next acquisition, after the
            // rebuild (its window stays open meanwhile).
            error.Fenced, error.Rebuild => {
                if (err == error.Fenced and fault.mutated("no-fenced-rebuild")) return false;
                if (!conn.tryR(m, true)) return false;
                conn.r_ex |= b;
            },
            // Another handle holds R[m]: refused as `Busy`, which a caller
            // retries. Without a refusal SQLite returns SQLITE_BUSY, which
            // no busy handler retries inside a transaction (#565).
            error.Busy => {
                if (!fault.mutated("gate-rebuild-no-refusal")) {
                    conn.stats.gate_refusals += 1;
                    conn.refused = .busy;
                }
                return false;
            },
            else => return false,
        };
        conn.temp_r |= b;
        return true;
    }

    /// A write outside a transaction of this module (a statement of the
    /// handle's own, or SQL that bypassed the coordinator): R[m] EX without
    /// waiting; SQLite's busy handler retries the statement.
    fn statementWrite(conn: *Conn, m: u8) bool {
        conn.acquireR(m, true, false) catch |err| {
            conn.stats.gate_refusals += 1;
            conn.refused = switch (err) {
                error.Fenced => .fenced,
                error.Rebuild => .rebuild,
                error.ProtocolViolation => .protocol,
                else => .busy,
            };
            return false;
        };
        conn.stmt_r |= slotBit(m);
        return true;
    }

    /// An optimistic transaction (or a writer's read): R[m] EX at the first
    /// write to m, which must be unchanged since the transaction's cut.
    /// SQLite itself refuses the write if m's header moved since its read
    /// (SQLITE_BUSY_SNAPSHOT).
    fn firstWrite(conn: *Conn, m: u8) bool {
        const b = slotBit(m);
        const first = conn.r_ex | conn.r_sh == 0;
        const held = conn.r_ex & b != 0;
        if (conn.stmt_occ) return conn.statementOccWrite(m, first);
        (if (first) conn.acquireFirst(m) else conn.acquireR(m, true, false)) catch |err| {
            conn.stats.gate_refusals += 1;
            conn.refused = switch (err) {
                error.Fenced => .fenced,
                // A prepared transaction's hold: `Busy`, and the
                // transaction stays open (#403).
                error.Busy => if (conn.refused == .held) .held else
                // An optimistic transaction never waits holding a
                // reservation, and its first one waited the busy timeout:
                // the transaction must start again.
                .conflict,
                error.Rebuild => .rebuild,
                else => .protocol,
            };
            if (conn.refused == .conflict) conn.occ_fails[m] +|= 1;
            return false;
        };
        var changed = conn.cut_win & b != 0;
        if (!changed) {
            const masks = conn.pageMasks();
            changed = masks.win & b != 0 or conn.pageVer(m) != conn.cut_ver[m];
        }
        if (changed and !fault.mutated("occ-no-write-validation")) {
            conn.dropR(m);
            conn.stats.gate_refusals += 1;
            conn.refused = .conflict;
            conn.occ_fails[m] +|= 1;
            return false;
        }
        conn.occ_fails[m] = 0;
        // Inside a query's own read. If SQLite refuses the write, the
        // reservation goes with its write lock, not at the query's end.
        if (conn.statement_read != null and !held) conn.stmt_r |= b;
        return true;
    }

    /// The first write to m of one statement's optimistic transaction
    /// (`beginWriteStatement`). SQLite starts a statement's reads of every
    /// member it names before it reads a row, and the write of m right after
    /// m's read, refusing it itself (SQLITE_BUSY_SNAPSHOT) if m moved since:
    /// no cut check is needed here. Holding no reservation, a busy R[m] is
    /// retried by SQLite's busy handler; holding one, the statement must
    /// not wait: `Conflict`, with a code SQLite does not retry
    /// (`refusalCode`). The busy handler's sleep waits in turn for R[m] and
    /// may end with it held (`waitTurn`).
    ///
    /// While it waited, or since it compared the schemas, another commit may
    /// have ended: one that wrote m and created a table in main, whose name
    /// the statement took for m's. SQLite sees only what changed in the
    /// members it names. So the statement starts again, still holding its
    /// reservations, and compares them under these (`beginWriteStatement`):
    /// a later commit cannot write their members.
    ///
    /// That holds for each member the statement writes: such a commit can also
    /// end between two reservations. SQLite takes all of a statement's own
    /// before its first row. One that asks later is another statement, which a
    /// function runs inside it: that one gets `Conflict`, since the function
    /// would run twice.
    fn statementOccWrite(conn: *Conn, m: u8, none_held: bool) bool {
        const granted = conn.grantedTurn(m);
        conn.queue.granted = false;
        var first = none_held or granted;
        // Compared again, it writes another member first than those it held.
        if (conn.restart_r != 0 and conn.r_ex | conn.r_sh == conn.restart_r and conn.write_locked & conn.restart_r == 0) {
            for (0..max_members) |k| if (conn.restart_r & slotBit(k) != 0) conn.dropR(k);
            conn.restart_r = 0;
            first = true;
        }
        if (conn.refused == .unsynced) conn.refused = .none;
        if (!granted) (if (first and !conn.mayAsk(m) and !conn.lastTry()) error.Busy else conn.acquireR(m, true, false)) catch |err| {
            conn.stats.gate_refusals += 1;
            if (conn.wait_start == 0) conn.wait_start = monotonicNs();
            conn.refused = switch (err) {
                error.Fenced => .fenced,
                error.Busy => if (conn.refused == .held or conn.refused == .unsynced) conn.refused else if (first) .busy else .conflict,
                error.Rebuild => .rebuild,
                else => .protocol,
            };
            if (conn.refused == .busy) {
                conn.queue.m = m;
                queue_waiter = conn;
            }
            return false;
        };
        if ((first or !fault.mutated("schema-first-only")) and conn.restarts and !conn.joined and conn.movedBeside()) {
            conn.stats.gate_refusals += 1;
            if (!first and conn.writers() > 1) {
                conn.refused = .conflict;
                return false;
            }
            conn.refused = .moved;
            conn.kept_r = conn.r_ex & ~conn.temp_r;
            return false;
        }
        test_delay.hit("statement-reserved");
        return true;
    }

    /// SQLite's busy handler counts each start of a statement alone. Give one
    /// that starts again only what is left of the busy timeout (`resetTxn`
    /// puts it back).
    fn shortenWait(conn: *Conn) void {
        if (conn.wait_start == 0) return;
        const waited = (monotonicNs() - conn.wait_start) / std.time.ns_per_ms;
        _ = c.sqlite3_busy_timeout(conn.db, std.math.cast(c_int, conn.wait_ms -| waited) orelse std.math.maxInt(c_int));
        conn.queue.slept_us = 0;
        conn.wait_short = true;
    }

    /// Lock-free: whether a member that this handle has not reserved has
    /// changed since its schema was compared. SQLite compares those it writes.
    /// One that an open statement holds stays, for this handle, as it was.
    fn movedBeside(conn: *Conn) bool {
        if (fault.mutated("schema-unchecked") or fault.mutated("schema-wait-unchecked")) return false;
        const others = conn.present & ~conn.r_ex & ~conn.views_held;
        if (others == 0) return false;
        const p = conn.snap.?;
        while (true) {
            const s1 = conn.evenSeq();
            const d: *volatile Data = &p.data[@atomicLoad(u64, &p.cur, .seq_cst) & 1];
            var moved = false;
            // Where no schema has changed since, no other commit matters.
            const same = if (conn.schemas_at) |at| at.gen == d.schema_gen and at.generation == conn.generation and !conn.views_old else false;
            var left = if (same) 0 else others;
            while (left != 0) : (left &= left - 1) {
                const k = lowestSlot(left);
                if (d.ver[k] != conn.schema_ver[k]) moved = true;
            }
            if (@atomicRmw(u64, &p.seq, .Add, 0, .seq_cst) == s1) return moved;
        }
    }

    /// The statement that `moved` refused has ended. Whether it starts again,
    /// for the `tries`th time: it then holds its reservations.
    pub fn restartStatement(conn: *Conn, tries: u8) bool {
        conn.refused = .none;
        if (tries <= 8) {
            conn.stats.statement_restarts += 1;
            return true;
        }
        conn.refused = .moved;
        conn.dropKept();
        return false;
    }

    fn dropKept(conn: *Conn) void {
        const kept = conn.kept_r;
        conn.kept_r = 0;
        for (0..max_members) |m| if (kept & slotBit(m) != 0) conn.dropR(m);
    }

    /// Set the busy timeout: the reservations' waits and SQLite's busy
    /// handler.
    pub fn setBusyTimeout(conn: *Conn, ms: c_int) void {
        conn.wait_ms = @intCast(@max(ms, 0));
        _ = c.sqlite3_busy_timeout(conn.db, ms);
    }

    /// Member m's `ver` in the current version, lock-free.
    fn pageVer(conn: *Conn, m: usize) u64 {
        const p = conn.snap.?;
        while (true) {
            const s1 = conn.evenSeq();
            const d: *volatile Data = &p.data[@atomicLoad(u64, &p.cur, .seq_cst) & 1];
            const v = d.ver[m];
            if (@atomicRmw(u64, &p.seq, .Add, 0, .seq_cst) == s1) return v;
        }
    }

    /// `Data.schema_gen` in the current version, lock-free.
    fn pageSchemaGen(conn: *Conn) u32 {
        const p = conn.snap.?;
        while (true) {
            const s1 = conn.evenSeq();
            const d: *volatile Data = &p.data[@atomicLoad(u64, &p.cur, .seq_cst) & 1];
            const gen = d.schema_gen;
            if (@atomicRmw(u64, &p.seq, .Add, 0, .seq_cst) == s1) return gen;
        }
    }

    /// Whether the open transaction declared a footprint (`declare`) that
    /// leaves out reading member m, or writing it when `write`. Refuses the
    /// lock (`footprint`): SQLITE_MISUSE fails the statement at once, with
    /// no busy retry, and the transaction stays open.
    fn outsideFootprint(conn: *Conn, m: u8, write: bool) bool {
        const declared = conn.declared orelse return false;
        if (conn.internal or c.sqlite3_get_autocommit(conn.db) != 0) return false;
        const allowed = if (write) declared.write else declared.read | declared.write;
        if (allowed & slotBit(m) != 0) return false;
        conn.stats.gate_refusals += 1;
        conn.refused = .footprint;
        conn.footprint_refused = m;
        return true;
    }

    /// The member of the last lock refused for being outside the declared
    /// footprint, and its schema name, once: the caller reports it.
    pub fn takeFootprintRefusal(conn: *Conn) ?struct { slot: u8, schema: []const u8 } {
        const m = conn.footprint_refused orelse return null;
        conn.footprint_refused = null;
        return .{ .slot = m, .schema = conn.schemas[m] };
    }

    /// The xShmLock result for a refused WAL write lock. A rebuild refused
    /// under R[m] SH (N3) returns a BUSY code other than SQLITE_BUSY:
    /// walIndexReadHdr passes it up at once instead of retrying for about
    /// 10 s and failing with SQLITE_PROTOCOL. A conflict is a stale write,
    /// as SQLite's own SQLITE_BUSY_SNAPSHOT.
    fn refusalCode(conn: *const Conn) c_int {
        return switch (conn.refused) {
            // In a snapshot open, SQLite's busy handler would retry the
            // refused open until the busy timeout: end it at once.
            .rebuild => if (conn.opening) c.SQLITE_LOCKED else c.SQLITE_BUSY_RECOVERY,
            // SQLite's busy handler retries any BUSY code at a statement's
            // first write to a member, which for a statement holding a
            // reservation would be the wait the deadlock rule forbids. A
            // transaction's first write is never retried (it has read).
            .conflict => if (conn.stmt_occ) c.SQLITE_LOCKED else c.SQLITE_BUSY_SNAPSHOT,
            .footprint => c.SQLITE_MISUSE,
            // Waiting does not clear it before the copy catches up: never
            // let the busy handler retry it.
            .backpressure => c.SQLITE_LOCKED,
            // Nor a prepared transaction's hold (#403): `Busy` at once.
            .held => c.SQLITE_LOCKED,
            // Nor a bind that is not finished: nothing says when it ends.
            .unbound => c.SQLITE_LOCKED,
            .moved => c.SQLITE_LOCKED,
            // The busy timeout is over, which SQLite's busy handler does not
            // know: it counts only its own waits.
            .unsynced => c.SQLITE_LOCKED,
            // Nor a fence a statement's own death check recorded at its
            // first write: the statement recovers it and runs again
            // (#598, `Statement.step`).
            .fenced => if (conn.stmt_occ and !fault.mutated("no-statement-fence-recovery")) c.SQLITE_LOCKED else c.SQLITE_BUSY,
            else => c.SQLITE_BUSY,
        };
    }

    /// SQLite asks this connection for member m's WAL write lock (`flags`).
    /// Among the set's handles the reservations already exclude each other
    /// (`gateWrite`: R[m] EX, or the set held alone), so the lock is granted
    /// here and never reaches the unix VFS: one lock and one unlock call
    /// less per written member and commit. The pin, taken first, keeps every
    /// connection outside the protocol from taking it meanwhile. A shared
    /// request (a read-only wal-index probing for a writer) and its release
    /// are answered from the pin.
    fn writeLockRequest(conn: *Conn, f: *File, flags: c_int) c_int {
        const m = f.member;
        if (flags & c.SQLITE_SHM_UNLOCK != 0) {
            if (flags & c.SQLITE_SHM_EXCLUSIVE != 0) conn.writeUnlocked(m);
            return c.SQLITE_OK;
        }
        const rc = pinWriteLock(f);
        if (rc != c.SQLITE_OK) return rc;
        if (flags & c.SQLITE_SHM_EXCLUSIVE == 0) return c.SQLITE_OK;
        if (!conn.gateWrite(m)) return conn.refusalCode();
        conn.takeEmptiedWal(m);
        conn.write_locked |= slotBit(m);
        // SQLite has read page 1 and changed nothing yet.
        conn.base_cookie[m] = conn.schemaCookie(m);
        return c.SQLITE_OK;
    }

    /// Member m's WAL can be emptied between the begin of a transaction and
    /// its first write. One that began with the WAL fully copied reads the
    /// database file alone and holds read mark 0, for which a checkpoint does
    /// not wait; nor does a write that starts the WAL again and is rolled
    /// back. Nothing was committed, but SQLite is about to compare the whole
    /// wal-index header and would refuse the write (#955). Such a header
    /// becomes this handle's own. m's write lock is held, so it stays.
    ///
    /// Nothing but the last frame, the salts and the header's checksum may
    /// differ. A commit also changes the change counter and the checksum of
    /// its last frame. Nor can a WAL with such a commit be emptied beside this
    /// transaction: mark 0 keeps a checkpoint from copying new frames.
    fn takeEmptiedWal(conn: *Conn, m: u8) void {
        if (fault.mutated("emptied-wal-refused")) return;
        const f = conn.member_db[m] orelse return;
        var live: [48]u8 = undefined;
        if (!(readHeaderCopies(f, &live) orelse false)) return;
        const own = zova_unread_wal_header(conn.db.?, conn.schemas[m].ptr) orelse return;
        var restarted = own.*;
        @memset(restarted[16..20], 0);
        @memcpy(restarted[32..48], live[32..48]);
        if (!std.mem.eql(u8, &restarted, &live)) return;
        own.* = live;
    }

    fn writeUnlocked(conn: *Conn, m: u8) void {
        const b = slotBit(m);
        conn.write_locked &= ~b;
        if (conn.temp_r & b != 0) {
            conn.dropR(m);
            return;
        }
        if (conn.in_commit) {
            // C7: R[m] stays until the windows close; this mutation drops
            // it together with SQLite's write lock, before.
            if (fault.mutated("early-release") and conn.r_ex & b != 0) conn.dropR(m);
            test_delay.hitm("wunlock-m", m);
            return;
        }
        if (conn.stmt_r & b != 0) conn.dropR(m);
    }

    /// Returns false for a commit frame written outside a commit the hook
    /// (or `beginVacuum`) approved: a path that bypasses the commit hook
    /// would publish it without a window, and from a reader handle. And for
    /// any write to a member this handle has not reserved.
    fn observeWalWrite(conn: *Conn, m: u8, bytes: []const u8) bool {
        if (conn.mode != .cwal) return true;
        const b = slotBit(m);
        const commit_frame = bytes.len == wal_frame_header_size and std.mem.readInt(u32, bytes[4..8], .big) != 0;
        if (commit_frame and !conn.in_commit) {
            conn.log("refused commit frame outside a commit (member {d})", .{m});
            return fault.mutated("no-frame-guard");
        }
        // Two handles that append to one WAL overwrite each other's frames,
        // spilled pages included (#657). A handle that holds the set alone
        // needs no reservation.
        if (conn.r_ex & b == 0 and !conn.alone_held and !fault.mutated("no-owner-guard")) {
            conn.log("refused a WAL write without the reservation (member {d})", .{m});
            return false;
        }
        if (conn.in_commit and conn.frame_seen & b == 0) {
            conn.frame_seen |= b;
            test_delay.hitm("write-m", m);
        }
        if (commit_frame) {
            conn.any_commit_frame = true;
            conn.commit_frame |= b;
        }
        return true;
    }

    // -- Checkpoints --------------------------------------------------------------

    /// A process killed while holding an exclusive checkpoint lock leaves
    /// the counter's active count raised, and every later snapshot open
    /// would take the real lock. A live process is counted exactly while it
    /// holds that lock (see ioShmLock), so while this writer holds every
    /// member's checkpoint lock, every counted checkpointer is dead: clear
    /// them. If a live process keeps a lock past the deadline, the count
    /// stays, which only costs readers the real lock.
    fn resetCheckpointers(conn: *Conn) void {
        if (fault.mutated("no-ckpt-reset")) return;
        var held: [max_members]bool = @splat(false);
        defer for (0..max_members) |m| {
            if (!conn.has(m)) continue;
            if (held[m]) {
                const f = conn.member_db[m].?;
                _ = shmLock(f, wal_ckpt_lock, 1, c.SQLITE_SHM_UNLOCK | c.SQLITE_SHM_EXCLUSIVE);
            }
        };
        const deadline = monotonicNs() + 1_000_000_000;
        for (0..max_members) |m| {
            if (!conn.has(m)) continue;
            const f = conn.member_db[m] orelse return;
            while (shmLock(f, wal_ckpt_lock, 1, c.SQLITE_SHM_LOCK | c.SQLITE_SHM_EXCLUSIVE) != c.SQLITE_OK) {
                conn.stats.reset_waits += 1;
                if (monotonicNs() > deadline) return;
                os.sleepUs(100);
            }
            held[m] = true;
        }
        test_delay.point("reset-held");
        conn.log("checkpoint counter reset waits={d}", .{conn.stats.reset_waits});
        fault.event("ckpt-reset");
        _ = @atomicRmw(u64, &conn.snap.?.ckpt, .And, ~(ckpt_started - 1), .seq_cst);
    }

    /// The `Options.autocheckpoint` of Zova's sets: a WAL of 32 MiB (#953).
    /// Each checkpoint writes the pages a second time and syncs the database
    /// file, so a larger WAL means fewer writes, but also a longer copy for
    /// the one writer that meets it, and more frames for readers to look in.
    pub const auto_checkpoint_frames = 32 * 1024 * 1024 / 4096;

    /// Run before a write transaction begins (`beginOccAs`, a writing
    /// `beginDeclaredAs`, `beginWriteStatement`): a TRUNCATE checkpoint of
    /// each member whose WAL holds at least `Options.autocheckpoint` frames
    /// since its last restart. SQLite's own autocheckpoint, which runs after
    /// each commit, is off in CWAL mode. A no-op on readers, in plain mode,
    /// inside a transaction and with no autocheckpoint size.
    ///
    /// A PASSIVE one would not do: SQLite restarts a checkpointed WAL only at
    /// the writer's next write, and only if no reader holds read marks 1..4
    /// then and, on a replication source, the history has copied every frame
    /// (#360 G1, #590). The TRUNCATE copies on a source first, under the
    /// state lock (`replBeforeRestart`), it waits for readers up to
    /// `auto_truncate_wait_ms`, twice if they kept it from copying every
    /// frame at first (`checkpointMemberWait`), and it empties the WAL. One
    /// that did not restart the WAL is tried again after
    /// `auto_truncate_retry_frames` more frames, not the autocheckpoint size,
    /// and waits twice as long, up to `auto_truncate_max_wait_ms`, if readers
    /// were the reason. After a longest wait that failed, the next try also
    /// waits for `auto_truncate_pause_ms` to pass.
    ///
    /// Until the next try, a WAL with that many frames no checkpoint has
    /// copied yet gets a PASSIVE one (`checkpointMember`), if it has also
    /// grown by that many since this handle's last try. Both matter when
    /// overlapping transactions keep the WAL from restarting: it then only
    /// grows (SQLite's checkpoint starvation), and an older read mark can
    /// keep a checkpoint from copying the newest frames, so without them
    /// every begin would try one and the writers would serialize on R[m]
    /// EX (#348).
    pub fn autoCheckpoint(conn: *Conn) void {
        if (conn.autocheckpoint == 0 or conn.mode != .cwal or conn.role != .writer) return;
        if (c.sqlite3_get_autocommit(conn.db) == 0 or conn.txn != .none) return;
        for (0..max_members) |m| {
            // Nor is a write to wait for a checkpoint that waits for a process
            // that stands still.
            if (!conn.has(m) or conn.syncStalls(m)) continue;
            const wal = walFrames(conn.member_db[m]);
            if (conn.autoTruncateDue(m, wal)) {
                const restarted = if (conn.auto_truncate_wal[m]) |last| wal.salt != last.salt else true;
                if (restarted) {
                    conn.auto_truncate_wait[m] = auto_truncate_wait_ms;
                    conn.auto_truncate_after_ns[m] = 0;
                }
                conn.auto_truncate_wal[m] = wal;
                conn.auto_checkpoint_wal[m] = wal;
                const t0 = monotonicNs();
                const done = conn.checkpointMemberWait(m, c.SQLITE_CHECKPOINT_TRUNCATE, conn.auto_truncate_wait[m] * std.time.ns_per_ms, auto_truncate_copies) catch Checkpointed{};
                conn.stats.auto_checkpoint_ns += monotonicNs() - t0;
                conn.stats.auto_truncates += 1;
                if (done.ran) {
                    conn.auto_truncate_wal[m] = null;
                    conn.stats.auto_checkpoints += 1;
                } else {
                    conn.stats.auto_truncate_busy += 1;
                    if (done.wait == .readers) {
                        if (conn.auto_truncate_wait[m] == auto_truncate_max_wait_ms) {
                            conn.auto_truncate_after_ns[m] = monotonicNs() + auto_truncate_pause_ms * std.time.ns_per_ms;
                        }
                        conn.auto_truncate_wait[m] = @min(conn.auto_truncate_wait[m] * 2, auto_truncate_max_wait_ms);
                    }
                }
                continue;
            }
            const limit = wal.limit(conn.autocheckpoint);
            if (wal.uncopied < limit) continue;
            const last = conn.auto_checkpoint_wal[m];
            if (wal.salt == last.salt and wal.frames -| last.frames < limit) continue;
            conn.auto_checkpoint_wal[m] = wal;
            const t0 = monotonicNs();
            if (conn.checkpointMember(m) catch false) conn.stats.auto_checkpoints += 1;
            conn.stats.auto_checkpoint_ns += monotonicNs() - t0;
        }
    }

    /// How long the first TRUNCATE since a restart waits for readers before
    /// it gives up until the next try. A reader that began after the
    /// checkpoint copied the WAL reads at mark 0 and does not hold the
    /// restart up, so the wait is for transactions already open: short read
    /// transactions end within it.
    pub const auto_truncate_wait_ms = 10;
    /// The longest it waits, after tries that readers refused. With reads
    /// that follow each other and last longer than the wait, one is open at
    /// the end of nearly every try, and the WAL would never restart. A try
    /// waits this long for the reads open when it starts and, once every
    /// frame is copied, this long again for those that began before that.
    /// So reads up to this long let the WAL restart, and the writer's begin
    /// waits no longer than twice this per member (plus the checkpoint's
    /// own I/O): a reader that stays open cannot stop it.
    pub const auto_truncate_max_wait_ms = 250;
    /// How many of a try's copies the wait leaves out: the first, and one
    /// each time the oldest of read marks 1..4 is released and the next
    /// attempt can copy further. More can only come from other writers'
    /// commits; those count, so that they cannot prolong the wait.
    pub const auto_truncate_copies = 5;
    /// How long it leaves a member alone after a longest wait that readers
    /// refused: a transaction that stays open for minutes refuses every
    /// try, and this keeps the waits under 10% of the writer's time.
    pub const auto_truncate_pause_ms = 20 * auto_truncate_max_wait_ms;
    /// Frames (of 4 KiB pages, `WalFrames.limit`) after a TRUNCATE that did
    /// not restart the WAL before the next try.
    pub const auto_truncate_retry_frames = 256;

    fn autoTruncateDue(conn: *Conn, m: usize, wal: WalFrames) bool {
        if (fault.mutated("no-auto-truncate")) return false;
        if (wal.frames < wal.limit(conn.autocheckpoint)) return false;
        const last = conn.auto_truncate_wal[m] orelse return true;
        if (wal.salt != last.salt) return true;
        return wal.frames -| last.frames >= wal.limit(auto_truncate_retry_frames) and monotonicNs() >= conn.auto_truncate_after_ns[m];
    }

    /// PASSIVE checkpoint of member m by an idle handle, under a
    /// non-blocking R[m] EX. A fenced member is recovered first; one with a
    /// commit in flight is skipped. Returns whether it ran.
    pub fn checkpointMember(conn: *Conn, m: usize) Error!bool {
        return (try conn.checkpointMemberMode(m, c.SQLITE_CHECKPOINT_PASSIVE)).ran;
    }

    /// The outcome of `checkpointMemberMode`. The frame counts are SQLite's
    /// (`sqlite3_wal_checkpoint_v2`), -1 when the checkpoint did not run.
    pub const Checkpointed = struct {
        ran: bool = false,
        log_frames: c_int = -1,
        checkpointed_frames: c_int = -1,
        /// What to wait for, if it did not run: the handle that has R[m],
        /// or the readers (or another checkpoint) SQLite met.
        wait: enum { none, reservation, readers } = .none,
    };

    /// `checkpointMember` in any SQLite checkpoint mode. A mode that waits
    /// for readers (FULL, RESTART, TRUNCATE) tries again up to the busy
    /// timeout, releasing R[m] between attempts (`checkpointPolled` says
    /// why), and reports `ran = false` if it could not finish. It does not
    /// wait for a member it cannot reserve at first.
    /// Any SQLite failure other than `SQLITE_BUSY` is `Io`.
    pub fn checkpointMemberMode(conn: *Conn, m: usize, mode: c_int) Error!Checkpointed {
        return conn.checkpointMemberWait(m, mode, conn.wait_ms * std.time.ns_per_ms, 0);
    }

    /// `checkpointMemberMode` waiting for readers up to `wait_ns`. With
    /// `copies` (`autoCheckpoint`) that differs in two ways:
    /// - The time of the first `copies` attempts that copied frames is not
    ///   counted as waiting: on a slow drive one sync can outlast the whole
    ///   wait.
    /// - A read that was open at the start can keep the newest frames from
    ///   being copied, and the next read then takes a read mark too, not
    ///   mark 0. So once every frame is copied, the wait starts again, once.
    ///   Without that, reads longer than half of it could refuse every try.
    fn checkpointMemberWait(conn: *Conn, m: usize, mode: c_int, wait_ns: u64, copies: u32) Error!Checkpointed {
        if (mode == c.SQLITE_CHECKPOINT_PASSIVE or fault.mutated("ckpt-wait-held")) return conn.checkpointAttempt(m, mode);
        var deadline = monotonicNs() + wait_ns;
        _ = c.sqlite3_busy_timeout(conn.db, 0);
        defer _ = c.sqlite3_busy_timeout(conn.db, std.math.cast(c_int, conn.wait_ms) orelse std.math.maxInt(c_int));
        var out = try conn.checkpointAttempt(m, mode);
        if (out.wait != .readers) return out;
        var left = copies;
        var restarted = copies == 0;
        if (left != 0) {
            deadline = monotonicNs() + wait_ns;
            left -= 1;
        }
        while (monotonicNs() <= deadline) {
            test_delay.hit("ckpt-wait");
            os.sleepUs(500 + conn.nextRandom() % 1000);
            const t0 = monotonicNs();
            const again = try conn.checkpointAttempt(m, mode);
            // An attempt that did not get R[m] has no frame counts.
            if (again.wait == .reservation) continue;
            if (left != 0 and again.checkpointed_frames > out.checkpointed_frames) {
                deadline += monotonicNs() - t0;
                left -= 1;
            }
            const all_copied = out.checkpointed_frames < out.log_frames and again.checkpointed_frames == again.log_frames;
            out = again;
            if (out.wait == .none) return out;
            if (all_copied and !restarted) {
                deadline = monotonicNs() + wait_ns;
                restarted = true;
            }
        }
        return out;
    }

    /// Whether member m's WAL is an empty file. The caller holds R[m].
    fn walEmpty(conn: *Conn, m: usize) bool {
        const live = liveOf(conn.member_db[m] orelse return false) orelse return false;
        if (live.mx != 0) return false;
        var buf: [1100]u8 = undefined;
        const wal = memberWalPath(&buf, conn.paths[m]) catch return false;
        const fd = os.open(wal, .{}) catch return false;
        defer os.close(fd);
        return os.fileSize(fd) == 0;
    }

    /// One attempt of `checkpointMemberMode`, under a non-blocking R[m] EX.
    fn checkpointAttempt(conn: *Conn, m: usize, mode: c_int) Error!Checkpointed {
        var out: Checkpointed = .{};
        if (conn.mode != .cwal) return error.ProtocolViolation;
        if (c.sqlite3_get_autocommit(conn.db) == 0 or conn.txn != .none) return error.ProtocolViolation;
        var tries: u32 = 0;
        // A checkpoint copies committed pages only: a prepared
        // transaction's hold does not refuse it (#401).
        conn.hold_exempt = true;
        defer conn.hold_exempt = false;
        while (true) : (tries += 1) {
            conn.acquireR(m, true, false) catch |err| switch (err) {
                error.Busy => {
                    out.wait = .reservation;
                    return out;
                },
                error.Rebuild => return out,
                error.Fenced => {
                    if (fault.mutated("ckpt-ignores-fence")) {
                        if (!conn.tryR(m, true)) return out;
                        conn.r_ex |= slotBit(m);
                        break;
                    }
                    if (tries != 0) return out;
                    conn.recoverFence(m) catch return out;
                    continue;
                },
                else => return err,
            };
            break;
        }
        defer conn.dropR(m);
        test_delay.hitm("ckpt-m", m);
        // Another handle has emptied the WAL since this one looked. Doing it
        // again would only give the WAL new salts, and a transaction that has
        // begun in between could not write m any more: `Conflict`, though
        // nobody wrote it (#955).
        if (mode == c.SQLITE_CHECKPOINT_TRUNCATE and !fault.mutated("empty-wal-restarted") and conn.walEmpty(m)) {
            if (m == 0) conn.releaseRetained();
            return .{ .ran = true, .log_frames = 0, .checkpointed_frames = 0 };
        }
        // A RESTART or TRUNCATE needs every frame copied (#360): copy now,
        // and refuse at once if that fails, rather than let the gate make
        // SQLite wait out its busy timeout (F16).
        var repl_held: ?*repl_source.Source = null;
        if (mode >= c.SQLITE_CHECKPOINT_RESTART) if (conn.repl) |r| {
            if (!conn.replBeforeRestart(r, m)) return out;
            repl_held = r;
        };
        defer if (repl_held) |r| r.afterRestart();
        conn.ckpt_member = @intCast(m);
        defer conn.ckpt_member = null;
        const rc = c.sqlite3_wal_checkpoint_v2(conn.db, conn.schemas[m].ptr, mode, &out.log_frames, &out.checkpointed_frames);
        if (rc != c.SQLITE_OK and rc != c.SQLITE_BUSY) return error.Io;
        out.ran = rc == c.SQLITE_OK;
        if (!out.ran) out.wait = .readers;
        if (m == 0) conn.releaseRetained();
        return out;
    }

    /// TRUNCATE checkpoint of member m with the set held alone: whether its
    /// database file now holds everything and its WAL is empty. It copies
    /// committed pages only, so a prepared transaction's hold does not
    /// refuse it (#401, `aloneWrite`).
    pub fn checkpointAlone(conn: *Conn, m: usize) Error!bool {
        if (!conn.alone_held) return error.ProtocolViolation;
        if (!fault.mutated("alone-checkpoint-held")) conn.ckpt_member = @intCast(m);
        defer conn.ckpt_member = null;
        var frames: c_int = -1;
        var copied: c_int = -1;
        const rc = c.sqlite3_wal_checkpoint_v2(conn.db, conn.schemas[m].ptr, c.SQLITE_CHECKPOINT_TRUNCATE, &frames, &copied);
        if (rc != c.SQLITE_OK and rc != c.SQLITE_BUSY) return error.Io;
        return rc == c.SQLITE_OK and frames == 0;
    }

    /// SQLite takes a shared checkpoint lock around each snapshot open (two
    /// fcntl calls per member and read) only so that no checkpoint can
    /// choose to copy frames past the snapshot and record that choice
    /// (nBackfillAttempted) on either side of the open's check. Every
    /// exclusive lock on that byte goes through this VFS and moves the
    /// checkpoint counter first, so the reader skips the real lock and
    /// validates instead: no checkpointer active when the lock is "taken",
    /// none started by the time it is "released". Either a checkpointer
    /// finished before (the reader sees its nBackfillAttempted), or it
    /// starts after the reader holds its read mark (and stops below it).
    /// Otherwise the open is retried. Returns false to take the real lock.
    ///
    /// A passive checkpoint by a connection outside the protocol does not
    /// move the counter. It copies at most up to the head it reads under
    /// its lock, before it looks at the read marks. So if the head is still
    /// the cut when the lock is "released", after the mark is set, one that
    /// missed the mark cannot copy past the cut. Otherwise the open is
    /// retried; a cut that the head has passed already, as in the window of
    /// a published or dead commit, takes the real lock (#416).
    ///
    /// The open after a retried one takes the real lock on every member, so
    /// steady commits or checkpoints cannot keep a read from opening.
    fn ckptLockShared(conn: *Conn, member: u8, take: bool) bool {
        const page = conn.snap.?;
        if (take) {
            test_delay.point("open-take");
            const w = @atomicLoad(u64, &page.ckpt, .seq_cst);
            if (conn.ckpt_real or fault.mutated("no-ckpt-skip") or @as(u32, @truncate(w)) != 0) {
                conn.stats.ckpt_fallbacks += 1;
                return false;
            }
            if (conn.headPastCut(member) and !fault.mutated("ckpt-past-cut")) {
                conn.stats.ckpt_past_cut += 1;
                return false;
            }
            conn.ckpt_skipped[member] = true;
            conn.ckpt_start[member] = @intCast(w >> 32);
            if (hooks and test_delay.ckpt_open_delay_us != 0) os.sleepUs(test_delay.ckpt_open_delay_us);
            test_delay.hitm("open-skip-m", member);
            return true;
        }
        if (!conn.ckpt_skipped[member]) return false;
        conn.ckpt_skipped[member] = false;
        test_delay.point("open-release");
        // Full barrier: the read mark SQLite stored during the open must be
        // visible before the counter is loaded (see ioShmLock). SQLite's
        // walTryBeginRead also issues one after setting the mark.
        if (conn.member_db[member]) |f| shmBarrier(f);
        const w = @atomicLoad(u64, &page.ckpt, .seq_cst);
        // The counter check and the head check below each keep a checkpoint
        // that started during the open from copying past the snapshot, so
        // no test catches the mutation `no-ckpt-validate` alone; torture
        // pairs it with `ckpt-past-cut`. A checkpointer reads the head it
        // copies up to (SQLite's walCheckpoint: mxSafeFrame starts at
        // hdr.mxFrame) only after it holds the checkpoint lock, and so after
        // it moved the counter. If it reads the head before the release
        // below, that head is at most the live head here, and the head
        // check finds that one still the cut: mxFrame only grows under the
        // same salts. If it reads the head later, it scans the read marks
        // after that and stops at this reader's, set before the release.
        if (@as(u32, @intCast(w >> 32)) != conn.ckpt_start[member]) {
            conn.stats.ckpt_races += 1;
            if (!fault.mutated("no-ckpt-validate")) conn.ckpt_race = true;
        }
        if (conn.headPastCut(member) and !fault.mutated("ckpt-past-cut") and !fault.mutated("ckpt-past-cut-late")) {
            conn.stats.ckpt_races += 1;
            conn.ckpt_race = true;
        }
        return true;
    }

    /// Whether m's live wal-index header is not the cut's any more, in
    /// salts or mxFrame. Also if it is not valid: it is being changed, or a
    /// dead commit left it. No system call.
    fn headPastCut(conn: *Conn, m: usize) bool {
        const f = conn.member_db[m] orelse return true;
        var live: [48]u8 = undefined;
        if (!(readHeaderCopies(f, &live) orelse return true)) return true;
        return !hdrSaltsEqual(&live, &conn.cut[m]) or hdrMx(&live) != hdrMx(&conn.cut[m]);
    }

    /// Test check, during a read: no checkpoint has recorded an intent to
    /// copy frames past a member's snapshot (`attemptedOf`). That is what
    /// SQLite's checkpoint lock guarantees for a snapshot open; afterwards
    /// the reader's read mark does.
    pub fn snapshotIntact(conn: *Conn) bool {
        if (!conn.snapshot_open) return true;
        for (0..max_members) |m| {
            if (!conn.has(m)) continue;
            const attempted = conn.attemptedOf(m) orelse continue;
            if (@atomicLoad(u32, attempted, .seq_cst) > conn.snapshot_mx[m]) return false;
        }
        return true;
    }

    // -- Transactions -------------------------------------------------------------

    fn resetTxn(conn: *Conn) void {
        conn.txn = .none;
        conn.joined = false;
        conn.member_op = 0;
        conn.member_pause = null;
        conn.marker_extra = 0;
        conn.stmt_occ = false;
        conn.txn_read = all_members;
        conn.restarts = false;
        conn.restart_r = 0;
        if (conn.wait_short) {
            conn.wait_short = false;
            _ = c.sqlite3_busy_timeout(conn.db, std.math.cast(c_int, conn.wait_ms) orelse std.math.maxInt(c_int));
        }
        conn.decl_r = 0;
        conn.decl_w = 0;
        conn.cut_win = 0;
        conn.marker_num = 0;
        conn.marker_mask = 0;
        conn.in_commit = false;
        conn.hook_w = 0;
        conn.hook_ro = 0;
        conn.hook_solo = false;
        conn.stacking = false;
        conn.share = false;
        conn.frame_seen = 0;
        conn.commit_frame = 0;
        conn.hook_marks = 0;
        conn.synced_any = false;
        conn.any_commit_frame = false;
        conn.snapshot_open = false;
    }

    /// Roll back a transaction a begin left open, release everything.
    fn abandonBegin(conn: *Conn) void {
        if (c.sqlite3_get_autocommit(conn.db) == 0 and c.sqlite3_exec(conn.db, "rollback", null, null, null) != c.SQLITE_OK) conn.forceRollback();
        conn.releaseAll();
        conn.resetTxn();
    }

    /// Whether the set's membership `generation` (read from the page) is
    /// newer than the one this handle's member set is for, so the begin
    /// must refresh it and restart (#315).
    fn membershipStale(conn: *const Conn, generation: u64) bool {
        if (fault.mutated("no-generation-restart")) return false;
        return generation != conn.generation;
    }

    // -- Live membership (#295, notes/cwal-live-membership.md) ---------------

    /// The set's members and membership generation on the page, read
    /// together.
    pub fn pageMembers(conn: *Conn) struct { present: u32, pending: u32, generation: u64 } {
        const p = conn.snap.?;
        while (true) {
            const s1 = conn.evenSeq();
            const present = @atomicLoad(u32, &p.present, .seq_cst);
            const pending = @atomicLoad(u32, &p.pending, .seq_cst);
            const generation = @atomicLoad(u64, &p.generation, .seq_cst);
            if (@atomicRmw(u64, &p.seq, .Add, 0, .seq_cst) == s1) return .{ .present = present, .pending = pending, .generation = generation };
        }
    }

    /// A standby's applied envelope as the page has it
    /// (`ReplShared.standby_applied_k`).
    pub fn standbyAppliedK(conn: *Conn) u64 {
        return @atomicLoad(u64, &conn.snap.?.repl.standby_applied_k, .seq_cst);
    }

    /// The members a set lists and its page has, at one cut (#644).
    pub const Members = struct { present: u32, pending: u32, generation: u64 };

    /// Outside any transaction: read the set's member list into `out` from a
    /// snapshot of main at a cut, and the page's members under the cut's
    /// `seq`. Read outside a cut, the list could be that of a commit whose
    /// writer died and that is then rolled back (#644), on a standby one of
    /// the applier's (#651). A standby reader's resolver also takes the
    /// applied envelope, which can be newer than the cut: if members changed
    /// between the two, so did the generation, and `refreshMembers` lists
    /// again. The applier's own list reads nothing of main's.
    pub fn listMembers(conn: *Conn, out: *Listing) Error!Members {
        const resolve = conn.resolver orelse return error.ProtocolViolation;
        const applier = conn.replica and conn.role == .writer;
        if (applier or fault.mutated("list-raw") or (conn.replica and fault.mutated("standby-list-raw"))) {
            const page = conn.pageMembers();
            try conn.resolveRetried(resolve, out);
            return .{ .present = page.present, .pending = page.pending, .generation = page.generation };
        }
        conn.cut_mask = 1;
        defer conn.cut_mask = std.math.maxInt(u32);
        try conn.beginLoop(.list, 0, 0, 0, "begin");
        errdefer conn.rollbackOpen();
        const page: Members = .{ .present = conn.cut_present, .pending = conn.cut_pending, .generation = conn.cut_generation };
        // The list's own tables, too, must be found through main's schema
        // at the cut. The other members' schemas load outside one here, so
        // `schemas_raw` stays set.
        if (conn.schemasStale()) try conn.dropSchemas();
        try conn.resolveRetried(resolve, out);
        try conn.exec("commit");
        return page;
    }

    /// Run the resolver; again if a read outside a cut failed (`Raw`).
    fn resolveRetried(conn: *Conn, resolve: Resolver, out: *Listing) Error!void {
        var raw: Raw = .{};
        while (true) {
            resolve(conn, out) catch |err| {
                if (!raw.again(conn, err)) return err;
                out.deinit();
                out.* = .{};
                continue;
            };
            return;
        }
    }

    /// The retry of a read outside a cut (#644): one that meets a rollback
    /// of a dead commit can fail, when it chose the commit's header and the
    /// rollback then cut its frames. Such a read is right the next time.
    /// Every error SQLite itself reports counts, at most `tries` times in
    /// about 60 ms; an error that stays is reported. A refusal of this
    /// module's is not retried, and SQLite has waited for a lock already.
    const Raw = struct {
        const tries = 6;
        tried: u6 = 0,

        fn again(raw: *Raw, conn: *Conn, err: Error) bool {
            if (err != error.Sqlite or raw.tried == tries or fault.mutated("raw-no-retry")) return false;
            switch (c.sqlite3_errcode(conn.db)) {
                c.SQLITE_BUSY, c.SQLITE_LOCKED, c.SQLITE_NOMEM => return false,
                else => {},
            }
            os.sleepUs(@as(u32, 1000) << @intCast(raw.tried));
            raw.tried += 1;
            conn.stats.raw_retries += 1;
            return true;
        }
    };

    fn rawExec(conn: *Conn, sql: [:0]const u8) Error!void {
        var raw: Raw = .{};
        while (true) return conn.exec(sql) catch |err| if (raw.again(conn, err)) continue else err;
    }

    fn rawIs(conn: *Conn, sql: [:0]const u8, want: []const u8) Error!bool {
        var raw: Raw = .{};
        while (true) return conn.queryIs(sql, want) catch |err| if (raw.again(conn, err)) continue else err;
    }

    fn rawU64(conn: *Conn, sql: [:0]const u8) Error!u64 {
        var raw: Raw = .{};
        while (true) return conn.queryU64(sql) catch |err| if (raw.again(conn, err)) continue else err;
    }

    /// A writer that is opening, under the gate: finish or roll back a
    /// commit on main whose writer died, or wait for a live one, so that the
    /// member list that follows is final: only a gate holder changes it.
    /// `Busy` if the busy timeout passes first.
    pub fn settleMain(conn: *Conn) Error!void {
        if (conn.mode != .cwal or conn.role != .writer or conn.replica or fault.mutated("reconcile-unresolved")) return;
        if (!conn.deathCheckNeeded(0, false)) return;
        try conn.acquireDeclared(1, 0);
        conn.releaseAll();
    }

    /// The open found every store main's rows list among the members: from
    /// now on a refresh that does not is an error.
    pub fn requireRows(conn: *Conn) void {
        conn.rows_required = true;
    }

    /// The members this handle routes to: attached and not pending.
    pub fn activeMembers(conn: *const Conn) u32 {
        return conn.present & ~conn.pending;
    }

    /// Bring this handle's member set up to the page's (section 4.2),
    /// outside any transaction: detach the members the set no longer lists,
    /// attach those it gained, and attach again a slot whose file or schema
    /// name changed (unbound and bound again in between). The resolver lists
    /// the stores main's SQL names (rows and a bind's pending key), at the
    /// cut the page's members are read at (`listMembers`); a slot is attached
    /// while the page has it and the listing names it, and is active once a
    /// row does. A row whose slot the page does not have is an error once
    /// the handle is open (`requireRows`). Without
    /// a resolver only the generation is adopted. Runs when the generation
    /// changed, or always with `force`; loops until it is stable.
    pub fn refreshMembers(conn: *Conn, force: bool) Error!void {
        forgetMissing();
        if (conn.mode != .cwal) return;
        if (conn.txn != .none or c.sqlite3_get_autocommit(conn.db) == 0) return error.ProtocolViolation;
        conn.releaseRetained();
        conn.claim_deadline = 0;
        var tries: u32 = 0;
        refresh: while (true) : (tries += 1) {
            const page = conn.pageMembers();
            if (page.generation == conn.generation and !force and tries == 0) return;
            if (fault.mutated("no-generation-restart")) return;
            if (conn.resolver == null) {
                conn.generation = page.generation;
                conn.pending = page.pending & conn.present;
                conn.stats.generation_restarts += 1;
                return;
            }
            var listing: Listing = .{};
            defer listing.deinit();
            const listed = try conn.listMembers(&listing);
            // Test point: the listing is made, nothing is attached yet.
            test_delay.hit("refresh-resolved");
            conn.left_alone = 0;
            const target = (listed.present & listing.mask()) | 1;
            // Rows whose slot the page does not have (#644): the store's data
            // would be looked for in main's own tables. The generation is not
            // adopted, so every later begin comes here too.
            const unslotted = listing.mask() & ~listing.pending & ~listed.present & ~@as(u32, 1);
            if (unslotted != 0 and conn.rows_required and !conn.replica and !fault.mutated("row-no-slot-ok")) {
                conn.log("main lists stores {x} that the set's page does not have", .{unslotted});
                conn.generation = std.math.maxInt(u64);
                return error.ProtocolViolation;
            }
            for (1..max_members) |s| {
                const b = slotBit(s);
                if (conn.present & b == 0) continue;
                const same = target & b != 0 and std.mem.eql(u8, conn.paths[s], listing.paths[s].?) and
                    std.mem.eql(u8, conn.schemas[s], listing.schemas[s].?);
                if (same) continue;
                // A prepared transaction that writes the slot is then one of
                // the store that has it now: a held store is not unbound.
                if (fault.mutated("unlisted-held-kept")) try conn.detachMember(s, .until_checkpoint) else try conn.detachUnheld(s, .until_checkpoint);
            }
            for (1..max_members) |s| {
                if (target & ~conn.present & slotBit(s) == 0) continue;
                const key = listing.pending & slotBit(s) != 0;
                var refused: Refused = .busy;
                conn.attachMember(s, listing.paths[s].?, listing.schemas[s].?, if (key) .{ .key = false } else .{ .row = .{ .binding = listing.bindings[s] } }, &refused) catch |err| {
                    // Nothing to undo in a dead bind's store that is gone.
                    if (key and err == error.Sqlite and missing.take() != null) {
                        conn.log("slot {d}: a dead bind's store is gone", .{s});
                        conn.left_alone |= slotBit(s);
                        continue;
                    }
                    if (key and err == error.MemberOwned) {
                        // Nothing shows whether it belongs to another set.
                        if (refused == .busy) return error.Busy;
                        conn.log("slot {d}: a dead bind's store belongs to another set now", .{s});
                        conn.left_alone |= slotBit(s);
                        continue;
                    }
                    // The set's members changed since the listing: a
                    // standby's apply may have removed the file (#594).
                    if (tries < 8 and conn.pageMembers().generation != listed.generation) {
                        _ = missing.take();
                        continue :refresh;
                    }
                    return err;
                };
            }
            // Test point: the stores are attached and their schemas read,
            // outside a cut.
            test_delay.hit("refresh-attached");
            if (conn.pageMembers().generation == listed.generation) {
                conn.generation = listed.generation;
                conn.pending = conn.present & (if (conn.replica or fault.mutated("route-by-page")) listed.pending else listing.pending);
                conn.stats.generation_restarts += 1;
                return;
            }
            if (tries >= 8) return error.Busy;
        }
    }

    /// Attach the store at `path` (resolved) as member `s` under `schema`,
    /// outside any transaction: its ownership (a claim from `claimMember`,
    /// or `acquireMember`), then SQLite, as `openSqlite` does for a member.
    fn attachMember(conn: *Conn, s: usize, path: [:0]const u8, schema: [:0]const u8, claim: Claim, refused: *Refused) Error!void {
        conn.attaching = true;
        defer conn.attaching = false;
        const b = slotBit(s);
        if (s == 0 or conn.present & b != 0) return error.ProtocolViolation;
        const id = fileId(path.ptr);
        // SQLite would only say that it cannot open it, and the claim would
        // leave its lock files where the store was.
        if (id == null and conn.missingMember(path, schema)) return error.Sqlite;
        for (0..max_members) |j| {
            if (!conn.has(j)) continue;
            if (std.mem.eql(u8, conn.paths[j], path)) return error.ProtocolViolation;
            if (id != null) if (fileId(conn.paths[j].ptr)) |other| if (other.same(id.?)) return error.ProtocolViolation;
        }
        var fd = conn.claimed_fd[s];
        conn.claimed_fd[s] = -1;
        if (fd < 0) {
            if (id != null and id.?.links > 1) return error.MemberOwned;
            const identity_text = try conn.identity();
            defer allocator.free(identity_text);
            fd = try conn.acquireMember(path, identity_text, if (conn.replica) .any else claim, refused);
        }
        const own_path = allocator.dupeSentinel(u8, path, 0) catch {
            os.close(fd);
            return error.Io;
        };
        const own_schema = allocator.dupeSentinel(u8, schema, 0) catch {
            allocator.free(own_path);
            os.close(fd);
            return error.Io;
        };
        // A member from here on: `present` first, so the gate treats its
        // files as this handle's (section 4.2).
        conn.paths[s] = own_path;
        conn.schemas[s] = own_schema;
        conn.own_fd[s] = fd;
        conn.member_id[s] = id;
        conn.present |= b;
        var attached = false;
        errdefer {
            if (attached) {
                var buf: [128]u8 = undefined;
                if (bufPrintZ(&buf, "detach {s}", .{schema})) |sql| conn.execInternal(sql) catch {} else |_| {}
            }
            conn.forgetMember(s, .release);
        }
        // The authorizer refuses ATTACH and these pragmas to the
        // application; this handle runs them itself.
        const was_internal = conn.internal;
        conn.internal = true;
        defer conn.internal = was_internal;
        var sql_buf: [1200]u8 = undefined;
        // Test point: the store's file was there, and SQLite has not opened it.
        test_delay.hit("attach-checked");
        conn.rawExec(bufPrintZ(&sql_buf, "attach 'file:{s}?cwal={d}&cwm={d}' as {s}", .{ path, conn.id, s, schema }) catch return error.Io) catch |err| {
            if (err == error.Sqlite) _ = conn.missingMember(path, schema);
            return err;
        };
        attached = true;
        try conn.rawExec(bufPrintZ(&sql_buf, "pragma {s}.synchronous={s}", .{ schema, conn.synchronous }) catch return error.Io);
        if (conn.cache_pages != 0) try conn.rawExec(bufPrintZ(&sql_buf, "pragma {s}.cache_size={d}", .{ schema, conn.cache_pages }) catch return error.Io);
        if (!try conn.rawIs(bufPrintZ(&sql_buf, "pragma {s}.journal_mode=wal", .{schema}) catch return error.Io, "wal")) {
            conn.log("member {d} is not in WAL mode", .{s});
            return error.ProtocolViolation;
        }
        // Its first read maps its wal-index; a rebuild it needs runs under
        // R[s] EX with a death check, as for any member (`gateWrite`).
        const markers = try conn.rawU64(bufPrintZ(&sql_buf, "select count(*) from {s}.sqlite_schema where type = 'table' and name = '" ++ marker_table ++ "'", .{schema}) catch return error.Io);
        if (markers == 0 and conn.require_markers and (claim != .key or fault.mutated("pending-needs-marker"))) return error.ProtocolViolation;
        if (conn.member_db[s] == null) return error.ProtocolViolation;
        try conn.pinMapped(s);
        conn.attach_serial[s] +%= 1;
        conn.stats.attaches += 1;
        conn.log("attached member {d} as {s}", .{ s, schema });
    }

    /// Whether the store at `path` has no file; then it is `missing`.
    fn missingMember(conn: *Conn, path: [:0]const u8, schema: []const u8) bool {
        if (os.exists(path) or fault.mutated("missing-store-attached")) return false;
        missing.set(path);
        missing_schema.set(if (conn.replica) "" else schema);
        return true;
    }

    /// Detach member `s`, outside any transaction, and keep or give up its
    /// ownership as `retain` says.
    pub fn detachMember(conn: *Conn, s: usize, retain: Retain) Error!void {
        if (s == 0 or !conn.has(s)) return error.ProtocolViolation;
        if (conn.txn != .none or c.sqlite3_get_autocommit(conn.db) == 0) return error.ProtocolViolation;
        // A slot a prepared transaction writes stays attached until it is
        // resolved (#407): its resolver applies the images there.
        if (conn.mode == .cwal and !fault.mutated("prep-remove-held-ok")) {
            for (conn.holdsNow()) |h| {
                if (h.state != 0 and h.wmask & slotBit(s) != 0) return error.Busy;
            }
        }
        return conn.detachUnheld(s, retain);
    }

    /// `detachMember` of a store that no prepared transaction writes, whatever
    /// the holds say of its slot (#932).
    fn detachUnheld(conn: *Conn, s: usize, retain: Retain) Error!void {
        for ([_]*?*c.sqlite3_stmt{ &conn.pin_stmts[s], &conn.marker_stmts[s] }) |stmt| {
            if (stmt.*) |st| _ = c.sqlite3_finalize(st);
            stmt.* = null;
        }
        var buf: [128]u8 = undefined;
        // Fails while a statement still reads the member: the caller
        // retries at a later begin.
        conn.execInternal(bufPrintZ(&buf, "detach {s}", .{conn.schemas[s]}) catch return error.Io) catch {
            conn.log("detach member {d} failed: {s}", .{ s, c.sqlite3_errmsg(conn.db) });
            return error.Busy;
        };
        conn.forgetMember(s, retain);
        conn.stats.detaches += 1;
        conn.log("detached member {d} retain={s}", .{ s, @tagName(retain) });
    }

    /// Drop member `s` from this handle's state once SQLite has let it go.
    fn forgetMember(conn: *Conn, s: usize, retain: Retain) void {
        const b = slotBit(s);
        conn.present &= ~b;
        conn.pending &= ~b;
        conn.member_db[s] = null;
        conn.shm_heads[s] = null;
        conn.rebuild &= ~b;
        conn.foreign[s] = null;
        conn.read_touched &= ~b;
        conn.schema_loads = std.math.maxInt(u64);
        conn.occ_fails[s] = 0;
        conn.ckpt_skipped[s] = false;
        if (retain != .release and !fault.mutated("own-release-early")) {
            conn.retainFd(s, conn.own_fd[s], retain);
        } else if (conn.own_fd[s] >= 0) {
            os.close(conn.own_fd[s]);
        }
        conn.own_fd[s] = -1;
        conn.member_id[s] = null;
        allocator.free(conn.paths[s]);
        allocator.free(conn.schemas[s]);
        conn.schemas[s] = schema_names[s];
    }

    /// Keep `fd`, the ownership of a store no longer attached at slot `s`,
    /// as `retain` says (section 4.7). Main's current commit is the one that
    /// stopped listing the store, so the caller runs this after that commit.
    fn retainFd(conn: *Conn, s: usize, fd: c_int, retain: Retain) void {
        if (fd < 0) return;
        var kept: Retained = .{ .fd = fd, .slot = @intCast(s) };
        if (retain == .until_checkpoint) {
            if (conn.member_db[0]) |f| kept.known = readHeaderCopies(f, &kept.hdr) orelse false;
        }
        conn.retained.append(allocator, kept) catch @panic("oom");
        conn.releaseRetained();
    }

    /// Whether main's database file holds every commit up to `r.hdr`: its
    /// WAL has been backfilled past that header's last frame (nBackfill,
    /// set only after the database file's sync), or restarted since, which
    /// needs every frame backfilled.
    fn retainedReleasable(conn: *Conn, r: *const Retained) bool {
        if (!r.known) return false;
        const f = conn.member_db[0] orelse return false;
        var live: [48]u8 = undefined;
        if (!(readHeaderCopies(f, &live) orelse false)) return false;
        if (!hdrSaltsEqual(&live, &r.hdr)) return true;
        const shm: [*]u8 = @ptrCast(f.shm0 orelse return false);
        const backfill = @atomicLoad(u32, @as(*u32, @ptrCast(@alignCast(shm + 96))), .seq_cst);
        return backfill >= hdrMx(&r.hdr);
    }

    /// A point of main's WAL at which its database file holds, synced, every
    /// commit (`mainSettled`).
    pub const Settled = struct { salts: [8]u8, mx: u32 };

    /// Main's live WAL if a checkpoint has copied all of it and synced the
    /// database file (nBackfill, set only after that sync), else null. Equal
    /// values before and after a read of the file mean that nothing wrote
    /// the file in between and that a power loss keeps what was read: a new
    /// commit moves mxFrame or the salts, and without one no checkpoint has
    /// anything to copy.
    pub fn mainSettled(conn: *Conn) ?Settled {
        const f = conn.member_db[0] orelse return null;
        const live = liveOf(f) orelse return null;
        const shm: [*]u8 = @ptrCast(f.shm0 orelse return null);
        const backfill = @atomicLoad(u32, @as(*u32, @ptrCast(@alignCast(shm + 96))), .seq_cst);
        if (backfill < live.mx) return null;
        return .{ .salts = live.salts, .mx = live.mx };
    }

    /// Give up each retained ownership main's database file no longer
    /// needs.
    pub fn releaseRetained(conn: *Conn) void {
        var i: usize = 0;
        while (i < conn.retained.items.len) {
            const r = &conn.retained.items[i];
            if (!conn.retainedReleasable(r)) {
                i += 1;
                continue;
            }
            os.close(r.fd);
            conn.log("released retained member {d}", .{r.slot});
            _ = conn.retained.swapRemove(i);
        }
    }

    /// Slots whose former stores this handle still retains.
    pub fn retainedMask(conn: *const Conn) u32 {
        var mask: u32 = 0;
        for (conn.retained.items) |r| mask |= slotBit(r.slot);
        return mask;
    }

    /// Before the first claim of a bind: its busy timeout starts.
    pub fn startClaims(conn: *Conn) void {
        conn.claim_deadline = monotonicNs() + conn.wait_ms * std.time.ns_per_ms;
    }

    /// Whether the busy timeout of the bind's claims is over.
    pub fn claimsOver(conn: *const Conn) bool {
        return monotonicNs() >= conn.claim_deadline;
    }

    pub const Claimed = enum {
        yes,
        /// Not claimed, and no other handle saw a claim: the record names
        /// another database that exists, and that may still list the store.
        others,
        /// Not claimed: another handle claims the store at the moment.
        busy,
    };

    /// Claim the store file at `path` for slot `s` before it is a member
    /// (bind step 5): `MemberOwned` if another set owns it, `Busy` if another
    /// bind holds it until the busy timeout ends (`startClaims`),
    /// `ProtocolViolation` if it is already a member of this set. Its record
    /// stays as it was until `recordClaim`, so a refused bind changes
    /// nothing. Attaching slot `s` keeps the claim. `not_listed` is the
    /// database that the record names if the caller found that it does not
    /// list the store, and keeps it so: then this does not wait, but answers
    /// `busy`.
    pub fn claimMember(conn: *Conn, s: usize, path: []const u8, not_listed: ?[]const u8) Error!Claimed {
        if (s == 0 or s >= max_members or conn.has(s) or conn.claimed_fd[s] >= 0) return error.ProtocolViolation;
        const full = try fullPath(path);
        defer allocator.free(full);
        const id = fileId(full.ptr);
        for (0..max_members) |j| {
            if (!conn.has(j)) continue;
            if (std.mem.eql(u8, conn.paths[j], full)) return error.ProtocolViolation;
            if (id != null) if (fileId(conn.paths[j].ptr)) |other| if (other.same(id.?)) return error.ProtocolViolation;
        }
        if (id != null and id.?.links > 1) return error.MemberOwned;
        const identity_text = try conn.identity();
        defer allocator.free(identity_text);
        var refused: Refused = .busy;
        conn.claimed_fd[s] = (if (not_listed == null) conn.acquireMember(full, identity_text, .bind, &refused) else conn.acquireMemberOnce(full, identity_text, .bind, not_listed, &refused)) catch |err| {
            if (err != error.MemberOwned) return err;
            if (refused == .recorded) return .others;
            return if (not_listed != null and refused == .claiming) .busy else err;
        };
        return .yes;
    }

    /// Give up a claim of slot `s` that was never attached, as `retain`
    /// says (section 4.6).
    pub fn releaseClaim(conn: *Conn, s: usize, retain: Retain) void {
        const fd = conn.claimed_fd[s];
        conn.claimed_fd[s] = -1;
        if (fd < 0) return;
        if (retain != .release) conn.retainFd(s, fd, retain) else os.close(fd);
    }

    /// FULL-checkpoint main until its database file holds its whole WAL,
    /// polling up to the busy timeout. False if it could not (a reader
    /// pins an older snapshot, or another checkpoint holds R[main]).
    pub fn checkpointMainFull(conn: *Conn) Error!bool {
        return conn.checkpointPolled(0, c.SQLITE_CHECKPOINT_FULL);
    }

    /// Checkpoint member m in `mode` (FULL or TRUNCATE) until its database
    /// file holds its whole WAL, polling up to the busy timeout. Each
    /// attempt holds R[m] EX and does not wait in SQLite's busy handler: a
    /// reader that pins an older snapshot of m can be an optimistic writer
    /// waiting for R[m] EX at its first write, and only ends its read once
    /// it gets R[m] (it commits, or fails with `Conflict`). So R[m] is
    /// released between attempts (#295).
    pub fn checkpointPolled(conn: *Conn, m: usize, mode: c_int) Error!bool {
        const deadline = monotonicNs() + conn.wait_ms * std.time.ns_per_ms;
        _ = c.sqlite3_busy_timeout(conn.db, 0);
        defer _ = c.sqlite3_busy_timeout(conn.db, std.math.cast(c_int, conn.wait_ms) orelse std.math.maxInt(c_int));
        while (true) {
            const done = try conn.checkpointAttempt(m, mode);
            if (done.ran and done.log_frames == done.checkpointed_frames) return true;
            if (monotonicNs() > deadline) return false;
            os.sleepUs(500 + conn.nextRandom() % 1000);
        }
    }

    /// Take the open/close gate exclusively for a membership change,
    /// polling up to the busy timeout (`Busy`). Opens and closes wait
    /// meanwhile; open handles keep reading and writing. A handle that holds
    /// the set alone waits without end: no gate holder waits for it (#791),
    /// and it must not stop halfway because an open looked at the set.
    pub fn lockGate(conn: *Conn) Error!void {
        if (conn.mode != .cwal or conn.gate_held) return error.ProtocolViolation;
        const deadline = monotonicNs() + conn.wait_ms * std.time.ns_per_ms;
        const alone = (conn.alone_held or conn.keeps_alive) and !fault.mutated("alone-gate-times-out");
        while (true) {
            os.lockFile(conn.gate_fd, .exclusive, .no_wait) catch |err| {
                if (err != error.Busy) return error.Io;
                if (!alone and monotonicNs() > deadline) return error.Busy;
                os.sleepUs(1000);
                continue;
            };
            break;
        }
        conn.gate_held = true;
        // `opened_alone` with the gate lets SQLite take an EXCLUSIVE lock
        // (ioLock), which only an open or a close may.
        conn.gate_saved_alone = conn.opened_alone;
        conn.opened_alone = false;
    }

    pub fn unlockGate(conn: *Conn) void {
        if (!conn.gate_held) return;
        conn.opened_alone = conn.gate_saved_alone;
        conn.releaseGate();
    }

    /// Gate holder: add slots to the page's members, take slots out, and
    /// bump the generation, in one page update. A bind grows the set before
    /// its activation (step 7); an undo or the opener's reconcile shrinks it
    /// (sections 4.6, 4.8).
    pub const MemberChange = struct {
        /// Slots added to `present` as pending (a bind's grow).
        grow: u32 = 0,
        /// Slots taken out of `present` (an undo, a stale slot).
        remove: u32 = 0,
        /// Pending slots made active (a candidate whose row exists).
        activate: u32 = 0,
    };

    pub fn changeMembers(conn: *Conn, change: MemberChange) void {
        const p = conn.snap.?;
        conn.pageLock();
        _ = conn.pageBegin();
        _ = @atomicRmw(u32, &p.present, .Or, change.grow, .seq_cst);
        _ = @atomicRmw(u32, &p.pending, .Or, change.grow, .seq_cst);
        _ = @atomicRmw(u32, &p.pending, .And, ~(change.remove | change.activate), .seq_cst);
        _ = @atomicRmw(u32, &p.present, .And, ~change.remove, .seq_cst);
        _ = @atomicRmw(u64, &p.generation, .Add, 1, .seq_cst);
        conn.pageCommit(false);
        conn.pageUnlock();
        conn.log("members changed: grow {x} remove {x} activate {x}", .{ change.grow, change.remove, change.activate });
    }

    /// Test-only: change the membership generation in a page update, as a
    /// membership change does when its commit becomes visible.
    pub fn testingBumpGeneration(conn: *Conn) void {
        conn.changeMembers(.{});
    }

    fn inCut(conn: *const Conn, m: usize) bool {
        return conn.has(m) and conn.cut_mask & slotBit(m) != 0;
    }

    /// Copy the cut, all under one unchanged `seq`: each member's `ver`,
    /// and, if `full` or some window is open, its header: the saved one if
    /// its window is open, its live one otherwise. Returns whether the cut
    /// has headers (the read must open snapshots).
    fn takeCut(conn: *Conn, full: bool) Error!bool {
        const p = conn.snap.?;
        while (true) {
            const s1 = conn.evenSeq();
            const d: *volatile Data = &p.data[@atomicLoad(u64, &p.cur, .seq_cst) & 1];
            const win = d.win;
            conn.cut_win = win;
            conn.cut_fence = d.fence;
            conn.cut_schema = d.schema_gen;
            conn.cut_generation = @atomicLoad(u64, &p.generation, .seq_cst);
            conn.cut_present = @atomicLoad(u32, &p.present, .seq_cst);
            conn.cut_pending = @atomicLoad(u32, &p.pending, .seq_cst);
            for (0..max_members) |m| {
                if (conn.has(m)) conn.cut_ver[m] = d.ver[m];
            }
            const headers = full or win != 0;
            conn.cut_solo = 0;
            conn.cut_foreign = 0;
            if (headers) {
                for (0..max_members) |m| {
                    if (!conn.inCut(m)) continue;
                    const held = (conn.r_ex | conn.r_sh) & slotBit(m) != 0;
                    if (win & slotBit(m) != 0 and !fault.mutated("no-window-cut")) {
                        for (&conn.cut[m], 0..) |*byte, i| byte.* = d.hdr[m][i];
                        var live: [48]u8 = undefined;
                        try conn.liveHeader(m, &live, held);
                        // After `liveHeader`, which may be what maps m.
                        if (conn.foreign[m]) |x| if (std.mem.eql(u8, &x, &conn.cut[m])) {
                            conn.cut_foreign |= slotBit(m);
                        };
                        if (publishedSince(&live, &conn.cut[m]) and d.fence & slotBit(m) == 0) {
                            for (0..max_writers) |w| {
                                const e = &d.commit[w];
                                if (e.active != 0 and e.wmask == slotBit(m) and e.op & (prep_flag | shared_flag) == 0) conn.cut_solo |= slotBit(m);
                            }
                        }
                        const other = !hdrSaltsEqual(&live, &conn.cut[m]);
                        if (hdrMx(&live) == 0 and (other or hdrMx(&conn.cut[m]) == 0) and !fault.mutated("empty-cut-edited")) {
                            // Nothing is published in the WAL: the state
                            // before the commit is the database file alone,
                            // which the live header stands for. It can be
                            // one SQLite rebuilt from an emptied WAL, which
                            // has nothing of the saved one (#416), or from
                            // the frames of a prepare, which has other
                            // fields (#555).
                            conn.cut[m] = live;
                        } else if (other) {
                            // The window's commit restarted the WAL (only
                            // after a full checkpoint): the state before it
                            // is the database file alone. Seal the edited
                            // header: with a stale checksum it differs from
                            // the live one while that WAL is still empty,
                            // and SQLite's snapshot open then reads with
                            // read lock 0, which its assertions forbid.
                            std.mem.writeInt(u32, conn.cut[m][16..20], 0, native_endian);
                            @memcpy(conn.cut[m][32..40], live[32..40]);
                            hdrSeal(&conn.cut[m]);
                        }
                    } else {
                        try conn.liveHeader(m, &conn.cut[m], held);
                    }
                    test_delay.hitm("cut-m", m);
                }
            }
            if (full) for (&conn.cut_holds, 0..) |*h, i| {
                h.* = d.holds[i];
            };
            if (@atomicRmw(u64, &p.seq, .Add, 0, .seq_cst) == s1) {
                conn.cut_seq = s1;
                return headers;
            }
            conn.stats.seq_retries += 1;
        }
    }

    /// `takeCut`, without the state before a commit that is durable and whose
    /// writer died before it closed its window: one that writes a single
    /// member is finished, not rolled back, so a read that began after its
    /// publication must see it (#416). The death check finishes it, under
    /// R[m] SH, and the cut is taken again. One that was to share its sync
    /// (#953) is not durable.
    ///
    /// A live writer holds R[m] from before its entry until after its window
    /// closes. A query shows that without taking anything, so its commit is
    /// left alone and the cut kept. If R[m] is free, `seq` must still be the
    /// cut's: the entry is then the one the cut saw, so its writer is gone.
    /// If `seq` moved, the entry can be a new commit's: only a new cut can
    /// tell. Nothing here waits for R[m], and a cut without such a commit
    /// costs no system call.
    fn settledCut(conn: *Conn, full: bool) Error!bool {
        cut: while (true) {
            const headers = try conn.takeCut(full);
            // A standby's dead commit is fenced instead (`deathCheck`).
            if (conn.replica or fault.mutated("solo-cut-unsettled")) return headers;
            // The death check has run for the members this handle holds.
            var left = conn.cut_solo & ~(conn.r_ex | conn.r_sh);
            while (left != 0) : (left &= left - 1) {
                const m = lowestSlot(left);
                test_delay.hitm("solo-cut-m", m);
                conn.stats.solo_queries += 1;
                if (ofd.heldElsewhere(conn.lock_fd, rByte(m))) continue;
                if (@atomicLoad(u64, &conn.snap.?.seq, .seq_cst) != conn.cut_seq and !fault.mutated("solo-cut-no-recheck")) continue :cut;
                conn.acquireR(m, false, false) catch |err| switch (err) {
                    // Another handle took R[m]: its death check finishes the
                    // commit.
                    error.Busy => continue,
                    else => return err,
                };
                conn.dropR(m);
                continue :cut;
            }
            return headers;
        }
    }

    /// Start the read transaction on every member, in order. The statement
    /// reads no row: its schema check (OP_Transaction) starts the read,
    /// which scanning the schema table only made slower (#303). It is the
    /// protocol's statement, not the caller's: the caller's authorizer
    /// does not see it.
    fn pinMembers(conn: *Conn, gap_us: u32) Error!void {
        const was_internal = conn.internal;
        conn.internal = true;
        defer conn.internal = was_internal;
        for (0..max_members) |i| {
            if (!conn.inCut(i)) continue;
            if (i != 0 and gap_us != 0) os.sleepUs(gap_us);
            var buf: [96]u8 = undefined;
            conn.stats.pins += 1;
            const sql = bufPrintZ(&buf, "select 1 from {s}.sqlite_schema limit 0", .{conn.schemas[i]}) catch return error.Io;
            try conn.stepCached(&conn.pin_stmts[i], sql, null);
            test_delay.hitm("pin-m", i);
        }
    }

    /// Inside a transaction that has the members at the versions `cut_ver`:
    /// compare each schema SQLite has with the file's, where the file changed
    /// since the last time. SQLite itself compares only those of the
    /// databases a statement uses, so it misses a new table of main that
    /// takes a name from a store (#824). `header` is `onlyHeader` if no
    /// commit can have ended since the transaction got its version of the
    /// file; null makes the next check pin a set's only member again.
    fn checkSchemas(conn: *Conn, header: ?[48]u8) Error!void {
        if (fault.mutated("schema-unchecked")) return;
        const moved = conn.schemasMoved();
        if (moved != 0) {
            const all = conn.cut_mask;
            conn.cut_mask &= moved;
            defer conn.cut_mask = all;
            try conn.pinMembers(0);
        }
        conn.schemasChecked(header);
    }

    /// The members that changed since `schemasChecked`.
    fn schemasMoved(conn: *Conn) u32 {
        if (conn.schemas_at) |at| {
            if (at.gen == conn.cut_schema and at.generation == conn.generation and !conn.views_old) return 0;
        }
        var moved: u32 = 0;
        for (0..max_members) |m| {
            if (conn.has(m) and (conn.schema_ver[m] != conn.cut_ver[m] or conn.cut_ver[m] == unknown_view)) moved |= slotBit(m);
        }
        if (conn.onlyHeader()) |header| if (!std.mem.eql(u8, &header, &conn.schema_hdr)) {
            moved |= conn.present;
        };
        if (moved == 0) conn.noteSchemas();
        return moved;
    }

    /// SQLite has the schema of each member in the cut as it is there.
    fn noteSchemas(conn: *Conn) void {
        const old = conn.views_old and !fault.mutated("old-schemas-noted");
        const every = conn.cut_mask & conn.present == conn.present or fault.mutated("some-schemas-noted");
        if (old) conn.schemas_at = null;
        if (old or !every or @popCount(conn.present) == 1) return;
        conn.schemas_at = .{ .gen = conn.cut_schema, .generation = conn.generation };
    }

    /// The live header of a set's only member.
    fn onlyHeader(conn: *Conn) ?[48]u8 {
        if (@popCount(conn.present) != 1) return null;
        return conn.firstHeader(lowestSlot(conn.present));
    }

    /// The pins compared the schemas of the members in the cut, `header` of
    /// a set's only one read before them.
    fn schemasChecked(conn: *Conn, header: ?[48]u8) void {
        for (0..max_members) |m| {
            if (conn.inCut(m)) conn.schema_ver[m] = conn.cut_ver[m];
        }
        conn.schema_hdr = header orelse @splat(0);
        conn.noteSchemas();
        const loads = zova_schema_loads(conn.db.?);
        if (loads == conn.schema_loads) return;
        conn.schema_loads = loads;
        conn.stats.schema_moves += 1;
        if (!fault.mutated("statements-unexpired")) zova_expire_statements(conn.db.?);
    }

    /// Member m's schema is about to change without SQLite noticing: the next
    /// transaction compares it again.
    fn forgetSchema(conn: *Conn, m: usize) void {
        if (fault.mutated("images-keep-schema")) return;
        conn.schema_ver[m] = unknown_view;
        conn.schema_hdr = @splat(0);
        conn.schemas_at = null;
    }

    /// SQLite helpers (`zova_sqlite.c`).
    extern fn zova_schema_loads(db: *c.sqlite3) u64;
    extern fn zova_expire_statements(db: *c.sqlite3) void;

    /// Open a snapshot at the cut on every member. error.Retry: a snapshot
    /// could not open there, or a checkpoint raced the opens.
    fn openSnapshots(conn: *Conn, gap_us: u32) Error!void {
        conn.opening = true;
        conn.ckpt_real = conn.ckpt_race and !fault.mutated("ckpt-race-skips");
        conn.ckpt_race = false;
        conn.failed_open = null;
        defer {
            conn.opening = false;
            conn.ckpt_skipped = @splat(false);
        }
        for (0..max_members) |m| {
            if (!conn.inCut(m)) continue;
            if (m != 0 and gap_us != 0) os.sleepUs(gap_us);
            conn.refused = .none;
            var snapshot: c.sqlite3_snapshot = .{ .hidden = conn.cut[m] };
            const rc = c.sqlite3_snapshot_open(conn.db, conn.schemas[m].ptr, &snapshot);
            if (rc != c.SQLITE_OK) {
                conn.log("snapshot_open member {d} rc={d}", .{ m, rc });
                if (conn.refused == .rebuild) return error.Rebuild;
                if (conn.cut_win & slotBit(m) != 0) if (conn.attemptedOf(m)) |a| {
                    if (@atomicLoad(u32, a, .seq_cst) > hdrMx(&conn.cut[m])) conn.failed_open = @intCast(m);
                };
                conn.stats.snapshot_retries += 1;
                return error.Retry;
            }
            // SQLite compared the cut with nBackfillAttempted, which a
            // rebuild that died may not have written.
            if (conn.cut_win & slotBit(m) != 0 and !fault.mutated("unfinished-rebuild-read")) {
                const first = conn.firstHeader(m) orelse return error.ProtocolViolation;
                if (!attemptedKnown(&first, hdrMx(&conn.cut[m])) or conn.cut_foreign & slotBit(m) != 0) {
                    // `foreign`: whether the dead commit's pages reached the
                    // database file is not known.
                    conn.log("snapshot member {d}: the dead commit's frames may have been copied", .{m});
                    conn.failed_open = @intCast(m);
                    conn.stats.snapshot_retries += 1;
                    return error.Retry;
                }
            }
        }
        if (conn.ckpt_race) return error.Retry;
        for (0..max_members) |m| {
            if (conn.inCut(m)) conn.snapshot_mx[m] = hdrMx(&conn.cut[m]);
        }
        conn.snapshot_open = true;
    }

    /// After a failed snapshot open on a member with an open window: if the
    /// window's commit is dead, make its saved header readable again, so a
    /// read does not wait for the next writer to recover the fence (#416).
    ///
    /// A writer that died between its two header copies leaves the
    /// wal-index to SQLite's rebuild, which takes the dead commit's frames
    /// as committed and sets `nBackfillAttempted` to the last of them. Every
    /// cut still uses the header the window saved, which is older, and
    /// SQLite refuses a snapshot older than `nBackfillAttempted`.
    ///
    /// The death check finishes or discards a dead single-member commit. A
    /// fenced one stays fenced, as after a rebuild (N2), and only
    /// `nBackfillAttempted` is put right, as it is beside commits that wait
    /// for a shared sync (#953). Waits for nothing: a live commit, or a
    /// recovery that runs now, holds R[m]. Returns whether an open can
    /// succeed now. Any handle may do this, a reader included.
    fn healFailedOpen(conn: *Conn) bool {
        const m = conn.failed_open orelse return false;
        conn.failed_open = null;
        if (fault.mutated("no-attempted-heal")) return false;
        // Its reservation admits no fence.
        if ((conn.r_ex | conn.r_sh) & slotBit(m) != 0) return false;
        // As for a rebuild, a prepared transaction's hold does not matter:
        // nothing is written to the member.
        const exempt_was = conn.hold_exempt;
        conn.hold_exempt = true;
        defer conn.hold_exempt = exempt_was;
        const settled = conn.stats.finished_dead + conn.stats.discarded_dead;
        conn.rebuilding = true;
        defer conn.rebuilding = false;
        if (conn.acquireR(m, true, false)) {
            defer conn.dropR(m);
            if (conn.group(m).state == .waits) {
                conn.pageLock();
                const durable = conn.view().hdr[m];
                conn.pageUnlock();
                return conn.lowerAttempted(m, &durable);
            }
            return conn.stats.finished_dead + conn.stats.discarded_dead != settled;
        } else |err| if ((err != error.Fenced and err != error.Rebuild) or !conn.tryR(m, true)) return false;
        defer ofd.unlock(conn.lock_fd, rByte(m));
        conn.pageLock();
        const v = conn.view();
        const torn = v.win & v.fence & slotBit(m) != 0;
        const saved = v.hdr[m];
        conn.pageUnlock();
        return (torn or conn.group(m).state == .waits) and conn.lowerAttempted(m, &saved);
    }

    /// A torn commit's window on m saved `saved`: if a wal-index rebuild set
    /// `nBackfillAttempted` past it, lower it to the saved end (0 if the
    /// commit restarted the WAL). The caller holds R[m] EX and has seen the
    /// fence. Returns whether a snapshot at `saved` can open.
    ///
    /// No checkpoint runs now, and no rebuild: this holds SQLite's
    /// checkpoint lock exclusively, which both hold from before they choose
    /// the value until after they wrote it. A snapshot open that skipped
    /// that lock (`ckptLockShared`) only checks that no checkpoint raised
    /// the value meanwhile; it may see either value here.
    fn lowerAttempted(conn: *Conn, m: usize, saved: *const [48]u8) bool {
        const f = conn.member_db[m] orelse return false;
        if (!ckptLock(f)) return false;
        defer ckptUnlock(f);
        var live: [48]u8 = undefined;
        if (!(readHeaderCopies(f, &live) orelse false)) return false;
        const end = if (hdrSaltsEqual(&live, saved)) hdrMx(saved) else 0;
        // A commit from outside the protocol may have replaced the pages a
        // checkpoint copied before it, so comparing copies says nothing.
        if (conn.foreign[m]) |x| if (std.mem.eql(u8, &x, saved)) return false;
        if (!(conn.undoAttempted(m, end, if (end == 0) wal_header_size else frameEnd(saved)) catch false)) return false;
        return attemptedKnown(&live, end) or conn.vouchRebuilt(m);
    }

    /// Record that m's nBackfillAttempted was checked since SQLite rebuilt
    /// the wal-index: set the change counter of the live header, 0 after a
    /// rebuild, to 1 (`attemptedKnown`). The caller holds R[m] EX and
    /// SQLite's checkpoint lock, or the locks of the rebuild. A death
    /// between the copies makes the next user rebuild, unchecked again.
    /// For a connection that has the old header this is a commit that
    /// changed nothing: it drops its page cache and reads again.
    fn vouchRebuilt(conn: *Conn, m: usize) bool {
        if (fault.mutated("rebuild-no-vouch")) return true;
        const f = conn.walWriteLock(m, 0) catch return false;
        var h: [48]u8 = undefined;
        if (!(readHeaderCopies(f, &h) orelse false)) return false;
        std.mem.writeInt(u32, h[8..12], 1, native_endian);
        hdrSeal(&h);
        const shm = shmOf(f) orelse return false;
        for (h, 0..) |byte, k| shm[48 + k] = byte;
        shmBarrier(f);
        for (h, 0..) |byte, k| shm[k] = byte;
        shmBarrier(f);
        return true;
    }

    /// The first copy of m's wal-index header; null before it is mapped.
    fn firstHeader(conn: *Conn, m: usize) ?[48]u8 {
        const shm = shmOf(conn.member_db[m] orelse return null) orelse return null;
        var h: [48]u8 = undefined;
        for (&h, 0..) |*byte, i| byte.* = shm[i];
        return h;
    }

    /// Before m goes back to frame `end` (WAL offset `start`) of a torn
    /// commit's WAL: whether the database file still has every page that
    /// needs it there. If so, the wal-index's checkpoint info says so too:
    /// nBackfillAttempted is `end`, and nBackfill 0 if a checkpoint copied
    /// anything past it. The caller holds R[m] EX and SQLite's checkpoint
    /// lock, exclusively.
    ///
    /// None of the set's handles copied a frame of the torn commit: they
    /// checkpoint under R[m] EX, which the commit held until it died, and
    /// then not before the fence is gone (`checkpointAttempt`, `takeAlone`,
    /// `close`). A connection outside the protocol may have, with a passive
    /// checkpoint:
    /// - SQLite sets nBackfillAttempted before the first copy. At or below
    ///   `end`, none was made. A wal-index rebuild raises it too, but one
    ///   that died first leaves a value that says nothing: then every frame
    ///   the header counts is compared (`attemptedKnown`).
    /// - A checkpoint that finished set nBackfill past `end`.
    /// - One that died before is found by its copies
    ///   (`tornPageCheckpointed`), and by the database file if it cut the
    ///   file to the torn commit's size (`keptPagesCut`). Copies of pages
    ///   with an earlier frame are harmless as long as every reader reads
    ///   the WAL from its start, hence nBackfill 0: SQLite skips the frames
    ///   up to it.
    fn undoAttempted(conn: *Conn, m: usize, end: u32, start: i64) Error!bool {
        const attempted = conn.attemptedOf(m) orelse return false;
        const value = @atomicLoad(u32, attempted, .seq_cst);
        const backfill: *u32 = @ptrFromInt(@intFromPtr(attempted) - 128 + 96);
        if (@atomicLoad(u32, backfill, .seq_cst) > end and !fault.mutated("fence-no-backfill-check")) return false;
        var last = value;
        const first = conn.firstHeader(m) orelse return false;
        if (!attemptedKnown(&first, end) and !fault.mutated("unfinished-rebuild-trusted")) {
            // One copy is whole, whoever died writing the other.
            const shm = shmOf(conn.member_db[m].?) orelse return false;
            var second: [48]u8 = undefined;
            for (&second, 0..) |*byte, i| byte.* = shm[48 + i];
            const whole = if (hdrValid(&first, &first)) &first else &second;
            if (!hdrValid(whole, whole)) return false;
            last = @max(value, hdrMx(whole));
        }
        if (last <= end) return true;
        if (!fault.mutated("attempted-unchecked") and try conn.tornFramesCopied(m, start, last)) {
            conn.log("member {d}: a torn commit's frames were copied, nBackfillAttempted stays {d}", .{ m, value });
            return false;
        }
        test_delay.hitm("attempted-m", m);
        // First: a death between the two must not leave a value that says
        // nothing was copied.
        if (!fault.mutated("fence-keep-backfill")) @atomicStore(u32, backfill, 0, .seq_cst);
        if (value > end and !fault.mutated("no-attempted-rollback")) @atomicStore(u32, attempted, end, .seq_cst);
        conn.log("member {d}: nBackfillAttempted {d} -> {d}", .{ m, value, end });
        return true;
    }

    /// SQLite holds the locks of a wal-index rebuild of m and has written
    /// nothing yet.
    fn rebuildStarts(conn: *Conn, m: usize) void {
        conn.rebuild_start = null;
        const attempted = conn.attemptedOf(m) orelse return;
        const shm = shmOf(conn.member_db[m].?) orelse return;
        var hdr: [48]u8 = undefined;
        for (&hdr, 0..) |*byte, i| byte.* = shm[i];
        if (m == 0 and std.mem.allEqual(u8, &hdr, 0)) conn.main_index_new = true;
        conn.rebuild_start = .{ .hdr = hdr, .attempted = @atomicLoad(u32, attempted, .seq_cst) };
    }

    /// SQLite rebuilt m's wal-index and still holds its locks, the write and
    /// the checkpoint lock among them. It set nBackfillAttempted to the last
    /// frame, since it does not trust the value it found. In the window of a
    /// dead commit that value can be trusted if the first header copy was
    /// still the one from before the commit published: the window's saved
    /// header, or the empty one the commit wrote when it restarted the WAL.
    /// Whatever could have reset the value replaced that copy first: a
    /// rebuild writes a header that counts the dead commit's frames, and an
    /// index made anew is all zeros (`walIndexRecover`, `walRestartHdr`,
    /// `unixLockSharedMemory` in sqlite3.c). At or below the end in that
    /// copy, it says that no checkpoint copied the commit. The header then
    /// records that (`vouchRebuilt`).
    ///
    /// Not for a single-member commit, which is finished, not rolled back:
    /// the raised value makes the next read do it (`healFailedOpen`).
    fn rebuilt(conn: *Conn, m: usize) void {
        const start = conn.rebuild_start orelse return;
        conn.rebuild_start = null;
        if (fault.mutated("rebuild-forgets")) return;
        var d: Data = undefined;
        _ = conn.readPage(&d);
        if (d.win & slotBit(m) == 0) return;
        for (d.commit) |e| if (e.active != 0 and e.wmask == slotBit(m) and !fault.mutated("rebuild-keeps-solo")) return;
        const f = conn.member_db[m] orelse return;
        var live: [48]u8 = undefined;
        if (!(readHeaderCopies(f, &live) orelse false)) return;
        const before_commit = hdrValid(&start.hdr, &start.hdr) and hdrSaltsEqual(&start.hdr, &live) and
            (std.mem.eql(u8, &start.hdr, &d.hdr[m]) or (hdrMx(&start.hdr) == 0 and !hdrSaltsEqual(&start.hdr, &d.hdr[m])));
        if (!before_commit and !fault.mutated("rebuild-any-index")) return;
        const end = if (before_commit) hdrMx(&start.hdr) else if (hdrSaltsEqual(&live, &d.hdr[m])) hdrMx(&d.hdr[m]) else 0;
        const attempted = conn.attemptedOf(m) orelse return;
        if (start.attempted > end or @atomicLoad(u32, attempted, .seq_cst) <= end) return;
        test_delay.hitm("rebuild-kept-m", m);
        @atomicStore(u32, attempted, end, .seq_cst);
        _ = conn.vouchRebuilt(m);
    }

    /// Whether a checkpoint of m's WAL up to frame `last` copied a page of
    /// the torn commit (the frames from WAL offset `start`) that has no
    /// earlier frame, or cut the database file. Frames no longer in the WAL
    /// (a recovery that died after its truncation) were checked before.
    fn tornFramesCopied(conn: *Conn, m: usize, start: i64, last: u32) Error!bool {
        var buf: [1100]u8 = undefined;
        const wal = try memberWalPath(&buf, conn.paths[m]);
        const fd = os.open(wal, .{}) catch return error.Io;
        defer os.close(fd);
        var header: [wal_header_size]u8 = undefined;
        const size = fileSize(fd) orelse return error.Io;
        if (size <= start) return false;
        if (os.pread(fd, &header, header.len, 0) != header.len) return error.Io;
        const frame_size: i64 = wal_frame_header_size + @as(i64, std.mem.readInt(u32, header[8..12], .big));
        const end = wal_header_size + frame_size * @min(@as(i64, last), @divTrunc(size - wal_header_size, frame_size));
        if (end <= start) return false;
        const file = try databaseFile(conn.db, conn.schemas[m].ptr);
        return try tornPageCheckpointed(file, conn.paths[m], fd, start, end, true) or
            (!fault.mutated("no-cut-check") and try keptPagesCut(file.?, fd, start));
    }

    fn ckptLock(f: *File) bool {
        return shmLock(f, wal_ckpt_lock, 1, c.SQLITE_SHM_LOCK | c.SQLITE_SHM_EXCLUSIVE) == c.SQLITE_OK;
    }

    fn ckptUnlock(f: *File) void {
        _ = shmLock(f, wal_ckpt_lock, 1, c.SQLITE_SHM_UNLOCK | c.SQLITE_SHM_EXCLUSIVE);
    }

    /// m's `nBackfillAttempted`, in the wal-index after the two headers,
    /// nBackfill, the read marks and the lock bytes; null before SQLite
    /// mapped it.
    fn attemptedOf(conn: *Conn, m: usize) ?*u32 {
        const f = conn.member_db[m] orelse return null;
        const shm: [*]u8 = @ptrCast(f.shm0 orelse return null);
        return @ptrCast(@alignCast(shm + 128));
    }

    /// `list`: main alone, whatever members this handle has (`listMembers`).
    const BeginKind = enum { read, occ, declared, list };

    /// Run one begin attempt with the restarts the protocol allows: a
    /// rebuild outside the transaction (N3) or fence recovery, each at most
    /// 8 times in all; a failed snapshot open until the busy timeout.
    fn beginLoop(conn: *Conn, kind: BeginKind, rmask: u32, wmask: u32, gap_us: u32, start: [:0]const u8) Error!void {
        // SQLite would make the open write a part of this transaction.
        if (conn.writeRunning()) return error.Busy;
        conn.recoverPeer();
        if (conn.kept_r == 0 and (kind == .occ or kind == .declared)) conn.releaseLater();
        const deadline = monotonicNs() + conn.wait_ms * std.time.ns_per_ms;
        var restarts: u32 = 0;
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            const loads = conn.schemaLoads();
            const result = switch (kind) {
                .list => conn.listOnce(attempt != 0),
                .read => conn.readOnce(gap_us, start, attempt != 0),
                .occ => conn.occOnce(start, attempt != 0),
                .declared => conn.declaredOnce(rmask, wmask, start),
            };
            // An attempt that failed read each member as it was at that
            // moment, perhaps with a dead commit's schema.
            if (result) |_| {} else |_| if (conn.schemaLoads() != loads) conn.rawRead();
            // A recovery takes and releases reservations of its own: the
            // caller gives up those it holds first.
            if (conn.kept_r != 0) result catch |err| if (err != error.Retry) return err;
            result catch |err| switch (err) {
                error.Retry => {
                    if (conn.healFailedOpen()) continue;
                    if (monotonicNs() > deadline) return error.Busy;
                    continue;
                },
                error.Rebuild => {
                    if (restarts >= 8 or fault.mutated("no-rebuild-restart")) return err;
                    restarts += 1;
                    conn.stats.rebuild_restarts += 1;
                    try conn.rebuildMembers(conn.rebuild);
                    continue;
                },
                error.Fenced => {
                    if (restarts >= 8 or fault.mutated("no-fence-recovery")) return err;
                    restarts += 1;
                    try conn.recoverFence(conn.fenced_member);
                    continue;
                },
                error.Stale => {
                    if (restarts >= 8) return err;
                    restarts += 1;
                    try conn.refreshMembers(false);
                    continue;
                },
                error.Busy => {
                    if (kind != .declared or restarts >= 8 or conn.refused != .held or !conn.releaseRefused()) return err;
                    restarts += 1;
                    continue;
                },
                else => return err,
            };
            // A declared begin has done it (`declaredOnce`).
            if (kind == .list or kind == .declared or !conn.schemasStale()) return;
            errdefer conn.abandonBegin();
            return conn.reloadSchemas();
        }
    }

    /// Begin a read transaction that sees every member at one cut. `gap_us`
    /// waits between pinning members, to widen the window a mixed view
    /// needs.
    pub fn beginRead(conn: *Conn, gap_us: u32) Error!void {
        return conn.beginReadAs(gap_us, "begin");
    }

    /// `beginRead`, with `start` as the statement that opens the transaction
    /// (`begin`, or a `savepoint` in autocommit mode).
    pub fn beginReadAs(conn: *Conn, gap_us: u32, start: [:0]const u8) Error!void {
        if (conn.mode != .cwal) {
            try conn.execStart(start);
            conn.pinMembers(gap_us) catch |err| {
                conn.rollBack();
                return err;
            };
            return;
        }
        return conn.beginLoop(.read, 0, 0, gap_us, start);
    }

    /// With no window open, pin every member normally and check that no
    /// page update happened meanwhile (every publication is inside a
    /// window, except a one-member set's commit, which publishes one file
    /// at once: `soloCommit`). Otherwise, or after a failed attempt, open
    /// snapshots at a cut with headers.
    fn readOnce(conn: *Conn, gap_us: u32, start: [:0]const u8, full: bool) Error!void {
        conn.resetTxn();
        errdefer conn.abandonBegin();
        const headers = try conn.settledCut(full or conn.full_cut);
        if (conn.membershipStale(conn.cut_generation)) return error.Stale;
        // The query may read the older view, which a write that joins it is
        // checked against. But if it holds only some members, the others
        // would be newer.
        if (conn.keepViews(conn.present) and conn.present & ~conn.membersRead() != 0) return error.Conflict;
        try conn.execStart(start);
        conn.txn = .read;
        if (!headers) {
            const header = conn.onlyHeader();
            try conn.pinMembers(gap_us);
            if (fault.mutated("no-seq-check") or @atomicLoad(u64, &conn.snap.?.seq, .seq_cst) == conn.cut_seq) return conn.schemasChecked(header);
            conn.stats.seq_retries += 1;
            return error.Retry;
        }
        test_delay.hit("snap");
        if (fault.mutated("no-snapshot-open")) return conn.pinMembers(gap_us);
        try conn.openSnapshots(gap_us);
        try conn.checkSchemas(null);
        conn.stats.snapshot_reads += 1;
    }

    /// `readOnce` on main alone (`listMembers`). It asks for headers only
    /// if it must, like any read: on a handle that cannot write the -shm,
    /// SQLite keeps main's wal-index in its own memory (#296), and there is
    /// no header to read.
    fn listOnce(conn: *Conn, full: bool) Error!void {
        conn.resetTxn();
        errdefer conn.abandonBegin();
        const headers = try conn.settledCut(full or conn.full_cut or fault.mutated("list-full-cut"));
        try conn.execStart("begin");
        conn.txn = .read;
        if (headers) return conn.openSnapshots(0);
        try conn.pinMembers(0);
        if (@atomicLoad(u64, &conn.snap.?.seq, .seq_cst) == conn.cut_seq) return;
        conn.stats.seq_retries += 1;
        return error.Retry;
    }

    // -- Schemas read outside a cut (#644) ----------------------------------------

    /// SQLite reads members one by one, outside any cut, while a handle opens
    /// or attaches a store, and may load their schemas then (`readsFinal`
    /// tells the reads that are safe). A commit whose
    /// writer died half-way through its publication is visible to such a read
    /// and is rolled back later. SQLite would notice by the schema cookie,
    /// but the next schema change takes the same cookie value again: the
    /// handle would then use a table's old root page, which may be another
    /// table's.
    fn rawRead(conn: *Conn) void {
        if (conn.attaching and fault.mutated("attach-no-discard")) return;
        conn.schemas_raw = true;
    }

    /// SQLite just locked f's read mark, outside a cut, and next checks that
    /// the wal-index header it read before is still the live one; otherwise
    /// it starts again. So if f's member has no open window and no fence
    /// now, the commit it reads is final: a commit opens its window before
    /// it publishes, and one that is rolled back has the header put back
    /// before its window closes. A commit that waits for a shared sync is not
    /// final, but it changed no schema, which is what the caller asks about.
    /// Without a mapped header SQLite reads the WAL file itself, and nothing
    /// is known.
    fn readsFinal(conn: *Conn, f: *File) bool {
        if (conn.snap == null or shmOf(f) == null) return false;
        const masks = conn.pageMasks();
        return (masks.win & ~masks.appended | masks.fence) & slotBit(f.member) == 0;
    }

    /// How often the pins' statements were prepared again, which loads
    /// schemas.
    fn schemaLoads(conn: *const Conn) u64 {
        var n: u64 = 0;
        for (0..max_members) |m| {
            if (conn.pin_stmts[m]) |stmt| n += @intCast(c.sqlite3_stmt_status(stmt, c.SQLITE_STMTSTATUS_REPREPARE, 0));
        }
        return n;
    }

    /// SQLite may hold a schema it read outside a cut (`rawRead`).
    fn schemasStale(conn: *const Conn) bool {
        return conn.schemas_raw and !fault.mutated("schema-no-discard");
    }

    /// Inside a transaction that has every member at one cut, before its
    /// first statement: drop every schema and load them again. From then on
    /// a cookie names one schema: only commits that were kept have been
    /// seen.
    fn reloadSchemas(conn: *Conn) Error!void {
        try conn.dropSchemas();
        // Preparing a statement that names a table loads every schema. This
        // one reads no member itself.
        const was_internal = conn.internal;
        conn.internal = true;
        defer conn.internal = was_internal;
        try conn.exec("select 1 from temp.sqlite_schema limit 0");
        conn.schemas_raw = conn.readsUnknown() and !fault.mutated("reload-ends-raw");
        conn.stats.schema_settles += 1;
    }

    /// Whether a statement of an earlier transaction is still open and makes
    /// SQLite read a member as it may never have been: as this handle prepared
    /// it, or in the middle of another one's commit.
    fn readsUnknown(conn: *const Conn) bool {
        const read = conn.membersRead();
        for (0..max_members) |m| {
            if (read & slotBit(m) != 0 and conn.view_ver[m] == unknown_view) return true;
        }
        return false;
    }

    /// Outside any transaction, for a begin that has no cut of every member:
    /// a read that reloads the schemas and ends.
    fn settleSchemas(conn: *Conn) Error!void {
        try conn.beginRead(0);
        errdefer conn.rollbackOpen();
        try conn.exec("commit");
        // Test point: another writer changes a schema before this handle's
        // begin. That commit follows the one read here, so its cookie is
        // another one, and SQLite loads the schema again.
        test_delay.hit("schemas-settled");
    }

    /// Outside any transaction, with the versions of this moment in
    /// `cut_ver`, before a transaction that does not begin on every member:
    /// `checkSchemas` in a read of its own. `Conflict`: a statement of an
    /// earlier transaction is still open, and SQLite goes on reading what
    /// that one reads, with the schemas of then; whether that is too old is
    /// up to the caller's own check (`keepViews`). While a statement writes,
    /// SQLite could not end that read; the schemas were checked when it
    /// started.
    /// Returns whether it compared them.
    fn settleMoved(conn: *Conn) Error!bool {
        const moved = conn.schemasMoved();
        if (moved == 0 or conn.openWriter() != null) return false;
        const all = conn.cut_mask;
        conn.cut_mask = moved;
        defer conn.cut_mask = all;
        conn.settleSchemas() catch |err| return if (err == error.Conflict) false else err;
        return true;
    }

    /// In a declared begin that holds its reservations, for a transaction
    /// that runs the caller's SQL (`Footprint.any_sql`): a name without a
    /// schema can mean a table of a member it did not declare. A commit that
    /// ends after this comparison cannot have written a member it declared.
    fn settleUndeclared(conn: *Conn) Error!void {
        if (fault.mutated("schema-unchecked") or fault.mutated("schema-wait-unchecked")) return;
        conn.kept_r = conn.r_ex | conn.r_sh;
        defer conn.kept_r = 0;
        conn.takeVersions();
        _ = try conn.settleMoved();
    }

    /// Drop every schema SQLite has loaded. `writable_schema=reset` does it
    /// and also turns the setting off, so the caller's is put back. While a
    /// virtual table is being connected, SQLite would only mark the schemas:
    /// no constructor begins a transaction, and this checks that they are
    /// gone.
    pub fn dropSchemas(conn: *Conn) Error!void {
        const was_internal = conn.internal;
        conn.internal = true;
        defer conn.internal = was_internal;
        var writable: c_int = 0;
        _ = c.sqlite3_db_config(conn.db, c.SQLITE_DBCONFIG_WRITABLE_SCHEMA, @as(c_int, -1), &writable);
        try conn.exec("pragma writable_schema=reset");
        if (writable != 0) _ = c.sqlite3_db_config(conn.db, c.SQLITE_DBCONFIG_WRITABLE_SCHEMA, @as(c_int, 1), @as(?*c_int, null));
        var used: c_int = 0;
        var high: c_int = 0;
        _ = c.sqlite3_db_status(conn.db, c.SQLITE_DBSTATUS_SCHEMA_USED, &used, &high, 0);
        if (used != 0) return error.ProtocolViolation;
    }

    /// Begin an optimistic write transaction: a cut of every member now;
    /// R[s] EX at the first write to s, refused (`Conflict`) if s changed
    /// since the cut; read-only members validated at commit.
    pub fn beginOcc(conn: *Conn) Error!void {
        return conn.beginOccAs("begin");
    }

    /// `beginOcc`, with `start` as the statement that opens the transaction
    /// (`begin`, or a `savepoint` in autocommit mode).
    // badbox-ignore zig/read-kept-for-any-statement: only asks whether one is open
    pub fn beginOccAs(conn: *Conn, start: [:0]const u8) Error!void {
        if (conn.mode != .cwal or conn.role != .writer) return error.ProtocolViolation;
        conn.autoCheckpoint();
        try conn.beginLoop(.occ, 0, 0, 0, start);
        // The begin itself read every member. A statement that is still open
        // may go on reading without starting again, any of them.
        const older = conn.openStatement() != null and !fault.mutated("open-statement-uncounted");
        if (conn.traces_statements and !older) conn.txn_read = 0;
        if (hooks) conn.paged = 0;
    }

    /// SQLite is about to read the database `schema` without starting a
    /// statement (`txn_read`).
    pub fn readsSchema(conn: *Conn, schema: []const u8) void {
        if (fault.mutated("schema-read-uncounted")) return;
        for (0..max_members) |m| {
            if (conn.has(m) and std.ascii.eqlIgnoreCase(conn.schemas[m], schema)) conn.txn_read |= slotBit(m);
        }
    }

    /// The cut is taken as a read takes it (`readOnce`). With no window
    /// open, members are pinned normally, so a WAL the automatic
    /// checkpoint has fully copied is read from the database file and the
    /// first write restarts it; a snapshot open never does.
    fn occOnce(conn: *Conn, start: [:0]const u8, full: bool) Error!void {
        conn.resetTxn();
        errdefer conn.abandonBegin();
        const headers = try conn.settledCut(full);
        if (conn.membershipStale(conn.cut_generation)) return error.Stale;
        // A fenced member would refuse the first write to it or the
        // commit: recover it first and restart, as a declared begin does.
        if (conn.cut_fence & conn.present != 0) {
            conn.fenced_member = @intCast(@ctz(conn.cut_fence & conn.present));
            return error.Fenced;
        }
        if (conn.keepViews(conn.present)) return error.Conflict;
        if (!headers) {
            try conn.execStart(start);
            conn.txn = .occ;
            const header = conn.onlyHeader();
            try conn.pinMembers(0);
            if (@atomicLoad(u64, &conn.snap.?.seq, .seq_cst) == conn.cut_seq) return conn.schemasChecked(header);
            conn.stats.seq_retries += 1;
            return error.Retry;
        }
        test_delay.hit("snap");
        try conn.execStart(start);
        conn.txn = .occ;
        try conn.openSnapshots(0);
        try conn.checkSchemas(null);
    }

    /// Begin a declared transaction: R[s] SH on each read member and EX on
    /// each write member, in slot order, waiting up to the busy timeout
    /// (`Busy`). Writing another member fails. A fenced member is recovered
    /// and the begin restarts.
    pub fn beginDeclared(conn: *Conn, rmask: u32, wmask: u32) Error!void {
        return conn.beginDeclaredAs(rmask, wmask, "begin");
    }

    /// `beginDeclared`, with `start` as the statement that opens the
    /// transaction.
    pub fn beginDeclaredAs(conn: *Conn, rmask: u32, wmask: u32, start: [:0]const u8) Error!void {
        if (conn.mode != .cwal) return conn.exec(start);
        if (conn.role != .writer and wmask != 0) return error.ProtocolViolation;
        if (wmask != 0) conn.autoCheckpoint();
        return conn.beginLoop(.declared, rmask, wmask, 0, start);
    }

    fn declaredOnce(conn: *Conn, rmask: u32, wmask: u32, start: [:0]const u8) Error!void {
        conn.resetTxn();
        errdefer conn.abandonBegin();
        try conn.reserve(rmask, wmask);
        if (conn.schemasStale()) {
            // It has only the members it declared, and no cut. Its own
            // reservations came first, so that a recovery it needs has run,
            // or was refused with that error; no transaction is open, so no
            // rollback hook runs.
            conn.releaseAll();
            try conn.settleSchemas();
            conn.resetTxn();
            try conn.reserve(rmask, wmask);
        }
        if (conn.any_sql) {
            try conn.settleUndeclared();
            // It has them, and this notes the footprint again.
            conn.resetTxn();
            try conn.reserve(rmask, wmask);
        }
        // Under the reservations: a membership change that removes one of
        // these members waits for them (#295), so the footprint, computed
        // at this handle's generation, stays valid to the commit.
        if (conn.membershipStale(@atomicLoad(u64, &conn.snap.?.generation, .seq_cst))) return error.Stale;
        // For an open write that outlives this transaction (`keepOpenWrite`).
        conn.cut_schema = conn.pageSchemaGen();
        // Nobody else changes these members now.
        for (0..max_members) |m| {
            if ((conn.r_ex | conn.r_sh) & slotBit(m) != 0) conn.cut_ver[m] = conn.pageVer(m);
        }
        if (conn.keepViews(conn.r_ex | conn.r_sh)) return error.Conflict;
        conn.txn = .declared;
        try conn.execStart(start);
        const all = conn.cut_mask;
        conn.cut_mask = conn.r_ex | conn.r_sh;
        defer conn.cut_mask = all;
        // The reservations keep every other commit out of the footprint.
        try conn.checkSchemas(conn.onlyHeader());
    }

    /// Take the declared reservations (R[s] SH for read members, EX for
    /// write members, in slot order) and record the footprint. A read
    /// member's wal-index that needs a rebuild ends the attempt: a
    /// transaction holding R[s] SH cannot rebuild it (N3).
    fn reserve(conn: *Conn, rmask_in: u32, wmask_in: u32) Error!void {
        const rmask = rmask_in & conn.present;
        const wmask = wmask_in & conn.present;
        conn.decl_r = rmask & ~wmask;
        conn.decl_w = wmask;
        try conn.reserveRun(rmask | wmask, wmask);
        for (0..max_members) |m| {
            const b = slotBit(m);
            if ((rmask | wmask) & b == 0) continue;
            const ex = wmask & b != 0;
            if (!ex and fault.mutated("declared-no-read-reservation")) continue;
            if ((if (ex) conn.r_ex else conn.r_sh) & b != 0) continue;
            try conn.acquireR(m, ex, true);
        }
        for (0..max_members) |m| {
            if (conn.r_sh & slotBit(m) == 0) continue;
            var live: [48]u8 = undefined;
            try conn.liveHeader(m, &live, true);
        }
    }

    /// Take every reservation in `want` with one request when they are all
    /// of one kind over consecutive slots and none is held yet (a writer
    /// declaring its whole set), then run each member's death check. The
    /// request takes all or none without waiting, so it cannot deadlock;
    /// when it does not apply or is refused, `reserve` takes the members
    /// one by one, in slot order, waiting as before.
    fn reserveRun(conn: *Conn, want: u32, wmask: u32) Error!void {
        const run = slotRun(want) orelse return;
        if ((conn.r_ex | conn.r_sh) & want != 0) return;
        const ex = wmask == want;
        if (!ex and (wmask != 0 or fault.mutated("declared-no-read-reservation"))) return;
        // Not past those who wait for one of them.
        if (conn.wait_ms != 0 and !fault.mutated("no-queue") and !conn.rowsEmpty(run.lo, run.len)) return;
        if (!ofd.tryLockRange(conn.lock_fd, rByte(run.lo), @intCast(run.len), if (ex) .exclusive else .shared)) return;
        const end = run.lo + run.len;
        for (run.lo..end) |m| {
            const held = conn.heldR(m, ex);
            (if (ex) held else if (held) |_| conn.settleDeclared(m) else |err| err) catch |err| {
                if (m + 1 < end) ofd.unlockRange(conn.lock_fd, rByte(m + 1), @intCast(end - m - 1));
                return err;
            };
        }
    }

    /// `reserve` with the begin's restarts, outside any transaction, for a
    /// caller that runs its own statements under the reservations
    /// (`holdAlone`, `beginWriteStatement`).
    fn acquireDeclared(conn: *Conn, rmask: u32, wmask: u32) Error!void {
        var restarts: u32 = 0;
        while (true) {
            conn.reserve(rmask, wmask) catch |err| {
                conn.releaseAll();
                if (restarts >= 8) return err;
                restarts += 1;
                switch (err) {
                    error.Rebuild => {
                        conn.stats.rebuild_restarts += 1;
                        try conn.rebuildMembers(conn.rebuild);
                    },
                    error.Fenced => try conn.recoverFence(conn.fenced_member),
                    else => return err,
                }
                continue;
            };
            return;
        }
    }

    /// Before a statement that may write on a writer in autocommit mode:
    /// an optimistic transaction of its own (#315: raw SQL in autocommit is
    /// OCC). It records each member's `ver`; R[s] EX is taken at the first
    /// write to s (`statementOccWrite`), and the commit validates the
    /// members the statement read, those it took a read lock on, against
    /// the recorded versions. A fenced member is recovered first. Ends with
    /// the statement (`endStatement`). One that `writes` nothing, such as a
    /// `ROLLBACK` with nothing to roll back, may run over an older view: what
    /// a function in it writes is validated against that view.
    ///
    /// One that starts again (`restartStatement`) holds the reservations it
    /// has, and gives them up only for a recovery.
    pub fn beginWriteStatement(conn: *Conn, writes: bool) Error!void {
        errdefer conn.dropKept();
        if (conn.mode != .cwal or conn.role != .writer) return;
        if (c.sqlite3_get_autocommit(conn.db) == 0 or conn.txn != .none) return conn.dropKept();
        if (conn.kept_r == 0) {
            conn.releaseLater();
            conn.wait_start = 0;
            conn.autoCheckpoint();
            conn.recoverPeer();
        }
        var restarts: u32 = 0;
        var checked = fault.mutated("schema-unchecked");
        var compared = false;
        var reloaded = false;
        while (true) {
            conn.resetTxn();
            conn.takeVersions();
            const fenced = conn.cut_fence & conn.present;
            const stale = conn.membershipStale(conn.cut_generation);
            if (stale or fenced != 0) {
                if (restarts >= 8) return if (stale) error.Stale else error.Fenced;
                restarts += 1;
                conn.dropKept();
                if (stale) try conn.refreshMembers(false) else try conn.recoverFence(@ctz(fenced));
                continue;
            }
            // Once is enough: what changes from here on is not older than
            // this statement, or `statementOccWrite` sees it.
            const reload = conn.schemasStale() and !reloaded;
            if (!reload and (checked or conn.schemasMoved() == 0)) break;
            const settled: Error!bool = if (reload) again: {
                conn.settleSchemas() catch |err| break :again err;
                break :again false;
            } else conn.settleMoved();
            if (settled) |done| {
                checked = checked or !reload;
                reloaded = reloaded or reload;
                compared = compared or done;
            } else |err| {
                if (conn.kept_r == 0 or restarts >= 8) return err;
                restarts += 1;
                conn.dropKept();
            }
        }
        // Of the other members, a commit since then may have changed both the
        // tables and what this statement reads: it is not to miss the one and
        // see the other. The commit compares what it reads with these.
        if (conn.kept_r != 0 and compared and !fault.mutated("schema-later-reads")) {
            for (0..max_members) |m| if (conn.has(m)) {
                conn.cut_ver[m] = conn.schema_ver[m];
            };
        }
        if (conn.keepViews(conn.present) and writes) return error.Conflict;
        conn.txn = .occ;
        conn.stmt_occ = true;
        conn.views_held = conn.membersRead();
        // SQLite locks no read mark again for a member it holds, so the
        // statement may read these unseen.
        conn.read_touched = if (fault.mutated("held-view-unchecked")) 0 else conn.views_held;
        conn.restarts = writes;
        conn.restart_r = conn.kept_r;
        if (conn.kept_r != 0) conn.shortenWait();
        // From here on it is the statement's, which releases it at its end.
        conn.kept_r = 0;
        test_delay.hit("statement-begun");
    }

    /// Whether a write statement of this handle is open in autocommit mode
    /// (`write_open`). After a `BEGIN` it is part of the caller's transaction.
    pub fn writeRunning(conn: *const Conn) bool {
        return conn.write_open and c.sqlite3_get_autocommit(conn.db) != 0;
    }

    /// Whether a statement that writes has started and not ended: SQLite
    /// commits nothing before it has.
    pub fn openWriter(conn: *const Conn) ?*c.sqlite3_stmt {
        var statement = c.sqlite3_next_stmt(conn.db, null);
        while (statement) |s| : (statement = c.sqlite3_next_stmt(conn.db, s)) {
            if (c.sqlite3_stmt_busy(s) != 0 and c.sqlite3_stmt_readonly(s) == 0) return s;
        }
        return null;
    }

    /// The statements that write and have started and not ended.
    fn writers(conn: *const Conn) usize {
        var n: usize = 0;
        var statement = c.sqlite3_next_stmt(conn.db, null);
        while (statement) |s| : (statement = c.sqlite3_next_stmt(conn.db, s)) {
            if (c.sqlite3_stmt_busy(s) != 0 and c.sqlite3_stmt_readonly(s) == 0) n += 1;
        }
        return n;
    }

    /// Any statement that has started and not ended.
    pub fn openStatement(conn: *const Conn) ?*c.sqlite3_stmt {
        var statement = c.sqlite3_next_stmt(conn.db, null);
        while (statement) |s| : (statement = c.sqlite3_next_stmt(conn.db, s)) {
            if (c.sqlite3_stmt_busy(s) != 0) return s;
        }
        return null;
    }

    const unknown_view = std.math.maxInt(u64);

    /// SQLite just locked member m's read mark. Note the version it reads
    /// from here on: the cut's, or outside a cut the current one. A commit
    /// changes the version after it has published, and SQLite next checks
    /// that the header it read is still the live one, so the version is never
    /// newer than what SQLite reads. While a commit is under way, which of
    /// the two SQLite reads is not known.
    fn noteView(conn: *Conn, m: u8) void {
        const b = slotBit(m);
        conn.own_prepare[m] = null;
        conn.undone &= ~b;
        if ((conn.txn == .read or conn.txn == .occ) and !conn.stmt_occ and conn.cut_mask & b != 0) {
            conn.view_ver[m] = conn.cut_ver[m];
            return;
        }
        const p = conn.snap orelse {
            conn.view_ver[m] = unknown_view;
            return;
        };
        while (true) {
            const s1 = conn.evenSeq();
            const d: *volatile Data = &p.data[@atomicLoad(u64, &p.cur, .seq_cst) & 1];
            const ver = d.ver[m];
            const publishing = d.win & b != 0 and conn.r_ex & b == 0;
            if (@atomicRmw(u64, &p.seq, .Add, 0, .seq_cst) != s1) continue;
            conn.view_ver[m] = if (publishing) unknown_view else ver;
            return;
        }
    }

    /// A transaction or a statement of its own begins, with the versions of
    /// this moment noted (`cut_ver`), while a statement of an earlier
    /// transaction may still be open. SQLite then goes on reading each member
    /// in `mask` that it holds as it was (#679). Note those versions instead;
    /// returns whether one of them is not the current one.
    fn keepViews(conn: *Conn, mask: u32) bool {
        conn.views_old = false;
        if (fault.mutated("held-view-unchecked")) return false;
        const read = conn.membersRead() & mask;
        var changed = false;
        for (0..max_members) |m| {
            if (read & slotBit(m) == 0 or conn.cut_ver[m] == conn.view_ver[m]) continue;
            conn.cut_ver[m] = conn.view_ver[m];
            changed = true;
        }
        conn.views_old = changed;
        return changed;
    }

    /// SQLite rolled back while a statement that writes is still open. What
    /// that wrote is gone, but SQLite commits nothing before it has ended,
    /// so it goes on as an open write (`write_open`), which later statements
    /// join, whether it started before the caller's transaction or in it.
    /// It keeps its reservations. SQLite goes on reading every member that the
    /// transaction had read, as it was then, while any statement is open: this
    /// one is enough. After `begin` those are all members, because the begin
    /// reads each (`pinMembers`, `openSnapshots`). What is written from here
    /// on is validated against the versions SQLite reads (`view_ver`).
    fn keepOpenWrite(conn: *Conn) void {
        // A declared transaction has no cut.
        if (conn.txn == .declared) conn.cut_win = 0;
        for (0..max_members) |m| if (conn.r_sh & slotBit(m) != 0) conn.dropR(m);
        conn.endCommit();
        conn.decl_r = 0;
        conn.decl_w = 0;
        conn.txn = .occ;
        conn.stmt_occ = true;
        conn.write_open = true;
        conn.joined = true;
        conn.read_touched = conn.membersRead();
        for (0..max_members) |m| {
            if (conn.read_touched & slotBit(m) != 0) conn.cut_ver[m] = conn.view_ver[m];
        }
    }

    /// The members SQLite holds a read or write transaction on.
    fn membersRead(conn: *const Conn) u32 {
        if (c.sqlite3_txn_state(conn.db, null) <= c.SQLITE_TXN_NONE) return 0;
        var mask: u32 = 0;
        for (0..max_members) |m| {
            if (conn.has(m) and c.sqlite3_txn_state(conn.db, conn.schemas[m].ptr) > c.SQLITE_TXN_NONE) mask |= slotBit(m);
        }
        return mask;
    }

    /// The members that SQLite still reads as this handle prepared them,
    /// because a query was open at the prepare and still is. The transaction
    /// looks committed there, and what was decided since is not there.
    pub fn ownPrepares(conn: *const Conn) u32 {
        if (fault.mutated("own-prepare-trusted")) return 0;
        var mask: u32 = 0;
        for (conn.own_prepare, 0..) |own, m| {
            if (own != null) mask |= slotBit(@intCast(m));
        }
        return if (mask == 0) 0 else mask & conn.membersRead();
    }

    /// The members that SQLite still reads with a commit of this handle that
    /// was undone, because a query was open at the failure and still is.
    pub fn undoneReads(conn: *const Conn) u32 {
        return if (conn.undone == 0) 0 else conn.undone & conn.membersRead();
    }

    /// A commit failed after it had published the members of `mask`, or
    /// nobody can say whether it had, and is undone. SQLite goes on reading
    /// each of them as published while any statement is open, and there the
    /// version says nothing: what was undone keeps the old one. The others
    /// are read as they were before. It may also have loaded a schema that is
    /// undone, whose cookie the next change takes again (as #840).
    fn markUndone(conn: *Conn, mask: u32) void {
        if (mask == 0) return;
        if (!fault.mutated("undone-view-trusted")) for (0..max_members) |m| {
            if (mask & slotBit(m) != 0) conn.view_ver[m] = unknown_view;
        };
        if (!fault.mutated("undone-schema-kept")) conn.schemas_raw = true;
        conn.undone |= mask;
        for (0..max_members) |m| {
            if (mask & slotBit(m) != 0) zova_trip_reads(conn.db.?, conn.schemas[m].ptr);
        }
        if (conn.on_undone) |told| told(conn.db.?);
    }

    /// A statement that joined an open write (`joined`) starts to read
    /// member m, whose read mark it has just locked. The members read
    /// before are still as they were read, and no commit of m is under way:
    /// then what it reads of m belongs with them, and the commit validates m
    /// from here on. Otherwise the statement would see two moments at once:
    /// `Conflict`. The open write could no longer commit either, as it read
    /// the member that changed.
    fn joinRead(conn: *Conn, m: u8) bool {
        if (fault.mutated("joined-read-unchecked")) return true;
        const b = slotBit(m);
        const before = conn.read_touched & conn.present & ~conn.r_ex & ~b;
        const p = conn.snap.?;
        const deadline = monotonicNs() + conn.wait_ms * std.time.ns_per_ms;
        while (true) {
            const s1 = conn.evenSeq();
            const d: *volatile Data = &p.data[@atomicLoad(u64, &p.cur, .seq_cst) & 1];
            const win = d.win;
            const ver = d.ver[m];
            var changed = (win | conn.cut_win) & before != 0;
            // An earlier statement may have had an answer from a schema that
            // has changed since, which shows no member (`schema_flag`).
            if (d.schema_gen != conn.cut_schema and !fault.mutated("joined-schema-unchecked")) {
                conn.schemaRefuses();
                changed = true;
            }
            for (0..max_members) |i| {
                if (before & slotBit(i) != 0 and d.ver[i] != conn.cut_ver[i]) changed = true;
            }
            if (@atomicRmw(u64, &p.seq, .Add, 0, .seq_cst) != s1) continue;
            if (!changed and (win & b == 0 or conn.r_ex & b != 0)) {
                conn.cut_ver[m] = ver;
                conn.cut_win &= ~b;
                return true;
            }
            if (changed or monotonicNs() > deadline) {
                conn.stats.gate_refusals += 1;
                conn.refused = .conflict;
                return false;
            }
            os.sleepUs(100);
        }
    }

    /// `BEGIN IMMEDIATE` while a write statement is open (`writeRunning`):
    /// the statement becomes part of the transaction, which must not end in
    /// `Conflict`. Take the reservations it does not hold yet, waiting up to
    /// the busy timeout for them all together. Two handles that wait for
    /// each other this way both give up then. What the statement has read
    /// must not have changed. On error the reservations taken here are
    /// released, and the statement goes on as before.
    pub fn joinImmediate(conn: *Conn) Error!void {
        const had = conn.r_ex;
        try conn.reserveAll(false);
        errdefer conn.dropTaken(had);
        conn.joined = true;
        try conn.exec("begin");
        // From here on nobody changes a member. One that nothing has read is
        // as it is now, not as it was when the write began.
        if (fault.mutated("join-versions-kept")) return;
        for (0..max_members) |m| {
            if (conn.present & ~conn.read_touched & slotBit(m) == 0) continue;
            conn.cut_ver[m] = conn.pageVer(m);
            conn.cut_win &= ~slotBit(m);
        }
    }

    fn dropTaken(conn: *Conn, had: u32) void {
        for (0..max_members) |m| {
            if ((conn.r_ex & ~had) & slotBit(m) != 0) conn.dropR(m);
        }
    }

    /// Reserve every member for the transaction a write is running in, and
    /// check that what it read is unchanged: in a query's own read
    /// (`in_read`), that is every member. A failure leaves the reservations
    /// as they were.
    pub fn reserveAll(conn: *Conn, in_read: bool) Error!void {
        const had = conn.r_ex;
        errdefer conn.dropTaken(had);
        const deadline = monotonicNs() + conn.wait_ms * std.time.ns_per_ms;
        for (0..max_members) |m| {
            const b = slotBit(m);
            if (conn.present & b == 0 or conn.r_ex & b != 0) continue;
            var sleep_us: u32 = 100;
            while (true) {
                if (!conn.waitR(m, true, deadline, null)) return error.Busy;
                if (conn.heldR(m, true)) |_| break else |err| if (err != error.Busy) return err;
                if (monotonicNs() > deadline) return error.Busy;
                os.sleepUs(sleep_us);
                sleep_us = @min(sleep_us * 2, 10_000);
            }
        }
        const masks = conn.pageMasks();
        // A member reserved before counts too: the write that asked for it
        // may have been refused because it had changed.
        const read = conn.present & (if (in_read) conn.present else conn.read_touched) & ~(if (fault.mutated("join-skips-reserved")) had else 0);
        if (masks.fence & conn.present != 0) return error.Fenced;
        for (0..max_members) |m| {
            if (read & slotBit(m) != 0 and (conn.cut_win & slotBit(m) != 0 or conn.pageVer(m) != conn.cut_ver[m])) return error.Conflict;
        }
        if (conn.membershipStale(conn.pageMembers().generation)) return error.Conflict;
        // A query's own read counts every member.
        if (!in_read and conn.pageSchemaGen() != conn.cut_schema and !fault.mutated("join-schema-unchecked")) {
            conn.schemaRefuses();
            return error.Conflict;
        }
    }

    /// Commit what statements of a caller in autocommit mode wrote inside a
    /// query's own read (#658). With `reopen` the query goes on. Then call
    /// `settleInRead`, after reading SQLite's message of an error.
    pub fn commitInRead(conn: *Conn, reopen: bool) Error!void {
        conn.keep_read = reopen;
        // What this commits stays reserved until the query ends.
        conn.stmt_r = 0;
        try conn.writeMarkers();
        defer conn.endCommit();
        try conn.stepCached(&conn.commit_stmt, "commit", null);
    }

    /// Inside a query's own read that has written nothing: let `start` (a
    /// `savepoint`) begin the transaction instead, on the same read. SQLite
    /// keeps its snapshot of every member while the query is open.
    pub fn beginInRead(conn: *Conn, start: [:0]const u8) Error!void {
        conn.keep_read = true;
        defer conn.keep_read = false;
        try conn.stepCached(&conn.commit_stmt, "commit", null);
        conn.exec(start) catch |err| {
            conn.stepCached(&conn.begin_stmt, "begin", null) catch conn.endReadEarly();
            return err;
        };
    }

    /// A query's own read could not go on: the query keeps SQLite's
    /// snapshots, and this handle's reservations end.
    fn endReadEarly(conn: *Conn) void {
        conn.keep_read = false;
        conn.statement_read = null;
        conn.endStatement();
    }

    /// The second half of `commitInRead`, which wrote the members `wrote` or
    /// failed. With `reopen` the query's read goes on: SQLite keeps its
    /// snapshot of every member while a statement reads, and this handle
    /// keeps the reservations of the members it wrote, so they do not change
    /// before the query ends.
    pub fn settleInRead(conn: *Conn, wrote: u32, committed: bool, reopen: bool) void {
        defer conn.keep_read = false;
        if (c.sqlite3_get_autocommit(conn.db) == 0) conn.rollBack();
        // What the write did is still in SQLite's open transaction, so its
        // files stay reserved.
        if (c.sqlite3_get_autocommit(conn.db) == 0 and !fault.mutated("open-write-unreserved")) return;
        if (!reopen) return;
        for (0..max_members) |m| {
            const b = slotBit(m);
            if (committed and wrote & b != 0) {
                conn.cut_ver[m] = conn.pageVer(m);
                conn.cut_win &= ~b;
            } else if (conn.r_sh & b != 0 or (!committed and conn.r_ex & b != 0)) conn.dropR(m);
        }
        const again = if (fault.mutated("read-not-reopened")) error.Io else conn.stepCached(&conn.begin_stmt, "begin", null);
        again catch conn.endReadEarly();
    }

    /// The part of `takeCut` a statement's optimistic transaction needs:
    /// each member's `ver`, the open windows and the fenced members, under
    /// one unchanged `seq`.
    fn takeVersions(conn: *Conn) void {
        conn.views_old = false;
        const p = conn.snap.?;
        while (true) {
            const s1 = conn.evenSeq();
            const d: *volatile Data = &p.data[@atomicLoad(u64, &p.cur, .seq_cst) & 1];
            conn.cut_win = d.win;
            conn.cut_fence = d.fence;
            conn.cut_schema = d.schema_gen;
            conn.cut_generation = @atomicLoad(u64, &p.generation, .seq_cst);
            for (0..max_members) |m| {
                if (conn.has(m)) conn.cut_ver[m] = d.ver[m];
            }
            if (@atomicRmw(u64, &p.seq, .Add, 0, .seq_cst) == s1) {
                conn.cut_seq = s1;
                return;
            }
            conn.stats.seq_retries += 1;
        }
    }

    /// Run one statement as its own transaction. A statement that writes
    /// several members cannot autocommit (it would carry no markers), so it
    /// runs inside an explicit transaction.
    pub fn autocommit(conn: *Conn, sql: [:0]const u8) Error!void {
        if (conn.mode != .cwal) return conn.exec(sql);
        try conn.beginDeclared(conn.present, conn.present);
        conn.exec(sql) catch |err| {
            conn.rollbackOpen();
            return err;
        };
        conn.commit() catch |err| {
            conn.rollbackOpen();
            return err;
        };
    }

    /// Roll back the transaction, if a failed statement or commit has not
    /// already ended it (SQLite rolls back on I/O errors and full disks).
    pub fn rollbackOpen(conn: *Conn) void {
        // In autocommit mode an open write is the caller's statement.
        if (conn.writeRunning()) return;
        if (c.sqlite3_get_autocommit(conn.db) == 0) conn.rollBack();
        conn.endStatement();
    }

    /// Roll back the open transaction, also after an interrupt or without
    /// memory, which stop the `ROLLBACK` statement (#837). It stays open only
    /// if a statement of the connection is being stepped.
    fn rollBack(conn: *Conn) void {
        conn.exec("rollback") catch conn.forceRollback();
    }

    /// The `ROLLBACK` statement failed.
    fn forceRollback(conn: *Conn) void {
        if (fault.mutated("rollback-by-statement-only")) return;
        _ = zova_rollback(conn.db);
        conn.endStatement();
    }

    // -- Commits --------------------------------------------------------------------

    /// Commit the open write transaction. A transaction that writes two or
    /// more members first records its number and member set (its commit
    /// marker) in each of them.
    pub fn commit(conn: *Conn) Error!void {
        try conn.writeMarkers();
        defer conn.endCommit();
        try conn.exec("commit");
    }

    /// The first half of `commit`, for a caller that commits with its own
    /// statement (`COMMIT`, or the `RELEASE` of an outermost savepoint):
    /// when the open transaction has write-locked two or more members, take
    /// the next marker number and write its markers in each of them, so the
    /// commit hook accepts the next commit. Call `endCommit` once that
    /// statement has run.
    pub fn writeMarkers(conn: *Conn) Error!void {
        if (conn.mode != .cwal or conn.replica or fault.mutated("no-markers")) return;
        // A membership commit's markers also go to `marker_extra`, and it
        // writes them on main alone too: under #295's fix B they replace
        // every marker of a present member that named a removed store. So do
        // those of a commit that drops a lost store (#630).
        const mask = (conn.write_locked | conn.marker_extra) & ~conn.temp_r & conn.present;
        // A prepare's markers go to one member too (#401): resolution
        // commits its images under its own marker number.
        if (@popCount(mask) < 2 and ((conn.member_op == 0 and conn.marker_extra == 0) or mask == 0) and (conn.prep_xid == null or mask == 0)) return;
        if (fault.mutated("commit-unmarked")) return;
        const n = if (fault.mutated("marker-number-race")) conn.racedNumber() else @atomicRmw(u64, &conn.snap.?.ctr, .Add, 1, .seq_cst) + 1;
        {
            conn.internal = true;
            defer conn.internal = false;
            // The application asks how many rows its own writes changed.
            const changes = c.sqlite3_changes64(conn.db);
            const total_changes = c.sqlite3_total_changes64(conn.db);
            defer zova_set_changes(conn.db, changes, total_changes);
            for (0..max_members) |m| {
                if (mask & slotBit(m) == 0) continue;
                if (fault.shouldFail("write-marker")) return error.Io;
                var buf: [160]u8 = undefined;
                const sql = bufPrintZ(&buf, "update {s}." ++ marker_table ++ " set txn = ?1, mask = ?2 where k = 0", .{conn.schemas[m]}) catch return error.Io;
                try conn.stepCached(&conn.marker_stmts[m], sql, .{ @bitCast(n), mask });
            }
        }
        conn.marker_num = n;
        conn.marker_mask = mask;
    }

    /// While a write statement is open in autocommit mode (`write_open`),
    /// SQLite commits it and what joined it when the last of them ends, and
    /// nothing can be written then. So write the markers after each statement
    /// that ends while another is open, and after the first row of one that
    /// writes several members itself (#659). A statement that fails can undo
    /// markers written since it started, so they are always written again. If
    /// that fails, the caller rolls everything back, as SQLite itself does
    /// after an I/O error or on a full disk.
    pub fn markOpenWrite(conn: *Conn) Error!void {
        if (!conn.writeRunning() or conn.openWriter() == null) return;
        if (@popCount(conn.write_locked & ~conn.temp_r & conn.present) < 2) return;
        conn.marker_num = 0;
        conn.marker_mask = 0;
        if (fault.mutated("open-write-unmarked")) return;
        try conn.writeMarkers();
    }

    /// Whether an open write in autocommit mode that several members wait for
    /// has its markers, as `markOpenWrite` leaves it. A commit that did not
    /// end it must not clear them (#855).
    pub fn openWriteMarked(conn: *Conn) bool {
        if (!conn.writeRunning() or conn.openWriter() == null) return true;
        if (@popCount(conn.write_locked & ~conn.temp_r & conn.present) < 2) return true;
        return conn.marker_num != 0;
    }

    /// A write statement in autocommit mode, alone on the connection, is at
    /// its first row (`RETURNING`): whether a member that it read has an
    /// unfinished commit of a dead handle that only `recoverFence` can
    /// settle. It is rolled back then. The commit hook would refuse it
    /// (`fenced`), when the caller has seen its rows and it cannot run again.
    pub fn undoUnfinishedRead(conn: *Conn) bool {
        if (conn.txn != .occ or !conn.stmt_occ or conn.joined or conn.writers() != 1) return false;
        if (fault.mutated("returning-unsettled")) return false;
        const read = conn.read_touched & conn.present & ~(conn.r_ex | conn.r_sh);
        for (0..max_members) |m| {
            if (read & slotBit(m) == 0 or !conn.deathCheckNeeded(m, false)) continue;
            _ = conn.settleDead(m) catch |err| {
                if (err != error.Fenced) continue;
                // Not a loss: the statement has shown nothing, and runs again.
                conn.exec("begin") catch return false;
                conn.rollBack();
                conn.refused = .fenced;
                return true;
            };
        }
        return false;
    }

    /// The mutation "marker-number-race": two writers can take one number.
    fn racedNumber(conn: *Conn) u64 {
        const n = @atomicLoad(u64, &conn.snap.?.ctr, .seq_cst) + 1;
        for (0..20000) |_| std.atomic.spinLoopHint();
        @atomicStore(u64, &conn.snap.?.ctr, n, .seq_cst);
        return n;
    }

    /// The second half of `commit`: a later commit needs markers of its own,
    /// also when the statement after `writeMarkers` did not commit.
    pub fn endCommit(conn: *Conn) void {
        conn.marker_num = 0;
        conn.marker_mask = 0;
        conn.declared = null;
        conn.member_op = 0;
        conn.member_pause = null;
        conn.marker_extra = 0;
    }

    /// Inside a declared transaction, before its commit (#295 section 4.1):
    /// the membership change the commit carries, and the test pause point
    /// its window reports (`test_delay.hit`). A `remove` commit writes its
    /// markers on main alone too, and holds the removed slot as read intent,
    /// so a fence of the commit covers it.
    pub fn setMemberOp(conn: *Conn, kind: MemberOp, s: usize, pause: ?[]const u8) void {
        conn.member_op = MemberOp.encode(kind, s);
        conn.member_pause = pause;
    }

    /// Inside a declared transaction that holds R[s] EX on each member in
    /// `mask`: the next commit's markers also go to those members (#295,
    /// fix B), which the marker write makes write members of the commit.
    /// With main in `mask`, main gets one also if it is the only member.
    pub fn setMarkerExtra(conn: *Conn, mask: u32) void {
        conn.marker_extra = mask & conn.present;
    }

    /// The slot a `remove` commit takes out of the set, as read intent.
    fn memberOpRead(conn: *const Conn, w: u32) u32 {
        if (MemberOp.kindOf(conn.member_op) != .remove) return 0;
        const s = MemberOp.slotOf(conn.member_op);
        return slotBit(s) & conn.present & ~w;
    }

    /// Inside a page update: count the schema change of a kept commit.
    fn countSchema(d: *Data, op: u32) void {
        if (op & schema_flag != 0) d.schema_gen +%= 1;
    }

    /// Inside a page update: apply a kept commit's membership change.
    fn applyMemberOp(conn: *Conn, op: u32) void {
        if (op == 0) return;
        const p = conn.snap.?;
        const b = slotBit(MemberOp.slotOf(op));
        switch (MemberOp.kindOf(op)) {
            .activate => _ = @atomicRmw(u32, &p.present, .Or, b, .seq_cst),
            .remove => _ = @atomicRmw(u32, &p.present, .And, ~b, .seq_cst),
            .none => return,
        }
        _ = @atomicRmw(u32, &p.pending, .And, ~b, .seq_cst);
        _ = @atomicRmw(u64, &p.generation, .Add, 1, .seq_cst);
        conn.log("member op {x} applied", .{op});
    }

    /// Read and write members as slot masks (`slotBit`).
    pub const Masks = struct { read: u32 = 0, write: u32 = 0 };

    /// Record the footprint of the transaction that just began (null when it
    /// declared none) and start counting the members it reads (#313).
    pub fn declare(conn: *Conn, footprint: ?Masks) void {
        conn.declared = footprint;
        conn.read_touched = 0;
        conn.footprint_refused = null;
    }

    /// The members the open transaction has read and write-locked so far
    /// (a write lock for SQLite's wal-index rebuild is no write).
    pub fn touched(conn: *const Conn) Masks {
        return .{ .read = conn.read_touched, .write = conn.write_locked & ~conn.temp_r & conn.present };
    }

    /// Chain `tracking` onto this handle's commit and rollback hooks, or
    /// remove them (null). Only a CWAL-mode handle runs them. The caller
    /// keeps `tracking` alive until it removes them or closes the handle; they
    /// run on the handle's thread, inside SQLite's callbacks.
    pub fn setTrackingHooks(conn: *Conn, tracking: ?*const TrackingHooks) void {
        conn.tracking = tracking;
    }

    fn commitHook(arg: ?*anyopaque) callconv(.c) c_int {
        const conn: *Conn = @ptrCast(@alignCast(arg.?));
        const rc = if (conn.mayCommit() != 0 or !conn.prepareTemp()) @as(c_int, 1) else 0;
        conn.commit_vetoed = rc != 0;
        return rc;
    }

    /// The commit of a prepare also commits the handle's TEMP tables, but
    /// whether the prepare succeeds is known only after it (#881). So TEMP
    /// gets ready here, where a full disk still refuses the prepare, and is
    /// not part of that commit: `settleTemp` ends it. The hook is the first
    /// place for that: a full-text table writes to TEMP just before.
    fn prepareTemp(conn: *Conn) bool {
        if (conn.prep_xid == null or fault.mutated("prepare-commits-temp")) return true;
        conn.temp_rc = if (fault.mutated("prepare-temp-full")) c.SQLITE_FULL else zova_temp_aside(conn.db, &conn.temp_aside);
        return conn.temp_rc == c.SQLITE_OK;
    }

    /// Commit what `prepareTemp` took aside, or roll it back.
    fn settleTemp(conn: *Conn, keep: bool) void {
        const aside = conn.temp_aside orelse return;
        conn.temp_aside = null;
        zova_temp_settle(conn.db, aside, @intFromBool(keep));
    }

    /// 0, or 1 to refuse the commit.
    fn mayCommit(conn: *Conn) c_int {
        // Before anything counts this commit as begun, and also if only TEMP
        // tables are left.
        if (conn.lost_part) |lost| if (lost(conn.db.?)) {
            conn.log("commit hook: a running write lost a part of its rows", .{});
            conn.refused = .conflict;
            return 1;
        };
        // The caller's veto comes before any work of this module's: a
        // refused commit published nothing, and `failedCommit` has nothing
        // to undo (#404).
        if (conn.tracking) |t| {
            if (t.commit(t.ctx) != 0) return 1;
        }
        const w = conn.write_locked & ~conn.temp_r & conn.present;
        // A reader commits only what touches no member: TEMP tables.
        if (conn.role != .writer) return @intFromBool(w != 0);
        // Only TEMP was written: no member commits, so no phase two or
        // rollback hook would end this commit.
        if (w == 0) return 0;
        // Another handle may have written a file that this one has not
        // reserved: a transaction that lost its reservations while SQLite
        // kept it open must not commit (#837).
        if (w & ~conn.r_ex != 0 and !conn.alone_held and !fault.mutated("unreserved-commits")) {
            conn.log("commit hook: members {x} are not reserved", .{w & ~conn.r_ex});
            conn.refused = .conflict;
            return 1;
        }
        fault.event("commit-hook");
        test_delay.hit("hook-begin");
        const optimistic = conn.txn == .occ or conn.txn == .read;
        const changed = conn.changesSchema(w);
        // A prepare publishes nothing: its commit, if any, counts the change.
        const schema = conn.prep_xid == null and changed;
        conn.prep_schema = conn.prep_xid != null and changed;
        // A transaction of several statements, also one that began with a
        // write statement (`joined`). If it changes a schema, it counts every
        // member, and its reservations keep it apart from the others.
        const several = conn.txn == .occ and (!conn.stmt_occ or conn.joined);
        const every = schema and several and !fault.mutated("schema-change-partial");
        const ro_txn: u32 = switch (conn.txn) {
            // A prepare also holds what was declared as a write and not
            // written: another handle must not change it before the
            // decision, whatever the transaction read (#884).
            .declared => (if (conn.prep_xid != null and !fault.mutated("prep-unwritten-free")) conn.decl_r | conn.decl_w else conn.decl_r) & ~w,
            // SQLite read only the members it took a read lock on. After
            // `begin` those are all members, so it counts what was used.
            .occ => if (every) conn.present & ~w else if (!conn.stmt_occ) conn.txn_read & conn.present & ~w else if (fault.mutated("stmt-occ-no-read-set")) 0 else conn.read_touched & conn.present & ~w,
            .read => conn.present & ~w,
            .none => 0,
        };
        if (hooks and conn.txn == .occ and !conn.stmt_occ and conn.paged & conn.present & ~w & ~ro_txn != 0) {
            std.debug.print("cwal: the transaction read pages of members {x}, and counts only {x}\n", .{ conn.paged, ro_txn | w });
            conn.violation = true;
            conn.refused = .protocol;
            return 1;
        }
        const ro = ro_txn | conn.memberOpRead(w);
        // A cross-file commit without markers could not be recovered.
        if (@popCount(w) >= 2 and (conn.marker_num == 0 or conn.marker_mask != w) and !conn.replica and !fault.mutated("no-markers")) {
            conn.violation = true;
            conn.refused = .protocol;
            return 1;
        }
        conn.share = false;
        for (0..max_members) |m| {
            if (w & slotBit(m) == 0) continue;
            const plain = w == slotBit(m) and ro == 0 and conn.member_op == 0 and conn.prep_xid == null and !schema;
            conn.share = conn.mayShare(m, plain) catch |err| {
                conn.refused = if (err == error.Fenced) .fenced else .busy;
                return 1;
            };
        }
        if (conn.prep_xid == null and !schema and !conn.share and conn.soloCommit(w, ro, optimistic)) return conn.hooked(w, 0, true);
        const partial = several and (w | ro) & conn.present != conn.present;
        // A schema change that does not count every member waits for the
        // commits that do not either: each could come before the other.
        const single = schema and !every and conn.txn != .read and !fault.mutated("schema-change-unwaited");
        const deadline = monotonicNs() + conn.wait_ms * std.time.ns_per_ms;
        if (partial and conn.schemaWaits()) {
            conn.refused = .conflict;
            conn.schemaRefuses();
            conn.log("commit hook: a schema change waits", .{});
            return 1;
        }
        if (partial and !conn.settleSchemaChange()) return 1;
        if (schema) conn.restForOthers(deadline);
        // Once this commit's own entry is on the page, or it gave up.
        defer conn.endSchemaWait();
        if (single and !conn.awaitPartials(deadline)) return 1;
        if (optimistic and !fault.mutated("occ-no-read-validation")) {
            // A read-only member that a dead writer's commit still names
            // (window open, or fenced) would fail validation until some
            // handle took R[m] and ran the death check, which nothing
            // here would ever do: run it now. A live owner holds R[m] EX,
            // so the try fails and validation refuses as before.
            for (0..max_members) |m| {
                const b = slotBit(m);
                if (ro & b == 0 or (conn.r_ex | conn.r_sh) & b != 0 or !conn.deathCheckNeeded(m, false)) continue;
                conn.acquireR(m, false, false) catch |err| switch (err) {
                    error.Busy => continue,
                    error.Fenced => {
                        conn.refused = .fenced;
                        return 1;
                    },
                    else => {
                        conn.refused = .protocol;
                        return 1;
                    },
                };
            }
        }
        conn.pageLock();
        while (single and !fault.mutated("partial-fence-ignored") and marked(conn.view(), partial_flag) != null) {
            conn.pageUnlock();
            if (!conn.awaitPartials(deadline)) return 1;
            conn.pageLock();
        }
        const cur = conn.view();
        // A `remove` of a slot a prepared transaction holds (#407): its
        // images or its reads name that slot's store, and a store bound
        // there later would take them. Holds change only under the page
        // lock; a write hold needs R EX on the slot, which this commit's
        // read intent keeps off until it ends.
        if (MemberOp.kindOf(conn.member_op) == .remove and !fault.mutated("prep-remove-held-ok")) {
            const b = slotBit(MemberOp.slotOf(conn.member_op));
            for (cur.holds) |h| {
                if (h.state == 0 or (h.wmask | h.rmask) & b == 0) continue;
                conn.pageUnlock();
                conn.stats.prep_refusals += 1;
                conn.refused = .held;
                conn.log("commit hook: member {d} is held by a prepared transaction: no remove", .{MemberOp.slotOf(conn.member_op)});
                return 1;
            }
        }
        // A membership change since this handle's begin (#295) may have
        // removed or rerouted a member this transaction wrote or read
        // routing for (I5). Membership changes only in page updates, so
        // under the page lock it cannot change before this commit's window
        // opens.
        if (optimistic and !fault.mutated("occ-no-generation-check") and @atomicLoad(u64, &conn.snap.?.generation, .seq_cst) != conn.generation) {
            conn.pageUnlock();
            conn.refused = .conflict;
            conn.log("commit hook: membership generation changed", .{});
            return 1;
        }
        if (partial and ((cur.schema_gen != conn.cut_schema and !fault.mutated("schema-gen-unchecked")) or
            (marked(cur, schema_flag) != null and !fault.mutated("schema-mark-ignored"))))
        {
            conn.pageUnlock();
            conn.refused = .conflict;
            conn.schemaRefuses();
            conn.log("commit hook: a schema changed", .{});
            return 1;
        }
        if (optimistic and !fault.mutated("occ-no-read-validation")) {
            // A commit that waits for its shared sync counts too (#953): it can
            // become visible before this one does, and a reader in between
            // would see it without this one, which did not.
            const ignored = if (fault.mutated("group-read-unvalidated")) appendedOnly(cur) else 0;
            for (0..max_members) |m| {
                const b = slotBit(m);
                if (ro & b == 0) continue;
                var owned = false;
                for (cur.commit) |e| {
                    if (e.active != 0 and e.wmask & b & ~ignored != 0) owned = true;
                }
                if (conn.cut_win & b & ~ignored != 0 or cur.ver[m] != conn.cut_ver[m] or cur.win & b & ~ignored != 0 or cur.fence & b != 0 or owned) {
                    conn.pageUnlock();
                    conn.refused = .conflict;
                    conn.log("commit hook: read member {d} changed", .{m});
                    return 1;
                }
            }
            // Hold R[m] SH on read-only members until the windows close.
            for (0..max_members) |m| {
                const b = slotBit(m);
                if (ro & b == 0 or (conn.r_ex | conn.r_sh) & b != 0) continue;
                if (!conn.tryR(m, false)) {
                    conn.pageUnlock();
                    conn.refused = .busy;
                    return 1;
                }
                conn.r_sh |= b;
            }
        }
        // A statement's transaction (SQL text, no strategy) has no read set:
        // it may have read a fenced member as it was before the fenced
        // commit, and recovery after a crash can still keep that commit (a
        // single-member commit has no markers). Refuse it while any member
        // is fenced, as the single-writer engine refused every commit of a
        // broken set; a strategy's begin recovers the fence.
        const fence_hit = if (conn.txn == .none and !fault.mutated("statement-ignores-fence")) cur.fence & conn.present else cur.fence & w;
        if (fence_hit != 0) {
            conn.pageUnlock();
            conn.refused = .fenced;
            return 1;
        }
        const solo_quiet = @popCount(w) == 1 and fault.mutated("no-solo-window");
        const d = conn.pageBegin();
        for (0..max_members) |m| {
            if (w & slotBit(m) == 0 or solo_quiet) continue;
            if (conn.share) {
                // With commits below that wait for a sync, `hdr` stays at the
                // durable end.
                if (d.win & slotBit(m) == 0) d.hdr[m] = conn.share_hdr;
                d.win |= slotBit(m);
                continue;
            }
            d.win |= slotBit(m);
            conn.saveHeader(m, &d.hdr[m]) catch {};
        }
        const read_intent = conn.txn != .none and !fault.mutated("no-read-intent");
        const marks = (if (schema) schema_flag else 0) | (if (partial) partial_flag else 0);
        d.commit[conn.slot.?] = .{ .active = 1, .wmask = w, .rmask = if (read_intent) ro else 0, .op = conn.member_op | conn.prepFlag() | marks | (if (conn.share) shared_flag else 0), .tid = conn.tid, .num = conn.marker_num };
        conn.pageCommit(solo_quiet);
        conn.pageUnlock();
        const rc = conn.hooked(w, ro, false);
        conn.hook_marks = marks;
        return rc;
    }

    /// The schema cookie in member m's page 1 as SQLite has it now, with the
    /// transaction's own changes.
    fn schemaCookie(conn: *const Conn, m: usize) ?u32 {
        const cookie = zova_schema_cookie(conn.db.?, conn.schemas[m].ptr);
        return if (cookie < 0) null else @intCast(cookie);
    }

    /// SQLite helpers (`zova_sqlite.c`).
    extern fn zova_schema_cookie(db: *c.sqlite3, schema: [*:0]const u8) i64;
    extern fn zova_loading_schema(db: *c.sqlite3) c_int;

    /// Whether the open transaction changed the schema of a member it writes.
    /// TEMP tables are of no other handle's interest.
    fn changesSchema(conn: *const Conn, w: u32) bool {
        if (fault.mutated("schema-change-unmarked")) return false;
        if (fault.mutated("temp-schema-counted") and zova_schema_cookie(conn.db.?, "temp") > 0) return true;
        for (0..max_members) |m| {
            if (w & slotBit(m) == 0) continue;
            const base = conn.base_cookie[m] orelse return true;
            if (conn.schemaCookie(m) != base) return true;
        }
        return false;
    }

    const Marked = struct { entry: Entry, fenced: bool };

    /// A commit under way, or a fenced one, that carries `flag`.
    fn marked(d: *const volatile Data, flag: u32) ?Marked {
        for (0..max_writers) |w| {
            if (d.commit[w].active != 0 and d.commit[w].op & flag != 0) return .{ .entry = d.commit[w], .fenced = false };
        }
        if (d.fence == 0) return null;
        for (0..max_members) |i| {
            if (d.fenced[i].active != 0 and d.fenced[i].op & flag != 0) return .{ .entry = d.fenced[i], .fenced = true };
        }
        return null;
    }

    /// `marked` in the current version, lock-free.
    fn markedNow(conn: *Conn, flag: u32) ?Marked {
        const p = conn.snap.?;
        while (true) {
            const s1 = conn.evenSeq();
            const found = marked(&p.data[@atomicLoad(u64, &p.cur, .seq_cst) & 1], flag);
            if (@atomicRmw(u64, &p.seq, .Add, 0, .seq_cst) == s1) return found;
        }
    }

    /// Settle the commit of another handle whose entry names m, if its owner
    /// died: nobody else may ever need its members. Whether R[m] is held is
    /// only asked first, because a reservation of a live commit's member
    /// would refuse other writers. False if the owner lives.
    fn settleDead(conn: *Conn, m: usize) Error!bool {
        if (!conn.has(m) or (conn.r_ex | conn.r_sh) & slotBit(m) != 0) return false;
        if (fault.mutated("dead-mark-unsettled") or ofd.heldElsewhere(conn.lock_fd, rByte(m))) return false;
        conn.acquireR(m, false, false) catch |err| return if (err == error.Busy) false else err;
        conn.dropR(m);
        return true;
    }

    /// In the commit hook of a transaction that does not count every member:
    /// a schema change that a dead handle left is finished or undone. One
    /// that this cannot settle is a `Conflict`; the next begin recovers it.
    fn settleSchemaChange(conn: *Conn) bool {
        if (fault.mutated("schema-mark-ignored")) return true;
        const found = conn.markedNow(schema_flag) orelse return true;
        const settled = if (found.fenced) false else conn.settleDead(lowestSlot(found.entry.wmask)) catch false;
        if (!settled) conn.refused = .conflict;
        return settled;
    }

    /// In the commit hook of a schema change that does not count every
    /// member (`single`): wait until no commit marked `partial_flag` is under
    /// way. Each holds the reservations of its own members and needs only
    /// the page lock, so this cannot deadlock. A fenced one may still be
    /// completed, and only outside a transaction (`recoverPeer`). When
    /// another commit has taken the place of the first one, others could
    /// go on doing so: from then on no more of them start (`schema_wait`).
    /// They would fail after this change anyway.
    fn awaitPartials(conn: *Conn, deadline: u64) bool {
        var first: ?struct { m: usize, ver: u64 } = null;
        while (conn.markedNow(partial_flag)) |found| {
            const m = lowestSlot(found.entry.wmask);
            // A member's version rises when a commit on it ends.
            if (first) |f| {
                if (conn.pageVer(f.m) != f.ver) conn.markSchemaWait();
            } else first = .{ .m = m, .ver = conn.pageVer(m) };
            if (found.fenced) {
                if (fault.mutated("partial-fence-ignored")) return true;
                conn.refused = .peer_fence;
                conn.peer_fence = @intCast(m);
                return false;
            }
            const settled = conn.settleDead(m) catch |err| {
                if (err == error.Fenced) continue;
                conn.refused = .protocol;
                return false;
            };
            if (settled) continue;
            test_delay.hit("schema-waits");
            if (monotonicNs() > deadline) {
                conn.refused = .busy;
                return false;
            }
            os.sleepUs(100);
        }
        return true;
    }

    fn markSchemaWait(conn: *Conn) void {
        if (fault.mutated("schema-wait-unmarked")) return;
        const p = conn.snap.?;
        const now = monotonicNs();
        if (@atomicLoad(u64, &p.schema_wait, .seq_cst) > now + schema_wait_ns / 2) return;
        conn.schema_wait = now + schema_wait_ns;
        @atomicStore(u64, &p.schema_wait, conn.schema_wait, .seq_cst);
        test_delay.hit("schema-wait-marked");
    }

    /// Another waiter's mark stays; one that relied on this mark sets its own.
    fn endSchemaWait(conn: *Conn) void {
        if (conn.schema_wait == 0) return;
        if (!fault.mutated("schema-wait-kept")) _ = @cmpxchgStrong(u64, &conn.snap.?.schema_wait, conn.schema_wait, 0, .seq_cst, .seq_cst);
        conn.schema_wait = 0;
    }

    /// Whether a schema change of another handle waits for its turn.
    fn schemaWaits(conn: *Conn) bool {
        const until = @atomicLoad(u64, &conn.snap.?.schema_wait, .seq_cst);
        if (until == 0) return false;
        return until > monotonicNs() or fault.mutated("schema-wait-forever");
    }

    /// A schema change makes this transaction fail.
    fn schemaRefuses(conn: *Conn) void {
        @atomicStore(u32, &conn.snap.?.schema_refused, 1, .seq_cst);
    }

    /// In the commit hook of a schema change: without a pause, such commits
    /// would refuse every transaction of other files that runs beside them.
    /// If the last one refused any, this one waits until they had time to
    /// commit.
    fn restForOthers(conn: *Conn, deadline: u64) void {
        if (fault.mutated("schema-unrested")) return;
        const until = restUntil(@atomicLoad(u64, &conn.snap.?.schema_rest, .seq_cst), monotonicNs(), deadline);
        while (monotonicNs() < until) os.sleepUs(500);
    }

    /// At most half of the time left: the rest of it is for the commits that
    /// this one must then wait for (`awaitPartials`).
    pub fn restUntil(rest: u64, now: u64, deadline: u64) u64 {
        const left = deadline -| now;
        return @min(rest, now + schema_rest_ns, now + if (fault.mutated("schema-rest-whole")) left else left / 2);
    }

    /// Before a transaction: recover the fence that stopped the last commit.
    /// One that cannot be recovered now stops the next commit again.
    fn recoverPeer(conn: *Conn) void {
        const m = conn.peer_fence orelse return;
        if (c.sqlite3_get_autocommit(conn.db) == 0 or conn.writeRunning()) return;
        conn.peer_fence = null;
        conn.recoverFence(m) catch {};
    }

    /// After a rollback: roll back this handle's own failed commit in the
    /// files too. It can be whole there, and an open after this handle has
    /// closed would keep it.
    pub fn undoFailedCommit(conn: *Conn) void {
        const m = conn.own_fence orelse return;
        if (fault.mutated("failed-commit-left")) return;
        // If it can't be done now, the next transaction does it.
        conn.recoverFence(m) catch return;
        conn.own_fence = null;
        // A statement may have been prepared on what was undone since.
        if (conn.schemasStale()) conn.dropPrepared();
    }

    /// Before the close: a commit of this handle that failed is rolled back in
    /// the files as after the caller's rollback, or the next open can find it
    /// whole and keep it (#892).
    // badbox-ignore zig/read-kept-for-any-statement: it ends them all, also the ones that SQLite keeps for itself
    fn undoBeforeClose(conn: *Conn) void {
        if (conn.db == null or (conn.own_fence == null and !conn.in_commit) or fault.mutated("failed-commit-closed")) return;
        if (c.sqlite3_get_autocommit(conn.db) == 0) conn.rollBack();
        // A write that is open outside a transaction would be saved by a reset.
        if (conn.openWriter() != null) return;
        // Their reads of the failed commit would make the recovery wait.
        while (conn.openStatement()) |statement| _ = c.sqlite3_reset(statement);
        conn.endStatement();
        conn.undoFailedCommit();
    }

    /// `recoverPeer` for a statement that is a transaction of its own and
    /// was rolled back whole: whether it may run again.
    pub fn recoverPeerNow(conn: *Conn) bool {
        const m = conn.peer_fence orelse return false;
        conn.recoverFence(m) catch return false;
        conn.peer_fence = null;
        return true;
    }

    /// The commit hook approved a commit of w, validating ro.
    fn hooked(conn: *Conn, w: u32, ro: u32, solo: bool) c_int {
        conn.in_commit = true;
        conn.hook_w = w;
        conn.hook_ro = ro;
        conn.hook_solo = solo;
        conn.frame_seen = 0;
        conn.commit_frame = 0;
        conn.synced_any = false;
        conn.any_commit_frame = false;
        conn.log("commit hook w={x} ro={x} num={d} solo={}", .{ w, ro, conn.marker_num, solo });
        test_delay.hit("hook");
        if (conn.member_pause) |name| test_delay.hit(name);
        return 0;
    }

    /// Whether the commit of w can skip both page updates (#294): its set
    /// has one member, nothing on the page names it, and its header is
    /// saved in `solo_hdr`. Read lock-free under R[m] EX, which every
    /// commit on m holds, membership commits included.
    ///
    /// A window makes readers pin the header saved in it, so that they see
    /// a commit on every member at once and order it against single-member
    /// commits on other members; a commit on a set's only member needs
    /// neither: SQLite publishes one file at once. `ver` makes an
    /// optimistic transaction's first write to m refuse a commit since its
    /// cut, which SQLite does itself for one member (SQLITE_BUSY_SNAPSHOT);
    /// a one-member set has no read-only member to validate. A commit that
    /// dies on the way leaves no entry: its unpublished frames are
    /// SQLite's, overwritten by the next commit, as in plain WAL; one that
    /// fails discards them (`failedSolo`).
    ///
    /// A pending member (a bind between its grow and its activation) takes
    /// the full path. A grow takes no R[m], so one can land just after this
    /// check; its member is neither read nor written until the activation,
    /// which writes m too and so waits for this commit. A membership change
    /// since an optimistic transaction's cut takes the full path, which
    /// refuses it.
    fn soloCommit(conn: *Conn, w: u32, ro: u32, optimistic: bool) bool {
        if (@popCount(w) != 1 or ro != 0 or conn.member_op != 0 or fault.mutated("no-solo-window")) return false;
        const members = conn.pageMembers();
        if (members.pending != 0 or (members.present != w and !fault.mutated("solo-skip-any"))) return false;
        if (optimistic and members.generation != conn.generation) return false;
        const masks = conn.pageMasks();
        if (masks.fence != 0 or masks.win != 0) return false;
        conn.saveHeader(lowestSlot(w), &conn.solo_hdr) catch return false;
        return true;
    }

    /// The first FCNTL_COMMIT_PHASETWO of a commit: SQLite runs phase one
    /// (WAL frames, sync, wal-index update) for every member before phase
    /// two of any, so every member has published. Close the windows.
    fn phaseTwo(conn: *Conn) void {
        if (conn.mode != .cwal or !conn.in_commit) return;
        fault.event("phase-two");
        test_delay.hit("phase2");
        conn.queue.again = false;
        conn.stats.commits += 1;
        if (@popCount(conn.hook_w) >= 2) conn.stats.cross_commits += 1;
        if (conn.hook_solo) {
            conn.stats.solo_commits += 1;
            // This handle's own commit: its schema is still the last.
            if (std.mem.eql(u8, &conn.schema_hdr, &conn.solo_hdr)) conn.schema_hdr = conn.onlyHeader() orelse @splat(0);
            // A solo commit carries no membership change, so the value
            // needs no page update of its own.
            if (conn.replica) @atomicStore(u64, &conn.snap.?.repl.standby_applied_k, conn.replica_k, .seq_cst);
            conn.commitEnded();
        } else if (conn.prep_xid != null) {
            // Negative control of the wake-order check (#411): the WAL
            // hook's test point as if SQLite ran it before this phase.
            if (fault.mutated("wal-hook-before-hold")) test_delay.hit("repl-wal-hook");
            conn.preparePhaseTwo();
        } else conn.closeWindows(true);
        test_delay.hit("closed");
    }

    /// `phaseTwo` of a commit that shares its sync. An error makes SQLite roll
    /// back what it has of the commit, and the caller gets it.
    fn sharePhaseTwo(conn: *Conn) c_int {
        fault.event("phase-two");
        test_delay.hit("phase2");
        const rc = conn.shareCommit();
        if (rc == c.SQLITE_OK) {
            conn.queue.again = false;
            conn.stats.commits += 1;
        }
        test_delay.hit("closed");
        return rc;
    }

    fn closeWindows(conn: *Conn, bump: bool) void {
        const w = conn.hook_w;
        const quiet = @popCount(w) == 1 and fault.mutated("no-solo-window");
        conn.pageLock();
        const d = conn.pageBegin();
        for (0..max_members) |m| {
            if (w & slotBit(m) == 0) continue;
            if (bump) {
                // This handle's own commit: its schema is still the last.
                if (conn.schema_ver[m] == d.ver[m]) conn.schema_ver[m] += 1;
                d.ver[m] += 1;
                // SQLite reads its own commit from here on.
                conn.view_ver[m] = d.ver[m];
            }
            d.win &= ~slotBit(m);
        }
        if (bump and conn.hook_marks & schema_flag != 0) {
            // As `schema_ver`: its own change is no news to this handle.
            if (conn.cut_schema == d.schema_gen) conn.cut_schema +%= 1;
            if (conn.schemas_at) |*at| if (at.gen == d.schema_gen) {
                at.gen +%= 1;
            };
            if (!fault.mutated("schema-uncounted-owner")) countSchema(d, conn.hook_marks);
            const p = conn.snap.?;
            if (@atomicRmw(u32, &p.schema_refused, .Xchg, 0, .seq_cst) != 0) @atomicStore(u64, &p.schema_rest, monotonicNs() + schema_rest_ns, .seq_cst);
        }
        // The commit's membership change becomes visible with it (#295).
        const op = if (bump) conn.member_op else 0;
        const late = fault.mutated("generation-outside-window");
        if (!late) conn.applyMemberOp(op);
        if (bump and conn.replica) @atomicStore(u64, &conn.snap.?.repl.standby_applied_k, conn.replica_k, .seq_cst);
        d.commit[conn.slot.?] = .{};
        conn.pageCommit(quiet);
        conn.pageUnlock();
        if (late and op != 0) {
            test_delay.hit("op-late");
            conn.pageLock();
            _ = conn.pageBegin();
            conn.applyMemberOp(op);
            conn.pageCommit(false);
            conn.pageUnlock();
        }
        conn.commitEnded();
    }

    /// Whether the WAL file at `wal` is one of member `m`: its salts are those
    /// of the header that the window of the member's last commit saved (#827).
    /// False if nothing shows it: that commit started or restarted the WAL, or
    /// the member had none since a handle opened the set alone.
    pub fn hadWal(conn: *Conn, m: usize, wal: [:0]const u8) bool {
        if (conn.ended == .unknown) return false;
        const salts = walSalts(wal) orelse return false;
        return !std.mem.allEqual(u8, &salts, 0) and std.mem.eql(u8, &salts, conn.view().hdr[m][32..40]);
    }

    /// The salts of the WAL file at `path`; null if it has no frame.
    fn walSalts(path: [:0]const u8) ?[8]u8 {
        const fd = os.open(path, .{}) catch return null;
        defer os.close(fd);
        var header: [wal_header_size + 1]u8 = undefined;
        if (os.pread(fd, &header, header.len, 0) != header.len) return null;
        return header[16..24].*;
    }

    fn commitEnded(conn: *Conn) void {
        conn.in_commit = false;
        conn.hook_solo = false;
        // What it read was durable before its commit was.
        conn.stacking = false;
        // A statement's reservations whose write lock is gone.
        for (0..max_members) |m| {
            if (conn.stmt_r & slotBit(m) != 0 and conn.write_locked & slotBit(m) == 0) conn.dropR(m);
        }
    }

    fn rollbackHook(arg: ?*anyopaque) callconv(.c) void {
        const conn: *Conn = @ptrCast(@alignCast(arg.?));
        conn.rolled_back = true;
        if (conn.on_rollback) |told| told(conn.db.?);
        // What follows is not the transaction that declared it (#739).
        conn.declared = null;
        if (conn.tracking) |t| t.rollback(t.ctx);
        conn.failedCommit();
    }

    /// A commit the hook approved failed. A member that published cannot be
    /// taken back while other handles may read it: fence the footprint and
    /// keep the windows open. Otherwise truncate each write member's
    /// unpublished frames durably, and fence if that fails. A member that
    /// this handle has not reserved is another one's to write: it is neither
    /// truncated nor is its window closed.
    fn failedCommit(conn: *Conn) void {
        if (conn.in_commit) conn.markUndone(conn.endFailed());
    }

    /// `failedCommit` on the page and in the files. Returns the members that
    /// were published, and those of which that is not known.
    fn endFailed(conn: *Conn) u32 {
        conn.in_commit = false;
        if (conn.share) return conn.failedShare();
        const w = conn.hook_w & conn.mayTruncate();
        const foot = if (fault.mutated("fence-wset-only")) w else w | conn.hook_ro;
        const entry: Entry = .{ .active = 1, .wmask = w, .rmask = conn.hook_ro, .op = conn.member_op | conn.prepFlag() | conn.hook_marks, .tid = conn.tid, .num = conn.marker_num };
        if (conn.hook_solo) return conn.failedSolo(entry);
        conn.pageLock();
        defer conn.pageUnlock();
        var published: u32 = 0;
        for (0..max_members) |m| {
            if (w & slotBit(m) == 0) continue;
            var live: [48]u8 = undefined;
            conn.liveHeader(m, &live, true) catch {
                published |= slotBit(m);
                continue;
            };
            if (publishedSince(&live, &conn.view().hdr[m])) published |= slotBit(m);
        }
        conn.log("commit failed published={x}", .{published});
        if (published != 0 and !fault.mutated("no-fence-on-rollback")) {
            const d = conn.pageBegin();
            recordFence(d, entry, foot);
            conn.own_fence = @intCast(lowestSlot(w));
            d.commit[conn.slot.?] = .{};
            conn.pageCommit(false);
            conn.stats.fenced_failed += 1;
            return published;
        }
        var failed = false;
        if (!fault.mutated("no-truncate-on-failure")) {
            for (0..max_members) |m| {
                if (w & slotBit(m) == 0) continue;
                conn.discardUnpublished(m, &conn.view().hdr[m], conn.wal_copied & slotBit(m) != 0, "rollback") catch {
                    failed = true;
                };
            }
        }
        const d = conn.pageBegin();
        if (failed and !fault.mutated("no-rollback-broken")) {
            recordFence(d, entry, foot);
            conn.own_fence = @intCast(lowestSlot(w));
            conn.stats.fenced_failed += 1;
        } else {
            d.win &= ~w;
            conn.stats.truncated_failed += 1;
        }
        d.commit[conn.slot.?] = .{};
        conn.pageCommit(false);
        return published;
    }

    /// The members whose WAL a failed commit may shorten.
    fn mayTruncate(conn: *const Conn) u32 {
        return if (conn.alone_held or fault.mutated("unreserved-truncated")) ~@as(u32, 0) else conn.r_ex;
    }

    /// `failedCommit` of a one-member set's commit (`soloCommit`). One that
    /// published is whole and readers may have seen it: it stays, as a
    /// finished commit. Otherwise its frames are discarded durably. If its
    /// state is unknown or the discard fails, it is fenced as a windowed
    /// commit would be, with the header from before it.
    fn failedSolo(conn: *Conn, entry: Entry) u32 {
        conn.hook_solo = false;
        if (entry.wmask == 0) return 0;
        const m = lowestSlot(entry.wmask);
        var live: [48]u8 = undefined;
        const known = if (conn.liveHeader(m, &live, true)) |_| true else |_| false;
        if (known and publishedSince(&live, &conn.solo_hdr)) {
            conn.log("one-member commit failed after it published", .{});
            return 0;
        }
        if (known) {
            if (fault.mutated("no-truncate-on-failure")) return 0;
            if (conn.discardUnpublished(m, &conn.solo_hdr, conn.wal_copied & slotBit(m) != 0, "rollback")) |_| {
                conn.stats.truncated_failed += 1;
                return 0;
            } else |_| if (fault.mutated("no-rollback-broken")) return 0;
        }
        conn.log("one-member commit failed, fenced", .{});
        conn.pageLock();
        defer conn.pageUnlock();
        const d = conn.pageBegin();
        d.win |= entry.wmask;
        d.hdr[m] = conn.solo_hdr;
        recordFence(d, entry, entry.wmask);
        conn.own_fence = @intCast(m);
        conn.pageCommit(false);
        conn.stats.fenced_failed += 1;
        return if (known) 0 else entry.wmask;
    }

    /// Main's live wal-index header, which every commit to main changes.
    /// Null while it is not readable, as before the first read after a crash.
    pub fn mainHeader(conn: *Conn) ?[48]u8 {
        var header: [48]u8 = undefined;
        conn.liveHeader(0, &header, false) catch return null;
        return header;
    }

    /// Drop the schema that this handle prepared. The next begin does it too
    /// (`schemas_raw`), also if this fails, but SQLite looks the names of a
    /// statement up before that. While a statement is open that still reads
    /// what was prepared, SQLite can only load the same again.
    fn dropPrepared(conn: *Conn) void {
        if (fault.mutated("prepare-drops-late")) return;
        conn.schemas_held = conn.readsUnknown() and !fault.mutated("query-keeps-schema");
        // The caller may still ask why its own statement was refused.
        const refused = conn.refused;
        defer conn.refused = refused;
        conn.dropSchemas() catch {};
    }

    /// Before `VACUUM` of one member on this writer. `sqlite3RunVacuum`
    /// commits through the b-tree layer, so the commit hook never runs: take
    /// R[s] EX on every member and open every member's window here, as the
    /// hook would for a commit of the whole set, so the frame guard accepts
    /// the commit frame. Its `ATTACH` of `vacuum_db` bypasses the
    /// authorizer. `VACUUM INTO` writes only its output file, which is no
    /// member, so it needs only the bypass (`commits = false`). Call
    /// `endVacuum` once the statement has run.
    pub fn beginVacuum(conn: *Conn, commits: bool) Error!void {
        if (conn.role != .writer) return error.Sqlite;
        if (conn.writeRunning()) return error.Busy;
        if (!commits) {
            // It copies each table from the root page SQLite has cached.
            if (conn.schemasStale()) try conn.settleSchemas();
            conn.internal = true;
            return;
        }
        if (c.sqlite3_get_autocommit(conn.db) == 0) return error.Sqlite;
        _ = conn.releaseDecided(conn.present);
        conn.resetTxn();
        try conn.acquireDeclared(conn.present, conn.present);
        if (conn.schemasStale()) {
            conn.releaseAll();
            try conn.settleSchemas();
            conn.resetTxn();
            try conn.acquireDeclared(conn.present, conn.present);
        }
        conn.decl_w = conn.present;
        conn.txn = .declared;
        conn.internal = true;
        conn.pageLock();
        const d = conn.pageBegin();
        for (0..max_members) |m| {
            if (!conn.has(m)) continue;
            d.win |= slotBit(m);
            conn.saveHeader(m, &d.hdr[m]) catch {};
        }
        d.commit[conn.slot.?] = .{ .active = 1, .wmask = conn.present };
        conn.pageCommit(false);
        conn.pageUnlock();
        conn.in_commit = true;
        conn.hook_w = conn.present;
        conn.hook_ro = 0;
        // It moves pages; every schema says the same as before.
        conn.hook_marks = 0;
        conn.any_commit_frame = false;
    }

    /// After `beginVacuum`. Phase two has closed the windows of a commit
    /// that finished; end one the statement stopped before or during its
    /// commit.
    pub fn endVacuum(conn: *Conn) void {
        conn.internal = false;
        if (conn.in_commit) {
            if (conn.any_commit_frame) conn.failedCommit() else conn.closeWindows(false);
        }
        if (c.sqlite3_get_autocommit(conn.db) != 0 and !conn.write_open) {
            conn.releaseAll();
            conn.resetTxn();
        }
    }

    // -- Prepared transactions (#401) ------------------------------------------------
    //
    // A prepare is a declared transaction's commit that never becomes
    // visible. Its markers are forced (one member too), it opens windows
    // (no solo path), its entry carries `prep_flag`, and its commit frames
    // reach the disk with a wrong salt-1 (`writeThrough`), so no WAL
    // recovery accepts them. In phase two (`preparePhaseTwo`) it reserves a
    // hold, reads back the frames between each window's saved header and
    // the live one (the last image of each page, the commit frame's
    // database size), writes them to its sidecar `<main>-prep/<xid>.zprep`
    // (temp file, fsync, rename, directory fsync), rolls every member back
    // to its saved header (`rollBackMember`), and installs the hold and
    // closes the windows in one page update, without a version bump, while
    // this handle still holds the reservations. A dead or failed prepare's
    // entry is always rolled back; its reserved hold stays only if its
    // sidecar is durable (`settleReserved`).
    //
    // A held member admits no R EX but its resolver's. `resolveOutcome`
    // records the decision durably on the prepare's lowest write member
    // (a commit applies the images, which carry the committed outcome row
    // and the prepare's markers; an abort inserts an aborted row), then
    // removes the sidecar, then releases the hold. A hold whose sidecar is
    // gone was resolved. After the last handle closes or dies, the next
    // opener rebuilds the holds from the sidecars (`rebuildHolds`).
    //
    // Public through `Database.prepareTransaction` and its siblings (#410),
    // which add the replication refusal and the public errors.

    /// `prepare`'s errors beyond `Error`: `Misuse`, no open declared
    /// transaction that wrote a member, an all-zero id, a member without
    /// the outcome table, or a replication standby; `Duplicate`, the id
    /// is held, has a live sidecar, or has an outcome recorded on a member
    /// the transaction wrote (local and best effort: ids are never reused,
    /// and nothing checks other installations or forgotten ids).
    pub const PrepareError = Error || error{ Misuse, Duplicate };

    fn prepFlag(conn: *const Conn) u32 {
        if (conn.prep_xid == null or fault.mutated("prep-no-flag")) return 0;
        return prep_flag;
    }

    fn recomputeHoldMask(d: *Data) void {
        var mask: u32 = 0;
        for (d.holds) |h| {
            if (h.state == 2) mask |= h.wmask | h.rmask;
        }
        d.hold_mask = mask;
    }

    /// Under the page lock: whether a prepared transaction's hold refuses
    /// R[m] EX. Only a resolver's own hold is exempt. Another prepare's
    /// hold on a resolver's write member is an `overlap`: the read-hold
    /// rule (`prepare`, #403, D-4) keeps another prepare's read hold off a
    /// write-held member, and R[m] EX keeps a second write hold off it.
    fn heldByPrepare(conn: *Conn, m: usize) HoldCheck {
        if (conn.hold_exempt) return .free;
        const b = slotBit(m);
        const v = conn.view();
        if (v.hold_mask & b == 0) return .free;
        var held = false;
        var own_write = false;
        for (v.holds) |h| {
            if (h.state != 2 or (h.wmask | h.rmask) & b == 0) continue;
            if (conn.resolve_xid) |x| if (std.mem.eql(u8, &h.xid, &x)) {
                if (h.wmask & b != 0) own_write = true;
                continue;
            };
            held = true;
        }
        if (!held) return .free;
        if (!own_write) return .held;
        // Round two's rule let a resolver write over other prepares' read
        // holds, which allowed the cycle B->A->C->B.
        return if (fault.mutated("prep-read-held-ok")) .free else .overlap;
    }

    const HoldCheck = enum { free, held, overlap };

    /// The id of a prepared transaction whose hold refuses a write of `m`
    /// now, or null.
    pub fn preparedHolder(conn: *Conn, m: usize) ?Xid {
        for (conn.holdsNow()) |h| {
            if (h.state == 2 and (h.wmask | h.rmask) & slotBit(m) != 0) return h.xid;
        }
        return null;
    }

    fn holdOf(holds: *const [max_holds]Hold, xid: *const Xid) ?usize {
        for (holds, 0..) |h, i| {
            if (h.state != 0 and std.mem.eql(u8, &h.xid, xid)) return i;
        }
        return null;
    }

    /// The holds as the current page has them.
    pub fn holdsNow(conn: *Conn) [max_holds]Hold {
        conn.pageLock();
        defer conn.pageUnlock();
        return conn.view().holds;
    }

    // ZPREP v1, the prepared sidecar: little-endian; a 96-byte header, one
    // 64-byte record per write member in slot order, each followed by its
    // images (page number, page), then CRC-32C of everything before it.
    // The id, marker number, masks, main's installation identity (device,
    // inode and birth time), and per
    // write member its store identity (#407) and base identity (#405),
    // then its images.
    pub const sidecar_magic = "ZOVAPREP";
    pub const sidecar_version: u32 = 1;
    pub const sidecar_header_size = 96;
    pub const sidecar_member_size = 64;
    pub const sidecar_dir_suffix = "-prep";
    pub const sidecar_ext = ".zprep";

    pub const Sidecar = struct {
        xid: Xid,
        num: u64,
        wmask: u32,
        rmask: u32,
        /// Main's device, inode and birth time (`FileId.btime`, 0 if not
        /// reported) when it was prepared.
        install_dev: u64,
        install_ino: u64,
        install_btime: u64,
        bytes: []u8,
        members: [max_members]SidecarMember = undefined,
        nmembers: usize = 0,

        pub fn deinit(sc: *Sidecar) void {
            std.heap.c_allocator.free(sc.bytes);
        }

        /// The part of the prepare outside the members in `lost` (#630), as
        /// a view of the same bytes, which `sc` still owns.
        pub fn without(sc: *const Sidecar, lost: u32) Sidecar {
            var rest = sc.*;
            rest.wmask &= ~lost;
            rest.rmask &= ~lost;
            rest.nmembers = 0;
            for (sc.members[0..sc.nmembers]) |m| {
                if (lost & slotBit(m.slot) != 0) continue;
                rest.members[rest.nmembers] = m;
                rest.nmembers += 1;
            }
            return rest;
        }
    };
    pub const SidecarMember = struct { slot: u32, page_size: u32, ntrunc: u32, npages: u32, offset: usize, store: [16]u8 = @splat(0), base: BaseIdentity = .{} };

    /// A ZPREP v1 header: `wmask` has one member record per bit, and
    /// `install` is main's installation.
    pub fn encodeSidecarHead(out: *[sidecar_header_size]u8, xid: *const Xid, num: u64, wmask: u32, rmask: u32, install: FileId) void {
        @memset(out, 0);
        @memcpy(out[0..8], sidecar_magic);
        std.mem.writeInt(u32, out[8..12], sidecar_version, .little);
        std.mem.writeInt(u32, out[12..16], sidecar_header_size, .little);
        @memcpy(out[16..32], xid);
        std.mem.writeInt(u64, out[32..40], num, .little);
        std.mem.writeInt(u32, out[40..44], wmask, .little);
        std.mem.writeInt(u32, out[44..48], rmask, .little);
        std.mem.writeInt(u32, out[48..52], @popCount(wmask), .little);
        std.mem.writeInt(u64, out[56..64], install.dev, .little);
        std.mem.writeInt(u64, out[64..72], install.ino, .little);
        std.mem.writeInt(u64, out[72..80], install.btime, .little);
    }

    /// A ZPREP v1 member record; `m.offset` is not part of it.
    pub fn encodeSidecarMember(out: *[sidecar_member_size]u8, m: *const SidecarMember) void {
        std.mem.writeInt(u32, out[0..4], m.slot, .little);
        std.mem.writeInt(u32, out[4..8], m.page_size, .little);
        std.mem.writeInt(u32, out[8..12], m.ntrunc, .little);
        std.mem.writeInt(u32, out[12..16], m.npages, .little);
        @memcpy(out[16..32], &m.store);
        m.base.store(out);
    }

    /// A write member's base identity (#405, X2, decision D-3): a check
    /// that a prepare's images still fit the base they were taken on, not
    /// a detector of every write since. Reservations (the hold and the
    /// read-hold rule) keep a held member's base unchanged; this catches a
    /// base changed outside them (a write before a restarted set rebuilt
    /// its holds, a promotion) before the images are applied over it.
    ///
    /// The base page count; page 1's freelist trunk, freelist count and
    /// schema cookie; and a 128-bit hash (BLAKE3, truncated) over the base
    /// content of every page the images replace or remove, in ascending
    /// order, each as its page number (4 bytes, little endian) and its
    /// bytes (`basePages`), page 1 without its change counter fields
    /// (`BaseHasher`). Pages past the base count (newly allocated)
    /// have no base and are not hashed: resolution requires the count
    /// unchanged. Every field is logical page content (the newest
    /// committed version, through SQLite's pager or the CWAL VFS), so
    /// checkpoints of any mode and the protection bytes of a
    /// replication-enabled set do not change it.
    pub const BaseIdentity = struct {
        pages: u32 = 0,
        trunk: u32 = 0,
        free: u32 = 0,
        cookie: u32 = 0,
        hash: [16]u8 = @splat(0),

        /// Record bytes 32..64 of a ZPREP v1 member record.
        fn store(id: *const BaseIdentity, rec: *[sidecar_member_size]u8) void {
            std.mem.writeInt(u32, rec[32..36], id.pages, .little);
            std.mem.writeInt(u32, rec[36..40], id.trunk, .little);
            std.mem.writeInt(u32, rec[40..44], id.free, .little);
            std.mem.writeInt(u32, rec[44..48], id.cookie, .little);
            @memcpy(rec[48..64], &id.hash);
        }

        fn load(rec: *const [sidecar_member_size]u8) BaseIdentity {
            return .{
                .pages = std.mem.readInt(u32, rec[32..36], .little),
                .trunk = std.mem.readInt(u32, rec[36..40], .little),
                .free = std.mem.readInt(u32, rec[40..44], .little),
                .cookie = std.mem.readInt(u32, rec[44..48], .little),
                .hash = rec[48..64].*,
            };
        }

        fn eql(a: *const BaseIdentity, b: *const BaseIdentity) bool {
            return a.pages == b.pages and a.trunk == b.trunk and a.free == b.free and a.cookie == b.cookie and std.mem.eql(u8, &a.hash, &b.hash);
        }

        /// Page 1's fields, from its content.
        fn setHeader(id: *BaseIdentity, page1: []const u8) void {
            id.trunk = std.mem.readInt(u32, page1[32..36], .big);
            id.free = std.mem.readInt(u32, page1[36..40], .big);
            id.cookie = std.mem.readInt(u32, page1[40..44], .big);
        }
    };

    /// The pages a member's base identity hashes, in ascending order:
    /// the images' pages within the base count `pages` (`images`,
    /// ascending, each at most `ntrunc`), then those the images' final
    /// size `ntrunc` removes. SQLite's pending-byte page holds no data.
    fn basePages(images: []const u32, ntrunc: u32, pages: u32, page_size: u32, out: *std.ArrayList(u32)) Error!void {
        const gpa = std.heap.c_allocator;
        const pending: u32 = @intCast(0x40000000 / @as(u64, page_size) + 1);
        for (images) |p| {
            if (p <= pages and p != pending) out.append(gpa, p) catch return error.Io;
        }
        var p = ntrunc + 1;
        while (p <= pages) : (p += 1) {
            if (p != pending) out.append(gpa, p) catch return error.Io;
        }
    }

    /// The base identity's hash (#405): the bytes of every hashed page in
    /// ascending page order, then each page's number (4, little endian) in
    /// the same order; the first 16 bytes of the BLAKE3 output. Prepare
    /// (`baseIdentityAt`) and resolution (`baseIdentityNow`) both use it.
    /// The pages come first so that each starts on a BLAKE3 chunk
    /// boundary: a number before each page made hashing about 3x slower
    /// (#450).
    ///
    /// Page 1's bytes 24-27 (file change counter) and 92-99
    /// (version-valid-for and SQLite version number) count as zero: they
    /// say which connection wrote last, and a standby's apply sets its own
    /// (docs/replication-format.md), so a promoted standby would refuse a
    /// prepare whose base it holds (#416, decision 1). Every other byte is
    /// hashed as it is.
    pub const BaseHasher = struct {
        h: std.crypto.hash.Blake3 = .init(.{}),

        pub fn page(b: *BaseHasher, pgno: u32, bytes: []const u8) void {
            if (pgno != 1 or fault.mutated("base-hash-raw-counters")) return b.h.update(bytes);
            // One BLAKE3 chunk, so that the rest starts on a boundary.
            var head: [1024]u8 = undefined;
            const n = @min(head.len, bytes.len);
            @memcpy(head[0..n], bytes[0..n]);
            @memset(head[24..28], 0);
            @memset(head[92..100], 0);
            b.h.update(head[0..n]);
            b.h.update(bytes[n..]);
        }

        /// `pgnos`: the numbers of the pages passed to `page`, in order.
        pub fn final(b: *BaseHasher, pgnos: []const u32, out: *[16]u8) void {
            if (!fault.mutated("base-hash-no-pgno")) for (pgnos) |pgno| {
                var pg: [4]u8 = undefined;
                std.mem.writeInt(u32, &pg, pgno, .little);
                b.h.update(&pg);
            };
            b.h.final(out);
        }
    };

    /// In phase two of a prepare, before the rollback: member m's base
    /// identity at its saved header `saved`. A base page is the newest
    /// frame of the saved WAL generation at or below the saved mxFrame
    /// (the wal-index's own lookup), else the database file's copy read
    /// through the CWAL VFS. A WAL the commit restarted held no frame that
    /// the database file lacked.
    fn baseIdentityAt(conn: *Conn, m: usize, saved: *const [48]u8, same_gen: bool, wal_fd: c_int, page_size: u32, images: []const u32, ntrunc: u32) Error!BaseIdentity {
        const gpa = std.heap.c_allocator;
        const f = conn.member_db[m] orelse return error.ProtocolViolation;
        var id: BaseIdentity = .{};
        if (hdrMx(saved) > 0) {
            id.pages = hdrPages(saved);
        } else {
            var size: c.sqlite3_int64 = 0;
            if (realMethods(f).xFileSize.?(f.real, &size) != c.SQLITE_OK) return error.Io;
            id.pages = @intCast(@divTrunc(size, page_size));
        }
        const page = gpa.alloc(u8, page_size) catch return error.Io;
        defer gpa.free(page);
        var set: std.ArrayList(u32) = .empty;
        defer set.deinit(gpa);
        try basePages(images, ntrunc, id.pages, page_size, &set);
        var h: BaseHasher = .{};
        var header_read = false;
        for (set.items) |p| {
            try conn.readBase(f, saved, same_gen, wal_fd, p, page);
            h.page(p, page);
            if (p == 1) {
                id.setHeader(page);
                header_read = true;
            }
        }
        if (!header_read and id.pages > 0) {
            try conn.readBase(f, saved, same_gen, wal_fd, 1, page);
            id.setHeader(page);
        }
        h.final(set.items, &id.hash);
        return id;
    }

    fn readBase(conn: *Conn, f: *File, saved: *const [48]u8, same_gen: bool, wal_fd: c_int, pgno: u32, out: []u8) Error!void {
        _ = conn;
        const page_size: i64 = @intCast(out.len);
        if (same_gen) if (try walIndexFrame(f, pgno, hdrMx(saved))) |frame| {
            const off: i64 = wal_header_size + @as(i64, frame - 1) * (wal_frame_header_size + page_size) + wal_frame_header_size;
            if (os.pread(wal_fd, out.ptr, out.len, off) != out.len) return error.Io;
            return;
        };
        const rc = ioRead(@ptrCast(f), out.ptr, @intCast(out.len), @as(i64, pgno - 1) * page_size);
        if (rc != c.SQLITE_OK and rc != c.SQLITE_IOERR_SHORT_READ) return error.Io;
    }

    /// In the resolver's declared transaction, before the images are
    /// applied: member `sm`'s identity now, through SQLite's pager.
    fn baseIdentityNow(conn: *Conn, sc: *const Sidecar, sm: *const SidecarMember) Error!BaseIdentity {
        const gpa = std.heap.c_allocator;
        const schema = conn.schemas[sm.slot];
        var id: BaseIdentity = .{ .pages = try conn.pageCount(sm.slot) };
        // A count that moved already fails the check; the hash of the
        // recorded pages is only read when they all exist.
        if (id.pages != sm.base.pages) return id;
        const page = gpa.alloc(u8, sm.page_size) catch return error.Io;
        defer gpa.free(page);
        var images: std.ArrayList(u32) = .empty;
        defer images.deinit(gpa);
        var off = sm.offset;
        for (0..sm.npages) |_| {
            images.append(gpa, std.mem.readInt(u32, sc.bytes[off..][0..4], .little)) catch return error.Io;
            off += 4 + sm.page_size;
        }
        var set: std.ArrayList(u32) = .empty;
        defer set.deinit(gpa);
        try basePages(images.items, sm.ntrunc, id.pages, sm.page_size, &set);
        var h: BaseHasher = .{};
        for (set.items) |p| {
            if (zova_page_read(conn.db, schema.ptr, p, page.ptr, @intCast(page.len)) != c.SQLITE_OK) return error.Io;
            h.page(p, page);
        }
        h.final(set.items, &id.hash);
        if (id.pages > 0) {
            if (zova_page_read(conn.db, schema.ptr, 1, page.ptr, @intCast(page.len)) != c.SQLITE_OK) return error.Io;
            id.setHeader(page);
        }
        return id;
    }

    /// Resolution's base check (#405): every write member's identity now
    /// equals the one its prepare recorded. A mismatch is an invariant
    /// violation (coordinator condition C6), never an abort: nothing is
    /// applied, the hold stays for investigation, and the resolution
    /// fails with `MemberChanged`.
    fn checkBase(conn: *Conn, sc: *const Sidecar) Error!void {
        for (sc.members[0..sc.nmembers]) |*sm| {
            const now = try conn.baseIdentityNow(sc, sm);
            if (!now.eql(&sm.base)) {
                conn.log("prepared {x}: member {d}'s base changed since the prepare (pages {d} -> {d})", .{ &sc.xid, sm.slot, sm.base.pages, now.pages });
                conn.stats.base_mismatches += 1;
                return error.MemberChanged;
            }
        }
    }

    fn hexXid(xid: *const Xid) [32]u8 {
        return std.fmt.bytesToHex(xid.*, .lower);
    }

    pub fn sidecarDir(buf: []u8, main_path: []const u8) Error![:0]u8 {
        return bufPrintZ(buf, "{s}" ++ sidecar_dir_suffix, .{main_path}) catch error.Io;
    }

    pub const retired_ext = ".zprep-retired";

    /// The retired sidecar of `xid` (#411, decisions 7.5 point 2): renamed
    /// from the live one on a replication-enabled set, never rewritten.
    pub fn retiredSidecarPath(buf: []u8, main_path: []const u8, xid: *const Xid) Error![:0]u8 {
        const hex = hexXid(xid);
        return bufPrintZ(buf, "{s}" ++ sidecar_dir_suffix ++ "/{s}" ++ retired_ext, .{ main_path, @as([]const u8, &hex) }) catch error.Io;
    }

    pub fn sidecarPath(buf: []u8, main_path: []const u8, xid: *const Xid, tmp: bool) Error![:0]u8 {
        const hex = hexXid(xid);
        return bufPrintZ(buf, "{s}" ++ sidecar_dir_suffix ++ "/{s}" ++ sidecar_ext ++ "{s}", .{ main_path, @as([]const u8, &hex), if (tmp) ".tmp" else "" }) catch error.Io;
    }

    /// Why a sidecar that may exist was not read (#416). `Io`: it could not
    /// be read now (no descriptor, no memory, an I/O error), which says
    /// nothing about the prepare: ask again. `ProtocolViolation`: the file
    /// is there and is not a valid ZPREP v1 file for its id.
    pub const SidecarError = error{ Io, ProtocolViolation };

    /// Read and check the sidecar of `xid`. Null only if there is no such
    /// file. Nobody may take an error for that: an unreadable sidecar is
    /// still a vote.
    pub fn readSidecar(main_path: []const u8, xid: *const Xid) SidecarError!?Sidecar {
        var buf: [1100]u8 = undefined;
        const path = sidecarPath(&buf, main_path, xid, false) catch return error.Io;
        return readSidecarAt(path, xid);
    }

    fn readSidecarAt(path: [:0]const u8, xid: ?*const Xid) SidecarError!?Sidecar {
        return readSidecarFile(path, xid) catch |err| {
            // Test mutation: every failure reads as "no such file".
            if (fault.mutated("prep-unreadable-absent")) return null;
            return err;
        };
    }

    /// Open a sidecar to read it. Tests fail it as a process out of
    /// descriptors.
    fn openSidecar(path: [:0]const u8) os.Error!c_int {
        if (fault.shouldFail("prep-sidecar-open")) return error.Io;
        return os.open(path, .{});
    }

    fn readSidecarFile(path: [:0]const u8, xid: ?*const Xid) SidecarError!?Sidecar {
        const fd = openSidecar(path) catch |err| return if (err == error.NotFound) null else error.Io;
        defer os.close(fd);
        const size = fileSize(fd) orelse return error.Io;
        if (size < sidecar_header_size + 4) return error.ProtocolViolation;
        if (fault.shouldFail("prep-sidecar-alloc")) return error.Io;
        const bytes = std.heap.c_allocator.alloc(u8, @intCast(size)) catch return error.Io;
        var ok = false;
        defer if (!ok) std.heap.c_allocator.free(bytes);
        var done: usize = 0;
        while (done < bytes.len) {
            const n = if (fault.shouldFail("prep-sidecar-read")) -1 else os.pread(fd, bytes[done..].ptr, bytes.len - done, done);
            if (n < 0) return error.Io;
            if (n == 0) return error.ProtocolViolation;
            done += @intCast(n);
        }
        const body = bytes[0 .. bytes.len - 4];
        if (std.hash.crc.@"CRC-32/ISCSI".hash(body) != std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little)) return error.ProtocolViolation;
        if (!std.mem.eql(u8, body[0..8], sidecar_magic)) return error.ProtocolViolation;
        if (std.mem.readInt(u32, body[8..12], .little) != sidecar_version) return error.ProtocolViolation;
        if (std.mem.readInt(u32, body[12..16], .little) != sidecar_header_size) return error.ProtocolViolation;
        var sc: Sidecar = .{
            .xid = body[16..32].*,
            .num = std.mem.readInt(u64, body[32..40], .little),
            .wmask = std.mem.readInt(u32, body[40..44], .little),
            .rmask = std.mem.readInt(u32, body[44..48], .little),
            .install_dev = std.mem.readInt(u64, body[56..64], .little),
            .install_ino = std.mem.readInt(u64, body[64..72], .little),
            .install_btime = std.mem.readInt(u64, body[72..80], .little),
            .bytes = bytes,
        };
        if (xid) |want| if (!std.mem.eql(u8, &sc.xid, want)) return error.ProtocolViolation;
        const n = std.mem.readInt(u32, body[48..52], .little);
        if (n != @popCount(sc.wmask) or n == 0) return error.ProtocolViolation;
        var off: usize = sidecar_header_size;
        for (0..n) |k| {
            if (off + sidecar_member_size > body.len) return error.ProtocolViolation;
            const r = body[off..][0..sidecar_member_size];
            const m: SidecarMember = .{
                .slot = std.mem.readInt(u32, r[0..4], .little),
                .page_size = std.mem.readInt(u32, r[4..8], .little),
                .ntrunc = std.mem.readInt(u32, r[8..12], .little),
                .npages = std.mem.readInt(u32, r[12..16], .little),
                .offset = off + sidecar_member_size,
                .store = r[16..32].*,
                .base = BaseIdentity.load(r),
            };
            if (m.slot >= max_members or sc.wmask & slotBit(m.slot) == 0 or m.page_size < 512 or m.page_size > 65536) return error.ProtocolViolation;
            if (k > 0 and m.slot <= sc.members[k - 1].slot) return error.ProtocolViolation;
            off = m.offset + @as(usize, m.npages) * (4 + @as(usize, m.page_size));
            if (off > body.len) return error.ProtocolViolation;
            sc.members[k] = m;
        }
        sc.nmembers = n;
        if (off != body.len) return error.ProtocolViolation;
        ok = true;
        return sc;
    }

    /// The ids of the live sidecars in `<main>-prep`, at most `out.len`;
    /// returns how many there are (which may exceed `out.len`). With
    /// `remove_tmp` (no other handle has the set open), a leftover temp
    /// file of a prepare that never renamed it is removed.
    pub fn liveSidecars(main_path: []const u8, out: []Xid, remove_tmp: bool) Error!usize {
        return scanSidecars(main_path, out, remove_tmp, null);
    }

    /// Retired prepared resources, for `zova info` and `zova doctor`
    /// (#410, #411): the ids with a `.zprep.tmp` leftover (a prepare that
    /// failed before its sidecar's rename, removed by the next opener that
    /// has the set alone) or a `.zprep-retired` file (a resolved prepare's
    /// sidecar), each id once even if it has both. Never a live `.zprep`
    /// sidecar: outstanding prepares are not retired. Diagnostic only:
    /// deletion follows the durable resolution and export-pin rules
    /// (`deleteRetired`), never this count.
    pub fn retiredSidecars(main_path: []const u8) Error!usize {
        var retired: usize = 0;
        _ = try scanSidecars(main_path, &.{}, false, &retired);
        return retired;
    }

    fn scanSidecars(main_path: []const u8, out: []Xid, remove_tmp: bool, retired: ?*usize) Error!usize {
        var dir_buf: [1100]u8 = undefined;
        var private: os.PathBuf = undefined;
        const dir = try sidecarDir(&dir_buf, main_path);
        const io = std.Io.Threaded.global_single_threaded.io();
        var handle = std.Io.Dir.cwd().openDir(io, std.mem.span(private_files.at(dir, &private) catch return error.Io), .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return error.Io,
        };
        defer handle.close(io);
        var iterator = handle.iterate();
        var count: usize = 0;
        while (iterator.next(io) catch return error.Io) |entry| {
            const name = entry.name;
            if (name.len < 32 + sidecar_ext.len) continue;
            var xid: Xid = undefined;
            _ = std.fmt.hexToBytes(&xid, name[0..32]) catch continue;
            if (!std.mem.eql(u8, &hexXid(&xid), name[0..32])) continue;
            const rest = name[32..];
            if (std.mem.eql(u8, rest, retired_ext)) {
                if (retired) |r| r.* += 1;
                continue;
            }
            if (std.mem.eql(u8, rest, sidecar_ext ++ ".tmp")) {
                // Counted with its id's retired file when there is one.
                if (retired) |r| {
                    var buf: [1100]u8 = undefined;
                    const other = retiredSidecarPath(&buf, main_path, &xid) catch return error.Io;
                    if (!os.exists(other)) r.* += 1;
                }
                if (!remove_tmp) continue;
                var buf: [1100]u8 = undefined;
                const tmp = bufPrintZ(&buf, "{s}/{s}", .{ dir, name }) catch return error.Io;
                os.unlink(tmp) catch {};
                continue;
            }
            if (!std.mem.eql(u8, rest, sidecar_ext)) continue;
            if (count < out.len) out[count] = xid;
            count += 1;
        }
        return count;
    }

    /// Whether `xid`'s live sidecar was prepared on main's installation as
    /// it is now: the device, inode and birth time its header records are
    /// main's. Null if there is no such file. `Io` if the header or main's
    /// identity cannot be read now. An invalid header is left to the opener
    /// that rebuilds the holds, which refuses an invalid sidecar. A file-level
    /// copy of the set, a restore, or a move across file systems changes
    /// main's identity; a rename of its directory does not. The birth time
    /// tells a file created in place of main from main where the file
    /// system reuses the inode number at once, as ext4 does.
    pub fn sidecarInstalled(main_path: []const u8, xid: *const Xid) error{Io}!?bool {
        var buf: [1100]u8 = undefined;
        const path = sidecarPath(&buf, main_path, xid, false) catch return error.Io;
        const fd = openSidecar(path) catch |err| {
            if (err == error.NotFound) return null;
            return if (fault.mutated("prep-install-unread-here")) true else error.Io;
        };
        defer os.close(fd);
        var head: [sidecar_header_size]u8 = undefined;
        const n = os.pread(fd, &head, head.len, 0);
        if (n < 0) return error.Io;
        if (n != head.len) return true;
        if (!std.mem.eql(u8, head[0..8], sidecar_magic) or std.mem.readInt(u32, head[8..12], .little) != sidecar_version) return true;
        var mbuf: [1100]u8 = undefined;
        const main_z = bufPrintZ(&mbuf, "{s}", .{main_path}) catch return error.Io;
        const id = fileId(main_z.ptr) orelse return error.Io;
        const btime_same = std.mem.readInt(u64, head[72..80], .little) == id.btime or fault.mutated("prep-install-no-btime");
        return std.mem.readInt(u64, head[56..64], .little) == id.dev and std.mem.readInt(u64, head[64..72], .little) == id.ino and btime_same;
    }

    /// The ids of the live sidecars in `<main>-prep` prepared on another
    /// installation of main (`sidecarInstalled`), at most `out.len`;
    /// returns how many there are. A writer open refuses such a set
    /// (#407): its prepares belong to the installation they were made on,
    /// which alone may resolve them.
    pub fn foreignSidecars(main_path: []const u8, out: []Xid) Error!usize {
        var ids: [max_holds + 1]Xid = undefined;
        const n = try liveSidecars(main_path, &ids, false);
        // More than the holds can take is no valid set of this
        // installation's either: those not read count as foreign.
        var count: usize = 0;
        for (ids[0..@min(n, ids.len)]) |xid| {
            if (try sidecarInstalled(main_path, &xid) orelse continue) continue;
            if (count < out.len) out[count] = xid;
            count += 1;
        }
        return count + (n -| ids.len);
    }

    /// The prepared transactions outstanding on the set this handle has
    /// open: its holds and live sidecars, each id counted once. Replication
    /// cannot be enabled while any is (#401, decisions 7.6).
    pub fn preparedOutstanding(conn: *Conn) Error!usize {
        var ids: [64]Xid = undefined;
        var n = try liveSidecars(conn.paths[0], &ids, false);
        if (n > ids.len) return n;
        if (conn.snap != null) {
            const holds = conn.holdsNow();
            for (holds) |h| {
                if (h.state == 0) continue;
                for (ids[0..n]) |x| {
                    if (std.mem.eql(u8, &x, &h.xid)) break;
                } else n += 1;
            }
        }
        return n;
    }

    /// Make the sidecars in `<main>-prep` as durable as they look: a
    /// prepare that died between its sidecar's rename and the directory's
    /// sync left a name that a power loss can still take back, and only a
    /// durable sidecar is a vote.
    fn syncSidecars(conn: *Conn) Error!void {
        if (fault.mutated("prep-settle-no-sync")) return;
        var buf: [1100]u8 = undefined;
        const dir = try sidecarDir(&buf, conn.paths[0]);
        os.access(dir) catch |err| return if (err == error.NotFound) {} else error.Io;
        try protect.syncParent(dir);
        try protect.syncParent(try sidecarPath(&buf, conn.paths[0], &@as(Xid, @splat(0)), false));
    }

    /// The holds a dead prepare left reserved with marker number `num`
    /// whose sidecar is a vote, by hold slot; the others with that number
    /// have none. After `syncSidecars`, before the page update that settles
    /// them (`settleReserved`), with the prepare's members reserved. An
    /// error settles nothing: the fence record stays, so the members stay
    /// refused and the next recovery asks again.
    fn votedHolds(conn: *Conn, num: u64) Error!u32 {
        var voted: u32 = 0;
        for (conn.holdsNow(), 0..) |h, i| {
            if (h.state != 1 or h.num != num) continue;
            var sc = (readSidecar(conn.paths[0], &h.xid) catch |err| {
                if (fault.mutated("prep-settle-unread-drops")) continue;
                conn.log("prepare {x}: the sidecar a dead owner left is {s}", .{ &h.xid, if (err == error.Io) "not readable" else "not valid" });
                return err;
            }) orelse continue;
            defer sc.deinit();
            if (sc.num != num) return error.ProtocolViolation;
            voted |= @as(u32, 1) << @intCast(i);
        }
        return voted;
    }

    /// Under a page update: a dead prepare's hold reserved with marker
    /// number `num` becomes a hold if it is in `voted` (`votedHolds`), else
    /// goes.
    fn settleReserved(conn: *Conn, d: *Data, num: u64, voted: u32) void {
        for (&d.holds, 0..) |*h, i| {
            if (h.state != 1 or h.num != num) continue;
            if (voted & (@as(u32, 1) << @intCast(i)) != 0) {
                h.state = 2;
                conn.log("prepare: hold {d} kept after its owner died", .{i});
                continue;
            }
            var buf: [1100]u8 = undefined;
            if (sidecarPath(&buf, conn.paths[0], &h.xid, true)) |tmp| os.unlink(tmp) catch {} else |_| {}
            h.* = .{};
        }
        recomputeHoldMask(d);
    }

    /// `recoverAlone`: the holds, from the live sidecars. Returns the
    /// highest marker number they carry. None on a standby: files there are
    /// an unfinished promotion's (#416), which writes them again, and only
    /// its apply record says what is prepared.
    fn rebuildHolds(conn: *Conn, d: *Data) Error!u64 {
        if (conn.replica and !fault.mutated("replica-prep-holds")) return 0;
        var ids: [max_holds + 1]Xid = undefined;
        const n = try liveSidecars(conn.paths[0], &ids, true);
        if (n > max_holds) {
            conn.log("recovery: {d} prepared sidecars, at most {d} holds", .{ n, max_holds });
            return error.ProtocolViolation;
        }
        // Also with none left: a removal its process did not live to sync
        // could still be undone by a power loss, after the id read as
        // `unknown` or its outcome was forgotten (#416).
        try conn.syncSidecars();
        var max_num: u64 = 0;
        var k: usize = 0;
        for (ids[0..n]) |xid| {
            // A writer never opens a set with another installation's
            // sidecar; a reader rebuilds no hold for one (#407).
            if (!fault.mutated("prep-no-install-check") and !(try sidecarInstalled(conn.paths[0], &xid) orelse return error.Io)) {
                conn.log("recovery: prepared sidecar {x} is of another installation of main: no hold", .{&xid});
                continue;
            }
            // The set is this handle's alone, so a listed file is still
            // there.
            var sc = (readSidecar(conn.paths[0], &xid) catch |err| {
                conn.log("recovery: prepared sidecar {x} is {s}", .{ &xid, if (err == error.Io) "not readable" else "not valid" });
                return err;
            }) orelse return error.Io;
            defer sc.deinit();
            d.holds[k] = .{ .state = 2, .wmask = sc.wmask, .rmask = sc.rmask, .num = sc.num, .xid = xid };
            k += 1;
            max_num = @max(max_num, sc.num);
            conn.log("recovery: hold for prepare {x} rebuilt", .{&xid});
        }
        recomputeHoldMask(d);
        return max_num;
    }

    /// Read back member m's frames of the commit in progress and append
    /// its sidecar record and images to `out`.
    fn captureMember(conn: *Conn, m: usize, saved: *const [48]u8, out: *std.ArrayList(u8)) Error!void {
        const gpa = std.heap.c_allocator;
        var live: [48]u8 = undefined;
        try conn.liveHeader(m, &live, true);
        const sz: u32 = std.mem.readInt(u16, live[14..16], native_endian);
        const page_size: u32 = (sz & 0xfe00) + ((sz & 1) << 16);
        const first: u32 = if (hdrSaltsEqual(&live, saved)) hdrMx(saved) + 1 else 1;
        const last = hdrMx(&live);
        if (last < first) return error.ProtocolViolation;
        var buf: [1100]u8 = undefined;
        const wal = memberWalPath(&buf, conn.paths[m]) catch return error.Io;
        const fd = os.open(wal, .{}) catch return error.Io;
        defer os.close(fd);
        var latest = std.AutoHashMap(u32, u32).init(gpa);
        defer latest.deinit();
        var ntrunc: u32 = 0;
        var fh: [wal_frame_header_size]u8 = undefined;
        var i = first;
        while (i <= last) : (i += 1) {
            const off: i64 = wal_header_size + @as(i64, i - 1) * (wal_frame_header_size + page_size);
            if (os.pread(fd, &fh, fh.len, off) != fh.len) return error.Io;
            const pgno = std.mem.readInt(u32, fh[0..4], .big);
            const db_size = std.mem.readInt(u32, fh[4..8], .big);
            latest.put(pgno, i) catch return error.Io;
            if (db_size != 0) ntrunc = db_size;
        }
        if (ntrunc == 0) return error.ProtocolViolation;
        // Pages in ascending order, only those inside the final size.
        var pgnos: std.ArrayList(u32) = .empty;
        defer pgnos.deinit(gpa);
        var it = latest.iterator();
        while (it.next()) |e| {
            if (e.key_ptr.* <= ntrunc) pgnos.append(gpa, e.key_ptr.*) catch return error.Io;
        }
        std.mem.sort(u32, pgnos.items, {}, std.sort.asc(u32));
        var rec: [sidecar_member_size]u8 = undefined;
        encodeSidecarMember(&rec, &.{
            .slot = @intCast(m),
            .page_size = page_size,
            .ntrunc = ntrunc,
            .npages = @intCast(pgnos.items.len),
            .offset = 0,
            .store = conn.prep_store[m],
            .base = try conn.baseIdentityAt(m, saved, hdrSaltsEqual(&live, saved), fd, page_size, pgnos.items, ntrunc),
        });
        out.appendSlice(gpa, &rec) catch return error.Io;
        for (pgnos.items) |pgno| {
            const frame = latest.get(pgno).?;
            const off: i64 = wal_header_size + @as(i64, frame - 1) * (wal_frame_header_size + page_size) + wal_frame_header_size;
            var pg: [4]u8 = undefined;
            std.mem.writeInt(u32, &pg, pgno, .little);
            out.appendSlice(gpa, &pg) catch return error.Io;
            const at = out.items.len;
            out.resize(gpa, at + page_size) catch return error.Io;
            if (os.pread(fd, out.items[at..].ptr, page_size, off) != page_size) return error.Io;
        }
    }

    /// Write `xid`'s sidecar, durable on return. `named` is set before the
    /// rename: from then on a failure may leave the sidecar under its name.
    fn writeSidecar(conn: *Conn, xid: *const Xid, bytes: []const u8, named: *bool) Error!void {
        var dbuf: [1100]u8 = undefined;
        const dir = try sidecarDir(&dbuf, conn.paths[0]);
        var made = true;
        (if (hooks) raw_file.Cell("prep").mkdir(dir) else os.mkdir(dir)) catch |err| {
            if (err != error.Exists) return error.Io;
            made = false;
        };
        // The directory's own entry, also when another process made it: that
        // one may have died before its sync (#416). Once per handle.
        if (made or (!conn.prep_dir_synced and !fault.mutated("prep-dir-unsynced"))) try protect.syncParent(dir);
        conn.prep_dir_synced = true;
        var tbuf: [1100]u8 = undefined;
        var fbuf: [1100]u8 = undefined;
        const tmp = try sidecarPath(&tbuf, conn.paths[0], xid, true);
        const final = try sidecarPath(&fbuf, conn.paths[0], xid, false);
        // Test builds: what an interrupted write left goes first, so the
        // power-loss model sees a new file (#370).
        if (hooks and os.exists(tmp)) raw_file.Cell("prep").unlink(tmp) catch return error.Io;
        if (hooks and !raw_file.Cell("prep").creating()) return error.Io;
        const fd = os.open(tmp, .{ .access = .read_write, .create = true, .truncate = true }) catch return error.Io;
        if (hooks) raw_file.Cell("prep").created(fd);
        {
            defer os.close(fd);
            const held = if (hooks) switch (raw_file.Cell("prep").write(fd, bytes, 0)) {
                .failed => return error.Io,
                .held => true,
                .write => false,
            } else false;
            var off: usize = if (held) bytes.len else 0;
            while (off < bytes.len) {
                const n = os.pwrite(fd, bytes[off..].ptr, bytes.len - off, off);
                if (n <= 0) return error.Io;
                off += @intCast(n);
            }
            fault.event("prep-sidecar-fsync");
            if (fault.shouldFail("prep-sidecar-fsync")) return error.Io;
            // Test mutation: the sidecar is renamed into place unsynced.
            if (!(hooks and fault.mutated("prep-sidecar-unsynced"))) {
                if (hooks and !raw_file.Cell("prep").syncing(fd)) return error.Io;
                os.sync(fd, .full) catch return error.Io;
                if (hooks) raw_file.Cell("prep").synced(fd);
            }
        }
        test_delay.hit("prep-before-rename");
        named.* = true;
        (if (hooks) raw_file.Cell("prep").rename(tmp, final) else os.rename(tmp, final)) catch |err| return ioOrBusy(err);
        test_delay.hit("prep-renamed");
        try protect.syncParent(final);
        fault.event("prep-sidecar-durable");
        test_delay.hit("prep-sidecar-durable");
    }

    /// Take back the sidecar of a prepare that failed after it may have got
    /// its name, durably, before its hold goes (#416): a sidecar without a
    /// hold would be a prepare again at the next lone open, after the id
    /// read as `unknown`.
    fn takeBackSidecar(conn: *Conn, xid: *const Xid) Error!void {
        var buf: [1100]u8 = undefined;
        const path = try sidecarPath(&buf, conn.paths[0], xid, false);
        test_delay.hit("prep-failed");
        try conn.unlinkSidecar(xid, path, "prep-failed-unlinked");
    }

    /// Delete `xid`'s live sidecar at `path`, durably: it goes back to its
    /// temporary name, that is synced, and only then the file is deleted.
    /// A file system may bring a deleted file back after a power loss (on
    /// Windows nothing can sync the delete, 5.3 of notes/cwal-windows.md);
    /// under the temporary name it is no prepare. `unlinked` is the point
    /// between the rename and its sync.
    fn unlinkSidecar(conn: *Conn, xid: *const Xid, path: [:0]const u8, comptime unlinked: []const u8) Error!void {
        var buf: [1100]u8 = undefined;
        const tmp = try sidecarPath(&buf, conn.paths[0], xid, true);
        (if (hooks) raw_file.Cell("prep").rename(path, tmp) else os.rename(path, tmp)) catch |err| if (err != error.NotFound) return ioOrBusy(err);
        test_delay.hit(unlinked);
        // Also when the name was gone: whoever took it may have died before
        // its sync.
        if (!fault.mutated("prep-unlink-unsynced")) try protect.syncParent(path);
        // One that stays is removed by the next opener that has the set
        // alone (`scanSidecars`).
        (if (hooks) raw_file.Cell("prep").unlink(tmp) else os.unlink(tmp)) catch {};
    }

    /// Phase two of a prepare (see the section comment).
    fn preparePhaseTwo(conn: *Conn) void {
        const w = conn.hook_w;
        const foot = w | conn.hook_ro;
        const xid = conn.prep_xid.?;
        const gpa = std.heap.c_allocator;
        // SQLite has the prepared schema, which is taken back below; the next
        // change by another handle gets the same cookie (#840).
        if (conn.prep_schema and !fault.mutated("prepare-keeps-schema")) conn.schemas_raw = true;
        // A query that is still open goes on reading what was prepared, whatever
        // is decided.
        for (0..max_members) |m| {
            if (w & slotBit(m) == 0) continue;
            conn.view_ver[m] = unknown_view;
            conn.own_prepare[m] = xid;
        }
        var saved: [max_members][48]u8 = undefined;
        var idx: ?usize = null;
        conn.pageLock();
        {
            const v = conn.view();
            for (0..max_members) |m| {
                if (w & slotBit(m) != 0) saved[m] = v.hdr[m];
            }
            if (holdOf(&v.holds, &xid) == null) for (v.holds, 0..) |h, i| {
                if (h.state != 0) continue;
                idx = i;
                break;
            };
            if (idx) |i| {
                const d = conn.pageBegin();
                d.holds[i] = .{ .state = 1, .wmask = w, .rmask = conn.hook_ro, .num = conn.marker_num, .xid = xid };
                conn.pageCommit(false);
            }
        }
        conn.pageUnlock();
        conn.prep_index = idx;
        var err: ?Error = if (idx == null) error.Busy else null;
        var named = false;
        if (err == null) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(gpa);
            var head: [sidecar_header_size]u8 = @splat(0);
            if (fileId(conn.paths[0])) |id| {
                encodeSidecarHead(&head, &xid, conn.marker_num, w, conn.hook_ro, id);
            } else err = error.Io;
            out.appendSlice(gpa, &head) catch {
                err = error.Io;
            };
            for (0..max_members) |m| {
                if (err != null) break;
                if (w & slotBit(m) == 0) continue;
                conn.captureMember(m, &saved[m], &out) catch |e| {
                    err = e;
                };
            }
            if (err == null) {
                var crc: [4]u8 = undefined;
                std.mem.writeInt(u32, &crc, std.hash.crc.@"CRC-32/ISCSI".hash(out.items), .little);
                out.appendSlice(gpa, &crc) catch {
                    err = error.Io;
                };
            }
            if (err == null) {
                conn.writeSidecar(&xid, out.items, &named) catch |e| {
                    err = e;
                };
            }
        }
        test_delay.hit("prep-before-rollback");
        // Every member back at its saved header, under the reservations.
        const deadline = monotonicNs() + conn.wait_ms * std.time.ns_per_ms;
        var rolled = true;
        if (!fault.mutated("prep-no-rollback")) {
            for (0..max_members) |m| {
                if (w & slotBit(m) == 0) continue;
                // A failed rollback of a member, before it changed
                // anything (#410's maybe-prepared failure).
                if (fault.shouldFail("prep-rollback")) {
                    rolled = false;
                    continue;
                }
                conn.rollBackMember(m, &saved[m], deadline, true) catch {
                    rolled = false;
                };
            }
        }
        if (err != null and rolled) {
            const late = fault.mutated("prep-unlink-late");
            if (named and !late) conn.takeBackSidecar(&xid) catch |e| {
                conn.log("prepare {x}: its sidecar could not be taken back: {s}", .{ &xid, @errorName(e) });
                if (!fault.mutated("prep-unlink-unchecked")) rolled = false;
            };
            var buf: [1100]u8 = undefined;
            if (sidecarPath(&buf, conn.paths[0], &xid, true)) |path| os.unlink(path) catch {} else |_| {}
        }
        test_delay.hit("prep-before-install");
        conn.pageLock();
        const d = conn.pageBegin();
        if (!rolled) {
            // A member was not rolled back, or a failed prepare's sidecar
            // may still be there. Fence recovery finishes the rollback, and
            // the hold settles by its sidecar: prepared if it is there, else
            // gone. The prepare reports a failure either way.
            recordFence(d, .{ .active = 1, .wmask = w, .rmask = conn.hook_ro, .op = prep_flag, .tid = conn.tid, .num = conn.marker_num }, foot);
            if (err == null) err = error.Fenced;
        } else {
            d.win &= ~w;
            if (idx) |i| {
                if (err == null) {
                    d.holds[i].state = 2;
                    conn.prep_token = conn.holdToken();
                } else d.holds[i] = .{};
            }
            recomputeHoldMask(d);
        }
        d.commit[conn.slot.?] = .{};
        conn.pageCommit(false);
        conn.pageUnlock();
        // The hold changes the history's open set (#411). No wake here: the
        // prepare is a SQLite commit whose frames go to its sidecar, and
        // SQLite runs the WAL hook (`replWalHook`, which wakes the
        // producer) after the statement, so after this phase two.
        if (err != null and named and fault.mutated("prep-unlink-late")) conn.takeBackSidecar(&xid) catch {};
        conn.prep_err = err;
        conn.log("prepare {x}: hold {?d} err={?}", .{ &xid, idx, err });
        conn.commitEnded();
    }

    /// Run `sql` (an `_zova_cwal_outcome` statement, `?1` the id if any) with
    /// the authorizer's checks suspended. Returns the first column of its
    /// first row, null when it returns none; `NoTable` when the member has
    /// no outcome table, `Constraint` on a constraint failure.
    fn outcomeStep(conn: *Conn, sql: [:0]const u8, xid: ?*const Xid) (Error || error{ NoTable, Constraint })!?i64 {
        conn.internal = true;
        defer conn.internal = false;
        var stmt: ?*c.sqlite3_stmt = null;
        if (zova_prepare(conn.db, sql.ptr, -1, 0, &stmt, null) != c.SQLITE_OK) {
            const msg = std.mem.span(c.sqlite3_errmsg(conn.db));
            if (std.mem.startsWith(u8, msg, "no such table")) return error.NoTable;
            return error.Sqlite;
        }
        defer _ = c.sqlite3_finalize(stmt);
        if (xid) |x| _ = c.sqlite3_bind_blob(stmt, 1, x, x.len, c.SQLITE_STATIC);
        return switch (c.sqlite3_step(stmt)) {
            c.SQLITE_DONE => null,
            c.SQLITE_ROW => c.sqlite3_column_int64(stmt, 0),
            c.SQLITE_CONSTRAINT => error.Constraint,
            else => if (c.sqlite3_extended_errcode(conn.db) & 0xff == c.SQLITE_CONSTRAINT) error.Constraint else conn.statementError(),
        };
    }

    /// `xid`'s outcome row on member m, read in the open transaction (or
    /// in autocommit). A member without the outcome table has none.
    ///
    /// Not a row that this handle itself prepared and still reads: a prepare's
    /// pages already have the row of its commit, whatever is decided (#858).
    fn outcomeOn(conn: *Conn, m: usize, xid: *const Xid) Error!Outcome {
        var buf: [200]u8 = undefined;
        const sql = bufPrintZ(&buf, "select outcome from \"{s}\"." ++ outcome_table ++ " where xid = ?1", .{conn.schemas[m]}) catch return error.Io;
        const value = conn.outcomeStep(sql, xid) catch |err| switch (err) {
            error.NoTable => return .unknown,
            error.Constraint => return error.Sqlite,
            else => |e| return e,
        } orelse return .unknown;
        // The step above began a read of m unless one was open.
        if (conn.ownPrepares() & slotBit(@intCast(m)) != 0 and std.mem.eql(u8, &conn.own_prepare[m].?, xid)) return .unknown;
        return switch (value) {
            1 => .committed,
            2 => .aborted,
            else => error.ProtocolViolation,
        };
    }

    /// Prepare the open declared transaction as `xid`: on success it is
    /// durable in its sidecar and invisible, and its members are held
    /// until `resolveOutcome`. The transaction ends either way: on an
    /// error it is rolled back, and nothing of it stays. `Busy` at once
    /// when a member it read is write-held by another prepared transaction
    /// (the read-hold rule, #403): a no vote, which a retry after that
    /// transaction resolves can turn into a prepare; unlike the refusal
    /// below, it ends the transaction. While prepared, a write to a member
    /// it holds gets `Busy` at once, whatever the busy timeout, with no
    /// wait on the hold, in any transaction (`Refusal.held`). An
    /// optimistic transaction stays open, its other work kept, but
    /// retrying the refused write in it is not a valid retry: it gets
    /// `Busy` while the hold lasts and `Conflict` after the resolution
    /// (either resolution writes the member past its cut). The write needs
    /// a new transaction, begun after the resolution.
    ///
    /// Each write member's sidecar record carries its base identity
    /// (`BaseIdentity`, #405), which a commit resolution checks before it
    /// applies anything.
    pub fn prepare(conn: *Conn, xid: Xid) PrepareError!void {
        conn.prep_token = null;
        if (c.sqlite3_get_autocommit(conn.db) != 0) return error.Misuse;
        // Also if SQLite has already ended the transaction, as it does when a
        // statement below meets an I/O error or a full disk: the members stay
        // reserved until this handle's next statement otherwise (#849).
        errdefer if (c.sqlite3_get_autocommit(conn.db) == 0 or !fault.mutated("prepare-keeps-reservation")) {
            conn.rollbackOpen();
            conn.endCommit();
        };
        if (conn.mode != .cwal or conn.role != .writer or conn.replica or conn.txn != .declared) return error.Misuse;
        if (std.mem.allEqual(u8, &xid, 0)) return error.Misuse;
        const written = conn.write_locked & ~conn.temp_r & conn.present;
        if (written == 0) return error.Misuse;
        // The read-hold rule (#403, D-4): a prepare that read a member
        // another prepared transaction write-holds (reserved or prepared)
        // is refused, so every prepare's reads stay current until it
        // resolves and resolution order is a serial order. Race-free: this
        // transaction holds R[m] SH on each read member, so no write hold
        // can appear there meanwhile; one that goes only makes the check
        // conservative.
        if (!fault.mutated("prep-read-held-ok") and !fault.mutated("prep-read-check-off")) {
            for (conn.holdsNow()) |h| {
                if (h.state != 0 and h.wmask & conn.decl_r != 0) {
                    conn.stats.prep_refusals += 1;
                    return error.Busy;
                }
            }
        }
        // Duplicates, best effort: a hold or a live sidecar of the id, or
        // an outcome on a member this transaction wrote or in main, where a
        // lookup would find it (#927). To read main there makes it no member
        // of the transaction: the hold has only what was declared.
        if (!fault.mutated("prep-no-duplicate-check")) {
            const holds = conn.holdsNow();
            if (holdOf(&holds, &xid) != null) return error.Duplicate;
            var buf: [1100]u8 = undefined;
            const path = try sidecarPath(&buf, conn.paths[0], &xid, false);
            if (os.access(path)) |_| return error.Duplicate else |err| if (err != error.NotFound) return error.Io;
            for (0..max_members) |m| {
                const counts = written & slotBit(m) != 0 or (m == 0 and !fault.mutated("prep-main-record-unread"));
                if (counts and try conn.outcomeOn(m, &xid) != .unknown) return error.Duplicate;
            }
        }
        // Each write member's store identity, read in this transaction: a
        // managed store without a valid one cannot take part (#407).
        for (0..max_members) |m| {
            if (written & slotBit(m) == 0) continue;
            conn.prep_store[m] = try conn.storeIdentityNow(m) orelse {
                conn.log("prepare: member {d} has no valid store identity", .{m});
                return error.Misuse;
            };
        }
        // The committed row travels with the images: applying them records
        // the commit atomically.
        if (!fault.mutated("prep-no-outcome")) {
            var buf: [200]u8 = undefined;
            const sql = bufPrintZ(&buf, "insert into \"{s}\"." ++ outcome_table ++ "(xid, outcome) values (?1, 1)", .{conn.schemas[@ctz(written)]}) catch return error.Io;
            _ = conn.outcomeStep(sql, &xid) catch |err| return switch (err) {
                error.NoTable => error.Misuse,
                error.Constraint => error.Duplicate,
                else => |e| e,
            };
        }
        conn.prep_xid = xid;
        conn.prep_err = null;
        conn.prep_index = null;
        defer conn.prep_xid = null;
        try conn.writeMarkers();
        defer conn.endCommit();
        conn.prep_schema = false;
        conn.temp_rc = c.SQLITE_OK;
        const committed = conn.exec("commit");
        conn.settleTemp(!std.meta.isError(committed) and conn.prep_err == null and conn.prep_index != null);
        // SQLite only says that a hook refused the commit.
        if (conn.temp_rc != c.SQLITE_OK) _ = c.sqlite3_set_errmsg(conn.db, conn.temp_rc, null);
        try committed;
        if (conn.prep_schema and !fault.mutated("prepare-keeps-schema")) conn.dropPrepared();
        if (conn.prep_err) |err| return err;
        if (conn.prep_index == null) return error.ProtocolViolation;
        conn.stats.prepared += 1;
    }

    /// A prepared transaction's outcome as `lookupOutcome` reports it.
    /// `prepared`: held in state 2 (its sidecar is durable), with no outcome
    /// visible at the lookup's cut; in
    /// doubt until `resolveOutcome` settles it (a resolver may have died
    /// past its commit point). `unknown`: neither held nor recorded (never
    /// prepared, rolled back before its sidecar was durable, or forgotten).
    pub const Outcome = enum(u8) { unknown = 0, committed = 1, aborted = 2, prepared = 3 };
    pub const Resolution = struct {
        /// The outcome recorded after the call. It differs from the request
        /// when the other decision was recorded first (a conflict, which
        /// changes nothing), and is `unknown` for an id with neither a
        /// hold nor a record.
        outcome: Outcome,
        /// This call recorded the outcome.
        recorded: bool,
    };

    /// `xid`'s recorded outcome, in the open transaction. `written` is what
    /// the held transaction wrote: only main and the lowest file it wrote
    /// can have its record. A record elsewhere came with a store that was
    /// another database's when that one resolved the same id (#927). Null
    /// for an id that is not held, whose record can be in any file.
    fn outcomeIn(conn: *Conn, xid: *const Xid, written: ?u32) Error!Outcome {
        var where = conn.present;
        if (written) |w| if (!fault.mutated("outcome-any-member")) {
            where &= 1 | (w & -%w);
        };
        for (0..max_members) |m| {
            if (where & slotBit(m) == 0) continue;
            const o = try conn.outcomeOn(m, xid);
            if (o != .unknown) return o;
        }
        return .unknown;
    }

    /// `outcomeIn`, in autocommit. Read at one cut (`beginRead`), so an
    /// unpublished resolution commit is not seen. `Busy` if a query that is
    /// still open makes the recorded outcome unreadable (`ownPrepares`).
    fn outcomeAt(conn: *Conn, xid: *const Xid, written: ?u32) Error!Outcome {
        if (c.sqlite3_get_autocommit(conn.db) == 0) return error.ProtocolViolation;
        const raw = fault.mutated("outcome-raw-read");
        if (!raw) try conn.beginRead(0);
        defer if (!raw) conn.rollbackOpen();
        const o = try conn.outcomeIn(xid, written);
        if (o == .unknown and conn.ownPrepares() != 0) return error.Busy;
        return o;
    }

    /// What the transaction held as `xid` wrote, null if there is none.
    fn heldWrites(holds: *const [max_holds]Hold, xid: *const Xid) ?u32 {
        return holds[holdOf(holds, xid) orelse return null].wmask;
    }

    /// The outcome of prepared transaction `xid` (see `Outcome`).
    ///
    /// The holds are read first and the recorded outcome second: a resolver
    /// records the outcome, then releases the hold, so an id that is not
    /// held here was never prepared or has its outcome visible to the
    /// second read. In the other order a resolution between the two reads
    /// would look like `unknown`.
    ///
    /// A hold still in state 1 is no vote yet: its prepare runs, or its
    /// preparer died. A writer settles it first, as a resolution does
    /// (`settleHold`), waiting for the members at most the busy timeout.
    /// `Busy` while the preparer lives, and for a handle that cannot settle
    /// (a reader).
    pub fn lookupOutcome(conn: *Conn, xid: Xid) Error!Outcome {
        const late = fault.mutated("outcome-holds-late");
        for (0..2) |attempt| {
            var holds = conn.holdsNow();
            if (!late) test_delay.hit("outcome-between-reads");
            const o = try conn.outcomeAt(&xid, heldWrites(&holds, &xid));
            if (late) {
                test_delay.hit("outcome-between-reads");
                holds = conn.holdsNow();
            }
            if (o != .unknown) return o;
            const i = holdOf(&holds, &xid) orelse return .unknown;
            if (holds[i].state == 2 or fault.mutated("outcome-reserved-prepared")) return .prepared;
            if (attempt != 0 or conn.role != .writer or conn.replica) break;
            try conn.settleHold(&xid);
        }
        return error.Busy;
    }

    /// `xid`'s recorded outcome (`committed`, `aborted` or `unknown`),
    /// read in the open transaction, whether it is held or not: for `zova
    /// info`, which reads the whole set under one transaction (#410), and for
    /// callers that have the set alone.
    pub fn recordedOutcome(conn: *Conn, xid: Xid) Error!Outcome {
        const holds = conn.holdsNow();
        return conn.outcomeIn(&xid, heldWrites(&holds, &xid));
    }

    /// Delete `xid`'s outcome record once the coordinator no longer needs
    /// it; the id is then `unknown`, and must still never be reused.
    /// `Busy` while `xid` is held; a hold whose resolver died after it
    /// recorded the outcome is released first. False if there was no record.
    ///
    /// Every file's record goes, in one commit: with a store that an earlier
    /// alpha bound, a second one can have come (#927).
    pub fn forgetOutcome(conn: *Conn, xid: Xid) Error!bool {
        if (conn.mode != .cwal or conn.role != .writer or c.sqlite3_get_autocommit(conn.db) == 0) return error.ProtocolViolation;
        var holds = conn.holdsNow();
        if (holdOf(&holds, &xid)) |i| {
            if (conn.releaseDecided(holds[i].wmask | holds[i].rmask)) holds = conn.holdsNow();
        }
        if (holdOf(&holds, &xid) != null and !fault.mutated("prep-forget-held-ok")) return error.Busy;
        // Whoever released the hold, or rebuilt the holds without it, synced
        // the removal of its sidecar first (`dropSidecar`, `rebuildHolds`):
        // no power loss brings the sidecar back without its outcome.
        test_delay.hit("forget-released");
        // Again if every record found is gone by the commit: another handle
        // forgot it, or an unbind took the store away and left the record in
        // main.
        while (true) {
            const found = try conn.recordsOf(&xid);
            if (found == 0) return false;
            test_delay.hit("forget-found");
            try conn.beginDeclared(0, found);
            errdefer conn.rollbackOpen();
            var deleted = false;
            for (0..max_members) |m| {
                if (found & conn.present & slotBit(m) == 0 or try conn.outcomeOn(m, &xid) == .unknown) continue;
                var buf: [200]u8 = undefined;
                const sql = bufPrintZ(&buf, "delete from \"{s}\"." ++ outcome_table ++ " where xid = ?1", .{conn.schemas[m]}) catch return error.Io;
                _ = conn.outcomeStep(sql, &xid) catch return error.Sqlite;
                deleted = true;
                if (fault.mutated("forget-first-only")) break;
            }
            if (deleted) {
                try conn.commit();
                return true;
            }
            conn.rollbackOpen();
        }
    }

    /// The members that have a record of `xid`, in autocommit, at one cut.
    /// `Busy` as in `outcomeAt`.
    fn recordsOf(conn: *Conn, xid: *const Xid) Error!u32 {
        try conn.beginRead(0);
        defer conn.rollbackOpen();
        var found: u32 = 0;
        for (0..max_members) |m| {
            if (conn.has(m) and try conn.outcomeOn(m, xid) != .unknown) found |= slotBit(m);
        }
        if (found == 0 and conn.ownPrepares() != 0) return error.Busy;
        return found;
    }

    /// In the open transaction that removes member `m` from the set: copy its
    /// outcome records into main, so that this database still knows how its
    /// prepared transactions ended (#928). A record that main has stays.
    pub fn keepOutcomes(conn: *Conn, m: usize) Error!void {
        if (fault.mutated("unbind-takes-outcomes")) return;
        // A main from before the table existed has none.
        _ = conn.outcomeStep("create table if not exists main." ++ outcome_table ++ "(xid blob primary key, outcome integer not null) without rowid", null) catch |err| return switch (err) {
            error.NoTable, error.Constraint => error.Sqlite,
            else => |e| e,
        };
        var buf: [200]u8 = undefined;
        const sql = bufPrintZ(&buf, "insert or ignore into main." ++ outcome_table ++ " select xid, outcome from \"{s}\"." ++ outcome_table, .{conn.schemas[m]}) catch return error.Io;
        _ = conn.outcomeStep(sql, null) catch |err| switch (err) {
            // A store without the table took part in no prepare.
            error.NoTable => {},
            error.Constraint => return error.Sqlite,
            else => |e| return e,
        };
    }

    /// After a writer's open (#407): `releaseDecided` for every hold. A
    /// re-mint runs it too (#489): it does not reopen.
    pub fn sweepResolved(conn: *Conn) void {
        if (fault.mutated("prep-no-sweep")) return;
        _ = conn.releaseDecided(std.math.maxInt(u32));
    }

    /// Release every hold on one of `members` whose outcome is already
    /// recorded, as the resolver that recorded it would have, had it not
    /// died between its commit and the release; whether there was one. The
    /// outcome is read at one cut, so only a durable and published
    /// resolution counts; then the sidecar goes, then the hold, in the
    /// resolver's order. A resolver that is only slow finds both gone and
    /// ends as usual. Best effort: a hold left here is still cleared by any
    /// `resolveOutcome`.
    ///
    /// A resolver can also die inside its commit: whether the outcome was
    /// recorded is then settled first (`settleDecision`).
    ///
    /// In an open optimistic transaction the cut is the transaction's own:
    /// one that began before the resolution releases nothing. The release
    /// waits for no reservation, so the ones it holds cannot deadlock. To
    /// settle a dead commit takes some: the next begin does it
    /// (`held_later`).
    pub fn releaseDecided(conn: *Conn, members: u32) bool {
        if (conn.mode != .cwal or conn.role != .writer or conn.replica) return false;
        const inside = c.sqlite3_get_autocommit(conn.db) == 0;
        if (inside and conn.txn != .occ and conn.txn != .read) return false;
        // A resolution that meets another hold keeps its own token.
        const token = conn.resolve_token;
        defer conn.resolve_token = token;
        // Nor does the open transaction depend on what the lookup reads: the
        // caller never sees it, and a recorded outcome does not change.
        const reads = .{ conn.txn_read, conn.paged };
        defer if (inside) {
            conn.txn_read, conn.paged = reads;
        };
        var released = false;
        for (conn.holdsNow(), 0..) |h, i| {
            if (h.state != 2 or (h.wmask | h.rmask) & members == 0) continue;
            const dead = conn.deadCommitOn(h.wmask) and !fault.mutated("prep-dead-decision-kept");
            if (dead and inside) conn.held_later |= h.wmask;
            if (dead and !inside) conn.settleDecision(&h) catch |err| conn.log("sweep: prepare {x}: {s}", .{ &h.xid, @errorName(err) });
            const o = (if (inside) conn.outcomeIn(&h.xid, h.wmask) else conn.outcomeAt(&h.xid, h.wmask)) catch |err| {
                conn.log("sweep: prepare {x}: {s}", .{ &h.xid, @errorName(err) });
                continue;
            };
            if (o == .unknown and !fault.mutated("prep-release-undecided")) continue;
            conn.dropSidecar(&h.xid) catch continue;
            test_delay.hit("sweep-before-release");
            conn.releaseHold(i, &h.xid) catch continue;
            released = true;
            conn.stats.swept += 1;
            conn.log("sweep: prepare {x} was {s}: hold released", .{ &h.xid, @tagName(o) });
        }
        return released;
    }

    /// A write was refused by a prepared transaction's hold (`heldR`), and
    /// what it ran has ended. Whether to run it again: the hold belonged to
    /// a decided transaction, and is released (#833). One check per refusal.
    ///
    /// Inside another write statement no cut can be read: the hold still
    /// refuses the write, and the handle's next begin looks at it.
    pub fn releaseRefused(conn: *Conn) bool {
        const members = conn.held_members;
        conn.held_members = 0;
        if (members == 0 or fault.mutated("prep-write-no-release")) return false;
        if (conn.writeRunning()) {
            conn.held_later |= members;
            return false;
        }
        const released = conn.releaseDecided(members);
        conn.refused = if (released) .none else .held;
        return released;
    }

    /// Before a begin that may write: what `releaseRefused` could not look
    /// at.
    fn releaseLater(conn: *Conn) void {
        const later = conn.held_later;
        conn.held_later = 0;
        if (later != 0) _ = conn.releaseDecided(later);
    }

    /// Whether a commit on one of `members` waits for a recovery: it is
    /// fenced, or its writer died. Takes no reservation.
    fn deadCommitOn(conn: *Conn, members: u32) bool {
        var d: Data = undefined;
        _ = conn.readPage(&d);
        if (d.fence & members != 0) return true;
        for (d.commit, 0..) |e, w| {
            if (e.active != 0 and e.wmask & members != 0 and !conn.slotAlive(w)) return true;
        }
        return false;
    }

    /// A resolver of prepared hold `h` died in its commit: the death check
    /// and fence recovery on the members it writes finish that commit or
    /// roll it back, within the busy timeout (#833).
    fn settleDecision(conn: *Conn, h: *const Hold) Error!void {
        const was = conn.resolve_xid;
        conn.resolve_xid = h.xid;
        defer conn.resolve_xid = was;
        try conn.beginDeclared(0, h.wmask);
        conn.rollbackOpen();
    }

    /// Settle a hold of `xid` its prepare left reserved (state 1): its
    /// owner is alive (`Busy`), or the death check and fence recovery on
    /// its members keep or drop it (`settleReserved`).
    fn settleHold(conn: *Conn, xid: *const Xid) Error!void {
        conn.resolve_xid = xid.*;
        defer conn.resolve_xid = null;
        for (0..2) |_| {
            const holds = conn.holdsNow();
            const i = holdOf(&holds, xid) orelse return;
            if (holds[i].state == 2) return;
            try conn.beginDeclared(0, holds[i].wmask);
            conn.rollbackOpen();
        }
        const holds = conn.holdsNow();
        if (holdOf(&holds, xid)) |i| if (holds[i].state != 2) return error.Busy;
    }

    /// `resolveOutcome`'s answer for an id it found no hold of: the
    /// recorded outcome, or `unknown`. `Busy` if a prepare of the id has
    /// ended since: it is there to resolve, and this call has not.
    fn resolvedBefore(conn: *Conn, xid: Xid) Error!Resolution {
        test_delay.hit("resolve-not-held");
        const o = try conn.lookupOutcome(xid);
        if (o == .prepared and !fault.mutated("prep-resolve-prepared")) return error.Busy;
        return .{ .outcome = o, .recorded = false };
    }

    /// Commit (`commit_it`) or abort prepared transaction `xid`, from any
    /// writer handle of the set. The decision is recorded durably on the
    /// prepare's lowest write member before the sidecar and then the hold
    /// go: a commit by applying the images (which carry the committed row
    /// and the prepare's markers, under its marker number), an abort by an
    /// aborted row. A retry returns the recorded outcome; a request for
    /// the other decision changes nothing and returns it too.
    ///
    /// A commit first checks each write member's base identity (#405):
    /// if a member's base changed since the prepare, nothing is applied,
    /// the sidecar and the hold stay, `Stats.base_mismatches` counts it
    /// and the call fails with `MemberChanged`. That is an invariant
    /// violation to investigate, not an abort: an abort, which applies
    /// nothing, checks no base and still resolves the transaction.
    ///
    /// Before that, each member the resolution writes (a commit: every
    /// write member; an abort: the lowest, which records it) must still
    /// have its prepare's store identity (#407): another store at the slot,
    /// or another incarnation of it, refuses the resolution the same way
    /// (`Stats.identity_mismatches`, `MemberChanged`, nothing applied,
    /// the sidecar and the hold kept).
    ///
    /// The hold also stays when its sidecar cannot be read (`Io`: ask again)
    /// and when the sidecar is damaged, or gone with no outcome recorded
    /// (`ProtocolViolation`) (#416). None of these is `unknown`. `Busy`
    /// while a prepare of `xid` runs, or while another transaction holds a
    /// member this call reserves past the busy timeout: ask again.
    ///
    /// `Io` does not mean that nothing was recorded: the sidecar is removed
    /// after the outcome is durable, and that can fail too. A failed
    /// `commit` (`Sqlite`, `Broken`, `Fenced`) leaves the outcome open as
    /// well. A retry, or `lookupOutcome`, says which.
    pub fn resolveOutcome(conn: *Conn, xid: Xid, commit_it: bool) Error!Resolution {
        conn.resolve_token = null;
        if (conn.mode != .cwal or conn.role != .writer or conn.replica or c.sqlite3_get_autocommit(conn.db) == 0) return error.ProtocolViolation;
        try conn.settleHold(&xid);
        test_delay.hit("resolve-settled");
        const holds = conn.holdsNow();
        const idx = holdOf(&holds, &xid) orelse return conn.resolvedBefore(xid);
        // A prepare of this id reserved its hold since: no vote yet, and
        // its sidecar is not this call's to read.
        if (holds[idx].state != 2 and !fault.mutated("prep-resolve-reserved")) return error.Busy;
        test_delay.hit("resolve-held");
        // An unreadable or invalid sidecar is still the prepare's: the hold
        // stays and the call fails.
        var sc = try readSidecar(conn.paths[0], &xid) orelse {
            // A hold without its sidecar: a resolver died between the unlink
            // and the release, after recording the outcome, or one runs now
            // and has released the hold since.
            const o = try conn.outcomeAt(&xid, holds[idx].wmask);
            if (o == .unknown and !fault.mutated("prep-lost-released")) {
                const left = conn.holdsNow();
                const i = holdOf(&left, &xid) orelse return conn.resolvedBefore(xid);
                if (left[i].state != 2 and !fault.mutated("prep-resolve-reserved-late")) return error.Busy;
                // Only something outside Zova removes the sidecar of a hold
                // without an outcome. The vote cannot be carried out, and it
                // is not `unknown`.
                conn.log("resolve {x}: held, with no sidecar and no outcome", .{&xid});
                return error.ProtocolViolation;
            }
            // The dead resolver may not have synced the removal.
            try conn.syncSidecars();
            try conn.releaseHold(idx, &xid);
            return .{ .outcome = o, .recorded = false };
        };
        defer sc.deinit();
        test_delay.hit("resolve-read");
        const lowest: usize = @ctz(sc.wmask);
        conn.resolve_xid = xid;
        defer conn.resolve_xid = null;
        var recorded = false;
        // A removal of lost stores records in main what it resolves (#630),
        // with the set alone: before this handle opened. It can have died
        // before it took away the file and the hold.
        var outcome: Outcome = if (lowest == 0 or fault.mutated("resolve-main-unread")) .unknown else try conn.outcomeOn(0, &xid);
        if (outcome == .unknown) {
            // An abort writes only its record, on the lowest write member.
            try conn.beginDeclared(0, if (commit_it) sc.wmask else slotBit(lowest));
            errdefer {
                conn.rollbackOpen();
                conn.endCommit();
            }
            // Under the reservations: still held, so nothing else wrote the
            // members since the images were taken. The record on the lowest
            // write member says whether an earlier resolver decided.
            const now_holds = conn.holdsNow();
            if (holdOf(&now_holds, &xid) != idx or now_holds[idx].state != 2) {
                conn.rollbackOpen();
                conn.endCommit();
                return conn.resolvedBefore(xid);
            }
            const before = try conn.outcomeOn(lowest, &xid);
            const ignore_record = fault.mutated("prep-always-apply") or (!commit_it and fault.mutated("prep-no-abort-guard"));
            if (before != .unknown and !ignore_record) {
                conn.rollbackOpen();
                conn.endCommit();
                outcome = before;
            } else if (!commit_it) {
                // An abort records its outcome on the lowest write member:
                // that store must still be the prepare's.
                if (!fault.mutated("prep-no-store-check")) try conn.checkStores(&sc, slotBit(lowest));
                var buf: [200]u8 = undefined;
                const sql = bufPrintZ(&buf, "insert or replace into \"{s}\"." ++ outcome_table ++ "(xid, outcome) values (?1, 2)", .{conn.schemas[lowest]}) catch return error.Io;
                _ = conn.outcomeStep(sql, &xid) catch |err| return switch (err) {
                    error.NoTable => error.ProtocolViolation,
                    error.Constraint => error.Sqlite,
                    else => |e| e,
                };
                test_delay.hit("resolve-before-commit");
                try conn.commit();
                outcome = .aborted;
                recorded = true;
            } else {
                // Every write member is still the prepare's store, with its
                // base, before anything is applied.
                if (!fault.mutated("prep-no-store-check")) try conn.checkStores(&sc, sc.wmask);
                if (!fault.mutated("prep-no-base-check")) try conn.checkBase(&sc);
                try conn.applyImages(&sc);
                // The images carry the prepare's markers and its committed
                // outcome row: its number, not a new one.
                conn.marker_num = sc.num;
                conn.marker_mask = sc.wmask;
                test_delay.hit("resolve-before-commit");
                try conn.exec("commit");
                conn.endCommit();
                _ = c.sqlite3_db_release_memory(conn.db);
                outcome = .committed;
                recorded = true;
            }
        }
        test_delay.hit("resolve-before-unlink");
        // The sidecar goes first: a hold without one is resolved, while a
        // sidecar without its hold would come back as a hold after a
        // restart. Both go only once the outcome is durable. So a file that
        // another program keeps open (Windows) is not `Busy`, which says
        // that this call recorded nothing (include/zova.h).
        conn.dropSidecar(&xid) catch |err| return if (err == error.Busy) error.Io else err;
        test_delay.hit("resolve-before-release");
        try conn.releaseHold(idx, &xid);
        if (recorded) conn.stats.resolved += 1;
        return .{ .outcome = outcome, .recorded = recorded };
    }

    /// Member s's store identity now, in the open transaction (#407): zero
    /// for main and for a caller without `Options.store_id`; null when a
    /// managed store's id is missing or invalid, or the digest is the zero
    /// sentinel. An identity that could not be read is an error: it does not
    /// show that the store is another one (#890).
    fn storeIdentityNow(conn: *Conn, s: usize) Error!?[16]u8 {
        return conn.storeIdentityIn(s, true);
    }

    /// `storeIdentityNow`, at the slot's incarnation in the source history
    /// or, without `replicated`, at incarnation 0: what a prepare on a set
    /// that does not replicate records.
    fn storeIdentityIn(conn: *Conn, s: usize, replicated: bool) Error!?[16]u8 {
        const read = conn.store_id orelse return @splat(0);
        if (s == 0) return @splat(0);
        var id: [32]u8 = undefined;
        const was_internal = conn.internal;
        conn.internal = true;
        const found = read(conn, s, &id);
        conn.internal = was_internal;
        const valid = found catch |err| if (fault.mutated("unread-identity-other")) false else return err;
        if (!valid) return null;
        var incarnation: u64 = 0;
        if (conn.repl) |r| if (replicated) {
            _ = r.lock(true) catch return error.Io;
            defer r.unlock();
            incarnation = r.member(s).incarnation;
        };
        if (test_delay.incarnation_hook) |f| incarnation = f(s, incarnation);
        const digest = storeIdentity(&id, incarnation);
        if (std.mem.allEqual(u8, &digest, 0)) return null;
        return digest;
    }

    /// Which of its stores' identities a sidecar records (#416).
    pub const SidecarStores = enum {
        /// Every member's identity now: it can resolve.
        current,
        /// Every member's is its store's now or at incarnation 0, and at
        /// least one is not the one now: prepared before the history.
        original,
        /// A member's is neither, or the set has no such member.
        other,
    };

    /// Compare every member of `sc` with the stores attached now, in the
    /// open transaction. `Io` if a store's id cannot be read, which says
    /// nothing about the prepare.
    pub fn sidecarStores(conn: *Conn, sc: *const Sidecar) Error!SidecarStores {
        var found: SidecarStores = .current;
        for (sc.members[0..sc.nmembers]) |m| {
            if (!conn.has(m.slot)) {
                conn.log("prepared {x}: the set has no member {d}", .{ &sc.xid, m.slot });
                return .other;
            }
            const now = try conn.storeIdentityIn(m.slot, true) orelse return error.Io;
            if (std.mem.eql(u8, &now, &m.store)) continue;
            const original = try conn.storeIdentityIn(m.slot, false) orelse return error.Io;
            if (std.mem.eql(u8, &original, &m.store)) {
                found = .original;
            } else if (!fault.mutated("reenable-partial-file")) {
                conn.log("prepared {x}: member {d} is not the store it was prepared on", .{ &sc.xid, m.slot });
                return .other;
            }
        }
        return found;
    }

    /// Record in `sc`'s bytes the identity each of its stores has now, and
    /// seal them again; everything else in the file stays (#416). In the
    /// open transaction, for a sidecar whose stores are `original`.
    pub fn restampSidecar(conn: *Conn, sc: *Sidecar) Error!void {
        return conn.restampSidecarAt(sc, true);
    }

    /// `restampSidecar` with each store's identity at its incarnation in
    /// the source history (`replicated`) or at incarnation 0: a re-mint
    /// moves a prepare's file through incarnation 0 (#489).
    pub fn restampSidecarAt(conn: *Conn, sc: *Sidecar, replicated: bool) Error!void {
        for (sc.members[0..sc.nmembers]) |*m| {
            m.store = try conn.storeIdentityIn(m.slot, replicated) orelse return error.Io;
            @memcpy(sc.bytes[m.offset - sidecar_member_size ..][16..32], &m.store);
        }
        const body = sc.bytes[0 .. sc.bytes.len - 4];
        std.mem.writeInt(u32, sc.bytes[body.len..][0..4], std.hash.crc.@"CRC-32/ISCSI".hash(body), .little);
    }

    /// Whether the open prepare `sc` would pass the checks of a commit now:
    /// its stores, then its bases (#416). In the open transaction; its hold
    /// keeps both unchanged afterwards. `MemberChanged` if not.
    pub fn checkPrepared(conn: *Conn, sc: *const Sidecar) Error!void {
        try conn.checkStores(sc, sc.wmask);
        try conn.checkBase(sc);
    }

    /// `checkPrepared` for a file a translation may have left at
    /// incarnation 0 (#489): its stores `current` or `original`, then its
    /// bases.
    pub fn checkTranslatable(conn: *Conn, sc: *const Sidecar) Error!void {
        if (try conn.sidecarStores(sc) == .other) return error.MemberChanged;
        try conn.checkBase(sc);
    }

    /// In a declared transaction of a caller that has the set alone and
    /// writes every member of `sc`: the images of the prepare, after which
    /// SQL can change the same members before the commit (#630). The images
    /// have the prepare's markers, which the commit's own replace.
    pub fn applyPrepared(conn: *Conn, sc: *const Sidecar) Error!void {
        try conn.applyImages(sc);
        conn.internal = true;
        defer conn.internal = false;
        for (sc.members[0..sc.nmembers]) |m| {
            const schema = conn.schemas[m.slot];
            var stmt: ?*c.sqlite3_stmt = null;
            if (zova_prepare(conn.db, "insert into temp.zova_page_apply(schema) values (?1)", -1, 0, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
            defer _ = c.sqlite3_finalize(stmt);
            _ = c.sqlite3_bind_text(stmt, 1, schema.ptr, @intCast(schema.len), c.SQLITE_STATIC);
            if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.Sqlite;
        }
    }

    /// In the open transaction: record `xid`'s outcome in main and nowhere
    /// else (#630). The images of a prepare carry its row on the lowest
    /// member that it wrote, which may be lost.
    pub fn recordInMain(conn: *Conn, xid: *const Xid, committed: bool, written: u32) Error!void {
        var buf: [200]u8 = undefined;
        for (1..max_members) |m| {
            if (written & slotBit(m) == 0) continue;
            const sql = bufPrintZ(&buf, "delete from \"{s}\"." ++ outcome_table ++ " where xid = ?1", .{conn.schemas[m]}) catch return error.Io;
            _ = conn.outcomeStep(sql, xid) catch |err| switch (err) {
                error.NoTable => {},
                error.Constraint => return error.Sqlite,
                else => |e| return e,
            };
        }
        const sql = if (committed) "insert or replace into main." ++ outcome_table ++ "(xid, outcome) values (?1, 1)" else "insert or replace into main." ++ outcome_table ++ "(xid, outcome) values (?1, 2)";
        _ = conn.outcomeStep(sql, xid) catch |err| return switch (err) {
            error.NoTable => error.ProtocolViolation,
            error.Constraint => error.Sqlite,
            else => |e| e,
        };
    }

    /// Each member of `sc` in `mask` still has its recorded store identity.
    /// `Untranslated` if one has not only because a cut has started its stream
    /// since. No member outside `mask` may be another store then: such a file
    /// cannot be translated.
    fn checkStores(conn: *Conn, sc: *const Sidecar, mask: u32) Error!void {
        for (sc.members[0..sc.nmembers]) |m| {
            if (mask & slotBit(m.slot) == 0) continue;
            const now = try conn.storeIdentityNow(m.slot);
            if (now != null and std.mem.eql(u8, &now.?, &m.store)) continue;
            if (now != null and try conn.sidecarStores(sc) == .original) return error.Untranslated;
            conn.stats.identity_mismatches += 1;
            conn.log("resolve: member {d} is not the prepare's store", .{m.slot});
            return error.MemberChanged;
        }
    }

    /// In the resolver's declared transaction: write a sidecar's images
    /// through the page module, and truncate each member to its final size.
    fn applyImages(conn: *Conn, sc: *const Sidecar) Error!void {
        var pages: [max_members]u32 = @splat(0);
        for (sc.members[0..sc.nmembers]) |m| {
            pages[m.slot] = try conn.pageCount(m.slot);
            conn.forgetSchema(m.slot);
        }
        // A rollback takes the table back that this transaction made, so ask
        // for it each time (#889).
        zova_reset_schemas(conn.db);
        switch (c.sqlite3_table_column_metadata(conn.db, "temp", "zova_page_apply", null, null, null, null, null, null)) {
            c.SQLITE_OK => {},
            c.SQLITE_ERROR => if (zova_page_apply_register(conn.db) != c.SQLITE_OK) return error.Sqlite,
            else => return error.Sqlite,
        }
        conn.internal = true;
        defer conn.internal = false;
        var insert: ?*c.sqlite3_stmt = null;
        if (zova_prepare(conn.db, "insert into temp.zova_page_apply(schema, pgno, data) values (?1, ?2, ?3)", -1, 0, &insert, null) != c.SQLITE_OK) return error.Sqlite;
        defer _ = c.sqlite3_finalize(insert);
        for (sc.members[0..sc.nmembers]) |m| {
            const schema = conn.schemas[m.slot];
            var off = m.offset;
            for (0..m.npages) |_| {
                const pgno = std.mem.readInt(u32, sc.bytes[off..][0..4], .little);
                _ = c.sqlite3_bind_text(insert, 1, schema.ptr, @intCast(schema.len), c.SQLITE_STATIC);
                _ = c.sqlite3_bind_int64(insert, 2, pgno);
                _ = c.sqlite3_bind_blob(insert, 3, sc.bytes[off + 4 ..].ptr, @intCast(m.page_size), c.SQLITE_STATIC);
                if (c.sqlite3_step(insert) != c.SQLITE_DONE) return error.Sqlite;
                _ = c.sqlite3_reset(insert);
                off += 4 + m.page_size;
            }
            if (m.ntrunc < pages[m.slot]) {
                _ = c.sqlite3_bind_text(insert, 1, schema.ptr, @intCast(schema.len), c.SQLITE_STATIC);
                _ = c.sqlite3_bind_int64(insert, 2, m.ntrunc + 1);
                _ = c.sqlite3_bind_null(insert, 3);
                if (c.sqlite3_step(insert) != c.SQLITE_DONE) return error.Sqlite;
                _ = c.sqlite3_reset(insert);
            }
        }
    }

    /// Take `xid`'s live sidecar away once its outcome is durable, before
    /// its hold is released. On a replication-enabled set it is retired
    /// (renamed `<xid>.zprep-retired`, decisions 7.5 point 2): a cut whose
    /// snapshot still has the hold reads its images for a `prepared`
    /// record, and `deleteRetired` removes it once no cut can. Elsewhere it
    /// is deleted (`unlinkSidecar`).
    fn dropSidecar(conn: *Conn, xid: *const Xid) Error!void {
        var buf: [1100]u8 = undefined;
        const path = try sidecarPath(&buf, conn.paths[0], xid, false);
        if (conn.repl == null or fault.mutated("retire-unlinks")) return conn.unlinkSidecar(xid, path, "resolve-unlinked");
        var rbuf: [1100]u8 = undefined;
        const retired = try retiredSidecarPath(&rbuf, conn.paths[0], xid);
        (if (hooks) raw_file.Cell("prep").rename(path, retired) else os.rename(path, retired)) catch |err| if (err != error.NotFound) return ioOrBusy(err);
        test_delay.hit("resolve-unlinked");
        try protect.syncParent(path);
    }

    /// Delete the retired sidecars no cut can need any more (#411,
    /// decisions 7.5 point 3), under the history lock the caller holds,
    /// which every cut holds from its announcement to its state store: so
    /// no cut is reading a `prepared` image meanwhile. A retired sidecar
    /// of `xid` goes when
    /// - `xid` is not in the open set at `durable_k`: the envelope that
    ///   removed it (or none ever had it) is durable;
    /// - the page has no hold of `xid`, read under the page lock: a hold
    ///   still there (a resolution between retiring and releasing it) is in
    ///   the snapshot of the next cut, which reads its images;
    /// - no live export holds a pin (#414, `exportPinned`). Decisions 7.5
    ///   keep the sidecar only from a pin whose floor is at or before the
    ///   envelope that removed `xid`; which envelope that was is not
    ///   recorded, so any live pin keeps every retired sidecar until it is
    ///   released (a stricter form of the rule).
    /// Best effort: what stays is removed by a later call.
    pub fn deleteRetired(conn: *Conn, r: *repl_source.Source) void {
        std.debug.assert(r.depth > 0);
        // Test mutation: deletion ignores export pins.
        if (!fault.mutated("export-pin-ignored") and conn.exportPinned(r)) return;
        var ids: [64]Xid = undefined;
        const n = scanRetired(conn.paths[0], &ids) catch return;
        var removed = false;
        var last: [1100]u8 = undefined;
        var last_len: usize = 0;
        for (ids[0..@min(n, ids.len)]) |*xid| {
            if (inOpenSet(r.state.openSet(), xid) and !fault.mutated("retired-delete-early")) continue;
            if (!fault.mutated("sweep-ignores-holds")) {
                conn.pageLock();
                const held = holdOf(&conn.view().holds, xid) != null;
                conn.pageUnlock();
                if (held) continue;
            }
            const path = retiredSidecarPath(&last, conn.paths[0], xid) catch continue;
            last_len = path.len;
            if (os.unlink(path)) |_| {
                removed = true;
                conn.stats.retired_deleted += 1;
            } else |_| {}
        }
        if (removed) protect.syncParent(last[0..last_len :0]) catch {};
    }

    fn inOpenSet(set: []const Xid, xid: *const Xid) bool {
        for (set) |x| if (std.mem.eql(u8, &x, xid)) return true;
        return false;
    }

    /// The retired sidecars in `<main>-prep`, at most `out.len`; returns
    /// how many there are.
    fn scanRetired(main_path: []const u8, out: []Xid) Error!usize {
        var dir_buf: [1100]u8 = undefined;
        var private: os.PathBuf = undefined;
        const dir = try sidecarDir(&dir_buf, main_path);
        const io = std.Io.Threaded.global_single_threaded.io();
        var handle = std.Io.Dir.cwd().openDir(io, std.mem.span(private_files.at(dir, &private) catch return error.Io), .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return error.Io,
        };
        defer handle.close(io);
        var iterator = handle.iterate();
        var count: usize = 0;
        while (iterator.next(io) catch return error.Io) |entry| {
            const name = entry.name;
            if (name.len != 32 + retired_ext.len or !std.mem.eql(u8, name[32..], retired_ext)) continue;
            var xid: Xid = undefined;
            _ = std.fmt.hexToBytes(&xid, name[0..32]) catch continue;
            if (!std.mem.eql(u8, &hexXid(&xid), name[0..32])) continue;
            if (count < out.len) out[count] = xid;
            count += 1;
        }
        return count;
    }

    /// Delete every retired sidecar (#411): no history needs them. With the
    /// set held alone, when a history starts or ends (enable, re-mint,
    /// disable). Best effort.
    pub fn removeRetired(main_path: []const u8) void {
        var ids: [64]Xid = undefined;
        const n = scanRetired(main_path, &ids) catch return;
        var buf: [1100]u8 = undefined;
        var any: ?[:0]u8 = null;
        for (ids[0..@min(n, ids.len)]) |*xid| {
            const path = retiredSidecarPath(&buf, main_path, xid) catch continue;
            if (os.unlink(path)) |_| any = path else |_| {}
        }
        if (any) |path| protect.syncParent(path) catch {};
    }

    /// At a writer's open on a replication-enabled set (#411): delete the
    /// retired sidecars a crash left between a cut's state store and its
    /// deletion (`deleteRetired`), under the history lock if no cut holds
    /// it (else the cut deletes them).
    pub fn sweepRetired(conn: *Conn) void {
        const r = conn.repl orelse return;
        if (fault.mutated("sweep-no-lock")) {
            const depth = r.depth;
            r.depth = 1;
            defer r.depth = depth;
            conn.deleteRetired(r);
            return;
        }
        const locked = r.lock(false) catch return;
        if (!locked) return;
        defer r.unlock();
        conn.deleteRetired(r);
    }

    /// Release `xid`'s hold after its resolution, and take the token of the
    /// release. Another handle (a writer's open, another resolver) may have
    /// released the hold first, and another prepare may have it by now:
    /// nothing is left to release, but a cut announced from here on still
    /// contains that release and the resolution's commit, so its token is
    /// this one's too.
    fn releaseHold(conn: *Conn, idx: usize, xid: *const Xid) Error!void {
        {
            conn.pageLock();
            defer conn.pageUnlock();
            const v = conn.view();
            if (v.holds[idx].state == 2 and std.mem.eql(u8, &v.holds[idx].xid, xid)) {
                const d = conn.pageBegin();
                d.holds[idx] = .{};
                recomputeHoldMask(d);
                conn.pageCommit(false);
            } else if (fault.mutated("release-gone-no-token")) return;
            conn.resolve_token = conn.holdToken();
        }
        // The release changes the history's open set (#411), after the
        // resolution's commit and its WAL hook: wake the producer. After
        // another handle's release it may owe a cut for this token only.
        conn.wakeProducer("release-no-wake");
    }

    /// Under the page lock, at a hold's install (state 2) or release: the
    /// token of the change (#411, decisions 7.5 point 5). Every cut that
    /// announced itself before this point may have taken its snapshot
    /// before the change; cut `cut_k + 1` announces after it, so its
    /// snapshot, and every later one, contains it. The producer owes that
    /// cut (`want_k`). Null without a source history, and when no cut can
    /// contain the change (#418): the history is invalidated, or a member
    /// has no stream in it. Both show in the page, so the caller, whose
    /// prepare or resolution is already decided, neither waits for the
    /// history nor fails because of it.
    fn holdToken(conn: *Conn) ?repl_history.Position {
        if (conn.repl == null) return null;
        const sh = &conn.snap.?.repl;
        const gated = @atomicLoad(u32, &sh.gated, .seq_cst);
        if (!fault.mutated("token-invalidated-ok")) for (0..max_members) |m| {
            if (conn.replicates(m) and gated & slotBit(m) == 0) return null;
        };
        const k = @atomicLoad(u64, &sh.cut_k, .seq_cst) + 1;
        if (!fault.mutated("token-no-want")) repl_source.atomicMax(&sh.want_k, k);
        return .{ .history_id = sh.cut_history, .k = k };
    }

    /// Wake the producer after a change of the open set (#411). `mutation`
    /// names the test mutation that skips it.
    fn wakeProducer(conn: *Conn, comptime mutation: []const u8) void {
        const r = conn.repl orelse return;
        if (fault.mutated(mutation)) return;
        repl_source.notifyCommit(r.shared);
    }

    // -- Online fence recovery -------------------------------------------------------

    /// Finish or roll back the fenced commit whose footprint holds member m,
    /// outside any transaction (notes/cwal-multiwriter-engine.md, "Online
    /// fence recovery"). Bounded by the busy timeout (`Busy`); refused
    /// (`ProtocolViolation`) if the commit's frames were checkpointed.
    /// Crash-safe: the record stays until the last page update.
    pub fn recoverFence(conn: *Conn, m: usize) Error!void {
        return conn.recoverFenceIn(m, conn.wait_ms);
    }

    /// Before a query of a writer that reads nothing else: recover the
    /// fence of a failed or dead commit, if nothing is in the way. A function
    /// that the query calls may write, and inside the query it is too late
    /// (#906). Each commit is tried once and never waited for. If it stays, the
    /// query reads as it does beside any fence.
    pub fn recoverIdle(conn: *Conn) void {
        if (conn.role != .writer or conn.mode != .cwal or fault.mutated("query-fence-kept")) return;
        const fence = conn.pageMasks().fence & conn.present;
        if (fence == 0) return;
        // Something on this handle still reads: another query, or a statement
        // that full text or an R-Tree keeps for itself.
        if (c.sqlite3_txn_state(conn.db, null) != c.SQLITE_TXN_NONE and !fault.mutated("query-fence-beside")) return;
        var d: Data = undefined;
        _ = conn.readPage(&d);
        const rec = for (d.fenced) |e| {
            if (e.active != 0 and (e.wmask | e.rmask) & fence != 0) break e;
        } else return;
        // Attaching a store can wait.
        if (rec.wmask & ~conn.present != 0) return;
        if (std.meta.eql(rec, conn.idle_tried) and !fault.mutated("query-fence-again")) return;
        conn.idle_tried = rec;
        const refused = conn.refused;
        defer conn.refused = refused;
        conn.recoverFenceIn(lowestSlot(rec.wmask), if (fault.mutated("query-fence-waits")) conn.wait_ms else 0) catch {};
    }

    /// `recoverFence`, waiting for at most `ms`.
    fn recoverFenceIn(conn: *Conn, m: usize, ms: u64) Error!void {
        if (conn.mode != .cwal) return error.ProtocolViolation;
        if (c.sqlite3_get_autocommit(conn.db) == 0 or conn.writeRunning()) return error.Fenced;
        var d0: Data = undefined;
        _ = conn.readPage(&d0);
        if (d0.fence & slotBit(m) == 0) return;
        var idx: ?usize = null;
        for (d0.fenced, 0..) |e, i| {
            if (e.active != 0 and (e.wmask | e.rmask) & slotBit(m) != 0) idx = i;
        }
        const i = idx orelse {
            conn.log("member {d} fenced without a record", .{m});
            return error.Fenced;
        };
        const rec = d0.fenced[i];
        const foot = if (fault.mutated("fence-wset-only")) rec.wmask else rec.wmask | rec.rmask;
        // A write member this handle has not attached (a bind's store whose
        // activation died, #295) is attached first; a read-only member of
        // the footprint needs only its reservation.
        if (rec.wmask & ~conn.present != 0 and conn.resolver != null) conn.refreshMembers(true) catch {
            _ = missing.take();
        };
        // The store of a dead activation, which another set claimed since
        // (#710): the commit is incomplete, and only main is put back.
        const taken = if (MemberOp.kindOf(rec.op) == .activate) rec.wmask & ~conn.present & conn.left_alone & slotBit(MemberOp.slotOf(rec.op)) else 0;
        const wmask = rec.wmask & ~taken;
        if (wmask & ~conn.present != 0) return error.ProtocolViolation;
        conn.stats.fence_recoveries += 1;
        fault.event("fence-begin");
        test_delay.hit("fence-begin");

        // 1. R EX on the footprint, in slot order, bounded by the timeout.
        var held: u32 = 0;
        // After a failed shared sync (#953), S of its member too: a sync that
        // runs now must not be told of an error of what follows, nor take what
        // follows for what it began with.
        const synced = if (rec.op & failed_flag != 0) lowestSlot(rec.wmask) else null;
        var s_held = false;
        defer if (s_held) ofd.unlock(conn.lock_fd, sByte(synced.?));
        defer for (0..max_members) |s| {
            if (held & slotBit(s) != 0) ofd.unlock(conn.lock_fd, rByte(s));
        };
        const deadline = monotonicNs() + ms * std.time.ns_per_ms;
        for (0..max_members) |s| {
            if (foot & slotBit(s) == 0) continue;
            while (!conn.tryR(s, true)) {
                if (monotonicNs() > deadline) return error.Busy;
                os.sleepUs(100);
            }
            held |= slotBit(s);
        }
        if (synced) |s| while (!s_held) {
            s_held = ofd.tryLock(conn.lock_fd, sByte(s), .exclusive);
            if (s_held) break;
            if (monotonicNs() > deadline) return error.Busy;
            os.sleepUs(100);
        };
        test_delay.hit("fence-reserved");
        // Work from outside the protocol after the dead commit's start: done
        // while no live handle had the member mapped, since every handle
        // pins it (`pinMapped`), and none can follow now. Rolling back would
        // delete its commits, or leave what it checkpointed; and a commit
        // that overwrote the dead one's unpublished frames would count as
        // that one published. Main is never such a member; a one-member
        // set's writer that died (`soloCommit`) can leave an unpublished
        // commit on it, which is not from outside.
        var outside: ?usize = null;
        var replaced = false;
        if (!fault.mutated("foreign-fence-ok")) for (1..max_members) |s| {
            if (wmask & slotBit(s) == 0) continue;
            const now = monotonicNs();
            _ = try conn.walWriteLock(s, if (deadline > now) (deadline - now) / std.time.ns_per_ms else 0);
            // After a failed shared sync several commits can follow. None of
            // them starts the WAL again.
            const found: Outside = if (rec.op & failed_flag == 0) try conn.outsideWork(s, &d0.hdr[s], rec.num, rec.wmask) else if (try conn.sameWal(s, &d0.hdr[s])) .none else .copied;
            if (found == .none) continue;
            outside = s;
            if (found == .replaced or found == .cut) replaced = true;
        };

        // 2. The record, again, under the page lock.
        var saved: [max_members][48]u8 = undefined;
        conn.pageLock();
        {
            const cur = conn.view();
            if (!std.meta.eql(cur.fenced[i], rec)) {
                conn.pageUnlock();
                return;
            }
            // 3. Complete if every write member published.
            var complete = taken == 0;
            for (0..max_members) |s| {
                if (wmask & slotBit(s) == 0) continue;
                saved[s] = cur.hdr[s];
                const f = conn.member_db[s] orelse {
                    conn.pageUnlock();
                    return error.ProtocolViolation;
                };
                var live: [48]u8 = undefined;
                const valid = readHeaderCopies(f, &live) orelse {
                    conn.pageUnlock();
                    return error.ProtocolViolation;
                };
                // A header torn by a writer that died between its two copies
                // was being published.
                if (valid and !publishedSince(&live, &cur.hdr[s])) complete = false;
            }
            // A standby's commit is always rolled back (see `deathCheck`):
            // finished here, it would show the envelope's pages, and its
            // membership change, while `ReplShared.standby_applied_k`,
            // through which readers resolve the members, still names the
            // envelope before it.
            // A prepare's commit (#401) is never completed: its images are
            // in its sidecar, or it never prepared.
            // After a failed sync nobody knows what the disk has, and the
            // owners were told that their commits failed (#953).
            const undo = rec.op & failed_flag != 0 and !fault.mutated("group-fence-completed");
            if (complete and !replaced and !undo and !conn.replica and rec.op & prep_flag == 0 and !fault.mutated("fence-always-drop")) {
                // 4. One page update makes the commit visible everywhere.
                const d = conn.pageBegin();
                for (0..max_members) |s| {
                    if (wmask & slotBit(s) == 0) continue;
                    d.win &= ~slotBit(s);
                    d.ver[s] += 1;
                }
                d.fence &= ~foot;
                d.fenced[i] = .{};
                if (!fault.mutated("schema-uncounted-fence")) countSchema(d, rec.op);
                conn.applyMemberOp(rec.op);
                conn.pageCommit(false);
                conn.pageUnlock();
                conn.stats.fence_completed += 1;
                conn.log("fence {d} completed", .{rec.num});
                return;
            }
            if (outside) |s| {
                conn.pageUnlock();
                conn.log("fence member {d}: changed from outside the protocol since the dead commit", .{s});
                last_recovery = "refused";
                return error.ProtocolViolation;
            }
        }
        conn.pageUnlock();

        // 5. Torn: put each write member back at its saved header.
        for (0..max_members) |s| {
            if (wmask & slotBit(s) == 0) continue;
            try conn.rollBackMember(s, &saved[s], deadline, if (fault.mutated("dead-commit-uncut"))
                rec.op & prep_flag == 0
            else
                rec.op & prep_flag != 0 and fault.mutated("fence-prep-uncut"));
            test_delay.hitm("fence-member-m", s);
        }
        var voted: u32 = 0;
        if (rec.op & prep_flag != 0) {
            try conn.syncSidecars();
            voted = try conn.votedHolds(rec.num);
        }
        conn.pageLock();
        {
            const cur = conn.view();
            if (std.meta.eql(cur.fenced[i], rec)) {
                const d = conn.pageBegin();
                d.win &= ~rec.wmask;
                d.fence &= ~foot;
                d.fenced[i] = .{};
                // A dead prepare's reserved hold stays if its sidecar is
                // durable, else goes (#401).
                if (rec.op & prep_flag != 0) conn.settleReserved(d, rec.num, voted);
                conn.pageCommit(false);
            }
        }
        conn.pageUnlock();
        conn.stats.fence_dropped += 1;
        conn.log("fence {d} dropped", .{rec.num});
    }

    /// Fence recovery, torn: put member s back at the header its window
    /// saved, under the member's write exclusion (`walWriteLock`). Write the
    /// saved header, or the synthetic one if the commit restarted the WAL
    /// (the restarted WAL's salts, mxFrame 0), into both wal-index header
    /// copies as walIndexWriteHdr does, then truncate the WAL to that end
    /// (to its header alone if the commit restarted it).
    ///
    /// In this order, because a header that counts frames the WAL no longer
    /// has makes every read of them fail, for as long as nobody finishes a
    /// recovery that died in between (#305). A WAL longer than its header is
    /// what every unpublished commit leaves. A wal-index rebuild in between
    /// counts the frames again, which is the state recovery started from.
    ///
    /// Readers past the saved end are waited for before the header goes back
    /// and again before the cut: one that read the old header may take its
    /// read mark after the first look. SQLite reads the header again once it
    /// has its mark, so none can follow the second look. Not covered: a
    /// reader of the commit's frames whose mark is at or below the saved
    /// end, which SQLite takes when it cannot raise one. It cannot be told
    /// from a reader of the older state. Its reads of cut frames fail; if a
    /// prepare's frames stay, it goes on reading them, and what the next
    /// commits write over them. Only a read without a cut, from outside the
    /// protocol or of a member the set reads directly, can be one.
    ///
    /// The header is not written if it is already the one wanted, since a
    /// death between its copies would count as published (`recoverFence`);
    /// the WAL is cut even then, unless its frames may stay.
    ///
    /// A WAL cut to its header proves that the set cut it, here or in
    /// `discardUnpublished`: SQLite empties a WAL to 0 bytes or deletes it.
    /// So a rollback that died after its truncation runs again the same way,
    /// and a WAL that someone else emptied is refused.
    ///
    /// `after_prepare`: the frames are those of a prepare that has written its
    /// commit frame, and may stay (`leavesFrames`).
    fn rollBackMember(conn: *Conn, s: usize, saved: *const [48]u8, deadline: u64, after_prepare: bool) Error!void {
        const now = monotonicNs();
        const f = try conn.walWriteLock(s, if (deadline > now) (deadline - now) / std.time.ns_per_ms else 0);
        const shm = shmOf(f) orelse return error.ProtocolViolation;
        var buf: [1100]u8 = undefined;
        const wal = memberWalPath(&buf, conn.paths[s]) catch return error.Io;
        // Only a file that is not there is an empty WAL. One that cannot be
        // opened now may hold the commit's frames (#886).
        const fd: c_int = (if (fault.shouldFail("rollback-open-wal")) error.Io else os.open(wal, .{ .access = .read_write })) catch |err|
            if (err == error.NotFound or fault.mutated("unopened-wal-missing")) -1 else return error.Io;
        defer if (fd >= 0) {
            os.close(fd);
        };
        var file_hdr: [wal_header_size]u8 = undefined;
        const got = if (fd >= 0) os.pread(fd, &file_hdr, file_hdr.len, 0) else 0;
        if (got < 0) return error.Io;
        const size = if (fd >= 0) fileSize(fd) orelse return error.Io else 0;
        // The commit did not restart this WAL: the saved frames must be in
        // it. The set never cuts them off, nor does SQLite.
        const same = got == file_hdr.len and std.mem.eql(u8, file_hdr[16..24], saved[32..40]);
        if (same and size < frameEnd(saved) and !fault.mutated("short-wal-emptied")) {
            conn.log("fence member {d}: its WAL lost frames from before the commit", .{s});
            last_recovery = "refused";
            return error.ProtocolViolation;
        }
        var target = saved.*;
        if (!same and !fault.mutated("emptied-wal-unknown")) {
            var live: [48]u8 = undefined;
            const empty = (readHeaderCopies(f, &live) orelse return error.ProtocolViolation) and hdrMx(&live) == 0;
            // Nobody but the set was here, or the WAL was empty before the
            // commit and stayed so: no commit that it held is missing.
            // `outsideWork` has told apart a commit over several files that
            // was checkpointed meanwhile. One to this file alone is in the
            // database file or not, and nobody was told that it succeeded.
            const known = got == file_hdr.len or (empty and hdrMx(saved) == 0 and !fault.mutated("unwritten-wal-refused"));
            if (!known and !fault.mutated("emptied-wal-trusted")) {
                conn.log("fence member {d}: its WAL was emptied from outside the protocol", .{s});
                last_recovery = "refused";
                return error.ProtocolViolation;
            }
            if (empty) {
                // Already the header of this state, and a reader's cut of it
                // (`takeCut`).
                target = live;
            } else {
                std.mem.writeInt(u32, target[16..20], 0, native_endian);
                if (got == file_hdr.len) @memcpy(target[32..40], file_hdr[16..24]);
            }
        }
        const target_mx = hdrMx(&target);
        // A connection outside the protocol may checkpoint at any time. Keep
        // it out from the check until the WAL and the header are back: one
        // that starts later takes SQLite's checkpoint lock before it reads
        // the header, so it sees the target. A read that starts meanwhile
        // waits for the lock (`ckptLockShared`), so it is not held while
        // this waits for an older reader.
        const exclusive = !fault.mutated("fence-no-ckpt-lock");
        // Readers holding a read mark past the target read the commit's
        // frames: wait until they are gone, and keep them out meanwhile.
        var readers: u32 = 0;
        defer for (1..5) |r| {
            if (readers & slotBit(r) != 0) _ = shmLock(f, @intCast(wal_read_lock0 + r), 1, c.SQLITE_SHM_UNLOCK | c.SQLITE_SHM_EXCLUSIVE);
        };
        const keep = if (target_mx != 0) frameEnd(&target) else emptied_wal_size;
        const leave = after_prepare and got == file_hdr.len and conn.leavesFrames(std.mem.readInt(u32, file_hdr[8..12], .big), size - keep);
        var locked = false;
        var published = false;
        while (true) {
            if (!exclusive or locked or ckptLock(f)) {
                locked = true;
                errdefer if (exclusive) ckptUnlock(f);
                // The commit's frames must not have been copied into the
                // database file. Later commits reuse the frame numbers after
                // the target, so nBackfillAttempted goes back as well (#416).
                if (!try conn.undoAttempted(s, target_mx, if (target_mx == 0) wal_header_size else frameEnd(&target))) {
                    conn.log("fence member {d}: frames checkpointed", .{s});
                    last_recovery = "refused";
                    return error.ProtocolViolation;
                }
                var waiting = false;
                for (1..5) |r| {
                    if (readers & slotBit(r) != 0) continue;
                    const mark = @atomicLoad(u32, @as(*u32, @ptrCast(@alignCast(@volatileCast(shm + 100 + 4 * r)))), .seq_cst);
                    if (mark == 0xffffffff or mark <= target_mx) continue;
                    if (shmLock(f, @intCast(wal_read_lock0 + r), 1, c.SQLITE_SHM_LOCK | c.SQLITE_SHM_EXCLUSIVE) == c.SQLITE_OK) readers |= slotBit(r) else waiting = true;
                }
                if (!waiting) {
                    if (published) break;
                    if (fault.mutated("rollback-cut-first")) try conn.cutRolledBack(s, fd, wal, size, keep);
                    try publishRolledBack(s, f, &target, saved);
                    published = true;
                    if (!fault.mutated("rollback-one-look")) continue;
                    break;
                }
                if (exclusive and !fault.mutated("fence-ckpt-held")) {
                    ckptUnlock(f);
                    locked = false;
                }
            }
            if (monotonicNs() > deadline) return error.Busy;
            os.sleepUs(100);
        }
        defer if (exclusive) ckptUnlock(f);
        if (!leave and !fault.mutated("rollback-cut-first")) try conn.cutRolledBack(s, fd, wal, size, keep);
    }

    /// Whether the `bytes` of frames that a prepare wrote may stay in the WAL
    /// after its rollback (#555). No recovery accepts them: the prepare's
    /// commit frame has a wrong salt, and none before it ends a commit. The
    /// next commit writes over them. The cut costs a truncation and a sync per
    /// member, so it is made only for more frames than an automatic checkpoint
    /// leaves in a WAL (`Options.autocheckpoint`), because those checkpoints
    /// do not count these. The recovery of a prepare that died cuts always
    /// (`recoverFence`), as for any commit that did. `page_size` is that of
    /// the WAL's own header: the wal-index header that the rollback puts back
    /// has none if the prepare was the first write after an open.
    fn leavesFrames(conn: *const Conn, page_size: i64, bytes: i64) bool {
        if (fault.mutated("prep-cut-kept")) return false;
        const size = if (conn.autocheckpoint == 0) auto_checkpoint_frames else conn.autocheckpoint;
        const frames: i64 = framesFor(size, @intCast(page_size));
        return bytes <= frames * (wal_frame_header_size + page_size) or fault.mutated("prep-large-uncut");
    }

    /// `rollBackMember`: cut member s's WAL (`fd`, -1 if it has none) from
    /// `size` to `keep` bytes.
    fn cutRolledBack(conn: *Conn, s: usize, fd: c_int, wal: [:0]const u8, size: i64, keep: i64) Error!void {
        if (fd >= 0 and size > keep) {
            try truncateDurably(fd, wal, keep, "fence");
            conn.stats.discarded_bytes += @intCast(size - keep);
        }
        test_delay.hitm("fence-truncated-m", s);
    }

    /// `rollBackMember`: make `target` member s's wal-index header, unless
    /// it is already.
    fn publishRolledBack(s: usize, f: *File, target: *[48]u8, saved: *const [48]u8) Error!void {
        const shm = shmOf(f) orelse return error.ProtocolViolation;
        test_delay.hitm("fence-publish-m", s);
        var live: [48]u8 = undefined;
        const valid = readHeaderCopies(f, &live) orelse return error.ProtocolViolation;
        if (valid and std.mem.eql(u8, &live, target)) return;
        // A new change counter makes every connection drop its page cache.
        // Not for an empty WAL (#485): its header is then exactly the one a
        // reader's cut seals for the same state (`takeCut`: the window's
        // header with mxFrame 0 and the WAL's salts), the database file
        // alone, which the commit's frames never reached (the nBackfill
        // check above), so no cache is stale. A different header would make
        // SQLite open that reader's snapshot with read lock 0, which its
        // assertions forbid.
        if (hdrMx(target) != 0 or fault.mutated("fence-empty-bump")) {
            const change = std.mem.readInt(u32, (if (valid) &live else saved)[8..12], native_endian);
            std.mem.writeInt(u32, target[8..12], change +% 1, native_endian);
        }
        hdrSeal(target);
        for (target, 0..) |byte, k| shm[48 + k] = byte;
        shmBarrier(f);
        test_delay.hitm("fence-header-m", s);
        for (target, 0..) |byte, k| shm[k] = byte;
        shmBarrier(f);
        test_delay.hitm("fence-published-m", s);
    }

    // -- State --------------------------------------------------------------------------

    /// Some member is fenced now: a commit failed or died after publishing
    /// on part of its members, and fence recovery has not run yet.
    pub fn isBroken(conn: *Conn) bool {
        if (conn.snap == null) return false;
        return conn.pageMasks().fence != 0;
    }

    /// Some publication window is open now.
    pub fn windowOpen(conn: *Conn) bool {
        if (conn.snap == null) return false;
        return conn.pageMasks().win != 0;
    }

    /// A handle, this one or another, holds a writer slot now.
    pub fn writerPresent(conn: *Conn) bool {
        if (conn.role == .writer) return true;
        if (conn.lock_fd < 0) return false;
        for (0..max_writers) |w| {
            if (ofd.heldElsewhere(conn.lock_fd, lock_slot0 + @as(i64, @intCast(w)))) return true;
        }
        return false;
    }
};

/// The page module of the SQLite translation unit (src/zova_sqlite.c),
/// through which a resolution applies a prepare's images (#401).
extern fn zova_page_apply_register(db: ?*c.sqlite3) c_int;
extern fn zova_page_read(db: ?*c.sqlite3, schema: [*:0]const u8, pgno: c_uint, out: ?*anyopaque, out_len: c_int) c_int;

/// SQLite helper (`zova_sqlite.c`).
extern fn zova_set_changes(db: ?*c.sqlite3, changes: i64, total_changes: i64) void;
extern fn zova_rollback(db: ?*c.sqlite3) c_int;
extern fn zova_busy_timeout(db: ?*c.sqlite3) c_int;
extern fn zova_keep_index_terms(db: ?*c.sqlite3) void;
extern fn zova_temp_aside(db: ?*c.sqlite3, aside: *?*anyopaque) c_int;
extern fn zova_temp_settle(db: ?*c.sqlite3, aside: *anyopaque, commit: c_int) void;
extern fn zova_end_reads(db: ?*c.sqlite3) void;
extern fn zova_trip_reads(db: *c.sqlite3, schema: [*:0]const u8) void;
extern fn zova_unread_wal_header(db: *c.sqlite3, schema: [*:0]const u8) ?*[48]u8;
/// `sqlite3_step`, and `sqlite3_exec` without a callback, for what may run
/// beside an open write (#841).
extern fn zova_step(statement: *c.sqlite3_stmt, keep: c_int) c_int;
extern fn zova_exec(db: ?*c.sqlite3, sql: [*:0]const u8) c_int;
/// `sqlite3_prepare_v3`, after a schema reset that SQLite has put off (#924,
/// `zova_sqlite.c`). Nothing else prepares a statement.
pub extern fn zova_prepare(db: ?*c.sqlite3, sql: [*]const u8, len: c_int, flags: c_uint, out: *?*c.sqlite3_stmt, tail: ?*[*c]const u8) c_int;
/// The reset alone, for a call that reads the parsed schema itself.
extern fn zova_reset_schemas(db: ?*c.sqlite3) void;

/// Outcome of the last recovery this process ran: "none", "rollback" or
/// "refused".
pub var last_recovery: []const u8 = "none";

/// Whether the last recovery this process ran read the members' markers:
/// false when the last handle had closed cleanly and no member had a WAL
/// frame (`recover`).
pub var last_recovery_read_markers: bool = false;

/// The slots that a commit marker names and the open had no member for,
/// when that made this thread's last recovery refuse; else 0. An open passes
/// over a store whose file is missing (#356), so its slot is among them.
pub threadlocal var recovery_absent: u32 = 0;

/// The slot of the member whose -shm or -wal this thread's last recovery
/// could not open for writing, when that made it fail; else null.
pub threadlocal var recovery_unopened: ?u8 = null;

/// Whether this thread's last `Conn.open` rolled back an interrupted commit,
/// also if it failed after that.
pub threadlocal var recovery_dropped: bool = false;

/// The path of the store that made an open fail, for the error's detail.
pub const StorePath = struct {
    buf: [1100]u8 = undefined,
    len: usize = 0,

    fn set(self: *StorePath, path: []const u8) void {
        self.len = @min(path.len, self.buf.len);
        @memcpy(self.buf[0..self.len], path[0..self.len]);
    }

    /// The path, once. The next failure may overwrite it.
    pub fn take(self: *StorePath) ?[]const u8 {
        defer self.len = 0;
        return if (self.len == 0) null else self.buf[0..self.len];
    }
};

/// The store that made this thread's last claim fail with
/// `ProtocolViolation`: a dead bind lists it, the database that claimed it
/// last is gone, and its contents do not show whose it is (#710).
pub threadlocal var unclaimed: StorePath = .{};

/// The file that the VFS last refused to open on this thread: it is empty
/// beside a WAL, which SQLite would delete (#792).
pub threadlocal var emptied: StorePath = .{};

/// The store without a file that made this thread's last attach fail with
/// `Sqlite`, and its schema name, empty on a standby, whose rows name the
/// source's files.
pub threadlocal var missing: StorePath = .{};
pub threadlocal var missing_schema: StorePath = .{};

/// Before each attach, so that no failure inherits an older one's store.
fn forgetMissing() void {
    if (fault.mutated("old-missing-kept")) return;
    missing.len = 0;
    missing_schema.len = 0;
}

/// The store of another set that made this thread's last recovery fail with
/// `MemberOwned`: a commit that recovery keeps needs it.
pub threadlocal var elsewhere: StorePath = .{};

/// The store that made this thread's last open fail with `MemberOwned`: the
/// set that its record names lists it as well (#632).
pub threadlocal var shared: StorePath = .{};

/// The store that made this thread's last recovery fail with
/// `ProtocolViolation`: another set's bind reset its marker, and a commit
/// that names it may be torn (#716).
pub threadlocal var marker_reset: StorePath = .{};

/// The store that made this thread's last recovery fail with
/// `ProtocolViolation`: something other than Zova changed its file since the
/// set's last process ended (#631).
pub threadlocal var store_changed: StorePath = .{};
/// Whether that set is a standby.
pub threadlocal var store_changed_standby: bool = false;

/// The file that made this thread's last recovery fail with
/// `ProtocolViolation`: it lacks a commit that another member has under newer
/// ones (#937). Its WAL, and whether it is main.
pub threadlocal var lacks_commit: StorePath = .{};
pub threadlocal var lacks_commit_wal: StorePath = .{};
pub threadlocal var lacks_commit_main: bool = false;

/// The schema name of the store that made this thread's last recovery fail
/// with `ProtocolViolation`: main's file lists it at `relisted_from`, where
/// there is a file, and main's WAL at `relisted_to`, as after a relocation
/// that ended before its checkpoint (#820).
pub threadlocal var relisted: StorePath = .{};
pub threadlocal var relisted_from: StorePath = .{};
pub threadlocal var relisted_to: StorePath = .{};

/// Before each attempt to open a set, so that no error names a store of an
/// earlier attempt whose refusal nobody reported (#843). `Conn.open` forgets
/// `missing` itself.
pub fn forgetNamed() void {
    if (fault.mutated("old-names-kept")) return;
    for ([_]*StorePath{ &unclaimed, &emptied, &elsewhere, &shared, &marker_reset, &store_changed, &lacks_commit, &lacks_commit_wal, &relisted, &relisted_from, &relisted_to }) |name| name.len = 0;
}

pub const monotonicNs = os.monotonicNs;
pub const fileSize = os.fileSize;
