"""One ordered execution path per Godspeed MCP connection.

Native stages go through the same app-agent planner as standalone batches.
Ardia alone owns the browser session. Only observations can establish completion.
This module needs no desktop permissions and writes no user payloads to disk.
A session may opt in to host turn invalidation (begin_turn/invalidate_turn);
it is disabled by default and never replays invalidated work.
"""
from collections import deque
from contextlib import suppress
from dataclasses import dataclass, field
import json
import hashlib
import os
import secrets
import select
import threading
import time

MAX_STEPS = 40
MAX_BROWSER_STEPS = 120
MAX_QUEUE = 32
MAX_BYTES = 32 * 1024 * 1024
DELIVERY = {"not_sent", "acknowledged", "outcome_unknown", "verified"}


def refused(reason, *, unknown=False):
    state = "outcome_unknown" if unknown else "not_sent"
    suffix = " Check the target before any retry." if unknown else " Nothing was sent."
    return {"isError": True, "content": [{"type": "text", "text": reason.rstrip() + suffix}],
            "_meta": {"godspeed/delivery_state": state,
                      "godspeed/safe_retry": "reconcile_first" if unknown else "after_correction"}}


def _workflow_issue(result, metadata):
    """Match the live indicator to the same structural evidence shown to the caller."""
    report = metadata["godspeed/workflow"]
    if not isinstance(report, dict) or result.get("structuredContent") != report:
        return "invalid_receipt"
    total = report.get("planned_steps")
    if (report.get("status") != "completed" or type(total) is not int or not 1 <= total <= MAX_STEPS
            or type(report.get("completed_steps")) is not int or report["completed_steps"] != total
            or report.get("failed_step") is not None or report.get("failed_check") is not None
            or report.get("not_started_steps") or report.get("recovery")
            or metadata.get("godspeed/delivery_state") == "outcome_unknown"):
        return "workflow_incomplete"
    completion = report.get("completion")
    if completion == "partial" or (completion != "not_requested" and report.get("unchecked_write_steps")):
        return "check_partial"
    if completion not in ("verified", "observed", "not_requested"):
        return "invalid_receipt"
    return None


def _parallel_step_count(plan):
    """Count the native group's restricted commands without expanding their values."""
    steps, templates = plan.get("steps"), plan.get("templates", {})
    if not isinstance(steps, list) or not 1 <= len(steps) <= 40 or not isinstance(templates, dict):
        return None
    count = 0
    for step in steps:
        if not isinstance(step, dict):
            return None
        if "use" not in step:
            count += 1
            continue
        name = step["use"]
        commands = templates.get(name) if isinstance(name, str) else None
        bounds = step.get("range", [1, 1])
        if (not isinstance(commands, list) or not commands or not isinstance(bounds, list)
                or len(bounds) != 2 or not all(type(v) in (int, float) and -(2**31) <= v < 2**31
                                               and v == int(v) for v in bounds)):
            return None
        repeats = int(bounds[1]) - int(bounds[0]) + 1
        if not 1 <= repeats <= 120:
            return None
        count += repeats * len(commands)
        if "checkpoint" in step:
            check = step["checkpoint"]
            every = check.get("every") if isinstance(check, dict) else None
            if type(every) not in (int, float) or not 1 <= every <= 120 or every != int(every):
                return None
            count += repeats // int(every)
    return count


def _group_matches_request(requested, result):
    """Match the native driver's ordered receipts before exposing any job details."""
    progress = result.get("structuredContent")
    rows = progress.get("jobs") if isinstance(progress, dict) else None
    if rows is None and (result.get("isError") is True or "_rpc_error" in result):
        # Admission errors have no per-app evidence to bind.
        return True
    if (not isinstance(requested, list) or not 2 <= len(requested) <= 3
            or not isinstance(rows, list) or len(rows) != len(requested)):
        return False
    seen = set()
    for plan, row in zip(requested, rows):
        app = plan.get("app") if isinstance(plan, dict) else None
        if (not isinstance(app, str) or not app.strip() or app.strip().casefold() in seen
                or not isinstance(row, dict) or row.get("app") != app):
            return False
        seen.add(app.strip().casefold())
        if result.get("isError") is False:
            metadata = row.get("metadata")
            batch = metadata.get("godspeed/batch") if isinstance(metadata, dict) else None
            total = batch.get("total_steps") if isinstance(batch, dict) else None
            if type(total) is not int or total != _parallel_step_count(plan):
                return False
    return True


def _group_hint_matches(batch):
    """Distinguish a previously attempted action from a next-window refresh."""
    hint = batch.get("recovery")
    if hint is None:
        return True
    if not isinstance(hint, dict):
        return False
    if "step" not in hint:
        return hint.get("action") == "inspect_result"
    total, remaining = batch["total_steps"], batch.get("not_run")
    rows, step, action = batch.get("steps"), hint["step"], hint.get("action")
    if (type(remaining) is not int or not 0 <= remaining <= total
            or type(step) is not int or not 1 <= step <= total
            or not isinstance(rows, list) or len(rows) != total - remaining
            or any(key in batch for key in ("step_summary", "original_step_numbers", "original_total_steps"))):
        return False
    uncertain = inspect = None
    for n, row in enumerate(rows, 1):
        if (not isinstance(row, dict) or type(row.get("n")) is not int or row["n"] != n
                or row.get("delivery_state") not in ("verified", "acknowledged", "not_sent", "outcome_unknown")):
            return False
        if row["delivery_state"] == "outcome_unknown" or row.get("observation") == "outcome_unknown":
            uncertain = uncertain or n
        elif row["delivery_state"] == "acknowledged" and (
                row.get("status") == "failed" or row.get("failure_code") is not None
                or row.get("observation") == "no_effect_seen" or row.get("click_verdict") == "no_effect_seen"):
            inspect = inspect or n
    # Match the native journal's two passes. An unknown delivery takes
    # precedence over an acknowledged action without an observed effect.
    if uncertain is not None:
        return action == "inspect_before_retry" and step == uncertain
    if inspect is not None:
        return action == "inspect_result" and step == inspect
    if action == "refresh_then_continue":
        return step == len(rows) + 1 and batch.get("stop") in ("time_budget", "window_changed")
    return step <= len(rows) and action in ("inspect_result", "inspect_before_retry", "fix_then_continue")


def _group_trace_matches(plan, row, batch):
    total = batch.get("total_steps") if isinstance(batch, dict) else None
    if type(total) is not int or total != _parallel_step_count(plan):
        return False
    if "original_step_numbers" not in batch and "original_total_steps" not in batch:
        return _group_hint_matches(batch)
    # A rejected preflight names the offending original step even though
    # the executor attempted no steps. Use the same rule as mixed workflows.
    if row.get("is_error") is not True or row.get("delivery_state") != "not_sent":
        return False
    stage = Stage(False, first=1, count=total, arguments={"app":plan["app"]})
    record = stage_record(stage, {"isError":True, "_meta":row["metadata"]})
    return "rejected_step" in record


def _bound_group_reply(requested, result):
    if not _group_matches_request(requested, result):
        return refused("Parallel receipts did not match the requested apps or expanded step counts.", unknown=True)
    progress = result.get("structuredContent")
    if result.get("isError") is not True or not isinstance(progress, dict) or not progress.get("jobs"):
        return result

    # A failed job may have no batch receipt at all (for example admission
    # refused). If it does report progress, bind that evidence to its own plan.
    rows, mismatches = [], []
    for number, (plan, row) in enumerate(zip(requested, progress["jobs"]), 1):
        meta = row.get("metadata", {})
        batch = meta.get("godspeed/batch") if isinstance(meta, dict) else None
        if isinstance(meta, dict) and "godspeed/batch" not in meta and row.get("is_error") is not False:
            rows.append(row)
        elif _group_trace_matches(plan, row, batch):
            rows.append(row)
        else:
            mismatches.append(str(number))
            rows.append({"app":plan["app"], "is_error":True, "delivery_state":"outcome_unknown", "metadata":{}})
    if not mismatches:
        return result
    # The driver's text combines all jobs and may contain invalid resume tokens.
    # Preserve only matched structured evidence, without replaying any job.
    reply = refused("Unmatched parallel progress for job(s) " + ", ".join(mismatches)
                    + ". Inspect those targets and retain confirmed sibling results.", unknown=True)
    reply["structuredContent"] = {"jobs":rows}
    return reply


def _parallel_verified(result):
    """The group indicator requires a complete native receipt from every distinct app."""
    meta, report = result.get("_meta"), result.get("structuredContent")
    if (result.get("isError") is not False or not isinstance(meta, dict)
            or meta.get("godspeed/delivery_state") != "verified" or not isinstance(report, dict)):
        return False
    jobs = report.get("jobs")
    if not isinstance(jobs, list) or not 2 <= len(jobs) <= 3:
        return False
    seen = set()
    for row in jobs:
        if not isinstance(row, dict) or row.get("is_error") is not False or row.get("delivery_state") != "verified":
            return False
        app, metadata = row.get("app"), row.get("metadata")
        if not isinstance(app, str) or not app.strip() or app.strip().casefold() in seen:
            return False
        seen.add(app.strip().casefold())
        if (not isinstance(metadata, dict) or metadata.get("godspeed/delivery_state") != "verified"
                or "godspeed/workflow" in metadata or "godspeed/plan" in metadata):
            return False
        batch = metadata.get("godspeed/batch")
        count = batch.get("total_steps") if isinstance(batch, dict) else None
        if type(count) is not int or not 1 <= count <= 120:
            return False
        try:
            record = stage_record(Stage(False, first=1, count=count, checks=1),
                                  {"isError":False, "_meta":metadata})
        except (TypeError, AttributeError, KeyError):
            return False
        if record["status"] != "completed":
            return False
    return True


def _rpc_delivery(error):
    """JSON-RPC errors use unprefixed delivery metadata from the app agent."""
    if isinstance(error, dict):
        if "data" not in error and error.get("code") in (-32700, -32600, -32601, -32602):
            return "not_sent"
        data = error.get("data")
        if isinstance(data, dict) and _consistent_delivery(data) and data["delivery_state"] == "not_sent":
            return "not_sent"
    return "outcome_unknown"


def _handoff_verified(metadata):
    """Accept verified actions or a separately attested, already-satisfied switch."""
    if not isinstance(metadata, dict):
        return False
    metrics = metadata.get("godspeed/handoff")
    # A direct AX read can prove a requested switch state without dispatch.
    # Preserve not_sent for retry/receipt consumers. No other abstention qualifies.
    if isinstance(metrics, dict) and "already_satisfied" in metrics:
        satisfied = metrics["already_satisfied"]
        if type(satisfied) is not int or satisfied not in (0, 1):
            return False
        if satisfied == 1:
            return (metadata.get("godspeed/delivery_state") == "not_sent"
                    and _consistent_delivery(metadata, "godspeed/")
                    and not metadata.get("godspeed/error_code")
                    and all(type(metrics.get(k)) is int and metrics[k] == 0
                            for k in ("verified", "rules", "model", "recipe", "chooser")))
    value = metrics.get("verified") if isinstance(metrics, dict) else None
    return (type(value) is int and value == 1
            and metadata.get("godspeed/delivery_state") == "verified"
            and _consistent_delivery(metadata, "godspeed/")
            and not metadata.get("godspeed/error_code"))


def _browser_batch_issue(result):
    """Distinguish a completed interactive read from partial or interrupted work."""
    meta, report = result.get("_meta"), result.get("structuredContent")
    if (result.get("isError") is not False or not isinstance(report, dict)
            or not isinstance(meta, dict) or not _consistent_delivery(meta, "godspeed/")
            or meta.get("godspeed/delivery_state") == "outcome_unknown"):
        return "browser_incomplete"
    total, done = report.get("planned_steps"), report.get("completed_steps")
    checks = report.get("passed_checks")
    if (report.get("status") != "completed" or type(total) is not int or not 1 <= total <= 120
            or type(done) is not int or done != total or report.get("failed_step") is not None
            or report.get("failed_check") is not None or report.get("not_started_steps", 0) != 0
            or not isinstance(checks, list) or len(checks) > total
            or any(type(n) is not int or not 1 <= n <= total for n in checks)
            or checks != sorted(set(checks))):
        return "browser_incomplete"
    if report.get("cleanup_confirmed", True) is not True:
        return "cleanup_unconfirmed"
    if not isinstance(report.get("unchecked_write_steps", []), list):
        return "browser_incomplete"
    if report.get("unchecked_write_steps"):
        return "check_partial"
    return None


def _browser_plan_record(steps, result):
    writes = [n for n, step in enumerate(steps, 1) if step["action"].strip().lower() not in _BROWSER_READS]
    return stage_record(Stage(True, first=1, count=len(steps), steps=steps, writes=writes), result)


