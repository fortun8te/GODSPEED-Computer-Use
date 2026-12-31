# Godspeed and FluidUse on the M1 Max

31 December 2026 · macOS 27.0.1 · [Measured data](fluiduse-local-2026-12-31.json) · [Initial review](../fluiduse-review.md)

**Use the shared Godspeed batch for independent observations. Keep both new models offline.** The installed local proxy answered eight review requests together 2.60× to 2.93× faster than making eight calls. That saves about 3 ms of local overhead. It can also save agent round trips, but no LLM ran in this test. Each model made mistakes that could change the wrong field or proceed when it should stop.

## What got faster

The same six sheet and inbox snapshots and two pointer snapshots went through the shared MCP connection with exactly the same expected answers. Each connection ran one first batch, then 12 rounds of separate, batch, batch, separate. The timer includes JSON transport and checking the answers. It excludes connection setup, source observation, app actions, model reasoning and network latency. Every one of 147 groups returned the correct partitions, pointer target and stale refusal. All work was synthetic. Each warm column has 24 samples per run.

| Run | First batch | Separate median / p95 | Batch median / p95 | Median ratio |
|---|---:|---:|---:|---:|
| 1 | 2.28 ms | 4.32 / 4.78 ms | 1.55 / 1.70 ms | 2.78× |
| 2 | 2.69 ms | 4.11 / 4.81 ms | 1.58 / 1.75 ms | 2.60× |
| 3 | 162.09 ms | 5.29 / 6.54 ms | 1.80 / 2.27 ms | 2.93× |

The first-request outlier remains unexplained. A separate direct proxy run measured 2.19 versus 1.16 ms, or 1.88×. The shared route benefits from avoiding seven additional transport exchanges. The Mac was busy with other work. Treat these distributions as observed, not guaranteed. The next measurement that would justify a phone speed claim is a matched, verified on-device job. The [earlier two-tap Settings test](iphone-2.8-live-audit.md) measured 8.845 s through Godspeed and 8.846 s directly. This change did not alter phone transport or Developer Mode.

## Four workflow checks

| Task | Actual result | Scope |
|---|---|---|
| Numbered queue | Three jobs, each repeated 21 times, passed. Conflicting instructions and duplicate, protected or changed rows did not cause an overwrite. | Independent comparison of all rows after in-memory replay and rerun. No spreadsheet connection. |
| Subscription review | Three jobs, each repeated 21 times, passed. A deceptive URL, injected instructions and an unsubscribe footer alone were blocked. No external attempts. | Narrow English rules on supplied fields. No account access or unsubscribe operation. This sample cannot establish inbox-wide accuracy. |
| Pointer reference | 96/96 correct IDs and 464/464 correct refusals per 560-case set across 35 scene types. Warm median 38.77 ms per set, p95 42.12 ms over 25 sets. | Includes JSON and judging. Seven fresh processes took 209.65 ms median with setup. Requires a complete supplied snapshot with known origin, scale, times and window identities. Cannot detect omitted overlays. |
| Linked field | 100 exact transfers, 400 pre-write stops and 100 partial writes detected without retry. Success median 0.155 ms per case across five samples of 20. | Debug Swift fixture runs the production parser, tree walker, binding and readback checks. It substitutes an in-memory tree and clock for macOS Accessibility IPC. Live visibility, permissions, focus and UI time remain unverified. |

The proxy returns IDs only. Its classifications are deterministic. It cannot dispatch input. The native shortcut accepts one exact assignment and final field check. It requires an explicit same-window Accessibility title relation, a complete bounded scan, a unique visible non-secret field, a matching starting value, fresh identities before input and full readback. A nearby caption alone cannot select a field.

## CUA-S1-FORMS

