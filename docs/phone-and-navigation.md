# One request for a known path

31 December 2026. A fresh connection through the Mac proxy exposes navigation, the optional iPhone helper, read-only worklist review and [Cua verification](driver-bridge.md). Already open clients may retain their original tool list.

## Mac

Use `navigate` for one known path in one running window. The model supplies exact names and a distinctive final text that was absent before the job.

```json
{"app":"Studio","path":["Library","Albums"],"appears":"Album details","inspect":true}
```

Inspection sends no input. Omit inspect for authorized execution. The proxy converts 1 to 20 clicks into a pinned, strict background batch with a local wait for the next control to be enabled and one final appearance check. It uses the native batch policy, cancellation and receipts. Pass a fresh window_id for a specific window. For writes, toggles, templates or richer evidence use batch directly. Use parallel_batches for independent apps. The phone and desktop are separate targets.

## iPhone

Use `iphone_batch`. Status reads the Mac's device record, pause state and local capture switch. It does not prove a live device connection. Read returns up to 48 accessibility labels. Inspect checks the whole plan without input. A run takes one script, up to 60 steps and a bounded deadline.

```json
{"mode":"run","steps":[{"open":"Settings"},{"tap":"General"},{"tap":"About","expect":"Name"}]}
```

Choose the actual labels in the current language. When tap is followed by tap, the next target is the expected result. Otherwise specify expect. For a scroll use `{"scroll":"down","at":"List","expect":"Row"}`. Wait with `{"wait":"Row"}`. Request return_labels only when needed. Choose a distinctive result. A different screen with the same label is weak evidence. An app must expose the controls through accessibility.

The adapter sends data on stdin, has no raw script, yes, free, screenshot, typing or coordinate option, and skips the desktop observation recorder. Read results still pass to the calling model. No separate inference service runs per step. Existing permission rules apply. Check the requested action before dispatch. Never authorize an irreversible operation through a navigation path. Pause, takeover, a missing result or an uncertain outcome ends the job. After uncertain delivery read before any new action.

### Check several labels or time a job

Use `{"mode":"query","labels":["General","Wi-Fi","Bluetooth"]}` to check up to 50 literal names in one current app observation. Hits refer to 1-based positions in the input. A duplicate reports a count. A single hit reports enabled and selected state. Missing means unseen in this reading. It does not prove an item is absent from the app.

On a run add `"timings":true` to see each step in milliseconds. A matching wait can use a just-observed page. A changed control or an uncertain answer needs a fresh observation. See [phone timing estimates and tests](benchmarks/iphone-navigation-2.8.md).

## Capture off

Before opening Snapchat manually use `{"mode":"private"}` or `phone private on`. Require both capture_off and media_idle. A local latch can be on while device verification fails. Stop independent sharing first. Device Hub, other clients and iOS recording are outside this app's control. Do not test Snapchat on the owner's handset. A direct protected launch takes the capture lock before launch, closes this helper's input, waits for shutdown, asks the device for an idle media list, then verifies the foreground PID via accessibility. A failed or interrupted capture request can delay verification. The setting stays on after failures and reconnects. After leaving and closing Snapchat, the owner can click Allow Mirroring in iPhone.app or explicitly authorize `phone private off --yes`. Normal video, touch and typing need capture.

## Verification

Use `python3 -IB scripts/tests/test_godspeed_paths.py` and `python3 -IB -m unittest discover -s scripts/tests -p 'test_*workflow*.py'`. The Python adapter lives beside godspeed_workflow.py. The host-side changes for the separately maintained cua-bg-proxy.py are in paths-proxy.patch. A fresh connection must list navigate and iphone_batch, and a 20-control inspect should return 39 steps, 20 writes and one final check with executed false.

See [the measurement notes](benchmarks/phone-paths-2026-12-31.md).
