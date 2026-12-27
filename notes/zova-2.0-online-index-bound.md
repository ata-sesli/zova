# Online index: choosing a merge batch's end without a merge (#459, #484)

Status: built and tested on ff0fc642 (2.0.0-alpha.2), 2026-12-26. Measured on
2026-12-27 with one pass, and kept by the maintainer's decision (see Result).

## Problem

A build batch ends at `hi`, the (n+1)th entry of the run and the backlog
merged in index order (`batchOnce` in `src/online_index.zig`). If a pending
backlog entry lies below the run's own (n+1)th entry, the batch finds `hi`
with three passes over up to n+1 rows of each source:

1. `nextBound`: a `union all` of both sources, sorted, `limit 1 offset n`;
2. `countBelow(.run, n, hi)`;
3. `countBelow(.backlog, n, hi)`.

In the traced rerun on #484 (unique shape, 1M rows) that was 8.0 ms of a mean 15.7 ms batch body, and 87% of the
batches under writers took this path. It usually merges only a few entries.

## Design

Both sources are already sorted: the run by its rowid, the backlog by its index
`_zova_ib_chg_<tag>_e`. So `hi` can be found by stepping back from the run's
candidate, one step for each backlog entry below it.

Let R(i) be the run's entry at `run_pos + i` and B(i) the i-th pending entry, both
counted from 0. A missing entry sorts after every other one.

    j = 0
    while j <= n and B(j) < R(n - j): j += 1

    if j > 0 and (j > n or B(j-1) >= R(n-j)):
        hi = B(j-1), pop_count = j - 1
        run_count = n - j      if R(n-j) equals hi
                    n - j + 1  otherwise
    else if R(n-j) exists:
        hi = R(n-j), run_count = n - j, pop_count = j
    else:
        hi = null: the last batch, as today

After j steps the batch holds j backlog and n-j run entries. When the loop stops, the next
entry in the merged order is either R(n-j) or the backlog entry taken last.

**Ties.** The same entry can be in both sources: a changed row whose entry is what it was at the
snapshot. `hi` is then that entry and neither copy counts as below it, as today.

**Same result.** A script compared this rule with the present one (sort, then two
strict counts) on 400,000 random pairs of short lists, ties and exhausted sources included:
`hi`, `run_count` and `pop_count` were equal every time. That checks the rule, not the SQL.

## Statements

- The backlog is read by one statement in the order of its index. It stops after j + 1 rows. B(j-1), and the
  entry for the limit below, are read again by offset, in the same order.
- `B(j) < R(n-j)` is one statement, reset for each step: a point lookup of the run row
  by rowid, `union all` the bound values of B(j), sorted by the build's own `writeOrder`, with the
  source as the last key so that a tie counts as "not below". Collation, `DESC` and NULL order come
  from the code that orders the merge today. There is no second comparison rule.
- `hi` is turned into literals by the same `writeLiterals`.

`countBelow` stays for the first check (is any pending entry below the candidate). `nextBound`, now
`mergedBound`, and the two counts stay for large merges.

**Limit.** A step costs more than sorting a row, so for a merge of nearly n entries the step back was up to
28% slower than the three passes (one-column index). Above n / 2 steps the batch therefore uses the three passes.
No step is wasted on finding that out: B(j) < R(n-j) holds for every j up to the last step and for
none after it, so more than n / 2 steps are needed exactly if B(n/2) < R(n - n/2). That is one comparison.

**What the rule relies on.** R(i) is the row `run_pos + i`, so the run's rowids must have no gap. A snapshot drops
and creates the table and fills it with one ordered insert; nothing deletes from it or updates it, and a
resume takes a new snapshot. Popping only marks backlog rows. Both sources are temp tables of the build's own
connection, and nothing writes them between the batch's consume and its pop, so both are read in one state.

## What does not change

- The entries of each batch, their order, the coverage predicate, the durable build state, the
  log and the number of transactions. No stored-format change.
- Crash behaviour: the selection only reads, inside the batch's write transaction, before the first write.
- `adapt`, the 40 ms budget and all G4 limits, the 4.5x cap included.

## Cost

- Now: three passes over up to n+1 rows, whatever the backlog holds.
- Then: j + 1 lookups, where j is the number of backlog entries that the batch merges.
- Worst case, more than n / 2 merged entries: the three passes and one comparison.
- At the end of the run R(n-j) is missing for the first steps, and a step needs no comparison.

Time of the selection alone, best of 5, for a batch of n = 8,000 (ReleaseFast, in-memory database, busy PC:
it chose the limit and does not count as the measurement):

