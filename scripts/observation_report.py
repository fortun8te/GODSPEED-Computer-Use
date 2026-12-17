"""Read-only, content-free latency and evidence accounting for a local index."""
import argparse
import json
from pathlib import Path
import sqlite3
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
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