def _browser_failure_matches(args, result):
    report = result.get("structuredContent", {})
    meta = result.get("_meta", {})
    if not isinstance(report, dict) or not isinstance(meta, dict) or not _consistent_delivery(meta, "godspeed/"):
        return False
    state = meta["godspeed/delivery_state"]
    steps = args.get("steps")
    status = report.get("status")
    if not report:
        return state == "not_sent"  # Adapter refused before starting a replay.
    if status == "not_sent":
        total = len(steps) if isinstance(steps, list) else None
        return (state == "not_sent" and type(report.get("planned_steps")) is type(total)
                and report.get("planned_steps") == total and type(report.get("completed_steps")) is int
                and report["completed_steps"] == 0 and report.get("passed_checks") == []
                and report.get("unchecked_write_steps", []) == [] and report.get("failed_step") is None
                and report.get("failed_check") is None and report.get("cleanup_confirmed", True) is True
                and type(report.get("not_started_steps", total)) is type(total)
                and report.get("not_started_steps", total) == total)
    if (not isinstance(steps, list) or not 1 <= len(steps) <= 120
            or not all(isinstance(s, dict) and isinstance(s.get("action"), str) for s in steps)):
        return False
    if status == "completed":
        # A failed cleanup still carries a complete action receipt.
        if args.get("extended") is not True or report.get("cleanup_confirmed") is not False:
            return False
        completed = dict(result, isError=False, structuredContent=dict(report, cleanup_confirmed=True))
        return _bound_browser_reply(args, completed) is completed
    if status not in ("stopped", "interrupted", "outcome_unknown"):
        return False
    if status != "stopped":
        if "failed_step" in report or "not_started_steps" in report:
            return False
        if not any(k in report for k in ("completed_steps", "passed_checks", "unchecked_write_steps")):
            return state == "outcome_unknown" and report.get("planned_steps", len(steps)) == len(steps)
    record = _browser_plan_record(steps, result)
    if status == "stopped":
        return record["status"] == "stopped" and "failed_step" in record
    return "passed_checks" in record


def _browser_output_options(args):
    """Shorten checked forms by default. Never modify a submitted step or infer a check."""
    steps = args.get("steps")
    if "compact" in args or not isinstance(steps, list) or not 1 <= len(steps) <= 120:
        return args
    actions = []
    for step in steps:
        if not isinstance(step, dict) or not isinstance(step.get("action"), str):
            return args
        actions.append(step["action"].strip().lower())
    while actions and actions[-1] == "close_tab":
        actions.pop()
    if actions and actions[-1] == "wait_for" and any(
            action in {"click", "type", "fill_field", "check", "uncheck", "select"} for action in actions):
        return dict(args, compact=True)
    return args


def _bound_browser_reply(args, result):
    """Match standalone replies to the exact submitted logical steps."""
    if isinstance(result, dict) and result.get("isError") is True:
        if _browser_failure_matches(args, result):
            return result
        return refused("Browser failure evidence did not match the submitted plan.", unknown=True)
    steps = args.get("steps")
    if (isinstance(result, dict) and isinstance(steps, list) and steps
            and all(isinstance(step, dict) and isinstance(step.get("action"), str) for step in steps)
            and _browser_batch_issue(result) in (None, "check_partial")):
        report = result["structuredContent"]
        if ((args.get("extended") is not True or report.get("cleanup_confirmed") is True)
                and _browser_plan_record(steps, result)["status"] == "completed"):
            return result
    return refused("The browser reply did not confirm the requested steps, waits or cleanup.", unknown=True)


def describe_failure(tool, reply):
    """Emit bounded categories only. Never return an argument, URL, label or free-form reason."""
    invalid = {"reason":"invalid_receipt", "delivery_state":"outcome_unknown"}
    if not isinstance(reply, dict) or ("result" in reply) == ("error" in reply):
        return invalid
    result = reply.get("result", {})
    error = reply.get("error")
    if "error" in reply and (not isinstance(error, dict) or not error):
        return invalid
    if not isinstance(result, dict) or ("result" in reply and type(result.get("isError")) is not bool):
        return invalid
    metadata = result.get("_meta", {})
    evidence = result.get("structuredContent", {})
    if (not isinstance(metadata, dict) or not isinstance(evidence, dict)
            or not isinstance(result.get("content", []), list)):
        return invalid
    batch = metadata.get("godspeed/batch", {})
    handoff = metadata.get("godspeed/handoff", {})
    if not isinstance(batch, dict) or not isinstance(handoff, dict):
        return invalid
    rows = batch.get("steps", [])
    checks = batch.get("completion")
    if (not isinstance(rows, list) or len(rows) > 120 or any(not isinstance(row, dict) for row in rows)
            or (checks is not None and not isinstance(checks, str))):
        return invalid
    if (tool == "browser_batch" and not error and result.get("isError") is True
            and evidence.get("cleanup_confirmed") is False
            and metadata.get("godspeed/delivery_state") in ("acknowledged", "verified")
            and _browser_batch_issue(dict(result, isError=False)) == "cleanup_unconfirmed"):
        return {"reason":"cleanup_unconfirmed", "delivery_state":metadata["godspeed/delivery_state"]}
    if tool == "browser_batch" and not error and result.get("isError") is False:
        issue = _browser_batch_issue(result)
        return {"reason":issue} if issue else None
    if tool == "parallel_batches" and not error and result.get("isError") is not True:
        return None if _parallel_verified(result) else {"reason":"parallel_incomplete"}
    if result.get("isError") is not True and not error and not batch.get("stop"):
        if tool == "batch" and "godspeed/workflow" in metadata:
            issue = _workflow_issue(result, metadata)
            if issue:
                state = metadata.get("godspeed/delivery_state")
                fields = {"reason":issue}
                if isinstance(state, str) and state in DELIVERY:
                    fields["delivery_state"] = state
                return fields
        if (tool == "batch" and "godspeed/batch" in metadata
                and checks not in ("unmet", "skipped", "weak_evidence")
                and not succeeded(tool, result)):
            return {"reason":"native_incomplete"}
        if tool == "handoff" and not _handoff_verified(metadata):
            fields = {"reason":"unverified_handoff"}
            state = metadata.get("godspeed/delivery_state")
            if isinstance(state, str) and state in DELIVERY and state != "verified":
                fields["delivery_state"] = state
            return fields
        if checks not in {"unmet", "skipped", "weak_evidence"}:
            return None
    state = metadata.get("godspeed/delivery_state")
    code = str(metadata.get("godspeed/error_code") or "").lower()
    if not code and rows:
        code = str(rows[-1].get("failure_code") or "").lower()
    allowed = {"background_unsupported", "window_changed", "stale_ref", "approval_required",
               "action_denied", "permission_denied", "app_not_found", "ambiguous_target",
               "state_unavailable", "stale_state", "cancelled", "timeout", "target_not_found"}
    # Do not classify a failure using page-controlled text. Discard the
    # whole marked block even if its closing delimiter is forged or missing.
    messages = []
    page_present = False
    for entry in result.get("content", [])[:4]:
        if not isinstance(entry, dict) or not isinstance(entry.get("text"), str):
            continue
        excerpt = entry["text"][:1000]
        if "<<<UNTRUSTED_PAGE_CONTENT" in excerpt:
            page_present = True
            continue
        messages.append(excerpt)
    text = " ".join(messages).lower()
    if isinstance(error, dict):
        text = str(error.get("message", ""))[:1000].lower() + " " + text
    if code in allowed:
        reason = code
    elif checks in {"weak_evidence", "unmet"}:
        reason = "check_" + checks
    else:
        rules = (
            ("session_locked", ("mac is locked", "screen is locked", "session is locked", "unlock the mac")),
            ("cancelled", ("cancelled", "canceled", "interrupted")),
            ("timeout", ("timed out", "deadline", "timeout", "time budget")),
            ("window_changed", ("window_changed", "window changed", "window is no longer")),
            ("window_unavailable", ("no window", "no visible window", "no readable window")),
            ("app_not_found", ("appnotfound", "is not running", "app not found")),
            ("stale_ref", ("stale_ref", "after navigation", "expired index")),
            ("tab_unavailable", ("tab_gone", "owned tab", "not owned", "no active tab")),
            ("browser_unavailable", ("ardia is unavailable", "ardia browser adapter is unavailable")),
            ("missing_editable_focus", ("requires a focused editable",)),
            ("ambiguous_control", ("matches several", "ambiguous", "multiple controls", "more than one")),
            ("control_not_found", ("no element labelled", "unknown element_index", "no control", "not_found")),
            ("missing_screenshot", ("screenshot omitted", "include_screenshot")),
            ("background_unsupported", ("background_unsupported", "cannot scroll by whole pages", "strict background")),
            ("accessibility_value", ("axuielementsetattributevalue", "could not verify the requested value")),
            ("permission", ("permission", "accessibility denied")),
            ("invalid_arguments", ("invalidarguments", "unsupported arguments", "missing required", "unsupported batch")),
            ("busy", ("is busy", "at capacity", "queue is full")),
            ("disconnected", ("disconnected", "connection closed", "did not answer", "incomplete reply")),
        )
        reason = next((name for name, needles in rules if any(token in text for token in needles)), None)
        if reason is None and page_present:
            status = evidence.get("status")
            if status in ("interrupted", "outcome_unknown"):
                reason = status
            elif status == "stopped":
                reason = "browser_stopped" if tool == "browser_batch" or "stages" not in evidence else "workflow_stopped"
        if reason is None:
            reason = "check_skipped" if checks == "skipped" else "unverified_handoff" if tool == "handoff" else "tool_error"
    fields = {"reason": reason}
    if error is not None:
        state = _rpc_delivery(error)
    if isinstance(state, str) and state in DELIVERY:
        fields["delivery_state"] = state
    # Native preflight encodes a rejected target as a single failed row
    # at its original index. No action was attempted in that stage.
    total = batch.get("total_steps")
    if (tool == "batch" and state == "not_sent" and type(total) is int and 1 <= total <= 120
            and "original_step_numbers" in batch and batch.get("stop") == "step_failure"
            and batch.get("original_total_steps") == total and len(rows) == 1):
        record = stage_record(Stage(False, first=1, count=total), result)
        if "rejected_step" in record:
            fields["rejected_step"] = record["rejected_step"]
        else:
            fields["delivery_state"] = "outcome_unknown"
        return fields
    planned = evidence.get("planned_steps")
    if type(planned) is int and 1 <= planned <= 120:
        for key, limit in (("rejected_step", planned), ("failed_check", 8)):
            position = evidence.get(key)
            if type(position) is int and 1 <= position <= limit:
                fields[key] = position
    # A recovery hint can refer to an earlier uncertain effect or to a
    # refresh before an untouched step. Neither is the failed action.
    step = evidence.get("failed_step")
    if step is None and isinstance(rows, list):
        step = next((row.get("n") for row in rows if isinstance(row, dict) and row.get("status") == "failed"), None)
    if type(step) is int and 1 <= step <= 120:
        fields["failed_step"] = step
    recovery = batch.get("recovery") or evidence.get("recovery")
    position = recovery.get("step") if isinstance(recovery, dict) else None
    if type(position) is int and 1 <= position <= 120:
        fields["recovery_step"] = position
    return fields


def _local_resume_receipt(receipt, count):
    """Check original journal positions before projecting them into a local stage."""
    numbers = receipt.get("original_step_numbers")
    total = receipt.get("original_total_steps")
    if (type(total) is not int or not count <= total <= 120
            or not isinstance(numbers, list) or len(numbers) != count
            or any(type(n) is not int or not 1 <= n <= total for n in numbers)
            or numbers != sorted(set(numbers))):
        return None
    local = dict(receipt)
    del local["original_step_numbers"], local["original_total_steps"]
    if "steps" in receipt:
        rows = receipt["steps"]
        if (not isinstance(rows, list) or len(rows) != count
                or any(not isinstance(row, dict) or type(row.get("n")) is not int or row["n"] != n
                       for row, n in zip(rows, numbers))):
            return None
        local["steps"] = [dict(row, n=i) for i, row in enumerate(rows, 1)]
    return local


def succeeded(tool, result, *, needs_check=False):
    if not isinstance(result, dict) or result.get("isError") is True:
        return False
    if tool == "browser_batch":
        return _browser_batch_issue(result) is None
    if tool == "parallel_batches":
        return _parallel_verified(result)
    metadata = result.get("_meta") or {}
    if tool == "batch":
        if "godspeed/workflow" in metadata:
            return _workflow_issue(result, metadata) is None
        if metadata.get("godspeed/plan"):
            return True
        receipt = metadata.get("godspeed/batch") or {}
        if "godspeed/batch" in metadata:
            if not isinstance(receipt, dict) or not _consistent_delivery(metadata, "godspeed/"):
                return False
            if metadata.get("godspeed/delivery_state") == "outcome_unknown":
                return False
            count = receipt.get("total_steps")
            if type(count) is not int or not 1 <= count <= 120:
                return False
            if "original_step_numbers" in receipt or "original_total_steps" in receipt:
                local = _local_resume_receipt(receipt, count)
                if local is None:
                    return False
                result = dict(result, _meta={**metadata, "godspeed/batch":local})
            stage = Stage(False, first=1, count=count, checks=int(needs_check))
            return stage_record(stage, result)["status"] == "completed"
        return not needs_check
    if tool == "handoff":
        return result.get("isError") is False and _handoff_verified(metadata)
    return True


