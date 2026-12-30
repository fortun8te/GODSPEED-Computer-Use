# Changelog

## Unreleased

- Send only what changed when an agent reads the same window again with `compact: true`, also when it asked for a screenshot or gave no `window_id`. Both used to bring back the whole element list. `diff: false` still returns everything.
- Tell agents to use the app's own shortcuts and to read text before asking for a screenshot.
- Find a menu shortcut in one pass with one read per item. Searching a real app's menus went from 50 to 260 ms, sometimes twice, to 16 to 30 ms. A fixed 100 ms wait after it is gone too.
- Choose from a named pop-up button again after its value changed in the meantime. It was refused as "another control".
- Ask again when a busy Mac refuses the background focus for a moment, and say that nothing was sent when it keeps refusing.
- Ask again when a busy app does not answer the check before a click on a link without actions.
- Say so when a control needs a real click while its window is on another desktop.
- Repeat a practice job when the person switched desktops during it. A switch hides the practice window, which looked like a driver failure.
- Replace a screenshot that is identical to the last one of the same window with one line. Asking again, or `diff: false`, still returns it.
- Say in the tool description that `press_menu` with only a menu name lists its items. Agents were guessing made-up item names to get that list.
- Let a person turn on control names in the Codex recorder: shortcuts, clicked buttons and app names, never typed text or window text. `scripts/godspeed_habits.py` lists the result per app. See [Local observation capture](docs/observation-capture.md).
- Add `scripts/godspeed_tokens.py`, which counts what screen control costs in tokens from the local Codex and Claude Code logs. It keeps numbers only.
- Read the rows on screen in a long table that was scrolled far down. The read used to start at the first row and could run out before it reached them.
- Refuse a key string that holds several keys, a coordinate outside the screenshot and a huge coordinate, before any input. The first was shortened without a word and the last crashed the driver.
- After a refused step in a handoff, list the steps that already ran, so the caller does not repeat them.
- Stop asking an app that has kept a read waiting for four seconds, and let a second OCR read wait for the first instead of giving up.
- Keep a pasted secret out of teach mode, and redact a failed call in the content log as strictly as a successful one.
- Keep an app block in force for every spelling of its bundle ID and menu path.
- Answer broken JSON with a parse error, and give no reply to notifications.
- Restart the `node_repl` worker after it dies, and support cancelling a running script.
- Install by copying next to the old app, checking the copy and then swapping. A failed or half-finished copy puts the old app back.
- Drop an observation instead of storing it when a step has a spelling the recorder does not know.
- Notice a granted permission after the setup window was minimized.
- Quit the background sentinel when the program that started it is gone.
- Remove unused cursor code and a `node_repl` command line entry that nothing here started.
- Add a [task set](docs/task-set.md): twelve jobs on a practice window, scored from what the window really contains. A driver that does nothing and one that claims success too early both fail it.
- Add a careful updater for Cua Driver and Godspeed (`scripts/godspeed_autoupdate.py`). It installs a newer version only when the signature matches, nobody is at the Mac and the task set is not worse. Any failure afterwards puts the old copy back, also when the run itself is stopped halfway. See [Update policy](docs/update-policy.md).
- Click a text field, open a link that offers no action, choose an item in a closed pop-up button by name, and finish a page scroll in a view that only takes a scroll bar position. The task set went from 7 to 12 of 12 jobs.
- Wait while the person uses the same window, for at most 20 seconds, then look again and go on. If the window changed in the meantime, steps that depend on a position or write into a field stop with `WINDOW_CHANGED`.
- Turn the takeover watchdog on by default. `OPEN_COMPUTER_USE_TAKEOVER_WATCHDOG=0` turns it off.
- Read a window once instead of twice after the last step of a batch with a `window_id`, and end three fixed waits as soon as the control reacts.
- Do less around each step: flush only the intent to disk (a lost outcome already reads as unknown), look the target app up once per step instead of about eight times, and read the environment once per element less. The eight jobs both versions finish took 12% less time over nine runs.
- Remove an unused cursor motion model with its constants. The movement on screen never used it.
- Find a label that appeared after the last read of a pinned window. Godspeed reads the same window once more, and a second time only if the view was still changing. On a test app that changes its view on each click, 5 of 5 label clicks landed; before, none of 5 did.
- Say "Nothing was sent" when a read-only tool fails or the requested window does not exist. These replies used to say the call may have acted, which cost an extra check.
- Treat `wait` with only `ms` or `seconds` as a pause. It no longer fails a batch because something on screen kept moving.
- Accept `wait_for` with `text` in a native batch, and name the missing input when a step is refused.
- Scroll part of a page in a background window. The wheel event now carries the target process and a real event source.
- Keep `list_apps` answering when Spotlight is slow. Running apps come back after at most 180 ms while the recent-app index refreshes.
- Keep the window edge lit when a new action starts during its fade, with one short highlight per activity instead of a brighter constant rim.
- Close interrupted calls in the content-free computer-use index, and record a closed failure label with each failed call. Add a read-only [workflow evidence export](docs/learning-export.md).
- Land background mouse clicks in Electron apps. The gaps between click events had been cut to a fifth after a Chrome-only benchmark, and Discord then missed about half of the clicks while the reply said ok. The full gaps are back, at about 240 ms per click.
- Stop the window border from flashing. It now stays lit across the pause between two actions and no longer pulses on each one.
- Close browser sessions left behind by Godspeed processes that were killed. They filled Ardia's connection slots, and new tabs then stayed visible in the sidebar. A tab that cannot be hidden is now closed again before anything loads.
- Answer a repeated read of an unchanged window in one line, also when the window is too big to show in full.
- Type with real keys in web-based apps, refuse a line break there because Return can send a message, and find an app whose process ID macOS reports as -1.
- Send a key pinned to a background window when its app reports no focused window. Such keys were refused as `WINDOW_CHANGED` with advice to read again, which could never help. Another focused window or sheet, a frontmost app and an app that does not answer are still refused, and the check repeats just before the key.
- Say why a pinned window is refused when reading again will not help: another window has the keyboard, no window has it, or the window is minimized.
- Keep element numbers usable after a short read. A small `max_tree_nodes` read made numbers from an earlier query report "gone" while the control was still there. Godspeed now reads that window in full once before deciding, and still refuses when the control has another name.
- Refuse a batch step with a control and `text` but no tool. It ran as a click that dropped the text and reported `ok`.
- Refuse `type_text` with a label or element index. The text went to whatever had focus while the receipt named the control.
- Find an app without its release channel, such as "T3 Code" for "T3 Code (Beta)", when only one fits.
- Report "not sent" instead of "outcome unknown" for three refusals that happen before any input.
- Read a minimized window where it is, and press its controls, set values and select text there through accessibility. Keys, scrolling and coordinates are refused with that reason. Nothing is restored or raised.
- Make `open` useful for an app that runs without a window: ask it for one in the background, once, and say whether it appeared. Document apps are left alone because they answer with a system Open dialog. A slow first start is reported as starting instead of unknown.
- Refuse a pointer click when a menu, dropdown or sheet of the same app covers that point, confirmed by WindowServer's own hit test. Adapted from Cua Driver. `OPEN_COMPUTER_USE_POPUP_GUARD=0` turns it off.
- Let secondary actions such as AXIncrement run while the person uses that app, as intended. They were admitted and then refused by a second check. Raising a window or opening a menu stays refused.
- Stop paying a 1.2 s wait every 30 s for apps such as Spotify that never expose web content. The wait now backs off to once per 30 minutes and starts over when web content appears.
- Type into a background window whose app names no focused field until the window is key, such as Discord's quick switcher. The window is made key first, and the text goes out only when a text field inside it then has the keyboard.
- Wait up to 0.4 s for an accessibility write to show before calling it failed. Web-based apps apply it in another process, so an immediate read still showed the old text.
- Send a shorter tool list by default. `gesture`, `hover`, `perform_secondary_action`, `scroll_into_view` and `wait_for` are no longer listed, stay callable, and work as batch steps. `OPEN_COMPUTER_USE_LEAN_TOOL_LIST=0` lists them again. `browser_batch` no longer repeats the whole browser schema, and the server instructions are shorter.
- Add `extract` and `links` to the Ardia browser tool. Ardia picks the rows and columns itself: ten rows of one test page took 1,455 characters instead of 12,254.
- Load the local ranker as soon as a handoff that may need it begins. It still unloads when idle. `OPEN_COMPUTER_USE_HANDOFF_PREWARM=0` turns this off.
- Look again for up to 0.6 s when a query misses an app's window once. On a busy Mac one slow answer was reported as "no window to read" while the window was open. An app that says it has no window is still refused at once.
- Leave the person's own mouse and keyboard alone during background clicks and drags. macOS may ignore them for 0.25 s after an event from an ordinary source. Adapted from Cua Driver. `OPEN_COMPUTER_USE_FREE_USER_INPUT=0` turns it off.
- Add per-app notes (`integrations/ardia/godspeed_appnotes.py`): a module a local proxy can use to show short advice from `~/.godspeed/apps` once per connection, when an agent first uses that app. `GODSPEED_APP_NOTES=0` turns it off.
- Stop telling an agent it is stuck when a pinned key answers only `ok`, which says nothing about the screen.

