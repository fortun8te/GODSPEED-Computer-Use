"""Short, bounded requests for the background Mac executor and iPhone helper."""
import json
import os
import re
from pathlib import Path
import subprocess
import time
import unicodedata

import godspeed_cua
import godspeed_pointer
import godspeed_worklists

PHONE = Path("/Applications/iPhone.app/Contents/Resources/phone")
TEXT = {"type":"string", "minLength":1, "maxLength":180}
PATH = {"type":"array", "minItems":1, "maxItems":20, "items":TEXT}


def review_definition():
    def records(fields):
        return {"type":"array","maxItems":1024,"items":{"type":"object","properties":fields,
                "required":list(fields)}}
    identifier = {"type":"string","pattern":"^[A-Za-z0-9._:-]{1,96}$"}
    text = {"type":"string","maxLength":16384}
    flag = {"type":"boolean"}
    task = {"id":identifier,"value":text}
    rows = {**task,"done":flag,"blocked":flag}
    messages = {"id":identifier,**dict.fromkeys(("sender","subject","body","list_id","list_unsubscribe"),text)}
    return {"name":"local_review", "annotations":{"readOnlyHint":True,"destructiveHint":False,
            "openWorldHint":False,"idempotentHint":True},
            "description":"Review up to 16 independent supplied snapshots locally, in order. "
            "sheet needs tasks and rows, inbox needs messages (empty strings for absent headers), "
            "pointer needs sample with desktop point rectangles and window-relative pixels. "
            "Use opaque IDs. Returns suggestions or uncertainty only. No app access, actions or authorization.",
            "inputSchema":{"type":"object","additionalProperties":False,"required":["documents"],
                "properties":{"documents":{"type":"array","minItems":1,"maxItems":16,"items":{
                    "type":"object","required":["kind"],"additionalProperties":False,
                    "properties":{"kind":{"type":"string","enum":["sheet","inbox","pointer"]},
                        "tasks":records(task),"rows":records(rows),"messages":records(messages),
                        "sample":godspeed_pointer.INPUT_SCHEMA}}}}}}


def local_review(job):
    try:
        docs = job.args.get("documents")
        if (set(job.args) != {"documents"} or not isinstance(docs,list) or not 1 <= len(docs) <= 16
                or len(json.dumps(docs, separators=(",",":"), allow_nan=False)) > 2_000_000):
            raise ValueError()
        results = []
        for doc in docs:
            if job.stopped():
                return reply("not_sent",error="cancelled")
            if not isinstance(doc,dict):
                raise ValueError()
            kind = doc.get("kind")
            if kind == "pointer" and set(doc) == {"kind","sample"}:
                result = godspeed_pointer.resolve(doc["sample"])
            elif ((kind == "sheet" and set(doc) == {"kind","tasks","rows"})
                  or (kind == "inbox" and set(doc) == {"kind","messages"})):
                result = godspeed_worklists.plan(doc)
                if kind == "sheet":
                    result = {"eligible":[row["id"] for row in result["updates"]],
                              "blocked":result["blocked"], "skipped":result["skipped"]}
            else:
                raise ValueError()
            results.append({"kind":kind, **result})
        if job.stopped():
            return reply("not_sent",error="cancelled")
        return reply("acknowledged",review_only=True,results=results)
    except (ValueError,TypeError,RecursionError):
        return reply("not_sent",error="invalid_snapshots")


