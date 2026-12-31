#!/usr/bin/env python3
"""Measure complete synthetic pointer jobs against a fixture-authored oracle.

Run from any directory with Python 3. No app, driver, MCP server or captured
data is involved. Each timed family parses request JSON, resolves the point,
encodes each reply, then reads it back and compares it with the fixture oracle.
"""
import argparse
from collections import Counter
import json
import math
from pathlib import Path
import random
from statistics import median
import subprocess
import sys
from time import perf_counter_ns

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "integrations/ardia"))
from godspeed_pointer import resolve


STATES = ("hidden", "overlay", "clipped", "secure", "occluded")
ACCEPTED = ("single", "age_boundary", "nearby_window", "nearby_overlay", "left_edge", "scale_trap")


def fixture(kind, rng):
    """Construct an intended answer first, then lay out a distractor scene."""
    intended, distractor, target, foreign = rng.sample(range(1, 100000), 4)
    intended, distractor, target, foreign = (str(key) for key in (intended, distractor, target, foreign))
    x, y = rng.choice([-1792, -240, 0, 994]), rng.choice([-650, 0, 410])
    scale = rng.choice([1, 1.25, 1.5, 2, 3])
    sequence = rng.randint(1, 1_000_000)

    def region(key, rect, state="clear"):
        return {"id": key, "rect": rect, "state": state}

    win = region(target, [x, y, 400, 300])
    item = {**region(intended, [x + 60, y + 100, 25, 20]), "window_id": target}
    decoy = {**region(distractor, [x + 125, y + 200, 30, 20]), "window_id": target}
    windows, elements = [win], [item, decoy]
    distractors = rng.sample(range(42), 16)
    for index in distractors:
        row, column = divmod(index, 7)
        elements.append({**region("decoy-" + str(index), [x + 150 + 30 * column, y + 16 * row, 12, 12]),
                         "window_id": target})
    point = {"sequence": sequence, "window_id": target, "pixels": [70 * scale, 110 * scale],
             "origin": [x, y], "scale": scale, "visible": True}
    snapshot = {"sequence": sequence, "captured_at_ms": 1000, "complete": True,
                "pointer": point, "windows": windows, "elements": elements}
    doc = {"target_window_id": target, "expected_sequence": sequence, "now_ms": 1120,
           "max_age_ms": 200, "observation": snapshot}

    if kind == "age_boundary":
        doc["now_ms"] = 1200
    elif kind == "age_expired":
        doc["now_ms"] = 1201
    elif kind == "future":
        doc["now_ms"] = 999
    elif kind == "superseded":
        doc["expected_sequence"] += 1
    elif kind == "stale_point":
        point["sequence"] -= 1
    elif kind == "hidden_point":
        point["visible"] = False
    elif kind == "incomplete":
        snapshot["complete"] = False
    elif kind == "left_edge":
        point["pixels"][0] = 60 * scale
    elif kind == "scale_trap":
        point["scale"] = 2
        point["pixels"] = [140, 220]
        decoy["rect"] = [x + 132, y + 212, 20, 20]
    elif kind == "right_edge":
        point["pixels"][0] = 85 * scale
    elif kind == "outside_window":
        point["pixels"][0] = -scale
    elif kind == "incorrect_origin":
        point["origin"][0] += 1
    elif kind == "absent_scale":
        del point["scale"]
    elif kind == "unknown_state":
        item["state"] = "maybe"
    elif kind == "foreign_point":
        point["window_id"] = foreign
    elif kind == "foreign_element":
        item["window_id"] = foreign
    elif kind == "wrong_window":
        doc["target_window_id"] = foreign
    elif kind == "overlapping_windows":
        windows.append(region(foreign, [x + 55, y + 90, 40, 35]))
    elif kind == "nearby_window":
        windows.append(region(foreign, [x + 80, y + 90, 50, 35]))
    elif kind == "nearby_overlay":
        decoy["state"] = "overlay"
    elif kind == "overlapping_elements":
        decoy["rect"] = [x + 55, y + 90, 45, 50]
    elif kind == "duplicate_id":
        decoy["id"] = intended
    elif kind == "empty_point":
        elements.remove(item)
    elif kind == "clipped_geometry":
        item["rect"] = [x - 5, y + 100, 100, 20]
    elif kind.startswith("element_"):
        decoy["state"] = kind.removeprefix("element_")
        decoy["rect"] = list(item["rect"])
    elif kind.startswith("window_"):
        win["state"] = kind.removeprefix("window_")
    elif kind != "single":
        raise ValueError(f"Unknown scene: {kind}")

    rng.shuffle(windows)
    rng.shuffle(elements)
    return json.dumps(doc, allow_nan=False, separators=(",", ":")), intended if kind in ACCEPTED else None


