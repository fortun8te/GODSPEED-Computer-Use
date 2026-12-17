"""Checks that verified Ardia batches can include cleanup without extra captures."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ADAPTER = Path(__file__).resolve().parents[2] / "integrations/ardia/godspeed_ardia.py"

class ArdiaReceipts(unittest.TestCase):
    def test_navigation_invalidates_preplanned_frame_refs_before_dispatch(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("adapter", ADAPTER)
        adapter = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(adapter)
        adapter.ardia_ready = lambda: True
        for action in ("open", "go", "reload", "back", "forward"):
            # Per-action argument validation is strict: only open/go take a
            # url. Sending one to reload/back/forward is refused outright
            # rather than silently ignored (it could mean "navigate elsewhere").
            first = {"action": action}
            if action in ("open", "go"):
                first["url"] = "http://localhost/"
            steps = [first, {"action": "click", "ref": "f1e7"}]
            refused = adapter.handle_batch({"steps": steps}, validate_only=True)
            self.assertTrue(refused["isError"], action)
            self.assertIn("after navigation", refused["content"][0]["text"])
            steps[-1]["tab_id"] = 42
            self.assertTrue(adapter.handle_batch({"steps": steps}, validate_only=True)["isError"])
            steps[-1] = {"action": "click", "label": "Apply"}
            self.assertFalse(adapter.handle_batch({"steps": steps}, validate_only=True)["isError"])

    def test_long_guided_batch_requires_a_fresh_owned_session(self):
        harness = r'''
import importlib.util, sys
spec = importlib.util.spec_from_file_location("adapter", sys.argv[1])
adapter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(adapter)
adapter.ardia_ready = lambda: True
calls = []
def run(args, cancelled):
    calls.append((args, cancelled))
    return {"isError":False}
adapter._run_extended_batch = run
steps = [{"action":"open","url":"http://localhost/"}] + [{"action":"read"}]*119
assert adapter.handle_batch({"steps":steps})["isError"]
assert adapter.handle_batch({"extended":"true","steps":steps})["isError"]
assert adapter.handle_batch({"extended":True,"steps":steps[1:]})["isError"]
assert adapter.handle_batch({"extended":True,"steps":[*steps[:-1],{"action":"read","tab_id":42}]})["isError"]
assert adapter.handle_batch({"extended":True,"steps":[*steps[:-1],{"action":"click","ref":"@e4"}]})["isError"]
assert adapter.handle_batch({"extended":True,"steps":[*steps[:-1],{"action":"not_an_action"}]})["isError"]
assert not calls
event = object()
args = {"extended":True,"steps":steps}
assert not adapter.handle_batch(args, cancelled=event)["isError"]
assert calls == [(args,event)]
assert adapter.batch_tool_definition()["inputSchema"]["properties"]["steps"]["maxItems"] == 120
'''
        process = subprocess.run([sys.executable, "-c", harness, str(ADAPTER)],
                                 capture_output=True, text=True, timeout=5)
        self.assertEqual(process.returncode, 0, process.stderr)

    def test_replay_progress_is_conservative_for_multi_command_steps(self):
        harness = r'''
import importlib.util, json, pathlib, sys
spec = importlib.util.spec_from_file_location("adapter", sys.argv[1])
adapter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(adapter)
adapter.ardia_ready = lambda: True
adapter.close_session = lambda: True
mode = sys.argv[3]
def run(argv, timeout=36):
    assert mode != "invalid"
    commands = [json.loads(command) for command in argv[3:]]
    assert len(commands) == 8, commands
    assert commands[0][:2] == ["tab","new"] and commands[0][2].startswith("data:text/html,")
    assert commands[1:3] == [["set","viewport","1440","960"],["open","http://localhost/","--no-changes"]]
    assert commands[6] == ["get","title"]
    states = {"success": [True]*8, "failed": [True]*6+[False], "short": [True]*6,
              "hidden_failed": [True,False], "inconsistent": [True]*6+[False, True]}[mode]
    return int(mode != "success"), json.dumps([{"success": result, "result": None} for result in states])
adapter._run = run
steps = [{"action": "open", "url": "http://localhost/", "state": "load"},
         {"action": "wait_for", "text": "Saved"}, {"action": "location"}, {"action": "click", "label": "Apply"}]
if mode == "invalid":
    steps[-1] = {"action": "invalid"}
pathlib.Path(sys.argv[2]).write_text(json.dumps({"steps": steps}))
raise SystemExit(adapter.main(["--args-file", sys.argv[2]]))
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "job.json"
            for mode, status in (
                ("success", "completed"), ("failed", "stopped"), ("hidden_failed", "stopped"), ("short", "outcome_unknown"),
                ("inconsistent", "outcome_unknown"), ("invalid", "not_sent"),
            ):
                with self.subTest(mode=mode):
                    process = subprocess.run(
                        [sys.executable, "-c", harness, str(ADAPTER), str(path), mode],
                        capture_output=True, text=True, timeout=5,
                    )
                    self.assertEqual(process.returncode, int(mode != "success"), (process.stdout, process.stderr))
                    progress = json.loads(process.stdout)["structuredContent"]
                    self.assertEqual(progress["status"], status)
                    self.assertEqual(progress["planned_steps"], 4)
                    self.assertTrue(progress["cleanup_confirmed"])
                    if mode in {"success", "failed", "short"}:
                        self.assertEqual(progress["completed_steps"], 4 if mode == "success" else 2)
                        self.assertEqual(progress["passed_checks"], [2])
                    if mode == "failed":
                        self.assertEqual(progress["failed_step"], 3)
                        self.assertEqual(progress["not_started_steps"], 1)
                    elif mode == "hidden_failed":
                        self.assertEqual(progress["completed_steps"], 0)
                        self.assertEqual(progress["failed_step"], 1)
                        self.assertEqual(progress["not_started_steps"], 3)
                        self.assertEqual(progress["passed_checks"], [])
                    elif mode != "success":
                        self.assertNotIn("failed_step", progress)
                        self.assertNotIn("not_started_steps", progress)

    def test_long_replay_preflights_every_step_and_keeps_mcp_limit(self):
        harness = r'''
import importlib.util, json, pathlib, sys
spec = importlib.util.spec_from_file_location("adapter", sys.argv[1])
adapter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(adapter)
adapter.ardia_ready = lambda: True
adapter.close_session = lambda: True
mode = sys.argv[3]
def run(argv, timeout=36, *, stdin=None):
    assert mode == "valid", mode
    assert argv == ["batch", "--bail", "--json"], argv
    rounds = [json.loads(line) for line in stdin.splitlines()]
    assert len(rounds) == 122
    assert rounds[1] == ["set","viewport","1440","960"]
    assert rounds[2] == ["open","http://localhost/","--no-changes"]
    assert rounds[0][0:2] == ["tab", "new"]
    assert rounds[-1][0] == "wait"
    return 0, json.dumps([{"success": True, "result": None}] * len(rounds))
adapter._run = run
steps = [{"action": "open", "url": "http://localhost/"}] + [{"action": "click", "label": "Apply"}] * 118
steps.append({"action": "wait_for", "text": "Saved"})
args = {"compact": True, "steps": steps}
assert adapter.handle_batch({"steps": steps + [{"action": "click", "label": "Apply"}]})["isError"], "the MCP limit must still apply"
if mode == "invalid":
    steps[-1] = {"action": "nonsense"}
elif mode == "limit":
    steps.insert(-1, steps[1])
pathlib.Path(sys.argv[2]).write_text(json.dumps(args))
raise SystemExit(adapter.main(["--args-file", sys.argv[2]]))
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "job.json"
            for mode, status, message in (
                ("valid", 0, "120 steps completed"),
                ("invalid", 1, "Step 120"),
                ("limit", 1, "120 browser steps"),
            ):
                with self.subTest(mode=mode):
                    process = subprocess.run(
                        [sys.executable, "-c", harness, str(ADAPTER), str(path), mode],
                        capture_output=True, text=True, timeout=5,
                    )
                    self.assertEqual(process.returncode, status, (process.stdout, process.stderr))
                    self.assertIn(message, json.loads(process.stdout)["content"][0]["text"])

    def test_saved_replay_exits_with_receipt_and_cleans_up(self):
        harness = r'''
import importlib.util, json, pathlib, sys
spec = importlib.util.spec_from_file_location("adapter", sys.argv[1])
adapter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(adapter)
status = sys.argv[3]
def batch(args, **options):
    assert args["steps"] == [{"action": "open", "url": "http://localhost/"}], args
    if status == "interrupted":
        raise KeyboardInterrupt
    return {"isError": status == "failed", "content": [{"type": "text", "text": "Tool receipt"}]}
adapter.handle_batch = batch
def close():
    pathlib.Path(sys.argv[2] + ".closed").touch()
    return status != "cleanup_failed"
adapter.close_session = close
raise SystemExit(adapter.main(["--args-file", sys.argv[2]]))
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "job.json"
            for status, exit_code in (("completed", 0), ("failed", 1), ("interrupted", 130), ("cleanup_failed", 1)):
                with self.subTest(status=status):
                    path.write_text('{"steps":[{"action":"open","url":"http://localhost/"}]}')
                    process = subprocess.run(
                        [sys.executable, "-c", harness, str(ADAPTER), str(path), status],
                        capture_output=True, text=True, timeout=5,
                    )
                    self.assertEqual(process.returncode, exit_code, process.stderr)
                    result = json.loads(process.stdout)
                    self.assertEqual(result["isError"], status != "completed")
                    if status == "cleanup_failed":
                        self.assertIn("could not confirm cleanup", result["content"][-1]["text"])
                    closed = path.with_suffix(".json.closed")
                    self.assertTrue(closed.is_file())
                    closed.unlink()

    def test_saved_replay_invalid_json_exits_before_dispatch(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "job.json"
            path.write_text("{bad file")
            process = subprocess.run(
                [sys.executable, str(ADAPTER), "--args-file", str(path)],
                capture_output=True, text=True, timeout=5,
            )
        self.assertEqual(process.returncode, 2, process.stderr)
        self.assertIn("Nothing was sent", json.loads(process.stdout)["content"][0]["text"])

    def test_compact_receipt_keeps_observations_and_failed_steps(self):
        harness = r'''
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("adapter", sys.argv[1])
adapter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(adapter)
adapter.ardia_ready = lambda: True
steps = [{"action": "open", "url": "http://localhost/"},
         {"action": "fill_field", "label": "Reference", "text": "TEST"},
         {"action": "click", "label": "Apply"},
         {"action": "read"},
         {"action": "wait_for", "text": "Saved TEST"},
         {"action": "close_tab"}]
mode = sys.argv[2]
def run(argv, timeout=36):
    assert mode != "invalid", "invalid compact flag started the browser"
    commands = [json.loads(command) for command in argv[3:]]
    rows = [{"success": True, "result": {"tabId": "t1"} if index == 0 else {"command": command[0]}}
            for index, command in enumerate(commands)]
    if mode == "failed":
        rows = rows[:next(i for i, command in enumerate(commands) if command[0] == "wait") + 1]
        rows[-1] = {"success": False, "error": "Confirmation timed out"}
    return int(mode == "failed"), json.dumps(rows)
adapter._run = run
if mode == "unverified":
    del steps[4]
print(json.dumps(adapter.handle_batch({"compact": "true" if mode == "invalid" else True, "steps": steps})))
'''
        def result(mode):
            return json.loads(subprocess.check_output([sys.executable, "-c", harness, str(ADAPTER), mode]))

        def receipt(reply):
            return reply["content"][0]["text"].splitlines()

        lines = receipt(result("verified"))
        self.assertIn("6 steps completed", "\n".join(lines))
        retained = json.loads(lines[1])
        self.assertEqual([row["action"] for row in retained], ["open", "read", "wait_for", "close_tab"])
        self.assertEqual(retained[0]["result"]["tabId"], "t1")
        failed = result("failed")
        self.assertTrue(failed["isError"])
        self.assertIn("Confirmation timed out", "\n".join(receipt(failed)))
        self.assertIn("fill_field", "\n".join(receipt(failed)))
        self.assertIn("fill_field", "\n".join(receipt(result("unverified"))))
        self.assertTrue(result("invalid")["isError"])

    def test_form_with_local_confirmation_and_cleanup_omits_action_diffs(self):
        harness = r'''
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("adapter", sys.argv[1])
adapter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(adapter)
adapter.ardia_ready = lambda: True
def run(argv, timeout=36):
    commands = [json.loads(command) for command in argv[3:]]
    return 0, json.dumps([{"success": True, "result": {
        "command": command[0], **({} if "--no-changes" in command else {"changes": "extra snapshot"})
    }} for command in commands])
adapter._run = run
# A bare close_tab must bind to the one selected owned tab (fail-closed);
# production establishes that selection through the launcher, so mock it here.
adapter._selected_tab_id = lambda: 1
adapter._owned_tabs = lambda: {"t1"}
print(json.dumps(adapter.handle_batch({"steps":[
    {"action":"fill_field","label":"Reference","text":"TEST"},
    {"action":"click","label":"Apply"},
    {"action":"wait_for","text":"Saved TEST"},
    {"action":"close_tab"}]})))
'''
        result = json.loads(subprocess.check_output([sys.executable, "-c", harness, str(ADAPTER)]))
        self.assertFalse(result["isError"])
        body = result["content"][0]["text"].splitlines()[1]
        rows = json.loads(body)
        self.assertEqual([row["action"] for row in rows], ["fill_field", "click", "wait_for", "close_tab"])
        self.assertNotIn("changes", rows[0]["result"])
        self.assertNotIn("changes", rows[1]["result"])
        self.assertIn("changes", rows[2]["result"])
        self.assertIn("changes", rows[3]["result"])

    def test_batch_budget_covers_multiple_explicit_waits(self):
        harness = r'''
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("adapter", sys.argv[1])
adapter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(adapter)
adapter.ardia_ready = lambda: True
def run(argv, timeout=36):
    print(timeout)
    count = len(argv[3:])
    return 0, json.dumps([{"success": True, "result": None}] * count)
adapter._run = run
result = adapter.handle_batch({"steps":[
    {"action":"wait_for","text":"First result","timeout":22},
    {"action":"wait_for","text":"Second result","timeout":24}]})
assert not result["isError"]
'''
        budget = float(subprocess.check_output([sys.executable, "-c", harness, str(ADAPTER)]))
        self.assertGreater(budget, 46)



class CompactEvidenceTests(unittest.TestCase):
    def setUp(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("adapter", ADAPTER)
        self.api = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.api)

    def test_only_checked_actions_are_elided(self):
        for boundary in ["go","navigate","reload","back","forward","open","new_tab","open_tab","close_tab"]:
            steps = [{"action":"type"},{"action":boundary},{"action":"wait_for"}]
            progress = {"completed_steps":3}
            self.assertEqual(self.api._write_evidence(steps,progress),set(),boundary)
            self.assertEqual(progress["unchecked_write_steps"],[1])

    def test_other_tab_cannot_cover_a_write(self):
        steps = [{"action":"check","tab_id":7},{"action":"wait_for","tab_id":9}]
        self.assertEqual(self.api._write_evidence(steps,{"completed_steps":2}),set())

    def test_keep_unknowns_and_diagnostics(self):
        rows = [dict(step=i,action=act,success=True,result={},error=None)
                for i,act in enumerate(["read","type","select","check","uncheck","wait_for","future"],1)]
        rows[1]["result"] = {"warnings":["stale"]}
        rows[2]["code"] = "warning"
        rows[3]["success"] = False
        retained = self.api._compact_browser_rows(rows,set(range(1,8)))
        self.assertEqual([r["step"] for r in retained],[1,2,3,4,6,7])
        self.assertEqual(retained[1:4],rows[1:4])


if __name__ == "__main__":
    unittest.main()
