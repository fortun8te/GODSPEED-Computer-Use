"""Synthetic logs only. Nothing here launches an app or touches the desktop."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parents[1] / "godspeed_sentinel.py"
SPEC = importlib.util.spec_from_file_location("godspeed_sentinel", SOURCE)
sentinel = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sentinel)

WALL = 1000.0


def log(*extra, keys=2, stop=True):
    events = [{"t": 0.0, "e": "start", "wall": WALL, "pid": 42, "interval_ms": 50},
              {"t": 0.5, "e": "key", "seq": 1, "own": True},
              {"t": 0.6, "e": "key", "seq": 2, "own": True}]
    events.extend(extra)
    events.sort(key=lambda item: item["t"])
    if stop:
        events.append({"t": 10.0, "e": "stop", "keys_sent": keys, "keys_received": keys})
    return events


def mark(at, kind, ident="a", **extra):
    return dict(wall=WALL + at, mark=kind, id=ident, **extra)


def job(begin=1.0, end=4.0, ident="a", ok=True):
    return [mark(begin, "job_start", ident), mark(end, "job_end", ident, ok=ok)]


class Gate(unittest.TestCase):
    def test_clean_run_passes(self):
        report = sentinel.analyze(log({"t": 0.1, "e": "front", "own": True},
                                      {"t": 0.2, "e": "become_key"},
                                      {"t": 0.3, "e": "become_active"}), job())
        self.assertTrue(report["passed"], report)
        self.assertEqual(report["sentinel"], {"keys_sent": 2, "keys_received": 2,
                                              "duration_s": 10.0, "complete": True})
        self.assertEqual(report["malformed"], 0)
        self.assertEqual(report["jobs"]["passed"], 1)

    def test_each_disturbance_fails(self):
        cases = (
            ({"e": "resign_active"}, "focus_steals"),
            ({"e": "resign_key"}, "focus_steals"),
            ({"e": "front", "own": False}, "foreign_front"),
            ({"e": "raise"}, "window_raises"),
            ({"e": "key", "own": False}, "misplaced_keys"),
            ({"e": "missed", "seq": 3}, "missed_keys"),
            ({"e": "clipboard", "count": 7}, "clipboard_writes"),
            ({"e": "pointer", "dx": 3.0, "dy": 4.0}, "pointer_drift"),
        )
        for event, name in cases:
            with self.subTest(event=event):
                report = sentinel.analyze(log(dict(event, t=2.0)), job())
                self.assertFalse(report["passed"])
                self.assertEqual(report["malformed"], 0)
                self.assertEqual(report["disturbance"][name], 1)
                self.assertEqual(report["jobs"]["during_jobs"][name], 1)
                others = [key for key in sentinel.COUNTS if key != name]
                self.assertEqual([report["disturbance"][key] for key in others], [0] * len(others))

    def test_stop_totals_reveal_lost_keys(self):
        events = log()
        events[-1]["keys_received"] = 1
        report = sentinel.analyze(events, job())
        self.assertEqual(report["disturbance"]["missed_keys"], 1)
        self.assertFalse(report["passed"])

    def test_pointer_limit(self):
        for distance, passed in ((1.0, True), (1.01, False)):
            report = sentinel.analyze(log({"t": 2.0, "e": "pointer", "dx": distance, "dy": 0.0}), job())
            self.assertEqual(report["passed"], passed, distance)
            self.assertEqual(report["disturbance"]["pointer_max_px"], distance)
        wide = sentinel.analyze(log({"t": 2.0, "e": "pointer", "dx": 3.0, "dy": 4.0}), job(),
                                pointer_px=5.0)
        self.assertTrue(wide["passed"])

    def test_incomplete_logs_fail(self):
        no_stop = sentinel.analyze(log(stop=False), job())
        self.assertFalse(no_stop["sentinel"]["complete"])
        self.assertFalse(no_stop["passed"])
        no_keys = sentinel.analyze(log(keys=0), job())
        self.assertFalse(no_keys["sentinel"]["complete"])
        self.assertFalse(no_keys["passed"])
        no_start = sentinel.analyze(log()[1:], job())
        self.assertFalse(no_start["passed"])
        empty = sentinel.analyze([], job())
        self.assertFalse(empty["sentinel"]["complete"])
        self.assertFalse(empty["passed"])

    def test_bad_events_are_malformed(self):
        out_of_order = log()
        out_of_order[1], out_of_order[2] = out_of_order[2], out_of_order[1]
        bad = [out_of_order,
               log({"t": 2.0, "e": "surprise"}),
               log({"t": 2.0, "e": "pointer", "dx": "1", "dy": 0}),
               log({"t": 2.0, "e": "key", "own": True}),
               log({"t": True, "e": "raise"}),
               log() + [{"t": 11.0, "e": "become_key"}],
               log() + ["not an object"]]
        for events in bad:
            report = sentinel.analyze(events, job())
            self.assertEqual(report["malformed"], 1, events)
            self.assertFalse(report["passed"])

    def test_jobs_are_required_and_must_succeed(self):
        self.assertFalse(sentinel.analyze(log())["passed"])
        failed = sentinel.analyze(log(), job(ok=False))
        self.assertEqual((failed["jobs"]["failed"], failed["passed"]), (1, False))
        unfinished = sentinel.analyze(log(), [mark(1, "job_start")])
        self.assertEqual((unfinished["jobs"]["failed"], unfinished["passed"]), (1, False))
        for window in (job(-1.0, 2.0), job(2.0, 11.0)):
            report = sentinel.analyze(log(), window)
            self.assertEqual((report["jobs"]["unobserved"], report["passed"]), (1, False))

    def test_bad_marks_are_malformed(self):
        for extra in ([mark(5, "job_end", "other", ok=True)], [mark(5, "cancel_sent")],
                      [mark(5, "cancel_done")], [mark(5, "pause")], [{"mark": "job_start"}],
                      [mark(5, "job_start")]):
            report = sentinel.analyze(log(), job() + extra)
            self.assertEqual(report["malformed"], 1, extra)
            self.assertFalse(report["passed"])

    def test_during_jobs_windows(self):
        events = log({"t": 0.9, "e": "raise"}, {"t": 2.0, "e": "raise"},
                     {"t": 4.5, "e": "raise"}, {"t": 6.0, "e": "clipboard", "count": 1},
                     {"t": 8.0, "e": "pointer", "dx": 9.0, "dy": 0.0})
        report = sentinel.analyze(events, job(1.0, 4.0, "a") + job(5.0, 7.0, "b"))
        during = report["jobs"]["during_jobs"]
        self.assertEqual(report["disturbance"]["window_raises"], 3)
        self.assertEqual(during["window_raises"], 1)
        self.assertEqual(during["clipboard_writes"], 1)
        self.assertEqual((during["pointer_max_px"], during["pointer_drift"]), (0.0, False))
        self.assertEqual(report["disturbance"]["pointer_max_px"], 9.0)

    def test_cancellation_statistics(self):
        self.assertEqual(sentinel.analyze(log(), job())["cancellation_ms"],
                         {"n": 0, "median": None, "p95": None, "max": None})

        def cancels(milliseconds):
            marks = job()
            for index, value in enumerate(milliseconds):
                marks.append(mark(2, "cancel_sent", str(index)))
                marks.append(mark(2 + value / 1000.0, "cancel_done", str(index)))
            return sentinel.analyze(log(), marks)["cancellation_ms"]

        self.assertEqual(cancels([30, 10, 20]), {"n": 3, "median": 20.0, "p95": 30.0, "max": 30.0})
        self.assertEqual(cancels([10, 20, 30, 40]),
                         {"n": 4, "median": 25.0, "p95": 40.0, "max": 40.0})
        # Nearest rank over 20 samples is the 19th, not the largest.
        self.assertEqual(cancels(range(10, 210, 10)),
                         {"n": 20, "median": 105.0, "p95": 190.0, "max": 200.0})


class Files(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def write(self, name, items, tail=b""):
        path = self.root / name
        path.write_bytes(b"".join(json.dumps(item).encode() + b"\n" for item in items) + tail)
        return path

    def run_cli(self, *args):
        output, errors = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
            code = sentinel.main(["analyze", *map(str, args)])
        return code, output.getvalue()

    def test_cli_exit_status(self):
        events, marks = self.write("events", log()), self.write("marks", job())
        code, output = self.run_cli(events, "--marks", marks)
        self.assertEqual(code, 0, output)
        self.assertTrue(json.loads(output)["passed"])
        self.assertEqual(self.run_cli(events)[0], 1)
        self.assertEqual(self.run_cli(self.root / "absent")[0], 2)

    def test_malformed_and_oversize_lines_fail(self):
        marks = self.write("marks", job())
        huge = b'{"t":11,"e":"raise","pad":"' + b"x" * sentinel.MAX_LINE_BYTES + b'"}\n'
        for tail in (b"{broken\n", b"[1]\n", b'{"t":NaN,"e":"raise"}\n', b"\xff\n",
                     b"[" * 50000 + b"\n", huge):
            events = self.write("events", log(), tail)
            self.assertEqual(sentinel.load(events)[1], 1, tail[:30])
            report = sentinel.gate(events, marks)
            self.assertEqual((report["malformed"], report["passed"]), (1, False))
        marks = self.write("marks", job(), b"{broken\n")
        self.assertFalse(sentinel.gate(self.write("events", log()), marks)["passed"])

    def test_load_refuses_symlinks_non_files_and_huge_files(self):
        events = self.write("events", log())
        link = self.root / "link"
        link.symlink_to(events)
        fifo = self.root / "fifo"
        os.mkfifo(fifo)
        huge = self.root / "huge"
        with huge.open("wb") as handle:
            handle.truncate(sentinel.MAX_FILE_BYTES + 1)
        for path in (link, fifo, self.root, huge):
            with self.assertRaises((ValueError, OSError), msg=str(path)):
                sentinel.load(path)
        self.assertEqual(sentinel.load(events), (log(), 0))


if __name__ == "__main__":
    unittest.main()
