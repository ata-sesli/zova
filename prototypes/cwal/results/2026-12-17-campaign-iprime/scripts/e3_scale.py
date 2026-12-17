#!/usr/bin/env python3
"""E3 (reader scaling): the `scale` section of torture.py at fb2f072, run
point by point with repetitions.

Imports torture.py unmodified from the I' tree and calls its
`reader_scale(work, n, mode, readers, ckpt)` (saturating `nwriter`,
`nreader` processes x threads, `ncheck` afterwards). Two differences from
the section, both made from this wrapper without editing torture.py:
  - reader count 2 is added to READER_SPLIT as 1 process x 2 threads (the
    section has 1/4/8/16/32);
  - the reader duration is --seconds (default 10) instead of the section's
    fixed 2 s, by wrapping torture.start_readers.
Writes one CSV row per point and repetition, and one log line per point.

usage: e3_scale.py --bin BIN --work DIR --csv OUT.csv [--files 3 8] [--reps 5] [--seconds 10]
"""
import argparse, csv, os, sys, time

TORTURE_DIR = "/home/atawirtz/workspace/zova-17d60d492ccfd32a/iprime-ref/prototypes/cwal"

ap = argparse.ArgumentParser()
ap.add_argument("--bin", required=True)
ap.add_argument("--work", required=True)
ap.add_argument("--csv", required=True)
ap.add_argument("--files", type=int, nargs="*", default=[3, 8])
ap.add_argument("--readers", type=int, nargs="*", default=[1, 2, 4, 8, 16, 32])
ap.add_argument("--ckpts", nargs="*", default=["passive", "all"])
ap.add_argument("--reps", type=int, default=5)
ap.add_argument("--seconds", type=float, default=10)
ap.add_argument("--variant", default="nohooks-ReleaseFast")
a = ap.parse_args()

os.environ["CWAL_BIN"] = os.path.abspath(a.bin)
sys.path.insert(0, TORTURE_DIR)
import torture  # noqa: E402

torture.BIN = os.path.abspath(a.bin)
torture.READER_SPLIT[2] = (1, 2)
_orig = torture.start_readers
torture.start_readers = lambda d, n, mode, procs, threads, ms, env=None, extra=(): _orig(d, n, mode, procs, threads, int(a.seconds * 1000), env, extra)
os.makedirs(a.work, exist_ok=True)

cols = ["variant", "files", "mode", "ckpt", "readers", "repetition", "reads", "min_per_thread", "mixed", "snapshot_reads",
        "seq_retries", "ckpt_violations", "commits_per_s", "longest_stall_ms", "wal_peak_kb", "check"]
new = not os.path.exists(a.csv)
f = open(a.csv, "a", newline="")
w = csv.writer(f, lineterminator="\n")
if new:
    w.writerow(cols)
t0 = time.time()
total = len(a.files) * len(a.ckpts) * 2 * len(a.readers) * a.reps
done = 0
failed = False
for rep in range(1, a.reps + 1):
    for n in a.files:
        for ckpt in a.ckpts:
            # Alternate the mode order between repetitions.
            for mode in (("plain", "cwal") if rep % 2 else ("cwal", "plain")):
                for readers in a.readers:
                    st, err, rate, peak, stall = torture.reader_scale(a.work, n, mode, readers, ckpt)
                    check = "ok" if not err else str(err).replace("\n", " ")[:200]
                    w.writerow([a.variant, n, mode, ckpt, readers, rep, st["reads"], st["min_reads"], st["mixed"], st["snapshot_reads"],
                                st["seq_retries"], st["ckpt_violations"], f"{rate:.0f}", f"{stall * 1000:.0f}", peak // 1024, check])
                    f.flush()
                    done += 1
                    bad = mode == "cwal" and (st["mixed"] != 0 or st["ckpt_violations"] != 0 or bool(err))
                    failed |= bad
                    print(f"[{done}/{total} {time.time() - t0:.0f}s] rep={rep} {n} files {mode} ckpt={ckpt} readers={readers}: reads={st['reads']} "
                          f"min_per_thread={st['min_reads']} mixed={st['mixed']} snapshot_reads={st['snapshot_reads']} seq_retries={st['seq_retries']} "
                          f"violations={st['ckpt_violations']} commits_per_s={rate:.0f} longest_stall_ms={stall * 1000:.0f} wal_peak_kb={peak // 1024} "
                          f"check={check}{' FAIL' if bad else ''}", flush=True)
print(f"RESULT {'FAIL' if failed else 'PASS'} points={done} elapsed_s={time.time() - t0:.0f}", flush=True)
