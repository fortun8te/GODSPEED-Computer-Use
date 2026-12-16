# Evaluating a new computer-use provider

The first integration point is native intent recognition. An adapter sees the goal and proposes a named switch state, or declines. The host still checks the requested control and desired state, live accessibility identity, current value, target window, permissions, cancellation and readback. The app does not load external files as plugins, run third-party executables or download models. A Swift protocol is an interface, not a sandbox. Only reviewed first-party code belongs in the signed process.

## Check for changes

Run `python3 -I scripts/skydive/check.py upstream` to compare four public HEADs to [the review manifest](upstreams.json). Exit 0 means no change, 2 prints comparison links for review and 1 means the check failed. This is the only command here that queries upstream repositories. It does not update the manifest. Check licenses, protocol compatibility and the listed paths before advancing a pin.

| Source | What to review |
| --- | --- |
| [Open Skydive](https://github.com/Anil-matcha/open-skydive/tree/2cf394e8f935f0ac3c2e3b9047c1d0f1460cc88b) | Versioned messages, interruption and target validation. Translate proposals only. |
| [DiveSky](https://github.com/pvasylets/DiveSky/blob/0670ed0ed5968de770c50922a3152a19e5b5ac6c/Sources/DiveSkyCore/NavigationClassifier.swift) | Language coverage, abstention and the gap between competing predictions. Calibrate per provider. |
| [ThinkFlowLab](https://github.com/ThinkFlowLab/openSkydive/blob/5a980b1c08d52f930c5137463548d7e23bcbe09b/src/core/shortcutRouter.ts) | State-dependent shortcuts and explicit no-action cases. |
| [Open Skydive Bench](https://github.com/Nexting-ai/open-skydive-bench/tree/465705bb2d38bec4db9cf9b75c4a9852081ae0f9/Skydive-v2) | Separate the candidate from the judge, measure interruption as well as accuracy, and verify outcomes independently. |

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
