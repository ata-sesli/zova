#!/usr/bin/env python3
"""Crash and failure coverage of every durable step (Gate S S1, #370).

Every durable step of the engine reaches the test hooks through a fault
event (`fault.event`, `raw_file.failStep`, the raw_file and Cell steps) or
an injected failure (`fault.shouldFail`). With CWAL_COVER_DIR set, each crash
at an event, each crash at a named kill point (CWAL_KILL) and each injected
failure leaves one file in that directory per distinct kind, tag and call
stack (src/cwal/cwal.zig, `fault.cover`). This script runs the hooked test
suites with it and turns the files into a table: for every call site of a
durable step in the engine, which crash kinds reached it (a process kill,
power loss, ENOSPC, EIO), and which of its callers were reached by kills
but never by power loss.

    scripts/crash-tag-coverage.py run OUT [STEP...]   # default: every hooked suite, in one build
    scripts/crash-tag-coverage.py report OUT [--markdown FILE]

`run` needs zig (ZIG, default `zig`; build options such as -Doptimize go
after `--`) and an empty OUT, `report` needs llvm-symbolizer. Run both
from the repository root on one checkout: `report` reads the test
executables `run` left in .zig-cache. The table covers the Zig suites only
(not prototypes/cwal or torture.py). A site is matched by the line of the
call in a recorded stack; a call site reached only through a crash that a
test causes itself (a direct `fault.crash()`, a signal) is not counted.
"""

import argparse
import collections
import json
import os
import re
import subprocess
import sys
import threading
import time

STEPS = [
    "test-cwal",
    "test-cwal-membership",
    "test-replication-crash",
    "test-replicated-prepare",
    "test-online-index-crash",
]
POINT_KINDS = ["kill-point", "powerloss-point"]

# The fault layer itself: frames in these are skipped.
LAYER = re.compile(r"^cwal\.cwal\.(fault|raw_file|overlay|test_delay)\.|\.crashPoint(__\w+)?$")
# Calls that emit a fault event or an injected failure.
STEP_CALL = re.compile(
    r"raw_file\.(failStep|rename|unlink|mkdir|rmdir)\("
    r"|Cell\([^)]*\)\.(creating|write|syncing|truncating|rename|unlink|mkdir|dirSyncing)\("
    r"|fault\.(event|probe|shouldFail)\("
    r"|\btruncateDurably\("
    r"|test_delay\.point\(|crashPoint\("
)
# A named kill point: `hit("name")` (test_delay, cwal_set) or `crashPoint("name")`,
# whose wrapper may add a prefix; `hitm("prefix", member)` names `prefix<member>`.
POINT_CALL = re.compile(r"\b(crashPoint|hit)\(\"([^\"]+)\"\)|\b(hitm)\(\"([^\"]+)\",")
POINT_PREFIX = re.compile(r"\"([^\"]+)\" \+\+ name")
# Code that reaches the hooks: a step, a kill point or a hooks-only branch.
HOOK_MARK = re.compile(STEP_CALL.pattern + r"|crashPoint\(|\bhitm?\(|test_delay\.|\bhooks\b|raw_file\.|Cell\(")
SYSCALL = re.compile(r"\b(?:sys|libc|std\.c|posix)\.(?:fsync|fdatasync|rename|renameat|unlink|unlinkat|ftruncate|pwrite|write|rmdir)\(|F_FULLFSYNC")
LAYER_STRUCTS = re.compile(r"^(pub )?const (fault|raw_file|overlay|test_delay) = struct \{")
FN = re.compile(r"^\s*(pub )?(inline |noinline |export )?fn (\w+)\(")


def run(out, steps, options):
    zig = os.environ.get("ZIG", "zig")
    os.makedirs(out, exist_ok=True)
    out = os.path.abspath(out)
    env = dict(os.environ, CWAL_COVER_DIR=out)
    print(f"zig build {' '.join(steps + options)} with CWAL_COVER_DIR={out}", flush=True)
    t0 = time.time()
    stop = threading.Event()

    def progress():
        while not stop.wait(60):
            print(f"  .. {len(os.listdir(out))} records, {int(time.time() - t0)} s", flush=True)

    threading.Thread(target=progress, daemon=True).start()
    rc = subprocess.call([zig, "build", *steps, *options], env=env)
    stop.set()
    print(f"exit {rc}, {len(os.listdir(out))} records, {int(time.time() - t0)} s", flush=True)
    return rc


