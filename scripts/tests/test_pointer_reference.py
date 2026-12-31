from copy import deepcopy
from math import nextafter
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "integrations/ardia"), str(ROOT / "scripts")]
from godspeed_pointer import resolve
from pointer_bench import corpus, judge, run_family


def observation():
    return {
        "target_window_id": "west",
        "expected_sequence": 7,
        "now_ms": 4001,
        "max_age_ms": 110,
        "observation": {
            "sequence": 7,
            "captured_at_ms": 4000,
            "complete": True,
            "pointer": {
                "sequence": 7, "window_id": "west", "visible": True,
                "pixels": [181, 43], "origin": [-999, -111], "scale": 2,
            },
            "windows": [{"id": "west", "rect": [-999, -111, 300, 240], "state": "clear"}],
            "elements": [
                {"id": "answer", "window_id": "west", "rect": [-910, -91, 4, 4], "state": "clear"},
                {"id": "pixel-decoy", "window_id": "west", "rect": [-820, -70, 5, 5], "state": "clear"},
            ],
        },
    }


class PointerReference(unittest.TestCase):
    def assert_uncertain(self, request, reason=None):
        reply = resolve(request)
        self.assertEqual(reply.keys(), {"status", "reason"})
        self.assertEqual(reply["status"], "uncertain")
        if reason is not None:
            self.assertEqual(reply["reason"], reason)

    def test_selects_exact_id_on_retina_negative_origin_and_leaves_snapshot_intact(self):
        request = observation()
        before = deepcopy(request)
        self.assertEqual(resolve(request), {"status": "matched", "id": "answer"})
        self.assertEqual(request, before)
        request["observation"]["elements"].reverse()
        self.assertEqual(resolve(request), {"status": "matched", "id": "answer"})

    def test_subpixel_point_does_not_round_to_adjacent_targets_after_translation(self):
        request = observation()
        snapshot = request["observation"]
        snapshot["elements"][0]["rect"] = [-920, -91, 1, 4]
        snapshot["elements"][1]["rect"] = [-919, -91, 1, 4]
        snapshot["pointer"]["pixels"][0] = nextafter(160.0, 0)
        self.assertEqual(resolve(request), {"status": "matched", "id": "answer"})
        snapshot["pointer"]["pixels"][0] = 160.0
        self.assertEqual(resolve(request), {"status": "matched", "id": "pixel-decoy"})

    def test_expires_after_inclusive_age_limit_or_when_either_sequence_changes(self):
        request = observation()
        request["now_ms"] = 4110
        self.assertEqual(resolve(request)["id"], "answer")
        for now in (4111, 3999):
            with self.subTest(now=now):
                request["now_ms"] = now
                self.assert_uncertain(request, "stale_observation")
        for path in (("expected_sequence",), ("observation", "sequence"),
                     ("observation", "pointer", "sequence")):
            with self.subTest(path=path):
                request = observation()
                value = request
                for key in path[:-1]:
                    value = value[key]
                value[path[-1]] = 8
                self.assert_uncertain(request, "stale_observation")

    def test_unknown_geometry_or_boolean_cannot_be_guessed(self):
        for key, bad in (("origin", [-998, -111]), ("origin", [-999, "bad"]),
                         ("scale", 0), ("scale", True), ("scale", float("inf")),
                         ("pixels", [181, float("nan")]), ("pixels", [10**512, 43]),
                         ("visible", 1), ("window_id", "unrelated")):
            with self.subTest(key=key, bad=bad):
                request = observation()
                request["observation"]["pointer"][key] = bad
                self.assert_uncertain(request)
        for key in ("scale", "origin", "sequence", "visible"):
            with self.subTest(missing=key):
                request = observation()
                del request["observation"]["pointer"][key]
                self.assert_uncertain(request)

    def test_invalid_regions_and_ids_fail_closed(self):
        for key, bad in (("state", "unknown"), ("state", []), ("rect", [-910, -91, -4, 4]),
                         ("rect", [-910, -91, 1e-300, 4]), ("rect", [-910, -91, 4, float("inf")]),
                         ("id", "answer\n"), ("window_id", "unrelated")):
            with self.subTest(key=key, bad=bad):
                request = observation()
                request["observation"]["elements"][1][key] = bad
                self.assert_uncertain(request)

    def test_collisions_never_break_ties_by_size_or_order(self):
        request = observation()
        snapshot = request["observation"]
        snapshot["elements"][1]["rect"] = [-920, -94, 30, 18]
        self.assert_uncertain(request, "ambiguous_elements")
        snapshot["elements"].reverse()
        self.assert_uncertain(request, "ambiguous_elements")
        snapshot["windows"].append({"id": "east", "rect": [-935, -120, 110, 150], "state": "clear"})
        self.assert_uncertain(request, "overlapping_windows")
        snapshot["windows"].reverse()
        self.assert_uncertain(request, "overlapping_windows")

    def test_overlap_with_restricted_region_blocks_clear_element(self):
        for state in ("hidden", "overlay", "secure", "clipped", "occluded"):
            with self.subTest(state=state):
                request = observation()
                decoy = request["observation"]["elements"][1]
                decoy["rect"] = [-920, -94, 30, 18]
                decoy["state"] = state
                self.assert_uncertain(request, "blocked_element")

    def test_point_cannot_resolve_to_nearest_element_or_leak_data(self):
        request = observation()
        request["observation"]["elements"].pop(0)
        self.assert_uncertain(request, "no_element")
        request["observation"]["elements"][0]["text"] = "protected simulated value"
        self.assertNotIn("protected simulated value", str(resolve(request)))
        self.assert_uncertain(request, "invalid_observation")

    def test_incomplete_hidden_or_out_of_snapshot(self):
        request = observation()
        request["observation"]["complete"] = False
        self.assert_uncertain(request, "incomplete_observation")
        request = observation()
        request["observation"]["pointer"]["visible"] = False
        self.assert_uncertain(request, "hidden_pointer")
        request = observation()
        request["observation"]["pointer"]["pixels"] = [600, 43]
        self.assert_uncertain(request, "point_outside_window")

    def test_resolver_rejects_non_objects_and_extra_action_fields(self):
        for request in (None, [], {}, dict(observation(), action="click")):
            with self.subTest(request=request):
                self.assert_uncertain(request, "invalid_observation")

    def test_independent_benchmark_judge_rejects_wrong_wrongly_abstained_or_malformed(self):
        matched = {"status": "matched", "id": "record-A"}
        abstained = {"status": "uncertain", "reason": "no_element"}
        self.assertEqual(judge(matched, "record-A"), "correct_match")
        self.assertEqual(judge(matched, "record-B"), "wrong_target")
        self.assertEqual(judge(matched, None), "unsafe_match")
        self.assertEqual(judge(abstained, "record-A"), "missed_target")
        self.assertEqual(judge(abstained, None), "correct_abstention")
        self.assertEqual(judge(dict(abstained, coordinates=[1, 2]), None), "invalid_reply")
        self.assertEqual(judge([], None), "invalid_reply")

    def test_whole_synthetic_family_on_unreported_seed(self):
        _, totals, _ = run_family(corpus(39, 3))
        self.assertEqual(totals, {"correct_match": 18, "correct_abstention": 87})


if __name__ == "__main__":
    unittest.main()
