#!/usr/bin/env python3
"""Execute a saved local GODSPEED plan and print a verified receipt."""

import argparse
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory


ROOT = Path(__file__).resolve().parents[1]


def prepare(plan, native_driver, ardia_adapter):
    if not isinstance(plan, dict) or set(plan) not in ({"native"}, {"ardia"}):
        raise ValueError("Provide one saved plan under native or ardia.")
    route, arguments = next(iter(plan.items()))
    if not isinstance(arguments, dict):
        raise ValueError("The plan arguments must be a JSON object.")

    if route == "ardia":
        steps = arguments.get("steps")
        if not isinstance(steps, list) or not all(isinstance(step, dict) for step in steps):
            raise ValueError("The Ardia plan needs browser steps.")
        final = next(((number, step) for number, step in reversed(list(enumerate(steps, 1)))
                      if step.get("action") != "close_tab"), None)
        if final is None or final[1].get("action") != "wait_for":
            raise ValueError("The final Ardia work step must be a wait_for verification.")
        return route, [sys.executable, str(ardia_adapter), "--args-file"], {
            **arguments, "extended": True, "compact": True,
        }, final[0]

    def checked_job(job):
        if (not isinstance(job, dict) or not isinstance(job.get("app"), str) or not job["app"].strip()
                or not isinstance(job.get("steps"), list) or not job["steps"] or not job.get("done_when")):
            raise ValueError("Each native job needs an app, explicit steps, and a done_when check.")
        return {**job, "strict_background": True, "pin_window": True, "compact": True, "return_state": False}

    if "jobs" in arguments:
        jobs = arguments["jobs"]
        if set(arguments) != {"jobs"} or not isinstance(jobs, list) or len(jobs) not in (2, 3):
            raise ValueError("A parallel native plan needs two or three jobs.")
        return "native_parallel", [str(native_driver), "call", "parallel_batches", "--args-file"], {
            "jobs": [checked_job(job) for job in jobs],
        }, [job.get("app") for job in jobs]
    return route, [str(native_driver), "call", "batch", "--args-file"], checked_job(arguments), None


def verified(route, receipt, expected):
    if receipt.get("isError") is not False:
        return False
    if route == "native":
        return receipt.get("_meta", {}).get("godspeed/batch", {}).get("completion") == "verified"
    progress = receipt.get("structuredContent", {})
    if route == "ardia":
        return (progress.get("status") == "completed" and progress.get("cleanup_confirmed") is True
                and expected in progress.get("passed_checks", []))
    jobs = progress.get("jobs", [])
    return ([job.get("app") for job in jobs] == expected
            and all(job.get("is_error") is False
                    and job.get("metadata", {}).get("godspeed/batch", {}).get("completion") == "verified"
                    for job in jobs))


def execute(command, arguments):
    with TemporaryDirectory(prefix="godspeed-plan-") as directory:
        path = Path(directory) / "arguments.json"
        path.write_text(json.dumps(arguments), encoding="utf-8")
        with subprocess.Popen(command + [str(path)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                              env={**os.environ, "OPEN_COMPUTER_USE_MODEL_HELPERS": "0",
                                   "OPEN_COMPUTER_USE_BACKGROUND_ONLY": "1", "OPEN_COMPUTER_USE_FOCUS_BORROW": "0"}) as child:
            previous = signal.signal(signal.SIGTERM, lambda sig, _: child.send_signal(sig))
            try:
                stdout, stderr = child.communicate()
            finally:
                signal.signal(signal.SIGTERM, previous)
        return child.returncode, stdout, stderr


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("plan", type=Path)
    parser.add_argument("--native-driver", type=Path,
                        default=Path("/Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse"))
    parser.add_argument("--ardia-adapter", type=Path, default=ROOT / "integrations/ardia/godspeed_ardia.py")
    args = parser.parse_args()
    try:
        route, command, arguments, expected = prepare(
            json.loads(args.plan.read_text(encoding="utf-8")), args.native_driver, args.ardia_adapter,
        )
    except (OSError, ValueError) as error:
        print(json.dumps({"status": "not_sent", "verified": False, "error": str(error)}))
        return 2
    try:
        exit_code, stdout, stderr = execute(command, arguments)
    except (OSError, ValueError) as error:
        print(json.dumps({"status": "outcome_unknown", "verified": False, "error": str(error)}))
        return 1
    try:
        receipt = json.loads(stdout)
        passed = exit_code == 0 and verified(route, receipt, expected)
    except (ValueError, AttributeError, TypeError):
        print(json.dumps({"status": "outcome_unknown", "verified": False, "driver_exit_code": exit_code,
                          "error": stderr.strip() or "The local driver returned no usable receipt."}))
        return 1
    print(json.dumps({"status": "verified" if passed else "unconfirmed", "verified": passed,
                      "driver_exit_code": exit_code, "receipt": receipt}))
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
