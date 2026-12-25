#!/usr/bin/env python3
"""One job of .github/workflows/cwal-windows.yml (#305): the torture sections
of one group, or every mutation. Each section must report runs, on every file
count it was given, and each mutation must be caught. The groups `t1` and `t6`
of that workflow are t1_native.py and t6_run.py.

usage: win_run.py GROUP LOGDIR WORKDIR
env:   CWAL_BIN (required: an integrated build with -Dtest-hooks=true),
       MEMBERSHIP_BIN and ZOVA_CLI (the membership groups; see torture.py), JOBS
       (default: CPU count), SECTION_TIMEOUT seconds per step (default 9000).
Exits non-zero when a step fails, reports no runs, or misses a mutation.
"""
import os
import sys

from runs import Runs, need_binary, say

# Group: its steps, each the sections of one torture.py run and their file
# counts. `recovery` runs only inside `crash`, `recchain` inside `allevents`.
# Not here: `guardcrash`, whose T8 guard the multi-writer engine removed.
GROUPS = {
    "core": [(["crash", "recovery"], []), (["powerloss"], [])],
    "readers": [(["readers"], []), (["survivors"], []), (["closeckpt"], [1]), (["nreaders"], [2, 3, 8, 31]),
                (["scale"], [3, 8, 31]), (["longsnap"], [1, 3, 31]), (["readerkill"], [1, 2, 3, 8, 31]),
                (["ioerrreaders"], [1, 3, 8])],
    "writers": [(["writers"], [1, 2, 3, 8, 31]), (["nrestart"], [2, 3, 8, 31]), (["permissions"], [3]),
                (["enforce"], []), (["ownership"], [])],
    "failures": [(["ioerr"], [1, 2, 3, 8]), (["solosync"], []), (["ndangle"], [2, 3, 8])],
    "nfiles-small": [(["nfiles"], [2, 3, 8])],
    "nfiles-31": [(["nfiles"], [31])],
    "nsem-2": [(["nsem"], [2]), (["nsemcrash"], [2])],
    "nsem-3": [(["nsem"], [3]), (["nsemcrash"], [3])],
    "nsem-8": [(["nsem"], [8]), (["nsemcrash"], [8])],
    "allevents-3": [(["allevents", "recchain"], [3])],
    "allevents-8": [(["allevents", "recchain"], [8])],
    "allevents-31-1": [(["allevents"], [31])],
    "allevents-31-2": [(["allevents"], [31])],
    **{f"membership-bind-{i}": [(["bind"], [])] for i in range(1, 5)},
    **{f"membership-unbind-{i}": [(["unbind"], [])] for i in range(1, 4)},
    "membership-split": [(["split"], [])],
    "membership-rest": [(["dirsync"], []), (["churn"], [])],
}

# Parts of a section that needs more than SECTION_TIMEOUT on a slow runner.
SHARDS = {
    "allevents-31-1": "1/2",
    "allevents-31-2": "2/2",
    **{f"membership-bind-{i}": f"{i}/4" for i in range(1, 5)},
    **{f"membership-unbind-{i}": f"{i}/3" for i in range(1, 4)},
}

# A mutation and the torture.py sections and options that catch it, in at most
# 3 tries: some need a race (no-open-gate was missed in 1 of 5 runs).
# no-ckpt-validate is caught only together with ckpt-past-cut (#416), and
# the root page's check hides the two mutations of the wal-index heads.
# t6_run.py runs the mutations of recovery's repair lock.
MUTATIONS = [
    ("no-late-alone", ["delaypoints"], []),
    ("no-backfill-check", ["delaypoints"], []),
    ("no-early-heads,no-root-check", ["delaypoints"], []),
    ("heads-process-wide,no-root-check", ["delaypoints"], []),
    ("no-ownership", ["ownership"], []),
    ("path-keyed-ownership", ["ownership"], []),
    ("no-ckpt-reset", ["ckptreset"], []),
    ("no-ckpt-validate,ckpt-past-cut", ["ckptrace"], ["--files", "2"]),
    ("no-gate", ["writers"], ["--files", "2"]),
    ("no-open-gate", ["ownership"], []),
    ("no-lock-gate", ["closeckpt"], ["--files", "2"]),
    ("no-ckpt-gate", ["closeckpt"], ["--files", "2"]),
    ("no-authorizer", ["enforce"], []),
    ("no-frame-guard", ["enforce"], []),
    ("no-markers", ["crash"], []),
    ("no-marker-rollback", ["powerloss"], ["--powerloss-seeds", "1"]),
    ("no-seq-check", ["readers"], []),
    ("no-snapshot-open", ["readers"], []),
    ("no-solo-window", ["readers"], []),
    ("no-rollback-broken", ["solosync"], []),
    ("recovery-lowers-counter", ["nrestart"], ["--files", "3", "8"]),
    ("marker-number-race", ["writers"], ["--files", "8"]),
]


def main():
    if len(sys.argv) != 4 or sys.argv[1] not in [*GROUPS, "mutations"]:
        sys.exit(f"{__doc__}groups: {' '.join([*GROUPS, 'mutations'])}")
    group = sys.argv[1]
    binary = need_binary()
    jobs = os.environ.get("JOBS") or str(os.cpu_count())
    timeout = int(os.environ.get("SECTION_TIMEOUT") or 9000)
    r = Runs(sys.argv[2], sys.argv[3], [], timeout)
    say(f"GROUP {group} BIN {binary} jobs={jobs} timeout={timeout}s")
    part = ["--shard", SHARDS[group]] if group in SHARDS else []
    for sections, files in GROUPS.get(group, []):
        r.opts = ["--jobs", jobs, *part] + (["--files", *map(str, files)] if files else [])
        r.step(f"{sections[0]}.log", sections, files=files)
    if group == "mutations":
        for mutation, sections, opts in MUTATIONS:
            r.opts = ["--jobs", jobs, *opts]
            r.step(f"mutated-{mutation.replace(',', '+')}.log", sections, expect="fail", env={"CWAL_MUTATE": mutation}, tries=3)
    r.finish()


main()
