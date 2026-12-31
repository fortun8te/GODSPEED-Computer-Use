#!/usr/bin/env python3
"""Time the same eight synthetic snapshots over an actual Godspeed MCP connection."""
import argparse
import itertools
import json
import math
import os
from pathlib import Path
import select
from statistics import median
import subprocess
import sys
import time

BASE = Path(__file__).resolve().parent
sys.path.insert(0, str(BASE / "tests"))
from test_pointer_reference import observation


def fixtures():
    docs, answers = [], []
    for case in json.loads((BASE / "tests/fixtures/worklist_cases.json").read_text()):
        docs.append(case["input"])
        want = case["expected"].copy()
        if "updates" in want:
            want["eligible"] = [row["id"] for row in want.pop("updates")]
        answers.append({"kind":docs[-1]["kind"], **want})
    for old in (False, True):
        sample = observation()
        if old:
            sample["now_ms"] += 2000
        docs.append({"kind":"pointer", "sample":sample})
        answers.append({"kind":"pointer","status":"uncertain"} if old else
                       {"kind":"pointer","status":"matched","id":"answer"})
    return docs, answers


def run(server):
    counter = itertools.count(1)

    def call(method, params, notify=False):
        request = {"jsonrpc":"2.0", "method":method, "params":params}
        if not notify:
            request["id"] = next(counter)
        server.stdin.write((json.dumps(request, separators=(",",":")) + "\n").encode())
        server.stdin.flush()
        if notify:
            return
        deadline = time.monotonic() + 15
        while select.select([server.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
            line = server.stdout.readline()
            if not line:
                break
            response = json.loads(line)
            if response.get("id") == request["id"]:
                return response["result"]
        raise RuntimeError("No matching MCP response")

    call("initialize", {"protocolVersion":"2025-06-18", "capabilities":{},
                        "clientInfo":{"name":"offline-local-review","version":"1"}})
    call("notifications/initialized", {}, True)
    names = [tool["name"] for tool in call("tools/list", {})["tools"]]
    if names.count("local_review") != 1:
        raise RuntimeError("Updated Godspeed tool list unavailable")
    docs, answers = fixtures()

    def timed(group):
        begin = time.perf_counter_ns()
        results = []
        for batch in ([docs] if group else [[doc] for doc in docs]):
            reply = call("tools/call", {"name":"local_review","arguments":{"documents":batch}})
            data = reply.get("structuredContent", {})
            if reply.get("isError") or data.get("review_only") is not True:
                raise RuntimeError("Review failed")
            results.extend(data["results"])
        if len(results) != len(answers):
            raise RuntimeError("Wrong result count")
        for actual, expected in zip(results, answers):
            if actual.get("status") == "uncertain" and actual.get("reason"):
                actual.pop("reason")
            if set(actual) != set(expected) or any(
                    (sorted(actual[k]) != sorted(v) if isinstance(v, list) else actual[k] != v)
                    for k,v in expected.items()):
                raise RuntimeError("Wrong plan, target or abstention")
        return (time.perf_counter_ns() - begin) / 1e6

    first = timed(True)
    samples = {"separate":[], "batch":[]}
    for _ in range(12):
        for key in ["separate","batch","batch","separate"]:
            samples[key].append(timed(key == "batch"))
    def stats(xs):
        return dict(n=len(xs),median_ms=median(xs),p95_ms=sorted(xs)[math.ceil(.95*len(xs))-1],
                    min_ms=min(xs),max_ms=max(xs))
    return dict(first_batch_ms=first, documents=len(docs),verified_families=49,
                separate=stats(samples["separate"]),batch=stats(samples["batch"]),
                median_ratio=median(samples["separate"])/median(samples["batch"]))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--proxy",type=Path,default=Path.home()/"bin/cua-bg-proxy.py")
    parser.add_argument("--shared", action="store_true")
    args = parser.parse_args()
    command = ["/usr/bin/python3",str(args.proxy),"/Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse","mcp"]
    if args.shared:
        command = [str(Path.home()/".local/share/mcp-share/connect"),"godspeed","--",*command]
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, env={**os.environ,"OPEN_COMPUTER_USE_MODEL_HELPERS":"0",
                          "GODSPEED_CAPTURE_METADATA_ONLY":"1"}) as server:
        try:
            print(json.dumps(run(server),indent=2))
        finally:
            server.stdin.close()
            try:
                server.wait(timeout=6)
            except subprocess.TimeoutExpired:
                server.terminate()


if __name__ == "__main__":
    main()
