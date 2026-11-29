# T8 option 3 follow-up on aeb99f0: decisions, empty transactions, production path

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- **Base commit** `aeb99f0` (option 3 qualification), plus the changes
  committed with this directory. Two stages:
  1. **Hooks-only decisions:**
     - the guard size cap is off by default (`CWAL_GUARD_MAX_PCT=0`), kept
       as an option;
     - the guard is taken only with the resets on (`experiment.guardActive`);
     - test fault `CWAL_RESET_REFUSE=1`;
     - the writer releases its guard after any statement that leaves it in
       autocommit mode (`Conn.exec`, and `endStatementRead` in
       `src/database/cwal_set.zig`), which closes the empty `BEGIN; COMMIT`
       gap.
  2. **Production path:**
     - the resets (option 1, `pending`) and the guard (option 3) are the
       writer's behavior in every build; in test-hooks builds they are the
       defaults, and `CWAL_RESET` / `CWAL_GUARD` can still turn them off;
     - the cap becomes `Options.guard_max_pct` (0, no cap);
     - experiment counters and timings stay hooks-only;
     - `holdAlone` (CWAL disable) closes the writer's guard connection,
       which otherwise holds `-alive` shared and makes the set busy.
- **Mutation check:**
  - `mutate-hooks-stage.out`: stage 1, 12 mutations.
  - `mutate.sh`, `mutate.py`, `mutate.out`, `mutate-*.log`: the final code,
    15 mutations.

  Each mutation must make `zig build test-cwal -Dexperimental-cwal` (with
  and without test hooks) fail. The first line of each `.out` is the
  unmutated baseline.
- **Torture** (`torture.sh`, debug hooks build `zig-out-int-dbg` of stage 1,
  settings `CWAL_GUARD=on CWAL_TORTURE_AUTOCKPT=8 CWAL_RESET=pending
  CWAL_RESET_REFUSE=1`, so every autocheckpoint that finds a member fully
  copied takes the guard):
  - `torture-guard-allevents.out`:
    - `guardcrash`: crash and power loss at every guard event, 2, 3 and 8
      files;
    - `allevents` with `recchain`, 3 and 8 files (`--allcap 1000`);
    - the metadata power-loss matrix.
  - `torture-ioerr.out`: `ioerr`, 2, 3 and 8 files.
- **ext4/XFS:** see `../2026-11-29-t8-guard-fs-aeb99f0/`.
- **Report:** `notes/cwal-t8-guard-qualification.md`, section "Follow-up
  after aeb99f0".
