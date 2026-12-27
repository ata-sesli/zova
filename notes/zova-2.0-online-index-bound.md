# Online index: choosing a merge batch's end without a merge (#459, #484)

Status: built and tested on ff0fc642 (2.0.0-alpha.2), 2026-12-26. The measurement below is still to be done;
the change is kept only if it passes.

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
2. New: in test builds every batch compares its selection with the three passes and checks that the run's rowids
   are 1 to its last without a gap (`checkSelection`), so all of those builds check both, after a resume too.
   Shapes: NOCASE, `DESC`, NULLs, embedded NUL text, blobs, partial and unique; backlogs of
   0, 1, n and more than n entries, ties, and an exhausted run.
3. A mutation for the tie rule and one for the step back, both of which must be detected.
4. The query plan: both reads of the backlog use its index, without a sort.

## Measurement

`zova_online_index_benchmark <btrfs folder> 400000 1 40 <shape> gate 50 trace`, ReleaseFast, real fsync,
quiet PC. Four runs, one pass each: `unique` (the shape traced on #484) with ff0fc642, then with the change;
`composite` with the change, then with ff0fc642. Scaled from the trial below that takes 13 to 16 minutes, and the script
stops after 20. The maintainer chose this on 2026-12-27 in place of three pairs per shape with 1M rows (about 2 hours).

Reported from the trace: bound, append and hold per merge batch (mean, p50, p99), the merged entries per
batch, the hold divided by its estimate (#484's tail; the estimate is the previous batch's time per entry), and every
G4 value of both builds side by side.

**Equal results** here means that every finished index passes `integrity_check`, which the benchmark runs after
each online build and which compares the index with its table. The writers differ from run to run, so the indexes of two runs
cannot be compared with each other. The tests cover the same choice of batches.

**What it does not show:**

- Rare slow batches: with one pass a single slow sync can decide a maximum or a p99.
- The spread of a G4 value, for the same reason. A value that is a little worse cannot be told from noise.
- 1M rows, the size of the G4 qualification.

A trial on ff0fc642 (2026-12-26, composite, 100,000 rows, 1 pass, busy PC, so not a measurement) shows the
shape of the work: at most 31 backlog entries fell into one batch (p50 2 to 6), so the step back is short.
The bound took 6.2 to 7.5 ms on average, up to 19 ms, of a mean hold of 20 to 23 ms at 25% and 50% load.

Keep the change if results are equal, the bound's share of merge batches falls by at least half, and no G4 value gets
worse beyond the spread of its passes. Otherwise drop it and record why.
If a result is unclear, that is reported and the maintainer decides; there are no extra runs.

## #484

- Its primary direction is this change.
- Its secondary one, an estimate that knows the tail, is not included. The tail was measured on merge
  batches, so it is worth measuring again first.
- The slow device syncs in its failures 1 and 2 are not affected.
