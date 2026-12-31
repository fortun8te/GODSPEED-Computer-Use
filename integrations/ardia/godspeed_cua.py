"""One private text-only channel for readback through the installed Cua Driver."""
import json
import os
from pathlib import Path
import re
import select
import subprocess
import threading
import time

APP = Path("/Applications/CuaDriver.app")
BINARY = APP / "Contents/MacOS/cua-driver"
SIGNER = ('identifier "com.trycua.driver" and anchor apple generic and '
          'certificate 1[field.1.2.840.113635.100.6.2.6] and '
          'certificate leaf[field.1.2.840.113635.100.6.1.13] and '
          'certificate leaf[subject.OU] = YCK386LBJ7')
FLAGS = ("enabled", "selected")
OUTCOMES = ("satisfied", "unsatisfied", "unknown")


def definition():
    return {"name":"cua_verify", "annotations":{"readOnlyHint":True, "destructiveHint":False},
            "description":"Second opinion from installed Cua Driver on a native Mac window. "
            "One call checks up to 8 label substrings and optional control states together. "
            "Use pid and window_id from a fresh observation. No input, image, browser access or retry. "
            "Unknown is inconclusive. A substring match never identifies a unique control or authorizes a write.",
            "inputSchema":{"type":"object","additionalProperties":False,"required":["pid","window_id","checks"],
                "properties":{"pid":{"type":"integer","minimum":1,"maximum":2147483647},
                    "window_id":{"type":"integer","minimum":1,"maximum":4294967295},
                    "checks":{"type":"array","minItems":1,"maxItems":8,"items":{
                        "type":"object","additionalProperties":False,"required":["label_contains"],
                        "properties":{"label_contains":{"type":"string","minLength":1,"maxLength":180},
                            "role":{"type":"string","minLength":1,"maxLength":64},
                            "enabled":{"type":"boolean"},"selected":{"type":"boolean"}}}}}}}


def request(args):
    if set(args) != {"pid","window_id","checks"}:
        raise ValueError()
    for key, limit in (("pid",2**31),("window_id",2**32)):
        if type(args[key]) is not int or not 0 < args[key] < limit:
            raise ValueError()
    checks = args["checks"]
    if not isinstance(checks,list) or not 1 <= len(checks) <= 8:
        raise ValueError()
    expect = []
    for item in checks:
        if (not isinstance(item,dict) or "label_contains" not in item
                or set(item) - {"label_contains","role",*FLAGS}):
            raise ValueError()
        selector = {}
        for key, limit in (("label_contains",180),("role",64)):
            if key in item:
                v = item[key]
                if not isinstance(v,str) or not v.strip() or not v.isprintable() or len(v)>limit:
                    raise ValueError()
                selector[key] = v
        element = {"selector":selector, "exists":True}
        for key in FLAGS:
            if key in item:
                if type(item[key]) is not bool:
                    raise ValueError()
                element[key] = item[key]
        expect.append({"element":element})
    return {"pid":args["pid"],"window_id":args["window_id"],"expect":expect,
            "include_screenshot":False,"stable_samples":2,"timeout_ms":650}


def verdict(raw, count):
    if (not isinstance(raw,dict) or raw.get("isError",False) is not False
            or not isinstance(raw.get("structuredContent"),dict)):
        raise ValueError()
    data = raw["structuredContent"]
    parts = data.get("predicates")
    if (not isinstance(parts,list) or len(parts)!=count or type(data.get("stable")) is not bool
            or type(data.get("samples")) is not int or not 1 <= data["samples"] <= 10000):
        raise ValueError()
    states = []
    for i, part in enumerate(parts):
        if (not isinstance(part,dict) or type(part.get("index")) is not int or part["index"]!=i
                or part.get("status") not in OUTCOMES):
            raise ValueError()
        states.append(part["status"])
    status = data.get("status")
    if status not in OUTCOMES:
        raise ValueError()
    if status == "satisfied" and (not data["stable"] or data["samples"]<2 or set(states)!={"satisfied"}):
        raise ValueError()
    if status != "satisfied" and (data["stable"] or status not in states):
        raise ValueError()
    return dict(status=status, checks=states, samples=data["samples"])


