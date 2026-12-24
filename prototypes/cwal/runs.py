"""What t1_native.py and t6_run.py share: run one step of the harness, keep
its log and its result."""
import os
import re
import shutil
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))


class Runs:
    """The steps of one run. `opts` are torture.py's options for every step;
    `timeout` bounds each step, in seconds."""

    def __init__(self, logs, work, opts, timeout):
        self.logs, self.work, self.opts, self.timeout = os.path.abspath(logs), os.path.abspath(work), opts, timeout
        self.failed = False
        os.makedirs(self.logs, exist_ok=True)

    def python(self, log, args, env=None):
        """Run a Python program of this directory; returns (exit code or
        'timeout', log text, seconds)."""
        t = time.time()
        path = os.path.join(self.logs, log)
        with open(path, "w") as f:
            try:
                rc = subprocess.run([sys.executable, "-u", *args], cwd=HERE, env=dict(os.environ, **(env or {})),
                                    stdout=f, stderr=subprocess.STDOUT, timeout=self.timeout).returncode
            except subprocess.TimeoutExpired:
                rc = "timeout"
        with open(path, errors="replace") as f:
            return rc, f.read(), round(time.time() - t)

    def torture(self, log, sections, env=None):
        rc, text, seconds = self.python(log, ["torture.py", "--work", self.work, *self.opts, "--only", *sections], env)
        shutil.rmtree(self.work, ignore_errors=True)
        return rc, text, seconds

    def step(self, log, sections, expect="pass", env=None, show="failures="):
        """Run sections of torture.py; `expect` is pass or fail (a mutation
        that must be detected)."""
        say(f"== {log}: torture.py --only {' '.join(sections)} (expect {expect})")
        rc, text, seconds = self.torture(log, sections, env)
        for line in [x for x in text.splitlines() if re.search(show, x)][-3:]:
            say(line)
        last = (text.splitlines() or [""])[-1]
        say(f"   rc={rc} {last[:60]} {seconds}s")
        if expect == "pass" and rc != 0:
            self.fail()
        if expect == "fail" and (rc in (0, "timeout") or "RESULT FAIL" not in text):
            self.fail("the mutation was not detected")

    def fail(self, why=""):
        self.failed = True
        say("   FAILED" + (f": {why}" if why else ""))

    def finish(self):
        say("RESULT FAIL" if self.failed else "RESULT PASS")
        sys.exit(1 if self.failed else 0)


def say(text):
    print(text, flush=True)


def need_binary():
    """CWAL_BIN as torture.py will use it: its steps run in this directory."""
    if not os.environ.get("CWAL_BIN"):
        sys.exit("set CWAL_BIN to the cwal binary under test")
    return os.environ["CWAL_BIN"]
