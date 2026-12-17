#!/usr/bin/env python3
"""Run background jobs while GodspeedSentinel sits frontmost and types, then grade the run.

This types in the foreground. Run it only while nobody is using the Mac:

    GODSPEED_LIVE_SENTINEL=1 /usr/bin/python3 scripts/tests/godspeed-sentinel-live.py

Optional environment: GODSPEED_SENTINEL_BIN, GODSPEED_DRIVER_BIN, GODSPEED_SENTINEL_DURATION
(seconds), GODSPEED_SENTINEL_OUT (new folder that keeps the logs), GODSPEED_SENTINEL_ARDIA=1.
See docs/background-sentinel.md.
"""
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import pwd
import selectors
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[2]
REFUSAL = ("Refusing to start. This runner types in the foreground and must only run while nobody "
           "is using the Mac. Set GODSPEED_LIVE_SENTINEL=1 to run it.")
FORM = b"""<!doctype html><meta charset="utf-8"><title>Sentinel browser fixture</title>
<label for="ref">Reference</label><input id="ref">
<button type="button" id="apply">Apply</button><p id="receipt">Waiting</p>
<script>
document.getElementById("apply").onclick = async () => {
  const value = encodeURIComponent(document.getElementById("ref").value)
  await fetch("/saved?ref=" + value)
  document.getElementById("receipt").textContent = "Saved"
}
</script>"""


def load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def driver_environment(home):
    """A short allow list, so no token or personal setting reaches the driver."""
    environment = {key: os.environ[key] for key in ("PATH", "TMPDIR", "LANG", "USER", "LOGNAME")
                   if key in os.environ}
    config = home / "ocu-config.json"
    config.write_text("{}")
    environment.update({
        # Foundation ignores HOME, so CFFIXED_USER_HOME is needed too.
        "HOME": str(home), "CFFIXED_USER_HOME": str(home),
        "OPEN_COMPUTER_USE_CONFIG_FILE": str(config),
        # The shared app agent would not inherit the disposable HOME.
        "OPEN_COMPUTER_USE_DISABLE_APP_AGENT_PROXY": "1",
        "OPEN_COMPUTER_USE_BACKGROUND_ONLY": "1", "OPEN_COMPUTER_USE_FOCUS_BORROW": "0",
        "OPEN_COMPUTER_USE_ALLOW_GLOBAL_POINTER_FALLBACKS": "0",
        "OPEN_COMPUTER_USE_DEBUG_INPUT_FALLBACKS": "0",
        "OPEN_COMPUTER_USE_VISUAL_CURSOR": "0", "OPEN_COMPUTER_USE_APP_GLOW": "0",
        "OPEN_COMPUTER_USE_TRAJECTORY_LOG": "0", "OPEN_COMPUTER_USE_LEARNING_LOG": "0",
        "OPEN_COMPUTER_USE_MODEL_HELPERS": "0", "OPEN_COMPUTER_USE_RECIPES": "0",
        "OPEN_COMPUTER_USE_REFEREE_URL": "0", "OPEN_COMPUTER_USE_VISION_URL": "0",
        "OPEN_COMPUTER_USE_BROWSER": "0", "GODSPEED_OBSERVATIONS": "0",
    })
    return environment


def make_client(bench, driver, environment, log):
    """bench.MCP copies this process's environment, so start the child ourselves."""
    class Client(bench.MCP):
        def __init__(self):
            self.process = subprocess.Popen([str(driver), "mcp"], env=environment,
                                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log)
            self.selector = selectors.DefaultSelector()
            self.selector.register(self.process.stdout, selectors.EVENT_READ)
            self.next_id = 1
            self.pending = b""

    return Client()


def wait_for(read, check, timeout):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            state = read()
        except (OSError, ValueError):
            state = None
        if state is not None and check(state):
            return state
        time.sleep(0.04)
    return None


def read_json(path):
    return lambda: json.loads(path.read_text())


def start_process(stack, bench, command, **kwargs):
    process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, **kwargs)

    def stop():
        if process.poll() is None:
            process.terminate()
            bench.stop_process(process, 3)

    stack.callback(stop)
    return process


