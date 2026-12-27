# Replication costs on a source: measurements and fewer syncs per cut (#601)

Measurements for the four points of #601 and a proposal for point 1 (fewer
syncs per cut). The proposal changes nothing: the cut's syncs and the 50 ms
default minimum cut interval stay as they are until the maintainer decides.
Point 2 (the token's own cost) is fixed in the same PR (see "Point 2").

## How it was measured

- `zova_replicated_prepare_benchmark <dir> 300 3 source-costs`
  (`src/replicated_prepare_benchmark.zig`, mode `source-costs`), ReleaseFast,
  with `LD_PRELOAD=bench/commit_modes_syncs.so` to count `fsync`/`fdatasync`
  calls.
- Linux 7.2 x86_64, btrfs on a SATA SSD (`/home`), real fsync (no
  eatmydata), load average 0.8 to 1.9, default CPU governor.
- Four runs on 2026-12-21, in the order base, candidate, base, candidate:
  base is `18f5382d`, candidate adds the token fix. Each run prints medians
  over 3 passes; the tables give the range over the runs. Cuts and commits
  run the same code in both builds, so their ranges cover all four runs.
- Syncs per cut and their order were also traced with `strace -y -T`
  (one-member set).
- A small C program measured the disk's own sync latencies (two runs of 200
  iterations each):

  | operation | p50 | p90 |
  |---|---|---|
  | one append + `fdatasync` | 4.4–4.7 ms | 5.2–5.5 ms |
  | two files, one after the other | 9.0–9.5 ms | 10.3–11.0 ms |
  | two files, concurrently (two threads) | 5.3–5.6 ms | 7.2–7.7 ms |
  | new file + `fsync` + rename + directory `fsync` | 7.8–8.2 ms | 9.3–9.4 ms |

## Point 1: syncs per cut

A cut of a one-member set after one commit makes 6 syncs, in this order:

1. `archive-0` (`fdatasync`): the cut's copy of the new frames
   (`Source.copy`).
2. `state` (`fdatasync`): the copy's state store (new `cumulative`).
3. `segment-…` (`fsync`): the envelope (plus the directory for a new
   segment).
4. `state` (`fdatasync`): `durable_k = k`.
5. `archive-0.new` (`fsync`), then a rename: the archive is replaced by an
   empty one whose base is the cut (`createArchive`).
6. the `-repl` directory (`fsync`).

With n members it is 4n + 2: per member an archive sync, a state store and
the two syncs of the archive's replacement, plus the segment and the final
state store. A cut with nothing new (`cut_empty`) still writes an envelope:
2 syncs.

| metric | p50 | p99 | syncs per op |
|---|---|---|---|
| cut after one commit | 27.3–27.7 ms | 31–83 ms | 6.00 |
| cut with nothing new | 12.3–14.0 ms | 20–33 ms | 2.00 |

About 4.6 ms per sync on this disk. The replacement of the archive (steps 5
and 6) alone costs about 8 ms.

## Point 2: `commitToken` cost per call

`Conn.replToken` takes the history lock. The outermost `Source.lock` loads
the durable state on every call: a 16 KiB `pread` of the state file, then
`decodeFile`, which checks the CRC-32C of both 8 KiB slots and parses them.

Fix: `repl_state.File` keeps the bytes of its last decoding load and the
state they decode to. A load that reads the same 16 KiB again returns that
state without decoding; a store drops it. Decoding is a pure function of the
bytes, so the result is the same as before, and the file is still read under
the lock on every call: a store by another handle, a crash's torn slot or
corruption changes the bytes and is decoded as before. Nothing durable, no
lock order and no shared-memory layout changes.

| metric | base p50 | candidate p50 | base p99 | candidate p99 |
|---|---|---|---|---|
| token, nothing changed | 58–65 µs | 32–37 µs | 81–86 µs | 55–69 µs |
| token after a commit | 80 µs | 50 µs | 127–133 µs | 80–84 µs |

What remains is the lock, the 16 KiB read and the byte comparison, plus
`tokenPosition` (copy lag and archive base). Avoiding the read itself would
need a shared-memory copy of the durable state kept in step with every store
by every handle and process; that is not part of this fix.

