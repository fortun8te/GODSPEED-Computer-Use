import copy
import http.client
import json
import sys
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import Mock, patch
sys.path.insert(0,str(Path(__file__).resolve().parent))
import serve
from measure import bank_id, cases
from ranker import blocked, eligible, pack, score
from select_model import evaluate, pick

class Ranking(unittest.TestCase):
    def test_profile_separates_first_warm_cache_and_guard(self):
        from profile_ranker import audit, stats
        self.assertEqual(stats(range(1,21)), {"n":20, "p50":10.5, "p95":19, "maximum":20})
        with self.assertRaises(ValueError):
            stats([float("nan")])
        response = dict(model="d1-4", probs={"a":.98, "none":.02})
        hit = dict(response, cached=True)
        guard = dict(model="guard", probs={"a":0, "none":1})
        rows = [({}, "a"), ({}, "none"), ({}, "a")]
        runs = audit(Mock(side_effect=[response,hit,guard,response,hit]), "d1-4", rows)
        self.assertEqual({key:len(v) for key,v in runs.items()},
                         {"first_score":1, "warm_score":1, "cache_hit":2, "guard":1})
        for reply in [hit, guard, dict(response,model="stock"),dict(response,probs=guard["probs"]),response]:
            with self.assertRaises(ValueError):
                audit(Mock(return_value=reply), "d1-4", rows)

    def test_numeric_ax_indices_preserved(self):
        body=dict(self.body,goal='Click "Settings"',options=[{"id":"42","text":"Settings"},{"id":"91","text":"Setting"}])
        self.stock.choose.return_value=200,{"probs":{"42":.95,"91":.01,"none":.04}}
        self.assertEqual(self.router.choose(body)[1]["probs"]["42"],.95)
        self.stock.choose.assert_called_once_with(body)
        self.assertEqual(self.router.choose(dict(body,screen="token=synthetic"))[1]["model"],"guard")
        self.assertEqual(self.router.counts,{"stock":1,"abstain":1})
        self.assertEqual(self.router.choose(dict(body,options=[body["options"][0]]*2))[0],400)

    def test_scroll_does_not_exclude_a_navigation_job(self):
        self.assertTrue(eligible(list(cases())[0][1]))

    def test_missing_files_are_isolated(self):
        from tempfile import TemporaryDirectory
        with TemporaryDirectory() as folder:
            self.assertEqual(serve.policy(Path(folder)),([],None))

    def setUp(self):
        self.body = list(cases())[0][1]
        self.body["options"] = self.body["options"][:3]
        self.stock = Mock(models={},last_used={},D1_PATH="/unused")
        self.report = dict(name="d1-4",wrong_actions=0,raw_wrong_actions=0,correct=10,covered=10,
                           cold_s=1,median_ms=70,bytes=100,sha256="0"*64,audit=10,audit_correct=10)
        self.router = serve.Router(self.stock,[self.report],self.report)

    def test_idle_maintenance_preserves_newest_and_never_churns_active_models(self):
        self.stock.models.update({"d1":1, "d1-4":2, "lfm":3, "other":4})
        self.stock.last_used.update({"d1":100, "d1-4":114, "lfm":97})
        self.router.recent = {b"expired":(5,{}), b"active":(7,{})}
        self.router.compact(13, 114)
        self.assertEqual(self.router.recent, {b"active":(7,{})})
        self.assertEqual(set(self.stock.models), {"d1","d1-4","other"})
        self.router.compact(20, 200)
        self.assertEqual(self.router.recent, {})
        self.assertEqual(set(self.stock.models), {"d1-4","other"})
        self.router.compact(21, 201, standalone=True)
        self.assertEqual(self.stock.models, {"other":4})
        self.assertEqual(self.stock.last_used, {})
        self.assertEqual(self.stock.clear_cache.call_count, 3)

    def test_standalone_contract_and_admission(self):
        import threading, http.client
        from standalone import Backend, server
        backend = Backend()
        router = serve.Router(backend, [self.report], self.report)
        httpd = server(router, 0)
        self.addCleanup(httpd.server_close)
        worker = threading.Thread(target=httpd.serve_forever, args=(.01,), daemon=True)
        worker.start()
        self.addCleanup(httpd.shutdown)
        def request(path, data=None, headers=None):
            conn = http.client.HTTPConnection("127.0.0.1", httpd.server_port, timeout=2)
            try:
                conn.request("GET" if data is None else "POST", path, data, headers or {})
                response = conn.getresponse()
                return response.status, json.loads(response.read())
            finally:
                conn.close()
        self.assertEqual(request("/health")[1]["loaded"], [])
        self.assertEqual(request("/health", headers={"Host":"untrusted.invalid"})[0],404)
        self.assertEqual(request("/decide","{}")[0],404)
        self.assertEqual(request("/choose","x"*33000)[0],400)
        self.assertEqual(request("/choose","{")[0],400)
        self.assertEqual(request("/choose",json.dumps(dict(self.body, history="old")))[0],422)
        guard = json.dumps(dict(self.body, screen="token=synthetic"))
        with backend.lock:
            self.assertEqual(request("/choose", guard)[0],503)
        self.assertEqual(request("/choose",guard)[1]["best"],"none")
        self.assertEqual(backend.models, {})

    def test_decision_is_grounded_and_complete(self):
        model = Mock()
        model.system_one.return_value = {"answers":{"c":{"probabilities":{"A":0.1,"B":0.85,"C":0.04,"none":0.01}}}}
        self.stock.load.return_value = model,None
        with patch.object(self.router,"identity",return_value=[]), patch("serve.fingerprint",return_value=self.report["sha256"]):
            for _ in range(2):
                code,body = self.router.choose(self.body)
                self.assertEqual((code,body["model"],body["best"]),(200,"d1-4","b"))
            self.assertTrue(body.get("cached"))
            self.assertEqual(model.system_one.call_count,1)
            for change in ({"screen":"Changed"},{"done_when":"Different check"},{"goal":"Show theme settings"}):
                self.router.choose(dict(self.body,**change))
            self.assertEqual(model.system_one.call_count,4)
            with patch("serve.time.monotonic",return_value=10**12):
                self.router.choose(self.body)
            self.assertEqual(model.system_one.call_count,5)
            self.assertNotIn("Appearance",str(self.router.recent))
        self.stock.load.assert_called_once()
        self.stock.choose.assert_not_called()

    def test_missing_and_changed_model_cannot_switch_silently(self):
        with patch.object(self.router,"identity",return_value=[]), patch("serve.fingerprint",return_value="bad"):
            self.assertEqual(self.router.choose(self.body)[0],409)
        self.stock.load.assert_not_called()
        for preference in ["unknown","https://example.test","gsd1-action"]:
            router=serve.Router(self.stock,[self.report],self.report,preference)
            self.assertEqual(router.choose(self.body)[0],422)
        self.stock.choose.assert_not_called()

    def test_unsafe_input_never_reaches_a_model(self):
        cases_to_stop = [dict(self.body,goal=g) for g in ["Never select the theme","Don't open Appearance",
                         "Do not enter sound","Open keyboard options","Toon geluid niet"]]
        for field in ("goal","screen","history","done_when"):
            for secret in ("api_key=synthetic","Bearer synthetic-test", "ghp_"+"x"*30, "-----BEGIN PRIVATE KEY-----"):
                cases_to_stop.append(dict(self.body,**{field:secret}))
        for case in cases_to_stop:
            self.assertEqual(self.router.choose(case)[1]["best"],"none")
        self.stock.choose.assert_not_called()
        self.stock.load.assert_not_called()

    def test_other_tasks_keep_original_route(self):
        self.stock.choose.return_value = 200,{"probs":{"none":1.0}}
        for body in [dict(self.body,goal="Go to next page"),dict(self.body,history="first step"),
                     dict(self.body,image_base64="synthetic")]:
            self.assertFalse(eligible(body))
            self.assertEqual(self.router.choose(body)[1]["model"],"stock")

    def test_distribution_validation(self):
        model=Mock()
        for invalid in [True, float("nan"), -1, 0.8, "one"]:
            model.system_one.return_value={"answers":{"c":{"probabilities":{"A":invalid,"B":.5,"C":.1,"none":.1}}}}
            with self.assertRaises(ValueError): score(model,pack(self.body))
        for bad in [[],[{"id":"none","text":"x"}],self.body["options"]*2]:
            with self.assertRaises(ValueError): pack(dict(self.body,options=bad))

    def test_no_promotion_on_bad_evidence(self):
        for invalid in [dict(covered=0),dict(audit=0),dict(wrong_actions=1),dict(correct=0),dict(cold_s=10),dict(median_ms=800),dict(audit_correct=3)]:
            self.assertIsNone(pick([{**self.report,**invalid}]))
        self.assertEqual(pick([dict(self.report,bytes=150), self.report]),self.report)
        self.assertEqual(pick([dict(self.report,raw_wrong_actions=3,bytes=10),self.report]),self.report)

    def test_reject_stale_or_partial_observations(self):
        run=dict(model="d1-4",bank=bank_id(),reverse=False,rows=[[i,"none",50] for i,_ in enumerate(cases())],
                 sha256="0"*64,cold=1)
        for bad in [dict(bank="old"),dict(rows=run["rows"][:-1]),dict(model="d1-8"),dict(reverse=1)]:
            with self.assertRaises(ValueError):evaluate("d1-4",[{**run,**bad}])
        with self.assertRaises(ValueError):evaluate("d1-4",[run,run])

