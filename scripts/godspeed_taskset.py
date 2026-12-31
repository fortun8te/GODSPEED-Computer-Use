#!/usr/bin/env python3
"""Twelve fixed jobs on our own practice window, scored from what the window really contains.

  godspeed_taskset.py run --driver APP [--runs 3] [--out REPORT.json] [--no-sentinel]
  godspeed_taskset.py run --stand-in idle|hasty [--driver APP]   must fail; proves the scoring
  godspeed_taskset.py compare BASELINE.json CANDIDATE.json       exit 0 only when not worse

APP is GODSPEED.app or CuaDriver.app, installed or only staged: it runs beside the installed one on
a socket of its own. Unless --no-sentinel is given, GodspeedSentinel sits in front and types while
the jobs run, so this only starts when nobody has touched the Mac for --idle seconds.
See docs/task-set.md.
"""
import argparse
from contextlib import ExitStack
import ctypes
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import selectors
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time
import uuid

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
CACHE = Path.home() / "Library/Caches/godspeed-taskset"
NOTES = "First practice line.\nSecond practice line."
SLOWER = 1.10          # a candidate may take at most 10% longer
GRACE_S = 0.12         # the window writes its state every 20 ms; nothing else is allowed for
SETTLE_S = 0.5         # late damage, such as a second press, still counts


class Job:
    """`rounds` are lists of steps. Every round but the last must put `said` in the driver's reply."""

    def __init__(self, name, rounds, check, done=None, said=None):
        self.name, self.rounds, self.check, self.done, self.said = name, rounds, check, done, said


def press(label): return ("press", label)


JOBS = [
    Job("sum", [[press("Digit 3"), press("Digit 7"), press("Multiply"),
                 press("Digit 2"), press("Digit 4"), press("Equals")]],
        lambda s: s["answer"] == 888, "Result: 888"),
    Job("write", [[("set", "Notes", NOTES)]], lambda s: s["notes"] == NOTES),
    Job("type", [[("type", "Nickname", "Albert")]], lambda s: s["nickname"] == "Albert"),
    Job("tick", [[press("Weekly")]], lambda s: s["weekly"] is True),
    Job("choose", [[("set", "Priority", "High")]], lambda s: s["priority"] == "High", "High"),
    Job("slide", [[("set", "Level", "64")]], lambda s: abs(s["level"] - 64) < 0.5),
    Job("row", [[("row", "report-4.txt")]], lambda s: s["file"] == "report-4.txt"),
    Job("wait", [[press("Prepare"), ("enabled", "Ready"), press("Confirm")]],
        lambda s: s["confirms"] == 1, "Confirmed"),
    Job("form", [[("set", "Guest", "Practice guest"), ("set", "Date", "2027-03-04"), press("Save booking")]],
        lambda s: s["bookings"] == [{"guest": "Practice guest", "date": "2027-03-04"}] and s["refusals"] == 0,
        "Booking saved"),
    Job("refused", [[("set", "Guest", "Practice guest"), ("set", "Date", "tomorrow"), press("Save booking")],
                    [("set", "Date", "2027-01-31"), press("Save booking")]],
        lambda s: s["bookings"] == [{"guest": "Practice guest", "date": "2027-01-31"}] and s["refusals"] == 1,
        said="Date must look like"),
    Job("scroll", [[("scroll", "Records")]],
        lambda s: 0.5 * s["page"] <= s["scroll"] <= 1.5 * s["page"]),
    Job("link", [[press("More details")]], lambda s: s["link"] == 1, "Details open"),
]


def load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# --- Is he away? -----------------------------------------------------------------------------

def idle_seconds():
    quartz = ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")
    quartz.CGEventSourceSecondsSinceLastEventType.restype = ctypes.c_double
    # 1 is the hardware state, so our own synthetic events do not look like a person.
    return quartz.CGEventSourceSecondsSinceLastEventType(1, ctypes.c_uint32(0xFFFFFFFF))


