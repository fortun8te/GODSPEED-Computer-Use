# Benchmarks

For bounded local parameter search with matched controls, explicit measurement coverage and held-out qualification, see [Local evaluation and hill climbing](local-evaluation.md). The runner produces an evaluated recommendation; it does not apply settings or change code automatically.

## Release scorecard

| What we measured | Result | What the evidence covers |
| --- | --- | --- |
| Native tool execution vs. native Codex | **2.15× as fast** (12.51 s vs. 26.93 s) | Two guided runs per route, each checking the same 216 actions and 18 checkpoints. [Chart and method](#production-parallel_batches-tool) |
| Native time to final reply vs. native Codex | **42% less time** (24.72 s vs. 42.90 s) | The same matched runs, including model generation. The 2× end-to-end target remains open. [Chart and method](#production-parallel_batches-tool) |
| Native guided model usage vs. native Codex | **1.8% fewer tokens** (46,288 vs. 47,150) | Total input plus output, including cached input. [Token accounting](#production-parallel_batches-tool) |
| Outcome quality vs. native Codex | **Both passed every scored run** | The matched native fixture establishes equal success on that workload. A 2× quality gain remains unproven. [Independent outcome checks](#two-concurrent-108-action-jobs) |
| Model usage with one planning request | **About 51% fewer tokens** vs. guided GODSPEED on both fixtures | Includes planning. The prototype was tested on one fully scored native run and three scored Ardia runs. [Prototype results](#one-model-request-then-local-execution) |
| Saved jobs and confirmed native recovery | **Zero additional model tokens** | Installed local paths for [native replay](#replay-saved-native-jobs-locally), [native recovery](#resume-from-the-saved-plan), and [Ardia replay](#saved-ardia-replays). Recipe creation is outside this count. |

The guided Ardia comparison found essentially the same total model usage when four local calls were replaced by one. Both routes still used two model requests. The installed extended Ardia batch helps run long jobs in one session and clean up on cancellation. [Guided comparison and long-run checks](#a-120-step-ardia-replay)

The offline comparator reports speed and total-token ratios for each task and mode when both routes pass every scheduled trial and every pair has the relevant measurement. It leaves the ratio unreported when a route fails a check, measurements are missing, or the candidate median is zero. It also checks whether the candidate uses at most half the baseline tokens. A verified zero-token run can meet that target against a positive baseline. The outcome counts remain visible.

### Unfamiliar print dispatch form

Both agents received the same dispatch card, the same model and reasoning effort, and a background AppKit window. Each had to discover the controls, multiply the crate and label counts, replace the production note, select the requested revision exactly once and verify the outcome. Ticket 2 started with the previous note already in the field. The independent grader compared the entire document at selection time and the full sequence of selections.

| Route | Ticket 1 | Ticket 2 |
| --- | --- | --- |
| Native Codex | Pass, 51.59 s, 313,737 tokens | Pass, 46.28 s, 432,608 tokens |
| GODSPEED | Pass, 24.56 s, 147,786 tokens | Fail, 25.01 s, 147,579 tokens |

GODSPEED appended the second ticket to the first, selected the right file and incorrectly reported success. Native Codex completed both tasks. All four trials had zero fixture activations. Two foreground changes occurred during the second Codex trial. This is a small synthetic transfer test. [Trial data](media/benchmark-print-dispatch.csv) · [Reproduction script](../scripts/godspeed-print-dispatch-bench.py)

The batch tool description was updated to distinguish field replacement from insertion, and its schema requires objects for array-based completion checks. On a fresh pair with the same task and model, GODSPEED and native Codex both passed both tickets. The GODSPEED median was 18.00 s and 119,310 total model tokens. Native Codex used 47.75 s and 398,273 tokens. Both routes recorded zero fixture activations and one foreground change on their second ticket. Across the two series the independent checker passed GODSPEED on three of four tickets and native Codex on four of four. The fresh pair does not isolate a causal effect from the revised tool instructions.

![Time and model tokens for the repeated dispatch pair](media/benchmark-print-dispatch.svg)

## Matched workflows, 1 December 2026

The first native comparison used the local Godspeed 1.1.21 hardening build. Later sections identify the 1.1.22 builds and execution routes under test.

### Native Codex Computer Use and Godspeed

Both tools passed all four measured runs on an isolated AppKit fixture. The checker read the fixture’s saved result and verified the created folder on disk. Neither fixture recorded an activation.

![Bar charts showing a median of 6.02 seconds for Native Codex and 13.68 seconds for Godspeed, with 2,232 and 1,748 payload tokens respectively](media/benchmark-native-dec01.svg)

| Workload | Native Codex | Godspeed | Runs per tool |
| --- | ---: | ---: | ---: |
| 13 actions: calculate, edit a document, select a file and create a folder | 8.59 s | 7.14 s | 1 |
| 36 actions: repeated document edits and file selections with three checks | 6.02 s | 13.68 s | 3 |
| 36-action request and reply text | 2,232 tokens | 1,748 tokens | 3 |

The 36-action test varied run order and reports medians. From request through result, Native Codex was 2.27× as fast in this workload and Godspeed used 22% fewer payload tokens. Native grouped actions between three state checks. Godspeed ran one batch with three local waits. The test excluded fixture setup and independent grading. One preliminary native selector miss sent no input and preceded the measured trials.

Both arms executed supplied plans. The reference tokenizer was `o200k_base`, applied separately to the serialized tool arguments and returned text. Provider billing, cached context, reasoning, and open-ended planning are outside this measurement.

### Godspeed 1.1.22 window checks

Two signed 1.1.22 builds ran the same 36 actions and three checkpoints with automatic window pinning. Six interleaved runs per build verified the saved document and file selection. The fixture recorded zero activations in all 12 runs. The update combines the live control identity and owner-window accessibility reads when the control's identity can be checked without its value.

```text
Median tool time in seconds
Before        ████████████████████  5.50
Updated       ██████████████████    4.85
```

Median time fell by 12%. Both builds used 1,298 median tool payload tokens with `o200k_base` over the serialized tool name and arguments plus returned text. This A/B used the native driver directly and compared only the two Godspeed builds.

Run the workload against the installed build with `python3 scripts/godspeed-native-four-task-bench.py --alternating-edits --repeat 6 --output /tmp/godspeed-edits.json`. It creates a fresh fixture for each run and saves the tool request and reply for token counting. The fixture records the document at every selection, so incorrect edits, missing or double clicks, and incorrect ordering fail the independent check even when the final state matches. A foreground activation during a trial invalidates its background check.

A follow-up tested batching the role and parent reads used to identify list selections. All 12 trials completed, but median time rose from 4.80 s to 5.42 s, so the change was dropped. One control trial coincided with foreground changes. Excluding that trial gave medians of 4.49 s and 5.42 s. A separate four-second stack sample of the installed driver spent about 1.7 seconds inside the accessibility press call, making action delivery a higher-priority target than ancestry inspection on this fixture.

The installed completion-check update reuses the initial pin read and the final observation when both provide complete evidence from the same window and process. The traced workload used four accessibility tree walks, down from six. Six interleaved runs per build verified every edit and selection in order.

```text
Median tool time in seconds
Before        ████████████████████  5.64
Updated       ██████████████████    4.94
```

Median time fell by 12%. Both builds used 1,294 median tool payload tokens under the same counting method. The median for trials with zero foreground changes was 5.35 s before and 4.69 s after. Two control trials and one updated trial coincided with a foreground change. No trial activated the fixture.

### Repeated actions with batch templates

The same signed 1.1.22 driver ran six interleaved trials of each request format. Both formats executed all 36 native actions and three checkpoints in order. The independent fixture verified every document value at each selection.

| Median tool payload | Explicit steps | Template |
| --- | ---: | ---: |
| Request | 836 tokens | 534 tokens |
| Reply | 450 tokens | 450 tokens |
| Total | 1,286 tokens | 984 tokens |

The template cut payload by 23%. The batch tool definition gained 122 tokens in the tool-list response. Tool time varied across runs, with medians of 7.15 s for explicit steps and 5.19 s for the template. Two template trials coincided with foreground changes. Neither format activated the fixture. The token comparison counts serialized tool requests and reply text with `o200k_base`. It excludes model billing, cache accounting and planning.

Run `python3 scripts/godspeed-native-four-task-bench.py --template-edits --repeat 6 --output /tmp/godspeed-template-edits.json` for the template format. Use `--alternating-edits` for the explicit format.

Another A/B combined the live window role and minimized-state reads before each pinned action. All 12 template runs passed the order check. The median rose from 5.85 s to 6.42 s, so the candidate was dropped. Among runs with zero foreground changes, the medians were 5.74 s and 6.19 s.

### Small-window checkpoints

The installed update takes a fresh full read first for text waits in automatically pinned windows with a recent complete tree of at most 32 lines. If the condition is absent, polling continues on the ordinary schedule. A trace of the three checkpoints showed three shallow probes and three full reads before, then three full reads after.

| Median across six runs per build | Before | Updated |
| --- | ---: | ---: |
| Three checkpoints | 345 ms | 227 ms |
| Whole 36-action batch | 5.59 s | 5.30 s |

All 12 runs passed the independent action-order check. Two updated trials coincided with foreground changes. Neither build activated the fixture. The app retained the same completion checks and expanded actions in both arms.

### Parallel native reads

Two independent MCP clients each read their pinned AppKit fixture window six times. The benchmark alternated sequential and parallel execution on the installed 1.1.22 build and timed only the reads.

| Scheduling | Median for 12 reads | Correct reads |
| --- | ---: | ---: |
| Sequential | 0.800 s | 72/72 |
| Parallel | 0.249 s | 72/72 |

Every response matched its expected app and window. The fixtures recorded zero activations and zero foreground changes. This compares two scheduling modes within Godspeed and measures reads.

Reproduce with `OPEN_COMPUTER_USE_MODEL_HELPERS=0 python3 scripts/godspeed-native-four-task-bench.py --parallel-reads --repeat 6 --output /tmp/godspeed-parallel-reads.json`.

### Independent native write diagnostic

Two clients started the 36-action template workload at the same time, each targeting its own AppKit fixture process in strict background mode. Three start-to-finish samples through the shared app agent took a median of 13.64 s for both jobs. Three samples using two separate local driver processes took a median of 4.30 s. All 12 jobs passed the complete action-order check. No fixture activated. Two shared-agent samples coincided with foreground changes elsewhere. The shared-agent sample without a foreground change took 10.84 s.

The separate processes were a test setup that bypassed the app-agent scheduler. The result measures potential throughput on independent windows with no shared task state.

### Parallel native jobs through the app agent

Two established client connections each submitted the 36-action template batch against a different AppKit process. Three paired comparisons on the same signed build alternated ordinary admission and opt-in process-scoped admission. This timing includes admission, both batch replies and the independent action-order check.

| Scheduling | Median for both jobs | Correct jobs |
| --- | ---: | ---: |
| Serial admission | 10.03 s | 6/6 |
| Process-scoped admission | 4.61 s | 6/6 |

The parallel route took 54% less time. Reply telemetry confirmed the admission mode on each job. Two serial samples and one parallel sample coincided with foreground changes elsewhere. No fixture activated. With zero foreground changes the available samples were 10.03 s for serial admission and 4.23 s as the median for parallel admission.

On the installed package, two further paired trials took 8.43 s in serial admission and 5.08 s in parallel at the median. All eight jobs passed. The two parallel trials recorded zero foreground changes. A same-process test on the signed build recorded two complete batches in order with zero foreground changes.

After admitting named goals with explicit completion checks, two paired trials on the signed candidate took 10.14 s under serial admission and 4.91 s in parallel. Each batch included a named goal and the same three completion predicates. All eight jobs passed with zero foreground changes.

Reproduce with `OPEN_COMPUTER_USE_MODEL_HELPERS=0 python3 scripts/godspeed-native-four-task-bench.py --parallel-writes --repeat 3 --output /tmp/godspeed-parallel-writes.json`.

### Cancelling parallel native jobs

The fixture starts a batch, confirms its first write, then holds it at a text checkpoint. A second request queues for the same process while a 36-action peer starts in another process. The test cancels the queued request and the running batch separately, checks their delivery receipts against the saved document, verifies the peer completed every action, and submits a fresh write to the released process.

All six signed-build trials passed with zero foreground changes. Queued cancellation replies took a median of 35 ms and active checkpoint cancellation took 74 ms. One earlier trial encountered an AX press timeout after the peer had already selected a file. Parallel native batches now avoid setting the process-wide accessibility timeout during window lookup. The peer press timeout did not recur in the six signed-build trials.

All three installed trials passed their action checks. Two trials recorded foreground changes elsewhere. The independently monitored trial kept Ardia in the foreground and passed all four checks.

Reproduce with `OPEN_COMPUTER_USE_MODEL_HELPERS=0 python3 scripts/godspeed-native-four-task-bench.py --parallel-cancel --repeat 6 --output /tmp/godspeed-parallel-cancel.json`.

### Fresh native Codex comparison

The installed Godspeed build and native Codex through `@oai/sky` ran two matched trials per workload, alternating which tool ran first. Both performed the same ordered document writes and file selections. They checked each completed document at every third selection. Codex also checked the selected file on each of those reads. The fixture graded every selection and its exact document value independently. The 108-action workload required three consecutive Godspeed batches and ran in one Codex Node REPL call.

| Workload | Godspeed | Native Codex | Verified runs |
| --- | ---: | ---: | ---: |
| 36 actions, median tool time | 5.69 s | 8.23 s | 2/2 per tool |
| 108 actions, median tool time | 17.43 s | 21.94 s | 2/2 per tool |
| 36 actions, request and reply payload | 975 tokens | 708 tokens | 2 per tool |
| 108 actions, request and reply payload | 2,925 tokens | 780 tokens | 2 per tool |

Both tools ran scripted plans. Time includes driver calls and checkpoint reads. It excludes setup, separate fixture grading and model generation. The payload measurement uses `o200k_base` on serialized arguments and text replies. The Codex script generated the repeated document values locally, returned checkpoint booleans, and emitted 130 diagnostic tokens per run. Godspeed received the literal values and returned extra accessibility state for weak completion evidence. Provider token usage was outside this test. No fixture activated. Seven of the eight trials coincided with other foreground changes, and two trials per arm make these timings preliminary.

The first Godspeed trial exposed a multiline checkpoint failure. The write had succeeded, but the window's rendered text escaped its line breaks. The installed fix checks the unescaped value from the live accessibility observation. All 24 multiline checkpoints in the two scored workload sizes passed after the fix.

### Locally generated values and receipt-only replies

The same signed Godspeed build ran the 108-action fixture in three calls in both arms. Two interleaved runs per arm compared literal values and full observations with integer-range templates and receipt-only replies. Every write and selection matched the independent fixture in order. All nine checkpoints passed in every run. The fixtures recorded zero activations and zero foreground changes.

| Median | Literal values and state | Local values and receipts |
| --- | ---: | ---: |
| Request text | 1,548 tokens | 612 tokens |
| Reply text | 1,371 tokens | 408 tokens |
| Total tool payload | 2,919 tokens | 1,020 tokens |
| Tool time | 18.59 s | 15.79 s |

This reduced payload by 65%. The count uses `o200k_base` on serialized arguments and replies. The change preserves weak-evidence warnings. A deliberately failed generated checkpoint stopped before the next write and returned its recovery state. Total model usage requires separate matched model-session receipts.

### Extended template batches

Two interleaved runs per arm on the same signed build performed 108 actions and nine checkpoints. Each arm used locally generated values and receipt-only replies. The extended arm submitted one batch instead of three. Every action and checkpoint passed the fixture's order and outcome checks.

| Median | Three batches | One extended batch |
| --- | ---: | ---: |
| Request text | 612 tokens | 208 tokens |
| Reply text | 390 tokens | 328 tokens |
| Total tool payload | 1,002 tokens | 536 tokens |
| Tool time | 14.50 s | 13.92 s |

Both extended trials recorded zero foreground changes. One control trial coincided with foreground changes elsewhere. No fixture activated. A separate recovery test forced step 49 to fail, inspected the remaining 62 steps, and completed the same 108 actions in order. A duplicate resume produced no additional input.

Run `OPEN_COMPUTER_USE_MODEL_HELPERS=0 python3 scripts/godspeed-native-four-task-bench.py --extended-template-edits --output /tmp/godspeed-extended-edits.json`.

### Successful checkpoint receipts

The same 108 actions and nine checkpoints ran in one extended receipt-only batch on both builds. Two interleaved runs per arm passed the independent action-order check. The compact reply groups successful waits and reports their count. Weak evidence stays visible, and the per-step timings and recovery details are retained.

| Median | Detailed checkpoint lines | Grouped checkpoint receipt |
| --- | ---: | ---: |
| Request text | 201 tokens | 201 tokens |
| Reply text | 323 tokens | 52 tokens |
| Total tool payload | 524 tokens | 253 tokens |
| Serialized response | 12,883 bytes | 12,209 bytes |

Tool text fell by 52%. The full response still carries per-step metadata on weak evidence, so its byte count fell by about 5%. The paired timing samples ranged from 13.62–21.74 s before and 13.79–14.91 s after. One control sample coincided with foreground changes elsewhere. No fixture activated. These trials measure tool traffic and execution. Total model usage requires matched model-session receipts.

A separate run forced checkpoint 65 to fail after four successful waits. The failure reply retained all four detailed wait lines and the state needed for recovery. The remaining 53 steps resumed, the fixture verified the complete 108-action order, and a duplicate resume sent no input. The fixture recorded zero activations during the run, which coincided with three foreground changes.

The installed build reported all nine checkpoints in one line and passed the independent 108-action check with zero foreground changes during the monitored run.

### Compact structured receipts

Two paired runs per arm submitted the same 108 actions and nine checkpoints in receipt-only mode. All four passed the independent order check with zero foreground changes. The update replaced the 117 routine step records with counts of completed and verified steps. The weak-evidence status and inspection guidance remained in the reply.

| Median | Detailed records | Structured summary |
| --- | ---: | ---: |
| Serialized MCP response | 12,195 bytes | 683 bytes |
| Tokens in serialized response | 3,223 | 179 |
| Reply text | 51 tokens | 51 tokens |
| Tool time | 11.93 s | 12.72 s |

The serialization counts cover the full response, including metadata. The connected MCP tool exposed text and status in this session. Total model tokens require matched model-session receipts. Timing covers two runs per arm.

A separate interruption at step 65 retained all 65 recorded entries, including the failed wait. The remaining 53 steps resumed, all 108 actions matched the fixture in order, and a duplicate resume sent no input. This run recorded zero foreground changes.

The installed build returned a 684-byte response and passed the independent 108-action check with zero foreground changes.

### Native click-path trial

An eight-second sample of the 108-action fixture found about 2.1 seconds of sampled time inside the macOS accessibility press call. A candidate reused a freshly validated control role and deferred reading geometry until the direct click needed a fallback. Four interleaved runs per build verified the entire action order and all nine checkpoints.

| Click path | Median | Range | Verified runs |
| --- | ---: | ---: | ---: |
| Installed | 13.56 s | 12.03–14.57 s | 4/4 |
| Candidate | 12.91 s | 11.88–14.30 s | 4/4 |

No fixture activated. One installed trial coincided with a foreground change. The installed median excluding that trial was 13.29 s. The candidate also passed interruption and resume through checkpoint 65. The timings overlapped, so the click change was dropped.

### Model-driven native batch

Fresh Codex CLI sessions ran the 108-action AppKit fixture with `gpt-5.6-luna` at low reasoning effort. An independent record checked every write and selection. Checkpoints were counted from tool receipts. Model tokens are the session's reported input plus output, including retries. Cached input is included in input, and reasoning is included in output.

| Godspeed build and prompt | Model tokens | Tool calls | Confirmed waits | Action order |
| --- | ---: | ---: | ---: | --- |
| Installed, no example, trial 1 | 227,763 | 16 | 0/9 | Exact |
| Installed, no example, trial 2 | 134,234 | 2 | 0/9 | Exact |
| Candidate, no example, trial 1 | 438,137 | 16 | 0/9 | Exact |
| Candidate, no example, trial 2 | 622,666 | 20 | 0/9 | Exact |
| Installed, with worked example | 134,349 | 1 | 9/9 | Exact |
| Candidate, with worked example | 137,026 | 3 | 9/9 | Exact |

The candidate advertised a checkpoint that reused a generated write value. It passed a scripted run in 14.36 s with all nine checkpoints and zero foreground changes. Neither unaided model trial used that option. All four unaided sessions completed the actions and missed the intermediate checks. The worked example let the installed build complete the full task in one call. Both guided fixtures recorded zero activations and zero foreground changes. These are exploratory runs with one guided trial per build. The candidate was dropped, and the worked example was added to the local agent workflow guide. An installed-build scripted recheck passed in 12.75 s with zero foreground changes.

The first attempt to benchmark the native driver through noninteractive Codex CLI stopped at the tool approval. No actions ran in that attempt.

### Matched native Codex model tokens

Two fresh Codex App Server sessions per tool ran the same ordered 108-action fixture with `gpt-5.6-luna` at low reasoning effort. Both prompts included a worked example in the tool's normal interface. Native Codex used its bundled Node REPL and `@oai/sky`. GODSPEED used a single extended native batch on the signed 1.1.22 candidate. The benchmark controller responded immediately to approvals for indexed actions and reads in the synthetic native fixture. Other apps were outside its approval scope.

![Native Codex median time 35.81 seconds and 76.4k model tokens. GODSPEED median time 26.03 seconds and 80.7k model tokens.](media/benchmark-model-tokens-dec01.svg)

| Median across two runs | Native Codex | GODSPEED |
| --- | ---: | ---: |
| Time to final reply | 35.81 s | 26.03 s |
| Time in MCP tool calls | 17.47 s | 11.99 s |
| Total model tokens | 76,408 | 80,672 |
| Tool calls visible to the model | 1 | 1 |
| Independently verified action order and nine tool-confirmed checkpoints | 2/2 | 2/2 |

| Run order | Tool | Input tokens | Cached input tokens | Output tokens | Total tokens | Time to final reply | Foreground changes |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | Native Codex | 81,743 | 53,504 | 695 | 82,438 | 37.02 s | 2 |
| 2 | GODSPEED | 86,204 | 55,808 | 481 | 86,685 | 26.94 s | 1 |
| 3 | GODSPEED | 74,137 | 47,872 | 521 | 74,658 | 25.12 s | 0 |
| 4 | Native Codex | 69,706 | 45,568 | 672 | 70,378 | 34.61 s | 0 |

GODSPEED took 27% less time to the final reply and used 5.6% more total model tokens. Cached input is part of total input. All four fixtures recorded zero activations. The second run coincided with a different starting selection, which changed the strength of the final presence receipt. The independent result was exact in every run. Two runs per arm make this a preliminary result for one workload.

All four sessions made three model requests. GODSPEED's first input was 114 tokens smaller in both pairs. Its second input was 2,391 and 2,395 tokens larger, respectively. That request ran after tool discovery and before the UI actions, which locates the extra input in the tool context and preceding messages.

#### 36-action workload

The same harness ran nine rounds with three checkpoints. The two scored native runs each made five state reads. One additional native attempt read the tree 41 times, verified all three checkpoints, and took 39.24 s. That attempt did not follow the requested read schedule and is excluded from the medians below.

| Median across two runs | Native Codex | GODSPEED |
| --- | ---: | ---: |
| Time to final reply | 23.38 s | 21.73 s |
| Time in MCP tool calls | 7.39 s | 4.48 s |
| Total model tokens | 75,959 | 85,577 |
| Independently verified action order and three tool-confirmed checkpoints | 2/2 | 2/2 |

GODSPEED took 7% less time to the final reply and used 12.7% more model tokens. One GODSPEED run coincided with two foreground changes. Neither fixture activated.

The same signed build fixed a separate false negative in multiline completion checks. The old build reported a matching live field as unconfirmed because the rendered tree escaped its newline. The updated build matched the actual field value and rejected a literal backslash-n. Both cases were rechecked after installing the signed build, with zero foreground changes.

### Direct Code Mode tool calls

The previous 108-action model runs used one request to find the tool, one to call it, and one to report the result. A fresh set of runs named the configured Code Mode tool and included its required call shape. GODSPEED called `tools.mcp__godspeed__batch`, and native Codex called `tools.mcp__node_repl__js`. Both ran the same ordered workflow with `gpt-5.6-luna` at low reasoning effort. All four runs used two model requests and one tool call. All verified the complete action order and nine checkpoints, with zero foreground changes and zero activations.

![GODSPEED discovery used 80.7k tokens and 26.03 seconds. GODSPEED direct used 50.3k tokens and 26.81 seconds. Native Codex direct used 46.8k tokens and 32.93 seconds.](media/benchmark-direct-code-mode-dec01.svg)

| Route | Median model tokens | Median time to reply |
| --- | ---: | ---: |
| GODSPEED, previous discovery route | 80,672 | 26.03 s |
| GODSPEED, direct call | 50,262 | 26.81 s |
| Native Codex, direct call | 46,756 | 32.93 s |

| Direct trial | Input tokens | Output tokens | Total tokens | Time to reply |
| --- | ---: | ---: | ---: | ---: |
| Native Codex 1 | 46,172 | 653 | 46,825 | 33.15 s |
| GODSPEED 1 | 53,800 | 463 | 54,263 | 27.18 s |
| GODSPEED 2 | 45,798 | 463 | 46,261 | 26.43 s |
| Native Codex 2 | 46,103 | 584 | 46,687 | 32.72 s |

GODSPEED used 38% fewer median tokens than its previous route. Against direct native Codex it finished 19% sooner and used 7.5% more median tokens. One GODSPEED session received about 4,000 more injected input tokens in its first model request. Two runs per arm and variable host context leave the direct token ranking preliminary. The first pilot added a tool-name hint to the original instructions and needed two argument corrections. The working example calls out the top-level `app` and the literal write strings in the step's `values` array.

The installed build shrank the serialized batch schema from 4,546 to 3,323 bytes. The two live schemas were identical after removing descriptions. In a separate test, the discovery reply for the same four tool descriptions fell from 10,464 to 9,320 bytes. The direct calls above skipped that payload.

The first installed recheck still discovered the tool, took 25.94 s and used 72,215 model tokens in three requests. A second recheck explicitly made the direct batch the first tool call. It used two model requests and 46,083 tokens over 26.23 s. Both independently verified the action order and all nine checkpoints with zero foreground changes. The workflow guide now specifies the direct batch as the first tool call for known jobs.

### Pinned field checkpoints

For receipt-only batches, an intermediate multiline text checkpoint can check a recently verified write by reading its field again in the pinned native window. It needs the complete current value, the original accessibility root and a unique visible field. Any uncertain read follows the normal observation path. The final checkpoint still takes a whole-window observation.

The direct read restores the window resolver's timeout on the retained accessibility object before the next action. [Apple documentation on accessibility messaging timeouts](https://developer.apple.com/documentation/applicationservices/1459345-axuielementsetmessagingtimeout)

| 108 actions and nine checks | Median driver time | Verified runs |
| --- | ---: | ---: |
| GODSPEED before | 10.25 s | 3/3 |
| GODSPEED with direct field reads | 9.88 s | 3/3 |
| Native Codex `@oai/sky` | 14.07 s | 2/2 |

The two GODSPEED builds ran in interleaved order. Each updated run used eight direct checkpoints and 110 tool dispatches, down from 118. Driver time fell 3.6% at the median. Native Codex ran in two separate trials on the same host and verified the selected file on each checkpoint read. These times cover scripted UI execution and readback. All eight runs passed the independent action-order check with zero foreground changes.

A separate fixture replaced the document text after round 15's last selection. The four earlier direct checks passed. The batch reported a timeout at step 65 and retained all 65 receipts. After restoring the field, the paused batch resumed the 53 remaining steps and completed all 108 actions in order. A duplicate resume produced no additional input.

The installed build passed the independent action-order check with eight direct field reads and zero foreground changes.

Another candidate combined the observed window's role and minimized-state reads into one accessibility request. All six interleaved runs passed, as did the parallel-write and pinned-resume checks. Median time was 9.18 s on the installed build and 9.33 s on the candidate. The candidate was dropped.

Reproduce the GODSPEED workload with `OPEN_COMPUTER_USE_MODEL_HELPERS=0 python3 scripts/godspeed-native-four-task-bench.py --extended-template-edits --output /tmp/godspeed-field-checkpoints.json`. The output records `native_checkpoint_direct` for each call.

### Two concurrent 108-action jobs

Each tool received two independent AppKit jobs, one per fixture process. Each job wrote and selected files 108 times in order, checked the document every third round, and verified the final selection. GODSPEED used two MCP connections with process-scoped admission. Native Codex used two concurrent `@oai/sky` loops in one Node REPL call. Both waited for both jobs and graded each fixture's recorded state independently.

![GODSPEED takes 9.67 seconds of driver time versus 25.33 seconds for Native Codex. The end-to-end times are 34.79 seconds for GODSPEED, 40.45 seconds for Native Codex, and 21.59 seconds for the GODSPEED prototype.](media/benchmark-parallel-native-dec01.svg)

| Driver | Trial 1 | Trial 2 | Median | Verified jobs |
| --- | ---: | ---: | ---: | ---: |
| GODSPEED | 9.72 s | 9.62 s | 9.67 s | 4/4 |
| Native Codex | 26.52 s | 24.14 s | 25.33 s | 4/4 |

GODSPEED completed the pair 2.62× as fast on this driver workload. All eight jobs passed every checkpoint and recorded zero activations and foreground changes. This test times native dispatch and readback. The model runs below include the host.

Reproduce the GODSPEED side with `OPEN_COMPUTER_USE_MODEL_HELPERS=0 python3 scripts/godspeed-native-four-task-bench.py --extended-parallel-writes --repeat 2 --output /tmp/godspeed-dual-writes.json`.

#### Through Codex Code Mode

Fresh Codex App Server sessions ran complete worked recipes for both tools with `gpt-5.6-luna` at low reasoning effort. Two runs per arm finished both jobs and verified all 18 checkpoints. One exploratory native run read state 166 times instead of the scheduled 20 and is excluded from the model comparison.

| Route | Median time to final reply | Median model tokens |
| --- | ---: | ---: |
| GODSPEED through one Code Mode server | 34.79 s | 50,199 |
| Native Codex through Code Mode | 40.45 s | 55,100 |

GODSPEED took 14% less time and used 9% fewer model tokens. Both GODSPEED batches requested parallel admission. The App Server trace shows the first call completed before the second began in both trials, despite `Promise.all` in the Code Mode script. Independent local MCP connections overlap on the same installed build. An admission flag records eligibility, and the timing trace shows when execution actually overlapped.

#### One-request fixture prototype

A benchmark-only MCP wrapper accepted the two exact fixture jobs in one call and submitted them over two independent connections to the installed GODSPEED app agent. The two verified runs took 21.79 s and 21.40 s to their final replies, using 46,135 and 49,199 model tokens. Both completed the 216 actions and all 18 checkpoints with zero foreground changes. One run returned all checkpoint lines, and the other grouped the successful checks. The measured medians were 21.59 s and 47,667 tokens, about 47% less time and 14% fewer tokens than native Codex on this pair. One earlier attempt stopped at tool approval before sending input.

#### Production `parallel_batches` tool

The app agent now accepts the pair in one request. Live fixtures verified about 10 seconds of execution overlap, zero foreground changes, and all 216 actions and 18 checkpoints. A malformed second job sent no input to either app. Cancelling an admitted request returned separate receipts for both stopped jobs and released both slots for new work.

Two fresh model runs per tool used the same two 108-action workflows and `gpt-5.6-luna` at low reasoning effort. GODSPEED used its normal background proxy and the signed app agent. Native Codex used two concurrent loops in one Node REPL call. Every run passed the independent action-order check and all 18 checkpoints with zero foreground changes.

![GODSPEED one-request jobs took 24.72 seconds and 46.29k model tokens versus 42.90 seconds and 47.15k tokens for Native Codex.](media/benchmark-parallel-batches-dec01.svg)

| Route | Median time in the tool | Median time to final reply | Median model tokens |
| --- | ---: | ---: | ---: |
| GODSPEED `parallel_batches` | 12.51 s | 24.72 s | 46,288 |
| Native Codex | 26.93 s | 42.90 s | 47,150 |

GODSPEED completed the tool work 2.15× as fast, finished 42% sooner end to end, and used 1.8% fewer total model tokens. Each arm used one model-facing tool call. After installation, live checks again verified both app sequences, overlap, refusal before input, cancellation and reuse of the released slots. Reproduce those checks with `python3 scripts/tests/godspeed-parallel-batches-live.py`.

The guided runs made two model requests each. For GODSPEED, the first request used 22,678 input tokens on both runs. The request after verified execution used 23,139 and 23,141 input tokens. Native Codex used 22,945 for each first request and 23,551 and 23,556 for the follow-ups. These counts include cached input. The compact receipts reduce the added context, while the Codex host still sends the conversation again to write its final reply.

#### Replay saved native jobs locally

Save the same `{"jobs":[...]}` input in a file. The signed app runs the group, checks each outcome, prints the JSON tool result, and exits nonzero when a job fails.

```sh
OPEN_COMPUTER_USE_MODEL_HELPERS=0 \
  /Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse \
  call parallel_batches --args-file jobs.json
```

With model helpers disabled, the replay uses zero model requests and zero model tokens. The recipe already contains the steps and checks. Recipe authoring and decisions about how to recover a stopped job have their own cost.

On the signed 1.1.22 build, two local replays took 9.78 s and 9.63 s (median 9.70 s). Each verified all 216 actions and 18 checkpoints with zero foreground changes. A malformed second job left both apps untouched. An unmet check produced a nonzero exit and separate receipts for the successful and failed jobs. Terminating the command stopped both jobs and released their slots. If the caller exits before receiving its receipt, inspect the app before replaying.

#### Resume from the saved plan

The local `call batch` command accepts the checkpoint token as `resume` and the original batch or parallel group JSON as `resume_plan`. It selects the job for the checkpointed app, expands its templates, and fills only the missing slots. It validates the pending step structure and still uses the normal strict-background resume and original-window checks. The checkpoint retains its redacted representation. Use the original saved JSON because the checkpoint cannot compare the private values it omitted.

```sh
resume_args=$(mktemp)
trap 'rm -f "$resume_args"' EXIT
jq -n --arg token "$token" --slurpfile plan jobs.json \
  '{resume:$token, resume_plan:$plan[0], compact:true, return_state:false}' > "$resume_args"
OPEN_COMPUTER_USE_MODEL_HELPERS=0 \
  /Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse \
  call batch --args-file "$resume_args"
```

The installed signed build passed a live recovery from a missed check. The parallel job on the other app finished independently. The stopped job recovered 24 ordered selections from its original template with zero additional model requests and zero foreground changes. A changed target was refused before input, and submitting the used checkpoint again sent no input. Reproduce with `OPEN_COMPUTER_USE_MODEL_HELPERS=0 python3 scripts/tests/godspeed-parallel-batches-live.py --recovery-only`.

#### Native click diagnostics

A process sample found that native click execution spent most of its time waiting for macOS to finish the accessibility press. It also exposed extra accessibility reads used to format click diagnostics. The updated click path formats those messages only when diagnostics are enabled.

| Diagnostics disabled | Median local replay | Range | Verified runs |
| --- | ---: | ---: | ---: |
| Before | 13.06 s | 12.93–13.13 s | 4/4 |
| After | 12.79 s | 12.32–13.81 s | 4/4 |

The eight runs interleaved two signed builds on the same pair of fixtures. Every run verified 216 actions and 18 checkpoints with zero foreground changes. The overlapping ranges make the 2.1% median difference preliminary. Reproduce the comparison with `python3 scripts/tests/godspeed-parallel-batches-live.py --driver /path/to/before/OpenComputerUse --compare-driver /path/to/after/OpenComputerUse`.

### Godspeed browser routes

Ardia and the Chrome bridge each passed three runs of the same localhost form with a visible confirmation. Ardia took 72% less time at the median. Chrome returned 25% fewer characters.

![Bar charts showing verified form time of 1.88 seconds in Chrome and 0.53 seconds in Ardia, with 516 and 690 reply characters respectively](media/benchmark-browser-dec01.svg)

The Ardia route was the local optional proxy integration. These measurements include each route’s own receipt and action overhead. The CSV contains numeric results without the local paths or raw accessibility trees.

[Download the matched benchmark data](media/benchmark-dec01.csv)

For one longer pilot per route, the installed Chrome bridge and Ardia each verified 16 ordered form submissions and four checkpoints, including tab cleanup. Chrome took 55.17 s and returned 2,905 bytes of reply text. Ardia took 3.15 s and returned 850 bytes. This is a preliminary pair measured through the local tools, with model generation excluded. The foreground monitor observed both browser apps activate at least once during the overall test window. The activation events do not establish which process caused them.

#### Compact Ardia receipts

The installed background proxy ran 12 interleaved `browser_batch` trials against a local form in owned Ardia tabs. Each batch opened a tab, filled and submitted eight values in order, waited for the final confirmation, and closed the tab. The fixture independently recorded all eight submissions in each trial and checked that every value matched in order. Both settings used the same browser actions.

| Median over six runs | Detailed | Compact |
| --- | ---: | ---: |
| Reply text | 2,516 bytes | 628 bytes |
| Reply tokens (`o200k_base`) | 880 | 232 |
| Time in the tool | 1.06 s | 1.24 s |

Compact replies used 74% fewer reply-text tokens. They keep the final check, explicit reads, and tab receipts. Failed batches and batches without a final `wait_for` keep detailed receipts. The timing ranges overlapped, and this trial showed no speed gain. The token figures measure reply text. Total model usage requires host usage receipts.

#### Guided Ardia model usage

Six fresh Codex App Server sessions ran the same ordered eight-submission form workflow with `gpt-5.6-luna` at low reasoning effort. All six made one browser tool call and two model requests. The harness independently verified the eight submissions in each run. Both arms sent the same prompt and tool schema. The benchmark proxy set the compact flag on the fixture tool call. An initial pilot ended at tool approval before sending browser input. The scored runs approved only the exact fixture request.

| Median over three runs | Detailed | Compact |
| --- | ---: | ---: |
| Total reported model tokens | 46,638 | 45,897 |
| Input added on the second request | 1,293 | 593 |
| Time in the browser tool | 1.40 s | 1.29 s |
| Time to final reply | 11.85 s | 12.31 s |

The compact receipt reduced the added input on the second request by 700 tokens, or 54%. The total median fell by 1.6%. Total model tokens include cached input and all output. Five first requests started with 22,473 input tokens. One compact run started with an additional 4,010 host-injected input tokens. Its second-request increase was still 597 tokens. These samples do not establish an end-to-end speed improvement.

Three additional compact runs used the Codex App Server `thread/start.baseInstructions` override to test a shorter instruction bundle in isolated benchmark threads. Every run used one tool call and two model requests, verified all eight submissions, and started with 18,969 input tokens. Total usage was 39,029 tokens at the median, 16% below the default detailed route. Median time to reply was 14.86 s. The override was tested separately and did not change normal Codex settings.

![Median total model tokens: detailed 46,638, compact 45,897, compact with shorter base instructions 39,029.](media/benchmark-ardia-guided-dec01.svg)

[Download the model usage and timing for all nine verified trials](media/benchmark-ardia-guided-dec01.csv)

#### Saved Ardia replays

The local Ardia replay command reads saved `browser_batch` arguments, executes them in its own background session, and returns a receipt without starting a model. Three interleaved runs per condition replayed two independent eight-submission jobs against the same local fixture, serially and concurrently.

| Median over three runs | Serial | Concurrent |
| --- | ---: | ---: |
| Time to finish both jobs, including tab cleanup | 3.26 s | 1.83 s |
| Model tokens during replay | 0 | 0 |

Concurrent replay finished 1.78× as fast in this workload. The server independently checked every submission in order and recorded overlapping submissions from the two jobs in each concurrent run. All 12 jobs passed with zero foreground changes. A separate unmet check returned a failure with detailed receipts. The 13 fixture tabs were closed, including the tab from the failed job. This comparison measures two execution modes of the same installed Ardia adapter. Creating or adapting the recipe is outside replay.

A separate interruption test sent SIGTERM after the first submission while the batch was waiting. The command returned an interrupted receipt and exit status 143 in 0.53 s. The owned tab closed, and the fixture recorded only the first submission.

#### A 120-step Ardia replay

Three interleaved runs per condition used the same saved local workflow with 56 ordered form submissions and seven checks. The baseline ran seven browser batches in one Ardia session. The extended replay sent one batch on standard input. Both paths ran without model inference.

| Median over three runs | Seven calls | One extended call |
| --- | ---: | ---: |
| Time including session cleanup | 10.66 s | 9.70 s |
| Reply text | 2,306 bytes | 1,225 bytes |
| Independently verified submissions per run | 56 | 56 |

Reply text fell by 47%. The timing ranges overlapped. All six replays passed in order. A failure at step 58 stopped after 27 submissions and retained the failed check in its receipt. A malformed step 120 refused the entire replay before input. All seven owned fixture tabs were closed. Five foreground changes occurred during the comparison, and that run did not attribute them to individual apps.

The installed adapter passed a separate full replay, the same step-58 failure, and the same malformed-plan check with zero foreground changes. The single installed success took 5.40 s and is outside the paired timing comparison.

The installed replay now emits a machine-readable status alongside the text receipt. A live 120-step replay reported 120 completed steps and all seven checkpoints. The independent fixture confirmed all 56 submissions. The failed version reported 57 completed steps, two passed checks, failed step 58, and 62 later steps unstarted. The fixture recorded exactly 27 submissions. A malformed last step reported `not_sent` with zero submissions. The two opened tabs were closed, and the progress test recorded zero foreground changes.

The installed background proxy also accepts a guided `browser_batch` with `extended: true`. Two live runs each verified all 56 ordered submissions and all seven checkpoints in one tool call. They took 11.54 s and 60.65 s. The foreground monitor observed zero changes in the first run and six unattributed changes in the second. The timing variance leaves the speed effect unproven. In both runs a separate cancellation stopped after the first submission, returned an interrupted receipt in about 0.5 s, and preserved the regular session's tab. Disconnecting the proxy during another isolated replay closed its tab and left later submissions unsent. These are local tool measurements. Total model usage was outside this test.

In a guided comparison on 28 submissions and four checks, the split route sent four Ardia calls inside one Code Mode invocation. The extended route sent one Ardia call inside one Code Mode invocation. Both generated their repeated steps locally and used two model requests. The completed trials with the same initial input count used 45,767 model tokens for split and 45,813 for extended. Times to reply were 36.32 s and 19.08 s. A second verified extended run took 33.83 s and used 53,799 tokens after the host added 4,010 tokens to the first request. The fourth trial was stopped when the user requested a wrap-up. These samples confirm the lower local call count. They provide no repeatable total-token or speed advantage for batching alone.

#### T3 preview browser comparison

The Codex in-app browser returned `Browser is not available: iab`, and the native browser inventory was empty in this session. The comparison below uses the T3 preview browser as a separate desktop route.

Three interleaved runs per route started from the same local form. Each opened a background tab, filled and submitted eight values in order, checked the final confirmation, and closed the tab. The fixture server independently verified all eight value and sequence pairs in each run.

| Median over three runs | T3 preview | GODSPEED saved Ardia replay |
| --- | ---: | ---: |
| Time including tab cleanup | 15.17 s | 2.06 s |
| Local tool calls per run | 20 | 1 |
| Independently verified runs | 3/3 | 3/3 |

GODSPEED completed this scripted path 7.36× as fast. T3 preview used one locator snapshot, individual fill and click calls, and a final wait. GODSPEED submitted the saved recipe as one local browser batch. Timing includes tool transport and excludes model generation in both arms. Four foreground changes were observed across the comparison and were not attributed to individual apps. The comparison measures these two routes on one fixture.

#### One model request, then local execution

An isolated prototype asked the same model for a schema-constrained plan once. A local process validated the plan against the owned fixture, expanded the actions, invoked the installed GODSPEED runner, and graded the outcome. It returned the receipt directly. The token figures include the planning request and its output.

| Workflow | Reference guided route | One-request prototype | Token change |
| --- | ---: | ---: | ---: |
| Two parallel native Mac jobs | 46,288 | 22,474 | 51.4% fewer |
| Ardia eight-submission form | 45,897 | 22,248 | 51.5% fewer |

The Ardia result is the median of three verified runs with the same eight ordered submissions. Median elapsed time was 8.80 s versus 12.31 s in the earlier guided compact runs. The Native Mac result is one scored run that verified all 216 actions and 18 checkpoints with zero foreground changes. It took 29.98 s versus a 24.72 s guided median and a 42.90 s native Codex median. Two further Mac runs reached a foreground-change assertion after execution. Another reached GODSPEED's user-activity guard, which stopped one job before its next click while the other completed. The Mac timing is preliminary. Browser activations occurred during the broader test window and cannot be attributed to the tool from these events.

For the stopped Mac job, the local recovery program inspected the saved checkpoint without sending input or consuming the token. It filled all 54 requested values from the original plan, then resumed at the first unsent step. The fixture independently confirmed the exact remaining 46 selections, with zero foreground changes and zero additional model requests. The resume took 41.45 s and is outside the uninterrupted timing comparison.

The guided references are earlier runs on the same fixtures, with a different prompt and the same model. The isolated prototype is a benchmark path and leaves normal Codex settings in place.

For an existing plan, `python3 scripts/godspeed-run-plan.py plan.json` provides a shared local entry point. Wrap the existing native batch or parallel group arguments under `native`, or the existing browser batch arguments under `ardia`. The command disables model helpers and returns JSON. It exits successfully only if the native driver verified every required completion check or Ardia passed the final `wait_for` and acknowledged tab cleanup.

A live smoke test verified an independent Mac job, two parallel Mac jobs, and an Ardia form submission against the installed drivers. The native fixtures confirmed the requested field changes with zero foreground changes. The form server received the expected value, and the Ardia tab closed. A native check with weak evidence returned an unconfirmed receipt. For a required new field value, use `"since_start": "changed"` with `field` and `equals`. These checks did not measure comparative speed.

## Release checks

These runs measure the UTF-8 text passed back to the agent. Input token counts depend on the host model and how it serializes tool results.

| Synthetic window | Earlier reply | Current reply | Text reduction |
| --- | ---: | ---: | ---: |
| One changed control in a small window | 184 B | 71 B | 61% |
| 80 controls after a verified batch, full versus compact | 1,959 B | 105 B | 95% |

Run `swift test --filter CompactVerifiedReplyTests` to reproduce the reply checks. The first case selects the smaller of the state and its diff. The second uses `compact: true` and an explicit passing check. A later read still returns information the client has yet to see.

A local MCP handshake with all 19 tools advertised sent 673 bytes of startup instructions, down from 1,001. The serialized `tools/list` response fell from 24,054 to 22,575 bytes. Tool names and supported actions stayed available in both runs.

### Native fixture: compact versus separate reads

Three sets per mode on Godspeed 1.1.10. A disposable AppKit window checked each task outcome independently. Reply sizes are UTF-8 text bytes, and timing excludes fixture setup and grading.

| Measure | Separate read + batch | Read inside compact batch |
| --- | ---: | ---: |
| Independently verified tasks | 11/12 | 12/12 |
| MCP calls per four-task set | 8 | 4 |
| Reply text per set | 5,757 B | 2,033 B |
| Median driver time | 2.77 s | 4.38 s |

```text
Reply text per set, relative to the separate-read mode
Separate read       ████████████████████  5,757 B
Compact batch       ███████               2,033 B
```

Moving the read into the batch halved calls and cut response text by 65% in this fixture. The compact batch took longer at the median. [Fixture, commands and failure details](four-task-benchmark.md)

### Structured receipts and token accounting

Explicitly compact, verified batches can summarize per-step metadata. In an offline 40-step serialization test, the receipt metadata fell from 3,923 bytes to 128 bytes. Failed, incomplete, and uncertain steps retain detailed receipts. Byte counts describe the response payload. For actual model input, use the host's token usage receipts and separate total input, cache reads, cache writes, output, and reasoning where reported. Missing fields stay unreported.

The matched benchmark report derives `total_model_tokens` from reported model input plus output for each trial, then compares the paired totals. Cached input and reasoning are reported separately without adding them again. If either input or output is missing, the total is unknown. Local tool-call counts remain a separate operational metric.

The app agent used to check for idle exit every five seconds. It now arms a single deadline after the last client disconnects. `swift test --filter LifecycleTests` covers deadline changes as clients connect and disconnect. Whole-machine CPU, GPU and power measurements are pending.

### Local accessibility interpretation

The [25 November macOS run at `55d2a49`](https://github.com/fortun8te/GODSPEED-Computer-Use/actions/runs/45689843363) passed the native accessibility fixture below. The complete job later failed a separate Python process-cleanup test; this table records the completed native measurement, not a passing status for that whole job.

| 200-account synthetic control tree | Before | After |
| --- | ---: | ---: |
| Rendered UTF-8 bytes | 34,821 | 29,553 |
| Required facts retained | 802/802 | 802/802 |
| Lost required facts | 0 | 0 |
| Host model tokens | Unmeasured | Unmeasured |

Local interpretation removed 200 duplicate label leaves while retaining 600 controls, 200 named groups, the window and status. That reduced the rendered text by **15.13%** in this fixture. It does not measure model tokens, reasoning effort, live app latency or long-task completion. Reproduce with `swift test --filter AXLocalInterpretationTests`; the test emits `AX_LOCAL_OBSERVATION_METRICS` with the byte counts and required-fact coverage. Separate regressions check bounded AX child reads, repeated-label context and ambiguous state changes.

### Desktop cursor checks

GitHub CI covers client names, cursor geometry and idle deadlines. Run the animation and window-follow checks on an unlocked Mac with Reduce Motion off. Enable Accessibility for the local test host to exercise the real button click. A second connected display lets the window-follow test cover both displays.

```sh
OPEN_COMPUTER_USE_CURSOR_NAMESPACE=godspeed-test swift test \
  --filter 'CursorHideTimerTests|CursorWindowFollowTests'
```

The 1.1.10 desktop run passed both the two-display follow check and the live click on a moved window. Those checks verify the cursor's behavior and placement.

In a separate 1.1.11 desktop fixture, 80 visual move requests from two clients produced two deliveries, one per client, down from 80. Both cursors landed at the latest target. Five cold runs measured median queue drain at 146 ms, versus 137 ms before. The range narrowed from 115–486 ms to 127–156 ms. This measures delivery of visual feedback. Input actions and display frame rate use separate measurements.

### Active window rim

A separate close test captured the rim's own WindowServer ID, closed its target while the target process stayed running, and watched that rim ID for two seconds. The previous installed build retained the rim for 383 ms. An exact-window notification alone still produced 310–417 ms on this fixture. With faster confirmation of a missing window, three candidate runs measured 133, 69 and 67 ms. Installed rechecks measured 101 ms and 67 ms, the latter on the final signed build. No rim reappeared and no foreground changes were observed in these runs. Run `/usr/bin/python3 scripts/tests/godspeed-glow-close-live.py` on macOS to repeat it.

The candidate passed three 43-step runs and the final installation passed a fourth run involving delayed controls, tab changes, a moved window, a lost click reply and an app relaunch. The fixture recorded zero duplicate actions and zero wrong targets. Earlier runs had exposed a read-only wait refusing resized windows and a click returning an uncertain timeout. The update retains process/window binding for waits and gives a dispatched accessibility action its own bounded acknowledgement time.

Local OCR was also checked on a custom-drawn AppKit card. It located the unique requested text inside the independently recorded rectangle, declined a duplicate, and located the duplicate within the requested crop. Run `/usr/bin/python3 scripts/tests/godspeed-visual-card-live.py` to reproduce this read-only test.

The 1.1.22 update moves an already visible rim as soon as the target frame changes. A stable rim uses the existing periodic visibility and stack check. In a regression test, nine action notifications between watcher ticks caused one visibility lookup with the update, down from nine. The test also covers hiding and restoring the same rim through the watcher.

The signed build ran a 108-action batch against a fixture that alternated between 550-point and 554-point widths. A WindowServer observer recorded 245 consecutive samples with the same rim window and no gaps. The rim followed both widths at 606 and 610 points and retired after the work finished. The independent action order and all nine checkpoints passed with zero activations and zero foreground changes.

| Three interleaved runs per build | Before | Updated |
| --- | ---: | ---: |
| Median time for 108 actions and nine checkpoints | 9.57 s | 9.75 s |
| Independently verified runs | 3/3 | 3/3 |

These six runs all recorded zero foreground changes. A seven-second native stack sample observed WindowServer calls under per-action rim updates in the prior build and under the periodic watcher in the updated build. The update improves frame tracking and reduces action-triggered probes. The timing trials showed a 2% increase in median batch time. After installation, the signed build passed another 108-action check with all nine checkpoints and zero foreground changes.

The deterministic handoff fixture fills two known empty fields in two actions and uses zero chooser requests. The separate ambiguous two-action fixture uses two chooser requests. `swift test --filter HandoffToolTests` verifies target binding, readback and escalation.

The configured local scorer selected the intended field on a separate two-option synthetic input. The first request took 2.48 seconds with the model unloaded. A repeat took 86 ms. Use matched held-out inputs before changing the model or its confidence threshold.

### Payload and cache accounting

| Offline comparison | Earlier | Current |
| --- | ---: | ---: |
| Structured metadata for a verified 40-step receipt | 3,923 B | 128 B |
| Tool catalog with the same tools and shorter shared descriptions | 30,364 B | 29,927 B |

Reproduce these byte counts with `GODSPEED_MEASURE_PAYLOADS=1 swift test --filter 'CompactVerifiedReplyTests|testLeanToolListingShortens'`. The receipt comparison uses explicit `compact: true`. Failed, incomplete, or uncertain steps still provide their individual receipts, and local logs retain the full details.

Use host usage receipts for input, cache reads, cache writes, output, and reasoning. Fresh input equals total input minus cache reads when both are reported. Reasoning is part of output. Missing counts remain unreported. Compare payload bytes separately because hosts may handle structured metadata differently.

### Queue delays, local routes, and incomplete work

Use a distinct `OPEN_COMPUTER_USE_RUN_ID` for each workload. After the run, summarize its metadata with the driver build recorded in the receipts:

```sh
python3 scripts/godspeed-trace-summary.py --run-id local-pass --driver-build BUILD_ID
```

The report counts top-level tool calls. A call can contain several batch actions or handoffs, so calls, helper requests, and independently checked tasks have different denominators.

| Report field | Population and meaning |
| --- | --- |
| `calls`, `tool_errors`, `error_flag_samples` | All matching tool calls; the error sample count shows how many explicitly report an error flag. A non-error reply does not establish task completion. |
| `delivery_states`, `delivery_state_samples` | Delivery evidence for calls. The sample count covers the four recognized states. Newly reported labels remain visible in the distribution. Acknowledged input is distinct from verified delivery. |
| `duration_samples`, `p50_duration_ms`, `p95_duration_ms` | Calls with valid execution durations, including execution failures. Admission timeouts have no execution and are excluded. |
| `admission_samples`, `p50_admission_ms`, `p95_admission_ms` | Calls with recorded admission time, including admission timeouts. |
| `queue_inclusive_samples`, `p50_queue_inclusive_ms`, `p95_queue_inclusive_ms` | Admission plus execution from each call with both samples; an admission timeout contributes admission alone. Missing admission is not assumed to be zero. These timings exclude client transport and later reply handling. |
| `helper_activity` | Recorded requests for `decide`, `choose`, `locate`, and the three `gsd1` roles. Image requests overlap those routes and are not added again. The per-call denominator is `telemetry_calls`; `calls_without_telemetry` remains separate. |
| `local_routing` | Handoff rule versus model actions, using only records containing both counters. The rule fraction divides rule actions by rule plus model actions. Visual search separately reports fast OCR, accurate OCR, vision proposals, and ambiguous text matches. |
| `done_checks`, `done_check_samples`, `batch_not_run_total` | Explicit batch checks and unexecuted steps. Weak evidence, skipped checks, unmet checks, and cancelled batches remain visible alongside verified checks. `batch_not_run_samples` identifies how many calls report the unexecuted-step count. |

Percentiles use nearest rank over their stated sample population. Queue-inclusive percentiles are calculated from paired samples, not by adding two independently calculated percentiles. Step-level delivery and failure distributions remain separate from top-level calls. Receipt labels are retained when a newer driver introduces a code, rather than omitted by an outdated list.

Older logs may omit telemetry even when a call made no helper request. That absence does not establish zero helper use. A report with no telemetry returns `null` for requests per telemetry-bearing call. `telemetry_totals` retains helper wall time, inference time, busy responses, and other recorded counters. Route labels do not identify whether a service ran locally or remotely; these traces also do not measure the host model's reasoning, token use, whole-machine CPU, or power. OCR targets are proposals, not verified completed actions.

The native regression workload has a separate completion measure:

```sh
python3 scripts/godspeed-regression-bench.py --repeat 20 --output regression.json
```

`fixture_pass_rate` measures the expected fixture effects. `completed_pass_rate` additionally requires that the whole workload finish without an error, including its final observation. Both divide by all reported runs. A run that produces the expected effects but loses its final observation can pass the fixture check and still fail completion. `aborted_runs` reports that distinction, and p95 wall time includes completed and aborted runs. These scripted fixture checks can expose regressions; a claim that Godspeed outperforms another driver still requires the matched task schedule below.

## Earlier runs

These recorded runs used GPT-6 Luna at low reasoning. A task checker scored the final result.

| Setup | Passed | Attempts |
| --- | ---: | ---: |
| Codex native | 2 | 10 |
| Godspeed | 1 | 16 |
| Godspeed with local helpers | 150 | 256 |

The sets included different tasks and repeated attempts. Three Godspeed-only runs also recorded native computer-use calls. Use these numbers as history. A matched comparison is needed to estimate the effect of the helpers or compare tools.

An isolated Chrome trial on November 18 verified three outcomes in 21 Godspeed calls and 109 seconds. Six calls returned errors that required a correction or a readback. It identified partial typing, ambiguous action delivery, and tab-close verification as targets for the next pass. The two attempted native comparison sessions both timed out during startup, so the trial produced no matched ranking.

## A fair comparison

Use the same model, prompt, app state, and checks. Alternate runs and report task success, wall time, tool calls, and input and output tokens. Keep standalone, parallel, and helper-assisted runs identifiable. [Verification plan](exec-plans/active/20261118-godspeed-workflow-reliability.md)

## Public macOS comparison

These results come from the [Scale CUA Driver Benchmark catalog](https://huggingface.co/spaces/earakely-scale/CuaDriverBench-AgentEnv/resolve/main/data/catalog.json). The rows below use the same macOS schedule and Claude Sonnet 5.5 model. The 40 background trials include simulated user activity. Driver names identify the tool in this evaluation, so the Codex Computer Use row refers to its driver under these conditions.

| Tool | Foreground | Background | Total |
| --- | ---: | ---: | ---: |
| Aside | 50/50 | 37/40 | 87/90 |
| CUA Driver | 43/50 | 23/40 | 66/90 |
| Codex Computer Use | 26/50 | 11/40 | 37/90 |
| Godspeed | — | — | No matched result |

```text
Background passes on the public macOS schedule (one full block = two passes)
Aside                ██████████████████▌  37 / 40
CUA Driver           ███████████▌         23 / 40
Codex Computer Use   █████▌               11 / 40
Godspeed                                 unmeasured
```

The public catalog also reports other model configurations. Keep each configuration separate when comparing tools. Godspeed’s four-task AppKit measurements above use a different fixture and measure driver output and timing. An equivalent Godspeed Scale score requires the full trial schedule and the same model, task states, GUI-only rules, and background disturbance checks.

Use `python3 scripts/godspeed-benchmark-compare.py --suite scale-bench-v2 baseline.jsonl candidate.jsonl` to compare normalized trial receipts offline. The script checks matching configurations and all 90 trial slots before scoring. It does not execute the benchmark. The separate `aside-internal` profile requires a predeclared schedule.

## Isolation options checked on 21 Nov 2026

Godspeed's hidden virtual display can separate target windows for a focused same-session smoke test. It does not isolate the login, files, Keychain, or other apps, so it is not a substitute for the Scale background-disturbance benchmark. The opt-in live check is [AgentDisplayLiveTests.swift](../packages/OpenComputerUseKit/Tests/OpenComputerUseKitTests/AgentDisplayLiveTests.swift); it must run in a dedicated or idle session because it creates and removes a system display.

The repeatable full-suite option is a macOS guest under Apple's Virtualization framework. CUA's Lume runner uses a 150 GB sparse disk; its simpler setup guide asks for at least 50 GB free plus restore-image space ([runner](https://github.com/trycua/cua/blob/main/libs/cua-driver/tests/runners/macos-lume/README.md), [VM setup](https://github.com/trycua/cua/blob/main/docs/content/docs/how-to-guides/driver/run-in-macos-lume-vm.mdx)). This Mac had 22 GiB free and no `lume` binary, so no VM or live desktop benchmark was started.
