#!/usr/bin/env python3
"""Verify local plan routing and receipt handling without opening apps."""

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


RUNNER = Path(__file__).resolve().parents[1] / "godspeed-run-plan.py"
SPEC = importlib.util.spec_from_file_location("saved_plan", RUNNER)
runner = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runner)

STUB = """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args = json.loads(Path(sys.argv[-1]).read_text())
assert os.environ['OPEN_COMPUTER_USE_MODEL_HELPERS'] == '0'

def native(job):
    assert job['strict_background'] is True and job['pin_window'] is True
    check = job['done_when'][0]['text']
    return {'godspeed/delivery_state': 'verified' if check == 'verified' else 'acknowledged',
            'godspeed/safe_retry': 'do_not_retry',
            'godspeed/batch': {'completion': check, 'observation':'omitted', 'total_steps':1, 'not_run':0,
                               'step_summary': {'completed':1, 'verified':0}}}

if 'parallel_batches' in sys.argv:
    jobs = [{'app': job['app'], 'is_error': False,
             'delivery_state': native(job)['godspeed/delivery_state'], 'metadata': native(job)}
            for job in args['jobs']]
    print(json.dumps({'isError': False, 'structuredContent': {'jobs': jobs},
                      '_meta': {'godspeed/delivery_state':'verified'}}))
elif 'call' in sys.argv:
    print(json.dumps({'isError': False, '_meta': native(args)}))
else:
    print(json.dumps({'isError': False, '_meta': {'godspeed/delivery_state':'acknowledged'},
                       'structuredContent': {'planned_steps':3, 'completed_steps':3,
        'status': 'completed', 'passed_checks': [2], 'cleanup_confirmed': True,
    }}))
"""


def native_receipt():
    return {"isError": False, "_meta": {"godspeed/delivery_state": "verified",
            "godspeed/batch": {"completion": "verified", "observation": "returned", "total_steps": 2, "not_run": 0,
                               "steps": [{"n": 1, "status": "ok", "delivery_state": "acknowledged"},
                                         {"n": 2, "status": "ok", "delivery_state": "verified"}]}}}


def browser_receipt():
    return {"isError": False, "_meta": {"godspeed/delivery_state": "acknowledged"},
            "structuredContent": {"status": "completed", "cleanup_confirmed": True,
                                  "planned_steps": 3, "completed_steps": 3, "passed_checks": [2]}}


