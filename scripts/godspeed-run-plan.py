#!/usr/bin/env python3
"""Execute a saved local GODSPEED plan and print a verified receipt."""

import argparse
import json
import math
import os
import re
from pathlib import Path
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory


ROOT = Path(__file__).resolve().parents[1]


def parse_document(raw):
    """Reject ambiguous targets and evidence before JSON decoding can discard them."""
    def unique_fields(pairs):
        fields = dict(pairs)
        if len(fields) != len(pairs):
            raise ValueError("Duplicate JSON field. Provide one value per field.")
        return fields

    def finite_number(token):
        number = float(token)
        if not math.isfinite(number):
            raise ValueError("JSON numbers must be finite.")
        return number

    try:
        return json.loads(raw, object_pairs_hook=unique_fields,
                          parse_constant=finite_number, parse_float=finite_number)
    except RecursionError as error:
        raise ValueError("JSON nesting exceeds the supported depth.") from error


def _numeric_control_id(value):
    """Cover Swift elementIndexText, including # indexes and numeric strings."""
    if not isinstance(value, str):
        return type(value) in (int, float)
    token = value.strip().lower()
    if token.isdigit() or re.fullmatch(r"#+[+-]?[0-9]+", token):
        return True
    if token.endswith("px"):
        token = token[:-2]
    if "_" in token:
        return False
    try:
        number = float.fromhex(token) if token.lstrip("+-").startswith("0x") else float(token)
    except (ValueError, OverflowError):
        return False
    return 0 <= number < 1e15 and number.is_integer()


