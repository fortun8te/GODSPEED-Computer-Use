#!/usr/bin/env python3
"""Comprehensive, reproducible evaluation harness for GODSPEED across real macOS domains:
- Electron apps (T3 Code, Spotify)
- Chromium / Ardia web browser (AX vs Ardia native CLI)
- Native macOS / SwiftUI apps (System Settings, PURE, list_apps)
- Parallel multi-app throughput (concurrent vs sequential)
- Token consumption (compact vs standard vs Codex raw baseline)
- Mach AX IPC efficiency (batch reads, single reads, settable/action IPCs)
- Process RAM (RSS)

Outputs a reproducible JSON report + human-readable comparison table.
"""
import argparse
import concurrent.futures
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path

GODSPEED_BIN = "/Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse"
ARDIA_BIN = os.path.expanduser("~/.local/bin/ardia")


def parse_timing_stderr(stderr: str) -> dict:
    metrics = {}
    for line in stderr.splitlines():
        m_time = re.search(r"timing\s+(\S+)\s+([0-9.]+)ms", line)
        if m_time:
            k, v = m_time.group(1), float(m_time.group(2))
            metrics[k] = metrics.get(k, 0.0) + v
        m_cnt = re.search(r"count\s+(\S+)\s+(\d+)", line)
        if m_cnt:
            k, v = m_cnt.group(1), int(m_cnt.group(2))
            metrics[k] = metrics.get(k, 0) + v
    return metrics


def call_godspeed(tool: str, args: dict, *, direct: bool = True, timeout: float = 20.0) -> dict:
    env = dict(os.environ)
    env["OPEN_COMPUTER_USE_DEBUG_TIMING"] = "1"
    if direct:
        env["OPEN_COMPUTER_USE_DISABLE_APP_AGENT_PROXY"] = "1"
    else:
        env.pop("OPEN_COMPUTER_USE_DISABLE_APP_AGENT_PROXY", None)
    t0 = time.perf_counter()
    p = subprocess.run(
        [GODSPEED_BIN, "call", tool, "--args", json.dumps(args)],
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    wall_ms = (time.perf_counter() - t0) * 1000.0
    timing = parse_timing_stderr(p.stderr)
    text_chars = 0
    lines = 0
    is_error = p.returncode != 0
    try:
        payload = json.loads(p.stdout)
        is_error = is_error or bool(payload.get("isError"))
        txt = "".join(
            c.get("text", "") for c in payload.get("content", []) if c.get("type") == "text"
        )
        text_chars = len(txt)
        lines = txt.count("\n") + (1 if txt else 0)
    except Exception:
        is_error = True
    return {
        "tool": tool,
        "args": args,
        "ok": not is_error,
        "wall_ms": round(wall_ms, 1),
        "text_chars": text_chars,
        "est_tokens": round(text_chars / 4.0),
        "lines": lines,
        "timing": timing,
    }


def call_mcp_session(calls: list[tuple[str, dict]]) -> list[dict]:
    """Run multiple calls over ONE persistent stdio MCP session (measures warm caches & real MCP overhead)."""
    env = dict(os.environ)
    env["OPEN_COMPUTER_USE_DEBUG_TIMING"] = "1"
    env["OPEN_COMPUTER_USE_DISABLE_APP_AGENT_PROXY"] = "1"
    p = subprocess.Popen(
        [GODSPEED_BIN, "mcp"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
        text=True,
    )
    assert p.stdin and p.stdout

    def send(obj):
        p.stdin.write(json.dumps(obj) + "\n")
        p.stdin.flush()

    send({
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "eval", "version": "1.0"}},
    })
    p.stdout.readline()
    send({"jsonrpc": "2.0", "method": "notifications/initialized"})

    results = []
    for idx, (tool, args) in enumerate(calls, start=2):
        t0 = time.perf_counter()
        send({"jsonrpc": "2.0", "id": idx, "method": "tools/call", "params": {"name": tool, "arguments": args}})
        raw = p.stdout.readline()
        wall_ms = (time.perf_counter() - t0) * 1000.0
        resp = json.loads(raw) if raw else {}
        res = resp.get("result", {})
        txt = "".join(c.get("text", "") for c in res.get("content", []) if c.get("type") == "text")
        results.append({
            "tool": tool,
            "args": args,
            "ok": not bool(res.get("isError")) and "error" not in resp,
            "wall_ms": round(wall_ms, 1),
            "text_chars": len(txt),
            "est_tokens": round(len(txt) / 4.0),
            "lines": txt.count("\n") + (1 if txt else 0),
        })

    # Measure RSS of the persistent MCP process before terminating
    rss_kb = 0
    try:
        ps = subprocess.run(["ps", "-o", "rss=", "-p", str(p.pid)], capture_output=True, text=True)
        rss_kb = int(ps.stdout.strip() or "0")
    except Exception:
        pass
    p.terminate()
    try:
        _, stderr = p.communicate(timeout=3)
    except Exception:
        p.kill()
        stderr = ""
    return results, round(rss_kb / 1024.0, 2), parse_timing_stderr(stderr)


