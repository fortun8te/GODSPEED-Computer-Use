# Changelog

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