def start_sheet_fixture(stack, bench, root):
    """The text input fixture with its sheet opened before the sentinel takes the front."""
    identifier = "dev.godspeed.sentinel.sheet." + str(uuid4())
    contents = root / "Sentinel Sheet Fixture.app" / "Contents"
    binary = contents / "MacOS" / "SentinelSheetFixture"
    binary.parent.mkdir(parents=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": identifier, "CFBundleExecutable": binary.name,
        "CFBundleName": "Sentinel Sheet Fixture", "CFBundlePackageType": "APPL", "LSUIElement": True,
    }))
    source = ROOT / "scripts/tests/fixtures/MacOSTextInputFixture.swift"
    subprocess.run(["xcrun", "swiftc", str(source), "-o", str(binary)], check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", str(contents.parent)],
                   check=True, capture_output=True)
    state, command = root / "sheet-state.json", root / "sheet-command.json"
    command.write_text(json.dumps({"serial": 1, "reset": True, "target": "sheet"}))
    start_process(stack, bench, [str(binary), str(state), str(command)])
    if not wait_for(read_json(state), lambda value: value["serial"] == 1, 8):
        raise RuntimeError("The sheet fixture did not open its sheet")
    return identifier, read_json(state)


def succeeded(reply):
    return "error" not in reply and not reply.get("result", {}).get("isError")


def call(client, arguments, timeout=30):
    return client.request("tools/call", {"name": "batch", "arguments": arguments}, timeout=timeout)[0]


def background(app, **arguments):
    return dict(app=app, strict_background=True, pin_window=True, compact=True,
                return_state=False, effects=False, **arguments)


