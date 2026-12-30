#!/usr/bin/env python3
"""Compare what screen control costs in tokens: Codex Computer Use against Godspeed.

Reads the session logs Codex and Claude Code already keep on this Mac. Prints and stores counts
only: no text, app name, path or session id leaves a log. Calls no model and no network.
Reply tokens are estimated as characters divided by four, the same way for both.
"""
import argparse
import collections
import datetime
import json
import os
from pathlib import Path
import re
import statistics
import tempfile

SKY = re.compile(r"\bsky\s*\.\s*(get_app_state|list_apps|click|drag|paste|perform_secondary_action|press_key|scroll"
                 r"|select_text|set_value|type_text)\s*\(")
GODSPEED = re.compile(r"\bmcp__godspeed__([a-z_]+)\s*\(")
OTHER = re.compile(r"\btools\s*\.\s*(?!mcp__godspeed__|mcp__node_repl__)([A-Za-z_]\w*)\s*\(")
CLAUDE_TOOL = re.compile(r"^mcp__godspeed__([a-z_]+)$")
KEYBOARD = {"press_key", "type_text", "paste"}
POINTER = {"click", "drag", "scroll"}


def reply_size(output):
    """(characters of text, number of pictures) in one tool reply."""
    if isinstance(output, str):
        return len(output), 0
    if isinstance(output, dict):
        output = output.get("content", [output] if "type" in output else [])
        return reply_size(output)
    text = pictures = 0
    for part in output if isinstance(output, list) else []:
        if not isinstance(part, dict):
            continue
        if "image" in str(part.get("type", "")):
            pictures += 1
        elif isinstance(part.get("text"), str):
            text += len(part["text"])
    return text, pictures


def classify(source):
    """(engine, methods) for one Codex code-mode call, or None when the reply mixes tools."""
    sky, godspeed = SKY.findall(source), GODSPEED.findall(source)
    if bool(sky) == bool(godspeed) or OTHER.search(source):
        return None
    return ("codex", sky) if sky else ("godspeed", godspeed)


def rows(lines):
    """Yield one numeric row per screen-control call in a Codex or Claude Code log."""
    waiting = {}
    for line in lines:
        # Most lines are long and irrelevant. Parse only the ones that can matter.
        if not waiting and "sky" not in line and "mcp__godspeed__" not in line:
            continue
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if not isinstance(entry, dict):
            continue
        day = str(entry.get("timestamp", ""))[:10]
        payload = entry.get("payload")
        if isinstance(payload, dict):
            kind, call = payload.get("type"), payload.get("call_id")
            if kind == "custom_tool_call" and isinstance(payload.get("input"), str):
                found = classify(payload["input"])
                if found:
                    waiting[call] = ("codex", day, *found, len(payload["input"]))
            elif kind == "custom_tool_call_output" and call in waiting:
                yield make(waiting.pop(call), payload.get("output"))
            continue
        message = entry.get("message")
        for part in message.get("content", []) if isinstance(message, dict) and isinstance(message.get("content"), list) else []:
            if not isinstance(part, dict):
                continue
            if part.get("type") == "tool_use":
                match = CLAUDE_TOOL.match(str(part.get("name", "")))
                if match:
                    size = len(json.dumps(part.get("input", {}), ensure_ascii=False))
                    waiting[part.get("id")] = ("claude", day, "godspeed", [match.group(1)], size)
            elif part.get("type") == "tool_result" and part.get("tool_use_id") in waiting:
                yield make(waiting.pop(part["tool_use_id"]), part.get("content"))


def make(call, output):
    client, day, engine, methods, sent = call
    text, pictures = reply_size(output)
    return {"client": client, "day": day, "engine": engine, "methods": methods,
            "sent": sent / 4, "reply": text / 4, "pictures": pictures}


def summarize(items):
    groups = collections.defaultdict(list)
    for item in items:
        groups[item["engine"], item["client"]].append(item)
    report = []
    for (engine, client), calls in sorted(groups.items()):
        methods = collections.Counter(m for call in calls for m in call["methods"])
        replies = sorted(call["reply"] for call in calls)
        report.append({
            "engine": engine, "client": client, "calls": len(calls), "steps_written": sum(methods.values()),
            "reply_tokens_median": round(statistics.median(replies)),
            "reply_tokens_p90": round(replies[min(len(replies) - 1, int(len(replies) * .9))]),
            "reply_tokens_total": round(sum(replies)),
            "sent_tokens_median": round(statistics.median(call["sent"] for call in calls)),
            "pictures": sum(call["pictures"] for call in calls),
            "keyboard_steps": sum(methods[m] for m in KEYBOARD),
            "pointer_steps": sum(methods[m] for m in POINTER),
            "methods": dict(methods.most_common()),
        })
    return report


def scan(roots, since):
    floor = datetime.datetime.combine(since, datetime.time()).timestamp()
    for root in roots:
        for path in sorted(root.rglob("*.jsonl")) if root.is_dir() else []:
            try:
                if path.is_symlink() or path.stat().st_mtime < floor:
                    continue
                with path.open(encoding="utf-8", errors="ignore") as log:
                    yield from (row for row in rows(log) if row["day"] >= since.isoformat())
            except OSError:
                continue


def store(path, report):
    path.parent.mkdir(parents=True, exist_ok=True)
    handle, temporary = tempfile.mkstemp(dir=path.parent, prefix=".tokens-")
    try:
        with os.fdopen(handle, "w") as out:
            json.dump(report, out, indent=1)
        os.replace(temporary, path)
    except BaseException:
        os.unlink(temporary)
        raise


def main(argv=None):
    home = Path.home()
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--days", type=int, default=30)
    parser.add_argument("--output", type=Path, help="also store the counts as JSON, readable only by you")
    args = parser.parse_args(argv)
    if not 1 <= args.days <= 366:
        parser.error("--days must be between 1 and 366")
    since = datetime.date.today() - datetime.timedelta(days=args.days)
    found = scan([home / ".codex/sessions", home / ".codex/archived_sessions", home / ".claude/projects"], since)
    report = {"schema": 1, "since": since.isoformat(), "estimate": "characters / 4", "groups": summarize(found)}
    if args.output:
        store(args.output.expanduser(), report)
    print(json.dumps(report, indent=1))


if __name__ == "__main__":
    main()
