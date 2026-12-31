"""No device, native application, or network access."""
from pathlib import Path
from types import SimpleNamespace
import json
import os
import subprocess
import shutil
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0,str(Path(__file__).resolve().parents[2]/"integrations/ardia"))
import godspeed_cua as cua
import godspeed_metrics as metrics
import godspeed_paths as paths


def job(tool, **args):
    return SimpleNamespace(tool=tool,args=args,started=time.monotonic(),deadline=time.monotonic()+3,stopped=lambda:False)


class Bridge(unittest.TestCase):
    def setUp(self):
        self.args = dict(pid=51,window_id=77,checks=[{"label_contains":"Example","enabled":True}])

    def test_only_exact_window_no_mutations(self):
        args = cua.request(self.args)
        self.assertEqual(args,dict(pid=51,window_id=77,expect=[{"element":{
            "selector":{"label_contains":"Example"},"enabled":True,"exists":True}}],
            include_screenshot=False,stable_samples=2,timeout_ms=650))
        for bad in [dict(pid=True),dict(window_id=0),dict(checks=[]),dict(checks=[{}]),
                    dict(checks=self.args["checks"]*9),dict(include_screenshot=True),dict(tool="click"),
                    dict(checks=[dict(label_contains="x",value_equals="secret")]),
                    dict(checks=[dict(label_contains="x",enabled=1)]),dict(session="foo")]:
            with self.assertRaises(ValueError):
                cua.request({**self.args,**bad})

    def test_unstable_incomplete_and_error_results_are_not_proof(self):
        item = dict(index=0,status="satisfied",observed_json="secret")
        ok = dict(status="satisfied",samples=2,stable=True,predicates=[item])
        self.assertEqual(cua.verdict(dict(structuredContent=ok),1),
                         dict(status="satisfied",samples=2,checks=["satisfied"]))
        for diff in [dict(samples=True),dict(samples=1),dict(stable=False),dict(stable=1),
                     dict(predicates=[dict(item,index=1)]),dict(predicates=[]),
                     dict(predicates=[dict(item,status="unknown")])]:
            with self.assertRaises(ValueError):
                cua.verdict(dict(structuredContent={**ok,**diff}),1)
        with self.assertRaises(ValueError):
            cua.verdict(dict(structuredContent=ok,isError=True),1)

    def test_checked_window_uses_one_read_and_never_replays(self):
        for state in ("unknown","unsatisfied","satisfied"):
            bridge = cua.Verifier()
            item = dict(status=state,index=0,observed_json="secret")
            response = dict(structuredContent=dict(status=state,stable=state=="satisfied",samples=2,predicates=[item]))
            with patch.object(bridge,"_identity",return_value=1), patch.object(bridge,"_start"), \
                 patch.object(bridge,"_rpc",return_value=response) as rpc:
                call = job("cua_verify",**self.args)
                try:
                    result = bridge.check(call,paths.reply)
                    self.assertEqual(result["isError"],state!="satisfied")
                    self.assertNotIn("secret",str(result))
                    rpc.assert_called_once_with(call,"tools/call",{"name":"verify_state","arguments":cua.request(self.args)})
                finally:
                    bridge.close()

    def test_cancel_never_reports_late_success(self):
        bridge = cua.Verifier()
        call = job("cua_verify",**self.args)
        call.stopped = lambda:True
        with patch.object(bridge,"_identity",return_value=1), patch.object(bridge,"_start"), patch.object(subprocess,"Popen") as start:
            self.assertTrue(bridge.check(call,paths.reply)["isError"])
            start.assert_not_called()

    def test_one_received_tree_answers_many_labels(self):
        args = dict(mode="run",steps=[{"tap":"A","expect":"B"}],labels=["B","C","D"],timings=True)
        counters = {name:1 for name in metrics.COUNTERS}
        response = dict(ok=True,outcome="done",inputs_sent=1,elapsed_ms=100,
                        ax_counts={**counters,"private":"private"},
                        outputs=dict(checked=True,completed=1,step_ms=[55],matches=[[1,True,False],[0],[2]]))
        with patch.object(subprocess,"Popen") as start:
            child = start.return_value
            child.returncode = 0
            child.communicate.return_value = (json.dumps(response).encode(),b"")
            data = paths.handle(job("iphone_batch",**args))["structuredContent"]
            self.assertEqual(data["hits"],[dict(index=1,count=1,enabled=True,selected=False),dict(index=3,count=2)])
            self.assertEqual(data["ax_counts"],counters)
            self.assertEqual(data["delivery"],"verified")
            self.assertEqual(start.call_count,1)
            self.assertNotIn("private",str(data))
            response["outputs"]["matches"] = [[1,"private",False]]
            child.communicate.return_value = (json.dumps(response).encode(),b"")
            data = paths.handle(job("iphone_batch",**args))["structuredContent"]
            self.assertEqual((data["delivery"],data["query_status"]),("verified","incomplete"))
            self.assertNotIn("hits",data)

    @unittest.skipUnless(shutil.which("node"), "JavaScript runtime unavailable")
    def test_script_queries_final_snapshot_without_read_or_input_replay(self):
        queries = ["Test", "Café", "Missing", "Offscreen", "Other app"] + ["Test"]*45
        body = paths.program([{"tap":"Before","expect":"Test"}],False,False,queries).decode()
        source = """
let presses=0;
function read(){throw Error("redundant screen read")}
function tap(){
  if (++presses !== 1) throw Error("repeated input");
  return {input_method:"ax",expect_met:true,screen_changed:true,apps:[{pid:3}],
    elements:[{label:"Test",pid:3},{label:"Test",pid:3},
              {label:"Cafe\\u0301",pid:3,enabled:true,selected:false},
              {label:"Offscreen",pid:3,on_screen:false},{label:"Other app",pid:4}]};
}
const result=(()=>{""" + body + """})();
console.log(JSON.stringify({result,presses}));
"""
        data = json.loads(subprocess.check_output(["node","-"],input=source.encode(),timeout=8))
        self.assertEqual(data["presses"],1)
        self.assertEqual(data["result"]["matches"],[[2],[1,True,False],[0],[0],[0]]+[[2]]*45)
        self.assertNotIn("labels",data["result"])

    def test_archive_records_only_fixed_fields(self):
        j = job("iphone_batch",mode="run",steps=[dict(tap="secret")],labels=["secret"])
        result = paths.reply("verified",completed=1,ax_counts={"fresh_trees":2,"secret":"secret"},
                             step_ms=[13],labels=["secret"],hits=[{"secret":"secret"}])
        with tempfile.TemporaryDirectory() as root, patch.dict(os.environ,
                GODSPEED_OBSERVATIONS_DIR=root,GODSPEED_OBSERVATIONS="1"):
            metrics.record(j,result)
            p, = (Path(root)/"learning").glob("routes-*.jsonl")
            self.assertEqual(p.stat().st_mode & 0o777,0o600)
            row = json.loads(p.read_bytes())
            self.assertNotIn("secret",str(row))
            self.assertEqual([row["step_ms"],row["fresh_trees"],row["matched_count"]],[[13],2,1])
            with patch.dict(os.environ,GODSPEED_OBSERVATIONS="off"):
                metrics.record(j,result)
            self.assertEqual(len(p.read_text().splitlines()),1)
            self.assertIsNone(metrics.event(job("secret"),{}))


if __name__=="__main__":
    unittest.main()
