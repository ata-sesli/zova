# Zova 2.0 feasibility, round 2: local prepared transactions (R2 continued)

Labels:
- [D] demonstrated;
- [S] source-established;
- [R] reasoning;
- [H] untested hypothesis.

Code:
- the uncommitted experiment in `src/cwal/cwal.zig`: `prepare`,
  `resolveOutcome`, `lookupOutcome`, `forgetOutcome`;
- `src/exp_prepare_driver.zig`: `outcomes`, `outcome`, `forget`, `resolve`;
- `experiments/2.0-feasibility/round2/scripts/rkill2.sh`.

Build: `zig build exp-prepare -Doptimize=ReleaseSafe` (hook build). Logs are
in `experiments/2.0-feasibility/round2/logs/`: `rkill2d.log` and `r2-outcome-perf.log`.

## 1. Outcome model

Stage 2 had no outcome record. After the hold was released, a retry could
not tell committed from aborted from never-prepared. An abort after an
applied commit would release the hold and answer "done", which is the wrong
outcome.

### Records

- Every member gets a private table `_zova_cwal_outcome(xid INTEGER PRIMARY
  KEY, outcome)`, with 1 = committed and 2 = aborted. The CWAL authorizer
  protects it like the marker table.
- **Commit record inside the prepared write set.** `prepare` inserts
  `(xid, committed)` into the transaction's lowest written member before
  the hidden commit. The captured images carry that row:
  - while the transaction is prepared, the row is invisible (rolled back
    with the rest);
  - applying the images at commit makes it visible atomically with the
    data.

  This avoids mixing SQL writes with raw page images in one transaction:
  the b-tree caches would not see the image writes [R].
- **Abort record:** a one-member commit of `(xid, aborted)` on the same
  member. It is written under the hold, using the resolver's exemption.
- **Order of every resolution:**
  1. the outcome becomes durable (the commit);
  2. the sidecar is unlinked and the directory fsynced;
  3. the hold is released.

### `resolveOutcome(xid, decision)` → `{outcome, recorded}`

| State found | Result |
|---|---|
| hold, no record | apply (commit) or record (abort); `recorded=true`, outcome = decision |
| hold, record present (earlier resolver died before cleanup) | no change to the data; finish cleanup; return the recorded outcome, `recorded=false` |
| no hold, record present | return the recorded outcome, `recorded=false` |
| no hold, no record | `unknown`: never prepared, or forgotten |

Conflicting decisions:
- A conflict is `outcome != decision` with `recorded=false`. It never
  changes state.
- **The abort guard** is the record check under the reservations. An
  abort after an applied commit returns `committed`.

### `lookupOutcome(xid)`

- Returns `committed`, `aborted`, `unknown`, or `prepared` (held, nothing
  visible).
- It reads at one cut (`beginRead`).
- `prepared` means in doubt. A resolver may have died after its commit's
  decision point: every member synced, the window not yet closed. Only
  the next exclusive acquisition's death check completes that commit.
  So for a held xid only `resolveOutcome` is authoritative. Without a hold
  the lookup is authoritative, because the hold goes only after the
  outcome is durable and published.

### Reclamation

- `forgetOutcome(xid)` deletes the record (a one-member commit).
- It is refused with `Busy` while the xid is held.
- After it, the xid answers `unknown` and may be reused.

### Duplicate xids

A prepare is refused (`ProtocolViolation`, transaction rolled back) when:
- the xid is held (any member), or
- a record exists on the same lowest write member (primary key).

## 2. Results

### Scenarios [D]

`outcomes`: 29 checks, 0 failures. They cover:
- commit, retry, and abort after commit;
- abort, retry, and commit after abort;
- duplicate refusal (held xid; record on the same member);
- forget while held → `Busy`;
- forget → `unknown` → reuse;
- a never-prepared xid → `unknown`;
- read holds (see section 3);
- integrity.

The stage-2 `scenario` still passes, with 0 failures.

### Kill matrix (`rkill2.sh`) [D]: 36/36 consistent

Each case:
1. SIGKILL during resolution, online (another process keeps the set open)
   or offline (no process left).
2. `lookupOutcome`.
3. A retry with the same or the opposite decision.
4. Checks of counts, integrity, holds, sidecars and member writability.

| Decision | Kill points |
|---|---|
| commit | `resolve-before-commit`, `sync-m1`, `phase2`, `resolve-before-unlink`, `resolve-before-release` |
| abort | `resolve-before-commit`, `sync-m0`, `resolve-before-unlink`, `resolve-before-release` |

Criteria, all met in 36/36:
- an outcome visible before the retry is final;
- a retry that recorded has its own decision as the outcome;
- the retry reports the final outcome;
- rows match it;
- integrity ok;
- no hold, no sidecar, every member writable.

