import base64
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import stage_review  # noqa: E402

A, B, T = 'a' * 40, 'b' * 40, 'f' * 40
UPSTREAM = f"""x/y {B} review
https://github.com/x/y/compare/{A}...{B}
Review MIT src/a.py docs/b.md
z/w {A} unchanged
"""


def fetch(path):
    if path.endswith('/commits/HEAD'):
        return {'sha': T}
    name, ref = path.split('/contents/')[1].split('?ref=')
    if path.startswith('repos/o/r/') and name == 'k.rs':
        return {'sha': B if ref == T else A, 'encoding': 'base64',
                'content': base64.b64encode(f'{ref[:1]} {name}'.encode()).decode()}
    if path.startswith('repos/x/y/'):
        return {'sha': A, 'encoding': 'base64', 'content': base64.b64encode(f'{ref[:1]} {name}'.encode()).decode()}
    return None


class StageReviewTests(unittest.TestCase):
    def test_parse_keeps_only_projects_marked_for_review(self):
        items = stage_review.parse_upstream(UPSTREAM)
        self.assertEqual(items, [{'repo': 'x/y', 'new': B, 'old': A, 'license': 'MIT',
                                  'paths': ['src/a.py', 'docs/b.md']}])

    def test_stage_copies_old_and_new_files_offline(self):
        manifest = {'repo': 'o/r', 'license': 'MIT', 'recipes': [
            {'name': 'keys', 'why': '', 'local': [], 'commit': A, 'upstream': {'k.rs': A}}]}
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            ok, moved = stage_review.stage(out, fetch, UPSTREAM, manifest)
            self.assertTrue(ok and moved)
            self.assertEqual((out / 'recipes/keys/old__k.rs').read_text(), 'a k.rs')
            self.assertEqual((out / 'recipes/keys/new__k.rs').read_text(), 'f k.rs')
            self.assertEqual((out / 'projects/x__y/new__src__a.py').read_text(), 'b src/a.py')
            self.assertIn('x/y MIT', (out / 'SUMMARY.txt').read_text())
            info = (out / 'recipes/keys/INFO.json').read_text()
            self.assertIn(f'"tip": "{T}"', info)
            self.assertIn(f'"k.rs": "{B}"', info)

    def test_nothing_moved(self):
        manifest = {'repo': 'o/r', 'license': 'MIT', 'recipes': [
            {'name': 'keys', 'why': '', 'local': [], 'commit': A, 'upstream': {'k.rs': B}}]}
        with tempfile.TemporaryDirectory() as tmp:
            ok, moved = stage_review.stage(Path(tmp), fetch, 'z/w unchanged\n', manifest)
            self.assertEqual((ok, moved), (True, False))

    def test_one_unreachable_project_does_not_stop_the_others(self):
        def flaky(path):
            if path.startswith('repos/o/r') or 'b.md' in path:
                raise OSError('offline')
            return fetch(path)
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            ok, moved = stage_review.stage(out, flaky, UPSTREAM, {'repo': 'o/r', 'license': 'MIT', 'recipes': []})
            self.assertEqual((ok, moved), (False, True))
            self.assertTrue((out / 'projects/x__y/new__src__a.py').exists())
            self.assertIn('check failed', (out / 'SUMMARY.txt').read_text())

    def test_a_file_github_does_not_send_is_named_as_too_large(self):
        data = stage_review.content(lambda _: {'encoding': 'none', 'content': ''}, 'x/y', 'big.bin', A)
        self.assertIn(b'larger', data)

    def test_unsafe_names_are_flattened(self):
        self.assertEqual(stage_review.safe('../a b/c.rs'), '..__a__b__c.rs')
        self.assertNotIn('/', stage_review.safe('x/../../y'))


if __name__ == '__main__':
    unittest.main()
