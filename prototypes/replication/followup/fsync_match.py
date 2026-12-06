"""Follow-up D: per run, the slow commits (run-*.spikes) next to the slow
fsync calls (run-*.strace, -T durations, >= 20 ms), by count and size. The
two use different clocks, so they are compared by duration, not aligned in
time. usage: fsync_match.py <dir>"""
import sys, glob, os, re
d = sys.argv[1]
for sp in sorted(glob.glob(os.path.join(d, "run-*.spikes"))):
    name = os.path.basename(sp)[:-7]
    lats = [int(m.group(1)) / 1000 for m in (re.search(r"lat_us=(\d+)", l) for l in open(sp)) if m]
    fs = []
    st = sp[:-7] + ".strace"
    for l in open(st):
        m = re.search(r"<(\d+\.\d+)>$", l.strip())
        if m and ("fsync" in l or "fdatasync" in l): fs.append(float(m.group(1)) * 1000)
    slow = sorted((x for x in fs if x >= 20), reverse=True)
    print(f"{name}: fsyncs={len(fs)} slow_fsyncs>=20ms={len(slow)} max_fsync_ms={max(fs) if fs else 0:.1f} | slow_commits={len(lats)} max_commit_ms={max(lats) if lats else 0:.1f}")
    print(f"   slowest fsyncs ms: {[round(x,1) for x in slow[:8]]}")
    print(f"   slowest commits ms: {[round(x,1) for x in sorted(lats, reverse=True)[:8]]}")