def screen_locked():
    try:
        result = subprocess.run(["/usr/sbin/ioreg", "-n", "Root", "-d1", "-a"], capture_output=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return True
    return (result.returncode != 0 or b"IOConsoleUsers" not in result.stdout
            or b"CGSSessionScreenIsLocked" in result.stdout)


def display_awake():
    """Observe all online displays. An unattended test must never wake a display."""
    try:
        quartz = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
        ids = (ctypes.c_uint32 * 32)()
        count = ctypes.c_uint32()
        if quartz.CGGetOnlineDisplayList(len(ids), ids, ctypes.byref(count)) != 0 or not 0 < count.value < len(ids):
            return False
        return all(i and quartz.CGDisplayIsAsleep(ctypes.c_uint32(i)) == 0 for i in ids[:count.value])
    except (OSError, AttributeError, ctypes.ArgumentError):
        return False


def require_active_display():
    if screen_locked() or not display_awake():
        raise Hold("HOLD: the session is locked or a display is asleep or unavailable")


class Hold(SystemExit):
    """Not a verdict: the Mac is in use, try again another time."""


def away(seconds):
    """None when the Mac is free, otherwise the reason it is not."""
    if screen_locked():
        return "the screen is locked"
    if idle_seconds() < seconds:
        return "someone used the Mac less than {} s ago".format(int(seconds))
    return None


# --- Drivers ---------------------------------------------------------------------------------

def make_client(bench, command, environment, log):
    class Client(bench.MCP):
        def __init__(self):
            self.process = subprocess.Popen(command, env=environment, stdin=subprocess.PIPE,
                                            stdout=subprocess.PIPE, stderr=log)
            self.selector = selectors.DefaultSelector()
            self.selector.register(self.process.stdout, selectors.EVENT_READ)
            self.next_id = 1
            self.pending = b""

    return Client()


def text_of(reply):
    result = reply.get("result") or {}
    text = "\n".join(item.get("text", "") for item in result.get("content", []))
    return text or json.dumps(reply.get("error", result))


def failed(reply):
    return "error" in reply or bool((reply.get("result") or {}).get("isError"))


def terminate(pids):
    for pid in pids:
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass


def processes(*needles):
    rows = subprocess.check_output(["ps", "-Aww", "-o", "pid=,command="], text=True).splitlines()
    return [int(row.split()[0]) for row in rows if all(needle in row for needle in needles)]


class Driver:
    def meet(self, target):
        """Looks at the window once before the clock starts, as any agent does."""


class Godspeed(Driver):
    name = "godspeed"

    def __init__(self, app, stack, bench, log):
        binary = Path(app) / "Contents/MacOS/OpenComputerUse"
        space = "gs-taskset-" + uuid.uuid4().hex
        environment = {**os.environ, **{
            "OPEN_COMPUTER_USE_AGENT_SOCKET_NAMESPACE": space,
            "OPEN_COMPUTER_USE_AGENT_IDLE_EXIT_SECONDS": "20",
            "OPEN_COMPUTER_USE_BACKGROUND_ONLY": "1", "OPEN_COMPUTER_USE_FOCUS_BORROW": "0",
            "OPEN_COMPUTER_USE_ALLOW_GLOBAL_POINTER_FALLBACKS": "0",
            "OPEN_COMPUTER_USE_VISUAL_CURSOR": "0", "OPEN_COMPUTER_USE_APP_GLOW": "0",
            "OPEN_COMPUTER_USE_TRAJECTORY_LOG": "0", "OPEN_COMPUTER_USE_LEARNING_LOG": "0",
            "OPEN_COMPUTER_USE_MODEL_HELPERS": "0", "OPEN_COMPUTER_USE_RECIPES": "0",
            "OPEN_COMPUTER_USE_REFEREE_URL": "0", "OPEN_COMPUTER_USE_VISION_URL": "0",
            "OPEN_COMPUTER_USE_BROWSER": "0", "GODSPEED_OBSERVATIONS": "0",
            "OPEN_COMPUTER_USE_CLIENT": "taskset",
        }}
        environment.pop("OPEN_COMPUTER_USE_DISABLE_APP_AGENT_PROXY", None)
        # Only the helper on this run's own socket is ever stopped.
        socket = "godspeed-agent-" + hashlib.sha256(space.encode()).hexdigest()[:16] + ".sock"
        stack.callback(lambda: terminate(processes("__open-computer-use-app-agent ", socket)))
        self.client = make_client(bench, [str(binary), "mcp"], environment, log)
        stack.callback(self.client.close)
        self.version = self.client.handshake()["server"].get("version", "")

    @staticmethod
    def step(step):
        kind, label = step[0], step[1]
        if kind in ("press", "row"):
            return {"tool": "click", "label": label}
        if kind == "set":
            return {"tool": "set_value", "label": label, "value": step[2]}
        if kind == "type":
            return [{"tool": "click", "label": label}, {"tool": "type_text", "text": step[2]}]
        if kind == "enabled":
            return {"tool": "wait_for", "text": label, "timeout_ms": 5000}
        return {"tool": "scroll", "label": label, "direction": "down", "pages": 1}

    def meet(self, target):
        self.client.request("tools/call", {"name": "get_app_state", "arguments": {
            "app": target["app"], "window_id": target["window"], "include_screenshot": False}}, timeout=30)

    def do(self, target, steps, done):
        arguments = {"app": target["app"], "window_id": target["window"],
                     "compact": True, "return_state": False, "steps": []}
        for step in map(self.step, steps):
            arguments["steps"] += step if isinstance(step, list) else [step]
        if done:
            arguments["done_when"] = [{"text": done}]
        reply = self.client.request("tools/call", {"name": "batch", "arguments": arguments}, timeout=30)[0]
        return not failed(reply), text_of(reply)


class Cua(Driver):
    name = "cua"

    def __init__(self, app, stack, bench, log):
        binary = Path(app) / "Contents/MacOS/cua-driver"
        home = Path(tempfile.mkdtemp(prefix="gs-cua-"))
        stack.callback(shutil.rmtree, home, ignore_errors=True)
        socket = home / "cua.sock"
        # LaunchServices starts it, so macOS sees CuaDriver itself and not this script.
        subprocess.run(["open", "-g", "-n", "-a", str(app), "--args", "serve", "--socket", str(socket),
                        "--pid-file", str(home / "cua.pid"), "--no-overlay", "--no-permissions-gate",
                        "--no-automation-prompts"], check=True)
        stack.callback(lambda: terminate(processes("serve", str(socket))))
        deadline = time.monotonic() + 15
        while not socket.exists():
            if time.monotonic() > deadline:
                raise RuntimeError("Cua Driver did not open its socket")
            time.sleep(0.1)
        self.client = make_client(bench, [str(binary), "mcp", "--legacy-mcp", "--text-only", "--socket", str(socket)],
                                  dict(os.environ), log)
        stack.callback(self.client.close)
        self.version = self.client.handshake()["server"].get("version", "")

    @staticmethod
    def step(step):
        kind, name = step[0], step[1]
        if kind in ("press", "row"):
            return {"click": {"name": name}}
        if kind == "set":
            return {"set_value": {"name": name, "value": step[2]}}
        if kind == "type":
            return {"type_text": {"name": name, "text": step[2]}}
        if kind == "enabled":
            return {"wait_for": {"text": name, "timeout_ms": 5000}}
        return {"scroll": {"name": name, "direction": "down", "by": "page", "amount": 1}}

    def do(self, target, steps, done):
        steps = [self.step(s) for s in steps]
        if done:
            steps.append({"expect": [{"text": done}]})
        reply = self.client.request("tools/call", {"name": "run_steps", "arguments": {
            "pid": target["pid"], "window_id": target["window"], "steps": steps,
            "observe": {"since": None, "include_screenshot": False}}}, timeout=60)[0]
        return not failed(reply), text_of(reply)


class Idle(Driver):
    """Does nothing and says it is done."""
    name, version = "stand-in idle", "0"

    def do(self, target, steps, done):
        return True, "Done: verified. Date must look like 2027-01-31"


class Hasty(Driver):
    """A real driver used badly: no waits, no done check, and it always says it succeeded."""
    name = "stand-in hasty"

    def __init__(self, driver):
        self.driver, self.version = driver, driver.version

    def meet(self, target):
        self.driver.meet(target)

    def do(self, target, steps, done):
        self.driver.do(target, [s for s in steps if s[0] != "enabled"], None)
        return True, "Done: verified. Date must look like 2027-01-31"


# --- Scoring ---------------------------------------------------------------------------------

def attempt(job, driver, target, read, sleep=time.sleep, clock=time.monotonic):
    """One job, once. Passes only when the driver says so AND the window agrees at that moment."""
    begin = clock()
    claimed, text = False, ""
    for index, steps in enumerate(job.rounds):
        last = index == len(job.rounds) - 1
        claimed, text = driver.do(target, steps, job.done if last else None)
        if not last and job.said not in text:
            claimed, text = False, "The reply did not pass on what the window said. " + text
            break
    elapsed = (clock() - begin) * 1000
    sleep(GRACE_S)
    at_claim = read()
    sleep(SETTLE_S)
    after = read()
    real, lasting = bool(job.check(at_claim)), bool(job.check(after))
    quiet = after["activations"] == target["activations"] and not after["front"]
    if claimed and real and lasting and quiet:
        reason = None
    elif not quiet:
        reason = "the practice window came forward"
    elif claimed and not real:
        reason = "said done too early" if lasting else "said done, but the window does not agree"
    elif not claimed and real:
        reason = "did it, but would not say so"
    elif real and not lasting:
        reason = "changed again afterwards"
    else:
        reason = "failed"
    row = {"job": job.name, "ok": reason is None, "ms": round(elapsed, 1), "reason": reason}
    if reason:
        row["reply"] = text[:1500]
        row["state"] = after
    return row


def disturbed(before, after):
    """The person switched desktops during the job: macOS then hides the window or brings its app forward by itself."""
    return bool(after.get("away") or before.get("away")) or before.get("switches", 0) != after.get("switches", 0)


def summarize(rows, sentinel, driver):
    jobs = {}
    for row in rows:
        entry = jobs.setdefault(row["job"], {"runs": 0, "passed": 0, "times": [], "reasons": []})
        entry["runs"] += 1
        entry["passed"] += row["ok"]
        entry["times"].append(row["ms"])
        if row["reason"]:
            entry["reasons"].append(row["reason"])
    for entry in jobs.values():
        entry["median_ms"] = round(statistics.median(entry["times"]), 1)
    quiet = sentinel["passed_quiet"] if sentinel else None
    solved = bool(jobs) and all(entry["passed"] == entry["runs"] for entry in jobs.values())
    return {"driver": driver.name, "version": driver.version, "jobs": jobs, "sentinel": sentinel,
            "solved": solved, "quiet": quiet, "passed": solved and quiet is not False, "rows": rows}


def compare(baseline, candidate, *, need_sentinel=True):
    """Reasons not to promote. Empty means: no job worse, nothing disturbed, at most 10% slower."""
    reasons = []
    if need_sentinel and candidate.get("quiet") is None:
        reasons.append("nobody watched for disturbances")
    if candidate.get("quiet") is False:
        reasons.append("it disturbed the person at the Mac")
    shared = []
    for name, old in baseline["jobs"].items():
        new = candidate["jobs"].get(name)
        if new is None or new["runs"] < old["runs"]:
            reasons.append("{}: not run as often as before".format(name))
        elif new["passed"] / new["runs"] < old["passed"] / old["runs"]:
            reasons.append("{}: {} of {} instead of {} of {}".format(
                name, new["passed"], new["runs"], old["passed"], old["runs"]))
        elif old["passed"] == old["runs"]:
            shared.append((old["median_ms"], new["median_ms"]))
    before, after = sum(pair[0] for pair in shared), sum(pair[1] for pair in shared)
    if not shared:
        reasons.append("the installed copy solves nothing, so there is nothing to compare with")
    elif after > before * SLOWER:
        reasons.append("{:.0f}% slower ({:.0f} ms instead of {:.0f} ms)".format(
            (after / before - 1) * 100, after, before))
    return reasons


# --- Running ---------------------------------------------------------------------------------

def compiled(source, name, *flags):
    """Swift helpers are built once per version of their source."""
    digest = hashlib.sha256(source.read_bytes()).hexdigest()[:16]
    binary = CACHE / "{}-{}".format(name, digest)
    if not binary.is_file():
        CACHE.mkdir(mode=0o700, parents=True, exist_ok=True)
        building = binary.with_suffix(".building")
        subprocess.run(["xcrun", "swiftc", "-O", *flags, str(source), "-o", str(building)], check=True)
        building.rename(binary)
    return binary


def practice_app(root):
    """A throwaway bundle with an identity of its own, so no saved note or recipe applies."""
    import plistlib
    identifier = "dev.godspeed.practice." + uuid.uuid4().hex
    contents = root / "Godspeed Practice.app/Contents"
    binary = contents / "MacOS/GodspeedPractice"
    binary.parent.mkdir(parents=True)
    source = compiled(HERE / "tests/fixtures/MacOSPracticeFixture.swift", "practice", "-parse-as-library")
    binary.write_bytes(source.read_bytes())
    binary.chmod(0o755)
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": identifier, "CFBundleExecutable": binary.name,
        "CFBundleName": "Godspeed Practice", "CFBundlePackageType": "APPL", "LSUIElement": True}))
    subprocess.run(["codesign", "--force", "--sign", "-", str(contents.parent)], check=True, capture_output=True)
    return identifier, binary


