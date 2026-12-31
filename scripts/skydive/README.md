# Evaluating a new computer-use provider

The first integration point is native intent recognition. An adapter sees the goal and proposes a named switch state, or declines. The host still checks the requested control and desired state, live accessibility identity, current value, target window, permissions, cancellation and readback. The app does not load external files as plugins, run third-party executables or download models. A Swift protocol is an interface, not a sandbox. Only reviewed first-party code belongs in the signed process.

See [the 31 December source review](../../docs/skydive-review-2026-12-31.md) for 13 new projects, useful local techniques and safety constraints.

## Check for changes

Run `python3 -I scripts/skydive/check.py upstream` to compare 36 public HEADs to [the review manifest](upstreams.json). Exit 0 means no change, 2 prints comparison links for review and 1 means the check failed. This is the only command here that queries upstream repositories. It does not update the manifest. Check licenses, protocol compatibility and the listed paths before advancing a pin.

| Source | What to review |
| --- | --- |
| [FluidInference/FluidUse](https://github.com/FluidInference/FluidUse/tree/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9) | [Local scoring, abstention, field labels and workflow evaluation](../../docs/fluiduse-review.md). Treat the model store and foreground driver as separate approval decisions. |
| [Valen](https://github.com/Valen-Team/open-skydive) | Review how a click is bound to an observation and how approval expires. |
| [Nafis](https://github.com/nafisfaysal/OpenSkydive) | Verify local worker revisions, OCR disagreement and cancellation. |
| [Steelman](https://github.com/Steelman-Labs/open-skydive) | Review plan revisions, stale frame handling and human takeover. |
| [Dexter](https://github.com/Steelman-Labs/dexter) | Isolated input simulation only. Its standard actor controls a real pointer and its example port conflicts with the local helper. |
| [Benson](https://github.com/kenveroworks/benson/tree/94266e185d6beb4ca2adf283b13ddfe223db2aa1) | Separate voice from planning, route by evidence type and detect sensitive material before inference. |
| [Cua](https://github.com/trycua/cua/tree/2afa50dc61564ebc4ea2c7cdb273303c52044c7b) | Keep model loading lazy and adapters separate from control execution. |
| [Terminator](https://github.com/mediar-ai/terminator/tree/73a381c0c1c33eda55f2c0ecb1d918bf5ec7561a) | Check identity, existence, visibility and enabled state separately. |
| [Freefall v0.3.0](https://github.com/walidboulanouar/freefall/tree/8fc22dd0255aebf05d1aa777dd2920ebdcdd472a) | Single-command shortcuts, cancellation, model selection and evidence boundaries. Review stable tags as well as HEAD. |
| [Open Skydive](https://github.com/Anil-matcha/open-skydive/tree/2cf394e8f935f0ac3c2e3b9047c1d0f1460cc88b) | Versioned messages, interruption and target validation. Translate proposals only. |
| [DiveSky](https://github.com/pvasylets/DiveSky/blob/b47f58d1803210494dab5cf9ad069bfbcd09bb76/Sources/DiveSkyCore/NavigationClassifier.swift) | Language coverage, abstention and the gap between competing predictions. Calibrate per provider. |
| [ThinkFlowLab](https://github.com/ThinkFlowLab/openSkydive/blob/3b2cbedfe8c5ed4efab6547db44736397b711853/src/core/shortcutRouter.ts) | State-dependent shortcuts and explicit no-action cases. |
| [Open Skydive Bench](https://github.com/Nexting-ai/open-skydive-bench/tree/465705bb2d38bec4db9cf9b75c4a9852081ae0f9/Skydive-v2) | Separate the candidate from the judge, measure interruption as well as accuracy, and verify outcomes independently. |

### Release review

For entries with a release, the checker compares stable vMAJOR.MINOR.PATCH tags numerically and resolves annotated tags to their underlying commit. A moved pin or newer stable tag requires review. If a repository is unavailable the other checks continue and the overall result is incomplete. No fetched code is executed.

The December 17 review found no measured local planner in Freefall's [comparison](https://github.com/walidboulanouar/freefall/blob/8fc22dd0255aebf05d1aa777dd2920ebdcdd472a/BENCHMARKS.md). Never substitute a hosted model for a missing local score. Retain the configured helper and compare new backends on the same local tasks before offering a different default. DiveSky's updated phrase handling informed the English and Dutch parser. ThinkFlowLab's confirmation messages and Open Skydive's input monitor assume an interactive foreground client. Godspeed keeps the existing background guard and accepts cancellation from the owning session. The Nexting benchmark separates judging from execution. The session tests observe the child cancellation and later browser dispatch independently.

Run `swift test -j 4 --filter LocalCommandTests` for spoken navigation and evidence limits. Use `python3 -B -m unittest scripts.tests.test_workflow_session scripts.tests.test_installed_proxy_workflows` for interruption. The installed proxy tests require a compatible local launcher. These checks complement the switch bank below.

## Using saved task history

Run `python3 -IB scripts/skydive/workload.py --archive /path/to/private/snapshots --check` for a local count and a synthetic regression run. Existing backup names use `skydive-YYYY-MM-DD-HHMMSS.sqlite3` or the earlier minute-only form. A separate `--out` path creates one new owner-only file. It never overwrites. The history reader uses immutable SQLite, supports both task table names, and refuses pending journals, changed snapshots or malformed data. No keys or encrypted content are read.

The report keeps typed requests, model-written spoken summaries and unknown sources separate. First verbs provide broad demand counts. Mixed and unrecognized inputs remain separate. Only the order of predefined synthetic checks varies. Every check runs even if its family is absent. The report contains no task text, names, identifiers, paths, or instructions. These are priorities for fixtures. Success still needs an independent target observation. The [local command guide](../../docs/local-commands.md) covers the operating path.

[TerpPilot](https://github.com/OnlyTerp/TerpPilot/blob/a482748176e691bb727a7886c1974471ef922bd9/docs/DRAW.md) separates marks and diagrams. [OpenSkydive](https://github.com/Mars-CRM-Agent/OpenSkydive/blob/4d6dbb2b94a933638383bc9f14d51dbb67f5892a/src/agent/stopwait.js) distinguishes a stop request from completed cancellation. The two new pins mark the start of change tracking. No downloaded code runs in Godspeed.

## Offline comparison

Use a Mac with the project toolchain and dependencies already installed. No account, model, UI access or remote inference is needed. The example uses its own small parser and is only a contract smoke test.

```sh
python3 -I scripts/skydive/check.py evaluate
work=$(mktemp -d)
python3 -I scripts/skydive/check.py export > "$work/goals.jsonl"
python3 -I scripts/skydive/example.py < "$work/goals.jsonl" > "$work/replies.jsonl"
python3 -I scripts/skydive/check.py evaluate "$work/replies.jsonl"
```

For another implementation, give it only the synthetic goals file in an isolated environment. Collect replies there and pass the file to the last command. No candidate executable or endpoint is accepted by the judge. The exported fields are v, bank, id and goal. Bank is the SHA-256 of the fixture. Return one JSON object per line, copying v, bank and id, dropping goal and adding these fields.

| Field | Meaning |
| --- | --- |
| revision | Same immutable model or source revision across all rows |
| operation | turnOn, turnOff, or null to abstain |
| label | Exact substring of the goal, or null when abstaining |
| confidence, runnerUp | Finite numbers in [0,1], both zero when abstaining |
| ms | Candidate latency in milliseconds, including timeouts and preprocessing |

Duplicate keys, mixed revisions, missing cases, unknown fields, invalid scores and stale banks fail closed. Self-reported p95 above 100 ms fails the initial screen. This is a local engineering budget, not evidence that a provider is fast. Confirm tail latency independently, with cold starts and timeouts, on the intended device. The router requires confidence at least 0.90 and a margin of at least 0.20. Scores are never sufficient authorization.

The test runs the real Swift routing and switch validation against synthetic checks. It compares with both core and reviewed rules. A wrong answer, a regression or no improvement over core fails the run. The bank includes negative cases. A correct refusal counts as correct. This is a public regression suite, not a held-out accuracy estimate. For novel tasks add independent examples and rerun the previous revision. Test an adverse candidate by flipping the operation on case i005. The judge must exit nonzero.

## From a passing test to a trusted integration

1. Implement a small, reviewed `LocalIntentProvider` in OpenComputerUseKit. Keep the candidate's provenance and revision explicit. It gets no action handles. The only approved extension in this build is `SwitchPhraseProvider`. New capabilities require a typed operation, host checks, and new tests. Do not route a model-supplied tool name or coordinates directly to input.
2. Keep the candidate off by default. For trials use the request environment `OPEN_COMPUTER_USE_INTENT_MODE=shadow`. The shipped adapter runs alongside core and only adds numeric counters under `godspeed/telemetry`. No candidate output changes the core decision. Existing core actions can still execute. Shadow is not a dry run. Test interruption, wrong windows, duplicate labels, language variations, permission refusals and already-satisfied states on disposable targets.
3. Compare successful tasks, unwanted actions, input after cancellation, retries, tool tokens and end-to-end p95. Review failures individually. A benchmark score never edits a setting. For grounding and action ranking use the separate [flywheel evaluation tracks](../flywheel/README.md) with their frozen cases. This switch adapter cannot authorize those operations.
4. After review, enable the compiled adapter with `intent_mode` set to `enabled` in the local Godspeed settings. Use `off` to return to core immediately. Unset or invalid modes default to off. A client environment override applies only to its own requests. When changing the approved adapter, reset the local mode and review the new revision first.

## Recurring review

Run `python3 -IB scripts/skydive/review.py` to refresh the private review file at `~/.godspeed/research/upstream-status.json`. It checks Git references and runs the existing offline contracts. A new revision is a research lead. Keep the prior pin until reviewing the code. A check failure exits nonzero.

## Vendored recipes

`vendor.json` records, for each recipe Godspeed adapted from Cua Driver, the local Swift files, the upstream commit and the blob hash of every upstream source file. `python3 -I vendor_check.py check` lists recipes whose upstream files changed, were added or removed since the pin, with a compare link (exit 0 none, 2 review, 1 failed). It reads Git metadata only. After a reviewed port, `python3 -I vendor_check.py pin RECIPE COMMIT` advances that recipe's pin in the same commit as the port.

The command-only `godspeed-upstream-fetch` routine runs daily at 12:20 Amsterdam. It saves changed sources and a separate review-only DISCOVERY.json under the dated inbox. Search results are untrusted metadata. An explicit source review is required before adding any repository to upstreams.json. Run `python3 -IB scripts/skydive/discover.py` for just the discovery summary. No token-spending agent routine is used.

The expanded list covers [Doppio](https://github.com/bigai-nlco/Doppio), [GS1](https://github.com/bigai-nlco/GS1), [Qwen Live Harness](https://github.com/QwenLM/Qwen-Live-Harness), [MiniSkydive](https://github.com/MiG-NJU/MiniSkydive), [Altitude](https://github.com/carbongotfound/altitude), [Opendive](https://github.com/BOT-HARI-01/opendive), [OpenSky](https://github.com/saadkamal/opensky) and [LocalDive](https://github.com/EschatiaLabs/localdive). See the [architecture review](../../docs/fast-paths.md).