## 2.2.3

- Add zero-model instant chords to the local command router: next/previous tab, zoom in/out and reset zoom (English and Dutch) run through the existing verified handoff path with no model call, no screenshot and no pre-warm, mirroring the instant commands in the new Skydive clones.
- Fix the 2048 bench harness: snake-path monotonicity (the old gradient fought its own corner bonus), killpg cleanup so failed bench runs do not leak Ardia daemons.

- Skip Ardia's snapshot diff for non-final key presses in a batch, the same treatment clicks and typing already had. Measured on a key stream: 154 ms median gap with the diff, 18-22 ms without.

- Raise the interactive Ardia batch cap from 20 to 120 steps, matching the replay transport that already streams long plans as JSON lines with a per-line budget. The 2048 bench measured about 330 ms of call overhead per extra action under the old cap. Mixed plans get the same consecutive-browser limit.

- Verify replaced text exactly. `type_text` with `replace: true` and the typed fallback of `set_value` read the field before the write and compare the whole live value afterwards. A field that kept its old text fails with `verification_failed` instead of reporting success. Replies carry `godspeed/write` with separate `delivered` and `verified` fields, lengths and process-keyed digests, never the text. A plain `type_text` into a field that already held text says the old text was kept.
- Add an opt-in pre-warm for the local ranker (`GET /warm?models=ranker`, `OPEN_COMPUTER_USE_HANDOFF_PREWARM=1`). A request that arrives during the warm-up waits up to 2.5 s for it instead of receiving "busy". Idle eviction is unchanged.
- Report where a call waited: `godspeed/stages` (queue, model load, inference, settle, verify) and `godspeed/timeout_origin` on driver, proxy and Ardia results, in trajectory rows and in the local evidence index and report. An index built before this change still reads.
- Tag every handoff ending with a category (verified, already satisfied, needs host, guard refusal, malformed request, stale observation, budget exceeded, helper busy, execution error, cancelled) so refusals are counted apart from attempts.
- Attach a compact `godspeed/receipt` to batch and handoff results. `scripts/godspeed-receipt.py` validates it and can end a host turn from a post-tool hook when it is terminal and verified. `scripts/godspeed-flow.py run` replays a saved plan with no model call. Both are opt-in.
- Queue local model requests inside each request's own deadline (`InferenceLease`) so two jobs on different apps no longer collide on the single-inference helper.
- Add shadow evaluation: a second loopback provider can score the same text-only ranking requests after a handoff has finished. Only agreement and latency are logged. It can never dispatch or reach the primary decision.
- Add a background disturbance gate: the `GodspeedSentinel` typing app, an analyzer and a live runner (`docs/background-sentinel.md`). First live run (17 Dec 2026): all 3 jobs passed and cancellation took 24.4 ms, but the gate failed on live human pointer and focus activity during the run, which the gate correctly counts as disturbance. A clean pass still needs a run while nobody is at the Mac.
- Wire the takeover watchdog (`TakeoverWatchdog.swift`, opt-in via `OPEN_COMPUTER_USE_TAKEOVER_WATCHDOG=1`) into the borrowed-focus routes: `FocusBorrow.withBorrow` and `FocusBorrowSession` hold a lease while focus is borrowed, and a physical keypress or pointer move over 6 pt cancels the request so queued steps never fire.
- Never pass tab-showing or retargeting environment variables to the Ardia CLI.
- Add `scripts/run-gates.sh`, `AGENTS.md` and `docs/update-policy.md`.

