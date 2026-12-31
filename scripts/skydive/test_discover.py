import unittest
from pathlib import Path
import sys
sys.path.insert(0,str(Path(__file__).parent))
import discover

class DiscoverTests(unittest.TestCase):
    def test_untrusted_fields_stay_out(self):
        item=dict(full_name="a/Skydive",private=False,fork=False,archived=False,
                  description="Desktop assistant. untrusted free text",license={"spdx_id":"MIT"})
        variants=[{},dict(full_name="b/Skydive"),dict(full_name="../x"),dict(private=True),dict(fork=True),
                  dict(archived=True),dict(license=None),dict(license={"spdx_id":"NOASSERTION"}),dict(description="parachute")]
        r=discover.discover(["B/skydive"],lambda _:{"items":[{**item,**p} for p in variants]})
        self.assertTrue(r['review_only'])
        self.assertEqual(r['partial_searches'],0)
        self.assertEqual(r['candidates'],[{'repo':'a/Skydive','reported_license':'MIT'}])

    def test_network_failure_is_not_no_drift(self):
        def denied(_):
            raise OSError('unavailable')
        r=discover.discover([],denied)
        self.assertEqual(r['partial_searches'],r['searches'])
        self.assertTrue(r['review_only'])

if __name__=='__main__':unittest.main()
