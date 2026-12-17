"""One gesture per cache. Reuse only identical post-preprocessing vision inputs."""
import copy
import numpy as np
import json
import statistics
import time


class GestureBackbone:
    def __init__(self, backbone):
        self.base = backbone
        self.entries = {}
        self.hits = 0

    def __getattr__(self, name):
        return getattr(self.base, name)

    def encode_prefix(self, inputs):
        self.frame = inputs.frame
        try:
            return type(self.base).encode_prefix(self, inputs)
        finally:
            self.frame = None

    def encode_image(self, image):
        # The fovea changes on cursor movement even on a static screen. Keep
        # independent slots so those misses cannot evict the full-frame entry.
        slot = "frame" if image is self.frame else "fovea"
        pixels = np.ascontiguousarray(image.patches)
        shape = (image.height, image.width, pixels.shape, pixels.dtype)
        prior = self.entries.get(slot)
        if prior and prior[0] == shape and np.array_equal(prior[1], pixels.view(np.uint8)):
            self.hits += 1
            return prior[2]
        value = self.base.encode_image(image)
        self.entries[slot] = (shape, pixels.view(np.uint8).copy(), value)
        return value


class Trace:
    def __init__(self, runner):
        self.runner = runner
        self.results = []
        self.times = []

    def run(self, fire):
        t = time.perf_counter()
        out = self.runner.run(fire)
        self.times.append(1000*(time.perf_counter()-t))
        self.results.append((out.actions.tobytes(),tuple(out.pointer_xy),tuple(out.task_status)))
        return out


def compare(runner, fixtures, simulate):
    base = runner.backbone
    reference = {}
    totals = {"stock":[], "reuse":[]}
    hits = 0
    for index,(original,size) in enumerate(fixtures):
        fire = copy.deepcopy(original)
        simulate(runner,fire,runner.run(fire),size,index)
    for mode in ("stock","reuse","reuse","stock"):
        for i,(original,size) in enumerate(fixtures):
            fire = copy.deepcopy(original)
            trace = Trace(runner)
            try:
                if mode=="reuse":
                    runner.backbone = GestureBackbone(base)
                result = simulate(trace,fire,trace.run(fire),size,i)
                if mode=="reuse":
                    hits += runner.backbone.hits
            finally:
                runner.backbone = base
            if result["first_click_inside"] is not True or trace.results != reference.setdefault(i,trace.results):
                raise ValueError(f"trajectory mismatch on {i} in {mode}")
            totals[mode].append(sum(trace.times))
            print(json.dumps(dict(mode=mode,case=i,steps=len(trace.times),ms=trace.times)),flush=True)
    print(json.dumps(dict(median_ms={k:statistics.median(v) for k,v in totals.items()},
                          total_ms={k:sum(v) for k,v in totals.items()},image_hits=hits,exact=True)),flush=True)