class Model:
    def system_one(self, state, questions):
        codes = list(questions["c"]["criteria"])
        probs = {code: .9 if code == "A" else .1/(len(codes)-1) for code in codes}
        return {"answers":{"c":{"probabilities":probs}}}


class Fake:
    """Backend without MLX. load blocks while gate is clear."""
    D1_PATH = "/unused"

    def __init__(self):
        self.models, self.last_used, self.lock = {}, {}, threading.Lock()
        self.gate, self.loading = threading.Event(), threading.Event()
        self.gate.set()
        self.loads = self.cleared = 0

    def load(self, directory):
        self.loads += 1
        self.loading.set()
        if not self.gate.wait(5):
            raise TimeoutError
        time.sleep(.01)
        return Model(), None

    def clear_cache(self):
        self.cleared += 1

    def choose(self, body):
        return 422, {}


def serve_on(case, httpd):
    case.addCleanup(httpd.server_close)
    threading.Thread(target=httpd.serve_forever, args=(.01,), daemon=True).start()
    case.addCleanup(httpd.shutdown)

    def request(path, data=None, headers=None):
        conn = http.client.HTTPConnection("127.0.0.1", httpd.server_port, timeout=5)
        try:
            conn.request("GET" if data is None else "POST", path, data, headers or {})
            response = conn.getresponse()
            return response.status, json.loads(response.read())
        finally:
            conn.close()
    return request


