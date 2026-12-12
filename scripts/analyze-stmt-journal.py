"""Summarize scripts/bench-stmt-journal.sh results: medians per malloc
setting, workload and spill threshold, with the spread (max - min) over
passes for latency metrics."""
import statistics
import sys
from collections import defaultdict

LATENCY = [f"{mode}_{op}_us" for mode in ("auto", "txn") for op in ("insert", "update", "delete", "replace")]
LATENCY += [f"batch_{op}_us_row" for op in ("insert", "update", "delete", "replace")]
RESOURCES = ["sqlite_peak_kb", "maxrss_kb", "tmp_opens", "tmp_write_kb", "minflt", "stime_ms"]
FAILED = ["failed_ms", "expected_error", "sqlite_peak_kb", "maxrss_kb", "tmp_opens", "tmp_write_kb", "rollback_ok"]


def spill_key(spill):
    return (1, 0) if spill == "memory" else (0, int(spill))


def label(spill):
    if spill == "memory":
        return "temp_store=memory"
    n = int(spill)
    return f"{n // 1048576} MiB" if n >= 1048576 else f"{n // 1024} KiB"


rows = defaultdict(list)
for line in open(sys.argv[1]):
    kv = dict(p.split("=", 1) for p in line.split() if "=" in p)
    if "workload" not in kv:
        continue
    workload = kv["workload"] if kv["concurrent"] == "1" else f"tracked x{kv['concurrent']}"
    rows[(kv["malloc"], workload, kv["spill"])].append(kv)

for malloc in ("default", "trim"):
    title = "glibc defaults" if malloc == "default" else "fixed trim threshold (64 MiB)"
    for workload in ("untracked", "tracked", "wide", "tracked x8", "failed"):
        keys = sorted({k[2] for k in rows if k[0] == malloc and k[1] == workload}, key=spill_key)
        if not keys:
            continue
        metrics = FAILED if workload == "failed" else LATENCY + RESOURCES
        print(f"\n### {workload}, {title}\n")
        print("| metric | " + " | ".join(label(s) for s in keys) + " |")
        print("|---|" + "---|" * len(keys))
        for m in metrics:
            cells = []
            for s in keys:
                values = [float(r[m]) for r in rows[(malloc, workload, s)] if m in r]
                if not values:
                    cells.append("")
                    continue
                med = statistics.median(values)
                if m in LATENCY or m == "failed_ms":
                    cells.append(f"{med:.2f} (±{(max(values) - min(values)) / 2:.2f})")
                else:
                    cells.append(f"{med:.0f}")
            print(f"| {m} | " + " | ".join(cells) + " |")
