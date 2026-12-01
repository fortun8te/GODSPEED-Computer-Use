#!/usr/bin/env python3
"""Verify local plan routing and receipt handling without opening apps."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


RUNNER = Path(__file__).resolve().parents[1] / "godspeed-run-plan.py"
STUB = """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args = json.loads(Path(sys.argv[-1]).read_text())
assert os.environ['OPEN_COMPUTER_USE_MODEL_HELPERS'] == '0'
if 'parallel_batches' in sys.argv:
    jobs = [{'app': job['app'], 'is_error': False,
             'metadata': {'godspeed/batch': {'completion': job['done_when'][0]['text']}}}
            for job in args['jobs']]
    print(json.dumps({'isError': False, 'structuredContent': {'jobs': jobs}}))
elif 'call' in sys.argv:
    assert args['strict_background'] is True and args['pin_window'] is True
    status = args['done_when'][0]['text']
    print(json.dumps({'isError': False, '_meta': {'godspeed/batch': {'completion': status}}}))
else:
    print(json.dumps({'isError': False, 'structuredContent': {
        'status': 'completed', 'passed_checks': [2], 'cleanup_confirmed': True,
    }}))
"""


class RunPlanTests(unittest.TestCase):
    def run_plan(self, plan):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            driver = root / "driver"
            driver.write_text(STUB)
            driver.chmod(0o700)
            args = root / "plan.json"
            args.write_text(json.dumps(plan))
            process = subprocess.run(
                [sys.executable, RUNNER, str(args), "--native-driver", str(driver), "--ardia-adapter", str(driver)],
                capture_output=True, text=True, timeout=5,
            )
        return process

    def test_native_weak_evidence_never_counts_as_verified(self):
        arguments = {"app": "Notes", "steps": [{"click": "Save"}], "done_when": [{"text": "verified"}]}
        for completion, exit_status in (("verified", 0), ("weak_evidence", 1)):
            with self.subTest(completion=completion):
                arguments["done_when"][0]["text"] = completion
                result = self.run_plan({"native": arguments})
                self.assertEqual(result.returncode, exit_status, result.stderr)
                self.assertEqual(json.loads(result.stdout)["verified"], exit_status == 0)

    def test_ardia_uses_the_last_work_step_as_its_check(self):
        result = self.run_plan({"ardia": {"steps": [
            {"action": "open", "url": "http://localhost/"},
            {"action": "wait_for", "text": "Saved"},
            {"action": "close_tab"},
        ]}})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(json.loads(result.stdout)["verified"])

    def test_missing_check_is_rejected_before_launch(self):
        result = self.run_plan({"ardia": {"steps": [{"action": "open", "url": "http://localhost/"}]}})
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertEqual(json.loads(result.stdout)["status"], "not_sent")

    def test_native_parallel_requires_verified_completion_on_every_job(self):
        jobs = [{"app": app, "steps": [{"click": "Save"}], "done_when": [{"text": "verified"}]}
                for app in ("Notes", "Finder")]
        self.assertEqual(self.run_plan({"native": {"jobs": jobs}}).returncode, 0)
        jobs[1]["done_when"][0]["text"] = "weak_evidence"
        result = self.run_plan({"native": {"jobs": jobs}})
        self.assertEqual(result.returncode, 1)
        self.assertFalse(json.loads(result.stdout)["verified"])


if __name__ == "__main__":
    unittest.main()
