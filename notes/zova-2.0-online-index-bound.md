# Online index: choosing a merge batch's end without a merge (#459, #484)

Status: proposal, 2026-12-26, on ff0fc642 (2.0.0-alpha.2). Nothing is built yet.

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

## Proposal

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

- The backlog is read by one statement in the order of its index. It stops after j + 1 rows.
- `B(j) < R(n-j)` is one statement, reset for each step: a point lookup of the run row
  by rowid, `union all` the bound values of B(j), sorted by the build's own `writeOrder`, with the
  source as the last key so that a tie counts as "not below". Collation, `DESC` and NULL order come
  from the code that orders the merge today. There is no second comparison rule.
- `hi` is turned into literals by the same `writeLiterals`.

`countBelow` stays for the first check (is any pending entry below the candidate). `nextBound` goes.

## What does not change

- The entries of each batch, their order, the coverage predicate, the durable build state, the
  log and the number of transactions. No stored-format change.
- Crash behaviour: the selection only reads, inside the batch's write transaction, before the first write.
- `adapt`, the 40 ms budget and all G4 limits, the 4.5x cap included.

## Cost

- Now: three passes over up to n+1 rows, whatever the backlog holds.
- Then: j + 1 lookups, where j is the number of backlog entries that the batch merges.
- Worst case: the backlog has many entries below the candidate, so j comes close to n. Each step is then
  a lookup and a two-row sort. I expect about the present cost there, and will measure it. If it is
  worse, the build can keep the present statement for a backlog above a limit.
- At the end of the run R(n-j) is missing for the first steps, and a step needs no comparison.

One effect to expect in the G4 table: cheaper merge batches let `adapt` choose larger ones, so
the number of batches should fall and holds stay near 20 ms.

## Tests

1. The existing equality tests (each shape against an offline `CREATE INDEX` under writes, batch
   sizes from 1 to the whole table, resume, unique, CWAL, crash).
2. New: at every batch of those builds, the new selection equals the present statements, which move to the test.
   Shapes: NOCASE, `DESC`, NULLs, embedded NUL text, blobs, partial and unique; backlogs of
   0, 1, n and more than n entries, ties, and an exhausted run.
3. A mutation for the tie rule and one for the step back, both of which must be detected.
4. The query plan: no sort of more than two rows on the merge path.

## Measurement

`zova_online_index_benchmark <btrfs folder> 1000000 1 40 <shape> gate 50 trace`, ReleaseFast, real fsync,
quiet PC. One pass of one shape is one run, and ff0fc642 and the change take turns, so both see the same
conditions and no run is long. Three such pairs for `unique` (the shape traced on #484) and three for
`composite`. Scaled from the trial below, one pass should take 8 to 10 minutes: about 20 minutes for a pair and 2 hours for
all six pairs, which can be spread over several windows. Reported from the trace: bound, append and hold per
merge batch (mean, p50, p99), the merged entries per batch, the hold divided by its estimate (#484's tail),
and the whole G4 table for both.

A trial on ff0fc642 (2026-12-26, composite, 100,000 rows, 1 pass, busy PC, so not a measurement) shows the
shape of the work: at most 31 backlog entries fell into one batch (p50 2 to 6), so the step back is short.
The bound took 6.2 to 7.5 ms on average, up to 19 ms, of a mean hold of 20 to 23 ms at 25% and 50% load.

Keep the change if results are equal, the bound's share of merge batches falls by at least half, and no G4 value gets
worse beyond the spread of its passes. Otherwise drop it and record why.

## #484

- Its primary direction is this change.
- Its secondary one, an estimate that knows the tail, is not included. The tail was measured on merge
  batches, so it is worth measuring again first.
- The slow device syncs in its failures 1 and 2 are not affected.
