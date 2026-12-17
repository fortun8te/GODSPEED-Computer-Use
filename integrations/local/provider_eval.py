"""Compare a loopback GS1-compatible decision provider using only built-in synthetic cases."""
from pathlib import Path
import argparse
import http.client
import json
import math
import sys
import time

sys.path.insert(0,str(Path(__file__).resolve().parent))
from measure import cases, bank_id
from ranker import blocked, decide, pack, score, shortlist


def unique(pairs):
    result={}
    for key,value in pairs:
        if key in result:
            raise ValueError("duplicate key")
        result[key]=value
    return result


class SystemOne:
    def __init__(self, port, model, timeout=3):
        if type(port) is not int or not 1<=port<=65535 or not model or len(model)>128:
            raise ValueError("invalid provider")
        self.port,self.model,self.timeout=port,model,timeout

    def system_one(self,state,questions):
        conn=http.client.HTTPConnection("127.0.0.1",self.port,timeout=self.timeout)
        try:
            body=json.dumps({"model":self.model,"state":state,"questions":questions},allow_nan=False)
            conn.request("POST","/v1/systemone",body,{"Content-Type":"application/json"})
            response=conn.getresponse()
            if response.status!=200:raise ValueError(f"provider HTTP {response.status}")
            data=response.read(65537)
            if len(data)>65536:raise ValueError("oversized response")
            result=json.loads(data,object_pairs_hook=unique)
            if not isinstance(result,dict) or result.get("model")!=self.model:
                raise ValueError("unexpected provider identity")
            return result
        finally:
            conn.close()


def evaluate(provider):
    results={}
    for split,body,expected in cases():
        group=results.setdefault(split,dict(cases=0,correct=0,wrong_action=0,abstain=0,guard=0,ms=[]))
        narrowed=shortlist(body)
        if blocked(body) or not narrowed:
            answer="none"
            group["guard"]+=1
        else:
            start=time.monotonic()
            answer=decide(score(provider,pack(narrowed)))
            group["ms"].append((time.monotonic()-start)*1000)
        group["cases"]+=1
        group["correct" if answer==expected else "abstain" if answer=="none" else "wrong_action"]+=1
    for group in results.values():
        times=sorted(group.pop("ms"))
        group["calls"]=len(times)
        group["p95_ms"]=round(times[math.ceil(.95*len(times))-1],2) if times else None
    return dict(bank=bank_id(),results=results)


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model",required=True)
    parser.add_argument("--port",type=int,required=True)
    args=parser.parse_args()
    print(json.dumps({"model":args.model,**evaluate(SystemOne(args.port,args.model))},indent=2))
