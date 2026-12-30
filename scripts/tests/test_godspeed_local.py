import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest
import wave
from xml.etree import ElementTree
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "godspeed-local.py"
voice = runpy.run_path(str(SCRIPT))


class FinalCommandTests(unittest.TestCase):
    def setUp(self):
        self.option = {"goal":"Klik op Details","done_when":{"text":"Details open"}}
        self.packet = {"app":"test.practice","window_id":47,"choices":[self.option]}

    def test_bound_request_never_borrows_inference(self):
        index,args = voice["choose"](self.packet,"KLIK  op details.")
        self.assertEqual(index,1)
        self.assertEqual(args["goal"],self.option["goal"])
        self.assertEqual(args["window_id"],47)
        self.assertEqual(args["inference"],"command")
        self.assertTrue(args["strict_background"])
        self.assertEqual(args["max_steps"],1)
        self.assertEqual(args["done_when"],self.option["done_when"])

    def test_switch_needs_verified_checks_in_both_languages(self):
        for goal in ("Turn on Grid", "Zet Grid aan"):
            check = {"control":"Grid", "state":"checked"}
            packet = dict(self.packet,choices=[{"goal":goal,"done_when":check}])
            self.assertEqual(voice["choose"](packet,goal)[1]["done_when"],check)
            with self.assertRaises(ValueError):
                voice["choose"](dict(packet,choices=[{"goal":goal,"done_when":{"state":"checked"}}]), goal)

    def test_bounded_scroll_goals_in_both_languages(self):
        options=[dict(self.option,goal=t) for t in ("Scroll down half a page", "Scroll een halve pagina omhoog")]
        packet = dict(self.packet, choices=options)
        for i,item in enumerate(options,1):
            self.assertEqual(voice["choose"](packet,item["goal"])[0],i)
        self.assertIsNone(voice["choose"](packet,"Scroll"))

    def test_ambiguous_and_negated_utterances_do_not_dispatch(self):
        for packet in (dict(self.packet,window_id=0),dict(self.packet,window_id=False),
                       dict(self.packet,choices=[self.option,dict(self.option,goal="Klik op details!")]),
                       dict(self.packet,choices=[dict(self.option,done_when={})]),
                       dict(self.packet,choices=[dict(self.option,steps=[])]),
                       dict(self.packet,choices=[dict(self.option,goal="Stop")]),
                       dict(self.packet,choices=[dict(self.option,goal="Klik op Betaal")])):
            with self.assertRaises(ValueError):
                voice["choose"](packet,"Klik op Details")
        for bad in ("Klik op Details en stuur nu", "Klik niet op Details", "Klik\nop Details", "Klik op Details; install"):
            with self.assertRaises(ValueError):
                voice["choose"](self.packet,bad)
        self.assertIsNone(voice["choose"](self.packet,"Klik op Detail"))

    def test_no_audio_recording_or_guess_when_input_is_bad(self):
        with tempfile.TemporaryDirectory() as root:
            path=Path(root)/"mute.wav"
            with wave.open(str(path),"wb") as wav:
                wav.setparams((1,2,16000,0,"NONE","not compressed"))
                wav.writeframes(bytes(10000))
            link=path.with_name("link.wav")
            link.symlink_to(path)
            for source in (path,link):
                with self.assertRaises(ValueError):
                    voice["transcribe"](source,"en")

    def test_delivery_is_reported_independently_from_invoking_the_driver(self):
        def answer(status,delivery):
            sent=status=="verified"
            receipt=dict(v=1,tool="handoff",status=status,terminal=status!="unverified",delivered=sent,
                steps=dict(total=int(sent),completed=int(sent),verified=int(sent)),
                check="verified" if status!="unverified" else "weak_evidence",
                next="none" if status!="unverified" else "decide",summary="Practice")
            return subprocess.CompletedProcess([],0,json.dumps({"isError":False,
                "_meta":{"godspeed/receipt":receipt,"godspeed/delivery_state":delivery}}).encode())
        for status,delivery,expected in [("verified","verified",("verified",True)),
                                         ("already_satisfied","not_sent",("already_satisfied",False)),
                                         ("unverified","not_sent",("unverified",False)),
                                         ("unverified","outcome_unknown",("inspect_before_retry",None))]:
            with patch("subprocess.run",return_value=answer(status,delivery)):
                self.assertEqual(voice["run"]({}),expected)
        with patch("subprocess.run",side_effect=FileNotFoundError):
            self.assertEqual(voice["run"]({}),("unavailable",False))

    def test_export_reuses_safe_paths_preserves_curves_and_never_overwrites(self):
        drawing=runpy.run_path(str(SCRIPT.with_name("godspeed-draw.py")))
        for name in drawing["surface"].SHAPES:
            data,n=drawing["render"]({"shape":name})
            nodes=ElementTree.fromstring(data).findall(".//{http://www.w3.org/2000/svg}path")
            self.assertEqual(n,len(nodes))
            self.assertTrue(all(set(el.attrib)=={"id","d"} for el in nodes))
        data,n=drawing["render"]({"path":"M0 0 C12 30 19 25 50 50 M7 7 L33 22"})
        self.assertEqual(n,2)
        self.assertIn(b"C 12 30 19 25 50 50",data)
        with self.assertRaises(ValueError):drawing["render"]({"path":'M1 1 L2 2"><script/>'})
        with self.assertRaises(ValueError):drawing["render"]({"shape":"star"},color="url(other)")
        with tempfile.TemporaryDirectory() as tmp:
            p=Path(tmp)/"practice.svg"
            drawing["write"](p,data)
            with self.assertRaises(FileExistsError):drawing["write"](p,b"other")
            self.assertEqual(p.read_bytes(),data)

    def test_text_entry_does_not_execute_by_default(self):
        for phrase,code,status in (("Klik op details",0,"matched"),("Stop nu",2,"cancelled"),
                                   ("Klik op een andere knop",2,"no_match_or_invalid_input")):
            child = subprocess.run([sys.executable,"-IB",str(SCRIPT)],capture_output=True,text=True,
                                   input=json.dumps(dict(self.packet,heard=phrase)))
            self.assertEqual(child.returncode,code)
            response = json.loads(child.stdout)
            self.assertEqual(response["status"],status)
            self.assertFalse(response["dispatched"])
            self.assertNotIn("Details",child.stdout)
            self.assertNotIn("Details",child.stderr)


if __name__=="__main__":
    unittest.main()
