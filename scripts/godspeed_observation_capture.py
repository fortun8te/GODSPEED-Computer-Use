"""Private, filtered local observations for later Godspeed analysis.

Never store screenshots, raw arguments, clipboard data or editable-field values.
An acknowledgement and a changed observation are not task-success labels.

Configuration: ``ObservationCapture(directory, max_bytes, directory_max_bytes,
metadata_only=None, max_tracked_apps=128)``. ``metadata_only=None`` reads
``GODSPEED_CAPTURE_METADATA_ONLY`` (only ``0``/``false``/``no``/``off`` opt into filtered text) once at construction. Metadata-only records keep
digests, role counts, receipts and ``navigation_key`` but never store
visible text or raw click labels.
"""
import collections
import datetime
import hashlib
import hmac
import json
import os
import re
import secrets
import threading
import uuid
from pathlib import Path

TOOLS = frozenset({"browser_batch", "parallel_batches", "get_app_state", "query", "click", "batch", "handoff", "browser", "press_key", "press_menu", "set_value", "type_text", "scroll", "select_text", "drag", "wait_for", "open", "list_apps", "perform_secondary_action"})
ROLES = frozenset({"button", "text", "text field", "text area", "secure text field", "toggle button", "check box", "radio button", "menu button", "menu", "menu item", "scroll area", "table", "row", "column", "list", "image", "slider", "pop up button", "standard window", "window", "group", "unknown", "link", "combo box", "tab group"})
_KEYS = sorted(ROLES, key=len, reverse=True)
_NODE = re.compile(r"^(\s*)\d+\s+(.*)$")
_EDITABLE = re.compile(r"^(?:secure\s+)?(?:text field|text area|search field|combo box|editable text)\b", re.I)
_SECURE = re.compile(r"\b(password|passcode|passphrase|wachtwoord|secure text|one.time.code|verification code|otp|totp|2fa|mfa|two.factor|authenticator|cvv|cvc|pin|iban|credit card|social security|access[ _-]?token|refresh[ _-]?token|auth[ _-]?token|api[ _-]?key|client[ _-]?secret|private[ _-]?key|verificatiecode)\b", re.I)
_SECRET = re.compile(r"(?i)(?:\b[\w.+-]{1,128}@[\w.-]{1,160}\.[a-z]{2,24}\b|\b(?:sk-|ghp_|github_pat_|xox[baprs]-)[a-z0-9_\-]{8,}|\b(?:bearer\s+)[a-z0-9._\-]+|\beyJ[a-zA-Z0-9_\-]{8,}\.[a-zA-Z0-9_\-]{8,}\.[a-zA-Z0-9_\-]{8,}|\bAKIA[0-9A-Z]{16}\b|-----BEGIN[^-]*PRIVATE KEY-----|\b(?:api[_ -]?key|access[_ -]?token|auth[_ -]?token|password|passwd|passcode|passphrase|secret|credential|private[_ -]?key|pin|cvv|cvc|otp|one-time code)\s*[:=]\s*\S+)")
_METADATA_ENV = "GODSPEED_CAPTURE_METADATA_ONLY"
_TEXT_OPT_IN = frozenset({"0", "false", "no", "off"})
_DEFAULT_MAX_TRACKED_APPS = 128
_MAX_TRACKED_APPS_LIMIT = 10000
_MAX_STATE_CHARS = 2_000_000
_MAX_STATE_LINES = 20000
_MAX_DIGEST_BYTES = 1_048_576
_MAX_LABEL_SCAN_CHARS = 4096
_MAX_INPUT_SCAN_DEPTH = 10
_MAX_INPUT_SCAN_ITEMS = 1000
_TYPING_TOOLS = frozenset({"type_text", "write", "input", "enter_text", "type"})
_KEY_TOOLS = frozenset({"press_key", "key", "press", "keypress", "hotkey", "shortcut", "key_press", "send_key"})
_SET_TOOLS = frozenset({"set_value", "set"})
_CONTAINER_TOOLS = frozenset({"batch", "handoff", "fill", "fill_form", "form", "parallel_batches", "browser_batch"})
_TYPING_TEXT_KEYS = ("text", "content", "value", "input", "string", "message", "body")
_SET_VALUE_KEYS = ("value", "text", "content", "new_value", "newValue", "to")
_KEY_ARG_KEYS = ("key", "keys", "shortcut", "combo", "hotkey", "combination", "keystroke", "press", "keypress", "key_combo", "key_combination")
_GENERIC_TEXT_KEYS = ("text", "content", "value", "values", "input", "string", "message", "body", "new_value", "newValue", "fields")
STAGE_KEYS = ("queue_ms", "model_load_ms", "infer_ms", "settle_ms", "verify_ms")
MAX_STAGE_MS = 86_400_000
TIMEOUT_ORIGINS = frozenset({"queue", "model", "action", "settle", "verify", "host"})
HANDOFF_CATEGORIES = frozenset({"verified", "already_satisfied", "needs_host", "guard_refusal", "malformed_request", "stale_observation", "budget_exceeded", "helper_busy", "execution_error", "cancelled"})
_BROWSER_TYPING_ACTIONS = frozenset({"paste", "type", "fill_field", "fill", "fill_form", "set_value", "input", "write", "insert_text", "send_keys"})
# What a batch step may do without supplying text of its own, and every name its list of steps goes by.
_QUIET_STEP_TOOLS = TOOLS - {"set_value", "type_text", "batch", "handoff", "parallel_batches", "browser_batch", "browser"}
_STEP_LISTS = ("steps", "actions", "calls", "commands", "plan", "sequence", "tool_calls", "tasks", "operations", "batches")
_ENVELOPES = ("args", "arguments", "params")
_SYMBOL_REPLACEMENTS = (("⌘", "cmd+"), ("⌃", "ctrl+"), ("⌥", "alt+"), ("⇧", "shift+"))


