"""The CCOR recovery guard must never start on a fresh, unconfigured host."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "tools" / "ensure_ccor_running.sh"


class CCORWatchdogTests(unittest.TestCase):
    def run_check(self, project, fake_bin):
        env = {**os.environ, "COMET_PROJECT": str(project),
               "PATH": str(fake_bin) + os.pathsep + os.environ["PATH"]}
        return subprocess.run(["bash", str(SCRIPT), "--check-only"],
                              env=env, capture_output=True, text=True,
                              timeout=15)

    def test_unconfigured_host_is_not_started(self):
        with tempfile.TemporaryDirectory() as temp:
            project = Path(temp) / "project"
            result = self.run_check(project, Path(temp))
            self.assertEqual(result.returncode, 0)
            self.assertIn("not enabled here", result.stdout)
            self.assertFalse((project / "state").exists())

    def test_invalid_opt_in_cannot_trigger_recovery(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            fake_bin = root / "bin"
            fake_bin.mkdir()
            hostname = fake_bin / "hostname"
            hostname.write_text("#!/bin/sh\necho bourbaki\n")
            hostname.chmod(0o755)
            project = root / "project"
            source = project / "results/ccor/ccor.json"
            source.parent.mkdir(parents=True)
            source.write_text(json.dumps({"mode": "SOMETHING_ELSE",
                                          "generated_at": "2026-11-22T00:00:00Z"}))
            result = self.run_check(project, fake_bin)
            self.assertEqual(result.returncode, 1)
            self.assertIn("Invalid CCOR opt-in data", result.stderr)
            self.assertFalse((project / "state").exists())


if __name__ == "__main__":
    unittest.main()
