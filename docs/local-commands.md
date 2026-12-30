# Local commands and smaller observations

Use the smallest observation that can prove the job. The Mac driver handles controls and the Ardia adapter handles pages. The data reader and speech tools run separately. None starts a background listener.

## Find several controls at once

A single `query` can ask for up to eight distinct strings in one accessibility traversal. Each row includes a stable, short-lived element index and the 1-based positions of matching terms in `hits`. A control matching two terms is one row. The same role filter applies to every term. `compact` defaults to true for a group and omits bounds and actions. Set it to false when geometry or available actions matter.

```json
{"app":"Example","window_id":42,"role":"button","texts":["Preview","Details"],"exact":true,"wait_ms":2400}
```

With `wait_ms` from 1 through 10000, the driver stays on the named window of the same running process and waits for all terms in one observation. An incomplete read, expired budget or cancellation cannot satisfy the wait. A match establishes presence. It does not establish uniqueness, readiness to click or the result of a previous action. Check `truncated` and `stop_reason`. A long text area cannot make a button-only lookup incomplete.

A repeated compact `get_app_state` can return a short identical-state notice even without an explicit pin. A changed unpinned window still returns a fresh view by default. Pin `window_id` for change summaries. Set `diff:false` after a context reset. Changes in ancestry, incomplete trees and incompatible read modes keep the current state. A repeated cut view explicitly qualifies what was compared. Explicit `settle_ms` also works on a pinned read.

## One final command

A native `handoff` with `inference` set to `command` needs a current `window_id` and a specific `done_when`. The driver accepts one bounded command for a tab, switch, scroll or reviewed button. It never ranks alternatives, invokes a learned recipe or guesses a new target. Older drivers reject the new inference value.

```json
{"app":"Example","window_id":42,"inference":"command","goal":"Klik op Details","done_when":{"text":"Preview available"}}
```

- Use an exact button name, for example `Click on Details`, `Pauzeer` or `Play`. New button aliases are limited to details, preview, playback and zoom. The live AX button, name, role, uniqueness, enabled state and window are checked again before delivery.
- Use `Turn on Weekly` or `Zet Weekly uit` with a matching check such as `{"control":"Weekly","state":"unchecked"}` for the latter. An already correct switch needs no input. Text already on a page is weak evidence. It stops another press and remains unverified.
- Use `Scroll down half a page` or `Scroll een halve pagina omhoog` with a distinctive destination. The command needs one confirmed scroll area. Strict fractional scrolling requires a measurable document and a settable scrollbar. It sends one absolute change and checks the resulting position twice.
- The saved `intent_mode` controls the newer spoken aliases. Explicit off or shadow settings keep them out of live dispatch. Regular handoff modes keep their original behavior.

### Local voice input

`scripts/godspeed-local.py` accepts a final transcript or a 16 kHz, 16-bit mono PCM WAV up to 16 seconds. The host supplies the window and up to 16 present-tense choices. Speech selects a choice by exact normalized phrase. Unrecognized, negated, duplicate or compound input cannot select an action. Only the supplied goal and check reach Godspeed. A stop drops the pending choice. Use the session's own interrupt to cancel a job already in flight.

```sh
echo '{"app":"Example","window_id":42,"choices":[{"goal":"Klik op Details","done_when":{"text":"Preview available"}}],"heard":"Klik op details."}' | python3 -IB scripts/godspeed-local.py
```

This prints a match only. To transcribe, omit `heard` and pass `--audio /path/to/final.wav --lang en` or `--lang nl`. The English path uses the installed whisper.cpp CLI and local base.en checkpoint. Dutch uses the installed NanoAttention Cohere model on the CPU. No models are downloaded and no microphone is opened. Pass `--run` only for a current authorized request. The driver uses strict background mode and checks the target separately. Exit 0 means a match in inspection mode or a verified terminal receipt in execution mode. Exit 2 means no input or no eligible match. Exit 1 means inspect the target before retrying. A null delivery field represents uncertainty.

## Browser and pen paths

The [Ardia adapter](../integrations/ardia/README.md) checks for a working controller. An existing local socket alone is insufficient. If control is off it reports that condition and leaves personal tabs alone. Use separate `browser` calls in the same owned session for the following examples.

```json
{"action":"read","if_changed":true}
{"action":"media","selector":"#preview","state":"play"}
{"action":"draw","selector":"#paper","shape":"rocket"}
{"action":"draw","selector":"#paper","path":"M100 580 Q500 90 900 580 M150 700 L850 700","region":[200,100,600,700]}
```

