"""The stuck notes an agent sees must be true. No apps, no log file outside a temp folder."""
import importlib.util
import os
from pathlib import Path
import tempfile
import unittest

SOURCE = Path(os.environ.get("TEST_GODSPEED_STUCK") or
              Path(__file__).resolve().parents[2] / "integrations/ardia/godspeed_stuck.py")
spec = importlib.util.spec_from_file_location("gs_stuck", SOURCE)
stuck = importlib.util.module_from_spec(spec)
spec.loader.exec_module(stuck)


def reply(text, error=False):
    return {"content": [{"type": "text", "text": text}], "isError": error}


class StuckDetectorTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.detector = stuck.StuckDetector(enabled=True, log=os.path.join(folder.name, "stuck.jsonl"))

    def press(self, text, key="Page_Up", error=False):
        return self.detector.observe("press_key", {"app": "Chat", "key": key, "window_id": 7}, reply(text, error))

    def test_a_reply_without_screen_state_is_not_proof_that_nothing_changed(self):
        # A key pinned to a window answers "ok" and reads nothing back: paging through a list is not being stuck.
        for text in ("ok", "ok, the focused control changed"):
            self.assertEqual([self.press(text) for _ in range(6)], [None] * 6)

    def test_an_unchanged_screen_is_still_reported_once(self):
        notes = [self.press("Window: Chat\n1 button Send") for _ in range(5)]
        self.assertEqual(sum(note is not None for note in notes), 1)
        self.assertIn("without the screen changing", notes[2])

    def test_a_repeated_failure_is_still_reported(self):
        self.assertIsNone(self.press("WINDOW_CHANGED. Nothing was sent.", error=True))
        self.assertIn("already failed", self.press("WINDOW_CHANGED. Nothing was sent.", error=True))


if __name__ == "__main__":
    unittest.main()
