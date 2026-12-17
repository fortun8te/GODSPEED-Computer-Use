"""Rebuild a local, content-free evidence index. Never export or train from raw logs."""
import hashlib
import json
import math
import os
from pathlib import Path
import sqlite3
import sys
import tempfile

sys.path.insert(0,str(Path(__file__).resolve().parent))
from godspeed_observation_capture import TOOLS, ROLES

SOURCES = {"proxy":"observations","sky":"observations/codex","driver":"trajectories","learning":"learning"}
EVENTS = {"step","episode","choose","decide","choice_outcome","locate","tool_call","session_start","session_end"}
ACTIONS = TOOLS | {"paste","list_apps","clipboard","local_decision","hover","gesture","parallel_batches"}
DELIVERY = {"verified","acknowledged","outcome_unknown","not_sent"}


def category(value, allowed, default="unknown"):
    return value if isinstance(value,str) and value in allowed else default


def digest(*parts):
    return hashlib.sha256(json.dumps(parts).encode()).hexdigest()[:32]


def normalize(source, stem, n, r):
    if not isinstance(r,dict):
        raise ValueError("invalid row")
    tool=category(r.get("method" if source=="sky" else "tool"),ACTIONS,"other")
    kind=category(r.get("event",r.get("kind")),EVENTS) if source in ("driver","learning") else "observation"
    session=digest(source,stem)
    episode=r.get("episode_id")
    group=digest(source,episode) if source=="learning" and isinstance(episode,str) and episode else session
    status=category(r.get("response"),{"acknowledged","error"})
    if source=="sky" and type(r.get("ok")) is bool:
        status="returned" if r["ok"] else "error"
    if source=="driver" and type(r.get("is_error")) is bool:
        status="error" if r["is_error"] else "returned"
    delivery=category(r.get("delivery",r.get("delivery_state")),DELIVERY)
    evidence="unreviewed"
    if source=="proxy" and status=="acknowledged" and tool in ("batch","handoff") and r.get("check_requested") is True:
        if delivery=="verified" and r.get("task_verification")=="receipt_verified":
            evidence="receipt_verified"
        elif tool=="handoff" and delivery=="not_sent" and r.get("task_verification")=="already_satisfied":
            evidence="already_satisfied"
    ms=r.get("duration_ms",r.get("ms",r.get("latency_ms")))
    ms=round(ms) if type(ms) in (float,int) and 0<=ms<=86400000 and math.isfinite(ms) else None
    route=category(r.get("route"),{"native","mixed","ardia"})
    seq=r.get("sequence",r.get("seq"))
    seq=seq if type(seq) is int and 0<seq<2**31 else None
    return (source,session,n,group,seq,kind,tool,category(r.get("role"),ROLES),route,ms,status,delivery,evidence)


def build(root):
    root=Path(root)
    out=root/"dataset"
    if out.is_symlink() or root.is_symlink():
        raise ValueError("refusing symlink directory")
    out.mkdir(mode=0o700,parents=True,exist_ok=True)
    out.chmod(0o700)
    stats={}
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        path=Path(tmp)/"evidence.sqlite"
        db=sqlite3.connect(path)
        try:
            path.chmod(0o600)
            db.execute("""CREATE TABLE observations(source TEXT, file_id TEXT, line INTEGER,
              group_id TEXT, sequence INTEGER, kind TEXT, tool TEXT, role TEXT, route TEXT, ms INTEGER,
              response TEXT, delivery TEXT, evidence TEXT, PRIMARY KEY(source,file_id,line)) WITHOUT ROWID""")
            db.execute("CREATE TABLE sources(name PRIMARY KEY, files INTEGER, records INTEGER, latest_mtime INTEGER)")
            db.execute("CREATE TABLE navigation(file_id TEXT,line INTEGER,pattern TEXT,verified INTEGER,ms INTEGER)")
            for source,sub in SOURCES.items():
                folder=root/sub
                if folder.is_symlink() or not folder.is_dir():
                    raise ValueError("missing or unsafe source "+source)
                latest=count=files=0
                for file in sorted(folder.glob("*.jsonl")):
                    if file.is_symlink() or not file.is_file():
                        raise ValueError("unsafe input")
                    files+=1
                    with os.fdopen(os.open(file,os.O_RDONLY|os.O_NOFOLLOW),"rb") as stream:
                        latest=max(latest,int(os.fstat(stream.fileno()).st_mtime))
                        for n,line in enumerate(stream,1):
                            try:
                                record=json.loads(line)
                                row=normalize(source,file.stem,n,record)
                            except (ValueError,TypeError,OverflowError,RecursionError):
                                raise ValueError(f"{source} invalid record {n}, previous index preserved") from None
                            db.execute("INSERT INTO observations VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",row)
                            pattern=record.get("navigation_key")
                            if source=="proxy" and row[6]=="batch" and isinstance(pattern,str) and pattern:
                                db.execute("INSERT INTO navigation VALUES (?,?,?,?,?)",
                                           (row[1],n,digest(row[1],pattern),row[-1]=="receipt_verified",row[9]))
                            count+=1
                stats[source]=dict(files=files,records=count,latest_mtime=latest)
                db.execute("INSERT INTO sources VALUES (?,?,?,?)",(source,files,count,latest))
            db.execute("CREATE INDEX grouped ON observations(group_id,sequence)")
            db.execute("CREATE VIEW review_queue AS SELECT * FROM observations WHERE evidence!='unreviewed'")
            db.execute("""CREATE VIEW workflow_candidates AS SELECT file_id,pattern,count(*) AS repeats,
                          max(line) AS latest_line,sum(ms) AS total_ms FROM navigation
                          GROUP BY file_id,pattern HAVING count(*)>=2 AND min(verified)=1""")
            db.commit()
            if db.execute("PRAGMA quick_check").fetchone()!=("ok",):
                raise ValueError("SQLite validation failed")
            patterns=db.execute("SELECT COUNT(*) FROM workflow_candidates").fetchone()[0]
            total=db.execute("SELECT COUNT(*) FROM review_queue").fetchone()[0]
        finally:
            db.close()
        dest=out/"evidence.sqlite"
        if dest.exists():
            old=sqlite3.connect(dest.as_uri()+"?mode=ro",uri=True)
            try:
                for name,records in old.execute("SELECT name,records FROM sources"):
                    if records and not stats[name]["records"]:
                        raise ValueError("unexpected empty source "+name)
            finally:
                old.close()
        os.replace(path,dest)
    return dict(sources=stats,review_candidates=total,workflow_candidates=patterns)


if __name__=="__main__":
    print(json.dumps(build(Path.home()/".godspeed")))
