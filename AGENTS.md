# GODSPEED

Godspeed is an MCP server that lets AI agents read and control Mac apps and Chrome in the background.
The driver is Swift. Helpers, adapters, gates and offline tools are mostly Python.
`README.md` is for users. This file is for agents that change the code.

## Map

| Folder | What lives there |
|---|---|
| `apps/` | Executables: `OpenComputerUse` (the driver app and CLI), `OpenComputerUseFixture`, `OpenComputerUseSmokeSuite`, `GodspeedSentinel` |
| `packages/OpenComputerUseKit/` | The driver library (`Sources/OpenComputerUseKit`) and its Swift tests (`Tests/OpenComputerUseKitTests`) |
| `packages/` (other) | `LockedUseNative` and `OpenComputerUseVirtualDisplayShim`, native shims |
| `integrations/local/` | Local ranker service, model selection, staging and its tests |
| `integrations/ardia/` | Browser adapter for Ardia and mixed Mac and browser workflows |
| `integrations/dexter/` | Offline gesture model replay and probe |
| `integrations/chrome-workspace/` | Chrome extension workspace patch and its tests |
| `scripts/` | Packaging, install, gates, receipts, saved plans, evidence index, benchmarks |
| `scripts/tests/` | Python and shell tests, plus live tests that drive real apps |
| `scripts/skydive/` | Intent provider evaluation and upstream revision check |
| `experiments/` | `CursorMotion`, `LocalHelper`, `LockedUse`, `StandaloneCursor` |
| `docs/` | `docs/GODSPEED.md` is the tool guide. `docs/README.md` lists the rest |

## Where to change what

Swift files without a folder are in `packages/OpenComputerUseKit/Sources/OpenComputerUseKit/`.

| Task | Entry file |
|---|---|
| Native decisions (handoff) | `HandoffTool.swift`, `RankedObservation.swift` |
| How a handoff ending is counted | `HandoffCategory.swift` |
| Text writes and their verification | `ExactWriteCheck.swift` |
| Model settings and transport | `Referee.swift`, `integrations/local/serve.py` |
| Queueing for the local model | `InferenceLease.swift` |
| Read-only model comparison | `ShadowEvaluation.swift` |
| Stage timing | `ToolTelemetry.swift` |
| Stop on user takeover during physical-pointer tasks | `TakeoverWatchdog.swift` |
| Scheduling and interruption | `apps/OpenComputerUse/Sources/OpenComputerUse/MacOSAppAgentProxy.swift`, `integrations/ardia/godspeed_workflow.py` |
| Batch and replay | `BatchTool.swift`, `BatchRecipes.swift` |
| Tool names and schemas | `ToolDefinitions.swift` |
| OCR and cursor anchoring | `LocalOCR.swift`, `CursorWindowAnchor.swift` |
| Browser through Ardia | `integrations/ardia/godspeed_ardia.py` (guide: `integrations/ardia/README.md`) |
| Ranker service and pre-warm | `integrations/local/serve.py` (guide: `integrations/local/README.md`) |
| Local evidence index | `scripts/observation_index.py`, `scripts/observation_report.py` |
| Observation recording | `scripts/godspeed_observation_capture.py` (guide: `docs/observation-capture.md`) |
| Receipts and saved plans | `scripts/godspeed-receipt.py`, `scripts/godspeed-flow.py` (guide: `docs/fast-paths.md`) |
| Background disturbance gate | `scripts/godspeed_sentinel.py` (guide: `docs/background-sentinel.md`) |
| How Codex works in each app | `scripts/godspeed-sky.mjs`, `scripts/godspeed_habits.py` |
| What screen control costs in tokens | `scripts/godspeed_tokens.py` |
| Is a build better or worse | `scripts/godspeed_taskset.py` (guide: `docs/task-set.md`) |
| What may update itself | `scripts/godspeed_autoupdate.py` (rules: `docs/update-policy.md`) |

## Invariants that must never break

1. Models only advise. The driver alone dispatches input.
2. A proposal is valid only for the observation it was made on, and it expires.
3. Helpers are loopback only.
4. One monotonic deadline bounds a request. A fallback never extends it.
5. Delivered and verified are different facts. A reply never claims more than was read back.
6. A refused request sends nothing.
7. Reconcile uncertain delivery by reading. Never resend.
8. Background work never raises a window, takes focus or moves the real pointer.
9. Logs and indexes hold numbers and closed labels only. No page text, typed values or app content.
10. Nothing installs or promotes a model, a tool or a saved plan automatically.

The observation recorder can store filtered window text only when a person opts in (`docs/observation-capture.md`). Its default is metadata only.

## Build and test

Run from the repository root.

```sh
swift build
swift test -j 4 --filter '<Name>'
scripts/run-gates.sh
scripts/run-gates.sh --swift
scripts/run-gates.sh --list
```

- `<Name>` is a test class or a regex, for example `'SwitchClassifierTests|LocalCommandTests'`.
- The full Swift suite is slow. Prefer a filtered run.
- Only one `swift build` or `swift test` may run in this checkout at a time.
- `scripts/run-gates.sh` runs the read-only and synthetic gates. It needs no desktop, model weights or network.
- `--swift` also runs `swift test -j 4`. `--list` prints the gate commands and runs nothing.
- CI (`.github/workflows/macos.yml`) runs more than the gates, including `python3 -I -m unittest discover -s scripts/tests -p 'test_*.py'`.
- Timing tests can flake while another build runs. Rerun them alone.

## Live tests

- Live tests drive real apps. Run them only when the owner says the Mac is free.
- Never open apps, raise windows or type while the owner is using the Mac.
- Live scripts in `scripts/tests/`:
  - `godspeed-commands-live.py`
  - `godspeed-controls-live.py`
  - `godspeed-glow-close-live.py`
  - `godspeed-mixed-workflows-live.py`
  - `godspeed-parallel-batches-live.py`
  - `godspeed-sentinel-live.py`
  - `godspeed-surface-live.py`
  - `godspeed-visual-card-live.py`
  - `macos-text-input-smoke.mjs`

## Installed copies

- The signed app in `/Applications/GODSPEED.app` and helper scripts in `~/bin` are separate from this checkout.
- A change here does not change what is running.
- Never install, sign or restart services unless asked.
- Never ad hoc sign. macOS then drops the Accessibility and Screen Recording grants.

## Privacy and secrets

- Never commit or print keys, passwords, tokens or signing material.
- Never put personal data, window text or raw traces in fixtures, docs or commits.
- Use a disposable HOME and synthetic data for fixture tests.

## Style

- Comments say why.
- Keep changes small.
- Prefer a pure function with an injected clock and I/O, plus a unit test, over growing a large file.
- The three largest Swift source files are `ComputerUseService.swift`, `BrowserPage.swift` and `AccessibilitySnapshot.swift`.

## Local context

- For local components, running services, and verification, read `~/.agents/map/godspeed.md`.
- Before using the Mac UI, read `~/.godspeed/AGENT_WORKFLOW.md`.
- For past decisions and chats, find this workspace in `~/.t3/projects/_index.md` and read the original T3 thread.
