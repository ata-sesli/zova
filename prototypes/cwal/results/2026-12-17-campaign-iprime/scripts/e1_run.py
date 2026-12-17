#!/usr/bin/env python3
"""E1 (disk cost): plain WAL, rollback journal and CWAL on btrfs, mixed scenario.

Repeats results/2026-12-06-journal-baseline-8825083 (8f28261) with 60 s
runs, 3 x 5 s calibration runs per mode, 5 timed repetitions per mode in
rotated order, and one strace run per mode (never timed). Each run's wrun
arguments are those workload.py builds (scenario mixed, 8 readers x 50
reads/s, --ckpt-every 100, --autocheckpoint 0). Unlike workload.py, this
driver brackets each wrun with /proc/diskstats snapshots (after copying the
set and `sync -f`, so the copy is not counted) and keeps every log.

usage: e1_run.py --bin BIN --sets DIR --out DIR
"""
import argparse, os, re, shutil, statistics, subprocess, sys, time

SEED = ["--docs", "2000", "--object-kib", "16", "--big", "4", "--big-mib", "16"]
MODES = ["plain", "journal", "cwal"]
ROT = [MODES[i:] + MODES[:i] for i in range(3)]


def kv(line):
    return dict(re.findall(r"(\w+)=(\S+)", line))


def diskstats(dev):
    for line in open("/proc/diskstats"):
        f = line.split()
        if f[2] == dev:
            return {"sectors_written": int(f[9]), "writes": int(f[7]), "flushes": int(f[18]) if len(f) > 18 else -1, "raw": line.strip()}
    raise SystemExit(f"no {dev} in /proc/diskstats")


def log(msg):
    print(time.strftime("%H:%M:%S"), msg, flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", required=True)
    ap.add_argument("--sets", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--dev", default="sda")
    ap.add_argument("--reps", type=int, default=5)
    ap.add_argument("--duration", type=float, default=60)
    ap.add_argument("--calib-runs", type=int, default=3)
    ap.add_argument("--calib-s", type=float, default=5)
    ap.add_argument("--rate", type=float, help="skip calibration")
    a = ap.parse_args()
    BIN = os.path.abspath(a.bin)
    sets, out = os.path.abspath(a.sets), os.path.abspath(a.out)
    os.makedirs(sets, exist_ok=True)
    os.makedirs(out, exist_ok=True)
    for j in ("wal", "delete"):
        d = os.path.join(sets, "seed-" + j)
        if not os.path.exists(os.path.join(d, "main.db")):
            shutil.rmtree(d, ignore_errors=True)
            os.makedirs(d)
            r = subprocess.run([BIN, "wseed", d, "--journal", j, *SEED], capture_output=True, text=True, check=True)
            log(f"seed {j}: {r.stdout.strip()}")

    def fresh(mode):
        src = os.path.join(sets, "seed-" + ("delete" if mode == "journal" else "wal"))
        dst = os.path.join(sets, f"run-{mode}")
        shutil.rmtree(dst, ignore_errors=True)
        shutil.copytree(src, dst)
        subprocess.run(["sync", "-f", dst], check=True)
        time.sleep(2)
        return dst

    def wrun(mode, rate, dur, name, report=5, trace=False):
        d = fresh(mode)
        args = [BIN, "wrun", d, "--mode", mode, "--scenario", "mixed", "--rate", str(rate), "--readers", "8",
                "--read-rate", "50", "--duration-s", str(dur), "--report-s", str(report), "--ckpt-every", "100",
                "--autocheckpoint", "0", "--long-readers", "0", "--hold-ms", "1000", "--gap-ms", "0"]
        cmd = args
        if trace:
            cmd = ["strace", "-f", "-y", "-qq", "-e", "trace=fsync,fdatasync,sync_file_range", "-o", os.path.join(out, name + ".strace"), *args]
        env = dict(os.environ, CWAL_WARMUP_S=str(dur * 2 / 3))
        env.pop("LD_PRELOAD", None)
        d0 = diskstats(a.dev)
        t0 = time.time()
        p = subprocess.run(cmd, capture_output=True, text=True, env=env)
        wall = time.time() - t0
        subprocess.run(["sync", "-f", d], check=True)
        d1 = diskstats(a.dev)
        with open(os.path.join(out, name + ".out"), "w") as f:
            f.write("# " + " ".join(cmd) + f"\n# CWAL_WARMUP_S={env['CWAL_WARMUP_S']}\n")
            f.write(p.stdout)
            if p.stderr:
                f.write("# stderr\n" + p.stderr)
            f.write(f"# rc={p.returncode} wall_s={wall:.1f}\n")
        with open(os.path.join(out, name + ".diskstats"), "w") as f:
            f.write(f"before {d0['raw']}\nafter {d1['raw']}\n")
            f.write(f"sectors_written_delta={d1['sectors_written'] - d0['sectors_written']} mb={(d1['sectors_written'] - d0['sectors_written']) * 512 / 1048576:.1f} writes_delta={d1['writes'] - d0['writes']} flushes_delta={d1['flushes'] - d0['flushes']}\n")
        ck = subprocess.run([BIN, "wcheck", d, "--mode", mode], capture_output=True, text=True)
        with open(os.path.join(out, name + ".check"), "w") as f:
            f.write(ck.stdout + ck.stderr + f"# rc={ck.returncode}\n")
        shutil.rmtree(d)
        res = {}
        for line in p.stdout.splitlines():
            if line.split(" ", 1)[0] in ("summary", "resources", "health", "wait", "steady", "phase", "tail"):
                res[line.split(" ", 1)[0]] = kv(line)
        check = (ck.stdout.strip().splitlines() or ["?"])[-1]
        s = res.get("summary", {})
        log(f"{name}: rc={p.returncode} write_ops_s={s.get('write_ops_s')} write_p99_us={s.get('write_p99_us')} read_p99_us={s.get('read_p99_us')} "
            f"disk_mb={(d1['sectors_written'] - d0['sectors_written']) * 512 / 1048576:.1f} check={check[:40]}")
        if p.returncode != 0:
            log(f"FAIL {name}: wrun rc={p.returncode}: {p.stderr[-300:]}")
        return res

    rate = a.rate
    if rate is None:
        maxes = {m: [] for m in MODES}
        for i in range(a.calib_runs):
            for m in ROT[i % 3]:
                r = wrun(m, 0, a.calib_s, f"E1-calib-{m}-{i + 1}", report=0)
                maxes[m].append(float(r["summary"]["write_ops_s"]))
        for m in MODES:
            log(f"calibrate {m}: runs {maxes[m]} median {statistics.median(maxes[m]):.2f}")
        slowest = min(MODES, key=lambda m: statistics.median(maxes[m]))
        rate = round(0.5 * statistics.median(maxes[slowest]), 2)
        log(f"rate = 0.5 x median max of slowest mode ({slowest}) = {rate}")
        with open(os.path.join(out, "E1-calibration.txt"), "w") as f:
            for m in MODES:
                f.write(f"{m} {' '.join(f'{x:.2f}' for x in maxes[m])} median={statistics.median(maxes[m]):.2f}\n")
            f.write(f"slowest={slowest} rate={rate}\n")
    for rep in range(1, a.reps + 1):
        order = ROT[(rep - 1) % 3]
        log(f"== rep {rep}/{a.reps} order {','.join(order)} rate {rate}")
        for m in order:
            wrun(m, rate, a.duration, f"E1-{m}-{rep}")
    log("== traced runs (not timed)")
    for m in MODES:
        wrun(m, rate, a.duration, f"E1-{m}-strace", trace=True)
    log("E1 DONE")


if __name__ == "__main__":
    main()
