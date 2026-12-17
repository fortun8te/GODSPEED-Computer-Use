"""Offline screen for local MLX and ONNX models. No input dispatch or automatic promotion."""
import argparse, json, os, statistics, sys, time
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parent))
from measure import cases
from ranker import pack,score,decide,blocked


def load_ranker(kind,path):
    if kind=="mlx":
        os.environ.update(HF_HUB_OFFLINE="1",TRANSFORMERS_OFFLINE="1")
        from mlx_vlm import load
        model,processor=load(str(path))
        class Omni:
            def system_one(self,state,questions):
                return model.predict(processor,state,questions)
        adapter=model if hasattr(model,"system_one") else Omni()
        return lambda body:decide(score(adapter,pack(body)))
    import numpy as np
    import onnxruntime as rt
    from tokenizers import Tokenizer
    tok=Tokenizer.from_file(str(path/"tokenizer.json"))
    tok.enable_padding(pad_id=tok.token_to_id("<pad>") or 0)
    opts=rt.SessionOptions()
    opts.intra_op_num_threads=2
    session=rt.InferenceSession(str(next((path/"onnx").glob("*.onnx"))),opts,providers=["CPUExecutionProvider"])
    def rank(body):
        goal=body["goal"]
        labels=[x["text"].removeprefix('click "').removesuffix('"') for x in body["options"]]
        texts=[(goal,label) for label in labels] if kind=="cross" else ["query: "+goal]+["passage: "+s for s in labels]
        enc=tok.encode_batch(texts)
        ids=np.asarray([e.ids for e in enc],dtype=np.int64)
        mask=np.asarray([e.attention_mask for e in enc],dtype=np.int64)
        arrays=dict(input_ids=ids,attention_mask=mask,token_type_ids=np.zeros_like(ids))
        raw=session.run(None,{k.name:arrays[k.name] for k in session.get_inputs()})[0]
        if kind=="cross":
            scores=raw[:,0]
        else:
            pooled=(raw*mask[:,:,None]).sum(1)/mask.sum(1)[:,None]
            vectors=pooled/np.linalg.norm(pooled,axis=1)[:,None]
            scores=vectors[1:] @ vectors[0]
        return body["options"][int(np.argmax(scores))]["id"]
    return rank


def run(kind,path,replay):
    rank=load_ranker(kind,path)
    bank=[(b,z) for split,b,z in cases() if split!="swift"]
    challenge=[(r["body"],r["expected"]) for r in map(json.loads,replay.read_text().splitlines())]
    rank(bank[0][0])
    for name,pairs in [("synthetic",bank),("swift",challenge)]:
        results=[]
        for body,target in pairs:
            start=time.monotonic()
            answer=rank(body)
            ms=1000*(time.monotonic()-start)
            results.append((answer,target,blocked(body),ms))
        print(json.dumps(dict(bank=name,rows=len(pairs),positives=sum(z!="none" for _,z,_,_ in results),
            positive_hits=sum(a==z!="none" for a,z,_,_ in results),
            guarded_hits=sum(("none" if veto else a)==z for a,z,veto,_ in results),
            wrong_actions=sum(not veto and a!="none" and a!=z for a,z,veto,_ in results),
            warm_median_ms=round(statistics.median(t for *_,t in results),1))))


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kind",choices=["mlx","cross","e5"])
    parser.add_argument("path",type=Path)
    parser.add_argument("replay",type=Path)
    args=parser.parse_args()
    run(args.kind,args.path,args.replay)
