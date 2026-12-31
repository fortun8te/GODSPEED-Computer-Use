"""Offline only. Every phone process is replaced with an in-memory double."""
from pathlib import Path
import json,sys,unittest,threading,time
from unittest.mock import patch,Mock
from types import SimpleNamespace
sys.path.insert(0,str(Path(__file__).resolve().parents[2]/"integrations/ardia"))
import godspeed_paths as paths

class Paths(unittest.TestCase):
    def job(self,**args):
        return SimpleNamespace(args=args,deadline=time.monotonic()+2,stopped=lambda:False)
    def invoke(self,result,**args):
        with patch.object(paths.subprocess,"Popen") as run:
            child=run.return_value
            child.returncode=0
            child.poll.return_value=0
            child.communicate.return_value=(json.dumps(result).encode(),None)
            reply=paths.handle(self.job(**args))
            self.assertEqual(run.call_count,1)
            return reply,run.call_args.args[0],child.communicate.call_args.kwargs["input"]
    def test_driver_status_is_read_only_and_strips_messages(self):
        item={"installed":{"version":"1.0.2","build":7},"offer_state":"stale","offer":{"version":"1.0.2","build":6},
              "last_check":{"message":"secret","outcome":"hold"},"recovery_pending":False}
        body={"schema_version":1,"products":{"cua":item,"godspeed":item},"refused":{"private":"secret"}}
        with patch.object(paths.subprocess,"run") as run, patch.object(paths.Path,"home",return_value=Path("/fixture")):
            run.return_value.stdout=json.dumps(body).encode()
            self.assertTrue(paths.driver_status(self.job(command="run"))["isError"])
            run.assert_not_called()
            result=paths.driver_status(self.job())
            self.assertNotIn("secret",str(result))
            self.assertEqual(result["structuredContent"]["cua"]["installed"],"1.0.2 (7)")
            self.assertIsNone(result["structuredContent"]["godspeed"]["next"])
            self.assertEqual(run.call_args.args[0],["/fixture/bin/cua-driver-autoupdate","status","--json"])
            run.return_value.stdout=b"{}"
            self.assertTrue(paths.driver_status(self.job())["isError"])

    def test_pinned_mac(self):
        args={"app":"Studio","path":["Files","Details"],"appears":"Duration"}
        plan=paths.native(args)["arguments"]
        self.assertTrue(plan["strict_background"] and plan["pin_window"])
        self.assertEqual(plan["steps"][1],{"tool":"wait_for","label":"Details","condition":"enabled","timeout":3})
        self.assertEqual(plan["done_when"],[{"appeared":"Duration"}])
        self.assertEqual(paths.native({**args,"inspect":True})["arguments"],{"inspect_plan":plan})
        for extra in ({"app":"iPhone"},{"window_id":True},{"path":["X"]*21},{"path":[""]},{"foreground":True}):
            with self.assertRaises(ValueError):paths.native({**args,**extra})
    def test_reject_whole_plan_before_phone(self):
        with patch.object(paths.subprocess,"Popen") as run:
            for bad in ([{"open":"A"},{"tap":"Delete","expect":"B"}],[{"wait":"A"},{"tap":"B","yes":True}],
                  [{"tap":"10,20","at":"A"}],[{"tap":"--free","expect":"B"}],[{"tap":"Go"}],[{"swipe":"up"}],
                  [{"scroll":"up"}],[{"wait":"A"},{"open":"B"}],[{"tap":"X","expect":"X"}],
                  [{"tap":"Send","expect":"Done"}],[{"wait":"A"}]*61,[{"code":"evil()"}]):
                response=paths.handle(self.job(mode="run",steps=bad))
                self.assertTrue(response["isError"])
            run.assert_not_called()
    def test_data_and_one_script(self):
        probe='")};record("start");//'
        steps=[{"tap":probe},{"tap":"B","expect":"C"}]
        good={"ok":True,"outcome":"done","inputs_sent":2,"outputs":{"completed":2,"checked":True,"labels":["hidden"]}}
        reply,argv,body=self.invoke(good,mode="run",steps=steps)
        self.assertFalse(reply["isError"])
        self.assertNotIn("hidden",str(reply))
        self.assertEqual(argv[1:],["script","-"])
        self.assertIn(json.dumps(probe).encode(),body)
        self.assertIn(b'"expect":"B"',body)
        self.assertIn(b"ax:true",body)
        self.assertNotIn(b"no_wait:true",body)
    def test_partial_never_replayed_or_logged(self):
        for result in ({"ok":False,"outcome":"unknown","reason":{"code":"paused","message":"secret"},"inputs_sent":1},
                       {"ok":True,"outcome":"done","outputs":{"completed":0,"checked":True}}):
            reply,_,_=self.invoke(result,mode="run",steps=[{"open":"A"}])
            self.assertEqual(reply["_meta"]["godspeed/safe_retry"],"reconcile_first")
            self.assertNotIn("secret",str(reply))
    def test_private_requires_confirmation(self):
        for idle in (False,True):
            r,argv,_=self.invoke({"ok":True,"outputs":{"media_idle":idle,"capture_off":True}},mode="private")
            self.assertEqual(argv[1:],["private","on"])
            self.assertEqual(r["isError"],not idle)
    def test_query_fifty_once_without_disclosing_surroundings(self):
        wanted=[f"Name {i}" for i in range(50)]
        rows=[{"label":name,"enabled":True,"selected":i==2,"value":"secret"} for i,name in enumerate(wanted)]
        rows.extend([{"label":"secret"},{"label":"Name 4"},{"label":"Name 3","on_screen":False}])
        result,argv,_=self.invoke({"ok":True,"apps":[{"pid":1}],"elements":rows},mode="query",labels=wanted)
        self.assertEqual(argv[1:],["read","--app"])
        hits=result["structuredContent"]["hits"]
        self.assertEqual(len(hits),50)
        self.assertTrue(hits[2]["selected"])
        self.assertEqual(hits[3]["count"],1)
        self.assertEqual(hits[4],{"index":5,"count":2})
        self.assertNotIn("secret",str(result))
        self.assertNotIn("Name",str(result))
    def test_empty_or_incomplete_never_proves_absence(self):
        for data in ({"elements":[]},{"elements":[{"label":"A"}],"warning":{"code":"empty"}}):
            r,_,_=self.invoke({"ok":True,"apps":[{"pid":1}],**data},mode="query",labels=["B"])
            self.assertTrue(r["isError"])
    def test_bad_query_and_timings_refused_before_dispatch(self):
        with patch.object(paths.subprocess,"Popen") as run:
            for args in ({"mode":"query","labels":["A"]*51},{"mode":"query","labels":[]},
                         {"mode":"query","labels":["A"],"steps":[{"open":"App"}]},
                         {"mode":"run","steps":[{"wait":"A"}],"timings":"true"}):
                self.assertTrue(paths.handle(self.job(**args))["isError"])
            run.assert_not_called()
    def test_step_times_are_optional_numbers(self):
        for times in ([51],["secret"],[],[True]):
            r,_,_=self.invoke({"ok":True,"outcome":"done","inputs_sent":1,"elapsed_ms":56,
                       "outputs":{"completed":1,"checked":True,"step_ms":times}},mode="run",
                       steps=[{"tap":"A","expect":"B"}],timings=True)
            self.assertEqual("step_ms" in r["structuredContent"],times==[51])
            self.assertNotIn("secret",str(r))
    def test_status_minimizes(self):
        r,_,_=self.invoke({"state":"offline","ready":False,"phone":{"udid":"secret"}},mode="status")
        self.assertFalse(r["isError"])
        self.assertNotIn("secret",str(r))
    def test_expiry(self):
        with patch.object(paths.subprocess,"Popen") as run:
            job=self.job(mode="run",steps=[{"open":"A"}])
            job.stopped=Mock(side_effect=[False,True])
            run.return_value.poll.return_value=None
            r=paths.handle(job)
            run.return_value.kill.assert_called_once()
            self.assertEqual(r["structuredContent"]["delivery"],"outcome_unknown")
    def test_inspect_no_input(self):
        with patch.object(paths.subprocess,"Popen") as run:
            r=paths.handle(self.job(mode="inspect",steps=[{"tap":"A","expect":"B"}]))
            self.assertFalse(r["structuredContent"]["executed"])
            run.assert_not_called()

if __name__=="__main__":unittest.main()
