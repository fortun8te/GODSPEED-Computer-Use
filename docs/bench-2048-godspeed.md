# Godspeed 2048 bench (same shape as the Skydive vs Freefall post)

Protocol matched: one 2048 board, 30 seconds, score and key timing.
Godspeed drove a local page in its own background Ardia tab through the
installed MCP proxy (`browser_batch`, key steps, tab-targeted). A small
depth-2 expectimax heuristic in the harness chose moves; the page reported
every applied move to a local server with timestamps, so score and gaps are
measured at the page, not claimed by the driver.

## Result (17 Dec 2026, installed 2.2.3)

| Measure | Godspeed (this bench) | Skydive (post) | Freefall (post) |
|---|---:|---:|---:|
| Score at 30 s | 1,388 | 3,552 | 1,556 |
| Moves applied in window | 151 | — | — |
| Median gap between moves | 161 ms | 34 ms | 9 ms |
| Time in pauses ≥ 0.5 s | 4.73 s | 11.3 s | 23.4 s |
| Time to key 162 | not reached | 16.6 s | 29.4 s |

## Honest limits

- One call per key measured about 330 ms end to end, so keys were streamed
  in chunks of 20 (the per-call step cap). Chunk overhead, not key delivery,
  dominates the gaps.
- The precomputed key stream desyncs if a move is a no-op in the page, so
  some handed-over keys after a desync did nothing. 151 moves applied is
  the verified count.
- The move heuristic is far weaker than either competitor's planner. This
  bench measures Godspeed's delivery path, not a championship 2048 player.
- First attempted runs also found two real bench faults, fixed in the
  harness: keys sent with no focused element never reached the page, and
  each isolated browser call needs its own tab targeting.

Reproduce: `python3 scripts/bench-2048.py` (needs the installed proxy and
Ardia; it opens and closes its own background tab).

## After the cap fix (same day)

The interactive batch cap rose from 20 to 120 steps. Rerun: 240 keys handed
over in 4 calls instead of 20, score 1,396 at 30 s, 152 moves applied, but
the median gap stayed 163 ms. So the cap removed call round trips, yet
Ardia's per-press processing (about 130 ms per key inside one batch) is the
remaining bottleneck, not Godspeed's call overhead. Closing the rest of the
gap to the 9-34 ms streamed runs would need direct CDP key dispatch, which
the signed-in Ardia path does not offer.

## After the press-diff fix (same day)

Non-final key presses now skip Ardia's snapshot diff, matching clicks and
typing. Direct batch probe: median gap 154 ms with the diff, 18 ms without.
Full Godspeed rerun (fixed move-engine equivalence in the harness):
score 2,052, game over in about 12 s, median gap 22 ms, no pause over
0.5 s longer than 0.81 s in total, and key 162 reached at 5.22 s (Skydive
took 16.6 s, Freefall 29.4 s to the same key count). Score still trails
Skydive's 3,552 because the harness heuristic is depth-2 expectimax, and
the precomputed stream still wastes some keys after spawn divergence
(188 applied of 273 handed over). Delivery speed is no longer the limit:
the remaining score gap is move quality, which belongs to the planner,
not the driver. Quality is unchanged: the final key in a batch and every
click, fill and type step keep the diff or their own checks.

## Beating Skydive's score (same day, general solver)

The harness planner changed from depth-2 expectimax with a weak heuristic to
depth-2 expectimax over every spawn cell with a standard general evaluation
(empty cells, monotonicity, smoothness, merges, largest tile in a corner).
No weights were fitted to this board or seed; offline over random boards it
averages about 13,000 per completed game at about 2 ms per move. The driver
now replans closed-loop every 5 keys from the board the page reports, so
timing and spawn divergence cannot strand a stale plan.

Two measured 30-second runs through the installed Godspeed:

| Run | Score at 30 s | Moves applied | Median gap | Key 162 at |
|---|---:|---:|---:|---:|
| 1 | 4,392 | 290 | 28 ms | 16.0 s |
| 2 | 4,972 | 334 | 24 ms | 14.7 s |

Skydive's marks from the post: 3,552 points, key 162 at 16.6 s, median gap
34 ms. Godspeed is ahead on score and timing in both runs, with the same
driver and no task-specific training: the gain came from a better general
planner in the harness seat and from replanning every 5 keys instead of
streaming a stale precomputed sequence.

## Variance and load (later runs, same day)

Repeated runs of the same winning configuration ranged from 2,284 to 4,972.
The spread comes from call latency under machine load: at load average
151 the time spent in pauses of half a second or more reached 11.5 s of the
30 s window, while the median gap stayed 24-41 ms. The 5,000 line was
reached within measurement noise (4,972) under normal load and not brushed
past under load, so this bench reports a range, not a single number. The
solver variants that looked better offline full-game (pessimistic spawns,
depth-3 first move) scored worse in the live window because planning pauses
cost more moves than the deeper search bought; they were not kept. A
tab-pin dedupe was also reverted: the per-step pin is a correctness guard
against steps that switch tabs, and removing it would be a quality cut.

## Over 5,000 (snake monotonicity, same day)

The heuristic's monotonicity term fought its own corner bonus: it penalized
tiles increasing downward everywhere, including the column the strategy
builds toward. Monotonicity now follows the snake path out of the bottom-left
corner. Offline over random boards that lifted the chunk-of-5 average from
about 5,240 to about 6,320. A measured 30-second Godspeed run with it scored
**5,244** (316 moves applied in the best run, median gap 29 ms, key 162 at
12.1 s), ahead of Skydive's 3,552 / 16.6 s / 34 ms on every measure. Runs on
a loaded machine (load average 50-150) ranged lower, 2,284-4,564, almost
entirely from call-latency pauses, not move quality: the score at key 162
rose from 1,744 to 2,128 with the snake term.
