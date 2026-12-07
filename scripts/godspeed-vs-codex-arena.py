#!/usr/bin/env python3
"""Head-to-head competitive arena: Agent A (Native Codex CUA) vs Agent B (Godspeed CUA).

Both agents run the EXACT same model, reasoning effort, prompt, and starting state via
`codex exec --json --ephemeral`, with strict MCP isolation so neither can call the other's tools.
Measures end-to-end wall time, exact token usage, tool calls, completion, and programmatic accuracy.
"""
import argparse
import json
import os
import subprocess
import sys
import time
from pathlib import Path

WORKFLOWS = [
    {
        "id": "electron_and_native",
        "held_out": False,
        "description": "Electron (T3 Code) + Native SwiftUI (PURE) multi-app state inspection",
        "prompt": (
            "Using ONLY your computer-use MCP tools (no shell commands), inspect the currently running apps "
            "'T3 Code (Beta)' and 'PURE'. Return a single compact JSON object with keys: "
            "t3_window_title (string), pure_window_title (string), and apps_checked (integer). "
            "Do not click, type, or activate any window."
        ),
        "expected_keys": ["t3_window_title", "pure_window_title", "apps_checked"],
    },
    {
        "id": "browser_and_extensionkit",
        "held_out": False,
        "description": "Chromium/Ardia + macOS System Settings (ExtensionKit) inspection",
        "prompt": (
            "Using ONLY your computer-use MCP tools (no shell commands), inspect the currently running apps "
            "'Ardia' and 'System Settings'. Return a single compact JSON object with keys: "
            "ardia_window_title (string) and settings_window_title (string). "
            "Do not click, type, or activate any window."
        ),
        "expected_keys": ["ardia_window_title", "settings_window_title"],
    },
    {
        "id": "heldout_spotify_opencode",
        "held_out": True,
        "description": "HELD-OUT: Spotify (Electron/CEF) + OpenCode (Electron) inspection",
        "prompt": (
            "Using ONLY your computer-use MCP tools (no shell commands), inspect the currently running apps "
            "'Spotify' and 'OpenCode'. Return a single compact JSON object with keys: "
            "spotify_window_title (string) and opencode_window_title (string). "
            "Do not click, type, or activate any window."
        ),
        "expected_keys": ["spotify_window_title", "opencode_window_title"],
    },
]


def run_agent(arm: str, model: str, effort: str, prompt: str, timeout: float = 120.0) -> dict:
    cmd = [
        "codex", "exec",
        "--json",
        "--ephemeral",
        "--skip-git-repo-check",
        "-m", model,
        "-c", f'model_reasoning_effort="{effort}"',
        "-c", 'sandbox_mode="danger-full-access"',
        "-c", 'approval_policy="never"',
    ]
    if arm == "codex":
        cmd += [
            "-c", "mcp_servers.godspeed.enabled=false",
            "-c", "mcp_servers.computer-use.enabled=true",
            "-c", 'plugins."computer-use@openai-bundled".enabled=true',
        ]
    elif arm == "godspeed":
        cmd += [
            "-c", "mcp_servers.godspeed.enabled=true",
            "-c", "mcp_servers.computer-use.enabled=false",
            "-c", 'plugins."computer-use@openai-bundled".enabled=false',
        ]
    else:
        raise ValueError(f"Unknown arm: {arm}")

    cmd.append(prompt)
    t0 = time.perf_counter()
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        wall_ms = (time.perf_counter() - t0) * 1000.0
    except subprocess.TimeoutExpired:
        return {
            "arm": arm,
            "ok": False,
            "error": f"timeout after {timeout}s",
            "wall_ms": round(timeout * 1000.0, 1),
            "tool_calls": 0,
            "tools": [],
            "input_tokens": 0,
            "cached_input_tokens": 0,
            "output_tokens": 0,
            "total_tokens": 0,
            "final_text": "",
        }

    input_tok = 0
    cached_tok = 0
    output_tok = 0
    tools = []
    final_text = ""
    errors = []

    for line in p.stdout.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            ev = json.loads(line)
        except Exception:
            continue
        etype = ev.get("type", "")
        if etype == "turn.completed":
            usage = ev.get("usage") or {}
            input_tok += int(usage.get("input_tokens", 0))
            cached_tok += int(usage.get("cached_input_tokens", 0))
            output_tok += int(usage.get("output_tokens", 0))
        elif etype in ("item.completed", "item.started"):
            item = ev.get("item") or {}
            itype = item.get("type", "")
            if etype == "item.completed" and itype == "agent_message":
                final_text = item.get("text") or final_text
            elif etype == "item.started" and itype in ("mcp_tool_call", "command_execution", "tool_call"):
                tname = item.get("tool") or item.get("name") or itype
                srv = item.get("server") or ""
                tools.append(f"{srv}:{tname}" if srv else tname)
        elif etype == "error":
            errors.append(str(ev.get("message") or ev))

    return {
        "arm": arm,
        "ok": p.returncode == 0 and bool(final_text.strip()),
        "rc": p.returncode,
        "error": "; ".join(errors) if errors else ("" if p.returncode == 0 else p.stderr[-300:]),
        "wall_ms": round(wall_ms, 1),
        "tool_calls": len(tools),
        "tools": tools,
        "input_tokens": input_tok,
        "cached_input_tokens": cached_tok,
        "output_tokens": output_tok,
        "total_tokens": input_tok + output_tok,
        "final_text": final_text.strip(),
    }