def validate_saved_target(job):
    """Saved jobs acquire a fresh window and address controls by name within that app."""
    if job.get("pin_window", True) is not True or job.get("foreground", False) is not False:
        raise ValueError("Saved native jobs require background delivery in one pinned window.")
    stale = {"window_id", "windowId", "windowID", "ref", "element_index", "elementIndex",
             "element_id", "elementId", "element_number", "index", "idx", "x", "y", "pos_x", "pos_y"}
    clicks = {"click", "tap", "left_click", "press_button", "double_click", "doubleclick",
              "right_click", "rightclick"}
    typing = {"type_text", "write", "input", "enter_text", "type"}
    keyboard = {"press_key", "key", "press", "keypress", "hotkey", "shortcut", "key_press", "send_key"}
    menus = {"press_menu", "menu", "menu_item", "select_menu", "click_menu"}
    shorthand = clicks | typing | keyboard | menus | {"drag", "set_value", "set", "fill", "form", "fill_form",
                 "scroll", "wait_for", "wait", "wait_until", "wait_for_window", "sleep", "pause"}
    # Swift also merges these shorthand objects into the argument scope.
    # Their contents are not necessarily control labels (e.g. open paths).
    scoped_commands = shorthand | {
        "hover", "gesture", "scroll_into_view", "select_text", "secondary_action",
        "perform_secondary_action", "query", "find", "search", "get_app_state",
        "state", "look", "observe", "read", "open", "save_as", "clipboard",
        "teach", "handoff", "local_decision", "list_apps", "apps", "browser",
    }
    names = {"element", "target", "name", "element_name", "visible_name"}

    # Match Swift ArgumentNormalizer.appAliases before the driver can
    # resolve a different application inside a pinned job.
    app_keys = ("app", "application", "app_name", "appName", "application_name",
                "bundle_id", "bundleId", "target_app", "program")

    def validate_scope(scope, location):
        if not isinstance(scope, dict):
            raise ValueError(f"{location} requires an argument object.")
        for flag in ("web", "browser"):
            value = scope.get(flag, False)
            if value is not False and not (isinstance(value, str) and value.strip().lower() == "false"):
                raise ValueError(f"{location} cannot request browser delivery in a saved native plan.")
        if "tab_id" in scope or "tabId" in scope:
            raise ValueError(f"{location} cannot target a browser tab in a saved native plan.")
        numeric_target = any(type(scope.get(key)) in (int, float) for key in names)
        numeric_id = _numeric_control_id(scope.get("id"))
        if (any(scope[key] != job["app"] for key in app_keys if key in scope)
                or stale.intersection(scope)
                or scope.get("foreground", False) is not False or numeric_target or numeric_id):
            raise ValueError(f"{location} must use named controls in the saved app. "
                             "Use a fresh interactive observation for a specific window or reference.")

    validate_scope(job, "Saved job")
    for number, step in enumerate(job["steps"], 1):
        location = f"Step {number}"
        validate_scope(step, location)
        # Inspect only argument envelopes. Form field names and values are user data.
        if "args" in step and "arguments" in step:
            raise ValueError(f"{location} needs one set of arguments.")
        nested = step.get("args", step.get("arguments", {}))
        validate_scope(nested, location)
        scopes = [nested, {k:v for k,v in step.items() if k not in ("args","arguments","tool","name")}]
        tool = next((step[k] for k in ("tool","name","action") if isinstance(step.get(k),str)), None)
        if tool is None and isinstance(step.get("type"), str):
            sys.path.insert(0, str(ROOT))
            try:
                from integrations.ardia.godspeed_workflow import native_type_selector
            except ImportError as error:
                raise ValueError("The native type validator is unavailable.") from error
            finally:
                sys.path.pop(0)
            if native_type_selector(step["type"]):
                tool = step["type"]
        commands = [key for key in step if key.strip().lower() in scoped_commands]
        for key in commands:
            if isinstance(step[key], dict):
                validate_scope(step[key], location)
        if not tool:
            if len(commands) > 1:
                raise ValueError(f"{location} has multiple shorthand commands. Use one action per step.")
            if commands:
                key = commands[0]
                tool = key.strip().lower()
                value = step[key]
                scopes[1].pop(key, None)
                if isinstance(value, dict):
                    scopes.append(value)
                elif isinstance(value, str):
                    field = "key" if tool in keyboard else "text" if tool in typing else "label"
                    if tool in menus or tool in ("open", "save_as"):
                        field = "path"
                    scopes.append({field:value})

        # Swift merges nested, outer and shorthand arguments. Check collisions
        # first, comparing JSON types even inside a form (true is not 1).
        merged = {}
        for scope in scopes:
            for key, value in scope.items():
                if key in merged and json.dumps(merged[key], sort_keys=True) != json.dumps(value, sort_keys=True):
                    raise ValueError(f"{location} has conflicting argument values.")
                merged[key] = value
        kind = str(tool).strip().lower()
        # Match BatchTool routing before a sibling job can send input.
        browser_only = ("browser", "select", "check", "uncheck", "go", "goto", "navigate",
                        "back", "forward", "reload", "tabs", "use_tab", "close_tab", "upload",
                        "peek", "outline", "frames")
        control_conditions = ("appears", "disappears", "value_changed", "value_equals", "enabled",
                              "disabled", "selected", "unselected", "checked", "unchecked")
        if (kind in browser_only
                or (kind == "wait_for" and merged.get("condition") not in control_conditions)
                or ("action" in merged and ("url" in merged or "urls" in merged))):
            raise ValueError(f"{location} requires a browser route. Use an Ardia plan for browser steps.")
        # Swift expands drag points from pairs, strings and coordinate
        # aliases. Scope these keys to drag because set_value uses "to".
        if kind == "drag" and not merged.keys().isdisjoint({
                "from_index", "to_index", "from_x", "from_y", "to_x", "to_y",
                "x1", "y1", "x2", "y2", "start_x", "start_y", "end_x", "end_y",
                "from", "start", "to", "end"}):
            raise ValueError(f"{location} needs named drag targets in a saved plan.")
        if kind in menus or kind in ("form", "fill_form") or (kind == "fill" and "fields" in merged):
            sys.path.insert(0, str(ROOT))
            try:
                from integrations.ardia.godspeed_workflow import validate_native_form, validate_native_menu
            except ImportError as error:
                raise ValueError("The native argument validator is unavailable.") from error
            finally:
                sys.path.pop(0)
            if kind in menus:
                validate_native_menu(merged)
            else:
                validate_native_form(merged, location)
        if kind in keyboard:
            aliases = ("key", "keys", "shortcut", "combo", "hotkey", "combination",
                       "keystroke", "press", "keypress", "key_combo", "key_combination")
            if len({json.dumps(merged[key], sort_keys=True) for key in aliases if key in merged}) > 1:
                raise ValueError("A native key press specifies conflicting shortcuts.")
        if kind in typing:
            text_keys = ("text", "content", "value", "input", "string", "message", "body")
            if len({json.dumps(merged[key], sort_keys=True) for key in text_keys if key in merged}) > 1:
                raise ValueError("A native typing step specifies conflicting text.")
        if kind in ("set_value", "set") or (kind == "fill" and "fields" not in merged):
            # Swift accepts these aliases for one value. An empty string is an
            # intentional clear, and JSON booleans must not compare equal to 0 or 1.
            value_keys = ("value", "text", "content", "new_value", "newValue", "to")
            if len({json.dumps(merged[key], sort_keys=True) for key in value_keys if key in merged}) > 1:
                raise ValueError("A native field edit specifies conflicting values.")
        if kind in clicks or (kind in shorthand and "fields" not in merged):
            # Swift treats text as the click label but as content for edits.
            keys = names | ({"label", "text", "id"} if kind in clicks else {"label"})
            # Match Swift applyClickFlags: other button names are labels.
            if kind in clicks and "button" in merged:
                button = str(merged["button"]).strip(" 	").lower()
                if button not in ("left", "right", "middle"):
                    keys.add("button")
                elif str(merged.get("mouse_button", button)).strip(" 	").lower() != button:
                    raise ValueError(f"{location} specifies conflicting mouse buttons.")
            labels = [merged[k] for k in keys if k in merged]
            if labels and any(label != labels[0] for label in labels[1:]):
                raise ValueError(f"{location} specifies different control labels.")


def _valid_checkpoint_timeout(value):
    # Match native wait parsing without Python's boolean, whitespace or
    # digit-separator coercions. Swift clamps finite values at execution.
    if type(value) not in (int, float, str):
        return False
    if isinstance(value, str) and not re.fullmatch(
            r"[+-]?(?:[0-9]+(?:[.][0-9]*)?|[.][0-9]+)(?:[eE][+-]?[0-9]+)?", value):
        return False
    try:
        return math.isfinite(float(value))
    except (ValueError, OverflowError):
        return False