def read_records(out):
    """Yields (kind, tag, exe, [addresses])."""
    for name in sorted(os.listdir(out)):
        with open(os.path.join(out, name)) as f:
            lines = f.read().splitlines()
        if len(lines) < 2 or not lines[1].startswith("exe "):
            continue
        head = lines[0].split()
        yield head[0], head[1], lines[1][4:], [int(a, 16) for a in head[3:]]


def symbolize(exe, addresses):
    """{address: [(function, file, line), ...]} (inlined frames first)."""
    if not addresses:
        return {}
    ordered = sorted(addresses)
    args = ["llvm-symbolizer", f"--obj={exe}", "--output-style=JSON", "--inlines"]
    text = subprocess.run(args, input="\n".join(f"0x{a - 1:x}" for a in ordered), capture_output=True, text=True, check=True).stdout
    result = {}
    for a, entry in zip(ordered, (json.loads(line) for line in text.splitlines() if line.strip())):
        result[a] = [(s["FunctionName"], s["FileName"], s["Line"]) for s in entry.get("Symbol", [])]
    return result


def relative(path, root):
    return os.path.relpath(path, root) if path.startswith(root + os.sep) else path


def engine_file(path):
    base = os.path.basename(path)
    return (path.startswith("src/") and path.endswith(".zig") and not path.startswith("src/cli/")
            and not base.endswith(("_tests.zig", "_benchmark.zig", "_driver.zig")) and not base.startswith("test_")
            and base not in ("main.zig", "storage_compat_check.zig"))


def clean(function):
    return re.sub(r"__(func|anon)_\d+", "", function)


def engine_sources(root):
    """Yields (path, [(line number, code, function)]) for every engine
    file, without the fault layer's own definitions and without comments."""
    for dirpath, _, files in sorted(os.walk(os.path.join(root, "src"))):
        for name in sorted(files):
            path = relative(os.path.join(dirpath, name), root)
            if not engine_file(path):
                continue
            with open(os.path.join(root, path)) as f:
                lines = f.read().splitlines()
            depth, layer_until, function, kept = 0, None, "?", []
            for n, line in enumerate(lines, 1):
                if layer_until is None and LAYER_STRUCTS.match(line):
                    layer_until = depth
                m = FN.match(line)
                if m:
                    function = m.group(3)
                code = line.split("//")[0]
                if layer_until is None:
                    kept.append((n, code, function))
                depth += code.count("{") - code.count("}")
                if layer_until is not None and depth <= layer_until and "}" in code:
                    layer_until = None
            yield path, kept


def static_scan(root):
    """The durable-step call sites [(file, line, function)], the named kill
    points {name}, and the engine functions that make a durable syscall but
    reach no hook {(file, function): [line]}."""
    sites, points = [], set()
    hooked, syscalls = set(), collections.defaultdict(list)
    for path, lines in engine_sources(root):
        prefix = ""
        for _, code, function in lines:
            m = POINT_PREFIX.search(code) if function == "crashPoint" else None
            if m:
                prefix = m.group(1)
        for n, code, function in lines:
            if STEP_CALL.search(code) and function != "crashPoint":
                sites.append((path, n, function))
            for m in POINT_CALL.finditer(code):
                kind, name = (m.group(1), m.group(2)) if m.group(1) else (m.group(3), m.group(4))
                points.add(prefix + name if kind == "crashPoint" else name + "<n>" if kind == "hitm" else name)
            if HOOK_MARK.search(code):
                hooked.add((path, function))
            if SYSCALL.search(code):
                syscalls[(path, function)].append(n)
    unhooked = {key: lines for key, lines in sorted(syscalls.items()) if key not in hooked}
    return sites, points, unhooked


