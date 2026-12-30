import importlib.util
import tempfile
import unittest
from pathlib import Path

SOURCE = Path(__file__).resolve().parents[2] / "integrations/ardia/godspeed_appnotes.py"
spec = importlib.util.spec_from_file_location("godspeed_appnotes", SOURCE)
notes = importlib.util.module_from_spec(spec)
spec.loader.exec_module(notes)


class AppNotesTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / "chat.md").write_text("apps: Chat, com.example.chat\n- Use Page_Down.\n")

    def test_shown_once_across_name_and_bundle(self):
        session = notes.AppNotes(self.root, enabled=True)
        self.assertIn("Use Page_Down.", session.first("com.example.CHAT"))
        self.assertIsNone(session.first("\u200eChat"))
        self.assertIn("Use Page_Down.", notes.AppNotes(self.root, enabled=True).first("Chat"))

    def test_never_learn_a_credential_from_a_note(self):
        (self.root / "secret.md").write_text("apps: Foo\nAPI key: fixture-demo-1234\n")
        (self.root / "other.md").symlink_to(self.root / "chat.md")
        self.assertIsNone(notes.AppNotes(self.root, enabled=True).first("Foo"))
        with self.assertRaises(ValueError):
            notes.parse(self.root / "other.md")

    def test_unknown_missing_and_disabled_are_silent(self):
        session = notes.AppNotes(self.root, enabled=True)
        for app in (None, "", 4, "Chat 2", "../chat"):
            self.assertIsNone(session.first(app))
        self.assertIsNone(notes.AppNotes(self.root, enabled=False).first("Chat"))
        self.assertIsNone(notes.AppNotes(self.root / "gone", enabled=True).first("Chat"))

    def test_broken_or_oversized_file_is_skipped(self):
        (self.root / "a.md").write_bytes(b"\xff\xfe")
        (self.root / "b.md").write_text("apps: Big\n" + "x" * (notes.LIMIT + 1))
        session = notes.AppNotes(self.root, enabled=True)
        self.assertIsNone(session.first("Big"))
        self.assertIsNotNone(session.first("Chat"))


if __name__ == "__main__":
    unittest.main()
