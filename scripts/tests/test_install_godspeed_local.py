"""The installer on a throwaway folder and HOME, with stand-ins for the signing tools."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "install-godspeed-local.sh"


@unittest.skipUnless(sys.platform == "darwin", "ditto and LaunchServices are Mac only")
class InstallTests(unittest.TestCase):
    def setUp(self):
        box = tempfile.TemporaryDirectory()
        self.addCleanup(box.cleanup)
        self.root = Path(box.name)
        self.dest = self.root / "Applications"
        self.trash = self.root / "home/.Trash"
        self.tools = self.root / "tools"
        for folder in (self.dest, self.trash, self.tools):
            folder.mkdir(parents=True)
        self.tool("codesign", "exit 0")
        self.tool("pkill", "exit 0")
        self.staged = self.app(self.root / "staged", "new")

    def tool(self, name, body):
        path = self.tools / name
        path.write_text("#!/bin/bash\n" + body + "\n")
        path.chmod(0o755)

    def app(self, folder, body):
        binary = folder / "GODSPEED.app/Contents/MacOS/OpenComputerUse"
        binary.parent.mkdir(parents=True)
        binary.write_text(body)
        binary.chmod(0o755)
        return folder / "GODSPEED.app"

    def install(self):
        return subprocess.run(["bash", str(SCRIPT), "--install-staged", str(self.staged)], capture_output=True, text=True,
                              env={"PATH": "{}:/usr/bin:/bin".format(self.tools), "HOME": str(self.root / "home"),
                                   "TMPDIR": str(self.root), "GODSPEED_INSTALL_DIR": str(self.dest)})

    def installed(self):
        return (self.dest / "GODSPEED.app/Contents/MacOS/OpenComputerUse").read_text()

    def test_a_first_install_and_an_update_that_keeps_the_old_copy(self):
        self.tool("codesign", "[[ $1 == -d ]] && echo 'designated => us'; exit 0")
        done = self.install()
        self.assertEqual((done.returncode, self.installed()), (0, "new"), done.stderr)
        self.app(self.root / "second", "newer")
        self.staged = self.root / "second/GODSPEED.app"
        self.assertEqual((self.install().returncode, self.installed()), (0, "newer"))
        self.assertEqual([path.name for path in self.dest.iterdir()], ["GODSPEED.app"])
        self.assertEqual(len(list(self.trash.glob("GODSPEED old *"))), 1)

    def test_a_copy_that_fails_or_is_damaged_leaves_the_installed_app(self):
        self.app(self.dest, "old")
        self.tool("ditto", 'mkdir "$2"; exit 1')
        self.assertNotEqual(self.install().returncode, 0)
        self.assertEqual(self.installed(), "old")
        (self.tools / "ditto").unlink()
        self.tool("codesign", '[[ "${@: -1}" == *installing ]] && exit 1; exit 0')
        self.assertNotEqual(self.install().returncode, 0)
        self.assertEqual(self.installed(), "old")


if __name__ == "__main__":
    unittest.main()
