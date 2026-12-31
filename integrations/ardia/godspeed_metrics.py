"""Private, content-free measurements for the existing encrypted learning archive."""
import datetime
import json
import os
from pathlib import Path
import stat
import time

TOOLS = frozenset(("batch","parallel_batches","handoff","query","wait_for","get_app_state",
                   "browser_batch","browser","iphone_batch","local_review","cua_verify","driver_status"))
STATES = ("verified","acknowledged","outcome_unknown","not_sent")
MODES = ("private","read","run","inspect","query","status")
COUNTERS = ("fresh_trees","confirmed_attribute_checks","attribute_fallbacks","reused_foreground")


def numeric(value):
    return type(value) is int and 0 <= value <= 86400000


def event(job, result):
    if job.tool not in TOOLS:
        return None
    data = result.get("structuredContent") or {}
    meta = result.get("_meta") or {}
    state = meta.get("godspeed/delivery_state",data.get("delivery"))
    row = dict(schema=1,unix_ms=time.time_ns()//1000000,tool=job.tool,
               wall_ms=max(0,round((time.monotonic()-job.started)*1000)),
               delivery=state if state in STATES else "unreported",
               error=result.get("isError") is not False)
    stages = meta.get("godspeed/stages") or {}
    if numeric(stages.get("queue_ms")):
        row["queue_ms"] = stages["queue_ms"]
    for key in ("steps","jobs","documents","checks","labels"):
        raw = job.args.get(key)
        if isinstance(raw,list):
            row[key+"_count"] = len(raw)
    if job.tool == "iphone_batch":
        if job.args.get("mode") in MODES:
            row["mode"] = job.args["mode"]
        for key in ("elapsed_ms","completed","inputs_sent","requested"):
            if numeric(data.get(key)):
                row[key] = data[key]
        for key in COUNTERS:
            value = (data.get("ax_counts") or {}).get(key)
            if numeric(value):
                row[key] = value
        times = data.get("step_ms")
        if isinstance(times,list) and len(times)<=60 and all(map(numeric,times)):
            row["step_ms"] = times
        if data.get("query_status") in ("observed","incomplete"):
            row["query_status"] = data["query_status"]
        if isinstance(data.get("hits"),list):
            row["matched_count"] = len(data["hits"])
    if job.tool == "cua_verify":
        if type(data.get("warm")) is bool:
            row["warm"] = data["warm"]
        if numeric(data.get("samples")):
            row["samples"] = data["samples"]
        if data.get("status") in ("satisfied","unsatisfied","unknown"):
            row["status"] = data["status"]
    if job.tool == "local_review" and isinstance(data.get("results"),list):
        items = data["results"]
        for key in ("review","eligible","blocked","skipped"):
            row[key+"_count"] = sum(len(item.get(key,[])) for item in items)
        row["uncertain_count"] = sum(item.get("status")=="uncertain" for item in items)
    return row


def record(job, result):
    if os.environ.get("GODSPEED_OBSERVATIONS","1").lower() in ("off","no","false","0"):
        return
    row = event(job,result)
    if row is None:
        return
    override = os.environ.get("GODSPEED_OBSERVATIONS_DIR")
    directory = Path(override)/"learning" if override else Path.home()/".godspeed"/"learning"
    directory.mkdir(mode=0o700,parents=True,exist_ok=True)
    file = directory/("routes-"+datetime.date.today().isoformat()+".jsonl")
    fd = os.open(file,os.O_WRONLY|os.O_CREAT|os.O_APPEND|os.O_NOFOLLOW|os.O_NONBLOCK,0o600)
    try:
        info = os.fstat(fd)
        if stat.S_ISREG(info.st_mode) and info.st_uid==os.getuid() and info.st_nlink==1 and not info.st_mode & 0o077:
            os.write(fd,(json.dumps(row,separators=(",",":"))+"\n").encode())
    finally:
        os.close(fd)