def validate_templates(job, limit):
    """Match BatchTool.expandTemplates without expanding or logging field values."""
    definitions = job.get("templates", {})
    if not isinstance(definitions, dict) or ("templates" in job and not 1 <= len(definitions) <= 40):
        raise ValueError("Provide 1 to 40 named native templates.")
    required = {}
    for name, commands in definitions.items():
        if not name.strip() or not isinstance(commands, list) or not 1 <= len(commands) <= 40:
            raise ValueError("Each template needs a name and 1 to 40 actions.")
        required[name] = 0
        for command in commands:
            if not isinstance(command, dict) or len(command) != 1:
                raise ValueError("Each template action must specify one control.")
            tool, label = next(iter(command.items()))
            if tool not in ("click", "set_value") or not isinstance(label, str) or not label.strip():
                raise ValueError("Template actions require a named click or set_value.")
            if tool == "set_value":
                required[name] += 1
    for number, step in enumerate(job["steps"], 1):
        if "use" not in step:
            continue
        name, values = step["use"], step.get("values")
        if (set(step) - {"use", "values", "range", "checkpoint"}
                or not isinstance(name, str) or name not in required
                or not isinstance(values, list) or len(values) != required[name]
                or not all(isinstance(value, str) for value in values)):
            raise ValueError(f"Step {number} needs a known template and one string per field write.")
        if "checkpoint" in step:
            check = step["checkpoint"]
            if (not isinstance(check, dict) or set(check) - {"every", "text", "timeout_ms"}
                    or "range" not in step or not isinstance(check.get("text"), str) or not check["text"].strip()
                    or type(check.get("every")) not in (int, float) or not 1 <= check["every"] <= limit):
                raise ValueError(f"Step {number} needs a ranged checkpoint with a valid interval and text.")
            if "timeout_ms" in check and not _valid_checkpoint_timeout(check["timeout_ms"]):
                raise ValueError(f"Step {number} needs a finite checkpoint timeout in milliseconds.")


def _normalized_form(step):
    """Keep the saved plan and Swift macro parser on the same form spelling."""
    for selector in ("tool", "name", "action", "type"):
        raw = step.get(selector)
        if isinstance(raw, str):
            kind = raw.strip().lower()
            if kind in ("form", "fill_form", "fill"):
                return {**step, selector:kind}
            return step
    for key, value in step.items():
        kind = key.strip().lower()
        if kind in ("form", "fill_form", "fill") and isinstance(value, dict):
            # Swift treats shorthand fill as a single set_value alias. Use
            # the explicit form macro when the caller supplied a field map.
            if kind == "fill" and "fields" in value:
                kind = "form"
            if kind != key:
                return {kind if k == key else k:v for k,v in step.items()}
    return step


def _last_browser_work(steps):
    for n in range(len(steps), 0, -1):
        if str(steps[n - 1].get("action", "")).strip().lower() != "close_tab":
            return n
    return None


def prepare(plan, native_driver, ardia_adapter):
    if not isinstance(plan, dict) or set(plan) not in ({"native"}, {"ardia"}):
        raise ValueError("Provide one saved plan under native or ardia.")
    route, arguments = next(iter(plan.items()))
    if not isinstance(arguments, dict):
        raise ValueError("The plan arguments must be a JSON object.")

    if route == "ardia":
        steps = arguments.get("steps")
        if not isinstance(steps, list) or not all(isinstance(step, dict) for step in steps):
            raise ValueError("The Ardia plan needs browser steps.")
        if len(steps) > 120:
            raise ValueError("An Ardia replay accepts at most 120 steps including checks and cleanup.")
        # Reuse the adapter's pure command planner. A saved replay starts a
        # new session, so only text and URL checks can refer to its document.
        sys.path.insert(0, str(ROOT))
        try:
            from integrations.ardia.godspeed_ardia import compile_batch_steps
        except ImportError as error:
            raise ValueError("The browser check validator is unavailable.") from error
        finally:
            sys.path.pop(0)
        if set(arguments) - {"steps","compact","extended"}:
            raise ValueError("Unsupported saved browser options.")
        _, _, _, ends_with_check = compile_batch_steps(steps, isolated=True)
        final = _last_browser_work(steps)
        if final is None or not ends_with_check:
            raise ValueError("The final Ardia work step must be a wait_for verification.")
        return route, [sys.executable, str(ardia_adapter), "--args-file"], {
            **arguments, "extended": True, "compact": True,
        }, final

    def checked_job(job):
        if (not isinstance(job, dict) or not isinstance(job.get("app"), str) or not job["app"].strip()
                or not isinstance(job.get("steps"), list) or not job["steps"] or not job.get("done_when")):
            raise ValueError("Each native job needs an app, explicit steps, and a done_when check.")
        if {"inspect_plan", "inspect_resume", "resume", "resume_plan"}.intersection(job):
            raise ValueError("A saved execution requires fresh steps. Inspect or resume checkpoints separately.")
        validate_saved_target(job)
        job = dict(job, steps=[_normalized_form(step) for step in job["steps"]])
        extended = job.get("extended", False)
        if type(extended) is not bool or (extended and not job.get("templates")):
            raise ValueError("Extended native jobs require a template plan and a boolean extended flag.")
        limit = 120 if extended else 40
        validate_templates(job, limit)
        if not 1 <= native_step_count(job) <= limit:
            raise ValueError(f"Check the native steps and templates. This job allows 1 to {limit} expanded steps.")
        return {**job, "strict_background": True, "pin_window": True, "compact": True, "return_state": False}

    if "jobs" in arguments:
        jobs = arguments["jobs"]
        if set(arguments) != {"jobs"} or not isinstance(jobs, list) or len(jobs) not in (2, 3):
            raise ValueError("A parallel native plan needs two or three jobs.")
        checked = [checked_job(job) for job in jobs]
        if len({job["app"].strip().casefold() for job in checked}) != len(checked):
            raise ValueError("Parallel jobs need distinct app targets.")
        return "native_parallel", [str(native_driver), "call", "parallel_batches", "--args-file"], {
            "jobs": checked,
        }, [job.get("app") for job in jobs]
    return route, [str(native_driver), "call", "batch", "--args-file"], checked_job(arguments), None


