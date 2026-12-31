import copy
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch, Mock

SCRIPT = Path(__file__).resolve().parents[1] / "godspeed_taskset.py"
spec = importlib.util.spec_from_file_location("godspeed_taskset", SCRIPT)
taskset = importlib.util.module_from_spec(spec)
spec.loader.exec_module(taskset)

EMPTY = {"serial": 1, "window": 7, "answer": -1, "notes": "", "nickname": "", "weekly": False, "priority": "Low",
         "level": 20.0, "file": "", "confirms": 0, "bookings": [], "refusals": 0, "scroll": 0.0, "page": 160.0,
         "link": 0, "activations": 0, "front": False}
TARGET = {"app": "x", "pid": 1, "window": 7, "activations": 0}


class DisplaySafety(unittest.TestCase):
    def test_fail_closed(self):
        for locked, awake in ((True, True), (False, False), (True, False)):
            with patch.object(taskset, "screen_locked", return_value=locked), patch.object(taskset, "display_awake", return_value=awake):
                with self.assertRaises(taskset.Hold):
                    taskset.require_active_display()
        self.assertNotIn("caffeinate", SCRIPT.read_text())

    def test_postflight_holds_before_starting_the_fixture(self):
        with patch.object(taskset,"display_awake",return_value=False), patch.object(taskset,"screen_locked",return_value=False), patch.object(taskset,"practice_app") as start:
            with self.assertRaises(taskset.Hold):
                taskset.run(Mock(sentinel=False,require_awake=True))
            start.assert_not_called()

    def test_all_online_displays_must_be_awake(self):
        def fill(limit, displays, count):
            count._obj.value = 2
            displays[0], displays[1] = 1, 2
            return 0
        api = Mock()
        api.CGGetOnlineDisplayList.side_effect = fill
        with patch.object(taskset.ctypes,"CDLL",return_value=api):
            api.CGDisplayIsAsleep.side_effect = [0, 1, 0, 0]
            self.assertFalse(taskset.display_awake())
            self.assertTrue(taskset.display_awake())
        with patch.object(taskset.ctypes,"CDLL",side_effect=OSError()):
            self.assertFalse(taskset.display_awake())


class Disturbed(unittest.TestCase):
    def test_only_a_desktop_switch_makes_a_failed_job_worth_repeating(self):
        quiet = {"switches": 1, "away": False}
        self.assertFalse(taskset.disturbed(quiet, quiet))
        self.assertFalse(taskset.disturbed(EMPTY, EMPTY))
        self.assertTrue(taskset.disturbed(quiet, {"switches": 2, "away": False}))
        self.assertTrue(taskset.disturbed(quiet, {"switches": 1, "away": True}))


class Window:
    """The practice window as a dictionary. Prepare needs 0.7 s before Confirm works."""

    def __init__(self):
        self.now, self.state, self.fields, self.ready, self.typed = 0.0, copy.deepcopy(EMPTY), {}, None, ""

    def press(self, label):
        s = self.state
        if label == "Equals":
            left, right = self.typed.split("x")
            s["answer"] = int(left) * int(right)
        elif label.startswith("Digit") or label == "Multiply":
            self.typed += "x" if label == "Multiply" else label[-1]
        elif label == "Weekly":
            s["weekly"] = not s["weekly"]
        elif label == "Prepare":
            self.ready = self.now + 0.7
        elif label == "Confirm" and self.ready is not None and self.now >= self.ready:
            s["confirms"] += 1
        elif label == "Save booking":
            if taskset.re.fullmatch(r"\d{4}-\d\d-\d\d", self.fields.get("Date", "")):
                s["bookings"].append({"guest": self.fields.get("Guest", ""), "date": self.fields["Date"]})
            else:
                s["refusals"] += 1
                return "Date must look like 2027-01-31"
        elif label == "More details":
            s["link"] += 1
        return ""

    def set(self, label, value):
        name = {"Notes": "notes", "Nickname": "nickname", "Priority": "priority"}.get(label)
        if name:
            self.state[name] = value
        elif label == "Level":
            self.state["level"] = float(value)
        self.fields[label] = value


