# Zova Badbox rules

These packs contain deterministic structural tripwires for maintained Zova Zig
production source. They need Badbox 0.5.0 or newer. Run them from the
repository root:

```sh
sh .badbox/check.sh --new        # what this tree adds to the merge-base with origin/main
sh .badbox/check.sh --new <ref>  # what it adds to another commit
sh .badbox/check.sh              # every finding
badbox test                      # the critical rules' own tests
```

`--new` fails when it finds a new warning. `AGENTS.md` says when to run it.

- `zova-critical.badbox`: shapes of confirmed bugs, each with its issue number
  and tested against `fixtures/`.
- `zova-zig.badbox`: copying text bindings, statement preparation, allocation
  and duplication inside loops, direct SQLite wrapper bypasses, repeated
  same-block `reset()`-then-`clearBindings()` sequences, and excessive
  unchecked `catch unreachable` assumptions.

A finding that is right where it stands is suppressed with its reason, on the
line above the function or above the first match:

```zig
// badbox-ignore zig/swallowed-commit-error: a read transaction, nothing was written
```

The script checks a copy of `src`. In that copy it replaces empty `struct {}`
and `opaque {}` with a name: Badbox's Zig parser does not accept them and
skips the whole file. Line numbers do not change. It leaves out test-only
files and `object_sha256.zig`, whose inline assembly the parser does not
accept. Remove these exceptions when the parser no longer needs them.

A single capture such as `code(db, arg)` does not match a literal `null`
argument. Use a list, `code(db, args...)`.

The reset-then-clear rule intentionally matches the literal receiver name
`stmt`.

Badbox counts lexical syntax sites and checks lexical containment and ordering.
A finding does not prove a runtime cost, leak, unsafe lifetime, bad SQLite plan,
or correctness failure. In particular, these rules do not replace
transaction/fault tests, `EXPLAIN QUERY PLAN`, or performance benchmarks.

Do not scan vendored SQLite, generated C, native snapshots, fixtures, or build
output with these packs. Add a rule only when it describes a recurring Zova risk
or a confirmed bug and produces evidence a reviewer can act on.
