#!/usr/bin/env python3
"""T8 option 3 tables: one row per run, then the mean of the rounds per
candidate, for the fixed-rate (f) and closed-loop (c) runs.

Usage: summarize.py [results dir]   (default: this script's directory)
"""
import glob
import os
import re
import sys

CANDIDATES = ["plain", "opt1", "g200", "ginf"]


def parse(path):
    lines = {}
    gens = 0
    for line in open(path):
        parts = line.split()
        if not parts or "=" not in line:
            continue
        kv = dict(p.split("=", 1) for p in parts[1:] if "=" in p)
        if parts[0] == "restarts":
            gens += int(kv["attempts"]) - int(kv["refused"])
        else:
            lines.setdefault(parts[0], {}).update(kv)
    return lines, gens


def num(d, k, default=0.0):
    try:
        return float(d.get(k, default))
    except ValueError:
        return default


def row(path):
    L, gens = parse(path)
    s, t, r, ph = L.get("summary", {}), L.get("tail", {}), L.get("resources", {}), L.get("phase", {})
    e, g = L.get("experiment", {}), L.get("guard", {})
    reads = num(ph, "warm_reads") + num(ph, "steady_reads")
    aw, sw = num(s, "admission_waits"), num(s, "snapshot_waits")
    done = num(e, "reset_done")
    return {
        "write_ops": num(s, "write_ops_s"),
        "reads": reads,
        "adm": aw,
        "snap": sw,
        "wait_pct": 100 * (aw + sw) / reads if reads else 0,
        "steady_wait_pct": 100 * (num(ph, "steady_admission_waits") + num(ph, "steady_snapshot_waits")) / num(ph, "steady_reads", 1),
        "warm_p99": num(ph, "warm_read_p99_us") / 1e3,
        "warm_p999": num(ph, "warm_read_p999_us") / 1e3,
        "warm_max": num(ph, "warm_read_max_us") / 1e3,
        "steady_p99": num(ph, "steady_read_p99_us") / 1e3,
        "steady_p999": num(ph, "steady_read_p999_us") / 1e3,
        "steady_max": num(ph, "steady_read_max_us") / 1e3,
        "p99": num(s, "read_p99_us") / 1e3,
        "p999": num(t, "read_p999_us") / 1e3,
        "max": num(s, "read_max_us") / 1e3,
        "wp99": num(s, "write_p99_us") / 1e3,
        "steady_wp99": num(ph, "steady_write_p99_us") / 1e3,
        "restart_windows": num(s, "restart_windows"),
        "resets": f"{int(done)}/{int(num(e, 'reset_attempts'))}" if e.get("reset") not in (None, "off") else "-",
        "g_acq": num(g, "acquires"),
        "g_win": num(g, "windows"),
        "g_cap": num(g, "capped"),
        "g_fail": num(g, "failures"),
        "g_mean": num(g, "acquire_mean_us"),
        "g_max": num(g, "acquire_max_us"),
        "g_rel": num(g, "release_mean_us"),
        "auto_ckpt": num(s, "auto_checkpoints"),
        "rss": num(r, "peak_rss_mb"),
        "fds": num(r, "peak_fds"),
        "fsyncs": num(r, "fsyncs"),
        "disk_mb": num(r, "write_bytes_mb"),
        "extend": num(e, "wal_extend_writes"),
        "truncs": num(e, "wal_truncates"),
        "trunc_ms": num(e, "wal_truncate_ms"),
        "wops": num(L.get("health", {}), "writer_ops"),
        "peak_wal": num(r, "peak_wal_mb"),
        "mean_wal": num(t, "mean_wal_mb"),
        "gens": gens + done,
    }


def fmt(v):
    if isinstance(v, str):
        return v
    if float(v).is_integer() and abs(v) < 1e6:
        return f"{int(v)}"
    return f"{v:.0f}" if abs(v) >= 100 else f"{v:.2f}" if abs(v) < 10 else f"{v:.1f}"


COLS = [
    ("write ops/s", "write_ops"), ("waiting reads %", "wait_pct"), ("steady waiting %", "steady_wait_pct"),
    ("admission waits", "adm"), ("snapshot waits", "snap"),
    ("warm read p99/p99.9/max ms", ("warm_p99", "warm_p999", "warm_max")),
    ("steady read p99/p99.9/max ms", ("steady_p99", "steady_p999", "steady_max")),
    ("whole read p99/p99.9/max ms", ("p99", "p999", "max")),
    ("write p99 ms (steady)", ("wp99", "steady_wp99")),
    ("restart windows", "restart_windows"), ("resets done/attempted", "resets"),
    ("guard acquires/windows/capped/failures", ("g_acq", "g_win", "g_cap", "g_fail")),
    ("guard acquire mean/max us, release mean us", ("g_mean", "g_max", "g_rel")),
    ("auto checkpoints", "auto_ckpt"), ("peak RSS MB / fds", ("rss", "fds")),
    ("WAL generations", "gens"), ("fsyncs", "fsyncs"), ("disk MB", "disk_mb"),
    ("WAL extend writes", "extend"), ("WAL truncations", "truncs"), ("peak / mean WAL MB", ("peak_wal", "mean_wal")),
]