def definitions():
    if godspeed_cua.BINARY.is_file():
        yield godspeed_cua.definition()
    yield review_definition()
    if (Path.home()/"bin/cua-driver-autoupdate").is_file():
        yield {"name":"driver_status","description":"Read installed Godspeed and Cua Driver versions, pending builds, last update checks and saved intent mode. No app action, network check, or update.",
               "inputSchema":{"type":"object","properties":{},"additionalProperties":False},
               "annotations":{"readOnlyHint":True,"destructiveHint":False}}
    yield {"name":"navigate", "description":
        "Known path in a running Mac app. Give exact control names in order and one NEW final text. "
        "One pinned background batch waits for each next control. inspect:true validates without input. "
        "Use batch for forms, multiple windows or other checks. Never approve a sensitive action implicitly.",
        "inputSchema":{"type":"object","additionalProperties":False,"required":["app","path","appears"],
            "properties":{"app":TEXT,"path":PATH,"appears":TEXT,"window_id":{"type":"integer","minimum":1},
                          "inspect":{"type":"boolean"}}}}
    if PHONE.is_file():
        yield {"name":"iphone_batch", "description":
            "Real iPhone. One accessibility-only plan. mode status, read, query with up to 50 exact labels "
            "(one screen, returns matches by index and enabled/selected states), private "
            "(keep capture off and confirm media idle), inspect (no input), or run. "
            "Steps are open app, tap exact label with expect, scroll up/down at a label with expect, or wait for a label. "
            "For consecutive taps omit expect except the last. Include labels on run to query the final screen without another call. "
            "No screenshots, coordinates, typing, sending, deletion, purchases, approvals or auto-retry. "
            "Open a chat or Snap only if specifically requested. Never retry unknown delivery.",
            "inputSchema":{"type":"object","additionalProperties":False,"required":["mode"],
                "properties":{"mode":{"type":"string","enum":["status","read","query","private","inspect","run"]},
                    "steps":{"type":"array","minItems":1,"maxItems":60,"items":{"type":"object","additionalProperties":False,
                        "properties":{"open":TEXT,"tap":TEXT,"scroll":{"type":"string","enum":["up","down"]},
                                      "at":TEXT,"expect":TEXT,"wait":TEXT}}},
                    "labels":{"type":"array","items":TEXT,"minItems":1,"maxItems":50},
                    "timings":{"type":"boolean","description":"Include per-step phone times for run."},
                    "return_labels":{"type":"boolean"}}}}


def label(value):
    if (not isinstance(value, str) or not 1 <= len(value) <= 180 or not value.strip()
            or value != value.strip() or not value.isprintable() or value.startswith("--")):
        raise ValueError("Use a nonempty literal label of at most 180 characters.")
    return value


def native(args):
    if set(args) - {"path","app","appears","window_id","inspect"} or type(args.get("inspect",False)) is not bool:
        raise ValueError("Invalid navigation options.")
    path = args.get("path")
    if not isinstance(path,list) or not 1 <= len(path) <= 20:
        raise ValueError("Provide 1 to 20 named controls.")
    plan = {"app":label(args.get("app")), "strict_background":True, "compact":True,
            "return_state":False, "steps":[], "done_when":[{"appeared":label(args.get("appears"))}]}
    if plan["app"].casefold() in {"iphone","iphone.app","com.michael.iphone","device hub","devicehub","com.apple.dt.devices","iphone mirroring","com.apple.screencontinuity"}:
        raise ValueError("Use iphone_batch for phone actions.")
    if "window_id" in args:
        if type(args["window_id"]) is not int or args["window_id"] <= 0:
            raise ValueError("Use a window ID from a fresh observation.")
        plan["window_id"] = args["window_id"]
    else:
        plan["pin_window"] = True
    for name in path:
        if plan["steps"]:
            plan["steps"].append({"tool":"wait_for","condition":"enabled","label":label(name),"timeout":3})
        plan["steps"].append({"tool":"click","label":label(name)})
    return {"name":"batch", "arguments":{"inspect_plan":plan} if args.get("inspect") else plan}


def validate(args):
    mode = args.get("mode")
    if "labels" in args and mode in ("query", "run", "inspect"):
        items = args["labels"]
        if not isinstance(items,list) or not 1 <= len(items) <= 50:
            raise ValueError("Provide one to fifty labels.")
        for item in items:
            label(item)
        if mode == "query" and set(args)=={"mode","labels"}:
            return []
    if mode in ("status","read","private") and set(args)=={"mode"}:
        return []
    steps = args.get("steps")
    if (mode not in ("run","inspect") or set(args)-{"mode","steps","return_labels","timings","labels"}
            or type(args.get("timings",False)) is not bool
            or type(args.get("return_labels",False)) is not bool
            or not isinstance(steps,list) or not 1 <= len(steps) <= 60):
        raise ValueError("Invalid iPhone plan.")
    result = []
    for i,step in enumerate(steps):
        if not isinstance(step,dict):
            raise ValueError("Each step needs one operation.")
        item = {k:label(v) for k,v in step.items()}
        if (set(item)=={"open"} and i==0) or set(item)=={"wait"}:
            pass
        elif set(item) in ({"tap"},{"tap","expect"}):
            if re.search(r"(?i)\b(send|verstuur|verzend|verzenden|delete|verwijder|remove|buy|koop|pay|betaal|purchase|call|bel)\b",item["tap"]):
                raise ValueError("This action needs individual authorization outside a navigation plan.")
            if "expect" not in item:
                following = steps[i+1] if i+1<len(steps) else None
                item["expect"] = label(following.get("tap") if isinstance(following,dict) else None)
            if item["expect"] == item["tap"]:
                raise ValueError("Choose a distinct result for the tap.")
        elif set(item)=={"scroll","at","expect"} and item["scroll"] in ("up","down"):
            pass
        else:
            raise ValueError("Open only at the start. Use tap with expect, scroll with at and expect, or wait.")
        result.append(item)
    return result


