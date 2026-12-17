# Choosing how much computer use to run

**Start with a bounded intent and an observable finish.** Use the application API when it can answer the request. Next try a checked workflow, a named accessibility control or a DOM reference. Use the small local scorer when several legitimate choices remain. Request OCR or a window crop when the structure leaves something out. A live visual policy is useful for motion or a canvas without controls. It adds significant cost to a static settings panel.

## What runs locally

1. The caller supplies the task, authorizes the operation and sets the completion check. The caller can still incur model costs. A saved workflow never grants permission.
2. The proxy serializes dependent requests. After two identical failures marked `not_sent`, a third copy on the same connection stops before dispatch. The guard keeps up to 32 keyed fingerprints for 30 seconds. A successful query or state read clears the streak. It never interprets uncertain delivery as permission to retry. The native handoff still checks stalls, cycle returns, cancellation, action risk and current window.
3. For eligible MLX ranking the helper retains up to 32 score distributions in RAM for eight seconds. Only an identical request can hit. The fingerprint includes goal, options and order, history, completion check and supplied screen evidence. The client can send a clipped view, so a hit does not establish that the real screen is unchanged. No screenshots, input events, executable plans or successful outcomes are cached by this mechanism. Numeric grounding, images and stock rankings bypass it. Revalidation and readback remain mandatory.
4. To test a future GS1-compatible service, run `python3 -IB integrations/local/provider_eval.py --port 8000 --model GS1` with that service on loopback. The evaluator sends built-in synthetic cases only. It rejects redirects, oversized replies, wrong identities, missing options and invalid distributions. It cannot change the active checkpoint. The HTTP contract was tested with a stub. GS1 CUDA inference was not measured on this Mac.
5. The on-demand checker compares the 20 approved repositories and runs offline contract tests. A changed HEAD produces a comparison link and paths for review. It does not import untrusted code, change weights, update pins or install software. Review the diff, run [the same benchmark](../integrations/local/README.md), then stage and test a separate helper before changing the live route.

## Saving and learning workflows

Run `python3 scripts/godspeed-flow.py` from the repository or install it with `install -m 700 scripts/godspeed-flow.py "$HOME/bin/godspeed-flow"` if that directory is on PATH. The tool is a local compiler. It emits JSON arguments for the existing batch tool and has no access to the desktop. Use `list` for available templates and `candidates` for repeat counts from the daily evidence index. A candidate needs two verified runs of identical named clicks and checks in one session, no recorded failure and a pinned window. The signature is scoped to the recording session. No content is added to the index. The index never silently converts a trace into executable code.

```sh
godspeed-flow list
echo '{"summary":"Example destination heading"}' | godspeed-flow inspect planner/plan-tomorrow-show
echo '{"summary":"Example destination heading"}' | godspeed-flow prepare planner/plan-tomorrow-show
```

The example only prepares navigation. It does not create or accept a calendar proposal. For a new template, pipe a JSON object with `app`, `pin_window:true`, fixed click labels and text-only `done_when` to `godspeed-flow save group/name`. Check placeholders such as `{{summary}}` must occupy an entire check value. No dynamic action labels or raw coordinates. Existing names cannot be overwritten. Pass inspection output to batch and verify the result before using prepared output for authorized work. The native policy is the final authority.

