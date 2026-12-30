import importlib.util
from pathlib import Path
import sys
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
SPEC = importlib.util.spec_from_file_location("godspeed_habits", SCRIPTS / "godspeed_habits.py")
habits = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(habits)


class HabitTests(unittest.TestCase):
    def test_counts_steps_and_whether_the_window_changed(self):
        rows = [
            ("a", {"seq": 1, "method": "get_app_state", "appName": "Example", "chars": 400, "ok": True}),
            ("a", {"seq": 2, "method": "press_key", "appName": "Example", "key": "super+k", "ok": True}),
            ("a", {"seq": 3, "method": "get_app_state", "appName": "Example", "chars": 800, "ok": True,
                   "readback": {"actionSeq": 2, "structure": "changed"}}),
            ("b", {"seq": 2, "method": "press_key", "appName": "Example", "key": "super+k", "ok": False}),
            ("b", {"seq": 3, "method": "click", "appName": "Example", "control": {"role": "button", "name": "Plan"}, "ok": True}),
            ("b", {"seq": 4, "method": "press_key", "ok": True}),
        ]
        app = habits.habits(rows)["Example"]
        self.assertEqual((app["calls"], app["reads"], app["failed"], app["tokens_per_read"]), (5, 2, 1, 150))
        self.assertEqual(app["steps"][0], {"step": "key super+k", "times": 2, "looked_after": 1, "window_changed": 1})
        self.assertEqual(app["steps"][1]["step"], "click button Plan")

    def test_rows_without_an_app_name_teach_nothing(self):
        self.assertEqual(habits.habits([("a", {"method": "click", "app": 0}), ("a", {"appName": 3, "method": "click"})]), {})


if __name__ == "__main__":
    unittest.main()
