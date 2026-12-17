# Local ranking for Godspeed

The Mac helper chooses a checkpoint for first-step, text-only settings navigation with named click options. It keeps the original scorer for other choices, including history, and retains the original grounding, role-specific and decision endpoints. This adapter does not authorize actions or supply coordinates. The Swift handoff still applies its score, margin, risk, window and outcome checks.

The classifier in `SwitchClassifier.swift` runs before helper ranking. Its vocabulary and class counts come from 32 English and Dutch examples. It masks the caller's control name, requires independent agreement between multinomial naive Bayes and a nearest-centroid classifier, and declines unknown words, conflicting cues or weak margins. The posterior is an internal ranking score. It has no empirical probability calibration. The existing switch validator compares the prediction to the caller's requested state. Incorrect state, ambiguous identity or unreadable controls cannot dispatch.

## Reproduce the comparison

This integration uses the existing Mac MLX virtual environment, stock service and local checkpoints under `~/.ocu-referee`. It does not install dependencies or download weights. Run the lightweight tests on any machine with Python 3.10+.

```sh
python3 -I integrations/local/test_ranker.py
swift test -j 4 --filter 'SwitchClassifierTests|LocalCommandTests|IntentProviderTests'
work=$(mktemp -d)
integrations/local/benchmark.sh "$work/measurements" > "$work/report.json"
cat "$work/report.json"
```

The benchmark runs the three models sequentially and repeats in reverse order, reversing case order too. Each new process hashes the model, loads it and warms it with one synthetic example. Cold time excludes hashing and Python imports. Per-case time includes packing and scoring, excludes HTTP and UI time, and can vary with other workloads. The benchmark uses only fictional prompts. The same fixture and scorer digest must match every measurement. Do not mix output directories.

The selector requires zero wrong actions after vetoes, at least 80% correct on eligible unblocked positive development requests, at least 90% on the audit subset, cold time under three seconds and median time below 500 ms. Among qualified models, prefer more correct Swift replays, then development coverage, fewer wrong actions before the final veto, smaller weights and lower latency. Two passes count the same tasks twice. The bank includes 42 authored cases and 18 cases made with the actual Swift candidate builder and accessibility view formatter. Selection excludes out-of-scope cases. These are engineering checks, not independent evidence of real-world accuracy.

The mixed navigation filter applies only to first-step text rankings with a scroll option, an ordinary forward button and a numbered window excerpt. It narrows an explicit, single-topic request to one matching pane when possible. The model still gets a “none” option. The adapter restores every original ID in its reply, giving removed candidates zero probability. Numeric grounding IDs keep their stock path. The service verifies the selected fingerprint on startup and checks file identities before each eligible use. The original and selected models can both stay warm until idle cleanup. Inspect aggregate route counts at `/health`.

To review a changed Swift candidate builder, export to a scratch file and inspect the diff before updating the fixtures. A changed bank requires fresh measurements.

```sh
GODSPEED_REPLAY_EXPORT="$work/replay.jsonl" swift test -j 3 --filter RankerReplayTests
diff -u integrations/local/swift-cases.jsonl "$work/replay.jsonl"
```

The optional `challenge.py` compares a local model directory on the original choices before shortlisting. Pass `mlx`, `cross` or `e5`, the local directory and the exported replay file. ONNX tests use CPU execution, tokenizers 0.22.2, a tokenizer.json and one model in the onnx subdirectory. The retrieval adapters always rank a first option, so their scores cannot be used directly as calibrated action probabilities. See the [experiment report](../../docs/local-routing-results.md).

The guard rejects common negations, duplicate matching targets, missing topic coverage and recognizable secrets before choice inference. Secret detection also protects the decision endpoint. It is partial and does not cover image contents, OCR, grounding or arbitrary credential formats. A refusal never becomes permission to try a more powerful model.

## Stage and verify

`python3 -I integrations/local/stage.py "$work/measurements"` checks checkpoint fingerprints and prints a fresh directory containing the reviewed adapter and evidence. Keep the existing launcher as a backup. Point its isolated Python entry point to that directory's `serve.py` and retain the existing launchd service and idle cleanup. Reload only while idle. The original `server_mlx.py` must stay in place. Restoring the previous launcher and reloading the service rolls back selection.

The service defaults to `GODSPEED_RANKER=auto`. An explicit local model ID in the launcher must still qualify. The selected checkpoint is verified before loading. Missing or stale evidence, a changed checkpoint or invalid scores make eligible requests unavailable. No remote fallback is allowed. Inspect the selected and last-used route via loopback `/health`. Run `python3 -I integrations/local/check_live.py 8765` for the synthetic HTTP audit. The check loads real models and does not drive apps.
