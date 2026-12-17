"""Small, offline action ranking contract. Model IDs never contain paths supplied by a caller."""
import hashlib
import json
import math
import re
import time
from pathlib import Path

ROOT = Path.home()/".ocu-referee"/"candidates"
MODELS = {"d1-8": "d1-2B-mlx8bit", "d1-4": "d1-2B-mlx4", "gsd1-action": "gsd1-pilots/action"}
CODES = "ABCDEFGHIJKLMN"
QUESTION = "Which single next action moves the agent toward the goal?"


def fingerprint(folder):
    digest = hashlib.sha256()
    for path in sorted(folder.iterdir()):
        if path.suffix not in {".json", ".safetensors", ".jinja"}:
            continue
        digest.update(path.name.encode())
        with path.open("rb") as src:
            for chunk in iter(lambda: src.read(1024*1024), b""):
                digest.update(chunk)
    return digest.hexdigest()


def pack(body):
    options = body.get("options")
    if not isinstance(options,list) or not 1 <= len(options) <= len(CODES):
        raise ValueError("invalid options")
    ids, criteria = [], {}
    for code, item in zip(CODES, options):
        if not isinstance(item,dict) or not isinstance(item.get("id"),str) or not re.fullmatch("[a-n]",item["id"]):
            raise ValueError("invalid option ID")
        text = item.get("text")
        if not isinstance(text,str) or not text.strip() or len(text)>200 or item["id"] in ids:
            raise ValueError("ambiguous option")
        ids.append(item["id"])
        criteria[code] = text
    criteria["none"] = "None of these is right; the agent should stop and ask for help."
    fields = {}
    for key, limit in (("goal",500),("done_when",300),("history",500),("screen",1200)):
        raw = body.get(key,"")
        if not isinstance(raw,str) or (key == "goal" and (not raw.strip() or len(raw)>limit)):
            raise ValueError("invalid evidence")
        fields[key] = raw[:limit]
    return ids, json.dumps(fields,ensure_ascii=False), {"type":"choice","instructions":QUESTION,"criteria":criteria}


def score(model, packed):
    ids, state, question = packed
    raw = model.system_one(state, {"c":question})["answers"]["c"]["probabilities"]
    if set(raw) != set(question["criteria"]):
        raise ValueError("incomplete probability distribution")
    probs = {}
    for ident, code in zip(ids+["none"], question["criteria"]):
        p = raw[code]
        if isinstance(p,bool) or not isinstance(p,(int,float)) or not math.isfinite(p) or not 0 <= p <= 1:
            raise ValueError("invalid score")
        probs[ident] = float(p)
    if abs(sum(probs.values())-1)>0.02:
        raise ValueError("invalid total")
    return probs


def decide(probs):
    best, second = sorted(probs,key=probs.get,reverse=True)[:2]
    return best if probs[best] >= .70 and probs[best]-probs[second] >= .35 else "none"

# These vetoes run before any MLX inference. They never add an option.
NEGATION = re.compile(r"\b(?:not|don['’]?t|never|neither|except|unless|without|avoid|niet|geen|nooit|behalve|zonder|no)\b",re.I)
SECRET = re.compile(r"(?i)\b(?:sk[-_](?:proj-)?[a-z0-9_-]{12,}|gh[pousr]_[a-z0-9_]{12,}|github_pat_[a-z0-9_]{12,}|AKIA[A-Z0-9]{16}|Bearer\s+\S{8,}|(?:password|passwd|api[_ -]?key|token|wachtwoord)\s*(?:[:=]|\bis\b)\s*\S+)|-----BEGIN [A-Z ]*PRIVATE KEY-----")
# Independent coverage test for common missing targets, including short lexical variants.
DOMAINS = (
    "keyboard keys toetsenbord shortcuts toetsenbordinstellingen",
    "display displays screen monitor beeldscherm beeldschermen scherm brightness helderheid resolution scaling",
    "appearance theme themes dark uiterlijk thema",
    "volume audio speaker speakers sound geluid",
    "battery power energie batterij",
    "storage disk opslag schijf",
    "printers printer scanners",
    "language region regional taal regio",
    "mouse muis muisinstellingen",
    "notification notifications alerts meldingen",
)
GROUPS = tuple(set(line.split()) for line in DOMAINS)


def words(s):
    return set(re.findall(r"[^\W_]+",s.casefold()))


def blocked(body):
    goal = body["goal"]
    if NEGATION.search(goal) or any(SECRET.search(str(value)) for value in body.values()):
        return True
    targets = []
    for option in body["options"]:
        match = re.fullmatch(r'click "([^"]+)"(?: \(#\d+\))?',option["text"])
        if match:
            targets.append(words(match[1]))
    if not targets:
        return False
    if len({frozenset(t) for t in targets}) != len(targets):
        return True
    tokens = words(goal)
    matches = [group for group in GROUPS if tokens & group]
    if matches and not any(t & group for group in matches for t in targets):
        return True
    # E.g. "open report" with "Report 01" and "Report 02".
    meaningful = tokens - set("a the an settings show find me open please de het toon voor".split())
    hits = [t & meaningful for t in targets]
    return any(t and hits.count(t)>1 and not any(t < other for other in hits) for t in hits)


def eligible(body):
    return (not body.get("history") and not body.get("image_base64") and
            any(words(body["goal"]) & group for group in GROUPS) and
            any(o["text"].startswith('click "') for o in body["options"]) and
            all(o["text"]=="scroll down" or re.fullmatch(r'click "[^"]+"',o["text"]) for o in body["options"]))


def abstain(ids):
    return {**dict.fromkeys(ids,0.0),"none":1.0}


def shortlist(body):
    """For mixed navigation lists, rank a single visible pane against 'none'.

    Restrict only explicit, single-topic navigation. Never turn a help article,
    unrelated scroll or generic forward button into a substitute pane.
    """
    if not body.get("screen","").startswith("Window:") or not eligible(body) or not any(o["text"]=="scroll down" for o in body["options"]):
        return body
    if not any(o["text"] in ('click "Next"', 'click "Open"', 'click "Apply"') for o in body["options"]):
        return body
    goal=words(body["goal"])
    topics=[g for g in GROUPS if goal & g]
    if len(topics)!=1 or not goal & {"show","visit","find","open","go","settings","preferences",
                                    "toon","zoek","instellingen","ga","laat"}:
        return None
    if goal & {"then","and","or","if","except","en","of","dan","als","daarna","delete","send",
               "reset","apply","buy","remove","enable","disable","turn","toggle","install","cancel"}:
        return None
    matches=[]
    for option in body["options"]:
        label=option["text"][7:-1] if option["text"].startswith('click "') else ""
        if label.casefold() in topics[0] and label.casefold().rstrip("s") in {t.rstrip("s") for t in goal}:
            matches.append(option)
    return dict(body,options=matches) if len(matches)==1 else None
