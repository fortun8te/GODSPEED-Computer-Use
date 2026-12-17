"""Rebuild a local, content-free evidence index. Never export or train from raw logs.

Contract:
- Only allowlisted categorical fields and hashed ids are copied; raw record
  values (app names, goals, arguments, page text) never enter the index.
- A missing source folder is an empty source (fresh install), recorded as
  missing. Symlinks, non-directories and unreadable inputs fail closed.
- Malformed lines (bad JSON, non-objects, duplicate keys, non-standard
  constants, invalid UTF-8, oversize lines) are quarantined and counted per
  source instead of poisoning every later rebuild. Blank lines count skipped.
- The previous index is replaced atomically only after SQLite integrity
  checks pass and the replacement is not empty where the previous index had
  records. An unreadable previous index self-heals only when the new build
  has records; an empty replacement never overwrites anything.
- Evidence labels require the full validated-receipt conjunction (schema 1,
  acknowledged, check requested, verified delivery, receipt verification).
  A returned call, acknowledgement or delivery flag alone is never a label.
"""
import hashlib
import json
import math
import os
import re
from pathlib import Path
import sqlite3
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from godspeed_observation_capture import (TOOLS, ROLES, STAGE_KEYS, TIMEOUT_ORIGINS, HANDOFF_CATEGORIES,
                                          handoff_counts, stage_values, closed_label)

SOURCES = {"proxy": "observations", "sky": "observations/codex", "driver": "trajectories", "learning": "learning"}
EVENTS = {"step", "episode", "choose", "decide", "choice_outcome", "locate", "tool_call", "session_start", "session_end"}
ACTIONS = TOOLS | {"paste", "list_apps", "clipboard", "local_decision", "hover", "gesture", "parallel_batches"}
DELIVERY = {"verified", "acknowledged", "outcome_unknown", "not_sent"}
SCHEMA_VERSION = 2
# Additive tables only: readers must still accept an index without them.
SCHEMA_MINOR = 1
MAX_LINE_BYTES = 1024 * 1024
MIN_EPISODE_CHARS = 8
MAX_EPISODE_CHARS = 128
MAX_DURATION_MS = 86_400_000
_NAVIGATION_KEY = re.compile(r"[0-9a-f]{16,64}")
_UNREADABLE = object()


def category(value, allowed, default="unknown"):
    return value if isinstance(value, str) and value in allowed else default


def digest(*parts):
    return hashlib.sha256(json.dumps(parts).encode()).hexdigest()[:32]


def _pick_category(record, keys, allowed, default="unknown"):
    for key in keys:
        value = record.get(key)
        if isinstance(value, str) and value in allowed:
            return value
    return default


def _pick_duration_ms(record):
    for key in ("duration_ms", "ms", "latency_ms"):
        value = record.get(key)
        if type(value) is int:
            if 0 <= value <= MAX_DURATION_MS:
                return value
        elif type(value) is float:
            if math.isfinite(value) and 0 <= value <= MAX_DURATION_MS:
                return round(value)
    return None


def _pick_sequence(record):
    for key in ("sequence", "seq"):
        value = record.get(key)
        if type(value) is int and 0 < value < 2**31:
            return value
    return None


