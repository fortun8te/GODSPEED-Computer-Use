import json
import os
import shutil
from pathlib import Path
import sqlite3
import sys
import tempfile
import time
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from observation_index import MAX_LINE_BYTES, SOURCES, build, digest
from godspeed_observation_capture import ObservationCapture


class Evidence(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for sub in SOURCES.values():
            (self.root / sub).mkdir(parents=True, exist_ok=True)
        self.capture = ObservationCapture(self.root / "observations")
        self.dest = self.root / "dataset/evidence.sqlite"

    def _write(self, sub, name, lines):
        folder = self.root / sub
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / name
        data = b""
        for line in lines:
            if isinstance(line, dict):
                line = json.dumps(line)
            if isinstance(line, str):
                line = line.encode()
            data += line if line.endswith(b"\n") else line + b"\n"
        path.write_bytes(data)
        return path

    def _receipt(self, **overrides):
        row = {"schema": 1, "tool": "batch", "response": "acknowledged", "delivery": "verified",
               "task_verification": "receipt_verified", "check_requested": True,
               "duration_ms": 10, "sequence": 1, "route": "native"}
        row.update(overrides)
        return row

    def _query(self, sql, params=()):
        db = sqlite3.connect(self.dest)
        try:
            return db.execute(sql, params).fetchall()
        finally:
            db.close()

    def test_workflow_requires_repeated_checks_and_no_failure(self):
        plan = {"app": "Fixture", "pin_window": True, "steps": [{"tool": "click", "label": "Display"},
                {"tool": "click", "label": "Advanced"}], "done_when": {"text": "Private destination"}}
        reply = {"result": {"_meta": {"godspeed/delivery_state": "verified", "godspeed/batch": {"completion": "verified"}}}}
        for expected in [0, 1]:
            self.assertTrue(self.capture.record("batch", plan, reply, 14, validated=True))
            self.assertEqual(build(self.root)["workflow_candidates"], expected)
        self.assertNotIn(b"Private destination", self.dest.read_bytes())
        self.capture.record("batch", plan, {"error": {"code": -1}}, 10)
        self.assertEqual(build(self.root)["workflow_candidates"], 0)

    def test_receipt_not_acknowledgement(self):
        args = {"app": "secret-app", "goal": "private name", "done_when": {"text": "confidential"}}
        response = {"result": {"_meta": {"godspeed/delivery_state": "verified", "godspeed/handoff": {"verified": 1}}}}
        for valid in (False, True):
            self.assertTrue(self.capture.record("handoff", args, response, 10, validated=valid))
        self.assertTrue(self.capture.record("handoff", args, {"error": {"code": -1}}, 10))
        for _ in range(2):
            self.assertEqual(build(self.root)["review_candidates"], 1)
        db = sqlite3.connect(self.dest)
        self.addCleanup(db.close)
        self.assertEqual(db.execute("SELECT COUNT(*) FROM observations").fetchone()[0], 3)
        self.assertEqual(self.dest.stat().st_mode & 0o777, 0o600)
        self.assertNotIn(b"confidential", self.dest.read_bytes())

    def test_browser_is_metadata_only(self):
        reply = {"result": {"structuredContent": {"planned_steps": 1, "completed_steps": 1,
               "passed_checks": ["private"], "cleanup_confirmed": True}}}
        self.assertTrue(self.capture.record("browser_batch", {"steps": [{"label": "private"}]}, reply, 10, validated=True))
        self.assertTrue(self.capture.record("get_app_state", {"app": "X"}, {"result": {"content": [
            {"type": "text", "text": "App=X\nWindow: X\n0 text private"}]}}, 12))
        contents = next((self.root / "observations").glob("*.jsonl")).read_text()
        self.assertNotIn("private", contents)
        self.assertEqual(json.loads(contents.splitlines()[0])["passed_check_count"], 1)
        self.assertEqual(build(self.root)["review_candidates"], 0)

    def test_sky_sessions_close_link_and_keep_failure_kinds(self):
        now = int(time.time() * 1000)
        thread = "a" * 64
        counts = {"schema": 1, "invoked": 1, "saved": 0, "dropped": 0, "uncovered": 0, "pending": 1, "errors": 0}
        folder = self.root / "coverage/sky"
        folder.mkdir(parents=True)
        opened = [{"method": "list_apps", "time": now}]
        for name, age in (("dead", 3_600_000), ("live", 1000)):
            (folder / f"{name}.json").write_text(json.dumps(
                {**counts, "open": opened, "codexThreadHash": thread, "updatedAt": now - age}))
        self._write(SOURCES["sky"], "old.jsonl", [
            {"seq": 1, "method": "click", "ok": False, "error": "timeout"},
            {"seq": 2, "method": "click", "ok": False, "error": "Private words"}])
        self._write(SOURCES["sky"], "stray.jsonl", [{"seq": 1, "method": "click", "ok": True}])
        (self.root / "coverage/sky-links.json").write_text(json.dumps({"old": "b" * 64, "stray": "Private words"}))
        build(self.root)
        path = self.root / "dataset/sky-sessions.json"
        saved = json.loads(path.read_text())
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        rows = {row["file_id"]: tuple(row[key] for key in ("thread_hash", "via", "pending", "interrupted", "open_method", "errors"))
                for row in saved["sessions"]}
        self.assertEqual(rows[digest("sky", "dead")], (thread, "recorded", 0, 1, "list_apps", 0))
        self.assertEqual(rows[digest("sky", "live")], (thread, "recorded", 1, 0, "list_apps", 0))
        self.assertEqual(rows[digest("sky", "old")], ("b" * 64, "time_match", 0, 0, None, 2))
        self.assertEqual(rows[digest("sky", "stray")][:2], (None, None))
        self.assertEqual(saved["failures"], {"timeout": 1, "unrecorded": 1})
        self.assertNotIn(b"Private words", self.dest.read_bytes() + path.read_bytes())

    def test_malformed_lines_are_quarantined_and_counted(self):
        self._write("observations/codex", "fake.jsonl", [
            {"method": "click", "ok": True, "seq": 1, "ms": 5, "target": "PRIVATE_MARKER"},
            '{"method":"PRIVATE_MARKER",',
            "",
            "[1,2]",
            '{"method":"click","method":"scroll","ok":true,"seq":5}',
            '{"method":"click","ok":true,"seq":6,"ms":NaN}',
            b"\xff\xfe{}",
            {"method": "scroll", "ok": False, "seq": 8, "ms": 7},
        ])
        result = build(self.root)
        self.assertEqual(result["sources"]["sky"]["records"], 2)
        self.assertEqual(result["sources"]["sky"]["skipped"], 6)
        self.assertEqual(result["status"], "partial")
        self.assertEqual(self._query("SELECT line,response FROM observations WHERE source='sky' ORDER BY line"),
                         [(1, "returned"), (8, "error")])
        self.assertEqual(self._query("SELECT value FROM meta WHERE key='skipped'"), [("6",)])
        self.assertNotIn(b"PRIVATE_MARKER", self.dest.read_bytes())

    def test_missing_sources_are_empty_on_fresh_install(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "fresh"
            before = int(time.time())
            result = build(root)
            after = int(time.time())
            self.assertEqual(result["review_candidates"], 0)
            self.assertEqual(result["status"], "partial")
            self.assertTrue(before <= result["built_at"] <= after)
            for name in SOURCES:
                self.assertEqual(result["sources"][name]["missing"], 1)
                self.assertEqual(result["sources"][name]["records"], 0)
            dest = root / "dataset/evidence.sqlite"
            self.assertEqual(dest.stat().st_mode & 0o777, 0o600)
            db = sqlite3.connect(dest)
            try:
                self.assertEqual(db.execute("SELECT value FROM meta WHERE key='schema_version'").fetchone(), ("2",))
                self.assertEqual(db.execute("SELECT COUNT(*) FROM observations").fetchone()[0], 0)
            finally:
                db.close()
            folder = root / "observations"
            folder.mkdir(parents=True)
            (folder / "one.jsonl").write_text(json.dumps(self._receipt()) + "\n")
            result = build(root)
            self.assertEqual(result["sources"]["proxy"]["records"], 1)
            self.assertEqual(result["sources"]["proxy"]["missing"], 0)
            self.assertEqual(result["sources"]["sky"]["missing"], 1)

    def test_shrink_to_empty_preserves_previous_index(self):
        source = self._write("observations", "session.jsonl", [self._receipt()])
        build(self.root)
        prior = self.dest.read_bytes()
        shutil.rmtree(self.root / "observations")
        with self.assertRaises(ValueError):
            build(self.root)
        self.assertEqual(prior, self.dest.read_bytes())
        source.parent.mkdir(parents=True)
        source.write_text(json.dumps(self._receipt()) + "\n")
        build(self.root)
        prior = self.dest.read_bytes()
        source.write_bytes(b"")
        with self.assertRaises(ValueError):
            build(self.root)
        self.assertEqual(prior, self.dest.read_bytes())

    def test_unsafe_paths_preserve_previous_index(self):
        source = self._write("observations", "session.jsonl", [self._receipt()])
        build(self.root)
        prior = self.dest.read_bytes()
        shutil.rmtree(self.root / "observations")
        (self.root / "observations").write_text("not a directory")
        with self.assertRaises(ValueError):
            build(self.root)
        self.assertEqual(prior, self.dest.read_bytes())
        (self.root / "observations").unlink()
        source.parent.mkdir(parents=True)
        source.write_text(json.dumps(self._receipt()) + "\n")
        learning = self.root / "learning"
        learning.rename(self.root / "learning-real")
        learning.symlink_to(self.root / "learning-real", target_is_directory=True)
        with self.assertRaises(ValueError):
            build(self.root)
        self.assertEqual(prior, self.dest.read_bytes())
        learning.unlink()
        (self.root / "learning-real").rename(learning)
        build(self.root)
        prior = self.dest.read_bytes()
        target = self.root / "elsewhere.txt"
        target.write_bytes(b"TARGET_MARKER")
        self.dest.unlink()
        self.dest.symlink_to(target)
        with self.assertRaises(ValueError):
            build(self.root)
        self.assertEqual(b"TARGET_MARKER", target.read_bytes())
        self.assertTrue(self.dest.is_symlink())
        self.dest.unlink()
        build(self.root)
        prior = self.dest.read_bytes()
        outside = self.root / "outside.jsonl"
        outside.write_text(json.dumps(self._receipt(sequence=2)) + "\n")
        (self.root / "observations/link.jsonl").symlink_to(outside)
        with self.assertRaises(ValueError):
            build(self.root)
        self.assertEqual(prior, self.dest.read_bytes())

    def test_evidence_requires_every_receipt_gate(self):
        def variant(**overrides):
            return self._receipt(sequence=overrides.pop("sequence", 1), **overrides)

        rows = [
            self._receipt(sequence=1),
            self._receipt(sequence=2, tool="handoff", delivery="not_sent",
                          task_verification="already_satisfied"),
            variant(sequence=3, check_requested=False),
            variant(sequence=4, check_requested="true"),
            variant(sequence=5, schema=2),
            variant(sequence=6, schema=True),
            variant(sequence=7, response="error"),
            variant(sequence=8, delivery="acknowledged"),
            variant(sequence=9, task_verification="not_checked"),
            variant(sequence=10, tool="handoff", task_verification="already_satisfied"),
            variant(sequence=11, tool="batch", delivery="not_sent",
                    task_verification="already_satisfied"),
            variant(sequence=12, tool="click"),
            variant(sequence=13, delivery="yes"),
            variant(sequence=15, route="mixed"),
            variant(sequence=16, route="ardia"),
        ]
        missing_schema = self._receipt(sequence=14)
        del missing_schema["schema"]
        rows.append(missing_schema)
        self._write("observations", "session.jsonl", rows)
        self._write("observations/codex", "sky.jsonl",
                    [{"method": "click", "ok": True, "seq": 1, "ms": 3}])
        self._write("trajectories", "driver.jsonl",
                    [{"event": "tool_call", "tool": "click", "is_error": False, "sequence": 1}])
        result = build(self.root)
        self.assertEqual(result["review_candidates"], 2)
        self.assertEqual(dict(self._query("SELECT evidence,COUNT(*) FROM observations GROUP BY evidence")),
                         {"receipt_verified": 1, "already_satisfied": 1, "unreviewed": len(rows) - 2 + 2})
        self.assertEqual(self._query("SELECT evidence FROM observations WHERE source IN ('sky','driver')"
                                     " ORDER BY source"), [("unreviewed",), ("unreviewed",)])

    def test_first_valid_field_fallbacks(self):
        self._write("observations", "session.jsonl", [
            self._receipt(duration_ms="bad", ms=7, delivery="yes",
                          delivery_state="verified", sequence="bad", seq=9)])
        self._write("trajectories", "driver.jsonl", [
            {"event": "yes", "kind": "tool_call", "tool": "click", "sequence": "bad",
             "seq": 3, "is_error": False, "duration_ms": "bad", "latency_ms": 11}])
        build(self.root)
        self.assertEqual(self._query("SELECT evidence,ms,sequence,delivery FROM observations"
                                     " WHERE source='proxy'"),
                         [("receipt_verified", 7, 9, "verified")])
        self.assertEqual(self._query("SELECT kind,sequence,ms,response FROM observations"
                                     " WHERE source='driver'"),
                         [("tool_call", 3, 11, "returned")])

    def test_navigation_key_must_be_hex_digest(self):
        rows = [self._receipt(sequence=n, navigation_key="PRIVATE_DESTINATION") for n in (1, 2, 3)]
        self._write("observations", "session.jsonl", rows)
        result = build(self.root)
        self.assertEqual(result["workflow_candidates"], 0)
        self.assertEqual(result["review_candidates"], 3)
        self.assertNotIn(b"PRIVATE_DESTINATION", self.dest.read_bytes())
        key = "0123456789abcdef01234567"
        rows = []
        for n in (1, 2):
            row = self._receipt(sequence=n, navigation_key=key)
            del row["duration_ms"]
            rows.append(row)
        self._write("observations", "session.jsonl", rows)
        result = build(self.root)
        self.assertEqual(result["workflow_candidates"], 1)
        self.assertEqual(self._query("SELECT repeats,total_ms FROM workflow_candidates"), [(2, 0)])
        rows.append(self._receipt(sequence=3, response="error", navigation_key=key))
        self._write("observations", "session.jsonl", rows)
        self.assertEqual(build(self.root)["workflow_candidates"], 0)

    def test_corrupt_previous_index_self_heals_only_with_data(self):
        source = self._write("observations", "session.jsonl", [self._receipt()])
        build(self.root)
        self.dest.write_bytes(b"PRIVATE_GARBAGE_NOT_SQLITE")
        garbage = self.dest.read_bytes()
        source.write_bytes(b"")
        with self.assertRaises(ValueError):
            build(self.root)
        self.assertEqual(garbage, self.dest.read_bytes())
        source.write_text(json.dumps(self._receipt()) + "\n")
        build(self.root)
        self.assertEqual(self._query("SELECT value FROM meta WHERE key='previous_index'"), [("unreadable",)])
        self.assertEqual(self._query("SELECT COUNT(*) FROM observations"), [(1,)])
        self.assertEqual(self._query("PRAGMA integrity_check"), [("ok",)])

    def test_oversize_line_skipped_following_lines_keep_numbers(self):
        good = json.dumps(self._receipt()).encode()
        oversize = b'{"tool":"click","pad":"' + b"x" * MAX_LINE_BYTES + b'"}'
        path = self.root / "observations/big.jsonl"
        path.write_bytes(good + b"\n" + oversize + b"\n" + good + b"\n")
        result = build(self.root)
        self.assertEqual(result["sources"]["proxy"]["records"], 2)
        self.assertEqual(result["sources"]["proxy"]["skipped"], 1)
        self.assertEqual(self._query("SELECT line FROM observations WHERE source='proxy' ORDER BY line"),
                         [(1,), (3,)])

    def test_learning_episode_grouping_bounds(self):
        episode = "12345678-1234-5678-1234-567812345678"
        self._write("learning", "ep-a.jsonl", [{"kind": "step", "episode_id": episode}])
        self._write("learning", "ep-b.jsonl", [{"kind": "step", "episode_id": episode}])
        self._write("learning", "ep-c.jsonl", [{"kind": "step", "episode_id": 42}])
        self._write("learning", "ep-d.jsonl", [{"kind": "step", "episode_id": "x" * 200}])
        build(self.root)
        groups = {}
        for file_id, group_id in self._query("SELECT file_id,group_id FROM observations WHERE source='learning'"):
            groups[file_id] = group_id
        self.assertEqual(groups[digest("learning", "ep-a")], groups[digest("learning", "ep-b")])
        self.assertNotEqual(groups[digest("learning", "ep-a")], digest("learning", "ep-a"))
        self.assertEqual(groups[digest("learning", "ep-c")], digest("learning", "ep-c"))
        self.assertEqual(groups[digest("learning", "ep-d")], digest("learning", "ep-d"))

    def test_duplicate_sequences_cannot_create_a_workflow(self):
        row = self._receipt(navigation_key="a"*24)
        self._write("observations", "session.jsonl", [row, row])
        self.assertEqual(build(self.root)["workflow_candidates"], 0)

    def test_handoff_accounting_separates_calls_from_success(self):
        counts = dict(rules=2, model=1, chooser=3, recipe=0, private="PRIVATE_LABEL")
        for value in (counts, dict(counts, model=True), dict(counts, recipe=2), dict(counts, chooser="3")):
            reply = {"result":{"_meta":{"godspeed/handoff": value}}}
            self.capture.record("handoff", {"goal":"PRIVATE_LABEL"}, reply, 10)
        self.assertEqual(build(self.root)["review_candidates"], 0)
        self.assertEqual(self._query("SELECT rules,model,chooser,recipe FROM handoff_counts"), [(2,1,3,0)])
        self.assertNotIn(b"PRIVATE_LABEL", self.dest.read_bytes())
        self.assertNotIn("PRIVATE_LABEL", next((self.root/"observations").glob("*.jsonl")).read_text())

    def test_stages_and_outcomes_are_projected_from_proxy_and_driver(self):
        self._write("observations", "session.jsonl", [
            self._receipt(tool="handoff", stages={"queue_ms": 1.6, "infer_ms": 20, "note": "PRIVATE"},
                          timeout_origin="model", handoff_category="verified"),
            self._receipt(stages={"queue_ms": "PRIVATE", "infer_ms": True, "settle_ms": -1,
                                  "verify_ms": 86_400_001, "model_load_ms": float("1e308")},
                          timeout_origin="PRIVATE", handoff_category="verified"),
            '{"tool":"handoff","stages":{"queue_ms":1e999},"handoff_category":"PRIVATE"}',
            self._receipt(tool="click", timeout_origin="host", stages="PRIVATE", admission_ms=9),
        ])
        driver = {"event": "tool_call", "tool": "click", "is_error": False}
        self._write("trajectories", "driver.jsonl", [
            dict(driver, admission_ms=12.4),
            dict(driver, admission_ms=12, stages={"queue_ms": 3, "verify_ms": 8}),
            dict(driver, admission_ms=7, stages={"queue_ms": "PRIVATE"}),
            dict(driver, admission_ms=True),
            dict(driver, tool="handoff", handoff_category="needs_host"),
        ])
        self._write("observations/codex", "sky.jsonl",
                    [{"method": "click", "ok": True, "stages": {"queue_ms": 1}}])
        build(self.root)
        columns = "line,queue_ms,model_load_ms,infer_ms,settle_ms,verify_ms,timeout_origin"
        self.assertEqual(self._query("SELECT " + columns + " FROM stages WHERE source='proxy' ORDER BY line"),
                         [(1, 2, None, 20, None, None, "model"), (4, None, None, None, None, None, "host")])
        self.assertEqual(self._query("SELECT " + columns + " FROM stages WHERE source='driver' ORDER BY line"),
                         [(1, 12, None, None, None, None, None), (2, 3, None, None, None, 8, None),
                          (3, 7, None, None, None, None, None)])
        self.assertEqual(self._query("SELECT DISTINCT source FROM stages ORDER BY source"),
                         [("driver",), ("proxy",)])
        self.assertEqual(self._query("SELECT source,line,category FROM handoff_outcomes ORDER BY source"),
                         [("driver", 5, "needs_host"), ("proxy", 1, "verified")])
        self.assertEqual(self._query("SELECT key,value FROM meta WHERE key LIKE 'schema%' ORDER BY key"),
                         [("schema_minor", "2"), ("schema_version", "2")])
        self.assertNotIn(b"PRIVATE", self.dest.read_bytes())

    def test_pending_journal_preserves_both_files(self):
        build(self.root)
        prior = self.dest.read_bytes()
        sidecar = Path(str(self.dest) + "-journal")
        sidecar.write_bytes(b"pending")
        with self.assertRaisesRegex(ValueError, "sidecar"):
            build(self.root)
        self.assertEqual(self.dest.read_bytes(), prior)
        self.assertEqual(sidecar.read_bytes(), b"pending")

    def test_freshness_metadata(self):
        source = self._write("observations", "session.jsonl", [self._receipt()])
        os.utime(source, (1_700_000_000, 1_700_000_000))
        before = int(time.time())
        result = build(self.root)
        after = int(time.time())
        self.assertEqual(result["sources"]["proxy"]["latest_mtime"], 1_700_000_000)
        self.assertTrue(before <= result["built_at"] <= after)
        self.assertEqual(result["status"], "complete")
        self.assertEqual(self._query("SELECT value FROM meta WHERE key='built_at'"),
                         [(str(result["built_at"]),)])
        self.assertEqual(self._query("SELECT skipped,missing FROM sources WHERE name='proxy'"), [(0, 0)])
        self.assertEqual(self._query("PRAGMA integrity_check"), [("ok",)])


if __name__ == "__main__":
    unittest.main()