def native_step_count(job):
    """Count expanded rows without executing a second plan or touching the app."""
    count = 0
    templates = job.get("templates", {})
    if not isinstance(templates, dict) or len(templates) > 40 or len(job["steps"]) > 40:
        return 0
    for step in job["steps"]:
        if not isinstance(step, dict):
            return 0
        if "use" in step:
            if not isinstance(step["use"], str) or not isinstance(step.get("checkpoint", {}), dict):
                return 0
            if "checkpoint" in step and ("range" not in step or "every" not in step["checkpoint"]):
                return 0
            commands = templates.get(step["use"])
            bounds = step.get("range", [1, 1])
            every = step.get("checkpoint", {}).get("every", 1)
            if (not isinstance(commands, list) or not 1 <= len(commands) <= 40 or not isinstance(bounds, list)
                    or len(bounds) != 2 or not all(type(n) in (int, float) and -(2**31) <= n < 2**31
                                                   and n == int(n) for n in bounds + [every])
                    or every <= 0 or bounds[1] < bounds[0]):
                return 0
            repetitions = int(bounds[1] - bounds[0]) + 1
            count += repetitions * len(commands)
            if "checkpoint" in step:
                count += repetitions // int(every)
            continue
        # The native form macro is one write per field and an optional submit.
        step = _normalized_form(step)
        nested = step.get("args", step.get("arguments", {}))
        if not isinstance(nested, dict):
            return 0
        args = {**nested, **step}
        kind = step.get("tool") or step.get("name") or step.get("action") or step.get("type")
        if not kind:
            for name in ("form", "fill_form", "fill"):
                if isinstance(step.get(name), dict):
                    kind, args = name, {**args, **step[name]}
                    break
        if str(kind).lower() in ("form", "fill_form", "fill") and "fields" in args:
            fields = args["fields"]
            if not isinstance(fields, (dict, list)) or not fields:
                return 0
            count += len(fields) + int(isinstance(args.get("submit"), str) and bool(args["submit"]))
        else:
            count += 1
    return count


def delivery_matches(metadata, accepted):
    return (isinstance(metadata, dict) and "godspeed/plan" not in metadata
            and metadata.get("godspeed/delivery_state") in accepted
            and metadata.get("godspeed/safe_retry", "do_not_retry") == "do_not_retry"
            and not metadata.get("godspeed/error_code") and not metadata.get("godspeed/reconcile"))


def has_failure(record):
    """Completed action counts cannot cancel a failed check or a recovery request."""
    return any(record.get(key) is not None
               for key in ("error", "failed_step", "failed_check", "stop", "recovery"))


def native_verified(metadata, job=None):
    if not delivery_matches(metadata, ("verified",)) or (job is not None and not _native_scope_matches(metadata, job)):
        return False
    batch = metadata.get("godspeed/batch")
    if (not isinstance(batch, dict) or batch.get("completion") != "verified"
            or has_failure(batch)
            or type(batch.get("not_run")) is not int or batch["not_run"] != 0
            or batch.get("observation") not in ("returned", "omitted", "unavailable")
            or "original_step_numbers" in batch or "original_total_steps" in batch):
        return False
    total = batch.get("total_steps")
    if type(total) is not int or not 1 <= total <= 120 or (job is not None and native_step_count(job) != total):
        return False
    if "step_summary" in batch:
        summary = batch["step_summary"]
        return ("steps" not in batch and isinstance(summary, dict) and type(summary.get("completed")) is int
                and summary["completed"] == total and type(summary.get("verified")) is int
                and 0 <= summary["verified"] <= total)
    rows = batch.get("steps")
    return (isinstance(rows, list) and len(rows) == total and all(
        isinstance(row, dict) and type(row.get("n")) is int and row["n"] == n
        and row.get("status") == "ok" and row.get("delivery_state") in ("acknowledged", "verified")
        and row.get("safe_retry", "do_not_retry") == "do_not_retry" and not row.get("reconcile")
        and row.get("failure_code") is None
        and row.get("observation") is None and row.get("click_verdict") in (None, "effect_seen")
        for n, row in enumerate(rows, 1)))


def _unchecked_browser_writes(steps):
    """A wait covers only preceding writes since the last explicit document change."""
    pending, unchecked = [], []
    for n, step in enumerate(steps, 1):
        action = str(step.get("action", "")).strip().lower()
        if action in ("open", "close_tab", "go", "back", "forward", "reload"):
            unchecked.extend(pending)
            pending.clear()
        elif action == "wait_for":
            pending.clear()
        elif action in ("click", "type", "fill_field", "key", "select", "check", "uncheck", "drag", "upload"):
            pending.append(n)
    return unchecked + pending