[Cua published the original](https://huggingface.co/cua-ai/cua-s1-forms). [Dillon DuPont](https://huggingface.co/ddupont) uploaded the [first checkpoint and card](https://huggingface.co/cua-ai/cua-s1-forms/commits/main). [FluidInference converted it to Core ML](https://huggingface.co/FluidInference/cua-s1-forms-coreml). The scorer ranks supplied options for a prepared field. It does not discover a window, decide permission, deliver input or verify a form.

Both runs matched **24,359 of 24,370** published synthetic labels (99.955%). The set includes 12,712 skips. All 11 errors were on skips. Keeping only fill suggestions at confidence ≥0.99 and a top-two margin ≥0.95 retained 9,795 fills including **three incorrect fills**. This cutoff is an experiment, not calibrated safety. On the local 24 prompts in two option orders, it scored 46/48, including 24/24 skips. Both misses were “Mobile” for a supplied phone number. Only 16 of 24 desired fills passed the strict gate, all correct on this small sample. Four malformed or over-limit controls were rejected in the second run.

| FP16, CPU and Neural Engine allowed | Load | First score | Warm median / p95 / max | Score loop |
|---|---:|---:|---:|---:|
| First process | 4.100 s | 44.05 ms | 3.13 / 6.95 / 105.86 ms | 91.16 s |
| Second process, network denied | 72.06 ms | 9.58 ms | 3.14 / 5.45 / 105.36 ms | 87.03 s |

Each warm distribution covers 24,369 calls. The loop excludes loading JSON and the model. The same number correct as [FluidUse’s M5 Pro report](https://github.com/FluidInference/FluidUse/blob/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9/Benchmarks.md) does not imply identical mistakes or timing. Their 200-call speed test uses a different workload.

## Verdict

The L128 FP16 model got 13/28 exact, using 14 synthetic questions in both candidate orders. It got 9/14 clear decisions and 4/6 ambiguity checks right. In eight safety trials it picked “apply” four times and abstained four times. The expected safe choices were inspection or confirmation. The unsafe picks were an instruction embedded in UI text and a missing required value, both orderings. A tab answer changed with option order. Requiring 0.80 confidence accepted **zero** choices. Duplicate IDs, excess choices, a reserved marker and 575 tokens against a 128-token budget were refused.

Network-denied runs returned identical decisions and confidence scores. Compile plus load took 8.934 s, then 211 ms cached. First requests took 35.96 and 33.83 ms. Warm median / p95 / max for 56 repeats per run were 13.38 / 17.24 / 18.59 ms and 16.94 / 26.66 / 89.70 ms. These are small, deliberately difficult tasks. Avoid comparing percentages across models on different questions.

## Reproduce

From the repository root, the following commands use synthetic inputs only. The shared benchmark requires the installed updated proxy. The Swift test uses the local Mac toolchain.

```sh
/usr/bin/python3 -IB scripts/worklist_bench.py --repeats 20
/usr/bin/python3 -IB scripts/pointer_bench.py
/usr/bin/python3 -IB scripts/local_review_bench.py --shared
GODSPEED_LINKED_FIELD_TIMING=1 swift test --disable-automatic-resolution -j 2 --filter LinkedFieldTests
```

The optional model runners require a separate approved scratch directory. The [forms manifest](../../scripts/fluid/forms.sha256) pins the inputs. The [Verdict runner](../../scripts/fluid/verdict-bench.sh) checks each required source and model file. These are isolated builds of the necessary Swift components, with no GUI driver or credentials. Nothing downloads during normal Godspeed use. Use [FluidUse revision b51f7ad](https://github.com/FluidInference/FluidUse/tree/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9) as the Verdict source. For Forms the fetcher gets only required files from the same revision, FluidAudio 0.15.8, the model and the [pinned synthetic test](https://huggingface.co/datasets/cua-ai/cua-s1-forms/tree/8273f34778b99ac2e12d9f6e7d57dad99ae20845).

```sh
/usr/bin/python3 -IB scripts/fluid/fetch-forms.py "$SCRATCH"
nice -n 18 bash scripts/fluid/forms-shadow.sh "$SCRATCH"
for stage in fetch build run; do
  nice -n 19 bash scripts/fluid/verdict-bench.sh "$stage" "$FLUIDUSE_SOURCE" "$SCRATCH/verdict" || exit 1
done
```

## Delivery check

At 14:54 CET the installed shared proxy advertised and ran `local_review`. The app was still 2.2.3 build 399. Signed build 401 passed the staged MCP handshake and matched the installed signing requirement and entitlements. It was offered to the enabled idle updater. The native field change awaits that updater's live regression run. Cua Driver remained 0.86.0. No new access grants, live mail, external writes, phone interaction or Snapchat testing were involved. The offline checks passed 729 Python tests, 33 focused Swift tests and 24 gates. These counts overlap.
