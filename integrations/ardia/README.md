# Optional Ardia adapter

The Mac proxy can import `godspeed_ardia` to run browser work in an owned Ardia background session. This module is separate from the app's built-in Chrome bridge. It requires the Ardia CLI and an open Ardia instance with local control enabled.

The module exposes `handle(arguments)` for a single action, `handle_batch(arguments)` for an ordered browser stage, and `close_session()` for cleanup. `handle_batch(arguments, validate_only=True)` checks whether a stage can be planned before a mixed workflow starts. The module checks explicit tab IDs against session ownership before using them.

For `browser_batch`, set `compact: true` when the last work step is a `wait_for` that verifies the result. A successful batch reports the total completed steps and keeps the checks, explicit reads, and tab receipts. An unsuccessful batch returns the detailed receipts. A trailing `close_tab` can clean up after the check.

Set `extended: true` to run up to 120 steps in one guided tool call. Start with `open` and use named targets. Ardia opens the tabs in a separate background session and closes them before returning. Existing session tab IDs and element refs are refused. Hosts can pass a `threading.Event` as `cancelled` to `handle_batch` and set it to stop the extended replay. Inspect its receipt before retrying an interrupted operation.

Save those same arguments in a JSON file to replay the job without a model session.

```sh
python3 integrations/ardia/godspeed_ardia.py --args-file job.json
```

Each invocation opens its own background session and closes that session before exit. Start separate invocations for independent jobs. The command writes the JSON receipt to stdout. Exit status 1 reports a browser or cleanup failure. Exit status 2 reports unreadable or invalid JSON input. An interruption can leave some steps applied, so check the outcome before replaying.

A saved replay can have up to 120 steps, including checks. The command validates all steps before sending input, runs them in one browser batch, and stops on the first failure. Place `wait_for` checks at progress points to make a stopped run easier to inspect. An interactive batch that shares its connection's session has a 20-step limit.

Local callers can read `structuredContent.status` directly. It reports `completed`, `stopped`, `not_sent`, `outcome_unknown`, or `interrupted`. With a usable receipt, `completed_steps` counts fully completed recipe steps and `passed_checks` lists the 1-based positions of completed `wait_for` steps. A confirmed stop includes `failed_step` and the count of following `not_started_steps`. A command within the failed step may already have run. The separate `cleanup_confirmed` flag records whether Ardia acknowledged session cleanup.

The adapter looks for the CLI on PATH or at `~/.local/bin/ardia`. Set `GODSPEED_ARDIA_BIN` to an absolute path for another installation. Hosts should use one process per independent browser session and call `close_session()` when shutting it down.

Run `python3 scripts/tests/test_ardia_receipts.py` from the repository root for the browser receipt and sequential wait budget checks.
