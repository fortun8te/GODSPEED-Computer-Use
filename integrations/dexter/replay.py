"""Offline MLX parity check on Dexter's three synthetic recordings. No desktop adapter."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import pickletools
import subprocess
import sys
import time
import zipfile

REVISION="4ae13201211fb2ac680aef82701916a2ed51f4e5"
WEIGHTS="55ba0e092d13f1369c4c2966d5d9c35be05011b38d0451a3bd19b5839fa13639"


def literal(archive,key):
    # Object arrays in the pinned fixtures contain one byte literal. The two
    # frame slots reference the same JPEG. Never unpickle upstream data.
    blob=archive.read(key+".npy")
    if not blob.startswith(b"\x93NUMPY\x01\x00"):
        raise ValueError("unexpected fixture header")
    start=10+int.from_bytes(blob[8:10],"little")
    values=[v for _,v,_ in pickletools.genops(blob[start:]) if isinstance(v,bytes) and len(v)>1]
    if len(values)!=1:
        raise ValueError("unexpected object fixture")
    return values[0]


def simulate(runner,fire,first,size,index):
    # Fixed 1280x800 test surface. Stop at the first proposed click, never send it.
    if tuple(size)!=(1280,800):
        raise ValueError("unexpected fixture dimensions")
    left,top,right,bottom=[(840,600,1000,650),(300,600,460,650),(0,0,45,26)][index]
    result=first
    visited=False
    for step in range(10):
        if step:result=runner.run(fire)
        for action in result.actions.tolist():
            x,y,l,r,scroll=action
            x*=size[0]
            y*=size[1]
            inside=left<=x<=right and top<=y<=bottom
            visited |= inside
            if l>=.5 or r>=.5 or abs(scroll)>.5:
                return dict(steps=step+1,entered=visited,first_click_inside=inside and l>=.5 and r<.5,
                            location=[round(x),round(y)])
            fire.states.append(action)
            fire.times.append(fire.times[-1]+1/30)
            del fire.states[0],fire.times[0]
    return dict(steps=10,entered=visited,first_click_inside=None)


def run(source,model,compare=False,stock=False,gestures=False):
    revision=subprocess.check_output(["git","-C",str(source),"rev-parse","HEAD"],text=True).strip()
    if revision!=REVISION or subprocess.check_output(["git","-C",str(source),"status","--porcelain","--","src/server","src/interfaces","tests/server/fixtures"]):
        raise ValueError("use the reviewed clean Dexter checkout")
    with (model/"pretrained_model/model.safetensors").open("rb") as f:
        if hashlib.file_digest(f,"sha256").hexdigest()!=WEIGHTS:
            raise ValueError("unexpected weights")
    os.environ.update(HF_HUB_OFFLINE="1",TRANSFORMERS_OFFLINE="1",TOKENIZERS_PARALLELISM="false")
    sys.path[:0]=[str(source/"src/server"),str(source/"src/interfaces")]
    import mlx.core as mx
    import numpy as np
    import torch
    from PIL import Image
    from dexter_server.mlx_runner import MlxRunner
    from dexter_server.config import CAPTURE_SIZES
    from dexter_server.runner import Fire
    torch.set_num_threads(2)
    fixtures=source/"tests/server/fixtures/parity"
    expected=json.loads((fixtures/"results_mlx.json").read_text())
    if len(expected)!=3:raise ValueError("unexpected fixture count")
    start=time.monotonic()
    runner=MlxRunner.load(model,mx.bfloat16,CAPTURE_SIZES)
    print(json.dumps({"load_s":round(time.monotonic()-start,3),"revision":revision}),flush=True)
    sys.path.insert(0,str(Path(__file__).resolve().parent))
    if gestures:
        from gesture_probe import run_probes
        run_probes(runner)
        return 0  # Successful collection. Each row has an independent task verdict.
    from accelerate_replay import GestureBackbone, compare as benchmark
    original = runner.backbone
    samples=[]
    passed=True
    for i,want in enumerate(expected):
        path=fixtures/f"fire_{i}.npz"
        with zipfile.ZipFile(path) as archive, np.load(path,allow_pickle=False) as raw:
            jpeg=literal(archive,"JPEGS")
            fire=Fire([jpeg,jpeg],raw["STATES"][0].tolist(),raw["OBS_TIMES"][0].tolist(),
                      float(raw["INSTRUCTION_START"][0,0]),literal(archive,"TASK").decode())
        with Image.open(io.BytesIO(jpeg)) as img:size=img.size
        if compare:
            samples.append((fire,size))
            continue
        runner.backbone = original if stock else GestureBackbone(original)
        t=time.monotonic()
        result=runner.run(fire)
        elapsed=time.monotonic()-t
        error=float(np.max(np.abs(np.array(result.pointer_xy)-want["pointer_xy"])*size))
        ok=bool(error<=2 and np.argmax(result.task_status)==np.argmax(want["task_status"])
                and np.array_equal(np.array(result.actions)[:,2:],np.array(want["actions"])[:,2:]))
        passed &= ok
        print(json.dumps(dict(case=i,ms=round(elapsed*1000),max_axis_error_px=round(error,3),parity=ok)),flush=True)
        if ok:
            t=time.monotonic()
            simulated=simulate(runner,fire,result,size,i)
            print(json.dumps(dict(case=i,simulation=simulated,extra_ms=round((time.monotonic()-t)*1000))),flush=True)
    if compare:
        benchmark(runner,samples,simulate)
    return 0 if passed else 1


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source",type=Path)
    parser.add_argument("model",type=Path)
    modes=parser.add_mutually_exclusive_group()
    modes.add_argument("--compare",action="store_true")
    modes.add_argument("--stock",action="store_true")
    modes.add_argument("--gestures",action="store_true",help="probe synthetic grabs, drops and wheel direction")
    args=parser.parse_args()
    sys.exit(run(args.source.resolve(),args.model.resolve(),args.compare,args.stock,args.gestures))
