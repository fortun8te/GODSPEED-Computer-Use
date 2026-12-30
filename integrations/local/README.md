# Local ranking for Godspeed

The Mac helper chooses a checkpoint for first-step, text-only settings navigation with named click options. It keeps the original scorer for other choices, including history, and retains the original grounding, role-specific and decision endpoints. This adapter does not authorize actions or supply coordinates. The Swift handoff still applies its score, margin, risk, window and outcome checks.

The classifier in `SwitchClassifier.swift` runs before helper ranking. Its vocabulary and class counts come from 32 English and Dutch examples. It masks the caller's control name, requires independent agreement between multinomial naive Bayes and a nearest-centroid classifier, and declines unknown words, conflicting cues or weak margins. The posterior is an internal ranking score. It has no empirical probability calibration. The existing switch validator compares the prediction to the caller's requested state. Incorrect state, ambiguous identity or unreadable controls cannot dispatch.

## Reproduce the comparison

The standalone path runs without the private stock service. It exposes loopback `/health`, `/choose` and the opt-in `/warm` only. Unsupported requests receive HTTP 422. For the full integration, use an existing compatible `server_mlx.py` as described below. The repo does not redistribute that service, its vision and decision endpoints, or model weights.

Run the lightweight Python tests with Python 3.10+. For MLX, use an Apple silicon Mac. The tested environment used Python 3.14, mlx-vlm 0.7.12 and mlx 0.32.4. Review the [pinned checkpoint and license](https://huggingface.co/LiquidAI/d1-2B-MLX-4bit/tree/afeb4a3141bf4040cbc312d0ccc14eac719024c5) before downloading. From the repository root with an activated virtual environment, run the following commands. The download is a separate setup step. Scoring uses local files.

```sh
python3 -I integrations/local/test_ranker.py
swift test -j 4 --filter 'SwitchClassifierTests|LocalCommandTests|IntentProviderTests'
python3 -m pip install mlx-vlm==0.7.12 mlx==0.32.4 huggingface_hub
hf download LiquidAI/d1-2B-MLX-4bit --revision afeb4a3141bf4040cbc312d0ccc14eac719024c5 \
  --local-dir "$HOME/.ocu-referee/candidates/d1-2B-mlx4"
work=$(mktemp -d)
integrations/local/benchmark.sh "$work/measurements" > "$work/report.json"
cat "$work/report.json"
stage=$(python3 -IB integrations/local/stage.py "$work/measurements")
python3 -IB "$stage/serve.py" --standalone --port 8766
```

Set `OPEN_COMPUTER_USE_HANDOFF_URL=http://127.0.0.1:8766` in an isolated driver process with local helpers enabled to use this endpoint. Keep other services on their own ports. Use `GODSPEED_MLX_PYTHON` to choose another benchmark interpreter. Only the public 4-bit checkpoint is required for this example.

The benchmark runs the available registered models sequentially and repeats in reverse order, reversing case order too. Each new process hashes the model, loads it and warms it with one synthetic example. Cold time excludes hashing and Python imports. Per-case time includes packing and scoring, excludes HTTP and UI time, and can vary with other workloads. The benchmark uses only fictional prompts. The same fixture and scorer digest must match every measurement. Do not mix output directories.

The selector requires zero wrong actions after vetoes, at least 80% correct on eligible unblocked positive development requests, at least 90% on the audit subset, cold time under three seconds and median time below 500 ms. Among qualified models, prefer more correct Swift replays, then development coverage, fewer wrong actions before the final veto, smaller weights and lower latency. Two passes count the same tasks twice. The bank includes 42 authored cases and 18 cases made with the actual Swift candidate builder and accessibility view formatter. Selection excludes out-of-scope cases. These are engineering checks, not independent evidence of real-world accuracy.

The mixed navigation filter applies only to first-step text rankings with a scroll option, an ordinary forward button and a numbered window excerpt. It narrows an explicit, single-topic request to one matching pane when possible. The model still gets a “none” option. The adapter restores every original ID in its reply, giving removed candidates zero probability. Numeric grounding IDs keep their stock path. The service verifies the selected fingerprint on startup and checks file identities before each eligible use. A maintenance pass tries the inference lock every two seconds. It drops expired scores and releases redundant weights after 15 idle seconds. The stock service owns final idle cleanup. Standalone drops its last model after 60 idle seconds. Releasing references does not guarantee immediate GPU memory reclamation. Inspect aggregate route counts at `/health`.

To review a changed Swift candidate builder, export to a scratch file and inspect the diff before updating the fixtures. A changed bank requires fresh measurements.

```sh
GODSPEED_REPLAY_EXPORT="$work/replay.jsonl" swift test -j 3 --filter RankerReplayTests
diff -u integrations/local/swift-cases.jsonl "$work/replay.jsonl"
```

The optional `challenge.py` compares a local model directory on the original choices before shortlisting. Pass `mlx`, `cross` or `e5`, the local directory and the exported replay file. ONNX tests use CPU execution, tokenizers 0.22.2, a tokenizer.json and one model in the onnx subdirectory. The retrieval adapters always rank a first option, so their scores cannot be used directly as calibrated action probabilities. See the [experiment report](../../docs/benchmarks/local-routing-2026-12-17.md).

The guard rejects common negations, duplicate matching targets, missing topic coverage and recognizable secrets before choice inference. Secret detection also protects the decision endpoint. It is partial and does not cover image contents, OCR, grounding or arbitrary credential formats. A refusal never becomes permission to try a more powerful model.

## Opt-in pre-warm

The first scored request of a fresh process has to load the model, which can take longer than a caller is willing to wait. `GET /warm` loads the selected model ahead of time. It answers 202 at once and does the work on a background thread: it checks the checkpoint, loads it and scores one fictional settings panel. Nothing is added to the score cache or the route counts.

Pre-warm only happens when asked for. On the standalone server use `/warm` or `/warm?models=ranker`. On the full service use `/warm?models=ranker`; other names in the same list, such as `d1,ranker`, still go to the stock service, and a list without `ranker` behaves as before. The Swift driver currently asks for `models=d1`, so it does not pre-warm the ranker. The same Host and Origin checks as `/health` apply on the standalone server.

It does nothing if there is no qualified model, the model is already loaded, a pre-warm is running, the last one started less than 20 seconds ago, or another local model was used in the last 15 seconds. The reply's `warm` field says which. `/health` reports `warm` with `requested`, `started`, `skipped`, `last_ms` and `running`.

A request that arrives while the pre-warm holds the model waits for it for up to 2.5 seconds, then runs. If the pre-warm takes longer, the request gets 503. A request that arrives while another real request is running still gets 503 at once, so two inferences never queue. A ranked `/choose` reply includes `load_ms`, the time that request spent loading the model (0 if it was already loaded). `ms` is still the total.

Pre-warm does not change idle eviction. A warmed model that is never used is dropped on the same schedule as any other.

## Full service integration

`python3 -I integrations/local/stage.py "$work/measurements"` checks checkpoint fingerprints and prints a fresh directory containing the reviewed adapter and evidence. Keep the existing launcher as a backup. Point its isolated Python entry point to that directory's `serve.py` and retain the existing launchd service and idle cleanup. Reload only while idle. The original `server_mlx.py` must stay in place. Restoring the previous launcher and reloading the service rolls back selection.

The service defaults to `GODSPEED_RANKER=auto`. An explicit local model ID in the launcher must still qualify. The selected checkpoint is verified before loading. Missing or stale evidence, a changed checkpoint or invalid scores make eligible requests unavailable. No remote fallback is allowed. Inspect the selected and last-used route via loopback `/health`. Run `python3 -I integrations/local/check_live.py 8765` for the synthetic HTTP audit. The check loads real models and does not drive apps.

## Measure the standalone HTTP path

Run `python3 -IB integrations/local/profile_ranker.py "$stage" --trials 4` in the MLX environment against a trusted stage made above. Each trial starts a fresh, isolated scorer on a dynamic loopback port and stops it afterward. The benchmark checks the bank, selected identity, expected answer, route and cache status. It separates time to first healthy response from the first inference, warm inferences, exact repeats and guard refusals. Each call includes opening HTTP, serializing and reading the response. The p95 is nearest rank. For fewer than 20 samples expect the maximum. Reversed trial order reuses the same synthetic audit items.

Without flags the output has `"mode": "cold"`. Add `--prewarm` (`"mode": "prewarm"`) to call `/warm` after startup, wait until the model is loaded and then run the same audit. The warm-up is reported as its own `prewarm` series. Add `--race-ms N` as well (`"mode": "race"`) to send the first audit request N ms after `/warm` without waiting. That request must succeed, and `first_score` then includes any wait. `raced_trials` counts the trials where the warm-up was still running when the request was sent; race runs have no `prewarm` series. Do not merge series from different modes.

Selector cold time starts after importing MLX and hashing weights. A passing selector gate may still miss the client deadline. Compare the HTTP profile against the intended budget before rollout. Never disable expiry to accept a slow prediction.
