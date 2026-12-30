# Local observation capture

The optional recorder in `scripts/godspeed_observation_capture.py` defaults to metadata only. Installing the Mac app does not configure capture. The launcher must load the module and existing clients must reconnect to pick up changes. A compatible proxy honors `GODSPEED_OBSERVATIONS=0` to turn recording off. Explicitly setting `GODSPEED_CAPTURE_METADATA_ONLY=0` permits filtered window text and click labels. Only use text capture for authorized apps and data.

Records go to `~/.godspeed/observations/<session>.jsonl` in a 0700 directory with 0600 files. The recorder keeps action type, time, requested step types, check presence, delivery and role counts. It links state reads to actions with session-specific fingerprints and bounds each in-memory map to 128 apps. A changed view alone never establishes completion. Requested steps can be incomplete. Unknown results stay unreviewed.

The optional Sky wrapper uses a separate metadata-only format in `observations/codex`. It keeps up to 32 app fingerprints and 512 roles per app, drops role associations after an intervening call and ignores late reads for target attribution. Each wrapper stops writing at 20 MiB. A returned Sky call cannot prove task completion.

A person can let the Sky wrapper save more by putting `{"controls": true}` in `~/.godspeed/recording.json`. It then also keeps the app name, shortcuts and named keys, the names of clicked buttons, checkboxes, tabs, sliders and menu items, and the length of typed text and of each read. It never keeps the text itself, plain characters, field values, rows, links or window text. A name that is long or looks like content is dropped. Messaging, mail, photo, password, bank, health and iPhone apps and web browsers stay anonymous, as before. `scripts/godspeed_habits.py` turns these records into one list per app: which steps Codex uses and how often the window changed after them. Nothing learns from that list by itself.

The recorder ignores image blocks, raw argument payloads and clipboard content. It redacts editable-field subtrees, suppresses text in secure windows, and stops saving all text for the rest of that connection after typed input or clipboard use, since text can be echoed or transformed. It filters common credential formats. This is not a guarantee that all private information or secrets are identifiable: permitted visible text can include private content, and manually entered or echoed content from another connection may appear outside an editable control. Review locally before creating a dataset or sharing anything. Browser and mixed workflows contribute only metadata such as step counts, cleanup and validated check counts. The recorder excludes browser page text, field values, URLs and individual browser steps. Screenshots are not saved by this recorder, so it cannot supply vision-training images.

The recorder does not delete older records. It stops a session at 20 MiB and stops accepting new records when checked directory size reaches 2 GiB, reporting write failures on proxy stderr. The directory cap is checked on the first call and every 128 calls, so concurrent sessions can temporarily exceed it. Keep reviewed exports separate, preserve source session IDs, use separate workflow families for train and evaluation, and require independent success checks or human review. A changed screen, model decision, requested step, or tool acknowledgement is not a gold label. The older `~/.godspeed/learning` and `~/.godspeed/trajectories` stores have separate policies and retention.

Privacy caveat: Godspeed's existing `LearningLog` can separately save vision crops when its image option is enabled. Set `OPEN_COMPUTER_USE_LEARNING_LOG_IMAGES=0` in the environment of the process that owns the learning log to disable those image records. That setting does not change the environment of a separate long-lived app agent or remove existing records.

Validation: run `python3 -m unittest scripts/tests/test_godspeed_observation_capture.py -v`. Proxy integration must also be tested through a fresh connection because an existing connection will not load new Python code.


## Local evidence index

The installed launcher invokes the recorder after workflow validation. It passes the browser flag and the result of `workflow.succeeded` to `record` as keyword arguments `browser` and `validated`. Plan inspections are excluded. Mixed workflows, templates and browser jobs suspend later content collection in the session. A recorder failure is reported on stderr without changing the action result. Existing long-lived clients keep their previous Python implementation until they reconnect.

Run `python3 -IB scripts/observation_index.py` to rebuild `~/.godspeed/dataset/evidence.sqlite`. The index normalizes proxy and wrapped Sky observations, driver trajectories and learning events. It uses hashed source IDs, tool categories, durations, sequence and delivery information. Source stores overlap. Do not count those rows as distinct tasks. No application names, observations, typed values, images, URLs or labels are copied. Source files are untouched and may contain private information.

The `review_queue` view contains validated native task receipts and already-satisfied switches where the original request included a check. They require independent review before use as examples. A returned API call, browser cleanup, visual change or delivery flag alone cannot label a task. A fresh installation can have missing sources. Malformed or oversized lines are skipped, counted and left intact. Either condition marks the build partial. Check `sources.latest_mtime`, `sources.skipped` and `meta` before using it. An unsafe path, a pending SQLite sidecar, loss of a previously populated source or a failed integrity check prevents replacement. An unreadable old index can only be replaced by a valid nonempty build. Repeated navigation needs distinct sequence numbers. There is no automatic training, sharing or deletion.


## Measuring the routing policy

For native handoffs the proxy stores four bounded integer counts when the driver supplies the full set. These distinguish calls to the chooser from dispatched model recommendations, rule actions and verified recipe use. The counters exclude caller reasoning, helper cache internals, token usage and retries inside a provider. Missing measurements stay absent. Compare only similar tasks and check the number of unverified outcomes.

```sql
SELECT o.evidence, count(*) AS measured_handoffs, sum(h.chooser) AS chooser_calls,
       sum(h.model) AS model_actions, sum(h.rules) AS rule_actions, sum(h.recipe) AS recipes
FROM handoff_counts h JOIN observations o USING(file_id,line)
GROUP BY o.evidence;
```

Run `python3 -IB scripts/observation_report.py` to read the v2 index without opening raw logs. It reports per-tool median and nearest-rank p95 in milliseconds, timed and total counts, explicit errors and uncertain deliveries. It keeps proxy, Sky and driver counts separate. Learning events lack a comparable denominator. Missing timings and unobserved model counts remain null. Index rebuild time does not establish that each writer is active. Inspect `sources.latest_mtime` separately. Historical builds, fixture tests and intentional refusals may share the same index.
