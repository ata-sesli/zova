#!/usr/bin/env python3
"""R4: per-read latency, per-write latency and per-read window-wait
histograms from the `hist` lines the campaign harness prints at the end of
each E1/E2 run. One row per run, kind and non-empty bucket. Bucket values
are Hist.value() (the bucket's midpoint in ns; buckets are about 3% wide).

usage: r4_hist.py OUT.csv RAW_DIR...
"""
import csv, glob, os, re, sys

out, dirs = sys.argv[1], sys.argv[2:]
with open(out, "w", newline="") as fh:
    w = csv.writer(fh, lineterminator="\n")
    w.writerow(["item", "mode", "rep", "kind", "n", "max_ns", "bucket_ns", "count"])
    for d in dirs:
        for path in sorted(glob.glob(os.path.join(d, "*.out"))):
            m = re.match(r"(E\d)-(plain|journal|cwal)-(\d+)\.out$", os.path.basename(path))
            if not m:
                continue
            for line in open(path):
                if not line.startswith("hist "):
                    continue
                kv = dict(re.findall(r"(\w+)=(\S+)", line))
                for b in kv["buckets"].split(","):
                    v, c = b.split(":")
                    w.writerow([m.group(1), m.group(2), m.group(3), kv["kind"], kv["n"], kv["max_ns"], v, c])
print("ok", out)
