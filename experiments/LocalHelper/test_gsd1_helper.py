"""The GSD1 helper returns its memory when idle, whatever process started it (python3 -m unittest)."""
import threading
import types
import unittest
from pathlib import Path
import importlib.util

spec = importlib.util.spec_from_file_location("gsd1_mac_helper", Path(__file__).with_name("gsd1_mac_helper.py"))
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)


def fake_stock(models, last_used):
    cleared = []
    stock = types.SimpleNamespace(lock=threading.RLock(), models=dict(models), last_used=dict(last_used),
                                  IDLE=600, IDLE_BY_MODEL={"d1": 180, "action": 180}, cleared=cleared)
    stock.clear_cache = lambda: cleared.append(True)
    return stock


class SweepTests(unittest.TestCase):
    def test_idle_model_is_unloaded_and_process_should_end(self):
        stock = fake_stock({"action": object()}, {"action": 0})
        self.assertTrue(helper.sweep(stock, now=181))
        self.assertEqual(stock.models, {})
        self.assertTrue(stock.cleared)

    def test_recent_model_stays_loaded(self):
        stock = fake_stock({"action": object()}, {"action": 100})
        self.assertFalse(helper.sweep(stock, now=181))
        self.assertIn("action", stock.models)

    def test_nothing_loaded_never_ends_the_process(self):
        # A fresh helper waiting for its first request must not exit before it is used.
        self.assertFalse(helper.sweep(fake_stock({}, {}), now=10_000))

    def test_janitor_leaves_once_idle_even_with_a_non_launchd_parent(self):
        stock = fake_stock({"read": object()}, {"read": 0})
        left = []

        def leave(code):
            left.append(code)
            raise SystemExit

        with self.assertRaises(SystemExit):
            helper.janitor(stock, clock=lambda: 10_000, sleep=lambda _: None, leave=leave)
        self.assertEqual(left, [0])


if __name__ == "__main__":
    unittest.main()
