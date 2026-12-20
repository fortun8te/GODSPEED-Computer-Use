# Update policy

This page says what may update itself in this project, and what needs a person.

The rule: an update that cannot click, type or widen permissions by itself may be automated. Anything that controls input may not.

Input control means anything that moves the pointer, presses keys, types text, or changes what a driver is allowed to do. Read-only checks, reports and offline evaluation are not input control.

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
- The driver, the MCP tool list, and permission defaults. This covers `packages/OpenComputerUseKit/` and `scripts/godspeed-mcp`.
- Signing. This covers `scripts/package-godspeed.sh` and any signing identity.
- Saved workflows. `scripts/godspeed-flow.py` can discover and prepare a workflow. Saving a new replayable plan needs one explicit approval from the owner.
- Anything that installs to `/Applications` or `~/bin`. This covers `scripts/install-godspeed.sh`, `scripts/install-godspeed-local.sh` and `scripts/godspeed-doctor.sh --app`.

## Checklist before automating anything

1. Does it only read, report or evaluate? If not, it stays manual.
2. Does it click, type, press keys, or widen permissions in any way? If yes, it is never automatic.
3. Does it change the model, the driver, the tool list, signing, saved workflows or an install location? If yes, it is never automatic.
4. Does it pass `bash scripts/run-gates.sh` with every gate PASS or SKIP, and does it add no FAIL? If not, do not ship it.
5. Does it need the owner to restart or approve before it goes live? If yes, write that step into the change, and do not schedule it.