def _browser_steps_complete(progress, expected, arguments):
    """Check all submitted actions and waits independently of session cleanup."""
    planned = progress.get("planned_steps")
    checks = progress.get("passed_checks")
    if (progress.get("status") != "completed"
            or type(planned) is not int or not 1 <= planned <= 120
            or type(progress.get("completed_steps")) is not int or planned != progress["completed_steps"]
            or type(progress.get("not_started_steps", 0)) is not int or progress.get("not_started_steps", 0) != 0
            or type(expected) is not int
            or not isinstance(checks, list) or not checks or checks[-1] != expected
            or not all(type(n) is int and 1 <= n <= planned for n in checks) or checks != sorted(set(checks))):
        return False
    if arguments is None:
        return True
    steps = arguments["steps"]
    return planned == len(steps) and checks == [
        n for n, step in enumerate(steps, 1) if str(step.get("action", "")).strip().lower() == "wait_for"
    ]


def verified(route, receipt, expected, arguments=None):
    if not isinstance(receipt, dict) or receipt.get("isError") is not False or has_failure(receipt):
        return False
    metadata = receipt.get("_meta")
    if route == "native":
        return native_verified(metadata, arguments)
    progress = receipt.get("structuredContent")
    if not isinstance(progress, dict) or has_failure(progress):
        return False
    if route == "ardia":
        # Older Ardia adapters emitted only structured progress. If delivery is
        # present, a conflicting envelope cannot be overridden by a successful wait.
        if "_meta" in receipt and not delivery_matches(metadata, ("acknowledged", "verified")):
            return False
        return (progress.get("cleanup_confirmed") is True
                and progress.get("unchecked_write_steps", []) == []
                and _browser_steps_complete(progress, expected, arguments)
                and (arguments is None or not _unchecked_browser_writes(arguments["steps"])))
    jobs = progress.get("jobs")
    if (route != "native_parallel" or not delivery_matches(metadata, ("verified",))
            or not isinstance(jobs, list) or not 2 <= len(jobs) <= 3 or not isinstance(expected, list)
            or len(jobs) != len(expected) or not all(isinstance(app, str) and app.strip() for app in expected)
            or len(set(app.strip().casefold() for app in expected)) != len(jobs)):
        return False
    return all(isinstance(job, dict) and job.get("app") == expected[i]
               and _job_verified(job, arguments["jobs"][i] if arguments is not None else None)
               for i, job in enumerate(jobs))


def _job_verified(row, plan):
    return (not has_failure(row) and row.get("is_error") is False
            and row.get("safe_retry", "do_not_retry") == "do_not_retry" and not row.get("reconcile")
            and row.get("delivery_state") == "verified" and native_verified(row.get("metadata"), plan))


def _recovery_position(batch, plan):
    """Match the native journal's attempted prefix and next-window refresh rules."""
    recovery = batch.get("recovery")
    total, remaining, rows = batch.get("total_steps"), batch.get("not_run"), batch.get("steps")
    if (type(total) is not int or total != native_step_count(plan)
            or type(remaining) is not int or not 0 <= remaining <= total
            or not isinstance(rows, list) or len(rows) != total - remaining
            or any(key in batch for key in ("original_step_numbers", "original_total_steps", "step_summary"))
            or any(not isinstance(row, dict) or type(row.get("n")) is not int or row["n"] != n
                   for n, row in enumerate(rows, 1))):
        return {}
    # Match the native journal: prioritize unknown delivery, then a known
    # acknowledgement without a confirmed effect. Validate the entire prefix.
    unknown, inspect = [], []
    for row in rows:
        delivery = row.get("delivery_state")
        if delivery not in ("not_sent", "acknowledged", "verified", "outcome_unknown"):
            return {}
        if (delivery == "outcome_unknown" or row.get("observation") == "outcome_unknown"
                or row.get("reconcile") or row.get("safe_retry") == "reconcile_first"):
            unknown.append(row["n"])
        elif (row.get("observation") == "no_effect_seen"
              or row.get("click_verdict") in ("unknown", "no_effect_seen")
              or (delivery == "acknowledged" and (row.get("status") == "failed" or row.get("failure_code")))):
            inspect.append(row["n"])
    if unknown or inspect:
        # Keep the original first-step field for existing callers.
        positions = unknown + inspect
        guidance = {"inspect_step":positions[0]}
        if len(positions) > 1:
            guidance["inspect_steps"] = positions
        return guidance
    if not isinstance(recovery, dict):
        return {}
    step, action = recovery.get("step"), recovery.get("action")
    if type(step) is not int or not 1 <= step <= total:
        return {}
    if (action == "refresh_then_continue" and step == len(rows) + 1
            and batch.get("stop") in ("time_budget", "window_changed")):
        return {"refresh_step":step}
    if step <= len(rows) and action in ("inspect_result", "inspect_before_retry", "fix_then_continue"):
        return {"inspect_step":step}
    return {}