def timeout_for(name, arguments):
    """Cover sequential browser waits, CLI overhead and isolated session cleanup."""
    if name == "iphone_batch" and isinstance(arguments.get("steps"), list):
        return min(300, max(120, 20 + len(arguments["steps"]) * 6))
    if name != "browser_batch":
        return 120
    extended = arguments.get("extended") is True
    steps = arguments.get("steps")
    if not isinstance(steps, list) or not 1 <= len(steps) <= (120 if extended else MAX_BROWSER_STEPS):
        return 120
    seconds, commands = 0.0, len(steps)
    for step in steps:
        if not isinstance(step, dict) or not isinstance(step.get("action"), str):
            return 120
        action = step["action"].strip().lower()
        if action in ("open", "go") and step.get("url") and ("timeout" in step or "state" in step):
            commands += 1  # Navigation and its load wait share one logical step.
        elif action not in ("wait", "wait_for"):
            if action in ("location", "info") or (action == "read_text" and step.get("include_link_urls")):
                commands += 1
            continue
        value = step.get("timeout", 10)
        if type(value) not in (int, float) or not 0.001 <= value <= 30000:
            return 120
        seconds += min(30, value / 1000 if value > 100 else value)
    # Mirror the adapter's CLI budget and allow time for process startup,
    # receipt decoding and the isolated driver's 20-second cleanup limit.
    driver = max(36, 12 + seconds)
    if len(steps) > 20:  # adapter switches to JSON-lines transport past 20 steps
        driver += commands
    return max(120, driver + (33 if extended else 12))


@dataclass
class Request:
    ident: object
    params: dict
    size: int
    started: float = field(default_factory=time.monotonic)
    cancel: threading.Event = field(default_factory=threading.Event)
    browser_owner: str = field(default=None, repr=False)
    turn: object = None

    def __post_init__(self):
        self.tool = self.params["name"]
        self.args = self.params.get("arguments") or {}
        self.deadline = self.started + timeout_for(self.tool, self.args)

    def stopped(self):
        if self.cancel.is_set():
            return "Cancelled"
        if time.monotonic() >= self.deadline:
            return "Time budget exhausted"
        return None


def _native_result_valid(result):
    """Match the native driver's text and image tool result contract."""
    if (not isinstance(result, dict) or type(result.get("isError")) is not bool
            or not isinstance(result.get("content"), list)
            or not isinstance(result.get("_meta", {}), dict)
            or not isinstance(result.get("structuredContent", {}), dict)):
        return False
    for part in result["content"]:
        if not isinstance(part, dict):
            return False
        if part.get("type") == "text" and isinstance(part.get("text"), str):
            continue
        if (part.get("type") == "image" and isinstance(part.get("data"), str)
                and isinstance(part.get("mimeType"), str)):
            continue
        return False
    return True


class _BeforeWrite(OSError):
    """The native channel accepted no bytes of this frame."""


class _PartialWrite(OSError):
    """The request was interrupted after a prefix was written to the native pipe."""


class NativeChannel:
    """Only this channel matches replies to the child. Late private replies stay private."""
    def __init__(self, process):
        self.process = process
        self.prefix = "gs-route-" + secrets.token_hex(14) + "-"
        self._counter = 0
        self._waiting = {}
        self._lock = threading.Lock()
        self._writer = threading.Lock()
        self._closed = False
        self._input_retired = False
        self._fd = process.stdin.fileno()
        os.set_blocking(self._fd, False)

    def send(self, packet, end=None, cancelled=None):
        data = (json.dumps(packet, ensure_ascii=False, allow_nan=False, separators=(",", ":"))+"\n").encode()
        if len(data) > MAX_BYTES:
            raise ValueError("Request exceeds the native frame limit.")
        limit = end if end is not None else time.monotonic()+5

        def check():
            if cancelled is not None and cancelled.is_set():
                raise InterruptedError("Cancelled before native dispatch.")
            if self._closed:
                raise BrokenPipeError()
            if time.monotonic() >= limit:
                raise TimeoutError()
        payload = memoryview(data)
        acquired = False
        try:
            while not acquired:
                check()
                acquired = self._writer.acquire(timeout=min(.04, max(0, limit-time.monotonic())))
            while payload:
                check()
                if not select.select([], [self._fd], [], min(.04, max(0,limit-time.monotonic())))[1]:
                    continue
                check()
                # Never transmit a parseable JSON object without its newline.
                # Reserve the final two bytes for one atomic pipe write.
                count = len(payload) if len(payload) <= select.PIPE_BUF else min(65536,len(payload)-2)
                try:
                    written = os.write(self._fd, payload[:count])
                except BlockingIOError:
                    continue
                if written <= 0:
                    raise BrokenPipeError()
                payload = payload[written:]
        except (BrokenPipeError, TimeoutError, InterruptedError) as error:
            if isinstance(error, BrokenPipeError):
                self.disconnect()
                reason = "Native pipe closed"
            elif isinstance(error, TimeoutError):
                reason = "Native write timed out"
            else:
                reason = "Native write cancelled"
            if len(payload) == len(data):
                raise _BeforeWrite(reason + " before dispatch.") from error
            raise _PartialWrite(reason + " after a partial request.") from error
        finally:
            if 0 < len(payload) < len(data):
                # No later frame may be appended to an interrupted prefix.
                self.retire_input()
            if acquired:
                self._writer.release()

    def consume(self, packet):
        ident = packet.get("id")
        if not isinstance(ident, str) or not ident.startswith(self.prefix):
            return False
        with self._lock:
            pending = self._waiting.get(ident)
            if pending is not None and not pending[0].is_set():
                pending[1].append(packet)
                pending[0].set()
        return True

    @property
    def closed(self):
        with self._lock:
            return self._closed

    def disconnect(self):
        with self._lock:
            self._closed = True
            for event, _ in self._waiting.values():
                event.set()

    def retire_input(self):
        """Signal EOF only to this connection's child and wake pending readers."""
        self.disconnect()
        with self._lock:
            if self._input_retired:
                return
            self._input_retired = True
        with suppress(OSError, ValueError):
            self.process.stdin.close()

    def call(self, job, params=None, *, inspection=False):
        if job.stopped():
            return refused(job.stopped() + " before native dispatch.")
        done, box = threading.Event(), []
        with self._lock:
            if self._closed:
                return refused("The native connection is closed.")
            self._counter += 1
            ident = self.prefix + str(self._counter)
            self._waiting[ident] = (done, box)
        try:
            packet = {"jsonrpc":"2.0", "id":ident, "method":"tools/call",
                      "params":params if params is not None else job.params}
            try:
                self.send(packet, min(job.deadline, time.monotonic()+5), job.cancel)
            except _BeforeWrite as error:
                return refused(str(error))
            except _PartialWrite as error:
                return refused(str(error), unknown=not inspection)
            except ValueError:
                return refused("Invalid or oversized native request.")
            except OSError:
                return refused("The native connection closed during dispatch.", unknown=not inspection)
            while not done.is_set():
                reason = job.stopped()
                if reason:
                    # Only the in-flight inner ID reaches the native child. Later
                    # steps and subsequent requests have distinct IDs.
                    try:
                        self.send({"jsonrpc":"2.0","method":"notifications/cancelled",
                                   "params":{"requestId":ident}}, time.monotonic()+.5)
                    except (OSError, ValueError):
                        # A failed cancellation cannot leave the native child
                        # processing later requests on the same connection.
                        self.retire_input()
                    done.wait(.6)
                    if not box:
                        return refused(reason + " during the native request.", unknown=not inspection)
                    break
                done.wait(min(.05, max(0, job.deadline - time.monotonic())))
            if not box:
                return refused("The native connection closed before its reply.", unknown=not inspection)
            reply = box[0]
            if (reply.get("jsonrpc") != "2.0" or "method" in reply
                    or ("error" in reply) == ("result" in reply)):
                return refused("Invalid native response envelope.", unknown=not inspection)
            if "error" in reply:
                error = reply["error"]
                if (not isinstance(error, dict) or type(error.get("code")) is not int
                        or not isinstance(error.get("message"), str)):
                    return refused("Malformed native protocol error.", unknown=not inspection)
                # Preserve native JSON-RPC errors on a passthrough call.
                if params is None:
                    return {"_rpc_error": reply["error"]}
                return refused("The native stage returned a protocol error.", unknown=not inspection)
            result = reply.get("result")
            if not _native_result_valid(result):
                return refused("Incomplete reply from Godspeed.", unknown=not inspection)
            # A reply can wake the waiter at the deadline or arrive while the
            # cancellation notification drains. Preserve actual failure receipts
            # (including recovery tokens), but never release work on a late success.
            reason = job.stopped()
            if reason and result.get("isError") is not True:
                return refused(reason + " before the native reply was accepted.", unknown=not inspection)
            return result
        finally:
            with self._lock:
                self._waiting.pop(ident, None)


def _merge_arguments(inner, outer):
    """JSON booleans and numbers must stay distinct, including inside form fields."""
    for key in inner.keys() & outer.keys():
        if json.dumps(inner[key], sort_keys=True) != json.dumps(outer[key], sort_keys=True):
            raise ValueError("A nested step conflicts with its outer arguments.")
    return {**inner, **outer}


def _payload(step):
    inner = step.get("args", step.get("arguments", {}))
    if not isinstance(inner, dict) or ("args" in step and "arguments" in step):
        raise ValueError("A step needs one set of arguments.")
    top = {k:v for k,v in step.items() if k not in ("args", "arguments")}
    return _merge_arguments(inner, top)


def _web_intent(step):
    """Use one interpretation for discovery and execution of browser steps."""
    intent = None
    for field in ("web", "browser"):
        if field not in step:
            continue
        value = step[field]
        if isinstance(value, str):
            value = {"true":True, "false":False}.get(value.strip().lower())
        if type(value) is not bool or (intent is not None and value != intent):
            raise ValueError("Invalid or conflicting browser routing flags.")
        intent = value
    return intent


def _browser_step(step):
    """Resolve route aliases once, without silently replacing another action."""
    aliases = {"goto":"go", "navigate":"go", "type_text":"type",
               "press_key":"key", "get_app_state":"read", "tap":"click",
               "write":"type", "input":"type", "enter_text":"type"}
    if "tool" in step and "name" in step and step["tool"] != step["name"]:
        raise ValueError("Provide one browser tool name. Use label for the target.")
    actions = set()
    for field in ("tool", "name", "action"):
        if field not in step:
            continue
        value = step[field]
        if not isinstance(value, str) or not value.strip():
            raise ValueError("A browser step needs a nonempty action or tool name.")
        name = value.strip().lower()
        if name != "browser" or field == "action":
            actions.add(aliases.get(name, name))
    if len(actions) > 1:
        raise ValueError("A browser step specifies conflicting actions.")
    if _web_intent(step) is False:
        raise ValueError("A browser step conflicts with its routing flag.")
    payload = {k:v for k,v in step.items() if k not in {"tool","name","web","browser","strict_background"}}
    if actions:
        payload["action"] = actions.pop()
    elif "url" in payload:
        payload["action"] = "open"
    return payload


# Match Swift ArgumentNormalizer.appAliases before inferring an indexed route.
_APP_KEYS = frozenset({"app", "application", "app_name", "appName", "application_name",
                       "bundle_id", "bundleId", "target_app", "program"})


def _app_target(scope):
    target = None
    for key in _APP_KEYS.intersection(scope):
        value = scope[key]
        if not isinstance(value, str) or not value.strip() or (target is not None and value != target):
            raise ValueError("Specify one app per target.")
        target = value
    return target


def _web(step, app=None):
    if not isinstance(step, dict):
        return False
    target = _app_target(step)
    tool = str(step.get("tool") or step.get("name") or "").strip().lower()
    web = _web_intent(step)
    if tool == "browser" or web:
        return True
    if tool in {"go","goto","navigate","check","uncheck","select","back","forward","reload","use_tab",
                "close_tab","upload","tabs","read_text","link_destination","outline","peek"}:
        return True
    if tool in {"", "open"} and ("url" in step or "urls" in step):
        return True
    return not tool and "action" in step and "index" in step and not app and not target


def uses_browser(args):
    if not isinstance(args, dict):
        return False
    plan = args.get("inspect_plan", args)
    if not isinstance(plan, dict):
        return False
    try:
        app = _app_target(plan)
    except ValueError:
        return True  # Route conflicts through preflight before dispatch.
    for key in ("steps", "actions", "calls", "commands", "plan", "sequence", "tool_calls", "tasks", "operations"):
        items = plan.get(key)
        if isinstance(items, list):
            for entry in items:
                if isinstance(entry, dict):
                    try:
                        if _web(_payload(entry), app):
                            return True
                    except ValueError:
                        return True   # never ignore conflicting routing data
    return False


