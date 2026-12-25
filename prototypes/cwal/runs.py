"""What t1_native.py, t6_run.py and win_run.py share: run one step of the
harness, keep its log and its result."""
import os
import re
import shutil
import signal
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))

# The result lines of each torture.py section on CWAL, from the start of the
# line. A group is the number of runs the line reports; a line without one is
# one run.
MATRIX = r"\d+ files cwal(?: powerloss)?: events=\d+ runs=(\d+)"
RESULTS = {
    "crash": r"cwal: events=\d+ runs=(\d+)",
    "recovery": r"cwal: torn states=\d+ runs=(\d+)",
    "powerloss": r"cwal: (?:events|torn states)=\d+ runs=(\d+)",
    "readers": r"cwal ckpt=\w+: ",
    "survivors": r"cwal: trials=(\d+)",
    "ckptrace": r"(?:pair|\d+ files) cwal: ",
    "ckptreset": r" +(?:pair|\d+ files) crash at ",
    "closeckpt": r"(?:pair|\d+ files) cwal: runs=(\d+)",
    "nfiles": MATRIX,
    "nrestart": r"\d+ files: chains=(\d+)",
    "ndangle": r"\d+ files: syncs=\d+ runs=(\d+)",
    "nreaders": r"\d+ files cwal ckpt=\w+: ",
    "nsem": r"\d+ files cwal seed=",
    "nsemcrash": MATRIX,
    "scale": r"\d+ files cwal ckpt=\w+ readers=",
    "writers": r"\d+ files \d+x\d+ seed=",
    "longsnap": r"\d+ files cwal ckpt=\w+: held_reads=",
    "ckptpoints": r"\d+ files [\w-]+: writers=",
    "ckptkill": r"\d+ files [\w-]+#\d+ ",
    "ioerr": r"\d+ files cwal .*: runs=(\d+)",
    "solosync": r"\d+ files a@.*: runs=(\d+)",
    "ioerrreaders": r"\d+ files .* at=\d+: writer_exit=",
    "permissions": r"\d+ files .* read-only: writer_exit=",
    "allevents": r"\d+ files cwal (?:crash|powerloss): events=\d+ runs=(\d+)",
    "recchain": r"\d+ files \w+ recovery chains .*: runs=(\d+)",
    "readerkill": r"\d+ files seed=",
    "delaypoints": r"(?:pass|FAIL) ",
    "ownership": r"(?:pass|FAIL) ",
    "enforce": r"(?:pass|FAIL) ",
    "bind": r"bind \d+ files (?:kill at|power loss: .*runs=(\d+))",
    "unbind": r"unbind \d+ files (?:kill at|power loss: .*runs=(\d+))",
    "split": r"split \d+ files (?:kill at|power loss: .*runs=(\d+))",
    "dirsync": r"darwin.* power loss: .*runs=(\d+)",
    "churn": r"churn \d+ files seed ",
}


def count_runs(section, text, files=None):
    """The runs `section` reports in torture.py's output `text`, only those
    on `files` files when given."""
    n = 0
    for line in text.splitlines():
        m = re.match(RESULTS[section], line)
        if m and (files is None or re.match(rf"{files} files\b", line)):
            n += int(m.group(1)) if m.groups() and m.group(1) else 1
    return n


class Runs:
    """The steps of one run. `opts` are torture.py's options for every step;
    `timeout` bounds each step, in seconds."""

    def __init__(self, logs, work, opts, timeout):
        self.logs, self.work, self.opts, self.timeout = os.path.abspath(logs), os.path.abspath(work), opts, timeout
        self.failed = False
        self.runs = 0
        os.makedirs(self.logs, exist_ok=True)

    def python(self, log, args, env=None):
        """Run a Python program of this directory; returns (exit code or
        'timeout', log text, seconds)."""
        t = time.time()
        path = os.path.join(self.logs, log)
        with open(path, "w") as f:
            p = subprocess.Popen([sys.executable, "-u", *args], cwd=HERE, env=dict(os.environ, **(env or {})),
                                 stdout=f, stderr=subprocess.STDOUT, start_new_session=os.name != "nt")
            try:
                rc = p.wait(self.timeout)
            except subprocess.TimeoutExpired:
                rc = "timeout"
            finally:
                if p.poll() is None:
                    kill_tree(p)
        with open(path, errors="replace") as f:
            return rc, f.read(), round(time.time() - t)

    def torture(self, log, sections, env=None):
        rc, text, seconds = self.python(log, ["torture.py", "--work", self.work, *self.opts, "--only", *sections], env)
        shutil.rmtree(self.work, ignore_errors=True)
        return rc, text, seconds

    def step(self, log, sections, expect="pass", env=None, show="failures=", files=(), tries=1):
        """Run sections of torture.py; `expect` is pass or fail (a mutation
        that must be detected). A step expected to pass fails when a section
        reports no runs, in all or on one of the counts in `files`. A mutation
        that needs a race runs up to `tries` times, until it is caught."""
        say(f"== {log}: torture.py --only {' '.join(sections)} (expect {expect})")
        rc, text, seconds = self.torture(log, sections, env)
        for line in [x for x in text.splitlines() if re.search(show, x)][-3:]:
            say(line)
        last = (text.splitlines() or [""])[-1]
        say(f"   rc={rc} {last[:60]} {seconds}s")
        if expect == "pass":
            if rc != 0:
                self.fail()
            for section in sections:
                counts = {n: count_runs(section, text, n) for n in files or (None,)}
                say(f"   {section}: {sum(counts.values())} runs" + (f", by files {counts}" if files else ""))
                self.runs += sum(counts.values())
                for n, count in counts.items():
                    if count == 0:
                        self.fail(f"{section} ran nothing" + (f" on {n} files" if files else ""))
        else:
            mutation = (env or {}).get("CWAL_MUTATE")
            if rc in (0, "timeout") or "RESULT FAIL" not in text:
                if tries > 1:
                    say(f"   not caught yet: {mutation}, {tries - 1} more tries")
                    return self.step(f"again-{log}", sections, expect, env, show, files, tries - 1)
                self.fail(f"mutation {mutation} was not detected")
            else:
                say(f"   caught: {mutation}")

    def fail(self, why=""):
        self.failed = True
        say("   FAILED" + (f": {why}" if why else ""))

    def finish(self):
        say(f"RUNS {self.runs}")
        say("RESULT FAIL" if self.failed else "RESULT PASS")
        sys.exit(1 if self.failed else 0)


def kill_tree(p):
    """Kill `p` and every process it started. On Windows a process that
    lives on keeps its files, so the next step cannot use the directory."""
    if os.name == "nt":
        subprocess.run(["taskkill", "/T", "/F", "/PID", str(p.pid)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    else:
        os.killpg(p.pid, signal.SIGKILL)
    p.wait()


def say(text):
    print(text, flush=True)


def need_binary():
    """CWAL_BIN as torture.py will use it: its steps run in this directory."""
    if not os.environ.get("CWAL_BIN"):
        sys.exit("set CWAL_BIN to the cwal binary under test")
    return os.environ["CWAL_BIN"]
