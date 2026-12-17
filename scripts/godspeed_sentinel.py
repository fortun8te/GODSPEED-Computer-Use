#!/usr/bin/env python3
"""Grade a GodspeedSentinel event log: did background work disturb the person at the Mac?

Usage: python3 scripts/godspeed_sentinel.py analyze EVENTS.jsonl [--marks MARKS.jsonl] [--pointer-px 1.0]

Exit 0 only when the gate passed, 1 when it failed, 2 when a log could not be read.
The event contract is described in docs/background-sentinel.md.
"""
import argparse
import json
import math
import os
import stat
import sys

MAX_LINE_BYTES = 64 * 1024
MAX_FILE_BYTES = 16 * 1024 * 1024

COUNTS = ("focus_steals", "foreign_front", "window_raises", "misplaced_keys", "missed_keys",
          "clipboard_writes")
PLAIN_EVENTS = ("resign_active", "become_active", "resign_key", "become_key", "raise")


def _number(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return False
    try:
        return math.isfinite(value)
    except OverflowError:
        return False


def _count(value):
    return isinstance(value, int) and not isinstance(value, bool) and value >= 0


def _valid_event(item):
    if not isinstance(item, dict) or not _number(item.get("t")) or item["t"] < 0:
        return False
    kind = item.get("e")
    if kind in PLAIN_EVENTS:
        return True
    if kind == "start":
        return (_number(item.get("wall")) and _count(item.get("pid"))
                and _count(item.get("interval_ms")))
    if kind == "key":
        own = item.get("own")
        return own is False or (own is True and _count(item.get("seq")))
    if kind == "missed":
        return _count(item.get("seq"))
    if kind == "front":
        return isinstance(item.get("own"), bool)
    if kind == "pointer":
        return _number(item.get("dx")) and _number(item.get("dy"))
    if kind == "clipboard":
        return _count(item.get("count"))
    if kind == "stop":
        return _count(item.get("keys_sent")) and _count(item.get("keys_received"))
    return False


def _disturbance(events, pointer_px):
    result = dict.fromkeys(COUNTS, 0)
    pointer = 0.0
    for item in events:
        kind = item["e"]
        if kind in ("resign_active", "resign_key"):
            result["focus_steals"] += 1
        elif kind == "front" and not item["own"]:
            result["foreign_front"] += 1
        elif kind == "raise":
            result["window_raises"] += 1
        elif kind == "key" and not item["own"]:
            result["misplaced_keys"] += 1
        elif kind == "missed":
            result["missed_keys"] += 1
        elif kind == "clipboard":
            result["clipboard_writes"] += 1
        elif kind == "pointer":
            pointer = max(pointer, math.hypot(item["dx"], item["dy"]))
    result["pointer_max_px"] = round(pointer, 2)
    result["pointer_drift"] = result["pointer_max_px"] > pointer_px
    return result


def _read_marks(marks):
    """Return (jobs, cancellation durations in ms, malformed count)."""
    jobs, sent, done, malformed = {}, {}, set(), 0
    durations = []
    for mark in marks:
        if not (isinstance(mark, dict) and _number(mark.get("wall"))
                and isinstance(mark.get("id"), str) and mark["id"]):
            malformed += 1
            continue
        kind, ident, wall = mark.get("mark"), mark["id"], mark["wall"]
        if kind == "job_start" and ident not in jobs:
            jobs[ident] = {"start": wall, "end": None, "ok": False}
        elif (kind == "job_end" and ident in jobs and jobs[ident]["end"] is None
              and isinstance(mark.get("ok"), bool) and wall >= jobs[ident]["start"]):
            jobs[ident].update(end=wall, ok=mark["ok"])
        elif kind == "cancel_sent" and ident not in sent and ident not in done:
            sent[ident] = wall
        elif kind == "cancel_done" and ident in sent and wall >= sent[ident]:
            durations.append((wall - sent.pop(ident)) * 1000.0)
            done.add(ident)
        else:
            malformed += 1
    # A cancel that was never confirmed must not vanish from the report.
    malformed += len(sent)
    return jobs, durations, malformed


def _cancellation(durations):
    ordered = sorted(durations)
    n = len(ordered)
    if not n:
        return {"n": 0, "median": None, "p95": None, "max": None}
    middle = n // 2
    median = ordered[middle] if n % 2 else (ordered[middle - 1] + ordered[middle]) / 2
    p95 = ordered[math.ceil(95 * n / 100) - 1]
    return {"n": n, "median": round(median, 1), "p95": round(p95, 1), "max": round(ordered[-1], 1)}


def analyze(events, marks=(), *, pointer_px=1.0):
    """Grade parsed sentinel events and runner marks. Reads nothing and writes nothing."""
    valid, malformed = [], 0
    start = stop = None
    last_t = None
    for item in events:
        if not _valid_event(item):
            malformed += 1
            continue
        kind = item["e"]
        # Disordered or misplaced events are counted as malformed, but a disturbance
        # they describe is still reported.
        bad = last_t is not None and item["t"] < last_t
        last_t = item["t"] if last_t is None else max(last_t, item["t"])
        if kind == "start":
            if start is None and not valid:
                start = item
            else:
                bad = True
        elif start is None or stop is not None:
            bad = True
        if kind == "stop":
            if stop is None and start is not None:
                stop = item
            else:
                bad = True
        malformed += bad
        valid.append(item)

    jobs, durations, bad_marks = _read_marks(marks)
    malformed += bad_marks

    disturbance = _disturbance(valid, pointer_px)
    keys_sent = stop["keys_sent"] if stop else 0
    keys_received = stop["keys_received"] if stop else 0
    # Totals that disagree mean keys were lost even if no "missed" line was written.
    disturbance["missed_keys"] = max(disturbance["missed_keys"], keys_sent - keys_received)

    during, unobserved = [], 0
    if start is not None:
        def wall(item):
            return start["wall"] + (item["t"] - start["t"])

        windows = [(job["start"], math.inf if job["end"] is None else job["end"])
                   for job in jobs.values()]
        during = [item for item in valid
                  if any(begin <= wall(item) <= end for begin, end in windows)]
    for job in jobs.values():
        if (start is None or stop is None or job["end"] is None
                or job["start"] < start["wall"]
                or job["end"] > start["wall"] + (stop["t"] - start["t"])):
            unobserved += 1

    complete = start is not None and stop is not None and keys_sent > 0
    duration = (max(0.0, (stop["t"] if stop else last_t) - start["t"]) if start else 0.0)
    passed_jobs = sum(1 for job in jobs.values() if job["ok"])
    report = {
        "disturbance": disturbance,
        "sentinel": {"keys_sent": keys_sent, "keys_received": keys_received,
                     "duration_s": round(duration, 3), "complete": complete},
        "jobs": {"total": len(jobs), "passed": passed_jobs, "failed": len(jobs) - passed_jobs,
                 "unobserved": unobserved, "during_jobs": _disturbance(during, pointer_px)},
        "cancellation_ms": _cancellation(durations),
        "malformed": malformed,
    }
    report["passed"] = bool(
        complete and not malformed and not disturbance["pointer_drift"]
        and not any(disturbance[name] for name in COUNTS)
        and jobs and passed_jobs == len(jobs) and not unobserved
    )
    return report


def _reject_constant(name):
    raise ValueError("Not a JSON number: " + name)


def load(path):
    """Read a JSONL file. Return (objects, malformed_count).

    Raises ValueError for a symlink, a non-file or a file over 16 MiB, and OSError
    when the file cannot be opened.
    """
    path = os.fspath(path)
    if os.path.islink(path):
        raise ValueError("Refusing a symlink: " + path)
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb") as source:
        if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
            raise ValueError("Not a regular file: " + path)
        data = source.read(MAX_FILE_BYTES + 1)
    if len(data) > MAX_FILE_BYTES:
        raise ValueError("Log is larger than 16 MiB: " + path)
    objects, malformed = [], 0
    for line in data.split(b"\n"):
        if not line.strip():
            continue
        if len(line) > MAX_LINE_BYTES:
            malformed += 1
            continue
        try:
            item = json.loads(line.decode("utf-8"), parse_constant=_reject_constant)
        except (ValueError, RecursionError):
            malformed += 1
            continue
        if isinstance(item, dict):
            objects.append(item)
        else:
            malformed += 1
    return objects, malformed


def gate(events_path, marks_path=None, *, pointer_px=1.0):
    """Load both logs and grade them, including lines that could not be parsed."""
    events, bad_events = load(events_path)
    marks, bad_marks = load(marks_path) if marks_path else ([], 0)
    report = analyze(events, marks, pointer_px=pointer_px)
    report["malformed"] += bad_events + bad_marks
    if report["malformed"]:
        report["passed"] = False
    return report


def _pointer_limit(text):
    value = float(text)
    if not math.isfinite(value) or value < 0:
        raise argparse.ArgumentTypeError("must be a finite number, 0 or more")
    return value


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    command = commands.add_parser("analyze", help="Grade one sentinel run")
    command.add_argument("events")
    command.add_argument("--marks")
    command.add_argument("--pointer-px", type=_pointer_limit, default=1.0)
    options = parser.parse_args(argv)
    try:
        report = gate(options.events, options.marks, pointer_px=options.pointer_px)
    except (OSError, ValueError) as error:
        print("Cannot read the log: {}".format(error), file=sys.stderr)
        return 2
    print(json.dumps(report, indent=2))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
