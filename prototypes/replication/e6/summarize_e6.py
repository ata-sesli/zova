#!/usr/bin/env python3
"""Summarize run_e6.sh results: per shape and variant, the median over reps
of commits/s, commit p50 and p99, writer CPU, and (polling) producer CPU and
cuts; each variant's median relative to the baseline's."""
import statistics, sys
from collections import defaultdict

rows = defaultdict(list)
for line in open(sys.argv[1]):
    kv = dict(p.split("=", 1) for p in line.split() if "=" in p)
    if "commits_per_s" not in kv:
        print("FAILED:", line.strip())
        continue
    rows[(kv["shape"], kv["variant"])].append(kv)

keys = [("commits_per_s", "commits/s"), ("commit_p50_us", "p50 us"), ("commit_p99_us", "p99 us"), ("cpu_s", "writer cpu s"), ("wal_peak_kb", "wal peak KiB")]
for shape in sorted({s for s, _ in rows}):
    print(f"shape={shape}")
    base = {k: statistics.median(float(r[k]) for r in rows[(shape, "base")]) for k, _ in keys} if (shape, "base") in rows else None
    for v in ("base", "disabled", "enabled", "polling"):
        rs = rows.get((shape, v))
        if not rs:
            continue
        parts = []
        for k, label in keys:
            vals = [float(r[k]) for r in rs]
            med = statistics.median(vals)
            rel = f" ({med / base[k] * 100:.0f}%)" if base and base[k] and v != "base" else ""
            spread = f" [{min(vals):.1f}-{max(vals):.1f}]" if k in ("commits_per_s", "commit_p50_us") else ""
            parts.append(f"{label}={med:.1f}{rel}{spread}")
        if v == "polling":
            parts.append(f"producer cpu s={statistics.median(float(r['producer_cpu_s']) for r in rs):.2f}")
            parts.append(f"cuts={statistics.median(int(r['cuts']) for r in rs):.0f}")
        print(f"  {v:9s} n={len(rs)} " + " ".join(parts))
