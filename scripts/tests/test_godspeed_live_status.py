"""Contract checks for the installed status writer, isolated from live sessions."""
import importlib.util
from pathlib import Path
import tempfile
import time
import unittest

LIVE = Path.home() / "bin/godspeed_live.py"


@unittest.skipUnless(LIVE.exists(), "requires local Godspeed status helper")
class StatusTests(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location("live_status", LIVE)
        self.live = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.live)
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.live.LIVE_DIR = temp.name
        self.live._client = lambda: "Test"

    def test_completion_and_expiry(self):
        for result, word in [(True, "Done"), (None, "Check result"), (False, "Failed")]:
            self.live.start("click", {}, 1)
            self.live.end("click", result, 1)
            now = time.time()
            self.assertEqual(self.live.status(now + .6)["word"], word)
            self.assertFalse(self.live.status(now + 4.1)["active"])

    def test_interrupted_call_cannot_inherit_success(self):
        self.live.start("click", {}, 1)
        self.live.end("click", True, 1)
        self.live.start("click", {}, 2)
        self.live._alive = lambda pid: False
        self.assertEqual(self.live.status()["word"], "Check result")

    def test_other_active_job_keeps_priority(self):
        self.live.start("click", {}, 1)
        self.live.start("scroll", {}, 2)
        self.live.end("click", True, 1)
        self.assertEqual(self.live.status()["word"], "Scrolling")
