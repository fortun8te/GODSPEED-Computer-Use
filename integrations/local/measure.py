"""Run only on synthetic prompts, one checkpoint per process."""
import sys
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parent))
import hashlib, json, time, os
from ranker import MODELS, ROOT, pack, score, decide, fingerprint, shortlist


def bank_id():
    return hashlib.sha256(b"".join(Path(__file__).with_name(f).read_bytes() for f in
                                   ("cases.json","swift-cases.jsonl","measure.py","ranker.py","select_model.py"))).hexdigest()


def cases():
    rows = json.loads(Path(__file__).with_name("cases.json").read_text())
    for i, (split, goal, target, *others) in enumerate(rows):
        choices = others[:]
        if target:
            choices.insert((i*5+1)%3,target)
        body = {"goal":goal,"done_when":"Requested pane visible","history":"",
                "screen":"Window: Settings\n"+"\n".join(f"{n} button {s}" for n,s in enumerate(choices)),
                "options":[{"id":chr(97+n),"text":f'click "{s}"'} for n,s in enumerate(choices)]}
        if split == "dev" and i%2 == 0:
            body["options"].append({"id":chr(97+len(choices)),"text":"scroll down"})
            body["screen"] += "\n8 scroll area Main"
        yield split, body, chr(97+choices.index(target)) if target else "none"

    for line in Path(__file__).with_name("swift-cases.jsonl").read_text().splitlines():
        row=json.loads(line)
        yield "swift",row["body"],row["expected"]


def run(name, reverse):
    os.environ.update(HF_HUB_OFFLINE="1",TRANSFORMERS_OFFLINE="1")
    from mlx_vlm import load
    directory = ROOT/MODELS[name]
    digest = fingerprint(directory)
    start = time.monotonic()
    model, _ = load(str(directory))
    rows = list(enumerate(cases()))
    if reverse: rows.reverse()
    score(model,pack(rows[0][1][1]))
    cold = time.monotonic()-start
    results = []
    for i,(split,body,expected) in rows:
        t = time.monotonic()
        narrowed = shortlist(body)
        probs = score(model,pack(narrowed)) if narrowed else None
        results.append([i,decide(probs) if probs else "none",round((time.monotonic()-t)*1000,3)])
    print(json.dumps(dict(bank=bank_id(),model=name,sha256=digest,cold=cold,reverse=reverse,rows=results)))


if __name__ == "__main__":
    run(sys.argv[1],"--reverse" in sys.argv)
