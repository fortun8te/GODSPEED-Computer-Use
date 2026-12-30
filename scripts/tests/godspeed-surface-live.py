#!/usr/bin/env python3
"""Exercise the real Ardia CLI against an offline practice document in a disposable browser.

The CLI uses its supported local test port. No personal tabs, microphone, user profile or service.
Supply --baseline /old/godspeed_ardia.py for repeated A/B token and elapsed-time samples.
"""
import argparse
import contextlib
import importlib.util
import json
import os
from pathlib import Path
import re
import selectors
import shlex
import statistics
import subprocess
import tempfile
import time

HERE = Path(__file__).resolve().parent
ADAPTER = HERE.parents[1]/"integrations/ardia/godspeed_ardia.py"
URL = (HERE/"fixtures/Surface.html").as_uri()


def load(path):
    spec = importlib.util.spec_from_file_location("surface_adapter", path)
    a = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(a)
    return a


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


@contextlib.contextmanager
def browser(a, executable=None):
    if executable is None:
        candidates = sorted((Path.home()/"Library/Caches/ms-playwright").glob(
            "chromium_headless_shell-*/chrome-headless-shell-mac-arm64/chrome-headless-shell"), reverse=True)
        require(candidates, "supply --headless-shell")
        executable = candidates[0]
    with tempfile.TemporaryDirectory(prefix="gs-surface-") as tmp:
        root = Path(tmp)
        child = subprocess.Popen([str(executable), "--remote-debugging-address=127.0.0.1",
            "--remote-debugging-port=0", "--no-first-run", "--disable-background-networking",
            "--host-resolver-rules=MAP * ~NOTFOUND", "--disable-sync", "--disable-extensions", "--mute-audio",
            "--user-data-dir=" + str(root/"profile"), "about:blank"],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        saved = (a.ARDIA, a.ardia_ready)
        try:
            report = b""
            with selectors.DefaultSelector() as selector:
                selector.register(child.stderr,selectors.EVENT_READ)
                end = time.monotonic() + 12
                while time.monotonic()<end and len(report)<65536:
                    if not selector.select(max(0,end-time.monotonic())):
                        break
                    line = os.read(child.stderr.fileno(),4096)
                    report += line
                    if not line or b"/devtools/browser/" in report:
                        break
            match = re.search(rb"DevTools listening on ws://127[.]0[.]0[.]1:([0-9]+)/", report)
            require(match, "local test browser did not publish a loopback port")
            (root/"Library/Application Support/com.ardia.browser").mkdir(parents=True,mode=0o700)
            wrapper = root/"test-cli"
            wrapper.write_text("#!/bin/bash\nexport HOME="+shlex.quote(tmp)+"\nexec "+
                               shlex.quote(a.ARDIA)+' "$@" --port '+str(int(match[1]))+"\n")
            wrapper.chmod(0o700)
            # Bypass only the personal Ardia instance check in this fixture process.
            a.ARDIA = str(wrapper)
            a.ardia_ready = lambda **kw: True
            yield
        finally:
            try:
                require(a.close_session(), "test tab cleanup not confirmed")
            finally:
                a.ARDIA, a.ardia_ready = saved
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
                child.stderr.close()


def call(a, **args):
    reply = a.handle(args)
    require(reply["isError"] is False, "practice " + args["action"] + " failed")
    return reply


def inspect(a, expression="window.measure()"):
    code, raw = a._run(["eval","--stdin","--json"],stdin=expression)
    require(code == 0,"independent page check failed")
    return a._command_data(raw)["result"]


def probe(a, output):
    call(a,action="open",url=URL)
    first = inspect(a)
    require(first["ink"]==0 and first["downs"]==0, "dirty starting canvas")
    form = a.handle_batch({"steps":[{"action":"fill_field","label":"Search library","text":"Orbit"},
        {"action":"click","label":"Search"},{"action":"wait_for","text":"Found Orbit","timeout":3}],"compact":True})
    require(not form["isError"] and form["structuredContent"]["passed_checks"] == [3] and inspect(a)["found"],
            "search failed")
    drawing = call(a,action="draw",selector="#paper",shape="rocket")
    require(drawing["_meta"]["godspeed/delivery_state"] == "acknowledged" and
            drawing["structuredContent"]["appearance_verified"] is False,"overclaimed drawing")
    for desired, expected, delivery in [("play","playing","verified"),("play","playing","not_sent"),
                                         ("pause","paused","verified"),("pause","paused","not_sent")]:
        reply = call(a,action="media",selector="#preview",state=desired)
        require(reply["structuredContent"]["state"] == expected and
                reply["_meta"]["godspeed/delivery_state"] == delivery, "media mismatch")
    final = inspect(a)
    require(final["downs"]==final["ups"]==16 and final["moves"]==421 and not final["active"]
            and final["cancels"]==final["overlaps"]==0 and final["searches"]==1
            and final["plays"]==final["pauses"]==1 and final["paused"]
            and 7000<=final["ink"]<=10500 and all(final["landmarks"]),"independent canvas or media check failed")
    if output:
        require(output.suffix==".png" and not os.path.lexists(output), "choose a new PNG path")
        code, _ = a._run(["screenshot","#paper",str(output.absolute())])
        require(code==0 and output.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"), "invalid PNG")
    inspect(a,'document.body.append(document.createElement("canvas")); true')
    refusal = a.handle({"action":"draw","shape":"circle"})
    require(refusal["isError"] and refusal["_meta"]["godspeed/delivery_state"]=="not_sent"
            and inspect(a)==final, "ambiguous element received input")
    inspect(a, 'document.querySelectorAll("canvas")[1].remove();true')
    inspect(a, 'document.querySelector("#paper").addEventListener("pointerdown",e=>{'
               'const b=document.createElement("button"); b.style="all:unset";'
               'e.target.parentNode.insertBefore(b,e.target); b.appendChild(e.target);},{once:true});true')
    interrupted = a.handle({"action":"draw","shape":"box","selector":"#paper"})
    observed = inspect(a)
    require(interrupted["isError"] and interrupted["_meta"]["godspeed/delivery_state"]=="outcome_unknown"
            and observed["downs"]==17 and observed["ups"]==16 and observed["cancels"]==1
            and observed["moves"]==final["moves"] and not observed["active"],
            "stale canvas received extra input")
    final["reparent_cancelled"] = True
    require(call(a,action="screenshot")["content"][0]["type"]=="image","clean image missing")
    inspect(a,'document.querySelector("#term").type="password"; true')
    private = a.handle({"action":"screenshot"})
    require(private["isError"] and all(item.get("type")!="image" for item in private["content"]),
            "password field allowed a screenshot")
    final["sensitive_image_withheld"] = True
    return final


def repeated(a, encoder):
    call(a,action="open",url=URL+"?read")
    args = {"action":"read","if_changed":True}
    replies, times = [], []
    for number in range(4):
        if number==3:
            require(inspect(a,'document.querySelector("#pages button").textContent="Selection changed";true'),
                    "could not change fixture")
        started = time.monotonic()
        value = call(a,**args)
        times.append((time.monotonic()-started)*1000)
        reply = value["content"][0]["text"]
        if number in (1,2) and value.get("_meta",{}).get("godspeed/unchanged") is True:
            require("Same returned content" in reply, "missing comparison scope")
        else:
            require("Practice clip 90" in reply and "UNTRUSTED_PAGE_CONTENT" in reply and
                    ("Selection changed" in reply)==(number==3), "incomplete or stale tree")
        replies.append(reply)
    require(inspect(a)["downs"]==0, "unexpected drawing")
    request = json.dumps({"name":"browser","arguments":args},separators=(",",":"))
    inputs = len(encoder.encode_ordinary(request))*len(replies)
    outputs = sum(len(encoder.encode_ordinary(text)) for text in replies)
    return {"request_tokens":inputs,"reply_tokens":outputs,"total_tokens":inputs+outputs,
            "calls":len(replies),"ms":round(sum(times),1)}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--adapter", type=Path, default=ADAPTER)
    p.add_argument("--headless-shell", type=Path)
    p.add_argument("--baseline", type=Path)
    p.add_argument("--pairs", type=int, default=6, choices=range(1,21))
    p.add_argument("--png",type=Path)
    args = p.parse_args()
    a = load(args.adapter)
    with browser(a,args.headless_shell):
        result = {"independent_check":probe(a,args.png)}
    if args.baseline:
        import tiktoken
        encoder = tiktoken.get_encoding("o200k_base")
        rows = {"baseline":[],"candidate":[]}
        for k in range(args.pairs):
            for label in (["baseline","candidate"] if k%2==0 else ["candidate","baseline"]):
                instance = load(args.baseline if label=="baseline" else args.adapter)
                with browser(instance,args.headless_shell):
                    rows[label].append(repeated(instance,encoder))
        result.update(samples=rows,summary={name:{metric:[min(points),statistics.median(points),max(points)]
            for metric in group[0] for points in [[r[metric] for r in group]]} for name,group in rows.items()},
            order="min, median, max", encoding="o200k_base", counts="four requests and visible replies, excluding schema")
    print(json.dumps(dict(result,cleanup_confirmed=True),indent=2))


if __name__=="__main__":
    main()
