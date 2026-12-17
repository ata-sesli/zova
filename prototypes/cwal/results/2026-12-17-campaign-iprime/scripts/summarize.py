#!/usr/bin/env python3
"""Build E1.csv / E1-summary.csv or E2.csv / E2-summary.csv from raw logs.

usage: summarize.py E1|E2 RAW_DIR OUT_DIR
Per run (raw/<item>/<item>-<mode>-<rep>.out): the wrun summary, resources,
health, phase, steady, wait and walrestarts lines; diskstats deltas (E1);
the final third of the interval lines. Per mode, the strace run's sync
counts per syscall and file kind, divided by its writer ops. The summary
gives min / median / max per mode and flags each metric where CWAL's median
differs from plain WAL's by more than the larger of the two run-to-run
ranges (max - min).
"""
import csv, glob, os, re, statistics, sys
from collections import Counter

item, raw, outd = sys.argv[1], sys.argv[2], sys.argv[3]


def kv(line):
    return dict(re.findall(r"(\w+)=(\S+)", line))


def parse(path):
    r, iv, walm = {}, [], []
    for line in open(path):
        k = line.split(" ", 1)[0]
        if k in ("summary", "resources", "health", "phase", "steady", "wait", "walrestarts", "tail"):
            r[k] = kv(line)
        elif k == "interval":
            iv.append({a: float(b) for a, b in kv(line).items()})
        elif k == "walm":
            walm.append({a: float(b) for a, b in kv(line).items()})
    return r, iv, walm


def f(x):
    try:
        return float(x)
    except (TypeError, ValueError):
        return None


