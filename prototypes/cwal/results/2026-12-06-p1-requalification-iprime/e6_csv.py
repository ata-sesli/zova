#!/usr/bin/env python3
"""E6: summarize torture logs as CSV
(build,section,files,mode,kind,events,torn_states,runs,failures,rollbacks).

`section` is the log's "== ..." heading; `kind` is the line's label after
the file count (cwal, plain, cwal recovery crash, ...). A line counts when
it has runs=, trials=, chains= or check=/check_failures=. Fields a line does
not report are empty. `failures` is failures=, check_failures=, or 1 for a
line with check= other than ok. Lines of `pass`/`FAIL` cases (enforcement,
delay points, ownership) are counted per heading as runs (cases) and
failures (FAIL lines).

usage: e6_csv.py BUILD LOG:MODE [LOG:MODE ...]
"""
import re
import sys

print("build,section,files,mode,kind,events,torn_states,runs,failures,rollbacks")
build = sys.argv[1]
for spec in sys.argv[2:]:
    path, mode = spec.rsplit(":", 1)
    section = ""
    cases = {}
    for line in open(path):
        line = line.rstrip("\n")
        if line.lstrip().startswith("["):
            continue
        if line.startswith("== "):
            section = line[3:].strip()
            continue
        m = re.match(r"^(pass|FAIL) ", line)
        if m:
            c = cases.setdefault(section, [0, 0])
            c[0] += 1
            c[1] += m.group(1) == "FAIL"
            continue
        if not re.search(r"\b(runs|trials|chains|check|check_failures)=", line):
            continue
        fm = re.match(r"^\s*(\d+) files?\s+(.*?):", line)
        files, kind = (fm.group(1), fm.group(2)) if fm else ("", (line.split(":")[0].strip() if ":" in line else ""))
        kv = dict(re.findall(r"\b(events|runs|failures|check_failures|trials|chains)=(\d+)", line))
        torn = re.search(r"torn states=(\d+)", line)
        rb = re.search(r"'rollback': (\d+)", line)
        chk = re.search(r"\bcheck=(\S+)", line)
        fail = kv.get("failures", kv.get("check_failures", ""))
        if fail == "" and chk:
            fail = "0" if chk.group(1) == "ok" else "1"
        runs = kv.get("runs", kv.get("trials", kv.get("chains", "1" if chk else "")))
        row = [build, section, files, mode, kind, kv.get("events", ""), torn.group(1) if torn else "", runs, fail, rb.group(1) if rb else ""]
        print(",".join('"' + str(x).replace('"', "'") + '"' for x in row))
    for sec, (n, f) in cases.items():
        print(",".join('"' + str(x) + '"' for x in [build, sec, "", mode, "cases", "", "", n, f, ""]))
