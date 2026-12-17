# Three ways to locate a target without a useful accessibility label

Keep cheap, exact accessibility and browser actions first. For a known window with sparse controls, look for a unique text label. If that fails, use the visual search tool for an unverified suggestion. A model-proposed point alone cannot authorize a click. A fully unidentifiable window remains a stop condition. The gesture model stays offline.

## Reproduce the Mac checks

Use Python 3.11 or newer and a clean checkout of Steelman Labs Dexter at `4ae13201211fb2ac680aef82701916a2ed51f4e5`, the released Dexter-1 0.8B checkpoint at `145b45ae6225c1623f0da38c93705b7cb0a6a4c6` and the MLX environment for that checkout. The replay verifies the checkpoint SHA-256. No command below starts a desktop client. The locate test talks to the existing Godspeed helper on loopback with one SHA-256-pinned synthetic JPEG.

```sh
lab="$HOME/.ocu-referee/experiments/dexter-4ae1320"
work=$(mktemp -d)
"$lab/env/bin/python" -IB integrations/dexter/test_reuse.py
HOME="$lab" nice -n 10 "$lab/env/bin/python" -IB integrations/dexter/replay.py "$lab/dexter" "$lab/weights" --compare
python3 -IB integrations/dexter/locate.py "$lab/dexter" --export "$work/scene.jpg"
GODSPEED_DEXTER_SCREEN="$work/scene.jpg" swift test -j 2 --filter 'VisualRouteReplayTests|VisionFallbackTests|GroundingCascadeTests|VisualSearchTests'
python3 -IB integrations/dexter/locate.py "$lab/dexter"
```

The default replay uses a fresh pair of image feature slots per gesture. Use `--stock` for unmodified inference. The whole-window frame and the crop near the pointer have independent slots. Every incoming grid, shape, dtype and patch byte must match. Text, position, pointer history, action heads and task status run again. A new gesture discards both slots. No model output can reach a live input API.

## Measurements on 17 December 2026

The original shared FIFO cache was ineffective. Its median rose from 1,567 to 1,615 ms because movement-dependent crops kept evicting the full frame. In the revised test all three tasks were warmed, then replayed in stock, reuse, reuse, stock order. The per-gesture median fell from 1,953 to 1,609 ms and total model time across six gestures per variant fell from 12.68 to 10.73 seconds. Fourteen image encodes were reused. Predicted action bytes, pointer positions and status outputs matched exactly across the paired trajectories. The test only covers one static synthetic window with three tasks, no live feedback or network. A moving or scrolling surface will cause more misses.

The local vision model found the three real targets and returned a location for a nonexistent label. The request took 5.17 seconds on first use and 1.78 to 1.86 seconds thereafter. OCR initially located only Submit. A twofold enlargement on the read-only detail pass also found Cancel. File remained unresolved by OCR. Submit remains blocked for automatic input. The first cold system OCR call took 79 seconds on this Mac while the system was compiling models. The new worker stops waiting at the caller's deadline, refuses to queue behind an unfinished scan and never treats a timeout as a clean negative. The system may continue its original scan. Two queries on one captured image share recognition work. The cached text is scoped to the current request.

Two read-only samples of the shared 5080 showed 688 and 774 MiB free at 99% and 98% GPU utilization. No remote inference was started. Do not treat an idle job lease as proof of unused compute. The next GPU experiment needs an independent quiet window and a measurement of transfer, queueing and end-to-end closed-loop accuracy. Distillation needs a larger independent set of gesture trajectories before any speed or quality decision.

## Probing motion without touching the desktop

Run the following command in the same pinned environment as the parity test. The synthetic window uses the macOS supplemental Arial font. The process never imports an input adapter. The ordinary parity test remains separate.

```sh
HOME="$lab" nice -n 10 "$lab/env/bin/python" -IB integrations/dexter/replay.py "$lab/dexter" "$lab/weights" --gestures
```

The runner uses upstream session history to select frames and place button transitions. At 30 virtual samples per second it redraws a 120-pixel square while held, checking whether the entire square is inside a 240-pixel destination on release. The other test looks for a wheel event in the requested direction within the file list. The checker stops at that event, so it cannot establish scroll distance, visible content or application delivery. Unexpected input, early termination and the 14-call bound are separate outcomes. Exit zero means collection completed. Read each `status` to score it.

Two independent MLX processes on one M1 Max produced identical verdicts and transition coordinates. Left-to-right passed in 2.37 and 2.39 seconds of simulation wall time. The reverse missed in 3.18 and 2.83 seconds. Neither direction of scrolling passed. Down exhausted the budget in 6.85 and 6.58 seconds, up terminated early in 1.37 and 1.44 seconds. This is four distinct prompts or arrangements, without the desktop player, real feedback delay, or independent application verification. Avoid transferring these outcomes to a different runtime or app.
