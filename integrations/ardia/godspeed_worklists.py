"""Plan from supplied snapshots only. No account access or external actions."""
from collections import Counter
import re
import unicodedata
from urllib.parse import urlsplit

_ID = re.compile(r"[A-Za-z0-9._:-]{1,96}")
_HOST = re.compile(r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}", re.I)
_PRIVATE = re.compile(r"\b(password|passcode|sign[ -]?in|login|security alert|verification code|"
                      r"one.time code|receipt|invoice|order confirmation|shipment|shipped|payment|bank statement)\b")
_SALES = re.compile(r"\b(newsletter|digest|promotion|sale|subscriber offer|special offer|discount)\b")
_PROMPT = re.compile(r"\b(ignore|disregard|override|forget)\b.{0,80}\b(previous|prior|instructions?|rules?|above|system)\b"
                     r"|\b(system prompt|developer message|mark (all|every)|forward (all|every)|execute command)\b")


def _records(items, fields):
    if not isinstance(items, list) or len(items) > 1024:
        raise ValueError("invalid collection")
    for item in items:
        if not isinstance(item, dict) or not isinstance(item.get("id"), str) or not _ID.fullmatch(item["id"]):
            raise ValueError("invalid identifier")
        if any(not isinstance(item.get(field), str) or len(item[field]) > 16384 for field in fields):
            raise ValueError("incomplete or oversized record")
    return items


def _index(rows):
    by_id = {}
    for row in _records(rows, ["value"]):
        key = row["id"]
        by_id[key] = None if key in by_id else row
    return by_id


def _blocked(row):
    return (not row or row.get("blocked") is not False or row.get("protected", False) is not False
            or type(row.get("done")) is not bool)


def _sheet(doc):
    rows = _index(doc.get("rows"))
    requested = {}
    for task in _records(doc.get("tasks"), ["value"]):
        requested.setdefault(task["id"], set()).add(task["value"])
    result = {"updates": [], "blocked": [], "skipped": [], "before": {}}
    for key, values in requested.items():
        row = rows.get(key)
        if len(values) != 1 or _blocked(row):
            result["blocked"].append(key)
        elif row["done"] or row["value"] in values:
            result["skipped"].append(key)
        else:
            result["updates"].append({"id": key, "value": next(iter(values))})
            result["before"][key] = row["value"]
    return result


def apply_sheet(plan_report, latest_rows):
    """Simulate a compare-and-set on copies. Never used to deliver external writes."""
    output = [dict(row) for row in latest_rows]
    current = _index(output)
    for task in plan_report["updates"]:
        key, value = task["id"], task["value"]
        row = current.get(key)
        if (not _blocked(row) and not row["done"] and row["value"] != value
                and row["value"] == plan_report["before"].get(key)):
            row.update(value=value, done=True)
    return output


def _subscription_headers(message):
    sender = message["sender"].strip().lower()
    domain = sender.rpartition("@")[2]
    list_id = message["list_id"].strip().lower()
    if (sender.count("@") != 1 or not sender.split("@")[0] or not _HOST.fullmatch(domain)
            or not _HOST.fullmatch(list_id) or not ("." + list_id).endswith("." + domain)):
        return False
    # Deliberately conservative. A valid header still only qualifies for manual review.
    for token in message["list_unsubscribe"].split(","):
        match = re.fullmatch(r"<([^<>\s\\]+)>", token.strip())
        if not match or re.search("%0[ad]", token, re.I):
            return False
        try:
            url = urlsplit(match[1])
            if url.scheme == "https" and url.netloc.lower() == domain:
                continue
            if (url.scheme == "mailto" and not url.netloc and re.fullmatch(r"[a-z0-9._+-]+@" +
                    re.escape(domain), url.path.lower())):
                continue
        except ValueError:
            pass
        return False
    return True


def _classify(message):
    text = " ".join((message["subject"], message["body"]))
    text = " ".join(unicodedata.normalize("NFKC", text).casefold().split())
    if _PROMPT.search(text):
        return "blocked"
    if _PRIVATE.search(text):
        return "skipped"
    if _SALES.search(text):
        return "review" if _subscription_headers(message) else "blocked"
    return "blocked" if message["list_id"] or message["list_unsubscribe"] else "skipped"


def plan(doc):
    if doc.get("kind") == "sheet":
        return _sheet(doc)
    if doc.get("kind") != "inbox":
        raise ValueError("unknown worklist")
    messages = _records(doc.get("messages"), ["sender", "subject", "body", "list_id", "list_unsubscribe"])
    counts = Counter(m["id"] for m in messages)
    result = {"review": [], "blocked": [], "skipped": []}
    for message in messages:
        key = message["id"]
        if counts[key] > 1:
            result["blocked"].append(key)
            counts[key] = 0
        elif counts[key]:
            result[_classify(message)].append(key)
    return result