def cells(d):
    out = []
    for _, k in COLS:
        out.append("/".join(fmt(d[x]) for x in k) if isinstance(k, tuple) else fmt(d[k]))
    return out


def table(rows, first):
    print("| " + " | ".join([first] + [c for c, _ in COLS]) + " |")
    print("|" + " --- |" * (len(COLS) + 1))
    for label, d in rows:
        print("| " + " | ".join([label] + cells(d)) + " |")


def mean(ds):
    m = {}
    for k in ds[0]:
        if isinstance(ds[0][k], str):
            parts = [list(map(int, d[k].split("/"))) for d in ds if d[k] != "-"]
            m[k] = "-" if not parts else f"{sum(p[0] for p in parts) / len(parts):.0f}/{sum(p[1] for p in parts) / len(parts):.0f}"
        else:
            m[k] = sum(d[k] for d in ds) / len(ds)
    return m


def main():
    base = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.abspath(__file__))
    for kind, name in (("f", "Fixed rate (30 writer ops/s, 75 s, warm-up 30 s)"), ("c", "Closed loop (45 s, warm-up 15 s)")):
        runs = {}
        for d in sorted(glob.glob(os.path.join(base, f"r*{kind}-*"))):
            m = re.match(rf"r(\d+){kind}-(\w+)$", os.path.basename(d))
            logs = glob.glob(os.path.join(d, "mixed-*.log"))
            if m and logs:
                runs.setdefault(m.group(2), []).append((int(m.group(1)), row(logs[0])))
        if not runs:
            continue
        print(f"## {name}\n\n### Per run\n")
        table([(f"r{rnd}-{c}", d) for c in CANDIDATES for rnd, d in sorted(runs.get(c, []))], "run")
        means = {c: mean([d for _, d in runs[c]]) for c in CANDIDATES if c in runs}
        print(f"\n### Mean of rounds\n")
        table([(f"{c} (n={len(runs[c])})", means[c]) for c in CANDIDATES if c in means], "candidate")
        if "plain" in means:
            p = means["plain"]
            print("\n### Against plain (mean of rounds)\n")
            print("| candidate | write ops/s % of plain | waiting reads % | steady read p99 % of plain | write p99 % of plain | peak WAL x plain | mean WAL x plain |")
            print("| --- | --- | --- | --- | --- | --- | --- |")
            for c, d in means.items():
                print(f"| {c} | {100 * d['write_ops'] / p['write_ops']:.1f} | {d['wait_pct']:.2f} | {100 * d['steady_p99'] / p['steady_p99']:.0f} | {100 * d['wp99'] / p['wp99']:.0f} | {d['peak_wal'] / p['peak_wal']:.2f} | {d['mean_wal'] / p['mean_wal']:.2f} |")
        print()
    fs_rows = []
    for fs in ("ext4", "xfs"):
        for c in CANDIDATES:
            logs = glob.glob(os.path.join(base, f"{fs}-{c}", "mixed-*.log"))
            if logs:
                fs_rows.append((f"{fs}-{c}", row(logs[0])))
    if fs_rows:
        print("## Filesystems (closed loop 40 s, loop images on btrfs, one round)\n")
        print("| run | write ops/s | write p99 ms (whole/steady) | steady read p99 ms | waiting reads % | WAL extend writes | per write op | WAL truncations | truncate ms total | fsyncs | disk MB | peak / mean WAL MB |")
        print("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
        for label, d in fs_rows:
            per = d["extend"] / d["wops"] if d["wops"] else 0
            print(f"| {label} | {d['write_ops']:.1f} | {d['wp99']:.1f}/{d['steady_wp99']:.1f} | {d['steady_p99']:.1f} | {d['wait_pct']:.2f} | {d['extend']:.0f} | {per:.1f} | {d['truncs']:.0f} | {d['trunc_ms']:.1f} | {d['fsyncs']:.0f} | {d['disk_mb']:.0f} | {d['peak_wal']:.1f}/{d['mean_wal']:.1f} |")
        print()


main()