# User strings are JSON data on stdin, never argv, source expressions or selectors.
PROGRAM = """
const sel = label => ({label});
const seen = (r, text) => r && r.apps && r.apps[0] && (r.elements || []).some(e =>
  e.pid === r.apps[0].pid && e.on_screen !== false && e.label === text);
let last, complete = 0, pid = null;
const step_ms = [];
for (const s of plan) {
  const began = timings ? Date.now() : 0;
  if (s.open) {
    const result = launch(s.open);
    if (result.foreground !== true) throw Error("not_in_front");
    pid = result.pid;
    last = null;
  } else if (s.tap) {
    // The helper validates one visible object at dispatch.
    // No position-stability reads are needed for an object-key press.
    last = tap(sel(s.tap), {ax:true, timeout_ms:0, settle:false, expect:sel(s.expect)});
    if (last.input_method !== "ax" || last.expect_met !== true || last.screen_changed !== true)
      throw Error("change_unconfirmed");
  } else {
    if (s.scroll) {
      last = scroll(s.scroll, {ax_at:sel(s.at),screen:true});
      if (last.input_method !== "ax" || last.screen_changed !== true) throw Error("scroll_unconfirmed");
    }
    const text = s.wait || s.expect;
    if (!seen(last, text)) last = waitFor(sel(text), {screen:true,timeout_ms:8000});
  }
  if (last && pid !== null && (!last.apps || !last.apps[0] || last.apps[0].pid !== pid))
    throw Error("unexpected_app");
  if (timings) step_ms.push(Math.max(0,Date.now()-began));
  complete++;
}
const receipt = {completed:complete, checked:true};
if (timings) receipt.step_ms = step_ms;
if (labels || queries.length) {
  const r = last || read({app:true,max_age_ms:300});
  const rows = (r.elements || []).filter(e => e.label && e.role !== "application");
  if (pid !== null && (!r.apps || !r.apps[0] || r.apps[0].pid !== pid)) throw Error("unexpected_app");
  if (labels) {
    receipt.labels = rows.slice(0,48).map(e => String(e.label).slice(0,90));
    receipt.truncated = rows.length > 48;
  }
  if (queries.length && r.apps && r.apps[0] && !r.warning && rows.length) {
    // Only the final observation can answer. No extra reads for a checked tap.
    const normalize = s => s.trim().normalize("NFC");
    const keys = new Map(queries.map(s => [normalize(s), []]));
    for (const e of rows) {
      if (e.on_screen === false || (e.pid != null && e.pid !== r.apps[0].pid)) continue;
      const bucket = keys.get(normalize(e.label));
      if (bucket) bucket.push(e);
    }
    receipt.matches = queries.map(q => {
      const match = keys.get(normalize(q));
      return match.length === 1 ? [1, match[0].enabled === true, match[0].selected === true] : [match.length];
    });
  }
}
return receipt;
"""


def program(steps,labels,timings=False,queries=None):
    return ("const plan = "+json.dumps(steps,ensure_ascii=True,separators=(",",":"))+
            "; const queries = "+json.dumps(queries or [],ensure_ascii=True)+"; const labels = "+json.dumps(labels)+"; const timings = "+json.dumps(timings)+";\n"+PROGRAM).encode()


def reply(delivery,**info):
    error = delivery in ("not_sent","outcome_unknown")
    data = {"delivery":delivery,**info}
    return {"isError":error,"structuredContent":data,
            "content":[{"type":"text","text":json.dumps(data,ensure_ascii=False,separators=(",",":"))}],
            "_meta":{"godspeed/delivery_state":delivery,"godspeed/safe_retry":{
                "not_sent":"after_correction","outcome_unknown":"reconcile_first",
                "verified":"do_not_retry","acknowledged":"do_not_retry"}[delivery]}}