def report(out, markdown):
    root = os.getcwd()
    records = list(read_records(out))
    by_exe = collections.defaultdict(set)
    for _, _, exe, addresses in records:
        by_exe[exe].update(addresses)
    frames = {}
    for exe, addresses in by_exe.items():
        if not os.path.exists(exe):
            sys.exit(f"missing executable {exe}: run `report` on the checkout `run` used")
        for a, symbols in symbolize(exe, addresses).items():
            frames[(exe, a)] = symbols

    # Per engine line: the kinds that reached it, the tags, and per caller.
    line_kinds = collections.defaultdict(set)
    caller_kinds = collections.defaultdict(lambda: collections.defaultdict(set))
    tags = collections.defaultdict(set)
    innermost = collections.Counter()
    points = collections.defaultdict(set)
    for kind, tag, exe, addresses in records:
        if kind in POINT_KINDS:
            points[tag].add(kind)
            continue
        stack = []
        for a in addresses:
            for function, path, line in frames.get((exe, a), []):
                stack.append((function, relative(path, root), line))
        # The engine frames, innermost first, up to the first test frame.
        engine = []
        for f, p, n in stack:
            if LAYER.search(f):
                continue
            if engine_file(p):
                engine.append((f, p, n))
            elif p.startswith("src/") and engine:
                break
        if engine:
            innermost[engine[0][1:]] += 1
        for i, (f, p, n) in enumerate(engine):
            line_kinds[(p, n)].add(kind)
            tags[(p, n)].add(tag)
            caller = clean(engine[i + 1][0]) if i + 1 < len(engine) else "(test)"
            caller_kinds[(p, n)][caller].add(kind)

    sites, static_points, unhooked = static_scan(root)
    # `hitm` points: `prefix<member>` in the table.
    for tag in list(points):
        name = re.sub(r"\d+$", "<n>", tag)
        if name != tag and name in static_points:
            points[name] |= points.pop(tag)
    site_keys = {(p, n) for p, n, _ in sites}
    rows = []
    for path, line, function in sites:
        k = line_kinds.get((path, line), set())
        no_pl = sorted(c for c, kinds in caller_kinds.get((path, line), {}).items() if "kill" in kinds and "powerloss" not in kinds)
        rows.append((path, line, function, k, sorted(tags.get((path, line), ())), no_pl))

    mark = lambda ok: "yes" if ok else "**no**"
    count = lambda kind: sum(1 for r in rows if kind in r[3])
    o = []
    o.append(f"Records: {len(records)} from {len({r[2] for r in records})} test executables.")
    o.append(f"Durable-step call sites in the engine: {len(rows)}; reached by a kill: {count('kill')}; "
             f"by power loss: {count('powerloss')}; by ENOSPC: {count('enospc')}; by EIO: {count('eio')}; "
             f"by none: {sum(1 for r in rows if not r[3])}.")
    o.append("")
    o.append("| Call site | Function | Tags | Kill | Power loss | ENOSPC | EIO | Callers killed but never power-lost |")
    o.append("|---|---|---|---|---|---|---|---|")
    for path, line, function, k, t, no_pl in rows:
        o.append(f"| `{path}:{line}` | `{function}` | {', '.join(t) or '-'} | {mark('kill' in k)} | {mark('powerloss' in k)} | "
                 f"{mark('enospc' in k)} | {mark('eio' in k)} | {', '.join(f'`{c}`' for c in no_pl) or '-'} |")
    o.append("")
    o.append("| Named kill point (CWAL_KILL) | Kill | Power loss |")
    o.append("|---|---|---|")
    for name in sorted(static_points | set(points)):
        o.append(f"| `{name}` | {mark('kill-point' in points[name])} | {mark('powerloss-point' in points[name])} |")
    o.append("")
    o.append("Engine functions with a durable syscall (write, sync, rename, unlink, truncate) and no hook "
             "step or kill point. No sweep crashes or fails inside them; a caller's step just before or after "
             "may still cover the call (a static list, not checked by the run).")
    o.append("")
    o.append("| Function | Syscall lines |")
    o.append("|---|---|")
    for (path, function), lines in unhooked.items():
        o.append(f"| `{path}` `{function}` | {', '.join(map(str, lines))} |")
    missed = sorted(k for k in innermost if k not in site_keys)
    if missed:
        o.append("")
        o.append("Recorded steps the static scan does not list (extend STEP_CALL): " + ", ".join(f"`{p}:{n}`" for p, n in missed) + ".")
    text = "\n".join(o) + "\n"
    if markdown:
        with open(markdown, "w") as f:
            f.write(text)
    else:
        sys.stdout.write(text)
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run", help="run the hooked suites with CWAL_COVER_DIR")
    r.add_argument("out")
    r.add_argument("steps", nargs="*")
    p = sub.add_parser("report", help="the coverage table")
    p.add_argument("out")
    p.add_argument("--markdown")
    a = ap.parse_args()
    if a.cmd == "run":
        options = [x for x in a.steps if x.startswith("-")]
        return run(a.out, [x for x in a.steps if not x.startswith("-")] or STEPS, options)
    return report(a.out, a.markdown)


if __name__ == "__main__":
    sys.exit(main())
