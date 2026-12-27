# Prototype: a store file replaced after a killed process (#631 part 2)

Result of the prototype on branch `work/issue-631-after-kill-prototype`, which
was not merged. Variant S with the gap closed was built from it. Part 1 (a file
replaced after a clean close) is a separate change.
The design is in `cwal-store-file-safety.md`, section 3.

## The case

A process that has the set open is killed. One store file is then replaced by
an older copy, for example by a restore. Part 1 does not see this: its stamps
are written by the last clean close only.

With part 1 alone, four of the eight combinations below open with a committed
transaction lost and no error:

| The killed process's last commit | State at the kill | The store's old `-wal` | Part 1 | Prototype |
| --- | --- | --- | --- | --- |
| store only | in the WAL | removed | opens, commit lost | refused |
| store and main | in the WAL | removed | opens, commit lost | refused |
| store only | checkpointed | removed | opens, commit lost | refused |
| store and main | checkpointed | removed | refused | refused |
| store only | in the WAL | left there | opens, nothing lost | refused |
| store and main | in the WAL | left there | opens, nothing lost | refused |
| store only | checkpointed | left there | opens, commit lost | refused |
| store and main | checkpointed | left there | refused | refused |

## How the prototype works

`-cwal-snap` gets one more entry per member: the size and modification time
that its database file must have now, with a checksum (layout 11, 24 bytes per
member, in unused space). Only a checkpoint changes a database file, so:

1. before the first write of a checkpoint the entry becomes "unknown";
2. after SQLite's sync of the file the entry gets the new size and time;
3. the first open after the last process ended compares. A store that differs
   from a known entry while main equals its own is refused, as in part 1.

An unknown entry refuses nothing.

## Power loss

The page is a shared mapping, so after a power loss each 4 KiB page of it can
be older than the database files. An old entry beside a newer file would refuse
a healthy set. Two ways to prevent that:

- **S, sync.** Step 1 also writes the entry to the disk (`msync`) before the
  file changes. Then the disk never has a known entry that is older than the
  file. Costs one more sync per member and checkpoint.
- **B, boot identity.** The page also records which start of the computer
  wrote it, and a later start ignores the entries. No sync, but it needs a boot
  identity on every platform, which Zova does not have: Linux and macOS offer
  one, for Windows none is confirmed.

Results over a kill or a power loss at each of 289 events of two sessions with
checkpoints, in a set that only Zova wrote (false refusals):

| Variant | Kill | Power loss |
| --- | --- | --- |
| S | 0 | 0 (three seeds) |
| no sync, no boot identity | 0 | 83 |
| test of the test: step 1 left out | 69 | not run |

So one of S or B is necessary. The power-loss model covers it: the model of
`-cwal-snap` already returns older versions of each page, and it found the 83.
What the model does not cover: the modification time itself. It must be on the
disk when the file is synced. SQLite uses `fsync` here (not `fdatasync`), which
keeps it on Linux and macOS. Windows may set the time as late as the close of
the file, so step 2 has to be tested there before a real fix.

S also finds many replacements after a power loss: 60 of 60 with the commit
still in the WAL, 38 of 60 with it checkpointed. The rest stays undetected.

## What variant S costs

Measured on one machine (a SATA SSD, btrfs, real `fsync`, nothing else
running), four rounds with the variants interleaved, two or three with 31
files. "Gap closed" also syncs a database file that a checkpoint wrote but did
not finish. `ZOVA_LIVE` selects the variant.

Time of a passive checkpoint of the whole set, two commits after the last one,
median of the rounds' medians:

| Files | Off | No sync | S | S, gap closed |
| --- | --- | --- | --- | --- |
| 1 | 4.5 ms | 4.9 ms | 9.2 ms | 9.9 ms |
| 3 | 16.0 ms | 17.6 ms | 28.8 ms | 29.3 ms |
| 31 | 170 ms | 169 ms | 299 ms | 309 ms |

So S costs one sync, 4.2 to 4.7 ms here, for each file that the checkpoint
writes. The syncs of one checkpoint of a whole set could be one; the automatic
checkpoints take one file at a time, so nothing is saved there.

The same with a reader that keeps every checkpoint incomplete, mean per round
(not every round writes to every file):

| Files | Off | S | S, gap closed |
| --- | --- | --- | --- |
| 1 | 0.18 ms | 0.24 ms | 8.7 ms |
| 3 | 0.47 ms | 0.79 ms | 14.8 ms |
| 31 | 2.5 ms | 7.1 ms | 37 ms |

SQLite syncs no database file in such a checkpoint, so closing the gap adds
that sync and the one of the page, about 9 ms for each file written, to a
checkpoint that costs almost nothing today.

Commits, one after another, each to every file of the set, with the automatic
checkpoints at 1,000 frames:

| Files | Off | S | S, gap closed |
| --- | --- | --- | --- |
| 1 | 182/s (144 to 212) | 199/s (147 to 200) | 203/s (163 to 206) |
| 3 | 61.9/s (43 to 64) | 55.5/s (48 to 61) | 60.4/s (50 to 63) |
| 3, with two readers | 62.7/s (61 to 63) | 60.4/s (44 to 63) | 61.3/s (44 to 63) |
| 31 | 5.2/s | 5.1/s | 5.3/s |

The rounds differ by far more than the variants, so this shows no effect, and
could not show one below some 10 percent. The counts give an estimate: a commit
writes 1, 5.2 and 6.8 frames per file in the three sets, so a file is
checkpointed every 1,000, 190 and 150 commits, and the extra sync adds 0.1, 0.4
and 0.5 percent to the time of a commit. It falls on single commits, which take
one sync longer. The median commit did not change (within 2 percent).

## What stays undetected

- A kill after a checkpoint that a reader kept incomplete: SQLite does not sync
  the file then, so the entry stays unknown until the next complete checkpoint
  or clean close. Verified: the set opens with the commit lost. Another sync
  after such a checkpoint would close this ([cost](#what-variant-s-costs)).
- A store since its bind until its first complete checkpoint or clean close.
- With S, part of the replacements after a power loss (see above). With B, all.

## Refusals of a file that lost nothing

After a kill with commits in the WAL, another program that opens the store with
SQLite, even only to read, copies the WAL into the file when it closes. The set
is then refused although nothing is lost. The same holds for a copy that did
not keep the time. Both need `relocate-stores` with the present path. Part 1
does the same after a clean close, but there reading changes no file.

Not refused, tested: nothing happened, a refused direct open of the store
through Zova, a copy with its time, and the whole set copied.

## Accepting the file

`relocate-stores` with the store's present path accepts the file if no commit
is torn. If the lost commit also wrote main, it still fails with
`CommitSetNeedsRepair`: a relocation rolls nothing back. Then only the store's
own file, or a backup of the whole set, helps.
