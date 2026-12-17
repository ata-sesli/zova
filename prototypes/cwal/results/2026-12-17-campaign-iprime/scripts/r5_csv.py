#!/usr/bin/env python3
"""R5: one CSV row per run of scripts/bench-commit-modes.sh (results.txt:
kind=point, recovery.txt: kind=recovery). Every row carries the build.
Values are copied unchanged; "-" means not measured (syncs_per_commit is
"-" because the timed runs ran with PRELOAD=0; see R5-syncs.csv).

usage: r5_csv.py OUT.csv BUILD RESULTS.txt RECOVERY.txt
"""
import csv, re, sys

out, build, results, recovery = sys.argv[1:5]
rows, cols = [], ["build", "kind"]
for kind, path in (("point", results), ("recovery", recovery)):
    for line in open(path):
        kv = dict(re.findall(r"(\w+)=(\S+)", line))
        if not kv:
            continue
        for k in kv:
            if k not in cols:
                cols.append(k)
        rows.append(dict(kv, build=build, kind=kind))
with open(out, "w", newline="") as fh:
    w = csv.DictWriter(fh, cols, restval="", lineterminator="\n")
    w.writeheader()
    w.writerows(rows)
print("ok", out, len(rows), "rows")
