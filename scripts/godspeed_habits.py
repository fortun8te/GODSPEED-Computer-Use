#!/usr/bin/env python3
"""Show how Codex Computer Use reaches things in each app: its shortcuts, the controls it clicks, how often that changed the window.

Reads the records of scripts/godspeed-sky.mjs. Only rows saved while control names were turned on name an app
(docs/observation-capture.md). Calls no model, changes no setting and teaches Godspeed nothing by itself: a person
or an agent reads the result and decides.
"""
import argparse
import collections
import json
from pathlib import Path

from godspeed_tokens import store


def rows(folder):
    for path in sorted(folder.glob("*.jsonl")) if folder.is_dir() else []:
        if path.is_symlink():
            continue
        with path.open(encoding="utf-8", errors="ignore") as log:
            for line in log:
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if isinstance(row, dict):
                    yield path.stem, row


def step(row):
    method = row.get("method")
    if method == "press_key":
        return f"key {row['key']}" if row.get("key") else None
    control = row.get("control")
    if isinstance(control, dict) and control.get("name"):
        return f"{method} {control.get('role')} {control['name']}"
    return method


def habits(items):
    apps = collections.defaultdict(lambda: {"calls": 0, "reads": 0, "read_chars": 0, "failed": 0, "steps": collections.defaultdict(lambda: [0, 0, 0])})
    pending = {}
    for session, row in items:
        name, method = row.get("appName"), row.get("method")
        if not isinstance(name, str) or not isinstance(method, str):
            continue
        app = apps[name]
        app["calls"] += 1
        app["failed"] += row.get("ok") is False
        if method == "get_app_state":
            app["reads"] += 1
            app["read_chars"] += row.get("chars") if isinstance(row.get("chars"), int) else 0
            back = row.get("readback")
            waiting = pending.pop((session, back.get("actionSeq")), None) if isinstance(back, dict) else None
            if waiting:
                waiting[1] += 1
                waiting[2] += back.get("structure") == "changed"
        elif step(row):
            entry = app["steps"][step(row)]
            entry[0] += 1
            pending[session, row.get("seq")] = entry
    return {name: {"calls": app["calls"], "reads": app["reads"], "failed": app["failed"],
                   "tokens_per_read": round(app["read_chars"] / 4 / app["reads"]) if app["reads"] else None,
                   "steps": [{"step": what, "times": n, "looked_after": seen, "window_changed": changed}
                             for what, (n, seen, changed) in sorted(app["steps"].items(), key=lambda x: (-x[1][0], x[0]))[:25]]}
            for name, app in sorted(apps.items(), key=lambda x: -x[1]["calls"])}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--output", type=Path, help="also store it as JSON, readable only by you")
    args = parser.parse_args(argv)
    report = {"schema": 1, "apps": habits(rows(Path.home() / ".godspeed/observations/codex"))}
    if args.output:
        store(args.output.expanduser(), report)
    print(json.dumps(report, indent=1, ensure_ascii=False))


if __name__ == "__main__":
    main()
