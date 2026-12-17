#!/usr/bin/env python3
"""E3: one row per (files, ckpt, mode, readers) over the repetitions of one
CSV written by e3_scale.py: summed mixed reads, checkpoint violations and
check failures, and min/median/max of reads, fewest reads per thread,
snapshot reads, commit rate, longest writer stall and WAL peak.

usage: e3_summary.py IN.csv OUT.csv
"""
import csv, statistics as st, sys
from collections import defaultdict

rows = list(csv.DictReader(open(sys.argv[1])))
g = defaultdict(list)
for r in rows:
    g[(r["variant"], int(r["files"]), r["ckpt"], r["mode"], int(r["readers"]))].append(r)
cols = ["reads", "min_per_thread", "snapshot_reads", "seq_retries", "commits_per_s", "longest_stall_ms", "wal_peak_kb"]
with open(sys.argv[2], "w", newline="") as fh:
    w = csv.writer(fh, lineterminator="\n")
    w.writerow(["variant", "files", "ckpt", "mode", "readers", "reps", "mixed_sum", "ckpt_violations_sum", "check_failures"]
               + [f"{c}_{s}" for c in cols for s in ("min", "median", "max")])
    for k in sorted(g):
        v = g[k]
        out = list(k) + [len(v), sum(int(x["mixed"]) for x in v), sum(int(x["ckpt_violations"]) for x in v),
                         sum(1 for x in v if x["check"] != "ok")]
        for c in cols:
            vals = [float(x[c]) for x in v]
            out += [f"{min(vals):g}", f"{st.median(vals):g}", f"{max(vals):g}"]
        w.writerow(out)
print("ok", sys.argv[2], len(g), "groups")
