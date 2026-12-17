#!/usr/bin/env python3
"""R5: sync and open syscall counts for the ported #303 benchmark, from
separate traced runs (request section 3.3); timed runs are never traced.

1. syncs: every commit point of the matrix (stores 0, 1, 3), each protocol,
   once, under `strace -f -y -e trace=fsync,fdatasync,sync_file_range`.
   One row per (point, protocol, syscall, file class) with the count and
   the count per commit (commits from the benchmark's own output line;
   warmup commits and the final checkpoint and opens are included in the
   count, so per-commit values are approximate upper bounds).
2. opens: 21 writer opens and 21 read-only opens (`open` command,
   ZOVA_OPEN=writer|reader) of a prepared set, each half under
   `strace -f -c`. Per-open values are totals over 21 and include process
   start-up.

usage: r5_traced.py BIN FS=WORKDIR... > OUT.csv   (progress on stderr)
"""
import csv, os, re, shutil, subprocess, sys, tempfile, time

bin_, specs = sys.argv[1], sys.argv[2:]
SHAPES = {0: ["single-main", "batch-1"], 1: ["single-main", "single-store", "cross-2", "batch-2"],
          3: ["single-main", "single-store", "cross-2", "cross-4", "batch-4"]}
w = csv.writer(sys.stdout, lineterminator="\n")
w.writerow(["fs", "kind", "protocol", "stores", "shape", "syscall", "file", "count", "commits", "per_commit_or_open"])


def file_class(path):
    b = os.path.basename(path)
    if re.fullmatch(r"main\.zova(-wal|-journal|-shm)?", b) or re.fullmatch(r"s\d+\.zova(-wal|-journal|-shm)?", b):
        return b
    if "-cwal-" in b:
        return "cwal sidecar " + b.split("-cwal-", 1)[1]
    if os.path.isdir(path) or b == "":
        return "directory"
    return "other " + b


def template(work, protocol, stores):
    d = os.path.join(work, f"r5t-template-{protocol}-{stores}")
    if not os.path.exists(os.path.join(d, "main.zova")):
        shutil.rmtree(d, ignore_errors=True)
        os.makedirs(d)
        subprocess.run([bin_, "prepare", d, f"protocol={protocol}", f"stores={stores}"], check=True)
    return d


def copy(work, tpl):
    d = tempfile.mkdtemp(dir=work, prefix="r5t.")
    subprocess.run(["cp", "-R", "--reflink=auto", tpl + "/.", d + "/"], check=True)
    return d


total = len(specs) * (sum(len(v) for v in SHAPES.values()) * 2 + len(SHAPES) * 2 * 2)
done, t0 = 0, time.time()


def progress(what):
    global done
    done += 1
    print(f"[{done}/{total} {int(time.time() - t0)}s] {what}", file=sys.stderr, flush=True)


for spec in specs:
    fs, work = spec.split("=", 1)
    for stores, shapes in SHAPES.items():
        for protocol in ("cwal", "plain"):
            tpl = template(work, protocol, stores)
            for shape in shapes:
                d = copy(work, tpl)
                trace = d + ".strace"
                r = subprocess.run(["strace", "-f", "-y", "-qq", "-e", "trace=fsync,fdatasync,sync_file_range", "-o", trace,
                                    bin_, "point", d, f"protocol={protocol}", f"stores={stores}", f"shape={shape}", "seconds=3"],
                                   capture_output=True, text=True)
                m = re.search(r"commits=(\d+)", r.stdout)
                commits = int(m.group(1)) if m else 0
                counts = {}
                for line in open(trace):
                    m = re.search(r"\b(fsync|fdatasync|sync_file_range)\((\d+)<([^>]*)>", line)
                    if m and "resumed" not in line:
                        k = (m.group(1), file_class(m.group(3)))
                        counts[k] = counts.get(k, 0) + 1
                if r.returncode != 0 or not commits:
                    w.writerow([fs, "syncs", protocol, stores, shape, "FAILED", r.stderr.strip()[-80:], "", commits, ""])
                for (sc, fc), n in sorted(counts.items()):
                    w.writerow([fs, "syncs", protocol, stores, shape, sc, fc, n, commits, f"{n / commits:.3f}" if commits else ""])
                shutil.rmtree(d, ignore_errors=True)
                os.remove(trace)
                progress(f"{fs} syncs {protocol} stores={stores} {shape} commits={commits}")
            for half in ("writer", "reader"):
                d = copy(work, tpl)
                summary = d + ".strace-c"
                r = subprocess.run(["strace", "-f", "-c", "-o", summary, bin_, "open", d],
                                   capture_output=True, text=True, env=dict(os.environ, ZOVA_OPEN=half))
                if r.returncode != 0:
                    w.writerow([fs, "open-" + half, protocol, stores, "", "FAILED", r.stderr.strip()[-80:], "", "", ""])
                for line in open(summary):
                    f = line.split()
                    if len(f) >= 5 and f[-1] not in ("syscall", "total") and f[0][0].isdigit():
                        calls = int(f[3])
                        w.writerow([fs, "open-" + half, protocol, stores, "", f[-1], "", calls, 21, f"{calls / 21:.1f}"])
                shutil.rmtree(d, ignore_errors=True)
                os.remove(summary)
                progress(f"{fs} open-{half} {protocol} stores={stores}")
            shutil.rmtree(tpl, ignore_errors=True)
