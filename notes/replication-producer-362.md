# #362: producer process and coalesced commit wake-up

Stacked on #360 part 2 (PR #387). Engine and Zig only; the C ABI and the
`zova replication produce` CLI command are lane C's (#366).

## Zig surface (O3 names, #366 section 2.2)

- `zova.replication.Producer.open(path, options)`: a read-write handle of
  its own plus the set's producer lease. `Busy` while another producer holds
  the lease; `Misuse` on a set without replication.
- `producer.run()`: blocks until `stop` (returns success) or an error.
  `ReplicationHistoryInvalidated` / `ReplicationHistoryDiscontinuity` once
  the history is invalidated; a cut's other errors end it too; a `Busy` cut
  is retried after the interval.
- `producer.stop()`: from any thread, also before `run`.
- `producer.close()`: gives the lease back and closes the handle.
- `Producer.Options.min_cut_interval_ms`: overrides the set's value for this
  run; 0 takes the set's.
- `ReplicationOptions.min_cut_interval_ms` (0 selects
  `Database.default_min_cut_interval_ms` = 50). Enabling stores the effective
  value, like `copy_lag_limit_bytes`. `setReplicationOptions` replaces it; a
  running producer reads it on every loop.
- `ReplicationStatus.producer_running` is live: a query of the lease lock.

## Storage (format 16, unreleased)

- State file offset 44 (was reserved, required 0) is `min_cut_interval_ms`,
  u32. Files written before read 0, which the producer takes as 50 ms.
- `<main>-repl/producer`: the lease file, no data. A producer holds an OFD
  lock on byte 0; the kernel releases it at close and at process death.
  `removeStateDir` removes it.
- ReplShared: no new fields. `commit_seq` (offset 0) and `waiters`
  (offset 8) were reserved for #362 in layout 7 and are now used.

## Wake-up

- The post-commit WAL hook (registered only when `conn.repl != null`, #360)
  calls `repl_source.notifyCommit` after the per-member observation: one
  atomic add on `commit_seq`, one load of `waiters`; only when a waiter is
  registered, an exchange and a futex wake. SQLite runs the WAL hook after
  the whole commit (every phase two), so a cut the wake starts sees it.
- `waitCommit`: store `waiters = 1`, re-check `commit_seq`, then a
  process-shared wait on its low 32 bits: a futex on Linux,
  `__ulock_wait2`/`__ulock_wake` with `COMPARE_AND_WAIT_SHARED` on macOS
  (the private Darwin calls `std.Io.Threaded` uses, there with the
  process-private op). A target without a primitive would sleep for the
  minimum cut interval (bounded polling); CWAL runs on none today (Windows
  is #304). The first macOS CI run of #388 (ce6a478) polled there and failed
  the stop-latency check, which is what added the macOS primitive.
- `stop` sets a flag, wakes the producer's own sleep, and bumps `commit_seq`
  and wakes, so a producer that has not slept yet does not.

## Loop

1. Read `commit_seq` (before the status, so a later commit wakes the wait).
2. Status: an invalidated history ends the run.
3. Nothing to cut (copy lag and archived frames past the last cut both 0):
   wait for a commit, 1 s at most (a safety check), and loop.
4. Less than the interval since the last cut: sleep the rest, and loop.
5. Cut.

So an idle producer writes no empty envelopes, the first commit after an
idle period is cut at once, and commits within the interval after a cut share
the next envelope.

## Tests (src/replication_producer_tests.zig)

- Lease: a second producer is `Busy`; status reports the running producer;
  close frees the lease; a set without replication is `Misuse`; enable stores
  the default interval and set options replace it.
- Wake and coalescing: no cut before a commit; the first commit is cut at
  once; five commits within the 1 s interval share envelope 2; no envelope
  while idle; stop ends an idle run in well under its 1 s check.
- Stop before run; an invalidated history ends the run.
- Wake-up: a commit on another handle wakes a 10 s `waitCommit` (Linux).
- A producer in another process: commits are cut; the lease is `Busy`;
  after `SIGKILL` the lease is free and a new producer opens.
- Mutations: removing `notifyCommit` from the WAL hook fails the wake-up
  test; removing the coalescing wait fails the coalescing test.

Also on #387 (5fc160a, found here): disable removes the `segment-*` files,
which it did not before (disable after a cut failed with ProtocolViolation).

## A8 (local, bounded, E6 method)

Replication-disabled CWAL sets on this branch (5fc160a plus the #362 tree)
against the pre-replication baseline e12d6f3 (main just before #374).
`bench/commit_modes.zig` ReleaseFast from both trees, `stores=2`, 3 s per
point, variants interleaved per rep, btrfs under `$HOME/.cache`, no
eatmydata, Linux x86_64. Medians over reps, disabled relative to base:

| Run | Shape | Reps | commits/s | p50 | p99 | writer CPU |
|---|---|---|---|---|---|---|
| 1 | single-main | 5 | 102% | 99% | 103% | 99% |
| 1 | cross-2 | 5 | 95% | 103% | 125% | 99% |
| 2 | cross-2 | 10 | 97% | 101% | 108% | 99% |

Both variants show single-rep outliers on this filesystem (run 1: disabled
cross-2 at 67 commits/s; run 2: base cross-2 at 14 commits/s). The disabled
commit path has no #362 code: the WAL hook is registered only on
replication-enabled sets. This is a local measurement, not the Gate A
qualification run (#369).

Not recorded here: enabled-mode throughput, commit latency, envelope latency
and producer CPU (the E6 / follow-up C variant 6 method). They need a
producer process next to `commit_modes`, which the `zova replication produce`
command (lane C) or a bench hook would provide.
