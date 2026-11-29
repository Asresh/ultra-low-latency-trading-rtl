# Exact rolling tail latency

A venue can have an acceptable latency histogram across an entire session while an individual feed handler or strategy path experiences a short excursion. Attach [latency_exact_window.sv](latency_exact_window.sv) to the accepted primary telemetry stream to inspect short intervals without changing that stream. One instance can watch market-data decode to order-intent acceptance for a particular class. Another instance can watch intent to egress. Each retains the latest durations on its own directed path.

```mermaid
flowchart LR
    R["Accepted native report"] --> F["MATCH and path filter"]
    F --> Q["Recent duration ring<br/>oldest eviction"]
    Q --> O["Ordered durations<br/>exact rank and deadline counts"]
    C["Epoch-checked cut and next profile"] --> O
    C --> F
    O --> S["Held snapshot<br/>P50, P95, range and overruns"]
    classDef io fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef book fill:#dcfce7,stroke:#15803d,color:#052e16
    classDef cut fill:#fef3c7,stroke:#d97706,color:#451a03
    class R,F,S io
    class Q,O book
    class C cut
```

## Native tap and measurements

Clock the tap in the telemetry reference domain. Connect its reset to the synchronized reference-domain reset. Drive `sample_valid = event_valid && event_ready` and pass the unmodified 320-bit `event_data`. Only MATCH reports (status 1) can enter the window. The tap receives neither a ready pin nor control of the producer's ready signal.

The path is the packed 8-bit class, start probe, and stop probe. Wildcard bits 2, 1, and 0 relax those fields respectively. Each accepted eligible duration advances a circular queue. Once the queue is full, the next sample removes exactly one occurrence of the oldest duration from the rank view and inserts the new duration. Duplicate durations are retained as separate occurrences. The exact overrun count includes retained durations strictly above their window's configured limit, so equality is healthy.

P50 and P95 use nearest rank. For a retained population of size N, select the sorted sample at one-based rank ceil(0.50 × N) or ceil(0.95 × N). Empty windows return zero counts and durations. At low sample counts an upper percentile often equals the maximum. At default depth 24, the P95 is the 23rd value when full. Check counts with percentiles when comparing windows. The 32-bit default census and eviction counters saturate independently and carry a sticky overflow bit when either can no longer represent the true count. Retained counts and order statistics remain exact after census saturation.

## Atomic cut and policy epoch

A control transfer uses `cut_valid && cut_ready`. Supply the expected active epoch, caller tag, raw cut tick, and the next path, wildcard mask and deadline. Configure an exact path by issuing an initial cut and reading back the returned reset window. Reset starts epoch 0 with all classes and probes eligible and a deadline of 2⁶⁴−1.

| Receipt status | Effect |
| ---: | --- |
| 0 | Close the current window, include any eligible sample transferred on the cut edge, and start an empty window of the next epoch with the supplied profile. |
| 1 | The expected epoch was stale. Return the observed epoch and current profile with zero statistics. Sampling continues. |
| 2 | The epoch cannot advance without reuse. Return the current epoch and profile with zero statistics. Sampling continues until reset. |

The successful result includes the closing profile, epoch, tag and supplied cut tick. The report stays held until it transfers. A held report can delay a later cut but never prevents sampling into the next window. The waiting source holds its cut fields constant until accepted. Connect `cut_tick` to the reference tick when the host requires it to identify the actual cutoff edge. Reset abandons a pending receipt and starts a new epoch namespace.

This exact short-window view complements the longer interval histogram and the streak-based alarm monitor. For example, if a risk-engine path's short-window P95 rises toward its 100-tick deadline while the session histogram stays flat, use the retained overrun count and cut tick to select a primary capture to investigate. Converting reference ticks to nanoseconds still depends on the timestamp and clock calibration described in the project README.

## Verification

![An exact latency snapshot remains held while the next epoch collects samples](window-waveform.svg)

At 155 ns the first visible cut includes its same-edge duration of 13 ticks and closes epoch 1 with 12 seen, seven retained, five evicted, and four deadline overruns. The retained P50 is 12 ticks and the P95 is 16. A second cut is offered at 180 ns. It has to wait while the first receipt is held, while epoch 2 keeps accepting eligible samples. It transfers at 235 ns and returns P50 of seven ticks, P95 of 15 and two deadline overruns.

Run `make test-window` for 11,556 exact sampled cycles against an independent Python deque and sorted-rank oracle across depths 1, 7, and 24. The vectors cover duplicate values, same-edge cuts and eviction, filter changes, held commands and outputs, saturation, resets, and stale or exhausted epochs. The native end-to-end fixture connects this module directly to the real cross-clock correlator report path and validates a same-edge snapshot of both transferred matches. Run `make formal-window` for bounded invariant checking and `make waveform-window` to regenerate the checked trace.

The ordered copy uses parallel comparisons and variable-selection logic. Choose a bounded window depth and run device-specific timing to determine the reference-clock frequency for your build. This project verifies generic synthesis structure and edge-level behavior.
