# Local workflow evidence for fixture design

Run this from the Godspeed checkout to see how much usable evidence the existing index contains. The command opens the SQLite index read-only and prints aggregate counts.

```sh
python3 -IB scripts/observation_learning_export.py
```

To keep a local JSONL file for review, choose a new filename in an existing local directory. The exporter creates a `0600` file and refuses to replace an existing file.

```sh
python3 -IB scripts/observation_learning_export.py --output ~/.godspeed/dataset/workflow-review-v1.jsonl
```

Use `--index` to select an existing index snapshot. The export only reads the content-free index. It does not open the observation logs, trigger capture, contact services, or run models. See [local observation capture](observation-capture.md) for the index build and source freshness. An index marked `partial` has missing sources or skipped rows. Counts describe the chosen snapshot.

Each example groups matching route, tool, disposition, evidence and routing counters. `support` counts matching proxy receipts. Several receipts can describe retries or equivalent tasks. One opaque file reference and line number identify a representative receipt. The reference is `observation_index.digest("workflow-review-v1", file_id)` using the index's hashed file ID. Route, tool and disposition use fixed vocabularies. The export contains no window content, app names, target names, user input, URLs, image data, goals or model scores.

| Outcome | Evidence required |
| --- | --- |
| `verified` | The native batch or handoff includes a validated receipt with an independent completion check and verified delivery. |
| `already_satisfied` | The native handoff checked the goal before dispatch and confirmed it already held. |
| `abstained` | A categorized native handoff stopped with confirmed `not_sent` delivery, such as a guard refusal, stale observation or escalation to the host. |
| `error` | The proxy reported an error and confirmed `not_sent` delivery. |
| `reconcile` | Delivery was explicitly unknown, or an error receipt records acknowledged delivery. Read back the state before deciding what to do next. |

Unverified acknowledgements, contradictory evidence and calls with unspecified delivery are excluded. Sky observations and driver rows can overlap with proxy receipts and do not supply labels here. The index omits browser completion checks, so it cannot produce verified browser examples. Native handoff routing counters distinguish rule actions, model actions, chooser calls and verified recipe use. Values are `none`, `once` or `multiple`. A null profile means that a full set of counters was unavailable or did not apply. A chooser call records participation and can include a failed inference. Recorded counts alone cannot attribute a workflow result to the chooser.

Use the grouped outcomes to select cases worth recreating in controlled local fixtures. Supply independent before and after checks and keep related workflow families together when splitting training and evaluation. The exported receipts have no model inputs, replayable targets or reviewed training labels. The established [fixture workflow](../scripts/flywheel/README.md) supplies those independently.

## Chooser review

The counts-only command reports chooser reviews separately when the index contains the additive `chooser_reviews` table. An older index reports this section as null. Use the existing index rebuild command to add the table. To write only chooser review examples, use a separate output file.

```sh
python3 -IB scripts/observation_learning_export.py --chooser-output ~/.godspeed/dataset/chooser-review-v1.jsonl
```

The index links the chooser response, dispatched step and outcome in log order using a hash of the run, episode and decision IDs. Verified examples require one chooser response with complete scores and a unique top action, one successful step, and one outcome reporting the same chosen option and delivery as the step. The action must have been acknowledged or verified and the driver must record `goal_verified` after readback. The step writer records delivery before that goal readback, so acknowledged delivery is eligible here only in conjunction with the later explicit readback. Duplicate choices, including visual tie-break calls that share an ID, are excluded because the logs may not establish which response the driver used.

Abstentions, helper errors, unchanged or merely changed views, and uncertain delivery remain weaker review evidence. The index retains outcome categories, a closed tool category and hashed provenance. It discards option IDs, scores, model names, inputs and readback text. Use these examples for fixture selection and review of the current routing policy.
