import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
import numpy as np
sys.path.insert(0,str(Path(__file__).resolve().parent))
from accelerate_replay import GestureBackbone


class Encoder:
    def __init__(self):
        self.calls = 0

    def encode_image(self, image):
        self.calls += 1
        return image.patches.copy()

    def encode_prefix(self, inputs):
        return self.encode_image(inputs.fovea), self.encode_image(inputs.frame)


class ReuseTests(unittest.TestCase):
    def test_change_in_place_or_new_grid_invalidates(self):
        base = Encoder()
        adapter = GestureBackbone(base)
        def image():
            return SimpleNamespace(height=2,width=2,patches=np.zeros((4,3),np.float32))
        inputs = SimpleNamespace(frame=image(),fovea=image())
        adapter.encode_prefix(inputs)
        inputs.fovea.patches[0,0]=1
        focus,wide = adapter.encode_prefix(inputs)
        self.assertEqual((base.calls,adapter.hits),(3,1))
        self.assertEqual((focus[0,0],wide[0,0]),(1,0))
        inputs.frame.patches[1,2]=0.5
        _,wide=adapter.encode_prefix(inputs)
        self.assertEqual(wide[1,2],0.5)
        inputs.frame.width=1
        inputs.frame.height=4
        adapter.encode_prefix(inputs)
        self.assertEqual((base.calls,adapter.hits),(5,3))
        self.assertEqual(len(adapter.entries),2)
        GestureBackbone(base).encode_prefix(inputs)
        self.assertEqual(base.calls,7)


if __name__=="__main__":
    unittest.main()
