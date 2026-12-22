#!/usr/bin/env python3
"""Crash and failure coverage of every durable step (Gate S S1, #370).

Every durable step of the engine reaches the test hooks through a fault
event (`fault.event`, `raw_file.failStep`, the raw_file and Cell steps) or
an injected failure (`fault.shouldFail`). With CWAL_COVER_DIR set, each crash
at an event, each crash at a named kill point and each injected failure
leaves one file in that directory per distinct kind, tag and call stack
(src/cwal/cwal.zig, `fault.cover`). A named kill point's record counts at
its call site as a kill or a power loss. A process ends at a named point
through CWAL_KILL, through a test's `point_hook` (`test_delay.exitAt` and
`crashAt`), or by a kill while it waits at a pause there (CWAL_PAUSE,
CWAL_PAUSE_AT: the record is written when it stops and removed if it goes
on). This script runs the
hooked test suites with it and turns the files into a table: for every
call site of a durable step in the engine, which crash kinds reached it (a
process kill, power loss, ENOSPC, EIO; n/a where the step cannot crash or
fail that way, or runs only under a test mutation), and which of its
callers were reached by kills but never by power loss. A second table
lists the durable syscalls and I/O helper calls that no hook tells the
power-loss model or the failure injection about, with the reason an
expected one needs no sweep.

    scripts/crash-tag-coverage.py run OUT [STEP...]   # default: every hooked suite, in one build
    scripts/crash-tag-coverage.py report OUT [--markdown FILE]

`run` needs zig (ZIG, default `zig`; build options such as -Doptimize go
after `--`) and an empty OUT, `report` needs llvm-symbolizer. Run both
from the repository root on one checkout: `report` reads the test
executables `run` left in .zig-cache. The table covers the Zig suites only
(not prototypes/cwal or torture.py). A site is matched by the line of the
call in a recorded stack; a call site reached only through a crash that a
test causes itself in any other way (a direct `fault.crash()`, a signal
outside a pause) is not counted.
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
LAYER = re.compile(r"^cwal\.cwal\.(fault|raw_file|overlay|test_delay)\.|\.crashPoint(__\w+)?$|\.cwal_set\.hit$")
# Calls that emit a fault event or an injected failure.
STEP_CALL = re.compile(
    r"raw_file\.(failStep|rename|unlink|mkdir|rmdir)\("
    r"|Cell\([^)]*\)\.(creating|write|syncing|truncating|rename|unlink|mkdir|dirSyncing)\("
    r"|fault\.(event|probe|shouldFail)\("
    r"|\btruncateDurably\("
    r"|test_delay\.point\(|crashPoint\("
)
# A step call that can crash (an event) and one that can fail (an injected
# ENOSPC or EIO): `fault.shouldFail` only fails, an event or a named point
# only crashes, the raw_file and Cell steps and truncateDurably do both.
CRASH_CALL = re.compile(STEP_CALL.pattern.replace("|shouldFail", ""))
FAIL_CALL = re.compile(
    r"raw_file\.(failStep|rename|unlink|mkdir|rmdir)\("
    r"|Cell\([^)]*\)\.(creating|write|syncing|truncating|rename|unlink|mkdir|dirSyncing)\("
    r"|fault\.shouldFail\("
    r"|\btruncateDurably\("
)
# A branch only a test mutation takes: `if (fault.mutated("x")) {`.
MUTATION_ONLY = re.compile(r"^\s*if \(fault\.mutated\(\"[^\"]+\"\)( or fault\.mutated\(\"[^\"]+\"\))*\) \{\s*$")
# A named kill point: `hit("name")` (test_delay, cwal_set) or `crashPoint("name")`,
# whose wrapper may add a prefix; `hitm("prefix", member)` names `prefix<member>`.
POINT_CALL = re.compile(r"\b(crashPoint|hit)\(\"([^\"]+)\"\)|\b(hitm)\(\"([^\"]+)\",")
POINT_PREFIX = re.compile(r"\"([^\"]+)\" \+\+ name")
# Code that tells the power-loss model or the failure injection about a
# write: a call within COVER_LINES lines before a durable syscall or I/O
# helper call (or on its line) covers it.
COVER_MARK = re.compile(r"raw_file\.|overlay\.|Cell\(|\bcell[A-Z]\w*\(|\bhooks\b")
COVER_LINES = 8
# I/O helpers: functions whose own syscalls have no hook. A call to one is
# checked like a syscall.
HELPERS = ("writeAll", "syncDir")
IMPORT = re.compile(r"\bconst (\w+) = @import\(\"([^\"]+\.zig)\"\)")
ALIAS = re.compile(r"\bconst (\w+) = (\w+)\.(\w+);")
HELPER_CALL = re.compile(r"(?<![\w.])(?:(\w+)\.)?(" + "|".join(HELPERS) + r")\(")
# Expected entries of the uncovered-call table, by function: why the call
# needs no power-loss or failure sweep.
HELPER_REASON = "an I/O helper: each call of it is checked where it is made"
REASONS = {
    **{(path, name): HELPER_REASON for path in (
        "src/cwal/cwal.zig", "src/cwal/protect.zig", "src/cwal/repl_source.zig", "src/cwal/repl_state.zig",
        "src/replication_sidecar.zig") for name in HELPERS},
    ("src/cwal/cwal.zig", "log"): "the debug log, not state",
    ("src/cwal/cwal.zig", "resetShm"): "the -shm file is not durable state",
    ("src/cwal/cwal.zig", "scanSidecars"): "removes a temporary prepare file, which is never read",
    ("src/cwal/cwal.zig", "settleReserved"): "removes a temporary prepare file, which is never read",
    ("src/cwal/cwal.zig", "preparePhaseTwo"): "removes a temporary prepare file, which is never read",
    ("src/cwal/cwal.zig", "deleteRetired"): "best effort: a retired sidecar that comes back is removed by a later call",
    ("src/cwal/cwal.zig", "removeRetired"): "best effort: a retired sidecar that comes back is removed by a later call",
    ("src/cwal/node_state.zig", "write"): "removes a leftover temporary file, which is never read",
    ("src/cwal/node_state.zig", "remove"): "called by tests only",
    ("src/cwal/cwal.zig", "acquireMember"): "a lock file: the owner id is read only while its writer holds the lock",
    ("src/cwal/cwal.zig", "openCoordination"): "sizes the shared page: a lost size reads as another layout, so a full recovery",
    ("src/replication_export.zig", "removeFiles"): "best effort after a failed export: a directory without `position` is no bootstrap",
    ("src/replication_standby.zig", "removeSidecarFiles"): "best effort after `promoted` is durable: nothing reads `<main>-stores` any more",
    ("src/replication_standby.zig", "removeFlatDir"): "best effort after `promoted` is durable: nothing reads `<main>-stores` any more",
}
# The reasons above are written out in notes/zova-2.0-gate-s-plan.md, 3.3.
SYSCALL_NAMES = ("fsync", "fdatasync", "rename", "renameat", "unlink", "unlinkat", "ftruncate", "pwrite", "write", "rmdir", "mkdir")
# The same through the OS layer (src/cwal/os_posix.zig), which is the only
# file of CWAL and replication that calls the system.
OS_NAMES = ("sync", "syncMapping", "rename", "unlink", "link", "truncate", "pwrite", "append", "rmdir", "mkdir")
OS_LAYER = "src/cwal/os_posix.zig"
SYSCALL = re.compile(r"\b(?:sys|libc|std\.c|posix)\.(?:" + "|".join(SYSCALL_NAMES) + r")\(|F_FULLFSYNC"
                     r"|\b(?:cwal\.)?os\.(?:" + "|".join(OS_NAMES) + r")\(")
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
    """Yields (path, [(line number, code, function, mutation_only)]) for
    every engine file, without the fault layer's own definitions and
    without comments. `mutation_only` marks a line inside a branch only a
    test mutation takes."""
    for dirpath, _, files in sorted(os.walk(os.path.join(root, "src"))):
        for name in sorted(files):
            path = relative(os.path.join(dirpath, name), root)
            if not engine_file(path) or path == OS_LAYER:
                continue
            with open(os.path.join(root, path)) as f:
                lines = f.read().splitlines()
            depth, layer_until, mutation_until, function, kept = 0, None, None, "?", []
            for n, line in enumerate(lines, 1):
                if layer_until is None and LAYER_STRUCTS.match(line):
                    layer_until = depth
                m = FN.match(line)
                if m:
                    function = m.group(3)
                code = line.split("//")[0]
                if layer_until is None:
                    kept.append((n, code, function, mutation_until is not None))
                if mutation_until is None and MUTATION_ONLY.match(code):
                    mutation_until = depth
                depth += code.count("{") - code.count("}")
                if layer_until is not None and depth <= layer_until and "}" in code:
                    layer_until = None
                if mutation_until is not None and depth <= mutation_until and "}" in code:
                    mutation_until = None
            yield path, kept


def static_scan(root):
    """The durable-step call sites [(file, line, function, can crash, can
    fail, mutation only)], the named kill points {name}, and the durable
    syscalls and I/O helper calls that nothing tells the power-loss model or
    the failure injection about [(file, line, function, call)]."""
    sites, points = [], set()
    sources = dict(engine_sources(root))
    uncovered = []
    for path, lines in sources.items():
        prefix = ""
        imports, aliases = {}, {}
        for _, code, function, _ in lines:
            m = POINT_PREFIX.search(code) if function == "crashPoint" else None
            if m:
                prefix = m.group(1)
            for m in IMPORT.finditer(code):
                imports[m.group(1)] = os.path.normpath(os.path.join(os.path.dirname(path), m.group(2)))
            for m in ALIAS.finditer(code):
                aliases[m.group(1)] = (m.group(2), m.group(3))

        def helper(module, name):
            # The file a helper call resolves to: `module.name`, or a local
            # alias `const name = module.name;`, or this file's own.
            if module is None and name in aliases:
                module, name = aliases[name]
            target = imports.get(module) if module else path
            return target if target in sources and name in HELPERS else None

        for i, (n, code, function, mutation_only) in enumerate(lines):
            if STEP_CALL.search(code) and function != "crashPoint" and not FN.match(code):
                sites.append((path, n, function, bool(CRASH_CALL.search(code)), bool(FAIL_CALL.search(code)), mutation_only))
            for m in POINT_CALL.finditer(code):
                kind, name = (m.group(1), m.group(2)) if m.group(1) else (m.group(3), m.group(4))
                points.add(prefix + name if kind == "crashPoint" else name + "<n>" if kind == "hitm" else name)
            if FN.match(code) or mutation_only:
                continue
            calls = [m.group(0).rstrip("(") for m in SYSCALL.finditer(code)]
            calls += [m.group(0).rstrip("(") for m in HELPER_CALL.finditer(code) if helper(m.group(1), m.group(2))]
            if not calls:
                continue
            before = [c for k, c, f, _ in lines[max(0, i - COVER_LINES):i + 1] if f == function]
            if not any(COVER_MARK.search(c) for c in before):
                uncovered.append((path, n, function, ", ".join(dict.fromkeys(calls))))
    return sites, points, uncovered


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
            # A named point's record has its stack: it counts at its call
            # site as a kill or a power loss.
            points[tag].add(kind)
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
        if engine and kind not in POINT_KINDS:
            innermost[engine[0][1:]] += 1
        kind = kind.removesuffix("-point")
        for i, (f, p, n) in enumerate(engine):
            line_kinds[(p, n)].add(kind)
            tags[(p, n)].add(tag)
            caller = clean(engine[i + 1][0]) if i + 1 < len(engine) else "(test)"
            caller_kinds[(p, n)][caller].add(kind)

    sites, static_points, uncovered = static_scan(root)
    # `hitm` points: `prefix<member>` in the table.
    for tag in list(points):
        name = re.sub(r"\d+$", "<n>", tag)
        if name != tag and name in static_points:
            points[name] |= points.pop(tag)
    site_keys = {(p, n) for p, n, *_ in sites}
    rows = []
    for path, line, function, can_crash, can_fail, mutation_only in sites:
        k = line_kinds.get((path, line), set())
        no_pl = sorted(c for c, kinds in caller_kinds.get((path, line), {}).items() if "kill" in kinds and "powerloss" not in kinds)
        rows.append((path, line, function, k, sorted(tags.get((path, line), ())), no_pl, can_crash, can_fail, mutation_only))

    def mark(row, kind):
        applies = row[6] if kind in ("kill", "powerloss") else row[7]
        if row[8] or not applies:
            return "n/a"
        return "yes" if kind in row[3] else "**no**"

    live = [r for r in rows if not r[8]]
    count = lambda kind, col: f"{sum(1 for r in live if r[col] and kind in r[3])} of {sum(1 for r in live if r[col])}"
    o = []
    o.append(f"Records: {len(records)} from {len({r[2] for r in records})} test executables.")
    o.append(f"Durable-step call sites in the engine: {len(rows)}, {len(rows) - len(live)} of them in a branch only a "
             f"test mutation takes. Of the others: reached by a kill {count('kill', 6)} that can crash; "
             f"by power loss {count('powerloss', 6)}; by ENOSPC {count('enospc', 7)} that can fail; "
             f"by EIO {count('eio', 7)}; by nothing: {sum(1 for r in live if not r[3])}.")
    o.append("")
    o.append("A site that can only crash (an event or a named point) has n/a for ENOSPC and EIO, one that can "
             "only fail (`fault.shouldFail`) has n/a for kill and power loss, and a site in a branch only a test "
             "mutation takes has n/a everywhere.")
    o.append("")
    o.append("| Call site | Function | Tags | Kill | Power loss | ENOSPC | EIO | Callers killed but never power-lost |")
    o.append("|---|---|---|---|---|---|---|---|")
    for r in rows:
        path, line, function, k, t, no_pl = r[:6]
        o.append(f"| `{path}:{line}` | `{function}` | {', '.join(t) or '-'}{' (mutation only)' if r[8] else ''} | "
                 f"{mark(r, 'kill')} | {mark(r, 'powerloss')} | {mark(r, 'enospc')} | {mark(r, 'eio')} | "
                 f"{', '.join(f'`{c}`' for c in no_pl) or '-'} |")
    o.append("")
    o.append("| Named kill point (CWAL_KILL, a test's point hook, or a kill at a pause) | Kill | Power loss |")
    o.append("|---|---|---|")
    for name in sorted(static_points | set(points)):
        yn = lambda ok: "yes" if ok else "**no**"
        o.append(f"| `{name}` | {yn('kill-point' in points[name])} | {yn('powerloss-point' in points[name])} |")
    o.append("")
    o.append(f"Durable syscalls ({', '.join(sorted(set(SYSCALL_NAMES)))}), their calls through the OS layer and calls of the I/O helpers "
             f"({', '.join(HELPERS)}) with no power-loss model or failure hook on their line or the {COVER_LINES} "
             "lines before (`raw_file`, `overlay`, a `Cell` step or a hooks-only branch). No sweep can drop, tear "
             "or fail these writes. A static list, per call; the reason column says why an entry needs no sweep.")
    o.append("")
    o.append("| Call | Function | Calls | Reason |")
    o.append("|---|---|---|---|")
    for path, line, function, calls in uncovered:
        o.append(f"| `{path}:{line}` | `{function}` | `{calls}` | {REASONS.get((path, function), '**none**')} |")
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
