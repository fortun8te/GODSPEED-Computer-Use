#!/usr/bin/env python3
"""Compile local navigation templates into Godspeed batch arguments.

Only `run` touches the desktop, through the installed driver, and only with
GODSPEED_FLOW_RUN=1. Every other subcommand has no UI access.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import tempfile

ROOT=Path.home()/".godspeed"
BIN="/Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse"
TIMEOUT=120
NAME=re.compile(r"[a-z0-9][a-z0-9_-]{0,62}/[a-z0-9][a-z0-9_-]{0,62}")
SLOT=re.compile(r"\{\{([A-Za-z][A-Za-z0-9_]{0,47})\}\}")
RISK=re.compile(r"(?i)\b(delete|remove|send|confirm|buy|pay|install|authorize|allow|share|submit|publish|reset|erase|quit|password|token|otp|api.key|verwijder|verstuur|betaal|koop|wachtwoord)\b")


def read(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size>4*1024*1024:
        raise ValueError("missing or unsafe local file")
    return json.loads(path.read_bytes())


def safe(value):
    return isinstance(value,str) and 0<len(value)<=200 and value.strip()==value and value.isprintable() and not RISK.search(value)


def validate(plan):
    if (not isinstance(plan,dict) or set(plan)-{"app","goal","pin_window","steps","done_when","compact","return_state"}
        or plan.get("pin_window") is not True or not safe(plan.get("app")) or not safe(plan.get("goal","navigation"))):
        raise ValueError("expected named pinned Mac navigation")
    steps=plan.get("steps")
    if not isinstance(steps,list) or not 1<=len(steps)<=40:
        raise ValueError("expected 1 to 40 steps")
    for step in steps:
        if (not isinstance(step,dict) or set(step)!={"tool","label"} or step.get("tool")!="click"
            or not safe(step["label"]) or "{" in step["label"]):
            raise ValueError("use only fixed, non-sensitive navigation labels")
    checks=plan.get("done_when")
    if isinstance(checks,dict):checks=[checks]
    if not isinstance(checks,list) or not 1<=len(checks)<=8:
        raise ValueError("require a destination check")
    slots=set()
    for check in checks:
        if not isinstance(check,dict) or set(check)!={"text"} or not safe(check["text"]):
            raise ValueError("require destination text")
        text=check["text"]
        if match:=SLOT.fullmatch(text):
            slots.add(match[1])
        elif "{" in text or "}" in text or len(text)<5:
            raise ValueError("use a complete placeholder or distinctive text")
    return sorted(slots)


def path_for(root,name):
    if not NAME.fullmatch(name) or root.is_symlink() or (root/"jobs").is_symlink():
        raise ValueError("use group/name")
    path=root/"jobs"/(name+".json")
    if path.parent.is_symlink():raise ValueError("unsafe group")
    return path


def save(root,name,plan):
    slots=validate(plan)
    path=path_for(root,name)
    path.parent.mkdir(parents=True,mode=0o700,exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent,mode="w") as f:
        json.dump(plan,f,ensure_ascii=False)
        f.flush()
        os.link(f.name,path)
    return dict(name=name,slots=slots,executed=False)


def compile_job(plan,values):
    slots=validate(plan)
    if not isinstance(values,dict) or sorted(values)!=slots:
        raise ValueError("provide exactly the listed check slots")
    checks=plan["done_when"]
    if isinstance(checks,dict):checks=[checks]
    checks=[{"text":values[m[1]] if (m:=SLOT.fullmatch(c["text"])) else c["text"]} for c in checks]
    result=dict(plan,done_when=checks,compact=True,return_state=False,strict_background=True)
    if validate({k:v for k,v in result.items() if k!="strict_background"}):
        raise ValueError("unresolved check")
    return result


def receipts():
    spec=importlib.util.spec_from_file_location("godspeed_receipt",Path(__file__).resolve().with_name("godspeed-receipt.py"))
    module=importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def run(name,plan,values):
    arguments=dict(compile_job(plan,values),strict_background=True,compact=True)
    parser=receipts()
    command=[os.environ.get("GODSPEED_BIN") or BIN,"call","batch","--args",json.dumps(arguments,ensure_ascii=False)]
    result,code=None,None
    try:
        # Child output can hold screen text, so none of it is passed on.
        child=subprocess.run(command,stdin=subprocess.DEVNULL,capture_output=True,timeout=TIMEOUT)
        code=child.returncode
        result=json.loads(child.stdout)
    except (subprocess.TimeoutExpired,ValueError,RecursionError):
        pass
    receipt=parser.parse(result)
    if receipt is not None and (receipt["tool"] != "batch" or receipt["steps"]["total"] != len(arguments["steps"])):
        receipt = None
    return dict(name=name,executed=True,terminal=code==0 and receipt is not None and receipt["terminal"],receipt=receipt,exit=code)


def lookup(root,app,goal):
    rows=read(root/"recipes.json")
    matches=[r for r in rows if isinstance(r,dict) and r.get("app")==app and r.get("goal")==goal and r.get("champion") is True]
    if len(matches)!=1: return None
    r=matches[0]
    if (r.get("verified") is not True or not r.get("version") or not r.get("window") or r.get("params")
        or r.get("failures")!=0 or not r.get("done_when") or not r.get("steps")):return None
    return dict(app=app,goal=goal,strict_background=True,compact=True,return_state=False)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    cmd=parser.add_subparsers(dest="op",required=True)
    cmd.add_parser("list")
    cmd.add_parser("candidates")
    for op in ("save","inspect","prepare","run"):
        cmd.add_parser(op).add_argument("name")
    cmd.add_parser("lookup")
    args=parser.parse_args()
    if args.op=="run" and os.environ.get("GODSPEED_FLOW_RUN")!="1":
        sys.exit("Set GODSPEED_FLOW_RUN=1 to run a saved workflow.")
    if args.op=="candidates":
        db=sqlite3.connect((ROOT/"dataset/evidence.sqlite").as_uri()+"?mode=ro",uri=True)
        try:
            db.row_factory=sqlite3.Row
            return [dict(row) for row in db.execute(
                "SELECT * FROM workflow_candidates ORDER BY total_ms DESC,pattern LIMIT 25")]
        finally:
            db.close()
    if args.op=="list":
        results=[]
        for path in sorted((ROOT/"jobs").glob("*/*.json")):
            name=path.parent.name+"/"+path.stem
            try:results.append(dict(name=name,slots=validate(read(path_for(ROOT,name)))))
            except (OSError,ValueError):continue
        return results
    data=json.load(sys.stdin) if not sys.stdin.isatty() else {}
    if args.op=="lookup":
        return lookup(ROOT,data["app"],data["goal"])
    if args.op=="save":return save(ROOT,args.name,data)
    if args.op=="run":return run(args.name,read(path_for(ROOT,args.name)),data)
    result=compile_job(read(path_for(ROOT,args.name)),data)
    if args.op=="inspect":return {"inspect_plan":result}
    return result


if __name__=="__main__":
    try:
        result=main()
        print(json.dumps(result,ensure_ascii=False))
        if isinstance(result,dict) and result.get("executed") is True and not result["terminal"]:sys.exit(1)
    except (ValueError,OSError,KeyError,TypeError,sqlite3.Error) as e:
        sys.exit("Cannot prepare workflow: "+type(e).__name__+". Check the name, template and slots.")
