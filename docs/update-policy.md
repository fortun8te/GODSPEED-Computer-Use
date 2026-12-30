# Update policy

This page says what may update itself in this project, and what needs a person.

The rule: a change that cannot click, type or widen permissions may be automated. An app that controls input may replace itself with a newer version only when that version proves on this Mac that it is not worse. Everything else that controls input needs a person.

Input control means anything that moves the pointer, presses keys, types text, or changes what a driver is allowed to do. Read-only checks, reports and offline evaluation are not input control.

## May install itself, when it proves itself

The owner asked for this on 26 Dec 2026. It covers two apps, Cua Driver and Godspeed, and one door: `scripts/godspeed_autoupdate.py run`. A routine tries it every three hours, because the screen is usually locked at any one fixed time. No model is called, nothing polls and nothing keeps running.

All of these must hold, in this order:

1. The version is newer. Cua Driver comes from its GitHub release and matches the published checksum. Godspeed comes only from a build someone put forward with `scripts/install-godspeed-local.sh --offer`. Code on a branch is never built or offered by itself.
2. The signature meets the same requirement as the installed copy, so macOS keeps its permissions. Cua Driver must also pass Apple's notarization check.
3. Nobody has touched the Mac for ten minutes, no agent has controlled an app for ten minutes, and the Mac is calm enough to measure.
4. The [task set](task-set.md) runs three times on the installed copy and three times on the new one. No job may pass less often, nothing may be disturbed, and the time may grow by at most 10%.
5. The installed copy is kept, and its signature is checked again before anything is replaced.

After the install it checks the version, the signature, the permissions and one real click. If any of these fails, the old copy goes back, is checked the same way, and the owner hears it once. The failed version is not tried again. What is about to be replaced is written down first. If the run is stopped in between, by its time limit or a power cut, the next run puts the old copy back, checks it and says so; when the app is missing it does not wait for a quiet moment. No install starts later than 15 minutes into the run. A version that only measured worse gets two more days, because one bad measurement can be bad luck.

If the moment is not right, it says `HOLD`, changes nothing and tries again the next day. `scripts/godspeed_autoupdate.py status` shows what is installed, waiting and refused.

## May update automatically

- Read-only upstream checks. `python3 -I scripts/skydive/check.py upstream` compares the tracked projects' revisions, and `python3 -I scripts/skydive/vendor_check.py check` compares the exact upstream files each vendored recipe came from (manifest `scripts/skydive/vendor.json`). Neither installs anything. On 20 Dec 2026 the owner asked for these to run on a schedule (this replaces the 17 Dec request to keep them manual).
- Drafting ports on a branch. The scheduled `godspeed-ports` routine may review upstream changes, port the worthwhile ones in its own worktree on a local `upstream/` branch, and run the gates and filtered Swift tests there. A drafted branch is not live: it is never merged, pushed, signed or installed automatically. Advancing a pin in `vendor.json` happens only on that branch, in the same commit as the reviewed port.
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
