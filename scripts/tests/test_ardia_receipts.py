"""Checks that verified Ardia batches can include cleanup without extra captures."""
import json
from pathlib import Path
import subprocess
import sys
import unittest

ADAPTER = Path(__file__).resolve().parents[2] / "integrations/ardia/godspeed_ardia.py"

class ArdiaReceipts(unittest.TestCase):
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


if __name__ == "__main__":
    unittest.main()