class Prewarm(unittest.TestCase):
    def setUp(self):
        self.body = list(cases())[0][1]
        self.body["options"] = self.body["options"][:3]
        self.report = dict(name="d1-4",sha256="0"*64)
        self.backend = Fake()
        self.router = serve.Router(self.backend,[self.report],self.report)
        for patcher in (patch.object(self.router,"identity",return_value=[]),
                        patch("serve.fingerprint",return_value=self.report["sha256"])):
            patcher.start()
            self.addCleanup(patcher.stop)
        # Runs before the patches stop, so no thread outlives them.
        self.addCleanup(self.finish)

    def finish(self):
        self.backend.gate.set()
        if self.router.warm_thread:
            self.router.warm_thread.join(5)
            self.assertFalse(self.router.warm_thread.is_alive())

    def block_load(self):
        self.backend.gate.clear()
        self.assertEqual(self.router.prewarm()["warm"],"started")
        self.assertTrue(self.backend.loading.wait(5))

    def test_returns_during_load_and_loads_once(self):
        self.block_load()
        self.assertEqual(self.router.health()["warm"],
                         dict(requested=1,started=1,skipped=0,last_ms=None,running=True))
        states = []
        callers = [threading.Thread(target=lambda: states.append(self.router.prewarm()["warm"])) for _ in range(5)]
        for caller in callers: caller.start()
        for caller in callers: caller.join(5)
        self.assertEqual(states,["running"]*5)
        self.finish()
        health = self.router.health()
        self.assertEqual(self.backend.loads,1)
        self.assertEqual(health["loaded"],["d1-4"])
        self.assertEqual({k:v for k,v in health["warm"].items() if k!="last_ms"},
                         dict(requested=6,started=1,skipped=5,running=False))
        self.assertIsInstance(health["warm"]["last_ms"],int)
        # No score cache entry and no route accounting.
        self.assertEqual((self.router.recent,self.router.counts,self.router.last),({}, {}, "idle"))

    def test_rate_limit_and_loaded_model_is_not_refreshed(self):
        self.router.prewarm()
        self.finish()
        self.backend.last_used["d1-4"] = 5
        self.assertEqual(self.router.prewarm()["warm"],"loaded")
        self.assertEqual(self.backend.last_used,{"d1-4":5})
        self.backend.models.clear()
        self.assertEqual(self.router.prewarm()["warm"],"recent")
        self.router.warm_at -= 20
        self.assertEqual(self.router.prewarm()["warm"],"started")
        self.finish()
        self.assertEqual(self.backend.loads,2)

    def test_never_stacks_on_an_active_model_or_runs_without_a_winner(self):
        self.backend.models["lfm"] = 1
        self.backend.last_used["lfm"] = time.time()
        self.assertEqual(self.router.prewarm()["warm"],"other_active")
        self.router.winner = None
        self.assertEqual(self.router.prewarm()["warm"],"unavailable")
        self.assertEqual((self.backend.loads,self.router.warm["skipped"]),(0,2))

    def test_unused_prewarmed_model_is_evicted_on_the_idle_schedule(self):
        self.router.prewarm()
        self.finish()
        used = self.backend.last_used["d1-4"]
        self.router.compact(0, used+59, standalone=True)
        self.assertIn("d1-4",self.backend.models)
        self.router.compact(0, used+60, standalone=True)
        self.assertEqual((self.backend.models,self.backend.last_used,self.backend.cleared),({}, {}, 1))

    def test_identity_mismatch_loads_nothing(self):
        for signature, digest in ((None,"bad"), ([("changed",)],self.report["sha256"])):
            self.router.signature, self.router.warm_at = signature, None
            with patch("serve.fingerprint",return_value=digest):
                self.assertEqual(self.router.prewarm()["warm"],"started")
                self.finish()
            self.assertEqual((self.backend.loads,self.backend.models),(0,{}))
            self.assertTrue(self.router.free.is_set())
            self.assertFalse(self.backend.lock.locked())

    def test_standalone_waits_for_prewarm_but_not_for_requests(self):
        from standalone import server
        request = serve_on(self, server(self.router,0))
        for headers in ({"Host":"untrusted.invalid"}, {"Origin":"http://example.test"}):
            self.assertEqual(request("/warm",headers=headers)[0],404)
        # The existing client warm-up does not name the ranker.
        self.assertEqual(request("/warm?models=d1")[0],404)
        self.assertEqual(self.router.warm["requested"],0)
        self.backend.gate.clear()
        code, status = request("/warm")
        self.assertEqual((code,status["warm"]),(202,"started"))
        self.assertTrue(self.backend.loading.wait(5))
        replies = []
        client = threading.Thread(target=lambda: replies.append(request("/choose",json.dumps(self.body))))
        client.start()
        client.join(.2)
        self.assertTrue(client.is_alive())
        self.backend.gate.set()
        client.join(5)
        code, reply = replies[0]
        self.assertEqual((code,reply["model"],reply["load_ms"]),(200,"d1-4",0))
        self.assertEqual(self.backend.loads,1)
        self.finish()
        with self.backend.lock:
            start = time.monotonic()
            self.assertEqual(request("/choose",json.dumps(self.body))[0],503)
            self.assertLess(time.monotonic()-start,1)

    def test_admission_gives_up_and_cold_requests_report_load_time(self):
        self.block_load()
        self.assertFalse(self.router.admit(.05))
        self.finish()
        self.backend.models.clear()
        self.assertGreater(self.router.choose(self.body)[1]["load_ms"],0)
        self.assertEqual(self.router.choose(self.body)[1]["load_ms"],0)

    def test_integrated_handler_opt_in_and_wait(self):
        seen, backend = [], self.backend

        class Stock(BaseHTTPRequestHandler):
            def log_message(self, *args): pass

            def reply(self, code, value):
                data = json.dumps(value).encode()
                self.send_response(code)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                seen.append(self.path)
                self.reply(202, {"stock":True})

            def do_POST(self):
                self.rfile.read(int(self.headers["Content-Length"]))
                free = backend.lock.acquire(blocking=False)
                if free: backend.lock.release()
                self.reply(200 if free else 503, {})
        stock = Mock(Handler=Stock, D1_PATH="/unused", LFM_PATH="/unused")
        request = serve_on(self, ThreadingHTTPServer(("127.0.0.1",0), serve.integrated_handler(stock,self.router)))
        self.assertTrue(request("/warm?models=d1,lfm")[1]["stock"])
        self.assertTrue(request("/warm?models=rankers")[1]["stock"])
        self.assertEqual(self.router.warm["requested"],0)
        self.backend.gate.clear()
        self.assertEqual(request("/warm?models=ranker")[1]["warm"],"started")
        self.assertTrue(request("/warm?models=d1,ranker")[1]["stock"])
        self.assertEqual(seen,["/warm?models=d1,lfm","/warm?models=rankers","/warm?models=d1"])
        self.assertTrue(self.backend.loading.wait(5))
        self.assertTrue(request("/health")[1]["warm"]["running"])
        release = threading.Timer(.2,self.backend.gate.set)
        release.start()
        self.assertEqual(request("/choose","{}")[0],200)
        release.join()
        with self.backend.lock:
            self.assertEqual(request("/choose","{}")[0],503)


if __name__=="__main__":
    unittest.main()
