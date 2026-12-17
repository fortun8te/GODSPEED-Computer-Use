"""Read-only, content-free latency and evidence accounting for a local index."""
import argparse
import json
from pathlib import Path
import sqlite3
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from godspeed_observation_capture import STAGE_KEYS, MAX_STAGE_MS, TIMEOUT_ORIGINS, HANDOFF_CATEGORIES
from observation_index import ACTIONS, MAX_DURATION_MS, SOURCES, SCHEMA_VERSION

# Keep populations separate. Events may describe the same request at different boundaries.
SUMMARY = """
WITH rows AS (
  SELECT tool, response, evidence, delivery,
         CASE WHEN typeof(ms)='integer' AND ms BETWEEN 0 AND ? THEN ms END AS duration
  FROM observations WHERE source=? AND kind=?
), ranked AS (
  SELECT *, count(duration) OVER (PARTITION BY tool) AS n,
         row_number() OVER (PARTITION BY tool ORDER BY duration IS NULL, duration) AS i
  FROM rows
)
SELECT tool, count(*) AS records, count(duration) AS timed,
       avg(CASE WHEN i IN ((n+1)/2,(n+2)/2) THEN duration END) AS median_ms,
       max(CASE WHEN i=(95*n+99)/100 THEN duration END) AS p95_ms,
       sum(response='error') AS errors, sum(delivery='outcome_unknown') AS uncertain,
       sum(evidence='receipt_verified') AS checked, sum(evidence='already_satisfied') AS satisfied
FROM ranked GROUP BY tool ORDER BY records DESC, tool
"""


# Refusals never tried the task, so their fast returns would flatter attempted latency.
REFUSED = frozenset({"guard_refusal", "malformed_request"})
OUTCOME_KINDS = (("proxy", "observation"), ("driver", "tool_call"))


def _timing(values):
    """Same median and nearest-rank p95 as SUMMARY."""
    values = sorted(values)
    n = len(values)
    if not n:
        return {"median_ms": None, "p95_ms": None}
    return {"median_ms": (values[(n+1)//2-1] + values[(n+2)//2-1]) / 2,
            "p95_ms": values[(95*n+99)//100-1]}


def _within(value, limit):
    return type(value) is int and 0 <= value <= limit


def _stages(db, source, kind):
    samples, origins = {}, {}
    rows = db.execute("SELECT o.tool AS tool, s.* FROM stages s JOIN observations o USING(source,file_id,line)"
                      " WHERE o.source=? AND o.kind=? ORDER BY o.tool", (source, kind))
    for row in rows:
        tool = row["tool"]
        if tool not in ACTIONS and tool != "other":
            continue
        for key in STAGE_KEYS:
            if _within(row[key], MAX_STAGE_MS):
                samples.setdefault(tool, {}).setdefault(key[:-3], []).append(row[key])
        if row["timeout_origin"] in TIMEOUT_ORIGINS:
            counts = origins.setdefault(tool, {})
            counts[row["timeout_origin"]] = counts.get(row["timeout_origin"], 0) + 1
    timed = {tool: {stage: dict(n=len(values), **_timing(values)) for stage, values in stages.items()}
             for tool, stages in samples.items()}
    return timed, origins


def _outcomes(db, source, kind):
    categories, uncategorized = {}, 0
    groups = {"attempted": [], "refused": []}
    rows = db.execute("SELECT o.ms, o.response, h.category FROM observations o"
                      " LEFT JOIN handoff_outcomes h USING(source,file_id,line)"
                      " WHERE o.source=? AND o.kind=? AND o.tool='handoff'", (source, kind))
    for row in rows:
        name = row["category"]
        if name not in HANDOFF_CATEGORIES:
            uncategorized += 1
            continue
        categories[name] = categories.get(name, 0) + 1
        if name != "already_satisfied":
            groups["refused" if name in REFUSED else "attempted"].append(row)
    result = dict(categories=dict(sorted(categories.items())), uncategorized=uncategorized)
    for group, members in groups.items():
        result[group] = dict(n=len(members), **_timing(
            [row["ms"] for row in members if _within(row["ms"], MAX_DURATION_MS)]))
    result["attempted"]["errors"] = sum(row["response"] == "error" for row in groups["attempted"])
    return result


def report(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError("expected an existing local index")
    db = sqlite3.connect(path.absolute().as_uri() + "?mode=ro", uri=True)
    try:
        db.execute("PRAGMA query_only=ON")
        db.execute("PRAGMA trusted_schema=OFF")
        db.row_factory = sqlite3.Row
        meta = dict(db.execute("SELECT key,value FROM meta"))
        if meta.get("schema_version") != str(SCHEMA_VERSION) or meta.get("status") not in {"complete", "partial"}:
            raise ValueError("rebuild with observation_index.py")
        result = dict(status=meta["status"], built_at=int(meta["built_at"]),
                      skipped=int(meta["skipped"]), sources={})
        for source in SOURCES:
            if source == "learning":
                continue  # Episodes and steps do not have a tool-call denominator.
            kind = "tool_call" if source == "driver" else "observation"
            rows = db.execute(SUMMARY, (MAX_DURATION_MS, source, kind))
            result["sources"][source] = [dict(row) for row in rows
                                         if row["tool"] in ACTIONS or row["tool"] == "other"]
        counts = db.execute("""
            SELECT count(*) AS measured, sum(h.chooser) AS chooser_calls, sum(h.model) AS model_actions,
                   sum(h.rules) AS rule_actions, sum(h.recipe) AS recipes
            FROM handoff_counts h JOIN observations o USING(file_id,line)
            WHERE o.source='proxy' AND o.tool='handoff' AND o.route='native'
        """).fetchone()
        result["handoffs"] = {k: int(v) if v is not None else None for k,v in dict(counts).items()}
        # Indexes built before these tables existed report unknown, not zero.
        tables = {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        result.update(stages=None, timeout_origins=None, handoff_outcomes=None)
        if "stages" in tables:
            found = {source: _stages(db, source, kind) for source, kind in OUTCOME_KINDS}
            result["stages"] = {source: value[0] for source, value in found.items()}
            result["timeout_origins"] = {source: value[1] for source, value in found.items()}
        if "handoff_outcomes" in tables:
            result["handoff_outcomes"] = {source: _outcomes(db, source, kind) for source, kind in OUTCOME_KINDS}
        return result
    finally:
        db.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--index", type=Path, default=Path.home()/".godspeed/dataset/evidence.sqlite")
    try:
        print(json.dumps(report(parser.parse_args().index), indent=2, allow_nan=False))
    except (OSError, sqlite3.Error, ValueError, KeyError, TypeError):
        parser.error("cannot read evidence index, check the path and rebuild locally")
