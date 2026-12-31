# Godspeed and iPhone 2.7 measurements

**Live follow-up.** The matched two-tap Settings job took 8.845 s in Godspeed and 8.846 s via two direct AX calls. [Read the phone results and classifier audit](iphone-2.8-live-audit.md). The older figures below are simulations or estimates.

31 December 2026. This measures local request processing on the Mac. The model, USB, Wi-Fi, iOS rendering, real accessibility transport and human approvals are outside the measurement. There was no live Snapchat or Skydive comparison.

## What changed

A model can name the path once. Godspeed runs steps locally with fresh accessibility targets, conditions and one compact result. Phone taps use accessibility object keys. This avoids waiting for coordinate stability and never falls back to simulated touch. The phone still checks visibility, identity, approval and enabled state. A wait returns its matching observation without fetching another tree. A warm route probe asks the local daemon's published connection state without starting a second CLI process or waiting behind the action queue. The authoritative command still goes through the signed client.

The native Mac driver already had a background batch engine. New navigation compiles into it. The previous [Mac study](../benchmarks.md) already included a one-call Codex route. Fewer model turns will matter most when replacing a per-action loop.

## Matched offline trials

Each job advanced through 50 synthetic pages in order. Every tap had a unique expected next page. The fixture checked each requested label, expected label, accessibility flag, input count and final page. One control run was followed by one batched run, then five ABBA blocks for ten warm samples per arm. The first run of each arm is shown separately and shares the machine's file cache. A bad second step stopped after one input, with an uncertain outcome and no replay.

| Local work for 50 simulated actions | First sequential / batched | Warm medians | Worst warm | Median ratio |
|---|---|---|---|---|
| Persistent JSON-RPC connection, local proxy and queue, phone wrapper, QuickJS, fixture | 4581 / 74 ms | 3395.66 / 72.37 ms | 3644 / 81 ms | 46.92× |
| QuickJS fixture and launch overhead alone | 915 / 14 ms | 376.74 / 12.60 ms | 470 / 19 ms | 29.89× |

The comparison is 50 one-step requests versus one 50-step request on the same new code. Both arms used a local test launcher and a fresh debug fixture process per request. The real iPhone helper is resident. There is no speed claim for physical taps. If device time dominates, eliminating Mac overhead saves a much smaller fraction. The production protocol check used a fresh mcp-share connection and the real installed driver for catalog, safe inspection, refusal and local phone status only.

In the iPhone project, run `(cd iph && cargo build --offline --locked --example godspeed_fixture)`, then `python3 -B test/godspeed.py` and `python3 -B test/mcp_paths.py`. The latter copies the local adapter into a disposable home and replaces both the phone helper and native Mac backend. No real input. For the real comparison use the same authorized, non-sensitive navigation job with the same final state and count elapsed time, model turns, approval prompts, failure rate and retries separately. Never include Snapchat in that test.

## Research and design choices

- [Apple's capture model](https://developer.apple.com/documentation/swiftui/protecting-sensitive-content-when-screen-sharing) covers mirroring and remote control. The [screenshot notification](https://developer.apple.com/documentation/uikit/uiapplication/userdidtakescreenshotnotification) comes after the event. A reactive watcher alone cannot ensure no overlap when someone opens an app by hand. The persistent interlock disables capture at its source.
- [Snapchat's indicators](https://help.snapchat.com/hc/en-gb/articles/7012315702548-What-do-the-icons-on-the-Chat-screen-mean) distinguish opening and screenshots. [Snap's terms](https://www.snap.com/terms) restrict automated extraction without permission. The tool has no background message collector or Snap login. Only open a chat on explicit request. [Snapchat for Web](https://help.snapchat.com/hc/en-gb/articles/8133227022484-How-do-I-get-Snapchat-for-Web) supports desktop chat and calls without sharing the phone's screen. No claim can be made about what Snapchat will report.
- [Apple accessibility](https://developer.apple.com/documentation/uikit/uiaccessibility-protocol), [condition-based waits](https://developer.apple.com/documentation/xcuiautomation/xcuielement/waitforexistence%28timeout%3A%29) and [iphone-cli](https://github.com/HyunSeob/iphone-cli) informed named controls, checks and reuse of the existing local script engine. The fixed response-correlation threshold in the local accessibility service remains intact.
- [OpenSkydive's architecture](https://github.com/nafisfaysal/OpenSkydive/blob/main/docs/ARCHITECTURE.md) separates proposals from the executor and recognizes exact targets. [Valen's performance notes](https://github.com/Valen-Team/open-skydive/blob/main/docs/performance.md) distinguish measurement boundaries. This implementation uses those ideas with existing Godspeed code. No external desktop controller, model weights or executable was imported.
- [MCP tools](https://modelcontextprotocol.io/specification/2025-06-18/server/tools) support typed input, structured receipts and explicit tool errors. Permission prompts still belong to the host and protected actions retain the driver's checks.
