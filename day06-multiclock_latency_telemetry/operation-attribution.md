# Multistage operation latency attribution

The correlator measures one pair of endpoints at a time. A feed-to-order
path can contain several such measurements. The attribution tap joins
native reports into an operation keyed by a common logical tag and the
telemetry epoch. Each stage keeps its own duration and each handoff keeps
its raw gap. The result can identify whether time accumulated inside a
stage or while the next stage waited to accept work.
[latency_operation_attribution.sv](latency_operation_attribution.sv)

```mermaid
flowchart LR
    A["Decode acceptance"] --> B["Risk ingress and completion"]
    B --> C["Intent or egress acceptance"]
    A & B & C --> P["Paired native stage observations"]
    P --> K["Join by reference epoch and logical tag"]
    K --> D["Check endpoints and handoff seams"]
    D --> R["Exact stage ticks and end-to-end span"]
    K --> F["Timeout, fence or conflicting evidence"]
    classDef probes fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef join fill:#dcfce7,stroke:#15803d,color:#052e16
    classDef closed fill:#fef3c7,stroke:#d97706,color:#451a03
    class A,B,C,P probes
    class K,D join
    class R,F closed
```

## Stage mapping and native wiring

Configure `STAGES` with at least two stages. Each 24-bit field of
`PATH_KEYS` contains an 8-bit native class, start probe and stop probe.
Stage zero uses the lowest field. The default uses class 1 for probe
0→1, class 2 for probe 1→2, and continues in that order. For a custom
mapping, use a distinct class per stage and the same probe at adjacent
handoff endpoints. Choose a native class width that represents all
configured classes. `topology_valid` confirms that the chain and the time
parameters qualify.

Use the same logical tag across all stage classes. The native pair table
keys by class and tag, so the distinct stage classes keep simultaneous
pairs separate until their matching endpoint arrives. Feed each native
report with `sample_valid = event_valid && event_ready`. Pass the original
320-bit event unchanged. Use `event_epoch` for `sample_epoch` and
`active_epoch` in a direct connection and drive `active` from
`!epoch_exhausted`. Bind the tap and telemetry to the same reference clock
and synchronized reset. The newly exposed epoch sideband identifies the
active manager epoch and samples with the accepted native report. The
packed report format is preserved.
[multiclock_latency_telemetry.sv](multiclock_latency_telemetry.sv)

Only MATCH reports on configured paths enter the table. The tap validates
the native reserved bits, reported modular duration, and observation
timestamp ordering. It accepts stages in any arrival order. The same
stage and endpoint ticks form a duplicate even when the report processing
tick differs. Different endpoints for a retained stage close the operation
as contradictory. Choose a tag allocation policy that avoids reuse in the
same epoch while the earlier operation or its exact duplicates can still
arrive.

There is no ready path from the tap to primary telemetry. An accepted
sample has a diagnostic disposition and contributes to its corresponding
saturating `sample_counts` lane.

| Code | Sample disposition |
| ---: | --- |
| 0 | Native status or tuple is outside the configured path, or topology is invalid |
| 1 | Valid stage installed |
| 2 | Duplicate endpoints for this active stage |
| 3 | Different endpoints for this active stage |
| 4 | Invalid interval, processing timestamp, or reserved bits |
| 5 | Disabled tap or mismatched epoch |
| 6 | No empty assembly row |
| 7 | This identity is already closing, closed, or in retained history |

## Completion, consistency, and lifetime

When the final missing report arrives, each segment contributes
`stop_tick - start_tick`. Each adjacent handoff contributes the next
segment's start minus the prior segment's stop. An accepted chain
requires nonnegative modular distances, handoffs at or below
`MAX_SEAM_TICKS`, and a widened total below half the tick range.
The hardware checks that the widened total equals the modular
last-stop minus first-start span. A wrap through zero is supported when
the entire interval is unambiguous.

A successful report returns span, stage sum, seam sum, and the longest
stage. Ties use the lowest stage index. A failed report still carries
captured stage endpoints and durations, plus any adjacent observed seams
and their presence mask. A missing stage reads as zero with its bit
clear. Invalid chains have zero summary totals. Acquire the resulting
tuple only on `m_valid && m_ready`.

| Code | Operation result |
| ---: | --- |
| 0 | All stages form one coherent timeline |
| 1 | Operation reached the collection deadline while incomplete |
| 2 | Telemetry epoch changed or collection was disabled while incomplete |
| 3 | Conflicting copies of one stage |
| 4 | Full set of stages has an inconsistent handoff or ambiguous total span |

`WINDOW_TICKS` bounds collection from the first accepted stage.
A deadline or epoch fence takes precedence on its edge. The stored
result belongs to its own original epoch, even if the sink reads it
after a later epoch change. Completed operations wait in stable holding
rows. After transfer, the row suppresses late stages through
`HISTORY_TICKS` measured from closure, or until its old epoch is fenced.
Rows can fill under diagnostic backpressure, with losses exposed by the
no-space counter. The telemetry report stream keeps operating.
Use a continuously valid reference tick with lifetimes below its
half range.

For example, carry one strategy-assigned tag through market-data
decode, risk evaluation, and intent egress. A wide middle seam paired
with short stages can identify time spent in a queue between blocks.
Long stage durations instead point to the measured block itself.
Timestamp accuracy remains bounded by the native probe synchronization
and clock calibration explained in the project README.

## Checked waveforms

![The final stage arrives first and the complete operation survives backpressure](operation-waveform.svg)

The final stage transfers first at 10 ns, followed by the first stage at
14 ns and its duplicate at 18 ns. The middle stage at 22 ns completes
the operation. The result holds a 19-tick span, 15 stage ticks and four
seam ticks until it transfers at 70 ns.

![A telemetry epoch change closes a partial operation and rejects its late stage](operation-fence.svg)

Tag 68 begins in epoch 2 at 250 ns. The epoch advances at 264 ns and
the old operation closes with one captured stage. A late epoch-2 stage
transfers at 270 ns and is classified stale. Reports for the same tag
in epoch 3 complete a separate timeline at 294 ns.

Run `make test-operation` for three geometries and 11,463 exact
pin comparisons, including 1,508 terminal transfers and 715 coherent
completions. The directed suite covers overlaps, excessive handoffs,
a full span at the half-range limit, and a coherent operation that
crosses raw tick zero. The native fixture uses actual independent
probe clocks and custom stage classes. It checks a 14-tick span with
a six-tick seam and an incomplete operation closed by a real AXI-Lite
flush. Use `make formal-operation` for the ten-edge safety checks and
`make waveform-operation` to rerender both checked captures. Generic
synthesis checks structure. Physical clock closure depends on the
device and the configured table depth and stage count.
