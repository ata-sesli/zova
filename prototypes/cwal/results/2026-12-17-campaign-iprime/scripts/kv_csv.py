#!/usr/bin/env python3
"""R2 and R6: one CSV row per summary line of a torture.py run. A summary
line starts with PREFIX and holds key=value fields (R2SCRIPT, R2READDEP,
R2CRASH, SAMEPAGE). Every row is tagged with the build and the raw log it
came from; one call takes logs of one build only.

usage: kv_csv.py OUT.csv BUILD PREFIX[,PREFIX...] COLUMNS LOG...
COLUMNS: comma-separated field names, in order; a missing field is empty.
"""
import csv, os, re, sys

out, build, prefixes, cols, logs = sys.argv[1], sys.argv[2], sys.argv[3].split(","), sys.argv[4].split(","), sys.argv[5:]
n = 0
with open(out, "w", newline="") as fh:
    w = csv.writer(fh, lineterminator="\n")
    w.writerow(["build", "log", "section"] + cols)
    for log in logs:
        for line in open(log):
            word = line.split(" ", 1)[0]
            if word not in prefixes:
                continue
            kv = dict(re.findall(r"(\w+)=(\S+)", line))
            # "readers" and "+recovery-crash" are bare words, not fields.
            if word in ("R2READDEP", "R2CRASH"):
                kv.setdefault("readers", "1" if " readers " in line else "0")
                kv.setdefault("recovery_crash", "1" if " +recovery-crash " in line else "0")
            w.writerow([build, os.path.basename(log), word] + [kv.get(c, "") for c in cols])
            n += 1
print("ok", out, n, "rows")
