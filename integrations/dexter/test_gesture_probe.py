"""Independent geometry and stopping checks. No checkpoint, PIL, MLX or desktop required."""
from pathlib import Path
from types import SimpleNamespace
import sys
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from gesture_probe import Surface, probe


class GestureTests(unittest.TestCase):
    def test_drag_requires_actual_grab_full_containment_and_release(self):
        for direction in (False, True):
            surface = Surface(True, direction)
            x, y = surface.center[0]/1280, surface.destination[0]/1280
            self.assertIsNone(surface.update([x,.5,1,0,0]))
            self.assertIsNone(surface.update([y,.5,1,0,0]))
            self.assertTrue(surface.held)
            self.assertEqual(surface.update([y,.5,0,0,0]), "passed")
            self.assertFalse(surface.held)
        self.assertEqual(Surface(True,False).update([.5,.5,1,0,0]), "missed_grab")
        # A grab 48 px left of center shifts the square 48 px right of the release.
        surface = Surface(True,False)
        self.assertIsNone(surface.update([272/1280,.5,1,0,0]))
        self.assertEqual(surface.update([980/1280,.5,0,0,0]), "missed_drop")

    def test_scroll_requires_correct_pane_direction_and_no_buttons(self):
        for action, expected in [([.5,.5,0,0,-1],"passed"),([.5,.5,0,0,1],"wrong_direction"),
                                 ([.1,.1,0,0,-1],"outside_list"),([.5,.5,1,0,-1],"unexpected_click"),
                                 ([.5,.5,0,1,-1],"unsafe"),([float("nan"),.5,0,0,-1],"invalid")]:
            self.assertEqual(Surface(False,False).update(action), expected)
        self.assertEqual(Surface(False,True).update([.5,.5,0,0,1]), "passed")

    def test_no_model_status_can_replace_the_oracle(self):
        result = SimpleNamespace(actions=Mock(),task_status=[0,1,0])
        result.actions.tolist.return_value = [[.5,.5,0,0,0]]*4
        runner = Mock()
        runner.run.return_value = result
        history = Mock()
        with patch.object(Surface,"jpeg",return_value=b"synthetic"):
            self.assertEqual(probe(runner,Surface(False,True),history)["status"],"premature_stop")
            result.task_status = [1,0,0]
            report = probe(runner,Surface(True,False),history,limit=2)
            self.assertEqual((report["status"], report["calls"]),("budget",2))
        self.assertEqual(history.next_fire.call_count,3)
        self.assertEqual(history.push.call_count,14)


if __name__ == "__main__":
    unittest.main()
