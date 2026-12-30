import importlib.util
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

path = Path(__file__).resolve().parents[1] / "godspeed_observation_capture.py"
spec = importlib.util.spec_from_file_location("godspeed_observation_capture", path)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class CaptureTests(unittest.TestCase):
    def test_links_observations_while_redacting_typed_and_field_values(self):
        with tempfile.TemporaryDirectory() as tmp:
            capture = module.ObservationCapture(tmp, metadata_only=False)
            before = {"result": {"content": [{"type": "text", "text": "App=private.app\nWindow: secret document\n0 standard window secret\n  1 button Alice's bank\n  2 text field private message"}]}}
            after = {"result": {"content": [{"type": "text", "text": "App=private.app\nWindow: secret document\n0 standard window secret\n  1 button Alice's bank\n  2 text field changed value"}]}}
            ack = {"result": {"content": [{"type": "text", "text": "ok"}]}}
            capture.record("get_app_state", {"app": "private.app"}, before, 1)
            capture.record("set_value", {"app": "private.app", "label": "field", "value": "hunter2"}, ack, 2)
            capture.record("get_app_state", {"app": "private.app"}, after, 3)
            file = next(Path(tmp).glob("*.jsonl"))
            contents = file.read_text()
            for secret in ("hunter2", "private message", "changed value"):
                self.assertNotIn(secret, contents)
            rows = [json.loads(line) for line in contents.splitlines()]
            self.assertIn("Alice's bank", rows[0]["visible_state"])
            self.assertEqual(rows[1]["prior_observation"], 1)
            self.assertEqual(rows[2]["after_action"], 2)
            self.assertTrue(rows[2]["view_changed"])
            self.assertEqual(rows[0]["roles"], {"button": 1, "standard_window": 1, "text_field": 1})
            self.assertTrue(all(row["task_verification"] == "not_checked" for row in rows))
            self.assertEqual(file.stat().st_mode & 0o777, 0o600)

    def test_secure_window_and_clipboard_never_record_content(self):
        with tempfile.TemporaryDirectory() as tmp:
            capture = module.ObservationCapture(tmp, metadata_only=False)
            state = {"result": {"content": [{"type": "text", "text": "App=x\nWindow: test\n0 secure text field secret"}]}}
            capture.record("get_app_state", {"app": "x"}, state, 1)
            capture.record("clipboard", {"text": "my secret"}, {"result": {}}, 1)
            state["result"]["content"][0]["text"] = "App=x\nWindow: test\n0 text my secret"
            capture.record("get_app_state", {"app": "x"}, state, 1)
            rows = [json.loads(line) for line in next(Path(tmp).glob("*.jsonl")).read_text().splitlines()]
            self.assertTrue(rows[0]["content_omitted"])
            self.assertTrue(rows[2]["content_omitted"])
            self.assertNotIn("my secret", json.dumps(rows))

    def test_batch_input_echoes_and_image_payloads_are_not_saved(self):
        with tempfile.TemporaryDirectory() as tmp:
            capture = module.ObservationCapture(tmp, metadata_only=False)
            capture.record("batch", {"app": "x", "steps": [{"tool": "type_text", "text": "a typed secret"}]}, {"result": {}}, 1)
            state = {"result": {"content": [{"type": "text", "text": "App=x\nWindow: test\n0 text a typed secret"}, {"type": "image", "data": "image_payload"}]}}
            capture.record("get_app_state", {"app": "x"}, state, 1)
            text = next(Path(tmp).glob("*.jsonl")).read_text()
            self.assertNotIn("a typed secret", text)
            self.assertNotIn("image_payload", text)
            self.assertTrue(json.loads(text.splitlines()[-1])["content_omitted"])

    def test_full_capture_directory_preserves_existing_records(self):
        with tempfile.TemporaryDirectory() as tmp:
            old = Path(tmp) / "existing.jsonl"
            old.write_text("already recorded\n")
            capture = module.ObservationCapture(tmp, directory_max_bytes=1)
            self.assertFalse(capture.record("click", {"app": "x"}, {"result": {}}, 1))
            self.assertFalse(capture.record("click", {"app": "x"}, {"result": {}}, 1))
            self.assertEqual(old.read_text(), "already recorded\n")
            self.assertEqual(len(list(Path(tmp).glob("*.jsonl"))), 1)

    def test_failed_and_unobserved_actions_are_not_success(self):
        with tempfile.TemporaryDirectory() as tmp:
            capture = module.ObservationCapture(tmp, metadata_only=False)
            capture.record("click", {"app": "example", "label": "private"}, {"result": {"isError": True}}, 4)
            rows = [json.loads(line) for line in next(Path(tmp).glob("*.jsonl")).read_text().splitlines()]
            self.assertEqual(rows[0]["response"], "error")
            self.assertEqual(rows[0]["task_verification"], "not_checked")
            self.assertIsNone(rows[0]["prior_observation"])


    def test_metadata_only_omits_text_and_labels_but_keeps_receipts(self):
        with tempfile.TemporaryDirectory() as tmp:
            capture = module.ObservationCapture(tmp, metadata_only=True)
            state = {"result": {"content": [{"type": "text", "text": "App=private.app\nWindow: secret document\n0 standard window secret\n  1 button Alice's bank"}]}}
            capture.record("get_app_state", {"app": "private.app"}, state, 1)
            capture.record("click", {"app": "private.app", "label": "Alice's bank"}, {"result": {}}, 1)
            plan = {"app": "Fixture", "pin_window": True, "steps": [{"tool": "click", "label": "Display"}, {"tool": "click", "label": "Advanced"}], "done_when": {"text": "Private destination"}}
            reply = {"result": {"_meta": {"godspeed/delivery_state": "verified", "godspeed/batch": {"completion": "verified"}}}}
            capture.record("batch", plan, reply, 14, validated=True)
            raw = next(Path(tmp).glob("*.jsonl")).read_text()
            for private in ("Alice's bank", "Display", "Advanced", "Private destination", "secret document"):
                self.assertNotIn(private, raw)
            rows = [json.loads(line) for line in raw.splitlines()]
            self.assertTrue(all(row["content_mode"] == "metadata_only" for row in rows))
            self.assertTrue(all("visible_state" not in row for row in rows))
            self.assertTrue(rows[0]["content_omitted"])
            self.assertEqual(rows[0]["roles"], {"button": 1, "standard_window": 1})
            self.assertNotIn("target_label", rows[1])
            self.assertIn("target_session_key", rows[1])
            self.assertIn("navigation_key", rows[2])
            self.assertEqual(rows[2]["task_verification"], "receipt_verified")
            self.assertEqual([step["tool"] for step in rows[2]["requested_steps"]], ["click", "click"])
            self.assertTrue(all("target_label" not in step for step in rows[2]["requested_steps"]))
            self.assertIsNone(capture.safe_label("Display"))
            self.assertIsNone(capture.filtered_state(state["result"]["content"][0]["text"]))

    def test_default_and_invalid_configuration_keep_only_metadata(self):
        for config in ({}, {"GODSPEED_CAPTURE_METADATA_ONLY":"typo"}):
            with mock.patch.dict(os.environ, config, clear=True), tempfile.TemporaryDirectory() as tmp:
                capture = module.ObservationCapture(tmp)
                self.assertTrue(capture.metadata_only)
                capture.record("click", {"app":"Private", "label":"Private"}, {"result":{}}, 10)
                self.assertNotIn("Private", next(Path(tmp).glob("*.jsonl")).read_text())

    def test_metadata_only_env_config(self):
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.dict(os.environ, {"GODSPEED_CAPTURE_METADATA_ONLY": "1"}):
                self.assertTrue(module.ObservationCapture(tmp).metadata_only)
                self.assertFalse(module.ObservationCapture(tmp, metadata_only=False).metadata_only)
            with mock.patch.dict(os.environ, {"GODSPEED_CAPTURE_METADATA_ONLY": "0"}):
                self.assertFalse(module.ObservationCapture(tmp).metadata_only)
                self.assertTrue(module.ObservationCapture(tmp, metadata_only=True).metadata_only)
            with mock.patch.dict(os.environ, {"GODSPEED_CAPTURE_METADATA_ONLY": "yes"}):
                self.assertTrue(module.ObservationCapture(tmp).metadata_only)

    def test_input_echo_aliases_and_nested_values_suspend_content(self):
        cases = [
            ("press_key", {"key": "Control+V"}, "paste chord secret"),
            ("press_key", {"key": "shift+a"}, "shift chord secret"),
            ("press_key", {"keys": ["h", "i"]}, "keys list secret"),
            ("set_value", {"value": ["nested list secret"]}, "nested list secret"),
            ("batch", {"steps": [{"text": "tool-less secret"}]}, "tool-less secret"),
            ("batch", {"steps": [{"tool": "type_text", "string": "alias field secret"}]}, "alias field secret"),
            ("batch", {"steps": [{"tool": "write", "content": "write alias secret"}]}, "write alias secret"),
        ]
        for tool, args, secret in cases:
            with self.subTest(tool=tool, args=args):
                with tempfile.TemporaryDirectory() as tmp:
                    capture = module.ObservationCapture(tmp, metadata_only=False)
                    clean = {"result": {"content": [{"type": "text", "text": "App=x\nWindow: t\n0 button Keeper"}]}}
                    capture.record("get_app_state", {"app": "x"}, clean, 1)
                    capture.record(tool, dict(args, app="x"), {"result": {}}, 1)
                    echo = {"result": {"content": [{"type": "text", "text": "App=x\nWindow: t\n0 text " + secret}]}}
                    capture.record("get_app_state", {"app": "x"}, echo, 1)
                    raw = next(Path(tmp).glob("*.jsonl")).read_text()
                    self.assertNotIn(secret, raw)
                    rows = [json.loads(line) for line in raw.splitlines()]
                    self.assertIn("Keeper", rows[0]["visible_state"])
                    self.assertTrue(rows[2]["content_omitted"])

    def test_every_step_spelling_the_driver_reads_suspends_content(self):
        typed = [
            {"steps": [{"type_text": {"text": "x"}}]}, {"steps": [{"type_text": "x"}]}, {"steps": [{"type": "x"}]},
            {"steps": [{"tool": "type_text", "args": {"text": "x"}}]},
            {"steps": [{"name": "set_value", "arguments": {"label": "Name", "value": "x"}}]},
            {"steps": [{"tool": "batch", "steps": [{"tool": "type_text", "text": "x"}]}]},
            {"actions": [{"tool": "type_text", "text": "x"}]}, {"steps": '[{"tool":"type_text","text":"x"}]'},
            {"steps": [{"tool": "click", "label": "Next"}] * 1200 + [{"tool": "type_text", "text": "x"}]},
            {"steps": [{"tool": "press_key", "args": {"key": "a"}}]},
        ]
        for args in typed:
            capture = module.ObservationCapture("/nonexistent", metadata_only=False)
            capture.remember_inputs("batch", args)
            self.assertTrue(capture.content_suspended, str(args)[:80])
        capture = module.ObservationCapture("/nonexistent", metadata_only=False)
        capture.remember_inputs("batch", {"steps": [
            {"tool": "click", "label": "Next"}, {"tool": "press_key", "key": "enter"},
            {"tool": "wait_for", "text": "Ready"}, {"tool": "scroll", "args": {"direction": "down"}}]})
        self.assertFalse(capture.content_suspended)

    def test_browser_and_symbol_key_inputs_suspend_directly(self):
        with tempfile.TemporaryDirectory() as tmp:
            capture = module.ObservationCapture(tmp, metadata_only=False)
            capture.remember_inputs("browser", {"action": "fill"})
            self.assertTrue(capture.content_suspended)
            capture = module.ObservationCapture(tmp, metadata_only=False)
            capture.remember_inputs("press_key", {"key": "⌘V"})
            self.assertTrue(capture.content_suspended)
            capture = module.ObservationCapture(tmp, metadata_only=False)
            capture.remember_inputs("press_key", {"key": "enter"})
            self.assertFalse(capture.content_suspended)

    def test_static_token_and_mail_never_enter_the_training_view(self):
        with tempfile.TemporaryDirectory() as tmp:
            capture = module.ObservationCapture(tmp, metadata_only=False)
            self.assertIsNone(capture.filtered_state("App=x\nWindow: test\n1 text Access token fixture-demo-1234"))
            masked = capture.filtered_state("App=x\nWindow: test\n1 text private@example.test")
            self.assertNotIn("private@", str(masked))

    def test_static_jwt_and_passphrase_are_suppressed_without_input(self):
        with tempfile.TemporaryDirectory() as tmp:
            capture = module.ObservationCapture(tmp, metadata_only=False)
            token = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4gRG9lIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
            state = {"result": {"content": [{"type": "text", "text": "App=x\nWindow: t\n0 text session " + token}]}}
            capture.record("get_app_state", {"app": "x"}, state, 1)
            phrase = {"result": {"content": [{"type": "text", "text": "App=x\nWindow: t\n0 text enter your passphrase to continue"}]}}
            capture.record("get_app_state", {"app": "x"}, phrase, 1)
            raw = next(Path(tmp).glob("*.jsonl")).read_text()
            self.assertNotIn(token, raw)
            self.assertNotIn("enter your passphrase", raw)
            rows = [json.loads(line) for line in raw.splitlines()]
            self.assertIn("[sensitive value redacted]", rows[0]["visible_state"])
            self.assertTrue(rows[1]["content_omitted"])

    def test_bounded_session_state_evicts_oldest_app(self):
        with tempfile.TemporaryDirectory() as tmp:
            capture = module.ObservationCapture(tmp, max_tracked_apps=2)
            for app in ("a", "b", "c"):
                state = {"result": {"content": [{"type": "text", "text": "App=" + app + "\nWindow: t\n0 button Keeper"}]}}
                self.assertTrue(capture.record("get_app_state", {"app": app}, state, 1))
            self.assertEqual(len(capture.states), 2)
            self.assertNotIn(capture.digest("a"), capture.states)
            self.assertIn(capture.digest("c"), capture.states)
            capture.record("click", {"app": "a"}, {"result": {}}, 1)
            capture.record("click", {"app": "c"}, {"result": {}}, 1)
            rows = [json.loads(line) for line in next(Path(tmp).glob("*.jsonl")).read_text().splitlines()]
            self.assertIsNone(rows[3]["prior_observation"])
            self.assertEqual(rows[4]["prior_observation"], 3)
        with tempfile.TemporaryDirectory() as tmp:
            capture = module.ObservationCapture(tmp, max_tracked_apps=2)
            for app in ("a", "b", "c"):
                capture.record("click", {"app": app}, {"result": {}}, 1)
            self.assertEqual(len(capture.actions), 2)
            self.assertNotIn(capture.digest("a"), capture.actions)

    def test_oversized_state_is_omitted_but_row_recorded(self):
        with tempfile.TemporaryDirectory() as tmp:
            capture = module.ObservationCapture(tmp, metadata_only=False)
            state = {"result": {"content": [{"type": "text", "text": "App=x\nWindow: t\n0 text " + ("A" * 2_000_001) + " tailsecret"}]}}
            self.assertTrue(capture.record("get_app_state", {"app": "x"}, state, 1))
            raw = next(Path(tmp).glob("*.jsonl")).read_text()
            self.assertNotIn("tailsecret", raw)
            rows = [json.loads(line) for line in raw.splitlines()]
            self.assertTrue(rows[0]["content_omitted"])
            self.assertNotIn("visible_state", rows[0])

    def _rows(self, tmp):
        return [json.loads(line) for line in next(Path(tmp).glob("*.jsonl")).read_text().splitlines()]

    def test_stage_validation_keeps_only_known_bounded_numbers(self):
        self.assertEqual(module.stage_values({"queue_ms": 0, "model_load_ms": 1.6, "infer_ms": 86_400_000,
                                              "PRIVATE": 3}),
                         {"queue_ms": 0, "model_load_ms": 2, "infer_ms": 86_400_000})
        for bad in ("PRIVATE", True, False, -1, float("nan"), float("inf"), float("-inf"),
                    86_400_001, 10**400, None, [1], {}):
            with self.subTest(bad=bad):
                self.assertEqual(module.stage_values({"queue_ms": bad, "settle_ms": 4}), {"settle_ms": 4})
        for bad in (None, "PRIVATE", [1], 5):
            self.assertEqual(module.stage_values(bad), {})

    def test_native_row_copies_only_valid_stage_labels(self):
        with tempfile.TemporaryDirectory() as tmp:
            capture = module.ObservationCapture(tmp)
            good = {"godspeed/stages": {"queue_ms": 2.4, "infer_ms": "PRIVATE", "PRIVATE": 1},
                    "godspeed/timeout_origin": "model", "godspeed/handoff_category": "guard_refusal"}
            bad = {"godspeed/stages": {"queue_ms": "PRIVATE"}, "godspeed/timeout_origin": ["PRIVATE"],
                   "godspeed/handoff_category": "PRIVATE"}
            for tool, meta in (("handoff", good), ("handoff", bad), ("click", good)):
                self.assertTrue(capture.record(tool, {}, {"result": {"_meta": meta}}, 1))
            rows = self._rows(tmp)
            self.assertEqual((rows[0]["stages"], rows[0]["timeout_origin"], rows[0]["handoff_category"]),
                             ({"queue_ms": 2}, "model", "guard_refusal"))
            for key in ("stages", "timeout_origin", "handoff_category"):
                self.assertNotIn(key, rows[1])
            self.assertNotIn("handoff_category", rows[2])
            self.assertNotIn("PRIVATE", json.dumps(rows))

    def test_browser_row_copies_stages_and_timeout_origin(self):
        with tempfile.TemporaryDirectory() as tmp:
            capture = module.ObservationCapture(tmp)
            reply = {"result": {"isError": True, "_meta": {"godspeed/stages": {"settle_ms": 25000},
                                                            "godspeed/timeout_origin": "settle"}}}
            self.assertTrue(capture.record("browser_batch", {}, reply, 25001))
            row = self._rows(tmp)[0]
            self.assertEqual((row["route"], row["stages"], row["timeout_origin"]),
                             ("ardia", {"settle_ms": 25000}, "settle"))


if __name__ == "__main__":
    unittest.main()
