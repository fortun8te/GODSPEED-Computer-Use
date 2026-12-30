#!/usr/bin/env python3
"""What agents already learned about an app, handed over on the first call to that app (22 Dec 2026).

One small file per app in ~/.godspeed/apps/. First line: `apps: name, bundle.id, ...`. The rest is short advice:
where controls are, what does not work in the background, which command skips the UI. The proxy appends it once per
connection, so a chat pays for it once. Written by hand: no window text, typed values or personal data.
Off: GODSPEED_APP_NOTES=0.

  godspeed_appnotes.py check   every file parses, is short enough and claims its names alone
  godspeed_appnotes.py show APP
  godspeed_appnotes.py gaps [DAYS]   failures that keep returning, per app, and whether that app has notes
"""
import collections
import json
import os
import re
import sys
import time
from pathlib import Path

DIRECTORY = Path.home() / ".godspeed/apps"
LIMIT = 1400
_PRIVATE = re.compile(r"(?i)\b(?:api[ _-]?key|access[ _-]?token|refresh[ _-]?token|private[ _-]?key|"
                      r"client[ _-]?secret|bearer)\b|\b(?:password|passcode|wachtwoord)\s*(?:[:=]|\bis\b)|"
                      r"\b(?:sk-|gh[pousr]_|github_pat_|xox[baprs]-)[a-z0-9_-]{8,}|[\w.+-]+@[\w.-]+\.[a-z]{2,}")


def _name(value):
    return value.strip().strip("\u200e\u200f").strip().lower() if isinstance(value, str) else ""


def parse(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 8192:
        raise ValueError("unsafe note")
    first, _, body = path.read_text(encoding="utf-8").partition("\n")
    if not first.startswith("apps:"):
        raise ValueError("first line must be 'apps: name, bundle.id'")
    names = [_name(part) for part in first[5:].split(",") if _name(part)]
    if not names or not body.strip():
        raise ValueError("names or notes are missing")
    if _PRIVATE.search(body) or _PRIVATE.search(first):
        raise ValueError("private content or unsafe note")
    if len(body.strip()) > LIMIT:
        raise ValueError(f"notes are over {LIMIT} characters")
    return names, body.strip()


def find(app, directory=DIRECTORY):
    """(file name, notes) for an app name or bundle ID. A broken file is skipped, never raised."""
    wanted = _name(app)
    if not wanted:
        return None
    for path in sorted(Path(directory).glob("*.md")):
        try:
            names, body = parse(path)
        except (OSError, ValueError):
            continue
        if wanted in names:
            return path.stem, body
    return None


class AppNotes:
    def __init__(self, directory=DIRECTORY, enabled=None):
        self.directory = directory
        self.enabled = os.environ.get("GODSPEED_APP_NOTES", "1").lower() not in ("0", "off", "false", "no") \
            if enabled is None else enabled
        self.told = set()

    def first(self, app):
        if not self.enabled:
            return None
        try:
            hit = find(app, self.directory)
        except Exception:  # advice must never break a tool result
            return None
        if not hit or hit[0] in self.told or _PRIVATE.search(hit[1]):
            return None
        self.told.add(hit[0])
        return (f"[Godspeed notes for {hit[0]}, learned in earlier runs, shown once. "
                f"The current window wins if they differ.]\n{hit[1]}")


def gaps(days, root=Path.home() / ".godspeed/trajectories"):
    cutoff = time.time() - days * 86400
    seen = collections.Counter()
    for path in root.glob("*.jsonl"):
        if path.stat().st_mtime < cutoff:
            continue
        for line in path.open(errors="ignore"):
            try:
                row = json.loads(line)
                stamp = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(cutoff))
                app = row["failure_detail"]["arguments"]["app"]
                if row["timestamp"] >= stamp and "Fixture" not in app:
                    seen[(_name(app), row.get("tool"), row.get("failure_code"))] += 1
            except (ValueError, KeyError, TypeError):
                continue
    return [(n, *key, find(key[0]) is not None) for key, n in seen.most_common() if n >= 3]


def main(argv):
    command = argv[0] if argv else "check"
    if command == "show" and len(argv) == 2:
        hit = find(argv[1])
        print(hit[1] if hit else "No notes for that app.")
        return 0 if hit else 1
    if command == "gaps":
        for n, app, tool, code, noted in gaps(float(argv[1]) if len(argv) > 1 else 7):
            print(f"{n:3} {app} {tool} {code or 'unmet check'} {'has notes' if noted else 'NO NOTES'}")
        return 0
    if command != "check":
        print(__doc__)
        return 2
    owner, bad = {}, 0
    for path in sorted(DIRECTORY.glob("*.md")):
        try:
            names, body = parse(path)
            taken = [n for n in names if owner.setdefault(n, path.stem) != path.stem]
            if taken:
                raise ValueError("name already used: " + ", ".join(taken))
            print(f"ok   {path.stem} ({len(body)} characters)")
        except (OSError, ValueError) as error:
            bad += 1
            print(f"BAD  {path.stem}: {error}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