Observed classes:

| After the kill | Retry | Result |
|---|---|---|
| decision not durable: `resolve-before-commit`; online `sync-m1` and `sync-m0`, which fence recovery rolled back | either decision | recorded; either decision may win, which is correct |
| decision durable: `resolve-before-unlink` and `resolve-before-release`; offline `sync-m1`, `phase2` and `sync-m0`, kept by WAL recovery | opposite decision | returns the recorded one, `recorded=false`, data unchanged |
| online `phase2` | — | lookup said `prepared`; the retry's death check completed the commit, and an abort retry returned `committed` |

### Negative controls [D]

| Mutation | Effect |
|---|---|
| `prep-no-abort-guard` | an abort retry after a durable commit recorded `aborted` while the rows were committed (2200/2200): exactly the stage-2 bug |
| `outcome-raw-read`: lookup in plain autocommit instead of at a cut | online `sync-m1`: lookup said `committed`, then fence recovery rolled the commit back and an abort was recorded. The lookup read an unpublished commit |

My first matrix run used that raw read and failed this case. The fix
(reading at a cut) is in the code above.

### Cost [D, tmpfs]

Hook build, 2 members, 10 rows each, n=300, 3 repetitions, p50.

| Step | With outcome record | Without (`prep-no-outcome`) |
|---|---|---|
| prepare | 296-305 µs | 258-263 µs (+13%) |
| resolve(commit) | 226-230 µs | 210-219 µs (+6%) |
| resolve(abort) | 118-120 µs | 87-89 µs (+35%) |
| ordinary commit | unchanged (97-115 µs) | — |

The sidecar is about 4 KiB larger: one more page, the outcome-table leaf.

On a real disk the abort adds one fsynced one-member commit [R]. That is
unavoidable if aborts must be durable and replicable. A node-local
tombstone file would be cheaper but would not replicate.

Ordinary transactions pay nothing: there is no hook on the commit path.

## 3. Read holds, recovery, topology

### Read holds [D]

- A prepare that read member 2 refuses a declared write to member 2 and an
  autocommit write (`Busy`). Member 2 becomes writable once that prepare
  is resolved.
- A second prepare may read a member the first one write-holds. It sees
  the pre-image, so the serial order is second, then first.
- The first one's commit is allowed by the resolver exemption, while other
  writers of that member stay refused until the second resolves.
- Cycles cannot form [R]: each prepare's read hold blocks the other's
  exclusive acquisition at prepare time.

### Recovery

- Outcome records live in member databases, so they survive `recoverAlone`
  and ordinary WAL recovery [D, offline rows].
- A hold whose outcome is recorded but whose cleanup died keeps its members
  `Busy` until any retry or resolve call.

  Recommendation [R]: a sweep after open. For each hold whose lowest write
  member records an outcome, unlink and release. Not implemented.
  `recoverAlone` runs before SQLite is open, so it cannot read the record
  itself.

### Duplicate xids [D]

- A recorded xid reused with a different lowest write member was accepted.
- The xid then had two records. A lookup returns the first member's.

A prepare cannot read members outside its declared footprint, so full
detection needs either:
- a set-wide registry on one fixed member, which would add that member to
  every prepare's write set and serialize prepares on it; or
- the contract that coordinators never reuse an xid before forgetting it.

Recommendation: the contract, with Zova detecting reuse while the xid is
held and on the same lowest member.

### Topology [S/R]

- **Zova layer [S]:**
  - unbind declares every present member as a write member
    (`unbindStoreCwal`: `.write = present`), so any hold refuses it with
    `Busy`;
  - bind writes {main, new slot}, so it is refused only when main is held.

  A held member's slot therefore cannot be freed or reused through Zova.
- **CWAL layer [S]:** a `remove` member operation takes the removed slot as
  read intent, and `detachMember` does not consult holds.
- **Sidecar identity [R]:** the sidecar identifies members by slot number
  only. A CWAL-level caller that removed a held slot and reused it would
  make the resolver apply pages to another store.

  Recommendation:
  - record each write member's identity (store id or file identity) in the
    sidecar and check it at resolution;
  - refuse a remove of a held slot inside CWAL.

  Both are cheap.

## 4. Status

- Durable outcomes, idempotent retries, conflicting-decision reporting,
  the abort guard and reclamation: implemented in the experiment and
  demonstrated under process death.
- **Not tested:**
  - power loss;
  - prepares on replication-enabled sets (see the replication notes);
  - Windows;
  - the after-open sweep;
  - automatic outcome retention by count or age. Only explicit forget was
    tested. A budget would trade conflict detection for space, as with
    change-tracking retention.
- **Storage:** the outcome table is a new private table in every member.
  Format 16 is unreleased, so it stays format 16, but schema validation and
  fixtures must include it.
