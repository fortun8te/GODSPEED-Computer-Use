"""Export workflow outcomes for local review from the local content-free Godspeed index."""
import argparse
from collections import Counter
from contextlib import closing
import json
import os
from pathlib import Path
import re
import sqlite3
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from godspeed_observation_capture import HANDOFF_CATEGORIES, handoff_counts
from observation_index import CHOOSER_OUTCOMES, CHOOSER_RESPONSES, CHOOSER_TOOLS, SCHEMA_VERSION, category, digest

EXPORT_SCHEMA = 1
ROUTES = {
    "native": frozenset({"batch", "handoff", "parallel_batches"}),
    "mixed": frozenset({"batch", "parallel_batches"}),
    "ardia": frozenset({"browser", "browser_batch"}),
}
STOP_REASONS = frozenset({"needs_host", "guard_refusal", "malformed_request",
                          "stale_observation", "budget_exceeded", "helper_busy", "cancelled"})
FILE_ID = re.compile(r"[0-9a-f]{32}")

# Proxy receipts bind the workflow outcome and handoff counters to the same call.
# Joining by source as well as file/line prevents pairing duplicate instrumentation.
ROWS = """
SELECT o.file_id, o.line, o.route, o.tool, o.response, o.delivery, o.evidence,
       h.category AS handoff, c.rules, c.model, c.chooser, c.recipe
FROM observations o
LEFT JOIN handoff_outcomes h USING(source,file_id,line)
LEFT JOIN handoff_counts c ON o.file_id=c.file_id AND o.line=c.line AND o.tool='handoff'
WHERE o.source='proxy' AND o.kind='observation'
  AND o.tool IN ('batch', 'handoff', 'browser', 'browser_batch', 'parallel_batches')
ORDER BY o.file_id, o.line
"""


def outcome(row, counts):
    delivery = row["delivery"]
    response = row["response"]
    reason = row["handoff"]
    is_handoff = row["tool"] == "handoff"
    if response not in {"acknowledged", "error"}:
        return None
    if reason is not None and (not is_handoff or reason not in HANDOFF_CATEGORIES):
        return None
    if counts is not None and (counts["model"] > counts["chooser"]
                               or (counts["recipe"] and delivery != "verified")):
        return None
    if row["evidence"] == "receipt_verified":
        if (row["route"] == "native" and row["tool"] in {"batch", "handoff"}
                and response == "acknowledged" and delivery == "verified"
                and reason in {None, "verified"}):
            return "verified", "checked_receipt"
        return None
    if row["evidence"] == "already_satisfied":
        if (row["route"] == "native" and is_handoff and response == "acknowledged"
                and delivery == "not_sent" and reason in {None, "already_satisfied"}
                and (counts is None or not any(counts.values()))):
            return "already_satisfied", "checked_receipt"
        return None
    if row["evidence"] != "unreviewed" or reason in {"verified", "already_satisfied"}:
        return None
    if delivery == "outcome_unknown" or (response == "error" and delivery == "acknowledged"):
        return "reconcile", "uncertain_delivery"
    if delivery == "not_sent":
        if row["route"] == "native" and is_handoff and reason in STOP_REASONS:
            return "abstained", reason
        if response == "error":
            return "error", "reported_not_sent"
    # Unknown delivery gives no basis for retry, and acknowledgement alone
    # gives no basis for a positive or negative outcome label.
    return None


def routing(counts):
    if counts is None:
        return None
    # Multiplicity shapes a routing example while exact timings and counts
    # would fragment duplicates and leak incidental properties of the run.
    return {name: ("none" if value == 0 else "once" if value == 1 else "multiple")
            for name, value in counts.items()}


def _chooser_examples(db):
    if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='chooser_reviews'").fetchone() is None:
        return None, None
    examples = {}
    source_rows = Counter()
    query = "SELECT file_id,line,response,tool,outcome FROM chooser_reviews ORDER BY file_id,line"
    for file_id, line, response, tool, disposition in db.execute(query):
        if (not isinstance(file_id, str) or not FILE_ID.fullmatch(file_id) or type(line) is not int or line <= 0
                or response not in CHOOSER_RESPONSES or disposition not in CHOOSER_OUTCOMES
                or (tool is not None and tool not in CHOOSER_TOOLS)
                or (disposition in {"verified", "reconcile", "unverified"} and (response != "act" or tool is None))):
            continue
        signature = digest("chooser-review-v1", response, tool, disposition)
        if signature not in examples:
            examples[signature] = {
                "schema": 1, "id": signature, "model_response": response, "tool": tool, "outcome": disposition,
                "provenance": {"source": "learning", "file_ref": digest("chooser-review-v1", file_id), "line": line},
                "support": 0,
            }
        examples[signature]["support"] += 1
        source_rows[disposition] += 1
    return sorted(examples.values(), key=lambda row: row["id"]), {
        "examples": len(examples), "source_rows": dict(source_rows),
    }


