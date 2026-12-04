"""Check that scripts/bump-version.sh keeps bundled extension ABI minima loadable."""

from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
FILES = [
    "scripts/bump-version.sh",
    "scripts/python-version.sh",
    "src/version.zig",
    "src/trgm.zig",
    "examples/plugin_query.zig",
]


class BumpVersionTests(unittest.TestCase):
    def bump(self, version):
        fixture = Path(tempfile.mkdtemp(prefix="zova-bump-version-"))
        self.addCleanup(shutil.rmtree, fixture)
        for relative in FILES:
            (fixture / relative).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / relative, fixture / relative)
        result = subprocess.run(
            ["sh", str(fixture / "scripts/bump-version.sh"), version],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return fixture

    def test_bundled_minima_follow_the_abi_major(self):
        # A registry minimum of X.0.0 is what lets a database that an older
        # major installed keep opening (src/extension.zig
        # abiMinimumMatchesInstalled), so the minimum tracks the major only.
        for version, minimum in [("3.1.0-rc.1", "3.0.0"), ("2.4.1", "2.0.0")]:
            with self.subTest(version=version):
                fixture = self.bump(version)
                for relative in ["src/trgm.zig", "examples/plugin_query.zig"]:
                    text = (fixture / relative).read_text()
                    self.assertEqual(re.findall(r'\.zova_abi_min = "([^"]*)"', text), [minimum], relative)


if __name__ == "__main__":
    unittest.main()
