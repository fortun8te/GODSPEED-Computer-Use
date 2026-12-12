#!/usr/bin/env python3
"""Exercise the actual local MCP proxy and Ardia, using only private disposable targets.

Pass an executable wrapper that launches the proxy plus its Godspeed app binary in MCP mode.
The wrapper must run in a fresh session. The form is a local file without networking.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import time
import uuid

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('controls', HERE / 'godspeed-controls-live.py')
ct = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ct)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--launcher", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(mode=0o700, parents=True, exist_ok=False)
    if not ct.available():
        raise SystemExit("HOLD desktop locked or in use")
    binary, identity = ct.compile_fixture(root)
    os.environ.update({
        "OPEN_COMPUTER_USE_AGENT_SOCKET_NAMESPACE": "gs-mixed-" + uuid.uuid4().hex,
        "OPEN_COMPUTER_USE_AGENT_IDLE_EXIT_SECONDS": "12", "GODSPEED_OBSERVATIONS":"0",
        "OPEN_COMPUTER_USE_MODEL_HELPERS":"0", "OPEN_COMPUTER_USE_LEARNING_LOG":"0",
        "OPEN_COMPUTER_USE_APP_GLOW":"0", "OPEN_COMPUTER_USE_BROWSER":"0",
    })
    if not ct.available():
        raise SystemExit("HOLD activity before starting fixture")
    process = subprocess.Popen([str(binary)], env={**os.environ,"PROBE_ROOT":str(root)}, stderr=subprocess.DEVNULL)
    client = None
    opened = False
    report = {}
    calls = []

    def fixture():
        state = json.loads((root / "receipt.json").read_text())
        if any(state[key] for key in ("active", "app_switches", "activated", "key", "pointer_changed")):
            raise RuntimeError("The session changed during the fixture check")
        return state

    def call(key, tool, arguments, cleanup=False):
        if not cleanup:
            if not ct.available(2) or process.poll() is not None:
                raise RuntimeError("Desktop activity or fixture unavailable")
            fixture()
        started = time.monotonic()
        reply, size = client.request("tools/call", {"name":tool, "arguments":arguments}, timeout=70)
        result = reply.get("result") or {}
        text = "\n".join(x.get("text", "") for x in result.get("content", []) if x.get("type") == "text")
        if reply.get("error"):
            raise RuntimeError("MCP protocol error")
        elapsed = round((time.monotonic()-started)*1000,1)
        calls.append({"name":key,"ms":elapsed,"bytes":size,"failed":result.get("isError"),
                      "delivery":result.get("_meta",{}).get("godspeed/delivery_state")})
        (root / "calls.json").write_text(json.dumps(calls,indent=2))
        (root / (key+".json")).write_text(json.dumps(result,indent=2))
        print(key,elapsed,"ms",size,"bytes",result.get("isError"),flush=True)
        return result,text

    try:
        until = time.monotonic() + 6
        while not (root/"receipt.json").is_file() and time.monotonic()<until:
            time.sleep(.025)
        with (root/"driver.log").open("w") as log:
            client = ct.bench.MCP(args.launcher, log, helper=False, client="mixed-fixture")
        print(client.handshake(),flush=True)
        initial = fixture()
        # Bind through the same MCP client. The fixture's external window number
        # only checks identity. It cannot grant an unobserved action target.
        observed, window_text = call("observe", "get_app_state", {"app":identity, "compact":True})
        if observed.get("isError") or f"Window ID: {initial['window']}" not in window_text:
            raise RuntimeError("The exact fixture window was not observed on this connection")
        page = (HERE / "fixtures/WorkflowForm.html").as_uri()
        steps = [
            {"tool":"set_value","label":"Level","value":"42.5"},
            {"tool":"browser","action":"open","url":page,"state":"domcontentloaded"},
            {"tool":"browser","action":"fill_field","label":"Reference","text":"GS047"},
            {"tool":"browser","action":"check","role":"checkbox","label":"Include proof"},
            {"tool":"browser","action":"select","label":"Department","option":"Dispatch"},
            {"tool":"browser","action":"click","role":"button","label":"Apply"},
            {"tool":"browser","action":"wait_for","text":"Saved 1 GS047 Dispatch with proof","timeout":3},
            {"tool":"set_value","label":"Note","value":"GS047"},
            {"tool":"click","label":"Week"},
            {"tool":"click","label":"Prepare"},
            {"tool":"wait_for","label":"Confirm","condition":"enabled","timeout":2},
            {"tool":"click","label":"Confirm"},
        ]
        workflow = {"app":identity,"window_id":initial["window"],"steps":steps,"compact":True,
                    "strict_background":True,"return_state":False,"effects":False,
                    "done_when":[{"control":"Week","state":"checked"},{"field":"Note","equals":"GS047"},
                                 {"appeared":"Submitted 1"}]}
        inspected, _ = call("inspect", "batch", {"inspect_plan":workflow})
        info = inspected.get("_meta",{}).get("godspeed/plan",{})
        assert not inspected["isError"] and info.get("executed") is False
        assert info.get("total_steps")==12 and info.get("write_steps")==[1,2,3,4,5,6,8,9,10,12], info
        assert initial == fixture()
        tabs, text = call("after-inspect","browser",{"action":"tabs"})
        assert not tabs["isError"] and "No owned tabs." in text
        opened = True
        result,_ = call("mixed","batch",workflow)
        report = result.get("structuredContent",{})
        actual = fixture()
        assert not result.get("isError") and report.get("completed_steps")==12, report
        assert [p['backend'] for p in report['stages']] == ["Mac","Ardia","Mac"]
        assert report['passed_checks']==[7] and report['stages'][-1]["completion"]=="verified",report
        assert actual["submissions"]==[{"note":"GS047","week":"yes","level":"42.5"}],actual
        assert actual["actions"]==["Week","Prepare","Confirm"]
        assert actual["writes"]==[42.5]
        read,text=call("web-result","browser",{"action":"read_text","full":True})
        assert not read.get("isError") and "Saved 1 GS047 Dispatch with proof" in text
        form,text=call("form","browser",{"action":"form"})
        assert not form.get("isError") and "GS047" in text
        flag,text=call("state","browser",{"action":"control_state","role":"checkbox","label":"Include proof","condition":"checked"})
        assert not flag.get("isError") and "true" in text.lower()
        assert actual == fixture()
        print("One independent native submission, one browser submission, no input on inspection.",flush=True)
    finally:
        try:
            if client and opened:
                result,text=call("tabs","browser",{"action":"tabs"},cleanup=True)
                if not result.get("isError"):
                    for n in re.findall(r'(?m)^t([0-9]+)\b',text):
                        call("close"+n,"browser",{"action":"close_tab","tab_id":int(n)},cleanup=True)
                    result,text=call("after","browser",{"action":"tabs"},cleanup=True)
                    assert "No owned tabs" in text
            if report:
                fixture()
        finally:
            (root/"finish").touch()
            ct.bench.stop_process(process, 2)
            if client:
                client.close()


if __name__=="__main__":
    main()
