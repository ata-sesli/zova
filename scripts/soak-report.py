#!/usr/bin/env python3
"""Slopes and a MANIFEST.md for one Gate S S4 soak run (#370, plan 6.2).

    scripts/soak-report.py RUN_DIR

RUN_DIR is one soak run's output, as the S4 harness writes it:

    samples.csv  t_s,metric,subject,value     one row per sample and metric
    events.csv   t_s,event,subject,detail     kill, restart, promote, enable,
                                              bootstrap, expire, vacuum, bind,
                                              unbind, check_pass, check_fail
    run.json     config, interval_s, started_unix, minutes, seed, commit,
                 arch, os, fs, stores, writers

t_s is seconds since the soak started. A subject names what a metric was
sampled on: `<node>:<member>` for wal_bytes and checkpoint_completed,
`<node>` for history_bytes and envelope_store_bytes, `<role>:<pid>` for
rss_bytes, open_fds and producer_cpu_s. A restarted process has a new pid,
so it starts a new series.

The script writes RUN_DIR/slopes.csv and RUN_DIR/MANIFEST.md. Keep RUN_DIR
apart from the job's log directory, whose MANIFEST.md gate-s-finish.sh
writes.

Bounded growth is #301's rule: each metric levels off, and its least-squares
slope over the run's last third is within noise. Neither #301 nor the plan
says how much noise, so this script decides nothing about growth: per
metric and subject it records the slope over the final third, the growth
that slope projects over the final third, the residual standard deviation
and the level, for the maintainer to read. Metrics are read three ways:

    level    every metric not named below (bytes, descriptors, backlogs):
             fitted on its values.
    rate     producer_cpu_s, a cumulative CPU time: fitted on its rate
             between samples (CPU seconds per second), not on its level.
    counter  checkpoint_completed, a cumulative count the harness keeps
             across kills: reported as the completions in the final third,
             which must keep rising, not level off.

The T8 bound, peak WAL at most 1.25 times plain WAL's, is #301's criterion,
not part of S4's, and S4 runs no plain-WAL baseline. The report gives the
peak WAL of each member and says the ratio is not evaluated.

The exit status is 0 when the report was written, also when the run has a
check_fail event (the harness fails its job for those), and 2 when the input
is missing or malformed.
"""
import argparse
import csv
import json
import math
import sys
from collections import Counter, defaultdict
from pathlib import Path

SAMPLES_HEADER = ["t_s", "metric", "subject", "value"]
EVENTS_HEADER = ["t_s", "event", "subject", "detail"]
RUN_FIELDS = ["config", "interval_s", "started_unix", "minutes", "seed", "commit", "arch", "os", "fs", "stores", "writers"]
RATE_METRICS = {"producer_cpu_s"}
COUNTER_METRICS = {"checkpoint_completed"}
# A fit needs at least this many points in the final third.
MIN_FIT_POINTS = 3
SLOPES_HEADER = [
    "metric", "subject", "kind", "points", "level", "slope_per_h",
    "growth_final_third", "growth_pct", "resid_sd", "peak", "first_t_s", "last_t_s",
]


class InputError(Exception):
    pass


def kind_of(metric):
    if metric in RATE_METRICS:
        return "rate"
    if metric in COUNTER_METRICS:
        return "counter"
    return "level"


def read_csv(path, header):
    """The rows of a CSV file with exactly this header, as dicts, each with
    its line number."""
    if not path.is_file():
        raise InputError(f"{path}: missing")
    with path.open(newline="") as f:
        reader = csv.reader(f)
        first = next(reader, None)
        if first != header:
            raise InputError(f"{path}: header is {first}, expected {header}")
        rows = []
        for line, row in enumerate(reader, start=2):
            if not row:
                continue
            if len(row) != len(header):
                raise InputError(f"{path}:{line}: {len(row)} fields, expected {len(header)}")
            rows.append((line, dict(zip(header, row))))
        return rows


def number(path, line, field, text):
    try:
        value = float(text)
    except ValueError:
        raise InputError(f"{path}:{line}: {field} {text!r} is not a number") from None
    if not math.isfinite(value):
        raise InputError(f"{path}:{line}: {field} {text!r} is not finite")
    return value