Tests: `src/replication_state_tests.zig` ("#601: a load decodes the state
again only when its bytes changed…": two handles, a store by the other
handle, a corrupt newest slot that falls back to the older one, a store
after it) and the hooked mutation `repl-state-stale-decode` (a load that
returns its last decoded state whatever the bytes) in
`src/replication_crash_tests.zig`, which that test catches.

## Point 3: commit cost, replication on and off

Single writer, one commit per transaction, real fsync, 300 commits per pass.
"on" is a replicated set with no producer running; "on + producer" also runs
the producer at the default 50 ms minimum interval.

| configuration | commits/s | CPU per commit | syncs per commit |
|---|---|---|---|
| off | 204–220 | 1033–1231 µs | 1.01 |
| on | 194–221 | 883–1173 µs | 1.01 |
| on + producer | 128–144 | 1726–1837 µs | 1.41–1.44 |

With real fsync, enabling replication adds no measurable work to a commit:
the differences between off and on are within the run-to-run spread. The
14% the issue reports was measured without fsync, where CPU is all there is;
this run does not cover that case. Running the producer costs about a third
of the commit rate here, because its cuts add 0.4 syncs per commit on the
same disk.

## Point 4: synchronous writes at a few cut intervals

Each writer commits, takes a token, and waits until the history's position
reaches it (polled every 0.5 ms); the producer cuts at the given minimum
interval. 3 seconds per configuration.

| interval | writers | writes/s | syncs per write | cuts/s |
|---|---|---|---|---|
| 2 ms | 1 | 28.8–30.1 | 7.03 | 28.8–30.1 |
| 2 ms | 4 | 53.3–56.7 | 4.05–4.07 | 26.8–28.5 |
| 10 ms | 1 | 25.6–26.9 | 7.04 | 25.6–26.9 |
| 10 ms | 4 | 57.7–60.0 | 3.45–3.46 | 23.4–24.3 |
| 50 ms | 1 | 12.6–13.0 | 7.08 | 12.6–13.0 |
| 50 ms | 4 | 48.7–50.4 | 2.57–2.61 | 12.6–12.8 |

One writer waits for a full cut after each commit: about 33 ms (27.5 ms cut
plus the commit) at 2 ms, and the interval plus the cut at 50 ms. With four
writers, cuts batch several writes. On this disk a shorter interval is not
slower, unlike the issue's figures; in both, the cut's syncs bound the rate.
A shorter default interval only pays off once a cut costs fewer syncs.

## Proposal for point 1: fewer syncs per cut

Estimates use 4.6 ms per sync and the measured times above; only the 2-sync
case is measured (`cut_empty`).

| option | syncs, 1 member | syncs, n members | cut p50 (estimate) | format change |
|---|---|---|---|---|
| today | 6 | 4n + 2 | 27.5 ms (measured) | – |
| A: one state store per cut | 5 | 3n + 2 | ~23 ms | no |
| B: replace the archive only past a size | 4 | 2n + 2 | ~19 ms | no |
| A + B | 3 | n + 2 | ~14 ms | no |
| A + B, archive and segment synced concurrently | 3 (2 in sequence) | n + 2 | ~10 ms | no |
| D: envelope built from the WAL, archive only before a WAL restart | 2 | 2 | ~12 ms (as `cut_empty`) | needs analysis |

**A. One state store per cut.** The cut's copy appends archive records but
does not store the state. The cut writes the envelope, syncs the archives
and the segment, then stores once: the copied positions and `durable_k`
together. The invariants stay: the state never counts archive records that
are not durable, and `durable_k` never counts an envelope that is not
durable. A copy outside a cut (the G1 gate before a WAL restart) keeps its
own store.

Coverage: new crash points between the archive append, the envelope, the
syncs and the store; the kill sweep "a source copy and cut killed at every
event…" and the #493 power-loss sweeps (same, second and reopened handle)
over the new order; S1 ENOSPC and EIO at each new write and sync; mutations
that store before the archive sync and that count `durable_k` before the
segment sync.