## 2.2.2

- Profile cold, warm and repeated local decisions separately. Add a read-only latency report and an offline Dexter drag and scroll experiment.
- Match the unbundled MCP version to the app release and enforce that agreement in tests.
- Recheck ranked observations before input, reject expired predictions, and support per-session cancellation of superseded turns.
- Select local action models from replay results, serve a standalone scorer on loopback and release unused model weights.
- Default observation capture to metadata, count model and rule actions separately, and surface repeated verified workflows for local review.
- Keep the animated pointer inside clipped controls and share bounded OCR work within a request. Dexter remains an offline replay experiment.

- Add reviewed local intent providers, per-client shadow and rollback modes, a versioned offline test format, and a read-only upstream comparison command.

- Handle English and Dutch on/off requests for named native switches with a matching checked or unchecked condition. Read back the live control and skip input when it is already correct.
- Allow explicitly remembered, verified pinned navigation sequences to replay using fresh control lookups in their original window.

- Resolve explicit English and Dutch tab switches locally, recheck native accessibility targets before acting, and return smaller repeat observations for pinned compact reads.
- Keep new Ardia tabs offscreen during navigation and shorten checked form receipts while retaining observations and incomplete work.
- Add cursor motion anchored at the tip, soften the active window edge, and distinguish delivery, verification and uncertainty.
- Test exact controls beyond tabs and forms, including ambiguous labels, disabled controls and unsupported natural requests with the model disabled.

