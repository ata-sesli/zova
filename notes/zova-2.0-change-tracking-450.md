# #450 phase 1: prepared p99 and split retries, attribution (2026-12-18)

Attribution only. No production code changed. The C3 qualification numbers
in `notes/zova-2.0-change-tracking-c3.md` stay the regression baselines,
except the `split` row, which #545 redefined (section 3).
This note continues that note's section "#450 attribution (2026-12-13)",
which explained the prepared p50 excess (base-hash order, fixed in #457)
and left the p99 excess and the split retry source open.

## Summary

- **Prepared p99.** Tracking adds no tail cost of its own. Its p99 excess
  has two parts, and both follow from the pages tracking adds to each
  prepared transaction (4 to 6):
  1. the whole latency distribution moves up with those pages, and
     without checkpoint operations p99/p50 stays 1.3 to 1.4 with and
     without tracking;
  2. more pages per transaction mean more automatic checkpoints. With
     tracking, more than 1 % of operations run one, so the p99 operation
     is itself a checkpointing operation. Such an operation costs about
     +600 µs, with or without tracking: about 120 µs for the checkpoint at
     begin and about 490 µs because the prepare's rollback then truncates
     the restarted WAL to its header.
- **Split retries.** Tracking does not amplify them. The `t` writer
  starves:
  - It uses `db.begin()`, an optimistic transaction that counts every
    member as read, so its commit validates the vector member it never
    reads.
  - While the vector writer commits back to back, that validation fails
    with `Conflict` or `Busy` almost every time, and the `t` writer commits
    0 (tracked) or 8 to 16 (untracked) of its 2000 operations until the
    vector writer finishes.
  - Retries per operation therefore measure the length of that
    starvation divided by the cost of one attempt, and how many commits
    happen to slip through. In today's runs untracked showed more retries
    than tracked, the reverse of the C3 table.
  - With the `t` writer declared on main, there are no retries at all.
- **One defect found (liveness, not data).** An optimistic `begin`
  transaction cannot commit beside a continuous stream of Zova calls
  writing another member. This contradicts docs/concurrency.md ("It keeps
  making progress beside a stream of declared writers"). It was reported
  to lane C on 2026-12-18 at the time it was found, and filed as #545
  (docs and benchmark for 2.0, engine fix post-2.0 in #546).

## Method

- Benchmark: `zig build bench-change-capture -Doptimize=ReleaseFast --
  /dev/shm/z450 mw <passes>` on main 0150450, without eatmydata. The
  governor and CPU pinning were not changed.
- Load:
  - 0.4 to 1.5 during the runs quoted here;
  - the first exploratory pass ran at load 2 to 6 and is not quoted.
- Tracked and untracked samples interleave within every pass, in the same
  binary, so baseline and candidate share the build, the filesystem and
  the conditions.
- New for this attribution, opt-in and off by default: with
  `ZOVA_MW_DUMP=1`, each sample prints one `mwop` line per operation to
  stderr after its timed part. The default output is unchanged. Each line
  carries:
  - latency;
  - statement, prepare and resolution time;
  - sidecar bytes;
  - whether the operation ran an automatic checkpoint;
  - retries, with the stage and error of each retry (`mwcause`,
    `mwretry`);
  - the successful attempt's duration (the commit window);
  - the start time;
  - for prepared writers, the thread's minor faults and context switches
    during `prepare` (getrusage RUSAGE_THREAD).
- Two experiments were temporary and are not kept:
  - phase timers inside `Conn.prepare`, `preparePhaseTwo` and
    `rollBackMember` (src/cwal, reverted);
  - a benchmark switch that begins the split `t` writer declared on main
    only (`beginDeclared(.member(0))`).

## 1. Prepared-transaction p99

Five passes of 2000 operations per cell (`mw 5`), µs. Per-pass p99 spread
is at most 87.

| scenario | tracking | p50 | p99 | p99 without checkpoint ops | checkpoint ops per 2000 | pages per prepare |
|---|---|---|---|---|---|---|
| prepared | off | 399 | 590 | 556 | 6 | 3 |
| prepared | on | 613 | 941 | 816 | 16 | 7 or 9 |
| prepared4 | off | 539 | 839 | 740 | 14 | 7 |
| prepared4 | on | 757 | 1310 | 1001 | 24 | 11 or 13 |

Pages per prepare come from the sidecar size: a 4 KiB image plus its
4-byte page number per page, after a fixed header. With tracking, about
half of the prepares write two more pages than the other half (28 or
36 KiB for `prepared`).

### Where the excess goes

prepared4: +471 µs at p99.

- **+261 µs: the distribution moves up.** The non-checkpoint p99 rises
  from 740 to 1001 µs. That is the p50 delta (+218 µs) scaled by the same
  tail ratio, 1.3 to 1.4 in both modes.
  - The p50 delta is the per-page work from the 2026-12-13 attribution:
    each page is written to the WAL, read back, hashed at prepare and at
    resolution, written to the sidecar, rolled back, applied and written
    again.
  - Medians, untracked against tracked: statements 33 → 46, prepare
    300 → 427, resolution 191 → 269.
- **+210 µs: checkpoint operations reach the tail.**
  - A writer runs an automatic checkpoint at a write's begin once a
    member's WAL holds 1000 uncopied frames.
  - The number of such operations is therefore about 2000 × pages per
    transaction / 1000: 6, 16, 14 and 24 above, as predicted.
  - Untracked, they stay under 1 % of operations, so p99 lands just
    below them (839 against 740 without them).
  - Tracked prepared4 reaches 24 (1.2 %), so the p99 operation is one of
    them: 59 of the 60 slowest operations ran a checkpoint.

prepared: +352 µs at p99, of which +260 is the moved distribution and +92
is checkpoint operations (16 of 2000, 0.8 %, partly in the tail).

### What a checkpointing prepared operation costs

Medians from the temporary phase timers (`mw 2` and `mw 3`), µs:

| | normal op | checkpointing op |
|---|---|---|
| before the statements (begin, the checkpoint) | 11 | 108 to 150 |
| `prepare` total | 231 to 427 | 737 to 907 |
| inside it, `rollBackMember` | 49 to 56 | 537 to 543 |
| inside that, `truncateDurably` | 11 to 18 | 496 to 503 |
| resolution | unchanged | unchanged |

Tracking does not change these costs. The checkpointing operation costs
the same in all four cells; tracking only makes such operations more
frequent.

The mechanism:

1. The PASSIVE checkpoint at begin copies the whole WAL.
2. The prepare's first write restarts the WAL.
3. Phase two rolls the member back to its saved header.
4. For a restarted WAL, `rollBackMember` truncates the file to its header
   alone. A WAL cut to its header is the set's proof for recovery that it
   made the cut itself (see the comment above `rollBackMember`).
5. That cuts about 4 MiB (1000 frames) on /dev/shm, about 500 µs. A
   normal prepare cuts only its own rolled-back frames, 11 to 18 µs.

Minor faults and context switches during `prepare` are 0 at the median
and at p99 in every cell, for checkpointing operations too. Paging and
preemption are not part of the tail.

Not measured here: the same truncation on a real filesystem (btrfs or
ext4), where it also syncs. These numbers are /dev/shm only.

## 2. Split-member retries

Three passes (`mw 3`, load 1.1 to 1.3), with two writers:

- the `t` writer: `db.begin()`, update one row of `t` on main, `commit`;
  retry on `Conflict`, `Busy` or `BusySnapshot`;
- the vector writer: `putVector` into the bound vector store, a Zova call
  declared on that member only, back to back.

| | untracked | tracked |
|---|---|---|
| retries per op, per pass | 2.62 / 2.46 / 1.77 | 0.65 / 0.99 / 0.78 |
| retry stage and error | commit: 6944 Conflict, 6736 Busy | commit: 4130 Conflict, 694 Busy |
| `t` commits while the vector writer ran (about 175 ms) | 16 / 16 / 8 of 2000 | 0 / 0 / 0 of 2000 |
| operations with retries | 2 or 3 per pass | 1 per pass (the first) |
| retries in one such operation | 67 to 3788 | 1292 to 1971 |
| vector writer retries | 0 | 0 |

- **Where the retries happen.** The `t` writer's first operation retries
  until the vector writer has finished (20 to 180 ms).
  - Untracked, it sometimes slips one commit through, then starves again.
  - Tracked, its attempt (about 70 µs) never fits.
  - Its 1999 other operations run after the vector writer has finished.
  - So the `t` writer's p50 and p99 in `split` are effectively solo
    numbers. This is why the tracked p50 delta there equals solo's.
- **Why retries per op are noisy.** The figure equals starvation time
  divided by the cost of one attempt, and the number of lucky commits
  varies between passes. This explains the 0.26 → 0.57 in the C3 table and
  the 0.47 to 2.6 range across runs. It is not amplification by tracking.

### Source

The commit hook in `src/cwal/cwal.zig` validates every member as read for
an optimistic transaction started with `begin`
(`ro = conn.present & ~w`). The vector member fails that validation in two
ways:

- `ver[vector]` moved since the cut, because the vector writer commits
  about every 85 µs: `Conflict`.
- Validation then needs R[vector] SH without waiting (`tryR`), but the
  vector writer holds R[vector] EX from its declared begin to its commit,
  which is almost all of the time: `Busy`.

The `t` writer never reads the vector member. docs/concurrency.md
documents that `begin` counts every member as read.

### Check (temporary switch, `mw 3`)

With the `t` writer begun declared on main only, as a Zova call on main
would be:

- 0 retries in every pass, tracked and untracked;
- all 2000 `t` commits land while the vector writer runs;
- the two writers then really overlap:
  - the vector writer's p50 rises from about 84 to about 128 µs;
  - the `t` writer's tracked p50 delta is +56 µs, against +36 solo.

The current `split` row never measured that overlap.

## Decisions for lane C

Each is a plain decision. Nothing below is implemented.

### D1. Prepared p99 (#450 part 1)

**Recommendation:** (a), and move (b) to its own CWAL issue for the
composed-system review.

- **(a) Accept.** Record the attribution as above and close the prepared
  half of #450. Tracking has no tail cost of its own; its p99 excess
  follows from its extra pages. Keep the C3 rows as baselines. Possibly
  add the "p99 without checkpoint ops" column to the baseline table,
  since that is the stable tracking-specific number.
- **(b) CWAL prepare path, not tracking (lane S).** Remove the roughly
  490 µs truncation of a restarted WAL in a prepare's rollback, so that a
  checkpointing prepare costs what a checkpointing direct commit costs.
  - Benefit: tracked prepared4 p99 from about 1310 to about 1000-1050 µs
    on /dev/shm.
  - Risk: it touches the recovery rule that a WAL cut to its header
    proves the set cut it. It needs a design and crash coverage, and a
    real-filesystem measurement first.
- **(c)** No change to tracking. `Tracker.reclaim`, the 64 KiB threshold
  and a C3 round all stay out, as instructed.

### D2 and D3: decided (#545, 2026-12-18)

The starvation is filed as #545. For 2.0 the maintainer chose docs and
benchmark only, with no engine change; the engine fix (validate an
optimistic transaction only against the members it read) is post-2.0 in
#546. Section 3 records what changed.

The prepared half of #450 can close with D1 (a). The split half is
answered by #545: tracking does not amplify the retries.

## 3. The `split` row after #545

`split`'s `t` writer now runs its UPDATE as a SQL statement outside a
transaction. Such a statement counts only the members it reads (main), so
it no longer validates the vector member. The docs fix is in
docs/concurrency.md ("A `begin` transaction can wait indefinitely").

Five passes (`mw 5`), µs, on main 0150450 plus #547 and this change,
ReleaseFast, /dev/shm. Load was 3.4 to 4.0 from other lanes' builds, so
absolute numbers are noisier than in section 1. Tracked and untracked
still interleave in the same binary.

| row | untracked p50 / p99 | tracked p50 / p99 | delta p50 / p99 | wall per commit | retries/op |
|---|---|---|---|---|---|
| C3 baseline, `split` (`t` writer, `begin`) | 33.0 / 44.4 | 68.8 / 107.2 | +35.9 / +62.8 | 58.7 -> 78.6 | 0.26 -> 0.57 |
| C3 baseline, vector writer | 77.3 / 142.5 | 76.6 / 152.4 | -0.7 / +9.9 | | 0 -> 0 |
| new `split` (`t` writer, statement) | 28.0 / 118.4 | 69.0 / 184.2 | +41.0 / +65.7 | 52.2 -> 50.2 | 0 -> 0 |
| new, vector writer | 97.0 / 211.1 | 88.0 / 208.2 | -9.0 / -2.9 | | 0 -> 0 |
| same run, `solo` | 35.7 / 61.8 | 72.2 / 130.0 | +36.5 / +68.2 | 38.5 -> 76.1 | 0 -> 0 |

- **What the old row measured.** The old `t` writer starved behind the
  vector writer. Its p50 and p99 came from the operations that ran after
  the vector writer had finished, so they were solo numbers, and its
  retries were starvation divided by the cost of one attempt.
- **Retries now.** In every pass, tracked and untracked, all 2000 `t`
  commits land while the vector writer runs, and neither writer retries
  (`mw 3` with the dump).
- **Wall per commit** now counts two writers that overlap. It no longer
  rises with tracking (52 -> 50); the old row's 58.7 -> 78.6 was mostly
  the vector run plus the `t` writer's serial tail.
- **The tracking delta for `t`** is +41 / +66 µs, close to solo's
  +36 / +68 in the same run. Two members committing at once add no
  tracking cost beyond solo's, within this run's noise.
- **Overlap cost.** The p99 values of both writers rise above the C3
  baseline, tracked and untracked alike: the writers now really overlap,
  and this run was loaded.
- **The vector writer's** tracking delta stays within noise (it is
  untracked).

Not part of the row: with the `t` writer on `beginImmediate` instead (a
temporary switch, `mw 2`, load 3.5 to 7.4), it also makes progress:

- 0 retries;
- all 2000 commits during the vector run;
- but it waits for gaps between the vector writer's reservations: p99
  1.6 to 3.4 ms and maximum 13 to 24 ms, against p50 24 (untracked) or
  60 to 70 (tracked).

So docs/concurrency.md points to `beginImmediate` for progress, not for
latency.
