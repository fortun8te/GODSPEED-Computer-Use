import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import vendor_check  # noqa: E402

A, B, C, T = 'a' * 40, 'b' * 40, 'c' * 40, 'f' * 40


def manifest(upstream):
    return {'repo': 'o/r', 'license': 'MIT', 'recipes': [
        {'name': 'keys', 'why': '', 'local': ['Keys.swift'], 'commit': A, 'upstream': upstream}]}


def fake(files, tip=T):
    """files maps path -> blob at tip; absent paths are 404."""
    def fetch(path):
        if path == 'repos/o/r/commits/HEAD':
            return {'sha': tip}
        name, ref = path.removeprefix('repos/o/r/contents/').split('?ref=')
        assert ref == tip
        return {'sha': files[name]} if name in files else None
    return fetch


class VendorCheckTests(unittest.TestCase):
    def test_unchanged(self):
        lines, changed, ok = vendor_check.check(manifest({'k.rs': B}), fake({'k.rs': B}))
        self.assertEqual((changed, ok), ([], True))
        self.assertEqual(lines, ['keys unchanged'])

    def test_changed_added_and_removed_are_reported(self):
        lines, changed, ok = vendor_check.check(
            manifest({'k.rs': B, 'new.rs': None, 'gone.rs': C}), fake({'k.rs': C, 'new.rs': A}))
        self.assertEqual(changed, ['keys'])
        self.assertTrue(ok)
        text = '\n'.join(lines)
        self.assertIn('k.rs changed', text)
        self.assertIn('new.rs added', text)
        self.assertIn('gone.rs removed', text)
        self.assertIn(f'compare/{A}...{T}', text)
        self.assertIn('local Keys.swift', text)

    def test_unreadable_file_makes_the_check_incomplete(self):
        def fetch(path):
            if path.endswith('HEAD'):
                return {'sha': T}
            raise RuntimeError('network')
        _, changed, ok = vendor_check.check(manifest({'k.rs': B}), fetch)
        self.assertFalse(ok)
        self.assertEqual(changed, ['keys'])

    def test_exit_codes(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'vendor.json'
            path.write_text(json.dumps(manifest({'k.rs': B})))
            self.assertEqual(vendor_check.main(['check'], fake({'k.rs': B}), path), 0)
            self.assertEqual(vendor_check.main(['check'], fake({'k.rs': C}), path), 2)

            def broken(_):
                raise RuntimeError('down')
            self.assertEqual(vendor_check.main(['check'], broken, path), 1)

    def test_check_never_edits_and_pin_records_blobs(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'vendor.json'
            path.write_text(json.dumps(manifest({'k.rs': B, 'new.rs': None})))
            before = path.read_text()
            vendor_check.main(['check'], fake({'k.rs': C}), path)
            self.assertEqual(path.read_text(), before)
            self.assertEqual(vendor_check.main(['pin', 'keys', T], fake({'k.rs': C, 'new.rs': A}), path), 0)
            recipe = json.loads(path.read_text())['recipes'][0]
            self.assertEqual(recipe['commit'], T)
            self.assertEqual(recipe['upstream'], {'k.rs': C, 'new.rs': A})

    def test_manifest_validation(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'vendor.json'
            bad = manifest({'k.rs': 'not-a-sha'})
            path.write_text(json.dumps(bad))
            with self.assertRaises(ValueError):
                vendor_check.load(path)
            twice = manifest({'k.rs': B})
            twice['recipes'].append(dict(twice['recipes'][0]))
            path.write_text(json.dumps(twice))
            with self.assertRaises(ValueError):
                vendor_check.load(path)

    def test_pin_refuses_short_commit_and_unknown_recipe(self):
        with self.assertRaises(ValueError):
            vendor_check.pin(manifest({'k.rs': B}), 'keys', 'abc', fake({}))
        with self.assertRaises(ValueError):
            vendor_check.pin(manifest({'k.rs': B}), 'nope', T, fake({}))

    def test_shipped_manifest_is_valid_and_points_at_real_local_files(self):
        root = Path(__file__).resolve().parents[2]
        data = vendor_check.load()
        for recipe in data['recipes']:
            for local in recipe['local']:
                self.assertTrue((root / local).is_file(), local)


if __name__ == '__main__':
    unittest.main()
