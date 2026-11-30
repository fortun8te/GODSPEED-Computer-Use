# Local helper comparison on 20 Nov 2026

The running `127.0.0.1:8765/health` reported `d1-2B-mlx8bit`. The GS3 training notes identify `d1-2B-gs3-mlx8bit` as the intended checkpoint. Both directories exist. The measured results below use the checkpoint reported by the helper. Its health reply did not advertise decision pictures.

This run sent 100 decision requests and six locate requests, sequentially. Each text case compared the old screen prefix and the new selected screen with the same goal, history and options. Variants alternated order. Median and p90 include request overhead. The first chooser request included a cold load.

## Text

Chooser abstention applies the current probability and lead cutoffs. A correct abstention counts as a correct policy choice when no option fits. Decision abstention counts calls that would emit no hint at the confidence cutoffs, including `act`. Completion hints are off by default.

| Split | Route | View | Top choice correct | Abstained | Median / p90 |
|---|---|---|---:|---:|---:|
| Dev | Choose | Old | 2/8 | 8/8 | 280 / 4572 ms |
| Dev | Choose | Focused | 7/8 | 3/8 | 244 / 374 ms |
| Dev | Decide | Old | 4/10 | 7/10 | 264 / 585 ms |
| Dev | Decide | Focused | 7/10 | 5/10 | 227 / 593 ms |
| Held out | Choose | Old | 8/16 | 16/16 | 194 / 458 ms |
| Held out | Choose | Focused | 12/16 | 6/16 | 233 / 362 ms |
| Held out | Decide | Old | 8/16 | 12/16 | 268 / 468 ms |
| Held out | Decide | Focused | 9/16 | 10/16 | 276 / 587 ms |

At the current chooser settings, held-out policy accuracy was 4/16 old and 13/16 focused. The focused chooser incorrectly ranked the Display options “Show Details” button above the identical Hearing options button in one Settings case. Its score cleared both cutoffs. The legacy chooser abstained on every held-out row.

The dev-only fit for the focused chooser was 0.70 minimum probability and a 0.35 lead. It accepted five correct dev actions. On held-out examples it had 11/16 correct policy choices, nine abstentions and zero wrong actions. No legacy setting qualified. The focused dev fit for completion was 0.86, matching the existing value. At that cutoff the focused view produced two correct held-out completion hints from four completed cases. The old view produced zero hints. Runtime thresholds stay at their existing values.

The summary keeps the GS3 training layout, including the `Screen:` label and plain window and element rows. The different line selection, the omission note and optional pictures change what the model sees. This run cannot tell whether GS3 needs retraining. It takes a paired GS3 run to answer that.

## Synthetic screen locations

| Pipeline | Correct | Abstained | LFM calls | Median | p90 |
|---|---:|---:|---:|---:|---:|
| LFM only | 2/4 | 1/4 | 4 | 1487 ms | 15002 ms |
| OCR first | 2/4 | 1/4 | 2 | 885 ms | 92534 ms |

OCR found both labelled targets in 390 and 499 ms. One request timed out per pipeline. Both pipelines proposed a point for a missing target. This scores proposed points. Unit tests cover coordinate mapping, changed pixels and the policy for accepting a hit. Live AX hit-testing was outside this run. The sample and timeout variation prevent a reliable speed comparison.

The picture patch applied to a staging copy and passed 16 stubbed requests across `/choose` and both `/decide` modes. Live decision pictures and native click delivery were not run. The comparison measures local requests and does not measure cloud token savings.

## Helper recheck on 21 Nov 2026

I ran the same synthetic dev/held-out decision fixtures against the running helper and a temporary GS3 helper on port 8766. No real screen state was sent. The live helper stayed on its original settings and process.

| Focused input, held out | Stock d1-2B-MLX-8bit | Godspeed GS3 d1-2B-MLX-8bit |
|---|---:|---:|
| `/choose` top choice | 12/16 | 13/16 |
| `/choose` policy at dev-fitted cutoffs | 11/16 policy-correct, 9 abstain, 0 wrong actions | 14/16 policy-correct, 5 abstain, 1 wrong action |
| `/decide` top label | 9/16 | 14/16 |
| `/decide` hints at current confidence thresholds | 6 correct hints, 10 abstain, 0 wrong hints | 11 correct hints, 4 abstain, 1 wrong hint; 3 correct `done`, 0 false `done` |
| Median `/choose` / `/decide` latency | 160 / 163 ms | 214 / 217 ms |

The fixtures are small and synthetic. The GS3 checkpoint looks better on the focused decision view, with one extra wrong choice and one wrong hint in 16 held-out rows. This is not a live task success rate. The helper's running `/health` identified the stock checkpoint, so the candidate was not applied to the user service.

The 1280-pixel visual route repeatedly exceeded the local request deadline: LFM3-VL was loaded but not inference-warm. The paired 640-pixel staging route returned the target on 3/4 visual fixtures for both legacy and focused inputs, with most warm calls under 0.7 s. It also proposed a point for the intentionally missing target; Godspeed's live AX hit check was not part of this fixture score. A direct 1280-pixel synthetic request took 67.6 s cold, followed by 6.5, 3.7, 0.7 and 0.7 s; the first 640-pixel request in the paired run took 10.2 s, then LFM calls were under 0.7 s. Godspeed's default visual-helper timeout is 8 s, so cold LFM still needs a prewarm path before this is reliable. No live helper settings were changed.

The 21 Nov harness accepts `--base-url` and `--skip-grounding` for comparing a candidate helper without replacing the running service. The fixture-only export and decision requests ran locally; the JSON reports were written under `/tmp/godspeed-local-eval*`.

## Baseten decision models from 21 Nov research

A Marktechpost summary covers [bison-1](https://huggingface.co/baselabs/bison-1) and [groundhog-1](https://huggingface.co/baselabs/groundhog-1). Baseten describes them as typed, single-prefill decision models that return option probabilities rather than free-form text. bison-1 is 31B dense, has a reported Artificial Analysis Decision Index v2.1 score of 76 and Brier score 0.14. groundhog-1 is 26B MoE with about 4B active parameters; it has no official Decision Index score yet. Both expose 128k context and text/image inputs. [Baseten launch post](https://www.baseten.co/blog/meet-bison-1-and-groundhog-1/), [Artificial Analysis index](https://artificialanalysis.ai/evaluations/artificial-analysis-decision-index)

The score is for general document decisions, tool calling, knowledge, reasoning and invariance, not computer-use task completion. Both Hugging Face cards list BF16 weights. At 31B and 26B total parameters, neither is a practical drop-in for this 32 GB Mac without quantization or offload; the advertised 4B active count does not mean groundhog's full weights occupy 4B parameters. Baseten's hosted API is $0.10/M input tokens for bison-1 and $0.035/M for groundhog-1. No API request or local conversion was made. The trained 2B GS3 result above is the only new Godspeed-specific comparison.
