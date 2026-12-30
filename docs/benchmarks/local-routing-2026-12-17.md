# Godspeed local routing review · 17 December 2026

**Keep D1 2B 4-bit for eligible first-step settings choices.** It made no wrong choices in the initial Swift replay but declined seven valid requests. Removing generic distractions from a narrow kind of settings request improved that result from 11/18 to 17/18. The bigger 3B model answered more often in the initial screen but chose an action in a case where none was appropriate.

[Interactive system map](../design/system-map.html) · [Benchmark procedure](../../integrations/local/README.md) · [Evidence policy](../observation-capture.md) · [Tracked projects](../../scripts/skydive/upstreams.json)

## Initial model comparisons

Each entry is one local pass on the same 42 authored cases and 18 candidates assembled from synthetic windows through Swift’s real handoff and screen formatting code. A correct refusal counts as correct. Wrong selections exclude abstentions. Times are warm per-case medians for the Swift replay without application or network latency. Hardware load varied. These are exploratory measurements on one Mac.

| Model | Correct / 42 | Correct / 18 | Wrong selections / 18 | Median ms / Swift case |
|---|---:|---:|---:|---:|
| [D1 2B 4-bit](https://huggingface.co/LiquidAI/d1-2B-MLX-4bit) | 41 | 11 | 0 | 61.3 |
| [D1 2B 8-bit](https://huggingface.co/LiquidAI/d1-2B-MLX-8bit) | 41 | 8 | 2 | 59.3 |
| Local GSD1 Action | 42 | 10 | 3 | 62.3 |
| [D1 Omni 600M 8-bit](https://huggingface.co/LiquidAI/d1-omni-600M-MLX-8bit/tree/6c38073842c6e65ab5bf77d8f9702898dbbdc53e) | 28 | 9 | 0 | 16.5 |
| [D1 3B 4-bit](https://huggingface.co/LiquidAI/d1-3B-MLX-4bit/tree/66a21c157f2043c87a0edd6b1b9db135426ffd7f) | 41 | 16 | 1 | 126.6 |
| [Multilingual E5 small](https://huggingface.co/intfloat/multilingual-e5-small/tree/614241f622f53c4eeff9890bdc4f31cfecc418b3) | 36 | 14 | 3 | 7.6 |
| [Horizon multilingual reranker small](https://huggingface.co/Horizon-Labs/multilingual-reranker-small/tree/71cee4be46041e0d204350b57189e5903fe735e1) | 38 | 15 | 2 | 28.6 |

All models received the same requests, but the adapters differ. The two ONNX retrieval models rank labels without a calibrated “none” choice or full window context. They are candidates for narrowing lists, not trusted dispatchers. D1 models also see the formatted view and completion condition. The 600M model correctly selected just one of ten valid Swift targets. Raw speed alone would have selected a weak route.

## What shipped

- Numeric accessibility IDs once hit a letter-only validator. They now reach the original grounding scorer, with duplicate and secret checks. Startup verifies the checkpoint. Counters expose the chosen route without storing prompts. The helper releases the less recently used model after 15 idle seconds plus cleanup time.
- The second comparison ran three deployment candidates twice in opposite order on the expanded bank. A mixed list with a scroll and generic buttons can qualify. For a single, explicit settings topic with one matching pane, the model can choose that pane or decline. The exact Swift option IDs survive. Duplicate names, missing targets and negation can stop the call before scoring.
- Through the installed loopback service, 58/60 decisions matched the regression bank. The two abstentions were screen resolution and storage details. The guard answered 23 cases. D1 handled 37. The same service got 16/16 additional synthetic cases right after selection, including distractors and reordered options. Eight were guard refusals, seven went to the selected checkpoint, and one used stock. The new cases are now regression tests. Run `python3 -IB integrations/local/check_replay.py 8765` when the service is idle.
- All ten positive Swift fixtures initially put the right label first because the candidate builder sorts by relevance. The extra examples vary that position. Repeated passes are not independent samples. None of these tests establishes live application completion, user satisfaction or API cost savings.

## How other tools inform the design

| System | Useful idea | Boundary for Godspeed |
|---|---|---|
| [Skydive](https://openai.com/index/meet-skydive/) | Live speech, interruption and visual explanations | Godspeed accepts a final stop event from its host. No always-on microphone or live annotation layer was added. |
| [Cua](https://github.com/trycua/cua) | Separate drivers, evaluation and virtual desktops | A background window shares the user session. Isolation for untrusted jobs still needs a separate desktop. |
| [Benson](https://github.com/kenveroworks/benson) | Local speech, model tiers, privacy filters | Local speech does not imply a local planner. Godspeed keeps endpoint and evidence limits separate. |
| [Anil-matcha](https://github.com/Anil-matcha/open-skydive) | Validate each command against the observation that produced it | Recheck the window and control at dispatch. |
| [Freefall](https://github.com/walidboulanouar/freefall) | Provider comparisons, shortcuts and cancellation | Qualify models on local tasks and bind interruption to a request. |
| [Valen](https://github.com/Valen-Team/open-skydive) | Observation-bound clicks, expiring approvals | A stale reference must not authorize a new target. |
| [Nafis](https://github.com/nafisfaysal/OpenSkydive) | Local workers and OCR disagreement handling | Verify model revisions and decline ambiguous targets. |
| [Doppio](https://github.com/bigai-nlco/Doppio) | Separate decision, reasoning and voice services | A host turn token invalidates queued work. The host still owns speech and takeover detection. |
| [Steelman](https://github.com/Steelman-Labs/open-skydive) | Plan revisions and stale-frame checks | An input already in flight can have an unknown outcome. |
| [Dexter-1](https://github.com/Steelman-Labs/dexter/tree/4ae13201211fb2ac680aef82701916a2ed51f4e5) | Visual mouse policy for gestures, separate from next-action ranking | 110 fake-desktop action, frame and protocol tests passed. [Recorded MLX replay](../../integrations/dexter/README.md) also ran the released weights without moving a real pointer. The upstream example uses Godspeed’s helper port. Keep separate and isolated. |

## Why the perception paths differ

[Steelman’s Dexter introduction](https://steelmanlabs.com/blog/dexter-1-08b) explicitly explores direct video-to-pointer interaction on dynamic surfaces. Its headline benchmark scores include a separate planner. Those results cannot establish an advantage over a named accessibility control on a static screen. [Skydive](https://openai.com/index/meet-skydive/) describes live audiovisual interaction. Its public description does not specify whether it also uses accessibility or OCR.

Godspeed can type, set values and send keys through its existing driver. A verified workflow or an exact switch can use zero model calls inside Godspeed. A local ranker scores current choices. OCR reads labels. Vision can propose a location when evidence is sparse. A gesture policy predicts a sequence of mouse states, which is only evaluated offline here. The host retains authority over dispatch, risk checks, cancellation and verification. A successful prediction alone cannot establish that the application changed.

A provider change needs matching evidence on the same fixtures, a new staged fingerprint and a replay through the local HTTP boundary. Use `provider_eval.py` for alternative loopback providers. A different model family may also require a new adapter, input format or runtime. No upstream change is installed automatically.
