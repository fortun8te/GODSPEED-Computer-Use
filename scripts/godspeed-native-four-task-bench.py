#!/usr/bin/env python3
"""Measure four scripted tasks using native AppKit, installed Godspeed, and an independent receipt."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import json
import os
from pathlib import Path
import plistlib
import re
import selectors
import subprocess
import tempfile
from time import monotonic, sleep
from uuid import uuid4


FIXTURE = Path(__file__).with_name("tests") / "fixtures" / "MacOSFourTaskFixture.swift"
DOCUMENT = "The first benchmark line.\nThe second benchmark line."
TASKS = (
    ("Multiply 37 × 24", [{"tool": "click", "label": key} for key in
                         ("Digit 3", "Digit 7", "Multiply", "Digit 2", "Digit 4", "Equals")],
     "Result: 888", lambda _, state: state.get("answer") == 888),
    ("Write two lines", [{"tool": "set_value", "label": "Benchmark document", "value": DOCUMENT}],
     "The second benchmark line.", lambda _, state: state.get("document") == DOCUMENT),
    ("Create a folder", [{"tool": "set_value", "label": "Folder name", "value": "Benchmark folder"},
                        {"tool": "click", "label": "Create folder"}],
     "Folder created", lambda root, _: (root / "Benchmark folder").is_dir()),
    ("Select a file", [{"tool": "click", "label": "target-file.txt"}],
     "Selected: target-file.txt", lambda _, state: state.get("selected") == "target-file.txt"),
)


def grouped_tasks():
    return (("Four operations in the same window", [step for _, steps, _, _ in TASKS for step in steps],
             [{"text": expected} for _, _, expected, _ in TASKS],
             lambda root, state: all(check(root, state) for _, _, _, check in TASKS)),)


def compile_fixture(root):
    identifier = "dev.godspeed.fixture." + str(uuid4())
    contents = root / "Godspeed Four Task Fixture.app" / "Contents"
    binary = contents / "MacOS" / "GodspeedFourTaskFixture"
    binary.parent.mkdir(parents=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": identifier, "CFBundleExecutable": binary.name,
        "CFBundleName": "Godspeed Four Task Fixture", "CFBundlePackageType": "APPL",
        "LSUIElement": True,
    }))
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", str(FIXTURE), "-o", str(binary)], check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", str(contents.parent)],
                   check=True, capture_output=True)
    return identifier, binary


def stop_process(process, timeout):
    try:
        process.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        process.terminate()
        try:
            process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=timeout)


def verified_background(run):
    return (run["fixture_activations"] == 0
            and not run["fixture_active_before_or_after"]
            and run["foreground_changes"] == 0
            and run["foreground_same_before_and_after"])


class MCP:
    def __init__(self, binary, stderr, helper=None, client=None):
        environment = {**os.environ, "OPEN_COMPUTER_USE_BACKGROUND_ONLY": "1",
                       "OPEN_COMPUTER_USE_FOCUS_BORROW": "0",
                       "OPEN_COMPUTER_USE_ALLOW_GLOBAL_POINTER_FALLBACKS": "0",
                       "OPEN_COMPUTER_USE_VISUAL_CURSOR": "0", "OPEN_COMPUTER_USE_TRAJECTORY_LOG": "0",
                       "OPEN_COMPUTER_USE_DEBUG_INPUT_FALLBACKS": "1"}
        if helper is not None:
            environment.update({
                "OPEN_COMPUTER_USE_HANDOFF_HELPER": "1" if helper else "0",
                "OPEN_COMPUTER_USE_REFEREE_URL": "http://127.0.0.1:8765" if helper else "0",
                "OPEN_COMPUTER_USE_VISION_URL": "0",
                "OPEN_COMPUTER_USE_RECIPES": "0",
            })
        if client is not None:
            environment["OPEN_COMPUTER_USE_CLIENT"] = client
        environment.pop("OPEN_COMPUTER_USE_DISABLE_APP_AGENT_PROXY", None)
        self.process = subprocess.Popen([str(binary), "mcp"], env=environment, stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=stderr)
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.next_id = 1
        self.pending = b""

    def close(self):
        try:
            self.process.stdin.close()
        except BrokenPipeError:
            pass
        try:
            stop_process(self.process, timeout=4)
        finally:
            self.selector.close()
            self.process.stdout.close()

    def send(self, method, params, notify=False):
        packet = {"jsonrpc": "2.0", "method": method, "params": params}
        if not notify:
            packet["id"] = self.next_id
            self.next_id += 1
        self.process.stdin.write(json.dumps(packet, ensure_ascii=False).encode() + b"\n")
        self.process.stdin.flush()
        return packet.get("id")

    def receive(self, request_id, timeout):
        deadline = monotonic() + timeout
        while monotonic() < deadline:
            if b"\n" in self.pending:
                line, self.pending = self.pending.split(b"\n", 1)
                decoded = json.loads(line)
                if decoded.get("id") == request_id:
                    return decoded, len(line)
            elif self.selector.select(max(0, deadline - monotonic())):
                received = os.read(self.process.stdout.fileno(), 65536)
                if not received:
                    raise RuntimeError("Godspeed closed its MCP output before responding")
                self.pending += received
        raise TimeoutError(f"Godspeed did not answer request {request_id}")

    def request(self, method, params, notify=False, timeout=28):
        request_id = self.send(method, params, notify=notify)
        return None if notify else self.receive(request_id, timeout)

    def handshake(self):
        reply, count = self.request("initialize", {"protocolVersion": "2025-03-26", "capabilities": {},
            "clientInfo": {"name": "Godspeed Four Task Bench", "version": "1"}})
        self.request("notifications/initialized", {}, notify=True)
        tools, list_count = self.request("tools/list", {})
        return {"server": reply["result"]["serverInfo"], "initialize_bytes": count,
                "tools_list_bytes": list_count, "tool_count": len(tools["result"]["tools"])}

    def call(self, name, arguments):
        started = monotonic()
        # Batch can spend up to 75 seconds on the app plus cleanup and readback.
        timeout = 90 if name == "batch" else 28
        payload, raw_bytes = self.request("tools/call", {"name": name, "arguments": arguments}, timeout=timeout)
        result = payload.get("result", {})
        reply = "\n".join(item["text"] for item in result.get("content", []) if item.get("type") == "text")
        if not reply and isinstance(payload.get("error"), dict):
            reply = str(payload["error"].get("message") or "MCP request failed")
        metadata = result.get("_meta") or {}
        telemetry = metadata.get("godspeed/telemetry", {})
        return {"tool": name, "seconds": round(monotonic() - started, 4), "response_text_bytes": len(reply.encode()),
                "response_json_bytes": raw_bytes, "error": bool(payload.get("error") or result.get("isError")),
                "reply": reply, "handoff": metadata.get("godspeed/handoff"),
                "parallel_native_batch": telemetry.get("parallel_native_batch") == 1,
                "native_checkpoint_direct": telemetry.get("native_checkpoint_direct", 0)}


def read_receipt(root, check, timeout=1.5):
    deadline = monotonic() + timeout
    state = {}
    while monotonic() < deadline:
        try:
            state = json.loads((root / "state.json").read_text())
        except FileNotFoundError:
            pass
        if state and check(root, state):
            return state, True
        sleep(0.035)
    return state, False


def trial(client, app, root, task, batch_per_task):
    name, steps, expected, verify = task
    started = monotonic()
    observe = {"compact": True, "max_tree_nodes": 100}
    condition = {"text": expected} if isinstance(expected, str) else expected
    args = {"app": app, "steps": steps, "goal": name, "done_when": condition,
            "compact": True, "effects": False}
    commands_submitted = 1
    if batch_per_task:
        args["steps"] = [{"tool": "get_app_state", **observe}, *steps]
        calls = [client.call("batch", args)]
        commands_submitted += len(steps)
    else:
        snapshot = client.call("get_app_state", {"app": app, **observe})
        calls = [snapshot]
        if not snapshot["error"]:
            window = re.search(r"^Window ID: (\d+)", snapshot["reply"], re.MULTILINE)
            if window:
                args["window_id"] = int(window[1])
            calls.append(client.call("batch", args))
            commands_submitted += len(steps)
    driver_seconds = monotonic() - started
    _, verified = read_receipt(root, verify)
    return {"task": name, "seconds": round(driver_seconds, 4), "mcp_calls": len(calls),
            "native_commands_submitted": commands_submitted, "tool_errors": sum(call["error"] for call in calls),
            "response_text_bytes": sum(call["response_text_bytes"] for call in calls),
            "response_json_bytes": sum(call["response_json_bytes"] for call in calls),
            "independent_pass": verified, "calls": calls}


def choice_trial(client, app, root):
    call = client.call("handoff", {
        "app": app, "goal": "Select target-file.txt in the fixture file list.",
        "done_when": {"text": "Selected: target-file.txt"}, "max_steps": 1, "time_budget_s": 8,
    })
    state, verified = read_receipt(root, lambda _, data: data.get("selected") == "target-file.txt")
    return {"task": "Local file selection", "independent_pass": verified, "selected": state.get("selected"),
            "mcp_calls": 1, "calls": [call]}


def editing_trial(client, app, root, templated=False, parallel=None, extended=False):
    steps = []
    expected_selections = []
    iterations = 27 if extended else 9
    for number in range(1, iterations + 1):
        heading = f"Batch {number}"
        draft = f"{heading}\nStatus: triage"
        final_document = f"{heading}\nStatus: filed\nSource: target-file.txt"
        expected_selections.extend([
            {"file": "other-file.txt", "document": draft},
            {"file": "target-file.txt", "document": final_document},
        ])
        if extended:
            continue
        if templated:
            steps.append({"use": "edit", "values": [draft, final_document]})
        else:
            steps.extend([
                {"tool": "set_value", "label": "Benchmark document", "value": draft},
                {"tool": "click", "label": "other-file.txt"},
                {"tool": "set_value", "label": "Benchmark document", "value": final_document},
                {"tool": "click", "label": "target-file.txt"},
            ])
        if number % 3 == 0:
            steps.append({"tool": "wait", "text": heading, "timeout_ms": 4000})
    arguments = {
        "app": app, "pin_window": True, "steps": steps, "compact": True, "effects": False,
        "done_when": [{"text": heading}, {"text": "Selected: target-file.txt"},
                      {"field": "Benchmark document", "equals": final_document}],
    }
    if templated:
        arguments["templates"] = {"edit": [
            {"set_value": "Benchmark document"}, {"click": "other-file.txt"},
            {"set_value": "Benchmark document"}, {"click": "target-file.txt"},
        ]}
    if extended:
        pattern = "Batch {n}\nStatus: filed\nSource: target-file.txt"
        arguments.update({"extended": True, "return_state": False, "steps": [{
            "use": "edit", "range": [1, iterations], "values": ["Batch {n}\nStatus: triage", pattern],
            "checkpoint": {"every": 3, "text": pattern, "timeout_ms": 4000},
        }]})
    if parallel is not None:
        arguments.update({"strict_background": True, "parallel": parallel,
                          "goal": "Apply the edits and verify the selected file."})
    initial, _ = read_receipt(root, lambda *_: True)
    history_start = len(initial.get("selectionHistory", []))
    request_text = json.dumps({"name": "batch", "arguments": arguments},
                              ensure_ascii=False, separators=(",", ":"), sort_keys=True)
    call = client.call("batch", arguments)
    state, verified = read_receipt(root, lambda _, state: state.get("document") == final_document
                                  and state.get("selected") == "target-file.txt"
                                  and state.get("selectionHistory", [])[history_start:] == expected_selections)
    if parallel is not None:
        verified = verified and call["parallel_native_batch"] == parallel
    if extended:
        checkpoint_count = iterations // 3
        checks_reported = (f"{checkpoint_count} checkpoints passed." in call["reply"].splitlines()
                           or call["reply"].count(": ok (") == checkpoint_count)
        verified = verified and checks_reported and "Not done yet:" not in call["reply"]
    return {"task": "Alternate document edits and file selections", "independent_pass": verified and not call["error"],
            "native_actions": 4 * iterations, "checkpoints": iterations // 3, "mcp_calls": 1, "seconds": call["seconds"],
            "recorded_selections": max(0, len(state.get("selectionHistory", [])) - history_start),
            "request_text": request_text, "response_text_bytes": call["response_text_bytes"], "calls": [call]}


def resume_trial(client, app, root, pinned=False):
    snapshot = client.call("get_app_state", {"app": app, "compact": True})
    window = re.search(r"^Window ID: (\d+)", snapshot["reply"], re.MULTILINE)
    if not window:
        return {"task": "Resume a stopped local workflow", "independent_pass": False, "calls": [snapshot]}
    binding = {"window_id": int(window[1])} if pinned else {}
    initial = client.call("batch", {
        **binding, "app": app, "goal": "Finish the multiplication after the folder is created",
        "steps": [
            {"tool": "click", "label": "Digit 3"},
            {"tool": "set_value", "label": "Folder name", "value": "Benchmark folder"},
            {"tool": "wait", "text": "Folder created", "timeout_ms": 1500},
            *({"tool": "click", "label": key} for key in ("Digit 7", "Multiply", "Digit 2", "Digit 4", "Equals")),
        ],
        "done_when": {"appeared": "Result: 888"}, "compact": True,
    })
    calls = [snapshot, initial]
    token = re.search(r"Resume ([0-9A-Fa-f-]{36})", initial["reply"])
    if not initial["error"] or not token or "3. wait" not in initial["reply"]:
        return {"task": "Resume a stopped local workflow", "independent_pass": False, "calls": calls}
    calls.append(client.call("click", {"app": app, "label": "Create folder"}))
    resume_args = {"resume": token[1], "values": {"step-3-text": "Folder created", "batch-done-1-appeared": "Result: 888"}}
    resumed = client.call("batch", resume_args)
    duplicate = client.call("batch", resume_args)
    calls.extend((resumed, duplicate))
    state, verified = read_receipt(root, lambda folder, data: data.get("answer") == 888
                                   and (folder / "Benchmark folder").is_dir())
    return {"task": "Resume a stopped local workflow", "answer": state.get("answer"),
            "independent_pass": (verified and not resumed["error"] and duplicate["error"]
                                 and "RESUME_NOT_FOUND" in duplicate["reply"]),
            "mcp_calls": len(calls), "calls": calls}


def run_once(binary, fixture, identifier, directory, tasks, batch_per_task, helper=None, resume_chain=False,
             pinned_resume=False, alternating_edits=False, template_edits=False, extended_template_edits=False):
    for name in ("other-file.txt", "target-file.txt"):
        (directory / name).write_text("Owned benchmark fixture.\n")
    environment = {**os.environ, "GODSPEED_BENCH_FIXTURE_ROOT": str(directory)}
    app = subprocess.Popen([str(fixture)], env=environment, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        initial, ready = read_receipt(directory, lambda *_: True)
        if not ready:
            raise RuntimeError("The background fixture failed to start")
        with (directory / "driver.err").open("wb") as stderr:
            client = MCP(binary, stderr, helper=helper)
            try:
                handshake = client.handshake()
                if resume_chain:
                    trials = [resume_trial(client, identifier, directory, pinned=pinned_resume)]
                elif alternating_edits or template_edits or extended_template_edits:
                    trials = [editing_trial(client, identifier, directory, templated=template_edits or extended_template_edits,
                                            extended=extended_template_edits)]
                elif helper is None:
                    trials = [trial(client, identifier, directory, task, batch_per_task) for task in tasks]
                else:
                    trials = [choice_trial(client, identifier, directory)]
            finally:
                client.close()
        final, _ = read_receipt(directory, lambda *_: True)
        diagnostics = (directory / "driver.err").read_text(errors="replace").splitlines()
        return {"helper": helper, "mcp": handshake, "tasks": trials,
                "window_pin_diagnostics": [line for line in diagnostics if "window pin:" in line], "fixture_activations": final["activations"],
                "fixture_active_before_or_after": initial["active"] or final["active"],
                "foreground_changes": final["foregroundChanges"] - initial["foregroundChanges"],
                "foreground_same_before_and_after": initial["frontPID"] == final["frontPID"]}
    finally:
        if app.poll() is None:
            app.terminate()
            stop_process(app, timeout=5)


def cancel_parallel_trial(active_case, peer_case, queued_client, workers, number):
    active, identifier, _, folder = active_case
    peer, peer_identifier, _, peer_folder = peer_case
    started_text = f"Active cancellation fixture {number}"
    followup_text = f"Released cancellation fixture {number}"

    def value(text):
        return {"tool": "set_value", "label": "Benchmark document", "value": text}

    def parameters(steps):
        return {"name": "batch", "arguments": {
            "app": identifier, "pin_window": True, "strict_background": True, "parallel": True, "steps": steps,
        }}

    active_id = active.send("tools/call", parameters([
        value(started_text), {"tool": "wait", "text": "Never emitted by this fixture", "timeout_ms": 15000},
        value("Unexpected write after cancellation"),
    ]))
    _, started = read_receipt(folder, lambda _, state: state["document"] == started_text, timeout=5)
    if not started:
        raise RuntimeError("The active fixture did not reach its checkpoint")
    queued_id = queued_client.send("tools/call", parameters([value("Unexpected queued write")]))
    peer_state, _ = read_receipt(peer_folder, lambda *_: True)
    selection_count = len(peer_state["selectionHistory"])
    peer_result = workers.submit(editing_trial, peer, peer_identifier, peer_folder, True, True)
    _, peer_started = read_receipt(peer_folder, lambda _, state: len(state["selectionHistory"]) > selection_count, timeout=5)
    if not peer_started:
        raise RuntimeError("The independent job did not write while the first process was held")

    def cancel(client, request_id):
        started = monotonic()
        client.send("notifications/cancelled", {"requestId": request_id}, notify=True)
        response, _ = client.receive(request_id, timeout=3)
        return response, monotonic() - started

    queued, queued_seconds = cancel(queued_client, queued_id)
    queued_metadata = queued.get("error", {}).get("data", {})
    state, _ = read_receipt(folder, lambda *_: True)
    queued_pass = (queued_metadata.get("delivery_state") == "not_sent"
                   and state["document"] == started_text)
    cancelled_response, active_seconds = cancel(active, active_id)
    cancelled = cancelled_response.get("result", {})
    metadata = cancelled.get("_meta", {})
    receipt = metadata.get("godspeed/batch", {})
    recorded_steps = receipt.get("steps", [])
    state, _ = read_receipt(folder, lambda *_: True)
    active_pass = (cancelled.get("isError") is True and receipt.get("stop") == "cancelled"
                   and receipt.get("not_run") == 1
                   and recorded_steps and recorded_steps[0].get("delivery_state") == "verified"
                   and metadata.get("godspeed/telemetry", {}).get("parallel_native_batch") == 1
                   and state["document"] == started_text)
    peer_in_flight = not peer_result.done()
    followup = active.call("batch", parameters([value(followup_text)])["arguments"])
    _, released = read_receipt(folder, lambda _, state: state["document"] == followup_text)
    peer_task = peer_result.result(timeout=90)
    peer_task["peer_in_flight_at_cancellation"] = peer_in_flight
    peer_task["independent_pass"] = peer_in_flight and peer_task["independent_pass"]
    return [
        {"task": "Cancel queued work before input", "seconds": queued_seconds, "independent_pass": queued_pass,
         "metadata": queued_metadata},
        {"task": "Cancel at an active checkpoint", "seconds": active_seconds, "independent_pass": bool(active_pass),
         "receipt": receipt},
        peer_task,
        {"task": "Reuse the cancelled process slot", "independent_pass": released and not followup["error"]
         and followup["parallel_native_batch"]},
    ]


def parallel_trials(binary, root, repeat, writes=False, cancel=False, extended=False):
    with ExitStack() as stack, ThreadPoolExecutor(2) as workers:
        cases = []
        logs = stack.enter_context(tempfile.TemporaryFile())
        for index in range(2):
            folder = root / f"reader-{index + 1}"
            folder.mkdir()
            if writes or cancel:
                for name in ("other-file.txt", "target-file.txt"):
                    (folder / name).write_text("Owned benchmark fixture.\n")
            identifier, fixture = compile_fixture(folder)
            app = stack.enter_context(subprocess.Popen(
                [str(fixture)], env={**os.environ, "GODSPEED_BENCH_FIXTURE_ROOT": str(folder)},
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            ))
            stack.callback(app.terminate)
            _, ready = read_receipt(folder, lambda *_: True)
            if not ready:
                raise RuntimeError("The background read fixture did not start")
            client = MCP(binary, logs, client=f"read-benchmark-{identifier}")
            stack.callback(client.close)
            client.handshake()
            reply = client.call("get_app_state", {"app": identifier, "include_screenshot": False})
            match = re.search(r"^Window ID: (\d+)$", reply["reply"], re.MULTILINE)
            if reply["error"] or not match:
                raise RuntimeError("Could not observe the read fixture's window")
            cases.append((client, identifier, int(match[1]), folder))

        def read(case):
            client, identifier, window_id, _ = case
            for _ in range(6):
                reply = client.call("get_app_state", {
                    "app": identifier, "window_id": window_id, "include_screenshot": False,
                })
                if (reply["error"] or f"Window ID: {window_id}\n" not in reply["reply"]
                        or identifier not in reply["reply"] or "Benchmark document" not in reply["reply"]):
                    raise RuntimeError("A read did not return the expected fixture and window")
            return {"task": "Read pinned window", "reads": 6, "independent_pass": True}

        def state(case):
            return json.loads((case[3] / "state.json").read_text())

        if cancel:
            queued = MCP(binary, logs, client=f"queued-cancellation-{uuid4()}")
            stack.callback(queued.close)
            queued.handshake()
        for pair in range(repeat):
            modes = ("cancel",) if cancel else (("serial", "parallel") if pair % 2 == 0 else ("parallel", "serial"))
            for mode in modes:
                before = [state(case) for case in cases]
                started = monotonic()
                if cancel:
                    tasks = cancel_parallel_trial(*cases, queued, workers, pair + 1)
                elif writes:
                    def edit(case):
                        client, identifier, _, folder = case
                        return editing_trial(client, identifier, folder, templated=True,
                                             extended=extended, parallel=mode == "parallel")
                    tasks = list(workers.map(edit, cases))
                elif mode == "parallel":
                    tasks = list(workers.map(read, cases))
                else:
                    tasks = [read(case) for case in cases]
                seconds = monotonic() - started
                after = [state(case) for case in cases]
                states = list(zip(before, after))
                yield {
                    "mode": mode, "seconds": seconds,
                    "fixture_activations": sum(sample["activations"] for sample in after),
                    "fixture_active_before_or_after": any(sample["active"] for sample in before + after),
                    "foreground_changes": max(final["foregroundChanges"] - initial["foregroundChanges"]
                                              for initial, final in states),
                    "foreground_same_before_and_after": all(initial["frontPID"] == final["frontPID"]
                                                            for initial, final in states),
                    "tasks": tasks,
                }


def write_report(report, output):
    serialized = json.dumps(report, indent=2, ensure_ascii=False) + "\n"
    if output is None:
        print(serialized, end="")
        return
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=output.parent, delete=False) as stream:
        path = Path(stream.name)
        stream.write(serialized)
    try:
        path.replace(output)
    finally:
        path.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--driver", type=Path, default=Path("/Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse"))
    parser.add_argument("--repeat", type=int, default=1, choices=range(1, 11))
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--resume-chain", action="store_true", help="Interrupt and resume a multi-step local workflow.")
    mode.add_argument("--local-choice", action="store_true", help="Compare a live handoff with the local chooser off and on.")
    mode.add_argument("--single-window-batch", action="store_true", help="Group the four known operations in one verified batch.")
    mode.add_argument("--batch-per-task", action="store_true", help="Put each initial observation inside its own verified batch.")
    mode.add_argument("--alternating-edits", action="store_true", help="Run 36 edits and selections with three checks in one automatically pinned batch.")
    mode.add_argument("--template-edits", action="store_true", help="Run the same 36 edits and selections using a batch template.")
    mode.add_argument("--extended-template-edits", action="store_true", help="Run 108 edits and selections with nine checks in one template batch.")
    mode.add_argument("--parallel-reads", action="store_true", help="Compare sequential and concurrent reads of two pinned windows.")
    mode.add_argument("--parallel-writes", action="store_true", help="Compare admission for two independently pinned 36-action jobs.")
    mode.add_argument("--extended-parallel-writes", action="store_true",
                      help="Compare admission for two independently pinned 108-action jobs.")
    mode.add_argument("--parallel-cancel", action="store_true", help="Check cancellation and lane release during independent background work.")
    parser.add_argument("--pin-resume-window", action="store_true", help="Pin the resume fixture batch to its observed window.")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    if args.pin_resume_window and not args.resume_chain:
        parser.error("--pin-resume-window requires --resume-chain")
    runs = []
    parallel_writes = args.parallel_writes or args.extended_parallel_writes
    report = {"protocol": "Scripted MCP calls against an isolated native AppKit fixture; no cloud model",
              "local_choice": args.local_choice, "resume_chain": args.resume_chain,
              "grouped": args.single_window_batch, "batch_per_task": args.batch_per_task,
              "alternating_edits": args.alternating_edits,
              "template_edits": args.template_edits, "parallel_reads": args.parallel_reads, "parallel_writes": parallel_writes,
              "extended_template_edits": args.extended_template_edits,
              "extended_parallel_writes": args.extended_parallel_writes,
              "parallel_cancel": args.parallel_cancel,
              "timing_scope": "Steady MCP session from app observation through the last action response. Setup and independent check excluded.",
              "status": "running", "expected_runs": args.repeat * (2 if args.local_choice or args.parallel_reads or parallel_writes else 1), "runs": runs}
    if args.parallel_reads:
        report["timing_scope"] = "Wall time for 12 pinned reads across two established MCP connections. Setup excluded."
    if parallel_writes:
        report["timing_scope"] = "Wall time for two concurrently submitted pinned batches, including admission and independent grading. Setup excluded."
    if args.parallel_cancel:
        report["timing_scope"] = "Cancellation reply latency after notification; fixture and peer state checked independently."
    try:
        with tempfile.TemporaryDirectory(prefix="godspeed-four-task-") as temporary:
            root = Path(temporary)
            if args.parallel_reads or parallel_writes or args.parallel_cancel:
                for run in parallel_trials(args.driver, root, args.repeat, writes=parallel_writes,
                                           cancel=args.parallel_cancel, extended=args.extended_parallel_writes):
                    runs.append(run)
                    if args.output:
                        write_report(report, args.output)
            else:
                identifier, fixture = compile_fixture(root)
                helper_modes = (False, True) if args.local_choice else (None,)
                tasks = grouped_tasks() if args.single_window_batch else TASKS
                for number in range(args.repeat):
                    for helper in helper_modes:
                        directory = root / f"trial-{number + 1}-{helper}"
                        directory.mkdir()
                        runs.append(run_once(args.driver, fixture, identifier, directory, tasks, args.batch_per_task,
                                             helper, args.resume_chain, args.pin_resume_window, args.alternating_edits,
                                             args.template_edits, args.extended_template_edits))
                        if args.output:
                            write_report(report, args.output)
    except KeyboardInterrupt:
        report["status"] = "interrupted"
        write_report(report, args.output)
        return 130
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        report.update(status="failed", error=f"{type(error).__name__}: {error}")
        write_report(report, args.output)
        return 1
    report["status"] = "completed"
    write_report(report, args.output)
    if args.local_choice:
        def passes_choice(run):
            task = run["tasks"][0]
            metrics = task["calls"][0]["handoff"] or {}
            return (verified_background(run)
                    and task["independent_pass"] == run["helper"]
                    and metrics.get("model", 0) == int(run["helper"])
                    and metrics.get("verified", 0) == int(run["helper"]))
        return 0 if all(passes_choice(run) for run in runs) else 1
    return 0 if all(verified_background(run) and all(task["independent_pass"] for task in run["tasks"])
                    for run in runs) else 1


if __name__ == "__main__":
    raise SystemExit(main())
