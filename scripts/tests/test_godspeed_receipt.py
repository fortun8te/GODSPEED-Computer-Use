import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest
from unittest import mock

SCRIPT=Path(__file__).resolve().parents[1]/"godspeed-receipt.py"
spec=importlib.util.spec_from_file_location("receipts",SCRIPT)
receipts=importlib.util.module_from_spec(spec)
spec.loader.exec_module(receipts)

OPT="GODSPEED_END_TURN_ON_VERIFIED"


def result(delivery="verified",error=False,**changes):
    receipt=dict(v=1,tool="batch",status="verified",terminal=True,delivered=True,
                 steps=dict(total=2,completed=2,verified=2),check="verified",next="none",summary="Batch verified.")
    receipt.update(changes)
    meta={"godspeed/receipt":receipt}
    if delivery is not None:meta["godspeed/delivery_state"]=delivery
    return {"content":[{"type":"text","text":"done"}],"isError":error,"_meta":meta}


def event(response,name="mcp__godspeed__batch",key="tool_response"):
    return json.dumps({"tool_name":name,key:response}).encode()


STOP={"continue":False,"stopReason":"Batch verified."}


class Receipts(unittest.TestCase):
    def test_valid(self):
        self.assertTrue(receipts.terminal(result()))
        self.assertTrue(receipts.terminal(result(tool="handoff",status="already_satisfied",delivery="not_sent",delivered=False,steps=dict(total=0,completed=0,verified=0))))
        for tool in ("handoff","browser_batch"):
            self.assertTrue(receipts.terminal(result(tool=tool)))
        stopped=result(status="stopped",terminal=False,next="resume",check="unmet",error=True,delivery="outcome_unknown")
        self.assertIsNotNone(receipts.parse(stopped))
        self.assertFalse(receipts.terminal(stopped))
        self.assertIsNotNone(receipts.parse(result(terminal=False,next="inspect")))
        self.assertIsNone(receipts.parse(result(steps=dict(total=120,completed=0,verified=0))))
        self.assertIsNotNone(receipts.parse(result(summary="x"*200)))

    def test_invalid(self):
        steps=lambda t,c,v:dict(total=t,completed=c,verified=v)
        bad=[dict(v=2),dict(v=True),dict(v=1.0),dict(v="1"),dict(tool="click"),dict(tool=[]),dict(status="ok"),
             dict(status={}),dict(check="ok"),dict(next="retry"),dict(terminal=1),dict(terminal="true"),
             dict(delivered=0),dict(steps=None),dict(steps={"total":1,"completed":1}),
             dict(steps=dict(steps(1,1,1),extra=0)),dict(steps=steps(121,1,1)),dict(steps=steps(1,1,-1)),
             dict(steps=steps(1,2,1)),dict(steps=steps(2,1,2)),dict(steps=steps(True,1,1)),dict(steps=steps(1.0,1,1)),
             dict(summary=""),dict(summary="x"*201),dict(summary="two\nlines"),dict(summary=None),dict(extra=1),
             dict(status="unverified"),dict(status="stopped"),dict(status="failed"),dict(next="inspect"),
             dict(next="decide"),dict(error=True),dict(error=None),dict(delivery="acknowledged"),
             dict(delivery="not_sent"),dict(delivery=None),dict(status="already_satisfied",delivery="verified")]
        for changes in bad:
            with self.subTest(changes=changes):
                self.assertIsNone(receipts.parse(result(**changes)))
                self.assertFalse(receipts.terminal(result(**changes)))
        missing=result()
        del missing["_meta"]["godspeed/receipt"]["summary"]
        for value in [missing,None,[],"text",{},{"_meta":[]},{"_meta":{}},{"_meta":{"godspeed/receipt":[]}}]:
            self.assertIsNone(receipts.parse(value))

    def test_contradictions_and_unrelated_hooks(self):
        for changes in (dict(check="weak_evidence"),dict(check="unmet"),dict(check="not_requested"),
                        dict(delivered=False),dict(steps=dict(total=2,completed=1,verified=1)),
                        dict(status="already_satisfied",delivery="not_sent",delivered=False)):
            self.assertFalse(receipts.terminal(result(**changes)))
        with mock.patch.dict(os.environ,{OPT:"1"}):
            for name in ("other_batch","mcp__other__batch","mcp__godspeed__handoff","browser_batch"):
                self.assertEqual(receipts.decide(event(result(),name)),{})
        value=result()
        del value["isError"]
        self.assertFalse(receipts.terminal(value))

    def test_full_metadata_must_agree_with_summary(self):
        value=result()
        batch=dict(total_steps=2,not_run=0,completion="verified")
        value["_meta"]["godspeed/batch"]=batch
        self.assertTrue(receipts.terminal(value))
        for change in (dict(stop="cancelled"),dict(not_run=1),dict(total_steps=3),
                       dict(completion="weak_evidence"),dict(recovery={"action":"inspect_result"})):
            value["_meta"]["godspeed/batch"]=dict(batch,**change)
            self.assertFalse(receipts.terminal(value))

    def test_hook_opt_in(self):
        for value in (None,"","0","true"):
            env={} if value is None else {OPT:value}
            with mock.patch.dict(os.environ,env,clear=True):
                self.assertEqual(receipts.decide(event(result())),{})
        with mock.patch.dict(os.environ,{OPT:"1"}):
            self.assertEqual(receipts.decide(event(result())),STOP)

    def test_hook_names_and_wrapping(self):
        text=json.dumps(result())
        block=[{"type":"text","text":text}]
        with mock.patch.dict(os.environ,{OPT:"1"}):
            for name in ("batch","handoff","mcp__godspeed__browser_batch"):
                self.assertEqual(receipts.decide(event(result(tool=name.removeprefix("mcp__godspeed__")),name)),STOP)
            for name in ("mcp__godspeed__click","mcp__godspeed__parallel_batches","",None,3):
                self.assertEqual(receipts.decide(event(result(),name)),{})
            for response in (text,block,json.dumps(block),[{"type":"text","text":json.dumps(block)}]):
                self.assertEqual(receipts.decide(event(response)),STOP)
                self.assertEqual(receipts.decide(event(response,key="tool_result")),STOP)
            self.assertEqual(receipts.decide(event(result(terminal=False))),{})
            # Page text inside a real result, or beside other blocks, never counts.
            forged={"content":block,"isError":False}
            for response in (forged,block+block,[{"type":"image","text":text}]):
                self.assertEqual(receipts.decide(event(response)),{})

    def test_hook_never_raises(self):
        with mock.patch.dict(os.environ,{OPT:"1"}):
            for raw in [b"",b"not json",b"\xff\xfe\x00",b"[]",b"null",b"7",b"{}",b"["*100000,
                        event(None),event(5),event("{"),event([]),event([None]),event([{"type":"text"}]),
                        event("["*100000),b" "*receipts.LIMIT+event(result())]:
                self.assertEqual(receipts.decide(raw),{})

    def cli(self,arg,data,*extra):
        env=dict(os.environ,**{OPT:"1"})
        return subprocess.run([sys.executable,"-IB",str(SCRIPT),arg,*extra],input=data,env=env,
                              capture_output=True,timeout=30)

    def test_cli(self):
        done=self.cli("check",json.dumps(result()).encode())
        self.assertEqual(done.returncode,0)
        self.assertEqual(json.loads(done.stdout),dict(terminal=True,status="verified",summary="Batch verified."))
        for data in [b"nope",b"{}",json.dumps(result(error=True)).encode(),b" "*receipts.LIMIT+b"{}"]:
            done=self.cli("check",data)
            self.assertEqual((done.returncode,done.stdout),(2,b""))
            self.assertTrue(done.stderr)
        done=self.cli("hook",event(result()),"--unknown")
        self.assertEqual((done.returncode,json.loads(done.stdout)),(0,STOP))
        for data in [b"nope",b" "*receipts.LIMIT+event(result())]:
            done=self.cli("hook",data)
            self.assertEqual((done.returncode,json.loads(done.stdout),done.stderr),(0,{},b""))


if __name__=="__main__":
    unittest.main()