## 2.2.1

- Port upstream Open Computer Use reliability fixes: synthesize descendant labels for unnamed pressable accessibility controls and guard against stale labels before `AXPress`; redeliver lost Locked Use Guardian release commands on recovery reconnect; and explain locked sessions cleanly when the Locked Use broker socket is absent.
- Smooth out Godspeed's Ardia browser bridge: accept `condition: "text"` and `condition: "url_contains"` on `wait_for`, allow focused `type` without a ref or label via `keyboard type`, accept `compact` on `read`, allow single-command interactive `find` reads inside `browser_batch`, and keep isolated replay tabs offscreen before navigating.
- Fix `ActionHardeningTests` to isolate browser-tool environment settings and update `GodspeedLeanTests` to cover strict conflicting-argument rejection.

## 2.2.0

- Inspect explicit plans before input. Reject malformed checks before the first step, expose write positions and keep original step numbers on recovery.
- Verify typed native values, checkbox assignments, control readiness and page scrolling. Revalidate previously observed windows independently.
- Bound app-agent work by queue size, connection ownership and a shared deadline. Keep busy agents alive and reject partial, expired and mismatched replies.
- Protect recovery against duplicate claims and uncertain effects. Check the original writer before reporting an interruption and omit raw goals from new journal entries.
- Add ordered mixed workflows to the Ardia integration. Check tab ownership, stop on cancellation, preserve partial progress and support form inspection and exact role targets.

## 2.1.0

