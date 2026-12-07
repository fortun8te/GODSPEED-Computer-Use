# GODSPEED 2.0.0 vs Native Codex — Reproducible Benchmark Results

**Date:** 2026-12-07  
**Branch:** `visual/codex-grade-layer`  
**Host:** Apple Silicon macOS (installed signed `/Applications/GODSPEED.app` 2.0.0)  
**Comparison Model:** `gpt-6-luna` (`model_reasoning_effort = "medium"`, `sandbox_mode = "danger-full-access"`)

---

## 1. Unfamiliar 4-Task Long-Horizon Interactive Competition

Reproduced via `scripts/godspeed-vs-codex-unfamiliar-bench.py` against a freshly compiled, never-before-seen `LSUIElement` macOS AppKit GUI (`MacOSFourTaskFixture`) with 4 independent subtasks (Calculator `37 × 24 = 888`, 2-line Document write, Folder creation, File selection) and zero handholding:

| Arm | Score | Checks (`calc`, `doc`, `folder`, `file`) | Wall Time | Tool Calls | Total Tokens | Output Tokens | Foreground Activations |
| --- | :---: | --- | ---: | ---: | ---: | ---: | ---: |
| **Agent A: Native Codex CUA** | **0/4** | `False, False, False, False` | 25,186 ms | 1 (`node_repl:js`) | 216,475 | 472 | 0 |
| **Agent B: GODSPEED 2.0.0** | **4/4** | **`True, True, True, True`** | **32,181 ms** | 5 (`4x batch`) | **215,911** | 796 | **0 (100% background)** |

---

## 2. Head-to-Head Multi-App Luna Codex Arena (Including Held-Out Workflow)

Reproduced via `scripts/godspeed-vs-codex-arena.py` (`gpt-6-luna`, `medium`, `danger-full-access`):

| Workflow | Held-Out | Agent A: Native Codex | Agent B: GODSPEED |
| --- | :---: | --- | --- |
| **Electron + Native** (`T3 Code (Beta)` + `PURE`) | No | FAIL · 37.4s · 304,721 tok · 853 out | **PASS · 21.6s · 227,613 tok · 327 out (2 calls)** |
| **Browser + ExtensionKit** (`Ardia` + `System Settings`) | No | FAIL · 21.6s · 190,070 tok · 267 out | **PASS · 18.9s · 215,219 tok · 277 out (2 calls)** |
| **Electron/CEF + Electron** (`Spotify` + `OpenCode`) | **Yes** | FAIL · 28.0s · 281,933 tok · 418 out | **PASS · 18.6s · 323,199 tok · 315 out (3 calls)** |
| **Total** | — | **0/3 PASS · 86.9s** | **3/3 PASS · 59.1s (1.47× faster)** |

> **Root cause of Codex 0/3 in headless CLI:** OpenAI's `SkyComputerUseService` rejects non-Codex-Desktop callers (`error -10000: Sender process is not authenticated`) and requires interactive desktop takeover. GODSPEED operates natively in background across Codex CLI, OpenCode, T3 Code, and headless agents with 0 focus steal.

---

## 3. 1–8 Concurrent Agents Stress & Isolation Benchmark

Reproduced via `scripts/godspeed-concurrency-bench.py` (`4 calls/agent` across `T3 Code (Beta)`, `OpenCode`, `Ardia`, `PURE`, `Spotify`):

| Concurrent Agents | Total Calls | Wall Time (ms) | Throughput (calls/s) | p50 (ms) | p95 (ms) | Error Rate | Combined RSS (MB) | RSS / Agent (MB) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **1** | 4 | 1,118.2 | 3.58 | 168.7 | 454.6 | **0.0%** | 46.2 | 46.2 |
| **2** | 8 | 2,387.4 | 3.35 | 163.3 | 1,292.4 | **0.0%** | 92.6 | 46.3 |
| **4** | 16 | 2,413.0 | 6.63 | 191.4 | 1,390.2 | **0.0%** | 180.5 | 45.1 |
| **8** | 32 | 3,382.4 | **9.46** | **248.0** | 1,318.9 | **0.0%** | 363.7 | **45.5** |

---

## 4. System Leap: GODSPEED 1.1.28 → 2.0.0

Reproduced via `scripts/godspeed-5x-eval.py` across 6 live macOS apps (`T3 Code (Beta)`, `Spotify`, `OpenCode`, `Ardia`, `System Settings`, `PURE`):

| Metric | 1.1.28 Baseline | 2.0.0 Upgraded | Improvement |
| --- | ---: | ---: | --- |
| **Persistent MCP RSS** | 104.2–109.1 MB | **44.1 MB** | **−60% RAM (2.47× leaner)** |
| **Dense Electron Compact Tokens (`T3 Code`)** | 6,418 tok | **962–1,288 tok** | **5.0×–6.7× fewer tokens** |
| **Chromium Compact Tokens (`Ardia` vs raw)** | 3,970 tok (1.0×) | **1,288 tok** (vs 6,538 raw) | **5.08× compression vs raw** |
| **Spotify/CEF Warm Read** | 3,064.1 ms | **34.7 ms** | **88.3× faster** |
| **6-App Warm Total Latency** | 5,827.6 ms | **2,696.8 ms** | **2.16× faster** |
| **`list_apps` Warm Steady** | 18.1–24.9 ms | **2.9–3.8 ms** | **6.2× faster** |
| **`isSettable` Mach IPCs (`Ardia`)** | ~490 | **24–32** | **~94% eliminated** |
| **Unit & Property-Based Tests** | Pass | **All targets 0 failures** | **+50-seed Electron property invariants** |

---

## 5. Local-model subagent failure (corrected 7 Dec 2026)

Two local Qwen 4 35B subagents failed at once with `The last model switch did not confirm completion.`

The first diagnosis here (a status probe saying the PC was asleep) was wrong. The model gateway did wake the GPU machine (about 49 s) and the launcher did start the model, but the SSH tunnel to the machine was not back yet. The gateway's readiness check gave up on the tunnel immediately, marked a successful launch as uncertain, and refused every request until the marker was reconciled 30 s later.

Fix (in the local gateway, outside this repo): keep retrying the tunnel inside the same readiness deadline and never restart a tunnel that is still connecting. An offline probe fails on the old gateway and passes on the new one; a live rerun of a Qwen 4 subagent then called Godspeed `list_apps` and read `VERSION` = 2.0.0.
