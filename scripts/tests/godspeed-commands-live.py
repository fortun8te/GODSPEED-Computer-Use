#!/usr/bin/env python3
"""Local voice, toggles, waits and scrolling against one independently instrumented practice window."""
import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import runpy
import subprocess
import time
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
tools = runpy.run_path(str(HERE/"godspeed-reading-check.py"))
taskset = tools["taskset"]


def require(value, message):
    if not value:
        raise RuntimeError(message)


def test(app_bundle, voice_file, microphone_free):
    local = runpy.run_path(str(voice_file))
    receipt = runpy.run_path(str(voice_file.with_name("godspeed-receipt.py")))
    with tools["practice"](commands=True) as (root, app, window, read), ExitStack() as stack:
        initial = read()
        log = stack.enter_context((root/"driver.log").open("wb"))
        driver = taskset.Godspeed(app_bundle,stack,tools["bench"],log)
        binary = app_bundle/"Contents/MacOS/OpenComputerUse"
        report = {"activation_change":0,"helper_calls":0}
        def call(name, expect=True, **kwargs):
            params = {"name":name, "arguments":{"app":app,"window_id":window, "strict_background":True,**kwargs}}
            raw,_ = driver.client.request("tools/call",params,timeout=20)
            require(taskset.failed(raw) != expect, f"unexpected {name} result: {taskset.text_of(raw)[:190]}")
            return raw["result"]

        def command(goal, check, status):
            result = call("handoff",goal=goal,done_when=check,inference="command")
            got = receipt["parse"](result)
            require(got and got["terminal"] and got["status"]==status, f"unexpected {status} receipt")
            measures = result["_meta"]["godspeed/handoff"]
            report["helper_calls"] += measures["chooser"] + measures["model"]
            require(measures["chooser"]==measures["model"]==measures["recipe"]==0, "helper or recipe used")
            return got["delivered"]

        goals = ("Turn on Weekly","Turn on Weekly","Zet Weekly uit")
        states = (True,True,False)
        report["switch_delivery"] = []
        for i,(goal,wanted) in enumerate(zip(goals,states)):
            status = "already_satisfied" if i==1 else "verified"
            report["switch_delivery"].append(command(goal,{"control":"Weekly","state":"checked" if wanted else "unchecked"},status))
            taskset.wait_until(lambda: read()["weekly"] is wanted, 2)
        require(report["switch_delivery"]==[True,False,True],"duplicate switch delivery")
        rejected = call("handoff",False,goal="Klik op Betaal",done_when={"text":"Practice complete"},inference="command")
        require(rejected["_meta"]["godspeed/delivery_state"]=="not_sent","unsafe command reached the app")
        report["risky_refused"] = True

        key = "Click on Details"
        heard = key
        if microphone_free:
            phrase = root/"command.aiff"
            wav = root/"command.wav"
            subprocess.run(["/usr/bin/say","-v","Samantha","-o",str(phrase),key+"."],check=True)
            subprocess.run(["/usr/bin/afconvert","-f","WAVE","-d","LEI16@16000","-c","1",str(phrase),str(wav)],check=True)
            heard = local["transcribe"](wav, "en")
        option = {"goal":key,"done_when":{"text":"Preview available"}}
        packet = {"app":app,"window_id":window,"choices":[option]}
        match = local["choose"](packet,heard)
        require(match and match[0]==1,"voice did not match the host choice")
        # Use a unique socket and the test caller's existing service for this particular driver.
        space = "gs-local-command-" + os.urandom(9).hex()
        import hashlib
        socket = "godspeed-agent-" + hashlib.sha256(space.encode()).hexdigest()[:16] + ".sock"
        stack.callback(lambda:taskset.terminate(taskset.processes("__open-computer-use-app-agent ",socket)))
        with patch.dict(os.environ,OPEN_COMPUTER_USE_AGENT_SOCKET_NAMESPACE=space,OPEN_COMPUTER_USE_AGENT_IDLE_EXIT_SECONDS="15",
                        OPEN_COMPUTER_USE_VISUAL_CURSOR="0",OPEN_COMPUTER_USE_APP_GLOW="0"):
            first = local["run"](match[1],binary)
            require(first==("verified",True), f"first command: {first}")
            taskset.wait_until(lambda:read()["details"]==1,2)
            second = local["run"](match[1],binary)
            # The label is already there. Presence alone does not prove the causal action.
            require(second==("unverified",False), f"repeat command: {second}")
            report["repeat_text_check"] = second[0]
        report["voice"] = microphone_free
        report["button_presses"] = read()["details"]
        require(report["button_presses"]==1,"duplicate button press")

        # A query cannot succeed by combining separate observations.
        call("click",label="Prepare",return_state=False)
        started = time.monotonic()
        result = call("query",texts=["Ready","Prepare"],exact=True,wait_ms=4000)
        data = json.loads(result["content"][0]["text"])
        require(data["window_id"]==window and data.get("wait")=="matched" and not data["truncated"]
                and {i for row in data["matches"] for i in row["hits"]}=={1,2}, "failed readback")
        report["wait_ms"] = round((time.monotonic()-started)*1000)
        call("click",label="Confirm",return_state=False)
        taskset.wait_until(lambda:read()["confirms"]==1,2)
        missed = call("query",False,texts=["Missing practice control","Prepare"],exact=True,wait_ms=180)
        require(missed["_meta"]["godspeed/delivery_state"]=="not_sent", "absent target was accepted")
        report["missing_refused"] = True
        call("scroll",label="Records",direction="down",pages=0.5)
        state=taskset.wait_until(lambda: (s if (s:=read())["scroll"]>0 else None),2)
        report["scroll"] = state["scroll"]
        report["page"] = state["page"]
        require(.40 <= state["scroll"]/state["page"] <= .5, "fractional scroll mismatch")
        final = read()
        report["activation_change"] = final["activations"]-initial["activations"]
        require(not final["front"] and not report["activation_change"] and final["details"]==final["confirms"]==1
                and not final["weekly"] and not final["bookings"], "unintended activation or input")
        return report


if __name__=="__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--voice-file", type=Path, default=HERE.parent/"godspeed-local.py")
    parser.add_argument("--synthetic-speech",action="store_true")
    settings = parser.parse_args()
    print(json.dumps(test(settings.app,settings.voice_file,settings.synthetic_speech),indent=2))
