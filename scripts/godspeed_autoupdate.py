#!/usr/bin/env python3
"""Installs a newer Cua Driver or Godspeed by itself, and only when the newer one proves it is not worse.

  godspeed_autoupdate.py run [--product cua|godspeed]   one careful attempt; says HOLD when now is not the moment
  godspeed_autoupdate.py offer GODSPEED.app             put a signed Godspeed build forward for the next run
  godspeed_autoupdate.py status                         what is installed, offered and refused

In order: newer version, same signature requirement, nobody at the Mac and nothing being controlled, the task set
on the installed copy and on the new one (no job worse, zero disturbances, at most 10% slower), keep the old copy,
install, then check version, permissions and one smoke task. Any failure after the install puts the old copy back.
What it is about to replace is written down first, so a run that is stopped halfway is undone by the next one.
No model is called and nothing keeps running. See docs/update-policy.md.

For tests: run --dest DIR --state DIR --candidate APP works on another folder and never touches the live apps.
"""
import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import godspeed_taskset as taskset  # noqa: E402

APPLICATIONS = Path("/Applications")
STATE = Path.home() / "Library/Application Support/Godspeed/updates"
LSREGISTER = ("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework"
              "/Support/lsregister")
AWAY_S = 600       # nobody touched the Mac
UNUSED_S = 600     # no agent controlled anything
RUNS = 3
STRIKES = 3        # a measured refusal may be bad luck, so it gets three separate days
LATEST_S = 900     # no install later than this after the start: the night job is stopped after 25 minutes
BEGAN = time.monotonic()


class Hold(Exception):
    """Not now. Nothing was changed; the next run tries again."""


class Refused(Exception):
    def __init__(self, reason, final=False):
        super().__init__(reason)
        self.final = final


def sh(*command, **options):
    return subprocess.run([str(part) for part in command], capture_output=True, text=True, **options)


def version(app):
    """(2, 2, 3, 383): the marketing version, then the build number."""
    info = plistlib.loads((Path(app) / "Contents/Info.plist").read_bytes())
    short, build = str(info.get("CFBundleShortVersionString", "0")), str(info.get("CFBundleVersion", "0"))
    # 2.2.3-beta sorts before 2.2.3 and is never offered by either source, so it simply does not count.
    if not re.fullmatch(r"\d+(\.\d+)*", short):
        raise Refused("version {} is not a release".format(short), final=True)
    numbers = [int(part) for part in short.split(".")]
    return tuple(numbers + [0] * (3 - len(numbers))) + ((int(build),) if build.isdigit() else (0,))


def spoken(app):
    short_and_build = version(app)
    return ".".join(map(str, short_and_build[:3])) + (" ({})".format(short_and_build[3]) if short_and_build[3] else "")


def fingerprint(app):
    seal = Path(app) / "Contents/_CodeSignature/CodeResources"
    return hashlib.sha256(seal.read_bytes() + (Path(app) / "Contents/Info.plist").read_bytes()).hexdigest()[:24]


def clone(source, target):
    """On APFS the copy shares its blocks, so a kept version costs almost nothing.
    It gets its name only when it is complete: a run stopped halfway leaves no app that looks finished."""
    target = Path(target)
    target.parent.mkdir(parents=True, exist_ok=True)
    new = target.with_name("." + target.name + ".new")
    if new.exists():
        shutil.rmtree(new)
    subprocess.run(["cp", "-cRp", str(source), str(new)], check=True, capture_output=True)
    if target.exists():
        shutil.rmtree(target)
    new.rename(target)


def trash(path):
    """Moves aside, never deletes. The name says what it was."""
    if Path(path).exists():
        stamp = time.strftime("%Y%m%d-%H%M%S")
        shutil.move(str(path), str(Path.home() / ".Trash" / "{} old {}.app".format(Path(path).stem, stamp)))


class Product:
    bundle = requirement = key = title = None

    def __init__(self, dest):
        self.app = Path(dest) / self.bundle
        self.live = Path(dest) == APPLICATIONS

    def signed(self, app):
        """Empty when macOS would see this as the same app and keep its permissions."""
        checked = sh("codesign", "--verify", "--deep", "--strict", "-R=" + self.requirement, app)
        return "" if checked.returncode == 0 else (checked.stderr.strip().splitlines() or ["not signed"])[0]

    def fetch(self, work, offered):
        raise NotImplementedError

    def install(self, app):
        raise NotImplementedError

    def permissions(self):
        """Empty when macOS still grants what the app needs."""
        raise NotImplementedError


