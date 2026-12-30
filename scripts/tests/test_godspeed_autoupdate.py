import contextlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import shutil
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "godspeed_autoupdate.py"
spec = importlib.util.spec_from_file_location("godspeed_autoupdate", SCRIPT)
update = importlib.util.module_from_spec(spec)
spec.loader.exec_module(update)


def make_app(folder, short, build, signer="us", body="good"):
    app = Path(folder) / "Fake.app"
    (app / "Contents/_CodeSignature").mkdir(parents=True)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps(
        {"CFBundleShortVersionString": short, "CFBundleVersion": str(build)}))
    (app / "Contents/_CodeSignature/CodeResources").write_text(signer + body)
    (app / "Contents/signer").write_text(signer)
    (app / "Contents/body").write_text(body)
    return app


class Fake(update.Product):
    key, title, bundle = "fake", "Fake", "Fake.app"

    def signed(self, app):
        return "" if (app / "Contents/signer").read_text() == "us" else "a stranger signed it"

    def fetch(self, work, offered):
        return offered if offered.is_dir() else None

    def install(self, app):
        update.clone(app, self.app)

    def permissions(self):
        return "missing: accessibility" if (self.app / "Contents/body").read_text() == "loses permission" else ""


def report(ms=100, passed=3, quiet=True):
    return {"quiet": quiet, "solved": passed == 3, "jobs": {"tick": {"runs": 3, "passed": passed, "median_ms": ms}}}


class UpdateTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        self.product = Fake(self.root / "Applications")
        make_app(self.root / "Applications", "1.0.0", 10)
        self.folder = self.root / "state"
        self.told = []
        self.measured = {}

    def offer(self, *arguments, **options):
        shutil.rmtree(self.folder / "candidate", ignore_errors=True)
        return make_app(self.folder / "candidate", *arguments, **options)

    def measure(self, app, **options):
        body = (app / "Contents/body").read_text()
        if options.get("jobs") and body == "breaks when installed":
            return report(passed=0)
        return self.measured.get(body, report())

    def run_once(self, **options):
        return update.attempt(self.product, self.folder, measure=self.measure, moment=options.pop("moment", lambda: None),
                              tell=lambda *a: self.told.append(a), **options)

    def installed(self):
        return update.version(self.product.app)[3]

    def test_a_good_candidate_is_installed_and_the_old_copy_kept(self):
        self.offer("1.0.0", 11)
        self.assertIn("installed, replacing", self.run_once())
        self.assertEqual(self.installed(), 11)
        self.assertEqual(update.version(self.folder / "previous/Fake.app")[3], 10)
        self.assertFalse((self.folder / "candidate/Fake.app").exists())
        self.assertEqual(self.told, [])
        self.assertIn("is current", self.run_once())

    def test_the_wrong_signature_is_refused_for_good_before_anything_runs(self):
        self.offer("1.0.0", 11, signer="stranger")
        self.measure = lambda *a, **k: self.fail("an unknown app must never be started")
        self.assertIn("signature", self.run_once())
        self.assertIn("refused before", self.run_once())
        self.assertEqual((self.installed(), len(self.told)), (10, 1))

    def test_worse_slower_or_disturbing_is_refused(self):
        for body, bad in (("worse", report(passed=2)), ("slow", report(ms=111)), ("loud", report(quiet=False)),
                          ("unwatched", report(quiet=None))):
            self.measured[body] = bad
            self.offer("1.0.0", 11, body=body)
            self.assertIn("refused", self.run_once(), body)
            self.assertEqual(self.installed(), 10)
        self.assertEqual(self.told, [])

    def test_a_measured_refusal_gets_three_tries(self):
        self.measured["slow"] = report(ms=200)
        self.offer("1.0.0", 11, body="slow")
        for _ in range(3):
            self.assertIn("slower", self.run_once())
        self.assertIn("refused before", self.run_once())

    def test_speed_is_measured_twice_before_it_counts(self):
        answers = [report(100), report(150), report(100), report(100)]
        self.offer("1.0.0", 11)
        self.measure = lambda app, **o: report() if o.get("jobs") else answers.pop(0)
        self.assertIn("installed", self.run_once())

    def test_what_breaks_after_the_install_is_rolled_back_and_told_once(self):
        for body in ("breaks when installed", "loses permission"):
            self.told.clear()
            self.offer("1.0.0", 11, body=body)
            self.assertIn("is back and works", self.run_once())
            self.assertEqual(self.installed(), 10)
            self.assertIn("refused before", self.run_once())
            self.assertEqual(len(self.told), 1)

    def test_an_installer_that_dies_halfway_is_rolled_back(self):
        real, calls = self.product.install, []

        def install(app):
            calls.append(app)
            if len(calls) == 1:
                shutil.rmtree(self.product.app)
                raise RuntimeError("disk full")
            real(app)
        self.product.install = install
        self.offer("1.0.0", 11)
        self.assertIn("is back and works", self.run_once())
        self.assertEqual(self.installed(), 10)

    def recover(self, product=None, moment=lambda: None):
        return update.recover(product or self.product, self.folder, measure=self.measure, moment=moment,
                              tell=lambda *a: self.told.append(a))

    def stopped_while_checking(self):
        self.offer("1.0.0", 11)
        good = self.measure

        def measure(app, **options):
            if options.get("jobs"):
                raise SystemExit(143)
            return good(app, **options)
        self.measure = measure
        with self.assertRaises(SystemExit):
            self.run_once()
        self.measure = good

    def test_stopped_during_the_check_puts_the_old_copy_back_and_says_so(self):
        self.stopped_while_checking()
        self.assertEqual(self.installed(), 10)
        self.assertIn("is back and works", self.recover())
        self.assertEqual((self.installed(), len(self.told)), (10, 1))
        self.assertIsNone(self.recover())
        self.assertIn("installed, replacing", self.run_once())

    def test_killed_with_the_app_gone_is_repaired_by_the_next_run(self):
        def install(app):
            shutil.rmtree(self.product.app)
            raise SystemExit(143)
        real, self.product.install = self.product.install, install
        self.offer("1.0.0", 11)
        with self.assertRaises((SystemExit, OSError)):
            self.run_once()
        self.assertFalse(self.product.app.exists())
        self.product.install = real
        self.product.requirement = "never"  # what Godspeed reads from an app that is not there
        # Someone at the Mac is no reason to leave them without the app.
        self.assertIn("is back and works", self.recover(moment=lambda: self.fail("must not wait")))
        self.assertEqual((self.installed(), len(self.told)), (10, 1))
        self.assertIsNone(self.product.requirement)

    def test_a_half_copied_app_is_repaired_even_while_someone_is_here(self):
        for missing in ("Info.plist", "_CodeSignature/CodeResources", "signer"):
            self.stopped_while_checking()
            (self.product.app / "Contents" / missing).unlink()
            self.assertIn("is back and works", self.recover(moment=lambda: self.fail("must not wait")), missing)
            self.assertEqual(self.installed(), 10)
            self.folder.joinpath("state.json").unlink()

    def test_a_copy_that_stops_halfway_leaves_the_old_one_and_no_half_app(self):
        source, target = make_app(self.root / "new", "2.0.0", 1), self.root / "candidate/Fake.app"
        update.clone(self.product.app, target)

        def stopped(command, **_):
            Path(command[-1]).mkdir()
            raise KeyboardInterrupt
        with patch.object(update.subprocess, "run", stopped), self.assertRaises(KeyboardInterrupt):
            update.clone(source, target)
        self.assertEqual(update.version(target)[3], 10)
        update.clone(source, target)
        self.assertEqual([path.name for path in target.parent.iterdir()], ["Fake.app"])
        self.assertEqual(update.version(target)[0], 2)

    def test_a_second_speed_measurement_that_was_disturbed_decides_nothing(self):
        answers = [report(100), report(150), report(150), report(200, quiet=False)]
        self.offer("1.0.0", 11)
        self.measure = lambda app, **o: answers.pop(0)
        with self.assertRaises(update.Hold):
            self.run_once()
        self.assertEqual(self.installed(), 10)

    def test_a_late_task_set_may_clean_up_before_it_is_killed(self):
        done = self.root / "cleaned"
        code = ("import signal, sys, time; from pathlib import Path\n"
                "def stop(*_): Path(sys.argv[1]).write_text('yes'); sys.exit(1)\n"
                "signal.signal(signal.SIGTERM, stop); time.sleep(30)")
        with self.assertRaises(update.subprocess.TimeoutExpired):
            update.run_and_stop_politely([update.sys.executable, "-c", code, str(done)], 2)
        self.assertTrue(done.exists())

    def test_trouble_with_one_app_does_not_skip_the_other(self):
        class Broken(Fake):
            def fetch(self, work, offered):
                raise ValueError("odd answer")
        out = io.StringIO()
        make_app(self.folder / "candidate", "1.0.0", 9)
        with patch.object(update, "PRODUCTS", {"cua": Broken, "godspeed": Fake}), contextlib.redirect_stdout(out):
            code = update.main(["run", "--dest", str(self.root / "Applications"), "--state", str(self.folder), "--unwatched"])
        self.assertEqual(code, 1)
        self.assertIn("stopped by an error, ValueError: odd answer", out.getvalue())
        self.assertIn("is not newer", out.getvalue())

    def test_an_unproven_copy_waits_until_nobody_is_here(self):
        self.stopped_while_checking()

        def moment(): raise update.Hold("someone is here")
        with self.assertRaises(update.Hold):
            self.recover(moment=moment)
        self.assertIn("is back and works", self.recover())

    def test_three_stops_close_the_candidate(self):
        for _ in range(3):
            self.stopped_while_checking()
            self.recover()
        self.offer("1.0.0", 11)
        self.assertIn("refused before", self.run_once())

    def test_no_install_when_measuring_took_too_long(self):
        self.offer("1.0.0", 11)
        with patch.object(update, "BEGAN", update.time.monotonic() - 901), self.assertRaises(update.Hold):
            self.run_once()
        self.assertEqual(self.installed(), 10)

    def test_a_person_or_a_busy_agent_means_not_now(self):
        def moment(): raise update.Hold("someone is here")
        self.offer("1.0.0", 11)
        with self.assertRaises(update.Hold):
            self.run_once(moment=moment)
        self.assertEqual(self.installed(), 10)
        self.assertIn("installed", self.run_once())

    def test_someone_returning_during_the_measurement_stops_the_install(self):
        calls = []

        def moment():
            calls.append(1)
            if len(calls) == 2:
                raise update.Hold("someone came back")
        self.offer("1.0.0", 11)
        with self.assertRaises(update.Hold):
            self.run_once(moment=moment)
        self.assertEqual(self.installed(), 10)

    def test_older_equal_and_unreleased_versions_are_left_alone(self):
        for short, build in (("0.9.0", 99), ("1.0.0", 10), ("1.0.1-nightly", 12)):
            self.offer(short, build)
            self.run_once()
            self.assertEqual(self.installed(), 10)

    def test_versions_count_as_numbers(self):
        a, b = make_app(self.root / "a", "0.9.0", 1), make_app(self.root / "b", "0.10", 1)
        self.assertLess(update.version(a), update.version(b))

    def test_cua_is_started_again_even_when_its_helper_was_off(self):
        # Its permission check asks the running helper. Left off, a good update would be rolled back.
        product = update.Cua(self.root / "Applications")
        product.live = True
        make_app(self.root / "new", "2.0.0", 11).rename(self.root / "new/CuaDriver.app")
        ran = []
        with patch.object(update, "sh", lambda *command, **_: ran.append([str(part) for part in command])), \
                patch.object(update, "trash", lambda path: None), patch.object(update, "clone", lambda *paths: None), \
                patch.object(update.taskset, "processes", lambda *needles: []):
            product.install(self.root / "new/CuaDriver.app")
        self.assertIn("serve", ran[-1])

    def test_a_pegged_processor_means_not_now(self):
        with patch.object(update.taskset, "away", lambda seconds: None), patch.object(update, "controlled", lambda: None), \
                patch.object(update, "sh", lambda *_, **__: SimpleNamespace(stdout="h\nus sy id\n50 9 41\n80 15 5\n")):
            with self.assertRaises(update.Hold):
                update.right_moment()

    def test_the_live_apps_cannot_be_updated_unwatched(self):
        for extra in (["--unwatched"], ["--candidate", "x"], ["--dest", str(self.root)]):
            with self.assertRaises(SystemExit):
                update.main(["run", *extra])


if __name__ == "__main__":
    unittest.main()