def query_labels(wanted, rows):
    # Return positions only. No field values, nearby text or raw identifiers.
    def norm(s):
        return unicodedata.normalize("NFC",s.strip())
    found = {}
    for e in rows:
        if (not isinstance(e,dict) or not isinstance(e.get("label"),str)
                or e.get("on_screen") is False or e.get("role")=="application"):
            continue
        found.setdefault(norm(e["label"]),[]).append(e)
    hits = []
    for index,name in enumerate(wanted,1):
        elements=found.get(norm(name),[])
        if not elements:
            continue
        hit={"index":index,"count":len(elements)}
        if len(elements)==1:
            hit.update(enabled=elements[0].get("enabled") is True,selected=elements[0].get("selected") is True)
        hits.append(hit)
    return hits


def final_hits(matches, count):
    if not isinstance(matches,list) or len(matches)!=count:
        return None
    hits = []
    for index,row in enumerate(matches,1):
        if not isinstance(row,list) or not row or type(row[0]) is not int or not 0 <= row[0] <= 100000:
            return None
        if row[0] == 1:
            if len(row)!=3 or type(row[1]) is not bool or type(row[2]) is not bool:
                return None
            hits.append(dict(index=index,count=1,enabled=row[1],selected=row[2]))
        elif len(row)!=1:
            return None
        elif row[0]:
            hits.append(dict(index=index,count=row[0]))
    return hits


def driver_status(job):
    """Fixed local inventory only. Never starts CUA, updates, or permission dialogs."""
    if job.args or job.stopped():
        return reply("not_sent",error="status_takes_no_options" if job.args else "cancelled")
    try:
        # Trust the same status code as the updater. Strip messages (paths,
        # compiler diagnostics) and never transmit arbitrary state records.
        base = Path.home()
        timeout = min(4.0,job.deadline-time.monotonic())
        if timeout <= 0:
            return reply("not_sent",error="expired")
        raw = subprocess.run([str(base/"bin/cua-driver-autoupdate"),"status","--json"],
                             stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout, check=True)
        status = json.loads(raw.stdout)
        if status["schema_version"] != 1:
            raise ValueError()
        def version(info):
            if info is None:
                return None
            if (not re.fullmatch(r"[0-9]{1,6}(?:[.][0-9]{1,6}){2}",info["version"])
                    or type(info["build"]) is not int or info["build"] < 0):
                raise ValueError()
            return info["version"] + (" ("+str(info["build"])+")" if info["build"] else "")
        result={}
        for name in ("godspeed","cua"):
            row=status["products"][name]
            check=row.get("last_check") or {}
            last=check.get("outcome")
            if last is not None and not re.fullmatch("[a-z_]{1,35}",last):
                raise ValueError()
            if row["offer_state"] not in ("waiting","none","invalid","stale"):
                raise ValueError()
            result[name]={"installed":version(row["installed"]),"offer":row["offer_state"],
                          "next":version(row["offer"]) if row["offer_state"]=="waiting" else None,
                          "last_result":last,"last_candidate":version(check.get("candidate")),
                          "recovery_pending":row["recovery_pending"] is True}
        def settings(file):
            try:
                content=json.loads(file.read_bytes())
                return content if isinstance(content,dict) else {}
            except (OSError,ValueError):
                return {}
        cfg=settings(base/".godspeed/settings.json")
        mode=cfg.get("intent_mode","off")
        result["configured_intent_mode"]=mode if mode in ("enabled","shadow","off") else "unknown"
        task=settings(base/".routines/routines/cua-driver-update.json")
        result["update_job_enabled"]=(task.get("enabled") is True
            and (task.get("harness") or {}).get("name")=="command"
            and task.get("prompt","").split()[:1]==[str(base/"bin/cua-driver-autoupdate")]) if task else None
        if job.stopped():
            return reply("not_sent",error="cancelled")
        return reply("verified",**result)
    except (OSError,AttributeError,TypeError,KeyError,ValueError,subprocess.SubprocessError):
        return reply("not_sent",error="driver_status_unavailable")


