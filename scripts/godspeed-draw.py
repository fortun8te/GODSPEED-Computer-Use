#!/usr/bin/env python3
"""Create an editable, local SVG from the same bounded pen paths as Godspeed's canvas tool."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import sys
import tempfile
from xml.etree import ElementTree

HERE = Path(__file__).resolve().parent
SOURCE = HERE/"godspeed_surface.py" if (HERE/"godspeed_surface.py").is_file() else HERE.parent/"integrations/ardia/godspeed_surface.py"
spec = importlib.util.spec_from_file_location("godspeed_surface", SOURCE)
surface = importlib.util.module_from_spec(spec)
spec.loader.exec_module(surface)

SVG = "http://www.w3.org/2000/svg"


def render(plan, color="#163f49", width=6):
    if not re.fullmatch("#[a-fA-F0-9]{6}",color) or type(width) is not int or not 1<=width<=60:
        raise ValueError
    if not isinstance(plan,dict) or set(plan) - {"shape","path","region"}:
        raise ValueError
    request = surface.validate({"action":"draw",**plan})
    x,y,w,h = request["region"]
    size = min(w,h)
    scale = size/1000
    root = ElementTree.Element("svg",xmlns=SVG,viewBox="0 0 1000 1000",width="1000",height="1000")
    pen = ElementTree.SubElement(root,"g",{
        "fill":"none","stroke":color,"stroke-width":str(width),"stroke-linejoin":"round","stroke-linecap":"round",
        "transform":f"translate({x+(w-size)/2:g} {y+(h-size)/2:g}) scale({scale:g})",
    })
    # Use the validated absolute commands, retaining the original curves for editing.
    path = surface.SHAPES[plan["shape"]] if "shape" in plan else plan["path"]
    lines = []
    for token in surface._coordinates(path):
        if token=="M":
            lines.append([])
        lines[-1].append(token if isinstance(token,str) else f"{token:.3f}".rstrip("0").rstrip("."))
    if len(lines)!=len(request["strokes"]):
        raise ValueError
    for index,line in enumerate(lines,1):
        ElementTree.SubElement(pen,"path", id=f"stroke-{index}",d=" ".join(line))
    return ElementTree.tostring(root,encoding="utf-8",xml_declaration=True),len(lines)


def write(path, data):
    if path.suffix.lower()!=".svg" or not path.parent.is_dir() or path.parent.is_symlink():
        raise ValueError
    with tempfile.NamedTemporaryFile(dir=path.parent) as tmp:
        tmp.write(data)
        tmp.flush()
        os.fsync(tmp.fileno())
        os.link(tmp.name, path)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("output",type=Path,help="new .svg file")
    p.add_argument("--shape",choices=sorted(surface.SHAPES),help="otherwise supply a JSON shape or path on stdin")
    p.add_argument("--color",default="#163f49")
    p.add_argument("--width",type=int,default=6)
    args=p.parse_args()
    try:
        if args.shape:
            plan={"shape":args.shape}
        else:
            raw=sys.stdin.buffer.read(16385)
            if len(raw)>16384:
                raise ValueError
            plan=json.loads(raw)
        data,n=render(plan,args.color,args.width)
        write(args.output,data)
        if args.output.read_bytes()!=data:
            raise ValueError
        print(json.dumps({"svg":True,"strokes":n,"bytes":len(data)}))
        return 0
    except (OSError,ValueError,TypeError,KeyError,RecursionError,OverflowError):
        print("Could not write a new SVG. Check the pen path and choose an unused output name.",file=sys.stderr)
        return 1


if __name__=="__main__":
    sys.exit(main())
