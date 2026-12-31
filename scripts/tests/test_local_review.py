"""Public contract for offline planning through the Godspeed adapter."""
from pathlib import Path
from types import SimpleNamespace
import json
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "integrations/ardia"))
import godspeed_paths as paths
import godspeed_worklists as lists


def review(docs, cancelled=False, **extra):
    return paths.local_review(SimpleNamespace(args={"documents": docs, **extra}, stopped=lambda:cancelled))


class LocalReview(unittest.TestCase):
    def test_batch_is_advisory_in_order_and_minimal(self):
        cases = json.loads((ROOT / "scripts/tests/fixtures/worklist_cases.json").read_text())
        result = review([case["input"] for case in cases])
        self.assertFalse(result["isError"])
        body = result["structuredContent"]
        self.assertTrue(body["review_only"])
        self.assertEqual(body["delivery"], "acknowledged")
        self.assertEqual(len(body["results"]), len(cases))
        for case, actual in zip(cases, body["results"]):
            expected = case["expected"].copy()
            if "updates" in expected:
                expected["eligible"] = [row["id"] for row in expected.pop("updates")]
            self.assertEqual(actual["kind"], case["input"]["kind"])
            self.assertEqual(set(actual), set(expected) | {"kind"})
            for key, ids in expected.items():
                self.assertCountEqual(ids, actual[key])
        for private in ["mailto:", "https:", "Ready", "secret", "Dispatch", "newsletter"]:
            self.assertNotIn(private, str(result))

    def test_no_partial_or_impure_requests(self):
        ok = {"kind":"inbox", "messages":[]}
        for result in [review([ok], cancelled=True), review([]), review([ok]*17),
                       review([ok], execute=True), review([ok, dict(ok, action="unsubscribe")]),
                       review([{"kind":"sheet","tasks":[{"id":"a","value":"x"}]}]),
                       review([dict(ok, messages=[{"id":"invalid id"}])])]:
            self.assertTrue(result["isError"])
            self.assertNotIn("results", result["structuredContent"])

    def test_changed_rows_never_written_or_replayed(self):
        task = {"id":"A","value":"new"}
        row = dict(task, value="old", blocked=False, done=False)
        plan = lists.plan({"kind":"sheet","tasks":[task],"rows":[row]})
        for latest in [[row,row], [], [dict(row,done=True)], [dict(row,value="changed")],
                       [dict(row,protected=True)], [dict(row,blocked=0)]]:
            self.assertEqual(lists.apply_sheet(plan, latest), latest)

    def test_malformed_header_or_conflicting_id(self):
        m = dict(id="x",sender="hello@a.test",subject="Newsletter",body="",list_id="weekly.a.test",
                 list_unsubscribe="<https://a.test/leave>")
        for bad in ["<https://a.test@x.test>", "<https://a.test/%0d%0a>", "<mailto:a@x.test>", "<https://[>"]:
            self.assertEqual(lists.plan({"kind":"inbox","messages":[dict(m,list_unsubscribe=bad)]})["blocked"],["x"])
        self.assertEqual(lists.plan({"kind":"inbox","messages":[m,m]})["blocked"],["x"])


if __name__ == "__main__":
    unittest.main()