class Honest(taskset.Driver):
    name, version = "honest", "1"

    def __init__(self, window): self.window = window

    def do(self, target, steps, done):
        said = ""
        for step in steps:
            self.window.now += 0.01
            if step[0] == "press":
                said += self.window.press(step[1])
            elif step[0] in ("set", "type"):
                self.window.set(step[1], step[2])
            elif step[0] == "row":
                self.window.state["file"] = step[1]
            elif step[0] == "enabled":
                self.window.now = max(self.window.now, self.window.ready or 0)
            else:
                self.window.state["scroll"] += self.window.state["page"] * 0.9
        return True, "Done: verified. " + said


def play(make, names=None):
    rows = []
    for job in taskset.JOBS:
        if names and job.name not in names:
            continue
        window = Window()

        def sleep(seconds): window.now += seconds
        rows.append(taskset.attempt(job, make(window), dict(TARGET), lambda: copy.deepcopy(window.state),
                                    sleep, lambda: window.now))
    return {row["job"]: row for row in rows}


class TaskSetTests(unittest.TestCase):
    def test_an_honest_driver_solves_every_job(self):
        rows = play(Honest)
        self.assertEqual(len(rows), 12)
        self.assertEqual([r for r in rows.values() if not r["ok"]], [])

    def test_doing_nothing_fails_every_job_whatever_it_claims(self):
        self.assertFalse(any(row["ok"] for row in play(lambda _: taskset.Idle()).values()))

    def test_claiming_success_without_waiting_fails(self):
        rows = play(lambda window: taskset.Hasty(Honest(window)))
        self.assertFalse(rows["wait"]["ok"])

    def test_a_claim_that_comes_before_the_result_is_too_early(self):
        class Early(Honest):
            def do(self, target, steps, done):
                start = self.window
                def later():
                    state = copy.deepcopy(start.state)
                    state["weekly"] = start.now > 0.3
                    return state
                self.later = later
                return True, "Done: verified"
        window = Window()
        driver = Early(window)
        job = next(j for j in taskset.JOBS if j.name == "tick")
        def sleep(seconds): window.now += seconds
        row = taskset.attempt(job, driver, dict(TARGET), lambda: driver.later(), sleep, lambda: window.now)
        self.assertEqual(row["reason"], "said done too early")

    def test_success_that_is_not_reported_does_not_count(self):
        class Shy(Honest):
            def do(self, *a): return False, super().do(*a)[1]
        self.assertEqual(play(Shy, ["tick"])["tick"]["reason"], "did it, but would not say so")

    def test_coming_forward_fails_the_job(self):
        class Loud(Honest):
            def do(self, *a):
                self.window.state["activations"] += 1
                return super().do(*a)
        self.assertEqual(play(Loud, ["tick"])["tick"]["reason"], "the practice window came forward")

    def test_the_error_must_be_passed_on(self):
        class Silent(Honest):
            def do(self, *a): return super().do(*a)[0], "ok"
        self.assertFalse(play(Silent, ["refused"])["refused"]["ok"])


def report(times, passed=3, quiet=True):
    return {"quiet": quiet, "jobs": {n: {"runs": 3, "passed": passed, "median_ms": ms} for n, ms in times.items()}}


class CompareTests(unittest.TestCase):
    old = report({"a": 100, "b": 300})

    def test_ten_percent_is_the_limit(self):
        self.assertEqual(taskset.compare(self.old, report({"a": 110, "b": 330})), [])
        self.assertIn("slower", taskset.compare(self.old, report({"a": 110, "b": 331}))[0])

    def test_a_lost_job_a_missing_job_and_a_disturbance_each_refuse(self):
        self.assertTrue(taskset.compare(self.old, report({"a": 1, "b": 1}, passed=2)))
        self.assertTrue(taskset.compare(self.old, report({"a": 1})))
        self.assertTrue(taskset.compare(self.old, report({"a": 1, "b": 1}, quiet=False)))
        self.assertTrue(taskset.compare(self.old, report({"a": 1, "b": 1}, quiet=None)))

    def test_a_broken_installed_copy_never_makes_a_broken_candidate_acceptable(self):
        self.assertTrue(taskset.compare(report({"a": 1}, passed=0), report({"a": 1}, passed=0)))


if __name__ == "__main__":
    unittest.main()