def _preflight_refusal(meta, plan):
    """Recognize the single original-index rejection emitted before native execution."""
    if (not isinstance(meta, dict) or meta.get("godspeed/delivery_state") != "not_sent"
            or meta.get("godspeed/safe_retry") != "after_correction" or meta.get("godspeed/reconcile")
            or "godspeed/plan" in meta or meta.get("godspeed/app", plan["app"]) != plan["app"]):
        return None
    batch = meta.get("godspeed/batch")
    if (not isinstance(batch, dict) or batch.get("app", plan["app"]) != plan["app"]
            or batch.get("stop") != "step_failure" or batch.get("completion") != "skipped"
            or "step_summary" in batch):
        return None
    total = native_step_count(plan)
    for key, expected in (("total_steps", total), ("original_total_steps", total), ("not_run", total-1)):
        if type(batch.get(key)) is not int or batch[key] != expected:
            return None
    rows, numbers = batch.get("steps"), batch.get("original_step_numbers")
    if (not isinstance(rows, list) or len(rows) != 1 or not isinstance(rows[0], dict)
            or not isinstance(numbers, list) or len(numbers) != 1 or type(numbers[0]) is not int
            or not 1 <= numbers[0] <= total):
        return None
    row = rows[0]
    if (type(row.get("n")) is not int or row["n"] != numbers[0] or row.get("status") != "failed"
            or row.get("observation") != "not_sent" or row.get("delivery_state") != "not_sent"
            or row.get("safe_retry", "after_correction") != "after_correction"
            or row.get("reconcile") or row.get("click_verdict") is not None):
        return None
    # An indexed refusal can only advise correcting that exact rejected step.
    hint = batch.get("recovery")
    if hint is not None and (not isinstance(hint, dict) or hint.get("action") != "fix_then_continue"
                             or type(hint.get("step")) is not int or hint["step"] != numbers[0]):
        return None
    return {"rejected_step":numbers[0], "not_started_steps":total}


def group_recovery(receipt, plans):
    """Report each independent job by submitted position, without guessing a restart point."""
    rows = receipt.get("structuredContent", {}).get("jobs")
    if (not isinstance(rows, list) or len(rows) != len(plans)
            or any(not isinstance(row, dict) or row.get("app") != plan["app"]
                   for row, plan in zip(rows, plans))):
        return None
    guidance = []
    for number, (row, plan) in enumerate(zip(rows, plans), 1):
        done = _job_verified(row, plan)
        item = {"job":number, "verified":done, "safe_retry":"do_not_retry" if done else "reconcile_first"}
        metadata = row.get("metadata")
        batch = metadata.get("godspeed/batch") if isinstance(metadata, dict) else None
        refusal = _preflight_refusal(metadata, plan)
        if (refusal and row.get("is_error") is True and row.get("delivery_state") == "not_sent"
                and row.get("safe_retry", "after_correction") == "after_correction"
                and not row.get("reconcile")):
            item.update(refusal, safe_retry="after_correction")
        elif not done and isinstance(batch, dict):
            item.update(_recovery_position(batch, plan))
        guidance.append(item)
    return guidance


def _browser_recovery(receipt, steps):
    """Report confirmed waits. Only a consistent bail receipt proves an untouched tail."""
    progress = receipt.get("structuredContent", {})
    status = progress.get("status")
    done = progress.get("completed_steps")
    checks = progress.get("passed_checks")
    total = len(steps)
    if (receipt.get("isError") is not True or status not in ("stopped", "interrupted", "outcome_unknown")
            or type(progress.get("planned_steps")) is not int or progress["planned_steps"] != total
            or type(done) is not int or not 0 <= done <= total or not isinstance(checks, list)
            or any(type(n) is not int for n in checks)
            or checks != [n for n, step in enumerate(steps[:done], 1)
                          if str(step.get("action", "")).strip().lower() == "wait_for"]):
        return None
    evidence = {"completed_steps":done}
    unchecked = _unchecked_browser_writes(steps[:done])
    if unchecked:
        evidence["unchecked_write_steps"] = unchecked
    if checks:
        evidence["last_passed_check"] = checks[-1]
    failed = progress.get("failed_step")
    remaining = progress.get("not_started_steps")
    if status == "stopped":
        if (type(failed) is not int or failed != done + 1 or failed > total
                or type(remaining) is not int or remaining != total - failed):
            return None
        evidence.update(inspect_step=failed, not_started_steps=remaining)
    elif failed is not None or remaining is not None:
        return None
    return evidence


def _native_scope_matches(metadata, plan):
    if not isinstance(metadata, dict) or "godspeed/plan" in metadata:
        return False
    if "godspeed/app" in metadata and metadata["godspeed/app"] != plan.get("app"):
        return False
    if "godspeed/batch" not in metadata:
        return True  # Admission refusal without an execution trace.
    batch = metadata["godspeed/batch"]
    return (isinstance(batch, dict) and batch.get("app", plan.get("app")) == plan.get("app")
            and type(batch.get("total_steps")) is int
            and batch["total_steps"] == native_step_count(plan)
            and "original_step_numbers" not in batch and "original_total_steps" not in batch)


def _discard_unbound(report):
    # A driver's free-form text can combine several jobs and resume tokens.
    report.pop("receipt", None)
    report.pop("late_receipt", None)
    report.update(status="outcome_unknown", safe_retry="reconcile_first",
                  error="Driver evidence did not match the saved plan. Inspect the targets before retrying.")