class Cua(Product):
    key, title, bundle = "cua", "Cua Driver", "CuaDriver.app"
    requirement = ('identifier "com.trycua.driver" and anchor apple generic and '
                   'certificate 1[field.1.2.840.113635.100.6.2.6] and '
                   'certificate leaf[field.1.2.840.113635.100.6.1.13] and '
                   'certificate leaf[subject.OU] = YCK386LBJ7')

    @property
    def binary(self):
        return self.app / "Contents/MacOS/cua-driver"

    def fetch(self, work, offered):
        found = json.loads(sh(self.binary, "check-update", "--json", "--no-cache").stdout or "{}")
        if found.get("error") or "update_available" not in found:
            raise Hold("could not ask for a newer Cua Driver")
        if not found["update_available"]:
            return None
        latest = found["latest_version"]
        if not re.fullmatch(r"\d+\.\d+\.\d+", latest):
            raise Refused("the newest version is called {!r}, which is not a release".format(latest[:40]))
        base = "https://github.com/trycua/cua/releases/download/cua-driver-rs-v{0}/".format(latest)
        name = "cua-driver-rs-{}-darwin-{}.tar.gz".format(latest, os.uname().machine)
        for item in ("checksums.txt", name):
            got = sh("curl", "-fsSL", "--proto", "=https", "--max-time", "300", "-o", work / item, base + item)
            if got.returncode:
                raise Hold("could not download Cua Driver " + latest)
        # The sums only catch a broken download; who made it is decided by the signature.
        sums = dict(reversed(line.split(maxsplit=1)) for line in (work / "checksums.txt").read_text().splitlines()
                    if len(line.split()) == 2)
        digest = hashlib.sha256((work / name).read_bytes()).hexdigest()
        if digest not in (sums.get(name), sums.get("*" + name)):
            raise Refused("the download does not match its published checksum")
        box = work / "unpacked"
        box.mkdir()
        if sh("tar", "-xzf", work / name, "-C", box).returncode:
            raise Refused("the download could not be unpacked")
        apps = [path for path in box.glob("**/" + self.bundle) if path.is_dir() and not path.is_symlink()]
        if len(apps) != 1:
            raise Refused("the download holds no single " + self.bundle)
        return apps[0]

    def signed(self, app):
        wrong = super().signed(app)
        if not wrong:  # also notarized and not revoked
            checked = sh("spctl", "--assess", "--type", "execute", app)
            wrong = "" if checked.returncode == 0 else "Apple's check says no: " + checked.stderr.strip()[:120]
        return wrong

    def install(self, app):
        taskset.terminate(taskset.processes(str(self.binary) + " serve"))
        trash(self.app)
        clone(app, self.app)
        if not self.live:
            return
        sh(LSREGISTER, "-f", self.app)
        sh(self.binary, "telemetry", "disable", timeout=20)
        # Started even when it was off: the permission check below asks the running helper.
        sh("open", "-g", "-a", self.app, "--args", "serve")

    def permissions(self):
        if not self.live:
            return ""  # the smoke task clicks through Accessibility, which is the real proof
        for _ in range(30):
            try:
                now = json.loads(sh(self.binary, "permissions", "status", "--json", timeout=20).stdout)
                missing = [name for name in ("accessibility", "screen_recording") if now.get(name) is not True]
                if now.get("daemon_running") and not missing:
                    return ""
            except (ValueError, subprocess.TimeoutExpired):
                missing = ["an answer about permissions"]
            time.sleep(0.5)
        return "missing: " + (", ".join(missing) or "its background helper")


class Godspeed(Product):
    key, title, bundle = "godspeed", "Godspeed", "GODSPEED.app"

    def __init__(self, dest):
        super().__init__(dest)
        # Read once, before anything is replaced: a candidate must be the same app to macOS as this copy.
        shown = sh("codesign", "-d", "-r-", self.app)
        found = re.search(r"designated => (.+)", shown.stdout + shown.stderr)
        self.requirement = found.group(1) if found else "never"

    def fetch(self, work, offered):
        return offered if offered.is_dir() else None

    def install(self, app):
        # Its own installer knows which helper may be stopped and which connections must live on.
        with tempfile.TemporaryDirectory(prefix="gs-install-") as directory:
            staged = Path(directory) / self.bundle
            clone(app, staged)
            done = sh(HERE / "install-godspeed-local.sh", "--install-staged", staged,
                      env={**os.environ, "GODSPEED_INSTALL_DIR": str(self.app.parent)})
        if done.returncode:
            raise RuntimeError("the installer stopped: " + (done.stderr or done.stdout).strip()[-200:])

    def permissions(self):
        guard = Path.home() / "bin/app-identity"
        if not guard.exists():
            return self.signed(self.app)
        rows = json.loads(sh(guard, "--json", env={**os.environ, "APP_IDENTITY_ROOT": str(self.app.parent)}).stdout)
        mine = next(row for row in rows if row["app"] == "GODSPEED")
        return "" if mine["ok"] else mine["detail"]


