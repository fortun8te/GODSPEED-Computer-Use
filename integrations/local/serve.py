"""Install beside the local MLX helper. Keep its admission lock, limits and idle cleanup."""
import hashlib
import json
import os
import re
from pathlib import Path
import sys
import threading
import time
HERE = Path(__file__).resolve().parent
sys.path.insert(0,str(HERE))
from ranker import MODELS, ROOT, SECRET, abstain, blocked, eligible, fingerprint, pack, score, shortlist
from select_model import evaluate, pick


def policy(folder):
    reports = []
    for name in MODELS:
        try:
            runs = [json.loads((folder/f"{name}-{suffix}.json").read_text()) for suffix in "ab"]
            reports.append(evaluate(name,runs))
        except (OSError,ValueError,TypeError,KeyError,IndexError,OverflowError):
            continue
    return reports, pick(reports)


class Router:
    def __init__(self, stock, reports, selected, preference="auto"):
        self.stock = stock
        self.original = stock.choose
        self.preference = preference
        self.winner = selected if preference == "auto" else pick([r for r in reports if r["name"]==preference])
        self.last = "idle"
        self.counts = {}
        self.signature = None
        # The stock service serializes choose() under its inference lock.
        # Cache only model scores, never a dispatch decision or observed success.
        self.recent = {}
        self.cache_hits = 0

    def health(self):
        return dict(ok=True, runtime="mlx", loaded=sorted(self.stock.models), selector=1,
                    preference=self.preference, selected=self.winner and self.winner["name"],
                    last_route=self.last, route_counts=self.counts.copy(),
                    score_cache_hits=self.cache_hits, cached_scores=len(self.recent))

    def compact(self, now, wall, standalone=False):
        """Under the inference lock, expire scores and release redundant weights."""
        self.recent = {key: value for key, value in self.recent.items()
                       if 0 <= now - value[0] < 8}
        stock = self.stock
        keys = set(stock.models) & (set(MODELS) | {"d1", "lfm"})
        if not keys:
            return
        newest = max(keys, key=lambda k: stock.last_used.get(k, 0))
        freed = False
        for key in keys:
            # Leave the last active model to the stock idle/restart policy.
            if key == newest and not standalone:
                continue
            age = wall - stock.last_used.get(key, 0)
            if age >= (60 if key == newest else 15):
                del stock.models[key]
                stock.last_used.pop(key, None)
                freed = True
        if freed:
            stock.clear_cache()

    def maintain(self, standalone):
        while True:
            time.sleep(2)
            if self.stock.lock.acquire(blocking=False):
                try:
                    self.compact(time.monotonic(), time.time(), standalone)
                finally:
                    self.stock.lock.release()

    def verify(self):
        if not self.winner:
            return False
        path = ROOT/MODELS[self.winner["name"]]
        before = self.identity(path)
        if fingerprint(path) != self.winner["sha256"] or before != self.identity(path):
            return False
        self.signature = before
        return True

    @staticmethod
    def identity(path):
        return sorted((p.name,st.st_ino,st.st_size,st.st_mtime_ns) for p in path.iterdir()
                      if p.suffix in {".json",".safetensors",".jinja"} for st in [p.stat()])

    def choose(self, body):
        self.last = "invalid"
        try:
            return self._choose(body)
        finally:
            self.counts[self.last] = self.counts.get(self.last,0)+1

    def _stock(self, body):
        self.last = "stock"
        code, result = self.original(body)
        return code,dict(result,model="stock")

    def _choose(self, body):
        if not isinstance(body,dict):
            return 400,{"error":"invalid choice input"}
        options = body.get("options")
        # GroundingCascade uses decimal AX record indices, not handoff option letters.
        if isinstance(options,list) and 1 <= len(options) <= 14 and all(
                isinstance(o,dict) and isinstance(o.get("id"),str) and re.fullmatch("[0-9]{1,10}",o["id"])
                and isinstance(o.get("text"),str) and o["text"].strip() for o in options):
            ids = [o["id"] for o in options]
            if len(set(ids))!=len(ids):
                return 400,{"error":"duplicate index"}
            if SECRET.search(str(body)):
                self.last = "abstain"
                return 200,{"probs":abstain(ids),"model":"guard","best":"none","ms":0}
            return self._stock(body)
        try:
            ids, _, _ = packed = pack(body)
        except (ValueError,TypeError,AttributeError):
            return 400,{"error":"invalid choice input"}
        narrowed = shortlist(body)
        if blocked(body) or not narrowed:
            self.last = "abstain"
            return 200,{"probs":abstain(ids),"model":"guard","best":"none","ms":0}
        stock = self.stock
        if not eligible(body):
            return self._stock(body)
        if not self.winner:
            self.last = "unavailable"
            return 422,{"error":"no qualified local ranker"}
        name = self.winner["name"]
        start = time.monotonic()
        directory = ROOT/MODELS[name]
        key = "d1" if name=="d1-8" and Path(stock.D1_PATH)==directory else name
        try:
            if (self.signature is None and not self.verify()) or self.identity(directory) != self.signature:
                self.last = "changed"
                return 409,{"error":"checkpoint changed, re-evaluate"}
            digest = hashlib.sha256(json.dumps(body,sort_keys=True,allow_nan=False).encode()).digest()
            cached = self.recent.get(digest)
            if cached and 0 <= start - cached[0] < 8:
                self.cache_hits += 1
                self.last = name
                return 200,dict(model=name,probs=cached[1].copy(),best=max(cached[1],key=cached[1].get),
                                ms=0,cached=True)
            if key not in stock.models:
                stock.models[key] = stock.load(str(directory))
            stock.last_used[key] = time.time()
            probs = score(stock.models[key][0],pack(narrowed) if narrowed is not body else packed)
            for ident in ids:
                probs.setdefault(ident,0.0)
            if len(self.recent) >= 32:
                self.recent.pop(next(iter(self.recent)))
            self.recent[digest]=(time.monotonic(),probs.copy())
        except Exception:
            self.last = "unavailable"
            return 500,{"error":"invalid or unavailable local ranker"}
        self.last = name
        return 200,dict(model=name,probs=probs,best=max(probs,key=probs.get),ms=round(1000*(time.monotonic()-start)))