def discover_running_targets() -> list[tuple[str, str]]:
    """Pick available real-world apps across Electron, Chromium/Ardia, and Native macOS."""
    res = call_godspeed("list_apps", {})
    candidates = [
        ("T3 Code (Beta)", "electron"),
        ("Spotify", "electron"),
        ("OpenCode", "electron"),
        ("Ardia", "browser"),
        ("System Settings", "native"),
        ("PURE", "native"),
    ]
    available = []
    # Probe quickly which ones currently have a readable window
    for name, category in candidates:
        r = call_godspeed("get_app_state", {"app": name, "compact": True, "include_screenshot": False}, timeout=12.0)
        if r["ok"] and r["text_chars"] > 40:
            available.append((name, category))
    return available


def eval_ardia_cli() -> dict | None:
    if not (os.path.exists(ARDIA_BIN) and os.access(ARDIA_BIN, os.X_OK)):
        return None
    t0 = time.perf_counter()
    p = subprocess.run([ARDIA_BIN, "browse", "snapshot", "-i"], capture_output=True, text=True, timeout=10)
    ms = (time.perf_counter() - t0) * 1000.0
    if p.returncode != 0:
        return {"ok": False, "wall_ms": round(ms, 1), "stderr": p.stderr[:160]}
    txt = p.stdout
    return {
        "ok": True,
        "wall_ms": round(ms, 1),
        "text_chars": len(txt),
        "est_tokens": round(len(txt) / 4.0),
        "lines": txt.count("\n") + (1 if txt else 0),
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--label", default="baseline")
    ap.add_argument("--out", default="/tmp/godspeed-5x-eval.json")
    args = ap.parse_args()

    version = Path("/Users/michael/Projects/godspeed-axclick/VERSION").read_text().strip()
    targets = discover_running_targets()
    print(f"=== GODSPEED 5x EVAL [{args.label}] (VERSION={version}) ===")
    print(f"Active targets: {targets}\n")

    # 1. Cold & warm single-call profiles (with full AX IPC breakdown)
    per_app = {}
    for app, cat in targets:
        r_compact = call_godspeed("get_app_state", {"app": app, "compact": True, "include_screenshot": False})
        r_std = call_godspeed("get_app_state", {"app": app, "compact": False, "include_screenshot": False})
        raw_bytes = r_std["timing"].get("snapshot.text_bytes", r_std["text_chars"])
        per_app[app] = {
            "category": cat,
            "raw_ax_tokens_est": round(raw_bytes / 4.0),
            "standard": r_std,
            "compact": r_compact,
        }
        t = r_compact["timing"]
        print(
            f"  [{cat:8s}] {app:16s} | compact={r_compact['wall_ms']:6.1f}ms ({r_compact['est_tokens']:4d} tok) "
            f"| std={r_std['wall_ms']:6.1f}ms ({r_std['est_tokens']:4d} tok) | raw={round(raw_bytes/4):4d} tok "
            f"| IPC batch={t.get('snapshot.ax_batch_reads',0)} single={t.get('snapshot.ax_single_reads',0)} "
            f"settable={t.get('snapshot.ax_settable_reads',0)} actions={t.get('snapshot.ax_action_reads',0)}"
        )

    # 2. Persistent MCP session benchmark (measures warm list_apps, warm web_area cache, warm RSS)
    mcp_calls = [("list_apps", {}), ("list_apps", {}), ("list_apps", {})]
    for app, _ in targets:
        mcp_calls.append(("get_app_state", {"app": app, "compact": True, "include_screenshot": False}))
        mcp_calls.append(("get_app_state", {"app": app, "compact": True, "include_screenshot": False}))
    mcp_results, mcp_rss_mb, mcp_timing = call_mcp_session(mcp_calls)

    list_ms = [r["wall_ms"] for r in mcp_results[:3]]
    print(f"\n  [MCP warm] list_apps x3: {list_ms} ms (warm median={statistics.median(list_ms[1:]):.1f} ms)")
    warm_app_ms = {}
    idx = 3
    for app, _ in targets:
        cold_r, warm_r = mcp_results[idx], mcp_results[idx + 1]
        idx += 2
        warm_app_ms[app] = {"cold_ms": cold_r["wall_ms"], "warm_ms": warm_r["wall_ms"], "tokens": warm_r["est_tokens"]}
        print(f"  [MCP warm] {app:16s}: cold={cold_r['wall_ms']:6.1f}ms -> warm={warm_r['wall_ms']:6.1f}ms ({warm_r['est_tokens']} tok)")
    print(f"  [MCP RSS]  persistent process peak RSS = {mcp_rss_mb:.2f} MB")

    # 3. Parallelism benchmark (4 targets sequential vs 4 concurrent)
    par_targets = [app for app, _ in targets[:4]]
    t0 = time.perf_counter()
    for app in par_targets:
        call_godspeed("get_app_state", {"app": app, "compact": True, "include_screenshot": False})
    seq_ms = (time.perf_counter() - t0) * 1000.0

    t0 = time.perf_counter()
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(par_targets)) as ex:
        list(ex.map(lambda a: call_godspeed("get_app_state", {"app": a, "compact": True, "include_screenshot": False}), par_targets))
    par_ms = (time.perf_counter() - t0) * 1000.0
    speedup = seq_ms / par_ms if par_ms > 0 else 1.0
    print(f"\n  [Parallel] {len(par_targets)} apps seq={seq_ms:.1f}ms vs par={par_ms:.1f}ms ({speedup:.2f}x speedup)")

    # 4. Ardia native CLI check
    ardia_cli = eval_ardia_cli()
    if ardia_cli:
        print(f"  [ArdiaCLI] ok={ardia_cli['ok']} wall={ardia_cli['wall_ms']}ms tokens={ardia_cli.get('est_tokens','-')}")

    # Summary aggregates
    total_raw_tok = sum(v["raw_ax_tokens_est"] for v in per_app.values())
    total_std_tok = sum(v["standard"]["est_tokens"] for v in per_app.values())
    total_cmp_tok = sum(v["compact"]["est_tokens"] for v in per_app.values())
    total_warm_ms = sum(v["warm_ms"] for v in warm_app_ms.values())
    total_ipc = sum(
        v["compact"]["timing"].get("snapshot.ax_batch_reads", 0)
        + v["compact"]["timing"].get("snapshot.ax_single_reads", 0)
        for v in per_app.values()
    )

    report = {
        "label": args.label,
        "version": version,
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "targets": targets,
        "per_app": per_app,
        "mcp_warm": {
            "list_apps_ms": list_ms,
            "apps": warm_app_ms,
            "rss_mb": mcp_rss_mb,
            "timing": mcp_timing,
        },
        "parallel": {
            "apps": par_targets,
            "sequential_ms": round(seq_ms, 1),
            "parallel_ms": round(par_ms, 1),
            "speedup": round(speedup, 2),
        },
        "ardia_cli": ardia_cli,
        "summary": {
            "total_raw_ax_tokens": total_raw_tok,
            "total_standard_tokens": total_std_tok,
            "total_compact_tokens": total_cmp_tok,
            "token_compression_vs_raw": round(total_raw_tok / max(total_cmp_tok, 1), 2),
            "total_warm_read_ms": round(total_warm_ms, 1),
            "warm_list_apps_ms": round(statistics.median(list_ms[1:]), 1),
            "total_ax_ipc_reads": total_ipc,
            "mcp_rss_mb": mcp_rss_mb,
        },
    }
    Path(args.out).write_text(json.dumps(report, indent=2))
    print("\n=== SUMMARY ===")
    print(json.dumps(report["summary"], indent=2))


if __name__ == "__main__":
    main()
