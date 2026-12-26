# Godspeed

Let your AI agent use Mac apps and Chrome in the background while you keep working. Godspeed connects to Codex, Claude Code, and other MCP clients.

[**Download for Apple Silicon**](https://github.com/fortun8te/GODSPEED-Computer-Use/releases) · [Setup guide](docs/INSTALL.md) · [Tool guide](docs/GODSPEED.md)

![Live macOS recording of the Godspeed cursor completing a checklist, then Calculator and TextEdit](docs/media/godspeed-demo.gif)

## Try it

- “Add ‘Review the draft’ to this TextEdit document and check that it’s there.”
- “Multiply 1234 by 56 in Calculator and verify the display.”
- “Read the headings from these three public pages in Chrome.”

Godspeed draws a separate cursor so you can see where the agent is working. You can ask the agent to read the result after it acts. [Cursor feedback](docs/GODSPEED.md#cursor-feedback)

## Set up

The public preview runs on Apple Silicon with macOS 14 or later and requires an awake, unlocked desktop. The download is preview 1.1.12. The source here is 2.2.3 with later fixes, so [build from source](docs/INSTALL.md#build-from-source) for the behavior in the tool guide and changelog.

1. [Run the installer](docs/INSTALL.md#download-and-install) and open **GODSPEED.app** from `~/Applications`.
2. Allow Accessibility for Mac controls. Allow Screen Recording if you need screenshots or visual targeting. [Signing and permissions](docs/INSTALL.md#signing-and-permissions)
3. Add Godspeed to your MCP client and start a fresh session.

   ```sh
   # Codex
   codex mcp add godspeed -- "$HOME/.local/bin/godspeed-mcp"

   # Claude Code
   claude mcp add --scope user godspeed -- "$HOME/.local/bin/godspeed-mcp"
   ```

[Check the connection](docs/INSTALL.md#first-mcp-check) · [Enable Chrome](docs/INSTALL.md#chrome-setup) · [Build from source](docs/INSTALL.md#build-from-source)

## Limits

Some apps expose few controls, and Chrome extension overlays or native file pickers can block a background route. Godspeed then says whether anything was sent, so the agent can check before trying again. In a 36-action comparison native Codex finished faster, while Godspeed passed less tool text to the model. [Benchmark methods and results](docs/benchmarks.md)

## How it works

[![Godspeed finds the window, acts in the background and checks the result](docs/media/how-it-works.svg)](docs/GODSPEED.md#how-a-call-flows)

[Workflows](docs/fast-paths.md) · [Settings](docs/GODSPEED.md#terminal-settings) · [Benchmarks](docs/benchmarks.md) · [Local models](experiments/LocalHelper/README.md) · [Workflow evidence](docs/learning-export.md) · [Changelog](CHANGELOG.md) · [Contributing and tests](AGENTS.md)

Godspeed is based on [Open Computer Use](https://github.com/iFurySt/open-computer-use). The source is [MIT-licensed](LICENSE). The optional GSD1 weights use the LFM Open License v1.0. [Third-party notices](THIRD_PARTY_NOTICES.md)
