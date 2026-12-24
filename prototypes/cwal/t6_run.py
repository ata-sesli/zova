#!/usr/bin/env python3
"""T6 run (#300): the R6 reproducers, torture sections and model run on an
integrated build with test hooks.
 1. delaypoints DP_RUNS times without a mutation: every case passes.
 2. delaypoints once per mutation in MUTATIONS: exactly the listed cases
    fail, and no other case does.
 3. the R6 torture sections (ckptrace ckptreset ckptkill ckptpoints
    powerloss, then crash with recovery) with --files 1 2 4 and default
    caps. ckptkill and ckptpoints run only the 1- and 2-file sets.
 4. model.py --model protocol: the foreign-checkpoint runs with and
    without power loss, then each protocol mutation, which must be caught.
The R6 crash images are Zig tests in src/cwal/cwal_tests.zig: run
`zig build test-cwal` beside this script.

usage: t6_run.py LOGDIR WORKDIR
env:   CWAL_BIN (required, relative to this directory; an integrated build
       with -Dtest-hooks=true), JOBS (default: CPU count), DP_RUNS (default
       20), SECTION_TIMEOUT seconds per torture call (default 3600), SKIP
       (space-separated step names to skip: dp mutations torture model).
Exits non-zero when any step fails or a mutation is not detected.
"""
import os
import sys

from runs import Runs, need_binary, say

# A mutation and the delaypoints cases it must fail. no-repair-lock is the
# reproducers' mutation for "outsider stays open" and "truncate". With it,
# "outsider stays open" fails on the refusal: the backfill check, behind the
# repair lock, refuses with ProtocolViolation instead of Busy, and no WAL
# changes. Only the pair with no-backfill-check truncates the WALs after the
# outsider's checkpoint (supporting evidence). no-backfill-check also fails
# all four R3 cases. no-root-check and no-torn-page-check are caught by Zig
# crash-image tests in src/cwal/cwal_tests.zig (zig build test-cwal).
MUTATIONS = [
    ("no-repair-lock", ["R6: same, outsider stays open", "R6: foreign ckpt attempt before truncation"]),
    ("no-repair-lock,no-backfill-check",
     ["R6: foreign ckpt during recovery, outsider dies", "R6: same, outsider stays open",
      "R6: foreign ckpt attempt before truncation", "R3: foreign checkpoint + late alone",
      "R3: same, opener holds another set", "R3: the shared page kept",
      "R3: page kept, opener holds another set"]),
]


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    binary = need_binary()
    jobs = os.environ.get("JOBS") or str(os.cpu_count())
    dp_runs = int(os.environ.get("DP_RUNS") or 20)
    timeout = int(os.environ.get("SECTION_TIMEOUT") or 3600)
    skip = os.environ.get("SKIP", "").split()
    r = Runs(sys.argv[1], sys.argv[2], ["--jobs", jobs, "--files", "1", "2", "4"], timeout)

    def skipped(step):
        if step in skip:
            say(f"== {step}: skipped")
        return step in skip

    say(f"BIN {binary} jobs={jobs} dp_runs={dp_runs} timeout={timeout}s")
    if not skipped("dp"):
        for i in range(1, dp_runs + 1):
            r.step(f"delaypoints-run{i}.log", ["delaypoints"])
    if not skipped("mutations"):
        for mutation, want in MUTATIONS:
            log = f"delaypoints-mutated-{mutation.replace(',', '+')}.log"
            say(f"== {log}: CWAL_MUTATE={mutation} torture.py --only delaypoints")
            rc, text, seconds = r.torture(log, ["delaypoints"], {"CWAL_MUTATE": mutation})
            got = sorted(line[5:].split("|")[0].strip() for line in text.splitlines() if line.startswith("FAIL ") and "|" in line)
            say(f"   rc={rc} {seconds}s; failed cases:")
            for name in got or ["(none)"]:
                say("     " + name)
            if got != sorted(want):
                r.fail("expected exactly these cases to fail:")
                for name in sorted(want):
                    say("     " + name)
    if not skipped("torture"):
        for s in ("ckptrace", "ckptreset", "ckptkill", "ckptpoints", "powerloss"):
            r.step(f"{s}.log", [s])
        # `recovery` runs only inside `crash` (it needs that section's torn states).
        r.step("crash-recovery.log", ["crash", "recovery"])
    if not skipped("model"):
        say("== model-protocol.log: model.py --model protocol")
        rc, text, seconds = r.python("model-protocol.log", ["model.py", "--model", "protocol"])
        for line in text.splitlines()[-3:]:
            say(line)
        say(f"   rc={rc} {seconds}s")
        if rc != 0:
            r.fail()
    r.finish()


main()