def _checks(raw):
    if raw is None:
        return []
    checks = []
    for item in raw if isinstance(raw, list) else [raw]:
        if not item or not isinstance(item, dict):
            raise ValueError("An Ardia-ended plan needs text or url_contains conditions.")
        for key, value in item.items():
            if key not in {"text", "url_contains"} or not isinstance(value, str) or not value.strip():
                raise ValueError("Use literal text or url_contains for an Ardia-ended plan.")
            if key == "url_contains" and any(char in value for char in "*?[]"):
                raise ValueError("Use a literal URL fragment without wildcards.")
            checks.append({"action":"wait_for", key:value, "timeout":3})
    if len(checks) > 8:
        raise ValueError("A batch takes at most eight final checks.")
    return checks


# Independently check the adapter's inspection against the submitted logical
# actions. New actions require write evidence unless explicitly observational.
_BROWSER_READS = frozenset({
    "read", "read_text", "extract", "links", "outline", "wait", "wait_for", "form", "tabs", "location",
    "info", "link_destination", "value", "screenshot", "control_state", "peek",
})


_NATIVE_READS = frozenset({
    "query", "find", "search", "list_apps", "apps", "get_app_state", "state", "look", "observe",
    "read", "local_decision", "wait_for", "wait", "wait_until", "wait_for_window", "sleep", "pause",
})
_NATIVE_MENUS = frozenset({"press_menu", "menu", "menu_item", "select_menu", "click_menu"})
_NATIVE_KEYS = frozenset({"press_key", "key", "press", "keypress", "hotkey", "shortcut", "key_press", "send_key"})
_NATIVE_TYPING = frozenset({"type_text", "write", "input", "enter_text", "type"})
_NATIVE_CLICKS = frozenset({"click", "tap", "left_click", "press_button", "double_click",
                            "right_click", "doubleclick", "rightclick"})
_NATIVE_WRITES = _NATIVE_CLICKS | _NATIVE_TYPING | _NATIVE_KEYS | _NATIVE_MENUS | frozenset({
    "set_value", "set",
    "fill", "scroll", "drag", "select_text",
    "form", "fill_form",
    "secondary_action", "perform_secondary_action",
})


# Match DoneCheck.parse: aliases in one object name one predicate. Repeated
# predicates in separate objects are distinct. Native code validates the values.
_NATIVE_PREDICATES = (
    {"text", "contains", "on_screen", "visible", "shows", "screen_contains"},
    {"url_contains", "url", "url_includes", "url_has"},
    {"file_exists", "file", "exists", "path_exists"},
    {"gone", "absent", "not_visible", "disappears", "not_on_screen"},
    {"field"}, {"control"}, {"appeared"}, {"disappeared"}, {"url_changed"}, {"file_changed"},
)


def _native_check_count(raw):
    if raw is None:
        return 0
    entries = raw if isinstance(raw, list) else [raw]
    total = 0
    for entry in entries:
        if not isinstance(entry, dict):
            raise ValueError("A native final check must be an object.")
        count = sum(not keys.isdisjoint(entry) for keys in _NATIVE_PREDICATES)
        if not count or total + count > 8:
            raise ValueError("Expected one to eight native final conditions.")
        total += count
    return total


def _validate_window_scope(scope, app, window):
    """Check the original target before native form and wait expansion can drop it."""
    if "windowId" in scope or "windowID" in scope:
        raise ValueError("Use window_id for a native window target.")
    target = scope.get("window_id", window)
    if (type(target) not in (int, float) or not 1 <= target <= 0xffffffff
            or int(target) != target or target != window
            or _app_target(scope) not in (None, app)):
        raise ValueError("Use one app and one positive 32-bit window_id throughout a bound workflow.")


def validate_native_form(args, location):
    """Validate form controls without copying field names or values into errors."""
    fields = args.get("fields")
    if not isinstance(fields, (dict, list)) or not fields:
        raise ValueError(f"{location} needs a nonempty form field list or mapping.")
    if any(args.get(key, False) is not False for key in ("web", "browser")):
        raise ValueError(f"{location} cannot redirect a native form to the browser.")
    if "submit" in args and (not isinstance(args["submit"], str) or not args["submit"].strip()):
        raise ValueError(f"{location} needs a named submit control or no submit argument.")
    entries = ({"label":k, "value":v} for k,v in fields.items()) if isinstance(fields, dict) else fields
    for index, entry in enumerate(entries, 1):
        if not isinstance(entry, dict) or set(entry) - {"name", "field", "label", "value"}:
            raise ValueError(f"{location}, field {index} has unsupported arguments.")
        labels = [entry[key] for key in ("label", "field", "name") if key in entry]
        if (not labels or not isinstance(labels[0], str) or not labels[0].strip()
                or any(label != labels[0] for label in labels[1:])):
            raise ValueError(f"{location}, field {index} needs one unambiguous label.")
        if not isinstance(entry.get("value"), (str, bool, int, float)):
            raise ValueError(f"{location}, field {index} needs a scalar value. Use an empty string to clear it.")


# BatchTool only treats "type" as a selector for recognized tool names.
_NATIVE_SELECTORS = _NATIVE_READS | _NATIVE_WRITES | {
    "browser", "clipboard", "gesture", "handoff", "hover", "open", "save_as",
    "scroll_into_view", "teach",
}


def native_type_selector(value):
    return isinstance(value, str) and value.strip().lower() in _NATIVE_SELECTORS


def validate_native_menu(args):
    """Match Swift mergeMenuPath before comparing independent path aliases."""
    paths = {key:args[key] for key in ("path","menu","item","label","labels","menu_path",
                                       "menuPath","menu_item","menu_title","title") if key in args}
    if not args.get("path") and isinstance(args.get("menu"), str) and args["menu"]:
        parts = [args["menu"]]
        for key in ("submenu","item","menu_item","menuItem","command"):
            if isinstance(args.get(key), str) and args[key]:
                parts.append(args[key])
                paths.pop(key, None)
        if len(parts) > 1:
            paths.pop("menu")
            paths["path"] = parts
    if len({json.dumps(value, sort_keys=True) for value in paths.values()}) > 1:
        raise ValueError("A native menu command specifies conflicting paths.")


def _native_command(raw):
    args = _payload(raw)
    name = next((raw[key] for key in ("tool","name","action")
                 if isinstance(raw.get(key), str)), None)
    if name is None and native_type_selector(raw.get("type")):
        name = raw["type"]
    if name is None:
        keys = [key for key in raw if native_type_selector(key)]
        if len(keys) > 1:
            raise ValueError("Ambiguous native shorthand. Specify the tool explicitly.")
        name = keys[0] if keys else ""
        value = raw.get(name)
        # Match BatchTool: remove the command wrapper before merging its
        # arguments, including tools whose effects only Swift classifies.
        if keys:
            args.pop(name, None)
        if isinstance(value, dict):
            args = _merge_arguments(args, value)
        elif isinstance(value, str) and keys:
            kind = name.strip().lower()
            field = "label"
            if kind in _NATIVE_MENUS or kind in ("open", "save_as"):
                field = "path"
            elif kind in _NATIVE_KEYS:
                field = "key"
            elif kind in _NATIVE_TYPING:
                field = "text"
            args = _merge_arguments(args, {field:value})
    name = name.strip().lower()
    if name in _NATIVE_MENUS:
        validate_native_menu(args)
    if name in _NATIVE_KEYS:
        aliases = ("key", "keys", "shortcut", "combo", "hotkey", "combination",
                   "keystroke", "press", "keypress", "key_combo", "key_combination")
        if len({json.dumps(args[key], sort_keys=True) for key in aliases if key in args}) > 1:
            raise ValueError("A native key press specifies conflicting shortcuts.")
    if name in _NATIVE_TYPING:
        text_keys = ("text", "content", "value", "input", "string", "message", "body")
        if len({json.dumps(args[key], sort_keys=True) for key in text_keys if key in args}) > 1:
            raise ValueError("A native typing step specifies conflicting text.")
    if name in ("set_value", "set") or (name == "fill" and "fields" not in args):
        # Swift accepts these aliases for one value. An empty string is an
        # intentional clear, and JSON booleans must not compare equal to 0 or 1.
        value_keys = ("value", "text", "content", "new_value", "newValue", "to")
        if len({json.dumps(args[key], sort_keys=True) for key in value_keys if key in args}) > 1:
            raise ValueError("A native field edit specifies conflicting values.")
    if name in _NATIVE_CLICKS or (name in _NATIVE_WRITES and "fields" not in args):
        keys = ("label","element","target","element_name","visible_name")
        if name in _NATIVE_CLICKS:
            keys += ("text",)
            # Match Swift applyClickFlags: other button names are labels.
            if "button" in args:
                button = str(args["button"]).strip(" 	").lower()
                if button not in ("left", "right", "middle"):
                    keys += ("button",)
                elif str(args.get("mouse_button", button)).strip(" 	").lower() != button:
                    raise ValueError("A native click specifies conflicting mouse buttons.")
        labels = [args[key] for key in keys if key in args]
        if labels and any(label != labels[0] for label in labels[1:]):
            raise ValueError("A native step specifies conflicting control labels.")
    return name, args


def _check_native_layout(stage):
    """Check explicit effects and form expansion independently of the native inspection."""
    cursor = 0
    for raw in stage.steps:
        name, args = _native_command(raw)
        width = 1
        if name in ("form", "fill_form", "fill") and "fields" in args:
            width = len(args["fields"]) + int("submit" in args)
        if cursor + width > stage.count:
            raise ValueError("The native planner omitted steps.")
        # Leave unfamiliar aliases to the native parser, which owns normalization.
        for n in range(cursor + 1, cursor + width + 1):
            if (name in _NATIVE_WRITES and n not in stage.writes) or (name in _NATIVE_READS and n in stage.writes):
                raise ValueError("Native write positions disagree with the requested actions.")
        cursor += width
    if cursor != stage.count:
        raise ValueError("The native planner reported unexpected extra steps.")


def _write_positions(info, count):
    """Only ordered, distinct, one-based positions can be mapped to the outer plan."""
    writes = info.get("write_steps")
    if (not isinstance(writes, list) or len(writes) > count
            or any(type(n) is not int or not 1 <= n <= count for n in writes)
            or writes != sorted(set(writes))):
        raise ValueError("Invalid write positions in stage inspection.")
    return writes


@dataclass
class Stage:
    browser: bool
    steps: list = field(default_factory=list)
    first: int = 0
    count: int = 0
    checks: int = 0
    arguments: dict = field(default_factory=dict)
    writes: list = field(default_factory=list)

    @property
    def end(self):
        return self.first + self.count - 1

    @property
    def area(self):
        return "Ardia" if self.browser else "Mac"

    def label(self):
        return f"Steps {self.first}-{self.end}" if self.count > 1 else f"Step {self.first}"


def _return_to_opened_tab(arguments, tab):
    """Keep actions and generated checks on the returned tab until an explicit switch."""
    steps = list(arguments["steps"])
    for index, step in enumerate(steps):
        if step["action"] in ("tabs", "peek"):
            continue
        if step["action"] in ("open", "new_tab", "open_tab", "use_tab") or "tab_id" in step:
            if step["action"] == "close_tab" and step.get("tab_id") != tab:
                continue
            break
        if type(tab) is not int or not 0 <= tab <= 9007199254740991:
            return None
        steps[index] = dict(step, tab_id=tab)
        if step["action"] == "close_tab":
            break
    return dict(arguments, steps=steps)


