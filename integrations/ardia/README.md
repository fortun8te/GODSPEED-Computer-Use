# Optional Ardia adapter

The Mac proxy can import `godspeed_ardia` to run browser work in an owned Ardia background session. This module is separate from the app's built-in Chrome bridge. It requires the Ardia CLI and an open Ardia instance with local control enabled.

The module exposes `handle(arguments)` for a single action, `handle_batch(arguments)` for an ordered browser stage, and `close_session()` for cleanup. `handle_batch(arguments, validate_only=True)` checks whether a stage can be planned before a mixed workflow starts. The module checks explicit tab IDs against session ownership before using them.

The adapter looks for the CLI on PATH or at `~/.local/bin/ardia`. Set `GODSPEED_ARDIA_BIN` to an absolute path for another installation. Hosts should use one process per independent browser session and call `close_session()` when shutting it down.

Run `python3 scripts/tests/test_ardia_receipts.py` from the repository root for the browser receipt and sequential wait budget checks.
