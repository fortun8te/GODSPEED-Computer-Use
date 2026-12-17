import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from observation_index import build
from observation_report import report


class ReportTests(unittest.TestCase):
    def test_source_denominators_missing_values_even_odd_and_tails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name, rows in (
                ("observations", [{"tool":"click","ms":i,"app":"PRIVATE"} for i in [3,0,None,1,7]]
                 + [{"tool":"handoff","route":"native","handoff_counts":{"chooser":2,"model":1,"recipe":0,"rules":0}},
                    {"tool":"query","response":"error","delivery":"outcome_unknown"}]),
                ("observations/codex", [{"method":"click","ms":11,"ok":True}]),
                ("trajectories", [{"tool":"click","event":"tool_call","ms":i} for i in range(1,22)]
                 + [{"tool":"click","event":"session_start","ms":999}]),
                ("learning", [{"tool":"click","kind":"step","ms":89}])):
                folder = root/name
                folder.mkdir(parents=True, exist_ok=True)
                (folder/"PRIVATE.jsonl").write_text("".join(json.dumps(r)+"\n" for r in rows))
            build(root)
            path = root/"dataset/evidence.sqlite"
            before = path.read_bytes()
            data = report(path)
            self.assertEqual(before, path.read_bytes())
            self.assertNotIn("PRIVATE", json.dumps(data))
            self.assertNotIn("learning", data["sources"])
            proxy = {r["tool"]:r for r in data["sources"]["proxy"]}
            self.assertEqual([proxy["click"][k] for k in ("records","timed","median_ms","p95_ms")], [5,4,2,7])
            self.assertEqual([proxy["query"][k] for k in ("errors","uncertain","median_ms","p95_ms")], [1,1,None,None])
            self.assertEqual(data["sources"]["sky"][0]["median_ms"], 11)
            driver = data["sources"]["driver"][0]
            self.assertEqual((driver["records"],driver["median_ms"],driver["p95_ms"]), (21,11,20))
            self.assertEqual(data["handoffs"]["chooser_calls"], 2)

    def test_missing_is_unknown_and_no_database_is_created(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root/"dataset/evidence.sqlite"
            with self.assertRaises(ValueError):
                report(path)
            self.assertFalse(path.exists())
            build(root)
            data = report(path)
            self.assertEqual(data["status"],"partial")
            self.assertEqual(data["handoffs"]["measured"],0)
            self.assertIsNone(data["handoffs"]["model_actions"])
