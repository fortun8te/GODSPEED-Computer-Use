# How long a phone action takes

**Live follow-up.** The matched two-tap Settings job took 8.845 s in Godspeed and 8.846 s via two direct AX calls. [Read the phone results and classifier audit](iphone-2.8-live-audit.md). The older figures below are simulations or estimates.

31 December 2026. The best available device measurements are historical. On a wired iPhone 15 Pro, two December runs recorded 3.6 and 2.7 seconds per agent tap, 1.38 and 1.6 seconds per full read, and 2.8 and 2.2 seconds per scroll. The older record did not preserve sample counts. See the real-phone sections in the iPhone project's QA.md. There is no matched live comparison for 2.8 yet.

## Estimated time for a sequence

The useful estimate is around two seconds per tap in a steady sequence of named controls. The first press needs an extra screen read. Slow, changing, ambiguous or unsupported screens still take the full route. No 5× or 50× physical tap speedup has been demonstrated.

The helper recorded around 1.1 seconds per accessibility tree on a still phone, versus tens of milliseconds for individual attribute questions. Six successful named presses in the offline Rust test needed 18 full reads in the previous route. With matching evidence the new route needed seven full reads and eleven groups of four short questions. The initial target still takes a full read. Each result comes from a new post-action tree. The next step may use that observation only inside the same script, with live revalidation.

For scale, six actions with 18 reads at 1.1 seconds and six 480 ms waits would spend 22.68 seconds on those components. Seven reads, six waits and eleven successful question groups at an assumed 30 to 220 ms would take 10.91 to 13.00 seconds. That is about 1.7 to 2.1× faster for those components. These calculations exclude dispatch, model response, network variation, connection setup and approval time. They are not a prediction for a single standalone click. A failed probe may add time before a full read.

## Checks that stayed in place

The same subscription, sequence number, expected app, target and short freshness interval must still hold. A single-app screen needs matching visible-child lists from the app down to the target, plus matching label, frame and traits. The short check shares a 220 ms deadline. A timeout disables fast confirmation on that subscription so a late answer cannot validate another press. Changed trees, system notifications and unsolicited updates invalidate the fast path. Sensitive-action, takeover and client-disconnect checks remain in the helper. A missing result never triggers an automatic second press.

The six-press simulation also ran with a changed frame, changed label, disabled control, timeout, unsolicited updates and a changed visible list. Each case required 18 full reads and exactly six presses. This simulated the phone protocol, not real applications. A named scroll can now return the actual observed screen and satisfy a matching wait without another request. Missing text forces a new observation. A query with 50 requested labels made one helper read in the adapter test. This is a reduction in requests when the alternative is separate reads. An existing single read can already contain all those labels.

## Reproduce

From the iPhone project use an empty IPH_STATE_DIR for Rust tests. Run `cargo test --offline --locked --lib navigation_counts -- --nocapture` in iph. Build the offline example with `cargo build --locked --offline --example godspeed_fixture`, then run `python3 -B test/godspeed.py` from the project root. The separate [local processing benchmark](phone-paths-2026-12-31.md) excludes the entire device path.

For authorized real work use `iphone_batch` with `timings:true`. The step_ms array contains durations inside the phone script including result checks. elapsed_ms is the helper duration. Measure caller wall time separately, record the transport and starting screen, and compare the same final result. Never test Snapchat. Stop if the owner takes over.
