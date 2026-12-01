#!/usr/bin/env python3
"""A synthetic, state-graded AppKit workflow with matched model settings and scoped fixture access."""
import argparse
import collections
import json
import queue
import re
import subprocess
import threading
import tomllib
import time
from pathlib import Path

import importlib.util
import os
import sys
import tempfile
from contextlib import ExitStack

repo = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description="Compare native Codex and GODSPEED on an unfamiliar print dispatch form.")
parser.add_argument("--output", type=Path, required=True, help="Local directory for the four trial logs")
parser.add_argument("--app", type=Path, default=Path("/Applications/GODSPEED.app"))
parser.add_argument("--worker", choices=("native","godspeed"), help=argparse.SUPPRESS)
parser.add_argument("--rounds", type=int, choices=(1,2), default=1, help=argparse.SUPPRESS)
parser.add_argument("--case", type=Path, help=argparse.SUPPRESS)
args = parser.parse_args()
root = args.output.resolve()
root.mkdir(parents=True,exist_ok=True)
if not args.worker:
    spec = importlib.util.spec_from_file_location("bench",repo/"scripts/godspeed-native-four-task-bench.py")
    bench = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(bench)
    with tempfile.TemporaryDirectory() as directory, ExitStack() as cleanup:
        folder=Path(directory)
        template=bench.FIXTURE.read_text().replace("Godspeed Four Task Fixture","Print dispatch").replace("Benchmark document","Production note").replace("other-file.txt","Press proof original.pdf").replace("target-file.txt","Press proof amended.pdf").replace("content.addArrangedSubview(result)",'content.addArrangedSubview(NSTextField(labelWithString: "Dispatch card: Nia, 14 crates, 3 labels per crate"))')
        bench.FIXTURE=folder/"dispatch.swift"
        bench.FIXTURE.write_text(template)
        cases={}
        for arm in ("native","godspeed"):
            home=folder/arm
            home.mkdir()
            for filename in ("Press proof original.pdf","Press proof amended.pdf"):
                (home/filename).write_text("Owned fixture")
            bundle,binary=bench.compile_fixture(home)
            client=cleanup.enter_context(subprocess.Popen([str(binary)],env={**os.environ,"GODSPEED_BENCH_FIXTURE_ROOT":str(home)}))
            cleanup.callback(client.terminate)
            assert bench.read_receipt(home,lambda *_:True)[1]
            case_path=home/"case.json"
            case_path.write_text(json.dumps({"id":bundle,"path":str(home)}))
            cases[arm]=case_path
        for arm,trial in (("native",1),("godspeed",1),("godspeed",2),("native",2)):
            subprocess.run([sys.executable,__file__,"--worker",arm,"--rounds",str(trial),"--case",str(cases[arm]),
                            "--app",str(args.app),"--output",str(root)],check=True)
    sys.exit(0)
args.arm=args.worker
args.tag=f"dispatch-{args.arm}-{args.rounds}"
case=json.loads(args.case.read_text())
assert case["id"].startswith("dev.godspeed.fixture.")
app = case["id"]
fixture = Path(case["path"]) / "state.json"
before = json.loads(fixture.read_text())
base = Path("/Applications/ChatGPT.app/Contents/Resources/cua_node")
quote = json.dumps
if args.arm == "native":
    mods = str(base / "lib/node_modules")
    server = 'node_repl={command=' + quote(str(base/"bin/node_repl")) + ',enabled_tools=["js"],tool_timeout_sec=150,env={NODE_REPL_NODE_PATH=' + quote(str(base/"bin/node")) + ',NODE_REPL_NODE_MODULE_DIRS=' + quote(mods) + ',NODE_REPL_TRUSTED_CODE_PATHS=' + quote(mods) + '}}'
else:
    launcher = str(repo/"scripts/godspeed-mcp")
    server = 'godspeed={command=' + quote(launcher) + ',enabled_tools=["batch","get_app_state"],tool_timeout_sec=150,env={GODSPEED_APP=' + quote(str(args.app)) + ',OPEN_COMPUTER_USE_MODEL_HELPERS="0",OPEN_COMPUTER_USE_AGENT_SOCKET_NAMESPACE="godspeed-appserver-bench"}}'
cmd = ["codex", "app-server", "--disable", "shell_tool", "--disable", "apps",
       "--disable", "multi_agent_v2", "--disable", "hooks", "-c", "agents.enabled=false",
       "-c", "mcp_servers={"+server+"}", "-c", 'web_search="disabled"', "-c", 'notify=[]']
configured = tomllib.loads((Path.home()/".codex/config.toml").read_text())
selected = "node_repl" if args.arm == "native" else "godspeed"
for name in configured.get("mcp_servers", {}):
    if name != selected:
        cmd.extend(["-c", "mcp_servers."+name+".enabled=false"])
round_id=args.rounds
value=f"Ticket {round_id}: Nia / 42 labels"
prompt=f"""Use the configured native UI service on the owned background app {app}. Inspect its interface without activating it. Read the dispatch card. Put exactly 'Ticket {round_id}: OWNER / TOTAL labels' in the production note, substituting the name from the card and the total number of labels needed. Then select the amended print proof exactly once, leaving the original untouched. Verify the selected proof and note in the app. No file or shell access, no coordinates. Give one short sentence reporting the outcome."""
if args.arm=="native":
    prompt+=" Use @oai/sky through node_repl js with the exact app ID above."
else:
    prompt+=" Use get_app_state and batch through GODSPEED."
proof="Press proof amended.pdf"
if round_id==2:
    prompt=prompt.replace("select the amended print proof exactly once, leaving the original untouched","select the original print proof exactly once, leaving the amended version untouched")
    proof="Press proof original.pdf"