For the native recipe store use `remember:true` on a checked run as described in [saved recipes](GODSPEED.md#saved-recipes). Pipe the exact app and goal to `godspeed-flow lookup` to produce a compact candidate when one verified, versioned, parameter-free champion has a window and no failures. The live server must still confirm the window, labels and checks. A null result means provide fresh steps.

## What the public designs actually do

| Source | Finding and decision |
|---|---|
| [Doppio](https://github.com/bigai-nlco/Doppio/blob/7cf7eaf52c90ff189e0350972435280342584a7c/doppio/providers/gateway.py) and [GS1](https://github.com/bigai-nlco/GS1/blob/5fd603679c45762ac5f80de4a2c5a8809b0f4e37/docs/api.md) | Decision and reasoning calls have different jobs. A fast choice can abstain. A provisional transcript can inform preparation but must never by itself authorize an action. |
| [MiniSkydive](https://github.com/MiG-NJU/MiniSkydive/blob/24587d43faf23d546231d3b5f1cf4940358043d8/src/skydive_agent/agent/runtime.py) | Local speech is compatible with a separate hosted vision endpoint. Its response-time headline does not establish a local Mac result. Avoid paying for a second reflection on every successful deterministic check. |
| [OpenSky](https://github.com/saadkamal/opensky) and [LocalDive](https://github.com/EschatiaLabs/localdive) | Separate reusable workflows, low-cost local execution and live sessions. Stop after repeated non-progress and keep receipts. |
| [Altitude](https://github.com/carbongotfound/altitude) and [Opendive](https://github.com/BOT-HARI-01/opendive) | A screenshot per turn and a stream of changed frames have different bandwidth and privacy costs. Use the narrowest sufficient observation. |
| [Freefall](https://github.com/walidboulanouar/freefall) and [OpenSkydive](https://github.com/nafisfaysal/OpenSkydive) | Prefer cheap exact actions and validated fallbacks. Keep speech capture independent of the planner. |
| [ThinkFlow](https://github.com/ThinkFlowLab/openSkydive/blob/3b2cbedfe8c5ed4efab6547db44736397b711853/bridge/openskydive_bridge/area_stream.py) | Single-window streaming can lower stale-frame delay. For future live work, bind a stream to one target, reject outdated frames and discard intermediate frames while busy. |
| [Qwen Live Harness](https://github.com/QwenLM/Qwen-Live-Harness) and [MOSS-VL Realtime](https://huggingface.co/OpenMOSS-Team/MOSS-VL-Realtime) | A duplex media agent and a streaming visual model solve different problems. Neither is required to choose a named button. No always-on audio, display capture or remote streaming was enabled. |
| [Voltron 1.4](https://huggingface.co/Akahsizrr/voltron-1.4-mini) | Its published n-gram path targets token generation through a separate execution stack. No comparable action-ranking evidence justified introducing it into the Mac scorer. |
| [Dexter-1](https://steelmanlabs.com/blog/dexter-1-08b) | Treat it as a bounded gesture specialist. Its stream of predicted cursor states needs a separate simulator and a target-specific verifier. Never connect that stream directly to the primary desktop. |

## How to read the measurements

On the installed helper, eight distinct warmed-model requests had a median HTTP time of 171.7 ms. Their eight immediate duplicates had identical scores and a median of 1.2 ms. This is a best-case reuse measurement on a small synthetic sample. The cache hit rate in ordinary use and the impact on paid tokens remain unknown. The installed service again matched 58 of 60 regression decisions and all 16 follow-up examples. Two valid tasks were declined. These examples are regression checks, not a held-out task benchmark.

The [Dexter replay](../integrations/dexter/replay.py) checks the released MLX weights against three published synthetic recordings. It then advances the simulated cursor history four samples per model call on the same static image, stopping at the first suggested click or after ten calls. It does not execute gestures, change application state, test moving targets or measure interactive conversation. The two-pixel tolerance compares predictions to the published output, not accuracy against a user’s intended click.

### Dexter result on Apple silicon

The released [0.8B checkpoint](https://huggingface.co/SteelmanLabs/Dexter-1-0.8B/tree/145b45ae6225c1623f0da38c93705b7cb0a6a4c6) passed all three parity cases. The maximum difference along either axis was 1.928 pixels. On two simulated runs the first click fell inside each target. These are repeated commands on the same recorded screen. The first call can include compilation.

| Target | Predicted first click | Calls | First run | Repeat |
|---|---|---:|---:|---:|
| Submit | 911, 624 | 4 | 2.73 s | 5.56 s |
| Cancel | 372, 624 | 3 | 2.57 s | 2.10 s |
| File menu | 23, 13 | 3 | 3.18 s | 2.55 s |

These times sum model calls and simulation work, excluding checkpoint startup. The simulator advances a virtual clock at the model's nominal rate. It does not inject wall-clock inference delay into the history, so live performance could be worse. The script loads the server's model runner directly. It never binds a port or connects a pointer client.

## Ending the turn on a verified receipt

A `batch`, `handoff` or `browser_batch` result can carry `_meta["godspeed/receipt"]`, so a host does not need a second model call just to restate the outcome. The driver that writes it must be installed; a result without it is handled by the model as before.

| Field | Meaning |
|---|---|
| `v` | Format version, 1 |
| `tool` | `batch`, `handoff` or `browser_batch` |
| `status` | `verified`, `already_satisfied`, `unverified`, `stopped` or `failed` |
| `terminal` | True when nothing is left to do |
| `delivered` | Whether input reached the app |
| `steps` | `total`, `completed` and `verified` counts |
| `check` | `verified`, `weak_evidence`, `not_requested` or `unmet` |
| `next` | `none`, `inspect`, `resume`, `fix_then_continue` or `decide` |
| `summary` | A short fixed sentence without your text |

`scripts/godspeed-receipt.py check` reads one result on stdin and reports whether it is terminal. It exits 2 if the receipt is missing or inconsistent. A terminal receipt requires a verified check, consistent delivery and error flags, and a complete step count. The hook accepts the exact tool name or its `mcp__godspeed__` form and checks that the receipt belongs to it. Saved flows also require the submitted plan length to match.

`scripts/godspeed-receipt.py hook` is for hosts that run a hook after each tool call. Set `GODSPEED_END_TURN_ON_VERIFIED=1` to turn it on. It then asks the host to stop, using the summary as the reason, only for a terminal receipt. In every other case it prints `{}`, and it never fails the tool call.

`godspeed-flow run group/name` replays a saved template with no model call. It takes the check slots on stdin, needs `GODSPEED_FLOW_RUN=1`, and always uses strict background and compact mode. It exits 0 only for a terminal receipt. `GODSPEED_BIN` points it at another driver binary. If you install the script elsewhere, put `godspeed-receipt.py` next to it.

```sh
echo '{"summary":"Example destination heading"}' | GODSPEED_FLOW_RUN=1 godspeed-flow run planner/plan-tomorrow-show
```

Limits:

- The host must support ending a turn from a post-tool hook. Without that, the hook changes nothing.
- Anything unverified, stopped or failed always goes back to the model. A run that times out may still have delivered input, so look before running it again.
- A saved plan grants no new permission to send, buy or delete.


## Checked Calculator expressions

In background-only mode, a compact batch of plain arithmetic keys such as `123+456=` with one numeric `done_when.text` can bind to the observed Calculator window once. Each key is still authorized and checked against the live target. The batch omits optional intermediate effect reads. Explicit effect settings, shortcuts, recipes and continuations keep their existing routes. A numeric Calculator result must match the unique display. A keypad button or previous expression cannot verify it. Check the structured delivery and completion fields separately from `isError`.

When benchmarking, compare the same expressions, launch state and connection. Report verified counts separately from errors and weak evidence. The driver records `calculator_pinned_keys` on this route. Step durations exclude surrounding reads. Stage times cover the measured portions of settlement and verification and do not account for every millisecond of driver time.