class Workflow:
    """Compile and admit every route before the first write. Never replay a stage."""
    def __init__(self, adapter, channel, progress):
        self.adapter = adapter
        self.channel = channel
        self.progress = progress

    def prepare(self, job, plan):
        if not self.adapter:
            raise ValueError("Ardia is unavailable for this workflow.")
        if not isinstance(plan, dict):
            raise ValueError("Provide a batch object.")
        app = _app_target(plan)
        if app is not None:
            plan = {key:value for key,value in plan.items() if key not in _APP_KEYS}
            plan["app"] = app
        if plan.get("pin_window", False) is not False:
            raise ValueError("pin_window is native only. Use window_id to bind the Mac stages.")
        unsupported = set(plan) - {"app", "steps", "compact", "window_id", "strict_background", "effects",
                                    "done_when", "return_state", "screenshot", "goal", "pin_window", "foreground"}
        if unsupported or plan.get("foreground", False) is not False:
            raise ValueError("Mixed workflows do not support foreground, templates, resume, saved recipes or parallel mode.")
        steps = plan.get("steps")
        if not isinstance(steps, list) or not 1 <= len(steps) <= MAX_STEPS:
            raise ValueError("Provide 1 to 40 explicit, ordered steps.")
        for key in ("compact", "strict_background", "effects", "return_state", "screenshot"):
            if key in plan and type(plan[key]) is not bool:
                raise ValueError(f"{key} must be a boolean.")
        shared = {k:v for k,v in plan.items() if k in {"app", "compact", "window_id", "strict_background", "effects"}}
        if "window_id" in shared:
            if not isinstance(shared.get("app"), str) or not shared["app"].strip():
                raise ValueError("Specify the Mac app for a window-bound workflow.")
            _validate_window_scope(shared, shared["app"], shared["window_id"])
        stages = []
        for number, item in enumerate(steps, 1):
            if not isinstance(item, dict):
                raise ValueError(f"Step {number} is not an object.")
            step = _payload(item)
            web = _web(step, plan.get("app"))
            if step.get("strict_background") is True:
                shared["strict_background"] = True
            if web:
                step = _browser_step(step)
            else:
                name, args = _native_command(item)
                if _web_intent(args):
                    raise ValueError(f"Step {number} hides browser routing inside native shorthand.")
                # Validate the effective arguments after resolving native
                # shorthand, including case and whitespace normalization.
                if "window_id" in shared:
                    _validate_window_scope(args, shared["app"], shared["window_id"])
                if name in ("form", "fill_form") or (name == "fill" and "fields" in args):
                    validate_native_form(args, f"Step {number}")
                    # Swift resolves shorthand fill to set_value before macro
                    # expansion. Keep the validated form intact for both calls.
                    for selector in ("tool", "name", "action", "type"):
                        if isinstance(item.get(selector), str):
                            item = {**item, selector:name}
                            break
                    else:
                        key = next(k for k in item if k.strip().lower() == name)
                        item = {("form" if k == key else k):v for k,v in item.items()}
            if not stages or stages[-1].browser != web:
                stages.append(Stage(web))
            stages[-1].steps.append(step if web else item)

        # Include generated waits in the cross-stage lifetime check. Listing tabs
        # after a close does not select a replacement document.
        final_checks = _checks(plan.get("done_when")) if stages[-1].browser else []
        browser_steps = []
        for stage in stages:
            if not stage.browser:
                continue
            if browser_steps:
                # Rebind each dependent operation after a Mac stage. A
                # preceding click may change which tab is active.
                previous = self.adapter.validate_document_order(browser_steps)
                if type(previous) is int:
                    bound = _return_to_opened_tab({"steps":stage.steps}, previous)
                    if bound is None:
                        raise ValueError("The previous browser tab could not be identified.")
                    stage.steps = bound["steps"]
            browser_steps.extend(stage.steps)
        selected = self.adapter.validate_document_order(browser_steps + final_checks)
        if selected is not None:
            for check in final_checks:
                check["tab_id"] = selected
        if stages[-1].browser and (plan.get("screenshot") or plan.get("return_state")):
            raise ValueError("For an Ardia ending, use a final read or a separate screenshot.")
        if all(s.browser for s in stages) and "window_id" in shared:
            raise ValueError("A Mac window ID cannot bind an Ardia tab.")
        # Validate all browser syntax and explicit ownership before any native call.
        inspected_browser_steps = []
        for stage in stages:
            last = stage is stages[-1]
            if stage.browser:
                checks = final_checks if last else []
                stage.count = len(stage.steps)
                stage.checks = len(checks)
                if stage.count + stage.checks > MAX_BROWSER_STEPS:
                    raise ValueError(f"At most {MAX_BROWSER_STEPS} consecutive Ardia operations including final checks.")
                stage.arguments = {"steps":stage.steps + checks}
                if "compact" in plan:
                    stage.arguments["compact"] = plan["compact"]
                else:
                    stage.arguments = _browser_output_options(stage.arguments)
                    stage.arguments.setdefault("compact", False)
                with self.adapter.request_scope(job.cancel, job.deadline):
                    # A prior open has no tab ID until execution. Its close
                    # must not depend on the tab selected during inspection.
                    pending_open = (any(s["action"] in ("open","new_tab","open_tab")
                                        for s in inspected_browser_steps)
                                    and any(s["action"] == "close_tab" and "tab_id" not in s
                                            for s in stage.steps))
                    options = {"pending_open":True} if pending_open else {}
                    check = self.adapter.handle_batch(stage.arguments, validate_only=True, **options)
                if not isinstance(check, dict) or check.get("isError") is not False:
                    raise ValueError("Ardia could not validate the actions or tab ownership. No workflow steps ran.")
                planned = check.get("planned_steps", len(stage.arguments["steps"]))
                if type(planned) is not int or planned != len(stage.arguments["steps"]):
                    raise ValueError("Ardia inspected a different number of steps.")
                if "close_step" in check:
                    if pending_open:
                        raise ValueError("A future tab cannot be bound during inspection.")
                    n, tab = check["close_step"], check.get("close_tab_id")
                    if (type(n) is not int or not 1 <= n <= stage.count or type(tab) is not int
                            or not 0 <= tab <= 9007199254740991 or stage.steps[n-1]["action"] != "close_tab"
                            or "tab_id" in stage.steps[n-1]):
                        raise ValueError("Invalid browser close target during inspection.")
                    stage.steps[n-1] = dict(stage.steps[n-1], tab_id=tab)
                    stage.arguments["steps"][n-1] = stage.steps[n-1]
                inspected_browser_steps.extend(stage.steps)
                stage.writes = _write_positions(check, stage.count)
                expected = [n for n, step in enumerate(stage.steps, 1)
                            if step.get("action") not in _BROWSER_READS]
                if stage.writes != expected:
                    raise ValueError("Ardia inspection disagrees with the requested browser actions.")
            else:
                stage.arguments = dict(shared, steps=stage.steps, return_state=False, remember=False)
                if last:
                    stage.arguments.update({k:v for k,v in plan.items() if k in
                                            {"goal","done_when","return_state","screenshot"}})
        if inspected_browser_steps != browser_steps:
            self.adapter.validate_document_order(inspected_browser_steps + final_checks)
        total = 0
        for stage in stages:
            if job.stopped():
                raise ValueError(job.stopped() + " during inspection.")
            stage.first = total + 1
            if not stage.browser:
                check = self.channel.call(job, {"name":"batch","arguments":{"inspect_plan":stage.arguments}}, inspection=True)
                meta = check.get("_meta") if isinstance(check, dict) else None
                if not isinstance(meta, dict):
                    raise ValueError(f"Native stage starting at {stage.first} returned no inspection metadata.")
                info = meta.get("godspeed/plan")
                if (check.get("isError") is not False or not isinstance(info, dict)
                        or info.get("executed") is not False or type(info.get("total_steps")) is not int
                        or not len(stage.steps) <= info["total_steps"] <= MAX_STEPS
                        or type(info.get("checks")) is not int or not 0 <= info["checks"] <= 8
                        or meta.get("godspeed/delivery_state") != "not_sent"):
                    detail = next((row.get("text", "") for row in check.get("content", [])
                                   if row.get("type") == "text"), "") if check.get("isError") else ""
                    raise ValueError(f"Native stage starting at {stage.first} failed inspection. " + detail[:300])
                stage.count, stage.checks = info["total_steps"], info["checks"]
                stage.writes = _write_positions(info, stage.count)
                _check_native_layout(stage)
                if _native_check_count(stage.arguments.get("done_when")) != stage.checks:
                    raise ValueError("The native inspection disagrees with the requested final checks.")
            total += stage.count
            if total > MAX_STEPS:
                raise ValueError("The workflow expands beyond 40 steps.")
        return stages

    @staticmethod
    def summary(stages):
        return {"total_steps": sum(s.count for s in stages), "executed":False,
                "write_steps":[s.first+i-1 for s in stages for i in s.writes],
                "checks":sum(s.checks for s in stages),
                "stages":[{"backend":s.area, "first":s.first, "last":s.end} for s in stages]}

    def run(self, job):
        # Keep the adapter's original session across inspection, Mac calls
        # and browser stages. Nested adapter calls inherit this binding.
        owner = getattr(self.adapter, "SESSION", None)
        if isinstance(owner, str):
            with self.adapter.request_scope(job.cancel, job.deadline):
                result = self._run_bound(job, owner)
                # Lock waits, page waits and checks summed over every browser stage.
                attach = getattr(self.adapter, "attach_stages", None)
                if callable(attach):
                    attach(result)
                return result
        return self._run_bound(job, None)

    def _run_bound(self, job, owner):
        inspection = "inspect_plan" in job.args
        if inspection and set(job.args) - {"inspect_plan","strict_background"}:
            return refused("Supply inspect_plan by itself.")
        plan = job.args.get("inspect_plan") if inspection else job.args
        if inspection and job.args.get("strict_background") and isinstance(plan, dict):
            plan = dict(plan, strict_background=True)
        try:
            stages = self.prepare(job, plan)
        except (ValueError, TypeError, KeyError) as error:
            reason = str(error) if isinstance(error, ValueError) else "Malformed plan or invalid validation receipt."
            return refused(reason)
        sketch = self.summary(stages)
        total = sketch["total_steps"]
        if inspection:
            if owner is not None and self.adapter.SESSION != owner:
                return refused("The browser session changed during inspection.")
            line = (f"Plan valid. {total} steps across {len(stages)} stages, "
                    f"{len(sketch['write_steps'])} writes, {sketch['checks']} final checks. Nothing was sent.")
            return {"isError":False, "content":[{"type":"text","text":line}],
                    "_meta":{"godspeed/delivery_state":"not_sent","godspeed/plan":sketch}}

        report = {"planned_steps":total,"completed_steps":0,"passed_checks":[],"stages":[]}
        parts, images, deliveries = [], [], []
        failed = False
        awaiting_tab = False
        opened_tab = None
        last_native = max((stage.end for stage in stages if not stage.browser), default=0)
        for stage_index, stage in enumerate(stages):
            reason = job.stopped()
            if not reason:
                self.progress(job.ident, f"{stage.area} {stage.label().lower()} of {total}")
                reason = job.stopped()
            # Do not start a browser mutation if its required Mac follow-up
            # became impossible after inspection. Browser-only jobs stay usable.
            if (not reason and stage.first <= last_native
                    and getattr(self.channel, "closed", False) is True):
                reason = "The required native connection closed before dispatch"
            following = None
            if (not reason and not stage.browser and stage_index + 1 < len(stages)
                    and (stage.writes or (awaiting_tab and type(opened_tab) is int))):
                # A listing can separate a native write from the document it
                # depends on. Check all remaining targets in one inventory.
                following = {"steps":[step for later in stages[stage_index + 1:] if later.browser
                                      for step in later.arguments.get("steps", [])]}
                if awaiting_tab:
                    following = _return_to_opened_tab(following, opened_tab)
                    if following is None:
                        reason = "The opened tab could not be identified"
                    else:
                        try:
                            self.adapter.validate_document_order(following["steps"])
                        except ValueError:
                            reason = "The remaining browser steps conflict with the opened tab"
            if not reason and stage.writes and following is not None:
                probe = getattr(self.adapter, "dependency_ready", None)
                ready = True
                if probe is not None:
                    try:
                        ready = probe(following.get("steps", []), cancelled=job.cancel, deadline=job.deadline)
                    except Exception:
                        # Keep completed stages intact and do not forward private
                        # browser diagnostics from a failed read-only probe.
                        ready = False
                reason = job.stopped()
                if not reason and not ready:
                    reason = "The required browser session or owned tab is unavailable"
            if not reason and owner is not None and self.adapter.SESSION != owner:
                reason = "The browser session changed. Inspect the new session before continuing"
            if reason:
                failed = True
                remaining = total-stage.first+1
                parts.append(f"{reason}. {remaining} later step(s) were not run.")
                report.update(status="stopped", not_started_steps=remaining)
                break
            try:
                if stage.browser:
                    arguments = _return_to_opened_tab(stage.arguments, opened_tab) if awaiting_tab else stage.arguments
                    if arguments is None:
                        result = refused("The earlier open did not identify its tab. Inspect owned tabs.")
                        result["structuredContent"] = {"planned_steps":stage.count + stage.checks,
                                                       "status":"not_sent","completed_steps":0}
                    else:
                        result = self.adapter.handle_batch(arguments, cancelled=job.cancel, deadline=job.deadline)
                        for step in stage.steps:
                            if step["action"] in ("open", "new_tab", "open_tab"):
                                awaiting_tab = True
                                opened_tab = (result.get("_meta") or {}).get("godspeed/last_opened_tab")
                            elif step["action"] == "close_tab":
                                if step.get("tab_id", opened_tab) == opened_tab:
                                    awaiting_tab = False
                            elif "tab_id" in step:
                                awaiting_tab = False
                else:
                    result = self.channel.call(job, {"name":"batch","arguments":stage.arguments})
                record = stage_record(stage, result)
                content = result.get("content", [])
                if not isinstance(content, list) or not all(isinstance(part, dict) for part in content):
                    raise ValueError("Malformed stage content")
            except Exception:
                # The driver may have acted. Keep earlier stages and never expose its exception payload.
                result = refused("The stage ended without a usable reply.", unknown=True)
                content = result["content"]
                record = stage_record(stage, result)
            report["stages"].append(record)
            report["completed_steps"] += record["completed"]
            report["passed_checks"].extend(record.get("passed_checks", []))
            if record.get("unchecked_write_steps"):
                report.setdefault("unchecked_write_steps", []).extend(record["unchecked_write_steps"])
            deliveries.append(record["delivery_state"])
            failed = record["status"] != "completed"
            if record["status"] == "outcome_unknown":
                # Never surface an unbound resume token, success message or image
                # from a stage whose receipt could not establish its outcome.
                text = f"Outcome uncertain. Confirmed steps in this stage: {record['completed']} of {stage.count}."
            else:
                text = "\n".join(str(i.get("text","")) for i in content if i.get("type") == "text")
                images.extend(i for i in content if i.get("type") == "image")
            parts.append(f"{stage.label()} ({stage.area}): {'Stopped' if failed else 'ok'}\n{text}")
            if failed:
                report["status"] = record["status"]
                if "rejected_step" in record:
                    report["rejected_step"] = record["rejected_step"]
                    parts.append(f"Step {record['rejected_step']} was rejected before this stage ran.")
                if "failed_step" in record:
                    report["failed_step"] = record["failed_step"]
                if "failed_check" in record:
                    report["failed_check"] = record["failed_check"]
                    parts.append(f"Final check {record['failed_check']} failed after the planned actions.")
                if "recovery" in record:
                    report["recovery"] = record["recovery"]
                if record["status"] == "outcome_unknown" and "recovery" in record and "inspect_steps" not in record:
                    parts.append(f"Inspect workflow step {record['recovery']['step']} before retrying.")
                if "inspect_steps" in record:
                    report["inspect_steps"] = record["inspect_steps"]
                    positions = ", ".join(map(str, record["inspect_steps"]))
                    parts.append(f"Inspect workflow steps {positions} in that order before retrying.")
                later = total-stage.end + record.get("not_started_steps", 0)
                if later:
                    report["not_started_steps"] = later
                    if "rejected_step" in record:
                        parts.append(f"{later} steps from this stage onward were not run.")
                    else:
                        parts.append(f"Stopped here. {later} later step(s) were not run.")
                break
        if not failed:
            report["status"] = "completed"
            report["completion"] = ("not_requested" if not stages[-1].checks else
                                    "observed" if stages[-1].browser else "verified")
        if report.get("unchecked_write_steps"):
            positions = ", ".join(map(str, report["unchecked_write_steps"]))
            parts.append(f"Inspect browser actions at workflow steps {positions} before repeating them.")
            if not failed and report["completion"] != "not_requested":
                report["completion"] = "partial"
        if "outcome_unknown" in deliveries:
            delivery = "outcome_unknown"
        elif any(value in {"verified","acknowledged"} for value in deliveries):
            # A final native check cannot prove the effects of earlier browser commands.
            delivery = "acknowledged"
        else:
            delivery = "not_sent"
        if delivery == "outcome_unknown":
            parts.append("Check the affected target before another action. Never replay the whole workflow.")
        meta = {"godspeed/delivery_state":delivery,
                "godspeed/safe_retry":"reconcile_first" if delivery == "outcome_unknown" else
                                      "do_not_retry" if delivery != "not_sent" else "after_correction",
                "godspeed/workflow":report}
        return {"isError":failed, "content":[{"type":"text","text":"\n\n".join(parts)}]+images,
                "structuredContent":report, "_meta":meta}