def check_json_keys(text: str, expected_keys: list[str]) -> bool:
    s = text.strip()
    start = s.find("{")
    end = s.rfind("}")
    if start == -1 or end == -1 or end <= start:
        return False
    try:
        obj = json.loads(s[start : end + 1])
    except Exception:
        return False
    return isinstance(obj, dict) and all(k in obj and obj[k] not in (None, "") for k in expected_keys)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default="gpt-6-luna")
    ap.add_argument("--effort", default="medium")
    ap.add_argument("--workflows", nargs="*", help="Subset of workflow IDs to run")
    ap.add_argument("--out", default="/tmp/godspeed-vs-codex-arena.json")
    ap.add_argument("--label", default="round1")
    args = ap.parse_args()

    selected = [w for w in WORKFLOWS if not args.workflows or w["id"] in args.workflows]
    print(f"=== HEAD-TO-HEAD ARENA [{args.label}] model={args.model} effort={args.effort} ===")
    rows = []
    for wf in selected:
        print(f"\n--- Workflow: {wf['id']} ({wf['description']}) ---")
        res_a = run_agent("codex", args.model, args.effort, wf["prompt"])
        res_a["checker_pass"] = check_json_keys(res_a["final_text"], wf["expected_keys"])
        print(f"  [Agent A: Codex   ] ok={res_a['ok']} pass={res_a['checker_pass']} wall={res_a['wall_ms']:7.1f}ms "
              f"calls={res_a['tool_calls']} tok={res_a['total_tokens']} (in={res_a['input_tokens']} cached={res_a['cached_input_tokens']} out={res_a['output_tokens']}) tools={res_a['tools']}")
        if res_a["error"]:
            print(f"    err: {res_a['error'][:200]}")

        res_b = run_agent("godspeed", args.model, args.effort, wf["prompt"])
        res_b["checker_pass"] = check_json_keys(res_b["final_text"], wf["expected_keys"])
        print(f"  [Agent B: Godspeed] ok={res_b['ok']} pass={res_b['checker_pass']} wall={res_b['wall_ms']:7.1f}ms "
              f"calls={res_b['tool_calls']} tok={res_b['total_tokens']} (in={res_b['input_tokens']} cached={res_b['cached_input_tokens']} out={res_b['output_tokens']}) tools={res_b['tools']}")
        if res_b["error"]:
            print(f"    err: {res_b['error'][:200]}")

        rows.append({"workflow": wf["id"], "held_out": wf["held_out"], "codex": res_a, "godspeed": res_b})

    report = {"label": args.label, "model": args.model, "effort": args.effort, "rows": rows}
    Path(args.out).write_text(json.dumps(report, indent=2))
    print(f"\nSaved arena report to {args.out}")


if __name__ == "__main__":
    main()