def _collect(index):
    index = Path(index)
    if index.is_symlink() or not index.is_file():
        raise ValueError("expected a local evidence index")
    examples = {}
    accepted = Counter()
    omitted = Counter()
    with closing(sqlite3.connect(index.absolute().as_uri() + "?mode=ro", uri=True)) as db:
        db.execute("PRAGMA query_only=ON")
        db.execute("PRAGMA trusted_schema=OFF")
        db.execute("BEGIN")
        db.row_factory = sqlite3.Row
        meta = dict(db.execute("SELECT key,value FROM meta"))
        status = category(meta.get("status"), {"complete", "partial"})
        if meta.get("schema_version") != str(SCHEMA_VERSION) or status == "unknown":
            raise ValueError("rebuild the local evidence index")
        for row in db.execute(ROWS):
            route = category(row["route"], ROUTES)
            if row["tool"] not in ROUTES.get(route, ()):
                omitted["unknown_route"] += 1
                continue
            if (not isinstance(row["file_id"], str) or not FILE_ID.fullmatch(row["file_id"])
                    or type(row["line"]) is not int or row["line"] <= 0):
                omitted["invalid_provenance"] += 1
                continue
            counts = handoff_counts(dict(row)) if route == "native" and row["tool"] == "handoff" else None
            label = outcome(row, counts)
            if label is None:
                omitted["insufficient_evidence"] += 1
                continue
            disposition, evidence = label
            profile = routing(counts)
            signature = digest(EXPORT_SCHEMA, route, row["tool"], disposition, evidence, profile)
            if signature not in examples:
                examples[signature] = {
                    "schema": EXPORT_SCHEMA,
                    "id": signature,
                    "route": route,
                    "tool": row["tool"],
                    "outcome": disposition,
                    "evidence": evidence,
                    "routing": profile,
                    "provenance": {"source": "proxy", "file_ref": digest("workflow-review-v1", row["file_id"]),
                                   "line": row["line"]},
                    "support": 0,
                }
            examples[signature]["support"] += 1
            accepted[disposition] += 1
        chooser_rows, chooser_summary = _chooser_examples(db)
    rows = sorted(examples.values(), key=lambda row: row["id"])
    summary = {"index_status": status, "examples": len(rows), "source_rows": dict(accepted),
               "omitted": dict(omitted),
               "measured_routing_examples": sum(row["routing"] is not None for row in rows),
               "chooser_examples": sum(row["routing"] is not None and row["routing"]["chooser"] != "none"
                                       for row in rows),
               "chooser_reviews": chooser_summary}
    return rows, summary, chooser_rows


def collect(index):
    rows, summary, _ = _collect(index)
    return rows, summary


def write_examples(destination, rows):
    # Publish a private complete file and fail if the requested name exists.
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=destination.parent) as tmp:
        for row in rows:
            tmp.write(json.dumps(row, sort_keys=True) + "\n")
        tmp.flush()
        os.fsync(tmp.fileno())
        os.link(tmp.name, destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--index", type=Path, default=Path.home() / ".godspeed/dataset/evidence.sqlite")
    outputs = parser.add_mutually_exclusive_group()
    outputs.add_argument("--output", type=Path, help="write a new private workflow JSONL file")
    outputs.add_argument("--chooser-output", type=Path, help="write a separate private chooser JSONL file")
    args = parser.parse_args()
    try:
        rows, summary, chooser_rows = _collect(args.index)
        if args.output is not None:
            write_examples(args.output, rows)
        if args.chooser_output is not None:
            if chooser_rows is None:
                parser.error("this index has no chooser review table, rebuild it locally")
            write_examples(args.chooser_output, chooser_rows)
    except (OSError, sqlite3.Error, ValueError):
        parser.error("cannot read the local evidence index or create the export file")
    print(json.dumps(summary, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
