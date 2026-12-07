# Source history engine (#360, RW4)

Implementation note for the source side of replication: how a
replication-enabled CWAL set keeps every committed WAL frame of every
streaming member until it is copied. The design and decisions F1-F18 are
in the maintainer's `notes/zova-2.0-replication-design.md`; the prototype
evidence is on `work/replication-prototype` (`prototypes/replication/REPORT.md`,
"the report").

#360 lands as stacked pull requests:

1. **Copy, gate and generations** (this part): the per-member archive, the
   state's per-member position, the G1 gate, the last-close rule, the copy
   before a RESTART or TRUNCATE checkpoint with an immediate refusal (F16),
   post-commit observation, generation adoption, seals, resume, and
   discontinuity detection at each copy.
2. **Cuts and envelopes**: `takeCut(full)`, envelopes and segments built
   from the archives (`docs/replication-format.md`), `durable_k`, archive
   reclamation, offline replay that matches every cut (E3).
3. **Open-time checks and qualification**: the discontinuity check at open
   (history id against main), explicit re-mint (F10), the multi-writer
   matrix (A3), the kill matrix (A1), and the A8 no-cost measurement. The
   model row A6 may move to RW11 (#367).

## Layers

- **Archive** `<main>-repl/archive-<slot>`: a 64-byte header (magic
  `ZOVAHARC`, version 1, slot, page size, the member's incarnation, the
  history id, `base` = the cumulative count of the first record) followed by
  one 24-byte record header plus page image per copied WAL frame:
  generation, WAL frame number, page number, commit database size (0 for a
  non-commit frame), CRC-32C. The archive is created through a temporary
  name, synced, renamed and the directory synced (#302).
- **State** `<main>-repl/state` (`repl_state.zig`): per member, the
  generation, the last copied frame of it, the cumulative count, the
  generation's salts and the checksum of the last copied frame, and a seal
  (`restart` or `delete`, its frame and the salts of the generation it
  belongs to). Every store that advances a position passes the archive
  descriptor to `File.store`, which syncs it first (P-S1). These fields use
  the member record's formerly reserved bytes 40-63; format 16 is
  unreleased and no retained fixture has a state file.
- **Shared page** (layout 7, unreleased): `seen[slot]` = seen tag of the
  generation's salts (32 bits) and the highest committed frame any handle
  has observed in it (32 bits); copy counters.

## Where copies happen

Copies run only where no commit window of the member can be open, so CWAL
recovery, which may cut a WAL back to its last published frame, never cuts a
copied frame:

- `checkpointMemberMode`, RESTART or TRUNCATE, under R[m] EX (fences are
  recovered first), through `Source.beforeRestart`;
- the last close, when the handle holds the set alone (`alone_held`);
- the producer at cuts (part 2).

The WAL is read through SQLite's own file object for it
(`SQLITE_FCNTL_JOURNAL_POINTER`), so no WAL path is named here and the copy
goes through the CWAL VFS like every other read.

## Gate

SQLite restarts a WAL (writer, `walRestartLog`) and truncates it (RESTART or
TRUNCATE checkpoint) only after taking read slots 1..4 EXCLUSIVE in one
request. `ioShmLock` passes that request to `Source.gate`, which takes the
state lock without waiting and allows only if the live WAL's salts are the
current generation's, its committed end is the copied end, and no handle saw
a later frame. It then stores a seal at that frame before SQLite continues.
Any error refuses (fail closed). A member without a stream and an
invalidated history are not held back.

The checkpoint path copies and seals first (`beforeRestart`) and keeps the
state lock through the checkpoint; the gate inside nests. If the copy
fails, the checkpoint returns at once with `ran = false` (the public
`checkpoint` reports `busy`) without calling SQLite, so a refused checkpoint
never waits out the busy timeout (F16).

SQLite's last close deletes the WAL without the range lock. `closeAllows`
copies and seals `delete` first; if that fails the handle sets
`SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE` and the WAL stays for the next opener.

In the current CWAL engine a writer's own WAL restart is usually blocked
anyway by another reader's slot lock; the tests show the gate refusing it
when SQLite does ask.

## Generations and continuity

Salts only tell whether the live WAL is still the generation the state
records. A different live generation is adopted (generation + 1, stored
durably) only if it is continuous:

- **sealed**: the current generation has a seal at its copied end and no
  handle saw a frame past it: the restart was gated;
- **empty**: nothing copied or seen in the current generation;
- **resumed**: the current generation is empty and the live WAL is the
  sealed previous one again, at or past its seal. A wal-index rebuilt from
  the WAL file drops a restart that wrote no frame yet. Copying continues
  from the seal.

Anything else is a discontinuity: the invalidation (reason 3,
`discontinuity`) is stored before anything continues, `Source.check`
reports `ReplicationHistoryDiscontinuity`, and the gate stops holding the
WAL back. A live WAL with fewer committed frames than copied in the same
generation is accepted only if the last copied frame is still in the file
with the recorded salts and checksum.

The seen tag is a 32-bit hash of the salts. Two consecutive generations
with equal tags (probability 2^-32 per restart) make the post-commit path
skip an adoption, and may later turn into a false discontinuity. That
fails closed.

## Durable work outside copies

Normal commits do none: the WAL hook raises `seen` with one atomic
operation. Two rare events store the state from a writer's path: the first
commit of a new generation (its adoption, once per generation) and a seal
taken inside a writer's WAL restart (once per restart). Both are bounded by
the number of generations, not by commits.

## Not in this part

- Starting a history is `Conn.replStart` (each member's stream begins at
  its live WAL's committed end). Enable and disable are #359; enable's
  commit point is the state file. A writer open that finds the history
  never started (not invalidated, no envelope, every member absent) calls
  `replStart` under the open/close gate, which finishes an enable
  interrupted between its commit point and the streams' start. In any
  other state an absent member stays absent.
- Public errors and their C mapping (O3, #366); policies, limits and
  backpressure (#361); the producer process (#362).
