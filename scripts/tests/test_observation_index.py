import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from observation_index import SOURCES, build
from godspeed_observation_capture import ObservationCapture


class Evidence(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root=Path(tmp.name)
        for sub in SOURCES.values():
            (self.root/sub).mkdir(parents=True,exist_ok=True)
        self.capture=ObservationCapture(self.root/"observations")
        self.dest=self.root/"dataset/evidence.sqlite"

    def test_workflow_requires_repeated_checks_and_no_failure(self):
        plan={"app":"Fixture","pin_window":True,"steps":[{"tool":"click","label":"Display"},
              {"tool":"click","label":"Advanced"}],"done_when":{"text":"Private destination"}}
        reply={"result":{"_meta":{"godspeed/delivery_state":"verified","godspeed/batch":{"completion":"verified"}}}}
        for expected in [0,1]:
            self.assertTrue(self.capture.record("batch",plan,reply,14,validated=True))
            self.assertEqual(build(self.root)["workflow_candidates"],expected)
        self.assertNotIn(b"Private destination",self.dest.read_bytes())
        self.capture.record("batch",plan,{"error":{"code":-1}},10)
        self.assertEqual(build(self.root)["workflow_candidates"],0)

    def test_receipt_not_acknowledgement(self):
        args={"app":"secret-app","goal":"private name","done_when":{"text":"confidential"}}
        response={"result":{"_meta":{"godspeed/delivery_state":"verified","godspeed/handoff":{"verified":1}}}}
        for valid in (False,True):
            self.assertTrue(self.capture.record("handoff",args,response,10,validated=valid))
        self.assertTrue(self.capture.record("handoff",args,{"error":{"code":-1}},10))
        for _ in range(2):
            self.assertEqual(build(self.root)["review_candidates"],1)
        db=sqlite3.connect(self.dest)
        self.addCleanup(db.close)
        self.assertEqual(db.execute("SELECT COUNT(*) FROM observations").fetchone()[0],3)
        self.assertEqual(self.dest.stat().st_mode & 0o777,0o600)
        self.assertNotIn(b"confidential",self.dest.read_bytes())

    def test_browser_is_metadata_only(self):
        reply={"result":{"structuredContent":{"planned_steps":1,"completed_steps":1,
               "passed_checks":["private"],"cleanup_confirmed":True}}}
        self.assertTrue(self.capture.record("browser_batch",{"steps":[{"label":"private"}]},reply,10,validated=True))
        self.assertTrue(self.capture.record("get_app_state",{"app":"X"},{"result":{"content":[
            {"type":"text","text":"App=X\\nWindow: X\\n0 text private"}]}},12))
        contents=next((self.root/"observations").glob("*.jsonl")).read_text()
        self.assertNotIn("private",contents)
        self.assertEqual(json.loads(contents.splitlines()[0])["passed_check_count"],1)
        self.assertEqual(build(self.root)["review_candidates"],0)

    def test_malformed_row_preserves_previous_index(self):
        source=self.root/"observations/codex/fake.jsonl"
        source.write_text(json.dumps({"method":"private","role":"private","ok":True,"seq":1})+"\n")
        build(self.root)
        prior=self.dest.read_bytes()
        self.assertNotIn(b"private",prior)
        source.write_text('{"partial":')
        with self.assertRaises(ValueError):build(self.root)
        self.assertEqual(prior,self.dest.read_bytes())
