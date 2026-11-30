# GODSPEED scorecard, 30 Nov 2026

Scores are 0 to 10 against a coworker standard: it works in the background, is fast and cheap, does several things at once and shows clearly what it is doing. "Before" is 1.1.13; "after" is 1.1.14 (this change). Evidence comes from the local trajectory logs (1,445 tool calls, 23 to 30 Nov), the failure report script, and the read-only measurements below.

| Axis | Before | After | Evidence and what moved it |
|---|---|---|---|
| Reliability | 5 | 5 | 15.2% of calls failed (220 of 1,445). Worst: `browser` 31%, `batch` 28%, `press_key` 28%, `click` 22%. Not changed in this round. |
| Speed and latency | 6 | 6 | p50/p90: `get_app_state` 302/1,299 ms, `click` 276/1,337 ms, `batch` 1.5/6.3 s, `browser` 0.3/22 s (timeouts dominate p90). |
| Token efficiency | 7 | 7 | Compact reads by default. Reply size p50/p90: `get_app_state` about 900/2,000 tokens, `batch` about 470/2,400, `query` about 60/270. |
| Background safety | 8 | 8 | 75 `BACKGROUND_UNSUPPORTED` refusals: it says no rather than taking focus. The one foreground incident (29 Nov) was an agent's own `osascript` workaround, not Godspeed. |
| Parallelism | 4 | 6 | Before, every Mac read waited for exclusive admission: two agents reading two apps took 0.9x the time of reading them one by one (no gain). Now window-bound reads share reader slots (see measurements). Actions still run one at a time. |
| Browser (Ardia) quality | 5 | 5 | 31% browser call failures, mostly page-not-ready and 25 s timeouts. Millisecond `timeout` values are now read correctly by the local Ardia adapter (outside this repo). |
| Cursor and visual feedback | 3 | 8 (pending review) | Was a tinted glass dart with an "Agent N" label pill. Now PURE's menu-bar pointer art with the menu bar's states (glow, breath, red dot), a press and thin ring, a slim caret, one brighten for done, a numeral only for several agents. Pixel-tested against PURE's art; rendered offscreen for review; not installed until approved. |
| Recovery from errors | 7 | 7 | Every failure says whether anything was sent (`delivery_state`), batches resume from a token, stuck checks change approach. |
| Developer ergonomics | 5 | 5 | `invalid_arguments` is the most common failure category over all logs (141). The argument normalizer catches many aliases; batch and handoff argument shapes still trip agents. |

## Measurements

- Parallel reads, 1.1.13 (two fresh MCP connections, window-bound compact `get_app_state` on two apps, median of 5): 3.3 s one after the other, 3.7 s at the same time (0.9x, fully serialized). The 1.1.14 number needs the install.
- Test runs no longer draw cursors on the desktop: overlay windows stay fully transparent under XCTest.
- Cursor states: rendered from the real view by `CursorContactSheetTests` (`CURSOR_SHEET=/path/sheet.png swift test --filter CursorContactSheetTests`).

## What leading projects do better

| Axis | Best-in-class technique | Project |
|---|---|---|
| Reliability | Every action returns a closed `effect` (`confirmed`, `partial`, `unverifiable`, `suspected_noop`, `refused`) with readback evidence; success is only shown when confirmed. | [Cua Driver result contract](https://github.com/trycua/cua/blob/main/libs/cua-driver/docs/action-result-contract.md) |
| Latency | Plan once with `observe`, then replay cached selectors without the model; fall back to live on `replay_failed`. | [Stagehand](https://github.com/browserbase/stagehand/blob/main/README.md), [cache service](https://github.com/browserbase/stagehand/blob/main/packages/extension/services/cacheService.ts) |
| Token efficiency | Interactive-only, compact, depth- or selector-scoped snapshots with `@eN` refs and short hints for unnamed controls. | [agent-browser snapshots](https://github.com/vercel-labs/agent-browser/blob/main/docs/content/docs/snapshots.mdx) |
| Parallelism | One daemon and browser per `--session`; `--pin-tab` binds a session to a tab and a closed tab returns `tab_gone`. Two Cua Driver sessions can work in different apps at once. | [agent-browser sessions](https://github.com/vercel-labs/agent-browser/blob/main/docs/content/docs/sessions.mdx), [Cua](https://github.com/trycua/cua/blob/main/README.md) |
| Recovery | Each failed action carries a `hint`, a `next_call` that is safe to run as is, and an `escalation` target. | [Cua Driver](https://github.com/trycua/cua/blob/main/libs/cua-driver/docs/action-result-contract.md) |
| Ergonomics | `browser_find` searches the snapshot instead of returning it; large snapshots go to a file. Settle wait (500 ms) after each action before replying. | [playwright-mcp](https://github.com/microsoft/playwright-mcp/blob/main/README.md) |
| Run memory | Keeps only the last two screenshots, compacts context, and a judge records `failure_reason` and lessons after each run. | [browser-use](https://github.com/browser-use/browser-use/blob/main/README.md) |
| Cursor | Background input never moves the real pointer; a separate themed cursor overlay is specified per agent. | [Cua cursor themes](https://github.com/trycua/cua/blob/main/libs/cua-driver/docs/cursor-themes.md) |

## Next, by value

1. Browser reliability: a page-ready wait that returns partial content instead of a 25 s timeout, and Cua-style `next_call` hints on browser failures (biggest single failure source).
2. Parallel actions on different apps: per-app input locks instead of one desktop lock, starting with accessibility-only actions (`AXPress`, `set_value`) that post no events.
3. Ergonomics: log the rejected argument shape for `batch` and `handoff` and add the top aliases to the normalizer.
4. Result contract: one `effect` field on every action reply, mapped from the existing delivery state and readback.
5. Cached replay of verified recipes without model calls for repeat workflows (Stagehand pattern).
