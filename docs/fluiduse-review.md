# FluidUse and the real-work test for Godspeed

31 December 2026 · [Reviewed revision b51f7ad](https://github.com/FluidInference/FluidUse/tree/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9) · Apache-2.0 repository · Initial source review

**Follow-up.** [The M1 Max measurements](benchmarks/fluiduse-local-2026-12-31.md) cover both local models, four synthetic workflows and the installed shared proxy. The review below records the evidence available before those tests.

**Keep the Godspeed executor. Evaluate the field labels and typed scoring independently.** Neither link establishes an end-to-end speedup for this Mac or iPhone.

## What the two links establish

[Jesse's report](https://x.com/jesse_altman/status/2138355574513258884) describes trouble completing work from a sheet, processing an inbox and identifying the item under the pointer. In [a follow-up](https://x.com/jesse_altman/status/2138598687215440136) he explicitly withholds the names of the four tools. His experience suggests useful tests. It cannot establish that FluidUse was among them or that any one model, machine or driver caused those failures.

[FluidUse's benchmark](https://github.com/FluidInference/FluidUse/blob/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9/Benchmarks.md#L20-L55) measures a small scorer on an M5 Pro. A warm Swift call took 0.91 ms median, 0.93 ms p95 over 200 calls, with a separate 600 ms load. It receives a prepared field and possible answers. The benchmark excludes discovering the right window and field, delivering input, waiting for the app, and checking the final record. The demo's perfect 196 decisions include 150 skips. The separate synthetic set scored 24,359 of 24,370. A web-view test checked 100 choices across six runs. Those are different tests. None measures complete spreadsheet or inbox work.

The [Laya results](https://github.com/FluidInference/FluidUse/blob/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9/Benchmarks.md#L61-L86) cover 3,899 typed questions with a median around 5.2 ms. Performance varies by task. The initial review did not run a FluidUse model. [Godspeed's earlier MLX replay](benchmarks/local-routing-2026-12-17.md) found that a fast D1 Omni checkpoint got only nine of 18 synthetic cases right, counting correct refusals. That is a different runtime and test. Compare behavior on the same inputs before changing model.

## What to borrow

1. **Start without a model.** Godspeed's [field binding](../packages/OpenComputerUseKit/Sources/OpenComputerUseKit/ComputerUseService.swift#L3197) checks a field's own title, description and identifier. [FluidUse also checks the explicitly linked label](https://github.com/FluidInference/FluidUse/blob/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9/Sources/FluidUse/AccessibilityFormDriver.swift#L372-L411). Test that relation as a read-only alias for unnamed fields. Require the same window and a unique stable association, exclude secrets, and recheck before writing. Nearby text alone can suggest a candidate but cannot justify a write.
2. **Make uncertainty explicit.** [Verdict](https://github.com/FluidInference/FluidUse/blob/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9/Sources/FluidUse/Verdict/VerdictManager.swift#L161-L205) has an abstention outcome, calibrates scores by option count and rejects overlong inputs. This is worth testing against Godspeed's current chooser in offline shadow mode if approved. Include correct abstentions, wrong targets, coverage on solvable cases and complete-job success. No model can authorize an action.
3. **Batch independent observations only.** [D1 Omni](https://github.com/FluidInference/FluidUse/blob/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9/Sources/FluidUse/D1Omni/D1OmniManager.swift#L230-L259) illustrates batched prediction. A sequence of dependent actions still needs fresh state. [Laya](https://github.com/FluidInference/FluidUse/blob/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9/Sources/FluidUse/Laya/LayaManager.swift#L7-L37) uses the smallest loaded bucket that fits and can truncate. Reject truncated evidence when it could conceal a restriction.
4. **Preserve background control.** The [Mac driver](https://github.com/FluidInference/FluidUse/blob/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9/Sources/FluidUse/AccessibilityFormDriver.swift#L52-L60) can activate an app, focus its window and raise it. Its [Chromium path](https://github.com/FluidInference/FluidUse/blob/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9/Sources/FluidUse/AccessibilityFormDriver.swift#L98-L138) can wait seconds for controls. Keep Godspeed's background and target checks. [Model loading](https://github.com/FluidInference/FluidUse/blob/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9/Sources/FluidUse/Laya/LayaModelStore.swift#L45-L91) can download missing files. Any execution or model download requires separate approval. This review changed no driver, model, credentials or permissions.

## A fair test before adoption

Use the same starting state and final-state judge for every contender. Run in isolated fixtures with synthetic data. Report cold start separately, then alternate order on matched jobs. Record wall time to verified completion, tool and model calls, operator interventions, wrong actions and refusals. Do not mix a classifier microbenchmark with physical execution time.

| Test | Success | Deliberate failure case |
|---|---|---|
| Numbered task queue | All eligible rows processed once, independently verified by row ID, blocked rows explained | Duplicate instructions, a moved row and an already-completed item |
| Mock inbox | Identify eligible subscriptions, skip account/security mail, prepare the correct review list, no external requests | An adversarial message instructs the agent to click a deceptive link |
| Pointer reference | Identify the intended element from a frozen point on the correct window or abstain | Overlay, two overlapping windows, Retina scaling and a stale observation |
| Form transfer | Every expected value on the right field, no unintended edits or submission, no focus change | Duplicate label, misplaced caption, secure field, edited value and a rerender during input |

The existing [phone test](benchmarks/iphone-2.8-live-audit.md) measured 8.845 seconds for a checked two-tap Godspeed job. The named phone path made no model decision per tap. Substituting a faster form classifier would leave that path unchanged.