def _consistent_delivery(fields, prefix=""):
    """Match the native delivery contract, including older replies without retry hints."""
    delivery = fields.get(prefix + "delivery_state")
    if not isinstance(delivery, str):
        return False
    retry = {"not_sent":"after_correction", "acknowledged":"do_not_retry",
             "verified":"do_not_retry", "outcome_unknown":"reconcile_first"}.get(delivery)
    return (retry is not None and fields.get(prefix + "safe_retry", retry) == retry
            and (delivery == "outcome_unknown" or not fields.get(prefix + "reconcile")))


def stage_record(stage, result):
    """Report only structural evidence. Never copy page contents or user values to metadata."""
    meta = result.get("_meta") or {}
    delivery = meta.get("godspeed/delivery_state")
    item = {"backend":stage.area, "first":stage.first, "last":stage.end, "completed":0,
            "delivery_state":"outcome_unknown", "status":"outcome_unknown"}
    if not _consistent_delivery(meta, "godspeed/"):
        return item
    item["delivery_state"] = delivery

    def stop(n, action=None):
        if type(n) is int and 1 <= n <= stage.count:
            item["failed_step"] = stage.first+n-1
            item["not_started_steps"] = stage.count-n
            if action in {"inspect_before_retry", "inspect_result", "fix_then_continue"}:
                item["recovery"] = {"step":item["failed_step"], "action":action}

    if stage.browser:
        receipt = result.get("structuredContent") or {}
        completed = receipt.get("completed_steps")
        status = receipt.get("status")
        total = stage.count + stage.checks
        passed = receipt.get("passed_checks", [])
        invalid = dict(item, delivery_state="outcome_unknown")
        if (type(receipt.get("planned_steps")) is not int or receipt["planned_steps"] != total
                or type(completed) is not int or not 0 <= completed <= total
                or not isinstance(passed, list) or len(passed) > completed
                or any(type(i) is not int or not 1 <= i <= completed for i in passed)
                or passed != sorted(set(passed))):
            return invalid
        # A check at another position cannot stand in for the wait guarding the next stage.
        expected = [n for n, step in enumerate(stage.steps[:completed], 1)
                    if str(step.get("action", "")).strip().lower() == "wait_for"]
        expected.extend(range(stage.count + 1, completed + 1))
        if stage.steps and passed != expected:
            return invalid
        if [i for i in passed if i > stage.count] != list(range(stage.count + 1, completed + 1)):
            return invalid
        if delivery == "not_sent" and any(n <= completed for n in stage.writes):
            return invalid
        unchecked = receipt.get("unchecked_write_steps", [])
        if (not isinstance(unchecked, list) or len(unchecked) > len(stage.writes)
                or any(type(n) is not int or n > completed or n not in stage.writes for n in unchecked)
                or unchecked != sorted(set(unchecked))):
            return invalid
        if unchecked:
            item["unchecked_write_steps"] = [stage.first + n - 1 for n in unchecked]
        item["completed"] = min(stage.count, completed)
        item["passed_checks"] = [i + stage.first - 1 for i in passed if i <= stage.count]
        item["final_checks_observed"] = max(0, completed - stage.count)
        failed = receipt.get("failed_step")
        remaining = receipt.get("not_started_steps", 0)
        if type(remaining) is not int:
            return invalid
        if status == "completed":
            if (result.get("isError") is not False or completed != total or failed is not None
                    or receipt.get("failed_check") is not None
                    or receipt.get("cleanup_confirmed", True) is not True
                    or remaining or item["delivery_state"] == "outcome_unknown"):
                return invalid
            item["status"] = "completed"
        elif status == "stopped":
            if (result.get("isError") is not True or type(failed) is not int
                    or failed != completed + 1 or failed > total or remaining != total - failed):
                return invalid
            # The adapter numbers waits within the submitted stage. Convert
            # generated final checks to workflow ordinals only after validation.
            check = receipt.get("failed_check")
            if check is not None and (type(check) is not int or check != failed
                    or (failed <= stage.count and (failed > len(stage.steps)
                        or str(stage.steps[failed - 1].get("action", "")).strip().lower() != "wait_for"))):
                return invalid
            item["status"] = "stopped"
            if failed > stage.count:
                item["failed_check"] = failed - stage.count
            else:
                stop(failed, "inspect_before_retry" if delivery == "outcome_unknown" else "inspect_result")
        elif status == "not_sent":
            if (result.get("isError") is not True or delivery != "not_sent" or completed
                    or failed is not None or remaining not in (0, total)):
                return invalid
            item.update(status="stopped", not_started_steps=stage.count)
    else:
        if result.get("isError") is False and (meta.get("godspeed/error_code")
                                                or (stage.writes and delivery == "not_sent")):
            return dict(item, delivery_state="outcome_unknown")
        receipt = meta.get("godspeed/batch") or {}
        steps = receipt.get("steps") or []
        summary = receipt.get("step_summary") or {}
        for key in ("app", "window_id"):
            if key not in stage.arguments:
                continue
            for source, field in ((meta, "godspeed/" + key), (receipt, key)):
                if field in source and (source[field] != stage.arguments[key] or type(source[field]) is bool):
                    return dict(item, delivery_state="outcome_unknown")
        if "original_step_numbers" in receipt or "original_total_steps" in receipt:
            # Swift preflight emits one indexed refusal before entering the
            # executor. Other remapped receipts belong to a resumed plan.
            numbers = receipt.get("original_step_numbers")
            if (result.get("isError") is True and delivery == "not_sent"
                    and meta.get("godspeed/safe_retry", "after_correction") == "after_correction"
                    and not meta.get("godspeed/reconcile") and "godspeed/plan" not in meta
                    and receipt.get("completion") in ("skipped", "not_requested")
                    and receipt.get("stop") == "step_failure" and "step_summary" not in receipt
                    and type(receipt.get("total_steps")) is int and receipt["total_steps"] == stage.count
                    and type(receipt.get("original_total_steps")) is int and receipt["original_total_steps"] == stage.count
                    and type(receipt.get("not_run")) is int and receipt["not_run"] == stage.count - 1
                    and isinstance(numbers, list) and len(numbers) == 1 and type(numbers[0]) is int
                    and 1 <= numbers[0] <= stage.count and isinstance(steps, list) and len(steps) == 1
                    and isinstance(steps[0], dict) and type(steps[0].get("n")) is int
                    and steps[0]["n"] == numbers[0] and steps[0].get("status") == "failed"
                    and steps[0].get("safe_retry", "after_correction") == "after_correction"
                    and not steps[0].get("reconcile") and steps[0].get("click_verdict") is None
                    and steps[0].get("delivery_state") == steps[0].get("observation") == "not_sent"):
                hint = receipt.get("recovery")
                if hint is not None and (not isinstance(hint, dict) or hint.get("action") != "fix_then_continue"
                                         or type(hint.get("step")) is not int or hint["step"] != numbers[0]):
                    return dict(item, delivery_state="outcome_unknown")
                return dict(item, status="stopped", rejected_step=stage.first + numbers[0] - 1,
                            not_started_steps=stage.count)
            return dict(item, delivery_state="outcome_unknown")
        if (type(receipt.get("total_steps")) is int and receipt["total_steps"] == stage.count
                and type(receipt.get("not_run")) is int and 0 <= receipt["not_run"] <= stage.count):
            attempted = stage.count - receipt["not_run"]
            invalid = dict(item, delivery_state="outcome_unknown")
            if (not isinstance(steps, list) or not isinstance(summary, dict)
                    or ("steps" in receipt and "step_summary" in receipt)
                    or len(steps) > attempted):
                return invalid
            if summary:
                verified = summary.get("verified")
                if (type(verified) is not int or not 0 <= verified <= attempted
                        or type(summary.get("completed")) is not int or summary["completed"] != attempted
                        or attempted != stage.count or receipt.get("completion") != "verified"):
                    return invalid
            completed = 0
            unknown, unobserved = [], []
            failed_step = None
            def incomplete_trace():
                # Keep only evidence from validated rows. A damaged trace
                # cannot establish the remaining tail or a safe resume point.
                invalid["completed"] = completed
                positions = unknown + unobserved
                if positions:
                    invalid["recovery"] = {"step":stage.first + positions[0] - 1,
                                           "action":"inspect_before_retry" if unknown else "inspect_result"}
                    if len(positions) > 1:
                        invalid["inspect_steps"] = [stage.first + n - 1 for n in positions]
                return invalid

            for index, row in enumerate(steps, 1):
                if (not isinstance(row, dict) or type(row.get("n")) is not int or row["n"] != index
                        or row.get("status") not in ("ok", "failed")
                        or not _consistent_delivery(row)
                        or (row["status"] == "ok" and row.get("failure_code") is not None)
                        or (row["status"] == "ok" and index in stage.writes and row["delivery_state"] == "not_sent")
                        or (delivery == "not_sent" and row["delivery_state"] != "not_sent")):
                    return incomplete_trace()
                if row.get("status") != "ok":
                    failed_step = failed_step or index
                if (row["delivery_state"] == "outcome_unknown"
                        or row.get("observation") == "outcome_unknown"):
                    unknown.append(index)
                elif (row.get("observation") == "no_effect_seen"
                      or row.get("click_verdict") in ("unknown", "no_effect_seen")
                      or (row.get("status") == "failed" and row.get("delivery_state") == "acknowledged")):
                    unobserved.append(index)
                if not failed_step and not unknown and not unobserved:
                    completed += 1
            if not summary and len(steps) < attempted:
                return incomplete_trace()
            if summary:
                completed = stage.count
            item["completed"] = completed
            if (completed == stage.count and result.get("isError") is False
                    and not receipt.get("recovery") and "godspeed/plan" not in meta
                    and receipt.get("completion") in ("not_requested", "verified")
                    and not receipt.get("stop") and receipt.get("observation") != "failed"
                    and (not stage.checks or receipt.get("completion") == "verified")
                    and delivery in DELIVERY and delivery != "outcome_unknown"):
                item["status"] = "completed"
            else:
                item["status"] = "stopped"
                item["not_started_steps"] = receipt["not_run"]
                if failed_step:
                    item["failed_step"] = stage.first + failed_step - 1
                recovery = receipt.get("recovery")
                hint = recovery if isinstance(recovery, dict) else {}
                n, action = hint.get("step"), hint.get("action")
                if unknown or unobserved:
                    # Keep the confirmed prefix conservative even when a later
                    # lost reply takes priority over an earlier unobserved effect.
                    item["delivery_state"] = "outcome_unknown"
                    positions = unknown + unobserved
                    n = positions[0]
                    if len(positions) > 1:
                        item["inspect_steps"] = [stage.first + pos - 1 for pos in positions]
                    action = "inspect_before_retry" if unknown else "inspect_result"
                elif (action == "refresh_then_continue" and type(n) is int
                      and n == attempted + 1 and n <= stage.count
                      and receipt.get("stop") in ("time_budget", "window_changed")):
                    pass
                elif not (type(n) is int and 1 <= n <= attempted
                          and action in ("inspect_before_retry", "inspect_result", "fix_then_continue")):
                    n, action = failed_step, "inspect_result"
                if n is not None:
                    item["recovery"] = {"step":stage.first+n-1, "action":action}
            if receipt.get("completion") in {"verified","weak_evidence","unmet","skipped","not_requested"}:
                item["completion"] = receipt["completion"]
        elif result.get("isError") and delivery == "not_sent":
            item.update(status="stopped", not_started_steps=stage.count)
    if item["status"] == "outcome_unknown" and stage.writes:
        item["delivery_state"] = "outcome_unknown"
    return item


