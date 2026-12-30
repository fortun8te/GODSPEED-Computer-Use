#!/usr/bin/env python3
"""Count demand in existing, local Skydive snapshots. No export of task text or action labels."""
import argparse
from collections import Counter
from contextlib import closing
import datetime
import json
import importlib.util
import math
import os
from pathlib import Path
import re
import sqlite3
import stat
import sys
import tempfile

ARCHIVE = Path.home() / "Library/Application Support/PC/skydive-history"
SNAPSHOT = re.compile(r"skydive-(\d{4}-\d\d-\d\d)-(\d{4}(?:\d\d)?)\.sqlite3")
SOURCES = ("typed", "spoken_summary", "unknown")
# These are demand buckets only. No executable routes or labels ever come from the archive.
FAMILIES = {
    "lookup": "find search show check read look locate view inspect review list count compare identify verify"
              " zoek vind toon laat controleer lees bekijk kijk vergelijk tel",
    "navigate": "open go switch navigate return select visit ga wissel selecteer bezoek",
    "control": "click press tap klik druk tik",
    "scroll": "scroll scrollen scrol",
    "setting": "turn enable disable set toggle change zet schakel verander wijzig",
    "playback": "play resume pause mute unmute speel hervat pauzeer demp",
    "watch": "watch monitor wait notify track wacht meld volg",
    "draw": "draw sketch illustrate teken schets",
    "stop": "stop cancel annuleer",
    "edit": "type fill write edit add create make copy paste save update schrijf typ maak voeg plak kopieer bewaar",
    "sensitive": "delete send pay buy submit share remove install close quit"
                 " verwijder wis verstuur verzend stuur betaal koop deel installeer sluit",
}
VERBS = {word: family for family, text in FAMILIES.items() for word in text.split()}
PREFIX = re.compile(r"^(?:please |(?:can|could|would) you (?:please )?|(?:kan|kun|wil) je |graag )")
# Prefer an honest 'mixed' bucket to interpreting part of a chained instruction.
MIXED = re.compile(r"\b(?:and|then|or|instead|unless|not|never|except|don't|if|en|of|dan|daarna|niet|nooit|als|behalve)\b|[;\n\r]")
TRIAL = {"lookup": "read", "watch": "read", "navigate": "navigation", "control": "navigation",
         "setting": "switch", "scroll": "scroll", "playback": "media", "draw": "canvas",
         "sensitive": "refuse", "mixed": "refuse", "stop": "cancel"}


def family(request):
    if not isinstance(request, str) or not 0 < len(request) <= 512 or not request.isprintable():
        return "other"
    text = PREFIX.sub("", request.casefold().strip(), count=1)
    if MIXED.search(text):
        return "mixed"
    first = re.match(r"[a-z]+(?=\s|[.!?]?$)", text)
    return VERBS.get(first.group(), "other") if first else "other"


def unique(items):
    row = {}
    for key, value in items:
        if key in row:
            raise ValueError
        row[key] = value
    return row


def pending_journal(path):
    # A reader can leave an empty WAL next to an otherwise complete archive.
    for suffix in ("-wal", "-journal"):
        try:
            info = Path(str(path) + suffix).lstat()
        except FileNotFoundError:
            continue
        if not stat.S_ISREG(info.st_mode) or info.st_size:
            return True
    return False


def rows(path):
    before = path.lstat()
    if (not stat.S_ISREG(before.st_mode) or before.st_uid != os.getuid()
            or before.st_size > 2 * 1024**3 or before.st_size < 100
            or pending_journal(path)):
        raise ValueError
    with closing(sqlite3.connect(path.absolute().as_uri() + "?mode=ro&immutable=1", uri=True)) as db:
        db.execute("PRAGMA trusted_schema=OFF")
        db.execute("PRAGMA query_only=ON")
        names = db.execute("SELECT name FROM sqlite_master WHERE type='table'"
                           " AND name IN ('tasks','reclaiming_tasks')").fetchall()
        if len(names) != 1:
            raise ValueError
        table = names[0][0]
        # No query is made against history_items, files, the screen log or settings.
        for ident, raw in db.execute(f"SELECT id,CASE WHEN length(record)<=65536 THEN record END FROM {table}"):
            if type(ident) is not int or ident <= 0 or not isinstance(raw, (bytes, str)):
                raise ValueError
            task = json.loads(raw, object_pairs_hook=unique)
            if (type(task) is not dict or type(task.get("id")) is not int or task["id"] != ident
                    or type(task.get("created")) not in (int, float) or not math.isfinite(task["created"])
                    or not isinstance(task.get("source"), str) or not isinstance(task.get("request"), str)):
                raise ValueError
            source = task["source"] if task["source"] in SOURCES else "unknown"
            yield (ident, task["created"]), (source, family(task["request"]) if source != "unknown" else "other")
    after = path.lstat()
    if pending_journal(path) or (before.st_ino, before.st_size, before.st_mtime_ns) != (after.st_ino, after.st_size, after.st_mtime_ns):
        raise ValueError


