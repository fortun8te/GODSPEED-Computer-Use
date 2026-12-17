# Background sentinel gate

Godspeed is meant to work in the background while you keep typing in another app. This gate checks that.

A small app, `GodspeedSentinel`, sits frontmost, types into its own window and logs anything that disturbs it. Meanwhile the runner drives background jobs through the driver. `scripts/godspeed_sentinel.py` grades the two logs.

## What it measures

| Report field | A run fails when |
| --- | --- |
| `focus_steals` | the sentinel app or its window lost focus |
| `foreign_front` | another app became frontmost |
| `window_raises` | another app's window was ordered above the sentinel window |
| `misplaced_keys` | a key arrived that the sentinel did not send |
| `missed_keys` | a key the sentinel sent did not reach its text view |
| `clipboard_writes` | the pasteboard changed |
| `pointer_max_px`, `pointer_drift` | the pointer moved more than 1 px from where it started |

It also fails when the sentinel log is incomplete (no start, no stop, or zero keys sent), when any line is invalid, when no job ran, when a job failed, or when a job ran partly outside the time the sentinel was watching. A missing log is never a pass.

## Event contract

The sentinel writes one JSON object per line. `t` is seconds since it started (monotonic).

```
{"t":0.0,"e":"start","wall":<epoch seconds>,"pid":123,"interval_ms":50}
{"t":..,"e":"key","seq":1,"own":true}
{"t":..,"e":"key","own":false}
{"t":..,"e":"missed","seq":2}
{"t":..,"e":"resign_active"}   {"t":..,"e":"become_active"}
{"t":..,"e":"resign_key"}      {"t":..,"e":"become_key"}
{"t":..,"e":"front","own":false}
{"t":..,"e":"raise"}
{"t":..,"e":"pointer","dx":0.0,"dy":0.0}
{"t":..,"e":"clipboard","count":12}
{"t":..,"e":"stop","keys_sent":400,"keys_received":400}
```

The runner writes a second file of marks. `wall` is epoch seconds.

```
{"wall":..,"mark":"job_start","id":"batch"}
{"wall":..,"mark":"job_end","id":"batch","ok":true}
{"wall":..,"mark":"cancel_sent","id":"cancel"}
{"wall":..,"mark":"cancel_done","id":"cancel"}
```

Unknown event types, unknown marks, unpaired marks and events out of time order count as malformed. Each file is limited to 16 MiB and each line to 64 KiB. Symlinks are refused.

## Running it

The live runner types in the foreground. Run it only while nobody is using the Mac.

```
swift build
GODSPEED_LIVE_SENTINEL=1 GODSPEED_SENTINEL_OUT=/tmp/sentinel-run-1 \
  /usr/bin/python3 scripts/tests/godspeed-sentinel-live.py
```

| Variable | Meaning |
| --- | --- |
| `GODSPEED_LIVE_SENTINEL=1` | required, otherwise the runner refuses to start |
| `GODSPEED_SENTINEL_BIN` | sentinel binary, default `.build/debug/GodspeedSentinel` |
| `GODSPEED_DRIVER_BIN` | driver binary, default `.build/debug/OpenComputerUse` |
| `GODSPEED_SENTINEL_DURATION` | how long the sentinel types, default 75 s (150 s with Ardia) |
| `GODSPEED_SENTINEL_OUT` | new folder that keeps both logs, the driver log and the report |
| `GODSPEED_SENTINEL_ARDIA=1` | also run one browser job in Ardia |

The terminal that starts the runner needs Accessibility permission, because the driver runs as its child.

The driver gets a disposable HOME and a short list of environment variables. It never reads your `~/.godspeed`. The Ardia job is the exception to the disposable HOME: that one adapter process uses your real HOME to reach your running Ardia browser, with your logins, and opens a local test page in its own background tab.

Jobs:

- `batch`: set a value and click in a passive AppKit fixture, with a `done_when` check.
- `sheet`: set a value in a field on a sheet that was opened before the sentinel started.
- `cancel`: start a long batch, cancel it, and check the later write never happened.
- `ardia` (opt in): fill and submit a local form. A local server records what arrived.
- `drag` is skipped and listed under `skipped`, because no passive fixture handles a real drag.

Each job is checked against state the fixture or local server saved, not only the driver's reply.

To grade saved logs again:

```
python3 scripts/godspeed_sentinel.py analyze EVENTS.jsonl --marks MARKS.jsonl
```

It exits 0 on a pass, 1 on a fail and 2 when a file cannot be read. `--pointer-px` changes the pointer limit.

## Reading the report

- `passed` is the verdict.
- `disturbance` covers the whole sentinel run. `jobs.during_jobs` covers only the time jobs were running. A disturbance outside job windows may come from driver startup, cleanup, or something else on the Mac. It still fails the gate.
- `sentinel.complete` false means the run cannot be trusted. Fix that first.
- `jobs.unobserved` counts jobs the sentinel did not see from start to end. Raise the duration if jobs ran long.
- `cancellation_ms` is the time from sending a cancel to getting the reply. With one probe per run, median, p95 and max are the same number.
- `job_details` gives the reason a job failed, and `skipped` lists what was not tried.

## Limits

- The sentinel types through its own app's event path, so a real person typing on a hardware keyboard is not simulated.
- Hover and physical drags are out of scope.
- The driver runs directly, not through the shared app agent that the installed product uses, and with the visual cursor and window glow off.
- Anything else that happens on the Mac during the run (a notification, another app, a bumped mouse) counts as a disturbance.
- A clean run on one Mac, display layout and macOS version says nothing about others.

## First live run (17 Dec 2026)

Executed with `GODSPEED_LIVE_SENTINEL=1`: all 3 jobs (batch, sheet, cancel) passed, the sentinel
log was complete (619 of 619 keys), and cancellation took 24.4 ms. The gate verdict was FAIL on
disturbance: continuous human pointer motion and foreign-front events occurred during and after
the job windows, including 195.0 px of pointer drift inside job windows. No keys were misplaced
or missed and the clipboard was untouched. This is the gate working as designed on a Mac in
active use, not a driver pass; rerun while nobody is at the Mac for a clean verdict.