PRODUCTS = {"cua": Cua, "godspeed": Godspeed}


# --- The moment ------------------------------------------------------------------------------

def controlled():
    """The reason an agent may be busy with the Mac, or None."""
    if "an agent is working" in sh("pmset", "-g", "assertions").stdout:
        return "Cua Driver is controlling an app"
    for folder in ("trajectories", "live"):
        for path in (Path.home() / ".godspeed" / folder).glob("*"):
            try:
                if time.time() - path.stat().st_mtime < UNUSED_S:
                    return "Godspeed was used in the last {} minutes".format(UNUSED_S // 60)
            except OSError:
                pass
    return None


def idle_cpu():
    """Percent of the processor nobody uses, over two seconds. The load average also counts sleepers on disk."""
    rows = sh("iostat", "-n0", "-c", "2", "-w", "2").stdout.split("\n")
    try:
        return int(rows[-2].split()[2])
    except (IndexError, ValueError):
        return 0


def right_moment():
    reason = taskset.away(AWAY_S) or controlled()
    if not reason and idle_cpu() < 20:
        reason = "the Mac is too busy to measure anything"
    if reason:
        raise Hold(reason)


# --- The work --------------------------------------------------------------------------------

def run_and_stop_politely(command, seconds, grace=10):
    """Its error text. Stopped or too late, the task set first gets the time to put its own windows away:
    the one that plays the typing person is in front, and killing its parent would leave it there."""
    process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    try:
        return process.communicate(timeout=seconds)[1]
    except BaseException:
        process.terminate()
        try:
            process.communicate(timeout=grace)
        except subprocess.TimeoutExpired:
            process.kill()
            process.communicate()
        raise


def measure(app, *, runs=RUNS, sentinel=True, jobs=None):
    """The task set in a process of its own, so nothing of it can stay behind here."""
    with tempfile.TemporaryDirectory(prefix="gs-update-") as directory:
        out = Path(directory) / "report.json"
        command = [sys.executable, str(HERE / "godspeed_taskset.py"), "run", "--driver", str(app),
                   "--runs", str(runs), "--out", str(out)]
        command += ["--jobs", ",".join(jobs)] if jobs else []
        command += [] if sentinel else ["--no-sentinel"]
        try:
            errors = run_and_stop_politely(command, 180 if jobs else 900)
        except subprocess.TimeoutExpired:
            raise Refused("the task set never finished")
        if not out.exists():
            if "HOLD:" in errors:
                raise Hold(errors.split("HOLD:")[-1].strip())
            raise Refused("the task set could not run: " + (errors.strip().splitlines() or ["no reason"])[-1][:200])
        return json.loads(out.read_text())


def judge(product, candidate, *, measure=measure, sentinel=True):
    """Raises Refused unless the candidate is as good as what is installed."""
    def baseline():
        report = measure(product.app, sentinel=sentinel)
        if report.get("quiet") is False:
            raise Hold("something else disturbed the Mac during the measurement")
        return report

    before = baseline()
    after = measure(candidate, sentinel=sentinel)
    reasons = taskset.compare(before, after, need_sentinel=sentinel)
    if reasons and all("slower" in reason for reason in reasons):
        # Speed is the one thing a busy moment can spoil. Once more, in the other order.
        after = measure(candidate, sentinel=sentinel)
        before = baseline()
        reasons = taskset.compare(before, after, need_sentinel=sentinel)
    if reasons:
        raise Refused("; ".join(reasons))
    return before, after


class Book:
    """What was refused and what was already said, in one small file."""

    def __init__(self, folder):
        self.path = Path(folder) / "state.json"
        try:
            self.data = json.loads(self.path.read_text())
        except (OSError, ValueError):
            self.data = {}
        self.refused = self.data.setdefault("refused", {})

    def save(self):
        self.path.parent.mkdir(parents=True, exist_ok=True)
        new = self.path.with_suffix(".new")
        new.write_text(json.dumps(self.data, indent=1) + "\n")
        new.replace(self.path)

    def closed(self, mark):
        return self.refused.get(mark, {}).get("strikes", 0) >= STRIKES

    def strike(self, mark, name, reason, final):
        entry = self.refused.setdefault(mark, {"strikes": 0})
        entry.update(name=name, reason=reason, day=time.strftime("%Y-%m-%d"),
                     strikes=STRIKES if final else entry["strikes"] + 1)
        self.save()
        return entry["strikes"] >= STRIKES


@contextmanager
def alone(folder):
    folder.mkdir(parents=True, exist_ok=True)
    with (folder / "lock").open("w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Hold("another update is running")
        yield


def verify_installed(product, wanted, measure):
    """Empty when the installed copy is the wanted one and works."""
    if version(product.app) != wanted:
        return "it says it is version " + spoken(product.app)
    wrong = product.signed(product.app) or product.permissions()
    if wrong:
        return wrong
    smoke = measure(product.app, runs=1, sentinel=False, jobs=["tick"])
    return "" if smoke["solved"] else "it could not do one simple click"


def whole(product):
    """False for an app that is gone or was only copied in part."""
    try:
        fingerprint(product.app)
        return not product.signed(product.app)
    except OSError:
        return False


def recover(product, folder, *, moment=right_moment, measure=measure, tell=lambda *_: None):
    """An earlier run was stopped between taking the old copy away and proving the new one. Returns a line, or None."""
    book = Book(folder)
    entry = book.data.get("replacing")
    if not entry or entry["key"] != product.key:
        return None
    kept, wanted = Path(entry["kept"]), tuple(entry["was"])
    # With the app gone there is nothing to read the requirement from; it was noted while the app was whole.
    product.requirement = entry["requirement"]
    usable = whole(product)
    if usable:
        moment()  # it opens, so it can wait until nobody is here
    wrong = "the kept copy is missing" if not kept.exists() else product.signed(kept)
    if not wrong:
        if not usable or fingerprint(product.app) != fingerprint(kept):
            product.install(kept)
        wrong = verify_installed(product, wanted, measure)
    line = "The update to {} was stopped halfway. {}".format(
        entry["name"], "{} is back and works.".format(entry["from"]) if not wrong
        else "Putting {} back did not work: {}.".format(entry["from"], wrong))
    if not wrong:
        del book.data["replacing"]
        book.strike(entry["mark"], entry["name"], "it was stopped before it was proven", False)
    tell(product.title + " update undone", line, entry["mark"])
    return line


def attempt(product, folder, *, candidate=None, moment=right_moment, measure=measure, sentinel=True, tell=lambda *_: None):
    """One product, once. Returns the line to print."""
    book, offered = Book(folder), folder / "candidate" / product.bundle
    installed = version(product.app)
    with tempfile.TemporaryDirectory(prefix="gs-candidate-") as directory:
        try:
            found = Path(candidate) if candidate else product.fetch(Path(directory), offered)
        except Refused as refusal:
            return "{}: refused. {}.".format(product.title, refusal)
        if found is None:
            return "{} {} is current.".format(product.title, spoken(product.app))
        mark, name = "{}:{}".format(product.key, fingerprint(found)), found.name
        try:
            name = "{} {}".format(product.title, spoken(found))
            if book.closed(mark):
                return "{} was refused before: {}. {} stays.".format(name, book.refused[mark]["reason"], spoken(product.app))
            if version(found) <= installed:
                return "{} is not newer than the installed {}.".format(name, spoken(product.app))
            wrong = product.signed(found)
            if wrong:
                raise Refused("its signature is not the one macOS trusts here: " + wrong, final=True)
            moment()
            # LaunchServices must keep knowing one copy only, or a permission can land on the wrong one.
            try:
                before, after = judge(product, found, measure=measure, sentinel=sentinel)
            finally:
                sh(LSREGISTER, "-u", found)
            moment()
        except Refused as refusal:
            if book.strike(mark, name, str(refusal), refusal.final) and refusal.final:
                tell(product.title + " update refused", "{} was not installed: {}".format(name, refusal), mark)
            return "{} refused: {}. {} stays.".format(name, refusal, spoken(product.app))

        if time.monotonic() - BEGAN > LATEST_S:
            raise Hold("measuring took too long to still install tonight")
        kept, wanted, old = folder / "previous" / product.bundle, version(found), spoken(product.app)
        clone(product.app, kept)
        if product.signed(kept):
            raise RuntimeError("the copy of the installed version is damaged, so nothing was replaced")
        book.data["replacing"] = {"key": product.key, "mark": mark, "name": name, "from": old, "was": installed,
                                  "kept": str(kept), "requirement": product.requirement}
        book.save()
        try:
            product.install(found)
            wrong = verify_installed(product, wanted, measure)
        except Exception as error:  # whatever went wrong, the old copy goes back
            wrong = str(error)[:200] or type(error).__name__
        except BaseException:  # stopped from outside: seconds are left, so only the copy; the next run checks it
            product.install(kept)
            raise
        if wrong:
            product.install(kept)
            still = verify_installed(product, installed, measure)
            if not still:
                del book.data["replacing"]
            book.strike(mark, name, "worked before the install, then " + wrong, True)
            line = "{} did not work after the install ({}). {}".format(
                name, wrong, "{} is back and works.".format(old) if not still
                else "{} was put back but also fails: {}".format(old, still))
            tell(product.title + " update undone", line, mark)
            return line
        if offered.exists():
            shutil.rmtree(offered)
        del book.data["replacing"]
        book.data["last"] = {"name": name, "from": old, "day": time.strftime("%Y-%m-%d %H:%M"), "kept": str(kept)}
        book.save()
        total = lambda report: sum(job["median_ms"] for job in report["jobs"].values())
        good = lambda report: sum(job["passed"] == job["runs"] for job in report["jobs"].values())
        return "{} installed, replacing {}. Jobs solved {} (was {}), {:.0f} ms (was {:.0f} ms), {}.".format(
            name, old, good(after), good(before), total(after), total(before),
            "nothing disturbed" if sentinel else "disturbances not watched")


def offer(app, folder):
    product = Godspeed(APPLICATIONS)
    wrong = product.signed(app)
    if wrong:
        raise SystemExit("Not accepted: " + wrong)
    if version(app) <= version(product.app):
        raise SystemExit("Not newer than the installed {}. Raise the build number.".format(spoken(product.app)))
    waiting = folder / "candidate" / product.bundle
    clone(app, waiting)
    if product.signed(waiting):
        shutil.rmtree(waiting)
        raise SystemExit("Not accepted: the copy is damaged. Offer it again.")
    print("Godspeed {} is waiting for a quiet moment.".format(spoken(app)))


def notify(title, body, tag):
    door = Path.home() / "bin/notify"
    if door.exists():
        sh(door, title, body, "--priority", "high", "--tag", "update-" + tag)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    one = commands.add_parser("run")
    one.add_argument("--product", choices=sorted(PRODUCTS), action="append")
    one.add_argument("--dest", type=Path, default=APPLICATIONS)
    one.add_argument("--state", type=Path, default=STATE)
    one.add_argument("--candidate", type=Path)
    one.add_argument("--unwatched", action="store_true", help="with --dest only: skip the away check and the sentinel")
    commands.add_parser("offer").add_argument("app", type=Path)
    commands.add_parser("status")
    options = parser.parse_args(argv)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))

    if options.command == "offer":
        with alone(STATE):
            return offer(options.app, STATE)
    if options.command == "status":
        book = Book(STATE)
        for kind in PRODUCTS.values():
            product, waiting = kind(APPLICATIONS), STATE / "candidate" / kind.bundle
            print("{} {}{}".format(product.title, spoken(product.app) if product.app.exists() else "not installed",
                                   ", waiting: " + spoken(waiting) if waiting.exists() else ""))
        for entry in book.refused.values():
            print("refused {name}: {reason} ({day}, {strikes} of {limit})".format(limit=STRIKES, **entry))
        return 0

    trial = options.dest != APPLICATIONS
    if (options.unwatched or options.candidate) and not trial:
        parser.error("--unwatched and --candidate only work on a test folder (--dest)")
    if trial and options.state == STATE:
        parser.error("a test folder needs its own --state")
    undone = broken = False
    try:
        with alone(options.state):
            for key in options.product or ["cua", "godspeed"]:
                ways = {"moment": (lambda: None) if options.unwatched else right_moment,
                        "tell": (lambda *_: None) if trial else notify}
                product = PRODUCTS[key]
                try:
                    product = product(options.dest)
                    line = recover(product, options.state, **ways)
                    if not line and not product.app.exists():
                        print("{} is not installed.".format(product.title))
                        continue
                    line = line or attempt(product, options.state, candidate=options.candidate,
                                           sentinel=not options.unwatched, **ways)
                    undone = undone or "after the install" in line or "stopped halfway" in line
                    print(line)
                except Hold as reason:
                    print("{}: HOLD, {}. Nothing changed.".format(product.title, reason))
                except Exception as error:  # trouble with one app is no reason to skip the other
                    broken = True
                    print("{}: stopped by an error, {}: {}.".format(product.title, type(error).__name__, str(error)[:200]))
    except Hold as reason:
        print("HOLD, {}. Nothing changed.".format(reason))
    return 1 if broken or (undone and trial) else 0


if __name__ == "__main__":
    sys.exit(main())