class Verifier:
    """The host queue serializes calls. Release our pipe after a short burst or on EOF."""
    def __init__(self):
        self.child = self.timer = self.identity = None
        self.lock = threading.Lock()
        self.version = ""
        self.sequence = 0

    def _drop(self):
        if self.timer:
            self.timer.cancel()
            self.timer = None
        proc, self.child = self.child, None
        if proc:
            proc.stdin.close()
            try:
                proc.wait(timeout=.25)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
            proc.stdout.close()

    def close(self):
        with self.lock:
            self._drop()

    def _idle(self):
        with self.lock:
            if threading.current_thread() is self.timer:
                self._drop()

    def _rpc(self, job, method, params, notify=False):
        self.sequence += 1
        msg = {"jsonrpc":"2.0","method":method,"params":params}
        if not notify:
            msg["id"] = self.sequence
        if job.stopped():
            raise TimeoutError()
        self.child.stdin.write((json.dumps(msg,ensure_ascii=False)+"\n").encode())
        self.child.stdin.flush()
        if notify:
            return
        buffer = bytearray()
        while not job.stopped():
            reader = self.child.stdout
            if not select.select([reader],[],[],min(.05,max(0,job.deadline-time.monotonic())))[0]:
                continue
            block = os.read(reader.fileno(),65536)
            if not block or len(buffer)+len(block)>1048576:
                raise ValueError()
            buffer.extend(block)
            while b"\n" in buffer:
                line,_,buffer = buffer.partition(b"\n")
                row = json.loads(line)
                if not isinstance(row,dict) or row.get("jsonrpc")!="2.0":
                    raise ValueError()
                if "id" not in row:
                    continue
                if type(row["id"]) is not int or row["id"]!=self.sequence or "error" in row:
                    raise ValueError()
                return row["result"]
        raise TimeoutError()

    def _start(self, job, identity):
        self._drop()
        subprocess.run(["/usr/bin/codesign","--verify","--strict","--deep","-R="+SIGNER,str(APP)],
                       stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,check=True,
                       timeout=max(.001,min(3,job.deadline-time.monotonic())))
        if job.stopped() or identity!=self._identity():
            raise ValueError()
        env = {k:os.environ[k] for k in ("HOME","USER","TMPDIR","LANG","LOGNAME") if k in os.environ}
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        self.child = subprocess.Popen([str(BINARY),"mcp","--legacy-mcp","--text-only"],
            stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,env=env)
        info = self._rpc(job,"initialize",{"protocolVersion":"2025-06-18","capabilities":{},
            "clientInfo":{"name":"godspeed-readback","version":"1"}})["serverInfo"]
        if info["name"]!="cua-driver" or not re.fullmatch(r"[0-9]{1,6}(\.[0-9]{1,6}){2}",info["version"]):
            raise ValueError()
        self._rpc(job,"notifications/initialized",{},notify=True)
        self.identity,self.version = identity,info["version"]

    @staticmethod
    def _identity():
        stat = BINARY.stat()
        return stat.st_dev,stat.st_ino,stat.st_ctime_ns,stat.st_size

    def check(self, job, reply):
        try:
            args = request(job.args)
        except (ValueError,TypeError):
            return reply("not_sent",error="invalid_checks")
        with self.lock:
            try:
                if job.stopped():
                    raise TimeoutError()
                identity = self._identity()
                warm = self.child is not None and self.child.poll() is None and identity==self.identity
                if not warm:
                    self._start(job, identity)
                raw = self._rpc(job,"tools/call",{"name":"verify_state","arguments":args})
                ans = verdict(raw,len(args["expect"]))
                if job.stopped() or identity!=self._identity():
                    raise ValueError()
                if self.timer:
                    self.timer.cancel()
                self.timer = threading.Timer(30,self._idle)
                self.timer.daemon = True
                self.timer.start()
                return reply("verified" if ans["status"]=="satisfied" else "not_sent",
                             read_only=True,version=self.version,warm=warm,**ans)
            except (OSError,ValueError,KeyError,TypeError,subprocess.SubprocessError,RecursionError):
                self._drop()
                return reply("not_sent",error="check_interrupted" if job.stopped() else "cua_unavailable")