def normalize(source, stem, n, r):
    if not isinstance(r, dict):
        raise ValueError("invalid row")
    tool = category(r.get("method" if source == "sky" else "tool"), ACTIONS, "other")
    kind = _pick_category(r, ("event", "kind"), EVENTS) if source in ("driver", "learning") else "observation"
    session = digest(source, stem)
    episode = r.get("episode_id")
    if (source == "learning" and isinstance(episode, str)
            and MIN_EPISODE_CHARS <= len(episode) <= MAX_EPISODE_CHARS and episode.isprintable()):
        group = digest(source, episode)
    else:
        group = session
    status = category(r.get("response"), {"acknowledged", "error"})
    if source == "sky" and type(r.get("ok")) is bool:
        status = "returned" if r["ok"] else "error"
    if source == "driver" and type(r.get("is_error")) is bool:
        status = "error" if r["is_error"] else "returned"
    delivery = _pick_category(r, ("delivery", "delivery_state"), DELIVERY)
    evidence = "unreviewed"
    schema = r.get("schema")
    if (source == "proxy" and r.get("route") == "native" and status == "acknowledged" and tool in ("batch", "handoff")
            and r.get("check_requested") is True and type(schema) is int and schema == 1):
        if delivery == "verified" and r.get("task_verification") == "receipt_verified":
            evidence = "receipt_verified"
        elif tool == "handoff" and delivery == "not_sent" and r.get("task_verification") == "already_satisfied":
            evidence = "already_satisfied"
    return (source, session, n, group, _pick_sequence(r), kind, tool,
            category(r.get("role"), ROLES),
            _pick_category(r, ("route",), {"native", "mixed", "ardia"}),
            _pick_duration_ms(r), status, delivery, evidence)


def _index_outcomes(db, source, file_id, line, tool, record):
    stages = stage_values(record.get("stages"))
    if source == "driver" and "queue_ms" not in stages:
        # The driver already timed admission, which is its queue wait.
        stages.update(stage_values({"queue_ms": record.get("admission_ms")}))
    origin = closed_label(record.get("timeout_origin"), TIMEOUT_ORIGINS)
    if stages or origin:
        db.execute("INSERT INTO stages VALUES (?,?,?,?,?,?,?,?,?)",
                   (source, file_id, line, *(stages.get(key) for key in STAGE_KEYS), origin))
    outcome = closed_label(record.get("handoff_category"), HANDOFF_CATEGORIES)
    if tool == "handoff" and outcome:
        db.execute("INSERT INTO handoff_outcomes VALUES (?,?,?,?)", (source, file_id, line, outcome))


def _parse_line(line):
    def object_without_duplicates(pairs):
        record = {}
        for key, value in pairs:
            if key in record:
                raise ValueError("duplicate key")
            record[key] = value
        return record

    def reject_constant(name):
        raise ValueError("non-standard JSON constant")

    return json.loads(line.decode("utf-8"), object_pairs_hook=object_without_duplicates,
                      parse_constant=reject_constant)


def _bounded_lines(stream, limit):
    """Yield logical lines up to limit bytes; yield None once per oversize line."""
    while True:
        chunk = stream.readline(limit + 2)
        if not chunk:
            return
        if len(chunk) <= limit + 1:
            yield chunk
            continue
        if not chunk.endswith(b"\n"):
            while True:
                rest = stream.readline(limit + 2)
                if not rest or rest.endswith(b"\n"):
                    break
        yield None


def _read_previous(dest):
    if not dest.exists():
        return {}
    try:
        db = sqlite3.connect(dest.absolute().as_uri() + "?mode=ro", uri=True)
        try:
            rows = db.execute("SELECT name, records FROM sources").fetchall()
        finally:
            db.close()
    except sqlite3.Error:
        return _UNREADABLE
    previous = {}
    for name, records in rows:
        if not isinstance(name, str) or type(records) is not int:
            return _UNREADABLE
        previous[name] = records
    return previous


def _check_replacement(previous, stats):
    if previous is _UNREADABLE:
        if sum(item["records"] for item in stats.values()) == 0:
            raise ValueError("previous index unreadable and replacement is empty")
        return
    for name, records in previous.items():
        if records > 0 and stats.get(name, {}).get("records", 0) == 0:
            label = name if name in SOURCES else "unknown source"
            raise ValueError("unexpected empty source " + label)


def _fsync_file(path):
    fd = os.open(path, os.O_RDWR | getattr(os, "O_NOFOLLOW", 0))
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _fsync_dir(path):
    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError:
        return
    try:
        os.fsync(fd)
    except OSError:
        pass
    finally:
        os.close(fd)


