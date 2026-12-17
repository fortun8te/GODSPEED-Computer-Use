import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

spec=importlib.util.spec_from_file_location("flows",Path(__file__).resolve().parents[1]/"godspeed-flow.py")
flows=importlib.util.module_from_spec(spec)
spec.loader.exec_module(flows)


class SavedFlows(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root=Path(tmp.name)
        self.plan={"app":"Example","pin_window":True,"steps":[{"tool":"click","label":"Display"}],
                   "done_when":{"text":"{{destination}}"}}

    def test_roundtrip(self):
        self.assertFalse(flows.save(self.root,"test/show",self.plan)["executed"])
        with self.assertRaises(FileExistsError):flows.save(self.root,"test/show",self.plan)
        p=flows.read(flows.path_for(self.root,"test/show"))
        self.assertEqual(p,self.plan)
        out=flows.compile_job(p,{"destination":"Panel visible"})
        self.assertTrue(out["strict_background"])
        self.assertEqual(out["done_when"],[{"text":"Panel visible"}])
        self.assertNotIn("Panel visible",json.dumps(p))

    def test_inputs(self):
        for v in [{},{"destination":"{{other}}"},{"destination":"ok"},{"destination":"result","other":"more"}]:
            with self.assertRaises(ValueError):flows.compile_job(self.plan,v)
        for k in ["../bad","test/bad/next","/root","test/."]:
            with self.assertRaises(ValueError):flows.path_for(self.root,k)
        for s in [{"tool":"click","x":1},{"tool":"click","label":"Send"},{"tool":"click","label":"{{input}}"},
                  {"tool":"type_text","text":"private"}]:
            with self.assertRaises(ValueError):flows.validate(dict(self.plan,steps=[s]))

    def test_exact_verified_champion_only(self):
        row=dict(app="Example",goal="Show controls",champion=True,verified=True,version="1",
                 steps=[{}],window={"id":1},params={},failures=0,done_when=[{"text":"Panel visible"}])
        for rows in [[row],[row,row],[dict(row,verified=False)],[dict(row,failures=1)],[dict(row,window=None)],
                     [dict(row,params={"a":"private"})],[dict(row,champion=False)]]:
            (self.root/"recipes.json").write_text(json.dumps(rows))
            match=flows.lookup(self.root,"Example","Show controls")
            self.assertEqual(match is not None,rows==[row])
            self.assertIsNone(flows.lookup(self.root,"Example","Show controls!"))
            self.assertNotIn("steps",match or {})
