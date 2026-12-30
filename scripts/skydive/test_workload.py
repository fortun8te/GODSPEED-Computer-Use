import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workload


class WorkloadTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.canary = "private-CANARY-839"

    def create(self, time, table, data):
        path = self.root / ("skydive-2026-12-27-" + time + ".sqlite3")
        db = sqlite3.connect(path)
        with db:
            db.execute(f"CREATE TABLE {table}(id INTEGER PRIMARY KEY, record BLOB)")
            for i, src, req in data:
                task = {"id": i, "source": src, "request": req, "created": 345.7,
                        "title": self.canary, "state": "done"}
                db.execute(f"INSERT INTO {table} VALUES(?,?)", (i, json.dumps(task).encode()))
            db.execute("CREATE TABLE history_items (ciphertext BLOB)")
            db.execute("INSERT INTO history_items VALUES(?)", (self.canary.encode(),))
        db.close()
        return path

    def test_union_latest_and_source_separation(self):
        old = self.create("1020", "reclaiming_tasks", [(1,"typed","Show " + self.canary), (2,"spoken_summary","play video")])
        Path(str(old) + "-wal").touch()
        self.create("113015", "tasks", [(2,"spoken_summary","Teken een raket"), (3,self.canary,"click A"),
                                       (4,"typed","Show grid and delete something")])
        (self.root / "skydive-2026-12-27-113015-activity.sqlite3").write_bytes(b"skip")
        result = workload.profile(self.root)
        self.assertEqual(result["snapshots"], 2)
        self.assertEqual((result["tasks"], result["duplicate_rows"]), (4, 1))
        self.assertEqual(result["sources"]["spoken_summary"]["families"], {"draw": 1})
        self.assertEqual(result["sources"]["typed"]["families"], {"mixed": 1, "lookup": 1})
        self.assertEqual(result["sources"]["unknown"]["families"], {"other": 1})
        self.assertNotIn(self.canary, json.dumps(result))
        self.assertNotIn("done", json.dumps(result))
        out = self.root / "report"
        workload.publish(out, result)
        self.assertEqual(out.stat().st_mode & 0o777, 0o600)
        with self.assertRaises(FileExistsError):
            workload.publish(out, result)
        self.assertEqual(json.loads(out.read_bytes()), result)

    def test_archive_only_controls_order_and_never_drops_safety_checks(self):
        self.create("103000", "tasks", [(1,"spoken_summary","play video"), (2,"spoken_summary","Play song")])
        report=workload.profile(self.root)
        self.assertEqual(report["trial_order"],["media"])
        rows=workload.exercise(report)
        self.assertEqual(rows[0]["family"],"media")
        self.assertEqual({r["family"] for r in rows},set(workload.TRIAL.values()))
        self.assertTrue(all(r["ok"] for r in rows))

    def test_skip_live_paths_reject_sidecars_and_symlinks(self):
        (self.root / "primary.sqlite3").touch()
        with self.assertRaises(ValueError):
            workload.profile(self.root)
        p = self.create("1000","tasks", [])
        wal = Path(str(p) + "-wal")
        wal.write_bytes(b"pending")
        with self.assertRaises(ValueError):
            workload.profile(self.root)
        wal.unlink()
        (self.root / "skydive-2026-12-27-1300.sqlite3").symlink_to(p)
        with self.assertRaises(ValueError):
            workload.profile(self.root)

    def test_no_partial_result_or_private_error(self):
        self.create("0800", "tasks", [(1, "typed", "Check label")])
        bad = self.create("1130", "tasks", [])
        db = sqlite3.connect(bad)
        with db:
            db.execute("INSERT INTO tasks VALUES(?,?)", (2, self.canary))
        db.close()
        proc = subprocess.run([sys.executable, "-IB", workload.__file__, "--archive", str(self.root)],
                              text=True, capture_output=True)
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(proc.stdout, "")
        self.assertNotIn(self.canary, proc.stderr)

    def test_ambiguous_text_and_non_commands(self):
        self.assertEqual(workload.family("Open menu then approve"), "mixed")
        self.assertEqual(workload.family("Klik niet op Deel"), "mixed")
        self.assertEqual(workload.family("Kun je mij helpen?"), "other")
        self.assertEqual(workload.family("Zoek dit"), "lookup")
        self.assertEqual(workload.family("stop"), "stop")
        self.assertEqual(workload.family("open\nsecond line"), "other")
        self.assertEqual(workload.family("Playground"), "other")


if __name__ == "__main__":
    unittest.main()
