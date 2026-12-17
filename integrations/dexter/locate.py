"""Read-only local grounding experiment. No input adapter, external endpoints or live captures."""
import argparse
import base64
import hashlib
import http.client
import json
from pathlib import Path
import time
import zipfile
import sys
sys.path.insert(0,str(Path(__file__).resolve().parent))
from replay import literal

FIXTURE="b63591297dc849c0d011dce639a24feff6a5d969e3749431ad908dd55e114a3c"


def scene(source):
    with zipfile.ZipFile(source/"tests/server/fixtures/parity/fire_0.npz") as archive:
        data=literal(archive,"JPEGS")
    if hashlib.sha256(data).hexdigest()!=FIXTURE:
        raise ValueError("unrecognized fixture")
    return data


def locate(data):
    for query,box in [("Cancel",(300,600,460,650)),("File",(0,0,45,26)),
                      ("Submit",(840,600,1000,650)),("Missing destination",None)]:
        conn=http.client.HTTPConnection("127.0.0.1",8765,timeout=30)
        try:
            start=time.monotonic()
            conn.request("POST","/locate",json.dumps(dict(query=query,image_base64=base64.b64encode(data).decode())),
                         {"Content-Type":"application/json"})
            response=conn.getresponse()
            if response.status!=200:raise RuntimeError(response.status)
            result=json.loads(response.read(4096))
            elapsed=round((time.monotonic()-start)*1000)
        finally:
            conn.close()
        point=None
        if result.get("found") is True:
            point=[result["x"]*1280,result["y"]*800]
        correct=(point is None if box is None else point is not None and
                 box[0]<=point[0]<=box[2] and box[1]<=point[1]<=box[3])
        print(json.dumps(dict(query=query,point=point,correct=correct,ms=elapsed)),flush=True)


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source",type=Path)
    parser.add_argument("--export",type=Path)
    args=parser.parse_args()
    data=scene(args.source)
    if args.export:
        with args.export.open("xb") as f:f.write(data)
    else:locate(data)
