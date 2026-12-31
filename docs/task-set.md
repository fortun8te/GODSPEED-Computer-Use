# Task set

Twelve small jobs on a practice window of our own. The window writes down what it really contains, and that file decides whether a job passed. What the driver says about itself is only half of it.

```
python3 scripts/godspeed_taskset.py run --driver /Applications/GODSPEED.app --out before.json
python3 scripts/godspeed_taskset.py run --driver /path/to/staged/GODSPEED.app --out after.json
python3 scripts/godspeed_taskset.py compare before.json after.json
```

`--driver` takes a `GODSPEED.app` or a `CuaDriver.app`. It may be staged and does not have to be installed. The run uses a private socket, so the installed copy and other agents keep working. Each run gets a new practice app identity, so nothing learned earlier can help.

Unattended measurements require an unlocked Mac and all online displays awake. No display assertions or user-activity signals are used. The updater passes `--require-awake` even for post-install smoke without the sentinel.

## Jobs

| Job | What has to be true in the window |
| --- | --- |
| `sum` | six button presses make 37 × 24 = 888 |
| `write` | two lines of text stand in the notes field |
| `type` | a name is typed in a field that refuses a direct write |
| `tick` | one checkbox is on |
| `choose` | a closed pop-up shows another item |
| `slide` | a slider stands at 64 |
| `row` | one table row is selected |
| `wait` | a button that becomes available later is pressed once, after it was |
| `form` | one booking with the right name and date |
| `refused` | the form refuses a bad date, the reply passes that text on, and the corrected booking is saved |
| `scroll` | the list moved about one page |
| `link` | a link that offers no action was opened |

A job passes only when the driver says it is done, the window agrees at that moment, the window still agrees half a second later, and the practice window never came forward. Every job runs three times.

## Who watches

By default `GodspeedSentinel` sits in front and types during the run. A lost focus, a stray or missing key, a moved pointer or a changed clipboard means the run disturbed someone. See [Background sentinel gate](background-sentinel.md). Because the sentinel takes the keyboard, the run starts only when nobody has touched the Mac for two minutes (`--idle`), and it stops the moment someone comes back. Both endings print `HOLD` and count for nothing.

`--no-sentinel` measures jobs and time only, and can run while you work. A job that fails while you switch desktops runs again, up to three times.

## Proof that it can fail

```
python3 scripts/godspeed_taskset.py run --stand-in idle --no-sentinel --runs 1
python3 scripts/godspeed_taskset.py run --stand-in hasty --driver APP --no-sentinel --runs 1
```

`idle` does nothing and says it succeeded: 0 of 12. `hasty` uses a real driver, never waits and always says it succeeded: the `wait` job catches it.

## Comparing

`compare` exits 0 only when no job passes less often, nothing was disturbed, and the jobs both copies solve take at most 10% longer together. Compare two reports from the same quiet quarter of an hour. A busy Mac doubles every time.