def handle(job):
    args = job.args
    try:
        steps = validate(args)
    except ValueError as exc:
        return reply("not_sent",error=str(exc))
    mode = args["mode"]
    if mode == "inspect":
        return reply("verified",executed=False,steps=len(steps),input="accessibility")
    if job.stopped():
        return reply("not_sent",error="cancelled")
    body = b""
    if mode == "run":
        argv = ["script","-"]
        body = program(steps,args.get("return_labels",False),args.get("timings",False),args.get("labels"))
    else:
        argv = {"read":["read","--app"],"query":["read","--app"],"status":["check","--json"],"private":["private","on"]}[mode]
    # The installed helper alone owns device selection, takeover and approvals.
    env = {k:v for k,v in os.environ.items() if k in ("HOME","USER","TMPDIR","LANG","PATH","LOGNAME")}
    try:
        child = subprocess.Popen([str(PHONE),*argv], stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                                 stderr=subprocess.DEVNULL,env=env)
    except OSError:
        return reply("not_sent",error="phone_unavailable")
    unknown = "outcome_unknown" if mode in ("run","private") else "not_sent"
    try:
        while not job.stopped():
            try:
                out,_ = child.communicate(input=body,timeout=max(.001,min(.1,job.deadline-time.monotonic())))
                break
            except subprocess.TimeoutExpired:
                body = None
        else:
            return reply(unknown,error="cancelled_or_expired")
        if job.stopped():
            return reply(unknown,error="cancelled_or_expired")
        result = json.loads(out)
        if not isinstance(result,dict):
            raise ValueError()
        if mode=="status" and type(result.get("ready")) is bool:
            return reply("verified",**{k:result.get(k) for k in ("state","ready","paused","capture_off")})
        if child.returncode or result.get("ok") is not True or result.get("outcome") in ("unknown","pending"):
            err = result.get("reason") or result.get("error") or {}
            code = err.get("code") if isinstance(err,dict) else None
            state = "not_sent" if result.get("outcome")=="not_sent" and not result.get("inputs_sent") else unknown
            return reply(state,error=code if isinstance(code,str) and code.isidentifier() else "check_phone",
                         inputs_sent=result.get("inputs_sent"),read_before_retry=state=="outcome_unknown")
        outputs = result.get("outputs",{})
        if mode == "private" and outputs.get("capture_off") is True and outputs.get("media_idle") is True:
            return reply("verified",capture_off=True,media_idle=True)
        if mode == "query" and isinstance(result.get("elements"),list):
            if result.get("warning") or not result["elements"] or not result.get("apps"):
                return reply("not_sent",error="screen_incomplete")
            return reply("verified",hits=query_labels(args["labels"],result["elements"]),requested=len(args["labels"]),
                         scope="observed_labels_only",elapsed_ms=result.get("elapsed_ms"))
        if mode == "read" and isinstance(result.get("elements"),list):
            rows = [e["label"][:90] for e in result["elements"] if isinstance(e.get("label"),str)]
            return reply("verified",labels=rows[:48],truncated=len(rows)>48)
        if (mode=="run" and type(outputs.get("completed")) is int and outputs.get("completed")==len(steps)
                and result.get("inputs_sent")==sum("wait" not in step for step in steps)
                and outputs.get("checked") is True
                and result.get("outcome")=="done"):
            extra = {}
            if args.get("labels"):
                count = len(args["labels"])
                hits = final_hits(outputs.get("matches"),count)
                # A missing optional observation never turns delivered input into a retry.
                if hits is None:
                    extra.update(query_status="incomplete",requested=count)
                else:
                    extra.update(query_status="observed",hits=hits,requested=count,scope="observed_labels_only")
            counters = result.get("ax_counts")
            names = ("fresh_trees","confirmed_attribute_checks","attribute_fallbacks","reused_foreground")
            if isinstance(counters,dict) and all(type(counters.get(k)) is int and 0<=counters[k]<=100000 for k in names):
                extra["ax_counts"] = {k:counters[k] for k in names}
            if args.get("return_labels"):
                extra = {k:outputs[k] for k in ("labels","truncated")}
            if args.get("timings"):
                times=outputs.get("step_ms")
                if isinstance(times,list) and len(times)==len(steps) and all(type(t) is int and t>=0 for t in times):
                    extra["step_ms"]=times
            return reply("verified",completed=len(steps),inputs_sent=result.get("inputs_sent"),
                         elapsed_ms=result.get("elapsed_ms"),**extra)
    except (ValueError,OSError,KeyError,AttributeError,TypeError):
        pass
    finally:
        if child.poll() is None:
            child.kill()
            child.wait()
    return reply(unknown,error="incomplete_receipt")
