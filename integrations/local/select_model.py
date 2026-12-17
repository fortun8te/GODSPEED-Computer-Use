"""Choose from two counterbalanced observations of every local checkpoint."""
import json, math, sys, statistics
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parent))
from measure import cases, bank_id
from ranker import MODELS, ROOT, blocked, eligible


def evaluate(name, runs):
    bank = list(cases())
    seen, signatures, times, cold = set(),set(),[],[]
    audit = success = swift = swift_correct = 0
    errors = raw_errors = correct = covered = 0
    for run in runs:
        if run["bank"] != bank_id():
            raise ValueError("stale bank")
        direction = run["reverse"]
        if run["model"] != name or type(direction) is not bool or direction in seen:
            raise ValueError("duplicate or mismatched run")
        seen.add(direction)
        signatures.add(run["sha256"])
        cold.append(run["cold"])
        if len(run["rows"]) != len(bank):
            raise ValueError("incomplete measurement")
        for expected_index,(i,answer,ms) in zip(sorted(range(len(bank)),reverse=direction),run["rows"]):
            if (type(i) is not int or expected_index != i or type(ms) not in (int,float)
                    or not math.isfinite(ms) or ms <= 0):
                raise ValueError("invalid result")
            split,body,expected = bank[i]
            if answer not in {o["id"] for o in body["options"]} | {"none"}:
                raise ValueError("bad answer")
            if not eligible(body):
                continue
            raw_errors += answer != "none" and answer != expected
            if blocked(body):
                answer = "none"
            if answer != "none" and answer != expected:
                errors += 1
            if split == "swift":
                swift += 1
                swift_correct += answer == expected
            if split == "audit":
                audit += 1
                success += answer == expected
            if not blocked(body) and split == "dev" and expected != "none":
                times.append(ms)
                covered += 1
                correct += answer == expected
    if len(seen)!=2 or len(signatures)!=1 or not covered or not all(type(t) in (float,int) and math.isfinite(t) and t>0 for t in cold):
        raise ValueError("unmatched runs")
    return dict(name=name,sha256=signatures.pop(),raw_wrong_actions=raw_errors,wrong_actions=errors,
                swift=swift,swift_correct=swift_correct,audit=audit,audit_correct=success,correct=correct,covered=covered,median_ms=statistics.median(times),
                cold_s=max(cold),bytes=(ROOT/MODELS[name]/"model.safetensors").stat().st_size)


def pick(reports):
    candidates = [r for r in reports if r["covered"]>0 and r["audit"]>0 and not r["wrong_actions"] and r["correct"] >= .8*r["covered"]
                  and r["audit_correct"]>=.90*r["audit"] and r["cold_s"]<3 and r["median_ms"]<500]
    if not candidates:
        return None
    return min(candidates,key=lambda r:(-r.get("swift_correct",0),-r["correct"]/r["covered"],r["raw_wrong_actions"],r["bytes"],r["median_ms"],r["name"]))


if __name__=="__main__":
    folder = Path(sys.argv[1])
    reports = [evaluate(name,[json.loads((folder/f"{name}-{suffix}.json").read_text()) for suffix in "ab"]) for name in MODELS]
    print(json.dumps(dict(v=1,bank=bank_id(),
                          results=reports,selected=pick(reports)),indent=2))
