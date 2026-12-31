#!/usr/bin/env python3
"""Installs a newer Cua Driver or Godspeed by itself, and only when the newer one proves it is not worse.

  godspeed_autoupdate.py run [--product cua|godspeed] [--ready-only]  one careful attempt
  godspeed_autoupdate.py offer GODSPEED.app             put a signed Godspeed build forward for the next run
  godspeed_autoupdate.py status [--json]                what is installed, offered and last checked

In order: newer version, same signature requirement, nobody at the Mac and nothing being controlled, the task set
on the installed copy and on the new one (no job worse, zero disturbances, at most 10% slower), keep the old copy,
install, then check version, permissions and one smoke task. Any failure after the install puts the old copy back.
What it is about to replace is written down first, so a run that is stopped halfway is undone by the next one.
No model is called and nothing keeps running. See docs/update-policy.md.

For tests: run --dest DIR --state DIR --candidate APP works on another folder and never touches the live apps.
"""
import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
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
import tarfile
import tempfile
import time
from typing import NamedTuple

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
    """Not now. The next run can try again or finish recovery."""

    def __init__(self, reason, candidate=None):
        super().__init__(reason)
        self.candidate = candidate


class Refused(Exception):
    def __init__(self, reason, final=False):
        super().__init__(reason)
        self.final = final


class Check(NamedTuple):
    outcome: str
    message: str
    candidate: dict = None


def sh(*command, **options):
    return subprocess.run([str(part) for part in command], capture_output=True, text=True, **options)


def app_info(app):
    return plistlib.loads((Path(app) / "Contents/Info.plist").read_bytes())


def version(app):
    """(2, 2, 3, 383): the marketing version, then the build number."""
    info = app_info(app)
    short, build = str(info.get("CFBundleShortVersionString", "0")), str(info.get("CFBundleVersion", "0"))
    # 2.2.3-beta sorts before 2.2.3 and is never offered by either source, so it simply does not count.
    if not re.fullmatch(r"[0-9]+(\.[0-9]+){0,2}", short):
        raise Refused("version {} is not a release".format(short), final=True)
    numbers = [int(part) for part in short.split(".")]
    return tuple(numbers + [0] * (3 - len(numbers))) + ((int(build),) if build.isdigit() else (0,))


def spoken(app):
    short_and_build = version(app)
    return ".".join(map(str, short_and_build[:3])) + (" ({})".format(short_and_build[3]) if short_and_build[3] else "")


def version_info(parts):
    return {"version": ".".join(map(str, parts[:3])), "build": parts[3]} if parts else None


def fingerprint(app):
    seal = Path(app) / "Contents/_CodeSignature/CodeResources"
    return hashlib.sha256(seal.read_bytes() + (Path(app) / "Contents/Info.plist").read_bytes()).hexdigest()[:24]


def artifact_identity(app):
    """The resource seal does not cover the main executable's code."""
    executable = app_info(app).get("CFBundleExecutable")
    digest = hashlib.sha256()
    if executable:
        if Path(executable).name != executable:
            raise ValueError("invalid bundle executable name")
        with (app / "Contents/MacOS" / executable).open("rb") as binary:
            for block in iter(lambda: binary.read(1 << 20), b""):
                digest.update(block)
    return fingerprint(app), digest.digest()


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


def safe_archive(archive):
    """Inspect the entire archive before letting tar write into the private staging directory."""
    paths = set()
    try:
        with tarfile.open(archive, "r:gz") as entries:
            for member in entries:
                path = Path(member.name)
                if (path.is_absolute() or ".." in path.parts or path in paths or
                        not (member.isfile() or member.isdir()) or (not path.parts and not member.isdir())):
                    return False
                paths.add(path)
    except (OSError, EOFError, tarfile.TarError):
        return False
    return bool(paths)


