import json
from pathlib import Path
import sqlite3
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

    def test_stage_sample_sizes_origins_and_attempted_refused_split(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            proxy = [{"tool":"browser_batch","ms":1,"stages":{"queue_ms":i,"infer_ms":10*i}} for i in [3,0,1,7]]
            proxy += [{"tool":"browser_batch","ms":1,"stages":{"queue_ms":100},"timeout_origin":"settle"},
                      {"tool":"browser_batch","ms":1,"timeout_origin":"settle"},
                      {"tool":"browser_batch","ms":1}]
            def handoff(category, ms, response="acknowledged"):
                return {"tool":"handoff","ms":ms,"response":response,"handoff_category":category}
            proxy += [handoff("verified",100), handoff("needs_host",300),
                      handoff("execution_error",900,"error"), handoff("guard_refusal",1,"error"),
                      handoff("malformed_request",3,"error"), handoff("already_satisfied",5),
                      {"tool":"handoff","ms":7777,"response":"error"}]
            driver = [{"event":"tool_call","tool":"click","admission_ms":i} for i in range(1,22)]
            driver += [{"event":"session_start","tool":"click","admission_ms":999}]
            for name, rows in (("observations", proxy), ("trajectories", driver)):
                (root/name).mkdir(parents=True)
                (root/name/"PRIVATE.jsonl").write_text("".join(json.dumps(r)+"\n" for r in rows))
            build(root)
            data = report(root/"dataset/evidence.sqlite")
            self.assertEqual(data["stages"]["proxy"], {"browser_batch": {
                "queue": {"n":5,"median_ms":3,"p95_ms":100},
                "infer": {"n":4,"median_ms":20,"p95_ms":70}}})
            self.assertEqual(data["stages"]["driver"], {"click": {"queue": {"n":21,"median_ms":11,"p95_ms":20}}})
            self.assertEqual(data["timeout_origins"], {"proxy": {"browser_batch": {"settle": 2}}, "driver": {}})
            outcomes = data["handoff_outcomes"]["proxy"]
            self.assertEqual(outcomes["categories"], {"already_satisfied":1,"execution_error":1,"guard_refusal":1,
                             "malformed_request":1,"needs_host":1,"verified":1})
            self.assertEqual(outcomes["uncategorized"], 1)
            self.assertEqual(outcomes["attempted"], {"n":3,"median_ms":300,"p95_ms":900,"errors":1})
            self.assertEqual(outcomes["refused"], {"n":2,"median_ms":2,"p95_ms":3})
            self.assertEqual(data["handoff_outcomes"]["driver"], {"categories": {}, "uncategorized": 0,
                             "attempted": {"n":0,"median_ms":None,"p95_ms":None,"errors":0},
                             "refused": {"n":0,"median_ms":None,"p95_ms":None}})
            self.assertNotIn("PRIVATE", json.dumps(data))

    def test_index_built_before_stage_tables_still_reads(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/"evidence.sqlite"
            db = sqlite3.connect(path)
            db.executescript("""
                CREATE TABLE observations(source TEXT, file_id TEXT, line INTEGER, group_id TEXT,
                  sequence INTEGER, kind TEXT, tool TEXT, role TEXT, route TEXT, ms INTEGER,
                  response TEXT, delivery TEXT, evidence TEXT, PRIMARY KEY(source,file_id,line)) WITHOUT ROWID;
                CREATE TABLE sources(name TEXT PRIMARY KEY, files INTEGER, records INTEGER,
                  latest_mtime INTEGER, skipped INTEGER, missing INTEGER);
                CREATE TABLE handoff_counts(file_id TEXT,line INTEGER,rules INTEGER,model INTEGER,
                  chooser INTEGER,recipe INTEGER,PRIMARY KEY(file_id,line)) WITHOUT ROWID;
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
                INSERT INTO meta VALUES ('schema_version','2'),('status','complete'),('built_at','5'),('skipped','0');
                INSERT INTO observations VALUES ('proxy','f',1,'g',1,'observation','handoff','unknown',
                  'native',40,'error','unknown','unreviewed');
            """)
            db.commit()
            db.close()
            data = report(path)
            self.assertEqual([data[k] for k in ("stages","timeout_origins","handoff_outcomes")], [None]*3)
            self.assertEqual(data["sources"]["proxy"][0]["median_ms"], 40)
            self.assertEqual(data["handoffs"]["measured"], 0)
