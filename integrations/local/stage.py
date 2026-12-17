"""Stage a fresh versioned helper directory, without modifying an active service."""
import json
from pathlib import Path
import shutil
import sys
import tempfile
HERE = Path(__file__).resolve().parent
sys.path.insert(0,str(HERE))
from ranker import MODELS, ROOT, fingerprint
from serve import policy


def stage(folder):
    reports, winner = policy(folder)
    if not winner:
        raise ValueError("no qualified checkpoint")
    for report in reports:
        if fingerprint(ROOT/MODELS[report["name"]]) != report["sha256"]:
            raise ValueError("checkpoint differs from measurement")
    target=Path(tempfile.mkdtemp(prefix="ranker-",dir=ROOT.parent))
    for name in ("serve.py","ranker.py","select_model.py","measure.py","cases.json","swift-cases.jsonl","check_live.py"):
        shutil.copyfile(HERE/name,target/name)
    out=target/"measurements"
    out.mkdir()
    for model in MODELS:
        for suffix in "ab":
            name=f"{model}-{suffix}.json"
            shutil.copyfile(folder/name,out/name)
    (target/"summary.json").write_text(json.dumps(dict(results=reports,selected=winner),indent=2)+"\n")
    return target


if __name__=="__main__":
    print(stage(Path(sys.argv[1])))
