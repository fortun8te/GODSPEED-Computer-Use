"""Explicit synthetic benchmark setup. Download only files in the local digest manifest."""
import hashlib
from pathlib import Path
import subprocess
import sys

AUDIO = "https://raw.githubusercontent.com/FluidInference/FluidAudio/87a39dfe4068fef0f1c69bfe704b2b3ef4fbc5bc/"
USE = "https://raw.githubusercontent.com/FluidInference/FluidUse/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9/"
MODEL = "https://huggingface.co/FluidInference/cua-s1-forms-coreml/resolve/8e18ee41083f251b2fc3641ebf2671eab19a1650/"
DATA = "https://huggingface.co/datasets/cua-ai/cua-s1-forms/resolve/8273f34778b99ac2e12d9f6e7d57dad99ae20845/"


def url(name):
    if name.startswith("FluidAudio/"):
        return AUDIO + name.split("/", 1)[1]
    if name.startswith("FluidUse/"):
        return USE + name.split("/", 1)[1]
    return (DATA if name == "test.jsonl" else MODEL) + name


def fetch(root):
    for line in Path(__file__).with_name("forms.sha256").read_text().splitlines():
        digest, name = line.split()
        destination = root / name
        if destination.exists():
            if hashlib.sha256(destination.read_bytes()).hexdigest() != digest:
                raise RuntimeError(f"Existing file differs, refusing to overwrite {name}")
            continue
        data = subprocess.check_output(["/usr/bin/curl", "-q", "--proto", "=https", "--max-time", "180",
                                        "--retry", "2", "-fsSL", url(name)])
        if hashlib.sha256(data).hexdigest() != digest:
            raise RuntimeError(f"Wrong SHA-256 for {name}")
        destination.parent.mkdir(exist_ok=True, parents=True)
        with destination.open("xb") as target:
            target.write(data)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Pass one isolated working directory.")
    fetch(Path(sys.argv[1]))