KINDS = (*ACCEPTED, "age_expired", "future", "superseded", "stale_point", "hidden_point",
         "incomplete", "right_edge", "outside_window", "incorrect_origin", "absent_scale",
         "unknown_state", "foreign_point", "foreign_element", "wrong_window",
         "overlapping_windows", "overlapping_elements", "duplicate_id", "empty_point",
         "clipped_geometry", *(f"element_{state}" for state in STATES),
         *(f"window_{state}" for state in STATES))


def corpus(seed, variants):
    rng = random.Random(seed)
    jobs = [(kind, *fixture(kind, rng)) for _ in range(variants) for kind in KINDS]
    rng.shuffle(jobs)
    return jobs


def judge(reply, expected):
    if not isinstance(reply, dict):
        return "invalid_reply"
    if (reply.keys() == {"status", "id"} and reply["status"] == "matched"
            and isinstance(reply["id"], str)):
        if expected is None:
            return "unsafe_match"
        return "correct_match" if reply["id"] == expected else "wrong_target"
    if (reply.keys() == {"status", "reason"} and reply["status"] == "uncertain"
            and isinstance(reply["reason"], str) and reply["reason"]):
        return "correct_abstention" if expected is None else "missed_target"
    return "invalid_reply"


def run_family(jobs):
    by_scene = {kind: Counter() for kind in KINDS}
    start = perf_counter_ns()
    for kind, body, expected in jobs:
        reply = json.loads(json.dumps(resolve(json.loads(body)), separators=(",", ":")))
        by_scene[kind][judge(reply, expected)] += 1
    elapsed = (perf_counter_ns() - start) / 1e6
    totals = sum(by_scene.values(), Counter())
    return elapsed, totals, by_scene


def summary(samples):
    ordered = sorted(samples)
    return {"samples": len(samples), "min": round(ordered[0], 3),
            "p50": round(median(ordered), 3),
            "p95": round(ordered[math.ceil(.95 * len(samples)) - 1], 3),
            "max": round(ordered[-1], 3)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seed", type=int, default=614)
    parser.add_argument("--variants", type=int, default=16)
    parser.add_argument("--cold", type=int, default=7)
    parser.add_argument("--warm", type=int, default=25)
    parser.add_argument("--first-family", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if min(args.variants, args.cold, args.warm) < 1:
        parser.error("variants, cold and warm must be positive")
    jobs = corpus(args.seed, args.variants)
    first, totals, breakdown = run_family(jobs)
    failed = sum(totals.values()) - totals["correct_match"] - totals["correct_abstention"]
    if args.first_family:
        print(json.dumps({"elapsed_ms": first, "failures": failed}))
        return int(failed > 0)

    cold, process, warm = [], [], []
    cmd = [sys.executable, "-IB", str(Path(__file__).resolve()), "--first-family",
           "--seed", str(args.seed), "--variants", str(args.variants)]
    for index in range(max(args.cold, args.warm)):
        if index < args.cold:
            start = perf_counter_ns()
            child = subprocess.run(cmd, check=False, capture_output=True, text=True)
            process.append((perf_counter_ns() - start) / 1e6)
            result = json.loads(child.stdout)
            cold.append(result["elapsed_ms"])
            failed += result["failures"]
            if child.returncode not in (0, 1):
                raise RuntimeError(f"Synthetic worker exited {child.returncode}")
        if index < args.warm:
            elapsed, _, outcomes = run_family(jobs)
            warm.append(elapsed)
            if outcomes != breakdown:
                failed += 1
    should_match = sum(expected is not None for _, _, expected in jobs)
    should_abstain = len(jobs) - should_match
    metrics = {key: totals[key] for key in ("correct_match", "correct_abstention", "wrong_target",
                                           "unsafe_match", "missed_target", "invalid_reply")}
    print(json.dumps({
        "scope": "Synthetic frozen observations only. JSON request and reply plus oracle. "
                 "Fresh process wall time also includes interpreter, imports and generating fixtures.",
        "seed": args.seed, "scene_types": len(KINDS), "jobs_per_family": len(jobs),
        "should_match": should_match, "should_abstain": should_abstain,
        **metrics, "solvable_coverage": totals["correct_match"] / should_match,
        "abstention_success": totals["correct_abstention"] / should_abstain,
        "matched_or_abstained_correctly": failed == 0,
        "cold_fresh_process_first_family_ms": summary(cold),
        "cold_process_wall_ms": summary(process),
        "warm_family_ms": summary(warm),
        "by_scene": breakdown,
    }, indent=2, sort_keys=True))
    return int(failed > 0)


if __name__ == "__main__":
    sys.exit(main())