class RunPlanTests(unittest.TestCase):
    def run_plan(self, plan):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            driver = root / "driver"
            driver.write_text(STUB)
            driver.chmod(0o700)
            args = root / "plan.json"
            args.write_text(json.dumps(plan))
            process = subprocess.run(
                [sys.executable, RUNNER, str(args), "--native-driver", str(driver), "--ardia-adapter", str(driver)],
                capture_output=True, text=True, timeout=5,
            )
        return process

    def _invoke_without_driver(self, raw, receipt, exit_code=0):
        from contextlib import redirect_stdout
        from io import StringIO
        from unittest.mock import patch
        output = StringIO()
        with patch.object(sys, "argv", ["runner", "plan.json"]), patch.object(Path, "read_text", return_value=raw), \
                patch.object(runner, "execute", return_value=(exit_code, receipt, "")) as execute, redirect_stdout(output):
            code = runner.main()
        return code, json.loads(output.getvalue()), execute.call_count

    def test_ambiguous_saved_targets_refused_before_execution(self):
        for fields in ['"app":"First","app":"Other"', '"app":"First","timeout":NaN',
                       '"app":"First","timeout":1e999', '"app":"First","timeout":Infinity']:
            raw = '{"native":{' + fields + ',"steps":[{"click":"Save"}],"done_when":{"text":"Saved"}}}'
            code, result, calls = self._invoke_without_driver(raw, "{}")
            self.assertEqual((code,result["status"],calls),(2,"not_sent",0))
        job = {"app":"Fixture","steps":[{"click":"Save"}],"done_when":{"text":"Saved"}}
        raw = json.dumps({"native":{"jobs":[job,dict(job,app=" fixture ")]}})
        code, result, calls = self._invoke_without_driver(raw, "{}")
        self.assertEqual((code,result["status"],calls),(2,"not_sent",0))

    def test_ambiguous_driver_receipt_is_unknown_without_replay(self):
        raw = '{"ardia":{"steps":[{"action":"open"},{"action":"wait_for","text":"Saved"},{"action":"close_tab"}]}}'
        valid = json.dumps(browser_receipt())
        for reply in [valid.replace('"isError": false','"isError": true,"isError": false'),
                      valid.replace('"completed_steps": 3','"completed_steps": 0,"completed_steps": 3')]:
            code, result, calls = self._invoke_without_driver(raw, reply)
            self.assertEqual((code,result["status"],calls),(1,"outcome_unknown",1))
        code, result, calls = self._invoke_without_driver(raw,valid)
        self.assertEqual((code,result["status"],calls),(0,"verified",1))

    def test_saved_shorthand_checks_all_native_argument_scopes(self):
        base = {"app":"First","steps":[{"click":"Save"}],"done_when":{"text":"Saved"}}
        for tool in ("hover","gesture","scroll_into_view","select_text","secondary_action",
                     "perform_secondary_action","query","find","search","get_app_state","state",
                     "look","observe","read","open","save_as","clipboard","teach","handoff",
                     "local_decision","list_apps","apps"):
            for conflict in ({"appName":"Other"},{"ref":"stale"},{"web":True}):
                with self.subTest(tool=tool,conflict=conflict):
                    step = {" "+tool.upper()+" ":dict(conflict,label="Title")}
                    job = dict(base,app="Second",steps=[step])
                    code,report,calls = self._invoke_without_driver(json.dumps({"native":{"jobs":[base,job]}}),"{}")
                    self.assertEqual((code,report["status"],calls),(2,"not_sent",0))
        steps = [{"hover":{"label":"Title"}},{"select_text":{"label":"Body","text":"Draft"}},
                 {"query":{"text":"Save"}},{"form":{"fields":{"hover":"A","open":"B"}}}]
        self.assertEqual(runner.prepare({"native":dict(base,steps=steps)},"unused","unused")[2]["steps"],steps)

    def test_saved_native_group_refuses_browser_routes_before_any_dispatch(self):
        base = {"app":"First","steps":[{"click":"Save"}],"done_when":{"text":"Saved"}}
        for step in ({"tool":"browser","action":"click","label":"Apply"},
                     {"tool":"click","args":{"web":True,"label":"Apply"}},
                     {"tap":{"browser":" TRUE ","label":"Apply"}},
                     {"action":"click","arguments":{"url":"https://example.test"}},
                     {"tool":"wait_for","text":"Done"},{"wait_for":{"url_contains":"done"}},
                     {"tool":"close_tab"},{"tool":"click","tab_id":3,"label":"Apply"},
                     {"browser":{"action":"read"}},{"tool":"click","web":1,"label":"Apply"}):
            with self.subTest(step=step):
                job = dict(base,app="Second",steps=[step])
                code,report,calls = self._invoke_without_driver(json.dumps({"native":{"jobs":[base,job]}}),"{}")
                self.assertEqual((code,report["status"],calls),(2,"not_sent",0))
        steps = [{"tool":"wait_for","label":"Apply","condition":"enabled"},
                 {"tool":"click","web":False,"label":"Apply"},
                 {"form":{"fields":{"browser":"true","web":"yes","tab_id":"3"}}}]
        self.assertEqual(runner.prepare({"native":dict(base,steps=steps)},"unused","unused")[2]["steps"],steps)

    def test_pinned_saved_jobs_reject_conflicting_targets_before_dispatch(self):
        base = {"app":"Fixture","steps":[{"click":"Save"}],"done_when":{"text":"Saved"}}
        for change in [{"window_id":13},{"windowId":13},{"pin_window":False},{"foreground":True},
                       {"steps":[{"tool":"click","label":"Save","app":"Other"}]},
                       {"steps":[{"tool":"click","args":{"label":"Save","window_id":13}}]},
                       {"steps":[{"tool":"click","app":"Fixture","arguments":{"app":"Other","label":"Save"}}]},
                       {"steps":[{"tool":"click","label":"Save","element_index":12}]},
                       {"steps":[{"tool":"set_value","label":"Title","ref":"stale","value":"Test"}]}]:
            with self.subTest(change=change):
                plan = {"native":{"jobs":[dict(base,app="First"),dict(base,**change)]}}
                code, result, calls = self._invoke_without_driver(json.dumps(plan),"{}")
                self.assertEqual((code,result["status"],calls),(2,"not_sent",0))
        job = dict(base,steps=[{"tool":"form","args":{"fields":{"app":"Text","window_id":"Text"}}}])
        args = runner.prepare({"native":job},"unused","unused")[2]
        self.assertEqual(args["steps"],job["steps"])
        self.assertTrue(args["pin_window"])

    def test_saved_app_aliases_cannot_redirect_a_group_member(self):
        aliases = ("application","app_name","appName","application_name","bundle_id","bundleId","target_app","program")
        base = {"app":"Fixture","steps":[{"click":"Save"}],"done_when":{"text":"Saved"}}
        for alias in aliases:
            target = {alias:"Other"}
            for change in (target, {"steps":[{"tool":"click","label":"Save",**target}]},
                           {"steps":[{"tool":"click","args":{"label":"Save",**target}}]},
                           {"steps":[{"click":{"label":"Save",**target}}]}):
                with self.subTest(alias=alias,change=change):
                    plan = {"native":{"jobs":[dict(base,app="First"),dict(base,**change)]}}
                    code, report, calls = self._invoke_without_driver(json.dumps(plan),"{}")
                    self.assertEqual((code,report["status"],calls),(2,"not_sent",0))
        job = dict(base,steps=[{"fill_form":{"appName":"Fixture","fields":dict.fromkeys(aliases,"Other")}}])
        self.assertEqual(runner.prepare({"native":job},"unused","unused")[2]["steps"],job["steps"])

    def test_saved_drag_requires_stable_endpoints_before_group_dispatch(self):
        base = {"app":"First","steps":[{"click":"Save"}],"done_when":{"text":"Saved"}}
        labels = {"from_label":"Draft","to_label":"Archive"}
        for point in ({"from_index":2},{"to_index":3},{"from_x":1,"from_y":2},{"to_x":3,"to_y":4},
                      {"x1":1,"y1":2,"x2":3,"y2":4},{"start_x":1,"start_y":2,"end_x":3,"end_y":4},
                      {"from":[1,2]},{"start":{"x":1,"y":2}},{"end":"3,4"},{"to":"3 4"}):
            args = dict(labels,**point)
            for step in ({"tool":"drag",**args},{"tool":"drag","args":args},{" Drag ":args}):
                with self.subTest(step=step):
                    job = dict(base,app="Second",steps=[step])
                    code,report,calls = self._invoke_without_driver(json.dumps({"native":{"jobs":[base,job]}}),"{}")
                    self.assertEqual((code,report["status"],calls),(2,"not_sent",0))
        steps = [{"drag":labels},{"tool":"set_value","label":"Title","to":"3 4"},
                 {"form":{"fields":{"from_index":"2","end":"3,4"}}}]
        self.assertEqual(runner.prepare({"native":dict(base,steps=steps)},"unused","unused")[2]["steps"],steps)

    def test_shorthand_targets_cannot_bypass_saved_window_binding(self):
        for step in [{"click":{"label":"Save","app":"Other"}},
                     {" Tap ":{"label":"Save","window_id":10}},
                     {"set_value":{"label":"Title","value":"Draft","ref":"old"}},
                     {"wait_for":{"label":"Ready","element_index":7}},
                     {"fill_form":{"fields":{"Title":"Draft"},"app":"Other"}},
                     {"scroll":{"label":"Panel","pos_x":50}},
                     {"click":{"target":4}}, {"click":{"id":12}},
                     {"click":{"label":"Save","foreground":True}},
                     {"tool":"click","args":{"label":"Save"},"arguments":{"label":"Discard"}}]:
            with self.subTest(step=step):
                job = {"app":"Fixture","steps":[step],"done_when":{"text":"Saved"}}
                code, result, calls = self._invoke_without_driver(json.dumps({"native":job}),"{}")
                self.assertEqual((code,result["status"],calls),(2,"not_sent",0))

    def test_shorthand_form_data_is_never_treated_as_routing(self):
        fields = {"app":"Other","window_id":"10","click":"Value","target":4,"foreground":True}
        job = {"app":"Fixture","steps":[{"fill_form":{"fields":fields,"submit":"Save"}},
                                        {"click":{"label":"Done","app":"Fixture"}}],
               "done_when":{"text":"Saved"}}
        prepared = runner.prepare({"native":job},"unused","unused")[2]
        self.assertEqual(prepared["steps"],job["steps"])
        self.assertEqual(runner.native_step_count(prepared),7)

    def test_conflicting_saved_arguments_are_refused_before_any_job(self):
        for step in [{"click":"Apply","label":"Remove"},
                     {"click":"Apply","tap":"Remove"},
                     {"click":{"label":"Apply"},"args":{"label":"Remove"}},
                     {"tool":"click","label":"Apply","arguments":{"target":"Remove"}},
                     {"tool":"set_value","label":"Week","value":True,"args":{"value":1}},
                     {"set_value":{"label":"Name","value":"First"},"value":"Second"},
                     {"form":{"fields":{"A":True}},"args":{"fields":{"A":1}}}]:
            with self.subTest(step=step):
                job = {"app":"Fixture","steps":[step],"done_when":{"text":"Saved"}}
                code, result, calls = self._invoke_without_driver(json.dumps({"native":job}),"{}")
                self.assertEqual((code,result["status"],calls),(2,"not_sent",0))

    def test_saved_id_cannot_be_normalized_to_a_stale_control_number(self):
        for token in ("#12"," ##12 ","+12","12.0","1e2","12px","0xC","-0"):
            with self.subTest(token=token):
                job = {"app":"Fixture","steps":[{"click":{"id":token}}],"done_when":{"text":"Saved"}}
                with self.assertRaisesRegex(ValueError,"named controls"):
                    runner.prepare({"native":job},"unused","unused")
                job["steps"] = [{"click":{"label":token}}]
                self.assertEqual(runner.prepare({"native":job},"unused","unused")[2]["steps"],job["steps"])

    def test_type_shorthand_preserves_literal_text_and_known_selectors(self):
        from unittest.mock import patch
        with patch.object(sys, "path", [str(runner.ROOT), *sys.path]):
            from integrations.ardia import godspeed_workflow as workflow
        def saved(step):
            job = {"app":"Fixture","steps":[step],"done_when":{"text":"Saved"}}
            return runner.prepare({"native":job},"unused","unused")[2]["steps"][0]
        for step in ({"type":"Draft","text":"Other"},{"type":"001","args":{"body":"1"}},
                     {"type":"Draft","click":"Apply"}):
            for validate in (saved,workflow._native_command):
                with self.subTest(step=step,route=validate.__name__):
                    with self.assertRaises(ValueError):
                        validate(step)
        for literal in ("Draft","001","  keep spaces  "):
            step = {"type":literal}
            self.assertEqual(saved(step),step)
            name,args = workflow._native_command(step)
            self.assertEqual((name,args["text"]),("type",literal))
        for tool in ("click","query","hover","press_key","scroll_into_view","type_text"):
            step = {"type":tool,"text":"Draft"}
            self.assertEqual(workflow._native_command(step)[0],tool)
            self.assertEqual(saved(step),step)

    def test_native_menu_paths_cannot_redirect_a_saved_or_mixed_command(self):
        from unittest.mock import patch
        with patch.object(sys, "path", [str(runner.ROOT), *sys.path]):
            from integrations.ardia import godspeed_workflow as workflow
        def saved(step):
            job = {"app":"Fixture","steps":[step],"done_when":{"text":"Saved"}}
            return runner.prepare({"native":job},"unused","unused")[2]["steps"][0]
        for alias in ("menu","item","label","labels","menu_path","menuPath","menu_item","menu_title","title"):
            for step in ({"tool":"press_menu","path":"File > Save","args":{alias:"File > Close"}},
                         {"click_menu":"File > Save","args":{alias:"File > Close"}}):
                for validate in (saved,workflow._native_command):
                    with self.subTest(alias=alias,step=step,route=validate.__name__):
                        with self.assertRaises(ValueError):
                            validate(step)
        for step in ({"tool":"press_menu","menu":"File","item":"Save"},
                     {"menu":{"menu":"File","submenu":"Export","command":"PDF"}},
                     {"select_menu":"File > Save","title":"File > Save"},
                     {"form":{"fields":{"menu":"A","item":"B"}}}):
            self.assertEqual(saved(step),step)
            workflow._native_command(step)

    def test_native_shortcuts_cannot_disagree_across_arguments(self):
        from unittest.mock import patch
        with patch.object(sys, "path", [str(runner.ROOT), *sys.path]):
            from integrations.ardia import godspeed_workflow as workflow
        def saved(step):
            job = {"app":"Fixture","steps":[step],"done_when":{"text":"Saved"}}
            return runner.prepare({"native":job},"unused","unused")[2]["steps"][0]
        for alias in ("keys","shortcut","combo","hotkey","combination","keystroke","press","keypress",
                      "key_combo","key_combination"):
            for step in ({"tool":"press_key","key":"cmd+s","args":{alias:"cmd+w"}},
                         {"key_press":"cmd+s","arguments":{alias:"cmd+w"}}):
                for validate in (saved,workflow._native_command):
                    with self.subTest(alias=alias,step=step,route=validate.__name__):
                        with self.assertRaises(ValueError):
                            validate(step)
        for name in ("press_key","key","press","keypress","hotkey","shortcut","key_press","send_key"):
            step = {name:{"key":"cmd+s","combo":"cmd+s"}}
            self.assertEqual(saved(step),step)
            self.assertEqual(workflow._native_command(step)[1]["key"],"cmd+s")
            self.assertEqual(workflow._native_command({name:"cmd+s"})[1]["key"],"cmd+s")
        form = {"form":{"fields":{"key":"A","combo":"B"}}}
        self.assertEqual(saved(form),form)

    def test_native_typing_aliases_preserve_one_literal_payload(self):
        from unittest.mock import patch
        with patch.object(sys, "path", [str(runner.ROOT), *sys.path]):
            from integrations.ardia import godspeed_workflow as workflow
        def saved(step):
            job = {"app":"Fixture","steps":[step],"done_when":{"text":"Saved"}}
            return runner.prepare({"native":job},"unused","unused")[2]["steps"][0]
        for alias in ("content","value","input","string","message","body"):
            for step in ({"tool":"type_text","text":"001","args":{alias:1}},
                         {"write":"Draft","args":{alias:"Other"}},
                         {"input":{"text":"Draft",alias:"Other"}}):
                for validate in (saved,workflow._native_command):
                    with self.subTest(alias=alias,step=step,route=validate.__name__):
                        with self.assertRaises(ValueError):
                            validate(step)
        for step in ({"input":{"text":"001"}},{"write":"001","body":"001"},
                     {"tool":"type","text":"001","input":"001"},{"enter_text":"001"}):
            self.assertEqual(saved(step),step)
            self.assertEqual(workflow._native_command(step)[1]["text"],"001")

    def test_native_value_aliases_cannot_replace_the_requested_edit(self):
        from unittest.mock import patch
        with patch.object(sys, "path", [str(runner.ROOT), *sys.path]):
            from integrations.ardia import godspeed_workflow as workflow
        def saved(step):
            job = {"app":"Fixture","steps":[step],"done_when":{"text":"Saved"}}
            return runner.prepare({"native":job},"unused","unused")[2]["steps"][0]
        for alias in ("text","content","new_value","newValue","to"):
            for step in ({"tool":"set_value","label":"Title","value":"","args":{alias:"private marker"}},
                         {"set":{"label":"Title",alias:True},"value":1},
                         {"fill":"Title","value":"001",alias:"1"}):
                for validate in (saved,workflow._native_command):
                    with self.subTest(alias=alias,route=validate.__name__,step=step):
                        with self.assertRaises(ValueError) as error:
                            validate(step)
                        self.assertNotIn("private marker",str(error.exception))
            for value in ("","001",False):
                step = {"set_value":"Title","value":value,alias:value}
                self.assertEqual(saved(step),step)
                self.assertEqual(workflow._native_command(step)[1][alias],value)
        form = {"fill":{"fields":{"value":"A","text":"B","to":"C"}}}
        self.assertEqual(saved(form)["form"],form["fill"])
        workflow._native_command(form)

    def test_click_button_alias_agrees_across_saved_and_mixed_workflows(self):
        from unittest.mock import patch
        with patch.object(sys, "path", [str(runner.ROOT), *sys.path]):
            from integrations.ardia import godspeed_workflow as workflow
        for step, valid in [
            ({"click":"Save","button":"Delete"},False),
            ({"tool":"tap","args":{"button":"Delete"},"target":"Save"},False),
            ({"doubleclick":{"button":"Delete","text":"Save"}},False),
            ({"tool":"click","button":"right","mouse_button":"left"},False),
            ({"click":"Save","button":"Save"},True),
            ({"click":"Save","button":" RIGHT ","mouse_button":"right"},True),
            ({"click":"Save","button":"middle"},True),
            ({"click":"Save","button":"left"},True),
            ({"tool":"set_value","label":"Title","button":"Other"},True)]:
            job = {"app":"Fixture","steps":[step],"done_when":{"text":"Saved"}}
            for validate in (lambda:runner.prepare({"native":job},"unused","unused"),
                             lambda:workflow._native_command(step)):
                with self.subTest(step=step,route=validate.__code__.co_firstlineno):
                    if valid:
                        validate()
                    else:
                        with self.assertRaises(ValueError):
                            validate()

    def test_saved_click_aliases_cannot_choose_between_conflicting_controls(self):
        base = {"app":"First","steps":[{"click":"Save"}],"done_when":{"text":"Saved"}}
        for tool in ("click","tap","left_click","press_button","double_click","doubleclick","right_click","rightclick"):
            for step in ({"tool":tool,"label":"Apply","args":{"text":"Remove"}},
                         {tool:"Apply","id":"Remove"},
                         {tool:{"text":"Apply","target":"Remove"},"fields":{}}):
                with self.subTest(step=step):
                    job = dict(base,app="Second",steps=[step])
                    code,report,calls = self._invoke_without_driver(json.dumps({"native":{"jobs":[base,job]}}),"{}")
                    self.assertEqual((code,report["status"],calls),(2,"not_sent",0))
        steps = [{"click":"Apply","text":"Apply","id":"Apply"},
                 {"tool":"set_value","label":"Title","text":"Draft"},
                 {"form":{"fields":{"text":"Apply","id":"Remove"}}}]
        self.assertEqual(runner.prepare({"native":dict(base,steps=steps)},"unused","unused")[2]["steps"],steps)

    def test_matching_saved_arguments_and_form_payloads_are_preserved(self):
        steps = [{"click":"Apply","label":"Apply"},
                 {"tool":"set_value","label":"Title","value":"A","args":{"value":"A"}},
                 {"form":{"fields":{"target":"Data","label":"Other","click":"Choice"}}}]
        job = {"app":"Fixture","steps":steps,"done_when":{"text":"Saved"}}
        self.assertEqual(runner.prepare({"native":job},"unused","unused")[2]["steps"],steps)

    def test_saved_execution_never_combines_fresh_steps_and_checkpoint_modes(self):
        base = {"app":"Fixture","steps":[{"click":"Save"}],"done_when":{"text":"Saved"}}
        for key in ("inspect_plan","inspect_resume","resume","resume_plan"):
            with self.subTest(key=key):
                job = dict(base,**{key:"private marker"})
                plan = {"native":{"jobs":[dict(base,app="Other"),job]}}
                code,result,calls = self._invoke_without_driver(json.dumps(plan),"{}")
                self.assertEqual((code,result["status"],calls),(2,"not_sent",0))
                self.assertNotIn("private marker",json.dumps(result))

    def test_inspection_metadata_cannot_verify_execution(self):
        for marker in ({"executed":False}, {}, None):
            with self.subTest(marker=marker):
                native = native_receipt()
                native["_meta"]["godspeed/plan"] = marker
                self.assertFalse(runner.verified("native",native,None))
                web = browser_receipt()
                web["_meta"]["godspeed/plan"] = marker
                self.assertFalse(runner.verified("ardia",web,2))
                jobs = [{"app":app,"metadata":native_receipt()["_meta"],"is_error":False,
                         "delivery_state":"verified"} for app in ("A","B")]
                pair = {"isError":False,"_meta":{"godspeed/delivery_state":"verified"},
                        "structuredContent":{"jobs":jobs}}
                jobs[1]["metadata"] = native["_meta"]
                self.assertFalse(runner.verified("native_parallel",pair,["A","B"]))

    def test_invalid_driver_output_is_private_and_requires_reconciliation(self):
        from contextlib import redirect_stdout
        from io import StringIO
        from unittest.mock import patch
        plan = {"native":{"app":"Fixture","steps":[{"click":"Save"}],"done_when":{"text":"Saved"}}}
        marker = "private document contents"
        for raw in ["broken",json.dumps(marker),json.dumps({"debug":marker}),
                    json.dumps({"isError":"false","content":marker}),None]:
            with self.subTest(raw=raw):
                output = StringIO()
                with patch.object(sys,"argv",["runner","job.json"]), patch.object(Path,"read_text",return_value=json.dumps(plan)), \
                        patch.object(runner,"execute",return_value=(7,raw,marker)) as driver, redirect_stdout(output):
                    if raw is None:
                        driver.side_effect = OSError(marker)
                    self.assertEqual(runner.main(),1)
                result = json.loads(output.getvalue())
                self.assertNotIn(marker,output.getvalue())
                self.assertEqual(result["status"],"outcome_unknown")
                self.assertEqual(result["safe_retry"],"reconcile_first")
                self.assertFalse(result["verified"])
                if raw is not None:
                    self.assertEqual(result["driver_exit_code"],7)
                driver.assert_called_once()

    def test_driver_start_failure_is_distinct_from_lost_response(self):
        from contextlib import redirect_stdout
        from io import StringIO
        from unittest.mock import MagicMock, patch
        raw = '{"native":{"app":"Fixture","steps":[{"click":"Save"}],"done_when":{"text":"Saved"}}}'
        for phase in ("prepare","missing","denied","running"):
            with self.subTest(phase=phase):
                output = StringIO()
                child = MagicMock()
                child.__enter__.return_value = child
                child.communicate.side_effect = OSError("private marker")
                with patch.object(sys,"argv",["runner","job.json"]), patch.object(Path,"read_text",return_value=raw), \
                        patch.object(Path,"write_text") as write, patch.object(runner.signal,"signal"), \
                        patch.object(runner.subprocess,"Popen",return_value=child) as launch, redirect_stdout(output):
                    if phase == "prepare":
                        write.side_effect = OSError("private marker")
                    if phase == "missing":
                        launch.side_effect = FileNotFoundError("private marker")
                    if phase == "denied":
                        launch.side_effect = PermissionError("private marker")
                    code = runner.main()
                result = json.loads(output.getvalue())
                self.assertNotIn("private marker",output.getvalue())
                self.assertEqual(launch.call_count,int(phase != "prepare"))
                self.assertEqual(child.communicate.call_count,int(phase == "running"))
                if phase == "running":
                    self.assertEqual((code,result["status"],result["safe_retry"]),(1,"outcome_unknown","reconcile_first"))
                else:
                    self.assertEqual((code,result["status"],result["safe_retry"]),(2,"not_sent","after_correction"))

    def test_browser_refusal_agrees_across_replay_workflow_and_saved_runner(self):
        from unittest.mock import patch
        with patch.object(sys, "path", [str(runner.ROOT), *sys.path]):
            from integrations.ardia import godspeed_ardia as adapter, godspeed_workflow as workflow
        args = {"extended":True,"steps":[{"action":"open"},{"action":"click","label":"Apply"},
                                         {"action":"wait_for","text":"Saved"}]}
        for change in ({},{"unchecked_write_steps":[2]},{"unchecked_write_steps":False},
                       {"not_started_steps":0},{"failed_check":1},{"cleanup_confirmed":False}):
            with self.subTest(change=change):
                progress = {"status":"not_sent","planned_steps":3,"completed_steps":0,
                            "passed_checks":[],"cleanup_confirmed":True,**change}
                packet = {"isError":True,"content":[{"type":"text","text":"refused"}],
                          "_meta":{"godspeed/delivery_state":"not_sent","godspeed/safe_retry":"after_correction"},
                          "structuredContent":progress}
                replay = adapter._replay_result(json.dumps(packet),1,args["steps"])
                bound = workflow._bound_browser_reply(args,packet)
                expected = "reconcile_first" if change else "after_correction"
                self.assertEqual(replay["_meta"]["godspeed/safe_retry"],expected)
                self.assertEqual(bound["_meta"]["godspeed/safe_retry"],expected)
                self.assertEqual(runner.confirmed_browser_refusal(packet,args),not change)

    def test_browser_refusal_requires_consistent_zero_input_evidence(self):
        raw = '{"ardia":{"steps":[{"action":"open"},{"action":"wait_for","text":"Saved"}]}}'
        progress = {"status":"not_sent","planned_steps":2,"completed_steps":0,
                    "passed_checks":[],"cleanup_confirmed":True}
        meta = {"godspeed/delivery_state":"not_sent","godspeed/safe_retry":"after_correction"}
        for change in [{},{"completed_steps":1},{"completed_steps":False},{"passed_checks":[1]},
                       {"planned_steps":3},{"failed_step":1},{"cleanup_confirmed":False},{"status":"interrupted"}]:
            with self.subTest(change=change):
                receipt = {"isError":True,"_meta":meta,"structuredContent":dict(progress,**change)}
                code, report, calls = self._invoke_without_driver(raw,json.dumps(receipt),1)
                self.assertEqual((code,calls),(1,1))
                self.assertFalse(report["verified"])
                self.assertEqual(report["safe_retry"],"reconcile_first" if change else "after_correction")
                if "planned_steps" in change:
                    self.assertEqual(report["status"],"outcome_unknown")
                    self.assertNotIn("receipt",report)
                else:
                    self.assertEqual(report["status"],"unconfirmed" if change else "not_sent")

    def test_driver_refusal_never_overrides_an_uncertain_envelope(self):
        raw = '{"ardia":{"steps":[{"action":"open"},{"action":"wait_for","text":"Saved"}]}}'
        receipt = {"isError":True,"_meta":{"godspeed/delivery_state":"outcome_unknown"},
                   "structuredContent":{"status":"not_sent","planned_steps":2,"completed_steps":0,
                                        "passed_checks":[],"cleanup_confirmed":True}}
        code, report, calls = self._invoke_without_driver(raw,json.dumps(receipt),1)
        self.assertEqual((code,calls),(1,1))
        self.assertEqual(report["safe_retry"],"reconcile_first")

    def test_partial_group_identifies_verified_sibling_without_replaying(self):
        plans = [{"app":app,"steps":[{"click":"A"},{"click":"B"}],"done_when":{"text":"Saved"}}
                 for app in ("First","Second")]
        raw = json.dumps({"native":{"jobs":plans}})
        jobs = [{"app":p["app"],"metadata":native_receipt()["_meta"],"is_error":False,
                 "delivery_state":"verified"} for p in plans]
        jobs[1].update(is_error=True,delivery_state="outcome_unknown")
        jobs[1]["metadata"]["godspeed/delivery_state"] = "outcome_unknown"
        batch = jobs[1]["metadata"]["godspeed/batch"]
        batch.update(completion="skipped",stop="step_failure",recovery={"step":2,"action":"inspect_before_retry"})
        receipt = {"isError":True,"structuredContent":{"jobs":jobs},
                   "_meta":{"godspeed/delivery_state":"outcome_unknown"}}
        for step in (2, True, 3):
            batch["recovery"]["step"] = step
            code, result, calls = self._invoke_without_driver(raw,json.dumps(receipt),1)
            self.assertEqual((code,calls),(1,1))
            self.assertFalse(result["verified"])
            self.assertEqual(result["safe_retry"],"reconcile_first")
            guidance = result["job_recovery"]
            self.assertEqual(guidance[0],{"job":1,"verified":True,"safe_retry":"do_not_retry"})
            self.assertEqual(guidance[1]["safe_retry"],"reconcile_first")
            self.assertEqual(guidance[1].get("inspect_step"),2 if step == 2 else None)
        for invalid in [jobs[::-1],jobs[:1],[jobs[0],jobs[0]]]:
            receipt["structuredContent"]["jobs"] = invalid
            _, result, _ = self._invoke_without_driver(raw,json.dumps(receipt),1)
            self.assertNotIn("job_recovery", result)

    def test_late_group_recovery_never_promotes_or_replays_the_interrupted_run(self):
        from contextlib import redirect_stdout
        from io import StringIO
        from unittest.mock import patch
        plans = [{"app":app,"steps":[{"click":"A"},{"click":"B"}],"done_when":{"text":"Saved"}}
                 for app in ("First","Second")]
        raw = json.dumps({"native":{"jobs":plans}})
        jobs = [{"app":p["app"],"metadata":native_receipt()["_meta"],"is_error":False,
                 "delivery_state":"verified"} for p in plans]
        jobs[1].update(is_error=True,delivery_state="outcome_unknown")
        jobs[1]["metadata"]["godspeed/batch"].update(completion="skipped",stop="cancelled",
            recovery={"step":2,"action":"inspect_before_retry"})
        for reason, rows in [("cancelled",jobs),("timeout",jobs),("timeout",jobs[::-1]),("cancelled",jobs[:1])]:
            with self.subTest(reason=reason, ordered=rows==jobs):
                late = {"isError":True,"structuredContent":{"jobs":rows}}
                stopped = runner.PlanStopped(reason,1,json.dumps(late))
                output = StringIO()
                with patch.object(sys,"argv",["runner","job.json"]), patch.object(Path,"read_text",return_value=raw), \
                        patch.object(runner,"execute",side_effect=stopped) as launch, redirect_stdout(output):
                    self.assertEqual(runner.main(),1)
                launch.assert_called_once()
                result = json.loads(output.getvalue())
                self.assertEqual(result["status"],"outcome_unknown")
                self.assertFalse(result["verified"])
                self.assertEqual(result["safe_retry"],"reconcile_first")
                if rows == jobs:
                    self.assertEqual(result["late_receipt"],late)
                    self.assertEqual(result["job_recovery"][0]["safe_retry"],"do_not_retry")
                    self.assertEqual(result["job_recovery"][1]["inspect_step"],2)
                else:
                    self.assertNotIn("job_recovery",result)
                    self.assertNotIn("late_receipt",result)

    def test_saved_group_checks_first_uncertain_effect_before_refresh(self):
        plan = {"app":"Fixture","steps":[{"click":"A"},{"click":"B"},{"click":"C"}]}
        for signal in [{"delivery_state":"outcome_unknown"},{"observation":"outcome_unknown"},
                       {"observation":"no_effect_seen"},{"click_verdict":"unknown"},
                       {"click_verdict":"no_effect_seen"},{"status":"failed","failure_code":"timeout"}]:
            for hint in [None,{"step":3,"action":"refresh_then_continue"},
                         {"step":2,"action":"inspect_before_retry"}]:
                with self.subTest(signal=signal,hint=hint):
                    batch = native_receipt()["_meta"]["godspeed/batch"]
                    batch.update(total_steps=3,not_run=1,stop="window_changed",completion="skipped",recovery=hint)
                    batch["steps"][0].update(signal)
                    self.assertEqual(runner._recovery_position(batch,plan),{"inspect_step":1})
                    batch["steps"][0]["n"] = 2
                    self.assertEqual(runner._recovery_position(batch,plan),{})

    def test_untrusted_delivery_never_advances_to_refresh(self):
        plan = {"app":"Fixture","steps":[{"click":"A"},{"click":"B"},{"click":"C"}]}
        batch = native_receipt()["_meta"]["godspeed/batch"]
        batch.update(total_steps=3,not_run=1,stop="time_budget",completion="skipped",
                     recovery={"step":3,"action":"refresh_then_continue"})
        for value in (None,True,"unrecognized",{}):
            batch["steps"][1]["delivery_state"] = value
            self.assertEqual(runner._recovery_position(batch,plan),{})

    def test_all_unresolved_saved_steps_survive_normal_and_late_receipts(self):
        plan = {"app":"Fixture","steps":[{"click":"A"}]*5}
        rows = [{"n":1,"delivery_state":"acknowledged","click_verdict":"no_effect_seen"},
                {"n":2,"delivery_state":"outcome_unknown","observation":"outcome_unknown"},
                {"n":3,"delivery_state":"acknowledged","status":"failed","label":"private marker"},
                {"n":4,"delivery_state":"outcome_unknown"}]
        batch = {"total_steps":5,"not_run":1,"stop":"window_changed","steps":rows}
        meta = {"godspeed/batch":batch,"godspeed/delivery_state":"outcome_unknown"}
        for key in ("receipt","late_receipt"):
            for parallel in (True,False):
                with self.subTest(key=key,parallel=parallel):
                    if parallel:
                        jobs = [{"app":"Fixture","metadata":meta,"is_error":True},
                                {"app":"Other","metadata":{},"is_error":True}]
                        receipt = {"isError":True,"structuredContent":{"jobs":jobs}}
                        arguments = {"jobs":[plan,dict(plan,app="Other")]}
                    else:
                        receipt = {"isError":True,"_meta":meta}
                        arguments = plan
                    report = {"verified":False,key:receipt}
                    runner.attach_recovery(report,"native_parallel" if parallel else "native",arguments)
                    hint = report["job_recovery"][0] if parallel else report["recovery"]
                    self.assertEqual(hint["inspect_step"],2)
                    self.assertEqual(hint["inspect_steps"],[2,4,1,3])
                    self.assertNotIn("private marker",json.dumps(hint))
                    if parallel:
                        self.assertNotIn("inspect_steps",report["job_recovery"][1])

    def test_unknown_delivery_precedes_an_earlier_acknowledgement_without_effect(self):
        plan = {"app":"Fixture","steps":[{"click":"A"},{"click":"B"},{"click":"C"}]}
        batch = native_receipt()["_meta"]["godspeed/batch"]
        batch.update(total_steps=3,not_run=1,stop="window_changed",completion="skipped")
        first, second = batch["steps"]
        first["click_verdict"] = "no_effect_seen"
        second["delivery_state"] = "outcome_unknown"
        self.assertEqual(runner._recovery_position(batch,plan),{"inspect_step":2,"inspect_steps":[2,1]})
        second["delivery_state"] = "acknowledged"
        second["observation"] = "outcome_unknown"
        self.assertEqual(runner._recovery_position(batch,plan),{"inspect_step":2,"inspect_steps":[2,1]})
        second["delivery_state"] = None
        self.assertEqual(runner._recovery_position(batch,plan),{})

    def test_group_recovery_distinguishes_attempted_steps_from_refresh_points(self):
        plans = [{"app":app,"steps":[{"click":"A"},{"click":"B"},{"click":"C"}]}
                 for app in ("First","Second")]
        jobs = [{"app":p["app"],"metadata":native_receipt()["_meta"],"is_error":True,
                 "delivery_state":"outcome_unknown"} for p in plans]
        receipt = {"structuredContent":{"jobs":jobs}}
        batch = jobs[0]["metadata"]["godspeed/batch"]
        batch.update(total_steps=3,not_run=1,stop="window_changed",completion="skipped")
        for action, step, key in [
            ("inspect_before_retry",1,"inspect_step"), ("inspect_result",2,"inspect_step"),
            ("inspect_result",3,None), ("refresh_then_continue",3,"refresh_step"),
            ("refresh_then_continue",2,None), ("unknown",1,None)]:
            with self.subTest(action=action, step=step):
                batch["recovery"] = {"action":action,"step":step}
                item = runner.group_recovery(receipt,plans)[0]
                self.assertEqual(item.get("inspect_step"),step if key=="inspect_step" else None)
                self.assertEqual(item.get("refresh_step"),step if key=="refresh_step" else None)
                self.assertEqual(item["safe_retry"],"reconcile_first")
        batch["recovery"] = {"action":"inspect_result","step":1}
        for change in [{"not_run":True},{"not_run":2},{"steps":[{"n":1},{"n":1}]},
                       {"steps":[{"n":1},{"n":3}]},{"not_run":-1},{"step_summary":{"completed":2}}]:
            with self.subTest(change=change):
                jobs[0]["metadata"]["godspeed/batch"] = dict(batch,**change)
                self.assertNotIn("inspect_step",runner.group_recovery(receipt,plans)[0])

    def test_single_native_recovery_uses_original_expanded_positions(self):
        plan = {"app":"Fixture","steps":[{"form":{"fields":{"A":"a","B":"b"},"submit":"Save"}}],
                "done_when":{"text":"Saved"}}
        raw = json.dumps({"native":plan})
        reply = native_receipt()
        reply["isError"] = True
        reply["_meta"]["godspeed/delivery_state"] = "outcome_unknown"
        batch = reply["_meta"]["godspeed/batch"]
        batch.update(total_steps=3,not_run=1,stop="window_changed",completion="skipped",
                     recovery={"step":3,"action":"refresh_then_continue"})
        for uncertain in (False, True):
            if uncertain:
                batch["steps"][0]["delivery_state"] = "outcome_unknown"
            code, result, calls = self._invoke_without_driver(raw,json.dumps(reply),1)
            self.assertEqual((code,calls),(1,1))
            self.assertEqual(result["safe_retry"],"reconcile_first")
            self.assertEqual(result["recovery"],{"inspect_step":1} if uncertain else {"refresh_step":3})
            self.assertNotIn("job_recovery",result)
        batch["total_steps"] = 4
        self.assertNotIn("recovery",self._invoke_without_driver(raw,json.dumps(reply),1)[1])

    def test_single_native_timeout_keeps_inspection_but_never_promotes_success(self):
        from contextlib import redirect_stdout
        from io import StringIO
        from unittest.mock import patch
        plan = {"app":"Fixture","steps":[{"click":"A"},{"click":"B"}],"done_when":{"text":"Done"}}
        reply = native_receipt()
        reply["_meta"]["godspeed/batch"]["steps"][1]["observation"] = "outcome_unknown"
        for inspection in (False,True):
            if inspection:
                reply["_meta"]["godspeed/plan"] = {"executed":False}
            stopped = runner.PlanStopped("timeout",1,json.dumps(reply))
            output = StringIO()
            with patch.object(sys,"argv",["runner","job.json"]), \
                    patch.object(Path,"read_text",return_value=json.dumps({"native":plan})), \
                    patch.object(runner,"execute",side_effect=stopped) as launch, redirect_stdout(output):
                self.assertEqual(runner.main(),1)
            launch.assert_called_once()
            result = json.loads(output.getvalue())
            self.assertFalse(result["verified"])
            self.assertEqual(result["status"],"outcome_unknown")
            self.assertEqual(result.get("recovery"),None if inspection else {"inspect_step":2})

    def test_browser_stop_binds_failed_check_before_recommending_inspection(self):
        from unittest.mock import patch
        with patch.object(sys, "path", [str(runner.ROOT), *sys.path]):
            from integrations.ardia import godspeed_workflow as workflow
        for action, check, valid in ((" WAIT_FOR ",2,True),("wait_for",1,False),
                                     ("wait_for",2.0,False),("click",2,False)):
            with self.subTest(action=action,check=check):
                steps = [{"action":"open"},{"action":action},{"action":"read"}]
                progress = {"status":"stopped","planned_steps":3,"completed_steps":1,"passed_checks":[],
                            "failed_step":2,"failed_check":check,"not_started_steps":1}
                reply = {"isError":True,"_meta":{"godspeed/delivery_state":"outcome_unknown"},
                         "structuredContent":progress}
                stage = workflow.Stage(True,first=6,count=3,steps=steps,writes=[1])
                record = workflow.stage_record(stage,reply)
                self.assertEqual(record.get("failed_step"),7 if valid else None)
                for key in ("receipt","late_receipt"):
                    report = {"verified":False,key:reply}
                    runner.attach_recovery(report,"ardia",{"steps":steps})
                    self.assertEqual(report.get("recovery",{}).get("inspect_step"),2 if valid else None)
                    self.assertEqual(key in report,valid)

    def test_browser_stop_reports_only_checked_prefix_and_failure_position(self):
        raw = json.dumps({"ardia":{"steps":[{"action":"open"},{"action":"wait_for","text":"Ready"},
                          {"action":"click","label":"Apply"},{"action":"wait_for","text":"Saved"}]}})
        progress = {"status":"stopped","planned_steps":4,"completed_steps":2,"passed_checks":[2],
                    "failed_step":3,"not_started_steps":1,"cleanup_confirmed":True}
        for change in [{},{"passed_checks":[1]},{"passed_checks":[]},{"planned_steps":5},
                       {"completed_steps":True},{"failed_step":4},{"not_started_steps":False},
                       {"not_started_steps":0},{"status":"interrupted"}]:
            with self.subTest(change=change):
                reply = {"isError":True,"structuredContent":dict(progress,**change),
                         "_meta":{"godspeed/delivery_state":"outcome_unknown"}}
                code,result,calls = self._invoke_without_driver(raw,json.dumps(reply),1)
                self.assertEqual((code,calls),(1,1))
                self.assertEqual(result["safe_retry"],"reconcile_first")
                self.assertEqual(result.get("recovery"),None if change else
                                 {"completed_steps":2,"last_passed_check":2,"inspect_step":3,"not_started_steps":1})

    def test_browser_interruption_does_not_invent_a_failed_step_or_untouched_tail(self):
        raw = json.dumps({"ardia":{"steps":[{"action":"open"},{"action":"wait_for","text":"Ready"},
                          {"action":"click","label":"Apply"},{"action":"wait_for","text":"Saved"}]}})
        for status in ("interrupted","outcome_unknown"):
            progress = {"status":status,"planned_steps":4,"completed_steps":2,
                        "passed_checks":[2],"cleanup_confirmed":False}
            reply = {"isError":True,"structuredContent":progress}
            _, result, calls = self._invoke_without_driver(raw,json.dumps(reply),1)
            self.assertEqual(calls,1)
            self.assertEqual(result["recovery"],{"completed_steps":2,"last_passed_check":2})

    def test_cleanup_failure_protects_completed_browser_actions_from_replay(self):
        raw = '{"ardia":{"steps":[{"action":"open"},{"action":"wait_for","text":"Saved"},{"action":"close_tab"}]}}'
        for change in [{},{"completed_steps":2},{"passed_checks":[1]},{"failed_check":1},
                       {"cleanup_confirmed":0},{"status":"interrupted"}]:
            with self.subTest(change=change):
                receipt = browser_receipt()
                receipt["isError"] = True
                receipt["structuredContent"].update({"cleanup_confirmed":False,**change})
                code,result,calls = self._invoke_without_driver(raw,json.dumps(receipt),1)
                self.assertEqual((code,calls),(1,1))
                self.assertFalse(result["verified"])
                if not change:
                    self.assertEqual(result["safe_retry"],"do_not_retry")
                    self.assertEqual(result["recovery"],{"action":"inspect_session_cleanup",
                                     "completed_steps":3,"last_passed_check":2})
                else:
                    self.assertEqual(result["safe_retry"],"reconcile_first")

    def test_uncertain_delivery_cannot_be_reduced_to_cleanup_only(self):
        raw = '{"ardia":{"steps":[{"action":"open"},{"action":"wait_for","text":"Saved"},{"action":"close_tab"}]}}'
        for state in ("outcome_unknown","not_sent",None):
            receipt = browser_receipt()
            receipt["isError"] = True
            receipt["structuredContent"]["cleanup_confirmed"] = False
            receipt["_meta"]["godspeed/delivery_state"] = state
            _,result,_ = self._invoke_without_driver(raw,json.dumps(receipt),1)
            self.assertEqual(result["safe_retry"],"reconcile_first")
            self.assertNotIn("recovery",result)

    def test_saved_verification_identifies_unchecked_writes_in_previous_tabs(self):
        for action in ("click","type","fill_field","key","select","check","uncheck","drag"):
            with self.subTest(action=action):
                steps = [{"action":"open"},{"action":action,"label":"private marker"},
                         {"action":"open"},{"action":"wait_for","text":"Done"}]
                self.assertEqual(runner._unchecked_browser_writes(steps),[2])
                if action == "drag":
                    # Drag requires live references and cannot run in a fresh session.
                    continue
                if action in ("type","fill_field"):
                    steps[1]["text"] = "value"
                elif action == "select":
                    steps[1]["option"] = "value"
                elif action == "key":
                    steps[1] = {"action":"key","key":"Enter"}
                receipt = browser_receipt()
                receipt["structuredContent"].update(planned_steps=4,completed_steps=4,passed_checks=[4])
                code, report, calls = self._invoke_without_driver(json.dumps({"ardia":{"steps":steps}}),json.dumps(receipt))
                self.assertEqual((code,calls),(1,1))
                self.assertFalse(report["verified"])
                self.assertEqual(report["recovery"],{"unchecked_write_steps":[2]})
                self.assertEqual(report["safe_retry"],"reconcile_first")
                self.assertNotIn("private marker",json.dumps(report))

    def test_saved_browser_rejects_conflicting_unchecked_write_evidence(self):
        plan = {"steps":[{"action":"open"},{"action":"click","label":"Apply"},
                         {"action":"wait_for","text":"Done"}]}
        for claimed in ([2], [True], [2.0], None, "2", []):
            with self.subTest(claimed=claimed):
                receipt = browser_receipt()
                receipt["structuredContent"].update(planned_steps=3,completed_steps=3,
                                                     passed_checks=[3],unchecked_write_steps=claimed)
                self.assertEqual(runner.verified("ardia",receipt,3,plan),claimed == [])
                if claimed == []:
                    continue
                for key in ("receipt","late_receipt"):
                    report = {"verified":False,key:receipt}
                    runner.attach_recovery(report,"ardia",plan)
                    self.assertNotIn(key,report)
                    self.assertEqual(report["safe_retry"],"reconcile_first")

    def test_navigation_does_not_verify_previous_document_writes(self):
        for action in ("go","back","forward","reload"," Reload "):
            with self.subTest(action=action):
                navigate = {"action":action}
                if action == "go":
                    navigate["url"] = "https://example.test/other"
                steps = [{"action":"open"},{"action":"click","label":"Apply"},navigate,
                         {"action":"wait_for","text":"Done"}]
                receipt = browser_receipt()
                receipt["structuredContent"].update(planned_steps=4,completed_steps=4,passed_checks=[4])
                code,report,calls = self._invoke_without_driver(json.dumps({"ardia":{"steps":steps}}),json.dumps(receipt))
                self.assertEqual((code,calls),(1,1))
                self.assertEqual(report["recovery"],{"unchecked_write_steps":[2]})
                steps.insert(2,{"action":"wait_for","text":"Saved"})
                receipt["structuredContent"].update(planned_steps=5,completed_steps=5,passed_checks=[3,5])
                self.assertTrue(runner.verified("ardia",receipt,5,{"steps":steps}))

    def test_interruption_reports_unchecked_prefix_without_guessing_later_input(self):
        steps = [{"action":"open"},{"action":"click","label":"Apply"},{"action":"reload"},
                 {"action":"wait_for","text":"Ready"},{"action":"fill_field","label":"Name","text":"Draft"},
                 {"action":"click","label":"Submit"},{"action":"wait_for","text":"Done"}]
        for status in ("interrupted","stopped"):
            progress = dict(status=status,planned_steps=7,completed_steps=5,passed_checks=[4])
            if status == "stopped":
                progress.update(failed_step=6,not_started_steps=1)
            result = runner._browser_recovery({"isError":True,"structuredContent":progress},steps)
            self.assertEqual(result["unchecked_write_steps"],[2,5])
            self.assertEqual(result.get("inspect_step"),6 if status=="stopped" else None)

    def test_separately_checked_tabs_and_read_only_tabs_still_verify(self):
        for earlier in [[{"action":"read"}],[{"action":"click","label":"A"},{"action":"wait_for","text":"OK"}]]:
            steps = [{"action":"open"},*earlier,{"action":"close_tab"},{"action":"open"},
                     {"action":"wait_for","text":"Done"}]
            checks = [n for n,step in enumerate(steps,1) if step["action"]=="wait_for"]
            receipt = browser_receipt()
            receipt["structuredContent"].update(planned_steps=len(steps),completed_steps=len(steps),passed_checks=checks)
            self.assertTrue(runner.verified("ardia",receipt,checks[-1],{"steps":steps}))

    def test_mismatched_saved_evidence_never_exposes_unbound_resume_tokens(self):
        plan = {"app":"First","steps":[{"click":"A"},{"click":"B"}],"done_when":{"text":"Saved"}}
        jobs = [plan,dict(plan,app="Second")]
        web = {"steps":[{"action":"open"},{"action":"wait_for","text":"Done"}]}
        wrong = native_receipt()["_meta"]
        wrong["godspeed/batch"].update(total_steps=7,recovery={"token":"stale-token"})
        rows = [{"app":"First","is_error":False,"delivery_state":"verified","metadata":native_receipt()["_meta"]},
                {"app":"Second","is_error":True,"metadata":wrong}]
        for route,args,reply in [
            ("native",plan,{"_meta":wrong}),
            ("native_parallel",{"jobs":jobs},{"structuredContent":{"jobs":rows}}),
            ("native_parallel",{"jobs":jobs},{"structuredContent":{"jobs":rows[::-1]}}),
            ("ardia",web,{"structuredContent":{"planned_steps":7}})]:
            for key in ("receipt","late_receipt"):
                with self.subTest(route=route,key=key):
                    receipt = dict(reply,isError=True,content=[{"type":"text","text":"Resume stale-token"}])
                    report = {"verified":False,"safe_retry":"reconcile_first",key:receipt}
                    runner.attach_recovery(report,route,args)
                    self.assertNotIn("stale-token",json.dumps(report))
                    self.assertNotIn(key,report)
                    self.assertEqual(report["status"],"outcome_unknown")
                    if reply.get("structuredContent",{}).get("jobs") == rows:
                        self.assertTrue(report["job_recovery"][0]["verified"])

    def test_same_length_native_receipt_cannot_override_app_identity(self):
        plan = {"app":"Fixture","steps":[{"click":"A"},{"click":"B"}],"done_when":{"text":"Saved"}}
        for field in ("metadata","batch"):
            reply = native_receipt()
            meta = reply["_meta"]
            if field == "metadata":
                meta["godspeed/app"] = "Other"
            else:
                meta["godspeed/batch"]["app"] = "Other"
            reply["content"] = [{"type":"text","text":"old-token"}]
            code, result, calls = self._invoke_without_driver(json.dumps({"native":plan}),json.dumps(reply))
            self.assertEqual((code,calls),(1,1))
            self.assertEqual(result["status"],"outcome_unknown")
            self.assertNotIn("old-token",json.dumps(result))

    def test_wrong_wait_positions_cannot_expose_another_browser_receipt(self):
        args = {"steps":[{"action":"open"},{"action":"wait_for","text":"Saved"},{"action":"close_tab"}]}
        for key in ("receipt","late_receipt"):
            for checks in ([1],[3],[True],[],[2,2]):
                reply = browser_receipt()
                reply["structuredContent"]["passed_checks"] = checks
                reply["content"] = [{"type":"text","text":"unrelated document"}]
                report = {"verified":False,key:reply}
                runner.attach_recovery(report,"ardia",args)
                self.assertNotIn(key,report)
                self.assertEqual(report["safe_retry"],"reconcile_first")

    def test_saved_preflight_identifies_rejected_step_without_replaying_sibling(self):
        plan = {"app":"First","steps":[{"click":"A"},{"click":"B"}],"done_when":{"text":"Saved"}}
        batch = {"total_steps":2,"original_total_steps":2,"original_step_numbers":[2],
                 "not_run":1,"stop":"step_failure","completion":"skipped",
                 "steps":[{"n":2,"status":"failed","observation":"not_sent","delivery_state":"not_sent"}]}
        meta = {"godspeed/delivery_state":"not_sent","godspeed/safe_retry":"after_correction",
                "godspeed/batch":batch}
        refusal = {"isError":True,"_meta":meta}
        code, result, calls = self._invoke_without_driver(json.dumps({"native":plan}),json.dumps(refusal),1)
        self.assertEqual((code,calls),(1,1))
        self.assertEqual(result["status"],"not_sent")
        self.assertEqual(result["safe_retry"],"after_correction")
        self.assertEqual(result["recovery"],{"rejected_step":2,"not_started_steps":2})
        jobs = [{"app":"First","is_error":True,"delivery_state":"not_sent","metadata":meta},
                {"app":"Second","is_error":False,"delivery_state":"verified","metadata":native_receipt()["_meta"]}]
        group = {"isError":True,"structuredContent":{"jobs":jobs}}
        raw = json.dumps({"native":{"jobs":[plan,dict(plan,app="Second")]}})
        _, result, calls = self._invoke_without_driver(raw,json.dumps(group),1)
        self.assertEqual(calls,1)
        self.assertEqual(result["safe_retry"],"reconcile_first")
        self.assertEqual(result["job_recovery"][0]["rejected_step"],2)
        self.assertEqual(result["job_recovery"][0]["safe_retry"],"after_correction")
        self.assertEqual(result["job_recovery"][1]["safe_retry"],"do_not_retry")

    def test_group_refusal_requires_consistent_job_retry_guidance(self):
        plans = [{"app":app,"steps":[{"click":"A"},{"click":"B"}]} for app in ("First","Second")]
        batch = {"total_steps":2,"original_total_steps":2,"original_step_numbers":[2],
                 "not_run":1,"stop":"step_failure","completion":"skipped",
                 "steps":[{"n":2,"status":"failed","observation":"not_sent","delivery_state":"not_sent"}]}
        meta = {"godspeed/delivery_state":"not_sent","godspeed/safe_retry":"after_correction",
                "godspeed/batch":batch}
        for conflict in ({"safe_retry":"reconcile_first"},{"safe_retry":"do_not_retry"},
                         {"safe_retry":None},{"reconcile":"Inspect first"}):
            with self.subTest(conflict=conflict):
                jobs = [{"app":"First","is_error":True,"delivery_state":"not_sent","metadata":meta,**conflict},
                        {"app":"Second","is_error":False,"delivery_state":"verified","metadata":native_receipt()["_meta"]}]
                receipt = {"isError":True,"structuredContent":{"jobs":jobs}}
                for key in ("receipt","late_receipt"):
                    report = {"verified":False,key:receipt}
                    runner.attach_recovery(report,"native_parallel",{"jobs":plans})
                    first, second = report["job_recovery"]
                    self.assertEqual(first["safe_retry"],"reconcile_first")
                    self.assertNotIn("rejected_step",first)
                    self.assertEqual(second["safe_retry"],"do_not_retry")
                    self.assertNotIn(key,report)

    def test_inconsistent_preflight_guidance_cannot_authorize_retry(self):
        plan = {"app":"First","steps":[{"click":"A"},{"click":"B"}],"done_when":{"text":"Saved"}}
        for hint, row_change in [
            ({"step":1,"action":"fix_then_continue"},{}),
            ({"step":2.0,"action":"fix_then_continue"},{}),
            ({"step":2,"action":"inspect_before_retry"},{}),
            ({"step":2,"action":"refresh_then_continue"},{}),
            ({"step":2,"action":"fix_then_continue"},{"safe_retry":"reconcile_first"}),
            (None,{"reconcile":"Inspect before retrying."}),
            (None,{"click_verdict":"effect_seen"}),
        ]:
            with self.subTest(hint=hint,row=row_change):
                row = {"n":2,"status":"failed","observation":"not_sent","delivery_state":"not_sent",**row_change}
                batch = {"total_steps":2,"original_total_steps":2,"original_step_numbers":[2],"not_run":1,
                         "stop":"step_failure","completion":"skipped","steps":[row],"recovery":hint}
                meta = {"godspeed/delivery_state":"not_sent","godspeed/safe_retry":"after_correction",
                        "godspeed/batch":batch}
                _, result, calls = self._invoke_without_driver(json.dumps({"native":plan}),
                    json.dumps({"isError":True,"_meta":meta}),1)
                self.assertEqual(calls,1)
                self.assertEqual(result["status"],"outcome_unknown")
                self.assertEqual(result["safe_retry"],"reconcile_first")
                self.assertNotIn("receipt",result)
                jobs = [{"app":"First","is_error":True,"delivery_state":"not_sent","metadata":meta},
                        {"app":"Other","is_error":True,"metadata":{}}]
                guidance = runner.group_recovery({"structuredContent":{"jobs":jobs}},[plan,dict(plan,app="Other")])
                self.assertEqual(guidance[0]["safe_retry"],"reconcile_first")

    def test_remapped_or_uncertain_rows_cannot_claim_preflight_refusal(self):
        plan = {"app":"First","steps":[{"click":"A"},{"click":"B"}],"done_when":{"text":"Saved"}}
        for change in [{"n":1},{"delivery_state":"acknowledged"},{"observation":"outcome_unknown"},{"n":True}]:
            row = {"n":2,"status":"failed","observation":"not_sent","delivery_state":"not_sent",**change}
            batch = {"total_steps":2,"original_total_steps":2,"original_step_numbers":[2],"not_run":1,
                     "stop":"step_failure","completion":"skipped","steps":[row]}
            meta = {"godspeed/delivery_state":"not_sent","godspeed/safe_retry":"after_correction",
                    "godspeed/batch":batch}
            _, result, _ = self._invoke_without_driver(json.dumps({"native":plan}),
                                                      json.dumps({"isError":True,"_meta":meta}),1)
            self.assertEqual(result["status"],"outcome_unknown")
            self.assertNotIn("recovery",result)

    def test_killed_driver_with_inherited_pipes_cannot_block_recovery(self):
        from unittest.mock import MagicMock, patch
        child = MagicMock()
        child.__enter__.return_value = child
        child.returncode = -9
        def stalled(timeout=None):
            self.assertIsNotNone(timeout, "unbounded pipe drain")
            raise subprocess.TimeoutExpired("driver", timeout, output=b'{"isError":false}')
        child.communicate.side_effect = stalled
        with patch.object(subprocess, "Popen", return_value=child), patch.object(runner.signal, "signal"), \
                self.assertRaises(runner.PlanStopped) as stopped:
            runner.execute(["fixture"], {}, 1)
        child.terminate.assert_called_once()
        child.kill.assert_called_once()
        self.assertEqual(child.communicate.call_count, 3)
        self.assertEqual(stopped.exception.report["stop_reason"], "timeout")
        self.assertEqual(stopped.exception.report["safe_retry"], "reconcile_first")
        self.assertNotIn("late_receipt", stopped.exception.report)

    def test_saved_browser_deadlines_follow_actual_waits_and_explicit_override(self):
        from contextlib import redirect_stdout
        from io import StringIO
        from unittest.mock import patch
        for timeout, override, expected in [(0.25,None,194.75),(500,None,224.5),(25,None,3140),(25,7.5,7.5)]:
            steps = [{"action":"open","url":"https://example.test"}]
            steps += [{"action":" WAIT ","timeout":timeout}]*118
            steps.append({"action":"wait_for","text":"Done","timeout":timeout})
            raw = json.dumps({"ardia":{"steps":steps}})
            argv = ["runner","job.json"] + (["--timeout",str(override)] if override else [])
            with self.subTest(timeout=timeout,override=override), patch.object(sys,"argv",argv), \
                    patch.object(Path,"read_text",return_value=raw), redirect_stdout(StringIO()), \
                    patch.object(runner,"execute",return_value=(1,"{}","")) as driver:
                runner.main()
                driver.assert_called_once()
                self.assertAlmostEqual(driver.call_args.args[2],expected)

    def test_invalid_saved_browser_wait_stops_before_driver_launch(self):
        for check in [{},{"text":" "},{"text":"Saved","url_contains":"done"},{"url_contains":"*"},
                      {"text":"Saved","condition":""},{"text":"Saved","condition":"disappears"},
                      {"ref":"e4"},{"index":1},{"text":"Saved","timeout":False}]:
            for final in (False,True):
                with self.subTest(check=check,final=final):
                    steps = [{"action":"open"},{"action":"click","label":"Apply"},{"action":"wait_for",**check}]
                    if not final:
                        steps.append({"action":"wait_for","text":"Done"})
                    code,result,calls = self._invoke_without_driver(json.dumps({"ardia":{"steps":steps}}),"{}")
                    self.assertEqual((code,calls),(2,0))
                    self.assertEqual(result["status"],"not_sent")
                    self.assertIn("3",result["error"])

    def test_saved_browser_final_check_matches_compiler_across_cleanup_spellings(self):
        from unittest.mock import patch
        with patch.object(sys, "path", [str(runner.ROOT), *sys.path]):
            from integrations.ardia.godspeed_ardia import compile_batch_steps
        steps = [{"action":"open"}, {"action":" WAIT_For ","text":"Saved"}, {"action":" Close_TAB "}]
        self.assertTrue(compile_batch_steps(steps, isolated=True)[3])
        self.assertEqual(runner.prepare({"ardia":{"steps":steps}},"unused","unused")[3], 2)
        steps.insert(2, {"action":"click","label":"Save"})
        self.assertFalse(compile_batch_steps(steps, isolated=True)[3])
        with self.assertRaisesRegex(ValueError, "final Ardia work step"):
            runner.prepare({"ardia":{"steps":steps}},"unused","unused")

    def test_saved_browser_wait_accepts_literal_text_and_url_checks(self):
        steps = [{"action":"open"},{"action":"wait_for","text":"Saved","timeout":0.5},
                 {"action":"wait_for","url_contains":"/done","condition":"appears"},{"action":"close_tab"}]
        _,_,args,expected = runner.prepare({"ardia":{"steps":steps}},"unused","unused")
        self.assertEqual(expected,3)
        self.assertEqual(args["steps"],steps)

    def test_saved_browser_bad_action_never_launches_driver(self):
        for step in [{"action":"click","label":"A","index":1},{"action":"type","label":"A"},
                     {"action":"screenshot"},{"action":"use_tab","tab_id":2},
                     {"action":"key","key":"cmd++a"},{"action":"read","find":"private marker"},
                     {"action":"select","label":"A"},{"action":"drag","ref":"e1","to_ref":"e2"}]:
            with self.subTest(step=step):
                steps = [{"action":"open"},{"action":"click","label":"Apply"},step,
                         {"action":"wait_for","text":"Done"}]
                code,report,calls = self._invoke_without_driver(json.dumps({"ardia":{"steps":steps}}),"{}")
                self.assertEqual((code,calls),(2,0))
                self.assertEqual(report["status"],"not_sent")
                self.assertIn("3",report["error"])
                self.assertNotIn("private marker",json.dumps(report))

    def test_invalid_template_input_stops_whole_group_before_driver_launch(self):
        base = {"app":"First","steps":[{"click":"Save"}],"done_when":{"text":"Saved"}}
        row = [{"set_value":"Title"},{"click":"Save"}]
        use = {"use":"row","values":["private marker"],"range":[1,2]}
        for definitions, step in [
            ({"row":row},dict(use,values=[])),({"row":row},dict(use,values=["one","two"])),
            ({"row":row},dict(use,values=[1])),({"row":row},dict(use,click="Other")),
            ({"row":row},dict(use,checkpoint={"every":1,"text":" "})),
            ({"row":row},dict(use,checkpoint={"every":41,"text":"Saved"})),
            ({"row":row},dict(use,checkpoint={"every":1,"text":"Saved","unknown":1})),
            ({"row":[{"set_value":"Title","click":"Save"}]},use),
            ({"row":[{"set_value":" "}]},use),({"row":row,"unused":[{"type":"Name"}]},use)]:
            with self.subTest(definitions=definitions,step=step):
                other = dict(base,app="Second",templates=definitions,steps=[step])
                code,report,calls = self._invoke_without_driver(json.dumps({"native":{"jobs":[base,other]}}),"{}")
                self.assertEqual((code,calls),(2,0))
                self.assertEqual(report["status"],"not_sent")
                self.assertNotIn("private marker",json.dumps(report))

    def test_saved_checkpoint_timeout_checked_before_group_dispatch(self):
        base = {"app":"First","steps":[{"click":"Save"}],"done_when":{"text":"Saved"}}
        check = {"every":1,"text":"Saved"}
        step = {"use":"row","values":[],"range":[1,2],"checkpoint":check}
        other = dict(base,app="Second",templates={"row":[{"click":"Save"}]},steps=[step])
        plan = {"native":{"jobs":[base,other]}}
        for value in (True, None, [], {}, "NaN", "1e999", "1_000", " 20", "private marker", 10**400):
            with self.subTest(value=value):
                check["timeout_ms"] = value
                code,report,calls = self._invoke_without_driver(json.dumps(plan),"{}")
                self.assertEqual((code,calls),(2,0))
                self.assertEqual(report["status"],"not_sent")
                self.assertNotIn("private marker",json.dumps(report))
        for value in (0, 250.5, "1.5e3", "001"):
            check["timeout_ms"] = value
            runner.prepare(plan,"unused","unused")

    def test_template_preserves_empty_literal_digit_strings_and_click_only_values(self):
        job = {"app":"Fixture","templates":{"fields":[{"set_value":"A"},{"set_value":"B"}],
                                           "submit":[{"click":"Apply"}]},
               "steps":[{"use":"fields","values":["","001"]},{"use":"submit","values":[]}],
               "done_when":{"field":"B","equals":"001"}}
        args = runner.prepare({"native":job},"unused","unused")[2]
        self.assertEqual(args["steps"],job["steps"])
        self.assertEqual(runner.native_step_count(args),3)

    def test_invalid_native_forms_never_launch_a_driver(self):
        for form in [{},{"fields":{"Name":None}},{"fields":{" ":"private marker"}},
                     {"fields":[{"label":"Name"}]},{"fields":[{"field":"Name","value":None}]},
                     {"fields":[{"label":"Name","name":"Other","value":"private marker"}]},
                     {"fields":[{"label":"Name","value":"Draft","app":"Other"}]},
                     {"fields":{"Name":"Draft"},"submit":True},{"fields":{"Name":"Draft"},"submit":" "},
                     {"fields":{"Name":"Draft"},"web":True}]:
            for step in ({"form":form},{"tool":"fill_form","args":form}):
                with self.subTest(step=step):
                    job = {"app":"Fixture","steps":[{"click":"First"},step],"done_when":{"text":"Saved"}}
                    code,report,calls = self._invoke_without_driver(json.dumps({"native":job}),"{}")
                    self.assertEqual((code,calls),(2,0))
                    self.assertIn("Step 2",report["error"])
                    self.assertNotIn("private marker",json.dumps(report))

    def test_native_form_aliases_preserve_intentional_empty_and_numeric_values(self):
        fields = [{"name":"Count","value":0},{"field":"Title","value":""},
                  {"label":"Week","name":"Week","value":False}]
        job = {"app":"Fixture","steps":[{"tool":"fill","fields":fields,"submit":"Save"}],
               "done_when":{"text":"Saved"}}
        prepared = runner.prepare({"native":job},"unused","unused")[2]
        self.assertEqual(prepared["steps"],job["steps"])
        self.assertEqual(runner.native_step_count(prepared),4)

    def test_normalized_forms_have_the_same_count_at_admission_and_verification(self):
        fields = {"fields":{"First":"001","Second":""},"submit":"Save"}
        for step in [{" FORM ":fields},{" Fill_Form ":fields},{" FiLL ":fields},
                     {"tool":" FORM ","args":fields},{"name":" Fill_Form ","arguments":fields}]:
            with self.subTest(step=step):
                job = {"app":"Fixture","steps":[step],"done_when":{"text":"Saved"}}
                original = json.dumps(job)
                prepared = runner.prepare({"native":job},"unused","unused")[2]
                self.assertEqual(json.dumps(job),original)
                self.assertEqual(runner.native_step_count(job),3)
                self.assertEqual(runner.native_step_count(prepared),3)
                self.assertNotIn(" FORM ",json.dumps(prepared))
                self.assertNotIn(" FiLL ",json.dumps(prepared))
                reply = native_receipt()
                batch = reply["_meta"]["godspeed/batch"]
                del batch["steps"]
                batch.update(total_steps=3,step_summary={"completed":3,"verified":2})
                self.assertTrue(runner.verified("native",reply,None,prepared))

    def test_mixed_case_form_cannot_hide_oversized_expansion(self):
        job = {"app":"Fixture","steps":[{" FiLL_Form ":{"fields":{str(i):"value" for i in range(40)},
                                                       "submit":"Apply"}}],"done_when":{"text":"Done"}}
        code,report,calls = self._invoke_without_driver(json.dumps({"native":job}),"{}")
        self.assertEqual((code,calls),(2,0))
        self.assertEqual(report["status"],"not_sent")

    def test_native_weak_evidence_never_counts_as_verified(self):
        arguments = {"app": "Notes", "steps": [{"click": "Save"}], "done_when": [{"text": "verified"}]}
        for completion, exit_status in (("verified", 0), ("weak_evidence", 1)):
            with self.subTest(completion=completion):
                arguments["done_when"][0]["text"] = completion
                result = self.run_plan({"native": arguments})
                self.assertEqual(result.returncode, exit_status, result.stderr)
                self.assertEqual(json.loads(result.stdout)["verified"], exit_status == 0)

    def test_ardia_uses_the_last_work_step_as_its_check(self):
        result = self.run_plan({"ardia": {"steps": [
            {"action": "open", "url": "http://localhost/"},
            {"action": "wait_for", "text": "Saved"},
            {"action": "close_tab"},
        ]}})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(json.loads(result.stdout)["verified"])

    def test_missing_check_is_rejected_before_launch(self):
        result = self.run_plan({"ardia": {"steps": [{"action": "open", "url": "http://localhost/"}]}})
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertEqual(json.loads(result.stdout)["status"], "not_sent")

    def test_native_parallel_requires_verified_completion_on_every_job(self):
        jobs = [{"app": app, "steps": [{"click": "Save"}], "done_when": [{"text": "verified"}]}
                for app in ("Notes", "Finder")]
        self.assertEqual(self.run_plan({"native": {"jobs": jobs}}).returncode, 0)
        jobs[1]["done_when"][0]["text"] = "weak_evidence"
        result = self.run_plan({"native": {"jobs": jobs}})
        self.assertEqual(result.returncode, 1)
        self.assertFalse(json.loads(result.stdout)["verified"])


    def test_accepts_complete_native_rows_and_compact_proof(self):
        reply = native_receipt()
        self.assertTrue(runner.verified("native", reply, None))
        batch = reply["_meta"]["godspeed/batch"]
        del batch["steps"]
        batch.update(observation="omitted", step_summary={"completed": 2, "verified": 0})
        # The final condition can be independently verified even when neither
        # individual click was verified at delivery time.
        self.assertTrue(runner.verified("native", reply, None))

    def test_complete_native_check_does_not_override_invalid_delivery_or_counts(self):
        for state in [None, "not_sent", "acknowledged", "outcome_unknown", "invalid"]:
            reply = native_receipt()
            reply["_meta"]["godspeed/delivery_state"] = state
            self.assertFalse(runner.verified("native", reply, None), state)
        for change in [{"not_run": 1}, {"not_run": False}, {"stop": "cancelled"},
                       {"recovery": {"action": "inspect_result"}}, {"total_steps": 0},
                       {"observation": "failed"}, {"completion":"weak_evidence"},
                       {"step_summary": {"completed": 2, "verified": 2}}, {"steps": None}]:
            reply = native_receipt()
            reply["_meta"]["godspeed/batch"].update(change)
            self.assertFalse(runner.verified("native", reply, None), change)
        for change in [{"status": "failed"}, {"n": 1}, {"n": 2.0}, {"delivery_state": "outcome_unknown"},
                       {"delivery_state": "not_sent"}, {"observation": "outcome_unknown"},
                       {"failure_code": "timeout"}, {"click_verdict": "no_effect_seen"}]:
            reply = native_receipt()
            reply["_meta"]["godspeed/batch"]["steps"][1].update(change)
            self.assertFalse(runner.verified("native", reply, None), change)
        for absent in ["total_steps", "not_run", "steps", "observation"]:
            reply = native_receipt()
            del reply["_meta"]["godspeed/batch"][absent]
            self.assertFalse(runner.verified("native", reply, None), absent)
        for summary in [None, {}, {"completed": 2}, {"completed": 2, "verified": True},
                        {"completed": 2, "verified": 3}, {"completed": 1, "verified": 1}]:
            reply = native_receipt()
            batch = reply["_meta"]["godspeed/batch"]
            del batch["steps"]
            batch["step_summary"] = summary
            self.assertFalse(runner.verified("native", reply, None), summary)

    def test_ardia_requires_exact_check_positions_counts_and_cleanup(self):
        self.assertTrue(runner.verified("ardia", browser_receipt(), 2))
        legacy = browser_receipt()
        del legacy["_meta"]  # Original Ardia adapter emitted only structured progress.
        self.assertTrue(runner.verified("ardia", legacy, 2))
        for change in [{"completed_steps": 2}, {"planned_steps": 1, "completed_steps": 1},
                       {"planned_steps": True, "completed_steps": True},
                       {"failed_step": 1}, {"not_started_steps": 1}, {"not_started_steps": False},
                       {"cleanup_confirmed": False}, {"passed_checks": [2, 2]}, {"passed_checks": [True, 2]},
                       {"passed_checks": [0, 2]}, {"passed_checks": [2, 4]}, {"passed_checks": [3]}]:
            reply = browser_receipt()
            reply["structuredContent"].update(change)
            self.assertFalse(runner.verified("ardia", reply, 2), change)
        reply = browser_receipt()
        del reply["structuredContent"]["planned_steps"], reply["structuredContent"]["completed_steps"]
        self.assertFalse(runner.verified("ardia", reply, 2))
        for state in ["not_sent", "outcome_unknown", "invalid", None]:
            reply = browser_receipt()
            reply["_meta"]["godspeed/delivery_state"] = state
            self.assertFalse(runner.verified("ardia", reply, 2), state)

    def test_failure_evidence_overrides_completed_counts_across_routes(self):
        for conflict in [{"failed_check":1}, {"failed_step":1}, {"recovery":{"step":1}},
                         {"stop":"cancelled"}, {"error":"interrupted"}]:
            with self.subTest(conflict=conflict):
                web = browser_receipt()
                web["structuredContent"].update(conflict)
                self.assertFalse(runner.verified("ardia",web,2))
                native = native_receipt()
                native["_meta"]["godspeed/batch"].update(conflict)
                self.assertFalse(runner.verified("native",native,None))
                jobs = [{"app":app,"metadata":native_receipt()["_meta"],"is_error":False,
                         "delivery_state":"verified"} for app in ("A","B")]
                pair = {"isError":False,"_meta":{"godspeed/delivery_state":"verified"},
                        "structuredContent":{"jobs":jobs,**conflict}}
                self.assertFalse(runner.verified("native_parallel",pair,["A","B"]))
                pair["structuredContent"] = {"jobs":jobs}
                jobs[1].update(conflict)
                self.assertFalse(runner.verified("native_parallel",pair,["A","B"]))

    def test_receipt_must_match_submitted_plan_even_when_self_consistent(self):
        # The fixture always claims 1 native step or 3 Ardia steps. The caller
        # asked for more, including any cleanup after the verification step.
        native = {"native":{"app":"Notes", "steps":[{"click":"A"}, {"click":"B"}],
                            "done_when":[{"text":"verified"}]}}
        browser = {"ardia":{"steps":[{"action":"open"}, {"action":"wait_for","text":"OK"}]}}
        for plan in [native, browser]:
            result = self.run_plan(plan)
            self.assertEqual(result.returncode, 1, result.stdout)
            self.assertFalse(json.loads(result.stdout)["verified"])

    def test_parallel_rejects_mismatched_metadata_job_order_and_unknown_envelope(self):
        jobs = [{"app": app, "is_error": False, "metadata": native_receipt()["_meta"], "delivery_state": "verified"}
                for app in ("Notes", "Finder")]
        reply = {"isError": False, "_meta":{"godspeed/delivery_state": "verified"}, "structuredContent": {"jobs": jobs}}
        expected = ["Notes", "Finder"]
        self.assertTrue(runner.verified("native_parallel", reply, expected))
        self.assertFalse(runner.verified("native_parallel", reply, list(reversed(expected))))
        reply["_meta"]["godspeed/delivery_state"] = "outcome_unknown"
        self.assertFalse(runner.verified("native_parallel", reply, expected))
        reply["_meta"]["godspeed/delivery_state"] = "verified"
        jobs[0]["delivery_state"] = "acknowledged"
        self.assertFalse(runner.verified("native_parallel", reply, expected))
        jobs[0]["delivery_state"] = "verified"
        jobs[1]["metadata"]["godspeed/batch"]["steps"][0]["status"] = "failed"
        self.assertFalse(runner.verified("native_parallel", reply, expected))

    def test_expanded_limits_reject_entire_plan_before_driver_start(self):
        base = {"app":"Fixture","steps":[{"click":"Save"}],"done_when":{"text":"Saved"}}
        template = dict(base, extended=True, templates={"entry":[{"set_value":"Title"},{"click":"Save"}]},
                        steps=[{"use":"entry","values":["Row {n}"],"range":[1,60],
                                "checkpoint":{"every":60,"text":"Row 60"}}])
        form = dict(base,steps=[{"form":{"fields":{str(n):"v" for n in range(40)},"submit":"Save"}}])
        web = {"steps":[{"action":"open"}]+[{"action":"read"}]*119+[{"action":"wait_for","text":"Done"}]}
        for plan in [{"native":template},{"native":form},{"ardia":web},
                     {"native":{"jobs":[dict(base,app="Other"),template]}},
                     {"native":dict(base,steps=[{"use":"missing"}])},
                     {"native":dict(base,steps=[{"tool":"form","args":None}])},
                     {"native":dict(template,steps=[{"use":"entry","checkpoint":None}])}]:
            with self.subTest(route=next(iter(plan))):
                code, result, calls = self._invoke_without_driver(json.dumps(plan),"{}")
                self.assertEqual((code,result["status"],calls),(2,"not_sent",0))
        del template["steps"][0]["checkpoint"]
        del form["steps"][0]["form"]["submit"]
        del web["steps"][1]
        for plan in [{"native":template},{"native":form},{"ardia":web}]:
            runner.prepare(plan,"unused","unused")

    def test_native_rows_use_expanded_counts_for_templates_checkpoints_and_forms(self):
        plan = {
            "app": "Notes", "extended": True,
            "templates": {"row": [{"set_value": "Title"}, {"click": "Save"}]},
            "steps": [
                {"use": "row", "range": [3, 10], "values": ["Draft {n}"],
                 "checkpoint": {"every": 3, "text": "Draft {n}"}},
                {"tool": "form", "args": {"fields": {"Name": "Ada", "Title": "Draft"}, "submit": "Save"}},
                {"fill_form": {"fields": [{"label": "Name", "value": "Lin"}]}},
                {"click": "Next"},
            ],
            "done_when": [{"text": "Done"}],
        }
        # 8 * 2 writes + two intermediate checks + 3 form actions + 1 field + 1 click
        self.assertEqual(runner.native_step_count(plan), 23)
        reply = native_receipt()
        batch = reply["_meta"]["godspeed/batch"]
        del batch["steps"]
        batch.update(total_steps=23, observation="omitted", step_summary={"completed": 23, "verified": 11})
        self.assertTrue(runner.verified("native", reply, None, plan))
        plan["steps"][0]["range"] = [3, 9]
        self.assertFalse(runner.verified("native", reply, None, plan))

    def test_verified_browser_report_matches_every_requested_wait_and_cleanup(self):
        plan = {"steps": [{"action": "open"}, {"action": "wait_for", "text": "Ready"},
                          {"action": "click", "label": "Save"}, {"action": "wait_for", "text": "Saved"},
                          {"action": "close_tab"}]}
        reply = browser_receipt()
        progress = reply["structuredContent"]
        progress.update(planned_steps=5, completed_steps=5, passed_checks=[2, 4])
        self.assertTrue(runner.verified("ardia", reply, 4, plan))
        for checks in [[4], [1, 4], [2, 3, 4], [4, 2], [2, 4, 5], [2.0, 4]]:
            progress["passed_checks"] = checks
            self.assertFalse(runner.verified("ardia", reply, 4, plan), checks)

    def test_saved_group_respects_job_and_step_reconciliation(self):
        apps = ["Notes", "Finder"]
        plans = [{"app":app,"steps":[{"click":"One"},{"click":"Two"}]} for app in apps]
        for level in ("job","step"):
            for hint in ({"reconcile":"Inspect first"},{"safe_retry":"reconcile_first"}):
                with self.subTest(level=level,hint=hint):
                    jobs = [{"app":app,"is_error":False,"metadata":native_receipt()["_meta"],
                             "delivery_state":"verified"} for app in apps]
                    target = jobs[1] if level == "job" else jobs[1]["metadata"]["godspeed/batch"]["steps"][1]
                    target.update(hint)
                    reply = {"isError":False,"_meta":{"godspeed/delivery_state":"verified"},
                             "structuredContent":{"jobs":jobs}}
                    self.assertFalse(runner.verified("native_parallel",reply,apps,{"jobs":plans}))
                    first, second = runner.group_recovery(reply,plans)
                    self.assertTrue(first["verified"])
                    self.assertEqual(second["safe_retry"],"reconcile_first")
                    if level == "step":
                        self.assertEqual(second.get("inspect_step"),2)

    def test_parallel_compares_each_submitted_plan_and_rejects_duplicate_targets(self):
        jobs = [{"app": app, "is_error": False, "metadata": native_receipt()["_meta"], "delivery_state": "verified"}
                for app in ("Notes", "Finder")]
        reply = {"isError": False, "_meta":{"godspeed/delivery_state": "verified"}, "structuredContent": {"jobs": jobs}}
        plan = {"jobs": [{"app": app, "steps": [{"click": "One"}, {"click": "Two"}]} for app in ("Notes", "Finder")]}
        self.assertTrue(runner.verified("native_parallel", reply, ["Notes", "Finder"], plan))
        plan["jobs"][1]["steps"].pop()
        self.assertFalse(runner.verified("native_parallel", reply, ["Notes", "Finder"], plan))
        jobs[1]["app"] = "Notes"
        self.assertFalse(runner.verified("native_parallel", reply, ["Notes", "Notes"]))

    def test_bad_receipts_cannot_be_promoted_or_crash_the_checker(self):
        for value in [None, [], {"isError": "false"}, {"isError": False, "_meta": [], "structuredContent": []},
                      {"isError": False, "_meta": {"godspeed/delivery_state": "verified", "godspeed/batch": []}}]:
            for route, expected in [("native", None), ("native_parallel", ["Notes", "Finder"]), ("ardia", 2)]:
                self.assertFalse(runner.verified(route, value, expected))
        reply = native_receipt()
        reply["error"] = {"message": "failed"}
        self.assertFalse(runner.verified("native", reply, None))
        reply = native_receipt()
        reply["_meta"]["godspeed/safe_retry"] = "reconcile_first"
        self.assertFalse(runner.verified("native", reply, None))

    def test_late_driver_evidence_is_retained_without_claiming_success(self):
        from contextlib import redirect_stdout
        from io import StringIO
        from unittest.mock import MagicMock, patch
        plan = {"ardia":{"steps":[{"action":"open"},{"action":"wait_for","text":"Saved"},{"action":"close_tab"}]}}
        partial = {"isError":True,"structuredContent":{"status":"interrupted","cleanup_confirmed":True}}
        for first, late, forced in [(subprocess.TimeoutExpired("driver",1),browser_receipt(),False),
                                     (InterruptedError(),partial,False),
                                     (subprocess.TimeoutExpired("driver",1),None,True)]:
            with self.subTest(forced=forced, late=late):
                driver = MagicMock(returncode=0 if not forced else -9)
                driver.__enter__.return_value = driver
                cleanup = [subprocess.TimeoutExpired("driver",23)] if forced else []
                driver.communicate.side_effect = [first,*cleanup,(json.dumps(late) if late else '{"partial"', "private error")]
                output = StringIO()
                with patch.object(sys,"argv",["runner","plan.json"]), patch.object(Path,"read_text",return_value=json.dumps(plan)), \
                        patch.object(runner.subprocess,"Popen",return_value=driver) as launch, \
                        patch.object(runner.signal,"signal"), redirect_stdout(output):
                    self.assertEqual(runner.main(),1)
                result = json.loads(output.getvalue())
                self.assertEqual(result["status"],"outcome_unknown")
                self.assertFalse(result["verified"])
                self.assertEqual(result["safe_retry"],"reconcile_first")
                self.assertEqual(result.get("late_receipt"),late)
                self.assertEqual(result["stop_reason"],"timeout" if isinstance(first,subprocess.TimeoutExpired) else "cancelled")
                self.assertNotIn("private error",output.getvalue())
                self.assertEqual(driver.kill.call_count,int(forced))
                driver.terminate.assert_called_once()
                launch.assert_called_once()

    def test_timeout_does_not_leave_a_late_writer_or_report_a_false_success(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            driver = root / "slow"
            driver.write_text("""#!/usr/bin/python3
import pathlib, signal, sys, time
directory = pathlib.Path(__file__).parent
def stopped(sig, frame):
    (directory / "stopped").touch()
    sys.exit(0)
signal.signal(signal.SIGTERM, stopped)
(directory / "started").touch()
time.sleep(2)
(directory / "late").touch()
""")
            driver.chmod(0o700)
            args = root / "plan.json"
            args.write_text(json.dumps({"native":{"app":"Fixture","steps":[{"click":"Save"}],"done_when":{"text":"Saved"}}}))
            process = subprocess.run([sys.executable,RUNNER,str(args),"--native-driver",str(driver),"--timeout","0.5"],
                                     capture_output=True,text=True,timeout=4)
            self.assertEqual(process.returncode,1)
            receipt = json.loads(process.stdout)
            self.assertFalse(receipt["verified"])
            self.assertEqual(receipt["status"],"outcome_unknown")
            self.assertTrue((root/"started").exists())
            self.assertTrue((root/"stopped").exists())
            self.assertFalse((root/"late").exists())


if __name__ == "__main__":
    unittest.main()