rows = []
for path in sorted(glob.glob(os.path.join(raw, f"{item}-*-*.out"))):
    m = re.match(rf"{item}-(plain|journal|cwal)-(\d+)\.out$", os.path.basename(path))
    if not m:
        continue
    mode, rep = m.group(1), int(m.group(2))
    r, iv, walm = parse(path)
    s, res, h, ph, st, wt, wr = (r.get(k, {}) for k in ("summary", "resources", "health", "phase", "steady", "wait", "walrestarts"))
    third = iv[-max(1, len(iv) // 3):] if iv else []
    ck = [l for l in open(path[:-4] + ".check").read().strip().splitlines() if not l.startswith("#")] if os.path.exists(path[:-4] + ".check") else ["missing"]
    ck = ck or ["empty"]
    ds = {}
    if os.path.exists(path[:-4] + ".diskstats"):
        ds = kv(open(path[:-4] + ".diskstats").read().splitlines()[-1])
    row = {
        "item": item, "mode": mode, "rep": rep,
        "target_write_ops_s": s.get("target_write_ops_s"), "write_ops_s": s.get("write_ops_s"),
        "writer_ops": h.get("writer_ops"), "writer_ops_offered": h.get("writer_ops_offered"),
        "reader_ops_min": h.get("reader_ops_min"), "reader_ops_offered_per_reader": h.get("reader_ops_offered"), "read_ops_s": s.get("read_ops_s"),
        "write_p50_us": s.get("write_p50_us"), "write_p99_us": s.get("write_p99_us"), "write_max_us": s.get("write_max_us"),
        "read_p50_us": s.get("read_p50_us"), "read_p99_us": s.get("read_p99_us"), "read_max_us": s.get("read_max_us"),
        "last3_write_p50_us": st.get("write_p50_us"), "last3_write_p99_us": st.get("write_p99_us"), "last3_write_max_us": ph.get("steady_write_max_us"),
        "last3_read_p50_us": st.get("read_p50_us"), "last3_read_p99_us": st.get("read_p99_us"), "last3_read_max_us": ph.get("steady_read_max_us"),
        "read_retries": s.get("read_retries"), "write_retries": s.get("write_retries"),
        "snapshot_reads": s.get("snapshot_reads"), "snapshot_waits": s.get("snapshot_waits"), "admission_waits": s.get("admission_waits"),
        "restart_windows": s.get("restart_windows"), "auto_checkpoints": s.get("auto_checkpoints"),
        "reads": wt.get("reads"), "window_waited_reads": wt.get("waited"), "window_wait_p50_us": wt.get("waited_p50_us"),
        "window_wait_p99_us": wt.get("waited_p99_us"), "window_wait_max_us": wt.get("waited_max_us"), "window_wait_total_ms": wt.get("total_ms"),
        "last3_window_waited_reads": wt.get("steady_waited"), "last3_window_wait_p99_us": wt.get("steady_waited_p99_us"), "last3_window_wait_max_us": wt.get("steady_waited_max_us"),
        "cpu_s": res.get("cpu_s"), "writer_cpu_s": res.get("writer_cpu_s"), "reader_cpu_s": res.get("reader_cpu_s"),
        "peak_rss_mb": res.get("peak_rss_mb"), "peak_fds": res.get("peak_fds"),
        "wchar_mb": res.get("wchar_mb"), "proc_write_bytes_mb": res.get("write_bytes_mb"), "harness_fsyncs": res.get("fsyncs"),
        "harness_fsyncs_per_write_op": res.get("fsyncs_per_write_op"), "disk_written_mb": ds.get("mb"), "disk_writes": ds.get("writes_delta"),
        "disk_flushes": ds.get("flushes_delta"),
        "peak_wal_mb": res.get("peak_wal_mb"), "last_interval_wal_mb": iv[-1]["wal_mb"] if iv else None,
        "last3_wal_mb_mean": round(statistics.mean(x["wal_mb"] for x in third), 1) if third else None,
        "last3_wal_mb_max": max(x["wal_mb"] for x in third) if third else None,
        "last3_rss_mb_mean": round(statistics.mean(x["rss_mb"] for x in third), 1) if third else None,
        "last3_fds_max": max(x["fds"] for x in third) if third else None,
        "ckpt_runs": h.get("ckpt_runs"), "ckpt_complete": h.get("ckpt_complete"),
        "wal_restarts_sampled": "/".join(wr.get(f"m{i}", "-") for i in range(5)) if wr else None,
        "check": ck[-1][:60],
    }
    rows.append(row)

if not rows:
    sys.exit("no runs")
cols = list(rows[0].keys())
with open(os.path.join(outd, f"{item}.csv"), "w", newline="") as fh:
    w = csv.DictWriter(fh, cols, lineterminator="\n")
    w.writeheader()
    w.writerows(rows)

# Sync counts from the traced runs.
SY = ["fsync", "fdatasync", "sync_file_range"]
trace = {}
for path in sorted(glob.glob(os.path.join(raw, f"{item}-*-strace.strace"))):
    mode = re.match(rf"{item}-(\w+)-strace", os.path.basename(path)).group(1)
    c = Counter()
    for line in open(path):
        m = re.search(r"\b(fsync|fdatasync|sync_file_range)\((\d+)<([^>]*)>", line)
        if m:
            name = os.path.basename(m.group(3))
            kind = re.sub(r"^(main|s\d)\.db", "member", name) if name.endswith((".db", "-wal", "-journal")) or ".db" in name else ("directory" if "." not in name else name)
            if name.startswith(("run-", "trace-")):
                kind = "directory"
            if "-mj" in name:
                kind = "super-journal"
            c[(m.group(1), kind)] += 1
    out = open(path[:-7] + ".out").read()
    wops = f(kv(next((l for l in out.splitlines() if l.startswith("health")), ""))["writer_ops"]) if "health" in out else None
    trace[mode] = (c, wops)
with open(os.path.join(outd, f"{item}-syncs.csv"), "w", newline="") as fh:
    w = csv.writer(fh, lineterminator="\n")
    w.writerow(["item", "mode", "syscall", "file", "count", "writer_ops", "per_writer_op"])
    for mode, (c, wops) in trace.items():
        for (sc, kind), n in sorted(c.items()):
            w.writerow([item, mode, sc, kind, n, wops, f"{n / wops:.3f}" if wops else ""])
        tot = sum(c.values())
        w.writerow([item, mode, "all", "all", tot, wops, f"{tot / wops:.3f}" if wops else ""])

# Summary per mode, with flags for CWAL vs plain.
num = [k for k in cols if k not in ("item", "mode", "rep", "check", "wal_restarts_sampled")]
modes = [m for m in ("plain", "journal", "cwal") if any(r["mode"] == m for r in rows)]
with open(os.path.join(outd, f"{item}-summary.csv"), "w", newline="") as fh:
    w = csv.writer(fh, lineterminator="\n")
    w.writerow(["item", "metric"] + [f"{m}_{s}" for m in modes for s in ("min", "median", "max")] + ["cwal_vs_plain_flag"])
    for k in num:
        stats = {}
        for m in modes:
            xs = [f(r[k]) for r in rows if r["mode"] == m and f(r[k]) is not None]
            stats[m] = (min(xs), statistics.median(xs), max(xs)) if xs else (None, None, None)
        flag = ""
        if stats.get("cwal", (None,))[1] is not None and stats.get("plain", (None,))[1] is not None:
            rng = max(stats["cwal"][2] - stats["cwal"][0], stats["plain"][2] - stats["plain"][0])
            d = stats["cwal"][1] - stats["plain"][1]
            if abs(d) > rng:
                flag = f"differs by {d:+.4g} (range {rng:.4g})"
        w.writerow([item, k] + [("" if v is None else f"{v:.4g}") for m in modes for v in stats[m]] + [flag])
    w.writerow([item, "check"] + ["; ".join(sorted(set(r["check"] for r in rows if r["mode"] == m))) for m in modes for _ in range(3)] + [""])
print(f"{item}: {len(rows)} runs, modes {modes}, traced {sorted(trace)}")
