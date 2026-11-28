#!/usr/bin/env python3
"""Summarize workload.py --raw logs for the WAL-growth comparison (T8, T4).

  ./t8_summary.py results/<dir>/mixed-plain-r16.log results/<dir>/mixed-cwal-r16.log

Per run: checkpoint runs that reached the WAL end on every member, per-member
end and restart counts, WAL size, RSS and open descriptors over the final
third of the interval reports (to show whether they level off), and, for
test-hooks builds, what stopped each short checkpoint and each refused WAL
restart.
"""
import re, sys


def kv(line):
    return dict(re.findall(r"(\w+)=(\S+)", line))


def summarize(path):
    ckpts, intervals, restarts, other = [], [], [], {}
    for line in open(path):
        if line.startswith("ckpt "):
            ckpts.append(kv(line))
        elif line.startswith("interval "):
            intervals.append({k: float(v) for k, v in kv(line).items()})
        elif line.startswith("restarts "):
            restarts.append(kv(line))
        elif line.startswith(("summary ", "resources ", "health ", "windows ")):
            other[line.split()[0]] = kv(line)
    mode = other.get("health", {}).get("mode", path)
    runs = {}
    for c in ckpts:
        runs.setdefault(int(c["run"]), []).append(c)
    complete = sum(all(c["end"] == "1" for c in cs) for cs in runs.values())
    print(f"== {mode}: {path}")
    print(f"  checkpoint runs {len(runs)}, reached the WAL end on every member {complete} "
          f"({100 * complete / max(len(runs), 1):.0f}%)")
    members = sorted({int(c["member"]) for c in ckpts})
    for m in members:
        cs = [c for c in ckpts if int(c["member"]) == m]
        ends = sum(c["end"] == "1" for c in cs)
        rs = sum(c["restarted"] == "1" for c in cs)
        # Frames appended since the previous run: all of them after a
        # restart, else the growth of mxFrame.
        appended = [int(c["log"]) if c["restarted"] == "1" else int(c["log"]) - int(p["log"]) for p, c in zip(cs, cs[1:])]
        mean = sum(appended) / max(len(appended), 1)
        print(f"  member {m}: end {ends}/{len(cs)}, WAL restarted before {rs} runs, max frames {max(int(c['log']) for c in cs)}, "
              f"frames appended per run {mean:.0f}")
    if intervals:
        k = max(len(intervals) // 3, 1)
        last = intervals[-k:]
        rng = lambda f: f"{min(x[f] for x in last):.1f}..{max(x[f] for x in last):.1f}"
        print(f"  final third ({len(last)} reports): wal_mb {rng('wal_mb')}, rss_mb {rng('rss_mb')}, fds {rng('fds')}; "
              f"peak wal_mb {max(x['wal_mb'] for x in intervals):.1f}")
    short = [c for c in ckpts if c["end"] == "0" and c["rc"] == "0"]
    denied = [c for c in ckpts if c["rc"] != "0"]
    if any("blk_index" in c or "blk" in c for c in short):
        blocked = [c for c in short if "blk_index" in c]
        win = sum(int(c["blk_window"]) > 0 for c in blocked)
        win_only = sum(int(c["blk_window"]) > 0 and int(c["blk_normal"]) == 0 and int(c["blk_writer"]) == 0 for c in blocked)
        norm = sum(int(c["blk_normal"]) > 0 for c in blocked)
        none = sum(c.get("blk") == "none" for c in short)
        empty = sum(int(c["blk_window"]) + int(c["blk_normal"]) + int(c["blk_writer"]) == 0 for c in blocked)
        print(f"  short member checkpoints {len(short)} (refused {len(denied)}): stopped by a read mark {len(blocked)}, "
              f"not by a read mark {none}")
        print(f"    blocking lock held by a window-start reader {win} ({100 * win / max(len(blocked), 1):.0f}%), "
              f"only window-start readers {win_only}, a normal reader {norm}, no holder seen {empty}")
    elif short or denied:
        print(f"  short member checkpoints {len(short)}, refused {len(denied)}")
    for r in restarts:
        if int(r["attempts"]):
            print(f"  member {r['member']} WAL restarts: attempts {r['attempts']}, refused {r['refused']} "
                  f"(window-start reader {r['refused_window_start']}, normal reader {r['refused_normal']}, "
                  f"writer {r['refused_writer']}, none seen {r['refused_unknown']})")
    if "windows" in other:
        w = other["windows"]
        print(f"  publication windows {w['count']}, mean {w['mean_us']} us, max {w['max_us']} us")
    if "summary" in other:
        s = other["summary"]
        print(f"  snapshot reads {s.get('snapshot_reads')} of {float(s['read_ops_s']) * float(other['resources']['wall_s']):.0f} reads, "
              f"write p50/p99 {s['write_p50_us']}/{s['write_p99_us']} us, read p50/p99 {s['read_p50_us']}/{s['read_p99_us']} us")


for p in sys.argv[1:]:
    summarize(p)
