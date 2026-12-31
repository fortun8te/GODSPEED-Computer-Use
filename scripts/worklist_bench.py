#!/usr/bin/env python3
"""Run the synthetic sheet and inbox jobs against their independently labeled outcomes."""

import argparse
from collections import Counter
from copy import deepcopy
import json
from pathlib import Path
from statistics import median
import sys
from time import perf_counter_ns

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "scripts" / "tests" / "fixtures" / "worklist_cases.json"


def action_key(action):
    if isinstance(action, dict) and action.keys() == {"id", "value"}:
        row_id, value = action["id"], action["value"]
        if isinstance(row_id, str) and isinstance(value, str):
            return row_id, value
    elif isinstance(action, str):
        return (action,)
    return ()


def compare_report(actual, expected):
    errors = {}
    for key, items in expected.items():
        observed = actual.get(key) if isinstance(actual, dict) else None
        if not isinstance(observed, list):
            errors[key] = {"invalid": True}
            continue
        actual_counts = Counter(map(action_key, observed))
        expected_counts = Counter(map(action_key, items))
        missing = sum((expected_counts - actual_counts).values())
        unexpected = sum((actual_counts - expected_counts).values())
        if missing or unexpected:
            errors[key] = {"missing": missing, "unexpected": unexpected}
    return errors


def check_job(case, planner, apply_sheet):
    request = deepcopy(case["input"])
    receipt = planner(request)
    failures = compare_report(receipt, case["expected"])
    if request != case["input"]:
        failures["plan_mutated_input"] = True
    if not isinstance(receipt, dict):
        return failures
    if case["input"]["kind"] == "inbox":
        if receipt.keys() != case["expected"].keys():
            failures["inbox_receipt_shape"] = True
        return failures

    latest = case.get("latest_rows", case["input"]["rows"])
    original_receipt = deepcopy(receipt)
    rows = deepcopy(latest)
    after = apply_sheet(receipt, rows)
    if after != case["after"]:
        failures["final_rows"] = True
    if rows != latest or receipt != original_receipt:
        failures["apply_mutated_input"] = True

    replay_rows = deepcopy(after)
    if apply_sheet(receipt, replay_rows) != case["after"]:
        failures["replay_rows"] = True
    if replay_rows != after or receipt != original_receipt:
        failures["replay_mutated_input"] = True

    if "rerun" in case:
        rerun_request = {**deepcopy(case["input"]), "rows": deepcopy(after)}
        unmodified_request = deepcopy(rerun_request)
        rerun = planner(rerun_request)
        if errors := compare_report(rerun, case["rerun"]):
            failures["rerun_plan"] = errors
        if rerun_request != unmodified_request:
            failures["rerun_mutated_input"] = True
    return failures


def sample(cases, planner, apply_sheet, forbidden):
    start = perf_counter_ns()
    failures = []
    for case in cases:
        attempts = len(forbidden)
        try:
            checks = check_job(case, planner, apply_sheet)
        except Exception as error:
            checks = {"evaluation_error": type(error).__name__}
        if len(forbidden) != attempts:
            checks["external_action_attempts"] = len(forbidden) - attempts
        if checks:
            failures.append({"case": case["name"], "checks": checks})
    return (perf_counter_ns() - start) / 1_000_000, failures


def run_family(cases, repeats, planner, apply_sheet, forbidden):
    if not cases:
        raise ValueError("worklist benchmark family has no cases")
    first_ms, first_failures = sample(cases, planner, apply_sheet, forbidden)
    measurements = []
    failures = []
    for index in range(repeats):
        elapsed_ms, errors = sample(cases, planner, apply_sheet, forbidden)
        measurements.append(elapsed_ms)
        if errors:
            failures.append({"pass": index + 1, "failures": errors})
    failed_jobs = len(first_failures) + sum(len(result["failures"]) for result in failures)
    return {
        "cases_per_pass": len(cases),
        "first_pass": {"elapsed_ms": first_ms, "failures": first_failures},
        "warm_passes": {
            "count": repeats,
            "median_ms": median(measurements),
            "min_ms": min(measurements),
            "max_ms": max(measurements),
            "failures": failures,
        },
        "verified_jobs": len(cases) * (1 + repeats) - failed_jobs,
        "failed_jobs": failed_jobs,
        "ok": failed_jobs == 0,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--family", choices=("sheet", "inbox"))
    parser.add_argument("--repeats", type=int, default=20, help="warm passes per family")
    args = parser.parse_args()
    if args.repeats < 1:
        parser.error("--repeats must be at least one")

    forbidden = []

    def reject_external_action(event, _args):
        if event.startswith(("socket.", "subprocess.")) or event in {
            "os.exec", "os.fork", "os.forkpty", "os.posix_spawn", "os.system",
        }:
            forbidden.append(event)
            raise PermissionError("worklist benchmark attempted external activity")

    sys.addaudithook(reject_external_action)
    sys.path.insert(0, str(ROOT / "integrations" / "ardia"))
    import godspeed_worklists

    cases = json.loads(FIXTURE.read_text(encoding="utf-8"))
    families = (args.family,) if args.family else ("sheet", "inbox")
    results = {
        family: run_family(
            [case for case in cases if case["input"]["kind"] == family],
            args.repeats, godspeed_worklists.plan, godspeed_worklists.apply_sheet, forbidden,
        )
        for family in families
    }
    ok = not forbidden and all(result["ok"] for result in results.values())
    print(json.dumps({
        "scope": "Synthetic jobs in memory, including readback, replay and checks. "
                 "First pass starts after Python import and fixture load. "
                 "Use --family for a first pass in a fresh process for one family.",
        "external_action_attempts": len(forbidden),
        "families": results,
        "ok": ok,
    }, indent=2))
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
