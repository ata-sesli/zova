#!/usr/bin/env python3
"""Summarize scripts/bench-commit-modes.sh results against the #303 D3 gates.

Usage: analyze-commit-modes-303.py RESULTS [RECOVERY] [--compare OTHER_RESULTS LABEL]

Medians over repetitions per (filesystem, point, protocol); the spread is the
min-max of commit p50. Results from before #687 also hold plain WAL, which the
ratios and gates (D3) need; without it those cells are "-". Ratios are CWAL /
plain WAL. Gates (D3):
  writer throughput >= 90%, commit p50 <= 110%, read p99 <= 110%,
  equal fsyncs per cross-file commit (whole part, since checkpoint syncs are
  amortized over commits), peak WAL <= 1.25x,
  one-member set (stores=0): commit p50 and open time <= 110%.
With --compare, also prints CWAL here against CWAL in OTHER_RESULTS (for
example the engine before #314), commit p50 and throughput only.
"""

import statistics
import sys
from collections import defaultdict

POINT_KEYS = ("fs", "stores", "shape", "batch", "readers", "long_reader")


def parse(path):
    rows = []
    with open(path) as f:
        for line in f:
            if "FAILED" in line or not line.strip():
                continue
            rows.append(dict(field.split("=", 1) for field in line.split()))
    return rows


def number(value):
    return None if value in (None, "-") else float(value)


def grouped(rows):
    groups = defaultdict(list)
    for row in rows:
        groups[(tuple(row.get(k, "") for k in POINT_KEYS), row["protocol"])].append(row)
    return groups


def median(rows, key):
    values = [number(r.get(key)) for r in rows]
    values = [v for v in values if v is not None]
    return statistics.median(values) if values else None


def spread(rows, key):
    values = [number(r[key]) for r in rows if number(r.get(key)) is not None]
    return f"{min(values):.0f}-{max(values):.0f}" if values else "-"


def ratio(a, b):
    return None if a is None or b in (None, 0) else a / b


def fmt(value, digits=1):
    return "-" if value is None else f"{value:.{digits}f}"


def gate(value, limit, higher_is_better=False):
    if value is None:
        return "-"
    ok = value >= limit if higher_is_better else value <= limit
    return f"{value * 100:.0f}% {'pass' if ok else 'FAIL'}"


def sort_key(point):
    fs, stores, shape, batch, readers, long_reader = point
    return (fs, int(stores), int(readers or 0), long_reader, shape)


def main():
    args = sys.argv[1:]
    compare = None
    if "--compare" in args:
        i = args.index("--compare")
        compare = (args[i + 1], args[i + 2])
        args = args[:i] + args[i + 3:]
    groups = grouped(parse(args[0]))
    points = sorted({point for point, _ in groups}, key=sort_key)
    failures = []

    print("| fs | stores | shape | readers | CWAL p50 µs (spread) | plain p50 µs (spread) | p50 | throughput | fsyncs CWAL/plain | peak WAL | read p99 | open |")
    print("|---|---:|---|---|---:|---:|---|---|---|---|---|---|")
    for point in points:
        cwal = groups.get((point, "cwal"), [])
        plain = groups.get((point, "plain"), [])
        if not cwal:
            continue
        fs, stores, shape, batch, readers, long_reader = point
        p50 = ratio(median(cwal, "commit_p50_us"), median(plain, "commit_p50_us"))
        rate = ratio(median(cwal, "commits_per_s"), median(plain, "commits_per_s"))
        sync_c, sync_p = median(cwal, "syncs_per_commit"), median(plain, "syncs_per_commit")
        wal = ratio(median(cwal, "wal_peak_kb"), median(plain, "wal_peak_kb"))
        read = ratio(median(cwal, "read_p99_us"), median(plain, "read_p99_us")) if readers not in ("", "0") else None
        is_reader_point = readers not in ("", "0") or long_reader == "1"
        open_ratio = ratio(median(cwal, "open_us"), median(plain, "open_us"))
        cells = {
            "p50": gate(p50, 1.10),
            "throughput": gate(rate, 0.90, higher_is_better=True),
            "peak WAL": gate(wal, 1.25),
            "read p99": gate(read, 1.10),
            # The open-time gate applies to one-member sets; others are reported.
            "open": gate(open_ratio, 1.10) if stores == "0" else (f"{open_ratio * 100:.0f}%" if open_ratio else "-"),
        }
        if shape.startswith("cross") and sync_c is not None and sync_p is not None:
            # Checkpoints add fractional syncs on top of a commit's whole ones.
            cells["fsyncs"] = f"{sync_c:.2f}/{sync_p:.2f} {'pass' if int(sync_c) == int(sync_p) else 'FAIL'}"
        else:
            cells["fsyncs"] = f"{fmt(sync_c, 2)}/{fmt(sync_p, 2)}"
        for name, cell in cells.items():
            if cell.endswith("FAIL"):
                failures.append(f"{fs} stores={stores} {shape} readers={readers or 0}{' long' if long_reader == '1' else ''}: {name} {cell}")
        reader_text = f"{readers}{' +long' if long_reader == '1' else ''}" if is_reader_point else "0"
        print(f"| {fs} | {stores} | {shape} | {reader_text} | {fmt(median(cwal, 'commit_p50_us'))} ({spread(cwal, 'commit_p50_us')}) | "
              f"{fmt(median(plain, 'commit_p50_us'))} ({spread(plain, 'commit_p50_us')}) | {cells['p50']} | {cells['throughput']} | "
              f"{cells['fsyncs']} | {cells['peak WAL']} | {cells['read p99']} | {cells['open']} |")

    print()
    print(f"Gate failures: {len(failures)}")
    for failure in failures:
        print(f"- {failure}")

    if len(args) > 1:
        rec = defaultdict(list)
        for row in parse(args[1]):
            rec[(row["fs"], row["stores"], row["protocol"])].append(row)
        print()
        print("| fs | stores | protocol | WAL before kB | recovery open µs | warm open µs |")
        print("|---|---:|---|---:|---:|---:|")
        for key in sorted(rec, key=lambda k: (k[0], int(k[1]), k[2])):
            rows = rec[key]
            print(f"| {key[0]} | {key[1]} | {key[2]} | {fmt(median(rows, 'wal_before_kb'), 0)} | "
                  f"{fmt(median(rows, 'recover_open_us'))} | {fmt(median(rows, 'open_us'))} |")

    if compare:
        other = grouped(parse(compare[0]))
        print()
        print(f"CWAL here against CWAL in {compare[1]}:")
        print()
        print("| fs | stores | shape | readers | p50 µs here | p50 µs other | p50 | throughput |")
        print("|---|---:|---|---|---:|---:|---|---|")
        for point in points:
            here, there = groups.get((point, "cwal")), other.get((point, "cwal"))
            if not here or not there:
                continue
            fs, stores, shape, _, readers, long_reader = point
            print(f"| {fs} | {stores} | {shape} | {readers or 0}{' +long' if long_reader == '1' else ''} | "
                  f"{fmt(median(here, 'commit_p50_us'))} | {fmt(median(there, 'commit_p50_us'))} | "
                  f"{fmt((ratio(median(here, 'commit_p50_us'), median(there, 'commit_p50_us')) or 0) * 100, 0)}% | "
                  f"{fmt((ratio(median(here, 'commits_per_s'), median(there, 'commits_per_s')) or 0) * 100, 0)}% |")


if __name__ == "__main__":
    main()
