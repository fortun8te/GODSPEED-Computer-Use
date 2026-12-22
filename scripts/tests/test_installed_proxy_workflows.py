"""Integration tests of the installed proxy's JSON-RPC boundary, with controlled backends."""
import json
import os
from pathlib import Path
import selectors
import subprocess
import sys
import tempfile
import time
import unittest

PROXY = Path(os.environ.get("TEST_GODSPEED_PROXY") or Path.home() / "bin/cua-bg-proxy.py")
LOADER = """
import importlib.util, sys, types, contextlib, time
from pathlib import Path
root = Path(sys.argv[2])
import os
sys.path.insert(0, os.path.expanduser("~/bin"))
import godspeed_live
godspeed_live.LIVE_DIR = str(root / "live")
def batch(args, validate_only=False, cancelled=None, deadline=None):
    if any(step.get("tab_id") == 88 for step in args["steps"]):
        return {"content":[{"type":"text","text":"Not an owned tab"}], "isError":True}
    action = args["steps"][0]["action"]
    if action == "screenshot":
        return {"content":[{"type":"text","text":"Screenshots need a separate tool. Nothing was sent."}], "isError":True}
    if validate_only:
        return {"isError":False, "write_steps":[n for n,step in enumerate(args["steps"],1)
                                                if step["action"] in {"click","open","fill_field"}]}
    if action == "wait":
        (root/"browser-wait").touch()
        until = time.monotonic() + 2.5
        while not (root/"release").exists() and time.monotonic() < until:
            if cancelled is not None and cancelled.is_set():
                (root/"browser-stopped").touch()
                return {"isError": True, "content":[{"type":"text","text":"Cancelled"}],
                        "structuredContent":{"status":"outcome_unknown","planned_steps":len(args["steps"])},
                        "_meta":{"godspeed/delivery_state":"outcome_unknown"}}
            time.sleep(.01)
    with (root/"browser-actions").open("a") as log:
        log.write(action+"\\n")
    return {"content": [{"type": "text", "text": action}], "isError": False,
            "_meta":{"godspeed/delivery_state":"acknowledged" if action in ("open","click","fill_field") else "not_sent"},
            "structuredContent":{"status":"completed","planned_steps":len(args["steps"]),
               "completed_steps":len(args["steps"]),"passed_checks":[n for n,s in enumerate(args["steps"],1) if s["action"]=="wait_for"]}}
sys.modules["godspeed_ardia"] = types.SimpleNamespace(
    validate_document_order=lambda steps:None,
    handle_batch=batch, handle=lambda args,**kw: batch({"steps":[args]},**kw),
    close_session=lambda:(root/"closed").touch(),request_scope=lambda *a,**kw:contextlib.nullcontext())
sys.argv = [sys.argv[1], sys.executable, str(root/"GODSPEED.app/Contents/MacOS/OpenComputerUse"), str(root)]
spec = importlib.util.spec_from_file_location("proxy_under_test", sys.argv[0])
proxy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(proxy)
proxy.FocusGuard = lambda: types.SimpleNamespace(start=lambda *a: None,finish=lambda *a: None)
proxy.record_godspeed_failure = lambda *args: None
proxy.warm_godspeed_helper = lambda: (root / "helper-started").touch()
proxy.ensure_gsd1_ready = lambda: (root / "helper-started").touch()
original_glow = proxy.Glow
def legacy_glow():
    (root / "legacy-glow-started").touch()
    return original_glow()
proxy.Glow = legacy_glow
proxy.main()
"""
DRIVER = """
import sys,json,time,os
from pathlib import Path
root=Path(sys.argv[1])
(root/"cursor-env").write_text(json.dumps({key: os.getenv("OPEN_COMPUTER_USE_" + key)
    for key in ("VISUAL_CURSOR", "CURSOR_SPEED", "BACKGROUND_ONLY")}))
for line in sys.stdin:
    msg=json.loads(line)
    if msg.get("method") == "notifications/turn-ended":
        if not (root/"browser-actions").exists(): (root/"overtook").touch()
        (root/"barrier").touch()
        continue
    if msg.get("method") == "notifications/cancelled":
        (root/"child-cancelled").touch()
        continue
    args=msg["params"]["arguments"]
    if "inspect_plan" in args:
        plan=args["inspect_plan"]
        steps=plan.get("steps",[])
        invalid=any(step.get("label")=="Invalid last" for step in steps)
        if (root/"legacy").exists():
            packet={"isError":False,"content":[{"type":"text","text":"no admission"}]}
        else:
            packet={"isError":invalid,"content":[{"type":"text","text":"validation"}],
                    "_meta":{"godspeed/delivery_state":"not_sent","godspeed/plan":{"executed":False,"total_steps":len(steps),
                         "checks":int(bool(plan.get("done_when"))),"write_steps":[i for i,t in enumerate(steps,1) if t.get("tool")=="click"]}}}
        print(json.dumps({"jsonrpc":"2.0","id":msg["id"],"result":packet}),flush=True)
        continue
    with (root/"native-actions").open("a") as out:
        out.write(json.dumps(args)+"\\n")
    (root/"native-started").touch()
    deadline=time.monotonic()+5
    while not (root/"release").exists() and time.monotonic()<deadline:
        time.sleep(.01)
    if (root/"exit").exists():
        sys.exit(0)
    steps=args.get("steps",[])
    count=len(steps)
    receipt={"completion":"unmet" if (root/"unmet").exists() else
             "skipped" if (root/"skipped").exists() else "verified" if args.get("done_when") else "not_requested",
             "total_steps":count,"not_run":0,
             "steps":[{"n":i+1, "status":"ok","delivery_state":"acknowledged"} for i in range(count)]}
    if (root/"partial").exists():
        receipt.update(stop="step_failure",not_run=count-1, steps=[{"n":1,"status":"failed","delivery_state":"outcome_unknown"}],
            recovery={"action":"inspect_before_retry","step":1})
    delivery="outcome_unknown" if (root/"partial").exists() else "acknowledged"
    if (root/"verified").exists() and receipt["completion"] == "verified":
        delivery="verified"
    print(json.dumps({"jsonrpc":"2.0","id":msg["id"],"result":{
       "isError":False,"content":[{"type":"text","text":"native receipt"}],
       "_meta":{"godspeed/batch":receipt,"godspeed/delivery_state":delivery}}}),flush=True)
"""

