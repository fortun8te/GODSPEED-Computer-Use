"""Notice when an agent driving Godspeed is stuck, from how it behaves (25 Nov 2026).

The idea behind libraries.dev's mood recognition (reading frustration from pointer, press and scroll behaviour),
applied to the agent itself: repeated presses that change nothing, retrying a failed call, scrolling back and
forth, looking around without acting, pressing disabled controls. Own rules; their licensed model is not used.

The proxy calls `observe(tool, arguments, result)` after each tool call and appends the returned note (or nothing)
to the result. Each kind of note appears once until the agent changes something. No screen text is stored: only
hashes. Off: GODSPEED_STUCK=0. Notes are counted in ~/.godspeed/stuck.jsonl (time, kind, tool).
"""
import hashlib
import json
import os
import re
import time
from collections import deque

ACTIONS = {"click", "drag", "press_key", "press_menu", "set_value", "type_text", "perform_secondary_action",
           "select_text", "gesture", "hover", "scroll_into_view"}
LOOKS = {"get_app_state", "query", "list_apps"}
NOTES = {
    "repeat": "the same action has run 3 times without the screen changing. Do not press it again. Read the state "
              "fresh, pick a different control or route (menu, keyboard shortcut), or report the blocker.",
    "retry": "this exact call already failed. Change the arguments or the approach instead of retrying it.",
    "pingpong": "scrolling has gone back and forth. Use query or find for the control by name instead of scrolling.",
    "looking": "the state has been read many times with no action. Decide the next action, or say what is missing.",
    "disabled": "that control is disabled. Find what enables it (a required field, a selection) before pressing.",
}


def _digest(value):
    return hashlib.sha256(value.encode("utf-8", "replace")).hexdigest()[:16]


def _screen(result):
    """A fingerprint of what the tool saw, ignoring numbers that tick on their own (clocks, counters)."""
    text = " ".join(item.get("text", "") for item in (result or {}).get("content", []) if item.get("type") == "text")
    return _digest(re.sub(r"\d+", "#", text)), text


def _shows_screen(text):
    """An action pinned to a window answers "ok" without reading the app back, so equal replies prove nothing."""
    return re.fullmatch(r"ok\b[^\n]*", text.strip()) is None


class StuckDetector:
    def __init__(self, enabled=None, log=os.path.expanduser("~/.godspeed/stuck.jsonl")):
        self.enabled = os.environ.get("GODSPEED_STUCK", "1").lower() not in ("0", "off", "false", "no") \
            if enabled is None else enabled
        self.log = log
        self.history = deque(maxlen=12)
        self.told = set()

    def observe(self, tool, arguments, result, failed=False):
        if not self.enabled or not tool:
            return None
        try:
            return self._observe(tool, arguments if isinstance(arguments, dict) else {}, result or {}, failed)
        except Exception:  # observing must never break a tool result
            return None

    def _observe(self, tool, arguments, result, failed):
        screen, text = _screen(result)
        key = _digest(tool + json.dumps(arguments, sort_keys=True, default=str))
        failed = failed or bool(result.get("isError")) or bool(re.search(r"(?m)^.*: FAILED:", text))
        row = {"tool": tool, "key": key, "screen": screen, "failed": failed,
               "app": arguments.get("app"), "direction": arguments.get("direction")}
        previous = list(self.history)
        self.history.append(row)
        kind = None
        same = [r for r in previous if r["key"] == key]
        if failed and any(r["failed"] for r in same[-3:]):
            kind = "retry"
        elif failed and re.search(r"\bdisabled\b|not enabled", text, re.I) and tool in ACTIONS:
            kind = "disabled"
        elif (tool in ACTIONS and _shows_screen(text) and len(same) >= 2
              and all(r["screen"] == screen for r in same[-2:])):
            kind = "repeat"
        elif tool == "scroll":
            moves = [r["direction"] for r in list(self.history)[-5:] if r["tool"] == "scroll" and r["direction"]]
            if sum(1 for a, b in zip(moves, moves[1:]) if {a, b} in ({"up", "down"}, {"left", "right"})) >= 2:
                kind = "pingpong"
        elif tool in LOOKS:
            tail = list(self.history)[-6:]
            if len(tail) == 6 and all(r["tool"] in LOOKS for r in tail) and len({r["screen"] for r in tail}) <= 2:
                kind = "looking"
        # Progress (a successful action that changed the screen) lets every note be given again.
        if tool in ACTIONS and not failed and previous and screen != previous[-1]["screen"] and not same:
            self.told.clear()
        if kind is None or kind in self.told:
            return None
        self.told.add(kind)
        self._record(kind, tool)
        return "Stuck check: " + NOTES[kind]

    def _record(self, kind, tool):
        try:
            os.makedirs(os.path.dirname(self.log), mode=0o700, exist_ok=True)
            with open(self.log, "a") as f:
                f.write(json.dumps({"timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                                    "kind": kind, "tool": tool}) + "\n")
        except OSError:
            pass