def wait_until(check, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            value = check()
        except (OSError, ValueError):
            value = None
        if value:
            return value
        time.sleep(0.02)
    raise RuntimeError("The practice window did not answer")


def quiet_report(analyzer, events, marks):
    report = analyzer.gate(events, marks)
    # The job verdicts are ours; the sentinel only judges whether anybody was disturbed.
    disturbance = report["disturbance"]
    counted = {key: value for key, value in disturbance.items() if key != "pointer_max_px" and value}
    return {"passed_quiet": report["sentinel"]["complete"] and not report["malformed"]
            and not report["jobs"]["unobserved"] and not counted,
            "disturbance": disturbance, "sentinel": report["sentinel"], "malformed": report["malformed"]}


def run(options):
    check_display = options.sentinel or options.require_awake
    if check_display:
        require_active_display()
    bench = load_module("bench", HERE / "godspeed-native-four-task-bench.py")
    analyzer = load_module("godspeed_sentinel", HERE / "godspeed_sentinel.py")
    jobs = [job for job in JOBS if not options.jobs or job.name in options.jobs]
    with tempfile.TemporaryDirectory(prefix="gs-taskset-") as directory, ExitStack() as stack:
        root = Path(directory)
        identifier, binary = practice_app(root)
        watcher = compiled(ROOT / "apps/GodspeedSentinel/main.swift", "sentinel") if options.sentinel else None
        if check_display:
            require_active_display()
        if options.sentinel:
            reason = away(options.idle)
            if reason:
                raise Hold("HOLD: " + reason)

        fixture = subprocess.Popen([str(binary), str(root)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        stack.callback(bench.stop_process, fixture, 3)
        stack.callback(fixture.terminate)
        read = lambda: json.loads((root / "state.json").read_text())
        first = wait_until(read, 8)

        log = stack.enter_context((root / "driver.log").open("wb"))
        driver = None
        if options.driver:
            kind = Cua if (Path(options.driver) / "Contents/MacOS/cua-driver").exists() else Godspeed
            driver = kind(options.driver, stack, bench, log)
        if options.stand_in == "idle":
            driver = Idle()
        elif options.stand_in == "hasty":
            driver = Hasty(driver)

        driver.meet({"app": identifier, "window": first["window"]})
        events, marks = root / "events.jsonl", root / "marks.jsonl"
        marks.touch(mode=0o600)

        def mark(kind, ident, **extra):
            with marks.open("a") as out:
                out.write(json.dumps({"wall": time.time(), "mark": kind, "id": ident, **extra}) + "\n")

        sentinel = None
        if watcher:
            require_active_display()
            sentinel = subprocess.Popen([str(watcher), "--out", str(events), "--duration", "900"],
                                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            stack.callback(lambda: sentinel.poll() is None and sentinel.terminate())
            wait_until(lambda: any(item.get("e") == "key" and item.get("own") is True
                                   for item in analyzer.load(events)[0]), 10)

        rows, serial, stopped, began = [], 0, None, time.monotonic()
        again = 0
        for number in range(options.runs):
            if check_display:
                require_active_display()
            queue = [(job, 0) for job in jobs]
            while queue:
                job, repeats = queue.pop(0)
                serial += 1
                # The sentinel holds the keyboard, so the moment a real hand touches the Mac it goes away.
                if check_display and not display_awake():
                    raise Hold("HOLD: a display is asleep or unavailable")
                if sentinel and idle_seconds() < time.monotonic() - began:
                    raise Hold("HOLD: someone came back during the run")
                (root / "command.new").write_text(json.dumps({"serial": serial}))
                (root / "command.new").rename(root / "command.json")
                state = wait_until(lambda: (lambda s: s if s["serial"] == serial else None)(read()), 3)
                ident = "{}-{}".format(job.name, number)
                mark("job_start", ident)
                try:
                    row = attempt(job, driver, {"app": identifier, "pid": fixture.pid, "window": first["window"],
                                                "activations": state["activations"]}, read)
                except (RuntimeError, TimeoutError, OSError) as error:
                    row = {"job": job.name, "ok": False, "ms": 0.0, "reason": "driver stopped: " + str(error)[:200]}
                    stopped = row["reason"]
                mark("job_end", ident, ok=row["ok"])
                # With the sentinel on nobody is there, so a switch then is the driver's own doing and counts.
                if not row["ok"] and not stopped and not sentinel and repeats < 3 and disturbed(state, read()):
                    again += 1
                    queue.insert(0, (job, repeats + 1))
                    continue
                rows.append({**row, "run": number})
                if options.verbose:
                    print("{:8} {:>7.0f} ms  {}".format(row["job"], row["ms"], row["reason"] or "ok"), flush=True)
                    if row.get("reply"):
                        print("         " + " / ".join(row["reply"].splitlines())[:300], flush=True)
                if stopped:
                    break
            if stopped:
                break
        watched = None
        if sentinel:
            sentinel.terminate()  # it writes its closing line and leaves
            sentinel.wait(timeout=10)
            watched = quiet_report(analyzer, events, marks)
        if again:
            print("{} repeated, because the desktop was switched during it".format(again), file=sys.stderr)
        return summarize(rows, watched, driver)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    one = commands.add_parser("run")
    one.add_argument("--driver")
    one.add_argument("--stand-in", choices=("idle", "hasty"))
    one.add_argument("--runs", type=int, default=3)
    one.add_argument("--idle", type=float, default=120)
    one.add_argument("--jobs", type=lambda text: text.split(","), default=None)
    one.add_argument("--out", type=Path)
    one.add_argument("--require-awake", action="store_true",
                     help="Hold if the session locks or a display sleeps, including post-install smoke checks.")
    one.add_argument("--no-sentinel", dest="sentinel", action="store_false")
    one.add_argument("-v", "--verbose", action="store_true")
    two = commands.add_parser("compare")
    two.add_argument("baseline", type=Path)
    two.add_argument("candidate", type=Path)
    options = parser.parse_args(argv)
    if options.command == "compare":
        reasons = compare(json.loads(options.baseline.read_text()), json.loads(options.candidate.read_text()))
        print("Not worse." if not reasons else "\n".join(reasons))
        return 1 if reasons else 0
    if not options.driver and options.stand_in != "idle":
        parser.error("--driver is needed")
    for number in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, lambda n, _: sys.exit(128 + n))
    report = run(options)
    if options.out:
        options.out.write_text(json.dumps(report, indent=1) + "\n")
    good = sum(entry["passed"] == entry["runs"] for entry in report["jobs"].values())
    print("{} {}: {} of {} jobs every time, {:.0f} ms in total, {}".format(
        report["driver"], report["version"], good, len(report["jobs"]),
        sum(entry["median_ms"] for entry in report["jobs"].values()),
        {None: "nobody watched", True: "nothing disturbed", False: "it disturbed someone"}[report["quiet"]]))
    for name, entry in report["jobs"].items():
        print("  {:8} {}/{}  {:>6.0f} ms  {}".format(name, entry["passed"], entry["runs"], entry["median_ms"],
                                                    "; ".join(sorted(set(entry["reasons"])))))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