def attach_recovery(report, route, arguments):
    """Keep normal and late recovery hints tied to the submitted plan."""
    if report["verified"] or route not in ("native", "native_parallel", "ardia"):
        return
    receipt = report.get("receipt", report.get("late_receipt"))
    if receipt is None:
        return
    metadata = receipt.get("_meta", {})
    if "godspeed/plan" in metadata:
        return _discard_unbound(report)
    if route == "ardia":
        progress = receipt.get("structuredContent", {})
        steps = arguments["steps"]
        planned = progress.get("planned_steps", len(steps))
        if type(planned) is not int or planned != len(steps):
            return _discard_unbound(report)
        check = progress.get("failed_check")
        if progress.get("status") == "stopped" and check is not None:
            failed = progress.get("failed_step")
            done = progress.get("completed_steps")
            if (type(check) is not int or type(failed) is not int or type(done) is not int
                    or check != failed or failed != done + 1 or not 1 <= check <= len(steps)
                    or str(steps[check - 1].get("action", "")).strip().lower() != "wait_for"):
                return _discard_unbound(report)
        # A same-length receipt from another plan may have different waits.
        # An interrupted driver may legitimately omit its entire progress trace.
        if progress.get("status") in ("completed", "stopped", "interrupted", "outcome_unknown") and (
                "completed_steps" in progress or "passed_checks" in progress):
            done, passed = progress.get("completed_steps"), progress.get("passed_checks")
            if (type(done) is not int or not 0 <= done <= len(steps)
                    or not isinstance(passed, list) or any(type(n) is not int for n in passed)
                    or passed != [n for n, step in enumerate(steps[:done], 1)
                                  if str(step.get("action", "")).strip().lower() == "wait_for"]):
                return _discard_unbound(report)
        # Older adapters omit this field. Explicit positions must agree
        # with the completed prefix, including its document boundaries.
        if "unchecked_write_steps" in progress:
            claimed = progress["unchecked_write_steps"]
            done = progress.get("completed_steps")
            if (type(done) is not int or not 0 <= done <= len(steps)
                    or not isinstance(claimed, list) or any(type(n) is not int for n in claimed)
                    or claimed != _unchecked_browser_writes(steps[:done])):
                return _discard_unbound(report)
        last_work = _last_browser_work(steps)
        if (not has_failure(receipt) and not has_failure(progress)
                and _browser_steps_complete(progress, last_work, arguments)):
            unchecked = _unchecked_browser_writes(steps)
            if unchecked:
                report["recovery"] = {"unchecked_write_steps":unchecked}
                return
        if ("late_receipt" not in report and report.get("driver_exit_code") == 1
                and receipt.get("isError") is True and progress.get("cleanup_confirmed") is False
                and not has_failure(receipt) and not has_failure(progress)
                and delivery_matches(metadata, ("acknowledged", "verified"))
                and _browser_steps_complete(progress, last_work, arguments)):
            report["safe_retry"] = "do_not_retry"
            report["recovery"] = {"action":"inspect_session_cleanup", "completed_steps":len(steps),
                                  "last_passed_check":last_work}
            return
        evidence = _browser_recovery(receipt, arguments["steps"])
        if evidence is not None:
            report["recovery"] = evidence
        return
    if route == "native_parallel":
        guidance = group_recovery(receipt, arguments["jobs"])
        if guidance is None:
            return _discard_unbound(report)
        report["job_recovery"] = guidance
        for row, plan, item in zip(receipt["structuredContent"]["jobs"], arguments["jobs"], guidance):
            if "rejected_step" in item:
                continue
            if not _native_scope_matches(row.get("metadata", {}), plan):
                return _discard_unbound(report)
        return
    refusal = _preflight_refusal(metadata, arguments)
    if (refusal and receipt.get("isError") is True and report.get("driver_exit_code") == 1
            and "late_receipt" not in report):
        report.update(status="not_sent", safe_retry="after_correction", recovery=refusal)
        return
    if not _native_scope_matches(metadata, arguments):
        return _discard_unbound(report)
    batch = metadata.get("godspeed/batch")
    if isinstance(batch, dict):
        position = _recovery_position(batch, arguments)
        if position:
            report["recovery"] = position


def is_driver_receipt(value):
    """Only return structured tool replies, never arbitrary driver output."""
    return (isinstance(value, dict) and type(value.get("isError")) is bool
            and any(key in value for key in ("content", "_meta", "structuredContent"))
            and isinstance(value.get("content", []), list)
            and isinstance(value.get("_meta", {}), dict)
            and isinstance(value.get("structuredContent", {}), dict))


def confirmed_browser_refusal(receipt, arguments):
    """Only a clean refusal for this complete plan permits retry after correction."""
    meta = receipt.get("_meta", {})
    progress = receipt.get("structuredContent", {})
    total = len(arguments["steps"])
    return (receipt.get("isError") is True and not has_failure(receipt)
            and meta.get("godspeed/delivery_state") == "not_sent"
            and meta.get("godspeed/safe_retry") == "after_correction"
            and not meta.get("godspeed/reconcile") and "godspeed/plan" not in meta
            and progress.get("status") == "not_sent" and not has_failure(progress)
            and type(progress.get("planned_steps")) is int and progress["planned_steps"] == total
            and type(progress.get("completed_steps")) is int and progress["completed_steps"] == 0
            and type(progress.get("not_started_steps", total)) is int
            and progress.get("not_started_steps", total) == total
            and progress.get("unchecked_write_steps", []) == []
            and progress.get("passed_checks") == [] and progress.get("cleanup_confirmed") is True)


def unknown_driver_result(exit_code=None):
    # Driver diagnostics can contain document text, URLs and argument paths.
    report = {"status":"outcome_unknown", "verified":False, "safe_retry":"reconcile_first",
              "error":"No usable driver receipt. Check the target before retrying."}
    if exit_code is not None:
        report["driver_exit_code"] = exit_code
    print(json.dumps(report))
    return 1


class PlanStopped(InterruptedError):
    """Late replies can inform reconciliation but cannot verify an interrupted run."""

    def __init__(self, reason, exit_code, stdout):
        super().__init__("Saved plan stopped. Inspect the result before continuing. No input was replayed.")
        self.report = {"status":"outcome_unknown", "verified":False, "safe_retry":"reconcile_first",
                       "stop_reason":reason, "driver_exit_code":exit_code, "error":str(self)}
        try:
            late = parse_document(stdout)
        except (ValueError, TypeError):
            return
        if is_driver_receipt(late):
            self.report["late_receipt"] = late