def handoff_counts(value):
    """Fixed schema shared by capture and indexing. Missing counts remain unknown."""
    keys = ("rules", "model", "chooser", "recipe")
    if (isinstance(value, dict) and all(type(value.get(k)) is int and
            0 <= value[k] <= (1 if k == "recipe" else 120) for k in keys)):
        return {k: value[k] for k in keys}
    return None


def stage_values(value):
    """Known stages with plain in-range numbers only, so text can never ride along."""
    if not isinstance(value, dict):
        return {}
    # The range test also rejects NaN and infinity, without overflowing on huge ints.
    return {k: round(value[k]) for k in STAGE_KEYS
            if type(value.get(k)) in (int, float) and 0 <= value[k] <= MAX_STAGE_MS}


def closed_label(value, allowed):
    return value if isinstance(value, str) and value in allowed else None


class ObservationCapture:
    def __init__(self, directory=None, max_bytes=20 * 1024 * 1024, directory_max_bytes=2 * 1024 * 1024 * 1024, *, metadata_only=None, max_tracked_apps=_DEFAULT_MAX_TRACKED_APPS):
        self.directory = Path(directory or (Path.home() / ".godspeed" / "observations"))
        self.session = str(uuid.uuid4())
        self.key = secrets.token_bytes(32)
        self.max_bytes = max_bytes
        self.directory_max_bytes = directory_max_bytes
        if metadata_only is None:
            metadata_only = str(os.environ.get(_METADATA_ENV, "")).strip().lower() not in _TEXT_OPT_IN
        self.metadata_only = bool(metadata_only)
        try:
            tracked = int(max_tracked_apps)
        except (TypeError, ValueError):
            tracked = _DEFAULT_MAX_TRACKED_APPS
        self.max_tracked_apps = max(1, min(tracked, _MAX_TRACKED_APPS_LIMIT))
        self.sequence = 0
        self.states = {}
        self.actions = {}
        self.content_suspended = False
        self.directory_full = False
        self.lock = threading.Lock()

    def _touch(self, container, key):
        if key in container:
            container[key] = container.pop(key)

    def _store(self, container, key, value):
        if key in container:
            del container[key]
        elif len(container) >= self.max_tracked_apps:
            oldest = next(iter(container), None)
            if oldest is not None:
                container.pop(oldest, None)
        container[key] = value

    def digest(self, text):
        data = str(text).encode("utf-8", "replace")
        if len(data) > _MAX_DIGEST_BYTES:
            data = data[:524288] + b"\x00" + str(len(data)).encode() + b"\x00" + data[-131072:]
        return hmac.new(self.key, data, hashlib.sha256).hexdigest()[:24]

    @staticmethod
    def state_text(response):
        result = response.get("result")
        if not isinstance(result, dict):
            return None
        for item in result.get("content", []):
            if isinstance(item, dict) and item.get("type") == "text":
                value = item.get("text")
                if isinstance(value, str) and value.startswith("App=") and "\nWindow:" in value[:1000]:
                    return value
        return None

    @staticmethod
    def roles(text):
        counts = collections.Counter()
        if len(text) > _MAX_STATE_CHARS:
            text = text[:_MAX_STATE_CHARS]
        for number, line in enumerate(text.splitlines()):
            if number >= _MAX_STATE_LINES:
                break
            line = re.sub(r"^\s*\d+\s+", "", line, count=1).lower()
            for role in _KEYS:
                if line == role or line.startswith(role + " ") or line.startswith(role + ","):
                    counts[role.replace(" ", "_")] += 1
                    break
        return dict(sorted(counts.items()))

    def remember_inputs(self, tool, args):
        """Stop content recording after input so later echoes are not retained."""
        if not isinstance(args, dict):
            return
        budget = [_MAX_INPUT_SCAN_ITEMS]
        self._remember_args(tool, args, 0, budget)
        if budget[0] <= 0:
            self.content_suspended = True  # not everything was looked at

    def _remember_args(self, tool, args, depth, budget):
        if self._too_much(depth, budget):
            return
        name = tool.lower() if isinstance(tool, str) else ""
        if name == "clipboard":
            self.content_suspended = True
            return
        if name == "browser":
            action = args.get("action")
            action = action.lower() if isinstance(action, str) else ""
            if action in _BROWSER_TYPING_ACTIONS:
                # Typing or pasting through the browser can echo into any
                # later window, so suspend even if the payload field is
                # named in an unexpected way.
                self.content_suspended = True
            if action == "key":
                self._remember_keys(args, depth, budget)
            self._remember_containers(args, depth, budget)
            return
        if name in _KEY_TOOLS:
            self._remember_keys(args, depth, budget)
            self._remember_named(args, _TYPING_TEXT_KEYS, depth, budget)
            self._remember_containers(args, depth, budget)
            return
        if name in _TYPING_TOOLS:
            self._remember_named(args, _TYPING_TEXT_KEYS, depth, budget)
            self._remember_containers(args, depth, budget)
            return
        if name in _SET_TOOLS or name == "fill":
            self._remember_named(args, _SET_VALUE_KEYS, depth, budget)
            self._remember_containers(args, depth, budget)
            return
        if name in _CONTAINER_TOOLS or name not in TOOLS:
            # Containers nest further inputs. Unrecognized tools fail
            # closed on text-bearing fields. Known read and click tools
            # keep their label arguments usable for navigation keys.
            # Check text under done_when is never scanned as input.
            self._remember_named(args, _GENERIC_TEXT_KEYS, depth, budget)
            self._remember_keys(args, depth, budget)
            self._remember_containers(args, depth, budget)
            return
        self._remember_containers(args, depth, budget)

    def _too_much(self, depth, budget):
        """Input that is too long or too deep to look through counts as typed text."""
        if depth <= _MAX_INPUT_SCAN_DEPTH and budget[0] > 0:
            return False
        self.content_suspended = True
        return True

    def _remember_named(self, args, keys, depth, budget):
        for key in keys:
            if key in args:
                self._scan_value(args[key], depth + 1, budget)

    def _remember_containers(self, args, depth, budget):
        for key in ("values", "fields"):
            if key in args:
                self._scan_value(args[key], depth + 1, budget)
        for key in _STEP_LISTS:
            steps = args.get(key)
            if isinstance(steps, str) and steps:
                self.content_suspended = True  # the driver also reads a list written as text
            for step in steps if isinstance(steps, list) else ():
                if self._too_much(depth, budget):
                    return
                budget[0] -= 1
                if isinstance(step, dict):
                    self._remember_step(step, depth + 1, budget)
                elif isinstance(step, str) and step:
                    self.content_suspended = True

    def _remember_step(self, step, depth, budget):
        """The driver reads a step in many spellings. Only a plainly named tool that types nothing is let through."""
        flat = dict(step)
        for key in _ENVELOPES:
            inner = flat.pop(key, None)
            if isinstance(inner, dict):
                flat.update(inner)
            elif inner:
                self.content_suspended = True
                return
        name = flat.get("tool")
        if isinstance(name, str) and name in _QUIET_STEP_TOOLS:
            # A click or a check with a value of its own is an odd one, so that value counts as typed.
            self._remember_named(flat, ("value", "new_value", "newValue"), depth, budget)
            if name == "press_key":
                self._remember_keys(flat, depth, budget)
            self._remember_containers(flat, depth, budget)
        elif isinstance(name, str) and name in TOOLS:
            self._remember_args(name, flat, depth, budget)
        else:
            self._scan_value({key: value for key, value in flat.items() if key not in ("app", "window_id")}, depth, budget)

    def _remember_keys(self, args, depth, budget):
        for key in _KEY_ARG_KEYS:
            if key in args:
                self._scan_keys(args[key], depth + 1, budget)

    def _scan_keys(self, value, depth, budget):
        if self._too_much(depth, budget):
            return
        if isinstance(value, str):
            if self._key_types_text(value):
                self.content_suspended = True
        elif isinstance(value, dict):
            for item in value.values():
                budget[0] -= 1
                self._scan_keys(item, depth + 1, budget)
        elif isinstance(value, (list, tuple, set, frozenset)):
            for item in value:
                budget[0] -= 1
                self._scan_keys(item, depth + 1, budget)

    @staticmethod
    def _key_types_text(spec):
        if not isinstance(spec, str) or not spec:
            return False
        if len(spec) == 1:
            return spec == " " or spec.isprintable()
        text = spec.strip().lower()
        if not text or text == "paste":
            return text == "paste"
        for symbol, word in _SYMBOL_REPLACEMENTS:
            text = text.replace(symbol, word)
        text = re.sub(r"\s+", "", text)
        tokens = [token for token in re.split(r"[+\-]", text) if token]
        if not tokens:
            return False
        last = tokens[-1]
        return len(last) == 1 and last.isprintable()

    def _scan_value(self, value, depth, budget):
        if self._too_much(depth, budget):
            return
        if isinstance(value, str):
            if value:
                # Echoes can be transformed, split across controls, or
                # later sent as messages. Stop recording text for this
                # connection after any supplied input.
                self.content_suspended = True
        elif isinstance(value, dict):
            for item in value.values():
                budget[0] -= 1
                self._scan_value(item, depth + 1, budget)
        elif isinstance(value, (list, tuple, set, frozenset)):
            for item in value:
                budget[0] -= 1
                self._scan_value(item, depth + 1, budget)

    def filtered_state(self, state):
        # Secure windows may have values in unexpected descendants: omit all content.
        if self.metadata_only or self.content_suspended:
            return None
        if len(state) > _MAX_STATE_CHARS or _SECURE.search(state):
            return None
        output = []
        skipped_indent = None
        for line_number, line in enumerate(state.splitlines()):
            if line_number >= _MAX_STATE_LINES:
                break
            match = _NODE.match(line)
            if match:
                indent = len(match.group(1).expandtabs(4))
                if skipped_indent is not None and indent > skipped_indent:
                    continue
                skipped_indent = None
                if _EDITABLE.match(match.group(2)):
                    output.append(match.group(1) + "editable field [redacted]")
                    skipped_indent = indent
                    continue
            elif skipped_indent is not None and (line.startswith(" ") or line.startswith("\t")):
                continue
            if "focused ui element" in line.lower() and re.search(r"(?:secure\s+)?(?:text field|text area|search field|combo box|editable text)\b", line, re.I):
                output.append("Focused editable field [redacted]")
            else:
                output.append(line)
        text = "\n".join(output)
        return _SECRET.sub("[sensitive value redacted]", text)[:16000]

    def _label_text(self, value):
        if not isinstance(value, str) or self.content_suspended:
            return None
        text = value[:_MAX_LABEL_SCAN_CHARS]
        if _SECURE.search(text):
            return None
        return _SECRET.sub("[sensitive value redacted]", text)[:200]

    def safe_label(self, value):
        if self.metadata_only:
            return None
        return self._label_text(value)

    def record(self, tool, args, response, duration_ms, *, browser=False, validated=False):
        try:
            self._record(tool, args, response, duration_ms, browser, validated)
        except Exception:
            # Recording must never change or delay an action's outcome.
            return False
        return True

    def _record(self, tool, args, response, duration_ms, browser, validated):
        args = args if isinstance(args, dict) else {}
        response = response if isinstance(response, dict) else {}
        browser = browser or tool in ("browser", "browser_batch")
        original_tool = tool
        tool = tool if tool in TOOLS else "other"
        app = args.get("app") if isinstance(args.get("app"), str) else None
        app_key = self.digest(app.lower()) if app else None
        result = response.get("result") if isinstance(response.get("result"), dict) else {}
        error = bool(response.get("error") or result.get("isError"))
        with self.lock:
            # A browser or template can echo input into any later window.
            if browser or tool == "parallel_batches" or args.get("templates") or args.get("values"):
                self.content_suspended = True
            self.remember_inputs(original_tool, args)
            self.sequence += 1
            row = {"schema": 1, "session": self.session, "sequence": self.sequence,
                   "timestamp": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="milliseconds"),
                   "tool": tool, "app_session_key": app_key,
                   "duration_ms": max(0, round(duration_ms, 1)),
                   "response": "error" if error else "acknowledged",
                   "task_verification": "not_checked",
                   "content_mode": "metadata_only" if self.metadata_only else "filtered_visible_text"}
            meta = result.get("_meta")
            meta = meta if isinstance(meta, dict) else {}
            delivery = meta.get("godspeed/delivery_state")
            if delivery in ("verified", "acknowledged", "not_sent", "outcome_unknown"):
                row["delivery"] = delivery
            stages = stage_values(meta.get("godspeed/stages"))
            if stages:
                row["stages"] = stages
            origin = closed_label(meta.get("godspeed/timeout_origin"), TIMEOUT_ORIGINS)
            if origin:
                row["timeout_origin"] = origin
            outcome = closed_label(meta.get("godspeed/handoff_category"), HANDOFF_CATEGORIES)
            if outcome and tool == "handoff":
                row["handoff_category"] = outcome
            if browser:
                row["content_mode"] = "metadata_only"
                row["route"] = "mixed" if tool == "batch" else "ardia"
                steps = args.get("steps")
                row["step_count"] = len(steps) if isinstance(steps,list) else 0
                data = result.get("structuredContent")
                if isinstance(data,dict):
                    for key in ("planned_steps","completed_steps"):
                        if type(data.get(key)) is int and 0 <= data[key] <= 120:
                            row[key] = data[key]
                    if type(data.get("cleanup_confirmed")) is bool:
                        row["cleanup_confirmed"] = data["cleanup_confirmed"]
                    if validated is True and not error and isinstance(data.get("passed_checks"),list):
                        row["passed_check_count"] = len(data["passed_checks"])
                self._append(row)
                return
            row["route"] = "native"
            if tool == "handoff":
                counts = handoff_counts(meta.get("godspeed/handoff"))
                if counts is not None:
                    row["handoff_counts"] = counts
            if validated is True and not error and args.get("done_when") and not meta.get("godspeed/error_code"):
                batch = meta.get("godspeed/batch")
                handoff = meta.get("godspeed/handoff")
                if tool == "batch" and isinstance(batch,dict) and batch.get("completion") == "verified" and delivery == "verified":
                    row["task_verification"] = "receipt_verified"
                if tool == "handoff" and isinstance(handoff,dict):
                    if delivery == "verified" and handoff.get("verified") == 1:
                        row["task_verification"] = "receipt_verified"
                    elif delivery == "not_sent" and handoff.get("already_satisfied") == 1:
                        row["task_verification"] = "already_satisfied"
            if tool in {"click", "query", "set_value", "select_text", "scroll", "perform_secondary_action"}:
                row["target_method"] = next((key for key in ("ref", "label", "element_index", "x") if key in args), "unspecified")
                if isinstance(args.get("label"), str):
                    row["target_session_key"] = self.digest(args["label"])
                    if tool == "click":
                        label = self.safe_label(args["label"])
                        if label is not None: row["target_label"] = label
            if tool in {"batch", "handoff"}:
                row["step_count"] = len(args.get("steps", [])) if isinstance(args.get("steps"), list) else 0
                row["check_requested"] = bool(args.get("done_when"))
                if tool == "batch" and isinstance(args.get("steps"), list):
                    steps = []
                    labels_ok = []
                    for step in args["steps"][:100]:
                        if not isinstance(step, dict): continue
                        value = step.get("tool")
                        action = value if isinstance(value, str) and value in TOOLS else "other"
                        summary = {"tool": action, "execution": "unknown"}
                        if action == "click":
                            label = self._label_text(step.get("label"))
                            labels_ok.append(bool(label))
                            if label is not None and not self.metadata_only:
                                summary["target_label"] = label
                        steps.append(summary)
                    if (args.get("pin_window") is True and app_key and 2 <= len(steps) <= 40
                            and len(steps)==len(args["steps"]) and args.get("done_when")
                            and not self.content_suspended and not args.get("remember")
                            and all(step["tool"]=="click" for step in steps) and all(labels_ok)
                            and all(set(step)<= {"tool","label"} for step in args["steps"])):
                        # Session-keyed only. Never persist completion text or infer authority to replay.
                        # Digests stay available in metadata-only mode; raw labels do not.
                        row["navigation_key"]=self.digest(json.dumps(
                            [app_key,args["steps"],args["done_when"]],sort_keys=True))
                    row["requested_steps"] = steps
            if tool in {"click", "set_value", "type_text", "press_key", "press_menu", "scroll", "select_text", "drag", "batch", "handoff", "perform_secondary_action"} and app_key:
                state_row = self.states.get(app_key)
                row["prior_observation"] = state_row.get("sequence") if state_row else None
                if state_row is not None:
                    self._touch(self.states, app_key)
                self._store(self.actions, app_key, {"sequence": self.sequence, "state": state_row.get("digest") if state_row else None})
            state = self.state_text(response) if tool == "get_app_state" and not error else None
            if state is not None and app_key:
                digest = self.digest(state)
                row["roles"] = self.roles(state)
                filtered = self.filtered_state(state)
                if filtered is not None:
                    row["visible_state"] = filtered
                else:
                    row["content_omitted"] = True
                action = self.actions.pop(app_key, None)
                if action:
                    row["after_action"] = action["sequence"]
                    row["view_changed"] = None if action["state"] is None else digest != action["state"]
                self._store(self.states, app_key, {"sequence": self.sequence, "digest": digest})
            self._append(row)

    def _append(self, row):
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        if self.directory.is_symlink():
            raise OSError("observation directory is a symlink")
        os.chmod(self.directory, 0o700)
        if self.directory_full:
            raise OSError("observation directory full; existing records preserved")
        if self.sequence == 1 or self.sequence % 128 == 0:
            total = sum(p.stat().st_size for p in self.directory.glob("*.jsonl") if p.is_file() and not p.is_symlink())
            if total >= self.directory_max_bytes:
                self.directory_full = True
                raise OSError("observation directory full; existing records preserved")
        path = self.directory / (self.session + ".jsonl")
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | getattr(os, "O_NOFOLLOW", 0), 0o600)
        try:
            os.fchmod(fd, 0o600)
            data = (json.dumps(row, separators=(",", ":"), sort_keys=True) + "\n").encode()
            if os.fstat(fd).st_size + len(data) > self.max_bytes:
                raise OSError("observation session full; existing records preserved")
            offset = 0
            while offset < len(data):
                written = os.write(fd, data[offset:])
                if written <= 0:
                    raise OSError("incomplete observation write")
                offset += written
        finally:
            os.close(fd)
