#!/usr/bin/env python3
"""Summarize workload.py --raw logs for the WAL-growth comparison (T8, T4).

  ./t8_summary.py results/<dir>/mixed-plain-r16.log results/<dir>/mixed-cwal-r16.log
  ./t8_summary.py --table <label>=<log> ...   # one comparison row per run
  ./t8_summary.py --reset <label>=<log> ...   # option 1 (WAL reset) metrics

Per run: checkpoint runs that reached the WAL end on every member, per-member
end and restart counts, WAL size, RSS and open descriptors over the final
third of the interval reports (to show whether they level off), and, for
test-hooks builds, what stopped each short checkpoint and each refused WAL
restart.
"""
import re, sys


def kv(line):
    return dict(re.findall(r"(\w+)=(\S+)", line))


def parse(path):
    ckpts, intervals, restarts, retries, other = [], [], [], [], {}
    for line in open(path):
        if line.startswith("ckpt "):
            ckpts.append(kv(line))
        elif line.startswith("interval "):
            intervals.append({k: float(v) for k, v in kv(line).items()})
        elif line.startswith("restarts "):
            restarts.append(kv(line))
        elif line.startswith("retries "):
            retries.append(kv(line))
        elif line.startswith(("summary ", "resources ", "health ", "windows ", "experiment ", "tail ")):
            other[line.split()[0]] = kv(line)
    return ckpts, intervals, restarts, retries, other


def summarize(path):
    ckpts, intervals, restarts, retries, other = parse(path)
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
            if "attempts_in_window" in r:
                print(f"    inside the publication window: attempts {r['attempts_in_window']}, refused {r['refused_in_window']}, "
                      f"with a reader that began in that window {r['refused_current_window']}, only such readers {r['refused_current_only']}")
    for q in retries:
        if int(q["attempts"]) or int(q["deferred"]):
            print(f"  member {q['member']} checkpoint retries {q['attempts']}: reached the WAL end {q['completed']}, failed {q['failed']}, "
                  f"short (window-start reader {q['short_window_start']}, normal only {q['short_normal']}), deferred {q['deferred']}, "
                  f"mean {q['mean_us']} us, max {q['max_us']} us, total {q['total_ms']} ms; next restart attempt after a completed retry "
                  f"{q['restart_attempts_after']}, restarted {q['restarted_after']}")
    if "experiment" in other:
        e = other["experiment"]
        if "retry" in e:
            print(f"  experiment: retry={e['retry']} retry_min_frames={e['retry_min_frames']} admission={e['admission']} auto_frames={e['auto_frames']} auto_at={e.get('auto_at', '-')}")
        else:
            print(f"  experiment: admission={e['admission']} reset={e['reset']} reset_main={e['reset_main']}; resets {e['reset_attempts']}, "
                  f"done {e['reset_done']}, refused by read marks {e['reset_busy_marks']}, copy short {e['reset_busy_copy']}, failed {e['reset_failed']}, "
                  f"mean {e['reset_mean_us']} us, max {e['reset_max_us']} us; WAL extended {e['wal_extend_writes']} times by {e['wal_extend_mb']} MB, "
                  f"truncated {e['wal_truncates']} times in {e['wal_truncate_ms']} ms")
    if "windows" in other:
        w = other["windows"]
        print(f"  publication windows {w['count']}, mean {w['mean_us']} us, max {w['max_us']} us"
              + (f", readers told to wait in {w['sensitive']}, auto checkpoints {w['auto_checkpoints']}" if "sensitive" in w else ""))
    if "restart_windows" in other.get("summary", {}):
        s = other["summary"]
        print(f"  windows that asked readers to wait {s['restart_windows']}, automatic checkpoints {s['auto_checkpoints']}")
    if "summary" in other:
        s = other["summary"]
        print(f"  snapshot reads {s.get('snapshot_reads')} of {float(s['read_ops_s']) * float(other['resources']['wall_s']):.0f} reads, "
              f"write p50/p99 {s['write_p50_us']}/{s['write_p99_us']} us, read p50/p99 {s['read_p50_us']}/{s['read_p99_us']} us")
        if "snapshot_waits" in s:
            print(f"  snapshot opens that waited for the window {s['snapshot_waits']} (reader wait {s['reader_window_wait_ms']} ms in all)"
                  + (f", checkpoint retries {s['ckpt_retries']}" if "ckpt_retries" in s else ""))
        if "admission_waits" in s:
            print(f"  reads that waited for the window instead of opening snapshots {s['admission_waits']}")
        print(f"  write p50/p95/p99/max {s['write_p50_us']}/{s['write_p95_us']}/{s['write_p99_us']}/{s['write_max_us']} us, "
              f"read p50/p95/p99/max {s['read_p50_us']}/{s['read_p95_us']}/{s['read_p99_us']}/{s['read_max_us']} us")


def ms(us):
    return f"{float(us) / 1000:.1f}"