def load(run_dir):
    """(run, series, events): run.json's fields; {(metric, subject):
    [(t_s, value)] sorted by time}; [(t_s, event, subject, detail)]."""
    run_path = run_dir / "run.json"
    if not run_path.is_file():
        raise InputError(f"{run_path}: missing")
    try:
        run = json.loads(run_path.read_text())
    except json.JSONDecodeError as e:
        raise InputError(f"{run_path}: {e}") from None
    if not isinstance(run, dict):
        raise InputError(f"{run_path}: not a JSON object")
    missing = [k for k in RUN_FIELDS if k not in run]
    if missing:
        raise InputError(f"{run_path}: missing {', '.join(missing)}")

    samples_path = run_dir / "samples.csv"
    series = defaultdict(list)
    for line, row in read_csv(samples_path, SAMPLES_HEADER):
        if not row["metric"]:
            raise InputError(f"{samples_path}:{line}: empty metric")
        t = number(samples_path, line, "t_s", row["t_s"])
        value = number(samples_path, line, "value", row["value"])
        series[(row["metric"], row["subject"])].append((t, value))
    if not series:
        raise InputError(f"{samples_path}: no samples")
    for points in series.values():
        points.sort(key=lambda p: p[0])

    events_path = run_dir / "events.csv"
    events = []
    for line, row in read_csv(events_path, EVENTS_HEADER):
        t = number(events_path, line, "t_s", row["t_s"])
        events.append((t, row["event"], row["subject"], row["detail"]))
    events.sort(key=lambda e: e[0])
    return run, dict(series), events


def fit(points):
    """(slope per second, mean, residual standard deviation) of the
    least-squares line through points; None for fewer than MIN_FIT_POINTS
    or a single time."""
    n = len(points)
    if n < MIN_FIT_POINTS:
        return None
    mt = sum(t for t, _ in points) / n
    mv = sum(v for _, v in points) / n
    stt = sum((t - mt) ** 2 for t, _ in points)
    if stt == 0:
        return None
    slope = sum((t - mt) * (v - mv) for t, v in points) / stt
    resid = sum((v - (mv + slope * (t - mt))) ** 2 for t, v in points)
    return slope, mv, math.sqrt(resid / (n - 2))


def rates(points):
    """The rate between consecutive samples, at the later one's time."""
    out = []
    for (t0, v0), (t1, v1) in zip(points, points[1:]):
        if t1 > t0:
            out.append((t1, (v1 - v0) / (t1 - t0)))
    return out


def analyse(series, end):
    """One row per series (see SLOPES_HEADER), the final third being
    [end * 2/3, end]."""
    start = end * 2 / 3
    span = end - start
    rows = []
    for (metric, subject), points in sorted(series.items()):
        kind = kind_of(metric)
        row = {
            "metric": metric, "subject": subject, "kind": kind,
            "peak": max(v for _, v in points),
            "first_t_s": points[0][0], "last_t_s": points[-1][0],
        }
        if kind == "counter":
            before = [v for t, v in points if t <= start]
            inside = [v for t, v in points if t >= start]
            row["points"] = len(inside)
            row["level"] = points[-1][1]
            # Completions in the final third: the last count less the count
            # when it began (or, for a series that began inside it, its first).
            base = before[-1] if before else (inside[0] if inside else None)
            row["growth_final_third"] = points[-1][1] - base if inside and base is not None else None
            rows.append(row)
            continue
        values = rates(points) if kind == "rate" else points
        # A rate's peak is the highest rate, not the cumulative value.
        row["peak"] = max((v for _, v in values), default=None)
        window = [(t, v) for t, v in values if t >= start]
        row["points"] = len(window)
        result = fit(window)
        if result is not None:
            slope, level, sd = result
            row["level"] = level
            row["slope_per_h"] = slope * 3600
            row["growth_final_third"] = slope * span
            row["growth_pct"] = 100 * slope * span / level if level else None
            row["resid_sd"] = sd
        rows.append(row)
    return rows


def fmt(value):
    if value is None:
        return ""
    if isinstance(value, float):
        if value == int(value) and abs(value) < 1e15:
            return str(int(value))
        # Bytes and counts in full; small values and rates to 6 digits.
        return f"{value:.0f}" if abs(value) >= 1e4 else f"{value:.6g}"
    return str(value)


def write_slopes(path, rows):
    with path.open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(SLOPES_HEADER)
        for row in rows:
            w.writerow([fmt(row.get(k)) for k in SLOPES_HEADER])


def md_table(header, rows):
    out = ["| " + " | ".join(header) + " |", "|" + "---|" * len(header)]
    out += ["| " + " | ".join(cell.replace("|", "\\|") for cell in r) + " |" for r in rows]
    return out


