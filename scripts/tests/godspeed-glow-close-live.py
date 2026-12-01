#!/usr/bin/env python3
"""Track the real rim's window number after its target closes, while its app remains alive."""
import argparse
from contextlib import ExitStack
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
from uuid import uuid4

import Quartz as cg

spec = importlib.util.spec_from_file_location("bench", Path(__file__).resolve().parents[1] / "godspeed-native-four-task-bench.py")
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)


def run(binary):
    namespace = "glow-close-" + uuid4().hex
    os.environ.update(OPEN_COMPUTER_USE_AGENT_SOCKET_NAMESPACE=namespace, OPEN_COMPUTER_USE_APP_GLOW="1")
    suffix = "godspeed-agent-" + hashlib.sha256(namespace.encode()).hexdigest()[:16] + ".sock"
    with tempfile.TemporaryDirectory() as directory, ExitStack() as cleanup:
        root = Path(directory)
        bundle, executable = bench.compile_fixture(root)
        app = cleanup.enter_context(subprocess.Popen([str(executable)], env={
            **os.environ, "GODSPEED_BENCH_FIXTURE_ROOT": directory, "GODSPEED_TEST_CLOSE_WINDOW": "1",
        }))
        cleanup.callback(app.terminate)
        initial, ready = bench.read_receipt(root, lambda *_: True)
        assert ready
        client = bench.MCP(binary, cleanup.enter_context(tempfile.TemporaryFile()), helper=False)
        cleanup.callback(client.close)
        client.handshake()
        processes = subprocess.check_output(["ps", "-Aww", "-o", "pid=,command="], text=True)
        agent, = [int(line.split()[0]) for line in processes.splitlines()
                  if "__open-computer-use-app-agent " in line and line.endswith(suffix)]
        job = client.send("tools/call", {"name":"batch", "arguments":{"app":bundle, "pin_window":True,
            "steps":[{"set_value":"Benchmark document","value":"Glow close"},
                     {"tool":"wait","text":"Never present in fixture","timeout_ms":5000}]}})
        def windows():
            return cg.CGWindowListCopyWindowInfo(cg.kCGWindowListOptionOnScreenOnly, 0) or []
        limit = time.monotonic() + 4
        target_id = rim_id = None
        while time.monotonic() < limit and rim_id is None:
            rows = windows()
            target = next((w for w in rows if w["kCGWindowOwnerPID"] == app.pid and w["kCGWindowLayer"] == 0), None)
            if target:
                target_id, frame = target["kCGWindowNumber"], target["kCGWindowBounds"]
                rim_id = next((w["kCGWindowNumber"] for w in rows if w["kCGWindowOwnerPID"] == agent
                               and abs(w["kCGWindowBounds"]["Width"] - frame["Width"] - 56) <= 1
                               and abs(w["kCGWindowBounds"]["X"] - frame["X"] + 28) <= 1), None)
            time.sleep(.015)
        assert rim_id is not None, "No live rim observed before closing the target"
        (root / "close-window").touch()
        gone = retired = None
        limit = time.monotonic() + 2
        while time.monotonic() < limit:
            ids = {w["kCGWindowNumber"] for w in windows()}
            now = time.monotonic()
            if target_id not in ids and gone is None:
                gone = now
            if gone is not None:
                if retired is not None:
                    assert rim_id not in ids, "The closed window's rim reappeared"
                elif rim_id not in ids:
                    retired = now
            time.sleep(.015)
        assert app.poll() is None and retired is not None, "Rim survived target closure"
        client.send("notifications/cancelled", {"requestId":job}, notify=True)
        latest = json.loads((root / "state.json").read_text())
        assert latest["activations"] == initial["activations"]
        return {"stale_ms": round(1000 * (retired-gone)), "fixture_activations":0,
                "foreground_changes":latest["foregroundChanges"]-initial["foregroundChanges"]}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--driver", type=Path, default=Path("/Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse"))
    print(json.dumps(run(parser.parse_args().driver)))
