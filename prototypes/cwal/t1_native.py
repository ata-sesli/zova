#!/usr/bin/env python3
"""T1 native run: the torture sections that exercise the checkpoint counter's
memory ordering (readers, ckptrace, ckptreset, closeckpt, nreaders) plus the
crash, recovery and power-loss sections, then repeated ckptrace runs and one
with CWAL_MUTATE=no-ckpt-validate,ckpt-past-cut, which must fail. The
integrated build's head check (ckpt-past-cut, #416) covers what the counter
check (no-ckpt-validate) does, so only the pair is caught there (the comment
at the counter check in src/cwal/cwal.zig); the prototype has no head check
and ignores the second name. The options match the Apple Silicon run in
results/2026-11-27-macos-arm64-0f418a0/.

usage: t1_native.py LOGDIR WORKDIR
env:   CWAL_BIN (required, relative to this directory; an integrated build
       needs -Dtest-hooks=true), JOBS (default: CPU count), CKPTRACE_RUNS
       (default 4), SECTION_TIMEOUT seconds per torture call (default 1800).
Exits non-zero when any section fails or the mutation is not detected.
"""
import os
import sys

from runs import Runs, need_binary, say


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    binary = need_binary()
    jobs = os.environ.get("JOBS") or str(os.cpu_count())
    ckptrace_runs = int(os.environ.get("CKPTRACE_RUNS") or 4)
    timeout = int(os.environ.get("SECTION_TIMEOUT") or 1800)
    opts = ["--jobs", jobs, "--powerloss-seeds", "1", "--ncap", "300", "--allcap", "400", "--survivor-trials", "5",
            "--restart-seeds", "1", "--io-positions", "4", "--files", "2", "3", "8"]
    r = Runs(sys.argv[1], sys.argv[2], opts, timeout)
    show = "ckpt_violations|failures="
    say(f"BIN {binary} jobs={jobs} ckptrace_runs={ckptrace_runs} timeout={timeout}s")
    for s in ("ownership", "delaypoints", "readers", "ckptrace", "ckptreset", "closeckpt", "nreaders", "powerloss"):
        r.step(f"{s}.log", [s], show=show)
    # `recovery` runs only inside `crash` (it needs that section's torn states).
    r.step("crash-recovery.log", ["crash", "recovery"], show=show)
    for i in range(2, ckptrace_runs + 1):
        r.step(f"ckptrace-run{i}.log", ["ckptrace"], show=show)
    r.step("ckptrace-mutated-no-ckpt-validate.log", ["ckptrace"], expect="fail", show=show,
           env={"CWAL_MUTATE": "no-ckpt-validate,ckpt-past-cut"})
    r.finish()


main()
