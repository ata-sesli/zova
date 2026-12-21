#!/usr/bin/env python3
"""Slopes and a MANIFEST.md for one Gate S S4 soak run (#370, plan 6.2).

    scripts/soak-report.py [--wal-limit BYTES] RUN_DIR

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

WAL limit: every wal_bytes sample of every `<node>:<member>` must be at
most --wal-limit bytes, by default 64 MiB (67108864), a fixed bound the
maintainer approved for S4 (#370, #590). A member with a sample above it is
a WAL limit failure: the script names the member, its first sample above
the limit (time and value), its peak and how many samples were above, on
standard error and in the MANIFEST's checks, and exits 1.

Bounded growth is #301's rule: each metric levels off, and its least-squares
slope over the run's last third is within noise. Neither #301 nor the plan
says how much noise, so apart from the WAL limit this script decides nothing
about growth: per metric and subject it records the slope over the final
third, the growth that slope projects over the final third, the residual
standard deviation and the level, for the maintainer to read. Metrics are
read three ways:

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

The exit status is 0 when the report was written and no WAL was above the
limit, also when the run has a check_fail event (the harness fails its job
for those); 1 when the report was written and a WAL was above the limit;
and 2 when the input is missing or malformed.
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
WAL_METRIC = "wal_bytes"
# The default WAL limit: 64 MiB, approved for S4 (#370, #590).
DEFAULT_WAL_LIMIT = 64 * 1024 * 1024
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


def wal_limit_failures(series, limit):
    """One dict per wal_bytes series with a sample above limit: subject,
    count, (first t_s, value) and (peak t_s, value), ordered by the first
    such sample's time."""
    out = []
    for (metric, subject), points in series.items():
        if metric != WAL_METRIC:
            continue
        above = [p for p in points if p[1] > limit]
        if above:
            out.append({"subject": subject, "count": len(above), "first": above[0],
                        "peak": max(above, key=lambda p: p[1])})
    out.sort(key=lambda f: (f["first"][0], f["subject"]))
    return out


def wal_failure_text(f, limit):
    return (f"{WAL_METRIC} {f['subject']} above the WAL limit ({limit} bytes): {f['count']} samples, "
            f"first at t_s={fmt(f['first'][0])} with {fmt(f['first'][1])}, "
            f"peak {fmt(f['peak'][1])} at t_s={fmt(f['peak'][0])}")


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


def manifest(run, rows, events, end, wal_limit, wal_failures):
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
        "The one fixed bound is the WAL limit, under Checks.",
        "",
    ]

    lines += ["## Checks", ""]
    passes = sum(1 for e in events if e[1] == "check_pass")
    fails = [e for e in events if e[1] == "check_fail"]
    lines.append(f"check_pass: {passes}. check_fail: {len(fails)}.")
    if fails:
        lines += ["", "**Check failures:**", ""]
        lines += md_table(["t_s", "subject", "detail"], [[fmt(t), s, d] for t, _, s, d in fails])
    lines += ["", f"WAL limit: {wal_limit} bytes ({fmt(wal_limit / (1024 * 1024))} MiB). "
              f"WAL limit failures: {len(wal_failures)}."]
    if wal_failures:
        lines += ["", f"**Members whose {WAL_METRIC} went above the WAL limit:**", ""]
        lines += md_table(
            ["Member", "Samples above", "First t_s", "First value", "Peak t_s", "Peak value"],
            [[f["subject"], str(f["count"]), fmt(f["first"][0]), fmt(f["first"][1]),
              fmt(f["peak"][0]), fmt(f["peak"][1])] for f in wal_failures],
        )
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


def positive_int(text):
    try:
        value = int(text)
    except ValueError:
        raise argparse.ArgumentTypeError(f"{text!r} is not a whole number") from None
    if value <= 0:
        raise argparse.ArgumentTypeError(f"{text} is not positive")
    return value


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("run_dir", type=Path)
    ap.add_argument("--wal-limit", type=positive_int, default=DEFAULT_WAL_LIMIT, metavar="BYTES",
                    help=f"the most bytes any wal_bytes sample may have (default {DEFAULT_WAL_LIMIT}, 64 MiB)")
    a = ap.parse_args(argv)
    try:
        run, series, events = load(a.run_dir)
    except InputError as e:
        print(f"soak-report: {e}", file=sys.stderr)
        return 2
    end = max(points[-1][0] for points in series.values())
    rows = analyse(series, end)
    write_slopes(a.run_dir / "slopes.csv", rows)
    wal_failures = wal_limit_failures(series, a.wal_limit)
    (a.run_dir / "MANIFEST.md").write_text(manifest(run, rows, events, end, a.wal_limit, wal_failures))
    fails = sum(1 for e in events if e[1] == "check_fail")
    print(f"soak-report: {len(rows)} series, {len(events)} events, {fails} check failures, "
          f"{len(wal_failures)} WAL limit failures; wrote {a.run_dir / 'slopes.csv'} and {a.run_dir / 'MANIFEST.md'}")
    for f in wal_failures:
        print(f"soak-report: {wal_failure_text(f, a.wal_limit)}", file=sys.stderr)
    return 1 if wal_failures else 0


if __name__ == "__main__":
    sys.exit(main())