- Each compared read observes the live page. A keyed digest in memory can suppress an exact repeat for 30 seconds after a full reply. The ordinary compact snapshot compares the physical target, address, options, refs, tree and available epoch between two ownership checks. A new navigation, intervention or changed result refreshes it. Use `full:true` after losing context. An unchanged notice refers only to returned content. It never verifies a write.
- Media accepts `status`, `play` and `pause`. Select one video or audio element by tag, id or class. The source and element must stay bound. A play request must start, and another request for the current state sends nothing.
- Choose a visible canvas with its pen tool active. The adapter takes one of `rocket`, `star`, `circle`, `box`, `arrow`, `check` or a path of absolute `M L Q C Z` commands, with explicit commands for every segment. A square of 0 through 1000 units is centered in the requested box. The optional box gives x, y, width and height in thousandths of the canvas.
- Each plan allows up to 48 strokes, 480 sampled points per stroke and 3000 points in total. All controls are checked before the first stroke. A binding expires after at most 20 seconds. Cancellation is checked between strokes. If the target changes during a stroke the page gets a pointer cancellation. A completed stroke sequence with changed pixels is acknowledged. Appearance and persistence still need inspection. Sites can reject synthetic pen events, use non-canvas surfaces or block canvas readback.
- For an editable local file, run `python3 -IB scripts/godspeed-draw.py --shape rocket /path/to/new.svg` or pipe an object with `path` and optional `region` into the same script without `--shape`. Use `--color '#123456'` and `--width 5` to style the pen. Each stroke stays editable. Creation is exclusive and does not require a browser.

## Privacy and provenance

- The model helper receives only loopback requests. Sensitive choices or instructions cause abstention. Detected secrets are removed from text views before helper calls, presentation and opt-in evidence logging. The normal observation log remains metadata only. Pixel-only and incomplete native screenshots get a bounded local OCR check. Browser screenshots require a stable owned document and are withheld on detected credential fields or visible uninspected frames. These are heuristic protections. Never use private content for test fixtures.
- [Skydive workload checks](../scripts/skydive/README.md#using-saved-task-history) read existing snapshots without touching live history. They deduplicate by task ID and creation time and retain only category counts for ordering synthetic checks. They do not train a model, promote a recipe or grant permission.
- [Benson's architecture](https://github.com/kenveroworks/benson/blob/73f18c9695f931b989f05c7490eaaf0d105b0812/docs/how-it-works.md) informed local speech, evidence limits and secret filtering. Its [screen watch](https://github.com/kenveroworks/benson/blob/73f18c9695f931b989f05c7490eaaf0d105b0812/Sources/Jarvis/Hands/ScreenWatch.swift) informed the bounded wait. [Freefall](https://github.com/walidboulanouar/freefall/blob/9c899c04a16f013cac4e5ec325580dcf4c4253e4/src/freefall/instant.py) shows constrained single commands. [TerpPilot](https://github.com/OnlyTerp/TerpPilot/blob/a482748176e691bb727a7886c1974471ef922bd9/docs/DRAW.md) separates screen marks and editable diagrams. [Nexting](https://github.com/Nexting-ai/open-skydive-bench/blob/e838296f20f4d7eef8e7277623ce4bacc7e88d5d/Skydive-v2/protocol.md) motivates keeping the judge separate from the driver. These integrations use first-party code.

## Verification

Run the offline gates with `bash scripts/run-gates.sh`. Use these commands on a suitable Mac for the practice fixtures. They do not use a real account. The browser fixture uses a disposable local Chromium profile and the Ardia CLI's test port. The speech fixture writes synthesized audio to temporary files. The read comparison needs a local copy of the o200k_base tokenizer.

```sh
python3 -IB scripts/skydive/workload.py --check
python3 -IB scripts/tests/godspeed-voice-check.py
python3 -B scripts/tests/godspeed-reading-check.py OLD.app NEW.app --pairs 6
python3 -B scripts/tests/godspeed-commands-live.py NEW.app --synthetic-speech
python3 -B scripts/tests/godspeed-surface-live.py --baseline /path/to/old/godspeed_ardia.py --pairs 6
```

Measurements count the tool name, arguments and visible text. Provider billing, model reasoning, tool catalogs and screenshots are separate costs. The practice window reports actual state changes, activations and duplicate presses. The page checks independent pen events, pixel landmarks, search results, media starts, stops, target changes and privacy refusals.
