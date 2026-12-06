#!/usr/bin/env python3
"""E0(d): compare two binaries function by function.

Disassembles each binary (objdump -d, no raw bytes), splits it into
functions by symbol, and normalizes addresses (hex numbers, symbol offsets
in <...>) so that code moved to other addresses compares equal. Prints the
functions only in A, only in B, and those whose normalized bodies differ.
Zig adds numeric suffixes to generic instances (name__func_NNN,
name__NNN) and numbers to anonymous constants (__anon_NNN); those are stripped, and functions sharing a stripped name are
compared as a multiset of bodies.

usage: e0d_compare.py A B
"""
import re
import subprocess
import sys


def funcs(path):
    out = subprocess.run(["objdump", "-d", "--no-show-raw-insn", "-M", "intel", path], capture_output=True, text=True, check=True).stdout
    res, name, body = {}, None, []
    strip = lambda n: re.sub(r"__anon_\d+", "__anon", re.sub(r"__(func_)?\d+", "", n))
    for line in out.splitlines():
        m = re.match(r"^[0-9a-f]+ <(.+)>:$", line)
        if m:
            if name:
                res.setdefault(name, []).append(tuple(body))
            name, body = strip(m.group(1)), []
            continue
        if name and "\t" in line:
            ins = line.split("\t", 1)[1]
            ins = re.sub(r"<([^>+]+)(\+0x[0-9a-f]+)?>", lambda mm: "<" + strip(mm.group(1)) + ">", ins)
            ins = re.sub(r"0x[0-9a-f]+", "N", ins)
            ins = re.sub(r"\b[0-9a-f]{5,}\b", "N", ins)
            body.append(ins)
    if name:
        res.setdefault(name, []).append(tuple(body))
    return {k: sorted(v) for k, v in res.items()}


a, b = funcs(sys.argv[1]), funcs(sys.argv[2])
only_a = sorted(set(a) - set(b))
only_b = sorted(set(b) - set(a))
diff = sorted(n for n in set(a) & set(b) if a[n] != b[n])
print(f"functions: A={len(a)} B={len(b)} common={len(set(a) & set(b))}")
print(f"only in A ({len(only_a)}): {only_a}")
print(f"only in B ({len(only_b)}): {only_b}")
print(f"different bodies ({len(diff)}):")
for n in diff:
    print(f"  {n}: {sum(map(len, a[n]))} vs {sum(map(len, b[n]))} instructions in {len(a[n])} vs {len(b[n])} instances")
