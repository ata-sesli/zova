"""Check the single package-to-PEP 440 version mapping in scripts/python-version.sh."""

from pathlib import Path
import subprocess
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/python-version.sh"


def run(version):
    return subprocess.run(["sh", str(SCRIPT), version], capture_output=True, text=True)


class PythonVersionTests(unittest.TestCase):
    def test_supported_versions_map_to_pep440(self):
        cases = {
            "2.0.0": "2.0.0",
            "2.0.0-alpha.1": "2.0.0a1",
            "2.0.0-beta.1": "2.0.0b1",
            "2.0.0-rc.1": "2.0.0rc1",
            "1.0.0-rc.0": "1.0.0rc0",
            "10.20.30-beta.12": "10.20.30b12",
        }
        for version, expected in cases.items():
            with self.subTest(version=version):
                result = run(version)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, expected + "\n")

    def test_unsupported_versions_fail(self):
        for version in [
            "2.0.0-dev.1",
            "2.0.0-alpha",
            "2.0.0-alpha.",
            "2.0.0-alpha.01",
            "2.0.0-alpha.1.2",
            "2.0.0-ALPHA.1",
            "2.0",
            "v2.0.0",
            "",
            "2.0.0\n2.0.0",
        ]:
            with self.subTest(version=version):
                result = run(version)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertIn("unsupported Zova version", result.stderr)

    def test_requires_one_argument(self):
        result = subprocess.run(["sh", str(SCRIPT)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)


if __name__ == "__main__":
    unittest.main()
