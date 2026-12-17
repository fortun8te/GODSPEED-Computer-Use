import importlib.util
import json
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location('provider_check',Path(__file__).with_name('check.py'))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class ProviderContract(unittest.TestCase):
    def setUp(self):
        self.cases = check.examples()
        self.rows = [dict(v=c['v'], bank=c['bank'], id=c['id'], revision='test-v1', ms=1,
                          operation=None, label=None, confidence=0, runnerUp=0) for c in self.cases]

    def read(self, rows):
        return check.validate(b'\n'.join(json.dumps(r).encode() for r in rows),self.cases)

    def test_tag_identity_and_stable_version_order(self):
        a,b = 'a'*40, 'b'*40
        refs = f"{a} HEAD\n{b} refs/tags/v0.9.0\n{a} refs/tags/v0.9.0^{{}}\n{b} refs/tags/v0.10.0\n{b} refs/tags/v1.0.0-rc1"
        self.assertEqual(check.revisions(refs,'v0.9.0'), (a,a,'v0.10.0'))
        self.assertEqual(check.revisions(refs,'v0.10.0'), (a,b,'v0.10.0'))
        for malformed in [refs+'\n'+a+' HEAD', 'bad HEAD', '', f'{a} HEAD']:
            with self.assertRaises(ValueError):
                check.revisions(malformed,'v0.9.0')

    def test_export_is_synthetic_and_blind(self):
        self.assertTrue(all(set(c)=={'v','bank','id','goal'} for c in self.cases))
        self.assertEqual(len({c['bank'] for c in self.cases}),1)

    def test_full_batch_and_abstention(self):
        self.rows[0].update(operation='turnOn',label='Show grid',confidence=.94,runnerUp=.02)
        rows,revision,p95 = self.read(list(reversed(self.rows)))
        self.assertEqual((revision,p95),('test-v1',1))
        self.assertEqual(len(rows),len(self.cases))
        self.assertEqual(rows[-1]['label'],'Show grid')

    def test_slow_candidate_stops_before_swift(self):
        import tempfile
        for row in self.rows[-5:]:
            row['ms'] = 250
        with tempfile.TemporaryDirectory() as d:
            path = Path(d)/'slow.jsonl'
            path.write_text('\n'.join(json.dumps(r) for r in self.rows))
            with self.assertRaisesRegex(ValueError,'p95'):
                check.evaluate(path)

    def test_reject_incomplete_and_duplicate_reports(self):
        for rows in [self.rows[:-1],self.rows+[self.rows[0]],[],[self.rows[0]]*len(self.rows)]:
            with self.assertRaises(ValueError):
                self.read(rows)
        with self.assertRaises(ValueError):
            check.validate(b'{"id":"one","id":"two"}',self.cases)
        with self.assertRaises(ValueError):
            check.validate(b'a'*1048577,self.cases)

    def test_reject_unsafe_and_malformed_replies(self):
        for change in [dict(v=True),dict(v=2),dict(bank='stale'),dict(revision='other'),
                       dict(operation='click'),dict(command='ignored'),dict(label='hidden'),
                       dict(operation='turnOn',label='invented'),dict(ms=-1),dict(ms=float('inf')),
                       dict(runnerUp=float('nan')),dict(confidence=True),dict(ms='5')]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.read([dict(self.rows[0],**change)]+self.rows[1:])


if __name__ == '__main__':
    unittest.main()