def manifest(run, rows, events, end):
    start = end * 2 / 3
    lines = [f"# S4 soak report: configuration {run['config']}", ""]
    lines += md_table(["Field", "Value"], [[k, fmt(run[k])] for k in RUN_FIELDS])
    lines += [
        "",
        f"Samples: {sum(1 for _ in rows)} series up to t = {fmt(end)} s. "
        f"The final third is t = {fmt(start)} to {fmt(end)} s.",
        "",
        "No pass rule for growth is applied here: #301 asks for a slope within",
        "noise and names no threshold. The maintainer reads the slopes below.",
        "",
    ]

    lines += ["## Checks", ""]
    passes = sum(1 for e in events if e[1] == "check_pass")
    fails = [e for e in events if e[1] == "check_fail"]
    lines.append(f"check_pass: {passes}. check_fail: {len(fails)}.")
    if fails:
        lines += ["", "**Check failures:**", ""]
        lines += md_table(["t_s", "subject", "detail"], [[fmt(t), s, d] for t, _, s, d in fails])
    lines.append("")

    lines += ["## Events", ""]
    counts = Counter(e[1] for e in events)
    lines += md_table(["Event", "Count"], [[k, str(v)] for k, v in sorted(counts.items())]) if counts else ["None."]
    lines.append("")

    fitted = [r for r in rows if r["kind"] != "counter" and "slope_per_h" in r]
    for kind, title, unit in (("level", "Levels", "value"), ("rate", "Rates", "per second")):
        group = [r for r in fitted if r["kind"] == kind]
        if not group:
            continue
        lines += [f"## {title} over the final third", ""]
        if kind == "rate":
            lines += ["Fitted on the rate between samples (CPU seconds per second), not on the cumulative value.", ""]
        lines += md_table(
            ["Metric", "Subject", "Points", f"Level ({unit})", "Slope per hour", "Growth over the final third", "Growth %", "Residual SD", "Peak"],
            [[r["metric"], r["subject"], str(r["points"]), fmt(r["level"]), fmt(r["slope_per_h"]),
              fmt(r["growth_final_third"]), fmt(r["growth_pct"]), fmt(r["resid_sd"]), fmt(r["peak"])] for r in group],
        )
        lines.append("")

    counters = [r for r in rows if r["kind"] == "counter"]
    if counters:
        lines += ["## Counters", "", "A counter must keep rising: completions in the final third.", ""]
        lines += md_table(
            ["Metric", "Subject", "Last value", "In the final third", "Rising"],
            [[r["metric"], r["subject"], fmt(r["level"]), fmt(r["growth_final_third"]),
              "no data" if r["growth_final_third"] is None else ("yes" if r["growth_final_third"] > 0 else "**no**")]
             for r in counters],
        )
        lines.append("")

    wal = [r for r in rows if r["metric"] == "wal_bytes"]
    if wal:
        lines += ["## Peak WAL per member", "",
                  "The T8 ratio (peak WAL at most 1.25 times plain WAL's) is #301's criterion, not part of S4: "
                  "it is not evaluated, and S4 runs no plain-WAL baseline.", ""]
        lines += md_table(["Member", "Peak wal_bytes"], [[r["subject"], fmt(r["peak"])] for r in wal])
        lines.append("")

    short = [r for r in rows if r["kind"] != "counter" and "slope_per_h" not in r]
    if short:
        lines += ["## Series without a fit", "",
                  f"Fewer than {MIN_FIT_POINTS} points in the final third, usually a process killed before it. "
                  "Their peaks are in slopes.csv.", ""]
        lines += md_table(["Metric", "Subject", "Points in the final third", "Last t_s"],
                          [[r["metric"], r["subject"], str(r["points"]), fmt(r["last_t_s"])] for r in short])
        lines.append("")
    return "\n".join(lines)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("run_dir", type=Path)
    a = ap.parse_args(argv)
    try:
        run, series, events = load(a.run_dir)
    except InputError as e:
        print(f"soak-report: {e}", file=sys.stderr)
        return 2
    end = max(points[-1][0] for points in series.values())
    rows = analyse(series, end)
    write_slopes(a.run_dir / "slopes.csv", rows)
    (a.run_dir / "MANIFEST.md").write_text(manifest(run, rows, events, end))
    fails = sum(1 for e in events if e[1] == "check_fail")
    print(f"soak-report: {len(rows)} series, {len(events)} events, {fails} check failures; "
          f"wrote {a.run_dir / 'slopes.csv'} and {a.run_dir / 'MANIFEST.md'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
