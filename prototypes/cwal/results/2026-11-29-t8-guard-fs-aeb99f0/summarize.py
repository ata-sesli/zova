#!/usr/bin/env python3
"""T8 option 3 qualification tables: long-lived readers (size cap and
checkpoint progress), ext4/XFS, and nbench at 16 and 31 members.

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
        "holds": num(L.get("long", {}), "holds"),
        "held_s": num(L.get("long", {}), "held_s"),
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
    ("long-reader holds / held s", ("holds", "held_s")),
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


def kv(path):
    d = {}
    for line in open(path):
        parts = line.split()
        if parts and parts[0] in ("nbench", "nguard"):
            d.update(p.split("=", 1) for p in parts[1:] if "=" in p)
    return d


def main():
    base = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.abspath(__file__))
    for prefix, title in (("long", "2 long readers holding each snapshot 5 s, back to back"), ("gap", "1 long reader holding each snapshot 3 s, 2 s pause")):
        long_rows = []
        for c in CANDIDATES:
            logs = glob.glob(os.path.join(base, f"{prefix}-{c}", "mixed-*.log"))
            if logs:
                long_rows.append((f"{prefix}-{c}", row(logs[0])))
        if long_rows:
            print(f"## Long-lived readers under sustained writes (closed loop 60 s, warm-up 15 s, {title})\n")
            table(long_rows, "run")
            p = dict(long_rows).get(f"{prefix}-plain")
            if p:
                print("\n| run | write ops/s % of plain | waiting reads % | steady read p99 % of plain | peak WAL x plain | mean WAL x plain |")
                print("| --- | --- | --- | --- | --- | --- |")
                for label, d in long_rows:
                    print(f"| {label} | {100 * d['write_ops'] / p['write_ops']:.1f} | {d['wait_pct']:.2f} | {100 * d['steady_p99'] / p['steady_p99']:.0f} | {d['peak_wal'] / p['peak_wal']:.2f} | {d['mean_wal'] / p['mean_wal']:.2f} |")
            print()
    fs_rows = []
    for rnd in ("", "r2-"):
        for fs in ("ext4", "xfs"):
            for c in CANDIDATES:
                logs = glob.glob(os.path.join(base, f"{fs}-{rnd}{c}", "mixed-*.log"))
                if logs:
                    d = row(logs[0])
                    s = parse(logs[0])[0].get("summary", {})
                    d["wp50"] = num(s, "write_p50_us") / 1e3
                    d["wp95"] = num(s, "write_p95_us") / 1e3
                    d["wmax"] = num(s, "write_max_us") / 1e3
                    fs_rows.append((f"{fs}-{rnd}{c}", fs, c, d))
    if fs_rows:
        print("## Filesystems (closed loop 40 s, warm-up 15 s, loop images on btrfs; round 1 plain, opt1, ginf; round 2 (r2) reversed)\n")
        print("| run | write ops/s | write p50/p95/p99/max ms | steady write p99 ms | steady read p99 ms | waiting reads % | WAL extend writes | per write op | WAL truncations | truncate ms total | fsyncs | disk MB | peak / mean WAL MB | guard acquires |")
        print("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
        for label, _, _, d in fs_rows:
            per = d["extend"] / d["wops"] if d["wops"] else 0
            print(f"| {label} | {d['write_ops']:.1f} | {d['wp50']:.1f}/{d['wp95']:.1f}/{d['wp99']:.1f}/{d['wmax']:.0f} | {d['steady_wp99']:.1f} | {d['steady_p99']:.1f} | {d['wait_pct']:.2f} | {d['extend']:.0f} | {per:.1f} | {d['truncs']:.0f} | {d['trunc_ms']:.1f} | {d['fsyncs']:.0f} | {d['disk_mb']:.0f} | {d['peak_wal']:.1f}/{d['mean_wal']:.1f} | {d['g_acq']:.0f} |")
        print("\n### Mean of rounds\n")
        print("| fs | candidate | rounds | write ops/s | write p50/p95/p99 ms | steady write p99 ms | steady read p99 ms | waiting reads % | WAL extend writes per op | truncate ms total | peak / mean WAL MB |")
        print("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
        for fs in ("ext4", "xfs"):
            for c in CANDIDATES:
                ds = [d for _, f, cc, d in fs_rows if f == fs and cc == c]
                if not ds:
                    continue
                m = lambda k: sum(d[k] for d in ds) / len(ds)
                per = sum(d["extend"] / d["wops"] for d in ds if d["wops"]) / len(ds)
                print(f"| {fs} | {c} | {len(ds)} | {m('write_ops'):.1f} | {m('wp50'):.1f}/{m('wp95'):.1f}/{m('wp99'):.1f} | {m('steady_wp99'):.1f} | {m('steady_p99'):.1f} | {m('wait_pct'):.2f} | {per:.1f} | {m('trunc_ms'):.1f} | {m('peak_wal'):.1f}/{m('mean_wal'):.1f} |")
        print()
    nb = {}
    for f in sorted(glob.glob(os.path.join(base, "nbench", "r*-n*-*.log"))):
        m = re.match(r"r(\d+)-n(\d+)-(\w+)\.log$", os.path.basename(f))
        if m:
            nb.setdefault((int(m.group(2)), m.group(3)), []).append((int(m.group(1)), kv(f)))
    if nb:
        cols = ["write_ops_s", "write_p50_us", "write_p99_us", "read_p50_us", "read_p99_us", "read_max_us", "admission_waits", "snapshot_waits",
                "acquires", "members", "acquire_mean_us", "acquire_max_us", "release_mean_us", "open_us", "fds_start", "peak_fds", "peak_rss_mb", "peak_wal_mb", "reset_done", "reset_attempts"]
        print("## nbench: 16 and 31 members (closed-loop writer, 16 readers x 50/s, autocheckpoint 200, 30 s)\n")
        print("| run | " + " | ".join(cols) + " |")
        print("|" + " --- |" * (len(cols) + 1))
        for (n, label) in sorted(nb, key=lambda k: (k[0], ["plain", "opt1", "guard", "roff", "rguard", "bopt1", "bg200", "bginf"].index(k[1]))):
            for rnd, d in sorted(nb[(n, label)]):
                print(f"| r{rnd}-n{n}-{label} | " + " | ".join(d.get(c, "-") for c in cols) + " |")
        print("\n### Mean of rounds\n")
        print("| members | candidate | write ops/s | write p99 ms | read p99 ms | waits | guard acquires | members guarded | acquire mean us | peak fds | peak RSS MB | peak WAL MB |")
        print("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
        for (n, label) in sorted(nb, key=lambda k: (k[0], ["plain", "opt1", "guard", "roff", "rguard", "bopt1", "bg200", "bginf"].index(k[1]))):
            ds = [d for _, d in nb[(n, label)]]
            m = lambda k: sum(float(d.get(k, 0)) for d in ds) / len(ds)
            print(f"| {n} | {label} | {m('write_ops_s'):.1f} | {m('write_p99_us') / 1e3:.1f} | {m('read_p99_us') / 1e3:.2f} | {m('admission_waits') + m('snapshot_waits'):.1f} | {m('acquires'):.0f} | {m('members'):.0f} | {m('acquire_mean_us'):.0f} | {m('peak_fds'):.0f} | {m('peak_rss_mb'):.1f} | {m('peak_wal_mb'):.1f} |")
        print()


main()
