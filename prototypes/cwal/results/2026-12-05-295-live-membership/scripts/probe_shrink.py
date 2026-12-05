"""#295 model, scenario `shrink` under fix B: count the transitions in
which W2 commits over main alone without a window (#294's skip), and in
what state R is then. Run from the repository root:
    python3 prototypes/cwal/results/2026-12-05-295-live-membership/scripts/probe_shrink.py
"""
import sys, collections
sys.argv = ["model.py"]
sys.path.insert(0, "prototypes/cwal")
src = open("prototypes/cwal/model.py").read().replace("\nmain()\n", "\n")
g = {"__name__": "probe"}
exec(compile(src, "model.py", "exec"), g)
M = g["Membership"](set(), "shrink", "B")
start = M.init(); seen = {start}; q = collections.deque([start])
hits = collections.Counter()
while q:
    s = q.popleft()
    for a, t, bad in M.next(s):
        if t is None: continue
        if a == "W2 commits on [0]" and M.present(s) == {0}:
            windowless = t.page[2] is None
            hits[("windowless" if windowless else "window",
                  "R in a read" if s.r[0] is not None else "R idle",
                  "R att has f1" if 1 in s.r[2] else "R att main only",
                  "R cut covers f1 frames" if s.r[0] is not None and s.r[0][1] > 0 else "")] += 1
        if t not in seen: seen.add(t); q.append(t)
for k, v in sorted(hits.items()): print(v, k)
