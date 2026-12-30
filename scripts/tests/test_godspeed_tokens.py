import importlib.util
import json
from pathlib import Path
import stat
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location(
    "godspeed_tokens", Path(__file__).resolve().parents[1] / "godspeed_tokens.py")
tokens = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(tokens)


def codex(call, source, output, day="2026-01-02"):
    stamp = day + "T10:00:00Z"
    return [json.dumps({"timestamp": stamp, "payload": {"type": "custom_tool_call", "call_id": call, "input": source}}),
            json.dumps({"timestamp": stamp, "payload": {"type": "custom_tool_call_output", "call_id": call, "output": output}})]


def claude(call, tool, output, day="2026-01-02"):
    stamp = day + "T10:00:00Z"
    return [json.dumps({"timestamp": stamp, "message": {"content": [
                {"type": "tool_use", "id": call, "name": tool, "input": {"app": "Example"}}]}}),
            json.dumps({"timestamp": stamp, "message": {"content": [
                {"type": "tool_result", "tool_use_id": call, "content": output}]}})]


class TokenReportTests(unittest.TestCase):
    def test_counts_both_engines_the_same_way(self):
        lines = codex("a", 'await sky.press_key({key:"cmd+l"}); await sky.paste({text:"x"})', "y" * 400)
        lines += claude("b", "mcp__godspeed__batch", [{"type": "text", "text": "z" * 800}, {"type": "image", "source": {}}])
        report = {row["engine"]: row for row in tokens.summarize(tokens.rows(lines))}
        self.assertEqual(report["codex"]["reply_tokens_median"], 100)
        self.assertEqual(report["codex"]["keyboard_steps"], 2)
        self.assertEqual(report["godspeed"]["reply_tokens_total"], 200)
        self.assertEqual(report["godspeed"]["pictures"], 1)

    def test_skips_replies_that_mix_tools_and_broken_lines(self):
        mixed = codex("a", 'await sky.click({}); await tools.exec_command({cmd:"ls"})', "y")
        both = codex("b", "await sky.click({}); await tools.mcp__godspeed__batch({})", "y")
        other = claude("c", "mcp__other__batch", "y")
        self.assertEqual(list(tokens.rows(mixed + both + other + ["{sky", "[1]", '"mcp__godspeed__"'])), [])

    def test_report_holds_no_content(self):
        lines = codex("call-id", 'await sky.type_text({text:"fixture words"})', "window words")
        printed = json.dumps(tokens.summarize(tokens.rows(lines)))
        for private in ("fixture", "window words", "call-id"):
            self.assertNotIn(private, printed)

    def test_scan_honours_the_first_day_and_store_is_private(self):
        import datetime
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "log.jsonl").write_text("\n".join(
                codex("a", "sky.click({})", "y", "2026-01-01") + codex("b", "sky.click({})", "y", "2026-01-03")))
            found = list(tokens.scan([root, root / "missing"], datetime.date(2026, 1, 2)))
            self.assertEqual([row["day"] for row in found], ["2026-01-03"])
            target = root / "out" / "tokens.json"
            tokens.store(target, {"schema": 1})
            self.assertEqual(stat.S_IMODE(target.stat().st_mode), 0o600)
            self.assertEqual([p.name for p in target.parent.iterdir()], ["tokens.json"])


if __name__ == "__main__":
    unittest.main()