| merged entries | composite, now | composite, before | one column, now | one column, before |
|---:|---:|---:|---:|---:|
| 1 | 0.18 ms | 14.6 ms | 0.13 ms | 7.7 ms |
| 30 | 0.29 ms | 15.0 ms | 0.25 ms | 7.9 ms |
| 1,000 | 4.8 ms | 18.2 ms | 4.3 ms | 9.9 ms |
| 3,000 | 13.7 ms | 24.9 ms | 12.7 ms | 14.1 ms |
| 7,999 | 44.5 ms | 42.9 ms | 25.6 ms | 24.8 ms |

One effect to expect in the G4 table: cheaper merge batches let `adapt` choose larger ones, so
the number of batches should fall and holds stay near 20 ms.

## Tests

1. The existing equality tests (each shape against an offline `CREATE INDEX` under writes, batch
   sizes from 1 to the whole table, resume, unique, CWAL, crash).
2. New: in test builds every batch compares its selection with the three passes (`checkSelection`), and each
   snapshot, which a resume takes too, and the last batch check that the run's rowids are 1 to its last without a
   gap (`checkRun`), so all of those builds check both. Their time is in no cost of a batch, so `adapt` sizes the
   batches as in production.
   Shapes: NOCASE, `DESC`, NULLs, embedded NUL text, blobs, partial and unique; backlogs of
   0, 1, n and more than n entries, ties, and an exhausted run.
3. A mutation for the tie rule and one for the step back, both of which must be detected.
4. The query plan: both reads of the backlog use its index, without a sort.

## Measurement

