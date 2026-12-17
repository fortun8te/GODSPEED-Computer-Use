import json
import sys
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parent))
from provider_eval import SystemOne, evaluate


class Contract(unittest.TestCase):
    def test_loopback(self):
        class Handler(BaseHTTPRequestHandler):
            def log_message(self,*args):pass
            def do_POST(self):
                payload=json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                if self.path!="/v1/systemone":return self.send_error(404)
                criteria=payload["questions"]["c"]["criteria"]
                scores={k:float(k=="none") for k in criteria}
                data=json.dumps(dict(model="GS1",answers={"c":{"probabilities":scores}})).encode()
                self.send_response(200)
                self.end_headers()
                self.wfile.write(data)
        with HTTPServer(("127.0.0.1",0),Handler) as server:
            thread=threading.Thread(target=server.serve_forever,daemon=True)
            thread.start()
            try:
                result=evaluate(SystemOne(server.server_port,"GS1"))
                self.assertEqual(sum(r["cases"] for r in result["results"].values()),60)
                self.assertEqual(sum(r["abstain"] for r in result["results"].values()),38)
                with self.assertRaises(ValueError):evaluate(SystemOne(server.server_port,"other"))
            finally:
                server.shutdown()
                thread.join()

if __name__=="__main__":unittest.main()