def build(root):
    root = Path(root)
    if root.is_symlink():
        raise ValueError("refusing symlink directory")
    if root.exists() and not root.is_dir():
        raise ValueError("root is not a directory")
    out = root / "dataset"
    if out.is_symlink():
        raise ValueError("refusing symlink directory")
    if out.exists() and not out.is_dir():
        raise ValueError("dataset path is not a directory")
    out.mkdir(mode=0o700, parents=True, exist_ok=True)
    out.chmod(0o700)
    dest = out / "evidence.sqlite"
    if dest.is_symlink() or (dest.exists() and not dest.is_file()):
        raise ValueError("unsafe evidence destination")
    def require_quiet_index():
        for suffix in ("-wal", "-shm", "-journal"):
            if os.path.lexists(str(dest) + suffix):
                raise ValueError("evidence index has a pending SQLite sidecar")
    require_quiet_index()
    previous = _read_previous(dest)
    stats = {}
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        path = Path(tmp) / "evidence.sqlite"
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
        os.close(fd)
        db = sqlite3.connect(path)
        try:
            db.execute("PRAGMA journal_mode=DELETE")
            db.execute("""CREATE TABLE observations(source TEXT, file_id TEXT, line INTEGER,
              group_id TEXT, sequence INTEGER, kind TEXT, tool TEXT, role TEXT, route TEXT, ms INTEGER,
              response TEXT, delivery TEXT, evidence TEXT, PRIMARY KEY(source,file_id,line)) WITHOUT ROWID""")
            db.execute("CREATE TABLE sources(name TEXT PRIMARY KEY, files INTEGER, records INTEGER,"
                       " latest_mtime INTEGER, skipped INTEGER, missing INTEGER)")
            db.execute("CREATE TABLE navigation(file_id TEXT,line INTEGER,pattern TEXT,verified INTEGER,ms INTEGER,sequence INTEGER)")
            db.execute("CREATE TABLE handoff_counts(file_id TEXT,line INTEGER,rules INTEGER,model INTEGER,"
                       "chooser INTEGER,recipe INTEGER,PRIMARY KEY(file_id,line)) WITHOUT ROWID")
            db.execute("CREATE TABLE stages(source TEXT,file_id TEXT,line INTEGER,"
                       + "".join(key + " INTEGER," for key in STAGE_KEYS)
                       + "timeout_origin TEXT,PRIMARY KEY(source,file_id,line)) WITHOUT ROWID")
            db.execute("CREATE TABLE handoff_outcomes(source TEXT,file_id TEXT,line INTEGER,category TEXT,"
                       "PRIMARY KEY(source,file_id,line)) WITHOUT ROWID")
            db.execute("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID")
            for source, sub in SOURCES.items():
                folder = root / sub
                if folder.is_symlink():
                    raise ValueError("unsafe source " + source)
                if not folder.exists():
                    stats[source] = dict(files=0, records=0, skipped=0, missing=1, latest_mtime=0)
                    db.execute("INSERT INTO sources VALUES (?,?,?,?,?,?)", (source, 0, 0, 0, 0, 1))
                    continue
                if not folder.is_dir():
                    raise ValueError("unsafe source " + source)
                latest = count = files = skipped = 0
                for file in sorted(folder.glob("*.jsonl")):
                    if file.is_symlink() or not file.is_file():
                        raise ValueError("unsafe input in " + source)
                    files += 1
                    with os.fdopen(os.open(file, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)), "rb") as stream:
                        latest = max(latest, int(os.fstat(stream.fileno()).st_mtime))
                        for n, raw in enumerate(_bounded_lines(stream, MAX_LINE_BYTES), 1):
                            if raw is None:
                                skipped += 1
                                continue
                            line = raw[:-1] if raw.endswith(b"\n") else raw
                            if len(line) > MAX_LINE_BYTES or not line.strip():
                                skipped += 1
                                continue
                            try:
                                record = _parse_line(line)
                                row = normalize(source, file.stem, n, record)
                            except (ValueError, TypeError, OverflowError, RecursionError):
                                skipped += 1
                                continue
                            db.execute("INSERT INTO observations VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)", row)
                            if source in ("proxy", "driver"):
                                _index_outcomes(db, source, row[1], n, row[6], record)
                            if source == "proxy" and row[6] == "handoff" and row[8] == "native":
                                counts = handoff_counts(record.get("handoff_counts"))
                                if counts is not None:
                                    db.execute("INSERT INTO handoff_counts VALUES (?,?,?,?,?,?)",
                                               (row[1], n, counts["rules"], counts["model"], counts["chooser"], counts["recipe"]))
                            pattern = record.get("navigation_key")
                            if (source == "proxy" and row[6] == "batch" and isinstance(pattern, str)
                                    and _NAVIGATION_KEY.fullmatch(pattern)):
                                db.execute("INSERT INTO navigation VALUES (?,?,?,?,?,?)",
                                           (row[1], n, digest(row[1], pattern), row[-1] == "receipt_verified", row[9], row[4]))
                            count += 1
                stats[source] = dict(files=files, records=count, skipped=skipped, missing=0, latest_mtime=latest)
                db.execute("INSERT INTO sources VALUES (?,?,?,?,?,?)", (source, files, count, latest, skipped, 0))
            db.execute("CREATE INDEX grouped ON observations(group_id,sequence)")
            db.execute("CREATE INDEX evidence_idx ON observations(evidence)")
            db.execute("CREATE VIEW review_queue AS SELECT * FROM observations"
                       " WHERE evidence IN ('receipt_verified','already_satisfied')")
            db.execute("""CREATE VIEW workflow_candidates AS SELECT file_id,pattern,count(*) AS repeats,
                          max(line) AS latest_line,coalesce(sum(ms),0) AS total_ms FROM navigation
                          GROUP BY file_id,pattern HAVING count(*)>=2 AND min(verified)=1
                          AND count(DISTINCT sequence)=count(*)""")
            built_at = int(time.time())
            total_skipped = sum(item["skipped"] for item in stats.values())
            any_missing = any(item["missing"] for item in stats.values())
            status = "partial" if total_skipped or any_missing else "complete"
            review_candidates = db.execute("SELECT COUNT(*) FROM review_queue").fetchone()[0]
            workflow_candidates = db.execute("SELECT COUNT(*) FROM workflow_candidates").fetchone()[0]
            total_records = sum(item["records"] for item in stats.values())
            db.executemany("INSERT INTO meta VALUES (?,?)", [
                ("schema_version", str(SCHEMA_VERSION)),
                ("schema_minor", str(SCHEMA_MINOR)),
                ("built_at", str(built_at)),
                ("status", status),
                ("records", str(total_records)),
                ("skipped", str(total_skipped)),
                ("review_candidates", str(review_candidates)),
                ("workflow_candidates", str(workflow_candidates)),
                ("previous_index", "unreadable" if previous is _UNREADABLE else "ok"),
            ])
            db.commit()
            if db.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
                raise ValueError("SQLite validation failed")
        finally:
            db.close()
        _check_replacement(previous, stats)
        _fsync_file(path)
        require_quiet_index()
        os.replace(path, dest)
        _fsync_dir(out)
    return dict(sources=stats, review_candidates=review_candidates,
                workflow_candidates=workflow_candidates, built_at=built_at,
                schema_version=SCHEMA_VERSION, status=status, skipped=total_skipped)


if __name__ == "__main__":
    try:
        result = build(Path.home() / ".godspeed")
    except (ValueError, OSError, sqlite3.Error) as exc:
        print(json.dumps({"error": type(exc).__name__, "message": str(exc)}), file=sys.stderr)
        raise SystemExit(1)
    print(json.dumps(result))
