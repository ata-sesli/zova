# Multi-writer CWAL research prototype

Research only. Nothing here is built, linked or shipped by Zova, and the
model is not the shipped single-writer protocol (that model is
`prototypes/cwal/model.py`). The findings are in [REPORT.md](REPORT.md).

## Files

| File | What it is |
| --- | --- |
| `REPORT.md` | The research report: question, facts, protocol, results, counterexamples, open problems, and two findings outside the question (P1, P2). |
| `model.py` | Explicit-state model of the multi-writer protocol (breadth-first search, Python standard library only). |
| `results.txt` | Output of the full model run (`model.py --jobs 4`): 72 exhaustive runs, 2 directed replays, and the expected-outcome check. |
| `solo-discard.trace` | Directed action trace for `solo3`, which is too large to search exhaustively; replayed to show the `no-solo-discard` mutation. |
| `traces.sh` | Regenerates `traces/`. |
| `traces/` | The shortest violating path for each failing configuration, plus the directed `solo3` replay. |
| `sqlite_locks.py` | Self-checking experiments on SQLite's locking of attached WAL databases (finding F2). |

## Versions

- Python 3.15.0, linked against SQLite 3.53.4, the version Zova bundles
  (`vendor/sqlite3.53.4`). `sqlite_locks.py` prints the version it ran with;
  its claims depend on SQLite's WAL and attach behavior and should be
  rechecked when the bundled SQLite changes.
- `model.py` and `traces.sh` need only Python 3 and bash; Zig is not needed.
- Recorded on Linux 7.2.15 (Fedora 45, x86_64), 8 cores.

## Commands

Run from this directory. `-I` keeps Python from importing modules from the
current directory.

```bash
python3 -I sqlite_locks.py
```

Six claims, each printing PASS or FAIL; the exit status is the number of
failures. Under a second.

```bash
python3 -I model.py --jobs 4 > results.txt
```

Every mode, scenario and mutation (72 runs and 2 replays), then a check that each
configuration is caught or passes as expected. About 54 CPU-minutes
(roughly 15 minutes at 4 jobs); peak memory about 2 GB per job.

```bash
python3 -I model.py --mode occ --scenario iso --mutation no-read-intent --trace
```

One run, printing the shortest violating path if there is one.

```bash
./traces.sh
```

Regenerates `traces/` (15 searches plus the `solo3` replay), 3 at a time:
about 6 minutes.

## Assumptions and limitations

- The model is an abstraction of the protocol in REPORT.md section 2, not of
  code. A passing model says the protocol has no counterexample within the
  modeled bounds; it says nothing about an implementation.
- Bounds: two writer handles, one reader, at most three transactions, one
  writer kill, one crash of every handle, power loss as the loss of any
  unsynced WAL suffix, three or four members, one or two reads per
  transaction. Searches stop at 4 million states; `solo3` exceeds that and is
  covered by one directed trace only.
- SQLite is modeled by the behavior `sqlite_locks.py` checks (which members a
  transaction write-locks, what it validates at commit) and by WAL recovery
  accepting any checksummed frame run that ends in a commit frame. Checkpoint
  is modeled as copying a member's published frames; WAL restart and
  wrap-around are not modeled.
- Not modeled: more than two writers, busy-handler timing and fairness,
  checkpoint starvation, memory-mapped I/O, and processes on other hosts.
  REPORT.md section 6 lists the open problems.
