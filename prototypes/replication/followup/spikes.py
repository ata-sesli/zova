"""Follow-up D: match each slow commit (run-*.spikes) with the engine events
(run-*.trace) inside it, and summarize what the slow commits spent time on.
usage: spikes.py <work dir>"""
import sys, glob, os, re, collections
work = sys.argv[1]
kinds = collections.Counter()
rows = []
for sp in sorted(glob.glob(os.path.join(work, "run-*.spikes"))):
    name = os.path.basename(sp)[:-7]
    spikes = []
    for l in open(sp):
        m = re.match(r"spike commit=(\d+) end_us=(\d+) lat_us=(\d+)", l)
        if m: spikes.append(tuple(map(int, m.groups())))
    tr = sp[:-7] + ".trace"
    events = []
    if os.path.exists(tr):
        for l in open(tr):
            p = l.split(" ", 2)
            if len(p) == 3 and p[0].isdigit(): events.append((int(p[0]), p[2].strip()))
    for c, end, lat in spikes:
        start = end - lat
        inside = [e for t, e in events if start <= t <= end]
        copy_us = sum(int(re.search(r"us=(\d+)", e).group(1)) for e in inside if e.startswith("copylive"))
        ck_us = sum(int(re.search(r"us=(\d+)", e).group(1)) for e in inside if e.startswith("ckpt"))
        refused = sum(1 for e in inside if e.startswith("gate") and e.endswith("false"))
        k = ("disabled" if "disabled" in name else
             "copylive" if copy_us > lat * 0.5 else
             "ckpt" if ck_us > lat * 0.5 else
             "gate-refusal" if refused else
             "no engine event" if not inside else "other")
        kinds[k] += 1
        rows.append(f"{name} commit={c} lat_ms={lat/1000:.1f} copylive_ms={copy_us/1000:.1f} ckpt_ms={ck_us/1000:.1f} gate_refusals={refused} events={len(inside)} -> {k}")
for r in rows: print(r)
print("classified:", dict(kinds))