`zova_online_index_benchmark <btrfs folder> 400000 1 40 <shape> gate 50 trace`, ReleaseFast, real fsync,
quiet PC. Four runs, one pass each: `unique` (the shape traced on #484) with ff0fc642, then with the change;
`composite` with the change, then with ff0fc642. Scaled from the trial below that takes 13 to 16 minutes, and the script
stops after 20 (the real run took 5). The maintainer chose this on 2026-12-27 in place of three pairs per shape with 1M rows (about 2 hours).

Reported from the trace: bound, append and hold per merge batch (mean, p50, p99), the merged entries per
batch, the hold divided by its estimate (#484's tail; the estimate is the previous batch's time per entry), and every
G4 value of both builds side by side.

**Equal results** here means that every finished index passes `integrity_check`, which the benchmark runs after
each online build and which compares the index with its table. The writers differ from run to run, so the indexes of two runs
cannot be compared with each other. The tests cover the same choice of batches.

A trial on ff0fc642 (2026-12-26, composite, 100,000 rows, 1 pass, busy PC, so not a measurement) shows the
shape of the work: at most 31 backlog entries fell into one batch (p50 2 to 6), so the step back is short.
The bound took 6.2 to 7.5 ms on average, up to 19 ms, of a mean hold of 20 to 23 ms at 25% and 50% load.

Keep the change if results are equal, the bound's share of merge batches falls by at least half, and no G4 value gets
worse beyond the spread of its passes. Otherwise drop it and record why.
If a result is unclear, that is reported and the maintainer decides; there are no extra runs.

## Result

Measured on 2026-12-27 with nothing else running on the PC: four runs in 293 s, binaries checked by their sha256
(ff0fc642 before, a9df3aa1 after). Every finished index passed `integrity_check`.

Merge batches under writers (25%, 50% and 75% load):

| | unique, before | unique, after | composite, before | composite, after |
|---|---:|---:|---:|---:|
| batches (merging) | 318 (270) | 160 (139) | 299 (256) | 162 (147) |
| entries per merge batch | 3,761 | 7,789 | 3,977 | 7,501 |
| bound, mean / p99 | 7.71 / 19.84 ms | 0.42 / 0.71 ms | 8.03 / 17.39 ms | 0.43 / 0.76 ms |
| append, mean / p99 | 5.74 / 14.61 ms | 11.29 / 24.60 ms | 5.91 / 13.07 ms | 11.13 / 25.90 ms |
| hold, mean / p99 | 20.84 / 41.82 ms | 20.19 / 34.32 ms | 21.05 / 37.27 ms | 26.35 / 36.72 ms |
| bound's share of the hold | 37.0% | 2.1% | 38.1% | 1.6% |
| hold / its estimate, p99 / max | 2.53 / 3.07 | 1.72 / 1.78 | 2.19 / 5.70 | 1.84 / 48.36 |

G4 values, the limits unchanged:

| Value | Load | Limit | unique, before | unique, after | composite, before | composite, after |
|---|---|---:|---:|---:|---:|---:|
| a build time / offline | no writers | 4.00 | 3.29 | 3.88 | 3.60 | 3.88 |
| b longest hold, ms | no writers | 100 | 37.88 | 60.28 | 46.98 | 52.63 |
| b longest hold, ms | 25% | 100 | 42.83 | 34.32 | **114.05** | **967.15** |
| b longest hold, ms | 50% | 100 | 43.08 | 35.54 | 36.35 | 35.57 |
| b longest hold, ms | 75% | 100 | 36.25 | 40.60 | 40.78 | 33.00 |
| c schedule | 25% | 1.15 | 1.04 | 1.06 | 1.03 | 1.01 |
| c schedule | 50% | 1.15 | 1.05 | 1.06 | 1.03 | 1.03 |
| c schedule | 75% | 1.15 | 1.05 | 1.04 | 1.03 | 1.02 |
| d lock amplification | 25% | 4.50 | 4.23 | 1.91 | 3.81 | **6.36** |
| d lock amplification | 50% | 4.50 | **5.13** | 2.13 | 3.83 | 2.04 |
| d lock amplification | 75% | 4.50 | **5.81** | 2.06 | **5.05** | 2.33 |
| d* lock amplification | 25% | 4.50 | 3.09 | 1.33 | 2.76 | 2.55 |
| d* lock amplification | 50% | 4.50 | 3.67 | 1.51 | 2.71 | 1.53 |
| d* lock amplification | 75% | 4.50 | 4.23 | 1.47 | 3.59 | 1.70 |
| e writer p99, ms | 25% | 100 | 49.30 | 36.62 | 41.92 | **287.64** |
| e writer p99, ms | 50% | 100 | 41.94 | 41.49 | 38.06 | 36.31 |
| e writer p99, ms | 75% | 100 | 39.81 | 37.77 | 38.85 | 38.80 |
| b longest hold, ms | cancel, no writers | 100 | 42.04 | 81.03 | 54.97 | 31.76 |
| b longest hold, ms | cancel, 50% | 100 | 34.73 | 35.61 | 42.52 | 35.09 |
| c schedule | cancel, 50% | 1.15 | 1.02 | 1.00 | 1.01 | 1.01 |
| e writer p99, ms | cancel, 50% | 100 | 36.64 | 41.85 | 38.79 | 39.38 |

Bold: over the limit. 14 of the 42 values are higher with the change. Two are over the limit only with it: d and e of
composite at 25%. Three are over it only without the change, all of them d: unique at 50% and 75%, and composite at 75%.
The longest hold of composite at 25% is over the limit in both builds, with 114 ms before and 967 ms after.

**The outlier.** Composite at 25% with the change, batch 16:

    T,composite,paced25,0,40,16,10365,10360,6,12942,378527,25727043,1343640,939697933,967147143,3213891741,41523663,1,1,611301,24964081,151661,83,12818,3191975831,21914466,0,0

It held the lock for 967.1 ms: 939.7 ms of that was the commit, 25.0 ms the append and 0.6 ms the bound. The
acknowledgement after it took 3,213.9 ms, 3,192.0 ms of that waiting. The time went into the disk, like the slow device
syncs of #484, and not into the choice of the batch's end. The 114 ms hold without the change is of the same kind but
smaller: 57.6 ms commit, 27.9 ms bound. Whether d and e of that load would be under the limit without this one batch
was not calculated.

The build of that load took 12.9 s, against 7.7 s before. The stall took about 4.1 s of it, and the build then paused
for 4.2 s, because it pauses after each batch for as long as the batch and its acknowledgement took. Without both, about
4.6 s remain. That agrees with unique at 25%, which had no stall: 4.7 s, against 7.7 s before.

**Values without writers.** `cancel0` merges nothing, and in `online0` one batch per run merges, with 5 to 16 ms of
bound in the whole build. Their differences, a's 3.29 to 3.88 included, therefore hardly come from the changed code. In
unique `online0` the commits took 394 ms instead of 242 ms, and the acknowledgements 314 ms instead of 258 ms. That is
the noise of one pass, but one pass cannot prove it.

**What one pass cannot show:**

- Rare slow batches: a single slow sync decides a maximum or a p99, as it did here.
- The spread of a G4 value, for the same reason. A value that is a little worse cannot be told from noise, so "no G4
  value worse beyond the spread" can be neither confirmed nor denied.
- 1M rows, the size of the G4 qualification.

**Decision.** The first two conditions are met: the results are equal, and the bound's share fell by far more than half.
The third, no G4 value worse beyond the spread of its passes, could not be shown with one pass. The maintainer accepted
the result on 2026-12-27, knowing that and the outlier, and the change is kept. No limit changed. G4 is still to be
qualified with 1M rows in Gate S (#370).

## #484

- Its primary direction is this change.
- Its secondary one, an estimate that knows the tail, is not included. The tail was measured on merge
  batches, so it is worth measuring again first.
- The slow device syncs in its failures 1 and 2 are not affected.
