# cwal-2: persistent slots, main-based identity and the shared page (#291)

This note records the cwal-2 layout as implemented for #291. #314 (multi-writer
engine) extends it; its own note, `notes/cwal-multiwriter-engine.md`, settles
the parts listed under "Left to #314". Alphas may change the sidecar layout;
beta.1 freezes it.

## Protocol value

- `_zova_meta.commit_protocol = 'cwal-2'` in main. `application_id` stays
  `0x5A435731` (`ZCW1`), so stable 1.x builds keep refusing the file before
  SQLite opens it.
- 2.0 opens `cwal-2` only (`commit_protocol.requireCurrent`):
  - `cwal-1` (a 1.6.0 `-Dexperimental-cwal` set) returns `MigrationRequired`.
    `cwal_set.readMembers` checks it through main's immutable connection, so
    the refusal writes nothing to any member file or sidecar. #297 converts.
  - any other value returns `UnsupportedZovaVersion`.
- `cwal_set.enable` writes `cwal-2`; no code writes `cwal-1`.

## Slots

- Main is slot 0. A store's slot is its `_zova_bound_stores.slot` (1-30,
  format 16, #308), fixed for the store's time in the set.
- `cwal_set.readMembers` builds the member list from every
  `_zova_bound_stores` row (`order by slot`), not one lookup per kind. Each
  member's schema is `<role>` for a `default` store, `<role>_<name>`
  otherwise (#309).
- `cwal.Options.slots` passes each path's slot to the engine. Without it, a
  list of n paths takes slots 0..n-1 (the standalone API, used by
  `prototypes/cwal/` with schemas `m<slot>`).
- `Conn.present: u32` holds the slot mask. Every per-member array
  (`paths`, `schemas`, `member_db`, `write_locked`, `guarded`, `own_fd`,
  `shm_heads`, ...) has `max_members = 31` entries indexed by slot, and loops
  run over the set bits of `present`.
- Slot-indexed on disk and in shared memory:
  - marker-table `mask`: bit `s` is slot `s`;
  - `SnapPage.hdr[s]`;
  - the VFS URI parameter `cwm=<slot>`.
- Recovery refuses (`ProtocolViolation`) a newest marker whose mask names a
  slot that is not present: the member list read at open lost a member that
  the last cross commit wrote.

## Identity

- `identity() = "cwal-2\n<main resolved path>\n<dev>:<ino>\n"`, with main's
  file id read at open (a missing main counts as `0:0`; it fails later when
  SQLite opens it).
- `setHash()` is the Wyhash of the same path and file id. The in-process
  registry uses it, so two handles of one main with different member lists
  (during a live bind or unbind, #295) find each other.
- `acquireMembers` writes the identity into each member's `-cwal-own`, with
  the existing rules: exclusive under `-cwal-mgate` to claim, shared while
  open, a member with more than one hard link refused, a member reached twice
  through different paths found by file id. A store claimed by another main
  returns `MemberOwned`.
- Windows uses the volume serial number and file index (#304).

## Shared page (`<main>-cwal-snap`, 4096 bytes)

| Offset | Field | Meaning |
| --- | --- | --- |
| 0 | `seq: u64` | seqlock for the publication window |
| 8 | `cross: u32` | the current or last window is a cross-file commit |
| 12 | `broken: u32` | a writer rolled back after a member published |
| 16 | `ckpt: u64` | checkpointer counter |
| 24 | `restart_due: u32` | the window may restart a member's WAL |
| 28 | `present: u32` | the set's slot mask |
| 32 | `generation: u64` | membership changes so far (#295) |
| 40 | `layout: u32` | page layout, `snap_layout = 2` |
| 44 | `reserved: [20]u8` | |
| 64 | `hdr: [31][48]u8` | per slot, the saved wal-index header |

- Offsets and size are asserted at compile time (`cwal.zig`, after
  `SnapPage`). `hdr` ends at byte 1552; the rest of the page is unused.
- An opener that is alone (gets `-cwal-alive` exclusive) writes `present`
  from its member list, `generation = 0` and `layout = 2`.
- An opener that is not alone and finds `layout != 2` returns
  `ProtocolViolation`: another process runs a build with another page.
- Each handle keeps its own `present` and `generation`. #295 defines what a
  handle does when the page's copy differs.

## Sidecars

A cwal-2 set has, created at create and enable time:

- next to main: `-cwal-gate`, `-cwal-alive`, `-cwal-writer`, `-cwal-live`,
  `-cwal-snap`;
- per member: `-cwal-own`, `-cwal-mgate`.

Test-hook builds also write `-cwal-debug`.

## Left to #314

#314's amendment builds multi-writer support into cwal-2, so there is no
cwal-3. Its design note decides, and this note will then point to it:

- the reservation and writer-slot lock file(s) that replace `-cwal-writer`
  (64 writable handles, D20), indexed by the slots above (`R[0..30]`);
- whether the multi-writer page (per slot `ver[s]`, `hdr[s]` and window
  state, commit entries, the fence) merges into `-cwal-snap`. The current page
  has 2544 unused bytes after `hdr`; whether that is enough depends on the
  entry sizes #314 chooses;
- the lock mapping per platform (OFD byte locks on Linux; macOS to be
  qualified; Windows in #304).

`present` and `generation` stay on whichever page #314 chooses.
