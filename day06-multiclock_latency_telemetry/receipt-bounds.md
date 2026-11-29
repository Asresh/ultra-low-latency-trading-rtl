# Endpoint receipt bounds for cross-clock latency

A native MATCH reports the difference between two sampled Gray-clock
timestamps. The probes do not necessarily sample the reference clock
with the same lag. [`latency_receipt_bounds`](latency_receipt_bounds.sv)
uses the accepted raw merge observations as additional evidence. It
reports an interval for the discrete reference ticks at which the two
local probes accepted their events.

A strategy can annotate an internal feed-to-intent budget without
misclassifying a near-threshold measurement. For example, the sampled
duration can equal 11 ticks while the observed endpoint evidence only
establishes an interval from five to eighteen. The budget result remains
unresolved at 11 ticks. A much longer measured route can still be
proven late, and an upper bound below the threshold proves the budget
was met.

```mermaid
flowchart LR
    A["Start probe acceptance"] --> RA["Sampled tick and merge receipt"]
    B["Stop probe acceptance"] --> RB["Sampled tick and merge receipt"]
    RA --> N["Native raw observation stream"]
    RB --> N
    N --> H["Recent receipt evidence"]
    N --> C["Existing native correlator"]
    C --> J["Match by endpoint identity"]
    H --> J
    J --> D["Signed lower and upper bound"]
    D --> R["Held budget decision"]
    J --> X["Missing or expired evidence"]
    style A fill:#dbeafe,stroke:#2563eb,color:#172554
    style B fill:#dbeafe,stroke:#2563eb,color:#172554
    style N fill:#ede9fe,stroke:#7c3aed,color:#4c1d95
    style H fill:#dcfce7,stroke:#16a34a,color:#14532d
    style J fill:#fef3c7,stroke:#d97706,color:#78350f
    style R fill:#dcfce7,stroke:#16a34a,color:#14532d
    style X fill:#fee2e2,stroke:#dc2626,color:#7f1d1d
```

## Wiring and evidence

Use the same reference clock, synchronized reset and continuous raw
`now_tick` as
[`multiclock_latency_telemetry_observed`](multiclock_latency_telemetry_observed.sv).
Pass `observation_valid` and the original `observation_data`. This is the
raw FIFO merge handshake exposed for the
[flight recorder](observation-capture.md). Connect the monitor's
`event_valid` to the native `event_valid && event_ready` and pass the
unchanged `event_data`. Pass native `event_epoch` to both `event_epoch`
and `active_epoch`, and drive `active` from `!epoch_exhausted`.

The monitor keeps the latest `2**ADDRESS_W` eligible observations.
It only stores correctly encoded evidence belonging to the active epoch
and within `MAX_EVIDENCE_AGE`. A new active epoch discards the earlier
history. Inactive cycles clear it. Evidence already held as an output
report keeps its original epoch until accepted.

Each MATCH looks up its start and stop using direction, class, tag,
probe number and sampled tick. Configure native identity widths that
fit the exported fields. The monitor looks at evidence captured before
that report edge. If more than one retained record has the same
identity and sampled tick, the latest receipt provides the
conservative upper endpoint. A later identical observation has a
receipt no earlier than the earlier one. Capacity pressure that removes
a required endpoint is explicit in the evidence mask. Use enough
history and a large enough age limit for the expected concurrency and
native report backpressure.

## Interval and deadline

For a coherently sampled native observation, the local acceptance
falls between the earlier sampled raw tick and the later merger
receipt. The interval arithmetic uses those two cross-clock bounds
for each endpoint.

```text
start acceptance ∈ [start_sample, start_receipt]
stop acceptance  ∈ [stop_sample,  stop_receipt]

lower = stop_sample  − start_receipt
upper = stop_receipt − start_sample
```

The implementation subtracts ages relative to the same report tick to
handle raw 64-bit rollover. Membership requires unambiguous endpoint
age, a matching native duration, and chronological native report
production. `MAX_EVIDENCE_AGE` must be positive and below the half
range. A negative lower bound means the evidence does not establish
positive ordering. Both interval pins are signed 65-bit values.

The bracket is a bound on **discrete reference ticks** under the native
coherent Gray-sampling and clock-continuity contract. It includes
delay in the asynchronous FIFO and merger. Board-level timing, Gray
bus constraints and the conversion to physical time still require the
existing clock and implementation calibration. It cannot recover events
that were never accepted into native telemetry.

| Status | Meaning |
| ---: | --- |
| 0 | Proven on time. Upper bound is at or below the supplied deadline. |
| 1 | Proven late. Lower bound exceeds the supplied deadline. |
| 2 | Unresolved. The interval includes both compliant and late values. |
| 3 | Missing start or stop receipt evidence. |
| 4 | Invalid or expired raw timing, malformed report fields, or ambiguous modular duration. |
| 5 | Timeline inactive or report lies across an epoch boundary. |

Only native MATCH reports count in `seen`. Each accepted monitor slot
increments `queued`. A MATCH while the slot is held increments `lost`
and the primary telemetry keeps flowing. These 64-bit counters wrap
modulo 2^64. `m_found[0]` and `m_found[1]` qualify the start and stop
receipt fields. Unqualified receipts and unusable interval pins are
zero on the hardware interface. The output captures the original native
event, epoch, report receipt tick, and deadline alongside the decision.
It remains stable until `m_valid && m_ready`.

## Convert through PPS rate epochs

[`receipt_bounds_audit.py`](receipt_bounds_audit.py) validates the signed
difference and deadline disposition against the captured endpoints. It
can use the existing [PPS rate-epoch format](pps-discipline.md) to integrate
each endpoint through a recorded rate change. The lower signed 32-fractional-bit
nanosecond value subtracts the integrated start receipt from the
integrated stop sample. The upper value uses the opposite witnesses.
Integration uses the complete rate history covering the endpoints.

```sh
make test-bounds
python3 receipt_bounds_audit.py build/bounds/native.txt
python3 receipt_bounds_audit.py results.txt --epochs rate-epochs.json
```

Capture lines hold decimal epoch, disposition and evidence mask, then
hexadecimal report receipt tick, deadline, two endpoint receipts, two
signed 65-bit patterns and the native 320-bit report. The decoded JSON
leaves unusable bounds unset.

## Checked native traces

![Native sampled latencies, endpoint intervals, and corresponding budget decisions](receipt-deadline-waveform.svg)

At 455 ns tag `0x10` has sampled duration 10 and a bounded interval
[5, 20], below the budget of 100 ticks. Tag `0x11` produces [18, 33]
and is late against zero. At 975 ns tag `0x12` produces [5, 18],
straddling its 11-tick budget.

![Missing start evidence and an old diagnostic result held through the native epoch fence](receipt-evidence-waveform.svg)

Tag `0x13` keeps only its stop evidence at 1355 ns. A separate complete
result remains held at epoch 0 while a second result increments the loss
counter. The actual native MMIO flush advances the active epoch at
1865 ns. The held result keeps its original evidence and epoch until
1895 ns.

The native fixture checks local acceptance timestamps from the actual
probe clocks, compares every retained bracket with real tap receipts,
and audits emitted report bytes. It runs at reference/probe periods
10/6/14/22 ns and 10/26/4/18 ns. The independent cycle model covers
two-, four- and eight-entry histories, modular rollover, negative bounds,
duplicate receipts, eviction, epoch transitions and backpressure.
`make formal-bounds` proves 12-clock bounded interval, ownership and
accounting properties. `make waveform-bounds` regenerates both checked
figures from the native VCD.
