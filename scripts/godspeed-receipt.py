#!/usr/bin/env python3
"""Validate the compact receipt on a Godspeed tool result. No UI access.

check: one MCP tool result on stdin, prints whether it ends the task.
hook: a host's post-tool hook JSON on stdin, may end the turn (opt-in).
"""
import json
import os
import sys

LIMIT=4*1024*1024
KEYS={"v","tool","status","terminal","delivered","steps","check","next","summary"}
TOOLS=("batch","handoff","browser_batch")
STATUSES=("verified","already_satisfied","unverified","stopped","failed")
CHECKS=("verified","weak_evidence","not_requested","unmet")
NEXT=("none","inspect","resume","fix_then_continue","decide")
DELIVERY={"verified":"verified","already_satisfied":"not_sent"}


def parse(result):
    """The validated receipt, or None."""
    if not isinstance(result,dict) or not isinstance(result.get("_meta"),dict):return None
    meta=result["_meta"]
    r=meta.get("godspeed/receipt")
    if not isinstance(r,dict) or set(r)!=KEYS:return None
    if type(r["v"]) is not int or r["v"]!=1:return None
    for key,allowed in (("tool",TOOLS),("status",STATUSES),("check",CHECKS),("next",NEXT)):
        if not isinstance(r[key],str) or r[key] not in allowed:return None
    if type(r["terminal"]) is not bool or type(r["delivered"]) is not bool:return None
    steps=r["steps"]
    if not isinstance(steps,dict) or set(steps)!={"total","completed","verified"}:return None
    if any(type(n) is not int or not 0<=n<=120 for n in steps.values()):return None
    if not steps["verified"]<=steps["completed"]<=steps["total"]:return None
    summary=r["summary"]
    if not isinstance(summary,str) or not 0<len(summary)<=200 or not summary.isprintable():return None
    if r["terminal"] and (r["status"] not in DELIVERY or r["next"]!="none"
        or r["check"] != "verified" or steps["completed"] != steps["total"]
        or r["delivered"] != (r["status"] == "verified")
        or (r["tool"] != "handoff" and steps["total"] == 0)
        or (r["status"] == "already_satisfied" and (r["tool"] != "handoff" or steps["total"] != 0))
        or result.get("isError") is not False or "error" in result or "godspeed/error_code" in meta
        or meta.get("godspeed/delivery_state")!=DELIVERY[r["status"]]):return None
    if r["terminal"] and "godspeed/batch" in meta:
        batch=meta["godspeed/batch"]
        if (r["tool"]!="batch" or not isinstance(batch,dict) or batch.get("completion")!="verified"
            or batch.get("stop") is not None or batch.get("recovery") is not None
            or type(batch.get("not_run")) is not int or batch["not_run"]!=0
            or type(batch.get("total_steps")) is not int or batch["total_steps"]!=steps["total"]):
            return None
    return r


def terminal(result):
    r=parse(result)
    return r is not None and r["terminal"]


def unwrap(value):
    """The MCP result inside a host's wrapping, or None.

    A result object is taken as it is. Its own content text can hold page text,
    so it is never searched for a receipt.
    """
    for _ in range(6):
        if isinstance(value,dict):return value
        if isinstance(value,str):
            value=json.loads(value)
        elif (isinstance(value,list) and len(value)==1 and isinstance(value[0],dict)
              and value[0].get("type")=="text"):
            value=value[0].get("text")
        else:return None
    return None


def decide(raw):
    """The hook's reply for the given stdin bytes."""
    try:
        if os.environ.get("GODSPEED_END_TURN_ON_VERIFIED")!="1" or len(raw)>LIMIT:return {}
        event=json.loads(raw)
        name=event.get("tool_name")
        if not isinstance(name,str):return {}
        tool=name.removeprefix("mcp__godspeed__")
        if tool not in TOOLS:return {}
        key="tool_response" if "tool_response" in event else "tool_result"
        r=parse(unwrap(event.get(key)))
        if r is None or r["tool"] != tool or not r["terminal"]:return {}
        return {"continue":False,"stopReason":r["summary"]}
    except Exception:
        return {}


def main(argv):
    # A hook must never block a tool call, so it ignores extra arguments and always exits 0.
    if argv[:1]==["hook"]:
        try:reply=decide(sys.stdin.buffer.read(LIMIT+1))
        except Exception:reply={}
        print(json.dumps(reply,ensure_ascii=False))
        return 0
    if argv!=["check"]:
        print("Use: godspeed-receipt.py check|hook",file=sys.stderr)
        return 2
    try:
        raw=sys.stdin.buffer.read(LIMIT+1)
        r=parse(json.loads(raw)) if len(raw)<=LIMIT else None
    except (ValueError,OSError,RecursionError):
        r=None
    if r is None:
        print("No valid receipt.",file=sys.stderr)
        return 2
    print(json.dumps({k:r[k] for k in ("terminal","status","summary")},ensure_ascii=False))
    return 0


if __name__=="__main__":
    sys.exit(main(sys.argv[1:]))
