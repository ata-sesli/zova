import contextlib
import csv
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest


SCRIPT = Path(__file__).parents[1] / "soak-report.py"
SPEC = importlib.util.spec_from_file_location("soak_report", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(MODULE)

RUN = {
    "config": "a", "interval_s": 10, "started_unix": 1797000000, "minutes": 60,
    "seed": 7, "commit": "0123abcd", "arch": "x86_64", "os": "Linux", "fs": "ext4",
    "stores": 3, "writers": 1,
}
END = 3600


def write_run(root, samples, events=(), run=RUN):
    root.mkdir(parents=True, exist_ok=True)
    (root / "run.json").write_text(json.dumps(run))
    with (root / "samples.csv").open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(MODULE.SAMPLES_HEADER)
        w.writerows(samples)
    with (root / "events.csv").open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(MODULE.EVENTS_HEADER)
        w.writerows(events)


def run_report(root):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = MODULE.main([str(root)])
    return code, out.getvalue(), err.getvalue()


def slopes(root):
    with (root / "slopes.csv").open(newline="") as f:
        return {(r["metric"], r["subject"]): r for r in csv.DictReader(f)}


def soak():
    """One hour at 10 s: a flat RSS with a small alternating wobble, a WAL
    that grows 100 bytes per second, a producer using half a CPU, a
    checkpoint counter that rises, one that stalls in the final third, and
    a writer killed at 1800 s and restarted with a new pid."""
    rows = []
    for i in range(END // 10 + 1):
        t = i * 10
        rows.append([t, "rss_bytes", "producer:100", 50_000_000 + (1000 if i % 2 else -1000)])
        rows.append([t, "wal_bytes", "a:main", 4096 + 100 * t])
        rows.append([t, "producer_cpu_s", "producer:100", 0.5 * t])
        rows.append([t, "checkpoint_completed", "a:main", t // 60])
        rows.append([t, "checkpoint_completed", "a:s01", min(t, 2000) // 60])
        rows.append([t, "open_fds", "writer0:200" if t <= 1800 else "writer0:201", 40])
    events = [
        [1800, "kill", "writer0:200", "SIGKILL"],
        [1801, "restart", "writer0:201", ""],
        [300, "check_pass", "b", "p-r1 p-r2"],
        [3000, "check_fail", "b", "reader stepped back at k=41"],
    ]
    return rows, events


class AnalyseTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "run"
        write_run(self.root, *soak())
        self.code, self.out, self.err = run_report(self.root)
        self.slopes = slopes(self.root)
        self.manifest = (self.root / "MANIFEST.md").read_text()

    def tearDown(self):
        self.tmp.cleanup()

    def test_writes_the_report_and_exits_zero_with_a_check_failure(self):
        self.assertEqual(self.code, 0, self.err)
        self.assertIn("1 check failures", self.out)

    def test_a_growing_level_has_its_slope_and_projected_growth(self):
        row = self.slopes[("wal_bytes", "a:main")]
        self.assertEqual(row["kind"], "level")
        self.assertAlmostEqual(float(row["slope_per_h"]), 360_000, places=3)
        self.assertAlmostEqual(float(row["growth_final_third"]), 120_000, places=3)
        self.assertEqual(float(row["peak"]), 4096 + 100 * END)

    def test_a_flat_level_has_no_slope_and_its_noise_as_residual(self):
        row = self.slopes[("rss_bytes", "producer:100")]
        self.assertLess(abs(float(row["slope_per_h"])), 100)
        self.assertAlmostEqual(float(row["resid_sd"]), 1000, delta=20)
        self.assertAlmostEqual(float(row["level"]), 50_000_000, delta=100)
        self.assertRegex(self.manifest, r"\| rss_bytes \| producer:100 \| 121 \| \d{8} \|")

    def test_a_cumulative_cpu_time_is_fitted_on_its_rate(self):
        row = self.slopes[("producer_cpu_s", "producer:100")]
        self.assertEqual(row["kind"], "rate")
        self.assertAlmostEqual(float(row["level"]), 0.5)
        self.assertAlmostEqual(float(row["slope_per_h"]), 0, places=9)
        self.assertAlmostEqual(float(row["peak"]), 0.5)

    def test_a_counter_reports_completions_in_the_final_third(self):
        rising = self.slopes[("checkpoint_completed", "a:main")]
        stalled = self.slopes[("checkpoint_completed", "a:s01")]
        self.assertEqual(rising["kind"], "counter")
        self.assertEqual(float(rising["growth_final_third"]), END // 60 - 2400 // 60)
        self.assertEqual(float(stalled["growth_final_third"]), 0)
        self.assertIn("| checkpoint_completed | a:main | 60 | 20 | yes |", self.manifest)
        self.assertIn("| checkpoint_completed | a:s01 | 33 | 0 | **no** |", self.manifest)

    def test_a_restarted_process_is_a_new_series_and_the_old_one_has_no_fit(self):
        self.assertEqual(self.slopes[("open_fds", "writer0:200")]["slope_per_h"], "")
        self.assertEqual(self.slopes[("open_fds", "writer0:201")]["level"], "40")
        self.assertIn("## Series without a fit", self.manifest)
        self.assertIn("| open_fds | writer0:200 | 0 | 1800 |", self.manifest)

    def test_the_manifest_lists_checks_events_and_the_wal_peak(self):
        self.assertIn("check_pass: 1. check_fail: 1.", self.manifest)
        self.assertIn("| 3000 | b | reader stepped back at k=41 |", self.manifest)
        self.assertIn("| kill | 1 |", self.manifest)
        self.assertIn("is #301's criterion, not part of S4", self.manifest)
        self.assertIn(f"| a:main | {4096 + 100 * END} |", self.manifest)
        self.assertIn("| config | a |", self.manifest)
        self.assertIn("No pass rule for growth is applied here", self.manifest)


class InputTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "run"

    def tearDown(self):
        self.tmp.cleanup()

    def expect_refused(self, text):
        code, _, err = run_report(self.root)
        self.assertEqual(code, 2)
        self.assertIn(text, err)
        self.assertFalse((self.root / "MANIFEST.md").exists())

    def test_a_missing_file_is_refused(self):
        write_run(self.root, [[0, "open_fds", "producer:1", 3]])
        (self.root / "events.csv").unlink()
        self.expect_refused("events.csv: missing")

    def test_a_wrong_header_is_refused(self):
        write_run(self.root, [[0, "open_fds", "producer:1", 3]])
        (self.root / "samples.csv").write_text("time,metric,subject,value\n0,open_fds,producer:1,3\n")
        self.expect_refused("header is")

    def test_a_value_that_is_not_a_number_is_refused_with_its_line(self):
        write_run(self.root, [[0, "open_fds", "producer:1", 3], [10, "open_fds", "producer:1", "many"]])
        self.expect_refused("samples.csv:3: value 'many' is not a number")

    def test_a_run_json_without_a_field_is_refused(self):
        run = dict(RUN)
        del run["seed"]
        write_run(self.root, [[0, "open_fds", "producer:1", 3]], run=run)
        self.expect_refused("missing seed")

    def test_a_run_without_samples_is_refused(self):
        write_run(self.root, [])
        self.expect_refused("no samples")


if __name__ == "__main__":
    unittest.main()
