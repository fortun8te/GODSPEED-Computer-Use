import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT=Path(__file__).resolve().parents[1]/"godspeed-flow.py"
spec=importlib.util.spec_from_file_location("flows",SCRIPT)
flows=importlib.util.module_from_spec(spec)
spec.loader.exec_module(flows)


class SavedFlows(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root=Path(tmp.name)
        self.plan={"app":"Example","pin_window":True,"steps":[{"tool":"click","label":"Display"}],
                   "done_when":{"text":"{{destination}}"}}

    def test_roundtrip(self):
        self.assertFalse(flows.save(self.root,"test/show",self.plan)["executed"])
        with self.assertRaises(FileExistsError):flows.save(self.root,"test/show",self.plan)
        p=flows.read(flows.path_for(self.root,"test/show"))
        self.assertEqual(p,self.plan)
        out=flows.compile_job(p,{"destination":"Panel visible"})
        self.assertTrue(out["strict_background"])
        self.assertEqual(out["done_when"],[{"text":"Panel visible"}])
        self.assertNotIn("Panel visible",json.dumps(p))

    def test_inputs(self):
        for v in [{},{"destination":"{{other}}"},{"destination":"ok"},{"destination":"result","other":"more"}]:
            with self.assertRaises(ValueError):flows.compile_job(self.plan,v)
        for k in ["../bad","test/bad/next","/root","test/."]:
            with self.assertRaises(ValueError):flows.path_for(self.root,k)
        for s in [{"tool":"click","x":1},{"tool":"click","label":"Send"},{"tool":"click","label":"{{input}}"},
                  {"tool":"type_text","text":"private"}]:
            with self.assertRaises(ValueError):flows.validate(dict(self.plan,steps=[s]))

    def test_exact_verified_champion_only(self):
        row=dict(app="Example",goal="Show controls",champion=True,verified=True,version="1",
                 steps=[{}],window={"id":1},params={},failures=0,done_when=[{"text":"Panel visible"}])
        for rows in [[row],[row,row],[dict(row,verified=False)],[dict(row,failures=1)],[dict(row,window=None)],
                     [dict(row,params={"a":"private"})],[dict(row,champion=False)]]:
            (self.root/"recipes.json").write_text(json.dumps(rows))
            match=flows.lookup(self.root,"Example","Show controls")
            self.assertEqual(match is not None,rows==[row])
            self.assertIsNone(flows.lookup(self.root,"Example","Show controls!"))
            self.assertNotIn("steps",match or {})


def canned(terminal=True,delivery="verified",error=False):
    receipt=dict(v=1,tool="batch",status="verified" if terminal else "stopped",terminal=terminal,delivered=True,
                 steps=dict(total=1,completed=1,verified=1),check="verified" if terminal else "unmet",
                 next="none" if terminal else "inspect",summary="Batch finished.")
    return {"content":[{"type":"text","text":"SCREEN TEXT"}],"isError":error,
            "_meta":{"godspeed/receipt":receipt,"godspeed/delivery_state":delivery}}


class RunFlows(unittest.TestCase):
    """The script runs as a child with a temporary HOME and a fake driver."""

    def setUp(self):
        tmp=tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home=Path(tmp.name)
        self.calls=self.home/"calls"
        self.reply=self.home/"reply"
        self.fake=self.home/"fake"
        self.fake.write_text("#!%s\nimport json,sys\nopen(%r,'a').write(json.dumps(sys.argv[1:])+'\\n')\n"
                             "r=json.load(open(%r))\nprint(r['out'])\nsys.exit(r['exit'])\n"
                             %(sys.executable,str(self.calls),str(self.reply)))
        self.fake.chmod(0o700)
        self.answer(canned())
        self.plan={"app":"Example","pin_window":True,"steps":[{"tool":"click","label":"Display"}],
                   "done_when":{"text":"{{destination}}"}}
        flows.save(self.home/".godspeed","test/show",self.plan)

    def answer(self,result,code=0):
        self.reply.write_text(json.dumps({"out":result if isinstance(result,str) else json.dumps(result,indent=2),"exit":code}))

    def flow(self,*args,values=None,opt="1"):
        env=dict(os.environ,HOME=str(self.home),GODSPEED_BIN=str(self.fake))
        env.pop("GODSPEED_FLOW_RUN",None)
        if opt is not None:env["GODSPEED_FLOW_RUN"]=opt
        stdin=json.dumps({"destination":"Panel visible"} if values is None else values)
        return subprocess.run([sys.executable,"-IB",str(SCRIPT),*args],input=stdin,env=env,
                              capture_output=True,text=True,timeout=30)

    def test_terminal_run(self):
        done=self.flow("run","test/show")
        self.assertEqual(done.returncode,0,done.stderr)
        out=json.loads(done.stdout)
        self.assertEqual(out,dict(name="test/show",executed=True,terminal=True,
                                  receipt=canned()["_meta"]["godspeed/receipt"],exit=0))
        self.assertNotIn("SCREEN TEXT",done.stdout+done.stderr)
        calls=self.calls.read_text().splitlines()
        self.assertEqual(len(calls),1)
        argv=json.loads(calls[0])
        self.assertEqual(argv[:3],["call","batch","--args"])
        sent=json.loads(argv[3])
        self.assertIs(sent["strict_background"],True)
        self.assertIs(sent["compact"],True)
        self.assertEqual(sent["done_when"],[{"text":"Panel visible"}])

    def test_rejects_another_tool_or_plan_length(self):
        for change in (dict(tool="handoff"),dict(steps=dict(total=2,completed=2,verified=2))):
            response=canned()
            response["_meta"]["godspeed/receipt"].update(change)
            self.answer(response)
            done=self.flow("run","test/show")
            self.assertEqual(done.returncode,1)
            self.assertIsNone(json.loads(done.stdout)["receipt"])

    def test_not_terminal_fails(self):
        plain={"content":[{"type":"text","text":"Verified SCREEN TEXT"}],"isError":False}
        for result,code,has_receipt,exit_code in [(canned(False),0,True,0),(plain,0,False,0),("not json",0,False,0),
                                                  (canned(error=True),1,False,1),(canned(),1,True,1),
                                                  (canned(delivery="acknowledged"),0,False,0)]:
            self.answer(result,code)
            done=self.flow("run","test/show")
            self.assertEqual(done.returncode,1,done.stderr)
            out=json.loads(done.stdout)
            self.assertEqual((out["terminal"],out["receipt"] is not None,out["exit"]),(False,has_receipt,exit_code))
            self.assertNotIn("SCREEN TEXT",done.stdout+done.stderr)

    def test_refusals_never_spawn(self):
        for opt in (None,"","0","true"):
            done=self.flow("run","test/show",opt=opt)
            self.assertNotEqual(done.returncode,0)
            self.assertIn("GODSPEED_FLOW_RUN",done.stderr)
        self.assertNotEqual(self.flow("run","test/show",values={}).returncode,0)
        bad=dict(self.plan,steps=[{"tool":"click","label":"Send"}])
        (self.home/".godspeed/jobs/test/bad.json").write_text(json.dumps(bad))
        self.assertNotEqual(self.flow("run","test/bad").returncode,0)
        self.assertFalse(self.calls.exists())

    def test_other_subcommands_never_spawn(self):
        for args,values in [(("list",),None),(("candidates",),None),(("save","test/new"),self.plan),
                            (("inspect","test/show"),None),(("prepare","test/show"),None),
                            (("lookup",),{"app":"Example","goal":"Show"})]:
            self.flow(*args,values=values)
        self.assertEqual(self.flow("prepare","test/show").returncode,0)
        self.assertFalse(self.calls.exists())


if __name__=="__main__":
    unittest.main()