class DriverNotStarted(Exception):
    """Only raised before a driver could have acted."""


def execute(command, arguments, timeout):
    try:
        temporary = TemporaryDirectory(prefix="godspeed-plan-")
    except OSError as error:
        raise DriverNotStarted("Could not create the private plan directory.") from error
    with temporary as directory:
        path = Path(directory) / "arguments.json"
        try:
            path.write_text(json.dumps(arguments), encoding="utf-8")
        except (OSError, ValueError) as error:
            raise DriverNotStarted("Could not prepare the private plan file.") from error
        try:
            process = subprocess.Popen(
                command + [str(path)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                env={**os.environ, "OPEN_COMPUTER_USE_MODEL_HELPERS": "0",
                     "OPEN_COMPUTER_USE_BACKGROUND_ONLY": "1", "OPEN_COMPUTER_USE_FOCUS_BORROW": "0",
                     "OPEN_COMPUTER_USE_ALLOW_GLOBAL_POINTER_FALLBACKS": "0"})
        except FileNotFoundError as error:
            raise DriverNotStarted("The configured driver executable was not found.") from error
        except PermissionError as error:
            raise DriverNotStarted("Permission denied while starting the configured driver.") from error
        # Errors after process creation cannot establish that input was never sent.
        with process as child:
            def cancel(sig, frame):
                raise InterruptedError("Saved plan cancelled.")
            handlers = {sig: signal.signal(sig, cancel) for sig in (signal.SIGTERM,signal.SIGINT)}
            try:
                stdout, stderr = child.communicate(timeout=timeout)
            except (subprocess.TimeoutExpired, InterruptedError) as error:
                # The driver owns cleanup of the browser session and cancellation
                # of the specific native request. Never kill the shared app agent.
                for sig in handlers:
                    signal.signal(sig, signal.SIG_IGN)
                child.terminate()
                try:
                    late, _ = child.communicate(timeout=23)
                except subprocess.TimeoutExpired:
                    child.kill()
                    try:
                        late, _ = child.communicate(timeout=1)
                    except subprocess.TimeoutExpired:
                        # Descendants may still hold the pipe open. Let the
                        # context manager close our readers and reap the driver.
                        # A partial stream cannot establish a complete receipt.
                        child.poll()
                        late = None
                reason = "timeout" if isinstance(error, subprocess.TimeoutExpired) else "cancelled"
                raise PlanStopped(reason, child.returncode, late) from error
            finally:
                for sig, prior in handlers.items():
                    signal.signal(sig, prior)
        return child.returncode, stdout, stderr


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("plan", type=Path)
    parser.add_argument("--native-driver", type=Path,
                        default=Path("/Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse"))
    parser.add_argument("--ardia-adapter", type=Path, default=ROOT / "integrations/ardia/godspeed_ardia.py")
    parser.add_argument("--timeout", type=float, help="Overall budget in seconds, excluding bounded cleanup")
    args = parser.parse_args()
    try:
        if args.timeout is not None and (not math.isfinite(args.timeout) or args.timeout <= 0):
            raise ValueError("timeout must be a positive number of seconds.")
        route, command, arguments, expected = prepare(
            parse_document(args.plan.read_text(encoding="utf-8")), args.native_driver, args.ardia_adapter,
        )
    except (OSError, ValueError) as error:
        print(json.dumps({"status": "not_sent", "verified": False, "safe_retry": "after_correction", "error": str(error)}))
        return 2
    try:
        budget = args.timeout
        if budget is None:
            budget = 125
            if route == "ardia":
                # Share deadline accounting with the launcher. Keep native
                # jobs and explicit overrides independent of the browser module.
                sys.path.insert(0, str(ROOT))
                try:
                    from integrations.ardia.godspeed_workflow import timeout_for
                except ImportError as error:
                    raise DriverNotStarted("Browser deadline helper unavailable. Supply --timeout in seconds.") from error
                finally:
                    sys.path.pop(0)
                budget = max(budget, timeout_for("browser_batch", arguments))
        exit_code, stdout, _ = execute(command, arguments, budget)
    except DriverNotStarted as error:
        print(json.dumps({"status":"not_sent", "verified":False, "safe_retry":"after_correction",
                          "error":str(error)}))
        return 2
    except PlanStopped as error:
        attach_recovery(error.report, route, arguments)
        print(json.dumps(error.report))
        return 1
    except (OSError, ValueError):
        return unknown_driver_result()
    try:
        receipt = parse_document(stdout)
        if not is_driver_receipt(receipt):
            return unknown_driver_result(exit_code)
        passed = exit_code == 0 and verified(route, receipt, expected, arguments)
    except (ValueError, AttributeError, TypeError, KeyError, IndexError, OverflowError):
        return unknown_driver_result(exit_code)
    status, retry = "unconfirmed", "reconcile_first"
    if passed:
        status, retry = "verified", "do_not_retry"
    elif route == "ardia" and exit_code == 1 and confirmed_browser_refusal(receipt, arguments):
        status, retry = "not_sent", "after_correction"
    report = {"status":status, "verified":passed, "safe_retry":retry,
              "driver_exit_code":exit_code, "receipt":receipt}
    attach_recovery(report, route, arguments)
    print(json.dumps(report))
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