**B. Replace the archive only past a size threshold.** Today every cut
replaces each member's archive with an empty one based at the cut. The
records before the base are already in durable envelopes, and the cut
already reads past the base when a replacement failed ("A failure keeps the
old archive, which the next cut reads past", `repl_history.cut`). B makes
that the normal path: replace only when the archive holds more than a
threshold (for example 64 MiB, the segment size) or the incarnation changes.
Disk use grows by up to the threshold per member.

Coverage: the threshold lowered in tests (as `Source.rotate_bytes` is), so
both paths run in the existing suites; kill and power-loss sweeps over a
replacement at the threshold; other handles' archive descriptors
(`archives_k`) across cuts that do not replace; retention and the disk
figures in docs/replication.md ("Costs").

**A + B.** Archive syncs, segment, one state store: n + 2 syncs, about half
of today's cut time for one member. The archive and segment syncs have no
order between them (both must finish before the store), so they could run
concurrently: about two sync latencies instead of three. That needs a thread
or an asynchronous sync inside the engine, and an ENOSPC or EIO in one of
them while the other succeeds must be covered. Latency only: the sync count
stays the same.

**D. Envelope from the WAL.** The cut's read transaction already protects
the WAL frames up to the cut (no restart, no backfill past it). The cut could
build the envelope from those frames directly and copy into the archive only
what a WAL restart would otherwise lose (the G1 gate's copy). A cut would
then sync only the segment and the state: 2 syncs, as `cut_empty` today. This
changes what the archive and `cumulative` mean, the envelope builder and
recovery, so it needs a design note, a model check (tests/models), every
#360, #493 and S1 crash suite again, and possibly a change to stored state
(format 16 is unreleased, but stored-byte changes need authorization).

**Recommendation:** A + B first: no format change, about half the cut time,
and B reuses a path the cut already has. D only if S5 shows that A + B is not
enough. The concurrent sync is a separate, later choice. The default cut
interval stays at 50 ms until S5, which should measure it after the chosen
option.

Decision (2026-12-27): A + B, with the threshold at 64 MiB and no change to
the stored format.

## Implementation of A + B

- `Source.append` copies frames into the archive and moves the member's
  position in memory only. `Source.uncounted` marks its archive, and every
  state store first syncs all marked archives. So no store, whoever makes it,
  counts records that are not durable. `Source.copy` (the gate, the close, the
  producer's copy) is `append` and a store, as before.
- `cut` appends for every member, writes and syncs the envelope, and stores the
  state once: positions, `durable_k`, the open set and retention together.
- A cut that fails after an append still stores the positions. The frames are
  archived, so the WALs can restart, and the next cut takes them.
- A cut that adopts a new WAL generation stores that adoption at once, as
  before. That store also syncs the archives appended to earlier in the cut.
- An archive is replaced only when its records take more than
  `Source.archive_bytes` (64 MiB). The next cut starts at the last envelope's
  position in it.
- `commitToken` and the status count the records past the last envelope, not
  past the archive's base.

**A crash inside a cut** before its store loses the copies: the stored position
is the one before the cut, and the records past it are a torn tail that the
next append cuts off. No WAL has restarted meanwhile, because the cut holds the
state lock that the gate needs. `tests/models/replication/m1_source.py` treats
a cut as one step, so this is a state it already covers.

**The power-loss model** holds unsynced writes back from the file, and a cut
now reads records that it has appended but not synced. `readArchive` shows them
to the process that wrote them, as the page cache does.

**Syncs measured after the change** (2026-12-27, commit `418191ac`, the same
benchmark, disk and real fsync, 300 operations, medians over 3 passes):

| operation, set with one file | before | after |
|---|---|---|
| cut after one commit | 6.00 | 3.00 |
| cut with nothing new | 2.00 | 2.00 |
| commit, with the producer at 50 ms | 1.41–1.44 | 1.23 |

The three syncs are the archive, the segment and the state. For n files with
new pages the test of the order of archive syncs and state stores gives n
archive syncs and one store, so n + 2 with the segment, instead of 4n + 2. A
new segment adds a directory sync, and an archive past 64 MiB the two syncs of
its replacement. The PC ran other tests at the same time, so this run gives no
latencies: S5 measures them.
