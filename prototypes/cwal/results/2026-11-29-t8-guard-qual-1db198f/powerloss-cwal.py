#!/usr/bin/env python3
"""The cwal half of torture.py's `powerloss` suite, unchanged: power loss at
every writer event (3 seeds), then power loss during recovery (cap 20).
Run because the full suite's 1200 s timeout stopped it during recovery,
after its plain control had already completed (torture-powerloss-ioerr.out).
Usage, from prototypes/cwal: CWAL_BIN=... python3 <this> <work dir>"""
import os
import sys
from collections import Counter

sys.path.insert(0, os.getcwd())
import torture as t

work = sys.argv[1]
t.rmset(work, ignore_errors=True)
os.makedirs(work)
tpl = os.path.join(work, "tpl")
os.makedirs(tpl)
t.run(["seed", tpl])
pl = (1, 2, 3)
print(f"== power loss at every writer event, {len(pl)} seeds (cwal only)", flush=True)
n, total, fails, recoveries, snaps = t.crash_matrix(work, tpl, "cwal", 8, pl)
print(f"cwal: events={n} runs={total} failures={len(fails)} recoveries={dict(recoveries)}")
for r, cnt in Counter(t.reason(e) for _, _, e in fails).most_common(5):
    print(f"    {cnt:5d}  {r}")
print("== power loss during recovery", flush=True)
n2, total2, rfails = t.recovery_crash(work, snaps, 8, pl, cap=20)
print(f"cwal: torn states={n2} runs={total2} failures={len(rfails)}")
for f in rfails[:5]:
    print("    ", f)
ok = not fails and not rfails
print("RESULT", "PASS" if ok else "FAIL")
sys.exit(0 if ok else 1)