@unittest.skipUnless(PROXY.is_file(), "requires the installed Godspeed proxy")
class InstalledProxyWorkflows(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        driver = self.root / "GODSPEED.app/Contents/MacOS/OpenComputerUse"
        driver.parent.mkdir(parents=True)
        driver.write_text(DRIVER)
        env = dict(os.environ)
        for key in ["OPEN_COMPUTER_USE_VISUAL_CURSOR", "OPEN_COMPUTER_USE_CURSOR_SPEED"]:
            env.pop(key, None)
        if self._testMethodName == "test_explicit_cursor_overrides_survive":
            env.update(OPEN_COMPUTER_USE_VISUAL_CURSOR="0", OPEN_COMPUTER_USE_CURSOR_SPEED="8")
        self.process = subprocess.Popen(
            [sys.executable, "-c", LOADER, str(PROXY), str(self.root)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=0,
            env={**env, "GODSPEED_TURN_INVALIDATION":"1" if self._testMethodName=="test_turn_protocol" else "0",
                 "GODSPEED_OBSERVATIONS":"1" if self._testMethodName in {"test_browser_metadata_capture","test_verified_metadata_index"} else "0",
                 "GODSPEED_OBSERVATIONS_DIR":str(self.root/"observations"), "OPEN_COMPUTER_USE_MODEL_HELPERS":
                 "1" if self._testMethodName == "test_demand_driven_helper" else "0"},
        )
        self.addCleanup(self.stop)
        self.reader = selectors.DefaultSelector()
        self.reader.register(self.process.stdout, selectors.EVENT_READ)
        self.addCleanup(self.reader.close)

    def stop(self):
        self.process.stdin.close()
        self.process.wait(timeout=8)
        self.process.stdout.close()

    def send(self, ident, tool, args):
        self.process.stdin.write((json.dumps({"jsonrpc":"2.0","id":ident,"method":"tools/call",
            "params":{"name":tool,"arguments":args}})+"\n").encode())
        self.process.stdin.flush()

    def reply(self):
        self.assertTrue(self.reader.select(5), "proxy did not reply")
        return json.loads(self.process.stdout.readline())

    def test_turn_protocol(self):
        def wire(method, params, **extra):
            message = dict(jsonrpc="2.0", method=method, params=params, **extra)
            self.process.stdin.write((json.dumps(message)+"\n").encode())
            self.process.stdin.flush()
        def turn(n, event):
            wire("notifications/godspeed/turn", dict(generation=n, event=event))
        def call(ident, token):
            wire("tools/call", {"name":"browser", "arguments":{"action":"read"},
                                "_meta":{"godspeed/turn":token}}, id=ident)
            return self.reply()["result"]
        turn(1, "begin")
        self.assertTrue(call(1, None)["isError"])
        turn(1, "takeover")
        self.assertTrue(call(2, 1)["isError"])
        turn(2, "begin")
        self.assertTrue(call(3, 1)["isError"])
        self.assertFalse(call(4, 2)["isError"])
        self.assertEqual((self.root/"browser-actions").read_text().splitlines(), ["read"])

    def test_verified_metadata_index(self):
        import sqlite3
        sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
        self.addCleanup(sys.path.pop, 0)
        from observation_index import build
        (self.root/"release").touch()
        (self.root/"verified").touch()
        args = {"app":"Private Fixture", "pin_window":True, "done_when":{"text":"Private target"},
                "steps":[{"tool":"click","label":"Private pane"},{"tool":"click","label":"Private section"}]}
        for n in (1, 2):
            self.send(n, "batch", args)
            self.assertEqual(self.reply()["result"]["_meta"]["godspeed/delivery_state"], "verified")
        raw = next((self.root/"observations").glob("*.jsonl")).read_text()
        self.assertNotIn("Private", raw)
        self.assertTrue(all(json.loads(line)["content_mode"] == "metadata_only" for line in raw.splitlines()))
        summary = build(self.root)
        self.assertEqual((summary["review_candidates"],summary["workflow_candidates"]), (2,1))
        db = sqlite3.connect(self.root/"dataset/evidence.sqlite")
        self.addCleanup(db.close)
        self.assertEqual(db.execute("SELECT repeats FROM workflow_candidates").fetchone(), (2,))

    def test_browser_metadata_capture(self):
        self.send(1, "browser_batch", {"steps":[{"action":"open","url":"https://example.test/private-path"}]})
        self.assertEqual(self.reply()["id"],1)
        deadline=time.monotonic()+2
        while time.monotonic()<deadline:
            files=list((self.root/"observations").glob("*.jsonl"))
            if files and files[0].stat().st_size: break
            time.sleep(.01)
        self.assertEqual(len(files),1)
        raw=files[0].read_text()
        self.assertNotIn("private-path",raw)
        row=json.loads(raw)
        self.assertEqual((row["route"],row["tool"],row["step_count"]),("ardia","browser_batch",1))
        self.assertEqual(row["task_verification"],"not_checked")

    def test_browser_call_cannot_overtake_native_then_browser_workflow(self):
        self.send(1, "batch", {"steps":[{"tool":"query","app":"Finder","text":"Fixture"},{"tool":"browser","action":"open","url":"https://example.test"}]})
        deadline = time.monotonic() + 3
        while not (self.root / "native-started").exists() and time.monotonic() < deadline:
            time.sleep(.01)
        self.assertTrue((self.root / "native-started").exists())
        state = json.loads(next((self.root / "live").glob("*.json")).read_text())
        self.assertEqual(state["detail"], "Mac step 1 of 2")
        self.send(2, "browser", {"action":"read"})
        try:
            self.assertFalse(self.reader.select(.3), "browser read overtook the batch")
        finally:
            (self.root / "release").touch()
        self.assertEqual(self.reply()["id"], 1)
        self.assertEqual(self.reply()["id"], 2)

    def test_unmet_native_completion_is_not_mixed_workflow_success(self):
        (self.root / "release").touch()
        (self.root / "unmet").touch()
        self.send(1, "batch", {"steps":[{"tool":"browser","action":"read"},{"tool":"query","app":"Finder","text":"Fixture"}],
                               "done_when":{"text":"Expected result"}})
        self.assertTrue(self.reply()["result"]["isError"])
        state = json.loads(next((self.root / "live").glob("*.json")).read_text())
        self.assertFalse(state["ok"])

    def test_cancelled_queued_browser_mutation_reports_nothing_sent(self):
        self.send(1, "batch", {"steps":[{"tool":"query","app":"Finder","text":"Fixture"},{"tool":"browser","action":"read"}]})
        deadline = time.monotonic() + 3
        while not (self.root / "native-started").exists() and time.monotonic() < deadline:
            time.sleep(.01)
        self.assertTrue((self.root / "native-started").exists())
        self.send(2, "browser", {"action":"click","label":"Apply"})
        self.send(3, "browser", {"action":"read"})
        self.process.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2}}\n')
        self.process.stdin.flush()
        # The cancellation must acknowledge before the active batch is released.
        cancelled = self.reply()
        self.assertEqual(cancelled["id"], 2)
        self.assertTrue(cancelled["result"]["isError"])
        self.assertIn("Nothing was sent", cancelled["result"]["content"][0]["text"])
        (self.root / "release").touch()
        self.assertEqual(self.reply()["id"], 1)
        self.assertEqual(self.reply()["id"], 3)

    def test_spoken_stop_does_not_dispatch_second_backend(self):
        self.send("owned", "batch", {"steps":[{"tool":"query","app":"Finder","text":"Fixture"},
            {"tool":"browser","action":"open","url":"https://example.test"}]})
        deadline = time.monotonic() + 3
        while not (self.root / "native-started").exists() and time.monotonic() < deadline:
            time.sleep(.01)
        self.assertTrue((self.root / "native-started").exists())
        event = {"jsonrpc":"2.0","method":"notifications/godspeed/interrupt",
                 "params":{"requestId":"owned","transcript":"Please stop!", "final":True}}
        self.process.stdin.write((json.dumps(event)+"\n").encode())
        self.process.stdin.flush()
        try:
            packet = self.reply()
            self.assertEqual(packet["id"], "owned")
            self.assertTrue(packet["result"]["isError"])
            self.assertIn("1 later step", packet["result"]["content"][0]["text"])
            self.assertNotIn("Please stop", json.dumps(packet))
            self.assertFalse((self.root / "browser-actions").exists())
        finally:
            (self.root / "release").touch()

    def test_running_cancellation_stops_before_next_backend(self):
        self.send(1, "batch", {"steps":[{"tool":"query","app":"Finder","text":"Fixture"},{"tool":"browser","action":"open","url":"https://example.test"}]})
        deadline = time.monotonic() + 3
        while not (self.root / "native-started").exists() and time.monotonic() < deadline:
            time.sleep(.01)
        self.assertTrue((self.root / "native-started").exists())
        self.process.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}\n')
        self.process.stdin.flush()
        self.send(2, "browser", {"action":"read"})
        self.send(3, "browser", {"action":"read"})
        self.process.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":3}}\n')
        self.process.stdin.flush()
        self.assertEqual(self.reply()["id"], 3)
        (self.root / "release").touch()
        result = self.reply()["result"]
        self.assertTrue(result["isError"])
        self.assertIn("1 later step", result["content"][0]["text"])
        self.assertNotIn("(Ardia)", result["content"][0]["text"])
        self.assertEqual(self.reply()["id"], 2)


    def test_invalid_later_browser_stage_refuses_before_native_input(self):
        (self.root / "release").touch()
        self.send(1, "batch", {"steps":[
            {"tool":"click","app":"Finder","label":"A fixture control"},
            {"tool":"browser","action":"screenshot"}]})
        self.assertTrue(self.reply()["result"]["isError"])
        self.assertFalse((self.root / "native-started").exists())


    def test_demand_driven_helper(self):
        (self.root/"release").touch()
        self.send(1, "handoff", {"app":"Fixture", "goal":"Switch to Display tab",
                                 "done_when":{"text":"Panel ready"}})
        self.assertEqual(self.reply()["id"], 1)
        self.send(2, "batch", {"app":"Fixture","steps":[{"tool":"query","text":"Display"}],"goal":"Inspect"})
        self.assertEqual(self.reply()["id"], 2)
        self.assertFalse((self.root/"helper-started").exists())
        self.send(3, "local_decision", {"goal":"Choose an action on a fixture"})
        self.assertEqual(self.reply()["id"], 3)
        self.assertTrue((self.root/"helper-started").exists())

    def test_model_free_request_does_not_start_the_decision_model(self):
        (self.root / "release").touch()
        self.send(1, "local_decision", {"goal":"Choose an action on a fixture"})
        self.assertEqual(self.reply()["id"], 1)
        self.assertFalse((self.root / "helper-started").exists())


    def test_browser_batch_status_names_ardia_and_step_count(self):
        self.send(1, "browser_batch", {"steps":[{"action":"read"},{"action":"close_tab"}]})
        self.assertEqual(self.reply()["id"], 1)
        state = json.loads(next((self.root / "live").glob("*.json")).read_text())
        self.assertEqual(state["tool"], "batch")
        self.assertEqual(state["detail"], "Ardia steps 1-2 of 2")


    def cursor_environment(self):
        (self.root / "release").touch()
        self.send(1, "query", {"app": "Finder"})
        self.assertEqual(self.reply()["id"], 1)
        return json.loads((self.root / "cursor-env").read_text())

    def test_saved_cursor_preferences_are_not_shadowed(self):
        self.assertEqual(self.cursor_environment(), dict(VISUAL_CURSOR=None, CURSOR_SPEED=None, BACKGROUND_ONLY="1"))

    def test_explicit_cursor_overrides_survive(self):
        self.assertEqual(self.cursor_environment(), dict(VISUAL_CURSOR="0", CURSOR_SPEED="8", BACKGROUND_ONLY="1"))

    def test_native_driver_owns_its_window_glow(self):
        (self.root / "release").touch()
        self.send(1, "query", {"app": "Finder"})
        self.assertEqual(self.reply()["id"], 1)
        self.assertFalse((self.root / "legacy-glow-started").exists())


    def test_native_pin_refuses_a_mixed_workflow_before_dispatch(self):
        (self.root / "release").touch()
        self.send(1, "batch", {"app":"Finder","pin_window":True,"steps":[
            {"tool":"click","label":"A fixture control"},
            {"tool":"browser","action":"read"}]})
        reply = self.reply()["result"]
        self.assertTrue(reply["isError"])
        self.assertIn("pin_window", reply["content"][0]["text"])
        self.assertFalse((self.root / "native-started").exists())
        self.assertFalse((self.root / "browser-actions").exists())

    def test_native_final_stage_is_checked_before_browser_mutates(self):
        (self.root / "release").touch()
        self.send(1, "batch", {"steps":[{"tool":"browser","action":"click","label":"Apply"},
                                       {"tool":"click","app":"Fixture","label":"Invalid last"}]})
        reply=self.reply()["result"]
        self.assertTrue(reply["isError"])
        self.assertEqual(reply["_meta"]["godspeed/delivery_state"], "not_sent")
        self.assertFalse((self.root/"browser-actions").exists())
        self.assertFalse((self.root/"native-started").exists())

    def test_old_backend_cannot_mistake_inspection_for_input(self):
        (self.root / "release").touch()
        (self.root / "legacy").touch()
        self.send(1,"batch",{"steps":[{"tool":"browser","action":"read"},
                                      {"tool":"click","app":"Fixture","label":"Apply"}]})
        self.assertTrue(self.reply()["result"]["isError"])
        self.assertFalse((self.root/"native-started").exists())
        self.assertFalse((self.root/"browser-actions").exists())

    def test_plan_inspection_neither_executes_nor_discloses(self):
        (self.root / "release").touch()
        plan={"steps":[{"tool":"browser","action":"click","label":"private marker"},
                       {"tool":"query","app":"Fixture","text":"Counter"}]}
        self.send(1,"batch",{"inspect_plan":plan})
        r=self.reply()["result"]
        self.assertFalse(r["isError"])
        self.assertNotIn("private marker",json.dumps(r))
        self.assertEqual(r["_meta"]["godspeed/plan"]["write_steps"],[1])
        self.assertFalse((self.root/"native-started").exists())
        self.assertFalse((self.root/"browser-actions").exists())

    def test_mixed_never_discards_checkpoint_and_template_controls(self):
        (self.root/"release").touch()
        for i,k in enumerate(["inspect_resume","resume","templates","extended","parallel","remember","values"]):
            self.send(i,"batch",{k:True,"steps":[{"tool":"click","app":"Fixture","label":"Apply"},
                                                   {"tool":"browser","action":"read"}]})
            self.assertTrue(self.reply()["result"]["isError"],k)
        self.assertFalse((self.root/"native-started").exists())
        self.assertFalse((self.root/"browser-actions").exists())

    def test_recovery_numbers_survive_the_backend_boundary_and_later_stages_stop(self):
        (self.root/"release").touch()
        (self.root/"partial").touch()
        self.send(1,"batch",{"strict_background":True,"effects":False,"steps":[
            {"tool":"browser","action":"read"}, {"tool":"click","app":"Fixture","label":"Apply"},
            {"tool":"click","app":"Fixture","label":"Next"}, {"tool":"browser","action":"click","label":"Last"}]})
        result=self.reply()["result"]
        self.assertTrue(result["isError"])
        self.assertEqual((self.root/"browser-actions").read_text().splitlines(),["read"])
        native=json.loads((self.root/"native-actions").read_text())
        self.assertIs(native.get("strict_background"), True)
        self.assertIs(native.get("effects"), False)
        progress=result["structuredContent"]
        self.assertEqual(progress["planned_steps"],4)
        self.assertEqual(progress["failed_step"],2)
        self.assertEqual(progress["not_started_steps"],2)
        self.assertEqual(progress["recovery"],{"action":"inspect_before_retry","step":2})
        self.assertEqual(result["_meta"]["godspeed/delivery_state"],"outcome_unknown")

    def test_skipped_required_check_can_never_report_success(self):
        (self.root/"skipped").touch()
        (self.root/"release").touch()
        self.send(1,"batch",{"steps":[{"tool":"browser","action":"read"},
            {"tool":"click","app":"Fixture","label":"Apply"}],"done_when":{"text":"Saved"}})
        self.assertTrue(self.reply()["result"]["isError"])

    def test_stop_reaches_active_job_while_host_has_not_drained_a_large_reply(self):
        self.send(1, "browser", {"action":"wait"})
        deadline = time.monotonic() + 2
        while not (self.root/"browser-wait").exists() and time.monotonic() < deadline:
            time.sleep(.005)
        self.assertTrue((self.root/"browser-wait").exists())
        # A local rejection with a long echoed ID fills the OS pipe even if
        # the simulated browser itself never produces a screenshot.
        large_id = "x" * (256 * 1024)
        self.send(large_id, "launch_app", {})
        self.assertTrue(self.reader.select(2))
        self.process.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}\n')
        deadline = time.monotonic() + 1
        while not (self.root/"browser-stopped").exists() and time.monotonic() < deadline:
            time.sleep(.005)
        stopped = (self.root/"browser-stopped").exists()
        self.assertTrue(self.reply()["id"] == large_id)
        self.assertTrue(stopped, "cancellation waited for the caller to drain stdout")
        self.assertTrue(self.reply()["result"]["isError"])
        self.assertFalse((self.root/"browser-actions").exists())

    def test_unread_job_reply_retains_id_and_blocks_the_next_action_until_cancelled(self):
        large_id = "y" * (256 * 1024)
        self.send(large_id, "browser", {"action":"read"})
        self.assertTrue(self.reader.select(2))
        self.send(large_id, "browser", {"action":"click"})
        self.send(2, "browser", {"action":"click"})
        self.process.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2}}\n')
        self.assertTrue(self.reply()["id"] == large_id)
        duplicate = self.reply()
        self.assertIsNone(duplicate["id"])
        self.assertIn("Duplicate", duplicate["error"]["message"])
        self.assertEqual(self.reply()["result"]["_meta"]["godspeed/delivery_state"], "not_sent")
        self.assertEqual((self.root/"browser-actions").read_text().splitlines(), ["read"])

    def test_eof_during_stalled_output_still_cleans_the_browser_session(self):
        self.send("x" * (256 * 1024), "browser", {"action":"read"})
        self.assertTrue(self.reader.select(2))
        self.process.stdin.close()
        self.process.wait(timeout=4)
        self.assertTrue((self.root/"closed").exists())

    def test_nonextended_cancellation_reaches_browser(self):
        self.send(1,"browser_batch",{"steps":[{"action":"wait"}]})
        until=time.monotonic()+2
        while not (self.root/"browser-wait").exists() and time.monotonic()<until:
            time.sleep(.01)
        self.process.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}\n')
        self.process.stdin.flush()
        self.assertTrue(self.reply()["result"]["isError"])
        self.assertTrue((self.root/"browser-stopped").exists())
        self.assertFalse((self.root/"browser-actions").exists())

    def test_turn_end_waits_for_an_earlier_browser_job(self):
        self.send(1,"browser",{"action":"wait"})
        deadline=time.monotonic()+2
        while not (self.root/"browser-wait").exists() and time.monotonic()<deadline:
            time.sleep(.01)
        self.process.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/turn-ended","params":{}}\n')
        self.process.stdin.flush()
        time.sleep(.12)
        self.assertFalse((self.root/"barrier").exists())
        (self.root/"release").touch()
        self.assertEqual(self.reply()["id"],1)
        deadline=time.monotonic()+2
        while not (self.root/"barrier").exists() and time.monotonic()<deadline:
            time.sleep(.01)
        self.assertTrue((self.root/"barrier").exists())
        self.assertFalse((self.root/"overtook").exists())

    def test_termination_cancels_a_regular_browser_call_and_closes_the_session(self):
        self.send(1,"browser_batch",{"steps":[{"action":"wait"}]})
        until=time.monotonic()+2
        while not (self.root/"browser-wait").exists() and time.monotonic()<until:
            time.sleep(.01)
        self.process.terminate()
        self.process.wait(timeout=4)
        self.assertTrue((self.root/"browser-stopped").exists())
        self.assertTrue((self.root/"closed").exists())

    def test_eof_during_regular_browser_call_cancels_then_cleans_up(self):
        self.send(1,"browser_batch",{"steps":[{"action":"wait"}]})
        until=time.monotonic()+2
        while not (self.root/"browser-wait").exists() and time.monotonic()<until:
            time.sleep(.01)
        self.process.stdin.close()
        self.process.wait(timeout=4)
        self.assertTrue((self.root/"browser-stopped").exists())
        self.assertTrue((self.root/"closed").exists())
        self.assertFalse((self.root/"browser-actions").exists())

if __name__ == "__main__":
    unittest.main()
