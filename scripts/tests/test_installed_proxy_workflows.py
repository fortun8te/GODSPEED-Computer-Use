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

PROXY = Path.home() / "bin/cua-bg-proxy.py"
LOADER = """
import importlib.util, sys, types
from pathlib import Path
root = Path(sys.argv[2])
import os
sys.path.insert(0, os.path.expanduser("~/bin"))
import godspeed_live
godspeed_live.LIVE_DIR = str(root / "live")
def batch(args, validate_only=False):
    action = args["steps"][0]["action"]
    if action == "screenshot":
        return {"content":[{"type":"text","text":"Screenshots need a separate tool. Nothing was sent."}], "isError":True}
    if validate_only:
        return {"isError":False}
    with (root/"browser-actions").open("a") as log:
        log.write(action+"\\n")
    return {"content": [{"type": "text", "text": action}], "isError": False}
sys.modules["godspeed_ardia"] = types.SimpleNamespace(
    handle_batch=batch, handle=lambda args: batch({"steps":[args]}), close_session=lambda:None)
sys.argv = [sys.argv[1], sys.executable, str(root/"GODSPEED.app.py"), str(root)]
spec = importlib.util.spec_from_file_location("proxy_under_test", sys.argv[0])
proxy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(proxy)
proxy.record_godspeed_failure = lambda *args: None
proxy.ensure_gsd1_ready = lambda: (root / "helper-started").touch()
original_glow = proxy.Glow
def legacy_glow():
    (root / "legacy-glow-started").touch()
    return original_glow()
proxy.Glow = legacy_glow
proxy.main()
"""
DRIVER = """
import sys,json,time
from pathlib import Path
root=Path(sys.argv[1])
for line in sys.stdin:
    msg=json.loads(line)
    (root/"native-started").touch()
    deadline=time.monotonic()+5
    while not (root/"release").exists() and time.monotonic()<deadline:
        time.sleep(.01)
    receipt={"completion":"unmet" if (root/"unmet").exists() else "none"}
    print(json.dumps({"jsonrpc":"2.0","id":msg["id"],"result":{
       "isError":False,"content":[{"type":"text","text":"native receipt"}],
       "_meta":{"godspeed/batch":receipt}}}),flush=True)
"""

@unittest.skipUnless(PROXY.is_file(), "requires the installed Godspeed proxy")
class InstalledProxyWorkflows(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / "GODSPEED.app.py").write_text(DRIVER)
        self.process = subprocess.Popen(
            [sys.executable, "-c", LOADER, str(PROXY), str(self.root)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=0,
            env={**os.environ, "GODSPEED_OBSERVATIONS":"0", "OPEN_COMPUTER_USE_MODEL_HELPERS":"0"},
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

    def test_browser_call_cannot_overtake_native_then_browser_workflow(self):
        self.send(1, "batch", {"steps":[{"tool":"query","app":"Finder"},{"tool":"browser","action":"open","url":"https://example.test"}]})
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
        self.send(1, "batch", {"steps":[{"tool":"browser","action":"read"},{"tool":"query","app":"Finder"}],
                               "done_when":{"text":"Expected result"}})
        self.assertTrue(self.reply()["result"]["isError"])
        state = json.loads(next((self.root / "live").glob("*.json")).read_text())
        self.assertFalse(state["ok"])

    def test_cancelled_queued_browser_mutation_reports_nothing_sent(self):
        self.send(1, "batch", {"steps":[{"tool":"query","app":"Finder"},{"tool":"browser","action":"read"}]})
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

    def test_running_cancellation_stops_before_next_backend(self):
        self.send(1, "batch", {"steps":[{"tool":"query","app":"Finder"},{"tool":"browser","action":"open","url":"https://example.test"}]})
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

if __name__ == "__main__":
    unittest.main()
