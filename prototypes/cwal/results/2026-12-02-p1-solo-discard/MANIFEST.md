# P1: discarding a failed single-member commit, and requalification

- Base commit `708a9a9` plus the uncommitted changes in `source.patch`:
  - `src/cwal/cwal.zig`: `rollbackHook` calls `discardFailedCommit` for a
    failed single-member commit that wrote its commit frame. It truncates
    every member's WAL to its published end under the member's WAL write
    lock and fsyncs it (`truncateMembers`, shared with the writer-open
    discard). If that fails, the set is marked broken. New fault tags
    `rollback-truncate`, `rollback-fsync`; `CWAL_FAIL_ALSO` fails a second
    named point once; mutations `no-rollback-discard`, `no-rollback-broken`.
  - `prototypes/cwal/src/main.zig`: harness commands `!powerloss` and
    `!value <sql>`; `!crash` flushes pending output first.
  - `prototypes/cwal/torture.py`: section `solosync`.
- Binary: `zig build -Dimpl=integrated -Dtest-hooks=true -p zig-out-int-hooks`
  from `prototypes/cwal` (Zig 0.17.0). Environment in `environment.txt`.
- Command: `./torture.sh` from `prototypes/cwal` (work files in
  `/tmp/cwal-p1`, tmpfs; power loss is the harness's simulated cut, not a
  real one). Output: `<step>.out`.
- Reproducer: `python3 repro_solo_sync_failure.py` (exit 1 = the failed
  commit came back as `1,1`). Pre-fix binary: 5 of 5 runs exit 1. Fixed: exit
  0. Fixed with `--mutate no-rollback-discard`: exit 1. `--fail-at 3` (t1's
  WAL header, no frame written): exit 0 on both builds.

## Results

| Step | Expect | Result |
| --- | --- | --- |
| `solosync` | PASS | PASS: 54 groups, 1,321 runs, 0 failures |
| `solosync`, `no-rollback-discard` | FAIL | FAIL: 22 groups, all `a=1 b=1` |
| `solosync`, `no-rollback-broken` | FAIL | FAIL: 11 groups (failed truncation: crash and power loss; failed truncation fsync: power loss) |
| `ioerr` (2, 3, 8 files) | PASS | PASS |
| `ioerrreaders` (3, 8 files) | PASS | PASS: 24 configurations, mixed=0, violations=0 |
| `ndangle` (3, 8 files) | PASS | PASS |
| `ndangle`, `no-discard-unpublished` | FAIL | FAIL: the refactored writer-open discard is still needed |
| `crash` + `recovery` | PASS | PASS: 8,640 recovery runs, 0 failures |
| `delaypoints` + `enforce` | PASS | PASS |

`solosync`: two transactions, t1 reads `a` and writes `b` (one member), t2
reads `b` and writes `a` (another member). Every failing WAL write or sync
position of t1 and t2 (one-shot), then crash, clean exit or power loss
(seeds 1–16); also the same with the discard's truncation or fsync failing
(one-shot, and sticky together with the WAL sync). Layouts `(files, a, b)`:
`(2,0,1)`, `(2,1,0)`, `(3,2,1)`. Oracle: `a + b <= 1`; if t1 reported
success, `b = 1`; if t1 failed and t2 succeeded, `a = 1`.

With the truncation failing, the set is marked broken and t2 is refused.
t1 may still come back after a crash (`t1_back`); that is an uncertain
outcome with nothing after it, which the oracle accepts.

Before the fix, the first version of `solosync` (crash only, no truncation
faults) failed 5 of 24 groups.

Not covered: the failed commit of an explicit `VACUUM` (`endVacuum`) is not
discarded. Believed harmless: VACUUM of one member rewrites it with the same
logical content, and the frames can come back only if no later commit wrote
that member (a later write starts at the published end and overwrites them),
so the revived member holds what it already held. Not tested.
