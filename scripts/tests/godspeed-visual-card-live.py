#!/usr/bin/env python3
"""Grade visual localization against independent rectangles from an owned AppKit canvas."""
import argparse
from contextlib import ExitStack
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time

root = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("bench", root / "scripts/godspeed-native-four-task-bench.py")
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)
bench.FIXTURE = root / "scripts/tests/fixtures/MacOSVisualCardFixture.swift"
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--driver", type=Path, default=Path("/Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse"))
args = parser.parse_args()
os.environ.update(OPEN_COMPUTER_USE_MODEL_HELPERS="0", OPEN_COMPUTER_USE_AGENT_SOCKET_NAMESPACE="gs-visual-card-test")
with tempfile.TemporaryDirectory() as directory, ExitStack() as cleanup:
    folder = Path(directory)
    app, executable = bench.compile_fixture(folder)
    state_path = folder / "card.json"
    proc = cleanup.enter_context(subprocess.Popen([str(executable), str(state_path)]))
    cleanup.callback(proc.terminate)
    for _ in range(100):
        if state_path.exists():
            break
        time.sleep(.025)
    state = json.loads(state_path.read_text())
    client = bench.MCP(args.driver, cleanup.enter_context(tempfile.TemporaryFile()), helper=False)
    cleanup.callback(client.close)
    client.handshake()
    def locate(queries, region=None):
        opts = {"app":app, "window_id":state["window"], "include_ax":True, "include_screenshot":True,
                "visual_queries":queries}
        if region:
            opts["visual_region"] = region
        result = client.request("tools/call", {"name":"get_app_state", "arguments":opts})[0]["result"]
        return "\n".join(row["text"] for row in result["content"] if row["type"]=="text")
    def check_point(text, box):
        size = re.search(r"screenshot (\d+)x(\d+)", text)
        point = re.search(r"Query 1: x=(\d+), y=(\d+) \(ocr_(?:fast|accurate)\)", text)
        assert size and point, text[-800:]
        x, y = [int(point[i])/int(size[i]) for i in (1, 2)]
        assert box[0] <= x <= box[0]+box[2] and box[1] <= y <= box[1]+box[3], (x, y, box)
    full = locate(["Print desk", "Review"])
    check_point(full, state["rectangles"][1])
    assert "Query 2: multiple text matches" in full, full[-800:]
    check_point(locate(["Review"], [.5,.4,.5,.6]), state["rectangles"][3])
    print("Verified both OCR points against independently drawn rectangles and refused an ambiguous duplicate.")