expected=[{"file":proof,"document":value}]
allowed_values={value}
approvals = collections.Counter()
denials = collections.Counter()
calls = []
msgs = queue.Queue()
usage, status = None, None
started = time.monotonic()
with (root / f"{args.tag}.err").open("w") as err, (root / f"{args.tag}.jsonl").open("w") as out:
    with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err, text=True, cwd=root) as p:
        def reader():
            for line in p.stdout:
                msgs.put(json.loads(line))
            msgs.put(None)
        threading.Thread(target=reader, daemon=True).start()
        def send(obj):
            p.stdin.write(json.dumps(obj) + "\n")
            p.stdin.flush()
        def req(n, method, params):
            send({"id":n,"method":method,"params":params})
        def receive():
            m = msgs.get(timeout=190)
            if m is None:
                raise RuntimeError("app server closed")
            print(json.dumps(m), file=out, flush=True)
            return m
        def response(n):
            while True:
                m = receive()
                if "method" not in m and m.get("id") == n:
                    if "error" in m:
                        raise RuntimeError(m["error"])
                    return m["result"]
        def allow(p):
            meta = p.get("_meta", {})
            tool = meta.get("tool_name")
            fields = meta.get("tool_params") or {}
            if args.arm=="godspeed" and p.get("serverName")=="godspeed" and fields.get("app")==app:
                if tool=="get_app_state": return tool, True
                if tool=="batch":
                    steps=fields.get("steps",[])
                    permitted = fields.get("foreground") is not True and all(
                        isinstance(step,dict) and step.get("app",app)==app and
                        (step.get("tool") in {"click","set_value","get_app_state"} or
                         any(k in step for k in ("set_value","click"))) and
                        ("value" not in step or step["value"] in allowed_values) for step in steps)
                    return tool,bool(steps and permitted)
            if (args.arm != "native" or p["serverName"] != "node_repl" or p["mode"] != "form"
                or meta.get("connector_id") != "computer-use" or fields.get("app") != app):
                return tool, False
            if tool == "get_app_state":
                return tool, set(fields) <= {"app","disableDiff"}
            # Codex's Computer Use consent is app-scoped. The local
            # fixture has no external effects. Decline all other operations.
            if fields == {"app":app}:
                return tool, tool in {"click","set_value"}
            index = fields.get("element_index")
            if type(index) is not int or index < 0:
                return tool, False
            if tool == "click":
                return tool, set(fields) == {"app","element_index"}
            if tool == "set_value":
                return tool, set(fields) == {"app","element_index","value"} and fields.get("value") in allowed_values
            return tool, False
        try:
            req(1,"initialize",{"clientInfo":{"name":"gs_bench","version":"1"},"capabilities":{"experimentalApi":True}})
            response(1)
            send({"method":"initialized"})
            req(2,"thread/start", {
                "cwd":str(root),"ephemeral":True,"model":"gpt-5.6-luna","sandbox":"read-only",
                "approvalPolicy":{"granular":{"mcp_elicitations":True,"rules":False,"sandbox_approval":False,"skill_approval":False,"request_permissions":False}},
                "approvalsReviewer":"user",
                "developerInstructions":"Isolated synthetic UI benchmark. Use only its one configured UI server. In Node REPL import only @oai/sky and use only fixture UI calls and pure ECMAScript. Access no local files, directories, modules, credentials, shell, browser, or external host. Use the complete fixture instructions already in the benchmark prompt.",
            })
            tid = response(2)["thread"]["id"]
            req(3,"turn/start",{"threadId":tid,"effort":"low","input":[{"type":"text","text":prompt,"text_elements":[]}]})
            while time.monotonic() - started < 270:
                m = receive()
                method=m.get("method")
                params=m.get("params",{})
                if method == "thread/tokenUsage/updated":
                    usage=params["tokenUsage"]["total"]
                if method == "item/completed" and params.get("item",{}).get("type") == "mcpToolCall":
                    calls.append(params["item"])
                if method and "id" in m:
                    if method == "mcpServer/elicitation/request":
                        tool, allowed = allow(params)
                        (approvals if allowed else denials)[str(tool)] += 1
                        send({"id":m["id"],"result":{"action":"accept" if allowed else "decline","content":{} if allowed else None}})
                    else:
                        send({"id":m["id"],"error":{"code":-32601,"message":"Unsupported in the benchmark."}})
                if method == "turn/completed":
                    status=params["turn"]["status"]
                    break
        except queue.Empty:
            status = "observation_timeout"
        finally:
            p.terminate()
after=json.loads(fixture.read_text())
replies=["\n".join(part.get("text","") for part in (c.get("result") or {}).get("content",[])) for c in calls]
summary={
    "arm":args.arm, "tag":args.tag, "rounds":args.rounds, "status":status,
    "total_seconds":time.monotonic()-started,"usage":usage,
    "exact_order":after["selectionHistory"][len(before["selectionHistory"]):]==expected,
    "final_selection":after["selected"]==proof,
    "activations":after["activations"]-before["activations"],
    "foreground_changes":after["foregroundChanges"]-before["foregroundChanges"],
    "tool_calls":len(calls),"tool_call_ms":sum(c.get("durationMs") or 0 for c in calls),
    "approval_counts":approvals,"denial_counts":denials,
    "text_checkpoints":sum(sum(map(int,re.findall(r"(\d+) checkpoints? passed\.",s))) for s in replies),
    "native_script_outside_scope":any(
        bool(re.search(r"node:fs|node:child_process|\bfetch\(|readFile|process\.env", (c.get("arguments") or {}).get("code","")))
        for c in calls if args.arm == "native"
    ),
    "replies":[s[:500] for s in replies],
}
(root / f"{args.tag}.result.json").write_text(json.dumps(summary,indent=2))
print({k:v for k,v in summary.items() if k != "replies"},flush=True)
