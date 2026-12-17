"""Loopback, score-only server. No desktop permissions or stock helper required."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import threading

MAX_BYTES = 32768


class Backend:
    D1_PATH = ""

    def __init__(self):
        self.models = {}
        self.last_used = {}
        self.lock = threading.Lock()

    @staticmethod
    def load(directory):
        from mlx_vlm import load
        return load(directory)

    @staticmethod
    def clear_cache():
        import mlx.core as mx
        mx.clear_cache()

    @staticmethod
    def choose(body):
        return 422, {"error": "outside standalone ranking scope"}


def server(router, port):
    class Handler(BaseHTTPRequestHandler):
        timeout = 3

        def log_message(self, *args):
            pass  # Never persist request paths or input.

        def reply(self, status, value):
            data = json.dumps(value, allow_nan=False).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def allowed(self):
            return (self.headers.get_all("Host") == [f"127.0.0.1:{self.server.server_port}"]
                    and "Origin" not in self.headers)

        def do_GET(self):
            if not self.allowed() or self.path != "/health":
                return self.reply(404, {})
            self.reply(200, router.health())

        def do_POST(self):
            if not self.allowed() or self.path != "/choose":
                return self.reply(404, {})
            sizes = self.headers.get_all("Content-Length", [])
            if ("Transfer-Encoding" in self.headers or len(sizes) != 1
                    or not sizes[0].isascii() or not sizes[0].isdigit()
                    or len(sizes[0]) > 5 or not 0 < int(sizes[0]) <= MAX_BYTES):
                return self.reply(400, {})
            try:
                data = self.rfile.read(int(sizes[0]))
                if len(data) != int(sizes[0]):
                    raise ValueError
                body = json.loads(data)
            except (ValueError, RecursionError):
                return self.reply(400, {})
            if not router.stock.lock.acquire(blocking=False):
                return self.reply(503, {"error": "busy"})
            try:
                result = router.choose(body)
            except (ValueError, TypeError, RecursionError):
                result = 400, {}
            finally:
                router.stock.lock.release()
            self.reply(*result)

    return ThreadingHTTPServer(("127.0.0.1", port), Handler)