- Rebuild the native glass cursor, compact name and action label, click waves, typing transition and window edge. Multiple agents share one outline per window.
- Keep feedback on the correct window during moves, ownership changes and rapid batches. Reserve the check for verified results.
- Follow macOS motion, transparency and contrast preferences. Add an independent Window edge toggle to the terminal settings.
- Add reproducible motion previews and native tests for target geometry, window lifetime, overlapping clients and action delivery.

## 1.1.24

- Value writes keep working while the user is at the Mac. `set_value` (whole-field write through kAXValueAttribute with readback) and `select_text` (selected-range write through kAXSelectedTextRangeAttribute) now run in strict background when the only refusal would be user activity, like plain element clicks since 1.1.23. A field the person is focused in is refused so a write never lands in what they are typing; fields that refuse a direct write stay refused because strict background has no typing fallback. Keys, scrolling, drags, coordinate clicks and pointer methods still wait.

## 1.1.23

- Clicks keep working while the user is at the Mac. A plain left click on a named element in the app the user is using now runs through accessibility only (strict background: no pointer, keys, focus change or activation fallback) instead of being refused. Coordinate clicks, double and right clicks, typing, scrolling and other input in that app still wait until the user pauses.
- Keep the PID fallback for apps that leave a stale -1 process entry after self-updating.

## 1.1.22

- Verify Calculator results from its display when the accessibility snapshot is partial. Keep pinned keypad clicks and window revalidation local.
- Recover the process start time for native resume when Launch Services omits it. Refuse resume when the original process or window cannot be confirmed.
- Make the agent cursor arrow 15% smaller while keeping its tip anchored.
- Publish matched native and browser benchmark charts with raw timing and payload counts.

## 1.1.21

- Parallel agents: each cursor keeps its own state pill label, so two agents pressing keys or menu commands at once no longer show each other's.
- The agent's name tag is the same glass as the arrow and sits below the state pill instead of overlapping it.
- Right click has its own dashed ring in the motion strips; typing crossfade closed so no frame is empty.

## 1.1.20

- Liquid-glass cursor: PURE's arrow at the Mac pointer's size (about 18 pt), mostly see-through, light on the top, a faint prism inside the edge, a bright rim and a fine dark line so it reads on white.
- One state pill beside the arrow, made of the same glass: waiting shows three dots pulsing in turn, done a tick drawing itself, a key or a menu command its label. The arrow no longer turns into other shapes; typing is a clean crossfade into a glass I-beam.
- No hidden actions: secondary actions show a press on the control, menu commands show their path in the pill, select text and scroll-into-view move the cursor to the control.
- Motion-strip renderer (CURSOR_STRIPS) and a per-frame draw cost test (about 0.8 ms).

## 1.1.19

- The cursor keeps PURE's arrow shape but is now smoky translucent glass in the Flow pill's look (see-through dark body, top sheen, hairline rim lit from the top, soft shadow) instead of the pink gradient.
- Every state mark is white ink on a faint dark halo, readable on light and dark pages: click rings, I-beam, waiting comet, drag ring, scroll chevrons. Done is a small glass disc with a tick drawing in. Failed keeps the shake with a dot in PURE red, the only colour.
- Parked and still, the cursor rests dim after 1.6 s and wakes on the next move or state.

## 1.1.18

- Key presses get their own cursor state: the arrow ducks aside and a small black keycap with the key ("⌘C", "↩", "esc", "⇧⌘T") pops in beside it, presses down, lets go and leaves (0.7 s).

## 1.1.17

- No more stars or sparks: a click is a soft pink pulse under three rippling rings, and done is a clean tick.
- The morphs are continuous: the arrow squeezes sideways and stretches up into the I-beam, the waiting comet spins out of the arrow's middle, and done collapses the arrow to a dot that draws the tick, then springs back.
- Dragging lifts the arrow (larger, deeper shadow); scrolling shows two chevrons.
- The agent's name is back beside PURE's pointer as a small black pill in Flow's look; the number badge only shows when there is no name.

## 1.1.16

