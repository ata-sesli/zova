# Commit tokens for #364: option C

Status: approved by the maintainer on 2026-12-09, with the revised rule
(archived-but-uncut data, not status's `retained_bytes`), k = 0 allowed,
`Misuse` only inside an open transaction, and the stable error on an
invalidated or discontinuous history. Implemented in #364 part 1 (tokens
and `Standby.wait`); acknowledgements and retention are part 2.

## What a token promises

A token taken after a commit names a cut of the source history that
contains that commit (design 4.1, "a cut at least as late as its own
commit"). A standby whose received (or applied) position has reached the
token's cut holds (or serves) that commit.

## Mechanism

`Database.commitToken()` on a handle of a replication-enabled source,
under the history's state lock (the flock on `<main>-repl/state`):

1. Read the state: `history_id` and `durable_k`.
2. Compute the copy lag of every streaming member's live WAL against the
   state (as `replicationStatus` does).
3. Compute the archived-but-uncut frames: each streaming member's copied
   count (`members[s].cumulative`) against its count in envelope
   `durable_k` (that envelope's entry headers, from the history cache or
   read-only from the segment). A stream that no envelope has yet counts from its archive's
   base, which no cut has moved.
4. If both are 0 the token is `(history_id, durable_k)`, otherwise
   `(history_id, durable_k + 1)`.

Not status's `retained_bytes`: that counts the archives' records, which a
cut empties only on a best-effort rebase after `durable_k` is stored (a
failed rebase leaves records that are already cut). Because an archive's
base is never past the last cut's count, archived-but-uncut is at most
`retained_bytes`.

Implementation: `repl_history.tokenPosition` (under the state lock),
`cwal.Conn.replToken`, `cwal_set.commitToken`, `Database.commitToken`.

Correctness. The commit finished before the call, so its frames are at or
before each member's live WAL end. Lag 0: they are copied. Uncut 0:
every copied frame is in an envelope at or before `durable_k`. Otherwise
`Conn.replCut` takes the same lock *before* it begins the read it cuts at
(`r.lock(true)`, then `beginRead`), so the next cut, `durable_k + 1`,
contains the commit.

Liveness. The token is `durable_k + 1` only while lag or uncut frames are
nonzero, and then the producer's own condition (lag or `retained_bytes`
nonzero) holds too, so `Producer.run` cuts and that cut comes
within the minimum cut interval while a producer runs (a review by lane C
found that "always `durable_k + 1`" waits without bound on an idle source
after a fast cut). Without a producer no cut comes for the commit either.

Members a bind has pending (#295) are not routed to, so no commit a token
covers writes them; their contents enter the history as a bootstrap in the
first cut after activation. A cut's member view is checked against the
membership generation at the cut (`readOnce` returns `Stale` and the loop
refreshes it), so it is never stale.

Ordering (P-S3): within one history, tokens are cut numbers, so they are
totally ordered, and cut `k` contains every commit that cut `k - 1`
contains.

## Encoding (64 bytes, plain data)

| Bytes | Field |
|---|---|
| 0 | version, 1 |
| 1-7 | zero |
| 8-15 | k, unsigned 64-bit little-endian (0: no replication envelope is needed yet) |
| 16-31 | history_id (the 16 raw bytes, as in the state file and envelopes) |
| 32-63 | zero |

A reader rejects an unknown version or nonzero reserved bytes with
`InvalidArgument` (`replication.Token.encode` / `decode`). k = 0 means that
nothing has needed a cut in this history yet, not that no transaction has
committed: a standby of the history is at k 0 or later already. Nothing in a token names a process, a handle, a host or
a member file: a token taken on any source handle of a history can be
stored, sent anywhere and waited on by any standby of that history.

## Waiting

`Standby.wait(token, which, timeout_ms) Error!bool`, where `which` is
received or applied:

- true once that position's history is the token's and its k is at least
  the token's k; false at the timeout (not an error);
- `ReplicationHistoryMismatch` when the standby follows another history;
- `Misuse` at once on a fenced standby, and at once for a wait blocked in
  another thread when the handle is fenced (promotion) or closed; `close`
  returns only after every blocked wait has left
  (`Standby.Waits.shut`, which promotion's fence calls too).

`timeout_ms` null waits without limit; 0 checks once. The handle publishes
its positions to the waits after every `receive` and `apply`.

The wait is local to the standby handle's process (one handle per
standby): it sleeps on a per-handle wake-up that receive, apply, fence and
close signal. Another process holding a token checks it against the
standby's positions however it reads them; a cross-process blocking wait is
not part of #364. This limits where a *blocking* wait runs, not where a
token comes from or goes.

## Trade-offs

- **Lock wait.** The token is a pure read but takes the state lock, so it
  can wait for a cut in flight: one segment and state sync, about 20-40 ms
  on the test machine. Writers never take this lock on the commit path.
- **Conservative, bounded.** Commits by other handles before the call can
  make a token `durable_k + 1` when its own commit is already cut, but only
  while uncut frames exist, which the producer cuts anyway. It is never
  early.
- **No commit-path cost (P-S6).** Nothing is recorded per commit; a
  disabled set has no token code on any path.
- **No format change.** Envelopes, the state file, the apply record and
  ReplShared are unchanged. No handle state is kept per commit.
- **Not per-handle.** Because the token is read from the history, any
  handle can take one, and it covers every commit finished before the call,
  whoever made it. The approved proposal says `Misuse` outside a committed
  transaction; with option C that restriction is not needed for
  correctness. Decided: `Misuse` only inside an open transaction (a token
  taken there would not cover its uncommitted writes); any read-write or
  read-only source handle may ask otherwise. The token writes nothing: it
  reads envelope `durable_k`'s entry headers from the history cache, or
  read-only from its segment (`repl_history.lastCut`), not through the
  cache load that cuts use, which repairs a torn segment tail.
- **Invalidated or discontinuous history.** No further cut is coming, so
  `commitToken` fails with the history's stable error
  (`ReplicationHistoryInvalidated` or `ReplicationHistoryDiscontinuity`)
  instead of returning a token that can never be reached.

## Rejected: the CWAL commit counter (option A)

`snap.ctr` is taken only by commits that write two or more members (or a
membership commit), lives only in the `-shm` (an alone recovery rebuilds it
from the present members' markers, so it can go back after an unbind), and
is taken before the commit, so with several writers commits publish out of
number order. A correct sequence would need new durable, publication-ordered
state on the commit path.

## Later option

A lock-free token (read `durable_k` and a cut-in-progress flag from
ReplShared) would avoid the lock wait at the cost of new ReplShared fields.
Not proposed unless the lock wait matters.
