#!/usr/bin/env python3
"""E1 refusal matrix (notes/zova-2.0-replication-design.md, section 7, E1).

Builds: v1.6.0 (b160), 89b6aa9 (b89) and the prototype (bproto), installed
under $OUT by setup.sh. A replication-enabled set is made by the prototype;
each build then tries every open path on a fresh copy, and every file in the
set's directory is hashed before and after.
"""
import hashlib, json, os, shutil, subprocess, sys

OUT = os.path.expanduser(os.environ.get("OUT", "~/.cache/zova-repl-proto-out"))
HERE = os.path.dirname(os.path.abspath(__file__))
WORK = os.path.join(OUT, "e1")
ZIG = os.environ.get("ZIG", "/home/atawirtz/tools/zig-x86_64-linux-0.17.0/zig")
BUILDS = ["b160", "b89", "bproto"]


def sh(args, **kw):
    return subprocess.run(args, capture_output=True, text=True, timeout=120, **kw)


def compile_driver(b):
    exe = os.path.join(WORK, f"e1-{b}")
    r = sh([ZIG, "cc", "-O1", "-I", f"{OUT}/{b}/include", os.path.join(HERE, "e1.c"),
            f"{OUT}/{b}/lib/libzova_c.a", "-lc", "-lm", "-o", exe])
    if r.returncode:
        sys.exit(f"compile {b}: {r.stderr}")
    return exe


def hashes(d):
    out = {}
    for n in sorted(os.listdir(d)):
        p = os.path.join(d, n)
        if os.path.isfile(p):
            out[n] = hashlib.sha256(open(p, "rb").read()).hexdigest()[:16]
    return out


def changed(a, b):
    names = sorted(set(a) | set(b))
    return [n + ("(new)" if n not in a else "(gone)" if n not in b else "") for n in names if a.get(n) != b.get(n)]


def run(exe, *args, stdin=None):
    r = sh([exe, *args])
    return (r.stdout + r.stderr).strip().replace("\n", " | ")[:300]


def make_state(drv, state, d):
    """Each cell's set is made in place by the prototype build (a copied set
    would still name the original member path and owner):
    clean   - closed cleanly; commit_protocol = cwal-2-repl in main's db file
    frames  - clean + a writer killed with frames in main's and the store's WAL
    walmeta - a cwal-2 set whose switch to cwal-2-repl is only in main's WAL
    held    - clean, then held open by a live prototype process (see main)
    """
    log = run(drv, "mkset", f"{d}/main.zova", f"{d}/vec.zova")
    log += " || " + run(drv, "dirtymeta", f"{d}/main.zova")
    if state != "walmeta":
        # Reopen and close cleanly so the value reaches main's db file.
        log += " || " + run(drv, "open", f"{d}/main.zova")
    if state == "frames":
        log += " || " + run(drv, "dirty", f"{d}/main.zova")
    return log


def cli(b):
    return f"{OUT}/{b}/bin/zova"


def cells(b, drv, d, dest):
    m, v = f"{d}/main.zova", f"{d}/vec.zova"
    z = cli(b)
    return [
        ("capi open", [drv, "open", m]),
        ("capi open_ro", [drv, "open_ro", m]),
        ("capi open_ext", [drv, "open_ext", m]),
        ("capi pool", [drv, "pool", m]),
        ("capi pool_ro", [drv, "pool_ro", m]),
        ("capi backup src", [drv, "backup", m, f"{dest}/b.zova"]),
        ("capi compact src", [drv, "compact", m, f"{dest}/c.zova"]),
        ("capi bind member", [drv, "bindinto", f"{dest}/other.zova", v]),
        ("capi member standalone", [drv, "open", v]),
        ("capi member standalone ro", [drv, "open_ro", v]),
        ("cli info", [z, "info", m]),
        ("cli check", [z, "check", m]),
        ("cli doctor", [z, "doctor", m]),
        ("cli tables", [z, "tables", m]),
        ("cli format", [z, "format", m]),
        ("cli salvage --dry-run", [z, "salvage", "--dry-run", m]),
        ("cli salvage", [z, "salvage", m, f"{dest}/s.zova"]),
        ("cli backup", [z, "backup", m, f"{dest}/cb.zova"]),
        ("cli compact", [z, "compact", m, f"{dest}/cc.zova"]),
        ("cli reclaim", [z, "reclaim", m]),
        ("cli migrate --dry-run", [z, "migrate", "--dry-run", m, f"{dest}/md.zova"]),
        ("cli migrate", [z, "migrate", m, f"{dest}/mg.zova"]),
        ("cli vector-store info", [z, "vector-store", "info", m]),
        ("cli member info", [z, "info", v]),
        ("cli member check", [z, "check", v]),
        ("cli member doctor", [z, "doctor", v]),
    ]


def main():
    os.makedirs(WORK, exist_ok=True)
    drivers = {b: compile_driver(b) for b in BUILDS}
    results = {"cells": []}
    for state in ["clean", "frames", "walmeta", "held"]:
        for b in BUILDS:
            for name, argv in cells(b, drivers[b], "@D", "@X"):
                d = os.path.join(WORK, "run", state, b, name.replace(" ", "_"))
                shutil.rmtree(d, ignore_errors=True)
                sd = os.path.join(d, "set")
                os.makedirs(sd)
                setup = make_state(drivers["bproto"], state, sd)
                dest = os.path.join(d, "dest")
                os.makedirs(dest)
                argv = [a.replace("@D", sd).replace("@X", dest) for a in argv]
                holder = None
                if state == "held":
                    holder = subprocess.Popen([drivers["bproto"], "hold", f"{sd}/main.zova"],
                                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
                    line = ""
                    while "ready" not in line:
                        line = holder.stdout.readline()
                        if not line:
                            break
                before = hashes(sd)
                try:
                    out = run(*argv)
                except subprocess.TimeoutExpired:
                    out = "TIMEOUT"
                after = hashes(sd)
                if holder:
                    holder.stdin.close()
                    holder.wait(timeout=30)
                cell = {"setup": setup, "state": state, "build": b, "path": name, "out": out, "changed": changed(before, after),
                        "dest": sorted(os.listdir(dest))}
                results["cells"].append(cell)
                print(f"{state:8} {b:6} {name:28} changed={','.join(cell['changed']) or '-':30} {out[:150]}", flush=True)
    json.dump(results, open(os.path.join(WORK, "e1.json"), "w"), indent=1)


if __name__ == "__main__":
    main()