def ardia_job(root):
    """Drive the person's Ardia browser. The local server is the independent check."""
    saved = []

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            parts = urlsplit(self.path)
            if parts.path == "/saved":
                saved.extend(parse_qs(parts.query).get("ref", []))
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write(FORM)

        def log_message(self, *args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        url = "http://127.0.0.1:{}/".format(server.server_port)
        arguments = root / "ardia-job.json"
        arguments.write_text(json.dumps({"extended": True, "steps": [
            {"action": "open", "url": url, "state": "domcontentloaded"},
            {"action": "fill_field", "label": "Reference", "text": "GS047"},
            {"action": "click", "role": "button", "label": "Apply"},
            {"action": "wait_for", "text": "Saved", "timeout": 5},
        ]}))
        # Ardia finds its local control file under the real HOME. Only this child gets it.
        environment = {**os.environ, "HOME": pwd.getpwuid(os.getuid()).pw_dir}
        # SIGTERM on timeout lets the adapter close its own tabs.
        process = subprocess.Popen(
            [sys.executable, str(ROOT / "integrations/ardia/godspeed_ardia.py"),
             "--args-file", str(arguments)],
            env=environment, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        try:
            code = process.wait(timeout=60)
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
        return code == 0 and saved == ["GS047"]
    finally:
        server.shutdown()
        server.server_close()


def run(root, stack):
    analyzer = load_module("godspeed_sentinel", ROOT / "scripts/godspeed_sentinel.py")
    bench = load_module("bench", ROOT / "scripts/godspeed-native-four-task-bench.py")

    sentinel = Path(os.environ.get("GODSPEED_SENTINEL_BIN") or ROOT / ".build/debug/GodspeedSentinel")
    driver = Path(os.environ.get("GODSPEED_DRIVER_BIN") or ROOT / ".build/debug/OpenComputerUse")
    for binary in (sentinel, driver):
        if not (binary.is_file() and os.access(binary, os.X_OK)):
            raise SystemExit("Missing executable: {}".format(binary))
    ardia = os.environ.get("GODSPEED_SENTINEL_ARDIA") == "1"
    duration = int(os.environ.get("GODSPEED_SENTINEL_DURATION") or (150 if ardia else 75))

    home = root / "home"
    home.mkdir(mode=0o700)
    environment = driver_environment(home)

    # Fixtures start first, so their own window ordering is not counted against the driver.
    native = root / "native"
    native.mkdir()
    for name in ("other-file.txt", "target-file.txt"):
        (native / name).write_text("Owned benchmark fixture.\n")
    app, binary = bench.compile_fixture(native)
    start_process(stack, bench, [str(binary)], env={
        **environment, "GODSPEED_BENCH_FIXTURE_ROOT": str(native), "GODSPEED_TEST_PASSIVE": "1",
    })
    state = read_json(native / "state.json")
    if not wait_for(state, lambda _: True, 8):
        raise RuntimeError("The native fixture did not start")
    sheet_app, sheet_state = start_sheet_fixture(stack, bench, root)

    events, marks = root / "events.jsonl", root / "marks.jsonl"
    marks.touch(mode=0o600)

    def mark(kind, ident, **extra):
        with marks.open("a") as log:
            log.write(json.dumps({"wall": time.time(), "mark": kind, "id": ident, **extra}) + "\n")

    watcher = start_process(stack, bench, [str(sentinel), "--out", str(events),
                                           "--duration", str(duration)], env=environment)
    if not wait_for(lambda: analyzer.load(events)[0],
                    lambda items: any(i.get("e") == "key" and i.get("own") is True for i in items), 10):
        raise RuntimeError("The sentinel did not start typing into its own window")

    log = (root / "driver.log").open("wb")
    stack.callback(log.close)
    client = make_client(bench, driver, environment, log)
    stack.callback(client.close)
    client.handshake()
    details = []

    def job(ident, action):
        mark("job_start", ident)
        ok, reason = False, None
        try:
            ok = bool(action())
        except Exception as error:  # A failed job is a result; the other jobs still run.
            reason = "{}: {}".format(type(error).__name__, error)[:300]
        finally:
            mark("job_end", ident, ok=ok)
        details.append({"id": ident, "ok": ok, "reason": reason})

    def set_and_click():
        before = state()["activations"]
        text = "Sentinel batch document"
        reply = call(client, background(app, steps=[
            {"tool": "set_value", "label": "Benchmark document", "value": text},
            {"tool": "click", "label": "target-file.txt"},
        ], done_when=[{"field": "Benchmark document", "equals": text},
                      {"text": "Selected: target-file.txt"}]))
        after = wait_for(state, lambda s: s["document"] == text and s["selected"] == "target-file.txt", 3)
        return succeeded(reply) and after and after["activations"] == before

    def sheet():
        text = "sentinel-sheet.txt"
        reply = call(client, background(sheet_app, steps=[
            {"tool": "set_value", "label": "Sheet input", "value": text},
        ], done_when=[{"field": "Sheet input", "equals": text}]))
        return succeeded(reply) and wait_for(sheet_state, lambda s: s["sheet"] == text, 3)

    def cancel():
        first = "Sentinel cancel started"
        ident = client.send("tools/call", {"name": "batch", "arguments": background(app, steps=[
            {"tool": "set_value", "label": "Benchmark document", "value": first},
            {"tool": "wait", "text": "Never emitted by this fixture", "timeout_ms": 20000},
            {"tool": "set_value", "label": "Benchmark document", "value": "Written after cancel"},
        ])})
        if not wait_for(state, lambda s: s["document"] == first, 8):
            return False
        mark("cancel_sent", "cancel")
        client.send("notifications/cancelled", {"requestId": ident}, notify=True)
        reply = client.receive(ident, 8)[0]
        mark("cancel_done", "cancel")
        result = reply.get("result", {})
        receipt = result.get("_meta", {}).get("godspeed/batch", {})
        time.sleep(0.3)
        return (result.get("isError") is True and receipt.get("stop") == "cancelled"
                and state()["document"] == first)

    job("batch", set_and_click)
    job("sheet", sheet)
    job("cancel", cancel)
    skipped = [{"id": "drag", "reason": "No passive fixture with real drag handling. The "
                "OpenComputerUseFixture pad activates itself or uses a command bridge."}]
    if ardia:
        job("ardia", lambda: ardia_job(root))
    else:
        skipped.append({"id": "ardia", "reason": "GODSPEED_SENTINEL_ARDIA is not 1."})

    # The sentinel stops itself after --duration, which is what writes the stop event.
    try:
        watcher.wait(timeout=duration + 15)
    except subprocess.TimeoutExpired:
        pass  # Cleanup stops it. The missing stop event fails the gate.

    report = analyzer.gate(events, marks)
    report.update({"driver": str(driver), "job_details": details, "skipped": skipped,
                   "sentinel_exit": watcher.poll()})
    report["passed"] = report["passed"] and watcher.poll() == 0
    return report


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


def main():
    if os.environ.get("GODSPEED_LIVE_SENTINEL") != "1":
        print(REFUSAL, file=sys.stderr)
        return 2
    for signum in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, interrupted)
    keep = os.environ.get("GODSPEED_SENTINEL_OUT")
    if keep:
        keep = Path(keep).resolve()
        keep.mkdir(mode=0o700, parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="gs-sentinel-") as directory:
        root = Path(directory)
        try:
            with ExitStack() as stack:
                report = run(root, stack)
        finally:
            if keep:
                for name in ("events.jsonl", "marks.jsonl", "driver.log"):
                    if (root / name).is_file():
                        shutil.copyfile(root / name, keep / name)
    text = json.dumps(report, indent=2)
    if keep:
        (keep / "report.json").write_text(text + "\n")
    print(text)
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
