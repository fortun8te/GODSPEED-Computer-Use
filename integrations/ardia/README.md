# Optional Ardia adapter

Use [local commands and smaller observations](../../docs/local-commands.md) for checked repeat reads, drawing, playback, and offline SVG export. Keep the adjacent godspeed_surface.py file with godspeed_ardia.py. The adapter checks the legacy control file or a private Ardia socket and working CLI handshake. A disabled controller stays disabled. Grouped snapshots and pen commands use a bounded, request-scoped Ardia stdio channel. A standalone screenshot requires the same owned document and no detected sensitive form or uninspected visible frame before and after capture.

The Mac proxy can import `godspeed_ardia` to run browser work in an owned Ardia background session. This module is separate from the app's built-in Chrome bridge. It requires the Ardia CLI and an open Ardia instance with local control enabled.

The module exposes `handle(arguments)` for a single action, `handle_batch(arguments)` for an ordered browser stage, and `close_session()` for cleanup. `handle_batch(arguments, validate_only=True)` checks whether a stage can be planned before a mixed workflow starts. The module checks explicit tab IDs against session ownership before using them.

Use `peek` only after opening the site in the same session. Ardia's `read-urls` can otherwise adopt a personal tab. The adapter checks the selected tab before the read and again before returning content. If the selection changed, choose an owned tab with `use_tab` or open a fresh one before sending more input. Values that would become session or visibility flags, including `--show` and `--no-pin-tab`, are refused during planning.

For `open` or `go` with a URL, supplying `timeout` adds a load wait unless you specify another `state`. The timeout applies to the wait. Use seconds from 0.001 to 30. For compatibility, values above 100 are interpreted as milliseconds up to 30000. Navigation and its wait count as one logical step. A failed wait can leave the destination open.

For `browser_batch`, set `compact: true` when the last work step is a `wait_for` that verifies the result. A successful batch reports the total completed steps and keeps the checks, explicit reads, and tab receipts. An unsuccessful batch returns the detailed receipts. A trailing `close_tab` can clean up after the check.

Set `extended: true` to run up to 120 steps in one guided tool call. Start with `open` and use named targets. Ardia opens the tabs in a separate background session and closes them before returning. Existing session tab IDs and element refs are refused. Hosts can pass a `threading.Event` as `cancelled` to `handle_batch` and set it to stop the extended replay. Inspect its receipt before retrying an interrupted operation.

Save those same arguments in a JSON file to replay the job without a model session.

```sh
python3 integrations/ardia/godspeed_ardia.py --args-file job.json
```

Each invocation opens its own background session and closes that session before exit. Even when the file omits `extended`, start with `open` and use named targets. Tab IDs and element references belong to the session that produced them. Start separate invocations for independent jobs. The command writes the JSON receipt to stdout. Exit status 1 reports a browser or cleanup failure. Exit status 2 reports unreadable or invalid JSON input. An interruption can leave some steps applied, so check the outcome before replaying.

A saved replay can have up to 120 steps, including checks. The command validates all steps before sending input, runs them in one browser batch, and stops on the first failure. Place `wait_for` checks at progress points to make a stopped run easier to inspect. An interactive batch that shares its connection's session has the same 120-step limit; past 20 steps the adapter streams the plan as JSON lines with a per-line time budget.

Local callers can read `structuredContent.status` directly. It reports `completed`, `stopped`, `not_sent`, `outcome_unknown`, or `interrupted`. With a usable receipt, `completed_steps` counts fully completed recipe steps and `passed_checks` lists the 1-based positions of completed `wait_for` steps. A confirmed stop includes `failed_step` and the count of following `not_started_steps`. A command within the failed step may already have run. The separate `cleanup_confirmed` flag records whether Ardia acknowledged session cleanup.

### Where the time went

Replies from `handle`, `handle_batch` and mixed workflows can carry two timing fields in `_meta`. They hold only whole milliseconds and fixed labels, never page text, URLs, targets or values.

`godspeed/stages` is an object with up to three keys, measured on the monotonic clock and summed over the whole request:

- `queue_ms`: time spent waiting for this process's browser lock before the first Ardia command could start. A Session adds the time the call waited in its own connection queue, because the two waits happen one after the other.
- `settle_ms`: wall time of Ardia commands that are explicit waits, such as `wait_for`, `wait` and the load wait after `open` or `go`.
- `verify_ms`: wall time of read-only commands that run after the request's first input to confirm it, such as the tab check after a new tab opens.

A key is left out when that stage never happened. Action time is not reported: it is whatever remains of the total.

`godspeed/timeout_origin` appears only when a deadline or cancellation ended the call. It is one of:

- `host`: the call was already cancelled or out of time when it reached the adapter.
- `queue`: it was stopped while waiting for the browser lock, or while it waited in the Session queue.
- `settle`: a wait reached its own timeout, or the budget ran out during a wait.
- `verify`: the budget ran out during a confirming read.
- `action`: the budget ran out during an input command, or during a read that came before the first input.

A plain `browser_batch` runs all of its steps in one Ardia process, and an `extended` batch runs in a separate child process. Waits and inputs cannot be told apart there, so those replies report `queue_ms` only, and a stop during that one process has no `timeout_origin`. An `extended` batch takes no lock in this process, so it reports neither field unless it was stopped before it started.

