# Issue #265: read throughput over 1, 2, 4 and 8 readers with an active writer

## Result

With one writer committing 100 times a second, WAL read throughput grows
almost linearly to 4 readers (4.2x the 1-reader rate) and reaches 4.5x at 8
readers, where the readers and the writer share the machine's 8 hardware
threads. The writer keeps its full rate at every reader count. In
rollback-journal mode the same readers reach 21,150 to 49,100 reads/s, 49-61%
of the WAL rate from 2 readers up. With one reader the writer falls behind
its offered rate (82 of 100 commits/s); see "Not explained".

## Method

- Harness: `bench/reader_scaling_265.zig`, built with
  `zig build build-stress-265 -Doptimize=ReleaseFast`. Also run by
  `scripts/stress-multi-handle.sh`.
- Linux x86-64, Intel i7-6700HQ (4 cores, 8 threads), btrfs on SSD, so commits
  pay for real fsyncs. Zig 0.17.0, SQLite 3.53.4, base `84cb2aa`.
- One file per journal mode, seeded with 2,000 objects of 4 KiB and 20,000 KV
  entries; seeding is excluded. A pool with 8 reader handles; each point uses
  the first N.
- Each reader loops on one `getObject` of a random object (several
  statements in one read transaction) plus one `kvGet` of a random key; a loop
  counts as one read. The writer stores one new 4 KiB object and replaces one
  KV entry per commit, paced at 100 commits/s against its start time.
- One discarded 5 s warm-up point per mode after seeding, then 3 trials of
  5 s per point. Medians over the trials.

## Results

Reads per second, all readers together, median of 3 trials:

| Readers | Rollback journal | per reader | Writer commits/s | WAL | per reader | Writer commits/s |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 7,521 | 7,521 | 81.7 | 17,977 | 17,977 | 100.2 |
| 2 | 21,150 | 10,575 | 96.0 | 39,759 | 19,880 | 100.2 |
| 4 | 37,400 | 9,350 | 98.9 | 75,768 | 18,942 | 100.2 |
| 8 | 49,100 | 6,137 | 99.9 | 80,898 | 10,112 | 100.2 |

Trial ranges: WAL points vary by under 2%. Rollback-journal points vary more:
1 reader 5,187-8,194 (rising with each trial), 4 readers 35,700-45,119.

## Not explained

- Rollback journal, 1 to 2 readers scales by 2.8x, more than the reader
  count. The 1-reader point also rises trial over trial. Both suggest lock
  hand-off timing between one reader and the writer (SQLite's busy handler
  sleeps between retries), but this was not measured.
- The 8-reader WAL point is limited by the 8 hardware threads; a larger
  machine is needed to see scaling past 4.