def main():
    os.environ.update(HF_HUB_OFFLINE="1",TRANSFORMERS_OFFLINE="1")
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument("--standalone", action="store_true")
    parser.add_argument("--port", type=int)
    args = parser.parse_args()
    if args.standalone:
        from standalone import Backend, server
        stock = Backend()
    else:
        if args.port is not None:
            parser.error("--port requires --standalone")
        sys.path.append(str(Path.home()/".ocu-referee"))
        import server_mlx as stock
    try:
        reports,selected = policy(HERE/"measurements")
    except (OSError,ValueError,TypeError,KeyError,IndexError):
        reports,selected = [],None
    router = Router(stock,reports,selected,os.environ.get("GODSPEED_RANKER","auto"))
    try:
        if not router.verify():
            router.winner = None
    except OSError:
        router.winner = None
    if args.standalone and not router.winner:
        parser.error("no verified checkpoint in this stage")
    threading.Thread(target=router.maintain, args=(args.standalone,), daemon=True).start()
    if args.standalone:
        with server(router, 8766 if args.port is None else args.port) as httpd:
            print(httpd.server_port, flush=True)
            httpd.serve_forever()
        return
    stock.choose = router.choose
    original_decide = stock.decide

    def protected_decide(body,log=True):
        if SECRET.search(str(body)):
            return {"label":"look_again","confidence":0.0,"ms":0,"model":"guard"}
        return original_decide(body,log=log)

    stock.decide = protected_decide

    class Handler(stock.Handler):
        def do_GET(self):
            if self.path != "/health":
                return super().do_GET()
            self.reply(200, dict(router.health(), d1=stock.D1_PATH, lfm=stock.LFM_PATH))
    threading.Thread(target=stock.janitor,daemon=True).start()
    stock.ThreadingHTTPServer(("127.0.0.1",stock.PORT),Handler).serve_forever()


if __name__=="__main__":
    main()