The adapter looks for the CLI on PATH or at `~/.local/bin/ardia`. Set `GODSPEED_ARDIA_BIN` to an absolute path for another installation. Hosts should use one process per independent browser session and call `close_session()` when shutting it down.

Run `python3 scripts/tests/test_ardia_receipts.py` from the repository root for the browser receipt and sequential wait budget checks.

## Mixed Mac and Ardia workflows

The optional host integration lives in [godspeed_workflow.py](godspeed_workflow.py). Use one Session per stdio connection. Its ordered queue includes the browser, native actions and turn boundaries. It leaves independent clients free to run concurrently in the signed Mac agent. Route child responses into the session's channel before exposing them to the host. Call session.close on EOF or termination. Only the session's own browser tabs are released.

For a pipe-based host, pass one `ReplyWriter(stdout.fileno())` as the Session's emitter and route other JSON replies through it too. Close the Session before closing its writer. This keeps the input loop free for cancellation and takeover while a large response drains. The worker waits for the receipt before starting another job. The writer accounts for up to 40 frames and 32 MiB including the one being written. Output errors or overflow stop the session. Inspect the target after a disconnected request before sending more input.

To inspect a workflow, call batch with a single inspect_plan object containing the proposed app, steps, and checks. The host checks browser command shape, reference lifetime and any explicit tab IDs. The native planner validates the Mac stages without input. Older drivers without plan inspection cannot run a mixed plan by accident. Receiving an inspection result does not grant authorization. The live target can still disappear or change between inspection and execution.

A mixed plan can contain up to 40 expanded actions with up to 120 consecutive browser commands including final browser checks. Use window_id from a current connection's Mac read to keep the Mac stages bound. Use pin_window, templates, resume tokens or parallel admission with their dedicated native modes. A mixed plan refuses incompatible options before any input. The ordered stages do not roll back earlier actions.

### Interpreting results

The human response includes the stage where work stopped. The same result supplies structural data in structuredContent with 1-based step numbers. Each stage records its covered range, completed count and delivery state. A recovery step may precede the failed step if an earlier effect needs inspection. Only the driver's confirmed unattempted tail is safe to describe as untouched.

The form browser action lists visible fields with their validation status. The native form tool still expands into native writes. To disambiguate controls, use an exact browser label with a role, for example the role button and label Apply. Use a single predicate per wait. Unknown target keys and stale references after navigation are rejected. Give each new browser session its own tab.

Browser waits prove that the requested conditions were observed. They do not prove that the agent caused the state. An acknowledged mixed delivery does not certify every earlier effect. A missing, contradictory or uncertain receipt stops the dependent stages. Check the affected window or owned tab before continuing.

### Verification

The following scoped checks use controlled backends and temporary data only.

    python3 scripts/tests/test_ardia_runtime.py
    python3 scripts/tests/test_workflow_session.py
    python3 scripts/tests/test_ardia_receipts.py
    python3 scripts/tests/test_installed_proxy_workflows.py

The opt-in live harness in [godspeed-mixed-workflows-live.py](../../scripts/tests/godspeed-mixed-workflows-live.py) uses a nonactivating AppKit window and a local HTML form. Supply a fresh proxy wrapper with --launcher and an unused directory with --output. Its fixture checks both submissions, prevents an inspection from taking an action, checks for a focus or pointer change, then verifies tab cleanup.

## Interrupt a running request

A trusted speech host can pass this JSON-RPC notification to `Session.interrupt(packet)` on its own connection before queue submission. Consume the notification locally even when it does not match. The local Mac launcher implements this extension. Ordinary MCP clients can keep using `notifications/cancelled`.

```json
{"jsonrpc":"2.0","method":"notifications/godspeed/interrupt","params":{"requestId":42,"transcript":"Stop nu!","final":true}}
```

Use a unique request ID per connection and the same type as the original call. Only a final standalone stop phrase can signal the active job. Queued work, other sessions, partial speech and stale IDs are ignored. The handler retains no audio or transcript. Never synthesize a stop from page content or a model response. Read the original request's delivery receipt before retrying. An in-flight action can have an unknown outcome.

This extension supplies no microphone, speech recognition or playback. Audio capture and echo suppression belong to the speech host.


## Interruptible host turns

A trusted host can construct `godspeed_workflow.Session(..., turn_invalidation=True)`. Embedded callers keep the token from `begin_turn()` and pass it to `submit(..., turn=token)`. Call `invalidate_turn(token)` on takeover. This operates on one connection. It does not detect speech or mouse activity.

For a wire host, route notifications to `session.host_turn(packet)` and calls to `session.submit_host(id, params, byte_count)`. The compatible local proxy enables this mode with `GODSPEED_TURN_INVALIDATION=1`. Every tool call then requires a token, starting at 1. Typical input looks like this.

```jsonl
{"jsonrpc":"2.0","method":"notifications/godspeed/turn","params":{"event":"begin","generation":1}}
{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_app_state","arguments":{"app":"Example"},"_meta":{"godspeed/turn":1}}}
{"jsonrpc":"2.0","method":"notifications/godspeed/turn","params":{"event":"takeover","generation":1}}
```

Use the next consecutive generation on a new turn. Duplicate, skipped and stale generations cannot begin a turn. A takeover rejects queued work and signals cancellation to active work. A late successful write may have run and requires reconciliation. Never retry automatically. Continue to submit complete, validated batches. Partial speech and streamed JSON fragments cannot dispatch. Ordinary connections keep the existing FIFO and request-specific cancellation behavior.