- PURE's pointer morphs between states instead of only glowing: typing turns the arrow into a breathing pink I-beam, waiting draws it in under a circling comet, done turns it into a tick that draws itself with a twinkle and springs back, failed shakes it beside the problem dot, and hover lifts it a touch.
- A click is a wave: three staggered pink rings, each fainter and thinner, with four sparks twinkling out (0.6 s), after the 160 ms press.
- The hover glow stays while the hover call dwells: the call's own wait no longer replaces it with the waiting breath, and the call's end no longer clears it.

## 1.1.15

- PURE's pointer ignores the glass lens setting (`cursor_lens`): with the lens on, the cursor fell back to the leaning glass dart. The lens now applies only to the `glass` and `system` styles, and no screen is captured for it otherwise.

## 1.1.14

- The cursor is now PURE's menu-bar pointer: PURE's MenuCursor art rebuilt as a vector (traced outline, gradient stops and edge light sampled from the art), about 21 pt, upright, crisp at 2x and 3x, with only a soft shadow behind it. No outline, no name label. `OPEN_COMPUTER_USE_CURSOR_STYLE` brings back `system`, `glass` or `classic`.
- States follow PURE's menu bar: the pink glow when hovering, the menu bar's breathing glow while a call waits, a press to 0.88 with a 1.25 pt pink ring fading over 350 ms on click, a pink caret right of the arrow blinking at 1 Hz when typing, the glow at full then fading when a step is done, and the menu bar's 4 pt red dot for about 1.5 s when it failed. A tiny mono numeral tells agents apart, only while two or more are on screen.
- Test runs keep cursor and glow windows fully transparent, so running the suite never draws over the desktop.
- Smoother motion at the display's full refresh rate: the cursor moves inside a still overlay instead of moving a window each frame, frames are timed to when they reach the screen, and App Nap cannot throttle it while it animates.
- Window-bound `get_app_state` and `query` calls from different agents run at the same time instead of queuing behind each other. `OPEN_COMPUTER_USE_PARALLEL_NATIVE_READS=0` turns this off.

## 1.1.13

- The local decision helper quits after about three idle minutes and starts on demand; the vision model loads only when needed.
- Every failure says whether anything was sent, and log rows record delivery.
- A missing app fails at once with "Nothing was sent" instead of waiting.
- MCP connections survive a Godspeed restart; the local install script restarts only the app agent.
- Mixed native and browser-helper batches run in order and stop at the first failure; icon-only buttons resolve by accessible name.
- Background actions never take focus; stale focus-borrowing wording is gone.

## 1.1.12

### Install and distribution

- Apple Silicon development ZIP, checksum, and a download installer with progress.
- A stable user-local MCP launcher for Codex, Claude Code, and other stdio clients.
- Separate setup instructions for macOS permissions, Chrome’s extension bridge, and optional local models.
- Public GSD1 Action, Read, and Recover adapter weights under the LFM Open License v1.0. [GSD1 research preview](https://github.com/fortun8te/godspeed/releases/tag/gsd1-v0.1.0)

### Godspeed

- Explicitly compact, verified batches can summarize step metadata while retaining individual receipts for failures and uncertain delivery.
- Resumed native batches retain per-step window bindings and original step numbers across repeated stops.
- Background-mode fixes keep focus borrowing out of the way after control returns to the user, and preserve Finder’s folder navigation guard.
- More robust targeted reads, safer numeric completion checks, and formatted browser paste handling.
- Optional typed `local_decision` recommendations for the three role-specific checkpoints. The installed helper keeps one tuned model loaded at a time across clients.
- Benchmark accounting reports fresh input, cached input, cache writes, output, and reasoning when the host provides those fields.

### Setup follow-up

- Added Godspeed Doctor to check app signing and MCP connectivity, and a separate Chrome setup command.

## 1.1.11

- Background-first MCP tools for native Mac apps and Chrome, with cursor identity per connection.
- Compact reads, verified batches, and native resume receipts in the development build.
- [Prior driver measurements](docs/benchmarks.md) record exact fixture versions and test conditions.
