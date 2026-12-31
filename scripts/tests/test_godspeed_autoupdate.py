import contextlib
from datetime import datetime, timedelta, timezone
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import shutil
import tarfile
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
        commands = patch.object(update, "sh", side_effect=AssertionError("unexpected system command"))
        run = commands.start()
        run.side_effect = lambda name, *_args, **_options: (
            None if name == update.LSREGISTER else self.fail("unexpected system command: " + str(name)))
        self.addCleanup(commands.stop)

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
                              tell=lambda *a: self.told.append(a), **options).message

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
        for strikes, date in enumerate(("2026-12-29", "2026-12-30", "2026-12-31"), 1):
            with patch.object(update.time, "strftime", return_value=date):
                self.assertIn("slower", self.run_once())
                if strikes == 1:
                    self.assertIn("slower", self.run_once())
                count = next(iter(update.Book(self.folder).refused.values()))["strikes"]
                self.assertEqual(count, strikes)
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
        check = update.recover(product or self.product, self.folder, measure=self.measure, moment=moment,
                               tell=lambda *a: self.told.append(a))
        return check.message if check else None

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
        for date in ("2026-12-29", "2026-12-30", "2026-12-31"):
            with patch.object(update.time, "strftime", return_value=date):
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

    def test_same_version_replacement_after_measurement_stops_the_install(self):
        self.offer("1.0.0", 11)
        info = self.product.app / "Contents/Info.plist"
        info.write_bytes(plistlib.dumps({**plistlib.loads(info.read_bytes()), "CFBundleExecutable": "driver"}))
        binary = self.product.app / "Contents/MacOS/driver"
        binary.parent.mkdir()
        binary.write_bytes(b"original")

        def measure(app, **_):
            if app != self.product.app:
                binary.write_bytes(b"replacement with the same version and resource seal")
            return report()

        self.measure = measure
        with self.assertRaisesRegex(update.Hold, "installed app changed"):
            self.run_once()
        self.assertEqual(self.installed(), 10)
        self.assertFalse((self.folder / "previous/Fake.app").exists())

    def test_older_equal_and_unreleased_versions_are_left_alone(self):
        for short, build in (("0.9.0", 99), ("1.0.0", 10), ("1.0.1-nightly", 12)):
            self.offer(short, build)
            self.run_once()
            self.assertEqual(self.installed(), 10)

    def test_versions_count_as_numbers(self):
        a, b = make_app(self.root / "a", "0.9.0", 1), make_app(self.root / "b", "0.10", 1)
        self.assertLess(update.version(a), update.version(b))

    def test_cua_swap_does_not_launch_until_postflight(self):
        product = update.Cua(self.root / "Applications")
        product.live = True
        make_app(self.root / "new", "2.0.0", 11).rename(self.root / "new/CuaDriver.app")
        ran = []
        with patch.object(update, "sh", lambda *command, **_: ran.append([str(part) for part in command])), \
                patch.object(update, "trash", lambda path: None), patch.object(update, "clone", lambda *paths: None), \
                patch.object(product, "require_active_session"), \
                patch.object(update.taskset, "processes", lambda *needles: []):
            product.install(self.root / "new/CuaDriver.app")
            self.assertEqual([parts[0] for parts in ran], [update.LSREGISTER])
            product.activate()
        self.assertIn("serve", ran[-1])

    def test_a_pegged_processor_means_not_now(self):
        with patch.object(update.taskset, "away", lambda seconds: None), patch.object(update, "controlled", lambda: None), \
                patch.object(update.taskset, "display_awake", return_value=True, create=True), \
                patch.object(update, "sh", lambda *_, **__: SimpleNamespace(stdout="h\nus sy id\n50 9 41\n80 15 5\n")):
            with self.assertRaises(update.Hold):
                update.right_moment()

    def test_the_live_apps_cannot_be_updated_unwatched(self):
        for extra in (["--unwatched"], ["--candidate", "x"], ["--dest", str(self.root)]):
            with self.assertRaises(SystemExit):
                update.main(["run", *extra])

    def test_unfinished_rollback_blocks_the_other_product(self):
        self.stopped_while_checking()

        class Other(Fake):
            key = "other"

            def fetch(self, work, offered):
                raise AssertionError("cannot start an update while rollback is pending")

        out = io.StringIO()
        with patch.object(update, "PRODUCTS", {"other": Other, "fake": Fake}), \
                patch.object(update, "right_moment", side_effect=update.Hold("the screen is locked")), \
                contextlib.redirect_stdout(out):
            code = update.main(["run", "--dest", str(self.root / "Applications"), "--state", str(self.folder)])
        self.assertEqual(code, 0)
        book = update.Book(self.folder)
        self.assertEqual(book.data["replacing"]["key"], "fake")
        self.assertEqual(book.data["checks"]["fake"]["outcome"], "hold")
        self.assertIn("still needs recovery", book.data["checks"]["other"]["message"])
        self.assertIn("the screen is locked", out.getvalue())

    def test_status_json_distinguishes_an_installed_build_from_a_stale_offer_and_a_hold(self):
        self.offer("1.0.0", 9)
        update.Book(self.folder).record("fake", update.Check("hold", "the screen is locked"))
        out = io.StringIO()
        with patch.object(update, "APPLICATIONS", self.root / "Applications"), \
                patch.object(update, "STATE", self.folder), patch.object(update, "PRODUCTS", {"fake": Fake}), \
                contextlib.redirect_stdout(out):
            self.assertEqual(update.main(["status", "--json"]), 0)
        row = json.loads(out.getvalue())["products"]["fake"]
        self.assertEqual(row["installed"], {"version": "1.0.0", "build": 10})
        self.assertEqual((row["offer"]["build"], row["offer_state"]), (9, "stale"))
        self.assertEqual(row["last_check"]["outcome"], "hold")
        self.assertFalse(row["recovery_pending"])

    def test_a_newer_waiting_offer_cannot_be_replaced_by_an_older_build(self):
        waiting = self.offer("1.0.0", 12)
        incoming = make_app(self.root / "incoming", "1.0.0", 11)
        with patch.object(update, "APPLICATIONS", self.root / "Applications"), patch.object(update, "Godspeed", Fake):
            with self.assertRaisesRegex(SystemExit, "Not newer than the offered"):
                update.offer(incoming, self.folder)
        self.assertEqual(update.version(waiting)[3], 12)

    def test_the_updater_does_not_measure_with_a_sleeping_display(self):
        with patch.object(update.taskset, "away", return_value=None), patch.object(update, "controlled", return_value=None), \
                patch.object(update.taskset, "display_awake", return_value=False, create=True), \
                patch.object(update, "idle_cpu", side_effect=AssertionError("must stop before sampling CPU")):
            with self.assertRaisesRegex(update.Hold, "display is asleep"):
                update.right_moment()

    def test_archive_allows_files_and_directories_but_refuses_links_and_escaped_paths(self):
        archive = self.root / "candidate.tar.gz"
        entries = [
            ("CuaDriver.app/Contents/Info.plist", tarfile.REGTYPE, True),
            ("CuaDriver.app/Contents", tarfile.DIRTYPE, True),
            ("CuaDriver.app/Contents/escape", tarfile.SYMTYPE, False),
            ("CuaDriver.app/Contents/escape", tarfile.LNKTYPE, False),
            ("../escape", tarfile.REGTYPE, False),
            ("/escape", tarfile.REGTYPE, False),
        ]
        for path, kind, permitted in entries:
            with self.subTest(path=path, kind=kind), tarfile.open(archive, "w:gz") as box:
                entry = tarfile.TarInfo(path)
                entry.type = kind
                box.addfile(entry)
            self.assertEqual(update.safe_archive(archive), permitted)

    def test_current_cua_must_pass_trust_checks_before_its_binary_runs(self):
        product = update.Cua(self.root / "Applications")
        with patch.object(product, "signed", return_value="wrong signature"), \
                patch.object(update, "sh", side_effect=AssertionError("must not run the binary")):
            with self.assertRaisesRegex(update.Refused, "installed Cua Driver cannot be trusted"):
                product.fetch(self.root, self.root / "candidate")

    def test_cua_download_must_match_its_requested_release(self):
        product = update.Cua(self.root / "Applications")
        self.product.app.rename(product.app)
        work = self.root / "work"
        work.mkdir()
        archive = b"release"

        def commands(command, *args, **_):
            if command == product.binary:
                result = {"update_available": True, "latest_version": "2.0.1", "current_version": "1.0.0",
                          "cache_hit": False, "checked_at": datetime.now(timezone.utc).isoformat(),
                          "selected_channel": "stable"}
                return SimpleNamespace(returncode=0, stdout=json.dumps(result))
            if command == "curl":
                target = args[-2]
                if target.name == "checksums.txt":
                    filename = "cua-driver-rs-2.0.1-darwin-{}.tar.gz".format(update.os.uname().machine)
                    target.write_text("{}  {}\n".format(hashlib.sha256(archive).hexdigest(), filename))
                else:
                    target.write_bytes(archive)
            if command == "tar":
                make_app(work / "unpacked", "2.0.0", 11).rename(work / "unpacked/CuaDriver.app")
            return SimpleNamespace(returncode=0)

        with patch.object(product, "signed", return_value=""), patch.object(update, "sh", side_effect=commands), \
                patch.object(update, "safe_archive", return_value=True):
            with self.assertRaisesRegex(update.Refused, "does not match the requested release 2.0.1"):
                product.fetch(work, self.root / "candidate")

    def test_cua_never_downloads_from_a_stale_or_wrong_channel_check(self):
        product = update.Cua(self.root / "Applications")
        self.product.app.rename(product.app)
        now = datetime.now(timezone.utc)
        good = {"update_available": True, "latest_version": "1.0.1", "current_version": "1.0.0",
                "cache_hit": False, "checked_at": now.isoformat(), "selected_channel": "stable"}
        cases = ({"cache_hit": True}, {"checked_at": (now - timedelta(minutes=5)).isoformat()},
                 {"selected_channel": "nightly"}, {"current_version": "0.9.9"}, {"latest_version": "1.0.0"})
        for fields in cases:
            with self.subTest(fields=fields), patch.object(product, "signed", return_value=""), \
                    patch.object(update, "sh", return_value=SimpleNamespace(
                        returncode=0, stdout=json.dumps({**good, **fields}))) as run:
                with self.assertRaises(update.Hold):
                    product.fetch(self.root, self.root / "candidate")
                run.assert_called_once_with(product.binary, "check-update", "--json", "--no-cache", timeout=60)

    def test_cua_requires_a_notarization_result(self):
        product = update.Cua(self.root / "Applications")
        for source, approved in (("Notarized Developer ID", True), ("Developer ID", False)):
            result = SimpleNamespace(returncode=0, stdout="", stderr="source={}\n".format(source))
            with patch.object(update.Product, "signed", return_value=""), patch.object(update, "sh", return_value=result):
                self.assertEqual(not product.signed(product.app), approved)

    def test_cua_permissions_reject_new_entitlements_and_usage_declarations(self):
        product = update.Cua(self.root / "Applications")
        app = self.offer("2.0.0", 11)
        for before, after, extra, warning in (
                ({"keep": True}, {}, False, ""),
                ({}, {}, False, ""),
                ({}, {"new": True}, False, "signed entitlements"),
                ({"keep": True}, {"keep": False}, False, "signed entitlements"),
                ({}, {}, True, "declares new permissions")):
            old_info = {"CFBundleExecutable": "cua-driver"}
            new_info = {**old_info, "NSMicrophoneUsageDescription": "synthetic"} if extra else old_info
            with patch.object(update, "app_entitlements",
                              side_effect=[{"driver": {"arm64": before}}, {"driver": {"arm64": after}}]), \
                    patch.object(update, "app_info", side_effect=[old_info, new_info]):
                result = product.candidate_policy(app)
                if warning:
                    self.assertIn(warning, result)
                else:
                    self.assertEqual(result, "")

    def test_a_new_binary_architecture_cannot_add_permissions(self):
        product = update.Cua(self.root / "Applications")
        app = self.offer("2.0.0", 11)
        for alternate, allowed in (({"keep": True}, True), ({"keep": True, "extra": True}, False)):
            before = {"driver": {"arm64": {"keep": True}}}
            after = {"driver": {"arm64": {"keep": True}, "x86_64": alternate}}
            with patch.object(update, "app_entitlements", side_effect=[before, after]), \
                    patch.object(update, "app_info", return_value={"CFBundleExecutable": "cua-driver"}):
                result = product.candidate_policy(app)
                self.assertEqual(not result, allowed)
                if not allowed:
                    self.assertIn("x86_64", result)

    def test_dormant_baseline_requires_driver_identity_and_postflight_requires_live_daemon(self):
        product = update.Cua(self.root / "Applications")
        grants = dict(accessibility=True, screen_recording=True, input_monitoring=False)
        source = dict(attribution="driver-daemon", bundle_id="com.trycua.driver", responsible_bundle_id="com.trycua.driver",
                      executable=str(product.binary), responsible_executable=str(product.binary))
        for live in (False, True):
            for who in (source, dict(source,responsible_bundle_id="other.app"), {}, None):
                body = dict(grants, daemon_running=live, source=who)
                with patch.object(update, "sh",return_value=SimpleNamespace(stdout=json.dumps(body),returncode=0)):
                    self.assertEqual(product.read_permissions(5,baseline=True),grants if who==source else None)
                    self.assertEqual(product.read_permissions(5),grants if live and who==source else None)

    def test_cua_permission_parity_detects_gains_and_losses(self):
        product = update.Cua(self.root / "Applications")
        product.live = True
        before = {"accessibility": True, "screen_recording": True, "input_monitoring": False}
        for after, result in ((before, ""), ({**before, "input_monitoring": True}, "changed permissions: input_monitoring"),
                              ({**before, "screen_recording": False}, "changed permissions: screen_recording")):
            with patch.object(product, "read_permissions", return_value=after), \
                    patch.object(product, "require_active_session"):
                self.assertEqual(product.permission_parity(before), result)

    def test_ready_only_defers_before_cua_download(self):
        class Offline(Fake):
            key = "cua"

            def fetch(self, work, offered):
                raise AssertionError("must not download while the screen is locked")

        with patch.object(update, "right_moment", side_effect=update.Hold("the screen is locked")) as moment, \
                self.assertRaises(update.Hold) as held:
            update.attempt(Offline(self.product.app.parent), self.folder, ready_only=True,
                           moment=moment)
        self.assertIsNone(held.exception.candidate)

    def test_hold_after_discovery_records_candidate_version(self):
        self.offer("1.0.0", 11)
        out = io.StringIO()
        with patch.object(update, "PRODUCTS", {"fake": Fake}), \
                patch.object(update, "right_moment", side_effect=update.Hold("the screen is locked")), \
                contextlib.redirect_stdout(out):
            self.assertEqual(update.main(["run", "--dest", str(self.product.app.parent),
                                          "--state", str(self.folder)]), 0)
        receipt = update.Book(self.folder).data["checks"]["fake"]
        self.assertEqual(receipt["outcome"], "hold")
        self.assertEqual(receipt["candidate"], {"version": "1.0.0", "build": 11})

    def test_emergency_recovery_restores_files_without_launching_on_a_locked_screen(self):
        self.stopped_while_checking()
        shutil.rmtree(self.product.app)
        self.product.live = True
        with patch.object(self.product, "activate") as activate, \
                patch.object(update.taskset, "screen_locked", return_value=True):
            with self.assertRaisesRegex(update.Hold, "session is locked"):
                self.recover(moment=lambda: self.fail("must restore missing app files before checking the session"))
            activate.assert_not_called()
        self.assertEqual(self.installed(), 10)
        self.assertIn("replacing", update.Book(self.folder).data)

    def test_sleep_during_postflight_restores_previous_files_without_launching(self):
        self.offer("1.0.0", 11)
        self.product.live = True
        with patch.object(self.product, "activate") as activate, \
                patch.object(update.taskset, "screen_locked", side_effect=[False, False]), \
                patch.object(update.taskset, "display_awake", side_effect=[True, False]):
            with self.assertRaisesRegex(update.Hold, "display is asleep"):
                self.run_once()
            activate.assert_not_called()
        self.assertEqual(self.installed(), 10)
        self.assertIn("replacing", update.Book(self.folder).data)

    def test_live_smoke_passes_the_no_wake_option_to_the_task_set(self):
        def measure(command, _seconds):
            self.assertIn("--require-awake", command)
            self.assertIn("--no-sentinel", command)
            Path(command[command.index("--out") + 1]).write_text(json.dumps(report()))
            return ""

        with patch.object(update, "run_and_stop_politely", side_effect=measure):
            self.assertTrue(update.measure(self.product.app, runs=1, sentinel=False, jobs=["tick"],
                                           require_awake=True)["solved"])


if __name__ == "__main__":
    unittest.main()
