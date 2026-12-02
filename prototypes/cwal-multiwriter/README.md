# Multi-writer CWAL research prototype

Research only. Nothing here is built, linked or shipped by Zova, and the
model is not the shipped single-writer protocol (that model is
`prototypes/cwal/model.py`). The findings are in [REPORT.md](REPORT.md).

Two parts:
- an explicit-state **model** of the protocol (`model.py`), and
- a **real-SQLite prototype** (`src/`, `mwtest.py`): the same protocol over
  unmodified SQLite 3.53.4, with separate writer and reader processes on
  real member files, fault injection, kills and power loss (REPORT.md
  section 9).

## Files

| File | What it is |
| --- | --- |
| `REPORT.md` | The research report: question, facts, protocol, results, counterexamples, open problems, two findings outside the question (P1, P2), the real-SQLite prototype's results and findings (section 9), and mixed strategies, the N3 fix and the 2.0 sizes (section 10). |
| `model.py` | Explicit-state model of the multi-writer protocol (breadth-first search, Python standard library only). |
| `results.txt` | Output of the full model run (`model.py --jobs 4`) before the mixed strategies were added: 72 exhaustive runs, 2 directed replays, and the expected-outcome check. The mixed runs are in `results/2026-12-02-mixed/`. |
| `solo-discard.trace` | Directed action trace for `solo3`, which is too large to search exhaustively; replayed to show the `no-solo-discard` mutation. |
| `traces.sh` | Regenerates `traces/`. |
| `traces/` | The shortest violating path for each failing configuration, plus the directed `solo3` replay. |
| `sqlite_locks.py` | Self-checking experiments on SQLite's locking of attached WAL databases (finding F2). |
| `src/mw.zig` | The protocol engine: a SQLite VFS shim (`mw`) plus reservations, the shared page, commit and rollback hooks, death check, recovery, fault injection and the power-loss journal. |
| `src/main.zig` | The `mw` driver: `seed`, scripted `exec`, randomized `work`, `dump`, the `plain` SQLite baseline and `plapply` (power loss). |
| `src/csys.h`, `build.zig`, `build.zig.zon` | Build of `mw` against the bundled, unmodified `vendor/sqlite3.53.4/sqlite3.c`. |
| `mwtest.py` | Runs `mw` processes and checks what they saw: directed scenarios, randomized stress, the stress matrix, the 64-handle limit (`slots`), fsync counts and throughput. |
| `bench-independent.sh` | Disk ceiling for `throughput`: unrelated one-file databases, one `mw plain` process each. |
| `results/2026-12-02-real-sqlite/` | Raw output of the runs in REPORT.md section 9.3, with commands and environment (`MANIFEST.md`). |
| `results/2026-12-02-mixed/` | Raw output of the runs in REPORT.md section 10.4: mixed strategies, N3, 31 members and 64 handles, with commands and environment (`MANIFEST.md`). |

## Versions

- Python 3.15.0, linked against SQLite 3.53.4, the version Zova bundles
  (`vendor/sqlite3.53.4`). `sqlite_locks.py` prints the version it ran with;
  its claims depend on SQLite's WAL and attach behavior and should be
  rechecked when the bundled SQLite changes.
- `model.py` and `traces.sh` need only Python 3 and bash; Zig is not needed.
- `mw` builds with Zig 0.17.0 and compiles the bundled SQLite with
  `SQLITE_ENABLE_SNAPSHOT` and `SQLITE_MAX_ATTACHED=31`; no other change.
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

Every mode, scenario and mutation (72 single-strategy runs, 56 mixed runs
and 2 replays), then a check that each configuration is caught or passes as
expected. About 54 CPU-minutes for the single-strategy runs and 37 for the
mixed ones; peak memory about 2 GB per job.

```bash
python3 -I model.py --only-mixed --jobs 2
```

Only the mixed-strategy runs (`mixed`: writer 0 declared, writer 1 OCC;
`mixed-r`: swapped), clean and with each mutation: 56 runs, about 19 minutes
at 2 jobs.

