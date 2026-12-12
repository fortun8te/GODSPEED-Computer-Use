#!/usr/bin/env python3
"""Verify the Godspeed MCP desktop path on a passive AppKit target only.

Use /usr/bin/python3 on an idle, unlocked Mac. No screenshots, typing, system input,
model helpers, app activation, or changes to a user's documents. An isolated socket
keeps candidate and installed agents separate. The fixture writes its own state.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import time
import uuid

import Quartz

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("bench", HERE.parent / "godspeed-native-four-task-bench.py")
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)


def available(seconds=8):
    if (Quartz.CGSessionCopyCurrentDictionary().get("CGSSessionScreenIsLocked", False)
            or Quartz.CGDisplayIsAsleep(Quartz.CGMainDisplayID())):
        return False
    output = subprocess.check_output(["ioreg", "-r", "-c", "IOHIDSystem", "-d", "1"], text=True)
    idle = re.search(r'"HIDIdleTime"\s*=\s*(\d+)', output)
    return bool(idle and int(idle.group(1)) >= seconds * 1_000_000_000)


def compile_fixture(root):
    bundle = root / "ControlFixture.app"
    binary = bundle / "Contents/MacOS/ControlFixture"
    identity = "org.example.godspeed.fixture." + str(uuid.uuid4())
    binary.parent.mkdir(parents=True)
    (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": identity, "CFBundleExecutable": binary.name, "CFBundleName": "Godspeed Controls Fixture",
        "CFBundlePackageType": "APPL", "LSUIElement": True,
    }))
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", str(HERE / "fixtures/MacOSControlsFixture.swift"),
                    "-o", str(binary)], check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", str(bundle)], check=True)
    return binary, identity


def exercise(driver, target, root, client, plan_only=False, switch=False, toggle=False):
    binary, identity = target
    if not available():
        raise SystemExit("HOLD desktop locked or in use")
    process = subprocess.Popen([str(binary)], env={**os.environ, "PROBE_ROOT": str(root), "PROBE_SIBLING":"1" if switch else "0"}, stderr=subprocess.DEVNULL)
    calls = []

    def fixture():
        state = json.loads((root / "receipt.json").read_text())
        if any(state[key] for key in ("active", "app_switches", "activated", "key", "pointer_changed")):
            raise RuntimeError("The session changed during the fixture check")
        return state

    def request(label, tool, args):
        fixture()
        if not available(2) or process.poll() is not None:
            raise SystemExit("HOLD activity during fixture")
        started = time.monotonic()
        reply, size = client.request("tools/call", {"name":tool, "arguments":args})
        duration = round((time.monotonic() - started) * 1000, 1)
        result = reply.get("result") or {}
        text = "\n".join(item.get("text", "") for item in result.get("content", []))
        failure = bool(result.get("isError") or reply.get("error"))
        metadata = result.get("_meta", {})
        item = {"case": label, "error": failure, "ms": duration, "bytes": size,
                "delivery": metadata.get("godspeed/delivery_state"), "plan": metadata.get("godspeed/plan"),
                "receipt": metadata.get("godspeed/batch")}
        if failure:
            item["reason"] = (text or reply.get("error", {}).get("message",""))[:300]
        calls.append(item)
        (root / "calls.json").write_text(json.dumps(calls, indent=2))
        print(label, duration, "ms", "REFUSED" if failure else "ok", item.get("delivery"),
              (item.get("receipt") or {}).get("completion", ""), item.get("reason", "")[:135], flush=True)
        return item, text

    try:
        until = time.monotonic() + 6
        while not (root/"receipt.json").is_file() and time.monotonic() < until:
            time.sleep(.04)
        time.sleep(.22)
        initial = fixture()
        if switch or toggle:
            app = {"app": identity, "window_id":initial["window"],"strict_background":True}
            first, text = request("first", "get_app_state", dict(app, compact=True, include_refs=True))
            assert not first["error"] and f"Window ID: {initial['window']}" in text
            if switch:
                refs = re.findall(r"(?m)^(\d+) = (n1_[0-9A-Fa-f-]+)$", text)
                print("Fixture reports launch date",initial["hasLaunchDate"],"refs provided",len(refs),flush=True)
                slider = re.search(r"(?m)^[ \t]*(\d+) slider .*Level", text)
                assert slider and slider.group(1) in dict(refs), "Missing slider reference"
                slider_ref = dict(refs)[slider.group(1)]
                second, other = request("second", "get_app_state", dict(app,window_id=initial["other_window"],compact=True))
                assert not second["error"] and f"Window ID: {initial['other_window']}" in other
                stale, _ = request("old-ref", "set_value", dict(app,ref=slider_ref,value="91.0"))
                assert stale["error"] and stale["delivery"] == "not_sent" and fixture() == initial
                changed, _ = request("bound", "set_value", dict(app,label="Level",value="41.25"))
                time.sleep(.075)
                current = fixture()
                assert not changed["error"] and current["level"] == 41.25 and current["writes"] == [41.25]
                assert current["other_level"] == 71
                print("Independent windows with identical control names passed.",flush=True)
            if toggle:
                for i, desired in enumerate(["on","on","off","off"]):
                    change, _ = request("set"+str(i), "set_value", dict(app,label="Week",value=desired))
                    time.sleep(.075)
                    actual = fixture()
                    if change["error"] or actual["week"] != (desired=="on") or len(actual["actions"])!=i//2+1:
                        raise AssertionError("Unexpected toggle delivery")
                print("Four toggle assignments produced exactly two state changes.",flush=True)
            return
        base = {"app": identity, "strict_background": True, "compact": True,
                "pin_window": True, "return_state": False, "effects": False}
        plan = dict(base, steps=[
            {"tool": "set_value", "label": "Level", "value": "37.5"},
            {"tool": "set_value", "label": "Note", "value": "001"},
            {"tool": "wait_for", "label": "Note", "condition": "value_equals", "equals": "001", "timeout": 1},
            {"tool": "click", "label": "Week"},
            {"tool": "wait_for", "label": "Week", "condition": "checked", "timeout": 1},
            {"tool": "click", "label": "Prepare"},
            {"tool": "wait_for", "label": "Confirm", "condition": "enabled", "timeout": 2},
            {"tool": "click", "label": "Confirm"},
            {"tool": "scroll", "label": "Records", "direction": "down", "unit": "pages"},
        ], done_when=[{"field":"Note","equals":"001","since_start":"changed"},
                     {"control":"Week","state":"checked"}, {"appeared":"Submitted 1"}])
        inspected, _ = request("inspect", "batch", {"inspect_plan": plan})
        if initial != fixture():
            raise AssertionError("Inspection changed the target")
        rejected, _ = request("preflight", "batch", dict(base, steps=[
            {"tool":"click","label":"Week"},
            {"tool":"scroll","label":"Records","direction":"wrong"}
        ]))
        if not rejected["error"] or initial != fixture():
            raise AssertionError("Bad later step failed to protect the initial target")
        if plan_only:
            return
        if inspected["error"] or (inspected["plan"] or {}).get("total_steps") != len(plan["steps"]):
            raise AssertionError("Missing or incorrect inspection")
        item, _ = request("controls", "batch", plan)
        time.sleep(.1)
        state = fixture()
        if not item["error"] and item["delivery"] == "verified":
            confirm, _ = request("preexisting", "batch", dict(base,
                steps=[{"tool":"wait_for", "label":"Week", "condition":"checked", "timeout":1}],
                done_when={"control":"Week","state":"checked"}))
            if confirm["delivery"] == "verified" or (confirm["receipt"] or {}).get("completion") != "weak_evidence":
                raise AssertionError("Passive observation became a new verified write")
        observed = {
            "no_interference": True,
            "correct_slider": state["level"] == 37.5,
            "literal_text": state["note"] == "001",
            "selection": state["week"],
            "one_submission": len(state["submissions"]) == 1 and state["submissions"][0]["note"] == "001"
                and float(state["submissions"][0]["level"]) == 37.5 and state["submissions"][0]["week"] == "yes",
            "correct_order": state["actions"] == ["Week", "Prepare", "Confirm"] and state["status"] == "Submitted 1",
            "scroll_progress": .05 < state["scroll"] < .24,
            "verified": not item["error"] and item["delivery"] == "verified"
                         and (item["receipt"] or {}).get("completion") == "verified",
        }
        print(json.dumps(observed), flush=True)
        (root / "checks.json").write_text(json.dumps(observed, indent=2))
        if not all(observed.values()):
            raise AssertionError("Effect or evidence mismatch")
    finally:
        (root/"finish").touch()
        bench.stop_process(process, 2)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--driver", type=Path, required=True, help="Signed app executable, or isolated executable wrapper")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--plan-only", action="store_true")
    parser.add_argument("--window-switch", action="store_true")
    parser.add_argument("--toggle", action="store_true")
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(mode=0o700, parents=True, exist_ok=False)
    if not available():
        raise SystemExit("HOLD desktop locked or in use")
    fixture = compile_fixture(root)
    os.environ.update({
        "OPEN_COMPUTER_USE_AGENT_SOCKET_NAMESPACE": "gs-controls-" + uuid.uuid4().hex,
        "OPEN_COMPUTER_USE_AGENT_IDLE_EXIT_SECONDS": "15",
        "OPEN_COMPUTER_USE_MODEL_HELPERS": "0", "OPEN_COMPUTER_USE_LEARNING_LOG": "0",
        "OPEN_COMPUTER_USE_APP_GLOW": "0", "OPEN_COMPUTER_USE_BROWSER": "0",
        "OPEN_COMPUTER_USE_CURSOR_NAMESPACE": "controls-fixture", "GODSPEED_OBSERVATIONS": "0",
    })
    with (root / "test.log").open("w") as log:
        client = bench.MCP(args.driver.resolve(), log, helper=False, client="controls-fixture")
        try:
            handshake = client.handshake()
            print(handshake, flush=True)
            (root/"start.json").write_text(json.dumps(handshake))
            exercise(args.driver, fixture, root, client, args.plan_only, args.window_switch, args.toggle)
        finally:
            client.close()


if __name__ == "__main__":
    main()
