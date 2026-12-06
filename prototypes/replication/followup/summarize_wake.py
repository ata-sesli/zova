"""Medians per (pass, shape, variant) of run_wake.sh results, relative to
`base` for the full-rate pass. usage: summarize_wake.py <results.txt>"""
import sys, re, statistics as st, collections
rows = collections.defaultdict(list)
for l in open(sys.argv[1]):
    d = dict(re.findall(r"(\w+)=([^\s]+)", l))
    rows[(d["pass"], d["shape"], d["variant"])].append(d)
def med(rs, k):
    v = [float(r[k]) for r in rs if k in r]
    return st.median(v) if v else None
order = ["base", "disabled", "enabled", "enabled-nohook", "v4-poll-1ms", "v4-poll-10ms", "v5-wake-0", "v5-wake-10ms", "v5-wake-50ms", "v6-wake-0", "v6-wake-10ms", "v6-wake-50ms"]
for pas in ["full", "gap20ms"]:
    for shape in ["single-main", "cross-2"]:
        keys = [k for k in order if (pas, shape, k) in rows]
        if not keys: continue
        print(f"== pass={pas} shape={shape}")
        b = rows.get((pas, shape, "base"))
        bc, bp50, bp99 = (med(b, "commits_per_s"), med(b, "commit_p50_us"), med(b, "commit_p99_us")) if b else (None,) * 3
        for k in keys:
            rs = rows[(pas, shape, k)]
            c, p50, p99 = med(rs, "commits_per_s"), med(rs, "commit_p50_us"), med(rs, "commit_p99_us")
            rel = lambda x, y: f" ({100*x/y:.0f}%)" if y and x is not None and k != "base" else ""
            extra = ""
            if any("cuts" in r for r in rs):
                extra = f" cuts={med(rs,'cuts'):.0f} env_lat_p50_ms={med(rs,'lat_p50_us')/1000:.1f} env_lat_p99_ms={med(rs,'lat_p99_us')/1000:.1f} producer_cpu_s={med(rs,'cpu_us')/1e6:.2f} writer_wakes={med(rs,'writer_wakes'):.0f} idle={med(rs,'idle'):.0f}"
            print(f"  {k:15s} n={len(rs)} commits/s={c:.1f}{rel(c,bc)} p50_us={p50:.0f}{rel(p50,bp50)} p99_us={p99:.0f}{rel(p99,bp99)} writer_cpu_s={med(rs,'cpu_writer_s') or 0:.2f}{extra}")
