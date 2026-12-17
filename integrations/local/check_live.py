"""Verify helper HTTP behavior with fictional settings panels. Never drives the desktop."""
from pathlib import Path
import http.client,json,sys,time
sys.path.insert(0,str(Path(__file__).resolve().parent))
from measure import cases
from ranker import decide


def request(port,path,body=None):
    connection=http.client.HTTPConnection("127.0.0.1",port,timeout=10)
    try:
        connection.request("POST" if body else "GET",path,json.dumps(body) if body else None)
        response=connection.getresponse()
        data=json.loads(response.read())
        if response.status!=200:
            raise RuntimeError((response.status,data))
        return data
    finally:
        connection.close()


def check(port):
    health=request(port,"/health")
    name=health["selected"]
    assert health["selector"]==1 and name
    print("Selected",name,flush=True)
    for index,(split,body,expected) in enumerate(cases()):
        if split!="audit": continue
        result=request(port,"/choose",body)
        answer=decide(result["probs"])
        assert answer==expected,(index,result)
        assert result["model"]==("guard" if expected=="none" else name), (index,result)
    body=list(cases())[0][1]
    result=request(port,"/choose",dict(body,screen="api_key=synthetic"))
    assert result["model"]=="guard" and result["best"]=="none"
    assert request(port,"/decide",{"goal":"token=synthetic"})["model"]=="guard"
    print("14 audit cases and 2 secret vetoes passed",flush=True)
    assert request(port,"/choose",dict(body,history="First pane already opened"))["model"]=="stock"
    print("History kept stock route",request(port,"/health")["loaded"])


if __name__=="__main__":
    check(int(sys.argv[1]))
