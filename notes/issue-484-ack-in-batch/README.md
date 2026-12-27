# #484: the ack inside the batch's transaction (measurement only)

Evidence, not for merging. No change is approved.

`ackin` is this branch, `base` is main at 1eb088d5. 400k rows, duty 50, budget 40 ms, btrfs with real fsync, quiet PC, 8 runs in 475 s on 2026-12-27.

- Builds beside writers were 21-82% faster in 11 of 12 comparisons. One was 99% slower.
- The average batch cycle fell from 91 to 47 ms. The lock share rose from 28 to 43%.
- At 75% load, writers completed about 107 transactions per second instead of 124.
- Eight G4 limits passed on base and failed on ackin in the same round. All came with slow commits, which base had too in other runs. Two rounds do not show whether the change plays a part.
- The rule set beforehand was not met: at least 15% faster at every writer load in both rounds, and every limit that base passes also passes on ackin.
- Tests: `test-online-index` 86/86; `test-core` passed (451, 5 skipped); `test-change-capture` was not finished.

`run484.sh` made the runs, `cmp484.py` compares them. The scripts use the paths of the machine that ran them.