def profile(root=ARCHIVE):
    if root.is_symlink() or not root.is_dir():
        raise ValueError
    copies = []
    for path in root.iterdir():
        match = SNAPSHOT.fullmatch(path.name)
        if match:
            stamp = datetime.datetime.strptime(match[1] + match[2].ljust(6, "0"), "%Y-%m-%d%H%M%S")
            copies.append((stamp, path))
    if not copies:
        raise ValueError
    unique_tasks = {}
    observations = 0
    for _, path in sorted(copies):
        for identity, bucket in rows(path):
            # A task may be revised. Latest saved version wins. No raw text stored in this map.
            unique_tasks[identity] = bucket
            observations += 1
    counts = {source: Counter() for source in SOURCES}
    trials = Counter()
    for source, bucket in unique_tasks.values():
        counts[source][bucket] += 1
        if bucket in TRIAL:
            trials[TRIAL[bucket]] += 1
    return {"version": 1, "snapshots": len(copies), "tasks": len(unique_tasks),
            "duplicate_rows": observations - len(unique_tasks),
            "sources": {key: {"total": sum(counts[key].values()), "families": dict(sorted(counts[key].items()))}
                        for key in SOURCES},
            "trial_order": [key for key, _ in sorted(trials.items(), key=lambda pair: (-pair[1], pair[0]))],
            "purpose": "fixture_priority_only"}


def exercise(report):
    """Select only the order of these first-party synthetic cases, never their input or verdict."""
    import io
    import unittest
    tests = Path(__file__).resolve().parents[1] / "tests"
    matrix = {
        "refuse": ["godspeed_local.FinalCommandTests.test_ambiguous_and_negated_utterances_do_not_dispatch",
                   "ardia_local.LocalBrowserTests.test_reject_unsupported_mixed_or_out_of_bounds_input_before_dispatch"],
        "navigation": ["saved_flows.SavedFlows.test_roundtrip",
                       "godspeed_local.FinalCommandTests.test_bound_request_never_borrows_inference"],
        "read": ["ardia_local.LocalBrowserTests.test_scope_and_option_changes_cannot_hide_evidence",
                 "ardia_local.LocalBrowserTests.test_checked_snapshot_one_trip_and_discard_on_stale_ownership"],
        "media": ["ardia_local.LocalBrowserTests.test_media_noop_and_contradiction"],
        "switch": ["godspeed_local.FinalCommandTests.test_switch_needs_verified_checks_in_both_languages"],
        "scroll": ["godspeed_local.FinalCommandTests.test_bounded_scroll_goals_in_both_languages"],
        "cancel": ["ardia_local.LocalBrowserTests.test_no_remaining_strokes_on_stop_or_stale_target",
                   "godspeed_local.FinalCommandTests.test_text_entry_does_not_execute_by_default"],
        "canvas": ["ardia_local.LocalBrowserTests.test_plan_is_bounded_and_strokes_keep_their_ends",
                   "ardia_local.LocalBrowserTests.test_changed_pixels_are_not_proof_of_a_completed_drawing"],
    }
    modules, rows = {}, []
    for group in sorted(matrix, key=lambda g: report["trial_order"].index(g) if g in report["trial_order"] else len(matrix)):
        suite = unittest.TestSuite()
        for case in matrix[group]:
            name, cls, method = case.split(".")
            if name not in modules:
                spec = importlib.util.spec_from_file_location(name, tests / ("test_" + name + ".py"))
                modules[name] = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(modules[name])
            suite.addTest(getattr(modules[name], cls)(method))
        result = unittest.TextTestRunner(stream=io.StringIO(),verbosity=0).run(suite)
        rows.append({"family":group, "checks":result.testsRun,
                     "ok":result.wasSuccessful() and not result.skipped and result.testsRun == len(matrix[group])})
    return rows


def publish(path, report):
    if path.parent.is_symlink() or path.name in ("", ".", ".."):
        raise ValueError
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, encoding="utf-8") as tmp:
        json.dump(report, tmp, sort_keys=True, indent=2)
        tmp.write("\n")
        tmp.flush()
        os.fsync(tmp.fileno())
        os.link(tmp.name, path)  # atomic, owner-only and never overwrites a previous report


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--archive", type=Path, default=ARCHIVE, help="directory of existing backup copies")
    p.add_argument("--out", type=Path, help="new private report file (default stdout)")
    p.add_argument("--check", action="store_true", help="exercise local fixture contracts in demand order, without a UI")
    args = p.parse_args()
    try:
        result = profile(args.archive)
        if args.check:
            result["fixture_checks"] = exercise(result)
        if args.out:
            publish(args.out, result)
        else:
            print(json.dumps(result, indent=2, sort_keys=True))
        if args.check and not all(row["ok"] for row in result["fixture_checks"]):
            return 2
    except (ValueError, TypeError, OSError, sqlite3.Error, OverflowError, RecursionError):
        # Decoder, path and SQLite errors can contain private bytes.
        print("No report written. Check saved copies, schema and output location.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
