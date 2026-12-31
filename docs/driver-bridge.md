# Godspeed and the installed Cua Driver

Godspeed owns input. A fresh connection through the Mac proxy can ask the separately signed Cua Driver to check a native window. This is most useful after a result that could not be confirmed. Already verified jobs stay on the original path and incur no Cua call. This is a local integration. Cua Live is a separate waitlisted product. There is no microphone, screen stream, cloud account or new browser grant.

## Check the result without sending another click

Use `cua_verify` with the process and window IDs from the current observation. The IDs below are illustrative.

```json
{"pid":51,"window_id":77,"checks":[{"role":"button","label_contains":"Play","enabled":true}]}
```

The bridge checks the installation signature, starts a text-only MCP session on demand and uses one fixed command, `verify_state`. The process and window must match. Up to eight predicates must hold together for two consecutive samples. The native observation budget is 650 ms plus any startup and transport time. The connection is reused for 30 seconds after each check. A changed binary, cancellation, protocol error or missing target invalidates the result. No input, screenshot or arbitrary driver command is exposed here. Search is by substring. Existence alone does not establish a unique target. A matching state does not establish that an earlier input caused it.

An unsatisfied or unknown check sends no input. Never infer that an earlier action failed from a missing response, or replay through either driver. The adapter returns only outcome codes, sample count, connection reuse and driver version. The host can still use the standard Godspeed navigation, native and browser tools separately. See [the update checks](update-policy.md).

## Use the observation already returned by the phone

A plan can include up to 50 labels on its final step. For example, with the appropriate permission and Settings already open, send this to `iphone_batch`.

```json
{"mode":"run","steps":[{"tap":"General","expect":"About"}],"labels":["About","Software Update"],"timings":true}
```

A checked tap and its final labels use the same returned accessibility tree. A launch with no screen yet still needs a read. The response includes 1-based hit positions, duplicate counts and available enabled and selected flags. Missing means unseen. An incomplete optional query never tells a caller to repeat input. Use `inspect` instead of `run` to validate without the phone. Follow the [phone rules](phone-and-navigation.md).

The separately maintained 2.8 build 16 helper can reuse a fresh foreground observation for the first eligible press, including after a verified launch. A changed session, app or tree invalidates reuse. If the destination appears late, the helper can still verify it through short attribute checks. It falls back to fresh reads on unreliable evidence. The `ax_counts` receipt counts full reads **inside** the script, successful attribute checks, fallbacks and foreground reuse. It excludes any earlier ownership check.

### Evidence and limits

- The installed 0.86.0 Cua route returned unknown twice for the same nonexistent window, once cold and once warm. A malformed request stopped before dispatch. Positive verification and late or contradictory responses were checked with synthetic replies. No real application was changed.
- An offline first-tap test used three total trees with fresh ownership evidence, four when invalidated and zero presses after takeover. The six-press simulation used seven full reads when stable, thirteen when the first observation still showed the previous screen, and eighteen when evidence was ambiguous or timed out. These are counts, not seconds.
- The production QuickJS program answered a final label query using one fixture press and no follow-up read. A separate 50-label test rejects any extra read. The [earlier matched hardware test](benchmarks/iphone-2.8-live-audit.md) took 8.845 seconds for two taps. Build 16 has no measured on-device speedup yet. A tenfold speedup would require the whole pair to finish in under 885 ms, less than one typical fresh device read in that test environment.

## Telemetry and installation

The optional Mac adapter in [integrations/ardia](../integrations/ardia) requires the separately maintained host. Its [wiring patch](../integrations/ardia/paths-proxy.patch) shows the integration points. Keep the workflow, paths, pointer, worklists, metrics and Cua modules beside the host. Normal Godspeed works without the phone or Cua installations. The bridge never installs either one.

The local metadata writer appends a row for supported finished jobs under `~/.godspeed/learning/routes-YYYY-MM-DD.jsonl`. It stores counts, durations, queue delay, tool category and closed outcomes. It omits target IDs, labels, typed text, images, URLs, mail and credentials. It does not record actions in a separate standalone Cua client. `GODSPEED_OBSERVATIONS=off` disables the writer. An explicit observation directory routes these records into its learning subdirectory. Existing encrypted backup jobs can collect the learning stream without another uploader.

Run `python3 -IB scripts/tests/test_driver_bridge.py` and `scripts/run-gates.sh` for offline checks. The host, phone helper, personal data and signing material are outside this repository.
