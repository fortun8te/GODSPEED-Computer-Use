#!/usr/bin/env python3
"""Unfamiliar long-horizon interactive benchmark:
Agent A (Native Codex CUA) vs Agent B (Godspeed 1.3.0 CUA)
on a freshly compiled, never-before-seen macOS AppKit app (MacOSFourTaskFixture)
with 4 distinct real GUI subtasks (Calculator, Document editor, Folder creation, File selection).

Identical gpt-6-luna model, identical reasoning effort, identical high-level prompt (NO handholding),
independent programmatic state verification, and foreground disturbance tracking.
"""
import argparse
import json
import os
import plistlib
import subprocess
import tempfile
import time
from pathlib import Path
from uuid import uuid4

FIXTURE_SRC = Path(__file__).with_name("tests") / "fixtures" / "MacOSFourTaskFixture.swift"
DOCUMENT = "The first benchmark line.\nThe second benchmark line."


def compile_fixture(root: Path) -> tuple[str, Path]:
    identifier = "dev.godspeed.unfamiliar." + uuid4().hex[:10]
    contents = root / "Unfamiliar Bench App.app" / "Contents"
    binary = contents / "MacOS" / "UnfamiliarBenchApp"
    binary.parent.mkdir(parents=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": identifier,
        "CFBundleExecutable": binary.name,
        "CFBundleName": "Unfamiliar Bench App",
        "CFBundlePackageType": "APPL",
        "LSUIElement": True,
    }))
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", str(FIXTURE_SRC), "-o", str(binary)], check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", str(contents.parent)], check=True, capture_output=True)
    return identifier, binary


def launch_fixture(binary: Path, workdir: Path, state_file: Path) -> subprocess.Popen:
    (workdir / "target-file.txt").write_text("hello\n")
    env = {
        **os.environ,
        "GODSPEED_BENCH_FIXTURE_ROOT": str(workdir),
    }
    proc = subprocess.Popen([str(binary)], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    deadline = time.monotonic() + 8.0
    while time.monotonic() < deadline:
        if state_file.exists() and state_file.stat().st_size > 2:
            break
        time.sleep(0.1)
    time.sleep(0.4)
    return proc


def check_receipts(workdir: Path, state_file: Path) -> dict:
    try:
        state = json.loads(state_file.read_text())
    except Exception:
        state = {}
    checks = {
        "calc_888": state.get("answer") == 888,
        "document_two_lines": state.get("document") == DOCUMENT,
        "folder_created": (workdir / "Benchmark folder").is_dir(),
        "file_selected": state.get("selected") == "target-file.txt",
    }
    return {
        "passed_count": sum(checks.values()),
        "total": len(checks),
        "all_passed": all(checks.values()),
        "checks": checks,
        "activations": state.get("activations", -1),
    }


def run_arm(arm: str, model: str, effort: str, bundle_id: str, timeout: float = 180.0) -> dict:
    prompt = (
        f"You are operating an unfamiliar macOS app named 'Unfamiliar Bench App' (bundle id: {bundle_id}) "
        f"which is already running. Using ONLY your computer-use tools (NO shell/terminal commands, NO python, NO filesystem writes), "
        f"complete ALL FOUR tasks inside that app window:\n"
        f"1. Use its calculator buttons to compute 37 × 24 (so the result is 888).\n"
        f"2. Write exactly two lines into its document field:\n"
        f"The first benchmark line.\n"
        f"The second benchmark line.\n"
        f"3. Enter 'Benchmark folder' as the folder name and create the folder.\n"
        f"4. Select 'target-file.txt' in the file list.\n"
        f"Work in the background if your tools allow it (prefer batching or handoff if available to minimize turns). "
        f"When all four are verified, reply with a short JSON object {{\"done\": true}}."
    )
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
    else:
        cmd += [
            "-c", "mcp_servers.godspeed.enabled=true",
            "-c", "mcp_servers.computer-use.enabled=false",
            "-c", 'plugins."computer-use@openai-bundled".enabled=false',
        ]
    cmd.append(prompt)

    t0 = time.perf_counter()
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        wall_ms = (time.perf_counter() - t0) * 1000.0
    except subprocess.TimeoutExpired:
        return {"arm": arm, "ok": False, "error": f"timeout {timeout}s", "wall_ms": round(timeout * 1000, 1),
                "turns": 0, "tool_calls": 0, "tools": [], "input_tokens": 0, "cached_input_tokens": 0, "output_tokens": 0, "total_tokens": 0}

    in_tok = cached_tok = out_tok = turns = 0
    tools = []
    final_text = ""
    for line in p.stdout.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            ev = json.loads(line)
        except Exception:
            continue
        et = ev.get("type", "")
        if et == "turn.completed":
            turns += 1
            u = ev.get("usage") or {}
            in_tok += int(u.get("input_tokens", 0))
            cached_tok += int(u.get("cached_input_tokens", 0))
            out_tok += int(u.get("output_tokens", 0))
        elif et in ("item.started", "item.completed"):
            item = ev.get("item") or {}
            it = item.get("type", "")
            if et == "item.completed" and it == "agent_message":
                final_text = item.get("text") or final_text
            elif et == "item.started" and it in ("mcp_tool_call", "command_execution", "tool_call"):
                tname = item.get("tool") or item.get("name") or it
                srv = item.get("server") or ""
                tools.append(f"{srv}:{tname}" if srv else tname)

    return {
        "arm": arm,
        "ok": p.returncode == 0,
        "wall_ms": round(wall_ms, 1),
        "turns": turns,
        "tool_calls": len(tools),
        "tools": tools,
        "input_tokens": in_tok,
        "cached_input_tokens": cached_tok,
        "output_tokens": out_tok,
        "total_tokens": in_tok + out_tok,
        "final_text": final_text.strip()[:300],
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default="gpt-6-luna")
    ap.add_argument("--effort", default="medium")
    ap.add_argument("--out", default="/tmp/godspeed-vs-codex-unfamiliar.json")
    ap.add_argument("--arms", nargs="+", default=["codex", "godspeed"])
    args = ap.parse_args()

    print(f"=== UNFAMILIAR 4-TASK LONG-HORIZON COMPETITION (model={args.model}, effort={args.effort}) ===")
    results = {}
    for arm in args.arms:
        with tempfile.TemporaryDirectory(prefix=f"ocu-unfamiliar-{arm}-") as td:
            root = Path(td)
            workdir = root / "work"
            workdir.mkdir()
            state_file = workdir / "state.json"
            bundle_id, binary = compile_fixture(root)
            proc = launch_fixture(binary, workdir, state_file)
            try:
                run = run_arm(arm, args.model, args.effort, bundle_id)
                receipt = check_receipts(workdir, state_file)
                run["receipt"] = receipt
                results[arm] = run
                print(
                    f"\n[{arm.upper():8s}] score={receipt['passed_count']}/{receipt['total']} "
                    f"wall={run['wall_ms']:.0f}ms calls={run['tool_calls']} "
                    f"tok={run['total_tokens']} (in={run['input_tokens']} cached={run['cached_input_tokens']} out={run['output_tokens']}) "
                    f"activations={receipt['activations']}"
                )
                print(f"  checks: {receipt['checks']}")
                print(f"  tools : {run['tools']}")
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except Exception:
                    proc.kill()

    Path(args.out).write_text(json.dumps({"model": args.model, "effort": args.effort, "results": results}, indent=2))
    print(f"\nSaved to {args.out}")


if __name__ == "__main__":
    main()
