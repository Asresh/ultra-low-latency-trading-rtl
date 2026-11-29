# Synchronized packet replay across lanes

The [packet cohort](replay_packet_cohort.sv) captures one complete,
validated replay packet from each selected source. It exposes the
first beat of every selected lane on one common boundary and then
paces each lane's later beats by their recorded offsets. Each sink
can stall independently. The experiment receipt records late
transfers separately by lane.

A dual-feed FPGA validation rack can use two previously recorded
packets as a controlled starting point. Rebasing each tape's first
beat to zero lets the operator start both at the same eligibility
tick, then attribute observed transfer skew to the tested receivers
or their backpressure. A deliberately delayed B sink will not stop A
from transmitting later beats that are already due.

```mermaid
flowchart LR
    A["Native tape A"] --> P["Validate and stage one frame per lane"]
    B["Native tape B"] --> P
    C["Run IDs, earliest start, preparation limit"] --> P
    P --> G["Common launch boundary"]
    G --> X["Independent timed lane A"]
    G --> Y["Independent timed lane B"]
    X --> Z["Transfer and late counts"]
    Y --> Z
    classDef src fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef staged fill:#fef3c7,stroke:#d97706,color:#451a03
    classDef output fill:#dcfce7,stroke:#16a34a,color:#14532d
    class A,B,C src
    class P,G staged
    class X,Y,Z output
```

## Experiment contract

All ports use the shared replay clock. The header contains the
operator experiment ID, nonempty member mask, a nonzero expected
run ID per selected lane, earliest release tick, and positive
preparation budget. Lane zero occupies the least significant bits
of each packed vector. The local wall tick starts at zero and
saturates. Accept the header when ready and hold each offered input
beat until its lane accepts it. The preparation interval excludes
the edge at its deadline. A packet that finishes one edge before
the deadline counts as complete.

Each source supplies first and last framing, run ID, complete data,
prefix-contiguous byte keep, and an unsigned relative delay per
beat. Delay is zero on the first beat and nondecreasing afterward.
The final beat can carry a partial keep mask. All earlier beats
carry every byte. Use byte-aligned data widths and a delay width at
most the wall-clock width. An oversized, wrong-run, bad-keep, or
mistimed frame cannot join a launch. Its input lane drains to last
or the preparation deadline and counts as invalid.

A valid cohort waits until the wall tick is at or beyond the earliest
release. The observed launch tick is the following wall-clock edge.
The launch pulse and all selected first valid beats become visible
together. Validate external wall-clock alignment independently when
connecting separate clock domains.

For every lane, the next beat is eligible once its delay from launch
has elapsed and the preceding beat has transferred. Data and delay
hold while valid stays backpressured. Subsequent lane progress is
independent, including the ability for one lane to finish while
another still holds its first beat. A transfer is late when the
accepted tick exceeds launch plus its relative delay. The controller
checks the final delay of every staged lane before launching to
exclude unrepresentable due times.

## Receipt and recovery

| Status | Meaning |
| ---: | --- |
| 0 | All selected frames transferred. |
| 1 | An empty mask, zero selected run ID, zero preparation budget, or unrepresentable deadline. |
| 2 | One or more member frames remained incomplete at preparation expiry. |
| 3 | All member frames ended, and at least one was malformed. |
| 4 | Launch or one of its resulting beat times would overflow the clock. |

The held receipt carries the experiment ID, invalid and incomplete
masks, and per-lane accepted and late beat counts. When a collection
expires, flush the incomplete source streams before using them
again. Once playback starts, honor the normal held-beat protocol
through the terminal receipt. Reset cancels any experiment and
drops captured storage. Whole-experiment sink effects require
aggregation by the operator's experiment ID.

The [native fixture](tb_replay_cohort_link.sv) runs two independent
banked replayers. It supplies first markers from accepted native
packet boundaries, keeps the real run IDs, and feeds the staged
relative delays from the native due fields. For an arbitrary tape
clip, normalize the first due value and choose delay width to
represent every beat before submitting the frame.

## Verification

![All selected replay offers start together while one output stalls](cohort-waveform.svg)

The fixture captures three input frames by 130 ns. All three outputs
assert valid at 265 ns. Lanes 1 and 2 continue through their final
beats while lane 0 remains held. Its sink opens at 410 ns, its three
late beats transfer, and the receipt asserts at 445 ns.

`make test-cohort` checks 12,720 exact cycles, 108 launches,
563 beat transfers, and 192 receipts across three geometries.
The oracle covers singleton geometry and depth, overflow, timeout,
bad masks, wrong run IDs, and malformed timing and framing.
The linked native check verifies four complete beats with an
independent held lane. `make formal-cohort` checks 19 edges with
three cover witnesses. `make synth-cohort` checks generic structure,
and `make waveform-cohort` regenerates the VCD-derived figure.
