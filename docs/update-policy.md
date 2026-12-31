# Update policy

This page says what may update itself in this project, and what needs a person.

Read-only analysis and offline evaluation can run automatically. An app that controls input may replace itself with a newer version only when that version proves on this Mac that it is not worse. Everything else that controls input needs a person.

Input control means anything that moves the pointer, presses keys, types text, or changes what a driver is allowed to do. Read-only checks, reports and offline evaluation are not input control.

## May install itself, when it proves itself

The existing Cua Driver and reviewed Godspeed builds are the only products managed here. Ask first before installing or running new third-party software, creating credentials or expanding access. Discovery is never permission to install.

The token-free command routine checks every 30 minutes. The command is `~/bin/cua-driver-autoupdate run --ready-only --product godspeed --product cua`. It prioritizes unfinished recovery, then tests Godspeed before checking for Cua downloads. The live task set requires ten minutes without human input or recent agent control, an unlocked session, awake displays and enough idle CPU. If the screen locks or a display sleeps the run can defer. Never wake a display or relax these checks to get an update through.

1. Godspeed only accepts a newer local offer under the installed signing requirement. Use `scripts/install-godspeed-local.sh --offer` for a new build or the updater's `offer` command for an already signed stage. A Git branch cannot promote itself. The Godspeed MCP proxy, native app and Cua Driver are separate components.
2. Cua checks the installed signer and notarization first. Only fresh stable metadata for the installed version and the matching release archive and architecture are eligible. The updater checks the release checksum and archive members, verifies the same bundle ID and Developer ID team and requires Apple notarization. The check compares signed rights for each executable architecture. New rights and new privacy usage declarations are refused. The updater rechecks both measured bundles and the idle window before replacing the app.
3. Before testing Cua the updater requires a permission baseline attributed to its own signed identity. A dormant instance may supply the baseline. After installation a running daemon must confirm that Accessibility, Screen Recording and Input Monitoring all match. No permission prompts or access grants are part of the update policy.
4. The [practice task set](task-set.md) runs three rounds each on installed and candidate versions. A candidate may not regress on a job, disturb the session or slow aggregate execution by more than 10%. A timing-only failure gets one reversed-order retest. Godspeed's signing check and Accessibility smoke click do not verify a real screen capture.
5. The updater rechecks identity, keeps a signed backup and writes recovery state before any swap. Version, signature, permissions and a live click are checked after installation. A broken or interrupted install is restored. An unusable app can have its files restored while locked, with activation and smoke deferred. Pending recovery blocks a second swap. A permanent refusal takes effect immediately. Ordinary failed evaluations count on three distinct calendar days.

Use `~/bin/cua-driver-autoupdate status --json` for the installed version, waiting or stale local offer, last per-product outcome and unfinished rollback. Fresh Godspeed MCP connections also expose the read-only `driver_status` tool. A HOLD is a deferral. It says nothing about a speed gain or a successful replacement.

## May update automatically

- Read-only upstream checks. `python3 -I scripts/skydive/check.py upstream` compares the tracked projects' revisions, and `python3 -I scripts/skydive/vendor_check.py check` compares the exact upstream files each vendored recipe came from (manifest `scripts/skydive/vendor.json`). Neither installs anything. On 20 Dec 2026 the owner asked for these to run on a schedule (this replaces the 17 Dec request to keep them manual).
- Daily public source discovery and revision staging run in the command-only `godspeed-upstream-fetch` routine. The inbox contains untrusted text for manual review. There is no scheduled AI porting job. No downloaded project is built, run, signed or installed by discovery.
- Rebuilding the local evidence index and report: `scripts/observation_index.py` and `scripts/observation_report.py`.
- A staged candidate model, evaluated read-only in shadow mode. It may log agreement and latency, for example through `packages/OpenComputerUseKit/Sources/OpenComputerUseKit/ShadowEvaluation.swift` and `integrations/local/provider_eval.py`. It can never dispatch an action.
- Rules that only restrict behavior: more secret patterns to redact (see `_SECRET` in `scripts/godspeed_observation_capture.py`), and stricter refusals.

## May be fast-tracked behind an automatic test gate, then needs the owner to restart or approve

- Browser security patches for Ardia, in `integrations/ardia/`. The gates in `scripts/run-gates.sh` must pass first. The owner restarts or approves before the patch goes live.
- Dependency bug fixes that pass every gate in `scripts/run-gates.sh`. The owner restarts or approves before the change goes live.

## Never automatic

- The active model, or its pinned checkpoint and fingerprint. This covers selection and staging in `integrations/local/` (`select_model.py`, `stage.py`, `serve.py`).
- Changes to the code of the driver, the MCP tool list, and permission defaults. This covers `packages/OpenComputerUseKit/` and `scripts/godspeed-mcp`.
- Signing identities, the signature requirement and the update rules themselves. This covers `scripts/package-godspeed.sh` and `scripts/godspeed_autoupdate.py`.
- Saved workflows. `scripts/godspeed-flow.py` can discover and prepare a workflow. Saving a new replayable plan needs one explicit approval from the owner.
- Anything else that installs to `/Applications` or `~/bin`. This covers `scripts/install-godspeed.sh`, `scripts/godspeed-doctor.sh --app`, and `scripts/install-godspeed-local.sh` started by hand.

## Checklist before automating anything

1. Does it only read, report or evaluate? If not, it stays manual, unless it goes through the door above.
2. Does it click, type, press keys, or widen permissions in any way? If yes, it is never automatic outside that door.
3. Does it change the model, the driver, the tool list, signing, saved workflows or an install location? If yes, it is never automatic outside that door.
4. Does it pass `bash scripts/run-gates.sh` with every gate PASS or SKIP, and does it add no FAIL? If not, do not ship it.
5. Does it need the owner to restart or approve before it goes live? If yes, write that step into the change, and do not schedule it.