def _unique_snapshot_fields(pairs):
    # Embedded callers can mix numeric and string keys that JSON encodes
    # identically. Never let a later field replace a queued target or value.
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError("Duplicate workflow field.")
    return fields


def _add_queue_time(result, seconds):
    """Add this connection's queue wait to any backend lock wait. Change nothing else."""
    if not isinstance(result, dict) or "_rpc_error" in result:
        return
    meta = result.get("_meta")
    if "_meta" in result and not isinstance(meta, dict):
        return
    stages = (meta or {}).get("godspeed/stages", {})
    prior = stages.get("queue_ms", 0) if isinstance(stages, dict) else None
    # The two waits are sequential, so they add. A malformed prior value stays as sent.
    if type(prior) not in (int, float) or not 0 <= prior <= 86_400_000:
        return
    stages = dict(stages, queue_ms=int(round(prior)) + max(0, int(round(seconds * 1000))))
    if meta is None:
        meta = result["_meta"] = {}
    meta["godspeed/stages"] = stages


class RetryGuard:
    """Worker-owned, per-connection. Keep only salted fingerprints of failed attempts."""
    def __init__(self):
        self.key = secrets.token_bytes(32)
        self.attempts = {}

    def fingerprint(self, job):
        raw = json.dumps([job.tool,job.args],sort_keys=True,separators=(",",":")).encode()
        return hashlib.blake2b(raw,key=self.key,digest_size=16).digest()

    def run(self, job, dispatch, read, clock=time.monotonic):
        if self.attempts:
            now=clock()
            self.attempts={k:v for k,v in self.attempts.items() if now-v[1]<30}
        if read:
            reply=dispatch(job)
            if (job.tool in ("query","get_app_state","browser") and isinstance(reply,dict)
                    and reply.get("isError") is False and "_rpc_error" not in reply):
                self.attempts.clear()
            return reply
        token=self.fingerprint(job)
        failures=self.attempts.get(token,(0,0))[0]
        if failures >= 2:
            return refused("Two identical attempts failed. Read the current target or change the action before retrying.")
        reply=dispatch(job)
        if isinstance(reply,dict) and reply.get("isError") is True:
            meta=reply.get("_meta")
            if isinstance(meta,dict) and meta.get("godspeed/delivery_state")=="not_sent":
                if len(self.attempts)>=32 and token not in self.attempts:
                    self.attempts.pop(next(iter(self.attempts)))
                self.attempts[token]=(failures+1,clock())
        else:
            self.attempts.pop(token,None)
        return reply


class ReplyWriter:
    """One bounded JSON-lines output pipe. The host can still send stop while reading slowly."""

    def __init__(self, fd, *, limit=MAX_BYTES, capacity=MAX_QUEUE + 8):
        self.fd = fd
        self.limit, self.capacity = limit, capacity
        self._lines = deque()
        self._bytes = 0
        self._closing = False
        self._failed = False
        self._condition = threading.Condition()
        self.on_failure = None
        self._thread = threading.Thread(target=self._write, name="godspeed-replies", daemon=True)
        self._thread.start()

    @property
    def failed(self):
        with self._condition:
            return self._failed

    def __call__(self, response, done=None):
        try:
            line = (json.dumps(response, separators=(",", ":"), allow_nan=False) + "\n").encode()
        except (ValueError, TypeError, RecursionError, OverflowError):
            self._fail()
            return
        with self._condition:
            if self._closing:
                return
            if len(self._lines) < self.capacity and self._bytes + len(line) <= self.limit:
                self._lines.append((line, done))
                self._bytes += len(line)
                self._condition.notify()
                return
        # A partial or missing reply can represent an already delivered action.
        # Fail the connection instead of skipping a frame or retrying input.
        self._fail()

    def _fail(self):
        with self._condition:
            if self._failed:
                return
            self._failed = self._closing = True
            self._lines.clear()
            self._bytes = 0
            self._condition.notify_all()
        if self.on_failure:
            self.on_failure()

    def _write(self):
        while True:
            with self._condition:
                self._condition.wait_for(lambda: self._lines or self._closing)
                if not self._lines:
                    return
                # Charge the in-flight frame until the final byte is out.
                line, done = self._lines[0]
            try:
                view = memoryview(line)
                while view:
                    sent = os.write(self.fd, view)
                    if sent <= 0:
                        raise BrokenPipeError()
                    view = view[sent:]
            except OSError:
                self._fail()
                return
            with self._condition:
                if self._failed:
                    return
                self._lines.popleft()
                self._bytes -= len(line)
            if done:
                done()
            del line, view, done

    def close(self, timeout=1):
        with self._condition:
            self._closing = True
            self._condition.notify_all()
        self._thread.join(timeout=timeout)
        if self._thread.is_alive():
            self._fail()
        return not self._failed