def row(label, path):
    ckpts, intervals, restarts, retries, other = parse(path)
    s, h, res = other["summary"], other["health"], other["resources"]
    k = max(len(intervals) // 3, 1)
    last = intervals[-k:]
    wal = f"{min(x['wal_mb'] for x in last):.1f}-{max(x['wal_mb'] for x in last):.1f}" if intervals else "-"
    runs = {}
    for c in ckpts:
        runs.setdefault(int(c["run"]), []).append(c)
    rs = {m: sum(c["restarted"] == "1" for c in ckpts if int(c["member"]) == m) for m in (0, 1, 3)}
    att = sum(int(r["attempts"]) for r in restarts)
    ref = sum(int(r["refused"]) for r in restarts)
    riw = sum(int(r.get("refused_in_window", 0)) for r in restarts)
    rcur = sum(int(r.get("refused_current_window", 0)) for r in restarts)
    q = {f: sum(float(x[f]) for x in retries) for f in ("attempts", "completed", "total_ms", "restart_attempts_after", "restarted_after")} if retries else {}
    qmax = max((int(x["max_us"]) for x in retries), default=0)
    w = other.get("windows", {})
    cells = [
        label,
        f"{h['ckpt_complete']}/{h['ckpt_runs']}" if int(h["ckpt_runs"]) else "-",
        wal, res["peak_wal_mb"],
        f"{rs[0]}/{rs[1]}/{rs[3]}" if ckpts else "-",
        f"{att}/{ref}/{riw}/{rcur}" if restarts else "-",
        f"{q['attempts']:.0f}/{q['completed']:.0f}/{q['total_ms']:.0f}/{ms(qmax)}/{q['restarted_after']:.0f}" if q and q["attempts"] else "-",
        "/".join(ms(s[f]) for f in ("write_p50_us", "write_p95_us", "write_p99_us", "write_max_us")),
        "/".join(ms(s[f]) for f in ("read_p50_us", "read_p95_us", "read_p99_us", "read_max_us")),
        s.get("snapshot_reads", "-"), s.get("snapshot_waits", "-"), s.get("admission_waits", "-"),
        f"{float(s.get('reader_window_wait_ms', 0)) / 1000:.1f}",
        s.get("restart_windows", w.get("sensitive", "-")), s.get("auto_checkpoints", w.get("auto_checkpoints", "-")), res["fsyncs"], res["ckpt_s"],
    ]
    return "| " + " | ".join(str(c) for c in cells) + " |"


def reset_row(label, path):
    _, _, _, _, other = parse(path)
    s, res, t = other["summary"], other["resources"], other.get("tail", {})
    e = other.get("experiment", {})
    reads = float(s["read_ops_s"]) * float(res["wall_s"])
    waits = int(s.get("admission_waits", 0)) + int(s.get("snapshot_waits", 0))
    att, done = int(e.get("reset_attempts", 0)), int(e.get("reset_done", 0))
    cells = [
        label, s["write_ops_s"], f"{reads:.0f}", f"{waits} ({100 * waits / max(reads, 1):.2f}%)",
        "/".join(ms(x) for x in (s["read_p50_us"], s["read_p99_us"], t.get("read_p999_us", 0), s["read_max_us"])),
        "/".join(ms(x) for x in (s["write_p50_us"], s["write_p99_us"], t.get("write_p999_us", 0), s["write_max_us"])),
        s.get("restart_windows", "-"),
        f"{att}/{done} ({100 * done / att:.0f}%)" if att else "-",
        f"{e['reset_mean_us']}/{e['reset_max_us']}" if att else "-",
        res["fsyncs"], res["write_bytes_mb"],
        f"{e.get('wal_extend_mb', '-')}/{e.get('wal_truncates', '-')}",
        res["peak_wal_mb"], t.get("mean_wal_mb", "-"),
    ]
    return "| " + " | ".join(str(c) for c in cells) + " |"


RESET_HEADER = ["run", "write ops/s", "reads", "waiting reads", "read p50/p99/p99.9/max ms", "write p50/p99/p99.9/max ms",
                "restart windows", "resets attempted/done", "reset mean/max us", "fsyncs", "disk writes MB",
                "WAL extended MB/truncations", "peak WAL MB", "mean WAL MB"]

HEADER = ["run", "harness ckpt complete", "WAL MB final third", "peak WAL MB", "restarts before runs m0/m1/m3",
          "restart attempts/refused/in window/current window", "retries n/complete/total ms/max ms/restarted after",
          "write p50/p95/p99/max ms", "read p50/p95/p99/max ms", "snapshot reads", "snapshot waits", "admission waits",
          "reader wait s", "restart windows", "auto ckpts", "fsyncs", "harness ckpt s"]

if sys.argv[1:2] == ["--reset"]:
    print("| " + " | ".join(RESET_HEADER) + " |")
    print("|" + " --- |" * len(RESET_HEADER))
    for arg in sys.argv[2:]:
        label, path = arg.split("=", 1)
        print(reset_row(label, path))
elif sys.argv[1:2] == ["--table"]:
    print("| " + " | ".join(HEADER) + " |")
    print("|" + " --- |" * len(HEADER))
    for arg in sys.argv[2:]:
        label, path = arg.split("=", 1)
        print(row(label, path))
else:
    for p in sys.argv[1:]:
        summarize(p)