```bash
python3 -I model.py --mode occ --scenario iso --mutation no-read-intent --trace
```

One run, printing the shortest violating path if there is one.

```bash
./traces.sh
```

Regenerates `traces/` (15 searches plus the `solo3` replay), 3 at a time:
about 6 minutes.

### Real-SQLite prototype

Build (keep the output outside the repository; `$OUT` is any directory):

```bash
zig build -Doptimize=ReleaseSafe -p "$OUT"
```

Each command below writes its member files under `--work`. Use tmpfs for the
correctness runs and a real disk for `throughput`.

```bash
python3 -I mwtest.py --bin "$OUT/bin/mw" --work /tmp/mw directed
```

The directed scenarios, each run clean (must pass) and with its mutation
(must be caught): C1-C10 in `declared` and `occ`, the cross-strategy cases
X1-X6 and the wal-index rebuild cases N3a1, N3a2 and N3b in `mixed`. 75 runs,
about 27 seconds.

```bash
python3 -I mwtest.py --bin "$OUT/bin/mw" --work /tmp/mw matrix --seeds 10 --rounds 12 --txns 200
```

Randomized stress for `declared`, `occ`, `si` and `occ_nolock`: per seed, 12
rounds of 3 writers and 1 reader on 4 members, each round with one random
fault (none, kill one, kill all, power loss, power loss at a protocol point,
sync failure, sync and truncation failure, kill at a protocol point). The
correct modes must stay clean. About 4 minutes per mode, 15 minutes in
all, with 4 processes at a time.

```bash
python3 -I mwtest.py --bin "$OUT/bin/mw" --work /tmp/mw stress --mode occ --faults powerloss-at-point --seeds 6 --rounds 5
```

One mode, chosen faults (`--mutate NAME` runs a mutation). `--mode mixed`
chooses declared or OCC at random for each transaction; `--members` takes up
to 31; `--idle N` keeps N more writable handles open but idle in each round.

```bash
python3 -I mwtest.py --bin "$OUT/bin/mw" --work /tmp/mw slots --members 31
```

Opens 64 writable handles, checks that a 65th gets `Busy`, then checks the
set. About a second.

```bash
python3 -I mwtest.py --bin "$OUT/bin/mw" --work /tmp/mw fsyncs
```

fsyncs per commit for 1, 2 and 3 written members: `declared` and `occ`
against plain SQLite (same VFS, `synchronous=FULL`, same rows). Exits
non-zero if they differ. A few seconds.

```bash
python3 -I mwtest.py --bin "$OUT/bin/mw" --work /path/on/disk throughput --txns 300
```

1, 2 and 4 writers, each committing only to its own member, in `declared`
and `occ`, against `global` (every writer reserves every member: a set-wide
single writer). Three repetitions each; 300 fsync-bound commits per writer.
About 90 seconds on a SATA SSD.

```bash
./bench-independent.sh "$OUT/bin/mw" /path/on/disk 300 3
```

The same commit load on 1, 2 and 4 unrelated databases, with no protocol:
the ceiling of the disk. Under a minute.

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
- Mixed strategies are modeled with one fixed strategy for each writer
  (both assignments), not a free choice for each transaction.
- Not modeled: more than two writers, busy-handler timing and fairness,
  checkpoint starvation, memory-mapped I/O, and processes on other hosts.
  REPORT.md section 6 lists the open problems.

Real-SQLite prototype:
- It shares the model's protocol, not Zova's code paths: no Zova API, store
  schema or epoch. Members are plain SQLite files with a `kv`, a `log` and a
  `cwal_marker` table, attached to one connection per process.
- Linux only: OFD byte locks, `flock`, `mmap` of the shared page.
- Power loss is simulated, not real (REPORT.md section 9): every database
  and WAL write goes to the file at once and its pre-image to a per-file undo
  journal; any process's fsync empties that journal; after every process of
  the round is dead, `mw plapply` keeps, loses or tears (in 512-byte sectors)
  each unsynced write. File creation and deletion are treated as durable.
- The checker sees what processes logged before they died. A transaction
  killed before it logged its writes is checked only through the final
  state.