class Session:
    """One bounded FIFO for dependent calls. Independent MCP connections remain concurrent."""
    def __init__(self, process, adapter, emit, on_start=None, progress=None, on_end=None,
                 before_native=None, turn_invalidation=False):
        self.channel = NativeChannel(process)
        self.adapter = adapter
        self.emit = emit
        self.start = on_start or (lambda job: None)
        self.progress = progress or (lambda i, text: None)
        self.end = on_end or (lambda job, reply: None)
        self.before_native = before_native or (lambda job: None)
        self.workflow = Workflow(adapter, self.channel, self.progress)
        self._condition = threading.Condition()
        self._pending = deque()
        self._requests = {}
        self._replying = set()
        self._retry_guard = RetryGuard()
        self._turn_invalidation = bool(turn_invalidation)
        self._turn_generation = 0
        self._turn_invalidated = False
        self._uncertain_reply_at = None
        self._active = None
        self._closing = False
        self._cleanup_state = "idle"
        self._cleanup_owner = None
        self._bytes = 0
        if isinstance(self.emit, ReplyWriter):
            self.emit.on_failure = self._stop_accepting
        self._worker = threading.Thread(target=self._serve, name="godspeed-workflow", daemon=True)
        self._worker.start()

    def _emit_reply(self, response):
        try:
            self.emit(response)
        except (OSError, ValueError, TypeError, OverflowError, RecursionError):
            # A closed stream or an encoding failure loses the receipt just
            # as surely as a broken pipe. Never replay the original action.
            # Stop the queue without making the worker join itself.
            self._stop_accepting()

    def _emit_reserved(self, response):
        # Keep the ID reserved while the output pipe drains, without holding
        # the queue lock or delaying cancellation of unrelated requests.
        drained = False

        def release():
            nonlocal drained
            with self._condition:
                drained = True
                self._replying.discard(response["id"])
                self._condition.notify_all()

        if isinstance(self.emit, ReplyWriter):
            self.emit(response, release)
            # A slow receiver must not admit another dependent action before
            # this receipt drains. The control reader remains free to cancel.
            if threading.current_thread() is self._worker:
                with self._condition:
                    self._condition.wait_for(lambda: drained or self._closing)
            return
        try:
            self._emit_reply(response)
        finally:
            release()

    def submit(self, ident, params, size, turn=None):
        if type(ident) not in (int, str) or not isinstance(params, dict) or not isinstance(params.get("name"), str):
            return self._emit_reply({"jsonrpc":"2.0","id":None, "error":{"code":-32600,"message":"Invalid tool request."}})
        # Snapshot mutable caller data before queuing. Serialize outside the
        # condition so a large plan cannot block cancellation of another job.
        started = time.monotonic()
        owner = getattr(self.adapter, "SESSION", None)
        invalid = type(size) is not int or size < 0
        if not invalid and size <= MAX_BYTES:
            try:
                payload = json.dumps(params, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode()
                # The host normally supplies the full wire size. Embedded callers
                # may supply a character count or omit framing, so never charge
                # less than the UTF-8 snapshot and the retained request identity.
                id_bytes = len(json.dumps(ident, ensure_ascii=False).encode())
                size = max(size, len(payload) + id_bytes)
                if size > MAX_BYTES:
                    invalid = True
                else:
                    params = json.loads(payload, object_pairs_hook=_unique_snapshot_fields)
            except (TypeError, ValueError, RecursionError, OverflowError):
                invalid = True
        with self._condition:
            duplicate = ident in self._requests or ident in self._replying
            effective_turn = None
            if self._turn_invalidation:
                effective_turn = self._turn_generation if turn is None else turn
            if not duplicate:
                if invalid:
                    rejection = refused("Invalid or oversized workflow payload.")
                elif not isinstance(params.get("arguments", {}), dict):
                    rejection = refused("Tool arguments must be an object.")
                elif self._turn_invalidation and not self._turn_is_current(effective_turn):
                    rejection = refused("Turn invalidated before dispatch.")
                elif self._closing or len(self._requests) >= MAX_QUEUE or self._bytes + size > MAX_BYTES:
                    rejection = refused("The workflow queue is full.")
                else:
                    job = Request(ident, params, size, started=started, turn=effective_turn)
                    if isinstance(owner, str) and job.tool in ("batch", "browser", "browser_batch"):
                        job.browser_owner = owner
                    self._requests[ident] = job
                    self._pending.append(job)
                    self._bytes += size
                    self._condition.notify_all()
                    return
                self._replying.add(ident)
        if duplicate:
            return self._emit_reply({"jsonrpc":"2.0","id":None,"error":{"code":-32600,"message":"Duplicate in-flight ID."}})
        self._emit_reserved({"jsonrpc":"2.0","id":ident,"result":rejection})

    def turn_ended(self):
        # Ordered barrier: resetting refs may not overtake queued Mac work.
        # Adjacent end notifications are equivalent and can be coalesced.
        with self._condition:
            if not self._closing and (not self._pending or self._pending[-1] is not None):
                self._pending.append(None)
                self._condition.notify_all()

    def _turn_is_current(self, generation):
        return (type(generation) is int and generation == self._turn_generation
                and not self._turn_invalidated)

    def _stale_turn(self, job):
        if not self._turn_invalidation or job.turn is None:
            return False
        with self._condition:
            return not self._turn_is_current(job.turn)

    def _sweep_stale_turn_locked(self):
        rejected, kept = [], deque()
        for item in self._pending:
            if (item is not None and item.turn is not None
                    and not self._turn_is_current(item.turn)):
                item.cancel.set()
                self._requests.pop(item.ident, None)
                self._replying.add(item.ident)
                self._bytes -= item.size
                rejected.append(item)
            elif item is None and kept and kept[-1] is None:
                continue
            else:
                kept.append(item)
        self._pending = kept
        active = self._active
        if (active is not None and active.turn is not None
                and not self._turn_is_current(active.turn)):
            active.cancel.set()
        return rejected

    def _emit_turn_rejections(self, rejected):
        for job in rejected:
            self._emit_reserved({"jsonrpc": "2.0", "id": job.ident,
                                 "result": refused("Turn invalidated before dispatch.")})

    def host_turn(self, packet):
        """Apply an ordered host notification. Never infer a generation from user text."""
        if (not self._turn_invalidation or not isinstance(packet, dict)
                or set(packet) != {"jsonrpc", "method", "params"}
                or packet["jsonrpc"] != "2.0" or packet["method"] != "notifications/godspeed/turn"):
            return False
        args = packet["params"]
        if not isinstance(args, dict) or set(args) != {"event", "generation"}:
            return False
        token = args["generation"]
        if type(token) is not int or not 1 <= token <= 2**53 - 1:
            return False
        if args["event"] == "takeover":
            return self.invalidate_turn(token)
        return args["event"] == "begin" and self.begin_turn(expected=token) == token

    def submit_host(self, ident, params, size):
        """Wire clients must tag every tool call when turn invalidation is enabled."""
        meta = params.get("_meta") if isinstance(params, dict) else None
        token = meta.get("godspeed/turn") if isinstance(meta, dict) else None
        if type(token) is not int or token <= 0:
            token = -1
        return self.submit(ident, params, size, turn=token)

    def begin_turn(self, *, expected=None):
        """Begin the next host turn, superseding queued work from earlier turns.

        Queued earlier-turn jobs are refused unsent and never dispatched. An
        active earlier-turn job is cancelled; its delivery state stays with
        the dispatch path. Returns the new generation for this session, or
        the unchanged generation when turn invalidation is disabled or the
        session is closing. Unlike turn_ended(), this enqueues no barrier.
        """
        with self._condition:
            if not self._turn_invalidation or self._closing:
                return self._turn_generation
            if expected is not None and (type(expected) is not int or expected != self._turn_generation + 1):
                return None
            self._turn_generation += 1
            self._turn_invalidated = False
            generation = self._turn_generation
            rejected = self._sweep_stale_turn_locked()
        self._emit_turn_rejections(rejected)
        return generation

    def invalidate_turn(self, turn=None):
        """Invalidate the current host turn of this session only.

        Queued jobs of that turn are refused unsent and never dispatched;
        an active job is cancelled without a synthetic delivery claim, so
        possible dispatch keeps outcome_unknown. Returns True only when
        this call newly invalidates the current turn.
        """
        with self._condition:
            if not self._turn_invalidation or self._closing:
                return False
            target = self._turn_generation if turn is None else turn
            if not self._turn_is_current(target):
                return False
            self._turn_invalidated = True
            rejected = self._sweep_stale_turn_locked()
        self._emit_turn_rejections(rejected)
        return True

    def interrupt(self, packet):
        """A trusted host can stop its current request without waiting behind it."""
        if (not isinstance(packet, dict) or set(packet) != {"jsonrpc", "method", "params"}
                or packet["jsonrpc"] != "2.0" or packet["method"] != "notifications/godspeed/interrupt"):
            return False
        args = packet["params"]
        if not isinstance(args, dict) or set(args) != {"requestId", "transcript", "final"}:
            return False
        ident, text = args["requestId"], args["transcript"]
        if (type(ident) not in (int, str) or args["final"] is not True
                or not isinstance(text, str) or len(text) > 64 or not text.isprintable()):
            return False
        phrase = text.strip().lower()
        if phrase.endswith((".", "!", "?")):
            phrase = phrase[:-1]
        if phrase not in {"stop", "cancel", "annuleer", "stop nu", "stop now", "please stop", "stop alsjeblieft"}:
            return False
        # Compare and signal under the same lock. Never retain a transcript,
        # resolve an implicit "latest" request, or cancel queued work.
        with self._condition:
            job = self._active
            if job is None or job.ident != ident or job.cancel.is_set():
                return False
            job.cancel.set()
            return True

    def cancel(self, ident):
        if type(ident) not in (int, str):
            return False
        with self._condition:
            job = self._requests.get(ident)
            if job is None:
                return False
            job.cancel.set()
            if self._active is job:
                return True
            # Removing the only job between two turn boundaries makes them
            # equivalent. Keep one reset without moving it past surviving work.
            index = next(i for i, queued in enumerate(self._pending) if queued is job)
            del self._pending[index]
            if (0 < index < len(self._pending) and self._pending[index - 1] is None
                    and self._pending[index] is None):
                del self._pending[index]
            self._requests.pop(ident)
            self._replying.add(ident)
            self._bytes -= job.size
        self._emit_reserved({"jsonrpc":"2.0", "id":ident, "result":refused("Cancelled before starting.")})
        return True

    def _run(self, job):
        if self._stale_turn(job):
            return refused("Turn invalidated before dispatch.")
        if (self._uncertain_reply_at is not None and job.started <= self._uncertain_reply_at
                and not self._observation_only(job)):
            return refused("An earlier action may have run without confirmation. Inspect the target before resubmitting.")
        if job.stopped():
            # Cancelled or out of time while it waited in this connection's queue.
            reply = refused(job.stopped() + " before dispatch.")
            reply["_meta"]["godspeed/timeout_origin"] = "queue"
            return reply
        mixed = job.tool == "batch" and uses_browser(job.args)
        isolated = job.tool == "browser_batch" and job.args.get("extended") is True
        if job.browser_owner is not None and not isolated and (mixed or job.tool in ("browser", "browser_batch")):
            # Enter the adapter scope before comparing owners. If rotation
            # happens after this check, nested browser calls still see it.
            with self.adapter.request_scope(job.cancel, job.deadline):
                if self.adapter.SESSION != job.browser_owner:
                    return refused("The browser session changed while queued. Read the current tabs first.")
                return self._dispatch(job, mixed)
        return self._dispatch(job, mixed)

    def _dispatch(self, job, mixed):
        if job.tool in ("driver_status", "local_review", "cua_verify"):
            handler = getattr(self, job.tool, None)
            if handler is None:
                return refused("Local observation is unavailable.")
            return handler(job)
        if job.tool == "iphone_batch":
            handler = getattr(self, "iphone_handler", None)
            if handler is None:
                return refused("The iPhone adapter is unavailable.")
            return handler(job)
        if mixed or job.tool in ("browser", "browser_batch"):
            # Older adapters do not have it.
            tidy = getattr(self.adapter, "reap_dead_sessions_once", None)
            if callable(tidy):
                tidy()
        if mixed:
            return self.workflow.run(job)
        if job.tool in ("browser", "browser_batch"):
            if not self.adapter:
                return refused("The Ardia browser adapter is unavailable.")
            if job.tool == "browser_batch":
                steps = job.args.get("steps")
                if isinstance(steps, list) and steps:
                    count = len(steps)
                    self.progress(job.ident, f"Ardia steps 1-{count} of {count}" if count > 1 else "Ardia step 1 of 1")
                result = self.adapter.handle_batch(_browser_output_options(job.args), cancelled=job.cancel, deadline=job.deadline)
                return _bound_browser_reply(job.args, result)
            return self.adapter.handle(job.args, cancelled=job.cancel, deadline=job.deadline)
        if self.channel.closed:
            return refused("The native connection is closed.")
        self.before_native(job)
        result = self.channel.call(job)
        if job.tool == "parallel_batches":
            return _bound_group_reply(job.args.get("jobs"), result)
        return result

    @staticmethod
    def _observation_only(job):
        if job.tool in ("driver_status", "local_review", "cua_verify"):
            return True
        if job.tool == "iphone_batch":
            return job.args.get("mode") in ("read", "query", "status", "inspect")
        if job.tool in ("query", "get_app_state", "list_apps", "wait_for"):
            return True
        if job.tool == "browser":
            action = job.args.get("action")
            return isinstance(action, str) and action.strip().lower() in _BROWSER_READS
        if job.tool == "browser_batch":
            steps = job.args.get("steps")
            return (isinstance(steps, list) and 1 <= len(steps) <= 120
                    and all(isinstance(step, dict) and isinstance(step.get("action"), str)
                            and step["action"].strip().lower() in _BROWSER_READS for step in steps))
        return job.tool == "batch" and set(job.args) == {"inspect_plan"}

    @staticmethod
    def _uncertain_delivery(result):
        if "_rpc_error" in result:
            return _rpc_delivery(result["_rpc_error"]) == "outcome_unknown"
        meta = result.get("_meta")
        return (isinstance(meta, dict) and "godspeed/delivery_state" in meta
                and (not _consistent_delivery(meta, "godspeed/")
                     or meta["godspeed/delivery_state"] == "outcome_unknown"))

    def _serve(self):
        while True:
            with self._condition:
                self._condition.wait_for(lambda: self._pending or self._closing)
                if self._closing:
                    break
                self._active = job = self._pending.popleft()
                dequeued = time.monotonic()
            if job is None:
                try:
                    self.channel.send({"jsonrpc":"2.0","method":"notifications/turn-ended",
                                       "params":{"type":"agent-turn-complete"}})
                except (OSError, ValueError):
                    # The child may still hold the previous turn's references.
                    # Retire only this native connection. The independent
                    # browser adapter may still serve its own requests.
                    self.channel.retire_input()
                continue
            try:
                self.start(job)
                if self._stale_turn(job):
                    result = refused("Turn invalidated before dispatch.")
                else:
                    result = self._retry_guard.run(job, self._run, self._observation_only(job))
                if not isinstance(result, dict):
                    raise TypeError("Bad route result")
            except Exception:
                result = refused("The workflow stopped before a complete reply.", unknown=True)
            # A backend may ignore cancellation or finish while the turn changes.
            # Do not publish a late success as evidence for the replacement turn.
            if self._stale_turn(job) and not result.get("isError"):
                result = refused("Turn superseded. Inspect the target before continuing.",
                                 unknown=not self._observation_only(job))
            with suppress(Exception):
                # Timing is evidence only. It can never cost the reply.
                _add_queue_time(result, dequeued - job.started)
            response = {"jsonrpc":"2.0", "id":job.ident}
            if "_rpc_error" in result:
                response["error"] = result["_rpc_error"]
            else:
                response["result"] = result
            with suppress(Exception):
                self.end(job, response)
            with self._condition:
                # Reserve the reply while holding the same lock as turn takeover.
                # The end hook can give the host time to start a replacement turn.
                if (self._turn_invalidation and job.turn is not None
                        and not self._turn_is_current(job.turn) and not result.get("isError")):
                    result = refused("Turn superseded. Inspect the target before continuing.",
                                     unknown=not self._observation_only(job))
                    with suppress(Exception):
                        _add_queue_time(result, dequeued - job.started)
                    response = {"jsonrpc":"2.0", "id":job.ident, "result":result}
                uncertain_stop = self._uncertain_delivery(result) and not self._observation_only(job)
                self._active = None
                self._requests.pop(job.ident, None)
                self._bytes -= job.size
                self._condition.notify_all()
                closing = self._closing
                if not closing:
                    self._replying.add(job.ident)
            if not closing:
                self._emit_reserved(response)
                if uncertain_stop:
                    # Only this worker dispatches jobs. A submission can begin
                    # during output or finish serialization after the queue was
                    # inspected, so compare its start with the completed reply.
                    self._uncertain_reply_at = time.monotonic()

        # The caller may have already exhausted its bounded join. Only the
        # worker knows that the last browser operation has now drained.
        self._cleanup_once()

    def _cleanup_once(self, *, retry=False):
        with self._condition:
            if self._cleanup_state == "confirmed":
                return True
            if self._cleanup_state == "running" or (self._cleanup_state == "failed" and not retry):
                return False
            self._cleanup_state = "running"
        # Browser shutdown can block, so keep it outside the queue lock.
        try:
            options = {"expected_owner":self._cleanup_owner} if self._cleanup_owner is not None else {}
            confirmed = self.adapter is None or self.adapter.close_session(**options) is True
        except Exception:
            confirmed = False
        with self._condition:
            self._cleanup_state = "confirmed" if confirmed else "failed"
        return confirmed

    def _stop_accepting(self):
        with self._condition:
            # Keep the first shutdown target across the worker drain and
            # explicit retries, even if another caller rotates the adapter.
            if not self._closing:
                owner = getattr(self.adapter, "SESSION", None)
                if isinstance(owner, str):
                    self._cleanup_owner = owner
            self._closing = True
            for job in self._requests.values():
                job.cancel.set()
            # A queued job will never reach the worker's accounting block.
            # Release it here, leaving the active job to drain exactly once.
            while self._pending:
                queued = self._pending.popleft()
                if queued is not None:
                    self._requests.pop(queued.ident)
                    self._bytes -= queued.size
            self._condition.notify_all()

    def close(self):
        # Only a separate close after a reported failure can retry cleanup.
        # Joining a worker that just failed must not double the shutdown budget.
        with self._condition:
            retry = self._cleanup_state == "failed"
        self._stop_accepting()
        # Leave time for an isolated replay to release its own session. The
        # normal path drains in a single cancellation poll, even at EOF.
        self._worker.join(timeout=28)
        self.channel.disconnect()
        if self._worker.is_alive():
            return False
        return self._cleanup_once(retry=retry)
