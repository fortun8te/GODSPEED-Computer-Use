"""Public revision checks and offline contracts only. No fetching code or changing pins."""
import datetime
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

HERE=Path(__file__).resolve().parent
LOCAL=HERE.parents[1]/"integrations/local"


def main():
    report={"checked":datetime.datetime.now(datetime.timezone.utc).isoformat(),"contracts":{}}
    for path in (HERE/"test_check.py",LOCAL/"test_ranker.py",LOCAL/"test_provider_eval.py"):
        result=subprocess.run([sys.executable,"-IB",str(path)],capture_output=True,timeout=60)
        report["contracts"][path.name]=result.returncode==0
    run=subprocess.run([sys.executable,"-IB",str(HERE/"check.py"),"upstream"],capture_output=True,text=True,timeout=540)
    report["upstreams"]=run.stdout.splitlines()
    report["changes"]=[line.split()[0] for line in report["upstreams"] if line.endswith(" review")]
    report["failed"]=[line.split()[0] for line in run.stderr.splitlines() if "check failed" in line]
    report["ok"]=run.returncode in (0,2) and all(report["contracts"].values())
    folder=Path.home()/".godspeed"/"research"
    folder.mkdir(exist_ok=True,parents=True,mode=0o700)
    with tempfile.NamedTemporaryFile(dir=folder,mode="w",delete=False) as f:
        json.dump(report,f,indent=2)
    os.replace(f.name,folder/"upstream-status.json")
    print("Review:",", ".join(report["changes"]) or "no revision changes","Checks:", "passed" if report["ok"] else "failed")
    return 0 if report["ok"] else 1


if __name__=="__main__":
    sys.exit(main())
