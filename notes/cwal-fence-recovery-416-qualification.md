# Fence recovery and checkpoints from outside (#416): evidence

How often recovery refuses a set after an ordinary kill, with no checkpoint
from outside, and what the tests show about real copies. The design is in
[cwal-multiwriter-engine.md](cwal-multiwriter-engine.md) (N2). Measured
2026-12-16 on Linux x86_64, btrfs, Debug. These are constructed kills, one run
each, not a rate in real use.

## The kills

A three-member commit is killed on m1, either between its two wal-index header
copies (`torn`) or after them (`intact`), times four kinds of rewritten pages,
with and without earlier frames in the WAL: 16 kills for each thing that
happens before recovery. None of them damages the set, so every refusal here
is unnecessary.

| Before recovery | Before the fix | A: copies checked | B: A and the rebuild repaired |
| --- | --- | --- | --- |
| nothing | 0 | 0 | 0 |
| a read | 0 | 2 | 0 |
| a read by a build without the rebuild repair | 0 | 2 | 2 |
| a reader killed between SQLite's rebuild and the repair | 0 | 2 | 2 |
| every process died | 4 | 4 | 4 |
| **refused, of 80** | **4** | **10** | **8** |

B is what the engine does. With every process on a build that has the repair,
the third row does not apply to it: 6 refusals (0 in that row).

"Before the fix" accepted the damaged sets of K1 to K3, K7 and K8 as well: its
low count is the bug. The test has a sixth row, a connection outside the
protocol that tries to read: 0 of 16 in each column, since it cannot rebuild the
index while a handle has the set open.

Every refusal needs a page without an earlier frame that the commit rewrote
unchanged, and no lower changed page (`takenForCopy` in
`src/cwal/mw_process_tests.zig`). It is permanent: the set stays refused at
every later write and open, its files stay as the crash left them, and no tool
repairs it.

### Run it again

`MW_K5` runs the kills with the given test-only defects in every process and
prints the refusals instead of checking them:

| Column | `MW_K5` |
| --- | --- |
| Before the fix | `attempted-unchecked,rebuild-forgets` |
| A | `rebuild-forgets` |
| B | `none` |

`zig build test-cwal` checks the outcome of each of the 96 kills and leaves the
binary with the test hooks in `.zig-cache/o/<hash>/test-cwal-hooks`. Run that
from the repository root (`MW_ONLY` skips the other scenarios):

```bash
MW_ONLY=K5 MW_K5=none .zig-cache/o/<hash>/test-cwal-hooks
```

The first measurement ran the same 80 kills on a build of each version
(the engine of 9012742, and the fix without and with the repair) and gave 4, 10
and 6; its third row used the version under test, so B had 0 there. The
defects give the same counts on one build.

## Copies that recovery must refuse

A separate process runs a passive checkpoint over the dead commit and is
killed or paused. No shared memory is edited, except in K6 and K9.

| Test | Copies | Defect that fails it |
| --- | --- | --- |
| K1 | 1, 2 or 3 pages, then killed; torn, intact and backfilled headers | `attempted-unchecked`, `fence-keep-backfill` |
| K2 | alive: before its first page, and after it read the header only | `fence-no-ckpt-lock` |
| K3 | killed after it cut the database file | `no-cut-check` |
| K6 | 1 page, and the wal-index made anew | `rebuild-any-index` |
| K7 | half of an 8 KiB page, with handles open and with none | `whole-page-only` |
| K8 | 1 page, and recovery cannot read the database file | `read-error-differs` |
| K9 | 1 page, 3 pages or half of an 8 KiB page (closed set), and a rebuild of an index made anew that died before it set `nBackfillAttempted` | `unfinished-rebuild-trusted` (recovery), `unfinished-rebuild-read` (a snapshot read) |

K9 also runs without copies: recovery and reads must then work, which
`rebuild-no-vouch` breaks. SQLite calls nothing between the header and the
value, so no process can be killed exactly there: the test lets SQLite rebuild
the index and then writes the bytes such a death leaves.

In K2's second form the defect gives a real mixed read: row 1000 from before
the dead commit, and log entry 9 from a commit after it, on one member.

`rebuild-forgets` and `rebuild-keeps-solo` fail H1 and H2, so each condition of
the rebuild repair has a test that needs it.
