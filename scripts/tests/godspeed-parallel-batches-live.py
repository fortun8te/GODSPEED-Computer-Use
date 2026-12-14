#!/usr/bin/env python3
"""Verify one-request native scheduling, receipts, and cancellation on owned fixtures."""
import argparse
from contextlib import ExitStack
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
from time import monotonic

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("bench", ROOT / "scripts/godspeed-native-four-task-bench.py")
bench = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(bench)


def idle_if_passive():
    if os.environ.get("GODSPEED_TEST_PASSIVE") != "1":
        return
    import Quartz
    session = Quartz.CGSessionCopyCurrentDictionary()
    values = subprocess.check_output(["ioreg", "-r", "-c", "IOHIDSystem", "-d", "1"], text=True)
    idle = re.search(r'"HIDIdleTime"\s*=\s*(\d+)', values)
    if (session.get("CGSSessionScreenIsLocked",False) or Quartz.CGDisplayIsAsleep(Quartz.CGMainDisplayID())
            or not idle or int(idle.group(1)) < 8_000_000_000):
        raise SystemExit("HOLD desktop locked or active")


def run(driver, root, stack, compare_driver=None, recovery_only=False):
    cases = []
    for index in range(2):
        folder = root / str(index)
        folder.mkdir()
        for name in ("other-file.txt", "target-file.txt"):
            (folder / name).write_text("Owned benchmark fixture.\n")
        identifier, executable = bench.compile_fixture(folder)
        idle_if_passive()
        app = stack.enter_context(subprocess.Popen(
            [str(executable)], env={**os.environ, "GODSPEED_BENCH_FIXTURE_ROOT": str(folder)},
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        ))
        stack.callback(app.terminate)
        _, ready = bench.read_receipt(folder, lambda *_: True)
        if not ready:
            raise RuntimeError("The native fixture failed to start")
        cases.append({"id": identifier, "path": str(folder)})

    if compare_driver is None:
        logs = stack.enter_context(tempfile.TemporaryFile())
        client = bench.MCP(driver, logs, client="parallel-group-fixture")
        stack.callback(client.close)

    def state(case):
        return json.loads((Path(case["path"]) / "state.json").read_text())

    def all_states():
        return [state(case) for case in cases]

    def request(args):
        return client.request(
            "tools/call", {"name": "parallel_batches", "arguments": args}, timeout=110,
        )[0]

    def local_command(args, executable=driver):
        (root / "jobs.json").write_text(json.dumps(args))
        return [str(executable), "call", "parallel_batches", "--args-file", "jobs.json"]

    def job(case, tag):
        pattern = f"{tag} {{n}}\nStatus: filed\nSource: target-file.txt"
        return {
            "app": case["id"], "extended": True,
            "templates": {"round": [
                {"set_value": "Benchmark document"}, {"click": "other-file.txt"},
                {"set_value": "Benchmark document"}, {"click": "target-file.txt"},
            ]},
            "steps": [{
                "use": "round", "range": [1, 27], "values": [f"{tag} {{n}}\nStatus: triage", pattern],
                "checkpoint": {"every": 3, "text": pattern},
            }],
            "done_when": [{"field": "Benchmark document", "equals": pattern.replace("{n}", "27"),
                           "since_start": "changed"}],
        }

    def expected(tag):
        rows = []
        for n in range(1, 28):
            rows.extend([
                {"file": "other-file.txt", "document": f"{tag} {n}\nStatus: triage"},
                {"file": "target-file.txt", "document": f"{tag} {n}\nStatus: filed\nSource: target-file.txt"},
            ])
        return rows

    def assert_background(initial, after):
        if os.environ.get("GODSPEED_TEST_PASSIVE") == "1":
            assert not after["pointerChanged"] and not after["everKey"] and not after["active"]
            assert after["frontPID"] == initial["frontPID"]
        assert after["activations"] == initial["activations"]
        assert after["foregroundChanges"] == initial["foregroundChanges"]

    def malformed(*, local=False):
        jobs = [job(case, "Preflight refusal") for case in cases]
        jobs[1]["steps"][0]["checkpoint"]["timeout_ms"] = True
        before = all_states()
        args = {"jobs": jobs}
        if local:
            process = subprocess.run(local_command(args), cwd=root, capture_output=True, text=True, timeout=110)
            assert process.returncode == 1 and "wait time must be a finite number" in process.stderr, (
                process.stdout, process.stderr,
            )
        else:
            reply = request(args)
            assert reply.get("error", {}).get("data", {}).get("delivery_state") == "not_sent", reply
        for initial, after in zip(before, all_states()):
            assert initial["selectionHistory"] == after["selectionHistory"]
            assert initial["document"] == after["document"]

    def long_pair(tag, *, local=False, executable=driver, environment=None):
        idle_if_passive()
        before = all_states()
        args = {"jobs": [job(case, tag) for case in cases]}
        started = monotonic()
        if local:
            process = subprocess.run(
                local_command(args, executable),
                cwd=root, env=environment, capture_output=True, text=True, timeout=110,
            )
            assert process.returncode == 0, (process.stdout, process.stderr)
            reply = {"result": json.loads(process.stdout)}
        else:
            reply = request(args)
        seconds = monotonic() - started
        assert "error" not in reply, reply
        body = reply["result"]
        assert not body["isError"], body
        rows = body["structuredContent"]["jobs"]
        assert [row["app"] for row in rows] == [case["id"] for case in cases], rows
        assert all(row["metadata"]["godspeed/telemetry"]["parallel_native_batch"] == 1 for row in rows), rows
        overlap = min(row["finished_ms"] for row in rows) - max(row["started_ms"] for row in rows)
        shortest = min(row["finished_ms"] - row["started_ms"] for row in rows)
        assert overlap > 0 and overlap >= shortest / 2, rows
        assert sum(item["text"].count("9 checkpoints passed.") for item in body["content"]) == 2, body
        for initial, after in zip(before, all_states()):
            assert after["selectionHistory"][len(initial["selectionHistory"]):] == expected(tag)
            assert_background(initial, after)
        return {"seconds": seconds, "overlap_ms": overlap, "verified_jobs": 2, "checkpoints": 18,
                "response_text_bytes":sum(len(item.get("text","").encode()) for item in body["content"]),
                "response_json_bytes":len(json.dumps(body, separators=(",",":")).encode())}

    def failed_completion():
        jobs = [{
            "app": case["id"],
            "steps": [{"tool": "set_value", "label": "Benchmark document", "value": "Saved value"}],
            "done_when": [{"field": "Benchmark document", "equals": expected}],
        } for case, expected in zip(cases, ("Saved value", "Missing value"))]
        before = all_states()
        process = subprocess.run(
            local_command({"jobs": jobs}), cwd=root, capture_output=True, text=True, timeout=20,
        )
        assert process.returncode == 1 and process.stdout, (process.stdout, process.stderr)
        result = json.loads(process.stdout)
        assert result["isError"], result
        rows = result["structuredContent"]["jobs"]
        assert [row["is_error"] for row in rows] == [False, True], rows
        for initial, after in zip(before, all_states()):
            assert after["document"] == "Saved value"
            assert_background(initial, after)

    def saved_plan_recovery():
        field = "Benchmark document"
        marker = "Release checkpoint 235971"
        final = "Recovered 24"
        def write(value):
            return {"tool": "set_value", "label": field, "value": value}

        source = {"jobs": [
            {"app": cases[0]["id"], "extended": True,
             "templates": {"row": [{"set_value": field}, {"click": "target-file.txt"}]}, "steps": [
                write("Before stop"), {"tool": "wait", "text": marker, "timeout_ms": 700},
                {"use": "row", "range": [1, 24], "values": ["Recovered {n}"],
                 "checkpoint": {"every": 3, "text": "Recovered {n}"}}],
             "done_when": [{"field": field, "equals": final}]},
            {"app": cases[1]["id"], "steps": [write("Independent completion")],
             "done_when": [{"field": field, "equals": "Independent completion"}]},
        ]}
        before = all_states()
        stopped = subprocess.run(local_command(source), cwd=root, capture_output=True, text=True, timeout=20)
        assert stopped.returncode == 1, (stopped.stdout, stopped.stderr)
        failure = json.loads(stopped.stdout)
        text = "\n".join(part["text"] for part in failure["content"])
        token = re.search(r"Resume ([0-9A-Fa-f-]{36}):", text)
        assert token, text
        assert all_states()[0]["document"] == "Before stop"
        assert all_states()[1]["document"] == "Independent completion"

        def local_batch(args):
            (root / "resume.json").write_text(json.dumps(args))
            return subprocess.run([str(driver), "call", "batch", "--args-file", "resume.json"], cwd=root,
                                  capture_output=True, text=True, timeout=20)

        args = {"resume": token[1], "resume_plan": source, "compact": True, "return_state": False}
        changed = json.loads(json.dumps(source))
        changed["jobs"][0]["templates"]["row"][1]["click"] = "other-file.txt"
        rejected = local_batch({**args, "resume_plan": changed})
        assert rejected.returncode == 1 and "does not match the checkpoint" in rejected.stderr, rejected
        assert all_states()[0]["selectionHistory"] == before[0]["selectionHistory"]

        release = local_batch({"app": cases[0]["id"], "pin_window": True, "strict_background": True, "steps": [write(marker)]})
        assert release.returncode == 0, release
        resumed = local_batch(args)
        assert resumed.returncode == 0, (resumed.stdout, resumed.stderr)
        result = json.loads(resumed.stdout)
        assert not result["isError"], result
        after = all_states()
        assert after[0]["document"] == final
        assert after[0]["selectionHistory"][len(before[0]["selectionHistory"]):] == [
            {"file": "target-file.txt", "document": f"Recovered {number}"} for number in range(1, 25)
        ]
        assert after[1]["document"] == "Independent completion"
        duplicate = local_batch(args)
        assert duplicate.returncode == 1, duplicate
        assert all_states()[0]["selectionHistory"] == after[0]["selectionHistory"]
        for initial, final_state in zip(before, after):
            assert_background(initial, final_state)
        return {"missing_check_resumed": True, "verified_selections": 24, "wrong_plan_refused": True,
                "duplicate_sent_input": False}

    def cancellation(*, local=False):
        jobs = []
        for index, case in enumerate(cases):
            jobs.append({
                "app": case["id"],
                "steps": [
                    {"tool": "set_value", "label": "Benchmark document", "value": f"Pause {index}"},
                    {"tool": "wait", "text": "Never-present checkpoint 594691", "timeout_ms": 30_000},
                    {"tool": "set_value", "label": "Benchmark document", "value": f"Not reached {index}"},
                ],
                "done_when": [{"field": "Benchmark document", "equals": f"Not reached {index}"}],
            })
        before = all_states()
        with ExitStack() as cleanup:
            if local:
                process = cleanup.enter_context(subprocess.Popen(
                    local_command({"jobs": jobs}), cwd=root, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                ))
                cleanup.callback(process.terminate)
            else:
                ident = client.send("tools/call", {"name": "parallel_batches", "arguments": {"jobs": jobs}})
            for index, case in enumerate(cases):
                _, ready = bench.read_receipt(
                    Path(case["path"]), lambda _, snapshot: snapshot.get("document") == f"Pause {index}", timeout=8,
                )
                assert ready, case
            if local:
                process.terminate()
                process.communicate(timeout=8)
                assert process.returncode < 0
            else:
                client.request("notifications/cancelled", {"requestId": ident, "reason": "Fixture cancellation"}, notify=True)
                reply = client.receive(ident, 8)[0]["result"]
                assert reply["isError"], reply
                for row in reply["structuredContent"]["jobs"]:
                    receipt = row["metadata"]["godspeed/batch"]
                    assert receipt["stop"] == "cancelled" and receipt["not_run"] == 1, row
        for index, (initial, after) in enumerate(zip(before, all_states())):
            assert after["document"] == f"Pause {index}"
            assert_background(initial, after)
        for case in cases:
            arguments = {
                "app": case["id"], "pin_window": True,
                "steps": [{"set_value": "Benchmark document", "value": "Slot released"}],
            }
            reply = client.request("tools/call", {"name": "batch", "arguments": arguments}, timeout=8)[0]
            _, released = bench.read_receipt(
                Path(case["path"]), lambda _, snapshot: snapshot.get("document") == "Slot released",
            )
            assert "error" not in reply and not reply["result"]["isError"] and released, reply
        return {"jobs_cancelled": 2, "slots_reused": 2}

    if compare_driver is not None:
        drivers = {"installed": driver, "candidate": compare_driver}
        series = {arm: [] for arm in drivers}
        for index in range(4):
            order = tuple(drivers) if index % 2 == 0 else tuple(reversed(drivers))
            for arm in order:
                environment = {
                    **os.environ,
                    "OPEN_COMPUTER_USE_AGENT_SOCKET_NAMESPACE": f"{root.name}-{arm}",
                    "OPEN_COMPUTER_USE_DEBUG_INPUT_FALLBACKS": "0",
                    "OPEN_COMPUTER_USE_MODEL_HELPERS": "0",
                }
                series[arm].append(long_pair(
                    f"Test run {index + 1} pass {order.index(arm) + 1}", local=True, executable=drivers[arm], environment=environment,
                ))
        return series

    if recovery_only:
        return {"saved_plan_recovery": saved_plan_recovery()}
    client.handshake()
    tools = client.request("tools/list", {})[0]["result"]["tools"]
    assert any(tool["name"] == "parallel_batches" for tool in tools)
    malformed()
    mcp_runs = [long_pair(f"Group benchmark {index}") for index in range(1, 3)]
    local_runs = [long_pair(f"Local group {index}", local=True) for index in range(1, 3)]
    malformed(local=True)
    failed_completion()
    return {
        "runs": mcp_runs,
        "local_runs": local_runs,
        "cancellation": cancellation(),
        "local_cancellation": cancellation(local=True),
        "local_partial_failure_reported": True,
        "malformed_sent_input": False,
        "saved_plan_recovery": saved_plan_recovery(),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--driver", type=Path, default=Path("/Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse"))
    parser.add_argument("--compare-driver", type=Path, help="Interleave four verified local replays per binary")
    parser.add_argument("--recovery-only", action="store_true", help="Run the saved-plan recovery check only")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    compare_driver = args.compare_driver.resolve() if args.compare_driver else None
    with tempfile.TemporaryDirectory(prefix="gs-parallel-group-") as directory, ExitStack() as stack:
        outcome = run(args.driver.resolve(), Path(directory), stack, compare_driver, args.recovery_only)
    result = json.dumps(outcome, indent=2) + "\n"
    if args.output:
        args.output.write_text(result)
    else:
        print(result, end="")


if __name__ == "__main__":
    main()