def app_entitlements(app):
    """Read signed rights from the app and its executable Mach-O files without running them."""
    entitlements = {}
    executable = ("Contents/MacOS/" + app_info(app)["CFBundleExecutable"])
    mach_o = {bytes.fromhex(magic) for magic in (
        "feedface", "cefaedfe", "feedfacf", "cffaedfe", "cafebabe", "bebafeca", "cafebabf", "bfbafeca")}
    for file in (app / "Contents").rglob("*"):
        if file.is_symlink() or not file.is_file() or not file.stat().st_mode & 0o111:
            continue
        with file.open("rb") as stream:
            if stream.read(4) not in mach_o:
                continue
        relative = file.relative_to(app).as_posix()
        arches = sh("/usr/bin/lipo", "-archs", file, timeout=20)
        if arches.returncode or not arches.stdout.split():
            raise ValueError("could not read architectures for " + relative)
        entitlements[relative] = {}
        for arch in arches.stdout.split():
            result = sh("codesign", "--display", "--xml", "--entitlements", "-", "--arch", arch,
                        app if relative == executable else file, timeout=20)
            if result.returncode:
                raise ValueError("could not read the signature of " + relative + " (" + arch + ")")
            values = plistlib.loads(result.stdout.encode()) if result.stdout.strip() else {}
            if not isinstance(values, dict):
                raise ValueError("invalid entitlements in " + relative + " (" + arch + ")")
            entitlements[relative][arch] = values
    if executable not in entitlements:
        raise ValueError("the app's executable is missing")
    return entitlements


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

    def candidate_policy(self, app):
        return ""

    def install(self, app):
        raise NotImplementedError

    def activate(self):
        pass

    def require_active_session(self):
        if self.live and (taskset.screen_locked() or not taskset.display_awake()):
            raise Hold("the session is locked or a display is asleep")

    def permissions(self):
        """Empty when macOS still grants what the app needs."""
        raise NotImplementedError

    def permission_snapshot(self):
        return None

    def permission_parity(self, before):
        return self.permissions()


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
        wrong = self.signed(self.app)
        if wrong:
            raise Refused("the installed Cua Driver cannot be trusted: " + wrong, final=True)
        try:
            result = sh(self.binary, "check-update", "--json", "--no-cache", timeout=60)
            found = json.loads(result.stdout)
            if result.returncode or not isinstance(found, dict) or found.get("error"):
                raise ValueError("no release response")
            checked_at = datetime.fromisoformat(found["checked_at"].replace("Z", "+00:00"))
            age = (datetime.now(timezone.utc) - checked_at).total_seconds()
        except (AttributeError, KeyError, TypeError, ValueError, subprocess.TimeoutExpired) as error:
            raise Hold("could not get a fresh Cua Driver release check") from error
        installed = app_info(self.app)["CFBundleShortVersionString"]
        if (type(found.get("update_available")) is not bool or found.get("cache_hit") is not False
                or not -5 <= age <= 120 or found.get("selected_channel") != "stable"
                or found.get("current_version") != installed):
            raise Hold("Cua Driver did not confirm a fresh stable release check for " + installed)
        if not found["update_available"]:
            return None
        latest = found.get("latest_version")
        if not isinstance(latest, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", latest):
            raise Refused("the update check did not give a release version")
        if tuple(map(int, latest.split("."))) <= version(self.app)[:3]:
            raise Hold("Cua Driver reported an update that is already installed or older")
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
        if not safe_archive(work / name):
            raise Refused("the archive contains unsafe or invalid entries")
        if sh("tar", "-xzf", work / name, "-C", box, "--no-same-owner", "--no-same-permissions").returncode:
            raise Refused("the download could not be unpacked")
        apps = [path for path in box.glob("**/" + self.bundle) if path.is_dir() and not path.is_symlink()]
        if len(apps) != 1:
            raise Refused("the download holds no single " + self.bundle)
        if app_info(apps[0]).get("CFBundleShortVersionString") != latest:
            raise Refused("the app's version does not match the requested release " + latest)
        return apps[0]

    def signed(self, app):
        wrong = super().signed(app)
        if not wrong:  # also notarized and not revoked
            checked = sh("spctl", "--assess", "--type", "execute", "--verbose=2", app, timeout=30)
            if checked.returncode or "source=Notarized Developer ID" not in (checked.stdout + checked.stderr).splitlines():
                wrong = "Apple's check did not confirm Notarized Developer ID"
        return wrong

    def candidate_policy(self, app):
        try:
            old, new = app_entitlements(self.app), app_entitlements(app)
            for binary, arches in new.items():
                previous = old.get(binary, {})
                for arch, rights in arches.items():
                    # A new slice may carry existing rights, but no rights the old app lacked.
                    comparable = [previous[arch]] if arch in previous else list(previous.values()) or [{}]
                    if any(key not in allowed or allowed[key] != value
                           for allowed in comparable for key, value in rights.items()):
                        return "the candidate adds or changes signed entitlements for " + binary + " (" + arch + ")"
            old_info, new_info = app_info(self.app), app_info(app)
            extra = [key for key in new_info if key.endswith("UsageDescription") and key not in old_info]
            if extra:
                return "the candidate declares new permissions: " + ", ".join(sorted(extra))
        except (OSError, ValueError, KeyError, subprocess.TimeoutExpired) as error:
            return "could not compare permissions: " + str(error)[:100]
        return ""

    def install(self, app):
        taskset.terminate(taskset.processes(str(self.binary) + " serve"))
        trash(self.app)
        clone(app, self.app)
        if self.live:
            sh(LSREGISTER, "-f", self.app)

    def activate(self):
        if not self.live:
            return
        self.require_active_session()
        sh(self.binary, "telemetry", "disable", timeout=20)
        self.require_active_session()
        sh("open", "-g", "-a", self.app, "--args", "serve", "--permission-mode", "standard", "--no-automation-prompts")

    def read_permissions(self, timeout, *, baseline=False):
        result = sh(self.binary, "permissions", "status", "--json", timeout=timeout)
        now = json.loads(result.stdout)
        if not isinstance(now, dict):
            return None
        keys = ("accessibility", "screen_recording", "input_monitoring")
        # A dormant service can return an OS grant snapshot through the signed
        # app's own responsible process. Never accept the invoking terminal's
        # grants. After the swap a live service is still mandatory.
        source = now.get("source")
        if not isinstance(source, dict) or not (
            source.get("attribution") == "driver-daemon"
            and source.get("bundle_id") == source.get("responsible_bundle_id") == "com.trycua.driver"
            and source.get("executable") == source.get("responsible_executable") == str(self.binary)
        ):
            return None
        live = now.get("daemon_running")
        if not result.returncode and (live is True or (baseline and live is False)) and all(type(now.get(k)) is bool for k in keys):
            return {key: now[key] for key in keys}
        return None

    def permission_snapshot(self):
        if not self.live:
            return None
        try:
            granted = self.read_permissions(10, baseline=True)
        except (ValueError, subprocess.TimeoutExpired):
            granted = None
        if granted is None or not granted["accessibility"] or not granted["screen_recording"]:
            raise Hold("could not confirm the installed Cua Driver's permissions")
        return granted

    def permission_parity(self, before):
        if not self.live:
            return ""  # the smoke task clicks through Accessibility, which is the real proof
        deadline = time.monotonic() + 20
        while (remaining := deadline - time.monotonic()) > 0:
            self.require_active_session()
            try:
                now = self.read_permissions(remaining)
            except (ValueError, subprocess.TimeoutExpired):
                now = None
            if now is not None:
                if before is None:  # legacy recovery from before snapshots were recorded
                    return "" if now["accessibility"] and now["screen_recording"] else "missing required permissions"
                changed = [key for key in before if now[key] != before[key]]
                return "changed permissions: " + ", ".join(changed) if changed else ""
            time.sleep(min(0.5, max(0, deadline - time.monotonic())))
        return "the background helper did not report its permissions"

    def permissions(self):
        return self.permission_parity(None)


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
    if not reason and not taskset.display_awake():
        reason = "the display is asleep"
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


def measure(app, *, runs=RUNS, sentinel=True, jobs=None, require_awake=False):
    """The task set in a process of its own, so nothing of it can stay behind here."""
    with tempfile.TemporaryDirectory(prefix="gs-update-") as directory:
        out = Path(directory) / "report.json"
        command = [sys.executable, str(HERE / "godspeed_taskset.py"), "run", "--driver", str(app),
                   "--runs", str(runs), "--out", str(out)]
        command += ["--jobs", ",".join(jobs)] if jobs else []
        command += [] if sentinel else ["--no-sentinel"]
        if require_awake:
            command.append("--require-awake")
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
        except FileNotFoundError:
            self.data = {}
        self.refused = self.data.setdefault("refused", {})

    def save(self):
        self.path.parent.mkdir(parents=True, exist_ok=True)
        new = self.path.with_suffix(".new")
        with new.open("w") as output:
            json.dump(self.data, output, indent=1)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        new.replace(self.path)

    def closed(self, mark):
        return self.refused.get(mark, {}).get("strikes", 0) >= STRIKES

    def strike(self, mark, name, reason, final):
        entry = self.refused.setdefault(mark, {"strikes": 0})
        today = time.strftime("%Y-%m-%d")
        days = set(entry.get("days", [entry["day"]] if "day" in entry else []))
        days.add(today)
        entry.update(name=name, reason=reason, day=today, days=sorted(days),
                     strikes=STRIKES if final or self.closed(mark) else len(days))
        self.save()
        return entry["strikes"] >= STRIKES

    def record(self, key, check):
        self.data.setdefault("checks", {})[key] = {
            "at": datetime.now().astimezone().isoformat(timespec="seconds"),
            "outcome": check.outcome,
            "message": check.message,
            "candidate": check.candidate,
        }
        self.save()


@contextmanager
def alone(folder):
    folder.mkdir(parents=True, exist_ok=True)
    with (folder / "lock").open("w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Hold("another update is running")
        yield


def verify_installed(product, wanted, measure, permissions=None):
    """Empty when the installed copy is the wanted one and works."""
    if version(product.app) != wanted:
        return "it says it is version " + spoken(product.app)
    wrong = product.signed(product.app)
    if wrong:
        return wrong
    product.require_active_session()
    product.activate()
    wrong = product.permission_parity(permissions)
    if wrong:
        return wrong
    product.require_active_session()
    smoke = measure(product.app, runs=1, sentinel=False, jobs=["tick"], require_awake=product.live)
    return "" if smoke["solved"] else "it could not do one simple click"


def whole(product):
    """False for an app that is gone or was only copied in part."""
    try:
        fingerprint(product.app)
        return not product.signed(product.app)
    except OSError:
        return False


def recover(product, folder, *, moment=right_moment, measure=measure, tell=lambda *_: None):
    """Recover the previous installed copy or retain its journal until it can be verified."""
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
        if not usable or artifact_identity(product.app) != artifact_identity(kept):
            product.install(kept)
        wrong = verify_installed(product, wanted, measure, entry.get("permissions"))
    line = "The update to {} was stopped halfway. {}".format(
        entry["name"], "{} is back and works.".format(entry["from"]) if not wrong
        else "Putting {} back did not work: {}.".format(entry["from"], wrong))
    if not wrong:
        del book.data["replacing"]
        if book.closed(entry["mark"]):
            book.save()
        else:
            book.strike(entry["mark"], entry["name"], "it was stopped before it was proven", False)
    tell(product.title + " update undone", line, entry["mark"])
    return Check("recovery_failed" if wrong else "recovered", line, entry.get("candidate"))


def attempt(product, folder, *, candidate=None, moment=right_moment, measure=measure, sentinel=True,
            tell=lambda *_: None, ready_only=False):
    """One product, once. Never start a replacement while an earlier one is unproven."""
    book, offered = Book(folder), folder / "candidate" / product.bundle
    pending = book.data.get("replacing")
    if pending:
        raise Hold("the earlier update to {} still needs recovery".format(pending["name"]))
    installed = version(product.app)
    if ready_only and product.key == "cua":
        moment()
    installed_artifact = artifact_identity(product.app)
    with tempfile.TemporaryDirectory(prefix="gs-candidate-") as directory:
        try:
            found = Path(candidate) if candidate else product.fetch(Path(directory), offered)
        except Refused as refusal:
            return Check("refused", "{}: refused. {}.".format(product.title, refusal))
        if found is None:
            label = "No local build is offered for {} {}." if product.key == "godspeed" else "{} {} is current."
            return Check("no_candidate" if product.key == "godspeed" else "current",
                         label.format(product.title, spoken(product.app)))
        mark, name = "{}:{}".format(product.key, fingerprint(found)), found.name
        offered_version = None
        try:
            wanted = version(found)
            offered_version = version_info(wanted)
            name = "{} {}".format(product.title, spoken(found))
            if book.closed(mark):
                return Check("refused", "{} was refused before: {}. {} stays.".format(
                    name, book.refused[mark]["reason"], spoken(product.app)), offered_version)
            if wanted <= installed:
                return Check("stale", "{} is not newer than the installed {}.".format(
                    name, spoken(product.app)), offered_version)
            wrong = product.signed(found)
            if wrong:
                raise Refused("its signature is not the one macOS trusts here: " + wrong, final=True)
            wrong = product.candidate_policy(found)
            if wrong:
                raise Refused(wrong, final=True)
            measured_artifact = artifact_identity(found)
            moment()
            permissions = product.permission_snapshot()
            # LaunchServices must keep knowing one copy only, or a permission can land on the wrong one.
            try:
                before, after = judge(product, found, measure=measure, sentinel=sentinel)
            finally:
                sh(LSREGISTER, "-u", found)
            if product.signed(found) or product.candidate_policy(found):
                raise Refused("the candidate no longer meets the trust or permission checks", final=True)
        except Hold as reason:
            reason.candidate = offered_version
            raise
        except Refused as refusal:
            if book.strike(mark, name, str(refusal), refusal.final) and refusal.final:
                tell(product.title + " update refused", "{} was not installed: {}".format(name, refusal), mark)
            return Check("refused", "{} refused: {}. {} stays.".format(
                name, refusal, spoken(product.app)), offered_version)

        if not product.app.exists() or artifact_identity(product.app) != installed_artifact:
            raise Hold("the installed app changed during the measurements", offered_version)
        kept, old = folder / "previous" / product.bundle, spoken(product.app)
        clone(product.app, kept)
        if artifact_identity(kept) != installed_artifact or product.signed(kept):
            raise RuntimeError("the copy of the installed version is damaged, so nothing was replaced")
        if artifact_identity(found) != measured_artifact:
            raise Hold("the candidate changed during the measurements", offered_version)
        if not product.app.exists() or artifact_identity(product.app) != installed_artifact:
            raise Hold("the installed app changed during the measurements", offered_version)
        try:
            moment()
            product.require_active_session()
        except Hold as reason:
            reason.candidate = offered_version
            raise
        if time.monotonic() - BEGAN > LATEST_S:
            raise Hold("measuring took too long to still install tonight", offered_version)
        book.data["replacing"] = {"key": product.key, "mark": mark, "name": name, "from": old, "was": installed,
                                  "kept": str(kept), "requirement": product.requirement, "permissions": permissions,
                                  "candidate": offered_version}
        book.save()
        try:
            product.install(found)
            wrong = verify_installed(product, wanted, measure, permissions)
        except Hold as reason:
            product.install(kept)  # restore the files now; prove the rollback when the session is ready
            reason.candidate = offered_version
            raise
        except Exception as error:  # whatever went wrong, the old copy goes back
            wrong = str(error)[:200] or type(error).__name__
        except BaseException:  # stopped from outside: seconds are left, so only the copy; the next run checks it
            product.install(kept)
            raise
        if wrong:
            book.strike(mark, name, "worked before the install, then " + wrong, True)
            product.install(kept)
            still = verify_installed(product, installed, measure, permissions)
            if not still:
                del book.data["replacing"]
                book.save()
            line = "{} did not work after the install ({}). {}".format(
                name, wrong, "{} is back and works.".format(old) if not still
                else "{} was put back but also fails: {}".format(old, still))
            tell(product.title + " update undone", line, mark)
            return Check("rollback_failed" if still else "rolled_back", line, offered_version)
        del book.data["replacing"]
        book.data["last"] = {"name": name, "from": old, "day": time.strftime("%Y-%m-%d %H:%M"), "kept": str(kept)}
        book.save()
        if found == offered:
            shutil.rmtree(offered)
        total = lambda report: sum(job["median_ms"] for job in report["jobs"].values())
        good = lambda report: sum(job["passed"] == job["runs"] for job in report["jobs"].values())
        line = "{} installed, replacing {}. Jobs solved {} (was {}), {:.0f} ms (was {:.0f} ms), {}.".format(
            name, old, good(after), good(before), total(after), total(before),
            "nothing disturbed" if sentinel else "disturbances not watched")
        return Check("installed", line, offered_version)


def offer(app, folder):
    product = Godspeed(APPLICATIONS)
    wrong = product.signed(app)
    if wrong:
        raise SystemExit("Not accepted: " + wrong)
    if version(app) <= version(product.app):
        raise SystemExit("Not newer than the installed {}. Raise the build number.".format(spoken(product.app)))
    waiting = folder / "candidate" / product.bundle
    if waiting.exists() and not product.signed(waiting) and version(app) <= version(waiting):
        raise SystemExit("Not newer than the offered {}. Raise the build number.".format(spoken(waiting)))
    with tempfile.TemporaryDirectory(prefix="offer-", dir=folder) as directory:
        checked = Path(directory) / product.bundle
        clone(app, checked)
        if product.signed(checked):
            raise SystemExit("Not accepted: the copy is damaged. Offer it again.")
        clone(checked, waiting)
    print("Godspeed {} is waiting for a quiet moment.".format(spoken(app)))


def notify(title, body, tag):
    door = Path.home() / "bin/notify"
    if door.exists():
        sh(door, title, body, "--priority", "high", "--tag", "update-" + tag)


def status(folder, dest, *, as_json=False):
    book = Book(folder)
    pending = book.data.get("replacing")
    products = {}

    def app_version(app):
        if app.exists():
            try:
                return version(app), False
            except (OSError, ValueError, Refused):
                return None, True
        return None, False

    for key, product in PRODUCTS.items():
        installed, invalid_install = app_version(dest / product.bundle)
        offered, invalid_offer = app_version(folder / "candidate" / product.bundle)
        offer_state = "invalid" if invalid_offer else "none"
        if offered:
            offer_state = "stale" if installed and offered <= installed else "waiting"
        products[key] = {
            "name": product.title,
            "installed": version_info(installed),
            "installed_state": "invalid" if invalid_install else "installed" if installed else "missing",
            "offer": version_info(offered),
            "offer_state": offer_state,
            "last_check": book.data.get("checks", {}).get(key),
            "recovery_pending": bool(pending and pending["key"] == key),
        }
    if as_json:
        print(json.dumps({"schema_version": 1, "products": products, "refused": book.refused}, sort_keys=True))
        return
    for row in products.values():
        installed = row["installed"]
        label = "{version} ({build})".format(**installed) if installed else row["installed_state"]
        offered = row["offer"]
        offer_label = "{version} ({build})".format(**offered) if offered else ""
        checked = row["last_check"]
        print("{} {}{}{}".format(row["name"], label,
                                 ", {}: {}".format(row["offer_state"], offer_label) if offered else "",
                                 " | " + checked["message"] if checked else ""))
    for entry in book.refused.values():
        print("refused {name}: {reason} ({day}, {strikes} of {limit})".format(limit=STRIKES, **entry))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    one = commands.add_parser("run")
    one.add_argument("--product", choices=sorted(PRODUCTS), action="append")
    one.add_argument("--dest", type=Path, default=APPLICATIONS)
    one.add_argument("--state", type=Path, default=STATE)
    one.add_argument("--candidate", type=Path)
    one.add_argument("--ready-only", action="store_true", help="skip Cua discovery if the Mac cannot run the tests")
    one.add_argument("--unwatched", action="store_true", help="with --dest only: skip the away check and the sentinel")
    commands.add_parser("offer").add_argument("app", type=Path)
    commands.add_parser("status").add_argument("--json", action="store_true")
    options = parser.parse_args(argv)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))

    if options.command == "offer":
        with alone(STATE):
            return offer(options.app, STATE)
    if options.command == "status":
        status(STATE, APPLICATIONS, as_json=options.json)
        return 0

    options.dest = options.dest.resolve()
    options.state = options.state.resolve()
    trial = options.dest != APPLICATIONS.resolve()
    if (options.unwatched or options.candidate) and not trial:
        parser.error("--unwatched and --candidate only work on a test folder (--dest)")
    live_state = options.state == STATE.resolve()
    if trial and live_state:
        parser.error("a test folder needs its own --state")
    if not trial and not live_state:
        parser.error("use the live state for an update to /Applications")
    undone = broken = False
    try:
        with alone(options.state):
            products = list(dict.fromkeys(options.product or PRODUCTS))
            pending = Book(options.state).data.get("replacing")
            if pending and pending["key"] in products:
                products.remove(pending["key"])
                products.insert(0, pending["key"])
            for key in products:
                ways = {"moment": (lambda: None) if options.unwatched else right_moment,
                        "tell": (lambda *_: None) if trial else notify}
                kind = PRODUCTS[key]
                try:
                    product = kind(options.dest)
                    check = recover(product, options.state, **ways)
                    if not check:
                        if product.app.exists():
                            check = attempt(product, options.state, candidate=options.candidate,
                                            sentinel=not options.unwatched, ready_only=options.ready_only, **ways)
                        else:
                            check = Check("missing", "{} is not installed.".format(product.title))
                except Hold as reason:
                    entry = Book(options.state).data.get("replacing", {})
                    candidate = entry.get("candidate") if entry.get("key") == key else None
                    check = Check("hold", "{}: HOLD, {}.".format(kind.title, reason), reason.candidate or candidate)
                except Exception as error:  # trouble with one app is no reason to skip the other
                    check = Check("error", "{}: stopped by an error, {}: {}.".format(
                        kind.title, type(error).__name__, str(error)[:200]))
                broken = broken or check.outcome in ("error", "recovery_failed", "rollback_failed")
                undone = undone or check.outcome in ("rolled_back", "recovered")
                Book(options.state).record(key, check)
                print(check.message)
    except Hold as reason:
        print("HOLD, {}. Nothing changed.".format(reason))
    return 1 if broken or (undone and trial) else 0


if __name__ == "__main__":
    sys.exit(main())
