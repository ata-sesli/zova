# #291: persistent slots, main-based identity and cwal-2

- Base commit `d065d1f` plus the uncommitted changes in `source.patch`:
  - `src/cwal/cwal.zig`: per-member state indexed by persistent slot
    (`Options.slots`, `Conn.present`), main-based `identity()`/`setHash()`,
    `SnapPage.present`/`generation`/`layout`.
  - `src/database/cwal_set.zig`, `src/database/commit_protocol.zig`:
    members from every `_zova_bound_stores` row, `cwal-2`, `cwal-1` →
    `MigrationRequired`.
  - `prototypes/cwal/torture.py`: the ownership section expects the cwal-2
    identity rule (below).
- Binary: `zig build -Dimpl=integrated -Dtest-hooks=true -p zig-out-int-hooks`
  from `prototypes/cwal` (Zig 0.17.0). Environment in `environment.txt`.
- Command: `./torture.sh` from `prototypes/cwal` (work files in
  `/tmp/cwal-291`, tmpfs; power loss is the harness's simulated cut, not a
  real one). Output: `<step>.out`.

## Results

| Step | Result |
| --- | --- |
| `crash` + `recovery` | PASS: crash at every writer event, 1,678 runs, 0 failures; recovery crash, 40 torn states, 8,640 runs, 0 failures |
| `powerloss` | PASS: 5,034 runs, 0 failures; recovery under power loss, 20 torn states, 12,960 runs, 0 failures |
| `ownership` | PASS (after the update below) |
| `nfiles`, 2/4/8/31 files | PASS: CWAL 0 failures at every file count (31 files: 2,563 crash runs, 1,184 rollbacks); 8-file recovery crash 6,720 runs and power loss 2,193 runs, 0 failures. Plain WAL, the control, tears as expected (31 files: 848 of 1,681). |

## Ownership: the rule that changed

`ownership-old-rule.out` is the first run, with torture.py's old
expectations. It failed three checks, all asserting the cwal-1 rule that a
second member list of the same main is refused (`MemberOwned`):

- "A's main with 2 members while A held", other process and same process;
- "race: A vs A's main with 2 members" (expected no overlap).

#291 replaces that rule: the set's identity is main's resolved path and file
id, so handles of one main with different member lists join one set. The
gate, alive, writer and snap locks are all next to main, so both lists use
the same locks. The checks now expect `ready ok` and, in the race, overlapping
opens with no refusal and no error; both sets are checked intact after the
races. Every other ownership check (another main's member, symlink, hard link,
bind mount) is unchanged and passes.
