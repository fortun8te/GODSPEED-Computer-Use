#!/usr/bin/env python3
"""Compare the same read-only result on a passive Mac practice window, with no model helpers.

The baseline uses three targeted queries. The candidate searches all three in one
window observation. Both also read the same compact unpinned tree twice. Count
serialized tool name + arguments and the visible result text with o200k_base.
Reported numbers exclude schema, hidden metadata, provider billing and reasoning.
"""
import argparse
from contextlib import ExitStack, contextmanager
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
SCRIPTS = HERE.parent
TERMS = ["Digit 3", "Multiply", "Prepare"]


def module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


taskset = module("gs_taskset", SCRIPTS/"godspeed_taskset.py")
bench = module("gs_bench", SCRIPTS/"godspeed-native-four-task-bench.py")


@contextmanager
def practice(commands=False):
    with tempfile.TemporaryDirectory(prefix="gs-query-") as tmp, ExitStack() as stack:
        root = Path(tmp)
        app, binary = taskset.practice_app(root)
        environment = dict(os.environ, GODSPEED_PRACTICE_COMMANDS="1" if commands else "0")
        fixture = subprocess.Popen([str(binary), str(root)], env=environment, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        stack.callback(bench.stop_process, fixture, 3)
        stack.callback(fixture.terminate)
        def read():
            return json.loads((root/"state.json").read_text())
        first = taskset.wait_until(read, 8)
        if first["front"]:
            raise RuntimeError("practice unexpectedly in front")
        yield root, app, first["window"], read


def tokens(encoder, series):
    return sum(len(encoder.encode_ordinary(s)) for s in series)


def trial(driver, app, window, read, candidate, encoder):
    before = read()
    requests, replies, errors = [], [], []
    start = time.monotonic()

    def call(name, **args):
        params = {"name":name, "arguments":{"app":app, **args}}
        raw, _ = driver.client.request("tools/call", params, timeout=20)
        if taskset.failed(raw):
            errors.append(name)
            raise RuntimeError(f"{name} failed on practice window")
        text = taskset.text_of(raw)
        requests.append(json.dumps(params, ensure_ascii=False, separators=(",",":")))
        replies.append(text)
        return text

    # A fresh conversation has not seen the tree. The next identical call has.
    state = call("get_app_state", compact=True, include_screenshot=False, diff=False)
    repeat = call("get_app_state", compact=True, include_screenshot=False)
    if not all(term in state for term in TERMS) or f"Window ID: {window}" not in state:
        raise RuntimeError("incomplete first observation")
    if repeat != state and ("No changes since your last read." not in repeat
                             or f"Window ID: {window}" not in repeat):
        raise RuntimeError("repeat is neither the full read nor a valid unchanged result")
    found, partial = {}, 0
    for i, terms in enumerate([TERMS] if candidate else [[term] for term in TERMS]):
        query = {"texts": terms} if candidate else {"text": terms[0]}
        data = json.loads(call("query", window_id=window, exact=True, role="button", **query))
        if data["window_id"] != window:
            raise RuntimeError("wrong query window")
        # The older driver flagged every search as partial when it saw the long unrelated records field.
        # Measure the same positive hits independently. Never treat a partial result as evidence of absence.
        if data["truncated"] is True and data["stop_reason"] == "text_limit" and not candidate:
            partial += 1
        elif data["truncated"] is not False or data["stop_reason"] != "complete":
            raise RuntimeError("unexpected partial query")
        for match in data["matches"]:
            title = match["title"]
            if (title not in terms or title in found or type(match["index"]) is not int
                    or match["role"] != "AXButton" or candidate and match["hits"] != [TERMS.index(title)+1]):
                raise RuntimeError("unexpected, duplicate or incorrectly attributed control")
            found[title] = match["index"]
    elapsed = (time.monotonic()-start)*1000
    if set(found) != set(TERMS) or len(set(found.values())) != len(TERMS):
        raise RuntimeError("lost a control or reused a control index")
    if before != read() or before["front"]:
        raise RuntimeError("practice state or activation changed during reads")
    sent, returned = tokens(encoder, requests), tokens(encoder, replies)
    return {"calls":len(replies), "request_tokens":sent,"reply_tokens":returned,"total_tokens":sent+returned,
            "repeat_tokens":tokens(encoder,[repeat]),"query_tokens":tokens(encoder,replies[2:]),
            "matched_controls":len(found),"partial_flags":partial,"ms":round(elapsed,1),"errors":len(errors)}


def describe(rows):
    return {name:{"median":statistics.median(r[name] for r in rows), "min":min(r[name] for r in rows),
                  "max":max(r[name] for r in rows)} for name in rows[0]}


def check(old, new, pairs):
    import tiktoken
    encoder = tiktoken.get_encoding("o200k_base")
    samples = {"baseline":[], "candidate":[]}
    hashes = {label:hashlib.sha256((path/"Contents/MacOS/OpenComputerUse").read_bytes()).hexdigest()
              for label,path in [("baseline",old),("candidate",new)]}
    with practice() as (root, app, window, read), ExitStack() as stack:
        log = stack.enter_context((root/"driver.log").open("wb"))
        drivers = [taskset.Godspeed(path,stack,bench,log) for path in (old,new)]
        for n in range(pairs):
            for idx in ([0,1] if n%2==0 else [1,0]):
                row = trial(drivers[idx],app,window,read,bool(idx),encoder)
                samples["candidate" if idx else "baseline"].append(row)
    return {"workload":"two compact observations plus three exact button lookups", "encoding":"o200k_base",
            "counts":"tool name and arguments plus visible result text", "drivers":hashes,
            "summary":{k:describe(v) for k,v in samples.items()}, "samples":samples}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("old", type=Path)
    parser.add_argument("new", type=Path)
    parser.add_argument("--pairs", type=int, default=6, choices=range(1,21))
    args = parser.parse_args()
    print(json.dumps(check(args.old,args.new,args.pairs),indent=2))


if __name__ == "__main__":
    main()
