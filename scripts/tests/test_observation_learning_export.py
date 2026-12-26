import json
from pathlib import Path
import sqlite3
import stat
import sys
import tempfile
import unittest
from uuid import UUID

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from observation_index import SOURCES, build, digest
from observation_learning_export import _collect, collect, write_examples


class ObservationLearningExport(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for name in SOURCES.values():
            (self.root / name).mkdir(parents=True, exist_ok=True)
        self.index = self.root / "dataset/evidence.sqlite"

    def write(self, source, rows):
        path = self.root / SOURCES[source] / "PRIVATE_FILENAME.jsonl"
        path.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")

    def receipt(self, **overrides):
        return {
            "schema": 1,
            "route": "native",
            "tool": "batch",
            "response": "acknowledged",
            "delivery": "verified",
            "task_verification": "receipt_verified",
            "check_requested": True,
            "goal": "PRIVATE_TEXT",
            "visible_state": "PRIVATE_WINDOW",
            **overrides,
        }

    def test_requires_index_verified_receipt_and_deduplicates_shape(self):
        self.write("proxy", [
            self.receipt(duration_ms=10), self.receipt(duration_ms=900),
            self.receipt(check_requested=False), self.receipt(schema=True),
            self.receipt(delivery="acknowledged"), self.receipt(route="mixed"),
            self.receipt(tool="browser_batch", route="ardia", passed_check_count=4, cleanup_confirmed=True),
        ])
        self.write("driver", [self.receipt(event="tool_call", is_error=False)])
        self.write("sky", [self.receipt(method="batch", ok=True)])
        self.write("learning", [{"kind": "choice_outcome", "readback": "goal_verified"}])
        build(self.root)
        original = self.index.read_bytes()
        rows, summary = collect(self.index)
        self.assertEqual(self.index.read_bytes(), original)
        self.assertEqual(summary["source_rows"], {"verified": 2})
        self.assertEqual(summary["omitted"], {"insufficient_evidence": 5})
        self.assertEqual(len(rows), 1)
        row = rows[0]
        self.assertEqual(row["support"], 2)
        self.assertEqual(row["provenance"], {
            "source": "proxy", "file_ref": digest("workflow-review-v1", digest("proxy", "PRIVATE_FILENAME")),
            "line": 1,
        })
        self.assertNotIn("PRIVATE", json.dumps(rows))
        self.assertEqual(collect(self.index), (rows, summary))

    def test_marks_outcomes_without_crediting_a_chooser_for_completion(self):
        model_route = {"rules": 0, "model": 1, "chooser": 2, "recipe": 0}
        self.write("proxy", [
            self.receipt(tool="handoff", delivery="not_sent", task_verification="already_satisfied",
                         handoff_category="already_satisfied",
                         handoff_counts={"rules": 0, "model": 0, "chooser": 0, "recipe": 0}),
            self.receipt(tool="handoff", handoff_category="verified", handoff_counts=model_route),
            self.receipt(tool="handoff", handoff_category="needs_host", delivery="not_sent",
                         handoff_counts={**model_route, "model": 0, "chooser": 1}),
            self.receipt(tool="handoff", handoff_category="needs_host", delivery="outcome_unknown"),
            self.receipt(tool="handoff", handoff_category="verified", delivery="not_sent"),
            self.receipt(tool="handoff", handoff_category="needs_host"),
            self.receipt(tool="handoff", handoff_category="guard_refusal", delivery="not_sent",
                         handoff_counts={**model_route, "chooser": True}),
            self.receipt(tool="browser_batch", route="ardia", response="error", delivery="not_sent"),
            self.receipt(tool="browser_batch", route="ardia", response="error", delivery="unknown"),
            self.receipt(route="mixed", response="error", delivery="acknowledged"),
        ])
        build(self.root)
        rows, summary = collect(self.index)
        self.assertEqual(summary["source_rows"], {"already_satisfied": 1, "verified": 1,
                                                  "abstained": 2, "reconcile": 2, "error": 1})
        self.assertEqual(summary["measured_routing_examples"], 3)
        self.assertEqual(summary["chooser_examples"], 2)
        by_line = {row["provenance"]["line"]: row for row in rows}
        self.assertEqual(by_line[2]["routing"], {"rules": "none", "model": "once",
                                                "chooser": "multiple", "recipe": "none"})
        self.assertEqual(by_line[3]["evidence"], "needs_host")
        self.assertIsNone(by_line[7]["routing"])
        self.assertEqual(by_line[8]["evidence"], "reported_not_sent")
        self.assertEqual(by_line[10]["outcome"], "reconcile")

    def test_ignores_out_of_schema_provenance(self):
        self.write("proxy", [self.receipt()])
        build(self.root)
        with sqlite3.connect(self.index) as db:
            db.execute("UPDATE observations SET file_id='PRIVATE_FILENAME'")
        rows, summary = collect(self.index)
        self.assertEqual(rows, [])
        self.assertEqual(summary["omitted"], {"invalid_provenance": 1})

    def test_partially_corrupted_index_cannot_emit_arbitrary_strings(self):
        self.write("proxy", [self.receipt(), self.receipt(), self.receipt()])
        build(self.root)
        hex_secret = "deadbeef" * 4
        with sqlite3.connect(self.index) as db:
            db.execute("UPDATE observations SET file_id=? WHERE line=1", (hex_secret,))
            db.execute("UPDATE observations SET route='PRIVATE_ROUTE' WHERE line=2")
            db.execute("UPDATE observations SET tool='PRIVATE_TOOL' WHERE line=3")
        rows, summary = collect(self.index)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["provenance"]["file_ref"], digest("workflow-review-v1", hex_secret))
        exported = json.dumps([rows, summary])
        self.assertNotIn(hex_secret, exported)
        self.assertNotIn("PRIVATE", exported)

    def test_omits_contradictory_receipts_and_route_counters(self):
        self.write("proxy", [
            self.receipt(tool="handoff", handoff_category="verified",
                         handoff_counts={"rules": 0, "model": 1, "chooser": 0, "recipe": 0}),
            self.receipt(tool="handoff", handoff_category="already_satisfied", delivery="not_sent",
                         task_verification="already_satisfied",
                         handoff_counts={"rules": 1, "model": 0, "chooser": 0, "recipe": 0}),
            self.receipt(tool="handoff", handoff_category="guard_refusal", delivery="not_sent",
                         handoff_counts={"rules": 0, "model": 0, "chooser": 0, "recipe": 1}),
            self.receipt(tool="handoff", handoff_category="guard_refusal", delivery="not_sent"),
            self.receipt(), self.receipt(), self.receipt(),
        ])
        build(self.root)
        with sqlite3.connect(self.index) as db:
            db.execute("UPDATE handoff_outcomes SET category='PRIVATE_OUTCOME' WHERE line=4")
            db.execute("UPDATE observations SET route='mixed' WHERE line=5")
            db.execute("UPDATE observations SET response='error' WHERE line=6")
        rows, summary = collect(self.index)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["provenance"]["line"], 7)
        self.assertEqual(summary["omitted"], {"insufficient_evidence": 6})

    def test_export_is_private_and_refuses_existing_file_and_symlink(self):
        self.write("proxy", [self.receipt()])
        build(self.root)
        rows, _ = collect(self.index)
        output = self.root / "export.jsonl"
        write_examples(output, rows)
        self.assertEqual(stat.S_IMODE(output.stat().st_mode), 0o600)
        self.assertEqual([json.loads(line) for line in output.read_text().splitlines()], rows)
        symlink = self.root / "link.jsonl"
        symlink.symlink_to(output)
        for path in (output, symlink):
            with self.assertRaises(FileExistsError):
                write_examples(path, [])
        self.assertTrue(output.read_text())

    def test_interruption_never_publishes_a_partial_export(self):
        def interrupted():
            yield {"schema": 1}
            raise KeyboardInterrupt

        output = self.root / "interrupted.jsonl"
        before = set(self.root.iterdir())
        with self.assertRaises(KeyboardInterrupt):
            write_examples(output, interrupted())
        self.assertEqual(set(self.root.iterdir()), before)

    def chooser(self, case):
        scope = {"run_id": "PRIVATE_RUN", "episode_id": str(UUID(int=1)), "decision_id": str(UUID(int=case))}
        return [
            dict(scope, kind="choose", outcome="act", options=[{"id": "a", "text": "PRIVATE_OPTION"}],
                 probabilities={"a": 0.9, "none": 0.1}, view="PRIVATE_VIEW", model="PRIVATE_MODEL"),
            dict(scope, kind="step", tool="click", delivery_state="acknowledged", target_label="PRIVATE_TARGET"),
            dict(scope, kind="choice_outcome", disposition="attempted", selected_option_id="a",
                 delivery_state="acknowledged", readback="goal_verified"),
        ]

    def test_chooser_review_is_separate_and_has_no_raw_context(self):
        verified = self.chooser(3)
        changed = self.chooser(4)
        changed[2]["readback"] = "changed"
        abstained = self.chooser(5)
        abstained[0].update(outcome="abstain", probabilities={"a": 0.1, "none": 0.9})
        abstained[2] = {key: value for key, value in abstained[2].items()
                        if key in {"kind", "run_id", "episode_id", "decision_id"}}
        abstained[2]["disposition"] = "escalated"
        timeout = self.chooser(6)
        timeout[0].update(outcome="timeout")
        timeout[2] = {**abstained[2], "decision_id": timeout[0]["decision_id"]}
        self.write("learning", verified + changed + [abstained[0], abstained[2], timeout[0], timeout[2]])
        self.assertEqual(build(self.root)["chooser_reviews"], 4)
        rows, summary, chooser_rows = _collect(self.index)
        self.assertEqual(rows, [])
        self.assertEqual(summary["chooser_reviews"]["source_rows"],
                         {"verified": 1, "unverified": 1, "abstained": 1, "error": 1})
        self.assertNotIn("PRIVATE", json.dumps(chooser_rows))
        self.assertNotIn(b"PRIVATE", self.index.read_bytes())
        self.assertNotIn(verified[0]["decision_id"], json.dumps(chooser_rows))

    def test_chooser_rejects_duplicate_wrong_scope_option_and_delivery(self):
        duplicate = self.chooser(5)
        wrong_scope = self.chooser(6)
        wrong_scope[1]["run_id"] = "ANOTHER_RUN"
        wrong_option = self.chooser(7)
        wrong_option[2]["selected_option_id"] = "b"
        wrong_delivery = self.chooser(8)
        wrong_delivery[1]["delivery_state"] = "verified"
        tied = self.chooser(9)
        tied[0].update(options=[{"id": "a"}, {"id": "b"}], probabilities={"a": 0.9, "b": 0.9, "none": 0.1})
        false_goal = self.chooser(10)
        false_goal[1]["delivery_state"] = false_goal[2]["delivery_state"] = "not_sent"
        reversed_order = self.chooser(11)[::-1]
        self.write("learning", [duplicate[0]] + duplicate + wrong_scope + wrong_option + wrong_delivery
                   + tied + false_goal + reversed_order)
        self.assertEqual(build(self.root)["chooser_reviews"], 0)
        self.assertEqual(_collect(self.index)[2], [])

    def test_old_index_has_no_chooser_evidence(self):
        self.write("proxy", [self.receipt()])
        build(self.root)
        with sqlite3.connect(self.index) as db:
            db.execute("DROP TABLE chooser_reviews")
            db.execute("UPDATE meta SET value='1' WHERE key='schema_minor'")
        rows, summary, chooser_rows = _collect(self.index)
        self.assertEqual(len(rows), 1)
        self.assertIsNone(summary["chooser_reviews"])
        self.assertIsNone(chooser_rows)


if __name__ == "__main__":
    unittest.main()
