#!/usr/bin/env python3
"""1–8 Concurrent Agents Stress, Throughput & Isolation Benchmark for GODSPEED.

Tests N in [1, 2, 4, 8] concurrent MCP clients running simultaneously against
`/Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse mcp` across real live macOS apps
(Electron, Browser, Native SwiftUI), measuring wall time, throughput (calls/s), p50/p95 latency,
error rate, and peak combined RSS (MB).
"""
import argparse
import concurrent.futures
import json
import os
import statistics
import subprocess
import time
from pathlib import Path

GODSPEED_BIN = "/Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse"
TARGET_APPS = ["T3 Code (Beta)", "OpenCode", "Ardia", "PURE", "Spotify"]


def run_worker(worker_id: int, calls_per_worker: int, direct: bool) -> dict:
    env = dict(os.environ)
    if direct:
        env["OPEN_COMPUTER_USE_DISABLE_APP_AGENT_PROXY"] = "1"
    else:
        env.pop("OPEN_COMPUTER_USE_DISABLE_APP_AGENT_PROXY", None)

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

    latencies = []
    errors = 0
    try:
        send({
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": f"worker-{worker_id}", "version": "1.0"}},
        })
        p.stdout.readline()
        send({"jsonrpc": "2.0", "method": "notifications/initialized"})

        for step in range(calls_per_worker):
            app = TARGET_APPS[(worker_id + step) % len(TARGET_APPS)]
            req_id = step + 2
            if step == 0:
                tool, arguments = "list_apps", {}
            else:
                tool, arguments = "get_app_state", {"app": app, "compact": True, "include_screenshot": False}
            t0 = time.perf_counter()
            send({"jsonrpc": "2.0", "id": req_id, "method": "tools/call", "params": {"name": tool, "arguments": arguments}})
            raw = p.stdout.readline()
            dt = (time.perf_counter() - t0) * 1000.0
            latencies.append(dt)
            try:
                resp = json.loads(raw)
                if resp.get("error") or resp.get("result", {}).get("isError"):
                    errors += 1
            except Exception:
                errors += 1

        rss_kb = 0
        try:
            ps = subprocess.run(["ps", "-o", "rss=", "-p", str(p.pid)], capture_output=True, text=True)
            rss_kb = int(ps.stdout.strip() or "0")
        except Exception:
            pass
    finally:
        p.terminate()
        try:
            p.wait(timeout=3)
        except Exception:
            p.kill()

    return {"worker_id": worker_id, "latencies_ms": latencies, "errors": errors, "rss_mb": rss_kb / 1024.0}


def bench_level(n: int, calls_per_worker: int, direct: bool) -> dict:
    t0 = time.perf_counter()
    with concurrent.futures.ThreadPoolExecutor(max_workers=n) as ex:
        workers = list(ex.map(lambda i: run_worker(i, calls_per_worker, direct), range(n)))
    wall_ms = (time.perf_counter() - t0) * 1000.0
    all_lat = sorted(lat for w in workers for lat in w["latencies_ms"])
    total_calls = len(all_lat)
    total_errs = sum(w["errors"] for w in workers)
    peak_rss_mb = sum(w["rss_mb"] for w in workers)
    p50 = statistics.median(all_lat) if all_lat else 0.0
    p95 = all_lat[int(len(all_lat) * 0.95)] if all_lat else 0.0
    return {
        "agents": n,
        "total_calls": total_calls,
        "wall_ms": round(wall_ms, 1),
        "throughput_cps": round(total_calls / (wall_ms / 1000.0), 2) if wall_ms > 0 else 0.0,
        "p50_ms": round(p50, 1),
        "p95_ms": round(p95, 1),
        "error_rate_pct": round(total_errs * 100.0 / max(total_calls, 1), 1),
        "combined_rss_mb": round(peak_rss_mb, 1),
        "avg_rss_per_agent_mb": round(peak_rss_mb / max(n, 1), 1),
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--calls", type=int, default=4)
    ap.add_argument("--direct", action="store_true", default=True)
    ap.add_argument("--out", default="/tmp/godspeed-concurrency.json")
    args = ap.parse_args()

    print(f"=== GODSPEED 1–8 CONCURRENT AGENTS BENCHMARK (calls/agent={args.calls}) ===")
    print(f"{'Agents':>6} | {'Calls':>5} | {'Wall ms':>8} | {'Calls/s':>7} | {'p50 ms':>7} | {'p95 ms':>7} | {'Err %':>5} | {'RSS MB':>7} | {'MB/agt':>6}")
    print("-" * 82)
    rows = []
    for n in (1, 2, 4, 8):
        r = bench_level(n, args.calls, args.direct)
        rows.append(r)
        print(
            f"{r['agents']:>6} | {r['total_calls']:>5} | {r['wall_ms']:>8.1f} | {r['throughput_cps']:>7.2f} | "
            f"{r['p50_ms']:>7.1f} | {r['p95_ms']:>7.1f} | {r['error_rate_pct']:>5.1f} | {r['combined_rss_mb']:>7.1f} | {r['avg_rss_per_agent_mb']:>6.1f}"
        )
    Path(args.out).write_text(json.dumps({"calls_per_worker": args.calls, "rows": rows}, indent=2))
    print(f"\nSaved to {args.out}")


if __name__ == "__main__":
    main()
