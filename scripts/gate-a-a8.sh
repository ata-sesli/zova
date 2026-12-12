#!/usr/bin/env bash
# Gate A row A8 (#369): replication-disabled CWAL sets against the
# pre-replication baseline, with bench/commit_modes.zig and #388's method
# (stores=2, shapes single-main and cross-2, interleaved runs).
#
#   scripts/gate-a-a8.sh BASE_BIN CAND_BIN WORK_DIR OUT_DIR
#
# BASE_BIN and CAND_BIN are zova_commit_modes_benchmark binaries built
# ReleaseFast from the baseline and the candidate. Environment: REPS (default
# 10), SECONDS_PER_POINT (default 3). Prints medians, candidate as a
# percentage of base. Not a pass/fail gate: the maintainer reads the result.
set -euo pipefail
base="${1:?usage: gate-a-a8.sh BASE_BIN CAND_BIN WORK_DIR OUT_DIR}"
cand="${2:?}"; work="${3:?}"; out="${4:?}"
reps="${REPS:-10}"; seconds="${SECONDS_PER_POINT:-3}"
mkdir -p "$work" "$out"
results="$out/a8-results.txt"; : > "$results"
shapes="single-main cross-2"
total=$((reps * 2 * 2)); n=0; started=$(date +%s)
for variant in base cand; do
    bin=$base; [ "$variant" = cand ] && bin=$cand
    rm -rf "$work/template-$variant"; mkdir -p "$work/template-$variant"
    "$bin" prepare "$work/template-$variant" protocol=cwal stores=2 >&2
done
for rep in $(seq 1 "$reps"); do
    if [ $((rep % 2)) -eq 1 ]; then order="base cand"; else order="cand base"; fi
    for shape in $shapes; do
        for variant in $order; do
            bin=$base; [ "$variant" = cand ] && bin=$cand
            dir="$(mktemp -d "$work/point.XXXXXX")"
            cp -R "$work/template-$variant/." "$dir/"
            if line="$("$bin" point "$dir" protocol=cwal stores=2 shape="$shape" seconds="$seconds" 2>"$dir.err")"; then
                echo "variant=$variant rep=$rep $line" >> "$results"
            else
                echo "variant=$variant rep=$rep shape=$shape FAILED: $(tail -1 "$dir.err")" | tee -a "$results" >&2
            fi
            rm -rf "$dir" "$dir.err"
            n=$((n + 1)); e=$(( $(date +%s) - started ))
            printf '[%d/%d %dm%02ds] rep %d %s %s\n' "$n" "$total" $((e / 60)) $((e % 60)) "$rep" "$variant" "$shape"
        done
    done
done
python3 -I - "$results" <<'PY' | tee "$out/a8-summary.md"
import statistics, sys
rows = {}
for line in open(sys.argv[1]):
    if "FAILED" in line:
        continue
    kv = dict(p.split("=", 1) for p in line.split() if "=" in p)
    rate = kv.get("commits_per_s") or kv.get("wall_commits_per_s")
    rows.setdefault((kv["shape"], kv["variant"]), []).append(
        (float(rate), float(kv["commit_p50_us"]), float(kv["commit_p99_us"])))
print("| Shape | Reps | commits/s | p50 | p99 |")
print("|---|---|---|---|---|")
for shape in ("single-main", "cross-2"):
    b, c = rows.get((shape, "base"), []), rows.get((shape, "cand"), [])
    if not b or not c:
        print(f"| {shape} | missing | | | |")
        continue
    pct = [100 * statistics.median(x[i] for x in c) / statistics.median(x[i] for x in b) for i in range(3)]
    print(f"| {shape} | {min(len(b), len(c))} | {pct[0]:.0f}% | {pct[1]:.0f}% | {pct[2]:.0f}% |")
PY
