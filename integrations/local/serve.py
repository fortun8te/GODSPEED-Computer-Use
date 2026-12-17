"""Install beside the local MLX helper. Keep its admission lock, limits and idle cleanup."""
import json
import os
from pathlib import Path
import sys
import threading
import time
HERE = Path(__file__).resolve().parent
sys.path.insert(0,str(HERE))
from ranker import MODELS, ROOT, SECRET, abstain, blocked, eligible, fingerprint, pack, score
from select_model import evaluate, pick


def policy(folder):
    reports = []
    for name in MODELS:
        runs = [json.loads((folder/f"{name}-{suffix}.json").read_text()) for suffix in "ab"]
        reports.append(evaluate(name,runs))
    return reports, pick(reports)


class Router:
    def __init__(self, stock, reports, selected, preference="auto"):
        self.stock = stock
        self.original = stock.choose
        self.preference = preference
        self.winner = selected if preference == "auto" else pick([r for r in reports if r["name"]==preference])
        self.last = "idle"

    def choose(self, body):
        try:
            ids, _, _ = packed = pack(body)
        except (ValueError,TypeError,AttributeError):
            return 400,{"error":"invalid choice input"}
        if blocked(body):
            self.last = "abstain"
            return 200,{"probs":abstain(ids),"model":"guard","best":"none","ms":0}
        stock = self.stock
        if not eligible(body):
            for key in MODELS:
                if key in stock.models:
                    del stock.models[key]
                    stock.last_used.pop(key,None)
                    stock.clear_cache()
            self.last = "stock"
            code, result = self.original(body)
            return code,dict(result,model="stock")
        if not self.winner:
            self.last = "unavailable"
            return 503,{"error":"no qualified local ranker"}
        name = self.winner["name"]
        start = time.monotonic()
        directory = ROOT/MODELS[name]
        key = "d1" if name=="d1-8" and Path(stock.D1_PATH)==directory else name
        try:
            if key not in stock.models:
                if fingerprint(directory) != self.winner["sha256"]:
                    self.last = "changed"
                    return 503,{"error":"checkpoint changed, re-evaluate"}
                if key != "d1" and "d1" in stock.models:
                    del stock.models["d1"]
                    stock.last_used.pop("d1",None)
                    stock.clear_cache()
                stock.models[key] = stock.load(str(directory))
            stock.last_used[key] = time.time()
            probs = score(stock.models[key][0],packed)
        except Exception:
            self.last = "unavailable"
            return 503,{"error":"invalid or unavailable local ranker"}
        self.last = name
        return 200,dict(model=name,probs=probs,best=max(probs,key=probs.get),ms=round(1000*(time.monotonic()-start)))


def main():
    os.environ.update(HF_HUB_OFFLINE="1",TRANSFORMERS_OFFLINE="1")
    sys.path.append(str(Path.home()/".ocu-referee"))
    import server_mlx as stock
    try:
        reports,selected = policy(HERE/"measurements")
    except (OSError,ValueError,TypeError,KeyError,IndexError):
        reports,selected = [],None
    router = Router(stock,reports,selected,os.environ.get("GODSPEED_RANKER","auto"))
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
            self.reply(200,dict(ok=True,runtime="mlx",loaded=sorted(stock.models),d1=stock.D1_PATH,lfm=stock.LFM_PATH,
                                selector=1,preference=router.preference,selected=router.winner and router.winner["name"],
                                last_route=router.last))
    threading.Thread(target=stock.janitor,daemon=True).start()
    stock.ThreadingHTTPServer(("127.0.0.1",stock.PORT),Handler).serve_forever()


if __name__=="__main__":
    main()
